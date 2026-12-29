# Memcached 运维方案总览

本目录提供 Memcached 在 Linux（CentOS 7/8/9、Ubuntu 20.04/22.04）上的四种落地形态：裸机单机、Docker 单机、Docker twemproxy + 3 节点「集群」、裸机二进制 3 节点分片集群（每台 memcached + nutcracker）。所有 bash 脚本均为严格模式（`set -euo pipefail`）下的完整可执行脚本；Docker 部署统一使用 Compose V2 语法、固定镜像 tag（`memcached:1.6.47-alpine`）、`restart: unless-stopped`、固定 container_name 与自定义 bridge 网络，并尽量配置 healthcheck。

> **官方下载页与架构**：`https://memcached.org/downloads`（源码包与发行版包）。Linux 发行版包管理器按本机架构提供 x86_64/aarch64 包，或使用源码包在 x86_64/ARM64 上直接编译。

## 1. 特性与边界

Memcached 是高性能**纯内存** KV 缓存：数据全部驻留内存、读写微秒级、单机可承载 10 万+ QPS。使用前必须认清它的边界：

| 特性 | 边界说明 |
| --- | --- |
| 纯内存 KV | 数据不落盘，内存满后按 LRU 淘汰；读写性能极高，但容量受内存上限约束 |
| 无持久化 | **进程重启 / 机器宕机后数据全部丢失**，只能当缓存，绝不能当存储 |
| 无内建鉴权 | 没有账号密码体系，谁能连上 11211 谁就能任意读写删除数据 |
| 无内建集群 | 原生不支持数据分片与主从副本，水平扩展依赖客户端哈希或代理层 |
| 多线程模型 | 基于 libevent，`-t` 指定工作线程数（默认 4），多线程共享同一份内存 |

> **安全红线（必读）**：Memcached 无内建鉴权，且历史上默认开启 UDP 监听，曾沦为 UDP 反射放大攻击（DRDoS）的最大放大源之一（放大倍数可达上万倍）。因此：
> 1. **11211 端口必须用安全组 / 防火墙限制来源**，只放行应用服务器网段，严禁对公网开放；
> 2. 本方案所有形态统一 **`-U 0` 禁用 UDP 监听**；
> 3. 能绑内网 IP 就不要绑 `0.0.0.0`；同机自用（仅本机进程访问）可直接绑 `127.0.0.1`。

## 2. 四种部署形态

| 形态 | 目录 | 说明 | 一句话验证 |
| --- | --- | --- | --- |
| 裸机单机 | `01-standalone/` | systemd 直装，CentOS/Ubuntu 双分支一键脚本（`-m 2048 -c 65536 -U 0`） | `echo stats \| nc 127.0.0.1 11211 \| head` |
| Docker 单机 | `02-docker/` | Compose V2 单容器 + healthcheck（`-m 1024 -c 8192 -U 0`） | `docker compose ps` 后执行上一行命令 |
| Docker twemproxy + 3 节点「集群」 | `03-cluster/` | 双 twemproxy 代理 + 3 个 memcached，**代理侧** ketama 一致性哈希分片 | `bash verify.sh` |
| 裸机二进制 3 节点分片集群 | `04-cluster-binary/` | 三台机器每台 `memcached-cluster`（11211）+ `nutcracker`（代理 22121 / stats 22222） | `bash verify.sh` |

> 03-cluster 与 04-cluster-binary 的「集群」均指代理侧分片：数据分散在 3 个后端节点，但**没有任何副本**，任一节点重启其上数据即丢失（需回源预热）。Memcached 原生没有集群协议，任何"集群"能力都来自客户端或代理层；04-cluster-binary 三台均运行配置一致的 nutcracker（三代理等价，可客户端配置多代理地址或前置 LB/VIP）。

## 3. 水平扩展三种方式对比

