#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 3 节点 KRaft 集群验证脚本
#
# 验证内容：
#   1. 三节点容器运行状态与 healthcheck 状态（必须 running + healthy）
#   2. metadata quorum：kafka-metadata-quorum.sh describe --status
#      校验 CurrentVoters=3、LeaderId 非空（KRaft 控制器多数派正常）
#   3. broker 注册：kafka-cluster.sh api-versions
#      校验 kafka1/kafka2/kafka3 三个 broker 均存在且 isFenced=false
#   4. 创建测试 topic（3 分区 / 3 副本）：kafka-topics.sh --describe
#      校验 PartitionCount=3、ReplicationFactor=3、3 个分区 ISR 均为 3
#   5. 跨节点读写：kafka1:29092 produce 3 条消息，kafka3:29092 consume 3 条并核对内容
#   6. 删除测试 topic（trap 在失败时也会尽力清理）
#
# 用法：bash verify.sh
# 退出码：0=全部通过；非 0=存在失败项（输出 [ERROR] 原因）
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
NODES=(kafka1 kafka2 kafka3)
KAFKA_HOME="/opt/kafka"
BOOTSTRAP="kafka1:29092"                     # 容器网络内 INTERNAL 地址
TOPIC=""                                     # 运行时生成 kafka-verify-<时间戳>
TOPIC_CREATED=0
ERR_FILE=""
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
fail()  { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令；避免容器内 Java CLI 因 DNS 等问题长时间卡住
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

cd "$(dirname "$0")"

command -v docker >/dev/null 2>&1 || fail "未找到 docker 命令，请先安装 Docker"
docker info >/dev/null 2>&1 || fail "Docker 服务未运行或当前用户无权限"
docker compose version >/dev/null 2>&1 || fail "未检测到 Docker Compose V2（docker compose 子命令）"

# 清理测试 topic 与临时文件（失败退出时也会执行）
cleanup() {
  if [ "${TOPIC_CREATED}" -eq 1 ] && [ -n "${TOPIC}" ]; then
    echo "[INFO] 清理测试 topic：${TOPIC}" >&2
    run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-topics.sh" \
      --bootstrap-server "${BOOTSTRAP}" --delete --topic "${TOPIC}" >/dev/null 2>&1 || true
  fi
  if [ -n "${ERR_FILE}" ]; then
    rm -f "${ERR_FILE}" || true
  fi
  return 0
}
trap cleanup EXIT

ERR_FILE="$(mktemp)"

quorum_leader_id() {
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*LeaderId:[[:space:]]*\([0-9][0-9]*\).*$/\1/p' | head -n 1
}

quorum_voter_count() {
  local line count
  line="$(printf '%s\n' "$1" | grep -m 1 'CurrentVoters:' || true)"
  # Kafka 4.x 输出形如 [{"id": 1, "endpoints": ["CONTROLLER://kafka1:9093"]}, ...]
  # 必须按 "id" 计数；直接数数字会把主机名 kafka1 与端口 9093 也计入。
  count="$(printf '%s\n' "${line}" | grep -oE '"id"[[:space:]]*:[[:space:]]*[0-9]+' | wc -l | tr -d '[:space:]' || true)"
  printf '%s' "${count:-0}"
}

info "===== 1. 三节点容器状态（running + healthy） ====="
for node in "${NODES[@]}"; do
  running="$(docker inspect -f '{{.State.Running}}' "${node}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "${node}" 2>/dev/null || true)"
  info "${node}: running=${running:-false}, health=${health:-unknown}"
  [ "${running}" = "true" ] || fail "节点 ${node} 容器未运行（排查：docker compose ps -a）"
  [ "${health}" = "healthy" ] || fail "节点 ${node} 未处于 healthy（当前：${health:-unknown}）；排查：docker logs --tail 100 ${node}"
done
ok "三节点容器均 running 且 healthy"

info "===== 2. KRaft metadata quorum 状态（3 voter + LeaderId） ====="
QUORUM_RC=0
QUORUM_OUT="$(run_timeout 25 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-metadata-quorum.sh" \
  --bootstrap-server "${BOOTSTRAP}" describe --status 2>/dev/null)" || QUORUM_RC=$?
[ "${QUORUM_RC}" -eq 0 ] || fail "kafka-metadata-quorum.sh describe --status 执行失败（rc=${QUORUM_RC}）"
printf '%s\n' "${QUORUM_OUT}"
LEADER_ID="$(quorum_leader_id "${QUORUM_OUT}")"
VOTERS="$(quorum_voter_count "${QUORUM_OUT}")"
[ -n "${LEADER_ID}" ] || fail "LeaderId 为空（metadata quorum 尚未选出 leader）"
[ "${VOTERS}" -eq 3 ] || fail "CurrentVoters 数量=${VOTERS}，期望 3"
ok "metadata quorum 正常：LeaderId=${LEADER_ID}，CurrentVoters=${VOTERS}"

info "===== 3. Broker 注册状态（kafka-cluster.sh api-versions，3 broker 且未 fenced） ====="
API_RC=0
API_OUT="$(run_timeout 25 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-cluster.sh" \
  api-versions --bootstrap-server "${BOOTSTRAP}" 2>/dev/null)" || API_RC=$?
[ "${API_RC}" -eq 0 ] || fail "kafka-cluster.sh api-versions 执行失败（rc=${API_RC}）"

