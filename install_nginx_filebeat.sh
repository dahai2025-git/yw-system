#!/usr/bin/env bash
set -euo pipefail

# install_nginx_filebeat.sh
# 用法:
#   bash install_nginx_filebeat.sh
# 说明: 无需传递参数，首次安装生成默认配置，后续可手动修改。

INSTALL_DIR="/data/filebeat_nginx"
CONF="${INSTALL_DIR}/conf/filebeat_jsonlog_toes.yml"
FILEBEAT_BIN="${INSTALL_DIR}/filebeat"
SERVICE_NAME="filebeat-nginx"

FILEBEAT_VERSION="8.5.3"
DL_DIR="/data/dl"
DOWNLOAD_BASE_URL="https://artifacts.elastic.co/downloads/beats/filebeat"

# systemd 资源限制，对齐旧 init.d 脚本里的限制思路。
FILEBEAT_OOM_SCORE_ADJ="999"          # OOM 时优先 kill filebeat，避免影响业务。
FILEBEAT_MEMORY_LIMIT="600M"          # 内存限制。
FILEBEAT_CPU_QUOTA="70%"              # CPU 限制为单核 70%。
FILEBEAT_CPU_QUOTA_PERIOD_SEC="40ms"  # Rocky 9 等新版 systemd 支持；CentOS 旧版不支持时自动跳过。

if [ "$#" -ne 0 ]; then
  echo "用法: bash $0（无需参数）" >&2
  exit 1
fi

if ! command -v sudo >/dev/null 2>&1; then
  echo "错误: 未找到 sudo，请先安装 sudo 或在具备 sudo 的环境执行。" >&2
  exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
  echo "错误: 未找到 systemctl。当前脚本使用 systemd 管理 ${SERVICE_NAME} 服务，请在 systemd 环境执行。" >&2
  exit 1
fi

# 提前触发 sudo 认证，避免中途才提示密码。
sudo -v

detect_os() {
  local os_id=""
  local os_name=""
  if sudo test -f /etc/os-release; then
    os_id="$(sudo awk -F= '$1=="ID"{gsub(/"/,"",$2); print tolower($2)}' /etc/os-release)"
    os_name="$(sudo awk -F= '$1=="NAME"{gsub(/"/,"",$2); print tolower($2)}' /etc/os-release)"
  fi

  case "${os_id}:${os_name}" in
    *centos*|*:*centos*) echo "centos" ;;
    *rocky*|*:*rocky*) echo "rocky" ;;
    *)
      echo "错误: 当前脚本仅支持 CentOS / Rocky Linux，检测到 ID=${os_id:-unknown}, NAME=${os_name:-unknown}" >&2
      exit 1
      ;;
  esac
}

get_systemd_version() {
  local ver=""
  ver="$(systemctl --version 2>/dev/null | awk 'NR==1 {print $2}')"
  case "${ver}" in
    ""|*[!0-9]*) echo "0" ;;
    *) echo "${ver}" ;;
  esac
}

