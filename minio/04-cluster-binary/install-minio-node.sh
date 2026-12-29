#!/usr/bin/env bash
# =============================================================================
# MinIO 裸机二进制 4 节点分布式集群 —— 单节点安装脚本
# 兼容：CentOS/RHEL 7/8/9、银河麒麟 V10（yum 分支）、Ubuntu 20.04/22.04
#
# 用法（四台机器分别执行，MINIO_CLUSTER_NODES 四台保持一致）：
#   sudo MINIO_CLUSTER_NODES="minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4" \
#        bash install-minio-node.sh
#
# 说明：
#   - 官方归档发布页：https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z
#     （历史下载页：https://min.io/download ；归档前二进制按架构提供 linux-amd64 / linux-arm64，
#     当前 dl.min.io 返回 410；脚本按 uname -m 自动识别 amd64/arm64，源码同样兼容两架构）；
#   - MinIO 社区版已 source-only 分发；脚本优先使用本地预置二进制
#     （MINIO_BIN 或 /usr/local/src/minio、脚本同目录 minio、/root/minio），
#     其次尝试固定 tag 源码构建，最后才尝试下载；
#   - 四节点使用相同 MINIO_ROOT_USER / MINIO_ROOT_PASSWORD，每节点数据目录
#     /var/lib/minio/data，组成 1 个分布式 Erasure Coding 集群（4 drives）；
#   - 可环境变量：MINIO_CLUSTER_NODES、MINIO_NODE_NAME、MINIO_BIN、MC_BIN、
#     MINIO_ROOT_USER、MINIO_ROOT_PASSWORD、MINIO_API_PORT（默认 9000）、
#     MINIO_CONSOLE_PORT（默认 9001）、MINIO_VERSION、WAIT_TIMEOUT、
#     WAIT_CLUSTER_TIMEOUT（默认 0，不等待全集群）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
MC_VERSION="${MC_VERSION:-RELEASE.2025-08-13T08-35-41Z}"
MINIO_COMMIT="${MINIO_COMMIT:-9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a}"
MINIO_COMMIT_SHORT="${MINIO_COMMIT_SHORT:-9e49d5e7a648}"
MC_COMMIT="${MC_COMMIT:-7394ce0dd2a80935aded936b09fa12cbb3cb8096}"
MC_COMMIT_SHORT="${MC_COMMIT_SHORT:-7394ce0dd2a8}"
MINIO_CLUSTER_NODES="${MINIO_CLUSTER_NODES:-}"
MINIO_NODE_NAME="${MINIO_NODE_NAME:-}"
MINIO_BIN="${MINIO_BIN:-}"
MC_BIN="${MC_BIN:-}"
MINIO_BIN_SHA256="${MINIO_BIN_SHA256:-}"
MINIO_SRC_TARBALL="${MINIO_SRC_TARBALL:-}"
MC_SRC_TARBALL="${MC_SRC_TARBALL:-}"
MINIO_BUILD_FROM_SOURCE="${MINIO_BUILD_FROM_SOURCE:-1}"
MINIO_GOPROXY="${MINIO_GOPROXY:-https://goproxy.cn,direct}"
MINIO_BIN_PATH="/usr/local/bin/minio"
MC_BIN_PATH="/usr/local/bin/mc"
MINIO_USER="${MINIO_USER:-minio}"
MINIO_GROUP="${MINIO_GROUP:-minio}"
MINIO_DATA_DIR="${MINIO_DATA_DIR:-/var/lib/minio/data}"
MINIO_CONF_DIR="${MINIO_CONF_DIR:-/etc/minio}"
MINIO_ENV_FILE="${MINIO_CONF_DIR}/minio.env"
CLUSTER_ENV_FILE="${MINIO_CONF_DIR}/cluster.env"
MINIO_SERVICE_FILE="/etc/systemd/system/minio.service"
MINIO_API_PORT="${MINIO_API_PORT:-9000}"
MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-9001}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-ChangeMe_123}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"
SRC_ROOT="/usr/local/src"

