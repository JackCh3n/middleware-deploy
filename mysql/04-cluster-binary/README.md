# MySQL 8.4 LTS / 5.7.44 兼容分支裸机二进制一主二从 GTID 复制集群（04-cluster-binary）

本目录提供 MySQL 的**多机裸机复制集群方案**：三台独立机器/虚机，每台安装 MySQL 服务端并通过 systemd（`mysqld`/`mysql`）托管；第 1 台节点 `mysql1` 为 **master**（可写），第 2、3 台 `mysql2`/`mysql3` 为 **slave**（`read_only=ON`），基于 GTID 自动定位建立一主二从异步复制。三台节点 `server-id` 依次为 `1/2/3`。默认安装 **MySQL 8.4 LTS（8.4.13）**，并支持 `MYSQL_VERSION=5.7.44` 启用 **MySQL 5.7.44 兼容分支**（5.7 最终版，2023-10-31 已 EOL，仅用于存量系统兼容；仅 EL7 x86_64 官方 YUM 源自动安装）。

- 与 `03-master-slave/` 的区别：`03-master-slave` 是单机 3 容器 Docker Compose 演示形态；本目录是**三台机器、每台 1 个 systemd MySQL 服务**的真实多机裸机形态；
- 这是**主从复制 + 读写分离/读扩展/手工容灾**方案，**不是自动故障转移集群**（无 Group Replication/MGR、无自动选主）；生产切换需按预案人工/脚本执行（见第 8 节）；
- 默认端口 `3306/tcp`（三台相同），每台仅允许应用网段访问 3306、三台节点间放通 3306 用于复制；
- root 仅本机访问；每台安装脚本创建 `repl@'%'` 账号（8.x：`REPLICATION SLAVE`/`REPLICATION CLIENT`/`REPLICATION_SLAVE_ADMIN`/`PROCESS`；5.7 无 `REPLICATION_SLAVE_ADMIN`，改为 `SUPER` + `REPLICATION SLAVE`/`REPLICATION CLIENT`/`PROCESS`；均含 `db_repl_test.*` 权限），供复制、`setup-replication.sh` 远程配置复制与 `verify.sh` 校验。

## 1. 架构

```text
        ┌──────────────────── 3 台机器（每台 1 个 MySQL 节点，systemd 托管）────────────────────┐
        │                                                                                    │
        │   mysql1（IP1，master）        mysql2（IP2，slave）        mysql3（IP3，slave）       │
        │   ┌────────────────────┐     ┌────────────────────┐     ┌────────────────────┐      │
        │   │ systemd: mysqld    │     │ systemd: mysqld    │     │ systemd: mysqld    │      │
        │   │ MySQL 8.4 LTS      │────▶│ MySQL 8.4 LTS      │     │ MySQL 8.4 LTS      │      │
        │   │ server-id=1        │ GTID│ server-id=2        │     │ server-id=3        │      │
        │   │ read_only=OFF      │复制 │ read_only=ON       │◀────│ read_only=ON       │      │
        │   │ 3306/tcp           │     │ 3306/tcp           │ GTID│ 3306/tcp           │      │
        │   │ /var/lib/mysql     │     │ /var/lib/mysql     │复制 │ /var/lib/mysql     │      │
        │   └─────────┬──────────┘     └─────────┬──────────┘     └─────────┬──────────┘      │
        │             ▲                          ▲                          ▲               │
        │             └──── 应用写：master:3306；应用读：slave1/slave2:3306（或经 LB/Proxy）────┘ │
        └────────────────────────────────────────────────────────────────────────────────────┘
```

设计要点：

