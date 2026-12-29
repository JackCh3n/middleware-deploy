# etcd 运维方案总览（v3.7.5）

本目录提供 etcd 在 Linux（CentOS/RHEL 7/8/9、银河麒麟 Kylin V10、Ubuntu 20.04/22.04 双分支兼容）上的四种落地形态：
**裸机单机（systemd）→ Docker 单机 → Docker 3 节点 Raft 集群 → 裸机二进制 3 节点 Raft 集群**。所有脚本遵循仓库统一规范：
`#!/usr/bin/env bash` + `set -euo pipefail`、中文注释、`[INFO]/[ERROR]` 输出、固定镜像 tag、Compose V2 写法。

> 当前版本：**etcd v3.7.5**（官方静态二进制 / 镜像 `quay.io/coreos/etcd:v3.7.5`）。
> 注意：etcdctl 3.x 默认使用 v3 API，**不要设置 `ETCDCTL_API=3`**（v3.7.5 会输出 unknown environment variable 告警）。

## 1. 目录结构

```text
etcd/
├── README.md                      # 本文件
├── manage.sh                      # 统一运维入口（single|docker|cluster|cluster-binary）
├── 01-standalone/
│   ├── install-etcd.sh            # 裸机一键安装（离线包支持，systemd 托管）
│   ├── etcd.conf.yml              # 单机配置模板（由安装脚本生成 /etc/etcd/etcd.conf.yml）
│   └── etcd.service               # systemd 服务单元模板
├── 02-docker/
│   └── docker-compose.yml         # Docker 单机（容器名 etcd）
├── 03-cluster/
│   ├── docker-compose.yml         # Docker 3 节点集群（etcd1/etcd2/etcd3，单机多容器）
│   ├── deploy.sh                  # 一键部署 + 集群收敛等待 + verify
│   ├── verify.sh                  # 3 健康 / 3 成员 / 1 leader / 跨节点读写校验
│   └── stop-all.sh                # 停止并清理容器与数据卷
└── 04-cluster-binary/
    ├── install-etcd-node.sh       # 裸机二进制集群单节点安装（3 台分别执行）
    ├── etcd.conf.yml              # 集群节点配置模板（占位符替换）
    ├── etcd.service               # systemd 服务单元模板（集群节点）
    ├── verify.sh                  # 3 节点健康 / 3 started 成员 / 1 leader / 跨节点读写
    └── README.md                  # 二进制集群架构/部署/参数/故障演练/升级/FAQ
```

## 2. 四种形态对比

| 形态 | 目录 | 适用场景 | 端口 |
|---|---|---|---|
| 裸机单机（systemd） | `01-standalone/` | 物理机/虚机，生产单节点或作为集群单成员 | 2379 / 2380 |
| Docker 单机 | `02-docker/` | 开发/测试快速启动 | 2379 / 2380 |
| Docker 3 节点集群 | `03-cluster/` | 单机多容器演示/测试 | 宿主机 2379/2380、2381/2382、2383/2384 |
| 裸机二进制 3 节点集群 | `04-cluster-binary/` | 三台物理机/虚机，每台 1 个 systemd 节点（生产多机） | 每台节点 2379 / 2380 |

## 3. 01-standalone 裸机单机

### 3.1 一键安装

```bash
sudo bash 01-standalone/install-etcd.sh
```

脚本自动完成：
1. 识别 yum（CentOS/RHEL/Kylin V10）/ apt（Ubuntu）双分支并检查依赖（离线环境检测到已有所需命令即跳过包管理器）；
2. 定位或下载 `etcd-v3.7.5-linux-<arch>.tar.gz`（按 `uname -m` 自动选择 amd64/arm64，均内置 SHA256；优先本地：脚本同目录、`/usr/local/src/`，其次 `ETCD_TARBALL`，最后官方 release URL）；
3. 校验压缩包完整性 / SHA256 → 解压安装 `etcd`、`etcdctl`、`etcdutl` 到 `/usr/local/bin`；
4. 创建无登录系统用户 `etcd`，目录 `/var/lib/etcd`（0700）、`/etc/etcd`（0750）、`/var/log/etcd`（0750）；
5. 生成 `/etc/etcd/etcd.conf.yml`（按本机 IP 写入 advertise / initial-cluster，可用 `ETCD_ADVERTISE_IP` 覆盖）；
6. 安装 `/etc/systemd/system/etcd.service` 并 `enable --now`；
7. 等待 2379 就绪，执行 `endpoint health` + `put/get/del` + `member list` 自验证。

