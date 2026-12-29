# Kibana 9.6.0 运维方案总览

本目录提供 Kibana 9.6.0 在 Linux 上的两种落地形态：**裸机单机（01-standalone，systemd）**与 **Docker 单机（02-docker，Compose V2）**，以及统一运维入口 `manage.sh`。两种形态都依赖同版本的 Elasticsearch 9.6.0：

- **裸机单机**：官方 tarball（自带 Node.js）+ systemd 服务 `kibana`，默认监听 `0.0.0.0:5601`。`elasticsearch/01-standalone` 默认 secure（HTTPS TLS + 强口令）：连接时需通过 `KIBANA_ES_HOSTS=https://127.0.0.1:9200`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（见 `/etc/elasticsearch/credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt` 配置；仅当 ES 显式 `ES_SECURITY_MODE=insecure` 或连接关闭 security 的 Docker ES 时才使用 `http://127.0.0.1:9200` 无认证连接；
- **Docker 单机**：官方镜像 `docker.elastic.co/kibana/kibana:9.6.0`，复用 `elasticsearch/02-docker` 创建的外部网络 `es-net`，通过 `http://elasticsearch:9200` 访问 ES。

Kibana 本身没有独立集群共识/选主机制，本目录不提供 `cluster` 形态；若需多实例高可用，可部署多个裸机或 Docker Kibana 实例共享同一 ES 并前置负载均衡（详见第 11.3 节）。

所有脚本遵循仓库统一规范：`#!/usr/bin/env bash` + `set -euo pipefail`、中文注释、`[INFO]/[ERROR]` 输出、固定版本 tag、Compose V2 写法。

> 测试报告（Kafka + ES + Kibana 联调实测，Docker 形态）：[`../docs/kafka-es-kibana-test-report.md`](../docs/kafka-es-kibana-test-report.md)
>
> 说明：裸机单机方案（`01-standalone`）已通过仓库静态校验（`bash -n` / `scripts/ci-validate.sh` / 参数与占位符检查），尚未在真机上完成一键安装实测；首次部署请在目标系统验证。

## 1. 版本与安装包/镜像事实（已核实）

- 版本：**Kibana 9.6.0**（与 Elasticsearch 9.6.0 配套，版本必须匹配）
- 官方下载页：`https://www.elastic.co/downloads/kibana`（选择 Linux x86_64 / aarch64）
- 官方 tarball（裸机单机，x86_64 / aarch64 两架构均内置官方 SHA512）：
  - `kibana-9.6.0-linux-x86_64.tar.gz`
    - 地址：`https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-x86_64.tar.gz`
    - 大小：`474,664,158` 字节
    - SHA512：`d1ebb2e869da953e57cc96ea7a0125572d393c396be750fe6dfecfecc682e6b7360dc7b3ef7b070160b1c6e440ccd630c833e228c8e0f9647174343e4ba26d34`
  - `kibana-9.6.0-linux-aarch64.tar.gz`
    - 地址：`https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-aarch64.tar.gz`
    - 大小：`486,780,258` 字节
    - SHA512：`687912b7d521f9d7b43f7912bb642ba6551d2a735d4f2fbecc89cc1868d541ed3bce625fe57e53744d3749f38a5b8877b9e1957fdbf9d77ea96793f5845c0b0a`
  - tarball 自带 Node.js 运行时（包内 `node/`，含 `node/glibc-217` 兼容运行时；9.6.0 源码要求 Node 24.x），**无需系统 Node/Java**；安装包解压后顶层目录为 `kibana-9.6.0/`，含 `bin/kibana`、`config/kibana.yml`、`config/node.options`、`node/`、`plugins/`、`x-pack/` 等；
  - 默认配置示例：`server.port: 5601`、`server.host: "0.0.0.0"`、`server.name: "kibana"`、`path.data: /var/lib/kibana`、`telemetry.optIn: false`、`elasticsearch.hosts: ["http://127.0.0.1:9200"]`；
  - 日志默认输出到 stdout，由 systemd journal 收集（`journalctl -u kibana`）。
- 官方 Docker 镜像：`docker.elastic.co/kibana/kibana:9.6.0`（固定 tag，禁止 `latest`）
  - 镜像实测信息（已离线加载验证）：Entrypoint `/bin/tini --`，Cmd `/usr/local/bin/kibana-docker`，User `1000`，暴露 `5601/tcp`；内置 `/usr/bin/curl` 与 `/usr/bin/bash`；加载后约 **1.68GB**；
  - **已实测启动结果**：在 Elasticsearch 9.6.0 单机 Docker（容器名/主机名 `elasticsearch`，网络 `es-net`，`xpack.security.enabled: false`，端口 `9200`）运行时，约 **22 秒**后 `GET http://127.0.0.1:5601/api/status` 返回 HTTP 200，响应体 `{"status":{"overall":{"level":"available"}}}`（无认证可访问）；
  - 默认环境变量：`SERVER_NAME=kibana`、`SERVER_HOST=0.0.0.0`、`ELASTICSEARCH_HOSTS='["http://elasticsearch:9200"]'`、`TELEMETRY_ENABLED=false`。

