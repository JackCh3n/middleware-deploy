#!/usr/bin/env bash
# =============================================================================
# MinIO / mc 多架构二进制构建脚本（GitHub Actions / CNB / 本地共用）
#
# 背景：MinIO 社区版已改为 Source-Only 分发（dl.min.io 410、GitHub 已归档），
# 官方不再提供预编译二进制，需自行从固定源码 tag 交叉编译。
#
# 用法：
#   bash scripts/build-minio-binaries.sh
#   ARCHES="amd64" bash scripts/build-minio-binaries.sh
#
# 产物（默认 dist/minio-binaries/）：
#   minio-<MINIO_VERSION>-linux-amd64.tar.gz
#   minio-<MINIO_VERSION>-linux-arm64.tar.gz
#   SHA256SUMS
# 每个压缩包内目录：minio-<MINIO_VERSION>-linux-<arch>/
#   minio                 服务端（CGO_ENABLED=0 静态二进制，兼容 CentOS 7）
#   mc                    客户端
#   LICENSE-minio / LICENSE-mc / BUILD-INFO.txt
#
# 可覆盖环境变量：
#   MINIO_VERSION / MC_VERSION                固定源码 tag
#   MINIO_COMMIT / MINIO_COMMIT_SHORT         ldflags commit
#   MC_COMMIT / MC_COMMIT_SHORT               ldflags commit
#   MINIO_SRC_URL / MC_SRC_URL                源码 tarball 地址
#   MINIO_SRC_TARBALL / MC_SRC_TARBALL        本地源码包（优先于 URL）
#   ARCHES                                    默认 "amd64 arm64"
#   MINIO_GOPROXY                             默认 https://goproxy.cn,direct
#   OUT_DIR                                   默认 dist/minio-binaries
# 要求：Go >= 1.24.8，curl、tar、sha256sum/shasum。
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

MINIO_VERSION="${MINIO_VERSION:-RELEASE.2025-10-15T17-29-55Z}"
MC_VERSION="${MC_VERSION:-RELEASE.2025-08-13T08-35-41Z}"
MINIO_COMMIT="${MINIO_COMMIT:-9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a}"
MC_COMMIT="${MC_COMMIT:-7394ce0dd2a80935aded936b09fa12cbb3cb8096}"
MINIO_COMMIT_SHORT="${MINIO_COMMIT_SHORT:-${MINIO_COMMIT:0:12}}"
MC_COMMIT_SHORT="${MC_COMMIT_SHORT:-${MC_COMMIT:0:12}}"
MINIO_SRC_TARBALL="${MINIO_SRC_TARBALL:-}"
MC_SRC_TARBALL="${MC_SRC_TARBALL:-}"
MINIO_SRC_URL="${MINIO_SRC_URL:-https://codeload.github.com/minio/minio/tar.gz/refs/tags/${MINIO_VERSION}}"
MC_SRC_URL="${MC_SRC_URL:-https://codeload.github.com/minio/mc/tar.gz/refs/tags/${MC_VERSION}}"
ARCHES="${ARCHES:-amd64 arm64}"
MINIO_GOPROXY="${MINIO_GOPROXY:-https://goproxy.cn,direct}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/minio-binaries}"

info() { echo "[INFO] $*"; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}
need_cmd go
need_cmd curl
need_cmd tar
need_cmd mktemp
need_cmd awk
need_cmd sed

go_version_at_least() {  # $1=最低版本（如 1.24.8）
  local req="$1" cur
  cur="$(go env GOVERSION 2>/dev/null | sed 's/^go//')" || return 1
  [ -n "${cur}" ] || return 1
  case "${cur}" in devel*|*devel*) return 1 ;; esac
  [ "$(printf '%s\n%s\n' "${req}" "${cur}" | sort -V | head -n 1)" = "${req}" ]
}
go_version_at_least "1.24.8" || die "需要 Go >= 1.24.8，当前：$(go version 2>/dev/null || echo 未安装)"

# 生成 SHA256 校验文件（兼容 Linux sha256sum 与 macOS shasum）
sha256_line() {  # $1=文件（在 OUT_DIR 内相对路径）
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    die "缺少 sha256sum/shasum，无法生成校验文件"
  fi
}

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

fetch_source() {  # $1=名称 $2=URL $3=本地tarball $4=解压目录 $5=下载临时文件
  local name="$1" url="$2" local_tar="$3" dest="$4" archive="$5"
  mkdir -p "${dest}"
  if [ -n "${local_tar}" ]; then
    [ -f "${local_tar}" ] || die "${name} 本地源码包不存在：${local_tar}"
    info "使用本地 ${name} 源码包：${local_tar}"
    cp "${local_tar}" "${archive}"
  else
    info "下载 ${name} 源码：${url}"
    curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
      -o "${archive}" "${url}" || die "${name} 源码下载失败：${url}（可设置对应 SRC_URL/SRC_TARBALL 覆盖）"
  fi
  tar -xzf "${archive}" -C "${dest}" --strip-components=1 || die "${name} 源码解压失败"
  [ -f "${dest}/go.mod" ] || die "${name} 源码目录缺少 go.mod：${dest}"
}

info "准备源码（MinIO ${MINIO_VERSION} / mc ${MC_VERSION}）..."
fetch_source "MinIO" "${MINIO_SRC_URL}" "${MINIO_SRC_TARBALL}" \
  "${TMP_ROOT}/src-minio" "${TMP_ROOT}/minio-src.tar.gz"
fetch_source "mc" "${MC_SRC_URL}" "${MC_SRC_TARBALL}" \
  "${TMP_ROOT}/src-mc" "${TMP_ROOT}/mc-src.tar.gz"

