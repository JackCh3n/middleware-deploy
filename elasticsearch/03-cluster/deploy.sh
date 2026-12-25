#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 3 节点集群一键部署脚本（单机多容器演示形态）
#
# 功能：
#   1. 检查 docker / Docker Compose V2 / docker-compose.yml / 本地镜像
#   2. 检查并设置宿主机 vm.max_map_count >= 262144（不足时 sysctl -w 并持久化
#      写入 /etc/sysctl.d/99-elasticsearch.conf；权限不足则明确报错提示 root）
#   3. docker compose up -d 拉起 es1 / es2 / es3 三个节点
#   4. 等待三个容器 healthcheck 均为 healthy（每个节点最多 WAIT_TIMEOUT=240 秒）
#   5. 等待集群就绪（最多 CLUSTER_TIMEOUT=240 秒）：
#      http://127.0.0.1:9200/_cluster/health 可访问、status 非 red、
#      number_of_nodes=3，且 _cat/nodes 同时包含 es1 / es2 / es3
#   6. 执行 verify.sh 验证 3 节点 / 3 主分片 1 副本索引 / 跨节点读写 / 清理
#   7. 打印宿主机端口、容器网络/卷、验证命令与清理方式
#
# 用法：bash deploy.sh
# 离线环境：先 docker load -i elasticsearch-9.6.0.tar 导入镜像，再执行本脚本
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
WAIT_TIMEOUT="${WAIT_TIMEOUT:-240}"          # 单个容器等待 healthy 的最长时间（秒）
CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT:-240}"    # 等待集群 3 节点就绪的最长时间（秒）
IMAGE="docker.elastic.co/elasticsearch/elasticsearch:9.6.0"  # 与 docker-compose.yml 保持一致
NODES=(es1 es2 es3)                          # 集群三节点
ES_PORT="9200"                               # es1 宿主机 HTTP 端口（集群状态查询入口）
MAX_MAP_COUNT="262144"                       # Elasticsearch 要求的 vm.max_map_count
MAX_MAP_COUNT_FILE="/etc/sysctl.d/99-elasticsearch.conf"
# -----------------------------------------------------------------------------

info()  { echo "[INFO] $*"; }
ok()    { echo "[OK] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

run_timeout() {  # $1=超时秒，其余为命令；避免 docker exec/curl 在异常环境下长时间卡住
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

json_string_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_number_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1
}

cd "$(dirname "$0")"

# ------------------------------ 前置检查 -------------------------------------
command -v docker >/dev/null 2>&1 || error "未找到 docker 命令，请先安装 Docker"
docker info >/dev/null 2>&1 || error "Docker 服务未运行或当前用户无权限（可将用户加入 docker 组）"
docker compose version >/dev/null 2>&1 || error "未检测到 Docker Compose V2（docker compose 子命令）"
[ -f docker-compose.yml ] || error "未找到 docker-compose.yml"

# ------------------------------ vm.max_map_count -----------------------------
ensure_max_map_count() {
  local current
  current="$(sysctl -n vm.max_map_count 2>/dev/null || cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -ge "${MAX_MAP_COUNT}" ]; then
    info "vm.max_map_count=${current}（>= ${MAX_MAP_COUNT}）检查通过"
    return 0
  fi
  info "vm.max_map_count=${current} 低于 ${MAX_MAP_COUNT}，尝试 sysctl -w 设置并持久化到 ${MAX_MAP_COUNT_FILE}..."
  if ! sysctl -w "vm.max_map_count=${MAX_MAP_COUNT}" >/dev/null 2>&1; then
    error "无法设置 vm.max_map_count（当前 ${current}，需要 ${MAX_MAP_COUNT}）：权限不足或内核只读。请以 root 执行：sysctl -w vm.max_map_count=${MAX_MAP_COUNT} && echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}，或联系管理员处理"
  fi
  if ! mkdir -p /etc/sysctl.d; then
    error "无法创建 /etc/sysctl.d，无法持久化 vm.max_map_count；请以 root 处理"
  fi
  if ! printf 'vm.max_map_count=%s\n' "${MAX_MAP_COUNT}" > "${MAX_MAP_COUNT_FILE}"; then
    error "已临时设置 vm.max_map_count，但无法写入 ${MAX_MAP_COUNT_FILE}；请以 root 执行：echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}"
  fi
  chmod 0644 "${MAX_MAP_COUNT_FILE}" 2>/dev/null || true
  current="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -lt "${MAX_MAP_COUNT}" ]; then
    error "vm.max_map_count 设置后仍为 ${current}（< ${MAX_MAP_COUNT}），请以 root 检查内核参数与容器权限"
  fi
  info "vm.max_map_count 已设置为 ${MAX_MAP_COUNT} 并持久化写入 ${MAX_MAP_COUNT_FILE}"
}

info "开始部署 Elasticsearch 9.6.0 3 节点集群（单机多容器演示形态）..."

if ! run_timeout 15 docker image inspect "${IMAGE}" >/dev/null 2>&1; then
  warn "本地未找到镜像 ${IMAGE}，docker compose 将尝试在线拉取；离线环境请先执行 docker load -i elasticsearch-9.6.0.tar"
fi

ensure_max_map_count

# ------------------------------ 拉起容器 -------------------------------------
if ! docker compose up -d; then
  error "docker compose up -d 失败。离线环境请先导入镜像（docker load -i elasticsearch-9.6.0.tar）后重试；排查：docker compose ps -a"
fi

# ------------------------------ 等待容器 healthy ------------------------------
container_healthy() {
  local c="$1" running health
  running="$(run_timeout 10 docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
  health="$(run_timeout 10 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || true)"
  [ "${running}" = "true" ] && [ "${health}" = "healthy" ]
}

for node in "${NODES[@]}"; do
  info "等待节点 ${node} healthy（最多 ${WAIT_TIMEOUT} 秒）..."
  WAIT_START="$(date +%s)"
  until container_healthy "${node}"; do
    if [ $(( $(date +%s) - WAIT_START )) -ge "${WAIT_TIMEOUT}" ]; then
      echo "[ERROR] 节点 ${node} 在 ${WAIT_TIMEOUT} 秒内未就绪，最近日志：" >&2
      run_timeout 15 docker logs --tail 50 "${node}" 2>&1 || true
      error "节点 ${node} 未就绪，请排查：docker compose ps -a && docker logs --tail 100 ${node}"
    fi
    sleep 2
  done
  info "节点 ${node} 已 healthy"
done

# ------------------------------ 等待集群 3 节点就绪 ----------------------------
http_get() {  # $1=路径：优先宿主机 curl 127.0.0.1:9200，无 curl 时退回 docker exec es1
  local path="$1"
  if command -v curl >/dev/null 2>&1; then
    run_timeout 15 curl -fsS --noproxy '*' "http://127.0.0.1:${ES_PORT}${path}" 2>/dev/null
  else
    run_timeout 15 docker exec es1 curl -fsS "http://127.0.0.1:9200${path}" 2>/dev/null
  fi
}

cluster_names_ok() {  # $1=_cat/nodes 输出，校验同时包含 es1/es2/es3
  local out="$1" n
  out="$(printf '%s\n' "${out}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  for n in "${NODES[@]}"; do
    printf '%s\n' "${out}" | grep -qx "${n}" || return 1
  done
  return 0
}

cluster_ready() {  # health 可访问且 status 非 red、number_of_nodes=3、_cat/nodes 含 es1/es2/es3
  local health status nodes_out
  health="$(http_get '/_cluster/health')" || return 1
  status="$(json_string_field "${health}" "status")"
  case "${status}" in
    green|yellow) ;;
    *) return 1 ;;
  esac
  [ "$(json_number_field "${health}" "number_of_nodes")" = "3" ] || return 1
  nodes_out="$(http_get '/_cat/nodes?h=name')" || return 1
  cluster_names_ok "${nodes_out}" || return 1
  return 0
}

