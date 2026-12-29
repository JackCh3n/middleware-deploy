#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 裸机二进制三节点集群 —— 单节点安装脚本
# 兼容：CentOS/RHEL 7/8/9、银河麒麟 V10（yum 分支）、Ubuntu 20.04/22.04
# 架构：自动识别 x86_64 / aarch64（官方下载页：https://www.elastic.co/downloads/elasticsearch ）
#
# 用法（三台机器分别执行，ES_CLUSTER_NODES 三台保持一致）：
#   sudo ES_CLUSTER_NODES="es1=192.168.10.11,es2=192.168.10.12,es3=192.168.10.13" \
#        bash install-es-node.sh
#
# 支持的环境变量：
#   ES_CLUSTER_NODES=es1=IP1,es2=IP2,es3=IP3  必填，恰好 3 个节点
#   ES_NODE_NAME=es1              显式指定本机节点（默认按本机 IP 自动匹配）
#   ES_CLUSTER_NAME=middleware-es-cluster 集群名（三台一致）
#   ES_VER=9.6.0                  目标版本（也接受 v9.6.0）
#   ES_TARBALL=/path/x.tar.gz     指定本地安装包（最高优先级）
#   ELASTICSEARCH_TARBALL=/path/x.tar.gz 指定本地安装包别名
#   ELASTICSEARCH_DOWNLOAD_URL=https://... 覆盖下载地址
#   ELASTICSEARCH_SHA512=<128位hex> 覆盖 SHA512
#   ELASTICSEARCH_SKIP_CHECKSUM=1 跳过 SHA512 校验
#   ES_HEAP_OPTS="-Xms512m -Xmx512m" JVM 堆参数
#   ES_DATA_DIR=/var/lib/elasticsearch / ES_LOG_DIR=/var/log/elasticsearch
#   ES_HTTP_PORT=9200 / ES_TRANSPORT_PORT=9300
#   WAIT_TIMEOUT=120              等待本机 HTTP 就绪超时（秒）
#   WAIT_CLUSTER_TIMEOUT=0        等待 3 节点集群收敛超时（秒，0=不等待）
# =============================================================================
set -euo pipefail

ES_VER="${ES_VER:-9.6.0}"
ES_CLUSTER_NODES="${ES_CLUSTER_NODES:-}"
ES_NODE_NAME="${ES_NODE_NAME:-}"
ES_CLUSTER_NAME="${ES_CLUSTER_NAME:-middleware-es-cluster}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"
MAX_MAP_COUNT="262144"
MAX_MAP_COUNT_FILE="/etc/sysctl.d/99-elasticsearch.conf"
SRC_ROOT="/usr/local/src"
INSTALL_DIR="/opt/elasticsearch"
CONF_DIR="/etc/elasticsearch"
CONF_FILE="${CONF_DIR}/elasticsearch.yml"
CLUSTER_ENV_FILE="${CONF_DIR}/cluster.env"
SERVICE_FILE="/etc/systemd/system/elasticsearch.service"
ES_HTTP_PORT="${ES_HTTP_PORT:-9200}"
ES_TRANSPORT_PORT="${ES_TRANSPORT_PORT:-9300}"
ES_DATA_DIR="${ES_DATA_DIR:-/var/lib/elasticsearch}"
ES_LOG_DIR="${ES_LOG_DIR:-/var/log/elasticsearch}"
if [ -z "${ES_HEAP_OPTS:-}" ]; then
  ES_HEAP_OPTS="-Xms512m -Xmx512m"
fi
ES_960_SHA512_X86_64="7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e"
ES_960_SHA512_AARCH64="bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd"

