#!/usr/bin/env bash
# =============================================================================
# 启用 Data Guard Broker（两台机分别以 root 执行，参数区分角色）
# 用法：
#   enable-dg-broker.sh std   # 在备库机器执行：仅设置 dg_broker_start=true
#   enable-dg-broker.sh pri   # 在主库机器执行：设参数 + 创建并启用 DG 配置
# 建议顺序：先备库(std) 后主库(pri)
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
PRI_HOST="192.168.10.31"
STD_HOST="192.168.10.32"
ORACLE_SID="orcl"
PRI_DB_UNIQUE_NAME="orclpri"
STD_DB_UNIQUE_NAME="orclstd"
SYS_PASS="ChangeMe_123"                     # SYS 密码（必须修改，主备一致）
ORA_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"
BROKER_CFG_NAME="dg_config"                 # broker 配置名
# -----------------------------------------------------------------------------

ROLE="${1:-}"
usage() {
  echo "用法: $0 pri|std"
  echo "  pri = 在主库机器(${PRI_HOST})执行：设 dg_broker_start 并创建/启用 DG 配置"
  echo "  std = 在备库机器(${STD_HOST})执行：仅设 dg_broker_start"
  exit 1
}
if [[ -z "${ROLE}" ]]; then
  usage
fi
if [[ "${ROLE}" != "pri" && "${ROLE}" != "std" ]]; then
  echo "[ERROR] 无效参数：${ROLE}"
  usage
fi

if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi
if [[ ! -x "${ORA_HOME}/bin/dgmgrl" ]]; then
  echo "[ERROR] 未找到 ${ORA_HOME}/bin/dgmgrl，请先按 ../02-standalone 安装 19c 软件"
  exit 1
fi

echo "[INFO] =========================================================="
echo "[INFO] 启用 Data Guard Broker（本机角色参数：${ROLE}）"
echo "[INFO] =========================================================="

# 以 oracle 用户执行本地 sqlplus（环境变量内联传入 su -c）
run_sql() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba"
}

# 以 oracle 用户执行 dgmgrl（连接主库 TNS 别名 pri）
run_dgmgrl() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/dgmgrl' -silent sys/${SYS_PASS}@pri"
}

# ------------------------- 1. 本机启动 broker --------------------------------
echo "[INFO] [1/3] 本机设置 dg_broker_start=true ..."
run_sql <<'SQLEOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM SET dg_broker_start=true;
SHOW PARAMETER dg_broker_start
EXIT;
SQLEOF

# 备库只做参数设置，创建配置必须在主库执行
if [[ "${ROLE}" == "std" ]]; then
  echo "[INFO] 备库 broker 参数已设置。请再到主库（${PRI_HOST}）执行：$0 pri"
  exit 0
fi

# ------------------------- 2. 创建并启用 DG 配置 -----------------------------
echo "[INFO] [2/3] 通过 dgmgrl 创建并启用 DG 配置 ..."
run_dgmgrl <<DGMEOF
CREATE CONFIGURATION ${BROKER_CFG_NAME} AS PRIMARY DATABASE IS ${PRI_DB_UNIQUE_NAME} CONNECT IDENTIFIER IS pri;
ADD DATABASE ${STD_DB_UNIQUE_NAME} AS CONNECT IDENTIFIER IS std MAINTAINED AS PHYSICAL;
ENABLE CONFIGURATION;
EXIT;
DGMEOF
echo "[INFO] broker 配置已创建并启用（若提示配置已存在，可忽略本步，直接看下面状态）"

# ------------------------- 3. 查看配置状态 -----------------------------------
echo "[INFO] [3/3] 当前 DG 配置状态（Status 为 SUCCESS 即正常）..."
run_dgmgrl <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF

echo "[INFO] =========================================================="
echo "[INFO] DG broker 启用完成！"
echo "[INFO]   日常查看：dgmgrl sys/${SYS_PASS}@pri \"show configuration\""
echo "[INFO]   下一步：执行 switchover-test.sh 进行计划内切换演练"
echo "[INFO] =========================================================="
