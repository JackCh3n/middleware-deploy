#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 裸机二进制 3 节点 KRaft 集群验证脚本
#
# 验证内容：
#   1. metadata quorum：kafka-metadata-quorum.sh describe --status
#      校验 ClusterId/LeaderId 非空、CurrentVoters 按 "id" 计数=3，且包含三个节点 controller 地址
#   2. broker 注册：kafka-cluster.sh api-versions
#      校验三个节点地址均注册且 isFenced=false 数量=3
#   3. 创建测试 topic（3 分区 / 3 副本）：校验 PartitionCount=3、ReplicationFactor=3、
#      3 个分区 ISR 均为 3
#   4. 跨节点读写：节点 1 生产 3 条消息，节点 3 消费 3 条并核对内容
#   5. 删除测试 topic（trap 失败时也会尽力清理）
#
# 节点来源（按优先级）：
#   1) 环境变量 KAFKA_CLUSTER_NODES="kafka1=IP1,kafka2=IP2,kafka3=IP3"；
#   2) 本机 /etc/kafka/cluster.env（安装脚本生成）；
#   3) 本机 /etc/kafka/server.properties 的 controller.quorum.voters 行。
#
# 用法：bash verify.sh    （在任意已安装 Kafka 的集群节点执行）
# 退出码：0=全部通过；非 0=存在失败项
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
KAFKA_HOME="${KAFKA_HOME:-/opt/kafka}"
KAFKA_BIN="${KAFKA_HOME}/bin"
KAFKA_ENV_FILE="${KAFKA_ENV_FILE:-/etc/kafka/kafka.env}"
CLUSTER_ENV_FILE="${CLUSTER_ENV_FILE:-/etc/kafka/cluster.env}"
CONF_FILE="${CONF_FILE:-/etc/kafka/server.properties}"
CLIENT_PORT="${KAFKA_CLIENT_PORT:-9092}"
CONTROLLER_PORT="${KAFKA_CONTROLLER_PORT:-9093}"
NODE_COUNT_REQUIRED=3
NODES=()
IPS=()
IDS=()
TOPIC=""
TOPIC_CREATED=0
ERR_FILE=""

cleanup() {
  if [ "${TOPIC_CREATED}" -eq 1 ] && [ -n "${TOPIC}" ]; then
    echo "[INFO] 清理测试 topic：${TOPIC}" >&2
    if [ "${#IPS[@]}" -gt 0 ]; then
      run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${IPS[0]}:${CLIENT_PORT}" \
        --delete --topic "${TOPIC}" >/dev/null 2>&1 || true
    fi
  fi
  if [ -n "${ERR_FILE}" ]; then
    rm -f "${ERR_FILE}" || true
  fi
  return 0
}
trap cleanup EXIT

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
fail()  { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do
    [ "${octet}" -le 255 ] || return 1
  done
  return 0
}

load_saved_cluster_env() {
  [ -f "${CLUSTER_ENV_FILE}" ] || return 0
  local key val
  while IFS='=' read -r key val || [ -n "${key:-}" ]; do
    case "${key}" in
      ''|'#'*|' '*|$'\t'*) continue ;;
    esac
    val="${val%$'\r'}"
    val="${val#\'}"; val="${val%\'}"
    val="${val#\"}"; val="${val%\"}"
    case "${key}" in
      KAFKA_CLUSTER_NODES) [ -z "${KAFKA_CLUSTER_NODES:-}" ] && KAFKA_CLUSTER_NODES="${val}" ;;
    esac
  done < "${CLUSTER_ENV_FILE}"
}

# 若使用自动安装的 JDK/系统 Java，恢复 JAVA_HOME 与 PATH
if [ -f "${KAFKA_ENV_FILE}" ]; then
  saved_java="$(sed -n 's/^JAVA_HOME=//p' "${KAFKA_ENV_FILE}" 2>/dev/null | head -n 1 | sed 's/^"//; s/"$//' | tr -d '\r' || true)"
  if [ -n "${saved_java}" ] && [ -x "${saved_java}/bin/java" ]; then
    export JAVA_HOME="${JAVA_HOME:-${saved_java}}"
  fi
