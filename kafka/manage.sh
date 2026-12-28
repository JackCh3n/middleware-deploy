#!/usr/bin/env bash
# =============================================================================
# Apache Kafka 4.4.0 一键运维脚本 manage.sh —— 四种部署形态统一运维入口
#
# 形态：
#   single          裸机单机（01-standalone，systemd 服务 kafka，/opt/kafka + /etc/kafka）
#   docker          Docker 单机（02-docker，容器名 kafka，宿主机 9092）
#   cluster         3 节点 KRaft 集群（03-cluster，Docker Compose，kafka1/kafka2/kafka3）
#   cluster-binary  3 节点 KRaft 集群（04-cluster-binary，裸机二进制 + systemd，每台 1 节点）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   全局参数 -y：跳过交互确认（破坏性动作 upgrade 默认要求输入 yes）
#
# 版本：Apache Kafka 4.4.0（KRaft 模式，无 ZooKeeper；Docker 镜像 apache/kafka:4.4.0）
# 注意：Kafka 4.4 的 kafka-broker-api-versions.sh 已废弃，统一使用 kafka-cluster.sh /
#       kafka-metadata-quorum.sh 等新工具。
# =============================================================================
set -euo pipefail

# ------------------------------ 路径与常量 -----------------------------------
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SINGLE_DIR="${ROOT_DIR}/01-standalone"
DOCKER_DIR="${ROOT_DIR}/02-docker"
CLUSTER_DIR="${ROOT_DIR}/03-cluster"
CLUSTER_BINARY_DIR="${ROOT_DIR}/04-cluster-binary"
DOCKER_COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"
CLUSTER_COMPOSE_FILE="${CLUSTER_DIR}/docker-compose.yml"
BINARY_CLUSTER_ENV="${BINARY_CLUSTER_ENV:-/etc/kafka/cluster.env}"  # 裸机二进制集群节点元数据
BINARY_CLIENT_PORT="${KAFKA_CLIENT_PORT:-9092}"
BINARY_CONTROLLER_PORT="${KAFKA_CONTROLLER_PORT:-9093}"
BINARY_SERVICE_WAIT_TIMEOUT="${BINARY_SERVICE_WAIT_TIMEOUT:-90}"

CLUSTER_NODES=(kafka1 kafka2 kafka3)
NODE_WAIT_TIMEOUT="${NODE_WAIT_TIMEOUT:-180}"       # 单节点等待 healthy 超时（秒）
CLUSTER_WAIT_TIMEOUT="${CLUSTER_WAIT_TIMEOUT:-180}" # 等待集群收敛超时（秒）
KAFKA_HOME="/opt/kafka"                             # 裸机安装目录（容器内同路径）
KAFKA_BIN="${KAFKA_HOME}/bin"
KAFKA_ENV_FILE="/etc/kafka/kafka.env"
SINGLE_BOOTSTRAP="127.0.0.1:9092"                   # 裸机/Docker 单机客户端地址
CLUSTER_BOOTSTRAP="kafka1:29092"                    # 集群容器内 INTERNAL 地址
VERIFY_TOPIC=""                                     # verify 测试 topic（trap 清理）
VERIFY_FORM=""
# -----------------------------------------------------------------------------

# ------------------------------ 日志与通用工具 --------------------------------
log_info() { echo "[INFO] ==> $*"; }
log_sub()  { echo "[INFO]     $*"; }
log_ok()   { echo "[OK] $*"; }
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：./manage.sh <形态> <动作> [参数] [-y]

形态：
  single          裸机单机（01-standalone，systemd 服务 kafka，/opt/kafka + /etc/kafka）
  docker          Docker 单机（02-docker，容器名 kafka，宿主机 9092）
  cluster         3 节点 KRaft 集群（03-cluster，Docker Compose，kafka1/kafka2/kafka3）
  cluster-binary  3 节点 KRaft 集群（04-cluster-binary，裸机二进制 + systemd，每台 1 节点）

动作矩阵：
  四形态通用：
    deploy                  部署（single=执行 install-kafka.sh，需 root；
                            docker=compose up -d 并等待 healthy；
                            cluster=执行 deploy.sh 一键组网 + 校验；
                            cluster-binary=执行 04-cluster-binary/install-kafka-node.sh 部署本机节点，
                            需提前设置 KAFKA_CLUSTER_NODES，三台都部署后执行 verify）
    status                  查看状态（single=systemctl+版本+metadata quorum+topics；
                            docker=compose ps+容器健康+版本+metadata quorum；
                            cluster=三节点状态+metadata quorum+3 broker 注册；
                            cluster-binary=本机 systemd+版本+metadata quorum+broker 注册+topics）
    start | stop | restart  服务启停（single/cluster-binary=systemctl；
                            docker/cluster=docker compose；cluster-binary 仅操作本机节点）
    verify                  验证（single=systemd + metadata quorum + topic 读写；
                            docker=容器 healthy + metadata quorum + topic 读写；
                            cluster=执行 03-cluster/verify.sh；
                            cluster-binary=执行 04-cluster-binary/verify.sh）
  仅 cluster（Docker 三容器）：
    node-stop <节点>        单节点停机（故障演练，节点取值 kafka1|kafka2|kafka3）
    node-start <节点>       单节点恢复并等待 healthy + 集群恢复 3 broker/leader
  升级：
    upgrade <版本> [-y]     single/cluster-binary=打印手动升级步骤（不自动执行）；
                            docker=替换镜像 tag + 重建容器 + 等待 healthy；
                            cluster=逐节点滚动重建 kafka1 -> kafka2 -> kafka3

参数：
  <版本>     形如 4.4.0 或 v4.4.0（规范化为无 v，Docker 形态对应镜像 apache/kafka:4.4.0；需本地已有镜像）
  -y         全局参数，位置不限；跳过交互确认

