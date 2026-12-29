# etcd 裸机二进制 3 节点 Raft 集群（04-cluster-binary）

本目录提供 etcd v3.7.5 的**多机裸机二进制集群方案**：三台独立机器/虚机，每台部署 1 个 etcd 节点，二进制安装到 `/usr/local/bin`，由 systemd 服务 `etcd` 托管；三节点使用静态 `initial-cluster` 组成 3 节点 Raft 集群，容忍 1 个节点故障（多数派 2/3）。

- 适用场景：物理机/虚机直接部署、不使用 Docker、要求 systemd 原生托管的生产或测试环境；
- 与 `03-cluster/` 的区别：`03-cluster` 是单机多容器 Docker Compose 演示形态；本目录是**三台机器、每台 1 个 systemd 服务**的真实多机二进制形态；
- 所有节点统一使用客户端端口 `2379`、对等端口 `2380`（无需像单机多容器那样错开宿主机端口）。

## 1. 架构

```text
        ┌─────────────────────── 3 台机器（每台 1 个 etcd 节点，systemd 托管）───────────────────────┐
        │                                                                                          │
        │   etcd1（192.168.10.11）      etcd2（192.168.10.12）      etcd3（192.168.10.13）            │
        │   ┌──────────────────┐        ┌──────────────────┐        ┌──────────────────┐            │
        │   │ systemd: etcd    │        │ systemd: etcd    │        │ systemd: etcd    │            │
        │   │ etcd v3.7.5      │◀──────▶│ etcd v3.7.5      │◀──────▶│ etcd v3.7.5      │            │
        │   │ client   :2379   │  2380  │ client   :2379   │  2380  │ client   :2379   │            │
        │   │ peer     :2380   │  Raft  │ peer     :2380   │  Raft  │ peer     :2380   │            │
        │   │ /var/lib/etcd    │        │ /var/lib/etcd    │        │ /var/lib/etcd    │            │
        │   └──────────────────┘        └──────────────────┘        └──────────────────┘            │
        │        ▲                             ▲                             ▲                     │
        │        └──────── 应用/运维客户端（etcdctl 访问任意节点 :2379）─────────┘                     │
        └──────────────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 三节点 `initial-cluster` 完全一致：`etcd1=http://IP1:2380,etcd2=http://IP2:2380,etcd3=http://IP3:2380`；
- 三节点 `initial-cluster-token` 一致（默认 `etcd-cluster`，可用 `ETCD_CLUSTER_TOKEN` 修改）；
- 每节点 `advertise-client-urls=http://本机IP:2379`、`initial-advertise-peer-urls=http://本机IP:2380`；
- 数据目录 `/var/lib/etcd`、日志 `/var/log/etcd/etcd.log`（轮转：单文件 100MB，保留 7 天/5 个备份）；
- 任一节点宕机，剩余 2 节点满足多数派（quorum=2），仍可读写并自动重新选主；停 2 节点会失去多数派。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-etcd-node.sh` | 单节点安装脚本：解析节点/识别本机 → 定位或下载 etcd tarball 并校验 → 安装二进制 → 生成 `/etc/etcd/etcd.conf.yml` 与 systemd 服务 → 启动并等待本机 2379 监听 |
| `etcd.conf.yml` | 集群节点配置模板（`__NODE_NAME__`/`__NODE_IP__`/`__INITIAL_CLUSTER__`/`__CLUSTER_TOKEN__`/`__LOG_FILE__` 占位符） |
| `etcd.service` | systemd 服务单元模板（`User=etcd`、`Type=notify`、`Restart=always`） |
| `verify.sh` | 集群验证脚本：3/3 endpoint health、3 个 started 成员、恰好 1 个 leader、跨节点读写一致性；测试 key 自动清理 |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **3 台** Linux 机器（CentOS/RHEL 7/8/9、银河麒麟 Kylin V10 或 Ubuntu 20.04/22.04），systemd 运行，root 或 sudo 权限；
2. 三台机器之间放通：客户端 `2379/tcp`（应用/运维网段）、对等 `2380/tcp`（**仅三节点内网互信**）；
3. 三台机器都放置本目录（含 `install-etcd-node.sh`、`etcd.conf.yml`、`etcd.service`、`verify.sh`）；
4. 确定三台机器可达 IP，例如 `192.168.10.11/12/13`，准备一致的节点列表字符串（三台必须相同）：
   ```bash
   ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13"
   ```
5. 离线环境：按架构准备 `etcd-v3.7.5-linux-amd64.tar.gz`（x86_64）或 `etcd-v3.7.5-linux-arm64.tar.gz`（ARM64/麒麟 V10），放到 `/usr/local/src/` 或本目录（也可用 `ETCD_TARBALL=/path/...`）；脚本按 `uname -m` 自动选择架构，优先使用本地包，不访问网络。官方下载页：`https://github.com/etcd-io/etcd/releases/tag/v3.7.5`。

