#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机二进制一主二从 GTID 集群 —— 单节点安装脚本（默认 8.4.13，兼容 5.7.44）
# 兼容：CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 V10（yum，默认 el/8 源）、
#       Ubuntu 20.04/22.04/24.04
# 版本选择：MYSQL_VERSION=8.4.13（默认）| 5.7.44（5.7 最终版，已 EOL；仅 EL7 x86_64 官方 YUM 源）
# 官方下载页：https://dev.mysql.com/downloads/mysql/ ；官方源页面：
#   YUM https://dev.mysql.com/downloads/repo/yum/ ；APT https://dev.mysql.com/downloads/repo/apt/
# 官方 Linux Generic 8.4.13 包（glibc 2.28+）：
#   x86_64 https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz
#   aarch64 https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz
# 官方 Linux Generic 5.7.44 包（glibc 2.12+，仅 x86_64；无 aarch64 通用包）：
#   https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz
# 说明：官方 YUM 源提供 x86_64 与 aarch64 仓库（EL8/EL9/Kylin 默认 el8 均可用）；官方 Ubuntu APT
#   仓库当前仅提供 amd64 包（binary-arm64 不存在），Ubuntu ARM64 请使用上面的 aarch64 通用包手动部署。
#
# 用法（三台机器分别执行，MYSQL_CLUSTER_NODES 三台保持一致）：
#   sudo MYSQL_CLUSTER_NODES="mysql1=IP1,mysql2=IP2,mysql3=IP3" \
#        MYSQL_ROOT_PASS="满足策略的强口令" \
#        MYSQL_REPL_PASS="复制/校验账号密码" \
#        bash install-mysql-node.sh
#   # 5.7.44 兼容分支（仅 EL7 x86_64）：
#   sudo MYSQL_VERSION=5.7.44 MYSQL_CLUSTER_NODES="..." ... bash install-mysql-node.sh
#
# 角色约定：节点列表第 1 个节点为 master（read_only=OFF），第 2/3 个为 slave
#           （read_only=ON），server-id 依次为 1/2/3。
# 说明：
#   - 默认安装 MySQL 8.4 LTS（EL7 与 Ubuntu 20.04 回退 8.0 兼容分支，与 01-standalone 一致）；
#   - MYSQL_VERSION=5.7.44 时安装 MySQL 5.7.44（仅 EL7 x86_64 官方 YUM 源），配置自动改写为
#     expire_logs_days / slave_parallel_workers，repl 额外授予 SUPER（5.7 远程 CHANGE MASTER TO 需要）；
#   - 每台节点都会在本机创建 repl@'%' 账号（8.x：REPLICATION SLAVE/CLIENT/ADMIN/PROCESS；
#     5.7：REPLICATION SLAVE/CLIENT/PROCESS/SUPER），以及 db_repl_test.* 权限供 verify.sh 远程校验，
#     root 仅保留本机访问；
#   - 三台全部安装完成后，在任意一台执行 setup-replication.sh 建立 GTID 复制，
#     再执行 verify.sh 验证；
#   - 支持环境变量：MYSQL_CLUSTER_NODES、MYSQL_NODE_NAME、MYSQL_SKIP_IP_CHECK、
#     MYSQL_PORT（默认 3306）、MYSQL_ROOT_PASS、MYSQL_REPL_PASS、MYSQL_VERSION（8.4.13|5.7.44）、
#     MYSQL_BUFFER_POOL（默认 512M）、MYSQL_EL_REPO_MAJOR、WAIT_TIMEOUT（默认 120）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MYSQL_CLUSTER_NODES="${MYSQL_CLUSTER_NODES:-}"
MYSQL_NODE_NAME="${MYSQL_NODE_NAME:-}"
MYSQL_PORT="${MYSQL_PORT:-3306}"
MYSQL_ROOT_PASS="${MYSQL_ROOT_PASS:-}"
MYSQL_REPL_PASS="${MYSQL_REPL_PASS:-}"
MYSQL_VERSION_EXPLICIT=0
[ -n "${MYSQL_VERSION:-}" ] && MYSQL_VERSION_EXPLICIT=1
MYSQL_VERSION="${MYSQL_VERSION:-8.4.13}"
MYSQL_BUFFER_POOL="${MYSQL_BUFFER_POOL:-512M}"
MYSQL_EL_REPO_MAJOR="${MYSQL_EL_REPO_MAJOR:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"

CONF_DIR="/etc/mysql"
CLUSTER_ENV_FILE="${CONF_DIR}/cluster.env"
SECRET_ENV_FILE="${CONF_DIR}/cluster-secret.env"

