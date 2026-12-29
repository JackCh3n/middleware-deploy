#!/usr/bin/env bash
# =============================================================================
# Kibana 9.6.0 裸机单机 —— 本机运维入口
# 由 ../manage.sh single <动作> 转发调用
# 动作：deploy | status | start | stop | restart | verify | upgrade <版本> | logs
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${KIBANA_CONF_FILE:-/etc/kibana/kibana.yml}"
SERVICE="kibana"
KIBANA_HOME="${KIBANA_HOME:-/opt/kibana}"
DEFAULT_WAIT_TIMEOUT=300
SAVED_PORT="${KIBANA_PORT:-}"
SAVED_HOST="${KIBANA_HOST:-}"
SAVED_ES_URL="${KIBANA_ES_URL:-}"

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

usage() {
  cat <<'EOF'
用法：./manage.sh single <动作> [参数] [-y]

形态：
  single   裸机单机（01-standalone，systemd 服务 kibana，/opt/kibana + /etc/kibana，
           默认监听 0.0.0.0:5601，需要可访问的 Elasticsearch 9.6.0，默认 http://127.0.0.1:9200）

动作：
  deploy                  执行 install-kibana.sh 安装/重装本机 Kibana（需 root）
  status                  查看 systemd 状态、配置摘要、/api/status 与 ES 集群 health
  start | stop | restart  启停 kibana 服务（start/restart 后等待 /api/status available）
  verify                  验证 systemd active + /api/status available + ES 连通/health
  upgrade <版本>          打印裸机手动升级步骤（不自动执行）
  logs                    跟踪 journald 日志（journalctl -u kibana -n 100 -f）

参数：
  <版本>     形如 9.7.0 或 v9.7.0（升级前需准备对应版本官方 tarball；非 9.6.0 需配合
             KIBANA_SHA512 或 KIBANA_SKIP_CHECKSUM=1）
  -y         兼容全局参数，位置不限（本形态当前无需交互确认）

示例：
  sudo ./manage.sh single deploy
  ./manage.sh single status
  ./manage.sh single verify
  ./manage.sh single restart
  ./manage.sh single upgrade 9.7.0
  ./manage.sh single logs
EOF
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"
}

load_config() {
  local conf_port="" conf_host="" conf_data="" conf_es_line="" conf_user="" conf_pass="" conf_ca=""
  if [ -f "${CONF_FILE}" ]; then
    conf_port="$(sed -n 's/^server\.port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "${CONF_FILE}" | head -n 1 | tr -d '\r' || true)"
    conf_host="$(sed -n 's/^server\.host:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" || true)"
    conf_data="$(sed -n 's/^path\.data:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' || true)"
    conf_es_line="$(sed -n 's/^elasticsearch\.hosts:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r' || true)"
    conf_user="$(sed -n 's/^elasticsearch\.username:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g' -e 's/\\\\/\\/g' || true)"
    conf_pass="$(sed -n 's/^elasticsearch\.password:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e 's/\\"/"/g' -e 's/\\\\/\\/g' || true)"
    conf_ca="$(sed -n 's/^elasticsearch\.ssl\.certificateAuthorities:[[:space:]]*//p' "${CONF_FILE}" | grep -oE '/[^"]+' | head -n 1 | tr -d '\r' || true)"
  fi
  KIBANA_PORT="${SAVED_PORT:-${conf_port:-5601}}"
  KIBANA_HOST="${SAVED_HOST:-${conf_host:-0.0.0.0}}"
  KIBANA_DATA_DIR="${KIBANA_DATA_DIR:-${conf_data:-/var/lib/kibana}}"
  ES_HOSTS_MANAGE=()
  if [ -n "${SAVED_ES_URL}" ]; then
    ES_HOSTS_MANAGE=("${SAVED_ES_URL}")
  elif [ -n "${conf_es_line}" ]; then
    while IFS= read -r es_url; do
      [ -n "${es_url}" ] && ES_HOSTS_MANAGE+=("${es_url}")
    done < <(printf '%s' "${conf_es_line}" | grep -oE 'https?://[^",[:space:]]+' || true)
  fi
  [ "${#ES_HOSTS_MANAGE[@]}" -gt 0 ] || ES_HOSTS_MANAGE=(http://127.0.0.1:9200)
  KIBANA_ES_URL="${ES_HOSTS_MANAGE[0]%/}"
  KIBANA_ES_USERNAME="${KIBANA_ES_USERNAME:-${conf_user:-}}"
  KIBANA_ES_PASSWORD="${KIBANA_ES_PASSWORD:-${conf_pass:-}}"
  KIBANA_ES_CA_CERT="${KIBANA_ES_CA_CERT:-${conf_ca:-}}"
  case "${KIBANA_HOST}" in
    0.0.0.0|"") PROBE_HOST="127.0.0.1" ;;
    *)          PROBE_HOST="${KIBANA_HOST}" ;;
  esac
  PROBE_BASE="http://${PROBE_HOST}:${KIBANA_PORT}"
  WAIT_TIMEOUT="${WAIT_TIMEOUT:-${KIBANA_WAIT_TIMEOUT:-${DEFAULT_WAIT_TIMEOUT}}}"
}

