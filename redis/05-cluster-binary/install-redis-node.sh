#!/usr/bin/env bash
# =============================================================================
# Redis 8.12.2 裸机二进制 3 节点（每节点 2 实例，3 主 3 从）集群 —— 单节点安装脚本
# 兼容：CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 V10（yum 分支）、Ubuntu/Debian
#
# 用法（三台机器分别执行，REDIS_CLUSTER_NODES 三台保持一致）：
#   sudo REDIS_CLUSTER_NODES="redis1=IP1,redis2=IP2,redis3=IP3" \
#        bash install-redis-node.sh
#   # 指定密码（三台必须一致）：
#   sudo REDIS_CLUSTER_NODES="redis1=IP1,redis2=IP2,redis3=IP3" \
#        REDIS_PASS="请替换为强口令" bash install-redis-node.sh
#
# 密码说明：
#   - 未指定 REDIS_PASS 且本机无已有凭据时自动生成 20 位随机密码并打印；
#     裸机集群三台必须使用同一密码——第一台生成后，其余两台请用
#     REDIS_PASS="<第一台输出的密码>" 执行安装（或三台统一指定 REDIS_PASS）；
#   - 重复安装/升级沿用 /etc/redis-cluster/redis.env 中已有密码；
#   - 密码管理：manage-local.sh 或 ../manage.sh cluster-binary 的
#     show-password / change-password [新密码] / reset-password [新密码]（三台需依次执行）。
#
# 说明：
#   - 每台机器部署 2 个 Redis 实例：默认 7000 / 7001（总线端口默认 +10000：
#     17000 / 17001），配置位于 /etc/redis-cluster，数据位于 /var/lib/redis-cluster/<port>；
#   - 二进制优先使用预编译目录（REDIS_BIN_DIR 或脚本同目录同时存在 redis-server/redis-cli），
#     否则从源码编译安装核心（make -C src，默认 /usr/local/src/redis-8.12.2.tar.gz，
#     已存在则跳过下载，也可通过 REDIS_TARBALL 指定本地包）；
#   - 三台都安装完成后，在任意一台执行 create-cluster.sh 建群，再执行 verify.sh 验证；
#   - 支持环境变量：REDIS_CLUSTER_NODES、REDIS_NODE_NAME、REDIS_SKIP_IP_CHECK、
#     REDIS_VER、REDIS_TARBALL、REDIS_DOWNLOAD_URL、REDIS_SHA256、REDIS_BIN_DIR、
#     REDIS_PASS、REDIS_BASE_PORT（默认 7000）、REDIS_MAXMEMORY（默认 2gb）、
#     REDIS_SKIP_BUILD、WAIT_TIMEOUT、WAIT_CLUSTER_TIMEOUT。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REDIS_VER="${REDIS_VER:-8.12.2}"
REDIS_CLUSTER_NODES="${REDIS_CLUSTER_NODES:-}"
REDIS_NODE_NAME="${REDIS_NODE_NAME:-}"
REDIS_PASS="${REDIS_PASS:-}"
REDIS_BASE_PORT="${REDIS_BASE_PORT:-}"
REDIS_MAXMEMORY="${REDIS_MAXMEMORY:-2gb}"
REDIS_TARBALL="${REDIS_TARBALL:-}"
REDIS_BIN_DIR="${REDIS_BIN_DIR:-}"
REDIS_DOWNLOAD_URL="${REDIS_DOWNLOAD_URL:-https://download.redis.io/releases/redis-${REDIS_VER}.tar.gz}"
REDIS_SHA256="${REDIS_SHA256:-}"
REDIS_SKIP_BUILD="${REDIS_SKIP_BUILD:-0}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"

