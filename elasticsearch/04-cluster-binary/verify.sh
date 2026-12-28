#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 裸机二进制三节点集群验证脚本
#
# 验证内容：
#   1. 三节点 HTTP 端口均可达，_cat/nodes 包含 es1/es2/es3 共 3 节点
#   2. _cluster/health number_of_nodes=3 且 status 非 red
#   3. 创建 3 主分片 1 副本测试索引，等待 health=green 且 STARTED 分片数=6
#   4. 跨节点写入/读取一致（node1 写 node2/node3 读），最后删除测试索引
#
# 用法（三台节点都安装完成后在任意一台执行）：
#   bash verify.sh
# 环境变量：
#   ES_CLUSTER_NODES="es1=IP1,es2=IP2,es3=IP3"  覆盖 /etc/elasticsearch/cluster.env
#   WAIT_TIMEOUT=120  等待集群/索引收敛超时（秒）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/elasticsearch/cluster.env"
SAVED_NODES="${ES_CLUSTER_NODES:-}"
SAVED_NODE_NAME="${ES_NODE_NAME:-}"

if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
fi
[ -n "${SAVED_NODES}" ] && ES_CLUSTER_NODES="${SAVED_NODES}"
[ -n "${SAVED_NODE_NAME}" ] && ES_NODE_NAME="${SAVED_NODE_NAME}"
ES_CLUSTER_NODES="${ES_CLUSTER_NODES:-}"
ES_HTTP_PORT="${ES_HTTP_PORT:-9200}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
fail()  { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }
json_string_field() { printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }
json_number_field() { printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1; }

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

[ -n "${ES_CLUSTER_NODES}" ] || fail "未获取到 ES_CLUSTER_NODES；请设置环境变量或确认 ${CLUSTER_ENV_FILE} 存在（先执行 install-es-node.sh）"
command -v curl >/dev/null 2>&1 || fail "未找到 curl，请先安装 curl"
command -v awk >/dev/null 2>&1 || fail "未找到 awk"

IFS=',' read -r -a RAW_ITEMS <<< "${ES_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 3 ] || fail "ES_CLUSTER_NODES 需包含恰好 3 个节点：${ES_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "ES_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}")
done

es_request() {  # $1=IP $2=method $3=path [body]
  local ip="$1" method="$2" path="$3" body="${4:-}"
  if [ -n "${body}" ]; then
    run_timeout 25 curl -fsS --noproxy '*' -X "${method}" -H 'Content-Type: application/json' \
      -d "${body}" "http://${ip}:${ES_HTTP_PORT}${path}"
  else
    run_timeout 25 curl -fsS --noproxy '*' -X "${method}" "http://${ip}:${ES_HTTP_PORT}${path}"
  fi
}

INDEX="" ; INDEX_CREATED=0
cleanup() {
  if [ "${INDEX_CREATED}" -eq 1 ] && [ -n "${INDEX}" ]; then
    es_request "${NODE_IPS[0]}" DELETE "/${INDEX}" >/dev/null 2>&1 || true
    INDEX_CREATED=0
  fi
  return 0
}
trap cleanup EXIT

info "1/6 检查三节点 HTTP 可达性"
for i in 0 1 2; do
  name="${NODE_NAMES[$i]}"; ip="${NODE_IPS[$i]}"
  run_timeout 15 curl -fsS --noproxy '*' "http://${ip}:${ES_HTTP_PORT}/" >/dev/null 2>&1 \
    || fail "节点 ${name}（${ip}:${ES_HTTP_PORT}）HTTP 不可达；请检查 elasticsearch 服务、配置与防火墙"
  info "${name}（${ip}:${ES_HTTP_PORT}）HTTP 可达"
done

info "2/6 等待集群 3 节点就绪（最多 ${WAIT_TIMEOUT} 秒）"
CLUSTER_OK=0
START_TS="$(date +%s)"
while :; do
  HEALTH_BODY="$(es_request "${NODE_IPS[0]}" GET '/_cluster/health' 2>/dev/null || true)"
  H_STATUS="$(json_string_field "${HEALTH_BODY}" "status")"
  H_NODES="$(json_number_field "${HEALTH_BODY}" "number_of_nodes")"
  if [ "${H_NODES}" = "3" ] && { [ "${H_STATUS}" = "green" ] || [ "${H_STATUS}" = "yellow" ]; }; then
    CLUSTER_OK=1
    break
  fi
  if [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ]; then break; fi
  sleep 2
done
if [ "${CLUSTER_OK}" -ne 1 ]; then
  echo "当前 _cluster/health：" >&2
  es_request "${NODE_IPS[0]}" GET '/_cluster/health?pretty' 2>&1 || true
  fail "集群未在 ${WAIT_TIMEOUT} 秒内收敛为 3 节点 green/yellow（status=${H_STATUS:-?}, nodes=${H_NODES:-?}）"
