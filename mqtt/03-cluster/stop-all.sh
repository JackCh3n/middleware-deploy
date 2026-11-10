#!/usr/bin/env bash
# =============================================================================
# EMQX 3 节点集群停止与清理脚本
#
# 功能：docker compose down -v，删除三个容器、集群网络以及全部数据卷。
# 注意：-v 参数会连数据卷（emqx1-data 等）一起删除，集群数据将被清空，
#       仅用于演示/测试环境；生产环境如需保留数据请改用 docker compose down。
#
# 用法：bash stop-all.sh
# =============================================================================
set -euo pipefail

cd "$(dirname "$0")"

echo "[INFO] 停止并清理 EMQX 集群容器、网络与数据卷（down -v，数据将清空）..."
docker compose down -v
echo "[INFO] 清理完成"
echo "[INFO] 提示：如需保留数据重新部署，请使用 docker compose down（不带 -v）后再 docker compose up -d"
