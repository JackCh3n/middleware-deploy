# Redis 8.12.2 裸机二进制 3 节点集群（05-cluster-binary，每节点 2 实例，3 主 3 从）

本目录提供 Redis 的**多机裸机集群方案**：三台独立机器/虚机，每台运行 2 个 Redis Cluster 实例（默认 `7000`/`7001`，集群总线 `17000`/`17001`），由 systemd 模板服务 `redis-cluster@<端口>` 托管，三台共 **6 个节点**，通过 `redis-cli --cluster create` 组成 **3 主 3 从、16384 slots** 的 Redis Cluster，容忍 1 台机器（1 主 1 从）故障并自动故障转移。

- 与 `04-cluster/` 的区别：`04-cluster` 是单机 6 容器 Docker Compose 演示形态；本目录是**三台机器、每台 2 个 systemd 实例**的真实多机裸机形态；
- 需要 Redis Cluster 协议客户端（处理 `MOVED`/`ASK`），如 `redis-cli -c` 或支持 Cluster 的 SDK；
- Redis 8.x 需要较新的 C 工具链（GCC 10+）；也可通过 `REDIS_BIN_DIR` 使用预编译 `redis-server`/`redis-cli` 跳过编译。

## 1. 架构

```text
        ┌────────────────────── 3 台机器（每台 2 个 Redis 实例，systemd 托管）──────────────────────┐
        │                                                                                        │
        │   redis1（IP1）                    redis2（IP2）                    redis3（IP3）          │
        │   ┌──────────────────────┐       ┌──────────────────────┐       ┌──────────────────────┐ │
        │   │ 7000 (master)        │       │ 7000 (master)        │       │ 7000 (master)        │ │
        │   │ 7001 (replica)       │       │ 7001 (replica)       │       │ 7001 (replica)       │ │
        │   │ systemd:             │       │ systemd:             │       │ systemd:             │ │
        │   │  redis-cluster@7000  │       │  redis-cluster@7000  │       │  redis-cluster@7000  │ │
        │   │  redis-cluster@7001  │       │  redis-cluster@7001  │       │  redis-cluster@7001  │ │
        │   │ /etc/redis-cluster   │       │ /etc/redis-cluster   │       │ /etc/redis-cluster   │ │
        │   │ /var/lib/redis-cluster│      │ /var/lib/redis-cluster│      │ /var/lib/redis-cluster││
        │   └──────────┬───────────┘       └──────────┬───────────┘       └──────────┬───────────┘ │
        │              │ 16384 slots / cluster bus 17000/17001 横向互通                 │           │
        │              └──────────────────────────────┴───────────────────────────────┘           │
        │        ▲                                                                               │
        │        └──── Cluster 客户端：redis-cli -c -h IP -p 7000/7001（任意实例均可访问）─────────┘ │
        └────────────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 每台机器 2 个实例：数据端口 `7000`/`7001`，总线端口默认为端口 +10000（`17000`/`17001`）；
- `cluster-announce-ip` 为本机节点 IP，`cluster-announce-port`/`cluster-announce-bus-port` 显式通告，确保跨机寻址；
- 建群顺序：3 台机器的 `7000` 端口作为 3 个主节点候选，3 台机器的 `7001` 端口作为 3 个副本候选；
  建群脚本传入顺序为 `IP1:7000 IP2:7000 IP3:7000 IP2:7001 IP3:7001 IP1:7001 --cluster-replicas 1`，主从跨机分布；
- 每台机器需放通：`7000-7001/tcp`、`17000-17001/tcp`（节点间与总线端口；生产仅限内网/可信网段）。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-redis-node.sh` | 单节点安装脚本：节点解析/本机识别 → OS 与依赖 → 停止旧实例/检查端口 → 安装 Redis 二进制（预编译目录或源码编译核心）→ 创建用户/目录 → 生成 `redis-7000.conf`/`redis-7001.conf`、`redis.env`、`cluster.env` 与 systemd 模板 `redis-cluster@.service` → 启动两个实例并等待 PONG |
| `redis-cluster.conf.tpl` | Redis Cluster 单实例配置模板（端口、总线端口、通告 IP、数据/日志目录、密码、AOF、cluster 参数） |
| `redis-cluster@.service` | systemd 模板服务单元（`User=redis`、`ExecStart` 读取 `/etc/redis-cluster/redis-%i.conf`；停止由 SIGTERM 优雅落盘，单元内不写死密码） |
| `create-cluster.sh` | 建群脚本：检查 6 实例 PONG → 防重复初始化 → `redis-cli --cluster create ... --cluster-replicas 1` → 等待 `cluster_state:ok` / 16384 slots / 6 节点 |
| `verify.sh` | 验证脚本：6 实例 PONG、每个实例 `cluster_state:ok`/16384/6/3、拓扑 3 主 3 从且主从跨机、跨节点读写一致并清理测试 key |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/create/status/start/stop/restart/verify/show-password/change-password/reset-password/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu/Debian），systemd 运行，root 或 sudo 权限；
2. 三台机器互相放通：数据端口 `7000-7001/tcp`、集群总线端口 `17000-17001/tcp`（仅内网/应用网段），应用网段访问 `7000-7001/tcp`；
3. 三台机器都放置本目录（`install-redis-node.sh`、`redis-cluster.conf.tpl`、`redis-cluster@.service`、`create-cluster.sh`、`verify.sh` 等）；
4. 确定三台机器可达 IP，例如 `192.168.10.41/42/43`，准备一致的节点列表（三台必须相同）：
   ```bash
   REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43"
   ```
