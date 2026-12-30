#!/usr/bin/env bash
# =============================================================================
# Redis 主从 + 哨兵一键部署（一主二从三哨兵，docker compose）
# 流程：生成 6 份配置（conf/）→ docker compose up -d → 等待主从复制建立
#       → 打印验证命令
# 拓扑：redis-master（6379）+ redis-replica1/2（6380/6381）
#       + redis-sentinel1/2/3（26379/26380/26381，quorum=2）
# 密码：未指定 REDIS_PASS 时全新部署自动生成 20 位随机密码；已存在配置则沿用；
#       可用 REDIS_PASS='强密码' bash deploy.sh 指定；
#       密码管理：../manage.sh sentinel show-password | change-password | reset-password
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_PASS="${REDIS_PASS:-}"  # Redis 访问密码：留空则首次部署自动随机生成，已有配置沿用
MASTER_NAME="mymaster"       # 哨兵监控的主节点名称（客户端连接哨兵时使用）
QUORUM=2                     # 判定客观下线所需哨兵票数（3 哨兵配 2）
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

read_existing_password() {
    local pw=""
    if [ -f "${CONF_DIR}/master.conf" ]; then
        pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/master.conf" 2>/dev/null | tr -d '\r' || true)"
    fi
    printf '%s' "${pw}"
}

command -v docker >/dev/null 2>&1 || error "未安装 docker，请先安装 Docker 与 Compose V2 插件"
docker compose version >/dev/null 2>&1 || error "未检测到 docker compose V2 插件"

OLD_PASS="$(read_existing_password)"
if [ -z "${REDIS_PASS}" ]; then
    if [ -n "${OLD_PASS}" ]; then
        REDIS_PASS="${OLD_PASS}"
        info "未指定 REDIS_PASS，沿用已有配置中的密码"
    else
        REDIS_PASS="$(gen_random_password)"
        info "未指定 REDIS_PASS，已自动生成 20 位随机密码"
    fi
fi
validate_redis_password "${REDIS_PASS}"
[ "${REDIS_PASS}" != "ChangeMe_123" ] || warn "当前使用示例密码 ChangeMe_123，建议部署后执行 ../manage.sh sentinel change-password 修改"
PASS_CHANGED=0
if [ -n "${OLD_PASS}" ] && [ "${OLD_PASS}" != "${REDIS_PASS}" ]; then
    PASS_CHANGED=1
fi

mkdir -p "${CONF_DIR}"

# ---------- 1. 生成主节点配置 ----------
info "生成 conf/master.conf ..."
cat > "${CONF_DIR}/master.conf" <<EOF
# 主节点配置（deploy.sh 自动生成，密码来自脚本顶部 REDIS_PASS 变量）
bind 0.0.0.0
protected-mode yes
port 6379
# 访问密码
requirepass ${REDIS_PASS}
# 预置 masterauth：故障转移后原主降级为副本时无需依赖哨兵下发
masterauth ${REDIS_PASS}
# 开启 AOF 持久化
appendonly yes
# 数据目录（docker 数据卷）
dir /data
# 日志输出到 stdout（docker logs 查看）
logfile ""
EOF

# ---------- 2. 生成两个副本配置 ----------
for N in 1 2; do
    info "生成 conf/replica${N}.conf ..."
    cat > "${CONF_DIR}/replica${N}.conf" <<EOF
# 副本${N} 配置（deploy.sh 自动生成）
bind 0.0.0.0
protected-mode yes
port 6379
# 访问密码
requirepass ${REDIS_PASS}
# 连接主节点使用的认证密码
masterauth ${REDIS_PASS}
# 追随主节点（docker 自定义网络内服务名即主机名）
replicaof redis-master 6379
# 开启 AOF 持久化
appendonly yes
dir /data
logfile ""
EOF
done

# ---------- 3. 生成三份哨兵配置（内容相同但必须独立成文件：哨兵运行时会回写自身状态） ----------
for N in 1 2 3; do
    info "生成 conf/sentinel${N}.conf ..."
    cat > "${CONF_DIR}/sentinel${N}.conf" <<EOF
# 哨兵${N} 配置（deploy.sh 自动生成，运行时哨兵会回写本文件）
port 26379
# 允许在监控配置中使用主机名（docker 服务名）
sentinel resolve-hostnames yes
# 对外通告主机名而非 IP
sentinel announce-hostnames yes
# 监控主节点：名称 ${MASTER_NAME}，主机名 redis-master，端口 6379，quorum ${QUORUM}
sentinel monitor ${MASTER_NAME} redis-master 6379 ${QUORUM}
# 访问被监控节点所需的密码
sentinel auth-pass ${MASTER_NAME} ${REDIS_PASS}
# 主节点无响应 5 秒即标记主观下线
sentinel down-after-milliseconds ${MASTER_NAME} 5000
# 故障转移后同时向新主同步的副本数量
sentinel parallel-syncs ${MASTER_NAME} 1
# 故障转移整体超时时间
sentinel failover-timeout ${MASTER_NAME} 10000
# 允许宿主机/远程运维机查询哨兵状态（哨兵端口仅限运维网段访问）
protected-mode no
EOF
done

# ---------- 4. 启动全部容器 ----------
info "启动全部容器（docker compose up -d）..."
docker compose up -d
if [ "${PASS_CHANGED}" -eq 1 ]; then
    info "检测到密码变更，重启全部容器使新配置生效..."
    docker compose restart
fi

# ---------- 5. 等待主从复制建立（最多 60 秒，要求 2 个副本挂载完成） ----------
info "等待副本挂载到主节点（最多 60 秒）..."
REPLICAS_OK=0
for i in $(seq 1 30); do
    SLAVES="$(docker exec redis-master redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null | grep -E '^connected_slaves:' | cut -d: -f2 | tr -d '\r' || true)"
    if [ "${SLAVES:-0}" -ge 2 ] 2>/dev/null; then
        REPLICAS_OK=1
        break
    fi
    sleep 2
done
if [ "${REPLICAS_OK}" -eq 1 ]; then
    info "主从复制建立成功：主节点已挂载 2 个副本"
else
    error "60 秒内未检测到 2 个副本挂载，请排查：docker compose ps 与 docker logs redis-replica1"
fi

# ---------- 6. 打印验证命令 ----------
echo "=============================================================="
info "部署完成！拓扑：一主（redis-master:6379）二从（redis-replica1:6380 / redis-replica2:6381）三哨兵（redis-sentinel1/2/3:26379-26381）"
info "访问密码：${REDIS_PASS}"
info "配置文件：${CONF_DIR}/master.conf、replica1/2.conf、sentinel1/2/3.conf"
info "密码管理：../manage.sh sentinel show-password | change-password [新密码] | reset-password [新密码]"
echo "=============================================================="
echo "[INFO] 验证命令："
echo "  # 1) 主从复制状态（应显示 role:master、connected_slaves:2）"
echo "  docker exec redis-master redis-cli -a '${REDIS_PASS}' --no-auth-warning info replication"
echo "  # 2) 哨兵视角的主节点信息（flags 含 master、num-slaves:2、num-other-sentinels:2）"
echo "  docker exec redis-sentinel1 redis-cli -p 26379 sentinel master ${MASTER_NAME}"
echo "  # 3) 从宿主机查询当前主节点地址（返回 redis-master 6379）"
echo "  redis-cli -p 26379 sentinel get-master-addr-by-name ${MASTER_NAME}"
echo "  # 4) 故障转移演练"
echo "  bash failover-test.sh"
echo "=============================================================="