MINIO_SRC_URL="${MINIO_SRC_URL:-https://codeload.github.com/minio/minio/tar.gz/refs/tags/${MINIO_VERSION}}"
MC_SRC_URL="${MC_SRC_URL:-https://codeload.github.com/minio/mc/tar.gz/refs/tags/${MC_VERSION}}"
MC_DOWNLOAD_URL="${MC_DOWNLOAD_URL:-https://dl.min.io/client/mc/release/linux-$(case "$(uname -m)" in aarch64|arm64) echo arm64;; *) echo amd64;; esac)/mc}"
case "$(uname -m)" in
  x86_64|amd64)  MINIO_ARCH="amd64" ;;
  aarch64|arm64) MINIO_ARCH="arm64" ;;
  *)             MINIO_ARCH="amd64" ;;
esac
MINIO_DOWNLOAD_URL="${MINIO_DOWNLOAD_URL:-https://dl.min.io/server/minio/release/linux-${MINIO_ARCH}/archive/minio.${MINIO_VERSION}}"
MINIO_SOURCE_DESC=""
MC_SOURCE_DESC=""

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/minio.service" ] || die "未找到模板：${SCRIPT_DIR}/minio.service"
[ -n "${MINIO_CLUSTER_NODES}" ] || die "缺少 MINIO_CLUSTER_NODES，示例：MINIO_CLUSTER_NODES=\"minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4\" bash $0"

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${MINIO_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 4 ] || die "MINIO_CLUSTER_NODES 需包含恰好 4 个节点（name=IPv4），当前：${MINIO_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || die "MINIO_CLUSTER_NODES 存在空节点"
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
if [ -n "${MINIO_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${MINIO_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || die "MINIO_NODE_NAME=${MINIO_NODE_NAME} 不在 MINIO_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("${i}")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || die "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 MINIO_NODE_NAME=minio1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"; NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${MINIO_SKIP_IP_CHECK:-0}" = "1" ]; then
    log_warn "已通过 MINIO_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    die "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi

SERVER_ARGS=""
for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
  [ -n "${SERVER_ARGS}" ] && SERVER_ARGS+=" "
  SERVER_ARGS+="http://${CLUSTER_IPS[$i]}:${MINIO_API_PORT}${MINIO_DATA_DIR}"
done

log_info "本机节点：${NODE_NAME}（${NODE_IP}）；集群节点：${MINIO_CLUSTER_NODES}"
log_info "分布式端点：${SERVER_ARGS}"

# ---------- 1. 操作系统与基础依赖 ----------
[ -r /etc/os-release ] || die "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"; OS_VERSION_ID="${VERSION_ID:-}"
log_info "检测到操作系统：${OS_ID} ${OS_VERSION_ID}，架构：${MINIO_ARCH}"
PKG_MGR=""
case "${OS_ID}" in
  centos|rhel|rocky|almalinux|ol) PKG_MGR="yum" ;;
  kylin)
    KYLIN_MAJOR="${OS_VERSION_ID#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    [ "${KYLIN_MAJOR}" = "10" ] || die "仅支持 Kylin V10，当前版本：${OS_VERSION_ID:-未知}"
    PKG_MGR="yum"
    ;;
  ubuntu|debian) PKG_MGR="apt" ;;
  *) die "不支持的操作系统：${OS_ID}（仅支持 CentOS/RHEL 系、Kylin V10 与 Ubuntu/Debian 系）" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，本脚本要求 systemd 环境"
[ -d /run/systemd/system ] || die "当前环境未以 systemd 运行（PID 1 不是 systemd）"

