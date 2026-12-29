#!/usr/bin/env bash
# =============================================================================
# etcd 裸机二进制 3 节点 Raft 集群 —— 单节点安装脚本（CentOS/RHEL 7/8/9、Kylin V10、Ubuntu 20.04/22.04）
#
# 版本：默认 etcd v3.7.5（官方 GitHub release 静态二进制）
# 形态：3 台机器，每台部署 1 个节点（systemd 服务 etcd），三节点静态 initial-cluster
# 流程：解析/校验 ETCD_CLUSTER_NODES 并识别本机节点 → 系统/依赖检查 → 定位或下载 tarball
#       → SHA256 校验 → 安装 etcd/etcdctl/etcdutl 到 /usr/local/bin → 生成集群配置
#       → 安装 systemd 服务并启动 → 等待本机 2379 端口监听 → 打印集群后续步骤
#
# 用法（在三台机器上分别执行，ETCD_CLUSTER_NODES 三台保持一致）：
#   sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
#        bash install-etcd-node.sh
#
# 本机节点识别：
#   - 默认按本机 IP 自动匹配 ETCD_CLUSTER_NODES 中的节点；
#   - 多网卡/匹配不唯一时可用 ETCD_NODE_NAME=etcd1 显式指定（脚本仍会校验该 IP 属于本机，
#     特殊场景可设置 ETCD_SKIP_IP_CHECK=1 跳过本机 IP 校验）。
#
# 支持的环境变量：
#   ETCD_CLUSTER_NODES=etcd1=IP1,etcd2=IP2,etcd3=IP3  必填，恰好 3 个节点，name=IPv4
#   ETCD_NODE_NAME=etcd1        指定本机节点名（默认按本机 IP 自动匹配）
#   ETCD_CLUSTER_TOKEN=etcd-cluster  初始集群令牌（三节点必须一致）
#   ETCD_VER=3.7.5              目标版本（也接受 v3.7.5）
#   ETCD_ARCH=amd64             目标架构：amd64（默认）/ arm64 / ppc64le / s390x
#   ETCD_TARBALL=/path/x.tar.gz 指定本地压缩包（跳过本地查找与下载）
#   ETCD_DOWNLOAD_URL=https://... 覆盖下载地址
#   ETCD_SHA256=<64位hex>       覆盖压缩包 SHA256
#   ETCD_SKIP_CHECKSUM=1        跳过 SHA256 校验（仍做压缩包完整性检查）
#   WAIT_TIMEOUT=60             等待本机 systemd/2379 启动超时（秒）
#   WAIT_CLUSTER_TIMEOUT=0      等待整个集群健康收敛的超时（秒）；0=不等待（默认，
#                               便于三台逐台部署；三台都完成后执行 verify.sh）
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
ETCD_VER="${ETCD_VER:-3.7.5}"
ETCD_ARCH="${ETCD_ARCH:-}"
ETCD_CLUSTER_NODES="${ETCD_CLUSTER_NODES:-}"
ETCD_NODE_NAME="${ETCD_NODE_NAME:-}"
ETCD_CLUSTER_TOKEN="${ETCD_CLUSTER_TOKEN:-etcd-cluster}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"
SRC_ROOT="/usr/local/src"
INSTALL_BIN="/usr/local/bin"
CONF_DIR="/etc/etcd"
CONF_FILE="${CONF_DIR}/etcd.conf.yml"
DATA_DIR="/var/lib/etcd"
LOG_DIR="/var/log/etcd"
LOG_FILE="${LOG_DIR}/etcd.log"
SERVICE_FILE="/etc/systemd/system/etcd.service"
CLIENT_PORT="2379"
PEER_PORT="2380"
NODE_COUNT_REQUIRED=3
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do
    [ "${octet}" -le 255 ] || return 1
  done
  return 0
}

