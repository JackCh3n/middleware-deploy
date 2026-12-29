#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 裸机二进制 3 节点 KRaft 集群 —— 单节点安装脚本
# （CentOS/RHEL 7/8/9、Kylin V10、Ubuntu 20.04/22.04 双分支兼容）
#
# 版本：默认 Kafka 4.4.0（KRaft 模式，无 ZooKeeper；3 节点 combined 角色 + 静态 voters）
# 运行依赖：Java 17+（推荐 21/25）；系统无 Java 或版本 < 17 时自动安装 Temurin JDK 21
# 流程：解析/校验 KAFKA_CLUSTER_NODES 并识别本机节点 → 系统/依赖检查 → 定位或下载 Kafka
#       tarball 并校验 SHA256 → 检查/安装 Java → 停止旧服务并检查端口 → 安装 /opt/kafka
#       → 创建 kafka 用户与目录 → 生成 kafka.env / server.properties / cluster.env
#       → 首次 format（三节点使用同一 cluster id，已有数据跳过）→ 安装 systemd 服务并启动
#
# 用法（在三台机器上分别执行，KAFKA_CLUSTER_NODES 三台保持一致）：
#   第 1 台（自动生成 cluster id，并打印出来）：
#     sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
#          bash install-kafka-node.sh
#   第 2/3 台（使用第 1 台生成的同一个 KAFKA_CLUSTER_ID）：
#     sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
#          KAFKA_CLUSTER_ID="<第 1 台输出的 cluster id>" \
#          bash install-kafka-node.sh
#
# 本机节点识别：
#   - 默认按本机 IP 自动匹配 KAFKA_CLUSTER_NODES 中的节点；
#   - 多网卡/匹配不唯一时可用 KAFKA_NODE_NAME=kafka1 显式指定（脚本仍会校验该 IP 属于本机，
#     特殊场景可设置 KAFKA_SKIP_IP_CHECK=1 跳过本机 IP 校验）；
#   - 重复执行且未传 KAFKA_CLUSTER_NODES 时，会尝试读取 /etc/kafka/cluster.env 中上次保存的值。
#
# 支持的环境变量：
#   KAFKA_CLUSTER_NODES=kafka1=IP1,kafka2=IP2,kafka3=IP3  必填，恰好 3 个节点，name=IPv4
#   KAFKA_CLUSTER_ID=<id>        KRaft cluster id；三节点必须一致。首台不传则自动生成并打印，
#                                已有数据时优先沿用 /var/lib/kafka/data/meta.properties
#   KAFKA_NODE_NAME=kafka1       指定本机节点名（默认按本机 IP 自动匹配）
#   KAFKA_VER=4.4.0              目标版本（也接受 v4.4.0）
#   KAFKA_SCALA_VER=2.13         Kafka 二进制包 Scala 版本（默认 2.13）
#   KAFKA_ARCH=<uname -m>        目标机器架构（选择 Temurin JDK 包；Kafka tgz 与架构无关）
#   KAFKA_TARBALL=/path/x.tgz    指定本地 Kafka 压缩包（跳过本地查找与下载）
#   KAFKA_DOWNLOAD_URL=https://... 覆盖 Kafka 下载地址
#   KAFKA_HEAP_OPTS="-Xms512m -Xmx512m" Kafka JVM 堆参数
#   KAFKA_SHA256=<64位hex>       覆盖 Kafka 压缩包 SHA256
#   KAFKA_SKIP_CHECKSUM=1        跳过 Kafka SHA256 校验
#   JAVA_HOME=/path/jdk          指定优先使用的 Java（要求 >= 17）
#   JAVA_TARBALL=/path/jdk.tar.gz 指定本地 JDK 压缩包
#   JAVA_DOWNLOAD_URL=https://... 覆盖 Temurin JDK 下载地址
#   JAVA_SHA256=<64位hex>        覆盖 JDK 压缩包 SHA256（Temurin x64/aarch64 已内置校验值）
#   JAVA_SKIP_CHECKSUM=1         跳过 JDK SHA256 校验
#   WAIT_TIMEOUT=90              等待本机 Kafka 服务启动超时（秒）
#   WAIT_CLUSTER_TIMEOUT=0       等待整个集群（3 voter + leader）收敛超时（秒）；
#                                0=不等待（默认，便于三台逐台部署；三台都完成后执行 verify.sh）
# =============================================================================
set -euo pipefail

# ------------------------------ 常量与路径 -----------------------------------
KAFKA_VER="${KAFKA_VER:-4.4.0}"
KAFKA_SCALA_VER="${KAFKA_SCALA_VER:-2.13}"
KAFKA_ARCH="${KAFKA_ARCH:-$(uname -m)}"
KAFKA_CLUSTER_NODES="${KAFKA_CLUSTER_NODES:-}"
KAFKA_CLUSTER_ID="${KAFKA_CLUSTER_ID:-}"
KAFKA_NODE_NAME="${KAFKA_NODE_NAME:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"
SRC_ROOT="/usr/local/src"                           # 离线压缩包存放目录
INSTALL_DIR="/opt/kafka"                            # Kafka 安装目录
KAFKA_BIN="${INSTALL_DIR}/bin"                      # Kafka 脚本目录
CONF_DIR="/etc/kafka"                               # 配置目录
CONF_FILE="${CONF_DIR}/server.properties"           # 生成的 broker 配置
ENV_FILE="${CONF_DIR}/kafka.env"                    # systemd EnvironmentFile
CLUSTER_ENV_FILE="${CONF_DIR}/cluster.env"          # 本节点集群元数据（节点列表/cluster id）
CLUSTER_ID_FILE="${CONF_DIR}/cluster.id"            # KRaft cluster id 文件
DATA_ROOT="/var/lib/kafka"                          # 数据父目录
DATA_DIR="${DATA_ROOT}/data"                        # log.dirs 数据目录
LOG_DIR="/var/log/kafka"                            # 日志目录（LOG_DIR）
SERVICE_FILE="/etc/systemd/system/kafka.service"    # systemd 服务单元
JAVA_DIR="/opt/java/temurin-21"                     # 自动安装的 Temurin JDK 21 目录
JAVA_PROFILE_FILE="/etc/profile.d/kafka-java.sh"    # JDK 21 环境变量
JAVA_MIN_MAJOR=17                                   # Kafka 4.4 最低 Java 主版本
JAVA_TARGET_VERSION="21.0.13.1+2"                   # 自动安装的 Temurin JDK 版本
JAVA_X64_TARBALL="OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz"
JAVA_ARM64_TARBALL="OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz"
JAVA_X64_SHA256="bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e"
JAVA_ARM64_SHA256="8c72816a6b308842d5ed1f13e5826b69c567da4784f7238d7e800efa71fe54b1"
KAFKA_440_SHA256="5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d"
CLIENT_PORT="9092"
CONTROLLER_PORT="9093"
NODE_COUNT_REQUIRED=3
# -----------------------------------------------------------------------------

