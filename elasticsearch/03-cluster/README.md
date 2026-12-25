# Elasticsearch 9.6.0 3 节点集群（03-cluster）

本目录提供可直接执行的 Elasticsearch 9.6.0 集群方案：**单机多容器演示形态**（`es1` / `es2` / `es3`，每节点一个容器 + 独立数据卷），以及可落地到生产的**多机（每台一节点）改法**。三节点默认关闭 security / enrollment / ML / GeoIP 在线下载，仅用于内网演练/测试环境。

## 1. 架构

```text
                 ┌──────────────────── 宿主机（单机演示，Docker Compose V2）────────────────────┐
                 │                                                                              │
  客户端 ────────┼──▶ 127.0.0.1:9200(es1) / :9202(es2) / :9204(es3)     均映射容器 HTTP 9200       │
                 │                                                                              │
                 │   docker network: es-cluster-net（bridge，服务名/Hostname es1/es2/es3 互解）   │
                 │                                                                              │
                 │   ┌─────────────┐     ┌─────────────┐     ┌─────────────┐                    │
                 │   │ es1         │     │ es2         │     │ es3         │                    │
                 │   │ node.name   │     │ node.name   │     │ node.name   │                    │
                 │   │ cluster:    │     │ cluster:    │     │ cluster:    │                    │
                 │   │  es-cluster │◀───▶│  es-cluster │◀───▶│  es-cluster │                    │
                 │   │ HTTP 9200   │     │ HTTP 9200   │     │ HTTP 9200   │                    │
                 │   │ transport   │     │ transport   │     │ transport   │                    │
                 │   │  9300       │     │  9300       │     │  9300       │                    │
                 │   └──────┬──────┘     └──────┬──────┘     └──────┬──────┘                    │
                 │          │                   │                   │                           │
                 │    es1-data            es2-data            es3-data   （各 1 个独立卷）         │
                 │          └───────────────────┼───────────────────┘                           │
                 │        discovery.seed_hosts="es1,es2,es3"                                    │
                 │        cluster.initial_master_nodes="es1,es2,es3"                            │
                 └──────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- `cluster.name: es-cluster`，`node.name: es1` / `es2` / `es3`；
- `discovery.seed_hosts: "es1,es2,es3"`（通过 Docker DNS 解析，默认 transport 9300）；
- `cluster.initial_master_nodes: "es1,es2,es3"`（首次引导集群的候选 master 节点，三节点保持一致）；
- `network.host: 0.0.0.0`；
- 关闭安全/在线功能：`xpack.security.enabled: "false"`、`xpack.security.enrollment.enabled: "false"`、`xpack.ml.enabled: "false"`、`ingest.geoip.downloader.enabled: "false"`；堆 `ES_JAVA_OPTS: "-Xms512m -Xmx512m"`；
- healthcheck 使用镜像内 `/usr/bin/curl`：`curl -fsS 'http://127.0.0.1:9200/_cluster/health?local=true'`（每节点本地存活探针，不依赖集群选主完成），`interval: 10s`、`timeout: 10s`、`retries: 15`、`start_period: 45s`；
- 三节点中任意 2 个节点构成 master 选举多数派：停 1 个节点仍可重新选主并继续读写（索引副本为 1 时，缺失副本会自动提升，health 通常为 `yellow`）。

## 2. 端口、卷与环境变量

| 节点 | 容器名 / hostname | 容器内 HTTP | 容器内 transport | 宿主机入口 | 数据卷 |
| --- | --- | --- | --- | --- | --- |
| es1 | `es1` | 9200 | 9300（不映射） | **9200** | `es1-data` |
| es2 | `es2` | 9200 | 9300（不映射） | **9202** | `es2-data` |
| es3 | `es3` | 9200 | 9300（不映射） | **9204** | `es3-data` |

- 网络：`es-cluster-net`（显式 `name: es-cluster-net`，bridge；与单机 Docker 的 `es-net` 区分）；
- 宿主机外部入口：`9200` / `9202` / `9204`（分别映射 es1/es2/es3 的 HTTP `9200`）；
- transport `9300` 仅在容器网络内使用（`es1:9300` / `es2:9300` / `es3:9300`），**不映射宿主机**；
- 每个服务在 `docker-compose.yml` 中**单独显式写出 `image`**（`docker.elastic.co/elasticsearch/elasticsearch:9.6.0`），便于 `manage.sh` 逐节点滚动升级修改 tag；公共 `restart`/网络/healthcheck 通过 YAML 锚点 `x-es-common` 复用。

公共环境变量（三节点仅 `node.name` 不同）：

| 变量（带点键名） | 值 | 说明 |
| --- | --- | --- |
| `cluster.name` | `es-cluster` | 集群名（三节点必须一致） |
| `node.name` | `es1` / `es2` / `es3` | 节点名（节点唯一） |
| `discovery.seed_hosts` | `"es1,es2,es3"` | 集群发现种子节点（Docker DNS，默认 9300） |
| `cluster.initial_master_nodes` | `"es1,es2,es3"` | 首次引导候选 master（仅首次集群引导生效） |
| `network.host` | `0.0.0.0` | 监听所有地址 |
| `xpack.security.enabled` | `"false"` | 内网演练关闭安全认证（生产必须开启） |
| `xpack.security.enrollment.enabled` | `"false"` | 关闭自动 enrollment |
| `xpack.ml.enabled` | `"false"` | 3.7GB 内存/离线环境关闭 ML |
| `ingest.geoip.downloader.enabled` | `"false"` | 离线环境禁止 GeoIP 在线下载 |
| `ES_JAVA_OPTS` | `"-Xms512m -Xmx512m"` | JVM 堆 |

## 3. 部署与验证

### 3.1 前置条件

- Docker 服务可用、Docker Compose V2、本地已有镜像 `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`（离线机器先导入，见第 6 节）；
- 宿主机 `vm.max_map_count >= 262144`：`deploy.sh`（以及 `../manage.sh cluster deploy`）会在启动前检查，不足时自动 `sysctl -w vm.max_map_count=262144` 并持久化写入 `/etc/sysctl.d/99-elasticsearch.conf`；权限不足会明确报错并提示 root 处理（手工命令见 `../02-docker/README.md` 第 2 节）。

### 3.2 一键部署

```bash
cd elasticsearch/03-cluster
bash deploy.sh
```

`deploy.sh` 流程：

1. 检查 `docker`、Compose V2、`docker-compose.yml` 与本地镜像（缺失时提示先 `docker load`）；
2. 检查/设置宿主机 `vm.max_map_count >= 262144` 并持久化；
3. `docker compose up -d` 拉起 `es1` / `es2` / `es3`；
4. 依次等待三个容器 `running + healthy`（每个节点最多 `WAIT_TIMEOUT=240` 秒；所有 `docker inspect`/`docker logs` 均带 `timeout` 保护）；
5. 等待集群就绪（最多 `CLUSTER_TIMEOUT=240` 秒）：
   - `http://127.0.0.1:9200/_cluster/health` 可访问且 `status` 非 `red`（`green`/`yellow`）；
   - `number_of_nodes=3`；
   - `_cat/nodes` 包含 `es1` / `es2` / `es3`；
