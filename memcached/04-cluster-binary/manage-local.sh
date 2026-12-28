#!/usr/bin/env bash
# =============================================================================
# Memcached + twemproxy 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | status | start | stop | restart | verify | upgrade <版本>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/memcached-cluster/cluster.env"
MC_SERVICE="memcached-cluster"
NUT_SERVICE="nutcracker"

SAVED_NODES="${MEMCACHED_CLUSTER_NODES:-}"
SAVED_MC="${MEMCACHED_PORT:-}"
SAVED_PROXY="${PROXY_PORT:-}"
SAVED_STATS="${PROXY_STATS_PORT:-}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }
run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  [ -n "${SAVED_NODES}" ] && MEMCACHED_CLUSTER_NODES="${SAVED_NODES}"
  [ -n "${SAVED_MC}" ] && MEMCACHED_PORT="${SAVED_MC}"
  [ -n "${SAVED_PROXY}" ] && PROXY_PORT="${SAVED_PROXY}"
  [ -n "${SAVED_STATS}" ] && PROXY_STATS_PORT="${SAVED_STATS}"
  MEMCACHED_CLUSTER_NODES="${MEMCACHED_CLUSTER_NODES:-}"
  MEMCACHED_PORT="${MEMCACHED_PORT:-11211}"
  PROXY_PORT="${PROXY_PORT:-22121}"
  PROXY_STATS_PORT="${PROXY_STATS_PORT:-22222}"
  MC_MEM_MB="${MC_MEM_MB:-512}"
  MC_MAX_CONN="${MC_MAX_CONN:-8192}"
  TWEMPROXY_VER="${TWEMPROXY_VER:-master}"
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机节点；verify 为集群级动作，任意一台执行）：
  deploy                  执行 install-memcached-node.sh 安装本机节点（需 MEMCACHED_CLUSTER_NODES 与 root）
  status                  查看本机 memcached-cluster / nutcracker 服务、stats 与代理端口
  start | stop | restart  启停本机 memcached-cluster 与 nutcracker 服务
  verify                  执行 verify.sh 校验三节点分片与跨代理读写
  upgrade <版本>          打印逐节点滚动升级步骤（不自动执行）
EOF
}

