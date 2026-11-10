#!/usr/bin/env bash
# =============================================================================
# 哨兵故障转移演练脚本（03-sentinel）
# 流程：记录当前主 → 停掉主容器（模拟宕机）→ 轮询哨兵直至选出新主（≤60 秒）
#       → 打印当前拓扑 → 提示重启旧主（自动降级为副本）
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_PASS="ChangeMe_123"          # 访问密码（与 deploy.sh 保持一致）
MASTER_NAME="mymaster"            # 主节点名称（与 deploy.sh 保持一致）
SENTINEL_CONTAINER="redis-sentinel1"
OLD_MASTER="redis-master"
# =============================================================================

info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

command -v docker >/dev/null 2>&1 || error "未安装 docker"

# ---------- 1. 前置检查：哨兵容器必须运行中 ----------
docker inspect -f '{{.State.Running}}' "${SENTINEL_CONTAINER}" 2>/dev/null | grep -q true \
    || error "哨兵容器 ${SENTINEL_CONTAINER} 未运行，请先执行 bash deploy.sh"

# ---------- 2. 记录当前主节点地址 ----------
CURRENT="$(docker exec "${SENTINEL_CONTAINER}" redis-cli -p 26379 sentinel get-master-addr-by-name "${MASTER_NAME}" 2>/dev/null | tr -d '\r"')"
info "当前主节点地址：$(echo "${CURRENT}" | tr '\n' ' ')"

# ---------- 3. 停掉主节点，触发故障转移 ----------
info "停止主节点容器 ${OLD_MASTER}（模拟宕机）..."
docker stop "${OLD_MASTER}"

# ---------- 4. 轮询哨兵等待新主产生（最多 60 秒） ----------
info "等待哨兵完成故障转移（down-after 5 秒 + 选举，最多等待 60 秒）..."
NEW_MASTER=""
for i in $(seq 1 60); do
    ADDR="$(docker exec "${SENTINEL_CONTAINER}" redis-cli -p 26379 sentinel get-master-addr-by-name "${MASTER_NAME}" 2>/dev/null | tr -d '\r"' || true)"
    HOST_LINE="$(echo "${ADDR}" | sed -n '1p')"
    PORT_LINE="$(echo "${ADDR}" | sed -n '2p')"
    if [ -n "${HOST_LINE}" ] && [ "${HOST_LINE}" != "${OLD_MASTER}" ]; then
        NEW_MASTER="${HOST_LINE}:${PORT_LINE}"
        break
    fi
    sleep 1
done

if [ -z "${NEW_MASTER}" ]; then
    error "60 秒内未检测到主节点切换，请查看哨兵日志：docker logs ${SENTINEL_CONTAINER}"
fi

echo "=============================================================="
info "故障转移成功！新主节点：${NEW_MASTER}（原主 ${OLD_MASTER} 已下线）"
echo "=============================================================="

# ---------- 5. 打印当前拓扑 ----------
info "哨兵视角的主节点信息（sentinel master ${MASTER_NAME}）："
docker exec "${SENTINEL_CONTAINER}" redis-cli -p 26379 sentinel master "${MASTER_NAME}" | tr -d '\r'
info "两个副本的复制状态（应看到 role:slave 与 master_link_status:up）："
docker exec redis-replica1 redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null | grep -E '^(role|master_host|master_port|master_link_status):' || true
docker exec redis-replica2 redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null | grep -E '^(role|master_host|master_port|master_link_status):' || true

# ---------- 6. 提示恢复旧主 ----------
echo "=============================================================="
info "演练完成。重启旧主后，哨兵会自动把它配置为新主的副本，执行："
echo "  docker start ${OLD_MASTER}"
echo "  # 启动后可验证旧主角色已变为副本（role:slave）："
echo "  docker exec ${OLD_MASTER} redis-cli -a '${REDIS_PASS}' --no-auth-warning info replication | grep role"
echo "=============================================================="