- 配置模板统一启用 `log_bin=binlog`、`binlog_format=ROW`、`binlog_row_image=FULL`、`sync_binlog=1`、`innodb_flush_log_at_trx_commit=1`、`gtid_mode=ON`、`enforce_gtid_consistency=ON`；
- 从库额外设置 `read_only=ON`、`relay_log=relay-bin`、`relay_log_recovery=ON`、`replica_parallel_workers=4`（5.7 安装时自动改写为 `slave_parallel_workers=4` + `slave_parallel_type=LOGICAL_CLOCK`）；
- 复制搭建使用 `CHANGE REPLICATION SOURCE TO SOURCE_HOST=主节点IP, SOURCE_USER='repl', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;`（GTID 自动定位，支持 `caching_sha2_password` 公钥获取）；5.7 分支自动使用 `CHANGE MASTER TO MASTER_HOST=... MASTER_AUTO_POSITION=1; START SLAVE;`（认证插件 `mysql_native_password`，不使用 `--get-server-public-key`）；
- 节点顺序即角色：`MYSQL_CLUSTER_NODES` 第 1 个节点为 master，第 2/3 个为 slave。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-mysql-node.sh` | 单节点安装脚本：节点解析/本机识别（确定角色与 server-id）→ OS 识别与 MySQL 安装（支持 `MYSQL_VERSION=5.7.44`，仅 EL7 x86_64）→ 安装配置模板（master/slave 差异，5.7 自动改写兼容参数）→ 设置 root 密码 → 创建 `repl@'%'` 账号 → 保存 `cluster.env`/`cluster-secret.env` → 启动并验证 |
| `my-cluster.cnf.tpl` | MySQL 节点配置模板（端口、datadir、socket、user、pid-file、log-error、server-id、GTID/binlog、read_only、内存参数） |
| `setup-replication.sh` | 复制搭建脚本（三台安装完成后在任意一台执行一次）：检查三节点 repl 连通/GTID/server-id/read_only → 在两个从库配置 `CHANGE REPLICATION SOURCE`（5.7 为 `CHANGE MASTER TO`）并 `START REPLICA`/`START SLAVE` → 等待 IO/SQL 线程均为 Yes |
| `verify.sh` | 验证脚本：三节点 repl 连通与配置检查、两个从节点 IO/SQL=Yes 且 `Auto_Position=1`（5.7 使用 `SHOW SLAVE STATUS` 字段）、主库写测试行并等待两从库同步出现该标记行 |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/setup/status/start/stop/restart/verify/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04/24.04），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通 `3306/tcp`（复制与校验），应用网段按需访问 master（写）与 slaves（读）的 `3306/tcp`；
3. 三台机器都放置本目录（`install-mysql-node.sh`、`my-cluster.cnf.tpl`、`setup-replication.sh`、`verify.sh` 等）；
4. 确定三台机器可达 IP，例如 `192.168.10.61/62/63`（**第 1 个必须是 master**），节点列表三台一致：
   ```bash
   MYSQL_CLUSTER_NODES="mysql1=192.168.10.61,mysql2=192.168.10.62,mysql3=192.168.10.63"
   ```
5. 密码要求：MySQL 社区版默认启用 `validate_password` MEDIUM 策略（长度 ≥8，且包含大写、小写、数字、特殊字符）。
   - `MYSQL_ROOT_PASS` 默认占位 `ChangeMe_123!`（满足策略），**生产必须修改**；
   - `MYSQL_REPL_PASS` 默认占位 `ChangeMe_Repl_123!`，**生产必须修改**；
   - 两密码仅支持字符集 `字母/数字/._@%+=:,!/-`；三台必须一致；
6. 系统版本分支：
   - EL8/EL9、Ubuntu 22.04/24.04：安装 MySQL 8.4 LTS 官方源（与 `01-standalone` 一致）；
   - EL7、Ubuntu 20.04：默认自动回退 MySQL 8.0 兼容分支（已 EOL，仅存量系统过渡）；
   - `MYSQL_VERSION=5.7.44`：安装 MySQL 5.7.44 兼容分支，仅 **EL7 x86_64** 官方 YUM 源支持（EL8/EL9、Ubuntu 会报错退出；Kylin V10 需显式 `MYSQL_EL_REPO_MAJOR=7` 尝试）；5.7 已 EOL，仅存量兼容；
   - 银河麒麟 V10：默认使用 MySQL 8.4 的 `el/8` 源（可用 `MYSQL_EL_REPO_MAJOR=7|8|9` 覆盖），如环境不兼容请在离线镜像/手工安装 MySQL 后重跑脚本；
7. 离线环境：可提前在本地配置 MySQL yum/apt 镜像源，或先安装好 MySQL 服务端再执行脚本（已安装服务端时脚本跳过软件源配置）。官方下载地址见下方 3.1，离线请按目标系统架构准备本地镜像或安装包。

### 3.1 官方下载地址与架构支持

- 官方下载页：`https://dev.mysql.com/downloads/mysql/`
- 官方仓库页面：YUM `https://dev.mysql.com/downloads/repo/yum/`、APT `https://dev.mysql.com/downloads/repo/apt/`
- 官方 Linux Generic 通用包（**同时提供 x86_64 与 ARM64/aarch64**；需 glibc 2.28+）：

