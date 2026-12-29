#!/usr/bin/env bash
# =============================================================================
# MySQL 裸机单机安装脚本
#   - 默认主路径（MYSQL_VERSION=8.4.13；EL8/EL9、Kylin V10 默认 el/8、Ubuntu 22.04/24.04 x86_64）：
#     安装 MySQL 8.4 LTS 服务端（8.4.13）
#   - 兼容分支：
#     * MYSQL_VERSION=5.7.44：MySQL 5.7 最终版（2023-10-31 EOL），仅 EL7 x86_64 官方 YUM 源支持
#       （mysql57-community-release-el7-11 + mysql-community-server-5.7.44）；其他系统请使用
#       Docker 形态（mysql:5.7.44）或按 README 手工部署 Generic 包
#     * EL7/Ubuntu 20.04 默认（未指定 5.7.44 时）：保留 MySQL 8.0 源/发行版包（8.0 已 EOL）
# 流程：安装 MySQL 服务端 -> 备份并安装本目录 my.cnf（5.7 自动改写 expire_logs_days）
#       -> 启动并设开机自启 -> CentOS 提取临时密码并尝试自动改密 -> mysqladmin ping 验证
# 官方下载页：https://dev.mysql.com/downloads/mysql/ ；官方源页面：
#   YUM https://dev.mysql.com/downloads/repo/yum/ ；APT https://dev.mysql.com/downloads/repo/apt/
# 官方 Linux Generic 包：
#   8.4.13（glibc 2.28+）：
#     x86_64 https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz
#     aarch64 https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz
#   5.7.44（glibc 2.12+，仅 x86_64；无 aarch64 通用包）：
#     https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz
# 用法：将本脚本与 my.cnf 放在同一目录，以 root 执行：
#   bash install-mysql.sh                    # 默认 8.4.13（EL7/Ubuntu 20.04 自动走 8.0 兼容分支）
#   MYSQL_VERSION=5.7.44 bash install-mysql.sh   # 5.7.44 兼容分支（仅 EL7 x86_64）
# =============================================================================
set -euo pipefail

# ------------------------- 版本与密码变量（上线前必须修改） -------------------------
# 目标版本：8.4.13（默认，8.4 LTS）| 5.7.44（5.7 兼容分支，已 EOL）
MYSQL_VERSION_EXPLICIT=0
[ -n "${MYSQL_VERSION:-}" ] && MYSQL_VERSION_EXPLICIT=1
MYSQL_VERSION="${MYSQL_VERSION:-8.4.13}"
# 密码策略说明：CentOS/RHEL 的 MySQL 社区版默认启用 validate_password 组件（MEDIUM 策略），
# 要求长度 >= 8 且同时包含大写字母、小写字母、数字、特殊字符。
# ChangeMe_123 不含特殊字符，不满足策略，仅作占位，必须修改（5.7 默认未启用 validate_password，
# 仍建议直接使用强密码）。
MYSQL_ROOT_PASS="ChangeMe_123"
MYSQL_EL_REPO_MAJOR="${MYSQL_EL_REPO_MAJOR:-8}"   # Kylin V10 使用的 MySQL 官方 EL 仓库主版本（7/8/9，默认 el8）

# ------------------------- 常量与工具函数 -------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CNF_SRC="${SCRIPT_DIR}/my.cnf"
BACKUP_SUFFIX="$(date +%Y%m%d%H%M%S)"

log()  { echo "[INFO] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[ERROR] $*"; exit 1; }

# 版本归一化：8.4.13（默认）/ 5.7.44（5.7 兼容分支，已 EOL）
case "${MYSQL_VERSION}" in
  8.4|8.4.13) MYSQL_VERSION="8.4.13" ;;
  5.7|5.7.44) MYSQL_VERSION="5.7.44" ;;
  *) die "不支持的 MYSQL_VERSION：${MYSQL_VERSION}（仅支持 8.4.13 默认 / 5.7.44 兼容分支）" ;;
