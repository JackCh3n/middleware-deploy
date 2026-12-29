# Apache Kafka 4.4.0 运维方案总览

本目录提供 Apache Kafka 4.4.0 在 Linux 上的四种落地形态：**裸机单机（systemd）→ Docker 单机 → Docker 3 节点 KRaft 集群 → 裸机二进制 3 节点 KRaft 集群**。所有脚本遵循仓库统一规范：`#!/usr/bin/env bash` + `set -euo pipefail`、中文注释、`[INFO]/[ERROR]` 输出、固定镜像 tag、Compose V2 写法。

> 当前版本：**Apache Kafka 4.4.0**，KRaft 模式（**无 ZooKeeper**，元数据由 Kafka 自身控制器 quorum 管理）。
> 官方下载页：Apache Kafka `https://kafka.apache.org/downloads`；Adoptium Temurin JDK 21 `https://adoptium.net/temurin/releases/?version=21`；Tencent Kona JDK 21 `https://github.com/Tencent/TencentKona-21/releases`。
> 官方二进制包：`kafka_2.13-4.4.0.tgz`（`https://downloads.apache.org/kafka/4.4.0/kafka_2.13-4.4.0.tgz`，SHA256 `5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d`）；**Kafka tgz 为 JVM 包，x86_64 与 ARM64 通用**。
> 运行依赖：Java **17/21/25**（官方支持，推荐 21/25）；缺失或低于 17 时裸机脚本按机器架构（x86_64/aarch64）自动安装 Temurin JDK 21.0.13.1+2 到 `/opt/java/temurin-21`；也支持 **Tencent Kona JDK 21.0.13.1**（OpenJDK 21 发行版）：已有解压目录用 `JAVA_HOME` 指定，或通过 `JAVA_TARBALL=/path/TencentKona*.tar.gz`（放到脚本同目录/`/usr/local/src/` 也可自动发现）安装。
> Docker 镜像：`apache/kafka:4.4.0`（固定 tag，基于 `eclipse-temurin:25-jre-alpine`，入口 `/etc/kafka/docker/run`，数据目录 `/var/lib/kafka/data`）。

## 1. 目录结构

```text
kafka/
├── README.md                          # 本文件：总览、端口、快速开始、升级、安全、FAQ
├── manage.sh                          # 统一运维入口（single|docker|cluster|cluster-binary）
├── 01-standalone/
│   ├── install-kafka.sh               # 裸机一键安装（KRaft 动态 quorum、离线包优先、systemd）
│   ├── server.properties              # 单机 KRaft 配置模板（替换 __ADVERTISE_IP__）
│   ├── kafka.service                  # systemd 服务单元模板
│   └── README.md                      # 裸机安装/离线/参数/验证/卸载/重置
├── 02-docker/
│   ├── docker-compose.yml             # Docker 单机（容器名 kafka，宿主机 9092）
│   └── README.md                      # Docker 单机启动/验证/离线/远程访问/安全
├── 03-cluster/
│   ├── docker-compose.yml             # Docker 3 节点集群（kafka1/kafka2/kafka3，9092/9094/9096）
│   ├── deploy.sh                      # 一键部署 + 等待 healthy/集群就绪 + verify
│   ├── verify.sh                      # 3 容器 / 3 voter / 3 broker / ISR=3 / 跨节点读写
│   ├── stop-all.sh                    # docker compose down -v 清理容器、网络与数据卷
│   └── README.md                      # 集群架构/端口/故障演练/多机生产改法/离线/清理
└── 04-cluster-binary/
    ├── install-kafka-node.sh          # 裸机二进制集群单节点安装（3 台分别执行，静态 voters）
    ├── server.properties              # 集群节点配置模板（__NODE_ID__/__NODE_IP__/__VOTERS__）
    ├── kafka.service                  # systemd 服务单元模板（集群节点）
    ├── verify.sh                      # 3 voter / 3 broker / 3 分区 3 副本 ISR=3 / 跨节点读写
    └── README.md                      # 二进制集群架构/部署/参数/故障演练/升级/FAQ
```

## 2. 四种形态对比与端口表

| 形态 | 目录 | 适用场景 | 部署载体 | 宿主机客户端入口 | 控制器 / 内部端口 |
| --- | --- | --- | --- | --- | --- |
| 裸机单机 | `01-standalone/` | 物理机/虚机单节点，生产单节点或作为集群成员 | systemd 服务 `kafka`，`/opt/kafka` + `/etc/kafka`（动态 quorum） | 9092（PLAINTEXT） | 9093（CONTROLLER，KRaft 控制器监听） |
| Docker 单机 | `02-docker/` | 开发/测试快速启动 | 容器 `kafka` + 卷 `kafka-data` | 9092 → 容器 9092 | 9093 仅容器内，不映射宿主机 |
| Docker 3 节点集群 | `03-cluster/` | 高可用演示/测试（单机多容器） | 容器 `kafka1/kafka2/kafka3` + 卷 `kafka1-data`~`kafka3-data` | **9092 / 9094 / 9096**（分别映射 kafka1/2/3 的 9092） | 容器内 INTERNAL 29092（broker 间）；CONTROLLER 9093（仅容器网络，不映射） |
| 裸机二进制 3 节点集群 | `04-cluster-binary/` | 三台机器，每台 1 个 systemd 节点（生产多机，静态 voters） | 每台 systemd 服务 `kafka`，`/opt/kafka` + `/etc/kafka` | 每台节点 9092（PLAINTEXT） | 每台节点 9093（CONTROLLER，仅节点间/本机） |

