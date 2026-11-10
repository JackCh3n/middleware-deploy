#!/usr/bin/env bash
# =============================================================================
# Oracle 一键运维统一入口 manage.sh
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   形态：docker（01-docker 23ai Free 容器）/ standalone（02-standalone 19c 单机）/
#         dg（03-dataguard 19c 主备高可用）
#   全局选项 -y：跳过破坏性动作（dg switchover / dg failover / docker upgrade）
#   的 yes 交互确认（供自动化脚本调用）
# 无参数或 help 打印中文用法矩阵。
# =============================================================================
set -euo pipefail

# ----------------------------- 可修改变量区 ---------------------------------
# 注意：密码与路径需与对应目录脚本保持一致（改一处请同步其余各处）
DOCKER_CONTAINER="oracle-free"                 # = 01-docker compose container_name
DOCKER_PDB="FREEPDB1"                          # gvenzl 镜像自带 PDB
DOCKER_SYS_PASS="ChangeMe_123"                 # = compose ORACLE_PASSWORD
DOCKER_APP_USER="appuser"                      # = compose APP_USER
DOCKER_APP_PASS="ChangeMe_123"                 # = compose APP_USER_PASSWORD
DOCKER_READY_TIMEOUT=600                       # 等待 DATABASE IS READY 的上限（秒）

SA_ORA_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"   # = 02-standalone ORA_HOME
SA_DB_NAME="orcl"                                       # = 02-standalone DB_NAME
SA_ZIP="/tmp/LINUX.X64_193000_db_home.zip"              # = install-oracle-19c.sh ZIP_FILE

DG_ORA_HOME="/u01/app/oracle/product/19.0.0/dbhome_1"   # = 03-dataguard ORA_HOME
DG_ORACLE_SID="orcl"
DG_PRI_HOST="192.168.10.31"
DG_STD_HOST="192.168.10.32"
DG_PRI_NAME="orclpri"
DG_STD_NAME="orclstd"
DG_SYS_PASS="ChangeMe_123"                     # = 03-dataguard 各脚本 SYS_PASS
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOCKER_DIR="${SCRIPT_DIR}/01-docker"
SA_DIR="${SCRIPT_DIR}/02-standalone"
DG_DIR="${SCRIPT_DIR}/03-dataguard"
COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"
ASSUME_YES=0

# ----------------------------- 输出与确认 ------------------------------------
info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[ERROR] $*"; exit 1; }

require_root() {
  if [[ ${EUID} -ne 0 ]]; then die "本动作需要 root 用户执行（内部需 su - oracle）"; fi
}

# 破坏性动作确认：指定 -y 跳过，否则必须交互输入 yes
confirm_destructive() {
  if [[ ${ASSUME_YES} -eq 1 ]]; then
    info "-y 已指定，跳过交互确认：$1"
    return 0
  fi
  local answer=""
  read -r -p "[确认] $1 —— 确认执行请输入 yes：" answer
  if [[ "${answer}" != "yes" ]]; then die "未输入 yes，操作已取消"; fi
}

# docker compose 子命令（固定在 01-docker 目录内执行）
docker_compose() {
  (cd "${DOCKER_DIR}" && docker compose "$@")
}

# 轮询容器日志直到出现 DATABASE IS READY TO USE（最长 DOCKER_READY_TIMEOUT 秒）
wait_docker_ready() {
  local waited=0 interval=10
  info "等待容器日志出现 DATABASE IS READY TO USE（最长 ${DOCKER_READY_TIMEOUT}s）..."
  while (( waited < DOCKER_READY_TIMEOUT )); do
    if docker logs "${DOCKER_CONTAINER}" 2>&1 | grep -q "DATABASE IS READY TO USE"; then
      return 0
    fi
    sleep "${interval}"
    waited=$((waited + interval))
    info "  ...已等待 ${waited}s"
  done
  return 1
}