INSTALL_DIR="/usr/local/redis"
REDIS_SERVER="${INSTALL_DIR}/bin/redis-server"
REDIS_CLI="${INSTALL_DIR}/bin/redis-cli"
SRC_ROOT="/usr/local/src"
CONF_DIR="/etc/redis-cluster"
ENV_FILE="${CONF_DIR}/redis.env"
CLUSTER_ENV_FILE="${CONF_DIR}/cluster.env"
SERVICE_TEMPLATE="/etc/systemd/system/redis-cluster@.service"
DATA_ROOT="/var/lib/redis-cluster"
LOG_DIR="/var/log/redis-cluster"

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

read_env_value() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }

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
  [ "${#pw}" -ge 8 ] || die "REDIS_PASS 长度至少 8 位，请使用强口令"
  printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,/?-]+$' \
    || die "REDIS_PASS 仅支持字母/数字/._@%+=:,/?-（避免空格、|、&、#、引号等影响配置与 systemd 解析的字符）"
}

# 已有 cluster.env 时，未显式传入节点列表/基础端口则复用上次参数
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  if [ -z "${REDIS_CLUSTER_NODES}" ]; then
    saved_nodes="$(read_env_value REDIS_CLUSTER_NODES "${CLUSTER_ENV_FILE}")"
    [ -n "${saved_nodes}" ] && REDIS_CLUSTER_NODES="${saved_nodes}"
  fi
  if [ -z "${REDIS_BASE_PORT}" ]; then
    saved_port="$(read_env_value REDIS_BASE_PORT "${CLUSTER_ENV_FILE}")"
    [ -n "${saved_port}" ] && REDIS_BASE_PORT="${saved_port}"
  fi
fi
REDIS_BASE_PORT="${REDIS_BASE_PORT:-7000}"

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/redis-cluster.conf.tpl" ] || die "未找到模板：${SCRIPT_DIR}/redis-cluster.conf.tpl"
[ -f "${SCRIPT_DIR}/redis-cluster@.service" ] || die "未找到模板：${SCRIPT_DIR}/redis-cluster@.service"
[ -n "${REDIS_CLUSTER_NODES}" ] || die "缺少 REDIS_CLUSTER_NODES，示例：REDIS_CLUSTER_NODES=\"redis1=IP1,redis2=IP2,redis3=IP3\" bash $0"
case "${REDIS_BASE_PORT}" in ''|*[!0-9]*) die "REDIS_BASE_PORT 必须为数字：${REDIS_BASE_PORT}" ;; esac
[ "${REDIS_BASE_PORT}" -ge 1024 ] && [ "${REDIS_BASE_PORT}" -le 60000 ] || die "REDIS_BASE_PORT 超出范围（1024-60000）：${REDIS_BASE_PORT}"
PORT1="${REDIS_BASE_PORT}"
PORT2=$((REDIS_BASE_PORT + 1))
BUS1=$((PORT1 + 10000))
BUS2=$((PORT2 + 10000))

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${REDIS_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || die "REDIS_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${REDIS_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || die "REDIS_CLUSTER_NODES 存在空节点"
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
if [ -n "${REDIS_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${REDIS_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || die "REDIS_NODE_NAME=${REDIS_NODE_NAME} 不在 REDIS_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("$i")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || die "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 REDIS_NODE_NAME=redis1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"; NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${REDIS_SKIP_IP_CHECK:-0}" = "1" ]; then
    log_warn "已通过 REDIS_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    die "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi
log_info "本机节点：${NODE_NAME}（${NODE_IP}）；实例端口：${PORT1}/${PORT2}（总线 ${BUS1}/${BUS2}）"
log_info "集群节点：${REDIS_CLUSTER_NODES}"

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
    case "${RELEASE_MAJOR}" in 7|8|9) PKG_MGR="yum" ;; *) die "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;; esac ;;
  kylin)
    KYLIN_MAJOR="${OS_VER#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    case "${KYLIN_MAJOR}" in 10) PKG_MGR="yum" ;; *) die "仅支持 Kylin V10，当前版本：${OS_VER:-未知}" ;; esac ;;
  ubuntu|debian) PKG_MGR="apt" ;;
  *) die "不支持的操作系统：${OS_ID:-未知}（仅支持 CentOS/RHEL 系、Kylin V10 与 Ubuntu/Debian 系）" ;;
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
ensure_tools() {
  local need=() c
  for c in tar gzip sed grep awk useradd groupadd curl install; do
    command -v "${c}" >/dev/null 2>&1 || need+=("${c}")
  done
  if [ "${#need[@]}" -gt 0 ]; then
    if [ "${PKG_MGR}" = "yum" ]; then
      install_packages tar gzip sed grep coreutils findutils shadow-utils curl || log_warn "依赖安装失败（离线环境请预装缺失命令：${need[*]}）"
    else
      install_packages tar gzip sed grep coreutils findutils passwd curl ca-certificates || log_warn "依赖安装失败（离线环境请预装缺失命令：${need[*]}）"
    fi
  fi
  for c in tar gzip sed grep awk useradd groupadd; do
    command -v "${c}" >/dev/null 2>&1 || die "缺少必要命令：${c}"
  done
}