require_curl() {
  command -v curl >/dev/null 2>&1 || die "未找到 curl，无法执行状态查询/验证"
}

kibana_api_status() {
  run_timeout 20 curl -fsS --noproxy '*' --max-time 10 "${PROBE_BASE}/api/status" 2>/dev/null
}

api_status_available() {
  printf '%s' "${1:-}" | grep -Eq '"level"[[:space:]]*:[[:space:]]*"available"'
}

es_get() {  # $1=路径，依次尝试配置中的 ES 地址，输出首个成功响应体；全部失败返回非 0
  local path="$1" base body
  local -a opts=(-fsS --noproxy '*' --max-time 15)
  if [ -n "${KIBANA_ES_CA_CERT}" ] && [ -f "${KIBANA_ES_CA_CERT}" ]; then
    opts+=(--cacert "${KIBANA_ES_CA_CERT}")
  fi
  if [ -n "${KIBANA_ES_USERNAME}" ]; then
    opts+=(--user "${KIBANA_ES_USERNAME}:${KIBANA_ES_PASSWORD}")
  fi
  for base in "${ES_HOSTS_MANAGE[@]}"; do
    if body="$(run_timeout 20 curl "${opts[@]}" "${base%/}${path}" 2>/dev/null)"; then
      printf '%s' "${body}"
      return 0
    fi
  done
  return 1
}

json_status() {
  printf '%s' "$1" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1
}

json_version_number() {
  printf '%s' "$1" | grep -oE '"number"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -E 's/.*"([^"]*)"$/\1/' || true
}

kibana_version() {
  local ver=""
  if [ -f "${KIBANA_HOME}/package.json" ]; then
    ver="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${KIBANA_HOME}/package.json" | head -n 1 || true)"
  fi
  printf '%s' "${ver:-未知}"
}

service_active() {
  systemctl is-active --quiet "${SERVICE}" 2>/dev/null
}

wait_ready() {
  local timeout="${1:-${WAIT_TIMEOUT}}" start now body=""
  start="$(date +%s)"
  while :; do
    if service_active; then
      if body="$(kibana_api_status)"; then
        if api_status_available "${body}"; then
          return 0
        fi
      fi
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待 Kibana 就绪超时（${timeout} 秒，systemd=$(systemctl is-active "${SERVICE}" 2>/dev/null || true)，/api/status 未返回 available）" >&2
      return 1
    fi
    sleep 2
  done
}

ACTION="${1:-}"
ARG1="${2:-}"
case "${ACTION}" in
  ""|help|-h|--help) usage; exit 0 ;;
esac
load_config
require_root
require_curl

