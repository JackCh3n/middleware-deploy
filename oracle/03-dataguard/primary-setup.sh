#!/usr/bin/env bash
# =============================================================================
# Data Guard 主库初始化脚本（在 primary 机器上以 root 执行）
# 功能：TNS 检查 -> FORCE LOGGING -> 归档模式检查 -> DG 参数 ->
#       创建 standby 日志组 5/6/7/8 -> 参数校验
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
PRI_HOST="192.168.10.31"                    # 主库 IP（本机）
STD_HOST="192.168.10.32"                    # 备库 IP
ORACLE_SID="orcl"                           # 数据库名（主备一致）
PRI_DB_UNIQUE_NAME="orclpri"                # 本机 db_unique_name
STD_DB_UNIQUE_NAME="orclstd"                # 对端 db_unique_name
SYS_PASS="ChangeMe_123"                     # SYS 密码（必须修改，主备一致）
ORA_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
ORA_TNS="${ORA_HOME}/network/admin/tnsnames.ora"
# -----------------------------------------------------------------------------

echo "[INFO] =========================================================="
echo "[INFO] Data Guard 主库初始化开始（${PRI_HOST} / ${PRI_DB_UNIQUE_NAME}）"
echo "[INFO] =========================================================="

if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi
if [[ ! -d "${ORA_HOME}" ]]; then
  echo "[ERROR] 未找到 ORACLE_HOME=${ORA_HOME}，请先按 ../02-standalone 完成安装"
  exit 1
fi

# 以 oracle 用户执行本地 sqlplus（环境变量内联传入 su -c）
run_sql() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba"
}

# ------------------------- 1. TNS 检查 ---------------------------------------
echo "[INFO] [1/6] 检查 tnsnames.ora 中的 pri/std 条目 ..."
for alias_name in PRI STD; do
  if ! grep -Eq "^[[:space:]]*${alias_name}[[:space:]]*=" "${ORA_TNS}" 2>/dev/null; then
    echo "[ERROR] ${ORA_TNS} 缺少 ${alias_name} 条目，请先在两台机的 tnsnames.ora 中追加："
    cat <<EOF
PRI =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = ${PRI_HOST})(PORT = 1521))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = ${ORACLE_SID}))
  )

STD =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = TCP)(HOST = ${STD_HOST})(PORT = 1521))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = ${ORACLE_SID}))
  )
EOF
    exit 1
  fi
done
echo "[INFO] pri/std 条目均已配置"

# ------------------------- 2. FORCE LOGGING ----------------------------------
echo "[INFO] [2/6] 检查并启用 FORCE LOGGING ..."
FORCE_RAW="$(run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET HEADING OFF FEEDBACK OFF
SELECT force_logging FROM v$database;
EXIT;
SQLEOF
)"
FORCE_LOG="$(echo "${FORCE_RAW}" | grep -oiE '\b(YES|NO)\b' | head -1 | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
if [[ "${FORCE_LOG}" == "YES" ]]; then
  echo "[INFO] 已是 FORCE LOGGING，跳过"
else
  echo "[INFO] 当前 FORCE_LOGGING=${FORCE_LOG:-未知}，执行 ALTER DATABASE FORCE LOGGING ..."
  run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE FORCE LOGGING;
EXIT;
SQLEOF
fi

# ------------------------- 3. 归档模式检查 -----------------------------------
echo "[INFO] [3/6] 检查归档模式 ..."
MODE_RAW="$(run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET HEADING OFF FEEDBACK OFF
SELECT log_mode FROM v$database;
EXIT;
SQLEOF
)"
LOG_MODE="$(echo "${MODE_RAW}" | grep -oiE '(NO)?ARCHIVELOG' | head -1 | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
if [[ "${LOG_MODE}" != "ARCHIVELOG" ]]; then
  echo "[ERROR] 数据库当前为 ${LOG_MODE:-未知}，非归档模式无法做 Data Guard。"
  echo "        请在维护窗口以 sysdba 执行以下命令切换归档模式后，重跑本脚本："
  cat <<'EOF'
        sqlplus / as sysdba
          SHUTDOWN IMMEDIATE;
          STARTUP MOUNT;
          ALTER DATABASE ARCHIVELOG;
          ALTER DATABASE OPEN;
EOF
  exit 1
fi
echo "[INFO] 已是 ARCHIVELOG 模式"

# ------------------------- 4. 配置 DG 参数 -----------------------------------
echo "[INFO] [4/6] 配置 Data Guard 参数 ..."
run_sql <<SQLEOF
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM SET log_archive_config='DG_CONFIG=(${PRI_DB_UNIQUE_NAME},${STD_DB_UNIQUE_NAME})';
ALTER SYSTEM SET log_archive_dest_2='SERVICE=std LGWR SYNC AFFIRM VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=${STD_DB_UNIQUE_NAME}' SCOPE=BOTH;
ALTER SYSTEM SET fal_server=std;
ALTER SYSTEM SET standby_file_management=AUTO;
EXIT;
SQLEOF
echo "[INFO] DG 参数配置完成"

# ------------------------- 5. 创建 standby 日志组 5/6/7/8 --------------------
echo "[INFO] [5/6] 创建 standby 日志组 5/6/7/8（大小自动与 online log 一致，已存在则跳过）..."
run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
  v_size_mb NUMBER;
  v_exists  NUMBER;
BEGIN
  SELECT ROUND(MAX(bytes)/1024/1024) INTO v_size_mb FROM v$log;
  DBMS_OUTPUT.PUT_LINE('online log 单组大小: ' || v_size_mb || 'M');
  FOR i IN 5..8 LOOP
    SELECT COUNT(*) INTO v_exists FROM v$standby_log WHERE group# = i;
    IF v_exists = 0 THEN
      EXECUTE IMMEDIATE 'ALTER DATABASE ADD STANDBY LOGFILE GROUP ' || i ||
                        ' SIZE ' || v_size_mb || 'M';
      DBMS_OUTPUT.PUT_LINE('已创建 standby 日志组 ' || i);
    ELSE
      DBMS_OUTPUT.PUT_LINE('standby 日志组 ' || i || ' 已存在，跳过');
    END IF;
  END LOOP;
END;
/
SET HEADING ON FEEDBACK OFF
SELECT group#, bytes/1024/1024 AS size_mb, status FROM v$standby_log ORDER BY group#;
EXIT;
SQLEOF

# ------------------------- 6. 校验与下一步 -----------------------------------
echo "[INFO] [6/6] 校验参数生效 ..."
run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
COL name FORMAT A28
COL value FORMAT A64 WRAP
SELECT name, value FROM v$parameter
 WHERE name IN ('log_archive_config','log_archive_dest_2','fal_server','standby_file_management');
SELECT force_logging, log_mode FROM v$database;
EXIT;
SQLEOF

echo "[INFO] =========================================================="
echo "[INFO] 主库初始化完成！下一步："
echo "[INFO]   1) 把本目录 4 个脚本拷到备库（${STD_HOST}）"
echo "[INFO]   2) 在备库以 root 执行 create-standby.sh 构建物理备库"
echo "[INFO] =========================================================="
