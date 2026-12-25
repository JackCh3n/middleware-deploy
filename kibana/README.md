# Kibana 9.6.0 运维方案总览

本目录提供 Kibana 9.6.0 在 Linux 上的 **Docker 单机部署方案**与统一运维入口 `manage.sh`。本方案**仅支持 Docker 形态**（不提供裸机/集群形态），复用 Elasticsearch 单机 Docker 方案创建的外部网络 `es-net`，通过 `http://elasticsearch:9200` 联调。所有脚本遵循仓库统一规范：`#!/usr/bin/env bash` + `set -euo pipefail`、中文注释、`[INFO]/[ERROR]` 输出、固定镜像 tag、Compose V2 写法。

> 测试报告（Kafka + ES + Kibana 联调实测）：[`../docs/kafka-es-kibana-test-report.md`](../docs/kafka-es-kibana-test-report.md)

## 1. 版本与镜像事实（已核实）

- 版本：**Kibana 9.6.0**
- 官方 Docker 镜像：`docker.elastic.co/kibana/kibana:9.6.0`（固定 tag，禁止 `latest`）
  - 镜像实测信息（已离线加载验证）：
    - Entrypoint：`/bin/tini --`
    - Cmd：`/usr/local/bin/kibana-docker`
    - User：`1000`
    - 暴露端口：`5601/tcp`
    - 镜像内含 `/usr/bin/curl` 与 `/usr/bin/bash`（healthcheck 直接使用 `curl` 与 `grep`）
    - 离线加载后大小约 **1.68GB**
- **已实测启动结果**：在 Elasticsearch 9.6.0 单机 Docker（容器名/主机名 `elasticsearch`，网络 `es-net`，`xpack.security.enabled: false`，端口 `9200`）运行时，以下方式启动 Kibana：

  ```bash
  docker run -d --name kibana-smoke --network es-net -p 5601:5601 \
    -e SERVER_NAME=kibana -e SERVER_HOST=0.0.0.0 \
    -e 'ELASTICSEARCH_HOSTS=["http://elasticsearch:9200"]' \
    docker.elastic.co/kibana/kibana:9.6.0
  ```

  - 约 **22 秒**后 `GET http://127.0.0.1:5601/api/status` 返回 **HTTP 200**，响应体为
    `{"status":{"overall":{"level":"available"}}}`（前后可能有空白）；
  - 内网演练环境（ES 关闭 security）下**无认证即可访问**；
  - 日志中可能出现 `plugins.securitySolution.threatIntel ... Inference endpoint not found [.elser-2-elasticsearch]`、`entityAnalytics.migration` 等后台 ERROR/WARN（因测试环境关闭 ML/推断端点/无认证导致），**不影响 `/api/status` 的 overall `level=available`**，详见第 11 节。
- **ES 单机 Docker 方案约定**（必须复用，不可改名）：
  - 网络：`es-net`（显式 `name: es-net`，由 `elasticsearch/02-docker/docker-compose.yml` 创建）；
  - 容器名/主机名：`elasticsearch`；
  - 端口：`9200`；内网演练关闭 security（`xpack.security.enabled: false`）。
- **依赖检查**：Kibana 方案只支持 Docker 形态，必须复用外部网络 `es-net`（`external: true`）访问 `http://elasticsearch:9200`。`manage.sh docker deploy` / `upgrade` 与 `start`/`restart` 前会检查 `docker network inspect es-net`，不存在则明确报错并提示先部署 ES 单机 Docker（`cd ../elasticsearch && ./manage.sh docker deploy`）。

## 2. 依赖关系与架构

版本匹配：**Elasticsearch 9.6.0 ↔ Kibana 9.6.0**（Kibana 必须与 ES 版本匹配；升级前先确认 ES 集群健康/版本兼容，见第 9 节）。

```text
浏览器 / 运维客户端（仅运维网段）
        │  http://<宿主机IP>:5601
        ▼
┌─────────────────────────────────────────────────────────────┐
│ kibana 容器（Kibana 9.6.0，container_name/hostname=kibana） │
│   SERVER_HOST=0.0.0.0 :5601，TELEMETRY_ENABLED=false        │
│   数据卷 kibana-data → /usr/share/kibana/data               │
└───────────────────────────┬─────────────────────────────────┘
                            │ Docker 网络 es-net（external: true）
                            │ http://elasticsearch:9200
                            ▼
┌─────────────────────────────────────────────────────────────┐
│ elasticsearch 容器（Elasticsearch 9.6.0，hostname=elasticsearch）
│   端口 9200（宿主机 9200:9200），xpack.security.enabled=false（仅演练）
│   数据卷 es-data → /usr/share/elasticsearch/data            │
└─────────────────────────────────────────────────────────────┘
```

