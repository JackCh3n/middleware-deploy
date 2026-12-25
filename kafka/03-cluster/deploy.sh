#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 3 节点 KRaft 集群一键部署脚本（单机多容器演示形态）
#
# 功能：
#   1. docker compose up -d 拉起 kafka1 / kafka2 / kafka3 三个 combined 节点
#   2. 等待三个容器 healthcheck 均为 healthy（最多 WAIT_TIMEOUT 秒，默认 180）
#   3. 等待集群就绪：metadata quorum 3 个 voters 且有 leader（LeaderId 非空），
#      且 kafka-cluster.sh api-versions 显示 kafka1/kafka2/kafka3 三个 broker 均未 fenced
#   4. 执行 verify.sh 验证 topic 创建/ISR/跨节点读写/删除
#   5. 打印宿主机端口、容器内验证命令与清理方式
#
# 用法：bash deploy.sh
# 离线环境：先 docker load -i kafka-4.4.0.tar 导入镜像，再执行本脚本
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
WAIT_TIMEOUT="${WAIT_TIMEOUT:-180}"          # 单个容器等待 healthy 的最长时间（秒）
CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT:-180}"    # 等待集群收敛（3 broker / 3 voter / leader）的最长时间（秒）
IMAGE="apache/kafka:4.4.0"                   # 与 docker-compose.yml 保持一致
NODES=(kafka1 kafka2 kafka3)                 # 集群三节点
KAFKA_HOME="/opt/kafka"                      # 容器内 Kafka 安装目录
BOOTSTRAP="kafka1:29092"                     # 容器网络内 INTERNAL 监听地址
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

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

# ------------------------------ 前置检查 -------------------------------------
command -v docker >/dev/null 2>&1 || error "未找到 docker 命令，请先安装 Docker"
docker info >/dev/null 2>&1 || error "Docker 服务未运行或当前用户无权限（可将用户加入 docker 组）"
docker compose version >/dev/null 2>&1 || error "未检测到 Docker Compose V2（docker compose 子命令）"
[ -f docker-compose.yml ] || error "未找到 docker-compose.yml"

info "开始部署 Apache Kafka 4.4.0 3 节点 KRaft 集群（单机多容器演示形态）..."

if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
  info "本地未找到镜像 ${IMAGE}，docker compose 将尝试在线拉取；离线环境请先执行 docker load -i kafka-4.4.0.tar"
fi

# ------------------------------ 拉起容器 -------------------------------------
if ! docker compose up -d; then
  error "docker compose up -d 失败。离线环境请先导入镜像（docker load -i kafka-4.4.0.tar）后重试；排查：docker compose ps -a"
fi

# ------------------------------ 等待容器 healthy ------------------------------
container_healthy() {
  local c="$1" running health
  running="$(docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "${c}" 2>/dev/null || true)"
  [ "${running}" = "true" ] && [ "${health}" = "healthy" ]
}

for node in "${NODES[@]}"; do
  info "等待节点 ${node} healthy（最多 ${WAIT_TIMEOUT} 秒）..."
  WAIT_START="$(date +%s)"
  until container_healthy "${node}"; do
    if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_TIMEOUT}" ]; then
      echo "[ERROR] 节点 ${node} 在 ${WAIT_TIMEOUT} 秒内未就绪，最近日志：" >&2
      docker logs --tail 50 "${node}" 2>&1 || true
      error "节点 ${node} 未就绪，请排查：docker compose ps -a && docker logs --tail 100 ${node}"
    fi
    sleep 2
  done
  info "节点 ${node} 已 healthy"
done

# ------------------------------ 等待集群收敛 ---------------------------------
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

# 集群就绪判断：metadata quorum 3 voter + 有 leader，api-versions 中 3 broker 且 isFenced=false
cluster_ready() {
  local out leader voters n fence
  out="$(run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-metadata-quorum.sh" \
           --bootstrap-server "${BOOTSTRAP}" describe --status 2>/dev/null)" || return 1
  leader="$(quorum_leader_id "${out}")"
  [ -n "${leader}" ] || return 1
  voters="$(quorum_voter_count "${out}")"
  [ "${voters}" -eq 3 ] || return 1

  out="$(run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-cluster.sh" \
           api-versions --bootstrap-server "${BOOTSTRAP}" 2>/dev/null)" || return 1
  for n in "${NODES[@]}"; do
    printf '%s\n' "${out}" | grep -q "${n}" || return 1
  done
  fence="$(printf '%s\n' "${out}" | grep -oE 'isFenced"?[[:space:]]*[:=][[:space:]]*false' | wc -l | tr -d '[:space:]' || true)"
  [ "${fence}" -eq 3 ] || return 1
  return 0
}

info "等待集群就绪（3 个 broker 注册 / 3 个 voter / 有 leader，最多 ${CLUSTER_TIMEOUT} 秒）..."
CLUSTER_START="$(date +%s)"
while :; do
  if cluster_ready; then
    break
  fi
  if [ $(( $(date +%s) - CLUSTER_START )) -ge "${CLUSTER_TIMEOUT}" ]; then
    echo "[ERROR] 集群在 ${CLUSTER_TIMEOUT} 秒内未就绪，当前状态：" >&2
    run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-metadata-quorum.sh" \
      --bootstrap-server "${BOOTSTRAP}" describe --status 2>&1 || true
    run_timeout 20 docker exec kafka1 "${KAFKA_HOME}/bin/kafka-cluster.sh" \
      api-versions --bootstrap-server "${BOOTSTRAP}" 2>&1 | head -n 60 || true
    error "集群未能健康收敛，请检查日志：docker compose logs --tail 100"
  fi
  sleep 3
done
info "集群三节点已就绪：3 个 broker、3 个 voter、leader 已选出"

# ------------------------------ 调用 verify.sh -------------------------------
info "执行 verify.sh 验证 metadata quorum、broker 注册、3 分区 3 副本 topic 与跨节点读写..."
if ! bash verify.sh; then
  error "verify.sh 校验未通过，详情见上方输出"
fi

# ------------------------------ 部署结果汇总 ---------------------------------
echo "=============================================================="
info "Apache Kafka 4.4.0 3 节点 KRaft 集群部署完成！"
info "宿主机客户端入口：kafka1=127.0.0.1:9092  kafka2=127.0.0.1:9094  kafka3=127.0.0.1:9096"
info "  （advertise 默认 127.0.0.1；远程访问请设置 KAFKA_EXTERNAL_HOST=<宿主机IP> 后重建）"
info "容器内地址：      INTERNAL kafka1/kafka2/kafka3:29092；CONTROLLER 9093（不映射宿主机）"
info "容器网络：        kafka-cluster-net；数据卷：kafka1-data / kafka2-data / kafka3-data"
info "容器内验证命令："
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-metadata-quorum.sh --bootstrap-server ${BOOTSTRAP} describe --status"
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-cluster.sh api-versions --bootstrap-server ${BOOTSTRAP}"
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-topics.sh --bootstrap-server ${BOOTSTRAP} --list"
echo "  docker exec kafka1 ${KAFKA_HOME}/bin/kafka-topics.sh --bootstrap-server ${BOOTSTRAP} --describe --topic <topic>"
info "下一步：bash verify.sh 复验；故障演练见 README.md；清理环境：bash stop-all.sh"
if [ -x "../manage.sh" ]; then
  info "也可使用统一入口：./manage.sh cluster status | verify | node-stop kafka3 | node-start kafka3 | stop | upgrade <版本>"
fi
ok "部署完成"
echo "=============================================================="
