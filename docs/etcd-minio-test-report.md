# etcd / MinIO 与中间件版本升级真机测试报告

> 测试时间：2026-12-24
> 测试机：三台本地 CentOS 7.9 虚拟机（无外网、无可用 Docker 镜像源，全部离线验证）
>
> | 编号 | VM 配置 | 实际 IP | 环境 | 用途 |
> |---|---|---|---|---|
> | 100 | `E:\VMware\centos\192.168.40.100` | 192.168.40.100 | CentOS 7.9 / Docker 26.1.4 / Compose v2.27.1 / 3.7G | etcd 全形态、版本升级错误路径 |
> | 101 | `E:\VMware\centos\192.168.40.101`（vmrun 恢复后 DHCP） | 192.168.40.167 | 同上 | MinIO 全形态 |
> | 102 | `E:\VMware\centos\192.168.40.102`（vmrun 恢复后 DHCP） | 192.168.40.178 | 同上 | Nginx / Memcached / Redis 裸机脚本验证 |

## 1. 测试矩阵与结论

| 中间件 | 形态 | 测试机 | 结果 | 说明 |
|---|---|---|---|---|
| etcd v3.7.5 | 01-standalone（裸机） | 100 | ✅ | systemd 启动、endpoint health、put/get、member list 全部通过 |
| etcd v3.7.5 | 02-docker（单机） | 100 | ✅ | 离线镜像 `quay.io/coreos/etcd:v3.7.5`，healthy，put/get/del 通过 |
| etcd v3.7.5 | 03-cluster（3 节点） | 100 | ✅ | 3 节点 healthy、3 成员 started、1 leader、跨节点读写一致；修复 leader 解析后通过 |
| etcd v3.7.5 | `manage.sh` 统一入口 | 100 | ✅ | single/docker/cluster 的 deploy/status/verify 及 cluster `upgrade` 滚动升级（本地模拟 v3.7.6 tag，三节点依次重建并回归）全部通过 |
| etcd v3.7.5 | 故障演练（停 leader） | 100 | ✅ | 停 etcd1 后 etcd2/etcd3 仍健康，新 leader 选出，写入/读取成功；重启 etcd1 恢复健康 |
| MinIO `RELEASE.2025-10-15T17-29-55Z` | 01-standalone（裸机） | 101 | ✅ | 本地预置二进制安装、systemd 启动、健康检查 HTTP 200、mc alias/mb/cp/cat 通过 |
| MinIO `RELEASE.2025-10-15T17-29-55Z` | 02-docker（单机） | 101 | ✅ | 离线导入固定 tag 镜像，healthy，mc 上传/读取通过 |
| MinIO `RELEASE.2025-10-15T17-29-55Z` | 03-cluster（4 节点分布式） | 101 | ✅ | 4/4 online、4 drives online、EC:2；verify.sh 跨节点读写通过；停 1 节点仍写入/读取成功，恢复后 4/4 healthy |
| MinIO `RELEASE.2025-10-15T17-29-55Z` | `manage.sh` 统一入口 | 101 | ✅ | single/docker/cluster 的 deploy/status/verify、cluster `node-stop/node-start` 全部通过 |
| Nginx 1.30.9 | 01-standalone（源码编译） | 102 | ✅ | configure/make/install、systemd 启动、HTTP 200、stub_status、`manage.sh single status` 通过 |
| Memcached 1.6.47 | 源码编译验证 | 102 | ✅ | 安装 `libevent-devel`（离线 RPM）后 `./configure && make` 成功，`memcached --version` = 1.6.47 |
| Redis 8.12.2 | 编译器前置检查 | 102 | ✅（预期拦截） | CentOS 7 自带 gcc 4.8.5，脚本提示需安装 devtoolset-11 后退出，避免无效编译 |
| MySQL 8.4.13 / EMQX 5.8.9 | 静态校验 | 本地 | ✅ | 无外网无法获取官方包/镜像做运行时测试；脚本通过 `bash -n`、YAML 解析；版本与源地址已核实可下载 |

> 说明：本报告机器全部离线，Docker 镜像无法从 Docker Hub/quay 拉取；etcd 与 MinIO 测试用本地构建/官方静态二进制离线导入镜像（分别打上 Compose 约定的固定 tag），验证的是部署脚本与编排逻辑本身。

