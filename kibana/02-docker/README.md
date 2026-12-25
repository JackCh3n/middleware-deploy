# Kibana 9.6.0 Docker 单机形态（02-docker）

本目录用 Compose V2 部署单节点 Kibana 9.6.0：固定镜像 `docker.elastic.co/kibana/kibana:9.6.0`、服务/容器名/主机名 `kibana`、**外部网络** `es-net`（`external: true`）、数据卷 `kibana-data`（显式 `name: kibana-data`），仅映射宿主机 `5601`。Kibana 通过 `es-net` 访问 `http://elasticsearch:9200`，因此**必须先启动 Elasticsearch 9.6.0 单机 Docker**（`elasticsearch/02-docker`）。

> 测试报告（Kafka + ES + Kibana 联调实测）：[`../../docs/kafka-es-kibana-test-report.md`](../../docs/kafka-es-kibana-test-report.md)

## 1. 镜像、事实与端口

- 镜像：`docker.elastic.co/kibana/kibana:9.6.0`（固定 tag，禁止 `latest`）
  - 已离线加载验证：Entrypoint `/bin/tini --`，Cmd `/usr/local/bin/kibana-docker`，User `1000`，暴露 `5601/tcp`；
  - 镜像内含 `/usr/bin/curl` 与 `/usr/bin/bash`（healthcheck 直接使用 `curl` 与 `grep`）；
  - 离线加载后大小约 **1.68GB**；
  - 实测在 ES 9.6.0 单机 Docker 就绪时，启动约 **22 秒**后 `GET http://127.0.0.1:5601/api/status` 返回 HTTP 200，响应体为 `{"status":{"overall":{"level":"available"}}}`（前后可能有空白），无认证可访问。
- 默认环境变量：

| 变量 | 值 | 说明 |
| --- | --- | --- |
| `SERVER_NAME` | `kibana` | Kibana `server.name` |
| `SERVER_HOST` | `"0.0.0.0"` | 容器内监听地址；必须为 `0.0.0.0` 才能经 compose 端口映射从宿主机访问（只监听容器 127.0.0.1 会导致映射不通） |
| `ELASTICSEARCH_HOSTS` | `'["http://elasticsearch:9200"]'` | **JSON 数组字符串**（YAML 外层单引号保留内部双引号），指向 `es-net` 内的 ES 容器 |
| `TELEMETRY_ENABLED` | `"false"` | 关闭遥测，离线环境友好 |

| 端口/资源 | 位置 | 用途 |
| --- | --- | --- |
| `5601` | 宿主机 → 容器 `5601`（`ports: "5601:5601"`） | Kibana Web UI 与 HTTP API（`/api/status`）；仅建议对运维网段开放 |
| 网络 `es-net` | **外部网络**（`external: true`，`name: es-net`） | 复用 `elasticsearch/02-docker` 创建的网络；Kibana 经此访问 `elasticsearch:9200`；本 compose 不创建/不删除该网络 |
| 数据卷 `kibana-data` | 显式 `name: kibana-data` → `/usr/share/kibana/data` | Kibana 持久化数据（保存对象/配置/缓存） |
| 容器名/主机名 | `kibana` / `kibana` | `manage.sh` 固定按容器名 `kibana` 操作 |
| Compose 项目名 `kibana` | 顶层 `name: kibana` | 与 ES 单机项目 `es-single` 独立，避免同名 `02-docker` 目录冲突与 orphan 警告 |
| ES 依赖 | 容器名/主机名 `elasticsearch`，容器内 `http://elasticsearch:9200`，宿主机 `9200` | 由 `elasticsearch/02-docker` 提供；Kibana compose 不再映射 9200 |

healthcheck（compose 内，镜像含 `/usr/bin/curl` 与 `grep`）：

```yaml
test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:5601/api/status | grep -q '\"level\":\"available\"' || exit 1"]
interval: 15s
timeout: 10s
retries: 20
start_period: 60s
```

