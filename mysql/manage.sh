#!/usr/bin/env bash
# =============================================================================
# MySQL 一键运维入口 manage.sh（统一接口：<形态> <动作> [参数] [-y]）
# 形态：single（裸机 01-standalone）| docker（单容器 02-docker）| ms（一主二从 03-master-slave）
#       | cluster-binary（04 裸机二进制一主二从 GTID 集群，每台 1 节点）
# 动作：deploy / status / switchover / failover / upgrade / backup / verify / help
# 说明：
#   1. 密码统一读取 03-master-slave/.env（ROOT_PASS / REPL_PASS），与
#      setup-replication.sh、verify.sh 共享同一份，改一处全量生效；
#   2. switchover / failover / upgrade 为破坏性动作，默认需输入 yes 确认，-y 跳过；
#   3. 动作开始打印 [INFO] ==> ...，成功完成打印 [OK] ...
#   4. 版本选择：默认 MySQL 8.4.13；可设置 MYSQL_VERSION=5.7.44 使用 5.7 最终版兼容分支
#      （2023-10-31 EOL）：docker/ms 自动叠加 docker-compose.5.7.yml 与 5.7 配置；
#      single/cluster-binary 裸机仅 EL7 x86_64 官方 YUM 源支持，其他系统请用 Docker 形态。
# =============================================================================
set -euo pipefail

# ------------------------- 目录与共享密码变量 -------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STANDALONE_DIR="${SCRIPT_DIR}/01-standalone"
DOCKER_DIR="${SCRIPT_DIR}/02-docker"
MS_DIR="${SCRIPT_DIR}/03-master-slave"
# cluster-binary 裸机集群形态委托给 04-cluster-binary/manage-local.sh（仅操作本机节点）
if [ "${1:-}" = "cluster-binary" ]; then
  shift
  exec bash "${SCRIPT_DIR}/04-cluster-binary/manage-local.sh" ${1+"$@"}
fi

# .env 缺失时回退默认值（与 03-master-slave/docker-compose.yml 默认密码一致）
if [ -f "${MS_DIR}/.env" ]; then . "${MS_DIR}/.env"; fi
ROOT_PASS="${ROOT_PASS:-ChangeMe_123}"   # 需与各 docker-compose.yml 的 MYSQL_ROOT_PASSWORD 一致
REPL_PASS="${REPL_PASS:-ChangeMe_123}"   # 复制账号 repl 的密码

# ------------------------- 集群常量（与 03-master-slave/docker-compose.yml 一致） -------------------------
NODES=(mysql-master mysql-slave1 mysql-slave2)
COMPOSE_BIN=""

# 容器名 -> 宿主机端口映射
host_port() {
  case "$1" in
    mysql-master)  echo 3306 ;;
    mysql-slave1)  echo 3307 ;;
    mysql-slave2)  echo 3308 ;;
    mysql)         echo 3306 ;;
    *)             echo "?" ;;
  esac
}

# ------------------------- 日志与确认 -------------------------
log()  { echo "[INFO] $*"; }
step() { echo "[INFO] ==> $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[ERROR] $*"; exit 1; }

# ------------------------- 版本选择（默认 8.4.13，可选 5.7.44 兼容分支） -------------------------
MYSQL_VERSION_EXPLICIT=0
[ -n "${MYSQL_VERSION:-}" ] && MYSQL_VERSION_EXPLICIT=1
MYSQL_VERSION="${MYSQL_VERSION:-8.4.13}"
case "${MYSQL_VERSION}" in
  8.4|8.4.13) MYSQL_VERSION="8.4.13" ;;
  5.7|5.7.44) MYSQL_VERSION="5.7.44" ;;
  *) echo "[ERROR] 不支持的 MYSQL_VERSION：${MYSQL_VERSION}（仅支持 8.4.13 默认 / 5.7.44 兼容分支）"; exit 1 ;;
esac
export MYSQL_VERSION

# 破坏性动作确认：ASSUME_YES=1（-y）跳过，否则必须输入 yes
confirm_or_die() {
  if [ "${ASSUME_YES:-0}" -eq 1 ]; then return 0; fi
  local answer=""
  read -r -p "即将执行：$1。确认请输入 yes：" answer || answer=""
  [ "${answer}" = "yes" ] || die "已取消（需输入 yes 确认；自动化场景可附加 -y 跳过确认）"
}

# ------------------------- 版本比较工具 -------------------------
# version_ge A B：A >= B 返回 0（用 sort -V 求最小值判断）
version_ge() {
  [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]
}

# 是否 5.7 系列版本
is_57_ver() {
  case "$1" in 5.7|5.7.*) return 0 ;; *) return 1 ;; esac
}

# 校验目标版本：5.7 仅支持 5.7.44（最终版/EOL）；其余需 >= 8.0
validate_version() {
  local v="$1"
  echo "${v}" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)*$' || die "版本格式非法：${v}（示例：8.4.13 / 5.7.44）"
  if is_57_ver "${v}"; then
    [ "${v}" = "5.7.44" ] || die "5.7 兼容分支仅支持 5.7.44（当前：${v}）"
    return 0
  fi
  version_ge "${v}" "8.0" || die "目标版本 ${v} 不受支持（仅支持 5.7.44 兼容分支或 >= 8.0，示例：8.4.13）"
}

# ------------------------- Docker / Compose 工具 -------------------------
require_docker() {
  command -v docker >/dev/null 2>&1 || die "未检测到 docker 命令，请先安装 Docker"
  if docker compose version >/dev/null 2>&1; then
    COMPOSE_BIN="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_BIN="docker-compose"
  else
    die "未检测到 docker compose（V2）或 docker-compose（V1），请先安装 Compose"
  fi
}

# 在指定目录执行 compose 命令（子 shell，不影响当前目录）
compose_in() {
  local d="$1"; shift
  (cd "${d}" && ${COMPOSE_BIN} "$@")
}

# ------------------------- 容器内 MySQL 工具函数 -------------------------
# 在容器内以 root 执行 SQL（屏蔽密码告警）
mc()  { docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "$2" 2>/dev/null; }
# 在容器内取标量值（-N -s 去表头）
mcq() { docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -N -s -e "$2" 2>/dev/null; }
# 取标量并去除所有空白（GTID 集合比较用）
mcq_trim() { mcq "$1" "$2" | tr -d '[:space:]'; }

# 容器是否为 MySQL 5.7（按 SELECT VERSION() 实时判断，容器不可达时返回非 0）
is_57_node() {
  local v
  v="$(mcq_trim "$1" 'SELECT VERSION();' || true)"
  is_57_ver "${v}"
}

# 已存在容器是否为 5.7 镜像（用于未显式指定 MYSQL_VERSION 时沿用已有版本，避免误重建为 8.4）
existing_container_is_57() {
  local img
  img="$(docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null || true)"
  case "${img}" in
    *:5.7*) return 0 ;;
    *) return 1 ;;
  esac
}

# 容器存活探测（mysqladmin ping）
ping_node() {
  docker exec "$1" mysqladmin ping -h 127.0.0.1 -uroot -p"${ROOT_PASS}" 2>/dev/null | grep -q "alive"
}

# 从 SHOW REPLICA STATUS / SHOW SLAVE STATUS 输出中提取字段值
field_of() { echo "$1" | awk -F': ' -v k="$2" '$0 ~ "^ *"k":" {print $2; exit}'; }

# 容器的完整复制状态文本（容器不可达时输出空串；5.7 用 SHOW SLAVE STATUS）
replica_status_text() {
  if is_57_node "$1"; then
    docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "SHOW SLAVE STATUS\G" 2>/dev/null || true
  else
    docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "SHOW REPLICA STATUS\G" 2>/dev/null || true
  fi
}

# 是否配置过复制（状态输出中有 Replica_IO_Running 或 Slave_IO_Running 字段）
is_replica_configured() {
  replica_status_text "$1" | grep -Eq "Replica_IO_Running:|Slave_IO_Running:"
}