fi
if [ -z "${JAVA_HOME:-}" ] && [ -x "/opt/java/temurin-21/bin/java" ]; then
  export JAVA_HOME="/opt/java/temurin-21"
fi
if [ -n "${JAVA_HOME:-}" ] && [ -x "${JAVA_HOME}/bin/java" ]; then
  export PATH="${JAVA_HOME}/bin:${PATH}"
fi

[ -d "${KAFKA_BIN}" ] || fail "未找到 Kafka 安装目录：${KAFKA_BIN}（请先执行 install-kafka-node.sh）"
for bin in kafka-metadata-quorum.sh kafka-cluster.sh kafka-topics.sh kafka-console-producer.sh kafka-console-consumer.sh; do
  [ -x "${KAFKA_BIN}/${bin}" ] || fail "缺少 Kafka 工具：${KAFKA_BIN}/${bin}"
done
ERR_FILE="$(mktemp)"

# ------------------------------ 解析集群节点 ---------------------------------
load_saved_cluster_env
raw=""
if [ -n "${KAFKA_CLUSTER_NODES:-}" ]; then
  raw="${KAFKA_CLUSTER_NODES// /}"
else
  if [ -f "${CONF_FILE}" ]; then
    voters_line="$(sed -n 's/^[[:space:]]*controller\.quorum\.voters[[:space:]]*=[[:space:]]*//p' "${CONF_FILE}" | head -n 1 | tr -d '\r')"
    if [ -n "${voters_line}" ]; then
      IFS=',' read -r -a voter_items <<< "${voters_line}"
      for v in "${voter_items[@]}"; do
        [ -n "${v}" ] || continue
        id="${v%%@*}"
        hostport="${v#*@}"
        ip="${hostport%%:*}"
        raw="${raw:+${raw},}kafka${id}=${ip}"
      done
    fi
  fi
fi
[ -n "${raw}" ] || fail "无法确定集群节点：请设置 KAFKA_CLUSTER_NODES 或确保 ${CLUSTER_ENV_FILE}/${CONF_FILE} 存在"

IFS=',' read -r -a raw_items <<< "${raw}"
[ "${#raw_items[@]}" -eq "${NODE_COUNT_REQUIRED}" ] \
  || fail "集群节点数=${#raw_items[@]}，期望 ${NODE_COUNT_REQUIRED}（格式：kafka1=IP1,kafka2=IP2,kafka3=IP3）"
for item in "${raw_items[@]}"; do
  [ -n "${item}" ] || fail "集群节点列表存在空项：${raw}"
  case "${item}" in
    *=*) ;;
    *) fail "节点格式错误：${item}（应为 name=IP）" ;;
  esac
  name="${item%%=*}"
  ip="${item#*=}"
  printf '%s' "${name}" | grep -Eq '^[A-Za-z0-9_.-]+$' || fail "节点名非法：${name}"
  is_ipv4 "${ip}" || fail "节点 ${name} 的 IP 非法：${ip}"
  id="$(printf '%s' "${name}" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)$/\1/p')"
  [ -n "${id}" ] || fail "节点名需以数字结尾用于 node.id（例如 kafka1），当前：${name}"
  for idx in "${!NODES[@]}"; do
    [ "${NODES[$idx]}" != "${name}" ] || fail "节点名重复：${name}"
    [ "${IPS[$idx]}" != "${ip}" ] || fail "节点 IP 重复：${ip}"
    [ "${IDS[$idx]}" != "${id}" ] || fail "node.id 重复：${id}"
  done
  NODES+=("${name}")
  IPS+=("${ip}")
  IDS+=("${id}")
done

BOOTSTRAP=""
for i in "${!IPS[@]}"; do
  [ -n "${BOOTSTRAP}" ] && BOOTSTRAP+=","
  BOOTSTRAP+="${IPS[$i]}:${CLIENT_PORT}"