usage() {
  cat <<'USAGE'
Oracle 一键运维 manage.sh —— 用法: ./manage.sh <形态> <动作> [参数] [-y]

形态:
  docker       01-docker 容器形态（Oracle 23ai Free，gvenzl 镜像）
  standalone   02-standalone 裸机单机形态（Oracle 19c EE 静默安装）
  dg           03-dataguard 主备高可用形态（Oracle 19c Data Guard）

动作矩阵:
  形态        动作                            说明
  ---------------------------------------------------------------------------
  docker     deploy                           docker compose up -d 并轮询等待就绪（最长600s）
  docker     status                           容器状态 + healthcheck + 连接提示
  docker     upgrade <新tag> [-y]             sed 替换镜像 tag 后 up -d（如 23-slim→23.6-slim）
  docker     backup [目录]                    输出 expdp/RMAN 备份命令；给目录则生成脚本
  standalone deploy                           检查 root/安装包后透传 install-oracle-19c.sh
  standalone status                           实例名/打开模式 + 监听状态摘要
  standalone upgrade                          打印 19c RU 补丁与大版本升级步骤（不执行）
  standalone backup [目录]                    输出 RMAN 全备命令模板
  dg         deploy [setup|standby|           三步部署向导；分步在本机直接执行对应脚本
                 broker pri|std]
  dg         status                           本库角色 + dgmgrl SHOW CONFIGURATION
  dg         switchover [目标] [-y]           计划内无损切换（默认切到 orclstd）
  dg         failover [目标] [-y]             主库宕机后故障接管（默认 orclstd 接管）
  dg         upgrade                          打印 DG 滚动升级路线（不执行）
  dg         backup [目录]                    输出 RMAN 全备模板（建议在备库执行）

全局选项:
  -y     跳过破坏性动作（dg switchover / dg failover / docker upgrade）的 yes 确认
  help   显示本帮助

典型示例:
  ./manage.sh docker deploy                    # 起容器并等就绪
  ./manage.sh dg status                        # 看 DG 主备角色与同步状态
  ./manage.sh dg switchover -y                 # 一键计划内切换（orclstd 升主）
  ./manage.sh dg switchover orclpri -y         # 切回原主库
  ./manage.sh dg failover -y                   # 主库宕机，备库紧急接管
  ./manage.sh docker upgrade 23.6-slim -y      # 容器镜像升级
  ./manage.sh dg backup /tmp/bk                # 生成可直接执行的备份脚本
USAGE
}

# =============================================================================
# docker 形态
# =============================================================================
cmd_docker_deploy() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
  info "==> docker deploy：启动 gvenzl/oracle-free 容器（01-docker）"
  docker_compose up -d
  wait_docker_ready || die "${DOCKER_READY_TIMEOUT}s 内未见 DATABASE IS READY TO USE，请人工跟踪：docker logs -f ${DOCKER_CONTAINER}"
  ok "docker deploy 完成：数据库已就绪"
  info "连接方式："
  info "  JDBC：            jdbc:oracle:thin:@//localhost:1521/${DOCKER_PDB}"
  info "  sqlplus（应用户）：sqlplus ${DOCKER_APP_USER}/${DOCKER_APP_PASS}@//localhost:1521/${DOCKER_PDB}"
  info "  EM Express：      https://localhost:5500/em"
  info "  容器内 DBA：      docker exec -it ${DOCKER_CONTAINER} sqlplus / as sysdba"
}

cmd_docker_status() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
  info "==> docker status"
  docker_compose ps
  local health
  health="$(docker inspect --format '{{.State.Health.Status}}' "${DOCKER_CONTAINER}" 2>/dev/null || true)"
  if [[ -n "${health}" ]]; then
    info "healthcheck 状态：${health}（healthy 为健康；starting 为启动中；unhealthy 为异常）"
  else
    warn "未获取到 healthcheck 状态（容器可能未创建，或所用镜像无 healthcheck）"
  fi
  if docker logs "${DOCKER_CONTAINER}" 2>&1 | grep -q "DATABASE IS READY TO USE"; then
    info "数据库日志：已出现 DATABASE IS READY TO USE（实例就绪）"
  else
    warn "日志尚未出现 DATABASE IS READY TO USE（可能仍在初始化，请 docker logs -f 跟踪）"
  fi
  info "连接提示：sqlplus ${DOCKER_APP_USER}/***@//localhost:1521/${DOCKER_PDB}；EM：https://localhost:5500/em"
  ok "docker status 输出完毕"
}

