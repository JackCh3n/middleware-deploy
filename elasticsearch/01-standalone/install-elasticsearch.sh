#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 裸机单机一键安装脚本（CentOS/RHEL 7/8/9、Kylin V10 + Ubuntu 20.04/22.04 双分支兼容）
#
# 版本：默认 Elasticsearch 9.6.0（官方 tarball 自带 JDK，无需系统 Java）
# 架构：支持 x86_64 / aarch64（官方下载页：https://www.elastic.co/downloads/elasticsearch ）
# 安全：默认 secure 模式（HTTP TLS + transport TLS + 强口令，自签 CA/证书 + elastic/kibana_system 随机强密码）；
#       显式设置 ES_SECURITY_MODE=insecure 时切换为无认证、明文 HTTP（仅隔离内网/测试环境）；
#       安装后可用 ./manage.sh single security secure|insecure 切换。
# 流程：系统/依赖检查 → 检查/设置 vm.max_map_count（262144）→ 定位或下载 tarball
#       → SHA512/完整性校验 → 解压到临时目录（忽略旧时间戳 stderr 警告，检查退出码与结果）
#       → 停止旧服务并检查端口 → 创建无登录系统用户 elasticsearch
#       → 安装到 /opt/elasticsearch（重复安装保留数据）→ 复制包内 config/ 到 /etc/elasticsearch/
#       → 生成 elasticsearch.yml（追加安全配置块）与 jvm.options.d/heap.options（root:elasticsearch 0750/0640）
#       → secure 模式生成/复用自签 CA 与节点证书（/etc/elasticsearch/certs、/etc/elasticsearch/ca）
#       → 创建 /var/lib/elasticsearch 与 /var/log/elasticsearch（elasticsearch:elasticsearch 0750）
#       → 安装 systemd 服务并 enable + restart → secure 模式等待 HTTPS 就绪并设置强口令/凭据 → health 校验
#       → 版本校验（curl 根端点 version.number=9.6.0）→ 测试索引创建/写入/读取/删除 → 汇总
#
# 用法：
#   sudo bash install-elasticsearch.sh
#
# 离线安装（无外网环境）：
#   将 elasticsearch-9.6.0-linux-x86_64.tar.gz 或 elasticsearch-9.6.0-linux-aarch64.tar.gz
#   放到本脚本同目录或 /usr/local/src/ 后执行，脚本优先使用本地包并跳过下载；
#   也可用 ELASTICSEARCH_TARBALL=/path/xxx.tar.gz 指定。
#   官方下载页：https://www.elastic.co/downloads/elasticsearch
#
# 支持的环境变量：
#   ES_VER=9.6.0                     目标版本（也接受 v9.6.0，脚本自动去掉 v 前缀）
#   ES_ARCH=<uname -m>               目标架构：x86_64 / aarch64（也接受 amd64 / arm64）
#   ES_SECURITY_MODE=secure          安全模式：secure（默认，TLS + 强口令）| insecure（无认证明文 HTTP，仅测试）
#   ES_ELASTIC_PASSWORD=...          可选：自定义 elastic 用户密码（secure 模式；未设置则生成 24 位随机强密码）
#   ES_KIBANA_SYSTEM_PASSWORD=...    可选：自定义 kibana_system 用户密码（secure 模式；未设置则生成随机强密码）
#   ELASTICSEARCH_TARBALL=/path/x.tar.gz  指定本地安装包（最高优先级；ES_TARBALL 为兼容别名）
#   ES_TARBALL=/path/x.tar.gz        指定本地安装包（别名）
#   ELASTICSEARCH_DOWNLOAD_URL=https://...  覆盖下载地址（例如内网镜像）
#   ELASTICSEARCH_SHA512=<128位hex>  覆盖安装包 SHA512（9.6.0 x86_64/aarch64 已内置官方校验值）
#   ELASTICSEARCH_SKIP_CHECKSUM=1    跳过 SHA512 校验（仍会做 tar 完整性检查）
#   ES_CLUSTER_NAME=middleware-es    集群名
#   ES_NODE_NAME=es-node-1           节点名
#   ES_HTTP_HOST=0.0.0.0             HTTP/HTTPS 监听地址（network.host）
#   ES_HTTP_PORT=9200                HTTP/HTTPS 端口
#   ES_TRANSPORT_PORT=9300           内部 transport 端口
#   ES_HEAP_OPTS="-Xms512m -Xmx512m" JVM 堆参数（写入 jvm.options.d/heap.options）
#   ES_DATA_DIR=/var/lib/elasticsearch  数据目录
#   ES_LOG_DIR=/var/log/elasticsearch   日志目录
#   WAIT_TIMEOUT=120                 等待就绪/设置密码超时（秒）
# =============================================================================
set -euo pipefail