端口说明：

| 端口 | 协议/用途 | 说明 |
| --- | --- | --- |
| `9092` | PLAINTEXT 客户端 | 裸机/Docker 单机客户端入口；集群中 kafka1/各节点入口（Docker 演示映射容器 9092；裸机二进制集群每台节点均监听 9092） |
| `9094` | PLAINTEXT 客户端 | Docker 集群演示中 kafka2 宿主机入口（映射容器 9092） |
| `9096` | PLAINTEXT 客户端 | Docker 集群演示中 kafka3 宿主机入口（映射容器 9092） |
| `9093` | CONTROLLER（KRaft 控制器） | 裸机单机监听；裸机二进制集群每台节点监听（仅节点间/本机）；Docker 单机/集群中为容器内端口，**compose 不映射宿主机**；多机生产需仅对集群节点放通 |
| `29092` | INTERNAL（broker 间通信） | 仅 Docker 集群容器网络内（`kafkaN:29092`），不映射宿主机；裸机二进制集群 broker 间共用 PLAINTEXT 9092 |

- 集群宿主机端口与 container 端口映射：`kafka1` `9092:9092`、`kafka2` `9094:9092`、`kafka3` `9096:9092`；
- 控制器端口统一为 **9093**；在单机 Docker 与集群演示形态下仅存在于容器内，不映射宿主机；
- 同机不要同时运行 `02-docker` 与 `03-cluster`（都占用宿主机 `9092`）。

## 3. 快速开始

```bash
# 裸机单机（需 root；自动使用 /usr/local/src 下离线包，否则下载）
sudo bash kafka/01-standalone/install-kafka.sh

# Docker 单机
cd kafka/02-docker && docker compose up -d
# 或统一入口
cd kafka && ./manage.sh docker deploy && ./manage.sh docker verify

# Docker 3 节点集群（一键部署 + 收敛等待 + verify）
cd kafka/03-cluster && bash deploy.sh
# 或统一入口
cd kafka && ./manage.sh cluster deploy

# 裸机二进制 3 节点集群（三台机器分别部署；第 1 台生成 cluster id 后传给后两台）
cd kafka/04-cluster-binary
sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
     bash install-kafka-node.sh
# 第 2/3 台必须追加 KAFKA_CLUSTER_ID="<第 1 台 /etc/kafka/cluster.id>"（不能三台都只跑上面命令，否则各生成不同 cluster id 无法组网）；全部完成后任意一台执行：
bash verify.sh

# 统一运维入口
./manage.sh help
```

## 4. 01-standalone 裸机单机

详见 [`01-standalone/README.md`](01-standalone/README.md)。要点：

- `install-kafka.sh` 支持 CentOS/RHEL 7/8/9、银河麒麟 Kylin V10（yum 分支）与 Ubuntu 20.04/22.04（apt 分支）；已有所需工具时离线不访问软件源；
- 优先使用本地离线包：`KAFKA_TARBALL` → 脚本同目录 → `/usr/local/src/`；JDK 包：`JAVA_TARBALL` → 脚本同目录/`/usr/local/src/` 下的 `OpenJDK21U-jdk_*linux_hotspot*.tar.gz` 或 `TencentKona*.tar.gz`；均未找到时才下载 Temurin；
- 单机 KRaft 采用**动态 quorum**：`server.properties` 中 `process.roles=broker,controller`、`node.id=1`、`controller.quorum.bootstrap.servers=<advertise_ip>:9093`；
- 首次初始化：`kafka-storage.sh random-uuid` 生成 cluster id（保存 `/etc/kafka/cluster.id`），再 `kafka-storage.sh format --standalone -t <id> -c /etc/kafka/server.properties`；数据目录已有 `meta.properties` 时跳过 format，重装不破坏数据；
- 生成 `/etc/kafka/kafka.env`（`JAVA_HOME`、`KAFKA_HEAP_OPTS`、`LOG_DIR=/var/log/kafka`）与 `/etc/kafka/server.properties`（0640 root:kafka），安装 `kafka.service`（`User=kafka`、`Restart=on-failure`、`SuccessExitStatus=143`（Kafka 4.x 收到 SIGTERM 以 143 退出，正常停止不标 failed）、`LimitNOFILE=65535`、`TimeoutStopSec=120`）并 `enable` + `restart`；
- 安装末尾自动验证：`kafka-topics.sh --version`、`kafka-metadata-quorum.sh describe --status`（ClusterId/LeaderId）、创建 topic、produce、consume 校验、删除 topic；
- 常见环境变量：`KAFKA_VER=4.4.0`、`KAFKA_TARBALL`、`KAFKA_DOWNLOAD_URL`、`KAFKA_ADVERTISE_IP`、`KAFKA_HEAP_OPTS`、`JAVA_TARBALL`、`JAVA_DOWNLOAD_URL`、`JAVA_HOME`、`WAIT_TIMEOUT=90`、`KAFKA_SHA256`/`KAFKA_SKIP_CHECKSUM`、`JAVA_SHA256`/`JAVA_SKIP_CHECKSUM`。
- **Tencent Kona JDK 21.0.13.1 使用要点**：① 已解压 Kona：`JAVA_HOME=/opt/TencentKona-21.0.13.1`（或确保其 `bin/java` 在 PATH），脚本检测到 Java ≥17 后直接写入 `/etc/kafka/kafka.env`；② 用压缩包：`JAVA_TARBALL=/path/TencentKona*.tar.gz`，或把 `TencentKona*.tar.gz` 放到脚本同目录/`/usr/local/src/`，脚本解压安装到 `/opt/java/temurin-21` 并写 `/etc/profile.d/kafka-java.sh`；③ 内置 Temurin SHA256 仅对 Temurin 官方文件名生效，Kona 包不套用（默认告警并做 tar 完整性检查），需要强校验时设置 `JAVA_SHA256=<Kona 包 sha256>`。

