# MinIO 4 节点分布式集群（Erasure Coding）

本目录提供可直接执行的 MinIO 分布式集群方案：**单机 4 容器演示形态**（`minio1`~`minio4`，每个容器 1 个独立数据卷 `/data`，共 4 个 drive），以及可落地到生产的**多机 4 节点改法**。默认 4 节点、4 drive，MinIO 自动使用纠删码 **EC:2**（data=2，parity=2）。

> 分发现状（2026-12-24 核实）：MinIO 社区版已改为 Source-Only 分发，`dl.min.io` 返回 `410 Gone`，官方不再提供社区版二进制/Docker 镜像；GitHub `minio/minio` 已归档，最后 tag 为 `RELEASE.2025-10-15T17-29-55Z`。本集群使用的镜像 `minio/minio:RELEASE.2025-10-15T17-29-55Z` 由 `../02-docker/Dockerfile` 从该固定源码 tag 构建（内置 `mc` 客户端）。详见 [`../README.md`](../README.md)。

## 1. 架构

```text
                 ┌──────────────────────── 宿主机 192.168.40.100（单机演示）────────────────────────┐
                 │                                                                                 │
  S3 客户端 ─────┼──▶ 127.0.0.1:9000/9002/9004/9006  (任一节点 API)                               │
  (mc / SDK)     │                                                                                 │
                 │   docker network: minio-cluster-net (bridge，服务名 DNS 互解)                    │
                 │                                                                                 │
                 │   ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐                        │
                 │   │ minio1   │  │ minio2   │  │ minio3   │  │ minio4   │                        │
                 │   │ API 9000 │  │ API 9000 │  │ API 9000 │  │ API 9000 │  (容器内端口)          │
                 │   │ Csl 9001 │  │ Csl 9001 │  │ Csl 9001 │  │ Csl 9001 │                        │
                 │   └────┬─────┘  └────┬─────┘  └────┬─────┘  └────┬─────┘                        │
                 │        │             │             │             │                              │
                 │    minio1-data   minio2-data   minio3-data   minio4-data  (各 1 个独立卷 /data)   │
                 │        └─────────────┴──────┬──────┴─────────────┘                              │
                 │                4 drive 组成 1 个 Erasure Set（EC:2）                              │
                 └─────────────────────────────────────────────────────────────────────────────────┘
```

- 4 个容器执行**完全相同**的 `minio server` 命令，把 4 个 `http://minioN:9000/data` 组成一个分布式 Erasure 集群；MinIO 无中心节点、无种子节点，任一节点均可读写。
- 每个对象被拆分为数据块 + 校验块（默认 2 数据块 + 2 校验块），任意 2 个 drive 即可恢复完整对象，因此具备跨节点故障容忍能力。
- Console（Web 管理界面）在每个节点的 9001 端口提供（宿主机按 9001/9003/9005/9007 映射）。

## 2. 端口与参数规划

| 节点 | 容器名 | 容器内 API | 容器内 Console | 宿主机 API | 宿主机 Console | 数据卷 |
| --- | --- | --- | --- | --- | --- | --- |
| 节点 1 | `minio1` | 9000 | 9001 | **9000** | **9001** | `minio1-data:/data` |
| 节点 2 | `minio2` | 9000 | 9001 | **9002** | **9003** | `minio2-data:/data` |
| 节点 3 | `minio3` | 9000 | 9001 | **9004** | **9005** | `minio3-data:/data` |
| 节点 4 | `minio4` | 9000 | 9001 | **9006** | **9007** | `minio4-data:/data` |

关键参数：

