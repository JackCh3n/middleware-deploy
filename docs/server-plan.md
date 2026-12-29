# 服务器规划（示例）

> 以下 IP 为示例规划（网段 192.168.10.0/24），实际按机房网段替换；脚本中的 IP 变量均已集中在文件顶部，替换即可。
> 主机名规范：`mw-<中间件>-<角色>`，操作系统建议 CentOS 7.9 / Rocky 8 / Ubuntu 22.04，配置以 8C16G 为基准（Oracle 建议 16G+）。

## 一、总体分配表

| 主机名 | IP | 部署内容 |
|---|---|---|
| mw-node1 | 192.168.10.11 | Redis 主(哨兵方案) / Redis Cluster 节点1 / EMQX 节点1 / MySQL 主库 / Memcached mc1 / Nginx+Keepalived MASTER |
| mw-node2 | 192.168.10.12 | Redis 从1 / Cluster 节点2 / EMQX 节点2 / MySQL 从库1 / mc2 / Nginx+Keepalived BACKUP |
| mw-node3 | 192.168.10.13 | Redis 从2 / Cluster 节点3 / EMQX 节点3 / MySQL 从库2 / mc3 |
| mw-node4 | 192.168.10.14 | Redis Cluster 节点4 / twemproxy1（mc 集群代理） |
| mw-node5 | 192.168.10.15 | Redis Cluster 节点5 / twemproxy2 |
| mw-node6 | 192.168.10.16 | Redis Cluster 节点6 |
| mw-ora-pri | 192.168.10.31 | Oracle 19c 主库（Data Guard primary，orclpri） |
| mw-ora-std | 192.168.10.32 | Oracle 19c 备库（Data Guard standby，orclstd） |
| mw-etcd1~3 | 192.168.10.11~13（可复用 node1~3） | etcd 3 节点 Raft 集群（Docker 或裸机二进制，2379/2380） |
| mw-minio1~4 | 192.168.10.11~14（可复用 node1~4） | MinIO 4 节点分布式集群（Docker 或 `minio/04-cluster-binary` 裸机二进制，9000/9001） |
| mw-kafka1~3 | 192.168.10.11~13（可复用 node1~3；生产建议独立） | Kafka 4.4 3 节点 KRaft 集群（Docker 或裸机二进制；客户端 9092、controller 9093 仅内网） |
| mw-es1~3 | 192.168.10.11~13（可复用 node1~3；生产建议独立） | Elasticsearch 9.6 3 节点集群（Docker 或 `elasticsearch/04-cluster-binary` 裸机二进制；HTTP 9200 / transport 9300 内网） |
| mw-redis-bin1~3 | 192.168.10.41~43（可复用 node1~3） | Redis 裸机二进制 3 节点 × 2 实例（7000/7001，总线 17000/17001） |
| mw-mqtt-bin1~3 | 192.168.10.51~53（可复用 node1~3） | EMQX 裸机二进制 3 节点静态集群（1883/8083/18083/4370） |
| mw-mysql-bin1~3 | 192.168.10.61~63（可复用 node1~3） | MySQL 裸机二进制一主二从 GTID（3306；第 1 台 master，后两台 slave） |
| mw-memcached-bin1~3 | 192.168.10.71~73（可复用 node1~3） | Memcached + nutcracker 裸机 3 节点分片（11211/22121/22222） |
| mw-kibana | 192.168.10.16（可复用 node6；与 ES 同机或独立） | Kibana 9.6 裸机单机或 Docker 单机（5601；裸机连接默认 secure 裸机 ES 需 HTTPS+kibana_system+CA，连接 insecure/Docker ES 用 HTTP；Docker 通过 `es-net` 访问 `elasticsearch:9200`） |
| （VIP） | 192.168.10.100 | Nginx 高可用浮动 IP（Keepalived），也可给 twemproxy 双代理复用 |

## 二、各方案机器需求（最低配置）

