# Apache Kafka 4.4.0 3 节点 KRaft 集群（03-cluster）

本目录提供可直接执行的 Kafka 4.4.0 集群方案：**单机多容器演示形态**（`kafka1` / `kafka2` / `kafka3`，每个节点一个 combined 容器 + 独立数据卷），以及可落地到生产的**多机（每台一节点）改法**。三节点同时承担 broker 与 controller 角色，使用 KRaft 静态 voters，无 ZooKeeper。

## 1. 架构

```text
                 ┌──────────────────── 宿主机（单机演示，Docker Compose V2）────────────────────┐
                 │                                                                              │
  客户端 ────────┼──▶ 127.0.0.1:9092(kafka1) / :9094(kafka2) / :9096(kafka3)   EXTERNAL PLAINTEXT  │
                 │                                                                              │
                 │   docker network: kafka-cluster-net（bridge，服务名/Hostname DNS 互解）        │
                 │                                                                              │
                 │   ┌─────────────┐     ┌─────────────┐     ┌─────────────┐                    │
                 │   │ kafka1      │     │ kafka2      │     │ kafka3      │                    │
                 │   │ node.id=1   │     │ node.id=2   │     │ node.id=3   │                    │
                 │   │ broker+ctrl │◀───▶│ broker+ctrl │◀───▶│ broker+ctrl │                    │
                 │   │ INTERNAL    │     │ INTERNAL    │     │ INTERNAL    │                    │
                 │   │  29092      │     │  29092      │     │  29092      │                    │
                 │   │ CONTROLLER  │     │ CONTROLLER  │     │ CONTROLLER  │                    │
                 │   │  9093       │     │  9093       │     │  9093       │                    │
                 │   │ EXTERNAL    │     │ EXTERNAL    │     │ EXTERNAL    │                    │
                 │   │  9092       │     │  9092       │     │  9092       │                    │
                 │   └──────┬──────┘     └──────┬──────┘     └──────┬──────┘                    │
                 │          │                   │                   │                           │
                 │    kafka1-data         kafka2-data          kafka3-data   （各 1 个独立卷）    │
                 │          └───────────────────┼───────────────────┘                           │
                 │                  KRaft 静态 voters（3 节点） + 固定 CLUSTER_ID                  │
                 └──────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 三节点使用**完全一致**的静态 voters：
  `KAFKA_CONTROLLER_QUORUM_VOTERS=1@kafka1:9093,2@kafka2:9093,3@kafka3:9093`
  以及固定 `CLUSTER_ID=5L6g3nShT-eMCtK--X86sw`（官方 4.4 镜像仅支持静态 voters，启动时自动 format）；
- 每节点三个 listener：
  - `INTERNAL` 容器内 `29092`：broker 间通信，advertise `kafkaN:29092`，`KAFKA_INTER_BROKER_LISTENER_NAME=INTERNAL`；
  - `CONTROLLER` 容器内 `9093`：KRaft 控制器，`KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER`，**不映射宿主机**；
  - `EXTERNAL` 容器内 `9092`：客户端入口，advertise `${KAFKA_EXTERNAL_HOST:-127.0.0.1}:<宿主机端口>`；
- 集群副本默认值：`KAFKA_DEFAULT_REPLICATION_FACTOR=3`、`KAFKA_MIN_INSYNC_REPLICAS=2`；
  内部主题（`__consumer_offsets`、事务状态、Share Group 状态）副本 3 / 最小 ISR 2；
  `KAFKA_NUM_PARTITIONS=3`、`KAFKA_AUTO_CREATE_TOPICS_ENABLE=false`、`KAFKA_HEAP_OPTS=-Xms512m -Xmx512m`；
- 健康检查使用镜像内 `/opt/kafka/bin/kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092`；
- **3 节点控制器多数派为 2**，停 1 个节点仍可读写（`min.insync.replicas=2` 允许 2 个副本确认）；其余 2 节点可自动继续服务。

## 2. 端口与卷规划

| 节点 | 容器名 / hostname | 容器内 INTERNAL | 容器内 CONTROLLER | 容器内 EXTERNAL | 宿主机入口 | 数据卷 |
| --- | --- | --- | --- | --- | --- | --- |
| kafka1 | `kafka1` | 29092 | 9093（不映射） | 9092 | **9092** | `kafka1-data` |
| kafka2 | `kafka2` | 29092 | 9093（不映射） | 9092 | **9094** | `kafka2-data` |
| kafka3 | `kafka3` | 29092 | 9093（不映射） | 9092 | **9096** | `kafka3-data` |

- 网络：`kafka-cluster-net`（`name: kafka-cluster-net`，bridge）；
- 宿主机外部入口：`9092` / `9094` / `9096`（均映射到对应容器 `9092`，advertise 默认 `127.0.0.1`）；
- 控制器端口 `9093` 仅存在于容器网络内（`kafkaN:9093`），不映射宿主机；
- 内部监听 `29092` 仅用于容器间 broker 通信，不映射宿主机；
- 未设置 `offsets.topic.min.insync.replicas`（该配置不存在，设置会启动失败），内部主题 ISR 由 `KAFKA_TRANSACTION_STATE_LOG_MIN_ISR` 等独立控制。

## 3. 部署与验证

前置：Docker 服务可用、Docker Compose V2、本地已有镜像 `apache/kafka:4.4.0`。离线机器先导入镜像：

```bash
docker load -i kafka-4.4.0.tar
docker images | grep 'apache/kafka'
```

一键部署：

```bash
cd kafka/03-cluster
bash deploy.sh
```

`deploy.sh` 流程：

1. 检查 `docker`、Compose V2、`docker-compose.yml` 与本地镜像（缺失时提示先 `docker load`）；
2. `docker compose up -d` 拉起 `kafka1` / `kafka2` / `kafka3`；
3. 依次等待三个容器 `running + healthy`（默认 `WAIT_TIMEOUT=180` 秒）；
4. 等待集群就绪（默认 `CLUSTER_TIMEOUT=180` 秒）：
   - `kafka-metadata-quorum.sh --bootstrap-server kafka1:29092 describe --status` 中 `CurrentVoters` 为 3 个且 `LeaderId` 非空；
   - `kafka-cluster.sh api-versions --bootstrap-server kafka1:29092` 输出包含 `kafka1`/`kafka2`/`kafka3` 三个 broker 且均为 `isFenced: false`；
5. 调用 `verify.sh` 完成 topic 创建、ISR 校验、跨节点读写与删除；
6. 打印宿主机端口、容器内验证命令与清理方式。

集群验证：

```bash
bash verify.sh
```

`verify.sh` 验证内容：

1. 三个容器均为 `running` 且 `healthy`；
2. `kafka-metadata-quorum.sh ... describe --status`：`CurrentVoters=3`、`LeaderId` 非空；
3. `kafka-cluster.sh api-versions`：`kafka1/kafka2/kafka3` 三个 broker 存在且 `isFenced: false`；
4. 创建测试 topic `kafka-verify-<时间戳>`（`--partitions 3 --replication-factor 3`），`--describe` 校验 `PartitionCount=3`、`ReplicationFactor=3`、3 个分区 `ISR` 均为 3；
5. 向 `kafka1:29092` produce 3 条消息，从 `kafka3:29092` consume 3 条并核对数量/内容；
6. 删除测试 topic；失败时通过 `trap` 尽力清理测试 topic 与临时文件。

所有验证命令均通过 `docker exec kafka1 /opt/kafka/bin/...` 在容器内执行（bootstrap 使用 `kafka1:29092` 等内部地址），宿主机无需安装 Kafka CLI；脚本对 CLI 调用设置 `timeout` 与等待循环，避免 Java CLI 在异常 DNS 环境下长时间卡住。

手工验证示例：

```bash
docker exec kafka1 /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server kafka1:29092 describe --status
docker exec kafka1 /opt/kafka/bin/kafka-cluster.sh api-versions --bootstrap-server kafka1:29092
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 --list
```

## 4. 故障演练（停 kafka3 仍可读写 / 恢复）

集群为 3 节点 3 副本，`min.insync.replicas=2`。停掉 `kafka3` 后，剩余 `kafka1`、`kafka2` 仍满足 KRaft 控制器多数派（2/3），且分区仍有 2 个副本在线，可继续生产（`acks=all` 需要 2 个在线副本确认）与消费。建议先建 topic 并确认 ISR=3 后再停节点，避免在停节点瞬间创建 topic 受过渡状态影响：

```bash
cd kafka/03-cluster

