#!/usr/bin/env bash
# =============================================================================
# Kibana 9.6.0 裸机单机一键安装脚本（CentOS/RHEL 7/8/9、Kylin V10、Ubuntu 20.04/22.04/24.04）
#
# 版本：默认 Kibana 9.6.0（官方 tarball，自带 Node.js，无需系统 Node/Java）
# 流程：参数校验 → 系统/依赖检查 → 检查 Elasticsearch 可达 → 定位或下载 tarball
#       → SHA512/完整性校验 → 解压到临时目录 → 停止旧服务并检查端口
#       → 创建无登录系统用户 kibana → 安装到 /opt/kibana（保留 /var/lib/kibana 数据）
#       → 复制包内 config/ 到 /etc/kibana/ → 生成 kibana.yml（root:kibana 0750/0640）
#       → 创建数据目录 /var/lib/kibana（kibana:kibana 0750）
#       → 安装 systemd 服务并 enable + restart → 等待 /api/status overall available（最多 300s）
#       → 校验 ES 连通/版本/health → 输出汇总与安全提示
#
# 用法：
#   sudo bash install-kibana.sh
#   # 或统一入口：
#   sudo ../manage.sh single deploy
#
# 前提：必须能够访问同版本的 Elasticsearch 9.6.0（默认本机 http://127.0.0.1:9200）。
#   裸机 ES：elasticsearch/01-standalone/install-elasticsearch.sh（默认 0.0.0.0:9200）
#   Docker ES：elasticsearch/02-docker（默认宿主机 9200）；如使用其它 ES 地址/集群，
#   通过 KIBANA_ES_HOSTS="http://es1:9200,http://es2:9200" 指定。
#
# 离线安装（无外网环境）：
#   官方下载页：https://www.elastic.co/downloads/kibana（选择 Linux x86_64 / aarch64）
#   将 kibana-9.6.0-linux-x86_64.tar.gz 或 kibana-9.6.0-linux-aarch64.tar.gz 放到本脚本同目录
#   或 /usr/local/src/ 后执行，脚本优先使用本地包并跳过下载；也可用
#   KIBANA_TARBALL=/path/kibana-9.6.0-linux-x86_64.tar.gz 显式指定。
#
# 支持的环境变量：
#   KIBANA_VER=9.6.0                 目标版本（也接受 v9.6.0）
#   KIBANA_ARCH=<uname -m>           目标架构（x86_64 / aarch64；默认按 uname -m 归一化）
#   KIBANA_TARBALL=/path/x.tar.gz    指定本地安装包（最高优先级；KIBANA_TGZ 为兼容别名）
#   KIBANA_DOWNLOAD_URL=https://...  覆盖下载地址（例如内网镜像）
#   KIBANA_SHA512=<128位hex>         覆盖安装包 SHA512（9.6.0 x86_64/aarch64 已内置官方值）
#   KIBANA_SKIP_CHECKSUM=1           跳过 SHA512 校验（仍会做 tar 完整性检查）
#   KIBANA_SERVER_NAME=kibana        server.name
#   KIBANA_HOST=0.0.0.0              server.host（仅支持 IPv4/主机名）
#   KIBANA_PORT=5601                 server.port
#   KIBANA_ES_HOSTS=http://127.0.0.1:9200   Elasticsearch 地址（逗号分隔或 JSON 数组；别名 ELASTICSEARCH_HOSTS）
#   KIBANA_ES_USERNAME / KIBANA_ES_PASSWORD  可选：ES 启用安全认证时的认证账号/密码（需同时设置）
#   KIBANA_ES_CA_CERT=/path/ca.pem   可选：ES HTTPS 的 CA 证书路径（复制到 /etc/kibana/certs/es-ca.pem）
#   KIBANA_SECURITY_ENCRYPTION_KEY   可选：Kibana 会话加密密钥（至少 32 字符）
#   KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY  可选：加密保存对象密钥（至少 32 字符）
#   KIBANA_DATA_DIR=/var/lib/kibana  path.data 数据目录（绝对路径）
#   WAIT_TIMEOUT=300                 等待 /api/status overall available 超时（秒）
# =============================================================================
set -euo pipefail

