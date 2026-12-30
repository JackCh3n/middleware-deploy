# 中间件部署方案总库

一套覆盖 **Redis / Nginx / MQTT(EMQX) / MySQL / Oracle / Memcached / etcd / MinIO / Kafka / Elasticsearch / Kibana** 十一大常用中间件的运维部署方案库。
每个中间件一个子目录（即一个独立方案），方案内按部署形态编号分级：
**01-standalone（裸机单机）→ 02-docker（Docker 单机）→ 03/04（集群 / 高可用）**；多机裸机场景提供 `04-cluster-binary` / `05-cluster-binary`（裸机二进制集群，systemd 托管）。

## 总目录结构

```text
middleware-deploy/
├── README.md                  # 本文件：总览与入口
├── manage.sh                  # 根目录统一运维入口（转发到各中间件 manage.sh）
├── docs/
│   ├── server-plan.md         # 服务器规划（示例 IP、机器分配、各方案最低机器数）
│   ├── port-plan.md           # 全中间件端口规划与防火墙放行清单
│   ├── arm-offline-deploy.md  # 信创/离线（ARM64 麒麟）部署指南：静态 Docker + 镜像离线导入
│   ├── memcached-test-report.md      # Memcached x86 真机测试报告（10.24.36.108）
│   ├── memcached-arm-test-report.md  # Memcached ARM64 真机测试报告（10.192.135.51 麒麟 V10）
│   ├── orchestration-test-report.md  # Redis/Nginx/MySQL/Oracle 编排形态真机测试报告（108 + 日本）
│   ├── oracle-aliyun-image-test.md   # 阿里云 lhrbest Oracle 19c 镜像 108 实测报告（含 cgroup v2 绕过）
│   ├── etcd-minio-test-report.md     # etcd / MinIO 及中间件版本升级真机测试报告（100/101/102）
│   ├── kafka-es-kibana-test-report.md # Kafka / Elasticsearch / Kibana 真机测试报告（100/101）
│   └── etcd-kafka-binary-cluster-test-report.md # etcd / Kafka 裸机二进制 3 节点集群真机测试报告（100/101/102）
├── common/
│   └── install-docker.sh      # 公共前置：Docker Engine + Compose 插件一键安装
├── redis/                     # Redis：单机 / Docker / 主从+哨兵 / 3主3从 Cluster(Docker) / 05-cluster-binary(裸机3节点×2实例)
├── nginx/                     # Nginx：源码单机 / Docker / Keepalived 双机高可用
├── mqtt/                      # MQTT(EMQX)：裸机 / Docker / 3 节点集群(Docker) / 04-cluster-binary(裸机3节点)
├── mysql/                     # MySQL 8.4 LTS（可选 MYSQL_VERSION=5.7.44 兼容分支）：裸机 / Docker / 一主二从 GTID(Docker) / 04-cluster-binary(裸机一主二从)
├── oracle/                    # Oracle：23ai Free 容器 / 19c 静默安装 / Data Guard 主备
├── memcached/                 # Memcached：裸机 / Docker / twemproxy 3 节点分片(Docker) / 04-cluster-binary(裸机3节点)
├── etcd/                      # etcd：裸机单机 / Docker 单机 / Docker 集群 / 裸机二进制集群
├── minio/                     # MinIO：裸机单机 / Docker 单机 / 4 节点分布式(Docker) / 04-cluster-binary(裸机4节点)
├── kafka/                     # Kafka 4.4.0 KRaft：裸机单机 / Docker 单机 / Docker 集群 / 裸机二进制集群
├── elasticsearch/             # Elasticsearch 9.6.0：裸机单机 / Docker 单机 / 3 节点集群(Docker) / 04-cluster-binary(裸机3节点)
├── kibana/                    # Kibana 9.6.0：裸机单机 / Docker 单机（依赖 ES 9.6.0）
├── scripts/                   # CI 静态校验、发布制品、MinIO 多架构与 MySQL 5.7.44 aarch64 二进制构建脚本
├── .github/workflows/ci.yml   # GitHub Actions：校验 / 打 tag / Release / 镜像
├── .github/workflows/minio-binaries.yml  # GitHub Actions：MinIO/mc 多架构二进制构建与 Release 附件
├── .github/workflows/mysql-5.7.44-aarch64.yml  # GitHub Actions：MySQL 5.7.44 aarch64（Kylin V10）二进制构建与 Release 附件
├── .cnb.yml                   # CNB 流水线：校验 / 版本发布 / 镜像 / MinIO 与 MySQL 5.7.44 aarch64 二进制附件
└── Dockerfile                 # 工具箱镜像（封装全部脚本与文档）
```

