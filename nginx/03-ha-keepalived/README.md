# Nginx + Keepalived 双机主备 VIP 高可用

## 1. 架构

```
                      +----------------------+
                      |        客户端         |
                      +----------+-----------+
                                 | HTTP(S) 请求（始终访问 VIP，不感知节点切换）
                                 v
                      +----------------------+
                      | VIP: 192.168.10.100  |   VRRP（IP 协议号 112）
                      +----------+-----------+   故障时自动漂移到存活节点
                                 |
             +-------------------+--------------------+
             | MASTER node1 (192.168.10.11)           | BACKUP node2 (192.168.10.12)
             |  nginx + keepalived (priority 100)     |  nginx + keepalived (priority 90)
             |  /etc/nginx/conf.d/nginx-lb.conf       |  /etc/nginx/conf.d/nginx-lb.conf
             |  vrrp_script chk_nginx (存活联动)       |  vrrp_script chk_nginx (存活联动)
             +-------------------+--------------------+
                                 | proxy_pass 反向代理（web_pool 负载均衡）
              +------------------+------------------+
              |                                     |
              v                                     v
   +---------------------+               +---------------------+
   | 192.168.10.21:8080  |               | 192.168.10.22:8080  |
   | web_pool weight=3   |               | web_pool weight=1   |
   +---------------------+               +---------------------+
```

## 2. 工作原理

- **VRRP（Virtual Router Redundancy Protocol）**：两台节点组成一个虚拟路由器（`virtual_router_id 51`），对外仅暴露虚拟 IP（VIP）。MASTER 周期性（`advert_int 1` 秒）向组播地址 `224.0.0.18` 发送 VRRP 通告；BACKUP 收不到通告超时后接管 VIP，实现秒级切换。
- **priority 抢占**：主 `100` > 备 `90`。默认抢占模式：MASTER 恢复并权重回升后，VIP 自动切回主节点。
- **vrrp_script 联动 nginx 存活**：keepalived 每 2 秒执行 `check-nginx.sh`；nginx 进程不在时脚本先尝试 `systemctl restart nginx` 自愈，自愈失败 `exit 1`，连续 2 次（`fall 2`）后权重 `-30`（100-30=70 < 90），VIP 漂移到备节点；检测连续成功 2 次（`rise 2`）后权重恢复，VIP 抢回。
- **流量链路**：客户端 → VIP → 当前持有 VIP 的 nginx → `proxy_pass` 到后端 `web_pool`，后端无感知切换。

## 3. 文件清单

| 文件 | 用途 |
|---|---|
| `install-ha.sh` | 一键部署脚本，两台机器复用（`master`/`backup` 角色） |
| `keepalived-master.conf` | 主节点 keepalived 配置模板（priority 100） |
| `keepalived-backup.conf` | 备节点 keepalived 配置模板（priority 90） |
| `check-nginx.sh` | nginx 存活检测脚本（先自愈再触发降权漂移） |
| `nginx-lb.conf` | 高可用节点上的负载均衡反代配置（两台完全一致） |

## 4. 部署步骤

前提：两台同网段机器（示例 node1=192.168.10.11 主、node2=192.168.10.12 备）、后端服务 192.168.10.21/22:8080 已就绪；规划 VIP=192.168.10.100，网卡用 `ip addr` 确认（CentOS 常为 `ens33`，Ubuntu 常为 `ens33`/`eth0`）。

1. 将本目录 5 个文件上传到两台机器的同一目录（如 `/root/install-ha/`）。
2. 修改 `install-ha.sh` 顶部默认 VIP/网卡，或在命令行直接传参（推荐）。
3. 按后端实际地址修改 `nginx-lb.conf` 中 `upstream web_pool` 的 server 列表（两台保持一致）。
4. 两台机器分别执行：
   ```bash
   # node1（主节点）
   chmod +x install-ha.sh check-nginx.sh
   ./install-ha.sh master 192.168.10.100 eth0

   # node2（备节点）
   chmod +x install-ha.sh check-nginx.sh
   ./install-ha.sh backup 192.168.10.100 eth0
   ```
5. 脚本自动完成：双分支安装 nginx+keepalived（生产可替换为 `../01-standalone` 编译版 nginx）→ 生成 `/etc/keepalived/keepalived.conf`（自动替换 VIP 与网卡）→ 安装 `check-nginx.sh` → 安装 `/etc/nginx/conf.d/nginx-lb.conf` → 启动并设开机自启 → 验证 VIP 绑定。

## 5. 部署验证

```bash
# 主节点: 应能看到 VIP 绑定在指定网卡上（inet 192.168.10.100/24 ...)
ip addr show eth0 | grep 192.168.10.100

# 备节点: 正常情况看不到 VIP（主故障时才接管）
ip addr show eth0 | grep 192.168.10.100

# 通过 VIP 访问（应返回后端应用响应）
curl -I http://192.168.10.100/

# 服务与 VRRP 状态
systemctl status keepalived nginx
# CentOS 查看 VRRP 日志（Ubuntu 为 /var/log/syslog）
tail -f /var/log/messages | grep -i keepalived
```

