# MySQL 8.4 LTS 运维子方案

本目录为中间件运维项目的 MySQL 子方案，提供四种部署形态，由浅入深覆盖单机交付到读扩展容灾（含 Docker 与裸机二进制两类多机一主二从方案）。

> **版本基线（2026-12）**：Docker 镜像与裸机主路径统一 **MySQL 8.4 LTS（当前 8.4.13）**。
> MySQL 8.0 已于 **2026-04-30 EOL**（最终版 8.0.46），仅作为旧系统兼容分支保留：
> - **EL7**：官方 `mysql84` 仓库自 8.4.11 起不再支持 EL7（EL7 仓库止步 8.4.10），`install-mysql.sh` 在 EL7 上自动走 `mysql80` 兼容源安装 8.0.46 并给出告警；建议升级系统到 EL8/EL9 后使用 8.4 LTS；
> - **Ubuntu 20.04(focal)**：官方 APT 源未提供 `mysql-8.4-lts` 组件，脚本保留发行版 `mysql-server` 8.0 兼容分支；Ubuntu 22.04(jammy)/24.04(noble) 自动添加 `repo.mysql.com` 的 `mysql-8.4-lts` 源安装 8.4.13；
> - **8.4 兼容提示**：默认禁用 `mysql_native_password`（本方案统一使用 `caching_sha2_password`）；`SHOW MASTER STATUS` 已移除，改用 `SHOW BINARY LOG STATUS`（`manage.sh` 已适配）；半同步复制插件统一使用 `semisync_source.so` / `semisync_replica.so`。
>
> **官方下载页与架构**：MySQL 8.4 Community 下载页 `https://dev.mysql.com/downloads/mysql/`；官方 YUM 仓库页 `https://dev.mysql.com/downloads/repo/yum/`、APT 仓库页 `https://dev.mysql.com/downloads/repo/apt/`。官方提供 x86_64 与 ARM64（aarch64）平台的 Linux 包/仓库，请按目标发行版与架构选择；本仓库脚本通过官方源由系统包管理器按本机架构安装，不写死 x86_64。

| 形态 | 目录 | 适用场景 | 一句话验证 |
|---|---|---|---|
| 裸机单机（社区源 yum/apt） | `01-standalone/` | 物理机/虚机直接安装，性能与内核参数完全可控 | `mysqladmin -uroot -p'密码' ping` |
| Docker 单机 | `02-docker/` | 快速交付、环境隔离、便于升级与回滚 | `docker exec mysql mysqladmin ping -h127.0.0.1 -uroot -p'密码'` |
| 一主二从 GTID 复制（Docker） | `03-master-slave/` | 读写分离、读扩展、手工容灾切换演练 | `bash verify.sh` 输出「主从复制验证通过」 |
| 一主二从 GTID 复制（裸机二进制） | `04-cluster-binary/` | 三台独立服务器、不使用 Docker 的生产多机形态 | 任意一台 `bash verify.sh` 输出「主从复制验证通过」 |

> 安全提醒：默认密码均为占位值（通用 `ChangeMe_123`；裸机二进制 `04-cluster-binary` 因 validate_password MEDIUM 策略使用 `ChangeMe_123!` / `ChangeMe_Repl_123!`），**上线前必须修改**。涉及位置：
> `01-standalone/install-mysql.sh` 顶部 `MYSQL_ROOT_PASS`；`03-master-slave/setup-replication.sh`
> 与 `verify.sh` 顶部 `ROOT_PASS` / `REPL_PASS`；两份 `docker-compose.yml` 中的
> `MYSQL_ROOT_PASSWORD` / `MYSQL_PASSWORD` 环境变量。
>
> 密码策略说明：MySQL 社区版（8.0/8.4）默认启用 validate_password 组件（MEDIUM 策略），
> 要求长度不小于 8 且同时包含大写字母、小写字母、数字、特殊字符；
> `ChangeMe_123` 不含特殊字符，仅作占位，必须替换。

