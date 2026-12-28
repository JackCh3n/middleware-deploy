#!/usr/bin/env bash
# =============================================================================
# MinIO 裸机二进制 4 节点分布式集群验证脚本
#
# 验证内容：
#   1. 四个节点 HTTP 9000 的 /minio/health/live 均返回 200
#   2. 分布式集群健康端点 /minio/health/cluster 返回 200
#   3. 若本机安装 mc：mc admin info 显示 4 个节点 online，
#      并通过 node1 创建测试桶/上传对象、从 node3 读取并校验内容后清理
#
# 用法（四台节点都安装完成后在任意一台执行）：
#   bash verify.sh
# 环境变量：
#   MINIO_CLUSTER_NODES="minio1=IP1,minio2=IP2,minio3=IP3,minio4=IP4"
#   MINIO_ROOT_USER / MINIO_ROOT_PASSWORD
#   WAIT_TIMEOUT=120  等待集群健康超时（秒）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_ENV_FILE="/etc/minio/cluster.env"
ENV_FILE="/etc/minio/minio.env"
SAVED_NODES="${MINIO_CLUSTER_NODES:-}"

env_val() {  # $1=file $2=key
  grep -E "^$2=" "$1" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

if [ -f "${CLUSTER_ENV_FILE}" ]; then
  # shellcheck disable=SC1090
  . "${CLUSTER_ENV_FILE}"
fi
[ -n "${SAVED_NODES}" ] && MINIO_CLUSTER_NODES="${SAVED_NODES}"
MINIO_CLUSTER_NODES="${MINIO_CLUSTER_NODES:-}"
MINIO_API_PORT="${MINIO_API_PORT:-9000}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-$(env_val "${ENV_FILE}" MINIO_ROOT_USER)}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-$(env_val "${ENV_FILE}" MINIO_ROOT_PASSWORD)}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-ChangeMe_123}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
MC_BIN="${MC_BIN:-}"
if [ -z "${MC_BIN}" ] && command -v mc >/dev/null 2>&1; then MC_BIN="$(command -v mc)"; fi

info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
}

[ -n "${MINIO_CLUSTER_NODES}" ] || fail "未获取到 MINIO_CLUSTER_NODES；请设置环境变量或确认 ${CLUSTER_ENV_FILE} 存在"
command -v curl >/dev/null 2>&1 || fail "未找到 curl，请先安装 curl"
IFS=',' read -r -a RAW_ITEMS <<< "${MINIO_CLUSTER_NODES// /}"
[ "${#RAW_ITEMS[@]}" -eq 4 ] || fail "MINIO_CLUSTER_NODES 需包含恰好 4 个节点：${MINIO_CLUSTER_NODES}"
NODE_NAMES=(); NODE_IPS=()
for item in "${RAW_ITEMS[@]}"; do
  [ -n "${item}" ] || fail "MINIO_CLUSTER_NODES 存在空节点"
  name="${item%%=*}"; ip="${item#*=}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  NODE_NAMES+=("${name}"); NODE_IPS+=("${ip}")
done

MC_CONFIG_DIR_TMP=""
VERIFY_BUCKET=""
cleanup() {
  if [ -n "${MC_BIN}" ] && [ -n "${MC_CONFIG_DIR_TMP}" ] && [ -d "${MC_CONFIG_DIR_TMP}" ]; then
    if [ -n "${VERIFY_BUCKET}" ]; then
      MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" rm "node1/${VERIFY_BUCKET}/object.txt" >/dev/null 2>&1 || true
      MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" rb --force "node1/${VERIFY_BUCKET}" >/dev/null 2>&1 || true
    fi
    rm -rf "${MC_CONFIG_DIR_TMP}" || true
  fi
  return 0
}
trap cleanup EXIT

info "1/4 检查四个节点 /minio/health/live"
for i in 0 1 2 3; do
  name="${NODE_NAMES[$i]}"; ip="${NODE_IPS[$i]}"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${MINIO_API_PORT}/minio/health/live" 2>/dev/null || true)"
  [ "${code}" = "200" ] || fail "节点 ${name}（${ip}:${MINIO_API_PORT}）未存活（HTTP ${code:-失败}）"
  info "${name}（${ip}:${MINIO_API_PORT}）live OK"
