#!/usr/bin/env bash
# =============================================================================
# etcd 3 节点集群一键部署脚本（单机多容器演示形态）
#
# 功能：
#   1. docker compose up -d 拉起 etcd1 / etcd2 / etcd3 三个容器
#   2. 等待三个容器 healthcheck 均为 healthy（endpoint health 需要多数派，故需 2+ 节点）
#   3. 校验集群收敛：3 个 endpoint 健康、member list 3 成员 started、恰好 1 个 leader
#   4. 执行 verify.sh 验证跨节点读写一致性
#   5. 打印宿主机端口、etcdctl 验证命令与清理方式
#
# 用法：bash deploy.sh
# 离线环境：先 docker load -i etcd-v3.7.5.tar 导入镜像，再执行本脚本
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
WAIT_TIMEOUT="${WAIT_TIMEOUT:-180}"          # 单个容器等待 healthy 的最长时间（秒）
CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT:-90}"     # 等待三节点收敛（3 健康 / 1 leader）的最长时间（秒）
IMAGE="quay.io/coreos/etcd:v3.7.5"           # 与 docker-compose.yml 保持一致
NODES=(etcd1 etcd2 etcd3)                    # 集群三节点
CLUSTER_EPS="http://etcd1:2379,http://etcd2:2379,http://etcd3:2379"   # 容器网络内三节点地址
ETCDCTL_BIN="/usr/local/bin/etcdctl"
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

cd "$(dirname "$0")"

# ------------------------------ 前置检查 -------------------------------------
command -v docker >/dev/null 2>&1 || error "未找到 docker 命令，请先安装 Docker"
docker info >/dev/null 2>&1 || error "Docker 服务未运行或当前用户无权限（可将用户加入 docker 组）"
docker compose version >/dev/null 2>&1 || error "未检测到 Docker Compose V2（docker compose 子命令）"
[ -f docker-compose.yml ] || error "未找到 docker-compose.yml"

info "开始部署 etcd 3 节点集群（单机多容器演示形态）..."

if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
  info "本地未找到镜像 ${IMAGE}，docker compose 将尝试在线拉取；离线环境请先执行 docker load -i etcd-v3.7.5.tar"
fi

# ------------------------------ 拉起容器 -------------------------------------
if ! docker compose up -d; then
  error "docker compose up -d 失败。离线环境请先导入镜像（docker load -i etcd-v3.7.5.tar）后重试；排查：docker compose ps -a"
fi

# ------------------------------ 等待容器 healthy ------------------------------
container_healthy() {
  local c="$1" st
  st="$(docker inspect -f '{{.State.Health.Status}}' "${c}" 2>/dev/null || true)"
  [ "${st}" = "healthy" ]
}

for node in "${NODES[@]}"; do
  info "等待节点 ${node} healthy（最多 ${WAIT_TIMEOUT} 秒）..."
  waited=0
  until container_healthy "${node}"; do
    if [ "${waited}" -ge "${WAIT_TIMEOUT}" ]; then
      echo "[ERROR] 节点 ${node} 在 ${WAIT_TIMEOUT} 秒内未就绪，最近日志：" >&2
      docker logs --tail 50 "${node}" 2>&1 || true
      error "节点 ${node} 未就绪，请排查：docker compose ps -a && docker logs --tail 100 ${node}"
    fi
    sleep 2
    waited=$((waited + 2))
  done
  info "节点 ${node} 已 healthy"
done

# ------------------------------ 等待集群收敛 ---------------------------------
# 判断某个节点是否为当前 leader（etcd v3.7.5 的 endpoint status CSV 列顺序有变化，
# 因此改用 -w fields 输出，比较 MemberID 与 Leader 是否相等）
node_is_leader() {
  local node="$1" out member_id leader_id
  out="$(docker exec "${node}" "${ETCDCTL_BIN}" --endpoints="http://127.0.0.1:2379" endpoint status -w fields 2>/dev/null)" || return 1
  member_id="$(printf '%s\n' "${out}" | awk -F':' '/"MemberID"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  leader_id="$(printf '%s\n' "${out}" | awk -F':' '/"Leader"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  [ -n "${member_id}" ] && [ "${member_id}" = "${leader_id}" ]
}

count_cluster_leaders() {
  local node n=0
  for node in "${NODES[@]}"; do
    if node_is_leader "${node}"; then
      n=$((n + 1))
    fi
  done
  printf '%s' "${n}"
}

# 判断集群是否达到：3 个 endpoint 健康 + 3 个 started 成员 + 恰好 1 个 leader
cluster_ready() {
  local out rc members
  rc=0
  out="$(docker exec etcd1 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" endpoint health --cluster 2>&1)" || rc=$?
  [ "${rc}" -eq 0 ] || return 1
  [ "$(printf '%s\n' "${out}" | grep -c 'is healthy' || true)" -eq 3 ] || return 1

  out="$(docker exec etcd1 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" member list 2>/dev/null)" || return 1
  members="$(printf '%s\n' "${out}" | grep -cE '^[^,]+, started, ' || true)"
  [ "${members}" -eq 3 ] || return 1

  [ "$(count_cluster_leaders)" -eq 1 ] || return 1
  return 0
}

info "等待集群三节点达成共识（3 成员健康 / 1 leader，最多 ${CLUSTER_TIMEOUT} 秒）..."
waited=0
until cluster_ready; do
  if [ "${waited}" -ge "${CLUSTER_TIMEOUT}" ]; then
    echo "[ERROR] 集群在 ${CLUSTER_TIMEOUT} 秒内未收敛，当前状态：" >&2
    docker exec etcd1 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" endpoint health --cluster 2>&1 || true
    docker exec etcd1 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" endpoint status -w table 2>&1 || true
    docker exec etcd1 "${ETCDCTL_BIN}" --endpoints="${CLUSTER_EPS}" member list -w table 2>&1 || true
    error "集群未能健康收敛，请检查日志：docker compose logs --tail 100"
  fi
  sleep 2
  waited=$((waited + 2))
done
info "集群三节点已健康，leader 已选出"

# ------------------------------ 调用 verify.sh -------------------------------
info "执行 verify.sh 验证成员列表、leader 与跨节点读写一致性..."
if ! bash verify.sh; then
  error "verify.sh 校验未通过，详情见上方输出"
fi

# ------------------------------ 部署结果汇总 ---------------------------------
echo "=============================================================="
info "etcd 3 节点集群部署完成！"
info "宿主机客户端端口：etcd1=2379  etcd2=2381  etcd3=2383（任一节点均可读写）"
info "宿主机对等端口：  etcd1=2380  etcd2=2382  etcd3=2384（仅节点间通信）"
info "容器内地址：      etcd1:2379 / etcd2:2379 / etcd3:2379（集群网络 etcd-cluster-net）"
info "宿主机 etcdctl 验证命令（本机需已安装 etcdctl）："
echo "  etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 endpoint status -w table"
echo "  etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 member list -w table"
echo "  etcdctl --endpoints=http://127.0.0.1:2379 put /demo hello"
echo "  etcdctl --endpoints=http://127.0.0.1:2381 get /demo"
info "容器内 etcdctl 示例："
echo "  docker exec etcd1 /usr/local/bin/etcdctl --endpoints=http://etcd1:2379,http://etcd2:2379,http://etcd3:2379 endpoint health --cluster"
info "下一步：bash verify.sh 复验；故障演练见 README.md；清理环境：bash stop-all.sh"
if [ -x "../manage.sh" ]; then
  info "也可使用统一入口：./manage.sh cluster status | verify | stop | upgrade <版本>"
fi
echo "=============================================================="