示例：
  ./manage.sh single deploy                 # 裸机一键安装（需 root）
  ./manage.sh docker deploy                 # Docker 单机启动
  ./manage.sh docker verify                 # 容器 healthy + metadata quorum + topic 读写
  ./manage.sh cluster deploy                # 一键拉起 Docker 3 节点集群 + 校验
  ./manage.sh cluster verify                # 3 broker / 3 voter / ISR=3 / 跨节点读写
  ./manage.sh cluster node-stop kafka3      # Docker 集群故障演练：停单节点
  ./manage.sh cluster node-start kafka3
  ./manage.sh cluster upgrade 4.5.0 -y      # Docker 三节点滚动升级（需先 docker load 新镜像）
  ./manage.sh docker upgrade v4.5.0         # Docker 单机换镜像升级（需确认或 -y）
  # 裸机二进制 3 节点集群（三台分别执行；第 1 台生成 cluster id，后两台必须传入同一个）：
  # 第 1 台：
  sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
       ./manage.sh cluster-binary deploy
  # 第 2/3 台（<cluster-id> 取第 1 台 /etc/kafka/cluster.id）：
  sudo KAFKA_CLUSTER_NODES="kafka1=192.168.10.11,kafka2=192.168.10.12,kafka3=192.168.10.13" \
       KAFKA_CLUSTER_ID="<cluster-id>" ./manage.sh cluster-binary deploy
  ./manage.sh cluster-binary verify         # 3 voter / 3 broker / 3 分区 3 副本 ISR=3 / 跨节点读写
  ./manage.sh cluster-binary status         # 本机 systemd + 集群 metadata quorum/broker 状态
  ./manage.sh cluster-binary restart        # 重启本机 kafka 节点
  ./manage.sh help                          # 查看本用法
EOF
}

confirm_danger() {
  local prompt="$1" reply=""
  if [ "${ASSUME_YES}" -eq 1 ]; then
    echo "[INFO] 已指定 -y 跳过确认：${prompt}"
    return 0
  fi
  read -r -p "[确认] ${prompt}（输入 yes 继续）：" reply || true
  [ "${reply}" = "yes" ] && return 0
  die "未输入 yes，已取消操作"
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "本操作需要 root 权限，请使用：sudo $0 ${FORM:-} ${ACTION:-}"
  fi
}

require_compose() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker"
  docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限"
  docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose V2（docker compose）"
}

normalize_version() {  # 接受 4.4.0 / v4.4.0，输出无 v 的版本号
  local ver="$1"
  printf '%s' "${ver#v}"
}

validate_version() {
  local ver
  ver="$(normalize_version "${1:-}")"
  if ! printf '%s' "${ver}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
    die "版本号格式应为 X.Y.Z（例如 4.4.0 或 v4.4.0），当前输入：${1:-（空）}"
  fi
}

validate_node() {
  case "${1:-}" in
    kafka1|kafka2|kafka3) ;;
    *) die "节点参数无效：${1:-（空）}，可选 kafka1 | kafka2 | kafka3" ;;
  esac
}

compose_image_tag() {  # $1=compose 文件 $2=服务名，输出 apache/kafka 镜像 tag
  awk -v svc="$2" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*apache\/kafka:/ {
      sub(/^.*image:[[:space:]]*apache\/kafka:/, "")
      sub(/[[:space:]].*$/, "")
      print
      exit
    }
  ' "$1"
}

set_service_image() {  # $1=服务名 $2=新 tag $3=compose 文件
  local svc="$1" tag="$2" file="$3" tmp
  tmp="${file}.tmp$$"
  awk -v svc="${svc}" -v tag="${tag}" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*apache\/kafka:/ {
      sub(/apache\/kafka:[^[:space:]]*/, "apache/kafka:" tag)
    }
    { print }
  ' "${file}" > "${tmp}" && mv "${tmp}" "${file}"
}

backup_compose_file() {  # $1=compose 文件
  local file="$1" bak
  bak="${file}.bak-$(date +%Y%m%d%H%M%S)"
  cp -a "${file}" "${bak}"
  log_sub "已备份：${bak}"
}

run_timeout() {  # $1=超时秒，其余为命令；避免 Java CLI 在无 DNS 环境下长时间卡住
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

container_brief() {  # $1=容器名：输出 "running/health"
  local c="$1"
  printf '%s/%s' \
    "$(docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || echo false)" \
    "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || echo unknown)"
}

container_ready() {  # $1=容器名：running + healthy
  local c="$1" running health
  running="$(docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "${c}" 2>/dev/null || true)"
  [ "${running}" = "true" ] && [ "${health}" = "healthy" ]
}

wait_container_ready() {  # $1=容器名 $2=超时秒
  local c="$1" timeout="${2:-${NODE_WAIT_TIMEOUT}}" start now
  start="$(date +%s)"
  while :; do
    if container_ready "${c}"; then
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待容器 ${c} healthy 超时（${timeout} 秒，当前：$(container_brief "${c}")）" >&2
      return 1
    fi
    sleep 2
  done
}

init_single_env() {  # 裸机管理时恢复 JAVA_HOME（从环境变量、kafka.env 或 Temurin 安装目录）
  local jh=""
  if [ -n "${JAVA_HOME:-}" ] && [ -x "${JAVA_HOME}/bin/java" ]; then
    jh="${JAVA_HOME}"
  elif [ -f "${KAFKA_ENV_FILE}" ]; then
    jh="$(sed -n 's/^JAVA_HOME=//p' "${KAFKA_ENV_FILE}" 2>/dev/null | head -n 1 | sed 's/^"//; s/"$//' | tr -d '\r' || true)"
  fi
  if { [ -z "${jh}" ] || [ ! -x "${jh}/bin/java" ]; } && [ -x "/opt/java/temurin-21/bin/java" ]; then
    jh="/opt/java/temurin-21"
  fi
  if [ -n "${jh}" ] && [ -x "${jh}/bin/java" ]; then
    export JAVA_HOME="${jh}"
  fi
}

single_cli() {  # $1=/opt/kafka/bin 下的脚本名，其余为参数（需先 init_single_env）
  local bin="$1"
  shift
  run_timeout 30 "${KAFKA_BIN}/${bin}" "$@"
}

quorum_cluster_id() {
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*ClusterId:[[:space:]]*\([^[:space:]]*\).*$/\1/p' | head -n 1
}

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

api_versions_has_three_brokers() {  # $1=api-versions 输出
  local out="$1" n fence
  for n in "${CLUSTER_NODES[@]}"; do
    printf '%s\n' "${out}" | grep -q "${n}" || return 1
  done
  fence="$(printf '%s\n' "${out}" | grep -oE 'isFenced"?[[:space:]]*[:=][[:space:]]*false' | wc -l | tr -d '[:space:]' || true)"
  [ "${fence}" -eq 3 ]
}

cluster_ready() {  # 3 容器 healthy + metadata quorum 3 voters/leader + 3 broker 未 fenced
  local n out voters
  for n in "${CLUSTER_NODES[@]}"; do
    container_ready "${n}" || return 1
  done
  out="$(run_timeout 20 docker exec kafka1 "${KAFKA_BIN}/kafka-metadata-quorum.sh" \
           --bootstrap-server "${CLUSTER_BOOTSTRAP}" describe --status 2>/dev/null)" || return 1
  [ -n "$(quorum_leader_id "${out}")" ] || return 1
  voters="$(quorum_voter_count "${out}")"
  [ "${voters}" -eq 3 ] || return 1
  out="$(run_timeout 20 docker exec kafka1 "${KAFKA_BIN}/kafka-cluster.sh" \
           api-versions --bootstrap-server "${CLUSTER_BOOTSTRAP}" 2>/dev/null)" || return 1
  api_versions_has_three_brokers "${out}" || return 1
  return 0
}

wait_cluster_ready() {  # $1=超时秒
  local timeout="${1:-${CLUSTER_WAIT_TIMEOUT}}" start now
  start="$(date +%s)"
  while :; do
    if cluster_ready; then
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待 Kafka 集群就绪超时（${timeout} 秒，要求 3 容器 healthy / 3 voter / leader / 3 broker）" >&2
      return 1
    fi
    sleep 3
  done
}

single_ready() {
  local out
  init_single_env
  systemctl is-active --quiet kafka 2>/dev/null || return 1
  out="$(run_timeout 15 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" describe --status 2>/dev/null)" || return 1
  [ -n "$(quorum_cluster_id "${out}")" ] || return 1
  [ -n "$(quorum_leader_id "${out}")" ] || return 1
  return 0
}

