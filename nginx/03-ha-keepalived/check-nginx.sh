#!/usr/bin/env bash
# =============================================================================
# Keepalived vrrp_script 健康检测脚本: 检测本机 nginx 进程存活
# 逻辑:
#   1. nginx 进程存在            -> exit 0（正常，不触发降权）
#   2. 进程不存在 -> 先尝试自愈   -> systemctl restart nginx
#      2.1 自愈成功              -> exit 0（优先自愈，避免不必要漂移）
#      2.2 自愈仍失败            -> exit 1（配合 keepalived weight -30 降权:
#                                  主节点 100-30=70 < 备节点 90，触发 VIP 漂移；
#                                  恢复后 rise 2 次检测成功权重回升，VIP 抢回）
# 日志: /var/log/chk-nginx.log
# =============================================================================
set -euo pipefail

LOG_FILE="/var/log/chk-nginx.log"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "${LOG_FILE}"; }

# 1. 进程存在，直接返回正常
if pgrep -x nginx >/dev/null 2>&1; then
    exit 0
fi

# 2. 进程不存在，尝试自愈
log "[INFO] 未检测到 nginx 进程，尝试 systemctl restart nginx 自愈 ..."
systemctl restart nginx >/dev/null 2>&1 || true
sleep 2

# 3. 自愈结果判断
if pgrep -x nginx >/dev/null 2>&1; then
    log "[INFO] nginx 自愈重启成功，无需 VIP 漂移"
    exit 0
fi

log "[ERROR] nginx 自愈重启失败，exit 1 触发 weight -30 降权与 VIP 漂移"
exit 1
