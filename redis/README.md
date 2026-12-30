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

> **密码策略（五种形态统一）**：
> - **默认随机密码**：部署时未指定 `REDIS_PASS` 且无已有配置，自动生成 20 位字母数字随机密码并打印；
> - **指定密码**：`REDIS_PASS='你的强密码' bash <部署脚本>` 或 `REDIS_PASS='你的强密码' ../manage.sh <形态> deploy`；
> - **密码管理**：`../manage.sh <形态> show-password`（查看）、`change-password [新密码]`（已知旧密码修改）、`reset-password [新密码]`（忘记旧密码时重写配置并重启）；Docker/裸机集群形态在线修改并重启容器/进程，**哨兵裸机 `/etc/redis` 布局需先停三台哨兵、逐台执行相同新密码**（见 4.3.1）；三台裸机集群需在三台依次执行；
> - 密码仅支持字母/数字/`._@%+=:,/?-`，长度至少 8 位（建议 16 位以上）；省略新密码时自动生成随机密码；
> - 运行时凭据/生成配置已加入 `.gitignore`，不会进入版本库。

### 4.1 01-standalone —— 裸机源码编译（systemd 托管）

步骤（root 执行）：

```bash
cd redis/01-standalone
bash install-redis.sh                              # 默认自动生成随机密码并打印
# 或指定密码：
REDIS_PASS='Str0ngPass_2026' bash install-redis.sh
```

脚本自动完成：解析密码（显式 `REDIS_PASS` > 已有安装沿用 > 随机生成）→ 装依赖（yum/apt 双分支）→ 下载编译 redis-8.12.2（仅核心）→ 安装到 /usr/local/redis → 创建无登录系统用户 redis → 部署 redis.conf、凭据文件 `/usr/local/redis/etc/redis.env`（0600）与 systemd 服务 → 启动并验证；安装结果会打印当前密码。

> **兼容说明**：若机器使用 `redis-docker-build` 产物包的扁平安装布局（`install.sh` 安装到 `/etc/redis/redis.conf`、`/usr/local/bin/redis-cli`、数据目录 `/var/lib/redis`），`manage.sh standalone` 会自动识别并改用该布局；`show-password` / `change-password` / `reset-password` / `status` / `verify` / `backup` 均可用。`upgrade` 不支持跨布局，请用原产物包的 `install.sh` 升级。新版 `redis-docker-build` 产物包已自带独立的 `manage.sh`（同样支持 `standalone` 与 `sentinel` 的密码查看/修改/重置/状态/验证，语义与本项目一致），可按现场需要任选其一；旧版产物包缺少该脚本时仍可直接用本项目 `manage.sh`。
>
> **旧版 `redis-docker-build` 产物包已知问题（该仓库当前脚本/模板已修复，建议重新构建或下载新版产物包）**：
> 1. 旧版 `install.sh` 在 `create_user_and_dirs`（chown `/etc/redis`）之后又以 root:root 0640 安装 `/etc/redis/redis.conf`，可能导致 `redis.service`（`User=redis`）启动失败：`Fatal error, can't open config file '/etc/redis/redis.conf': Permission denied`。执行 `chown redis:redis /etc/redis/redis.conf && chmod 0640 /etc/redis/redis.conf && systemctl start redis` 修复；`manage.sh standalone change-password/reset-password` 在服务未运行时也会检查并提示该权限问题；新版 `install.sh` 已改为安装后统一修正配置归属/权限（`redis:redis 0640`、`/etc/redis 0750`）；
> 2. 旧版 `redis.service` 的 `ExecStop` 含 `redis-cli -a ${REDIS_PASSWORD} shutdown`（未配置该环境变量），建议检查 `systemctl cat redis`，若存在该行则删除 `ExecStop` 行改用 SIGTERM（或改 `/bin/kill -s TERM $MAINPID`），`systemctl daemon-reload` 后重启，避免停止/重启时认证失败；旧版新装实例默认 `requirepass ChangeMe_StrongPassword_2026` 为占位密码，务必立即用 `./manage.sh standalone change-password '<强密码>' -y` 替换；新版 unit 已改用 SIGTERM，`install.sh` 首次安装自动生成随机密码并打印（支持 `--password` / `REDIS_PASS` 指定），不再使用固定占位密码；
> 3. 旧版示例配置 `/etc/redis/redis.conf` 的 `bind 127.0.0.1 192.168.1.10` 含占位地址 `192.168.1.10`，未替换为本机实际 IP 时 `redis.service` 启动会报 `Could not create server TCP listening socket 192.168.1.10:6379: bind: Cannot assign requested address`（`journalctl -u redis` 可见）。安装后执行 `ip -4 -o addr show scope global` 确认本机 IP，将 `bind` 改为 `bind 127.0.0.1 <本机IP>`（仅本机访问可只写 `bind 127.0.0.1`），修改后重新 `chown redis:redis /etc/redis/redis.conf && chmod 0640 /etc/redis/redis.conf` 再启动；新版模板默认 `bind 127.0.0.1`；
> 4. 旧版 unit 使用 `Type=notify`、`ExecStart` 带 `--supervised systemd`、示例配置含 `supervised systemd`，但默认构建 `USE_SYSTEMD=no`（`/etc/redis/BUILD-INFO.txt` 的 `TLS / systemd` 为 `no`）：Redis 无法发送 sd_notify `READY=1`，`systemctl start redis` 会等待约 90 秒后报 `start operation timed out`（日志里 Redis 其实已启动，进程被 systemd 终止）。修复：unit 改为 `Type=simple`，`ExecStart` 改为 `/usr/local/bin/redis-server /etc/redis/redis.conf`，配置 `supervised` 改为 `no`，删除 `ExecStop` 后 `systemctl daemon-reload` 再启动；新版 unit/模板已改为 `Type=simple`/`supervised no`。本项目 `manage.sh standalone start|restart` 已在执行 `systemctl` 前预检上述权限与 `Type=notify` 不匹配问题，提前报错并给出修复命令，不再干等 90 秒；