## 方案矩阵总览

| 中间件 | 裸机单机 | Docker 单机 | 集群 / 高可用 | 高可用能力 |
|---|---|---|---|---|
| Redis | `redis/01-standalone`（源码编译 8.12.2） | `redis/02-docker`（`redis:8.12.2`） | `redis/03-sentinel`（1主2从+3哨兵，自动故障转移）<br>`redis/04-cluster`（Docker 单机 6 容器 3主3从）<br>`redis/05-cluster-binary`（裸机 3 节点×2 实例，3主3从 16384 slots） | 主从热备 + 自动选主；Cluster 兼顾分片与高可用；裸机方案每台 2 实例、容忍 1 节点故障 |
| Nginx | `nginx/01-standalone`（源码编译 1.30.9） | `nginx/02-docker`（`nginx:1.30.9-alpine`） | `nginx/03-ha-keepalived`（双机 Keepalived 主备 VIP，README 含双主变体） | VIP 秒级漂移，入口层无单点 |
| MQTT (EMQX) | `mqtt/01-standalone`（官方软件源 5.8.9） | `mqtt/02-docker`（`emqx/emqx:5.8.9`） | `mqtt/03-cluster`（Docker 单机 3 节点静态集群）<br>`mqtt/04-cluster-binary`（裸机 3 节点静态集群，`node@IP` + 三节点 seeds） | 节点故障客户端重连其他节点，会话分布式 |
| MySQL | `mysql/01-standalone`（MySQL 8.4 LTS 官方源 8.4.13；EL7 默认 8.0 兼容分支，`MYSQL_VERSION=5.7.44` 可装 5.7.44） | `mysql/02-docker`（`mysql:8.4.13`；`MYSQL_VERSION=5.7.44` 叠加 `docker-compose.5.7.yml` 用 `mysql:5.7.44`） | `mysql/03-master-slave`（Docker 一主二从 GTID，支持 5.7.44 覆盖）<br>`mysql/04-cluster-binary`（裸机 3 台一主二从 GTID，`setup-replication.sh` 建复制，支持 5.7.44） | 主库故障可提升从库；读写分离扩展路线见 README；裸机方案需人工/脚本切换 |
| Oracle | `oracle/02-standalone`（19c 静默安装） | `oracle/01-docker`（23ai Free 免许可） | `oracle/03-dataguard`（Data Guard 物理备库 + DG Broker） | 主备同步/LGWR SYNC，支持 switchover/failover |
| Memcached | `memcached/01-standalone`（系统源安装） | `memcached/02-docker`（`memcached:1.6.47-alpine`） | `memcached/03-cluster`（Docker 单机双 twemproxy + 3 后端 ketama 分片）<br>`memcached/04-cluster-binary`（裸机 3 台，每台 memcached + nutcracker 22121/22222） | 代理分片；无持久化，故障恢复靠重建缓存 |
| etcd | `etcd/01-standalone`（二进制 v3.7.5，systemd） | `etcd/02-docker`（`quay.io/coreos/etcd:v3.7.5`） | `etcd/03-cluster`（Docker 3 节点 Raft 静态集群）<br>`etcd/04-cluster-binary`（裸机二进制 3 节点 Raft 集群，每台 1 节点 systemd） | Raft 多数派自动选主，停 1 节点仍可读写 |
| MinIO | `minio/01-standalone`（源码构建 `RELEASE.2025-10-15T17-29-55Z`） | `minio/02-docker`（固定 tag 源码构建镜像） | `minio/03-cluster`（Docker 单机 4 节点 Erasure Coding）<br>`minio/04-cluster-binary`（裸机 4 台分布式，EC:2） | EC:2，停 1 节点仍可读写；社区版已改为 source-only 分发；离线优先预置二进制 |
| Kafka | `kafka/01-standalone`（4.4.0 KRaft + systemd，自动装 Temurin JDK 21） | `kafka/02-docker`（`apache/kafka:4.4.0`） | `kafka/03-cluster`（Docker 3 节点 KRaft combined 集群，宿主端口 9092/9094/9096）<br>`kafka/04-cluster-binary`（裸机二进制 3 节点 KRaft 集群，静态 voters，每台 1 节点 systemd） | Raft 控制器多数派（3 节点容忍 1 台故障），副本因子 3 / min.insync 2；无 ZooKeeper |
| Elasticsearch | `elasticsearch/01-standalone`（9.6.0 tarball 自带 JDK + systemd，**默认 secure：HTTP/transport TLS + 强口令**，支持 `ES_SECURITY_MODE=insecure` 显式关闭） | `elasticsearch/02-docker`（`docker.elastic.co/elasticsearch/elasticsearch:9.6.0`，容器/主机名 `elasticsearch`，网络 `es-net`） | `elasticsearch/03-cluster`（Docker 单机 3 节点 es1~es3，HTTP 9200/9202/9204）<br>`elasticsearch/04-cluster-binary`（裸机 3 节点，每台 HTTP 9200/transport 9300） | 3 节点 master-eligible，3 主分片 1 副本可跨节点分布；裸机单机默认安全，Docker/集群演练默认关闭安全仅内网 |
| Kibana | `kibana/01-standalone`（9.6.0 官方 tarball 自带 Node.js + systemd；连接默认 secure ES 需 HTTPS+kibana_system+CA） | `kibana/02-docker`（`docker.elastic.co/kibana/kibana:9.6.0`，5601，外部网络 `es-net`） | — | 提供 Web 可视化与 `/api/status` 健康校验；裸机单机直连 ES（`KIBANA_ES_HOSTS` 可指向集群），Docker 依赖 ES 单机 Docker；无自身集群选主，可多实例前置负载均衡 |

