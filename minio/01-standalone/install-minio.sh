#!/usr/bin/env bash
# =============================================================================
# MinIO 裸机单机一键安装脚本（CentOS/RHEL 系 + Ubuntu/Debian 系双分支，含麒麟/欧拉/龙蜥等国产 RHEL 系）
#
# 分发现状（2026-12 核实）：
#   官方归档发布页：https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z
#   历史下载页：https://min.io/download （归档前二进制按架构提供 linux-amd64 / linux-arm64，
#   当前 dl.min.io 返回 410；本脚本按 uname -m 自动识别 amd64/arm64，源码同样兼容两架构）
#   1. MinIO 官方社区版已改为 Source-Only 分发：dl.min.io 返回 410 Gone，
#      官方不再提供社区版预编译二进制与 Docker 镜像；
#      GitHub minio/minio 已归档（public archive），最后版本为
#      RELEASE.2025-10-15T17-29-55Z（commit 9e49d5e7a648...）。
#   2. 因此本脚本按以下优先级获取二进制（离线环境最稳妥的是第 1 种）：
#      ① 本地预置二进制：MINIO_BIN=/path/to/minio，或默认探测
#         /usr/local/src/minio、脚本同目录 minio、/root/minio；
#      ② 本地离线压缩包：MINIO_TARBALL=/path/to/minio.tar.gz，或自动探测
#         脚本同目录 /usr/local/src /root 下的 minio*linux-<arch>*.tar.gz（.tgz）
#         并解压出其中的 minio 可执行文件；
#      ③ 固定 tag 源码构建：本机有 Go >= 1.24.8 时，从本地源码包
#         （MINIO_SRC_TARBALL）或 codeload 固定 URL 拉取源码编译；
#      ④ 固定官方归档 URL 下载（可用 MINIO_DOWNLOAD_URL 覆盖为内网镜像；
#         官方 dl.min.io 当前返回 410，此分支仅作兼容入口）。
#      mc 客户端为可选组件：支持本地预置 /usr/local/src/mc 或 MC_BIN，
#      也可在 Go 可用时从固定 tag 源码构建；无 mc 时跳过 S3 读写校验。
#
# 用法（root）：
#   sudo bash install-minio.sh
#   sudo MINIO_BIN=/usr/local/src/minio MC_BIN=/usr/local/src/mc bash install-minio.sh
#   sudo bash install-minio.sh --pwd [新密码]   # 后期重置/设置登录密码，省略则随机生成
#
# 密码策略：
#   - 安装时未通过 MINIO_ROOT_PASSWORD 指定密码则自动生成 20 位随机密码，并打印在安装结果中；
#   - 密码写入 /etc/minio/minio.env（root 可读，0640），可用 --pwd 随时重置；
#
# 安装结果：
#   - 二进制：/usr/local/bin/minio（可选 /usr/local/bin/mc）
#   - 系统用户：minio（无登录 shell）
#   - 数据目录：/var/lib/minio/data
#   - 配置目录：/etc/minio（环境文件 /etc/minio/minio.env）
#   - systemd 服务：minio.service（兼容 CentOS 7 systemd 219）
#   - 端口：9000 S3 API / 9001 Web Console
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ------------------------------ 可修改参数 -----------------------------------
MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
MC_VERSION="${MC_VERSION:-RELEASE.2025-08-13T08-35-41Z}"
MINIO_COMMIT="${MINIO_COMMIT:-9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a}"
MINIO_COMMIT_SHORT="${MINIO_COMMIT_SHORT:-9e49d5e7a648}"
MC_COMMIT="${MC_COMMIT:-7394ce0dd2a80935aded936b09fa12cbb3cb8096}"
MC_COMMIT_SHORT="${MC_COMMIT_SHORT:-7394ce0dd2a8}"

# 目标架构（MinIO 发布命名：amd64 / arm64）
case "$(uname -m)" in
  x86_64|amd64)   DEFAULT_MINIO_ARCH="amd64" ;;
  aarch64|arm64)  DEFAULT_MINIO_ARCH="arm64" ;;
  *)              DEFAULT_MINIO_ARCH="amd64" ;;
esac
MINIO_ARCH="${MINIO_ARCH:-${DEFAULT_MINIO_ARCH}}"

