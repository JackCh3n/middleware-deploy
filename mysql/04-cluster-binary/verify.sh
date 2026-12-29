#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机二进制一主二从 GTID 复制验证脚本（8.4 LTS / 5.7.44 通用）
#
# 验证内容：
#   1. 三节点 repl 账号可连接；server_id=1/2/3、gtid_mode=ON、log_bin=1、
#      master read_only=0、slave read_only=1
#   2. 两个从节点 IO/SQL 线程均为 Yes、复制源指向主节点 IP、Auto_Position=1
#      （8.x 使用 SHOW REPLICA STATUS 字段 Replica_*/Source_Host；
#       5.7 使用 SHOW SLAVE STATUS 字段 Slave_*/Master_Host）
#   3. 主节点创建 db_repl_test.t_cluster_verify 并插入唯一标记行
#   4. 等待并核对两个从节点均出现该标记行（GTID 复制数据一致）
#
# 用法（三台节点安装并执行 setup-replication.sh 后，在任意一台以 root 执行）：
#   sudo bash verify.sh
# 环境变量：
#   MYSQL_CLUSTER_NODES / MYSQL_REPL_USER / MYSQL_REPL_PASS / MYSQL_PORT /
#   WAIT_TIMEOUT（默认 60）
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

[ "$(id -u)" -eq 0 ] || fail "verify.sh 需要 root 权限（读取密钥文件），请使用 sudo bash $0"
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
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"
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
else
  SHOW_SQL='SHOW REPLICA STATUS\G'
  FIELD_IO='Replica_IO_Running'
  FIELD_SQL='Replica_SQL_Running'
  FIELD_HOST='Source_Host'
  FIELD_BEHIND='Seconds_Behind_Source'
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
MASTER_IP="${NODE_IPS[0]}"

sql_repl() {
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
info "1/5 检查三节点连通性与 GTID/server-id/read_only 配置"
for i in 0 1 2; do
  row="$(sql_repl "${NODE_IPS[$i]}" -N -s -e "SELECT @@server_id, @@gtid_mode, @@read_only, @@log_bin;" 2>/dev/null)" \
    || fail "节点 ${NODE_NAMES[$i]}（${NODE_IPS[$i]}:${MYSQL_PORT}）repl 连接失败"
  sid="$(printf '%s' "${row}" | awk '{print $1}')"
  gmode="$(printf '%s' "${row}" | awk '{print $2}')"
  ro="$(printf '%s' "${row}" | awk '{print $3}')"
  lb="$(printf '%s' "${row}" | awk '{print $4}')"
  expected_sid=$((i + 1))
  [ "${sid}" = "${expected_sid}" ] || fail "节点 ${NODE_NAMES[$i]} server_id=${sid}，期望 ${expected_sid}"
  [ "${gmode}" = "ON" ] || fail "节点 ${NODE_NAMES[$i]} gtid_mode=${gmode}，期望 ON"
  [ "${lb}" = "1" ] || fail "节点 ${NODE_NAMES[$i]} log_bin=${lb}，期望 1"
  if [ "${i}" -eq 0 ]; then
    [ "${ro}" = "0" ] || fail "主节点 ${NODE_NAMES[$i]} read_only=${ro}，期望 0"
  else
    [ "${ro}" = "1" ] || fail "从节点 ${NODE_NAMES[$i]} read_only=${ro}，期望 1"
  fi
  info "${NODE_NAMES[$i]}（${NODE_IPS[$i]}）: server_id=${sid}, gtid_mode=${gmode}, read_only=${ro}, log_bin=${lb}"
done
ok "三节点基础配置正确"

info "2/5 校验两个从节点复制线程状态"
for idx in 1 2; do
  sip="${NODE_IPS[$idx]}"; sname="${NODE_NAMES[$idx]}"
  st="$(sql_repl "${sip}" -e "${SHOW_SQL}" 2>/dev/null || true)"
  io="$(field_of "${st}" "${FIELD_IO}")"
  sq="$(field_of "${st}" "${FIELD_SQL}")"
  host="$(field_of "${st}" "${FIELD_HOST}")"
  auto="$(field_of "${st}" 'Auto_Position')"
  [ "${io}" = "Yes" ] || fail "${sname} ${FIELD_IO}=${io:-空}，期望 Yes（Last_IO_Error=$(field_of "${st}" 'Last_IO_Error')）"
  [ "${sq}" = "Yes" ] || fail "${sname} ${FIELD_SQL}=${sq:-空}，期望 Yes（Last_SQL_Error=$(field_of "${st}" 'Last_SQL_Error')）"
  [ "${host}" = "${MASTER_IP}" ] || fail "${sname} ${FIELD_HOST}=${host:-空}，期望主节点 ${MASTER_IP}"
  [ "${auto}" = "1" ] || fail "${sname} Auto_Position=${auto:-空}，期望 1（GTID 自动定位）"
  info "${sname} -> ${MASTER_IP}: IO=${io}, SQL=${sq}, Auto_Position=${auto}, ${FIELD_BEHIND}=$(field_of "${st}" "${FIELD_BEHIND}")"
done
ok "两个从节点复制线程均正常"

info "3/5 在主节点 ${NODE_NAMES[0]} 写入测试数据"
TOKEN="mysql-cluster-verify-$(date +%s)-$$"
sql_repl "${MASTER_IP}" -e "
CREATE DATABASE IF NOT EXISTS db_repl_test CHARACTER SET utf8mb4;
CREATE TABLE IF NOT EXISTS db_repl_test.t_cluster_verify (
  id         INT UNSIGNED NOT NULL AUTO_INCREMENT,
  token      VARCHAR(128) NOT NULL,
  created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  UNIQUE KEY uk_token (token)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
INSERT INTO db_repl_test.t_cluster_verify(token) VALUES ('${TOKEN}');
" || fail "主节点写入测试数据失败"
master_cnt="$(sql_repl "${MASTER_IP}" -N -s -e "SELECT COUNT(*) FROM db_repl_test.t_cluster_verify WHERE token='${TOKEN}';" | tr -d '[:space:]')"
[ "${master_cnt}" = "1" ] || fail "主节点测试行核对失败（期望 1，实际 ${master_cnt:-空}）"
ok "主节点写入成功：token=${TOKEN}"

info "4/5 等待两个从节点复制该测试行（最多 ${WAIT_TIMEOUT} 秒）"
write_ts="$(date +%s)"
for idx in 1 2; do
  sip="${NODE_IPS[$idx]}"; sname="${NODE_NAMES[$idx]}"
  got=""; found=0
  START_TS="$(date +%s)"
  while :; do
    got="$(sql_repl "${sip}" -N -s -e "SELECT COUNT(*) FROM db_repl_test.t_cluster_verify WHERE token='${TOKEN}';" 2>/dev/null | tr -d '[:space:]' || true)"
    if [ "${got}" = "1" ]; then found=1; break; fi
    [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
    sleep 2
  done
  [ "${found}" -eq 1 ] || fail "从节点 ${sname} 在 ${WAIT_TIMEOUT} 秒内未复制到测试行（期望 1，实际 ${got:-查询失败}）"
  info "${sname} 已复制测试行（rows=${got}）"
done
ok "两个从节点均已复制测试数据"

info "5/5 验证结果汇总"
ok "MySQL ${MYSQL_MAJOR} 裸机二进制一主二从 GTID 集群验证通过（三节点 repl 连通 / server_id 1-2-3 / GTID ON / 主写 0 / 从读 1 / 两从 IO+SQL=Yes / Auto_Position=1 / 测试行同步一致 token=${TOKEN}）"