## 5. 02-docker Docker 单机

详见 [`02-docker/README.md`](02-docker/README.md)。要点：

- 服务名/容器名 `kafka`，网络 `kafka-net`（`name: kafka-net`），卷 `kafka-data`（`name: kafka-data`），端口 `9092:9092`；
- 官方镜像固定 `apache/kafka:4.4.0`；使用静态 voters：`KAFKA_CONTROLLER_QUORUM_VOTERS=1@localhost:9093`，固定 `CLUSTER_ID=5L6g3nShT-eMCtK--X86sw`；
- `KAFKA_ADVERTISED_LISTENERS` 默认 `PLAINTEXT://${KAFKA_ADVERTISE_HOST:-127.0.0.1}:9092`；远程访问设置 `KAFKA_ADVERTISE_HOST=<宿主机IP>` 并重建容器；
- healthcheck 使用镜像内 `kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092`，无需 curl；
- 默认关闭自动建 topic、`num.partitions=1`、内部主题副本/最小 ISR=1、堆 `-Xms512m -Xmx512m`；
- 数据卷 `kafka-data` 持久化；`docker compose down` 保留数据，`down -v` 清空。

```bash
cd kafka/02-docker
docker compose up -d
docker compose ps
docker exec kafka /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server 127.0.0.1:9092 describe --status
docker exec kafka /opt/kafka/bin/kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092
```

## 6. 03-cluster 3 节点 KRaft 集群

详见 [`03-cluster/README.md`](03-cluster/README.md)。要点：

- 3 个 combined 节点 `kafka1` / `kafka2` / `kafka3`，同处 `kafka-cluster-net`，固定 `container_name` 与 `hostname`，各自独立数据卷；
- 官方 4.4 镜像仅支持静态 voters：
  `KAFKA_CONTROLLER_QUORUM_VOTERS=1@kafka1:9093,2@kafka2:9093,3@kafka3:9093`，三节点 `CLUSTER_ID=5L6g3nShT-eMCtK--X86sw` 一致；
- 双 listener + CONTROLLER：
  - `KAFKA_LISTENERS=INTERNAL://:29092,CONTROLLER://:9093,EXTERNAL://:9092`
  - `KAFKA_ADVERTISED_LISTENERS=INTERNAL://kafkaN:29092,EXTERNAL://${KAFKA_EXTERNAL_HOST:-127.0.0.1}:<9092/9094/9096>`
  - `KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=INTERNAL:PLAINTEXT,CONTROLLER:PLAINTEXT,EXTERNAL:PLAINTEXT`
  - `KAFKA_INTER_BROKER_LISTENER_NAME=INTERNAL`、`KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER`；
- 集群默认值：`KAFKA_DEFAULT_REPLICATION_FACTOR=3`、`KAFKA_MIN_INSYNC_REPLICAS=2`、内部主题副本 3 / 最小 ISR 2、`KAFKA_NUM_PARTITIONS=3`、`KAFKA_AUTO_CREATE_TOPICS_ENABLE=false`、`KAFKA_HEAP_OPTS=-Xms512m -Xmx512m`；
- 宿主机入口：kafka1 `9092`、kafka2 `9094`、kafka3 `9096`（均映射到容器 EXTERNAL `9092`）；CONTROLLER `9093` 与 INTERNAL `29092` 不映射宿主机；
- `deploy.sh`：检查 Docker/Compose/镜像 → `up -d` → 等待三容器 healthy（`WAIT_TIMEOUT=180`）→ 等待 cluster ready（3 broker 注册 + metadata quorum 3 voters/leader）→ `verify.sh` → 打印汇总；
- `verify.sh`：3 容器 running/healthy → metadata quorum 3 voters/leader → `kafka-cluster.sh api-versions` 3 broker 且 `isFenced: false` → 创建 `kafka-verify-<时间戳>`（3 分区 3 副本）并校验 `PartitionCount=3`/`ReplicationFactor=3`/所有分区 ISR=3 → kafka1:29092 produce 3 条、kafka3:29092 consume 3 条并核对内容 → 删除 topic（trap 失败尽量清理）；
- 清理：`bash stop-all.sh`（`docker compose down -v`，删除容器、网络与三个数据卷）。

## 7. 04-cluster-binary 裸机二进制 3 节点 KRaft 集群

详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。要点：

