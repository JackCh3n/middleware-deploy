# MinIO 裸机二进制 4 节点分布式集群（04-cluster-binary）

本目录提供 MinIO 的**多机裸机二进制分布式集群方案**：四台独立机器/虚机，每台部署 1 个 MinIO 节点（systemd 服务 `minio`），四个数据目录 `/var/lib/minio/data` 组成 1 个分布式 Erasure Coding 集群（4 drives，**EC:2**）。任一节点均可提供 S3 API（`9000/tcp`）与 Console（`9001/tcp`）。

> **分发现状**：MinIO 社区版已改为 Source-Only 分发且仓库归档，最后版本为 `RELEASE.2025-10-15T17-29-55Z`（详见 [`../README.md`](../README.md)）。本方案优先使用**本地预置二进制**，其次固定 tag 源码构建（Go 1.24.8），最后才尝试下载；离线环境请提前准备二进制。

- 与 `03-cluster/` 的区别：`03-cluster` 是单机 4 容器 Docker Compose 演示形态；本目录是**四台机器、每台 1 个 systemd 服务**的真实多机二进制形态；
- 四节点使用相同端口：API `9000/tcp`、Console `9001/tcp`；
- 分布式模式最少 4 个 drive/节点；**不要随意增删节点或清空单节点数据目录**。

## 1. 架构

```text
        ┌──────────────────── 4 台机器（每台 1 个 MinIO 节点，systemd 托管）────────────────────┐
        │                                                                                     │
        │   minio1（IP1）           minio2（IP2）           minio3（IP3）           minio4（IP4） │
        │   ┌──────────────┐     ┌──────────────┐     ┌──────────────┐     ┌──────────────┐   │
        │   │ systemd:     │     │ systemd:     │     │ systemd:     │     │ systemd:     │   │
        │   │  minio       │◀───▶│  minio       │◀───▶│  minio       │◀───▶│  minio       │   │
        │   │ API     :9000│     │ API     :9000│     │ API     :9000│     │ API     :9000│   │
        │   │ Console :9001│     │ Console :9001│     │ Console :9001│     │ Console :9001│   │
        │   │ /var/lib/    │     │ /var/lib/    │     │ /var/lib/    │     │ /var/lib/    │   │
        │   │ minio/data   │     │ minio/data   │     │ minio/data   │     │ minio/data   │   │
        │   └──────────────┘     └──────────────┘     └──────────────┘     └──────────────┘   │
        │          ▲                    ▲                    ▲                    ▲            │
        │          └──── S3 客户端 / mc：http://IP1:9000 ... IP4:9000（任一节点均可读写）──────┘ │
        └─────────────────────────────────────────────────────────────────────────────────────┘
```

集群设计要点：

- 四个节点执行**完全相同**的分布式端点列表：
  `minio server http://IP1:9000/var/lib/minio/data http://IP2:9000/var/lib/minio/data http://IP3:9000/var/lib/minio/data http://IP4:9000/var/lib/minio/data --address :9000 --console-address :9001`
- 4 drives 默认 EC:2（data=2，parity=2）：**停 1 节点（3 online）读写正常；停 2 节点（2 online）只读；停 3 节点不可用**；
- 四节点必须使用**完全一致**的 `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD`，且时间同步（NTP/chrony）；
- `--console-address` 显式固定 `:9001`，避免随机端口。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-minio-node.sh` | 单节点安装脚本：节点解析/本机识别 → OS 与依赖 → 定位本地二进制/固定 tag 源码构建/下载（minio 与 mc）→ 创建用户与数据目录 → 生成 `/etc/minio/minio.env`（保留已有账号）→ 生成 systemd 服务并启动 → 写 `/etc/minio/cluster.env` → 等待本机健康检查 |
| `minio.service` | systemd 服务单元模板（`User=minio`、`WorkingDirectory` 为数据目录父目录、`EnvironmentFile=/etc/minio/minio.env`、`ExecStart` 含 4 节点端点与端口） |
| `verify.sh` | 集群验证脚本：4 节点 `/minio/health/live` 200、`/minio/health/cluster` 200、`mc admin info` 4 online（本机有 mc 时）、node1 写入 -> node3 读取一致并清理（无 mc 时仅做 HTTP 健康检查） |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh cluster-binary` 转发）：`deploy/status/start/stop/restart/verify/upgrade` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. 准备 **4 台** Linux 机器（CentOS/RHEL/Rocky/Alma/OL、银河麒麟 Kylin V10 或 Ubuntu/Debian），systemd 运行，root 或 sudo 权限；
2. 四台机器之间放通：API `9000/tcp`、Console `9001/tcp`（按需限制来源；节点间必须互通 9000）；
3. 四台机器放置本目录（`install-minio-node.sh`、`minio.service`、`verify.sh` 等）以及离线二进制；
4. 确定四台可达 IP，例如 `192.168.10.31/32/33/34`，准备一致的节点列表（四台必须相同）：
   ```bash
   MINIO_CLUSTER_NODES="minio1=192.168.10.31,minio2=192.168.10.32,minio3=192.168.10.33,minio4=192.168.10.34"
   ```