5. 准备 Redis 二进制（三选一）：
   - **预编译二进制**：设置 `REDIS_BIN_DIR=/path/to/bin`（目录内需有可执行 `redis-server` 与 `redis-cli`），或把两个文件直接放到脚本同目录；
   - **本地源码包**：准备 `redis-8.12.2.tar.gz` 放到脚本同目录或 `/usr/local/src/`（也可 `REDIS_TARBALL=/path/...`），需要 `gcc`（8+，建议 10+）、`make`；
   - **在线下载**：无本地包时脚本从 `https://download.redis.io/releases/redis-8.12.2.tar.gz` 下载（官方下载页：`https://redis.io/downloads/`）；该源码包与 CPU 架构无关，x86_64 与 ARM64 通用，ARM64 自动使用 `MALLOC=libc` 编译；离线环境建议用前两种方式（预编译二进制须匹配目标架构）。
6. **密码**：部署未指定 `REDIS_PASS` 且本机无已有凭据时自动生成 20 位随机密码并打印；**三台节点必须使用同一密码**——第 1 台安装后把打印的密码传给第 2/3 台的 `REDIS_PASS`（或三台统一指定 `REDIS_PASS`）；仅支持字母/数字/`._@%+=:,/?-`，长度至少 8 位。

> 密码管理：`sudo ./manage.sh cluster-binary show-password` 查看；`sudo ./manage.sh cluster-binary change-password [新密码]` 在线修改本机两实例；`sudo ./manage.sh cluster-binary reset-password [新密码]` 忘记旧密码时重写配置并重启本机两实例（省略新密码均随机生成，支持 `-y` 免确认）。**三台需依次执行相同操作/相同新密码，完成后在任意一台执行 `verify`。**

> CentOS 7 自带 gcc 4.8 无法编译 Redis 8.x：请先安装并启用 SCL `devtoolset-11`（`yum install -y centos-release-scl devtoolset-11-gcc devtoolset-11-make`），或改用 `REDIS_BIN_DIR` 提供预编译二进制。

## 4. 三台部署与建群

### 4.1 安装每台节点

在三台机器上分别执行（`REDIS_CLUSTER_NODES` 三台完全一致，脚本按本机 IP 自动识别 `redis1/redis2/redis3`；三台密码必须一致）：

```bash
cd redis/05-cluster-binary
# 第 1 台：未指定 REDIS_PASS 时自动生成 20 位随机密码并打印，记下输出中的“访问密码”
sudo REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
     bash install-redis-node.sh
# 第 2/3 台：传入第 1 台输出的同一密码（或三台统一在安装前指定同一个 REDIS_PASS）
sudo REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
     REDIS_PASS="第1台输出的密码" \
     bash install-redis-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
     REDIS_NODE_NAME=redis1 REDIS_PASS="三台统一密码" \
     bash install-redis-node.sh
```

也可通过统一入口（等价）：

```bash
sudo REDIS_CLUSTER_NODES="redis1=192.168.10.41,redis2=192.168.10.42,redis3=192.168.10.43" \
     ./manage.sh cluster-binary deploy                 # 第 1 台随机密码；第 2/3 台加 REDIS_PASS="<第1台密码>"
```

安装脚本执行流程：