# 复制 IO/SQL 线程字段值（兼容 8.x Replica_* 与 5.7 Slave_*）
replica_io_field() {
  local st="$1" v
  v="$(field_of "${st}" 'Replica_IO_Running')"
  [ -n "${v}" ] || v="$(field_of "${st}" 'Slave_IO_Running')"
  echo "${v}"
}
replica_sql_field() {
  local st="$1" v
  v="$(field_of "${st}" 'Replica_SQL_Running')"
  [ -n "${v}" ] || v="$(field_of "${st}" 'Slave_SQL_Running')"
  echo "${v}"
}

# IO/SQL 线程是否均为 Yes
replica_running() {
  local st; st="$(replica_status_text "$1")"
  [ "$(replica_io_field "${st}")" = "Yes" ] \
    && [ "$(replica_sql_field "${st}")" = "Yes" ]
}

# 复制延迟秒数（8.0.26+ 为 Seconds_Behind_Source，旧字段名兜底）
behind_of() {
  local st v; st="$(replica_status_text "$1")"
  v="$(field_of "$st" 'Seconds_Behind_Source')"
  [ -n "${v}" ] || v="$(field_of "$st" 'Seconds_Behind_Master')"
  echo "${v:-NULL}"
}

# 容器已执行的 GTID 集合（单行输出，去除空白便于比较）
gtid_of() { mcq_trim "$1" 'SELECT @@GLOBAL.gtid_executed;' || true; }

# 轮询等待容器就绪（默认 60 次 x 2 秒 = 120 秒）
wait_ping() {
  local c="$1" tries="${2:-60}" i
  for i in $(seq 1 "${tries}"); do
    if ping_node "${c}"; then return 0; fi
    sleep 2
  done
  return 1
}

# 轮询等待复制线程 IO/SQL 均 Yes（默认 60 秒）
wait_replica_ok() {
  local c="$1" secs="${2:-60}" i
  for i in $(seq 1 $(( secs / 2 > 0 ? secs / 2 : 1 ))); do
    if replica_running "${c}"; then return 0; fi
    sleep 2
  done
  return 1
}

# ------------------------- 裸机（single）本地登录工具 -------------------------
SINGLE_AUTH_MODE=""   # pass=密码认证 / socket=本机 root 免密（auth_socket）
single_auth() {
  command -v mysql >/dev/null 2>&1 || die "本机未安装 mysql 客户端（single 形态需要）"
  if mysql -uroot -p"${ROOT_PASS}" -e "SELECT 1" >/dev/null 2>&1; then
    SINGLE_AUTH_MODE="pass"
  elif mysql -uroot -e "SELECT 1" >/dev/null 2>&1; then
    SINGLE_AUTH_MODE="socket"
    log "本机 root 使用 socket 免密登录（auth_socket），后续命令走免密通道"
  else
    die "本机 mysql 登录失败：密码认证与 socket 免密均不可用，请检查 ROOT_PASS 或服务状态"
  fi
}
# 输出本地 mysql 客户端认证参数（调用方按词展开）
mysql_flags() {
  if [ "${SINGLE_AUTH_MODE}" = "pass" ]; then echo "-uroot -p${ROOT_PASS}"; else echo "-uroot"; fi
}

# ------------------------- 主从拓扑工具 -------------------------
# 探测当前主库：可达 且 未配置复制 的节点视为可写主库；结果写入全局 DETECTED_PRIMARY
# - 多个候选（如复制尚未建立的三节点全新集群）时优先 mysql-master
# - 结果为空表示可达节点均为从库（主库大概率宕机，适合 failover）
ms_detect_primary() {
  DETECTED_PRIMARY=""
  local c cands=()
  for c in "${NODES[@]}"; do
    if ping_node "${c}"; then
      if ! is_replica_configured "${c}"; then cands+=("${c}"); fi
    fi
  done
  if [ "${#cands[@]}" -eq 1 ]; then
    DETECTED_PRIMARY="${cands[0]}"
  elif [ "${#cands[@]}" -ge 2 ]; then
    local picked=""
    for c in "${cands[@]}"; do [ "${c}" = "mysql-master" ] && picked="mysql-master"; done
    DETECTED_PRIMARY="${picked:-${cands[0]}}"
    warn "检测到 ${#cands[@]} 个可写节点（${cands[*]}），按初始拓扑以 ${DETECTED_PRIMARY} 为主库"
  fi
}

# 在指定节点幂等确保复制账号 repl@% 存在（CREATE USER IF NOT EXISTS + 授权）
ensure_repl_account() {
  local plugin="caching_sha2_password"
  if is_57_node "$1"; then plugin="mysql_native_password"; fi
  step "确认 $1 上存在复制账号 repl@%（不存在则创建，幂等；认证插件 ${plugin}）"
  mc "$1" "CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH ${plugin} BY '${REPL_PASS}'; GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%'; FLUSH PRIVILEGES;" \
    || die "在 $1 上创建/授权复制账号 repl 失败"
}

# 生成「指向新主」的切换 SQL（容器网络内以容器名互访，端口 3306；5.7 使用旧语法）
change_source_sql() {
  if is_57_node "$1"; then
    echo "STOP SLAVE; CHANGE MASTER TO MASTER_HOST='$1', MASTER_PORT=3306, MASTER_USER='repl', MASTER_PASSWORD='${REPL_PASS}', MASTER_AUTO_POSITION=1; START SLAVE;"
  else
    echo "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='$1', SOURCE_PORT=3306, SOURCE_USER='repl', SOURCE_PASSWORD='${REPL_PASS}', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;"
  fi
}

# 打印当前拓扑与应用连接切换提示（$1 = 主库容器名）
print_topology() {
  local p="$1" c
  echo "--------------------------------------------------------------"
  echo "当前拓扑："
  echo "  主库（可写）：${p}（宿主机端口 $(host_port "${p}")）"
  for c in "${NODES[@]}"; do
    if [ "${c}" != "${p}" ]; then
      echo "  从库（只读）：${c}（宿主机端口 $(host_port "${c}")）"
    fi
  done
  echo "--------------------------------------------------------------"
  log "应用连接请切到新主 ${p}（宿主机端口 $(host_port "${p}")）；若应用固定使用 3306，请调整 compose 端口映射或引入 MySQL Router/ProxySQL 统一入口"
}

# ------------------------- 用法矩阵 -------------------------
usage() {
  cat <<'EOF'
用法：./manage.sh <形态> <动作> [参数] [-y]

形态：
  single  裸机单机（01-standalone）
  docker  Docker 单机（02-docker，容器名 mysql）
  ms      一主二从 GTID 复制（03-master-slave）
  cluster-binary  一主二从 GTID 复制裸机二进制集群（04-cluster-binary，每台 1 节点，第 1 个节点为 master）

动作矩阵（cluster-binary 见 04-cluster-binary/manage-local.sh）：
  动作        | single                 | docker                  | ms
  ------------+------------------------+-------------------------+--------------------------------------
  deploy      | 检测 root 后调用       | compose up -d 等        | up -d -> 等三库就绪 -> 建复制 ->
              | install-mysql.sh       | healthy                 | 数据验证，一条命令从零到主从可用
  status      | mysqladmin ping + 版本 | 容器 ping + 版本        | 三库 ping + 主库 GTID 摘要 +
              |                        |                         | 从库 IO/SQL/延迟/错误（延迟>5s 告警）
  switchover  | -                      | -                       | 计划内无损主从互换（默认 mysql-slave1）
  failover    | -                      | -                       | 主库已宕时的故障提升（默认 mysql-slave1）
  upgrade     | 打印 yum/apt 升级步骤  | sed 换镜像版本并重建    | 滚动升级：备份 -> 先升级两从库 ->
    <版本>    | （不自动执行）         | （升级前提示备份）      | switchover -> 升级旧主
  backup      | mysqldump 全量         | mysqldump 全量          | 在从库上 mysqldump 全量（不影响主库）
    [目录]    |                        |（docker exec+宿主重定向）| 默认输出到 mysql/backups/
  verify      | db_health_check 表     | db_health_check 表      | 初始拓扑调用 verify.sh；
              | 读写往返               | 读写往返                | 切换后按当前拓扑做同等数据核对

全局参数：
  -y / --yes   跳过破坏性动作（switchover/failover/upgrade）的 yes 确认，便于自动化
  MYSQL_VERSION=8.4.13|5.7.44
               选择目标版本（默认 8.4.13）；5.7.44 为 5.7 最终版（2023-10-31 EOL）兼容分支：
               docker/ms 自动叠加 docker-compose.5.7.yml 与 5.7 配置；single 仅 EL7 x86_64；
               cluster-binary 透传 MYSQL_VERSION 给 install-mysql-node.sh（仅 EL7 x86_64）

典型示例：
  ./manage.sh ms deploy                       # 一条命令部署一主二从并验证
  MYSQL_VERSION=5.7.44 ./manage.sh ms deploy  # 以 MySQL 5.7.44 部署一主二从（Docker 镜像 mysql:5.7.44）
  MYSQL_VERSION=5.7.44 ./manage.sh docker deploy  # 以 MySQL 5.7.44 部署 Docker 单机
  MYSQL_VERSION=5.7.44 sudo ./manage.sh single deploy  # EL7 x86_64 裸机安装 5.7.44
  ./manage.sh ms status                       # 查看集群与复制状态
  ./manage.sh ms switchover                   # 计划内无损切换（默认提升 mysql-slave1）
  ./manage.sh ms switchover mysql-slave2 -y   # 指定目标从库并跳过确认
  ./manage.sh ms failover                     # 主库宕机后故障提升
  ./manage.sh ms upgrade 8.4.13 -y            # 主从滚动升级（先从后主 + 中途切换）
  ./manage.sh docker upgrade 8.4.13 -y        # 单机容器换镜像升级
  ./manage.sh ms backup /data/mysql-bak       # 从库上全量备份
  ./manage.sh single verify                   # 裸机健康检查表读写往返
  sudo MYSQL_CLUSTER_NODES="mysql1=IP1,mysql2=IP2,mysql3=IP3" ./manage.sh cluster-binary deploy  # 三台分别执行
  ./manage.sh cluster-binary setup            # 任意一台执行：建立 GTID 复制
  ./manage.sh cluster-binary verify           # 校验一主二从复制与数据同步
EOF
}