离线安装：把对应架构的 `etcd-v3.7.5-linux-amd64.tar.gz`（x86_64）或
`etcd-v3.7.5-linux-arm64.tar.gz`（ARM64/麒麟 V10）放到 `/usr/local/src/` 或脚本同目录（或
`ETCD_TARBALL=/path/xxx.tar.gz`），再执行脚本即可跳过下载。

> **官方下载页**：`https://github.com/etcd-io/etcd/releases/tag/v3.7.5`（同时提供 x86_64/ARM64 等架构包）
>
> | 架构 | 官方包地址 | SHA256（3.7.5） |
> | --- | --- | --- |
> | x86_64（amd64） | `https://github.com/etcd-io/etcd/releases/download/v3.7.5/etcd-v3.7.5-linux-amd64.tar.gz` | `c94423a71b2fd7ce4f291968ae7d7bc76194ee16b99d2d8a83001f25f64712b4` |
> | ARM64（arm64） | `https://github.com/etcd-io/etcd/releases/download/v3.7.5/etcd-v3.7.5-linux-arm64.tar.gz` | `f213bf7cad661ff125d07dae8f9453425861a214e27946eab7d71babba20b9db` |

常用环境变量：`ETCD_VER=3.7.5`、`ETCD_ARCH=amd64|arm64`、`ETCD_ADVERTISE_IP=127.0.0.1`、
`ETCD_DOWNLOAD_URL=...`、`ETCD_SHA256=...`、`ETCD_SKIP_CHECKSUM=1`、`WAIT_TIMEOUT=60`。

### 3.2 验证与管理

```bash
systemctl status etcd --no-pager
etcdctl --endpoints=http://127.0.0.1:2379 endpoint health
etcdctl --endpoints=http://127.0.0.1:2379 put /demo/test hello
etcdctl --endpoints=http://127.0.0.1:2379 get /demo/test
etcdctl --endpoints=http://127.0.0.1:2379 member list -w table
etcdctl --endpoints=http://127.0.0.1:2379 endpoint status -w table
journalctl -u etcd -n 100 --no-pager   # 或 tail -f /var/log/etcd/etcd.log
```

防火墙（仅内网）：

```bash
firewall-cmd --permanent --add-port=2379/tcp
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="2380" protocol="tcp" accept'
firewall-cmd --reload
```

## 4. 02-docker Docker 单机

```bash
cd 02-docker
docker compose up -d
docker compose ps          # STATUS 为 Up (healthy) 即正常
docker exec etcd /usr/local/bin/etcd --version
docker exec etcd /usr/local/bin/etcdctl --endpoints=http://127.0.0.1:2379 endpoint health
```

说明：
- 官方镜像 `quay.io/coreos/etcd:v3.7.5` 为 distroless（无 shell/curl），healthcheck 使用 `CMD` 数组直接执行
  `/usr/local/bin/etcdctl`，compose 的 `command` 已显式写出 `/usr/local/bin/etcd`；
- 数据卷 `etcd-data` 挂载到 `/var/lib/etcd`，`docker compose down` 不会删除数据卷；清空数据需 `down -v`；
- 离线机器先 `docker load -i etcd-v3.7.5.tar`（有网机器 `docker save -o etcd-v3.7.5.tar quay.io/coreos/etcd:v3.7.5`）。

清理：`docker compose down`（保留数据）或 `docker compose down -v`（删除数据）。

## 5. 03-cluster 3 节点 Raft 集群

### 5.1 一键部署与验证

```bash
cd 03-cluster
bash deploy.sh        # compose up -d + 等待 3 节点 healthy + 等待收敛 + verify.sh
bash verify.sh        # 3 健康 / 3 成员 started / 恰好 1 leader / etcd1 写 etcd2/3 读
bash stop-all.sh      # docker compose down -v（连数据卷一起清理）
```

集群设计：
- 三个容器 `etcd1/etcd2/etcd3` 位于自定义网络 `etcd-cluster-net`，服务名互相可解析；
- 三节点使用一致的 `initial-cluster` 与 `initial-cluster-token`，`initial-cluster-state=new`；
- 宿主机端口错开：客户端 `2379/2381/2383`，对等 `2380/2382/2384`（容器内恒为 2379/2380）；
- 任一节点宕机，剩余 2 节点满足多数派（quorum=2），仍可读写并自动选主。

宿主机验证：

```bash
etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 endpoint health --cluster
etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 member list -w table
etcdctl --endpoints=http://127.0.0.1:2379 endpoint status -w table
```

### 5.2 故障演练（停 leader）

