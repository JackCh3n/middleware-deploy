#!/usr/bin/env bash
# =============================================================================
# Kibana 9.6.0 一键运维脚本 manage.sh —— 裸机单机 / Docker 单机统一运维入口
#
# 形态：
#   single   裸机单机（01-standalone，systemd 服务 kibana，/opt/kibana + /etc/kibana，
#            默认端口 5601，需要可访问的 Elasticsearch 9.6.0，默认 http://127.0.0.1:9200）
#   docker   Docker 单机（02-docker，容器名 kibana，宿主机 5601，外部网络 es-net）
#            （Kibana 方案支持 single 裸机 / docker 容器，不支持 cluster 形态）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   全局参数 -y/--yes：位置不限，跳过交互确认（docker upgrade 默认要求输入 yes）
#
# 依赖：
#   - single：需要可访问的 Elasticsearch 9.6.0（裸机 ES 默认 http://127.0.0.1:9200；
#     可用 KIBANA_ES_HOSTS 指定地址或集群节点列表，ES 开启安全认证时配置用户名/密码/CA）；
#   - docker：必须先在 elasticsearch/02-docker 启动 Elasticsearch 9.6.0 单机 Docker
#     （容器名/主机名 elasticsearch，网络 es-net，端口 9200，内网演练关闭 security）；
#     本形态复用外部网络 es-net（external: true）访问 http://elasticsearch:9200，
#     部署/升级前会检查 docker network inspect es-net，不存在则明确提示先部署 ES。
#
# 版本：Kibana 9.6.0（官方 Docker 镜像 docker.elastic.co/kibana/kibana:9.6.0，
#       固定 tag，禁止 latest；镜像 Entrypoint=/bin/tini --，Cmd=/usr/local/bin/kibana-docker，
#       User=1000，暴露 5601/tcp，镜像内含 /usr/bin/curl 与 /usr/bin/bash，加载后约 1.68GB）。
#
# 离线部署：有网机器 docker pull && docker save，离线机 docker load -i kibana-9.6.0.tar。
# 验证命令：curl -fsS http://127.0.0.1:5601/api/status
#           docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health
# 注意：日志中可能出现 plugins.securitySolution.threatIntel（找不到
#       .elser-2-elasticsearch 推断端点）、entityAnalytics.migration 等后台 ERROR/WARN，
#       因关闭 ML/推断端点/无认证导致，不影响 /api/status overall level=available，可忽略
#       或后续按需关闭相关功能。
#       内网演练默认连接关闭 security 的 ES；生产必须开启 ES security/TLS/强口令，并在
#       Kibana 配置 ELASTICSEARCH_USERNAME/ELASTICSEARCH_PASSWORD（或 service account token）
#       与 HTTPS 的 ELASTICSEARCH_HOSTS；不要公网暴露 5601/9200，5601 仅运维网段。
# =============================================================================
set -euo pipefail

# ------------------------------ 路径与常量 -----------------------------------
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SINGLE_DIR="${ROOT_DIR}/01-standalone"
DOCKER_DIR="${ROOT_DIR}/02-docker"
DOCKER_COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"

# single 形态提前转发，避免下方 Docker 默认变量覆盖用户传入的 KIBANA_PORT/KIBANA_HOST/KIBANA_VER 等环境变量
FIRST_FORM=""
for arg in "$@"; do
  case "${arg}" in
    -y|--yes) continue ;;
  esac
  FIRST_FORM="${arg}"
  break
done
if [ "${FIRST_FORM}" = "single" ]; then
  SINGLE_ARGS=()
  SINGLE_FORM_REMOVED=0
  for arg in "$@"; do
    case "${arg}" in
      -y|--yes) continue ;;
    esac
    if [ "${SINGLE_FORM_REMOVED}" -eq 0 ] && [ "${arg}" = "single" ]; then
      SINGLE_FORM_REMOVED=1
      continue
    fi
    SINGLE_ARGS+=("${arg}")
  done
  [ -f "${SINGLE_DIR}/manage-local.sh" ] || {
    echo "[ERROR] 未找到 ${SINGLE_DIR}/manage-local.sh" >&2
    exit 1
  }
  exec bash "${SINGLE_DIR}/manage-local.sh" ${SINGLE_ARGS[@]+"${SINGLE_ARGS[@]}"}
