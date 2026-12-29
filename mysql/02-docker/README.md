# MySQL 8.4 LTS / 5.7.44 兼容分支 Docker 单机形态（02-docker）

本目录使用 Docker Compose V2 部署 MySQL 单容器：默认固定镜像 `mysql:8.4.13`，容器名 `mysql`，宿主机端口 `3306:3306`，数据卷 `mysql-data` 持久化，自定义桥接网络 `mysql-net`。首次初始化时自动创建业务库 `appdb`、业务账号 `app`，并执行 `init/01-init.sql`。可通过 `docker-compose.5.7.yml` 叠加使用 **MySQL 5.7.44 兼容分支**（5.7 最终版，2023-10-31 已 EOL，仅用于存量系统兼容）。

- 默认版本：**MySQL 8.4 LTS（8.4.13）**
- 可选兼容分支：**MySQL 5.7.44**（叠加 `docker-compose.5.7.yml`，镜像 `mysql:5.7.44`，配置 `conf/my-5.7.cnf`）
- 官方下载页：`https://dev.mysql.com/downloads/mysql/`
- 官方 Docker 镜像下载页：`https://hub.docker.com/_/mysql`
- 镜像：`mysql:8.4.13`（默认）/ `mysql:5.7.44`（5.7 兼容分支）；均固定 tag，禁止 `latest`；官方多架构镜像，可用 `docker manifest inspect mysql:8.4.13` / `docker manifest inspect mysql:5.7.44` 确认架构
- 离线镜像导出示例：

```bash
# 在联网机器（x86_64 主机；ARM64 可加 --platform linux/arm64）
docker pull mysql:8.4.13
docker save -o mysql-8.4.13.tar mysql:8.4.13
# 离线机
docker load -i mysql-8.4.13.tar
docker images | grep '^mysql'        # 应存在 mysql 8.4.13
```

## 1. 目录文件

| 文件 | 作用 |
| --- | --- |
| `docker-compose.yml` | Compose V2 单容器编排：镜像 `mysql:8.4.13`、容器名 `mysql`、端口 3306、卷 `mysql-data`、只读挂载 `conf/my.cnf` 与 `init/`、healthcheck |
| `docker-compose.5.7.yml` | 5.7.44 兼容覆盖：镜像 `mysql:5.7.44`，并把挂载配置替换为 `conf/my-5.7.cnf` |
| `conf/my.cnf` | 容器版精简调优配置（8.4，只读挂载到 `/etc/mysql/conf.d/my.cnf`） |
| `conf/my-5.7.cnf` | 5.7.44 容器版配置（`expire_logs_days = 7`，不使用 `binlog_expire_logs_seconds`） |
| `init/01-init.sql` | 首次初始化示例 SQL（收敛 `app` 账号权限；仅数据卷为空时执行一次） |
| `README.md` | 本文件 |

## 2. 部署前准备

1. Docker Engine 与 Docker Compose V2 可用（`docker info`、`docker compose version`）；
2. 宿主机已有 `mysql:8.4.13` 镜像（或可联网自动拉取；离线先 `docker load`）；
3. 宿主机 `3306/tcp` 未被其他 MySQL 实例/容器占用；仅需对应用网段/本机开放，禁止公网暴露；
4. 修改 `docker-compose.yml` 中两处默认占位密码（`MYSQL_ROOT_PASSWORD`、`MYSQL_PASSWORD`，默认 `ChangeMe_123`，生产必须改为强密码）；
5. **MySQL 8.x 会忽略全局可写（o+w）配置文件**：确保 `conf/my.cnf` 权限为 `644/640`（脚本部署/管理前会自动 `chmod 644`；若手工从 Windows/scp 传文件，先执行 `chmod 644 conf/my.cnf` 并检查 `stat -c '%a %n' conf/my.cnf` 不能带 `o+w`）；
6. 可选：按业务需求编辑 `init/01-init.sql`；该文件仅在数据卷为空的**首次初始化**时执行一次。

## 3. 一键部署