# 定位脚本所在目录（查找同目录的 etcd.conf.yml / etcd.service / 离线 tarball）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 0. 前置检查：root、模板、集群节点参数 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/etcd.conf.yml" ] || error "未找到模板文件：${SCRIPT_DIR}/etcd.conf.yml"
[ -f "${SCRIPT_DIR}/etcd.service" ]  || error "未找到模板文件：${SCRIPT_DIR}/etcd.service"
[ -n "${ETCD_CLUSTER_NODES}" ] || error "缺少 ETCD_CLUSTER_NODES，示例：ETCD_CLUSTER_NODES=\"etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13\" bash $0"
if ! printf '%s' "${ETCD_CLUSTER_TOKEN}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "ETCD_CLUSTER_TOKEN 仅允许字母/数字/._-，当前值：${ETCD_CLUSTER_TOKEN}"
fi

CLUSTER_NAMES=()
CLUSTER_IPS=()

parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${ETCD_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq "${NODE_COUNT_REQUIRED}" ] || error "ETCD_CLUSTER_NODES 需包含恰好 ${NODE_COUNT_REQUIRED} 个节点（name=IPv4），当前：${ETCD_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || error "ETCD_CLUSTER_NODES 存在空节点：${ETCD_CLUSTER_NODES}"
    case "${item}" in
      *=*) ;;
      *) error "节点格式错误：${item}（应为 name=IPv4）" ;;
    esac
    name="${item%%=*}"
    ip="${item#*=}"
    printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || error "节点名非法：${name}"
    is_ipv4 "${ip}" || error "节点 ${name} 的 IP 非法：${ip}"
    [ "${ip}" != "127.0.0.1" ] || error "节点 ${name} 不能使用 127.0.0.1，请填写节点间可达 IP"
    for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
      [ "${CLUSTER_NAMES[$i]}" != "${name}" ] || error "节点名重复：${name}"
      [ "${CLUSTER_IPS[$i]}" != "${ip}" ] || error "节点 IP 重复：${ip}"
    done
    CLUSTER_NAMES+=("${name}")
    CLUSTER_IPS+=("${ip}")
  done
}
parse_cluster_nodes

# 本机 IP 列表（hostname -I + ip -4 addr）
local_ip_list() {
  {
    hostname -I 2>/dev/null || true
    if command -v ip >/dev/null 2>&1; then
      ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true
    fi
  } | tr ' ' '\n' | sed '/^$/d' | sort -u
}

LOCAL_IPS="$(local_ip_list || true)"
local_ip_present() {
  printf '%s\n' "${LOCAL_IPS}" | grep -Fxq -- "$1"
}

NODE_INDEX=-1
if [ -n "${ETCD_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${ETCD_NODE_NAME}" ]; then
      NODE_INDEX="${i}"
      break
    fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || error "ETCD_NODE_NAME=${ETCD_NODE_NAME} 不在 ETCD_CLUSTER_NODES 中：${ETCD_CLUSTER_NODES}"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    if local_ip_present "${CLUSTER_IPS[$i]}"; then
      MATCHED+=("${i}")
    fi
  done
  if [ "${#MATCHED[@]}" -ne 1 ]; then
    error "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 ETCD_NODE_NAME=etcd1 后重试"
  fi
  NODE_INDEX="${MATCHED[0]}"
fi

NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"
NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${ETCD_SKIP_IP_CHECK:-0}" = "1" ]; then
    warn "已通过 ETCD_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    error "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表（$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')）；请检查网卡/IP 或设置 ETCD_SKIP_IP_CHECK=1"
  fi
fi

INITIAL_CLUSTER=""
CLUSTER_ENDPOINTS=""
for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
  [ -n "${INITIAL_CLUSTER}" ] && INITIAL_CLUSTER+=","
  INITIAL_CLUSTER+="${CLUSTER_NAMES[$i]}=http://${CLUSTER_IPS[$i]}:${PEER_PORT}"
  [ -n "${CLUSTER_ENDPOINTS}" ] && CLUSTER_ENDPOINTS+=","
  CLUSTER_ENDPOINTS+="http://${CLUSTER_IPS[$i]}:${CLIENT_PORT}"
