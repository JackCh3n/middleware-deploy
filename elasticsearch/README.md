# Elasticsearch 9.6.0 运维方案总览

本目录提供 Elasticsearch 9.6.0 在 Linux 上的四种落地形态：**裸机单机（systemd）→ Docker 单机 → Docker 3 节点集群 → 裸机二进制 3 节点集群**。所有脚本遵循仓库统一规范：`#!/usr/bin/env bash` + `set -euo pipefail`、中文注释、`[INFO]/[ERROR]` 输出、固定镜像 tag、Compose V2 写法。

> 测试报告（Kafka + ES + Kibana 联调实测）：[`../docs/kafka-es-kibana-test-report.md`](../docs/kafka-es-kibana-test-report.md)

## 1. 版本与镜像事实（已核实）

- 版本：**Elasticsearch 9.6.0**
- 官方下载页：`https://www.elastic.co/downloads/elasticsearch`（选择 Linux x86_64 / aarch64）
- 官方 tarball（自带 JDK，无需系统 Java；脚本内置 9.6.0 两架构官方 SHA512）：
  - x86_64：`elasticsearch-9.6.0-linux-x86_64.tar.gz`
    - 下载地址：`https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz`
    - 大小：**851,238,622 字节**
    - SHA512：`7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e`
  - aarch64（ARM64）：`elasticsearch-9.6.0-linux-aarch64.tar.gz`
    - 下载地址：`https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-aarch64.tar.gz`
    - 大小：**699,175,368 字节**
    - SHA512：`bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd`
  - tarball 安装后 JDK 位于 `/opt/elasticsearch/jdk`，**无需系统 Java**；可运行在 **CentOS 7.9**；
  - 解压可能大量提示“不可信的旧时间戳”（`time stamp ... is in the future`），安装脚本使用 `tar --no-same-owner -xzf` 并忽略 stderr 时间戳警告，但仍严格检查 tar 退出码与解压结果。
- 官方 Docker 镜像：`docker.elastic.co/elasticsearch/elasticsearch:9.6.0`（固定 tag，禁止 `latest`）
  - 已实测可启动；基于 CentOS/Rocky 类系统；
  - Entrypoint：`/bin/tini -- /usr/local/bin/docker-entrypoint.sh`；Cmd：`eswrapper`；User：`1000:0`；
  - 暴露端口：`9200`/`9300`；镜像内含 `/usr/bin/curl`（healthcheck 直接使用）；
  - 配置可直接用**带点环境变量**（如 `discovery.type: single-node`、`xpack.security.enabled: "false"`）；
  - 默认启动到 healthy 约 26 秒（healthcheck `start_period=45s`、`interval=10s`、`retries=15`）。
- **安全默认与模式**：
  - **裸机单机（`01-standalone`）默认 secure**：自动生成自签 CA/节点证书并启用 HTTP TLS + transport TLS，自动生成强口令设置 `elastic` / `kibana_system`（凭据保存到 `/etc/elasticsearch/credentials.env`，`0600 root:root`）；可显式 `ES_SECURITY_MODE=insecure` 或安装后 `./manage.sh single security insecure` 切换为无认证、明文 HTTP；
  - **Docker 单机 / Docker 3 节点 / 裸机二进制 3 节点集群**：仍为隔离内网演练默认关闭 security（`xpack.security.enabled: false`、`xpack.security.enrollment.enabled: false`、ML/GeoIP 关闭），**生产必须开启 security/TLS/强口令并限制来源**（见第 14 节）；
- 宿主机内核参数：`vm.max_map_count=262144`（默认常见为 65530）。所有 Docker 部署/启动/升级入口（`03-cluster/deploy.sh`、`manage.sh docker deploy`、`manage.sh cluster deploy` 等）都会在启动前检查：小于 262144 时自动 `sysctl -w vm.max_map_count=262144` 并持久化写入 `/etc/sysctl.d/99-elasticsearch.conf`；权限不足则明确报错并提示 root 处理。裸机安装脚本同样自动检查/设置。

## 2. 目录结构

```text
elasticsearch/
├── README.md                          # 本文件：总览、端口、快速开始、manage 矩阵、验证、升级、离线、安全、FAQ
├── manage.sh                          # 统一运维入口（single|docker|cluster|cluster-binary）
├── 01-standalone/
│   ├── install-elasticsearch.sh       # 裸机一键安装（systemd，离线包优先，自带 JDK，SHA512 校验）
│   ├── elasticsearch.service          # systemd 单元模板
│   ├── elasticsearch.yml              # 单机基础配置模板
│   ├── es-security-lib.sh             # 安全模式公共函数库（证书/强口令/配置切换）
│   ├── security-mode.sh               # 安装后切换 secure / insecure / status
│   └── README.md                      # 裸机安装/离线/参数/验证/安全模式切换/卸载/重置
├── 02-docker/
│   ├── docker-compose.yml             # Docker 单机（容器名/主机名 elasticsearch，网络 es-net，端口 9200）
│   └── README.md                      # Docker 单机启停/验证/离线/vm.max_map_count/Kibana 共用 es-net/安全
└── 03-cluster/
    ├── docker-compose.yml             # 3 节点 es1/es2/es3，网络 es-cluster-net，宿主机 9200/9202/9204
    ├── deploy.sh                      # 一键部署 + 等待 3 容器 healthy + 3 节点加入集群 + verify.sh
    ├── verify.sh                      # 3 节点 healthy / _cat/nodes 3 节点 / 3 分片 1 副本索引 / 跨节点读写 / 清理
    ├── stop-all.sh                    # docker compose down -v 清理容器、网络与数据卷
    └── README.md                      # 集群架构/端口/环境变量/故障演练/多机生产改法/离线/清理/安全
└── 04-cluster-binary/
    ├── install-es-node.sh             # 单节点安装脚本（三台分别执行，静态 seed_hosts/initial_master_nodes）
    ├── elasticsearch.yml              # 集群节点配置模板
    ├── elasticsearch.service          # systemd 服务单元模板
    ├── verify.sh                      # 3 节点 / health / 分片 STARTED / 跨节点读写校验
    ├── manage-local.sh                # 本机运维入口（被 manage.sh cluster-binary 转发）
    └── README.md                      # 裸机二进制集群架构/部署/参数/验证/离线/安全
```