# ------------------------------ 常量与路径 -----------------------------------
KIBANA_VER="${KIBANA_VER:-9.6.0}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-${KIBANA_WAIT_TIMEOUT:-300}}"
KIBANA_SERVER_NAME="${KIBANA_SERVER_NAME:-kibana}"
KIBANA_HOST="${KIBANA_HOST:-0.0.0.0}"
KIBANA_PORT="${KIBANA_PORT:-5601}"
KIBANA_DATA_DIR="${KIBANA_DATA_DIR:-/var/lib/kibana}"
KIBANA_ARCH_RAW="${KIBANA_ARCH:-$(uname -m)}"
KIBANA_ES_HOSTS_RAW="${KIBANA_ES_HOSTS:-${ELASTICSEARCH_HOSTS:-http://127.0.0.1:9200}}"
KIBANA_ES_USERNAME="${KIBANA_ES_USERNAME:-}"
KIBANA_ES_PASSWORD="${KIBANA_ES_PASSWORD:-}"
KIBANA_ES_CA_CERT="${KIBANA_ES_CA_CERT:-}"
KIBANA_SECURITY_ENCRYPTION_KEY="${KIBANA_SECURITY_ENCRYPTION_KEY:-}"
KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY="${KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY:-}"
SRC_ROOT="/usr/local/src"                           # 离线压缩包存放目录
INSTALL_DIR="/opt/kibana"                           # Kibana 安装目录
CONF_DIR="/etc/kibana"                              # 配置目录（KBN_PATH_CONF）
CONF_FILE="${CONF_DIR}/kibana.yml"                  # 生成的单机配置
SERVICE_FILE="/etc/systemd/system/kibana.service"   # systemd 服务单元
KIBANA_960_X86_64_SHA512="d1ebb2e869da953e57cc96ea7a0125572d393c396be750fe6dfecfecc682e6b7360dc7b3ef7b070160b1c6e440ccd630c833e228c8e0f9647174343e4ba26d34"
KIBANA_960_AARCH64_SHA512="687912b7d521f9d7b43f7912bb642ba6551d2a735d4f2fbecc89cc1868d541ed3bce625fe57e53744d3749f38a5b8877b9e1957fdbf9d77ea96793f5845c0b0a"
# -----------------------------------------------------------------------------

# 运行时状态变量
WORK_TMP=""
CA_CERT_CONF=""

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令；避免 curl/tar 等异常时长时间卡住
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

# 定位脚本所在目录（查找同目录的 kibana.yml / kibana.service / 离线 tarball）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

json_status() {  # 从 _cluster/health 单行 JSON 提取 status
  printf '%s' "$1" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1
}

json_version_number() {  # 从 ES 根端点 JSON 提取 version.number（根端点中首个 "number"）
  printf '%s' "$1" | grep -oE '"number"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -E 's/.*"([^"]*)"$/\1/' || true
}

yaml_dq_escape() {  # 双引号 YAML 标量转义
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

cleanup() {
  if [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ]; then
    rm -rf "${WORK_TMP}" || true
  fi
  return 0
}

# ---------- 0. 前置检查：root、模板文件、版本与参数合法性 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/kibana.yml" ]      || error "未找到模板文件：${SCRIPT_DIR}/kibana.yml"
[ -f "${SCRIPT_DIR}/kibana.service" ]  || error "未找到模板文件：${SCRIPT_DIR}/kibana.service"

KIBANA_VER="${KIBANA_VER#v}"
if ! printf '%s' "${KIBANA_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
  error "KIBANA_VER 格式无效：${KIBANA_VER}（示例：9.6.0）"
fi

case "${KIBANA_ARCH_RAW}" in
  x86_64|amd64|x64) KIBANA_ARCH="x86_64" ;;
  aarch64|arm64)    KIBANA_ARCH="aarch64" ;;
  *) error "不支持的 CPU 架构：${KIBANA_ARCH_RAW}（仅支持 x86_64 / aarch64）" ;;
esac

if ! printf '%s' "${KIBANA_SERVER_NAME}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "KIBANA_SERVER_NAME 仅支持字母/数字/._-，当前：${KIBANA_SERVER_NAME}"
fi
if ! printf '%s' "${KIBANA_HOST}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "KIBANA_HOST 仅支持 IPv4 或主机名（例如 0.0.0.0 / 127.0.0.1 / 192.168.1.10），当前：${KIBANA_HOST}"
fi

validate_port() {  # $1=变量名 $2=值
  local name="$1" value="$2"
  printf '%s' "${value}" | grep -Eq '^[0-9]+$' || error "${name} 必须为数字：${value}"
  [ "${value}" -ge 1 ] && [ "${value}" -le 65535 ] || error "${name} 必须在 1-65535 之间：${value}"
}
validate_port KIBANA_PORT "${KIBANA_PORT}"

