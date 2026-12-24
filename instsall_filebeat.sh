#!/usr/bin/env bash
set -euo pipefail

# install_nginx_filebeat.sh
# 用法:
#   bash install_nginx_filebeat.sh <project> <logtype>
# 示例:
#   bash install_nginx_filebeat.sh "saas产线" "bluegreen日志"

INSTALL_DIR="/data/filebeat_nginx"
CONF="${INSTALL_DIR}/conf/filebeat_jsonlog_toes.yml"
FILEBEAT_BIN="${INSTALL_DIR}/filebeat"
SERVICE_NAME="filebeat-nginx"

DL_DIR="/data/dl"
TAR_NAME="nginx-filebeat-8.5.3.tar.gz"
TAR_PATH="${DL_DIR}/${TAR_NAME}"
TAR_URL="http://ty-file-service-download.97754743.com:30808/api/files/8aadb5140377491eb5d35be9ac9cddbf/download"
DL_AUTH="pat_VMV5KJ_Jk4Iw7v4iaAYXuRgacHz5PHJj3uV6tJp5qQJ241CaIo6XaKfaiVMHr0WM"

# systemd 资源限制，对齐旧 init.d 脚本里的限制思路。
FILEBEAT_OOM_SCORE_ADJ="999"          # OOM 时优先 kill filebeat，避免影响业务。
FILEBEAT_MEMORY_LIMIT="600M"          # 内存限制。
FILEBEAT_CPU_QUOTA="70%"              # CPU 限制为单核 50%。
FILEBEAT_CPU_QUOTA_PERIOD_SEC="40ms"  # Rocky 9 等新版 systemd 支持；CentOS 旧版不支持时自动跳过。

usage() {
  echo "用法: $0 <project> <logtype>" >&2
  echo "示例: $0 \"saas产线\" \"bluegreen日志\"" >&2
}

if [ "$#" -ne 2 ]; then
  usage
  exit 1
fi

PROJECT="$1"
LOGTYPE="$2"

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

install_filebeat_if_needed() {
  local os_type="$1"

  if sudo test -e "${INSTALL_DIR}"; then
    echo "检测到 ${INSTALL_DIR} 已存在，跳过 filebeat 安装。"
    return 0
  fi

  echo "开始安装 filebeat-8.5.3，系统类型: ${os_type}"

  sudo mkdir -p "${DL_DIR}"
  sudo curl -L -H "Authorization: Bearer ${DL_AUTH}" "${TAR_URL}" -o "${TAR_PATH}"

  # 防止半安装残留影响本次解压。
  if sudo test -e /data/filebeat-8.5.3; then
    sudo rm -rf /data/filebeat-8.5.3
  fi

  sudo tar -zxf "${TAR_PATH}" -C /data

  if [ "${os_type}" = "centos" ]; then
    # 保留 CentOS 旧脚本的软链方式。
    sudo ln -sfn /data/filebeat-8.5.3 "${INSTALL_DIR}"
  elif [ "${os_type}" = "rocky" ]; then
    # 保留 Rocky 旧脚本的目录移动方式。
    sudo mv /data/filebeat-8.5.3 "${INSTALL_DIR}"
  fi

  sudo mkdir -p "${INSTALL_DIR}/conf"
  sudo chown -R root:root "${INSTALL_DIR}"

  echo "filebeat 安装完成: ${INSTALL_DIR}"
}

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
  echo "写入 nginx Filebeat 基础配置: ${CONF}"

  sudo mkdir -p "${INSTALL_DIR}/conf"

  if sudo test -f "${CONF}"; then
    sudo cp -a "${CONF}" "${CONF}.$(sudo date +%Y%m%d%H%M%S).before_replace.bak"
  fi

  sudo tee "${CONF}" >/dev/null <<'EOF'
###################### Filebeat Configuration Example #########################

# This file is an example configuration file highlighting only the most common
# options. The filebeat.reference.yml file from the same directory contains all the
# supported options with more comments. You can use it as a reference.
#
# You can find the full configuration reference here:
# https://www.elastic.co/guide/en/beats/filebeat/index.html

# For more available modules and options, please see the filebeat.reference.yml sample
# configuration file.

#=========================== Filebeat inputs =============================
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
    - /data/openresty/nginx/logs/*access*.log
    
  fields_under_root: true
  fields:
    tags: ["nginx_logs"]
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
  hosts: ["192.168.102.3:9193","192.168.102.4:9194","192.168.102.5:9195"]
  topic: nginxlogs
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

update_project_logtype_config() {
  if ! sudo test -f "${CONF}"; then
    echo "错误: 配置文件不存在: ${CONF}" >&2
    exit 1
  fi

  if ! sudo test -x "${FILEBEAT_BIN}"; then
    echo "错误: filebeat 二进制文件不存在或不可执行: ${FILEBEAT_BIN}" >&2
    exit 1
  fi

  local backup
  local tmp
  backup="${CONF}.$(sudo date +%Y%m%d%H%M%S).bak"
  tmp="$(sudo mktemp "${CONF}.tmp.XXXXXX")"

  cleanup() {
    sudo rm -f "${tmp}"
  }
  trap cleanup EXIT

  sudo cp -a "${CONF}" "${backup}"

  sudo awk -v project="${PROJECT}" -v logtype="${LOGTYPE}" '
function yaml_quote(s) {
  gsub(/\\/, "\\\\", s)
  gsub(/"/, "\\\"", s)
  return "\"" s "\""
}

BEGIN {
  begin = "  # BEGIN managed project/logtype fields"
  end = "  # END managed project/logtype fields"

  block = begin "\n" \
          "  - add_fields:\n" \
          "      target: \"\"\n" \
          "      fields:\n" \
          "        project: " yaml_quote(project) "\n" \
          "        logtype: " yaml_quote(logtype) "\n" \
          end "\n"

  in_managed_block = 0
  inserted = 0
}

$0 == begin {
  in_managed_block = 1
  next
}

in_managed_block && $0 == end {
  in_managed_block = 0
  next
}

in_managed_block {
  next
}

{
  print $0

  if ($0 ~ /^processors:[[:space:]]*($|#)/ && inserted == 0) {
    printf "%s", block
    inserted = 1
  }
}

END {
  if (inserted == 0) {
    print ""
    print "processors:"
    printf "%s", block
  }
}
' "${CONF}" | sudo tee "${tmp}" >/dev/null

  sudo chmod go-w "${tmp}"
  sudo chown root:root "${tmp}"

  echo "开始检查 Filebeat 配置..."
  if sudo "${FILEBEAT_BIN}" test config -c "${tmp}"; then
    echo "Filebeat 配置检查成功，开始替换配置文件..."
    sudo mv -f "${tmp}" "${CONF}"
    trap - EXIT

    echo "开始重启 ${SERVICE_NAME} 服务..."
    if sudo systemctl restart "${SERVICE_NAME}"; then
      echo "${SERVICE_NAME} 服务重启成功"
      echo "配置文件修改完成: ${CONF}"
      echo "备份文件: ${backup}"
      exit 0
    else
      echo "错误: ${SERVICE_NAME} 服务重启失败" >&2
      echo "备份文件: ${backup}" >&2
      exit 1
    fi
  else
    echo "错误: Filebeat 配置检查失败，未替换原配置，未重启服务" >&2
    echo "原配置未变更: ${CONF}" >&2
    echo "备份文件: ${backup}" >&2
    exit 1
  fi
}

main() {
  local os_type
  os_type="$(detect_os)"

  install_filebeat_if_needed "${os_type}"
  write_filebeat_service
  write_base_config
  update_project_logtype_config
}

main "$@"