| 架构 | 文件名 | 官方直链 | 大小 | MD5（官方 `.md5`） |
| --- | --- | --- | --- | --- |
| x86_64 | `mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `834,116,500` 字节 | `a9df9b2879009eb0bfdb9ece3315a3b1` |
| ARM64（aarch64） | `mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `823,781,920` 字节 | `93961907cdc7b106e5082399ce13ad54` |

- 官方源直链与仓库：
  - EL8 社区源 RPM：`https://dev.mysql.com/get/mysql84-community-release-el8-3.noarch.rpm`
  - EL9 社区源 RPM：`https://dev.mysql.com/get/mysql84-community-release-el9-4.noarch.rpm`
  - EL7 兼容源 RPM（8.0，已 EOL）：`https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm`
  - 5.7 兼容源 RPM（EL7 x86_64，5.7.44，已 EOL）：`https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm`
  - YUM 8.4 仓库：`https://repo.mysql.com/yum/mysql-8.4-community/el/8/`、`.../el/9/`（均有 `x86_64/` 与 `aarch64/` 目录；Kylin V10 默认使用 `el/8`）
  - YUM 5.7 仓库：`https://repo.mysql.com/yum/mysql-5.7-community/el/7/x86_64/`（仅 EL7 x86_64，最终版 `5.7.44-1.el7`）
  - MySQL 5.7.44 Generic 包（仅 x86_64，glibc 2.12+）：`https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz`（694,785,800 字节，MD5 `d7c8436bbf456e9a4398011a0c52bc40`；无 aarch64 通用包）
  - APT GPG 公钥：`https://repo.mysql.com/RPM-GPG-KEY-mysql-2025`；APT 8.4 仓库：`https://repo.mysql.com/apt/ubuntu`（`jammy`/`noble` 的 `mysql-8.4-lts` 组件，**当前仅提供 `amd64` 包，`binary-arm64` 不存在**）
- 架构支持：
  - EL8/EL9 x86_64 与 aarch64：官方 YUM 源均可用；
  - 银河麒麟 V10（x86_64/aarch64）：默认 `el/8` 官方源（`MYSQL_EL_REPO_MAJOR=7|8|9` 可调）；
  - Ubuntu 22.04/24.04 x86_64：官方 APT 源可用；
  - Ubuntu 22.04/24.04 ARM64：官方 APT 仓库未提供 aarch64 包，脚本会提前报错退出；请使用上表 `aarch64` Generic 通用包手动部署（或用 EL8/EL9 aarch64 节点）；
  - EL7、Ubuntu 20.04：脚本默认自动回退 MySQL 8.0 兼容分支（已 EOL，仅存量系统过渡）；
  - EL7 x86_64：可用 `MYSQL_VERSION=5.7.44` 安装 MySQL 5.7.44（已 EOL，仅存量兼容；EL7 aarch64 不支持 5.7.44）。

## 4. 三台部署与建立复制

### 4.1 安装每台节点

在三台机器分别执行（`MYSQL_CLUSTER_NODES`、密码三台完全一致，脚本按本机 IP 自动识别 `mysql1/mysql2/mysql3`）：

