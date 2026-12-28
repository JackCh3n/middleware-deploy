#!/usr/bin/env bash
# =============================================================================
# Redis 裸机二进制 3 节点（每节点 2 实例，3 主 3 从）集群 —— 建群脚本
# 三台节点全部安装完成后，在任意一台节点执行一次：
#   bash create-cluster.sh
# 或：./manage.sh cluster-binary create
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/redis-cluster/cluster.env"
ENV_FILE="/etc/redis-cluster/redis.env"
REDIS_CLI="${REDIS_CLI:-/usr/local/redis/bin/redis-cli}"
command -v "${REDIS_CLI}" >/dev/null 2>&1 || REDIS_CLI="$(command -v redis-cli 2>/dev/null || true)"

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

[ -x "${REDIS_CLI}" ] || fail "未找到 redis-cli（期望 /usr/local/redis/bin/redis-cli 或 PATH 中 redis-cli）"
SAVED_NODES="${REDIS_CLUSTER_NODES:-}"
SAVED_PASS="${REDIS_PASS:-}"
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
fi
if [ -f "${ENV_FILE}" ]; then
  saved_pass_file="$(env_val REDISCLI_AUTH "${ENV_FILE}")"
  [ -z "${SAVED_PASS}" ] && [ -n "${saved_pass_file}" ] && REDIS_PASS="${saved_pass_file}"
fi
[ -n "${SAVED_NODES}" ] && REDIS_CLUSTER_NODES="${SAVED_NODES}"
REDIS_CLUSTER_NODES="${REDIS_CLUSTER_NODES:-}"
REDIS_PASS="${SAVED_PASS:-${REDIS_PASS:-}}"
REDIS_BASE_PORT="${REDIS_BASE_PORT:-7000}"
REDIS_CLUSTER_TIMEOUT="${REDIS_CLUSTER_TIMEOUT:-60}"

[ -n "${REDIS_CLUSTER_NODES}" ] || fail "未获取到 REDIS_CLUSTER_NODES；请设置环境变量或确认 ${CLUSTER_ENV_FILE} 存在"
[ -n "${REDIS_PASS}" ] || fail "未获取到 Redis 密码；请设置 REDIS_PASS 或确认 ${ENV_FILE} 存在"
printf '%s' "${REDIS_BASE_PORT}" | grep -Eq '^[0-9]+$' || fail "REDIS_BASE_PORT 非法：${REDIS_BASE_PORT}"
PORT1="${REDIS_BASE_PORT}"; PORT2=$((REDIS_BASE_PORT + 1))

IFS=',' read -r -a RAW_ITEMS <<< "${REDIS_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 3 ] || fail "REDIS_CLUSTER_NODES 需包含恰好 3 个节点：${REDIS_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "REDIS_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}")
done

rcli() {  # $1=IP $2=PORT 其余为 redis-cli 参数
  local ip="$1" port="$2"; shift 2
  "${REDIS_CLI}" -h "${ip}" -p "${port}" -a "${REDIS_PASS}" --no-auth-warning "$@"
}

info "1/4 检查 6 个 Redis 实例是否均返回 PONG（${PORT1}/${PORT2}）"
for ip in "${NODE_IPS[@]}"; do
  for port in "${PORT1}" "${PORT2}"; do
    out="$(rcli "${ip}" "${port}" ping 2>/dev/null | tr -d '\r' || true)"
    [ "${out}" = "PONG" ] || fail "实例 ${ip}:${port} 未返回 PONG（当前：${out:-无响应}）；请先在三台节点完成 install-redis-node.sh 并检查防火墙"
    info "${ip}:${port} PONG"
  done
done
ok "6 个实例均存活"

info "2/4 检查集群是否已初始化"
N1_IP="${NODE_IPS[0]}"
info_out="$(rcli "${N1_IP}" "${PORT1}" cluster info 2>/dev/null | tr -d '\r' || true)"
state="$(printf '%s\n' "${info_out}" | grep -E '^cluster_state:' | cut -d: -f2 || true)"
known="$(printf '%s\n' "${info_out}" | grep -E '^cluster_known_nodes:' | cut -d: -f2 || true)"
assigned="$(printf '%s\n' "${info_out}" | grep -E '^cluster_slots_assigned:' | cut -d: -f2 || true)"
if [ "${state}" = "ok" ] && [ "${known}" = "6" ]; then
  ok "集群已初始化（cluster_state=ok，known_nodes=6，slots=${assigned}），无需重复建群"
  rcli "${N1_IP}" "${PORT1}" cluster nodes || true
  exit 0
fi
if [ "${known:-1}" != "1" ] && [ "${known:-1}" != "0" ]; then
  fail "节点 ${N1_IP}:${PORT1} 已存在集群配置（known_nodes=${known:-?}, state=${state:-?}），疑似部分初始化；请检查各节点 cluster nodes 后手工处理，避免覆盖元数据"
fi

info "3/4 创建 3 主 3 从集群（--cluster-replicas 1）"
CREATE_NODES=(
  "${NODE_IPS[0]}:${PORT1}"
  "${NODE_IPS[1]}:${PORT1}"
  "${NODE_IPS[2]}:${PORT1}"
  "${NODE_IPS[1]}:${PORT2}"
  "${NODE_IPS[2]}:${PORT2}"
  "${NODE_IPS[0]}:${PORT2}"
)
info "节点顺序（前 3 个为主节点候选，后 3 个为副本候选）：${CREATE_NODES[*]}"
"${REDIS_CLI}" -a "${REDIS_PASS}" --no-auth-warning --cluster create "${CREATE_NODES[@]}" \
  --cluster-replicas 1 --cluster-yes || fail "redis-cli --cluster create 执行失败；请检查节点间 ${PORT1}/${PORT2} 与总线端口 $((PORT1 + 10000))/$((PORT2 + 10000)) 是否互通（含防火墙）"

info "4/4 等待集群状态变为 ok（最多 ${REDIS_CLUSTER_TIMEOUT} 秒）"
START_TS="$(date +%s)"; CLUSTER_OK=0
while :; do
  info_out="$(rcli "${N1_IP}" "${PORT1}" cluster info 2>/dev/null | tr -d '\r' || true)"
  state="$(printf '%s\n' "${info_out}" | grep -E '^cluster_state:' | cut -d: -f2 || true)"
  assigned="$(printf '%s\n' "${info_out}" | grep -E '^cluster_slots_assigned:' | cut -d: -f2 || true)"
  known="$(printf '%s\n' "${info_out}" | grep -E '^cluster_known_nodes:' | cut -d: -f2 || true)"
  if [ "${state}" = "ok" ] && [ "${assigned}" = "16384" ] && [ "${known}" = "6" ]; then
    CLUSTER_OK=1; break
  fi
  [ $(( $(date +%s) - START_TS )) -ge "${REDIS_CLUSTER_TIMEOUT}" ] && break
  sleep 2
done
if [ "${CLUSTER_OK}" -ne 1 ]; then
  echo "----- cluster info -----" >&2
  printf '%s\n' "${info_out}" >&2
  fail "集群在 ${REDIS_CLUSTER_TIMEOUT} 秒内未收敛（state=${state:-?}, slots=${assigned:-?}, known_nodes=${known:-?}）"
fi
ok "集群创建成功：cluster_state=ok，16384 slots 全部分配，6 节点"
echo "----- cluster nodes -----"
rcli "${N1_IP}" "${PORT1}" cluster nodes || true
info "后续请执行验证：bash ${SCRIPT_DIR}/verify.sh（或 ./manage.sh cluster-binary verify）"