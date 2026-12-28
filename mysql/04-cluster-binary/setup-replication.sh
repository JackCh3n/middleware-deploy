#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机二进制一主二从 GTID 复制搭建脚本
# 三台节点全部安装完成后，在任意一台节点以 root 执行一次：
#   bash setup-replication.sh
# 或：./manage.sh cluster-binary setup
#
# 说明：
#   - 节点列表第 1 个节点（mysql1）为 master，其余两台为 slave；
#   - 使用 repl@'%' 账号（密码来自 /etc/mysql/cluster-secret.env）远程连接三节点：
#     在 slave 上执行 CHANGE REPLICATION SOURCE（GTID 自动定位）并 START REPLICA；
#   - 等待两个 slave 的 Replica_IO_Running / Replica_SQL_Running 均为 Yes。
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
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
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
  "${MYSQL_BIN}" -h "${ip}" -P "${MYSQL_PORT}" -u"${MYSQL_REPL_USER}" -p"${MYSQL_REPL_PASS}" \
    --get-server-public-key --connect-timeout=10 --default-character-set=utf8mb4 "$@"
}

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

info "3/4 配置两个从节点 CHANGE REPLICATION SOURCE 并启动复制"
for idx in 1 2; do
  sip="${NODE_IPS[$idx]}"; sname="${NODE_NAMES[$idx]}"
  cur="$(sql_repl "${sip}" -e "SHOW REPLICA STATUS\\G" 2>/dev/null || true)"
  cur_io="$(field_of "${cur}" 'Replica_IO_Running')"
  cur_sql="$(field_of "${cur}" 'Replica_SQL_Running')"
  cur_host="$(field_of "${cur}" 'Source_Host')"
  if [ "${cur_io}" = "Yes" ] && [ "${cur_sql}" = "Yes" ] && [ "${cur_host}" = "${MASTER_IP}" ]; then
    info "${sname} 复制已处于运行状态（Source_Host=${MASTER_IP}），跳过重建"
    continue
  fi
  info "${sname} -> ${MASTER_NAME}（${MASTER_IP}:${MYSQL_PORT}）：配置 GTID 自动定位复制..."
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
done
ok "两个从节点复制命令已下发"

info "4/4 等待两个从节点 IO/SQL 线程就绪（最多 90 秒）"
START_TS="$(date +%s)"; ALL_OK=0
while :; do
  ALL_OK=1
  for idx in 1 2; do
    sip="${NODE_IPS[$idx]}"
    st="$(sql_repl "${sip}" -e "SHOW REPLICA STATUS\\G" 2>/dev/null || true)"
    io="$(field_of "${st}" 'Replica_IO_Running')"
    sq="$(field_of "${st}" 'Replica_SQL_Running')"
    if [ "${io}" != "Yes" ] || [ "${sq}" != "Yes" ]; then ALL_OK=0; break; fi
  done
  [ "${ALL_OK}" -eq 1 ] && break
  [ $(( $(date +%s) - START_TS )) -ge 90 ] && break
  sleep 2
done
if [ "${ALL_OK}" -ne 1 ]; then
  echo "[ERROR] 90 秒内复制线程未全部就绪，完整状态与排障信息：" >&2
  for idx in 1 2; do
    echo "================== ${NODE_NAMES[$idx]} : SHOW REPLICA STATUS ==================" >&2
    sql_repl "${NODE_IPS[$idx]}" -e "SHOW REPLICA STATUS\\G" 2>&1 >&2 || true
  done
  fail "请关注 Last_IO_Errno/Last_IO_Error（网络/密码/caching_sha2 公钥）、Last_SQL_Errno/Last_SQL_Error；重置重试：STOP REPLICA; RESET REPLICA ALL; 后重跑本脚本"
fi
ok "复制建立成功，状态摘要："
for idx in 1 2; do
  st="$(sql_repl "${NODE_IPS[$idx]}" -e "SHOW REPLICA STATUS\\G" 2>/dev/null || true)"
  echo "  [${NODE_NAMES[$idx]}] Source_Host=$(field_of "${st}" 'Source_Host') Replica_IO_Running=$(field_of "${st}" 'Replica_IO_Running') Replica_SQL_Running=$(field_of "${st}" 'Replica_SQL_Running') Auto_Position=$(field_of "${st}" 'Auto_Position') Seconds_Behind_Source=$(field_of "${st}" 'Seconds_Behind_Source')"
done
echo "--------------------------------------------------------------"
info "后续请执行数据级验证：bash ${SCRIPT_DIR}/verify.sh（或 ./manage.sh cluster-binary verify）"