要点：

- Kibana **不依赖**宿主机 `9200`，而是通过 `es-net` 网络按容器名访问 `http://elasticsearch:9200`；宿主机 `9200` 仅用于宿主机侧验证 ES；
- `es-net` 已在 Kibana 的 compose 中声明为 `external: true` + `name: es-net`，Kibana 侧**不创建、不删除**该网络；
- Compose 项目名显式固定为 `name: kibana`，与 ES 单机项目 `es-single` 独立，避免同名 `02-docker` 目录导致项目冲突或 orphan 警告；
- ES 必须先用 `elasticsearch/02-docker`（或 `../elasticsearch/manage.sh docker deploy`）启动，确保 `es-net` 网络与 `elasticsearch` 容器存在；
- `elasticsearch/03-cluster` 使用独立网络 `es-cluster-net`，Kibana 默认无法通过 `es-net` 直接访问集群；如要对接集群，需自行把 Kibana 接入对应网络并修改 `ELASTICSEARCH_HOSTS`（见第 12 节 FAQ）。

## 3. 目录结构

```text
kibana/
├── README.md                          # 本文件：总览、版本/镜像、依赖、快速开始、manage 矩阵、验证、离线、升级、安全、FAQ
├── manage.sh                          # 统一入口（仅 docker 形态）
└── 02-docker/
    ├── docker-compose.yml             # Docker 单机（容器名 kibana，外部网络 es-net，5601，卷 kibana-data）
    └── README.md                      # 启动、验证、离线、与 ES 联调、升级、安全、清理
```

## 4. 端口、网络与卷

| 项 | 位置/取值 | 用途 |
| --- | --- | --- |
| `5601` | 宿主机 → 容器 `5601`（`ports: "5601:5601"`） | Kibana Web UI 与 HTTP API（`/api/status`）；仅建议对运维网段开放 |
| 网络 `es-net` | **外部网络**（`external: true`，`name: es-net`） | 复用 ES 单机 Docker 网络；Kibana 经此访问 `elasticsearch:9200`；不存在时 `deploy` 报错并提示先部署 ES |
| 数据卷 `kibana-data` | 显式卷名 `kibana-data` → `/usr/share/kibana/data` | Kibana 持久化数据（保存对象/配置/缓存） |
| `9200` | ES 单机 Docker 的宿主机/容器端口 | 由 Elasticsearch 方案占用；Kibana 容器内通过 `elasticsearch:9200` 访问，compose 不再映射 |
| 容器名/主机名 | `kibana` / `kibana` | `manage.sh` 固定按容器名 `kibana` 操作 |

healthcheck（compose 内，镜像自带 `/usr/bin/curl` 与 `grep`）：

```yaml
test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:5601/api/status | grep -q '\"level\":\"available\"' || exit 1"]
interval: 15s
timeout: 10s
retries: 20
start_period: 60s
```

实测 `/api/status` 返回 HTTP 200 且 JSON 含 `"level":"available"`；启动阶段 `start_period=60s`、`interval=15s`、`retries=20`。

## 5. 快速开始

前置：

1. Docker 服务运行中，Docker Compose V2（`docker compose`）可用；
2. 已先启动 **Elasticsearch 9.6.0 单机 Docker**（`elasticsearch/02-docker`），生成 `es-net` 与 `elasticsearch` 容器；
3. 目标机器已有 Kibana 镜像 `docker.elastic.co/kibana/kibana:9.6.0`（联网自动拉取，离线先导入，见第 8 节）。