6. 调用 `verify.sh` 完成索引创建、分片状态、跨节点读写与清理；
7. 打印宿主机端口、容器网络/卷、验证命令与清理方式。

也可使用统一入口：

```bash
cd elasticsearch
./manage.sh cluster deploy
./manage.sh cluster status
./manage.sh cluster verify
```

### 3.3 verify.sh 验证内容

```bash
cd elasticsearch/03-cluster
bash verify.sh
```

1. 三个容器均为 `running` 且 `healthy`；
2. `_cat/nodes` 包含 `es1` / `es2` / `es3` 共 3 个节点；
3. `_cluster/health`：`number_of_nodes=3`，`status` 非 `red`；
4. 创建测试索引 `es-verify-<时间戳>`（`number_of_shards: 3`、`number_of_replicas: 1`）；
5. 等待索引 health 为 `green`，且 `_cat/shards` 中 `STARTED` 状态分片数为 `6`（3 主分片 + 3 副本）；
6. 跨节点读写校验：
   - 通过 es1（`127.0.0.1:9200`）`PUT /<index>/_doc/1` 写入文档，从 es3（`127.0.0.1:9204`）读取并核对 `message`/`from` 字段一致；
   - 再通过 es2（`127.0.0.1:9202`）写入文档 2、从 es1（`127.0.0.1:9200`）读取校验；通过 es3（`127.0.0.1:9204`）写入文档 3、从 es2（`127.0.0.1:9202`）读取校验；
7. 删除测试索引；失败时通过 `trap` 尽力删除测试索引（日志简洁，输出 `[INFO]/[OK]/[ERROR]`）。