- **三台机器，每台 1 个节点**：Kafka 安装到 `/opt/kafka`，systemd 服务 `kafka` 托管；每台均监听 PLAINTEXT `9092` 与 CONTROLLER `9093`（无需错开端口）；
- 三节点 combined 角色（`broker,controller`），使用**静态 voters**（`controller.quorum.voters=1@IP1:9093,2@IP2:9093,3@IP3:9093`），`node.id` 由节点名末尾数字决定（`kafka1`→1、`kafka2`→2、`kafka3`→3）；
- 三台节点列表保持一致（脚本按本机 IP 自动识别节点，多网卡用 `KAFKA_NODE_NAME=kafka1` 指定）：
  ```bash
  KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13"
  # 第 1 台：自动生成并保存 /etc/kafka/cluster.id（输出后续两台命令）
  sudo KAFKA_CLUSTER_NODES="$KAFKA_CLUSTER_NODES" bash install-kafka-node.sh
  # 第 2/3 台：使用第 1 台的 cluster id
  sudo KAFKA_CLUSTER_NODES="$KAFKA_CLUSTER_NODES" KAFKA_CLUSTER_ID="<第 1 台 /etc/kafka/cluster.id>" \
       bash install-kafka-node.sh
  # 三台完成后任意一台验证
  bash verify.sh
  # 或统一入口：./manage.sh cluster-binary verify
  ```
- `install-kafka-node.sh`：root 校验 → 解析/校验 `KAFKA_CLUSTER_NODES` 并匹配本机 → 离线包优先（`KAFKA_TARBALL` → 脚本同目录 → `/usr/local/src`，否则下载）并做 SHA256 校验 → 检查 Java（≥17 直接使用，支持 `JAVA_HOME` 指向 Tencent Kona JDK 21；否则安装本地/下载 JDK，自动发现 `TencentKona*.tar.gz`，不套用内置 Temurin SHA256，可用 `JAVA_SHA256` 指定校验值）→ 停止旧 `kafka` 服务并检查 9092/9093 端口 → 安装 `/opt/kafka`（保留数据目录）→ 生成 `/etc/kafka/kafka.env`、`/etc/kafka/server.properties`、`/etc/kafka/cluster.env` → 首次执行 `kafka-storage.sh format -t <同一 cluster id> -c /etc/kafka/server.properties`（静态 voters 使用普通 `format`，不是 `--standalone`；已有 `meta.properties` 跳过）→ 安装 `kafka.service` 并启动；
- `verify.sh`：自动读取 `/etc/kafka/cluster.env`（或 `server.properties` 的 voters 行）解析三节点并加载 `JAVA_HOME` → metadata quorum 3 voter/leader 且包含三个节点 `IP:9093` → `kafka-cluster.sh api-versions` 三节点均已注册且 `isFenced=false` 数量=3 → 创建 3 分区 3 副本测试 topic 并校验 `PartitionCount=3`/`ReplicationFactor=3`/3 个分区 Replicas 与 ISR 均为 3 → 节点 1 生产 3 条、节点 3 消费 3 条并核对内容 → 删除测试 topic（trap 失败尽量清理）；
- 集群默认副本因子 3 / `min.insync.replicas=2` / `num.partitions=3`，容忍 1 个节点故障（控制器多数派 2/3）；
- 离线安装：把 `kafka_2.13-4.4.0.tgz` 与（系统 Java 不满足时的）对应架构 JDK 包（Temurin x86_64/aarch64 或 Tencent Kona 与本机架构匹配的 `TencentKona*.tar.gz`）放到 `/usr/local/src/` 或 `04-cluster-binary/`；官方下载页：Kafka `https://kafka.apache.org/downloads`、Temurin `https://adoptium.net/temurin/releases/?version=21`、Tencent Kona `https://github.com/Tencent/TencentKona-21/releases`；其他环境变量与离线说明见子目录 README；
- 相关端口与安全要求同裸机单机：`9092/tcp` 客户端、`9093/tcp` 控制器（仅节点互信）；默认 PLAINTEXT 无认证仅限内网/测试。

## 8. 统一运维入口 manage.sh

```bash
./manage.sh <形态> <动作> [参数] [-y]
```

| 形态 | 常用动作 |
| --- | --- |
| `single` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>`（仅打印手动步骤） |
| `docker` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>`（需本地镜像） |
| `cluster` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `node-stop <kafkaN>` / `node-start <kafkaN>` / `upgrade <版本>`（逐节点滚动，Docker） |
| `cluster-binary` | `deploy`（本机节点，需 `KAFKA_CLUSTER_NODES` + root）/ `status` / `start` / `stop` / `restart`（本机 systemd）/ `verify` / `upgrade <版本>`（输出滚动步骤） |

动作说明：

- `deploy`：`single` 调 `install-kafka.sh`（需 root）；`docker` 执行 `docker compose up -d` 并等 healthy；`cluster` 调 `deploy.sh`；`cluster-binary` 调 `04-cluster-binary/install-kafka-node.sh` 部署本机节点（三台分别执行，全部完成后 verify）；
- `status`：`single` 输出 systemd、版本、metadata quorum、topic 列表；`docker` 输出 compose ps、容器状态、版本、metadata quorum、topic 列表；`cluster` 输出三节点状态、metadata quorum、3 broker 注册/leader 检查；`cluster-binary` 输出本机 systemd、版本、metadata quorum、broker 注册与 topics；
- `verify`：`single` = systemd + metadata quorum + topic 读写；`docker` = 容器 healthy + metadata quorum + topic 读写；`cluster` = 调 `03-cluster/verify.sh`；`cluster-binary` = 调 `04-cluster-binary/verify.sh`；
- `start|stop|restart`：`single`/`cluster-binary` 使用本机 `systemctl`，`docker`/`cluster` 使用 `docker compose`；
- `upgrade <版本> [-y]`：版本接受 `4.4.0` 或 `v4.4.0`（规范化为无 `v`）；`single`/`cluster-binary` 打印手动升级步骤（二进制集群逐台滚动）；`docker`/`cluster` 要求本地已存在 `apache/kafka:<版本>` 镜像（否则报错提示 `docker load`），备份 compose 为 `.bak-时间戳` 后替换 `apache/kafka:` tag 并 `docker compose up -d --no-deps --force-recreate <服务>` 重建；`cluster` 按 `kafka1 -> kafka2 -> kafka3` 逐节点重建，每次等待该节点 healthy 且集群恢复 3 broker/leader 后再继续；
- `node-stop <kafka1|kafka2|kafka3>`、`node-start <节点>`：仅 `cluster`（Docker 三容器），用于故障演练；`node-start` 等待节点 healthy 与集群恢复；
- `-y/--yes`：全局参数，位置不限，跳过交互确认；破坏性动作 `upgrade` 无 `-y` 时要求输入 `yes`；
- root 自检：`single deploy`、`single start/stop/restart`、`cluster-binary deploy`/`start|stop|restart` 需 root；非 root 执行会明确报错；Docker 动作会自检 docker 与 Compose V2。

