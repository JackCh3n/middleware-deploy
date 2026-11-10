#!/usr/bin/env bash
# =============================================================================
# Oracle Database 19c EE 裸机静默安装脚本
# 适用平台：RHEL / OEL / CentOS 7/8/9 x86_64（其他平台一律退出）
# 流程：preinstall 依赖 -> oracle 用户与组 -> 目录 -> 解压安装包 ->
#       runInstaller 静默安装 -> orainstRoot.sh/root.sh -> dbca 静默建库 ->
#       listener.ora/tnsnames.ora + 启动监听 -> oracle.service 开机自启
# 用法（root 执行）：
#   bash install-oracle-19c.sh                     # 完整安装（软件+建库+监听+自启）
#   SOFTWARE_ONLY=1 bash install-oracle-19c.sh      # 仅安装软件不建库（Data Guard 备库机器用）
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
ORA_BASE="/u01/app"                                    # Oracle 根目录
ORA_HOME="${ORA_BASE}/oracle/product/19.0.0/dbhome_1"  # ORACLE_HOME
ORA_INV="${ORA_BASE}/oraInventory"                     # oraInventory 目录
ORA_DATA="${ORA_BASE}/oracle/oradata"                  # 数据文件目录
ORA_FRA="${ORA_BASE}/oracle/fast_recovery_area"        # 快速恢复区（归档日志）
DB_NAME="orcl"                                         # 数据库名 / 实例名
SYS_PASS="ChangeMe_123"                                # SYS/SYSTEM 密码（必须修改！）
ZIP_FILE="/tmp/LINUX.X64_193000_db_home.zip"           # 19c 安装包路径（需自行下载）
SOFTWARE_ONLY="${SOFTWARE_ONLY:-0}"                    # 1=仅装软件不建库（DG 备库场景）
# -----------------------------------------------------------------------------

echo "[INFO] =========================================================="
echo "[INFO] Oracle Database 19c 静默安装开始"
echo "[INFO] =========================================================="

# ----------------------------- 0. 前置检查 -----------------------------------
if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi

if [[ ! -f /etc/os-release ]]; then
  echo "[ERROR] 未找到 /etc/os-release，无法识别操作系统"
  exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_MAJOR="${VERSION_ID%%.*}"
echo "[INFO] 操作系统：${OS_ID} ${OS_MAJOR} ($(uname -m))"

case "${OS_ID}" in
  rhel|centos|ol|oraclelinux)
    ;;
  *)
    echo "[ERROR] 仅支持 RHEL/OEL/CentOS 7/8/9，当前发行版为 ${OS_ID}，退出"
    exit 1
    ;;
esac
case "${OS_MAJOR}" in
  7|8|9)
    ;;
  *)
    echo "[ERROR] 仅支持 RHEL/OEL/CentOS 7/8/9，当前大版本为 ${OS_MAJOR}，退出"
    exit 1
    ;;
esac
if [[ "$(uname -m)" != "x86_64" ]]; then
  echo "[ERROR] 仅支持 x86_64 架构，当前为 $(uname -m)，退出"
  exit 1
fi

if [[ ! -f "${ZIP_FILE}" ]]; then
  echo "[ERROR] 未找到 19c 安装包：${ZIP_FILE}"
  echo "        请使用 Oracle 账号（免费注册）从以下地址下载（约 2.9GB），"
  echo "        放到 ${ZIP_FILE} 后重新执行本脚本："
  echo "        https://www.oracle.com/database/technologies/oracle19c-linux-downloads.html"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RSP_SRC="${SCRIPT_DIR}/db_install.rsp"
SVC_SRC="${SCRIPT_DIR}/oracle.service"
if [[ ! -f "${RSP_SRC}" ]]; then
  echo "[ERROR] 未找到响应文件 ${RSP_SRC}，请保证 db_install.rsp 与本脚本同目录"
  exit 1
fi
if [[ ! -f "${SVC_SRC}" ]]; then
  echo "[ERROR] 未找到服务文件 ${SVC_SRC}，请保证 oracle.service 与本脚本同目录"
  exit 1
fi

# ------------------------- 1. 安装 preinstall 依赖包 -------------------------
echo "[INFO] [1/9] 安装 oracle-database-preinstall-19c ..."
if rpm -q oracle-database-preinstall-19c >/dev/null 2>&1; then
  echo "[INFO] oracle-database-preinstall-19c 已安装，跳过"
