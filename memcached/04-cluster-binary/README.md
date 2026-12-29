# Memcached + twemproxy 裸机二进制 3 节点分片集群（04-cluster-binary）

本目录提供 Memcached 的**多机裸机分片集群方案**：三台独立机器/虚机，每台运行 1 个 `memcached`（`11211/tcp`，systemd 服务 `memcached-cluster`）与 1 个 `twemproxy`（`nutcracker`，代理端口 `22121/tcp`、stats 端口 `22222/tcp`，systemd 服务 `nutcracker`）。三个 `nutcracker` 配置完全一致，后端均指向三台机器的 `11211`，共享同一个 **ketama + md5** 一致性哈希环；客户端可连接任意节点的 `22121` 端口，由代理按 key 哈希分片到 3 个后端。

- 与 `03-cluster/` 的区别：`03-cluster` 是单机多容器 Docker Compose 演示形态；本目录是**三台机器、每台 memcached + nutcracker 各 1 个 systemd 服务**的真实多机裸机形态；
- Memcached 原生无集群协议、无副本、无持久化：本方案是**代理侧分片**，任一后端节点重启/宕机其上缓存数据即丢失（需回源预热）；`twemproxy` 配置 `auto_eject_hosts` 可临时摘除故障后端；
- 每个节点同时承担存储与代理角色，三代理之间等价（无主从/无选主），客户端可直接配置多个代理地址或前置 LB/VIP 实现代理层高可用；
- **安全红线**：Memcached 无内建鉴权，所有实例统一 `-U 0` 禁用 UDP 防反射放大攻击；`11211`、`22121`、`22222` 必须限制为应用/运维内网，严禁暴露公网。

## 1. 架构

```text
        ┌──────────────────── 3 台机器（每台 memcached + nutcracker，systemd 托管）────────────────────┐
        │                                                                                          │
        │   mc1（IP1）                       mc2（IP2）                       mc3（IP3）               │
        │   ┌──────────────────────┐         ┌──────────────────────┐         ┌──────────────────────┐│
        │   │ memcached :11211     │         │ memcached :11211     │         │ memcached :11211     ││
        │   │   -m 512 -c 8192 -U 0│         │   -m 512 -c 8192 -U 0│         │   -m 512 -c 8192 -U 0││
        │   │ nutcracker :22121    │         │ nutcracker :22121    │         │ nutcracker :22121    ││
        │   │   ketama/md5         │         │   ketama/md5         │         │   ketama/md5         ││
        │   │   stats :22222       │         │   stats :22222       │         │   stats :22222       ││
        │   └──────────┬───────────┘         └──────────┬───────────┘         └──────────┬───────────┘│
        │              │ 三个代理配置相同：后端 IP1:11211,IP2:11211,IP3:11211，共享同一 ketama 环 │         │
        │              └──────────────────────────────────┴──────────────────────────────────┘         │
        │        ▲                                                                                 │
        │        └──── 应用/客户端：连接任意节点 IP:22121（如经 LB/VIP），代理按 key 分片转发到三后端 ──┘ │
        └──────────────────────────────────────────────────────────────────────────────────────────┘
```

设计要点：