esac
# 未显式指定版本时，若本机已安装 5.7.x，自动沿用 5.7.44 兼容分支（避免重跑脚本误装/误改配置为 8.x）
if [ "${MYSQL_VERSION_EXPLICIT}" -eq 0 ] && command -v mysqld >/dev/null 2>&1; then
  EXISTING_MYSQLD_VER="$(mysqld --version 2>/dev/null || true)"
  case "${EXISTING_MYSQLD_VER}" in
    *5.7.*)
      MYSQL_VERSION="5.7.44"
      warn "检测到已安装 MySQL 5.7（${EXISTING_MYSQLD_VER}），自动沿用 5.7.44 兼容分支"
      ;;
  esac
fi

# MySQL 8.4 LTS 社区源 RPM（EL8/EL9 官方仓库当前版本 8.4.13）
RPM84_EL8="https://dev.mysql.com/get/mysql84-community-release-el8-3.noarch.rpm"
RPM84_EL9="https://dev.mysql.com/get/mysql84-community-release-el9-4.noarch.rpm"
# MySQL 8.0（已 EOL，仅 EL7 兼容分支使用；8.4.11 起官方已移除 EL7 支持）
RPM80_EL7="https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm"
# MySQL 5.7（已 EOL；官方 YUM 仓库仅 EL7 x86_64，5.7 最终版 5.7.44）
RPM57_EL7="https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm"
MYSQL57_VER="5.7.44"
# Ubuntu 22.04/24.04 使用 MySQL 官方 APT 源的 mysql-8.4-lts 组件（Ubuntu 20.04 源中无 8.4）
MYSQL_APT_KEY="https://repo.mysql.com/RPM-GPG-KEY-mysql-2025"
MYSQL_APT_BASE="https://repo.mysql.com/apt/ubuntu"
MYSQL_SERIES=""    # 本次实际安装系列，用于日志与总结（8.4 LTS / 8.0 或 5.7.44 兼容分支）

# ------------------------- 前置检查 -------------------------
[ "$(id -u)" -eq 0 ] || die "请以 root 用户执行本脚本"
[ -f "${CNF_SRC}" ] || die "未找到同目录配置文件 ${CNF_SRC}，请将本脚本与 my.cnf 放在同一目录"

if [ ! -f /etc/os-release ]; then
  die "无法识别操作系统（缺少 /etc/os-release），请手工安装"
fi
. /etc/os-release
OS_ID="${ID:-}"
OS_VERSION="${VERSION_ID:-}"
log "检测到操作系统：${OS_ID} ${OS_VERSION}"
log "目标 MySQL 版本：${MYSQL_VERSION}"
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  warn "MySQL 5.7 已于 2023-10-31 EOL，5.7.44 为 5.7 最终版，仅用于存量系统兼容；建议规划迁移到 8.4 LTS"
fi

# ------------------------- 安装 MySQL 服务端（双分支） -------------------------
PKG_MGR=""    # yum / apt
SVC_NAME=""   # CentOS 服务名 mysqld，Ubuntu 服务名 mysql