```bash
# 查看当前 leader（IS LEADER 为 true 的节点，etcd1 为例）
etcdctl --endpoints=http://127.0.0.1:2379,http://127.0.0.1:2381,http://127.0.0.1:2383 endpoint status -w table
docker stop etcd1                       # 模拟 leader 宕机
# 剩余节点仍健康、自动选出新 leader、读写正常
docker exec etcd2 /usr/local/bin/etcdctl --endpoints=http://etcd2:2379,http://etcd3:2379 endpoint health --cluster
docker exec etcd2 /usr/local/bin/etcdctl --endpoints=http://etcd2:2379 put /fault-drill ok
docker exec etcd3 /usr/local/bin/etcdctl --endpoints=http://etcd3:2379 get /fault-drill
docker start etcd1                      # 恢复后自动追上并回归
```

### 5.3 多机生产部署改法（Docker）

将 `docker-compose.yml` 中每个节点分别部署到 3 台机器（每台一个容器），把
`--advertise-client-urls` 与 `--initial-advertise-peer-urls` 改为各节点宿主机 IP:端口，
`--initial-cluster` 改为 `etcd1=http://<ip1>:2380,etcd2=http://<ip2>:2380,etcd3=http://<ip3>:2380`，
并放行节点间 2380。生产建议配置 TLS 双向认证 + RBAC，详见 etcd 官方文档。

> 如不想引入 Docker、希望三台机器直接用 systemd 托管二进制节点，请使用下节 `04-cluster-binary`。

## 6. 04-cluster-binary 裸机二进制 3 节点 Raft 集群

详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。要点：

- **三台机器，每台 1 个节点**：二进制安装到 `/usr/local/bin`，systemd 服务 `etcd` 托管，三节点均监听 `2379/2380`；
- 三台执行相同节点列表（脚本按本机 IP 自动识别节点，多网卡用 `ETCD_NODE_NAME=etcd1` 指定）：
  ```bash
  cd etcd/04-cluster-binary
  sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
       bash install-etcd-node.sh
  ```
- 统一入口（三台分别执行 `deploy`，第 1 台启动后暂未选主属正常）：
  ```bash
  sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
       ./manage.sh cluster-binary deploy
  ./manage.sh cluster-binary verify
  ```
- `install-etcd-node.sh`：root 校验 → 解析/校验 `ETCD_CLUSTER_NODES`（恰好 3 个 `name=IPv4`）并匹配本机 → 离线包优先（脚本同目录/`/usr/local/src`，`ETCD_TARBALL` 可指定）+ SHA256 校验 → 安装 `etcd/etcdctl/etcdutl` → 生成 `/etc/etcd/etcd.conf.yml`（`initial-cluster` 三台一致）→ 安装 `etcd.service` 并启动 → 等待本机 `2379` 监听；
- `verify.sh`：从 `/etc/etcd/etcd.conf.yml` 解析节点（可用 `ETCD_CLUSTER_NODES` 覆盖）→ 3/3 `endpoint health --cluster` → 3 个 `started` 成员 → 恰好 1 个 leader（逐节点 `endpoint status -w fields`）→ 跨节点 put/get 一致并清理测试 key；
- 离线安装：按架构把 `etcd-v3.7.5-linux-amd64.tar.gz` 或 `etcd-v3.7.5-linux-arm64.tar.gz` 放到 `/usr/local/src/` 或 `04-cluster-binary/`；其他环境变量见子目录 README；
- 相关端口与安全要求同 `01-standalone` / `03-cluster`：`2379/tcp` 应用/运维网段，`2380/tcp` 仅三节点互信；默认 HTTP 无认证仅限内网/测试。

## 7. 统一运维入口 manage.sh

```bash
./manage.sh <形态> <动作> [参数] [-y]
```