常用示例：

```bash
./manage.sh single deploy                 # 裸机一键安装
./manage.sh single verify                 # 裸机验证
./manage.sh docker deploy                 # Docker 单机启动
./manage.sh docker verify                 # Docker 单机验证
./manage.sh cluster deploy                # Docker 3 节点集群部署 + 验证
./manage.sh cluster verify                # Docker 集群完整验证
./manage.sh cluster node-stop kafka3      # Docker 集群故障演练：停 kafka3
./manage.sh cluster node-start kafka3     # 恢复 kafka3
./manage.sh cluster upgrade 4.5.0 -y      # Docker 滚动升级（需先 docker load 新镜像）
./manage.sh docker upgrade v4.5.0         # Docker 单机升级（需确认或 -y）
# 裸机二进制集群（三台分别 deploy，全部完成后 verify）
sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" ./manage.sh cluster-binary deploy
./manage.sh cluster-binary verify
./manage.sh cluster-binary status
./manage.sh help
```

## 9. 验证方法

Kafka 4.4 相关工具（均已在本方案中使用）：

- `kafka-metadata-quorum.sh --bootstrap-server <addr> describe --status`：输出 `ClusterId` / `LeaderId` / `CurrentVoters`，用于校验 KRaft 控制器 quorum；
- `kafka-cluster.sh cluster-id --bootstrap-server <addr>`：查询 cluster id（Docker healthcheck 使用）；
- `kafka-cluster.sh api-versions --bootstrap-server <addr>`：列出 broker 及 API 版本、`isFenced` 状态；
- `kafka-topics.sh --version`：输出 Kafka 版本（4.4.0）；
- `kafka-console-producer.sh` / `kafka-console-consumer.sh --timeout-ms 15000 --max-messages 1`：消息读写验证；
- **不要使用 `kafka-broker-api-versions.sh`**：Kafka 4.4 中已废弃会告警，改用 `kafka-cluster.sh api-versions`；
- 消费时出现的 `KIP-848` 提示为正常告警，可忽略或重定向 `2>/dev/null`；验证 topic 前缀为 `kafka-verify-<时间戳>` 避免冲突。

裸机/Docker 单机验证命令见各自 README；集群验证执行：

```bash
cd kafka/03-cluster && bash verify.sh          # Docker 三容器集群
# 或 cd kafka && ./manage.sh cluster verify
cd kafka/04-cluster-binary && bash verify.sh   # 裸机二进制三节点集群
# 或 cd kafka && ./manage.sh cluster-binary verify
```

## 10. 故障演练

3 节点集群可停 1 个节点仍保持控制器多数派（2/3）与 2 个数据副本（副本因子 3、`min.insync.replicas=2`）：

```bash
cd kafka
./manage.sh cluster node-stop kafka3       # 或 cd 03-cluster && docker stop -t 60 kafka3
# 等待 ISR 收敛为 2 后，通过剩余节点读写：
docker exec kafka1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka1:29092 --describe --topic <topic>
printf 'fault-drill-ok\n' | docker exec -i kafka1 /opt/kafka/bin/kafka-console-producer.sh \
  --bootstrap-server kafka1:29092 --topic <topic> --producer-property acks=all
docker exec kafka2 /opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server kafka2:29092 --topic <topic> --from-beginning --max-messages 1 --timeout-ms 20000
./manage.sh cluster node-start kafka3      # 恢复并等待 healthy + 3 broker/leader
bash kafka/03-cluster/verify.sh            # 集群恢复后复验
```

详细演练步骤（含演练 topic 创建/清理与 ISR 观察）见 [`03-cluster/README.md`](03-cluster/README.md)。注意停节点期间 `verify.sh`/`cluster status` 因要求三节点全部健康会提示异常，属预期行为。

裸机二进制集群的故障演练类似：在目标节点 `sudo systemctl stop kafka`（或本机 `./manage.sh cluster-binary stop`），剩余 2 节点仍满足 2/3 控制器多数派及 `min.insync.replicas=2`，可对剩余节点进行生产/消费；恢复 `sudo systemctl start kafka` 后执行 `./manage.sh cluster-binary verify`。详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。

## 11. 升级

### 11.1 裸机单机