## 3. 四种形态对比与端口表

| 形态 | 目录 | 适用场景 | 部署载体 | 宿主机 HTTP 入口 | 内部 transport | 数据持久化 |
| --- | --- | --- | --- | --- | --- | --- |
| 裸机单机 | `01-standalone/` | 物理机/虚机单节点 | systemd 服务 `elasticsearch`，`/opt/elasticsearch` + `/etc/elasticsearch` | `9200` | `9300`（单机不使用集群通信） | `/var/lib/elasticsearch` |
| Docker 单机 | `02-docker/` | 开发/测试快速启动、与 Kibana 联调 | 容器 `elasticsearch` + 卷 `es-data`，网络 `es-net` | `9200`（`9200:9200`） | 容器内 `9300`，**不映射** | 命名卷 `es-data` |
| 3 节点集群 | `03-cluster/` | 高可用演示/测试（可改多机生产） | 容器 `es1/es2/es3` + 卷 `es1-data`~`es3-data`，网络 `es-cluster-net` | `9200`（es1）/ `9202`（es2）/ `9204`（es3） | 容器内 `9300`（es1/es2/es3 互信），**不映射** | 命名卷 `es1-data`~`es3-data` |
| 裸机二进制 3 节点集群 | `04-cluster-binary/` | 三台物理机/虚机、不使用 Docker 的生产多机形态 | 每台 systemd 服务 `elasticsearch`，`/opt/elasticsearch` + `/etc/elasticsearch`（tarball 自带 JDK） | 每台节点 `9200` | 每台节点 `9300`（仅节点间内网互通） | 每台节点 `/var/lib/elasticsearch` |

端口说明：

| 端口 | 用途 | 说明 |
| --- | --- | --- |
| `9200` | HTTP API（单机/ Docker / 集群 es1） | 裸机单机 `http.port`、Docker 单机 `9200:9200`、集群 es1 `9200:9200` |
| `9202` | 集群 es2 的 HTTP API | 宿主机 `9202:9200`（es2） |
| `9204` | 集群 es3 的 HTTP API | 宿主机 `9204:9200`（es3） |
| `9300` | transport（节点间通信） | 裸机单机监听 9300（单机不需组网）；Docker 单机/集群仅为容器内端口，**不映射宿主机**；多机生产需发布并仅对集群节点网段放通 |

- 集群宿主机端口映射：`es1` `9200:9200`、`es2` `9202:9200`、`es3` `9204:9200`；
- **单机与集群不能同时占用 9200**：裸机单机、`02-docker` 与 `03-cluster` 的 `es1` 都占用宿主机 `9200`，同机不要同时运行；
- 网络隔离：`02-docker` 使用 `es-net`（显式 `name: es-net`），`03-cluster` 使用 `es-cluster-net`（显式 `name: es-cluster-net`），互不冲突；
- Compose 项目名隔离：`02-docker` 与 `03-cluster` 顶层分别显式固定 `name: es-single` / `name: es-cluster`，避免各中间件同名 `02-docker`/`03-cluster` 目录导致项目名冲突（例如与 Kibana 同机部署时不再出现 orphan 警告）；
- 裸机二进制集群三台节点均监听 `9200/9300`（不需要错开端口），不同形态不要在同一台机器上同时启用；`9300` 仅在集群节点内网互通放行。

## 4. 与 Kibana 配合

Kibana 提供裸机单机（`kibana/01-standalone`）与 Docker 单机（`kibana/02-docker`）两种形态：

- **裸机单机 Kibana**：默认直连 `http://127.0.0.1:9200`，可直接对接本目录 `01-standalone` 裸机 ES 单机；对接本目录 `04-cluster-binary` 或 `03-cluster` 集群时，通过 `KIBANA_ES_HOSTS="http://IP1:9200,http://IP2:9200,http://IP3:9200"` 指定可达节点（Docker 集群需使用宿主机映射端口 9200/9202/9204 或节点实际可达端口）；
- **Docker 单机 Kibana**：`02-docker` 的 `es-net` 已显式命名（`name: es-net`），容器名/主机名固定为 `elasticsearch`，Kibana 方案可直接以 external 网络接入，无需依赖宿主机端口：

```yaml
# Kibana 侧 compose 关键片段（实际以 Kibana 方案为准）
services:
  kibana:
    image: docker.elastic.co/kibana/kibana:9.6.0
    container_name: kibana
    environment:
      ELASTICSEARCH_HOSTS: '["http://elasticsearch:9200"]'
    networks:
      - es-net
    ports:
      - "5601:5601"

networks:
  es-net:
    external: true
    name: es-net
```

- ES 侧必须保持 `es-net` 显式 `name: es-net`、容器名/主机名 `elasticsearch`，不可改名；
- Kibana 容器加入 `es-net` 后通过 `http://elasticsearch:9200` 访问；内网演练阶段双方都关闭 security 即可免认证联调；生产需同时为 ES 与 Kibana 开启认证/TLS；
- `03-cluster` 使用 `es-cluster-net`，如 Kibana 要对接集群，可单独将 Kibana 接入 `es-cluster-net` 并指向 `http://es1:9200`（或通过宿主机 9200 入口），但注意集群演示网络名与单机网络名不同；
- `docker compose down` 不会影响其他容器对 `es-net` 的使用，但在 Kibana 运行期间不要手工 `docker network rm es-net`。

## 5. 快速开始