# 运行时状态变量
WORK_TMP=""
JAVA_HOME_TO_USE=""
DATA_MODE=""                                        # new / existing / nonempty
CLUSTER_ID_VALUE=""

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令；避免无 DNS 环境下 Java CLI 长时间卡住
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

# 定位脚本所在目录（查找同目录的 server.properties / kafka.service / 离线 tarball）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cleanup() {
  if [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ]; then
    rm -rf "${WORK_TMP}" || true
  fi
  return 0
}
trap cleanup EXIT

# 未显式传集群节点时，尝试读取上次安装保存的 /etc/kafka/cluster.env
load_saved_cluster_env() {
  [ -f "${CLUSTER_ENV_FILE}" ] || return 0
  local key val
  while IFS='=' read -r key val || [ -n "${key:-}" ]; do
    case "${key}" in
      ''|'#'*|' '*|$'\t'*) continue ;;
    esac
    val="${val%$'\r'}"
    val="${val#\'}"; val="${val%\'}"
    val="${val#\"}"; val="${val%\"}"
    case "${key}" in
      KAFKA_CLUSTER_NODES) [ -z "${KAFKA_CLUSTER_NODES}" ] && KAFKA_CLUSTER_NODES="${val}" ;;
      KAFKA_CLUSTER_ID)    [ -z "${KAFKA_CLUSTER_ID}" ] && KAFKA_CLUSTER_ID="${val}" ;;
      KAFKA_NODE_NAME)     [ -z "${KAFKA_NODE_NAME}" ] && KAFKA_NODE_NAME="${val}" ;;
    esac
  done < "${CLUSTER_ENV_FILE}"
  if [ -n "${KAFKA_CLUSTER_NODES}" ]; then
    info "已从 ${CLUSTER_ENV_FILE} 读取上次保存的集群节点配置（可用环境变量覆盖）"
  fi
}

# 确保本机主机名在 /etc/hosts 有映射：部分环境 DNS 会把主机名解析到 IPv6 link-local
# 或解析超时，导致 Kafka Java CLI（kafka-topics.sh 等）启动耗时十余秒甚至超时。
ensure_hostname_hosts() {
  local hn
  hn="$(hostname 2>/dev/null | tr -d '\r' || true)"
  [ -n "${hn}" ] || return 0
  if awk -v h="${hn}" '
    /^[[:space:]]*#/ { next }
    {
      for (i = 2; i <= NF; i++) {
        if ($i == h) { found = 1 }
      }
    }
    END { exit(found ? 0 : 1) }
  ' /etc/hosts 2>/dev/null; then
    return 0
  fi
  if [ -w /etc/hosts ]; then
    info "补充本机主机名映射到 /etc/hosts：127.0.0.1 ${hn}（避免 Kafka CLI Java DNS 解析超时）"
    printf '127.0.0.1 %s\n' "${hn}" >> /etc/hosts || warn "写入 /etc/hosts 失败，如 Kafka CLI 启动缓慢请手工添加：127.0.0.1 ${hn}"
  else
    warn "/etc/hosts 不可写，如 Kafka CLI 启动缓慢请手工添加：127.0.0.1 ${hn}"
  fi
}

# 校验 root、模板、版本、集群节点参数
# ---------- 0. 前置检查：root、模板、版本、集群节点参数 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/server.properties" ] || error "未找到模板文件：${SCRIPT_DIR}/server.properties"
[ -f "${SCRIPT_DIR}/kafka.service" ]     || error "未找到模板文件：${SCRIPT_DIR}/kafka.service"

load_saved_cluster_env

# 版本号规范化：允许 KAFKA_VER=v4.4.0 或 4.4.0，统一去掉 v 前缀
KAFKA_VER="${KAFKA_VER#v}"
if ! printf '%s' "${KAFKA_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
  error "KAFKA_VER 格式无效：${KAFKA_VER}（示例：4.4.0）"
fi
if ! printf '%s' "${KAFKA_SCALA_VER}" | grep -Eq '^[0-9]+\.[0-9]+$'; then
  error "KAFKA_SCALA_VER 格式无效：${KAFKA_SCALA_VER}（示例：2.13）"
fi
if [ -z "${KAFKA_HEAP_OPTS:-}" ]; then
  KAFKA_HEAP_OPTS="-Xms512m -Xmx512m"
fi
if [ -n "${KAFKA_CLUSTER_ID}" ] && ! printf '%s' "${KAFKA_CLUSTER_ID}" | grep -Eq '^[A-Za-z0-9_-]{16,}$'; then
  error "KAFKA_CLUSTER_ID 格式无效：${KAFKA_CLUSTER_ID}（应为 kafka-storage.sh random-uuid 生成的字符串，如 5L6g3nShT-eMCtK--X86sw）"
fi

[ -n "${KAFKA_CLUSTER_NODES}" ] || error "缺少 KAFKA_CLUSTER_NODES，示例：KAFKA_CLUSTER_NODES=\"kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13\" bash $0"

CLUSTER_NAMES=()
CLUSTER_IPS=()
CLUSTER_IDS=()

parse_cluster_nodes() {
  local item name ip id i
  local -a items=()
  local raw="${KAFKA_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq "${NODE_COUNT_REQUIRED}" ] \
    || error "KAFKA_CLUSTER_NODES 需包含恰好 ${NODE_COUNT_REQUIRED} 个节点（name=IPv4），当前：${KAFKA_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || error "KAFKA_CLUSTER_NODES 存在空节点：${KAFKA_CLUSTER_NODES}"
    case "${item}" in
      *=*) ;;
      *) error "节点格式错误：${item}（应为 name=IPv4，例如 kafka1=192.168.10.11）" ;;
    esac
    name="${item%%=*}"
    ip="${item#*=}"
    printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || error "节点名非法：${name}"
    is_ipv4 "${ip}" || error "节点 ${name} 的 IP 非法：${ip}"
    [ "${ip}" != "127.0.0.1" ] || error "节点 ${name} 不能使用 127.0.0.1，请填写节点间可达 IP"
    id="$(printf '%s' "${name}" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)$/\1/p')"
    [ -n "${id}" ] || error "节点名需以数字结尾用于 node.id（例如 kafka1 / kafka2 / kafka3），当前：${name}"
    [ "${id}" -ge 1 ] || error "节点 ${name} 解析出的 node.id 非法：${id}"
    for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
      [ "${CLUSTER_NAMES[$i]}" != "${name}" ] || error "节点名重复：${name}"
      [ "${CLUSTER_IPS[$i]}" != "${ip}" ] || error "节点 IP 重复：${ip}"
      [ "${CLUSTER_IDS[$i]}" != "${id}" ] || error "node.id 重复（${id}）：${CLUSTER_NAMES[$i]} 与 ${name}"
    done
    CLUSTER_NAMES+=("${name}")
    CLUSTER_IPS+=("${ip}")
    CLUSTER_IDS+=("${id}")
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
local_ip_present() {
  printf '%s\n' "${LOCAL_IPS}" | grep -Fxq -- "$1"
}