| 架构 | 官方包地址 | SHA256（3.7.5） |
| --- | --- | --- |
| x86_64（amd64） | `https://github.com/etcd-io/etcd/releases/download/v3.7.5/etcd-v3.7.5-linux-amd64.tar.gz` | `c94423a71b2fd7ce4f291968ae7d7bc76194ee16b99d2d8a83001f25f64712b4` |
| ARM64（arm64） | `https://github.com/etcd-io/etcd/releases/download/v3.7.5/etcd-v3.7.5-linux-arm64.tar.gz` | `f213bf7cad661ff125d07dae8f9453425861a214e27946eab7d71babba20b9db` |

## 4. 三台部署

在**三台机器上分别执行**（`ETCD_CLUSTER_NODES` 必须完全一致，脚本按本机 IP 自动识别当前节点）：

```bash
cd etcd/04-cluster-binary
sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
     bash install-etcd-node.sh
```

或通过统一入口（等价）：

```bash
sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
     ./manage.sh cluster-binary deploy
```

脚本执行流程：

1. 校验 root、模板文件、`ETCD_CLUSTER_NODES`（恰好 3 个 `name=IPv4`，名称/IP 不重复）；
2. 按本机 IP 匹配节点并确定 `NODE_NAME`/`NODE_IP`（多网卡无法唯一匹配时用 `ETCD_NODE_NAME=etcd1` 指定）；
3. 识别操作系统（CentOS/RHEL/Rocky/Alma/OL、银河麒麟 Kylin V10、Ubuntu 20.04/22.04）并检查基础工具（已有工具时不访问软件源，适配离线）；
4. 定位本地 tarball（`ETCD_TARBALL` → 脚本同目录 → `/usr/local/src/`），否则下载；完成 SHA256 校验（3.7.5 amd64/arm64 内置官方值）；
5. 解压安装 `etcd`/`etcdctl`/`etcdutl` 到 `/usr/local/bin`，创建无登录用户 `etcd` 及 `/var/lib/etcd`、`/etc/etcd`、`/var/log/etcd`；
6. 按模板生成 `/etc/etcd/etcd.conf.yml`（`name`/`advertise`/`initial-cluster` 按本节点写入，三节点其余参数一致）；
7. 停止已有 etcd 服务、检查 2379/2380 端口，安装 `/etc/systemd/system/etcd.service`，`enable` + `restart`；
8. 等待本机 systemd active 且 2379 监听（默认最多 60 秒；单节点启动后需 2/3 节点在线才能选主，因此默认不等待整个集群健康）。

三台全部执行完成后，在**任意一台**执行验证：

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