| 方式 | 原理 | 优点 | 缺点 | 一句话点评 |
| --- | --- | --- | --- | --- |
| 客户端一致性哈希 | 应用内按 ketama 哈希直接把 key 路由到某个节点，无中间层 | 性能最好（无代理转发开销）、运维简单、无单点 | 增删节点时缓存失效较多；每种语言的客户端都要正确实现一致性哈希 | 中小规模、语言栈统一时首选 |
| twemproxy 代理 | 应用只连代理一个地址，代理按 ketama 一致性哈希分发到后端集群 | 对应用完全透明（感知不到后端有几个节点）、ketama 一致性哈希、支持故障节点自动剔除（auto_eject_hosts） | 代理层自身是单点，需要自身高可用（双 proxy + keepalived VIP 或客户端多地址） | 本方案 03-cluster 采用 |
| mcrouter | facebook 出品的 memcached 路由代理，支持多机房区域感知、副本、多池路由 | 超大规模（多机房、数千节点、跨区域）场景下久经验证 | 运维复杂度高、社区活跃度一般、国内实践少 | facebook 级超大规模再考虑 |

选型建议：节点少、语言单一 → 客户端一致性哈希；多语言技术栈、希望对应用透明 → twemproxy；多机房超大规模 → mcrouter。

## 4. 关键启动参数说明

| 参数 | 含义 | 本方案取值 | 说明 |
| --- | --- | --- | --- |
| `-m <MB>` | 最大缓存内存（MB） | 裸机 2048 / Docker 1024 / 集群单节点 512 | 超出后按 LRU 淘汰（stats 的 evictions 会增长）；建议不超过物理内存的 60%~70% |
| `-c <num>` | 最大并发连接数 | 裸机 65536 / Docker 8192 | 按应用连接池总连接数评估并留余量，超限时新连接被直接拒绝 |
| `-U 0` | 禁用 UDP 监听 | 恒为 0 | **必设**，防被利用做 UDP 反射放大攻击；本方案所有形态统一禁用 |
| `-t <num>` | 工作线程数 | 默认 4 | 建议 = CPU 核数，一般不超过 8，再多收益递减 |
| `-l <addr>` | 监听地址 | 0.0.0.0（限内网） | 必须配合安全组/防火墙限制来源；仅本机使用可绑 127.0.0.1 |
| `-u <user>` | 运行用户（依赖包服务） | memcached（CentOS）/ memcache（Ubuntu） | 裸机二进制集群由 systemd `User=` 降权运行，无需 `-u` 参数 |

## 5. 验证命令

```bash
# 1) 存活与整体统计（重点看 curr_items / get_hits / evictions / version）
echo stats | nc 127.0.0.1 11211 | head

# 2) 写入协议：set <key> <flags> <exptime> <bytes>\r\n<数据块>\r\n
#    hello 为 key，0 为 flags，60 为过期秒数，5 为数据字节数（"world" 正好 5 字节）
printf 'set hello 0 60 5\r\nworld\r\n' | nc 127.0.0.1 11211
# 返回 STORED 表示写入成功

# 3) 读取协议：get <key>\r\n
printf 'get hello\r\n' | nc 127.0.0.1 11211
# 返回:
# VALUE hello 0 5
# world
# END

# 4) 删除
printf 'delete hello\r\n' | nc 127.0.0.1 11211
# 返回 DELETED

# 5) 命中率与淘汰检查
echo stats | nc 127.0.0.1 11211 | grep -E 'get_hits|get_misses|curr_items|evictions'
```

> 说明：不同发行版的 nc 在服务器不主动断开时会等待，脚本化场景建议加 `timeout` 包裹，例如 `echo stats | timeout 5 nc 127.0.0.1 11211`。

## 6. 缓存穿透 / 雪崩一句话建议

- **穿透**（查询根本不存在的 key，每次都打到数据库）：对"确认不存在"的结果也缓存空值并给短 TTL（30~60 秒），或用布隆过滤器在入口拦截。
- **雪崩**（大量 key 同一时刻过期或缓存节点重启，请求洪峰砸向数据库）：TTL 加随机抖动（如 300±60 秒）、集群重启后做预热，并给数据库保留限流兜底。
- **击穿**（单个热点 key 失效瞬间打爆数据库）：热点 key 用互斥锁 / singleflight 单飞回源，或采用逻辑过期永不失效。

