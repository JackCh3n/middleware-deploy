# Apache Kafka 4.4.0 裸机单机形态（01-standalone）

本目录提供 Kafka 4.4.0 在 Linux 裸机上的单机部署脚本：**KRaft 模式（无 ZooKeeper）**，单节点同时承担 `broker,controller` 角色，使用 Kafka 4.4 推荐的**动态 quorum**（`controller.quorum.bootstrap.servers` + `kafka-storage.sh format --standalone`），由 systemd 托管为 `kafka` 服务。

- Kafka 版本：**4.4.0**，二进制包 `kafka_2.13-4.4.0.tgz`（**Kafka 二进制包与 CPU 架构无关，x86_64 / ARM64 通用**）
- 官方下载页：
  - Apache Kafka：`https://kafka.apache.org/downloads`
  - Adoptium Temurin JDK 21（x86_64/aarch64）：`https://adoptium.net/temurin/releases/?version=21`
  - Tencent Kona JDK 21（x86_64/aarch64）：`https://github.com/Tencent/TencentKona-21/releases`
- 运行依赖：Java 17/21/25（官方支持，推荐 21/25）；系统无 Java 或主版本 < 17 时，脚本按机器架构自动安装 **Temurin JDK 21.0.13.1+2**（x86_64/aarch64）到 `/opt/java/temurin-21`；也支持 **Tencent Kona JDK 21.0.13.1**（OpenJDK 21 发行版）：已解压目录用 `JAVA_HOME` 指定，或通过 `JAVA_TARBALL=/path/TencentKona*.tar.gz` 由脚本安装
- 兼容系统：CentOS/RHEL 7/8/9（yum 分支）、银河麒麟 Kylin V10（yum 分支）、Ubuntu 20.04/22.04（apt 分支），支持 x86_64 / aarch64，要求 systemd 环境
- 默认端口：客户端 `9092`（PLAINTEXT）、KRaft 控制器 `9093`（CONTROLLER，容器/裸机监听）

## 1. 一键安装

```bash
cd kafka/01-standalone
sudo bash install-kafka.sh
```

脚本执行流程：

1. 校验 root、模板文件、版本号，识别操作系统（yum / apt 双分支）并检查基础工具（已有工具时不访问软件源，适配离线）；
2. 定位本地 Kafka 压缩包（优先 `KAFKA_TARBALL` → 脚本同目录 → `/usr/local/src/`），未找到才下载；校验压缩包完整性与 SHA256（4.4.0 内置官方值）；
3. 检查 Java：`JAVA_HOME` 或系统 `java` 主版本 ≥ 17 直接使用（可指向 Tencent Kona JDK 21 解压目录）；否则定位本地 JDK 包（`JAVA_TARBALL` → 脚本同目录/`/usr/local/src/` 通配符 `OpenJDK21U-jdk_*linux_hotspot*.tar.gz` 或 `TencentKona*.tar.gz`），未找到才下载 Temurin；解压安装到 `/opt/java/temurin-21`（目录名沿用兼容）并写 `/etc/profile.d/kafka-java.sh`；
4. 停止已有 `kafka` 服务并检查 `9092`/`9093` 端口；
5. 解压 Kafka 到临时目录，安装到 `/opt/kafka`（替换旧二进制，保留 `/var/lib/kafka/data` 数据）；
6. 创建系统用户/组 `kafka`，创建 `/etc/kafka`、`/var/lib/kafka/data`、`/var/log/kafka` 并设置权限；
7. 生成 `/etc/kafka/kafka.env`（`JAVA_HOME`、`KAFKA_HEAP_OPTS`、`LOG_DIR=/var/log/kafka`，权限 0640 root:kafka）；
8. 由 `server.properties` 模板替换 `__ADVERTISE_IP__` 生成 `/etc/kafka/server.properties`（权限 0640 root:kafka）；
9. 首次初始化：`kafka-storage.sh random-uuid` 生成 cluster id 保存到 `/etc/kafka/cluster.id`，再执行 `kafka-storage.sh format --standalone -t <id> -c /etc/kafka/server.properties`；如数据目录已存在 `meta.properties` 则跳过 format 并保留数据；
10. 安装 `/etc/systemd/system/kafka.service`，`daemon-reload`、`enable`、`restart`；
11. 等待 metadata quorum 就绪（`kafka-metadata-quorum.sh describe --status` 出现 `ClusterId`/`LeaderId`），随后验证 `kafka-topics.sh --version`、metadata quorum、创建测试 topic、produce、consume 校验消息、删除 topic，并打印汇总信息。

