#!/usr/bin/env bash
# =============================================================================
# Redis 裸机二进制集群 —— 本机节点运维入口
# 由 ../manage.sh cluster-binary <动作> 转发调用
# 动作：deploy | create | status | start | stop | restart | verify | upgrade <版本>
#       show-password | change-password [新密码] | reset-password [新密码]
# 说明：
#   - 本脚本仅操作本机两个 Redis 实例（默认 7000 / 7001）；
#   - 裸机集群三台节点密码必须一致：change-password / reset-password 需在三台依次执行，
#     全部完成后在任意一台执行 verify 确认 3 主 3 从与跨节点读写正常；
#   - -y / --yes 可放在任意参数位置，跳过密码修改/重置的交互确认。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/redis-cluster/cluster.env"
ENV_FILE="/etc/redis-cluster/redis.env"
CONF_DIR="/etc/redis-cluster"
REDIS_CLI="/usr/local/redis/bin/redis-cli"

SAVED_NODES="${REDIS_CLUSTER_NODES:-}"
SAVED_PASS="${REDIS_PASS:-}"
ASSUME_YES=0

log_info() { echo "[INFO] ==> $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

env_val() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }

saved_password() {  # 读取本机已保存的密码（redis.env 优先，其次实例配置 requirepass）
  local pw=""
  if [ -f "${ENV_FILE}" ]; then
    pw="$(env_val REDISCLI_AUTH "${ENV_FILE}")"
    [ -n "${pw}" ] || pw="$(env_val REDIS_PASS "${ENV_FILE}")"
  fi
  if [ -z "${pw}" ] && [ -f "${CONF_DIR}/redis-${PORT1}.conf" ]; then
    pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/redis-${PORT1}.conf" 2>/dev/null | tr -d '\r' || true)"
  fi
  printf '%s' "${pw}"
}

load_env() {
  if [ -f "${CLUSTER_ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    . "${CLUSTER_ENV_FILE}"
  fi
  [ -n "${SAVED_NODES}" ] && REDIS_CLUSTER_NODES="${SAVED_NODES}"
  REDIS_BASE_PORT="${REDIS_BASE_PORT:-7000}"
  PORT1="${REDIS_BASE_PORT}"; PORT2=$((REDIS_BASE_PORT + 1))
  local file_pass=""
  if [ -f "${ENV_FILE}" ]; then
    file_pass="$(env_val REDISCLI_AUTH "${ENV_FILE}")"
    [ -n "${file_pass}" ] || file_pass="$(env_val REDIS_PASS "${ENV_FILE}")"
  fi
  if [ -z "${file_pass}" ] && [ -f "${CONF_DIR}/redis-${PORT1}.conf" ]; then
    file_pass="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/redis-${PORT1}.conf" 2>/dev/null | tr -d '\r' || true)"
  fi
  if [ -n "${SAVED_PASS}" ]; then
    REDIS_PASS="${SAVED_PASS}"
  elif [ -n "${file_pass}" ]; then
    REDIS_PASS="${file_pass}"
  fi
  REDIS_PASS="${REDIS_PASS:-}"
  REDIS_VERSION="${REDIS_VERSION:-${REDIS_VER:-8.12.2}}"
  [ -x "${REDIS_CLI}" ] || REDIS_CLI="$(command -v redis-cli 2>/dev/null || echo /usr/local/redis/bin/redis-cli)"
}

gen_random_password() {  # 生成 20 位字母数字随机密码（避免特殊字符破坏配置/systemd 解析）
  local pw
  while :; do
    pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
    case "${pw}" in
      *[A-Za-z]*[0-9]*|*[0-9]*[A-Za-z]*) printf '%s\n' "${pw}"; return 0 ;;
    esac
  done
}

validate_redis_password() {
  local pw="$1"
  [ "${#pw}" -ge 8 ] || die "新密码长度至少 8 位，请使用强口令"
  printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,/?-]+$' \
    || die "新密码仅支持字母/数字/._@%+=:,/?-（避免空格、|、&、#、引号等特殊字符）"
}

resolve_new_password() {  # $1=命令行新密码（可空）；为空回退 REDIS_NEW_PASS，再为空则随机生成
  local given="${1:-${REDIS_NEW_PASS:-}}"
  if [ -n "${given}" ]; then
    validate_redis_password "${given}"
    printf '%s\n' "${given}"
  else
    gen_random_password
  fi
}

