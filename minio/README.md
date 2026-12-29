# MinIO 运维方案总览（社区版 source-only 固定 tag）

本目录提供 MinIO 在 Linux（CentOS 7/8/9、Ubuntu 20.04/22.04 双分支兼容）上的四种落地形态：
**裸机单机（systemd）→ Docker 单机 → Docker 4 节点 Erasure Coding 分布式集群 → 裸机二进制 4 节点分布式集群**。

> **分发现状（2026-12-24 核实）**：MinIO 官方社区版已改为 **Source-Only 分发**：
> `dl.min.io/server/minio/release/...` 返回 `410 Gone`，官方不再提供预编译社区版二进制与 Docker 镜像；
> GitHub `minio/minio` 已归档（public archive），最后版本为 **`RELEASE.2025-10-15T17-29-55Z`**
> （commit `9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a`）。因此本方案：
> - Docker 形态用固定 tag 源码构建 `Dockerfile`（同时编译 `mc`）生成 `minio/minio:RELEASE.2025-10-15T17-29-55Z`；
> - 裸机形态支持本地预置二进制 / 固定 tag 源码编译（Go 1.24.8）/ 官方归档 URL 三种来源，离线环境优先本地预置。
> - 社区版已归档、不再接收安全更新，生产请评估 AGPLv3 义务与安全风险，并隔离内网、修改默认口令。
>
> 官方归档发布页：`https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z`（历史下载页：`https://min.io/download`）。归档前官方预编译二进制路径（现已返回 410，仅作内网镜像/打包参考），x86_64 与 ARM64 分别对应：
> - x86_64：`https://dl.min.io/server/minio/release/linux-amd64/archive/minio.RELEASE.2025-10-15T17-29-55Z`
> - ARM64：`https://dl.min.io/server/minio/release/linux-arm64/archive/minio.RELEASE.2025-10-15T17-29-55Z`
>
> 因已改为 Source-Only，推荐使用固定源码 tag 编译（`GOARCH=amd64` 或 `arm64`）或准备与目标架构匹配的本地二进制。

## 1. 目录结构

```text
minio/
├── README.md                      # 本文件
├── manage.sh                      # 统一运维入口（single|docker|cluster|cluster-binary）
├── 01-standalone/
│   ├── install-minio.sh           # 裸机一键安装（离线二进制/源码构建，systemd 托管）
│   └── README.md                  # 裸机安装详细说明
├── 02-docker/
│   ├── Dockerfile                 # 固定源码 tag 多阶段构建（minio + mc，alpine:3.20 运行时）
│   ├── build-image.sh             # 封装 docker build（支持 SAVE_FILE 导出离线包）
│   ├── docker-compose.yml         # Docker 单机（容器名 minio，9000/9001）
│   └── README.md                  # Docker/镜像构建与离线导入说明
├── 03-cluster/
│   ├── docker-compose.yml         # 4 节点分布式（minio1~minio4，EC:2）
│   ├── deploy.sh                  # 一键部署 + 等待 4 节点 online
│   ├── verify.sh                  # 4 节点 healthy/online + 跨节点对象读写校验
│   ├── stop-all.sh                # 停止并清理容器/网络/数据卷
│   └── README.md                  # 集群部署、故障演练、多机生产改法
└── 04-cluster-binary/
    ├── install-minio-node.sh      # 单节点安装脚本（四台分别执行，分布式端点一致）
    ├── minio.service              # systemd 服务单元模板
    ├── verify.sh                  # 4 节点健康 / online / 跨节点对象读写校验
    ├── manage-local.sh            # 本机运维入口（被 manage.sh cluster-binary 转发）
    └── README.md                  # 裸机二进制分布式架构/部署/离线/安全
```

## 2. 四种形态对比

| 形态 | 目录 | 适用场景 | 端口（宿主机） | 数据 |
|---|---|---|---|---|
| 裸机单机（systemd） | `01-standalone/` | 物理机/虚机单机 | 9000 API / 9001 Console | `/var/lib/minio/data` |
| Docker 单机 | `02-docker/` | 开发/测试快速启动 | 9000 API / 9001 Console | 卷 `minio-data` |
| 4 节点分布式集群 | `03-cluster/` | 高可用演示（单机 4 容器）/生产可拆 4 机 | API 9000/9002/9004/9006；Console 9001/9003/9005/9007 | 卷 `minio1-data`~`minio4-data` |
| 裸机二进制 4 节点集群 | `04-cluster-binary/` | 四台物理机/虚机、不使用 Docker 的生产形态 | 每台节点 API 9000 / Console 9001 | 每台节点 `/var/lib/minio/data` |