case "${KIBANA_DATA_DIR}" in
  /*) ;;
  *) error "KIBANA_DATA_DIR 必须为绝对路径：${KIBANA_DATA_DIR}" ;;
esac
[ "${KIBANA_DATA_DIR}" != "/" ] || error "KIBANA_DATA_DIR 不能为根目录 /"
if printf '%s' "${KIBANA_DATA_DIR}" | grep -Eq '[[:space:]|&"'"'"']'; then
  error "KIBANA_DATA_DIR 不能包含空白、引号、& 或 | ：${KIBANA_DATA_DIR}"
fi

# 解析 ES 地址列表：支持逗号分隔、JSON 数组字符串（如 ["http://es1:9200","http://es2:9200"]）
ES_HOSTS_TMP="$(printf '%s' "${KIBANA_ES_HOSTS_RAW}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
case "${ES_HOSTS_TMP}" in
  \[*\])
    ES_HOSTS_TMP="${ES_HOSTS_TMP#\[}"
    ES_HOSTS_TMP="${ES_HOSTS_TMP%\]}"
    ;;
esac
ES_HOSTS=()
IFS=',' read -r -a ES_HOST_ITEMS <<< "${ES_HOSTS_TMP}"
for raw_host in "${ES_HOST_ITEMS[@]}"; do
  url="$(printf '%s' "${raw_host}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    -e "s/^[\"']//" -e "s/[\"']\$//")"
  [ -n "${url}" ] || error "KIBANA_ES_HOSTS 存在空地址：${KIBANA_ES_HOSTS_RAW}"
  if ! printf '%s' "${url}" | grep -Eq '^https?://[^[:space:]"\\]+$'; then
    error "KIBANA_ES_HOSTS 地址格式无效：${url}（示例：http://127.0.0.1:9200 或 https://es1:9200）"
  fi
  ES_HOSTS+=("${url}")
done
[ "${#ES_HOSTS[@]}" -gt 0 ] || error "KIBANA_ES_HOSTS 不能为空"

ES_PROBE_BASE="${ES_HOSTS[0]%/}"

if [ -n "${KIBANA_ES_USERNAME}" ] || [ -n "${KIBANA_ES_PASSWORD}" ]; then
  [ -n "${KIBANA_ES_USERNAME}" ] && [ -n "${KIBANA_ES_PASSWORD}" ] \
    || error "KIBANA_ES_USERNAME 与 KIBANA_ES_PASSWORD 必须同时设置（ES 启用 security 时通常使用 kibana_system 用户）"
fi

if [ -n "${KIBANA_ES_CA_CERT}" ]; then
  case "${KIBANA_ES_CA_CERT}" in
    /*) ;;
    *) error "KIBANA_ES_CA_CERT 必须为绝对路径：${KIBANA_ES_CA_CERT}" ;;
  esac
  [ -f "${KIBANA_ES_CA_CERT}" ] || error "KIBANA_ES_CA_CERT 指定的文件不存在：${KIBANA_ES_CA_CERT}"
  [ -s "${KIBANA_ES_CA_CERT}" ] || error "KIBANA_ES_CA_CERT 指定的文件为空：${KIBANA_ES_CA_CERT}"
fi

if [ -n "${KIBANA_SECURITY_ENCRYPTION_KEY}" ]; then
  [ "${#KIBANA_SECURITY_ENCRYPTION_KEY}" -ge 32 ] || error "KIBANA_SECURITY_ENCRYPTION_KEY 至少需要 32 个字符"
  case "${KIBANA_SECURITY_ENCRYPTION_KEY}" in
    *$'\n'*|*$'\r'*) error "KIBANA_SECURITY_ENCRYPTION_KEY 不能包含换行符" ;;
  esac
fi
if [ -n "${KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY}" ]; then
  [ "${#KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY}" -ge 32 ] || error "KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY 至少需要 32 个字符"
  case "${KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY}" in
    *$'\n'*|*$'\r'*) error "KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY 不能包含换行符" ;;
  esac
fi

# 健康检查探测地址：监听 0.0.0.0 时通过 127.0.0.1 访问；指定具体地址时直接探测该地址
case "${KIBANA_HOST}" in
  0.0.0.0) PROBE_HOST="127.0.0.1" ;;
  *)       PROBE_HOST="${KIBANA_HOST}" ;;
esac
PROBE_BASE="http://${PROBE_HOST}:${KIBANA_PORT}"

trap cleanup EXIT

TARBALL_NAME="kibana-${KIBANA_VER}-linux-${KIBANA_ARCH}.tar.gz"
DOWNLOAD_URL="${KIBANA_DOWNLOAD_URL:-https://artifacts.elastic.co/downloads/kibana/${TARBALL_NAME}}"

info "开始安装 Kibana ${KIBANA_VER}（裸机单机形态，架构：${KIBANA_ARCH}，官方 tarball 自带 Node.js）..."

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
      20.04|22.04|24.04) PKG_MGR="apt-get" ;;
      *) error "仅支持 Ubuntu 20.04/22.04/24.04，当前版本：${OS_VER:-未知}" ;;
    esac
    ;;
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in
      7|8|9) PKG_MGR="yum" ;;
      *) error "仅支持 CentOS/RHEL/Rocky/Alma/OL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;;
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
  for c in tar sed grep sha512sum useradd groupadd find gzip curl install mktemp; do
    if ! command -v "${c}" >/dev/null 2>&1; then
      missing+=("${c}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/grep/sha512sum/useradd/groupadd/gzip/find/curl），不访问软件源"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip sed coreutils findutils grep shadow-utils curl)
  else
    pkg_list=(tar gzip sed coreutils findutils grep passwd curl ca-certificates)
  fi
  if ! install_packages "${pkg_list[@]}"; then
    warn "${PKG_MGR} 安装依赖失败（离线环境且缺少 ${missing[*]}）"
  fi
  for c in "${missing[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || error "缺少必要命令：${c}，请先手动安装对应软件包后重试（离线环境请提前准备）"
  done
}
ensure_base_tools

# ---------- 2. 检查 Elasticsearch 可达 ----------
es_http_code() {  # $1=URL；输出 HTTP 状态码（连接失败输出 000）
  local url="$1"
  local -a opts=(-s -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 10)
  if [ -n "${KIBANA_ES_CA_CERT}" ]; then
    opts+=(--cacert "${KIBANA_ES_CA_CERT}")
  fi
  if [ -n "${KIBANA_ES_USERNAME}" ]; then
    opts+=(--user "${KIBANA_ES_USERNAME}:${KIBANA_ES_PASSWORD}")
  fi
  run_timeout 15 curl "${opts[@]}" "${url}" 2>/dev/null || true
}

es_get() {  # $1=路径，输出响应体；非 2xx/连接失败返回非 0
  local path="$1"
  local -a opts=(-fsS --noproxy '*' --max-time 15)
  if [ -n "${KIBANA_ES_CA_CERT}" ]; then
    opts+=(--cacert "${KIBANA_ES_CA_CERT}")
  fi
  if [ -n "${KIBANA_ES_USERNAME}" ]; then
    opts+=(--user "${KIBANA_ES_USERNAME}:${KIBANA_ES_PASSWORD}")
  fi
  run_timeout 20 curl "${opts[@]}" "${ES_PROBE_BASE}${path}" 2>/dev/null
}

ES_CHECK_CODE="$(es_http_code "${ES_PROBE_BASE}/")"
case "${ES_CHECK_CODE}" in
  200)
    info "Elasticsearch 可达：${ES_PROBE_BASE}/（HTTP 200）"
    ;;
  401|403)
    if [ -n "${KIBANA_ES_USERNAME}" ]; then
      error "Elasticsearch 认证失败（HTTP ${ES_CHECK_CODE}）：${ES_PROBE_BASE}/，请检查 KIBANA_ES_USERNAME/KIBANA_ES_PASSWORD"
    elif [ "${KIBANA_ES_CA_CERT}" = "" ] && printf '%s' "${ES_PROBE_BASE}" | grep -Eq '^https://'; then
      error "Elasticsearch 返回 HTTP ${ES_CHECK_CODE}（${ES_PROBE_BASE}/）：请设置 KIBANA_ES_USERNAME/KIBANA_ES_PASSWORD（如 kibana_system）与 KIBANA_ES_CA_CERT（ES CA 证书）"
    else
      error "Elasticsearch 要求认证（HTTP ${ES_CHECK_CODE}）：${ES_PROBE_BASE}/；请设置 KIBANA_ES_USERNAME（如 kibana_system）与 KIBANA_ES_PASSWORD，HTTPS 场景同时设置 KIBANA_ES_CA_CERT。若连接默认 secure 的 elasticsearch/01-standalone：kibana_system 密码见 /etc/elasticsearch/credentials.env，CA 证书为 /etc/elasticsearch/certs/ca.crt（可传入 KIBANA_ES_HOSTS=https://127.0.0.1:9200）"
    fi
    ;;
  *)
    error "无法访问 Elasticsearch（HTTP ${ES_CHECK_CODE:-连接失败}）：${ES_PROBE_BASE}/。请先启动 Elasticsearch ${KIBANA_VER}（裸机单机：elasticsearch/01-standalone/install-elasticsearch.sh；Docker 单机：elasticsearch/02-docker 或 ./manage.sh docker deploy），或通过 KIBANA_ES_HOSTS 指定可达地址；若为默认 secure 裸机 ES（HTTPS），请同时设置 KIBANA_ES_USERNAME=kibana_system、KIBANA_ES_PASSWORD（见 /etc/elasticsearch/credentials.env）与 KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt"
    ;;
esac

# ---------- 3. 定位本地安装包（离线优先），否则下载；SHA512 校验 ----------
expected_sha512() {
  if [ -n "${KIBANA_SHA512:-}" ]; then
    printf '%s' "${KIBANA_SHA512}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
    return 0
  fi
  case "${KIBANA_VER}:${KIBANA_ARCH}" in
    9.6.0:x86_64)  printf '%s' "${KIBANA_960_X86_64_SHA512}" ;;
    9.6.0:aarch64) printf '%s' "${KIBANA_960_AARCH64_SHA512}" ;;
    *)             printf '%s' "" ;;
  esac
}

verify_tarball() {  # $1=文件 $2=期望 sha512 $3=是否跳过(0/1)
  local file="$1" expected="$2" skip="$3" actual
  if [ "${skip}" = "1" ]; then
    warn "已通过 KIBANA_SKIP_CHECKSUM=1 跳过 SHA512 校验，仅执行 tar 压缩包完整性检查..."
    if ! run_timeout 600 tar -tzf "${file}" >/dev/null 2>/dev/null; then
      error "安装包 tar 完整性检查失败（文件损坏或无法读取）：${file}"
    fi
    info "tar 完整性检查通过（未校验 SHA512）：${file}"
    return 0
  fi
  if [ -z "${expected}" ]; then
    error "未内置 Kibana ${KIBANA_VER}（${KIBANA_ARCH}）的 SHA512，请通过 KIBANA_SHA512=<128位hex> 指定，或设置 KIBANA_SKIP_CHECKSUM=1 跳过（仍做 tar 完整性检查）"
  fi
  command -v sha512sum >/dev/null 2>&1 || error "未找到 sha512sum，无法校验安装包 SHA512（coreutils）"
  info "计算安装包 SHA512（文件约 470MB，请稍候）：${file}"
  actual="$(sha512sum "${file}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "${actual}" != "${expected}" ]; then
    error "Kibana 安装包 SHA512 校验失败！期望 ${expected}，实际 ${actual}；文件可能损坏或被篡改：${file}"
  fi
  info "Kibana 安装包 SHA512 校验通过：${actual}"
}

download_file() {  # $1=URL $2=目标文件
  local url="$1" dest="$2"
  mkdir -p "$(dirname "${dest}")"
  info "开始下载 Kibana 安装包：${url}"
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

TARBALL=""
if [ -n "${KIBANA_TARBALL:-}" ]; then
  [ -f "${KIBANA_TARBALL}" ] || error "KIBANA_TARBALL 指定的文件不存在：${KIBANA_TARBALL}"
  TARBALL="${KIBANA_TARBALL}"
  info "使用 KIBANA_TARBALL 指定的本地安装包：${TARBALL}"
elif [ -n "${KIBANA_TGZ:-}" ]; then
  [ -f "${KIBANA_TGZ}" ] || error "KIBANA_TGZ 指定的文件不存在：${KIBANA_TGZ}"
  TARBALL="${KIBANA_TGZ}"
  info "使用 KIBANA_TGZ 指定的本地安装包：${TARBALL}"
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
  TARBALL="${SRC_ROOT}/${TARBALL_NAME}"
  if ! download_file "${DOWNLOAD_URL}" "${TARBALL}"; then
    error "Kibana 安装包下载失败：${DOWNLOAD_URL}
       官方下载页：https://www.elastic.co/downloads/kibana（选择 Linux ${KIBANA_ARCH} 包）
       离线安装请手动下载 ${TARBALL_NAME}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重新执行；
       也可通过 KIBANA_TARBALL=/path/to/${TARBALL_NAME}（或 KIBANA_TGZ）显式指定，
       或设置 KIBANA_DOWNLOAD_URL 指向内网镜像。"
  fi
  info "下载完成：${TARBALL}"
fi

verify_tarball "${TARBALL}" "$(expected_sha512)" "${KIBANA_SKIP_CHECKSUM:-0}"

# ---------- 4. 解压到临时目录并校验解压结果 ----------
WORK_TMP="$(mktemp -d)"
info "创建临时工作目录：${WORK_TMP}"
EXTRACT_DIR="${WORK_TMP}/kibana"
mkdir -p "${EXTRACT_DIR}"
TAR_LOG="${WORK_TMP}/tar.stderr.log"

info "解压 Kibana 安装包（tar --no-same-owner，忽略旧时间戳类 stderr 警告）..."
TAR_RC=0
tar --no-same-owner -xzf "${TARBALL}" -C "${EXTRACT_DIR}" 2>"${TAR_LOG}" || TAR_RC=$?
if [ "${TAR_RC}" -ne 0 ]; then
  echo "----- tar stderr 尾部 -----" >&2
  tail -n 30 "${TAR_LOG}" >&2 || true
  error "解压失败（tar 退出码 ${TAR_RC}）：${TARBALL}"
fi
if [ -s "${TAR_LOG}" ]; then
  if grep -vEqi 'time stamp|timestamp|in the future' "${TAR_LOG}"; then
    warn "解压过程出现非时间戳类提示（已忽略，继续安装）："
    grep -vEi 'time stamp|timestamp|in the future' "${TAR_LOG}" | head -n 10 || true
  else
    info "解压成功（仅出现旧时间戳类警告，已忽略）"
  fi
fi

KIBANA_BIN_FOUND="$(find "${EXTRACT_DIR}" -maxdepth 4 -type f -path '*/bin/kibana' | head -n 1 || true)"
[ -n "${KIBANA_BIN_FOUND}" ] || error "解压后未找到 bin/kibana，请检查安装包：${TARBALL}"
KIBANA_SRC_DIR="$(cd "$(dirname "${KIBANA_BIN_FOUND}")/.." && pwd)"
for need in bin/kibana config/kibana.yml; do
  [ -e "${KIBANA_SRC_DIR}/${need}" ] || error "安装包缺少必要文件：${need}（${TARBALL}）"