# 制品来源（均可用环境变量覆盖）
MINIO_BIN="${MINIO_BIN:-}"                 # 离线 MinIO 二进制路径
MINIO_TARBALL="${MINIO_TARBALL:-}"         # 离线 MinIO 压缩包路径（可选，未指定时自动探测）
MC_BIN="${MC_BIN:-}"                       # 离线 mc 二进制路径（可选）
MINIO_BIN_SHA256="${MINIO_BIN_SHA256:-}"   # 可选：校验本地 MinIO 二进制 sha256
MINIO_SRC_TARBALL="${MINIO_SRC_TARBALL:-}" # 可选：本地 MinIO 源码包（固定 tag）
MC_SRC_TARBALL="${MC_SRC_TARBALL:-}"       # 可选：本地 mc 源码包
MINIO_DOWNLOAD_URL="${MINIO_DOWNLOAD_URL:-https://dl.min.io/server/minio/release/linux-${MINIO_ARCH}/archive/minio.${MINIO_VERSION}}"
MC_DOWNLOAD_URL="${MC_DOWNLOAD_URL:-https://dl.min.io/client/mc/release/linux-${MINIO_ARCH}/mc}"
MINIO_SRC_URL="${MINIO_SRC_URL:-https://codeload.github.com/minio/minio/tar.gz/refs/tags/${MINIO_VERSION}}"
MC_SRC_URL="${MC_SRC_URL:-https://codeload.github.com/minio/mc/tar.gz/refs/tags/${MC_VERSION}}"
MINIO_GOPROXY="${MINIO_GOPROXY:-https://goproxy.cn,direct}"
MINIO_BUILD_FROM_SOURCE="${MINIO_BUILD_FROM_SOURCE:-1}"   # 1=Go 可用时允许源码构建兜底

# 安装路径与运行参数
MINIO_BIN_PATH="/usr/local/bin/minio"
MC_BIN_PATH="/usr/local/bin/mc"
MINIO_USER="${MINIO_USER:-minio}"
MINIO_GROUP="${MINIO_GROUP:-minio}"
MINIO_DATA_DIR="${MINIO_DATA_DIR:-/var/lib/minio/data}"
MINIO_CONF_DIR="${MINIO_CONF_DIR:-/etc/minio}"
MINIO_ENV_FILE="${MINIO_CONF_DIR}/minio.env"
MINIO_SERVICE_FILE="/etc/systemd/system/minio.service"
MINIO_API_PORT="${MINIO_API_PORT:-9000}"
MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-9001}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-}"   # 留空则安装时自动生成随机密码
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"
# -----------------------------------------------------------------------------

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

MC_CFG_DIR=""
VERIFY_FILE=""
cleanup_tmp() {
  [ -n "${MC_CFG_DIR}" ] && rm -rf "${MC_CFG_DIR}"
  [ -n "${VERIFY_FILE}" ] && rm -f "${VERIFY_FILE}"
}
trap cleanup_tmp EXIT

# ------------------------------ 密码与配置工具 ---------------------------------
gen_random_password() {  # 生成 20 位字母数字随机密码（避免特殊字符破坏 env 文件/systemd 解析）
  local pw
  while :; do
    pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
    case "${pw}" in
      *[A-Za-z]*[0-9]*|*[0-9]*[A-Za-z]*) printf '%s\n' "${pw}"; return 0 ;;
    esac
  done
}

resolve_new_password() {  # $1=命令行传入密码（可空）；为空时回退环境变量，再为空则随机生成
  local given="${1:-${MINIO_ROOT_PASSWORD:-}}"
  if [ -n "${given}" ]; then
    [ "${#given}" -ge 8 ] || die "密码长度至少 8 位（MinIO 要求），当前长度 ${#given}"
    printf '%s\n' "${given}"
  else
    gen_random_password
  fi
}

