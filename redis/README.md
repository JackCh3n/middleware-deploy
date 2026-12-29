# Redis 多模式部署方案总览

本目录提供 Redis 在 Linux（CentOS 7/8/9、Ubuntu 20.04/22.04）上的五种落地方式，覆盖单机、主从高可用、集群分片三类架构形态；其中 `05-cluster-binary` 为三台机器、每台 2 实例的裸机二进制集群。所有 bash 脚本均为严格模式（`set -euo pipefail`）下的完整可执行脚本；Docker 部署统一使用 Compose V2 语法、固定镜像 tag、`restart: unless-stopped` 与自定义 bridge 网络。

## 1. 版本说明

| 交付物 | 内置版本 | 版本变量位置 |
| --- | --- | --- |
| 裸机源码编译（01-standalone） | redis-8.12.2 | `01-standalone/install-redis.sh` 顶部 `REDIS_VER` 变量（源码包下载地址随之变化） |
| 裸机二进制集群（05-cluster-binary） | redis-8.12.2 | `05-cluster-binary/install-redis-node.sh` 顶部 `REDIS_VER` 变量（也支持 `REDIS_BIN_DIR` 预编译二进制） |
| Docker 部署（02-docker / 03-sentinel / 04-cluster） | redis:8.12.2 | 各目录 `docker-compose.yml` 中 `image` 字段 |

更换版本：修改 `REDIS_VER` 或 `image` tag 后重新执行对应脚本即可（8.x 系列内配置指令相互兼容）。

> **下载页与架构说明**：官方下载页为 `https://redis.io/downloads/`，源码包直链 `https://download.redis.io/releases/redis-8.12.2.tar.gz`。Redis 官方提供的是**源码包**（与 CPU 架构无关），x86_64 与 ARM64（aarch64）均使用同一份源码编译；`01-standalone` 与 `05-cluster-binary` 在 ARM64 上会自动使用 `MALLOC=libc` 规避 jemalloc 64KB 页问题。若使用 `REDIS_BIN_DIR` 提供预编译二进制，请确保二进制与目标机器架构一致（x86_64 或 arm64）。

> 编译说明：Redis 8.10+ 源码包自带 modules（RediSearch/JSON/TimeSeries/Bloom），顶层默认 `make` 会尝试编译模块并要求 Rust/LLVM/CMake。本方案仅需 Redis 核心，安装脚本已改为 `make -C src` 只编译安装核心（不启用模块）；同时 Redis 8.x 需要较新的 C 工具链（上游测试基线 GCC 10+），**CentOS 7 自带 gcc 4.8 无法编译**，请先安装并启用 SCL `devtoolset-11`（脚本会自动探测 `/opt/rh/devtoolset-11/enable`），或改用 Docker 形态。

## 2. 模式对比选型

| 对比维度 | 单机模式（01 / 02） | 主从 + 哨兵（03） | Cluster 3主3从（04） |
| --- | --- | --- | --- |
| 数据容量 | 单机内存（默认 maxmemory 2gb） | 主节点单机内存（副本为冗余不扩容） | 3 个主节点内存之和，可水平扩展 |
| 高可用能力 | 无自动故障转移，进程挂了需人工拉起 | 哨兵 quorum=2，自动故障转移 | 集群内置投票，自动故障转移 |
| 数据分片 | 否 | 否（主从全量复制） | 是（16384 个 slot 分布于 3 主） |
| 写入能力 | 单点写 | 单点写（副本可分担读） | 3 主并行写 |
| 副本冗余 | 无 | 2 副本 | 每主 1 从 |
| 客户端要求 | 普通 redis-cli / SDK | 需支持 Sentinel 协议（订阅 +switch-master） | 需支持 Cluster 协议（处理 MOVED/ASK） |
| 多 key 事务/Lua | 完整支持 | 完整支持 | 仅同 slot 的 key 支持 |
| 部署复杂度 | 低 | 中（一键脚本） | 中高（一键脚本，多机需手工分工） |
| 适用场景 | 开发测试、纯缓存、可容忍分钟级中断 | 中等数据量、高可用、读写分离 | 单机内存放不下（>20GB）、高写入吞吐 |