# 安装官方 Linux tar.gz，使用子 Shell 隔离临时目录清理逻辑。
install_filebeat_if_needed() (
  local os_type="$1"
  local arch tar_name tar_url work_dir extracted_dir version_dir

  if sudo test -x "${FILEBEAT_BIN}"; then
    echo "检测到 ${FILEBEAT_BIN} 已存在，跳过 filebeat 安装。"
    return 0
  fi

  if sudo test -e "${INSTALL_DIR}" || sudo test -L "${INSTALL_DIR}"; then
    echo "错误: ${INSTALL_DIR} 已存在，但 filebeat 不可执行；请检查现有安装，避免覆盖配置和采集状态。" >&2
    return 1
  fi

  case "$(uname -m)" in
    x86_64) arch="x86_64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)
      echo "错误: 不支持的 CPU 架构: $(uname -m)" >&2
      return 1
      ;;
  esac

  tar_name="filebeat-${FILEBEAT_VERSION}-linux-${arch}.tar.gz"
  tar_url="${DOWNLOAD_BASE_URL}/${tar_name}"
  version_dir="/data/filebeat-${FILEBEAT_VERSION}"

  # CentOS 继续使用 /data/filebeat-版本号 + 软链接，避免覆盖旧目录。
  if [ "${os_type}" = "centos" ] && { sudo test -e "${version_dir}" || sudo test -L "${version_dir}"; }; then
    echo "错误: ${version_dir} 已存在，请检查残留安装目录，脚本不会自动删除已有数据。" >&2
    return 1
  fi

  echo "开始安装 Filebeat ${FILEBEAT_VERSION}，系统: ${os_type}，架构: ${arch}"
  echo "官方下载安装包: ${tar_url}"

  sudo mkdir -p "${DL_DIR}"
  work_dir="$(sudo mktemp -d "${DL_DIR}/filebeat.XXXXXX")"
  trap 'sudo rm -rf -- "${work_dir}"' EXIT

  # 官方下载无需 Authorization Token，必须使用 HTTPS，下载失败立即退出。
  sudo curl --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 20 \
    "${tar_url}" -o "${work_dir}/${tar_name}"
  sudo curl --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 20 \
    "${tar_url}.sha512" -o "${work_dir}/${tar_name}.sha512"

  echo "校验官方安装包 SHA512..."
  sudo bash -c 'cd "$1" && sha512sum -c "$2.sha512"' _ "${work_dir}" "${tar_name}"

  # 官方压缩包目录为 filebeat-版本-linux-架构。
  sudo mkdir -p "${work_dir}/extract"
  sudo tar -xzf "${work_dir}/${tar_name}" -C "${work_dir}/extract"
  extracted_dir="${work_dir}/extract/filebeat-${FILEBEAT_VERSION}-linux-${arch}"

  if ! sudo test -x "${extracted_dir}/filebeat"; then
    echo "错误: 官方压缩包解压后未找到可执行文件: ${extracted_dir}/filebeat" >&2
    return 1
  fi

  sudo "${extracted_dir}/filebeat" version
  sudo mkdir -p "${extracted_dir}/conf"
  sudo chown -R root:root "${extracted_dir}"

  if [ "${os_type}" = "centos" ]; then
    sudo mv -T "${extracted_dir}" "${version_dir}"
    sudo ln -s "${version_dir}" "${INSTALL_DIR}"
  else
    sudo mv -T "${extracted_dir}" "${INSTALL_DIR}"
  fi

  echo "Filebeat 安装完成: ${INSTALL_DIR}"
)

write_filebeat_service() {
  local systemd_ver
  local memory_limit_line
  local cpu_quota_period_line

  systemd_ver="$(get_systemd_version)"

  # CentOS 7 常见 systemd 219 不支持 MemoryMax，使用 MemoryLimit。
  # Rocky 9 常见 systemd 252 支持 MemoryMax。
  if [ "${systemd_ver}" -ge 230 ]; then
    memory_limit_line="MemoryMax=${FILEBEAT_MEMORY_LIMIT}"
  else
    memory_limit_line="MemoryLimit=${FILEBEAT_MEMORY_LIMIT}"
  fi

  # CPUQuotaPeriodSec 是较新 systemd 才支持的参数；CentOS 旧版 systemd 自动跳过。
  if [ "${systemd_ver}" -ge 242 ]; then
    cpu_quota_period_line="CPUQuotaPeriodSec=${FILEBEAT_CPU_QUOTA_PERIOD_SEC}"
  else
    cpu_quota_period_line=""
  fi

  echo "写入 systemd 服务文件: /etc/systemd/system/${SERVICE_NAME}.service"
  echo "服务资源限制: OOMScoreAdjust=${FILEBEAT_OOM_SCORE_ADJ}, CPUQuota=${FILEBEAT_CPU_QUOTA}, ${memory_limit_line}"
  if [ -n "${cpu_quota_period_line}" ]; then
    echo "服务 CPU 周期限制: ${cpu_quota_period_line}"
  else
    echo "当前 systemd 版本 ${systemd_ver} 不写入 CPUQuotaPeriodSec，避免旧版 systemd 不兼容。"
  fi

  sudo tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null <<EOF
[Unit]
Description=Filebeat sends nginx log files to Kafka
Documentation=https://www.elastic.co/products/beats/filebeat
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${FILEBEAT_BIN} -c ${CONF}
Restart=always
RestartSec=5
User=root
Group=root

# Resource limits
OOMScoreAdjust=${FILEBEAT_OOM_SCORE_ADJ}
CPUAccounting=true
CPUQuota=${FILEBEAT_CPU_QUOTA}
${cpu_quota_period_line}
MemoryAccounting=true
${memory_limit_line}

[Install]
WantedBy=multi-user.target
EOF

  sudo systemctl daemon-reload
  sudo systemctl enable "${SERVICE_NAME}"
}