read_env_value() {  # $1=key
  grep -E "^$1=" "${MINIO_ENV_FILE}" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

update_env_value() {  # $1=key $2=value，保留原文件属主与权限
  local key="$1" val="$2" tmpf
  tmpf="$(mktemp)"
  grep -vE "^${key}=" "${MINIO_ENV_FILE}" > "${tmpf}" || true
  printf '%s=%s\n' "${key}" "${val}" >> "${tmpf}"
  cat "${tmpf}" > "${MINIO_ENV_FILE}"
  rm -f "${tmpf}"
}

wait_minio_healthy() {  # 结果写入全局 HEALTH_URL / HEALTH_OK
  HEALTH_URL="http://127.0.0.1:${MINIO_API_PORT}/minio/health/live"
  local waited=0 code
  HEALTH_OK=0
  while :; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${HEALTH_URL}" 2>/dev/null || true)"
    if [ "${code}" = "200" ] && systemctl is-active --quiet minio; then
      HEALTH_OK=1
      break
    fi
    if [ "${waited}" -ge "${WAIT_TIMEOUT}" ]; then
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

reset_root_password() {
  [ -f "${MINIO_ENV_FILE}" ] || die "未找到 ${MINIO_ENV_FILE}，请先执行安装：bash $0"
  local new_pass cur_user
  cur_user="$(read_env_value MINIO_ROOT_USER)"
  [ -n "${cur_user}" ] || cur_user="${MINIO_ROOT_USER}"
  new_pass="$(resolve_new_password "${RESET_PASSWORD}")"

  log_info "重置 MinIO 登录密码（账号：${cur_user}）..."
  update_env_value "MINIO_ROOT_PASSWORD" "${new_pass}"
  [ -n "$(read_env_value MINIO_ROOT_USER)" ] || update_env_value "MINIO_ROOT_USER" "${cur_user}"
  log_sub "已更新 ${MINIO_ENV_FILE}，重启 minio 服务..."
  systemctl restart minio
  wait_minio_healthy
  if [ "${HEALTH_OK}" -ne 1 ]; then
    echo "[ERROR] 重置后 MinIO 在 ${WAIT_TIMEOUT} 秒内未就绪（健康检查：${HEALTH_URL}），最近日志：" >&2
    journalctl -u minio -n 60 --no-pager 2>&1 || true
    exit 1
  fi
  log_ok "密码已重置并生效：账号 ${cur_user} / 新密码 ${new_pass}"
  log_sub "配置文件：${MINIO_ENV_FILE}（新密码已写入，请妥善保存）"
}

# ------------------------------ 参数解析 --------------------------------------
usage() {
  cat <<'EOF'
用法（root）：
  sudo bash install-minio.sh
      安装 MinIO；未通过环境变量 MINIO_ROOT_PASSWORD 指定密码时自动生成随机密码。
  sudo bash install-minio.sh --pwd [新密码]
      仅重置登录密码并重启 minio 服务；省略新密码则自动生成随机密码。
  sudo bash install-minio.sh --help
      显示本帮助。

常用环境变量：
  MINIO_ROOT_USER / MINIO_ROOT_PASSWORD  安装或重置时指定账号/密码（密码留空则随机生成）
  MINIO_API_PORT / MINIO_CONSOLE_PORT    端口（默认 9000 / 9001）
  MINIO_BIN / MINIO_TARBALL              离线 MinIO 二进制 / 压缩包路径
  MC_BIN                                 离线 mc 二进制路径（可选）
EOF
}

ACTION="install"
RESET_PASSWORD=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pwd)
      ACTION="reset-password"
      if [ "$#" -ge 2 ] && [ "${2#-}" = "$2" ]; then
        RESET_PASSWORD="$2"
        shift
      fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数：$1（使用 --help 查看用法）" ;;
  esac
  shift
done

if [ "${ACTION}" = "reset-password" ]; then
  [ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0 --pwd"
  reset_root_password
  exit 0
fi

# ------------------------------ 0. 前置检查 ----------------------------------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f /etc/os-release ] || die "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
OS_VERSION_ID="${VERSION_ID:-}"
log_info "检测到操作系统：${OS_ID} ${OS_VERSION_ID}，架构：${MINIO_ARCH}"

case "${OS_ID}" in
  centos|rhel|rocky|almalinux|ol|kylin|openeuler|anolis|uos|euler) OS_FAMILY="yum" ;;
  ubuntu|debian)                                                 OS_FAMILY="apt" ;;
  *) die "不支持的操作系统：${OS_ID}（仅支持 CentOS/RHEL 系、麒麟/欧拉/龙蜥等国产 RHEL 系与 Ubuntu/Debian 系）" ;;
esac