验证：

```bash
cd .. && ./manage.sh standalone show-password          # 查看当前密码
/usr/local/redis/bin/redis-cli -a '<密码>' ping     # 返回 PONG
systemctl status redis                               # active (running)
/usr/local/redis/bin/redis-cli -a '<密码>' info replication
```

### 4.2 02-docker —— 单容器部署

```bash
cd redis/02-docker
bash deploy.sh                                      # 默认自动生成随机密码并打印
# 或指定密码：
REDIS_PASS='Str0ngPass_2026' bash deploy.sh
# 也可通过统一入口：cd .. && REDIS_PASS='Str0ngPass_2026' ./manage.sh docker deploy
```

deploy.sh 将密码写入同目录 `.env`（0600，已忽略提交），compose 通过 `--requirepass ${REDIS_PASS}` 注入容器；未生成 `.env` 时直接 `docker compose up -d` 会明确报错拒绝启动。部署后可用 `cd .. && ./manage.sh docker show-password` 查看密码。

验证：

```bash
docker compose ps                                       # 状态应为 (healthy)
docker exec redis-standalone redis-cli -a '<密码>' --no-auth-warning ping  # 返回 PONG
```

### 4.3 03-sentinel —— 一主二从三哨兵

```bash
cd redis/03-sentinel
bash deploy.sh                                      # 默认随机密码；已有配置沿用
# 或指定密码：
REDIS_PASS='Str0ngPass_2026' bash deploy.sh
```

deploy.sh 自动生成主/从/哨兵共 6 份配置（conf/ 目录，含统一密码与哨兵 `auth-pass`），`docker compose up -d` 启动，等待主从复制建立后输出密码与验证命令。`failover-test.sh` 会自动读取 `conf/master.conf` 中的密码（也可用 `REDIS_PASS` 环境变量覆盖）。

验证：