done
[ -x "${KIBANA_SRC_DIR}/bin/kibana" ] || error "安装包内 bin/kibana 不可执行，请检查安装包：${TARBALL}"
if [ -d "${KIBANA_SRC_DIR}/node" ]; then
  info "安装包自带 Node.js：${KIBANA_SRC_DIR}/node（无需系统 Node/Java）"
fi

# ---------- 5. 停止旧服务并检查端口 ----------
if systemctl is-active --quiet kibana 2>/dev/null; then
  info "检测到 kibana 服务正在运行，先停止以安全替换二进制与配置..."
  systemctl stop kibana || error "停止已有 kibana 服务失败"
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
check_port_free "${KIBANA_PORT}"

# ---------- 6. 创建无登录系统用户 kibana 与数据目录 ----------
if ! getent group kibana >/dev/null 2>&1; then
  info "创建系统用户组 kibana..."
  groupadd --system kibana || error "创建用户组 kibana 失败"
fi
if id -u kibana >/dev/null 2>&1; then
  info "系统用户 kibana 已存在，跳过创建"
else
  info "创建无登录系统用户 kibana..."
  NOLOGIN_BIN="$(command -v nologin || true)"
  [ -n "${NOLOGIN_BIN}" ] || NOLOGIN_BIN="/sbin/nologin"
  useradd --system --home-dir "${KIBANA_DATA_DIR}" --no-create-home \
    --shell "${NOLOGIN_BIN}" --gid kibana kibana \
    || error "创建系统用户 kibana 失败"