RPM84_EL8="https://dev.mysql.com/get/mysql84-community-release-el8-3.noarch.rpm"
RPM84_EL9="https://dev.mysql.com/get/mysql84-community-release-el9-4.noarch.rpm"
RPM80_EL7="https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm"
RPM57_EL7="https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm"
MYSQL57_VER="5.7.44"
MYSQL_APT_KEY="https://repo.mysql.com/RPM-GPG-KEY-mysql-2025"
MYSQL_APT_BASE="https://repo.mysql.com/apt/ubuntu"

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

# 版本归一化：8.4.13（默认）/ 5.7.44（5.7 兼容分支，已 EOL）
case "${MYSQL_VERSION}" in
  8.4|8.4.13) MYSQL_VERSION="8.4.13" ;;
  5.7|5.7.44) MYSQL_VERSION="5.7.44" ;;
  *) die "不支持的 MYSQL_VERSION：${MYSQL_VERSION}（仅支持 8.4.13 默认 / 5.7.44 兼容分支）" ;;
esac
# 未显式指定版本时，若本机已安装 5.7.x，自动沿用 5.7.44 兼容分支（避免重跑脚本误改配置为 8.x）
if [ "${MYSQL_VERSION_EXPLICIT}" -eq 0 ] && command -v mysqld >/dev/null 2>&1; then
  EXISTING_MYSQLD_VER="$(mysqld --version 2>/dev/null || true)"
  case "${EXISTING_MYSQLD_VER}" in
    *5.7.*)
      MYSQL_VERSION="5.7.44"
      log_warn "检测到已安装 MySQL 5.7（${EXISTING_MYSQLD_VER}），自动沿用 5.7.44 兼容分支"
      ;;
  esac
fi
AUTH_PLUGIN="caching_sha2_password"
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  AUTH_PLUGIN="mysql_native_password"
fi

read_env_value() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true; }
is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

# 复用已有 cluster.env / cluster-secret.env 中未显式传入的参数
if [ -f "${CLUSTER_ENV_FILE}" ]; then
  if [ -z "${MYSQL_CLUSTER_NODES}" ]; then
    saved="$(read_env_value MYSQL_CLUSTER_NODES "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && MYSQL_CLUSTER_NODES="${saved}"
  fi
  if [ "${MYSQL_PORT}" = "3306" ]; then
    saved="$(read_env_value MYSQL_PORT "${CLUSTER_ENV_FILE}")"; [ -n "${saved}" ] && MYSQL_PORT="${saved}"
  fi
fi
if [ -f "${SECRET_ENV_FILE}" ]; then
  if [ -z "${MYSQL_ROOT_PASS}" ]; then
    saved="$(read_env_value MYSQL_ROOT_PASS "${SECRET_ENV_FILE}")"; [ -n "${saved}" ] && MYSQL_ROOT_PASS="${saved}"
  fi
  if [ -z "${MYSQL_REPL_PASS}" ]; then
    saved="$(read_env_value MYSQL_REPL_PASS "${SECRET_ENV_FILE}")"; [ -n "${saved}" ] && MYSQL_REPL_PASS="${saved}"
  fi
fi
MYSQL_ROOT_PASS="${MYSQL_ROOT_PASS:-ChangeMe_123!}"
MYSQL_REPL_PASS="${MYSQL_REPL_PASS:-ChangeMe_Repl_123!}"

# ---------- 0. 前置检查与节点解析 ----------
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行：sudo bash $0"
[ -f "${SCRIPT_DIR}/my-cluster.cnf.tpl" ] || die "未找到模板：${SCRIPT_DIR}/my-cluster.cnf.tpl"
[ -n "${MYSQL_CLUSTER_NODES}" ] || die "缺少 MYSQL_CLUSTER_NODES，示例：MYSQL_CLUSTER_NODES=\"mysql1=IP1,mysql2=IP2,mysql3=IP3\" bash $0"
printf '%s' "${MYSQL_PORT}" | grep -Eq '^[0-9]+$' || die "MYSQL_PORT 非法：${MYSQL_PORT}"
[ "${#MYSQL_ROOT_PASS}" -ge 8 ] || die "MYSQL_ROOT_PASS 长度至少 8 位，请使用满足 MySQL 密码策略的强口令"
printf '%s' "${MYSQL_ROOT_PASS}" | grep -Eq '^[A-Za-z0-9._@%+=:,!/-]+$' \
  || die "MYSQL_ROOT_PASS 含不安全字符；仅支持字母/数字/._@%+=:,!/-（须含大小写、数字、特殊字符）"
