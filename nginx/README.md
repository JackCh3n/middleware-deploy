# Nginx 部署方案总览

中间件运维项目 Nginx 子方案，覆盖三种部署形态：**单机源码编译**（模块可定制）、**Docker 单机**、**Keepalived 双机主备 VIP 高可用**（含双主互备变体），并提供反向代理负载均衡 upstream 标准用法。

## 1. 方案选型

| 方案 | 目录 | 适用场景 | 特点 |
|---|---|---|---|
| 单机源码编译 | `01-standalone/` | 物理机/虚机、需自定义编译模块与参数 | nginx-1.30.9，systemd 托管，配置最可控 |
| Docker 单机 | `02-docker/` | 容器化环境、快速交付与迁移 | `nginx:1.30.9-alpine`，配置/页面/日志全部持久化挂载，带 healthcheck |
| Keepalived 双机主备 | `03-ha-keepalived/` | 统一入口层高可用、单 VIP | VRRP VIP 秒级漂移 + nginx 存活联动自愈，支持双主互备变体（双 VIP 双活） |

> 版本基线：Nginx stable **1.30.9**（源码编译与 Docker 镜像统一，镜像固定 tag `nginx:1.30.9-alpine`）；mainline 当前为 1.31.11，可用于热升级/滚动升级演练示例。

## 2. 目录结构

```
nginx/
├── README.md                        # 本文件：方案总览
├── 01-standalone/                   # 方案一：源码编译单机
│   ├── install-nginx.sh             # 一键编译安装脚本（双分支）
│   ├── nginx.conf                   # 生产主配置（逐段中文注释）
│   └── nginx.service                # systemd 服务单元
├── 02-docker/                       # 方案二：Docker 单机
│   ├── docker-compose.yml           # Compose V2 编排（healthcheck + 自定义网络）
│   ├── conf/nginx.conf              # 容器内路径版主配置
│   └── html/index.html              # 部署成功标识页
└── 03-ha-keepalived/                # 方案三：Keepalived 双机主备 VIP 高可用
    ├── README.md                    # 架构图/原理/演练/防火墙/双主变体
    ├── install-ha.sh                # 一键部署脚本（master|backup 复用）
    ├── keepalived-master.conf       # 主节点模板（priority 100）
    ├── keepalived-backup.conf       # 备节点模板（priority 90）
    ├── check-nginx.sh               # nginx 存活检测（先自愈再降权漂移）
    └── nginx-lb.conf                # 负载均衡反代配置（两节点一致）
```

## 3. 方案一：单机源码编译（01-standalone）

**部署步骤**（root 执行）：

官方下载页：`https://nginx.org/en/download.html`；本方案使用源码包 `https://nginx.org/download/nginx-1.30.9.tar.gz`（源码与 CPU 架构无关，x86_64 与 ARM64/aarch64 均用同一份源码编译）。

```bash
# 上传 01-standalone 下 3 个文件到目标机同一目录后：
chmod +x install-nginx.sh
./install-nginx.sh
```

脚本自动完成：双分支装依赖（CentOS: gcc gcc-c++ make wget pcre-devel zlib-devel openssl-devel / Ubuntu: build-essential libpcre3-dev zlib1g-dev libssl-dev）→ 创建 www 无登录用户 → 下载并编译 nginx-1.30.9 → 安装 nginx.conf 与 nginx.service → `systemctl enable --now nginx` → 自验证。

**需修改项**：`install-nginx.sh` 顶部变量 `NGINX_VER` / `INSTALL_DIR` / `SRC_DIR`（改安装目录需同步修改 `nginx.service` 内路径）。

**验证命令**：

```bash
curl -I http://127.0.0.1/                     # 期望: HTTP 200
systemctl status nginx
/usr/local/nginx/sbin/nginx -t
curl http://127.0.0.1/nginx_status            # 状态页（仅本机可访问）
```

## 4. 方案二：Docker 单机（02-docker）