选型建议：数据量小于单机内存且仅作缓存 → 单机；要求高可用但不需分片 → 哨兵；数据量大或写吞吐高 → Cluster。多机生产不使用 Docker 时优先选 `05-cluster-binary`：三台机器每台运行 2 个 systemd 实例（7000/7001），共 3 主 3 从、16384 slots，主从跨机分布，容忍 1 台机器（1 主 1 从）故障。

## 3. 目录结构

```text
redis/
├── README.md                     # 本文件：总览、对比、运维操作
├── 01-standalone/                # 裸机源码编译单机部署（systemd 托管）
│   ├── install-redis.sh          # 一键安装脚本（含依赖、编译、用户、服务）
│   ├── redis.conf                # 单机生产配置（逐段中文注释）
│   └── redis.service             # systemd 服务单元
├── 02-docker/                    # Docker 单容器部署
│   ├── docker-compose.yml
│   └── conf/redis.conf           # docker 版精简配置
├── 03-sentinel/                  # 一主二从三哨兵（docker compose 一键部署）
│   ├── deploy.sh                 # 生成 6 份配置并启动，打印验证命令
│   ├── docker-compose.yml
│   ├── failover-test.sh          # 哨兵故障转移演练
│   └── stop-all.sh               # 停止并清理全部容器/网络/卷
├── 04-cluster/                   # 3 主 3 从 Cluster（docker compose）
│   ├── docker-compose.yml        # 6 个节点服务（宿主端口 7000-7005/17000-17005）
│   ├── redis-cluster.tpl.conf    # 节点配置模板（占位符由脚本替换）
│   ├── gen-configs.sh            # 生成 conf/node-1..6.conf
│   ├── create-cluster.sh         # 一键建群（IP 列表集中在顶部变量）
│   ├── destroy.sh                # 销毁集群并清理配置
│   └── README.md                 # 部署细节与多机部署说明
└── 05-cluster-binary/            # 3 台 × 2 实例裸机二进制 Cluster（3 主 3 从）
    ├── install-redis-node.sh     # 单节点安装（每台起 7000/7001 两个 systemd 实例）
    ├── redis-cluster.conf.tpl    # 单实例配置模板
    ├── redis-cluster@.service    # systemd 模板单元（实例名=端口）
    ├── create-cluster.sh         # 任意一台建群（3 主 3 从、16384 slots）
    ├── verify.sh                 # 6 实例 / 3 主 3 从 / 跨机主从 / 跨节点读写
    ├── manage-local.sh           # 本机运维入口（被 manage.sh cluster-binary 转发）
    └── README.md                 # 裸机二进制集群架构/部署/离线/安全
```

## 4. 各子目录部署步骤与验证命令

### 4.1 01-standalone —— 裸机源码编译（systemd 托管）

步骤（root 执行）：

```bash
cd redis/01-standalone
vim install-redis.sh      # 修改顶部 REDIS_PASS（必须！）
bash install-redis.sh
```

脚本自动完成：装依赖（yum/apt 双分支）→ 下载编译 redis-8.12.2（仅核心）→ 安装到 /usr/local/redis → 创建无登录系统用户 redis → 部署 redis.conf 与 systemd 服务 → 启动并验证。

验证：

```bash
/usr/local/redis/bin/redis-cli -a '<密码>' ping     # 返回 PONG
systemctl status redis                               # active (running)
/usr/local/redis/bin/redis-cli -a '<密码>' info replication
```

### 4.2 02-docker —— 单容器部署

```bash
cd redis/02-docker
vim conf/redis.conf           # 修改 requirepass（必须！）
vim docker-compose.yml        # 同步修改 environment.REDIS_PASS（healthcheck 认证用）
docker compose up -d
```

验证：

```bash
docker compose ps                                       # 状态应为 (healthy)
docker exec redis-standalone redis-cli -a '<密码>' ping # 返回 PONG
```

### 4.3 03-sentinel —— 一主二从三哨兵

