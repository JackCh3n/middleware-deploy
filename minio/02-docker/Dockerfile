# syntax=docker/dockerfile:1
# =============================================================================
# MinIO 社区版源码构建镜像（固定源码 tag，含 minio 服务端与 mc 客户端）
#
# 分发现状（2026-12 核实）：
#   - 官方 dl.min.io 已返回 410 Gone，社区版预编译二进制不再提供；
#   - GitHub minio/minio 已归档（public archive），最后版本 RELEASE.2025-10-15T17-29-55Z；
#   - 官方发行说明要求“自行从源码构建容器”，旧的 Dockerfile.release 依赖 dl.min.io，已不可用。
#   - 因此本 Dockerfile 改为：Go 1.24.8 多阶段构建，直接拉取固定 tag 源码 tarball 编译
#     minio 与 mc，运行时镜像为 alpine:3.20（自带 curl 用于 healthcheck）。
#
# 联网构建（需要拉取基础镜像与 Go 模块）：
#   docker build -t minio/minio:RELEASE.2025-10-15T17-29-55Z \
#     --build-arg GOPROXY=https://goproxy.cn,direct .
#
# 构建参数（可用 --build-arg 覆盖）：
#   GO_IMAGE / RUNTIME_IMAGE  基础镜像（可换成内网镜像仓库地址）
#   GOPROXY                   Go 模块代理，默认 https://goproxy.cn,direct
#   MINIO_VERSION / MC_VERSION 源码 tag
#   MINIO_SRC_URL / MC_SRC_URL 源码 tarball 地址（GitHub codeload，可指向内网镜像）
#   MINIO_COMMIT / MC_COMMIT  写入 --version 的 commit 标识
#
# 离线使用：在联网机器 build 后 docker save，目标机器 docker load 后使用
#   （目标测试机无外网，但 Docker 内已带 minio 与 mc，集群校验无需宿主机 mc）。
# =============================================================================
ARG GO_IMAGE=golang:1.24.8-alpine
ARG RUNTIME_IMAGE=alpine:3.20

FROM ${GO_IMAGE} AS builder

ARG MINIO_VERSION=RELEASE.2025-10-15T17-29-55Z
ARG MC_VERSION=RELEASE.2025-08-13T08-35-41Z
ARG MINIO_COMMIT=9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a
ARG MINIO_COMMIT_SHORT=9e49d5e7a648
ARG MC_COMMIT=7394ce0dd2a80935aded936b09fa12cbb3cb8096
ARG MC_COMMIT_SHORT=7394ce0dd2a8
ARG MINIO_SRC_URL=https://codeload.github.com/minio/minio/tar.gz/refs/tags/RELEASE.2025-10-15T17-29-55Z
ARG MC_SRC_URL=https://codeload.github.com/minio/mc/tar.gz/refs/tags/RELEASE.2025-08-13T08-35-41Z
ARG GOPROXY=https://goproxy.cn,direct

# CGO_ENABLED=0：生成静态二进制，兼容 CentOS 7 老内核
# GOTOOLCHAIN=local：禁止 Go 自动下载工具链（离线/受限网络友好，基础镜像已是 go1.24.8）
ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=local \
    GOPROXY=${GOPROXY} \
    GOPATH=/go

RUN apk add --no-cache ca-certificates curl tar
WORKDIR /build

# 下载并解压固定 tag 源码（GitHub archive 无 .git，构建不依赖 git log）
RUN set -eux; \
    mkdir -p /build/minio /build/mc /build/out; \
    curl -fsSL "${MINIO_SRC_URL}" | tar -xz --strip-components=1 -C /build/minio; \
    curl -fsSL "${MC_SRC_URL}" | tar -xz --strip-components=1 -C /build/mc

# 编译 MinIO 服务端（ldflags 与官方 buildscripts/gen-ldflags.go 保持一致）
RUN set -eux; \
    cd /build/minio; \
    go build -tags kqueue -trimpath \
      -ldflags "-s -w \
        -X github.com/minio/minio/cmd.Version=${MINIO_VERSION} \
        -X github.com/minio/minio/cmd.ReleaseTag=${MINIO_VERSION} \
        -X github.com/minio/minio/cmd.CommitID=${MINIO_COMMIT} \
        -X github.com/minio/minio/cmd.ShortCommitID=${MINIO_COMMIT_SHORT} \
        -X github.com/minio/minio/cmd.CopyrightYear=2025" \
      -o /build/out/minio .

# 编译 mc 客户端（集群 verify 直接 docker exec 使用，不依赖宿主机安装 mc）
RUN set -eux; \
    cd /build/mc; \
    go build -tags kqueue -trimpath \
      -ldflags "-s -w \
        -X github.com/minio/mc/cmd.Version=${MC_VERSION} \
        -X github.com/minio/mc/cmd.ReleaseTag=${MC_VERSION} \
        -X github.com/minio/mc/cmd.CommitID=${MC_COMMIT} \
        -X github.com/minio/mc/cmd.ShortCommitID=${MC_COMMIT_SHORT} \
        -X github.com/minio/mc/cmd.CopyrightYear=2025" \
      -o /build/out/mc .

FROM ${RUNTIME_IMAGE}

ARG MINIO_VERSION=RELEASE.2025-10-15T17-29-55Z

LABEL org.opencontainers.image.title="MinIO Community (source build)" \
      org.opencontainers.image.description="MinIO S3-compatible object storage, built from source tag" \
      org.opencontainers.image.version="${MINIO_VERSION}" \
      org.opencontainers.image.licenses="AGPL-3.0"

# curl 用于容器 healthcheck；ca-certificates 用于 HTTPS 出站（如调用外部 KMS/通知目标）
RUN apk add --no-cache ca-certificates curl

COPY --from=builder /build/out/minio /usr/bin/minio
COPY --from=builder /build/out/mc    /usr/bin/mc
COPY --from=builder /build/minio/LICENSE /licenses/minio/LICENSE
COPY --from=builder /build/mc/LICENSE    /licenses/mc/LICENSE
RUN chmod 0755 /usr/bin/minio /usr/bin/mc

EXPOSE 9000 9001
VOLUME ["/data"]

# ENTRYPOINT 直接为 minio：compose 中 command 会被追加为
#   /usr/bin/minio server /data --console-address ":9001"
# 容器内同时提供 mc（/usr/bin/mc），可供 docker exec 做集群/对象校验
ENTRYPOINT ["/usr/bin/minio"]
CMD ["server", "/data", "--console-address", ":9001"]