fi
info "集群健康：status=${H_STATUS}，number_of_nodes=${H_NODES}"
ok "三节点集群健康"

info "3/6 校验 _cat/nodes 包含 es1/es2/es3"
NODES_OUT="$(es_request "${NODE_IPS[0]}" GET '/_cat/nodes?h=name')" || fail "查询 _cat/nodes 失败"
NODES_OUT="$(printf '%s\n' "${NODES_OUT}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
printf '%s\n' "${NODES_OUT}"
for i in 0 1 2; do
  printf '%s\n' "${NODES_OUT}" | grep -qx "${NODE_NAMES[$i]}" || fail "_cat/nodes 中缺少节点 ${NODE_NAMES[$i]}"
done
NODE_COUNT="$(printf '%s\n' "${NODES_OUT}" | grep -c . || true)"
[ "${NODE_COUNT}" -eq 3 ] || fail "_cat/nodes 节点数=${NODE_COUNT}，期望 3"
ok "_cat/nodes 包含三个节点"

info "4/6 创建测试索引（3 主分片 / 1 副本）并等待 green"
INDEX="es-cluster-verify-$(date +%Y%m%d%H%M%S)-$$"
INDEX_CREATED=1
CREATE_OUT="$(es_request "${NODE_IPS[0]}" PUT "/${INDEX}" '{"settings":{"number_of_shards":3,"number_of_replicas":1}}')" \
  || fail "创建测试索引失败：${INDEX}"
printf '%s' "${CREATE_OUT}" | grep -Fq '"acknowledged":true' || fail "创建测试索引返回异常：${CREATE_OUT}"

INDEX_OK=0
START_TS="$(date +%s)"
while :; do
  IH_BODY="$(es_request "${NODE_IPS[0]}" GET "/_cluster/health/${INDEX}?wait_for_status=green&timeout=5s" 2>/dev/null || true)"
  [ "$(json_string_field "${IH_BODY}" "status")" = "green" ] || { sleep 2; continue; }
  SHARDS_OUT="$(es_request "${NODE_IPS[0]}" GET "/_cat/shards/${INDEX}?h=index,shard,prirep,state,node" 2>/dev/null || true)"
  STARTED="$(printf '%s\n' "${SHARDS_OUT}" | tr -d '\r' | awk '$4 == "STARTED" { c++ } END { print c + 0 }')"
  if [ "${STARTED}" -eq 6 ]; then INDEX_OK=1; break; fi
  if [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ]; then break; fi
  sleep 2
done
[ "${INDEX_OK}" -eq 1 ] || fail "测试索引 ${INDEX} 未在 ${WAIT_TIMEOUT} 秒内达到 green 且 6 个分片 STARTED"
ok "测试索引 green，6 个分片 STARTED"

info "5/6 跨节点写入/读取一致性校验"
TS="$(date +%s)"
MSG="es-cluster-verify-${TS}-$$"
DOC="{\"message\":\"${MSG}\",\"node\":\"${NODE_NAMES[0]}\"}"
WRITE_OUT="$(es_request "${NODE_IPS[0]}" PUT "/${INDEX}/_doc/1?refresh=true" "${DOC}")" \
  || fail "通过 ${NODE_NAMES[0]} 写入文档失败"
printf '%s' "${WRITE_OUT}" | grep -Fq '"_id":"1"' || fail "写入文档返回异常：${WRITE_OUT}"
for i in 1 2; do
  READ_OUT="$(es_request "${NODE_IPS[$i]}" GET "/${INDEX}/_doc/1")" \
    || fail "从 ${NODE_NAMES[$i]} 读取文档失败"
  printf '%s' "${READ_OUT}" | grep -Fq '"found":true' || fail "${NODE_NAMES[$i]} 读取文档未找到"
  printf '%s' "${READ_OUT}" | grep -Fq "\"message\":\"${MSG}\"" || fail "${NODE_NAMES[$i]} 读取内容不一致：${READ_OUT}"
  info "${NODE_NAMES[0]} 写入 -> ${NODE_NAMES[$i]} 读取一致"
done
ok "跨节点读写一致"

info "6/6 清理测试索引"
DEL_OUT="$(es_request "${NODE_IPS[0]}" DELETE "/${INDEX}")" || fail "删除测试索引失败：${INDEX}"
printf '%s' "${DEL_OUT}" | grep -Fq '"acknowledged":true' || fail "删除测试索引返回异常：${DEL_OUT}"
INDEX_CREATED=0
ok "测试索引已删除：${INDEX}"

info "Elasticsearch 9.6.0 裸机二进制三节点集群验证通过（3 节点 / status=${H_STATUS} / 3 主分片 1 副本 green / 6 分片 STARTED / 跨节点读写一致）"