```bash
# 方式 A：统一入口（推荐）
# 1) 先部署 ES 单机 Docker（创建 es-net 与 elasticsearch 容器；如需会检查/设置 vm.max_map_count）
cd elasticsearch && ./manage.sh docker deploy
# 2) 再部署 Kibana（检查 es-net → compose up -d → 等待 healthy + /api/status available）
cd ../kibana && ./manage.sh docker deploy
./manage.sh docker verify                           # 完整验证（当前位于 kibana/）

# 若当前已在 kibana 目录，可这样先部署 ES 再部署 Kibana：
#   cd ../elasticsearch && ./manage.sh docker deploy
#   cd ../kibana && ./manage.sh docker deploy
# 也可在仓库根目录直接执行：
#   ./elasticsearch/manage.sh docker deploy
#   ./kibana/manage.sh docker deploy
#   ./kibana/manage.sh docker verify

# 方式 B：直接使用 compose（同样必须先有 es-net 与 ES）
cd elasticsearch/02-docker && docker compose up -d
cd ../../kibana/02-docker && docker compose up -d
docker compose ps                                   # 约 22 秒后可访问，等待 STATUS 为 Up (healthy)
```

`./manage.sh docker deploy` 会依次执行：检查 Docker/Compose V2 → 检查 `02-docker/docker-compose.yml` 存在 → 检查 `es-net` 存在（不存在则报错并提示先部署 ES）→ `docker compose up -d` → 等待容器 `kibana` healthy（默认最多 300 秒）→ 校验 `/api/status` overall available（最多 90 秒）→ 打印访问地址 `http://<宿主机IP>:5601`、状态与日志查看命令。

## 6. 统一运维入口 manage.sh

```bash
./manage.sh docker <动作> [参数] [-y]
```

本方案**仅支持 `docker` 形态**；传入其他形态（如 `single`/`cluster`/`foo`）会明确提示并退出非 0。`-y/--yes` 为全局参数，位置不限，跳过 `upgrade` 的交互确认。

| 动作 | 说明 |
| --- | --- |
| `deploy` | 检查 `es-net` → `docker compose up -d` → 等待容器 `kibana` healthy（`KIBANA_WAIT_TIMEOUT` 默认 300 秒）→ 校验 `/api/status` overall available → 打印 `http://<宿主机IP>:5601`、状态与日志命令 |
| `status` | `docker compose ps`、容器状态 `running/health`、本地镜像 tag（`docker inspect -f '{{.Config.Image}}' kibana`）、`/api/status` 输出、容器内检查 ES `_cluster/health`、检查 `es-net` 是否存在；任何异常退出码非 0 |
| `start` / `stop` / `restart` | `docker compose` 对应动作；`start`/`restart` 后等待容器 healthy 并确认 `/api/status` available；`stop` 不等待 |
| `verify` | 要求容器 running+healthy；宿主 `curl /api/status` 校验 HTTP 200 且含 `"level":"available"`；`docker exec kibana curl` 校验 ES 根端点与 `/_cluster/health` 连通且 ES status 非 red；输出通过摘要 |
| `upgrade <版本> [-y]` | 版本接受 `9.7.0`/`v9.7.0`（亦允许 `9.7.0-test` 后缀，规范化为无 `v`）→ `validate_version` → 检查本地镜像 `docker.elastic.co/kibana/kibana:<tag>` → 检查 `es-net` → 确认（`-y` 跳过）→ 备份 compose 为 `.bak-时间戳` → awk 仅替换 `kibana` 服务的镜像 tag → `docker compose up -d --no-deps --force-recreate kibana` → 等待 healthy + `/api/status` available → 输出兼容性与回滚提示 |
| `logs` | `docker compose logs --tail=100 -f` 跟踪日志（`Ctrl+C` 退出） |
| `help` | 输出完整用法（`./manage.sh`、`./manage.sh --help`、`./manage.sh docker help` 均可） |

常用示例：

```bash
./manage.sh docker deploy                 # 部署（需先启动 ES 单机 Docker）
./manage.sh docker status                 # 查看状态/版本/ES 联调
./manage.sh docker verify                 # 完整验证
./manage.sh docker stop                   # 停止（不等待）
./manage.sh docker start                  # 启动 + 等待 healthy 与 /api/status available
./manage.sh docker restart                # 重启 + 等待 healthy 与 /api/status available
./manage.sh docker logs                   # 跟踪日志
./manage.sh docker upgrade 9.7.0 -y       # 升级（需先 docker load 新镜像）
./manage.sh docker upgrade v9.7.0         # 交互确认后升级
./manage.sh help                          # 查看用法
```

退出码与参数提示：