> 说明：三台可以顺序执行安装脚本；第 1 台启动时集群尚未选主属正常现象。若希望单台安装脚本在其余节点已就绪时等待整个集群收敛，可设置 `WAIT_CLUSTER_TIMEOUT=90`。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ETCD_CLUSTER_NODES` | 无（必填） | `etcd1=IP1,etcd2=IP2,etcd3=IP3`，恰好 3 个节点，三台一致 |
| `ETCD_NODE_NAME` | 自动按本机 IP 匹配 | 显式指定本机节点名（必须存在于 `ETCD_CLUSTER_NODES`），多网卡/匹配不唯一时使用 |
| `ETCD_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验（仅特殊网络场景） |
| `ETCD_CLUSTER_TOKEN` | `etcd-cluster` | 初始集群令牌，三台必须一致；仅允许字母/数字/`._-` |
| `ETCD_VER` | `3.7.5` | 目标版本（接受 `3.7.5` 或 `v3.7.5`） |
| `ETCD_ARCH` | `uname -m` 自动识别 | `amd64` / `arm64` / `ppc64le` / `s390x` |
| `ETCD_TARBALL` | 空 | 指定本地压缩包路径，跳过本地查找与下载 |
| `ETCD_DOWNLOAD_URL` | GitHub Release 地址 | 覆盖下载地址（内网镜像） |
| `ETCD_SHA256` | 3.7.5 amd64/arm64 内置值 | 覆盖压缩包 SHA256（64 位 hex） |
| `ETCD_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 SHA256 校验（仍做 tar 完整性检查） |
| `WAIT_TIMEOUT` | `60` | 等待本机 systemd/2379 端口就绪的超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 等待整个集群健康收敛的超时（秒）；`0` 不等待，三台完成后执行 `verify.sh` |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/etcd`、`etcdctl`、`etcdutl` | etcd v3.7.5 官方静态二进制 |
| `/etc/etcd/etcd.conf.yml` | 节点 YAML 配置（0640 root:etcd） |
| `/var/lib/etcd` | 数据目录（0700 etcd:etcd；含 `member/`） |
| `/var/log/etcd/etcd.log` | etcd 日志（轮转开启） |
| `/etc/systemd/system/etcd.service` | systemd 服务单元（`User=etcd`、`ExecStart=/usr/local/bin/etcd --config-file /etc/etcd/etcd.conf.yml`） |

手工查看状态：

```bash
systemctl status etcd --no-pager
etcdctl --endpoints=http://192.168.10.11:2379,http://192.168.10.12:2379,http://192.168.10.13:2379 endpoint health --cluster
etcdctl --endpoints=http://192.168.10.11:2379,http://192.168.10.12:2379,http://192.168.10.13:2379 member list -w table
etcdctl --endpoints=http://192.168.10.11:2379,http://192.168.10.12:2379,http://192.168.10.13:2379 endpoint status -w table
journalctl -u etcd -n 100 --no-pager      # 或 tail -f /var/log/etcd/etcd.log
```

> etcdctl 3.x 默认使用 v3 API，**不要设置 `ETCDCTL_API=3`**（v3.7.5 会将其视为未知环境变量并告警）。

## 7. 验证脚本说明

`verify.sh` 在任意一个已安装 etcd 的集群节点执行，自动从 `/etc/etcd/etcd.conf.yml` 的 `initial-cluster` 解析三节点地址（也可用 `ETCD_CLUSTER_NODES` 覆盖）：

1. `endpoint health --cluster`：要求返回 0 且 3 个 endpoint 全部 `is healthy`（需多数派在线）；
2. `member list`：恰好 3 个 `started` 成员，且包含 `etcd1`/`etcd2`/`etcd3`；
3. Leader 检查：逐个节点执行 `endpoint status -w fields`，比较 `MemberID` 与 `Leader`，要求恰好 1 个 leader；
4. 跨节点读写：在节点 1 写入测试 key，分别从节点 2、节点 3 读取并校验一致，最后删除测试 key（失败时 trap 尽力清理）。

退出码 `0` 表示全部通过；非 0 时输出 `[ERROR]` 原因。

## 8. 故障演练（停 leader / 单节点）

```bash
# 查看当前 leader（IS LEADER 为 true 的节点）
etcdctl --endpoints=http://192.168.10.11:2379,http://192.168.10.12:2379,http://192.168.10.13:2379 endpoint status -w table

# 在 leader 节点（以 etcd1 为例）停服
sudo systemctl stop etcd
# 或使用 manage.sh（本机节点）：./manage.sh cluster-binary stop

# 在剩余节点验证：2/3 节点仍健康、自动选出新 leader、读写正常
etcdctl --endpoints=http://192.168.10.12:2379,http://192.168.10.13:2379 endpoint health --cluster
etcdctl --endpoints=http://192.168.10.12:2379 put /fault-drill ok
etcdctl --endpoints=http://192.168.10.13:2379 get /fault-drill
etcdctl --endpoints=http://192.168.10.12:2379 del /fault-drill

# 恢复 etcd1 并回归
sudo systemctl start etcd
# 或 ./manage.sh cluster-binary start
# 等待恢复后执行完整验证
bash verify.sh
```

注意：停 1 节点期间 `verify.sh` 因要求 3/3 健康会失败，属预期；剩余 2 节点多数派仍可用。不要同时停 2 个节点。

## 9. 统一运维入口（manage.sh）