# ------------------------------ 常量与路径 -----------------------------------
ES_VER="${ES_VER:-9.6.0}"
ES_ARCH_RAW="${ES_ARCH:-$(uname -m)}"
ES_SECURITY_MODE="${ES_SECURITY_MODE:-secure}"
ES_ELASTIC_PASSWORD="${ES_ELASTIC_PASSWORD:-}"
ES_KIBANA_SYSTEM_PASSWORD="${ES_KIBANA_SYSTEM_PASSWORD:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
MAX_MAP_COUNT="262144"
MAX_MAP_COUNT_FILE="/etc/sysctl.d/99-elasticsearch.conf"
SRC_ROOT="/usr/local/src"                           # 离线压缩包存放目录
INSTALL_DIR="/opt/elasticsearch"                    # Elasticsearch 安装目录
CONF_DIR="/etc/elasticsearch"                       # 配置目录（ES_PATH_CONF）
CONF_FILE="${CONF_DIR}/elasticsearch.yml"           # 生成的单机配置
SERVICE_FILE="/etc/systemd/system/elasticsearch.service"  # systemd 服务单元
ES_CLUSTER_NAME="${ES_CLUSTER_NAME:-middleware-es}"
ES_NODE_NAME="${ES_NODE_NAME:-es-node-1}"
ES_HTTP_HOST="${ES_HTTP_HOST:-0.0.0.0}"
ES_HTTP_PORT="${ES_HTTP_PORT:-9200}"
ES_TRANSPORT_PORT="${ES_TRANSPORT_PORT:-9300}"
ES_DATA_DIR="${ES_DATA_DIR:-/var/lib/elasticsearch}"
ES_LOG_DIR="${ES_LOG_DIR:-/var/log/elasticsearch}"
ES_SECURITY_ENV_FILE="${CONF_DIR}/security.env"
ES_CREDENTIALS_FILE="${CONF_DIR}/credentials.env"
ES_CA_CERT="${CONF_DIR}/certs/ca.crt"
if [ -z "${ES_HEAP_OPTS:-}" ]; then
  ES_HEAP_OPTS="-Xms512m -Xmx512m"
fi
ES_960_SHA512_X86_64="7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e"
ES_960_SHA512_AARCH64="bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd"
# -----------------------------------------------------------------------------

# 运行时状态变量（清理 trap / 汇总使用）
WORK_TMP=""
CLEAN_INDEX=""
PROBE_HOST="127.0.0.1"
PROBE_BASE="http://127.0.0.1:9200"
API_BASE=""
API_CA=""
API_USER=""
API_PASS=""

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

# 定位脚本所在目录（查找同目录的 elasticsearch.yml / elasticsearch.service / 离线 tarball）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "${SCRIPT_DIR}/es-security-lib.sh" ] || error "未找到安全公共库：${SCRIPT_DIR}/es-security-lib.sh"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/es-security-lib.sh"

api_curl() {  # 使用当前安全模式的 API 调用（insecure：无认证 HTTP；secure：HTTPS+CA+elastic 认证）
  local -a opts=(-fsS --noproxy '*')
  if [ -n "${API_CA}" ]; then
    opts+=(--cacert "${API_CA}")
  fi
  if [ -n "${API_USER}" ]; then
    opts+=(--user "${API_USER}:${API_PASS}")
  fi
  run_timeout 30 curl "${opts[@]}" "$@"
}

json_status() {  # 从 _cluster/health 单行 JSON 提取 status
  printf '%s' "$1" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1
}

json_version_number() {  # 从根端点 JSON 提取 version.number（根端点中首个 "number"）
  printf '%s' "$1" | grep -oE '"number"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -E 's/.*"([^"]*)"$/\1/' || true
}

# 清理临时目录与测试索引（失败也尽量清理）
cleanup() {
  if [ -n "${CLEAN_INDEX}" ]; then
    echo "[INFO] 清理测试索引：${CLEAN_INDEX}" >&2
    if [ -n "${API_BASE}" ]; then
      api_curl -X DELETE "${API_BASE}/${CLEAN_INDEX}" >/dev/null 2>&1 || true
    fi
    CLEAN_INDEX=""
  fi
  if [ -n "${WORK_TMP}" ] && [ -d "${WORK_TMP}" ]; then
    rm -rf "${WORK_TMP}" || true
  fi
  return 0
}

# ---------- 0. 前置检查：root、模板文件、版本与参数合法性 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/elasticsearch.yml" ]       || error "未找到模板文件：${SCRIPT_DIR}/elasticsearch.yml"
[ -f "${SCRIPT_DIR}/elasticsearch.service" ]   || error "未找到模板文件：${SCRIPT_DIR}/elasticsearch.service"

# 版本号规范化：允许 ES_VER=v9.6.0 或 9.6.0，统一去掉 v 前缀
ES_VER="${ES_VER#v}"
if ! printf '%s' "${ES_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
  error "ES_VER 格式无效：${ES_VER}（示例：9.6.0）"
fi

ES_SECURITY_MODE="$(es_security_normalize_mode "${ES_SECURITY_MODE}")" \
  || error "ES_SECURITY_MODE 无效：${ES_SECURITY_MODE:-未设置}（可选 secure | insecure）"
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  [ -n "${ES_ELASTIC_PASSWORD}" ] && es_security_validate_password "${ES_ELASTIC_PASSWORD}" "ES_ELASTIC_PASSWORD"
  [ -n "${ES_KIBANA_SYSTEM_PASSWORD}" ] && es_security_validate_password "${ES_KIBANA_SYSTEM_PASSWORD}" "ES_KIBANA_SYSTEM_PASSWORD"
fi

if ! printf '%s' "${ES_CLUSTER_NAME}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "ES_CLUSTER_NAME 仅支持字母/数字/._-，当前：${ES_CLUSTER_NAME}"
fi
if ! printf '%s' "${ES_NODE_NAME}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "ES_NODE_NAME 仅支持字母/数字/._-，当前：${ES_NODE_NAME}"
fi
if ! printf '%s' "${ES_HTTP_HOST}" | grep -Eq '^[A-Za-z0-9._-]+$'; then
  error "ES_HTTP_HOST 仅支持 IPv4 或主机名（例如 0.0.0.0 / 127.0.0.1 / 192.168.1.10），当前：${ES_HTTP_HOST}"
