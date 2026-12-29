#!/usr/bin/env bash
# =============================================================================
# etcd 裸机单机一键安装脚本（CentOS/RHEL 7/8/9、Kylin V10、Ubuntu 20.04/22.04 双分支兼容）
#
# 版本：默认 etcd v3.7.5（官方 GitHub release 静态二进制，无 glibc 版本依赖）
# 流程：系统/依赖检查 → 定位或下载 tarball → SHA256/完整性校验 → 解压到临时目录
#       → 创建无登录系统用户 etcd → 安装 etcd/etcdctl/etcdutl 到 /usr/local/bin
#       → 生成 /etc/etcd/etcd.conf.yml 与数据/日志目录 → 安装 systemd 服务并自启
#       → 等待 2379 就绪 → endpoint health + put/get 验证
#
# 用法：
#   sudo bash install-etcd.sh
#
# 离线安装（测试机无外网）：
#   将 etcd-v3.7.5-linux-amd64.tar.gz 放到本脚本同目录或 /usr/local/src/ 后执行，
#   脚本会优先使用本地压缩包并跳过下载；也可用 ETCD_TARBALL=/path/to/xxx.tar.gz 指定。
#
# 支持的环境变量：
#   ETCD_VER=3.7.5              目标版本（也接受 v3.7.5，脚本会自动去掉 v 前缀）
#   ETCD_ARCH=amd64             目标架构：amd64（默认）/ arm64 / ppc64le / s390x
#   ETCD_TARBALL=/path/x.tar.gz 指定本地压缩包（跳过本地查找与下载）
#   ETCD_ADVERTISE_IP=127.0.0.1 对外通告 IP（默认自动探测本机首个非回环 IPv4）
#   ETCD_DOWNLOAD_URL=https://... 覆盖下载地址（例如内网镜像）
#   ETCD_SHA256=<64位hex>       覆盖压缩包 SHA256（默认版本/架构已内置校验值）
#   ETCD_SKIP_CHECKSUM=1        跳过 SHA256 校验（仍会做压缩包完整性检查）
#   WAIT_TIMEOUT=60             等待服务就绪超时（秒）
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
ETCD_VER="${ETCD_VER:-3.7.5}"                       # 目标版本（推荐保持最新稳定版 3.7.5）
ETCD_ARCH="${ETCD_ARCH:-}"                          # 目标架构（留空按本机 uname -m 自动识别）
WAIT_TIMEOUT="${WAIT_TIMEOUT:-60}"                  # 等待 etcd 就绪的最长时间（秒）
SRC_ROOT="/usr/local/src"                           # 离线压缩包存放目录
INSTALL_BIN="/usr/local/bin"                        # 二进制安装目录
CONF_DIR="/etc/etcd"                                # 配置目录
CONF_FILE="${CONF_DIR}/etcd.conf.yml"               # 生成的配置文件
DATA_DIR="/var/lib/etcd"                            # 数据目录
LOG_DIR="/var/log/etcd"                             # 日志目录
LOG_FILE="${LOG_DIR}/etcd.log"                      # 日志文件
SERVICE_FILE="/etc/systemd/system/etcd.service"     # systemd 服务单元
ETCD_NAME="default"                                 # 单机成员名
CLIENT_PORT="2379"                                  # 客户端端口
PEER_PORT="2380"                                    # 对等通信端口
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

# 定位脚本所在目录（查找同目录的 etcd.conf.yml / etcd.service / 离线 tarball）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 0. 前置检查：root、配套文件、版本/架构合法性 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/etcd.conf.yml" ] || error "未找到模板文件：${SCRIPT_DIR}/etcd.conf.yml"
[ -f "${SCRIPT_DIR}/etcd.service" ]  || error "未找到模板文件：${SCRIPT_DIR}/etcd.service"

# 版本号规范化：允许 ETCD_VER=v3.7.5 或 3.7.5，统一去掉 v 前缀
ETCD_VER="${ETCD_VER#v}"
if ! printf '%s' "${ETCD_VER}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
  error "ETCD_VER 格式无效：${ETCD_VER}（示例：3.7.5）"
fi

# 架构默认按本机识别（x86_64 默认即 amd64）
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

info "开始安装 etcd ${ETCD_TAG}（裸机单机形态，架构：${ETCD_ARCH}）..."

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
      10)
        PKG_MGR="yum"
        ;;
      *)
        error "仅支持 Kylin V10，当前版本：${OS_VER:-未知}"
        ;;
    esac
    ;;
  *)
    error "不支持的操作系统：${OS_ID:-未知}（仅支持 ubuntu / centos|rhel|rocky|almalinux|ol / kylin V10）"
    ;;
esac