说明：宿主机有 `curl` 时验证脚本优先通过宿主机映射端口（9200/9202/9204）访问；若宿主机无 `curl`，自动退回 `docker exec <节点> curl http://127.0.0.1:9200`。所有 `curl`/`docker exec` 均用 `timeout` 包裹（25 秒），等待循环对暂时失败重试。

手工验证示例：

```bash
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'
curl -fsS 'http://127.0.0.1:9202/_cat/nodes?v'
curl -fsS 'http://127.0.0.1:9204/_cat/nodes?v'
docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'
```

## 4. 故障演练（停 es1 后剩余 2 节点仍可读写 / 主节点重选 / 恢复）

演示集群 3 节点、测试索引 3 主分片 1 副本。停 1 个节点后：
- 剩余 `es2`、`es3` 仍构成 **2/3 多数派**，可重新选举 master，集群元数据继续可用；
- 若 `es1` 原为 master，会在 `es2`/`es3` 中自动选出新 master；
- 落在停机节点上的分片副本会被提升 / 重新分配（若该节点承载某分片唯一副本，则对应副本变为 unassigned，集群 health 变为 `yellow`，但主分片仍可读写；等待数秒让状态收敛）；
- 当 `es1` 停机后，宿主机端口 `9200` 不可用，需通过 `es2`（`127.0.0.1:9202`）或 `es3`（`127.0.0.1:9204`）访问集群。

演练命令：

```bash
cd elasticsearch/03-cluster

# 1) 演练前准备：在 es1 创建 3 主分片 1 副本索引，等待 green 并确认 6 分片 STARTED
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":3,"number_of_replicas":1}}' \
  http://127.0.0.1:9200/fault-drill
curl -fsS 'http://127.0.0.1:9200/_cluster/health/fault-drill?wait_for_status=green&timeout=30s&pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/shards/fault-drill?v'

# 2) 记录当前 master，然后停止 es1（等价于：cd elasticsearch && ./manage.sh cluster node-stop es1）
curl -fsS 'http://127.0.0.1:9200/_cat/master?v'
docker stop -t 60 es1

# 3) 等待集群感知 es1 下线并重选 master；通过剩余 es2/es3 端口观察（health 通常为 yellow，number_of_nodes=2）
curl -fsS 'http://127.0.0.1:9202/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9204/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9202/_cat/nodes?v'
curl -fsS 'http://127.0.0.1:9202/_cat/master?v'

# 4) 通过剩余节点写入（es2:9202）并从 es3:9204 读取校验
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"fault-drill-es1-down"}' \
  'http://127.0.0.1:9202/fault-drill/_doc/1?refresh=true'
curl -fsS 'http://127.0.0.1:9204/fault-drill/_doc/1'
# 也可再写一条并读取
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"fault-drill-second-doc"}' \
  'http://127.0.0.1:9204/fault-drill/_doc/2?refresh=true'
curl -fsS 'http://127.0.0.1:9202/fault-drill/_doc/2'

# 5) 恢复 es1（等价于：cd elasticsearch && ./manage.sh cluster node-start es1）
docker start es1
# 等待 es1 healthy（start_period 45s，启动约 26s）
until [ "$(docker inspect -f '{{.State.Health.Status}}' es1 2>/dev/null || echo starting)" = "healthy" ]; do sleep 2; done
# 等待集群恢复 3 节点且 health 回到 green
curl -fsS 'http://127.0.0.1:9200/_cluster/health?wait_for_status=green&timeout=120s&pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'
bash verify.sh

# 6) 清理演练索引
curl -fsS -X DELETE http://127.0.0.1:9200/fault-drill
```

说明与预期：

- 停节点后 `verify.sh` 与 `manage.sh cluster status` 因要求“三节点全部 healthy”会判定异常，属预期行为；演练期间请用剩余节点端口手工验证读写；
- 立即写入若遇 `primary shard is not active` / `master_not_discovered_exception` 等暂时性错误，说明集群正在重选 master 或提升副本，等待 5-30 秒后重试即可；
- 恢复 `es1` 后，未分配副本会自动回到节点并恢复到 `green`（3 主 3 副共 6 分片 `STARTED`）；
- 恢复节点：`./manage.sh cluster node-start es1` 会等待 `es1` healthy 且集群恢复 3 节点（内部查询失败会自动重试）。

## 5. 多机生产部署改法（每台一节点）