fi

validate_port() {  # $1=变量名 $2=值
  local name="$1" value="$2"
  printf '%s' "${value}" | grep -Eq '^[0-9]+$' || error "${name} 必须为数字：${value}"
  [ "${value}" -ge 1 ] && [ "${value}" -le 65535 ] || error "${name} 必须在 1-65535 之间：${value}"
}
validate_port ES_HTTP_PORT "${ES_HTTP_PORT}"
validate_port ES_TRANSPORT_PORT "${ES_TRANSPORT_PORT}"
[ "${ES_HTTP_PORT}" != "${ES_TRANSPORT_PORT}" ] || error "ES_HTTP_PORT 与 ES_TRANSPORT_PORT 不能相同"

for path_value in "${ES_DATA_DIR}" "${ES_LOG_DIR}"; do
  case "${path_value}" in
    /*) ;;
    *) error "ES_DATA_DIR / ES_LOG_DIR 必须为绝对路径：${path_value}" ;;
  esac
  [ "${path_value}" != "/" ] || error "ES_DATA_DIR / ES_LOG_DIR 不能为根目录 /"
  if printf '%s' "${path_value}" | grep -Eq '[[:space:]|]'; then
    error "ES_DATA_DIR / ES_LOG_DIR 不能包含空白或 | ：${path_value}"
  fi
done

# 健康检查探测地址：监听 0.0.0.0 时通过 127.0.0.1 访问；指定具体地址时直接探测该地址
case "${ES_HTTP_HOST}" in
  0.0.0.0) PROBE_HOST="127.0.0.1" ;;
  *)       PROBE_HOST="${ES_HTTP_HOST}" ;;
esac
PROBE_BASE="http://${PROBE_HOST}:${ES_HTTP_PORT}"

case "${ES_ARCH_RAW}" in
  x86_64|amd64)  ES_ARCH="x86_64" ;;
  aarch64|arm64) ES_ARCH="aarch64" ;;
  *) error "不支持的 CPU 架构：${ES_ARCH_RAW}（仅支持 x86_64 / aarch64）" ;;
esac

trap cleanup EXIT

TARBALL_NAME="elasticsearch-${ES_VER}-linux-${ES_ARCH}.tar.gz"
DOWNLOAD_URL="${ELASTICSEARCH_DOWNLOAD_URL:-https://artifacts.elastic.co/downloads/elasticsearch/${TARBALL_NAME}}"

info "开始安装 Elasticsearch ${ES_VER}（裸机单机形态，架构：${ES_ARCH}，自带 JDK，无需系统 Java）..."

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
      20.04|22.04)
        PKG_MGR="apt-get"
        ;;
      *)
        error "仅支持 Ubuntu 20.04/22.04，当前版本：${OS_VER:-未知}"
        ;;
    esac
    ;;
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in
      7|8|9)
        PKG_MGR="yum"
        ;;
      *)
        error "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}"
        ;;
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

# 必须以 systemd 作为 PID 1 托管服务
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
  for c in tar sed grep sha512sum useradd groupadd find gzip curl install mktemp openssl; do
    if ! command -v "${c}" >/dev/null 2>&1; then
      missing+=("${c}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/grep/sha512sum/useradd/groupadd/gzip/find/curl/openssl），不访问软件源"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip sed coreutils findutils grep shadow-utils curl openssl)
  else
    pkg_list=(tar gzip sed coreutils findutils grep passwd curl ca-certificates openssl)
  fi
  if ! install_packages "${pkg_list[@]}"; then
    warn "${PKG_MGR} 安装依赖失败（离线环境且缺少 ${missing[*]}）"
  fi
  for c in "${missing[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || error "缺少必要命令：${c}，请先手动安装对应软件包后重试（离线环境请提前准备）"
  done
}

ensure_base_tools

# ---------- 2. 检查/设置 vm.max_map_count（ES 要求 >= 262144） ----------
ensure_max_map_count() {
  local current
  current="$(sysctl -n vm.max_map_count 2>/dev/null || cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -ge "${MAX_MAP_COUNT}" ]; then
    info "vm.max_map_count=${current}（>= ${MAX_MAP_COUNT}）检查通过"
    return 0
  fi
  info "vm.max_map_count=${current} 低于 ${MAX_MAP_COUNT}，尝试 sysctl -w 设置并持久化到 ${MAX_MAP_COUNT_FILE}..."
  if ! sysctl -w "vm.max_map_count=${MAX_MAP_COUNT}" >/dev/null 2>&1; then
    error "无法设置 vm.max_map_count（当前 ${current}，需要 ${MAX_MAP_COUNT}）：权限不足或内核只读。请以 root 执行：sysctl -w vm.max_map_count=${MAX_MAP_COUNT} && echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}，或联系管理员处理"
  fi
  if ! mkdir -p /etc/sysctl.d; then
    error "无法创建 /etc/sysctl.d，无法持久化 vm.max_map_count；请以 root 处理"
  fi
  if ! printf 'vm.max_map_count=%s\n' "${MAX_MAP_COUNT}" > "${MAX_MAP_COUNT_FILE}"; then
    error "已临时设置 vm.max_map_count，但无法写入 ${MAX_MAP_COUNT_FILE}；请以 root 执行：echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}"
  fi
  chmod 0644 "${MAX_MAP_COUNT_FILE}" 2>/dev/null || true
  current="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -lt "${MAX_MAP_COUNT}" ]; then
    error "vm.max_map_count 设置后仍为 ${current}（< ${MAX_MAP_COUNT}），请以 root 检查内核参数与容器权限"
  fi
  info "vm.max_map_count 已设置为 ${MAX_MAP_COUNT} 并持久化写入 ${MAX_MAP_COUNT_FILE}"
}

ensure_max_map_count

# ---------- 3. 定位本地安装包（离线优先），否则下载；SHA512 校验 ----------
expected_sha512() {
  if [ -n "${ELASTICSEARCH_SHA512:-}" ]; then
    printf '%s' "${ELASTICSEARCH_SHA512}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
    return 0
  fi
  case "${ES_VER}:${ES_ARCH}" in
    9.6.0:x86_64)  printf '%s' "${ES_960_SHA512_X86_64}" ;;
    9.6.0:aarch64) printf '%s' "${ES_960_SHA512_AARCH64}" ;;
    *)             printf '%s' "" ;;
  esac
}

verify_tarball() {  # $1=文件 $2=期望 sha512 $3=是否跳过(0/1)
  local file="$1" expected="$2" skip="$3" actual
  if [ "${skip}" = "1" ]; then
    warn "已通过 ELASTICSEARCH_SKIP_CHECKSUM=1 跳过 SHA512 校验，仅执行 tar 压缩包完整性检查..."
    if ! run_timeout 600 tar -tzf "${file}" >/dev/null 2>/dev/null; then
      error "安装包 tar 完整性检查失败（文件损坏或无法读取）：${file}"
    fi
    info "tar 完整性检查通过（未校验 SHA512）：${file}"
    return 0
  fi
  if [ -z "${expected}" ]; then
    error "未内置 Elasticsearch ${ES_VER}（${ES_ARCH}）的 SHA512，请通过 ELASTICSEARCH_SHA512=<128位hex> 指定，或设置 ELASTICSEARCH_SKIP_CHECKSUM=1 跳过（仍做 tar 完整性检查）"
  fi
  command -v sha512sum >/dev/null 2>&1 || error "未找到 sha512sum，无法校验安装包 SHA512（coreutils）"
  info "计算安装包 SHA512（文件约 850MB，请稍候）：${file}"
  actual="$(sha512sum "${file}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
  if [ "${actual}" != "${expected}" ]; then
    error "Elasticsearch 安装包 SHA512 校验失败！期望 ${expected}，实际 ${actual}；文件可能损坏或被篡改：${file}"
  fi
  info "Elasticsearch 安装包 SHA512 校验通过：${actual}"
}

download_file() {  # $1=URL $2=目标文件
  local url="$1" dest="$2"
  mkdir -p "$(dirname "${dest}")"
  info "开始下载 Elasticsearch 安装包：${url}"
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
if [ -n "${ELASTICSEARCH_TARBALL:-}" ]; then
  [ -f "${ELASTICSEARCH_TARBALL}" ] || error "ELASTICSEARCH_TARBALL 指定的文件不存在：${ELASTICSEARCH_TARBALL}"
  TARBALL="${ELASTICSEARCH_TARBALL}"
  info "使用 ELASTICSEARCH_TARBALL 指定的本地安装包：${TARBALL}"
elif [ -n "${ES_TARBALL:-}" ]; then
  [ -f "${ES_TARBALL}" ] || error "ES_TARBALL 指定的文件不存在：${ES_TARBALL}"
  TARBALL="${ES_TARBALL}"
  info "使用 ES_TARBALL 指定的本地安装包：${TARBALL}"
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
    error "Elasticsearch 安装包下载失败：${DOWNLOAD_URL}
       官方下载页：https://www.elastic.co/downloads/elasticsearch（选择 Linux ${ES_ARCH} 包）
       离线安装请手动下载 ${TARBALL_NAME}，放到 ${SRC_ROOT}/ 或脚本同目录 ${SCRIPT_DIR}/ 后重新执行；
       也可通过 ELASTICSEARCH_TARBALL=/path/to/${TARBALL_NAME}（或 ES_TARBALL）显式指定，
       或设置 ELASTICSEARCH_DOWNLOAD_URL 指向内网镜像。"
  fi
  info "下载完成：${TARBALL}"
fi

verify_tarball "${TARBALL}" "$(expected_sha512)" "${ELASTICSEARCH_SKIP_CHECKSUM:-0}"

# ---------- 4. 解压到临时目录并校验解压结果 ----------
WORK_TMP="$(mktemp -d)"
info "创建临时工作目录：${WORK_TMP}"
EXTRACT_DIR="${WORK_TMP}/elasticsearch"
mkdir -p "${EXTRACT_DIR}"
TAR_LOG="${WORK_TMP}/tar.stderr.log"

info "解压 Elasticsearch 安装包（tar --no-same-owner，忽略旧时间戳类 stderr 警告）..."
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

ES_BIN_FOUND="$(find "${EXTRACT_DIR}" -maxdepth 4 -type f -path '*/bin/elasticsearch' | head -n 1 || true)"
[ -n "${ES_BIN_FOUND}" ] || error "解压后未找到 bin/elasticsearch，请检查安装包：${TARBALL}"
ES_SRC_DIR="$(cd "$(dirname "${ES_BIN_FOUND}")/.." && pwd)"
for need in bin/elasticsearch config/jvm.options config/log4j2.properties; do
  [ -e "${ES_SRC_DIR}/${need}" ] || error "安装包缺少必要文件：${need}（${TARBALL}）"
