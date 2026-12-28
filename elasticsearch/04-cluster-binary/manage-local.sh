#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | status | start | stop | restart | verify | upgrade <版本>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/elasticsearch/cluster.env"
SERVICE="elasticsearch"
HTTP_PORT="${ES_HTTP_PORT:-9200}"
ES_VER="${ES_VER:-9.6.0}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  HTTP_PORT="${ES_HTTP_PORT:-9200}"
  ES_VER="${ES_VER:-9.6.0}"
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 Elasticsearch 节点）：
  deploy                  执行 install-es-node.sh 安装本机节点（需 ES_CLUSTER_NODES 与 root）
  status                  查看本机 systemd 状态与集群 health
  start | stop | restart  启停本机 elasticsearch 服务
  verify                  执行 04-cluster-binary/verify.sh 校验三节点集群
  upgrade <版本>          打印逐节点滚动升级步骤（不自动执行）
EOF
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"
}

wait_http_ready() {
  local i
  for i in $(seq 1 60); do
    if command -v curl >/dev/null 2>&1 && curl -fsS --noproxy '*' "http://127.0.0.1:${HTTP_PORT}/" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

ACTION="${1:-}"
ARG1="${2:-}"

case "${ACTION}" in
  ""|help|-h|--help) usage; exit 0 ;;
esac
load_env
require_root

case "${ACTION}" in
  deploy)
    [ -f "${SCRIPT_DIR}/install-es-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-es-node.sh"
    [ -n "${ES_CLUSTER_NODES:-}" ] || die "cluster-binary 部署本机节点需要设置 ES_CLUSTER_NODES=\"es1=IP1,es2=IP2,es3=IP3\""
    log_info "执行 ${SCRIPT_DIR}/install-es-node.sh 部署本机 Elasticsearch 节点"
    bash "${SCRIPT_DIR}/install-es-node.sh"
    log_ok "本机节点部署完成；请在三台节点都执行后运行：./manage.sh cluster-binary verify"
    ;;
  status)
    log_info "本机 Elasticsearch 服务状态"
    if systemctl is-active --quiet "${SERVICE}" 2>/dev/null; then
      log_ok "systemd 服务 ${SERVICE} 处于 active"
    else
      log_warn "systemd 服务 ${SERVICE} 未处于 active（状态：$(systemctl show -p ActiveState --value "${SERVICE}" 2>/dev/null || echo unknown)）"
    fi
    systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${SERVICE}" 2>/dev/null || true
    if command -v curl >/dev/null 2>&1; then
      echo "----- 本机根端点 -----"
      curl -fsS --noproxy '*' "http://127.0.0.1:${HTTP_PORT}/" 2>/dev/null | head -c 500 || log_warn "本机 HTTP ${HTTP_PORT} 访问失败"
      echo
      echo "----- 集群 health -----"
      curl -fsS --noproxy '*' "http://127.0.0.1:${HTTP_PORT}/_cluster/health?pretty" 2>/dev/null || log_warn "集群 health 查询失败"
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} ${SERVICE}"
    systemctl "${ACTION}" "${SERVICE}" || die "systemctl ${ACTION} ${SERVICE} 失败"
    if [ "${ACTION}" != "stop" ]; then
      wait_http_ready || die "服务已执行 ${ACTION}，但 HTTP ${HTTP_PORT} 在 120 秒内未就绪"
      log_ok "本机 Elasticsearch 已启动并监听 ${HTTP_PORT}"
    else
      log_ok "本机 Elasticsearch 已停止"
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
    cat <<EOF
[INFO] Elasticsearch 裸机二进制集群滚动升级到 ${ver}（当前本机记录版本：${ES_VER}）：
  1. 备份现有 /opt/elasticsearch 与 /etc/elasticsearch，准备 elasticsearch-${ver}-linux-<x86_64|aarch64>.tar.gz；
  2. 逐台升级：先升级 ${SCRIPT_DIR} 所在节点，安装时保留原 ES_CLUSTER_NODES，例如：
       sudo ES_VER=${ver} ES_CLUSTER_NODES="es1=IP1,es2=IP2,es3=IP3" bash ${SCRIPT_DIR}/install-es-node.sh
  3. 单台升级后等待节点回归（GET /_cluster/health 显示 3 节点且非 red），执行 bash ${SCRIPT_DIR}/verify.sh；
  4. 确认通过后再升级下一台；全部完成后再次执行 verify.sh；
  5. 回滚：systemctl stop elasticsearch，恢复升级前备份的 /opt/elasticsearch 与 /etc/elasticsearch，再 systemctl start elasticsearch。
[WARN] 跨大版本升级前请核对 Elasticsearch 官方升级路径与索引兼容性。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | status | start | stop | restart | verify | upgrade）"
    ;;
esac