done

info "本机节点：${NODE_NAME}（${NODE_IP}）"
info "初始集群：${INITIAL_CLUSTER}"

# 版本号规范化：允许 ETCD_VER=v3.7.5 或 3.7.5，统一去掉 v 前缀
ETCD_VER="${ETCD_VER#v}"
if ! printf '%s' "${ETCD_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
  error "ETCD_VER 格式无效：${ETCD_VER}（示例：3.7.5）"
fi
if [ -z "${ETCD_ARCH}" ]; then
  case "$(uname -m)" in
    x86_64|amd64)   ETCD_ARCH="amd64" ;;
    aarch64|arm64)  ETCD_ARCH="arm64" ;;
    ppc64le)        ETCD_ARCH="ppc64le" ;;
    s390x)          ETCD_ARCH="s390x" ;;
    *)              ETCD_ARCH="amd64" ;;
  esac
fi
case "${ETCD_ARCH}" in
  amd64|arm64|ppc64le|s390x) ;;
  *) error "不支持的 ETCD_ARCH：${ETCD_ARCH}（可选 amd64 | arm64 | ppc64le | s390x）" ;;
esac

ETCD_TAG="v${ETCD_VER}"
ETCD_PKG="etcd-${ETCD_TAG}-linux-${ETCD_ARCH}"
TARBALL_NAME="${ETCD_PKG}.tar.gz"
DOWNLOAD_URL="${ETCD_DOWNLOAD_URL:-https://github.com/etcd-io/etcd/releases/download/${ETCD_TAG}/${TARBALL_NAME}}"

info "开始安装 etcd ${ETCD_TAG}（裸机二进制集群节点，架构：${ETCD_ARCH}）..."

# ---------- 1. 操作系统识别与依赖检查（yum / apt 双分支） ----------
[ -r /etc/os-release ] || error "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
OS_VER="${VERSION_ID:-}"
info "检测到操作系统：${OS_ID} ${OS_VER}"

PKG_MGR=""
case "${OS_ID}" in
  ubuntu)
    case "${OS_VER}" in
      20.04|22.04) PKG_MGR="apt-get" ;;
      *) error "仅支持 Ubuntu 20.04/22.04，当前版本：${OS_VER:-未知}" ;;
    esac
    ;;
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in
      7|8|9) PKG_MGR="yum" ;;
      *) error "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;;
    esac
    ;;
  kylin)
    # 银河麒麟 V10（yum/RPM 体系）；VERSION_ID 可能是 V10 / 10 / 10SPx
    KYLIN_MAJOR="${OS_VER#[Vv]}"
    KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    case "${KYLIN_MAJOR}" in
      10) PKG_MGR="yum" ;;
      *) error "仅支持 Kylin V10，当前版本：${OS_VER:-未知}" ;;
    esac
    ;;
  *)
    error "不支持的操作系统：${OS_ID:-未知}（仅支持 ubuntu / centos|rhel|rocky|almalinux|ol / kylin V10）"
    ;;
esac

command -v systemctl >/dev/null 2>&1 || error "未找到 systemctl，本脚本要求 systemd 环境"
[ -d /run/systemd/system ] || error "当前环境未以 systemd 运行（PID 1 不是 systemd），无法安装系统服务"

install_packages() {
  local pkgs=("$@")
  info "使用 ${PKG_MGR} 安装缺失依赖：${pkgs[*]} ..."
  if [ "${PKG_MGR}" = "yum" ]; then
    yum install -y "${pkgs[@]}" || return 1
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || return 1
    apt-get install -y "${pkgs[@]}" || return 1
  fi
}

