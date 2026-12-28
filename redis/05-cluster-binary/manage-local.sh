#!/usr/bin/env bash
# =============================================================================
# Redis 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | create | status | start | stop | restart | verify | upgrade <版本>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/redis-cluster/cluster.env"
ENV_FILE="/etc/redis-cluster/redis.env"
REDIS_CLI="/usr/local/redis/bin/redis-cli"

SAVED_NODES="${REDIS_CLUSTER_NODES:-}"
SAVED_PASS="${REDIS_PASS:-}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  [ -n "${SAVED_NODES}" ] && REDIS_CLUSTER_NODES="${SAVED_NODES}"
  local file_pass=""
  if [ -f "${ENV_FILE}" ]; then file_pass="$(env_val REDISCLI_AUTH "${ENV_FILE}")"; fi
  if [ -n "${SAVED_PASS}" ]; then
    REDIS_PASS="${SAVED_PASS}"
  elif [ -n "${file_pass}" ]; then
    REDIS_PASS="${file_pass}"
  fi
  REDIS_PASS="${REDIS_PASS:-}"
  REDIS_BASE_PORT="${REDIS_BASE_PORT:-7000}"
  PORT1="${REDIS_BASE_PORT}"; PORT2=$((REDIS_BASE_PORT + 1))
  REDIS_VERSION="${REDIS_VERSION:-${REDIS_VER:-8.12.2}}"
  [ -x "${REDIS_CLI}" ] || REDIS_CLI="$(command -v redis-cli 2>/dev/null || echo /usr/local/redis/bin/redis-cli)"
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 Redis 节点；create/verify 为集群级动作，任意一台执行）：
  deploy                  执行 install-redis-node.sh 安装本机节点（需 REDIS_CLUSTER_NODES 与 root）
  create                  执行 create-cluster.sh 创建 3 主 3 从集群（三台安装完成后执行一次）
  status                  查看本机两个 Redis 实例服务状态、PING 与集群信息
  start | stop | restart  启停本机 redis-cluster@7000 / redis-cluster@7001
  verify                  执行 verify.sh 校验 6 实例/3 主 3 从/跨节点读写
  upgrade <版本>          打印逐节点滚动升级步骤（不自动执行）
EOF
}

require_root() { [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"; }

ping_port() {
  local port="$1" out
  [ -x "${REDIS_CLI}" ] || return 1
  [ -n "${REDIS_PASS}" ] || return 1
  out="$(REDISCLI_AUTH="${REDIS_PASS}" "${REDIS_CLI}" -p "${port}" --no-auth-warning ping 2>/dev/null | tr -d '\r' || true)"
  [ "${out}" = "PONG" ]
}
wait_ping() {
  local port="$1" i
  for i in $(seq 1 45); do
    ping_port "${port}" && return 0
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
    [ -f "${SCRIPT_DIR}/install-redis-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-redis-node.sh"
    if [ -z "${REDIS_CLUSTER_NODES:-}" ] && [ ! -f "${CLUSTER_ENV_FILE}" ]; then
      die "cluster-binary 部署本机节点需要设置 REDIS_CLUSTER_NODES=\"redis1=IP1,redis2=IP2,redis3=IP3\""
    fi
    log_info "执行 ${SCRIPT_DIR}/install-redis-node.sh 部署本机 Redis 集群节点"
    bash "${SCRIPT_DIR}/install-redis-node.sh"
    log_ok "本机节点部署完成；三台都执行后运行：./manage.sh cluster-binary create"
    ;;
  create)
    [ -f "${SCRIPT_DIR}/create-cluster.sh" ] || die "未找到 ${SCRIPT_DIR}/create-cluster.sh"
    log_info "执行建群脚本：${SCRIPT_DIR}/create-cluster.sh"
    bash "${SCRIPT_DIR}/create-cluster.sh"
    ;;
  status)
    log_info "本机 Redis Cluster 节点状态（端口 ${PORT1} / ${PORT2}）"
    for port in "${PORT1}" "${PORT2}"; do
      unit="redis-cluster@${port}"
      if systemctl is-active --quiet "${unit}" 2>/dev/null; then
        log_ok "systemd 服务 ${unit} 处于 active"
      else
        log_warn "systemd 服务 ${unit} 未处于 active（$(systemctl show -p ActiveState --value "${unit}" 2>/dev/null || echo unknown)）"
      fi
      systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${unit}" 2>/dev/null || true
      if ping_port "${port}"; then
        log_ok "端口 ${port} PING -> PONG"
      else
        log_warn "端口 ${port} PING 失败（或未获取到密码）"
      fi
    done
    if ping_port "${PORT1}"; then
      echo "----- 本机 cluster info -----"
      REDISCLI_AUTH="${REDIS_PASS}" "${REDIS_CLI}" -p "${PORT1}" --no-auth-warning cluster info 2>/dev/null | tr -d '\r' || true
      echo "----- 集群拓扑（cluster nodes）-----"
      REDISCLI_AUTH="${REDIS_PASS}" "${REDIS_CLI}" -p "${PORT1}" --no-auth-warning cluster nodes 2>/dev/null | tr -d '\r' || true
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} 本机 Redis 实例..."
    for port in "${PORT1}" "${PORT2}"; do
      systemctl "${ACTION}" "redis-cluster@${port}" || die "systemctl ${ACTION} redis-cluster@${port} 失败"
    done
    if [ "${ACTION}" != "stop" ]; then
      for port in "${PORT1}" "${PORT2}"; do
        wait_ping "${port}" || die "端口 ${port} 在 90 秒内未返回 PONG"
      done
      log_ok "本机两个实例已启动并返回 PONG"
    else
      log_ok "本机两个实例已停止"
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
[INFO] Redis Cluster 裸机二进制滚动升级到 ${ver}（当前记录版本：${REDIS_VERSION}）：
  1. 备份 /usr/local/redis、/etc/redis-cluster 与各实例数据目录 ${DATA_ROOT:-/var/lib/redis-cluster}；
  2. 准备 redis-${ver}.tar.gz 或预编译 redis-server/redis-cli，逐台替换本机二进制（可先只替换从节点实例）；
  3. 每台升级后逐个实例重启并确认 PONG 与 cluster_state:ok：systemctl restart redis-cluster@${PORT1} / redis-cluster@${PORT2}；
  4. 3 台节点副本升级完成后再用 CLUSTER FAILOVER 切换主节点并升级原主实例（一次只处理一个主节点，避免多主同时不可用）；
  5. 全部完成后执行 ./manage.sh cluster-binary verify；
  6. 回滚：停止本机实例，恢复升级前二进制与配置，再启动并确认 cluster_state:ok。
[WARN] 升级前必须确认集群 cluster_state:ok 且无故障节点；Redis 8.x 需要 gcc 10+ 或预编译二进制。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | create | status | start | stop | restart | verify | upgrade）"
    ;;
esac