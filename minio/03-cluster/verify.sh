#!/usr/bin/env bash
# =============================================================================
# MinIO 4 节点分布式集群验证脚本
#
# 验证内容：
#   1. minio1~minio4 四个容器运行中且 healthcheck 为 healthy
#   2. mc admin info local 显示 4 个节点 online（Erasure 集群已组建）
#   3. 跨节点对象读写：通过 minio1（local 别名）创建 bucket 并上传对象，
#      再从 minio3（node3 别名，http://minio3:9000）读取并比对内容；
#      全程使用镜像内置 mc（docker exec minio1 mc ...），宿主机无需安装 mc。
#
# 用法：bash verify.sh
# 环境变量：MINIO_ROOT_USER / MINIO_ROOT_PASSWORD 覆盖 compose 中修改后的账号密码
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# ------------------------------ 可修改参数 -----------------------------------
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-ChangeMe_123}"
NODES=(minio1 minio2 minio3 minio4)
MC_CONFIG_DIR_CONTAINER="/tmp/.mc-verify"       # 容器内 mc 独立配置目录
# -----------------------------------------------------------------------------

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限"
docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose V2"

mc_exec() {
  docker exec -e MC_CONFIG_DIR="${MC_CONFIG_DIR_CONTAINER}" minio1 mc "$@"
}

# ------------------------------ 清理逻辑 -------------------------------------
VERIFY_BUCKET="minio-cluster-verify-$$"
VERIFY_DATA="minio-cluster-verify-$(date +%s)"
VERIFY_CONTAINER_FILE="/tmp/${VERIFY_BUCKET}.txt"
CLEANUP_ACTIVE=0
cleanup() {
  if [ "${CLEANUP_ACTIVE}" = "1" ]; then
    mc_exec rm "local/${VERIFY_BUCKET}/object.txt" >/dev/null 2>&1 || true
    mc_exec rb --force "local/${VERIFY_BUCKET}" >/dev/null 2>&1 || true
    docker exec minio1 rm -f "${VERIFY_CONTAINER_FILE}" >/dev/null 2>&1 || true
  fi
  docker exec minio1 rm -rf "${MC_CONFIG_DIR_CONTAINER}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ------------------------------ 1. 容器健康检查 ------------------------------
log_info "1/4 检查四个节点容器状态（running + healthy）..."
docker compose ps
for node in "${NODES[@]}"; do
  STATE="$(docker inspect -f '{{.State.Status}}' "${node}" 2>/dev/null || true)"
  HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${node}" 2>/dev/null || true)"
  if [ "${STATE}" != "running" ]; then
    die "容器 ${node} 未运行（状态：${STATE:-不存在}），排查：docker logs --tail 80 ${node}"
  fi
  if [ "${HEALTH}" != "healthy" ]; then
    die "容器 ${node} 健康检查未通过（状态：${HEALTH}），排查：docker logs --tail 80 ${node}"
  fi
  echo "        ${node}: ${STATE} / ${HEALTH}"
done
log_ok "四个节点容器均 running 且 healthy"

# ------------------------------ 2. mc admin info 4 online --------------------
log_info "2/4 配置 mc 别名并检查 mc admin info（应显示 4 个节点 online）..."
mc_exec alias set local "http://127.0.0.1:9000" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || die "mc alias set local 失败"
mc_exec alias set node2 "http://minio2:9000" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || die "mc alias set node2 失败"
mc_exec alias set node3 "http://minio3:9000" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || die "mc alias set node3 失败"
mc_exec alias set node4 "http://minio4:9000" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || die "mc alias set node4 失败"

echo "----- mc admin info local -----"
mc_exec admin info local || die "mc admin info local 执行失败（集群未就绪？）"

INFO_JSON="$(mc_exec admin info --json local 2>/dev/null || true)"
ONLINE_COUNT="$(printf '%s' "${INFO_JSON}" | grep -oE '"state":[[:space:]]*"online"' | wc -l | tr -d '[:space:]')"
if [ "${ONLINE_COUNT}" != "4" ]; then
  die "mc admin info 显示 online 节点数为 ${ONLINE_COUNT:-0}，期望 4（请检查节点日志与连通性）"
fi
log_ok "mc admin info 显示 4 个节点 online"

# ------------------------------ 3. 创建桶并上传对象 ---------------------------
log_info "3/4 通过 minio1 创建测试桶 ${VERIFY_BUCKET} 并上传对象..."
CLEANUP_ACTIVE=1
mc_exec mb "local/${VERIFY_BUCKET}" >/dev/null || die "mc mb 创建测试桶失败"
docker exec minio1 sh -c "printf '%s\n' '${VERIFY_DATA}' > '${VERIFY_CONTAINER_FILE}'" \
  || die "在 minio1 容器内生成测试文件失败"
mc_exec cp "${VERIFY_CONTAINER_FILE}" "local/${VERIFY_BUCKET}/object.txt" >/dev/null \
  || die "mc cp 上传对象到 minio1 失败"
log_ok "对象已写入：local/${VERIFY_BUCKET}/object.txt"

# ------------------------------ 4. 从另一节点读取 -----------------------------
log_info "4/4 从另一节点 minio3（http://minio3:9000）读取同一对象..."
READ_OUT="$(mc_exec cat "node3/${VERIFY_BUCKET}/object.txt")" \
  || die "mc cat 从 minio3 读取对象失败（跨节点读异常）"
if [ "${READ_OUT}" != "${VERIFY_DATA}" ]; then
  die "跨节点读取内容不一致：期望 ${VERIFY_DATA}，实际 ${READ_OUT}"
fi
echo "----- 从 minio3 读取的内容 -----"
echo "${READ_OUT}"
echo "----- mc ls node3/${VERIFY_BUCKET} -----"
mc_exec ls "node3/${VERIFY_BUCKET}" || true

echo "=============================================================="
echo "[INFO] MinIO 4 节点集群验证通过！"
echo "[INFO] 4 节点 healthy；mc admin info 4 节点 online；minio1 写入、minio3 读取内容一致"
echo "[INFO] 测试桶/对象将在脚本退出时自动清理"
echo "=============================================================="