```bash
# 裸机单机（需 root；默认 secure：TLS + 强口令；优先使用 /usr/local/src 或脚本同目录离线包，否则下载）
sudo bash elasticsearch/01-standalone/install-elasticsearch.sh
# 显式安装为无认证、明文 HTTP（仅隔离内网/测试）
sudo ES_SECURITY_MODE=insecure bash elasticsearch/01-standalone/install-elasticsearch.sh

# Docker 单机
cd elasticsearch/02-docker && docker compose up -d
# 或统一入口（自动检查 vm.max_map_count + 等待 healthy + 打印版本）
cd elasticsearch && ./manage.sh docker deploy && ./manage.sh docker verify

# 3 节点集群（一键部署 + 等待 3 容器/3 节点 + verify）
cd elasticsearch/03-cluster && bash deploy.sh
# 或统一入口
cd elasticsearch && ./manage.sh cluster deploy

# 裸机二进制 3 节点集群（三台机器分别执行，节点列表一致；全部完成后任意一台 verify）
cd elasticsearch/04-cluster-binary
sudo ES_CLUSTER_NODES="es1=192.168.10.21,es2=192.168.10.22,es3=192.168.10.23" bash install-es-node.sh
bash verify.sh

# 统一运维入口
./manage.sh help
```

## 6. 01-standalone 裸机单机

详见 [`01-standalone/README.md`](01-standalone/README.md)。要点：

- `install-elasticsearch.sh` 支持 CentOS/RHEL 7/8/9、银河麒麟 Kylin V10 与 Ubuntu 20.04/22.04 双分支，支持 x86_64/aarch64；已有工具（`tar`/`sed`/`grep`/`sha512sum`/`useradd`/`groupadd`/`curl` 等）时离线不访问软件源；
- 安装包优先级：`ELASTICSEARCH_TARBALL` → `ES_TARBALL`（兼容别名）→ 脚本同目录 → `/usr/local/src/`；都没有才从官方 URL（可由 `ELASTICSEARCH_DOWNLOAD_URL` 覆盖）下载；
- SHA512 内置 9.6.0 x86_64/aarch64 官方值；支持 `ELASTICSEARCH_SHA512` 覆盖、`ELASTICSEARCH_SKIP_CHECKSUM=1` 跳过（跳过时仍执行 `tar -tzf` 完整性检查）；校验失败立即退出；
- **安全默认（secure）**：安装脚本生成/复用自签 CA 与节点证书（`/etc/elasticsearch/certs/`、CA 私钥 `/etc/elasticsearch/ca/ca.key`），开启 HTTP TLS（HTTPS 9200）与 transport TLS，并设置 `elastic` / `kibana_system` 随机 24 位强密码，凭据保存到 `/etc/elasticsearch/credentials.env`（`0600 root:root`）；`security.env` 记录当前模式与 CA 路径；
- **可选不安全模式**：安装时 `ES_SECURITY_MODE=insecure`，或安装后 `sudo ./manage.sh single security insecure`（无认证、明文 HTTP，仅隔离内网/测试）；可随时 `sudo ./manage.sh single security secure` 切回 TLS+强口令（已有证书复用；已有凭据文件默认沿用密码，可传 `ES_ELASTIC_PASSWORD` / `ES_KIBANA_SYSTEM_PASSWORD` 轮换）；`single security status` 查看当前模式/证书/凭据路径；
- 流程：`vm.max_map_count` 检查/设置并持久化 → 创建系统用户/组 `elasticsearch`（nologin）→ 解压安装到 `/opt/elasticsearch`（重复安装保留数据）→ 复制包内 `config/` 到 `/etc/elasticsearch/`（含 `jvm.options`、`log4j2.properties` 等；目录 `root:elasticsearch 0750`，文件 `0640`，组不可写）→ 生成单机基础 `elasticsearch.yml`（`discovery.type: single-node`、`network.host: 0.0.0.0`、`http.port: 9200`、`transport.port: 9300`、`path.data`/`path.logs`、ML/GeoIP 关闭）→ 按安全模式追加受管安全块（secure 生成/复用证书；insecure 关闭 security）→ 写入 `jvm.options.d/heap.options` → 以 `elasticsearch` 用户预创建 `/etc/elasticsearch/elasticsearch.keystore`（`0660`）→ 数据 `/var/lib/elasticsearch`、日志 `/var/log/elasticsearch` 属主 `elasticsearch` `0750` → 安装 systemd 服务并 `enable`+`restart` → secure 模式等待 HTTPS 就绪并通过 `elasticsearch-reset-password`+安全 API 设置强口令/写 `credentials.env`，校验带认证 health 且未认证请求返回 401/403；insecure 模式等待 HTTP health `green`/`yellow`（最多 120s）→ 校验根端点 `version.number=9.6.0` → 创建测试索引（1 分片 0 副本）/写入/读取/删除（trap 清理）→ 汇总；
- 常见环境变量：`ES_VER=9.6.0`、`ES_ARCH=x86_64|aarch64`（默认按 `uname -m` 识别）、`ES_SECURITY_MODE=secure|insecure`（默认 `secure`）、`ES_ELASTIC_PASSWORD`、`ES_KIBANA_SYSTEM_PASSWORD`、`ELASTICSEARCH_TARBALL`/`ES_TARBALL`、`ELASTICSEARCH_DOWNLOAD_URL`、`ELASTICSEARCH_SHA512`、`ELASTICSEARCH_SKIP_CHECKSUM`、`ES_CLUSTER_NAME=middleware-es`、`ES_NODE_NAME=es-node-1`、`ES_HTTP_HOST=0.0.0.0`、`ES_HTTP_PORT=9200`、`ES_TRANSPORT_PORT=9300`、`ES_HEAP_OPTS="-Xms512m -Xmx512m"`、`ES_DATA_DIR=/var/lib/elasticsearch`、`ES_LOG_DIR=/var/log/elasticsearch`、`WAIT_TIMEOUT=120`；
- 卸载/重置见 `01-standalone/README.md` 第 9 节（停止/禁用服务、移除单元与 `/opt/elasticsearch`、`/etc/elasticsearch`、`/var/lib/elasticsearch`、`/var/log/elasticsearch`、删除系统用户/组）。

## 7. 02-docker Docker 单机

详见 [`02-docker/README.md`](02-docker/README.md)。要点：

