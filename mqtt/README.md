# MQTT 消息中间件运维方案（EMQX 5.x）

> 适用平台：Linux（CentOS 7/8/9、Ubuntu 20.04/22.04 双分支兼容）
> 统一版本：EMQX 5.8.9（当前 5.x 开源版最新稳定版本；Docker 镜像固定 tag：`emqx/emqx:5.8.9`）
> 官方下载页：`https://www.emqx.com/en/downloads/broker/5.8.9`（GitHub Release：`https://github.com/emqx/emqx/releases/tag/v5.8.9`）；官方提供 **amd64（x86_64）与 arm64** 两种架构的 RPM/DEB/tar.gz 包。

## 1. 选型说明

本项目 MQTT 中间件选用 **EMQX 5.x 开源版**，核心理由：

- **单机百万级连接**：基于 Erlang/OTP 平台，单节点即可支撑百万级并发 MQTT 连接，满足海量设备接入场景；
- **内置 Web Dashboard**：18083 端口自带可视化管理控制台，连接、订阅、主题、指标监控一目了然，无需二次开发管理页面；
- **内置规则引擎**：可对设备消息做 SQL 风格的过滤与变换，并桥接/转发到 Kafka、MySQL、Redis、HTTP 等下游系统，便于与本项目其他中间件联动；
- **协议与集群能力完善**：支持 MQTT 3.1/3.1.1/5.0、WebSocket、TLS，原生支持多节点集群水平扩展。

> 轻量场景（几十到几百台设备、单机、不需要规则引擎/集群/管理界面）也可以直接使用 mosquitto，一条 `apt/yum install mosquitto` 即可完成部署，无需本方案。

## 2. 部署形态

| 形态 | 目录 | 适用场景 | 交付/管理方式 |
| ---- | ---- | ---- | ---- |
| 裸机单机 | `01-standalone/` | 物理机/虚机直接安装，systemd 托管 | `sudo bash install-emqx.sh`，`systemctl` 管理 |
| Docker 单机 | `02-docker/` | 容器化单节点，部署快、升级回滚方便 | `docker compose up -d` |
| 3 节点集群 | `03-cluster/` | 高可用、水平扩展（单机多容器演示，生产拆 3 台机） | `bash deploy.sh` + `bash verify.sh` |
| 裸机二进制 3 节点集群 | `04-cluster-binary/` | 三台物理机/虚机、不使用 Docker 的生产多机形态 | 每台 `sudo bash install-emqx-node.sh`，`verify.sh` 校验 |

## 3. 端口清单

| 端口 | 协议/用途 | 说明 |
| ---- | ---- | ---- |
| 1883 | MQTT/TCP | 设备客户端标准接入端口 |
| 8883 | MQTT over TLS | SSL 加密接入（生产建议） |
| 8083 | MQTT over WebSocket | Web/前端接入 |
| 8084 | MQTT over WSS | WebSocket + TLS 加密接入 |
| 18083 | Dashboard / REST API | Web 管理控制台 |
| 4370 | 集群节点间通信 | Erlang 分布端口，仅集群形态需要，节点间互通放行（部分版本还使用 5369/gen_rpc） |

> Docker 单机形态均映射到宿主机同端口；3 节点 Docker 集群形态按节点错开（1883/1884/1885 等），详见 `03-cluster/README.md`；裸机二进制集群三台节点均使用默认端口（1883/8083/18083/4370，另涉及 4369/5369），详见 `04-cluster-binary/README.md`。

## 4. 默认账号与首次登录

- Dashboard 默认账号：**admin / public**；
- EMQX 5.x 安全策略：**使用默认密码首次登录时强制修改密码**，修改后的新密码持久化保存在节点数据目录；
- Docker 形态通过环境变量初始化账号：
  - `EMQX_DASHBOARD__DEFAULT_USERNAME`（默认 `admin`）
  - `EMQX_DASHBOARD__DEFAULT_PASSWORD`（示例值 `ChangeMe_123`，**部署前必须修改**，两个 compose 文件中均已标注）
