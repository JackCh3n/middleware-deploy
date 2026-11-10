#!/usr/bin/env bash
# =============================================================================
# Data Guard 故障接管脚本（failover：主库已宕，备库紧急升主接管）
# 在即将接管的备库机器上以 root 执行（默认备库 192.168.10.32 / orclstd）
# 用法：
#   ./failover.sh                 # orclstd（默认备库）接管升主
#   ./failover.sh orclstd [-y]    # 显式指定接管库；-y 跳过 yes 确认
#   ./failover.sh orclpri [-y]    # 角色已互换过时（orclpri 现为备库）的反向场景
# 与 switchover 的区别：switchover 双方在线、无损、可逆；failover 是主库不可用时的
# 单方面接管：SYNC 模式基本不丢数据，原主库恢复后必须闪回（FLASHBACK）或 RMAN 重建
# 才能重新加入 DG（见脚本末尾的后续步骤清单）。
# 也可由上级入口调用：../manage.sh dg failover [目标] [-y]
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
# -----------------------------------------------------------------------------

# ------------------------- 0. 参数解析 ---------------------------------------
FO_TARGET="${STD_DB_UNIQUE_NAME}"           # 接管目标（默认备库 orclstd）
ASSUME_YES=0
for arg in "$@"; do
  case "${arg}" in
    -y|--yes) ASSUME_YES=1 ;;
    "${PRI_DB_UNIQUE_NAME}"|"${STD_DB_UNIQUE_NAME}") FO_TARGET="${arg}" ;;
    *)
      echo "[ERROR] 无效参数：${arg}（用法：$0 [${PRI_DB_UNIQUE_NAME}|${STD_DB_UNIQUE_NAME}] [-y]）"
      exit 1
      ;;
  esac
done
# 接管目标是"当前备库"，其对端（当前主库）即故障一方
if [[ "${FO_TARGET}" == "${PRI_DB_UNIQUE_NAME}" ]]; then
  PEER_NAME="${STD_DB_UNIQUE_NAME}"; PEER_HOST="${STD_HOST}"; PEER_ALIAS="std"
  TARGET_HOST="${PRI_HOST}";          TARGET_ALIAS="pri"
else
  PEER_NAME="${PRI_DB_UNIQUE_NAME}"; PEER_HOST="${PRI_HOST}"; PEER_ALIAS="pri"
  TARGET_HOST="${STD_HOST}";          TARGET_ALIAS="std"
fi

echo "[INFO] =========================================================="
echo "[INFO] Data Guard FAILOVER 开始：${PEER_NAME}（${PEER_HOST}）已宕 -> ${FO_TARGET} 接管"
echo "[INFO] =========================================================="

if [[ ${EUID} -ne 0 ]]; then
  echo "[ERROR] 本脚本必须以 root 用户执行"
  exit 1
fi
if [[ ! -x "${ORA_HOME}/bin/dgmgrl" ]]; then
  echo "[ERROR] 未找到 ${ORA_HOME}/bin/dgmgrl，请先按 ../02-standalone 安装 19c 软件"
  exit 1
fi

# 以 oracle 用户执行本地 sqlplus / 连接管目标的 dgmgrl（写法与本目录其他脚本一致）
run_sql() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/sqlplus' -S / as sysdba"
}
run_dgmgrl() {
  su - oracle -c "env ORACLE_HOME='${ORA_HOME}' ORACLE_SID='${ORACLE_SID}' '${ORA_HOME}/bin/dgmgrl' -silent sys/${SYS_PASS}@${TARGET_ALIAS}"
}

# 带超时探测某 TNS 别名能否以 sysdba 登录（返回 0=可连通；timeout 缺失则直接执行）
probe_db() {
  local alias_name="$1"
  local runner=()
  if command -v timeout >/dev/null 2>&1; then runner=(timeout 30); fi
  ${runner[@]+"${runner[@]}"} su - oracle -c "env ORACLE_HOME='${ORA_HOME}' '${ORA_HOME}/bin/sqlplus' -S 'sys/${SYS_PASS}@${alias_name} as sysdba'" <<'SQLEOF' >/dev/null 2>&1
WHENEVER SQLERROR EXIT SQL.SQLCODE
SELECT 1 FROM dual;
EXIT;
SQLEOF
}

