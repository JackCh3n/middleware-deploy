# Apache Kafka 4.4.0 Docker 单机形态（02-docker）

本目录用 Compose V2 部署单节点 Kafka 4.4.0（KRaft 模式，无 ZooKeeper），固定镜像 `apache/kafka:4.4.0`、容器名 `kafka`，数据持久化到命名卷 `kafka-data`，网络 `kafka-net`。

## 1. 镜像与端口

- 镜像：`apache/kafka:4.4.0`（官方镜像，基于 `eclipse-temurin:25-jre-alpine`，入口 `/etc/kafka/docker/run`）
- 官方镜像启动时自动按 `KAFKA_*` 环境变量生成配置并完成 KRaft format；
- **Kafka 4.4 官方镜像只支持静态 voters**，因此必须设置 `KAFKA_CONTROLLER_QUORUM_VOTERS`：
  - 单机固定 `1@localhost:9093`；
  - 固定 `CLUSTER_ID=5L6g3nShT-eMCtK--X86sw`（修改后需与数据卷状态匹配，见第 6 节）；
- 端口：

| 端口 | 位置 | 用途 |
| --- | --- | --- |
| `9092` | 宿主机 → 容器 `9092` | 客户端 PLAINTEXT 入口（`ports: "9092:9092"`） |
| `9093` | 容器内，**不映射宿主机** | KRaft 控制器 CONTROLLER 监听（仅容器内部使用） |
| 数据卷 `kafka-data` | 挂载 `/var/lib/kafka/data` | KRaft 元数据 + 消息日志 |

- healthcheck 使用镜像内 Kafka 4.4 新工具 `/opt/kafka/bin/kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092`，**不依赖 curl**；`kafka-broker-api-versions.sh` 已废弃会告警，不要使用。
- 默认关闭自动创建 topic（`KAFKA_AUTO_CREATE_TOPICS_ENABLE=false`），`KAFKA_NUM_PARTITIONS=1`；单机内部主题副本/最小 ISR 均为 1，`KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0`，堆内存 `-Xms512m -Xmx512m`。

## 2. 启动

前置：Docker 已运行，Docker Compose V2（`docker compose`）可用，本地已有镜像 `apache/kafka:4.4.0`（联网机器会自动拉取，离线机器先导入，见第 4 节）。

```bash
cd kafka/02-docker
docker compose up -d
docker compose ps          # STATUS 应为 Up (healthy)
docker compose logs -f kafka
```

`docker-compose.yml` 中 `KAFKA_ADVERTISED_LISTENERS` 为 `PLAINTEXT://${KAFKA_ADVERTISE_HOST:-127.0.0.1}:9092`，默认只供本机客户端访问；远程访问改法见第 5 节。

## 3. 验证

```bash
# 容器状态与镜像版本
docker compose ps
docker exec kafka /opt/kafka/bin/kafka-topics.sh --version          # 应输出 4.4.0
docker exec kafka /opt/kafka/bin/kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092

# KRaft metadata quorum（应包含 ClusterId / LeaderId / CurrentVoters）
docker exec kafka /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server 127.0.0.1:9092 describe --status

# topic 创建 -> produce -> consume -> 删除
TOPIC="kafka-verify-$(date +%Y%m%d%H%M%S)"
docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
  --create --topic "${TOPIC}" --partitions 1 --replication-factor 1
printf '%s\n' 'hello-kafka-4.4.0' | docker exec -i kafka /opt/kafka/bin/kafka-console-producer.sh \
  --bootstrap-server 127.0.0.1:9092 --topic "${TOPIC}"
docker exec kafka /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server 127.0.0.1:9092 \
  --topic "${TOPIC}" --from-beginning --max-messages 1 --timeout-ms 15000
docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
  --delete --topic "${TOPIC}"
```

或使用统一入口：

```bash
cd kafka
./manage.sh docker deploy
./manage.sh docker verify
./manage.sh docker status
```

说明：

- 消费时出现的 `KIP-848` 提示是正常告警，可忽略（或重定向 `2>/dev/null`）；
- 容器内 HEALTHCHECK 通过后，metadata quorum 通常已就绪；若刚启动瞬间 CLI 报 metadata 未就绪，等待数秒重试即可；
- 从宿主机（非容器）使用 Kafka CLI 时，bootstrap 填 `127.0.0.1:9092`（前提：advertise 为 127.0.0.1）。

## 4. 离线导入（无外网机器）

有网机器：

```bash
docker pull apache/kafka:4.4.0
docker save -o kafka-4.4.0.tar apache/kafka:4.4.0
```

把 `kafka-4.4.0.tar` 拷贝到目标机器后：

```bash
docker load -i kafka-4.4.0.tar
docker images | grep 'apache/kafka'    # 应存在 apache/kafka 4.4.0
cd kafka/02-docker
docker compose up -d
```

`docker-compose.yml` 使用固定 tag `apache/kafka:4.4.0`，禁止使用 `latest`；离线导入后 `docker compose up -d` 直接使用本地镜像，不访问外网。