## 2. 目录结构

```text
kibana/
├── README.md                          # 本文件：总览、形态对比、快速开始、manage 矩阵、验证、离线、升级、安全、FAQ
├── manage.sh                          # 统一入口（single | docker；single 转发到 01-standalone/manage-local.sh）
├── 01-standalone/
│   ├── install-kibana.sh              # 裸机一键安装（systemd，离线 tarball 优先，SHA512 校验，检查 ES 可达）
│   ├── kibana.yml                     # 单机配置模板（server.port/host/name、path.data、telemetry.optIn）
│   ├── kibana.service                 # systemd 单元模板（User=kibana，KBN_PATH_CONF=/etc/kibana）
│   ├── manage-local.sh                # 裸机本机运维入口（deploy/status/start/stop/restart/verify/upgrade/logs）
│   └── README.md                      # 裸机安装/离线/参数/路径/验证/升级/安全/FAQ
└── 02-docker/
    ├── docker-compose.yml             # Docker 单机（容器名 kibana，外部网络 es-net，5601，卷 kibana-data）
    └── README.md                      # Docker 启动/验证/离线/与 ES 联调/升级/安全/清理
```

## 3. 两种形态对比、依赖与端口

| 形态 | 目录 | 运行载体 | 端口 | 依赖/数据 | 适用场景 |
| --- | --- | --- | --- | --- | --- |
| 裸机单机 | `01-standalone/` | systemd 服务 `kibana`，`/opt/kibana` + `/etc/kibana` | `5601`（默认 `0.0.0.0`，可用 `KIBANA_HOST`/`KIBANA_PORT` 调整） | 可访问的 Elasticsearch 9.6.0（连接默认 secure 裸机 ES 用 HTTPS+kibana_system+CA；连接 insecure/Docker ES 用 HTTP；数据目录 `/var/lib/kibana`） | 物理机/虚机直接部署、不使用 Docker |
| Docker 单机 | `02-docker/` | 容器 `kibana`（`docker.elastic.co/kibana/kibana:9.6.0`），外部网络 `es-net` | 宿主机 `5601:5601` | 必须先启动 Elasticsearch 9.6.0 单机 Docker（提供 `es-net` 与容器/主机名 `elasticsearch`，`http://elasticsearch:9200`）；数据卷 `kibana-data` | 开发/测试快速启动、与 ES 单机 Docker 联调 |

要点：

- **裸机单机**不依赖 Docker/es-net，直接连接 `elasticsearch.hosts` 中配置的 ES 地址；连接同机默认 secure 的裸机 ES（`elasticsearch/01-standalone`，HTTPS 9200）需传入 `KIBANA_ES_HOSTS=https://127.0.0.1:9200`、`kibana_system` 密码（`/etc/elasticsearch/credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt`；若 ES 使用 `ES_SECURITY_MODE=insecure` 或连接 Docker/集群演练 ES（关闭 security），用 `http://` 无认证；也可通过 `KIBANA_ES_HOSTS` 指向其它 ES 单机或集群多节点；
- **Docker 单机**必须在 `kibana/02-docker` 使用外部网络 `es-net`（`external: true`，`name: es-net`），部署/升级前会检查 `docker network inspect es-net`，不存在则明确报错并提示先部署 ES 单机 Docker（`cd ../elasticsearch && ./manage.sh docker deploy`）；
- `elasticsearch/03-cluster` 使用独立网络 `es-cluster-net`，Docker Kibana 默认无法通过 `es-net` 直连；裸机 Kibana 连接 ES 集群可把 `KIBANA_ES_HOSTS` 设置为各节点可达的 `http://IP:9200` 列表；
- 两种形态不要在同一台机器上同时占用 `5601`；`5601` 仅建议对运维网段开放，禁止暴露公网。

关键路径与端口速查：

| 项 | 裸机单机 | Docker 单机 |
| --- | --- | --- |
| 配置 | `/etc/kibana/kibana.yml`（`root:kibana 0640`） | `02-docker/docker-compose.yml`（环境变量注入） |
| 数据 | `/var/lib/kibana`（`kibana:kibana 0750`） | 卷 `kibana-data` → `/usr/share/kibana/data` |
| 安装/程序目录 | `/opt/kibana` | 镜像 `/usr/share/kibana` |
| systemd/容器 | `kibana.service`（`User=kibana`） | 容器名/主机名 `kibana`，Compose 项目名 `kibana` |
| 默认 ES 地址 | `http://127.0.0.1:9200`（`KIBANA_ES_HOSTS` 可改为列表） | `http://elasticsearch:9200`（`es-net`） |
| 日志 | `journalctl -u kibana` | `docker compose logs` / `docker logs kibana` |
| 端口 | `KIBANA_PORT`（默认 `5601`） | `5601:5601`（宿主机固定 `5601`） |
| ES 依赖检查 | 安装前检查 ES 根端点可达；结束校验版本/health | 检查 `es-net` 存在；verify 时容器内 curl ES 根端点/health |