```bash
cd .. && ./manage.sh sentinel show-password
# 主从复制状态：应看到 role:master 与 connected_slaves:2
docker exec redis-master redis-cli -a '<密码>' --no-auth-warning info replication
# 哨兵视角的主节点信息：flags 应含 master，num-slaves:2，num-other-sentinels:2
docker exec redis-sentinel1 redis-cli -p 26379 sentinel master mymaster
# 从宿主机直连哨兵查询当前主地址（返回 redis-master 6379）
redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
```

#### 4.3.1 兼容 redis-docker-build 裸机主从+哨兵布局（/etc/redis）

除上述 `03-sentinel` Docker Compose 形态外，`manage.sh sentinel` 还会自动识别 `redis-docker-build/deploy-node.sh` 生成的一机一实例裸机布局（1 主 2 从 + 3 哨兵）：

- 条件：`/etc/redis/redis.conf` 与 `/etc/redis/sentinel.conf` 存在，且本仓库 `03-sentinel/conf/master.conf` 不存在；
- systemd 单元：`redis.service`（数据节点，端口默认 `6379`）、`redis-sentinel.service`（哨兵，端口默认 `26379`）；二进制通常在 `/usr/local/bin/redis-cli`，数据目录通常 `/var/lib/redis`。

支持动作：`show-password`、`status`、`verify`、`start`/`stop`/`restart`、`change-password`、`reset-password`；`deploy`/`upgrade`/`backup`/`failover` 在该兼容布局下明确拒绝（仍由原产物包 `deploy-node.sh` 或手工处理）。`show-password` 分别显示数据节点密码（`requirepass`/`masterauth`）、哨兵 `sentinel auth-pass` 与哨兵自身 `requirepass`（哨兵运行时会改写配置并给值加引号，脚本已兼容解析和更新）。新版 `redis-docker-build` 产物包已内置独立的 `manage.sh`，提供等价的 `sentinel` 动作与 ACL 哈希同步；本项目 `manage.sh` 保持兼容，两种脚本改密流程与注意事项相同。

裸机主从+哨兵改密/重置步骤（**三台机器都必须执行，新密码三台必须一致**；维护期间停止哨兵监控，客户端需同步更新密码）：

```bash
# 1) 三台都先停止哨兵（数据节点继续运行）；必须三台全停，脚本会探测对端哨兵端口，未全停会拒绝
systemctl stop redis-sentinel
systemctl is-active redis-sentinel          # 三台均应输出 inactive

# 2) 三台依次执行相同新密码（建议先当前主库节点，再两个从库节点）
#    必须显式传入新密码；change-password 会验证旧密码，忘记旧密码改用 reset-password
cd /path/to/manage.sh所在目录
./manage.sh sentinel change-password '新密码' -y
# 或忘记旧密码：
./manage.sh sentinel reset-password '新密码' -y

# 3) 三台全部完成后，逐台启动哨兵（也可执行 ./manage.sh sentinel start），再验证
systemctl start redis-sentinel
./manage.sh sentinel show-password
./manage.sh sentinel verify
```

说明：