```bash
cd mysql/04-cluster-binary
sudo MYSQL_CLUSTER_NODES="mysql1=192.168.10.61,mysql2=192.168.10.62,mysql3=192.168.10.63" \
     MYSQL_ROOT_PASS="满足策略的root强口令" \
     MYSQL_REPL_PASS="满足策略的repl强口令" \
     bash install-mysql-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo MYSQL_CLUSTER_NODES="..." MYSQL_NODE_NAME=mysql1 \
     MYSQL_ROOT_PASS="..." MYSQL_REPL_PASS="..." \
     bash install-mysql-node.sh
```

也可通过统一入口（等价）：

```bash
sudo MYSQL_CLUSTER_NODES="mysql1=...,mysql2=...,mysql3=..." \
     MYSQL_ROOT_PASS="..." MYSQL_REPL_PASS="..." \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、模板、`MYSQL_CLUSTER_NODES`（恰好 3 个 `name=IPv4`）、密码格式；按本机 IP 匹配节点，按顺序得到 `server-id`（1/2/3）与角色（master/slave）；
2. 识别 OS 并安装 MySQL 服务端（默认 8.4.13；`MYSQL_VERSION=5.7.44` 时安装 5.7.44，仅 EL7 x86_64；已安装则跳过安装，但 5.7 分支会校验已装版本）；
3. 停止旧服务，备份并写入节点配置（EL：`/etc/my.cnf`；Ubuntu：`/etc/mysql/mysql.conf.d/zz-middleware-cluster.cnf`），确保权限 `0644`（避免 world-writable 被 MySQL 忽略）；5.7 自动把 `binlog_expire_logs_seconds` 改写为 `expire_logs_days = 7`、`replica_parallel_workers` 改写为 `slave_parallel_workers = 4` + `slave_parallel_type = LOGICAL_CLOCK`；
4. 启动服务并 wait `mysqladmin ping`；
5. 初始化/校验 `root@localhost` 密码：优先用 `MYSQL_ROOT_PASS` 登录校验；首次安装从配置的 `log-error` 文件（EL/Kylin：`/var/log/mysqld.log`；Ubuntu：`/var/log/mysql/error.log`）读取临时密码执行 `ALTER USER`；Ubuntu 等默认 `auth_socket` 环境则通过本地 socket 免密执行 `ALTER USER ... IDENTIFIED WITH caching_sha2_password`（5.7 为 `mysql_native_password`）；
6. 创建/同步 `repl@'%'` 账号并授予复制、复制管理和校验权限（8.x 含 `REPLICATION_SLAVE_ADMIN` 动态权限，供 `setup-replication.sh` 远程执行 `STOP/CHANGE/START REPLICA`；5.7 改为授予 `SUPER` + `REPLICATION SLAVE/CLIENT/PROCESS`），验证本机 TCP 登录；
7. 写入 `/etc/mysql/cluster.env`（角色、server-id、节点列表、`MYSQL_MAJOR`、`MYSQL_SERVER_VERSION`（短版本号）等）与 `/etc/mysql/cluster-secret.env`（0600 root:root，保存 root/repl 密码）；
8. 打印角色与后续步骤。

### 4.1.1 MySQL 5.7.44 兼容分支

```bash
cd mysql/04-cluster-binary
sudo MYSQL_VERSION=5.7.44 \
     MYSQL_CLUSTER_NODES="mysql1=192.168.10.61,mysql2=192.168.10.62,mysql3=192.168.10.63" \
     MYSQL_ROOT_PASS="满足策略的root强口令" \
     MYSQL_REPL_PASS="满足策略的repl强口令" \
     bash install-mysql-node.sh