**部署步骤**：上传 `02-docker` 整个目录到目标机后：

```bash
cd 02-docker
docker compose up -d
```

容器 `nginx-web`（`nginx:1.30.9-alpine`）映射 80/443，主配置/静态页只读挂载、日志持久化到 `./logs`；healthcheck 用镜像自带 busybox wget 探测本机 80 端口。

**需修改项**：`docker-compose.yml` 端口映射；`conf/nginx.conf` 按需启用 443 TLS server（文件内含注释示例）。

**验证命令**：

```bash
docker compose ps                                   # STATUS 应为 healthy
curl -I http://127.0.0.1/                           # 期望: HTTP 200
docker exec nginx-web nginx -t
docker logs --tail 20 nginx-web
```

## 5. 方案三：Keepalived 双机主备 VIP 高可用（03-ha-keepalived）

架构（client → VIP → MASTER/BACKUP → 后端池）、VRRP 原理、切换演练、防火墙放行 VRRP（协议 112）与**双主互备变体**详见 `03-ha-keepalived/README.md`。

**快速部署**（两台机器分别执行）：

```bash
# node1（主）
./install-ha.sh master 192.168.10.100 eth0
# node2（备）
./install-ha.sh backup 192.168.10.100 eth0
```

**验证命令与演练**：

```bash
ip addr show eth0 | grep 192.168.10.100     # 主节点应持有 VIP
curl -I http://192.168.10.100/              # 经 VIP 访问后端池
# 漂移演练: 主节点 systemctl stop keepalived（约 3 秒 VIP 漂到备节点），
#           systemctl start keepalived 后默认抢占切回；
#           nginx 故障演练见 03-ha-keepalived/README.md 第 6 节
```

## 6. 反向代理负载均衡 upstream 用法说明

标准配置见 `03-ha-keepalived/nginx-lb.conf`，四种调度算法与被动健康检查示例：

```nginx
upstream web_pool {
    # 1. 轮询（默认）: 不加任何指令，逐个分发
    # 2. 权重: weight 越大分得越多，适合后端机器配置不均（3:1 分流）
    server 192.168.10.21:8080 weight=3 max_fails=3 fail_timeout=30s;
    server 192.168.10.22:8080 weight=1 max_fails=3 fail_timeout=30s;
    # 3. ip_hash:      同一客户端源 IP 固定打到同一后端（会话保持），加在 server 之前
    # 4. least_conn:   优先分给活跃连接最少的后端（长连接/请求耗时差异大时推荐）

    # 被动健康检查: 30 秒(fail_timeout)内失败 3 次(max_fails)标记不可用 30 秒，
    #              恢复后自动重新纳入；再加一台 backup 后端可兜底全部主力故障
    keepalive 64;    # 到后端长连接池，需配合 proxy_http_version 1.1
                     # 与 proxy_set_header Connection ""
}
```

注意：nginx 开源版仅支持上述**被动**健康检查（依赖真实请求失败计数）；若需主动探活，可自行加第三方模块 nginx_upstream_check_module 或改用商业版。

## 7. 端口/协议放行表

| 端口/协议号 | 类型 | 用途 | 放行范围 |
|---|---|---|---|
| 80 | TCP | HTTP | 客户端可访问（负载入口/VIP） |
| 443 | TCP | HTTPS | 客户端可访问 |
| 112 (VRRP) | **IP 协议号，非端口** | Keepalived VRRP 心跳通告（组播 224.0.0.18 或单播对端） | 仅主备两节点之间；云安全组需添加"自定义协议 112/VRRP"规则，源为对端内网 IP；禁组播的云环境改用 unicast 单播（见 03 README 第 7 节） |
| 8080（示例） | TCP | 后端应用池端口 | 仅 HA 两节点可访问 |

## 8. 通用注意事项