fi

info "准备数据目录 ${KIBANA_DATA_DIR}（kibana:kibana 0750）..."
mkdir -p "${KIBANA_DATA_DIR}"
chown -R kibana:kibana "${KIBANA_DATA_DIR}"
chmod 0750 "${KIBANA_DATA_DIR}"
if [ -n "$(find "${KIBANA_DATA_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  info "数据目录 ${KIBANA_DATA_DIR} 已有内容，将保留现有数据（重复安装不初始化数据）"
fi

# ---------- 7. 安装到 /opt/kibana（替换旧二进制，保留数据目录） ----------
info "安装 Kibana 到 ${INSTALL_DIR}（替换旧二进制，保留 ${KIBANA_DATA_DIR} 数据）..."
rm -rf "${INSTALL_DIR}"
install -d -m 0755 "${INSTALL_DIR}"
cp -a "${KIBANA_SRC_DIR}/." "${INSTALL_DIR}/" || error "复制 Kibana 到 ${INSTALL_DIR} 失败"
chown -R root:root "${INSTALL_DIR}"
chmod -R u+rwX,go+rX "${INSTALL_DIR}"
[ -x "${INSTALL_DIR}/bin/kibana" ] || error "安装后未找到可执行文件 ${INSTALL_DIR}/bin/kibana"

# ---------- 8. 复制包内 config/ 到 /etc/kibana/ 并生成配置 ----------
info "复制安装包 config/ 到 ${CONF_DIR}（含 node.options 等）..."
install -d -m 0750 -o root -g kibana "${CONF_DIR}"
cp -a "${INSTALL_DIR}/config/." "${CONF_DIR}/" || error "复制 config 模板到 ${CONF_DIR} 失败"
[ -f "${CONF_DIR}/kibana.yml" ] || error "配置目录缺少 kibana.yml：${CONF_DIR}"

if [ -n "${KIBANA_ES_CA_CERT}" ]; then
  CA_CERT_CONF="${CONF_DIR}/certs/es-ca.pem"
  info "复制 Elasticsearch CA 证书到 ${CA_CERT_CONF} ..."
  install -d -m 0750 -o root -g kibana "${CONF_DIR}/certs"
  if [ ! -f "${CA_CERT_CONF}" ] || ! cmp -s "${KIBANA_ES_CA_CERT}" "${CA_CERT_CONF}"; then
    install -m 0640 -o root -g kibana "${KIBANA_ES_CA_CERT}" "${CA_CERT_CONF}" \
      || error "复制 CA 证书失败：${KIBANA_ES_CA_CERT} -> ${CA_CERT_CONF}"
  fi
fi

info "生成配置文件：${CONF_FILE}（server=${KIBANA_HOST}:${KIBANA_PORT}，es=${ES_PROBE_BASE}）..."
YML_TMP="${CONF_FILE}.tmp.$$"
sed -e "s|__SERVER_PORT__|${KIBANA_PORT}|g" \
    -e "s|__SERVER_HOST__|${KIBANA_HOST}|g" \
    -e "s|__SERVER_NAME__|${KIBANA_SERVER_NAME}|g" \
    -e "s|__DATA_DIR__|${KIBANA_DATA_DIR}|g" \
    "${SCRIPT_DIR}/kibana.yml" > "${YML_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${YML_TMP}"; then
  rm -f "${YML_TMP}"
  error "配置模板占位符替换失败：${CONF_FILE} 仍包含未替换占位符"
fi

{
  printf '\n# ===== Elasticsearch 连接（由 install-kibana.sh 生成）=====\n'
  printf 'elasticsearch.hosts: ['
  es_first=1
  for es_url in "${ES_HOSTS[@]}"; do
    if [ "${es_first}" -eq 0 ]; then
      printf ', '
    fi
    printf '"%s"' "$(yaml_dq_escape "${es_url}")"
    es_first=0
  done
  printf ']\n'
  if [ -n "${KIBANA_ES_USERNAME}" ]; then
    printf 'elasticsearch.username: "%s"\n' "$(yaml_dq_escape "${KIBANA_ES_USERNAME}")"
    printf 'elasticsearch.password: "%s"\n' "$(yaml_dq_escape "${KIBANA_ES_PASSWORD}")"
  fi
  if [ -n "${CA_CERT_CONF}" ]; then
    printf 'elasticsearch.ssl.certificateAuthorities: ["%s"]\n' "${CA_CERT_CONF}"
  fi
  if [ -n "${KIBANA_SECURITY_ENCRYPTION_KEY}" ]; then
    printf 'xpack.security.encryptionKey: "%s"\n' "$(yaml_dq_escape "${KIBANA_SECURITY_ENCRYPTION_KEY}")"
  fi
  if [ -n "${KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY}" ]; then
    printf 'xpack.encryptedSavedObjects.encryptionKey: "%s"\n' "$(yaml_dq_escape "${KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY}")"
  fi
} >> "${YML_TMP}"

chown root:kibana "${YML_TMP}"
chmod 0640 "${YML_TMP}"
mv -f "${YML_TMP}" "${CONF_FILE}"

# 配置目录 root:kibana 0750；所有配置文件 0640（禁止组可写）
chown -R root:kibana "${CONF_DIR}"
find "${CONF_DIR}" -type d -exec chmod 0750 {} +
find "${CONF_DIR}" -type f -exec chmod 0640 {} +
info "配置权限已设置：${CONF_DIR} root:kibana 0750，配置文件 0640（组不可写）"

# ---------- 9. 安装 systemd 服务并启动 ----------
info "部署 systemd 服务：${SERVICE_FILE}（HOME=${KIBANA_DATA_DIR}）"
SERVICE_TMP="${SERVICE_FILE}.tmp.$$"
sed -e "s|__KIBANA_DATA_DIR__|${KIBANA_DATA_DIR}|g" "${SCRIPT_DIR}/kibana.service" > "${SERVICE_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${SERVICE_TMP}"; then
  rm -f "${SERVICE_TMP}"
  error "systemd 服务模板占位符替换失败：${SERVICE_TMP} 仍包含未替换占位符"
fi
install -m 0644 -o root -g root "${SERVICE_TMP}" "${SERVICE_FILE}" || {
  rm -f "${SERVICE_TMP}"
  error "安装 systemd 服务文件失败：${SERVICE_FILE}"
}
rm -f "${SERVICE_TMP}"
systemctl daemon-reload
systemctl enable kibana
info "启动 Kibana 服务..."
if ! systemctl restart kibana; then
  echo "[ERROR] systemctl restart kibana 失败，最近信息：" >&2
  systemctl status kibana --no-pager -l 2>&1 | tail -n 30 || true
  journalctl -u kibana -n 60 --no-pager 2>&1 || true
  error "Kibana 服务启动失败，请排查：journalctl -u kibana -n 100 --no-pager"
fi

# ---------- 10. 等待 /api/status overall available（最多 WAIT_TIMEOUT=300 秒） ----------
info "等待 Kibana 就绪（${PROBE_BASE}/api/status 返回 level=available，最多 ${WAIT_TIMEOUT} 秒）..."
READY=0
API_BODY=""
WAIT_START="$(date +%s)"
while :; do
  if systemctl is-active --quiet kibana 2>/dev/null; then
    if API_BODY="$(run_timeout 20 curl -fsS --noproxy '*' --max-time 10 "${PROBE_BASE}/api/status" 2>/dev/null)"; then
      if printf '%s' "${API_BODY}" | grep -Eq '"level"[[:space:]]*:[[:space:]]*"available"'; then
        READY=1
        break
      fi
    fi
  fi
  if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_TIMEOUT}" ]; then
    break
  fi
  sleep 2
done

if [ "${READY}" -ne 1 ]; then
  echo "[ERROR] Kibana 在 ${WAIT_TIMEOUT} 秒内未就绪，请排查以下信息：" >&2
  systemctl status kibana --no-pager -l 2>&1 | tail -n 30 || true
  echo "[ERROR] journalctl -u kibana -n 80 --no-pager：" >&2
  journalctl -u kibana -n 80 --no-pager 2>&1 || true
  echo "[ERROR] 建议检查：Elasticsearch 是否可达（${ES_PROBE_BASE}/，${ES_PROBE_BASE}/_cluster/health）；端口 ${KIBANA_PORT} 是否被占用；数据目录 ${KIBANA_DATA_DIR} 权限（kibana:kibana 0750）；配置 ${CONF_FILE}；内存是否充足（建议至少 2GB 可用）；日志 journalctl -u kibana -n 100 --no-pager" >&2
  exit 1
fi
info "Kibana /api/status 返回 overall level=available"

# ---------- 11. 校验 Elasticsearch 连通性、版本与健康状态 ----------
info "校验 Elasticsearch 连通性（${ES_PROBE_BASE}/）..."
ES_ROOT_BODY="$(es_get "/")" \
  || error "Kibana 已就绪，但访问 Elasticsearch 根端点失败：${ES_PROBE_BASE}/（请检查 KIBANA_ES_HOSTS、ES 状态、认证与 CA 证书配置）"
ES_ACTUAL_VER="$(json_version_number "${ES_ROOT_BODY}")"
[ -n "${ES_ACTUAL_VER}" ] || error "Elasticsearch 根端点输出缺少 version.number：${ES_ROOT_BODY}"
if [ "${ES_ACTUAL_VER}" != "${KIBANA_VER}" ]; then
  warn "版本提示：Kibana ${KIBANA_VER} 连接的 Elasticsearch 版本为 ${ES_ACTUAL_VER}；建议使用相同版本并遵循 Elastic 官方兼容矩阵（Kibana 版本不应高于 ES）"
else
  info "版本匹配：Kibana ${KIBANA_VER} / Elasticsearch ${ES_ACTUAL_VER}"
fi

ES_HEALTH_BODY="$(es_get "/_cluster/health")" \
  || error "无法访问 Elasticsearch 集群健康接口：${ES_PROBE_BASE}/_cluster/health"
ES_STATUS="$(json_status "${ES_HEALTH_BODY}")"
case "${ES_STATUS}" in
  green|yellow) ;;
  *) error "Elasticsearch 集群 health 异常：${ES_STATUS:-未知}（要求非 red）；请先检查 ES 状态：${ES_PROBE_BASE}/_cluster/health" ;;