case "${ACTION}" in
  deploy)
    [ -f "${SCRIPT_DIR}/install-kibana.sh" ] || die "未找到 ${SCRIPT_DIR}/install-kibana.sh"
    log_info "执行 ${SCRIPT_DIR}/install-kibana.sh 安装裸机单机 Kibana"
    bash "${SCRIPT_DIR}/install-kibana.sh"
    log_ok "裸机单机 Kibana 部署完成"
    ;;
  status)
    failed=0
    [ -f "${CONF_FILE}" ] || die "未找到配置文件 ${CONF_FILE}（请先执行 ./manage.sh single deploy）"
    systemctl status "${SERVICE}" --no-pager -l 2>&1 || failed=1
    echo "----- 本机配置 / 版本 / /api/status / ES 联调 -----"
    echo "Kibana 版本：$(kibana_version)"
    echo "监听地址：${KIBANA_HOST}:${KIBANA_PORT}；数据目录：${KIBANA_DATA_DIR}"
    echo "Elasticsearch：${KIBANA_ES_URL}"
    if ! service_active; then
      echo "systemd 服务 ${SERVICE} 未处于 active"
      failed=1
    fi
    if api_body="$(kibana_api_status)"; then
      printf '%s\n' "${api_body}"
      if ! api_status_available "${api_body}"; then
        echo "Kibana /api/status 未返回 overall level=available"
        failed=1
      fi
    else
      echo "Kibana /api/status 访问失败（${PROBE_BASE}/api/status）"
      failed=1
    fi
    if es_health="$(es_get "/_cluster/health")"; then
      printf '%s\n' "${es_health}"
      es_status="$(json_status "${es_health}")"
      case "${es_status}" in
        green|yellow) ;;
        *) echo "Elasticsearch 集群 health 异常：${es_status:-未知}"; failed=1 ;;
      esac
    else
      echo "访问 Elasticsearch 集群 health 失败（${KIBANA_ES_URL}/_cluster/health；若 ES 开启安全认证，请设置 KIBANA_ES_USERNAME/KIBANA_ES_PASSWORD/KIBANA_ES_CA_CERT 后重试）"
      failed=1
    fi
    if [ "${failed}" -eq 1 ]; then
      die "裸机单机 Kibana 未运行或状态异常（排查：systemctl status kibana --no-pager && journalctl -u kibana -n 100 --no-pager）"
    fi
    log_ok "裸机单机 Kibana 运行正常"
    ;;
  start|stop|restart)
    if [ ! -f "${CONF_FILE}" ]; then
      die "未找到配置文件 ${CONF_FILE}（请先执行 ./manage.sh single deploy）"
    fi
    log_info "执行 systemctl ${ACTION} ${SERVICE}"
    systemctl "${ACTION}" "${SERVICE}" || die "systemctl ${ACTION} ${SERVICE} 失败"
    if [ "${ACTION}" != "stop" ]; then
      log_sub "等待 /api/status overall available（最多 ${WAIT_TIMEOUT} 秒）..."
      wait_ready "${WAIT_TIMEOUT}" \
        || die "服务已执行 ${ACTION}，但 /api/status 未在 ${WAIT_TIMEOUT} 秒内返回 available（排查：journalctl -u kibana -n 100 --no-pager）"
      log_ok "本机 Kibana 已启动并就绪（${PROBE_BASE}）"
    else
      log_ok "本机 Kibana 已停止"
    fi
    ;;
  verify)
    [ -f "${CONF_FILE}" ] || die "未找到配置文件 ${CONF_FILE}（请先执行 ./manage.sh single deploy）"
    log_info "裸机单机 Kibana 验证：systemd + /api/status + ES 连通/health"
    service_active || die "systemd 服务 ${SERVICE} 未处于 active 状态（当前：$(systemctl is-active "${SERVICE}" 2>/dev/null || echo unknown)）"
    api_body="$(kibana_api_status)" || die "无法访问 ${PROBE_BASE}/api/status（或 HTTP 状态码非 200）"
    printf '%s\n' "${api_body}"
    api_status_available "${api_body}" || die "Kibana /api/status 未返回 overall level=available"
    log_sub "/api/status HTTP 200 且包含 level=available"

    es_root="$(es_get "/")" \
      || die "无法访问 Elasticsearch 根端点 ${KIBANA_ES_URL}/（请确认 ES 已启动；若开启安全认证，请设置 KIBANA_ES_USERNAME/KIBANA_ES_PASSWORD/KIBANA_ES_CA_CERT）"
    es_ver="$(json_version_number "${es_root}")"
    log_sub "Elasticsearch 根端点访问成功（版本：${es_ver:-未知}）"

    es_health="$(es_get "/_cluster/health")" \
      || die "无法访问 Elasticsearch 集群健康接口 ${KIBANA_ES_URL}/_cluster/health"
    printf '%s\n' "${es_health}"
    es_status="$(json_status "${es_health}")"
    case "${es_status}" in
      green|yellow) ;;
      *) die "Elasticsearch 集群 health 异常：${es_status:-未知}（要求非 red）" ;;
    esac
    log_sub "ES 集群 health：${es_status}（非 red）"
    log_ok "裸机单机 Kibana 验证通过（systemd active / /api/status overall available / ES 连通且 health ${es_status}）"
    ;;
  upgrade)
    [ -n "${ARG1}" ] || die "用法：./manage.sh single upgrade <版本>，例如：./manage.sh single upgrade 9.7.0"
    ver="${ARG1#v}"
    printf '%s' "${ver}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$' \
      || die "版本号格式应为 X.Y.Z（例如 9.7.0 或 v9.7.0），当前输入：${ARG1}"
    arch="$(uname -m)"
    case "${arch}" in
      x86_64|amd64|x64) arch="x86_64" ;;
      aarch64|arm64)    arch="aarch64" ;;
      *)                arch="<x86_64|aarch64>" ;;
    esac
    cat <<EOF