cmd_docker_upgrade() {
  local new_tag="${1:-}"
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令"
  if [[ ! -f "${COMPOSE_FILE}" ]]; then die "未找到 ${COMPOSE_FILE}"; fi
  local cur_tag
  cur_tag="$(grep -oE 'gvenzl/oracle-free:[^[:space:]]+' "${COMPOSE_FILE}" | head -1 | sed 's#^.*/##')"
  if [[ -z "${new_tag}" ]]; then
    info "当前镜像 tag：gvenzl/oracle-free:${cur_tag}"
    die "用法：./manage.sh docker upgrade <新tag> [-y]（示例：23.6-slim，可用 tag 见 https://hub.docker.com/r/gvenzl/oracle-free/tags）"
  fi
  info "==> docker upgrade：镜像 tag ${cur_tag} -> ${new_tag}"
  # 跨大版本提示：23ai Free 同大版本内数据卷兼容；跨大版本必须先做逻辑备份
  local cur_major="${cur_tag%%.*}" new_major="${new_tag%%.*}"
  if [[ "${cur_major}" != "${new_major}" ]]; then
    warn "跨大版本升级（${cur_major} -> ${new_major}）：数据卷不保证兼容！"
    warn "请先做逻辑备份（schema 按实际修改）后再升级："
    warn "  docker exec ${DOCKER_CONTAINER} expdp \"system/${DOCKER_SYS_PASS}@localhost/${DOCKER_PDB}\" schemas=${DOCKER_APP_USER} directory=DATA_PUMP_DIR dumpfile=pre_upgrade_%U.dmp logfile=pre_upgrade.log"
  else
    info "同大版本（${cur_major}.x）内升级：23ai Free 数据卷兼容，oracle-data 卷中的数据保留"
  fi
  confirm_destructive "将把 docker-compose.yml 的镜像 tag 改为 ${new_tag} 并 up -d 重建容器（原配置备份为 docker-compose.yml.bak）"
  sed -i.bak -E "s#(gvenzl/oracle-free:)[^[:space:]]*#\1${new_tag}#" "${COMPOSE_FILE}"
  info "docker-compose.yml 已更新（原文件备份：docker-compose.yml.bak）"
  docker_compose up -d
  wait_docker_ready || die "升级后 ${DOCKER_READY_TIMEOUT}s 内未就绪，请人工检查：docker logs -f ${DOCKER_CONTAINER}"
  # 版本确认方式 + 尝试直接执行
  info "版本确认方式（查看当前数据库完整版本号）："
  info "  echo 'select banner_full from v\$version;' | docker exec -i ${DOCKER_CONTAINER} sqlplus -S system/${DOCKER_SYS_PASS}@localhost/${DOCKER_PDB}"
  local banner
  if banner="$(echo 'select banner_full from v$version;' | docker exec -i "${DOCKER_CONTAINER}" sqlplus -S "system/${DOCKER_SYS_PASS}@localhost/${DOCKER_PDB}" 2>/dev/null)"; then
    echo "${banner}"
  else
    warn "自动查询版本失败（可能密码已修改），请按上面命令手工确认"
  fi
  ok "docker upgrade 完成：${cur_tag} -> ${new_tag}，数据库已就绪"
}

# =============================================================================
# standalone 形态
# =============================================================================
cmd_sa_deploy() {
  info "==> standalone deploy：19c 裸机静默安装（透传 install-oracle-19c.sh）"
  require_root
  if [[ ! -f "${SA_ZIP}" ]]; then
    die "未找到安装包 ${SA_ZIP}。请先用 Oracle 账号（免费注册）下载 LINUX.X64_193000_db_home.zip（约 2.9GB）放到 ${SA_ZIP} 后重试：https://www.oracle.com/database/technologies/oracle19c-linux-downloads.html"
  fi
  info "检测到安装包：${SA_ZIP}，开始透传执行 02-standalone/install-oracle-19c.sh（DG 备库机仅装软件请用：SOFTWARE_ONLY=1 ./manage.sh standalone deploy）"
  bash "${SA_DIR}/install-oracle-19c.sh" "$@"
  ok "standalone deploy 完成（JDBC 连接串：jdbc:oracle:thin:@//<本机IP>:1521/${SA_DB_NAME}）"
}