- `./manage.sh`（无参数）、`--help`、`help` 均输出用法并退出 0；
- `./manage.sh docker` 缺少动作会报错并打印用法，退出 1；
- `./manage.sh foo deploy` 未知形态会提示“Kibana 方案仅支持 docker 形态”并退出 1；
- `./manage.sh docker upgrade` 缺少版本会报错并退出 1；
- `status`/`verify`/`deploy`/`start`/`restart`/`upgrade` 未满足健康或联调条件时退出码非 0；
- 脚本不依赖 root；`docker compose` 在 `02-docker` 目录内执行（脚本内部 cd）。

## 7. 验证方法

```bash
# 1) 统一入口完整验证
cd kibana && ./manage.sh docker verify

# 2) 宿主机验证 /api/status（应 HTTP 200 且含 "level":"available"）
curl -fsS http://127.0.0.1:5601/api/status
# 也可只看状态码：
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5601/api/status

# 3) 容器内验证到 ES 的网络连通（es-net → elasticsearch:9200）
docker exec kibana curl -fsS http://elasticsearch:9200/
docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health
# 要求 status 为 green 或 yellow（非 red）

# 4) 容器与健康状态
cd kibana/02-docker && docker compose ps
docker inspect -f '{{.State.Health.Status}}' kibana      # 应为 healthy
docker inspect -f '{{.Config.Image}}' kibana             # docker.elastic.co/kibana/kibana:9.6.0

# 5) 浏览器访问
# http://<宿主机IP>:5601  （5601 仅建议对运维网段放行）
```

说明：

- `/api/status` 典型响应：`{"status":{"overall":{"level":"available"}}}`（前后可能有空白），无认证时可访问；
- 离线测试环境实测约 **22 秒**可访问 `/api/status`；compose healthcheck `start_period=60s`、`interval=15s`、`retries=20`、`timeout=10s`；
- `manage.sh deploy` 等待容器 healthy 最多 300 秒，healthy 后等待 `/api/status` available 最多 90 秒（可用环境变量 `KIBANA_WAIT_TIMEOUT` / `KIBANA_API_WAIT_TIMEOUT` 覆盖）；
- 若宿主机配置了 HTTP 代理，访问本机地址请加 `--noproxy '*'`（脚本已加）；
- `verify` 通过摘要示例：`Docker 单机 Kibana 验证通过（容器 healthy / /api/status overall available / 容器到 ES 网络连通 / ES health green）`。

## 8. 离线部署

有网机器：

```bash
docker pull docker.elastic.co/kibana/kibana:9.6.0
docker save -o kibana-9.6.0.tar docker.elastic.co/kibana/kibana:9.6.0
```

把 `kibana-9.6.0.tar` 拷贝到目标机器后（同时确保 ES 镜像 `elasticsearch-9.6.0.tar` 已导入）：

```bash
docker load -i kibana-9.6.0.tar          # 已加载镜像约 1.68GB
docker images | grep 'kibana/kibana'     # 应存在 9.6.0
docker load -i elasticsearch-9.6.0.tar   # 如尚未导入 ES 镜像
# 先启动 ES 单机 Docker（创建 es-net 与 elasticsearch 容器）
cd elasticsearch && ./manage.sh docker deploy
# 再部署 Kibana
cd ../kibana && ./manage.sh docker deploy
# 或直接：cd kibana/02-docker && docker compose up -d
```

- `docker-compose.yml` 使用固定 tag `docker.elastic.co/kibana/kibana:9.6.0`，禁止使用 `latest`；镜像本地存在后 `docker compose up -d` 不访问外网；
- `TELEMETRY_ENABLED: "false"` 已关闭遥测，离线环境友好；
- 离线升级同理：有网机器 `docker pull ...:<新版本>` + `docker save -o kibana-<新版本>.tar ...`，离线机 `docker load -i kibana-<新版本>.tar` 后执行 `./manage.sh docker upgrade <新版本>`。

## 9. 升级与回滚

### 9.1 升级命令

```bash
# 先在有网机器准备并导入目标镜像（离线场景）
docker pull docker.elastic.co/kibana/kibana:<新版本>
docker save -o kibana-<新版本>.tar docker.elastic.co/kibana/kibana:<新版本>
# 离线机
docker load -i kibana-<新版本>.tar

# 执行升级（版本支持 9.7.0 或 v9.7.0，也允许 9.7.0-test 后缀）
./manage.sh docker upgrade 9.7.0          # 交互确认（需输入 yes）
./manage.sh docker upgrade v9.7.0 -y      # 跳过确认
```