esac
info "Elasticsearch 集群 health 正常：status=${ES_STATUS}"

# ---------- 12. 安装结果汇总 ----------
echo "=============================================================="
info "Kibana ${KIBANA_VER} 裸机单机安装完成！"
info "安装目录：${INSTALL_DIR}（官方 tarball 自带 Node.js，无需系统 Node/Java）"
info "配置目录：${CONF_DIR}（KBN_PATH_CONF=${CONF_DIR}，root:kibana 0750，配置 0640）"
info "配置文件：${CONF_FILE}（server.name=${KIBANA_SERVER_NAME}，server=${KIBANA_HOST}:${KIBANA_PORT}，path.data=${KIBANA_DATA_DIR}）"
info "数据目录：${KIBANA_DATA_DIR}（kibana:kibana 0750，重复安装保留数据）"
info "Elasticsearch：${ES_PROBE_BASE}（版本 ${ES_ACTUAL_VER}，health=${ES_STATUS}）"
info "访问地址：http://${PROBE_HOST}:${KIBANA_PORT}（浏览器建议使用宿主机可达 IP：http://<宿主机IP>:${KIBANA_PORT}）"
info "状态接口：curl -fsS ${PROBE_BASE}/api/status"
info "服务管理：systemctl status|start|stop|restart kibana（已设置开机自启）"
info "日志查看：journalctl -u kibana -f"
info "统一入口：./manage.sh single status|verify|restart|upgrade <版本>|logs"
info "防火墙放行（按需，仅运维网段）："
echo "       CentOS/Kylin: firewall-cmd --permanent --add-rich-rule='rule family=\"ipv4\" source address=\"<运维网段>\" port port=${KIBANA_PORT} protocol=tcp accept' && firewall-cmd --reload"
echo "       Ubuntu: ufw allow from <运维网段> to any port ${KIBANA_PORT} proto tcp"
warn "内网演练默认未配置 ES 认证（ES 为 xpack.security.enabled=false 时免认证），仅适用于隔离内网/测试环境；"
warn "生产必须启用 Elasticsearch security/TLS/强口令，并通过 KIBANA_ES_USERNAME/KIBANA_ES_PASSWORD/KIBANA_ES_CA_CERT 配置 Kibana 访问凭据与 CA；"
warn "同时配置 Kibana 自身 HTTPS 与加密密钥（KIBANA_SECURITY_ENCRYPTION_KEY/KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY），并限制 ${KIBANA_PORT} 仅运维网段访问"
echo "=============================================================="