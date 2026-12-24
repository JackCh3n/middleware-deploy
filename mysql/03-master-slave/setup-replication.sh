#!/usr/bin/env bash
# =============================================================================
# MySQL 一主二从 GTID 复制自动搭建脚本
# 流程：docker compose up -d -> 等待三容器 mysqladmin ping 通过 -> 主库创建 repl
#       复制账号 -> 两从库 CHANGE REPLICATION SOURCE + START REPLICA ->
#       轮询最多 60 秒确认 IO/SQL 线程均为 Yes -> 输出状态摘要或排障信息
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
die() { echo "[ERROR] $*"; exit 1; }

# 在指定容器内以 root 执行 SQL（屏蔽命令行密码告警输出）
mysql_exec() {
  docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "$2" 2>/dev/null
}

# 从 SHOW REPLICA STATUS\G 输出中提取字段值
field_of() { echo "$1" | awk -F': ' -v k="$2" '$0 ~ "^ *"k":" {print $2; exit}'; }

# 判定某从库 IO/SQL 线程是否均已运行
replica_running() {
  local st
  st="$(docker exec "$1" mysql -uroot -p"${ROOT_PASS}" -e "SHOW REPLICA STATUS\G" 2>/dev/null || true)"
  [ "$(field_of "$st" 'Replica_IO_Running')" = "Yes" ] \
    && [ "$(field_of "$st" 'Replica_SQL_Running')" = "Yes" ]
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

# ------------------------- 1. 启动三个容器 -------------------------
cd "${SCRIPT_DIR}"
# MySQL 8.x（8.0/8.4）安全策略：**全局可写（o+w）的配置文件会被直接忽略**
# （my_print_defaults 报 "World-writable config file ... is ignored"），
# 表现为 server-id / gtid_mode / read_only 等全部不生效、复制搭建失败。
# Windows 打包解压、scp 传输常把文件权限带成 666，这里统一纠正为 644。
chmod 644 conf/*.my.cnf 2>/dev/null || true
log "启动 mysql-master / mysql-slave1 / mysql-slave2 容器（已确认 conf/*.my.cnf 权限为 644）"
"${COMPOSE_CMD[@]}" up -d || die "docker compose up -d 失败，请检查 Docker 环境与 compose 文件"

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

# ------------------------- 3. 主库创建复制账号 -------------------------
log "在主库 ${MASTER} 上创建复制账号 repl（仅授予 REPLICATION SLAVE 权限）"
mysql_exec "${MASTER}" "CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED WITH caching_sha2_password BY '${REPL_PASS}'; GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%'; FLUSH PRIVILEGES;" \
  || die "创建复制账号失败，请检查 ROOT_PASS 是否与 docker-compose.yml 中 MYSQL_ROOT_PASSWORD 一致"

# ------------------------- 4. 从库配置复制源并启动复制 -------------------------
for s in "${SLAVES[@]}"; do
  log "在 ${s} 上执行 CHANGE REPLICATION SOURCE（GTID 自动定位）并启动复制"
  mysql_exec "${s}" "CHANGE REPLICATION SOURCE TO SOURCE_HOST='mysql-master', SOURCE_PORT=3306, SOURCE_USER='repl', SOURCE_PASSWORD='${REPL_PASS}', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;" \
    || die "${s} 配置复制失败"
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
    st="$(docker exec "${s}" mysql -uroot -p"${ROOT_PASS}" -e "SHOW REPLICA STATUS\G" 2>/dev/null || true)"
    io="$(field_of "$st" 'Replica_IO_Running')"
    sq="$(field_of "$st" 'Replica_SQL_Running')"
    # MySQL 8.0.26+/8.4 字段名为 Seconds_Behind_Source，旧版本兜底 Seconds_Behind_Master
    sbm="$(field_of "$st" 'Seconds_Behind_Source')"
    [ -n "${sbm}" ] || sbm="$(field_of "$st" 'Seconds_Behind_Master')"
    pos="$(field_of "$st" 'Auto_Position')"
    echo "  [${s}] Replica_IO_Running=${io}  Replica_SQL_Running=${sq}  Seconds_Behind_Source=${sbm:-NULL}  Auto_Position=${pos}"
  done
  echo "--------------------------------------------------------------"
  log "数据级验证：bash verify.sh（在主库写入测试数据并核对两从库）"
  log "手工查看：docker exec mysql-slave1 mysql -uroot -p'密码' -e 'SHOW REPLICA STATUS\\G'"
else
  echo "[ERROR] 60 秒内复制线程未全部就绪，完整复制状态如下（排障用）："
  for s in "${SLAVES[@]}"; do
    echo "================== ${s} : SHOW REPLICA STATUS =================="
    docker exec "${s}" mysql -uroot -p"${ROOT_PASS}" -e "SHOW REPLICA STATUS\G" 2>/dev/null || true
  done
  echo "排障提示："
  echo "  1. 查看容器日志：docker logs mysql-slave1 / docker logs mysql-slave2"
  echo "  2. 关注 Last_IO_Errno / Last_IO_Error：常见为网络不通、REPL_PASS 不一致、"
  echo "     或 caching_sha2_password 认证失败（本脚本已带 GET_SOURCE_PUBLIC_KEY=1）"
  echo "  3. 关注 Last_SQL_Errno / Last_SQL_Error：常见为从库曾被误写导致主键冲突"
  echo "  4. 重置重试：docker exec mysql-slave1 mysql -uroot -p'密码' -e 'STOP REPLICA; RESET REPLICA ALL;' 后重跑本脚本"
  exit 1
fi