WORK_TMP=""
cleanup() {
  [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ] && rm -rf "${WORK_TMP}" || true
}
trap cleanup EXIT

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}
json_status() { printf '%s' "$1" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1; }
json_number_field() { printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/elasticsearch.yml" ] || error "未找到模板：${SCRIPT_DIR}/elasticsearch.yml"
[ -f "${SCRIPT_DIR}/elasticsearch.service" ] || error "未找到模板：${SCRIPT_DIR}/elasticsearch.service"
[ -n "${ES_CLUSTER_NODES}" ] || error "缺少 ES_CLUSTER_NODES，示例：ES_CLUSTER_NODES=\"es1=192.168.10.11,es2=192.168.10.12,es3=192.168.10.13\" bash $0"

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${ES_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || error "ES_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${ES_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || error "ES_CLUSTER_NODES 存在空节点"
    case "${item}" in *=*) ;; *) error "节点格式错误：${item}（应为 name=IPv4）" ;; esac
    name="${item%%=*}"; ip="${item#*=}"
    printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || error "节点名非法：${name}"
    is_ipv4 "${ip}" || error "节点 ${name} 的 IP 非法：${ip}"
    [ "${ip}" != "127.0.0.1" ] || error "节点 ${name} 不能使用 127.0.0.1"
    for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
      [ "${CLUSTER_NAMES[$i]}" != "${name}" ] || error "节点名重复：${name}"
      [ "${CLUSTER_IPS[$i]}" != "${ip}" ] || error "节点 IP 重复：${ip}"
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
if [ -n "${ES_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${ES_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || error "ES_NODE_NAME=${ES_NODE_NAME} 不在 ES_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("${i}")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || error "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 ES_NODE_NAME=es1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"
NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${ES_SKIP_IP_CHECK:-0}" = "1" ]; then
    warn "已通过 ES_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    error "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi

SEED_ITEMS=""; MASTER_ITEMS=""
for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
  [ -n "${SEED_ITEMS}" ] && { SEED_ITEMS+=", "; MASTER_ITEMS+=", "; }
  SEED_ITEMS+="\"${CLUSTER_IPS[$i]}:${ES_TRANSPORT_PORT}\""
  MASTER_ITEMS+="\"${CLUSTER_NAMES[$i]}\""
done
ES_SEED_HOSTS="[${SEED_ITEMS}]"
ES_INITIAL_MASTERS="[${MASTER_ITEMS}]"

info "本机节点：${NODE_NAME}（${NODE_IP}）"
info "集群节点：${ES_CLUSTER_NODES}；cluster.name=${ES_CLUSTER_NAME}"

ES_VER="${ES_VER#v}"
printf '%s' "${ES_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$' || error "ES_VER 格式无效：${ES_VER}"
printf '%s' "${ES_CLUSTER_NAME}" | grep -Eq '^[A-Za-z0-9._-]+$' || error "ES_CLUSTER_NAME 仅支持字母/数字/._-"
case "$(uname -m)" in
  x86_64|amd64)  ES_ARCH="x86_64" ;;
  aarch64|arm64) ES_ARCH="aarch64" ;;
  *) error "不支持的 CPU 架构：$(uname -m)（仅支持 x86_64 / aarch64）" ;;
esac
TARBALL_NAME="elasticsearch-${ES_VER}-linux-${ES_ARCH}.tar.gz"
DOWNLOAD_URL="${ELASTICSEARCH_DOWNLOAD_URL:-https://artifacts.elastic.co/downloads/elasticsearch/${TARBALL_NAME}}"
info "开始安装 Elasticsearch ${ES_VER} 裸机集群节点（架构：${ES_ARCH}）..."

# ---------- 1. 操作系统识别与依赖检查 ----------
[ -r /etc/os-release ] || error "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"; OS_VER="${VERSION_ID:-}"
info "检测到操作系统：${OS_ID} ${OS_VER}"
PKG_MGR=""
case "${OS_ID}" in
  ubuntu)
    case "${OS_VER}" in 20.04|22.04) PKG_MGR="apt-get" ;; *) error "仅支持 Ubuntu 20.04/22.04，当前版本：${OS_VER:-未知}" ;; esac ;;
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in 7|8|9) PKG_MGR="yum" ;; *) error "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;; esac ;;
  kylin)
    KYLIN_MAJOR="${OS_VER#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    case "${KYLIN_MAJOR}" in 10) PKG_MGR="yum" ;; *) error "仅支持 Kylin V10，当前版本：${OS_VER:-未知}" ;; esac ;;
  *)
    error "不支持的操作系统：${OS_ID:-未知}（仅支持 ubuntu / centos|rhel|rocky|almalinux|ol / kylin V10）" ;;