## 2. 发现并修复的问题

### 2.1 etcd v3.7.5 `endpoint status` 列顺序变化导致 leader 解析失败

- **现象**：`etcd/03-cluster/deploy.sh` 中三容器均已 healthy，但一直等待集群收敛直到 180s 超时。
- **根因**：脚本使用 `awk -F', ' '$5=="true"'` 判断 leader；etcdctl v3.7.5 的 `endpoint status` CSV 各列新增了
  `STORAGE VERSION` 等列，leader 列移到第 9 列，原判断恒为 0 个 leader。
- **修复**：`deploy.sh` / `verify.sh` / `manage.sh` 改为 `endpoint status -w fields`，逐节点比较 `MemberID` 与 `Leader`
  （`Leader == MemberID` 即该节点为 leader）；实测 verify.sh 正确识别 leader 并完成跨节点读写校验。

### 2.2 etcdctl v3.7.5 对 `ETCDCTL_API=3` 输出告警

- **现象**：所有 etcdctl 命令 stderr 输出 `unrecognized environment variable "ETCDCTL_API=3"`。
- **修复**：v3.7.5 已默认 v3 API，移除脚本、Compose 与文档中的 `ETCDCTL_API=3` 前缀/env 配置，输出恢复干净。

### 2.3 MinIO 社区版改为 Source-Only 分发

- **现状**：`dl.min.io` 返回 HTTP 410；官方社区版预编译二进制与 Docker 镜像不再提供；GitHub `minio/minio` 已归档，
  最后一个 tag 为 `RELEASE.2025-10-15T17-29-55Z`（commit `9e49d5e7a648...`）。官方 README 建议从源码构建。
- **方案**：Docker 形态提供固定 tag 源码构建 `Dockerfile` 与 `build-image.sh`（多阶段编译 minio + mc）；
  裸机形态支持本地预置二进制、固定 tag 源码编译与官方归档地址三种来源优先级，并支持离线预置。
- **离线实测**：在宿主侧交叉编译 `minio`(106MB) 与 `mc`(30MB) 静态二进制，上传测试机验证全部形态。

### 2.4 测试机网络

- 100/101/102 均无外网 DNS 与 TCP；将 100 默认网关切到 VMware NAT 网关 `192.168.40.2` 后 ICMP 可通但仍无法 TCP 出网
  （主机侧防火墙/NAT 限制，无法提权调整），因此全部采用 SFTP 上传 + 离线导入验证。
- 101/102 由挂起状态通过 `vmrun start` 恢复（VMware Tools 获取实际 IP 为 DHCP 分配的 .167/.178）。

## 3. 离线验证要点（可复用）

```bash
# etcd 单机（离线包放在 /usr/local/src/）
bash etcd/01-standalone/install-etcd.sh

# etcd 单机 Docker（离线导入官方镜像后）
docker load -i etcd-v3.7.5.tar && cd etcd/02-docker && docker compose up -d

# etcd 3 节点集群（离线导入镜像后）
cd etcd/03-cluster && bash deploy.sh && bash verify.sh

# MinIO 单机（本地预置 minio/mc 二进制）
MINIO_BIN=/usr/local/src/minio MC_BIN=/usr/local/src/mc bash minio/01-standalone/install-minio.sh

# MinIO Docker/集群（先在有网机器 build-image.sh 并 docker save，离线机 docker load）
cd minio/03-cluster && bash deploy.sh && bash verify.sh
```

## 4. 未覆盖项

1. MySQL 8.4.13 / EMQX 5.8.9 的运行时部署（测试机离线，无法获取官方包/镜像）；版本、仓库地址与脚本语法已核验。
2. Redis 8.12.2 裸机编译（CentOS 7 gcc 4.8 过旧，需 devtoolset-11 或更新的系统）；脚本已提前拦截并给出指引。
3. Nginx HA（Keepalived 双机 VIP，需同网段双机）、Oracle（本轮不涉及）未在本轮范围。
4. MinIO 停 2 节点降级只读行为未完整演练（停 1 节点读写已通过）。
