# 端口规划与防火墙放行清单

> 原则：只放行「方案实际启用」的端口，并尽量限制来源网段（示例以 192.168.10.0/24 为内网段）。
> 跨节点集群端口（总线、复制、VRRP 等）只在节点网段内互信放行。

## 一、端口总表

| 中间件 | 端口 | 用途 | 来源限制 |
|---|---|---|---|
| **Redis 通用** | 6379 | 服务端口 | 应用网段 + 运维跳板 |
| Redis 单机/Docker | 6379 | 服务 | 同上 |
| Redis 哨兵方案 | 6379 / 6380 / 6381 | 主 / 从1 / 从2（宿主映射） | 应用网段 + 节点互信 |
| Redis 哨兵方案 | 26379 / 26380 / 26381 | 三个哨兵（宿主映射，容器内均 26379） | 运维网段 + 节点互信 |
| Redis Cluster | 7000 ~ 7005 | 6 个节点服务端口 | 应用网段 + 节点互信 |
| Redis Cluster | 17000 ~ 17005 | 6 个节点总线端口（bus） | **仅节点网段互信，必须放行** |
| Redis 裸机二进制集群（每台） | 7000 / 7001 | 每台机器 2 个实例数据端口（`redis-cluster@7000/@7001`） | 应用网段 + 节点互信 |
| Redis 裸机二进制集群（每台） | 17000 / 17001 | 每台机器 2 个实例集群总线端口（bus） | **仅节点网段互信，必须放行** |
| **Nginx** | 80 / 443 | HTTP / HTTPS | 公网或业务网段 |
| Nginx | VRRP 协议 112 | Keepalived 心跳（非 TCP 端口，协议号 112） | 仅 keepalived 两节点互信 |
| **EMQX** | 1883 | MQTT | 设备/应用网段 |
| EMQX | 8883 | MQTT over TLS | 设备/应用网段 |
| EMQX | 8083 / 8084 | MQTT over WS / WSS | 前端网段 |
| EMQX | 18083 | Dashboard 管理控制台 | 仅运维网段 |
| EMQX | 4370 | 集群节点发现/通信 | 仅 EMQX 节点互信 |
| EMQX 裸机二进制集群（每台） | 1883 / 8083 / 18083 / 4370（及 4369 / 5369） | 每台同端口：MQTT / WebSocket / Dashboard / Erlang 分布（epmd/gen_rpc 辅助端口） | 1883/8083 设备与应用网段；18083 仅运维；4370/4369/5369 仅三节点互信 |
| **MySQL** | 3306 | 主库/单机服务 | 应用网段 |
| MySQL 裸机二进制集群（每台） | 3306 | 每台同端口（一主二从 GTID 复制、校验与读写） | 应用网段（master 写 / slave 读）+ 三节点互信 |
| MySQL 主从 | 3306 / 3307 / 3308 | 主 / 从1 / 从2（单机演示时的宿主映射） | 应用网段 + 节点互信（3307/3308 可仅运维） |
| **Oracle** | 1521 | TNS 监听 | 应用网段 |
| Oracle | 5500 | EM Express | 仅运维网段 |
| Memcached | 11211 ~ 11213 | mc1 ~ mc3（单机演示宿主映射） | 应用网段；**严禁公网** |
| Memcached | 22121 / 22122 | twemproxy1 / twemproxy2 | 应用网段 |
| Memcached | 22222 | twemproxy stats 监控 | 仅运维网段 |
| Memcached 裸机二进制集群（每台） | 11211 / 22121 / 22222 | 每台 memcached 后端 / nutcracker 代理 / proxy stats | 11211+22121 应用与节点内网；22222 仅运维网段；**严禁公网** |
| **etcd** | 2379 | 客户端 API（etcdctl / HTTP） | 应用/运维网段 |
| etcd | 2380 | 节点间对等通信（Raft） | **仅 etcd 节点网段互信** |
| etcd 集群（Docker 单机演示映射） | 2379 / 2381 / 2383 | etcd1 / etcd2 / etcd3 客户端端口 | 应用/运维网段 |
| etcd 集群（Docker 单机演示映射） | 2380 / 2382 / 2384 | etcd1 / etcd2 / etcd3 对等端口 | 仅节点互信 |
| etcd 裸机二进制集群（每台节点） | 2379 / 2380 | 每台节点客户端 / 对等端口（三台一致） | 2379 应用/运维网段；2380 仅三节点互信 |
| **MinIO** | 9000 | S3 API | 应用网段 |
| MinIO | 9001 | Web Console 管理控制台 | 仅运维网段 |
| MinIO 集群（单机演示映射） | 9000 / 9002 / 9004 / 9006 | minio1 ~ minio4 S3 API | 应用网段 |
| MinIO 集群（单机演示映射） | 9001 / 9003 / 9005 / 9007 | minio1 ~ minio4 Console | 仅运维网段 |
| MinIO 裸机二进制集群（每台） | 9000 / 9001 | 每台节点 S3 API / Console | 9000 应用与节点内网；9001 仅运维网段 |
| **Kafka** | 9092 | 客户端 PLAINTEXT（裸机单机 / Docker 单机 / 集群 kafka1） | 应用网段 |
| Kafka | 9093 | KRaft controller 监听（裸机单机；Docker 单机/集群演示仅容器内，不映射宿主机） | 仅 Kafka 节点互信 / 本机 |
| Kafka | 29092 | 集群 broker 间 INTERNAL 监听（容器内，不映射宿主机） | 仅容器网络 / 节点内网 |
| Kafka 集群（Docker 单机演示映射） | 9092 / 9094 / 9096 | kafka1 / kafka2 / kafka3 客户端入口（均映射容器 EXTERNAL 9092） | 应用网段 |
| Kafka 裸机二进制集群（每台节点） | 9092 / 9093 | 每台节点 PLAINTEXT 客户端+broker 间通信 9092、KRaft controller 9093 | 9092 应用网段；9093 仅三节点互信（禁止公网） |
| **Elasticsearch** | 9200 | HTTP API（裸机单机 / Docker 单机 / 集群 es1） | 应用网段 + 运维网段 |
| Elasticsearch | 9300 | transport 节点间通信（裸机单机；Docker 单机/集群演示仅容器内，不映射宿主机） | 仅 ES 节点互信 / 本机 |
| Elasticsearch 集群（单机演示映射） | 9200 / 9202 / 9204 | es1 / es2 / es3 HTTP API（均映射容器 9200） | 应用网段 + 运维网段 |
| Elasticsearch 裸机二进制集群（每台） | 9200 / 9300 | 每台节点 HTTP API / transport（节点间通信） | 9200 应用+运维网段；9300 **仅 ES 节点互信** |
| **Kibana** | 5601 | Web UI / API（裸机单机 / Docker 单机；裸机默认连接 ES `http://127.0.0.1:9200`，Docker 通过 `es-net` 访问 `elasticsearch:9200`） | 仅运维网段 |
| Keepalived VIP | 80 / 443 | VIP 上的业务流量 | 同 Nginx |

