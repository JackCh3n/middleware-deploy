#!/usr/bin/env bash
# =============================================================================
# 发布制品构建脚本（GitHub Actions / CNB / 本地发布共用）
#
# 用法：bash scripts/ci-release.sh <版本号>
# 产物（dist/ 目录）：
#   middleware-deploy-<版本>.tar.gz         # 以当前 HEAD 打出的发布包
#   middleware-deploy-<版本>.tar.gz.sha256  # SHA-256 校验文件
#   RELEASE_NOTES.md                        # 从 CHANGELOG.md 提取的当前版本说明
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

VER="${1:-}"
[ -n "${VER}" ] || { echo "[ERROR] 用法：bash scripts/ci-release.sh <版本号>" >&2; exit 1; }
VER_FILE="$(tr -d ' \r\n' < VERSION)"
[ "${VER}" = "${VER_FILE}" ] || { echo "[ERROR] 参数版本 ${VER} 与 VERSION 文件 ${VER_FILE} 不一致" >&2; exit 1; }

DIST_DIR="${ROOT_DIR}/dist"
BUNDLE="middleware-deploy-${VER}.tar.gz"
mkdir -p "${DIST_DIR}"
rm -f "${DIST_DIR}/${BUNDLE}" "${DIST_DIR}/${BUNDLE}.sha256" "${DIST_DIR}/RELEASE_NOTES.md"

# 1) 源码发布包（git archive 仅打包已跟踪文件，自动带版本前缀目录）
git archive --format=tar.gz --prefix="middleware-deploy-${VER}/" -o "${DIST_DIR}/${BUNDLE}" HEAD

# 2) SHA-256 校验文件（兼容 Linux sha256sum 与 macOS shasum）
(
  cd "${DIST_DIR}"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${BUNDLE}" > "${BUNDLE}.sha256"
  else
    shasum -a 256 "${BUNDLE}" > "${BUNDLE}.sha256"
  fi
)

# 3) 从 CHANGELOG.md 提取当前版本小节作为 Release Notes
awk -v ver="${VER}" '
  index($0, "## [" ver "]") == 1 { printing = 1; print; next }
  printing && /^## \[/ { exit }
  printing { print }
' CHANGELOG.md > "${DIST_DIR}/RELEASE_NOTES.md"
[ -s "${DIST_DIR}/RELEASE_NOTES.md" ] || echo "## [${VER}]" > "${DIST_DIR}/RELEASE_NOTES.md"

echo "[INFO] 发布制品已生成："
ls -lh "${DIST_DIR}/${BUNDLE}" "${DIST_DIR}/${BUNDLE}.sha256" "${DIST_DIR}/RELEASE_NOTES.md"
