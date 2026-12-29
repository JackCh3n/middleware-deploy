# MySQL 8.4 LTS / 5.7.44 兼容分支运维子方案

本目录为中间件运维项目的 MySQL 子方案，提供四种部署形态，由浅入深覆盖单机交付到读扩展容灾；默认版本为 **MySQL 8.4 LTS（8.4.13）**，并支持通过 `MYSQL_VERSION=5.7.44` 启用 **MySQL 5.7.44 兼容分支**（5.7 最终版，2023-10-31 已 EOL，仅用于存量系统兼容）。各形态的完整部署/验证/运维文档已按目录拆分：

| 形态 | 目录 | 适用场景 | 一句话验证 |
|---|---|---|---|
| 裸机单机（社区源 yum/apt） | [`01-standalone/`](01-standalone/README.md) | 物理机/虚机直接安装，性能与内核参数完全可控 | `mysqladmin -uroot -p'密码' ping` |
| Docker 单机 | [`02-docker/`](02-docker/README.md) | 快速交付、环境隔离、便于升级与回滚 | `docker exec mysql mysqladmin ping -h127.0.0.1 -uroot -p'密码'` |
| 一主二从 GTID 复制（Docker） | [`03-master-slave/`](03-master-slave/README.md) | 读写分离、读扩展、手工容灾切换演练 | `bash verify.sh` 输出「主从复制验证通过」 |
| 一主二从 GTID 复制（裸机二进制） | [`04-cluster-binary/`](04-cluster-binary/README.md) | 三台独立服务器、不使用 Docker 的生产多机形态 | 任意一台 `bash verify.sh` 输出「主从复制验证通过」 |

> **版本基线（2026-12）**：Docker 镜像与裸机主路径统一 **MySQL 8.4 LTS（当前 8.4.13）**。
> MySQL 8.0 已于 **2026-04-30 EOL**（最终版 8.0.46），仅作为旧系统兼容分支保留：
> - **EL7**：官方 `mysql84` 仓库自 8.4.11 起不再支持 EL7（EL7 仓库止步 8.4.10），安装脚本在 EL7 上自动走 `mysql80` 兼容源安装 8.0.46 并给出告警；建议升级系统到 EL8/EL9 后使用 8.4 LTS；
> - **Ubuntu 20.04(focal)**：官方 APT 源未提供 `mysql-8.4-lts` 组件，脚本保留发行版 `mysql-server` 8.0 兼容分支；Ubuntu 22.04(jammy)/24.04(noble) x86_64 自动添加 `repo.mysql.com` 的 `mysql-8.4-lts` 源安装 8.4.13；
> - **8.4 兼容提示**：默认禁用 `mysql_native_password`（本方案统一使用 `caching_sha2_password`）；`SHOW MASTER STATUS` 已移除，改用 `SHOW BINARY LOG STATUS`（`manage.sh` 已适配）；半同步复制插件统一使用 `semisync_source.so` / `semisync_replica.so`。
>
> **5.7.44 兼容分支（可选，`MYSQL_VERSION=5.7.44`）**：MySQL 5.7 已于 **2023-10-31 EOL**，5.7.44 是 5.7 最终版，仅用于存量系统过渡。
> - **Docker 形态（02-docker / 03-master-slave）**：`MYSQL_VERSION=5.7.44` 自动叠加 `docker-compose.5.7.yml`，镜像固定 `mysql:5.7.44`，配置使用 `conf/my-5.7.cnf` 或 `conf/5.7/*.my.cnf`；
> - **裸机形态（01-standalone / 04-cluster-binary）**：5.7.44 官方 YUM 源仅提供 **EL7 x86_64**（`mysql57-community-release-el7-11` + `mysql-community-server-5.7.44`）；EL8/EL9、Kylin（除非显式 `MYSQL_EL_REPO_MAJOR=7` 尝试）、Ubuntu 等请使用 Docker 形态或按子目录 README 手工部署官方 Generic 包；
> - **主要差异**：5.7 不支持 `binlog_expire_logs_seconds`（改用 `expire_logs_days`）、`replica_parallel_workers`（改用 `slave_parallel_workers` + `slave_parallel_type=LOGICAL_CLOCK`）、`caching_sha2_password`（使用 `mysql_native_password`）、`CHANGE REPLICATION SOURCE TO` / `START REPLICA` / `SHOW REPLICA STATUS`（使用 `CHANGE MASTER TO` / `START SLAVE` / `SHOW SLAVE STATUS`）、`SET PERSIST`、`--get-server-public-key`；`04-cluster-binary` 的 `repl` 账号在 5.7 下额外授予 `SUPER`（远程 `CHANGE MASTER TO` 需要）；
> - **升级限制**：5.7 与 8.4 数据目录不兼容，不支持 5.7 -> 8.4 直接原地升级（需经 8.0 中转或备份导入新实例），`manage.sh upgrade` 会拒绝此类操作。

