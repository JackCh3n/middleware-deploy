#!/usr/bin/env bash
# =============================================================================
# MySQL 一主二从 GTID 复制自动搭建脚本（默认 8.4.13，兼容 5.7.44）
# 流程：docker compose up -d -> 等待三容器 mysqladmin ping 通过 -> 主库创建 repl
#       复制账号 -> 两从库 CHANGE REPLICATION SOURCE / CHANGE MASTER TO + START REPLICA/SLAVE
#       -> 轮询最多 60 秒确认 IO/SQL 线程均为 Yes -> 输出状态摘要或排障信息
# 版本选择：MYSQL_VERSION=8.4.13（默认）| 5.7.44（自动叠加 docker-compose.5.7.yml）
# 前置：本机已安装 Docker 与 Compose；执行顺序：本脚本 -> verify.sh
# =============================================================================
set -euo pipefail

# ------------------------- 密码变量（上线前必须修改） -------------------------
# 密码统一维护在本目录 .env（ROOT_PASS / REPL_PASS），与 verify.sh、上层 manage.sh
# 共享同一份；.env 缺失时回退以下默认值，行为与旧版脚本一致
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env" 2>/dev/null || true
ROOT_PASS="${ROOT_PASS:-ChangeMe_123}"   # 必须与 docker-compose.yml 中 MYSQL_ROOT_PASSWORD 一致
REPL_PASS="${REPL_PASS:-ChangeMe_123}"   # 复制账号 repl 的密码

# ------------------------- 常量与工具函数 -------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASTER="mysql-master"
SLAVES=("mysql-slave1" "mysql-slave2")

log() { echo "[INFO] $*"; }
warn() { echo "[WARN] $*"; }
die() { echo "[ERROR] $*"; exit 1; }

# 在指定容器内以 root 执行 SQL（屏蔽命令行密码告警输出）
mysql_exec() {
  docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "$2" 2>/dev/null
}

# 从 SHOW REPLICA STATUS / SHOW SLAVE STATUS 输出中提取字段值
field_of() { echo "$1" | awk -F': ' -v k="$2" '$0 ~ "^ *"k":" {print $2; exit}'; }

# 判定某从库 IO/SQL 线程是否均已运行（字段名由版本分支设置）
replica_running() {
  local st
  st="$(docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "${STATUS_SQL}" 2>/dev/null || true)"
  [ "$(field_of "$st" "${FIELD_IO}")" = "Yes" ] \
    && [ "$(field_of "$st" "${FIELD_SQL}")" = "Yes" ]
}

# ------------------------- 环境检查 -------------------------
command -v docker >/dev/null 2>&1 || die "未检测到 docker 命令，请先安装 Docker"
if docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(docker-compose)
else
  die "未检测到 docker compose（V2）或 docker-compose（V1），请先安装 Compose"
fi

# ------------------------- 0. 解析目标版本 -------------------------
# 显式 MYSQL_VERSION 优先；未指定时若已有 mysql-master 容器则按镜像 tag 自动识别（避免误把 5.7 重建为 8.4）
MYSQL_VERSION="${MYSQL_VERSION:-}"
if [ -z "${MYSQL_VERSION}" ]; then
  EXISTING_IMAGE="$(docker inspect -f '{{.Config.Image}}' "${MASTER}" 2>/dev/null || true)"
  case "${EXISTING_IMAGE}" in
    *:5.7*) MYSQL_VERSION="5.7.44" ;;
    *) MYSQL_VERSION="8.4.13" ;;
  esac
fi
case "${MYSQL_VERSION}" in
  8.4|8.4.13) MYSQL_VERSION="8.4.13" ;;
  5.7|5.7.44) MYSQL_VERSION="5.7.44" ;;
  *) die "不支持的 MYSQL_VERSION：${MYSQL_VERSION}（仅支持 8.4.13 默认 / 5.7.44 兼容分支）" ;;
esac
if [ "${MYSQL_VERSION}" = "5.7.44" ]; then
  warn "使用 MySQL 5.7.44（5.7 最终版，2023-10-31 已 EOL，仅用于存量系统兼容）"
fi

