#!/usr/bin/env bash
# =============================================================================
# etcd 3 节点集群验证脚本
#
# 验证内容：
#   1. 三节点容器运行状态与 healthcheck 状态（必须 running + healthy）
#   2. 三节点 endpoint health --cluster（3/3 健康，需多数派共识）
#   3. member list（恰好 3 个 started 成员：etcd1/etcd2/etcd3）
#   4. leader 检查（endpoint status -w fields，比较 MemberID 与 Leader，恰好 1 个 leader）
#   5. 跨节点读写一致性：在 etcd1 写 key，分别从 etcd2、etcd3 读取并比对；
#      验证完成后删除测试 key
#
# 用法：bash verify.sh
# 退出码：0=全部通过；非 0=存在失败项（输出 [ERROR] 原因）
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
NODES=(etcd1 etcd2 etcd3)
CLUSTER_EPS="http://etcd1:2379,http://etcd2:2379,http://etcd3:2379"   # 三节点客户端地址（容器网络）
ETCDCTL_BIN="/usr/local/bin/etcdctl"
# -----------------------------------------------------------------------------

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

cd "$(dirname "$0")"

command -v docker >/dev/null 2>&1 || fail "未找到 docker 命令，请先安装 Docker"
docker compose version >/dev/null 2>&1 || fail "未检测到 Docker Compose V2（docker compose 子命令）"

# 在指定容器内执行 etcdctl：etcdctl_in <容器名> <endpoints> <etcdctl 子命令...>
# 注意：etcdctl 3.x 默认使用 v3 API，不设置 ETCDCTL_API（v3.7.5 会将其视为未知环境变量告警）
etcdctl_in() {
  local container="$1" endpoints="$2"
  shift 2
  docker exec "${container}" "${ETCDCTL_BIN}" --endpoints="${endpoints}" "$@"
}

# 判断节点是否为 leader：etcd v3.7.5 的 endpoint status CSV 列顺序有调整，
# 因此改用 -w fields 输出比较 MemberID 与 Leader 字段，避免列位置误判
node_is_leader() {
  local node="$1" out member_id leader_id
  out="$(etcdctl_in "${node}" "http://127.0.0.1:2379" endpoint status -w fields 2>/dev/null)" || return 1
  member_id="$(printf '%s\n' "${out}" | awk -F':' '/"MemberID"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  leader_id="$(printf '%s\n' "${out}" | awk -F':' '/"Leader"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  [ -n "${member_id}" ] && [ "${member_id}" = "${leader_id}" ]
}

info "===== 1. 三节点容器状态（running + healthy） ====="
for node in "${NODES[@]}"; do
  running="$(docker inspect -f '{{.State.Running}}' "${node}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "${node}" 2>/dev/null || true)"
  info "${node}: running=${running:-false}, health=${health:-unknown}"
  [ "${running}" = "true" ] || fail "节点 ${node} 容器未运行（排查：docker compose ps -a）"
  [ "${health}" = "healthy" ] || fail "节点 ${node} 未处于 healthy（当前：${health:-unknown}）；排查：docker logs --tail 100 ${node}"
done
ok "三节点容器均 running 且 healthy"

info "===== 2. 三节点健康检查（endpoint health --cluster） ====="
HEALTH_RC=0
HEALTH_OUT="$(etcdctl_in etcd1 "${CLUSTER_EPS}" endpoint health --cluster 2>&1)" || HEALTH_RC=$?
printf '%s\n' "${HEALTH_OUT}"
[ "${HEALTH_RC}" -eq 0 ] || fail "endpoint health 返回非零（rc=${HEALTH_RC}），存在不健康节点或集群无多数派"
HEALTHY_COUNT="$(printf '%s\n' "${HEALTH_OUT}" | grep -c 'is healthy' || true)"
[ "${HEALTHY_COUNT}" -eq 3 ] || fail "健康 endpoint 数量=${HEALTHY_COUNT}，期望 3"
ok "三节点 endpoint health 全部健康（3/3）"

