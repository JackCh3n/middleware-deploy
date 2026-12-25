# Elasticsearch 9.6.0 Docker 单机形态（02-docker）

本目录用 Compose V2 部署单节点 Elasticsearch 9.6.0：固定镜像 `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`、容器名/主机名 `elasticsearch`、网络 `es-net`（显式 `name: es-net`）、数据卷 `es-data`（显式 `name: es-data`），仅映射宿主机 `9200`。

## 1. 镜像、事实与端口

- 镜像：`docker.elastic.co/elasticsearch/elasticsearch:9.6.0`（固定 tag，禁止 `latest`）
  - 已实测可启动；基于 CentOS/Rocky 类系统，Entrypoint 为 `/bin/tini -- /usr/local/bin/docker-entrypoint.sh`，Cmd 为 `eswrapper`，User 为 `1000:0`，暴露 `9200`/`9300`，镜像内含 `/usr/bin/curl`；
  - 配置可直接使用**带点环境变量**（如 `discovery.type: single-node`、`xpack.security.enabled: "false"`），由官方入口脚本转换为 `elasticsearch.yml` 配置；
  - 实测启动到 healthy 约 26 秒（healthcheck `start_period=45s`，`interval=10s`，`retries=15`）。
- 默认参数：
  - `discovery.type: single-node`（单机发现模式）；
  - `xpack.security.enabled: "false"`、`xpack.security.enrollment.enabled: "false"`（内网演练关闭认证）；
  - `xpack.ml.enabled: "false"`、`ingest.geoip.downloader.enabled: "false"`（3.7GB 内存、离线环境必需）；
  - `ES_JAVA_OPTS: "-Xms512m -Xmx512m"`。

| 端口/资源 | 位置 | 用途 |
| --- | --- | --- |
| `9200` | 宿主机 → 容器 `9200`（`ports: "9200:9200"`） | HTTP API 入口 |
| `9300` | 容器内，**不映射宿主机** | transport 端口（单机不使用集群通信） |
| 网络 `es-net` | 显式 `name: es-net`，`driver: bridge` | 供 Kibana 等容器以 external 方式接入 |
| 数据卷 `es-data` | 显式 `name: es-data` → `/usr/share/elasticsearch/data` | 索引数据持久化 |
| Compose 项目名 `es-single` | 顶层 `name: es-single` | 与 Kibana（`name: kibana`）等项目隔离，避免同名 `02-docker` 目录导致 orphan 警告 |
| 容器名/主机名 `elasticsearch` | `container_name: elasticsearch`、`hostname: elasticsearch` | 同网络内容器可通过 `elasticsearch:9200` 访问 |

healthcheck（compose 内）：

```yaml
test: ["CMD-SHELL", "curl -fsS 'http://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=5s' >/dev/null 2>&1 || exit 1"]
interval: 10s
timeout: 10s
retries: 15
start_period: 45s
```

## 2. 前置条件：vm.max_map_count 必须设置

Elasticsearch 要求宿主机 `vm.max_map_count >= 262144`（默认常见为 65530，过低会导致启动异常/bootstrapping 失败）。**Docker 容器与宿主机共享内核参数**，必须先在宿主机检查并设置：

```bash
sysctl -n vm.max_map_count
# 小于 262144 时（需 root）
sudo sysctl -w vm.max_map_count=262144
echo 'vm.max_map_count=262144' | sudo tee /etc/sysctl.d/99-elasticsearch.conf
sudo sysctl --system
```

- 使用 `../manage.sh docker deploy`、`../manage.sh docker start|restart`、`../manage.sh docker upgrade` 时，脚本会自动检查并设置该参数，并持久化写入 `/etc/sysctl.d/99-elasticsearch.conf`；
- 若当前用户无权限（非 root 且未授权写 sysctl），脚本会明确报错并提示用 root 处理；
- 若直接使用 `docker compose up -d`，请自行确认上述值已生效。

## 3. 启动与停止

前置：Docker 服务运行中、Docker Compose V2（`docker compose`）可用、本地已有镜像 `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`（联网机器会自动拉取，离线机器先导入，见第 6 节）。

```bash
cd elasticsearch/02-docker
docker compose up -d
docker compose ps          # 约 26 秒后 STATUS 应为 Up (healthy)
docker compose logs -f elasticsearch
```

或使用统一入口（自动处理 vm.max_map_count、等待 healthy 并打印版本）：

```bash
cd elasticsearch
./manage.sh docker deploy
./manage.sh docker status
./manage.sh docker verify
```

停止与清理：