cmd_sa_status() {
  info "==> standalone status"
  require_root
  info "实例与数据库状态（期望 ${SA_DB_NAME^^}/OPEN、READ WRITE）："
  su - oracle -c "env ORACLE_HOME='${SA_ORA_HOME}' ORACLE_SID='${SA_DB_NAME}' '${SA_ORA_HOME}/bin/sqlplus' -S / as sysdba" <<'SQLEOF'
COL instance_name FORMAT A20
SELECT instance_name, status FROM v$instance;
SELECT open_mode FROM v$database;
EXIT;
SQLEOF
  info "监听状态摘要（lsnrctl status）："
  local lsnr
  lsnr="$(su - oracle -c "env ORACLE_HOME='${SA_ORA_HOME}' '${SA_ORA_HOME}/bin/lsnrctl' status" 2>&1 || true)"
  echo "${lsnr}" | grep -E "Listening on|Services Summary|Instance \"|Service \"" || echo "${lsnr}" | head -35
  if systemctl is-active --quiet oracle.service 2>/dev/null; then
    info "oracle.service：active（systemctl status oracle 查看详情）"
  else
    warn "oracle.service：非 active（DG 备库机应为 oracle-standby.service，或未安装自启服务）"
  fi
  ok "standalone status 输出完毕"
}

cmd_sa_upgrade() {
  info "==> standalone upgrade：19c RU 补丁与大版本升级操作步骤（仅输出步骤，不自动执行）"
  cat <<'STEPS'
============================== A. RU（Release Update）补丁升级 ==============================
前提下载（https://support.oracle.com，需 Oracle 支持账号）：
  1) 最新 OPatch 补丁 6880880 的 zip（如 p6880880_190000_Linux-x86-64.zip）
  2) 目标 RU 补丁 zip（如 p36199203_190000_Linux-x86-64.zip，编号以官方最新 RU 为准）
均放到 /tmp 后，按以下顺序以 root 执行（标注 oracle 处切 su - oracle）：

  步骤 0  先备份：./manage.sh standalone backup /tmp/bk 生成全备脚本并执行
  步骤 1  替换 OPatch 为最新（补丁 6880880）：解压覆盖 $ORACLE_HOME/OPatch 并回归属主
          unzip -q -o /tmp/p6880880_*.zip -d /u01/app/oracle/product/19.0.0/dbhome_1
          chown -R oracle:oinstall /u01/app/oracle/product/19.0.0/dbhome_1/OPatch
          su - oracle -c "$ORACLE_HOME/OPatch/opatch version"        # 确认版本已更新
  步骤 2  解压 RU zip 到软件目录下 PATCH 目录（即 <ORACLE_HOME>/PATCH/<补丁编号>）：
          mkdir -p /u01/app/oracle/product/19.0.0/dbhome_1/PATCH
          chown oracle:oinstall /u01/app/oracle/product/19.0.0/dbhome_1/PATCH
          su - oracle -c "unzip -q /tmp/p*_190000_Linux-x86-64.zip -d $ORACLE_HOME/PATCH"
  步骤 3  停库停监听（顺序：先库后监听）：
          su - oracle -c "sqlplus / as sysdba" 中执行 SHUTDOWN IMMEDIATE;
          su - oracle -c "lsnrctl stop"
  步骤 4  打补丁（等价于 opatch apply -oh $ORACLE_HOME <RU目录>）：
          su - oracle -c "cd $ORACLE_HOME/PATCH/<补丁编号目录> && $ORACLE_HOME/OPatch/opatch apply"
          # 若提示冲突：先 opatch rollback -id <旧补丁号> 回退冲突补丁再重试
  步骤 5  启动（顺序：先监听后库）：
          su - oracle -c "lsnrctl start"
          su - oracle -c "sqlplus / as sysdba" 中执行 STARTUP
  步骤 6  滚动升级数据字典（datapatch，必须库 OPEN 后执行）：
          su - oracle -c "$ORACLE_HOME/OPatch/datapatch -verbose"
  步骤 7  验证：
          su - oracle -c "$ORACLE_HOME/OPatch/opatch lspatches"       # 应列出最新 RU
          sqlplus 中执行：
            select action_time,action,comments from dba_registry_history order by 1;
            select banner_full from v$version;                        # 应显示新 RU 版本号