ensure_base_tools() {
  local missing=() pkg_list=() c
  for c in tar sed grep sha256sum useradd groupadd gzip; do
    if ! command -v "${c}" >/dev/null 2>&1; then
      missing+=("${c}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/grep/sha256sum/useradd/groupadd/gzip）"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip coreutils grep shadow-utils)
  else
    pkg_list=(tar gzip coreutils grep passwd)
  fi
  if ! install_packages "${pkg_list[@]}"; then
    warn "${PKG_MGR} 安装依赖失败（离线环境且缺少 ${missing[*]}）"
  fi
  for c in "${missing[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || error "缺少必要命令：${c}，请先手动安装对应软件包后重试"
  done
}
ensure_base_tools

# ---------- 2. 定位本地 tarball（优先离线），否则下载 ----------
expected_sha256() {
  if [ -n "${ETCD_SHA256:-}" ]; then
    printf '%s' "${ETCD_SHA256}" | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  case "${ETCD_VER}/${ETCD_ARCH}" in
    3.7.5/amd64) printf '%s' "c94423a71b2fd7ce4f291968ae7d7bc76194ee16b99d2d8a83001f25f64712b4" ;;
    3.7.5/arm64) printf '%s' "f213bf7cad661ff125d07dae8f9453425861a214e27946eab7d71babba20b9db" ;;
    *)           printf '%s' "" ;;
  esac
}

TARBALL=""
if [ -n "${ETCD_TARBALL:-}" ]; then
  [ -f "${ETCD_TARBALL}" ] || error "ETCD_TARBALL 指定的文件不存在：${ETCD_TARBALL}"
  TARBALL="${ETCD_TARBALL}"
  info "使用指定的本地安装包：${TARBALL}"
else
  for candidate in "${SCRIPT_DIR}/${TARBALL_NAME}" "${SRC_ROOT}/${TARBALL_NAME}"; do
    if [ -f "${candidate}" ]; then
      TARBALL="${candidate}"
      break
    fi
  done
  if [ -n "${TARBALL}" ]; then
    info "发现本地安装包，跳过下载：${TARBALL}"
  fi
fi

if [ -z "${TARBALL}" ]; then
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    install_packages curl ca-certificates || true
  fi
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    error "未找到 curl/wget，无法下载安装包。请离线下载 ${DOWNLOAD_URL} 后放到 ${SRC_ROOT}/${TARBALL_NAME} 或本脚本同目录 ${SCRIPT_DIR}/ 后重试"
  fi
  mkdir -p "${SRC_ROOT}"
  TARBALL="${SRC_ROOT}/${TARBALL_NAME}"
  info "未发现本地安装包，开始下载：${DOWNLOAD_URL}"
  DOWNLOAD_OK=0
  if command -v curl >/dev/null 2>&1; then
    if curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "${TARBALL}.part" "${DOWNLOAD_URL}"; then
      DOWNLOAD_OK=1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if wget -O "${TARBALL}.part" --tries=3 --timeout=20 "${DOWNLOAD_URL}"; then
      DOWNLOAD_OK=1
    fi
  fi
  if [ "${DOWNLOAD_OK}" -ne 1 ]; then
    rm -f "${TARBALL}.part"
    error "下载失败：${DOWNLOAD_URL}
       官方下载页：https://github.com/etcd-io/etcd/releases/tag/v3.7.5
       离线安装请手动下载 ${TARBALL_NAME}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重新执行；
       也可通过 ETCD_TARBALL=/path/to/${TARBALL_NAME} 显式指定，或设置 ETCD_DOWNLOAD_URL 指向内网镜像。"
  fi
  mv -f "${TARBALL}.part" "${TARBALL}"
  info "下载完成：${TARBALL}"
fi