esac
command -v systemctl >/dev/null 2>&1 || error "未找到 systemctl，要求 systemd 环境"
[ -d /run/systemd/system ] || error "当前环境未以 systemd 运行（PID 1 不是 systemd）"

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
  for c in tar sed grep sha512sum useradd groupadd find gzip curl install mktemp; do
    command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/grep/sha512sum/useradd/groupadd/gzip/find/curl）"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip sed coreutils findutils grep shadow-utils curl)
  else
    pkg_list=(tar gzip sed coreutils findutils grep passwd curl ca-certificates)
  fi
  install_packages "${pkg_list[@]}" || warn "${PKG_MGR} 安装依赖失败（离线环境且缺少 ${missing[*]}）"
  for c in "${missing[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || error "缺少必要命令：${c}，请手动安装后重试"
  done
}
ensure_base_tools

# ---------- 2. vm.max_map_count ----------
ensure_max_map_count() {
  local current
  current="$(sysctl -n vm.max_map_count 2>/dev/null || cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -ge "${MAX_MAP_COUNT}" ]; then
    info "vm.max_map_count=${current}（>= ${MAX_MAP_COUNT}）检查通过"
    return 0
  fi
  info "vm.max_map_count=${current} 低于 ${MAX_MAP_COUNT}，设置并持久化到 ${MAX_MAP_COUNT_FILE}..."
  sysctl -w "vm.max_map_count=${MAX_MAP_COUNT}" >/dev/null 2>&1 || error "无法设置 vm.max_map_count（当前 ${current}）"
  mkdir -p /etc/sysctl.d || error "无法创建 /etc/sysctl.d"
  printf 'vm.max_map_count=%s\n' "${MAX_MAP_COUNT}" > "${MAX_MAP_COUNT_FILE}" || error "无法写入 ${MAX_MAP_COUNT_FILE}"
  chmod 0644 "${MAX_MAP_COUNT_FILE}" 2>/dev/null || true
  current="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
  [ "${current}" -ge "${MAX_MAP_COUNT}" ] || error "vm.max_map_count 设置后仍为 ${current}"
  info "vm.max_map_count 已设置为 ${MAX_MAP_COUNT}"
}
ensure_max_map_count

# ---------- 3. 安装包定位与校验 ----------
expected_sha512() {
  if [ -n "${ELASTICSEARCH_SHA512:-}" ]; then
    printf '%s' "${ELASTICSEARCH_SHA512}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
    return 0
  fi
  case "${ES_VER}:${ES_ARCH}" in
    9.6.0:x86_64)  printf '%s' "${ES_960_SHA512_X86_64}" ;;
    9.6.0:aarch64) printf '%s' "${ES_960_SHA512_AARCH64}" ;;
    *)             ;;
  esac
}
download_file() {
  local url="$1" dest="$2" tmp="${2}.part"
  rm -f "${tmp}"
  if command -v curl >/dev/null 2>&1; then
    curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 -o "${tmp}" "${url}" || { rm -f "${tmp}"; return 1; }
  elif command -v wget >/dev/null 2>&1; then
    wget -O "${tmp}" --tries=3 --timeout=20 "${url}" || { rm -f "${tmp}"; return 1; }
  else
    return 1
  fi
  mv -f "${tmp}" "${dest}"
}
verify_tarball() {
  local file="$1" expected actual
  tar -tzf "${file}" >/dev/null 2>&1 || error "安装包完整性校验失败（tar 无法读取）：${file}"
  if [ "${ELASTICSEARCH_SKIP_CHECKSUM:-0}" = "1" ]; then
    warn "已通过 ELASTICSEARCH_SKIP_CHECKSUM=1 跳过 SHA512 校验"
    return 0
  fi
  expected="$(expected_sha512)"
  if [ -z "${expected}" ]; then
    warn "当前版本/架构（${ES_VER}/${ES_ARCH}）未内置 SHA512，已通过压缩包完整性检查；如需强校验可设置 ELASTICSEARCH_SHA512"
    return 0
  fi
  actual="$(sha512sum "${file}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  [ "${actual}" = "${expected}" ] || error "SHA512 校验失败！期望 ${expected}，实际 ${actual}：${file}"
  info "SHA512 校验通过：${actual}"
}