============================== B. 大版本升级（19c -> 新大版本） ==============================
  路径 1  DBUA 图形界面：X11/VNC 登录桌面后运行 dbua 命令，向导式升级（自动预检/停起库）
  路径 2  DBUA 静默（命令骨架，路径与密码按实际调整；需先装好新版本软件 home 并做全备）：
          su - oracle -c "dbua -silent -dbName orcl \
            -oracleHome /u01/app/oracle/product/19.0.0/dbhome_1 \
            -destOracleHome <新版本ORACLE_HOME> \
            -sysDBAUserName sys -sysDBAPassword <SYS密码>"
  说明：大版本升级前务必全备 + 跑官方预检（preupgrade.jar），详见 Oracle 官方升级指南
STEPS
  ok "standalone upgrade 步骤已输出（人工按序执行；完成后可用 ./manage.sh standalone status 验证）"
}

# =============================================================================
# dg 形态
# =============================================================================
cmd_dg_deploy() {
  local sub="${1:-}"
  if [[ $# -gt 0 ]]; then shift; fi
  case "${sub}" in
    "")
      info "==> dg deploy：Data Guard 三步部署向导"
      cat <<EOF
------------------------------------------------ DG 三步部署向导 ------------------------------------------------
前提：两台机均已按 02-standalone 完成 19c 安装（主库机完整安装含建库；备库机
SOFTWARE_ONLY=1 仅装软件），两台 tnsnames.ora 已配 pri/std 且 tnsping 互通，
03-dataguard 各脚本顶部变量已按实际环境修改。

  步骤 1/3  主库机（${DG_PRI_HOST}，root）：初始化主库（FORCE LOGGING/归档/DG 参数/standby 日志组）
            bash 03-dataguard/primary-setup.sh        # 在主库机本机一键执行：./manage.sh dg deploy setup

  步骤 2/3  备库机（${DG_STD_HOST}，root）：RMAN DUPLICATE 构建物理备库并开启实时应用
            bash 03-dataguard/create-standby.sh       # 在备库机本机一键执行：./manage.sh dg deploy standby

  步骤 3/3  两台分别启用 DG broker（先备库后主库）：
            备库：bash 03-dataguard/enable-dg-broker.sh std    # 或：./manage.sh dg deploy broker std
            主库：bash 03-dataguard/enable-dg-broker.sh pri    # 或：./manage.sh dg deploy broker pri

全部完成后验证：./manage.sh dg status（Status 为 SUCCESS 即健康）；切换演练：./manage.sh dg switchover
---------------------------------------------------------------------------------------------------------------
EOF
      ok "dg deploy 向导已输出；可按上面命令分机执行，或用子动作在对应机器一键执行"
      ;;
    setup)
      info "==> dg deploy setup：本机（主库 ${DG_PRI_HOST}）执行 primary-setup.sh"
      require_root
      bash "${DG_DIR}/primary-setup.sh" "$@"
      ok "dg deploy setup 完成（下一步在备库机 ${DG_STD_HOST} 执行：./manage.sh dg deploy standby）"
      ;;
    standby)
      info "==> dg deploy standby：本机（备库 ${DG_STD_HOST}）执行 create-standby.sh"
      require_root
      bash "${DG_DIR}/create-standby.sh" "$@"
      ok "dg deploy standby 完成（下一步两台分别执行：./manage.sh dg deploy broker std / broker pri）"
      ;;
    broker)
      local role="${1:-}"
      if [[ "${role}" != "pri" && "${role}" != "std" ]]; then
        die "用法：./manage.sh dg deploy broker pri|std（建议先备库 std、后主库 pri）"
      fi
      if [[ $# -gt 0 ]]; then shift; fi
      info "==> dg deploy broker ${role}：本机执行 enable-dg-broker.sh ${role}"
      require_root
      bash "${DG_DIR}/enable-dg-broker.sh" "${role}" "$@"
      ok "dg deploy broker ${role} 完成（三步全部结束后用 ./manage.sh dg status 验证）"
      ;;
    *)
      die "未知的 dg deploy 子动作：${sub}（支持 setup | standby | broker pri|std）"
      ;;
  esac
}