wait_single_ready() {  # $1=超时秒
  local timeout="${1:-${NODE_WAIT_TIMEOUT}}" start now
  start="$(date +%s)"
  while :; do
    if single_ready; then
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待 Kafka 服务就绪超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 2
  done
}

# ------------------------------ 裸机二进制集群辅助函数 -----------------------
load_saved_binary_cluster_env() {  # 未显式传 KAFKA_CLUSTER_NODES 时读取 /etc/kafka/cluster.env
  [ -z "${KAFKA_CLUSTER_NODES:-}" ] || return 0
  [ -f "${BINARY_CLUSTER_ENV}" ] || return 0
  local key val
  while IFS='=' read -r key val || [ -n "${key:-}" ]; do
    case "${key}" in
      ''|'#'*|' '*|$'\t'*) continue ;;
    esac
    val="${val%$'\r'}"
    val="${val#\'}"; val="${val%\'}"
    val="${val#\"}"; val="${val%\"}"
    case "${key}" in
      KAFKA_CLUSTER_NODES) KAFKA_CLUSTER_NODES="${val}" ;;
      KAFKA_NODE_NAME)     [ -z "${KAFKA_NODE_NAME:-}" ] && KAFKA_NODE_NAME="${val}" ;;
    esac
  done < "${BINARY_CLUSTER_ENV}"
  return 0
}