安装脚本可重复执行：已安装场景会停服、替换二进制、按模板重新生成配置、保留数据且不重复 format，然后重启并重新验证。

## 2. 离线准备（无外网环境）

脚本优先使用本地压缩包，不会访问网络。把下面对应架构的文件放到 `/usr/local/src/` 或 `01-standalone/` 目录即可（也可用 `KAFKA_TARBALL` / `JAVA_TARBALL` 显式指定）；官方下载页：Kafka `https://kafka.apache.org/downloads`、Temurin `https://adoptium.net/temurin/releases/?version=21`、Tencent Kona `https://github.com/Tencent/TencentKona-21/releases`：

| 文件 | 下载地址 | SHA256 |
| --- | --- | --- |
| `kafka_2.13-4.4.0.tgz`（x86_64/ARM64 通用） | `https://downloads.apache.org/kafka/4.4.0/kafka_2.13-4.4.0.tgz` | `5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d` |
| `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`（x86_64） | `https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz` | `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e` |
| `OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz`（ARM64） | `https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_aarch64_linux_hotspot_21.0.13.1_2.tar.gz` | `8c72816a6b308842d5ed1f13e5826b69c567da4784f7238d7e800efa71fe54b1` |

说明：

- **Kafka 二进制包只有一份**：`kafka_2.13-4.4.0.tgz` 为 JVM 包，与 CPU 架构无关，x86_64 与 ARM64 使用同一个文件；只需按本机架构准备 JDK 包（x86_64 或 aarch64）；
- 若机器已有 Java 17/21/25（例如系统 OpenJDK 21），可只准备 Kafka 包，不会使用 JDK 包；
- 若系统只有 Java 8/11，脚本会安装 `/opt/java/temurin-21` 并写入 `/etc/kafka/kafka.env`；
- 脚本本地搜索 JDK 包使用通配符 `OpenJDK21U-jdk_*linux_hotspot*.tar.gz` 与 `TencentKona*.tar.gz`，文件名需保持发行版命名；
- **Tencent Kona JDK 21.0.13.1**：Kafka 4.4 官方支持 Java 21，Kona 21.0.13.1 属 OpenJDK 21 发行版可直接运行；请从官方发布页选择与本机架构匹配的 x86_64 或 aarch64 包；内置 SHA256 仅对内置 Temurin x64/aarch64 官方文件名生效，Kona 包不套用该值（默认输出告警并通过 `tar -tzf` 完整性检查），需要强校验时设置 `JAVA_SHA256=<Kona 包 sha256>`；
- 未找到本地包且无法下载时，脚本会输出离线指引后退出；
- 离线验证示例：`sha256sum /usr/local/src/kafka_2.13-4.4.0.tgz /usr/local/src/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`（ARM64 替换为 `...aarch64...` 文件）。

典型离线安装命令：

```bash
sudo bash install-kafka.sh
# 或显式指定包路径（x86_64 示例；ARM64 请换成 aarch64 JDK 包）
sudo KAFKA_TARBALL=/usr/local/src/kafka_2.13-4.4.0.tgz \
     JAVA_TARBALL=/usr/local/src/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz \
     bash install-kafka.sh

# 使用 Tencent Kona JDK 21.0.13.1（二选一：直接指定已解压 JAVA_HOME，或指定对应架构的 JDK 压缩包）
sudo JAVA_HOME=/opt/TencentKona-21.0.13.1 bash install-kafka.sh
sudo KAFKA_TARBALL=/usr/local/src/kafka_2.13-4.4.0.tgz \
     JAVA_TARBALL=/usr/local/src/TencentKona-21.0.13.1-x86_64.tar.gz \
     bash install-kafka.sh
```