else
  # OL（Oracle Linux）系统自带 oraclelinux 仓库可直接 yum 安装；
  # RHEL/CentOS 默认源没有该包，失败后从 yum.oracle.com 直接安装 rpm
  if ! yum -y install oracle-database-preinstall-19c; then
    echo "[WARN] 本地 yum 源无 preinstall 包，改为从 yum.oracle.com 直接安装"
    case "${OS_MAJOR}" in
      7) PREINSTALL_URL="https://yum.oracle.com/repo/oracle/linux/OL7/latest/x86_64/getPackage/oracle-database-preinstall-19c-1.0-3.el7.x86_64.rpm" ;;
      8) PREINSTALL_URL="https://yum.oracle.com/repo/oracle/linux/OL8/latest/x86_64/getPackage/oracle-database-preinstall-19c-1.0-2.el8.x86_64.rpm" ;;
      9) PREINSTALL_URL="https://yum.oracle.com/repo/oracle/linux/OL9/latest/x86_64/getPackage/oracle-database-preinstall-19c-1.0-2.el9.x86_64.rpm" ;;
    esac
    yum -y install "${PREINSTALL_URL}" || {
      echo "[ERROR] preinstall 安装失败：OL 系统可直接 yum（oraclelinux 仓库自带）；"
      echo "        RHEL/CentOS 请到 yum.oracle.com 手工下载对应版本的 preinstall rpm 安装后重跑"
      exit 1
    }
  fi
fi

# ------------------------- 2. 创建组与 oracle 用户 ----------------------------
echo "[INFO] [2/9] 创建 oinstall/dba/oper 等组与 oracle 用户（已存在则跳过）..."
for grp in oinstall dba oper backupdba dgdba kmdba racdba; do
  if ! getent group "${grp}" >/dev/null 2>&1; then
    groupadd "${grp}"
    echo "[INFO] 创建组 ${grp}"
  fi
done
if id oracle >/dev/null 2>&1; then
  echo "[INFO] oracle 用户已存在（preinstall 通常已创建），跳过"
else
  useradd -g oinstall -G dba,oper,backupdba,dgdba,kmdba,racdba -m -d /home/oracle -s /bin/bash oracle
  echo "[INFO] 创建用户 oracle"
fi
# 设置 oracle 操作系统用户密码，便于日常 su - oracle 运维（生产建议与 SYS_PASS 不同）
echo "oracle:${SYS_PASS}" | chpasswd
echo "[INFO] 已设置 oracle 系统用户密码（与脚本 SYS_PASS 相同，生产请单独修改）"

# ------------------------- 3. 创建目录并授权 ---------------------------------
echo "[INFO] [3/9] 创建安装/数据目录并授权 ..."
mkdir -p "${ORA_BASE}" "${ORA_INV}" "${ORA_HOME}" "${ORA_DATA}" "${ORA_FRA}"
chown -R oracle:oinstall "${ORA_BASE}" "${ORA_INV}"
chmod -R 775 "${ORA_BASE}"

# 为 oracle 用户追加环境变量（幂等：已追加过则跳过）
ORACLE_PROFILE="/home/oracle/.bash_profile"
if ! grep -q "install-oracle-19c.sh" "${ORACLE_PROFILE}" 2>/dev/null; then
  cat >> "${ORACLE_PROFILE}" <<EOF

# ---- 以下由 install-oracle-19c.sh 追加 ----
export ORACLE_BASE=${ORA_BASE}/oracle
export ORACLE_HOME=${ORA_HOME}
export ORACLE_SID=${DB_NAME}
export PATH=\$ORACLE_HOME/bin:\$PATH
export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
EOF
  chown oracle:oinstall "${ORACLE_PROFILE}"
fi

# ------------------------- 4. 解压安装包 -------------------------------------
echo "[INFO] [4/9] 解压安装包到 ${ORA_HOME} ..."
command -v unzip >/dev/null 2>&1 || yum -y install unzip
chmod 644 "${ZIP_FILE}"   # 确保 oracle 用户可读
su - oracle -c "unzip -q -o '${ZIP_FILE}' -d '${ORA_HOME}'"
chown -R oracle:oinstall "${ORA_HOME}"

# ------------------------- 5. 生成安装响应文件 -------------------------------
echo "[INFO] [5/9] 生成 ${ORA_HOME}/db_install.rsp ..."
# 将同目录模板拷贝到 ORACLE_HOME，并按脚本顶部变量替换实际值
sed -e "s|^ORACLE_BASE=.*|ORACLE_BASE=${ORA_BASE}/oracle|" \
    -e "s|^ORACLE_HOME=.*|ORACLE_HOME=${ORA_HOME}|" \
    -e "s|^INVENTORY_LOCATION=.*|INVENTORY_LOCATION=${ORA_INV}|" \
    -e "s|^UNIX_GROUP_NAME=.*|UNIX_GROUP_NAME=oinstall|" \
    "${RSP_SRC}" > "${ORA_HOME}/db_install.rsp"
chown oracle:oinstall "${ORA_HOME}/db_install.rsp"
chmod 644 "${ORA_HOME}/db_install.rsp"

# ------------------------- 6. runInstaller 静默安装 --------------------------
echo "[INFO] [6/9] runInstaller 静默安装（约 10-30 分钟，请耐心等待）..."
su - oracle -c "cd '${ORA_HOME}' && env ORACLE_BASE='${ORA_BASE}/oracle' ORACLE_HOME='${ORA_HOME}' ./runInstaller -silent -force -waitforcompletion -responseFile '${ORA_HOME}/db_install.rsp'"

echo "[INFO] 软件安装完成，以 root 执行配置脚本 ..."
if [[ -f "${ORA_INV}/orainstRoot.sh" ]]; then
  "${ORA_INV}/orainstRoot.sh"