## 目录结构

```text
mysql/
├── README.md                        # 本文件：方案总览
├── 01-standalone/                   # 方案一：裸机单机
│   ├── install-mysql.sh             # 双分支安装脚本（CentOS 7/8/9 + Ubuntu 20.04/22.04/24.04）
│   └── my.cnf                       # 生产调优配置（按 8G 内存规划）
├── 02-docker/                       # 方案二：Docker 单机
│   ├── docker-compose.yml
│   ├── conf/my.cnf                  # 容器版精简调优配置
│   └── init/01-init.sql             # 首次初始化示例（授权 + 注释版演示建表）
└── 03-master-slave/                 # 方案三：一主二从 GTID 复制
    ├── docker-compose.yml           # master(3306) / slave1(3307) / slave2(3308)
    ├── conf/master.my.cnf
    ├── conf/slave1.my.cnf
    ├── conf/slave2.my.cnf
    ├── setup-replication.sh         # 一键建立复制
    ├── verify.sh                    # 数据核对验证
    └── README.md                    # 本方案简版说明（架构图 / 故障演练）
└── 04-cluster-binary/               # 方案四：裸机二进制一主二从 GTID 复制（三台 systemd）
    ├── install-mysql-node.sh        # 单节点安装（第 1 个节点 master，其余 slave）
    ├── my-cluster.cnf.tpl           # 集群节点配置模板
    ├── setup-replication.sh         # 任意一台执行建立 GTID 复制
    ├── verify.sh                    # 复制状态与主从数据同步校验
    ├── manage-local.sh              # 本机运维入口（被 manage.sh cluster-binary 转发）
    └── README.md                    # 裸机二进制集群架构/部署/密码/切换/安全
```

## 方案一：裸机单机（01-standalone）

### 部署步骤

1. 将 `install-mysql.sh` 与 `my.cnf` 上传到目标服务器同一目录，修改脚本顶部 `MYSQL_ROOT_PASS`（需满足上述密码策略）。
2. 以 root 执行 `bash install-mysql.sh`，脚本自动完成：
   - CentOS/RHEL/Rocky/Alma 7-9：
     - EL8/EL9：安装 `mysql84-community-release-el8-3` / `el9-4` 社区源 RPM，`yum install -y mysql-community-server`（MySQL 8.4 LTS，当前 8.4.13）；
     - EL7：8.4.11 起官方已移除 EL7 支持，脚本保留 `mysql80-community-release-el7-11` 兼容分支安装 8.0.46（已 EOL）并给出告警；
     EL8 会先执行 `yum module disable mysql` 解除 AppStream 内置模块对社区版包的屏蔽；
   - Ubuntu 22.04(jammy)/24.04(noble)：导入 MySQL 官方 GPG 公钥并添加 `repo.mysql.com` 的 `mysql-8.4-lts` 组件源，安装 `mysql-community-server`（8.4.13）；
     Ubuntu 20.04(focal) 官方源无 8.4，保留发行版 `mysql-server` 8.0 兼容分支并告警；
   - 备份并安装生产配置：CentOS 安装到 `/etc/my.cnf`（原文件备份为 `.bak.时间戳`）；
     Ubuntu 安装到 `/etc/mysql/mysql.conf.d/zz-middleware.cnf`（Ubuntu 的 mysqld 不读取 `/etc/my.cnf`，
     走 `/etc/mysql/my.cnf` include 链，故落到该目录才能生效）；
   - `systemctl enable --now` 启动并设置开机自启（CentOS 服务名 `mysqld`，Ubuntu 服务名 `mysql`，脚本自动判断）；
   - CentOS：从 `/var/log/mysqld.log` 提取 root 临时密码并打印，随后尝试用
     `--connect-expired-password` 自动改为 `MYSQL_ROOT_PASS`；失败则打印手工
     `ALTER USER 'root'@'localhost' IDENTIFIED BY '新密码';` 指引与密码策略说明。
     Ubuntu：root@localhost 默认 auth_socket（本机免密），脚本同样尝试切换为密码认证，失败则打印手工指引。