升级流程：

1. 校验版本格式并规范化为无 `v` 的 tag（`validate_version`）；
2. 检查本地镜像 `docker.elastic.co/kibana/kibana:<tag>` 是否存在（不存在报错并提示 `docker pull`/`docker save`/`docker load`）；
3. 检查外部网络 `es-net` 存在；
4. 交互确认（`-y/--yes` 跳过）；
5. 备份 `02-docker/docker-compose.yml` 为 `docker-compose.yml.bak-时间戳`；
6. 用 awk 仅替换 `kibana` 服务的 `docker.elastic.co/kibana/kibana:` 镜像 tag（保留注释与其他配置），并验证替换结果；
7. `docker compose up -d --no-deps --force-recreate kibana` 重建容器（卷 `kibana-data` 保留）；
8. 等待容器 `kibana` healthy（最多 300 秒）→ 校验 `/api/status` available（最多 90 秒）；
9. 输出 Kibana 与 ES 版本兼容性提示与回滚方式。

### 9.2 版本兼容性（重要）

- **升级前先确认 Elasticsearch 集群健康与版本匹配**：`curl -fsS http://127.0.0.1:9200/_cluster/health`（status 非 red）、`curl -fsS http://127.0.0.1:9200/` 查看 ES 版本；
- Kibana 与 Elasticsearch 的版本需遵循 Elastic 官方兼容矩阵：**通常要求同主版本，且 Kibana 版本不应高于所连接的 Elasticsearch 版本**；升级 Elastic Stack 时建议**先升级 Elasticsearch、确认集群健康后再升级 Kibana**；
- 本方案默认配对为 Elasticsearch 9.6.0 + Kibana 9.6.0；若只把 Kibana 升到较新版本而 ES 仍为 9.6.0，务必先按官方兼容矩阵确认，必要时同步升级 ES；
- 升级完成后可执行 `./manage.sh docker verify` 复验 `/api/status` 与容器到 ES 的连通性。

### 9.3 回滚

升级脚本会保留 compose 备份 `.bak-时间戳`：

```bash
cd kibana/02-docker
cp -a docker-compose.yml.bak-<时间戳> docker-compose.yml
docker compose up -d --no-deps --force-recreate kibana
cd .. && ./manage.sh docker verify
```

- 回滚前需确保旧镜像 `docker.elastic.co/kibana/kibana:<旧tag>` 仍在本地（升级时未删除旧镜像即可直接回滚；若已清理需重新 `docker load` 旧镜像）；
- 数据卷 `kibana-data` 在升级/回滚中均保留；跨较大版本升级前建议先备份卷数据（见 `02-docker/README.md` 第 8 节）。

## 10. 配置说明与安全

### 10.1 compose 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `SERVER_NAME` | `kibana` | Kibana `server.name` |
| `SERVER_HOST` | `"0.0.0.0"` | 容器内监听地址；由 compose 端口映射对外暴露 5601 |
| `ELASTICSEARCH_HOSTS` | `'["http://elasticsearch:9200"]'` | **必须为 JSON 数组字符串**（YAML 单引号保留内部双引号），指向 `es-net` 内的 ES |
| `TELEMETRY_ENABLED` | `"false"` | 关闭遥测，离线环境友好 |

其余固定项：镜像 `docker.elastic.co/kibana/kibana:9.6.0`、`container_name/hostname: kibana`、`restart: unless-stopped`、`ports: "5601:5601"`、卷 `kibana-data:/usr/share/kibana/data`、外部网络 `es-net`。

### 10.2 安全说明（红线）