单机多容器形态仅用于演示；生产建议 3 台独立主机各跑一个节点，例如 `192.168.40.21`（es1）、`192.168.40.22`（es2）、`192.168.40.23`（es3）：

1. **每台主机只部署一个节点**：在每台主机复制 `docker-compose.yml` 并只保留对应服务（或每台单独一个 compose 文件），保留 `node.name=es1/2/3`、各自独立数据卷/数据目录与本机端口映射；
2. **`discovery.seed_hosts` 改为真实 IP（transport 9300）**，三台完全一致：
   ```yaml
   environment:
     cluster.name: es-cluster
     node.name: es1                         # 三台分别为 es1 / es2 / es3
     discovery.seed_hosts: "192.168.40.21:9300,192.168.40.22:9300,192.168.40.23:9300"
     cluster.initial_master_nodes: "es1,es2,es3"   # 仅首次引导集群时使用，三台一致
     network.host: 0.0.0.0
     network.publish_host: "192.168.40.21"  # 本机内网 IP：跨主机通告地址，不能填 0.0.0.0/容器 IP
     http.port: 9200
     transport.port: 9300
     xpack.security.enabled: "false"        # 生产必须改为 true 并配置 TLS/强口令
     xpack.security.enrollment.enabled: "false"
     xpack.ml.enabled: "false"
     ingest.geoip.downloader.enabled: "false"
     ES_JAVA_OPTS: "-Xms512m -Xmx512m"
   ```
   端口映射需同时发布 HTTP 与 transport：
   ```yaml
   ports:
     - "9200:9200"
     - "9300:9300"
   ```
   > 跨主机部署的关键点：容器默认会把**容器内网 IP**作为 `network.publish_host` 通告给其他节点/客户端，其他主机无法访问该容器 IP。请为每台设置本机内网 IP 的 `network.publish_host`（并发布 9200/9300），或改用 `network_mode: host` 让 ES 直接使用宿主机网络栈。`discovery.seed_hosts` 使用主机 IP:9300，不再依赖 Docker DNS 的 `esN` 主机名。
3. **每节点独立数据**：每台主机本地磁盘持久化数据卷（如 `es1-data` 挂 `/usr/share/elasticsearch/data`，或直接 bind mount 宿主机目录并确保属主 `1000:0`）；不要跨主机共享数据目录；
4. **端口与防火墙**：
   - `9200/tcp`：仅对应用/客户端网段（或运维跳板）开放；
   - `9300/tcp`：**仅集群三节点内网 IP 互信放通**（节点发现/数据复制/集群状态），严禁暴露公网或业务网段；
   - 示例（三节点网段 `192.168.40.0/24`，客户端网段 `192.168.10.0/24`）：
     ```bash
     # 每台主机（firewalld）
     firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.40.0/24" port port="9300" protocol="tcp" accept'
     firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9200" protocol="tcp" accept'
     firewall-cmd --reload
     ```
5. **三节点参数一致**：`cluster.name`、`cluster.initial_master_nodes`、`discovery.seed_hosts`、副本策略保持一致；`node.name` 必须唯一；`cluster.initial_master_nodes` 只用于首次空数据集群引导，集群形成后可按官方建议移除（保留也不会破坏已有数据，但避免在已有数据节点上随意修改）；
6. **每台主机都要设置 `vm.max_map_count=262144`** 并持久化；每台加载同一镜像（离线用 `docker load`）；数据卷首次启动前确保权限正确；
7. **安全**：生产不要使用默认 `xpack.security.enabled: "false"`；必须开启 Elasticsearch security（TLS + 强口令 + RBAC），`9300` 仅节点互信，`9200` 仅可信客户端，禁止公网暴露（详见第 9 节）。

## 6. 离线部署

有网机器：

```bash
docker pull docker.elastic.co/elasticsearch/elasticsearch:9.6.0
docker save -o elasticsearch-9.6.0.tar docker.elastic.co/elasticsearch/elasticsearch:9.6.0
```

目标机器（演示单机三节点：只需加载一次镜像；多机生产：每台主机都加载）：

```bash
docker load -i elasticsearch-9.6.0.tar
docker images | grep 'elasticsearch/elasticsearch'
cd elasticsearch/03-cluster
bash deploy.sh
```

`docker-compose.yml` 每个服务均显式固定 `image: docker.elastic.co/elasticsearch/elasticsearch:9.6.0`，不使用 `latest`；`deploy.sh` 在镜像缺失时会提示先执行 `docker load -i elasticsearch-9.6.0.tar`。离线环境已通过配置关闭 GeoIP 在线下载与 ML，避免启动时外网访问。

