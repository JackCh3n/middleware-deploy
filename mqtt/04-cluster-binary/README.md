# EMQX 5.8.9 裸机二进制 3 节点静态集群（04-cluster-binary）

本目录提供 EMQX 5.8.9 的**多机裸机集群方案**：三台独立机器/虚机，每台通过官方软件包（packagecloud）或离线安装包部署 1 个 EMQX 节点，由 systemd 服务 `emqx` 托管；三节点使用**静态节点发现**（`discovery_strategy = static`），节点名为 `emqxN@本机IP`，三台组成一个高可用 MQTT 集群，容忍 1 个节点故障。

- 与 `03-cluster/` 的区别：`03-cluster` 是单机 3 容器 Docker Compose 演示形态；本目录是**三台机器、每台 1 个 systemd 服务**的真实多机裸机形态；
- 三台使用相同监听端口：MQTT `1883/tcp`、WebSocket `8083/tcp`、Dashboard `18083/tcp`，节点间 Erlang 分布端口 `4370/tcp`（部分版本还使用 `4369/epmd`、`5369/gen_rpc`）；
- 客户端连接任意节点发布/订阅，消息在集群内路由；生产建议前置 Nginx/HAProxy/LVS 做 1883 负载均衡；
- 默认未启用客户端认证/ACL/TLS，仅适用于隔离内网演练；**生产必须开启认证、ACL、TLS 并修改默认账号、密码与 Cookie**。

## 1. 架构

```text
        ┌──────────────────── 3 台机器（每台 1 个 EMQX 节点，systemd 托管）────────────────────┐
        │                                                                                   │
        │   emqx1（IP1）                 emqx2（IP2）                 emqx3（IP3）             │
        │   ┌────────────────────┐     ┌────────────────────┐     ┌────────────────────┐      │
        │   │ systemd: emqx      │     │ systemd: emqx      │     │ systemd: emqx      │      │
        │   │ EMQX 5.8.9         │◀───▶│ EMQX 5.8.9         │◀───▶│ EMQX 5.8.9         │      │
        │   │ node: emqx1@IP1    │4370 │ node: emqx2@IP2    │4370 │ node: emqx3@IP3    │      │
        │   │ MQTT       :1883   │     │ MQTT       :1883   │     │ MQTT       :1883   │      │
        │   │ WebSocket  :8083   │     │ WebSocket  :8083   │     │ WebSocket  :8083   │      │
        │   │ Dashboard  :18083  │     │ Dashboard  :18083  │     │ Dashboard  :18083  │      │
        │   │ /var/lib/emqx      │     │ /var/lib/emqx      │     │ /var/lib/emqx      │      │
        │   └────────────────────┘     └────────────────────┘     └────────────────────┘      │
        │            ▲                        ▲                        ▲                    │
        │            └──── MQTT 客户端：任意节点 IP:1883（集群内全量路由）────────────────────┘ │
        └───────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 节点名：`<节点名>@<节点 IP>`，如 `emqx1@192.168.10.51`，三台配置一致；
- 静态种子：`cluster.static.seeds = ["emqx1@IP1", "emqx2@IP2", "emqx3@IP3"]`，三台一致；
- `node.cookie` 三台必须一致且为强随机值（Cookie 泄露 + 4370 可达即可伪装节点加入集群）；
- Dashboard 默认账号密码与 `node.cookie` 保存在 `/etc/emqx/cluster-secret.env`（0600 root:root），安装脚本启动后还会通过 `emqx ctl admins passwd` 同步管理员密码；
- 每个节点数据目录 `/var/lib/emqx`，重装保留；配置文件 `/etc/emqx/emqx.conf` 由模板生成（旧文件自动备份）。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-emqx-node.sh` | 单节点安装脚本：节点解析/本机识别 → OS 识别 → 停止旧服务/检查端口 → 安装 EMQX 5.8.9（packagecloud 源或 `EMQX_PACKAGE` 离线包）→ 生成 `/etc/emqx/emqx.conf`、`cluster.env`、`cluster-secret.env` → 启动服务并等待 `emqx ctl status` 就绪 → 同步 Dashboard 密码 → 等待 Dashboard HTTP 可达 |
| `emqx.conf.tpl` | EMQX HOCON 配置模板（`node`/`cluster.static.seeds`/`dashboard`/`listeners.tcp.default` 占位符） |
| `verify.sh` | 集群验证脚本：三节点 MQTT 1883 与 Dashboard 18083 可达、`emqx ctl cluster status` 的 `running_nodes` 含三节点、Dashboard API 登录成功、`broker stats` 可读、mosquitto 自动跨节点发布/订阅验证（未安装时输出手动步骤） |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/status/start/stop/restart/verify/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04 / Debian 11/12），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通：MQTT `1883/tcp`、WebSocket `8083/tcp`、Dashboard `18083/tcp`（应用/运维网段按需限制），节点间 Erlang 分布端口 `4370/tcp`（以及 `4369/tcp`、`5369/tcp`，仅三节点内网互通）；
3. 三台机器都放置本目录（`install-emqx-node.sh`、`emqx.conf.tpl`、`verify.sh` 等）；
4. 确定三台机器可达 IP，例如 `192.168.10.51/52/53`，准备一致的节点列表（三台必须相同）：
   ```bash
   EMQX_CLUSTER_NODES="emqx1=192.168.10.51,emqx2=192.168.10.52,emqx3=192.168.10.53"
   ```