# ---------- 2. 密码处理与已有配置复用 ----------
mkdir -p "${CONF_DIR}"
PASSWORD_GENERATED=0
existing_pass=""
if [ -f "${ENV_FILE}" ]; then
  existing_pass="$(read_env_value REDISCLI_AUTH "${ENV_FILE}")"
  [ -n "${existing_pass}" ] || existing_pass="$(read_env_value REDIS_PASS "${ENV_FILE}")"
fi
if [ -z "${existing_pass}" ] && [ -f "${CONF_DIR}/redis-${PORT1}.conf" ]; then
  existing_pass="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/redis-${PORT1}.conf" 2>/dev/null | tr -d '\r' || true)"
fi
if [ -z "${REDIS_PASS}" ]; then
  if [ -n "${existing_pass}" ]; then
    REDIS_PASS="${existing_pass}"
    log_sub "已存在 ${ENV_FILE}，沿用现有 Redis 密码"
  else
    REDIS_PASS="$(gen_random_password)"
    PASSWORD_GENERATED=1
    log_info "未通过 REDIS_PASS 指定密码，已自动生成 20 位随机密码"
  fi
fi
validate_redis_password "${REDIS_PASS}"
[ "${REDIS_PASS}" != "ChangeMe_123" ] || log_warn "当前仍在使用示例密码 ChangeMe_123，建议安装后执行 ./manage.sh cluster-binary change-password 修改"

# ---------- 3. 停旧服务、检查端口 ----------
for port in "${PORT1}" "${PORT2}"; do
  if systemctl is-active --quiet "redis-cluster@${port}" 2>/dev/null; then
    log_info "停止已有服务 redis-cluster@${port} ..."
    systemctl stop "redis-cluster@${port}" || die "停止 redis-cluster@${port} 失败"
  fi
done
check_port_free() {
  local port="$1" listeners=""
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -lnt 2>/dev/null | awk '{print $4}' || true)"
  elif command -v netstat >/dev/null 2>&1; then
    listeners="$(netstat -lnt 2>/dev/null | awk '{print $4}' || true)"
  fi
  if [ -n "${listeners}" ] && printf '%s\n' "${listeners}" | grep -Eq "[:.]${port}$"; then
    die "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）"
  fi
}
for port in "${PORT1}" "${PORT2}" "${BUS1}" "${BUS2}"; do
  check_port_free "${port}"
done