TARBALL=""
if [ -n "${ELASTICSEARCH_TARBALL:-}" ]; then
  [ -f "${ELASTICSEARCH_TARBALL}" ] || error "ELASTICSEARCH_TARBALL 指定的文件不存在：${ELASTICSEARCH_TARBALL}"
  TARBALL="${ELASTICSEARCH_TARBALL}"
elif [ -n "${ES_TARBALL:-}" ]; then
  [ -f "${ES_TARBALL}" ] || error "ES_TARBALL 指定的文件不存在：${ES_TARBALL}"
  TARBALL="${ES_TARBALL}"
else
  for candidate in "${SCRIPT_DIR}/${TARBALL_NAME}" "${SRC_ROOT}/${TARBALL_NAME}"; do
    if [ -f "${candidate}" ]; then TARBALL="${candidate}"; break; fi
  done
fi
if [ -z "${TARBALL}" ]; then
  mkdir -p "${SRC_ROOT}"
  TARBALL="${SRC_ROOT}/${TARBALL_NAME}"
  info "未发现本地安装包，开始下载：${DOWNLOAD_URL}"
  download_file "${DOWNLOAD_URL}" "${TARBALL}" || error "Elasticsearch 安装包下载失败：${DOWNLOAD_URL}
       官方下载页：https://www.elastic.co/downloads/elasticsearch（选择 Linux ${ES_ARCH} 包）
       离线安装请手动下载 ${TARBALL_NAME}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重试；
       也可通过 ELASTICSEARCH_TARBALL=/path/to/${TARBALL_NAME} 指定。"
fi
info "使用安装包：${TARBALL}"
verify_tarball "${TARBALL}"

# ---------- 4. 解压 ----------
WORK_TMP="$(mktemp -d)"
EXTRACT_DIR="${WORK_TMP}/elasticsearch"
mkdir -p "${EXTRACT_DIR}"
TAR_LOG="${WORK_TMP}/tar.stderr.log"
info "解压 Elasticsearch 安装包到临时目录..."
TAR_RC=0
tar --no-same-owner -xzf "${TARBALL}" -C "${EXTRACT_DIR}" 2>"${TAR_LOG}" || TAR_RC=$?
if [ "${TAR_RC}" -ne 0 ]; then
  tail -n 30 "${TAR_LOG}" >&2 || true
  error "解压失败（tar 退出码 ${TAR_RC}）：${TARBALL}"
fi
ES_BIN_FOUND="$(find "${EXTRACT_DIR}" -maxdepth 4 -type f -path '*/bin/elasticsearch' | head -n 1 || true)"
[ -n "${ES_BIN_FOUND}" ] || error "解压后未找到 bin/elasticsearch，请检查安装包：${TARBALL}"
ES_SRC_DIR="$(cd "$(dirname "${ES_BIN_FOUND}")/.." && pwd)"
for need in bin/elasticsearch config/jvm.options config/log4j2.properties; do
  [ -e "${ES_SRC_DIR}/${need}" ] || error "安装包缺少必要文件：${need}"
done

# ---------- 5. 停止旧服务并检查端口 ----------
if systemctl is-active --quiet elasticsearch 2>/dev/null; then
  info "检测到 elasticsearch 服务正在运行，先停止以替换二进制与配置..."
  systemctl stop elasticsearch || error "停止已有 elasticsearch 服务失败"
fi
check_port_free() {
  local port="$1" listeners=""
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -lnt 2>/dev/null | awk '{print $4}' || true)"
  elif command -v netstat >/dev/null 2>&1; then
    listeners="$(netstat -lnt 2>/dev/null | awk '{print $4}' || true)"
  fi
  if [ -n "${listeners}" ] && printf '%s\n' "${listeners}" | grep -Eq "[:.]${port}$"; then
    error "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）"
  fi
}
check_port_free "${ES_HTTP_PORT}"
check_port_free "${ES_TRANSPORT_PORT}"

