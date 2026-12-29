#!/usr/bin/env bash
# =============================================================================
# EMQX 5.8.9 裸机二进制 3 节点静态集群 —— 单节点安装脚本
# 兼容：CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 V10（yum，默认使用 el/8 源）、
#       Ubuntu 20.04/22.04
#
# 用法（三台机器分别执行，EMQX_CLUSTER_NODES 三台保持一致）：
#   sudo EMQX_CLUSTER_NODES="emqx1=IP1,emqx2=IP2,emqx3=IP3" \
#        EMQX_DASHBOARD_PASS="请替换为强口令" \
#        EMQX_NODE_COOKIE="请替换为强随机Cookie" \
#        bash install-emqx-node.sh
#
# 说明：
#   - 使用官方 packagecloud 源安装 EMQX 5.8.9（与 01-standalone 一致），
#     也可通过 EMQX_PACKAGE=/path/emqx-5.8.9-el8-amd64.rpm|...-arm64.rpm|...amd64.deb|...arm64.deb 离线安装；
#     官方下载页：https://www.emqx.com/en/downloads/broker/5.8.9 （同时提供 amd64 与 arm64 包，需匹配本机架构）；
#   - 节点名采用 name@IP（如 emqx1@192.168.10.51），三节点静态 seeds 一致；
#   - 配置写入 /etc/emqx/emqx.conf（先备份旧文件），数据目录 /var/lib/emqx 保留；
#   - 三台都安装完成后，在任意一台执行 verify.sh 验证；
#   - 支持环境变量：EMQX_CLUSTER_NODES、EMQX_NODE_NAME、EMQX_SKIP_IP_CHECK、
#     EMQX_CLUSTER_NAME（默认 emqxcl）、EMQX_VER（默认 5.8.9）、EMQX_PACKAGE、
#     EMQX_DASHBOARD_USER（默认 admin）、EMQX_DASHBOARD_PASS、
#     EMQX_NODE_COOKIE、EMQX_MQTT_PORT（默认 1883）、
#     EMQX_DASHBOARD_PORT（默认 18083）、EMQX_EL_REPO_MAJOR、
#     WAIT_TIMEOUT（默认 120）、WAIT_CLUSTER_TIMEOUT（默认 0）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

EMQX_VER="${EMQX_VER:-5.8.9}"
EMQX_CLUSTER_NODES="${EMQX_CLUSTER_NODES:-}"
EMQX_NODE_NAME="${EMQX_NODE_NAME:-}"
EMQX_CLUSTER_NAME="${EMQX_CLUSTER_NAME:-emqxcl}"
EMQX_DASHBOARD_USER="${EMQX_DASHBOARD_USER:-}"
EMQX_DASHBOARD_PASS="${EMQX_DASHBOARD_PASS:-${EMQX_DASHBOARD_PASSWORD:-}}"
EMQX_NODE_COOKIE="${EMQX_NODE_COOKIE:-}"
EMQX_MQTT_PORT="${EMQX_MQTT_PORT:-1883}"
EMQX_DASHBOARD_PORT="${EMQX_DASHBOARD_PORT:-18083}"
EMQX_PACKAGE="${EMQX_PACKAGE:-}"
EMQX_EL_REPO_MAJOR="${EMQX_EL_REPO_MAJOR:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
WAIT_CLUSTER_TIMEOUT="${WAIT_CLUSTER_TIMEOUT:-0}"

CONF_DIR="/etc/emqx"
CONF_FILE="${CONF_DIR}/emqx.conf"
CLUSTER_ENV_FILE="${CONF_DIR}/cluster.env"
SECRET_ENV_FILE="${CONF_DIR}/cluster-secret.env"
DATA_DIR="/var/lib/emqx"

KEY_URL="https://packagecloud.io/emqx/emqx/gpgkey"
APT_REPO_BASE="https://packagecloud.io/emqx/emqx/ubuntu"
YUM_REPO_BASE="https://packagecloud.io/emqx/emqx/el"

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