3. 按需放行防火墙：CentOS `firewall-cmd --permanent --add-service=mysql && firewall-cmd --reload`；Ubuntu `ufw allow 3306/tcp`。

### 验证命令

```bash
mysqladmin -uroot -p'你的密码' ping          # 期望输出 mysqld is alive
mysql -uroot -p'你的密码' -e "SELECT VERSION();"   # 期望 8.4.x（EL7/Ubuntu 20.04 兼容分支为 8.0.x）
```

## 方案二：Docker 单机（02-docker）

### 部署步骤

1. 修改 `docker-compose.yml` 中的 `MYSQL_ROOT_PASSWORD`、`MYSQL_PASSWORD`（共 2 处 ChangeMe_123）。
2. 执行 `docker compose up -d`；数据落在 named volume `mysql-data`，配置只读挂载 `conf/my.cnf`，
   `init/` 目录脚本仅在数据卷为空的首次初始化时执行一次。
3. 观察 `docker compose ps`，等待状态变为 `healthy`。

### 验证命令

```bash
docker compose ps                                          # mysql 状态 healthy
docker exec mysql mysqladmin ping -h127.0.0.1 -uroot -p'你的密码'   # mysqld is alive
docker exec mysql mysql -uapp -p'你的密码' appdb -e "SHOW TABLES;"  # 业务账号连通
```

## 方案三：一主二从 GTID 复制（03-master-slave）

宿主机端口：master `3306`、slave1 `3307`、slave2 `3308`；容器间经自定义网络 `mysql-repl-net` 以容器名互通。

### 部署步骤

1. 修改 `setup-replication.sh` 顶部 `ROOT_PASS`（与 `docker-compose.yml` 的 `MYSQL_ROOT_PASSWORD` 一致）和 `REPL_PASS`。
2. 执行 `bash setup-replication.sh`：启动三容器 → 等待就绪 → 主库创建 `repl` 复制账号 →
   两从库 `CHANGE REPLICATION SOURCE ... SOURCE_AUTO_POSITION=1` + `START REPLICA` → 轮询最多 60 秒确认
   `Replica_IO_Running` 与 `Replica_SQL_Running` 均为 Yes。
3. 执行 `bash verify.sh` 做数据级核对。

### 验证命令

```bash
bash verify.sh    # 期望输出「主从复制验证通过」
docker exec mysql-slave1 mysql -uroot -p'你的密码' -e "SHOW REPLICA STATUS\G" \
  | grep -E "Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Source"
```

## 方案四：裸机二进制一主二从 GTID 复制（04-cluster-binary）

三台独立机器/虚机，每台安装 MySQL 服务端并由 systemd 托管（EL 服务名 `mysqld`、Ubuntu 服务名 `mysql`）。`MYSQL_CLUSTER_NODES` 第 1 个节点为 master，第 2/3 个节点为 slave，`server-id` 依次为 1/2/3，从库 `read_only=ON`。

```bash
cd mysql/04-cluster-binary
# 三台分别执行（节点列表三台一致；两个默认密码均为占位，生产必须修改）
sudo MYSQL_ROOT_PASS='你的强密码' MYSQL_REPL_PASS='你的复制强密码' \
     MYSQL_CLUSTER_NODES="mysql1=192.168.10.61,mysql2=192.168.10.62,mysql3=192.168.10.63" \
     bash install-mysql-node.sh
# 三台安装完成后，在任意一台建立复制并验证
sudo bash setup-replication.sh
bash verify.sh
```