case "${OS_ID}" in
  centos|rhel|rocky|almalinux|ol)
    PKG_MGR="yum"
    SVC_NAME="mysqld"
    EL_VER="${OS_VERSION%%.*}"
    case "${EL_VER}" in
      7)
        if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
          [ "$(uname -m)" = "x86_64" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 x86_64（当前架构：$(uname -m)）；ARM64 请使用 Docker 形态（mysql:5.7.44）"
          REPO_RPM="${RPM57_EL7}"
          MYSQL_SERIES="5.7.44（5.7 兼容分支，已 EOL）"
        else
          # MySQL 8.4.11 起官方不再支持 EL7（8.4 在 EL7 仓库止步 8.4.10），
          # 因此 EL7 明确走 mysql80 兼容分支（8.0.46，已 EOL），避免装到无后续安全更新的冻结版本
          REPO_RPM="${RPM80_EL7}"
          MYSQL_SERIES="8.0（EL7 兼容分支，已 EOL）"
          warn "EL7 不在 MySQL 8.4 LTS 官方支持范围（8.4.11 起移除 EL7），改用 mysql80 兼容源安装 8.0.46（2026-04-30 已 EOL）；建议升级到 EL8/EL9 后迁移至 8.4 LTS"
        fi
        ;;
      8|9)
        if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
          die "MySQL 5.7.44 官方 YUM 源仅支持 EL7 x86_64（无 EL${EL_VER} 仓库）；请改用 Docker 形态（mysql:5.7.44）或按 01-standalone/README.md 手工部署官方 Generic 包"
        fi
        if [ "${EL_VER}" = "8" ]; then REPO_RPM="${RPM84_EL8}"; else REPO_RPM="${RPM84_EL9}"; fi
        MYSQL_SERIES="8.4 LTS"
        ;;
      *) die "不支持的 EL 版本：${OS_VERSION}（仅支持 7/8/9）" ;;
    esac
    ;;
  kylin)
    # 银河麒麟 V10（yum/RPM 体系）；默认使用 MySQL 8.4 官方 el/8 仓库（x86_64/aarch64 均有）
    PKG_MGR="yum"
    SVC_NAME="mysqld"
    KYLIN_MAJOR="${OS_VERSION#[Vv]}"
    KYLIN_MAJOR="${KYLIN_MAJOR%%[!0-9]*}"
    [ "${KYLIN_MAJOR}" = "10" ] || die "仅支持银河麒麟 Kylin V10，当前版本：${OS_VERSION:-未知}"
    EL_VER="${MYSQL_EL_REPO_MAJOR}"
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      [ "${EL_VER}" = "7" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 EL7 仓库；Kylin V10 如需尝试请显式设置 MYSQL_EL_REPO_MAJOR=7（不保证兼容），否则请改用 Docker 形态 mysql:5.7.44"
      [ "$(uname -m)" = "x86_64" ] || die "MySQL 5.7.44 官方 YUM 源仅提供 x86_64（当前架构：$(uname -m)）；请改用 Docker 形态 mysql:5.7.44"
      REPO_RPM="${RPM57_EL7}"
      MYSQL_SERIES="5.7.44（5.7 兼容分支，已 EOL）"
    else
      case "${EL_VER}" in
        7) REPO_RPM="${RPM80_EL7}"; MYSQL_SERIES="8.0（EL7 兼容分支，已 EOL）" ;;
        8) REPO_RPM="${RPM84_EL8}"; MYSQL_SERIES="8.4 LTS" ;;
        9) REPO_RPM="${RPM84_EL9}"; MYSQL_SERIES="8.4 LTS" ;;
        *) die "MYSQL_EL_REPO_MAJOR 仅支持 7/8/9，当前：${EL_VER}" ;;
      esac
    fi
    ;;
  ubuntu|debian)
    PKG_MGR="apt"
    SVC_NAME="mysql"
    CODENAME="${VERSION_CODENAME:-}"
    if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
      die "MySQL 5.7.44 官方 APT 仓库仅 bionic 且止步 5.7.42，不提供 5.7.44；请改用 Docker 形态（mysql:5.7.44）或按 01-standalone/README.md 手工部署官方 Generic 包（x86_64）"
    fi
    case "${CODENAME}" in
      jammy|noble)
        if [ "${OS_ID}" = "ubuntu" ] && { [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; }; then
          die "MySQL 官方 APT 仓库当前未提供 mysql-8.4-lts arm64 包（binary-arm64 不存在）；Ubuntu ARM64 请使用官方通用包 mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz 手动部署（需 glibc 2.28+），或改用 EL8/EL9 aarch64 官方 YUM 源；详见 01-standalone/README.md"
        fi
        MYSQL_SERIES="8.4 LTS"
        log "添加 MySQL 8.4 LTS 官方 APT 源（${MYSQL_APT_BASE}/ ${CODENAME} mysql-8.4-lts）..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update || die "apt-get update 失败，请检查软件源配置"
        apt-get install -y curl gnupg ca-certificates || die "安装 APT 源依赖（curl/gnupg/ca-certificates）失败"
        install -d -m 0755 /etc/apt/keyrings
        rm -f /etc/apt/keyrings/mysql.gpg
        curl -fsSL "${MYSQL_APT_KEY}" | gpg --dearmor -o /etc/apt/keyrings/mysql.gpg \
          || die "导入 MySQL 官方 GPG 公钥失败"
        chmod 0644 /etc/apt/keyrings/mysql.gpg
        echo "deb [signed-by=/etc/apt/keyrings/mysql.gpg] ${MYSQL_APT_BASE}/ ${CODENAME} mysql-8.4-lts" \
          > /etc/apt/sources.list.d/mysql84.list
        apt-get update || die "apt-get update（MySQL 8.4 源）失败，请检查网络与 GPG 公钥"
        log "apt 安装 mysql-community-server（MySQL 8.4 LTS）"
        apt-get install -y mysql-community-server || die "mysql-community-server 安装失败"
        ;;
      focal)
        MYSQL_SERIES="8.0（Ubuntu 20.04 兼容分支，已 EOL）"
        warn "Ubuntu 20.04(focal) 官方源不提供 mysql-8.4-lts（仅 mysql-8.0），保留发行版 mysql-server 8.0 兼容分支（已 EOL）；建议升级到 Ubuntu 22.04/24.04 后使用 8.4 LTS"
        log "apt 安装 mysql-server（Ubuntu 20.04 发行版自带 MySQL 8.0）"
        export DEBIAN_FRONTEND=noninteractive
        apt-get update || die "apt-get update 失败，请检查软件源配置"
        apt-get install -y mysql-server || die "mysql-server 安装失败"
        ;;
      *)
        die "不支持的 Ubuntu 代号：${CODENAME:-未知}（支持 22.04 jammy / 24.04 noble；20.04 focal 走 8.0 兼容分支）"
        ;;
    esac
    ;;
  *)
    die "不支持的操作系统：${OS_ID}（支持 CentOS/RHEL/Rocky/Alma/OL 7-9、Kylin V10 与 Ubuntu 20.04/22.04/24.04 x86_64）"
    ;;
