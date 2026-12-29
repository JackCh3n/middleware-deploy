#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | setup | status | start | stop | restart | verify | upgrade <版本>
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/mysql/cluster.env"
SECRET_ENV_FILE="/etc/mysql/cluster-secret.env"
MYSQL_BIN="${MYSQL_BIN:-mysql}"
MYSQL_ADMIN_BIN="${MYSQL_ADMIN_BIN:-mysqladmin}"

SAVED_NODES="${MYSQL_CLUSTER_NODES:-}"
SAVED_PORT="${MYSQL_PORT:-}"
SAVED_REPL="${MYSQL_REPL_PASS:-}"
SAVED_MYSQL_VERSION="${MYSQL_VERSION:-}"

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }
env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # 按白名单逐行读取，兼容旧版 cluster.env 中未加引号的完整版本串（含空格/括号）
    local _k _v
    for _k in MYSQL_CLUSTER_NODES MYSQL_NODE_NAME MYSQL_NODE_IP MYSQL_NODE_ROLE MYSQL_SERVER_ID \
              MYSQL_PORT MYSQL_MASTER_NAME MYSQL_MASTER_IP MYSQL_MAJOR MYSQL_SERVER_VERSION \
              MYSQL_VERSION MYSQL_SERVICE MYSQL_CONFIG MYSQL_LOG_ERROR; do
      _v="$(env_val "${_k}" "${CLUSTER_ENV_FILE}")"
      if [ -n "${_v}" ]; then printf -v "${_k}" '%s' "${_v}"; fi
    done
  fi
  if [ -f "${SECRET_ENV_FILE}" ]; then
    file_repl="$(env_val MYSQL_REPL_PASS "${SECRET_ENV_FILE}")"
    file_root="$(env_val MYSQL_ROOT_PASS "${SECRET_ENV_FILE}")"
    [ -z "${SAVED_REPL}" ] && [ -n "${file_repl}" ] && MYSQL_REPL_PASS="${file_repl}"
    [ -z "${MYSQL_ROOT_PASS:-}" ] && [ -n "${file_root}" ] && MYSQL_ROOT_PASS="${file_root}"
  fi
  [ -n "${SAVED_NODES}" ] && MYSQL_CLUSTER_NODES="${SAVED_NODES}"
  [ -n "${SAVED_PORT}" ] && MYSQL_PORT="${SAVED_PORT}"
  MYSQL_CLUSTER_NODES="${MYSQL_CLUSTER_NODES:-}"
  MYSQL_PORT="${MYSQL_PORT:-3306}"
  MYSQL_SERVICE="${MYSQL_SERVICE:-mysqld}"
  MYSQL_NODE_ROLE="${MYSQL_NODE_ROLE:-unknown}"
  MYSQL_NODE_NAME="${MYSQL_NODE_NAME:-本机}"
  MYSQL_MASTER_IP="${MYSQL_MASTER_IP:-}"
  # 兼容旧版 cluster.env（MYSQL_VERSION=<mysqld --version 全串>）与新版（MYSQL_SERVER_VERSION/MYSQL_MAJOR）
  if [ -z "${MYSQL_SERVER_VERSION:-}" ]; then
    case "${MYSQL_VERSION:-}" in
      8.4|8.4.13|5.7|5.7.44|"") : ;;
      *) MYSQL_SERVER_VERSION="${MYSQL_VERSION}" ;;
    esac
  fi
  if [ -n "${SAVED_MYSQL_VERSION}" ]; then
    MYSQL_VERSION="${SAVED_MYSQL_VERSION}"
  else
    case "${MYSQL_VERSION:-}" in
      8.4|8.4.13|5.7|5.7.44|"") : ;;
      *) unset MYSQL_VERSION || true ;;
    esac
  fi
  MYSQL_SERVER_VERSION="${MYSQL_SERVER_VERSION:-unknown}"
  MYSQL_MAJOR="${MYSQL_MAJOR:-}"
  if [ -z "${MYSQL_MAJOR}" ]; then
    case "${MYSQL_SERVER_VERSION}" in
      5.7*) MYSQL_MAJOR="5.7" ;;
      *) MYSQL_MAJOR="8.4" ;;
    esac
  fi
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 MySQL 节点；setup/verify 为集群级动作，任意一台 root 执行）：
  deploy                  执行 install-mysql-node.sh 安装本机节点（需 MYSQL_CLUSTER_NODES 与 root；
                          可用 MYSQL_VERSION=5.7.44 选择 5.7 兼容分支，仅 EL7 x86_64）
  setup                   执行 setup-replication.sh 建立一主二从 GTID 复制（三台安装完成后执行一次）
  status                  查看本机 systemd 状态、ping、角色与复制状态
  start | stop | restart  启停本机 MySQL 服务
  verify                  执行 verify.sh 校验三节点配置与主从数据一致
  upgrade <版本>          打印逐节点主从滚动升级步骤（不自动执行；5.7 -> 8.4 需 8.0 中转或备份导入）