[ "${#MYSQL_REPL_PASS}" -ge 8 ] || die "MYSQL_REPL_PASS 长度至少 8 位"
printf '%s' "${MYSQL_REPL_PASS}" | grep -Eq '^[A-Za-z0-9._@%+=:,!/-]+$' \
  || die "MYSQL_REPL_PASS 含不安全字符；仅支持字母/数字/._@%+=:,!/-"
[ "${MYSQL_ROOT_PASS}" != "ChangeMe_123!" ] || log_warn "当前仍在使用示例 root 密码，生产必须修改"
[ "${MYSQL_REPL_PASS}" != "ChangeMe_Repl_123!" ] || log_warn "当前仍在使用示例 repl 密码，生产必须修改"

CLUSTER_NAMES=(); CLUSTER_IPS=()
parse_cluster_nodes() {
  local item name ip i
  local -a items=()
  local raw="${MYSQL_CLUSTER_NODES// /}"
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || die "MYSQL_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${MYSQL_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    [ -n "${item}" ] || die "MYSQL_CLUSTER_NODES 存在空节点"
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
if [ -n "${MYSQL_NODE_NAME}" ]; then
  for ((i = 0; i < ${#CLUSTER_NAMES[@]}; i++)); do
    if [ "${CLUSTER_NAMES[$i]}" = "${MYSQL_NODE_NAME}" ]; then NODE_INDEX="${i}"; break; fi
  done
  [ "${NODE_INDEX}" -ge 0 ] || die "MYSQL_NODE_NAME=${MYSQL_NODE_NAME} 不在 MYSQL_CLUSTER_NODES 中"
else
  MATCHED=()
  for ((i = 0; i < ${#CLUSTER_IPS[@]}; i++)); do
    local_ip_present "${CLUSTER_IPS[$i]}" && MATCHED+=("$i")
  done
  [ "${#MATCHED[@]}" -eq 1 ] || die "无法唯一识别本机节点（本机 IP：$(printf '%s' "${LOCAL_IPS}" | tr '\n' ' ')；匹配数=${#MATCHED[@]}）。请设置 MYSQL_NODE_NAME=mysql1 后重试"
  NODE_INDEX="${MATCHED[0]}"
fi
NODE_NAME="${CLUSTER_NAMES[$NODE_INDEX]}"; NODE_IP="${CLUSTER_IPS[$NODE_INDEX]}"
if ! local_ip_present "${NODE_IP}"; then
  if [ "${MYSQL_SKIP_IP_CHECK:-0}" = "1" ]; then
    log_warn "已通过 MYSQL_SKIP_IP_CHECK=1 跳过本机 IP 校验（${NODE_IP} 不在本机地址列表）"
  else
    die "节点 ${NODE_NAME} 配置的 IP ${NODE_IP} 不在本机地址列表"
  fi
fi
SERVER_ID=$((NODE_INDEX + 1))
if [ "${NODE_INDEX}" -eq 0 ]; then
  NODE_ROLE="master"; READ_ONLY="OFF"
else
  NODE_ROLE="slave"; READ_ONLY="ON"
fi
log_info "本机节点：${NODE_NAME}（${NODE_IP}），角色：${NODE_ROLE}，server-id=${SERVER_ID}"
log_info "集群节点：${MYSQL_CLUSTER_NODES}（第 1 个为 master，其余为 slave）"

# ---------- 1. 操作系统识别与软件包安装 ----------
[ -r /etc/os-release ] || die "未找到 /etc/os-release，无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"; OS_VER="${VERSION_ID:-}"; OS_CODENAME="${VERSION_CODENAME:-}"
log_info "检测到操作系统：${OS_ID} ${OS_VER}"
log_info "目标 MySQL 版本：${MYSQL_VERSION}"
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  log_warn "MySQL 5.7 已于 2023-10-31 EOL，5.7.44 为 5.7 最终版，仅用于存量系统兼容；建议规划迁移到 8.4 LTS"
fi
PKG_MGR=""; SVC_NAME=""; MYSQL_SERIES=""
EL_VER=""
case "${OS_ID}" in
  centos|rhel|rocky|almalinux|ol)
    PKG_MGR="yum"; SVC_NAME="mysqld"; EL_VER="${OS_VER%%.*}"
    case "${EL_VER}" in 7|8|9) ;; *) die "仅支持 EL 7/8/9，当前：${OS_VER:-未知}" ;; esac
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      [ "${EL_VER}" = "7" ] || die "MySQL 5.7.44 官方 YUM 源仅支持 EL7 x86_64（无 EL${EL_VER} 仓库）；请改用 Docker 形态（mysql:5.7.44）或按 04-cluster-binary/README.md 手工部署官方 Generic 包"
      [ "$(uname -m)" = "x86_64" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 x86_64（当前架构：$(uname -m)）；请改用 Docker 形态（mysql:5.7.44）"
    fi
    ;;
  kylin)
    PKG_MGR="yum"; SVC_NAME="mysqld"
    KYLIN_MAJOR="${OS_VER#[Vv]}"; KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    [ "${KYLIN_MAJOR}" = "10" ] || die "仅支持 Kylin V10，当前版本：${OS_VER:-未知}"
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      EL_VER="${MYSQL_EL_REPO_MAJOR:-}"
      [ "${EL_VER}" = "7" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 EL7 仓库；Kylin V10 如需尝试请显式设置 MYSQL_EL_REPO_MAJOR=7（不保证兼容），否则请改用 Docker 形态 mysql:5.7.44"
      [ "$(uname -m)" = "x86_64" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 x86_64（当前架构：$(uname -m)）；请改用 Docker 形态 mysql:5.7.44"
    else
      EL_VER="${MYSQL_EL_REPO_MAJOR:-8}"
      case "${EL_VER}" in 7|8|9) ;; *) die "MYSQL_EL_REPO_MAJOR 仅支持 7/8/9：${EL_VER}" ;; esac
    fi
    ;;
  ubuntu)
    PKG_MGR="apt"; SVC_NAME="mysql"
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      die "MySQL 5.7.44 官方 APT 仓库仅 bionic 且止步 5.7.42，不提供 5.7.44；请改用 Docker 形态（mysql:5.7.44）或按 04-cluster-binary/README.md 手工部署官方 Generic 包（x86_64）"
    fi
    if [ -z "${OS_CODENAME}" ] && command -v lsb_release >/dev/null 2>&1; then OS_CODENAME="$(lsb_release -cs)"; fi
    case "${OS_CODENAME}" in focal|jammy|noble) ;; *) die "仅支持 Ubuntu 20.04/22.04/24.04，当前：${OS_CODENAME:-未知}" ;; esac
    if [ "${OS_CODENAME}" != "focal" ] && { [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; }; then
      die "MySQL 官方 APT 仓库当前未提供 mysql-8.4-lts arm64 包（binary-arm64 不存在）；Ubuntu ARM64 请使用官方通用包 mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz 手动部署（需 glibc 2.28+），或改用 EL8/EL9 aarch64 官方 YUM 源；详见 04-cluster-binary/README.md"
    fi
    ;;
  *) die "不支持的操作系统：${OS_ID:-未知}（仅支持 EL 7/8/9、Kylin V10、Ubuntu 20.04/22.04/24.04）" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl，要求 systemd 环境"
[ -d /run/systemd/system ] || die "当前环境未以 systemd 运行（PID 1 不是 systemd）"

mysql_pkg_installed() {
  if [ "${PKG_MGR}" = "yum" ]; then rpm -q mysql-community-server >/dev/null 2>&1; else dpkg -s mysql-community-server >/dev/null 2>&1 || dpkg -s mysql-server >/dev/null 2>&1; fi
}
install_mysql_packages() {
  if mysql_pkg_installed; then
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      local installed_ver
      installed_ver="$(mysqld --version 2>/dev/null || mysql --version 2>/dev/null || true)"
      case "${installed_ver}" in
        *5.7.44*) log_sub "检测到已安装 MySQL 5.7.44，跳过软件源配置与安装"; return 0 ;;
        *) die "检测到已安装其他版本 MySQL（${installed_ver:-未知}），不支持原地切换到 5.7.44；请使用干净主机，或先备份并卸载旧版本" ;;
      esac
    fi
    log_sub "检测到已安装 MySQL 服务端，跳过软件源配置与安装"
    return 0
  fi
  if [ "${PKG_MGR}" = "yum" ]; then
    local repo_rpm
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      repo_rpm="${RPM57_EL7}"; MYSQL_SERIES="5.7.44（5.7 兼容分支，已 EOL）"
      # 清理其他版本社区源 RPM，避免 /etc/yum.repos.d/mysql-community.repo 文件冲突
      yum remove -y mysql80-community-release mysql84-community-release >/dev/null 2>&1 || true
    elif [ "${EL_VER}" = "7" ]; then
      repo_rpm="${RPM80_EL7}"; MYSQL_SERIES="8.0（EL7 兼容分支，已 EOL）"
      log_warn "EL7 不在 MySQL 8.4 官方支持范围，使用 mysql80 兼容源（已 EOL）；建议升级到 EL8/EL9"
    elif [ "${EL_VER}" = "8" ]; then repo_rpm="${RPM84_EL8}"; MYSQL_SERIES="8.4 LTS"
    else repo_rpm="${RPM84_EL9}"; MYSQL_SERIES="8.4 LTS"; fi
    log_info "安装 MySQL 社区源 RPM：${repo_rpm}"
    yum install -y "${repo_rpm}" || die "MySQL 社区源 RPM 安装失败，请检查外网连通性/离线源"
    if [ "${EL_VER}" = "8" ]; then
      yum module disable -y mysql || log_warn "禁用 AppStream mysql 模块失败（若系统无该模块可忽略）"
    fi
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      yum install -y "mysql-community-server-${MYSQL57_VER}" || die "mysql-community-server-${MYSQL57_VER} 安装失败"
    else
      yum install -y mysql-community-server || die "mysql-community-server 安装失败"
    fi
  else
    export DEBIAN_FRONTEND=noninteractive
    if [ "${OS_CODENAME}" = "focal" ]; then
      MYSQL_SERIES="8.0（Ubuntu 20.04 兼容分支，已 EOL）"
      log_warn "Ubuntu 20.04 官方源不提供 mysql-8.4-lts，使用发行版 mysql-server 8.0 兼容分支（已 EOL）"
      apt-get update -y || die "apt-get update 失败"
      apt-get install -y mysql-server || die "mysql-server 安装失败"
    else
      MYSQL_SERIES="8.4 LTS"
      log_info "添加 MySQL 8.4 LTS 官方 APT 源（${OS_CODENAME}）..."
      apt-get update -y || die "apt-get update 失败"
      apt-get install -y curl gnupg ca-certificates || die "安装 APT 源依赖失败"
      install -d -m 0755 /etc/apt/keyrings
      rm -f /etc/apt/keyrings/mysql.gpg
      curl -fsSL "${MYSQL_APT_KEY}" | gpg --dearmor -o /etc/apt/keyrings/mysql.gpg || die "导入 MySQL GPG 公钥失败"
      chmod 0644 /etc/apt/keyrings/mysql.gpg
      echo "deb [signed-by=/etc/apt/keyrings/mysql.gpg] ${MYSQL_APT_BASE}/ ${OS_CODENAME} mysql-8.4-lts" \
        > /etc/apt/sources.list.d/mysql84.list
      apt-get update -y || die "更新 MySQL 8.4 apt 源失败"
      apt-get install -y mysql-community-server || die "mysql-community-server 安装失败"
    fi
  fi
}
log_info "步骤 1/5：安装 MySQL 服务端..."
install_mysql_packages
MYSQL_VER_OUT="$(mysqld --version 2>/dev/null || mysql --version 2>/dev/null || true)"
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  case "${MYSQL_VER_OUT}" in
    *5.7.44*) ;;
    *) die "安装版本校验失败：期望 5.7.44，实际 ${MYSQL_VER_OUT:-未知}" ;;
  esac