fi

KIBANA_VER="9.6.0"                                       # 默认版本（兜底提示用）
KIBANA_IMAGE_REPO="docker.elastic.co/kibana/kibana"      # 官方 Docker 镜像仓库
KIBANA_CONTAINER="kibana"                                # 固定容器名
KIBANA_PORT="5601"                                       # 宿主机/容器 Kibana HTTP 端口
ES_NETWORK="es-net"                                      # 复用 ES 单机 Docker 的外部网络
ES_CONTAINER="elasticsearch"                             # ES 单机 Docker 容器名
ES_INTERNAL_URL="http://elasticsearch:9200"              # 容器内访问 ES 地址
KIBANA_WAIT_TIMEOUT="${KIBANA_WAIT_TIMEOUT:-300}"        # 等待容器 healthy 超时（秒）
KIBANA_API_WAIT_TIMEOUT="${KIBANA_API_WAIT_TIMEOUT:-90}" # healthy 后等待 /api/status available 超时（秒）
COMPOSE_BACKUP=""                                        # upgrade 时记录备份路径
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
  single   裸机单机（01-standalone，systemd 服务 kibana，/opt/kibana + /etc/kibana，
           默认监听 0.0.0.0:5601，需要可访问的 Elasticsearch 9.6.0，默认 http://127.0.0.1:9200）
  docker   Docker 单机（02-docker，容器名 kibana，宿主机 5601，外部网络 es-net）
           （支持 single | docker 两种形态，不支持 cluster）

依赖：
  single：先启动可访问的 Elasticsearch 9.6.0（裸机单机：elasticsearch/01-standalone；
          也可用 KIBANA_ES_HOSTS 指向 ES 集群，ES 启用安全认证时配置 KIBANA_ES_USERNAME/
          KIBANA_ES_PASSWORD/KIBANA_ES_CA_CERT）。
  docker：必须复用 Elasticsearch 9.6.0 单机 Docker 的外部网络 es-net，
          部署/升级前需先启动 ES 单机 Docker（容器名/主机名 elasticsearch，端口 9200）：
            cd ../elasticsearch && ./manage.sh docker deploy
            # 或在仓库根目录：cd elasticsearch && ./manage.sh docker deploy
            # 或直接：cd elasticsearch/02-docker && docker compose up -d

single 形态动作（详细说明见 01-standalone/README.md）：
    deploy                  执行 install-kibana.sh 安装/重装本机 Kibana（需 root）
    status                  查看 systemd 状态、配置摘要、/api/status 与 ES 集群 health
    start | stop | restart  启停 systemd 服务 kibana（start/restart 后等待 /api/status available）
    verify                  systemd active + /api/status available + ES 连通/health
    upgrade <版本>          打印裸机手动升级步骤（不自动执行）
    logs                    跟踪 journald 日志（journalctl -u kibana -n 100 -f）

docker 形态动作矩阵：
  deploy                  部署（检查 es-net → docker compose up -d → 等待容器 kibana
                          healthy（最多 300 秒）→ 校验 /api/status available → 打印访问地址）
  status                  查看状态（compose ps + 容器状态 + 本地镜像 tag + /api/status
                          + 容器内访问 ES _cluster/health + 检查 es-net；异常退出码非 0）
  start | stop | restart  服务启停（docker compose；start/restart 后等待 healthy 并确认
                          /api/status available；stop 不等待）
  verify                  验证（容器 running/healthy + /api/status HTTP 200 且含
                          "level":"available" + 容器内 curl ES 根端点与 _cluster/health 非 red）
  upgrade <版本> [-y]     升级（替换 kibana 服务镜像 tag → 重建容器 → 等待 healthy 与
                          /api/status available；需本地已有目标镜像，默认交互确认）
  logs                    跟踪容器日志（docker compose logs --tail=100 -f，Ctrl+C 退出）
  help                    查看本用法

参数：
  <版本>     形如 9.7.0 或 v9.7.0（也允许 9.7.0-test 后缀；规范化为无 v；docker 对应镜像
             docker.elastic.co/kibana/kibana:9.7.0；升级前需本地已有该镜像/裸机 tarball）
  -y         全局参数，位置不限；跳过 docker upgrade 的交互确认