```bash
cd redis/03-sentinel
vim deploy.sh                 # 修改顶部 REDIS_PASS（必须！）
bash deploy.sh
```

deploy.sh 自动生成主/从/哨兵共 6 份配置（conf/ 目录），`docker compose up -d` 启动，等待主从复制建立后输出验证命令。

验证：

```bash
# 主从复制状态：应看到 role:master 与 connected_slaves:2
docker exec redis-master redis-cli -a '<密码>' info replication
# 哨兵视角的主节点信息：flags 应含 master，num-slaves:2，num-other-sentinels:2
docker exec redis-sentinel1 redis-cli -p 26379 sentinel master mymaster
# 从宿主机直连哨兵查询当前主地址（返回 redis-master 6379）
redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
```

### 4.4 04-cluster —— 3 主 3 从集群

```bash
cd redis/04-cluster
vim redis-cluster.tpl.conf    # 修改 requirepass / masterauth（必须！）
vim create-cluster.sh         # 同步修改顶部 REDIS_PASS
bash create-cluster.sh        # 多网卡机器请显式指定：bash create-cluster.sh 192.168.1.100
```

验证：

```bash
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' cluster info    # cluster_state:ok
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' cluster nodes   # 3 master + 3 slave
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --cluster check 192.168.1.100:7000
# 读写验证（-c 启用集群重定向跟随）
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' -c set hello redis-cluster
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' -c get hello
```

多机部署（每台机器 1 个节点）说明见 `04-cluster/README.md`。

### 4.5 05-cluster-binary —— 裸机二进制 3 节点 × 2 实例（3 主 3 从）

适用于三台物理机/虚机、不使用 Docker 的生产多机场景。每台机器通过 `install-redis-node.sh` 部署 2 个 systemd 实例（默认 `7000`/`7001`，总线 `17000`/`17001`），三台共 6 个节点；三台完成后在任意一台执行 `create-cluster.sh` 建群（3 主 3 从、16384 slots，主从跨机分布）。

```bash
cd redis/05-cluster-binary
# 三台分别执行（REDIS_CLUSTER_NODES 三台一致；默认密码 ChangeMe_123 必须修改）
sudo REDIS_PASS='你的强密码'      REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43"      bash install-redis-node.sh
# 三台安装完成后，在任意一台建群并验证
sudo bash create-cluster.sh
bash verify.sh
```

- 离线/预编译：可用 `REDIS_BIN_DIR=/path/to/redis/bin` 或把 `redis-server`/`redis-cli` 放到脚本同目录；否则源码编译核心（`make -C src`，需要 gcc 8+，CentOS 7 需 devtoolset-11，ARM64 自动 `MALLOC=libc` 规避 jemalloc 64KB 页问题）；
- 详细参数、路径、防火墙与验证见 [`05-cluster-binary/README.md`](05-cluster-binary/README.md)。

## 5. 常用运维操作

### 5.1 哨兵故障转移演练（03-sentinel）

```bash
cd redis/03-sentinel
bash failover-test.sh        # 自动：停主容器 → 轮询哨兵（≤60 秒）→ 打印新主与当前拓扑
docker start redis-master    # 演练后重启旧主，它会自动降级为新主的副本
```

手动强制切换（不模拟宕机，直接让哨兵发起 failover）：

```bash
docker exec redis-sentinel1 redis-cli -p 26379 sentinel failover mymaster
```

### 5.2 Cluster 扩缩容（rehash / reshard）

以下示例假设宿主机 IP 为 `192.168.1.100`，密码 `ChangeMe_123`（请按实际替换），扩容目标为 6 节点 → 8 节点（新增 1 主 1 从：7006 / 7007）。