```bash
cd elasticsearch/02-docker
docker compose stop        # 仅停止容器（保留容器与数据卷）
docker compose start       # 再次启动
docker compose restart     # 重启
docker compose down        # 删除容器与网络，保留数据卷 es-data
docker compose down -v     # 连数据卷 es-data 一起删除（数据清空，谨慎）
```

`../manage.sh docker start|stop|restart` 等价于 compose 对应动作；`start`/`restart` 后会等待容器 healthy 并自动检查 `vm.max_map_count`。

## 4. 验证（curl / health / 索引读写）

```bash
# 容器状态与健康
docker compose ps
docker inspect -f '{{.State.Health.Status}}' elasticsearch    # 应为 healthy

# 版本与健康（默认无认证，可直接 curl）
curl -fsS http://127.0.0.1:9200/
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'
curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'

# 索引创建 -> 写入 -> 读取 -> 删除
INDEX="es-verify-$(date +%Y%m%d%H%M%S)"
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' \
  "http://127.0.0.1:9200/${INDEX}"
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"hello-elasticsearch-9.6.0"}' \
  "http://127.0.0.1:9200/${INDEX}/_doc/1?refresh=true"
curl -fsS "http://127.0.0.1:9200/${INDEX}/_doc/1"
curl -fsS -X DELETE "http://127.0.0.1:9200/${INDEX}"
```

也可在容器内验证（镜像内含 curl）：

```bash
docker exec elasticsearch curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
docker exec elasticsearch curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'
```

说明：

- **无认证说明**：当前 `xpack.security.enabled: "false"`，HTTP 9200 无用户名/口令、无 TLS，任何能访问 `9200` 的客户端均可读写/管理索引；`curl` 不需要 `-u` 或证书；
- 容器 healthcheck 通过后，health 端点通常已可用；若刚启动瞬间报连接失败，等待数秒重试即可；
- 若宿主机配置了 HTTP 代理，访问本机地址请加 `--noproxy '*'`（本方案脚本已加）。

## 5. 与 Kibana 共用 es-net

本方案已将网络显式命名为 `es-net`（`networks.es-net.name: es-net`），并把容器名/主机名固定为 `elasticsearch`。Kibana 容器接入同一网络后即可通过 `http://elasticsearch:9200` 访问 ES，**无需暴露 ES 到公网，也不依赖宿主机 9200**：

```yaml
# Kibana 方案 compose 示例（仅说明接入方式，实际以 Kibana 方案为准）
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
    external: true        # 复用本方案创建的 es-net（不得删除/改名）
    name: es-net
```

要点：

- `es-net` 必须保持显式 `name: es-net`，Kibana 才能以 `external: true` 接入；执行 `docker compose down` 不会删除网络（本方案网络由 compose 管理），但不要手工 `docker network rm es-net` 当 Kibana 仍在运行；
- 容器名/主机名必须是 `elasticsearch`，Kibana 的 `ELASTICSEARCH_HOSTS` 填 `http://elasticsearch:9200`；
- 若 Kibana 与 ES 都需要无认证联调，Kibana 侧也需保持 security 关闭配置（与本方案内网演练一致）；生产请同时启用 ES 与 Kibana 的安全配置；
- 注意：`03-cluster` 使用独立网络 `es-cluster-net`，不共享 `es-net`。

## 6. 离线导入（无外网机器）

有网机器：

```bash
docker pull docker.elastic.co/elasticsearch/elasticsearch:9.6.0
docker save -o elasticsearch-9.6.0.tar docker.elastic.co/elasticsearch/elasticsearch:9.6.0
```

把 `elasticsearch-9.6.0.tar` 拷贝到目标机器后：

```bash
docker load -i elasticsearch-9.6.0.tar
docker images | grep 'elasticsearch/elasticsearch'   # 应存在 9.6.0
cd elasticsearch/02-docker
docker compose up -d
```

`docker-compose.yml` 使用固定 tag `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`，禁止使用 `latest`；离线导入后 `docker compose up -d` 直接使用本地镜像，不访问外网。

离线升级同理：有网机器 `docker pull ...:<新版本> && docker save -o elasticsearch-<新版本>.tar ...`，离线机 `docker load -i elasticsearch-<新版本>.tar` 后执行 `../manage.sh docker upgrade <新版本>`（详见 `../README.md` 升级章节）。

## 7. 数据、重置与升级

