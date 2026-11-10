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
| **Nginx** | 80 / 443 | HTTP / HTTPS | 公网或业务网段 |
| Nginx | VRRP 协议 112 | Keepalived 心跳（非 TCP 端口，协议号 112） | 仅 keepalived 两节点互信 |
| **EMQX** | 1883 | MQTT | 设备/应用网段 |
| EMQX | 8883 | MQTT over TLS | 设备/应用网段 |
| EMQX | 8083 / 8084 | MQTT over WS / WSS | 前端网段 |
| EMQX | 18083 | Dashboard 管理控制台 | 仅运维网段 |
| EMQX | 4370 | 集群节点发现/通信 | 仅 EMQX 节点互信 |
| **MySQL** | 3306 | 主库/单机服务 | 应用网段 |
| MySQL 主从 | 3306 / 3307 / 3308 | 主 / 从1 / 从2（单机演示时的宿主映射） | 应用网段 + 节点互信（3307/3308 可仅运维） |
| **Oracle** | 1521 | TNS 监听 | 应用网段 |
| Oracle | 5500 | EM Express | 仅运维网段 |
| **Memcached** | 11211 ~ 11213 | mc1 ~ mc3（单机演示宿主映射） | 应用网段；**严禁公网** |
| Memcached | 22121 / 22122 | twemproxy1 / twemproxy2 | 应用网段 |
| Memcached | 22222 | twemproxy stats 监控 | 仅运维网段 |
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

# VRRP（协议号 112，keepalived 节点互信）
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.12/32" protocol value="112" accept'

firewall-cmd --reload
```

### ufw（Ubuntu）

```bash
ufw allow from 192.168.10.0/24 to any port 6379 proto tcp
ufw allow from 192.168.10.0/24 to any port 3306 proto tcp
ufw allow from 192.168.10.0/24 to any port 1883 proto tcp
ufw allow 80,443/tcp
```

## 三、安全红线

1. **Memcached**：无鉴权，历史上大量 UDP 反射攻击事故。必须 `-U 0` 禁 UDP、仅内网监听或安全组限源，本库所有方案默认已禁 UDP。
2. **Redis**：`requirepass` 必改；若仍用默认空密码+公网监听，是挖矿入侵最常见入口之一。生产建议再加 `protected-mode yes` 与 bind 内网地址。
3. **EMQX Dashboard(18083)、MySQL、Oracle EM(5500)、twemproxy stats(22222)**：管理面端口，仅运维网段可见，用完即收。
4. **Keepalived**：云环境部分厂商不允许 VRRP 组播/未报备的浮动 IP，需改单播（unicast_src_ip/unicast_peer，见 nginx/03-ha-keepalived/README.md）或使用厂商 SLB。
