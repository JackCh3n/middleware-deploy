#!/usr/bin/env bash
# ============================================================
# 脚本名称: stop-all.sh
# 功能说明: 停止并清理 twemproxy + 3 节点 memcached 集群
#           （移除容器、自定义网络与关联卷、孤儿容器）
# 使用方式: bash stop-all.sh
# ============================================================
set -euo pipefail

# 任何命令失败时打印出错行号并以退出码 1 中止
trap 'echo "[ERROR] 脚本在第 ${LINENO} 行执行失败，已中止" >&2; exit 1' ERR

# 切换到脚本所在目录，保证能找到本目录的 docker-compose.yml
cd "$(dirname "$0")"

if ! command -v docker >/dev/null 2>&1; then
  echo "[ERROR] 未找到 docker 命令，请先安装 Docker"
  exit 1
fi

echo "[INFO] 停止并清理集群: docker compose down -v --remove-orphans ..."
docker compose down -v --remove-orphans
echo "[INFO] 集群已停止并清理完毕（twemproxy1/twemproxy2/mc1/mc2/mc3 容器、网络与卷均已移除）"
echo "[INFO] 注意: memcached 为纯内存存储，清理后数据不可恢复（生产环境请确认可接受回源重建）"