5. **修改默认口令与 Cookie**：`EMQX_DASHBOARD_PASS` 至少 8 位且只含字母/数字/`._@%+=:,/-`；`EMQX_NODE_COOKIE` 至少 16 位且只含字母/数字/`._-`，三台一致；默认 `ChangeMe_123` / `ChangeMe_EMQX_Cookie_2026` 仅占位，生产必须替换；
6. 离线环境：准备 EMQX 5.8.9 的 RPM/DEB 安装包，通过 `EMQX_PACKAGE=/path/to/emqx-5.8.9-el8-amd64.rpm`（或 `.deb`/arm64 包）安装；不设置 `EMQX_PACKAGE` 时脚本会自动配置官方 packagecloud 源在线安装。官方下载页：`https://www.emqx.com/en/downloads/broker/5.8.9`（GitHub Release：`https://github.com/emqx/emqx/releases/tag/v5.8.9`），官方提供 **amd64（x86_64）与 arm64** 架构包：
   - RHEL/CentOS/Kylin（el7/el8/el9）：`emqx-5.8.9-el8-amd64.rpm` / `emqx-5.8.9-el8-arm64.rpm`（按系统替换 `el7`/`el9`）；
   - Ubuntu 20.04/22.04/24.04、Debian 11/12/13：`emqx-5.8.9-ubuntu22.04-amd64.deb` / `emqx-5.8.9-ubuntu22.04-arm64.deb`（按系统替换代号）；
   - 离线包需与本机 CPU 架构（amd64 / arm64）匹配；
7. 银河麒麟 V10 默认使用 `el/8` 仓库（`EMQX_EL_REPO_MAJOR=8`），如环境不兼容可通过 `EMQX_EL_REPO_MAJOR=7|8|9` 调整或使用离线 RPM（ARM64 Kylin 请使用 arm64 RPM）。

## 4. 三台部署

### 4.1 直接执行安装脚本

在三台机器上分别执行（`EMQX_CLUSTER_NODES`、Dashboard 密码、Cookie 三台必须完全一致；脚本按本机 IP 自动识别 `emqx1/emqx2/emqx3`）：

```bash
cd mqtt/04-cluster-binary
sudo EMQX_CLUSTER_NODES="emqx1=192.168.10.51,emqx2=192.168.10.52,emqx3=192.168.10.53" \
     EMQX_DASHBOARD_PASS="请替换为强口令" \
     EMQX_NODE_COOKIE="请替换为三台一致的强随机Cookie" \
     bash install-emqx-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo EMQX_CLUSTER_NODES="..." EMQX_NODE_NAME=emqx1 \
     EMQX_DASHBOARD_PASS="请替换为强口令" EMQX_NODE_COOKIE="请替换为强随机Cookie" \
     bash install-emqx-node.sh
```

离线安装示例（ARM64 机器请改为 `...-arm64.rpm` / `...-arm64.deb`）：

```bash
sudo EMQX_CLUSTER_NODES="..." EMQX_PACKAGE=/root/emqx-5.8.9-el8-amd64.rpm \
     EMQX_DASHBOARD_PASS="..." EMQX_NODE_COOKIE="..." \
     bash install-emqx-node.sh
```