- 改密前脚本检查本机 `redis-sentinel.service` 为 `inactive`，并探测本机 `sentinel.conf` 中 `sentinel known-sentinel` 记录的对端哨兵端口；发现任意哨兵仍在线直接拒绝，不会先改一半；
- 本机执行时同步更新 `/etc/redis/redis.conf` 的 `requirepass`/`masterauth` 与 `/etc/redis/sentinel.conf` 的 `requirepass`/`sentinel auth-pass`；Redis Sentinel 运行时会改写 `sentinel.conf` 并追加 `user default ... #<密码哈希> ...` 的 ACL 行，启动加载时该行会覆盖 `requirepass`，因此脚本也会同步把该 ACL 行中的密码哈希（SHA256）更新为新密码哈希；先备份原文件为 `*.bak-<时间戳>`（0600）再原地改写（保留属主/权限），随后 `systemctl restart redis` 并验证新密码返回 PONG；哨兵保持停止，需在三台全部完成后人工启动；
- 三台哨兵全部停止期间不会因密码切换触发误切换；三台数据节点都切到新密码后主从复制自动恢复（可在当前主库执行 `info replication` 确认 `connected_slaves:2`、从库 `master_link_status:up`）；启动哨兵后 `verify` 校验 `num-slaves=2`、`num-other-sentinels=2` 与主库 `connected_slaves=2`；
- 裸机布局下 `change-password`/`reset-password` **不接受省略新密码**（避免每台随机生成不同密码）；若检测到 `/etc/redis/sentinel.conf`，`manage.sh standalone change-password|reset-password` 会拒绝执行，防止把哨兵节点误当 standalone 只改本机数据节点；
- 启动哨兵后 `sentinel.conf` 会被 Sentinel 自行改写，属正常现象；不要手工删除其中的 `known-replica`/`known-sentinel`/`myid`/epoch 行，也不要手工保留旧的 `user default ... #<旧密码哈希>` 行；
- 若启动哨兵后 `status`/`verify` 报本机哨兵 `NOAUTH Authentication required.`（诊断详情含 `AUTH failed: WRONGPASS...`）：
  - 先看 `./manage.sh sentinel show-password` 是否出现 `ACL 行 user default 保存的密码哈希与 requirepass 不一致` 警告；若存在该行且哈希是旧密码，说明改密时只改了 `requirepass` 而 Sentinel 自动生成的 `user default ... #<旧哈希>` ACL 行在启动加载时覆盖了它。确认三台数据节点均已是新密码后，三台先 `systemctl stop redis-sentinel`，用新版 `manage.sh` 重新执行 `./manage.sh sentinel change-password '新密码' -y`（脚本会同步更新 `requirepass`、`auth-pass` 与 `user default` 哈希），三台完成后再启动哨兵并 `verify`；
  - 若确认 `user default` 哈希匹配、配置无误，则可能是运行中的 `redis-sentinel` 进程未加载新配置，逐台 `systemctl restart redis-sentinel` 后重试；
  - 可用 `grep -niE 'requirepass|auth-pass|sentinel-pass|aclfile|^[[:space:]]*user ' /etc/redis/redis.conf /etc/redis/sentinel.conf` 检查是否还有旧密码行/重复行（脚本改密时会合并 `requirepass` 重复行）。

### 4.4 04-cluster —— 3 主 3 从集群

```bash
cd redis/04-cluster
bash create-cluster.sh                              # 单机部署：默认随机密码生成 6 份节点配置
# 或指定密码：
REDIS_PASS='Str0ngPass_2026' bash create-cluster.sh
# 多网卡机器请显式指定：bash create-cluster.sh 192.168.1.100
```

验证：

```bash
cd .. && ./manage.sh cluster show-password
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning cluster info    # cluster_state:ok
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning cluster nodes   # 3 master + 3 slave
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning --cluster check 192.168.1.100:7000
# 读写验证（-c 启用集群重定向跟随）
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning -c set hello redis-cluster
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning -c get hello
```

多机部署（每台机器 1 个节点）说明见 `04-cluster/README.md`：各机器执行 `REDIS_PASS='同一密码' bash gen-configs.sh <本机IP>`，并在 redis-node-1 所在机器以同一 `REDIS_PASS` 执行 `create-cluster.sh`。

### 4.5 05-cluster-binary —— 裸机二进制 3 节点 × 2 实例（3 主 3 从）

适用于三台物理机/虚机、不使用 Docker 的生产多机场景。每台机器通过 `install-redis-node.sh` 部署 2 个 systemd 实例（默认 `7000`/`7001`，总线 `17000`/`17001`），三台共 6 个节点；三台完成后在任意一台执行 `create-cluster.sh` 建群（3 主 3 从、16384 slots，主从跨机分布）。