cmd_dg_status() {
  info "==> dg status"
  require_root
  # 本机数据库角色（连接串/密码写法与 03-dataguard 现有脚本保持一致）
  info "本机数据库角色（database_role/open_mode/protection_mode）："
  su - oracle -c "env ORACLE_HOME='${DG_ORA_HOME}' ORACLE_SID='${DG_ORACLE_SID}' '${DG_ORA_HOME}/bin/sqlplus' -S / as sysdba" <<'SQLEOF'
COL database_role FORMAT A20
COL open_mode FORMAT A24
COL protection_mode FORMAT A30
SELECT database_role, open_mode, protection_mode FROM v$database;
EXIT;
SQLEOF
  # DG broker 配置总览：优先连 pri，失败改连 std（角色互换后 pri 可能是备库）
  info "DG broker 配置状态（SHOW CONFIGURATION，先连 pri 失败则连 std）："
  run_dgmgrl() {
    local alias_name="$1"
    su - oracle -c "env ORACLE_HOME='${DG_ORA_HOME}' ORACLE_SID='${DG_ORACLE_SID}' '${DG_ORA_HOME}/bin/dgmgrl' -silent sys/${DG_SYS_PASS}@${alias_name}"
  }
  local show_out=""
  if show_out="$(run_dgmgrl pri <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF
)"; then
    :
  else
    warn "连接 pri（${DG_PRI_HOST}）的 broker 失败，改连 std（${DG_STD_HOST}）..."
    show_out="$(run_dgmgrl std <<'DGMEOF'
SHOW CONFIGURATION;
EXIT;
DGMEOF
)" || die "pri/std 均无法连接 DG broker：请确认本机为 DG 节点、dg_broker_start=true 且监听正常"
  fi
  echo "${show_out}"
  info "主备角色速览："
  if ! echo "${show_out}" | grep -iE "${DG_PRI_NAME}|${DG_STD_NAME}" | grep -iE "primary|standby"; then
    warn "未能解析出角色行，请查看上方完整 SHOW CONFIGURATION 输出"
  fi
  ok "dg status 输出完毕（Status 为 SUCCESS 且主备同步正常即健康）"
}

cmd_dg_switchover() {
  local target="${1:-${DG_STD_NAME}}"
  if [[ "${target}" != "${DG_PRI_NAME}" && "${target}" != "${DG_STD_NAME}" ]]; then
    die "无效切换目标：${target}（仅支持 ${DG_PRI_NAME} / ${DG_STD_NAME}）"
  fi
  info "==> dg switchover：计划内无损切换（目标新主库：${target}）"
  confirm_destructive "DG 计划内切换：主备角色互换，新主库 ${target}（业务短暂中断，无损可逆）"
  bash "${DG_DIR}/switchover-test.sh" "${target}"
  ok "dg switchover 流程执行完成（新主库：${target}，新备库转入只读+应用日志）"
}

cmd_dg_failover() {
  local target="${1:-${DG_STD_NAME}}"
  if [[ "${target}" != "${DG_PRI_NAME}" && "${target}" != "${DG_STD_NAME}" ]]; then
    die "无效接管目标：${target}（仅支持 ${DG_PRI_NAME} / ${DG_STD_NAME}）"
  fi
  local target_host
  if [[ "${target}" == "${DG_STD_NAME}" ]]; then target_host="${DG_STD_HOST}"; else target_host="${DG_PRI_HOST}"; fi
  info "==> dg failover：故障接管（前提：原主库已宕机），${target} 升为新主库"
  info "提示：failover 需在接管备库所在机器（${target_host}）上执行；若原主库仍在线请改用 dg switchover"
  confirm_destructive "DG 故障接管：${target} 将强制升为主库（可能丢失最后一段日志，原主库恢复后需闪回/重建才能回接）"
  # manage.sh 已确认，向 failover.sh 传 -y 避免二次询问
  bash "${DG_DIR}/failover.sh" "${target}" -y
  ok "dg failover 流程执行完成（新主库：${target}）——请务必按上方后续步骤清单逐项处理"
}