NODE_INDEX=-1
if [ -n "${KAFKA_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${KAFKA_NODE_NAME}" ]; then
      NODE_INDEX="${i}"
      break
    fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || error "KAFKA_NODE_NAME=${KAFKA_NODE_NAME} 不在 KAFKA_CLUSTER_NODES 中：${KAFKA_CLUSTER_NODES}"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    if local_ip_present "${CLUSTER_IPS[$i]}"; then
      MATCHED+=("${i}")
    fi
  done
  if [ "${#MATCHED[@]}" -ne 1 ]; then
    error "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 KAFKA_NODE_NAME=kafka1 后重试"
  fi
  NODE_INDEX="${MATCHED[0]}"
fi

NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"
NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
NODE_ID="${CLUSTER_IDS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${KAFKA_SKIP_IP_CHECK:-0}" = "1" ]; then
    warn "已通过 KAFKA_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    error "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表（$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')）；请检查网卡/IP 或设置 KAFKA_SKIP_IP_CHECK=1"
  fi
fi

# 防误用：三台都只执行首台命令且未传 KAFKA_CLUSTER_ID 时，各节点会各自生成不同的 cluster id，
# 无法组成同一个 KRaft 集群。非首节点首次初始化必须显式复用首节点的 cluster id。
if [ -z "${KAFKA_CLUSTER_ID}" ] && [ "${NODE_INDEX}" -ne 0 ] \
   && [ ! -f "${DATA_DIR}/meta.properties" ] && [ ! -s "${CLUSTER_ID_FILE}" ]; then
  error "节点 ${NODE_NAME} 首次初始化必须传入与首节点一致的 KAFKA_CLUSTER_ID（否则三节点会各自生成不同 cluster id 无法组网）。请先在 ${CLUSTER_NAMES[0]}（${CLUSTER_IPS[0]}）执行安装或生成 cluster id，读取其 ${CLUSTER_ID_FILE} 后以 KAFKA_CLUSTER_ID=<cluster-id> 重试"
fi

VOTERS=""
BOOTSTRAP_SERVERS=""
for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
  [ -n "${VOTERS}" ] && VOTERS+=","
  VOTERS+="${CLUSTER_IDS[$i]}@${CLUSTER_IPS[$i]}:${CONTROLLER_PORT}"
  [ -n "${BOOTSTRAP_SERVERS}" ] && BOOTSTRAP_SERVERS+=","
  BOOTSTRAP_SERVERS+="${CLUSTER_IPS[$i]}:${CLIENT_PORT}"
done

info "本机节点：${NODE_NAME}（node.id=${NODE_ID}，IP=${NODE_IP}）"
info "静态 voters：${VOTERS}"
info "Bootstrap：${BOOTSTRAP_SERVERS}"

KAFKA_PKG="kafka_${KAFKA_SCALA_VER}-${KAFKA_VER}"
TARBALL_NAME="${KAFKA_PKG}.tgz"
DOWNLOAD_URL="${KAFKA_DOWNLOAD_URL:-https://downloads.apache.org/kafka/${KAFKA_VER}/${TARBALL_NAME}}"

info "开始安装 Apache Kafka ${KAFKA_VER} 裸机二进制集群节点（目标架构：${KAFKA_ARCH}）..."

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
  for c in tar sed grep sha256sum useradd groupadd gzip find; do
    if ! command -v "${c}" >/dev/null 2>&1; then
      missing+=("${c}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/grep/sha256sum/useradd/groupadd/gzip/find）"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip coreutils findutils grep shadow-utils)
  else
    pkg_list=(tar gzip coreutils findutils grep passwd)
  fi
  if ! install_packages "${pkg_list[@]}"; then
    warn "${PKG_MGR} 安装依赖失败（离线环境且缺少 ${missing[*]}）"
  fi
  for c in "${missing[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || error "缺少必要命令：${c}，请先手动安装对应软件包后重试"
  done
}
ensure_base_tools
ensure_hostname_hosts

ensure_download_tools() {
  if command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; then
    return 0
  fi
  install_packages curl ca-certificates || true
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    error "未找到 curl/wget，无法下载安装包。请离线下载后放到 ${SRC_ROOT}/ 或本脚本同目录 ${SCRIPT_DIR}/ 后重试"
  fi
}

download_file() {  # $1=URL $2=目标文件 $3=说明
  local url="$1" dest="$2" label="$3"
  mkdir -p "$(dirname "${dest}")"
  info "开始下载${label}：${url}"
  if command -v curl >/dev/null 2>&1; then
    if ! curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "${dest}.part" "${url}"; then
      rm -f "${dest}.part"
      return 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -O "${dest}.part" --tries=3 --timeout=20 "${url}"; then
      rm -f "${dest}.part"
      return 1
    fi
  else
    return 1
  fi
  if ! mv -f "${dest}.part" "${dest}"; then
    rm -f "${dest}.part"
    return 1
  fi
  return 0
}

# ---------- 2. 定位本地 Kafka tarball（优先离线），否则下载 ----------
expected_kafka_sha256() {
  if [ -n "${KAFKA_SHA256:-}" ]; then
    printf '%s' "${KAFKA_SHA256}" | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  case "${KAFKA_VER}" in
    4.4.0) printf '%s' "${KAFKA_440_SHA256}" ;;
    *)     printf '%s' "" ;;
  esac
}