## 4. 快速开始

### 4.1 裸机单机（推荐用于无 Docker 的物理机/虚机）

前置：先启动 Elasticsearch 9.6.0（或已有可达的 ES 9.6.0）。注意 `elasticsearch/01-standalone` 默认 secure（HTTPS TLS + 强口令）：

```bash
# 1) 启动 ES 裸机单机（默认 secure：HTTPS + 强口令，凭据见 /etc/elasticsearch/credentials.env）
cd elasticsearch && sudo ./manage.sh single deploy
# 2) 部署 Kibana 裸机单机（连接默认 secure ES 需 HTTPS + kibana_system + CA）
cd ../kibana
ES_KIBANA_PASS="$(sudo sed -n "s/^ES_KIBANA_SYSTEM_PASSWORD='//;s/'$//p" /etc/elasticsearch/credentials.env)"
sudo KIBANA_ES_HOSTS="https://127.0.0.1:9200" \
     KIBANA_ES_USERNAME="kibana_system" KIBANA_ES_PASSWORD="$ES_KIBANA_PASS" \
     KIBANA_ES_CA_CERT="/etc/elasticsearch/certs/ca.crt" \
     ./manage.sh single deploy
# 3) 验证
./manage.sh single verify
# 或直接执行安装脚本（同样带上 KIBANA_ES_* 环境变量）：
#   sudo KIBANA_ES_HOSTS=... KIBANA_ES_USERNAME=... KIBANA_ES_PASSWORD=... KIBANA_ES_CA_CERT=... bash kibana/01-standalone/install-kibana.sh
# 若 ES 显式使用 ES_SECURITY_MODE=insecure（无认证明文 HTTP），则无需用户名/密码/CA，使用 KIBANA_ES_HOSTS=http://127.0.0.1:9200。
```

### 4.2 Docker 单机

前置：Docker 服务运行中、Docker Compose V2 可用，并已启动 ES 单机 Docker。

```bash
# 1) 先部署 ES 单机 Docker（创建 es-net 与 elasticsearch 容器）
cd elasticsearch && ./manage.sh docker deploy
# 2) 再部署 Kibana Docker
cd ../kibana && ./manage.sh docker deploy
./manage.sh docker verify
# 也可直接使用 compose：
#   cd elasticsearch/02-docker && docker compose up -d
#   cd ../../kibana/02-docker && docker compose up -d
```

浏览器访问：`http://<宿主机IP>:5601`（裸机/ Docker 均默认监听宿主机 5601）。

## 5. 统一运维入口 manage.sh

```bash
./manage.sh single <动作> [参数] [-y]
./manage.sh docker <动作> [参数] [-y]
```

支持 `single | docker` 两种形态；传入其它形态（含 `cluster`）会明确报错退出非 0。`-y/--yes` 为全局参数，位置不限，跳过 `docker upgrade` 的交互确认；`single` 的 `deploy/status/verify` 等需 root（脚本内部也会检查）。

| 动作 | single（裸机单机） | docker（Docker 单机） |
| --- | --- | --- |
| `deploy` | 执行 `01-standalone/install-kibana.sh`（需 root） | 检查 `es-net` → `docker compose up -d` → 等待容器 `kibana` healthy（最多 300 秒）→ 校验 `/api/status` available |
| `status` | `systemctl status` + 版本/配置摘要 + `/api/status` + ES `_cluster/health`；异常退出码非 0 | `compose ps` + 容器状态 `running/health` + 本地镜像 tag + `/api/status` + 容器内 ES `_cluster/health` + 检查 `es-net` |
| `start`/`stop`/`restart` | `systemctl` 启停；start/restart 后等待 `/api/status` available（默认最多 300 秒，`KIBANA_WAIT_TIMEOUT` 可覆盖） | `docker compose` 对应动作；start/restart 后等待 healthy 与 `/api/status` available；stop 不等待 |
| `verify` | systemd active + 宿主 `/api/status` HTTP 200 且含 `"level":"available"` + ES 根端点/`_cluster/health` 非 red | 容器 running+healthy + 宿主 `/api/status` HTTP 200 且含 `"level":"available"` + 容器内 ES 根端点/`_cluster/health` 非 red |
| `upgrade <版本>` | 打印裸机手动升级步骤（不自动执行） | 校验本地镜像 → 备份 compose → 替换镜像 tag → 重建容器 → 等待 healthy + `/api/status` available（需本地已有目标镜像，默认交互确认） |
| `logs` | `journalctl -u kibana -n 100 -f` | `docker compose logs --tail=100 -f` |
| `help` | 打印 single 用法 | 打印用法 |