# ---------- 3. 校验并解压到临时目录 ----------
verify_tarball() {
  local file="$1" expected actual
  if ! tar -tzf "${file}" >/dev/null 2>&1; then
    error "安装包完整性校验失败（tar 无法读取，可能下载不完整）：${file}"
  fi
  if [ "${ETCD_SKIP_CHECKSUM:-0}" = "1" ]; then
    warn "已通过 ETCD_SKIP_CHECKSUM=1 跳过 SHA256 校验（仅完成压缩包完整性检查）"
    return 0
  fi
  expected="$(expected_sha256)"
  if [ -z "${expected}" ]; then
    warn "当前版本/架构（${ETCD_TAG}/${ETCD_ARCH}）未内置 SHA256，已通过压缩包完整性检查；如需强校验可设置 ETCD_SHA256=<64位hex>"
    return 0
  fi
  if ! command -v sha256sum >/dev/null 2>&1; then
    warn "未找到 sha256sum，跳过 SHA256 校验"
    return 0
  fi
  actual="$(sha256sum "${file}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "${actual}" != "${expected}" ]; then
    error "SHA256 校验失败！期望 ${expected}，实际 ${actual}；文件可能损坏或被篡改：${file}"
  fi
  info "SHA256 校验通过：${actual}"
}
verify_tarball "${TARBALL}"

TMP_DIR="$(mktemp -d)"
cleanup_tmp() { rm -rf "${TMP_DIR}"; }
trap cleanup_tmp EXIT

info "解压安装包到临时目录：${TMP_DIR}"
tar --no-same-owner -xzf "${TARBALL}" -C "${TMP_DIR}" || error "解压失败：${TARBALL}"

SRC_DIR="${TMP_DIR}/${ETCD_PKG}"
if [ ! -d "${SRC_DIR}" ]; then
  ETCD_BIN_FOUND="$(find "${TMP_DIR}" -type f -name etcd | head -n 1 || true)"
  [ -n "${ETCD_BIN_FOUND}" ] || error "解压后未找到 etcd 二进制，请检查安装包：${TARBALL}"
  SRC_DIR="$(dirname "${ETCD_BIN_FOUND}")"
fi
for bin in etcd etcdctl etcdutl; do
  [ -f "${SRC_DIR}/${bin}" ] || error "安装包中缺少 ${bin}：${SRC_DIR}/${bin}"
done

# ---------- 4. 创建无登录系统用户 etcd ----------
if ! getent group etcd >/dev/null 2>&1; then
  info "创建系统用户组 etcd..."
  groupadd --system etcd || error "创建用户组 etcd 失败"
fi
if id -u etcd >/dev/null 2>&1; then
  info "系统用户 etcd 已存在，跳过创建"
else
  info "创建无登录系统用户 etcd..."
  NOLOGIN_BIN="$(command -v nologin || true)"
  [ -n "${NOLOGIN_BIN}" ] || NOLOGIN_BIN="/sbin/nologin"
  useradd --system --no-create-home --shell "${NOLOGIN_BIN}" --gid etcd etcd \
    || error "创建系统用户 etcd 失败"
fi

# ---------- 5. 停止旧服务（如已安装），安装二进制 ----------
# Type=notify 且集群未凑齐多数派时，etcd 可能处于 activating（systemctl is-active 为真值但退出码非 0），
# 因此同时检查 ActiveState，避免漏停旧进程导致端口占用。
ETCD_ACTIVE_STATE="$(systemctl show -p ActiveState etcd 2>/dev/null | cut -d= -f2 || true)"
if [ "${ETCD_ACTIVE_STATE}" = "active" ] || [ "${ETCD_ACTIVE_STATE}" = "activating" ] || [ "${ETCD_ACTIVE_STATE}" = "reloading" ]; then
  info "检测到 etcd 服务正在运行/启动中（${ETCD_ACTIVE_STATE}），先停止以安全替换二进制与配置..."
  systemctl stop etcd || error "停止已有 etcd 服务失败"
  # 等待端口释放（stop 后可能有短暂的进程退出延迟）
  for settle in 1 2 3 4 5; do
    if ! ss -lnt 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${CLIENT_PORT}$"; then
      break
    fi
    sleep 1
  done
fi

info "安装二进制到 ${INSTALL_BIN}（etcd / etcdctl / etcdutl）..."
install -m 0755 -o root -g root "${SRC_DIR}/etcd"    "${INSTALL_BIN}/etcd"
install -m 0755 -o root -g root "${SRC_DIR}/etcdctl" "${INSTALL_BIN}/etcdctl"
install -m 0755 -o root -g root "${SRC_DIR}/etcdutl" "${INSTALL_BIN}/etcdutl"