# ---------- 6. 用户与目录 ----------
if ! getent group elasticsearch >/dev/null 2>&1; then
  info "创建系统用户组 elasticsearch..."
  groupadd --system elasticsearch || error "创建用户组 elasticsearch 失败"
fi
if id -u elasticsearch >/dev/null 2>&1; then
  info "系统用户 elasticsearch 已存在，跳过创建"
else
  info "创建无登录系统用户 elasticsearch..."
  NOLOGIN_BIN="$(command -v nologin || true)"; [ -n "${NOLOGIN_BIN}" ] || NOLOGIN_BIN="/sbin/nologin"
  useradd --system --no-create-home --shell "${NOLOGIN_BIN}" --gid elasticsearch elasticsearch \
    || error "创建系统用户 elasticsearch 失败"
fi
mkdir -p "${ES_DATA_DIR}" "${ES_LOG_DIR}"
chown -R elasticsearch:elasticsearch "${ES_DATA_DIR}" "${ES_LOG_DIR}"
chmod 0750 "${ES_DATA_DIR}" "${ES_LOG_DIR}"
if [ -n "$(find "${ES_DATA_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  warn "数据目录 ${ES_DATA_DIR} 已有内容，将保留现有数据（重复安装不会清空数据）"
fi

# ---------- 7. 安装二进制 ----------
info "安装 Elasticsearch 到 ${INSTALL_DIR}（替换旧二进制，保留 ${ES_DATA_DIR} 数据）..."
rm -rf "${INSTALL_DIR}"
install -d -m 0755 "${INSTALL_DIR}"
cp -a "${ES_SRC_DIR}/." "${INSTALL_DIR}/" || error "复制 Elasticsearch 到 ${INSTALL_DIR} 失败"
chown -R root:root "${INSTALL_DIR}"
chmod -R u+rwX,go+rX "${INSTALL_DIR}"
[ -x "${INSTALL_DIR}/bin/elasticsearch" ] || error "安装后未找到 ${INSTALL_DIR}/bin/elasticsearch"

# ---------- 8. 配置 ----------
install -d -m 0750 -o root -g elasticsearch "${CONF_DIR}"
if [ -f "${CONF_FILE}" ]; then
  cp -a "${CONF_FILE}" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)" || true
fi
cp -a "${INSTALL_DIR}/config/." "${CONF_DIR}/" || error "复制 config 模板到 ${CONF_DIR} 失败"
[ -f "${CONF_DIR}/jvm.options" ] || error "配置目录缺少 jvm.options"
[ -f "${CONF_DIR}/log4j2.properties" ] || error "配置目录缺少 log4j2.properties"
install -d -m 0750 -o root -g elasticsearch "${CONF_DIR}/jvm.options.d"

info "生成集群配置：${CONF_FILE}..."
YML_TMP="${CONF_FILE}.tmp.$$"
sed -e "s|__CLUSTER_NAME__|${ES_CLUSTER_NAME}|g" \
    -e "s|__NODE_NAME__|${NODE_NAME}|g" \
    -e "s|__NODE_IP__|${NODE_IP}|g" \
    -e "s|__HTTP_PORT__|${ES_HTTP_PORT}|g" \
    -e "s|__TRANSPORT_PORT__|${ES_TRANSPORT_PORT}|g" \
    -e "s|__SEED_HOSTS__|${ES_SEED_HOSTS}|g" \
    -e "s|__INITIAL_MASTERS__|${ES_INITIAL_MASTERS}|g" \
    -e "s|__DATA_DIR__|${ES_DATA_DIR}|g" \
    -e "s|__LOG_DIR__|${ES_LOG_DIR}|g" \
    "${SCRIPT_DIR}/elasticsearch.yml" > "${YML_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${YML_TMP}"; then
  rm -f "${YML_TMP}"
  error "配置模板占位符替换失败：${CONF_FILE} 仍包含未替换占位符"
fi
chown root:elasticsearch "${YML_TMP}"
chmod 0640 "${YML_TMP}"
mv -f "${YML_TMP}" "${CONF_FILE}"

HEAP_FILE="${CONF_DIR}/jvm.options.d/heap.options"
HEAP_TMP="${HEAP_FILE}.tmp.$$"
{
  printf '%s\n' '# Elasticsearch JVM 堆配置（由 install-es-node.sh 生成）'
  for opt in ${ES_HEAP_OPTS}; do printf '%s\n' "${opt}"; done
} > "${HEAP_TMP}"
chown root:elasticsearch "${HEAP_TMP}"
chmod 0640 "${HEAP_TMP}"
mv -f "${HEAP_TMP}" "${HEAP_FILE}"

chown -R root:elasticsearch "${CONF_DIR}"
find "${CONF_DIR}" -type d -exec chmod 0750 {} +
find "${CONF_DIR}" -type f -exec chmod 0640 {} +
# 已存在的 keystore 需保持 elasticsearch 可写，便于后续 elasticsearch-keystore 维护
if [ -f "${CONF_DIR}/elasticsearch.keystore" ]; then
  chown elasticsearch:elasticsearch "${CONF_DIR}/elasticsearch.keystore"
  chmod 0660 "${CONF_DIR}/elasticsearch.keystore"
fi

if [ ! -f "${CONF_DIR}/elasticsearch.keystore" ]; then
  info "预创建 Elasticsearch keystore..."
  chmod 0770 "${CONF_DIR}"
  KEYSTORE_CREATED=0
  if command -v runuser >/dev/null 2>&1; then
    if runuser -u elasticsearch -- env ES_PATH_CONF="${CONF_DIR}" "${INSTALL_DIR}/bin/elasticsearch-keystore" create >/dev/null 2>&1; then
      KEYSTORE_CREATED=1
    fi
  elif command -v su >/dev/null 2>&1; then
    if su -s /bin/sh elasticsearch -c "ES_PATH_CONF='${CONF_DIR}' '${INSTALL_DIR}/bin/elasticsearch-keystore' create" >/dev/null 2>&1; then
      KEYSTORE_CREATED=1
    fi
  fi
  chmod 0750 "${CONF_DIR}"
  [ "${KEYSTORE_CREATED}" -eq 1 ] && [ -f "${CONF_DIR}/elasticsearch.keystore" ] \
    || error "预创建 elasticsearch.keystore 失败"
  chown elasticsearch:elasticsearch "${CONF_DIR}/elasticsearch.keystore"
  chmod 0660 "${CONF_DIR}/elasticsearch.keystore"
fi

# 保存本节点集群元数据（供 verify/manage 使用，不含密码）
ENV_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'ES_CLUSTER_NODES=%s\n' "${ES_CLUSTER_NODES}"
  printf 'ES_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'ES_NODE_IP=%s\n' "${NODE_IP}"
  printf 'ES_CLUSTER_NAME=%s\n' "${ES_CLUSTER_NAME}"
  printf 'ES_VER=%s\n' "${ES_VER}"
  printf 'ES_HTTP_PORT=%s\n' "${ES_HTTP_PORT}"
  printf 'ES_TRANSPORT_PORT=%s\n' "${ES_TRANSPORT_PORT}"
} > "${ENV_TMP}"
chown root:elasticsearch "${ENV_TMP}"
chmod 0640 "${ENV_TMP}"
mv -f "${ENV_TMP}" "${CLUSTER_ENV_FILE}"