install_missing_deps() {
  # 离线机器若 curl/tar 已存在则不调用包管理器；仅缺失时才尝试安装
  local need=()
  command -v curl >/dev/null 2>&1 || need+=("curl")
  command -v tar  >/dev/null 2>&1 || need+=("tar")
  [ -f /etc/ssl/certs/ca-certificates.crt ] || [ -f /etc/pki/tls/certs/ca-bundle.crt ] || need+=("ca-certificates")
  if [ "${#need[@]}" -eq 0 ]; then
    log_sub "curl/tar/CA 证书已就绪，跳过包管理器安装（兼容离线环境）"
    return 0
  fi
  log_info "安装缺失依赖：${need[*]} ..."
  if [ "${OS_FAMILY}" = "yum" ]; then
    command -v yum >/dev/null 2>&1 || die "未找到 yum，且缺少依赖：${need[*]}"
    yum install -y "${need[@]}" || die "yum 安装依赖失败（离线环境请预装 ${need[*]}）"
  else
    command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get，且缺少依赖：${need[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || die "apt-get update 失败（离线环境请预装 ${need[*]}）"
    apt-get install -y "${need[@]}" || die "apt-get 安装依赖失败（离线环境请预装 ${need[*]}）"
  fi
}

install_missing_deps

# ------------------------------ Go / 版本工具 ---------------------------------
go_version_at_least() {  # $1=要求的最低版本（如 1.24.8）
  local req="$1" cur
  command -v go >/dev/null 2>&1 || return 1
  cur="$(go env GOVERSION 2>/dev/null | sed 's/^go//')" || return 1
  [ -n "${cur}" ] || return 1
  case "${cur}" in
    devel*|*devel*) return 1 ;;
  esac
  [ "$(printf '%s\n%s\n' "${req}" "${cur}" | sort -V | head -n 1)" = "${req}" ]
}

# ------------------------------ 制品获取：MinIO ------------------------------
try_build_minio_from_source() {
  [ "${MINIO_BUILD_FROM_SOURCE}" = "1" ] || return 1
  command -v go >/dev/null 2>&1 || return 1
  go_version_at_least "1.24.8" || { log_warn "本机 Go 版本低于 1.24.8，跳过 MinIO 源码构建"; return 1; }

  local tmpdir src_tar ldflags
  tmpdir="$(mktemp -d)"
  src_tar="${tmpdir}/minio-src.tar.gz"

  if [ -n "${MINIO_SRC_TARBALL}" ]; then
    [ -f "${MINIO_SRC_TARBALL}" ] || { log_warn "MINIO_SRC_TARBALL 不存在：${MINIO_SRC_TARBALL}"; rm -rf "${tmpdir}"; return 1; }
    cp "${MINIO_SRC_TARBALL}" "${src_tar}"
  else
    log_info "未找到本地二进制，尝试下载 MinIO 固定源码包：${MINIO_SRC_URL}"
    if ! curl -fSL --connect-timeout 10 --max-time 180 -o "${src_tar}" "${MINIO_SRC_URL}"; then
      log_warn "源码包下载失败，跳过源码构建"
      rm -rf "${tmpdir}"
      return 1
    fi
  fi

  log_info "从源码构建 MinIO ${MINIO_VERSION}（Go $(go env GOVERSION)，耗时可能数分钟）..."
  if ! mkdir -p "${tmpdir}/src" || ! tar -xzf "${src_tar}" -C "${tmpdir}/src" --strip-components=1; then
    log_warn "源码包解压失败"
    rm -rf "${tmpdir}"
    return 1
  fi

  ldflags="-s -w"
  ldflags="${ldflags} -X github.com/minio/minio/cmd.Version=${MINIO_VERSION}"
  ldflags="${ldflags} -X github.com/minio/minio/cmd.ReleaseTag=${MINIO_VERSION}"
  ldflags="${ldflags} -X github.com/minio/minio/cmd.CommitID=${MINIO_COMMIT}"
  ldflags="${ldflags} -X github.com/minio/minio/cmd.ShortCommitID=${MINIO_COMMIT_SHORT}"
  ldflags="${ldflags} -X github.com/minio/minio/cmd.CopyrightYear=2025"

  if ! ( cd "${tmpdir}/src" && \
      CGO_ENABLED=0 GOOS=linux GOARCH="${MINIO_ARCH}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
      go build -tags kqueue -trimpath -ldflags "${ldflags}" -o "${tmpdir}/minio" . ); then
    log_warn "MinIO 源码构建失败（离线环境请直接预置二进制，或配置好完整 Go 模块缓存）"
    rm -rf "${tmpdir}"
    return 1
  fi

  install -m 0755 "${tmpdir}/minio" "${MINIO_BIN_PATH}"
  rm -rf "${tmpdir}"
  MINIO_SOURCE_DESC="固定 tag 源码构建（${MINIO_VERSION}）"
  return 0
}

try_download_minio() {
  local tmpf
  tmpf="$(mktemp)"
  log_info "尝试从固定 URL 下载 MinIO 二进制：${MINIO_DOWNLOAD_URL}"
  if curl -fSL --connect-timeout 10 --max-time 180 -o "${tmpf}" "${MINIO_DOWNLOAD_URL}" 2>/dev/null && [ -s "${tmpf}" ]; then
    install -m 0755 "${tmpf}" "${MINIO_BIN_PATH}"
    rm -f "${tmpf}"
    MINIO_SOURCE_DESC="从固定 URL 下载（${MINIO_DOWNLOAD_URL}）"
    return 0
  fi
  rm -f "${tmpf}"
  log_warn "固定 URL 下载失败（官方 dl.min.io 自 2025 年起已返回 410 Gone，可改用 MINIO_DOWNLOAD_URL 指向内网镜像）"
  return 1
}

find_local_minio_tarball() {
  local dir f
  for dir in "${SCRIPT_DIR}" "/usr/local/src" "/root"; do
    [ -d "${dir}" ] || continue
    # 优先匹配与目标架构一致的包名，再兜底任意 minio 压缩包
    for f in "${dir}"/minio*linux-"${MINIO_ARCH}"*.tar.gz "${dir}"/minio*linux-"${MINIO_ARCH}"*.tgz; do
      [ -f "${f}" ] && { printf '%s\n' "${f}"; return 0; }
    done
    for f in "${dir}"/minio*.tar.gz "${dir}"/minio*.tgz; do
      [ -f "${f}" ] && { printf '%s\n' "${f}"; return 0; }
    done
  done
  return 1
}

try_install_minio_from_tarball() {
  local tarball tmpdir bin
  tarball="${MINIO_TARBALL:-$(find_local_minio_tarball || true)}"
  [ -n "${tarball}" ] || return 1
  if [ ! -f "${tarball}" ]; then
    log_warn "MINIO_TARBALL 指向的文件不存在：${tarball}"
    return 1
  fi
  case "${tarball}" in
    *linux-*)
      case "${tarball}" in
        *linux-"${MINIO_ARCH}"*) ;;
        *) log_warn "本地压缩包 ${tarball} 的架构与目标架构 ${MINIO_ARCH} 不一致，跳过"; return 1 ;;
      esac
      ;;
  esac

  tmpdir="$(mktemp -d)"
  if ! tar -xzf "${tarball}" -C "${tmpdir}" 2>/dev/null; then
    log_warn "解压本地压缩包失败：${tarball}"
    rm -rf "${tmpdir}"
    return 1
  fi
  bin="$(find "${tmpdir}" -type f -name minio -print -quit)"
  if [ -z "${bin}" ]; then
    log_warn "本地压缩包中未找到 minio 可执行文件：${tarball}"
    rm -rf "${tmpdir}"
    return 1
  fi
  install -m 0755 "${bin}" "${MINIO_BIN_PATH}"
  rm -rf "${tmpdir}"
  MINIO_SOURCE_DESC="本地离线压缩包（${tarball}）"
  log_sub "已从本地压缩包解压安装：${tarball}"
  return 0
}