- 三个节点部署**完全相同**：`memcached-cluster.service` + `nutcracker.service`，配置模板分别生成 `/etc/memcached-cluster/cluster.env` 与 `/etc/nutcracker/nutcracker.yml`；
- `nutcracker` 后端列表为 `IP1:11211:1`、`IP2:11211:1`、`IP3:11211:1`，等权 ketama 环；
- 使用独立 `memcached-cluster.service`（`User=<运行用户>` 由 systemd 降权）直接运行 `/usr/bin/memcached -p 11211 -m 512 -c 8192 -l 0.0.0.0 -U 0 -t 4`，不依赖发行版 `/etc/memcached.conf` / `/etc/sysconfig/memcached`；若系统自带 `memcached.service` 在运行会被停止并禁用，避免占用 11211；
- `nutcracker` 以同一非 root 用户运行（由运行用户启动，端口均为 1024 以上），`Stats` 端口由 `-s 22222` 指定。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-memcached-node.sh` | 单节点安装脚本：节点解析/本机识别 → OS 识别与装包（memcached、gcc/make/autoconf/automake/libtool、nc）→ 停止旧服务/检查端口 → 准备 nutcracker 二进制（预编译或源码编译）→ 生成 `nutcracker.yml`、systemd 服务单元与 `cluster.env` → 启动并等待 memcached stats / nutcracker 22121 就绪 |
| `nutcracker.yml.tpl` | 代理配置模板（`__PROXY_PORT__`、`__BACKEND_SERVERS__` 占位符；ketama/md5、auto_eject_hosts） |
| `memcached-cluster.service` | memcached 节点 systemd 服务模板 |
| `nutcracker.service` | twemproxy 代理 systemd 服务模板 |
| `verify.sh` | 集群验证脚本：3 节点 memcached stats 与 nutcracker 22121/stats 可达、通过 node1 代理写 60 个唯一 key、三后端 `curr_items` 增量 >0 且总和=60、通过 node2/node3 代理读取样本 key 一致 |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/status/start/stop/restart/verify/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通：memcached `11211/tcp`、nutcracker `22121/tcp`（节点间/应用/代理互相访问后端）；应用客户端连接代理 `22121/tcp`；`22222/tcp` 仅运维网段采集监控；
3. 三台机器都放置本目录（`install-memcached-node.sh`、`nutcracker.yml.tpl`、两个 `.service` 模板、`verify.sh` 等）；
4. 确定三台机器可达 IP，例如 `192.168.10.71/72/73`，节点列表三台一致：
   ```bash
   MEMCACHED_CLUSTER_NODES="mc1=192.168.10.71,mc2=192.168.10.72,mc3=192.168.10.73"
   ```
5. 准备 nutcracker（twemproxy）二进制（三选一）：
   - **预编译**：`NUTCRACKER_BIN=/path/to/nutcracker`，或直接把可执行 `nutcracker` 放到脚本同目录；
   - **本地源码包**：`TWEMPROXY_TARBALL=/path/to/twemproxy.tar.gz`（也自动查找脚本同目录 `twemproxy.tar.gz`），需要 `gcc`、`make`、`autoconf`、`automake`、`libtool`；
   - **在线下载**：无本地包时从 `https://codeload.github.com/twitter/twemproxy/tar.gz/refs/heads/master` 下载源码编译（可用 `TWEMPROXY_VER` 或 `TWEMPROXY_URL` 覆盖）；项目/发布页：`https://github.com/twitter/twemproxy`；twemproxy 源码与 CPU 架构无关，x86_64 与 ARM64 均使用同一份源码编译，预编译二进制须匹配目标架构。
6. 内存与连接数：默认每节点 `MC_MEM_MB=512`、`MC_MAX_CONN=8192`、`MC_THREADS=4`，按机器内存与业务连接池调整（建议内存不超过物理内存 60%~70%）。

## 4. 三台部署

### 4.1 直接执行安装脚本

在三台机器上分别执行（`MEMCACHED_CLUSTER_NODES` 三台完全一致，脚本按本机 IP 自动识别 `mc1/mc2/mc3`）：

```bash
cd memcached/04-cluster-binary
sudo MEMCACHED_CLUSTER_NODES="mc1=192.168.10.71,mc2=192.168.10.72,mc3=192.168.10.73" \
     bash install-memcached-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo MEMCACHED_CLUSTER_NODES="..." MC_NODE_NAME=mc1 bash install-memcached-node.sh
```

也可通过统一入口（等价）：