### 4.2 通过统一入口（等价）

```bash
sudo EMQX_CLUSTER_NODES="emqx1=192.168.10.51,emqx2=192.168.10.52,emqx3=192.168.10.53" \
     EMQX_DASHBOARD_PASS="请替换为强口令" EMQX_NODE_COOKIE="请替换为强随机Cookie" \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、模板、`EMQX_CLUSTER_NODES`（恰好 3 个 `name=IPv4`，名称/IP 不重复）与密码/Cookie 格式；按本机 IP 匹配节点；
2. 识别操作系统（CentOS/RHEL 系、Kylin V10 yum、Ubuntu/Debian apt）与 systemd；复用已有 `cluster.env`/`cluster-secret.env` 中未显式传入的参数；
3. 停止已有 `emqx` 服务，检查 MQTT/Dashboard 端口未被占用；
4. 安装 EMQX `5.8.9`（`EMQX_PACKAGE` 离线包优先，否则配置 packagecloud 源并锁定版本），校验已安装版本；
5. 生成 `/etc/emqx/emqx.conf`（备份旧配置，0640 root:emqx）：写入本机节点名 `节点名@IP`、Cookie、集群名、三节点静态 seeds、Dashboard 端口/默认账号、MQTT 监听；
6. 写 `/etc/emqx/cluster.env`（不含密钥）与 `/etc/emqx/cluster-secret.env`（0600 root:root，保存 Cookie 与 Dashboard 账号密码），保留 `/var/lib/emqx` 数据目录；
7. `systemctl enable emqx` 并重启，等待 `emqx ctl status` 就绪（默认最多 120 秒）；
8. 执行 `emqx ctl admins passwd <user> <pass>` 同步 Dashboard 管理员密码（账号不存在时回退 `emqx ctl admins add`），等待 Dashboard HTTP 可达；
9. 可选 `WAIT_CLUSTER_TIMEOUT=120` 等待 `running_nodes` 含三节点。

三台都安装完成后，在**任意一台**以 root 执行验证：

```bash
sudo bash verify.sh
# 或
sudo ./manage.sh cluster-binary verify
```

> 说明：三台可顺序执行；首台启动时其余节点尚未加入，`running_nodes` 只有本机属正常现象，三台完成后 `verify.sh` 会等待三节点全部 running。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `EMQX_CLUSTER_NODES` | 无（必填，或复用 `/etc/emqx/cluster.env`） | `emqx1=IP1,emqx2=IP2,emqx3=IP3`，恰好 3 个节点，三台一致 |
| `EMQX_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `EMQX_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `EMQX_CLUSTER_NAME` | `emqxcl` | 集群名，三台一致 |
| `EMQX_VER` | `5.8.9` | 目标 EMQX 版本 |
| `EMQX_PACKAGE` | 空 | 指定本地 RPM/DEB 安装包（离线安装优先；需匹配本机架构 amd64/arm64） |
| `EMQX_DASHBOARD_USER` | `admin` | Dashboard 管理员账号（仅支持字母/数字/下划线） |
| `EMQX_DASHBOARD_PASS`（别名 `EMQX_DASHBOARD_PASSWORD`） | 已有 secret 值，否则 `ChangeMe_123` | Dashboard 密码，8-64 位且包含字母、数字、特殊字符中至少两类；三台一致，生产必须修改 |
| `EMQX_NODE_COOKIE` | 已有 secret 值，否则 `ChangeMe_EMQX_Cookie_2026` | Erlang 节点 Cookie，至少 16 位；三台一致，生产必须改为强随机值 |
| `EMQX_MQTT_PORT` | `1883` | MQTT/TCP 监听端口（三台一致） |
| `EMQX_DASHBOARD_PORT` | `18083` | Dashboard HTTP 端口（三台一致） |
| `EMQX_EL_REPO_MAJOR` | Kylin V10 默认 `8` | 银河麒麟 V10 使用的 packagecloud el 仓库主版本（7/8/9） |
| `WAIT_TIMEOUT` | `120` | 等待本机 EMQX 就绪与 Dashboard 可达超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 安装后等待 `running_nodes` 含三节点超时（秒）；`0` 不等待 |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/etc/emqx/emqx.conf` | EMQX HOCON 节点配置（0640 root:emqx）：`node.name`、`node.cookie`、`node.data_dir`、`cluster` 静态发现、`dashboard`、MQTT 监听 |
| `/etc/emqx/cluster.env` | 本节点集群元数据（0640 root:emqx）：节点列表、本机节点名/IP/节点原子名、集群名、版本、端口、Dashboard 用户名 |
| `/etc/emqx/cluster-secret.env` | 密钥文件（0600 root:root）：`EMQX_DASHBOARD_USER`、`EMQX_DASHBOARD_PASS`、`EMQX_NODE_COOKIE` |
| `/var/lib/emqx` | 数据目录（MQTT 会话/配置/证书等，保留已有数据） |
| `/etc/systemd/system/emqx.service`（或 `/lib/systemd/system/emqx.service`） | EMQX 官方包 systemd 服务单元 |
| `/etc/yum.repos.d/emqx_emqx.repo` / `/etc/apt/sources.list.d/emqx_emqx.list` | 在线安装时配置的官方 packagecloud 源 |