init_binary_cluster_vars() {  # 解析 KAFKA_CLUSTER_NODES -> BIN_NAMES/BIN_IPS/BIN_IDS/BIN_BOOTSTRAP
  local raw item name ip id idx i
  load_saved_binary_cluster_env
  [ -n "${KAFKA_CLUSTER_NODES:-}" ] || die "未获取到集群节点：请设置 KAFKA_CLUSTER_NODES 或确认 ${BINARY_CLUSTER_ENV} 存在（先执行 cluster-binary deploy）"
  raw="${KAFKA_CLUSTER_NODES// /}"
  BIN_NAMES=()
  BIN_IPS=()
  BIN_IDS=()
  IFS=',' read -r -a items <<< "${raw}"
  [ "${#items[@]}" -eq 3 ] || die "KAFKA_CLUSTER_NODES 需包含恰好 3 个节点（name=IPv4），当前：${KAFKA_CLUSTER_NODES}"
  for item in "${items[@]}"; do
    case "${item}" in
      *=*) ;;
      *) die "节点格式错误：${item}（应为 name=IPv4）" ;;
    esac
    name="${item%%=*}"
    ip="${item#*=}"
    id="$(printf '%s' "${name}" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)$/\1/p')"
    [ -n "${id}" ] || die "节点名需以数字结尾（如 kafka1）：${name}"
    printf '%s' "${ip}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || die "节点 ${name} 的 IP 非法：${ip}"
    for ((i = 0; i < ${#BIN_NAMES[@]}; i++)); do
      [ "${BIN_NAMES[$i]}" != "${name}" ] || die "节点名重复：${name}"
      [ "${BIN_IPS[$i]}" != "${ip}" ] || die "节点 IP 重复：${ip}"
      [ "${BIN_IDS[$i]}" != "${id}" ] || die "node.id 重复：${id}"
    done
    BIN_NAMES+=("${name}")
    BIN_IPS+=("${ip}")
    BIN_IDS+=("${id}")
  done
  BIN_BOOTSTRAP=""
  for ((idx = 0; idx < ${#BIN_IPS[@]}; idx++)); do
    [ -n "${BIN_BOOTSTRAP}" ] && BIN_BOOTSTRAP+=","
    BIN_BOOTSTRAP+="${BIN_IPS[$idx]}:${BINARY_CLIENT_PORT}"
  done
}

binary_port_open() {
  (exec 3<>"/dev/tcp/127.0.0.1/${BINARY_CLIENT_PORT}") 2>/dev/null
}

wait_binary_local_ready() {  # 等待本机 systemd 进程稳定并可对外监听（无多数派时可能暂未监听 9092）
  local timeout="${1:-${BINARY_SERVICE_WAIT_TIMEOUT}}" waited=0 stable=0 main_pid=""
  while :; do
    if systemctl is-active --quiet kafka 2>/dev/null; then
      main_pid="$(systemctl show -p MainPID kafka 2>/dev/null | cut -d= -f2 || true)"
      if [ -n "${main_pid}" ] && [ "${main_pid}" != "0" ] && kill -0 "${main_pid}" 2>/dev/null; then
        stable=$((stable + 1))
      else
        stable=0
      fi
    else
      stable=0
    fi
    # 进程已稳定运行 5 秒以上：若 9092 已监听则立即返回；未监听时最多再等 15 秒（集群选出多数派后端口会打开）
    if [ "${stable}" -ge 5 ] && binary_port_open; then
      return 0
    fi
    if [ "${stable}" -ge 20 ]; then
      return 0
    fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待本机 Kafka 服务稳定运行超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
}

binary_quorum_status() {  # 输出本机 Kafka CLI 查询的 metadata quorum describe --status
  run_timeout 20 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${1}" describe --status 2>/dev/null
}

cleanup_verify_topic() {  # verify 失败时尽力清理测试 topic
  if [ -n "${VERIFY_TOPIC}" ]; then
    case "${VERIFY_FORM}" in
      single)
        if [ -x "${KAFKA_BIN}/kafka-topics.sh" ]; then
          init_single_env
          run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" \
            --delete --topic "${VERIFY_TOPIC}" >/dev/null 2>&1 || true
        fi
        ;;
      docker)
        run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" \
          --delete --topic "${VERIFY_TOPIC}" >/dev/null 2>&1 || true
        ;;
    esac
    VERIFY_TOPIC=""
  fi
  return 0
}
trap cleanup_verify_topic EXIT

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local form="$1" ver_out=""
  case "${form}" in
    single)
      require_root
      log_info "裸机单机部署：执行 ${SINGLE_DIR}/install-kafka.sh"
      bash "${SINGLE_DIR}/install-kafka.sh"
      log_ok "裸机单机 Kafka 部署完成"
      ;;
    docker)
      require_compose
      [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
      log_info "Docker 单机部署：docker compose up -d"
      (cd "${DOCKER_DIR}" && docker compose up -d) \
        || die "docker compose up -d 失败。离线环境请先 docker load -i kafka-4.4.0.tar（见 02-docker/README.md）"
      log_sub "等待容器 kafka healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
      wait_container_ready "kafka" "${NODE_WAIT_TIMEOUT}" \
        || die "容器 kafka 未就绪，请查看日志：docker logs --tail 100 kafka"
      ver_out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
      log_ok "Docker 单机 Kafka 已运行：${ver_out:-版本未知}"
      ;;
    cluster)
      require_compose
      [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
      log_info "3 节点集群部署：执行 ${CLUSTER_DIR}/deploy.sh"
      bash "${CLUSTER_DIR}/deploy.sh"
      log_ok "3 节点集群部署完成"
      ;;
    cluster-binary)
      require_root
      [ -f "${CLUSTER_BINARY_DIR}/install-kafka-node.sh" ] || die "未找到 ${CLUSTER_BINARY_DIR}/install-kafka-node.sh"
      if [ -z "${KAFKA_CLUSTER_NODES:-}" ] && [ ! -f "${BINARY_CLUSTER_ENV}" ]; then
        die "cluster-binary 部署本机节点需要设置 KAFKA_CLUSTER_NODES=\"kafka1=IP1,kafka2=IP2,kafka3=IP3\""
      fi
      log_info "裸机二进制集群部署（仅本机节点）：执行 ${CLUSTER_BINARY_DIR}/install-kafka-node.sh"
      bash "${CLUSTER_BINARY_DIR}/install-kafka-node.sh"
      log_ok "本机 Kafka 节点部署完成；请在三台节点都执行 deploy 后运行：./manage.sh cluster-binary verify"
      ;;
  esac
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local form="$1" fail=0 n out ver_out api_out
  case "${form}" in
    single)
      [ -x "${KAFKA_BIN}/kafka-topics.sh" ] || die "未找到 ${KAFKA_BIN}/kafka-topics.sh（裸机未安装 Kafka）"
      init_single_env
      systemctl status kafka --no-pager -l 2>&1 || fail=1
      echo "----- 版本 / metadata quorum / topics -----"
      ver_out="$(single_cli kafka-topics.sh --version 2>/dev/null | tail -n 1 || true)"
      echo "Kafka 版本：${ver_out:-未知}"
      [ -n "${ver_out}" ] || fail=1
      if out="$(run_timeout 20 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" describe --status 2>/dev/null)"; then
        printf '%s\n' "${out}"
        [ -n "$(quorum_cluster_id "${out}")" ] || fail=1
        [ -n "$(quorum_leader_id "${out}")" ] || fail=1
      else
        echo "metadata quorum 状态查询失败"
        fail=1
      fi
      single_cli kafka-topics.sh --bootstrap-server "${SINGLE_BOOTSTRAP}" --list 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "裸机单机 Kafka 状态异常"; fi
      log_ok "裸机单机 Kafka 运行正常"
      ;;
    docker)
      require_compose
      (cd "${DOCKER_DIR}" && docker compose ps)
      echo "----- 容器状态 / 版本 / metadata quorum / topics -----"
      if ! container_ready "kafka"; then
        echo "容器 kafka 状态：$(container_brief kafka)"
        fail=1
      fi
      ver_out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
      echo "Kafka 版本：${ver_out:-未知}"
      [ -n "${ver_out}" ] || fail=1
      if out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" describe --status 2>/dev/null)"; then
        printf '%s\n' "${out}"
        [ -n "$(quorum_cluster_id "${out}")" ] || fail=1
        [ -n "$(quorum_leader_id "${out}")" ] || fail=1
      else
        echo "metadata quorum 状态查询失败"
        fail=1
      fi
      run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" --list 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "Docker 单机 Kafka 未运行或状态异常"; fi
      log_ok "Docker 单机 Kafka 运行正常"
      ;;
    cluster)
      require_compose
      (cd "${CLUSTER_DIR}" && docker compose ps)
      echo "----- 节点状态 / metadata quorum / broker 注册 -----"
      for n in "${CLUSTER_NODES[@]}"; do
        echo "  ${n}: $(container_brief "${n}")"
      done
      if out="$(run_timeout 20 docker exec kafka1 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${CLUSTER_BOOTSTRAP}" describe --status 2>/dev/null)"; then
        printf '%s\n' "${out}"
        [ -n "$(quorum_leader_id "${out}")" ] || fail=1
        [ "$(quorum_voter_count "${out}")" -eq 3 ] || fail=1
      else
        echo "metadata quorum 状态查询失败"
        fail=1
      fi
      if cluster_ready; then
        echo "集群就绪：kafka1/kafka2/kafka3 均 healthy，3 个 voter，leader 存在，3 个 broker 已注册且未 fenced"
      else
        echo "集群就绪检查未通过（要求 3 容器 healthy / 3 voter / leader / 3 broker 未 fenced）"
        fail=1
      fi
      if [ "${fail}" -eq 1 ]; then die "集群存在异常（排查：docker compose ps -a 或 docker logs --tail 100 <节点>）"; fi
      log_ok "集群三节点运行正常"
      ;;
    cluster-binary)
      [ -x "${KAFKA_BIN}/kafka-topics.sh" ] || die "未找到 ${KAFKA_BIN}/kafka-topics.sh（裸机未安装 Kafka）"
      init_binary_cluster_vars
      init_single_env
      if ! systemctl is-active --quiet kafka 2>/dev/null; then
        echo "kafka 服务未运行（systemctl is-active kafka 非 active）"
        fail=1
      fi
      systemctl show -p ActiveState -p SubState -p MainPID -p ExecMainStartTimestamp kafka 2>/dev/null || true
      echo "----- 版本 / metadata quorum / broker 注册 / topics -----"
      ver_out="$(run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
      echo "Kafka 版本：${ver_out:-未知}"
      [ -n "${ver_out}" ] || fail=1
      echo "节点：${BIN_NAMES[*]}（${BIN_IPS[*]}）；Bootstrap：${BIN_BOOTSTRAP}"
      if out="$(binary_quorum_status "${BIN_BOOTSTRAP}")"; then
        printf '%s\n' "${out}"
        [ -n "$(quorum_cluster_id "${out}")" ] || fail=1
        [ -n "$(quorum_leader_id "${out}")" ] || fail=1
        [ "$(quorum_voter_count "${out}")" -eq 3 ] || fail=1
      else
        echo "metadata quorum 状态查询失败"
        fail=1
      fi
      api_out="$(run_timeout 20 "${KAFKA_BIN}/kafka-cluster.sh" api-versions --bootstrap-server "${BIN_BOOTSTRAP}" 2>/dev/null || true)"
      if [ -n "${api_out}" ]; then
        printf '%s\n' "${api_out}" | grep -E "(${BIN_IPS[0]//./\\.}|${BIN_IPS[1]//./\\.}|${BIN_IPS[2]//./\\.}|isFenced)" | head -n 20 || true
      fi
      run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${BIN_BOOTSTRAP}" --list 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "裸机二进制集群或本机 Kafka 状态异常"; fi
      log_ok "裸机二进制集群三节点运行正常（本机 systemd kafka 正常）"
      ;;
  esac
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=形态 $2=start|stop|restart
  local form="$1" action="$2" n
  case "${form}" in
    single)
      require_root
      [ -x "${KAFKA_BIN}/kafka-server-start.sh" ] || die "裸机未安装 Kafka（未找到 ${KAFKA_BIN}/kafka-server-start.sh）"
      init_single_env
      log_info "裸机服务操作：systemctl ${action} kafka"
      systemctl "${action}" kafka
      if [ "${action}" != "stop" ]; then
        log_sub "等待 Kafka 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
        wait_single_ready "${NODE_WAIT_TIMEOUT}" \
          || die "Kafka 启动后未就绪，请查看：systemctl status kafka --no-pager && journalctl -u kafka -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} kafka 完成（$(systemctl is-active kafka 2>/dev/null || true)）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机操作：docker compose ${action}"
      (cd "${DOCKER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        wait_container_ready "kafka" "${NODE_WAIT_TIMEOUT}" \
          || die "容器 kafka 未就绪，请查看日志：docker logs --tail 100 kafka"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster)
      require_compose
      log_info "集群操作：docker compose ${action}"
      (cd "${CLUSTER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        for n in "${CLUSTER_NODES[@]}"; do
          wait_container_ready "${n}" "${NODE_WAIT_TIMEOUT}" \
            || die "节点 ${n} 未就绪，请查看日志：docker logs --tail 100 ${n}"
        done
        log_sub "等待集群恢复 3 broker / 3 voter / leader（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
        wait_cluster_ready "${CLUSTER_WAIT_TIMEOUT}" \
          || die "集群未恢复就绪，请人工检查：docker exec kafka1 ${KAFKA_BIN}/kafka-metadata-quorum.sh --bootstrap-server ${CLUSTER_BOOTSTRAP} describe --status"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster-binary)
      require_root
      [ -x "${KAFKA_BIN}/kafka-server-start.sh" ] || die "裸机未安装 Kafka（未找到 ${KAFKA_BIN}/kafka-server-start.sh）"
      command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl（当前不是 systemd 环境）"
      log_info "裸机二进制集群本机服务操作：systemctl ${action} kafka"
      systemctl "${action}" kafka
      if [ "${action}" != "stop" ]; then
        log_sub "等待本机 Kafka 服务稳定运行（最多 ${BINARY_SERVICE_WAIT_TIMEOUT} 秒）..."
        wait_binary_local_ready "${BINARY_SERVICE_WAIT_TIMEOUT}" \
          || die "本机 Kafka 启动后未就绪，请查看：systemctl status kafka --no-pager && journalctl -u kafka -n 100 --no-pager"
        if ! binary_port_open; then
          log_warn "本机 Kafka 进程已稳定运行，但 ${BINARY_CLIENT_PORT} 尚未监听（需集群至少 2/3 节点在线选出 controller leader 后对外可用）"
        fi
      fi
      log_ok "systemctl ${action} kafka 完成（本机状态：$(systemctl is-active kafka 2>/dev/null || true)）"
      ;;
  esac
}