# ---------- 6. 创建数据目录、配置目录、日志目录并授权 ----------
if [ -d "${DATA_DIR}/member" ]; then
  warn "检测到已有 etcd 数据目录（${DATA_DIR}/member）：同一节点重装会保留数据；"
  warn "  若此前是单机节点或其它集群，直接加入新集群会失败，请先备份并清空 ${DATA_DIR} 后重新执行本脚本。"
fi
info "创建目录：${DATA_DIR}（0700）、${CONF_DIR}（0750）、${LOG_DIR}（0750）..."
install -d -m 0700 "${DATA_DIR}"
install -d -m 0750 "${CONF_DIR}"
install -d -m 0750 "${LOG_DIR}"
chown -R etcd:etcd "${DATA_DIR}" "${LOG_DIR}"
chmod 0700 "${DATA_DIR}"
chmod 0750 "${LOG_DIR}"
chown root:etcd "${CONF_DIR}"
chmod 0750 "${CONF_DIR}"

# ---------- 7. 生成集群 YAML 配置 ----------
info "生成配置文件：${CONF_FILE}"
CONF_TMP="${CONF_FILE}.tmp.$$"
sed \
  -e "s|__NODE_NAME__|${NODE_NAME}|g" \
  -e "s|__NODE_IP__|${NODE_IP}|g" \
  -e "s|__INITIAL_CLUSTER__|${INITIAL_CLUSTER}|g" \
  -e "s|__CLUSTER_TOKEN__|${ETCD_CLUSTER_TOKEN}|g" \
  -e "s|__LOG_FILE__|${LOG_FILE}|g" \
  "${SCRIPT_DIR}/etcd.conf.yml" > "${CONF_TMP}"
if grep -q '__NODE_NAME__\|__NODE_IP__\|__INITIAL_CLUSTER__\|__CLUSTER_TOKEN__\|__LOG_FILE__' "${CONF_TMP}"; then
  rm -f "${CONF_TMP}"
  error "配置模板占位符替换失败：${CONF_FILE}"
fi
chown root:etcd "${CONF_TMP}"
chmod 0640 "${CONF_TMP}"
mv -f "${CONF_TMP}" "${CONF_FILE}"

# 启动前检查端口占用
check_port_free() {
  local port="$1" listeners=""
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -lnt 2>/dev/null | awk '{print $4}' || true)"
  elif command -v netstat >/dev/null 2>&1; then
    listeners="$(netstat -lnt 2>/dev/null | awk '{print $4}' || true)"
  fi
  if [ -n "${listeners}" ] && printf '%s\n' "${listeners}" | grep -Eq "[:.]${port}$"; then
    error "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）或停止冲突服务后重试"
  fi
}
check_port_free "${CLIENT_PORT}"
check_port_free "${PEER_PORT}"

# ---------- 8. 安装 systemd 服务并启动 ----------
info "部署 systemd 服务：${SERVICE_FILE}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/etcd.service" "${SERVICE_FILE}"
systemctl daemon-reload
systemctl enable etcd
info "启动 etcd 服务（--no-block：单节点需等待 2/3 节点凑齐多数派后才会 READY，避免 systemctl 阻塞）..."
# 说明：etcd.service 为 Type=notify，etcd 只有在集群选出 leader 后才发送 READY；
# 三台逐台部署时第 1 台会停在 activating，因此这里不能同步等待 systemctl restart。
systemctl --no-block restart etcd || error "systemctl --no-block restart etcd 失败，请查看：journalctl -u etcd -n 100 --no-pager"

port_open() {
  (exec 3<>"/dev/tcp/127.0.0.1/${CLIENT_PORT}") 2>/dev/null
}