## 7. 数据清理

- **演示集群全部清理**（删除三个容器、网络 `es-cluster-net`、三个数据卷 `es1-data`/`es2-data`/`es3-data`，数据不可恢复）：

  ```bash
  cd elasticsearch/03-cluster
  bash stop-all.sh
  ```

- 仅停止保留数据：`docker compose down`（不带 `-v`）或 `../manage.sh cluster stop`（`compose stop`，容器与卷保留）；
- 重置单个节点数据（谨慎）：先停该节点，删除对应卷（如 `docker volume rm es1-data`）再重新启动；单节点数据丢失后可从其余节点副本恢复，但若同时丢失多数派副本会导致数据不可用；
- 多机生产环境：在每台主机执行 `docker compose down`（保留卷）或确认备份后 `docker compose down -v`；
- 清理后重新 `bash deploy.sh` 会重新引导新的 3 节点集群（`cluster.initial_master_nodes` 在空数据目录上重新生效）。

## 8. 常见问题

- **集群只有 2 个节点还能用吗**：可以；3 节点多数派为 2，停 1 个仍可重新选主并读写（health 通常 `yellow`）；停 2 个只剩 1 个节点失去多数派（不可写/集群元数据冻结），需恢复节点。
- **health 为 yellow 是否异常**：单副本索引在 3 节点集群应达到 green（6 分片 STARTED）；若 `yellow`，通常是有副本未分配（节点刚加入/刚恢复/磁盘水位限制），可查看 `_cat/shards/<index>?v` 与 `_cat/allocation?v`。
- **启用了 `cluster.initial_master_nodes` 后重启会不会重新选主**：已有集群数据（数据卷中已有集群元数据）时该设置不会重新引导新集群；仅在全新空数据目录首次启动时生效。
- **容器一直 starting / unhealthy**：`docker logs --tail 100 es1`；首次启动 JVM + 集群引导约 26-40 秒；检查 `vm.max_map_count`、`9200/9202/9204` 端口占用、三节点网络 `es-cluster-net`。
- **某个节点无法加入集群**：确认三节点在同一自定义网络 `es-cluster-net`、`discovery.seed_hosts` 一致、`cluster.name` 一致、节点名唯一、数据卷未被其他集群初始化过（空数据卷重新 `docker compose down -v` 前确认数据可丢弃）。
- **与 02-docker / 裸机单机同机**：本集群 `es1` 占用宿主机 `9200`，与单机 `9200` 冲突，不要同时启动；`es2/es3` 使用 `9202/9204`，网络 `es-cluster-net` 与 `es-net` 已区分。
- **宿主机无法访问 9300**：transport 9300 设计上不映射宿主机，仅在容器网络内通信；多机生产请按第 5 节发布 9300 并限制来源为节点网段。
- **离线环境下启动慢或报 GeoIP 相关日志**：已设置 `ingest.geoip.downloader.enabled: "false"`；如看到相关提示可忽略，确认 `xpack.ml.enabled: "false"` 与安全功能关闭是否按预期生效。

## 9. 安全说明（红线）

- **默认关闭安全认证（仅内网演练）**：`xpack.security.enabled: "false"`、`xpack.security.enrollment.enabled: "false"`，**无认证、无 TLS、无默认账号口令**；任何能访问 `9200/9202/9204` 的客户端都可以读写/删除索引、修改集群设置；
- **严禁暴露到公网/不可信网络**：`9200/9202/9204`（多机 `9200`）仅对可信客户端网段开放；`9300` 仅集群节点内网互信（多机生产也不得暴露给业务网段/公网）；
- **生产必须开启 Elasticsearch security**：
  - `xpack.security.enabled: "true"`（9.6 默认开启），按官方文档启用 TLS/HTTPS（HTTP 与 transport 均需证书，如使用 CA 签发），设置强口令用户与最小权限角色（RBAC）；
  - 证书/密钥/口令通过 Docker secrets、受控 `.env` 或外部密钥管理注入，不写入仓库/明文 compose；
  - 限制 `9200` 来源网段；`9300` 仅三节点内网互通；如前端经 Kibana 访问，Kibana 与 ES 之间同样需要 TLS/认证配置；
- 内网演练关闭 `xpack.ml.enabled` 与 GeoIP 在线下载属于测试机资源/离线适配，生产按需开启并评估安全与资源影响。