install_missing_deps() {
  local need=() c
  for c in curl tar sha256sum awk sed grep; do
    command -v "${c}" >/dev/null 2>&1 || need+=("${c}")
  done
  [ -f /etc/ssl/certs/ca-certificates.crt ] || [ -f /etc/pki/tls/certs/ca-bundle.crt ] || need+=("ca-certificates")
  if [ "${#need[@]}" -eq 0 ]; then
    log_sub "curl/tar/sha256sum 等基础命令已就绪，跳过包管理器安装（兼容离线环境）"
    return 0
  fi
  log_info "安装缺失依赖：${need[*]} ..."
  if [ "${PKG_MGR}" = "yum" ]; then
    yum install -y "${need[@]}" || die "yum 安装依赖失败（离线环境请预装 ${need[*]}）"
  else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || die "apt-get update 失败"
    apt-get install -y "${need[@]}" || die "apt-get 安装依赖失败"
  fi
}
install_missing_deps

# ---------- 2. 获取 MinIO / mc 二进制 ----------
go_version_at_least() {
  local req="$1" cur
  command -v go >/dev/null 2>&1 || return 1
  cur="$(go env GOVERSION 2>/dev/null | sed 's/^go//')" || return 1
  [ -n "${cur}" ] || return 1
  case "${cur}" in devel*|*devel*) return 1 ;; esac
  [ "$(printf '%s\n%s\n' "${req}" "${cur}" | sort -V | head -n 1)" = "${req}" ]
}
try_build_minio_from_source() {
  [ "${MINIO_BUILD_FROM_SOURCE}" = "1" ] || return 1
  command -v go >/dev/null 2>&1 || return 1
  go_version_at_least "1.24.8" || { log_warn "本机 Go 版本低于 1.24.8，跳过 MinIO 源码构建"; return 1; }
  local tmpdir src_tar ldflags
  tmpdir="$(mktemp -d)"; src_tar="${tmpdir}/minio-src.tar.gz"
  if [ -n "${MINIO_SRC_TARBALL}" ]; then
    [ -f "${MINIO_SRC_TARBALL}" ] || { rm -rf "${tmpdir}"; return 1; }
    cp "${MINIO_SRC_TARBALL}" "${src_tar}"
  else
    log_info "未找到本地 MinIO 二进制，尝试下载固定源码包：${MINIO_SRC_URL}"
    curl -fSL --connect-timeout 10 --max-time 180 -o "${src_tar}" "${MINIO_SRC_URL}" 2>/dev/null || { rm -rf "${tmpdir}"; return 1; }
  fi
  log_info "从源码构建 MinIO ${MINIO_VERSION}（Go $(go env GOVERSION)，耗时可能数分钟）..."
  mkdir -p "${tmpdir}/src" && tar -xzf "${src_tar}" -C "${tmpdir}/src" --strip-components=1 || { rm -rf "${tmpdir}"; return 1; }
  ldflags="-s -w -X github.com/minio/minio/cmd.Version=${MINIO_VERSION} -X github.com/minio/minio/cmd.ReleaseTag=${MINIO_VERSION} -X github.com/minio/minio/cmd.CommitID=${MINIO_COMMIT} -X github.com/minio/minio/cmd.ShortCommitID=${MINIO_COMMIT_SHORT} -X github.com/minio/minio/cmd.CopyrightYear=2025"
  if ! (cd "${tmpdir}/src" && CGO_ENABLED=0 GOOS=linux GOARCH="${MINIO_ARCH}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
        go build -tags kqueue -trimpath -ldflags "${ldflags}" -o "${tmpdir}/minio" .); then
    log_warn "MinIO 源码构建失败"; rm -rf "${tmpdir}"; return 1
  fi
  install -m 0755 "${tmpdir}/minio" "${MINIO_BIN_PATH}"
  rm -rf "${tmpdir}"; MINIO_SOURCE_DESC="固定 tag 源码构建（${MINIO_VERSION}）"; return 0
}
try_download_minio() {
  local tmpf; tmpf="$(mktemp)"
  log_info "尝试从固定 URL 下载 MinIO 二进制：${MINIO_DOWNLOAD_URL}"
  if curl -fSL --connect-timeout 10 --max-time 180 -o "${tmpf}" "${MINIO_DOWNLOAD_URL}" 2>/dev/null && [ -s "${tmpf}" ]; then
    install -m 0755 "${tmpf}" "${MINIO_BIN_PATH}"; rm -f "${tmpf}"
    MINIO_SOURCE_DESC="从固定 URL 下载（${MINIO_DOWNLOAD_URL}）"; return 0
  fi
  rm -f "${tmpf}"; log_warn "固定 URL 下载失败（官方 dl.min.io 已返回 410 Gone，可设置 MINIO_DOWNLOAD_URL 指向内网镜像）"; return 1
}
resolve_minio_binary() {
  local candidate="" p actual_sha ver_out
  if [ -n "${MINIO_BIN}" ]; then
    [ -f "${MINIO_BIN}" ] || die "MINIO_BIN 指向的文件不存在：${MINIO_BIN}"
    candidate="${MINIO_BIN}"
  else
    for p in "/usr/local/src/minio" "${SCRIPT_DIR}/minio" "/root/minio" "${MINIO_BIN_PATH}"; do
      if [ -f "${p}" ]; then candidate="${p}"; break; fi
    done
  fi
  if [ -n "${candidate}" ]; then
    [ -s "${candidate}" ] || die "MinIO 二进制文件为空：${candidate}"
    if [ -n "${MINIO_BIN_SHA256}" ]; then
      actual_sha="$(sha256sum "${candidate}" | awk '{print $1}')"
      [ "${actual_sha}" = "${MINIO_BIN_SHA256}" ] || die "MinIO 二进制 sha256 校验失败：期望 ${MINIO_BIN_SHA256}，实际 ${actual_sha}"
      log_sub "sha256 校验通过：${actual_sha}"
    fi
    if [ "${candidate}" != "${MINIO_BIN_PATH}" ]; then
      install -m 0755 "${candidate}" "${MINIO_BIN_PATH}"
    fi
    MINIO_SOURCE_DESC="本地离线二进制（${candidate}）"
  elif try_build_minio_from_source; then :
  elif try_download_minio; then :
  else
    die "无法获取 MinIO 二进制：官方 dl.min.io 已返回 410，且未找到本地二进制/可用的 Go 源码构建环境。请在联网机器按 README 从固定源码 tag 构建后上传到 /usr/local/src/minio，或设置 MINIO_BIN=/path/to/minio 后重试"
  fi
  chmod 0755 "${MINIO_BIN_PATH}"
  ver_out="$("${MINIO_BIN_PATH}" --version 2>&1 | sed -n '1p' || true)"
  [ -n "${ver_out}" ] || die "已安装的 minio 无法执行（架构不匹配或文件损坏）：${MINIO_BIN_PATH}"
  log_sub "来源：${MINIO_SOURCE_DESC}；版本：${ver_out}"
  printf '%s' "${ver_out}" | grep -q "${MINIO_VERSION}" || log_warn "二进制版本输出未包含期望 tag ${MINIO_VERSION}，请确认预置二进制与方案版本一致"
}
try_build_mc_from_source() {
  [ "${MINIO_BUILD_FROM_SOURCE}" = "1" ] || return 1
  command -v go >/dev/null 2>&1 || return 1
  go_version_at_least "1.23.10" || return 1
  local tmpdir src_tar ldflags
  tmpdir="$(mktemp -d)"; src_tar="${tmpdir}/mc-src.tar.gz"
  if [ -n "${MC_SRC_TARBALL}" ]; then
    [ -f "${MC_SRC_TARBALL}" ] || { rm -rf "${tmpdir}"; return 1; }
    cp "${MC_SRC_TARBALL}" "${src_tar}"
  else
    curl -fSL --connect-timeout 10 --max-time 120 -o "${src_tar}" "${MC_SRC_URL}" 2>/dev/null || { rm -rf "${tmpdir}"; return 1; }
  fi
  mkdir -p "${tmpdir}/src" && tar -xzf "${src_tar}" -C "${tmpdir}/src" --strip-components=1 || { rm -rf "${tmpdir}"; return 1; }
  ldflags="-s -w -X github.com/minio/mc/cmd.Version=${MC_VERSION} -X github.com/minio/mc/cmd.ReleaseTag=${MC_VERSION} -X github.com/minio/mc/cmd.CommitID=${MC_COMMIT} -X github.com/minio/mc/cmd.ShortCommitID=${MC_COMMIT_SHORT} -X github.com/minio/mc/cmd.CopyrightYear=2025"
  if ! (cd "${tmpdir}/src" && CGO_ENABLED=0 GOOS=linux GOARCH="${MINIO_ARCH}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
        go build -tags kqueue -trimpath -ldflags "${ldflags}" -o "${tmpdir}/mc" .); then
    rm -rf "${tmpdir}"; return 1
  fi
  install -m 0755 "${tmpdir}/mc" "${MC_BIN_PATH}"; rm -rf "${tmpdir}"; MC_SOURCE_DESC="固定 tag 源码构建（${MC_VERSION}）"; return 0
}
try_download_mc() {
  local tmpf; tmpf="$(mktemp)"
  if curl -fSL --connect-timeout 10 --max-time 60 -o "${tmpf}" "${MC_DOWNLOAD_URL}" 2>/dev/null && [ -s "${tmpf}" ]; then
    install -m 0755 "${tmpf}" "${MC_BIN_PATH}"; rm -f "${tmpf}"; MC_SOURCE_DESC="从固定 URL 下载"; return 0
  fi
  rm -f "${tmpf}"; return 1
}
resolve_mc_binary() {
  local candidate="" p
  if [ -n "${MC_BIN}" ]; then
    [ -f "${MC_BIN}" ] || die "MC_BIN 指向的文件不存在：${MC_BIN}"
    candidate="${MC_BIN}"
  else
    for p in "/usr/local/src/mc" "${SCRIPT_DIR}/mc" "/root/mc" "${MC_BIN_PATH}"; do
      if [ -f "${p}" ]; then candidate="${p}"; break; fi
    done
  fi
  if [ -n "${candidate}" ]; then
    [ "${candidate}" != "${MC_BIN_PATH}" ] && install -m 0755 "${candidate}" "${MC_BIN_PATH}"
    MC_SOURCE_DESC="本地离线二进制（${candidate}）"
  elif try_build_mc_from_source; then :
  elif try_download_mc; then :
  else
    log_warn "未安装 mc 客户端（可选）：无本地 mc/Go 环境且下载失败；verify.sh 将仅做 HTTP 健康检查"
    return 0
  fi
  chmod 0755 "${MC_BIN_PATH}" 2>/dev/null || true
}
log_info "步骤 1/5：准备 MinIO 与 mc 二进制..."
resolve_minio_binary
resolve_mc_binary