verify_tarball() {  # $1=文件 $2=期望 sha256 $3=是否跳过(0/1) $4=名称
  local file="$1" expected="$2" skip="$3" label="$4" actual
  if ! tar -tzf "${file}" >/dev/null 2>&1; then
    error "${label}完整性校验失败（tar 无法读取，可能下载不完整）：${file}"
  fi
  if [ "${skip}" = "1" ]; then
    warn "已通过环境变量跳过 ${label} SHA256 校验（仅完成压缩包完整性检查）"
    return 0
  fi
  expected="$(printf '%s' "${expected}" | tr '[:upper:]' '[:lower:]')"
  if [ -z "${expected}" ]; then
    warn "${label}未内置当前版本/架构的 SHA256，已通过压缩包完整性检查；如需强校验可设置对应的 SHA256 环境变量"
    return 0
  fi
  if ! command -v sha256sum >/dev/null 2>&1; then
    warn "未找到 sha256sum，跳过 ${label} SHA256 校验"
    return 0
  fi
  actual="$(sha256sum "${file}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "${actual}" != "${expected}" ]; then
    error "${label} SHA256 校验失败！期望 ${expected}，实际 ${actual}；文件可能损坏或被篡改：${file}"
  fi
  info "${label} SHA256 校验通过：${actual}"
}

TARBALL=""
if [ -n "${KAFKA_TARBALL:-}" ]; then
  [ -f "${KAFKA_TARBALL}" ] || error "KAFKA_TARBALL 指定的文件不存在：${KAFKA_TARBALL}"
  TARBALL="${KAFKA_TARBALL}"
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
  ensure_download_tools
  TARBALL="${SRC_ROOT}/${TARBALL_NAME}"
  if ! download_file "${DOWNLOAD_URL}" "${TARBALL}" " Kafka 安装包"; then
    error "Kafka 下载失败：${DOWNLOAD_URL}
       官方下载页：https://kafka.apache.org/downloads
       离线安装请手动下载 ${TARBALL_NAME}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重新执行；
       也可通过 KAFKA_TARBALL=/path/to/${TARBALL_NAME} 显式指定，或设置 KAFKA_DOWNLOAD_URL 指向内网镜像。"
  fi
  info "下载完成：${TARBALL}"
fi

verify_tarball "${TARBALL}" "$(expected_kafka_sha256)" "${KAFKA_SKIP_CHECKSUM:-0}" "Kafka 安装包"

WORK_TMP="$(mktemp -d)"
info "创建临时工作目录：${WORK_TMP}"

# ---------- 3. Java 检查 / 自动安装 Temurin JDK 21 ----------
java_major_version() {  # $1=java 可执行文件路径，输出主版本号
  local java_bin="$1" ver
  ver="$("${java_bin}" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n 1 || true)"
  [ -n "${ver}" ] || return 0
  case "${ver}" in
    1.*)
      printf '%s' "${ver#1.}" | cut -d. -f1
      ;;
    *)
      printf '%s' "${ver}" | cut -d. -f1 | cut -d- -f1 | cut -d+ -f1
      ;;
  esac
}