# 查询某 TNS 别名的 database_role
query_role() {
  local alias_name="$1"
  local runner=()
  if command -v timeout >/dev/null 2>&1; then runner=(timeout 30); fi
  ${runner[@]+"${runner[@]}"} su - oracle -c "env ORACLE_HOME='${ORA_HOME}' '${ORA_HOME}/bin/sqlplus' -S 'sys/${SYS_PASS}@${alias_name} as sysdba'" <<'SQLEOF' 2>/dev/null
SET HEADING OFF FEEDBACK OFF
SELECT database_role FROM v$database;
EXIT;
SQLEOF
}

# ------------------------- 1. 前置检查：原主库必须不可达 -----------------------
echo "[INFO] [1/5] 检查原主库 ${PEER_NAME}（${PEER_HOST}）是否不可达 ..."
if probe_db "${PEER_ALIAS}"; then
  echo "[ERROR] 原主库 ${PEER_NAME}（${PEER_HOST}）当前可以连通！"
  echo "        failover 仅用于主库故障（宕机/不可达）场景，主库在线时强行接管会造成脑裂/数据分叉。"
  echo "        请改用计划内切换：bash $(dirname "$0")/switchover-test.sh（或 ./manage.sh dg switchover）"
  exit 1
fi
echo "[INFO] 原主库 ${PEER_NAME} 不可达，符合 failover 前提（请同时确认是主库真故障而非网络隔离）"

# ------------------------- 2. 接管目标（本备库）状态检查 -----------------------
echo "[INFO] [2/5] 检查接管目标 ${FO_TARGET}（TNS 别名 ${TARGET_ALIAS}）状态 ..."
ROLE_NOW="$(query_role "${TARGET_ALIAS}" | grep -oE 'PRIMARY|PHYSICAL STANDBY|LOGICAL STANDBY|SNAPSHOT STANDBY' | head -1 || true)"
if [[ -z "${ROLE_NOW}" ]]; then
  echo "[ERROR] 无法连接/查询 ${FO_TARGET}（TNS 别名 ${TARGET_ALIAS}）"
  echo "        failover 需在接管备库所在机器（${TARGET_HOST}）上执行，且备库实例与监听正常"
  exit 1
fi
if [[ "${ROLE_NOW}" == "PRIMARY" ]]; then
  echo "[ERROR] ${FO_TARGET} 当前已是 PRIMARY，无需接管"
  exit 1
fi
echo "[INFO] ${FO_TARGET} 当前角色：${ROLE_NOW}（期望 PHYSICAL STANDBY）"
if [[ "${ROLE_NOW}" != "PHYSICAL STANDBY" ]]; then
  echo "[WARN] 目标不是物理备库（${ROLE_NOW}），请人工确认后再继续"
fi

# ------------------------- 3. 确认（破坏性动作） -------------------------------
if [[ ${ASSUME_YES} -ne 1 ]]; then
  read -r -p "[确认] FAILOVER 将使 ${FO_TARGET} 强制升为主库（可能丢失最后一段未同步日志，原主库恢复后需闪回/重建回接）。确认执行请输入 yes：" answer
  if [[ "${answer}" != "yes" ]]; then
    echo "[ERROR] 未输入 yes，已取消"
    exit 1
  fi
fi

# ------------------------- 4. 执行 FAILOVER -----------------------------------
echo "[INFO] [3/5] dgmgrl（连接 ${TARGET_ALIAS}）执行 FAILOVER TO ${FO_TARGET} ..."
run_dgmgrl <<DGMEOF
FAILOVER TO ${FO_TARGET};
EXIT;
DGMEOF