# ---------- 3. 用户、目录与环境变量 ----------
log_info "步骤 2/5：创建用户与目录..."
if id -u "${MINIO_USER}" >/dev/null 2>&1; then
  log_sub "系统用户 ${MINIO_USER} 已存在，跳过创建"
else
  useradd --system --user-group --no-create-home --shell /sbin/nologin "${MINIO_USER}" \
    || useradd -r -U -M -s /sbin/nologin "${MINIO_USER}" \
    || die "创建系统用户 ${MINIO_USER} 失败"
fi
MINIO_GROUP="$(id -gn "${MINIO_USER}" 2>/dev/null || echo "${MINIO_GROUP}")"
MINIO_WORK_DIR="$(dirname "${MINIO_DATA_DIR}")"
mkdir -p "${MINIO_CONF_DIR}"
[ -d "${MINIO_WORK_DIR}" ] || install -d -m 0750 -o "${MINIO_USER}" -g "${MINIO_GROUP}" "${MINIO_WORK_DIR}"
[ -d "${MINIO_DATA_DIR}" ] || install -d -m 0750 -o "${MINIO_USER}" -g "${MINIO_GROUP}" "${MINIO_DATA_DIR}"
# 数据目录归运行用户；配置目录保持 root 所有，避免服务账号可改写配置
chown -R "${MINIO_USER}:${MINIO_GROUP}" "${MINIO_DATA_DIR}"
chmod 0750 "${MINIO_DATA_DIR}"
chown root:"${MINIO_GROUP}" "${MINIO_CONF_DIR}"
chmod 0750 "${MINIO_CONF_DIR}"