```bash
cd redis/04-cluster
PASS='ChangeMe_123'
IP=192.168.1.100

# ========== 扩容：新增 1 主（7006）1 从（7007） ==========
# 1) 在 docker-compose.yml 中参照现有节点新增 redis-node-7（端口 7006/17006）
#    与 redis-node-8（端口 7007/17007）两个服务
# 2) 将 gen-configs.sh 顶部 NODE_COUNT 改为 8 并重新生成全部节点配置
sed -i 's/^NODE_COUNT=6/NODE_COUNT=8/' gen-configs.sh
bash gen-configs.sh "${IP}"
# 3) 启动新节点
docker compose up -d redis-node-7 redis-node-8
# 4) 将 7006 作为新主节点加入集群
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster add-node ${IP}:7006 ${IP}:7000
# 5) 将 7007 作为 7006 的从节点加入
NEW_MASTER_ID=$(docker exec redis-node-7 redis-cli -p 7000 -a "${PASS}" --no-auth-warning cluster myid)
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster add-node ${IP}:7007 ${IP}:7000 --cluster-slave --cluster-master-id "${NEW_MASTER_ID}"
# 6) 迁移 4096 个 slot 到新主（rehash：--cluster-from all 表示从现有全部主节点均衡迁出）
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster reshard ${IP}:7000 --cluster-from all --cluster-to "${NEW_MASTER_ID}" \
  --cluster-slots 4096 --cluster-yes

# ========== 缩容：移除 1 主（7006）1 从（7007） ==========
DEL_MASTER_ID=$(docker exec redis-node-7 redis-cli -p 7000 -a "${PASS}" --no-auth-warning cluster myid)
DEL_SLAVE_ID=$(docker exec redis-node-8 redis-cli -p 7000 -a "${PASS}" --no-auth-warning cluster myid)
# 1) 先删从节点（先从后主）
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster del-node ${IP}:7000 "${DEL_SLAVE_ID}"
# 2) 把待删主节点的 4096 个 slot 全部迁给 node-1（slot 清零才能删主）
RECV_ID=$(docker exec redis-node-1 redis-cli -p 7000 -a "${PASS}" --no-auth-warning cluster myid)
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster reshard ${IP}:7000 --cluster-from "${DEL_MASTER_ID}" --cluster-to "${RECV_ID}" \
  --cluster-slots 4096 --cluster-yes
# 3) 删除主节点并回收容器
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning \
  --cluster del-node ${IP}:7000 "${DEL_MASTER_ID}"
docker compose rm -sf redis-node-7 redis-node-8

# 迁移进度与集群一致性检查（关注 [OK] 与 slot 覆盖 16384）
docker exec redis-node-1 redis-cli -a "${PASS}" --no-auth-warning --cluster check ${IP}:7000
```

### 5.3 备份与恢复

```bash
# ===== RDB 备份（在线后台落盘，不影响服务）=====
# 裸机单机
/usr/local/redis/bin/redis-cli -a '<密码>' --no-auth-warning bgsave
ls -l /usr/local/redis/data/dump.rdb
# Docker 部署（02/03/04 任一容器同理，换容器名即可）
docker exec redis-standalone redis-cli -a '<密码>' --no-auth-warning bgsave
docker cp redis-standalone:/data/dump.rdb /备份目录/

# ===== 远程整机拉取（运维机执行，适合纳入定时备份脚本）=====
/usr/local/redis/bin/redis-cli -h 192.168.1.100 -p 6379 -a '<密码>' \
  --no-auth-warning --rdb /备份目录/dump-$(date +%F).rdb

# ===== RDB 恢复（以 01-standalone 为例）=====
systemctl stop redis
cp /备份目录/dump.rdb /usr/local/redis/data/dump.rdb
chown redis:redis /usr/local/redis/data/dump.rdb
systemctl start redis
# 注意：开启 appendonly（AOF）的实例启动时优先加载 AOF。若需要以 RDB 恢复，
#       请一并清空/回滚数据目录下的 appendonlydir/，或同步回滚 AOF 备份。

# ===== AOF 备份与恢复（Docker 部署，AOF 位于数据卷 /data/appendonlydir/）=====
docker compose stop redis
docker cp redis-standalone:/data/appendonlydir /备份目录/appendonlydir   # 备份
docker cp /备份目录/appendonlydir redis-standalone:/data/appendonlydir   # 恢复
docker compose start redis
# 容器名按部署替换：redis-standalone / redis-master / redis-node-1 等

# ===== 恢复后验证 =====
/usr/local/redis/bin/redis-cli -a '<密码>' dbsize
```

