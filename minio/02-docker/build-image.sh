#!/usr/bin/env bash
# =============================================================================
# MinIO 源码构建镜像脚本（固定源码 tag -> 本地 Docker 镜像）
#
# 背景：MinIO 社区版自 2025 年起改为 Source-Only 分发（dl.min.io 已 410，
# GitHub minio/minio 已归档，最后版本 RELEASE.2025-10-15T17-29-55Z），
# 官方社区 Docker 镜像不再提供，因此需要在本机从固定 tag 源码构建镜像。
# 官方归档发布页：https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z
# （历史下载页：https://min.io/download ；源码兼容 linux/amd64 与 linux/arm64）
#
# 用法（需要 Docker 与网络；非 root 需当前用户有 docker 权限）：
#   bash build-image.sh
#   SAVE_FILE=minio-image.tar.gz bash build-image.sh     # 构建后自动 docker save（.gz 自动压缩）
#   GO_IMAGE=docker.m.daocloud.io/library/golang:1.24.8-alpine \
#     RUNTIME_IMAGE=docker.m.daocloud.io/library/alpine:3.20 \
#     bash build-image.sh                                # 使用内网/镜像站基础镜像
#
# 离线部署流程：
#   联网机器：bash build-image.sh；docker save minio/minio:<tag> | gzip -1 > minio-image.tar.gz
#   离线机器：docker load -i minio-image.tar.gz
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ------------------------------ 可修改参数 -----------------------------------
MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
MC_VERSION="${MC_VERSION:-RELEASE.2025-08-13T08-35-41Z}"
MINIO_COMMIT="${MINIO_COMMIT:-9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a}"
MINIO_COMMIT_SHORT="${MINIO_COMMIT_SHORT:-9e49d5e7a648}"
MC_COMMIT="${MC_COMMIT:-7394ce0dd2a80935aded936b09fa12cbb3cb8096}"
MC_COMMIT_SHORT="${MC_COMMIT_SHORT:-7394ce0dd2a8}"
MINIO_SRC_URL="${MINIO_SRC_URL:-https://codeload.github.com/minio/minio/tar.gz/refs/tags/${MINIO_VERSION}}"
MC_SRC_URL="${MC_SRC_URL:-https://codeload.github.com/minio/mc/tar.gz/refs/tags/${MC_VERSION}}"
IMAGE_TAG="${IMAGE_TAG:-minio/minio:${MINIO_VERSION}}"
GO_IMAGE="${GO_IMAGE:-golang:1.24.8-alpine}"
RUNTIME_IMAGE="${RUNTIME_IMAGE:-alpine:3.20}"
GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"
SAVE_FILE="${SAVE_FILE:-}"          # 可选：构建完成后 docker save 到该文件，.gz 结尾自动 gzip
# -----------------------------------------------------------------------------

log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

# ------------------------------ 前置检查 -------------------------------------
command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker 与 Compose V2 插件"
docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限（可将当前用户加入 docker 组）"
[ -f "${SCRIPT_DIR}/Dockerfile" ] || die "未找到 ${SCRIPT_DIR}/Dockerfile"

log_info "开始从固定源码 tag 构建 MinIO 镜像（minio + mc）"
log_sub "MinIO 源码 tag：${MINIO_VERSION}"
log_sub "MinIO 源码地址：${MINIO_SRC_URL}"
log_sub "mc    源码 tag：${MC_VERSION}"
log_sub "Go    基础镜像：${GO_IMAGE}"
log_sub "运行时基础镜像：${RUNTIME_IMAGE}"
log_sub "Go    模块代理：${GOPROXY}"
log_sub "目标镜像：${IMAGE_TAG}"

# ------------------------------ 执行构建 -------------------------------------
log_info "docker build 执行中（首次需拉取基础镜像与 Go 模块，耗时数分钟）..."
if ! docker build \
  --build-arg "MINIO_VERSION=${MINIO_VERSION}" \
  --build-arg "MC_VERSION=${MC_VERSION}" \
  --build-arg "MINIO_COMMIT=${MINIO_COMMIT}" \
  --build-arg "MINIO_COMMIT_SHORT=${MINIO_COMMIT_SHORT}" \
  --build-arg "MC_COMMIT=${MC_COMMIT}" \
  --build-arg "MC_COMMIT_SHORT=${MC_COMMIT_SHORT}" \
  --build-arg "MINIO_SRC_URL=${MINIO_SRC_URL}" \
  --build-arg "MC_SRC_URL=${MC_SRC_URL}" \
  --build-arg "GO_IMAGE=${GO_IMAGE}" \
  --build-arg "RUNTIME_IMAGE=${RUNTIME_IMAGE}" \
  --build-arg "GOPROXY=${GOPROXY}" \
  -t "${IMAGE_TAG}" \
  -f "${SCRIPT_DIR}/Dockerfile" \
  "${SCRIPT_DIR}"; then
  die "镜像构建失败：请检查网络（GitHub codeload / Go 模块代理 / 基础镜像仓库）后重试；离线环境请使用有网机器构建并 docker load"
fi

# ------------------------------ 校验与保存 -----------------------------------
docker image inspect "${IMAGE_TAG}" >/dev/null 2>&1 || die "构建完成但未找到镜像 ${IMAGE_TAG}"
log_ok "镜像构建成功：${IMAGE_TAG}"

# 打印镜像内二进制版本（若可运行）
log_sub "镜像内版本：$(docker run --rm --entrypoint /usr/bin/minio "${IMAGE_TAG}" --version 2>/dev/null | head -n 1 || echo '未知')"
log_sub "mc 版本：$(docker run --rm --entrypoint /usr/bin/mc "${IMAGE_TAG}" --version 2>/dev/null | head -n 1 || echo '未知')"

if [ -n "${SAVE_FILE}" ]; then
  log_info "导出镜像到 ${SAVE_FILE} ..."
  case "${SAVE_FILE}" in
    *.gz) docker save "${IMAGE_TAG}" | gzip -1 > "${SAVE_FILE}" ;;
    *)    docker save "${IMAGE_TAG}" -o "${SAVE_FILE}" ;;
  esac
  log_ok "镜像已导出：${SAVE_FILE}"
fi

echo "=============================================================="
echo "[INFO] MinIO 镜像准备完成：${IMAGE_TAG}"
echo "[INFO] 在线启动：cd ${SCRIPT_DIR} && docker compose up -d"
echo "[INFO] 离线导出：docker save ${IMAGE_TAG} | gzip -1 > minio-image.tar.gz"
echo "[INFO] 离线导入：docker load -i minio-image.tar.gz"
echo "=============================================================="