esac

# 安装社区源 RPM 并安装服务端（yum 分支；kylin/centos 共用逻辑）
if [ "${PKG_MGR}" = "yum" ]; then
  if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
    # 已安装服务端版本校验：禁止从 8.x 原地降级到 5.7.44
    if rpm -q mysql-community-server >/dev/null 2>&1; then
      INSTALLED_VER="$(rpm -q --qf '%{VERSION}' mysql-community-server 2>/dev/null || true)"
      case "${INSTALLED_VER}" in
        5.7.*) log "检测到已安装 mysql-community-server ${INSTALLED_VER}，继续执行配置" ;;
        *) die "检测到已安装 mysql-community-server ${INSTALLED_VER}，不支持原地降级/切换到 5.7.44；请先备份数据并使用干净主机，或继续使用 8.x 方案" ;;
      esac
    fi
    # 清理其他版本社区源 RPM，避免 /etc/yum.repos.d/mysql-community.repo 文件冲突
    yum remove -y mysql80-community-release mysql84-community-release >/dev/null 2>&1 || true
    log "安装 mysql57 社区源 RPM：${REPO_RPM}"
    yum install -y "${REPO_RPM}" || die "mysql57 社区源 RPM 安装失败，请检查外网连通性"
    log "安装 mysql-community-server-${MYSQL57_VER}（MySQL ${MYSQL_SERIES}）"
    yum install -y "mysql-community-server-${MYSQL57_VER}" || die "mysql-community-server-${MYSQL57_VER} 安装失败（请确认 mysql57 仓库可用）"
    INSTALLED_VER="$(rpm -q --qf '%{VERSION}' mysql-community-server 2>/dev/null || true)"
    [ "${INSTALLED_VER}" = "${MYSQL57_VER}" ] \
      || die "MySQL ${MYSQL57_VER} 安装校验失败（当前：${INSTALLED_VER:-未安装}）"
  else
    if [ "${EL_VER}" = "7" ]; then
      log "安装 mysql80 社区源 RPM：${REPO_RPM}"
    else
      log "安装 mysql84 社区源 RPM：${REPO_RPM}"
    fi
    yum install -y "${REPO_RPM}" || die "社区源 RPM 安装失败，请检查外网连通性"
    if [ "${EL_VER}" = "8" ]; then
      # EL8 的 AppStream 仓库自带 mysql 模块，会屏蔽社区版 mysql-community-server，必须先禁用
      log "EL8：禁用 AppStream 内置 mysql 模块"
      yum module disable -y mysql || warn "禁用 mysql 模块失败（若系统无该模块可忽略）"
    fi
    log "安装 mysql-community-server（MySQL ${MYSQL_SERIES}）"
    yum install -y mysql-community-server || die "mysql-community-server 安装失败"
  fi
