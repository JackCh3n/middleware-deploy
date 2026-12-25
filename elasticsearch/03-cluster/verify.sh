#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 3 节点集群验证脚本
#
# 验证内容：
#   1. 三节点容器运行状态与 healthcheck 状态（必须 running + healthy）
#   2. _cat/nodes 包含 es1 / es2 / es3 共 3 个节点
#   3. _cluster/health number_of_nodes=3，status 非 red
#   4. 创建测试索引 es-verify-<时间戳>（3 主分片 / 1 副本）；
#      等待索引 health 为 green，且 _cat/shards 中 STARTED 分片数为 6
#   5. 跨节点写入/读取：
#      - 通过 es1（127.0.0.1:9200）写入文档 1，从 es3（127.0.0.1:9204）读取并校验一致；
#      - 通过 es2（127.0.0.1:9202）写入文档 2，从 es1（127.0.0.1:9200）读取并校验；
#      - 通过 es3（127.0.0.1:9204）写入文档 3，从 es2（127.0.0.1:9202）读取并校验；
#   6. 删除测试索引（trap 在失败时也会尽力清理）
#
# 用法：bash verify.sh
# 退出码：0=全部通过；非 0=存在失败项（输出 [ERROR] 原因）
# 说明：宿主机有 curl 时优先通过宿主机映射端口（9200/9202/9204）访问；无 curl 时退回
#       docker exec <节点> curl http://127.0.0.1:9200，所有 curl/docker exec 均加 timeout 保护。
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
NODES=(es1 es2 es3)
ES_HOST="127.0.0.1"
INDEX=""                                  # 运行时生成 es-verify-<时间戳>
INDEX_CREATED=0
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
fail()  { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

json_string_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_number_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1
}

node_host_port() {  # 节点 -> 宿主机映射端口
  case "$1" in
    es1) printf '9200' ;;
    es2) printf '9202' ;;
    es3) printf '9204' ;;
    *)   return 1 ;;
  esac
}

# es_request <节点> <方法> <路径> [JSON body]
# 优先通过宿主机映射端口访问对应节点（验证 9200/9202/9204 发布与跨节点路由）；
# 宿主机无 curl 时退回 docker exec <节点> curl（容器内 9200）。
es_request() {
  local node="$1" method="$2" path="$3" body="${4:-}" port
  port="$(node_host_port "${node}")"
  if command -v curl >/dev/null 2>&1; then
    if [ -n "${body}" ]; then
      run_timeout 25 curl -fsS --noproxy '*' -X "${method}" -H 'Content-Type: application/json' \
        -d "${body}" "http://${ES_HOST}:${port}${path}"
    else
      run_timeout 25 curl -fsS --noproxy '*' -X "${method}" "http://${ES_HOST}:${port}${path}"
    fi
  else
    if [ -n "${body}" ]; then
      run_timeout 25 docker exec "${node}" curl -fsS -X "${method}" -H 'Content-Type: application/json' \
        -d "${body}" "http://127.0.0.1:9200${path}"
    else
      run_timeout 25 docker exec "${node}" curl -fsS -X "${method}" "http://127.0.0.1:9200${path}"
    fi
  fi
}

cd "$(dirname "$0")"

command -v docker >/dev/null 2>&1 || fail "未找到 docker 命令，请先安装 Docker"
docker info >/dev/null 2>&1 || fail "Docker 服务未运行或当前用户无权限"
docker compose version >/dev/null 2>&1 || fail "未检测到 Docker Compose V2（docker compose 子命令）"

# 清理测试索引（失败退出时也会执行）
cleanup() {
  if [ "${INDEX_CREATED}" -eq 1 ] && [ -n "${INDEX}" ]; then
    echo "[INFO] 清理测试索引：${INDEX}" >&2
    es_request es1 DELETE "/${INDEX}" >/dev/null 2>&1 || true
  fi
  return 0
}
trap cleanup EXIT

info "===== 1. 三节点容器状态（running + healthy） ====="
for node in "${NODES[@]}"; do
  RUNNING="$(run_timeout 10 docker inspect -f '{{.State.Running}}' "${node}" 2>/dev/null || true)"
  HEALTH="$(run_timeout 10 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${node}" 2>/dev/null || true)"
  info "${node}: running=${RUNNING:-false}, health=${HEALTH:-unknown}"
  [ "${RUNNING}" = "true" ] || fail "节点 ${node} 容器未运行（排查：docker compose ps -a）"
  [ "${HEALTH}" = "healthy" ] || fail "节点 ${node} 未处于 healthy（当前：${HEALTH:-unknown}）；排查：docker logs --tail 100 ${node}"
done
ok "三节点容器均 running 且 healthy"