# 必须以 systemd 作为 PID 1 托管服务
command -v systemctl >/dev/null 2>&1 || error "未找到 systemctl，本脚本要求 systemd 环境"
[ -d /run/systemd/system ] || error "当前环境未以 systemd 运行（PID 1 不是 systemd），无法安装系统服务"

# 安装缺失的基础工具（全部已存在时不访问软件源，适配离线环境）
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
  for c in tar sed sha256sum useradd groupadd gzip; do
    if ! command -v "${c}" >/dev/null 2>&1; then
      missing+=("${c}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    info "基础依赖检查通过（tar/sed/sha256sum/useradd/groupadd/gzip）"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    pkg_list=(tar gzip coreutils shadow-utils)
  else
    pkg_list=(tar gzip coreutils passwd)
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
# 内置官方 SHA256SUMS 校验值（来自 etcd v3.7.5 release 的 SHA256SUMS 文件）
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
  # 需要下载时才检查下载工具
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    if [ "${PKG_MGR}" = "yum" ]; then
      install_packages curl ca-certificates || true
    else
      install_packages curl ca-certificates || true
    fi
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
cleanup_tmp() {
  rm -rf "${TMP_DIR}"
}
trap cleanup_tmp EXIT

info "解压安装包到临时目录：${TMP_DIR}"
tar --no-same-owner -xzf "${TARBALL}" -C "${TMP_DIR}" || error "解压失败：${TARBALL}"

SRC_DIR="${TMP_DIR}/${ETCD_PKG}"
if [ ! -d "${SRC_DIR}" ]; then
  # 兼容自定义/重打包 tarball 内部顶层目录名与标准不一致的情况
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
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet etcd 2>/dev/null; then
  info "检测到 etcd 服务正在运行，先停止以安全替换二进制与配置..."
  systemctl stop etcd
fi

info "安装二进制到 ${INSTALL_BIN}（etcd / etcdctl / etcdutl）..."
install -m 0755 -o root -g root "${SRC_DIR}/etcd"    "${INSTALL_BIN}/etcd"
install -m 0755 -o root -g root "${SRC_DIR}/etcdctl" "${INSTALL_BIN}/etcdctl"
install -m 0755 -o root -g root "${SRC_DIR}/etcdutl" "${INSTALL_BIN}/etcdutl"

# ---------- 6. 创建数据目录、配置目录、日志目录并授权 ----------
if [ -d "${DATA_DIR}/member" ]; then
  warn "检测到已有 etcd 数据目录（${DATA_DIR}/member），将保留现有数据；如需全新初始化请先停止服务并清空 ${DATA_DIR}"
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

# ---------- 7. 生成 YAML 配置（advertise 地址按本机 IP 或显式指定） ----------
detect_local_ip() {
  local ip=""
  ip="$(hostname -I 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i !~ /^127\./) {print $i; exit}}' || true)"
  if [ -z "${ip}" ] && command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}' || true)"
  fi
  if [ -z "${ip}" ]; then
    ip="127.0.0.1"
  fi
  printf '%s' "${ip}"
}

ADVERTISE_IP="${ETCD_ADVERTISE_IP:-$(detect_local_ip)}"
if ! printf '%s' "${ADVERTISE_IP}" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
  error "ETCD_ADVERTISE_IP 需为 IPv4 地址（例如 127.0.0.1 或 192.168.1.10），当前值：${ADVERTISE_IP}"
fi
info "对外通告地址：${ADVERTISE_IP}（可用 ETCD_ADVERTISE_IP 覆盖，单机仅本机访问可设 127.0.0.1）"

info "生成配置文件：${CONF_FILE}"
CONF_TMP="${CONF_FILE}.tmp.$$"
sed \
  -e "s|^advertise-client-urls: .*|advertise-client-urls: http://${ADVERTISE_IP}:${CLIENT_PORT}|" \
  -e "s|^initial-advertise-peer-urls: .*|initial-advertise-peer-urls: http://${ADVERTISE_IP}:${PEER_PORT}|" \
  -e "s|^initial-cluster: .*|initial-cluster: ${ETCD_NAME}=http://${ADVERTISE_IP}:${PEER_PORT}|" \
  -e "s|^data-dir: .*|data-dir: ${DATA_DIR}|" \
  -e "s|^log-outputs: .*|log-outputs: [${LOG_FILE}]|" \
  "${SCRIPT_DIR}/etcd.conf.yml" > "${CONF_TMP}"
chown root:etcd "${CONF_TMP}"
chmod 0640 "${CONF_TMP}"
mv -f "${CONF_TMP}" "${CONF_FILE}"

# 启动前检查端口占用（ss/netstat 都存在则检查，避免与已有进程冲突）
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