# 已有 cluster.env 时复用节点列表/端口/集群名
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  if [ -z "${EMQX_CLUSTER_NODES}" ]; then
    saved="$(read_env_value EMQX_CLUSTER_NODES "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_CLUSTER_NODES="${saved}"
  fi
  if [ -z "${EMQX_CLUSTER_NAME}" ]; then
    saved="$(read_env_value EMQX_CLUSTER_NAME "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_CLUSTER_NAME="${saved}"
  fi
  if [ "${EMQX_MQTT_PORT}" = "1883" ]; then
    saved="$(read_env_value EMQX_MQTT_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_MQTT_PORT="${saved}"
  fi
  if [ "${EMQX_DASHBOARD_PORT}" = "18083" ]; then
    saved="$(read_env_value EMQX_DASHBOARD_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_DASHBOARD_PORT="${saved}"
  fi
fi
if [ -f "${SECRET_ENV_FILE}" ]; then
  if [ -z "${EMQX_DASHBOARD_USER}" ]; then
    saved="$(read_env_value EMQX_DASHBOARD_USER "${SECRET_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_DASHBOARD_USER="${saved}"
  fi
  if [ -z "${EMQX_DASHBOARD_PASS}" ]; then
    saved="$(read_env_value EMQX_DASHBOARD_PASS "${SECRET_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_DASHBOARD_PASS="${saved}"
  fi
  if [ -z "${EMQX_NODE_COOKIE}" ]; then
    saved="$(read_env_value EMQX_NODE_COOKIE "${SECRET_ENV_FILE}")"; [ -n "${saved}" ] && EMQX_NODE_COOKIE="${saved}"
  fi
fi
EMQX_DASHBOARD_USER="${EMQX_DASHBOARD_USER:-admin}"
EMQX_DASHBOARD_PASS="${EMQX_DASHBOARD_PASS:-ChangeMe_123}"
EMQX_NODE_COOKIE="${EMQX_NODE_COOKIE:-ChangeMe_EMQX_Cookie_2026}"

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/emqx.conf.tpl" ] || die "未找到模板：${SCRIPT_DIR}/emqx.conf.tpl"
[ -n "${EMQX_CLUSTER_NODES}" ] || die "缺少 EMQX_CLUSTER_NODES，示例：EMQX_CLUSTER_NODES=\"emqx1=IP1,emqx2=IP2,emqx3=IP3\" bash $0"
printf '%s' "${EMQX_CLUSTER_NAME}" | grep -Eq '^[A-Za-z0-9._-]+$' || die "EMQX_CLUSTER_NAME 仅支持字母/数字/._-"
printf '%s' "${EMQX_MQTT_PORT}" | grep -Eq '^[0-9]+$' || die "EMQX_MQTT_PORT 非法：${EMQX_MQTT_PORT}"
printf '%s' "${EMQX_DASHBOARD_PORT}" | grep -Eq '^[0-9]+$' || die "EMQX_DASHBOARD_PORT 非法：${EMQX_DASHBOARD_PORT}"
printf '%s' "${EMQX_DASHBOARD_USER}" | grep -Eq '^[A-Za-z0-9_]+$' || die "EMQX_DASHBOARD_USER 仅支持字母/数字/下划线（EMQX 管理员账号规则）"
# EMQX 密码需 8-64 位，且包含字母/数字/特殊字符中的至少两类
[ "${#EMQX_DASHBOARD_PASS}" -ge 8 ] && [ "${#EMQX_DASHBOARD_PASS}" -le 64 ] \
  || die "EMQX_DASHBOARD_PASS 长度需为 8-64 位"
printf '%s' "${EMQX_DASHBOARD_PASS}" | grep -Eq '^[A-Za-z0-9._@%+=:,/-]+$' \
  || die "EMQX_DASHBOARD_PASS 仅支持字母/数字/._@%+=:,/-（避免空格、引号、JSON 特殊字符）"
pw_classes=0
if printf '%s' "${EMQX_DASHBOARD_PASS}" | grep -q '[A-Za-z]'; then pw_classes=$((pw_classes + 1)); fi
if printf '%s' "${EMQX_DASHBOARD_PASS}" | grep -q '[0-9]'; then pw_classes=$((pw_classes + 1)); fi
if printf '%s' "${EMQX_DASHBOARD_PASS}" | grep -q '[^A-Za-z0-9]'; then pw_classes=$((pw_classes + 1)); fi
[ "${pw_classes}" -ge 2 ] || die "EMQX_DASHBOARD_PASS 需包含字母、数字、特殊字符中的至少两类（EMQX 密码策略）"
printf '%s' "${EMQX_NODE_COOKIE}" | grep -Eq '^[A-Za-z0-9._-]+$' || die "EMQX_NODE_COOKIE 仅支持字母/数字/._-"
[ "${#EMQX_NODE_COOKIE}" -ge 16 ] || die "EMQX_NODE_COOKIE 长度至少 16 位，请使用强随机值"
[ "${EMQX_NODE_COOKIE}" != "ChangeMe_EMQX_Cookie_2026" ] || log_warn "当前仍在使用示例 Cookie，生产必须在三台统一替换为强随机值"
[ "${EMQX_DASHBOARD_PASS}" != "ChangeMe_123" ] || log_warn "当前仍在使用示例 Dashboard 密码 ChangeMe_123，生产必须修改"

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${EMQX_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || die "EMQX_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${EMQX_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || die "EMQX_CLUSTER_NODES 存在空节点"
    case "${item}" in *=*) ;; *) die "节点格式错误：${item}（应为 name=IPv4）" ;; esac
    name="${item%%=*}"; ip="${item#*=}"
    # EMQX/Erlang 节点名（@ 前部分）仅允许字母/数字/下划线/连字符
    printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_-]+$' || die "节点名非法：${name}（EMQX 节点名仅支持字母/数字/下划线/连字符）"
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
if [ -n "${EMQX_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${EMQX_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || die "EMQX_NODE_NAME=${EMQX_NODE_NAME} 不在 EMQX_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("$i")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || die "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 EMQX_NODE_NAME=emqx1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"; NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${EMQX_SKIP_IP_CHECK:-0}" = "1" ]; then
    log_warn "已通过 EMQX_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    die "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi
NODE_ATOM="${NODE_NAME}@${NODE_IP}"
SEED_ITEMS=""
for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
  [ -n "${SEED_ITEMS}" ] && SEED_ITEMS+=", "
  SEED_ITEMS+="\"${CLUSTER_NAMES[$i]}@${CLUSTER_IPS[$i]}\""
done
SEEDS_HOCON="[${SEED_ITEMS}]"
log_info "本机节点：${NODE_NAME}（${NODE_IP}），节点名：${NODE_ATOM}；集群名：${EMQX_CLUSTER_NAME}"
log_info "静态种子：${SEEDS_HOCON}"

# ---------- 1. 操作系统识别 ----------
[ -r /etc/os-release ] || die "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"; OS_VER="${VERSION_ID:-}"; OS_CODENAME="${VERSION_CODENAME:-}"
log_info "检测到操作系统：${OS_ID} ${OS_VER}"
PKG_MGR=""
APT_SUITE=""
YUM_MAJOR=""
case "${OS_ID}" in
  ubuntu)
    if [ -z "${OS_CODENAME}" ] && command -v lsb_release >/dev/null 2>&1; then OS_CODENAME="$(lsb_release -cs)"; fi
    case "${OS_CODENAME}" in focal|jammy) APT_SUITE="${OS_CODENAME}"; PKG_MGR="apt" ;; *) die "仅支持 Ubuntu 20.04(focal)/22.04(jammy)，当前：${OS_CODENAME:-未知}" ;; esac
    ;;
  debian)
    case "${OS_VER}" in 11|12) APT_SUITE="${OS_CODENAME:-bookworm}"; PKG_MGR="apt" ;; *) die "仅支持 Debian 11/12，当前：${OS_VER:-未知}" ;; esac
    ;;
  centos|rhel|rocky|almalinux|ol)
    RELEASE_MAJOR="${OS_VER%%.*}"
    case "${RELEASE_MAJOR}" in 7|8|9) YUM_MAJOR="${RELEASE_MAJOR}"; PKG_MGR="yum" ;; *) die "仅支持 CentOS/RHEL 7/8/9，当前主版本：${RELEASE_MAJOR:-未知}" ;; esac
    ;;
  kylin)
    KYLIN_MAJOR="${OS_VER#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    [ "${KYLIN_MAJOR}" = "10" ] || die "仅支持 Kylin V10，当前版本：${OS_VER:-未知}"
    YUM_MAJOR="${EMQX_EL_REPO_MAJOR:-8}"
    case "${YUM_MAJOR}" in 7|8|9) ;; *) die "EMQX_EL_REPO_MAJOR 仅支持 7/8/9：${YUM_MAJOR}" ;; esac
    PKG_MGR="yum"
    ;;
  *) die "不支持的操作系统：${OS_ID:-未知}（仅支持 ubuntu/debian、centos|rhel|rocky|almalinux|ol、kylin V10）" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，要求 systemd 环境"