```bash
sudo MEMCACHED_CLUSTER_NODES="mc1=...,mc2=...,mc3=..." \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、模板、`MEMCACHED_CLUSTER_NODES`（恰好 3 个 `name=IPv4`）与端口/内存参数；按本机 IP 匹配节点；
2. 识别操作系统（EL 7/8/9、Kylin V10 yum、Ubuntu 20.04/22.04 apt），安装 `memcached`、编译工具链、`nc` 等依赖；
3. 停止已有 `nutcracker`/`memcached-cluster`/系统 `memcached` 服务（禁用系统 `memcached.service`），检查 `11211/22121/22222` 端口空闲；
4. 准备 `/usr/local/sbin/nutcracker`（`NUTCRACKER_BIN` → 脚本同目录 → `twemproxy.tar.gz` → 在线下载源码编译安装）；
5. 生成 `/etc/nutcracker/nutcracker.yml`（三后端 IP、ketama/md5、auto_eject_hosts）与两个 systemd 服务单元；
6. 写 `/etc/memcached-cluster/cluster.env`（无密钥），`enable` 并重启两个服务；
7. 等待本机 memcached `stats` 响应 `STAT pid` 与 nutcracker `22121` 端口可连接（默认最多 90 秒）；
8. 打印节点角色、代理后端列表与后续步骤。

三台都安装完成后，在**任意一台**执行验证：

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

> 说明：三台可顺序执行；每台安装完成后本机 `/etc/nutcracker/nutcracker.yml` 已包含三台后端，但其余节点未启动前对应后端不可用，`auto_eject_hosts` 会临时摘除并在其上线后重试，属正常现象。三台全部完成后 `verify.sh` 会校验分片与跨代理读写。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `MEMCACHED_CLUSTER_NODES` | 无（必填，或复用 `/etc/memcached-cluster/cluster.env`） | `mc1=IP1,mc2=IP2,mc3=IP3`，恰好 3 个节点，三台一致 |
| `MC_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `MC_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `MEMCACHED_PORT` | `11211` | memcached 监听端口（三台一致） |
| `PROXY_PORT` | `22121` | nutcracker 代理监听端口（三台一致） |
| `PROXY_STATS_PORT` | `22222` | nutcracker stats 端口（三台一致） |
| `MC_MEM_MB` | `512` | 单节点 memcached 内存上限（`-m`，MB） |
| `MC_MAX_CONN` | `8192` | 单节点最大连接数（`-c`） |
| `MC_THREADS` | `4` | memcached 工作线程数（`-t`，建议≈CPU 核数且不超过 8） |
| `NUTCRACKER_BIN` | 空 | 指定本地预编译 nutcracker 可执行文件（最高优先级） |
| `TWEMPROXY_TARBALL` | 空 | 指定本地 twemproxy 源码包（`tar.gz`） |
| `TWEMPROXY_VER` | `master` | 源码分支/tag（用于在线下载 URL） |
| `TWEMPROXY_URL` | GitHub codeload master | 覆盖 twemproxy 源码下载地址（内网镜像） |
| `WAIT_TIMEOUT` | `90` | 等待本机 memcached/nutcracker 就绪超时（秒） |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/usr/local/sbin/nutcracker` | twemproxy（nutcracker）二进制（0755） |
| `/etc/nutcracker/nutcracker.yml` | 代理配置（0644 root:root）：监听 `0.0.0.0:22121`、`hash: md5`、`distribution: ketama`、后端三节点 `IP:11211:1`、`auto_eject_hosts: true` |
| `/etc/systemd/system/memcached-cluster.service` | memcached 节点服务：`User=<user>`/`Group=<group>` 降权，`ExecStart=/usr/bin/memcached -p 11211 -m 512 -c 8192 -l 0.0.0.0 -U 0 -t 4`，`Restart=always`、`LimitNOFILE=65535` |
| `/etc/systemd/system/nutcracker.service` | nutcracker 服务：`ExecStart=/usr/local/sbin/nutcracker -c /etc/nutcracker/nutcracker.yml -s 22222`，`After/Wants memcached-cluster.service` |
| `/etc/memcached-cluster/cluster.env` | 本节点集群元数据（0644 root:root）：节点列表、本机节点名/IP、端口、内存/连接数/线程数、twemproxy 版本 |
| `/usr/local/sbin/nutcracker`（systemd 路径） | 代理进程，运行用户与 memcached 相同（`memcached` 或 `memcache`） |

