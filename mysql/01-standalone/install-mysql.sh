#!/usr/bin/env bash
# =============================================================================
# MySQL 8.0 裸机单机安装脚本（CentOS/RHEL/Rocky/Alma 7/8/9 + Ubuntu 20.04/22.04）
# 流程：安装 MySQL 8.0 服务端 -> 备份并安装本目录 my.cnf -> 启动并设开机自启
#       -> CentOS 提取临时密码并尝试自动改密 -> mysqladmin ping 验证
# 用法：将本脚本与 my.cnf 放在同一目录，以 root 执行：bash install-mysql.sh
# =============================================================================
set -euo pipefail

# ------------------------- 密码变量（上线前必须修改） -------------------------
# 密码策略说明：CentOS 的 mysql80 社区版默认启用 validate_password 组件（MEDIUM 策略），
# 要求长度 >= 8 且同时包含大写字母、小写字母、数字、特殊字符。
# ChangeMe_123 不含特殊字符，不满足策略，仅作占位，必须修改。
MYSQL_ROOT_PASS="ChangeMe_123"

# ------------------------- 常量与工具函数 -------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CNF_SRC="${SCRIPT_DIR}/my.cnf"
BACKUP_SUFFIX="$(date +%Y%m%d%H%M%S)"

log()  { echo "[INFO] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[ERROR] $*"; exit 1; }

# mysql80 社区源 RPM：按 EL 大版本选择（链接均经 dev.mysql.com/get 短链验证可下载）
# 注意：官方 mysql80-community-release-el8-11.noarch.rpm 实测已返回 404，此处使用实测有效的 el8-9
RPM_EL7="https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm"
RPM_EL8="https://dev.mysql.com/get/mysql80-community-release-el8-9.noarch.rpm"
RPM_EL9="https://dev.mysql.com/get/mysql80-community-release-el9-5.noarch.rpm"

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

# ------------------------- 安装 MySQL 服务端（双分支） -------------------------
PKG_MGR=""    # yum / apt
SVC_NAME=""   # CentOS 服务名 mysqld，Ubuntu 服务名 mysql

case "${OS_ID}" in
  centos|rhel|rocky|almalinux)
    PKG_MGR="yum"
    SVC_NAME="mysqld"
    EL_VER="${OS_VERSION%%.*}"
    case "${EL_VER}" in
      7) REPO_RPM="${RPM_EL7}" ;;
      8) REPO_RPM="${RPM_EL8}" ;;
      9) REPO_RPM="${RPM_EL9}" ;;
      *) die "不支持的 EL 版本：${OS_VERSION}（仅支持 7/8/9）" ;;
    esac
    log "安装 mysql80 社区源 RPM：${REPO_RPM}"
    yum install -y "${REPO_RPM}" || die "社区源 RPM 安装失败，请检查外网连通性"
    if [ "${EL_VER}" = "8" ]; then
      # EL8 的 AppStream 仓库自带 mysql 模块，会屏蔽社区版 mysql-community-server，必须先禁用
      log "EL8：禁用 AppStream 内置 mysql 模块"
      yum module disable -y mysql || warn "禁用 mysql 模块失败（若系统无该模块可忽略）"
    fi
    log "安装 mysql-community-server（MySQL 8.0）"
    yum install -y mysql-community-server || die "mysql-community-server 安装失败"
    ;;
  ubuntu|debian)
    PKG_MGR="apt"
    SVC_NAME="mysql"
    # Ubuntu 20.04/22.04 官方仓库自带的 mysql-server 即为 MySQL 8.0，无需第三方源
    log "apt 安装 mysql-server（Ubuntu 20.04/22.04 官方源均为 MySQL 8.0）"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update || die "apt-get update 失败，请检查软件源配置"
    apt-get install -y mysql-server || die "mysql-server 安装失败"
    ;;
  *)
    die "不支持的操作系统：${OS_ID}（支持 CentOS/RHEL/Rocky/Alma 7-9 与 Ubuntu 20.04/22.04）"
    ;;
esac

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
log "MySQL 8.0 安装完成。常用信息："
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