[ -d /run/systemd/system ] || die "当前环境未以 systemd 运行（PID 1 不是 systemd）"

run_timeout() { local sec="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout "${sec}" "$@"; else "$@"; fi; }

# ---------- 2. 停止旧服务并检查端口 ----------
if systemctl is-active --quiet emqx 2>/dev/null; then
  log_info "停止已有 emqx 服务..."
  systemctl stop emqx || die "停止已有 emqx 服务失败"
fi
check_port_free() {
  local port="$1" listeners=""
  if command -v ss >/dev/null 2>&1; then listeners="$(ss -lnt 2>/dev/null | awk '{print $4}' || true)"
  elif command -v netstat >/dev/null 2>&1; then listeners="$(netstat -lnt 2>/dev/null | awk '{print $4}' || true)"; fi
  if [ -n "${listeners}" ] && printf '%s\n' "${listeners}" | grep -Eq "[:.]${port}$"; then
    die "端口 ${port} 已被占用，请先释放（ss -lntp | grep ${port}）"
  fi
}
check_port_free "${EMQX_MQTT_PORT}"
check_port_free "${EMQX_DASHBOARD_PORT}"

# ---------- 3. 安装 EMQX 软件包 ----------
install_emqx_package() {
  if [ -n "${EMQX_PACKAGE}" ]; then
    [ -f "${EMQX_PACKAGE}" ] || die "EMQX_PACKAGE 指定的文件不存在：${EMQX_PACKAGE}"
    log_info "使用离线安装包安装 EMQX：${EMQX_PACKAGE}"
    if [ "${PKG_MGR}" = "yum" ]; then
      yum install -y "${EMQX_PACKAGE}" || rpm -Uvh "${EMQX_PACKAGE}" || die "离线 RPM 安装失败：${EMQX_PACKAGE}"
    else
      local abs_pkg; abs_pkg="$(cd "$(dirname "${EMQX_PACKAGE}")" && pwd)/$(basename "${EMQX_PACKAGE}")"
      if ! apt-get install -y "${abs_pkg}"; then
        dpkg -i "${abs_pkg}" || true
        apt-get -f install -y || die "离线 DEB 安装失败：${EMQX_PACKAGE}"
      fi
    fi
    return 0
  fi
  if [ "${PKG_MGR}" = "apt" ]; then
    log_info "配置 EMQX 官方 apt 源（packagecloud ubuntu/${APT_SUITE}）..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || die "apt-get update 失败"
    apt-get install -y curl gnupg lsb-release ca-certificates || die "安装基础依赖失败"
    install -d -m 0755 /etc/apt/keyrings
    rm -f /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg
    curl -fsSL "${KEY_URL}" | gpg --dearmor -o /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg || die "导入 EMQX GPG 公钥失败"
    chmod 0644 /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/emqx_emqx-archive-keyring.gpg] ${APT_REPO_BASE}/ ${APT_SUITE} main" \
      > /etc/apt/sources.list.d/emqx_emqx.list
    apt-get update -y || die "更新 EMQX apt 源失败"
    apt-get install -y "emqx=${EMQX_VER}" || die "安装 emqx=${EMQX_VER} 失败（请确认源中存在该版本，或使用 EMQX_PACKAGE 离线安装）"
  else
    log_info "配置 EMQX 官方 yum 源（packagecloud el/${YUM_MAJOR}）..."
    yum install -y curl || die "安装 curl 失败"
    cat > /etc/yum.repos.d/emqx_emqx.repo <<EOF
[emqx_emqx]
name=emqx_emqx
baseurl=${YUM_REPO_BASE}/${YUM_MAJOR}/\$basearch
repo_gpgcheck=1
gpgcheck=0
enabled=1
gpgkey=${KEY_URL}
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
metadata_expire=300
EOF
    if [ "${YUM_MAJOR}" = "7" ]; then
      if ! yum install -y pygpgme --disablerepo='emqx_emqx' >/dev/null 2>&1; then
        log_warn "pygpgme 安装失败（el7 无 EPEL 时常见），将 repo_gpgcheck 降级为 0 后继续"
        sed -i 's/repo_gpgcheck=1/repo_gpgcheck=0/' /etc/yum.repos.d/emqx_emqx.repo
      fi
    fi
    yum install -y "emqx-${EMQX_VER}" || die "安装 emqx-${EMQX_VER} 失败（请确认源中存在该版本，或使用 EMQX_PACKAGE 离线安装）"
  fi
}
log_info "步骤 1/5：安装 EMQX ${EMQX_VER} 软件包..."
install_emqx_package