done
ok "四节点进程均存活"

info "2/4 等待分布式集群健康（/minio/health/cluster 返回 200，最多 ${WAIT_TIMEOUT} 秒）"
CLUSTER_OK=0; START_TS="$(date +%s)"
while :; do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${NODE_IPS[0]}:${MINIO_API_PORT}/minio/health/cluster" 2>/dev/null || true)"
  if [ "${code}" = "200" ]; then CLUSTER_OK=1; break; fi
  [ $(( $(date +%s) - START_TS )) -ge "${WAIT_TIMEOUT}" ] && break
  sleep 2
done
if [ "${CLUSTER_OK}" -ne 1 ]; then
  for i in 0 1 2 3; do
    warn "节点 ${NODE_NAMES[$i]} 集群健康 HTTP=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${NODE_IPS[$i]}:${MINIO_API_PORT}/minio/health/cluster" 2>/dev/null || true)"
  done
  fail "分布式集群在 ${WAIT_TIMEOUT} 秒内未就绪，请检查四台节点时间同步、端口 9000 互通与数据目录"
fi
ok "分布式集群健康端点返回 200"

info "3/4 检查 mc 客户端"
if [ -z "${MC_BIN}" ] || [ ! -x "${MC_BIN}" ]; then
  warn "本机未安装 mc（可设置 MC_BIN=/usr/local/bin/mc 或先安装/构建 mc），跳过 mc admin info 与 S3 读写校验"
  ok "MinIO 4 节点集群基础健康检查通过"
  exit 0
fi
"${MC_BIN}" --version >/dev/null 2>&1 || fail "mc 不可执行：${MC_BIN}"
MC_CONFIG_DIR_TMP="$(mktemp -d)"
MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" alias set node1 "http://${NODE_IPS[0]}:${MINIO_API_PORT}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || fail "mc alias set node1 失败（请检查账号密码）"
MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" alias set node3 "http://${NODE_IPS[2]}:${MINIO_API_PORT}" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null \
  || fail "mc alias set node3 失败"
echo "----- mc admin info node1 -----"
MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" admin info node1 || fail "mc admin info 执行失败"
INFO_JSON="$(MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" admin info --json node1 2>/dev/null || true)"
ONLINE_COUNT="$(printf '%s' "${INFO_JSON}" | grep -oE '"state":[[:space:]]*"online"' | wc -l | tr -d '[:space:]')"
[ "${ONLINE_COUNT}" = "4" ] || fail "mc admin info 显示 online 节点数=${ONLINE_COUNT:-0}，期望 4"
ok "mc admin info 显示 4 个节点 online"

info "4/4 跨节点对象读写校验（node1 写 -> node3 读）"
VERIFY_BUCKET="minio-cluster-verify-$$"
VERIFY_DATA="minio-cluster-verify-$(date +%s)-$$"
VERIFY_FILE="$(mktemp)"
printf '%s\n' "${VERIFY_DATA}" > "${VERIFY_FILE}"
MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" mb "node1/${VERIFY_BUCKET}" >/dev/null || { rm -f "${VERIFY_FILE}"; fail "创建测试桶失败"; }
MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" cp "${VERIFY_FILE}" "node1/${VERIFY_BUCKET}/object.txt" >/dev/null || { rm -f "${VERIFY_FILE}"; fail "上传测试对象失败"; }
READ_OUT="$(MC_CONFIG_DIR="${MC_CONFIG_DIR_TMP}" "${MC_BIN}" cat "node3/${VERIFY_BUCKET}/object.txt" 2>/dev/null || true)"
rm -f "${VERIFY_FILE}"
[ "${READ_OUT}" = "${VERIFY_DATA}" ] || fail "跨节点读取内容不一致：期望 ${VERIFY_DATA}，实际 ${READ_OUT:-空}"
ok "跨节点读写一致（node1 写 -> node3 读）"

info "MinIO 裸机二进制 4 节点分布式集群验证通过（4 节点 live / 集群健康 / 4 online / 跨节点读写一致）"