fi
MYSQL_VER_SHORT="$(printf '%s' "${MYSQL_VER_OUT}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
log_ok "MySQL 服务端就绪：${MYSQL_VER_OUT:-版本未知}"

# ---------- 2. 停止旧服务并安装配置 ----------
if systemctl is-active --quiet "${SVC_NAME}" 2>/dev/null; then
  log_info "停止已有 ${SVC_NAME} 服务以应用配置..."
  systemctl stop "${SVC_NAME}" || die "停止 ${SVC_NAME} 失败"
fi
MYSQL_USER="mysql"
if ! getent group "${MYSQL_USER}" >/dev/null 2>&1; then
  groupadd --system "${MYSQL_USER}" || die "创建系统用户组 ${MYSQL_USER} 失败"
fi
if ! id -u "${MYSQL_USER}" >/dev/null 2>&1; then
  useradd --system --gid "${MYSQL_USER}" --no-create-home --shell /sbin/nologin "${MYSQL_USER}" \
    || die "创建系统用户 ${MYSQL_USER} 失败"
fi
if [ "${PKG_MGR}" = "yum" ]; then
  CNF_DST="/etc/my.cnf"
  MYSQL_SOCKET="/var/lib/mysql/mysql.sock"
  MYSQL_PID_FILE="/var/run/mysqld/mysqld.pid"
  MYSQL_LOG_ERROR="/var/log/mysqld.log"
