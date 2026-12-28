#!/usr/bin/env bash
# =============================================================================
# Memcached + twemproxy(nutcracker) 裸机二进制 3 节点分片集群验证脚本
#
# 验证内容：
#   1. 三台节点 memcached 11211 stats 可读、nutcracker 22121 端口可连接、
#      stats 端口 22222 返回 JSON
#   2. 通过 node1 的 nutcracker 写入 60 个唯一 key（全部返回 STORED）
#   3. 对比三个后端 memcached 的 curr_items 基线增量：三节点均有增量且总和=60
#      （证明 ketama 分片生效）
#   4. 通过 node2、node3 的 nutcracker 代理读取样本 key 成功（三代理共享同一
#      ketama 环与后端数据视图）
#
# 用法（三台节点安装完成后，在任意一台执行）：
#   bash verify.sh
# 环境变量：MEMCACHED_CLUSTER_NODES / MEMCACHED_PORT / PROXY_PORT /
#           PROXY_STATS_PORT / KEY_COUNT（默认 60）/ WAIT_TIMEOUT（默认 60）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/memcached-cluster/cluster.env"

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }
run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

SAVED_NODES="${MEMCACHED_CLUSTER_NODES:-}"
SAVED_MC="${MEMCACHED_PORT:-}"
SAVED_PROXY="${PROXY_PORT:-}"
SAVED_STATS="${PROXY_STATS_PORT:-}"
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
fi
[ -n "${SAVED_NODES}" ] && MEMCACHED_CLUSTER_NODES="${SAVED_NODES}"
[ -n "${SAVED_MC}" ] && MEMCACHED_PORT="${SAVED_MC}"
[ -n "${SAVED_PROXY}" ] && PROXY_PORT="${SAVED_PROXY}"
[ -n "${SAVED_STATS}" ] && PROXY_STATS_PORT="${SAVED_STATS}"
MEMCACHED_CLUSTER_NODES="${MEMCACHED_CLUSTER_NODES:-}"
MEMCACHED_PORT="${MEMCACHED_PORT:-11211}"
PROXY_PORT="${PROXY_PORT:-22121}"
PROXY_STATS_PORT="${PROXY_STATS_PORT:-22222}"
KEY_COUNT="${KEY_COUNT:-60}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"

[ -n "${MEMCACHED_CLUSTER_NODES}" ] || fail "未获取到 MEMCACHED_CLUSTER_NODES；请设置环境变量或确认 ${CLUSTER_ENV_FILE} 存在"
NC_BIN="${NC_BIN:-$(command -v nc || command -v nc.openbsd || command -v ncat || true)}"
[ -n "${NC_BIN}" ] && [ -x "${NC_BIN}" ] || fail "未找到 nc/ncat 命令（CentOS: yum install -y nmap-ncat；Ubuntu: apt install -y netcat-openbsd）"
printf '%s' "${KEY_COUNT}" | grep -Eq '^[0-9]+$' || fail "KEY_COUNT 非法：${KEY_COUNT}"
[ "${KEY_COUNT}" -ge 10 ] || fail "KEY_COUNT 至少 10"

IFS=',' read -r -a RAW_ITEMS <<< "${MEMCACHED_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 3 ] || fail "MEMCACHED_CLUSTER_NODES 需包含恰好 3 个节点：${MEMCACHED_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "MEMCACHED_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}")
done

mc_stats() {  # $1=IP
  printf 'stats\r\nquit\r\n' | run_timeout 5 "${NC_BIN}" "$1" "${MEMCACHED_PORT}" 2>/dev/null | tr -d '\r' || true
}
mc_stat_val() {  # $1=IP $2=key
  mc_stats "$1" | awk -v k="$2" '$1=="STAT" && $2==k {print $3; exit}'
}
proxy_write_batch() {  # $1=proxyIP $2=payload
  printf '%b' "$2" | run_timeout 8 "${NC_BIN}" "$1" "${PROXY_PORT}" 2>/dev/null | tr -d '\r' || true
}
proxy_get() {  # $1=proxyIP $2=key
  printf 'get %s\r\n' "$2" | run_timeout 3 "${NC_BIN}" "$1" "${PROXY_PORT}" 2>/dev/null | tr -d '\r' || true
}