else
  echo "[ERROR] 未找到 ${ORA_INV}/orainstRoot.sh，请检查 oraInventory 目录"
  exit 1
fi
if [[ -f "${ORA_HOME}/root.sh" ]]; then
  # 管道送入一个空回车以接受 root.sh 的默认输入（若有提示）
  printf '\n' | "${ORA_HOME}/root.sh"
else
  echo "[ERROR] 未找到 ${ORA_HOME}/root.sh"
  exit 1
fi

# SOFTWARE_ONLY=1：DG 备库等场景只需要软件，不建库/不配监听/不装服务
if [[ "${SOFTWARE_ONLY}" == "1" ]]; then
  echo "[INFO] SOFTWARE_ONLY=1，跳过建库/监听/systemd 步骤（Data Guard 备库机器适用）"
  echo "[INFO] 19c 软件安装完成。"
  exit 0
fi

# ------------------------- 7. dbca 静默建库 ----------------------------------
echo "[INFO] [7/9] dbca 静默创建数据库 ${DB_NAME}（约 10-30 分钟）..."
su - oracle -c "env ORACLE_BASE='${ORA_BASE}/oracle' ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${DB_NAME}' '${ORA_HOME}/bin/dbca' -silent -createDatabase -templateName General_Purpose.dbc -gdbname ${DB_NAME} -sid ${DB_NAME} -responseFile NO_VALUE -characterSet AL32UTF8 -memoryPercentage 40 -emConfiguration NONE -sysPassword '${SYS_PASS}' -systemPassword '${SYS_PASS}' -sampleSchema true"

# ------------------------- 8. 配置监听与 TNS ---------------------------------
echo "[INFO] [8/9] 配置 listener.ora / tnsnames.ora 并启动监听 ..."
HOST_NAME="$(hostname)"
NET_ADMIN="${ORA_HOME}/network/admin"
mkdir -p "${NET_ADMIN}"

cat > "${NET_ADMIN}/listener.ora" <<EOF
# 由 install-oracle-19c.sh 生成：监听 1521，含 orcl 静态注册
LISTENER =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = TCP)(HOST = ${HOST_NAME})(PORT = 1521))
      (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC1521))
    )
  )

SID_LIST_LISTENER =
  (SID_LIST =
    (SID_DESC =
      (GLOBAL_DBNAME = ${DB_NAME})
      (ORACLE_HOME = ${ORA_HOME})
      (SID_NAME = ${DB_NAME})
    )
  )

ADR_BASE_LISTENER = ${ORA_BASE}/oracle
EOF

cat > "${NET_ADMIN}/tnsnames.ora" <<EOF
# 由 install-oracle-19c.sh 生成：本机 ORCL 连接描述符
${DB_NAME^^} =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = ${HOST_NAME})(PORT = 1521))
    (CONNECT_DATA =
      (SERVER = DEDICATED)
      (SERVICE_NAME = ${DB_NAME})
    )
  )
EOF

chown -R oracle:oinstall "${NET_ADMIN}"
chmod 644 "${NET_ADMIN}/listener.ora" "${NET_ADMIN}/tnsnames.ora"

su - oracle -c "env ORACLE_HOME='${ORA_HOME}' '${ORA_HOME}/bin/lsnrctl' start"

# 校验实例已打开
DB_STATUS="$(su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${DB_NAME}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba" <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET HEADING OFF FEEDBACK OFF
SELECT status FROM v$instance;
EXIT;
SQLEOF
)"
if echo "${DB_STATUS}" | grep -q "OPEN"; then
  echo "[INFO] 实例 ${DB_NAME} 状态 OPEN，数据库创建成功"
else
  echo "[ERROR] 实例未打开，sqlplus 输出：${DB_STATUS}"
  exit 1
fi

# ------------------------- 9. 安装 systemd 开机自启 --------------------------
echo "[INFO] [9/9] 安装 oracle.service 开机自启 ..."
cp "${SVC_SRC}" /etc/systemd/system/oracle.service
systemctl daemon-reload
systemctl enable oracle.service
echo "[INFO] 已安装并 enable oracle.service（数据库当前已运行，服务在下次开机时拉起）"

echo "[INFO] =========================================================="
echo "[INFO] Oracle Database 19c 安装全部完成！"
echo "[INFO] 验证命令："
echo "[INFO]   su - oracle"
echo "[INFO]   sqlplus / as sysdba"
echo "[INFO]   SQL> select instance_name,status from v\$instance;   -- 期望 ORCL / OPEN"
echo "[INFO]   SQL> select open_mode from v\$database;              -- 期望 READ WRITE"
echo "[INFO]   SQL> select banner from v\$version where rownum=1;  -- 期望 Oracle Database 19c ..."
echo "[INFO]   远程 JDBC 连接串：jdbc:oracle:thin:@//<本机IP>:1521/${DB_NAME}"
echo "[INFO]   服务管理：systemctl start|stop|status oracle"
echo "[INFO] =========================================================="
