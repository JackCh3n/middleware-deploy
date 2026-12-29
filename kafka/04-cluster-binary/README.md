# Apache Kafka 4.4.0 裸机二进制 3 节点 KRaft 集群（04-cluster-binary）

本目录提供 Kafka 4.4.0 的**多机裸机二进制集群方案**：三台独立机器/虚机，每台部署 1 个 combined（`broker,controller`）节点，Kafka 安装到 `/opt/kafka`，由 systemd 服务 `kafka` 托管；三节点使用**静态 `controller.quorum.voters`** 组成 KRaft 集群，无 ZooKeeper，容忍 1 个节点故障（控制器多数派 2/3、数据副本因子 3 / `min.insync.replicas=2`）。

- 适用场景：物理机/虚机直接部署、不使用 Docker、要求 systemd 原生托管的 Kafka 集群；
- 与 `03-cluster/` 的区别：`03-cluster` 是单机多容器 Docker Compose 演示形态；本目录是**三台机器、每台 1 个 systemd 服务**的真实多机二进制形态；
- 三节点均使用客户端/节点通信 `9092`、控制器 `9093`（无需错开宿主机端口）。
- 运行依赖：Java 17/21/25（推荐 21/25）；系统 Java 缺失或 `< 17` 时脚本按机器架构（x86_64/aarch64）自动安装 **Temurin JDK 21.0.13.1+2** 到 `/opt/java/temurin-21`；也支持 **Tencent Kona JDK 21.0.13.1**（OpenJDK 21 发行版）：已解压目录用 `JAVA_HOME` 指定，或通过 `JAVA_TARBALL=/path/TencentKona*.tar.gz`（或放到脚本同目录/`/usr/local/src/` 自动发现）安装。
- 官方下载页：
  - Apache Kafka：`https://kafka.apache.org/downloads`
  - Adoptium Temurin JDK 21（x86_64/aarch64）：`https://adoptium.net/temurin/releases/?version=21`
  - Tencent Kona JDK 21（x86_64/aarch64）：`https://github.com/Tencent/TencentKona-21/releases`
- 架构说明：Kafka 二进制包 `kafka_2.13-4.4.0.tgz` 是 JVM 包，**x86_64 与 ARM64 通用**；仅 JDK 需要按机器架构准备 x86_64 或 aarch64 包。

## 1. 架构

```text
        ┌─────────────────────── 3 台机器（每台 1 个 Kafka 节点，systemd 托管）───────────────────────┐
        │                                                                                          │
        │   kafka1（node.id=1）          kafka2（node.id=2）          kafka3（node.id=3）            │
        │   ┌──────────────────┐        ┌──────────────────┐        ┌──────────────────┐            │
        │   │ systemd: kafka   │        │ systemd: kafka   │        │ systemd: kafka   │            │
        │   │ Kafka 4.4.0      │◀──────▶│ Kafka 4.4.0      │◀──────▶│ Kafka 4.4.0      │            │
        │   │ PLAINTEXT :9092  │  9092  │ PLAINTEXT :9092  │  9092  │ PLAINTEXT :9092  │            │
        │   │ CONTROLLER:9093  │  9093  │ CONTROLLER:9093  │  9093  │ CONTROLLER:9093  │            │
        │   │ broker+controller│  KRaft │ broker+controller│  KRaft │ broker+controller│            │
        │   │ /var/lib/kafka/  │ quorum │ /var/lib/kafka/  │ quorum │ /var/lib/kafka/  │            │
        │   └──────────────────┘        └──────────────────┘        └──────────────────┘            │
        │        ▲                             ▲                             ▲                     │
        │        └──────── 应用客户端（bootstrap = IP1:9092,IP2:9092,IP3:9092）──────────────────────┘
        └──────────────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 三节点均为 `process.roles=broker,controller`，`node.id` 由节点名末尾数字决定（`kafka1`→1、`kafka2`→2、`kafka3`→3）；
- 三节点静态 voters 完全一致：`1@IP1:9093,2@IP2:9093,3@IP3:9093`；
- 三节点 `cluster.id` 必须一致：首台脚本自动生成并打印/保存 `/etc/kafka/cluster.id`，其余两台通过 `KAFKA_CLUSTER_ID=<同一值>` 传入；
- 客户端与 broker 间通信共用 `PLAINTEXT://:9092`（`advertised.listeners=PLAINTEXT://本机IP:9092`），
  控制器 `CONTROLLER://:9093`（`advertised.listeners=CONTROLLER://本机IP:9093`）仅节点间/本机使用；