> 编号即建议的试用顺序：先单机跑通，再上 Docker，最后按容量/可用性需求选择集群方案。

## 快速开始

```bash
# 1) Docker 相关方案的前置（裸机方案不需要）
bash common/install-docker.sh

# 2) 进入任意中间件目录，按其 README 执行，例如：
cd redis/04-cluster && bash create-cluster.sh    # 一键 3主3从（默认随机密码，输出中打印可用密码；REDIS_PASS=... 可指定）
cd mysql/03-master-slave && bash setup-replication.sh && bash verify.sh
# MySQL 5.7.44 兼容分支（5.7 已 EOL，仅存量系统兼容；裸机仅 EL7 x86_64，Docker 形态架构以 manifest 为准）：
# cd mysql/03-master-slave && MYSQL_VERSION=5.7.44 bash setup-replication.sh && bash verify.sh
cd nginx/03-ha-keepalived && bash install-ha.sh master 192.168.10.100 eth0   # 主节点
cd etcd/03-cluster && bash deploy.sh             # 一键 3 节点 etcd 集群
cd minio/03-cluster && bash deploy.sh            # 一键 4 节点 MinIO 分布式集群
cd minio/02-docker && bash build-image.sh        # MinIO 社区版源码构建镜像（需联网，离线机用 docker load）
cd kafka/03-cluster && bash deploy.sh            # 一键 Kafka 4.4 Docker 3 节点 KRaft 集群
# 裸机二进制集群（每台机器分别执行 install 脚本；节点列表三台/四台一致）
cd etcd/04-cluster-binary && sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" bash install-etcd-node.sh
cd kafka/04-cluster-binary && sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" bash install-kafka-node.sh
# 注意：Kafka 仅第 1 台不传 KAFKA_CLUSTER_ID；第 2/3 台必须追加 KAFKA_CLUSTER_ID="<第 1 台 /etc/kafka/cluster.id>"
cd redis/05-cluster-binary && sudo REDIS_CLUSTER_NODES="redis1=192.168.10.11,redis2=192.168.10.12,redis3=192.168.10.13" bash install-redis-node.sh
# Redis 三台安装完成后在任意一台建群并验证：
cd redis/05-cluster-binary && sudo bash create-cluster.sh && bash verify.sh
cd mysql/04-cluster-binary && sudo MYSQL_CLUSTER_NODES="mysql1=192.168.10.11,mysql2=192.168.10.12,mysql3=192.168.10.13" bash install-mysql-node.sh
# MySQL 三台安装完成后在任意一台建复制并验证：
cd mysql/04-cluster-binary && sudo bash setup-replication.sh && bash verify.sh
cd mqtt/04-cluster-binary && sudo EMQX_CLUSTER_NODES="emqx1=192.168.10.11,emqx2=192.168.10.12,emqx3=192.168.10.13" bash install-emqx-node.sh
cd minio/04-cluster-binary && sudo MINIO_CLUSTER_NODES="minio1=192.168.10.11,minio2=192.168.10.12,minio3=192.168.10.13,minio4=192.168.10.14" bash install-minio-node.sh
cd memcached/04-cluster-binary && sudo MEMCACHED_CLUSTER_NODES="mc1=192.168.10.11,mc2=192.168.10.12,mc3=192.168.10.13" bash install-memcached-node.sh
cd elasticsearch/04-cluster-binary && sudo ES_CLUSTER_NODES="es1=192.168.10.11,es2=192.168.10.12,es3=192.168.10.13" bash install-es-node.sh
cd elasticsearch/03-cluster && bash deploy.sh    # 一键 Elasticsearch 9.6 3 节点集群
cd kibana && sudo ./manage.sh single deploy      # 裸机 Kibana 9.6（需 ES 9.6.0 可达，默认本机 9200）
cd kibana && ./manage.sh docker deploy           # Docker Kibana 9.6（先启动 elasticsearch/02-docker 提供 es-net）
```