find_java_home_from_bin() {  # $1=java 可执行文件路径
  local bin="$1" real
  real="$(readlink -f "${bin}" 2>/dev/null || true)"
  [ -n "${real}" ] || real="${bin}"
  case "${real}" in
    */bin/*) printf '%s' "$(dirname "$(dirname "${real}")")" ;;
    *)       printf '%s' "/usr" ;;
  esac
}

SYSTEM_JAVA_HOME=""
SYSTEM_JAVA_MAJOR=""
SYSTEM_JAVA_SOURCE=""

try_java_candidate() {  # $1=java 路径 $2=JAVA_HOME $3=来源说明
  local bin="$1" home="$2" source_label="$3" major
  [ -x "${bin}" ] || return 1
  major="$(java_major_version "${bin}")"
  printf '%s' "${major}" | grep -Eq '^[0-9]+$' || return 1
  [ "${major}" -ge "${JAVA_MIN_MAJOR}" ] || return 1
  SYSTEM_JAVA_HOME="${home}"
  SYSTEM_JAVA_MAJOR="${major}"
  SYSTEM_JAVA_SOURCE="${source_label}"
  return 0
}

detect_usable_java() {
  local java_path="" major="" home=""

  # 1) 显式 JAVA_HOME
  if [ -n "${JAVA_HOME:-}" ] && [ -x "${JAVA_HOME}/bin/java" ]; then
    if try_java_candidate "${JAVA_HOME}/bin/java" "${JAVA_HOME}" "JAVA_HOME 指定的 Java"; then
      return 0
    fi
    warn "JAVA_HOME 指向的 Java 版本低于 ${JAVA_MIN_MAJOR} 或无法识别：${JAVA_HOME}"
  fi

  # 2) 系统 PATH 中的 java
  if command -v java >/dev/null 2>&1; then
    java_path="$(command -v java)"
    major="$(java_major_version "${java_path}")"
    if printf '%s' "${major}" | grep -Eq '^[0-9]+$' && [ "${major}" -ge "${JAVA_MIN_MAJOR}" ]; then
      home="$(find_java_home_from_bin "${java_path}")"
      SYSTEM_JAVA_HOME="${home}"
      SYSTEM_JAVA_MAJOR="${major}"
      SYSTEM_JAVA_SOURCE="系统 java（${java_path}）"
      return 0
    fi
    info "系统 java 版本为 ${major:-未知}（Kafka 4.4 要求 Java ${JAVA_MIN_MAJOR}+，将安装 Temurin JDK 21）"
  fi

  # 3) 之前由安装脚本安装的 Temurin JDK 21（避免重复安装时依赖离线包）
  if [ -x "${JAVA_DIR}/bin/java" ]; then
    if try_java_candidate "${JAVA_DIR}/bin/java" "${JAVA_DIR}" "已安装的 ${JAVA_DIR}"; then
      return 0
    fi
  fi

  return 1
}

write_java_profile() {
  local tmp="${JAVA_PROFILE_FILE}.tmp.$$"
  {
    printf '%s\n' '# Kafka 4.4 运行所需 JDK 21（由 install-kafka-node.sh 生成）'
    printf '%s\n' 'export JAVA_HOME=/opt/java/temurin-21'
    printf '%s\n' 'export PATH="$JAVA_HOME/bin:$PATH"'
  } > "${tmp}"
  chown root:root "${tmp}"
  chmod 0644 "${tmp}"
  mv -f "${tmp}" "${JAVA_PROFILE_FILE}"
}

expected_java_sha256() {  # $1=jdk_arch（x64 / aarch64 / 空） $2=JDK 压缩包路径
  local arch="${1:-}" jdk_file="${2:-}"
  if [ -n "${JAVA_SHA256:-}" ]; then
    printf '%s' "${JAVA_SHA256}" | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  # 仅对内置的 Temurin 官方包使用内置 SHA256；Tencent Kona 等其它发行版包不套用该值
  if [ "${arch}" = "x64" ] && [ -n "${jdk_file}" ] && [ "$(basename "${jdk_file}")" = "${JAVA_X64_TARBALL}" ]; then
    printf '%s' "${JAVA_X64_SHA256}"
    return 0
  fi
  if [ "${arch}" = "aarch64" ] && [ -n "${jdk_file}" ] && [ "$(basename "${jdk_file}")" = "${JAVA_ARM64_TARBALL}" ]; then
    printf '%s' "${JAVA_ARM64_SHA256}"
    return 0
  fi
  printf '%s' ""
}

install_temurin_jdk() {
  local jdk_arch="" jdk_tarball_name="" jdk_url="" jdk_tarball="" candidate=""
  local java_extract_dir="${WORK_TMP}/java" java_bin_found="" jdk_src_dir=""

  case "${KAFKA_ARCH}" in
    x86_64|amd64)  jdk_arch="x64" ;;
    aarch64|arm64) jdk_arch="aarch64" ;;
    *)             jdk_arch="" ;;
  esac
  case "${jdk_arch}" in
    x64)     jdk_tarball_name="${JAVA_X64_TARBALL}" ;;
    aarch64) jdk_tarball_name="${JAVA_ARM64_TARBALL}" ;;
    *)       jdk_tarball_name="" ;;
  esac

  # 优先使用显式 JAVA_TARBALL；否则在脚本同目录、/usr/local/src 搜索（支持通配符）
  if [ -n "${JAVA_TARBALL:-}" ]; then
    [ -f "${JAVA_TARBALL}" ] || error "JAVA_TARBALL 指定的文件不存在：${JAVA_TARBALL}"
    jdk_tarball="${JAVA_TARBALL}"
    info "使用指定的本地 JDK 安装包：${jdk_tarball}"
  else
    for candidate in "${SCRIPT_DIR}"/OpenJDK21U-jdk_*linux_hotspot*.tar.gz \
                     "${SCRIPT_DIR}"/TencentKona*.tar.gz \
                     "${SRC_ROOT}"/OpenJDK21U-jdk_*linux_hotspot*.tar.gz \
                     "${SRC_ROOT}"/TencentKona*.tar.gz; do
      [ -f "${candidate}" ] || continue
      case "${candidate}" in
        *"${jdk_arch:-__NONE__}"*|*"${KAFKA_ARCH}"*)
          jdk_tarball="${candidate}"
          break
          ;;
        *)
          if [ -z "${jdk_tarball}" ]; then
            jdk_tarball="${candidate}"
          fi
          ;;
      esac
    done
    if [ -n "${jdk_tarball}" ]; then
      info "发现本地 JDK 安装包，跳过下载：${jdk_tarball}"
    fi
  fi

  if [ -z "${jdk_tarball}" ]; then
    if [ -z "${jdk_tarball_name}" ]; then
      error "当前架构（${KAFKA_ARCH}）无内置 Temurin JDK 包名，请安装 Java ${JAVA_MIN_MAJOR}+ 或通过 JAVA_TARBALL 指定 JDK 压缩包"
    fi
    jdk_url="${JAVA_DOWNLOAD_URL:-https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/${jdk_tarball_name}}"
    ensure_download_tools
    jdk_tarball="${SRC_ROOT}/${jdk_tarball_name}"
    if ! download_file "${jdk_url}" "${jdk_tarball}" " Temurin JDK 安装包"; then
      error "Temurin JDK 下载失败：${jdk_url}
       官方下载页：https://adoptium.net/temurin/releases/?version=21（可按版本/OS/架构筛选）
       离线安装请手动下载 ${jdk_tarball_name}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重新执行；
       也可通过 JAVA_TARBALL=/path/to/${jdk_tarball_name} 或 JAVA_DOWNLOAD_URL 指定本地/内网地址。"
    fi
    info "下载完成：${jdk_tarball}"
  fi

  # 根据文件名推断架构（当用户显式指定任意 JDK 包时也尽量校验内置 SHA）
  if [ -z "${jdk_arch}" ]; then
    case "$(basename "${jdk_tarball}")" in
      *x64*|*x86_64*) jdk_arch="x64" ;;
      *aarch64*|*arm64*) jdk_arch="aarch64" ;;
      *) jdk_arch="" ;;
    esac
  fi
  verify_tarball "${jdk_tarball}" "$(expected_java_sha256 "${jdk_arch}" "${jdk_tarball}")" "${JAVA_SKIP_CHECKSUM:-0}" "JDK 安装包"

  info "解压 JDK 到临时目录..."
  mkdir -p "${java_extract_dir}"
  tar --no-same-owner -xzf "${jdk_tarball}" -C "${java_extract_dir}" || error "JDK 解压失败：${jdk_tarball}"
  java_bin_found="$(find "${java_extract_dir}" -maxdepth 4 -type f -path '*/bin/java' | head -n 1 || true)"
  [ -n "${java_bin_found}" ] || error "JDK 解压后未找到 bin/java，请检查安装包：${jdk_tarball}"
  jdk_src_dir="$(cd "$(dirname "$(dirname "${java_bin_found}")")" && pwd)"

  info "安装 JDK 到 ${JAVA_DIR}..."
  install -d -m 0755 /opt/java
  rm -rf "${JAVA_DIR}"
  if ! mv "${jdk_src_dir}" "${JAVA_DIR}"; then
    cp -a "${jdk_src_dir}" "${JAVA_DIR}" || error "复制 JDK 到 ${JAVA_DIR} 失败"
  fi
  chown -R root:root "${JAVA_DIR}"
  chmod -R u+rwX,go+rX "${JAVA_DIR}"

  [ -x "${JAVA_DIR}/bin/java" ] || error "JDK 安装后未找到 ${JAVA_DIR}/bin/java"
  info "JDK 安装完成：$("${JAVA_DIR}/bin/java" -version 2>&1 | head -n 1 || true)"
}

# 若 /etc/kafka/kafka.env 已有 JAVA_HOME（重复执行场景），优先尝试复用
if [ -z "${JAVA_HOME:-}" ] && [ -f "${ENV_FILE}" ]; then
  saved_java_home="$(sed -n 's/^JAVA_HOME=//p' "${ENV_FILE}" 2>/dev/null | head -n 1 | sed 's/^"//; s/"$//' | tr -d '\r' || true)"
  if [ -n "${saved_java_home}" ] && [ -x "${saved_java_home}/bin/java" ]; then
    JAVA_HOME="${saved_java_home}"
  fi
fi

if detect_usable_java; then
  JAVA_HOME_TO_USE="${SYSTEM_JAVA_HOME}"
  info "使用 ${SYSTEM_JAVA_SOURCE}（Java ${SYSTEM_JAVA_MAJOR}，JAVA_HOME=${JAVA_HOME_TO_USE}）"