- 所有脚本/配置均为 **UTF-8 + LF** 编码；从 Windows 上传到 Linux 后如出现 `\r` 报错，执行 `sed -i 's/\r$//' 文件名` 修复。
- 脚本在 Linux 上执行前先加执行权限：`chmod +x *.sh`。
- 各方案可修改参数统一集中在脚本/编排文件顶部变量，README 已逐项注明，不存在硬编码散落。
- 日志位置：方案一/三 `/usr/local/nginx/logs` 或 `/var/log/nginx`；方案二宿主机 `02-docker/logs/`；keepalived 检测日志 `/var/log/chk-nginx.log`，VRRP 事件日志 CentOS 在 `/var/log/messages`、Ubuntu 在 `/var/log/syslog`。

## 9. 一键运维（manage.sh）

`manage.sh` 位于本目录（与 01/02/03 三个子目录同级），是三种形态的统一运维入口，重点补齐两项能力：**单机源码二进制热升级**（USR2/WINCH/QUIT 全流程，连接不中断）与 **HA VIP 主动切换 / 双机滚动升级**。上传整个 `nginx/` 目录到 Linux 后：

```bash
chmod +x manage.sh
./manage.sh help        # 查看完整用法矩阵
```

全局约定：破坏性动作（`switch` / `upgrade`）默认要求输入 `yes` 确认，加 `-y` 跳过；动作开始输出 `[INFO] ==> ...`，完成输出 `[OK] ...`；任一步失败立即停止并给出排查与回滚指引。

### 9.1 用法矩阵

`./manage.sh <形态> <动作> [参数] [-y]`，形态：`single`（裸机）/ `docker` / `ha`。

| 形态 | 动作 | 参数 | 说明 |
|---|---|---|---|
| single | deploy | — | root 检测后转调 `01-standalone/install-nginx.sh` 源码安装 |
| single | status | — | 版本 / systemd 状态 / worker 数 / HTTP 首行 / stub_status 连接数 |
| single | start / stop / restart / reload | — | `systemctl` 服务控制 |
| single | upgrade | `<版本>` | 源码热升级：下载 → configure（自动复用 install-nginx.sh 的 `CONFIGURE_MODULES` 同组 --with 参数，兜底 `nginx -V`）→ make → 备份旧二进制 → `make install`（旧二进制自动改名 `nginx.old`）→ `nginx -t` → USR2 拉新 master → WINCH 平滑停旧 worker → QUIT 退旧 master → 验证，如 `1.31.11` |
| single | verify | — | `nginx -t` + HTTP 200 + Server 响应头断言 |
| docker | deploy | — | `cd 02-docker && docker compose up -d` |
| docker | status | — | `compose ps` + 容器内版本 + HTTP 响应 |
| docker | start / stop / restart / reload | — | 容器生命周期；reload 为容器内 `nginx -s reload`（不重启容器） |
| docker | upgrade | `<镜像tag>` | sed 改 compose 镜像 → `up -d --no-deps nginx-web` → 等待 healthy → 容器内 `nginx -v`，如 `1.31.11-alpine` |
| docker | verify | — | 容器 healthy + HTTP 200 + 容器内 `nginx -t` 断言 |
| ha | deploy | `master\|backup [VIP] [网卡]` | 转调 `03-ha-keepalived/install-ha.sh` |
| ha | status | — | keepalived/nginx 状态 + 本机角色（MASTER/BACKUP，读 keepalived.conf）+ 是否持有 VIP（`ip addr` 实测） |
| ha | start / stop / restart | — | systemd 控制（stop 先 keepalived 释放 VIP 再停 nginx；start 先 nginx 后 keepalived） |
| ha | reload | — | 仅 reload nginx，keepalived 不动，VIP 不受影响 |
| ha | switch | `to-backup` / `to-master` | VIP 主动切换：让出（stop keepalived，VIP 漂对端）/ 抢回（start keepalived，抢占模式自动切回）；切换后打印 ping/tcpdump 观测建议 |
| ha | upgrade | `<版本\|tag> master\|backup` | 双机滚动升级向导：自动识别本机 nginx 安装方式（源码热升级 / 换镜像 / yum/apt 包），按角色走分支并输出对端要执行的命令 |
| ha | verify | — | keepalived/nginx/VIP/HTTP 断言 + check-nginx.sh 自愈测试建议（kill nginx 观察自动拉起） |