## 7. 目录结构

```text
memcached/
├── README.md                    # 本文件：总览、形态对比、参数与验证
├── 01-standalone/               # 裸机单机（systemd，CentOS/Ubuntu 双分支）
│   └── install-memcached.sh     # 一键安装+配置+自启+验证脚本
├── 02-docker/                   # Docker 单机
│   └── docker-compose.yml       # memcached:1.6.47-alpine + healthcheck
├── 03-cluster/                  # Docker twemproxy + 3 节点「集群」（代理侧分片）
│   ├── docker-compose.yml       # mc1/mc2/mc3 + twemproxy1/twemproxy2
│   ├── Dockerfile               # ubuntu:22.04 现场编译 nutcracker(twemproxy)
│   ├── nutcracker.yml           # 代理配置：ketama 分片、故障剔除
│   ├── verify.sh                # 写 20 个 key 验证分片与读写命中
│   ├── stop-all.sh              # 停止并清理
│   └── README.md                # 架构图、启动步骤、生产要点
└── 04-cluster-binary/           # 裸机二进制 3 节点分片集群（每台 memcached + nutcracker）
    ├── install-memcached-node.sh # 单节点安装（memcached + nutcracker，systemd）
    ├── memcached-cluster.service # memcached 服务模板（-U 0 禁 UDP）
    ├── nutcracker.service       # twemproxy 代理服务模板
    ├── nutcracker.yml.tpl       # 代理配置模板（ketama/md5/auto_eject_hosts）
    ├── verify.sh                # 3 节点分片 + 跨代理读写校验
    ├── manage-local.sh          # 本机运维入口（被 manage.sh cluster-binary 转发）
    └── README.md                # 裸机二进制架构/部署/离线/安全
```

## 8. 一键运维（manage.sh）

四种部署形态的统一运维入口，用法：`./manage.sh <形态> <动作> [参数] [-y]`，
形态取值 `single`（裸机）/ `docker`（单容器）/ `cluster`（Docker 分片集群）/ `cluster-binary`（裸机二进制 3 节点分片集群）。
随时执行 `./manage.sh help` 查看完整中文用法矩阵。

`cluster-binary`（`04-cluster-binary/`）委托 `manage-local.sh`，仅操作本机节点：`deploy / status / start / stop / restart / verify / upgrade`；三台分别 `deploy`（需 `MEMCACHED_CLUSTER_NODES` 与 root），全部完成后任意一台 `verify`。

动作矩阵：

| 动作 | single（裸机） | docker（单容器） | cluster（分片集群） |
| ---- | ---- | ---- | ---- |
| `deploy` | root 检测后调 `01-standalone/install-memcached.sh` | `docker compose up -d` + 等健康检查 | `docker compose up -d --build` + 等 5 个容器就绪 |
| `status` / `stats` | systemctl + 核心 stats / 完整 stats + `stats items` | 同左（经容器内 nc） | 三节点 stats 摘要 + 双 proxy 状态 + proxy 自身 stats；`stats` 额外打印三节点 key 分布对比 |
| `start` / `stop` / `restart` | `systemctl` 对应操作 | `docker compose` 对应操作（保留数据卷） | 同左 |
| `flush` ⚠ | `flush_all`（需 yes） | 同左 | 逐节点直发（twemproxy 不转发 flush_all，实测验证）（需 yes） |
| `drain <mcN>` ⚠ | — | — | **安全摘除节点**：注释 nutcracker.yml 对应 servers 行并重启双 proxy（换机/换内存的运维窗口用） |
| `undrain <mcN>` | — | — | 节点回归 ketama 环（恢复配置行并重启 proxy） |
| `upgrade <tag>` ⚠ | 打印 yum/apt 升级指引（不自动执行） | sed 换镜像 tag → `up -d` → 版本验证 | **滚动升级 mc3→mc2→mc1**（逐节点等 stats 恢复再下一个，twemproxy auto_eject_hosts 自动摘除重启节点）+ 重建双 proxy |
| `verify` | set/get 文本协议往返断言 | 同左 | 调用 `03-cluster/verify.sh` |

