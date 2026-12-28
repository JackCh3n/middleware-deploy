#!/usr/bin/env bash
# =============================================================================
# EMQX 5.8.9 裸机二进制 3 节点静态集群验证脚本
#
# 验证内容：
#   1. 三节点 MQTT 1883 TCP 可达、Dashboard 18083 HTTP 可达
#   2. 本机 emqx ctl status 正常，emqx ctl cluster status 的 running_nodes
#      同时包含 emqx1@IP1 / emqx2@IP2 / emqx3@IP3
#   3. Dashboard API 使用配置账号密码登录成功（返回 token）
#   4. 本机 emqx ctl broker stats 可读取
#   5. 若本机有 mosquitto 客户端：向 node1:1883 发布消息，从 node3:1883 订阅，
#      能收到即证明跨节点路由正常；否则打印手动验证步骤
#
# 用法（三台节点安装完成后，在任意一台以 root 执行）：
#   sudo bash verify.sh
# 环境变量（可覆盖 /etc/emqx/cluster.env 与 cluster-secret.env）：
#   EMQX_CLUSTER_NODES / EMQX_DASHBOARD_USER / EMQX_DASHBOARD_PASS /
#   EMQX_MQTT_PORT / EMQX_DASHBOARD_PORT / WAIT_TIMEOUT
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/emqx/cluster.env"
SECRET_ENV_FILE="/etc/emqx/cluster-secret.env"

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }
run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }
env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

[ "$(id -u)" -eq 0 ] || fail "verify.sh 需要 root 权限执行 emqx ctl，请使用 sudo bash $0"
command -v curl >/dev/null 2>&1 || fail "未找到 curl"

SAVED_NODES="${EMQX_CLUSTER_NODES:-}"
SAVED_USER="${EMQX_DASHBOARD_USER:-}"
SAVED_PASS="${EMQX_DASHBOARD_PASS:-}"
SAVED_MQTT="${EMQX_MQTT_PORT:-}"
SAVED_DASH="${EMQX_DASHBOARD_PORT:-}"
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
fi
if [ -f "${SECRET_ENV_FILE}" ]; then
  file_user="$(env_val EMQX_DASHBOARD_USER "${SECRET_ENV_FILE}")"
  file_pass="$(env_val EMQX_DASHBOARD_PASS "${SECRET_ENV_FILE}")"
  [ -z "${SAVED_USER}" ] && [ -n "${file_user}" ] && EMQX_DASHBOARD_USER="${file_user}"
  [ -z "${SAVED_PASS}" ] && [ -n "${file_pass}" ] && EMQX_DASHBOARD_PASS="${file_pass}"
fi
[ -n "${SAVED_NODES}" ] && EMQX_CLUSTER_NODES="${SAVED_NODES}"
[ -n "${SAVED_USER}" ] && EMQX_DASHBOARD_USER="${SAVED_USER}"
[ -n "${SAVED_PASS}" ] && EMQX_DASHBOARD_PASS="${SAVED_PASS}"
[ -n "${SAVED_MQTT}" ] && EMQX_MQTT_PORT="${SAVED_MQTT}"
[ -n "${SAVED_DASH}" ] && EMQX_DASHBOARD_PORT="${SAVED_DASH}"
EMQX_CLUSTER_NODES="${EMQX_CLUSTER_NODES:-}"
EMQX_DASHBOARD_USER="${EMQX_DASHBOARD_USER:-admin}"
EMQX_DASHBOARD_PASS="${EMQX_DASHBOARD_PASS:-}"
EMQX_MQTT_PORT="${EMQX_MQTT_PORT:-1883}"
EMQX_DASHBOARD_PORT="${EMQX_DASHBOARD_PORT:-18083}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"

[ -n "${EMQX_CLUSTER_NODES}" ] || fail "未获取到 EMQX_CLUSTER_NODES；请设置环境变量或确认 ${CLUSTER_ENV_FILE} 存在"
[ -n "${EMQX_DASHBOARD_PASS}" ] || fail "未获取到 Dashboard 密码；请设置 EMQX_DASHBOARD_PASS 或确认 ${SECRET_ENV_FILE} 存在"

IFS=',' read -r -a RAW_ITEMS <<< "${EMQX_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 3 ] || fail "EMQX_CLUSTER_NODES 需包含恰好 3 个节点：${EMQX_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=(); NODE_ATOMS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "EMQX_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}"); NODE_ATOMS+=("${name}@${ip}")
done

info "1/5 检查三节点 MQTT ${EMQX_MQTT_PORT}/tcp 与 Dashboard ${EMQX_DASHBOARD_PORT}/tcp 可达"
for i in 0 1 2; do
  name="${NODE_NAMES[$i]}"; ip="${NODE_IPS[$i]}"
  if ! run_timeout 5 bash -c "exec 3<>/dev/tcp/${ip}/${EMQX_MQTT_PORT}" 2>/dev/null; then
    fail "节点 ${name}（${ip}:${EMQX_MQTT_PORT}）MQTT 端口不可达"
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --noproxy '*' "http://${ip}:${EMQX_DASHBOARD_PORT}/" 2>/dev/null || true)"
  [ -n "${code}" ] && [ "${code}" != "000" ] || fail "节点 ${name}（${ip}:${EMQX_DASHBOARD_PORT}）Dashboard 端口不可达"
  info "${name}（${ip}）MQTT ${EMQX_MQTT_PORT} 可达，Dashboard HTTP ${code}"
done
ok "三节点 MQTT 与 Dashboard 端口均可达"