else
  info "未检测到可用的 Java ${JAVA_MIN_MAJOR}+，自动安装 Temurin JDK ${JAVA_TARGET_VERSION}..."
  install_temurin_jdk
  JAVA_HOME_TO_USE="${JAVA_DIR}"
fi

if [ "${JAVA_HOME_TO_USE}" = "${JAVA_DIR}" ]; then
  write_java_profile
  info "已写入 JDK 21 环境变量文件：${JAVA_PROFILE_FILE}"
fi
export JAVA_HOME="${JAVA_HOME_TO_USE}"
export PATH="${JAVA_HOME}/bin:${PATH}"
info "Kafka 运行使用 JAVA_HOME=${JAVA_HOME}"

# ---------- 4. 停止旧服务并检查端口 ----------
if systemctl is-active --quiet kafka 2>/dev/null; then
  info "检测到 kafka 服务正在运行，先停止以安全替换二进制与配置..."
  systemctl stop kafka || error "停止已有 kafka 服务失败"
fi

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
check_port_free "${CONTROLLER_PORT}"

# ---------- 5. 解压 Kafka 并安装到 /opt/kafka（保留数据目录） ----------
info "解压 Kafka 安装包到临时目录..."
KAFKA_EXTRACT_DIR="${WORK_TMP}/kafka"
mkdir -p "${KAFKA_EXTRACT_DIR}"
tar --no-same-owner -xzf "${TARBALL}" -C "${KAFKA_EXTRACT_DIR}" || error "解压失败：${TARBALL}"

KAFKA_START_FOUND="$(find "${KAFKA_EXTRACT_DIR}" -maxdepth 4 -type f -name kafka-server-start.sh | head -n 1 || true)"
[ -n "${KAFKA_START_FOUND}" ] || error "解压后未找到 kafka-server-start.sh，请检查安装包：${TARBALL}"
KAFKA_SRC_DIR="$(cd "$(dirname "${KAFKA_START_FOUND}")/.." && pwd)"
for bin in kafka-server-start.sh kafka-storage.sh kafka-metadata-quorum.sh kafka-cluster.sh \
           kafka-topics.sh kafka-console-producer.sh kafka-console-consumer.sh; do
  [ -f "${KAFKA_SRC_DIR}/bin/${bin}" ] || error "安装包中缺少必要脚本：bin/${bin}"
done

info "安装 Kafka 到 ${INSTALL_DIR}（替换旧二进制，保留 ${DATA_DIR} 数据）..."
rm -rf "${INSTALL_DIR}"
install -d -m 0755 "${INSTALL_DIR}"
cp -a "${KAFKA_SRC_DIR}/." "${INSTALL_DIR}/" || error "复制 Kafka 到 ${INSTALL_DIR} 失败"
chown -R root:root "${INSTALL_DIR}"

# ---------- 6. 创建无登录系统用户 kafka 与目录 ----------
if ! getent group kafka >/dev/null 2>&1; then
  info "创建系统用户组 kafka..."
  groupadd --system kafka || error "创建用户组 kafka 失败"
fi
if id -u kafka >/dev/null 2>&1; then
  info "系统用户 kafka 已存在，跳过创建"
else
  info "创建无登录系统用户 kafka..."
  NOLOGIN_BIN="$(command -v nologin || true)"
  [ -n "${NOLOGIN_BIN}" ] || NOLOGIN_BIN="/sbin/nologin"
  useradd --system --no-create-home --shell "${NOLOGIN_BIN}" --gid kafka kafka \
    || error "创建系统用户 kafka 失败"
fi

info "创建目录：${CONF_DIR}（0750 root:kafka）、${DATA_DIR}（0750 kafka:kafka）、${LOG_DIR}（0750 kafka:kafka）..."
install -d -m 0755 "${DATA_ROOT}"
chown root:root "${DATA_ROOT}"
install -d -m 0750 "${CONF_DIR}"
chown root:kafka "${CONF_DIR}"
install -d -m 0750 "${DATA_DIR}"
chown -R kafka:kafka "${DATA_DIR}"
chmod 0750 "${DATA_DIR}"
install -d -m 0750 "${LOG_DIR}"
chown -R kafka:kafka "${LOG_DIR}"
chmod 0750 "${LOG_DIR}"

if [ -f "${DATA_DIR}/meta.properties" ]; then
  warn "检测到已有 Kafka 数据（${DATA_DIR}/meta.properties），将保留现有数据，不会重新 format；如需重新初始化请先清空 ${DATA_DIR}"