常用示例：

```bash
cd kibana
sudo ./manage.sh single deploy
./manage.sh single status
./manage.sh single verify
./manage.sh single restart
./manage.sh single upgrade 9.7.0
./manage.sh single logs

./manage.sh docker deploy
./manage.sh docker status
./manage.sh docker verify
./manage.sh docker logs
./manage.sh docker upgrade 9.7.0 -y
./manage.sh help
```

## 6. 裸机单机方案要点（01-standalone）

详见 [`01-standalone/README.md`](01-standalone/README.md)。要点：

- 安装脚本：`install-kibana.sh` 支持 CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10（yum 分支）与 Ubuntu 20.04/22.04/24.04（apt 分支）；校验 root、systemd、依赖工具，检查 ES 可达后安装；
- 安装包：优先本地 `KIBANA_TARBALL`/`KIBANA_TGZ` → 脚本同目录 → `/usr/local/src/`，否则按 `KIBANA_DOWNLOAD_URL` 下载；9.6.0 内置 x86_64/aarch64 官方 SHA512，支持 `KIBANA_SHA512`/`KIBANA_SKIP_CHECKSUM=1`；
- 系统用户：无登录系统用户 `kibana`；安装目录 `/opt/kibana`；配置目录 `/etc/kibana`（`KBN_PATH_CONF`，`root:kibana 0750`，文件 `0640`）；数据目录 `/var/lib/kibana`（`kibana:kibana 0750`）；
- 配置：`kibana.yml` 默认 `server.name=kibana`、`server.host=0.0.0.0`、`server.port=5601`、`path.data=/var/lib/kibana`、`telemetry.optIn=false`；`elasticsearch.hosts` 支持逗号分隔或 JSON 数组；可选 ES 认证/CA 与 Kibana 加密密钥（见参数表与安全章节）；
- systemd：`kibana.service` 使用 `User/Group=kibana`、`Environment=KBN_PATH_CONF=/etc/kibana`、`Environment=HOME=/var/lib/kibana`、`ExecStart=/opt/kibana/bin/kibana`、`Restart=on-failure`、`LimitNOFILE=65535`；
- 安装后验证：等待 `/api/status` 返回 `level=available`（最多 `WAIT_TIMEOUT=300` 秒）→ 校验 ES 根端点版本/health（非 red）→ 输出汇总；
- 日志：`journalctl -u kibana -n 100 --no-pager` / `./manage.sh single logs`。

## 7. Docker 单机方案要点（02-docker）

详见 [`02-docker/README.md`](02-docker/README.md)。要点：

- Compose 文件：`02-docker/docker-compose.yml`（Compose V2，显式顶层 `name: kibana`，与 ES 单机 `es-single` 隔离，避免同名目录项目冲突和 orphan 警告）；
- 镜像：`docker.elastic.co/kibana/kibana:9.6.0`（固定 tag）；容器名/主机名 `kibana`；`restart: unless-stopped`；healthcheck `curl -fsS http://127.0.0.1:5601/api/status | grep -q '"level":"available"'`（`15s/10s/20/60s`）；
- 网络/卷：外部网络 `es-net`（`external: true`，`name: es-net`，Kibana 不创建/不删除）；命名卷 `kibana-data` → `/usr/share/kibana/data`；
- 环境变量：`SERVER_NAME=kibana`、`SERVER_HOST=0.0.0.0`、`ELASTICSEARCH_HOSTS='["http://elasticsearch:9200"]'`、`TELEMETRY_ENABLED=false`；
- 离线：`docker pull` + `docker save` → 离线机 `docker load -i kibana-9.6.0.tar`；ES 镜像同样需先导入并启动；
- 清理：`docker compose down` 保留卷 `kibana-data` 与外部网络 `es-net`；`down -v` 额外删除卷 `kibana-data`（不删除 `es-net` 与 ES）。

## 8. 验证方法

```bash
# 统一入口验证（按当前形态选择）
cd kibana
./manage.sh single verify      # 裸机单机
./manage.sh docker verify      # Docker 单机

# 宿主机验证 /api/status（两种形态通用，应 HTTP 200 且含 "level":"available"）
curl -fsS http://127.0.0.1:5601/api/status
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5601/api/status

# 裸机单机
systemctl status kibana --no-pager
journalctl -u kibana -n 100 --no-pager
curl -fsS http://127.0.0.1:9200/
curl -fsS http://127.0.0.1:9200/_cluster/health

# Docker 单机
cd kibana/02-docker && docker compose ps
docker inspect -f '{{.State.Health.Status}}' kibana        # 应为 healthy
docker exec kibana curl -fsS http://elasticsearch:9200/
docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health

# 浏览器访问
# http://<宿主机IP>:5601  （5601 仅建议对运维网段放行）
```