- `./manage.sh single upgrade <版本>` 只打印手动步骤，不自动执行；推荐流程：停服并备份 `/etc/kafka`、`/var/lib/kafka/data` → 准备新版本 tarball 并校验 SHA256 → 执行 `KAFKA_VER=<版本> KAFKA_TARBALL=/path/... bash 01-standalone/install-kafka.sh`（脚本停服替换 `/opt/kafka`、保留数据、跳过已有数据的 format、重启并验证）或手工替换后 `systemctl restart kafka` → 验证 version/metadata quorum/topic 读写 → 回滚恢复旧二进制与配置；
- 若曾手工修改 `/etc/kafka/server.properties`，升级前先备份，因为安装脚本会按模板重新生成配置；
- 跨版本升级时，待集群全部节点运行新版本且健康后，再按需升级 KRaft 元数据版本：
  ```bash
  /opt/kafka/bin/kafka-features.sh --bootstrap-server 127.0.0.1:9092 describe
  /opt/kafka/bin/kafka-features.sh --bootstrap-server 127.0.0.1:9092 upgrade --release-version <主.次版本，例如 4.5>
  ```
- 回滚前需确认：若已升级元数据版本（`metadata.version`），旧版本 Kafka 可能无法读取新元数据；升级前务必备份数据目录与配置。

### 11.2 Docker 单机 / Docker 3 节点滚动升级

- 目标镜像必须先存在于本地：`docker image inspect apache/kafka:<版本>`；离线机器先 `docker load -i kafka-<版本>.tar`；
- `./manage.sh docker upgrade <版本> [-y]`：备份 `docker-compose.yml` 为 `.bak-时间戳` → 替换 `image: apache/kafka:<版本>` → `docker compose up -d --no-deps --force-recreate kafka` → 等待 healthy（数据卷 `kafka-data` 保留）；
- `./manage.sh cluster upgrade <版本> [-y]`：要求升级前 3 节点全部 healthy → 备份 compose → 按 `kafka1 -> kafka2 -> kafka3` 逐节点改 tag 并 `docker compose up -d --no-deps --force-recreate <节点>` → 每个节点等待 healthy + 集群恢复 3 broker/3 voter/leader 后再处理下一节点（每次保留 2/3 节点可用）；
- 全部节点升级完成后，如需升级 KRaft 元数据版本（跨版本升级），在容器内执行：
  ```bash
  docker exec kafka1 /opt/kafka/bin/kafka-features.sh --bootstrap-server kafka1:29092 describe
  docker exec kafka1 /opt/kafka/bin/kafka-features.sh --bootstrap-server kafka1:29092 upgrade --release-version <主.次版本，例如 4.5>
  ```
  `--release-version` 通常填写主.次版本（例如从 4.4 升到 4.5 填 `4.5`），以 `kafka-features.sh describe` 输出与目标版本官方升级说明为准；元数据升级完成后旧版本 broker 可能无法加入，务必确认所有节点均已升级且集群健康再执行。

### 11.3 裸机二进制 3 节点滚动升级

- `./manage.sh cluster-binary upgrade <版本>` 只打印手动步骤，不自动执行；
- 逐台升级：在该节点执行 `sudo KAFKA_VER=<版本> KAFKA_CLUSTER_NODES="<原节点列表>" KAFKA_CLUSTER_ID="<原 cluster id>" bash 04-cluster-binary/install-kafka-node.sh`（安装脚本保留已有 `/var/lib/kafka/data`、跳过 format 并沿用 `meta.properties` 的 cluster id），每台完成后执行 `./manage.sh cluster-binary verify` 确认 3 broker/3 voter/leader 恢复，再升级下一台；
- 三台全部升级完成后，如需升级 KRaft 元数据版本，同 Docker 集群在节点上执行 `kafka-features.sh describe` 与 `upgrade --release-version <主.次版本>`（先设置 `JAVA_HOME` 或使用 `kafka.env`）；
- 升级前备份 `/etc/kafka`、`/opt/kafka`（必要时 `/var/lib/kafka/data`）；回滚时停服恢复旧二进制与配置后 `systemctl start kafka` 并执行 `verify.sh`。详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。

## 12. 离线部署

### 12.1 Docker 形态

有网机器：

```bash
docker pull apache/kafka:4.4.0
docker save -o kafka-4.4.0.tar apache/kafka:4.4.0
```

离线机器：

```bash
docker load -i kafka-4.4.0.tar
docker images | grep 'apache/kafka'      # 应存在 apache/kafka:4.4.0
# Docker 单机
cd kafka/02-docker && docker compose up -d
# 3 节点集群
cd kafka/03-cluster && bash deploy.sh
```

离线升级同理：在有网机器 `docker pull apache/kafka:<新版本> && docker save -o kafka-<新版本>.tar apache/kafka:<新版本>`，离线机 `docker load -i kafka-<新版本>.tar` 后再执行 `manage.sh ... upgrade <新版本>`。

### 12.2 裸机形态

准备以下文件（放到脚本同目录或 `/usr/local/src/`，脚本优先本地读取，不访问网络）：

| 文件 | 说明 |
| --- | --- |
| `kafka_2.13-4.4.0.tgz` | Kafka 4.4.0 二进制包（SHA256 `5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d`） |
| `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz` | Temurin JDK 21（仅当系统 Java 缺失或 < 17 时需要；x64 SHA256 `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e`） |

也支持 `KAFKA_TARBALL=/path/...`、`JAVA_TARBALL=/path/...` 显式指定，以及 `KAFKA_DOWNLOAD_URL` / `JAVA_DOWNLOAD_URL` 指向内网镜像。详见 [`01-standalone/README.md`](01-standalone/README.md) 与 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。