## 3. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `KAFKA_VER` | `4.4.0` | 目标版本，也接受 `v4.4.0`（自动去掉 `v`） |
| `KAFKA_SCALA_VER` | `2.13` | Kafka 包 Scala 版本（包名 `kafka_<scala>-<ver>.tgz`） |
| `KAFKA_ARCH` | `uname -m` | 目标机器架构（用于选择 Temurin JDK 包；Kafka tgz 与架构无关，可用 `KAFKA_TARBALL` 任意指定） |
| `KAFKA_TARBALL` | 空 | 指定本地 Kafka 压缩包路径，跳过本地查找与下载 |
| `KAFKA_DOWNLOAD_URL` | 官方地址 | 覆盖 Kafka 下载地址（例如内网镜像） |
| `KAFKA_ADVERTISE_IP` | 自动探测 | 对外通告 IP；默认取本机首个非回环 IPv4（探测不到回退 `127.0.0.1`），脚本校验 IPv4 合法性 |
| `KAFKA_HEAP_OPTS` | `-Xms512m -Xmx512m` | Kafka JVM 堆参数，写入 `/etc/kafka/kafka.env` |
| `KAFKA_SHA256` | 4.4.0 内置值 | 覆盖 Kafka 包 SHA256（64 位 hex） |
| `KAFKA_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 Kafka SHA256（仍做 tar 完整性检查） |
| `JAVA_HOME` | 空 | 指定优先使用的 Java（要求 ≥ 17；可指向 Tencent Kona JDK 21 解压目录）；脚本会把最终使用的路径写入 `kafka.env` |
| `JAVA_TARBALL` | 空 | 指定本地 JDK 压缩包路径（支持 Temurin `OpenJDK21U-*` 与 Tencent Kona `TencentKona*.tar.gz`；系统 Java 不满足时使用） |
| `JAVA_DOWNLOAD_URL` | Adoptium 地址 | 覆盖 Temurin JDK 下载地址 |
| `JAVA_SHA256` | Temurin x64/aarch64 官方包内置 | 覆盖 JDK 包 SHA256；仅对内置 Temurin x64/aarch64 官方文件名使用内置值，Tencent Kona 等其它包未内置时告警并通过 `tar` 完整性检查，可用本变量指定强校验值 |
| `JAVA_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 JDK SHA256 |
| `WAIT_TIMEOUT` | `90` | 等待 Kafka 就绪超时（秒） |

示例：

```bash
# 本机仅本地访问，advertise 使用 127.0.0.1
sudo KAFKA_ADVERTISE_IP=127.0.0.1 bash install-kafka.sh

# 调大 JVM 堆（按机器内存调整）
sudo KAFKA_HEAP_OPTS="-Xms1g -Xmx2g" bash install-kafka.sh

# 指定内网镜像下载 Kafka
sudo KAFKA_DOWNLOAD_URL=http://mirror.example.com/kafka/kafka_2.13-4.4.0.tgz bash install-kafka.sh
```

## 4. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/kafka` | Kafka 4.4.0 二进制与脚本（`bin/kafka-server-start.sh`、`kafka-storage.sh`、`kafka-metadata-quorum.sh`、`kafka-cluster.sh` 等） |
| `/etc/kafka/server.properties` | 单机 KRaft 配置（`process.roles=broker,controller`、`node.id=1`、`controller.quorum.bootstrap.servers`、`listeners`/`advertised.listeners`、`log.dirs=/var/lib/kafka/data` 等，0640 root:kafka） |
| `/etc/kafka/kafka.env` | systemd 环境变量：`JAVA_HOME`、`KAFKA_HEAP_OPTS`、`LOG_DIR=/var/log/kafka`（0640 root:kafka） |
| `/etc/kafka/cluster.id` | 首次 format 生成的 KRaft cluster id（0640 root:kafka；已有数据时与 `meta.properties` 同步） |
| `/var/lib/kafka/data` | 数据与 KRaft 元数据目录（`meta.properties` 所在位置，0750 kafka:kafka） |
| `/var/log/kafka` | Kafka 日志目录（`LOG_DIR`，0750 kafka:kafka） |
| `/etc/systemd/system/kafka.service` | systemd 单元（`User=kafka`、`EnvironmentFile=/etc/kafka/kafka.env`、`Restart=on-failure`、`SuccessExitStatus=143`、`LimitNOFILE=65535`、`TimeoutStopSec=120`） |
| `/etc/profile.d/kafka-java.sh` | 仅当使用 `/opt/java/temurin-21` 时写入，导出 `JAVA_HOME` 与 `PATH` |

`server.properties` 主要配置：

