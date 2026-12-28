#!/usr/bin/env bash
# =============================================================================
# etcd 裸机二进制 3 节点 Raft 集群验证脚本
#
# 验证内容：
#   1. 三节点 endpoint health --cluster（3/3 健康，需多数派共识）
#   2. member list（恰好 3 个 started 成员，节点名与配置一致）
#   3. 每个节点 endpoint status -w fields（比较 MemberID 与 Leader，恰好 1 个 leader）
#   4. 跨节点读写一致性：在节点 1 写 key，分别从节点 2、节点 3 读取并比对，验证后删除
#
# 节点来源（按优先级）：
#   1) 环境变量 ETCD_CLUSTER_NODES="etcd1=IP1,etcd2=IP2,etcd3=IP3"；
#   2) 本机配置 /etc/etcd/etcd.conf.yml 的 initial-cluster 行（安装脚本生成）。
#
# 用法：bash verify.sh    （在任意已安装 etcd 的集群节点执行）
# 退出码：0=全部通过；非 0=存在失败项
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
CONF_FILE="${ETCD_CONF_FILE:-/etc/etcd/etcd.conf.yml}"
ETCDCTL_BIN="${ETCDCTL_BIN:-/usr/local/bin/etcdctl}"
CLIENT_PORT="${ETCD_CLIENT_PORT:-2379}"
NODE_COUNT_REQUIRED=3
TEST_KEY=""
TEST_ENDPOINT=""
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
fail()  { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do
    [ "${octet}" -le 255 ] || return 1
  done
  return 0
}

cleanup() {
  if [ -n "${TEST_KEY}" ] && [ -n "${TEST_ENDPOINT}" ] && [ -x "${ETCDCTL_BIN}" ]; then
    run_timeout 10 "${ETCDCTL_BIN}" --endpoints="${TEST_ENDPOINT}" del "${TEST_KEY}" >/dev/null 2>&1 || true
  fi
  return 0
}
trap cleanup EXIT

[ -x "${ETCDCTL_BIN}" ] || ETCDCTL_BIN="$(command -v etcdctl 2>/dev/null || true)"
[ -n "${ETCDCTL_BIN}" ] && [ -x "${ETCDCTL_BIN}" ] \
  || fail "未找到 etcdctl（期望 ${ETCDCTL_BIN}），请先执行 install-etcd-node.sh 安装"

# ------------------------------ 解析集群节点 ---------------------------------
NODES=()
IPS=()
ENDPOINTS=()
raw=""
if [ -n "${ETCD_CLUSTER_NODES:-}" ]; then
  raw="${ETCD_CLUSTER_NODES}"
else
  [ -f "${CONF_FILE}" ] || fail "未找到配置文件 ${CONF_FILE}，且未设置 ETCD_CLUSTER_NODES"
  raw="$(sed -n 's/^[[:space:]]*initial-cluster:[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r')"
  [ -n "${raw}" ] || fail "无法从 ${CONF_FILE} 解析 initial-cluster，请设置 ETCD_CLUSTER_NODES 后重试"
  # 去掉 YAML 可能带的单/双引号
  raw="${raw#\"}"; raw="${raw%\"}"
  raw="${raw#\'}"; raw="${raw%\'}"
fi

raw="${raw// /}"
IFS=',' read -r -a raw_items <<< "${raw}"
[ "${#raw_items[@]}" -eq "${NODE_COUNT_REQUIRED}" ] \
  || fail "集群节点数=${#raw_items[@]}，期望 ${NODE_COUNT_REQUIRED}（格式：etcd1=IP1,etcd2=IP2,etcd3=IP3）"