- 集群默认值：`default.replication.factor=3`、`min.insync.replicas=2`、`num.partitions=3`，
  内部主题（`__consumer_offsets`、事务状态、Share Group 状态）副本 3 / 最小 ISR 2；
- 首台节点启动时因静态 voters 需要 2/3 多数派才选出 controller leader，单台进程会等待其余节点上线，属正常现象。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-kafka-node.sh` | 单节点安装脚本：解析节点/识别本机 → 定位或下载 Kafka tarball 并校验 → 检查/安装 Java → 安装 `/opt/kafka` → 生成 `kafka.env`/`server.properties`/`cluster.env` → 首次 format（三节点同 cluster id）→ 安装 systemd 服务并启动 |
| `server.properties` | 集群节点配置模板（`__NODE_ID__`/`__NODE_IP__`/`__VOTERS__` 占位符） |
| `kafka.service` | systemd 服务单元模板（`User=kafka`、`EnvironmentFile=/etc/kafka/kafka.env`、`SuccessExitStatus=143`） |
| `verify.sh` | 集群验证脚本：metadata quorum 3 voter/leader、3 broker 未 fenced、3 分区 3 副本 ISR=3、跨节点 produce/consume；失败时 trap 尽力清理测试 topic |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通：客户端/节点通信 `9092/tcp`、控制器 `9093/tcp`（**仅内网/节点与可信应用网段**，不要暴露公网）；
3. 三台机器都放置本目录（含 `install-kafka-node.sh`、`server.properties`、`kafka.service`、`verify.sh`）；
4. 确定三台机器可达 IP，例如 `192.168.10.11/12/13`，准备一致的节点列表字符串（三台必须相同）：
   ```bash
   KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13"
   ```
5. 离线环境：把 `kafka_2.13-4.4.0.tgz` 与对应架构的 JDK（x86_64：`OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`；ARM64：`OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz`，或 **Tencent Kona JDK 21.0.13.1** 与本机架构匹配的 `TencentKona*.tar.gz`，仅当系统 Java 缺失或 < 17 时需要）放到 `/usr/local/src/` 或本目录；也可用 `KAFKA_TARBALL=/path/...`、`JAVA_TARBALL=/path/...` 指定。官方下载页：Kafka `https://kafka.apache.org/downloads`、Temurin `https://adoptium.net/temurin/releases/?version=21`、Tencent Kona `https://github.com/Tencent/TencentKona-21/releases`。

| 离线文件 | 下载地址 | SHA256 |
| --- | --- | --- |
| `kafka_2.13-4.4.0.tgz`（x86_64/ARM64 通用） | `https://downloads.apache.org/kafka/4.4.0/kafka_2.13-4.4.0.tgz` | `5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d` |
| `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`（x86_64） | `https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz` | `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e` |
| `OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz`（ARM64） | `https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz` | `8c72816a6b308842d5ed1f13e5826b69c567da4784f7238d7e800efa71fe54b1` |

