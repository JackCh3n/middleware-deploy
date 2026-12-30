#!/usr/bin/env bash
# =============================================================================
# 由 redis-cluster.tpl.conf 生成 6 份节点配置：conf/node-1.conf ... conf/node-6.conf
# 用法：bash gen-configs.sh [宿主机IP]
#       不传参数时自动探测（hostname -I 取第一个地址）；多网卡机器请显式指定。
#       注意：IP 不能是 127.0.0.1——其他容器无法通过回环地址访问宿主端口映射。
# 密码：REDIS_PASS 环境变量优先；为空时沿用已有 conf/node-1.conf 的密码；
#       首次生成且未指定则自动生成 20 位随机密码并打印。
#       多机部署（每台机器 1 个节点）必须在各机器传入同一个 REDIS_PASS。
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
HOST_IP="${1:-}"                 # 宿主机 IP：优先取第一个参数
NODE_COUNT=6                     # 节点数量（3 主 3 从；扩容时改为实际节点数）
BASE_PORT=7000                   # 宿主数据端口基数：7000-7005
BASE_BUS_PORT=17000              # 宿主总线端口基数：17000-17005
REDIS_PASS="${REDIS_PASS:-}"     # 访问密码：为空则沿用已有配置或随机生成
# =============================================================================

info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="${SCRIPT_DIR}/redis-cluster.tpl.conf"
CONF_DIR="${SCRIPT_DIR}/conf"

[ -f "${TEMPLATE}" ] || error "未找到模板文件 ${TEMPLATE}"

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

EXISTING_PASS=""
if [ -f "${CONF_DIR}/node-1.conf" ]; then
    EXISTING_PASS="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/node-1.conf" 2>/dev/null | tr -d '\r' || true)"
fi
if [ -z "${REDIS_PASS}" ]; then
    if [ -n "${EXISTING_PASS}" ]; then
        REDIS_PASS="${EXISTING_PASS}"
        info "未指定 REDIS_PASS，沿用已有节点配置中的密码"
    else
        REDIS_PASS="$(gen_random_password)"
        info "未指定 REDIS_PASS，已自动生成 20 位随机密码"
        info "多机部署必须在各节点机器传入同一个 REDIS_PASS='${REDIS_PASS}'；单机部署无需手工干预"
    fi
fi
validate_redis_password "${REDIS_PASS}"

# ---------- 自动探测宿主机 IP ----------
if [ -z "${HOST_IP}" ]; then
    HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
[ -n "${HOST_IP}" ] || error "未能自动探测宿主机 IP，请显式执行：bash gen-configs.sh <宿主机IP>"
[ "${HOST_IP}" != "127.0.0.1" ] || error "不允许使用 127.0.0.1，请传入宿主机对外 IP"

# ---------- 循环生成各节点配置 ----------
mkdir -p "${CONF_DIR}"
info "宿主机 IP：${HOST_IP}，开始生成 ${NODE_COUNT} 份节点配置..."
for N in $(seq 1 "${NODE_COUNT}"); do
    ANNOUNCE_PORT=$((BASE_PORT + N - 1))
    ANNOUNCE_BUS_PORT=$((BASE_BUS_PORT + N - 1))
    sed -e "s|@@ANNOUNCE_IP@@|${HOST_IP}|g" \
        -e "s|@@ANNOUNCE_PORT@@|${ANNOUNCE_PORT}|g" \
        -e "s|@@ANNOUNCE_BUS_PORT@@|${ANNOUNCE_BUS_PORT}|g" \
        -e "s|@@REDIS_PASS@@|${REDIS_PASS}|g" \
        "${TEMPLATE}" > "${CONF_DIR}/node-${N}.conf"
    if grep -q '@@[A-Z_][A-Z0-9_]*@@' "${CONF_DIR}/node-${N}.conf"; then
        rm -f "${CONF_DIR}/node-${N}.conf"
        error "节点配置占位符替换失败：${CONF_DIR}/node-${N}.conf"
    fi
    info "已生成 conf/node-${N}.conf（announce ${HOST_IP}:${ANNOUNCE_PORT} / bus ${ANNOUNCE_BUS_PORT}）"
done

info "全部节点配置生成完毕（访问密码：${REDIS_PASS}），下一步执行：bash create-cluster.sh ${HOST_IP}"