cmd_dg_upgrade() {
  info "==> dg upgrade：Data Guard 滚动升级路线（仅输出，不自动执行）"
  cat <<'STEPS'
一句话总览：先升备库 RU -> switchover 切换 -> 再升原主库（现为备库）RU ->（可选）切回原角色。
两台机的 RU 安装步骤与 standalone 完全一致（./manage.sh standalone upgrade 查看完整命令序列）。

  步骤 1  备库（当前 standby）按 standalone RU 步骤打补丁：
          停库打补丁期间主库照常对外服务（日志在备库恢复后自动补传）
  步骤 2  ./manage.sh dg switchover        # 切换：已升级的备库升主，原主库转为备库
  步骤 3  原主库（现为 standby）按同样 RU 步骤打补丁
  步骤 4  ./manage.sh dg status 确认配置 SUCCESS、两台 opatch lspatches 版本一致；需要时再切回原角色

注：transient logical standby（瞬态逻辑备库）滚动升级适用于跨大版本且停机窗口更短的场景，
    超出本库范围，参见 Oracle 官方文档：
   《Database Rolling Upgrades Using a Transient Logical Standby》
STEPS
  ok "dg upgrade 路线已输出"
}

# =============================================================================
# backup（docker：expdp + RMAN；standalone/dg：RMAN 全备模板）
# =============================================================================
docker_backup_script() {
  cat <<EOF
#!/usr/bin/env bash
# 由 manage.sh docker backup 生成 —— Oracle 23ai Free 容器备份（expdp 逻辑 + RMAN 物理）
# 说明：导出文件/备份集均落在容器内（oracle-data 数据卷内），容器重建不丢；
#      取回宿主机用 docker cp（见第 3 步）
set -euo pipefail
CONTAINER="${DOCKER_CONTAINER}"
PDB="${DOCKER_PDB}"
SYSPASS="${DOCKER_SYS_PASS}"
SCHEMAS="${DOCKER_APP_USER}"                  # 按实际要导出的 schema 修改，多个逗号分隔

# 1) 查询 DATA_PUMP_DIR 实际路径（expdp 导出文件落在这里）
docker exec "\${CONTAINER}" sqlplus -S "system/\${SYSPASS}@localhost/\${PDB}" \\
  <<< "select directory_name, directory_path from dba_directories where directory_name='DATA_PUMP_DIR';"

# 2) expdp schema 模式逻辑导出（用于回滚/迁移）
docker exec "\${CONTAINER}" expdp "system/\${SYSPASS}@localhost/\${PDB}" \\
  schemas=\${SCHEMAS} directory=DATA_PUMP_DIR \\
  dumpfile=expdp_\${SCHEMAS}_%U.dmp logfile=expdp_\$(date +%Y%m%d).log

# 3) 取回导出文件到宿主机（路径以第 1 步查询结果为准，示例）：
#    docker cp \${CONTAINER}:/opt/oracle/admin/\${PDB}/dpdump/expdp_\${SCHEMAS}_01.dmp .

# 4) RMAN 物理全备骨架（备份集写入 oracle-data 卷内 backup 目录，随卷持久化）
docker exec "\${CONTAINER}" mkdir -p /opt/oracle/oradata/backup
docker exec -i "\${CONTAINER}" rman target / <<'RMEOF'
RUN {
  ALLOCATE CHANNEL c1 DEVICE TYPE DISK;
  ALLOCATE CHANNEL c2 DEVICE TYPE DISK;
  BACKUP FORMAT '/opt/oracle/oradata/backup/db_%U' DATABASE PLUS ARCHIVELOG;
  RELEASE CHANNEL c1;
  RELEASE CHANNEL c2;
}
EXIT;
RMEOF
EOF
}