每个子目录 README 均包含：架构说明、部署步骤、验证命令、故障演练、参数速查。

## 统一运维入口（一键部署 / 升级 / 主从切换）

每个中间件目录都有自己的 `manage.sh`（部署 deploy、状态 status、启停、升级 upgrade、
切换 switchover/failover、摘除/回归等），根目录 `manage.sh` 把它们统一到一个入口，
在任意目录一条命令完成：

```bash
./manage.sh help                          # 全局用法矩阵
./manage.sh mysql ms deploy               # 一条命令：主从部署 → 建复制 → 数据核对
./manage.sh mysql ms switchover -y        # 计划内主从无损切换（默认提升 slave1，应用切新主）
./manage.sh mysql ms failover             # 主库宕机后的故障提升（校验旧主确已不可达）
./manage.sh redis sentinel failover       # 哨兵手动触发切换并验证新主
./manage.sh redis cluster upgrade 7.4 -y  # 集群滚动升级（按实际角色先从后主）
./manage.sh redis cluster show-password   # 查看 Redis 集群当前密码（五种形态均支持）
./manage.sh redis cluster change-password 'NewPass_2026' -y  # 已知旧密码修改（哨兵/集群/裸机均支持；裸机哨兵需先停哨兵）
./manage.sh redis cluster reset-password -y                  # 忘记旧密码重置（重写配置并重启，需确认/-y）
./manage.sh nginx single upgrade 1.27.4   # 源码热升级（USR2/WINCH，连接不中断）
./manage.sh nginx ha switch to-backup     # VIP 主动切到对端（计划内维护）
./manage.sh oracle dg switchover -y       # Data Guard 计划内切换
./manage.sh oracle dg failover            # 主库宕机，备库接管（打印原主库善后步骤）
./manage.sh mqtt cluster upgrade 5.9.0    # EMQX 滚动升级（种子节点最后）
./manage.sh memcached cluster drain mc2   # 分片集群安全摘除节点（undrain 回归）
./manage.sh etcd cluster deploy           # 一键 etcd Docker 3 节点集群 + 读写校验
./manage.sh etcd cluster verify           # etcd Docker 集群 3 成员 / 1 leader / 跨节点读写校验
./manage.sh etcd cluster-binary deploy    # etcd 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh etcd cluster-binary verify    # etcd 裸机二进制集群 3 节点健康/成员/leader/读写
./manage.sh redis cluster-binary deploy   # Redis 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh redis cluster-binary create   # 任意一台建群：3 主 3 从 / 16384 slots
./manage.sh redis cluster-binary verify   # Redis 二进制集群 6 实例 / 3 主 3 从 / 跨节点读写
./manage.sh mysql cluster-binary deploy   # MySQL 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh mysql cluster-binary setup    # 任意一台建立一主二从 GTID 复制
./manage.sh mysql cluster-binary verify   # MySQL 二进制集群一主二从复制与数据同步校验
./manage.sh mqtt cluster-binary deploy    # EMQX 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh mqtt cluster-binary verify    # EMQX 二进制集群 3 节点 / Dashboard API / 跨节点路由
./manage.sh memcached cluster-binary deploy # Memcached 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh memcached cluster-binary verify # Memcached 二进制集群三后端分片 / 跨代理读写
./manage.sh elasticsearch cluster-binary deploy # ES 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh elasticsearch cluster-binary verify # ES 二进制集群 3 节点 / 分片 / 跨节点读写
./manage.sh minio cluster deploy          # 一键 MinIO 4 节点分布式集群（Docker）
./manage.sh minio cluster verify          # MinIO 4 节点 online / 跨节点对象读写校验（Docker）
./manage.sh minio cluster-binary deploy   # MinIO 裸机二进制集群：本机节点部署（四台分别执行）
./manage.sh minio cluster-binary verify   # MinIO 二进制集群 4 节点 online / 跨节点对象读写
./manage.sh kafka cluster deploy          # 一键 Kafka Docker 3 节点 KRaft 集群 + 校验
./manage.sh kafka cluster verify          # Docker 集群 3 容器 / 3 voter / 3 broker / ISR=3 / 跨节点读写
./manage.sh kafka cluster node-stop kafka3 # Docker Kafka 故障演练：停单节点（仍可读写）
./manage.sh kafka cluster-binary deploy   # Kafka 裸机二进制集群：本机节点部署（三台分别执行）
./manage.sh kafka cluster-binary verify   # Kafka 裸机二进制集群 3 voter / 3 broker / ISR=3 / 跨节点读写
./manage.sh es docker deploy              # es 为 elasticsearch 别名：ES Docker 单机（es-net）
./manage.sh elasticsearch cluster deploy  # 一键 Elasticsearch 3 节点集群 + 校验
./manage.sh elasticsearch cluster verify  # 3 节点 / 3 主分片 1 副本 / 跨节点读写
./manage.sh kibana single deploy          # 裸机 Kibana 9.6（需 ES 9.6.0 可达，默认本机 9200，需 root）
./manage.sh kibana single verify          # 裸机 systemd active + /api/status available + ES 连通/health
./manage.sh kibana docker deploy          # Docker Kibana 9.6（依赖 ES 单机 Docker 的 es-net）
./manage.sh kibana docker verify          # Kibana healthy + /api/status available + ES 连通
```