info "等待本机 etcd 进程启动并监听 ${CLIENT_PORT}（最多 ${WAIT_TIMEOUT} 秒）..."
READY=0
WAITED=0
while [ "${WAITED}" -lt "${WAIT_TIMEOUT}" ]; do
  if port_open; then
    main_pid="$(systemctl show -p MainPID etcd 2>/dev/null | cut -d= -f2 || true)"
    if [ -n "${main_pid}" ] && [ "${main_pid}" != "0" ] && kill -0 "${main_pid}" 2>/dev/null; then
      READY=1
      break
    fi
  fi
  sleep 1
  WAITED=$((WAITED + 1))
done

if [ "${READY}" -ne 1 ]; then
  echo "[ERROR] etcd 在 ${WAIT_TIMEOUT} 秒内未启动/未监听 ${CLIENT_PORT}，请排查：" >&2
  systemctl status etcd --no-pager -l 2>&1 | tail -n 30 || true
  echo "[ERROR] journalctl -u etcd -n 50 --no-pager：" >&2
  journalctl -u etcd -n 50 --no-pager 2>&1 || true
  echo "[ERROR] 日志文件：${LOG_FILE}" >&2
  exit 1
fi
info "本机 etcd 进程已运行并监听 ${CLIENT_PORT}（集群需至少 2/3 节点启动后才能选出 leader，systemd 状态届时转为 active）"

# ---------- 9. 可选：等待整个集群健康收敛 ----------
if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  info "等待 3 节点集群健康收敛（最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CLUSTER_OK=0
  WAITED=0
  while [ "${WAITED}" -lt "${WAIT_CLUSTER_TIMEOUT}" ]; do
    if "${INSTALL_BIN}/etcdctl" --endpoints="${CLUSTER_ENDPOINTS}" endpoint health --cluster >/dev/null 2>&1; then
      CLUSTER_OK=1
      break
    fi
    sleep 2
    WAITED=$((WAITED + 2))
  done
  [ "${CLUSTER_OK}" -eq 1 ] || error "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未收敛；请确认其余节点已安装并启动，再执行 ${SCRIPT_DIR}/verify.sh"
  info "集群健康收敛完成"
fi

ETCD_VERSION_OUT="$("${INSTALL_BIN}/etcd" --version 2>&1 | head -n 1 || true)"

# ---------- 10. 安装结果汇总 ----------
echo "=============================================================="
info "etcd ${ETCD_TAG} 裸机二进制集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
info "版本：${ETCD_VERSION_OUT}"
info "配置：${CONF_FILE}（name=${NODE_NAME}，data-dir=${DATA_DIR}，log=${LOG_FILE}）"
info "客户端：listen http://0.0.0.0:${CLIENT_PORT}，advertise http://${NODE_IP}:${CLIENT_PORT}"
info "对等端：listen http://0.0.0.0:${PEER_PORT}，advertise http://${NODE_IP}:${PEER_PORT}"
info "初始集群：${INITIAL_CLUSTER}（token=${ETCD_CLUSTER_TOKEN}）"
info "服务管理：systemctl status|start|stop|restart etcd（已设置开机自启）"
info "日志查看：journalctl -u etcd -f   或   tail -f ${LOG_FILE}"
info "后续步骤："
info "  1) 在其余节点执行相同安装命令（ETCD_CLUSTER_NODES 三个节点保持一致）；"
info "  2) 三台都启动后，在任意节点执行：bash ${SCRIPT_DIR}/verify.sh"
info "  3) 统一入口也可从任意节点执行：./manage.sh cluster-binary verify"
info "防火墙放行（仅内网节点互信）："
echo "       CentOS: firewall-cmd --permanent --add-port=2379/tcp --add-rich-rule='rule family=\"ipv4\" source address=\"<节点网段>\" port port=2380 protocol=tcp accept' && firewall-cmd --reload"
echo "       Ubuntu: ufw allow 2379/tcp; ufw allow from <节点网段> to any port 2380 proto tcp"
warn "当前为无认证、明文的 HTTP 模式，仅适用于内网/测试环境；生产环境必须配置 TLS 证书与 RBAC 认证"
echo "=============================================================="