## 1. 官方下载地址与架构支持

- 官方下载页：`https://dev.mysql.com/downloads/mysql/`
- 官方仓库页面：
  - YUM 仓库：`https://dev.mysql.com/downloads/repo/yum/`
  - APT 仓库：`https://dev.mysql.com/downloads/repo/apt/`
- 官方 Docker 镜像页：`https://hub.docker.com/_/mysql`（本方案固定镜像 `mysql:8.4.13`，禁止 `latest`；官方多架构镜像，提供 `linux/amd64` 与 `linux/arm64` 变体，可用 `docker manifest inspect mysql:8.4.13` 确认）
- 官方 Linux Generic 通用包（**同时提供 x86_64 与 ARM64/aarch64**；需 glibc 2.28+）：

| 架构 | 文件名 | 官方直链 | 大小 | MD5（官方 `.md5`） |
| --- | --- | --- | --- | --- |
| x86_64 | `mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `834,116,500` 字节 | `a9df9b2879009eb0bfdb9ece3315a3b1` |
| ARM64（aarch64） | `mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `823,781,920` 字节 | `93961907cdc7b106e5082399ce13ad54` |

> 校验文件示例：`https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz.md5`（aarch64 同理为 `.tar.xz.md5`）。
> 注：`install-mysql.sh` / `install-mysql-node.sh` 通过 MySQL 官方 YUM/APT 源安装服务端，不自动解压 Generic tarball；离线且无本地源时，可提前准备内网源/已安装服务端，或手工部署 Generic 包后复用本目录配置与验证方案。

**MySQL 5.7.44 官方 Generic 包（仅 x86_64，glibc 2.12+；无 aarch64 通用包）**：

| 架构 | 文件名 | 官方直链 | 大小 | MD5（官方 `.md5`） |
| --- | --- | --- | --- | --- |
| x86_64 | `mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz` | `https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz` | `694,785,800` 字节 | `d7c8436bbf456e9a4398011a0c52bc40` |

> 校验文件：`https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz.md5`。
> 5.7 官方 APT 仓库仅支持 Ubuntu bionic 且止步 5.7.42，不提供 5.7.44；官方 5.7 YUM 仓库仅 EL7 x86_64。
> **aarch64（银河麒麟 V10 等 ARM64）**：官方无 5.7.44 aarch64 二进制包。仓库提供源码编译指南 [`01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md`](01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md)（Kylin V10 aarch64 64KB 页实测），并已固化为 CI 构建 `mysql-5.7.44-linux-aarch64.tar.gz`（GitHub Actions `mysql-5.7.44-aarch64.yml` 的 Release `mysql-5.7.44-aarch64` / Actions 制品，CNB `mysql-5-7-44-aarch64-binaries` commit 附件），下载解压到 `/data/mysql/5.7.44/mysql` 后按文档第 8~10 节部署，无需目标机编译。

### 官方源直链