# 校验已安装版本
INSTALLED_VER=""
if [ "${PKG_MGR}" = "apt" ]; then
  INSTALLED_VER="$(dpkg-query -W -f '${Version}' emqx 2>/dev/null || true)"
else
  INSTALLED_VER="$(rpm -q emqx --qf '%{VERSION}' 2>/dev/null || true)"
fi
printf '%s' "${INSTALLED_VER}" | grep -q "^${EMQX_VER}" || die "已安装 EMQX 版本（${INSTALLED_VER:-未安装}）与期望版本（${EMQX_VER}）不一致"
log_ok "已安装 EMQX ${INSTALLED_VER}"

# 包安装后可能自动启动，统一停掉再写配置
systemctl stop emqx >/dev/null 2>&1 || true

# ---------- 4. 配置节点与集群 ----------
log_info "步骤 2/5：生成 ${CONF_FILE} 与集群元数据..."
install -d -m 0755 "${CONF_DIR}"
if [ -f "${CONF_FILE}" ]; then
  cp -a "${CONF_FILE}" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)" || true
fi
CONF_TMP="${CONF_FILE}.tmp.$$"
sed -e "s|__NODE_NAME__|${NODE_ATOM}|g" \
    -e "s|__NODE_COOKIE__|${EMQX_NODE_COOKIE}|g" \
    -e "s|__CLUSTER_NAME__|${EMQX_CLUSTER_NAME}|g" \
    -e "s|__SEEDS__|${SEEDS_HOCON}|g" \
    -e "s|__DASHBOARD_PORT__|${EMQX_DASHBOARD_PORT}|g" \
    -e "s|__DASHBOARD_USER__|${EMQX_DASHBOARD_USER}|g" \
    -e "s|__DASHBOARD_PASS__|${EMQX_DASHBOARD_PASS}|g" \
    -e "s|__MQTT_PORT__|${EMQX_MQTT_PORT}|g" \
    "${SCRIPT_DIR}/emqx.conf.tpl" > "${CONF_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${CONF_TMP}"; then
  rm -f "${CONF_TMP}"; die "配置模板占位符替换失败：${CONF_FILE}"
