#!/usr/bin/env bash
# =============================================================================
# Redis Cluster 一键创建（3 主 3 从，--cluster-replicas 1）
# 流程：生成节点配置 → 启动 6 个容器 → 等待全部节点 redis-cli ping 通过
#       → redis-cli --cluster create 建群 → 验证 cluster_state:ok
# 用法：bash create-cluster.sh [宿主机IP]   （多网卡机器建议显式指定）
# 密码：未指定 REDIS_PASS 时单机部署自动生成 20 位随机密码；已有配置沿用；
#       可用 REDIS_PASS='强密码' bash create-cluster.sh 指定；
#       密码管理：../manage.sh cluster show-password | change-password | reset-password
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_PASS="${REDIS_PASS:-}"   # 集群密码：留空则沿用已有配置/单机首次部署随机生成
# 集群节点地址列表（多机部署时在此修改）：
#   - 单机部署：保持为空数组，脚本自动使用 宿主机IP + 7000-7005，
#     并自动执行 gen-configs.sh 与 docker compose up -d
#   - 多机部署（每台机器 1 个节点）：填写 6 个节点的实际地址，例如
#       NODE_ADDRS=("192.168.1.11:7000" "192.168.1.12:7001" "192.168.1.13:7002"
#                   "192.168.1.14:7003" "192.168.1.15:7004" "192.168.1.16:7005")
#     并提前在各节点机器上以同一 REDIS_PASS 执行：bash gen-configs.sh <该机IP> 与
#     docker compose up -d redis-node-<该机节点序号>；本脚本必须在
#     redis-node-1 所在机器上执行（建群命令依赖本地 docker exec）
NODE_ADDRS=()
# 宿主机 IP：优先取第一个参数，否则自动探测（仅单机部署模式使用）
HOST_IP="${1:-}"
# =============================================================================

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

CONF_DIR="${SCRIPT_DIR}/conf"

gen_random_password() {  # 生成 20 位字母数字随机密码（避免特殊字符破坏配置/systemd 解析）
    local pw
    while :; do
        pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
        case "${pw}" in
            *[A-Za-z]*[0-9]*|*[0-9]*[A-Za-z]*) printf '%s\n' "${pw}"; return 0 ;;
        esac
    done
}

validate_redis_password() {
    local pw="$1"
    [ "${#pw}" -ge 8 ] || error "REDIS_PASS 长度至少 8 位，请使用强口令"
    printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,/?-]+$' \
        || error "REDIS_PASS 仅支持字母/数字/._@%+=:,/?-（避免空格、|、&、#、引号等特殊字符）"
}

command -v docker >/dev/null 2>&1 || error "未安装 docker，请先安装 Docker 与 Compose V2 插件"
docker compose version >/dev/null 2>&1 || error "未检测到 docker compose V2 插件"

# ---------- 0. 解析密码：显式指定 > 已有配置沿用 > 单机随机生成 / 多机必须显式指定 ----------
EXISTING_PASS=""
if [ -f "${CONF_DIR}/node-1.conf" ]; then
    EXISTING_PASS="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/node-1.conf" 2>/dev/null | tr -d '\r' || true)"
fi
if [ -z "${REDIS_PASS}" ]; then
    if [ -n "${EXISTING_PASS}" ]; then
        REDIS_PASS="${EXISTING_PASS}"
        info "未指定 REDIS_PASS，沿用已有节点配置中的密码"
    elif [ "${#NODE_ADDRS[@]}" -eq 0 ]; then
        REDIS_PASS="$(gen_random_password)"
        info "未指定 REDIS_PASS，已自动生成 20 位随机密码"
    else
        error "多机部署请通过 REDIS_PASS 指定与各节点一致的密码（先在各节点机器以同一密码执行 gen-configs.sh 生成配置后再建群）"
    fi
fi
validate_redis_password "${REDIS_PASS}"
[ "${REDIS_PASS}" != "ChangeMe_123" ] || warn "当前使用示例密码 ChangeMe_123，建议部署后执行 ../manage.sh cluster change-password 修改"

