# Elasticsearch 9.6.0 裸机二进制 3 节点集群（04-cluster-binary）

本目录提供 Elasticsearch 9.6.0 的**多机裸机二进制集群方案**：三台独立机器/虚机，每台通过本地安装包部署 1 个节点，安装到 `/opt/elasticsearch`（官方 tarball 已内置 JDK，无需额外安装 Java），配置位于 `/etc/elasticsearch`，由 systemd 服务 `elasticsearch` 托管；三节点组成一个 `master,data,ingest` 集群，容忍 1 个节点故障。

- 与 `03-cluster/` 的区别：`03-cluster` 是单机 3 容器 Docker Compose 演示形态；本目录是**三台机器、每台 1 个 systemd 服务**的真实多机二进制形态；
- 三节点使用相同端口：HTTP `9200/tcp`、Transport `9300/tcp`（无需错开端口）；
- 默认内网演练关闭 `xpack.security`、enrollment、ML 与 GeoIP 在线下载；**生产环境必须开启认证/TLS/强口令并限制来源**。

## 1. 架构

```text
        ┌────────────────────── 3 台机器（每台 1 个 Elasticsearch 节点，systemd 托管）──────────────────────┐
        │                                                                                              │
        │   es1（node.name=es1）          es2（node.name=es2）          es3（node.name=es3）            │
        │   ┌──────────────────┐        ┌──────────────────┐        ┌──────────────────┐                │
        │   │ systemd:         │        │ systemd:         │        │ systemd:         │                │
        │   │  elasticsearch   │        │  elasticsearch   │        │  elasticsearch   │                │
        │   │ ES 9.6.0         │◀──────▶│ ES 9.6.0         │◀──────▶│ ES 9.6.0         │                │
        │   │ HTTP      :9200  │  9300  │ HTTP      :9200  │  9300  │ HTTP      :9200  │                │
        │   │ Transport :9300  │ 集群   │ Transport :9300  │ 集群   │ Transport :9300  │                │
        │   │ master,data,     │ 发现   │ master,data,     │ 发现   │ master,data,     │                │
        │   │ ingest           │        │ ingest           │        │ ingest           │                │
        │   │ /var/lib/es/...  │        │ /var/lib/es/...  │        │ /var/lib/es/...  │                │
        │   └──────────────────┘        └──────────────────┘        └──────────────────┘                │
        │        ▲                             ▲                             ▲                         │
        │        └──── 应用/运维：http://IP1:9200, IP2:9200, IP3:9200（任一节点可读写）──────────────────┘
        └──────────────────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- `node.roles: [master, data, ingest]`，三节点均为候选 master；`discovery.seed_hosts` 为三节点 `IP:9300`，`cluster.initial_master_nodes` 为 `es1/es2/es3`；
- `network.host: 0.0.0.0` 监听全部网卡，`network.publish_host` 为本机节点 IP，保证跨机 transport 互连；
- 默认 3 节点、测试索引 3 主分片 + 1 副本可全部 `STARTED`（共 6 个分片）；单节点故障时副本可自动提升；
- 每台机器必须满足 `vm.max_map_count >= 262144`（安装脚本自动 sysctl 持久化）；
- 首次引导后，**不要**在已有数据的集群中随意修改 `cluster.initial_master_nodes` / `cluster.name`。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-es-node.sh` | 单节点安装脚本：节点解析/本机识别 → OS 与依赖检查 → `vm.max_map_count` → 定位/下载 tarball 并 SHA512 校验 → 解压安装 `/opt/elasticsearch` → 生成 `/etc/elasticsearch/elasticsearch.yml`、堆配置、keystore → 写 `cluster.env` → 安装 systemd 服务并启动 → 等待本机 HTTP 就绪 |
| `elasticsearch.yml` | 集群节点配置模板（`__CLUSTER_NAME__`/`__NODE_NAME__`/`__NODE_IP__`/`__HTTP_PORT__`/`__TRANSPORT_PORT__`/`__SEED_HOSTS__`/`__INITIAL_MASTERS__`/`__DATA_DIR__`/`__LOG_DIR__` 占位符） |
| `elasticsearch.service` | systemd 单元模板（`User=elasticsearch`、`ES_PATH_CONF=/etc/elasticsearch`、`SuccessExitStatus=143`、`LimitNOFILE=65535`） |
| `verify.sh` | 集群验证脚本：三节点 HTTP 可达、`_cluster/health` 3 节点 green/yellow、`_cat/nodes` 包含三节点、3 主 1 副索引 6 分片 `STARTED`、跨节点写入/读取一致并清理测试索引 |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/status/start/stop/restart/verify/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通：HTTP `9200/tcp`（应用/运维网段）、Transport `9300/tcp`（仅节点内网互通）；
3. 三台机器都放置本目录（或整个仓库），并保证 `install-es-node.sh`、`elasticsearch.yml`、`elasticsearch.service` 位于同一目录；
4. 确定三台机器可达 IP，例如 `192.168.10.21/22/23`，准备一致的节点列表字符串（三台必须相同）：
   ```bash
   ES_CLUSTER_NODES="es1=192.168.10.21,es2=192.168.10.22,es3=192.168.10.23"
   ```