```bash
cd redis/05-cluster-binary
# 三台分别执行（REDIS_CLUSTER_NODES 三台一致；三台密码必须一致）
# 第 1 台：未指定 REDIS_PASS 时自动生成 20 位随机密码并打印，记下该密码
sudo REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
  bash install-redis-node.sh
# 第 2/3 台：传入第 1 台输出的同一个密码（或三台统一指定 REDIS_PASS）
sudo REDIS_PASS='第1台输出的密码' \
  REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
  bash install-redis-node.sh
# 三台安装完成后，在任意一台建群并验证
sudo bash create-cluster.sh
bash verify.sh
```

- 密码查看：`sudo ./manage.sh cluster-binary show-password`；
- 密码修改/重置（本机两个实例，三台需依次执行相同新密码，再 `verify`）：`sudo ./manage.sh cluster-binary change-password [新密码]` / `reset-password [新密码]`（支持 `-y` 免确认）；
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

以下示例假设宿主机 IP 为 `192.168.1.100`，扩容目标为 6 节点 → 8 节点（新增 1 主 1 从：7006 / 7007）。密码自动从现有配置读取/沿用，无需手工填写。

```bash
cd redis/04-cluster
PASS="$(../manage.sh cluster show-password | sed -n 's/^密码：//p')"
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
- **部署默认生成 20 位随机密码**（未指定 `REDIS_PASS` 且无已有配置时自动生成并打印）；可通过 `REDIS_PASS` 环境变量指定部署密码；重复部署/升级沿用已有密码。密码存放位置：

| 部署形态 | 密码保存位置（运行时生成，禁止提交） | 说明 |
| --- | --- | --- |
| 01-standalone | `/usr/local/redis/etc/redis.env`（0600 root:root，`REDIS_PASS`/`REDISCLI_AUTH`）+ `/usr/local/redis/etc/redis.conf` 的 `requirepass` | systemd 单元不再写死密码，停止由 SIGTERM 优雅处理 |
| 02-docker | `02-docker/.env`（0600，已加入 `.gitignore`） | compose 通过 `--requirepass ${REDIS_PASS}` 注入，缺失 `.env` 时拒绝启动 |
| 03-sentinel | `03-sentinel/conf/master.conf`、`replica1/2.conf`（`requirepass`/`masterauth`）与 `sentinel1/2/3.conf`（`sentinel auth-pass`） | `conf/` 已加入 `.gitignore`；healthcheck 从配置读取密码 |
| sentinel（裸机 `/etc/redis` 兼容布局） | `/etc/redis/redis.conf`（`requirepass`/`masterauth`）+ `/etc/redis/sentinel.conf`（`requirepass`/`sentinel auth-pass`），改密前备份 `*.bak-<时间戳>`（0600） | 三台需先停哨兵再执行相同新密码；改密后哨兵保持停止，三台完成后启动 |
| 04-cluster | `04-cluster/conf/node-1..6.conf`（`requirepass`/`masterauth`） | `conf/` 已加入 `.gitignore`；healthcheck 从节点配置读取密码 |
| 05-cluster-binary | `/etc/redis-cluster/redis.env`（0600 root:root）+ `/etc/redis-cluster/redis-7000.conf`、`redis-7001.conf`（`requirepass`/`masterauth`） | 每台均保存本机密码，三台必须一致 |

- **密码管理动作（均支持 `-y` 跳过确认）**：

| 动作 | 语义 | 适用形态 |
| --- | --- | --- |
| `show-password` | 读取并显示当前保存的密码（standalone 需 root） | standalone / docker / sentinel / cluster / cluster-binary |
| `change-password [新密码]` | **已知旧密码**，验证旧密码后修改；standalone/sentinel(Docker)/cluster/cluster-binary 通过 `CONFIG SET` 在线生效（哨兵同步更新 `masterauth` 与全部哨兵 `auth-pass`）；sentinel 裸机 `/etc/redis` 布局需先停三台哨兵、写配置并重启 `redis.service`（三台显式传同一新密码）；docker 单容器更新 `.env` 后重建容器（数据卷保留）；省略新密码则随机生成 | 同上（cluster-binary 仅本机两实例；sentinel 裸机布局必须显式传新密码） |
| `reset-password [新密码]` | **忘记旧密码**，不校验旧密码，直接重写配置/凭据并重启服务或容器；sentinel 裸机 `/etc/redis` 布局同样需先停三台哨兵并逐台执行相同新密码；省略新密码则随机生成；会短时中断服务 | 同上（cluster-binary 仅本机两实例；sentinel 裸机布局必须显式传新密码） |

- 密码规则：长度至少 8 位（建议 16 位以上），仅支持字母/数字/`._@%+=:,/?-`（避免空格、`|`、`&`、`#`、引号等破坏配置与 systemd/Compose 解析的字符）；自动生成的随机密码只含字母数字。
- 集群一致性：
  - `04-cluster` 单机 6 容器形态由 `../manage.sh cluster change-password|reset-password` 一次性更新全部 6 个节点；**多机部署（每台 1 节点）**需在各节点机器使用同一 `REDIS_PASS` 重新生成配置并重启，或逐节点同步修改；
  - `05-cluster-binary` 的密码动作只操作本机两个实例，**三台必须依次执行相同操作/相同新密码**，完成后在任意一台执行 `verify`；
  - `03-sentinel` Docker 形态的哨兵容器未设 `requirepass`，其 `sentinel auth-pass` 随数据节点密码由脚本自动更新；裸机 `deploy-node.sh` 布局的哨兵自身 `requirepass` 与 `sentinel auth-pass` 由 `manage.sh sentinel change-password|reset-password` 一起更新，但必须先停三台哨兵并三台显式传入同一新密码（详见 4.3.1）。