- 服务名/容器名/主机名 `elasticsearch`，网络 `es-net`（显式 `name: es-net`），卷 `es-data`（显式 `name: es-data`），端口 `9200:9200`（`9300` 不映射）；
- 固定镜像 `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`，带点环境变量：`discovery.type: single-node`、`xpack.security.enabled: "false"`、`xpack.security.enrollment.enabled: "false"`、`xpack.ml.enabled: "false"`、`ingest.geoip.downloader.enabled: "false"`、`ES_JAVA_OPTS: "-Xms512m -Xmx512m"`；
- healthcheck：`curl -fsS 'http://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=5s'`，`interval 10s`、`timeout 10s`、`retries 15`、`start_period 45s`（实测启动约 26s）；
- 启动前必须满足宿主机 `vm.max_map_count >= 262144`（`manage.sh docker deploy` 自动检查/设置并持久化；直接 `docker compose up -d` 需手工确认）；
- `docker compose up -d` / `ps` / `logs`；`stop|start|restart`；`down` 保留卷 `es-data`，`down -v` 清空数据；
- 与 Kibana 共用 `es-net`（Kibana external 接入，访问 `http://elasticsearch:9200`）。

## 8. 03-cluster 3 节点集群

详见 [`03-cluster/README.md`](03-cluster/README.md)。要点：

- 3 个节点 `es1`/`es2`/`es3`，同处 `es-cluster-net`（显式 `name`），固定 `container_name` 与 `hostname`，各自独立数据卷 `es1-data`~`es3-data`；
- 环境变量：`cluster.name: es-cluster`、`node.name: esN`、`discovery.seed_hosts: "es1,es2,es3"`、`cluster.initial_master_nodes: "es1,es2,es3"`、`network.host: 0.0.0.0`、关闭 security/enrollment/ML/GeoIP、`ES_JAVA_OPTS: "-Xms512m -Xmx512m"`；每服务显式 `image`（YAML 锚点只复用 restart/网络/healthcheck）；
- healthcheck 每节点本地存活：`curl -fsS 'http://127.0.0.1:9200/_cluster/health?local=true'`（`interval 10s`、`timeout 10s`、`retries 15`、`start_period 45s`）；
- 宿主机入口：es1 `9200`、es2 `9202`、es3 `9204`（均映射容器 9200）；transport 9300 不映射；
- `deploy.sh`：检查 docker/compose/镜像 → 检查/设置 `vm.max_map_count` → `docker compose up -d` → 等 3 容器 healthy（`WAIT_TIMEOUT=240`）→ 等 `http://127.0.0.1:9200/_cluster/health` 可访问、status 非 red、`number_of_nodes=3` 且 `_cat/nodes` 含 es1/es2/es3（`CLUSTER_TIMEOUT=240`）→ 调 `verify.sh` → 汇总；
- `verify.sh`：3 容器 running/healthy → `_cat/nodes` 3 节点 → `_cluster/health number_of_nodes=3` → 创建 `es-verify-<时间戳>`（3 主分片 1 副本）→ 等索引 health green 且 `_cat/shards` 中 STARTED 分片数=6 → es1 写、es3（9204）读校验，再 es2 写/es1 读、es3 写/es2 读校验 → 删除索引（trap 失败也清理）；
- 清理：`bash stop-all.sh`（`docker compose down -v`，删除容器、网络与三个数据卷，数据清空）。

### 8.1 04-cluster-binary 裸机二进制 3 节点集群

详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。要点：

- 三台机器分别执行 `install-es-node.sh`，安装到 `/opt/elasticsearch`（tarball 自带 JDK）、配置 `/etc/elasticsearch`、数据 `/var/lib/elasticsearch`、日志 `/var/log/elasticsearch`，由 systemd 服务 `elasticsearch` 托管；
- 节点名默认按本机 IP 匹配 `ES_CLUSTER_NODES`（`es1=IP1,es2=IP2,es3=IP3`，恰好 3 个）；三节点配置 `discovery.seed_hosts` 为三节点 `IP:9300`、`cluster.initial_master_nodes` 为 `es1,es2,es3`、角色 `master,data,ingest`；
- 默认堆 `-Xms512m -Xmx512m`，自动设置并持久化 `vm.max_map_count=262144`；默认关闭 security/enrollment/ML/GeoIP，仅用于内网演练；
- 离线优先使用本地 tarball（`ES_TARBALL`/`ELASTICSEARCH_TARBALL` → 脚本同目录 → `/usr/local/src/`），x86_64/aarch64 均内置 9.6.0 SHA512 校验；
- 安装后 `/etc/elasticsearch/cluster.env` 保存节点列表、节点名/IP、端口与版本，供 `verify.sh`/`manage-local.sh` 复用；三台完成后任意一台执行 `bash verify.sh` 校验 3 节点、3 主 1 副索引 6 分片 `STARTED` 与跨节点读写。

## 9. 统一运维入口 manage.sh

```bash
./manage.sh <形态> <动作> [参数] [-y]
```