done
if [ -x "${ES_SRC_DIR}/jdk/bin/java" ]; then
  info "安装包自带 JDK：${ES_SRC_DIR}/jdk（无需系统 Java）"
fi

# ---------- 5. 停止旧服务并检查端口 ----------
if systemctl is-active --quiet elasticsearch 2>/dev/null; then
  info "检测到 elasticsearch 服务正在运行，先停止以安全替换二进制与配置..."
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
    error "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）或停止冲突服务后重试"
  fi
}
check_port_free "${ES_HTTP_PORT}"
check_port_free "${ES_TRANSPORT_PORT}"

# ---------- 6. 创建无登录系统用户 elasticsearch 与目录 ----------
if ! getent group elasticsearch >/dev/null 2>&1; then
  info "创建系统用户组 elasticsearch..."
  groupadd --system elasticsearch || error "创建用户组 elasticsearch 失败"
fi
if id -u elasticsearch >/dev/null 2>&1; then
  info "系统用户 elasticsearch 已存在，跳过创建"
else
  info "创建无登录系统用户 elasticsearch..."
  NOLOGIN_BIN="$(command -v nologin || true)"
  [ -n "${NOLOGIN_BIN}" ] || NOLOGIN_BIN="/sbin/nologin"
  useradd --system --no-create-home --shell "${NOLOGIN_BIN}" --gid elasticsearch elasticsearch \
    || error "创建系统用户 elasticsearch 失败"
