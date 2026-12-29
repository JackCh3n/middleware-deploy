#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机二进制一主二从 GTID 复制搭建脚本（8.4 LTS / 5.7.44 通用）
# 三台节点全部安装完成后，在任意一台节点以 root 执行一次：
#   bash setup-replication.sh
# 或：./manage.sh cluster-binary setup
#
# 说明：
#   - 节点列表第 1 个节点（mysql1）为 master，其余两台为 slave；
#   - 使用 repl@'%' 账号（密码来自 /etc/mysql/cluster-secret.env）远程连接三节点：
#     8.x 使用 CHANGE REPLICATION SOURCE / START REPLICA / SHOW REPLICA STATUS；
#     5.7 使用 CHANGE MASTER TO / START SLAVE / SHOW SLAVE STATUS（由 cluster.env 的 MYSQL_MAJOR 自动识别）；
#   - 等待两个 slave 的 IO/SQL 线程均为 Yes。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/mysql/cluster.env"
SECRET_ENV_FILE="/etc/mysql/cluster-secret.env"
MYSQL_BIN="${MYSQL_BIN:-mysql}"
MYSQL_REPL_USER="${MYSQL_REPL_USER:-repl}"

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}
field_of() { printf '%s\n' "$1" | awk -F': ' -v k="$2" '$0 ~ "^ *"k":" {print $2; exit}'; }

[ "$(id -u)" -eq 0 ] || fail "setup-replication.sh 需要 root 权限（读取密钥文件），请使用 sudo bash $0"
command -v "${MYSQL_BIN}" >/dev/null 2>&1 || fail "未找到 mysql 客户端"
SAVED_NODES="${MYSQL_CLUSTER_NODES:-}"
SAVED_PORT="${MYSQL_PORT:-}"
SAVED_REPL="${MYSQL_REPL_PASS:-}"
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # 按白名单逐行读取，兼容旧版 cluster.env 中未加引号的完整版本串（含空格/括号）
  for _k in MYSQL_CLUSTER_NODES MYSQL_NODE_NAME MYSQL_NODE_IP MYSQL_NODE_ROLE MYSQL_SERVER_ID \
            MYSQL_PORT MYSQL_MASTER_NAME MYSQL_MASTER_IP MYSQL_MAJOR MYSQL_SERVER_VERSION \
            MYSQL_VERSION MYSQL_SERVICE MYSQL_CONFIG MYSQL_LOG_ERROR; do
    _v="$(env_val "${_k}" "${CLUSTER_ENV_FILE}")"
    if [ -n "${_v}" ]; then printf -v "${_k}" '%s' "${_v}"; fi
  done
  unset _k _v
fi
if [ -f "${SECRET_ENV_FILE}" ]; then
  file_pass="$(env_val MYSQL_REPL_PASS "${SECRET_ENV_FILE}")"
  [ -z "${SAVED_REPL}" ] && [ -n "${file_pass}" ] && MYSQL_REPL_PASS="${file_pass}"
fi
[ -n "${SAVED_NODES}" ] && MYSQL_CLUSTER_NODES="${SAVED_NODES}"
[ -n "${SAVED_PORT}" ] && MYSQL_PORT="${SAVED_PORT}"
MYSQL_CLUSTER_NODES="${MYSQL_CLUSTER_NODES:-}"
MYSQL_PORT="${MYSQL_PORT:-3306}"
[ -n "${MYSQL_REPL_PASS:-}" ] || fail "未获取到 MYSQL_REPL_PASS；请设置环境变量或确认 ${SECRET_ENV_FILE} 存在"

# 版本分支：优先使用安装脚本写入的 MYSQL_MAJOR（5.7 / 8.4），兼容旧版 cluster.env
MYSQL_MAJOR="${MYSQL_MAJOR:-}"
if [ -z "${MYSQL_MAJOR}" ]; then
  case "${MYSQL_SERVER_VERSION:-${MYSQL_VERSION:-}}" in
    5.7*) MYSQL_MAJOR="5.7" ;;
    *) MYSQL_MAJOR="8.4" ;;
  esac
fi
IS_57=0
if [ "${MYSQL_MAJOR}" = "5.7" ]; then
  IS_57=1
  SHOW_SQL='SHOW SLAVE STATUS\G'
  FIELD_IO='Slave_IO_Running'
  FIELD_SQL='Slave_SQL_Running'
  FIELD_HOST='Master_Host'
  FIELD_BEHIND='Seconds_Behind_Master'
  RESET_HINT='STOP SLAVE; RESET SLAVE ALL;'