| 形态 | 常用动作 |
| --- | --- |
| `single` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `security <secure\|insecure\|status>` / `upgrade <版本>`（仅打印手动步骤） |
| `docker` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>`（需本地镜像） |
| `cluster` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `node-stop <es1\|es2\|es3>` / `node-start <es1\|es2\|es3>` / `upgrade <版本>`（逐节点滚动） |
| `cluster-binary` | `deploy`（本机节点，需 root 与 `ES_CLUSTER_NODES`）/ `status` / `start` / `stop` / `restart` / `verify`（集群级）/ `upgrade <版本>`（打印滚动步骤） |

动作说明：

- `deploy`：`single` 调 `install-elasticsearch.sh`（需 root）；`docker` 自动检查/设置 `vm.max_map_count`、`docker compose up -d`、等待 healthy 并打印版本；`cluster` 调 `03-cluster/deploy.sh`（内含 sysctl 检查、3 容器 healthy、3 节点收敛与 verify）；
- `status`：`single` 输出 `systemctl status` + curl 根端点/版本 + health + `_cat/indices`；`docker` 输出 `compose ps` + 容器 healthy + curl 版本 + health；`cluster` 输出三节点容器状态 + `_cat/nodes` + health（异常时退出码非 0）；
- `start | stop | restart`：`single` = `systemctl`（启动后等待健康）；`docker`/`cluster` = `docker compose` 对应动作（`start`/`restart` 后等待容器 healthy；`cluster` 还需等待 3 节点集群就绪）；`docker`/`cluster` 启动前自动检查/设置 `vm.max_map_count`；
- `verify`：`single` = systemd active + curl 版本/health + 创建 1 分片 0 副本索引/写文档/读校验/删除（自动适配 secure HTTPS/CA/elastic 认证或 insecure HTTP）；`docker` = 容器 healthy + curl 版本/health + 索引建/写/读/删；`cluster` = 执行 `03-cluster/verify.sh`；
- `security <secure|insecure|status>`：仅 `single`；调用 `01-standalone/security-mode.sh` 切换/查看安全模式（secure=TLS+强口令，insecure=无认证明文 HTTP；切换只重启服务、保留数据与已有证书）；
- `node-stop <es1|es2|es3>` / `node-start <es1|es2|es3>`：仅 `cluster`；停/启容器；`node-start` 等待该节点 healthy 且集群恢复 3 节点（节点未恢复期间查询失败自动重试）；
- `upgrade <版本> [-y]`：版本接受 `9.7.0` 或 `v9.7.0`（规范化为无 `v`）；`single` 打印手动升级步骤；`docker`/`cluster` 要求本地已有 `docker.elastic.co/elasticsearch/elasticsearch:<版本>` 镜像（否则提示 `docker load`），确认（`-y` 跳过）后备份 compose 为 `.bak-时间戳`，仅替换对应服务的 ES 镜像 tag，执行 `docker compose up -d --no-deps --force-recreate <服务>`；`cluster` 按 `es1 -> es2 -> es3` 逐节点重建，每个节点等待 healthy 且集群恢复 3 节点再继续；
- `-y/--yes`：全局参数，位置不限，跳过交互确认；破坏性动作 `upgrade` 无 `-y` 时要求输入 `yes`；
- root 自检：`single deploy`、`single status/verify/start/stop/restart`、`single security` 需 root（secure 模式需读取 `/etc/elasticsearch` 凭据/CA）；非 root 执行会明确报错；Docker/cluster 动作自检 docker 与 Compose V2；
- 缺少动作（如 `./manage.sh docker`）会提示缺少动作并打印用法，退出非 0。

常用示例：

```bash
./manage.sh single deploy                 # 裸机一键安装（需 root；默认 secure TLS+强口令）
./manage.sh single verify                 # 裸机验证（自动适配 secure/insecure 模式）
sudo ./manage.sh single security status   # 查看安全模式、CA/凭据路径
sudo ./manage.sh single security insecure # 切换为无认证、明文 HTTP（仅隔离内网/测试）
sudo ./manage.sh single security secure   # 切换为 TLS + 强口令（生成/复用证书并设置强密码）
./manage.sh docker deploy                 # Docker 单机启动
./manage.sh docker verify                 # Docker 单机验证
./manage.sh cluster deploy                # 3 节点集群部署 + 验证
./manage.sh cluster verify                # 集群完整验证
./manage.sh cluster node-stop es1         # 故障演练：停 es1
./manage.sh cluster node-start es1        # 恢复 es1
./manage.sh cluster upgrade 9.7.0 -y      # 滚动升级（需先 docker load 新镜像）
./manage.sh docker upgrade v9.7.0         # Docker 单机升级（需确认或 -y）
./manage.sh single upgrade 9.7.0          # 打印裸机手动升级步骤（不自动执行）
sudo ES_CLUSTER_NODES="es1=IP1,es2=IP2,es3=IP3" ./manage.sh cluster-binary deploy  # 裸机二进制每台执行一次
./manage.sh cluster-binary verify          # 裸机二进制集群 3 节点 / 分片 / 跨节点读写
./manage.sh help
```

## 10. 验证方法

通用 curl 端点（默认无认证；若有代理请加 `--noproxy '*'`）：

```bash
# 根端点与版本（version.number 应为 9.6.0）
curl -fsS http://127.0.0.1:9200/
# 健康检查（单机应 green；3 节点集群在全部分片可分配时 green，停 1 节点可 yellow）
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
# 节点/索引/分片
curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'
curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'
curl -fsS 'http://127.0.0.1:9200/_cat/shards?v'
```

各形态验证命令：

- 裸机单机：`./manage.sh single verify`，或 `01-standalone/README.md` 第 5 节手工命令；
- Docker 单机：`./manage.sh docker verify`，或 `02-docker/README.md` 第 4 节手工命令（宿主机 curl 或 `docker exec elasticsearch curl`）；
- 3 节点集群：`./manage.sh cluster verify` / `cd 03-cluster && bash verify.sh`（3 容器 healthy / 3 节点 / 3 主分片 1 副本 green / 6 分片 STARTED / 跨节点读写一致 / 清理测试索引）。

## 11. 故障演练

3 节点集群停 1 个节点（如 `es1`）后，剩余 `es2`、`es3` 仍满足 master 选举多数派（2/3），master 自动重新选举，分片副本提升/重分配，集群 health 通常为 `yellow`（`number_of_nodes=2`），仍可通过 `es2`（`9202`）与 `es3`（`9204`）端口读写：

```bash
cd elasticsearch
./manage.sh cluster node-stop es1          # 或 cd 03-cluster && docker stop -t 60 es1
# es1 停机后 9200 不可用，使用 es2/es3 端口观察与读写
curl -fsS 'http://127.0.0.1:9202/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9204/_cat/nodes?v'
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"fault-drill-ok"}' 'http://127.0.0.1:9202/fault-drill/_doc/1?refresh=true'
curl -fsS 'http://127.0.0.1:9204/fault-drill/_doc/1'
./manage.sh cluster node-start es1         # 恢复并等待 healthy + 3 节点
cd 03-cluster && bash verify.sh            # 集群恢复后复验
```

详细演练步骤（含 master 观察、演练前建索引、异常重试说明与清理）见 [`03-cluster/README.md`](03-cluster/README.md) 第 4 节。注意停节点期间 `verify.sh` / `manage.sh cluster status` 因要求三节点全部健康会提示异常，属预期行为。

## 12. 升级

### 12.1 裸机单机

- `./manage.sh single upgrade <版本>` 只打印手动步骤，不自动执行；推荐流程：停服并备份 `/etc/elasticsearch`（含 `certs/`、`ca/`、`security.env`、`credentials.env`）、`/var/lib/elasticsearch` → 准备新版本对应架构 tarball（`<x86_64|aarch64>`）与官方 SHA512（下载页：`https://www.elastic.co/downloads/elasticsearch`）→ 执行 `ES_VER=<版本> ELASTICSEARCH_TARBALL=/path/... ELASTICSEARCH_SHA512=<sha512> bash 01-standalone/install-elasticsearch.sh`（脚本停服替换 `/opt/elasticsearch`、复制包内 config 并按模板重新生成配置/堆参数、保留数据/证书/凭据，按 `ES_SECURITY_MODE`（默认 secure）追加安全块、重启并验证）或手工替换 `/opt/elasticsearch` 后 `systemctl restart elasticsearch` → 验证根端点 `version.number`、health、`./manage.sh single verify` → 回滚需恢复旧二进制、`/etc/elasticsearch` 与 `/var/lib/elasticsearch` 备份（**Elasticsearch 不支持就地降级数据目录**，升级前务必备份数据或创建 Snapshot）；曾手工修改 `/etc/elasticsearch` 配置时升级前先备份（安装脚本会覆盖模板文件）；
- 跨版本需先确认官方 Upgrade 文档的升级路径与兼容矩阵；多节点必须逐节点滚动升级，禁止同时重启所有节点；滚动前可临时关闭分片重分配：
  ```bash
  PUT _cluster/settings
  {"persistent":{"cluster.routing.allocation.enable":"primaries"}}
  ```
  全部节点升级完成且确认 `_cat/nodes` 版本一致、health green 后恢复：
  ```bash
  PUT _cluster/settings
  {"persistent":{"cluster.routing.allocation.enable":null}}
  ```
  不要长期保持 `primaries`（副本无法分配）；升级期间不要调整副本数/分片分配；`cluster.routing.allocation.exclusive` / `cluster.routing.allocation.exclude.*` 等分配设置在需要排空节点时按官方文档手动调整。