- 语义：`curl -fsS` 在 HTTP 非 2xx/连接失败时返回非 0；管道交给 `grep -q` 匹配 `"level":"available"`；未匹配或 curl 失败时 `|| exit 1` 使 healthcheck 失败；
- 已实测 `/api/status` 返回 HTTP 200 且 JSON 含 `"level":"available"`；`start_period=60s`、`interval=15s`、`retries=20` 覆盖首次启动与 Kibana 初始化时间。

## 2. 启动前检查

按顺序确认以下条件，任一不满足都会导致启动失败或 Kibana 持续不健康。以下命令在仓库根目录执行（如当前位于 `kibana/02-docker`，请先 `cd ../..`）：

```bash
# 1) Docker 与 Compose V2
docker info >/dev/null && docker compose version

# 2) 本地已有 Kibana 镜像（无外网且未导入时先看第 6 节）
docker image inspect docker.elastic.co/kibana/kibana:9.6.0 >/dev/null && echo "kibana image OK"

# 3) 必须先启动 Elasticsearch 9.6.0 单机 Docker（创建 es-net 与 elasticsearch 容器）
docker network inspect es-net >/dev/null && echo "es-net OK"
docker ps --filter 'name=^elasticsearch$' --format '{{.Names}} {{.Status}}'
curl -fsS http://127.0.0.1:9200/_cluster/health     # status 应为 green 或 yellow（非 red）

# 4) 若 es-net 不存在 / ES 未启动：先部署 ES 单机 Docker
#    在仓库根目录：
cd elasticsearch && ./manage.sh docker deploy
#    若当前在 kibana/02-docker：
#      cd ../../elasticsearch && ./manage.sh docker deploy
#    或直接使用 ES compose（仓库根目录）：
#      cd elasticsearch/02-docker && docker compose up -d

# 5) 宿主机 5601 未被其他进程/容器占用（可选）
ss -ltnp 2>/dev/null | grep ':5601' || echo "5601 free"
```

说明：

- Elasticsearch 单机 Docker 的约定：网络 `es-net`（显式 `name: es-net`）、容器名/主机名 `elasticsearch`、端口 `9200`、内网演练 `xpack.security.enabled: false`；Kibana 的 compose **只声明 external 网络，不创建 es-net**，因此 ES 必须先启动；
- `manage.sh docker deploy`、`start`、`restart`、`upgrade` 会自动检查 `docker network inspect es-net`，不存在时明确报错并提示先执行 `cd ../elasticsearch && ./manage.sh docker deploy`；
- Kibana 基于 Node.js，启动后内存通常数百 MB 至 1GB+，与 ES（演练堆 512m）同机时建议宿主机至少预留 2GB 可用内存；首次启动可能因内存紧张变慢；
- 若当前为无外网环境，确保 Kibana 与 ES 镜像都已 `docker load`，且先 ES 后 Kibana。

## 3. compose 文件说明

文件：`docker-compose.yml`（Compose V2，无 `version:` 字段）。核心结构：

```yaml
services:
  kibana:
    image: docker.elastic.co/kibana/kibana:9.6.0
    container_name: kibana
    hostname: kibana
    restart: unless-stopped
    ports:
      - "5601:5601"
    volumes:
      - kibana-data:/usr/share/kibana/data
    environment:
      SERVER_NAME: kibana
      SERVER_HOST: "0.0.0.0"
      ELASTICSEARCH_HOSTS: '["http://elasticsearch:9200"]'
      TELEMETRY_ENABLED: "false"
    networks:
      - es-net
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:5601/api/status | grep -q '\"level\":\"available\"' || exit 1"]
      interval: 15s
      timeout: 10s
      retries: 20
      start_period: 60s

networks:
  es-net:
    external: true
    name: es-net

volumes:
  kibana-data:
    name: kibana-data
```

字段说明：

