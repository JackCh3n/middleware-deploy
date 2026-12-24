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
| mw-etcd1~3 | 192.168.10.11~13（可复用 node1~3） | etcd 3 节点 Raft 集群（2379/2380） |
| mw-minio1~4 | 192.168.10.11~14（可复用 node1~4） | MinIO 4 节点分布式集群（9000/9001） |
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
| etcd 3 节点集群 | 1~3 台 | 演示单机 3 容器（2379/2381/2383）；生产 3 台每台 1 节点，奇数节点才有多数派 |
| MinIO 4 节点分布式 | 1~4 台 | 演示单机 4 容器（9000~9007）；生产 4 台每台 1 节点（Erasure Coding 至少 4 节点） |

## 三、部署顺序建议

1. 全部机器执行系统基线（时区/NTP/关闭 swap 按需/ulimit 65535/防火墙基线）。
2. Docker 相关方案先跑 `common/install-docker.sh`。
3. 按业务优先级逐个中间件落地：先「单机跑通 → 数据/配置迁移 → 再切集群形态」。
4. 高可用方案（哨兵/Cluster/Keepalived/主从/DG）上线后立即做一次故障演练，确认切换时间符合 RTO。

## 四、资源与容量基线

| 中间件 | 内存 | 磁盘 | 备注 |
|---|---|---|---|
| Redis 单机/从 | 4G+ | 50G SSD | maxmemory 建议为物理内存 70%~80% |
| Redis Cluster 节点 | 2G+ | 30G | 3 主分摊容量，单节点 ≈ 总量/3 |
| Nginx/Keepalived | 2C4G | 20G | 入口层，带宽优先 |
| EMQX | 4C8G | 50G | 连接数高时优先加内存与文件句柄 |
| MySQL | 8C16G | 200G SSD | buffer pool ≈ 内存 50%~60%，binlog 预留 7 天 |
| Oracle 19c | 8C16G+ | 300G+ | 交换分区按 Oracle 要求配置 |
| Memcached | 4C8G | 20G | -m 设为物理内存 50% 左右 |
| etcd | 2C4G | 20G SSD | 默认 quota 2GiB；生产独立数据盘并定期快照 |
| MinIO（每节点） | 4C8G | 数据盘按容量 | 4 节点 EC:2，容量利用率约 50%；生产每节点独立数据盘 |
