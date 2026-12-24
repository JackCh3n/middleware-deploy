#!/usr/bin/env bash
# =============================================================================
# MinIO 4 节点集群停止与清理脚本
#
# 功能：docker compose down -v，删除 minio1~minio4 四个容器、集群网络
#       minio-cluster-net 以及全部数据卷 minio1-data~minio4-data。
# 注意：-v 会连数据卷一起删除，集群内的 bucket/object 将全部清空，
#       仅用于演示/测试环境；生产环境如需保留数据请改用：
#         cd 03-cluster && docker compose down
#
# 用法：bash stop-all.sh
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

log_info() { echo "[INFO] ==> $*"; }

command -v docker >/dev/null 2>&1 || { echo "[ERROR] 未找到 docker 命令" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "[ERROR] 未检测到 Docker Compose V2" >&2; exit 1; }

log_info "停止并清理 MinIO 集群容器、网络与数据卷（down -v，数据将清空）..."
docker compose down -v
log_info "清理完成"
echo "[INFO] 提示：如需保留数据重新部署，请使用 docker compose down（不带 -v）后再 docker compose up -d"