# ---------- 4. 获取/安装 Redis 二进制 ----------
install_prebuilt_binaries() {
  local dir="$1"
  [ -x "${dir}/redis-server" ] || return 1
  [ -x "${dir}/redis-cli" ] || return 1
  install -d -m 0755 "${INSTALL_DIR}/bin"
  install -m 0755 "${dir}/redis-server" "${REDIS_SERVER}" || return 1
  install -m 0755 "${dir}/redis-cli" "${REDIS_CLI}" || return 1
  log_sub "已安装预编译二进制：${dir}"
  return 0
}
build_redis_from_source() {
  [ "${REDIS_SKIP_BUILD}" = "1" ] && return 1
  ensure_tools
  local tmpdir tarball
  tmpdir="$(mktemp -d)"
  tarball="${tmpdir}/redis-${REDIS_VER}.tar.gz"
  if [ -n "${REDIS_TARBALL}" ]; then
    [ -f "${REDIS_TARBALL}" ] || { rm -rf "${tmpdir}"; die "REDIS_TARBALL 不存在：${REDIS_TARBALL}"; }
    cp "${REDIS_TARBALL}" "${tarball}"
  elif [ -f "${SCRIPT_DIR}/redis-${REDIS_VER}.tar.gz" ]; then
    cp "${SCRIPT_DIR}/redis-${REDIS_VER}.tar.gz" "${tarball}"
  elif [ -f "${SRC_ROOT}/redis-${REDIS_VER}.tar.gz" ]; then
    cp "${SRC_ROOT}/redis-${REDIS_VER}.tar.gz" "${tarball}"
  else
    command -v curl >/dev/null 2>&1 || { rm -rf "${tmpdir}"; die "缺少 curl 且无本地源码包，请下载 redis-${REDIS_VER}.tar.gz 到 ${SRC_ROOT}/ 或脚本同目录"; }
    log_info "未发现本地源码包，下载：${REDIS_DOWNLOAD_URL}"
    curl -fSL --retry 3 --connect-timeout 15 -o "${tarball}" "${REDIS_DOWNLOAD_URL}" \
      || { rm -rf "${tmpdir}"; die "Redis 源码包下载失败（官方下载页：https://redis.io/downloads/ ）；离线请将 redis-${REDIS_VER}.tar.gz 放到 ${SRC_ROOT}/ 或脚本同目录，或设置 REDIS_BIN_DIR 提供预编译二进制"; }
  fi
  tar -tzf "${tarball}" >/dev/null 2>&1 || { rm -rf "${tmpdir}"; die "源码包完整性校验失败（tar 无法读取）：${tarball}"; }
  if [ -n "${REDIS_SHA256}" ]; then
    local actual_sha; actual_sha="$(sha256sum "${tarball}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
    [ "${actual_sha}" = "$(printf '%s' "${REDIS_SHA256}" | tr '[:upper:]' '[:lower:]')" ] \
      || { rm -rf "${tmpdir}"; die "Redis 源码包 SHA256 校验失败：期望 ${REDIS_SHA256}，实际 ${actual_sha}"; }
    log_sub "SHA256 校验通过：${actual_sha}"
  fi

  install_compile_deps
  # CentOS 7 等旧系统：若存在 SCL devtoolset-11 自动启用
  if [ -f /opt/rh/devtoolset-11/enable ]; then
    # shellcheck disable=SC1091
    . /opt/rh/devtoolset-11/enable
    log_sub "已启用 SCL devtoolset-11（gcc $(gcc -dumpversion)）"
  fi
  local gcc_major
  gcc_major="$(gcc -dumpversion 2>/dev/null | sed 's/\..*//' || echo 0)"
  case "${gcc_major}" in ''|*[!0-9]*) gcc_major=0 ;; esac
  if [ "${gcc_major}" -lt 8 ]; then
    rm -rf "${tmpdir}"
    die "当前 gcc 版本过旧（$(gcc --version 2>/dev/null | head -n1)），Redis ${REDIS_VER} 需要 gcc 8+。CentOS 7 请先安装并启用 devtoolset-11（yum install -y centos-release-scl devtoolset-11-gcc devtoolset-11-make），或设置 REDIS_BIN_DIR 提供预编译二进制"
  elif [ "${gcc_major}" -lt 10 ]; then
    log_warn "当前 gcc 主版本 ${gcc_major}，低于 Redis 8.x 上游测试基线（GCC 10+）；如编译失败请升级工具链或改用预编译二进制"
  fi

  # ARM64 平台（如麒麟 V10 64KB 页）使用 libc 分配器，避免 Redis 自带 jemalloc 4KB 页假设启动失败
  local make_malloc_args=()
  case "$(uname -m)" in
    aarch64|arm64)
      make_malloc_args=(MALLOC=libc)
      log_sub "检测到 ARM64 架构：源码编译使用 MALLOC=libc 规避 jemalloc 64KB 页问题"
      ;;
  esac
  log_info "解压并编译 Redis ${REDIS_VER} 核心（make -C src，不编译随包模块，耗时数分钟）..."
  mkdir -p "${tmpdir}/src"
  tar -xzf "${tarball}" -C "${tmpdir}/src" --strip-components=1 || { rm -rf "${tmpdir}"; die "解压 Redis 源码失败"; }
  if ! (cd "${tmpdir}/src" && make -C src -j"$(nproc)" "${make_malloc_args[@]}"); then
    rm -rf "${tmpdir}"
    die "Redis 核心编译失败；请检查 gcc/依赖（CentOS 7 需 devtoolset-11）或改用 REDIS_BIN_DIR 提供预编译二进制"
  fi
  (cd "${tmpdir}/src" && make -C src install PREFIX="${INSTALL_DIR}" "${make_malloc_args[@]}") || { rm -rf "${tmpdir}"; die "Redis 安装到 ${INSTALL_DIR} 失败"; }
  rm -rf "${tmpdir}"
  log_sub "源码编译安装完成：${INSTALL_DIR}"
  return 0
}
install_compile_deps() {
  command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1 && return 0
  log_info "安装编译依赖（gcc make 等）..."
  if [ "${PKG_MGR}" = "yum" ]; then
    yum install -y gcc make tar gzip curl wget || die "yum 安装编译依赖失败"
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || die "apt-get update 失败"
    apt-get install -y gcc make tar gzip curl wget ca-certificates || die "apt-get 安装编译依赖失败"
  fi
}
log_info "步骤 1/5：准备 Redis 二进制..."
if [ -n "${REDIS_BIN_DIR}" ]; then
  install_prebuilt_binaries "${REDIS_BIN_DIR}" || die "REDIS_BIN_DIR=${REDIS_BIN_DIR} 缺少可执行的 redis-server / redis-cli"