# ------------------------------ 动作：node-stop / node-start -------------------
do_node_action() {  # $1=stop|start $2=节点名
  local op="$1" node="$2" n
  validate_node "${node}"
  require_compose
  if [ "${op}" = "stop" ]; then
    log_info "单节点停机（故障演练）：docker stop -t 60 ${node}"
    docker stop -t 60 "${node}" >/dev/null || die "停止节点 ${node} 失败"
    log_sub "当前节点状态："
    for n in "${CLUSTER_NODES[@]}"; do
      echo "  ${n}: $(container_brief "${n}")"
    done
    log_ok "节点 ${node} 已停机"
    log_sub "剩余 2/3 节点仍满足 KRaft 多数派（2/3），min.insync.replicas=2 下仍可读写"
    log_sub "恢复命令：./manage.sh cluster node-start ${node}"
  else
    log_info "单节点恢复：docker start ${node}"
    docker start "${node}" >/dev/null || die "启动节点 ${node} 失败"
    log_sub "等待节点 ${node} healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_container_ready "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 启动后未 healthy，请查看日志：docker logs --tail 100 ${node}"
    log_sub "等待集群恢复 3 broker / 3 voter / leader（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
    wait_cluster_ready "${CLUSTER_WAIT_TIMEOUT}" \
      || die "节点 ${node} 已启动但集群未恢复就绪，请检查：docker exec kafka1 ${KAFKA_BIN}/kafka-metadata-quorum.sh --bootstrap-server ${CLUSTER_BOOTSTRAP} describe --status"
    log_ok "节点 ${node} 已恢复，集群 3 节点就绪"
  fi
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local form="$1" out ver_out consume_out consume_rc=0 topic msg
  case "${form}" in
    single)
      [ -x "${KAFKA_BIN}/kafka-topics.sh" ] || die "未找到 ${KAFKA_BIN}/kafka-topics.sh（裸机未安装 Kafka）"
      init_single_env
      log_info "裸机单机验证：systemd + metadata quorum + topic 读写"
      systemctl is-active --quiet kafka || die "systemd 服务 kafka 未运行（systemctl status kafka）"
      out="$(run_timeout 20 "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" describe --status 2>/dev/null)" || die "metadata quorum 查询失败"
      printf '%s\n' "${out}"
      [ -n "$(quorum_cluster_id "${out}")" ] || die "metadata quorum 输出缺少 ClusterId"
      [ -n "$(quorum_leader_id "${out}")" ] || die "metadata quorum 输出缺少 LeaderId"
      ver_out="$(single_cli kafka-topics.sh --version 2>/dev/null | tail -n 1 || true)"
      log_sub "Kafka 版本：${ver_out:-未知}"
      VERIFY_FORM="single"
      topic="kafka-verify-$(date +%Y%m%d%H%M%S)-$$"
      log_sub "创建测试 topic：${topic}（1 分区 / 1 副本）"
      single_cli kafka-topics.sh --bootstrap-server "${SINGLE_BOOTSTRAP}" --create --topic "${topic}" \
        --partitions 1 --replication-factor 1 >/dev/null || die "创建测试 topic 失败"
      VERIFY_TOPIC="${topic}"
      msg="kafka-verify-msg-$(date +%s)-$$"
      log_sub "produce 测试消息到 ${SINGLE_BOOTSTRAP}..."
      if ! printf '%s\n' "${msg}" | run_timeout 30 "${KAFKA_BIN}/kafka-console-producer.sh" \
           --bootstrap-server "${SINGLE_BOOTSTRAP}" --topic "${topic}" 2>/dev/null; then
        die "produce 测试消息失败"
      fi
      log_sub "consume 并校验消息..."
      consume_rc=0
      consume_out="$(run_timeout 40 "${KAFKA_BIN}/kafka-console-consumer.sh" \
        --bootstrap-server "${SINGLE_BOOTSTRAP}" --topic "${topic}" \
        --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null)" || consume_rc=$?
      consume_out="$(printf '%s' "${consume_out}" | tr -d '\r')"
      [ "${consume_out}" = "${msg}" ] || die "consume 校验失败（rc=${consume_rc}，期望 ${msg}，实际 ${consume_out:-（空）}）"
      log_sub "删除测试 topic：${topic}"
      single_cli kafka-topics.sh --bootstrap-server "${SINGLE_BOOTSTRAP}" --delete --topic "${topic}" >/dev/null \
        || die "删除测试 topic 失败"
      VERIFY_TOPIC=""
      log_ok "裸机单机 Kafka 验证通过（systemd 运行 / metadata quorum leader / topic produce-consume 一致）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机验证：容器 healthy + metadata quorum + topic 读写"
      container_ready "kafka" || die "容器 kafka 不在 running/healthy 状态（当前：$(container_brief kafka)）"
      out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-metadata-quorum.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" describe --status 2>/dev/null)" || die "metadata quorum 查询失败"
      printf '%s\n' "${out}"
      [ -n "$(quorum_cluster_id "${out}")" ] || die "metadata quorum 输出缺少 ClusterId"
      [ -n "$(quorum_leader_id "${out}")" ] || die "metadata quorum 输出缺少 LeaderId"
      ver_out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
      log_sub "Kafka 版本：${ver_out:-未知}"
      VERIFY_FORM="docker"
      topic="kafka-verify-$(date +%Y%m%d%H%M%S)-$$"
      log_sub "创建测试 topic：${topic}（1 分区 / 1 副本）"
      run_timeout 30 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" \
        --create --topic "${topic}" --partitions 1 --replication-factor 1 >/dev/null || die "创建测试 topic 失败"
      VERIFY_TOPIC="${topic}"
      msg="kafka-verify-msg-$(date +%s)-$$"
      log_sub "produce 测试消息到 ${SINGLE_BOOTSTRAP}..."
      if ! printf '%s\n' "${msg}" | run_timeout 30 docker exec -i kafka "${KAFKA_BIN}/kafka-console-producer.sh" \
           --bootstrap-server "${SINGLE_BOOTSTRAP}" --topic "${topic}" 2>/dev/null; then
        die "produce 测试消息失败"
      fi
      log_sub "consume 并校验消息..."
      consume_rc=0
      consume_out="$(run_timeout 40 docker exec kafka "${KAFKA_BIN}/kafka-console-consumer.sh" \
        --bootstrap-server "${SINGLE_BOOTSTRAP}" --topic "${topic}" \
        --from-beginning --max-messages 1 --timeout-ms 15000 2>/dev/null)" || consume_rc=$?
      consume_out="$(printf '%s' "${consume_out}" | tr -d '\r')"
      [ "${consume_out}" = "${msg}" ] || die "consume 校验失败（rc=${consume_rc}，期望 ${msg}，实际 ${consume_out:-（空）}）"
      log_sub "删除测试 topic：${topic}"
      run_timeout 30 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --bootstrap-server "${SINGLE_BOOTSTRAP}" \
        --delete --topic "${topic}" >/dev/null || die "删除测试 topic 失败"
      VERIFY_TOPIC=""
      log_ok "Docker 单机 Kafka 验证通过（容器 healthy / metadata quorum leader / topic produce-consume 一致）"
      ;;
    cluster)
      require_compose
      log_info "集群验证：执行 ${CLUSTER_DIR}/verify.sh"
      bash "${CLUSTER_DIR}/verify.sh"
      log_ok "集群验证通过（3 容器 healthy / 3 voter / leader / 3 broker / 3 分区 3 副本 ISR=3 / 跨节点读写一致）"
      ;;
    cluster-binary)
      [ -f "${CLUSTER_BINARY_DIR}/verify.sh" ] || die "未找到 ${CLUSTER_BINARY_DIR}/verify.sh"
      log_info "裸机二进制集群验证：执行 ${CLUSTER_BINARY_DIR}/verify.sh"
      bash "${CLUSTER_BINARY_DIR}/verify.sh"
      log_ok "裸机二进制集群验证通过（3 voter / leader / 3 broker / 3 分区 3 副本 ISR=3 / 跨节点读写一致）"
      ;;
  esac
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {
  local form="$1" ver="$2"
  [ -n "${ver}" ] || die "用法：./manage.sh ${form} upgrade <版本> [-y]，例如：./manage.sh ${form} upgrade 4.5.0"
  validate_version "${ver}"
  ver="$(normalize_version "${ver}")"
  case "${form}" in
    single)  upgrade_single "${ver}" ;;
    docker)  upgrade_docker "${ver}" ;;
    cluster) upgrade_cluster "${ver}" ;;
    cluster-binary) upgrade_cluster_binary "${ver}" ;;
  esac
}