5. 内存建议：每台至少 2GB 可用内存；默认堆 `-Xms512m -Xmx512m`，生产按机器内存调整（不超过物理内存 50%，且不超过 31GB 压缩指针上限）；
6. 离线环境：准备对应架构安装包 `elasticsearch-9.6.0-linux-x86_64.tar.gz` 或 `elasticsearch-9.6.0-linux-aarch64.tar.gz`，放到 `/usr/local/src/` 或本目录（或 `ES_TARBALL=/path/...` 指定）；官方下载页：`https://www.elastic.co/downloads/elasticsearch`（选择 Linux x86_64 / aarch64）。

| 离线文件 | 下载地址 | 说明 |
| --- | --- | --- |
| `elasticsearch-9.6.0-linux-x86_64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz` | 内置 JDK；`851,238,622` 字节；脚本内置 x86_64 SHA512 强校验 |
| `elasticsearch-9.6.0-linux-aarch64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-aarch64.tar.gz` | 内置 JDK（ARM64）；`699,175,368` 字节；脚本内置 aarch64 SHA512 强校验 |

## 4. 三台部署

### 4.1 直接执行安装脚本

在三台机器上分别执行（`ES_CLUSTER_NODES` 三台完全一致，脚本按本机 IP 自动识别 `es1/es2/es3`）：

```bash
cd elasticsearch/04-cluster-binary
sudo ES_CLUSTER_NODES="es1=192.168.10.21,es2=192.168.10.22,es3=192.168.10.23" \
     bash install-es-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo ES_CLUSTER_NODES="es1=192.168.10.21,es2=192.168.10.22,es3=192.168.10.23" \
     ES_NODE_NAME=es1 \
     bash install-es-node.sh
```

### 4.2 通过统一入口（等价）

```bash
sudo ES_CLUSTER_NODES="es1=192.168.10.21,es2=192.168.10.22,es3=192.168.10.23" \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、节点列表（恰好 3 个 `name=IPv4`，名称/IP 不重复）并按本机 IP 匹配节点；
2. 识别操作系统/检查基础工具，设置并持久化 `vm.max_map_count=262144`；
3. 定位本地安装包（`ES_TARBALL`/`ELASTICSEARCH_TARBALL` → 脚本同目录 → `/usr/local/src/`），否则按官方地址下载；做 tar 完整性检查与 SHA512 校验；
4. 停止已有 `elasticsearch` 服务，检查 9200/9300 端口未被占用；
5. 创建 `elasticsearch` 系统用户与数据/日志目录（保留已有数据），解压安装到 `/opt/elasticsearch`；
6. 复制默认 config 到 `/etc/elasticsearch`（备份旧 `elasticsearch.yml`），按模板生成 `elasticsearch.yml` 与 `jvm.options.d/heap.options`，预创建 keystore；
7. 写 `/etc/elasticsearch/cluster.env`（节点列表、本机节点名/IP、端口、版本，供 `verify.sh`/`manage-local.sh` 复用）；
8. 安装 `/etc/systemd/system/elasticsearch.service`，`daemon-reload`、`enable`、`restart`，等待 `http://127.0.0.1:9200/` 就绪（默认最多 120 秒）；
9. 可选 `WAIT_CLUSTER_TIMEOUT=120` 等待本机检测到 3 节点集群收敛。

三台都安装完成后，在**任意一台**执行验证：

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

