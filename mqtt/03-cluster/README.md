# EMQX 3 节点集群（单机多容器演示）

## 文件说明

| 文件 | 作用 |
| ---- | ---- |
| `docker-compose.yml` | emqx1/emqx2/emqx3 三容器静态集群编排（镜像 `emqx/emqx:5.8.3`） |
| `deploy.sh` | 一键部署：拉起三容器，等待三节点就绪并自动组网，打印集群状态与 Dashboard 地址 |
| `verify.sh` | 集群验证：`cluster status` + `broker stats` + 跨节点消息路由验证（可自动化） |
| `stop-all.sh` | 停止并彻底清理（`docker compose down -v`，会删除数据卷） |

## 快速开始

```bash
# 1. 修改 docker-compose.yml 中三个服务的 EMQX_DASHBOARD__DEFAULT_PASSWORD
#    （示例值 ChangeMe_123 仅供演示，必须修改）
# 2. 一键部署并等待集群就绪
bash deploy.sh
# 3. 验证集群状态与跨节点消息路由
bash verify.sh
# 4. 清理环境（删除容器、网络、数据卷）
bash stop-all.sh
```

## 端口映射

| 节点 | MQTT | WebSocket | Dashboard |
| ---- | ---- | ---- | ---- |
| emqx1 | 宿主机 1883 | 宿主机 8083 | 宿主机 18083 |
| emqx2 | 宿主机 1884 | 宿主机 8084 | 宿主机 18084 |
| emqx3 | 宿主机 1885 | 宿主机 8085 | 宿主机 18085 |

集群内部：三容器共用 `emqx-cluster-net` 网络；节点名为 `emqxN@emqxN`（服务名即主机名，Docker DNS 可解析）；静态种子列表 `EMQX_CLUSTER__STATIC__SEEDS` 三节点配置完全一致；容器间 4370（Erlang 分布端口）在同一网络内天然互通，无需映射到宿主机。

## 单机多容器 vs 三台机部署（生产）

当前目录为**单机多容器**形态：适合功能验证与测试环境。三个容器共享同一台宿主机的 CPU/内存/网络与故障域，宿主机宕机即整个集群不可用，**不具备真正的容灾能力**。

生产环境应拆成 **3 台机器**，每台部署 1 个 EMQX 容器（把本 compose 拆成三个单服务 compose，或用 Ansible 统一分发），关键差异如下（以 192.168.10.11/12/13 三台为例）：

1. **节点名改用各自 IP**：容器跨主机后服务名 DNS 不再可用，节点名主机部分必须用机器 IP，
   如 `EMQX_NODE__NAME=emqx1@192.168.10.11`（emqx2/emqx3 同理）；
2. **种子列表同步改**：三台的 `EMQX_CLUSTER__STATIC__SEEDS` 保持一致，全部写成 IP 形式
   `"[emqx1@192.168.10.11,emqx2@192.168.10.12,emqx3@192.168.10.13]"`；
3. **节点间 4370 端口互通放行**：三台机器之间的 4370（Erlang 分布端口）必须在防火墙/安全组互相放行且仅限内网（部分版本还使用 5369/gen_rpc，一并放行更稳妥）；容器形态下还需在 ports 中映射 `- "4370:4370"`（或使用 host 网络模式）；
4. **统一并更换节点 Cookie**：三台的 `EMQX_NODE__COOKIE` 必须相同，且必须改为强随机值（镜像默认 cookie 是公开的，任何人拿到 4370 互通权限即可加入集群）；
5. **数据与接入**：每台独立挂载数据卷；客户端经负载均衡（Nginx/HAProxy/LVS）将 1883 分发到三个节点，集群内任一节点都能收到全量主题消息。

单台机器上的 compose 片段示例（三台各自一份，替换本机 IP）：

```yaml
services:
  emqx1:
    image: emqx/emqx:5.8.3
    container_name: emqx1
    restart: unless-stopped
    environment:
      EMQX_NODE__NAME: "emqx1@192.168.10.11"            # 本机 IP
      EMQX_CLUSTER__DISCOVERY_STRATEGY: "static"
      EMQX_CLUSTER__STATIC__SEEDS: "[emqx1@192.168.10.11,emqx2@192.168.10.12,emqx3@192.168.10.13]"
      EMQX_NODE__COOKIE: "请替换为三台一致的强随机值"      # 生产必须修改
      EMQX_DASHBOARD__DEFAULT_USERNAME: "admin"
      EMQX_DASHBOARD__DEFAULT_PASSWORD: "请修改"          # 生产必须修改
    ports:
      - "1883:1883"
      - "8083:8083"
      - "18083:18083"
      - "4370:4370"                                      # 节点间通信，仅对另外两台内网放行
    volumes:
      - emqx-data:/opt/emqx/data
      - emqx-log:/opt/emqx/log
    healthcheck:
      test: ["CMD-SHELL", "emqx ctl status"]
      interval: 15s
      timeout: 10s
      retries: 5
      start_period: 30s

volumes:
  emqx-data: {}
  emqx-log: {}
```

三台机部署完成后，同样可用 `emqx ctl cluster status`（`docker exec emqx1 emqx ctl cluster status`）确认三个节点全部处于 `running_nodes`。