done
info "集群节点：${NODES[*]}"
info "Bootstrap：${BOOTSTRAP}"

quorum_leader_id() {
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*LeaderId:[[:space:]]*\([0-9][0-9]*\).*$/\1/p' | head -n 1
}
quorum_cluster_id() {
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*ClusterId:[[:space:]]*\([^[:space:]]*\).*$/\1/p' | head -n 1
}
quorum_voter_count() {
  local line count
  line="$(printf '%s\n' "$1" | grep -m 1 'CurrentVoters:' || true)"
  # Kafka 4.x 输出形如 [{"id": 1, "endpoints": ["CONTROLLER://ip1:9093"]}, ...]
  # 必须按 "id" 计数；直接数数字会把 IP/端口也计入。
  count="$(printf '%s\n' "${line}" | grep -oE '"id"[[:space:]]*:[[:space:]]*[0-9]+' | wc -l | tr -d '[:space:]' || true)"
  printf '%s' "${count:-0}"
}

# ------------------------------ 1. metadata quorum ---------------------------
info "===== 1. KRaft metadata quorum 状态（3 voter + LeaderId） ====="
QUORUM_RC=0
QUORUM_OUT="$(run_timeout 25 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${BOOTSTRAP}" describe --status 2>/dev/null)" || QUORUM_RC=$?
[ "${QUORUM_RC}" -eq 0 ] || fail "kafka-metadata-quorum.sh describe --status 执行失败（rc=${QUORUM_RC}）；请确认三节点已启动且 9092/9093 互通；若三台都执行了首台命令而未传 KAFKA_CLUSTER_ID，各节点会生成不同的 cluster id，请对比三台 /etc/kafka/cluster.id 是否一致（不一致需按 04-cluster-binary/README.md 清空数据后用同一个 KAFKA_CLUSTER_ID 重装）"
printf '%s\n' "${QUORUM_OUT}"
CLUSTER_ID="$(quorum_cluster_id "${QUORUM_OUT}")"
LEADER_ID="$(quorum_leader_id "${QUORUM_OUT}")"
VOTERS="$(quorum_voter_count "${QUORUM_OUT}")"
[ -n "${CLUSTER_ID}" ] || fail "metadata quorum 输出缺少 ClusterId"
[ -n "${LEADER_ID}" ] || fail "LeaderId 为空（metadata quorum 尚未选出 leader，需至少 2/3 节点在线）"
[ "${VOTERS}" -eq "${NODE_COUNT_REQUIRED}" ] || fail "CurrentVoters 数量=${VOTERS}，期望 ${NODE_COUNT_REQUIRED}"
for ip in "${IPS[@]}"; do
  printf '%s\n' "${QUORUM_OUT}" | grep -Fq "${ip}:${CONTROLLER_PORT}" \
    || fail "CurrentVoters 中缺少节点 controller 地址 ${ip}:${CONTROLLER_PORT}（三节点 controller.quorum.voters 必须一致）"
done
ok "metadata quorum 正常：ClusterId=${CLUSTER_ID}，LeaderId=${LEADER_ID}，CurrentVoters=${VOTERS}"

# ------------------------------ 2. broker 注册 -------------------------------
info "===== 2. Broker 注册状态（kafka-cluster.sh api-versions，3 broker 且未 fenced） ====="
API_RC=0
API_OUT="$(run_timeout 25 "${KAFKA_BIN}/kafka-cluster.sh" api-versions --bootstrap-server "${BOOTSTRAP}" 2>/dev/null)" || API_RC=$?
[ "${API_RC}" -eq 0 ] || fail "kafka-cluster.sh api-versions 执行失败（rc=${API_RC}）"

# 仅打印 broker 摘要相关行，避免整份 API 版本清单刷屏
printf '%s\n' "${API_OUT}" | grep -E "(${IPS[0]//./\\.}|${IPS[1]//./\\.}|${IPS[2]//./\\.}|isFenced)" | head -n 30 || true