MINIO_LDFLAGS="-s -w"
MINIO_LDFLAGS+=" -X github.com/minio/minio/cmd.Version=${MINIO_VERSION}"
MINIO_LDFLAGS+=" -X github.com/minio/minio/cmd.ReleaseTag=${MINIO_VERSION}"
MINIO_LDFLAGS+=" -X github.com/minio/minio/cmd.CommitID=${MINIO_COMMIT}"
MINIO_LDFLAGS+=" -X github.com/minio/minio/cmd.ShortCommitID=${MINIO_COMMIT_SHORT}"
MINIO_LDFLAGS+=" -X github.com/minio/minio/cmd.CopyrightYear=2025"

MC_LDFLAGS="-s -w"
MC_LDFLAGS+=" -X github.com/minio/mc/cmd.Version=${MC_VERSION}"
MC_LDFLAGS+=" -X github.com/minio/mc/cmd.ReleaseTag=${MC_VERSION}"
MC_LDFLAGS+=" -X github.com/minio/mc/cmd.CommitID=${MC_COMMIT}"
MC_LDFLAGS+=" -X github.com/minio/mc/cmd.ShortCommitID=${MC_COMMIT_SHORT}"
MC_LDFLAGS+=" -X github.com/minio/mc/cmd.CopyrightYear=2025"

HOST_ARCH="$(uname -m)"
case "${HOST_ARCH}" in
  x86_64|amd64)  HOST_ARCH="amd64" ;;
  aarch64|arm64) HOST_ARCH="arm64" ;;
  *)             HOST_ARCH="" ;;
esac

mkdir -p "${OUT_DIR}"
rm -f "${OUT_DIR}"/minio-"${MINIO_VERSION}"-linux-*.tar.gz "${OUT_DIR}/SHA256SUMS"

BUILT=()
for arch in ${ARCHES}; do
  case "${arch}" in
    amd64|arm64) ;;
    *) die "不支持的架构：${arch}（可选 amd64 arm64）" ;;
  esac

  pkg="minio-${MINIO_VERSION}-linux-${arch}"
  stage_root="${TMP_ROOT}/pkg"
  stage="${stage_root}/${pkg}"
  rm -rf "${stage_root}"
  mkdir -p "${stage}"

  info "构建 MinIO ${MINIO_VERSION}（linux/${arch}）..."
  (
    cd "${TMP_ROOT}/src-minio"
    CGO_ENABLED=0 GOOS=linux GOARCH="${arch}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
      go build -tags kqueue -trimpath -ldflags "${MINIO_LDFLAGS}" -o "${stage}/minio" .
  ) || die "MinIO 构建失败（linux/${arch}）"

  info "构建 mc ${MC_VERSION}（linux/${arch}）..."
  (
    cd "${TMP_ROOT}/src-mc"
    CGO_ENABLED=0 GOOS=linux GOARCH="${arch}" GOTOOLCHAIN=local GOPROXY="${MINIO_GOPROXY}" \
      go build -tags kqueue -trimpath -ldflags "${MC_LDFLAGS}" -o "${stage}/mc" .
  ) || die "mc 构建失败（linux/${arch}）"

  chmod 0755 "${stage}/minio" "${stage}/mc"
  go version -m "${stage}/minio" >/dev/null 2>&1 || die "minio 二进制校验失败（linux/${arch}）"
  go version -m "${stage}/mc" >/dev/null 2>&1 || die "mc 二进制校验失败（linux/${arch}）"

  # 若当前宿主机架构一致，直接运行确认版本输出（交叉编译架构跳过执行）
  if [ "${arch}" = "${HOST_ARCH}" ]; then
    "${stage}/minio" --version >/dev/null 2>&1 || die "minio --version 执行失败（linux/${arch}）"
    "${stage}/mc" --version >/dev/null 2>&1 || die "mc --version 执行失败（linux/${arch}）"
  fi

  [ -f "${TMP_ROOT}/src-minio/LICENSE" ] && cp "${TMP_ROOT}/src-minio/LICENSE" "${stage}/LICENSE-minio"
  [ -f "${TMP_ROOT}/src-mc/LICENSE" ] && cp "${TMP_ROOT}/src-mc/LICENSE" "${stage}/LICENSE-mc"
  cat > "${stage}/BUILD-INFO.txt" <<EOF
MinIO binary build info
=======================
MINIO_VERSION=${MINIO_VERSION}
MINIO_COMMIT=${MINIO_COMMIT}
MC_VERSION=${MC_VERSION}
MC_COMMIT=${MC_COMMIT}
TARGET_OS=linux
TARGET_ARCH=${arch}
CGO_ENABLED=0
GO_VERSION=$(go env GOVERSION 2>/dev/null || true)
MINIO_SRC_URL=${MINIO_SRC_URL}
MC_SRC_URL=${MC_SRC_URL}
BUILD_TIME_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)
EOF

  tar -czf "${OUT_DIR}/${pkg}.tar.gz" -C "${stage_root}" "${pkg}"
  BUILT+=("${pkg}.tar.gz")
  info "已生成：${OUT_DIR}/${pkg}.tar.gz"
done

[ "${#BUILT[@]}" -gt 0 ] || die "未生成任何二进制包（ARCHES=${ARCHES}）"

(
  cd "${OUT_DIR}"
  for f in "${BUILT[@]}"; do
    sha256_line "${f}"
  done | sort -k2 > SHA256SUMS
)

info "构建产物（${OUT_DIR}）："
ls -lh "${OUT_DIR}"/minio-"${MINIO_VERSION}"-linux-*.tar.gz "${OUT_DIR}/SHA256SUMS"
info "SHA256："
cat "${OUT_DIR}/SHA256SUMS"