## 7. 日常运维与验证

统一运维入口（本机节点，root）：

```bash
./manage.sh cluster-binary status          # systemd + emqx ctl status + cluster status + Dashboard HTTP
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary verify          # 集群级验证（需 sudo）
./manage.sh cluster-binary upgrade 5.8.9   # 打印逐节点滚动升级步骤
```

验证脚本检查项：

1. 三节点 `MQTT 1883/tcp` TCP 可达、`Dashboard 18083/tcp` HTTP 可达；
2. 本机 `emqx ctl status` 正常，`emqx ctl cluster status` 的 `running_nodes` 同时包含 `emqx1@IP1`、`emqx2@IP2`、`emqx3@IP3`；
3. 通过 Dashboard API `POST /api/v5/login` 用配置的账号密码登录成功（返回 token）；
4. `emqx ctl broker stats` 可正常读取；
5. 本机有 `mosquitto_pub`/`mosquitto_sub` 时：向 node1:1883 发布测试消息、在 node3:1883 订阅并验证收到（跨节点路由）；未安装时输出警告与手动命令。

手动常用命令：

```bash
systemctl status emqx
emqx ctl status
emqx ctl cluster status
emqx ctl broker stats
journalctl -u emqx -n 100 --no-pager

# 手动跨节点路由验证（需 mosquitto-clients）
mosquitto_sub -h IP3 -p 1883 -t 't/test' -v -q 1 &
mosquitto_pub -h IP1 -p 1883 -t 't/test' -m 'hello-cluster' -q 1

# 手动重置 Dashboard 管理员密码（5.8.9 提供 add/passwd/del 子命令）
emqx ctl admins passwd admin '新密码'
emqx ctl admins add admin '新密码' 'administrator'
```

> 修改过密码或 Cookie 后执行 `verify.sh`，请通过环境变量传入最新值：
> `EMQX_DASHBOARD_PASS='...' EMQX_NODE_COOKIE='...' sudo -E bash verify.sh`。

## 8. 安全与注意事项

- **客户端认证与 ACL**：默认未配置认证器，任何客户端可匿名接入。生产必须在 Dashboard「访问控制 → 客户端认证」创建认证器（内置数据库/LDAP/MySQL/HTTP），在「授权」配置 ACL 并将默认动作收紧为拒绝；
- **TLS**：生产为 8883（MQTT/TLS）与 8084（WSS）配置正式证书，避免明文传输；Dashboard 建议仅内网访问或前置 HTTPS 反向代理；
- **Cookie 与口令**：三台 `node.cookie` 必须一致且为强随机值，`/etc/emqx/cluster-secret.env` 保持 0600 root:root；Dashboard 首次登录后修改为强口令；
- **端口**：`1883/8083/18083` 按业务/运维网段限制，节点间 `4370`（及 `4369`、`5369`）仅三节点内网互通，**不要暴露公网**；
- **数据与升级**：升级/重装前备份 `/etc/emqx` 与 `/var/lib/emqx`（`emqx ctl data export` 可用于导出配置）；滚动升级一次只停一台，保持至少 2 节点 running；
- **离线环境**：提前准备对应架构与系统的 EMQX 5.8.9 安装包，使用 `EMQX_PACKAGE` 安装，三台保证版本一致。