for item in "${raw_items[@]}"; do
  [ -n "${item}" ] || fail "集群节点列表存在空项：${raw}"
  case "${item}" in
    *=*) ;;
    *) fail "节点格式错误：${item}（应为 name=IP 或 name=http://IP:2380）" ;;
  esac
  name="${item%%=*}"
  val="${item#*=}"
  if [ "${val#*://}" != "${val}" ]; then
    # name=http://IP:2380 -> 取 host
    ip="$(printf '%s' "${val}" | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#[:/].*$##')"
  else
    ip="${val}"
  fi
  printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || fail "节点名非法：${name}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  for ((idx = 0; idx < ${#NODES[@]}; idx++)); do
    [ "${NODES[$idx]}" != "${name}" ] || fail "节点名重复：${name}"
    [ "${IPS[$idx]}" != "${ip}" ] || fail "节点 IP 重复：${ip}"
  done
  NODES+=("${name}")
  IPS+=("${ip}")
  ENDPOINTS+=("http://${ip}:${CLIENT_PORT}")
done

CLUSTER_EPS="$(IFS=,; printf '%s' "${ENDPOINTS[*]}")"
info "集群节点：${NODES[*]}"
info "客户端端点：${CLUSTER_EPS}"
info "etcdctl：${ETCDCTL_BIN}"

# ------------------------------ 1. endpoint health ---------------------------
info "===== 1. 三节点健康检查（endpoint health --cluster） ====="
HEALTH_RC=0
HEALTH_OUT="$(run_timeout 25 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" endpoint health --cluster 2>&1)" || HEALTH_RC=$?
printf '%s\n' "${HEALTH_OUT}"
[ "${HEALTH_RC}" -eq 0 ] || fail "endpoint health 返回非零（rc=${HEALTH_RC}），存在不健康节点或集群无多数派（需至少 2/3 节点在线）"
HEALTHY_COUNT="$(printf '%s\n' "${HEALTH_OUT}" | grep -c 'is healthy' || true)"
[ "${HEALTHY_COUNT}" -eq "${NODE_COUNT_REQUIRED}" ] \
  || fail "健康 endpoint 数量=${HEALTHY_COUNT}，期望 ${NODE_COUNT_REQUIRED}"
ok "三节点 endpoint health 全部健康（${HEALTHY_COUNT}/${NODE_COUNT_REQUIRED}）"

# ------------------------------ 2. member list --------------------------------
info "===== 2. 成员列表（member list，期望 3 个 started 成员） ====="
MEMBER_TABLE_RC=0
MEMBER_TABLE="$(run_timeout 20 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" member list -w table 2>&1)" || MEMBER_TABLE_RC=$?
printf '%s\n' "${MEMBER_TABLE}"
[ "${MEMBER_TABLE_RC}" -eq 0 ] || fail "member list -w table 执行失败（rc=${MEMBER_TABLE_RC}）"
MEMBER_RC=0
MEMBER_OUT="$(run_timeout 20 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" member list 2>&1)" || MEMBER_RC=$?
[ "${MEMBER_RC}" -eq 0 ] || fail "member list 执行失败（rc=${MEMBER_RC}）"
STARTED_COUNT="$(printf '%s\n' "${MEMBER_OUT}" | grep -cE '^[^,]+, started, ' || true)"
[ "${STARTED_COUNT}" -eq "${NODE_COUNT_REQUIRED}" ] \
  || fail "started 成员数=${STARTED_COUNT}，期望 ${NODE_COUNT_REQUIRED}"
for node in "${NODES[@]}"; do
  printf '%s\n' "${MEMBER_OUT}" | grep -q ", ${node}, " || fail "成员列表缺少节点 ${node}"
done
ok "成员列表正确：${STARTED_COUNT} 个 started 成员（${NODES[*]}）"

# ------------------------------ 3. leader 检查 --------------------------------
info "===== 3. Leader 检查（逐个节点 endpoint status -w fields，期望恰好 1 个 leader） ====="
STATUS_TABLE_RC=0
STATUS_TABLE="$(run_timeout 20 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" endpoint status -w table 2>&1)" || STATUS_TABLE_RC=$?
printf '%s\n' "${STATUS_TABLE}"
[ "${STATUS_TABLE_RC}" -eq 0 ] || fail "endpoint status -w table 执行失败（rc=${STATUS_TABLE_RC}）"