# ---------- 9. 安装 systemd 服务并启动 ----------
info "部署 systemd 服务：${SERVICE_FILE}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/elasticsearch.service" "${SERVICE_FILE}"
systemctl daemon-reload
systemctl enable elasticsearch
info "启动 Elasticsearch 服务..."
if ! systemctl restart elasticsearch; then
  echo "[ERROR] systemctl restart elasticsearch 失败，最近日志：" >&2
  systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
  journalctl -u elasticsearch -n 50 --no-pager 2>&1 || true
  error "Elasticsearch 启动失败，请排查：journalctl -u elasticsearch -n 100 --no-pager"
fi

# ---------- 10. 等待本机 HTTP 就绪 ----------
PROBE_BASE="http://127.0.0.1:${ES_HTTP_PORT}"
info "等待本机 Elasticsearch HTTP 就绪（${PROBE_BASE}，最多 ${WAIT_TIMEOUT} 秒）..."
READY=0
WAIT_START="$(date +%s)"
while :; do
  if run_timeout 10 curl -fsS --noproxy '*' "${PROBE_BASE}/" >/dev/null 2>&1; then
    READY=1
    break
  fi
  if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_TIMEOUT}" ]; then
    break
  fi
  sleep 2
done
if [ "${READY}" -ne 1 ]; then
  echo "[ERROR] Elasticsearch 在 ${WAIT_TIMEOUT} 秒内未监听 ${ES_HTTP_PORT}，请排查：" >&2
  systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
  journalctl -u elasticsearch -n 50 --no-pager 2>&1 || true
  error "请检查 vm.max_map_count=$(sysctl -n vm.max_map_count 2>/dev/null || echo 未知)、配置 ${CONF_FILE}、数据目录权限与日志 ${ES_LOG_DIR}"