## 6. 端口与账号说明

### 6.1 端口清单（均为宿主机端口）

| 部署目录 | 模式 | 端口 | 说明 |
| --- | --- | --- | --- |
| 01-standalone | 单机 | 6379 | redis-server（systemd 服务名 redis） |
| 02-docker | 单机容器 | 6379 | 容器 redis-standalone |
| 03-sentinel | 主从 | 6379 / 6380 / 6381 | redis-master / redis-replica1 / redis-replica2 |
| 03-sentinel | 哨兵 | 26379 / 26380 / 26381 | redis-sentinel1 / 2 / 3 |
| 04-cluster | 集群数据 | 7000-7005 | redis-node-1..6（各自容器内 7000） |
| 04-cluster | 集群总线 | 17000-17005 | 节点间内部通信（bus），必须与数据端口同时放行 |
| 05-cluster-binary | 集群数据 | 7000 / 7001（每台） | 每台 2 个 systemd 实例（`redis-cluster@7000` / `@7001`） |
| 05-cluster-binary | 集群总线 | 17000 / 17001（每台） | 节点间内部通信（bus），仅节点内网互信放行 |

防火墙放行示例：

```bash
# CentOS
firewall-cmd --permanent --add-port=6379/tcp && firewall-cmd --reload
# Ubuntu
ufw allow 6379/tcp
```

### 6.2 账号与密码

- Redis 仅使用内置 `default` 用户，无独立账号体系，鉴权靠 `requirepass` 密码。
- **全部部署默认密码均为 `ChangeMe_123`，上线前必须修改**，修改位置对照：

| 部署目录 | 需要修改的位置 |
| --- | --- |
| 01-standalone | `install-redis.sh` 顶部 `REDIS_PASS`（安装时自动同步写入 redis.conf 与 redis.service） |
| 02-docker | `conf/redis.conf` 的 `requirepass` + `docker-compose.yml` 的 `REDIS_PASS`（两处必须一致） |
| 03-sentinel | `deploy.sh` 顶部 `REDIS_PASS`（生成全部配置时统一注入）+ `failover-test.sh` 顶部 `REDIS_PASS` |
| 04-cluster | `redis-cluster.tpl.conf` 的 `requirepass` 与 `masterauth` + `create-cluster.sh` 顶部 `REDIS_PASS` |
| 05-cluster-binary | 安装时 `REDIS_PASS` 环境变量（写入 `/etc/redis-cluster/redis.env`，0600 root:root；三台一致）；默认 `ChangeMe_123` 占位 |

- 修改密码时避免包含空格及 `|`、`&` 等脚本特殊字符，或直接手工编辑对应配置文件。

## 7. 生产建议

- 密码长度不低于 16 位，包含大小写字母、数字与符号。
- `bind 0.0.0.0` 依赖防火墙/安全组限制来源；条件允许可改为内网网卡 IP。
- 哨兵端口（26379-26381）未设密码，仅允许运维网段访问。
- `maxmemory` 按机器内存调整（建议不超过物理内存 70%）；持久化场景预留 fork 内存开销（与数据量同级）。
- Cluster 多机部署务必同时放行数据端口与总线端口，否则节点相互发现会失败。
- `05-cluster-binary` 在 ARM64（如麒麟 V10 64KB 页）源码编译时自动使用 `MALLOC=libc`，避免 jemalloc 启动报 `Unsupported system page size`。

## 8. 一键运维（manage.sh）

`redis/manage.sh` 是五种部署形态的统一运维入口：部署、启停、状态查看、手动故障转移、在线备份、滚动升级与健康断言全部经 `./manage.sh <形态> <动作> [参数] [-y]` 完成。形态取值 `standalone | docker | sentinel | cluster | cluster-binary`；不带参数或 `./manage.sh help` 打印完整用法矩阵。脚本顶部 `REDIS_PASS` 变量（支持环境变量覆盖）必须与各形态部署时的密码一致。