LEADER_COUNT=0
LEADER_NODE=""
for i in "${!NODES[@]}"; do
  ep="${ENDPOINTS[$i]}"
  node="${NODES[$i]}"
  STATUS_RC=0
  STATUS_OUT="$(run_timeout 15 "${ETCDCTL_BIN}" --endpoints="${ep}" endpoint status -w fields 2>/dev/null)" || STATUS_RC=$?
  if [ "${STATUS_RC}" -ne 0 ] || [ -z "${STATUS_OUT}" ]; then
    fail "节点 ${node}（${ep}）endpoint status 查询失败"
  fi
  member_id="$(printf '%s\n' "${STATUS_OUT}" | awk -F':' '/"MemberID"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  leader_id="$(printf '%s\n' "${STATUS_OUT}" | awk -F':' '/"Leader"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  [ -n "${member_id}" ] || fail "节点 ${node} endpoint status 缺少 MemberID"
  [ -n "${leader_id}" ] || fail "节点 ${node} endpoint status 缺少 Leader"
  if [ "${member_id}" = "${leader_id}" ]; then
    LEADER_COUNT=$((LEADER_COUNT + 1))
    LEADER_NODE="${node}"
  fi
done
[ "${LEADER_COUNT}" -eq 1 ] || fail "leader 数量=${LEADER_COUNT}，期望 1（按 MemberID==Leader 判断）"
ok "Leader 正常：恰好 1 个（节点 ${LEADER_NODE}）"

# ------------------------------ 4. 跨节点读写 --------------------------------
info "===== 4. 跨节点读写一致性（${NODES[0]} 写，${NODES[1]} / ${NODES[2]} 读） ====="
TEST_KEY="/middleware-deploy/etcd/cluster-binary-verify-$(date +%s)-$$"
TEST_VAL="etcd-cluster-binary-ok-$(date +%s)-$$"
TEST_ENDPOINT="${ENDPOINTS[0]}"

info "在 ${NODES[0]}（${ENDPOINTS[0]}）写入：${TEST_KEY}=${TEST_VAL}"
if ! run_timeout 15 "${ETCDCTL_BIN}" --endpoints="${ENDPOINTS[0]}" put "${TEST_KEY}" "${TEST_VAL}" >/dev/null; then
  fail "节点 ${NODES[0]} 写入失败"
fi

for idx in 1 2; do
  node="${NODES[$idx]}"
  ep="${ENDPOINTS[$idx]}"
  GOT="$(run_timeout 15 "${ETCDCTL_BIN}" --endpoints="${ep}" get "${TEST_KEY}" --print-value-only 2>/dev/null | tr -d '\r' || true)"
  if [ "${GOT}" != "${TEST_VAL}" ]; then
    fail "节点 ${node} 读取结果不一致：期望 ${TEST_VAL}，实际 ${GOT:-（空）}"
  fi
  ok "节点 ${node} 读取一致：${TEST_KEY}=${GOT}"
done

if run_timeout 10 "${ETCDCTL_BIN}" --endpoints="${ENDPOINTS[0]}" del "${TEST_KEY}" >/dev/null 2>&1; then
  info "测试键已清理：${TEST_KEY}"
  TEST_KEY=""
else
  warn "测试键清理失败，可手动删除：${TEST_KEY}"
  TEST_KEY=""
fi

info "常用验证命令："
echo "  ${ETCDCTL_BIN} --endpoints=${CLUSTER_EPS} endpoint health --cluster"
echo "  ${ETCDCTL_BIN} --endpoints=${CLUSTER_EPS} member list -w table"
echo "  ${ETCDCTL_BIN} --endpoints=${CLUSTER_EPS} endpoint status -w table"

ok "etcd 裸机二进制 3 节点集群验证全部通过（3 节点健康 / 3 成员 / 1 leader=${LEADER_NODE} / 跨节点读写一致）"