说明：

- `/api/status` 典型响应：`{"status":{"overall":{"level":"available"}}}`（前后可能有空白）；
- 离线测试环境实测 Docker 形态约 **22 秒**可访问 `/api/status`；Docker healthcheck `start_period=60s`、`interval=15s`、`retries=20`、`timeout=10s`；`manage.sh docker deploy` 等待 healthy 最多 300 秒、可用后等待 `/api/status` available 最多 90 秒（`KIBANA_WAIT_TIMEOUT` / `KIBANA_API_WAIT_TIMEOUT` 可覆盖）；
- 裸机 `manage.sh single` 等待 `/api/status` available 默认最多 300 秒（`KIBANA_WAIT_TIMEOUT` 或安装脚本 `WAIT_TIMEOUT` 可覆盖）；
- 若宿主机配置了 HTTP 代理，访问本机地址请加 `--noproxy '*'`（脚本已加）；
- 裸机 `verify` 通过摘要示例：`裸机单机 Kibana 验证通过（systemd active / /api/status overall available / ES 连通且 health green）`；Docker 通过摘要示例：`Docker 单机 Kibana 验证通过（容器 healthy / /api/status overall available / 容器到 ES 网络连通 / ES health green）`。

## 9. 离线部署

### 9.1 裸机单机离线

有网机器下载对应架构 tarball（官方下载页 `https://www.elastic.co/downloads/kibana`，选择 Linux x86_64 / aarch64；直链与 SHA512 见第 1 节）并拷贝到目标机器 `/usr/local/src/` 或 `kibana/01-standalone/`，或显式指定路径：

```bash
cd kibana/01-standalone
sudo bash install-kibana.sh
# 或显式指定
sudo KIBANA_TARBALL=/usr/local/src/kibana-9.6.0-linux-x86_64.tar.gz bash install-kibana.sh
# ARM64 机器使用 kibana-9.6.0-linux-aarch64.tar.gz
```

- 脚本优先使用本地包，不访问网络；已有 curl/tar/sha512sum 等基础工具时不访问软件源；
- 校验可使用 `sha512sum /usr/local/src/kibana-9.6.0-linux-x86_64.tar.gz` 与第 1 节数值比对；
- 目标机器还需可访问已启动的 ES 9.6.0；离线环境请提前准备 ES 安装/镜像。

### 9.2 Docker 单机离线

有网机器：

```bash
docker pull docker.elastic.co/kibana/kibana:9.6.0
docker save -o kibana-9.6.0.tar docker.elastic.co/kibana/kibana:9.6.0
```

目标机器：

```bash
docker load -i kibana-9.6.0.tar
docker load -i elasticsearch-9.6.0.tar   # 如尚未导入 ES 镜像
cd elasticsearch && ./manage.sh docker deploy
cd ../kibana && ./manage.sh docker deploy
```

## 10. 升级与回滚

### 10.1 裸机单机升级

`./manage.sh single upgrade <版本>` 打印手动步骤，核心流程：

1. `systemctl stop kibana`，备份 `/opt/kibana`、`/etc/kibana`（按需备份 `/var/lib/kibana`）；
2. 确认 Elasticsearch 健康且版本与目标 Kibana 兼容（建议先升级 ES；Kibana 版本不应高于 ES）；
3. 准备 `kibana-<版本>-linux-<x86_64|aarch64>.tar.gz` 到 `/usr/local/src/` 或指定 `KIBANA_TARBALL`；
4. 执行 `sudo KIBANA_VER=<版本> [KIBANA_ES_* 等原配置] bash 01-standalone/install-kibana.sh`（保留数据目录，按模板重新生成 `kibana.yml`；自定义认证/CA/密钥请带原环境变量）；
5. `./manage.sh single verify` 复验；
6. 回滚：停止服务，恢复 `/opt/kibana` 与 `/etc/kibana` 备份（必要时数据目录），启动并验证。

> 非 9.6.0 版本未内置 SHA512，需设置 `KIBANA_SHA512=<128位hex>` 或 `KIBANA_SKIP_CHECKSUM=1`（仍做 tar 完整性检查）。

### 10.2 Docker 单机升级

在 `kibana/` 目录执行：

```bash
docker pull docker.elastic.co/kibana/kibana:<新版本>
docker save -o kibana-<新版本>.tar docker.elastic.co/kibana/kibana:<新版本>
# 离线机
docker load -i kibana-<新版本>.tar

./manage.sh docker upgrade 9.7.0          # 交互确认（需输入 yes）
./manage.sh docker upgrade v9.7.0 -y      # 跳过确认
```

流程：校验版本格式 → 检查本地镜像 → 检查 `es-net` → 确认 → 备份 `02-docker/docker-compose.yml` 为 `.bak-时间戳` → awk 仅替换 `kibana` 服务镜像 tag → `docker compose up -d --no-deps --force-recreate kibana`（保留卷数据）→ 等待 healthy + `/api/status` available → 输出兼容性与回滚提示。