## 5. 远程访问（修改 advertise 地址）

默认 `KAFKA_ADVERTISE_HOST=127.0.0.1`，其他机器上的客户端即使能连上 `宿主机IP:9092`，也会拿到 broker 返回的 `127.0.0.1:9092` 导致后续元数据请求失败。远程访问需将 advertise 改为**客户端可达的宿主机 IP/域名**（不要填 `0.0.0.0`）：

```bash
cd kafka/02-docker
# 方式 A：命令行临时传入 compose 变量
KAFKA_ADVERTISE_HOST=192.168.40.100 docker compose up -d --force-recreate

# 方式 B：写入同目录 .env 文件（docker compose 自动读取）
echo 'KAFKA_ADVERTISE_HOST=192.168.40.100' > .env
docker compose up -d --force-recreate

# 确认容器内环境变量已生效
docker exec kafka env | grep KAFKA_ADVERTISED_LISTENERS
```

同时按需放行宿主机防火墙 `9092/tcp`（仅对可信客户端网段开放）：

```bash
# CentOS
firewall-cmd --permanent --add-port=9092/tcp && firewall-cmd --reload
# Ubuntu
ufw allow from 192.168.40.0/24 to any port 9092 proto tcp
```

说明：

- `KAFKA_ADVERTISE_HOST` 是 Compose 插值变量（在 compose 解析时替换到环境变量中），不是容器运行时 env，修改后必须重建容器（`--force-recreate`）；
- 已有数据卷时修改 advertise 只更新配置，不会重新 format；`CLUSTER_ID` 保持不变；
- 控制器端口 `9093` 未映射宿主机，无需也无法从宿主机直接访问；单机不需要暴露它。

## 6. 数据、重置与升级

- **保留数据停止**：`docker compose down`（删除容器/网络，保留卷 `kafka-data`）；
- **清空数据重置**：`docker compose down -v`（连同 `kafka-data` 一起删除），再 `docker compose up -d` 会按固定 `CLUSTER_ID` 重新 format 全新的 KRaft 存储；
- 不要手工删除卷内部分文件；如需保留数据请定期备份卷（停止容器后复制卷内容或使用 `docker run --rm -v kafka-data:/data ... tar`）；
- 升级：使用 `./manage.sh docker upgrade <版本> -y`（如 `4.5.0` / `v4.5.0`），要求目标镜像已 `docker load` 到本地；脚本会备份 `docker-compose.yml` 为 `.bak-时间戳`、替换镜像 tag、`docker compose up -d --no-deps --force-recreate kafka` 并等待 healthy；跨版本升级后按需执行 KRaft 元数据升级（见 `../README.md` 升级章节）。

## 7. 安全说明（重要）

- 默认配置为 **PLAINTEXT 明文、无认证、无 ACL**：任何能访问宿主机 `9092` 的客户端都可以生产/消费消息、创建/删除 topic，甚至执行管理操作；
- 默认**没有密码**；不要将 `9092` 直接暴露到公网或不可信网络，建议仅监听内网地址/通过防火墙限制来源网段（如仅允许应用服务器网段）；
- 生产环境必须启用 **SASL 认证（SCRAM/PLAIN/GSSAPI 等）与 TLS/SSL 加密**，并配置 Kafka ACL：
  - 在 compose 中调整 `KAFKA_LISTENERS`、`KAFKA_ADVERTISED_LISTENERS`、`KAFKA_LISTENER_SECURITY_PROTOCOL_MAP`；
  - 挂载证书/密钥文件（只读），设置对应的 `KAFKA_SSL_*` / `KAFKA_SASL_*` 等环境变量；
  - 如使用 SASL 用户名密码，请使用强口令并通过 Docker secrets/受控 `.env` 管理，避免把明文密码提交进版本库；
- 控制器 `9093` 未映射宿主机，减少直接暴露面；如改为多机部署，需单独限制 `9093` 仅允许集群节点互访。

## 8. 常见问题

- **容器一直 starting / unhealthy**：`docker logs --tail 100 kafka` 查看；首次启动 JVM + format 约需数秒到数十秒；检查 `9092` 是否被其他进程占用；
- **healthcheck 报错找不到 curl**：本方案 healthcheck 已改为镜像内 `kafka-cluster.sh`，不需要 curl；
- **`CLUSTER_ID` 改坏了**：已有数据卷中的 `meta.properties` 记录了原 cluster id，修改 `CLUSTER_ID` 后与数据不一致会导致启动失败；恢复原值，或 `docker compose down -v` 后重新启动；
- **客户端连不上/元数据请求失败**：优先检查 `KAFKA_ADVERTISE_HOST` 是否为客户端可达 IP；容器内 `KAFKA_ADVERTISED_LISTENERS` 默认 `127.0.0.1`；
- **与 03-cluster 同机部署**：两者都占用宿主机 `9092`，不要同时启动；网络名 `kafka-net` 与 `kafka-cluster-net` 已区分。