```properties
process.roles=broker,controller
node.id=1
controller.quorum.bootstrap.servers=<advertise_ip>:9093
listeners=PLAINTEXT://:9092,CONTROLLER://:9093
advertised.listeners=PLAINTEXT://<advertise_ip>:9092,CONTROLLER://<advertise_ip>:9093
controller.listener.names=CONTROLLER
inter.broker.listener.name=PLAINTEXT
listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
log.dirs=/var/lib/kafka/data
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1
share.coordinator.state.topic.replication.factor=1
share.coordinator.state.topic.min.isr=1
num.partitions=1
auto.create.topics.enable=false
group.initial.rebalance.delay.ms=0
log.retention.hours=168
num.network.threads=3
num.io.threads=8
socket.request.max.bytes=104857600
```

> 单机裸机采用动态 quorum（`controller.quorum.bootstrap.servers`），不要手工添加静态 `controller.quorum.voters`。Docker 官方镜像则必须使用静态 voters 环境变量，区别见 `../README.md` 的常见问题。

## 5. 验证

安装脚本末尾已自动验证；后续可执行 `../manage.sh single verify`，或手工执行：

```bash
systemctl status kafka --no-pager

# 版本（Kafka 4.4 新工具；kafka-broker-api-versions.sh 已废弃会告警，不要使用）
/opt/kafka/bin/kafka-topics.sh --version
/opt/kafka/bin/kafka-cluster.sh cluster-id --bootstrap-server 127.0.0.1:9092

# KRaft metadata quorum：应输出 ClusterId / LeaderId / CurrentVoters
/opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server 127.0.0.1:9092 describe --status

# topic 读写验证（测试 topic 名称带时间戳，验证后删除）
TOPIC="kafka-verify-$(date +%Y%m%d%H%M%S)"
/opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
  --create --topic "${TOPIC}" --partitions 1 --replication-factor 1
echo "hello-kafka-4.4.0" | /opt/kafka/bin/kafka-console-producer.sh \
  --bootstrap-server 127.0.0.1:9092 --topic "${TOPIC}"
/opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server 127.0.0.1:9092 \
  --topic "${TOPIC}" --from-beginning --max-messages 1 --timeout-ms 15000
/opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
  --delete --topic "${TOPIC}"
```

说明：

- 日志中的 `KIP-848` 消费提示属于正常告警，可忽略（也可加 `2>/dev/null`）；
- 若使用自动安装的 JDK 且当前 shell 未加载 `/etc/profile.d/kafka-java.sh`，手工执行 CLI 前可设置 `JAVA_HOME=/opt/java/temurin-21`；
- `manage.sh single` 会自动从 `/etc/kafka/kafka.env` 读取 `JAVA_HOME`；
- 若 CLI 长时间无响应，可检查主机名/DNS 解析是否正常，或用 `timeout 20 ...` 包裹命令。

## 6. systemd 管理

```bash
systemctl status kafka --no-pager
systemctl start kafka
systemctl stop kafka
systemctl restart kafka
systemctl enable kafka
journalctl -u kafka -n 100 --no-pager
journalctl -u kafka -f
```

- 服务单元：`/etc/systemd/system/kafka.service`；运行用户 `kafka:kafka`；
- 环境变量：`/etc/kafka/kafka.env`（修改后执行 `systemctl restart kafka` 生效）；
- 配置：`/etc/kafka/server.properties`（修改后执行 `systemctl restart kafka` 生效）；
- `Restart=on-failure`：异常退出 5 秒后自动拉起；正常 `systemctl stop` 不拉起；
- `SuccessExitStatus=143`：Kafka 4.x 收到 SIGTERM 后以 143 退出，视为正常停止（否则 systemd 会把 `stop` 标成 `failed`）；
- `LimitNOFILE=65535`、`TimeoutStopSec=120`（等待优雅关闭最长 120 秒）。

## 7. 升级与重复安装