5. 离线二进制准备（任选其一）：
   - **CI 构建产物（推荐）**：GitHub Actions `.github/workflows/minio-binaries.yml`（手动触发会发布到 Release `minio-RELEASE.2025-10-15T17-29-55Z`）或 CNB `minio-binaries` 流水线的 commit 附件，下载 `minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64.tar.gz` / `...-linux-arm64.tar.gz` 与 `SHA256SUMS`，校验后解压并将 `minio`/`mc` 放到各节点 `/usr/local/src/minio`、`/usr/local/src/mc`；
   - `MINIO_BIN=/path/to/minio` 显式指定；或放到 `/usr/local/src/minio`、脚本同目录 `minio`、`/root/minio`；脚本按 `uname -m` 自动识别 `amd64` / `arm64`，二进制需与节点架构匹配；
   - 可选同时准备 `mc`（`MC_BIN=...` 或 `/usr/local/src/mc`、脚本同目录 `mc`），供 `verify.sh` 做 `mc admin info` 与 S3 读写；
   - 若本机有 Go 1.24.8+ 且无本地二进制，脚本可尝试从固定 tag 源码构建（来源：`RELEASE.2025-10-15T17-29-55Z`，commit `9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a`；按本机架构使用 `GOARCH=amd64` 或 `arm64`）；
   - 官方归档发布页：`https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z`（历史下载页：`https://min.io/download`）。归档前官方下载地址（现已 410，仅作内网镜像参考）：x86_64 `https://dl.min.io/server/minio/release/linux-amd64/archive/minio.RELEASE.2025-10-15T17-29-55Z`、ARM64 `https://dl.min.io/server/minio/release/linux-arm64/archive/minio.RELEASE.2025-10-15T17-29-55Z`；
   - 离线环境建议设置 `MINIO_BUILD_FROM_SOURCE=0`，避免等待/访问网络。
6. **修改默认口令**：默认 `minioadmin` / `ChangeMe_123` 仅占位，生产必须替换为强口令并保证四台一致。

## 4. 四台部署

### 4.1 直接执行安装脚本

在四台机器上分别执行（`MINIO_CLUSTER_NODES` 四台完全一致，脚本按本机 IP 自动识别 `minio1~minio4`）：

```bash
cd minio/04-cluster-binary
sudo MINIO_CLUSTER_NODES="minio1=192.168.10.31,minio2=192.168.10.32,minio3=192.168.10.33,minio4=192.168.10.34" \
     MINIO_ROOT_USER="minioadmin" MINIO_ROOT_PASSWORD="请替换为强口令" \
     bash install-minio-node.sh
```

多网卡或本机 IP 匹配不唯一时，显式指定节点名：

```bash
sudo MINIO_CLUSTER_NODES="..." MINIO_NODE_NAME=minio1 \
     MINIO_ROOT_USER="minioadmin" MINIO_ROOT_PASSWORD="请替换为强口令" \
     bash install-minio-node.sh
```

### 4.2 通过统一入口（等价）

```bash
sudo MINIO_CLUSTER_NODES="minio1=192.168.10.31,minio2=192.168.10.32,minio3=192.168.10.33,minio4=192.168.10.34" \
     MINIO_ROOT_USER="minioadmin" MINIO_ROOT_PASSWORD="请替换为强口令" \
     ./manage.sh cluster-binary deploy
```

