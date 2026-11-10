#!/usr/bin/env bash
# =============================================================================
# Data Guard 备库构建脚本（在 standby 机器上以 root 执行）
# 功能：前置检查 -> 拷贝密码文件 -> 生成 initstd.ora -> NOMOUNT ->
#       RMAN DUPLICATE FROM ACTIVE DATABASE -> 只读打开 + 实时应用 -> 自启服务
# 前提：主库已执行 primary-setup.sh；备机已按 02-standalone 装好 19c 软件
#       （SOFTWARE_ONLY=1，无需建库）
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
PRI_HOST="192.168.10.31"                    # 主库 IP
STD_HOST="192.168.10.32"                    # 备库 IP（本机）
ORACLE_SID="orcl"                           # 数据库名（主备一致）
PRI_DB_UNIQUE_NAME="orclpri"
STD_DB_UNIQUE_NAME="orclstd"
SYS_PASS="ChangeMe_123"                     # SYS 密码（必须修改，与主库一致）
ORA_BASE="/u01/app"
ORA_HOME="${ORA_BASE}/oracle/product/19.0.0/dbhome_1"
ORA_DBS="${ORA_HOME}/dbs"
ORA_TNS="${ORA_HOME}/network/admin/tnsnames.ora"
ORA_STD_CTL_DIR="${ORA_BASE}/oracle/oradata/STD"   # 备库控制文件专用目录
# -----------------------------------------------------------------------------

echo "[INFO] =========================================================="
echo "[INFO] Data Guard 备库构建开始（${STD_HOST} / ${STD_DB_UNIQUE_NAME}）"
echo "[INFO] =========================================================="

if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi

# ------------------------- 1. 前置检查 ---------------------------------------
echo "[INFO] [1/7] 前置检查 ..."
if [[ ! -d "${ORA_HOME}" ]]; then
  echo "[ERROR] 未找到 ORACLE_HOME=${ORA_HOME}，请先按 ../02-standalone 安装 19c 软件"
  exit 1
fi
for alias_name in PRI STD; do
  if ! grep -Eq "^[[:space:]]*${alias_name}[[:space:]]*=" "${ORA_TNS}" 2>/dev/null; then
    echo "[ERROR] ${ORA_TNS} 缺少 ${alias_name} 条目（模板见 README.md 前置条件清单），补齐后重跑"
    exit 1
  fi
done
# 确认能解析并连到主库监听
if ! su - oracle -c "env ORACLE_HOME='${ORA_HOME}' '${ORA_HOME}/bin/tnsping' pri" >/dev/null 2>&1; then
  echo "[ERROR] tnsping pri 失败：请检查 tnsnames.ora 的 PRI 条目、主库监听(1521)与防火墙"
  exit 1
fi
echo "[INFO] ORACLE_HOME / TNS(pri,std) / tnsping pri 均正常"

# ------------------------- 2. 拷贝主库密码文件 -------------------------------
echo "[INFO] [2/7] 准备密码文件 orapw${ORACLE_SID}（主备必须一致）..."
if [[ ! -f "${ORA_DBS}/orapw${ORACLE_SID}" ]]; then
  echo "[INFO] 尝试从主库自动 scp（需要本机 root 可免密/输密登录主库）..."
  if ! scp "root@${PRI_HOST}:${ORA_DBS}/orapw${ORACLE_SID}" "${ORA_DBS}/orapw${ORACLE_SID}.incoming"; then
    echo "[ERROR] 自动 scp 失败，请手动拷贝后重跑本脚本："
    echo "        在主库 ${PRI_HOST} 执行：scp ${ORA_DBS}/orapw${ORACLE_SID} root@${STD_HOST}:${ORA_DBS}/"
    rm -f "${ORA_DBS}/orapw${ORACLE_SID}.incoming"
    exit 1
  fi
  mv "${ORA_DBS}/orapw${ORACLE_SID}.incoming" "${ORA_DBS}/orapw${ORACLE_SID}"
