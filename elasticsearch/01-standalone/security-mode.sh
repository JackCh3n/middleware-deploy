#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 裸机单机安全模式切换脚本
# 用法：sudo bash security-mode.sh secure|insecure|status
#   secure    启用 HTTP TLS + transport TLS + 强口令（elastic / kibana_system），
#             首次生成自签 CA 与节点证书；密码保存到 /etc/elasticsearch/credentials.env
#   insecure  切换为无认证、明文 HTTP（仅隔离内网/测试环境）
#   status    查看当前安全模式与证书/凭据路径（不显示明文密码）
# 也可通过统一入口：./manage.sh single security secure|insecure|status
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="/etc/elasticsearch"
CONF_FILE="${CONF_DIR}/elasticsearch.yml"
INSTALL_DIR="/opt/elasticsearch"
ES_SECURITY_ENV_FILE="${CONF_DIR}/security.env"

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

require_root() {
  [ "$(id -u)" -eq 0 ] || error "本操作需要 root 权限，请使用：sudo bash $0 $*"
}

usage() {
  cat <<'EOF'
用法：sudo bash security-mode.sh <secure|insecure|status>

  secure    启用 HTTP TLS + transport TLS + 强口令（默认安装模式）
            - 自动生成/复用自签 CA 与节点证书（/etc/elasticsearch/certs/）
            - 生成强口令并设置 elastic、kibana_system 用户
            - 凭据（仅 root 可读 0600）：/etc/elasticsearch/credentials.env
            - 可选环境变量：ES_ELASTIC_PASSWORD、ES_KIBANA_SYSTEM_PASSWORD
  insecure  切换为无认证、明文 HTTP（仅隔离内网/测试环境，会移除凭据文件）
  status    查看当前模式、证书与凭据文件路径

也可使用统一入口：
  sudo ../manage.sh single security secure
  sudo ../manage.sh single security insecure
  ../manage.sh single security status
EOF
}

parse_yaml_value() {  # $1=key（单层 key，如 network.host）
  sed -n "s/^$1:[[:space:]]*//p" "${CONF_FILE}" 2>/dev/null | head -n 1 | tr -d '\r' \
    | sed -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" || true
}

ACTION="${1:-}"
case "${ACTION}" in
  ""|help|-h|--help) usage; exit 0 ;;
esac

[ -f "${CONF_FILE}" ] || error "未找到 ${CONF_FILE}，请先执行 install-elasticsearch.sh 安装 Elasticsearch 9.6.0"
[ -f "${SCRIPT_DIR}/es-security-lib.sh" ] || error "未找到 ${SCRIPT_DIR}/es-security-lib.sh"

ES_HTTP_HOST="${ES_HTTP_HOST:-$(parse_yaml_value 'network\.host')}"
ES_HTTP_PORT="${ES_HTTP_PORT:-$(parse_yaml_value 'http\.port')}"
ES_HTTP_HOST="${ES_HTTP_HOST:-0.0.0.0}"
ES_HTTP_PORT="${ES_HTTP_PORT:-9200}"

# shellcheck disable=SC1091
. "${SCRIPT_DIR}/es-security-lib.sh"

current_mode() {
  local mode=""
  if [ -f "${ES_SECURITY_ENV_FILE}" ]; then
    mode="$(es_security_read_env_value "${ES_SECURITY_ENV_FILE}" ES_SECURITY_MODE)"
  fi
  if [ -z "${mode}" ]; then
    if grep -Eq '^[[:space:]]*xpack\.security\.enabled:[[:space:]]*true' "${CONF_FILE}"; then
      mode="secure"
    else
      mode="insecure"
    fi
  fi
  printf '%s' "${mode}"
}

case "${ACTION}" in
  status)
    require_root
    mode="$(current_mode)"
    echo "安全模式：${mode}"
    if [ "${mode}" = "secure" ]; then
      echo "访问协议：https://$(es_security_probe_host):${ES_HTTP_PORT}"
      echo "CA 证书：${ES_CA_CERT}"
      echo "客户端信任参数：curl --cacert ${ES_CA_CERT} --user elastic:<密码> https://$(es_security_probe_host):${ES_HTTP_PORT}/"
      if [ -f "${ES_CREDENTIALS_FILE}" ]; then
        echo "凭据文件：${ES_CREDENTIALS_FILE}（0600 root:root，含 elastic / kibana_system 密码，请妥善保管）"
      else
        warn "凭据文件缺失：${ES_CREDENTIALS_FILE}（请重新执行 secure 或检查安装日志）"
      fi
      [ -f "${ES_CA_KEY}" ] && echo "CA 私钥：${ES_CA_KEY}（0600 root:root，仅用于重签证书，请备份保管）"
    else
      echo "访问协议：http://$(es_security_probe_host):${ES_HTTP_PORT}（无认证、明文 HTTP）"
      echo "提示：insecure 模式仅适用于隔离内网/测试环境；执行 sudo bash $0 secure 可启用 TLS + 强口令"
    fi
    if command -v systemctl >/dev/null 2>&1; then
      echo "systemd 服务：$(systemctl is-active elasticsearch 2>/dev/null || true)"
    fi
    ;;
  secure|enable|enabled|insecure|disable|disabled)
    require_root
    [ -f "${SCRIPT_DIR}/es-security-lib.sh" ] || error "未找到安全库文件"
    mode="$(es_security_normalize_mode "${ACTION}")" || error "无效的安全模式：${ACTION}"
    es_security_switch_mode "${mode}"
    ;;
  *)
    error "未知动作：${ACTION}（可选 secure | insecure | status）"
    ;;
esac