1. 校验 root、模板、`REDIS_CLUSTER_NODES`（恰好 3 个 `name=IPv4`，名称/IP 不重复）与端口参数；按本机 IP 匹配节点；
2. 识别操作系统（CentOS/RHEL 系、Kylin V10 yum、Ubuntu/Debian apt）与 systemd；
3. 处理密码：`REDIS_PASS` 优先 → 已有 `/etc/redis-cluster/redis.env`/实例配置沿用旧密码 → 首次未指定则自动生成 20 位随机密码并打印（并提示其余两台传入同一密码）；
4. 停止已有 `redis-cluster@7000`/`redis-cluster@7001`，检查 `7000/7001/17000/17001` 端口未被占用；
5. 准备二进制：`REDIS_BIN_DIR` → 脚本同目录预编译文件 → 源码包编译核心（`make -C src`，安装到 `/usr/local/redis`）；
6. 创建系统用户 `redis` 与目录 `/etc/redis-cluster`、`/var/lib/redis-cluster/7000|7001`、`/var/log/redis-cluster`（保留已有数据）；
7. 生成 `redis.env`（0600 root:root，含 `REDIS_PASS`/`REDISCLI_AUTH` 供运维与验证脚本读取）、两份 `redis-<port>.conf`（0640 root:redis，`requirepass`/`masterauth`）、`cluster.env`（不含密码）与 systemd 模板单元；
8. 启动并 enable `redis-cluster@7000`、`redis-cluster@7001`，等待本机两个实例返回 PONG（默认最多 90 秒）；
9. 可选 `WAIT_CLUSTER_TIMEOUT=120` 等待 `cluster_state:ok`（首次部署在三台安装完成前不会 ok，通常保持默认 0）。

### 4.2 三台安装完成后建群（只执行一次）

在**任意一台**节点执行（脚本读取 `/etc/redis-cluster/cluster.env` 与 `redis.env`）：

```bash
bash create-cluster.sh
# 或
./manage.sh cluster-binary create
```

`create-cluster.sh` 会检查 6 个实例 PONG，确认尚未初始化后执行：

```bash
redis-cli --cluster create \
  IP1:7000 IP2:7000 IP3:7000 \
  IP2:7001 IP3:7001 IP1:7001 \
  --cluster-replicas 1 --cluster-yes
```

并等待 `cluster_state:ok`、`cluster_slots_assigned:16384`、`cluster_known_nodes:6`。若集群已经 `ok`，脚本直接提示已初始化并退出。

### 4.3 验证

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

验证脚本检查：

1. 6 个实例（3 台 × `7000`/`7001`）均返回 `PONG`；
2. 每个实例 `cluster_state:ok`、`cluster_slots_assigned:16384`、`cluster_known_nodes:6`、`cluster_size:3`；
3. `cluster nodes` 共 6 节点、3 个 master + 3 个 slave，槽位合计 16384，每个 slave 对应 master 且主从不在同一台机器；
4. 通过 `redis1:7000` 写入测试 key（`-c` 自动跟随重定向），从 `redis2:7000`、`redis3:7001` 读取并比对内容，最后删除测试 key。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `REDIS_CLUSTER_NODES` | 无（必填，或复用 `/etc/redis-cluster/cluster.env`） | `redis1=IP1,redis2=IP2,redis3=IP3`，恰好 3 个节点，三台一致 |
| `REDIS_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `REDIS_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `REDIS_PASS` | 已有 `redis.env`/配置值；首次未指定则自动生成 20 位随机密码 | 集群访问密码，三台必须一致；多机部署第 2/3 台须传第 1 台输出的密码，或三台统一指定 |
| `REDIS_BASE_PORT` | `7000` | 单机第一个实例端口，第二个实例为 `+1`，总线端口为端口 `+10000` |
| `REDIS_VER` | `8.12.2` | 源码包版本 |
| `REDIS_TARBALL` | 空 | 指定本地源码包路径 |
| `REDIS_DOWNLOAD_URL` | 官方地址 | 覆盖源码包下载地址（内网镜像） |
| `REDIS_SHA256` | 空 | 可选源码包 SHA256 校验值 |
| `REDIS_BIN_DIR` | 空 | 指定预编译二进制目录（含 `redis-server`、`redis-cli`），跳过源码编译 |
| `REDIS_SKIP_BUILD` | `0` | 设为 `1` 禁止源码构建（纯离线且使用预编译二进制） |
| `REDIS_MAXMEMORY` | `2gb` | 每个实例的 `maxmemory` |
| `WAIT_TIMEOUT` | `90` | 等待本机实例 PONG 超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 安装后等待 `cluster_state:ok` 超时（秒）；`0` 不等待，三台完成后执行 `create-cluster.sh` |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/usr/local/redis/bin/redis-server`、`redis-cli` | Redis 8.12.2 二进制（预编译或源码编译安装） |
| `/etc/redis-cluster/redis-7000.conf`、`redis-7001.conf` | 两个实例的 Cluster 配置（0640 root:redis）：`cluster-enabled yes`、通告 IP/端口/总线端口、`requirepass`/`masterauth`、AOF/RDB、`dir`、`logfile` |
| `/etc/redis-cluster/redis.env` | 凭据文件（0600 root:root），包含 `REDIS_PASS=<密码>` 与 `REDISCLI_AUTH=<密码>`，供 `manage-local.sh` / `create-cluster.sh` / `verify.sh` 读取 |
| `/etc/redis-cluster/cluster.env` | 本节点集群元数据（0640 root:redis）：`REDIS_CLUSTER_NODES`、`REDIS_NODE_NAME`、`REDIS_NODE_IP`、`REDIS_BASE_PORT`、`REDIS_PORT1`、`REDIS_PORT2`、`REDIS_VERSION` |
| `/etc/systemd/system/redis-cluster@.service` | systemd 模板单元，实例名即数据端口（`redis-cluster@7000`、`redis-cluster@7001`）；停止由 SIGTERM 优雅落盘，单元内不写死密码 |
| `/var/lib/redis-cluster/7000`、`7001` | 各实例数据目录（`nodes.conf`、`dump.rdb`、`appendonlydir/`，0750 redis:redis） |
| `/var/log/redis-cluster/7000.log`、`7001.log` | 各实例日志文件 |

## 7. 日常运维

统一运维入口（本机节点）：

```bash
./manage.sh cluster-binary status          # 两个实例 systemd 状态、PING、cluster info/nodes
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary show-password   # 查看本机保存的密码（需 root）
./manage.sh cluster-binary change-password 'NewPass_2026' -y   # 在线修改本机两实例（需 root）
./manage.sh cluster-binary reset-password -y                   # 忘记密码：随机生成并重启本机两实例（需 root）
./manage.sh cluster-binary create          # 建群（三台安装完成后执行一次）
./manage.sh cluster-binary verify          # 集群级验证
./manage.sh cluster-binary upgrade 8.12.2  # 打印逐节点滚动升级步骤
```

> **裸机集群密码操作注意**：`change-password` / `reset-password` 仅作用本机两个实例。Redis Cluster 三台节点密码必须一致，请在 redis1/redis2/redis3 **依次执行相同操作并传入相同新密码**（可逐台执行 `sudo ./manage.sh cluster-binary change-password '同一新密码' -y`），三台全部完成后在任意一台执行 `./manage.sh cluster-binary verify` 确认 6 实例 / 3 主 3 从 / 跨节点读写正常。若忘记密码，三台都执行 `reset-password`（省略密码时可在每台指定同一个新密码，避免每台随机不同）。

手动常用命令：

```bash
# 本机实例状态
systemctl status redis-cluster@7000 redis-cluster@7001
REDISCLI_AUTH="$(grep '^REDISCLI_AUTH=' /etc/redis-cluster/redis.env | cut -d= -f2-)" \
  /usr/local/redis/bin/redis-cli -p 7000 cluster info