elif [ -n "$(find "${DATA_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  warn "检测到 ${DATA_DIR} 非空但缺少 meta.properties，脚本将跳过 format 以免覆盖疑似已有数据"
fi

# ---------- 7. 生成 /etc/kafka/kafka.env ----------
info "生成环境变量文件：${ENV_FILE}"
ENV_TMP="${ENV_FILE}.tmp.$$"
{
  printf '%s\n' '# Kafka 运行环境变量（由 install-kafka-node.sh 生成，供 systemd EnvironmentFile 读取）'
  printf 'JAVA_HOME=%s\n' "${JAVA_HOME_TO_USE}"
  printf 'KAFKA_HEAP_OPTS="%s"\n' "${KAFKA_HEAP_OPTS}"
  printf 'LOG_DIR=%s\n' "${LOG_DIR}"
} > "${ENV_TMP}"
chown root:kafka "${ENV_TMP}"
chmod 0640 "${ENV_TMP}"
mv -f "${ENV_TMP}" "${ENV_FILE}"

# ---------- 8. 生成 /etc/kafka/server.properties（静态 voters 集群配置） ----------
info "生成配置文件：${CONF_FILE}"
CONF_TMP="${CONF_FILE}.tmp.$$"
sed \
  -e "s|__NODE_ID__|${NODE_ID}|g" \
  -e "s|__NODE_IP__|${NODE_IP}|g" \
  -e "s|__VOTERS__|${VOTERS}|g" \
  "${SCRIPT_DIR}/server.properties" > "${CONF_TMP}"
if grep -q '__NODE_ID__\|__NODE_IP__\|__VOTERS__' "${CONF_TMP}"; then
  rm -f "${CONF_TMP}"
  error "配置模板占位符替换失败：${CONF_TMP} 仍包含占位符"
fi
chown root:kafka "${CONF_TMP}"
chmod 0640 "${CONF_TMP}"
mv -f "${CONF_TMP}" "${CONF_FILE}"

# ---------- 9. 确定 cluster id、写入 cluster.env 并首次 format ----------
write_cluster_id_file() {
  local id="$1" tmp="${CLUSTER_ID_FILE}.tmp.$$"
  printf '%s\n' "${id}" > "${tmp}"
  chown root:kafka "${tmp}"
  chmod 0640 "${tmp}"
  mv -f "${tmp}" "${CLUSTER_ID_FILE}"
}

write_cluster_env_file() {
  local tmp="${CLUSTER_ENV_FILE}.tmp.$$"
  {
    printf '%s\n' '# Kafka 裸机二进制集群节点元数据（由 install-kafka-node.sh 生成）'
    printf 'KAFKA_CLUSTER_NODES=%s\n' "${KAFKA_CLUSTER_NODES// /}"
    printf 'KAFKA_CLUSTER_ID=%s\n' "${CLUSTER_ID_VALUE}"
    printf 'KAFKA_NODE_NAME=%s\n' "${NODE_NAME}"
    printf 'KAFKA_NODE_ID=%s\n' "${NODE_ID}"
    printf 'KAFKA_NODE_IP=%s\n' "${NODE_IP}"
  } > "${tmp}"
  chown root:kafka "${tmp}"
  chmod 0640 "${tmp}"
  mv -f "${tmp}" "${CLUSTER_ENV_FILE}"
}

if [ -f "${DATA_DIR}/meta.properties" ]; then
  DATA_MODE="existing"
  info "检测到已格式化的数据目录（${DATA_DIR}/meta.properties），跳过 kafka-storage.sh format"
  EXISTING_CLUSTER_ID="$(sed -n 's/^cluster\.id=//p' "${DATA_DIR}/meta.properties" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
  if [ -n "${EXISTING_CLUSTER_ID}" ]; then
    if [ -n "${KAFKA_CLUSTER_ID}" ] && [ "${KAFKA_CLUSTER_ID}" != "${EXISTING_CLUSTER_ID}" ]; then
      warn "传入的 KAFKA_CLUSTER_ID（${KAFKA_CLUSTER_ID}）与数据目录中的 cluster.id（${EXISTING_CLUSTER_ID}）不一致，按已有数据沿用 ${EXISTING_CLUSTER_ID}"
    fi
    CLUSTER_ID_VALUE="${EXISTING_CLUSTER_ID}"
    write_cluster_id_file "${CLUSTER_ID_VALUE}"
  elif [ -n "${KAFKA_CLUSTER_ID}" ]; then
    CLUSTER_ID_VALUE="${KAFKA_CLUSTER_ID}"
    write_cluster_id_file "${CLUSTER_ID_VALUE}"
  else
    error "数据目录存在 meta.properties 但无法解析 cluster.id，且未传入 KAFKA_CLUSTER_ID，请检查 ${DATA_DIR}/meta.properties"
  fi
elif [ -n "$(find "${DATA_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  DATA_MODE="nonempty"
  warn "数据目录 ${DATA_DIR} 非空但缺少 meta.properties，为避免破坏已有数据，跳过自动 format"
  warn "如确认该目录可清空，请执行：systemctl stop kafka && rm -rf ${DATA_DIR}/* && rm -f ${CLUSTER_ID_FILE}，再重新运行本脚本"
  if [ -n "${KAFKA_CLUSTER_ID}" ]; then
    CLUSTER_ID_VALUE="${KAFKA_CLUSTER_ID}"
    write_cluster_id_file "${CLUSTER_ID_VALUE}"
  elif [ -f "${CLUSTER_ID_FILE}" ]; then
    CLUSTER_ID_VALUE="$(tr -d '[:space:]' < "${CLUSTER_ID_FILE}" || true)"
  fi
else
  DATA_MODE="new"
  if [ -n "${KAFKA_CLUSTER_ID}" ]; then
    CLUSTER_ID_VALUE="${KAFKA_CLUSTER_ID}"
    info "使用传入的 cluster id：${CLUSTER_ID_VALUE}"
  elif [ -f "${CLUSTER_ID_FILE}" ] && [ -s "${CLUSTER_ID_FILE}" ]; then
    CLUSTER_ID_VALUE="$(tr -d '[:space:]' < "${CLUSTER_ID_FILE}" || true)"
    info "沿用已保存的 cluster id：${CLUSTER_ID_VALUE}"
  else
    info "首次初始化：生成 KRaft cluster id..."
    CLUSTER_ID_VALUE="$(run_timeout 30 "${KAFKA_BIN}/kafka-storage.sh" random-uuid 2>/dev/null | tr -d '\r\n' || true)"
    if ! printf '%s' "${CLUSTER_ID_VALUE}" | grep -Eq '^[A-Za-z0-9_-]{16,}$'; then
      error "生成 cluster id 失败（输出：${CLUSTER_ID_VALUE:-空}）"
    fi
    info "已生成 cluster id：${CLUSTER_ID_VALUE}"
    warn "其余节点必须使用同一个 KAFKA_CLUSTER_ID=${CLUSTER_ID_VALUE}（可将本机 ${CLUSTER_ID_FILE} 内容传给另外两台）"
  fi
  if ! printf '%s' "${CLUSTER_ID_VALUE}" | grep -Eq '^[A-Za-z0-9_-]{16,}$'; then
    error "cluster id 格式无效：${CLUSTER_ID_VALUE:-空}（请传入 kafka-storage.sh random-uuid 生成的字符串）"
  fi
  write_cluster_id_file "${CLUSTER_ID_VALUE}"
  info "集群 ID：${CLUSTER_ID_VALUE}（已保存到 ${CLUSTER_ID_FILE}）"
  info "首次格式化：kafka-storage.sh format -t ${CLUSTER_ID_VALUE} -c ${CONF_FILE}"
  if ! run_timeout 60 "${KAFKA_BIN}/kafka-storage.sh" format -t "${CLUSTER_ID_VALUE}" -c "${CONF_FILE}"; then
    error "Kafka 存储格式化失败，请检查配置 ${CONF_FILE} 与数据目录 ${DATA_DIR}"
  fi
  # format 由 root 执行，统一将数据目录归还 kafka 用户
  chown -R kafka:kafka "${DATA_DIR}"
  chmod 0750 "${DATA_DIR}"
  info "KRaft 元数据格式化完成（数据目录：${DATA_DIR}）"
fi

write_cluster_env_file

# ---------- 10. 安装 systemd 服务并启动 ----------
info "部署 systemd 服务：${SERVICE_FILE}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/kafka.service" "${SERVICE_FILE}"
systemctl daemon-reload
systemctl enable kafka
info "启动 Kafka 服务..."
systemctl restart kafka || error "systemctl restart kafka 失败，请查看：journalctl -u kafka -n 100 --no-pager"

port_open() {
  (exec 3<>"/dev/tcp/127.0.0.1/${CLIENT_PORT}") 2>/dev/null
}

info "等待本机 Kafka 服务稳定运行（最多 ${WAIT_TIMEOUT} 秒）..."
READY=0
WAITED=0
STABLE=0
while [ "${WAITED}" -lt "${WAIT_TIMEOUT}" ]; do
  if systemctl is-active --quiet kafka 2>/dev/null; then
    main_pid="$(systemctl show -p MainPID kafka 2>/dev/null | cut -d= -f2 || true)"
    if [ -n "${main_pid}" ] && [ "${main_pid}" != "0" ] && kill -0 "${main_pid}" 2>/dev/null; then
      STABLE=$((STABLE + 1))
    else
      STABLE=0
    fi
  else
    STABLE=0
  fi
  if [ "${STABLE}" -ge 5 ]; then
    READY=1
    break
  fi
  sleep 1
  WAITED=$((WAITED + 1))
done

if [ "${READY}" -ne 1 ]; then
  echo "[ERROR] Kafka 在 ${WAIT_TIMEOUT} 秒内未稳定运行，请排查以下信息：" >&2
  systemctl status kafka --no-pager -l 2>&1 | tail -n 30 || true
  echo "[ERROR] journalctl -u kafka -n 50 --no-pager：" >&2
  journalctl -u kafka -n 50 --no-pager 2>&1 || true
  echo "[ERROR] 日志目录：${LOG_DIR}；数据目录：${DATA_DIR}" >&2
  exit 1
fi
if port_open; then
  info "本机 kafka 进程已稳定运行并监听 ${CLIENT_PORT}"
else
  warn "本机 kafka 进程已稳定运行，但 ${CLIENT_PORT} 尚未监听（3 节点静态 voters 为多数派模式，需至少 2/3 节点启动并选出 leader 后才对外可用）"
fi

# ---------- 11. 可选：等待整个集群健康收敛 ----------
if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  info "等待 Kafka 集群就绪（3 voter + leader，最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CLUSTER_OK=0
  WAITED=0
  while [ "${WAITED}" -lt "${WAIT_CLUSTER_TIMEOUT}" ]; do
    qout="$(run_timeout 15 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${BOOTSTRAP_SERVERS}" describe --status 2>/dev/null || true)"
    leader="$(printf '%s\n' "${qout}" | sed -n 's/^[[:space:]]*LeaderId:[[:space:]]*\([0-9][0-9]*\).*$/\1/p' | head -n 1)"
    voters_count="$(printf '%s\n' "${qout}" | grep -m 1 'CurrentVoters:' | grep -oE '"id"[[:space:]]*:[[:space:]]*[0-9]+' | wc -l | tr -d '[:space:]' || true)"
    if [ -n "${leader}" ] && [ "${voters_count:-0}" -eq "${NODE_COUNT_REQUIRED}" ]; then
      CLUSTER_OK=1
      break
    fi
    sleep 2
    WAITED=$((WAITED + 2))
  done
  [ "${CLUSTER_OK}" -eq 1 ] || error "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未收敛（需至少 2/3 节点运行并完成 controller 选举）；请确认其余节点已安装并启动，再执行 ${SCRIPT_DIR}/verify.sh"
  info "Kafka 集群 metadata quorum 已收敛（leader=${leader}，voters=${voters_count}）"
fi

# ---------- 12. 安装结果汇总 ----------
case "${DATA_MODE}" in
  new)      INIT_DESC="首次 format（静态 voters 集群，新建数据目录）" ;;
  existing) INIT_DESC="沿用已有数据目录（已有 meta.properties，未重复 format）" ;;
  *)        INIT_DESC="数据目录非空但缺少 meta.properties，已跳过 format（请人工检查）" ;;