## 二、常用放行命令示例

### firewalld（CentOS/Rocky）

```bash
# 应用端口限制来源网段
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="6379" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="3306" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="1521" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="11211" protocol="tcp" accept'

# Redis Cluster 总线（仅节点互信）
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.11/32" port port="17000-17005" protocol="tcp" accept'

# etcd 客户端与节点对等端口（2380 仅 etcd 节点网段）
firewall-cmd --permanent --add-port=2379/tcp
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="2380" protocol="tcp" accept'

# MinIO S3 API（9000 应用网段；9001 Console 仅运维网段）
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9000" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9001" protocol="tcp" accept'

# Kafka：客户端入口 9092（Docker 集群演示加 9094/9096；裸机二进制集群每台节点 9092）仅应用网段；
# 9093 controller 仅 Kafka 节点互信；Docker 集群 29092 不映射宿主机
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9092" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9094" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9096" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9093" protocol="tcp" accept'

# Elasticsearch HTTP 9200（集群演示另加 9202/9204）仅应用/运维网段；生产多机 9300 transport 仅 ES 节点互信
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9200" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9202" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9204" protocol="tcp" accept'

# Kibana Web 5601 仅运维网段
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="5601" protocol="tcp" accept'

# 裸机二进制集群：Redis 总线 17000-17001 仅节点网段；EMQX Erlang 分布 4370/4369/5369、ES transport 9300 仅节点网段
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.11/32" port port="17000-17001" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="4370" protocol="tcp" accept'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9300" protocol="tcp" accept'

# VRRP（协议号 112，keepalived 节点互信）
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.12/32" protocol value="112" accept'

firewall-cmd --reload
```