# 从任意机器查看集群拓扑
/usr/local/redis/bin/redis-cli -h IP1 -p 7000 -a '<密码>' --no-auth-warning cluster nodes
/usr/local/redis/bin/redis-cli -h IP1 -p 7000 -a '<密码>' --no-auth-warning --cluster check IP1:7000

# 读写测试（-c 跟随 MOVED 重定向）
/usr/local/redis/bin/redis-cli -h IP1 -p 7000 -a '<密码>' --no-auth-warning -c set hello redis-cluster
/usr/local/redis/bin/redis-cli -h IP2 -p 7001 -a '<密码>' --no-auth-warning -c get hello

journalctl -u redis-cluster@7000 -n 100 --no-pager
```

手动故障转移（用从节点接管某个主节点，破坏性操作前请确认集群健康）：

```bash
# 查看当前主从关系与节点 ID
redis-cli -h IP1 -p 7000 -a '<密码>' --no-auth-warning cluster nodes
# 在该主节点的某个从节点实例上执行（示例：IP2:7001）
redis-cli -h IP2 -p 7001 -a '<密码>' --no-auth-warning cluster failover
```

## 8. 安全与注意事项

- **密码**：部署默认随机生成并在结果中打印，不再使用固定默认密码；三台必须统一（其余两台传入第 1 台输出的随机密码，或三台统一指定 `REDIS_PASS`）；`redis.env` 仅 root 可读（0600），配置中 `requirepass`/`masterauth` 保持一致；查看/修改/重置用 `./manage.sh cluster-binary show-password|change-password|reset-password`，修改/重置后三台需依次执行并 `verify`；
- **端口**：`7000-7001` 应用/节点网段，`17000-17001` 仅三节点内网互通，**不要暴露公网**；
- **无 TLS 默认**：当前未启用 TLS/ACL，仅适用于隔离内网或演练环境；生产请启用 TLS、独立业务 ACL 用户并限制来源；
- **数据安全**：升级/重装/迁移前备份 `/etc/redis-cluster`、`/usr/local/redis` 与 `/var/lib/redis-cluster`；不要清空 `nodes.conf` 或单机数据目录；
- **集群一致性**：不要把 `cluster-require-full-coverage` 之外的故障节点长期隔离；出现 `cluster_state:fail` 时先检查集群总线端口与节点间网络；
- **离线环境**：提前准备源码包或预编译二进制，设置 `REDIS_BIN_DIR`/`REDIS_TARBALL`，并保持三台版本一致。