- **重复执行安装脚本**：会停止服务、替换 `/opt/kafka`、按模板重新生成 `/etc/kafka` 配置与环境变量；`/var/lib/kafka/data` 数据保留，存在 `meta.properties` 时跳过 `format`，`cluster.id` 与数据目录保持一致。
- **手工升级/输出步骤**：`../manage.sh single upgrade 4.5.0`（接受 `4.5.0` 或 `v4.5.0`）只打印步骤，不自动执行；大致流程：
  1. 停服并备份 `/etc/kafka`、`/var/lib/kafka/data`；
  2. 准备新版本 `kafka_2.13-<版本>.tgz` 并校验 SHA256，执行 `KAFKA_VER=<版本> KAFKA_TARBALL=/path/... bash install-kafka.sh`（或解压覆盖 `/opt/kafka` 后 `systemctl restart kafka`）；
  3. 验证版本、metadata quorum 与 topic 读写；
  4. 跨版本升级时，全部节点升级完成后按需升级 KRaft 元数据版本：先 `kafka-features.sh --bootstrap-server 127.0.0.1:9092 describe` 查看当前 `metadata.version`，再执行 `kafka-features.sh --bootstrap-server 127.0.0.1:9092 upgrade --release-version <主.次版本>`（以 `describe` 输出与官方升级说明为准）；
  5. 回滚：恢复旧 `/opt/kafka` 与 `/etc/kafka` 后重启；元数据已升级时回滚前需确认兼容性。
- **备份建议**：升级前先 `systemctl stop kafka`，再 `cp -a /etc/kafka /etc/kafka.bak-时间` 与 `cp -a /var/lib/kafka/data /var/lib/kafka/data.bak-时间`。

## 8. 卸载 / 重置

完全卸载（**会删除全部 Kafka 数据**，请先确认已备份）：

```bash
sudo systemctl stop kafka
sudo systemctl disable kafka
sudo rm -f /etc/systemd/system/kafka.service
sudo systemctl daemon-reload
sudo rm -rf /opt/kafka /etc/kafka /var/lib/kafka /var/log/kafka
sudo userdel kafka 2>/dev/null || true
sudo groupdel kafka 2>/dev/null || true
# 如不再需要自动安装的 JDK 21：
sudo rm -rf /opt/java/temurin-21 /etc/profile.d/kafka-java.sh
```

仅重置 Kafka 数据（重新初始化 KRaft 存储）：

```bash
sudo systemctl stop kafka
sudo rm -rf /var/lib/kafka/data/* /etc/kafka/cluster.id
sudo bash install-kafka.sh   # 数据目录为空，会重新生成 cluster id 并 format --standalone
```

> 不要对已存在 `meta.properties` 的数据目录重复执行 `kafka-storage.sh format`；如需重置请按上述方式清空数据目录后由安装脚本重新初始化。

## 9. 注意事项

- **Java 版本**：Kafka 4.4 要求 Java 17+（支持 17/21/25），系统 Java 过低时脚本安装 Temurin JDK 21；不要用 Java 8/11 启动；
- **advertise 地址**：其他机器访问时必须把 `KAFKA_ADVERTISE_IP` 设为本机可达 IP（例如 `192.168.1.10`）；仅本机使用可设 `127.0.0.1`；
- **端口与防火墙**：客户端放行 `9092/tcp`；`9093/tcp` 为 KRaft 控制器端口，仅单机/节点间使用，不要暴露给业务网段；
  - CentOS：`firewall-cmd --permanent --add-port=9092/tcp --add-port=9093/tcp && firewall-cmd --reload`
  - Ubuntu：`ufw allow 9092/tcp && ufw allow 9093/tcp`
- **默认安全**：默认 `PLAINTEXT` 明文、无认证、无 ACL，仅适用于内网/测试环境；生产必须启用 SASL/TLS 并限制 `9092`/`9093` 访问来源；
- **自动创建 topic 已关闭**：`auto.create.topics.enable=false`，请显式创建 topic（或按需改回 `true` 并重启）；
- **端口冲突**：同一台机器不要同时运行裸机单机与 Docker 单机/集群（都会占用 9092）；
- **数据目录保护**：若数据目录非空但缺少 `meta.properties`，脚本会跳过 `format` 并告警，避免破坏疑似已有数据；请人工确认后清理再重装；
- **内存**：默认堆 `-Xms512m -Xmx512m`，生产可按数据量与机器内存通过 `KAFKA_HEAP_OPTS` 调整；
- **动态 quorum**：本形态首次格式化使用 `kafka-storage.sh format --standalone`，配置中使用 `controller.quorum.bootstrap.servers`；这与 Docker 镜像的静态 `controller.quorum.voters` 是两套官方支持的引导方式，详见 `../README.md`。
