# MySQL 一主二从 GTID 复制（Docker 自动化）

基于 docker compose 的一主二从方案：GTID 自动定位位点、ROW 格式 binlog、
从库只读（read_only）+ 4 线程并行回放。**注意：不要在两个从库的 my.cnf 里开启 `super_read_only`**——实测它会阻断官方 mysql 镜像的首次初始化（8.0 实测复现；8.4 镜像仍建议保持同样规避）（`ERROR 1290`，root 密码设置失败），详见「已知问题」。

> 安全提醒：`docker-compose.yml` 的 3 处 `MYSQL_ROOT_PASSWORD` 与
> `.env` 中的 `ROOT_PASS`、`REPL_PASS`（被 `setup-replication.sh` / `verify.sh` / 上层 `manage.sh` 读取）默认均为 `ChangeMe_123`，上线前必须修改且 `ROOT_PASS` 保持与 compose 一致。

## 镜像与下载页

- MySQL 官方下载页：`https://dev.mysql.com/downloads/mysql/`
- MySQL 官方 Docker 镜像页：`https://hub.docker.com/_/mysql`
- 本方案固定镜像：`mysql:8.4.13`（禁止 `latest`；官方多架构镜像，提供 `linux/amd64` 与 `linux/arm64` 变体，可用 `docker manifest inspect mysql:8.4.13` 确认）
- 完整官方下载地址（含 Linux Generic `mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` 与 `...-aarch64.tar.xz`、YUM/APT 官方仓库地址）见 [`../README.md`](../README.md)「官方下载地址与架构支持」
- 离线镜像准备：

```bash
# 联网机器（x86_64；ARM64 主机/目标可加 --platform linux/arm64）
docker pull mysql:8.4.13
docker save -o mysql-8.4.13.tar mysql:8.4.13

# 离线机器
docker load -i mysql-8.4.13.tar
docker images | grep '^mysql'        # 应存在 mysql 8.4.13
```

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
# 1. 修改同目录 .env（ROOT_PASS / REPL_PASS）并同步 docker-compose.yml 中的密码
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
    | grep -E "Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Source"
done
# 期望：Replica_IO_Running: Yes / Replica_SQL_Running: Yes / Seconds_Behind_Source: 0
```

## 故障演练：主库宕机

```bash
docker stop mysql-master
# 从库不受影响，仍可正常读：
docker exec mysql-slave1 mysql -uroot -p'密码' -e "SELECT COUNT(*) FROM db_repl_test.t_repl_test;"
```

手工提升从库为主（以 slave1 为例，实际应选择 `Seconds_Behind_Source=0`
且 `Executed_Gtid_Set` 最新/最全的从库）：

1. 确认已追平主库：`SHOW REPLICA STATUS\G` 中 `Seconds_Behind_Source=0`；
2. 断开复制并解除只读：

```sql
STOP REPLICA;
RESET REPLICA ALL;                  -- 清空复制元数据（含 source 信息与 relay log）
SET GLOBAL read_only = OFF;         -- 解除只读，实例转为可写
-- 如运维流程中曾手工开启 super_read_only，先执行：SET GLOBAL super_read_only = OFF;
```

3. 业务连接切换到该实例（宿主机端口 3307）；如需沿用 3306，调整端口映射后
   `docker compose up -d mysql-slave1` 重启该服务；
4. 原主库恢复后可作为从库重新挂接：以新主的 GTID 为准，对其执行
   `CHANGE REPLICATION SOURCE TO SOURCE_HOST='新主地址', ... SOURCE_AUTO_POSITION=1; START REPLICA;`
   （若原主库多出事务无法自动跳过，建议以新主备份重建）。

## 已知问题（实测）

### `super_read_only = ON` 会阻断镜像首次初始化（已修复）

**现象**：两个从库容器反复重启，日志报
`ERROR 1290 (HY000): The MySQL server is running with the --super-read-only option so it
cannot execute this statement`，`root` 密码设置失败，从库无法登录
（`Access denied for user 'root'@'localhost'`）。

**根因**：官方 `mysql:8.0`/`mysql:8.4` 镜像首次初始化时要执行账户管理语句
（`ALTER USER 'root'@'localhost' IDENTIFIED BY ...`）。MySQL 的 `read_only` 对账户管理
语句有豁免，初始化可正常完成；但 `super_read_only` **没有该豁免**，初始化必然失败。
（2026-10-31 在 10.24.36.108 实测复现并验证。）

**修复**：两个从库的 `conf/slave*.my.cnf` 已移除 `super_read_only`，仅保留
`read_only = ON`（足以防止误写，且不影响复制回放）。实测移除后初始化恢复正常。

### 配置文件「全局可写」会被 MySQL 直接忽略（已修复）

**现象**：主从三容器的 `server-id` / `gtid_mode` / `read_only` 全部不生效
（`SELECT @@SERVER_ID` 恒为 1、`@@GTID_MODE=OFF`），`CHANGE REPLICATION SOURCE ...
SOURCE_AUTO_POSITION=1` 报 `ERROR 1777 ... @@GLOBAL.GTID_MODE = OFF`。

**根因**：MySQL 8.x 的安全策略——**全局可写（o+w）的配置文件会被直接忽略**，
`my_print_defaults` 会打印 `[Warning] World-writable config file ... is ignored`。
Windows 打包/解压、scp/rz 传输常把文件权限带成 666，从而踩中。
（2026-10-31 在 10.24.36.108 实测复现并验证。）

**修复**：`setup-replication.sh` 与 `manage.sh`（docker/ms 两个 deploy 路径）都会在
启动前 `chmod 644 conf/*.my.cnf`。若手工部署，请自行确认：

```bash
stat -c '%a %n' conf/*.my.cnf     # 必须是 644/640，不能是 666/664 带 o+w
```

**附加说明**：

- `mysqladmin ping` 有已知怪癖——**即使密码错误也返回 `mysqld is alive`**，
  因此 compose 里的 healthcheck 通过并不代表 root 密码可用；判断就绪要用
  `mysql -uroot -p<密码> -e 'SELECT 1'` 这类真实查询。
- 若确需 `super_read_only`（连 SUPER 账号也只读），请在初始化完成后手工执行
  `SET GLOBAL super_read_only = ON;`，注意该设置重启后失效，需纳入运维流程。

## 半同步复制开启步骤

本方案默认异步复制。如需增强为主库提交前至少一个从库确认收到 binlog，
开启 SQL 见 `conf/master.my.cnf` 与 `conf/slave1.my.cnf` / `conf/slave2.my.cnf`
文件内注释（INSTALL PLUGIN + SET GLOBAL + 持久化方法），完整说明见
`../README.md` 的「半同步复制开启方法」章节。