`cluster-binary`（裸机二进制 3 节点）委托 `05-cluster-binary/manage-local.sh`，仅操作本机节点：`deploy / create / status / start / stop / restart / verify / upgrade`，其中 `create` 在任意一台执行建群，`verify` 校验 6 实例 / 3 主 3 从 / 跨节点读写。

### 8.1 用法矩阵（形态 × 动作）

| 动作 | standalone | docker | sentinel | cluster | 说明 |
| --- | --- | --- | --- | --- | --- |
| deploy | ✓ | ✓ | ✓ | ✓（可选传宿主机 IP） | 从零一键部署到可用（分别调用 01 安装脚本 / 02 compose / 03 deploy.sh / 04 create-cluster.sh） |
| status | ✓ | ✓ | ✓ | ✓ | 服务/容器状态；哨兵打印主库 `info replication` + `sentinel master`；集群打印 6 节点 ping、`cluster info` 与精简拓扑 |
| start / stop / restart | ✓（systemctl） | ✓（compose） | ✓（compose） | ✓（compose 全体） | 启动 / 停止 / 重启 |
| failover | — | — | ✓ | ✓ `<master端口>` | 手动故障转移（破坏性，需确认或 `-y`） |
| backup `[目录]` | ✓ | ✓ | ✓（对当前主库） | ✓（逐节点，按 `node-N/` 存放） | BGSAVE 在线备份（轮询落盘完成后拷出 dump.rdb 及 appendonlydir） |
| upgrade `<版本>` | ✓（备份后重跑安装脚本） | ✓（sed 镜像 tag） | ✓（先两从库后主库再哨兵） | ✓（滚动升级，先所有从后所有主） | 升级（破坏性，需确认或 `-y`） |
| verify | ✓ | ✓ | ✓ | ✓ | 先执行 status，再做完整健康断言（集群 3 主 3 从、哨兵 num-slaves=2 等） |

### 8.2 典型示例

```bash
cd redis

# 1) 一键部署 3 主 3 从集群（多网卡机器请显式指定宿主机 IP）
./manage.sh cluster deploy
./manage.sh cluster deploy 192.168.1.100

# 2) 哨兵手动切换（不模拟宕机，直接让哨兵发起 failover，脚本轮询验证新主）
./manage.sh sentinel failover

# 3) 集群滚动升级到 redis:8.12.2（自动按 cluster nodes 判断角色：先升全部从库再升主库，逐节点等待恢复）
./manage.sh cluster upgrade 8.12.2 -y

# 4) 裸机二进制 3 节点集群（三台分别 deploy；任意一台 create 建群后 verify）
sudo REDIS_CLUSTER_NODES="redis1=IP1,redis2=IP2,redis3=IP3" ./manage.sh cluster-binary deploy
./manage.sh cluster-binary create
./manage.sh cluster-binary verify
```

### 8.3 参数说明

- `-y`：全局标志，可放在任意参数位置；跳过破坏性动作（`failover` / `upgrade`）的交互确认。默认会提示 `输入 yes 继续`，输入非 `yes` 立即中止。
- `backup [目录]`：可选参数指定备份落盘目录，缺省为脚本所在目录下 `./backup-<时间戳>`（standalone 升级另会自动生成 `backup-upgrade-<时间戳>` 存放配置与数据备份）。集群形态逐节点备份到 `<目录>/node-1/` … `<目录>/node-6/`。
- `cluster failover <master端口>`：端口取 7000-7005，脚本自动在 `cluster nodes` 中定位该主节点的健康从库并对其执行 `cluster failover`，随后重印拓扑验证原主已降为 slave。
- `upgrade <版本>`：版本格式 `X.Y` 或 `X.Y.Z`。docker 系形态即替换 compose 镜像 tag；standalone 通过 `REDIS_VER` 环境变量覆盖（install-redis.sh 已支持）重跑安装脚本完成升级；`cluster-binary` 打印逐台滚动升级步骤（不自动执行）。