info "等待集群就绪（health 非 red、number_of_nodes=3、_cat/nodes 含 es1/es2/es3，最多 ${CLUSTER_TIMEOUT} 秒）..."
CLUSTER_START="$(date +%s)"
while :; do
  if cluster_ready; then
    break
  fi
  if [ $(( $(date +%s) - CLUSTER_START )) -ge "${CLUSTER_TIMEOUT}" ]; then
    echo "[ERROR] 集群在 ${CLUSTER_TIMEOUT} 秒内未就绪，当前状态：" >&2
    echo "----- _cluster/health -----" >&2
    http_get '/_cluster/health?pretty' 2>&1 || true
    echo "----- _cat/nodes -----" >&2
    http_get '/_cat/nodes?v' 2>&1 || true
    echo "----- docker compose ps -a -----" >&2
    run_timeout 15 docker compose ps -a 2>&1 || true
    error "集群未能健康收敛，请检查日志：docker compose logs --tail 100"
  fi
  sleep 3
done
info "集群三节点已就绪：status 非 red、number_of_nodes=3、es1/es2/es3 均已加入"

# ------------------------------ 调用 verify.sh -------------------------------
info "执行 verify.sh 验证三节点、3 主分片 1 副本索引与跨节点读写..."
if ! bash verify.sh; then
  error "verify.sh 校验未通过，详情见上方输出"
fi

# ------------------------------ 部署结果汇总 ---------------------------------
echo "=============================================================="
info "Elasticsearch 9.6.0 3 节点集群部署完成！"
info "宿主机客户端入口：es1=127.0.0.1:${ES_PORT}  es2=127.0.0.1:9202  es3=127.0.0.1:9204"
info "  （均映射到对应容器 HTTP 9200；transport 9300 仅容器网络内通信，不映射宿主机）"
info "容器网络：es-cluster-net；数据卷：es1-data / es2-data / es3-data"
info "容器内地址：es1:9200 / es2:9200 / es3:9200（HTTP）；es1:9300 / es2:9300 / es3:9300（transport）"
info "容器内验证命令："
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'"
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'"
echo "  docker exec es1 curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'"
info "宿主机验证命令："
echo "  curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'"
echo "  curl -fsS 'http://127.0.0.1:9200/_cat/nodes?v'"
info "下一步：bash verify.sh 复验；故障演练见 README.md；清理环境：bash stop-all.sh"
if [ -x "../manage.sh" ]; then
  info "也可使用统一入口：../manage.sh cluster status | verify | node-stop es1 | node-start es1 | stop | upgrade <版本>"
fi
ok "部署完成"
echo "=============================================================="