fi

# ------------------------- 安装生产配置 my.cnf -------------------------
# CentOS/RHEL：MySQL 默认读取 /etc/my.cnf；
# Ubuntu：默认读取 /etc/mysql/my.cnf 的 include 链（/etc/mysql/mysql.conf.d/），
#         直接写 /etc/my.cnf 不会生效，故落到 mysql.conf.d 并用 zz- 前缀保证最后加载、覆盖默认值。
AUTO_CHANGED=0
if [ "${PKG_MGR}" = "yum" ]; then
  CNF_DST="/etc/my.cnf"
else
  CNF_DST="/etc/mysql/mysql.conf.d/zz-middleware.cnf"
  mkdir -p /etc/mysql/mysql.conf.d
fi
if [ -f "${CNF_DST}" ]; then
  cp -a "${CNF_DST}" "${CNF_DST}.bak.${BACKUP_SUFFIX}"
  log "已备份原配置到 ${CNF_DST}.bak.${BACKUP_SUFFIX}"
fi
cp -f "${CNF_SRC}" "${CNF_DST}"
if [ "${PKG_MGR}" = "apt" ]; then
  # Ubuntu 默认 socket 在 /var/run/mysqld/mysqld.sock，改写以保持与本机客户端一致
  sed -i 's|^socket[[:space:]]*=.*|socket                          = /var/run/mysqld/mysqld.sock|' "${CNF_DST}"
fi
if [ "${MYSQL_VERSION}" = "${MYSQL57_VER}" ]; then
  # 5.7 不识别 binlog_expire_logs_seconds（8.0+ 参数），改用 expire_logs_days（天）
  sed -i 's|^binlog_expire_logs_seconds[[:space:]]*=.*|expire_logs_days                = 7|' "${CNF_DST}"
  grep -q '^expire_logs_days' "${CNF_DST}" || die "5.7 配置改写失败（未找到 expire_logs_days）"
  log "已按 MySQL 5.7 兼容格式改写配置：binlog_expire_logs_seconds -> expire_logs_days = 7"
fi
chmod 644 "${CNF_DST}"
log "已安装生产配置到 ${CNF_DST}"

# ------------------------- 启动并设置开机自启 -------------------------
# CentOS 服务名为 mysqld，Ubuntu 服务名为 mysql，前面已按分支赋值
log "启动服务 ${SVC_NAME} 并设置开机自启"
systemctl enable --now "${SVC_NAME}" || die "服务启动失败，请执行 systemctl status ${SVC_NAME} 排查"

# ------------------------- 等待服务就绪 -------------------------
READY=0
for i in $(seq 1 30); do
  if mysqladmin ping >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 2
done
[ "${READY}" -eq 1 ] || die "服务在 60 秒内未就绪，请执行 journalctl -u ${SVC_NAME} -e 排查"
log "服务已就绪"