# ------------------------- 1. 启动三个容器 -------------------------
cd "${SCRIPT_DIR}"
# MySQL 8.x（8.0/8.4）安全策略：**全局可写（o+w）的配置文件会被直接忽略**
# （my_print_defaults 报 "World-writable config file ... is ignored"），
# 表现为 server-id / gtid_mode / read_only 等全部不生效、复制搭建失败。
# Windows 打包解压、scp 传输常把文件权限带成 666，这里统一纠正为 644。
chmod 644 conf/*.my.cnf conf/5.7/*.my.cnf 2>/dev/null || true
if [ "${MYSQL_VERSION}" = "5.7.44" ]; then
  log "启动 mysql-master / mysql-slave1 / mysql-slave2 容器（MySQL 5.7.44，叠加 docker-compose.5.7.yml）"
  "${COMPOSE_CMD[@]}" -f docker-compose.yml -f docker-compose.5.7.yml up -d \
    || die "docker compose up -d 失败，请检查 Docker 环境与 compose 文件"
else
  log "启动 mysql-master / mysql-slave1 / mysql-slave2 容器（已确认 conf/*.my.cnf 权限为 644）"
  "${COMPOSE_CMD[@]}" up -d || die "docker compose up -d 失败，请检查 Docker 环境与 compose 文件"
fi

# ------------------------- 2. 等待三个容器就绪 -------------------------
wait_ready() {
  local c="$1" i out
  for i in $(seq 1 90); do
    out="$(docker exec "${c}" mysqladmin ping -h 127.0.0.1 -uroot -p"${ROOT_PASS}" 2>/dev/null || true)"
    if echo "${out}" | grep -q "alive"; then
      log "${c} 已就绪（mysqladmin ping 通过）"
      return 0
    fi
    sleep 2
  done
  echo "[ERROR] ${c} 在 180 秒内未就绪，请执行 docker logs ${c} 查看启动日志"
  return 1
}
wait_ready "${MASTER}"
wait_ready mysql-slave1
wait_ready mysql-slave2

# ------------------------- 2.1 识别运行版本并设置语法分支 -------------------------
MASTER_SERVER_VER="$(docker exec "${MASTER}" mysql -uroot -p"${ROOT_PASS}" -N -s -e "SELECT VERSION();" 2>/dev/null | tr -d '[:space:]' || true)"
case "${MASTER_SERVER_VER}" in
  5.7.*)
    IS_57=1
    STATUS_SQL='SHOW SLAVE STATUS\G'
    FIELD_IO='Slave_IO_Running'
    FIELD_SQL='Slave_SQL_Running'
    FIELD_BEHIND='Seconds_Behind_Master'
    CREATE_USER_SQL="CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH mysql_native_password BY '${REPL_PASS}'; GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%'; FLUSH PRIVILEGES;"
    CHANGE_SQL="STOP SLAVE; CHANGE MASTER TO MASTER_HOST='mysql-master', MASTER_PORT=3306, MASTER_USER='repl', MASTER_PASSWORD='${REPL_PASS}', MASTER_AUTO_POSITION=1; START SLAVE;"
    RESET_HINT='STOP SLAVE; RESET SLAVE ALL;'
    AUTH_HINT='mysql_native_password（5.7 默认认证插件）'
    ;;
  *)
    IS_57=0
    STATUS_SQL='SHOW REPLICA STATUS\G'
    FIELD_IO='Replica_IO_Running'
    FIELD_SQL='Replica_SQL_Running'
    FIELD_BEHIND='Seconds_Behind_Source'
    CREATE_USER_SQL="CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH caching_sha2_password BY '${REPL_PASS}'; GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%'; FLUSH PRIVILEGES;"
    CHANGE_SQL="CHANGE REPLICATION SOURCE TO SOURCE_HOST='mysql-master', SOURCE_PORT=3306, SOURCE_USER='repl', SOURCE_PASSWORD='${REPL_PASS}', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;"
    RESET_HINT='STOP REPLICA; RESET REPLICA ALL;'
    AUTH_HINT='caching_sha2_password（已带 GET_SOURCE_PUBLIC_KEY=1）'
    ;;
esac
log "运行版本：${MASTER_SERVER_VER:-未知}（${MYSQL_VERSION} 分支）"

# ------------------------- 3. 主库创建复制账号 -------------------------
log "在主库 ${MASTER} 上创建复制账号 repl（仅授予 REPLICATION SLAVE 权限）"
mysql_exec "${MASTER}" "${CREATE_USER_SQL}" \
  || die "创建复制账号失败，请检查 ROOT_PASS 是否与 docker-compose.yml 中 MYSQL_ROOT_PASSWORD 一致"

# ------------------------- 4. 从库配置复制源并启动复制 -------------------------
for s in "${SLAVES[@]}"; do
  if [ "${IS_57}" -eq 1 ]; then
    log "在 ${s} 上执行 CHANGE MASTER TO（GTID 自动定位）并启动复制"
  else
    log "在 ${s} 上执行 CHANGE REPLICATION SOURCE（GTID 自动定位）并启动复制"
  fi
  mysql_exec "${s}" "${CHANGE_SQL}" || die "${s} 配置复制失败"
done

# ------------------------- 5. 轮询复制状态（最多 60 秒） -------------------------
log "等待两个从库 IO/SQL 线程就绪（最多 60 秒）"
OK1=0
OK2=0
for i in $(seq 1 30); do
  if [ "${OK1}" -eq 0 ] && replica_running mysql-slave1; then OK1=1; fi
  if [ "${OK2}" -eq 0 ] && replica_running mysql-slave2; then OK2=1; fi
  if [ "${OK1}" -eq 1 ] && [ "${OK2}" -eq 1 ]; then
    break
  fi
  sleep 2
done

if [ "${OK1}" -eq 1 ] && [ "${OK2}" -eq 1 ]; then
  log "复制建立成功，状态摘要："
  for s in "${SLAVES[@]}"; do
    st="$(docker exec "${s}" mysql -uroot -p"${ROOT_PASS}" -e "${STATUS_SQL}" 2>/dev/null || true)"
    io="$(field_of "$st" "${FIELD_IO}")"
    sq="$(field_of "$st" "${FIELD_SQL}")"
    # 8.0.26+/8.4 字段名为 Seconds_Behind_Source，5.7/旧版为 Seconds_Behind_Master
    sbm="$(field_of "$st" "${FIELD_BEHIND}")"
    [ -n "${sbm}" ] || sbm="$(field_of "$st" 'Seconds_Behind_Source')"
    [ -n "${sbm}" ] || sbm="$(field_of "$st" 'Seconds_Behind_Master')"
    pos="$(field_of "$st" 'Auto_Position')"
    echo "  [${s}] ${FIELD_IO}=${io}  ${FIELD_SQL}=${sq}  ${FIELD_BEHIND}=${sbm:-NULL}  Auto_Position=${pos}"
  done
  echo "--------------------------------------------------------------"
  log "数据级验证：bash verify.sh（在主库写入测试数据并核对两从库）"
  if [ "${IS_57}" -eq 1 ]; then
    log "手工查看：docker exec mysql-slave1 mysql -uroot -p'密码' -e 'SHOW SLAVE STATUS\\G'"
  else
    log "手工查看：docker exec mysql-slave1 mysql -uroot -p'密码' -e 'SHOW REPLICA STATUS\\G'"
  fi
else
  echo "[ERROR] 60 秒内复制线程未全部就绪，完整复制状态如下（排障用）："
  for s in "${SLAVES[@]}"; do
    echo "================== ${s} : ${STATUS_SQL} =================="
    docker exec "${s}" mysql -uroot -p"${ROOT_PASS}" -e "${STATUS_SQL}" 2>/dev/null || true
  done
  echo "排障提示："
  echo "  1. 查看容器日志：docker logs mysql-slave1 / docker logs mysql-slave2"
  echo "  2. 关注 Last_IO_Errno / Last_IO_Error：常见为网络不通、REPL_PASS 不一致、"
  echo "     或认证失败（当前分支认证插件：${AUTH_HINT}）"
  echo "  3. 关注 Last_SQL_Errno / Last_SQL_Error：常见为从库曾被误写导致主键冲突"
  echo "  4. 重置重试：docker exec mysql-slave1 mysql -uroot -p'密码' -e '${RESET_HINT}' 后重跑本脚本"
  exit 1
fi
