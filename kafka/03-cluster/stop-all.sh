#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 3 节点集群停止与清理脚本
#
# 功能：docker compose down -v，删除 kafka1/kafka2/kafka3 三个容器、集群网络
#       kafka-cluster-net 以及全部数据卷（kafka1-data / kafka2-data / kafka3-data）。
# 注意：-v 会连数据卷一起删除，集群数据（含 KRaft 元数据）将被清空，仅用于演示/测试环境。
#       生产环境如需保留数据，请改用：docker compose down（不带 -v），
#       或日常启停使用：../manage.sh cluster stop（compose stop，保留容器与卷）。
#
# 用法：bash stop-all.sh
# =============================================================================
set -euo pipefail

info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

cd "$(dirname "$0")"

command -v docker >/dev/null 2>&1 || error "未找到 docker 命令，请先安装 Docker"
docker compose version >/dev/null 2>&1 || error "未检测到 Docker Compose V2（docker compose 子命令）"

info "停止并清理 Kafka 集群容器、网络与数据卷（down -v，数据将清空）..."
if ! docker compose down -v; then
  error "docker compose down -v 执行失败，请检查：docker compose ps -a"
fi
info "清理完成"
info "提示：如需保留数据重新部署，请使用 docker compose down（不带 -v）后再 docker compose up -d；"
info "      清空数据后重新启动会按 docker-compose.yml 的固定 CLUSTER_ID 自动 format 新的 KRaft 存储"
