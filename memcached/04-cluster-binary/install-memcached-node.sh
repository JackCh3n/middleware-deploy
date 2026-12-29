#!/usr/bin/env bash
# =============================================================================
# Memcached + twemproxy(nutcracker) 裸机二进制 3 节点分片集群 —— 单节点安装脚本
# 兼容：CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 V10（yum 分支）、Ubuntu 20.04/22.04
#
# 用法（三台机器分别执行，MEMCACHED_CLUSTER_NODES 三台保持一致）：
#   sudo MEMCACHED_CLUSTER_NODES="mc1=IP1,mc2=IP2,mc3=IP3" bash install-memcached-node.sh
#
# 架构：每台机器运行 1 个 memcached（11211，systemd 服务 memcached-cluster）+
#       1 个 nutcracker 代理（22121，stats 22222，systemd 服务 nutcracker）；
#       三个 nutcracker 使用完全相同的配置（后端为三台节点 IP1/2/3:11211），
#       共享同一 ketama 一致哈希环；客户端可连接任意节点的 22121 端口。
#
# 说明：
#   - memcached 使用发行版包安装（EL 安装 epel-release 后 yum install memcached；
#     Ubuntu apt install memcached），使用独立 systemd 服务 memcached-cluster，
#     若系统自带 memcached 服务在运行会停止并禁用，避免占用 11211；
#   - nutcracker 优先使用预编译二进制（NUTCRACKER_BIN 或脚本同目录 nutcracker），
#     否则从源码编译（TWEMPROXY_TARBALL 本地包优先，其次从固定 URL 下载；
#     编译依赖 gcc/make/autoconf/automake/libtool）；也支持脚本同目录预编译 nutcracker；
#   - 三台都安装完成后在任意一台执行 verify.sh；
#   - 支持环境变量：MEMCACHED_CLUSTER_NODES、MC_NODE_NAME、MC_SKIP_IP_CHECK、
#     MEMCACHED_PORT（默认 11211）、PROXY_PORT（默认 22121）、
#     PROXY_STATS_PORT（默认 22222）、MC_MEM_MB（默认 512）、
#     MC_MAX_CONN（默认 8192）、MC_THREADS（默认 4）、
#     NUTCRACKER_BIN、TWEMPROXY_TARBALL、TWEMPROXY_URL、TWEMPROXY_VER、
#     WAIT_TIMEOUT（默认 90）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MEMCACHED_CLUSTER_NODES="${MEMCACHED_CLUSTER_NODES:-}"
MC_NODE_NAME="${MC_NODE_NAME:-}"
MEMCACHED_PORT="${MEMCACHED_PORT:-11211}"
PROXY_PORT="${PROXY_PORT:-22121}"
PROXY_STATS_PORT="${PROXY_STATS_PORT:-22222}"
MC_MEM_MB="${MC_MEM_MB:-512}"
MC_MAX_CONN="${MC_MAX_CONN:-8192}"
MC_THREADS="${MC_THREADS:-4}"
NUTCRACKER_BIN="${NUTCRACKER_BIN:-}"
TWEMPROXY_TARBALL="${TWEMPROXY_TARBALL:-}"
TWEMPROXY_VER="${TWEMPROXY_VER:-master}"
TWEMPROXY_URL="${TWEMPROXY_URL:-https://codeload.github.com/twitter/twemproxy/tar.gz/refs/heads/${TWEMPROXY_VER}}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"

INSTALL_DIR="/usr/local"
NUTCRACKER_INSTALL="/usr/local/sbin/nutcracker"
NUTCRACKER_CONF_DIR="/etc/nutcracker"
NUTCRACKER_CONF="${NUTCRACKER_CONF_DIR}/nutcracker.yml"
CLUSTER_CONF_DIR="/etc/memcached-cluster"
CLUSTER_ENV_FILE="${CLUSTER_CONF_DIR}/cluster.env"
MC_SERVICE="memcached-cluster"
NUT_SERVICE="nutcracker"
MC_SERVICE_FILE="/etc/systemd/system/${MC_SERVICE}.service"
NUT_SERVICE_FILE="/etc/systemd/system/${NUT_SERVICE}.service"

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

read_env_value() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}
run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }

# 复用已有 cluster.env 中未显式传入的参数
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  if [ -z "${MEMCACHED_CLUSTER_NODES}" ]; then
    saved="$(read_env_value MEMCACHED_CLUSTER_NODES "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && MEMCACHED_CLUSTER_NODES="${saved}"
  fi
  if [ "${MEMCACHED_PORT}" = "11211" ]; then
    saved="$(read_env_value MEMCACHED_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && MEMCACHED_PORT="${saved}"
  fi
  if [ "${PROXY_PORT}" = "22121" ]; then
    saved="$(read_env_value PROXY_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && PROXY_PORT="${saved}"
  fi
  if [ "${PROXY_STATS_PORT}" = "22222" ]; then
    saved="$(read_env_value PROXY_STATS_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && PROXY_STATS_PORT="${saved}"
  fi
fi

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/nutcracker.yml.tpl" ] || die "未找到模板：${SCRIPT_DIR}/nutcracker.yml.tpl"
[ -f "${SCRIPT_DIR}/memcached-cluster.service" ] || die "未找到模板：${SCRIPT_DIR}/memcached-cluster.service"
[ -f "${SCRIPT_DIR}/nutcracker.service" ] || die "未找到模板：${SCRIPT_DIR}/nutcracker.service"
[ -n "${MEMCACHED_CLUSTER_NODES}" ] || die "缺少 MEMCACHED_CLUSTER_NODES，示例：MEMCACHED_CLUSTER_NODES=\"mc1=IP1,mc2=IP2,mc3=IP3\" bash $0"
for pair in "MEMCACHED_PORT:${MEMCACHED_PORT}" "PROXY_PORT:${PROXY_PORT}" "PROXY_STATS_PORT:${PROXY_STATS_PORT}" "MC_MEM_MB:${MC_MEM_MB}" "MC_MAX_CONN:${MC_MAX_CONN}" "MC_THREADS:${MC_THREADS}"; do
  key="${pair%%:*}"; val="${pair#*:}"
  printf '%s' "${val}" | grep -Eq '^[0-9]+$' || die "${key} 必须为数字：${val}"
done
[ "${MEMCACHED_PORT}" != "${PROXY_PORT}" ] && [ "${MEMCACHED_PORT}" != "${PROXY_STATS_PORT}" ] && [ "${PROXY_PORT}" != "${PROXY_STATS_PORT}" ] \
  || die "MEMCACHED_PORT / PROXY_PORT / PROXY_STATS_PORT 不能相同"

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${MEMCACHED_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || die "MEMCACHED_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${MEMCACHED_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || die "MEMCACHED_CLUSTER_NODES 存在空节点"
    case "${item}" in *=*) ;; *) die "节点格式错误：${item}（应为 name=IPv4）" ;; esac
    name="${item%%=*}"; ip="${item#*=}"
    printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || die "节点名非法：${name}"
    is_ipv4 "${ip}" || die "节点 ${name} 的 IP 非法：${ip}"
    [ "${ip}" != "127.0.0.1" ] || die "节点 ${name} 不能使用 127.0.0.1"
    for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
      [ "${CLUSTER_NAMES[$i]}" != "${name}" ] || die "节点名重复：${name}"
      [ "${CLUSTER_IPS[$i]}" != "${ip}" ] || die "节点 IP 重复：${ip}"
    done
    CLUSTER_NAMES+=("${name}"); CLUSTER_IPS+=("${ip}")
  done
}
parse_cluster_nodes

local_ip_list() {
  {
    hostname -I 2>/dev/null || true
    if command -v ip >/dev/null 2>&1; then
      ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true
    fi
  } | tr ' ' '\n' | sed '/^$/d' | sort -u
}
LOCAL_IPS="$(local_ip_list || true)"
local_ip_present() { printf '%s\n' "${LOCAL_IPS}" | grep -Fxq -- "$1"; }