### 12.2 Docker 单机 / 3 节点滚动升级

- 目标镜像必须先存在于本地：`docker image inspect docker.elastic.co/elasticsearch/elasticsearch:<版本>`；离线机器先 `docker load -i elasticsearch-<版本>.tar`；
- `./manage.sh docker upgrade <版本> [-y]`：备份 `02-docker/docker-compose.yml` 为 `.bak-时间戳` → 仅替换 `elasticsearch` 服务的 ES 镜像 tag → `docker compose up -d --no-deps --force-recreate elasticsearch` → 等待 healthy（数据卷 `es-data` 保留）；完成后提示可按需手动调 `cluster.routing.allocation.exclusive` / `cluster.routing.allocation.enable` 等集群设置；
- `./manage.sh cluster upgrade <版本> [-y]`：要求升级前 3 节点全部 healthy → 备份 `03-cluster/docker-compose.yml` → 按 `es1 -> es2 -> es3` 逐节点替换 tag 并 `docker compose up -d --no-deps --force-recreate <节点>` → 每个节点等待 healthy 且集群恢复 3 节点后再处理下一节点（每次保留 2/3 节点可用）；
- 跨版本升级前请备份数据卷；升级后检查 `/_cluster/health`、`_cat/nodes?h=name,version` 与索引读写；如需调整分片分配，可手动调用 `cluster.routing.allocation.exclusive` / `cluster.routing.allocation.exclude.*` / `cluster.routing.allocation.enable` 等集群设置（如升级期间临时关闭分配，完成后务必恢复为 `null`/`all`）。

## 13. 离线部署

### 13.1 裸机形态

准备官方 tarball（放到 `/usr/local/src/` 或 `elasticsearch/01-standalone/`，脚本优先本地读取，不访问网络）；官方下载页：`https://www.elastic.co/downloads/elasticsearch`（选择 Linux x86_64 / aarch64）：

| 文件 | 下载地址 | 大小 | SHA512 |
| --- | --- | --- | --- |
| `elasticsearch-9.6.0-linux-x86_64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz` | `851,238,622` 字节 | `7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e` |
| `elasticsearch-9.6.0-linux-aarch64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-aarch64.tar.gz` | `699,175,368` 字节 | `bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd` |

- 也支持 `ELASTICSEARCH_TARBALL=/path/...`（或 `ES_TARBALL`）显式指定，以及 `ELASTICSEARCH_DOWNLOAD_URL` 指向内网镜像；
- 内置 SHA512 校验（x86_64/aarch64 两架构均内置）；跳过后仍执行 tar 完整性检查；
- tarball 自带 JDK，无需额外准备 Java/JDK 包；CentOS 7.9 可直接运行；ARM64 机器请选择 `aarch64` 包。

### 13.2 Docker 形态

有网机器：

```bash
docker pull docker.elastic.co/elasticsearch/elasticsearch:9.6.0
docker save -o elasticsearch-9.6.0.tar docker.elastic.co/elasticsearch/elasticsearch:9.6.0
```

离线机器：

```bash
docker load -i elasticsearch-9.6.0.tar
docker images | grep 'elasticsearch/elasticsearch'    # 应存在 9.6.0
# Docker 单机
cd elasticsearch/02-docker && docker compose up -d
# 3 节点集群
cd elasticsearch/03-cluster && bash deploy.sh
```