说明：
  - single 依赖可访问的 ES 9.6.0（默认本机 9200）；docker 依赖 ES 单机 Docker 创建 es-net；
  - 离线部署（single）：把 kibana-9.6.0-linux-x86_64.tar.gz 或 ...-aarch64.tar.gz 放到
    /usr/local/src/ 或 01-standalone/，或设置 KIBANA_TARBALL=/path/...；
    离线部署（docker）：有网机器 docker pull / docker save，离线机 docker load -i kibana-9.6.0.tar；
  - 验证接口：curl -fsS http://127.0.0.1:5601/api/status（overall level=available）；
    容器内联调：docker exec kibana curl -fsS http://elasticsearch:9200/_cluster/health；
  - 浏览器访问：http://<宿主机IP>:5601（5601 仅建议对运维网段开放）；
  - 日志中的 threatIntel/.elser-2-elasticsearch、entityAnalytics.migration 等后台
    ERROR/WARN 因关闭 ML/推断端点/无认证导致，不影响 overall level=available，可忽略。

示例：
  sudo ./manage.sh single deploy           # 裸机单机安装（需 root + ES 已启动）
  ./manage.sh single status                # 裸机 systemd 状态/配置/API/ES 联调
  ./manage.sh single verify                # 裸机单机完整验证
  ./manage.sh single upgrade 9.7.0         # 打印裸机手动升级步骤
  ./manage.sh single logs                  # 跟踪 journald 日志
  ./manage.sh docker deploy                # Docker 部署（需先启动 ES 单机 Docker）
  ./manage.sh docker status                # 查看状态与版本/联调情况
  ./manage.sh docker verify                # Docker 完整验证
  ./manage.sh docker restart               # 重启并等待 healthy + /api/status available
  ./manage.sh docker logs                  # 跟踪容器日志
  ./manage.sh docker upgrade 9.7.0 -y      # 升级（需先 docker load 新镜像）
  ./manage.sh docker upgrade v9.7.0        # 交互确认后升级
  ./manage.sh help                         # 查看本用法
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

require_compose() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker"
  docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限"
  docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose V2（docker compose）"
}

run_timeout() {  # $1=超时秒，其余为命令；避免 docker/curl 在异常环境下长时间卡住
  local sec="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "${sec}" "$@"
  else
    "$@"
  fi
}

normalize_version() {  # 接受 9.7.0 / v9.7.0，输出无 v 的版本号
  local ver="$1"
  printf '%s' "${ver#v}"
}

validate_version() {
  local ver
  ver="$(normalize_version "${1:-}")"
  if ! printf '%s' "${ver}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
    die "版本号格式应为 X.Y.Z（例如 9.7.0 或 v9.7.0），当前输入：${1:-（空）}"
  fi
}

compose_image_tag() {  # $1=compose 文件 $2=服务名，输出 Kibana 镜像 tag
  awk -v svc="$2" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*docker\.elastic\.co\/kibana\/kibana:/ {
      sub(/^.*image:[[:space:]]*docker\.elastic\.co\/kibana\/kibana:/, "")
      sub(/[[:space:]].*$/, "")
      print
      exit
    }
  ' "$1"
}

set_service_image() {  # $1=服务名 $2=新 tag $3=compose 文件（只改对应服务的 Kibana 镜像 tag）
  local svc="$1" tag="$2" file="$3" tmp
  tmp="${file}.tmp$$"
  awk -v svc="${svc}" -v tag="${tag}" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*docker\.elastic\.co\/kibana\/kibana:/ {
      sub(/docker\.elastic\.co\/kibana\/kibana:[^[:space:]]*/, "docker.elastic.co/kibana/kibana:" tag)
    }
    { print }
  ' "${file}" > "${tmp}" && mv "${tmp}" "${file}"
}

backup_compose_file() {  # $1=compose 文件
  local file="$1" bak
  bak="${file}.bak-$(date +%Y%m%d%H%M%S)"
  cp -a "${file}" "${bak}" || die "备份 ${file} 失败"
  COMPOSE_BACKUP="${bak}"
  log_sub "已备份：${bak}"
}