else
  SHOW_SQL='SHOW REPLICA STATUS\G'
  FIELD_IO='Replica_IO_Running'
  FIELD_SQL='Replica_SQL_Running'
  FIELD_HOST='Source_Host'
  FIELD_BEHIND='Seconds_Behind_Source'
  RESET_HINT='STOP REPLICA; RESET REPLICA ALL;'
fi

IFS=',' read -r -a RAW_ITEMS <<< "${MYSQL_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 3 ] || fail "MYSQL_CLUSTER_NODES 需包含恰好 3 个节点：${MYSQL_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "MYSQL_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}")
done
MASTER_NAME="${NODE_NAMES[0]}"; MASTER_IP="${NODE_IPS[0]}"

sql_repl() {  # $1=IP 其余为 mysql 参数（通过 repl@'%' 远程连接）
  local ip="$1"; shift
  local args=(-h "${ip}" -P "${MYSQL_PORT}" -u"${MYSQL_REPL_USER}" -p"${MYSQL_REPL_PASS}" \
    --connect-timeout=10 --default-character-set=utf8mb4)
  # 5.7 客户端不支持 --get-server-public-key（且默认认证插件为 mysql_native_password）
  if [ "${IS_57}" -ne 1 ]; then
    args+=(--get-server-public-key)
  fi
  "${MYSQL_BIN}" "${args[@]}" "$@"
}

info "版本分支：MySQL ${MYSQL_MAJOR}（${MYSQL_SERVER_VERSION:-${MYSQL_VERSION:-未知}}）"
info "1/4 检查三节点 repl 账号连通性"
for i in 0 1 2; do
  sql_repl "${NODE_IPS[$i]}" -N -s -e "SELECT 1" >/dev/null 2>&1 \
    || fail "节点 ${NODE_NAMES[$i]}（${NODE_IPS[$i]}:${MYSQL_PORT}）repl 账号连接失败；请确认节点已安装、${MYSQL_PORT} 端口互通且三台 MYSQL_REPL_PASS 一致"
  info "${NODE_NAMES[$i]}（${NODE_IPS[$i]}:${MYSQL_PORT}）repl 连接正常"
done
ok "三节点 repl 账号均可连接"

info "2/4 校验三节点 GTID / server-id / read_only 配置"
for i in 0 1 2; do
  row="$(sql_repl "${NODE_IPS[$i]}" -N -s -e "SELECT @@server_id, @@gtid_mode, @@read_only, @@log_bin;")" \
    || fail "查询节点 ${NODE_NAMES[$i]} 配置失败"
  sid="$(printf '%s' "${row}" | awk '{print $1}')"
  gmode="$(printf '%s' "${row}" | awk '{print $2}')"
  ro="$(printf '%s' "${row}" | awk '{print $3}')"
  lb="$(printf '%s' "${row}" | awk '{print $4}')"
  [ "${gmode}" = "ON" ] || fail "节点 ${NODE_NAMES[$i]} gtid_mode=${gmode}，期望 ON"
  [ "${lb}" = "1" ] || fail "节点 ${NODE_NAMES[$i]} log_bin=${lb}，期望 1"
  expected_sid=$((i + 1))
  [ "${sid}" = "${expected_sid}" ] || fail "节点 ${NODE_NAMES[$i]} server_id=${sid}，期望 ${expected_sid}（检查安装顺序/节点列表）"
  if [ "${i}" -eq 0 ]; then
    [ "${ro}" = "0" ] || fail "主节点 ${NODE_NAMES[$i]} read_only=${ro}，期望 0"
  else
    [ "${ro}" = "1" ] || warn "从节点 ${NODE_NAMES[$i]} read_only=${ro}（期望 1，建议确认配置）"
  fi
  info "  ${NODE_NAMES[$i]}: server_id=${sid}, gtid_mode=${gmode}, read_only=${ro}, log_bin=${lb}"
done
ok "三节点复制基础配置正确"