| 项目 | 地址 |
| --- | --- |
| MySQL 8.4 社区源 RPM（EL8） | `https://dev.mysql.com/get/mysql84-community-release-el8-3.noarch.rpm` |
| MySQL 8.4 社区源 RPM（EL9） | `https://dev.mysql.com/get/mysql84-community-release-el9-4.noarch.rpm` |
| MySQL 8.0 社区源 RPM（EL7 兼容分支，已 EOL） | `https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm` |
| MySQL 5.7 社区源 RPM（EL7 x86_64，5.7.44 兼容分支，已 EOL） | `https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm` |
| YUM 8.4 仓库 | `https://repo.mysql.com/yum/mysql-8.4-community/el/8/`、`.../el/9/`（均含 `x86_64/` 与 `aarch64/` 子目录；Kylin V10 默认 `el/8`） |
| YUM 5.7 仓库 | `https://repo.mysql.com/yum/mysql-5.7-community/el/7/x86_64/`（仅 EL7 x86_64，最终版 `5.7.44-1.el7`） |
| APT GPG 公钥 | `https://repo.mysql.com/RPM-GPG-KEY-mysql-2025` |
| APT 8.4 仓库 | `https://repo.mysql.com/apt/ubuntu`（`jammy`/`noble` 的 `mysql-8.4-lts` 组件；当前仅提供 `amd64` 包，`binary-arm64` 不存在） |

### 架构支持矩阵

> 下表针对裸机包管理器安装脚本（`01-standalone/install-mysql.sh`、`04-cluster-binary/install-mysql-node.sh`）。Docker 形态（`02-docker`、`03-master-slave`）不依赖下述 YUM/APT 架构限制，只要宿主机 Docker 支持 `arm64` 且已准备对应架构的官方多架构镜像即可。

| 操作系统 / 架构 | 安装脚本支持 | 说明 |
| --- | --- | --- |
| EL8/EL9 x86_64、aarch64 | ✅ | 通过官方 YUM 源安装 8.4 LTS；仓库同时提供 `x86_64` 与 `aarch64` |
| 银河麒麟 Kylin V10（x86_64/aarch64） | ✅ | 默认使用官方 `el/8` 源（`MYSQL_EL_REPO_MAJOR=7\|8\|9` 可调） |
| Ubuntu 22.04/24.04 x86_64 | ✅ | 官方 APT 源 `mysql-8.4-lts` 安装 8.4.13 |
| Ubuntu 22.04/24.04 ARM64 | ⚠️ 脚本不支持自动安装 | 官方 APT 仓库未提供 `mysql-8.4-lts` arm64 包（`binary-arm64` 404）；脚本会提前报错。请使用上表 `aarch64` Generic 通用包手动部署，或改用 EL8/EL9 aarch64 官方 YUM 源 |
| EL7（x86_64） | ⚠️ 8.0 兼容分支 / ✅ 5.7.44 兼容分支 | 默认走 `mysql80-community-release-el7-11` 安装 8.0.46（EOL）；设置 `MYSQL_VERSION=5.7.44` 走 `mysql57-community-release-el7-11` 安装 5.7.44（EOL，仅存量过渡） |
| EL7（aarch64） | ❌ 5.7.44 不支持 | 5.7 官方 YUM 仓库仅提供 x86_64；请使用 Docker 形态 `mysql:5.7.44`（架构以 manifest 为准）或 8.x 方案 |
| 银河麒麟 Kylin V10 aarch64（MySQL 5.7.44） | ✅ 源码编译 / CI 二进制包 | 官方无 aarch64 包；按 `01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md` 本机编译，或直接下载 CI 产出的 `mysql-5.7.44-linux-aarch64.tar.gz`（见文档第 0 节） |
| Ubuntu 20.04(focal) | ⚠️ 8.0 兼容分支 | 官方 APT 源无 `mysql-8.4-lts`，使用发行版 `mysql-server` 8.0（EOL） |
| Generic tarball（x86_64/aarch64） | 手动/离线 | 需 glibc ≥2.28（EL8/EL9、Kylin V10、Ubuntu 22.04+ 满足；CentOS 7 glibc 2.17 不适用） |

## 2. 目录结构