- 系统分支与 `01-standalone` 一致：EL8/EL9/Kylin V10（默认 el8）与 Ubuntu 22.04/24.04 走 8.4 LTS 源，EL7 与 Ubuntu 20.04 走 8.0 兼容分支；
- 复制基于 GTID 自动定位（`SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1`），使用 `repl@'%'` 账号（`REPLICATION SLAVE`/`REPLICATION CLIENT`/`REPLICATION_SLAVE_ADMIN`/`PROCESS` + `db_repl_test.*` 校验权限），root 仅本机访问；`REPLICATION_SLAVE_ADMIN` 供 `setup-replication.sh` 远程配置复制，生产须限制 3306 来源为集群/运维内网；
- 这是主从复制/手工切换方案，**不是自动故障转移集群**；路径 `/etc/mysql/cluster.env`（元数据）与 `/etc/mysql/cluster-secret.env`（0600 root:root 密码）、服务名、参数与切换/故障演练见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。

## 主从复制原理简述

异步复制完整链路：

1. 主库事务提交时将行变更写入二进制日志（binlog，`binlog_format=ROW` 记录行镜像）；
2. 从库 IO 线程（Replica I/O Thread）连接主库，主库 dump 线程持续推送 binlog 事件；
3. 从库把收到的事件先落本地中继日志（relay log）；
4. 从库 SQL 线程（Replica SQL Thread / applier）回放 relay log 中的事务，最终达到数据一致。

GTID（Global Transaction Identifier，`server_uuid:transaction_id`）优势：

- 每个事务在全集群拥有唯一标识，从库用 `SOURCE_AUTO_POSITION=1` 自动定位拉取起点，
  无需人工记录 binlog 文件名与位点，运维容错大幅提升；
- 主从切换、新从库补搭时按 GTID 集合自动去重补缺，不易丢事务或重复执行；
- 通过对比主从 `Executed_Gtid_Set` 即可快速校验一致性。

## 复制延迟排查

- 首选观察 `SHOW REPLICA STATUS\G` 中 `Seconds_Behind_Source`（0 表示无延迟）。注意其基于事件时间戳计算，
  IO 线程断连期间可能误报 0，仅作初筛。
- 精确测量用 pt-heartbeat（percona-toolkit 组件）：主库以固定间隔更新心跳表，从库对比心跳时间与本地时间得到真实延迟：

```bash
# 主库：每秒更新心跳表
pt-heartbeat --database percona --table heartbeat --create-table --update \
  --interval 1 --host 主库 -u root -p 密码 --daemonize
# 从库：持续输出延迟（秒）
pt-heartbeat --database percona --table heartbeat --master-server-id 1 \
  --check --monitor --host 从库 -u root -p 密码
```

- 常见延迟原因与对策：单线程回放跟不上（从库开启 `replica_parallel_workers` 并行复制）、
  主库大事务（拆分批处理）、从库规格低或磁盘慢、从库长查询锁冲突（查 `innodb_lock_wait_timeout` 相关等待）、
  网络带宽不足。定位具体卡点可查 `performance_schema.replication_applier_status_by_worker`。

## 半同步复制开启方法

默认异步复制在主库宕机瞬间可能丢失最后几个未传出的已确认事务；半同步复制要求至少一个从库
确认收到 binlog 事件后主库才向客户端返回提交成功。开启 SQL 如下
（MySQL 8.4 统一使用 `rpl_semi_sync_source` / `rpl_semi_sync_replica` 新命名，
8.0.26+ 同样支持；旧 `rpl_semi_sync_master` 命名在 8.4 已不推荐）：

```sql
-- 主库执行：
INSTALL PLUGIN rpl_semi_sync_source SONAME 'semisync_source.so';
SET GLOBAL rpl_semi_sync_source_enabled = 1;
SET GLOBAL rpl_semi_sync_source_timeout = 3000;              -- 毫秒，超时自动降级回异步
SET GLOBAL rpl_semi_sync_source_wait_point = AFTER_SYNC;     -- 增强半同步（无损复制）

-- 每个从库执行：
INSTALL PLUGIN rpl_semi_sync_replica SONAME 'semisync_replica.so';
SET GLOBAL rpl_semi_sync_replica_enabled = 1;
STOP REPLICA IO_THREAD; START REPLICA IO_THREAD;             -- 重启 IO 线程向主库注册半同步

-- 主库验证（至少一个从库注册后为 ON）：
SHOW STATUS LIKE 'Rpl_semi_sync_source_status';
SHOW STATUS LIKE 'Rpl_semi_sync_source_clients';
```