```bash
./manage.sh cluster-binary deploy    # 部署本机节点（需 root + ETCD_CLUSTER_NODES；三台分别执行）
./manage.sh cluster-binary status    # 本机 systemd + 三节点 endpoint health/member/status
./manage.sh cluster-binary verify    # 执行 04-cluster-binary/verify.sh
./manage.sh cluster-binary start     # systemctl start etcd（本机）
./manage.sh cluster-binary stop      # systemctl stop etcd（本机）
./manage.sh cluster-binary restart   # systemctl restart etcd 并等待 2379 监听
./manage.sh cluster-binary upgrade 3.7.6   # 输出逐节点滚动升级步骤（不自动执行）
```

其它形态（`single` 裸机单机、`docker` Docker 单机、`cluster` Docker 3 容器集群）保持不变，详见 [`../README.md`](../README.md)。

## 10. 防火墙

仅内网放通，生产建议启用 TLS/RBAC 后进一步收紧：

```bash
# CentOS / firewalld（示例网段 192.168.10.0/24）
firewall-cmd --permanent --add-port=2379/tcp
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port=2380 protocol=tcp accept'
firewall-cmd --reload

# Ubuntu / ufw
ufw allow 2379/tcp
ufw allow from 192.168.10.0/24 to any port 2380 proto tcp
```

## 11. 升级、重置与回滚

- **滚动升级（推荐）**：使用 `./manage.sh cluster-binary upgrade <版本>` 查看步骤；核心流程为逐节点执行
  `sudo ETCD_VER=<版本> ETCD_CLUSTER_NODES="<原节点列表>" bash install-etcd-node.sh`，每次只升级 1 台，等待 `verify.sh` 恢复 3/3 健康后再升级下一台（2/3 多数派始终可用）。升级前建议在任意节点保存快照并备份 `/etc/etcd/etcd.conf.yml` 与旧二进制。
- **快照备份**：
  ```bash
  etcdctl --endpoints=http://192.168.10.11:2379,http://192.168.10.12:2379,http://192.168.10.13:2379 \
    snapshot save /var/lib/etcd/snapshot-$(date +%F-%H%M%S).db
  etcdctl snapshot status /var/lib/etcd/snapshot-*.db -w table
  ```
- **回滚**：停服后恢复旧二进制与 `/etc/etcd/etcd.conf.yml` 备份，`systemctl start etcd`，执行 `verify.sh`。
- **清空数据重新组网**（三台分别执行，**三台都清空后同时重新初始化**）：
  ```bash
  sudo systemctl stop etcd
  sudo rm -rf /var/lib/etcd/*
  sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" bash install-etcd-node.sh
  ```
  只清空单个节点而不重建成员关系，会导致该节点数据与集群不一致，需按 etcd 成员变更流程处理后重新加入。
- **单节点重装**：脚本检测到已有 `/var/lib/etcd/member` 会保留数据；若该节点之前是单机或属于其它集群，直接复用旧数据会启动失败，必须先备份并清空数据目录。

## 12. 常见问题

- **启动后 `endpoint health` 失败/无 leader**：3 节点静态集群需至少 2/3 节点启动并完成选举；确认 `ETCD_CLUSTER_NODES` 三台一致、节点 IP 互相可达、`2380/tcp` 与 `2379/tcp` 未被防火墙拦截，并检查 `journalctl -u etcd -n 100` 或 `/var/log/etcd/etcd.log`。
- **`member list` 中节点 IP/名称不符**：检查各节点 `/etc/etcd/etcd.conf.yml` 的 `name`、`initial-cluster` 与 `initial-advertise-peer-urls` 是否与 `ETCD_CLUSTER_NODES` 一致；DHCP 环境请使用不会变化的 IP 或在 `/etc/hosts` 固定解析。
- **端口被占用**：脚本安装前会停止旧 `etcd` 服务并检查 2379/2380；若被其它进程占用，先释放端口或停止冲突服务（`ss -lntp | grep -E '2379|2380'`）。
- **已有单机数据迁移到集群**：本方案不自动清空数据；请先备份单机数据，再停止服务、清空 `/var/lib/etcd` 后按集群方式重新初始化三台节点（单机数据可导出/导入）。
- **安全**：默认 HTTP 无认证、无 TLS，仅用于内网/测试；生产必须配置 TLS 双向认证 + RBAC，并限制 2379/2380 来源（见 `docs/port-plan.md`）。
