# 中间件部署方案总库

一套覆盖 **Redis / Nginx / MQTT(EMQX) / MySQL / Oracle / Memcached** 六大常用中间件的运维部署方案库。
每个中间件一个子目录（即一个独立方案），方案内按部署形态编号分级：
**01-standalone（裸机单机）→ 02-docker（Docker 单机）→ 03/04（集群 / 高可用）**。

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
│   └── oracle-aliyun-image-test.md   # 阿里云 lhrbest Oracle 19c 镜像 108 实测报告（含 cgroup v2 绕过）
├── common/
│   └── install-docker.sh      # 公共前置：Docker Engine + Compose 插件一键安装
├── redis/                     # Redis：单机 / Docker / 主从+哨兵 / 3主3从 Cluster
├── nginx/                     # Nginx：源码单机 / Docker / Keepalived 双机高可用
├── mqtt/                      # MQTT(EMQX 5.x)：裸机 / Docker / 3 节点集群
├── mysql/                     # MySQL 8.0：裸机 / Docker / 一主二从 GTID 复制
├── oracle/                    # Oracle：23ai Free 容器 / 19c 静默安装 / Data Guard 主备
└── memcached/                 # Memcached：裸机 / Docker / twemproxy 3 节点分片集群
```

## 方案矩阵总览

| 中间件 | 裸机单机 | Docker 单机 | 集群 / 高可用 | 高可用能力 |
|---|---|---|---|---|
| Redis | `redis/01-standalone`（源码编译 7.2.5） | `redis/02-docker` | `redis/03-sentinel`（1主2从+3哨兵，自动故障转移）<br>`redis/04-cluster`（3主3从分片集群） | 主从热备 + 自动选主；Cluster 兼顾分片与高可用 |
| Nginx | `nginx/01-standalone`（源码编译 1.26.3） | `nginx/02-docker` | `nginx/03-ha-keepalived`（双机 Keepalived 主备 VIP，README 含双主变体） | VIP 秒级漂移，入口层无单点 |
| MQTT (EMQX) | `mqtt/01-standalone`（官方软件源 5.8.3） | `mqtt/02-docker` | `mqtt/03-cluster`（3 节点静态集群，消息跨节点路由） | 节点故障客户端重连其他节点，会话分布式 |
| MySQL | `mysql/01-standalone`（mysql80 官方源） | `mysql/02-docker` | `mysql/03-master-slave`（一主二从 GTID，含半同步开启方法） | 主库故障可提升从库；读写分离扩展路线见 README |
| Oracle | `oracle/02-standalone`（19c 静默安装） | `oracle/01-docker`（23ai Free 免许可） | `oracle/03-dataguard`（Data Guard 物理备库 + DG Broker） | 主备同步/LGWR SYNC，支持 switchover/failover |
| Memcached | `memcached/01-standalone` | `memcached/02-docker` | `memcached/03-cluster`（twemproxy + 3 节点 ketama 分片） | 代理分片；无持久化，故障恢复靠重建缓存 |

> 编号即建议的试用顺序：先单机跑通，再上 Docker，最后按容量/可用性需求选择集群方案。

## 快速开始

```bash
# 1) Docker 相关方案的前置（裸机方案不需要）
bash common/install-docker.sh

# 2) 进入任意中间件目录，按其 README 执行，例如：
cd redis/04-cluster && bash create-cluster.sh    # 一键 3主3从
cd mysql/03-master-slave && bash setup-replication.sh && bash verify.sh
cd nginx/03-ha-keepalived && bash install-ha.sh master 192.168.10.100 eth0   # 主节点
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
./manage.sh nginx single upgrade 1.27.4   # 源码热升级（USR2/WINCH，连接不中断）
./manage.sh nginx ha switch to-backup     # VIP 主动切到对端（计划内维护）
./manage.sh oracle dg switchover -y       # Data Guard 计划内切换
./manage.sh oracle dg failover            # 主库宕机，备库接管（打印原主库善后步骤）
./manage.sh mqtt cluster upgrade 5.9.0    # EMQX 滚动升级（种子节点最后）
./manage.sh memcached cluster drain mc2   # 分片集群安全摘除节点（undrain 回归）
```

约定：`-y` 放参数任意位置可跳过破坏性动作（切换/升级/清缓存等）的交互确认；
各中间件的完整动作矩阵见其目录下 `./manage.sh help`（各 README 也附有说明章节）。

## 统一规范（全库约定）

1. **密码必须修改**：所有脚本/编排文件中密码统一以 `ChangeMe_123` 占位并集中在文件顶部变量区，投产前逐一替换；建议入库前接入配置管理或密钥管理。
2. **脚本规范**：bash 一律 `#!/usr/bin/env bash` + `set -euo pipefail`，中文注释，`[INFO]/[ERROR]` 进度输出，出错即停；CentOS 与 Ubuntu 双分支兼容。
3. **容器规范**：Compose V2 写法（`docker compose`），固定镜像版本 tag，`restart: unless-stopped`，自定义 bridge 网络，固定 container_name，关键服务带 healthcheck。
4. **防火墙原则**：只放行规划端口与来源网段（见 `docs/port-plan.md`）；Memcached/Redis 等无鉴权或弱鉴权服务严禁暴露公网。
5. **换行符**：脚本均为 LF。若曾在 Windows 上编辑过，执行前先 `sed -i 's/\r$//' 文件名` 或用 `dos2unix` 处理。