confirm_or_exit() {
  if [ "${ASSUME_YES}" -eq 1 ]; then
    log_info "已指定 -y，跳过确认：$1"
    return 0
  fi
  local ans=""
  read -r -p "[确认] $1 确认执行? 输入 yes 继续: " ans || true
  [ "${ans}" = "yes" ] || die "已取消（未输入 yes）"
}

set_conf_line() {  # $1=file $2=匹配行正则 $3=替换后的完整行（原地改写，保留 inode/属主/权限）
  local file="$1" pattern="$2" replacement="$3" tmp
  [ -f "${file}" ] || die "配置文件不存在：${file}"
  tmp="$(mktemp)"
  awk -v pat="${pattern}" -v repl="${replacement}" '
    $0 ~ pat && !done { print repl; done = 1; next }
    { print }
    END { if (!done) print repl }
  ' "${file}" > "${tmp}"
  cat "${tmp}" > "${file}"
  rm -f "${tmp}"
}

write_env_file() {  # $1=password（写入 redis.env，0600 root:root）
  local pw="$1" tmp="${ENV_FILE}.tmp.$$"
  (
    umask 077
    {
      echo "# Redis Cluster 凭据文件（root 0600；供 manage-local/create-cluster/verify 读取，勿泄露）"
      printf 'REDIS_PASS=%s\n' "${pw}"
      printf 'REDISCLI_AUTH=%s\n' "${pw}"
    } > "${tmp}"
  )
  chown root:root "${tmp}"
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${ENV_FILE}"
}