NODE_INDEX=-1
if [ -n "${MC_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${MC_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || die "MC_NODE_NAME=${MC_NODE_NAME} 不在 MEMCACHED_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("$i")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || die "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 MC_NODE_NAME=mc1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"; NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${MC_SKIP_IP_CHECK:-0}" = "1" ]; then
    log_warn "已通过 MC_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    die "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi
log_info "本机节点：${NODE_NAME}（${NODE_IP}）；memcached:${MEMCACHED_PORT}，nutcracker:${PROXY_PORT}（stats ${PROXY_STATS_PORT}）"
log_info "集群节点：${MEMCACHED_CLUSTER_NODES}"

BACKEND_SERVERS=""
for ip in "${CLUSTER_IPS[@]}"; do
  BACKEND_SERVERS+="    - ${ip}:${MEMCACHED_PORT}:1"$'\n'
done
BACKEND_SERVERS="${BACKEND_SERVERS%$'\n'}"

# ---------- 1. 操作系统与依赖 ----------
[ -r /etc/os-release ] || die "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"; OS_VER="${VERSION_ID:-}"
log_info "检测到操作系统：${OS_ID} ${OS_VER}"
PKG_MGR=""
case "${OS_ID}" in
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in 7|8|9) PKG_MGR="yum" ;; *) die "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;; esac
    ;;
  kylin)
    KYLIN_MAJOR="${OS_VER#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    [ "${KYLIN_MAJOR}" = "10" ] || die "仅支持 Kylin V10，当前版本：${OS_VER:-未知}"
    PKG_MGR="yum"
    ;;
  ubuntu)
    case "${OS_VER}" in 20.04|22.04) PKG_MGR="apt" ;; *) die "仅支持 Ubuntu 20.04/22.04，当前：${OS_VER:-未知}" ;; esac
    ;;
  *) die "不支持的操作系统：${OS_ID:-未知}（仅支持 EL 7/8/9、Kylin V10、Ubuntu 20.04/22.04）" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，要求 systemd 环境"
[ -d /run/systemd/system ] || die "当前环境未以 systemd 运行（PID 1 不是 systemd）"

install_packages() {
  local pkgs=("$@")
  log_info "使用 ${PKG_MGR} 安装依赖：${pkgs[*]} ..."
  if [ "${PKG_MGR}" = "yum" ]; then
    yum install -y "${pkgs[@]}" || return 1
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || return 1
    apt-get install -y "${pkgs[@]}" || return 1
  fi
}
log_info "步骤 1/5：安装 memcached 与编译/验证依赖..."
if [ "${PKG_MGR}" = "yum" ]; then
  yum install -y epel-release >/dev/null 2>&1 || log_warn "epel-release 安装失败（离线环境可忽略）"
  install_packages memcached gcc make autoconf automake libtool tar gzip curl nmap-ncat || die "yum 安装依赖失败（离线环境请预装 memcached/gcc/make/autoconf/automake/libtool/nc）"
else
  install_packages memcached gcc make autoconf automake libtool tar gzip curl netcat-openbsd ca-certificates || die "apt 安装依赖失败（离线环境请预装 memcached/gcc/make/autoconf/automake/libtool/nc）"
fi
MEMCACHED_BIN="$(command -v memcached || true)"
[ -n "${MEMCACHED_BIN}" ] && [ -x "${MEMCACHED_BIN}" ] || die "未找到 memcached 可执行文件"
NC_BIN="$(command -v nc || command -v nc.openbsd || command -v ncat || true)"
[ -n "${NC_BIN}" ] && [ -x "${NC_BIN}" ] || die "未找到 nc/ncat 命令（CentOS: yum install -y nmap-ncat；Ubuntu: apt install -y netcat-openbsd）"
log_ok "memcached 已安装：$("${MEMCACHED_BIN}" -h 2>&1 | head -n 1 || echo "${MEMCACHED_BIN}")；nc：${NC_BIN}"

# 运行用户：优先沿用发行版包创建的用户
if id memcached >/dev/null 2>&1; then APP_USER="memcached"
elif id memcache >/dev/null 2>&1; then APP_USER="memcache"
else
  useradd --system --no-create-home --shell /sbin/nologin memcached || die "创建系统用户 memcached 失败"
  APP_USER="memcached"
fi
APP_GROUP="$(id -gn "${APP_USER}")"
log_sub "运行用户：${APP_USER}:${APP_GROUP}，memcached 二进制：${MEMCACHED_BIN}"

# ---------- 2. 停止旧服务与端口检查 ----------
for svc in "${NUT_SERVICE}" "${MC_SERVICE}" memcached; do
  if systemctl is-active --quiet "${svc}" 2>/dev/null; then
    log_info "停止已有服务 ${svc} ..."
    systemctl stop "${svc}" || die "停止 ${svc} 失败"
  fi