fi
# 包内默认属主可能为 emqx:emqx 或 root:root，统一为 root:emqx 0640（若无 emqx 组则 root:root）
if getent group emqx >/dev/null 2>&1; then
  chown root:emqx "${CONF_TMP}"; chmod 0640 "${CONF_TMP}"
else
  chown root:root "${CONF_TMP}"; chmod 0600 "${CONF_TMP}"
fi
mv -f "${CONF_TMP}" "${CONF_FILE}"

# 集群元数据（不含密码/Cookie）
CE_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'EMQX_CLUSTER_NODES=%s\n' "${EMQX_CLUSTER_NODES}"
  printf 'EMQX_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'EMQX_NODE_IP=%s\n' "${NODE_IP}"
  printf 'EMQX_NODE_ATOM=%s\n' "${NODE_ATOM}"
  printf 'EMQX_CLUSTER_NAME=%s\n' "${EMQX_CLUSTER_NAME}"
  printf 'EMQX_VERSION=%s\n' "${EMQX_VER}"
  printf 'EMQX_MQTT_PORT=%s\n' "${EMQX_MQTT_PORT}"
  printf 'EMQX_DASHBOARD_PORT=%s\n' "${EMQX_DASHBOARD_PORT}"
  printf 'EMQX_DASHBOARD_USER=%s\n' "${EMQX_DASHBOARD_USER}"
} > "${CE_TMP}"
if getent group emqx >/dev/null 2>&1; then chown root:emqx "${CE_TMP}"; chmod 0640 "${CE_TMP}"; else chown root:root "${CE_TMP}"; chmod 0600 "${CE_TMP}"; fi
mv -f "${CE_TMP}" "${CLUSTER_ENV_FILE}"