- `image`：固定版本 tag `docker.elastic.co/kibana/kibana:9.6.0`，禁止使用 `latest`/浮动 tag；
- `container_name: kibana`、`hostname: kibana`：固定容器名/主机名，`manage.sh` 按容器名 `kibana` 执行 `docker inspect/exec/logs`；
- `restart: unless-stopped`：异常退出自动拉起（手动 stop 后不自动拉起）；
- `ports: "5601:5601"`：只映射 5601，建议配合防火墙限制来源网段；
- `volumes: kibana-data:/usr/share/kibana/data`：命名卷持久化 Kibana 数据；顶层卷显式 `name: kibana-data`，便于备份与清理；
- `environment`：
  - `SERVER_HOST: "0.0.0.0"`：容器内监听所有地址，宿主机端口映射才能生效；
  - `ELASTICSEARCH_HOSTS: '["http://elasticsearch:9200"]'`：**必须是 JSON 数组字符串**（YAML 单引号保留内部双引号）；不要写成 YAML 数组或去掉引号，否则 Kibana 解析失败；
  - `TELEMETRY_ENABLED: "false"`：关闭遥测，离线环境友好；
- `networks: [es-net]` + 顶层 `networks.es-net`：`external: true` + `name: es-net`。**不要删除 `external: true`、不要改网络名、不要改 ES 容器名 `elasticsearch`**，否则 Kibana 无法解析 `http://elasticsearch:9200`；`docker compose down` 不会删除外部网络 `es-net`（由 ES compose 管理）；
- `healthcheck`：镜像内 `curl` 访问容器自身 `http://127.0.0.1:5601/api/status` 并 `grep` 匹配 `"level":"available"`；参数 `interval 15s`、`timeout 10s`、`retries 20`、`start_period 60s`；
- 修改 `environment` 或 `healthcheck` 后必须重建容器：`docker compose up -d --force-recreate kibana`（卷 `kibana-data` 保留）。

YAML 引号提示：`ELASTICSEARCH_HOSTS` 外层单引号、内部双引号；healthcheck `test` 中 `\"` 为 YAML 双引号字符串的转义，解析后命令为 `curl -fsS http://127.0.0.1:5601/api/status | grep -q '"level":"available"' || exit 1`。修改后可用 Python 校验：`python -c "import yaml; d=yaml.safe_load(open('docker-compose.yml',encoding='utf-8')); print(d['services']['kibana']['environment']['ELASTICSEARCH_HOSTS']); print(d['services']['kibana']['healthcheck']['test'])"`。

## 4. 启动与停止

前置：完成第 2 节检查，本地已有 `docker.elastic.co/kibana/kibana:9.6.0` 镜像（联网自动拉取，离线先导入，见第 6 节）。

```bash
cd kibana/02-docker
docker compose up -d
docker compose ps          # 约 22 秒后可访问，等待 STATUS 显示 Up (healthy)
docker compose logs -f kibana
```

说明：

- 首次启动会初始化 Kibana 进程/插件与配置迁移，实测离线冒烟约 22 秒 `/api/status` 可访问；healthcheck `start_period=60s`、`retries=20`，请以 `docker compose ps` 的 `(healthy)` 为准；
- 若未启动 ES 单机 Docker，`docker compose up -d` 会因外部网络 `es-net` 不存在而报错；即使网络存在但 ES 未运行，Kibana 容器可能启动但 `/api/status` 非 available、healthcheck 超时，先启动 ES；
- 使用统一入口（自动检查 `es-net`、等待 healthy 与 `/api/status` available）：

  ```bash
  cd ..                   # 进入 kibana/
  ./manage.sh docker deploy
  ./manage.sh docker status
  ./manage.sh docker verify
  ```

停止、启动与清理：

```bash
cd kibana/02-docker
docker compose stop        # 仅停止容器（保留容器、数据卷 kibana-data；不删除外部网络 es-net）
docker compose start       # 再次启动（容器内已有配置/数据）
docker compose restart     # 重启
docker compose down        # 删除容器；保留数据卷 kibana-data；external 网络 es-net 不受影响
docker compose down -v     # 额外删除数据卷 kibana-data（Kibana 数据清空）；es-net 仍保留
```