## 13. 安全说明

- **默认无认证**：本方案默认全部 listener 使用 `PLAINTEXT`，**无 SASL 认证、无 TLS 加密、无 ACL，也没有默认密码**；任何能访问 `9092`（Docker 集群为 `9092`/`9094`/`9096`；裸机二进制集群每台节点 `9092`）的网络客户端都可以生产/消费/管理 topic；
- **仅限内网/测试**：生产必须启用 SASL + TLS（或至少网络隔离 + TLS）并配置 Kafka ACL；不要在公网暴露 Kafka 端口；
- **端口收敛**：
  - 客户端端口 `9092`（Docker 集群演示 `9092/9094/9096`；裸机二进制集群每台节点 `9092`）只允许可信应用网段；
  - 控制器 `9093` 在裸机单机/裸机二进制集群/多机生产中仅允许集群节点互访（Docker 演示形态容器不映射到宿主机，减少暴露面）；
  - 内部端口 `29092` 仅 Docker 集群容器网络使用；
- **密码/凭据**：本方案无默认账号密码；启用 SASL 后请使用强口令，通过 Docker secrets、受控 `.env` 或外部密钥管理注入，避免明文写入仓库或 compose 文件；
- **生产建议**：使用官方 Kafka 安全文档配置 `listener.security.protocol.map`、证书/密钥、SASL 机制与 ACL；对控制器通信同样启用 TLS/SASL（`controller.listener.names` 对应 listener 的 security protocol）。

## 14. 常见问题

- **Java 版本要求**：Kafka 4.4 官方支持 Java **17/21/25**（推荐 21/25）；Java 8/11 无法启动。裸机安装脚本仅在系统 `java` 缺失或主版本 < 17 时自动安装 Temurin JDK 21.0.13.1+2 到 `/opt/java/temurin-21`；系统已有 17+ 则直接复用；Docker 官方镜像自带 Temurin 25 JRE，无需宿主机 Java。
- **Docker 静态 voters 与裸机 quorum 的区别**：
  - Docker 官方镜像 `apache/kafka:4.4.0` **只支持静态 voters**，必须设置 `KAFKA_CONTROLLER_QUORUM_VOTERS`（单机 `1@localhost:9093`，集群 `1@kafka1:9093,2@kafka2:9093,3@kafka3:9093`），镜像入口自动完成 format；
  - 裸机单机（`01-standalone`）采用**动态 quorum**：`server.properties` 使用 `controller.quorum.bootstrap.servers=<advertise_ip>:9093`，首次执行 `kafka-storage.sh format --standalone -t <cluster-id> -c /etc/kafka/server.properties`；
  - 裸机二进制集群（`04-cluster-binary`）采用**静态 voters**：`controller.quorum.voters=1@IP1:9093,2@IP2:9093,3@IP3:9093`，首次执行 `kafka-storage.sh format -t <cluster-id> -c /etc/kafka/server.properties`（**不是** `--standalone`），三节点必须使用同一个 cluster id；
  - 两种方式都是 Kafka 4.4 官方支持的 KRaft 引导方式，但**不要混用**：不要在单机配置里手工照搬静态 voters 后再执行 `format --standalone`，也不要在 3 节点静态集群里使用动态 bootstrap 代替 voters。