```text
mysql/
├── README.md                        # 本文件：总览、官方下载地址、形态对比、manage 矩阵、复制专题、安全、FAQ
├── manage.sh                        # 统一运维入口（single|docker|ms|cluster-binary）
├── 01-standalone/                   # 方案一：裸机单机
│   ├── README.md                    # 裸机安装/下载地址/参数/验证/升级/安全
│   ├── install-mysql.sh             # 双分支安装脚本（EL7/8/9、Kylin V10、Ubuntu 20.04/22.04/24.04）
│   ├── my.cnf                       # 生产调优配置（按 8G 内存规划）
│   └── mysql-5.7.44-kylin-v10-aarch64-source-build.md  # 银河麒麟 V10 aarch64 源码编译 5.7.44 指南（含 CI 二进制包）
├── 02-docker/                       # 方案二：Docker 单机
│   ├── README.md                    # 镜像下载/Compose 参数/验证/离线/升级/安全
│   ├── docker-compose.yml           # 镜像 mysql:8.4.13，容器名 mysql，端口 3306，卷 mysql-data
│   ├── docker-compose.5.7.yml       # 5.7.44 兼容覆盖（image: mysql:5.7.44 + conf/my-5.7.cnf）
│   ├── conf/my.cnf                  # 容器版精简调优配置（8.4）
│   ├── conf/my-5.7.cnf              # 容器版 5.7.44 配置（expire_logs_days）
│   └── init/01-init.sql             # 首次初始化示例（授权 + 注释版演示建表）
├── 03-master-slave/                 # 方案三：Docker 一主二从 GTID 复制
│   ├── README.md                    # 镜像下载/架构/部署/验证/故障演练/已知问题/半同步
│   ├── docker-compose.yml           # master(3306) / slave1(3307) / slave2(3308)
│   ├── docker-compose.5.7.yml       # 5.7.44 兼容覆盖（三节点 image: mysql:5.7.44 + conf/5.7）
│   ├── .env                         # ROOT_PASS / REPL_PASS（setup/verify/manage 共享）
│   ├── conf/master.my.cnf
│   ├── conf/slave1.my.cnf
│   ├── conf/slave2.my.cnf
│   ├── conf/5.7/master.my.cnf       # 5.7.44 配置（expire_logs_days / 旧半同步插件名）
│   ├── conf/5.7/slave1.my.cnf       # 5.7.44 配置（slave_parallel_workers）
│   ├── conf/5.7/slave2.my.cnf
│   ├── setup-replication.sh         # 一键建立复制（自动识别 5.7/8.x 语法）
│   └── verify.sh                    # 数据核对验证
└── 04-cluster-binary/               # 方案四：裸机二进制一主二从 GTID 复制（三台 systemd）
    ├── README.md                    # 架构/下载地址/部署/参数/验证/切换/升级/安全
    ├── install-mysql-node.sh        # 单节点安装（第 1 个节点 master，其余 slave）
    ├── my-cluster.cnf.tpl           # 集群节点配置模板
    ├── setup-replication.sh         # 任意一台执行建立 GTID 复制
    ├── verify.sh                    # 复制状态与主从数据同步校验
    └── manage-local.sh              # 本机运维入口（被 manage.sh cluster-binary 转发）
```

## 3. 形态对比、端口与账号

| 形态 | 实例/端口 | 数据目录/卷 | 复制/高可用 |
| --- | --- | --- | --- |
| 01-standalone 裸机单机 | 1 实例：3306 | `/var/lib/mysql` | 单机无复制；需定期备份 |
| 02-docker Docker 单机 | 容器 `mysql`：宿主 3306 → 容器 3306 | 卷 `mysql-data` | 单机无复制；容器自动重启 |
| 03-master-slave Docker 一主二从 | `mysql-master`:3306、`mysql-slave1`:3307、`mysql-slave2`:3308（容器内均 3306） | 卷 `mysql-master-data` / `mysql-slave1-data` / `mysql-slave2-data` | GTID 异步复制；`manage.sh ms switchover/failover` 手工切换 |
| 04-cluster-binary 裸机一主二从 | 三台各 3306（第 1 个 `MYSQL_CLUSTER_NODES` 为 master）；systemd `mysqld`/`mysql` | 各节点 `/var/lib/mysql` | GTID 异步复制；非自动故障转移，需按预案手工切换 |