约定：`-y` 放参数任意位置可跳过破坏性动作（切换/升级/清缓存等）的交互确认；
各中间件的完整动作矩阵见其目录下 `./manage.sh help`（各 README 也附有说明章节）。

## 统一规范（全库约定）

1. **密码策略**：**Redis（五种形态）与 MinIO 裸机单机** 部署默认自动生成随机密码并打印，支持通过环境变量（Redis 为 `REDIS_PASS`，MinIO 为 `MINIO_ROOT_PASSWORD`）指定，并提供查看/修改/重置密码动作（Redis：`show-password` / `change-password` / `reset-password`；MinIO：`--pwd`）；Redis 运行时密码写入 0600 凭据文件/生成配置并加入 `.gitignore`，不进入版本库。其余中间件脚本/编排中的 `ChangeMe_123`（MySQL 因 validate_password MEDIUM 策略使用 `ChangeMe_123!` / `ChangeMe_Repl_123!`；EMQX 另含 `EMQX_NODE_COOKIE`）为占位密码，投产前必须逐一替换；多机集群要求各节点密码/密钥/Cookie 完全一致；建议入库前接入配置管理或密钥管理。
2. **脚本规范**：bash 一律 `#!/usr/bin/env bash` + `set -euo pipefail`，中文注释，`[INFO]/[ERROR]` 进度输出，出错即停；CentOS 与 Ubuntu 双分支兼容。
3. **容器规范**：Compose V2 写法（`docker compose`），固定镜像版本 tag，`restart: unless-stopped`，自定义 bridge 网络，固定 container_name，关键服务带 healthcheck。
4. **防火墙与安全原则**：只放行规划端口与来源网段（见 `docs/port-plan.md`）；Memcached/Redis 等无鉴权或弱鉴权服务严禁暴露公网；Kafka 默认 PLAINTEXT 无认证、EMQX 默认未启用客户端认证/ACL/TLS；**Elasticsearch 裸机单机默认 secure（HTTP/transport TLS + 强口令），仅显式 `ES_SECURITY_MODE=insecure` 时关闭安全；Elasticsearch Docker/集群演练默认关闭 security，Kibana 默认对应演练无认证配置**，生产必须启用 SASL/TLS/ACL、EMQX 认证/ACL/TLS 与 ES security/TLS/强口令并限制来源；MySQL 只能通过内网/白名单访问 3306 且必须修改 root/repl 默认密码。
5. **换行符**：脚本均为 LF。若曾在 Windows 上编辑过，执行前先 `sed -i 's/\r$//' 文件名` 或用 `dos2unix` 处理。
6. **下载信息规范**：文档/脚本提供直接下载地址时，必须同时给出对应的官方下载页/发布页；上游提供 Linux ARM64（aarch64）包时，必须同时列出 x86_64 与 ARM64 两套包及校验值/架构说明；源码包架构无关的（如 Redis/Nginx/MinIO 源码）需明确说明 x86_64/ARM64 通用；上游未提供 ARM64 包的（如 Oracle 19c Linux 仅提供 x86_64）需明确标注。