- 裸机二进制集群通过 `EMQX_DASHBOARD_USER` / `EMQX_DASHBOARD_PASS`（默认 `admin` / `ChangeMe_123`；账号仅支持字母/数字/下划线，密码 8-64 位且需包含字母、数字、特殊字符中至少两类）与 `EMQX_NODE_COOKIE`（至少 16 位，三台一致）安装，凭据保存于 `/etc/emqx/cluster-secret.env`（0600 root:root），生产必须替换默认值。

## 5. 客户端验证命令

安装任意 MQTT 客户端后即可验证（推荐先装 mosquitto 客户端：Ubuntu 执行 `apt install -y mosquitto-clients`，CentOS 执行 `yum install -y mosquitto`，需 EPEL）：

```bash
# 发布一条消息
mosquitto_pub -h <EMQX_IP> -p 1883 -t "t/test" -m "hello" -q 1

# 另开终端订阅（应能立刻收到 hello）
mosquitto_sub -h <EMQX_IP> -p 1883 -t "t/test" -v

# mqttx CLI 等价写法
mqttx pub -h <EMQX_IP> -p 1883 -t "t/test" -m "hello"
mqttx sub -h <EMQX_IP> -p 1883 -t "t/test"
```

图形界面客户端建议使用 **MQTTX 桌面版**（https://mqttx.app/zh），新建连接填 `IP:1883` 即可，测试发布/订阅最直观。

## 6. 集群验证命令

```bash
# 集群状态：3 个节点应全部出现在 running_nodes 中
emqx ctl cluster status                       # 裸机形态
docker exec emqx1 emqx ctl cluster status     # Docker 集群形态

# 节点统计（连接数、主题数、订阅数等）
emqx ctl broker stats
docker exec emqx2 emqx ctl broker stats
```

跨节点消息路由验证（向节点 1 发布、从节点 3 订阅）已封装为 `03-cluster/verify.sh`，可直接执行；裸机二进制集群对应 `04-cluster-binary/verify.sh`（三节点 1883/18083 可达、`emqx ctl cluster status` 含三节点、Dashboard API 登录、mosquitto 跨节点发布/订阅）。

## 7. 生产环境建议

1. **开启认证**：EMQX 5.x 在未配置认证器时任何客户端都能直接接入，属重大安全隐患；应在 Dashboard「访问控制 -> 客户端认证」创建密码认证器（内置数据库，或对接 LDAP/MySQL/HTTP），禁止匿名接入；
2. **启用 TLS**：客户端接入走 8883 端口（Dashboard「监听器」中配置证书），避免消息明文传输；Dashboard 自身建议仅限内网访问，或前置 Nginx 反向代理加 HTTPS；
3. **配置 ACL 授权**：在「访问控制 -> 授权」中配置客户端对主题的发布/订阅权限（黑白名单），并将默认动作（no-match）收紧为拒绝；
4. **修改默认口令**：首次登录强制改密务必执行；Docker 形态在部署前修改 compose 中的 `EMQX_DASHBOARD__DEFAULT_PASSWORD`；
5. **集群安全**：三台机部署时节点间 4370（及 4369/5369）仅在内网互通、不对公网暴露；`EMQX_NODE__COOKIE`（Docker）/ `EMQX_NODE_COOKIE`（裸机二进制）必须改为强随机值（镜像/脚本默认 cookie 是公开的占位值）；裸机二进制集群还必须开启客户端认证、ACL 与 TLS；
6. **持久化与监控**：Docker 形态务必挂载 data/log 卷；日志配置轮转；可开启内置 Prometheus 指标对接现有监控体系。

## 8. 一键运维（manage.sh）

四种部署形态的统一运维入口，用法：`./manage.sh <形态> <动作> [参数] [-y]`，形态取值 `single`（裸机单机）/ `docker`（单容器）/ `cluster`（Docker 3 节点集群）/ `cluster-binary`（裸机二进制 3 节点集群）。随时执行 `./manage.sh help` 查看完整中文用法矩阵。