info "===== 3. 成员列表（member list，期望 3 个 started 成员） ====="
MEMBER_TABLE_RC=0
MEMBER_TABLE="$(etcdctl_in etcd1 "${CLUSTER_EPS}" member list -w table 2>&1)" || MEMBER_TABLE_RC=$?
printf '%s\n' "${MEMBER_TABLE}"
[ "${MEMBER_TABLE_RC}" -eq 0 ] || fail "member list -w table 执行失败（rc=${MEMBER_TABLE_RC}）"
MEMBER_RC=0
MEMBER_OUT="$(etcdctl_in etcd1 "${CLUSTER_EPS}" member list 2>&1)" || MEMBER_RC=$?
[ "${MEMBER_RC}" -eq 0 ] || fail "member list 执行失败（rc=${MEMBER_RC}）"
STARTED_COUNT="$(printf '%s\n' "${MEMBER_OUT}" | grep -cE '^[^,]+, started, ' || true)"
[ "${STARTED_COUNT}" -eq 3 ] || fail "started 成员数=${STARTED_COUNT}，期望 3"
for node in "${NODES[@]}"; do
  printf '%s\n' "${MEMBER_OUT}" | grep -q ", ${node}, " || fail "成员列表缺少节点 ${node}"
done
ok "成员列表正确：3 个 started 成员（etcd1/etcd2/etcd3）"

info "===== 4. Leader 检查（endpoint status -w fields，期望恰好 1 个 leader） ====="
STATUS_TABLE_RC=0
STATUS_TABLE="$(etcdctl_in etcd1 "${CLUSTER_EPS}" endpoint status -w table 2>&1)" || STATUS_TABLE_RC=$?
printf '%s\n' "${STATUS_TABLE}"
[ "${STATUS_TABLE_RC}" -eq 0 ] || fail "endpoint status -w table 执行失败（rc=${STATUS_TABLE_RC}）"
LEADER_COUNT=0
LEADER_NODE=""
for node in "${NODES[@]}"; do
  if node_is_leader "${node}"; then
    LEADER_COUNT=$((LEADER_COUNT + 1))
    LEADER_NODE="${node}"
  fi
done
[ "${LEADER_COUNT}" -eq 1 ] || fail "leader 数量=${LEADER_COUNT}，期望 1（按 endpoint status -w fields 的 MemberID==Leader 判断）"
ok "Leader 正常：恰好 1 个（节点 ${LEADER_NODE}）"

info "===== 5. 跨节点读写一致性（etcd1 写，etcd2 / etcd3 读） ====="
TEST_KEY="/middleware-deploy/etcd/cluster-verify-$(date +%s)"
TEST_VAL="etcd-cluster-ok-$(date +%s)"
info "在 etcd1（容器内 127.0.0.1:2379）写入：${TEST_KEY}=${TEST_VAL}"
if ! etcdctl_in etcd1 "http://127.0.0.1:2379" put "${TEST_KEY}" "${TEST_VAL}" >/dev/null; then
  fail "节点 etcd1 写入失败"
fi

for node in etcd2 etcd3; do
  GOT="$(etcdctl_in "${node}" "http://127.0.0.1:2379" get "${TEST_KEY}" --print-value-only 2>/dev/null | tr -d '\r' || true)"
  if [ "${GOT}" != "${TEST_VAL}" ]; then
    fail "节点 ${node} 读取结果不一致：期望 ${TEST_VAL}，实际 ${GOT:-（空）}"
  fi
  ok "节点 ${node} 读取一致：${TEST_KEY}=${GOT}"
done

if etcdctl_in etcd1 "http://127.0.0.1:2379" del "${TEST_KEY}" >/dev/null 2>&1; then
  info "测试键已清理：${TEST_KEY}"
else
  echo "[WARN] 测试键清理失败，可手动删除：${TEST_KEY}"
fi

info "宿主机端口验证命令（本机已安装 etcdctl 时可用；以下端口映射到三节点 2379）："
echo "  etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 endpoint health --cluster"
echo "  etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 put /demo hello"
echo "  etcdctl --endpoints=http://127.0.0.1:2381 get /demo"

ok "etcd 3 节点集群验证全部通过（3 节点健康 / 3 成员 / 1 leader / 跨节点读写一致）"
