#!/usr/bin/env bash
# =============================================================================
# 仓库静态校验脚本（本地、GitHub Actions 与 CNB 共用）
#
# 校验项：
#   1. VERSION 为合法 SemVer，且 CHANGELOG.md 含该版本小节
#   2. 所有 .sh 脚本语法正确（bash -n）且为 LF 换行
#   3. 根 manage.sh 的中间件清单完整（每个中间件有 manage.sh + README.md 且 help 可用）
#   4. 所有 YAML 文件可被解析（环境含 python3 + PyYAML 时）
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

log() { echo "[CI] $*"; }
die() { echo "[CI][ERROR] $*" >&2; exit 1; }

# ------------------------------ 1. 版本与 CHANGELOG ---------------------------
[ -f VERSION ] || die "缺少 VERSION"
VER="$(tr -d ' \r\n' < VERSION)"
printf '%s' "${VER}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "VERSION 不是合法 SemVer：${VER}"
log "VERSION=${VER}"
grep -qE "^## \[${VER}\]" CHANGELOG.md || die "CHANGELOG.md 缺少 [${VER}] 小节"

# ------------------------------ 2. Shell 脚本语法与换行 -----------------------
SH_COUNT=0
while IFS= read -r -d '' f; do
  bash -n "$f" || die "脚本语法错误：$f"
  if LC_ALL=C grep -q $'\r' "$f"; then
    die "脚本包含 CRLF 换行：$f（请先执行 sed -i 's/\\r$//' 文件）"
  fi
  SH_COUNT=$((SH_COUNT + 1))
done < <(find . -path ./.git -prune -o -name '*.sh' -print0)
log "bash -n / LF 检查通过：${SH_COUNT} 个脚本"

# ------------------------------ 3. 运维入口完整性 -----------------------------
bash manage.sh help >/dev/null || die "根 manage.sh help 执行失败"
MW_LIST="$(sed -n 's/^MIDDLEWARES=(\(.*\))$/\1/p' manage.sh | head -n 1)"
[ -n "${MW_LIST}" ] || die "无法从 manage.sh 解析 MIDDLEWARES 清单"
for mw in ${MW_LIST}; do
  [ -f "${mw}/manage.sh" ] || die "缺少 ${mw}/manage.sh"
  [ -f "${mw}/README.md" ] || die "缺少 ${mw}/README.md"
  bash "${mw}/manage.sh" help >/dev/null || die "${mw}/manage.sh help 执行失败"
done
log "中间件入口检查通过：${MW_LIST}"

# ------------------------------ 4. YAML 解析 ----------------------------------
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  python3 - <<'PY'
import glob
import yaml


class _Loader(yaml.SafeLoader):
    """兼容 Compose 扩展标签（如 !override），未知标签按基础类型解析。"""


def _unknown_tag(loader, tag_suffix, node):
    if isinstance(node, yaml.ScalarNode):
        return loader.construct_scalar(node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node)
    if isinstance(node, yaml.MappingNode):
        return loader.construct_mapping(node)
    return None


_Loader.add_multi_constructor('!', _unknown_tag)

files = sorted(
    f for f in glob.glob('**/*.yml', recursive=True) + glob.glob('**/*.yaml', recursive=True)
    if not f.startswith('.git/')
)
for f in files:
    with open(f, encoding='utf-8') as fh:
        list(yaml.load_all(fh, Loader=_Loader))
print(f"[CI] YAML 解析通过：{len(files)} 个文件")
PY
else
  log "跳过 YAML 解析（未安装 python3 + PyYAML）"
fi

log "全部静态校验通过"