## 运维建议

- **备份**：Redis 开 AOF（方案默认 everysec）；MySQL 定期 `mysqldump --single-transaction` 或 XtraBackup；Oracle 用 RMAN；Memcached 视为可丢失缓存不做备份。
- **监控**：所有服务接入统一监控（Prometheus + 各 exporter / EMQX Dashboard / keepalived VIP 探测），告警关注主从延迟（MySQL `Seconds_Behind_Source`，5.7 为 `Seconds_Behind_Master`）、Redis `cluster_state`、VIP 归属。
- **演练**：每个高可用方案目录内自带演练脚本（redis `failover-test.sh`、nginx 切换演练、oracle `switchover-test.sh`），投产前至少演练一次。

## 扩展路线

如需继续纳入 RabbitMQ、ZooKeeper、Ceph 等中间件，按同样的 `01-standalone / 02-docker / 03-cluster` 三段式结构在根目录新建子目录即可。

## 运行环境与架构支持

| 环境 | 状态 | 说明 |
|---|---|---|
| x86_64 + Debian/Ubuntu/CentOS | ✅ 已实测 | Memcached 全 Docker 形态在 Debian 12 上验证通过（见 `docs/memcached-test-report.md`）；etcd / MinIO 及版本升级在 CentOS 7.9（100/101/102）验证通过（见 `docs/etcd-minio-test-report.md`）；Kafka 4.4.0 / Elasticsearch 9.6.0 / Kibana 9.6.0 在 CentOS 7.9（100/101）离线验证通过（见 `docs/kafka-es-kibana-test-report.md`）；etcd / Kafka 裸机二进制 3 节点集群在 CentOS 7.9（100/101/102）验证通过（见 `docs/etcd-kafka-binary-cluster-test-report.md`） |
| **aarch64 信创（银河麒麟 V10 / 鲲鹏 920）** | ✅ 已实测 | Memcached 全 Docker 形态在麒麟 V10 aarch64（64KB 页 / cgroup v1 / 无外网）验证通过（见 `docs/memcached-arm-test-report.md`） |
| 麒麟 V10 aarch64 MySQL 5.7.44 | ✅ 源码编译已实测 / 🔄 CI 二进制包 | 官方无 5.7.44 aarch64 包；本机源码编译流程在麒麟 V10 aarch64（64KB 页）验证通过（见 [`mysql/01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md`](mysql/01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md)）；CI 按同一流程在 AlmaLinux 8.10 aarch64 容器构建 `mysql-5.7.44-linux-aarch64.tar.gz` 并做冒烟测试，待目标机复测 |
| 信创离线环境 | 📄 有专门指南 | Docker 静态安装、arm64 镜像离线导入、跨架构构建 twemproxy：见 `docs/arm-offline-deploy.md`；Redis 裸机二进制集群在 ARM64 源码编译自动使用 `MALLOC=libc` 规避 jemalloc 64KB 页问题 |
| 新增裸机二进制集群 | 🔄 已通过静态校验 | Redis / MySQL / MinIO / EMQX / Memcached / Elasticsearch 的 `04-cluster-binary`（Redis 为 `05-cluster-binary`）脚本已通过 `bash scripts/ci-validate.sh`，待真机多节点实测后补充测试报告；部署前请先按各子目录 README 核对系统/离线包/端口与安全项 |
| 新增 Kibana 裸机单机 | 🔄 已通过静态校验 | 新增 `kibana/01-standalone`（Kibana 9.6.0 官方 tarball + systemd，支持 x86_64/aarch64 离线包、SHA512 校验、ES 连通/health 校验与 `manage.sh single` 入口），待真机安装实测后补充测试报告 |
| ES 裸机单机默认安全 | 🔄 已通过静态校验 | `elasticsearch/01-standalone` 默认 secure（自签 CA/证书 + HTTP/transport TLS + elastic/kibana_system 随机强口令）；支持 `ES_SECURITY_MODE=insecure` 与 `manage.sh single security secure\|insecure\|status` 切换，待真机复测后补充报告 |

