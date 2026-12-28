#!/usr/bin/env bash
# =============================================================================
# EMQX 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | status | start | stop | restart | verify | upgrade <版本>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/emqx/cluster.env"
SECRET_ENV_FILE="/etc/emqx/cluster-secret.env"
SERVICE="emqx"

SAVED_NODES="${EMQX_CLUSTER_NODES:-}"
SAVED_MQTT="${EMQX_MQTT_PORT:-}"
SAVED_DASH="${EMQX_DASHBOARD_PORT:-}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }
run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }
env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  [ -n "${SAVED_NODES}" ] && EMQX_CLUSTER_NODES="${SAVED_NODES}"
  [ -n "${SAVED_MQTT}" ] && EMQX_MQTT_PORT="${SAVED_MQTT}"
  [ -n "${SAVED_DASH}" ] && EMQX_DASHBOARD_PORT="${SAVED_DASH}"
  EMQX_CLUSTER_NODES="${EMQX_CLUSTER_NODES:-}"
  EMQX_MQTT_PORT="${EMQX_MQTT_PORT:-1883}"
  EMQX_DASHBOARD_PORT="${EMQX_DASHBOARD_PORT:-18083}"
  EMQX_VERSION="${EMQX_VERSION:-${EMQX_VER:-5.8.9}}"
  EMQX_NODE_ATOM="${EMQX_NODE_ATOM:-${EMQX_NODE_NAME:-}@${EMQX_NODE_IP:-127.0.0.1}}"
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 EMQX 节点；verify 为集群级动作，任意一台 root 执行）：
  deploy                  执行 install-emqx-node.sh 安装本机节点（需 EMQX_CLUSTER_NODES 与 root）
  status                  查看本机 systemd、emqx ctl status、cluster status 与 Dashboard HTTP
  start | stop | restart  启停本机 emqx 服务
  verify                  执行 verify.sh 校验三节点集群、Dashboard API 与跨节点路由
  upgrade <版本>          打印逐节点滚动升级步骤（不自动执行）
EOF
}

require_root() { [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"; }

emqx_ready() {
  local out rc=0
  command -v emqx >/dev/null 2>&1 || return 1
  out="$(run_timeout 10 emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || printf '%s' "${out}" | grep -Eq 'is (started|running)'; then return 0; fi
  return 1
}
wait_ready() {
  local i
  for i in $(seq 1 60); do
    emqx_ready && return 0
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
    [ -f "${SCRIPT_DIR}/install-emqx-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-emqx-node.sh"
    if [ -z "${EMQX_CLUSTER_NODES}" ] && [ ! -f "${CLUSTER_ENV_FILE}" ]; then
      die "cluster-binary 部署本机节点需要设置 EMQX_CLUSTER_NODES=\"emqx1=IP1,emqx2=IP2,emqx3=IP3\""
    fi
    log_info "执行 ${SCRIPT_DIR}/install-emqx-node.sh 部署本机 EMQX 集群节点"
    bash "${SCRIPT_DIR}/install-emqx-node.sh"
    log_ok "本机节点部署完成；三台都执行后运行：./manage.sh cluster-binary verify"
    ;;
  status)
    log_info "本机 EMQX 服务状态（节点 ${EMQX_NODE_ATOM}）"
    if systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then log_ok "systemd 服务 ${SERVICE} 处于 active"; else log_warn "systemd 服务 ${SERVICE} 未处于 active（$(systemctl show -p ActiveState --value "${SERVICE}" 2>/dev/null || echo unknown)）"; fi
    systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${SERVICE}" 2>/dev/null || true
    if command -v emqx >/dev/null 2>&1; then
      echo "----- emqx ctl status -----"
      run_timeout 10 emqx ctl status 2>&1 || log_warn "emqx ctl status 执行失败"
      echo "----- emqx ctl cluster status -----"
      run_timeout 10 emqx ctl cluster status 2>&1 || log_warn "emqx ctl cluster status 执行失败"
    else
      log_warn "未找到 emqx 命令"
    fi
    if command -v curl >/dev/null 2>&1; then
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --noproxy '*' "http://127.0.0.1:${EMQX_DASHBOARD_PORT}/" 2>/dev/null || true)"
      echo "----- 本机 Dashboard HTTP ${code:-失败}（http://127.0.0.1:${EMQX_DASHBOARD_PORT}/）-----"
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} ${SERVICE}"
    systemctl "${ACTION}" "${SERVICE}" || die "systemctl ${ACTION} ${SERVICE} 失败"
    if [ "${ACTION}" != "stop" ]; then
      wait_ready || die "服务已执行 ${ACTION}，但 emqx 在 120 秒内未就绪"
      log_ok "本机 EMQX 已就绪"
    else
      log_ok "本机 EMQX 已停止"
    fi
    ;;
  verify)
    [ -f "${SCRIPT_DIR}/verify.sh" ] || die "未找到 ${SCRIPT_DIR}/verify.sh"
    log_info "执行集群验证：${SCRIPT_DIR}/verify.sh"
    bash "${SCRIPT_DIR}/verify.sh"
    ;;
  upgrade)
    [ -n "${ARG1}" ] || die "用法：./manage.sh cluster-binary upgrade <版本>"
    ver="${ARG1#v}"
    port="${EMQX_DASHBOARD_PORT:-18083}"
    cat <<EOF
[INFO] EMQX 裸机二进制三节点集群滚动升级到 ${ver}（当前记录版本：${EMQX_VERSION}）：
  1. 备份 ${SECRET_ENV_FILE}、${CLUSTER_ENV_FILE}、/etc/emqx/emqx.conf 与 /var/lib/emqx，并执行 emqx ctl data export 留存配置备份；
  2. 逐台节点升级（一次只操作一台，保持另外两台 running，集群 2/3 可用）：
       - 先让节点离群：emqx ctl cluster leave（种子节点操作后需重新 join）；
       - 停止服务并升级软件包到 ${ver}（保持 /etc/emqx/emqx.conf 中 node.name/cookie/seeds 不变）；
       - 启动服务并等待 emqx ctl status 就绪，必要时 emqx ctl cluster join ${EMQX_NODE_ATOM}；
       - 在任意节点执行 emqx ctl cluster status 确认三节点 running，再升级下一台；
  3. 全部完成后执行 ./manage.sh cluster-binary verify 与 Dashboard 登录验证；
  4. 回滚：停止 emqx，降级软件包并恢复备份配置/数据目录，再启动并确认三节点 running。
[WARN] 升级前三台必须使用相同版本、相同 Cookie 与相同 Dashboard 密码；不要同时停超过 1 个节点。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | status | start | stop | restart | verify | upgrade）"
    ;;
esac