> **Tencent Kona JDK 21.0.13.1 使用方式**：Kafka 4.4 官方支持 Java 17/21/25，Kona 21.0.13.1 是 OpenJDK 21 发行版，可直接用于 Kafka 4.4；请从官方发布页选择与本机架构匹配的 x86_64 或 aarch64 包。
> ① 已有解压目录：三台分别设置 `JAVA_HOME=/opt/TencentKona-21.0.13.1` 执行安装，脚本检测到 Java ≥17 后直接写入 `/etc/kafka/kafka.env`；
> ② 使用压缩包：设置 `JAVA_TARBALL=/path/TencentKona*.tar.gz`，或把 `TencentKona*.tar.gz` 放到脚本同目录/`/usr/local/src/`，脚本会解压安装到 `/opt/java/temurin-21`（目录名沿用）并写 `/etc/profile.d/kafka-java.sh`；
> ③ 内置 Temurin SHA256 只对内置的 Temurin x64/aarch64 官方文件名生效，Kona 包不套用该值（默认告警并通过 `tar -tzf` 完整性检查）；如需强校验请设置 `JAVA_SHA256=<Kona 包 sha256>`。

## 4. 三台部署

### 4.1 第 1 台（生成 cluster id）

```bash
cd kafka/04-cluster-binary
sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
     bash install-kafka-node.sh
```

脚本按本机 IP 自动识别节点（`kafka1`），首次初始化时自动生成 KRaft cluster id 并 format，同时保存到 `/etc/kafka/cluster.id`，并打印后续两台要使用的命令。查看 cluster id：

```bash
sudo cat /etc/kafka/cluster.id
# 例如：5L6g3nShT-eMCtK--X86sw
```

> 也可以预先准备一个 cluster id（Kafka 工具 `kafka-storage.sh random-uuid` 生成，任意节点首次 format 前尚无 Kafka 时可由已有环境生成），在**三台**都通过 `KAFKA_CLUSTER_ID=<id>` 传入。
>
> **注意：不要在另外两台上重复只执行 4.1 的命令（不传 `KAFKA_CLUSTER_ID`）**。未传 `KAFKA_CLUSTER_ID` 时每个节点都会各自生成不同的 cluster id 并格式化自己的数据目录，导致三节点无法加入同一个 KRaft quorum；脚本现已对非首节点首次安装强制要求传入 `KAFKA_CLUSTER_ID`。

### 4.2 第 2、3 台（复用同一 cluster id）

将 `<cluster-id>` 替换为第 1 台输出的值，在另外两台分别执行：

```bash
sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
     KAFKA_CLUSTER_ID="<cluster-id>" \
     bash install-kafka-node.sh
```

或通过统一入口（等价，三台分别执行，第 1 台先执行）：