> 架构要点：本库 Docker 形态依赖的官方镜像（memcached/redis/nginx/mysql/emqx/ubuntu/kafka/elasticsearch/kibana）均有多架构变体，
> 用 `docker pull --platform linux/arm64` 即可取得；`03-cluster` 的 twemproxy 需源码编译，
> 离线/跨架构场景请按 `docs/arm-offline-deploy.md` 在有网机器 buildx 构建后导入。
> **自编译 Redis（`redis/01-standalone`）在 ARM64 需注意 jemalloc 的 64KB 页陷阱**
> （`--with-lg-page=16` 或 `--malloc libc`），否则启动报 `Unsupported system page size`。

## 代码托管与持续集成

- GitHub：<https://github.com/JackCh3n/middleware-deploy>
- CNB（云原生构建）：<https://cnb.cool/jackch3n/middleware-deploy>
- 仓库远程：`origin` → GitHub，`cnb` → CNB。

| 触发 | 行为 |
|---|---|
| PR / 非 main 推送 | 仅执行静态校验：`bash scripts/ci-validate.sh`（SemVer、CHANGELOG 条目、`bash -n`、LF 换行、`manage.sh help`、YAML 解析） |
| push main 且 `vX.Y.Z` tag 已存在 | 仅静态校验，不重复发布 |
| push main 且 VERSION 为新版本（tag 不存在） | 自动打 tag `vX.Y.Z`、创建 GitHub Release（`middleware-deploy-vX.Y.Z.tar.gz` + `.sha256` + Release Notes），并构建推送镜像三个 tag：`sha-<7位>`、`latest`、`<semver>` |
| push main 且 `minio/**` / MinIO 构建脚本变更，或手动触发 MinIO Binaries | 从固定源码 tag 构建 `minio` + `mc` 的 `linux-amd64` / `linux-arm64` 压缩包与 `SHA256SUMS`；GitHub 上传 Actions 制品（手动触发默认发布 Release `minio-<MinIO版本>`），CNB 上传为 commit 附件 |
| push main 且 MySQL 5.7.44 Kylin 源码编译文档 / 构建脚本变更，或手动触发 MySQL 5.7.44 aarch64 Binaries | 在 `ubuntu-24.04-arm`（AlmaLinux 8.10 aarch64 容器）按 Kylin V10 源码编译文档流程构建 `mysql-5.7.44-linux-aarch64.tar.gz`（含 MD5 校验、CMake 编译、初始化/启动/建库建表读写冒烟测试与 `SHA256SUMS`）；GitHub 上传 Actions 制品（手动触发默认发布 Release `mysql-5.7.44-aarch64`），CNB 在 `cnb:arch:arm64:v8` 节点构建并上传 commit 附件 |