fi

info "准备数据目录 ${ES_DATA_DIR} 与日志目录 ${ES_LOG_DIR}（elasticsearch:elasticsearch 0750）..."
mkdir -p "${ES_DATA_DIR}" "${ES_LOG_DIR}"
chown -R elasticsearch:elasticsearch "${ES_DATA_DIR}" "${ES_LOG_DIR}"
chmod 0750 "${ES_DATA_DIR}" "${ES_LOG_DIR}"
if [ -n "$(find "${ES_DATA_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  info "数据目录 ${ES_DATA_DIR} 已有内容，将保留现有数据（重复安装不初始化数据）"
fi

# ---------- 7. 安装到 /opt/elasticsearch（替换旧二进制，保留数据） ----------
info "安装 Elasticsearch 到 ${INSTALL_DIR}（替换旧二进制，保留 ${ES_DATA_DIR} 数据）..."
rm -rf "${INSTALL_DIR}"
install -d -m 0755 "${INSTALL_DIR}"
cp -a "${ES_SRC_DIR}/." "${INSTALL_DIR}/" || error "复制 Elasticsearch 到 ${INSTALL_DIR} 失败"
chown -R root:root "${INSTALL_DIR}"
chmod -R u+rwX,go+rX "${INSTALL_DIR}"
[ -x "${INSTALL_DIR}/bin/elasticsearch" ] || error "安装后未找到可执行文件 ${INSTALL_DIR}/bin/elasticsearch"

# ---------- 8. 复制包内 config/ 到 /etc/elasticsearch/ 并生成配置 ----------
info "复制安装包 config/ 到 ${CONF_DIR}（含 jvm.options / log4j2.properties 等）..."
install -d -m 0750 -o root -g elasticsearch "${CONF_DIR}"
cp -a "${INSTALL_DIR}/config/." "${CONF_DIR}/" || error "复制 config 模板到 ${CONF_DIR} 失败"
[ -f "${CONF_DIR}/jvm.options" ]        || error "配置目录缺少 jvm.options：${CONF_DIR}"
[ -f "${CONF_DIR}/log4j2.properties" ]  || error "配置目录缺少 log4j2.properties：${CONF_DIR}"
install -d -m 0750 -o root -g elasticsearch "${CONF_DIR}/jvm.options.d"

info "生成配置文件：${CONF_FILE}（cluster.name=${ES_CLUSTER_NAME}，node.name=${ES_NODE_NAME}，discovery.type=single-node）..."
YML_TMP="${CONF_FILE}.tmp.$$"
sed -e "s|__CLUSTER_NAME__|${ES_CLUSTER_NAME}|g" \
    -e "s|__NODE_NAME__|${ES_NODE_NAME}|g" \
    -e "s|__HTTP_HOST__|${ES_HTTP_HOST}|g" \
    -e "s|__HTTP_PORT__|${ES_HTTP_PORT}|g" \
    -e "s|__TRANSPORT_PORT__|${ES_TRANSPORT_PORT}|g" \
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

info "写入堆参数：${CONF_DIR}/jvm.options.d/heap.options（${ES_HEAP_OPTS}）..."
HEAP_FILE="${CONF_DIR}/jvm.options.d/heap.options"
HEAP_TMP="${HEAP_FILE}.tmp.$$"
{
  printf '%s\n' '# Elasticsearch JVM 堆配置（由 install-elasticsearch.sh 生成）'
  printf '%s\n' '# 覆盖 jvm.options 中的默认堆大小；修改后请重启 elasticsearch 服务'
  for opt in ${ES_HEAP_OPTS}; do
    printf '%s\n' "${opt}"
  done
} > "${HEAP_TMP}"
chown root:elasticsearch "${HEAP_TMP}"
chmod 0640 "${HEAP_TMP}"
mv -f "${HEAP_TMP}" "${HEAP_FILE}"

# 配置目录 root:elasticsearch 0750；所有配置文件 0640（禁止组可写）
chown -R root:elasticsearch "${CONF_DIR}"
find "${CONF_DIR}" -type d -exec chmod 0750 {} +
find "${CONF_DIR}" -type f -exec chmod 0640 {} +
info "配置权限已设置：${CONF_DIR} root:elasticsearch 0750，配置文件 0640（组不可写）"

# ---------- 8.1 按安全模式配置 TLS/认证（默认 secure） ----------
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  info "安全模式：secure（HTTP TLS + transport TLS + 强口令）"
  es_security_generate_certs
else
  info "安全模式：insecure（显式关闭认证、明文 HTTP，仅限隔离内网/测试环境）"
fi
es_security_apply_config "${ES_SECURITY_MODE}"
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  es_security_fix_cert_permissions
fi
# 重复安装时保留既有凭据文件并确保仅 root 可读（不因配置目录递归 chown 泄露给 elasticsearch 组）
if [ -f "${ES_CREDENTIALS_FILE}" ]; then
  chown root:root "${ES_CREDENTIALS_FILE}"
  chmod 0600 "${ES_CREDENTIALS_FILE}"
fi

# ---------- 8.2 预创建 elasticsearch.keystore ----------
# Elasticsearch 9.x 启动时若配置目录缺少 elasticsearch.keystore，会尝试在配置目录创建
# elasticsearch.keystore.tmp 并升级；而配置目录按安全要求为 root:elasticsearch 0750
# （elasticsearch 用户无写权限），会导致启动报 exit code 78。这里临时允许组写，以
# elasticsearch 用户预创建 keystore 后恢复目录 0750，后续启动只需读取即可。
es_security_ensure_keystore

# ---------- 9. 安装 systemd 服务并启动 ----------
info "部署 systemd 服务：${SERVICE_FILE}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/elasticsearch.service" "${SERVICE_FILE}"
systemctl daemon-reload
systemctl enable elasticsearch
info "启动 Elasticsearch 服务..."
if ! systemctl restart elasticsearch; then
  echo "[ERROR] systemctl restart elasticsearch 失败，最近信息：" >&2
  systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
  journalctl -u elasticsearch -n 50 --no-pager 2>&1 || true
  error "Elasticsearch 服务启动失败，请排查：journalctl -u elasticsearch -n 100 --no-pager"
fi

# ---------- 10. 等待就绪 / 安全模式初始化 ----------
READY=0
STATUS=""
HEALTH_BODY=""
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  info "等待 Elasticsearch HTTPS（TLS）就绪（https://${PROBE_HOST}:${ES_HTTP_PORT}，最多 ${WAIT_TIMEOUT} 秒）..."
  if ! es_security_wait_https_ready "${WAIT_TIMEOUT}"; then
    echo "[ERROR] Elasticsearch HTTPS 在 ${WAIT_TIMEOUT} 秒内未就绪，请排查以下信息：" >&2
    systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
    echo "[ERROR] journalctl -u elasticsearch -n 80 --no-pager：" >&2
    journalctl -u elasticsearch -n 80 --no-pager 2>&1 || true
    echo "[ERROR] 建议检查：配置 ${CONF_FILE} 中 xpack.security.http.ssl 配置；证书权限（certs/ root:elasticsearch 0750，文件 0640；ca/ root:elasticsearch 0750，ca/ca.key root:root 0600）；端口 ${ES_HTTP_PORT}/${ES_TRANSPORT_PORT}；vm.max_map_count；日志 ${ES_LOG_DIR}" >&2
    exit 1
  fi
  info "Elasticsearch HTTPS 已就绪，开始初始化 elastic / kibana_system 强口令..."
  es_security_bootstrap_passwords
  API_BASE="https://${PROBE_HOST}:${ES_HTTP_PORT}"
  API_CA="${ES_CA_CERT}"
  API_USER="elastic"
  API_PASS="${ES_SECURITY_ELASTIC_PASSWORD}"
  info "等待带认证的集群 health green/yellow（最多 ${WAIT_TIMEOUT} 秒）..."
  if ! es_security_wait_auth_health "${ES_SECURITY_ELASTIC_PASSWORD}" "${WAIT_TIMEOUT}"; then
    journalctl -u elasticsearch -n 80 --no-pager 2>&1 | tail -n 80 || true
    error "Elasticsearch 已启用 HTTPS，但使用 elastic 凭据访问 _cluster/health 未通过（${WAIT_TIMEOUT} 秒）"
  fi
  HEALTH_BODY="$(api_curl "${API_BASE}/_cluster/health" 2>/dev/null)" \
    || error "使用 elastic 凭据访问集群 health 失败：${API_BASE}/_cluster/health"
  STATUS="$(json_status "${HEALTH_BODY}")"
  case "${STATUS}" in
    green|yellow) ;;
    *) error "Elasticsearch 集群 health 异常：${STATUS:-未知}（要求非 red）" ;;
  esac
  UNAUTH_CODE="$(run_timeout 15 curl -s -o /dev/null -w '%{http_code}' --noproxy '*' \
    --cacert "${ES_CA_CERT}" "${API_BASE}/" 2>/dev/null || true)"
  case "${UNAUTH_CODE}" in
    401|403) ;;
    *) error "安全模式校验失败：未认证 HTTPS 请求返回 HTTP ${UNAUTH_CODE:-连接失败}（期望 401/403，请检查 ${CONF_FILE}）" ;;
  esac
  info "安全校验通过：HTTPS/TLS 已启用，elastic 认证成功，未认证请求被拒绝（HTTP ${UNAUTH_CODE}）"