elif [ -f "${SCRIPT_DIR}/redis-server" ] && [ -f "${SCRIPT_DIR}/redis-cli" ]; then
  install_prebuilt_binaries "${SCRIPT_DIR}" || die "脚本同目录预编译二进制安装失败"
elif build_redis_from_source; then
  :
elif [ "${REDIS_SKIP_BUILD}" = "1" ]; then
  die "REDIS_SKIP_BUILD=1 但未找到可用预编译二进制（REDIS_BIN_DIR 或脚本同目录 redis-server/redis-cli）"
else
  die "无法获取 Redis 二进制"
fi
[ -x "${REDIS_SERVER}" ] && [ -x "${REDIS_CLI}" ] || die "Redis 二进制安装后不可执行：${REDIS_SERVER} / ${REDIS_CLI}"
ver_out="$("${REDIS_SERVER}" --version 2>&1 | head -n 1 || true)"
log_sub "Redis 版本：${ver_out}"

# ---------- 5. 用户、目录、配置 ----------
log_info "步骤 2/5：创建用户与目录..."
if ! getent group redis >/dev/null 2>&1; then
  groupadd --system redis || die "创建系统用户组 redis 失败"
fi
if id redis >/dev/null 2>&1; then
  log_sub "系统用户 redis 已存在，跳过创建"
else
  useradd --system --gid redis --no-create-home --shell /sbin/nologin redis || die "创建系统用户 redis 失败"
fi
install -d -m 0755 -o root -g redis "${CONF_DIR}"
install -d -m 0755 -o redis -g redis "${DATA_ROOT}" "${LOG_DIR}"
for port in "${PORT1}" "${PORT2}"; do
  install -d -m 0750 -o redis -g redis "${DATA_ROOT}/${port}"