| 参数/变量 | 取值 | 说明 |
| --- | --- | --- |
| 镜像 | `minio/minio:RELEASE.2025-10-15T17-29-55Z` | 固定 tag，本地源码构建；`pull_policy: never` 防止离线环境访问 Docker Hub |
| `MINIO_ROOT_USER` | `minioadmin` | 4 节点必须完全一致；生产请修改 |
| `MINIO_ROOT_PASSWORD` | `ChangeMe_123` | 至少 8 位；4 节点必须一致；部署前必须修改 |
| `--console-address` | `:9001` | **必须显式指定**；不指定时 MinIO 会随机选择 Console 端口，导致端口映射失效 |
| `MINIO_SERVER_URL` | 默认未设置 | 可选。用于对外统一访问地址/presigned URL；生产挂负载均衡时设为 `http://minio.example.com:9000`（必须无路径）。不设置不影响集群启动与 S3 API |
| `MINIO_BROWSER` | 默认 `on` | 是否开启内置 Console；置为 `off` 可关闭 |
| 网络 | `minio-cluster-net`（bridge） | 与 02-docker 的 `minio-net` 隔离；服务名 `minio1`~`minio4` 由 Docker DNS 解析 |
| 健康检查 | `curl -fsS http://127.0.0.1:9000/minio/health/live` | 镜像内置 curl；`interval 15s / timeout 10s / retries 5 / start_period 20s` |

分布式启动命令（4 个节点相同，已按 `RELEASE.2025-10-15T17-29-55Z` 源码核对语法）：

```bash
minio server \
  http://minio1:9000/data \
  http://minio2:9000/data \
  http://minio3:9000/data \
  http://minio4:9000/data \
  --console-address ":9001"
```

> 说明：分布式模式下 `--address` 默认 `:9000`，与端点 URL 中的 `:9000` 一致即可；`MINIO_SERVER_URL` 不是启动必需项；`--console-address` 必须与 API 端口不同，且每个节点都固定为 `:9001`（容器内）。

## 3. 部署（单机演示形态）

前置：本地已有镜像 `minio/minio:RELEASE.2025-10-15T17-29-55Z`。

```bash
# 方式 A：联网机器直接构建（含 mc）
cd minio/02-docker && bash build-image.sh

# 方式 B：离线机器导入（在有网机器构建后执行 docker save）
docker load -i minio-image.tar.gz
docker images | grep minio/minio

# 启动集群（若镜像已就绪，不会联网；若缺失且允许自动构建会尝试构建）
cd minio/03-cluster
vim docker-compose.yml          # 修改 4 个服务的 MINIO_ROOT_PASSWORD（必须）
bash deploy.sh                  # 等价于 compose up -d + 等 healthy + 等 4 节点 online
```

`deploy.sh` 流程：检查镜像（缺失时按 `MINIO_AUTO_BUILD=1` 用 `../02-docker/build-image.sh` 构建，离线可设 `MINIO_AUTO_BUILD=0` 直接报错）→ `docker compose up -d` → 等待 4 容器 `healthy` → `mc admin info --json` 等待 4 节点 `online` → 打印集群状态与端口。

## 4. 验证

```bash
cd minio/03-cluster
bash verify.sh
```

`verify.sh` 使用镜像内置 `mc`（`docker exec minio1 mc ...`，宿主机无需安装 mc），依次验证：

1. 4 个容器均为 `running` 且 healthcheck 为 `healthy`；
2. `mc admin info local` 显示 4 个节点 `online`（JSON 中 `"state": "online"` 计数为 4）；
3. 通过 `minio1` 创建测试桶 `minio-cluster-verify-<pid>` 并上传对象；
4. 通过另一节点 `minio3`（`node3` 别名，`http://minio3:9000`）读取同一对象并比对内容，随后自动清理测试桶/对象。

手动验证（在宿主机执行，使用容器内 mc）：