> 分布式（Erasure Coding）最少 4 节点。默认 4 节点 4 drive、**EC:2**（data=2, parity=2）：
> 停 1 节点可读写（3 online）；停 2 节点只读；停 3 节点不可用。

## 3. 快速开始

### 3.1 CI 自动构建多架构二进制（推荐）

仓库提供共享构建脚本 [`scripts/build-minio-binaries.sh`](../scripts/build-minio-binaries.sh) 以及 GitHub Actions / CNB 两条流水线，无需在本地或目标机安装 Go 即可获得与架构匹配的二进制：

- **GitHub Actions**：`.github/workflows/minio-binaries.yml`
  - push `main` 且 `minio/**`、构建脚本或 workflow 变更时自动构建，并上传 Actions 制品；
  - Actions 页面选择 **MinIO Binaries → Run workflow** 可手动构建，默认同时创建/更新 Release `minio-RELEASE.2025-10-15T17-29-55Z` 并上传附件（首次需先手动触发一次，或直接下载 Actions 制品）。
- **CNB**：`.cnb.yml` 中的 `minio-binaries` 流水线（`golang:1.24.8` 环境，`ifModify` 同上）自动构建，并将产物作为当前 **commit 附件** 上传（构建记录/附件页下载）。

产物（两架构各一份压缩包 + 校验文件）：

```text
minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64.tar.gz
minio-RELEASE.2025-10-15T17-29-55Z-linux-arm64.tar.gz
SHA256SUMS
```

每个压缩包解压目录 `minio-RELEASE.2025-10-15T17-29-55Z-linux-<arch>/` 内含 `minio`、`mc`、`LICENSE-minio`、`LICENSE-mc`、`BUILD-INFO.txt`；二进制为 `CGO_ENABLED=0` 静态编译（兼容 CentOS 7 老内核）。离线部署前在联网机下载并校验：

```bash
sha256sum -c SHA256SUMS
tar -xzf minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64.tar.gz   # ARM64 改 linux-arm64
sudo install -m 0755 minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64/minio /usr/local/src/minio
sudo install -m 0755 minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64/mc    /usr/local/src/mc
```

> 本地也可直接运行 `bash scripts/build-minio-binaries.sh`（要求 Go >= 1.24.8，默认同时构建 `amd64 arm64`；`ARCHES=amd64` 可只构建单架构，`MINIO_GOPROXY` 可覆盖模块代理）。

### 3.2 Docker 镜像准备（社区版无官方镜像）

联网机器构建固定源码 tag 镜像：

```bash
cd minio/02-docker
bash build-image.sh                       # 生成 minio/minio:RELEASE.2025-10-15T17-29-55Z
SAVE_FILE=minio-image.tar.gz bash build-image.sh   # 同时导出离线包
```

离线机器导入：

```bash
docker load -i minio-image.tar.gz
docker images | grep 'minio/minio'        # 应存在 RELEASE.2025-10-15T17-29-55Z
```

> 构建需要网络（GitHub codeload 源码 + Go 模块代理 + 基础镜像）；国内可覆盖 `GO_IMAGE` / `RUNTIME_IMAGE` /
> `GOPROXY`（详见 `02-docker/README.md`）。离线测试环境可参考测试报告中的离线构建方式。

### 3.3 一键部署

```bash
# 裸机单机（需 root；离线环境先按 3.1 准备 minio/mc 二进制，见 01-standalone/README.md）
sudo bash minio/01-standalone/install-minio.sh

# Docker 单机（先修改 docker-compose.yml 中 MINIO_ROOT_PASSWORD）
cd minio/02-docker && docker compose up -d

# 4 节点分布式集群（先修改四个服务的 MINIO_ROOT_PASSWORD）
cd minio/03-cluster && bash deploy.sh && bash verify.sh

# 裸机二进制 4 节点分布式集群（四台分别执行，节点列表一致；全部完成后任意一台 verify）
cd minio/04-cluster-binary
sudo MINIO_CLUSTER_NODES="minio1=192.168.10.31,minio2=192.168.10.32,minio3=192.168.10.33,minio4=192.168.10.34" \
     bash install-minio-node.sh
bash verify.sh    # 需要本机有 mc 才能做完整对象读写校验
```