upgrade_single() {  # $1=目标版本号（无 v）
  local ver="$1" cur="未知"
  if [ -x "${KAFKA_BIN}/kafka-topics.sh" ]; then
    init_single_env
    cur="$(run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
    [ -n "${cur}" ] || cur="未知"
  fi
  log_info "裸机升级路径输出：${cur} -> ${ver}（脚本不自动执行，请在业务低峰期手动操作）"
  cat <<EOF
[INFO] 建议步骤（先备份配置与数据，再替换二进制并重启；已有 meta.properties 不会重复 format）：
  1. 备份配置与数据（建议先停服，保证数据目录一致）：
       sudo systemctl stop kafka
       sudo cp -a /etc/kafka /etc/kafka.bak-\$(date +%F-%H%M%S)
       sudo cp -a /var/lib/kafka/data /var/lib/kafka/data.bak-\$(date +%F-%H%M%S)
       sudo systemctl start kafka
  2. 准备 Kafka ${ver} 安装包（kafka_2.13-${ver}.tgz）并校验 SHA256，离线机放到 /usr/local/src 或脚本同目录：
       sudo KAFKA_VER=${ver} KAFKA_TARBALL=/path/kafka_2.13-${ver}.tgz bash ${SINGLE_DIR}/install-kafka.sh
       # 安装脚本会自动停服、替换 /opt/kafka、保留 /var/lib/kafka/data 且跳过 format，并重启验证
       # 如曾手工修改 /etc/kafka/server.properties，请先备份，安装脚本会按模板重新生成
  3. 如需手工替换：解压新包内容覆盖 /opt/kafka，然后执行 sudo systemctl restart kafka
  4. 校验运行版本、metadata quorum 与 topic 读写：
       sudo systemctl status kafka --no-pager
       JAVA_HOME=\$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env) ${KAFKA_BIN}/kafka-topics.sh --version
       JAVA_HOME=\$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env) ${KAFKA_BIN}/kafka-metadata-quorum.sh --bootstrap-server 127.0.0.1:9092 describe --status
       # 或直接执行：./manage.sh single verify
  5. KRaft 元数据版本升级（所有节点均为新版本且集群健康后执行；先 describe 查看当前 metadata.version）：
       ${KAFKA_BIN}/kafka-features.sh --bootstrap-server 127.0.0.1:9092 describe
       ${KAFKA_BIN}/kafka-features.sh --bootstrap-server 127.0.0.1:9092 upgrade --release-version ${ver%.*}
       # --release-version 通常填写 主.次 版本（例如 ${ver%.*}），请以 describe 输出与官方升级说明为准
  6. 回滚：停服后恢复备份的 /opt/kafka（或旧二进制）与 /etc/kafka，再 systemctl start kafka；
     若已升级 KRaft 元数据版本，回滚前务必确认旧版本对新元数据的兼容性
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