`../manage.sh docker start|stop|restart` 等价于 compose 对应动作：`start`/`restart` 后会自动检查 `es-net`、等待容器 healthy 并确认 `/api/status` available；`stop` 不等待。`docker compose` 命令需在本目录（`02-docker`）执行（`manage.sh` 内部已自动 `cd` 到本目录）。

## 5. 逐步验证

```bash
cd kibana/02-docker

# 1) 容器与健康状态
docker compose ps
docker inspect -f '{{.State.Health.Status}}' kibana     # 应为 healthy
docker inspect -f '{{.Config.Image}}' kibana            # docker.elastic.co/kibana/kibana:9.6.0

# 2) 宿主机验证 /api/status（HTTP 200 且含 "level":"available"）
curl -fsS http://127.0.0.1:5601/api/status
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5601/api/status   # 应输出 200

# 3) 容器内验证到 ES 的连通性（es-net → elasticsearch:9200）
docker exec kibana curl -fsS http://elasticsearch:9200/
docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health
# _cluster/health 的 status 应为 green 或 yellow（非 red）

# 4) 浏览器访问
# http://<宿主机IP>:5601  （5601 仅建议对运维网段放行）

# 5) 统一入口一键验证（在 kibana/ 目录）
cd .. && ./manage.sh docker verify
```

预期结果：

- `/api/status` 返回 HTTP 200，响应体类似 `{"status":{"overall":{"level":"available"}}}`（实际响应还会包含各插件状态，可能较长；关键是 `overall.level` 为 `available`）；
- 容器内访问 ES 根端点返回包含 `"version":{"number":"9.6.0"...}` 的 JSON；`_cluster/health` 返回 `status` 为 `green` 或 `yellow`；
- 浏览器打开 `http://<宿主机IP>:5601` 可进入 Kibana 界面（演练环境无登录页，直接进入；首次访问可能需等待浏览器加载资源）；
- `./manage.sh docker verify` 通过后输出摘要：`Docker 单机 Kibana 验证通过（容器 healthy / /api/status overall available / 容器到 ES 网络连通 / ES health green）`。

验证注意：

- 宿主机若配置 HTTP 代理，访问本机地址请加 `--noproxy '*'`（脚本已加）；所有脚本内 curl 均有 `timeout` 保护；
- `/api/status` 是 API，返回 JSON 属正常；浏览器请访问根路径 `http://<宿主机IP>:5601`；
- `healthcheck` 通过后 `/api/status` 通常即可用；若刚启动瞬间访问失败，等待数秒重试；
- 容器内 `curl` 访问的是 `elasticsearch:9200`（通过 `es-net` DNS），不是宿主机 `9200`；若失败请查看第 7 节。

## 6. 离线镜像导入（无外网机器）

有网机器：

```bash
docker pull docker.elastic.co/kibana/kibana:9.6.0
docker save -o kibana-9.6.0.tar docker.elastic.co/kibana/kibana:9.6.0
```

把 `kibana-9.6.0.tar` 拷贝到目标机器后：

```bash
docker load -i kibana-9.6.0.tar          # 已加载镜像约 1.68GB
docker images | grep 'kibana/kibana'     # 应存在 docker.elastic.co/kibana/kibana 9.6.0

# 离线环境同样需要先导入并启动 ES 镜像是 9.6.0 的单机 Docker
docker load -i elasticsearch-9.6.0.tar   # 如尚未导入
cd elasticsearch/02-docker && docker compose up -d
# 或 cd elasticsearch && ./manage.sh docker deploy

# 再启动 Kibana
cd ../../kibana/02-docker && docker compose up -d
# 或 cd kibana && ./manage.sh docker deploy
```