# ------------------------- 5. 验证 --------------------------------------------
echo "[INFO] [4/5] 验证 ${FO_TARGET} 已成为主库（SHOW CONFIGURATION）..."
SHOW_OUT="$(run_dgmgrl <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF
)"
echo "${SHOW_OUT}"
if ! echo "${SHOW_OUT}" | grep -qi "${FO_TARGET}.*primary"; then
  echo "[ERROR] SHOW CONFIGURATION 未见 ${FO_TARGET} 成为 Primary，请人工核查上方输出"
  exit 1
fi

echo "[INFO] [5/5] 本机角色复核 ..."
LOCAL_ROLE="$(run_sql <<'SQLEOF'
SET HEADING OFF FEEDBACK OFF
SELECT database_role || ' / ' || open_mode FROM v$database;
EXIT;
SQLEOF
)"
echo "[INFO] 本机当前角色：${LOCAL_ROLE}"
if ! echo "${LOCAL_ROLE}" | grep -q "PRIMARY"; then
  echo "[WARN] 本机角色不是 PRIMARY（若本机不是接管库所在机器属正常，否则请人工检查）"
fi

echo "[INFO] =========================================================="
echo "[INFO] FAILOVER 完成：${FO_TARGET}（${TARGET_HOST}）已接管成为新主库（读写）"
echo "[INFO] =========================================================="
echo "[INFO] 重要后续步骤清单（务必逐项处理）："
echo "[INFO]  1) 立即全备新主库：在 oracle 方案目录执行 ./manage.sh dg backup /u01/backup"
echo "[INFO]     然后运行生成的 backup-命令.sh（接管后的第一次全备非常重要）"
echo "[INFO]  2) 应用连接切换：把业务数据源/JDBC 全部指向新主库"
echo "[INFO]     jdbc:oracle:thin:@//${TARGET_HOST}:1521/${ORACLE_SID}"
echo "[INFO]  3) 归档传输参数检查/重设：新主库 log_archive_dest_2 已预配指向对端（原主库），"
echo "[INFO]     查询：SELECT status, destination FROM v\$archive_dest WHERE dest_id=2;"
echo "[INFO]     原主库回接前该目的地显示 ERROR/不可用属正常；同时确认 fal_server 指向对端别名"
echo "[INFO]  4) 原主库 ${PEER_NAME}（${PEER_HOST}）恢复后【不能直接加入】DG，二选一："
echo "[INFO]     a. 若原主库开过 FLASHBACK（其 v\$database.flashback_on='YES'，推荐）："
echo "[INFO]        dgmgrl sys/${SYS_PASS}@${TARGET_ALIAS} 登录后执行：REINSTATE DATABASE ${PEER_NAME};"
echo "[INFO]        成功后原主库自动转为备库并开始应用日志（分钟级完成）"
echo "[INFO]     b. 若未开 FLASHBACK：必须 RMAN 重建为备库——参照 $(dirname "$0")/create-standby.sh："
echo "[INFO]        在原主库机器清理旧实例后重跑 create-standby.sh，其核心命令为："
echo "[INFO]        DUPLICATE TARGET DATABASE FOR STANDBY FROM ACTIVE DATABASE DORECOVER NOFILENAMECHECK;"
echo "[INFO]  5) 保护模式检查：FAILOVER 后 broker 可能降级/告警（如 MaxProtection 无法维持），"
echo "[INFO]     原主库回接后执行 SHOW CONFIGURATION 确认恢复 SUCCESS 与原保护模式"
echo "[INFO]  6) 数据丢失评估（ASYNC 传输时必做）：对比接管前后归档序号"
echo "[INFO]     SELECT max(sequence#) FROM v\$archived_log; 并与应用侧最后提交记录核对"
echo "[INFO]  7) 建议尽快安排一次计划内切换演练（./manage.sh dg switchover）验证配置仍可逆"
echo "[INFO] =========================================================="