[INFO] Kibana 裸机单机升级到 ${ver}（当前版本：$(kibana_version)，当前配置：${CONF_FILE}）：
  1. 备份当前安装与配置（数据目录 ${KIBANA_DATA_DIR} 建议一并备份）：
       sudo systemctl stop kibana
       sudo cp -a /opt/kibana /opt/kibana.bak-$(date +%Y%m%d%H%M%S)
       sudo cp -a /etc/kibana /etc/kibana.bak-$(date +%Y%m%d%H%M%S)
  2. 准备目标版本官方 tarball：kibana-${ver}-linux-${arch}.tar.gz
     官方下载页：https://www.elastic.co/downloads/kibana（选择 Linux ${arch}）
     直接下载地址：https://artifacts.elastic.co/downloads/kibana/kibana-${ver}-linux-${arch}.tar.gz；
     放到 /usr/local/src/ 或本目录，或用 KIBANA_TARBALL=/path/... 指定；
     非 9.6.0 未内置 SHA512，请设置 KIBANA_SHA512=<128位hex> 或 KIBANA_SKIP_CHECKSUM=1（仍做 tar 完整性检查）；
  3. 确认 Elasticsearch 健康且版本与目标 Kibana 兼容（建议先升级 ES；Kibana 版本不应高于 ES）；
  4. 执行安装脚本（保留 ${KIBANA_DATA_DIR} 数据，但会按模板重新生成 ${CONF_FILE}；
     如使用 ES 认证/CA/自定义 ES 地址/加密密钥，请带上原环境变量）：
       sudo KIBANA_VER=${ver} KIBANA_TARBALL=/path/kibana-${ver}-linux-${arch}.tar.gz \\
            [KIBANA_ES_HOSTS=... KIBANA_ES_USERNAME=... KIBANA_ES_PASSWORD=... KIBANA_ES_CA_CERT=...] \\
            bash ${SCRIPT_DIR}/install-kibana.sh
  5. 验证：./manage.sh single verify
  6. 回滚：sudo systemctl stop kibana；恢复升级前备份的 /opt/kibana、/etc/kibana（必要时数据目录），再 sudo systemctl start kibana 并执行 ./manage.sh single verify。
[WARN] 升级前请核对 Elastic 官方 Kibana 9.x 兼容矩阵与版本说明，并确认 ES 已先运行。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  logs)
    [ -f "${CONF_FILE}" ] || die "未找到配置文件 ${CONF_FILE}（请先执行 ./manage.sh single deploy）"
    log_info "跟踪 Kibana 日志：journalctl -u ${SERVICE} -n 100 -f（Ctrl+C 退出）"
    journalctl -u "${SERVICE}" -n 100 -f
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | status | start | stop | restart | verify | upgrade | logs）"
    ;;
esac