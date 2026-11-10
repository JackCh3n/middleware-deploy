#!/usr/bin/env bash
# =============================================================================
# 销毁 Redis Cluster：停止并删除全部容器/网络/数据卷，同时清理生成的节点配置
# 执行后可用 create-cluster.sh 全新重建
# =============================================================================
set -euo pipefail

info() { echo "[INFO] $*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

command -v docker >/dev/null 2>&1 || { echo "[ERROR] 未安装 docker"; exit 1; }

info "停止并删除集群容器、网络与数据卷（docker compose down -v）..."
docker compose down -v

info "清理生成的节点配置（conf/node-*.conf）..."
rm -rf "${SCRIPT_DIR}"/conf/node-*.conf

info "集群已完全销毁（模板 redis-cluster.tpl.conf 保留，可重新执行 create-cluster.sh）"