- **演练默认无认证**：本方案默认对接 `xpack.security.enabled: false` 的 ES 单机 Docker，Kibana 侧无认证即可访问 `/api/status` 与 Web UI，**仅限隔离内网/测试环境演练**；
- **严禁将 `5601`/`9200` 暴露到公网或不可信网络**：`5601` 仅建议对运维网段开放；`9200` 由 ES 侧限制来源；建议通过防火墙/安全组限制源 IP 网段；
- **生产必须开启 Elasticsearch security 与 TLS**：
  - ES 启用 `xpack.security.enabled: true`、HTTP/transport TLS、强口令用户与最小权限角色（RBAC）；
  - Kibana 侧在 compose/受控配置中设置：
    - `ELASTICSEARCH_HOSTS` 改为 HTTPS，例如 `'["https://elasticsearch:9200"]'`（如为多节点写成 JSON 数组）；
    - 配置 `ELASTICSEARCH_USERNAME` / `ELASTICSEARCH_PASSWORD`（如使用 `kibana_system` 内置用户）**或** service account token（`ELASTICSEARCH_SERVICEACCOUNT_TOKEN`）；
    - 配置 ES CA 证书（如 `ELASTICSEARCH_SSL_CERTIFICATEAUTHORITIES`，证书以只读卷挂载）；
    - 按官方文档配置 Kibana 自身安全/加密密钥、登录认证（ES 用户/RBAC 或 SSO）与访问控制；
  - 示例（仅片段，凭据请通过受控 `.env`/Docker secret/外部密钥管理注入，**禁止明文提交仓库**）：

    ```yaml
    environment:
      SERVER_NAME: kibana
      SERVER_HOST: "0.0.0.0"
      ELASTICSEARCH_HOSTS: '["https://elasticsearch:9200"]'
      ELASTICSEARCH_USERNAME: "kibana_system"
      ELASTICSEARCH_PASSWORD: "${KIBANA_ES_PASSWORD}"
      ELASTICSEARCH_SSL_CERTIFICATEAUTHORITIES: "/usr/share/kibana/config/certs/es-ca.crt"
    ```

- **防火墙按需放行**（仅运维网段）：

  ```bash
  # CentOS/RHEL（示例：仅放行 192.168.40.0/24）
  firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.40.0/24" port port="5601" protocol="tcp" accept'
  firewall-cmd --reload
  # Ubuntu
  ufw allow from 192.168.40.0/24 to any port 5601 proto tcp
  ```

- 不要将 Docker socket、ES 凭据或 Kibana 加密密钥硬编码到仓库；生产变更前先在测试环境验证。

## 11. 后台日志 ERROR/WARN 说明（非故障）

内网演练环境（ES 关闭 security、关闭 ML/推断端点）下，Kibana 启动日志中可能出现后台 ERROR/WARN，例如：

- `plugins.securitySolution.threatIntel ... Inference endpoint not found [.elser-2-elasticsearch]`：安全解决方案的威胁情报后台任务尝试查找 ELSER 推断端点 `.elser-2-elasticsearch`，但测试环境 ES 已关闭 ML/推断能力且未部署该端点；
- `entityAnalytics.migration` 相关 ERROR/WARN：实体分析等后台任务初始化/迁移过程中因功能关闭或无认证环境产生的告警；
- 其他与安全/ML/遥测相关的后台告警。

实测结论：**这些后台日志不影响 `/api/status` 的 overall `level=available`**，Kibana 可正常提供 UI/API 访问与 ES 联调；测试已验证约 22 秒可访问且 `GET /api/status` 返回 HTTP 200 / `level=available`。

处理建议：

- 巡检时以 `/api/status` overall 状态与 `./manage.sh docker verify` 为准，可忽略上述后台噪声；
- 如日志量影响排查，可在评估后按目标版本文档在 Kibana 侧按需禁用相关安全/威胁情报功能（对应 `xpack.*.enabled` 等配置，具体键名与效果以官方文档/实测为准），或在日志收集侧过滤；
- 如按生产方案开启 ES security/TLS 并配置 ML/推断端点，相关功能可按需恢复。

## 12. 常见问题（FAQ）

- **部署时报 `未找到 Docker 网络 es-net`**：Kibana 方案必须复用 ES 单机 Docker 创建的外部网络 `es-net`。请先部署 ES 单机 Docker：

  ```bash
  cd ../elasticsearch && ./manage.sh docker deploy
  # 或（仓库根目录）：cd elasticsearch && ./manage.sh docker deploy
  # 或直接：cd elasticsearch/02-docker && docker compose up -d
  docker network inspect es-net       # 确认网络存在，且 elasticsearch 容器在 es-net 中
  ```

  不要手工 `docker network create es-net` 绕过（ES compose 会以同名显式网络管理）；若 ES 已在运行但网络缺失，请重新部署 ES 单机 Docker。

