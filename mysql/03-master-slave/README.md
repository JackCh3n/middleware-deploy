# MySQL 一主二从 GTID 复制（Docker 自动化）

基于 docker compose 的一主二从方案：GTID 自动定位位点、ROW 格式 binlog、
从库只读（read_only + super_read_only）+ 4 线程并行回放。

> 安全提醒：`docker-compose.yml` 的 3 处 `MYSQL_ROOT_PASSWORD` 与
> `setup-replication.sh` / `verify.sh` 顶部的 `ROOT_PASS`、`REPL_PASS`
> 默认均为 `ChangeMe_123`，上线前必须修改且保持一致。

## 架构图

```text
                       写入 / DDL
                           |
                           v
                 +---------------------+
                 |    mysql-master     |  宿主机端口 3306
                 |    server-id = 1    |
                 +----------+----------+
                            |  dump 线程推送 binlog(GTID, ROW)
              +-------------+-------------+
              | IO 线程                   | IO 线程
              v                           v
   +---------------------+     +---------------------+
   |    mysql-slave1     |     |    mysql-slave2     |
   |    server-id = 2    |     |    server-id = 3    |
   |  宿主机端口 3307     |     |  宿主机端口 3308     |
   |  relay-bin / 只读    |     |  relay-bin / 只读    |
   |  并行回放 x4         |     |  并行回放 x4         |
   +---------------------+     +---------------------+
              |                           |
              +------- 只读查询 / 备份 ----+
```

三个容器挂载在同一自定义桥接网络 `mysql-repl-net` 上，容器名即主机名，
从库通过 `SOURCE_HOST='mysql-master'` 直连主库容器 3306 端口。

## 执行顺序

```bash
# 1. 按需修改 setup-replication.sh / verify.sh 顶部密码变量与 compose 中的密码
# 2. 一键搭建（启动容器 -> 建复制账号 -> 配置并启动复制 -> 状态检查）
bash setup-replication.sh
# 3. 数据级核对（建库建表插数 -> 两从库行数比对）
bash verify.sh
```

## 验证命令

```bash
docker compose ps      # 三个容器均为 healthy
for c in mysql-slave1 mysql-slave2; do
  docker exec $c mysql -uroot -p'密码' -e "SHOW REPLICA STATUS\G" \
    | grep -E "Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Master"
done
# 期望：Replica_IO_Running: Yes / Replica_SQL_Running: Yes / Seconds_Behind_Master: 0
```

## 故障演练：主库宕机

```bash
docker stop mysql-master
# 从库不受影响，仍可正常读：
docker exec mysql-slave1 mysql -uroot -p'密码' -e "SELECT COUNT(*) FROM db_repl_test.t_repl_test;"
```

手工提升从库为主（以 slave1 为例，实际应选择 `Seconds_Behind_Master=0`
且 `Executed_Gtid_Set` 最新/最全的从库）：

1. 确认已追平主库：`SHOW REPLICA STATUS\G` 中 `Seconds_Behind_Master=0`；
2. 断开复制并解除只读：

```sql
STOP REPLICA;
RESET REPLICA ALL;                  -- 清空复制元数据（含 source 信息与 relay log）
SET GLOBAL super_read_only = OFF;   -- 先关 super_read_only（其隐含 read_only）
SET GLOBAL read_only = OFF;         -- 再关 read_only，实例转为可写
```

3. 业务连接切换到该实例（宿主机端口 3307）；如需沿用 3306，调整端口映射后
   `docker compose up -d mysql-slave1` 重启该服务；
4. 原主库恢复后可作为从库重新挂接：以新主的 GTID 为准，对其执行
   `CHANGE REPLICATION SOURCE TO SOURCE_HOST='新主地址', ... SOURCE_AUTO_POSITION=1; START REPLICA;`
   （若原主库多出事务无法自动跳过，建议以新主备份重建）。

## 半同步复制开启步骤

本方案默认异步复制。如需增强为主库提交前至少一个从库确认收到 binlog，
开启 SQL 见 `conf/master.my.cnf` 与 `conf/slave1.my.cnf` / `conf/slave2.my.cnf`
文件内注释（INSTALL PLUGIN + SET GLOBAL + 持久化方法），完整说明见
`../../README.md` 的「半同步复制开启方法」章节。