resolve_minio_binary() {
  local candidate=""
  if [ -n "${MINIO_BIN}" ]; then
    [ -f "${MINIO_BIN}" ] || die "MINIO_BIN 指向的文件不存在：${MINIO_BIN}"
    candidate="${MINIO_BIN}"
  else
    local p
    for p in "/usr/local/src/minio" "${SCRIPT_DIR}/minio" "/root/minio" "${MINIO_BIN_PATH}"; do
      if [ -f "${p}" ]; then candidate="${p}"; break; fi
    done
  fi

  if [ -n "${candidate}" ]; then
    [ -s "${candidate}" ] || die "MinIO 二进制文件为空：${candidate}"
    if [ -n "${MINIO_BIN_SHA256}" ]; then
      local actual_sha
      actual_sha="$(sha256sum "${candidate}" | awk '{print $1}')"
      [ "${actual_sha}" = "${MINIO_BIN_SHA256}" ] || die "MinIO 二进制 sha256 校验失败：期望 ${MINIO_BIN_SHA256}，实际 ${actual_sha}"
      log_sub "sha256 校验通过：${actual_sha}"
    fi
    if [ "${candidate}" = "${MINIO_BIN_PATH}" ]; then
      log_sub "复用已安装二进制：${MINIO_BIN_PATH}"
    else
      install -m 0755 "${candidate}" "${MINIO_BIN_PATH}"
    fi
    MINIO_SOURCE_DESC="本地离线二进制（${candidate}）"
  elif try_install_minio_from_tarball; then
    :  # 已在函数内安装
  elif try_build_minio_from_source; then
    :  # 已在函数内安装
  elif try_download_minio; then
    :  # 已在函数内安装
  else
    die "无法获取 MinIO 二进制：官方 dl.min.io 已返回 410，且未找到本地二进制/压缩包/可用的 Go 源码构建环境。请将 minio-*-linux-${MINIO_ARCH}.tar.gz 放到脚本同目录或 /usr/local/src，或设置 MINIO_BIN=/path/to/minio / MINIO_TARBALL=/path/to/minio.tar.gz 后重试"
  fi

  chmod 0755 "${MINIO_BIN_PATH}"
  local ver_out
  ver_out="$("${MINIO_BIN_PATH}" --version 2>&1 | sed -n '1p' || true)"
  [ -n "${ver_out}" ] || die "已安装的 minio 无法执行（架构不匹配或文件损坏）：${MINIO_BIN_PATH}"
  log_sub "来源：${MINIO_SOURCE_DESC}"
  log_sub "版本：${ver_out}"
  if ! printf '%s' "${ver_out}" | grep -q "${MINIO_VERSION}"; then
    log_warn "二进制版本输出未包含期望 tag ${MINIO_VERSION}，请确认预置二进制与方案版本一致"
  fi
}