else
  API_BASE="${PROBE_BASE}"
  API_CA=""
  API_USER=""
  API_PASS=""
  info "等待 Elasticsearch 就绪（${PROBE_BASE}/_cluster/health，最多 ${WAIT_TIMEOUT} 秒）..."
  WAIT_START="$(date +%s)"
  while :; do
    if HEALTH_BODY="$(run_timeout 15 curl -fsS --noproxy '*' "${PROBE_BASE}/_cluster/health?wait_for_status=yellow&timeout=5s" 2>/dev/null)"; then
      STATUS="$(json_status "${HEALTH_BODY}")"
      case "${STATUS}" in
        green|yellow)
          READY=1
          break
          ;;
      esac
    fi
    if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_TIMEOUT}" ]; then
      break
    fi
    sleep 2
  done

  if [ "${READY}" -ne 1 ]; then
    echo "[ERROR] Elasticsearch 在 ${WAIT_TIMEOUT} 秒内未就绪，请排查以下信息：" >&2
    systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
    echo "[ERROR] journalctl -u elasticsearch -n 50 --no-pager：" >&2
    journalctl -u elasticsearch -n 50 --no-pager 2>&1 || true
    echo "[ERROR] 建议检查：vm.max_map_count=$(sysctl -n vm.max_map_count 2>/dev/null || echo 未知)（需 >= ${MAX_MAP_COUNT}）；数据/日志目录权限（elasticsearch:elasticsearch 0750）；配置 ${CONF_FILE}；端口 ${ES_HTTP_PORT}/${ES_TRANSPORT_PORT} 是否被占用；日志目录 ${ES_LOG_DIR}" >&2
    exit 1
  fi
  rm -f "${ES_CREDENTIALS_FILE}"
  info "Elasticsearch 集群 health 正常：status=${STATUS}（insecure 模式）"