check_new_image() {  # $1=目标版本号（无 v）
  local tag="$1"
  docker image inspect "apache/kafka:${tag}" >/dev/null 2>&1 \
    || die "本地未找到镜像 apache/kafka:${tag}。离线环境请先在有网机器执行 docker save -o kafka-${tag}.tar apache/kafka:${tag}，拷贝到本机后执行 docker load -i kafka-${tag}.tar，再重试升级"
}

upgrade_docker() {  # $1=目标 tag（无 v）
  local tag="$1" cur_tag ver_out=""
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "kafka")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 kafka 服务镜像 tag"
  check_new_image "${tag}"
  if [ "${cur_tag}" = "${tag}" ]; then
    log_warn "当前 compose 镜像已是 apache/kafka:${tag}，仍将按确认结果重建容器"
  fi
  confirm_danger "将 Docker 单机 Kafka 由 apache/kafka:${cur_tag} 升级到 apache/kafka:${tag}（服务短暂中断）" || exit 1
  log_info "Docker 单机升级：apache/kafka:${cur_tag} -> ${tag}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  set_service_image "kafka" "${tag}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "kafka")" = "${tag}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "重建容器：docker compose up -d --no-deps --force-recreate kafka"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps --force-recreate kafka) \
    || die "docker compose 重建容器失败"
  log_sub "等待容器 kafka healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
  wait_container_ready "kafka" "${NODE_WAIT_TIMEOUT}" \
    || die "升级后容器 kafka 未就绪，请查看日志：docker logs --tail 100 kafka"
  ver_out="$(run_timeout 20 docker exec kafka "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
  log_ok "Docker 单机 Kafka 升级完成，镜像 tag：apache/kafka:${tag}，运行版本：${ver_out:-未知}"
}