## 7. 生产建议

- 密码默认随机生成，建议使用 16 位以上强口令；通过 `REDIS_PASS` 指定部署密码后及时使用 `show-password` 归档或接入密钥管理，避免泄露命令行历史（可改用交互式或密码文件管理）。
- `bind 0.0.0.0` 依赖防火墙/安全组限制来源；条件允许可改为内网网卡 IP。
- 哨兵端口（26379-26381）未设密码，仅允许运维网段访问；若为 `redis-docker-build/deploy-node.sh` 裸机布局，哨兵自身设有 `requirepass`，改密时需一起更新（见 4.3.1）。
- `maxmemory` 按机器内存调整（建议不超过物理内存 70%）；持久化场景预留 fork 内存开销（与数据量同级）。
- Cluster 多机部署务必同时放行数据端口与总线端口，否则节点相互发现会失败。
- `05-cluster-binary` 在 ARM64（如麒麟 V10 64KB 页）源码编译时自动使用 `MALLOC=libc`，避免 jemalloc 启动报 `Unsupported system page size`。
- 修改/重置密码会使旧密码立即失效，请同步更新应用客户端与监控探针；`reset-password` 会重启服务/容器，请避开业务高峰。

## 8. 一键运维（manage.sh）

`redis/manage.sh` 是五种部署形态的统一运维入口：部署、启停、状态查看、密码管理、手动故障转移、在线备份、滚动升级与健康断言全部经 `./manage.sh <形态> <动作> [参数] [-y]` 完成。形态取值 `standalone | docker | sentinel | cluster | cluster-binary`；不带参数或 `./manage.sh help` 打印完整用法矩阵。各形态密码默认从配置文件/凭据文件自动读取；环境变量 `REDIS_PASS` 仅在需要临时覆盖当前密码时设置，不再要求写死固定密码。

`cluster-binary`（裸机二进制 3 节点）委托 `05-cluster-binary/manage-local.sh`，仅操作本机节点：`deploy / create / status / start / stop / restart / verify / show-password / change-password / reset-password / upgrade`，其中 `create` 在任意一台执行建群，`verify` 校验 6 实例 / 3 主 3 从 / 跨节点读写；密码修改/重置需在三台依次执行，完成后执行 `verify`。

### 8.1 用法矩阵（形态 × 动作）