- `docker-compose.yml` 使用固定 tag `docker.elastic.co/kibana/kibana:9.6.0`，禁止 `latest`；镜像本地存在后 `docker compose up -d` 直接使用本地镜像，不访问外网；
- `TELEMETRY_ENABLED: "false"` 关闭遥测；
- 启动日志中的 `threatIntel`/`entityAnalytics.migration` 等后台 ERROR/WARN 属演练环境预期（见第 7 节），不代表离线导入失败；
- 离线升级同理：有网机器 `docker pull ...:<新版本> && docker save -o kibana-<新版本>.tar ...`，离线机 `docker load -i kibana-<新版本>.tar` 后执行 `../manage.sh docker upgrade <新版本>`。

## 7. 与 ES 联调排障

### 7.1 网络连通检查

```bash
# 确认 es-net 存在且包含 elasticsearch 与 kibana 容器
docker network inspect es-net --format '{{range .Containers}}{{.Name}} {{end}}'
# 或
docker network inspect es-net

# 容器内验证 DNS 与 HTTP 连通
docker exec kibana curl -fsS http://elasticsearch:9200/
docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health
docker exec kibana getent hosts elasticsearch 2>/dev/null || true
```

排障顺序：

1. `es-net` 是否存在（`docker network inspect es-net`）；不存在时先启动 ES 单机 Docker（`cd ../elasticsearch && ./manage.sh docker deploy`）；
2. ES 容器是否运行且名称为 `elasticsearch`（`docker ps --filter 'name=^elasticsearch$'`）；ES 容器是否在 `es-net` 中；
3. ES 是否就绪：`curl -fsS http://127.0.0.1:9200/_cluster/health`（非 red）；
4. Kibana 配置的 `ELASTICSEARCH_HOSTS` 是否为 `["http://elasticsearch:9200"]`（JSON 字符串）；是否被改成错误主机名/端口；
5. ES 是否开启 security 而 Kibana 仍无凭据/HTTP（或反之）：演练环境双方应一致为关闭 security、HTTP；生产需同时配置凭据与 HTTPS（见第 10 节）；
6. 若 ES 使用 `elasticsearch/03-cluster`（网络 `es-cluster-net`、节点 `es1/es2/es3`），Kibana 默认加入的是 `es-net`，无法通过 `elasticsearch` 主机名访问集群；需改为把 Kibana 接入 `es-cluster-net` 并将 `ELASTICSEARCH_HOSTS` 指向 `http://es1:9200`（或集群节点可达地址），或使用部署在 `es-net` 的单机 ES。

### 7.2 ES 未启动 / 中途停止

- ES 未启动或中途停止时，Kibana 日志会出现连接 `elasticsearch:9200` 失败/重试相关错误，`/api/status` 可能为 degraded/unavailable，healthcheck 会失败；
- 先恢复 ES：

  ```bash
  cd ../elasticsearch && ./manage.sh docker deploy    # 或 cd elasticsearch/02-docker && docker compose up -d
  curl -fsS http://127.0.0.1:9200/_cluster/health
  ```

- ES 恢复后 Kibana 通常会自动重连；等待 10~30 秒再查 `curl -fsS http://127.0.0.1:5601/api/status`；若仍异常执行 `cd ../kibana && ./manage.sh docker restart` 并 `./manage.sh docker verify`。

### 7.3 后台 ERROR/WARN（可忽略）

演练环境（ES `xpack.security.enabled=false`、`xpack.ml.enabled=false`、无推断端点）下，Kibana 日志可能出现：

- `plugins.securitySolution.threatIntel ... Inference endpoint not found [.elser-2-elasticsearch]`：威胁情报后台任务尝试查找 ELSER 推断端点 `.elser-2-elasticsearch`，演练 ES 未部署 ML/推断端点；
- `entityAnalytics.migration` 等后台 ERROR/WARN：实体分析迁移/初始化任务在关闭相关功能或无认证环境下的告警；
- 其他安全/ML/遥测相关的后台噪声。