# 1) 演练前准备：创建 3 分区 3 副本 topic 并确认 ISR=3
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 \
  --create --topic fault-drill --partitions 3 --replication-factor 3
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 \
  --describe --topic fault-drill

# 2) 停止 kafka3（等价于：cd kafka && ./manage.sh cluster node-stop kafka3）
docker stop -t 60 kafka3

# 3) 等待控制器感知节点下线、ISR 收敛为 2（通常数秒~数十秒；可重试 describe 观察 Isr 列）
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 \
  --describe --topic fault-drill
docker exec kafka1 /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server kafka1:29092 describe --status

# 4) 剩余节点仍可写入（kafka1）和读取（kafka2）；acks=all + min.insync=2 应成功
printf '%s\n' 'fault-drill-after-kafka3-down' | docker exec -i kafka1 \
  /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server kafka1:29092 \
  --topic fault-drill --producer-property acks=all
docker exec kafka2 /opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server kafka2:29092 --topic fault-drill \
  --from-beginning --max-messages 1 --timeout-ms 20000

# 5) 恢复 kafka3（等价于：cd kafka && ./manage.sh cluster node-start kafka3）
docker start kafka3
# 等待 kafka3 healthy 且 ISR 回到 3（可在几秒后重试 describe）
until [ "$(docker inspect -f '{{.State.Health.Status}}' kafka3 2>/dev/null || echo starting)" = "healthy" ]; do sleep 2; done
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 \
  --describe --topic fault-drill