### 9.2 典型示例

（1）单机热升级 1.30.9 → 1.31.x（stable → mainline，连接不中断）：

```bash
./manage.sh single status                 # 升级前快照
./manage.sh single upgrade 1.31.11         # 需输入 yes（-y 跳过）
./manage.sh single verify                 # 升级后断言
# 说明: configure 参数自动读取 01-standalone/install-nginx.sh 顶部的
#       NGINX_USER / NGINX_GROUP / CONFIGURE_MODULES，模块清单与首次安装完全一致
```

（2）VIP 手动切换（计划内维护窗口）：

```bash
# MASTER 机: 让出 VIP（约 1-3 秒漂到 BACKUP）
./manage.sh ha switch to-backup
# 对端 BACKUP 机: 验证接管（应显示 持有 VIP=是）
./manage.sh ha status
# 维护完成后在 MASTER 机抢回（抢占模式自动切回）
./manage.sh ha switch to-master
# 观测: ping -c 5 192.168.10.100 看漂移期间 1-3 个丢包；tcpdump -ni any vrrp 看 VRRP 易主
```

（3）双机滚动升级步骤（先 BACKUP 后 MASTER，两台各执行一次）：

```
 node2 (BACKUP)                          node1 (MASTER，持有 VIP 192.168.10.100)
     |                                          |
  1) ./manage.sh ha upgrade 1.31.11 backup       |
     |   本机无 VIP，升级不影响业务             |
     |                                          |
     +--------- 脚本提示去 MASTER 机 ----------> |
                                        2) ./manage.sh ha upgrade 1.31.11 master
                                            |   stop keepalived  -> VIP 漂到 node2
                                            |   升级本机 nginx    -> 业务此刻在 node2
                                            |   start keepalived  -> 抢占模式抢回 VIP
     |                                          |
  3) 两台分别 ./manage.sh ha verify + curl -I http://192.168.10.100/ 全链路复核
```

说明：MASTER 分支重启 keepalived 后按默认抢占模式抢回 VIP；若希望升级窗口内 VIP 留在对端，可保持 keepalived 停止，或两端 `keepalived.conf` 的 `vrrp_instance` 中加 `nopreempt` 改为非抢占（两端需同时调整，且 priority 需重新规划）。

### 9.3 回滚方法索引

| 场景 | 回滚方法 |
|---|---|
| single 热升级失败/退回旧版 | `cp -a /usr/local/nginx/sbin/nginx.old /usr/local/nginx/sbin/nginx` 后执行 `./manage.sh single upgrade <旧版本>`（反向再走一遍 USR2 流程）；另存在时间戳备份 `sbin/nginx.bak.<时间戳>`；应急（会断连）`systemctl restart nginx` |
| docker 镜像升级 | `./manage.sh docker upgrade <旧tag>`（脚本自动 sed 改回并重建容器） |
| HA 节点 nginx（源码） | 同 single 热升级回滚（nginx.old + 反向 USR2） |
| HA 节点 nginx（发行版包） | CentOS：`yum/dnf downgrade nginx-<旧版本>`；Ubuntu：`apt-get install nginx=<旧版本>`，随后 `systemctl restart nginx` |
| VIP 误切/需切回 | MASTER 机执行 `./manage.sh ha switch to-master`；或对端执行 `to-backup` |
| keepalived 配置回退 | `cp /etc/keepalived/keepalived.conf.bak.<时间戳> /etc/keepalived/keepalived.conf && systemctl restart keepalived`（install-ha.sh 部署时自动生成带时间戳备份） |