fi

# ---------- 11. 版本校验（curl 根端点 version.number=9.6.0） ----------
info "校验版本（${API_BASE}/ 的 version.number）..."
INFO_BODY="$(api_curl "${API_BASE}/" 2>/dev/null)" \
  || error "访问根端点失败：${API_BASE}/"
ACTUAL_VER="$(json_version_number "${INFO_BODY}")"
if [ "${ACTUAL_VER}" != "${ES_VER}" ]; then
  error "版本校验失败：期望 version.number=${ES_VER}，实际 ${ACTUAL_VER:-空}（根端点输出：${INFO_BODY}）"
fi
info "版本校验通过：Elasticsearch ${ACTUAL_VER}"

# ---------- 12. 测试索引创建 / 写入 / 读取 / 删除 ----------
INDEX_NAME="es-verify-$(date +%Y%m%d%H%M%S)-$$"
CLEAN_INDEX="${INDEX_NAME}"
info "创建测试索引：${INDEX_NAME}（1 主分片 / 0 副本）"
CREATE_OUT="$(api_curl -X PUT -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' \
  "${API_BASE}/${INDEX_NAME}" 2>/dev/null)" || error "创建测试索引失败：${INDEX_NAME}"
printf '%s' "${CREATE_OUT}" | grep -Fq '"acknowledged":true' \
  || error "创建测试索引返回异常：${CREATE_OUT}"

TEST_MSG="elasticsearch-verify-$(date +%s)-$$"
DOC_BODY="{\"message\":\"${TEST_MSG}\",\"mode\":\"standalone\"}"
info "写入测试文档：PUT /${INDEX_NAME}/_doc/1 ..."
WRITE_OUT="$(api_curl -X PUT -H 'Content-Type: application/json' \
  -d "${DOC_BODY}" "${API_BASE}/${INDEX_NAME}/_doc/1?refresh=true" 2>/dev/null)" \
  || error "写入测试文档失败"
printf '%s' "${WRITE_OUT}" | grep -Fq '"_id":"1"' \
  || error "写入测试文档返回异常：${WRITE_OUT}"

info "读取并校验测试文档内容..."
READ_OUT="$(api_curl "${API_BASE}/${INDEX_NAME}/_doc/1" 2>/dev/null)" \
  || error "读取测试文档失败"
printf '%s' "${READ_OUT}" | grep -Fq '"found":true' \
  || error "读取测试文档未找到：${READ_OUT}"
printf '%s' "${READ_OUT}" | grep -Fq "\"message\":\"${TEST_MSG}\"" \
  || error "文档内容校验失败（期望 ${TEST_MSG}，实际：${READ_OUT}）"
info "文档读写校验通过：${TEST_MSG}"

info "删除测试索引：${INDEX_NAME}"
DELETE_OUT="$(api_curl -X DELETE "${API_BASE}/${INDEX_NAME}" 2>/dev/null)" \
  || error "删除测试索引失败：${INDEX_NAME}"
printf '%s' "${DELETE_OUT}" | grep -Fq '"acknowledged":true' \
  || error "删除测试索引返回异常：${DELETE_OUT}"