read_env_value() { grep -E "^$1=" "${MINIO_ENV_FILE}" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
if [ -f "${MINIO_ENV_FILE}" ]; then
  existing_user="$(read_env_value MINIO_ROOT_USER)"; existing_pass="$(read_env_value MINIO_ROOT_PASSWORD)"
  [ -n "${existing_user}" ] && MINIO_ROOT_USER="${existing_user}"
  [ -n "${existing_pass}" ] && MINIO_ROOT_PASSWORD="${existing_pass}"
  log_sub "已存在 ${MINIO_ENV_FILE}，保留现有账号配置"
else
  [ "${#MINIO_ROOT_USER}" -ge 3 ] || die "MINIO_ROOT_USER 长度至少 3 位，当前：${MINIO_ROOT_USER}"
  [ "${#MINIO_ROOT_PASSWORD}" -ge 8 ] || die "MINIO_ROOT_PASSWORD 长度至少 8 位，请修改默认密码后重试"
  printf '%s' "${MINIO_ROOT_USER}" | grep -Eq '^[A-Za-z0-9._-]+$' \
    || die "MINIO_ROOT_USER 仅支持字母/数字/._-"
  printf '%s' "${MINIO_ROOT_PASSWORD}" | grep -Eq '^[A-Za-z0-9._@%+=:,!/-]+$' \
    || die "MINIO_ROOT_PASSWORD 仅支持字母/数字/._@%+=:,!/-（避免空格、引号、# 等影响 systemd EnvironmentFile 解析）"
  cat > "${MINIO_ENV_FILE}" <<EOF
# MinIO 环境配置（systemd EnvironmentFile 加载）
# 4 个节点必须使用完全一致的 MINIO_ROOT_USER / MINIO_ROOT_PASSWORD
MINIO_ROOT_USER=${MINIO_ROOT_USER}
MINIO_ROOT_PASSWORD=${MINIO_ROOT_PASSWORD}
MINIO_BROWSER=on
EOF
  chown root:"${MINIO_GROUP}" "${MINIO_ENV_FILE}"
  chmod 0640 "${MINIO_ENV_FILE}"
fi
if ! grep -Eq '^MINIO_ROOT_PASSWORD=(ChangeMe_123|minioadmin)?$' "${MINIO_ENV_FILE}" 2>/dev/null; then
  log_ok "MinIO 账号密码已配置（非默认占位值）"
else
  log_warn "当前仍在使用示例密码 ChangeMe_123，请在所有节点统一修改 ${MINIO_ENV_FILE} 后重启 minio"
fi

# ---------- 4. 生成 systemd 服务并启动 ----------
log_info "步骤 3/5：部署 systemd 服务 ${MINIO_SERVICE_FILE}..."
SVC_TMP="${MINIO_SERVICE_FILE}.tmp.$$"
sed -e "s|__MINIO_USER__|${MINIO_USER}|g" \
    -e "s|__MINIO_GROUP__|${MINIO_GROUP}|g" \
    -e "s|__MINIO_WORK_DIR__|${MINIO_WORK_DIR}|g" \
    -e "s|__MINIO_ENV_FILE__|${MINIO_ENV_FILE}|g" \
    -e "s|__MINIO_BIN__|${MINIO_BIN_PATH}|g" \
    -e "s|__MINIO_SERVER_ARGS__|${SERVER_ARGS}|g" \
    -e "s|__MINIO_API_PORT__|${MINIO_API_PORT}|g" \
    -e "s|__MINIO_CONSOLE_PORT__|${MINIO_CONSOLE_PORT}|g" \
    "${SCRIPT_DIR}/minio.service" > "${SVC_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${SVC_TMP}"; then
  rm -f "${SVC_TMP}"; die "minio.service 模板占位符替换失败"
fi
chown root:root "${SVC_TMP}"; chmod 0644 "${SVC_TMP}"
mv -f "${SVC_TMP}" "${MINIO_SERVICE_FILE}"

# 保存本节点集群元数据（不含密码）
ENV_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'MINIO_CLUSTER_NODES=%s\n' "${MINIO_CLUSTER_NODES}"
  printf 'MINIO_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'MINIO_NODE_IP=%s\n' "${NODE_IP}"
  printf 'MINIO_VERSION=%s\n' "${MINIO_VERSION}"
  printf 'MINIO_API_PORT=%s\n' "${MINIO_API_PORT}"
  printf 'MINIO_CONSOLE_PORT=%s\n' "${MINIO_CONSOLE_PORT}"
} > "${ENV_TMP}"
chown root:"${MINIO_GROUP}" "${ENV_TMP}"; chmod 0640 "${ENV_TMP}"
mv -f "${ENV_TMP}" "${CLUSTER_ENV_FILE}"

