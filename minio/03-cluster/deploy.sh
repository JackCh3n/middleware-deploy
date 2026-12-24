#!/usr/bin/env bash
# =============================================================================
# MinIO 4 节点分布式集群（单机多容器演示形态）一键部署脚本
#
# 功能：
#   1. 检查本地镜像 minio/minio:<源码 tag>；不存在时尝试从固定源码 tag 构建
#      （离线环境请预先 docker load -i minio-image.tar.gz）
#   2. docker compose up -d 拉起 minio1~minio4 四个容器（各 1 个独立数据卷 /data）
#   3. 等待 4 个容器全部 healthy
#   4. 通过镜像内置 mc 执行 mc admin info，等待 4 个节点全部 online（分布式 Erasure 就绪）
#   5. 打印集群状态、访问端点与下一步验证命令
#
# 说明：
#   - MinIO 无中心/无种子节点概念，4 个容器执行完全相同的 server 命令；
#   - 默认 4 盘 EC:2（data=2, parity=2）：读仲裁 2（停 2 节点仍可读）、
#     写仲裁 3（停 1 节点仍可写）；停 2 节点时写操作会失败；
#   - 单机多容器仅用于演示，宿主机故障会同时影响 4 节点，生产请拆 4 台机器。
#
# 用法：bash deploy.sh
# 环境变量：MINIO_AUTO_BUILD=0 可禁止镜像缺失时自动构建，直接报错提示离线导入
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# ------------------------------ 可修改参数 -----------------------------------
MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-ChangeMe_123}"
NODES=(minio1 minio2 minio3 minio4)
NODE_WAIT_TIMEOUT="${NODE_WAIT_TIMEOUT:-180}"       # 等待单节点 healthy 的最长秒数（单节点）
CLUSTER_WAIT_TIMEOUT="${CLUSTER_WAIT_TIMEOUT:-180}" # 等待 4 节点全部 online 的最长秒数
MINIO_AUTO_BUILD="${MINIO_AUTO_BUILD:-1}"           # 1=镜像缺失时尝试本地源码构建
MC_CONFIG_DIR_CONTAINER="/tmp/.mc-verify"           # 容器内 mc 配置目录（避免污染默认配置）
# -----------------------------------------------------------------------------

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker 与 Compose V2 插件"
docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限（可将用户加入 docker 组）"
docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose V2（docker compose 子命令）"

# 从 compose 文件解析目标镜像（与 manage.sh 升级后的 tag 保持一致）
COMPOSE_IMAGE="$(awk '/^[[:space:]]*image:[[:space:]]*minio\/minio:/ {
  line=$0; sub(/^.*image:[[:space:]]*/, "", line); sub(/[[:space:]]*#.*/, "", line);
  gsub(/[[:space:]]/, "", line); print line; exit
}' docker-compose.yml)"
IMAGE="${COMPOSE_IMAGE:-minio/minio:${MINIO_VERSION}}"
[ -n "${IMAGE}" ] || die "无法确定集群镜像 tag"

