#!/usr/bin/env bash
# =============================================================================
# MySQL 一主二从复制数据验证脚本（在 setup-replication.sh 成功后执行；8.4.13 / 5.7.44 通用）
# 流程：主库建库建表插入 2 条数据(db_repl_test.t_repl_test) -> 循环 sleep 2
#       分别核对 slave1/slave2 的行数 -> 全部一致打印「主从复制验证通过」
# 说明：每次执行会追加 2 行数据，核对口径为「从库行数 == 主库行数」，可重复执行
# =============================================================================
set -euo pipefail

# ------------------------- 密码变量（上线前必须修改） -------------------------
# 密码统一维护在本目录 .env（ROOT_PASS / REPL_PASS），与 setup-replication.sh、
# 上层 manage.sh 共享同一份；.env 缺失时回退以下默认值，行为与旧版脚本一致
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env" 2>/dev/null || true
ROOT_PASS="${ROOT_PASS:-ChangeMe_123}"   # 必须与 docker-compose.yml 中 MYSQL_ROOT_PASSWORD 一致

log() { echo "[INFO] $*"; }
die() { echo "[ERROR] $*"; exit 1; }

# ------------------------- 1. 主库写入测试数据 -------------------------
log "在主库 mysql-master 上创建 db_repl_test.t_repl_test 并插入 2 条数据"
docker exec mysql-master mysql -uroot -p"${ROOT_PASS}" 2>/dev/null -e "
CREATE DATABASE IF NOT EXISTS db_repl_test;
CREATE TABLE IF NOT EXISTS db_repl_test.t_repl_test (
  id         INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '自增主键',
  val        VARCHAR(64)  NOT NULL COMMENT '测试值',
  created_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
  PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='主从复制验证表';
INSERT INTO db_repl_test.t_repl_test(val) VALUES ('repl-verify'),('repl-verify');" \
  || die "主库写入测试数据失败，请确认容器已启动且 ROOT_PASS 正确"

# 主库行数作为核对基准
EXPECT="$(docker exec mysql-master mysql -uroot -p"${ROOT_PASS}" -N -s -e \
  "SELECT COUNT(*) FROM db_repl_test.t_repl_test;" 2>/dev/null | tr -d '[:space:]')"
[ -n "${EXPECT}" ] || die "查询主库行数失败"
log "主库当前行数：${EXPECT}"

# ------------------------- 2. 核对两个从库（每 2 秒重试，最多 30 秒） -------------------------
check_slave() {
  local name="$1" i got=""
  for i in $(seq 1 15); do
    got="$(docker exec "${name}" mysql -uroot -p"${ROOT_PASS}" -N -s -e \
      "SELECT COUNT(*) FROM db_repl_test.t_repl_test;" 2>/dev/null | tr -d '[:space:]' || true)"
    if [ "${got}" = "${EXPECT}" ]; then
      log "${name} 行数一致：${got}"
      return 0
    fi
    sleep 2
  done
  echo "[ERROR] ${name} 数据核对失败（期望 ${EXPECT}，实际 ${got:-查询失败}）"
  echo "        排障：docker exec ${name} mysql -uroot -p'密码' -e 'SHOW REPLICA STATUS\\G'（5.7 用 SHOW SLAVE STATUS\\G）"
  return 1
}

check_slave mysql-slave1 || exit 1
check_slave mysql-slave2 || exit 1

# ------------------------- 3. 输出结论 -------------------------
log "主从复制验证通过：master(${EXPECT}) = slave1(${EXPECT}) = slave2(${EXPECT})"