else
  CNF_DST="/etc/mysql/mysql.conf.d/zz-middleware-cluster.cnf"
  MYSQL_SOCKET="/var/run/mysqld/mysqld.sock"
  MYSQL_PID_FILE="/var/run/mysqld/mysqld.pid"
  MYSQL_LOG_ERROR="/var/log/mysql/error.log"
  install -d -m 0755 /etc/mysql/mysql.conf.d
fi
# 确保运行/日志文件存在且属主正确，避免覆盖配置后临时密码写入失败
[ -d /var/lib/mysql ] || install -d -m 0750 -o "${MYSQL_USER}" -g "${MYSQL_USER}" /var/lib/mysql
[ -d "$(dirname "${MYSQL_PID_FILE}")" ] || install -d -m 0755 -o "${MYSQL_USER}" -g "${MYSQL_USER}" "$(dirname "${MYSQL_PID_FILE}")"
[ -d "$(dirname "${MYSQL_LOG_ERROR}")" ] || install -d -m 0750 -o "${MYSQL_USER}" -g "${MYSQL_USER}" "$(dirname "${MYSQL_LOG_ERROR}")"
[ -e "${MYSQL_LOG_ERROR}" ] || install -m 0640 -o "${MYSQL_USER}" -g "${MYSQL_USER}" /dev/null "${MYSQL_LOG_ERROR}"
chown "${MYSQL_USER}:${MYSQL_USER}" "${MYSQL_LOG_ERROR}" 2>/dev/null || true
if [ -f "${CNF_DST}" ]; then
  cp -a "${CNF_DST}" "${CNF_DST}.bak.$(date +%Y%m%d%H%M%S)" || true