### ufw（Ubuntu）

```bash
ufw allow from 192.168.10.0/24 to any port 6379 proto tcp
ufw allow from 192.168.10.0/24 to any port 3306 proto tcp
ufw allow from 192.168.10.0/24 to any port 1883 proto tcp
ufw allow from 192.168.10.0/24 to any port 9092 proto tcp
ufw allow from 192.168.10.0/24 to any port 9093 proto tcp
ufw allow from 192.168.10.0/24 to any port 9200 proto tcp
ufw allow from 192.168.10.0/24 to any port 5601 proto tcp
ufw allow from 192.168.10.0/24 to any port 18083 proto tcp
ufw allow from 192.168.10.0/24 to any port 22121 proto tcp
ufw allow 80,443/tcp
```

## 三、安全红线

1. **Memcached**：无鉴权，历史上大量 UDP 反射攻击事故。必须 `-U 0` 禁 UDP、仅内网监听或安全组限源，本库所有方案默认已禁 UDP。
2. **Redis**：`requirepass` 必改；若仍用默认空密码+公网监听，是挖矿入侵最常见入口之一。生产建议再加 `protected-mode yes` 与 bind 内网地址。
3. **EMQX Dashboard(18083)、MySQL、Oracle EM(5500)、twemproxy stats(22222)**：管理面端口，仅运维网段可见，用完即收。
4. **Keepalived**：云环境部分厂商不允许 VRRP 组播/未报备的浮动 IP，需改单播（unicast_src_ip/unicast_peer，见 nginx/03-ha-keepalived/README.md）或使用厂商 SLB。
5. **etcd / MinIO**：etcd 默认无认证明文 HTTP，生产必须启用 TLS + RBAC 并限制 2379/2380 来源；MinIO Console(9001) 仅运维网段可见，必须修改默认 root 密码（至少 8 位），S3 API 建议经 TLS 反向代理对外。
6. **Kafka / Elasticsearch / Kibana**：Kafka 默认 `PLAINTEXT` 无认证、无 ACL（Docker 集群 `9092/9094/9096`、裸机二进制集群每台节点 `9092` 任何可达客户端均可读写，`9093` 为 KRaft controller），生产必须启用 SASL + TLS/ACL 并限制端口来源；**Elasticsearch 裸机单机默认 secure（HTTPS TLS + 强口令；`9200` 为 HTTPS，需自签 CA/证书与 `credentials.env`），可显式 `ES_SECURITY_MODE=insecure` 或 `single security insecure` 改为无认证明文 HTTP（仅演练）**；Elasticsearch Docker/集群演练与对应 Kibana Docker 默认关闭安全认证（`xpack.security.enabled: false`）仅用于内网/演练，9200/9202/9204/5601 严禁暴露公网；生产必须开启 ES security + TLS + 强口令/用户与角色并限制运维来源（Kibana 5601 仅运维网段；裸机 Kibana 连接默认 secure ES 需使用 HTTPS + `kibana_system` 凭据 + CA 证书）。
7. **MySQL / EMQX / Memcached 裸机二进制集群**：MySQL `3306` 仅应用与三节点内网、必须修改 root/repl 默认占位密码并收敛 `repl@'%'` 来源；EMQX 生产必须开启客户端认证/ACL/TLS，并修改 Dashboard 默认密码与 `EMQX_NODE_COOKIE`（4370/4369/5369 仅节点互信）；Memcached 无鉴权，`11211/22121` 仅应用与节点内网、`22222` 仅运维网段，严禁公网；所有多节点端口均需防火墙/安全组限源。