`cluster-binary`（`04-cluster-binary/`）委托 `manage-local.sh`，仅操作本机节点：`deploy / status / start / stop / restart / verify / upgrade`；三台分别 `deploy`（需 `EMQX_CLUSTER_NODES` 与 root），全部完成后任意一台 `verify`。

动作矩阵：

| 动作 | single | docker | cluster |
| ---- | ------ | ------ | ------- |
| `deploy` | 检测 root 后执行 `01-standalone/install-emqx.sh` | `docker compose up -d` 并等待容器 running | 执行 `03-cluster/deploy.sh`（三节点组网成功即完成） |
| `status` | `emqx ctl status` + 版本 + 18083 提示 | `compose ps` + `docker exec emqx emqx ctl status` | 三节点逐个 `ctl status` + `docker exec emqx1 emqx ctl cluster status` 全文 |
| `start` / `stop` / `restart` | `systemctl start/stop/restart emqx`（启停后等待就绪） | `docker compose start/stop/restart` | 同左；`stop` 使用 `compose stop` 保留容器与数据卷（区别于 `stop-all.sh` 的 `down -v` 清空数据） |
| `node-leave <节点>` | — | — | 摘除节点：`emqx ctl cluster leave` 后等集群收敛为 2 节点，并提示会话/订阅将迁移或断开；**emqx1 为种子节点，禁止摘除** |
| `node-join <节点>` | — | — | 节点回归：`emqx ctl cluster join emqx1@emqx1` 后轮询等待 3 节点 running |
| `upgrade <版本>` | 打印手动升级步骤（含 `emqx ctl data export` 备份提示与回滚命令），不自动执行 | sed 替换 compose 镜像 tag（先备份文件）→ `up -d --no-deps` → 等运行 → 打印实际版本 | **滚动升级 emqx3 → emqx2 → emqx1**（种子节点最后）：每节点 leave（emqx1 除外，靠 seeds 自动回归）→ 换镜像 → 重建重启 → 回归集群，确认 3 节点后才进行下一个；未自动回归时手动 node-join |
| `verify` | `emqx ctl status` + `curl http://127.0.0.1:18083` 探活 | running 断言 + `ctl status` + 18083 探活 | 执行 `03-cluster/verify.sh`（集群状态 + 节点统计 + 跨节点路由） |

典型示例：

```bash
# 一条命令拉起 3 节点集群（部署 + 等待三节点就绪并自动组网）
./manage.sh cluster deploy

# 滚动升级到新版本：emqx3 -> emqx2 -> emqx1 逐节点 leave/换镜像/重启/join，期间集群始终 2 节点可用
./manage.sh cluster upgrade 5.8.9 -y

# 摘除节点 emqx3（会话/订阅将迁移或断开；需输入 yes 确认；emqx1 为种子节点禁止摘除）
./manage.sh cluster node-leave emqx3

# 摘除后让节点回归集群
./manage.sh cluster node-join emqx3

# 其他常用
./manage.sh docker deploy && ./manage.sh docker verify   # Docker 单机部署 + 验证
./manage.sh docker upgrade 5.8.9                          # Docker 单机换镜像升级
./manage.sh single upgrade 5.8.9                          # 打印裸机手动升级步骤（不自动执行）
./manage.sh cluster status                                # 三节点 + 集群状态总览
sudo EMQX_CLUSTER_NODES="emqx1=IP1,emqx2=IP2,emqx3=IP3" ./manage.sh cluster-binary deploy  # 裸机二进制每台执行一次
./manage.sh cluster-binary status                         # 本机 systemd/ctl 状态
./manage.sh cluster-binary verify                         # 3 节点集群/Dashboard/跨节点路由校验
```

`-y` 说明：破坏性动作（`node-leave`、`upgrade`）默认要求交互式输入 `yes` 确认后才会执行；追加全局参数 `-y`（位置不限，例如 `./manage.sh cluster upgrade 5.8.9 -y`）可跳过确认，适用于自动化脚本，请确认已知晓影响后再使用。其余动作（deploy/status/start/stop/restart/verify/node-join）不破坏数据，无需确认。