# ------------------------- root 密码处理 -------------------------
if [ "${PKG_MGR}" = "yum" ]; then
  # CentOS 社区版首次启动会在 /var/log/mysqld.log 生成 root@localhost 临时密码
  TEMP_PASS=""
  for i in $(seq 1 15); do
    TEMP_PASS="$(grep 'temporary password' /var/log/mysqld.log 2>/dev/null | tail -n 1 | awk '{print $NF}' || true)"
    [ -n "${TEMP_PASS}" ] && break
    sleep 2
  done
  if [ -z "${TEMP_PASS}" ]; then
    warn "未能在 /var/log/mysqld.log 中找到临时密码，请手工执行：grep 'temporary password' /var/log/mysqld.log"
  else
    echo "--------------------------------------------------------------"
    echo "[INFO] root@localhost 临时密码：${TEMP_PASS}"
    echo "--------------------------------------------------------------"
    # 尝试用临时密码自动修改 root 密码（--connect-expired-password 允许在密码过期状态下执行 ALTER USER）
    # 密码策略：长度 >= 8，且同时包含大写字母、小写字母、数字、特殊字符
    if mysql -uroot -p"${TEMP_PASS}" --connect-expired-password \
         -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}';" >/dev/null 2>&1; then
      log "root 密码已自动修改为脚本顶部 MYSQL_ROOT_PASS 变量的值"
      AUTO_CHANGED=1
    else
      warn "自动改密失败（新密码可能不满足 validate_password 策略），请手工执行以下命令完成改密："
      echo "    mysql -uroot -p'${TEMP_PASS}' --connect-expired-password"
      echo "    ALTER USER 'root'@'localhost' IDENTIFIED BY '新密码';"
      echo "    密码策略：长度 >= 8，且同时包含大写字母、小写字母、数字、特殊字符各至少 1 个"
    fi
  fi
else
  # Ubuntu 的 root@localhost 默认使用 auth_socket 插件（仅本机 root 免密登录）
  # MySQL APT 源包在 DEBIAN_FRONTEND=noninteractive 下 debconf 密码留空，同样回落为 socket 认证
  log "Ubuntu 默认 root@localhost 使用 auth_socket（本机 root 免密登录 mysql 即可）"
  if mysql -e "ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '${MYSQL_ROOT_PASS}';" >/dev/null 2>&1; then
    log "root 密码已切换为密码认证（值为脚本顶部 MYSQL_ROOT_PASS 变量），远程/工具连接请使用该密码"
    AUTO_CHANGED=1
  else
    warn "root 切换密码认证失败（密码可能不满足策略），可保持 auth_socket 用 sudo mysql 登录，"
    warn "或手工执行：ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '新密码';"
  fi
fi

# ------------------------- 最终验证 -------------------------
if [ "${AUTO_CHANGED}" -eq 1 ]; then
  mysqladmin -uroot -p"${MYSQL_ROOT_PASS}" ping >/dev/null 2>&1 \
    || die "mysqladmin ping 验证失败，请检查密码与服务状态"
else
  mysqladmin ping >/dev/null 2>&1 \
    || die "mysqladmin ping 验证失败，请检查服务状态"
fi
log "mysqladmin ping 验证通过（mysqld is alive）"

# ------------------------- 安装完成提示 -------------------------
echo "=============================================================="
log "MySQL ${MYSQL_SERIES} 安装完成。常用信息："
echo "  配置文件：${CNF_DST}"
echo "  服务管理：systemctl {status|restart} ${SVC_NAME}"
if [ "${AUTO_CHANGED}" -eq 1 ]; then
  echo "  连接命令：mysql -uroot -p'你的密码'"
else
  echo "  连接命令：按上方提示完成改密后 mysql -uroot -p'你的密码'（Ubuntu 可 sudo mysql）"
fi
echo "  慢查询日志：默认写入 datadir（/var/lib/mysql/，文件名 <主机名>-slow.log）"
echo "  防火墙放行（按需）：CentOS 执行 firewall-cmd --permanent --add-service=mysql && firewall-cmd --reload"
echo "                    Ubuntu 执行 ufw allow 3306/tcp"
echo "=============================================================="