info "2/5 检查本机 EMQX 状态与 cluster status 的 running_nodes"
command -v emqx >/dev/null 2>&1 || fail "本机未找到 emqx 命令，请在 EMQX 节点上执行"
run_timeout 10 emqx ctl status || fail "emqx ctl status 失败；请检查 systemctl status emqx 与日志"
CLUSTER_OK=0; START_TS="$(date +%s)"; CST=""
while :; do
  CST="$(run_timeout 10 emqx ctl cluster status 2>&1 || true)"
  RUNNING_PART="$(printf '%s' "${CST}" | tr '\n' ' ' | sed -n 's/.*running_nodes[[:space:]]*=>[[:space:]]*\[\([^]]*\)\].*/\1/p')"
  ALL_FOUND=1
  for atom in "${NODE_ATOMS[@]}"; do
    printf '%s' "${RUNNING_PART}" | grep -Fq "'${atom}'" || { ALL_FOUND=0; break; }
  done
  if [ "${ALL_FOUND}" -eq 1 ]; then CLUSTER_OK=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
if [ "${CLUSTER_OK}" -ne 1 ]; then
  echo "----- emqx ctl cluster status -----" >&2
  printf '%s\n' "${CST}" >&2
  fail "集群 running_nodes 未在 ${WAIT_TIMEOUT} 秒内包含全部三节点（${NODE_ATOMS[*]}）；请检查节点间 4370/4369 端口、Cookie 是否一致与各节点服务状态"
fi
ok "cluster status 的 running_nodes 包含全部三节点：${NODE_ATOMS[*]}"
echo "----- emqx ctl cluster status -----"
printf '%s\n' "${CST}"

info "3/5 校验 Dashboard API 登录（${EMQX_DASHBOARD_USER}@${NODE_IPS[0]}:${EMQX_DASHBOARD_PORT}）"
LOGIN_BODY="$(printf '{"username":"%s","password":"%s"}' "${EMQX_DASHBOARD_USER}" "${EMQX_DASHBOARD_PASS}")"
LOGIN_RESP="$(curl -sS --max-time 10 --noproxy '*' -X POST \
  -H 'Content-Type: application/json' -d "${LOGIN_BODY}" \
  "http://${NODE_IPS[0]}:${EMQX_DASHBOARD_PORT}/api/v5/login" 2>/dev/null || true)"
printf '%s' "${LOGIN_RESP}" | grep -q '"token"' || fail "Dashboard API 登录失败（请确认账号密码与 ${SECRET_ENV_FILE} 一致；响应：${LOGIN_RESP:-空}）"
ok "Dashboard API 登录成功（返回 token）"

info "4/5 读取本机 broker stats"
STATS="$(run_timeout 15 emqx ctl broker stats 2>&1 || true)"
printf '%s\n' "${STATS}" | head -n 10
[ -n "${STATS}" ] || warn "broker stats 输出为空"
ok "broker stats 可读取"

info "5/5 跨节点消息路由校验（node1 发布 -> node3 订阅）"
TEST_TOPIC="t/cluster-verify/$(date +%s)"
TEST_MSG="emqx-cluster-verify-$(date +%s)-$$"
ROUTE_VERIFIED=0
if command -v mosquitto_sub >/dev/null 2>&1 && command -v mosquitto_pub >/dev/null 2>&1; then
  OUT_FILE="$(mktemp)"
  cleanup() { rm -f "${OUT_FILE}"; return 0; }
  trap cleanup EXIT
  (run_timeout 12 mosquitto_sub -h "${NODE_IPS[2]}" -p "${EMQX_MQTT_PORT}" -t "${TEST_TOPIC}" -q 1 -C 1 >"${OUT_FILE}" 2>/dev/null || true) &
  SUB_PID=$!
  sleep 2
  mosquitto_pub -h "${NODE_IPS[0]}" -p "${EMQX_MQTT_PORT}" -t "${TEST_TOPIC}" -m "${TEST_MSG}" -q 1 \
    || fail "向 ${NODE_NAMES[0]}（${NODE_IPS[0]}:${EMQX_MQTT_PORT}）发布消息失败"
  wait "${SUB_PID}" 2>/dev/null || true
  grep -Fq "${TEST_MSG}" "${OUT_FILE}" || fail "在 ${NODE_NAMES[2]}（${NODE_IPS[2]}:${EMQX_MQTT_PORT}）未收到 ${NODE_NAMES[0]} 发布的消息，跨节点路由异常"
  ok "跨节点路由正常：${NODE_NAMES[0]}:${EMQX_MQTT_PORT} 发布 -> ${NODE_NAMES[2]}:${EMQX_MQTT_PORT} 订阅收到"
  ROUTE_VERIFIED=1
else
  warn "本机未安装 mosquitto 客户端（Ubuntu: apt install -y mosquitto-clients；CentOS: yum install -y mosquitto），跳过自动跨节点路由验证"
  info "手动验证步骤："
  info "  终端1（订阅 node3）：mosquitto_sub -h ${NODE_IPS[2]} -p ${EMQX_MQTT_PORT} -t '${TEST_TOPIC}' -v -q 1"
  info "  终端2（发布 node1）：mosquitto_pub -h ${NODE_IPS[0]} -p ${EMQX_MQTT_PORT} -t '${TEST_TOPIC}' -m 'hello-cluster' -q 1"
fi

if [ "${ROUTE_VERIFIED}" -eq 1 ]; then
  info "EMQX 裸机二进制三节点集群验证通过（3 节点 MQTT/Dashboard 可达 / running_nodes 3 节点 / Dashboard API 登录成功 / 跨节点路由正常）"
else
  info "EMQX 裸机二进制三节点集群基础验证通过（3 节点 MQTT/Dashboard 可达 / running_nodes 3 节点 / Dashboard API 登录成功；跨节点路由未自动验证，请按上方步骤手工确认）"
fi