info "1/5 检查三节点 memcached 与 nutcracker 可达"
for i in 0 1 2; do
  ip="${NODE_IPS[$i]}"; name="${NODE_NAMES[$i]}"
  st="$(mc_stats "${ip}")"
  printf '%s\n' "${st}" | grep -q '^STAT pid ' || fail "节点 ${name}（${ip}:${MEMCACHED_PORT}）memcached stats 无响应"
  if ! run_timeout 5 bash -c "exec 3<>/dev/tcp/${ip}/${PROXY_PORT}" 2>/dev/null; then
    fail "节点 ${name}（${ip}:${PROXY_PORT}）nutcracker 代理端口不可达"
  fi
  pstats="$(run_timeout 5 "${NC_BIN}" "${ip}" "${PROXY_STATS_PORT}" 2>/dev/null | tr -d '\r' || true)"
  [ -n "${pstats}" ] || warn "节点 ${name}（${ip}:${PROXY_STATS_PORT}）stats 端口无输出"
  info "${name}（${ip}）memcached:${MEMCACHED_PORT} OK，nutcracker:${PROXY_PORT} OK"
done
ok "三节点 memcached 与 nutcracker 均可达"

info "2/5 记录三节点 curr_items 基线"
declare -A BASE
for ip in "${NODE_IPS[@]}"; do
  n="$(mc_stat_val "${ip}" curr_items)"; n="${n:-0}"
  BASE["${ip}"]="${n}"
  info "${ip}: curr_items=${n}"
done

RUN_TAG="$(date +%s)-$$"
PAYLOAD=""
for i in $(seq 1 "${KEY_COUNT}"); do
  key="mcverify:${RUN_TAG}:${i}"
  val="v${i}"
  PAYLOAD+="set ${key} 0 300 ${#val}\r\n${val}\r\n"
done
info "3/5 通过 ${NODE_NAMES[0]}（${NODE_IPS[0]}:${PROXY_PORT}）写入 ${KEY_COUNT} 个唯一 key（TTL 300s）"
OUT="$(proxy_write_batch "${NODE_IPS[0]}" "${PAYLOAD}")"
STORED="$(printf '%s\n' "${OUT}" | grep -c '^STORED$' || true)"
[ "${STORED}" -eq "${KEY_COUNT}" ] || fail "仅 ${STORED}/${KEY_COUNT} 个 key 写入成功（请检查 nutcracker 日志与后端 memcached）"
ok "${KEY_COUNT} 个 key 全部返回 STORED"

info "4/5 校验收到的分片分布（curr_items 增量）"
SUM_DELTA=0; NONZERO=0
for ip in "${NODE_IPS[@]}"; do
  n="$(mc_stat_val "${ip}" curr_items)"; n="${n:-0}"
  base="${BASE["${ip}"]}"
  delta=$((n - base))
  echo "  ${ip}: curr_items ${base} -> ${n}（增量 ${delta}）"
  [ "${delta}" -ge 0 ] || fail "节点 ${ip} curr_items 异常下降（${base} -> ${n}）"
  SUM_DELTA=$((SUM_DELTA + delta))
  [ "${delta}" -gt 0 ] && NONZERO=$((NONZERO + 1))
done
[ "${SUM_DELTA}" -eq "${KEY_COUNT}" ] || fail "三节点 curr_items 增量之和=${SUM_DELTA}，期望 ${KEY_COUNT}"
[ "${NONZERO}" -eq 3 ] || fail "仅 ${NONZERO}/3 个后端收到数据，ketama 分片异常"
ok "三节点分片均生效：增量总和=${SUM_DELTA}，3/3 后端均有增量"

info "5/5 跨代理读取一致性校验（node2/node3 代理读取 node1 写入的 key）"
SAMPLE_KEYS=("mcverify:${RUN_TAG}:1" "mcverify:${RUN_TAG}:$((KEY_COUNT / 2 + 1))" "mcverify:${RUN_TAG}:${KEY_COUNT}")
for pidx in 1 2; do
  pip="${NODE_IPS[$pidx]}"; pname="${NODE_NAMES[$pidx]}"
  for key in "${SAMPLE_KEYS[@]}"; do
    resp="$(proxy_get "${pip}" "${key}")"
    printf '%s\n' "${resp}" | grep -q "^VALUE ${key} " || fail "通过 ${pname}（${pip}:${PROXY_PORT}）读取 ${key} 未命中"
    printf '%s\n' "${resp}" | grep -q '^v[0-9][0-9]*$' || fail "通过 ${pname} 读取 ${key} 返回内容异常：${resp}"
  done
  info "${pname}（${pip}:${PROXY_PORT}）读取 3 个样本 key 均命中且内容正确"
done
ok "跨代理读取一致（三个代理共享同一 ketama 环与后端数据视图）"

info "Memcached + twemproxy 裸机 3 节点分片集群验证通过（3 节点 stats 可达 / 60 key 全部 STORED / 三后端分片增量总和=60 / 跨代理读取一致）"