```bash
sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、模板文件、`KAFKA_CLUSTER_NODES`（恰好 3 个 `name=IPv4`，名称/IP/node.id 不重复）及 `KAFKA_CLUSTER_ID` 格式；
2. 按本机 IP 匹配节点并确定 `NODE_NAME`/`NODE_ID`/`NODE_IP`（多网卡无法唯一匹配时用 `KAFKA_NODE_NAME=kafka1` 指定；重复执行时会读取 `/etc/kafka/cluster.env` 中上次参数）；
3. 识别操作系统/检查基础工具，定位或下载 Kafka 包并 SHA256 校验；
4. 检查 Java：`JAVA_HOME` 或系统 `java` ≥ 17 直接使用（支持 `JAVA_HOME` 指向 Tencent Kona JDK 21）；否则定位本地 JDK 包（`JAVA_TARBALL` → 脚本同目录/`/usr/local/src/` 通配符 `OpenJDK21U-jdk_*linux_hotspot*.tar.gz` 或 `TencentKona*.tar.gz`），未找到才下载 Temurin，解压安装到 `/opt/java/temurin-21`（目录名沿用兼容）并写 `/etc/profile.d/kafka-java.sh`；
5. 停止已有 `kafka` 服务并检查 9092/9093 端口，解压安装 `/opt/kafka`（替换旧二进制，保留 `/var/lib/kafka/data` 数据）；
6. 创建系统用户 `kafka`，目录 `/etc/kafka`、`/var/lib/kafka/data`、`/var/log/kafka`；生成 `/etc/kafka/kafka.env`（`JAVA_HOME`、`KAFKA_HEAP_OPTS`、`LOG_DIR`）；
7. 按模板生成 `/etc/kafka/server.properties`（写入 `node.id`、`__NODE_IP__`、三节点 `controller.quorum.voters`，0640 root:kafka）；
8. 首次初始化：已有 `meta.properties` 则跳过 format 并同步 `cluster.id`；否则使用传入的 `KAFKA_CLUSTER_ID`（首台未传则自动生成），执行 `kafka-storage.sh format -t <cluster-id> -c /etc/kafka/server.properties`（**静态 voters 使用普通 `format`，不是 `--standalone`**），写 `/etc/kafka/cluster.id` 与 `/etc/kafka/cluster.env`；
9. 安装 `/etc/systemd/system/kafka.service`，`daemon-reload`、`enable`、`restart`，等待本机进程稳定运行（默认最多 90 秒）；
10. 打印节点结果、cluster id、其余节点命令与 `verify.sh` 用法；可选 `WAIT_CLUSTER_TIMEOUT=120` 等待整个集群 metadata quorum 收敛。

三台都安装完成后，在**任意一台**执行验证：

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

> 说明：三台可以顺序执行；第 1/2 台启动时 controller 尚未凑齐多数派，进程可能等待、尚不能对外服务，属正常现象。默认安装脚本只等待本机进程稳定运行，不强制等待整个集群；三台完成后 `verify.sh` 会确认 3 voter/leader/3 broker。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `KAFKA_CLUSTER_NODES` | 无（必填，或复用已保存的 `/etc/kafka/cluster.env`） | `kafka1=IP1,kafka2=IP2,kafka3=IP3`，恰好 3 个节点，三台一致 |
| `KAFKA_CLUSTER_ID` | 首台自动生成；已有数据沿用 `meta.properties` | KRaft cluster id，三台必须一致；格式为 `kafka-storage.sh random-uuid` 生成的字符串 |
| `KAFKA_NODE_NAME` | 自动按本机 IP 匹配 | 显式指定本机节点名（如 `kafka1`），多网卡/匹配不唯一时使用 |
| `KAFKA_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验（仅特殊网络场景） |
| `KAFKA_VER` | `4.4.0` | 目标版本（接受 `4.4.0` 或 `v4.4.0`） |
| `KAFKA_SCALA_VER` | `2.13` | Kafka 包 Scala 版本（包名 `kafka_<scala>-<ver>.tgz`） |
| `KAFKA_ARCH` | `uname -m` | 目标机器架构（用于选择 Temurin JDK 包；Kafka tgz 与架构无关） |
| `KAFKA_TARBALL` | 空 | 指定本地 Kafka 压缩包路径 |
| `KAFKA_DOWNLOAD_URL` | 官方地址 | 覆盖 Kafka 下载地址（内网镜像） |
| `KAFKA_HEAP_OPTS` | `-Xms512m -Xmx512m` | Kafka JVM 堆参数，写入 `kafka.env` |
| `KAFKA_SHA256` | 4.4.0 内置值 | 覆盖 Kafka 包 SHA256 |
| `KAFKA_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 Kafka SHA256（仍做 tar 完整性检查） |
| `JAVA_HOME` | 空 | 指定优先使用的 Java（要求 ≥ 17；可指向 Tencent Kona JDK 21 解压目录） |
| `JAVA_TARBALL` | 空 | 指定本地 JDK 压缩包路径（支持 Temurin `OpenJDK21U-*` 与 Tencent Kona `TencentKona*.tar.gz`） |
| `JAVA_DOWNLOAD_URL` | Adoptium 地址 | 覆盖 Temurin JDK 下载地址 |
| `JAVA_SHA256` | Temurin x64/aarch64 官方包内置 | 覆盖 JDK 包 SHA256；仅对内置 Temurin x64/aarch64 官方文件名使用内置值，Tencent Kona 等其它包未内置时告警并通过 `tar` 完整性检查，可用本变量指定强校验值 |
| `JAVA_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 JDK SHA256 |
| `WAIT_TIMEOUT` | `90` | 等待本机 Kafka 进程稳定运行超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 等待整个集群 metadata quorum（3 voter + leader）收敛超时（秒）；`0` 不等待，三台完成后执行 `verify.sh` |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/kafka` | Kafka 4.4.0 二进制与脚本（`bin/kafka-server-start.sh`、`kafka-storage.sh`、`kafka-metadata-quorum.sh`、`kafka-cluster.sh` 等） |
| `/etc/kafka/server.properties` | 集群节点配置（`process.roles=broker,controller`、`node.id`、`controller.quorum.voters`、`listeners`/`advertised.listeners`、`log.dirs=/var/lib/kafka/data` 等，0640 root:kafka） |
| `/etc/kafka/kafka.env` | systemd 环境变量：`JAVA_HOME`、`KAFKA_HEAP_OPTS`、`LOG_DIR=/var/log/kafka`（0640 root:kafka） |
| `/etc/kafka/cluster.env` | 本节点集群元数据：`KAFKA_CLUSTER_NODES`、`KAFKA_CLUSTER_ID`、`KAFKA_NODE_NAME`、`KAFKA_NODE_ID`、`KAFKA_NODE_IP`（0640 root:kafka；重复执行/`verify.sh`/`manage.sh` 自动读取） |
| `/etc/kafka/cluster.id` | KRaft cluster id（0640 root:kafka） |
| `/var/lib/kafka/data` | 数据与 KRaft 元数据目录（`meta.properties` 所在位置，0750 kafka:kafka） |
| `/var/log/kafka` | Kafka 日志目录（`LOG_DIR`，0750 kafka:kafka） |
| `/etc/systemd/system/kafka.service` | systemd 单元（`User=kafka`、`EnvironmentFile=/etc/kafka/kafka.env`、`Restart=on-failure`、`SuccessExitStatus=143`、`LimitNOFILE=65535`、`TimeoutStopSec=120`） |
| `/etc/profile.d/kafka-java.sh` | 仅当使用 `/opt/java/temurin-21` 时写入，导出 `JAVA_HOME` 与 `PATH` |

`server.properties` 主要配置：

```properties
process.roles=broker,controller
node.id=<1|2|3>
controller.quorum.voters=1@IP1:9093,2@IP2:9093,3@IP3:9093
listeners=PLAINTEXT://:9092,CONTROLLER://:9093
advertised.listeners=PLAINTEXT://<本机IP>:9092,CONTROLLER://<本机IP>:9093
controller.listener.names=CONTROLLER
inter.broker.listener.name=PLAINTEXT
listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
log.dirs=/var/lib/kafka/data
default.replication.factor=3
min.insync.replicas=2
offsets.topic.replication.factor=3
transaction.state.log.replication.factor=3
transaction.state.log.min.isr=2
share.coordinator.state.topic.replication.factor=3
share.coordinator.state.topic.min.isr=2
num.partitions=3
auto.create.topics.enable=false
group.initial.rebalance.delay.ms=0
log.retention.hours=168
```

> 集群形态与裸机单机（`01-standalone`）的关键区别：单机使用动态 quorum（`controller.quorum.bootstrap.servers` + `format --standalone`），本集群使用**静态 voters**（`controller.quorum.voters` + `format -t <id> -c ...`），两者不要混用。

## 7. 验证脚本说明

`verify.sh` 在任意一个已安装 Kafka 的集群节点执行，自动从 `/etc/kafka/cluster.env`（或 `/etc/kafka/server.properties` 的 `controller.quorum.voters`）解析三节点地址（也可用 `KAFKA_CLUSTER_NODES` 覆盖），自动加载 `kafka.env` 中的 `JAVA_HOME`：

1. `kafka-metadata-quorum.sh --bootstrap-server <IP1:9092,IP2:9092,IP3:9092> describe --status`：
   `ClusterId`/`LeaderId` 非空、`CurrentVoters` 按 `"id"` 计数=3，且包含三个节点 `IP:9093`；
2. `kafka-cluster.sh api-versions --bootstrap-server ...`：输出包含三个节点 IP，且 `isFenced=false` 数量=3；
3. 创建测试 topic `kafka-verify-<时间戳>`（3 分区 / 3 副本），校验 `PartitionCount=3`、`ReplicationFactor=3`、3 个分区 `Replicas` 与 `ISR` 均为 3；
4. 跨节点读写：向节点 1 `${IP1}:9092` produce 3 条消息，从节点 3 `${IP3}:9092` consume 3 条并核对内容；
5. 删除测试 topic；失败时通过 trap 尽力清理测试 topic 与临时文件。

退出码 `0` 表示全部通过；非 0 时输出 `[ERROR]` 原因。

手工验证示例：

```bash
export JAVA_HOME=$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env)
BOOT="192.168.10.11:9092,192.168.10.12:9092,192.168.10.13:9092"
/opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server "$BOOT" describe --status
/opt/kafka/bin/kafka-cluster.sh api-versions --bootstrap-server "$BOOT"
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOT" --list
```

## 8. 故障演练（停 1 节点仍可读写）

3 节点集群可停 1 个节点仍保持控制器多数派（2/3）与至少 2 个数据副本（副本因子 3、`min.insync.replicas=2`）：

```bash
# 1) 先建故障演练 topic 并确认 ISR=3
BOOT="192.168.10.11:9092,192.168.10.12:9092,192.168.10.13:9092"
export JAVA_HOME=$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env)
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOT" --create --topic fault-drill --partitions 3 --replication-factor 3
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOT" --describe --topic fault-drill