upgrade_cluster() {  # $1=目标 tag（无 v），逐节点滚动重建
  local tag="$1" node cur_tag
  require_compose
  [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    container_ready "${node}" || die "节点 ${node} 未 healthy，滚动升级要求三节点全部健康"
  done
  cur_tag="$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "kafka1")"
  [ -n "${cur_tag}" ] || die "未能从 ${CLUSTER_COMPOSE_FILE} 解析出 kafka1 镜像 tag"
  check_new_image "${tag}"
  if [ "${cur_tag}" = "${tag}" ]; then
    log_warn "当前 compose 镜像已是 apache/kafka:${tag}，仍将按确认结果逐节点重建"
  fi
  confirm_danger "滚动升级 Kafka 3 节点集群：apache/kafka:${cur_tag} -> apache/kafka:${tag}（逐节点重建，每次保持 2/3 节点可用）" || exit 1
  log_info "集群滚动升级开始：目标 apache/kafka:${tag}"
  backup_compose_file "${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    log_info "===== 滚动升级节点 ${node} ====="
    set_service_image "${node}" "${tag}" "${CLUSTER_COMPOSE_FILE}"
    [ "$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "${node}")" = "${tag}" ] \
      || die "镜像 tag 修改失败（服务 ${node}），请检查 ${CLUSTER_COMPOSE_FILE}"
    log_sub "重建容器：docker compose up -d --no-deps --force-recreate ${node}"
    (cd "${CLUSTER_DIR}" && docker compose up -d --no-deps --force-recreate "${node}") \
      || die "节点 ${node} 重建失败"
    log_sub "等待 ${node} healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_container_ready "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后未就绪，请查看日志：docker logs --tail 100 ${node}"
    log_sub "等待集群恢复 3 broker / 3 voter / leader（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
    wait_cluster_ready "${CLUSTER_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后集群未恢复就绪，请人工检查：docker exec kafka1 ${KAFKA_BIN}/kafka-metadata-quorum.sh --bootstrap-server ${CLUSTER_BOOTSTRAP} describe --status"
    log_ok "节点 ${node} 已升级到 apache/kafka:${tag} 并回归集群"
  done
  log_ok "集群滚动升级全部完成（kafka1 -> kafka2 -> kafka3 -> apache/kafka:${tag}）"
  echo "----- 当前 metadata quorum 状态 -----"
  run_timeout 20 docker exec kafka1 "${KAFKA_BIN}/kafka-metadata-quorum.sh" \
    --bootstrap-server "${CLUSTER_BOOTSTRAP}" describe --status 2>/dev/null || true
  log_warn "如跨版本升级，全部节点升级完成后请按需升级 KRaft 元数据版本：docker exec kafka1 ${KAFKA_BIN}/kafka-features.sh --bootstrap-server ${CLUSTER_BOOTSTRAP} upgrade --release-version <主.次版本>"
}

upgrade_cluster_binary() {  # $1=目标版本号（无 v），裸机二进制 3 节点滚动升级步骤
  local ver="$1" cur="未知" bootstrap="" nodes_hint="<原 KAFKA_CLUSTER_NODES>"
  if [ -x "${KAFKA_BIN}/kafka-topics.sh" ]; then
    init_single_env
    cur="$(run_timeout 20 "${KAFKA_BIN}/kafka-topics.sh" --version 2>/dev/null | tail -n 1 || true)"
    [ -n "${cur}" ] || cur="未知"
  fi
  load_saved_binary_cluster_env
  if [ -n "${KAFKA_CLUSTER_NODES:-}" ]; then
    init_binary_cluster_vars
    bootstrap="${BIN_BOOTSTRAP}"
    nodes_hint="${KAFKA_CLUSTER_NODES}"
  fi
  log_info "裸机二进制集群升级路径输出：${cur} -> ${ver}（逐节点滚动，每次保持 2/3 节点可用；脚本不自动执行）"
  cat <<EOF
[INFO] 滚动升级步骤（kafka1 -> kafka2 -> kafka3，每台一次只升级 1 个节点）：
  1. 备份当前配置/数据（在每台节点执行；数据目录较大时可在业务低峰期停服后备份）：
       cp -a /etc/kafka /etc/kafka.bak-\$(date +%F-%H%M%S)
       cp -a /opt/kafka /opt/kafka.bak-\$(date +%F-%H%M%S)
       cp -a /var/lib/kafka/data /var/lib/kafka/data.bak-\$(date +%F-%H%M%S)  # 可选，数据量小时执行
  2. 准备 kafka_2.13-${ver}.tgz 并放到目标节点 /usr/local/src 或脚本同目录（SHA256 可传 KAFKA_SHA256）；
  3. 登录当前要升级的节点，使用原集群节点列表与同一个 KAFKA_CLUSTER_ID 执行（保留已有数据）：
       sudo KAFKA_VER=${ver} KAFKA_CLUSTER_NODES="${nodes_hint}" \\
            KAFKA_CLUSTER_ID="<与集群一致的 cluster id，读取 /etc/kafka/cluster.id>" \\
            bash ${CLUSTER_BINARY_DIR}/install-kafka-node.sh
       # 安装脚本会停服、替换 /opt/kafka、按模板重写 /etc/kafka/server.properties 并启动；
       # 已有 /var/lib/kafka/data/meta.properties 时跳过 format 并沿用原 cluster id
  4. 等待该节点回归且集群恢复 3 broker/3 voter/leader 后再升级下一台：
       ./manage.sh cluster-binary verify
  5. 三台全部升级完成后再次执行 verify；跨版本升级时再按需升级 KRaft 元数据版本：
       JAVA_HOME=\$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env) ${KAFKA_BIN}/kafka-features.sh \\
         --bootstrap-server ${bootstrap:-<IP1:9092,IP2:9092,IP3:9092>} describe
       JAVA_HOME=\$(sed -n 's/^JAVA_HOME=//p' /etc/kafka/kafka.env) ${KAFKA_BIN}/kafka-features.sh \\
         --bootstrap-server ${bootstrap:-<IP1:9092,IP2:9092,IP3:9092>} upgrade --release-version ${ver%.*}
  6. 回滚：停服后恢复旧 /opt/kafka 与 /etc/kafka 备份，再 systemctl start kafka 并执行 verify。
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

# ------------------------------ 参数解析与分发 --------------------------------
ASSUME_YES=0
ARGS=()
for a in "$@"; do
  case "${a}" in
    -y|--yes) ASSUME_YES=1 ;;
    *) ARGS+=("$a") ;;
  esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

FORM="${1:-}"
ACTION="${2:-}"
case "${FORM}" in
  ""|help|-h|--help)
    usage
    exit 0
    ;;
  single|docker|cluster|cluster-binary) ;;
  *)
    echo "[ERROR] 未知形态：${FORM}（可选 single | docker | cluster | cluster-binary）" >&2
    usage
    exit 1
    ;;
esac
if [ "$#" -gt 0 ]; then shift; fi
if [ "$#" -gt 0 ]; then shift; fi
ARG1="${1:-}"

case "${ACTION}" in
  deploy)  log_info "开始动作：${FORM} deploy";  do_deploy "${FORM}" ;;
  status)  log_info "开始动作：${FORM} status";  do_status "${FORM}" ;;
  start|stop|restart)
           log_info "开始动作：${FORM} ${ACTION}"; do_service "${FORM}" "${ACTION}" ;;
  node-stop)
           [ "${FORM}" = "cluster" ] || die "node-stop 仅支持 cluster 形态"
           log_info "开始动作：cluster node-stop ${ARG1}"
           do_node_action "stop" "${ARG1}" ;;
  node-start)
           [ "${FORM}" = "cluster" ] || die "node-start 仅支持 cluster 形态"
           log_info "开始动作：cluster node-start ${ARG1}"
           do_node_action "start" "${ARG1}" ;;
  upgrade) log_info "开始动作：${FORM} upgrade ${ARG1}"; do_upgrade "${FORM}" "${ARG1}" ;;
  verify)  log_info "开始动作：${FORM} verify";  do_verify "${FORM}" ;;
  ""|help)
           usage
           exit 0
           ;;
  *)
           die "未知动作：${ACTION}（执行 ./manage.sh help 查看用法）"
           ;;
esac