```bash
# 创建 mc 别名（指向 minio1 的宿主端口 9000）
docker exec -e MC_CONFIG_DIR=/tmp/.mc minio1 mc alias set local http://127.0.0.1:9000 minioadmin ChangeMe_123

# 查看集群节点/磁盘/版本（应显示 4 个节点各 1 drive online，EC:2）
docker exec -e MC_CONFIG_DIR=/tmp/.mc minio1 mc admin info local

# 创建桶、上传、从另一节点端口读取
echo hello-minio > /tmp/hello.txt
docker cp /tmp/hello.txt minio1:/tmp/hello.txt
docker exec -e MC_CONFIG_DIR=/tmp/.mc minio1 mc mb local/demo
docker exec -e MC_CONFIG_DIR=/tmp/.mc minio1 mc cp /tmp/hello.txt local/demo/hello.txt
docker exec -e MC_CONFIG_DIR=/tmp/.mc minio1 mc cat local/demo/hello.txt

# 或者从宿主机直接访问任意节点端口（如 minio3 的 9004）
# 浏览器打开 http://192.168.40.100:9001 或 9003/9005/9007（Console，账号密码同 compose）
```

## 5. 故障演练

> 默认 4 drive、EC:2（data=2, parity=2）：读仲裁 = data=2，写仲裁 = data+1 = 3。
> 因此：**停 1 个节点（3 online）读写均正常；停 2 个节点（2 online）只能读、不能写；停 3 个节点（1 online）不可用**。
> 官方文档“m/2 节点/磁盘在线数据仍安全”对应的是读取可用性；写操作在 4 节点 EC:2 下最多容忍 1 节点故障。

先准备 mc 别名（复用 verify.sh 的配置或按上面手动命令）：

```bash
cd minio/03-cluster

# 0) 记录当前集群状态（4 online）
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc admin info local

# 1) 停掉 1 个节点（也可用 ./manage.sh cluster node-stop minio4）
docker stop minio4
# 等待约 10~20 秒，查看 3 online、1 offline（仍可写）
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc admin info local

# 2) 在 3 节点在线时写入新对象，再从另一节点读取（应成功）
echo "written-with-3-nodes-$(date +%s)" > /tmp/fault1.txt
docker cp /tmp/fault1.txt minio1:/tmp/fault1.txt
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc mb --ignore-existing local/fault-test
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc cp /tmp/fault1.txt local/fault-test/fault1.txt
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc cat local/fault-test/fault1.txt

# 3) 恢复节点（也可用 ./manage.sh cluster node-start minio4）
docker start minio4
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc admin info local   # 回到 4 online
# 可用 mc admin heal 查看/触发自愈（MinIO 会自动修复缺失分片）
# docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc admin heal -r local

# 4) 进一步：停 2 个节点验证“只读”
docker stop minio3 minio4
# 读取之前已写入的 fault1.txt（应成功，EC:2 读仲裁为 2）
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc cat local/fault-test/fault1.txt
# 写入新对象（应失败：Insufficient write quorum / 503）
echo "should-fail" > /tmp/fault2.txt
docker cp /tmp/fault2.txt minio1:/tmp/fault2.txt
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc cp /tmp/fault2.txt local/fault-test/fault2.txt || true

# 5) 恢复并清理演练数据
docker start minio3 minio4
sleep 5
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc admin info local
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio1 mc rb --force local/fault-test || true
```

> 演示形态下 4 个容器同宿主机，宿主机宕机/断电会同时影响全部节点，不具备真正硬件级高可用；生产高可用必须按下一节拆到 4 台机器（或更多节点）。
> 演练后建议执行 `docker exec ... mc admin heal -r local` 或等待后台自愈，再删除测试桶。

## 6. 多机生产部署改法（4 台机器，每台 1 节点）

准备 4 台同构 Linux 主机（示例 `192.168.40.101`~`192.168.40.104`），每台一块（或一组）专用数据盘挂载到 `/data`（建议 XFS，避免 ext4；分布式模式不建议 NFS；目录必须为全新空目录）。

1. **环境准备（4 台相同）**：时间同步（chrony/NTP，节点间时间差 < 15 分钟）、主机名与 `/etc/hosts` 互相解析（或内网 DNS）、放行节点间 `9000`/`9001` TCP、仅内网开放管理口。