| 动作 | standalone | docker | sentinel | cluster | 说明 |
| --- | --- | --- | --- | --- | --- |
| deploy | ✓ | ✓ | ✓（Docker 调 deploy.sh；裸机 `/etc/redis` 拒绝） | ✓（可选传宿主机 IP） | 从零一键部署到可用，**默认随机密码**，可用 `REDIS_PASS` 指定 |
| status | ✓ | ✓ | ✓（Docker / 裸机 `/etc/redis`） | ✓ | 服务/容器状态；哨兵打印主库 `info replication` + `sentinel master`（裸机显示本机数据节点与哨兵状态、主节点信息）；集群打印 6 节点 ping、`cluster info` 与精简拓扑 |
| start / stop / restart | ✓（systemctl） | ✓（compose） | ✓（Docker compose / 裸机 systemd 双服务） | ✓（compose 全体） | 启动 / 停止 / 重启 |
| show-password | ✓ | ✓ | ✓ | ✓ | 查看当前保存的密码；裸机 `/etc/redis` 布局分别显示数据节点密码、哨兵 `auth-pass` 与哨兵自身 `requirepass` |
| change-password `[新密码]` | ✓ | ✓ | ✓（Docker 在线；裸机需先停三台哨兵） | ✓ | 已知旧密码时修改；省略新密码随机生成（裸机哨兵必须显式传同一新密码）；需确认或 `-y` |
| reset-password `[新密码]` | ✓ | ✓ | ✓（Docker 重部署；裸机需先停三台哨兵） | ✓ | 忘记旧密码时重写配置并重启；省略新密码随机生成（裸机哨兵必须显式传同一新密码）；破坏性，需确认或 `-y` |
| failover | — | — | ✓（Docker） | ✓ `<master端口>` | 手动故障转移（破坏性，需确认或 `-y`） |
| backup `[目录]` | ✓ | ✓ | ✓（Docker，对当前主库） | ✓（逐节点，按 `node-N/` 存放） | BGSAVE 在线备份（轮询落盘完成后拷出 dump.rdb 及 appendonlydir） |
| upgrade `<版本>` | ✓（备份后重跑安装脚本） | ✓（sed 镜像 tag） | ✓（Docker，先两从库后主库再哨兵） | ✓（滚动升级，先所有从后所有主） | 升级（破坏性，需确认或 `-y`） |
| verify | ✓ | ✓ | ✓（Docker / 裸机 `/etc/redis`） | ✓ | 先执行 status，再做完整健康断言（集群 3 主 3 从、哨兵 num-slaves=2 等） |

### 8.2 典型示例

