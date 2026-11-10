#!/usr/bin/env bash
# =============================================================================
# Data Guard 计划内切换演练（switchover，无损、可来回切）
# 在任意一台 DG 机器上以 root 执行（需 tnsnames 已配 pri）
# 前提：enable-dg-broker.sh 已在两台机执行完成，show configuration 状态为 SUCCESS
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
PRI_HOST="192.168.10.31"
STD_HOST="192.168.10.32"
ORACLE_SID="orcl"
SYS_PASS="ChangeMe_123"                     # SYS 密码（必须修改）
ORA_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
# -----------------------------------------------------------------------------

echo "[INFO] =========================================================="
echo "[INFO] Data Guard switchover 演练开始：orclpri -> orclstd"
echo "[INFO] =========================================================="

if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi
if [[ ! -x "${ORA_HOME}/bin/dgmgrl" ]]; then
  echo "[ERROR] 未找到 ${ORA_HOME}/bin/dgmgrl，请先按 ../02-standalone 安装 19c 软件"
  exit 1
fi

# 以 oracle 用户执行 dgmgrl（连接当前主库 TNS 别名 pri）
run_dgmgrl() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/dgmgrl' -silent sys/${SYS_PASS}@pri"
}

# ------------------------- 1. 切换前状态 -------------------------------------
echo "[INFO] [1/3] 切换前配置状态（确认 SUCCESS 再继续）..."
run_dgmgrl <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF

# ------------------------- 2. 执行 switchover -------------------------------
echo "[INFO] [2/3] 执行 SWITCHOVER TO orclstd（约 2-5 分钟，期间短暂停止应用日志）..."
run_dgmgrl <<'DGMEOF'
SWITCHOVER TO orclstd;
EXIT;
DGMEOF

# ------------------------- 3. 切换后状态 -------------------------------------
echo "[INFO] [3/3] 切换后配置状态 ..."
run_dgmgrl <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF

echo "[INFO] =========================================================="
echo "[INFO] switchover 完成：主备角色已互换"
echo "[INFO]   新主库：orclstd（${STD_HOST}，读写）"
echo "[INFO]   新备库：orclpri（${PRI_HOST}，只读+应用日志）"
echo "[INFO] 应用切换须知：DG 切换后服务按 db_unique_name 注册，业务连接串应使用随"
echo "[INFO]   主库角色漂移的服务名（RAC 环境用 SCAN+服务名，单机可由 broker 管理角色"
echo "[INFO]   服务），若数据源写死固定 IP，切换后需把应用数据源指向新主库 ${STD_HOST}。"
echo "[INFO] 验证（两台分别执行）："
echo "[INFO]   su - oracle 后 sqlplus / as sysdba"
echo "[INFO]   SQL> select database_role,open_mode from v\$database;"
echo "[INFO]       新主库期望 PRIMARY / READ WRITE；新备库期望 PHYSICAL STANDBY / READ ONLY WITH APPLY"
echo "[INFO] 切回演练：再次执行本脚本前先把其中 SWITCHOVER 目标改为 orclpri"
echo "[INFO] =========================================================="