fi
info "本机 HTTP 已就绪（集群需三台节点启动并选主后才会变为 green/yellow）"

# ---------- 11. 可选等待集群收敛 ----------
if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  info "等待 3 节点集群收敛（最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CLUSTER_OK=0
  WAIT_START="$(date +%s)"
  while :; do
    body="$(run_timeout 10 curl -fsS --noproxy '*' "${PROBE_BASE}/_cluster/health" 2>/dev/null || true)"
    status="$(json_status "${body}")"
    nodes="$(json_number_field "${body}" "number_of_nodes")"
    if [ "${nodes}" = "3" ] && { [ "${status}" = "green" ] || [ "${status}" = "yellow" ]; }; then
      CLUSTER_OK=1
      break
    fi
    if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_CLUSTER_TIMEOUT}" ]; then break; fi
    sleep 2
  done
  [ "${CLUSTER_OK}" -eq 1 ] || error "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未收敛为 3 节点；请确认其余节点已安装，再执行 verify.sh"
  info "集群收敛完成（3 节点）"
fi

# ---------- 12. 汇总 ----------
echo "=============================================================="
info "Elasticsearch ${ES_VER} 集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
info "配置：${CONF_FILE}（cluster.name=${ES_CLUSTER_NAME}，node.name=${NODE_NAME}）"
info "节点列表：${ES_CLUSTER_NODES}"
info "seed_hosts：${ES_SEED_HOSTS}"
info "安装目录：${INSTALL_DIR}（自带 JDK，无需系统 Java）"
info "数据目录：${ES_DATA_DIR}；日志目录：${ES_LOG_DIR}"
info "监听：HTTP 0.0.0.0:${ES_HTTP_PORT}（publish ${NODE_IP}），transport ${ES_TRANSPORT_PORT}"
info "服务管理：systemctl status|start|stop|restart elasticsearch（已设置开机自启）"
info "后续步骤："
info "  1) 在其余两台节点执行相同安装命令（ES_CLUSTER_NODES 三台保持一致）；"
info "  2) 三台都启动后，在任意节点执行：bash ${SCRIPT_DIR}/verify.sh"
info "防火墙放行（仅内网）："
echo "       CentOS/Kylin: firewall-cmd --permanent --add-port=${ES_HTTP_PORT}/tcp --add-rich-rule='rule family=\"ipv4\" source address=\"<节点网段>\" port port=${ES_TRANSPORT_PORT} protocol=tcp accept' && firewall-cmd --reload"
echo "       Ubuntu: ufw allow ${ES_HTTP_PORT}/tcp; ufw allow from <节点网段> to any port ${ES_TRANSPORT_PORT} proto tcp"
warn "当前为内网演练配置：xpack.security.enabled=false（无认证、明文 HTTP），仅适用于隔离内网/测试环境；"
warn "生产必须启用 Elasticsearch security（TLS + 强口令 + 用户/角色），并限制 ${ES_HTTP_PORT}/${ES_TRANSPORT_PORT} 访问来源"
echo "=============================================================="