回滚：恢复备份的 `docker-compose.yml`，执行 `docker compose up -d --no-deps --force-recreate kibana`，再 `./manage.sh docker verify`（旧镜像需仍在本地）。

### 10.3 版本兼容性（重要）

- 升级前先确认 Elasticsearch 集群健康与版本匹配：`curl -fsS http://127.0.0.1:9200/_cluster/health`（非 red）、`curl -fsS http://127.0.0.1:9200/`；
- Kibana 与 Elasticsearch 版本需遵循 Elastic 官方兼容矩阵：**通常要求同主版本，且 Kibana 版本不应高于所连接的 Elasticsearch 版本**；升级 Elastic Stack 时建议**先升级 Elasticsearch、确认健康后再升级 Kibana**；
- 默认配对为 Elasticsearch 9.6.0 + Kibana 9.6.0。

## 11. 配置说明与安全

### 11.1 裸机单机配置（`/etc/kibana/kibana.yml`）

主要环境变量（安装脚本写入配置）：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `KIBANA_SERVER_NAME` | `kibana` | `server.name` |
| `KIBANA_HOST` | `0.0.0.0` | `server.host`（IPv4/主机名） |
| `KIBANA_PORT` | `5601` | `server.port` |
| `KIBANA_ES_HOSTS` | `http://127.0.0.1:9200` | `elasticsearch.hosts`（逗号分隔或 JSON 数组；别名 `ELASTICSEARCH_HOSTS`） |
| `KIBANA_ES_USERNAME` / `KIBANA_ES_PASSWORD` | 空 | 可选 ES Basic 认证凭据（需同时设置） |
| `KIBANA_ES_CA_CERT` | 空 | 可选 ES HTTPS CA 证书路径（复制到 `/etc/kibana/certs/es-ca.pem`） |
| `KIBANA_SECURITY_ENCRYPTION_KEY` | 空 | 可选 `xpack.security.encryptionKey`（至少 32 字符） |
| `KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY` | 空 | 可选 `xpack.encryptedSavedObjects.encryptionKey`（至少 32 字符） |
| `KIBANA_DATA_DIR` | `/var/lib/kibana` | `path.data` |

### 11.2 Docker 单机环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `SERVER_NAME` | `kibana` | Kibana `server.name` |
| `SERVER_HOST` | `"0.0.0.0"` | 容器内监听地址；由 compose 端口映射对外暴露 5601 |
| `ELASTICSEARCH_HOSTS` | `'["http://elasticsearch:9200"]'` | **JSON 数组字符串**（YAML 单引号保留内部双引号），指向 `es-net` 内的 ES |
| `TELEMETRY_ENABLED` | `"false"` | 关闭遥测，离线环境友好 |

### 11.3 安全说明（红线）

- **演练默认无认证仅适用于关闭 security 的 ES（Docker 形态/显式 insecure 的裸机 ES）**：`elasticsearch/01-standalone` 默认 secure（HTTPS TLS + 强口令），裸机 Kibana 对其必须配置 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`、`KIBANA_ES_CA_CERT`；关闭 security 的 ES 仅用于隔离内网/测试环境演练；
- **严禁将 `5601`/`9200` 暴露到公网或不可信网络**：`5601` 仅对运维网段开放；建议通过防火墙/安全组限制源 IP；
- **生产必须开启 Elasticsearch security 与 TLS**：
  - ES 启用 `xpack.security.enabled: true`、HTTP/transport TLS、强口令用户与最小权限角色（RBAC）；
  - 裸机 Kibana 通过 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME`/`KIBANA_ES_PASSWORD`（如 `kibana_system`）、`KIBANA_ES_CA_CERT` 配置；Docker 形态通过 compose/受控配置设置 `ELASTICSEARCH_HOSTS`（HTTPS）、`ELASTICSEARCH_USERNAME`/`ELASTICSEARCH_PASSWORD`（或 `ELASTICSEARCH_SERVICEACCOUNT_TOKEN`）与 `ELASTICSEARCH_SSL_CERTIFICATEAUTHORITIES`；
  - 配置 Kibana 加密密钥（`xpack.security.encryptionKey`、`xpack.encryptedSavedObjects.encryptionKey` 等，至少 32 字符）；多实例部署必须使用相同密钥；
  - 对外启用 HTTPS：裸机可配置 `server.ssl.enabled` 等或前置 Nginx/HAProxy；Docker 可前置 TLS 反向代理或挂载证书配置；
  - 凭据/密钥不要提交仓库，使用受控 `.env`、密钥管理或环境变量注入；`/etc/kibana/kibana.yml` 保持 `root:kibana 0640`；