安装脚本执行流程：

1. 校验 root、`MINIO_CLUSTER_NODES`（恰好 4 个 `name=IPv4`，名称/IP 不重复）并按本机 IP 匹配节点；
2. 识别操作系统（CentOS/RHEL 系、Kylin V10 yum、Ubuntu/Debian apt）与依赖；
3. 定位/构建/下载 `minio` 与可选 `mc` 二进制，校验可执行与版本；
4. 创建系统用户 `minio`、数据目录 `/var/lib/minio/data`、配置目录 `/etc/minio`；
5. 生成 `/etc/minio/minio.env`（若已存在则保留既有账号，避免重装覆盖口令）；检查是否仍为默认示例密码并告警；
6. 生成 `/etc/systemd/system/minio.service`（写入四节点分布式端点、`--address :9000`、`--console-address :9001`）；
7. 写 `/etc/minio/cluster.env`（节点列表、本机节点名/IP、端口、版本，不含密码）；
8. `daemon-reload`、`enable`、`restart`，等待本机 `http://127.0.0.1:9000/minio/health/live` 返回 200（默认最多 90 秒）；
9. 可选 `WAIT_CLUSTER_TIMEOUT=120` 等待 `/minio/health/cluster` 返回 200。

四台都安装完成后，在**任意一台**（建议安装有 `mc` 的节点）执行验证：

```bash
bash verify.sh
# 或
./manage.sh cluster-binary verify
```

> 说明：四台可顺序执行；首台启动时其余节点尚未启动，本机 `/minio/health/live` 可返回 200，但集群健康端点会等待至其他节点上线后才返回 200，属正常现象。`verify.sh` 会等待 4 节点 `/minio/health/cluster` 返回 200。

## 5. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `MINIO_CLUSTER_NODES` | 无（必填，或复用 `/etc/minio/cluster.env`） | `minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4`，恰好 4 个节点，四台一致 |
| `MINIO_NODE_NAME` | 按本机 IP 自动匹配 | 显式指定本机节点名（多网卡/匹配不唯一时使用） |
| `MINIO_SKIP_IP_CHECK` | `0` | 设为 `1` 跳过"节点 IP 属于本机"校验 |
| `MINIO_BIN` | 空 | 指定本地 `minio` 二进制路径（最高优先级） |
| `MC_BIN` | 空 | 指定本地 `mc` 二进制路径（可选） |
| `MINIO_BIN_SHA256` | 空 | 指定 `minio` 二进制 SHA256 校验值 |
| `MINIO_SRC_TARBALL` / `MC_SRC_TARBALL` | 空 | 指定本地源码压缩包（不走下载） |
| `MINIO_BUILD_FROM_SOURCE` | `1` | 设为 `0` 禁用源码构建（纯离线） |
| `MINIO_GOPROXY` | `https://goproxy.cn,direct` | Go 模块代理 |
| `MINIO_VERSION` | `RELEASE.2025-10-15T17-29-55Z` | MinIO 固定 tag |
| `MC_VERSION` | `RELEASE.2025-08-13T08-35-41Z` | mc 固定 tag |
| `MINIO_ROOT_USER` | `minioadmin` | 四节点必须一致；已有 `/etc/minio/minio.env` 时保留旧值 |
| `MINIO_ROOT_PASSWORD` | `ChangeMe_123` | 至少 8 位，四节点必须一致；**生产必须修改** |
| `MINIO_API_PORT` | `9000` | S3 API 端口（四台一致） |
| `MINIO_CONSOLE_PORT` | `9001` | Console 端口（四台一致） |
| `MINIO_DATA_DIR` | `/var/lib/minio/data` | 数据目录（四台一致，保留已有数据） |
| `MINIO_USER` / `MINIO_GROUP` | `minio` | 系统运行用户/组 |
| `WAIT_TIMEOUT` | `90` | 等待本机 `/minio/health/live` 超时（秒） |
| `WAIT_CLUSTER_TIMEOUT` | `0` | 等待 `/minio/health/cluster` 超时（秒）；`0` 不等待 |