- **ES 未启动时 Kibana 报错 / `/api/status` 非 available**：Kibana 启动时会连接 `http://elasticsearch:9200`；ES 未运行、`elasticsearch` 容器不在 `es-net`、或 ES security 配置不匹配时，Kibana 日志会出现连接失败/认证失败，`/api/status` 可能为 degraded/unavailable。先启动并确认 ES：

  ```bash
  curl -fsS http://127.0.0.1:9200/_cluster/health
  docker exec kibana curl -fsS http://elasticsearch:9200/
  docker logs --tail 100 kibana
  ```

  ES 恢复后等待 Kibana 重试收敛；必要时 `./manage.sh docker restart` 并复查 `./manage.sh docker verify`。

- **容器 healthy 但页面打不开**：healthcheck 只表示容器内 `/api/status` 返回 `level=available`。请在宿主机确认 `curl -fsS http://127.0.0.1:5601/api/status`，再检查：浏览器访问的是宿主机可达 IP 而非容器 IP、`5601` 端口映射存在（`docker compose ps`）、防火墙/安全组已对运维网段放行 `5601/tcp`、宿主机代理/浏览器代理未拦截；若经反向代理，需按官方文档配置 `server.basePath`/`server.rewriteBasePath` 并支持长连接/WebSocket。

- **中文浏览器访问**：Kibana 9.6 页面界面默认为英文，中文浏览器/中文系统环境不影响访问与功能；若浏览器打不开，按上一条检查 IP/端口/防火墙/代理。不要通过会改写路径的前缀代理直接访问，除非已正确配置 `server.basePath`。使用 `curl` 验证返回 JSON 属正常（`/api/status` 是 API，不是 Web 页面），浏览器应访问 `http://<宿主机IP>:5601`。

- **内存占用**：Kibana 基于 Node.js，启动后常驻内存通常为数百 MB 至 1GB 以上（随使用量/功能插件变化）；与 ES 同机运行时需叠加 ES 堆（演练默认 `512m`）。建议宿主机预留至少 2GB 可用内存；内存不足会表现为启动很慢、healthcheck 超时或容器 OOM。可用 `docker stats kibana` 观察实际占用。

- **清理容器与数据：`docker compose down` 与 `down -v` 的区别**：

  ```bash
  cd kibana/02-docker
  docker compose down        # 删除 kibana 容器；保留数据卷 kibana-data；外部网络 es-net 不受影响
  docker compose down -v     # 额外删除数据卷 kibana-data（Kibana 保存对象/配置/缓存清空）；es-net 仍保留（external 网络不由此 compose 删除）
  ```

  清理 Kibana 不会停止/删除 ES 或 `es-net`；在 ES/Kibana 运行期间不要手工 `docker network rm es-net`。若只需停止，`docker compose stop` 或 `./manage.sh docker stop`。

- **修改 ES 地址（`ELASTICSEARCH_HOSTS`）**：编辑 `02-docker/docker-compose.yml` 中的 `ELASTICSEARCH_HOSTS`，保持 **JSON 数组字符串**格式（外层单引号保留内部双引号），例如：

  ```yaml
  ELASTICSEARCH_HOSTS: '["https://es1:9200","https://es2:9200"]'
  ```

  修改后重建容器：`docker compose up -d --force-recreate kibana`；若改为 HTTPS/认证，同时增加 `ELASTICSEARCH_USERNAME`/`ELASTICSEARCH_PASSWORD`（或 service account token）与 CA 证书配置。若新 ES 不在 `es-net`，还需把 Kibana 接入对应网络（修改 `networks`）或改为可达地址；`03-cluster` 的 `es-cluster-net` 与 `es-net` 不同，不能仅改地址而不加网络。

- **后台日志出现 `threatIntel` / `.elser-2-elasticsearch` / `entityAnalytics.migration` 等 ERROR/WARN**：演练环境关闭 ML/推断端点/无认证导致，不影响 `/api/status` overall `available`，可忽略或按需禁用相关功能，详见第 11 节。

- **容器一直 starting / unhealthy**：`docker logs --tail 100 kibana` 查看；首次启动约 22 秒可访问，healthcheck `start_period=60s`、`interval=15s`、`retries=20`；若一直不 healthy，检查 `5601` 是否被其他进程占用、ES 是否可达、宿主机内存是否充足；`./manage.sh docker deploy` 等待上限 300 秒，超时会打印 `docker logs --tail 100 kibana` 提示。