# 三台都安装完成后，任意一台：
sudo bash setup-replication.sh && bash verify.sh
```

- 仅 **EL7 x86_64** 官方 YUM 源支持自动安装 5.7.44（`mysql57-community-release-el7-11` + `mysql-community-server-5.7.44`）；EL8/EL9、Ubuntu 会报错退出，请改用 Docker 形态 `mysql:5.7.44`（架构以 `docker manifest inspect mysql:5.7.44` 为准）或按 3.1 手工部署 Generic 包；Kylin V10 需显式 `MYSQL_EL_REPO_MAJOR=7` 才尝试；
- 5.7 无 `REPLICATION_SLAVE_ADMIN`，`repl` 额外授予 `SUPER`（远程 `CHANGE MASTER TO`/`START SLAVE` 需要），生产务必限制 3306 来源；
- 5.7 复制/状态语法：`CHANGE MASTER TO ... MASTER_AUTO_POSITION=1`、`START SLAVE`、`SHOW SLAVE STATUS`（字段 `Slave_IO_Running`/`Slave_SQL_Running`/`Master_Host`/`Seconds_Behind_Master`）；`setup-replication.sh`、`verify.sh`、`manage-local.sh` 均按 `cluster.env` 的 `MYSQL_MAJOR=5.7` 自动切换，无需手工改脚本；
- 5.7 已于 2023-10-31 EOL；不支持 5.7 -> 8.4 直接原地升级（需经 8.0 中转或备份导入新实例）。

### 4.2 建立 GTID 复制（三台安装完成后只执行一次）

在**任意一台**节点以 root 执行（脚本读取 `cluster.env` 与 `cluster-secret.env`，通过 `repl@'%'` 远程连接三节点）：

```bash
sudo bash setup-replication.sh
# 或
sudo ./manage.sh cluster-binary setup
```

脚本会：

1. 检查三节点 `repl` 账号连通性；
2. 检查三节点 `server_id=1/2/3`、`gtid_mode=ON`、`log_bin=1`、master `read_only=0`、slave `read_only=1`；
3. 在两个从库执行 `STOP REPLICA; RESET REPLICA ALL; CHANGE REPLICATION SOURCE TO SOURCE_HOST='<masterIP>', SOURCE_PORT=3306, SOURCE_USER='repl', SOURCE_PASSWORD='...', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;`（已正常运行时跳过重建；5.7 分支自动改用 `STOP SLAVE; RESET SLAVE ALL; CHANGE MASTER TO MASTER_HOST=..., MASTER_PORT=..., MASTER_USER='repl', MASTER_PASSWORD='...', MASTER_AUTO_POSITION=1; START SLAVE;`）；
4. 等待并确认两个从库 `Replica_IO_Running=Yes`、`Replica_SQL_Running=Yes`（5.7 为 `Slave_IO_Running`/`Slave_SQL_Running`），打印复制状态摘要。

### 4.3 验证

```bash
sudo bash verify.sh
# 或
sudo ./manage.sh cluster-binary verify
```

验证脚本检查：

1. 三节点 `repl` 可连接；`server_id` 依次为 1/2/3、`gtid_mode=ON`、`log_bin=1`、主库 `read_only=0`、从库 `read_only=1`；
2. 两个从库 `Replica_IO_Running=Yes`、`Replica_SQL_Running=Yes`、`Source_Host` 为主节点 IP、`Auto_Position=1`（5.7 字段为 `Slave_IO_Running`/`Slave_SQL_Running`/`Master_Host`）；
3. 主库创建 `db_repl_test.t_cluster_verify` 并插入唯一 `token` 行；
4. 轮询等待（默认 60 秒）两个从库均查询到该 `token` 行，证明 GTID 复制数据一致。

> 说明：验证会在 `db_repl_test.t_cluster_verify` 追加测试行，可重复执行；不会清理该测试库（与 `03-master-slave` 验证风格一致）。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `MYSQL_CLUSTER_NODES` | 无（必填，或复用 `/etc/mysql/cluster.env`） | `mysql1=IP1,mysql2=IP2,mysql3=IP3`，第 1 个为 master，后两个为 slave；三台一致 |
| `MYSQL_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `MYSQL_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `MYSQL_PORT` | `3306` | MySQL 端口（三台一致） |
| `MYSQL_ROOT_PASS` | 已有 secret 值，否则 `ChangeMe_123!` | root@localhost 密码，需满足 validate_password 策略；生产必须修改 |
| `MYSQL_REPL_PASS` | 已有 secret 值，否则 `ChangeMe_Repl_123!` | repl@'%' 密码，需满足策略；三台一致；生产必须修改 |
| `MYSQL_VERSION` | `8.4.13` | 目标版本：`8.4.13`（默认，EL7/Ubuntu 20.04 自动回退 8.0）或 `5.7.44`（5.7 兼容分支，仅 EL7 x86_64） |
| `MYSQL_BUFFER_POOL` | `512M` | `innodb_buffer_pool_size`，生产按内存调整（建议物理内存 50%） |
| `MYSQL_EL_REPO_MAJOR` | Kylin V10 默认 `8` | 银河麒麟 V10 使用的 MySQL 官方仓库主版本（7/8/9） |
| `WAIT_TIMEOUT` | `120` | 等待安装后 MySQL 就绪超时（秒） |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/etc/my.cnf`（EL/Kylin）或 `/etc/mysql/mysql.conf.d/zz-middleware-cluster.cnf`（Ubuntu） | 节点配置（0644 root:root），包含 `server-id`、`gtid_mode=ON`、`log_bin`、`read_only`、`user=mysql`、`pid-file`、`log-error`、GTID 相关参数与内存/慢日志配置 |
| `/etc/mysql/cluster.env` | 本节点集群元数据（0640 root:root）：节点列表、节点名/IP、角色、server-id、端口、主节点名/IP、`MYSQL_MAJOR`（5.7/8.4）、`MYSQL_SERVER_VERSION`（短版本号，如 8.4.13 / 5.7.44）、服务名、配置路径、错误日志路径（读取时兼容旧版 `MYSQL_VERSION` 全串） |
| `/etc/mysql/cluster-secret.env` | 密钥文件（0600 root:root）：`MYSQL_ROOT_PASS`、`MYSQL_REPL_PASS` |
| `/var/lib/mysql` | 数据目录（保留已有数据，重装不清空） |
| `/var/log/mysqld.log`（EL）或 `/var/log/mysql/error.log`（Ubuntu） | MySQL 错误/慢查询日志（EL 首次启动临时密码在 `mysqld.log`） |
| `/etc/systemd/system/...`（官方包内置） | 服务名：EL/Kylin 为 `mysqld`，Ubuntu 为 `mysql` |