```bash
cd mysql/02-docker
# 方式 A：compose 直接启动
docker compose up -d
docker compose ps                 # 等待 STATUS 为 Up (healthy)
# 方式 B：统一入口（自动纠正 conf 权限、compose up、等待 healthy 并打印版本）
cd ..
./manage.sh docker deploy

# 5.7.44 兼容分支（镜像 mysql:5.7.44 + conf/my-5.7.cnf）
cd mysql/02-docker
docker compose -f docker-compose.yml -f docker-compose.5.7.yml up -d
# 或：cd mysql && MYSQL_VERSION=5.7.44 ./manage.sh docker deploy
```

> 5.7.44 分支的启动/停止/查看日志同样需带 `-f docker-compose.yml -f docker-compose.5.7.yml`（`manage.sh` 会按 `MYSQL_VERSION` 自动处理）；`mysql:5.7.44` 与 `mysql:8.4.13` 数据目录不兼容，切换版本前必须备份并重建数据卷（`down -v` 会清空数据）。

compose 关键参数：

| 配置 | 默认值 | 说明 |
| --- | --- | --- |
| 镜像 | `mysql:8.4.13` | 固定版本 tag |
| 容器名 | `mysql` | 固定名称，`manage.sh` 按此名操作 |
| 端口 | `3306:3306` | 宿主机 3306 → 容器 3306 |
| `MYSQL_ROOT_PASSWORD` | `ChangeMe_123`（占位） | root 密码；**上线前必须修改** |
| `MYSQL_DATABASE` | `appdb` | 首次初始化创建的业务库 |
| `MYSQL_USER` | `app` | 首次初始化创建的业务账号（默认获 appdb 全部权限，`init` 可进一步收敛） |
| `MYSQL_PASSWORD` | `ChangeMe_123`（占位） | 业务账号密码；**上线前必须修改** |
| `TZ` | `Asia/Shanghai` | 容器时区 |
| 数据卷 | `mysql-data` → `/var/lib/mysql` | 命名卷持久化 |
| 配置挂载 | `./conf/my.cnf:/etc/mysql/conf.d/my.cnf:ro` | 只读挂载调优配置 |
| 初始化挂载 | `./init:/docker-entrypoint-initdb.d:ro` | 只读挂载，首次初始化执行一次 |
| 网络 | `mysql-net`（`name: mysql-net`，bridge） | 自定义桥接网络，便于与其他中间件隔离/互通 |
| healthcheck | `mysqladmin ping -h 127.0.0.1 -u root -p$$MYSQL_ROOT_PASSWORD` | `interval=10s`、`timeout=5s`、`retries=10`、`start_period=90s` |

## 4. 验证

```bash
docker compose ps                                                                  # STATUS 应为 Up (healthy)
docker exec mysql mysqladmin ping -h127.0.0.1 -uroot -p'你的密码'                 # 期望 mysqld is alive
docker exec mysql mysql -uroot -p'你的密码' -e "SELECT VERSION();"                # 期望 8.4.13（5.7 分支为 5.7.44）
docker exec mysql mysql -uapp -p'你的密码' appdb -e "SHOW TABLES;"                # 业务账号连通
docker logs --tail 100 mysql                                                      # 启动/初始化日志
```

统一入口 `manage.sh docker` 动作：

```bash
cd mysql
./manage.sh docker deploy           # compose up -d + 等待 healthy
MYSQL_VERSION=5.7.44 ./manage.sh docker deploy  # 以 5.7.44 兼容分支部署
./manage.sh docker status           # 容器 ping + 版本
./manage.sh docker verify           # db_health_check 表读写往返
./manage.sh docker backup [目录]    # 容器内 mysqldump 全量备份到宿主机（默认 mysql/backups/）
./manage.sh docker upgrade 8.4.13 -y # 替换 compose 镜像 tag、重建并等待 healthy（需先有目标镜像）
```

> `docker` 形态的 `switchover` / `failover` 不适用（仅 `03-master-slave` 一主二从使用）。

## 5. 升级与回滚