| 账号 | 用途 | Host 范围 | 密码来源 | 出现方案 |
|---|---|---|---|---|
| root | 管理员 | localhost / % | 安装后设置 / `MYSQL_ROOT_PASSWORD` | 全部 |
| app | 业务读写（appdb） | % | `MYSQL_PASSWORD`；`init/01-init.sql` 另示例收敛为 SELECT/INSERT/UPDATE/DELETE | 02-docker |
| repl | 复制专用（REPLICATION SLAVE/CLIENT、PROCESS，04 额外授予 REPLICATION_SLAVE_ADMIN 与 db_repl_test.* 供远程建复制/校验） | % | `setup-replication.sh` 的 `REPL_PASS`（03）；`MYSQL_REPL_PASS`（04） | 03-master-slave、04-cluster-binary |

安全基线：`repl` 账号仅授予复制相关权限（含 04 远程配置复制所需的 `REPLICATION_SLAVE_ADMIN` 动态权限及校验用测试库权限），禁止用于业务连接；生产环境建议将 `%` 收敛为具体网段并开启防火墙白名单；所有默认占位密码（`ChangeMe_123` / `ChangeMe_123!` / `ChangeMe_Repl_123!`）必须修改。**5.7.44 兼容分支**下 `04-cluster-binary` 因 5.7 无 `REPLICATION_SLAVE_ADMIN`，`repl` 会额外授予 `SUPER`（远程 `CHANGE MASTER TO`/`START SLAVE` 需要），请务必限制 3306 来源并规划迁移到 8.4。

## 4. 快速开始

```bash
# 01-standalone 裸机单机（先修改脚本顶部 MYSQL_ROOT_PASS）
cd mysql/01-standalone && sudo bash install-mysql.sh
# 或：cd mysql && sudo ./manage.sh single deploy
# 5.7.44 兼容分支（仅 EL7 x86_64 官方 YUM 源）：
cd mysql/01-standalone && sudo MYSQL_VERSION=5.7.44 bash install-mysql.sh

# 02-docker Docker 单机（先修改 docker-compose.yml 密码）
cd mysql/02-docker && docker compose up -d
# 或：cd mysql && ./manage.sh docker deploy
# 5.7.44 兼容分支（镜像 mysql:5.7.44 + conf/my-5.7.cnf）：
cd mysql/02-docker && docker compose -f docker-compose.yml -f docker-compose.5.7.yml up -d
# 或：cd mysql && MYSQL_VERSION=5.7.44 ./manage.sh docker deploy

# 03-master-slave Docker 一主二从（先修改 .env 与 docker-compose.yml 密码）
cd mysql/03-master-slave && bash setup-replication.sh && bash verify.sh
# 或：cd mysql && ./manage.sh ms deploy
# 5.7.44 兼容分支：
cd mysql/03-master-slave && MYSQL_VERSION=5.7.44 bash setup-replication.sh && bash verify.sh
# 或：cd mysql && MYSQL_VERSION=5.7.44 ./manage.sh ms deploy

# 04-cluster-binary 裸机一主二从（三台分别执行；全部完成后任意一台建复制并验证）
cd mysql/04-cluster-binary
sudo MYSQL_CLUSTER_NODES="mysql1=192.168.10.61,mysql2=192.168.10.62,mysql3=192.168.10.63" \
     MYSQL_ROOT_PASS='满足策略的root强口令' MYSQL_REPL_PASS='满足策略的repl强口令' \
     bash install-mysql-node.sh
# 5.7.44 兼容分支（仅 EL7 x86_64）：在三台命令前加 MYSQL_VERSION=5.7.44
sudo bash setup-replication.sh && bash verify.sh
# 或通过统一入口：sudo ./manage.sh cluster-binary deploy（每台）/ setup（任意一台）/ verify
```

各形态详细步骤、离线/升级/故障演练见对应子目录 README。

## 5. 一键运维（manage.sh）