- 流水线：GitHub Actions 见 [`.github/workflows/ci.yml`](.github/workflows/ci.yml)、[`.github/workflows/minio-binaries.yml`](.github/workflows/minio-binaries.yml) 与 [`.github/workflows/mysql-5.7.44-aarch64.yml`](.github/workflows/mysql-5.7.44-aarch64.yml)，CNB 见 [`.cnb.yml`](.cnb.yml)；两侧读取同一 `VERSION` 并按相同逻辑出镜像，并共用 [`scripts/build-minio-binaries.sh`](scripts/build-minio-binaries.sh) 构建 MinIO 二进制、[`scripts/build-mysql-5.7.44-aarch64.sh`](scripts/build-mysql-5.7.44-aarch64.sh) 构建 MySQL 5.7.44 aarch64 二进制。
- 镜像：`ghcr.io/jackch3n/middleware-deploy`（GitHub）与 CNB 制品库镜像（`${CNB_DOCKER_REGISTRY}/${CNB_REPO_SLUG_LOWERCASE}`），内容为封装全部脚本与文档的运维工具箱（见 [`Dockerfile`](Dockerfile)）。
- 发布流程：更新 `VERSION` 与 `CHANGELOG.md` → 提交 → 推送 `main` 到两个远程 → CI 自动完成 tag / Release / 镜像；版本号未变化时仅校验。

## 版本与发布

版本号遵循 **SemVer**，唯一来源为根目录 [`VERSION`](VERSION)；git tag 为 `vX.Y.Z`，必须与之一致，发布后不可移动。

| 变更类型 | 版本位 | 示例 |
|---|---|---|
| 不兼容变更（删除/重命名脚本参数或动作、改配置/数据格式或存储布局、改缓存/鉴权语义等） | **MAJOR** | 1.0.0 → 2.0.0 |
| 向后兼容的新功能（新增中间件方案、新增 manage.sh 动作等） | **MINOR** | 0.1.x → 0.2.0 |
| bug 修复 / 安全补丁 / 依赖升级 | **PATCH** | 0.1.1 → 0.1.2 |
| 纯文档 / CI 改动 | **不升版本** | — |

- 当前版本：**0.3.0**（变更明细见 [`CHANGELOG.md`](CHANGELOG.md)）
- 提交信息遵循 **Conventional Commits**：`feat:` / `fix:` / `perf:` / `docs:` / `chore:`，
  破坏性变更在类型后加 `!` 或在正文写 `BREAKING CHANGE:`。
- 版本号只在**发布**时变更，提交不升版本。一次发布的动作：更新 `VERSION` + 更新 `CHANGELOG.md` +
  打 git tag `vX.Y.Z`。
