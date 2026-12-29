# MinIO Docker 单机形态（02-docker）

本目录用 Compose V2 部署单节点 MinIO（S3 API `9000`，Console `9001`），数据持久化到命名卷 `minio-data`。

## 1. 镜像来源（重要）

截至 2026-12-24 核实：MinIO 社区版已改为 **Source-Only 分发**，`dl.min.io` 返回 `410 Gone`，官方不再提供社区版预编译二进制/Docker 镜像；GitHub `minio/minio` 已归档（最后 tag `RELEASE.2025-10-15T17-29-55Z`，commit `9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a`）。官方归档发布页：`https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z`（历史下载页：`https://min.io/download`）；源码与 CPU 架构无关，可使用 `docker buildx build --platform linux/amd64` 或 `linux/arm64` 构建对应架构镜像。

因此本目录的 `docker-compose.yml` 使用固定镜像 tag `minio/minio:RELEASE.2025-10-15T17-29-55Z`，镜像由同目录 `Dockerfile` **从固定源码 tag 构建**（同时编译 `mc` 客户端，运行时自带 `curl` 用于 healthcheck）：

- `02-docker/Dockerfile`：`golang:1.24.8-alpine` 编译 MinIO 源码 tag 与 `mc` 源码 tag `RELEASE.2025-08-13T08-35-41Z`，运行时 `alpine:3.20`。
- `02-docker/build-image.sh`：封装 `docker build`，支持换基础镜像/Go 代理/内网源码镜像与 `SAVE_FILE` 导出。

> 源码构建时 MinIO 依赖 `github.com/minio/console@v1.7.7-0.20250905210349-2017f33b26e1`（其 GitHub 仓库已 404，但 Go 模块代理仍缓存有该版本，构建时会拉取并校验 `go.sum`）。Java/Go 模块代理不可达时需换 `GOPROXY` 或使用内网镜像。
>
> 裸机二进制（`minio`/`mc`）不需要本机编译：GitHub Actions `.github/workflows/minio-binaries.yml` 与 CNB `minio-binaries` 流水线会自动构建 linux-amd64/linux-arm64 压缩包，下载方法见 [`../01-standalone/README.md`](../01-standalone/README.md)「CI 构建二进制」。Docker 镜像仍建议使用本目录 Dockerfile 多阶段构建（或由本仓库 CI 的制品/离线包分发）。

## 2. 联网机器构建

```bash
cd minio/02-docker
bash build-image.sh
# 直接导出离线包（约 60~90MB，视压缩率）：
SAVE_FILE=minio-image.tar.gz bash build-image.sh
```

国内网络可覆盖基础镜像与代理，例如：

```bash
GO_IMAGE=docker.m.daocloud.io/library/golang:1.24.8-alpine \
RUNTIME_IMAGE=docker.m.daocloud.io/library/alpine:3.20 \
GOPROXY=https://goproxy.cn,direct \
bash build-image.sh
```

也可以直接使用 Compose 构建（会按 `docker-compose.yml` 的 `build.args` 执行）：

```bash
docker compose build
```

## 3. 离线机器导入并启动（192.168.40.100 等无外网环境）

在有网机器执行：

```bash
docker save minio/minio:RELEASE.2025-10-15T17-29-55Z | gzip -1 > minio-image.tar.gz
```

拷贝到目标机后：

```bash
docker load -i minio-image.tar.gz
docker images | grep 'minio/minio'     # 应存在 RELEASE.2025-10-15T17-29-55Z
# 先修改 docker-compose.yml 中 MINIO_ROOT_PASSWORD（示例 ChangeMe_123 必须改，至少 8 位）
docker compose up -d
```

说明：`docker-compose.yml` 设置了 `pull_policy: never`，不会访问 Docker Hub；镜像已 `docker load` 时直接本地启动。若镜像缺失，`docker compose up -d` 会尝试本地 build（需要网络）。

## 4. 验证

```bash
docker compose ps                                     # 状态应为 healthy
curl -fsS http://127.0.0.1:9000/minio/health/live -o /dev/null && echo live-ok
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9001/   # Console 页面返回 200

# 使用镜像内 mc 验证 S3 API（账号密码与 compose 保持一致）
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio \
  mc alias set local http://127.0.0.1:9000 minioadmin ChangeMe_123
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio mc admin info local
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio mc mb local/verify-bucket
docker exec -e MC_CONFIG_DIR=/tmp/.mc-verify minio mc ls local
```

浏览器访问 `http://<宿主机IP>:9001`，账号 `minioadmin` / compose 中设置的密码。

## 5. 常用运维

```bash
./manage.sh docker deploy      # 检查/构建镜像 -> compose up -d -> 等待 healthy
./manage.sh docker status      # 容器状态 + 版本 + 健康探针
./manage.sh docker verify      # health + 镜像内 mc 管理/对象读写校验
./manage.sh docker upgrade RELEASE.2025-10-15T17-29-55Z -y   # 换 tag 重建（新 tag 需本地镜像或可构建）
./manage.sh docker stop        # compose stop（保留容器与数据卷）
./manage.sh docker start
```

> 警告：MinIO 社区版已归档、不再接收安全更新；最后的 `RELEASE.2025-10-15T17-29-55Z` 修复了 CVE GHSA-jjjj-jwhf-8rgr。生产使用请隔离内网访问、修改默认口令、按 AGPLv3 评估合规义务，并关注商业版 AIStor 或自维护 fork 的后续安全补丁。