- **多实例高可用（注意）**：Kibana 没有独立集群选主机制；多实例需共享同一个 ES、配置相同的加密密钥与一致的 ES 地址，前置负载均衡（及 `server.publicBaseUrl` 等），且各实例的 `path.data` 独立（本地目录/独立卷）；
- **防火墙按需放行**（仅运维网段）：

  ```bash
  # CentOS/RHEL/Kylin（示例：仅放行 192.168.40.0/24）
  firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.40.0/24" port port="5601" protocol="tcp" accept'
  firewall-cmd --reload
  # Ubuntu
  ufw allow from 192.168.40.0/24 to any port 5601 proto tcp
  ```

- 不要将 Docker socket、ES 凭据或 Kibana 加密密钥硬编码到仓库；生产变更前先在测试环境验证。

## 12. 后台日志 ERROR/WARN 说明（非故障）

内网演练环境（ES 关闭 security、关闭 ML/推断端点）下，Kibana 启动日志中可能出现后台 ERROR/WARN，例如：

- `plugins.securitySolution.threatIntel ... Inference endpoint not found [.elser-2-elasticsearch]`：安全解决方案的威胁情报后台任务尝试查找 ELSER 推断端点 `.elser-2-elasticsearch`，但测试环境 ES 已关闭 ML/推断能力且未部署该端点；
- `entityAnalytics.migration` 相关 ERROR/WARN：实体分析等后台任务初始化/迁移过程中因功能关闭或无认证环境产生的告警；
- 其他与安全/ML/遥测相关的后台告警。

实测结论（Docker 形态）：**这些后台日志不影响 `/api/status` 的 overall `level=available`**，Kibana 可正常提供 UI/API 访问与 ES 联调；测试已验证约 22 秒可访问且 `GET /api/status` 返回 HTTP 200 / `level=available`。裸机形态预期一致，巡检同样以 `/api/status` overall 状态与 `./manage.sh single verify` 为准。

处理建议：

- 可忽略上述后台噪声，或按目标版本文档在 Kibana 侧按需禁用相关安全/威胁情报功能（具体键名与效果以官方文档/实测为准），或在日志收集侧过滤；
- 如按生产方案开启 ES security/TLS 并配置 ML/推断端点，相关功能可按需恢复。

## 13. 常见问题（FAQ）

- **裸机安装提示无法访问 Elasticsearch**：先确认 ES 已启动且根端点可访问；若连接默认 secure 的裸机 ES，请使用 `curl -fsS --cacert /etc/elasticsearch/certs/ca.crt -u "elastic:<密码>" https://127.0.0.1:9200/` 验证，并为 Kibana 配置 `KIBANA_ES_HOSTS=https://127.0.0.1:9200`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（`/etc/elasticsearch/credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt`；若 ES 为 `ES_SECURITY_MODE=insecure` 或 Docker 演练 ES，则使用 `http://127.0.0.1:9200` 无认证。
- **裸机安装提示未内置 SHA512**：非 9.6.0 版本未内置，设置 `KIBANA_SHA512=<128位hex>` 或测试环境 `KIBANA_SKIP_CHECKSUM=1`；正式环境建议保持校验。
- **裸机等待 `/api/status` 超时**：查看 `journalctl -u kibana -n 100 --no-pager`；常见原因：ES 不可达/认证失败、5601 被占用、内存不足（Kibana 常驻约数百 MB~1GB，建议至少 2GB 可用内存）、`/var/lib/kibana` 权限异常。
- **裸机 server.host 改为具体 IP 后 `manage.sh single verify` 仍访问失败**：`manage.sh` 会读取 `/etc/kibana/kibana.yml` 的 `server.host`/`server.port` 自动调整探测地址；如仍失败请确认防火墙与本机地址正确，或临时用 `KIBANA_PORT`/`KIBANA_HOST` 环境变量覆盖。
- **Docker 部署报 `未找到 Docker 网络 es-net`**：Docker 形态必须复用 ES 单机 Docker 创建的外部网络 `es-net`。先执行 `cd ../elasticsearch && ./manage.sh docker deploy`（仓库根目录：`cd elasticsearch && ./manage.sh docker deploy`；或 `cd elasticsearch/02-docker && docker compose up -d`），不要手工 `docker network create es-net` 绕过。
- **ES 未启动时 Kibana 报错 / `/api/status` 非 available**：Kibana 启动时会连接 ES；ES 未运行、网络/地址不匹配、安全配置不一致时日志会出现连接/认证失败，`/api/status` 可能为 degraded/unavailable。先恢复 ES 并确认：
  ```bash
  curl -fsS http://127.0.0.1:9200/_cluster/health
  # 裸机：curl -fsS http://127.0.0.1:5601/api/status；journalctl -u kibana -n 100 --no-pager
  # Docker：docker exec kibana curl -fsS http://elasticsearch:9200/；docker logs --tail 100 kibana
  ```
  ES 恢复后等待重试收敛；必要时 `./manage.sh single restart` / `./manage.sh docker restart`。