CLEAN_INDEX=""
info "测试索引已清理"

# ---------- 13. 安装结果汇总 ----------
echo "=============================================================="
info "Elasticsearch ${ES_VER} 裸机单机安装完成！"
info "版本：${ACTUAL_VER}"
info "安全模式：${ES_SECURITY_MODE}"
info "配置目录：${CONF_DIR}（ES_PATH_CONF=${CONF_DIR}，root:elasticsearch 0750，配置 0640）"
info "配置文件：${CONF_FILE}（cluster.name=${ES_CLUSTER_NAME}，node.name=${ES_NODE_NAME}，discovery.type=single-node）"
info "堆配置：${CONF_DIR}/jvm.options.d/heap.options（${ES_HEAP_OPTS}）"
info "安装目录：${INSTALL_DIR}（官方 tarball 自带 JDK，无需系统 Java）"
info "数据目录：${ES_DATA_DIR}（elasticsearch:elasticsearch 0750，重复安装保留数据）"
info "日志目录：${ES_LOG_DIR}（elasticsearch:elasticsearch 0750）"
info "服务管理：systemctl status|start|stop|restart elasticsearch（已设置开机自启）"
info "日志查看：journalctl -u elasticsearch -f   或   ls ${ES_LOG_DIR}"
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  info "监听：HTTPS ${ES_HTTP_HOST}:${ES_HTTP_PORT}（TLS），transport TLS ${ES_TRANSPORT_PORT}（单机不参与集群通信）"
  info "TLS 证书：CA=${ES_CA_CERT}；节点证书=${CONF_DIR}/certs/node.crt；CA 私钥=${CONF_DIR}/ca/ca.key（仅 root 0600）"
  info "登录凭据：${ES_CREDENTIALS_FILE}（0600 root:root，含 elastic 与 kibana_system 强密码）"
  info "查看凭据：sudo cat ${ES_CREDENTIALS_FILE}（请妥善保管/备份，不要提交仓库）"
  info "版本验证：curl -fsS --cacert ${ES_CA_CERT} -u \"elastic:<密码>\" https://${PROBE_HOST}:${ES_HTTP_PORT}/"
  info "健康检查：curl -fsS --cacert ${ES_CA_CERT} -u \"elastic:<密码>\" 'https://${PROBE_HOST}:${ES_HTTP_PORT}/_cluster/health?pretty'"
  info "索引列表：curl -fsS --cacert ${ES_CA_CERT} -u \"elastic:<密码>\" 'https://${PROBE_HOST}:${ES_HTTP_PORT}/_cat/indices?v'"
  info "客户端/Kibana 连接：https://${PROBE_HOST}:${ES_HTTP_PORT}，CA 证书 ${ES_CA_CERT}，账号 elastic 或 kibana_system（密码见凭据文件）"
  echo "  创建索引：curl -fsS --cacert ${ES_CA_CERT} -u \"elastic:<密码>\" -X PUT -H 'Content-Type: application/json' -d '{\"settings\":{\"number_of_shards\":1,\"number_of_replicas\":0}}' https://${PROBE_HOST}:${ES_HTTP_PORT}/demo"
  info "切换模式：sudo ../manage.sh single security insecure（无认证明文，仅测试）| secure（TLS+强口令）| status"
else
  info "监听：HTTP ${ES_HTTP_HOST}:${ES_HTTP_PORT}，transport ${ES_TRANSPORT_PORT}（单机不参与集群通信）"
  info "安全模式元数据：${ES_SECURITY_ENV_FILE}（ES_SECURITY_MODE=insecure）"
  info "版本验证：curl -fsS ${PROBE_BASE}/"
  info "健康检查：curl -fsS '${PROBE_BASE}/_cluster/health?pretty'"
  info "索引列表：curl -fsS '${PROBE_BASE}/_cat/indices?v'"
  echo "  创建索引：curl -fsS -X PUT -H 'Content-Type: application/json' -d '{\"settings\":{\"number_of_shards\":1,\"number_of_replicas\":0}}' ${PROBE_BASE}/demo"
  echo "  写入文档：curl -fsS -X PUT -H 'Content-Type: application/json' -d '{\"message\":\"hello\"}' '${PROBE_BASE}/demo/_doc/1?refresh=true'"
  warn "当前显式使用 insecure 模式：xpack.security.enabled=false（无认证、明文 HTTP），仅适用于隔离内网/测试环境；"
  warn "生产请使用默认 secure 模式（TLS + 强口令），或切换：sudo ../manage.sh single security secure"
fi
info "防火墙放行（按需，仅内网/运维网段，禁止对公网开放）："
echo "       CentOS/Kylin: firewall-cmd --permanent --add-rich-rule='rule family=\"ipv4\" source address=\"<内网网段>\" port port=${ES_HTTP_PORT} protocol=tcp accept' && firewall-cmd --reload"
echo "       Ubuntu: ufw allow from <内网网段> to any port ${ES_HTTP_PORT} proto tcp"
if [ "${ES_SECURITY_MODE}" = "secure" ]; then
  warn "请备份 ${CONF_DIR}（含 TLS 证书与 CA 私钥）、${ES_CREDENTIALS_FILE} 与数据目录；限制 ${ES_HTTP_PORT} 仅应用/运维网段与 ${ES_TRANSPORT_PORT} 仅本机/集群内网访问"
fi
echo "=============================================================="