done
if systemctl list-unit-files 2>/dev/null | grep -qE '^memcached\.service[[:space:]]'; then
  systemctl disable memcached >/dev/null 2>&1 || true
fi
check_port_free() {
  local port="$1" listeners=""
  if command -v ss >/dev/null 2>&1; then listeners="$(ss -lnt 2>/dev/null | awk '{print $4}' || true)"
  elif command -v netstat >/dev/null 2>&1; then listeners="$(netstat -lnt 2>/dev/null | awk '{print $4}' || true)"; fi
  if [ -n "${listeners}" ] && printf '%s\n' "${listeners}" | grep -Eq "[:.]${port}$"; then
    die "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）"
  fi
}
for port in "${MEMCACHED_PORT}" "${PROXY_PORT}" "${PROXY_STATS_PORT}"; do check_port_free "${port}"; done

# ---------- 3. 准备 nutcracker 二进制 ----------
try_build_nutcracker() {
  [ -n "${TWEMPROXY_TARBALL}" ] && [ -f "${TWEMPROXY_TARBALL}" ] || { log_warn "未提供本地 twemproxy 源码包，尝试下载：${TWEMPROXY_URL}"; }
  local tmpdir tarball
  tmpdir="$(mktemp -d)"
  tarball="${tmpdir}/twemproxy.tar.gz"
  if [ -n "${TWEMPROXY_TARBALL}" ]; then
    [ -f "${TWEMPROXY_TARBALL}" ] || { rm -rf "${tmpdir}"; die "TWEMPROXY_TARBALL 不存在：${TWEMPROXY_TARBALL}"; }
    cp "${TWEMPROXY_TARBALL}" "${tarball}"
  elif [ -f "${SCRIPT_DIR}/twemproxy.tar.gz" ]; then
    cp "${SCRIPT_DIR}/twemproxy.tar.gz" "${tarball}"
  else
    curl -fSL --retry 2 --connect-timeout 15 -o "${tarball}" "${TWEMPROXY_URL}" || { rm -rf "${tmpdir}"; die "twemproxy 源码下载失败（官方项目页：https://github.com/twitter/twemproxy ；离线请提供 TWEMPROXY_TARBALL 或 NUTCRACKER_BIN）"; }
  fi
  tar -tzf "${tarball}" >/dev/null 2>&1 || { rm -rf "${tmpdir}"; die "twemproxy 源码包损坏：${tarball}"; }
  mkdir -p "${tmpdir}/src"
  tar -xzf "${tarball}" -C "${tmpdir}/src" --strip-components=1 || { rm -rf "${tmpdir}"; die "解压 twemproxy 源码失败"; }
  log_info "编译 twemproxy(nutcracker)（autoreconf/configure/make，耗时约 1-2 分钟）..."
  if ! (cd "${tmpdir}/src" && autoreconf -fi && ./configure --prefix="${INSTALL_DIR}" && make -j"$(nproc)"); then
    rm -rf "${tmpdir}"; die "twemproxy 编译失败；请确认 gcc/make/autoconf/automake/libtool 已安装，或提供 NUTCRACKER_BIN"
  fi
  install -d -m 0755 "$(dirname "${NUTCRACKER_INSTALL}")"
  if [ -x "${tmpdir}/src/src/nutcracker" ]; then
    install -m 0755 "${tmpdir}/src/src/nutcracker" "${NUTCRACKER_INSTALL}"
  else
    (cd "${tmpdir}/src" && make install) || { rm -rf "${tmpdir}"; die "twemproxy make install 失败"; }
  fi
  rm -rf "${tmpdir}"
}
resolve_nutcracker() {
  if [ -n "${NUTCRACKER_BIN}" ]; then
    [ -f "${NUTCRACKER_BIN}" ] || die "NUTCRACKER_BIN 不存在：${NUTCRACKER_BIN}"
    [ -x "${NUTCRACKER_BIN}" ] || die "NUTCRACKER_BIN 不可执行：${NUTCRACKER_BIN}"
    install -d -m 0755 "$(dirname "${NUTCRACKER_INSTALL}")"
    install -m 0755 "${NUTCRACKER_BIN}" "${NUTCRACKER_INSTALL}"
  elif [ -f "${SCRIPT_DIR}/nutcracker" ]; then
    install -d -m 0755 "$(dirname "${NUTCRACKER_INSTALL}")"
    install -m 0755 "${SCRIPT_DIR}/nutcracker" "${NUTCRACKER_INSTALL}"
  else
    try_build_nutcracker
  fi
  [ -x "${NUTCRACKER_INSTALL}" ] || die "nutcracker 安装后不可执行：${NUTCRACKER_INSTALL}"
  log_sub "nutcracker 二进制：${NUTCRACKER_INSTALL}"
}
log_info "步骤 2/5：准备 nutcracker 代理二进制..."
resolve_nutcracker