fi
chown oracle:oinstall "${ORA_DBS}/orapw${ORACLE_SID}"
chmod 640 "${ORA_DBS}/orapw${ORACLE_SID}"
echo "[INFO] 密码文件就绪：${ORA_DBS}/orapw${ORACLE_SID}"

# ------------------------- 3. 生成备库参数文件与目录 -------------------------
echo "[INFO] [3/7] 生成备库参数文件 ${ORA_DBS}/initstd.ora ..."
# 备库目录：控制文件专用目录 + 与主库同路径的数据文件目录（DUPLICATE NOFILENAMECHECK 直接落盘）
mkdir -p "${ORA_STD_CTL_DIR}" "${ORA_BASE}/oracle/oradata/ORCL" "${ORA_BASE}/oracle/fast_recovery_area"
chown -R oracle:oinstall "${ORA_BASE}/oracle"

cat > "${ORA_DBS}/initstd.ora" <<EOF
# ============ 备库（物理 standby）参数文件，由 create-standby.sh 生成 ============
*.db_name='${ORACLE_SID}'
*.db_unique_name='${STD_DB_UNIQUE_NAME}'
# 控制文件指向备库专用目录（与主库路径解耦）
*.control_files=('${ORA_STD_CTL_DIR}/control01.ctl','${ORA_STD_CTL_DIR}/control02.ctl')
*.log_archive_config='DG_CONFIG=(${PRI_DB_UNIQUE_NAME},${STD_DB_UNIQUE_NAME})'
*.log_archive_dest_1='LOCATION=USE_DB_RECOVERY_FILE_DEST VALID_FOR=(ALL_LOGFILES,ALL_ROLES) DB_UNIQUE_NAME=${STD_DB_UNIQUE_NAME}'
# 角色互换（备变主）后日志传输目的地，提前预配
*.log_archive_dest_2='SERVICE=pri LGWR SYNC AFFIRM VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=${PRI_DB_UNIQUE_NAME}'
*.fal_server='pri'
*.standby_file_management='AUTO'
# 内存参数：与主库保持一致。主库 dbca 采用 memoryPercentage 40，
# 可在主库执行 show parameter sga_target / pga_aggregate_target 查询后按需调整下面两行
*.sga_target=2G
*.pga_aggregate_target=1G
*.db_recovery_file_dest='${ORA_BASE}/oracle/fast_recovery_area'
*.db_recovery_file_dest_size=20G
EOF
chown oracle:oinstall "${ORA_DBS}/initstd.ora"
echo "[INFO] initstd.ora 已生成"

# ------------------------- 4. 启动备库实例到 NOMOUNT -------------------------
echo "[INFO] [4/7] 以 initstd.ora 启动实例到 NOMOUNT ..."
su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba" <<SQLEOF
WHENEVER SQLERROR CONTINUE
SHUTDOWN ABORT;
WHENEVER SQLERROR EXIT SQL.SQLCODE
STARTUP NOMOUNT PFILE='${ORA_DBS}/initstd.ora';
SET HEADING OFF FEEDBACK OFF
SELECT status FROM v\$instance;
EXIT;
SQLEOF
echo "[INFO] 备库实例已 NOMOUNT（status 应为 STARTED）"

# ------------------------- 5. RMAN DUPLICATE 构建备库 ------------------------
echo "[INFO] [5/7] RMAN DUPLICATE 从活动主库构建物理备库（时间较长，请耐心等待）..."
su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/rman' TARGET sys/${SYS_PASS}@pri AUXILIARY /" <<'RMANEOF'
RUN {
  ALLOCATE CHANNEL pri_ch1 DEVICE TYPE DISK;
  ALLOCATE CHANNEL pri_ch2 DEVICE TYPE DISK;
  ALLOCATE AUXILIARY CHANNEL std_ch1 DEVICE TYPE DISK;
  ALLOCATE AUXILIARY CHANNEL std_ch2 DEVICE TYPE DISK;
  DUPLICATE TARGET DATABASE FOR STANDBY
    FROM ACTIVE DATABASE
    DORECOVER
    NOFILENAMECHECK;
}
EXIT;
RMANEOF
echo "[INFO] 物理备库数据复制完成"