## 6. VIP 漂移切换演练

先开观察窗口（两个终端）：

```bash
# node1 / node2 均执行
tail -f /var/log/messages | grep -i keepalived     # Ubuntu: /var/log/syslog
# node2 上持续观察 VIP 是否出现
watch -n 1 'ip addr show eth0 | grep 192.168.10.100'
```

**方式 A：停 keepalived，VIP 立即漂移（advert_int=1，约 3 秒内完成）**

```bash
node1# systemctl stop keepalived
# 预期: node1 日志 Leaving MASTER STATE；node2 日志 Entering MASTER STATE，
#       node2 网卡上出现 VIP；期间 curl -I http://192.168.10.100/ 短暂超时后恢复
node1# systemctl start keepalived
# 预期: node1 抢回 VIP（默认抢占模式），node2 回到 BACKUP STATE
```

**方式 B：模拟 nginx 彻底故障（屏蔽自愈，验证 vrrp_script 降权漂移）**

```bash
node1# systemctl stop nginx && systemctl mask nginx
# 预期: check-nginx.sh 重启失败 exit 1，fall 2 后优先级 100-30=70 < 90，
#       keepalived 日志出现 Vi_1 Entering BACKUP STATE，VIP 漂移到 node2
node1# systemctl unmask nginx && systemctl start nginx
# 预期: rise 2 次检测成功后权重恢复 100，node1 抢回 VIP
```

> 说明：仅 `systemctl stop nginx` 时，check-nginx.sh 会在 2 秒内自动拉起 nginx（自愈），VIP 不漂移——这是设计行为（优先自愈、自愈失败才切换）。

## 7. 防火墙放行 VRRP（IP 协议号 112，不是端口）

VRRP 是 IP 层协议（协议号 112，组播 224.0.0.18），主备两节点之间必须放行，否则 BACKUP 收不到通告会误抢占，出现双 VIP 脑裂。

```bash
# firewalld（CentOS）
firewall-cmd --permanent --add-rich-rule='rule protocol value="vrrp" accept'
firewall-cmd --permanent --add-service=http --add-service=https
firewall-cmd --reload

# ufw（Ubuntu）—— 注意不能写成 ufw allow 112（那是 TCP 112 端口，是错的）
ufw allow from 192.168.10.12 to any proto vrrp   # 在 node1 上执行，源为对端
ufw allow from 192.168.10.11 to any proto vrrp   # 在 node2 上执行，源为对端

# iptables 通用
iptables -I INPUT -p 112 -j ACCEPT
```

云安全组（阿里云/腾讯云等）：入方向新增自定义协议规则，协议号填 `112`，源地址填对端节点内网 IP。部分公有云禁用 VRRP 组播，需改用单播，在 `vrrp_instance` 中追加：

```nginx
    unicast_src_ip 192.168.10.11     # 本机物理 IP（node2 上写 192.168.10.12）
    unicast_peer {
        192.168.10.12                # 对端物理 IP（node2 上写 192.168.10.11）
    }
```

## 8. 双主互备变体（双 VIP 互为主备）

主备模式备节点平时空转。若想两台同时承载流量，可配置两个 VRRP 实例互为主备，业务侧把一半流量指向 VIP-1、一半指向 VIP-2：

- node1：`VI_1` MASTER（priority 100，VIP 192.168.10.100）+ `VI_2` BACKUP（priority 90，VIP 192.168.10.101）
- node2：`VI_1` BACKUP（priority 90，VIP .100）+ `VI_2` MASTER（priority 100，VIP .101）

配置要点：

1. 两个实例 `virtual_router_id` 必须不同（如 51/52），且同一实例主备两端一致；
2. 两个实例分别持有不同 VIP，`auth_pass` 按实例各自设置；
3. 两实例共用 `vrrp_script chk_nginx`：任一节点 nginx 故障降权后，两个 VIP 同时漂到对端（对端临时承载全部流量）；
4. 建议 DNS/客户端对两个 VIP 做解析分摊，或上层再接 CDN/SLB。

示例（node1 侧，在 keepalived.conf 中并列两个实例）：

```nginx
vrrp_instance VI_1 {
    state MASTER
    interface eth0
    virtual_router_id 51
    priority 100
    advert_int 1
    authentication { auth_type PASS; auth_pass 1111; }
    virtual_ipaddress { 192.168.10.100/24 }
    track_script { chk_nginx }
}
vrrp_instance VI_2 {
    state BACKUP
    interface eth0
    virtual_router_id 52
    priority 90
    advert_int 1
    authentication { auth_type PASS; auth_pass 2222; }
    virtual_ipaddress { 192.168.10.101/24 }
    track_script { chk_nginx }
}
```

node2 侧对称交换：`VI_1` 改 BACKUP/90，`VI_2` 改 MASTER/100。
