#!/usr/bin/env bash
# =============================================================================
# MinIO 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | status | start | stop | restart | verify | upgrade <tag>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/minio/cluster.env"
SERVICE="minio"
API_PORT="${MINIO_API_PORT:-9000}"
MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

SAVED_CLUSTER_NODES="${MINIO_CLUSTER_NODES:-}"
load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  [ -n "${SAVED_CLUSTER_NODES}" ] && MINIO_CLUSTER_NODES="${SAVED_CLUSTER_NODES}"
  API_PORT="${MINIO_API_PORT:-9000}"
  MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
}
usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 MinIO 节点）：
  deploy                  执行 install-minio-node.sh 安装本机节点（需 MINIO_CLUSTER_NODES 与 root）
  status                  查看本机 systemd 状态与健康检查
  start | stop | restart  启停本机 minio 服务
  verify                  执行 04-cluster-binary/verify.sh 校验 4 节点分布式集群
  upgrade <tag>           打印逐节点滚动升级步骤（不自动执行）
EOF
}
require_root() { [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"; }
wait_ready() {
  local i code
  for i in $(seq 1 45); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${API_PORT}/minio/health/live" 2>/dev/null || true)"
    [ "${code}" = "200" ] && return 0
    sleep 2
  done
  return 1
}

ACTION="${1:-}"; ARG1="${2:-}"
case "${ACTION}" in ""|help|-h|--help) usage; exit 0 ;; esac
load_env
require_root

case "${ACTION}" in
  deploy)
    [ -f "${SCRIPT_DIR}/install-minio-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-minio-node.sh"
    [ -n "${MINIO_CLUSTER_NODES:-}" ] || die "cluster-binary 部署本机节点需要设置 MINIO_CLUSTER_NODES=\"minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4\""
    log_info "执行 ${SCRIPT_DIR}/install-minio-node.sh 部署本机 MinIO 节点"
    bash "${SCRIPT_DIR}/install-minio-node.sh"
    log_ok "本机节点部署完成；请四台都执行后运行：./manage.sh cluster-binary verify"
    ;;
  status)
    log_info "本机 MinIO 服务状态"
    if systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then
      log_ok "systemd 服务 ${SERVICE} 处于 active"
    else
      log_warn "systemd 服务 ${SERVICE} 未处于 active（状态：$(systemctl show -p ActiveState --value "${SERVICE}" 2>/dev/null || echo unknown)）"
    fi
    systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${SERVICE}" 2>/dev/null || true
    if command -v curl >/dev/null 2>&1; then
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${API_PORT}/minio/health/live" 2>/dev/null || true)"
      echo "----- 本机 /minio/health/live HTTP=${code:-失败} -----"
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${API_PORT}/minio/health/cluster" 2>/dev/null || true)"
      echo "----- 本机 /minio/health/cluster HTTP=${code:-失败} -----"
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} ${SERVICE}"
    systemctl "${ACTION}" "${SERVICE}" || die "systemctl ${ACTION} ${SERVICE} 失败"
    if [ "${ACTION}" != "stop" ]; then
      wait_ready || die "服务已执行 ${ACTION}，但 HTTP ${API_PORT} 在 90 秒内未就绪"
      log_ok "本机 MinIO 已启动并监听 ${API_PORT}"
    else
      log_ok "本机 MinIO 已停止"
    fi
    ;;
  verify)
    [ -f "${SCRIPT_DIR}/verify.sh" ] || die "未找到 ${SCRIPT_DIR}/verify.sh"
    log_info "执行集群验证：${SCRIPT_DIR}/verify.sh"
    bash "${SCRIPT_DIR}/verify.sh"
    ;;
  upgrade)
    [ -n "${ARG1}" ] || die "用法：./manage.sh cluster-binary upgrade <tag>"
    cat <<EOF
[INFO] MinIO 裸机二进制集群滚动升级到 ${ARG1}（当前本机记录版本：${MINIO_VERSION}）：
  1. 备份本机 /var/lib/minio/data、/etc/minio、/usr/local/bin/minio；
  2. 在联网机器构建/准备新 tag 的 minio（及 mc）二进制，校验 sha256 后分发到各节点 /usr/local/src/minio；
  3. 逐台升级：先停 minio，替换 /usr/local/bin/minio，保留 /etc/minio 与数据目录，再启动并确认 /minio/health/live 与 /minio/health/cluster 返回 200；
  4. 单台恢复后再升级下一台，全部完成后执行 ./manage.sh cluster-binary verify；
  5. 回滚：停 minio，恢复升级前二进制与 /etc/minio 备份，再启动并 verify。
[WARN] MinIO 社区版已归档且分布式升级有兼容性要求，跨大版本升级前请先核对官方 release notes 并完整备份数据。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | status | start | stop | restart | verify | upgrade）"
    ;;
esac