离线升级同理：有网机器 `docker pull ...:<新版本> && docker save -o elasticsearch-<新版本>.tar ...`，离线机 `docker load -i elasticsearch-<新版本>.tar` 后执行 `manage.sh ... upgrade <新版本>`。

## 14. 安全说明（红线）

- **默认安全模式（按形态）**：
  - **裸机单机（`01-standalone`）默认 secure**：HTTP TLS + transport TLS + 强口令（自动生成自签 CA/证书与 `elastic` / `kibana_system` 随机强密码，凭据 `/etc/elasticsearch/credentials.env`，`0600 root:root`）；未认证请求被拒绝（401/403）。自签 CA 仅用于本方案内部信任，生产可替换为正式 CA 证书；
  - **Docker 单机 / Docker 3 节点 / 裸机二进制 3 节点集群**默认仍关闭 security（`xpack.security.enabled: false`），**无认证、无 TLS、无默认账号口令**；任何能访问 `9200`（Docker 集群 `9200/9202/9204`，裸机二进制每台 `9200`）的客户端都可以读写/删除索引、修改集群设置、执行管理 API。**仅限隔离内网/测试环境**，严禁暴露公网或不可信网络；
  - 裸机单机如需临时无认证演练，可显式 `ES_SECURITY_MODE=insecure` 安装或 `sudo ./manage.sh single security insecure` 切换；生产必须保持/切回 secure；
- **生产安全要求（所有形态）**：
  - `xpack.security.enabled: true`（9.6 默认开启），配置 TLS/HTTPS（HTTP 与 transport 证书）、强口令用户与最小权限角色（RBAC）；Docker/裸机集群生产需按官方文档启用安全（当前默认关闭仅演练）；
  - 裸机单机凭据/证书由安装脚本生成并保存在 root-only 文件（`credentials.env 0600`、`ca/ca.key 0600`），禁止提交仓库或放宽权限；Docker 凭据/证书通过 Docker secrets、受控 `.env` 或外部密钥管理注入，禁止明文写入仓库或 compose 文件；
  - 限制 `9200`（Docker 集群 `9200/9202/9204`，裸机二进制每台 `9200`）仅可信应用/运维网段访问；`9300` 仅本机/集群节点内网互信，严禁对公网/业务网段开放；
- **端口收敛**：演示形态下 Docker 单机/集群的 `9300` 不映射宿主机，减少暴露面；裸机单机 `9300` 仅本机/节点使用，如需多机请限制来源；
- **防火墙按需**：`firewall-cmd` / `ufw` 仅放行实际启用的 HTTP/HTTPS 端口（建议 rich rule 限制来源网段），生产 `9300` 仅节点网段；
- **Kibana 联调**：裸机单机默认 secure 时，裸机 Kibana 需配置 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（见 ES `credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt`；Docker ES/Kibana 内网演练可双方关闭 security；生产需同时开启 Kibana 认证与 ES TLS/认证，并限制 Kibana `5601` 来源；
- **低内存/离线配置**：`xpack.ml.enabled: false`、`ingest.geoip.downloader.enabled: false` 为测试机资源/离线环境所需；生产按需开启并评估资源与安全影响。

## 15. 常用问题（FAQ）

- **`vm.max_map_count` 太低导致启动失败/异常**：Elasticsearch 要求 `>= 262144`（默认常见 65530）。执行：
  ```bash
  sudo sysctl -w vm.max_map_count=262144
  echo 'vm.max_map_count=262144' | sudo tee /etc/sysctl.d/99-elasticsearch.conf
  ```
  本方案 `install-elasticsearch.sh`、`03-cluster/deploy.sh` 与 `manage.sh docker/cluster deploy|start|restart|upgrade` 会自动检查/设置并持久化；权限不足会明确报错并提示 root 处理；Docker 容器共享宿主机内核参数，必须在宿主机设置。
- **启动日志出现 security disabled 警告**：只有 `xpack.security.enabled=false`（裸机单机显式 insecure，或 Docker/集群演练默认）时 ES 会警告安全功能关闭及生产风险；内网演练属预期；生产改为 `true` 并按第 14 节配置 TLS/口令/用户（裸机单机默认已是 secure，不应出现该警告）。
- **离线环境 DNS / 主机名解析慢或失败**：确保 `/etc/hosts` 包含本机主机名映射（裸机 systemd 与 Docker 容器启动时可能反向解析主机名）；Docker 容器之间通过自定义网络 `es-net`/`es-cluster-net` 的 DNS 解析 `elasticsearch`/`es1`/`es2`/`es3`；脚本内 curl 访问本机均加 `--noproxy '*'` 与 `timeout` 保护，避免代理/网络异常导致等待卡死；已关闭 GeoIP 在线下载与 ML，离线不会访问外网。
- **数据目录权限问题**：
  - 裸机：数据 `/var/lib/elasticsearch`、日志 `/var/log/elasticsearch` 必须为 `elasticsearch:elasticsearch` `0750`；配置目录 `/etc/elasticsearch` 为 `root:elasticsearch 0750`、配置文件 `0640`；手动复制/恢复后请重新 `chown -R elasticsearch:elasticsearch`；若启动报 `unable to create temporary keystore`（exit code 78），说明缺少 keystore 且配置目录不可写，请以 `elasticsearch` 用户预创建 `elasticsearch.keystore`（见 01-standalone README FAQ）；
  - Docker：官方镜像以 `1000:0` 运行；使用命名卷 `es-data` 一般无需处理，若改为宿主机 bind mount，请确保目录可写：`sudo chown -R 1000:0 /path/to/data`；