# ---------- 8. 安装 systemd 服务并启动（兼容 CentOS 7 的 systemd 219） ----------
info "部署 systemd 服务：${SERVICE_FILE}"
install -m 0644 -o root -g root "${SCRIPT_DIR}/etcd.service" "${SERVICE_FILE}"

systemctl daemon-reload
systemctl enable etcd
systemctl start etcd

# ---------- 9. 等待 2379 就绪并验证（endpoint health + put/get） ----------
# etcdctl 3.x 默认使用 v3 API，无需设置 ETCDCTL_API（v3.7.5 识别为未知环境变量并告警）
ETCDCTL_BIN="${INSTALL_BIN}/etcdctl"
ENDPOINT="http://127.0.0.1:${CLIENT_PORT}"

info "等待 etcd 就绪（最多 ${WAIT_TIMEOUT} 秒）..."
HEALTH_OK=0
WAITED=0
while [ "${WAITED}" -lt "${WAIT_TIMEOUT}" ]; do
  if systemctl is-active --quiet etcd 2>/dev/null; then
    if "${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" endpoint health >/dev/null 2>&1; then
      HEALTH_OK=1
      break
    fi
  fi
  sleep 1
  WAITED=$((WAITED + 1))
done

if [ "${HEALTH_OK}" -ne 1 ]; then
  echo "[ERROR] etcd 在 ${WAIT_TIMEOUT} 秒内未就绪，请排查以下信息：" >&2
  systemctl status etcd --no-pager -l 2>&1 | tail -n 30 || true
  echo "[ERROR] journalctl -u etcd -n 50 --no-pager：" >&2
  journalctl -u etcd -n 50 --no-pager 2>&1 || true
  echo "[ERROR] 日志文件：${LOG_FILE}" >&2
  exit 1
fi

info "endpoint health 验证："
"${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" endpoint health

TEST_KEY="/middleware-deploy/etcd/install-check"
TEST_VAL="ok-$(date +%s)"
info "put/get 读写验证..."
"${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" put "${TEST_KEY}" "${TEST_VAL}" >/dev/null
GOT_VAL="$("${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" get "${TEST_KEY}" --print-value-only | tr -d '\r' || true)"
if [ "${GOT_VAL}" != "${TEST_VAL}" ]; then
  error "put/get 验证失败：写入值 ${TEST_VAL}，读取值 ${GOT_VAL:-（空）}"
fi
"${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" del "${TEST_KEY}" >/dev/null
info "put/get 验证通过：${TEST_KEY}=${GOT_VAL}（测试键已清理）"

info "当前成员列表："
"${ETCDCTL_BIN}" --endpoints="${ENDPOINT}" member list -w table || true
ETCD_VERSION_OUT="$("${INSTALL_BIN}/etcd" --version 2>&1 | head -n 1 || true)"

# ---------- 10. 安装结果汇总 ----------
echo "=============================================================="
info "etcd ${ETCD_TAG} 裸机单机安装完成！"
info "版本：${ETCD_VERSION_OUT}"
info "配置：${CONF_FILE}（name=${ETCD_NAME}，data-dir=${DATA_DIR}，log=${LOG_FILE}）"
info "客户端：listen http://0.0.0.0:${CLIENT_PORT}，advertise http://${ADVERTISE_IP}:${CLIENT_PORT}"
info "对等端：listen http://0.0.0.0:${PEER_PORT}，advertise http://${ADVERTISE_IP}:${PEER_PORT}"
info "初始集群参数：name=${ETCD_NAME}  initial-cluster=${ETCD_NAME}=http://${ADVERTISE_IP}:${PEER_PORT}"
info "              initial-cluster-state=new  initial-cluster-token=etcd-cluster"
info "服务管理：systemctl status|start|stop|restart etcd（已设置开机自启）"
info "日志查看：journalctl -u etcd -f   或   tail -f ${LOG_FILE}"
info "连接验证：${INSTALL_BIN}/etcdctl --endpoints=http://127.0.0.1:${CLIENT_PORT} endpoint health"
info "读写示例：${INSTALL_BIN}/etcdctl --endpoints=http://127.0.0.1:${CLIENT_PORT} put /demo/test hello"
info "备份快照：${INSTALL_BIN}/etcdctl --endpoints=http://127.0.0.1:${CLIENT_PORT} snapshot save /var/lib/etcd/snapshot-\$(date +%F).db"
info "防火墙放行（按需，仅内网）："
echo "       CentOS: firewall-cmd --permanent --add-port=2379/tcp --add-port=2380/tcp && firewall-cmd --reload"
echo "       Ubuntu: ufw allow 2379/tcp && ufw allow 2380/tcp"
warn "当前为无认证、明文的 HTTP 模式，仅适用于内网/测试环境；生产环境必须配置 TLS 证书与 RBAC 认证"
echo "=============================================================="