# ------------------------------ 制品获取：mc（可选） --------------------------
try_build_mc_from_source() {
  [ "${MINIO_BUILD_FROM_SOURCE}" = "1" ] || return 1
  command -v go >/dev/null 2>&1 || return 1
  go_version_at_least "1.23.10" || return 1

  local tmpdir src_tar ldflags
  tmpdir="$(mktemp -d)"
  src_tar="${tmpdir}/mc-src.tar.gz"

  if [ -n "${MC_SRC_TARBALL}" ]; then
    [ -f "${MC_SRC_TARBALL}" ] || { rm -rf "${tmpdir}"; return 1; }
    cp "${MC_SRC_TARBALL}" "${src_tar}"
  else
    if ! curl -fSL --connect-timeout 10 --max-time 120 -o "${src_tar}" "${MC_SRC_URL}"; then
      rm -rf "${tmpdir}"
      return 1
    fi
  fi

  log_info "从源码构建 mc ${MC_VERSION} ..."
  if ! mkdir -p "${tmpdir}/src" || ! tar -xzf "${src_tar}" -C "${tmpdir}/src" --strip-components=1; then
    rm -rf "${tmpdir}"
    return 1
  fi

  ldflags="-s -w"
  ldflags="${ldflags} -X github.com/minio/mc/cmd.Version=${MC_VERSION}"
  ldflags="${ldflags} -X github.com/minio/mc/cmd.ReleaseTag=${MC_VERSION}"
  ldflags="${ldflags} -X github.com/minio/mc/cmd.CommitID=${MC_COMMIT}"
  ldflags="${ldflags} -X github.com/minio/mc/cmd.ShortCommitID=${MC_COMMIT_SHORT}"
  ldflags="${ldflags} -X github.com/minio/mc/cmd.CopyrightYear=2025"

  if ! ( cd "${tmpdir}/src" && \
      CGO_ENABLED=0 GOOS=linux GOARCH="${MINIO_ARCH}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
      go build -tags kqueue -trimpath -ldflags "${ldflags}" -o "${tmpdir}/mc" . ); then
    rm -rf "${tmpdir}"
    return 1
  fi

  install -m 0755 "${tmpdir}/mc" "${MC_BIN_PATH}"
  rm -rf "${tmpdir}"
  MC_SOURCE_DESC="固定 tag 源码构建（${MC_VERSION}）"
  return 0
}

try_download_mc() {
  local tmpf
  tmpf="$(mktemp)"
  if curl -fSL --connect-timeout 10 --max-time 60 -o "${tmpf}" "${MC_DOWNLOAD_URL}" 2>/dev/null && [ -s "${tmpf}" ]; then
    install -m 0755 "${tmpf}" "${MC_BIN_PATH}"
    rm -f "${tmpf}"
    MC_SOURCE_DESC="从固定 URL 下载（${MC_DOWNLOAD_URL}）"
    return 0
  fi
  rm -f "${tmpf}"
  return 1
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
    if [ "${candidate}" = "${MC_BIN_PATH}" ]; then
      log_sub "复用已安装 mc：${MC_BIN_PATH}"
    else
      install -m 0755 "${candidate}" "${MC_BIN_PATH}"
    fi
    MC_SOURCE_DESC="本地离线二进制（${candidate}）"
  elif try_build_mc_from_source; then
    :
  elif try_download_mc; then
    :
  else
    log_warn "未安装 mc 客户端（可选）：官方 dl.min.io 已 410，且无本地 mc/Go 环境；将跳过 S3 API 读写校验"
    log_warn "如需 mc，可在有网机器从 tag ${MC_VERSION} 构建后上传到 /usr/local/src/mc 或设置 MC_BIN=..."
    return 0
  fi

  chmod 0755 "${MC_BIN_PATH}"
  local ver_out
  ver_out="$("${MC_BIN_PATH}" --version 2>&1 | sed -n '1p' || true)"
  if [ -n "${ver_out}" ]; then
    log_sub "mc 来源：${MC_SOURCE_DESC}"
    log_sub "mc 版本：${ver_out}"
  fi
}

# ------------------------------ 1. 获取二进制 ---------------------------------
log_info "步骤 1/6：准备 MinIO 与 mc 二进制..."
resolve_minio_binary
resolve_mc_binary