## 4. 统一运维入口 manage.sh

```bash
./manage.sh <形态> <动作> [参数] [-y]
```

| 形态 | 动作 |
|---|---|
| `single` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <镜像tag>`（仅输出步骤） |
| `docker` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `upgrade <镜像tag>` |
| `cluster` | `deploy` / `status` / `start` / `stop` / `restart` / `verify` / `node-stop <节点>` / `node-start <节点>` / `upgrade <镜像tag>`（逐节点滚动） |
| `cluster-binary` | `deploy`（本机节点，需 root 与 `MINIO_CLUSTER_NODES`）/ `status` / `start` / `stop` / `restart` / `verify`（集群级）/ `upgrade <tag>`（打印滚动步骤） |

```bash
./manage.sh single deploy
./manage.sh docker deploy && ./manage.sh docker verify
./manage.sh cluster deploy
./manage.sh cluster verify
./manage.sh cluster node-stop minio4       # 故障演练：停单节点（3 online 仍可读写）
./manage.sh cluster node-start minio4
./manage.sh cluster upgrade RELEASE.2025-10-15T17-29-55Z -y   # 目标 tag 需已在本地镜像中存在
sudo MINIO_CLUSTER_NODES="minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4" ./manage.sh cluster-binary deploy  # 四台分别执行
./manage.sh cluster-binary verify                             # 4 节点健康/online/跨节点对象读写
./manage.sh help
```

> 修改过 compose / `/etc/minio/minio.env` 中的账号密码时，执行 `verify` / `status` 前通过环境变量传入：
> `MINIO_ROOT_USER=xxx MINIO_ROOT_PASSWORD=yyy ./manage.sh docker verify`。

## 5. 验证要点

```bash
# 健康检查（所有形态）
curl -fsS http://127.0.0.1:9000/minio/health/live && echo OK

# 版本
minio --version                                  # 裸机
docker exec minio /usr/bin/minio --version       # Docker
docker exec minio1 /usr/bin/minio --version      # 集群

# S3 读写（镜像内置 mc）
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio \
  mc alias set local http://127.0.0.1:9000 minioadmin ChangeMe_123
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio mc mb local/demo
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio mc ls local
```

裸机与集群详细验证命令见各子目录 README；真机测试结果见
[`docs/etcd-minio-test-report.md`](../docs/etcd-minio-test-report.md)。

## 6. 升级说明

- 社区版已归档，没有官方持续发布的新 tag；`upgrade <新tag> -y` 要求目标镜像**已存在于本地**
  （`docker load` 导入或自行从新源码构建并打 tag），会按节点滚动替换 Compose 中镜像 tag 并重建容器。
- 裸机 `upgrade` 仅打印步骤：备份 `/var/lib/minio/data` 与 `/etc/minio` → 替换 `/usr/local/bin/minio`（与可选 `mc`）→
  `systemctl restart minio` → 健康检查与 `minio --version` 验证；保留旧二进制用于回滚。
- 数据兼容：跨版本升级前必须备份数据目录；不同部署形态（节点/drive 数量）切换时需使用全新空数据目录。

## 7. 安全与注意事项

- **密码**：默认 `minioadmin` / `ChangeMe_123` 仅占位（密码至少 8 位），投产前必须修改并确保（Docker 或裸机二进制）集群 4 节点一致；裸机二进制四台须保持时间同步（NTP/chrony）；
- **端口**：9000 S3 API 仅内网/应用网段，9001 Console 仅运维网段（见 `docs/port-plan.md` 安全红线）；
- **许可与维护**：MinIO 社区版为 AGPLv3 且已归档不再维护，商用/对外服务需评估合规与安全风险；
- **离线**：所有运维脚本只依赖 `docker`/`docker compose` 与镜像内置 `mc`/`curl`，离线机器导入镜像即可运行。