container_brief() {  # $1=容器名：输出 "running/health"
  local c="$1"
  printf '%s/%s' \
    "$(run_timeout 10 docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || echo false)" \
    "$(run_timeout 10 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || echo unknown)"
}

container_ready() {  # $1=容器名：running + healthy
  local c="$1" running health
  running="$(run_timeout 10 docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
  health="$(run_timeout 10 docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || true)"
  [ "${running}" = "true" ] && [ "${health}" = "healthy" ]
}

wait_container_ready() {  # $1=容器名 $2=超时秒
  local c="$1" timeout="${2:-${KIBANA_WAIT_TIMEOUT}}" start now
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

container_image() {  # $1=容器名：输出容器使用的镜像（含 tag），不依赖容器内命令
  local c="${1:-${KIBANA_CONTAINER}}"
  run_timeout 10 docker inspect -f '{{.Config.Image}}' "${c}" 2>/dev/null || true
}

es_network_exists() {  # 检查外部网络 es-net 是否已由 ES 单机 Docker 创建
  run_timeout 15 docker network inspect "${ES_NETWORK}" >/dev/null 2>&1
}

ensure_es_network() {  # 部署/升级前强制检查 es-net 存在
  require_compose
  if ! es_network_exists; then
    die "未找到 Docker 网络 ${ES_NETWORK}。Kibana 方案必须复用 Elasticsearch 单机 Docker 的网络，请先部署 ES 单机 Docker：cd ../elasticsearch && ./manage.sh docker deploy（仓库根目录：cd elasticsearch && ./manage.sh docker deploy；或 cd elasticsearch/02-docker && docker compose up -d）"
  fi
  log_sub "已确认外部网络 ${ES_NETWORK} 存在"
}

kibana_api_status() {  # 获取 /api/status 响应体（优先宿主机 curl，无 curl 时回退容器内 curl）
  if command -v curl >/dev/null 2>&1; then
    run_timeout 15 curl -fsS --max-time 10 --noproxy '*' \
      "http://127.0.0.1:${KIBANA_PORT}/api/status" 2>/dev/null
  else
    run_timeout 15 docker exec "${KIBANA_CONTAINER}" curl -fsS \
      "http://127.0.0.1:${KIBANA_PORT}/api/status" 2>/dev/null
  fi
}

api_status_available() {  # $1=/api/status 响应体：校验 overall level=available（容错空白）
  grep -Eq '"level"[[:space:]]*:[[:space:]]*"available"' <<<"${1:-}"
}

check_api_status() {  # 请求 /api/status，要求 HTTP 200 且返回 available
  local body
  body="$(kibana_api_status)" || return 1
  api_status_available "${body}"
}

ensure_kibana_ready() {  # $1=超时秒：等待容器 running/healthy 且 /api/status available
  local timeout="${1:-${KIBANA_WAIT_TIMEOUT}}" start now
  start="$(date +%s)"
  while :; do
    if container_ready "${KIBANA_CONTAINER}" && check_api_status; then
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待 Kibana 就绪超时（${timeout} 秒，容器状态：$(container_brief "${KIBANA_CONTAINER}")，/api/status 未返回 available）" >&2
      return 1
    fi
    sleep 2
  done
}

container_es_get() {  # $1=路径：在 kibana 容器内 curl http://elasticsearch:9200<路径>
  local path="$1"
  run_timeout 15 docker exec "${KIBANA_CONTAINER}" curl -fsS "${ES_INTERNAL_URL}${path}" 2>/dev/null
}

json_string_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_version_number() {  # 从 ES 根端点 JSON 提取 version.number
  printf '%s' "$1" | grep -oE '"number"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -E 's/.*"([^"]*)"$/\1/' || true
}

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local host_ip
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  ensure_es_network
  log_info "Docker 单机部署：docker compose up -d"
  (cd "${DOCKER_DIR}" && docker compose up -d) \
    || die "docker compose up -d 失败。离线环境请先 docker load -i kibana-9.6.0.tar（见 02-docker/README.md）；并确认已先启动 ES 单机 Docker（${ES_NETWORK} 与 ${ES_CONTAINER} 容器）"
  log_sub "等待容器 ${KIBANA_CONTAINER} healthy（最多 ${KIBANA_WAIT_TIMEOUT} 秒）..."
  wait_container_ready "${KIBANA_CONTAINER}" "${KIBANA_WAIT_TIMEOUT}" \
    || die "容器 ${KIBANA_CONTAINER} 未就绪，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
  log_sub "校验 /api/status overall available（最多 ${KIBANA_API_WAIT_TIMEOUT} 秒）..."
  ensure_kibana_ready "${KIBANA_API_WAIT_TIMEOUT}" \
    || die "容器 ${KIBANA_CONTAINER} 已 healthy 但 /api/status 未返回 available，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
  host_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [ -n "${host_ip}" ] || host_ip="127.0.0.1"
  log_ok "Docker 单机 Kibana 已运行：镜像 $(container_image "${KIBANA_CONTAINER}")，容器状态 $(container_brief "${KIBANA_CONTAINER}")"
  log_sub "浏览器访问：http://${host_ip}:${KIBANA_PORT}（本机可用 http://127.0.0.1:${KIBANA_PORT}/api/status 验证）"
  log_sub "查看状态：./manage.sh docker status ；完整验证：./manage.sh docker verify"
  log_sub "查看日志：docker logs --tail 100 -f ${KIBANA_CONTAINER}（或 cd 02-docker && docker compose logs -f）"
  log_sub "日志中可能出现 threatIntel/.elser-2-elasticsearch、entityAnalytics.migration 等后台 ERROR/WARN，不影响 overall available，可忽略"
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local fail=0 img img_tag compose_tag api_body status es_health
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  (cd "${DOCKER_DIR}" && docker compose ps)

  echo "----- 网络 / 容器状态 / 版本 / /api/status / ES 联调 -----"
  if es_network_exists; then
    echo "网络 ${ES_NETWORK}：存在"
  else
    echo "网络 ${ES_NETWORK}：不存在（请先部署 ES 单机 Docker：cd ../elasticsearch && ./manage.sh docker deploy）"
    fail=1
  fi

  echo "容器 ${KIBANA_CONTAINER} 状态：$(container_brief "${KIBANA_CONTAINER}")（running/health）"
  if ! container_ready "${KIBANA_CONTAINER}"; then
    fail=1
  fi

  compose_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "${KIBANA_CONTAINER}" 2>/dev/null || true)"
  img="$(container_image "${KIBANA_CONTAINER}")"
  if [ -n "${img}" ]; then
    img_tag="${img##*:}"
    echo "Kibana 镜像：${img}（版本 tag：${img_tag:-未知}）"
  else
    echo "Kibana 镜像：未知（容器不存在或未运行；compose 配置镜像：${KIBANA_IMAGE_REPO}:${compose_tag:-${KIBANA_VER}}）"
    fail=1
  fi

  if api_body="$(kibana_api_status)"; then
    printf '%s\n' "${api_body}"
    if ! api_status_available "${api_body}"; then
      echo "Kibana /api/status 未返回 overall level=available"
      fail=1
    fi
  else
    echo "Kibana /api/status 访问失败（http://127.0.0.1:${KIBANA_PORT}/api/status）"
    fail=1
  fi

  if es_health="$(container_es_get '/_cluster/health')"; then
    printf '%s\n' "${es_health}"
    status="$(json_string_field "${es_health}" "status")"
    case "${status}" in
      green|yellow) ;;
      *) echo "Elasticsearch 集群 health 异常：${status:-未知}"; fail=1 ;;
    esac
  else
    echo "容器内访问 ${ES_INTERNAL_URL}/_cluster/health 失败（请确认 ${ES_CONTAINER} 容器运行且同处 ${ES_NETWORK} 网络）"
    fail=1
  fi

  if [ "${fail}" -eq 1 ]; then
    die "Docker 单机 Kibana 未运行或状态异常（排查：docker compose ps -a && docker logs --tail 100 ${KIBANA_CONTAINER}）"
  fi
  log_ok "Docker 单机 Kibana 运行正常"
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=start|stop|restart
  local action="$1"
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  if [ "${action}" != "stop" ]; then
    ensure_es_network
  fi
  log_info "Docker 单机操作：docker compose ${action}"
  (cd "${DOCKER_DIR}" && docker compose "${action}") \
    || die "docker compose ${action} 失败（排查：cd 02-docker && docker compose ps -a && docker logs --tail 100 ${KIBANA_CONTAINER}）"
  if [ "${action}" != "stop" ]; then
    log_sub "等待容器 ${KIBANA_CONTAINER} healthy（最多 ${KIBANA_WAIT_TIMEOUT} 秒）..."
    wait_container_ready "${KIBANA_CONTAINER}" "${KIBANA_WAIT_TIMEOUT}" \
      || die "容器 ${KIBANA_CONTAINER} 未就绪，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
    log_sub "校验 /api/status overall available（最多 ${KIBANA_API_WAIT_TIMEOUT} 秒）..."
    ensure_kibana_ready "${KIBANA_API_WAIT_TIMEOUT}" \
      || die "容器 ${KIBANA_CONTAINER} 已 healthy 但 /api/status 未返回 available，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
  fi
  log_ok "docker compose ${action} 完成"
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local api_body es_root es_health status ver
  require_compose
  log_info "Docker 单机验证：容器 healthy + /api/status + 容器内访问 ES"
  container_ready "${KIBANA_CONTAINER}" \
    || die "容器 ${KIBANA_CONTAINER} 不在 running/healthy 状态（当前：$(container_brief "${KIBANA_CONTAINER}")）"

  api_body="$(kibana_api_status)" \
    || die "无法访问 http://127.0.0.1:${KIBANA_PORT}/api/status（或 HTTP 状态码非 200）"
  printf '%s\n' "${api_body}"
  api_status_available "${api_body}" \
    || die "Kibana /api/status 未返回 overall level=available"
  log_sub "/api/status HTTP 200 且包含 level=available"

  es_root="$(container_es_get '/')" \
    || die "容器 ${KIBANA_CONTAINER} 无法访问 ${ES_INTERNAL_URL}/（请确认 ${ES_NETWORK} 存在、${ES_CONTAINER} 容器运行中且网络连通）"
  ver="$(json_version_number "${es_root}")"
  log_sub "容器内访问 ES 根端点成功（Elasticsearch 版本：${ver:-未知}）"

  es_health="$(container_es_get '/_cluster/health')" \
    || die "容器 ${KIBANA_CONTAINER} 无法访问 ${ES_INTERNAL_URL}/_cluster/health"
  printf '%s\n' "${es_health}"
  status="$(json_string_field "${es_health}" "status")"
  case "${status}" in
    green|yellow) ;;
    *) die "Elasticsearch 集群 health 异常：${status:-未知}（要求非 red）" ;;
  esac
  log_sub "ES 集群 health：${status}（非 red）"

  log_ok "Docker 单机 Kibana 验证通过（容器 healthy / /api/status overall available / 容器到 ES 网络连通 / ES health ${status}）"
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {
  local ver="$1"
  [ -n "${ver}" ] || die "用法：./manage.sh docker upgrade <版本> [-y]，例如：./manage.sh docker upgrade 9.7.0"
  validate_version "${ver}"
  ver="$(normalize_version "${ver}")"
  upgrade_docker "${ver}"
}