- **端口 5601 被占用**：裸机与 Docker 形态不要同机同时启用；检查 `ss -ltnp | grep ':5601'`，停止占用进程/容器后再部署。
- **页面打不开 / 中文浏览器访问**：`/api/status` 返回 JSON 属正常（API 不是页面）；浏览器应访问 `http://<宿主机IP>:5601`。确认浏览器使用宿主机可达 IP、防火墙/安全组放行 5601、未经过会改写路径的代理（如需前缀代理需按官方文档配置 `server.basePath`/`server.rewriteBasePath`）。
- **内存占用**：Kibana 基于 Node.js，常驻内存通常为数百 MB 至 1GB 以上（随使用量/插件变化）；与 ES 同机时需叠加 ES 堆（演练默认 512m），建议宿主机预留至少 2GB 可用内存。
- **重新执行裸机安装脚本后自定义配置丢失**：安装脚本会按模板重写 `/etc/kibana/kibana.yml`；请通过环境变量传入 ES 地址/认证/CA/加密密钥等，或在重跑前备份并手工恢复自定义项。
- **日志出现 `threatIntel` / `.elser-2-elasticsearch` / `entityAnalytics.migration` 等 ERROR/WARN**：演练环境关闭 ML/推断端点/无认证导致，不影响 `/api/status` overall `available`，可忽略或按需禁用相关功能，详见第 12 节。
- **升级提示本地未找到镜像**：Docker `upgrade` 要求本地已有目标镜像，离线环境先 `docker pull`/`docker save`/`docker load` 后重试；裸机升级需准备目标版本 tarball，非 9.6.0 需提供 `KIBANA_SHA512` 或跳过校验。
- **Kibana 与 ES 版本不一致**：默认 ES 9.6.0 + Kibana 9.6.0；Kibana 版本不应高于所连接的 ES 版本，建议先 ES 后 Kibana，跨版本以 Elastic 官方兼容矩阵为准。
- **同机部署 ES 与 Kibana 出现 orphan 警告（Docker）**：旧版 compose 未显式固定项目名时，ES 与 Kibana 的 compose 都在 `02-docker` 目录下会被视为同一项目；当前 compose 已分别显式固定顶层 `name: es-single` / `name: kibana`，更新后重新 `docker compose up -d` 即可消除。

## 14. 参数速查

| 项 | 默认值 | 位置 |
| --- | --- | --- |
| Kibana 版本 | `9.6.0` | `01-standalone/install-kibana.sh`、`02-docker/docker-compose.yml`、`manage.sh` |
| tarball（x86_64） | `kibana-9.6.0-linux-x86_64.tar.gz`（SHA512 内置） | `01-standalone/install-kibana.sh` |
| tarball（aarch64） | `kibana-9.6.0-linux-aarch64.tar.gz`（SHA512 内置） | `01-standalone/install-kibana.sh` |
| Docker 镜像 | `docker.elastic.co/kibana/kibana:9.6.0` | `02-docker/docker-compose.yml`、`manage.sh` |
| 裸机服务/用户/配置目录 | `kibana` / `kibana` / `/etc/kibana` | `01-standalone/kibana.service`、`install-kibana.sh` |
| 裸机安装/数据目录 | `/opt/kibana` / `/var/lib/kibana` | `01-standalone/install-kibana.sh` |
| 裸机监听端口 | `5601`（`0.0.0.0:5601`，`KIBANA_HOST`/`KIBANA_PORT` 可改） | `01-standalone/kibana.yml` |
| 裸机 ES 地址 | `http://127.0.0.1:9200`（`KIBANA_ES_HOSTS`，支持逗号/JSON 数组） | `01-standalone/install-kibana.sh` |
| 裸机等待超时 | `WAIT_TIMEOUT=300` / `KIBANA_WAIT_TIMEOUT=300` | `install-kibana.sh`、`manage-local.sh` |
| 容器名/主机名/服务名 | `kibana` / `kibana` / `kibana` | `02-docker/docker-compose.yml` |
| Docker 宿主机端口 | `5601`（`5601:5601`） | `02-docker/docker-compose.yml` |
| Docker 外部网络/项目名/卷 | `es-net` / `kibana` / `kibana-data` → `/usr/share/kibana/data` | `02-docker/docker-compose.yml` |
| Docker 环境变量 | `SERVER_NAME=kibana`、`SERVER_HOST=0.0.0.0`、`ELASTICSEARCH_HOSTS='["http://elasticsearch:9200"]'`、`TELEMETRY_ENABLED=false` | `02-docker/docker-compose.yml` |
| Docker healthcheck | `curl -fsS http://127.0.0.1:5601/api/status \| grep -q '"level":"available"'`；`15s/10s/20/60s` | `02-docker/docker-compose.yml` |