usage() {
  cat <<'EOF'
用法：./manage.sh cluster-binary <动作> [参数] [-y]

动作（仅操作本机 Redis 节点；create/verify 为集群级动作，任意一台执行）：
  deploy                    执行 install-redis-node.sh 安装本机节点（需 REDIS_CLUSTER_NODES 与 root）
  create                    执行 create-cluster.sh 创建 3 主 3 从集群（三台安装完成后执行一次）
  status                    查看本机两个 Redis 实例服务状态、PING 与集群信息
  start | stop | restart    启停本机 redis-cluster@7000 / redis-cluster@7001
  verify                    执行 verify.sh 校验 6 实例/3 主 3 从/跨节点读写
  show-password             查看本机保存的 Redis 密码（需 root）
  change-password [新密码]  已知旧密码时在线修改本机两个实例（省略新密码则随机生成，需确认或 -y）
  reset-password [新密码]   忘记旧密码时重写配置并重启本机两个实例（省略则随机生成，需确认或 -y）
  upgrade <版本>            打印逐节点滚动升级步骤（不自动执行）

说明：
  - 部署时未指定 REDIS_PASS 会首台自动生成随机密码；裸机集群三台必须使用同一密码，
    其余两台请用 REDIS_PASS="<第一台输出的密码>" 执行安装；
  - change-password / reset-password 仅修改本机两个实例；裸机集群需在三台依次执行相同
    操作/新密码，保持三台一致，全部完成后在任意一台执行 verify。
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

show_password() {
  local pw
  pw="$(saved_password)"
  [ -n "${pw}" ] || die "未找到本机保存的 Redis 密码（/etc/redis-cluster/redis.env 或实例配置不存在）"
  echo "=============================================================="
  echo "节点：${REDIS_NODE_NAME:-$(hostname -s 2>/dev/null || hostname)}（端口 ${PORT1}/${PORT2}）"
  echo "密码：${pw}"
  echo "来源：${ENV_FILE}（或 ${CONF_DIR}/redis-${PORT1}.conf）"
  if [ -n "${SAVED_PASS}" ] && [ "${SAVED_PASS}" != "${pw}" ]; then
    echo "提示：当前环境变量 REDIS_PASS 与保存值不同，实际操作优先使用环境变量"
  fi
  echo "=============================================================="
}

change_password() {
  local new="$1" old port
  [ -x "${REDIS_CLI}" ] || die "未找到 redis-cli：${REDIS_CLI}"
  [ -f "${CONF_DIR}/redis-${PORT1}.conf" ] || die "未检测到已安装的 Redis 集群实例，请先执行 deploy"
  old="${REDIS_PASS:-$(saved_password)}"
  [ -n "${old}" ] || die "未找到当前密码；请使用 reset-password 重置"
  REDIS_PASS="${old}"
  for port in "${PORT1}" "${PORT2}"; do
    ping_port "${port}" || die "当前密码无法认证端口 ${port}（可用 reset-password 重置）"
  done
  confirm_or_exit "将修改本机 Redis 端口 ${PORT1}/${PORT2} 的访问密码（旧密码失效，客户端需同步更新）"
  # 1) 先更新 masterauth，保证后续重连使用新密码；2) 再更新 requirepass
  for port in "${PORT1}" "${PORT2}"; do
    REDISCLI_AUTH="${old}" "${REDIS_CLI}" -p "${port}" --no-auth-warning config set masterauth "${new}" >/dev/null \
      || die "CONFIG SET masterauth 失败：端口 ${port}"
  done
  for port in "${PORT1}" "${PORT2}"; do
    REDISCLI_AUTH="${old}" "${REDIS_CLI}" -p "${port}" --no-auth-warning config set requirepass "${new}" >/dev/null \
      || die "CONFIG SET requirepass 失败：端口 ${port}"
  done
  for port in "${PORT1}" "${PORT2}"; do
    set_conf_line "${CONF_DIR}/redis-${port}.conf" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
    set_conf_line "${CONF_DIR}/redis-${port}.conf" '^[[:space:]]*masterauth[[:space:]]' "masterauth ${new}"
  done
  write_env_file "${new}"
  REDIS_PASS="${new}"
  for port in "${PORT1}" "${PORT2}"; do
    ping_port "${port}" || die "新密码在端口 ${port} 验证失败，请检查日志 ${CLUSTER_ENV_FILE}"
  done
  log_ok "本机密码已在线修改（端口 ${PORT1}/${PORT2}，无需重启）"
  echo "  新密码：${new}"
  echo "  已同步写入：${CONF_DIR}/redis-${PORT1}.conf、redis-${PORT2}.conf、${ENV_FILE}"
  log_warn "裸机集群三台密码必须一致：请在其余两台节点执行相同修改（相同新密码），完成后执行 verify"
}

reset_password() {
  local new="$1" port
  [ -f "${CONF_DIR}/redis-${PORT1}.conf" ] && [ -f "${CONF_DIR}/redis-${PORT2}.conf" ] \
    || die "未检测到已安装的 Redis 集群实例，请先执行 deploy"
  confirm_or_exit "将重置本机 Redis 端口 ${PORT1}/${PORT2} 的密码并重启两个实例（重置期间连接中断）"
  for port in "${PORT1}" "${PORT2}"; do
    set_conf_line "${CONF_DIR}/redis-${port}.conf" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
    set_conf_line "${CONF_DIR}/redis-${port}.conf" '^[[:space:]]*masterauth[[:space:]]' "masterauth ${new}"
  done
  write_env_file "${new}"
  REDIS_PASS="${new}"
  for port in "${PORT1}" "${PORT2}"; do
    log_info "重启 redis-cluster@${port} ..."
    systemctl restart "redis-cluster@${port}" || die "systemctl restart redis-cluster@${port} 失败"
    wait_ping "${port}" || die "重置后端口 ${port} 在 90 秒内未返回 PONG，请排查 journalctl -u redis-cluster@${port}"
  done
  log_ok "本机密码已重置并重启生效（端口 ${PORT1}/${PORT2}）"
  echo "  新密码：${new}"
  echo "  已同步写入：${CONF_DIR}/redis-${PORT1}.conf、redis-${PORT2}.conf、${ENV_FILE}"
  log_warn "裸机集群三台密码必须一致：请在其余两台节点执行相同重置（相同新密码），完成后执行 verify"
}

# 全局 -y / --yes：剔除后剩余按 <动作> [参数] 解析
POSITIONAL=()
for arg in "$@"; do
  case "${arg}" in
    -y|--yes) ASSUME_YES=1 ;;
    *)        POSITIONAL+=("${arg}") ;;
  esac
done
ACTION="${POSITIONAL[0]:-}"
ARG1="${POSITIONAL[1]:-}"
case "${ACTION}" in ""|help|-h|--help) usage; exit 0 ;; esac
require_root
load_env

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
  show-password)
    show_password
    ;;
  change-password)
    change_password "$(resolve_new_password "${ARG1}")"
    ;;
  reset-password)
    reset_password "$(resolve_new_password "${ARG1}")"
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
    die "未知动作：${ACTION}（可选 deploy | create | status | start | stop | restart | verify | show-password | change-password | reset-password | upgrade）"
    ;;
esac