esac

echo "=============================================================="
info "Apache Kafka ${KAFKA_VER} 裸机二进制集群节点安装完成：${NODE_NAME}（node.id=${NODE_ID}，${NODE_IP}）"
info "初始化方式：${INIT_DESC}"
info "集群 ID：${CLUSTER_ID_VALUE:-未知}（文件：${CLUSTER_ID_FILE}）"
info "配置：${CONF_FILE}（voters=${VOTERS}，listeners=${CLIENT_PORT}/${CONTROLLER_PORT}）"
info "环境：${ENV_FILE}（JAVA_HOME=${JAVA_HOME_TO_USE}，KAFKA_HEAP_OPTS=${KAFKA_HEAP_OPTS}，LOG_DIR=${LOG_DIR}）"
info "集群元数据：${CLUSTER_ENV_FILE}"
info "监听：PLAINTEXT 0.0.0.0:${CLIENT_PORT}，advertise ${NODE_IP}:${CLIENT_PORT}；CONTROLLER 0.0.0.0:${CONTROLLER_PORT}，advertise ${NODE_IP}:${CONTROLLER_PORT}"
info "服务管理：systemctl status|start|stop|restart kafka（已设置开机自启）"
info "日志查看：journalctl -u kafka -f   或   ls ${LOG_DIR}"
info "后续步骤："
if [ "${DATA_MODE}" = "new" ]; then
  info "  1) 在其余节点使用同一 KAFKA_CLUSTER_ID 和 KAFKA_CLUSTER_NODES 执行安装脚本："
  echo "       sudo KAFKA_CLUSTER_NODES='${KAFKA_CLUSTER_NODES// /}' KAFKA_CLUSTER_ID='${CLUSTER_ID_VALUE}' bash ${SCRIPT_DIR}/install-kafka-node.sh"
fi
info "  2) 三台都启动后，在任意节点执行：bash ${SCRIPT_DIR}/verify.sh"
info "  3) 统一入口也可从任意节点执行：./manage.sh cluster-binary verify"
info "防火墙放行（仅内网节点互信）："
echo "       CentOS: firewall-cmd --permanent --add-rich-rule='rule family=\"ipv4\" source address=\"<节点网段>\" port port=9092 protocol=tcp accept' --add-rich-rule='rule family=\"ipv4\" source address=\"<节点网段>\" port port=9093 protocol=tcp accept' && firewall-cmd --reload"
echo "       Ubuntu: ufw allow from <节点网段> to any port 9092 proto tcp; ufw allow from <节点网段> to any port 9093 proto tcp"
warn "当前为 PLAINTEXT 明文、无认证、无 ACL 模式，仅适用于内网/测试环境；生产必须启用 SASL/TLS 与 ACL 并限制端口来源"
echo "=============================================================="