info "===== 2. 集群节点（_cat/nodes 应含 es1/es2/es3 共 3 节点） ====="
NODES_OUT="$(es_request es1 GET '/_cat/nodes?h=name')" \
  || fail "查询 _cat/nodes 失败（http://127.0.0.1:9200/_cat/nodes?h=name）"
NODES_OUT="$(printf '%s\n' "${NODES_OUT}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
printf '%s\n' "${NODES_OUT}"
for node in "${NODES[@]}"; do
  printf '%s\n' "${NODES_OUT}" | grep -qx "${node}" || fail "_cat/nodes 中缺少节点 ${node}"
done
NODE_COUNT="$(printf '%s\n' "${NODES_OUT}" | grep -c . || true)"
[ "${NODE_COUNT}" -eq 3 ] || fail "_cat/nodes 节点数=${NODE_COUNT}，期望 3"
ok "_cat/nodes 包含 es1/es2/es3 共 3 个节点"

info "===== 3. 集群健康（_cluster/health：number_of_nodes=3，status 非 red） ====="
HEALTH="$(es_request es1 GET '/_cluster/health')" || fail "查询 _cluster/health 失败"
printf '%s\n' "${HEALTH}"
HEALTH_STATUS="$(json_string_field "${HEALTH}" "status")"
HEALTH_NODES="$(json_number_field "${HEALTH}" "number_of_nodes")"
case "${HEALTH_STATUS}" in
  green|yellow) ;;
  *) fail "集群 health status=${HEALTH_STATUS:-未知}（期望 green 或 yellow）" ;;
esac
[ "${HEALTH_NODES}" = "3" ] || fail "_cluster/health number_of_nodes=${HEALTH_NODES:-未知}，期望 3"
ok "集群 health 正常：status=${HEALTH_STATUS}，number_of_nodes=${HEALTH_NODES}"

info "===== 4. 创建测试索引（3 主分片 / 1 副本） ====="
INDEX="es-verify-$(date +%Y%m%d%H%M%S)-$$"
info "创建索引：${INDEX}"
# 先置清理标记：即使创建请求超时但服务端已建立索引，trap 也会尽力删除
INDEX_CREATED=1
CREATE_OUT="$(es_request es1 PUT "/${INDEX}" '{"settings":{"number_of_shards":3,"number_of_replicas":1}}')" \
  || fail "创建测试索引失败：${INDEX}"
printf '%s' "${CREATE_OUT}" | grep -Fq '"acknowledged":true' \
  || fail "创建测试索引返回异常：${CREATE_OUT}"
printf '%s\n' "${CREATE_OUT}"
ok "测试索引已创建：${INDEX}（3 主分片 / 1 副本）"

info "===== 5. 等待索引 health green 且 6 个分片 STARTED ====="
index_ready() {
  local ih status shards started
  ih="$(es_request es1 GET "/_cluster/health/${INDEX}?wait_for_status=green&timeout=5s" 2>/dev/null)" || return 1
  status="$(json_string_field "${ih}" "status")"
  [ "${status}" = "green" ] || return 1
  shards="$(es_request es1 GET "/_cat/shards/${INDEX}?h=index,shard,prirep,state,node" 2>/dev/null)" || return 1
  started="$(printf '%s\n' "${shards}" | tr -d '\r' | awk '$4 == "STARTED" { c++ } END { print c + 0 }')"
  [ "${started}" -eq 6 ] || return 1
  return 0
}

INDEX_TIMEOUT="${INDEX_TIMEOUT:-90}"
INDEX_OK=0
INDEX_START="$(date +%s)"
while :; do
  if index_ready; then
    INDEX_OK=1
    break
  fi
  if [ $(( $(date +%s) - INDEX_START )) -ge "${INDEX_TIMEOUT}" ]; then
    break
  fi
  sleep 2
done

if [ "${INDEX_OK}" -ne 1 ]; then
  echo "----- 当前索引 health -----" >&2
  es_request es1 GET "/_cluster/health/${INDEX}?pretty" 2>&1 || true
  echo "----- 当前 _cat/shards -----" >&2
  es_request es1 GET "/_cat/shards/${INDEX}?v" 2>&1 || true
  fail "索引 ${INDEX} 未在 ${INDEX_TIMEOUT} 秒内达到 green 且 6 个分片 STARTED"
fi
SHARDS_OUT="$(es_request es1 GET "/_cat/shards/${INDEX}?h=index,shard,prirep,state,node")" \
  || fail "_cat/shards 查询失败"
printf '%s\n' "${SHARDS_OUT}"
ok "索引 health=green，_cat/shards STARTED 分片数=6"