done
# 已有数据提示
if [ -n "$(find "${DATA_ROOT}" -mindepth 2 -maxdepth 2 -type f -name 'nodes.conf' -print -quit 2>/dev/null || true)" ]; then
  log_warn "${DATA_ROOT} 下已存在 nodes.conf，将保留既有集群数据（重复安装不清空数据）"
fi

log_info "步骤 3/5：生成 Redis 配置与运行用户环境..."
# redis.env（仅 root 可读，供 manage-local / create-cluster / verify 读取密码；systemd 停止由 SIGTERM 优雅处理）
ENV_TMP="${ENV_FILE}.tmp.$$"
(
  umask 077
  {
    printf '# Redis Cluster 凭据文件（root 0600；供 manage-local/create-cluster/verify 读取，勿泄露）\n'
    printf 'REDIS_PASS=%s\n' "${REDIS_PASS}"
    printf 'REDISCLI_AUTH=%s\n' "${REDIS_PASS}"
  } > "${ENV_TMP}"
)
chown root:root "${ENV_TMP}"; chmod 0600 "${ENV_TMP}"
mv -f "${ENV_TMP}" "${ENV_FILE}"

generate_conf() {
  local port="$1" bus="$2" cfile="${CONF_DIR}/redis-${port}.conf" ctmp
  ctmp="${cfile}.tmp.$$"
  sed -e "s|__PORT__|${port}|g" \
      -e "s|__BUS_PORT__|${bus}|g" \
      -e "s|__NODE_IP__|${NODE_IP}|g" \
      -e "s|__DATA_DIR__|${DATA_ROOT}/${port}|g" \
      -e "s|__LOG_FILE__|${LOG_DIR}/${port}.log|g" \
      -e "s|__REDIS_PASS__|${REDIS_PASS}|g" \
      -e "s|__MAXMEMORY__|${REDIS_MAXMEMORY}|g" \
      "${SCRIPT_DIR}/redis-cluster.conf.tpl" > "${ctmp}"
  if grep -q '__[A-Z_][A-Z0-9_]*__' "${ctmp}"; then
    rm -f "${ctmp}"; die "配置模板占位符替换失败：${cfile}"
  fi
  chown root:redis "${ctmp}"; chmod 0640 "${ctmp}"
  mv -f "${ctmp}" "${cfile}"
}
generate_conf "${PORT1}" "${BUS1}"
generate_conf "${PORT2}" "${BUS2}"

# systemd 模板单元
SVC_TMP="${SERVICE_TEMPLATE}.tmp.$$"
cp "${SCRIPT_DIR}/redis-cluster@.service" "${SVC_TMP}"
chown root:root "${SVC_TMP}"; chmod 0644 "${SVC_TMP}"
mv -f "${SVC_TMP}" "${SERVICE_TEMPLATE}"

# 集群元数据（不含密码）
CE_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'REDIS_CLUSTER_NODES=%s\n' "${REDIS_CLUSTER_NODES}"
  printf 'REDIS_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'REDIS_NODE_IP=%s\n' "${NODE_IP}"
  printf 'REDIS_BASE_PORT=%s\n' "${REDIS_BASE_PORT}"
  printf 'REDIS_PORT1=%s\n' "${PORT1}"
  printf 'REDIS_PORT2=%s\n' "${PORT2}"
  printf 'REDIS_VERSION=%s\n' "${REDIS_VER}"
} > "${CE_TMP}"
chown root:redis "${CE_TMP}"; chmod 0640 "${CE_TMP}"
mv -f "${CE_TMP}" "${CLUSTER_ENV_FILE}"

# ---------- 6. 启动并等待本机两个实例 ----------
log_info "步骤 4/5：启动 redis-cluster@${PORT1} 与 redis-cluster@${PORT2} ..."
systemctl daemon-reload
for port in "${PORT1}" "${PORT2}"; do
  systemctl enable "redis-cluster@${port}" >/dev/null 2>&1 || systemctl enable "redis-cluster@${port}" || die "enable redis-cluster@${port} 失败"