## 运维建议

- **备份**：Redis 开 AOF（方案默认 everysec）；MySQL 定期 `mysqldump --single-transaction` 或 XtraBackup；Oracle 用 RMAN；Memcached 视为可丢失缓存不做备份。
- **监控**：所有服务接入统一监控（Prometheus + 各 exporter / EMQX Dashboard / keepalived VIP 探测），告警关注主从延迟（MySQL `Seconds_Behind_Master`）、Redis `cluster_state`、VIP 归属。
- **演练**：每个高可用方案目录内自带演练脚本（redis `failover-test.sh`、nginx 切换演练、oracle `switchover-test.sh`），投产前至少演练一次。

## 扩展路线

如需继续纳入 RabbitMQ、Kafka、Elasticsearch、etcd、ZooKeeper 等中间件，按同样的 `01-standalone / 02-docker / 03-cluster` 三段式结构在根目录新建子目录即可。

## 运行环境与架构支持

| 环境 | 状态 | 说明 |
|---|---|---|
| x86_64 + Debian/Ubuntu/CentOS | ✅ 已实测 | Memcached 全 Docker 形态在 Debian 12 上验证通过（见 `docs/memcached-test-report.md`） |
| **aarch64 信创（银河麒麟 V10 / 鲲鹏 920）** | ✅ 已实测 | Memcached 全 Docker 形态在麒麟 V10 aarch64（64KB 页 / cgroup v1 / 无外网）验证通过（见 `docs/memcached-arm-test-report.md`） |
| 信创离线环境 | 📄 有专门指南 | Docker 静态安装、arm64 镜像离线导入、跨架构构建 twemproxy：见 `docs/arm-offline-deploy.md` |

> 架构要点：本库 Docker 形态依赖的官方镜像（memcached/redis/nginx/mysql/emqx/ubuntu）均有多架构变体，
> 用 `docker pull --platform linux/arm64` 即可取得；`03-cluster` 的 twemproxy 需源码编译，
> 离线/跨架构场景请按 `docs/arm-offline-deploy.md` 在有网机器 buildx 构建后导入。
> **自编译 Redis（`redis/01-standalone`）在 ARM64 需注意 jemalloc 的 64KB 页陷阱**
> （`--with-lg-page=16` 或 `--malloc libc`），否则启动报 `Unsupported system page size`。

## 版本记录

版本规则：初始 1.0；常规提交 +0.0.1；漏洞修复 +0.1；大改动/重写 +1。

| 版本 | 日期 | 说明 |
|---|---|---|
| 1.0 | 2026-10-30 | 初始版本：六中间件三形态方案库入库 |
| 1.1 | 2026-10-30 | 修复 memcached manage.sh 文本协议 `\r` 污染数值解析（flush 校验/集群 stats 求和报错） |
| 1.2 | 2026-10-30 | 修复 03-cluster：`hash: ketama` 非法配置改为 `hash: md5`（twemproxy `fnv1a_64` 实现劣化实测 1000 key 分布 499/301/200，md5 为 320/345/335）；verify.sh 改增量校验 + 唯一 key |
| 1.3 | 2026-10-30 | 修复 twemproxy 自身 stats 访问：compose 映射 stats 端口（22222/22223），manage.sh `proxy_stats()` 改走 stats 端口取 JSON；`cluster flush` 移除无效的经 proxy flush_all 路径（twemproxy 不转发该命令） |
| 1.3.1 | 2026-10-30 | 新增 memcached 108 测试机测试报告（docs/memcached-test-report.md） |
| 1.4 | 2026-10-30 | 新增 ARM64 真机验证：麒麟 V10 aarch64（Kunpeng-920 / 64KB 页 / cgroup v1 / 无外网）上 Memcached 02-docker 与 03-cluster 全项通过；补充构建与镜像要点 |
| 1.4.1 | 2026-10-30 | 文档：新增 docs/arm-offline-deploy.md（信创离线部署指南：静态 Docker 28.5.1 + Compose V2、arm64 镜像 save/load、buildx 跨架构构建 twemproxy）与 docs/memcached-arm-test-report.md |
| 1.5 | 2026-10-31 | 编排形态真机验证：Redis（02/03/04 含故障转移）、Nginx（02）、MySQL（02/03 主从）、Oracle（01，23ai Free 23.26.3.0.0）在 108 + 日本双机全部通过；新增 docs/orchestration-test-report.md |
| 1.5.1 | 2026-10-31 | 修复 MySQL 编排两个真机 bug：从库 my.cnf 移除 super_read_only（阻断镜像初始化）；deploy 前 chmod 644 conf/*.my.cnf（MySQL 忽略全局可写配置）；Oracle 01-docker README 记录 EM Express 5500 默认不启用及开启方法 |
| 1.6 | 2026-11-04 | 阿里云 lhrbest Oracle 19c 镜像 108 实测通过（19.0.0.0.0，CDB+PDB、监听、CRUD、SYSDBA 远程登录）；文档化 cgroup v2 下 systemd 冻结与手工建库绕过方案；新增 docs/oracle-aliyun-image-test.md |