# ---------- 4. 生成配置与 systemd 服务 ----------
log_info "步骤 3/5：生成 nutcracker 配置与 systemd 服务..."
install -d -m 0755 "${NUTCRACKER_CONF_DIR}" "${CLUSTER_CONF_DIR}"
if [ -f "${NUTCRACKER_CONF}" ]; then
  cp -a "${NUTCRACKER_CONF}" "${NUTCRACKER_CONF}.bak.$(date +%Y%m%d%H%M%S)" || true
fi
NUT_CONF_TMP="${NUTCRACKER_CONF}.tmp.$$"
# 用 awk 精确替换多行占位符 __BACKEND_SERVERS__
BACKEND_SERVERS="${BACKEND_SERVERS}" PROXY_PORT="${PROXY_PORT}" awk '
  /__BACKEND_SERVERS__/ { print ENVIRON["BACKEND_SERVERS"]; next }
  { gsub(/__PROXY_PORT__/, ENVIRON["PROXY_PORT"]); print }
' "${SCRIPT_DIR}/nutcracker.yml.tpl" > "${NUT_CONF_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${NUT_CONF_TMP}"; then
  rm -f "${NUT_CONF_TMP}"; die "nutcracker 配置模板占位符替换失败"
fi
chown root:root "${NUT_CONF_TMP}"; chmod 0644 "${NUT_CONF_TMP}"
mv -f "${NUT_CONF_TMP}" "${NUTCRACKER_CONF}"

# memcached-cluster.service
MC_SVC_TMP="${MC_SERVICE_FILE}.tmp.$$"
sed -e "s|__APP_USER__|${APP_USER}|g" \
    -e "s|__APP_GROUP__|${APP_GROUP}|g" \
    -e "s|__MEMCACHED_BIN__|${MEMCACHED_BIN}|g" \
    -e "s|__MEM_PORT__|${MEMCACHED_PORT}|g" \
    -e "s|__MEM_MB__|${MC_MEM_MB}|g" \
    -e "s|__MAX_CONN__|${MC_MAX_CONN}|g" \
    -e "s|__THREADS__|${MC_THREADS}|g" \
    "${SCRIPT_DIR}/memcached-cluster.service" > "${MC_SVC_TMP}"
grep -q '__[A-Z_][A-Z0-9_]*__' "${MC_SVC_TMP}" && { rm -f "${MC_SVC_TMP}"; die "memcached-cluster.service 模板占位符替换失败"; }
chown root:root "${MC_SVC_TMP}"; chmod 0644 "${MC_SVC_TMP}"
mv -f "${MC_SVC_TMP}" "${MC_SERVICE_FILE}"

# nutcracker.service
NUT_SVC_TMP="${NUT_SERVICE_FILE}.tmp.$$"
sed -e "s|__APP_USER__|${APP_USER}|g" \
    -e "s|__APP_GROUP__|${APP_GROUP}|g" \
    -e "s|__STATS_PORT__|${PROXY_STATS_PORT}|g" \
    "${SCRIPT_DIR}/nutcracker.service" > "${NUT_SVC_TMP}"
grep -q '__[A-Z_][A-Z0-9_]*__' "${NUT_SVC_TMP}" && { rm -f "${NUT_SVC_TMP}"; die "nutcracker.service 模板占位符替换失败"; }
chown root:root "${NUT_SVC_TMP}"; chmod 0644 "${NUT_SVC_TMP}"
mv -f "${NUT_SVC_TMP}" "${NUT_SERVICE_FILE}"