以上均**不影响 `/api/status` 的 overall `level=available`**，实测约 22 秒可访问且 healthcheck 通过；以 `GET /api/status` 与 `./manage.sh docker verify` 为准。如日志量较大，可在评估后按目标版本官方文档在 Kibana 侧按需禁用相关功能（对应 `xpack.*.enabled` 配置，具体键名以官方文档/实测为准），或直接忽略/在日志收集侧过滤。

### 7.4 容器 healthy 但浏览器/宿主机访问异常

- `docker compose ps` 确认 `5601:5601` 映射与 `Up (healthy)`；
- 宿主机 `curl -fsS http://127.0.0.1:5601/api/status` 是否成功；成功则说明服务正常，问题在网络/浏览器侧：检查访问的是宿主机可达 IP（不是容器 IP）、防火墙/安全组/云安全组是否放行 `5601/tcp`（仅运维网段）、浏览器/系统代理是否拦截；
- 若经反向代理，需按官方文档设置 `server.basePath`/`server.rewriteBasePath` 并支持长连接/WebSocket，不要直接以前缀路径改写代理；
- 中文浏览器/中文系统环境不影响访问，Kibana 9.6 UI 默认为英文界面；若打不开按上述网络/防火墙项排查；
- 若 `curl` 也失败：`docker logs --tail 100 kibana` 查看是否启动异常、内存不足或 ES 连接失败。

## 8. 数据、停启与清理

- **保留数据停止**：`docker compose stop` 或 `docker compose down`（删除容器；保留数据卷 `kibana-data`；外部网络 `es-net` 不受影响）；
- **清空数据重置**：`docker compose down -v`（连同卷 `kibana-data` 一起删除），再 `docker compose up -d` 会以空数据目录重新启动（重新初始化保存对象/配置）；
- **不影响 ES**：Kibana 的 compose 不管理 ES 容器与 `es-net` 网络；清理 Kibana 不会停止/删除 ES。**在 ES 或 Kibana 运行期间不要手工 `docker network rm es-net`**；
- **备份数据卷**（示例，需本机有对应临时镜像或联网拉取；离线环境可改用已加载的 busybox/alpine 镜像）：

  ```bash
  cd kibana/02-docker
  docker compose stop
  docker run --rm -v kibana-data:/data -v "$PWD":/backup busybox \
    tar czf /backup/kibana-data-$(date +%Y%m%d%H%M%S).tar.gz -C /data .
  docker compose start
  ```

- 如改用宿主机 bind mount 替代命名卷，官方镜像 User 为 `1000`，请确保宿主机目录对 UID 1000 可写；命名卷 `kibana-data` 一般无需手工处理；
- 重置后需重新在 Kibana 中创建的数据对象（如已保存的搜索/仪表盘/空间等，若开启持久化保存）会丢失，操作前确认已备份。

## 9. 升级与回滚

### 9.1 使用 manage.sh 升级

```bash
# 有网机器准备并导出新镜像；离线机先 docker load
docker pull docker.elastic.co/kibana/kibana:<新版本>
docker save -o kibana-<新版本>.tar docker.elastic.co/kibana/kibana:<新版本>
# 离线机
docker load -i kibana-<新版本>.tar

# 升级（在 kibana/ 目录）
cd kibana
./manage.sh docker upgrade 9.7.0          # 交互确认（输入 yes）
./manage.sh docker upgrade v9.7.0 -y      # -y 跳过确认，位置不限
```

脚本行为：