注意：`SET GLOBAL` 重启失效，需写入各实例 my.cnf（或改用 `SET PERSIST`）。从库侧完整步骤另见
`03-master-slave/conf/master.my.cnf` 与 `slave1.my.cnf` 内注释。

## 扩展路线

- MGR（MySQL Group Replication，基于 Paxos 变种协议的组复制）：多节点共识自动选主与故障剔除，提供无单点的高可用写入集群，是官方推荐的最终演进形态。
- MySQL Router：官方轻量路由组件，自动感知主从拓扑并对读写请求分流（写走主库、读走从库），应用侧无感知切换。
- ProxySQL：功能最完整的 MySQL 中间代理，支持读写分离、SQL 路由与改写、连接池和在线配置变更，适合高并发多租户场景。

## 端口与账号一览

| 账号 | 用途 | Host 范围 | 密码来源 | 出现方案 |
|---|---|---|---|---|
| root | 管理员 | localhost / % | 安装后设置 / `MYSQL_ROOT_PASSWORD` | 全部 |
| app | 业务读写（appdb） | % | `MYSQL_PASSWORD`；`init/01-init.sql` 另示例收敛为 SELECT/INSERT/UPDATE/DELETE | 02-docker |
| repl | 复制专用（REPLICATION SLAVE/CLIENT、PROCESS，04 额外授予 REPLICATION_SLAVE_ADMIN 与 db_repl_test.* 供远程建复制/校验） | % | `setup-replication.sh` 的 `REPL_PASS`（03）；`MYSQL_REPL_PASS`（04） | 03-master-slave、04-cluster-binary |

| 宿主机端口 | 实例 | 方案 |
|---|---|---|
| 3306 | 裸机单机 / mysql（Docker 单机）/ mysql-master / 裸机二进制三节点（每台 3306） | 01、02、03、04 |
| 3307 | mysql-slave1 | 03 |
| 3308 | mysql-slave2 | 03 |

安全基线：`repl` 账号仅授予复制相关权限（含 04 远程配置复制所需的 `REPLICATION_SLAVE_ADMIN` 动态权限及校验用测试库权限），禁止用于业务连接；生产环境建议将 `%` 收敛为
具体网段并开启防火墙白名单；所有默认占位密码（`ChangeMe_123` / `ChangeMe_123!` / `ChangeMe_Repl_123!`）必须修改。

## 一键运维（manage.sh）

`manage.sh` 是四种形态的统一运维入口，统一接口：`./manage.sh <形态> <动作> [参数] [-y]`。

`cluster-binary`（`04-cluster-binary/`）委托 `manage-local.sh`，仅操作本机节点：`deploy / setup / status / start / stop / restart / verify / upgrade`；三台分别 `deploy`，任意一台执行 `setup` 建复制后 `verify`。
密码与 `03-master-slave/.env` 共享（`ROOT_PASS` / `REPL_PASS`），该文件由
`setup-replication.sh`、`verify.sh` 与 `manage.sh` 共同读取，改一处即全量生效。

### 用法矩阵