# 仅打印 broker 摘要相关行，避免整份 API 版本清单刷屏
printf '%s\n' "${API_OUT}" | grep -E 'kafka[123]|isFenced' | head -n 30 || true

BROKERS_OK=1
for node in "${NODES[@]}"; do
  if ! printf '%s\n' "${API_OUT}" | grep -q "${node}"; then
    BROKERS_OK=0
  fi
done
FENCED_FALSE_COUNT="$(printf '%s\n' "${API_OUT}" | grep -oE 'isFenced"?[[:space:]]*[:=][[:space:]]*false' | wc -l | tr -d '[:space:]' || true)"
if [ "${BROKERS_OK}" -ne 1 ] || [ "${FENCED_FALSE_COUNT}" -ne 3 ]; then
  echo "----- api-versions 原始输出 -----" >&2
  printf '%s\n' "${API_OUT}" >&2
  fail "broker 注册校验失败：需包含 kafka1/kafka2/kafka3 且 3 个 broker isFenced=false（当前 isFenced=false 数量=${FENCED_FALSE_COUNT}）"
fi
ok "3 个 broker 已注册且 isFenced=false（kafka1/kafka2/kafka3）"

info "===== 4. 创建测试 topic（3 分区 / 3 副本）并校验 ISR ====="
TOPIC="kafka-verify-$(date +%Y%m%d%H%M%S)-$$"
info "创建 topic：${TOPIC}"
if ! run_timeout 30 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-topics.sh" \
     --bootstrap-server "${BOOTSTRAP}" --create --topic "${TOPIC}" \
     --partitions 3 --replication-factor 3 >/dev/null; then
  fail "创建测试 topic 失败：${TOPIC}"
fi
TOPIC_CREATED=1

# 校验 topic 描述：PartitionCount=3 / ReplicationFactor=3 / 3 个分区 ISR 均为 3
topic_describe_ok() {
  local desc partitions isr_ok
  desc="$(run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-topics.sh" \
    --bootstrap-server "${BOOTSTRAP}" --describe --topic "${TOPIC}" 2>/dev/null)" || return 1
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
  run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-topics.sh" \
    --bootstrap-server "${BOOTSTRAP}" --describe --topic "${TOPIC}" 2>&1 || true
  fail "topic 元数据校验失败（期望 PartitionCount=3 / ReplicationFactor=3 / 3 个分区 ISR 均为 3）"
fi
printf '%s\n' "${DESC_OUT}"
ok "topic 校验通过：PartitionCount=3 / ReplicationFactor=3 / 3 个分区 ISR 均为 3"

info "===== 5. 跨节点 produce / consume（kafka1:29092 写 3 条 -> kafka3:29092 读 3 条） ====="
MSG_PREFIX="kafka-cluster-verify-$(date +%s)-$$"
info "向 kafka1:29092 produce 3 条消息..."
if ! printf '%s\n' "${MSG_PREFIX}-1" "${MSG_PREFIX}-2" "${MSG_PREFIX}-3" | \
     run_timeout 30 docker exec -i kafka1 "${KAFKA_HOME}/bin/kafka-console-producer.sh" \
       --bootstrap-server "kafka1:29092" --topic "${TOPIC}" >/dev/null 2>&1; then
  fail "produce 失败（kafka1:29092）"
fi
ok "produce 3 条消息完成"

info "从 kafka3:29092 consume 3 条消息..."
CONSUME_RC=0
CONSUME_OUT="$(run_timeout 45 docker exec kafka3 "${KAFKA_HOME}/bin/kafka-console-consumer.sh" \
  --bootstrap-server "kafka3:29092" --topic "${TOPIC}" \
  --from-beginning --max-messages 3 --timeout-ms 20000 2>"${ERR_FILE}")" || CONSUME_RC=$?
CONSUME_OUT="$(printf '%s' "${CONSUME_OUT}" | tr -d '\r')"
CONSUMED_COUNT="$(printf '%s\n' "${CONSUME_OUT}" | grep -c . || true)"

if [ "${CONSUMED_COUNT}" -ne 3 ]; then
  echo "----- consumer stderr -----" >&2
  tail -n 20 "${ERR_FILE}" >&2 || true
  fail "kafka3 消费到 ${CONSUMED_COUNT} 条消息，期望 3（rc=${CONSUME_RC}）"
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
  fail "kafka3 消费内容不一致"
fi
ok "从 kafka3 消费到 3 条消息且内容一致"

info "===== 6. 删除测试 topic ====="
if ! run_timeout 30 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-topics.sh" \
     --bootstrap-server "${BOOTSTRAP}" --delete --topic "${TOPIC}" >/dev/null; then
  fail "删除测试 topic 失败：${TOPIC}"
fi
TOPIC_CREATED=0
info "测试 topic 已删除：${TOPIC}"

info "容器内验证命令示例："
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-metadata-quorum.sh --bootstrap-server ${BOOTSTRAP} describe --status"
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-cluster.sh api-versions --bootstrap-server ${BOOTSTRAP}"
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-topics.sh --bootstrap-server ${BOOTSTRAP} --list"

ok "Kafka 4.4.0 3 节点集群验证全部通过（3 容器 healthy / 3 voter / leader=${LEADER_ID} / 3 broker 未 fenced / 3 分区 3 副本 ISR=3 / kafka1 写 kafka3 读一致）"