`manage.sh` 是四种形态的统一运维入口，统一接口：`./manage.sh <形态> <动作> [参数] [-y]`；版本默认 `8.4.13`，可设置环境变量 `MYSQL_VERSION=5.7.44` 选择 5.7 兼容分支（`docker`/`ms` 自动叠加 `docker-compose.5.7.yml` 与 5.7 配置；`single`/`cluster-binary` 透传给裸机安装脚本，仅 EL7 x86_64 支持）。
`cluster-binary`（`04-cluster-binary/`）委托 `manage-local.sh`，仅操作本机节点：`deploy / setup / status / start / stop / restart / verify / upgrade`；三台分别 `deploy`，任意一台执行 `setup` 建复制后 `verify`。
`03-master-slave` 的 `setup-replication.sh`、`verify.sh` 与 `manage.sh` 共享 `03-master-slave/.env`（`ROOT_PASS` / `REPL_PASS`）；`docker-compose.yml` 的 `MYSQL_ROOT_PASSWORD` 仍需同步改同一值（`manage.sh` 的 `single`/`docker` 动作同样读取该 `ROOT_PASS`，需与实际实例及 `02-docker/docker-compose.yml` 密码一致）。`04-cluster-binary` 则使用各节点 `/etc/mysql/cluster-secret.env`（三台一致，`0600 root:root`）。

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
MYSQL_VERSION=5.7.44 ./manage.sh ms deploy   # 以 MySQL 5.7.44 部署一主二从（Docker 镜像 mysql:5.7.44）
MYSQL_VERSION=5.7.44 ./manage.sh docker deploy  # 以 MySQL 5.7.44 部署 Docker 单机
./manage.sh ms status                        # 三库与复制状态（延迟 > 5 秒告警）
./manage.sh ms switchover                    # 计划内无损切换（默认提升 mysql-slave1）
./manage.sh ms switchover mysql-slave2 -y    # 指定目标从库并跳过确认
./manage.sh ms failover                      # 主库宕机后故障提升 mysql-slave1
./manage.sh ms upgrade 8.4.13 -y            # 主从滚动升级（先从后主 + 中途无损切换）
./manage.sh docker upgrade 8.4.13 -y        # 单机容器换镜像升级
./manage.sh ms backup /data/mysql-bak       # 从库上全量备份
./manage.sh single backup /data/mysql-bak   # 裸机单机全量备份
./manage.sh single upgrade 8.4.13           # 打印裸机升级步骤（不自动执行）
sudo MYSQL_CLUSTER_NODES="mysql1=IP1,mysql2=IP2,mysql3=IP3" ./manage.sh cluster-binary deploy  # 三台分别执行
./manage.sh cluster-binary setup            # 任意一台建立 GTID 复制
./manage.sh cluster-binary verify           # 校验复制状态与主从数据同步
```

### -y 说明

`switchover` / `failover` / `upgrade` 为破坏性动作，默认需要交互输入 `yes` 确认；
附加 `-y`（或 `--yes`）跳过确认，适用于自动化脚本与 CI 流水线。其余动作不涉及确认。

### 切换期间的应用连接提示

- `switchover` / `failover` 完成后，脚本会打印新拓扑（谁是主、谁是从）；应用的写连接必须立即切到新主。新主对应的宿主机端口以容器名为准：`mysql-master=3306`、`mysql-slave1=3307`、`mysql-slave2=3308`（例如提升 `mysql-slave1` 后应连宿主 `3307`）。
- switchover 切换瞬间旧主已被置 `super_read_only=ON`，尚未切走的写入会报 `The MySQL server is running with the --super_read_only option` 错误；若应用固定连接 3306，建议调整 compose 端口映射，或引入 MySQL Router / ProxySQL 提供固定入口。
- failover 后原主库恢复**不要直接接管**（避免双写），按脚本打印的步骤以从库身份回归；若原主库 GTID 比新主多出事务，需以新主备份重建。

## 6. 安全提醒与密码策略

- **默认密码均为占位值，上线前必须修改**：通用 `ChangeMe_123`；`04-cluster-binary` 因 `validate_password` MEDIUM 策略使用 `ChangeMe_123!` / `ChangeMe_Repl_123!`。涉及位置：
  `01-standalone/install-mysql.sh` 顶部 `MYSQL_ROOT_PASS`；`02-docker/docker-compose.yml` 中的 `MYSQL_ROOT_PASSWORD` / `MYSQL_PASSWORD`；`03-master-slave/.env`（`ROOT_PASS` / `REPL_PASS`）与 `docker-compose.yml` 中的 `MYSQL_ROOT_PASSWORD`；`04-cluster-binary` 的 `MYSQL_ROOT_PASS` / `MYSQL_REPL_PASS`（保存到 `/etc/mysql/cluster-secret.env`，`0600 root:root`）。
- **密码策略**：MySQL 社区版（8.0/8.4）默认启用 `validate_password` 组件（MEDIUM 策略），要求长度不小于 8 且同时包含大写字母、小写字母、数字、特殊字符；`ChangeMe_123` 不含特殊字符，仅作占位，必须替换。
- **端口与来源**：`3306/tcp` 仅应用/运维及集群节点内网放通，**严禁暴露公网**；`02-docker` 可改为 `127.0.0.1:3306:3306` 仅本机；`04-cluster-binary` 的 `repl@'%'` 生产应收敛来源或通过防火墙限制为三节点/运维网段。
- **配置权限**：`conf/*.my.cnf`、`/etc/my.cnf`、`/etc/mysql/mysql.conf.d/*.cnf` 必须 `644/640` 且不能 world-writable（否则 MySQL 忽略该配置）；`03-master-slave/.env`、`04-cluster-binary` 的 `/etc/mysql/cluster-secret.env` 保持 `0600 root:root`；
- **备份与升级**：变更前使用 `./manage.sh <形态> backup` 或 `mysqldump`；MySQL 不支持降级，升级前必须备份（详见各子目录 README）。

## 7. 主从复制专题（共享）

异步复制完整链路：

1. 主库事务提交时将行变更写入二进制日志（binlog，`binlog_format=ROW` 记录行镜像）；
2. 从库 IO 线程（Replica I/O Thread）连接主库，主库 dump 线程持续推送 binlog 事件；
3. 从库把收到的事件先落本地中继日志（relay log）；
4. 从库 SQL 线程（Replica SQL Thread / applier）回放 relay log 中的事务，最终达到数据一致。

GTID（Global Transaction Identifier，`server_uuid:transaction_id`）优势：

- 每个事务在全集群拥有唯一标识，从库用 `SOURCE_AUTO_POSITION=1` 自动定位拉取起点，无需人工记录 binlog 文件名与位点，运维容错大幅提升；
- 主从切换、新从库补搭时按 GTID 集合自动去重补缺，不易丢事务或重复执行；
- 通过对比主从 `Executed_Gtid_Set` 即可快速校验一致性。

### 复制延迟排查

- 首选观察 `SHOW REPLICA STATUS\G` 中 `Seconds_Behind_Source`（5.7 为 `SHOW SLAVE STATUS\G` 的 `Seconds_Behind_Master`；0 表示无延迟）。注意其基于事件时间戳计算，IO 线程断连期间可能误报 0，仅作初筛。
- 精确测量用 pt-heartbeat（percona-toolkit 组件）：主库以固定间隔更新心跳表，从库对比心跳时间与本地时间得到真实延迟：

```bash
# 主库：每秒更新心跳表
pt-heartbeat --database percona --table heartbeat --create-table --update \
  --interval 1 --host 主库 -u root -p 密码 --daemonize
# 从库：持续输出延迟（秒）
pt-heartbeat --database percona --table heartbeat --master-server-id 1 \
  --check --monitor --host 从库 -u root -p 密码
```

- 常见延迟原因与对策：单线程回放跟不上（从库开启 `replica_parallel_workers` 并行复制，5.7 为 `slave_parallel_workers` + `slave_parallel_type=LOGICAL_CLOCK`）、主库大事务（拆分批处理）、从库规格低或磁盘慢、从库长查询锁冲突（查 `innodb_lock_wait_timeout` 相关等待）、网络带宽不足。定位具体卡点可查 `performance_schema.replication_applier_status_by_worker`。

### 半同步复制开启方法

默认异步复制在主库宕机瞬间可能丢失最后几个未传出的已确认事务；半同步复制要求至少一个从库确认收到 binlog 事件后主库才向客户端返回提交成功。开启 SQL 如下（MySQL 8.4 统一使用 `rpl_semi_sync_source` / `rpl_semi_sync_replica` 新命名，8.0.26+ 同样支持；旧 `rpl_semi_sync_master` 命名在 8.4 已不推荐）：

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

注意：`SET GLOBAL` 重启失效，需写入各实例 my.cnf（或改用 `SET PERSIST`）。从库侧完整步骤另见 `03-master-slave/conf/master.my.cnf` 与 `slave1.my.cnf` 内注释。

### 扩展路线

- MGR（MySQL Group Replication，基于 Paxos 变种协议的组复制）：多节点共识自动选主与故障剔除，提供无单点的高可用写入集群，是官方推荐的最终演进形态。
- MySQL Router：官方轻量路由组件，自动感知主从拓扑并对读写请求分流（写走主库、读走从库），应用侧无感知切换。
- ProxySQL：功能最完整的 MySQL 中间代理，支持读写分离、SQL 路由与改写、连接池和在线配置变更，适合高并发多租户场景。

## 8. 常见问题与已知限制

- **如何选择部署形态**：单机开发/测试选 `01-standalone` 或 `02-docker`；需要读扩展/手工容灾演练选 `03-master-slave`（Docker）或 `04-cluster-binary`（多机裸机）；需要自动选主/高可用请评估 MySQL InnoDB Cluster/MGR（见「扩展路线」）；
- **`super_read_only = ON` 会阻断官方镜像首次初始化**：实测 `mysql:8.0`/`mysql:8.4` 镜像首次初始化需执行账户管理语句，`super_read_only` 无豁免会报 `ERROR 1290`；`03-master-slave` 从库配置仅保留 `read_only=ON`，初始化完成后再手工开启（详见 [`03-master-slave/README.md`](03-master-slave/README.md)「已知问题」）；
- **配置文件全局可写会被 MySQL 忽略**：`my_print_defaults` 提示 `World-writable config file ... is ignored`，导致 `server-id`/`gtid_mode`/`read_only` 不生效；确保配置文件 `644/640`（`manage.sh` 部署前会自动纠正 `conf/*.my.cnf`）；
- **`mysqladmin ping` 只要服务响应即返回 alive，即使密码错误**：不能主要依赖它判断凭据正确，请用 `mysql -uroot -p'密码' -e 'SELECT 1'` 验证；
- **Ubuntu 22.04/24.04 ARM64 无法用官方 APT 源安装 8.4**：官方 APT 仓库未提供 `mysql-8.4-lts` arm64 包，脚本会明确报错；请使用官方 Generic `mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` 手动部署，或使用 EL8/EL9 aarch64 官方 YUM 源；
- **EL7 / Ubuntu 20.04 的 8.0 兼容分支已 EOL**：仅作存量系统过渡，建议升级操作系统以使用 8.4 LTS；
- **5.7.44 兼容分支如何选择与限制**：设置 `MYSQL_VERSION=5.7.44`；Docker 形态可用（`mysql:5.7.44` 镜像，架构以 `docker manifest inspect mysql:5.7.44` 为准），裸机形态仅 EL7 x86_64 官方 YUM 源可自动安装；Ubuntu 官方 APT 的 5.7 仓库止步 5.7.42，不提供 5.7.44；**银河麒麟 V10 aarch64 等 ARM64 环境**无官方包，按 [`01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md`](01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md) 源码编译或使用 CI 预构建的 `mysql-5.7.44-linux-aarch64.tar.gz`；5.7 已于 2023-10-31 EOL，不支持 `SET PERSIST`、`caching_sha2_password`、`CHANGE REPLICATION SOURCE` 等 8.x 语法，且不支持 5.7 -> 8.4 直接原地升级；详见各子目录 README；
- **升级回退**：MySQL 不支持降级，升级前必须备份（`manage.sh <形态> backup` 或 `mysqldump`）；
- 更详细的安装/升级/故障演练 FAQ 见各子目录 README：
  - [`01-standalone/README.md`](01-standalone/README.md)
  - [`02-docker/README.md`](02-docker/README.md)
  - [`03-master-slave/README.md`](03-master-slave/README.md)
  - [`04-cluster-binary/README.md`](04-cluster-binary/README.md)