check_new_image() {  # $1=目标版本号（无 v）
  local tag="$1"
  run_timeout 15 docker image inspect "${KIBANA_IMAGE_REPO}:${tag}" >/dev/null 2>&1 \
    || die "本地未找到镜像 ${KIBANA_IMAGE_REPO}:${tag}。离线环境请先在有网机器执行 docker pull ${KIBANA_IMAGE_REPO}:${tag} && docker save -o kibana-${tag}.tar ${KIBANA_IMAGE_REPO}:${tag}，拷贝到本机后执行 docker load -i kibana-${tag}.tar，再重试升级"
}

upgrade_docker() {  # $1=目标 tag（无 v）
  local tag="$1" cur_tag
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "${KIBANA_CONTAINER}")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 ${KIBANA_CONTAINER} 服务镜像 tag"
  check_new_image "${tag}"
  ensure_es_network
  if [ "${cur_tag}" = "${tag}" ]; then
    log_warn "当前 compose 镜像已是 ${KIBANA_IMAGE_REPO}:${tag}，仍将按确认结果重建容器"
  fi
  confirm_danger "将 Docker 单机 Kibana 由 ${KIBANA_IMAGE_REPO}:${cur_tag} 升级到 ${KIBANA_IMAGE_REPO}:${tag}（服务短暂中断；请先确认 Elasticsearch 集群健康且版本与目标 Kibana 兼容）" || exit 1
  log_info "Docker 单机升级：${KIBANA_IMAGE_REPO}:${cur_tag} -> ${tag}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  set_service_image "${KIBANA_CONTAINER}" "${tag}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "${KIBANA_CONTAINER}")" = "${tag}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "重建容器：docker compose up -d --no-deps --force-recreate ${KIBANA_CONTAINER}"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps --force-recreate "${KIBANA_CONTAINER}") \
    || die "docker compose 重建容器失败"
  log_sub "等待容器 ${KIBANA_CONTAINER} healthy（最多 ${KIBANA_WAIT_TIMEOUT} 秒）..."
  wait_container_ready "${KIBANA_CONTAINER}" "${KIBANA_WAIT_TIMEOUT}" \
    || die "升级后容器 ${KIBANA_CONTAINER} 未就绪，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
  log_sub "校验 /api/status overall available（最多 ${KIBANA_API_WAIT_TIMEOUT} 秒）..."
  ensure_kibana_ready "${KIBANA_API_WAIT_TIMEOUT}" \
    || die "升级后容器 ${KIBANA_CONTAINER} 已 healthy 但 /api/status 未返回 available，请查看日志：docker logs --tail 100 ${KIBANA_CONTAINER}"
  log_ok "Docker 单机 Kibana 升级完成，镜像 tag：${KIBANA_IMAGE_REPO}:${tag}"
  log_warn "版本兼容性：升级前请确认 Elasticsearch 集群健康（curl -fsS http://127.0.0.1:9200/_cluster/health）且版本匹配；Kibana 9.x 遵循 Elastic 官方版本兼容规则（通常要求同主版本，Kibana 版本不应高于所连接的 Elasticsearch 版本，具体以官方兼容矩阵为准），建议先升级 Elasticsearch 再升级 Kibana。"
  log_warn "回滚方式：恢复备份 ${COMPOSE_BACKUP} 覆盖 ${DOCKER_COMPOSE_FILE}，执行 (cd ${DOCKER_DIR} && docker compose up -d --no-deps --force-recreate ${KIBANA_CONTAINER})；旧镜像 ${KIBANA_IMAGE_REPO}:${cur_tag} 需仍在本地。"
}