# ------------------------- 6. 只读打开并启动实时应用 -------------------------
echo "[INFO] [6/7] 备库只读打开并启动实时应用（MRP）..."
su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba" <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE OPEN READ ONLY;
ALTER DATABASE RECOVER MANAGED STANDBY DATABASE DISCONNECT FROM SESSION;
SET HEADING OFF FEEDBACK OFF
SELECT database_role || ' / ' || open_mode FROM v$database;
EXIT;
SQLEOF

# ------------------------- 7. 配置备库开机自启 -------------------------------
echo "[INFO] [7/7] 配置备库开机自启（READ ONLY + 实时应用）..."
# 02-standalone 的 oracle.service 会尝试 READ WRITE 打开，不适用于备库，先禁用
systemctl disable oracle.service >/dev/null 2>&1 || true
# 备库统一使用 initstd.ora：删除可能存在的旧 spfile，并把默认 pfile 名软链过去
rm -f "${ORA_DBS}/spfile${ORACLE_SID}.ora" "${ORA_DBS}/spfile.ora"
ln -sf "${ORA_DBS}/initstd.ora" "${ORA_DBS}/init${ORACLE_SID}.ora"
grep -q "^${ORACLE_SID}:" /etc/oratab 2>/dev/null || echo "${ORACLE_SID}:${ORA_HOME}:N" >> /etc/oratab

# 生成备库专用 systemd 服务（启动顺序：监听 -> mount -> 只读打开 -> 启动 MRP）
cat > /etc/systemd/system/oracle-standby.service <<'SVCEOF'
[Unit]
Description=Oracle Data Guard 物理备库 orcl（READ ONLY + 实时应用）
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=ORACLE_BASE=/u01/app/oracle
Environment=ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1
Environment=ORACLE_SID=orcl
ExecStart=/bin/su - oracle -c "export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1; export ORACLE_SID=orcl; /u01/app/oracle/product/19.0.0/dbhome_1/bin/lsnrctl start && printf 'startup mount;\nalter database open read only;\nalter database recover managed standby database disconnect from session;\n' | /u01/app/oracle/product/19.0.0/dbhome_1/bin/sqlplus -S / as sysdba"
ExecStop=/bin/su - oracle -c "export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1; export ORACLE_SID=orcl; printf 'shutdown immediate;\n' | /u01/app/oracle/product/19.0.0/dbhome_1/bin/sqlplus -S / as sysdba; /u01/app/oracle/product/19.0.0/dbhome_1/bin/lsnrctl stop"
TimeoutStartSec=600
TimeoutStopSec=600

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable oracle-standby.service
echo "[INFO] 已启用 oracle-standby.service（重启后自动只读打开并应用日志）"

echo "[INFO] =========================================================="
echo "[INFO] 备库构建完成！验证 SQL（su - oracle 后 sqlplus / as sysdba）："
echo "[INFO]   SQL> select open_mode,database_role from v\$database;"
echo "[INFO]       期望：READ ONLY WITH APPLY / PHYSICAL STANDBY"
echo "[INFO]   SQL> select max(sequence#) from v\$archived_log;"
echo "[INFO]       主备两台分别执行，数值应一致（或差 1-2 以内）"
echo "[INFO]   SQL> select * from v\$archive_gap;   -- 期望无归档缺口"
echo "[INFO]   触发一次日志切换对比：主库执行 alter system switch logfile; 后再查"
echo "[INFO] 下一步：两台机分别执行 enable-dg-broker.sh std / enable-dg-broker.sh pri"
echo "[INFO] =========================================================="