- **单机与集群不能同时占 9200**：裸机单机、`02-docker`、`03-cluster` 的 es1 都占用宿主机 9200，同机只能运行其中一种（集群 es2/es3 还占 9202/9204）；网络名 `es-net` 与 `es-cluster-net` 已区分。
- **单机/集群 health 为 yellow 是否正常**：单机索引若设置副本会 yellow；验证索引用 0 副本应 green。集群测试索引 3 主 1 副在 3 节点应 green（6 分片 STARTED）；若 yellow 检查 `_cat/shards/<index>?v`、节点是否全部加入、磁盘水位；停 1 节点演练时 yellow 属预期。
- **容器启动多久 / healthcheck 超时**：实测 Docker 单机约 26 秒到 healthy；healthcheck `start_period=45s`、`interval=10s`、`retries=15`；`deploy.sh`/`manage.sh` 等待容器 healthy 默认 240s，集群收敛默认 240s。首次启动慢可查看 `docker logs --tail 100 <容器>`。
- **`cluster.initial_master_nodes` 的作用**：仅用于**首次空数据目录**引导 3 节点集群选主，三节点必须一致（`"es1,es2,es3"`）；已有数据后重启不会重新引导；如集群长期运行可按官方建议移除以避免误用；清空数据卷重新部署时会再次生效。
- **解压提示“不可信的旧时间戳”**：官方 tarball 常见现象；脚本用 `tar --no-same-owner -xzf` 并忽略时间戳类 stderr 警告，但仍检查退出码与解压结果（缺少 `bin/elasticsearch` 等会报错）。
- **离线升级镜像缺失**：`manage.sh ... upgrade <版本>` 要求本地已有 `docker.elastic.co/elasticsearch/elasticsearch:<版本>`，否则报错并提示 `docker pull`/`docker save`/`docker load`；先导入镜像再升级。
- **Docker `down -v` / `stop-all.sh` 数据清空**：`stop-all.sh` 执行 `docker compose down -v` 会删除集群三个数据卷，数据不可恢复；保留数据请用 `docker compose down`（不带 `-v`）或 `manage.sh cluster stop`；升级/变更前建议备份数据卷。
- **Kibana 无法通过 `es-net` 访问 ES**：确认 `02-docker/docker-compose.yml` 的 `networks.es-net.name` 为 `es-net`、容器名/主机名为 `elasticsearch`；Kibana 侧使用 `external: true` 接入 `es-net` 并配置 `ELASTICSEARCH_HOSTS=http://elasticsearch:9200`；勿手工删除网络。
- **同机部署 ES 与 Kibana 出现 orphan 警告（`Found orphan containers ([elasticsearch]) for this project`）**：旧版 compose 未显式固定项目名时，`02-docker` 目录同名会导致 ES 与 Kibana 被视为同一 Compose 项目；请确认使用带顶层 `name: es-single`（ES 单机）与 `name: kibana`（Kibana）的当前 compose，更新后执行 `docker compose up -d` 重建即可，两个项目独立互不视为 orphan。

## 16. 参数速查

| 项 | 默认值 | 位置 |
| --- | --- | --- |
| Elasticsearch 版本 / 镜像 | `9.6.0` / `docker.elastic.co/elasticsearch/elasticsearch:9.6.0` | 安装脚本、compose、manage.sh |
| 官方 tarball / SHA512 | 见第 1 节（x86_64 `851,238,622` 字节 / aarch64 `699,175,368` 字节）；官方下载页 `https://www.elastic.co/downloads/elasticsearch` | `install-elasticsearch.sh` |
| 裸机配置 / 堆文件 | `/etc/elasticsearch/elasticsearch.yml`、`/etc/elasticsearch/jvm.options.d/heap.options` | `01-standalone/` |
| 裸机数据 / 日志 | `/var/lib/elasticsearch`、`/var/log/elasticsearch` | `install-elasticsearch.sh` |
| 裸机 systemd 服务 | `/etc/systemd/system/elasticsearch.service`（`elasticsearch` 用户） | `01-standalone/` |
| 裸机 HTTP / transport | `9200` / `9300`；`network.host: 0.0.0.0` | `elasticsearch.yml` |
| 单机 Docker 容器/网络/卷 | `elasticsearch` / `es-net` / `es-data`；端口 `9200:9200` | `02-docker/docker-compose.yml` |
| Compose 项目名 | `es-single`（02-docker）/ `es-cluster`（03-cluster） | 各自 `docker-compose.yml` 顶层 `name:` |
| 集群节点 / 宿主机端口 | es1 `9200`、es2 `9202`、es3 `9204`（容器内 9200） | `03-cluster/docker-compose.yml` |
| 集群网络 / 卷 | `es-cluster-net`；`es1-data`~`es3-data` | `03-cluster/docker-compose.yml` |
| 集群 transport | 容器内 `9300`（不映射宿主机）；裸机二进制每台 `9300`（仅节点互信） | `03-cluster/docker-compose.yml` / `04-cluster-binary/` |
| 裸机二进制集群 | 每台 1 节点；`ES_CLUSTER_NODES` 恰好 3 个；`/opt/elasticsearch` + `/etc/elasticsearch` + `/var/lib/elasticsearch` | `04-cluster-binary/install-es-node.sh` |
| 安全/离线开关 | 裸机单机默认 secure（TLS+强口令，`security.env` 记录模式）；Docker/集群演练默认 `xpack.security.enabled=false`；ML/GeoIP 关闭 | `01-standalone` / compose（生产需开启安全） |
| JVM 堆 | `-Xms512m -Xmx512m` | `ES_JAVA_OPTS` / `ES_HEAP_OPTS` / `jvm.options.d/heap.options` |
| 等待超时 | 裸机健康 120s；容器 healthy/集群收敛 240s；verify 索引 green 90s | 各脚本（可用环境变量覆盖） |
| vm.max_map_count / 持久化 | `262144` / `/etc/sysctl.d/99-elasticsearch.conf` | 安装、部署与 manage 脚本 |

## 17. 更多文档

- 裸机单机：[`01-standalone/README.md`](01-standalone/README.md)
- Docker 单机：[`02-docker/README.md`](02-docker/README.md)
- 3 节点集群：[`03-cluster/README.md`](03-cluster/README.md)
- 裸机二进制 3 节点集群：[`04-cluster-binary/README.md`](04-cluster-binary/README.md)
- 测试报告（Kafka + ES + Kibana 联调）：[`../docs/kafka-es-kibana-test-report.md`](../docs/kafka-es-kibana-test-report.md)
