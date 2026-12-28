#!/usr/bin/env bash
# =============================================================================
# Redis 8.12.2 裸机二进制 3 节点（每节点 2 实例，3 主 3 从）集群验证脚本
#
# 验证内容：
#   1. 6 个实例（3 台 × 7000/7001）均返回 PONG
#   2. 每个实例 cluster_state=ok、slots_assigned=16384、known_nodes=6、cluster_size=3
#   3. cluster nodes 共 6 节点、3 master + 3 slave，每个 master 有槽位、
#      每个 slave 对应一个 master，且主从不在同一台机器
#   4. 跨节点写入/读取一致（node1 写，node2/node3 读），最后清理测试 key
#
# 用法（三台节点安装并建群后，在任意一台执行）：
#   bash verify.sh
# 环境变量：
#   REDIS_CLUSTER_NODES / REDIS_PASS 覆盖 cluster.env/redis.env
#   WAIT_TIMEOUT=60  等待集群收敛超时（秒）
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
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"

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

VERIFY_KEY="redis-cluster-verify:$(date +%s):$$"
cleanup() {
  rcli "${NODE_IPS[0]}" "${PORT1}" -c del "${VERIFY_KEY}" >/dev/null 2>&1 || true
  return 0
}
trap cleanup EXIT

info "1/6 检查 6 个实例 PONG"
for ip in "${NODE_IPS[@]}"; do
  for port in "${PORT1}" "${PORT2}"; do
    out="$(rcli "${ip}" "${port}" ping 2>/dev/null | tr -d '\r' || true)"
    [ "${out}" = "PONG" ] || fail "实例 ${ip}:${port} 未返回 PONG（当前：${out:-无响应}）"
  done
done
ok "6 个实例均返回 PONG"

info "2/6 等待并检查每个实例的 cluster_state=ok / 16384 slots / 6 节点 / 3 主"
START_TS="$(date +%s)"; ALL_OK=0
while :; do
  ALL_OK=1
  for ip in "${NODE_IPS[@]}"; do
    for port in "${PORT1}" "${PORT2}"; do
      ci="$(rcli "${ip}" "${port}" cluster info 2>/dev/null | tr -d '\r' || true)"
      st="$(printf '%s\n' "${ci}" | grep -E '^cluster_state:' | cut -d: -f2 || true)"
      slots="$(printf '%s\n' "${ci}" | grep -E '^cluster_slots_assigned:' | cut -d: -f2 || true)"
      known="$(printf '%s\n' "${ci}" | grep -E '^cluster_known_nodes:' | cut -d: -f2 || true)"
      size="$(printf '%s\n' "${ci}" | grep -E '^cluster_size:' | cut -d: -f2 || true)"
      if [ "${st}" != "ok" ] || [ "${slots}" != "16384" ] || [ "${known}" != "6" ] || [ "${size}" != "3" ]; then
        ALL_OK=0; break 2
      fi
    done
  done
  [ "${ALL_OK}" -eq 1 ] && break
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
if [ "${ALL_OK}" -ne 1 ]; then
  warn "最近一次实例 ${ip}:${port} cluster info："
  printf '%s\n' "${ci:-}" >&2
  fail "集群未在 ${WAIT_TIMEOUT} 秒内全部就绪（要求各实例 state=ok, slots=16384, known_nodes=6, cluster_size=3）"
fi
ok "6 个实例均 cluster_state=ok、slots=16384、known_nodes=6、cluster_size=3"

info "3/6 校验 cluster nodes 拓扑（3 master + 3 slave，主从跨机）"
NODES_OUT="$(rcli "${NODE_IPS[0]}" "${PORT1}" cluster nodes 2>/dev/null | tr -d '\r')" || fail "查询 cluster nodes 失败"
printf '%s\n' "${NODES_OUT}"
TOPO="$(printf '%s\n' "${NODES_OUT}" | awk '
  NF >= 8 {
    id=$1; addr=$2; sub(/@.*/, "", addr); ip=addr; sub(/:[0-9]+$/, "", ip)
    flags=","$3","; master=$4
    if (index(flags, ",master,") > 0 && index(flags, ",fail,") == 0 && index(flags, ",noaddr,") == 0) {
      role[id]="master"; ipof[id]=ip; masters++
      for (i=9; i<=NF; i++) {
        s=$i; if (s ~ /^\[/) continue
        if (s ~ /-/) { split(s,a,"-"); total += a[2]-a[1]+1 } else total += 1
      }
    } else if (index(flags, ",slave,") > 0 || index(flags, ",replica,") > 0) {
      role[id]="slave"; ipof[id]=ip; masterof[id]=master; slaves++
    } else {
      total += 0
    }
  }
  END {
    if (masters != 3 || slaves != 3) { printf "BAD role counts master=%d slave=%d\n", masters, slaves; exit }
    if (total != 16384) { printf "BAD slots total=%d\n", total; exit }
    bad=0
    for (id in role) if (role[id]=="slave") {
      m=masterof[id]
      if (!(m in role) || role[m] != "master") { printf "BAD slave %s master %s not master\n", id, m; bad=1 }
      else if (ipof[m] == ipof[id]) { printf "BAD slave %s shares host %s with master %s\n", id, ipof[id], m; bad=1 }
    }
    if (bad) exit
    printf "OK masters=%d slaves=%d slots=%d\n", masters, slaves, total
  }')"
printf '%s\n' "${TOPO}" | grep -q '^OK ' || fail "拓扑校验失败：${TOPO}"
TOTAL_LINES="$(printf '%s\n' "${NODES_OUT}" | grep -c . || true)"
[ "${TOTAL_LINES}" -eq 6 ] || fail "cluster nodes 行数=${TOTAL_LINES}，期望 6"
ok "拓扑正确：${TOPO}"

info "4/6 跨节点写入/读取校验（node1 写 -> node2/node3 读）"
VERIFY_VAL="redis-cluster-verify-$(date +%s)-$$"
SET_OUT="$(rcli "${NODE_IPS[0]}" "${PORT1}" -c set "${VERIFY_KEY}" "${VERIFY_VAL}" 2>/dev/null | tr -d '\r' || true)"
[ "${SET_OUT}" = "OK" ] || fail "通过 ${NODE_NAMES[0]} 写入失败（返回：${SET_OUT:-空}）"
READ_SPECS=("${NODE_IPS[1]}:${PORT1}" "${NODE_IPS[2]}:${PORT2}")
for spec in "${READ_SPECS[@]}"; do
  rip="${spec%%:*}"; rport="${spec##*:}"
  val="$(rcli "${rip}" "${rport}" -c --raw get "${VERIFY_KEY}" 2>/dev/null | tr -d '\r' || true)"
  [ "${val}" = "${VERIFY_VAL}" ] || fail "从 ${rip}:${rport} 读取不一致：期望 ${VERIFY_VAL}，实际 ${val:-空}"
  info "${NODE_NAMES[0]}:${PORT1} 写入 -> ${rip}:${rport} 读取一致"
done
ok "跨节点读写一致"

info "5/6 清理测试 key"
rcli "${NODE_IPS[0]}" "${PORT1}" -c del "${VERIFY_KEY}" >/dev/null || fail "删除测试 key 失败"
ok "测试 key 已删除：${VERIFY_KEY}"

info "6/6 结果汇总"
ok "Redis ${REDIS_VERSION:-8.12.2} 裸机二进制 3 节点（3 主 3 从）集群验证通过（6 实例 PONG / cluster_state:ok / 16384 slots / 3 主 3 从跨机 / 跨节点读写一致）"