MySQL 账号说明：

| 账号 | 来源主机 | 权限 | 用途 |
| --- | --- | --- | --- |
| `root@localhost` | 本机 | 全部权限 | 本地运维管理（密码 `MYSQL_ROOT_PASS`） |
| `repl@'%'` | 任意 | 8.x：`REPLICATION SLAVE`、`REPLICATION CLIENT`、`REPLICATION_SLAVE_ADMIN`、`PROCESS`（全局）；5.7：`REPLICATION SLAVE`、`REPLICATION CLIENT`、`PROCESS`、`SUPER`（全局）；均含 `db_repl_test.*` 全部权限 | 从库复制账号 + `setup-replication.sh` 远程复制管理 + `verify.sh` 校验账号；`REPLICATION_SLAVE_ADMIN`（5.7 为 `SUPER`）属于复制管理权限，生产必须限制 3306 来源为集群/运维网段 |

## 7. 日常运维

统一运维入口（本机节点，root）：

```bash
./manage.sh cluster-binary status          # systemd 状态、mysqladmin ping、角色与复制状态
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary setup           # 建立一主二从 GTID 复制
./manage.sh cluster-binary verify          # 集群级验证
./manage.sh cluster-binary upgrade 8.4.13  # 打印逐节点主从滚动升级步骤
```

手动常用命令：