- **`offsets.topic.min.insync.replicas` 不是有效配置**：不要添加，否则 broker 启动会因未知配置失败；内部主题最小 ISR 使用 `transaction.state.log.min.isr`、`share.coordinator.state.topic.min.isr`（以及集群的 `min.insync.replicas` 默认值）。
- **自动创建 topic 已关闭**：`auto.create.topics.enable=false`（Docker 单机/集群及裸机模板均如此）；请显式 `kafka-topics.sh --create`，避免拼写错误生成意外 topic；单机新建默认分区数 1，集群默认分区数 3。
- **`kafka-broker-api-versions.sh` 废弃告警**：Kafka 4.4 请使用 `kafka-cluster.sh api-versions`（broker 注册/API 版本/isFenced）和 `kafka-metadata-quorum.sh describe --status`（quorum 状态）；healthcheck 使用 `kafka-cluster.sh cluster-id`。
- **消费日志出现 `KIP-848` 提示**：这是 Kafka 4.x 新消费组协议的提示，可忽略或重定向 `2>/dev/null`；本方案验证脚本已处理。
- **CLI 卡住/超时**：测试机 DNS 不可达时 Java CLI 可能卡在主机名解析；确保 `/etc/hosts` 有本机主机名映射或 DNS 可用，脚本已对 CLI 调用加 `timeout` 与等待循环。手工执行时可用 `timeout 20 /opt/kafka/bin/...`。
- **远程客户端连不上或报元数据错误**：检查 advertise 地址是否为客户端可达 IP（裸机 `KAFKA_ADVERTISE_IP`，Docker `KAFKA_ADVERTISE_HOST`，集群 `KAFKA_EXTERNAL_HOST`），不要使用 `0.0.0.0` 或容器内网地址。
- **集群/单机端口冲突**：`02-docker`、`03-cluster`、裸机单机与裸机二进制集群都占用宿主机/节点 `9092`（裸机还占用 `9093`），同机不要同时运行；Docker 演示同机修改端口映射时同步修改各节点 advertise 配置。
- **裸机二进制集群 cluster id 不一致 / 首台无 leader**：三台必须使用同一个 `/etc/kafka/cluster.id`（第 1 台生成后传给第 2/3 台）；静态 voters 需至少 2/3 节点启动才能选出 controller leader，三台完成安装后执行 `verify.sh`，并检查 `controller.quorum.voters` 三台完全一致。
- **裸机二进制集群部署脚本找不到本机节点**：脚本默认按 `KAFKA_CLUSTER_NODES` 中的 IP 与本机 IP 自动匹配；多网卡或 IP 不匹配时设置 `KAFKA_NODE_NAME=kafka1`（必须存在于节点列表）或 `KAFKA_SKIP_IP_CHECK=1`。
- **Compose 项目名冲突 / orphan 警告**：`02-docker` 与 `03-cluster` 顶层已显式固定 `name: kafka-single` / `name: kafka-cluster`，避免各中间件同名目录（`02-docker`/`03-cluster`）被 Compose 视为同一项目；若使用旧版 compose 出现 `Found orphan containers`，更新 compose 后重新 `docker compose up -d` 即可。
- **`CLUSTER_ID` 与已有数据**：Docker 数据卷首次启动时按 `CLUSTER_ID` 格式化并写入 `meta.properties`；之后修改 `CLUSTER_ID` 与已有数据不一致会导致启动失败。修改前先 `docker compose down -v` 清空数据卷（演示环境），或恢复原 `CLUSTER_ID`；生产多机三节点必须使用同一个 `CLUSTER_ID`。
- **数据目录已有数据但重装**：裸机脚本检测到 `meta.properties` 会跳过 `format` 并保留数据；若目录非空却缺少 `meta.properties`，脚本会告警并跳过 `format` 以免破坏数据，请人工确认后清空目录再重装。
- **日志与堆内存**：裸机日志目录 `/var/log/kafka`（`LOG_DIR`）与 `journalctl -u kafka`；容器日志 `docker logs kafka`/`docker compose logs`；默认堆 `-Xms512m -Xmx512m`，生产按数据量与宿主机内存通过 `KAFKA_HEAP_OPTS` 调整（裸机在 `/etc/kafka/kafka.env` 或安装时传入，Docker 在 compose）。

## 15. 参数速查

| 项 | 默认值 | 位置 |
| --- | --- | --- |
| Kafka 版本 / 镜像 | `4.4.0` / `apache/kafka:4.4.0` | 安装脚本、compose |
| 裸机配置 / 环境 / cluster id | `/etc/kafka/server.properties`、`kafka.env`、`cluster.id` | `01-standalone/` |
| 裸机二进制集群元数据 | `/etc/kafka/cluster.env`（节点列表/cluster id/本机节点）、`cluster.id` | `04-cluster-binary/` |
| 裸机数据 / 日志 | `/var/lib/kafka/data`、`/var/log/kafka` | `install-kafka.sh`、`install-kafka-node.sh`、`server.properties` |
| 裸机 JDK 21 安装目录 | `/opt/java/temurin-21` | 两个裸机安装脚本 |
| 单机客户端端口 / 控制器端口 | 9092 / 9093 | 裸机、`02-docker` |
| 裸机二进制集群端口 | 每台节点 9092（PLAINTEXT）/ 9093（CONTROLLER） | `04-cluster-binary/server.properties` |
| Docker 集群宿主机入口 | 9092（kafka1）/ 9094（kafka2）/ 9096（kafka3） | `03-cluster/docker-compose.yml` |
| Docker 集群内部监听 / 控制器 | 29092（INTERNAL）/ 9093（CONTROLLER，不映射） | `03-cluster/docker-compose.yml` |
| 集群副本 / 最小 ISR / 默认分区 | 3 / 2 / 3 | `03-cluster/docker-compose.yml`、`04-cluster-binary/server.properties` |
| 单机副本 / 最小 ISR / 默认分区 | 1 / 1 / 1 | `02-docker/docker-compose.yml`、`01-standalone/server.properties` |
| 自动创建 topic | `false` | 所有形态 |
| JVM 堆 | `-Xms512m -Xmx512m` | `KAFKA_HEAP_OPTS` |
| Docker 固定 CLUSTER_ID | `5L6g3nShT-eMCtK--X86sw` | compose |
| Docker 数据卷 | `kafka-data` / `kafka1-data`~`kafka3-data` | compose |
| Compose 项目名 | `kafka-single`（02-docker）/ `kafka-cluster`（03-cluster） | 各自 `docker-compose.yml` 顶层 `name:` |
| 等待超时 | 裸机单机就绪 90s；`manage`/Docker 集群 healthy 180s；Docker 集群收敛 180s；裸机二进制本机稳定 90s、可选集群收敛超时 `WAIT_CLUSTER_TIMEOUT` | 各脚本（可用环境变量覆盖） |

## 16. 更多文档

- 裸机单机：[`01-standalone/README.md`](01-standalone/README.md)
- Docker 单机：[`02-docker/README.md`](02-docker/README.md)
- Docker 3 节点集群：[`03-cluster/README.md`](03-cluster/README.md)
- 裸机二进制 3 节点集群：[`04-cluster-binary/README.md`](04-cluster-binary/README.md)
- 真机测试报告（含裸机二进制集群，100/101/102）：[`docs/etcd-kafka-binary-cluster-test-report.md`](../docs/etcd-kafka-binary-cluster-test-report.md)