done
for port in "${PORT1}" "${PORT2}"; do
  systemctl restart "redis-cluster@${port}" || die "启动 redis-cluster@${port} 失败，请查看 journalctl -u redis-cluster@${port} -n 100 --no-pager"
done

log_info "步骤 5/5：等待本机两个实例就绪（最多 ${WAIT_TIMEOUT} 秒）..."
wait_port_ready() {
  local port="$1" i out
  for i in $(seq 1 $((WAIT_TIMEOUT / 2))); do
    out="$(REDISCLI_AUTH="${REDIS_PASS}" "${REDIS_CLI}" -p "${port}" --no-auth-warning ping 2>/dev/null || true)"
    [ "${out}" = "PONG" ] && return 0
    sleep 2
  done
  return 1
}
for port in "${PORT1}" "${PORT2}"; do
  wait_port_ready "${port}" || die "端口 ${port} 在 ${WAIT_TIMEOUT} 秒内未返回 PONG，请排查 journalctl -u redis-cluster@${port} 与 ${LOG_DIR}/${port}.log"
  log_ok "本机实例 ${NODE_IP}:${port} PONG（总线端口 $((port + 10000))）"
done

if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  log_info "等待集群收敛（cluster_state:ok，最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CSTART="$(date +%s)"; COK=0
  while :; do
    st="$(REDISCLI_AUTH="${REDIS_PASS}" "${REDIS_CLI}" -p "${PORT1}" --no-auth-warning cluster info 2>/dev/null | grep -E '^cluster_state:' | cut -d: -f2 | tr -d '\r' || true)"
    [ "${st}" = "ok" ] && { COK=1; break; }
    [ $(( $(date +%s) - CSTART )) -ge "${WAIT_CLUSTER_TIMEOUT}" ] && break
    sleep 2
  done
  [ "${COK}" -eq 1 ] || die "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未达到 cluster_state:ok；请确认其余两台节点已安装启动，并在三台全部完成后执行 create-cluster.sh 建群"
  log_ok "Redis 集群 cluster_state:ok"
fi

echo "=============================================================="
log_info "Redis ${REDIS_VER} 集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
log_info "本机实例：${NODE_IP}:${PORT1} / ${NODE_IP}:${PORT2}（总线 ${BUS1}/${BUS2}）"
log_info "访问密码：${REDIS_PASS}（已保存 ${ENV_FILE}，0600）"
if [ "${PASSWORD_GENERATED}" -eq 1 ]; then
  log_warn "本机自动生成了随机密码；其余两台节点安装时必须指定同一个 REDIS_PASS='${REDIS_PASS}'，否则三台密码不一致将无法建群"
fi
log_info "二进制：${INSTALL_DIR}/bin；配置：${CONF_DIR}/redis-${PORT1}.conf、redis-${PORT2}.conf"
log_info "数据：${DATA_ROOT}/${PORT1}、${DATA_ROOT}/${PORT2}；日志：${LOG_DIR}"
log_info "密码管理（三台需依次执行）：./manage.sh cluster-binary show-password | change-password [新密码] | reset-password [新密码]"
log_info "后续步骤："
log_info "  1) 在其余两台节点执行相同安装命令（REDIS_CLUSTER_NODES 与 REDIS_PASS 三台一致）；"
log_info "  2) 三台全部完成后，在任意一台执行：bash ${SCRIPT_DIR}/create-cluster.sh";
log_info "  3) 建群完成后执行验证：bash ${SCRIPT_DIR}/verify.sh"
log_warn "当前默认无 TLS，仅适用于隔离内网；生产请限制 ${PORT1}/${PORT2}/${BUS1}/${BUS2} 来源、修改默认口令并评估启用 TLS/ACL"
echo "=============================================================="