# ------------------------------ 动作：logs ------------------------------------
do_logs() {
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  log_info "跟踪容器日志：docker compose logs --tail=100 -f（Ctrl+C 退出）"
  (cd "${DOCKER_DIR}" && docker compose logs --tail=100 -f)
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
  docker) ;;
  *)
    echo "[ERROR] 未知形态：${FORM}（Kibana 方案支持 single | docker 形态，用法：./manage.sh <形态> <动作>）" >&2
    usage >&2
    exit 1
    ;;
esac
if [ "$#" -gt 0 ]; then shift; fi
if [ "$#" -gt 0 ]; then shift; fi
ARG1="${1:-}"

case "${ACTION}" in
  deploy)  log_info "开始动作：docker deploy";  do_deploy ;;
  status)  log_info "开始动作：docker status";  do_status ;;
  start|stop|restart)
           log_info "开始动作：docker ${ACTION}"; do_service "${ACTION}" ;;
  verify)  log_info "开始动作：docker verify";  do_verify ;;
  upgrade) log_info "开始动作：docker upgrade ${ARG1}"; do_upgrade "${ARG1}" ;;
  logs)    log_info "开始动作：docker logs"; do_logs ;;
  help|-h|--help)
           usage
           exit 0
           ;;
  "")
           echo "[ERROR] 缺少动作：请指定 <动作>（可选 deploy | status | start | stop | restart | verify | upgrade | logs）" >&2
           usage >&2
           exit 1
           ;;
  *)
           die "未知动作：${ACTION}（执行 ./manage.sh help 查看用法）"
           ;;
esac