## 7. 日常运维与验证

统一运维入口（本机节点，root）：

```bash
./manage.sh cluster-binary status          # 本机两个 systemd 服务、memcached stats 摘要、proxy stats
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary verify          # 集群级验证（任意一台执行）
./manage.sh cluster-binary upgrade 1.6.x   # 打印逐节点滚动升级步骤
```

验证脚本检查项：

1. 三节点 `memcached` `11211/tcp` 返回 `STAT pid`；`nutcracker` `22121/tcp` 可连接；stats `22222/tcp` 有输出；
2. 记录三后端 `curr_items` 基线，通过 `mc1` 代理写入 `KEY_COUNT`（默认 60）个带唯一时间戳/pid 前缀的 key（TTL 300s），全部返回 `STORED`；
3. 再次读取三后端 `curr_items`，增量均 ≥0、**3 个后端增量均 >0** 且增量总和 = `KEY_COUNT`（验证 ketama 分片生效、三后端均参与）；
4. 通过 `mc2`、`mc3` 的代理读取样本 key（首/中/尾），均返回 `VALUE` 且内容正确（验证三代理共享同一 ketama 环与后端数据视图）。
5. 测试 key 带 300 秒 TTL，验证后无需手工清理。

手动常用命令：

```bash
# 本机 memcached stats 与代理端口
echo stats | nc 127.0.0.1 11211 | head
nc -zv 127.0.0.1 22121
nc 127.0.0.1 22222 | head -c 500

# 通过代理读写（示例）
printf 'set foo 0 60 3\r\nbar\r\n' | timeout 5 nc IP1 22121
printf 'get foo\r\n' | timeout 5 nc IP2 22121
printf 'get foo\r\n' | timeout 5 nc IP3 22121

systemctl status memcached-cluster nutcracker
journalctl -u memcached-cluster -n 100 --no-pager
journalctl -u nutcracker -n 100 --no-pager
```

## 8. 安全与注意事项

- **无鉴权 + 无副本**：Memcached 无账号密码体系，任何能访问 `11211/22121` 的主机均可读写；`11211`、`22121` 仅应用/节点内网，`22222` 仅运维网段，**严禁暴露公网**；节点重启/宕机该节点缓存数据全部丢失，必须回源预热；
- **禁用 UDP**：所有节点统一 `-U 0`，防止被利用做 UDP 反射放大攻击；
- **代理层高可用**：三台节点均运行 nutcracker 且配置一致，客户端可配置多个代理地址（如 `IP1:22121, IP2:22121, IP3:22121`）或前置 Keepalived VIP/LVS/Nginx TCP 负载均衡；单台机器故障只影响该节点代理和后端，客户端切换其他代理即可；
- **增删后端**：修改 `MEMCACHED_CLUSTER_NODES` 或后端列表会改变 ketama 环，造成部分 key 失效与回源；变更前评估并低峰期操作；
- **资源与连接**：按物理内存调整 `MC_MEM_MB`（建议 ≤ 70%）、按业务连接池调整 `MC_MAX_CONN`，`LimitNOFILE=65535` 足够支撑默认连接数；`MC_THREADS` 建议等于 CPU 核数且不超过 8；
- **离线环境**：提前准备 `memcached` 系统包、编译工具链（如需源码编译）、`twemproxy.tar.gz` 或预编译 `nutcracker`，通过 `TWEMPROXY_TARBALL`/`NUTCRACKER_BIN` 安装，避免访问外网；
- **与单机形态共存**：本方案使用独立 `memcached-cluster.service`（占用 11211），与 `01-standalone` 的 `memcached.service` 互斥，同一主机不要同时启用两种形态。