1. 版本接受 `9.7.0` 或 `v9.7.0`（亦允许 `9.7.0-test` 等后缀），规范化为无 `v` 的 tag；
2. `validate_version` 校验格式；检查本地镜像 `docker.elastic.co/kibana/kibana:<tag>`（不存在报错，提示 `docker pull`/`docker save`/`docker load`）；
3. 检查 `es-net` 存在；
4. 交互确认（`-y/--yes` 跳过）；
5. 备份 `docker-compose.yml` 为 `docker-compose.yml.bak-时间戳`；
6. awk 仅替换 `kibana` 服务的 `docker.elastic.co/kibana/kibana:` 镜像 tag（保留注释与其他配置），并校验替换结果；
7. `docker compose up -d --no-deps --force-recreate kibana` 重建容器（卷 `kibana-data` 保留）；
8. 等待容器 `kibana` healthy（最多 300 秒）→ 校验 `/api/status` available（最多 90 秒）；
9. 输出 Kibana 与 ES 版本兼容性提示与回滚方式。

### 9.2 手工升级（等价步骤）

```bash
cd kibana/02-docker
cp -a docker-compose.yml docker-compose.yml.bak-$(date +%Y%m%d%H%M%S)
# 编辑 docker-compose.yml，仅把 kibana 服务 image tag 由 9.6.0 改为目标版本
docker compose up -d --no-deps --force-recreate kibana
docker compose ps                     # 等待 Up (healthy)
curl -fsS http://127.0.0.1:5601/api/status
docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health
```

### 9.3 兼容性与回滚

- 升级前先确认 **Elasticsearch 集群健康与版本匹配**：`curl -fsS http://127.0.0.1:9200/_cluster/health`（非 red）、`curl -fsS http://127.0.0.1:9200/`；Kibana 与 ES 版本需遵循 Elastic 官方兼容矩阵（通常同主版本，Kibana 版本不应高于所连接的 Elasticsearch 版本；升级 Elastic Stack 建议先 ES 后 Kibana，以官方兼容矩阵为准）；
- 回滚：

  ```bash
  cd kibana/02-docker
  cp -a docker-compose.yml.bak-<时间戳> docker-compose.yml
  docker compose up -d --no-deps --force-recreate kibana
  cd .. && ./manage.sh docker verify
  ```

- 旧镜像 `docker.elastic.co/kibana/kibana:<旧tag>` 需仍在本地（升级不会删除旧镜像）；若已清理需重新 `docker load`；
- 数据卷 `kibana-data` 保留；跨较大版本升级前建议先停止并备份卷（见第 8 节），升级后先 `./manage.sh docker verify` 复验。

## 10. 安全注意事项（红线）

- **演练默认无认证**：本方案默认连接 `xpack.security.enabled: false` 的 ES 单机 Docker，Kibana 无认证、明文 HTTP 访问 `/api/status` 与 UI；任何能访问 `5601` 的客户端都可操作 Kibana。**仅限隔离内网/测试环境**，严禁暴露公网或不可信网络；
- **端口收敛**：`5601` 仅对运维网段开放（防火墙/安全组限制来源 IP），不要将 `5601` 与 `9200` 暴露到公网；`9200` 的访问控制由 ES 方案负责；
- **生产必须启用 Elasticsearch security 与 TLS**：
  - ES 侧：`xpack.security.enabled: true`、HTTP/transport TLS、强口令内置/业务用户与最小权限角色（RBAC）；
  - Kibana 侧：compose/受控配置中设置 HTTPS 的 `ELASTICSEARCH_HOSTS`（如 `'["https://elasticsearch:9200"]'`），配置 `ELASTICSEARCH_USERNAME`/`ELASTICSEARCH_PASSWORD`（如 `kibana_system`）或 service account token（`ELASTICSEARCH_SERVICEACCOUNT_TOKEN`），配置 CA 证书（如 `ELASTICSEARCH_SSL_CERTIFICATEAUTHORITIES` 并以只读卷挂载证书文件）；
  - 按官方文档配置 Kibana 自身安全（登录认证/RBAC/SSO 与加密密钥等）；凭据通过 Docker secrets/受控 `.env`/外部密钥管理注入，**禁止明文提交仓库或 compose 文件**；