- **`es-net` 被删除 / 重建 ES 后 Kibana 联调失败**：重新启动 ES 单机 Docker 创建 `es-net` 与 `elasticsearch` 容器；Kibana 容器若已停止于旧网络，执行 `cd kibana/02-docker && docker compose up -d --force-recreate kibana` 重新加入 `es-net`，再 `./manage.sh docker verify`。若仅重启了 ES 容器，Kibana 通常可自动重连；否则重启 Kibana。

- **升级提示本地未找到镜像**：`./manage.sh docker upgrade <版本>` 要求本地已有 `docker.elastic.co/kibana/kibana:<版本>`；离线环境先在有网机器 `docker pull ... && docker save -o kibana-<版本>.tar ...`，离线机 `docker load -i kibana-<版本>.tar` 后重试。升级前先确认 ES 版本/健康与兼容性。

- **Kibana 与 ES 版本不一致**：本方案默认 ES 9.6.0 + Kibana 9.6.0。Kibana 版本不应高于所连接的 ES 版本，升级顺序建议先 ES 后 Kibana；跨版本以 Elastic 官方兼容矩阵为准。详见第 9.2 节。

- **离线环境是否访问外网 / 遥测**：镜像已本地加载，`TELEMETRY_ENABLED: "false"` 关闭遥测；Kibana 仅通过 `es-net` 访问内网 ES，不依赖外网。日志中的后台任务告警不影响可用性。

- **同机部署 ES 与 Kibana 出现 orphan 警告（`Found orphan containers ([elasticsearch]) for this project`）**：旧版 compose 未显式固定项目名时，ES 与 Kibana 的 compose 都在 `02-docker` 目录下，会被 Compose 视为同一项目；当前 compose 已分别显式固定顶层 `name: es-single` / `name: kibana`，更新后重新 `docker compose up -d` 即可消除，两个项目独立运行互不影响。

## 13. 参数速查

| 项 | 默认值 | 位置 |
| --- | --- | --- |
| Kibana 版本 / 镜像 | `9.6.0` / `docker.elastic.co/kibana/kibana:9.6.0` | `02-docker/docker-compose.yml`、`manage.sh` |
| 容器名 / 主机名 / 服务名 | `kibana` / `kibana` / `kibana` | `02-docker/docker-compose.yml` |
| 宿主机端口 | `5601`（`5601:5601`） | `02-docker/docker-compose.yml` |
| 外部网络 | `es-net`（`external: true`，`name: es-net`） | `02-docker/docker-compose.yml` |
| Compose 项目名 | `kibana`（顶层 `name:`，与 ES 单机 `es-single` 独立） | `02-docker/docker-compose.yml` |
| 数据卷 | `kibana-data` → `/usr/share/kibana/data` | `02-docker/docker-compose.yml` |
| ES 依赖 | 容器/主机名 `elasticsearch`，`http://elasticsearch:9200`，端口 9200 | 由 `elasticsearch/02-docker` 提供 |
| 环境变量 | `SERVER_NAME=kibana`、`SERVER_HOST=0.0.0.0`、`ELASTICSEARCH_HOSTS='["http://elasticsearch:9200"]'`、`TELEMETRY_ENABLED=false` | `02-docker/docker-compose.yml` |
| healthcheck | `curl -fsS http://127.0.0.1:5601/api/status \| grep -q '"level":"available"'`；`15s/10s/20/60s` | `02-docker/docker-compose.yml` |
| 等待超时 | healthy 300s；`/api/status` available 90s | `manage.sh`（可用 `KIBANA_WAIT_TIMEOUT` / `KIBANA_API_WAIT_TIMEOUT` 覆盖） |
| 实测启动时间 | 约 22 秒可访问 `/api/status`（离线冒烟测试） | 测试报告 |

## 14. 更多文档

- Docker 单机部署详情：[`02-docker/README.md`](02-docker/README.md)
- 测试报告（Kafka + ES + Kibana 联调）：[`../docs/kafka-es-kibana-test-report.md`](../docs/kafka-es-kibana-test-report.md)
- Elasticsearch 单机 Docker 方案：[`../elasticsearch/README.md`](../elasticsearch/README.md)