# cluster.env（无密钥）
CE_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'MEMCACHED_CLUSTER_NODES=%s\n' "${MEMCACHED_CLUSTER_NODES}"
  printf 'MC_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'MC_NODE_IP=%s\n' "${NODE_IP}"
  printf 'MEMCACHED_PORT=%s\n' "${MEMCACHED_PORT}"
  printf 'PROXY_PORT=%s\n' "${PROXY_PORT}"
  printf 'PROXY_STATS_PORT=%s\n' "${PROXY_STATS_PORT}"
  printf 'MC_MEM_MB=%s\n' "${MC_MEM_MB}"
  printf 'MC_MAX_CONN=%s\n' "${MC_MAX_CONN}"
  printf 'MC_THREADS=%s\n' "${MC_THREADS}"
  printf 'TWEMPROXY_VER=%s\n' "${TWEMPROXY_VER}"
} > "${CE_TMP}"
chown root:root "${CE_TMP}"; chmod 0644 "${CE_TMP}"
mv -f "${CE_TMP}" "${CLUSTER_ENV_FILE}"

# ---------- 5. 启动并等待就绪 ----------
log_info "步骤 4/5：启动 ${MC_SERVICE} 与 ${NUT_SERVICE} ..."
systemctl daemon-reload
systemctl enable "${MC_SERVICE}" >/dev/null 2>&1 || systemctl enable "${MC_SERVICE}" || die "enable ${MC_SERVICE} 失败"
systemctl enable "${NUT_SERVICE}" >/dev/null 2>&1 || systemctl enable "${NUT_SERVICE}" || die "enable ${NUT_SERVICE} 失败"
systemctl restart "${MC_SERVICE}" || die "启动 ${MC_SERVICE} 失败，请查看 journalctl -u ${MC_SERVICE} -n 100 --no-pager"
systemctl restart "${NUT_SERVICE}" || die "启动 ${NUT_SERVICE} 失败，请查看 journalctl -u ${NUT_SERVICE} -n 100 --no-pager"

log_info "步骤 5/5：等待本机 memcached 与 nutcracker 就绪（最多 ${WAIT_TIMEOUT} 秒）..."
MC_OK=0; START_TS="$(date +%s)"
while :; do
  if echo stats | run_timeout 3 "${NC_BIN}" 127.0.0.1 "${MEMCACHED_PORT}" 2>/dev/null | grep -q '^STAT pid'; then MC_OK=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
[ "${MC_OK}" -eq 1 ] || die "memcached 端口 ${MEMCACHED_PORT} 在 ${WAIT_TIMEOUT} 秒内未响应 stats"
log_ok "本机 memcached 已就绪：${NODE_IP}:${MEMCACHED_PORT}"

PROXY_OK=0; START_TS="$(date +%s)"
while :; do
  if run_timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/${PROXY_PORT}" 2>/dev/null; then PROXY_OK=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
[ "${PROXY_OK}" -eq 1 ] || die "nutcracker 代理端口 ${PROXY_PORT} 在 ${WAIT_TIMEOUT} 秒内不可连接"
log_ok "本机 nutcracker 已就绪：${NODE_IP}:${PROXY_PORT}（stats ${PROXY_STATS_PORT}）"

echo "=============================================================="
log_info "Memcached + nutcracker 集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
log_info "后端 memcached：${NODE_IP}:${MEMCACHED_PORT}（内存 ${MC_MEM_MB}MB，最大连接 ${MC_MAX_CONN}，禁用 UDP）"
log_info "代理 nutcracker：${NODE_IP}:${PROXY_PORT}（stats ${PROXY_STATS_PORT}），后端："
printf '%s\n' "${BACKEND_SERVERS}"
log_info "配置：${NUTCRACKER_CONF}；集群元数据：${CLUSTER_ENV_FILE}"
log_info "服务：systemctl status ${MC_SERVICE} ${NUT_SERVICE}"
log_info "后续步骤：在其余两台节点执行相同安装命令（MEMCACHED_CLUSTER_NODES 三台一致），全部完成后执行：bash ${SCRIPT_DIR}/verify.sh"
log_warn "Memcached 无鉴权且无副本：${MEMCACHED_PORT}/${PROXY_PORT}/${PROXY_STATS_PORT} 仅应用/运维内网放行，严禁暴露公网；节点重启数据即丢失"
echo "=============================================================="