# 2) 在 kafka3（192.168.10.13）停服（也可在该节点执行 ./manage.sh cluster-binary stop）
sudo systemctl stop kafka

# 3) 等待 ISR 收敛为 2（通常数秒~数十秒；剩余节点仍满足 2/3 控制器多数派）
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOT" --describe --topic fault-drill
/opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server "$BOOT" describe --status

# 4) 通过剩余节点写入/读取：acks=all + min.insync=2 成功
printf '%s\n' 'fault-drill-after-kafka3-down' | /opt/kafka/bin/kafka-console-producer.sh \
  --bootstrap-server 192.168.10.11:9092 --topic fault-drill --producer-property acks=all
/opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server 192.168.10.12:9092 \
  --topic fault-drill --from-beginning --max-messages 1 --timeout-ms 20000

# 5) 恢复 kafka3 并等待回归 3 broker / ISR=3
sudo systemctl start kafka
# 查看 kafka3：systemctl status kafka；journalctl -u kafka -n 100
# 等待后重新执行完整验证（三节点全部恢复后才应通过）
bash verify.sh

# 6) 清理演练 topic
/opt/kafka/bin/kafka-topics.sh --bootstrap-server "$BOOT" --delete --topic fault-drill
```

说明：

- 停 1 节点后 `verify.sh` 因要求 3/3 健康会失败，属预期；请用剩余节点做上述手工读写验证；
- 若立即写入遇到 `NOT_ENOUGH_REPLICAS`，说明 ISR 尚未从 3 收敛到 2，等待 `Isr` 列变为 2 个副本后重试即可；
- 控制台消费出现 `KIP-848` 提示为正常告警，可忽略；
- 不要同时停 2 个节点（会失去 2/3 控制器多数派，集群不可读写）。

## 9. 统一运维入口（manage.sh）

```bash
./manage.sh cluster-binary deploy    # 部署本机节点（需 root + KAFKA_CLUSTER_NODES；第 1 台先执行生成 cluster id）
./manage.sh cluster-binary status    # 本机 systemd + 版本 + metadata quorum + broker 注册 + topics
./manage.sh cluster-binary verify    # 执行 04-cluster-binary/verify.sh
./manage.sh cluster-binary start     # systemctl start kafka（本机）
./manage.sh cluster-binary stop      # systemctl stop kafka（本机）
./manage.sh cluster-binary restart   # systemctl restart kafka 并等待本机服务稳定
./manage.sh cluster-binary upgrade 4.5.0   # 输出逐节点滚动升级步骤（不自动执行）
```

其它形态（`single` 裸机单机、`docker` Docker 单机、`cluster` Docker 3 容器集群、`node-stop/node-start` 仅 `cluster`）保持不变，详见 [`../README.md`](../README.md)。

## 10. 防火墙

仅内网放通，`9093` 控制器端口禁止暴露公网：

```bash
# CentOS / firewalld（示例网段 192.168.10.0/24）
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port=9092 protocol=tcp accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port=9093 protocol=tcp accept'
firewall-cmd --reload