for ip in "${IPS[@]}"; do
  printf '%s\n' "${API_OUT}" | grep -Fq "${ip}" \
    || fail "broker 注册信息中缺少节点 ${ip}（检查该节点进程与 advertised.listeners）"
done
FENCED_FALSE_COUNT="$(printf '%s\n' "${API_OUT}" | grep -oE 'isFenced"?[[:space:]]*[:=][[:space:]]*false' | wc -l | tr -d '[:space:]' || true)"
if [ "${FENCED_FALSE_COUNT}" -ne "${NODE_COUNT_REQUIRED}" ]; then
  echo "----- api-versions 原始输出 -----" >&2
  printf '%s\n' "${API_OUT}" >&2
  fail "broker 注册校验失败：需包含三个节点地址且 3 个 broker isFenced=false（当前数量=${FENCED_FALSE_COUNT}）"
fi
ok "3 个 broker 已注册且 isFenced=false（${NODES[*]}）"

# ------------------------------ 3. 创建 topic 并校验 ISR ---------------------
info "===== 3. 创建测试 topic（3 分区 / 3 副本）并校验 ISR ====="
TOPIC="kafka-verify-$(date +%Y%m%d%H%M%S)-$$"
info "创建 topic：${TOPIC}"
if ! run_timeout 30 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${BOOTSTRAP}" \
     --create --topic "${TOPIC}" --partitions 3 --replication-factor 3 >/dev/null; then
  fail "创建测试 topic 失败：${TOPIC}"
fi
TOPIC_CREATED=1

topic_describe_ok() {
  local desc partitions isr_ok replica_ok
  desc="$(run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${BOOTSTRAP}" \
    --describe --topic "${TOPIC}" 2>/dev/null)" || return 1
  printf '%s\n' "${desc}" | grep -qE 'PartitionCount:[[:space:]]*3([[:space:]]|$)' || return 1
  printf '%s\n' "${desc}" | grep -qE 'ReplicationFactor:[[:space:]]*3([[:space:]]|$)' || return 1
  partitions="$(printf '%s\n' "${desc}" | grep -cE 'Partition:[[:space:]]*[0-9]+' || true)"
  [ "${partitions}" -eq 3 ] || return 1
  isr_ok="$(printf '%s\n' "${desc}" | awk '
    /Partition:/ {
      for (i = 1; i <= NF; i++) {
        if ($i == "Isr:") {
          n = split($(i + 1), arr, ",")
          if (n == 3) c++
        }
      }
    }
    END { print c + 0 }
  ')"
  [ "${isr_ok}" -eq 3 ] || return 1
  replica_ok="$(printf '%s\n' "${desc}" | awk '
    /Partition:/ {
      for (i = 1; i <= NF; i++) {
        if ($i == "Replicas:") {
          n = split($(i + 1), arr, ",")
          if (n == 3) c++
        }
      }
    }
    END { print c + 0 }
  ')"
  [ "${replica_ok}" -eq 3 ] || return 1
  printf '%s\n' "${desc}"
  return 0
}

DESC_OK=0
DESC_OUT=""
DESC_START="$(date +%s)"
while :; do
  if DESC_OUT="$(topic_describe_ok)"; then
    DESC_OK=1
    break
  fi
  if [ $(( $(date +%s) - DESC_START )) -ge 30 ]; then
    break
  fi
  sleep 2
done

if [ "${DESC_OK}" -ne 1 ]; then
  echo "----- 当前 topic 描述 -----" >&2
  run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${BOOTSTRAP}" \
    --describe --topic "${TOPIC}" 2>&1 || true
  fail "topic 元数据校验失败（期望 PartitionCount=3 / ReplicationFactor=3 / 3 个分区 Replicas=3 且 ISR=3）"
fi
printf '%s\n' "${DESC_OUT}"
ok "topic 校验通过：PartitionCount=3 / ReplicationFactor=3 / 3 个分区 ISR 均为 3"