# 密钥环境文件（仅 root 0600；verify.sh / 重装复用）
SE_TMP="${SECRET_ENV_FILE}.tmp.$$"
{
  printf '# EMQX 集群密钥配置（仅 root 可读，勿泄露）\n'
  printf 'EMQX_DASHBOARD_USER=%s\n' "${EMQX_DASHBOARD_USER}"
  printf 'EMQX_DASHBOARD_PASS=%s\n' "${EMQX_DASHBOARD_PASS}"
  printf 'EMQX_NODE_COOKIE=%s\n' "${EMQX_NODE_COOKIE}"
} > "${SE_TMP}"
chown root:root "${SE_TMP}"; chmod 0600 "${SE_TMP}"
mv -f "${SE_TMP}" "${SECRET_ENV_FILE}"

install -d -m 0750 "${DATA_DIR}"
if id emqx >/dev/null 2>&1; then
  chown -R emqx:emqx "${DATA_DIR}" 2>/dev/null || true
fi

# ---------- 5. 启动并等待就绪 ----------
log_info "步骤 3/5：启动 emqx 服务并设置开机自启..."
systemctl daemon-reload
systemctl enable emqx >/dev/null 2>&1 || systemctl enable emqx || die "enable emqx 失败"
systemctl restart emqx || die "启动 emqx 失败，请查看 journalctl -u emqx -n 100 --no-pager"

emqx_ready() {
  local out rc=0
  out="$(run_timeout 10 emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || printf '%s' "${out}" | grep -Eq 'is (started|running)'; then return 0; fi
  return 1
}
log_info "步骤 4/5：等待 emqx 就绪（最多 ${WAIT_TIMEOUT} 秒）..."
START_TS="$(date +%s)"; READY=0
while :; do
  if emqx_ready; then READY=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
if [ "${READY}" -ne 1 ]; then
  emqx ctl status 2>&1 || true
  journalctl -u emqx -n 60 --no-pager 2>&1 || true
  die "EMQX 在 ${WAIT_TIMEOUT} 秒内未就绪"
fi
log_ok "EMQX 本机节点已就绪：$(emqx ctl status 2>/dev/null || true)"