```bash
# 本机登录（读取密钥文件中的 root 密码）
ROOT_PASS="$(grep '^MYSQL_ROOT_PASS=' /etc/mysql/cluster-secret.env | cut -d= -f2-)"
mysql -uroot -p"${ROOT_PASS}"

# 查看三节点复制状态（任意一台，repl 账号远程连接）
REPL_PASS="$(grep '^MYSQL_REPL_PASS=' /etc/mysql/cluster-secret.env | cut -d= -f2-)"
mysql -h IP2 -P 3306 -urepl -p"${REPL_PASS}" --get-server-public-key -e 'SHOW REPLICA STATUS\G'
mysql -h IP1 -P 3306 -urepl -p"${REPL_PASS}" --get-server-public-key -e 'SHOW BINARY LOG STATUS\G'
# 5.7 分支：去掉 --get-server-public-key，改用 SHOW SLAVE STATUS\G / SHOW MASTER STATUS\G
mysql -h IP2 -P 3306 -urepl -p"${REPL_PASS}" -e 'SHOW SLAVE STATUS\G'

# 主库写、从库读验证
mysql -h IP1 -P 3306 -urepl -p"${REPL_PASS}" --get-server-public-key -e 'SELECT @@server_id, @@read_only;'
mysql -h IP2 -P 3306 -urepl -p"${REPL_PASS}" --get-server-public-key -e 'SELECT @@server_id, @@read_only;'

systemctl status mysqld          # EL/Kylin
systemctl status mysql           # Ubuntu
journalctl -u mysqld -n 100 --no-pager
```

### 8. 故障切换与安全注意事项

- **手工切换（示例，非自动）**：主库故障时，选择延迟最小的从库（`SHOW REPLICA STATUS\G` 确认 `Seconds_Behind_Source` 与 `Executed_Gtid_Set`），在该从库执行 `STOP REPLICA; RESET REPLICA ALL; SET PERSIST read_only=OFF;` 提升为新主，并将其他从库重新指向新主（`CHANGE REPLICATION SOURCE TO SOURCE_HOST='新主IP', SOURCE_USER='repl', SOURCE_PASSWORD='...', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;`）；原主恢复后作为从库重新加入。切换前务必确认数据追平并更新应用连接/负载均衡指向；
- **不是自动故障转移**：本方案为异步主从复制，不提供自动选主、防脑裂与强一致；对 RPO/RTO 要求高的生产环境建议使用 MySQL InnoDB Cluster（Group Replication + MySQL Shell/Router）、MHA/Orchestrator 等方案并做定期切换演练；
- **密码与权限**：默认占位密码必须修改；`cluster-secret.env` 保持 `0600 root:root`；`repl@'%'` 用于复制、复制管理与校验（含 `REPLICATION_SLAVE_ADMIN` 动态权限，可执行复制启停/重建），不要给业务复用，生产必须限制 3306 来源为集群节点与运维网段并定期轮换密码（修改后需同步更新从库 `SOURCE_PASSWORD`）；
- **账号复制**：安装脚本会在每台节点创建相同的 `repl@'%'` 账号，建立复制后主库后续账号/授权 DDL 会复制到从库；不要在从库手工写入业务数据（`read_only=ON` 可防普通账号误写）；
- **端口与网络**：`3306/tcp` 仅应用与节点内网放通，**不要暴露公网**；主从之间要求时间同步（chrony/NTP）；
- **备份与升级**：升级/重装前备份数据（`mysqldump --all-databases --single-transaction --source-data=2` 或物理备份）与 `/etc/my.cnf`、`/etc/mysql`；跨大版本升级前核对 MySQL 官方升级路径；EL7/Ubuntu 20.04 的 8.0 分支已 EOL，建议尽快迁移 8.4 LTS；5.7.44 为 5.7 最终版（2023-10-31 EOL），不支持 5.7 -> 8.4 直接原地升级（需经 8.0 中转或备份导入新实例），且 5.7 不支持 `SET PERSIST` / `CHANGE REPLICATION SOURCE`，手工切换时请使用 `STOP SLAVE; RESET SLAVE ALL; SET GLOBAL read_only=OFF;` 与 `CHANGE MASTER TO`。