systemctl daemon-reload
systemctl enable minio >/dev/null 2>&1 || systemctl enable minio
log_info "步骤 4/5：启动/重启 minio 服务..."
systemctl restart minio || die "systemctl restart minio 失败，请查看 journalctl -u minio -n 100 --no-pager"

# ---------- 5. 等待本机健康 ----------
log_info "步骤 5/5：等待本机就绪（最多 ${WAIT_TIMEOUT} 秒）..."
HEALTH_URL="http://127.0.0.1:${MINIO_API_PORT}/minio/health/live"
WAITED=0; HEALTH_OK=0
while :; do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${HEALTH_URL}" 2>/dev/null || true)"
  if [ "${CODE}" = "200" ] && systemctl is-active --quiet minio; then HEALTH_OK=1; break; fi
  [ "${WAITED}" -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2; WAITED=$((WAITED + 2))
done
if [ "${HEALTH_OK}" -ne 1 ]; then
  echo "[ERROR] MinIO 在 ${WAIT_TIMEOUT} 秒内未就绪（${HEALTH_URL}），最近日志：" >&2
  journalctl -u minio -n 60 --no-pager 2>&1 || true
  exit 1
fi
log_ok "本机 MinIO 已就绪：${HEALTH_URL} -> HTTP 200"

if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  log_info "等待 4 节点分布式集群就绪（最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CIDX=0; CSTART="$(date +%s)"
  while :; do
    CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${MINIO_API_PORT}/minio/health/cluster" 2>/dev/null || true)"
    if [ "${CODE}" = "200" ]; then CIDX=1; break; fi
    [ $(( $(date +%s) - CSTART )) -ge "${WAIT_CLUSTER_TIMEOUT}" ] && break
    sleep 2
  done
  [ "${CIDX}" -eq 1 ] || die "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未就绪（/minio/health/cluster 未返回 200）；请确认其余三个节点已启动"
  log_ok "4 节点分布式集群已就绪"
fi

echo "=============================================================="
log_info "MinIO ${MINIO_VERSION} 集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
log_info "版本：${MINIO_VERSION}（来源：${MINIO_SOURCE_DESC}）"
log_info "运行用户：${MINIO_USER}；数据目录：${MINIO_DATA_DIR}；配置：${MINIO_ENV_FILE}"
log_info "S3 API：http://${NODE_IP}:${MINIO_API_PORT}；Console：http://${NODE_IP}:${MINIO_CONSOLE_PORT}"
log_info "集群端点：${SERVER_ARGS}"
log_info "后续步骤：在其余三台节点执行相同安装命令（MINIO_CLUSTER_NODES 四台一致），全部完成后执行：bash ${SCRIPT_DIR}/verify.sh"
log_warn "当前为 HTTP 明文模式，仅适用于内网；生产请前置 TLS/反向代理并限制 9000/9001 来源，修改默认口令"
log_warn "MinIO 社区版已归档不再接收安全更新，请评估版本风险；分布式模式不要随意增删节点或清空单节点数据目录"
echo "=============================================================="