# 同步 Dashboard 管理员密码（已有数据目录时 default_password 不生效，CLI 可覆盖）
if emqx ctl admins passwd "${EMQX_DASHBOARD_USER}" "${EMQX_DASHBOARD_PASS}" >/dev/null 2>&1; then
  log_sub "Dashboard 账号 ${EMQX_DASHBOARD_USER} 密码已同步设置"
elif emqx ctl admins add "${EMQX_DASHBOARD_USER}" "${EMQX_DASHBOARD_PASS}" "administrator" >/dev/null 2>&1; then
  log_sub "Dashboard 账号 ${EMQX_DASHBOARD_USER} 已创建并设置密码"
else
  log_warn "emqx ctl admins 同步账号失败（可能已由配置初始化），如登录失败请手动修改 Dashboard 密码"
fi

# 等待 Dashboard HTTP 可达
DASH_URL="http://127.0.0.1:${EMQX_DASHBOARD_PORT}/"
DASH_OK=0
START_TS="$(date +%s)"
while :; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${DASH_URL}" 2>/dev/null || true)"
  if [ -n "${code}" ] && [ "${code}" != "000" ]; then DASH_OK=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
[ "${DASH_OK}" -eq 1 ] || die "Dashboard ${DASH_URL} 在 ${WAIT_TIMEOUT} 秒内不可达"
log_ok "Dashboard HTTP 可达：${DASH_URL}"

if [ "${WAIT_CLUSTER_TIMEOUT}" -gt 0 ] 2>/dev/null; then
  log_info "等待三节点集群收敛（最多 ${WAIT_CLUSTER_TIMEOUT} 秒）..."
  CSTART="$(date +%s)"; COK=0
  while :; do
    cst="$(emqx ctl cluster status 2>/dev/null || true)"
    running_part="$(printf '%s' "${cst}" | tr '\n' ' ' | sed -n 's/.*running_nodes[[:space:]]*=>[[:space:]]*\[\([^]]*\)\].*/\1/p')"
    all_in=1
    for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
      printf '%s' "${running_part}" | grep -Fq "'${CLUSTER_NAMES[$i]}@${CLUSTER_IPS[$i]}'" || { all_in=0; break; }
    done
    if [ "${all_in}" -eq 1 ]; then
      COK=1; break
    fi
    [ $(( $(date +%s) - CSTART )) -ge "${WAIT_CLUSTER_TIMEOUT}" ] && break
    sleep 2
  done
  [ "${COK}" -eq 1 ] || die "集群在 ${WAIT_CLUSTER_TIMEOUT} 秒内未收敛；请确认其余两台节点已安装启动"
  log_ok "三节点集群已收敛"
fi

echo "=============================================================="
log_info "EMQX ${EMQX_VER} 裸机集群节点安装完成：${NODE_NAME}（${NODE_IP}）"
log_info "节点名：${NODE_ATOM}；集群名：${EMQX_CLUSTER_NAME}；静态种子：${SEEDS_HOCON}"
log_info "MQTT：${NODE_IP}:${EMQX_MQTT_PORT}；Dashboard：http://${NODE_IP}:${EMQX_DASHBOARD_PORT}（账号 ${EMQX_DASHBOARD_USER}）"
log_info "配置：${CONF_FILE}；数据：${DATA_DIR}；集群元数据：${CLUSTER_ENV_FILE}"
log_info "后续步骤："
log_info "  1) 在其余两台节点执行相同安装命令（EMQX_CLUSTER_NODES、Cookie、Dashboard 密码三台一致）；"
log_info "  2) 三台全部完成后，在任意一台执行验证：bash ${SCRIPT_DIR}/verify.sh"
log_warn "节点间需放通 Erlang 分布端口 4370（以及 4369/epmd、5369/gen_rpc），仅限内网；不要暴露 Dashboard 18083 到公网"
log_warn "当前未配置客户端认证/ACL/TLS，仅适用于隔离内网演练；生产必须开启认证、ACL、TLS 并修改默认口令与 Cookie"
echo "=============================================================="