rman_backup_script() {
  local form="$1"
  local dg_note=""
  if [[ "${form}" == "dg" ]]; then
    dg_note="# DG 环境建议：直接在备库机执行本脚本备份（不占用主库资源，备库继续应用日志）"
  fi
  cat <<EOF
#!/usr/bin/env bash
# 由 manage.sh ${form} backup 生成 —— Oracle 19c RMAN 全备（root 在数据库服务器执行）
${dg_note}
set -euo pipefail
ORA_HOME="${SA_ORA_HOME}"
ORA_SID="${SA_DB_NAME}"
BK_DIR="/u01/backup"

# 1) 备份目录（需存在且属主为 oracle）
mkdir -p "\${BK_DIR}"
chown oracle:oinstall "\${BK_DIR}"

# 2) RMAN 全备：数据文件 + 归档日志（%U 为系统生成的唯一备份片名）
su - oracle -c "env ORACLE_HOME='\${ORA_HOME}' ORACLE_SID='\${ORA_SID}' '\${ORA_HOME}/bin/rman' target /" <<'RMEOF'
RUN {
  ALLOCATE CHANNEL c1 DEVICE TYPE DISK;
  ALLOCATE CHANNEL c2 DEVICE TYPE DISK;
  BACKUP DATABASE PLUS ARCHIVELOG FORMAT '/u01/backup/%U';
  RELEASE CHANNEL c1;
  RELEASE CHANNEL c2;
}
EXIT;
RMEOF

# 3) 备份完成后核对备份集（可选）
# su - oracle -c "env ORACLE_HOME='\$ORA_HOME' \$ORA_HOME/bin/rman target /" <<< "list backup summary;"
EOF
}

cmd_backup() {
  local form="$1" out_dir="${2:-}"
  local content=""
  info "==> ${form} backup：生成备份命令模板（不自动执行）"
  if [[ "${form}" == "docker" ]]; then
    content="$(docker_backup_script)"
  else
    content="$(rman_backup_script "${form}")"
  fi
  if [[ -n "${out_dir}" ]]; then
    mkdir -p "${out_dir}"
    local script_file="${out_dir}/backup-命令.sh"
    printf '%s\n' "${content}" > "${script_file}"
    chmod +x "${script_file}"
    ok "备份命令已写入可直接执行的脚本：${script_file}"
  else
    echo
    echo "${content}"
    echo
    ok "${form} backup 命令模板已输出（如需生成脚本文件：./manage.sh ${form} backup <目录>）"
  fi
}

# =============================================================================
# 参数解析与分发
# =============================================================================
ARGS=()
for a in "$@"; do
  case "${a}" in
    -y|--yes) ASSUME_YES=1 ;;
    *)        ARGS+=("${a}") ;;
  esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

FORM="${1:-}"
case "${FORM}" in
  ""|help|-h|--help)
    usage
    exit 0
    ;;
esac

ACTION="${2:-}"
if [[ -z "${ACTION}" ]]; then
  echo "[ERROR] 缺少动作参数（用法：./manage.sh <形态> <动作> [参数] [-y]）"
  usage
  exit 1
fi
shift 2
# 此后 "$@" 为动作参数（全局 -y 已剔除）

case "${FORM}" in
  docker)
    case "${ACTION}" in
      deploy)  cmd_docker_deploy ;;
      status)  cmd_docker_status ;;
      upgrade) cmd_docker_upgrade "${1:-}" ;;
      backup)  cmd_backup docker "${1:-}" ;;
      *) die "docker 形态不支持动作：${ACTION}（支持 deploy|status|upgrade|backup）" ;;
    esac
    ;;
  standalone)
    case "${ACTION}" in
      deploy)  cmd_sa_deploy "$@" ;;
      status)  cmd_sa_status ;;
      upgrade) cmd_sa_upgrade ;;
      backup)  cmd_backup standalone "${1:-}" ;;
      *) die "standalone 形态不支持动作：${ACTION}（支持 deploy|status|upgrade|backup）" ;;
    esac
    ;;
  dg)
    case "${ACTION}" in
      deploy)     cmd_dg_deploy "$@" ;;
      status)     cmd_dg_status ;;
      switchover) cmd_dg_switchover "${1:-}" ;;
      failover)   cmd_dg_failover "${1:-}" ;;
      upgrade)    cmd_dg_upgrade ;;
      backup)     cmd_backup dg "${1:-}" ;;
      *) die "dg 形态不支持动作：${ACTION}（支持 deploy|status|switchover|failover|upgrade|backup）" ;;
    esac
    ;;
  *)
    die "未知形态：${FORM}（支持 docker | standalone | dg）"
    ;;
esac