# ---------- 1. 分支：单机模式（自动生成配置并启动）/ 多机模式（使用顶部地址列表） ----------
if [ "${#NODE_ADDRS[@]}" -eq 0 ]; then
    SINGLE=1
    if [ -z "${HOST_IP}" ]; then
        HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    [ -n "${HOST_IP}" ] || error "未能自动探测宿主机 IP，请显式执行：bash create-cluster.sh <宿主机IP>"

    info "单机部署模式：宿主机 ${HOST_IP}"
    info "调用 gen-configs.sh 生成节点配置..."
    REDIS_PASS="${REDIS_PASS}" bash ./gen-configs.sh "${HOST_IP}"

    info "启动 6 个节点容器（docker compose up -d）..."
    docker compose up -d

    for N in 1 2 3 4 5 6; do
        NODE_ADDRS+=("${HOST_IP}:$((6999 + N))")
    done
else
    SINGLE=0
    info "多机部署模式：使用脚本顶部 NODE_ADDRS 地址列表：${NODE_ADDRS[*]}"
    info "请确认各节点容器已在其所属机器上启动（本脚本须在 redis-node-1 所在机器执行）"
fi

# ---------- 2. 循环等待全部节点 redis-cli ping 通过（最多 60 秒） ----------
# 探活方式：单机模式直接 exec 对应容器；多机模式借道 redis-node-1 容器探测各地址
check_node() {
    local addr="$1" idx="$2" host port out
    host="${addr%%:*}"
    port="${addr##*:}"
    if [ "${SINGLE}" -eq 1 ]; then
        out="$(docker exec "redis-node-${idx}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
    else
        out="$(docker exec redis-node-1 redis-cli -h "${host}" -p "${port}" -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
    fi
    [ "${out}" = "PONG" ]
}

info "等待 ${#NODE_ADDRS[@]} 个节点就绪（最多 60 秒）..."
ALL_OK=0
READY_COUNT=0
for i in $(seq 1 60); do
    READY_COUNT=0
    IDX=0
    for ADDR in "${NODE_ADDRS[@]}"; do
        IDX=$((IDX + 1))
        if check_node "${ADDR}" "${IDX}"; then
            READY_COUNT=$((READY_COUNT + 1))
        fi
    done
    if [ "${READY_COUNT}" -eq "${#NODE_ADDRS[@]}" ]; then
        ALL_OK=1
        break
    fi
    sleep 1
done
[ "${ALL_OK}" -eq 1 ] \
    || error "60 秒内未检测到全部节点就绪（就绪 ${READY_COUNT}/${#NODE_ADDRS[@]}），请排查 docker compose ps 与 docker logs redis-node-1"
info "全部 ${#NODE_ADDRS[@]} 个节点就绪"

# ---------- 3. 创建集群（3 主 3 从） ----------
info "创建集群（--cluster-replicas 1，即每个主节点配 1 个从节点）..."
docker exec redis-node-1 redis-cli -a "${REDIS_PASS}" --no-auth-warning \
    --cluster create "${NODE_ADDRS[@]}" --cluster-replicas 1 --cluster-yes

# ---------- 4. 验证集群状态 ----------
info "验证集群状态..."
sleep 2
STATE="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning cluster info 2>/dev/null | grep -E '^cluster_state:' | cut -d: -f2 | tr -d '\r' || true)"
if [ "${STATE}" = "ok" ]; then
    info "cluster_state:ok，集群创建成功！"
else
    error "cluster_state 为 '${STATE}'（预期 ok），请执行 docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' cluster info 排查（常见原因：防火墙未放行 7000-7005/17000-17005）"
fi

# ---------- 5. 打印验证命令 ----------
echo "=============================================================="
info "集群创建完成！节点地址：${NODE_ADDRS[*]}"
info "访问密码：${REDIS_PASS}"
info "密码管理：../manage.sh cluster show-password | change-password [新密码] | reset-password [新密码]"
echo "=============================================================="
echo "[INFO] 验证命令："
echo "  # 1) 集群整体状态（关注 cluster_state:ok、cluster_slots_assigned:16384、cluster_known_nodes:6）"
echo "  docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' cluster info"
echo "  # 2) 节点列表与主从角色（应看到 3 个 master + 3 个 slave，slot 均匀分布）"
echo "  docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' cluster nodes"
echo "  # 3) 集群一致性检查"
echo "  docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' --cluster check ${NODE_ADDRS[0]}"
echo "  # 4) 读写验证（-c 启用集群重定向跟随）"
echo "  docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' -c set hello redis-cluster"
echo "  docker exec redis-node-1 redis-cli -p 7000 -a '${REDIS_PASS}' -c get hello"
echo "=============================================================="
