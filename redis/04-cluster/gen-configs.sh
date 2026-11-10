#!/usr/bin/env bash
# =============================================================================
# 由 redis-cluster.tpl.conf 生成 6 份节点配置：conf/node-1.conf ... conf/node-6.conf
# 用法：bash gen-configs.sh [宿主机IP]
#       不传参数时自动探测（hostname -I 取第一个地址）；多网卡机器请显式指定。
#       注意：IP 不能是 127.0.0.1——其他容器无法通过回环地址访问宿主端口映射。
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
HOST_IP="${1:-}"                 # 宿主机 IP：优先取第一个参数
NODE_COUNT=6                     # 节点数量（3 主 3 从；扩容时改为实际节点数）
BASE_PORT=7000                   # 宿主数据端口基数：7000-7005
BASE_BUS_PORT=17000              # 宿主总线端口基数：17000-17005
# =============================================================================

info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="${SCRIPT_DIR}/redis-cluster.tpl.conf"
CONF_DIR="${SCRIPT_DIR}/conf"

[ -f "${TEMPLATE}" ] || error "未找到模板文件 ${TEMPLATE}"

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
        "${TEMPLATE}" > "${CONF_DIR}/node-${N}.conf"
    info "已生成 conf/node-${N}.conf（announce ${HOST_IP}:${ANNOUNCE_PORT} / bus ${ANNOUNCE_BUS_PORT}）"
done

info "全部节点配置生成完毕，下一步执行：bash create-cluster.sh ${HOST_IP}"