# =============================================================================
# 动作 1：deploy（部署）
# =============================================================================
do_deploy() {
  case "${FORM}" in
    single)
      # 裸机安装要求 root；已在运行则跳过，避免重复安装
      [ "$(id -u)" -eq 0 ] || die "single 形态需以 root 执行（install-mysql.sh 要求 root）"
      if command -v mysql >/dev/null 2>&1 && mysqladmin ping 2>/dev/null | grep -q "alive"; then
        warn "检测到本机已有运行中的 MySQL，跳过安装（可用 ./manage.sh single status 查看）"
        return 0
      fi
      step "调用 01-standalone/install-mysql.sh 安装 MySQL ${MYSQL_VERSION}（8.4.13 默认；5.7.44 仅 EL7 x86_64）"
      bash "${STANDALONE_DIR}/install-mysql.sh"
      ok "single 部署完成（安装脚本已输出连接信息）"
      ;;
    docker)
      require_docker
      if [ "${MYSQL_VERSION_EXPLICIT}" -eq 0 ] && existing_container_is_57 mysql; then
        MYSQL_VERSION="5.7.44"; export MYSQL_VERSION
        warn "检测到已有 mysql 容器为 5.7 镜像，沿用 5.7.44 兼容配置（避免误重建为 8.4）"
      fi
      # MySQL 8.x 会忽略全局可写(o+w)的配置文件，统一纠正为 644（详见 02-docker/README.md）
      chmod 644 "${DOCKER_DIR}/conf/my.cnf" "${DOCKER_DIR}/conf/my-5.7.cnf" 2>/dev/null || true
      if [ "${MYSQL_VERSION}" = "5.7.44" ]; then
        step "启动 02-docker 单机容器（MySQL 5.7.44，叠加 docker-compose.5.7.yml）"
        compose_in "${DOCKER_DIR}" -f docker-compose.yml -f docker-compose.5.7.yml up -d \
          || die "docker compose up -d 失败，请检查 02-docker 环境"
      else
        step "启动 02-docker 单机容器（docker compose up -d）"
        compose_in "${DOCKER_DIR}" up -d || die "docker compose up -d 失败，请检查 02-docker 环境"
      fi
      step "等待容器 mysql 变为 healthy（最多 300 秒）"
      local i st=""
      for i in $(seq 1 150); do
        st="$(docker inspect -f '{{.State.Health.Status}}' mysql 2>/dev/null || true)"
        if [ "${st}" = "healthy" ]; then
          ok "docker 部署完成：mysql healthy，版本 $(mcq_trim mysql 'SELECT VERSION();')"
          log "连接：docker exec -it mysql mysql -uroot -p'你的密码'"
          return 0
        fi
        sleep 2
      done
      die "mysql 在 300 秒内未变为 healthy，请执行 docker logs mysql 排查"
      ;;
    ms)
      require_docker
      if [ "${MYSQL_VERSION_EXPLICIT}" -eq 0 ] && existing_container_is_57 mysql-master; then
        MYSQL_VERSION="5.7.44"; export MYSQL_VERSION
        warn "检测到已有 mysql-master 容器为 5.7 镜像，沿用 5.7.44 兼容配置（避免误重建为 8.4）"
      fi
      # MySQL 8.x 会忽略全局可写(o+w)的配置文件，统一纠正为 644（详见 03-master-slave/README.md）
      chmod 644 "${MS_DIR}"/conf/*.my.cnf "${MS_DIR}"/conf/5.7/*.my.cnf 2>/dev/null || true
      if [ "${MYSQL_VERSION}" = "5.7.44" ]; then
        step "启动 03-master-slave 三容器（MySQL 5.7.44，叠加 docker-compose.5.7.yml）"
        compose_in "${MS_DIR}" -f docker-compose.yml -f docker-compose.5.7.yml up -d \
          || die "docker compose up -d 失败，请检查 03-master-slave 环境"
      else
        step "启动 03-master-slave 三容器（docker compose up -d）"
        compose_in "${MS_DIR}" up -d || die "docker compose up -d 失败，请检查 03-master-slave 环境"
      fi
      step "等待三库 mysqladmin ping 就绪"
      local c
      for c in "${NODES[@]}"; do
        if ! wait_ping "${c}" 60; then die "${c} 在 120 秒内未就绪，请执行 docker logs ${c} 排查"; fi
        log "${c} 已就绪"
      done
      if replica_running mysql-slave1 && replica_running mysql-slave2; then
        log "两个从库复制均处于运行状态，跳过 setup-replication.sh"
      else
        step "建立主从复制（bash setup-replication.sh，MYSQL_VERSION=${MYSQL_VERSION}）"
        MYSQL_VERSION="${MYSQL_VERSION}" bash "${MS_DIR}/setup-replication.sh"
      fi
      step "执行数据级验证（bash verify.sh）"
      bash "${MS_DIR}/verify.sh"
      ok "ms 部署完成：一主二从已可用并通过数据验证（master=3306 / slave1=3307 / slave2=3308）"
      ;;
  esac
}

# =============================================================================
# 动作 2：status（状态）
# =============================================================================
do_status() {
  local c st v io sql sbm err fail=0
  case "${FORM}" in
    single)
      single_auth
      step "本机 mysqld 状态"
      mysqladmin $(mysql_flags) ping 2>/dev/null | grep -q "alive" || die "mysqladmin ping 失败，服务未运行"
      v="$(mysql $(mysql_flags) -N -s -e "SELECT VERSION();" 2>/dev/null)"
      ok "single：mysqld is alive，版本 ${v}"
      ;;
    docker)
      require_docker
      step "容器 mysql 状态"
      ping_node mysql || die "容器 mysql 不可达（docker ps / docker logs mysql 排查）"
      v="$(mcq_trim mysql 'SELECT VERSION();')"
      ok "docker：mysqld is alive，版本 ${v}"
      ;;
    ms)
      require_docker
      step "三库连通性"
      for c in "${NODES[@]}"; do
        if ping_node "${c}"; then
          v="$(mcq_trim "${c}" 'SELECT VERSION();')"
          echo "  [INFO] ${c}：alive（版本 ${v}）"
        else
          echo "  [ERROR] ${c}：不可达"
          fail=1
        fi
      done
      ms_detect_primary
      if [ -n "${DETECTED_PRIMARY}" ]; then
        local p="${DETECTED_PRIMARY}" f pos
        st="$(mc "${p}" 'SHOW BINARY LOG STATUS\G' || mc "${p}" 'SHOW PRIMARY STATUS\G' || mc "${p}" 'SHOW MASTER STATUS\G' || true)"
        f="$(field_of "${st}" 'File')"
        pos="$(field_of "${st}" 'Position')"
        echo "  [PRIMARY] ${p}  File=${f:-NULL}  Position=${pos:-NULL}"
        echo "            Executed_Gtid_Set=$(gtid_of "${p}" | sed 's/,/, /g')"
      else
        echo "  [ERROR] 未检测到可用主库（主库可能已宕机，可执行 ./manage.sh ms failover）"
        fail=1
      fi
      for c in "${NODES[@]}"; do
        if [ "${c}" = "${DETECTED_PRIMARY:-}" ]; then continue; fi
        ping_node "${c}" || continue
        st="$(replica_status_text "${c}")"
        if ! echo "${st}" | grep -Eq "Replica_IO_Running:|Slave_IO_Running:"; then
          echo "  [WARN] ${c}：可达但无复制配置（可能是尚未建立复制的新节点）"
          continue
        fi
        io="$(replica_io_field "${st}")"
        sql="$(replica_sql_field "${st}")"
        sbm="$(behind_of "${c}")"
        err="$(field_of "${st}" 'Last_SQL_Error')"
        echo "  [REPLICA] ${c}  IO=${io}  SQL=${sql}  Seconds_Behind_Source/Master=${sbm}  Last_SQL_Error=${err:-无}"
        if [ "${io}" != "Yes" ] || [ "${sql}" != "Yes" ]; then
          echo "  [ERROR] ${c} 复制线程异常（IO/SQL 需均为 Yes）"
          fail=1
        fi
        # 延迟超 5 秒告警（NULL 表示线程未运行，已在上面单独报错）
        if [ "${sbm}" != "NULL" ] && [ -n "${sbm}" ]; then
          if [ "${sbm}" -gt 5 ] 2>/dev/null; then
            echo "  [WARN] ${c} 复制延迟 ${sbm} 秒（> 5 秒），请排查主从延迟"
          fi
        fi
      done
      if [ "${fail}" -eq 0 ]; then ok "ms 集群状态正常"; else exit 1; fi
      ;;
  esac
}

# =============================================================================
# 动作 3：ms switchover（计划内无损主从互换）
# 参数：$1=目标从库  $2=是否显式指定(1/0)  $3=跳过确认(1/0，供 upgrade 内部调用)
# =============================================================================
do_switchover() {
  local target="$1" explicit="$2" skip_confirm="${3:-0}"
  require_docker
  case "${target}" in
    mysql-slave1|mysql-slave2) : ;;
    *) die "目标从库必须是 mysql-slave1 或 mysql-slave2" ;;
  esac

  # ---- 前置检查：三库在线 + 复制正常 ----
  step "前置检查：三库连通与复制状态"
  local c down=""
  for c in "${NODES[@]}"; do
    if ! ping_node "${c}"; then down="${down} ${c}"; fi
  done
  [ -z "${down}" ] || die "以下节点不可达：${down}（无损切换要求三库全部在线；主库已宕机请使用 failover）"
  ms_detect_primary
  local primary="${DETECTED_PRIMARY:-}"
  [ -n "${primary}" ] || die "未能识别当前主库，请先执行 ./manage.sh ms status 检查"
  if [ "${target}" = "${primary}" ]; then
    if [ "${explicit}" -eq 1 ]; then
      die "目标 ${target} 即当前主库，请选择另一个从库"
    fi
    # 默认目标已是主库（此前切换过）：自动改选另一从库
    for c in mysql-slave1 mysql-slave2; do
      if [ "${c}" != "${primary}" ]; then target="${c}"; fi
    done
    warn "默认目标 mysql-slave1 当前已是主库，自动改选 ${target} 为提升对象"
  fi
  local other=""
  for c in "${NODES[@]}"; do
    if [ "${c}" != "${primary}" ] && [ "${c}" != "${target}" ]; then other="${c}"; fi
  done
  [ -n "${other}" ] || die "无法确定另一从库（拓扑异常），请人工检查"
  replica_running "${target}" || die "${target} 复制线程未正常运行（需 IO/SQL 均 Yes），请先 ./manage.sh ms status 排查"
  replica_running "${other}" || die "${other} 复制线程未正常运行（需 IO/SQL 均 Yes），请先排查"
  if [ "${skip_confirm}" -ne 1 ]; then
    confirm_or_die "ms switchover：${primary} -> ${target} 计划内无损主从互换（切换瞬间旧主停止写入）"
  fi

  # ---- 1. 冻结旧主，阻止新写入（super_read_only 联动 read_only） ----
  step "冻结旧主 ${primary}：SET GLOBAL super_read_only=ON（阻止新写入）"
  mc "${primary}" "SET GLOBAL super_read_only=ON;" || die "冻结旧主失败"
  local master_gtid slave_gtid
  master_gtid="$(gtid_of "${primary}")"

  # ---- 2. 目标从库追平 GTID（最多 60 秒），未追平则回滚 ----
  step "等待 ${target} 追平旧主 GTID（最多 60 秒）"
  local caught=0 i
  for i in $(seq 1 30); do
    slave_gtid="$(gtid_of "${target}")"
    if [ "${slave_gtid}" = "${master_gtid}" ]; then caught=1; break; fi
    sleep 2
  done
  if [ "${caught}" -ne 1 ]; then
    mc "${primary}" "SET GLOBAL super_read_only=OFF;" >/dev/null 2>&1 || true
    die "${target} 60 秒内未追平（主 ${master_gtid:-空} vs 从 ${slave_gtid:-空}），已回滚旧主只读状态，切换中止"
  fi
  log "${target} 已追平（Executed_Gtid_Set=${slave_gtid:-空}）"

  # ---- 3. 提升目标从库为新主 ----
  local promote_sql status_hint
  if is_57_node "${target}"; then
    promote_sql="STOP SLAVE; RESET SLAVE ALL; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    status_hint="SHOW SLAVE STATUS"
  else
    promote_sql="STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    status_hint="SHOW REPLICA STATUS"
  fi
  step "提升 ${target} 为新主（STOP REPLICA/SLAVE; RESET REPLICA/SLAVE ALL; 解除只读）"
  mc "${target}" "${promote_sql}" \
    || die "提升 ${target} 失败，请人工检查"
  ensure_repl_account "${target}"

  # ---- 4. 旧主转为新主的从库（保持 super_read_only=ON，防止误写） ----
  if is_57_node "${target}"; then
    step "旧主 ${primary} 转为 ${target} 的从库（CHANGE MASTER TO + START SLAVE）"
  else
    step "旧主 ${primary} 转为 ${target} 的从库（CHANGE REPLICATION SOURCE + START REPLICA）"
  fi
  mc "${primary}" "$(change_source_sql "${target}")" \
    || die "旧主 ${primary} 挂接新主失败，请人工执行 ${status_hint} 排查"

  # ---- 5. 另一从库同样指向新主 ----
  step "从库 ${other} 改指向新主 ${target}"
  mc "${other}" "$(change_source_sql "${target}")" \
    || die "${other} 改指向失败，请人工执行 ${status_hint} 排查"

  # ---- 6. 轮询验证两新从库（最多 60 秒） ----
  step "轮询验证两新从库复制线程 IO/SQL 均 Yes（最多 60 秒）"
  local ok1=0 ok2=0
  for i in $(seq 1 30); do
    if [ "${ok1}" -eq 0 ] && replica_running "${primary}"; then ok1=1; fi
    if [ "${ok2}" -eq 0 ] && replica_running "${other}"; then ok2=1; fi
    if [ "${ok1}" -eq 1 ] && [ "${ok2}" -eq 1 ]; then break; fi
    sleep 2
  done
  if [ "${ok1}" -ne 1 ] || [ "${ok2}" -ne 1 ]; then
    die "切换后从库复制线程未就绪：${primary} ok=${ok1}，${other} ok=${ok2}；请执行 ./manage.sh ms status 并人工排查"
  fi

  ok "无损切换完成：${primary} -> ${target}（GTID 已追平，无数据丢失）"
  print_topology "${target}"
  if is_57_node "${target}"; then
    warn "新主 ${target} 的 conf/5.7/*.my.cnf 仍含 read_only=ON，容器重启后会回到只读；5.7 不支持 SET PERSIST，请在提升后执行 SET GLOBAL read_only=OFF; SET GLOBAL super_read_only=OFF; 并注释配置文件对应只读行"
  else
    warn "新主 ${target} 的 conf/*.my.cnf 仍含 read_only/super_read_only=ON，容器重启后会回到只读；如需持久化请在提升后执行 SET PERSIST super_read_only=OFF; SET PERSIST read_only=OFF; 或注释配置文件对应两行"
  fi
  warn "旧主 ${primary} 以从库身份运行（super_read_only=ON 仅运行时生效），其 my.cnf 未含只读配置，重启后需重新设置只读"
}

# =============================================================================
# 动作 4：ms failover（主库已宕时的故障提升）
# 参数：$1=目标从库
# =============================================================================
do_failover() {
  local target="$1"
  require_docker
  case "${target}" in
    mysql-slave1|mysql-slave2) : ;;
    *) die "目标从库必须是 mysql-slave1 或 mysql-slave2" ;;
  esac

  # ---- 检查旧主确实不可用，否则提示改用 switchover ----
  step "检查集群状态，确认主库确已宕机"
  ms_detect_primary
  if [ -n "${DETECTED_PRIMARY:-}" ]; then
    die "主库 ${DETECTED_PRIMARY} 仍在线可达，不属于故障场景，请改用：./manage.sh ms switchover [目标从库]"
  fi
  local down=() c
  for c in "${NODES[@]}"; do
    if ! ping_node "${c}"; then down+=("${c}"); fi
  done
  [ "${#down[@]}" -ge 1 ] || die "三库均可达但无法识别主库（拓扑异常），请人工检查"
  [ "${#down[@]}" -eq 1 ] || die "多个节点不可达（${down[*]}），超出单点故障范围，请人工介入"
  local old_master="${down[0]}"
  ping_node "${target}" || die "目标从库 ${target} 不可达，无法提升"
  local other=""
  for c in "${NODES[@]}"; do
    if [ "${c}" != "${old_master}" ] && [ "${c}" != "${target}" ]; then other="${c}"; fi
  done
  # 目标从库需有复制配置且 SQL 线程在回放（IO 线程因主库宕机可能是 Connecting，不强制）
  local st io sql
  st="$(replica_status_text "${target}")"
  io="$(replica_io_field "${st}")"
  sql="$(replica_sql_field "${st}")"
  [ -n "${io}" ] || die "${target} 无复制配置（SHOW REPLICA/SLAVE STATUS 为空），不属于故障提升场景"
  [ "${sql}" = "Yes" ] || die "${target} 的 SQL 线程未运行（回放卡住），无法安全提升，请人工介入"
  confirm_or_die "ms failover：主库 ${old_master} 已宕，提升 ${target} 为新主（异步复制可能丢失宕机瞬间未传出的事务）"

  # ---- 目标从库：停 IO 线程，等回放完已收到的中继日志（最多 60 秒） ----
  step "停止 ${target} 的 IO 线程并等待回放完已收到的中继日志（最多 60 秒）"
  if is_57_node "${target}"; then
    mc "${target}" "STOP SLAVE IO_THREAD;" || die "停止 IO 线程失败"
  else
    mc "${target}" "STOP REPLICA IO_THREAD;" || die "停止 IO 线程失败"
  fi
  local drained=0 i prev="" cur sbm
  for i in $(seq 1 30); do
    cur="$(gtid_of "${target}")"
    sbm="$(behind_of "${target}")"
    # 判定追平：GTID 集合连续两次采样不变，且延迟为 0/NULL（IO 已停，无新事件进来）
    if [ -n "${prev}" ] && [ "${cur}" = "${prev}" ] \
       && { [ -z "${sbm}" ] || [ "${sbm}" = "0" ] || [ "${sbm}" = "NULL" ]; }; then
      drained=1; break
    fi
    prev="${cur}"
    sleep 2
  done
  [ "${drained}" -eq 1 ] || die "${target} 60 秒内未回放完已接收事务（GTID=${cur:-空}，延迟=${sbm:-NULL}），请人工介入"
  log "${target} 已应用完全部已接收事务（Executed_Gtid_Set=${cur:-空}）"

  # 与另一在线从库比对 GTID，若不一致给出强提示（目标可能不是最新节点）
  if [ -n "${other}" ] && ping_node "${other}"; then
    local other_gtid; other_gtid="$(gtid_of "${other}")"
    if [ -n "${other_gtid}" ] && [ "${other_gtid}" != "${cur}" ]; then
      warn "两从库 Executed_Gtid_Set 不一致：${target}=${cur} / ${other}=${other_gtid}"
      warn "提升目标可能不是事务最全的节点，请人工确认后重试（或显式选择另一从库）"
      confirm_or_die "仍坚持提升 ${target} 为新主"
    fi
  fi

  # ---- 提升为新主 ----
  step "提升 ${target} 为新主（STOP REPLICA/SLAVE; RESET REPLICA/SLAVE ALL; 解除只读）"
  if is_57_node "${target}"; then
    mc "${target}" "STOP SLAVE; RESET SLAVE ALL; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;" \
      || die "提升 ${target} 失败，请人工检查"
  else
    mc "${target}" "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;" \
      || die "提升 ${target} 失败，请人工检查"
  fi
  ensure_repl_account "${target}"

  # ---- 其余在线从库改指向新主 ----
  if [ -n "${other}" ] && ping_node "${other}"; then
    step "从库 ${other} 改指向新主 ${target}"
    mc "${other}" "$(change_source_sql "${target}")" \
      || die "${other} 改指向失败，请人工排查"
    step "验证 ${other} 复制线程（最多 60 秒）"
    if wait_replica_ok "${other}" 60; then
      log "${other} 已正常复制新主"
    else
      warn "${other} 复制线程 60 秒内未就绪，请执行 ./manage.sh ms status 排查"
    fi
  elif is_57_node "${target}"; then
    warn "另一从库 ${other} 不可达，本次仅完成提升，其恢复后需人工执行 CHANGE MASTER TO 指向 ${target}"
  else
    warn "另一从库 ${other} 不可达，本次仅完成提升，其恢复后需人工执行 CHANGE REPLICATION SOURCE 指向 ${target}"
  fi

  ok "故障提升完成：新主 = ${target}（宿主机端口 $(host_port "${target}")）"
  print_topology "${target}"
  warn "原主库 ${old_master} 恢复后不要直接接管（避免双写），请按以下步骤以从库身份回归："
  if is_57_node "${target}"; then
    cat <<EOF
  1) docker start ${old_master}
  2) 等待其就绪后执行（占位符请替换为实际密码）：
     docker exec ${old_master} mysql -uroot -p'<ROOT_PASS>' -e "
       STOP SLAVE;
       CHANGE MASTER TO MASTER_HOST='${target}', MASTER_PORT=3306,
         MASTER_USER='repl', MASTER_PASSWORD='<REPL_PASS>',
         MASTER_AUTO_POSITION=1;
       START SLAVE;
       SET GLOBAL super_read_only=ON;"
  3) 若 ${old_master} 的 GTID 比新主多出事务（宕机前存在未复制出去的提交），
     不能直接挂接，需以新主备份重建，详见 03-master-slave/README.md「故障演练」
EOF
  else
    cat <<EOF
  1) docker start ${old_master}
  2) 等待其就绪后执行（占位符请替换为实际密码）：
     docker exec ${old_master} mysql -uroot -p'<ROOT_PASS>' -e "
       CHANGE REPLICATION SOURCE TO SOURCE_HOST='${target}', SOURCE_PORT=3306,
         SOURCE_USER='repl', SOURCE_PASSWORD='<REPL_PASS>',
         SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1;
       START REPLICA;
       SET GLOBAL super_read_only=ON;"
  3) 若 ${old_master} 的 GTID 比新主多出事务（宕机前存在未复制出去的提交），
     不能直接挂接，需以新主备份重建，详见 03-master-slave/README.md「故障演练」
EOF
  fi
}

# =============================================================================
# 动作 5：upgrade <目标版本>（升级）
# =============================================================================
do_upgrade() {
  local ver="${PARAM:-}"
  [ -n "${ver}" ] || die "用法：./manage.sh <形态> upgrade <目标版本> [-y]   例：./manage.sh docker upgrade 8.4.13 -y"
  validate_version "${ver}"
  case "${FORM}" in
    single) upgrade_single "${ver}" ;;
    docker) upgrade_docker "${ver}" ;;
    ms)     upgrade_ms "${ver}" ;;
  esac
}

# ---- single：只打印操作步骤，不自动执行（裸机升级风险高） ----
upgrade_single() {
  local ver="$1"
  if [ "${ver}" = "5.7.44" ]; then
    step "裸机形态不自动执行安装/升级，以下为 MySQL 5.7.44（5.7 兼容分支，已 EOL）操作步骤"
    cat <<'EOF'
  1) 升级/切换前务必备份：
     ./manage.sh single backup [目录]
     或 mysqldump -uroot -p --single-transaction --all-databases > /path/backup.sql
  2) EL7 x86_64 安装 5.7.44（官方 YUM 源，5.7 最终版）：
     yum remove -y mysql80-community-release mysql84-community-release
     yum install -y https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm
     yum install -y mysql-community-server-5.7.44
     其他系统：请使用 Docker 形态（MYSQL_VERSION=5.7.44 ./manage.sh docker deploy）
     或按 01-standalone/README.md 手工部署官方 Generic 包（x86_64）
  3) 配置差异（本方案安装脚本已自动改写）：
     - binlog_expire_logs_seconds -> expire_logs_days = 7
     - 5.7 认证插件默认 mysql_native_password（不支持 caching_sha2_password）
     - 5.7 复制语法：CHANGE MASTER TO / START SLAVE / SHOW SLAVE STATUS
  4) 升级限制：
     - 5.7.44 是 5.7 最终版，已无后续安全更新；
     - 不支持 5.7 -> 8.4 直接原地升级，需经 8.0 中转或备份导入新版本实例；
     - MySQL 不支持降级，5.7 与 8.x 数据目录不兼容
  5) 验证：mysql -uroot -p -e "SELECT VERSION();" 并检查错误日志
     CentOS：tail -f /var/log/mysqld.log
EOF
    ok "single 5.7.44 操作步骤已输出（未做任何变更）"
    return 0
  fi
  step "裸机形态不自动执行升级（风险高），以下为目标版本 ${ver} 的操作步骤"
  cat <<'EOF'
  1) 升级前务必备份：
     ./manage.sh single backup [目录]
     或 mysqldump -uroot -p --single-transaction --all-databases > /path/backup.sql
  2) 安装新版本包：
     CentOS/RHEL/Rocky/Alma：yum update mysql-community-server
       （锁定小版本用：yum install mysql-community-server-8.4.XX；EL7 兼容分支为 8.0.XX）
     Ubuntu/Debian：apt update && apt policy mysql-server 查看可选版本后
       apt install mysql-server=<目标版本>
  3) 重启服务：systemctl restart mysqld（Ubuntu 为 mysql）
  4) 数据字典升级说明：
     - 8.x 小版本间升级：8.0.16 起首次启动会自动升级数据字典，无需手工 mysql_upgrade；
       如需强制升级可带参数启动：systemctl set-environment MYSQLD_OPTS="--upgrade=FORCE"
       （等价于旧版的 mysql_upgrade，完成后 systemctl unset-environment MYSQLD_OPTS）
     - 跨大版本（如 8.0 -> 8.4 LTS）：8.4 原地升级需先全量备份，并注意 8.4 默认禁用
       mysql_native_password、移除 SHOW MASTER STATUS / START SLAVE 等旧语法；
       官方自 8.4.11 起不再支持 EL7，EL7 请保持 8.0 兼容分支并优先升级操作系统
     - MySQL 不支持降级：升级后无法回退到低版本（只能靠备份恢复）
     - 5.7 兼容分支（MYSQL_VERSION=5.7.44）：仅 EL7 x86_64 官方源可装，且不支持
       5.7 -> 8.4 直接原地升级（需经 8.0 中转或备份导入新实例）
  5) 验证：mysql -uroot -p -e "SELECT VERSION();" 并检查错误日志
     CentOS：tail -f /var/log/mysqld.log   Ubuntu：journalctl -u mysql -e
EOF
  ok "single 升级步骤已输出（未做任何变更）"
}

# ---- docker：sed 替换镜像版本 -> up -d 重建 -> 等 healthy -> 打印版本 ----
upgrade_docker() {
  local ver="$1"
  require_docker
  local compose_file="${DOCKER_DIR}/docker-compose.yml"
  [ -f "${compose_file}" ] || die "未找到 ${compose_file}"
  grep -q "image: mysql:" "${compose_file}" || die "${compose_file} 中未找到 image: mysql: 行，请人工确认"

  # 当前版本：优先取运行中实例，其次取 compose 文件声明
  local cur=""
  if ping_node mysql 2>/dev/null; then
    cur="$(mcq_trim mysql 'SELECT VERSION();')"
  fi
  [ -n "${cur}" ] || cur="$(sed -n 's|.*image: mysql:\([0-9.]*\).*|\1|p' "${compose_file}" | head -n1)"
  step "当前版本 ${cur:-未知} -> 目标版本 ${ver}"
  if is_57_ver "${ver}"; then
    die "5.7.44 请使用 MYSQL_VERSION=5.7.44 ./manage.sh docker deploy 部署（叠加 docker-compose.5.7.yml 与 conf/my-5.7.cnf）；不支持从 8.4 原地升级/降级到 5.7.44"
  fi
  if is_57_ver "${cur}"; then
    die "当前实例为 5.7（${cur}，已 EOL），不支持原地升级到 ${ver}：MySQL 不支持 5.7 -> 8.4 直接原地升级，需经 8.0 中转或备份导入新版本实例"
  fi
  if [ -n "${cur}" ] && [ "${cur}" != "${ver}" ]; then
    version_ge "${cur}" "${ver}" && die "拒绝降级：当前 ${cur} 高于目标 ${ver}（MySQL 不支持降级）"
  elif [ "${cur}" = "${ver}" ]; then
    warn "目标版本与当前版本相同（${ver}），将仅重建容器"
  fi

  # 数据卷已有数据（容器/卷已存在）时提示备份
  local has_data=0
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^mysql$'; then
    has_data=1
  elif docker volume ls --format '{{.Name}}' 2>/dev/null | grep -q '^mysql-data$'; then
    has_data=1
  fi
  if [ "${has_data}" -eq 1 ]; then
    log "检测到已有数据（容器或卷 mysql-data 存在），升级到更高版本前强烈建议备份：./manage.sh docker backup [目录]"
  fi
  confirm_or_die "docker 单机升级 mysql:${cur:-?} -> mysql:${ver}（数据卷 mysql-data 保留复用；建议已备份）"

  step "替换 ${compose_file} 中的镜像版本为 mysql:${ver}"
  sed -i "s|image: mysql:[0-9][0-9.]*|image: mysql:${ver}|g" "${compose_file}"
  grep -c "image: mysql:${ver}" "${compose_file}" >/dev/null || die "镜像版本替换失败"
  log "已替换：$(grep 'image: mysql:' "${compose_file}")"

  step "重建容器（docker compose up -d）"
  compose_in "${DOCKER_DIR}" up -d || die "docker compose up -d 失败"
  step "等待容器 mysql 变为 healthy（最多 300 秒）"
  local i st
  for i in $(seq 1 150); do
    st="$(docker inspect -f '{{.State.Health.Status}}' mysql 2>/dev/null || true)"
    if [ "${st}" = "healthy" ]; then
      ok "docker 升级完成：mysql healthy，版本 $(mcq_trim mysql 'SELECT VERSION();')"
      log "提示：MySQL 8.x 新版本首次启动自动升级数据字典；如异常请查 docker logs mysql；不支持降级，回退只能靠备份"
      return 0
    fi
    sleep 2
  done
  die "mysql 在 300 秒内未变为 healthy，请执行 docker logs mysql 排查（必要时用旧镜像标签回滚 compose 后重建）"
}

# ---- ms：滚动升级（备份 -> 先升级两从库 -> switchover -> 升级旧主 -> 核对） ----
upgrade_ms() {
  local ver="$1"
  require_docker
  local compose_file="${MS_DIR}/docker-compose.yml"
  [ -f "${compose_file}" ] || die "未找到 ${compose_file}"
  grep -q "image: mysql:" "${compose_file}" || die "${compose_file} 中未找到 image: mysql: 行"

  # 前置：三库全在线、复制正常、识别主库
  step "前置检查：三库在线且复制正常"
  local c down=""
  for c in "${NODES[@]}"; do
    if ! ping_node "${c}"; then down="${down} ${c}"; fi
  done
  [ -z "${down}" ] || die "以下节点不可达：${down}（滚动升级要求三库全部在线）"
  ms_detect_primary
  local primary="${DETECTED_PRIMARY:-}"
  [ -n "${primary}" ] || die "未能识别当前主库，请先执行 ./manage.sh ms status"
  local replicas=()
  for c in "${NODES[@]}"; do
    if [ "${c}" != "${primary}" ]; then replicas+=("${c}"); fi
  done
  for c in "${replicas[@]}"; do
    replica_running "${c}" || die "${c} 复制线程未正常运行，滚动升级前置条件不满足"
  done
  local cur; cur="$(mcq_trim "${primary}" 'SELECT VERSION();')"
  step "当前主库版本 ${cur} -> 目标版本 ${ver}"
  if is_57_ver "${ver}"; then
    die "5.7.44 请使用 MYSQL_VERSION=5.7.44 ./manage.sh ms deploy 部署（叠加 docker-compose.5.7.yml 与 conf/5.7/*.my.cnf）；不支持从 8.4 原地升级/降级到 5.7.44"
  fi
  if is_57_ver "${cur}"; then
    die "当前集群为 5.7（${cur}，已 EOL），不支持原地升级到 ${ver}：MySQL 不支持 5.7 -> 8.4 直接原地升级，需经 8.0 中转或备份导入新版本实例"
  fi
  if [ "${cur}" != "${ver}" ]; then
    version_ge "${cur}" "${ver}" && die "拒绝降级：当前 ${cur} 高于目标 ${ver}（MySQL 不支持降级）"
  else
    warn "目标版本与当前版本相同（${ver}），将仅重建容器"
  fi
  confirm_or_die "ms 滚动升级 mysql:${cur} -> mysql:${ver}（流程：备份 -> 先升级两从库 -> 无损切换 -> 升级旧主）"

  # 步骤 1：全量备份（从从库导出，不影响主库）
  step "步骤 1/5：全量备份（mysqldump，从从库导出）"
  local backup_dir="${SCRIPT_DIR}/backups" ts backup_file dump_src=""
  mkdir -p "${backup_dir}"
  ts="$(date +%Y%m%d-%H%M%S)"
  backup_file="${backup_dir}/all-${ts}.sql"
  for c in "${replicas[@]}"; do
    if ping_node "${c}"; then dump_src="${c}"; break; fi
  done
  [ -n "${dump_src}" ] || { warn "两从库均不可达，回退从主库导出"; dump_src="${primary}"; }
  dump_full "${dump_src}" "${backup_file}"
  ok "备份完成：${backup_file}"

  # 步骤 2：先升级两个从库镜像，等复制恢复
  step "步骤 2/5：升级两个从库镜像为 mysql:${ver} 并等待复制恢复"
  sed -i "s|image: mysql:[0-9][0-9.]*|image: mysql:${ver}|g" "${compose_file}"
  local n; n="$(grep -c "image: mysql:${ver}" "${compose_file}" || true)"
  [ "${n}" = "3" ] || die "镜像版本替换异常（期望 3 处 mysql:${ver}，实际 ${n} 处）"
  log "已替换 03-master-slave/docker-compose.yml 三处镜像为 mysql:${ver}"
  compose_in "${MS_DIR}" up -d "${replicas[0]}" "${replicas[1]}" \
    || die "升级从库容器失败（docker compose up -d ${replicas[*]}）"
  for c in "${replicas[@]}"; do
    step "等待 ${c} 就绪并恢复复制（最多 240 秒）"
    if ! wait_ping "${c}" 120; then die "${c} 升级后 240 秒未就绪，请 docker logs ${c} 排查"; fi
    if ! wait_replica_ok "${c}" 120; then die "${c} 升级后复制未恢复，请执行 ./manage.sh ms status 排查"; fi
    log "${c} 已运行 mysql:$(mcq_trim "${c}" 'SELECT VERSION();') 且复制正常"
  done

  # 步骤 3：计划内无损切换（优先提升 mysql-slave1；已是主库则自动改选另一从库）
  step "步骤 3/5：执行计划内 switchover（旧主 ${primary} 下位为从库）"
  local target="mysql-slave1"
  if [ "${primary}" = "mysql-slave1" ]; then target="mysql-slave2"; fi
  do_switchover "${target}" 1 1   # 内部调用：显式指定 + 跳过确认（upgrade 已确认过）

  # 步骤 4：升级旧主（此时已是从库身份）
  step "步骤 4/5：升级旧主 ${primary} 镜像并等待其以从库身份追平（最多 240 秒）"
  compose_in "${MS_DIR}" up -d "${primary}" || die "升级旧主容器失败"
  if ! wait_ping "${primary}" 120; then die "${primary} 升级后 240 秒未就绪，请 docker logs ${primary} 排查"; fi
  if ! wait_replica_ok "${primary}" 120; then
    die "${primary} 升级后复制未恢复，请执行 ./manage.sh ms status 排查"
  fi

  # 步骤 5：核对拓扑与版本
  step "步骤 5/5：核对最终拓扑与全部版本"
  print_topology "${target}"
  for c in "${NODES[@]}"; do
    log "${c}：mysql $(mcq_trim "${c}" 'SELECT VERSION();')"
  done
  ok "ms 滚动升级完成：全部节点 mysql:${ver}，新主 ${target}（宿主机端口 $(host_port "${target}")）"
  warn "旧主 ${primary} 现为从库，建议在其 conf/master.my.cnf 增加 read_only=ON / super_read_only=ON 防止重启后误写"
}

# =============================================================================
# 动作 6：backup [目录]（mysqldump 全量备份）
# =============================================================================
# 探测位置标记选项：优先 --source-data=2（8.0.26+），不识别则降级 --master-data=2；
# 源实例未开启 binlog（如本方案从库）则返回空（该选项要求源有 binlog）
dump_pos_flag() {
  local src="$1" pos="--source-data=2" logbin=""
  if [ -n "${src}" ]; then
    docker exec "${src}" mysqldump --source-data=2 --help >/dev/null 2>&1 || pos="--master-data=2"
    logbin="$(docker exec "${src}" mysql -uroot -p"${ROOT_PASS}" -N -s -e "SELECT @@log_bin;" 2>/dev/null | tr -d '[:space:]' || true)"
  else
    mysqldump --source-data=2 --help >/dev/null 2>&1 || pos="--master-data=2"
    if [ "${SINGLE_AUTH_MODE}" = "pass" ]; then
      logbin="$(mysql -uroot -p"${ROOT_PASS}" -N -s -e "SELECT @@log_bin;" 2>/dev/null | tr -d '[:space:]' || true)"
    else
      logbin="$(mysql -uroot -N -s -e "SELECT @@log_bin;" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
  fi
  if [ "${logbin}" = "1" ]; then echo "${pos}"; else echo ""; fi
}

# 执行全量导出：$1=源容器（空=本机），$2=输出文件（宿主机落盘）
dump_full() {
  local src="$1" out="$2" pos
  pos="$(dump_pos_flag "${src}")"
  local flags=(--single-transaction --set-gtid-purged=OFF --all-databases --triggers --routines --events)
  if [ -n "${pos}" ]; then flags=("${pos}" "${flags[@]}"); fi
  step "执行 mysqldump 全量导出（源：${src:-本机}；位置标记：${pos:-无（源未开 binlog，恢复按 GTID/全量口径）}）"
  if [ -n "${src}" ]; then
    docker exec "${src}" mysqldump -uroot -p"${ROOT_PASS}" "${flags[@]}" > "${out}" \
      || die "mysqldump 失败（源容器 ${src}）"
  else
    single_auth
    if [ "${SINGLE_AUTH_MODE}" = "pass" ]; then
      mysqldump -uroot -p"${ROOT_PASS}" "${flags[@]}" > "${out}" || die "mysqldump 失败（本机）"
    else
      mysqldump -uroot "${flags[@]}" > "${out}" || die "mysqldump 失败（本机）"
    fi
  fi
}

do_backup() {
  local dir="${PARAM:-${SCRIPT_DIR}/backups}"
  mkdir -p "${dir}" || die "无法创建备份目录 ${dir}"
  local ts out src=""
  ts="$(date +%Y%m%d-%H%M%S)"
  out="${dir}/all-${ts}.sql"
  case "${FORM}" in
    single)
      single_auth
      src=""
      ;;
    docker)
      require_docker
      ping_node mysql || die "容器 mysql 不可达，无法备份"
      src="mysql"
      ;;
    ms)
      require_docker
      # 优先在从库上导出，不影响主库；两从库均不可达才回退主库
      local c
      for c in mysql-slave1 mysql-slave2; do
        if ping_node "${c}"; then src="${c}"; break; fi
      done
      if [ -z "${src}" ]; then
        ms_detect_primary
        [ -n "${DETECTED_PRIMARY}" ] || die "无可达节点，无法备份"
        warn "两从库均不可达，回退从主库 ${DETECTED_PRIMARY} 导出（可能影响主库性能）"
        src="${DETECTED_PRIMARY}"
      else
        log "在从库 ${src} 上执行备份（不影响主库）"
      fi
      ;;
  esac
  dump_full "${src}" "${out}"
  [ -s "${out}" ] || die "备份文件为空：${out}"
  ok "备份完成：${out}（大小 $(du -h "${out}" | cut -f1)）"
  log "压缩命令：gzip -9 '${out}'"
  if [ -n "${src}" ]; then
    log "恢复命令：docker exec -i <目标容器> mysql -uroot -p'你的密码' < '${out}'"
  else
    log "恢复命令：mysql -uroot -p < '${out}'"
  fi
}

# =============================================================================
# 动作 7：verify（验证）
# =============================================================================
# 健康检查表读写往返 SQL（single / docker 共用）
health_check_write() {
  local runner="$1"   # runner 为空表示本机执行，否则为容器名
  local sql="
CREATE DATABASE IF NOT EXISTS db_health_check;
CREATE TABLE IF NOT EXISTS db_health_check.t_health (
  id INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '自增主键',
  checked_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '检查时间',
  PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='manage.sh 健康检查表';
INSERT INTO db_health_check.t_health () VALUES ();"
  if [ -n "${runner}" ]; then
    docker exec "${runner}" mysql -uroot -p"${ROOT_PASS}" -e "${sql}" 2>/dev/null \
      && docker exec "${runner}" mysql -uroot -p"${ROOT_PASS}" -N -s -e "SELECT COUNT(*) FROM db_health_check.t_health;" 2>/dev/null
  else
    mysql $(mysql_flags) -e "${sql}" 2>/dev/null \
      && mysql $(mysql_flags) -N -s -e "SELECT COUNT(*) FROM db_health_check.t_health;" 2>/dev/null
  fi
}

# 按当前拓扑做主从数据核对（切换后 verify.sh 的原逻辑不适用时使用）
ms_verify_inline() {
  local p="$1"; shift
  local reps=("$@") r i got expect
  step "在当前主库 ${p} 上写入测试数据（db_repl_test.t_repl_test）"
  mc "${p}" "CREATE DATABASE IF NOT EXISTS db_repl_test;
CREATE TABLE IF NOT EXISTS db_repl_test.t_repl_test (
  id INT UNSIGNED NOT NULL AUTO_INCREMENT,
  val VARCHAR(64) NOT NULL,
  created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
INSERT INTO db_repl_test.t_repl_test(val) VALUES ('manage-verify'),('manage-verify');" \
    || die "主库写入测试数据失败"
  expect="$(mcq "${p}" 'SELECT COUNT(*) FROM db_repl_test.t_repl_test;' | tr -d '[:space:]')"
  [ -n "${expect}" ] || die "查询主库行数失败"
  log "主库当前行数：${expect}"
  for r in "${reps[@]}"; do
    got=""
    for i in $(seq 1 15); do
      got="$(mcq "${r}" 'SELECT COUNT(*) FROM db_repl_test.t_repl_test;' 2>/dev/null | tr -d '[:space:]' || true)"
      if [ "${got}" = "${expect}" ]; then break; fi
      sleep 2
    done
    [ "${got}" = "${expect}" ] || die "${r} 数据核对失败（期望 ${expect}，实际 ${got:-查询失败}）"
    log "${r} 行数一致：${got}"
  done
  ok "主从复制验证通过（按当前拓扑：${p} -> ${reps[*]}）"
}

do_verify() {
  local cnt
  case "${FORM}" in
    single)
      single_auth
      step "创建 db_health_check.t_health 并做读写往返"
      cnt="$(health_check_write "")" || die "健康检查表读写失败"
      ok "single 健康检查通过：写入并读回成功（t_health 行数 ${cnt}）"
      ;;
    docker)
      require_docker
      ping_node mysql || die "容器 mysql 不可达"
      step "创建 db_health_check.t_health 并做读写往返"
      cnt="$(health_check_write "mysql")" || die "健康检查表读写失败"
      ok "docker 健康检查通过：写入并读回成功（t_health 行数 ${cnt}）"
      ;;
    ms)
      require_docker
      ms_detect_primary
      local p="${DETECTED_PRIMARY:-}"
      [ -n "${p}" ] || die "无可达主库，无法验证"
      if [ "${p}" = "mysql-master" ] && replica_running mysql-slave1 && replica_running mysql-slave2; then
        step "初始拓扑：调用现有 03-master-slave/verify.sh"
        bash "${MS_DIR}/verify.sh"
        ok "ms 验证通过（verify.sh：主从复制验证通过）"
      else
        step "检测到非初始拓扑（当前主库 ${p}），verify.sh 按固定容器名核对不适用，改为按当前拓扑执行同等校验"
        local reps=() c
        for c in "${NODES[@]}"; do
          if [ "${c}" != "${p}" ] && ping_node "${c}"; then reps+=("${c}"); fi
        done
        [ "${#reps[@]}" -ge 1 ] || die "无在线从库可核对"
        ms_verify_inline "${p}" "${reps[@]}"
      fi
      ;;
  esac
}

# =============================================================================
# 参数解析与分发
# =============================================================================
ASSUME_YES=0
if [ ${#} -eq 0 ]; then usage; exit 0; fi
case "${1}" in
  help|-h|--help) usage; exit 0 ;;
esac
[ ${#} -ge 2 ] || { echo "[ERROR] 缺少动作参数（用法：./manage.sh <形态> <动作> [参数] [-y]）"; usage; exit 1; }

FORM="$1"
ACTION="$2"
shift 2

PARAM=""
for a in "$@"; do
  case "${a}" in
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) if [ -z "${PARAM}" ]; then PARAM="${a}"; else die "无法识别的参数：${a}（仅允许一个位置参数 + -y）"; fi ;;
  esac
done

case "${FORM}" in
  single|docker|ms) : ;;
  *) die "未知形态：${FORM}（可选 single / docker / ms）" ;;
esac

case "${ACTION}" in
  deploy)     do_deploy ;;
  status)     do_status ;;
  switchover)
    [ "${FORM}" = "ms" ] || die "switchover 仅支持 ms 形态"
    EXPLICIT=0; [ -n "${PARAM}" ] && EXPLICIT=1
    do_switchover "${PARAM:-mysql-slave1}" "${EXPLICIT}" 0
    ;;
  failover)
    [ "${FORM}" = "ms" ] || die "failover 仅支持 ms 形态"
    do_failover "${PARAM:-mysql-slave1}"
    ;;
  upgrade)    do_upgrade ;;
  backup)     do_backup ;;
  verify)     do_verify ;;
  help)       usage ;;
  *)          die "未知动作：${ACTION}（执行 ./manage.sh help 查看用法矩阵）" ;;
esac