# ------------------------------ 辅助函数 -------------------------------------
wait_node_healthy() {  # $1=容器名 $2=超时秒
  local node="$1" timeout="${2:-${NODE_WAIT_TIMEOUT}}" waited=0 st
  while :; do
    st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${node}" 2>/dev/null || true)"
    if [ "${st}" = "healthy" ]; then
      log_sub "节点 ${node} 已 healthy"
      return 0
    fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[ERROR] 等待节点 ${node} healthy 超时（${timeout} 秒，当前状态：${st:-未创建}）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

mc_exec() {  # 通过 minio1 容器内置 mc 执行（使用独立配置目录）
  docker exec -e MC_CONFIG_DIR="${MC_CONFIG_DIR_CONTAINER}" minio1 mc "$@"
}

mc_setup_alias() {
  mc_exec alias set local "http://127.0.0.1:9000" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null
}

cluster_online_count() {
  local out
  out="$(timeout 15 docker exec -e MC_CONFIG_DIR="${MC_CONFIG_DIR_CONTAINER}" minio1 mc admin info --json local 2>/dev/null || true)"
  printf '%s' "${out}" | grep -oE '"state":[[:space:]]*"online"' | wc -l | tr -d '[:space:]'
}

wait_cluster_online() {  # $1=期望在线节点数 $2=超时秒
  local expect="$1" timeout="${2:-${CLUSTER_WAIT_TIMEOUT}}" waited=0 cnt=0
  while :; do
    if mc_setup_alias 2>/dev/null; then
      cnt="$(cluster_online_count)"
      if [ "${cnt}" = "${expect}" ]; then
        log_sub "mc admin info：${cnt}/${expect} 节点 online"
        return 0
      fi
    fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[ERROR] 等待集群 ${expect} 节点 online 超时（${timeout} 秒），当前统计：${cnt}" >&2
      return 1
    fi
    sleep 3
    waited=$((waited + 3))
  done
}

# ------------------------------ 1. 检查镜像 ----------------------------------
log_info "检查本地镜像：${IMAGE}"
if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
  if [ "${MINIO_AUTO_BUILD}" = "1" ]; then
    log_warn "本地未找到镜像 ${IMAGE}，尝试从固定源码 tag 构建（需要网络：GitHub / Go 模块代理 / 基础镜像）..."
    if ! MINIO_VERSION="${IMAGE#minio/minio:}" bash "${SCRIPT_DIR}/../02-docker/build-image.sh"; then
      die "镜像构建失败。离线环境请在有网机器构建后 docker save，再在本机执行 docker load -i <镜像包>（详见 ../02-docker/README.md）"
    fi
  else
    die "本地未找到镜像 ${IMAGE}（MINIO_AUTO_BUILD=0）。请先 docker load -i minio-image.tar.gz，或执行 bash ../02-docker/build-image.sh"
  fi
fi
docker image inspect "${IMAGE}" >/dev/null 2>&1 || die "镜像仍不存在：${IMAGE}"
log_ok "镜像已就绪：${IMAGE}"

# ------------------------------ 2. 拉起容器 ----------------------------------
log_info "启动 MinIO 4 节点集群（minio1~minio4，单机多容器演示形态）..."
docker compose up -d

# ------------------------------ 3. 等待节点 healthy ---------------------------
log_info "等待 4 个节点 healthy（单节点最多 ${NODE_WAIT_TIMEOUT} 秒）..."
for node in "${NODES[@]}"; do
  wait_node_healthy "${node}" "${NODE_WAIT_TIMEOUT}" || {
    docker compose ps -a || true
    docker logs --tail 80 "${node}" 2>&1 || true
    die "节点 ${node} 未 healthy，部署失败"
  }
done

# ------------------------------ 4. 等待集群 4 节点 online ---------------------
log_info "等待分布式集群就绪（mc admin info 显示 4 节点 online，最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
if ! wait_cluster_online 4 "${CLUSTER_WAIT_TIMEOUT}"; then
  docker compose ps -a || true
  echo "----- mc admin info local（当前） -----" >&2
  docker exec -e MC_CONFIG_DIR="${MC_CONFIG_DIR_CONTAINER}" minio1 mc admin info local 2>&1 || true
  echo "----- 最近日志（minio1） -----" >&2
  docker logs --tail 80 minio1 2>&1 || true
  die "集群未在 ${CLUSTER_WAIT_TIMEOUT} 秒内达到 4 节点 online"
fi
log_ok "集群已组建完成：4 节点 online"

# ------------------------------ 5. 汇总输出 ----------------------------------
echo "----- docker compose ps -----"
docker compose ps
echo "----- mc admin info local -----"
mc_exec admin info local || true

echo "=============================================================="
echo "[INFO] MinIO 4 节点分布式集群部署完成（单机多容器演示形态）！"
echo "[INFO] S3 API 端点（任一节点均可读写，数据由 Erasure Coding 同步）："
echo "         minio1: http://127.0.0.1:9000    Console: http://127.0.0.1:9001"
echo "         minio2: http://127.0.0.1:9002    Console: http://127.0.0.1:9003"
echo "         minio3: http://127.0.0.1:9004    Console: http://127.0.0.1:9005"
echo "         minio4: http://127.0.0.1:9006    Console: http://127.0.0.1:9007"
echo "[INFO] 默认账号：${MINIO_ROOT_USER} / compose 中 MINIO_ROOT_PASSWORD（示例 ChangeMe_123，请修改）"
echo "[INFO] 默认 EC:2（4 drive，data=2 parity=2）：停 1 节点可读写，停 2 节点只读，停 3 节点不可用"
echo "[INFO] 下一步：bash verify.sh 验证 4 节点 online 与跨节点对象读写"
echo "=============================================================="
