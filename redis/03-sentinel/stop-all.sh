#!/usr/bin/env bash
# =============================================================================
# 停止并清理主从 + 哨兵全部容器、网络与数据卷（docker compose down -v）
# 说明：conf/ 目录下由 deploy.sh 生成的 6 份配置会保留，可直接再次 deploy
# =============================================================================
set -euo pipefail

info() { echo "[INFO] $*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

command -v docker >/dev/null 2>&1 || { echo "[ERROR] 未安装 docker"; exit 1; }

info "停止并删除全部容器、网络与数据卷（docker compose down -v）..."
docker compose down -v

info "清理完成（conf/ 下生成的配置已保留，重新部署直接执行 bash deploy.sh）"