EOF
}

require_root() { [ "$(id -u)" -eq 0 ] || die "本操作需要 root 权限，请使用 sudo"; }

ping_local() {
  [ -x "$(command -v "${MYSQL_BIN}" 2>/dev/null || true)" ] || return 1
  if [ -n "${MYSQL_ROOT_PASS:-}" ]; then
    "${MYSQL_ADMIN_BIN}" -uroot -p"${MYSQL_ROOT_PASS}" ping >/dev/null 2>&1 && return 0
  fi
  pgrep -x mysqld >/dev/null 2>&1 || [ -S /var/run/mysqld/mysqld.sock ] || [ -S /var/lib/mysql/mysql.sock ] || return 1
}
wait_ping() {
  local i
  for i in $(seq 1 60); do
    if "${MYSQL_ADMIN_BIN}" -uroot -p"${MYSQL_ROOT_PASS:-}" ping >/dev/null 2>&1 || "${MYSQL_ADMIN_BIN}" ping >/dev/null 2>&1; then return 0; fi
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
    [ -f "${SCRIPT_DIR}/install-mysql-node.sh" ] || die "未找到 ${SCRIPT_DIR}/install-mysql-node.sh"
    if [ -z "${MYSQL_CLUSTER_NODES}" ] && [ ! -f "${CLUSTER_ENV_FILE}" ]; then
      die "cluster-binary 部署本机节点需要设置 MYSQL_CLUSTER_NODES=\"mysql1=IP1,mysql2=IP2,mysql3=IP3\""
    fi
    log_info "执行 ${SCRIPT_DIR}/install-mysql-node.sh 部署本机 MySQL 集群节点（版本：${MYSQL_VERSION:-默认 8.4.13}）"
    bash "${SCRIPT_DIR}/install-mysql-node.sh"
    log_ok "本机节点部署完成；三台都执行后运行：./manage.sh cluster-binary setup"
    ;;
  setup)
    [ -f "${SCRIPT_DIR}/setup-replication.sh" ] || die "未找到 ${SCRIPT_DIR}/setup-replication.sh"
    log_info "执行复制搭建脚本：${SCRIPT_DIR}/setup-replication.sh"
    bash "${SCRIPT_DIR}/setup-replication.sh"
    ;;
  status)
    log_info "本机 MySQL 服务状态（节点 ${MYSQL_NODE_NAME}，角色 ${MYSQL_NODE_ROLE}，server-id=${MYSQL_SERVER_ID:-?}，版本 ${MYSQL_SERVER_VERSION}）"
    if systemctl is-active --quiet "${MYSQL_SERVICE}" 2>/dev/null; then log_ok "systemd 服务 ${MYSQL_SERVICE} 处于 active"; else log_warn "systemd 服务 ${MYSQL_SERVICE} 未处于 active（$(systemctl show -p ActiveState --value "${MYSQL_SERVICE}" 2>/dev/null || echo unknown)）"; fi
    systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp "${MYSQL_SERVICE}" 2>/dev/null || true
    if command -v "${MYSQL_ADMIN_BIN}" >/dev/null 2>&1; then
      if [ -n "${MYSQL_ROOT_PASS:-}" ]; then
        "${MYSQL_ADMIN_BIN}" -uroot -p"${MYSQL_ROOT_PASS}" ping 2>/dev/null && log_ok "mysqladmin ping 通过" || log_warn "mysqladmin ping 失败（可能密码未加载）"
      else
        "${MYSQL_ADMIN_BIN}" ping 2>/dev/null && log_ok "mysqladmin ping 通过" || log_warn "mysqladmin ping 失败"
      fi
    fi
    if [ -n "${MYSQL_ROOT_PASS:-}" ] && command -v "${MYSQL_BIN}" >/dev/null 2>&1; then
      echo "----- 本机角色与复制配置 -----"
      "${MYSQL_BIN}" -uroot -p"${MYSQL_ROOT_PASS}" -N -s -e "SELECT @@server_id, @@read_only, @@gtid_mode, @@log_bin;" 2>/dev/null || true
      if [ "${MYSQL_NODE_ROLE}" = "slave" ]; then
        echo "----- 本机复制状态 -----"
        if [ "${MYSQL_MAJOR}" = "5.7" ]; then
          "${MYSQL_BIN}" -uroot -p"${MYSQL_ROOT_PASS}" -e "SHOW SLAVE STATUS\\G" 2>/dev/null | grep -E 'Master_Host|Slave_IO_Running|Slave_SQL_Running|Seconds_Behind_Master|Last_.*_Error' || true
        else
          "${MYSQL_BIN}" -uroot -p"${MYSQL_ROOT_PASS}" -e "SHOW REPLICA STATUS\\G" 2>/dev/null | grep -E 'Source_Host|Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Source|Last_.*_Error' || true
        fi
      fi
    fi
    ;;
  start|stop|restart)
    log_info "执行 systemctl ${ACTION} ${MYSQL_SERVICE}"
    systemctl "${ACTION}" "${MYSQL_SERVICE}" || die "systemctl ${ACTION} ${MYSQL_SERVICE} 失败"
    if [ "${ACTION}" != "stop" ]; then
      wait_ping || die "服务已执行 ${ACTION}，但 MySQL 在 120 秒内未就绪"
      log_ok "本机 MySQL 已启动并就绪"
    else
      log_ok "本机 MySQL 已停止"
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
[INFO] MySQL 裸机一主二从集群滚动升级到 ${ver}（当前记录版本：${MYSQL_SERVER_VERSION}，版本分支：${MYSQL_MAJOR}）：
  1. 备份主库与两从库数据（mysqldump --all-databases --single-transaction --source-data=2 或物理备份）及 /etc/my.cnf、${SECRET_ENV_FILE}；
  2. 先升级两个从节点（slave 只读不影响业务写入）：逐台停止 ${MYSQL_SERVICE}、安装目标版本软件包、保留 /etc/my.cnf 与 /var/lib/mysql、启动并等待 mysqladmin ping；
  3. 在两个从库确认复制状态（8.x：Replica_IO_Running/Replica_SQL_Running/Seconds_Behind_Source；
     5.7：Slave_IO_Running/Slave_SQL_Running/Seconds_Behind_Master）均为正常且延迟追平；
  4. 再升级主节点：业务低峰期停止写流量，按需切换/停应用，升级软件包并启动，确认主库可写、GTID 连续；从库自动以 GTID 追平；
  5. 全部完成后执行 ./manage.sh cluster-binary verify；
  6. 回滚：停止服务，恢复升级前软件包与数据备份/配置，再启动并核对复制状态。
[WARN] 主从复制不是自动故障转移集群；升级前确认复制健康并准备回滚与切换预案，禁止跨大版本直接降级。
[WARN] MySQL 5.7 已于 2023-10-31 EOL，5.7.44 为最终版；不支持 5.7 -> 8.4 直接原地升级，需经 8.0 中转或备份导入新版本实例。
EOF
    log_ok "升级步骤已输出（未自动执行）"
    ;;
  *)
    die "未知动作：${ACTION}（可选 deploy | setup | status | start | stop | restart | verify | upgrade）"
    ;;
esac