- 不要将 Docker socket 挂入 Kibana 容器；不要使用 `privileged: true`；
- 离线环境关闭遥测（`TELEMETRY_ENABLED: "false"`），生产如按合规要求开启遥测请评估后再改；
- 本方案演练配置 `xpack.ml.enabled: false` 等属于 ES 侧低内存/离线配置，生产按需评估。

## 11. 常见问题

- **`es-net` 不存在导致启动失败**：`ERROR: network es-net declared as external, but could not be found`。先部署 ES 单机 Docker：`cd ../elasticsearch && ./manage.sh docker deploy`（或在仓库根目录 `cd elasticsearch && ./manage.sh docker deploy`，或 `cd elasticsearch/02-docker && docker compose up -d`）；确认 `docker network inspect es-net` 成功后再启动 Kibana；
- **容器一直 starting / unhealthy**：`docker logs --tail 100 kibana` 查看；确认 ES 运行且 `docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health` 成功；首次启动约 22 秒可访问，healthcheck `start_period=60s`、`interval=15s`、`retries=20`；检查 5601 是否被占用、宿主机内存是否足够；
- **`docker compose ps` 显示 healthy 但页面/浏览器打不开**：先在宿主机 `curl -fsS http://127.0.0.1:5601/api/status`；成功则排查浏览器访问 IP、防火墙/安全组 5601、代理与反向代理配置（见第 7.4 节）；
- **`/api/status` 返回内容很长或包含插件 unavailable/degraded**：`/api/status` 会列出各插件状态；演练环境以 `overall.level=available` 为准，后台 `threatIntel`/`entityAnalytics.migration` 等日志/告警不影响 overall available；
- **日志出现 `Inference endpoint not found [.elser-2-elasticsearch]`**：因演练 ES 关闭 ML/推断端点，可忽略；如需减少可在 Kibana 侧按需禁用相关安全/威胁情报功能或过滤日志（见第 7.3 节）；
- **修改环境变量不生效**：修改 `docker-compose.yml` 的 `environment`（如 `ELASTICSEARCH_HOSTS`）后必须重建容器：`docker compose up -d --force-recreate kibana`；卷 `kibana-data` 保留，不会清空数据；
- **修改 ES 地址**：保持 `ELASTICSEARCH_HOSTS` 为 JSON 数组字符串（外层单引号、内部双引号），如 `'["https://es1:9200","https://es2:9200"]'`；若改为 HTTPS/认证需同时加用户名口令（或 token）与 CA 证书；若目标 ES 不在 `es-net`，需同步调整 `networks` 使容器可达；
- **内存占用高 / 启动慢**：Kibana 基于 Node.js，常驻内存通常数百 MB 至 1GB+；`docker stats kibana` 观察；与 ES 同机建议至少预留 2GB 可用内存，内存不足会导致启动很慢/OOM；
- **清理数据**：`docker compose down` 保留卷 `kibana-data`；`docker compose down -v` 删除卷（数据清空）；两者都不删除外部网络 `es-net`，都不影响 ES；见第 8 节；
- **与 03-cluster 同机**：集群网络为 `es-cluster-net`，Kibana 的 `es-net` 连不上 `es1/es2/es3`；请使用 `elasticsearch/02-docker` 单机 ES，或按第 7.1 节改造网络与地址；注意 `02-docker` ES 与 `03-cluster` 的 es1 都占用宿主机 9200，不要同时启动；
- **离线升级提示镜像缺失**：先在有网机器 `docker pull ... && docker save -o kibana-<版本>.tar ...`，离线机 `docker load -i kibana-<版本>.tar`，再 `./manage.sh docker upgrade <版本>`。
- **与 ES 同机出现 `Found orphan containers ([elasticsearch]) for this project` 警告**：旧版 compose 未固定项目名时与 ES 的 `02-docker` 目录冲突；当前 compose 顶层已显式 `name: kibana`（ES 单机为 `name: es-single`），更新后重新 `docker compose up -d` 即可，两项目独立；`kibana` 项目 `docker compose down -v` 也不会影响 ES 容器、`es-data` 与 `es-net`。