| 方案 | 最低机器数 | 说明 |
|---|---|---|
| 各中间件 01-standalone / 02-docker | 1 台 | 单机验证与开发环境 |
| Redis 哨兵（1主2从+3哨兵） | 1~3 台 | 演示可单机多容器；生产建议 3 台混布主/从/哨兵，哨兵 ≥3 且奇数 |
| Redis Cluster 3主3从 | 1~6 台 | 演示单机 6 容器（默认脚本）；生产 6 台每台 1 节点，改 `create-cluster.sh` 顶部 `NODE_ADDRS` |
| Nginx + Keepalived 主备 | 2 台 | 两台分别执行 `install-ha.sh master|backup`；双主变体需 2 个 VIP |
| EMQX 集群 | 1~3 台 | 演示单机 3 容器；生产 3 台，节点间 4370 互通 |
| MySQL 一主二从 | 1~3 台 | 演示单机 3 容器（3306/3307/3308）；生产 3 台，主机房故障提升从库 |
| Oracle Data Guard | 2 台 | 主备各一台（192.168.10.31/32），先完成 19c 静默安装 |
| Memcached twemproxy 集群 | 1~5 台 | mc1~mc3 三节点 + 双 twemproxy（可复用 nginx 的 Keepalived VIP 做代理高可用） |
| etcd 3 节点集群（Docker） | 1~3 台 | 演示单机 3 容器（2379/2381/2383）；生产 3 台每台 1 节点，奇数节点才有多数派 |
| etcd 裸机二进制 3 节点集群 | 3 台 | 三台分别执行 `04-cluster-binary/install-etcd-node.sh`，每台 1 个 systemd 节点（2379/2380），用 `ETCD_CLUSTER_NODES` 声明三台 IP |
| MinIO 4 节点分布式 | 1~4 台 | 演示单机 4 容器（9000~9007）；生产 4 台每台 1 节点（Erasure Coding 至少 4 节点） |
| Kafka 3 节点 KRaft 集群（Docker） | 1~3 台 | 演示单机 3 容器 kafka1~kafka3（宿主 9092/9094/9096）；生产 3 台每台 1 节点（combined 或独立 controller，建议奇数 quorum 节点 ≥3） |
| Kafka 裸机二进制 3 节点集群 | 3 台 | 三台分别执行 `04-cluster-binary/install-kafka-node.sh`，每台 1 个 systemd 节点（9092/9093），三台使用同一 `KAFKA_CLUSTER_ID` 与 `KAFKA_CLUSTER_NODES`（静态 voters） |
| Elasticsearch 3 节点集群 | 1~3 台 | 演示单机 3 容器 es1~es3（宿主 9200/9202/9204）；生产 3 台每台 1 节点，需 `vm.max_map_count=262144`、禁用 swap 并规划数据盘 |
| Redis 裸机二进制 3 节点集群（05） | 3 台 | 每台执行 `install-redis-node.sh` 部署 7000/7001 两实例（系统模板 `redis-cluster@`）；三台后任意一台 `create-cluster.sh` 建群（3 主 3 从）并 `verify.sh` |
| EMQX 裸机二进制 3 节点集群（04） | 3 台 | 每台执行 `install-emqx-node.sh`（静态发现，`emqxN@IP`）；节点间 4370（及 4369/5369）互通，密码与 Cookie 三台一致 |
| MySQL 裸机二进制一主二从（04） | 3 台 | 三台分别执行 `install-mysql-node.sh`（第 1 台 master、后两台 slave）；任意一台 `setup-replication.sh` 建 GTID 复制后 `verify.sh` |
| Memcached 裸机二进制 3 节点分片（04） | 3 台 | 每台 systemd 托管 memcached（11211）+ nutcracker（22121/22222）；三台配置一致，任意一台 `verify.sh` |
| MinIO 裸机二进制 4 节点集群（04） | 4 台 | 四台分别执行 `install-minio-node.sh`（EC:2，4 drives）；四节点 root 账号/密码一致、时间同步 |
| Elasticsearch 裸机二进制 3 节点集群（04） | 3 台 | 三台分别执行 `install-es-node.sh`（tarball 自带 JDK）；每台 9200/9300，`vm.max_map_count=262144` |
| Kibana 裸机单机 / Docker 单机 | 1 台 | 裸机：`kibana/01-standalone/install-kibana.sh`（官方 tarball 自带 Node.js，需 ES 9.6.0 可达；连接默认 secure 的裸机 ES 需 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD` 与 `KIBANA_ES_CA_CERT`；5601 仅运维网段）；Docker：依赖 ES 单机 Docker 的 `es-net` 与 `elasticsearch` 容器 |

## 三、部署顺序建议

1. 全部机器执行系统基线（时区/NTP/关闭 swap 按需/ulimit 65535/防火墙基线）。
2. Docker 相关方案先跑 `common/install-docker.sh`。
3. 按业务优先级逐个中间件落地：先「单机跑通 → 数据/配置迁移 → 再切集群形态」；Kibana 裸机单机需先启动可达的 Elasticsearch 9.6.0（`elasticsearch/01-standalone` 默认 secure：HTTPS + 强口令，Kibana 需配置 `kibana_system` 凭据与 CA；若 ES 为 `ES_SECURITY_MODE=insecure` 或 Docker 演练 ES，可用 HTTP 无认证）；Kibana Docker 单机依赖 ES 单机 Docker 的 `es-net`，需先启动 `elasticsearch/02-docker`（或使用同一 `es-net` 网络的 ES）。
4. 高可用方案（哨兵/Cluster/Keepalived/主从/DG）上线后立即做一次故障演练，确认切换时间符合 RTO。
5. 裸机二进制集群先统一三台（MinIO 四台）的节点列表、密码/Cookie/cluster id，再逐台执行安装脚本；全部完成后在任意一台执行集群验证（Redis `create-cluster.sh`、MySQL `setup-replication.sh`、其余直接 `verify.sh`）。

## 四、资源与容量基线

| 中间件 | 内存 | 磁盘 | 备注 |
|---|---|---|---|
| Redis 单机/从 | 4G+ | 50G SSD | maxmemory 建议为物理内存 70%~80% |
| Redis Cluster 节点（04/05） | 2G+ | 30G | 3 主分摊容量，单节点 ≈ 总量/3；05 裸机二进制每台 2 实例，按 `REDIS_MAXMEMORY` 分别计算 |
| Nginx/Keepalived | 2C4G | 20G | 入口层，带宽优先 |
| EMQX | 4C8G | 50G | 连接数高时优先加内存与文件句柄 |
| MySQL | 8C16G | 200G SSD | buffer pool ≈ 内存 50%~60%，binlog 预留 7 天 |
| Oracle 19c | 8C16G+ | 300G+ | 交换分区按 Oracle 要求配置 |
| Memcached | 4C8G | 20G | -m 设为物理内存 50% 左右 |
| etcd | 2C4G | 20G SSD | 默认 quota 2GiB；生产独立数据盘并定期快照 |
| MinIO（每节点） | 4C8G | 数据盘按容量 | 4 节点 EC:2，容量利用率约 50%；生产每节点独立数据盘 |
| Kafka（每节点） | 4C8G | 100G+ SSD（按留存） | 演示默认堆 512m；生产按吞吐调整 `KAFKA_HEAP_OPTS`，副本因子 3 / min.insync 2，3 节点容忍 1 节点故障 |
| Elasticsearch（每节点） | 4C8G+ | 100G+ SSD（按索引） | 生产建议 16G+ 内存、堆不超过物理内存 50%，设置 `vm.max_map_count=262144`、`ulimit -n 65535`、禁用 swap；3 节点（Docker 或 04 裸机二进制）容忍 1 节点故障 |
| Kibana | 2C4G | 20G | 裸机单机使用官方 tarball（自带 Node.js 运行时，约 470MB）；演示默认/测试与 ES 共用 3.7GB 内存亦可运行；生产 4G+ 按使用规模调整，5601 仅运维网段 |