require_root() { [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"; }

mc_stats_ok() {
  local nc_bin
  nc_bin="$(command -v nc || command -v nc.openbsd || command -v ncat || true)"
  [ -n "${nc_bin}" ] || return 1
  printf 'stats\r\nquit\r\n' | run_timeout 3 "${nc_bin}" 127.0.0.1 "${MEMCACHED_PORT}" 2>/dev/null | grep -q '^STAT pid'
}
proxy_ok() {
  run_timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/${PROXY_PORT}" 2>/dev/null
}
wait_services() {
  local i
  for i in $(seq 1 45); do
    mc_stats_ok && proxy_ok && return 0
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
    [ -f "${SCRIPT_DIR}/install-memcached-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-memcached-node.sh"
    if [ -z "${MEMCACHED_CLUSTER_NODES}" ] && [ ! -f "${CLUSTER_ENV_FILE}" ]; then
      die "cluster-binary 部署本机节点需要设置 MEMCACHED_CLUSTER_NODES=\"mc1=IP1,mc2=IP2,mc3=IP3\""
    fi
    log_info "执行 ${SCRIPT_DIR}/install-memcached-node.sh 部署本机 Memcached + nutcracker 节点"
    bash "${SCRIPT_DIR}/install-memcached-node.sh"
    log_ok "本机节点部署完成；三台都执行后运行：./manage.sh cluster-binary verify"
    ;;
  status)
    log_info "本机 Memcached + nutcracker 节点状态（memcached:${MEMCACHED_PORT}，proxy:${PROXY_PORT}，stats:${PROXY_STATS_PORT}）"
    for svc in "${MC_SERVICE}" "${NUT_SERVICE}"; do
      if systemctl is-active --quiet "${svc}" 2>/dev/null; then log_ok "systemd 服务 ${svc} 处于 active"; else log_warn "systemd 服务 ${svc} 未处于 active（$(systemctl show -p ActiveState --value "${svc}" 2>/dev/null || echo unknown)）"; fi
      systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${svc}" 2>/dev/null || true
    done
    nc_bin="$(command -v nc || command -v nc.openbsd || command -v ncat || true)"
    if [ -n "${nc_bin}" ]; then
      echo "----- 本机 memcached stats 摘要 -----"
      printf 'stats\r\nquit\r\n' | run_timeout 5 "${nc_bin}" 127.0.0.1 "${MEMCACHED_PORT}" 2>/dev/null | tr -d '\r' | grep -E '^STAT (pid|uptime|curr_items|bytes|version|limit_maxbytes|max_connections|curr_connections)' || log_warn "memcached stats 获取失败"
      echo "----- 本机 nutcracker stats 端口 -----"
      run_timeout 5 "${nc_bin}" 127.0.0.1 "${PROXY_STATS_PORT}" 2>/dev/null | head -c 800 || log_warn "nutcracker stats 获取失败"
      echo
    else
      log_warn "未找到 nc/ncat，跳过 stats 查询"
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} ${MC_SERVICE} ${NUT_SERVICE} ..."
    if [ "${ACTION}" = "stop" ]; then
      systemctl stop "${NUT_SERVICE}" || die "停止 ${NUT_SERVICE} 失败"
      systemctl stop "${MC_SERVICE}" || die "停止 ${MC_SERVICE} 失败"
      log_ok "本机 memcached-cluster 与 nutcracker 已停止"
    else
      systemctl "${ACTION}" "${MC_SERVICE}" || die "systemctl ${ACTION} ${MC_SERVICE} 失败"
      systemctl "${ACTION}" "${NUT_SERVICE}" || die "systemctl ${ACTION} ${NUT_SERVICE} 失败"
      wait_services || die "服务已执行 ${ACTION}，但 memcached/nutcracker 在 90 秒内未就绪"
      log_ok "本机 memcached-cluster 与 nutcracker 已就绪"
    fi
    ;;
  verify)
    [ -f "${SCRIPT_DIR}/verify.sh" ] || die "未找到 ${SCRIPT_DIR}/verify.sh"
    log_info "执行集群验证：${SCRIPT_DIR}/verify.sh"
    bash "${SCRIPT_DIR}/verify.sh"
    ;;
  upgrade)
    [ -n "${ARG1}" ] || die "用法：./manage.sh cluster-binary upgrade <版本>"
    cat <<EOF
[INFO] Memcached + twemproxy 裸机 3 节点分片集群滚动升级到 ${ARG1}（当前记录：memcached 包由系统包管理器升级，twemproxy=${TWEMPROXY_VER}）：
  1. 备份 /etc/nutcracker/nutcracker.yml 与 ${CLUSTER_ENV_FILE}；Memcached 纯内存无持久化，升级前告知业务会回源/缓存冷启动；
  2. 逐台升级 memcached（一次只重启一台）：安装目标版本 memcached 包（yum/apt），systemctl restart ${MC_SERVICE}，确认端口 ${MEMCACHED_PORT} stats 正常；nutcracker 配置 auto_eject_hosts 会自动临时摘除/恢复故障节点；
  3. 三台 memcached 完成后，逐台替换 /usr/local/sbin/nutcracker（重新编译或预编译新版本），systemctl restart ${NUT_SERVICE}，确认代理端口 ${PROXY_PORT} 可连接、stats ${PROXY_STATS_PORT} 有输出；
  4. 全部完成后执行 ./manage.sh cluster-binary verify；
  5. 回滚：恢复旧二进制/包与配置，重启服务并 verify。
[WARN] Memcached 无副本，节点重启期间该节点缓存数据丢失；升级会触发回源，请低峰期逐台执行并确认数据库/下游容量。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | status | start | stop | restart | verify | upgrade）"
    ;;
esac