# ------------------------------ 2. 创建系统用户 -------------------------------
log_info "步骤 2/6：创建无登录系统用户 ${MINIO_USER} ..."
if id -u "${MINIO_USER}" >/dev/null 2>&1; then
  log_sub "系统用户 ${MINIO_USER} 已存在，跳过创建"
else
  useradd --system --user-group --no-create-home --shell /sbin/nologin "${MINIO_USER}" \
    || useradd -r -U -M -s /sbin/nologin "${MINIO_USER}" \
    || die "创建系统用户 ${MINIO_USER} 失败"
fi
MINIO_GROUP="$(id -gn "${MINIO_USER}" 2>/dev/null || echo "${MINIO_GROUP}")"

# ------------------------------ 3. 创建目录与权限 -----------------------------
log_info "步骤 3/6：创建数据目录 ${MINIO_DATA_DIR} 与配置目录 ${MINIO_CONF_DIR} ..."
mkdir -p "${MINIO_DATA_DIR}" "${MINIO_CONF_DIR}"
chown -R "${MINIO_USER}:${MINIO_GROUP}" "$(dirname "${MINIO_DATA_DIR}")" "${MINIO_CONF_DIR}"
chmod 0750 "$(dirname "${MINIO_DATA_DIR}")" "${MINIO_DATA_DIR}" "${MINIO_CONF_DIR}"
log_sub "数据目录（属主 ${MINIO_USER}:${MINIO_GROUP}）：${MINIO_DATA_DIR}"

# ------------------------------ 4. 写入环境文件 -------------------------------
log_info "步骤 4/6：配置环境文件 ${MINIO_ENV_FILE} ..."
if [ -f "${MINIO_ENV_FILE}" ]; then
  existing_user="$(read_env_value MINIO_ROOT_USER)"
  existing_pass="$(read_env_value MINIO_ROOT_PASSWORD)"
  [ -n "${existing_user}" ] && MINIO_ROOT_USER="${existing_user}"
  [ -n "${existing_pass}" ] && MINIO_ROOT_PASSWORD="${existing_pass}"
  log_sub "已存在 ${MINIO_ENV_FILE}，保留现有账号配置（如需重置密码请用 --pwd）"
else
  [ "${#MINIO_ROOT_USER}" -ge 3 ] || die "MINIO_ROOT_USER 长度至少 3 位（MinIO 要求），当前：${MINIO_ROOT_USER}"
  if [ -z "${MINIO_ROOT_PASSWORD}" ]; then
    MINIO_ROOT_PASSWORD="$(gen_random_password)"
    log_sub "未指定 MINIO_ROOT_PASSWORD，已自动生成随机密码"
  else
    [ "${#MINIO_ROOT_PASSWORD}" -ge 8 ] || die "MINIO_ROOT_PASSWORD 长度至少 8 位（MinIO 要求）"
  fi
  cat > "${MINIO_ENV_FILE}" <<EOF
# MinIO 环境配置（systemd EnvironmentFile 加载，root 读取）
# 账号密码：安装时未指定则自动生成随机密码（密码长度至少 8 位）
# 重置密码：sudo bash install-minio.sh --pwd [新密码]
MINIO_ROOT_USER=${MINIO_ROOT_USER}
MINIO_ROOT_PASSWORD=${MINIO_ROOT_PASSWORD}
# 浏览器控制台开关（默认 on；完全禁用管理界面可改为 off）
MINIO_BROWSER=on
# 可选：对外访问地址（反向代理/负载均衡场景设置，必须无路径，例如 http://minio.example.com:9000）
# MINIO_SERVER_URL=http://127.0.0.1:9000
EOF
  chown root:"${MINIO_GROUP}" "${MINIO_ENV_FILE}"
  chmod 0640 "${MINIO_ENV_FILE}"
  log_sub "已生成 ${MINIO_ENV_FILE}（权限 0640 root:${MINIO_GROUP}）"
fi

# ------------------------------ 5. 部署 systemd 服务 ---------------------------
log_info "步骤 5/6：部署 systemd 服务 ${MINIO_SERVICE_FILE} ..."
cat > "${MINIO_SERVICE_FILE}" <<EOF
[Unit]
Description=MinIO Object Storage Server
Documentation=https://docs.min.io
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${MINIO_USER}
Group=${MINIO_GROUP}
WorkingDirectory=$(dirname "${MINIO_DATA_DIR}")
EnvironmentFile=${MINIO_ENV_FILE}
ExecStart=${MINIO_BIN_PATH} server ${MINIO_DATA_DIR} --address :${MINIO_API_PORT} --console-address :${MINIO_CONSOLE_PORT}
Restart=always
RestartSec=5
LimitNOFILE=65536
TimeoutStopSec=30
KillSignal=SIGTERM
SendSIGKILL=yes