## 6. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/minio` | MinIO 服务端二进制（0755） |
| `/usr/local/bin/mc` | mc 客户端（可选；成功获取时安装） |
| `/etc/minio/` | 配置目录（0750 root:minio，服务用户仅可读） |
| `/etc/minio/minio.env` | 运行环境：`MINIO_ROOT_USER`、`MINIO_ROOT_PASSWORD`、`MINIO_BROWSER=on`（0640 root:minio，含密码需严格权限） |
| `/etc/minio/cluster.env` | 本节点集群元数据：`MINIO_CLUSTER_NODES`、`MINIO_NODE_NAME`、`MINIO_NODE_IP`、`MINIO_VERSION`、`MINIO_API_PORT`、`MINIO_CONSOLE_PORT`（0640 root:minio） |
| `/var/lib/minio/data` | 分布式数据目录（0750 minio:minio） |
| `/etc/systemd/system/minio.service` | systemd 单元（`User=minio`、`WorkingDirectory` 为 `MINIO_DATA_DIR` 的父目录、`EnvironmentFile=/etc/minio/minio.env`、`LimitNOFILE=65536`） |

## 7. 验证与日常运维

验证脚本检查项：

1. 四个节点 `http://IP:9000/minio/health/live` 均返回 200；
2. 轮询 `http://IP1:9000/minio/health/cluster` 返回 200（分布式集群健康，最多等待 `WAIT_TIMEOUT` 秒）；
3. 若本机有 `mc`（`MC_BIN` 或 PATH 中 `mc`）：
   - `mc alias set` 指向 node1 与 node3；
   - `mc admin info --json node1` 中 `"state":"online"` 计数为 4；
   - 通过 node1 创建测试桶并上传对象，通过 node3 读取并比对内容，随后清理测试桶/对象；
4. 若本机无 mc，输出告警并仅通过 HTTP 健康检查（建议至少在一台安装 mc 以完成完整验证）。

统一运维入口（本机节点）：

```bash
./manage.sh cluster-binary status          # systemd 状态 + 本机 live/cluster 健康
./manage.sh cluster-binary start
./manage.sh cluster-binary stop
./manage.sh cluster-binary restart
./manage.sh cluster-binary verify          # 集群级验证
./manage.sh cluster-binary upgrade <tag>   # 打印逐节点滚动升级步骤
```

手动常用命令：

```bash
curl -fsS http://127.0.0.1:9000/minio/health/live && echo OK
curl -fsS http://127.0.0.1:9000/minio/health/cluster && echo CLUSTER_OK

# 使用 mc（示例）
export MC_CONFIG_DIR=/tmp/.mc-minio
mc alias set node1 http://IP1:9000 minioadmin '强口令'
mc admin info node1
mc mb node1/demo && echo hello > /tmp/hello.txt && mc cp /tmp/hello.txt node1/demo/hello.txt
mc cat node3/demo/hello.txt

journalctl -u minio -n 100 --no-pager
```

> 修改过 `/etc/minio/minio.env` 中的账号密码后执行 `verify.sh` 请通过环境变量传入：`MINIO_ROOT_USER=xxx MINIO_ROOT_PASSWORD=yyy bash verify.sh`。

## 8. 安全与注意事项

- **密码**：默认 `minioadmin` / `ChangeMe_123` 仅占位，投产前必须统一修改为强口令，并保持 4 节点一致；`/etc/minio/minio.env` 权限保持 `root:minio 0640`；
- **端口**：`9000` S3 API 仅内网/应用网段，`9001` Console 仅运维网段，**不要暴露公网**；
- **明文传输**：当前为 HTTP 明文，生产请前置 TLS/反向代理（或配置 MinIO TLS 证书）并限制来源；
- **维护风险**：MinIO 社区版已归档且不再接收安全更新，请评估版本与合规风险；分布式模式不要随意增删节点或清空单节点数据目录；
- **数据安全**：升级/重装前备份 `/var/lib/minio/data` 与 `/etc/minio`；四台节点需时间同步（chrony/NTP）；
- **离线环境**：提前准备对应架构 `minio`/`mc` 二进制并设置 `MINIO_BIN_SHA256` 校验，设置 `MINIO_BUILD_FROM_SOURCE=0` 避免访问外网。