# ------------------------------ 4. 跨节点读写 ---------------------------------
info "===== 4. 跨节点 produce / consume（${IPS[0]} 写 3 条 -> ${IPS[2]} 读 3 条） ====="
MSG_PREFIX="kafka-cluster-verify-$(date +%s)-$$"
info "向 ${IPS[0]}:${CLIENT_PORT} produce 3 条消息..."
if ! printf '%s\n' "${MSG_PREFIX}-1" "${MSG_PREFIX}-2" "${MSG_PREFIX}-3" | \
     run_timeout 30 "${KAFKA_BIN}/kafka-console-producer.sh" \
       --bootstrap-server "${IPS[0]}:${CLIENT_PORT}" --topic "${TOPIC}" >/dev/null 2>&1; then
  fail "produce 失败（${IPS[0]}:${CLIENT_PORT}）"
fi
ok "produce 3 条消息完成"

info "从 ${IPS[2]}:${CLIENT_PORT} consume 3 条消息..."
CONSUME_RC=0
CONSUME_OUT="$(run_timeout 45 "${KAFKA_BIN}/kafka-console-consumer.sh" \
  --bootstrap-server "${IPS[2]}:${CLIENT_PORT}" --topic "${TOPIC}" \
  --from-beginning --max-messages 3 --timeout-ms 20000 2>"${ERR_FILE}")" || CONSUME_RC=$?
CONSUME_OUT="$(printf '%s' "${CONSUME_OUT}" | tr -d '\r')"
CONSUMED_COUNT="$(printf '%s\n' "${CONSUME_OUT}" | grep -c . || true)"

if [ "${CONSUMED_COUNT}" -ne 3 ]; then
  echo "----- consumer stderr -----" >&2
  tail -n 20 "${ERR_FILE}" >&2 || true
  fail "${IPS[2]} 消费到 ${CONSUMED_COUNT} 条消息，期望 3（rc=${CONSUME_RC}）"
fi

EXPECTED_MSGS="$(printf '%s\n' "${MSG_PREFIX}-1" "${MSG_PREFIX}-2" "${MSG_PREFIX}-3" | sort)"
ACTUAL_MSGS="$(printf '%s\n' "${CONSUME_OUT}" | sort)"
if [ "${EXPECTED_MSGS}" != "${ACTUAL_MSGS}" ]; then
  echo "----- consumer stderr -----" >&2
  tail -n 20 "${ERR_FILE}" >&2 || true
  echo "----- 期望消息 -----" >&2
  printf '%s\n' "${EXPECTED_MSGS}" >&2
  echo "----- 实际消费 -----" >&2
  printf '%s\n' "${ACTUAL_MSGS}" >&2
  fail "${IPS[2]} 消费内容不一致"
fi
ok "从 ${IPS[2]} 消费到 3 条消息且内容一致"

# ------------------------------ 5. 删除测试 topic -----------------------------
info "===== 5. 删除测试 topic ====="
if ! run_timeout 30 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${BOOTSTRAP}" \
     --delete --topic "${TOPIC}" >/dev/null; then
  fail "删除测试 topic 失败：${TOPIC}"
fi
TOPIC_CREATED=0
info "测试 topic 已删除：${TOPIC}"

info "常用验证命令："
echo "  ${KAFKA_BIN}/kafka-metadata-quorum.sh --bootstrap-server ${BOOTSTRAP} describe --status"
echo "  ${KAFKA_BIN}/kafka-cluster.sh api-versions --bootstrap-server ${BOOTSTRAP}"
echo "  ${KAFKA_BIN}/kafka-topics.sh --bootstrap-server ${BOOTSTRAP} --list"

ok "Kafka 裸机二进制 3 节点集群验证全部通过（3 voter / leader=${LEADER_ID} / 3 broker 未 fenced / 3 分区 3 副本 ISR=3 / 跨节点读写一致）"