write_base_config() {
  sudo mkdir -p "${INSTALL_DIR}/conf"

  if sudo test -f "${CONF}"; then
    echo "检测到已有配置文件，保留现有配置: ${CONF}"
    return 0
  fi

  if sudo test -e "${CONF}" || sudo test -L "${CONF}"; then
    echo "错误: 配置路径存在但不是有效文件: ${CONF}" >&2
    return 1
  fi

  echo "写入 nginx Filebeat 默认配置: ${CONF}"
  sudo tee "${CONF}" >/dev/null <<'EOF'
max_procs: 1                            # *限制一个CPU核心,避免过多抢占业务资源
queue.mem.events: 2048                  # 存储于内存队列的事件数，排队发送 (默认4096)
queue.mem.flush.min_events: 1536        # 小于 queue.mem.events ,增加此值可提高吞吐量 (默认值2048)
#queue.mem.flush.timeout: 1s             # 这是一个默认值，到达 min_events 需等待多久刷出
#logging.level: debug
filebeat.inputs:
- type: filestream
  id: nginx_logs
  enabled: true
  ignore_older: 1h  # 忽略这个时间之前的文件(根据文件改变时间)
  paths:
    - /data/openresty/nginx/logs/*access.log
    
  fields_under_root: true
  fields:
    tags: ["nginx_logs"]
    log_tag: "aws_manju_nginx_logs"
  parsers:
    - ndjson:
        target: ""
        add_error_key: true
        overwrite_keys: true

processors:
  - rename:
      fields:
        - from: "host.name"
          to: "hostname"
      ignore_missing: true
      fail_on_error: false
  - drop_fields:
      fields: ["agent", "log", "input", "@metadata", "tags", "ecs", "host"]
      ignore_missing: true
  - drop_event:
      when:
        contains:
          http_user_agent: "ELB-HealthChecker"
  - script:
      lang: javascript
      id: to_unixtime
      source: >
        function convertToUnixTimestamp(dateStr) {
            var date;

            // 尝试直接解析ISO 8601格式和含毫秒的格式
            if (dateStr.indexOf('T') > -1 || dateStr.indexOf('.') > -1) {
                // 如果已经包含时区信息，直接解析
                if (dateStr.match(/[\+\-]\d{2}:\d{2}$/)) {
                    date = new Date(dateStr);
                } else {
                    // 如果不包含时区信息，假设为UTC+8并解析
                    var isoDateStr = dateStr + "+08:00"; // 手动添加时区信息
                    date = new Date(isoDateStr);
                }
            } else {
                // 对于没有指定毫秒和时区的格式，手动构建日期对象
                var parts = dateStr.match(/(\d+)-(\d+)-(\d+) (\d+):(\d+):(\d+)/);
                if (parts) {
                    // 使用UTC时间并手动调整时区
                    date = new Date(Date.UTC(parts[1], parts[2] - 1, parts[3], parts[4], parts[5], parts[6]));
                    // 调整时区差（从UTC+8转换为UTC）
                    var utc8Offset = 8 * 60 * 60 * 1000; // 8小时的毫秒数
                    date = new Date(date.getTime() - utc8Offset);
                } else {
                    // 如果格式不匹配，则返回null或者抛出错误
                    console.error('Invalid date format');
                    return null;
                }
            }
            // 将Date对象转换为Unix时间戳（秒）
            var unixtime = Math.floor(date.getTime() / 1000);
            return unixtime;
        }
        function process(event) {
            var timestamp = event.Get("timestamp");
            var unixtime = convertToUnixTimestamp(timestamp);
            event.Put('unixtime',unixtime);
        }

#=========================== Filebeat outputs =============================
output.kafka:
  hosts:
    - "137.175.35.210:17092"
    - "137.175.35.210:18092"
    - "137.175.35.210:19092"
  topic: aws_manju_nginx_logs
  partition.round_robin:
    reachable_only: false #true表示只发布到可用的分区，false时表示所有分区，如果一个节点down，会block
  required_acks: 1  #如果为0，错误消息可能会丢失，1等待写入主分区（默认），-1等待写入副本分区
  compression: gzip  #实现压缩，可选为[none, lz4, snappy, gzip]
  compression_level: 9 # 默认为4，1 (速度最快) to 9 (压缩最高)
  max_message_bytes: 1000000 #每条消息最大长度，以字节为单位，如果超过将丢弃
EOF

  sudo chmod go-w "${CONF}"
  sudo chown root:root "${CONF}"
}

main() {
  local os_type
  os_type="$(detect_os)"

  install_filebeat_if_needed "${os_type}"
  write_base_config

  echo "开始检查 Filebeat 配置..."
  sudo "${FILEBEAT_BIN}" test config -c "${CONF}"

  write_filebeat_service

  echo "启动或重启 ${SERVICE_NAME} 服务..."
  sudo systemctl restart "${SERVICE_NAME}"

  echo "Filebeat 安装配置完成: ${INSTALL_DIR}"
  echo "配置文件: ${CONF}"
  echo "修改配置后执行: sudo systemctl restart ${SERVICE_NAME}"
}

main