1. 备份：`./manage.sh docker backup /data/mysql-bak`（或 `docker exec mysql mysqldump ...`）；
2. 联网机器拉取/离线加载目标镜像：`docker pull mysql:<新版本>` / `docker save` / `docker load`；
3. 执行 `./manage.sh docker upgrade <新版本> -y`：脚本校验版本（拒绝降级）→ 备份 compose → 替换 `mysql:` 镜像 tag → `docker compose up -d` 重建容器 → 等待 healthy → 打印版本；
4. 提示：MySQL 8.x 新版本首次启动自动升级数据字典；不支持降级，回滚需恢复旧镜像标签并依赖升级前备份恢复数据。
5. **5.7.44 兼容分支不参与原地 upgrade**：`manage.sh docker upgrade` 会拒绝从 5.7 升级到 8.4 或从 8.4 降级到 5.7.44（MySQL 不支持 5.7 -> 8.4 直接原地升级，需经 8.0 中转或备份导入新实例）；部署 5.7.44 请使用 `MYSQL_VERSION=5.7.44 ./manage.sh docker deploy` 或叠加 compose 文件。

离线镜像准备：

```bash
docker pull mysql:8.4.13
docker save -o mysql-8.4.13.tar mysql:8.4.13
# 目标机
docker load -i mysql-8.4.13.tar
```

## 6. 数据卷、清理与备份

- **数据卷**：`mysql-data`（显式 `name: mysql-data`）；`docker compose down` 不删除卷；`docker compose down -v` 会删除卷（数据不可恢复，操作前备份）；
- **备份示例**：

```bash
docker exec mysql mysqldump -uroot -p'你的密码' \
  --single-transaction --set-gtid-purged=OFF --all-databases --triggers --routines --events \
  > mysql-backup-$(date +%Y%m%d-%H%M%S).sql
# 恢复示例
docker exec -i mysql mysql -uroot -p'你的密码' < mysql-backup-xxxx.sql
```

- **重启初始化**：`init/01-init.sql` 只在数据卷为空时执行；如需重跑必须删除数据卷（`docker compose down -v` 后重新 `up`），会清空数据；
- **修改配置**：编辑 `conf/my.cnf` 后执行 `docker compose up -d --force-recreate mysql` 或 `docker restart mysql` 生效（保持权限 `644/640`）。

## 7. 安全与常见问题

- **默认密码必须修改**：`MYSQL_ROOT_PASSWORD` / `MYSQL_PASSWORD` 的 `ChangeMe_123` 仅占位，生产改为强密码（建议 16 位以上并含大小写/数字/特殊字符）；
- **端口限制**：`3306/tcp` 仅对应用网段/本机开放，不要暴露公网；可改为 `127.0.0.1:3306:3306` 仅本机访问；
- **权限收敛**：`init/01-init.sql` 可将 `app` 收敛为 `SELECT, INSERT, UPDATE, DELETE`；生产建议按库/表最小权限分配账号；
- **ARM64 主机**：官方 `mysql:8.4.13` 为多架构镜像；如离线构建/拉取请使用 `docker pull --platform linux/arm64 mysql:8.4.13` 并 `docker save`，目标机确认 `docker image inspect mysql:8.4.13 --format '{{.Architecture}}'` 为 `arm64`；
- **`mysqladmin ping` 即使密码错误也可能返回 alive**：健康检查通过不等于 root 密码正确；判断业务可用请用 `mysql -uroot -p'密码' -e 'SELECT 1'`；
- **启动时报配置被忽略 / `server-id`、`gtid_mode` 未生效**：检查 `conf/my.cnf` 是否带全局写权限（o+w）；执行 `chmod 644 conf/my.cnf` 后重建/重启容器；
- **容器无法启动/反复重启**：查看 `docker logs --tail 100 mysql`，重点检查密码策略（MySQL 8.4 默认禁用 native password、validate_password 策略）、数据卷权限、3306 端口冲突和磁盘空间；5.7 分支请确认使用 `docker-compose.5.7.yml`（否则 `conf/my.cnf` 中 `binlog_expire_logs_seconds` 会导致 5.7 启动失败）；
- **5.7.44 兼容分支**：`MYSQL_VERSION=5.7.44` 或叠加 `docker-compose.5.7.yml`；5.7 默认认证插件为 `mysql_native_password`、使用 `expire_logs_days` 与旧复制语法；已于 2023-10-31 EOL，仅用于存量系统兼容；
- **通用复制/半同步说明**：见 [`../README.md`](../README.md)。