> 说明：三台可以顺序执行；首台启动时其余节点尚未加入，集群为 red/yellow 属正常现象，三台全部完成后 `verify.sh` 会等待 3 节点 green/yellow 并完成分片与跨节点读写校验。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ES_CLUSTER_NODES` | 无（必填，或复用 `/etc/elasticsearch/cluster.env`） | `es1=IP1,es2=IP2,es3=IP3`，恰好 3 个节点，三台一致 |
| `ES_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `ES_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `ES_CLUSTER_NAME` | `middleware-es-cluster` | 集群名，三台必须一致 |
| `ES_VER` | `9.6.0` | 目标版本（接受 `9.6.0` 或 `v9.6.0`） |
| `ES_TARBALL` / `ELASTICSEARCH_TARBALL` | 空 | 指定本地安装包路径（最高优先级） |
| `ELASTICSEARCH_DOWNLOAD_URL` | 官方地址 | 覆盖下载地址（内网镜像） |
| `ELASTICSEARCH_SHA512` | 9.6.0 x86_64/aarch64 内置值 | 覆盖安装包 SHA512 |
| `ELASTICSEARCH_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 SHA512 校验（仍做 tar 完整性检查） |
| `ES_HEAP_OPTS` | `-Xms512m -Xmx512m` | JVM 堆参数，写入 `jvm.options.d/heap.options` |
| `ES_HTTP_PORT` | `9200` | HTTP 端口（三台一致） |
| `ES_TRANSPORT_PORT` | `9300` | 节点间 Transport 端口（三台一致） |
| `ES_DATA_DIR` | `/var/lib/elasticsearch` | 数据目录（保留已有数据） |
| `ES_LOG_DIR` | `/var/log/elasticsearch` | 日志目录 |
| `WAIT_TIMEOUT` | `120` | 等待本机 HTTP 就绪超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 等待集群 3 节点收敛超时（秒）；`0` 不等待 |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/elasticsearch` | Elasticsearch 9.6.0 安装目录（含内置 JDK，属主 root:root） |
| `/etc/elasticsearch/elasticsearch.yml` | 集群节点配置（0640 root:elasticsearch），包含节点名、发现种子、初始 master、数据/日志目录等 |
| `/etc/elasticsearch/jvm.options.d/heap.options` | 堆内存配置 |
| `/etc/elasticsearch/cluster.env` | 本节点集群元数据：`ES_CLUSTER_NODES`、`ES_NODE_NAME`、`ES_NODE_IP`、`ES_HTTP_PORT`、`ES_TRANSPORT_PORT`、`ES_VER`（0640 root:elasticsearch） |
| `/var/lib/elasticsearch` | 数据目录（0750 elasticsearch:elasticsearch） |
| `/var/log/elasticsearch` | 日志目录（0750 elasticsearch:elasticsearch） |
| `/etc/systemd/system/elasticsearch.service` | systemd 单元（`User=elasticsearch`、`ES_PATH_CONF=/etc/elasticsearch`、`SuccessExitStatus=143`） |
| `/etc/sysctl.d/99-elasticsearch.conf` | `vm.max_map_count=262144` 持久化配置 |

## 7. 验证与日常运维

验证脚本检查项：

1. 依次访问三节点 `http://IP:9200/`，确认进程存活且 HTTP 可达；
2. 轮询 `_cluster/health`，等待 `number_of_nodes=3` 且 `status` 为 `green` 或 `yellow`；
3. 查询 `_cat/nodes?h=name`，确认恰好包含 `es1/es2/es3` 三节点；
4. 创建测试索引 `es-cluster-verify-<时间戳>-<pid>`（3 主分片、1 副本），等待 `green` 且 `6` 个分片 `STARTED`；
5. 通过 `es1` 写入文档，从 `es2`、`es3` 读取并比对内容；
6. 删除测试索引（`trap` 失败时也会尽力清理）。

统一运维入口（本机节点）：

```bash
./manage.sh cluster-binary status          # systemd 状态 + 本机根端点 + 集群 health
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary verify          # 集群级验证
./manage.sh cluster-binary upgrade 9.6.0   # 打印逐节点滚动升级步骤
```

手动常用命令：

```bash
curl -fsS http://127.0.0.1:9200/ | head
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v&h=name,ip,node.role,master,heap.percent,disk.used_percent'
curl -fsS 'http://127.0.0.1:9200/_cat/shards?v'
journalctl -u elasticsearch -n 100 --no-pager
```

> 修改过 `ES_HTTP_PORT` 后执行 `verify.sh` 请通过环境变量传入相同端口：`ES_HTTP_PORT=9200 bash verify.sh`。

## 8. 安全与注意事项

- **认证/TLS**：当前模板 `xpack.security.enabled: false` 仅用于隔离内网演练；生产必须开启安全功能（配置 TLS、内置/外部用户认证、强口令）并限制 9200/9300 来源；
- **端口**：9200 仅应用/运维网段，9300 仅三节点内网互通，**不要暴露公网**；
- **密码与密钥**：不要把真实口令写入脚本或仓库；`/etc/elasticsearch` 权限保持 `root:elasticsearch 0750/0640`；
- **内存与内核**：确保 `vm.max_map_count >= 262144`、文件句柄限制充足；堆内存不超过物理内存 50%，建议 `Xms == Xmx`；
- **数据安全**：升级/重装前备份 `/var/lib/elasticsearch` 与 `/etc/elasticsearch`；不要随意清空数据目录或修改 `cluster.initial_master_nodes`；
- **离线环境**：提前准备对应架构 tarball 并核对 SHA512，避免生产机直接访问外网。