```bash
cd redis

# 0) 部署（默认随机密码，打印在输出中；指定密码用 REDIS_PASS）
./manage.sh cluster deploy                         # 随机密码部署 3 主 3 从集群
REDIS_PASS='Str0ngPass_2026' ./manage.sh cluster deploy 192.168.1.100   # 指定密码并显式传宿主机 IP

# 1) 密码管理（查看 / 已知旧密码修改 / 忘记旧密码重置）
./manage.sh standalone show-password
./manage.sh cluster show-password
./manage.sh sentinel change-password 'NewPass_2026' -y   # Docker 哨兵在线修改；裸机 /etc/redis 布局需先停三台哨兵（见 4.3.1）
./manage.sh cluster change-password 'NewPass_2026' -y    # 6 节点在线修改
./manage.sh cluster reset-password -y                    # 忘记密码：随机生成新密码并重启 6 节点
# 裸机二进制集群：三台依次执行相同操作/新密码，完成后任意一台 verify
sudo ./manage.sh cluster-binary show-password
sudo ./manage.sh cluster-binary change-password 'NewPass_2026' -y
sudo ./manage.sh cluster-binary verify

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

- `-y`：全局标志，可放在任意参数位置；跳过破坏性动作（`failover` / `upgrade` / `change-password` / `reset-password`）的交互确认。默认会提示 `输入 yes 继续`，输入非 `yes` 立即中止。
- `show-password`：读取当前保存的密码并打印来源；standalone 与 cluster-binary 需要 root 权限读取 0600 凭据文件；sentinel 裸机 `/etc/redis` 布局分别打印数据节点密码、哨兵 `auth-pass` 与哨兵自身 `requirepass`。
- `change-password [新密码]`：要求当前密码可认证；省略新密码时使用 `REDIS_NEW_PASS` 环境变量，否则随机生成。standalone / sentinel(Docker) / cluster / cluster-binary（本机）使用 Redis `CONFIG SET` 在线修改，不重启进程；docker 单容器更新 `.env` 后 `--force-recreate` 重建容器（数据卷保留）。**sentinel 裸机 `/etc/redis` 布局**必须先停三台 `redis-sentinel`、三台显式传入同一新密码，本机更新两份配置并重启 `redis.service`（哨兵保持停止），三台完成后逐台启动哨兵。
- `reset-password [新密码]`：不校验旧密码，直接重写配置/凭据并重启；适用于忘记密码或凭据文件与实例不一致。省略新密码时随机生成。docker 重新加载 `.env`；sentinel(Docker) 重新生成 6 份配置并重启容器；cluster 重建 6 节点容器（`nodes.conf`/数据卷保留）；sentinel 裸机 `/etc/redis` 布局与 `change-password` 相同（先停三台哨兵、显式传同一新密码、逐台执行并重启数据节点，哨兵保持停止）。
- `backup [目录]`：可选参数指定备份落盘目录，缺省为脚本所在目录下 `./backup-<时间戳>`（standalone 升级另会自动生成 `backup-upgrade-<时间戳>` 存放配置与数据备份）。集群形态逐节点备份到 `<目录>/node-1/` … `<目录>/node-6/`。
- `cluster failover <master端口>`：端口取 7000-7005，脚本自动在 `cluster nodes` 中定位该主节点的健康从库并对其执行 `cluster failover`，随后重印拓扑验证原主已降为 slave。
- `upgrade <版本>`：版本格式 `X.Y` 或 `X.Y.Z`。docker 系形态即替换 compose 镜像 tag；standalone 通过 `REDIS_VER` 环境变量覆盖（install-redis.sh 已支持）重跑安装脚本完成升级（沿用现有密码）；`cluster-binary` 打印逐台滚动升级步骤（不自动执行）。
- `REDIS_PASS`：部署时作为指定密码；运维时作为当前密码的临时覆盖（一般无需设置，脚本自动读取已保存密码）。`REDIS_NEW_PASS`：`change-password` / `reset-password` 省略位置参数时的新密码。

### 8.4 部署密码指定与存储速查

| 形态 | 指定密码部署命令 | 密码保存位置 |
| --- | --- | --- |
| standalone | `REDIS_PASS='强密码' bash 01-standalone/install-redis.sh` 或 `REDIS_PASS='强密码' ./manage.sh standalone deploy` | `/usr/local/redis/etc/redis.env`（0600）+ `redis.conf` |
| docker | `REDIS_PASS='强密码' bash 02-docker/deploy.sh` 或 `REDIS_PASS='强密码' ./manage.sh docker deploy` | `02-docker/.env`（0600） |
| sentinel | `REDIS_PASS='强密码' bash 03-sentinel/deploy.sh` 或 `REDIS_PASS='强密码' ./manage.sh sentinel deploy` | `03-sentinel/conf/*.conf` |
| sentinel（裸机 `/etc/redis`） | 由 `redis-docker-build/deploy-node.sh` 指定；改密用 `./manage.sh sentinel change-password|reset-password '强密码' -y`（三台先停哨兵并传同一新密码） | `/etc/redis/redis.conf` + `/etc/redis/sentinel.conf`（改密前 `*.bak-*` 备份） |
| cluster | `REDIS_PASS='强密码' bash 04-cluster/create-cluster.sh` 或 `REDIS_PASS='强密码' ./manage.sh cluster deploy` | `04-cluster/conf/node-1..6.conf` |
| cluster-binary | 三台统一 `REDIS_PASS='强密码' ... bash install-redis-node.sh`（仅首台随机时，其余两台传首台密码） | 每台 `/etc/redis-cluster/redis.env`（0600）+ 实例配置 |