fi
CNF_TMP="${CNF_DST}.tmp.$$"
sed -e "s|__PORT__|${MYSQL_PORT}|g" \
    -e "s|__DATADIR__|/var/lib/mysql|g" \
    -e "s|__SOCKET__|${MYSQL_SOCKET}|g" \
    -e "s|__MYSQL_USER__|${MYSQL_USER}|g" \
    -e "s|__PID_FILE__|${MYSQL_PID_FILE}|g" \
    -e "s|__LOG_ERROR__|${MYSQL_LOG_ERROR}|g" \
    -e "s|__SERVER_ID__|${SERVER_ID}|g" \
    -e "s|__READ_ONLY__|${READ_ONLY}|g" \
    -e "s|__BUFFER_POOL__|${MYSQL_BUFFER_POOL}|g" \
    "${SCRIPT_DIR}/my-cluster.cnf.tpl" > "${CNF_TMP}"
if grep -q '__[A-Z_][A-Z0-9_]*__' "${CNF_TMP}"; then
  rm -f "${CNF_TMP}"; die "配置模板占位符替换失败：${CNF_DST}"
fi
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  # 5.7 不识别 binlog_expire_logs_seconds / replica_parallel_workers
  sed -i \
    -e 's|^binlog_expire_logs_seconds[[:space:]]*=.*|expire_logs_days                = 7|' \
    -e 's|^replica_parallel_workers[[:space:]]*=.*|slave_parallel_workers           = 4\nslave_parallel_type             = LOGICAL_CLOCK|' \
    "${CNF_TMP}"
  grep -q '^expire_logs_days' "${CNF_TMP}" || { rm -f "${CNF_TMP}"; die "5.7 配置改写失败：缺少 expire_logs_days"; }
  grep -q '^slave_parallel_workers' "${CNF_TMP}" || { rm -f "${CNF_TMP}"; die "5.7 配置改写失败：缺少 slave_parallel_workers"; }
  log_info "已按 MySQL 5.7 兼容格式改写配置（expire_logs_days / slave_parallel_workers）"