⚠ = 破坏性动作：默认需交互输入 `yes` 确认（缓存清空/节点摘除/服务重启后业务会集中回源数据库）；
追加全局参数 `-y`（位置不限）可跳过确认，适用于自动化脚本。

典型示例：

```bash
sudo ./manage.sh single deploy              # 裸机一键安装（-m 2048 -c 65536 -U 0）
./manage.sh cluster deploy                  # 一键构建并启动 twemproxy 分片集群
./manage.sh cluster stats                   # 三节点 key 分布对比（curr_items 求和校验）
./manage.sh cluster upgrade 1.6.47-alpine   # 滚动升级 mc3→mc2→mc1 + 重建双 proxy
./manage.sh cluster drain mc2               # 运维窗口安全摘除 mc2（换机/换内存）
./manage.sh cluster undrain mc2             # mc2 回归 ketama 环（冷启动，命中率短暂下降）
./manage.sh cluster flush                   # 清空全部缓存（逐节点直发，需输入 yes）

# 裸机二进制 3 节点集群（三台分别 deploy，任意一台 verify）
sudo MEMCACHED_CLUSTER_NODES="mc1=IP1,mc2=IP2,mc3=IP3" ./manage.sh cluster-binary deploy
./manage.sh cluster-binary verify
```

运维要点：memcached 无副本，`drain`/`upgrade` 期间被摘除节点上的数据即丢失，请安排在
低峰期并配合回源预热；twemproxy 双实例共享同一份 nutcracker.yml 与 hash 环，`drain`/
`undrain` 改配置后两个 proxy 都会自动重启生效。

## 9. ARM64 / 信创环境（离线）

本方案已在 **银河麒麟 V10 aarch64（Kunpeng-920，64KB 页，cgroup v1，无外网）** 上实测
02-docker 与 03-cluster 全项通过，结论见 `../docs/memcached-arm-test-report.md`。
信创离线环境的 Docker 安装与镜像导入步骤见 `../docs/arm-offline-deploy.md`，要点：

| 事项 | 做法 |
| --- | --- |
| Docker 版本 | Kylin 自带源只有 `docker-engine 18.09` + `docker-compose 1.22(v1)`，**不支持本文的 Compose V2 写法**；改用 `download.docker.com/linux/static/stable/aarch64` 的静态包 + Compose V2 插件 |
| 镜像准备 | 联网机器 `docker pull --platform linux/arm64 memcached:1.6.47-alpine` → `docker save` → 目标机 `docker load`（官方镜像有多架构变体） |
| 03-cluster 构建 | 原 Dockerfile 需 `apt-get`/`git clone`，**离线目标机无法现场编译**；在联网机器 `docker buildx build --platform linux/arm64`（QEMU，实测约 20 分钟）后导入，目标机 `docker compose up -d --no-build` |
| 04-cluster-binary 离线 | 需准备 `memcached` 系统包、编译工具链与 `nutcracker` 预编译二进制（`NUTCRACKER_BIN`）或 `twemproxy.tar.gz`（`TWEMPROXY_TARBALL`）；离线机优先使用预编译二进制，避免现场编译 |
| 升级 | `upgrade` 会拉取新镜像，离线须先导入目标 tag 的镜像再执行 |
| 宿主工具 | 麒麟最小化缺 `nc`：`yum install -y nmap-ncat`（`verify.sh` 与部分验证需要） |
| 64KB 页 | **memcached 不受影响**（不用 jemalloc）；该坑只影响自编译 Redis 等使用 jemalloc 的软件 |
| 宿主无 nc 时 | `manage.sh` 会自动降级为「经容器内 busybox nc 直发」，功能等价（ARM 实测该分支可用） |