info "3/4 配置两个从节点复制并启动（GTID 自动定位）"
for idx in 1 2; do
  sip="${NODE_IPS[$idx]}"; sname="${NODE_NAMES[$idx]}"
  cur="$(sql_repl "${sip}" -e "${SHOW_SQL}" 2>/dev/null || true)"
  cur_io="$(field_of "${cur}" "${FIELD_IO}")"
  cur_sql="$(field_of "${cur}" "${FIELD_SQL}")"
  cur_host="$(field_of "${cur}" "${FIELD_HOST}")"
  if [ "${cur_io}" = "Yes" ] && [ "${cur_sql}" = "Yes" ] && [ "${cur_host}" = "${MASTER_IP}" ]; then
    info "${sname} 复制已处于运行状态（${FIELD_HOST}=${MASTER_IP}），跳过重建"
    continue
  fi
  info "${sname} -> ${MASTER_NAME}（${MASTER_IP}:${MYSQL_PORT}）：配置 GTID 自动定位复制..."
  if [ "${IS_57}" -eq 1 ]; then
    sql_repl "${sip}" -e "
STOP SLAVE;
RESET SLAVE ALL;
CHANGE MASTER TO
  MASTER_HOST='${MASTER_IP}',
  MASTER_PORT=${MYSQL_PORT},
  MASTER_USER='${MYSQL_REPL_USER}',
  MASTER_PASSWORD='${MYSQL_REPL_PASS}',
  MASTER_AUTO_POSITION=1;
START SLAVE;" || fail "${sname} 配置复制失败"
  else
    sql_repl "${sip}" -e "
STOP REPLICA;
RESET REPLICA ALL;
CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='${MASTER_IP}',
  SOURCE_PORT=${MYSQL_PORT},
  SOURCE_USER='${MYSQL_REPL_USER}',
  SOURCE_PASSWORD='${MYSQL_REPL_PASS}',
  SOURCE_AUTO_POSITION=1,
  GET_SOURCE_PUBLIC_KEY=1;
START REPLICA;" || fail "${sname} 配置复制失败"
  fi
done
ok "两个从节点复制命令已下发"

info "4/4 等待两个从节点 IO/SQL 线程就绪（最多 90 秒）"
START_TS="$(date +%s)"; ALL_OK=0
while :; do
  ALL_OK=1
  for idx in 1 2; do
    sip="${NODE_IPS[$idx]}"
    st="$(sql_repl "${sip}" -e "${SHOW_SQL}" 2>/dev/null || true)"
    io="$(field_of "${st}" "${FIELD_IO}")"
    sq="$(field_of "${st}" "${FIELD_SQL}")"
    if [ "${io}" != "Yes" ] || [ "${sq}" != "Yes" ]; then ALL_OK=0; break; fi
  done
  [ "${ALL_OK}" -eq 1 ] && break
  [ $(( $(date +%s) - START_TS )) -ge 90 ] && break
  sleep 2
done
if [ "${ALL_OK}" -ne 1 ]; then
  echo "[ERROR] 90 秒内复制线程未全部就绪，完整状态与排障信息：" >&2
  for idx in 1 2; do
    echo "================== ${NODE_NAMES[$idx]} : ${SHOW_SQL} ==================" >&2
    sql_repl "${NODE_IPS[$idx]}" -e "${SHOW_SQL}" 2>&1 >&2 || true
  done
  if [ "${IS_57}" -eq 1 ]; then
    fail "请关注 Last_IO_Errno/Last_IO_Error（网络/密码/认证插件）、Last_SQL_Errno/Last_SQL_Error；重置重试：${RESET_HINT} 后重跑本脚本"
  else
    fail "请关注 Last_IO_Errno/Last_IO_Error（网络/密码/caching_sha2 公钥）、Last_SQL_Errno/Last_SQL_Error；重置重试：${RESET_HINT} 后重跑本脚本"
  fi
fi
ok "复制建立成功，状态摘要："
for idx in 1 2; do
  st="$(sql_repl "${NODE_IPS[$idx]}" -e "${SHOW_SQL}" 2>/dev/null || true)"
  echo "  [${NODE_NAMES[$idx]}] ${FIELD_HOST}=$(field_of "${st}" "${FIELD_HOST}") ${FIELD_IO}=$(field_of "${st}" "${FIELD_IO}") ${FIELD_SQL}=$(field_of "${st}" "${FIELD_SQL}") Auto_Position=$(field_of "${st}" 'Auto_Position') ${FIELD_BEHIND}=$(field_of "${st}" "${FIELD_BEHIND}")"
done
echo "--------------------------------------------------------------"
info "后续请执行数据级验证：bash ${SCRIPT_DIR}/verify.sh（或 ./manage.sh cluster-binary verify）"