fi
chown root:root "${CNF_TMP}"; chmod 0644 "${CNF_TMP}"
mv -f "${CNF_TMP}" "${CNF_DST}"
log_info "已写入节点配置：${CNF_DST}（server-id=${SERVER_ID}, read_only=${READ_ONLY}）"
if [ -n "$(find /var/lib/mysql -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
  log_warn "数据目录 /var/lib/mysql 已有内容，将保留现有数据（重复安装不会清空数据）"
fi

# ---------- 3. 启动服务并设置 root 密码 ----------
log_info "步骤 2/5：启动 ${SVC_NAME} 服务并设置开机自启..."
systemctl daemon-reload
systemctl enable "${SVC_NAME}" >/dev/null 2>&1 || systemctl enable "${SVC_NAME}" || die "enable ${SVC_NAME} 失败"
systemctl restart "${SVC_NAME}" || die "启动 ${SVC_NAME} 失败，请查看 journalctl -u ${SVC_NAME} -n 100 --no-pager"
READY=0
for i in $(seq 1 $((WAIT_TIMEOUT / 2))); do
  if mysqladmin ping >/dev/null 2>&1; then READY=1; break; fi
  sleep 2
done
[ "${READY}" -eq 1 ] || die "MySQL 在 ${WAIT_TIMEOUT} 秒内未就绪"
log_ok "MySQL 服务已就绪"

root_auth_ok() { mysql -uroot -p"${MYSQL_ROOT_PASS}" -N -s -e "SELECT 1" >/dev/null 2>&1; }
if ! root_auth_ok; then
  log_info "初始化 root@localhost 密码..."
  TEMP_PASS=""
  for i in $(seq 1 15); do
    TEMP_PASS="$(grep 'temporary password' "${MYSQL_LOG_ERROR}" 2>/dev/null | tail -n 1 | awk '{print $NF}' || true)"
    [ -n "${TEMP_PASS}" ] && break
    sleep 2
  done
  if [ -n "${TEMP_PASS}" ]; then
    log_sub "从 ${MYSQL_LOG_ERROR} 检测到临时密码，尝试 ALTER USER 设置新密码（需满足 validate_password 策略）"
    mysql -uroot -p"${TEMP_PASS}" --connect-expired-password \
      -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}';" >/dev/null 2>&1 || true
  fi
  if ! root_auth_ok; then
    if mysql -uroot -N -s -e "SELECT 1" >/dev/null 2>&1; then
      # Ubuntu 等发行版默认 root@localhost 为 auth_socket（本机 root 免密登录）
      mysql -uroot -e "ALTER USER 'root'@'localhost' IDENTIFIED WITH ${AUTH_PLUGIN} BY '${MYSQL_ROOT_PASS}';" >/dev/null 2>&1 || true
    fi
  fi
  root_auth_ok || die "无法使用 MYSQL_ROOT_PASS 登录 root@localhost；请确认密码满足策略（长度>=8 且含大小写/数字/特殊字符），并检查 ${MYSQL_LOG_ERROR} 与 /var/lib/mysql 初始化状态，若数据目录已有旧密码请手动改密或清空数据目录重新初始化"
fi
log_ok "root@localhost 密码认证通过"

# ---------- 4. 创建 repl 复制/校验账号 ----------
log_info "步骤 3/5：创建 repl@'%' 账号（复制 + verify 校验权限）..."
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  # 5.7 无 REPLICATION_SLAVE_ADMIN 动态权限，远程 CHANGE MASTER TO / START SLAVE 需要 SUPER
  mysql -uroot -p"${MYSQL_ROOT_PASS}" >/dev/null 2>&1 <<SQL
CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH ${AUTH_PLUGIN} BY '${MYSQL_REPL_PASS}';
ALTER USER 'repl'@'%' IDENTIFIED WITH ${AUTH_PLUGIN} BY '${MYSQL_REPL_PASS}';
GRANT REPLICATION SLAVE, REPLICATION CLIENT, PROCESS, SUPER ON *.* TO 'repl'@'%';
GRANT ALL PRIVILEGES ON db_repl_test.* TO 'repl'@'%';
FLUSH PRIVILEGES;
SQL
  mysql -h 127.0.0.1 -P "${MYSQL_PORT}" -urepl -p"${MYSQL_REPL_PASS}" \
    -N -s -e "SELECT 1" >/dev/null 2>&1 || die "repl@'%' 本机 TCP 登录校验失败（请检查用户名密码策略与端口 ${MYSQL_PORT}）"
else
  mysql -uroot -p"${MYSQL_ROOT_PASS}" >/dev/null 2>&1 <<SQL
CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH ${AUTH_PLUGIN} BY '${MYSQL_REPL_PASS}';
ALTER USER 'repl'@'%' IDENTIFIED WITH ${AUTH_PLUGIN} BY '${MYSQL_REPL_PASS}';
GRANT REPLICATION SLAVE, REPLICATION CLIENT, PROCESS ON *.* TO 'repl'@'%';
GRANT REPLICATION_SLAVE_ADMIN ON *.* TO 'repl'@'%';
GRANT ALL PRIVILEGES ON db_repl_test.* TO 'repl'@'%';
FLUSH PRIVILEGES;
SQL
  mysql -h 127.0.0.1 -P "${MYSQL_PORT}" -urepl -p"${MYSQL_REPL_PASS}" --get-server-public-key \
    -N -s -e "SELECT 1" >/dev/null 2>&1 || die "repl@'%' 本机 TCP 登录校验失败（请检查用户名密码策略与端口 ${MYSQL_PORT}）"
fi
log_ok "repl@'%' 账号创建并本机验证通过"

# ---------- 5. 保存集群元数据与密钥 ----------
log_info "步骤 4/5：保存集群元数据与密钥..."
install -d -m 0755 "${CONF_DIR}"
CE_TMP="${CLUSTER_ENV_FILE}.tmp.$$"
{
  printf 'MYSQL_CLUSTER_NODES=%s\n' "${MYSQL_CLUSTER_NODES}"
  printf 'MYSQL_NODE_NAME=%s\n' "${NODE_NAME}"
  printf 'MYSQL_NODE_IP=%s\n' "${NODE_IP}"
  printf 'MYSQL_NODE_ROLE=%s\n' "${NODE_ROLE}"
  printf 'MYSQL_SERVER_ID=%s\n' "${SERVER_ID}"
  printf 'MYSQL_PORT=%s\n' "${MYSQL_PORT}"
  printf 'MYSQL_MASTER_NAME=%s\n' "${CLUSTER_NAMES[0]}"
  printf 'MYSQL_MASTER_IP=%s\n' "${CLUSTER_IPS[0]}"
  printf 'MYSQL_MAJOR=%s\n' "${MYSQL_VERSION%.*}"
  printf 'MYSQL_SERVER_VERSION=%s\n' "${MYSQL_VER_SHORT:-unknown}"
  printf 'MYSQL_SERVICE=%s\n' "${SVC_NAME}"
  printf 'MYSQL_CONFIG=%s\n' "${CNF_DST}"
  printf 'MYSQL_LOG_ERROR=%s\n' "${MYSQL_LOG_ERROR}"
} > "${CE_TMP}"
chown root:root "${CE_TMP}"; chmod 0640 "${CE_TMP}"
mv -f "${CE_TMP}" "${CLUSTER_ENV_FILE}"

SE_TMP="${SECRET_ENV_FILE}.tmp.$$"
{
  printf '# MySQL 集群密钥（仅 root 可读，勿泄露）\n'
  printf 'MYSQL_ROOT_PASS=%s\n' "${MYSQL_ROOT_PASS}"
  printf 'MYSQL_REPL_PASS=%s\n' "${MYSQL_REPL_PASS}"
} > "${SE_TMP}"
chown root:root "${SE_TMP}"; chmod 0600 "${SE_TMP}"
mv -f "${SE_TMP}" "${SECRET_ENV_FILE}"

# ---------- 6. 完成提示 ----------
log_info "步骤 5/5：完成"
echo "=============================================================="
log_info "MySQL 集群节点安装完成：${NODE_NAME}（${NODE_IP}），角色：${NODE_ROLE}，server-id=${SERVER_ID}"
log_info "实例：${MYSQL_VER_OUT:-MySQL}（目标版本 ${MYSQL_VERSION}）；配置：${CNF_DST}；数据：/var/lib/mysql"
log_info "服务：${SVC_NAME}（systemctl status ${SVC_NAME}）"
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  log_info "复制/校验账号：repl@'%'（5.7 含 SUPER 权限，密码见 ${SECRET_ENV_FILE}；生产务必限制 3306 来源）"
else
  log_info "复制/校验账号：repl@'%'（密码见 ${SECRET_ENV_FILE}）"
fi
log_info "后续步骤："
log_info "  1) 在其余两台节点执行相同安装命令（MYSQL_CLUSTER_NODES、密码三台一致）；"
log_info "  2) 三台全部完成后，在任意一台执行建立复制：bash ${SCRIPT_DIR}/setup-replication.sh";
log_info "  3) 复制建立后执行验证：bash ${SCRIPT_DIR}/verify.sh"
log_warn "当前为主从异步复制（一主二从，手工/后续切换），不是自动故障转移集群；生产请评估半同步、MHA/InnoDB Cluster 与备份策略"
log_warn "3306 仅应用/节点内网放行；生产必须修改默认口令、限制来源、开启备份并定期演练主从切换"
echo "=============================================================="