info "===== 6. 跨节点写入 / 读取校验（es1 写 -> es3 读） ====="
TS="$(date +%s)"
MSG1="es-cluster-verify-1-${TS}-$$"
DOC1="{\"message\":\"${MSG1}\",\"from\":\"es1\"}"
info "通过 es1（127.0.0.1:9200）写入文档 1 ..."
WRITE1="$(es_request es1 PUT "/${INDEX}/_doc/1?refresh=true" "${DOC1}")" \
  || fail "通过 es1 写入文档 1 失败"
printf '%s' "${WRITE1}" | grep -Fq '"_id":"1"' || fail "写入文档 1 返回异常：${WRITE1}"

info "从 es3（127.0.0.1:9204）读取文档 1 并校验内容..."
READ1="$(es_request es3 GET "/${INDEX}/_doc/1")" || fail "从 es3 读取文档 1 失败"
printf '%s' "${READ1}" | grep -Fq '"found":true' || fail "es3 读取文档 1 未找到：${READ1}"
printf '%s' "${READ1}" | grep -Fq "\"message\":\"${MSG1}\"" \
  || fail "es3 读取文档 1 内容不一致：${READ1}"
printf '%s' "${READ1}" | grep -Fq '"from":"es1"' \
  || fail "es3 读取文档 1 来源字段不一致：${READ1}"
ok "es1 写入 -> es3 读取内容一致（_id=1）"

info "===== 7. 更多文档跨节点写入 / 读取（es2 写 -> es1 读；es3 写 -> es2 读） ====="
MSG2="es-cluster-verify-2-${TS}-$$"
DOC2="{\"message\":\"${MSG2}\",\"from\":\"es2\"}"
info "通过 es2（127.0.0.1:9202）写入文档 2 ..."
WRITE2="$(es_request es2 PUT "/${INDEX}/_doc/2?refresh=true" "${DOC2}")" \
  || fail "通过 es2 写入文档 2 失败"
printf '%s' "${WRITE2}" | grep -Fq '"_id":"2"' || fail "写入文档 2 返回异常：${WRITE2}"
info "从 es1（127.0.0.1:9200）读取文档 2 并校验..."
READ2="$(es_request es1 GET "/${INDEX}/_doc/2")" || fail "从 es1 读取文档 2 失败"
printf '%s' "${READ2}" | grep -Fq '"found":true' || fail "es1 读取文档 2 未找到：${READ2}"
printf '%s' "${READ2}" | grep -Fq "\"message\":\"${MSG2}\"" \
  || fail "es1 读取文档 2 内容不一致：${READ2}"
printf '%s' "${READ2}" | grep -Fq '"from":"es2"' \
  || fail "es1 读取文档 2 来源字段不一致：${READ2}"

MSG3="es-cluster-verify-3-${TS}-$$"
DOC3="{\"message\":\"${MSG3}\",\"from\":\"es3\"}"
info "通过 es3（127.0.0.1:9204）写入文档 3 ..."
WRITE3="$(es_request es3 PUT "/${INDEX}/_doc/3?refresh=true" "${DOC3}")" \
  || fail "通过 es3 写入文档 3 失败"
printf '%s' "${WRITE3}" | grep -Fq '"_id":"3"' || fail "写入文档 3 返回异常：${WRITE3}"
info "从 es2（127.0.0.1:9202）读取文档 3 并校验..."
READ3="$(es_request es2 GET "/${INDEX}/_doc/3")" || fail "从 es2 读取文档 3 失败"
printf '%s' "${READ3}" | grep -Fq '"found":true' || fail "es2 读取文档 3 未找到：${READ3}"
printf '%s' "${READ3}" | grep -Fq "\"message\":\"${MSG3}\"" \
  || fail "es2 读取文档 3 内容不一致：${READ3}"
printf '%s' "${READ3}" | grep -Fq '"from":"es3"' \
  || fail "es2 读取文档 3 来源字段不一致：${READ3}"
ok "更多文档跨节点读写一致（doc 2: es2 写 es1 读；doc 3: es3 写 es2 读）"

info "===== 8. 删除测试索引 ====="
DEL_OUT="$(es_request es1 DELETE "/${INDEX}")" || fail "删除测试索引失败：${INDEX}"
printf '%s' "${DEL_OUT}" | grep -Fq '"acknowledged":true' \
  || fail "删除测试索引返回异常：${DEL_OUT}"
INDEX_CREATED=0
info "测试索引已删除：${INDEX}"

info "容器内验证命令示例："
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'"
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'"
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'"

ok "Elasticsearch 9.6.0 3 节点集群验证全部通过（3 容器 healthy / _cat/nodes 3 节点 / number_of_nodes=3 / 3 主分片 1 副本 green / 6 分片 STARTED / es1 写 es3 读一致 / 多文档跨节点读写一致）"