[Install]
WantedBy=multi-user.target
EOF

# 兼容 CentOS 7 systemd 219：不使用 enable --now 等新写法，分步 daemon-reload/enable/restart
systemctl daemon-reload
systemctl enable minio >/dev/null 2>&1 || systemctl enable minio
log_sub "启动/重启 minio 服务..."
systemctl restart minio

# ------------------------------ 6. 启动并健康检查 ------------------------------
log_info "步骤 6/6：等待服务就绪并验证..."
wait_minio_healthy
if [ "${HEALTH_OK}" -ne 1 ]; then
  echo "[ERROR] MinIO 在 ${WAIT_TIMEOUT} 秒内未就绪（健康检查：${HEALTH_URL}），最近日志：" >&2
  journalctl -u minio -n 60 --no-pager 2>&1 || true
  exit 1
fi
log_ok "健康检查通过：${HEALTH_URL} -> HTTP 200"

# 验证 S3 API（有 mc 时执行 alias set + mb/cp/cat/ls，并清理测试对象）
if command -v mc >/dev/null 2>&1; then
  log_info "使用 mc 验证 S3 API（alias set + mb/cp/cat）..."
  MC_CFG_DIR="$(mktemp -d)"
  VERIFY_FILE="$(mktemp)"
  VERIFY_BUCKET="minio-install-verify-$$"
  VERIFY_DATA="minio-standalone-verify-$(date +%s)"
  printf '%s\n' "${VERIFY_DATA}" > "${VERIFY_FILE}"

  MC_CONFIG_DIR="${MC_CFG_DIR}" mc alias set local "http://127.0.0.1:${MINIO_API_PORT}" \
    "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null || die "mc alias set 失败"
  MC_CONFIG_DIR="${MC_CFG_DIR}" mc ready local || die "mc ready local 校验失败（服务未就绪）"
  MC_CONFIG_DIR="${MC_CFG_DIR}" mc mb "local/${VERIFY_BUCKET}" >/dev/null || die "mc mb 创建测试桶失败"
  MC_CONFIG_DIR="${MC_CFG_DIR}" mc cp "${VERIFY_FILE}" "local/${VERIFY_BUCKET}/hello.txt" >/dev/null || die "mc cp 上传测试对象失败"
  VERIFY_OUT="$(MC_CONFIG_DIR="${MC_CFG_DIR}" mc cat "local/${VERIFY_BUCKET}/hello.txt")" || die "mc cat 读取测试对象失败"
  [ "${VERIFY_OUT}" = "${VERIFY_DATA}" ] || die "S3 读写内容不一致：期望 ${VERIFY_DATA}，实际 ${VERIFY_OUT}"
  MC_CONFIG_DIR="${MC_CFG_DIR}" mc rm "local/${VERIFY_BUCKET}/hello.txt" >/dev/null || true
  MC_CONFIG_DIR="${MC_CFG_DIR}" mc rb "local/${VERIFY_BUCKET}" >/dev/null || true
  log_ok "S3 API 验证通过（创建桶/上传/读取/清理均成功）"
else
  log_warn "未安装 mc，跳过 S3 API 读写校验（健康检查已通过）"
fi

# ------------------------------ 安装结果汇总 ----------------------------------
LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
[ -n "${LOCAL_IP}" ] || LOCAL_IP="127.0.0.1"
echo "=============================================================="
echo "[INFO] MinIO 裸机单机部署完成！"
echo "[INFO] 版本：${MINIO_VERSION}（来源：${MINIO_SOURCE_DESC}）"
echo "[INFO] 运行用户：${MINIO_USER}；数据目录：${MINIO_DATA_DIR}；配置目录：${MINIO_CONF_DIR}"
echo "[INFO] S3 API   ： http://${LOCAL_IP}:${MINIO_API_PORT}"
echo "[INFO] Console  ： http://${LOCAL_IP}:${MINIO_CONSOLE_PORT}（账号 ${MINIO_ROOT_USER}，密码 ${MINIO_ROOT_PASSWORD}）"
echo "[INFO] 密码管理 ： sudo bash ${0} --pwd [新密码]（省略新密码则随机生成）"
echo "[INFO] 服务管理 ： systemctl status minio | restart minio | journalctl -u minio -f"
echo "[INFO] 健康检查 ： curl -fsS ${HEALTH_URL}"
echo "[INFO] 安全提示 ：已归档社区版不再接收安全更新，请妥善保存登录口令并仅在内网开放 9000/9001"
echo "=============================================================="