# 集群恢复后重新跑完整验证（应再次全部通过）
bash verify.sh

# 6) 清理演练 topic
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 \
  --delete --topic fault-drill
```

说明：

- 停节点后 `verify.sh` 的“三容器 healthy”检查会失败、`manage.sh cluster status` 会提示异常，这是预期行为（设计为要求三节点全部健康）；请用上述剩余节点手工验证读写；
- 如果立即写入遇到 `NOT_ENOUGH_REPLICAS`，说明 ISR 尚未从 3 收敛到 2（或仍含已下线副本），等待 `Isr` 列变为 2 个副本后重试即可；
- 恢复 `kafka3` 后 ISR 会自动追上并回到 3；`./manage.sh cluster node-start kafka3` 会等待 healthy 且集群恢复 3 broker/leader。

## 5. 多机生产部署改法（每台一节点）

单机多容器形态仅用于演示；生产建议 3 台独立主机各跑一个 combined 节点，例如 `192.168.40.11/12/13`：

1. **每台主机只部署一个节点**：复制 `docker-compose.yml` 并按主机修改为单服务（或在三台机器分别只保留对应 `kafkaN` 服务、`node.id=1/2/3`、各自数据卷与端口）；每台主机本地磁盘持久化数据卷；
2. **不再依赖 Docker DNS 的 `kafkaN` 主机名**，改用主机 IP 作为 listener 地址。推荐每节点统一为单 PLAINTEXT 监听器（更简单）：

   ```yaml
   ports:
     - "9092:9092"      # 客户端入口
     - "9093:9093"      # KRaft 控制器（仅集群三节点之间放通）
   environment:
     KAFKA_NODE_ID: "1"                 # 三台分别为 1 / 2 / 3
     KAFKA_PROCESS_ROLES: "broker,controller"
     KAFKA_LISTENERS: "PLAINTEXT://:9092,CONTROLLER://:9093"
     KAFKA_ADVERTISED_LISTENERS: "PLAINTEXT://${KAFKA_EXTERNAL_HOST}:9092"
     KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT"
     KAFKA_INTER_BROKER_LISTENER_NAME: "PLAINTEXT"
     KAFKA_CONTROLLER_LISTENER_NAMES: "CONTROLLER"
     KAFKA_CONTROLLER_QUORUM_VOTERS: "1@192.168.40.11:9093,2@192.168.40.12:9093,3@192.168.40.13:9093"
     CLUSTER_ID: "5L6g3nShT-eMCtK--X86sw"
     KAFKA_LOG_DIRS: "/var/lib/kafka/data"
     KAFKA_DEFAULT_REPLICATION_FACTOR: "3"
     KAFKA_MIN_INSYNC_REPLICAS: "2"
     KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR: "3"
     KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR: "3"
     KAFKA_TRANSACTION_STATE_LOG_MIN_ISR: "2"
     KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR: "3"
     KAFKA_SHARE_COORDINATOR_STATE_TOPIC_MIN_ISR: "2"
     KAFKA_NUM_PARTITIONS: "3"
     KAFKA_AUTO_CREATE_TOPICS_ENABLE: "false"
     KAFKA_HEAP_OPTS: "-Xms512m -Xmx512m"
   ```

   每台主机通过环境变量或 `.env` 设置 `KAFKA_EXTERNAL_HOST=<本机IP>`（如 `192.168.40.11`）；`KAFKA_ADVERTISED_LISTENERS` 必须通告客户端可达地址，不要填 `0.0.0.0` 或容器内网地址；
3. **端口放通**：三台主机之间放通 `9093/tcp`（控制器选举/元数据，**仅集群节点网段**）；客户端网段放通 `9092/tcp`；如保留演示版双 listener，则还需放通/映射 `29092` 并把 voters 与 INTERNAL advertised 中的主机名替换为各节点 IP；
4. **三节点参数保持一致**：`CLUSTER_ID`、`KAFKA_CONTROLLER_QUORUM_VOTERS`、副本因子必须一致，`KAFKA_NODE_ID` 必须唯一；`CLUSTER_ID` 与已有数据卷绑定，不要在已有数据的节点上更改；
5. **数据与备份**：每节点数据卷对应本机磁盘（`KAFKA_LOG_DIRS=/var/lib/kafka/data`）；容器重建前备份数据卷；
6. **安全**：生产不要使用默认 PLAINTEXT 无认证；请改为 SASL/TLS，`9093` 严格限制为三节点互访，`9092` 仅对可信客户端开放（详见 `../README.md` 安全章节）。

## 6. 离线部署

有网机器：

```bash
docker pull apache/kafka:4.4.0
docker save -o kafka-4.4.0.tar apache/kafka:4.4.0
```

目标机器（演示单机三节点：只需加载一次镜像；多机生产：每台主机都加载）：

```bash
docker load -i kafka-4.4.0.tar
cd kafka/03-cluster
bash deploy.sh
```

`docker-compose.yml` 每个服务均显式固定 `image: apache/kafka:4.4.0`，不使用 `latest`；`deploy.sh` 在镜像缺失时会提示先执行 `docker load -i kafka-4.4.0.tar`。

## 7. 数据清理

- **演示集群全部清理**（删除三个容器、网络 `kafka-cluster-net`、三个数据卷 `kafka1-data`/`kafka2-data`/`kafka3-data`，数据不可恢复）：

  ```bash
  cd kafka/03-cluster
  bash stop-all.sh
  ```

- 仅停止保留数据：`docker compose down`（不带 `-v`）或 `../manage.sh cluster stop`；
- 重置单个节点数据（谨慎）：先停该节点，删除对应卷（如 `docker volume rm kafka1-data`）再重新启动；单节点数据丢失后可从其余节点副本恢复，但若同时丢失多数派副本会导致数据不可用；
- 多机生产环境：在每台主机执行 `docker compose down`（保留卷）或确认备份后 `docker compose down -v`；
- 清理后重新 `bash deploy.sh` 会按固定 `CLUSTER_ID` 自动 format 全新的 KRaft 存储。

## 8. 常见问题

- **集群只有 2 个节点还能用吗**：3 节点控制器多数派为 2，停 1 个仍可选举 leader 并读写；停 2 个只剩 1 个节点失去多数派（不可写/元数据冻结），需恢复节点；
- **`kafka-metadata-quorum.sh` 输出 `CurrentVoters` 数量不对**：检查三节点 `KAFKA_CONTROLLER_QUORUM_VOTERS` 是否完全一致、`kafka1/kafka2/kafka3` 在 `kafka-cluster-net` 中是否可互解；
- **`kafka-cluster.sh api-versions` 看不到某节点或 `isFenced: true`**：查看该节点日志 `docker logs --tail 100 kafkaN`，确认容器 healthy、`CLUSTER_ID` 一致、数据卷未被其它集群 ID 格式化过；
- **创建 topic 报 `INVALID_REPLICATION_FACTOR`**：集群副本因子上限为 broker 数（演示 3）；请用 `--replication-factor 3` 或更小，不要超过 3；
- **与 02-docker 同机**：演示集群占用宿主机 `9092/9094/9096`，与单机 Docker 的 `9092` 冲突，不要同时启动；
- **宿主机无法访问 `9093`**：控制器端口设计上不映射宿主机，仅在容器网络内通信；多机生产请按第 5 节显式映射并限制来源。