```bash
# /etc/hosts 示例（4 台都写入）
192.168.40.101 minio1
192.168.40.102 minio2
192.168.40.103 minio3
192.168.40.104 minio4
```

2. **安装二进制（4 台相同）**：从固定源码 tag 构建静态二进制 `minio`（及可选 `mc`），上传到 `/usr/local/bin/minio`，创建 `minio` 系统用户、`/data/minio` 数据目录并授权。

3. **编写 `/etc/minio/minio.env`（4 台账号密码必须一致）**：

```ini
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=ChangeMe_123
MINIO_BROWSER=on
# 可选：对外统一入口（前面挂 Nginx/HAProxy 负载均衡时设置，无路径）
# MINIO_SERVER_URL=http://minio.example.com:9000
```

4. **systemd 服务（4 台相同）**，`ExecStart` 显式列全 4 个节点与 `/data`（4 个 drive，EC:2）：

```ini
[Unit]
Description=MinIO Distributed Object Storage
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=minio
Group=minio
EnvironmentFile=/etc/minio/minio.env
ExecStart=/usr/local/bin/minio server http://minio1:9000/data http://minio2:9000/data http://minio3:9000/data http://minio4:9000/data --address :9000 --console-address :9001
Restart=always
RestartSec=5
LimitNOFILE=65536
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
```

> 端点必须使用 4 台机器都能解析的地址（主机名或 IP 均可，显式列 4 个 URL 比 `{1...4}` 花括号更不易出错）；`MINIO_SERVER_URL` 仅在需要统一对外地址时设置，不影响分布式启动；`--console-address :9001` 显式固定 Console 端口。若要使用多盘/多节点提高冗余，需保证所有节点 drive 数量一致且总数为支持的 EC 集合大小倍数（本方案 4 节点 x 1 drive = 4）。

5. 4 台全部 `systemctl daemon-reload && systemctl enable --now minio`；等待 4 节点 online 后，在任一台或运维机执行：

```bash
mc alias set prod http://minio1:9000 minioadmin ChangeMe_123
mc admin info prod                 # 4 节点 online、EC:2
mc mb prod/test && mc cp ./file prod/test/ && mc cat prod/test/file
```

6. 应用侧建议前置 Nginx/HAProxy 对 4 个节点 9000 端口做 TCP/HTTP 负载均衡（并配置 `MINIO_SERVER_URL` 为统一域名），客户端需支持路径/虚拟主机风格 S3 访问。

## 7. 运维命令速查

```bash
cd minio
./manage.sh cluster deploy          # 一键部署
./manage.sh cluster status          # 四节点状态 + mc admin info
./manage.sh cluster verify          # 执行 verify.sh
./manage.sh cluster stop / start / restart
./manage.sh cluster node-stop minio4   # 单节点停机（故障演练）
./manage.sh cluster node-start minio4
./manage.sh cluster upgrade <新 tag> -y   # 逐节点滚动升级（可从本地已加载新镜像开始）
./manage.sh cluster help
```

## 8. 注意事项

- **数据目录必须全新**：如果 `/data`（或卷）里已有其他部署的 `format.json`，MinIO 会因 drive 数量/部署不匹配拒绝启动；重置测试环境用 `bash stop-all.sh`（`down -v`）清理卷。
- **不可使用 latest**：镜像 tag 固定为 `RELEASE.2025-10-15T17-29-55Z`；社区版已归档，升级只能切换到其他已构建/已加载的镜像 tag（见根 README 升级章节）。
- **安全**：修改默认 `minioadmin` / `ChangeMe_123`；`9000`/`9001` 仅对内网开放；MinIO 社区版已停止安全更新，AGPLv3 合规与生产风险需自行评估。
- **时间同步**：分布式节点时间差过大会影响签名与一致性，生产必须配置 NTP。
- **离线环境**：本目录所有脚本只依赖 `docker`、`docker compose`（V2）与镜像内置 `mc`/`curl`，可在无外网机器直接执行；镜像用 `docker load -i` 导入。