| 动作 | single（裸机） | docker（单容器） | ms（一主二从） |
|---|---|---|---|
| `deploy` | 检测 root 后调用 `install-mysql.sh`（已在运行则跳过） | `compose up -d` 并等 healthy | up -d → 等三库就绪 → `setup-replication.sh` → `verify.sh`，一条命令从零到主从可用 |
| `status` | `mysqladmin ping` + 版本 | 容器 ping + 版本 | 三库 ping；主库 `SHOW BINARY LOG STATUS` 摘要（`Executed_Gtid_Set`）；从库 IO/SQL/`Seconds_Behind_Source`/Last_Error，延迟超 5 秒打 `[WARN]` |
| `switchover [目标从库]` | — | — | 计划内无损主从互换（默认提升 `mysql-slave1`）：冻结旧主 → 从库追平 GTID → 提升 → 旧主与其余从库挂接新主 |
| `failover [目标从库]` | — | — | 主库已宕时的故障提升（默认 `mysql-slave1`）：确认主库不可达 → 从库回放完中继日志后提升 → 其余从库挂接；打印旧主以从库身份回归的步骤 |
| `upgrade <版本>` | 打印 yum/apt 升级路径与数据字典说明，不自动执行 | `sed` 替换 compose 镜像版本 → 重建 → 等 healthy（拒绝降级，有数据时提示先备份） | 滚动升级：mysqldump 备份 → 先升级两从库并等复制恢复 → 无损 switchover → 升级旧主 → 打印拓扑与全部版本 |
| `backup [目录]` | 本机 `mysqldump` 全量（`--single-transaction` + `--source-data=2`，不识别自动降级 `--master-data=2`） | 容器内 dump + 宿主机落盘，默认目录 `mysql/backups/` | 在从库上执行以不影响主库（两从库均不可达才回退主库） |
| `verify` | `db_health_check` 表读写往返 | `db_health_check` 表读写往返 | 初始拓扑调用现有 `verify.sh`；切换后自动按当前拓扑做同等数据核对 |

### 典型示例

```bash
./manage.sh ms deploy                        # 一条命令部署一主二从并完成数据验证
./manage.sh ms status                        # 三库与复制状态（延迟 > 5 秒告警）
./manage.sh ms switchover                    # 计划内无损切换（默认提升 mysql-slave1）
./manage.sh ms switchover mysql-slave2 -y    # 指定目标从库并跳过确认
./manage.sh ms failover                      # 主库宕机后故障提升 mysql-slave1
./manage.sh ms upgrade 8.4.13 -y            # 主从滚动升级（先从后主 + 中途无损切换）
./manage.sh docker upgrade 8.4.13 -y        # 单机容器换镜像升级
./manage.sh ms backup /data/mysql-bak       # 从库上全量备份
./manage.sh single upgrade 8.4.13           # 打印裸机升级步骤（不自动执行）
sudo MYSQL_CLUSTER_NODES="mysql1=IP1,mysql2=IP2,mysql3=IP3" ./manage.sh cluster-binary deploy  # 三台分别执行
./manage.sh cluster-binary setup            # 任意一台建立 GTID 复制
./manage.sh cluster-binary verify           # 校验复制状态与主从数据同步
```

### -y 说明

`switchover` / `failover` / `upgrade` 为破坏性动作，默认需要交互输入 `yes` 确认；
附加 `-y`（或 `--yes`）跳过确认，适用于自动化脚本与 CI 流水线。其余动作不涉及确认。

### 切换期间的应用连接提示

- `switchover` / `failover` 完成后，脚本会打印新拓扑（谁是主、谁是从）；应用的写连接必须
  立即切到新主。新主对应的宿主机端口以容器名为准：`mysql-master=3306`、
  `mysql-slave1=3307`、`mysql-slave2=3308`（例如提升 `mysql-slave1` 后应连宿主 `3307`）。
- switchover 切换瞬间旧主已被置 `super_read_only=ON`，尚未切走的写入会报
  `The MySQL server is running with the --super-read-only option` 错误；若应用固定连接 3306，
  建议调整 compose 端口映射，或引入 MySQL Router / ProxySQL 提供固定入口。
- failover 后原主库恢复**不要直接接管**（避免双写），按脚本打印的步骤以从库身份回归；
  若原主库 GTID 比新主多出事务，需以新主备份重建。