# Ubuntu / ufw
ufw allow from 192.168.10.0/24 to any port 9092 proto tcp
ufw allow from 192.168.10.0/24 to any port 9093 proto tcp
```

## 11. 升级、重置与回滚

- **滚动升级（推荐）**：`./manage.sh cluster-binary upgrade <版本>` 打印步骤；核心流程为逐节点执行
  `sudo KAFKA_VER=<版本> KAFKA_CLUSTER_NODES="<原节点列表>" KAFKA_CLUSTER_ID="<原 cluster id>" bash install-kafka-node.sh`，
  每次只升级 1 台并确认 `verify.sh` 恢复 3 broker/3 voter/leader 后再下一台（每次保留 2/3 节点可用）。已有 `meta.properties` 时安装脚本会跳过 format 并沿用原 cluster id。
- **跨版本升级**：全部节点运行新版本且集群健康后，再按需升级 KRaft 元数据版本：
  ```bash
  export JAVA_HOME=$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env)
  BOOT="192.168.10.11:9092,192.168.10.12:9092,192.168.10.13:9092"
  /opt/kafka/bin/kafka-features.sh --bootstrap-server "$BOOT" describe
  /opt/kafka/bin/kafka-features.sh --bootstrap-server "$BOOT" upgrade --release-version <主.次版本，例如 4.5>
  ```
  元数据版本升级后旧版本 broker 可能无法加入，务必确认三节点均已升级且健康再执行。
- **备份**：升级前备份 `/etc/kafka`、`/opt/kafka` 与 `/var/lib/kafka/data`（停服备份可保证一致）。
- **回滚**：停服后恢复旧 `/opt/kafka` 与 `/etc/kafka` 备份，`systemctl start kafka`，执行 `verify.sh`。
- **清空数据重新组网**（三台分别清空后，按第 4 节顺序重新初始化：第 1 台自动生成或显式传入 cluster id，第 2/3 台传入同一个 `KAFKA_CLUSTER_ID`）：
  ```bash
  sudo systemctl stop kafka
  sudo rm -rf /var/lib/kafka/data/* /etc/kafka/cluster.id /etc/kafka/cluster.env
  # 第 1 台
  sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" bash install-kafka-node.sh
  # 第 2/3 台（<cluster-id> 为第 1 台输出的 /etc/kafka/cluster.id）
  sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
       KAFKA_CLUSTER_ID="<cluster-id>" bash install-kafka-node.sh
  ```
- **单节点重装**：脚本检测到已有 `meta.properties` 会保留数据并沿用其中 cluster id；若该节点此前是单机或其它集群（数据目录非空但缺少 `meta.properties` 会告警跳过 format），请人工确认并清理数据目录后重装。

## 12. 常见问题

- **首台/第二台启动后没有 leader 或端口暂未监听**：静态 voters 3 节点需要 2/3 节点在线才能选出 controller leader；确认三台都完成安装并启动、`9092`/`9093` 互通、`KAFKA_CLUSTER_ID` 与 `controller.quorum.voters` 完全一致，然后执行 `verify.sh`。
- **三节点 cluster id 不一致**：检查三台 `/etc/kafka/cluster.id` 与数据目录 `meta.properties` 的 `cluster.id`；本方案要求三台使用同一个 cluster id（由第 1 台生成后传给另外两台）。若已各自生成并 format（例如三台都执行了第 1 台命令且未传 `KAFKA_CLUSTER_ID`），需清空数据目录重新用同一 id 初始化。
  **恢复步骤（三节点均停止后执行；会清空 Kafka 数据，仅用于新建/测试集群）**：
  ```bash
  # 三台都执行：停止服务并清理本机数据与本地 cluster id
  sudo systemctl stop kafka
  sudo find /var/lib/kafka/data -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  sudo rm -f /etc/kafka/cluster.id /etc/kafka/cluster.env
  # 在任意一台生成统一 cluster id（或在清理前从任意一台读取 /etc/kafka/cluster.id 复用）
  export JAVA_HOME=$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env)
  /opt/kafka/bin/kafka-storage.sh random-uuid
  # 三台分别执行（把 <SHARED_ID> 替换为上面输出的同一个值）
  sudo KAFKA_CLUSTER_NODES="kafka1=10.192.135.55,kafka2=10.192.135.56,kafka3=10.192.135.57" \
       KAFKA_CLUSTER_ID="<SHARED_ID>" bash install-kafka-node.sh
  ```
  若想保留首台（`kafka1`）已有数据，可仅清空另外两台的 `/var/lib/kafka/data` 与 `/etc/kafka/cluster.id`，然后用首台 `/etc/kafka/cluster.id` 的值作为 `KAFKA_CLUSTER_ID` 重装另外两台，最后三台一起 `systemctl restart kafka` 并执行 `bash verify.sh`。
- **`kafka-metadata-quorum.sh` 的 CurrentVoters 数量不对**：检查三台 `server.properties` 的 `controller.quorum.voters` 是否完全一致（`1@IP1:9093,2@IP2:9093,3@IP3:9093`），节点名/IP 是否与 `KAFKA_CLUSTER_NODES` 一致。
- **`api-versions` 看不到某节点或 `isFenced: true`**：查看该节点 `systemctl status kafka`、`journalctl -u kafka -n 100` 与 `/var/log/kafka/server.log`，确认 cluster id、voters、端口与数据目录权限（`kafka:kafka 0750`）。
- **Java 版本要求**：Kafka 4.4 要求 Java 17+（支持 17/21/25）；系统 Java 8/11 无法启动，脚本会自动安装 Temurin JDK 21 到 `/opt/java/temurin-21`，并通过 `/etc/kafka/kafka.env` 注入 `JAVA_HOME`。手工执行 CLI 前可 `export JAVA_HOME=$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env)`。
- **Kafka CLI 启动很慢/验证偶发超时**：检查 `/etc/hosts` 是否包含本机主机名映射（如 `127.0.0.1 $(hostname)`）。部分环境 DNS 会把主机名解析到 IPv6 link-local 或解析超时，导致每次 Java CLI 启动耗时 10~20 秒；安装脚本会自动补充该映射到 `/etc/hosts`，已有节点可手工添加后重试。
- **端口冲突**：同一台机器不要同时运行裸机单机/单机 Docker 与本集群（都会占用 9092/9093）；安装脚本会停止旧 `kafka` 服务并检查端口。
- **`offsets.topic.min.insync.replicas` 不是有效配置**：不要添加；内部主题最小 ISR 使用 `transaction.state.log.min.isr`、`share.coordinator.state.topic.min.isr` 及 `min.insync.replicas`。
- **安全**：默认全部 listener 为 `PLAINTEXT`、无 SASL/ACL/TLS，仅用于内网/测试；生产必须启用 SASL + TLS 与 ACL，并限制 `9092`/`9093` 来源（控制器端口仅节点互信），详见 `docs/port-plan.md`。