| 形态 | 常用动作 |
|---|---|
| `single` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>`（仅输出步骤） |
| `docker` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>` |
| `cluster` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <版本>`（逐节点滚动，Docker） |
| `cluster-binary` | `deploy`（本机节点，需 `ETCD_CLUSTER_NODES` + root）/ `status` / `start` / `stop` / `restart`（本机 systemd）/ `verify` / `upgrade <版本>`（输出滚动步骤） |

```bash
./manage.sh single deploy
./manage.sh docker deploy && ./manage.sh docker verify
./manage.sh cluster deploy
./manage.sh cluster verify
./manage.sh cluster upgrade 3.7.6 -y     # Docker 集群接受 3.7.6 / v3.7.6，依次升级 etcd1 -> etcd2 -> etcd3
./manage.sh docker upgrade 3.7.6         # 需确认或 -y
# 裸机二进制三节点（三台分别执行 deploy，全部完成后任意一台 verify）
sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" ./manage.sh cluster-binary deploy
./manage.sh cluster-binary verify
./manage.sh help
```

## 8. 升级与备份

- **快照备份**：
  ```bash
  etcdctl --endpoints=http://127.0.0.1:2379 snapshot save /var/lib/etcd/snapshot-$(date +%F-%H%M%S).db
  etcdctl snapshot status /var/lib/etcd/snapshot-*.db -w table
  ```
- **Docker 集群滚动升级**：`./manage.sh cluster upgrade <版本> -y` 逐节点替换镜像并等待回归；每次仅停/重建一个节点，
  其余 2 节点维持多数派。
- **裸机单机升级**：`./manage.sh single upgrade <版本>` 打印完整步骤（备份快照 → 替换二进制 → 重启验证 → 回滚方法）。
- **裸机二进制集群滚动升级**：`./manage.sh cluster-binary upgrade <版本>` 打印步骤；逐台使用
  `sudo ETCD_VER=<版本> ETCD_CLUSTER_NODES="<原节点列表>" bash 04-cluster-binary/install-etcd-node.sh`，
  每台升级后 `verify.sh` 确认 3/3 健康再升级下一台；详见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)。
- **回滚**：恢复升级前备份的二进制/镜像 tag 并重启；数据目录升级前建议复制备份。

## 9. 参数速查

| 项 | 默认值 | 位置 |
|---|---|---|
| 客户端端口 / 对等端口 | 2379 / 2380 | `install-etcd.sh`、`04-cluster-binary/`、compose |
| 数据目录 | `/var/lib/etcd`（裸机单机/二进制集群）/ 数据卷（Docker） | `etcd.conf.yml`、compose |
| 配置文件 | `/etc/etcd/etcd.conf.yml` | `01-standalone/`、`04-cluster-binary/` |
| 日志 | `/var/log/etcd/etcd.log`（裸机）/ stderr（容器） | `etcd.conf.yml` |
| 配额 / 压缩 | `quota-backend-bytes=2GiB`、`auto-compaction-retention=1h` | compose / conf |
| 心跳 / 选举超时 | 100ms / 1000ms | `etcd.conf.yml` |

## 10. 常见问题

- **2379/2380 端口被占用**：先停掉同机其它 etcd 或换端口；单机与集群演示不要同时启动。
- **集群只剩 2 个节点还能用吗**：3 节点多数派为 2，停 1 节点仍可读写；停 2 节点只剩 1 节点，失去多数派（只读/不可写），需恢复节点或从快照重建。
- **改了配置不生效**：确认配置路径 `/etc/etcd/etcd.conf.yml`，改完 `systemctl restart etcd`。
- **清空数据重新组网**：`systemctl stop etcd && rm -rf /var/lib/etcd/* && systemctl start etcd`（裸机单机）；
  裸机二进制集群需三台分别清空后按集群方式重新初始化（见 [`04-cluster-binary/README.md`](04-cluster-binary/README.md)）；
  Docker 集群执行 `stop-all.sh`（`down -v`）后重新 `deploy.sh`。
- **裸机二进制集群首台启动后无 leader**：3 节点静态集群需 2/3 节点在线才能选主；在三台都执行安装后运行 `verify.sh`，并检查三台 `ETCD_CLUSTER_NODES`/`initial-cluster` 一致、2380 互通。
- **生产安全**：默认 HTTP 无认证仅适用于内网/测试；生产必须启用 TLS + RBAC，并严格限制 2379/2380 来源
  （详见 `docs/port-plan.md` 安全红线）。

## 11. 验证记录

- 真机测试（100）：单机安装、Docker 单机、3 节点集群部署/验证、停 leader 故障演练全部通过；
  修复了 v3.7.5 `endpoint status` 列变化导致 leader 解析失效的问题。
  详见 [`docs/etcd-minio-test-report.md`](../docs/etcd-minio-test-report.md)。
- 真机测试（100/101/102，2026-12-28）：裸机二进制 3 节点集群部署、`verify.sh`、`manage.sh cluster-binary` status/verify/upgrade/restart、停 leader 读写演练、重复安装保留数据全部通过；修复了 `Type=notify` 逐台部署阻塞等问题。
  详见 [`docs/etcd-kafka-binary-cluster-test-report.md`](../docs/etcd-kafka-binary-cluster-test-report.md)。