- **保留数据停止**：`docker compose down`（删除容器/网络，保留卷 `es-data`）；
- **清空数据重置**：`docker compose down -v`（连同 `es-data` 一起删除），再 `docker compose up -d` 会以空数据目录重新启动；
- 不要手工删除卷内部分文件；如需备份，先停止容器再备份卷内容（例如 `docker run --rm -v es-data:/data -v "$PWD":/backup alpine tar czf /backup/es-data.tar.gz -C /data .`）；
- 升级：使用 `../manage.sh docker upgrade <版本> -y`（如 `9.7.0` / `v9.7.0`），要求目标镜像已 `docker load` 到本地；脚本会备份 `docker-compose.yml` 为 `.bak-时间戳`、仅替换 `elasticsearch` 服务的镜像 tag、`docker compose up -d --no-deps --force-recreate elasticsearch` 并等待 healthy；跨版本升级前请备份数据卷；升级完成后如业务需要可手动调整分片分配（如 `cluster.routing.allocation.exclusive` / `cluster.routing.allocation.enable` 等集群设置）。

## 8. 安全说明（红线）

- 默认配置为 **无认证、明文 HTTP、无 TLS**（`xpack.security.enabled: "false"`）：任何能访问 `9200` 的客户端都可以读写/删除索引、执行集群管理 API，**没有默认账号和口令**；
- **严禁将 `9200` 直接暴露到公网或不可信网络**；仅限隔离内网/测试环境使用，建议监听内网地址或通过防火墙限制来源网段（如仅允许应用服务器网段）；
- 生产环境必须启用 **Elasticsearch security**：
  - 将 `xpack.security.enabled` 改为 `"true"`（9.6 默认开启）、`xpack.security.enrollment.enabled` 按需开启；
  - 配置 TLS/HTTPS（`xpack.security.http.ssl.*`、`xpack.security.transport.ssl.*`）与证书；
  - 设置强口令的内置用户/业务用户与角色权限（RBAC），通过 Docker secrets/受控 `.env`/外部密钥管理注入，避免明文写入仓库或 compose 文件；
  - 限制 `9200` 仅可信来源可访问；多机部署时 `9300` 仅集群节点内网互信；
- `9300` 在本单机 compose 中不映射宿主机，减少暴露面；
- `xpack.ml.enabled: "false"`、`ingest.geoip.downloader.enabled: "false"` 为测试机资源/离线环境配置，生产按需开启并评估资源。

## 9. 常见问题

- **容器一直 starting / unhealthy**：`docker logs --tail 100 elasticsearch` 查看；首次启动 JVM + 初始化约 26 秒，healthcheck `start_period=45s`、`retries=15`；检查 `9200` 是否被其他进程/容器占用；
- **启动报 `max virtual memory areas vm.max_map_count [65530] is too low` 或 bootstrap 相关错误**：宿主机执行 `sudo sysctl -w vm.max_map_count=262144` 并写入 `/etc/sysctl.d/99-elasticsearch.conf`，详见第 2 节；
- **启动日志出现 security disabled 警告**：`xpack.security.enabled=false` 时 ES 会输出安全功能已关闭的警告，属预期（内网演练）；生产请开启 security；
- **离线环境启动慢/报网络相关错误**：已关闭 GeoIP 在线下载（`ingest.geoip.downloader.enabled=false`）和 ML；若主机名解析异常，检查 `/etc/hosts` 与 Docker DNS，避免离线 DNS 超时；
- **数据目录权限错误（bind mount 场景）**：官方镜像以 UID `1000`、GID `0`（`1000:0`）运行，若改用宿主机 bind mount 而不是命名卷，需确保目录属主可写：`sudo chown -R 1000:0 /path/to/data`；命名卷 `es-data` 一般无需手工处理；
- **与 03-cluster / 裸机单机同机**：三者都占用宿主机 `9200`，不要同时启动；网络名 `es-net` 与 `es-cluster-net` 已区分，互不影响；
- **与 Kibana 联调失败**：确认 Kibana 容器加入 `es-net`（`external: true`）且访问 `http://elasticsearch:9200`，ES 容器名/网络名未被修改；Kibana 侧 security 配置需与 ES 关闭认证的状态匹配；
- **修改带点环境变量不生效**：修改 `docker-compose.yml` 的 `environment` 后需重建容器：`docker compose up -d --force-recreate`；数据卷 `es-data` 保留，不会重新初始化数据；
- **与 Kibana 同机出现 `Found orphan containers ([elasticsearch]) for this project` 警告**：旧版 compose 未固定项目名时与 Kibana 的 `02-docker` 目录冲突；当前 compose 顶层已显式 `name: es-single`（Kibana 为 `name: kibana`），更新后重新 `docker compose up -d` 即可，两项目独立互不视为 orphan。
