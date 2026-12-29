#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 一键运维脚本 manage.sh —— 三种部署形态统一运维入口
#
# 形态：
#   single   裸机单机（01-standalone，systemd 服务 elasticsearch，/opt/elasticsearch + /etc/elasticsearch）
#   docker   Docker 单机（02-docker，容器名 elasticsearch，宿主机 9200，网络 es-net）
#   cluster  3 节点集群（03-cluster，es1/es2/es3，宿主机 9200/9202/9204，网络 es-cluster-net）
#   cluster-binary  3 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   全局参数 -y：跳过交互确认（破坏性动作 upgrade 默认要求输入 yes）
#
# 版本：Elasticsearch 9.6.0（官方 tarball 自带 JDK；Docker 镜像
#       docker.elastic.co/elasticsearch/elasticsearch:9.6.0）
# 安全模式：
#   - single 裸机单机默认 secure（HTTP TLS + transport TLS + 强口令），安装脚本生成自签 CA/证书
#     并设置 elastic / kibana_system 强密码（凭据 /etc/elasticsearch/credentials.env，0600 root）；
#     可在部署时设置 ES_SECURITY_MODE=insecure，或安装后用 single security secure|insecure 切换；
#   - docker / cluster / cluster-binary 仍为内网演练默认关闭 security（xpack.security.enabled=false），
#     生产必须启用认证/TLS/强口令并限制来源。宿主机需 vm.max_map_count >= 262144。
# =============================================================================
set -euo pipefail

# ------------------------------ 路径与常量 -----------------------------------
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
# cluster-binary 裸机集群形态委托给 04-cluster-binary/manage-local.sh（仅操作本机节点）
if [ "${1:-}" = "cluster-binary" ]; then
  shift
  exec bash "${ROOT_DIR}/04-cluster-binary/manage-local.sh" ${1+"$@"}
fi
# 兼容两种放置方式：仓库目录（manage.sh 与 01-standalone/ 同级）或平铺目录（所有脚本与 manage.sh 放在同一目录）
if [ -d "${ROOT_DIR}/01-standalone" ]; then
  SINGLE_DIR="${ROOT_DIR}/01-standalone"
elif [ -f "${ROOT_DIR}/install-elasticsearch.sh" ] || [ -f "${ROOT_DIR}/security-mode.sh" ]; then
  SINGLE_DIR="${ROOT_DIR}"
else
  SINGLE_DIR="${ROOT_DIR}/01-standalone"
fi
DOCKER_DIR="${ROOT_DIR}/02-docker"
CLUSTER_DIR="${ROOT_DIR}/03-cluster"
DOCKER_COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"
CLUSTER_COMPOSE_FILE="${CLUSTER_DIR}/docker-compose.yml"

ES_VER="9.6.0"
ES_IMAGE_REPO="docker.elastic.co/elasticsearch/elasticsearch"
ES_PORT="9200"                                       # 单机/Docker/es1 宿主机 HTTP 端口
SINGLE_HOME="/opt/elasticsearch"                     # 裸机安装目录
SINGLE_URL="http://127.0.0.1:9200"                   # 裸机/Docker 单机客户端地址
SINGLE_CONF_FILE="/etc/elasticsearch/elasticsearch.yml"
SINGLE_SECURITY_ENV="/etc/elasticsearch/security.env"
SINGLE_CREDENTIALS_ENV="/etc/elasticsearch/credentials.env"
SINGLE_SECURITY_MODE="insecure"
SINGLE_SECURITY_LOADED=0
SINGLE_SCHEME="http"
SINGLE_CA_CERT=""
SINGLE_AUTH_USER=""
SINGLE_AUTH_PASS=""
CLUSTER_NODES=(es1 es2 es3)
CLUSTER_PORTS=(9200 9202 9204)                       # 与 CLUSTER_NODES 对应的宿主机端口
NODE_WAIT_TIMEOUT="${NODE_WAIT_TIMEOUT:-240}"        # 单节点等待 healthy 超时（秒）
CLUSTER_WAIT_TIMEOUT="${CLUSTER_WAIT_TIMEOUT:-240}"  # 等待集群 3 节点收敛超时（秒）
MAX_MAP_COUNT="262144"                               # Elasticsearch 要求的 vm.max_map_count
MAX_MAP_COUNT_FILE="/etc/sysctl.d/99-elasticsearch.conf"
VERIFY_INDEX=""                                      # verify 测试索引（trap 清理）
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
  single   裸机单机（01-standalone，systemd 服务 elasticsearch，/opt/elasticsearch + /etc/elasticsearch）
  docker   Docker 单机（02-docker，容器名 elasticsearch，宿主机 9200，网络 es-net）
  cluster  3 节点集群（03-cluster，es1/es2/es3，宿主机 9200/9202/9204，网络 es-cluster-net）
  cluster-binary  3 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）

动作矩阵：
  三形态通用（cluster-binary 见子目录 manage-local.sh）：
    deploy                  部署（single=执行 install-elasticsearch.sh，需 root；
                            docker=compose up -d + 检查/设置 vm.max_map_count + 等待 healthy + 打印版本；
                            cluster=执行 03-cluster/deploy.sh 一键组网 + 校验，含 sysctl 检查）
    status                  查看状态（single=systemctl+curl 根端点/版本+health+_cat/indices；
                            docker=compose ps+容器 healthy+curl 版本+health；
                            cluster=三节点容器状态+_cat/nodes+health）
    start | stop | restart  服务启停（single=systemctl；docker/cluster=docker compose；
                            start/restart 后等待 healthy，cluster 还需等待 3 节点集群就绪）
    verify                  验证（single=systemd + curl 版本/health + 索引建/写/读/删；
                            docker=容器 healthy + curl + 索引建/写/读/删；
                            cluster=执行 03-cluster/verify.sh）
  仅 single：
    security <secure|insecure|status>
                            安全模式切换/查看（secure=HTTP/transport TLS + 强口令，默认；
                            insecure=无认证/明文 HTTP，仅隔离内网/测试；安装时亦可用
                            ES_SECURITY_MODE=secure|insecure 指定）
  仅 cluster：
    node-stop <节点>        单节点停机（故障演练，节点取值 es1|es2|es3）
    node-start <节点>       单节点恢复并等待 healthy + 集群恢复 3 节点
  升级：
    upgrade <版本> [-y]     single=打印手动升级步骤（不自动执行）；
                            docker=替换镜像 tag + 重建容器 + 等待 healthy；
                            cluster=按 es1 -> es2 -> es3 逐节点滚动重建

参数：
  <版本>     形如 9.7.0 或 v9.7.0（规范化为无 v，对应镜像
             docker.elastic.co/elasticsearch/elasticsearch:9.7.0；需本地已有镜像）
  -y         全局参数，位置不限；跳过交互确认

说明：
  宿主机需 vm.max_map_count >= 262144；Docker 相关部署/启动/升级入口会自动检查并设置，
  持久化写入 /etc/sysctl.d/99-elasticsearch.conf；权限不足会报错提示以 root 处理。

示例：
  ./manage.sh single deploy                 # 裸机一键安装（需 root；默认 secure TLS+强口令）
  sudo ES_SECURITY_MODE=insecure ./manage.sh single deploy  # 裸机安装为无认证明文 HTTP（仅测试）
  ./manage.sh single status                 # 裸机状态（自动适配 secure HTTPS/认证与 insecure HTTP）
  ./manage.sh single verify                 # 裸机验证（自动适配当前安全模式）
  sudo ./manage.sh single security status   # 查看当前安全模式/证书/凭据路径
  sudo ./manage.sh single security insecure # 切换为无认证、明文 HTTP（仅隔离内网/测试）
  sudo ./manage.sh single security secure   # 切换为 TLS + 强口令（生成/复用证书与强密码）
  ./manage.sh docker deploy                 # Docker 单机启动
  ./manage.sh docker verify                 # 容器 healthy + 索引读写验证
  ./manage.sh cluster deploy                # 一键拉起 3 节点集群 + 校验
  ./manage.sh cluster verify                # 3 节点 / 3 分片 1 副本 / 跨节点读写
  ./manage.sh cluster node-stop es1         # 故障演练：停 es1
  ./manage.sh cluster node-start es1        # 恢复 es1 并等待 3 节点就绪
  ./manage.sh cluster upgrade 9.7.0 -y      # 滚动升级三节点（需先 docker load 新镜像）
  ./manage.sh docker upgrade v9.7.0         # Docker 单机换镜像升级（需确认或 -y）
  ./manage.sh single upgrade 9.7.0          # 打印裸机手动升级步骤
  sudo ES_CLUSTER_NODES="es1=IP1,es2=IP2,es3=IP3" ./manage.sh cluster-binary deploy  # 裸机二进制每台执行一次
  ./manage.sh cluster-binary verify          # 裸机二进制集群 3 节点验证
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

run_timeout() {  # $1=超时秒，其余为命令；避免 docker exec/curl 在异常环境下长时间卡住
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

validate_node() {
  case "${1:-}" in
    es1|es2|es3) ;;
    *) die "节点参数无效：${1:-（空）}，可选 es1 | es2 | es3" ;;
  esac
}

ensure_max_map_count() {  # 检查/设置宿主机 vm.max_map_count >= 262144 并持久化
  local current
  current="$(sysctl -n vm.max_map_count 2>/dev/null || cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -ge "${MAX_MAP_COUNT}" ]; then
    log_sub "vm.max_map_count=${current}（>= ${MAX_MAP_COUNT}）检查通过"
    return 0
  fi
  log_info "vm.max_map_count=${current} 低于 ${MAX_MAP_COUNT}，尝试 sysctl -w 设置并持久化到 ${MAX_MAP_COUNT_FILE}..."
  if ! sysctl -w "vm.max_map_count=${MAX_MAP_COUNT}" >/dev/null 2>&1; then
    die "无法自动设置 vm.max_map_count（当前 ${current}，需要 ${MAX_MAP_COUNT}）：权限不足或内核只读。请以 root 执行：sysctl -w vm.max_map_count=${MAX_MAP_COUNT} && echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}，或联系管理员处理"
  fi
  if ! mkdir -p /etc/sysctl.d; then
    die "无法创建 /etc/sysctl.d，无法持久化 vm.max_map_count；请以 root 处理"
  fi
  if ! printf 'vm.max_map_count=%s\n' "${MAX_MAP_COUNT}" > "${MAX_MAP_COUNT_FILE}"; then
    die "已临时设置 vm.max_map_count，但无法写入 ${MAX_MAP_COUNT_FILE}；请以 root 执行：echo 'vm.max_map_count=${MAX_MAP_COUNT}' > ${MAX_MAP_COUNT_FILE}"
  fi
  chmod 0644 "${MAX_MAP_COUNT_FILE}" 2>/dev/null || true
  current="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
  case "${current}" in ''|*[!0-9]*) current=0 ;; esac
  if [ "${current}" -lt "${MAX_MAP_COUNT}" ]; then
    die "vm.max_map_count 设置后仍为 ${current}（< ${MAX_MAP_COUNT}），请以 root 检查内核参数与容器权限"
  fi
  log_ok "vm.max_map_count 已设置为 ${MAX_MAP_COUNT} 并持久化到 ${MAX_MAP_COUNT_FILE}"
}

json_string_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_number_field() {  # $1=单行 JSON $2=字段名
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n 1
}

json_version_number() {  # 从根端点 JSON 提取 version.number
  printf '%s' "$1" | grep -oE '"number"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 \
    | sed -E 's/.*"([^"]*)"$/\1/' || true
}

compose_image_tag() {  # $1=compose 文件 $2=服务名，输出 ES 镜像 tag
  awk -v svc="$2" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*docker\.elastic\.co\/elasticsearch\/elasticsearch:/ {
      sub(/^.*image:[[:space:]]*docker\.elastic\.co\/elasticsearch\/elasticsearch:/, "")
      sub(/[[:space:]].*$/, "")
      print
      exit
    }
  ' "$1"
}

set_service_image() {  # $1=服务名 $2=新 tag $3=compose 文件（只改对应服务的 ES 镜像 tag）
  local svc="$1" tag="$2" file="$3" tmp
  tmp="${file}.tmp$$"
  awk -v svc="${svc}" -v tag="${tag}" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*docker\.elastic\.co\/elasticsearch\/elasticsearch:/ {
      sub(/docker\.elastic\.co\/elasticsearch\/elasticsearch:[^[:space:]]*/, "docker.elastic.co/elasticsearch/elasticsearch:" tag)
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

single_load_security() {  # 解析 /etc/elasticsearch 安全模式、凭据与 CA（single 形态使用）
  [ "${SINGLE_SECURITY_LOADED}" -eq 1 ] && return 0
  local conf_host="" conf_port="" env_mode="" env_ca="" saved_user="" saved_pass="" probe_host=""
  if [ -f "${SINGLE_CONF_FILE}" ]; then
    conf_host="$(sed -n 's/^network\.host:[[:space:]]*//p' "${SINGLE_CONF_FILE}" | head -n 1 | tr -d '\r' \
      | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" || true)"
    conf_port="$(sed -n 's/^http\.port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "${SINGLE_CONF_FILE}" | head -n 1 | tr -d '\r' || true)"
  fi
  if [ -f "${SINGLE_SECURITY_ENV}" ]; then
    env_mode="$(sed -n 's/^ES_SECURITY_MODE=//p' "${SINGLE_SECURITY_ENV}" | head -n 1 | tr -d "'\"\r" || true)"
    env_ca="$(sed -n 's/^ES_HTTP_CA_CERT=//p' "${SINGLE_SECURITY_ENV}" | head -n 1 | tr -d "'\"\r" || true)"
  fi
  if [ -z "${env_mode}" ] && [ -f "${SINGLE_CONF_FILE}" ]; then
    if grep -Eq '^[[:space:]]*xpack\.security\.enabled:[[:space:]]*true' "${SINGLE_CONF_FILE}"; then
      env_mode="secure"
    else
      env_mode="insecure"
    fi
  fi
  env_mode="${env_mode:-insecure}"
  case "${conf_host}" in
    0.0.0.0|"") probe_host="127.0.0.1" ;;
    *)          probe_host="${conf_host}" ;;
  esac
  local port="${conf_port:-9200}"
  case "${env_mode}" in
    secure)
      SINGLE_SECURITY_MODE="secure"
      SINGLE_SCHEME="https"
      SINGLE_CA_CERT="${env_ca:-/etc/elasticsearch/certs/ca.crt}"
      if [ -f "${SINGLE_CREDENTIALS_ENV}" ]; then
        saved_user="$(sed -n 's/^ES_ELASTIC_USER=//p' "${SINGLE_CREDENTIALS_ENV}" | head -n 1 | tr -d "'\"\r" || true)"
        saved_pass="$(sed -n 's/^ES_ELASTIC_PASSWORD=//p' "${SINGLE_CREDENTIALS_ENV}" | head -n 1 | tr -d "'\"\r" || true)"
      fi
      SINGLE_AUTH_USER="${saved_user:-elastic}"
      SINGLE_AUTH_PASS="${saved_pass}"
      [ "$(id -u)" -eq 0 ] || die "single secure 模式（TLS + 强口令）需要读取 /etc/elasticsearch 下的凭据与 CA 证书，请使用 sudo 执行"
      [ -n "${SINGLE_AUTH_PASS}" ] || die "未找到 Elasticsearch elastic 凭据：${SINGLE_CREDENTIALS_ENV}（请确认已按默认 secure 模式安装，或执行 sudo ./manage.sh single security secure）"
      [ -f "${SINGLE_CA_CERT}" ] || die "未找到 Elasticsearch CA 证书：${SINGLE_CA_CERT}"
      ;;
    *)
      SINGLE_SECURITY_MODE="insecure"
      SINGLE_SCHEME="http"
      SINGLE_CA_CERT=""
      SINGLE_AUTH_USER=""
      SINGLE_AUTH_PASS=""
      ;;
  esac
  [ -n "${probe_host}" ] || probe_host="127.0.0.1"
  SINGLE_URL="${SINGLE_SCHEME}://${probe_host}:${port}"
  SINGLE_SECURITY_LOADED=1
}

single_http_get() {  # $1=路径，裸机单机 curl（自动适配 secure HTTPS+认证 / insecure HTTP）
  single_load_security
  local -a opts=(--noproxy '*')
  if [ -n "${SINGLE_CA_CERT}" ]; then
    opts+=(--cacert "${SINGLE_CA_CERT}")
  fi
  if [ -n "${SINGLE_AUTH_USER}" ]; then
    opts+=(--user "${SINGLE_AUTH_USER}:${SINGLE_AUTH_PASS}")
  fi
  run_timeout 15 curl -fsS "${opts[@]}" "${SINGLE_URL}$1" 2>/dev/null
}

single_curl() {  # $1=方法 $2=路径 $3=可选 JSON body（自动适配 secure/insecure）
  single_load_security
  local method="$1" path="$2" body="${3:-}"
  local -a opts=(--noproxy '*')
  if [ -n "${SINGLE_CA_CERT}" ]; then
    opts+=(--cacert "${SINGLE_CA_CERT}")
  fi
  if [ -n "${SINGLE_AUTH_USER}" ]; then
    opts+=(--user "${SINGLE_AUTH_USER}:${SINGLE_AUTH_PASS}")
  fi
  if [ -n "${body}" ]; then
    run_timeout 20 curl -fsS "${opts[@]}" -X "${method}" -H 'Content-Type: application/json' \
      -d "${body}" "${SINGLE_URL}${path}"
  else
    run_timeout 20 curl -fsS "${opts[@]}" -X "${method}" "${SINGLE_URL}${path}"
  fi
}

docker_http_get() {  # $1=路径；宿主机有 curl 用 127.0.0.1:9200，否则 docker exec elasticsearch curl
  local path="$1"
  if command -v curl >/dev/null 2>&1; then
    run_timeout 15 curl -fsS --noproxy '*' "http://127.0.0.1:${ES_PORT}${path}" 2>/dev/null
  else
    run_timeout 15 docker exec elasticsearch curl -fsS "http://127.0.0.1:9200${path}" 2>/dev/null
  fi
}

docker_curl() {  # $1=方法 $2=路径 $3=可选 JSON body
  local method="$1" path="$2" body="${3:-}"
  if command -v curl >/dev/null 2>&1; then
    if [ -n "${body}" ]; then
      run_timeout 20 curl -fsS --noproxy '*' -X "${method}" -H 'Content-Type: application/json' \
        -d "${body}" "http://127.0.0.1:${ES_PORT}${path}"
    else
      run_timeout 20 curl -fsS --noproxy '*' -X "${method}" "http://127.0.0.1:${ES_PORT}${path}"
    fi
  else
    if [ -n "${body}" ]; then
      run_timeout 20 docker exec elasticsearch curl -fsS -X "${method}" -H 'Content-Type: application/json' \
        -d "${body}" "http://127.0.0.1:9200${path}"
    else
      run_timeout 20 docker exec elasticsearch curl -fsS -X "${method}" "http://127.0.0.1:9200${path}"
    fi
  fi
}

cluster_http_get() {  # $1=路径：依次尝试宿主机 9200/9202/9204，处理单节点未恢复的暂时失败
  local path="$1" port out n
  if command -v curl >/dev/null 2>&1; then
    for port in "${CLUSTER_PORTS[@]}"; do
      if out="$(run_timeout 10 curl -fsS --noproxy '*' "http://127.0.0.1:${port}${path}" 2>/dev/null)"; then
        printf '%s' "${out}"
        return 0
      fi
    done
    return 1
  fi
  for n in "${CLUSTER_NODES[@]}"; do
    if container_ready "${n}"; then
      if out="$(run_timeout 10 docker exec "${n}" curl -fsS "http://127.0.0.1:9200${path}" 2>/dev/null)"; then
        printf '%s' "${out}"
        return 0
      fi
    fi
  done
  return 1
}

cluster_names_ok() {  # $1=_cat/nodes 输出，校验包含 es1/es2/es3
  local out="$1" n
  out="$(printf '%s\n' "${out}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  for n in "${CLUSTER_NODES[@]}"; do
    printf '%s\n' "${out}" | grep -qx "${n}" || return 1
  done
  return 0
}

cluster_ready() {  # 3 容器 healthy + health 非 red + number_of_nodes=3 + _cat/nodes 含三节点
  local n health status nodes_out
  for n in "${CLUSTER_NODES[@]}"; do
    container_ready "${n}" || return 1
  done
  health="$(cluster_http_get '/_cluster/health')" || return 1
  status="$(json_string_field "${health}" "status")"
  case "${status}" in
    green|yellow) ;;
    *) return 1 ;;
  esac
  [ "$(json_number_field "${health}" "number_of_nodes")" = "3" ] || return 1
  nodes_out="$(cluster_http_get '/_cat/nodes?h=name')" || return 1
  cluster_names_ok "${nodes_out}" || return 1
  return 0
}

wait_cluster_nodes() {  # $1=超时秒；等待集群恢复 3 节点（查询失败自动重试）
  local timeout="${1:-${CLUSTER_WAIT_TIMEOUT}}" start now
  start="$(date +%s)"
  while :; do
    if cluster_ready; then
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      echo "[WARN] 等待 Elasticsearch 集群恢复 3 节点超时（${timeout} 秒，要求 3 容器 healthy、health 非 red、number_of_nodes=3 且 _cat/nodes 含 es1/es2/es3）" >&2
      return 1
    fi
    sleep 3
  done
}

single_ready() {  # systemd active + health green/yellow
  local health status
  systemctl is-active --quiet elasticsearch 2>/dev/null || return 1
  health="$(single_http_get '/_cluster/health' 2>/dev/null)" || return 1
  status="$(json_string_field "${health}" "status")"
  case "${status}" in
    green|yellow) return 0 ;;
    *) return 1 ;;
  esac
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
      echo "[WARN] 等待 Elasticsearch 服务就绪超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 2
  done
}

cleanup_verify_index() {  # verify 失败时尽力清理测试索引
  if [ -n "${VERIFY_INDEX}" ]; then
    case "${VERIFY_FORM}" in
      single)
        single_curl DELETE "/${VERIFY_INDEX}" >/dev/null 2>&1 || true
        ;;
      docker)
        docker_curl DELETE "/${VERIFY_INDEX}" >/dev/null 2>&1 || true
        ;;
    esac
    VERIFY_INDEX=""
  fi
  return 0
}
trap cleanup_verify_index EXIT

# ------------------------------ 动作：security ---------------------------------
do_security() {
  local action="${1:-}"
  require_root
  [ -f "${SINGLE_DIR}/security-mode.sh" ] || die "未找到 ${SINGLE_DIR}/security-mode.sh"
  log_info "裸机单机安全模式操作：${action:-（空）}"
  bash "${SINGLE_DIR}/security-mode.sh" "${action}"
}

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local form="$1" version="" info_body
  case "${form}" in
    single)
      require_root
      [ -f "${SINGLE_DIR}/install-elasticsearch.sh" ] || die "未找到 ${SINGLE_DIR}/install-elasticsearch.sh"
      log_info "裸机单机部署：执行 ${SINGLE_DIR}/install-elasticsearch.sh"
      bash "${SINGLE_DIR}/install-elasticsearch.sh"
      log_ok "裸机单机 Elasticsearch 部署完成"
      ;;
    docker)
      require_compose
      [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
      ensure_max_map_count
      log_info "Docker 单机部署：docker compose up -d"
      if ! (cd "${DOCKER_DIR}" && docker compose up -d); then
        die "docker compose up -d 失败。离线环境请先 docker load -i elasticsearch-9.6.0.tar（见 02-docker/README.md）；排查：docker compose ps -a && docker logs --tail 100 elasticsearch"
      fi
      log_sub "等待容器 elasticsearch healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
      wait_container_ready "elasticsearch" "${NODE_WAIT_TIMEOUT}" \
        || die "容器 elasticsearch 未就绪，请查看日志：docker logs --tail 100 elasticsearch"
      info_body="$(docker_http_get '/')" || die "容器已 healthy 但访问 127.0.0.1:9200 根端点失败"
      version="$(json_version_number "${info_body}")"
      log_ok "Docker 单机 Elasticsearch 已运行：版本 ${version:-未知}"
      ;;
    cluster)
      require_compose
      [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
      log_info "3 节点集群部署：执行 ${CLUSTER_DIR}/deploy.sh（内含 vm.max_map_count 检查）"
      ensure_max_map_count
      bash "${CLUSTER_DIR}/deploy.sh"
      log_ok "3 节点集群部署完成"
      ;;
  esac
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local form="$1" fail=0 n info_body health nodes_out ver status
  case "${form}" in
    single)
      require_root
      [ -x "${SINGLE_HOME}/bin/elasticsearch" ] || die "未找到 ${SINGLE_HOME}/bin/elasticsearch（裸机未安装 Elasticsearch）"
      single_load_security
      systemctl status elasticsearch --no-pager -l 2>&1 || fail=1
      echo "----- 版本 / health / _cat/indices -----"
      echo "安全模式：${SINGLE_SECURITY_MODE}（${SINGLE_URL}）"
      if [ "${SINGLE_SECURITY_MODE}" = "secure" ]; then
        echo "CA 证书：${SINGLE_CA_CERT}；凭据文件：${SINGLE_CREDENTIALS_ENV}"
      fi
      if info_body="$(single_http_get '/')"; then
        ver="$(json_version_number "${info_body}")"
        echo "Elasticsearch 版本：${ver:-未知}"
        [ -n "${ver}" ] || fail=1
      else
        echo "根端点 ${SINGLE_URL}/ 访问失败"
        fail=1
      fi
      if health="$(single_http_get '/_cluster/health')"; then
        printf '%s\n' "${health}"
        status="$(json_string_field "${health}" "status")"
        case "${status}" in
          green|yellow) ;;
          *) echo "集群 health 异常：${status:-未知}"; fail=1 ;;
        esac
      else
        echo "集群 health 查询失败"
        fail=1
      fi
      if ! single_http_get '/_cat/indices?v'; then
        echo "_cat/indices 查询失败"
        fail=1
      fi
      if [ "${fail}" -eq 1 ]; then
        die "裸机单机 Elasticsearch 状态异常（排查：systemctl status elasticsearch --no-pager && journalctl -u elasticsearch -n 100 --no-pager）"
      fi
      log_ok "裸机单机 Elasticsearch 运行正常"
      ;;
    docker)
      require_compose
      (cd "${DOCKER_DIR}" && docker compose ps)
      echo "----- 容器状态 / 版本 / health -----"
      if ! container_ready "elasticsearch"; then
        echo "容器 elasticsearch 状态：$(container_brief elasticsearch)"
        fail=1
      fi
      if info_body="$(docker_http_get '/')"; then
        ver="$(json_version_number "${info_body}")"
        echo "Elasticsearch 版本：${ver:-未知}"
        [ -n "${ver}" ] || fail=1
      else
        echo "根端点 http://127.0.0.1:${ES_PORT}/ 访问失败"
        fail=1
      fi
      if health="$(docker_http_get '/_cluster/health')"; then
        printf '%s\n' "${health}"
        status="$(json_string_field "${health}" "status")"
        case "${status}" in
          green|yellow) ;;
          *) echo "集群 health 异常：${status:-未知}"; fail=1 ;;
        esac
      else
        echo "集群 health 查询失败"
        fail=1
      fi
      if [ "${fail}" -eq 1 ]; then
        die "Docker 单机 Elasticsearch 未运行或状态异常（排查：docker compose ps -a && docker logs --tail 100 elasticsearch）"
      fi
      log_ok "Docker 单机 Elasticsearch 运行正常"
      ;;
    cluster)
      require_compose
      (cd "${CLUSTER_DIR}" && docker compose ps)
      echo "----- 三节点容器状态 / _cat/nodes / health -----"
      for n in "${CLUSTER_NODES[@]}"; do
        echo "  ${n}: $(container_brief "${n}")"
        container_ready "${n}" || fail=1
      done
      if nodes_out="$(cluster_http_get '/_cat/nodes?h=name')"; then
        echo "_cat/nodes（节点名）："
        printf '%s\n' "${nodes_out}"
        cluster_names_ok "${nodes_out}" || fail=1
      else
        echo "_cat/nodes 查询失败（集群可能尚未就绪）"
        fail=1
      fi
      if health="$(cluster_http_get '/_cluster/health')"; then
        printf '%s\n' "${health}"
        status="$(json_string_field "${health}" "status")"
        case "${status}" in
          green|yellow) ;;
          *) echo "集群 health 异常：${status:-未知}"; fail=1 ;;
        esac
        [ "$(json_number_field "${health}" "number_of_nodes")" = "3" ] || fail=1
      else
        echo "集群 health 查询失败"
        fail=1
      fi
      if cluster_ready; then
        echo "集群就绪：es1/es2/es3 均 healthy，health 非 red，number_of_nodes=3，_cat/nodes 含 es1/es2/es3"
      else
        echo "集群就绪检查未通过（要求 3 容器 healthy / health 非 red / number_of_nodes=3 / _cat/nodes 含 es1/es2/es3）"
        fail=1
      fi
      if [ "${fail}" -eq 1 ]; then
        die "集群存在异常（排查：docker compose ps -a 或 docker logs --tail 100 <节点>）"
      fi
      log_ok "集群三节点运行正常"
      ;;
  esac
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=形态 $2=start|stop|restart
  local form="$1" action="$2" n
  case "${form}" in
    single)
      require_root
      [ -x "${SINGLE_HOME}/bin/elasticsearch" ] || die "裸机未安装 Elasticsearch（未找到 ${SINGLE_HOME}/bin/elasticsearch）"
      single_load_security
      if [ "${action}" != "stop" ]; then
        ensure_max_map_count
      fi
      log_info "裸机服务操作：systemctl ${action} elasticsearch"
      systemctl "${action}" elasticsearch
      if [ "${action}" != "stop" ]; then
        log_sub "等待 Elasticsearch 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
        wait_single_ready "${NODE_WAIT_TIMEOUT}" \
          || die "Elasticsearch 启动后未就绪，请查看：systemctl status elasticsearch --no-pager && journalctl -u elasticsearch -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} elasticsearch 完成（$(systemctl is-active elasticsearch 2>/dev/null || true)）"
      ;;
    docker)
      require_compose
      if [ "${action}" != "stop" ]; then
        ensure_max_map_count
      fi
      log_info "Docker 单机操作：docker compose ${action}"
      (cd "${DOCKER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        wait_container_ready "elasticsearch" "${NODE_WAIT_TIMEOUT}" \
          || die "容器 elasticsearch 未就绪，请查看日志：docker logs --tail 100 elasticsearch"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster)
      require_compose
      if [ "${action}" != "stop" ]; then
        ensure_max_map_count
      fi
      log_info "集群操作：docker compose ${action}"
      (cd "${CLUSTER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        for n in "${CLUSTER_NODES[@]}"; do
          wait_container_ready "${n}" "${NODE_WAIT_TIMEOUT}" \
            || die "节点 ${n} 未就绪，请查看日志：docker logs --tail 100 ${n}"
        done
        log_sub "等待集群恢复 3 节点（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
        wait_cluster_nodes "${CLUSTER_WAIT_TIMEOUT}" \
          || die "集群未恢复就绪，请人工检查：curl -fsS http://127.0.0.1:9200/_cluster/health 与 /_cat/nodes?v"
      fi
      log_ok "docker compose ${action} 完成"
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
    run_timeout 90 docker stop -t 60 "${node}" >/dev/null || die "停止节点 ${node} 失败"
    log_sub "当前节点状态："
    for n in "${CLUSTER_NODES[@]}"; do
      echo "  ${n}: $(container_brief "${n}")"
    done
    log_ok "节点 ${node} 已停机"
    log_sub "剩余 2 个节点仍可服务（master 会自动重新选举，分片副本提升；集群 health 通常为 yellow）"
    if [ "${node}" = "es1" ]; then
      log_sub "es1 停机后宿主机 9200 不可用，请使用 es2=127.0.0.1:9202 / es3=127.0.0.1:9204 访问集群"
    else
      log_sub "宿主机演示端口：es1=127.0.0.1:9200  es2=127.0.0.1:9202  es3=127.0.0.1:9204"
    fi
    log_sub "恢复命令：./manage.sh cluster node-start ${node}"
  else
    log_info "单节点恢复：docker start ${node}"
    run_timeout 90 docker start "${node}" >/dev/null || die "启动节点 ${node} 失败"
    log_sub "等待节点 ${node} healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_container_ready "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 启动后未 healthy，请查看日志：docker logs --tail 100 ${node}"
    log_sub "等待集群恢复 3 节点（最多 ${CLUSTER_WAIT_TIMEOUT} 秒；节点未就绪期间查询失败会自动重试）..."
    wait_cluster_nodes "${CLUSTER_WAIT_TIMEOUT}" \
      || die "节点 ${node} 已启动但集群未恢复 3 节点，请人工检查：curl -fsS http://127.0.0.1:9200/_cluster/health 与 /_cat/nodes?v"
    log_ok "节点 ${node} 已恢复，集群 3 节点就绪"
  fi
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local form="$1" info_body health ver status index msg body doc_out
  case "${form}" in
    single)
      require_root
      [ -x "${SINGLE_HOME}/bin/elasticsearch" ] || die "未找到 ${SINGLE_HOME}/bin/elasticsearch（裸机未安装 Elasticsearch）"
      single_load_security
      log_info "裸机单机验证：systemd + curl 版本/health + 索引建/写/读/删（模式：${SINGLE_SECURITY_MODE}）"
      systemctl is-active --quiet elasticsearch || die "systemd 服务 elasticsearch 未运行（systemctl status elasticsearch）"
      info_body="$(single_http_get '/')" || die "无法访问 ${SINGLE_URL}/ 根端点"
      ver="$(json_version_number "${info_body}")"
      [ -n "${ver}" ] || die "无法从根端点解析 version.number"
      log_sub "Elasticsearch 版本：${ver}"
      health="$(single_http_get '/_cluster/health')" || die "集群 health 查询失败"
      status="$(json_string_field "${health}" "status")"
      case "${status}" in
        green|yellow) log_sub "集群 health：${status}" ;;
        *) die "集群 health 异常：${status:-未知}" ;;
      esac

      VERIFY_FORM="single"
      index="es-verify-$(date +%Y%m%d%H%M%S)-$$"
      VERIFY_INDEX="${index}"
      log_sub "创建测试索引：${index}（1 主分片 / 0 副本）"
      single_curl PUT "/${index}" '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' >/dev/null \
        || die "创建测试索引失败"
      msg="es-verify-msg-$(date +%s)-$$"
      body="{\"message\":\"${msg}\"}"
      log_sub "写入测试文档 /${index}/_doc/1 ..."
      single_curl PUT "/${index}/_doc/1?refresh=true" "${body}" >/dev/null \
        || die "写入测试文档失败"
      log_sub "读取并校验测试文档内容..."
      doc_out="$(single_curl GET "/${index}/_doc/1")" || die "读取测试文档失败"
      printf '%s' "${doc_out}" | grep -Fq "\"message\":\"${msg}\"" \
        || die "文档内容校验失败（期望 ${msg}，实际：${doc_out}）"
      log_sub "删除测试索引：${index}"
      single_curl DELETE "/${index}" >/dev/null || die "删除测试索引失败"
      VERIFY_INDEX=""
      log_ok "裸机单机 Elasticsearch 验证通过（模式 ${SINGLE_SECURITY_MODE} / systemd 运行 / 版本 ${ver} / health ${status} / 索引写入读取一致）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机验证：容器 healthy + curl 版本/health + 索引建/写/读/删"
      container_ready "elasticsearch" \
        || die "容器 elasticsearch 不在 running/healthy 状态（当前：$(container_brief elasticsearch)）"
      info_body="$(docker_http_get '/')" || die "无法访问 http://127.0.0.1:${ES_PORT}/ 根端点"
      ver="$(json_version_number "${info_body}")"
      [ -n "${ver}" ] || die "无法从根端点解析 version.number"
      log_sub "Elasticsearch 版本：${ver}"
      health="$(docker_http_get '/_cluster/health')" || die "集群 health 查询失败"
      status="$(json_string_field "${health}" "status")"
      case "${status}" in
        green|yellow) log_sub "集群 health：${status}" ;;
        *) die "集群 health 异常：${status:-未知}" ;;
      esac

      VERIFY_FORM="docker"
      index="es-verify-$(date +%Y%m%d%H%M%S)-$$"
      VERIFY_INDEX="${index}"
      log_sub "创建测试索引：${index}（1 主分片 / 0 副本）"
      docker_curl PUT "/${index}" '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' >/dev/null \
        || die "创建测试索引失败"
      msg="es-verify-msg-$(date +%s)-$$"
      body="{\"message\":\"${msg}\"}"
      log_sub "写入测试文档 /${index}/_doc/1 ..."
      docker_curl PUT "/${index}/_doc/1?refresh=true" "${body}" >/dev/null \
        || die "写入测试文档失败"
      log_sub "读取并校验测试文档内容..."
      doc_out="$(docker_curl GET "/${index}/_doc/1")" || die "读取测试文档失败"
      printf '%s' "${doc_out}" | grep -Fq "\"message\":\"${msg}\"" \
        || die "文档内容校验失败（期望 ${msg}，实际：${doc_out}）"
      log_sub "删除测试索引：${index}"
      docker_curl DELETE "/${index}" >/dev/null || die "删除测试索引失败"
      VERIFY_INDEX=""
      log_ok "Docker 单机 Elasticsearch 验证通过（容器 healthy / 版本 ${ver} / health ${status} / 索引写入读取一致）"
      ;;
    cluster)
      require_compose
      log_info "集群验证：执行 ${CLUSTER_DIR}/verify.sh"
      bash "${CLUSTER_DIR}/verify.sh"
      log_ok "集群验证通过（3 容器 healthy / 3 节点 / 3 主分片 1 副本 / 6 分片 STARTED / 跨节点读写一致）"
      ;;
  esac
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {
  local form="$1" ver="$2"
  [ -n "${ver}" ] || die "用法：./manage.sh ${form} upgrade <版本> [-y]，例如：./manage.sh ${form} upgrade 9.7.0"
  validate_version "${ver}"
  ver="$(normalize_version "${ver}")"
  case "${form}" in
    single)  upgrade_single "${ver}" ;;
    docker)  upgrade_docker "${ver}" ;;
    cluster) upgrade_cluster "${ver}" ;;
  esac
}

upgrade_single() {  # $1=目标版本号（无 v）：仅打印手动升级步骤，不自动执行
  local ver="$1" cur="未知" info_body=""
  if [ "$(id -u)" -eq 0 ] && [ -x "${SINGLE_HOME}/bin/elasticsearch" ] && command -v curl >/dev/null 2>&1; then
    if single_load_security >/dev/null 2>&1 && info_body="$(single_http_get '/')"; then
      cur="$(json_version_number "${info_body}")"
      [ -n "${cur}" ] || cur="未知"
    fi
  fi
  log_info "裸机升级路径输出：${cur} -> ${ver}（脚本不自动执行，请在业务低峰期手动操作）"
  cat <<EOF
[INFO] 建议步骤（先备份配置与数据，再替换二进制并重启；/var/lib/elasticsearch 数据保留，不重新初始化）：
  1. 停服并备份配置与数据（保证备份时数据目录一致）：
       sudo systemctl stop elasticsearch
       sudo cp -a /etc/elasticsearch /etc/elasticsearch.bak-\$(date +%F-%H%M%S)
       sudo cp -a /var/lib/elasticsearch /var/lib/elasticsearch.bak-\$(date +%F-%H%M%S)
  2. 准备 Elasticsearch ${ver} 安装包（按本机架构选择 elasticsearch-${ver}-linux-x86_64.tar.gz 或
     elasticsearch-${ver}-linux-aarch64.tar.gz）及官方 SHA512，官方下载页：
     https://www.elastic.co/downloads/elasticsearch （离线机放到 /usr/local/src 或脚本同目录，或显式指定 ELASTICSEARCH_TARBALL）：
       sudo ES_VER=${ver} ELASTICSEARCH_TARBALL=/usr/local/src/elasticsearch-${ver}-linux-<x86_64|aarch64>.tar.gz \\
            ELASTICSEARCH_SHA512=<新版本官方 SHA512> bash ${SINGLE_DIR}/install-elasticsearch.sh
       # 安装脚本会停止旧服务、替换 /opt/elasticsearch、复制包内 config/ 并按模板重新生成
       # /etc/elasticsearch/elasticsearch.yml 与 jvm.options.d/heap.options，保留 /var/lib/elasticsearch 数据；
       # 如曾手工修改 /etc/elasticsearch 配置，请先备份，安装脚本会覆盖模板文件。
       # 也可手工替换：解压新包到临时目录，停服后替换 /opt/elasticsearch（保留 /etc/elasticsearch 与数据目录），
       # 然后 systemctl restart elasticsearch。
  3. 启动并验证：
       sudo systemctl restart elasticsearch
       curl -fsS http://127.0.0.1:9200/             # 检查 version.number 为 ${ver}
       curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
       ./manage.sh single verify
  4. 回滚说明（Elasticsearch 不支持就地降级数据目录；必须恢复升级前的配置与数据备份）：
       sudo systemctl stop elasticsearch
       sudo rm -rf /opt/elasticsearch /etc/elasticsearch /var/lib/elasticsearch
       sudo cp -a /etc/elasticsearch.bak-<时间戳> /etc/elasticsearch
       sudo cp -a /var/lib/elasticsearch.bak-<时间戳> /var/lib/elasticsearch
       # 解压旧版本安装包或恢复旧 /opt/elasticsearch 备份，确认属主/权限后：
       sudo chown -R elasticsearch:elasticsearch /var/lib/elasticsearch
       sudo systemctl start elasticsearch && ./manage.sh single verify
       # 升级前也可通过 Snapshot API 做快照，回滚时按官方文档恢复快照。
  5. 跨版本升级 / 多节点滚动升级注意事项：
       - 先确认官方 Upgrade 文档支持的升级路径与兼容矩阵（跨主版本可能要求全量重启/重建/重索引，
         不能直接在线滚动）；单机形态无法“滚动”，只能计划内短时停服升级。
       - 多节点集群必须逐节点滚动升级，禁止同时重启所有节点；每停一个节点、替换二进制、启动后，
         等待该节点加入集群且 _cluster/health 恢复 green/yellow，再处理下一个节点。
       - 滚动前可临时关闭分片重分配，减少升级期间不必要的副本复制：
           PUT _cluster/settings  {"persistent":{"cluster.routing.allocation.enable":"primaries"}}
         升级完成后务必恢复（清空设置即恢复默认 all）：
           PUT _cluster/settings  {"persistent":{"cluster.routing.allocation.enable":null}}
       - 不要在升级过程中调整副本数/分片分配；若长期保持 allocation.enable=primaries，
         副本将无法分配；全部节点升级并确认 _cat/nodes 版本一致、health green 后再恢复分配。
       - 版本一致性检查：GET /_cat/nodes?h=name,version；GET /_cluster/health?pretty。
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

check_new_image() {  # $1=目标版本号（无 v）
  local tag="$1"
  run_timeout 15 docker image inspect "${ES_IMAGE_REPO}:${tag}" >/dev/null 2>&1 \
    || die "本地未找到镜像 ${ES_IMAGE_REPO}:${tag}。离线环境请先在有网机器执行 docker pull ${ES_IMAGE_REPO}:${tag} && docker save -o elasticsearch-${tag}.tar ${ES_IMAGE_REPO}:${tag}，拷贝到本机后执行 docker load -i elasticsearch-${tag}.tar，再重试升级"
}

upgrade_docker() {  # $1=目标 tag（无 v）
  local tag="$1" cur_tag info_body version
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "elasticsearch")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 elasticsearch 服务镜像 tag"
  check_new_image "${tag}"
  if [ "${cur_tag}" = "${tag}" ]; then
    log_warn "当前 compose 镜像已是 ${ES_IMAGE_REPO}:${tag}，仍将按确认结果重建容器"
  fi
  confirm_danger "将 Docker 单机 Elasticsearch 由 ${ES_IMAGE_REPO}:${cur_tag} 升级到 ${ES_IMAGE_REPO}:${tag}（服务短暂中断）" || exit 1
  ensure_max_map_count
  log_info "Docker 单机升级：${ES_IMAGE_REPO}:${cur_tag} -> ${tag}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  set_service_image "elasticsearch" "${tag}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "elasticsearch")" = "${tag}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "重建容器：docker compose up -d --no-deps --force-recreate elasticsearch"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps --force-recreate elasticsearch) \
    || die "docker compose 重建容器失败"
  log_sub "等待容器 elasticsearch healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
  wait_container_ready "elasticsearch" "${NODE_WAIT_TIMEOUT}" \
    || die "升级后容器 elasticsearch 未就绪，请查看日志：docker logs --tail 100 elasticsearch"
  info_body="$(docker_http_get '/' || true)"
  version="$(json_version_number "${info_body}")"
  log_ok "Docker 单机 Elasticsearch 升级完成，镜像 tag：${ES_IMAGE_REPO}:${tag}，运行版本：${version:-未知}"
  log_warn "如跨版本升级，完成后请检查 /_cluster/health 与索引读写；需要进一步调整分片分布时，可手动调用 cluster.routing.allocation.exclusive / cluster.routing.allocation.exclude.* / cluster.routing.allocation.enable 等集群设置"
}

upgrade_cluster() {  # $1=目标 tag（无 v），逐节点滚动重建 es1 -> es2 -> es3
  local tag="$1" node cur_tag health nodes_out
  require_compose
  [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    container_ready "${node}" || die "节点 ${node} 未 healthy，滚动升级要求三节点全部健康"
  done
  cur_tag="$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "es1")"
  [ -n "${cur_tag}" ] || die "未能从 ${CLUSTER_COMPOSE_FILE} 解析出 es1 镜像 tag"
  check_new_image "${tag}"
  if [ "${cur_tag}" = "${tag}" ]; then
    log_warn "当前 compose 镜像已是 ${ES_IMAGE_REPO}:${tag}，仍将按确认结果逐节点重建"
  fi
  confirm_danger "滚动升级 Elasticsearch 3 节点集群：${ES_IMAGE_REPO}:${cur_tag} -> ${ES_IMAGE_REPO}:${tag}（逐节点重建，每次保持 2/3 节点可用）" || exit 1
  ensure_max_map_count
  log_info "集群滚动升级开始：目标 ${ES_IMAGE_REPO}:${tag}"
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
    log_sub "等待集群恢复 3 节点（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
    wait_cluster_nodes "${CLUSTER_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后集群未恢复 3 节点，请人工检查：curl -fsS http://127.0.0.1:9200/_cluster/health 与 /_cat/nodes?v"
    log_ok "节点 ${node} 已升级到 ${ES_IMAGE_REPO}:${tag} 并回归集群"
  done
  log_ok "集群滚动升级全部完成（es1 -> es2 -> es3 -> ${ES_IMAGE_REPO}:${tag}）"
  echo "----- 当前集群健康与节点 -----"
  health="$(cluster_http_get '/_cluster/health' || true)"
  if [ -n "${health}" ]; then
    printf '%s\n' "${health}"
  else
    log_warn "集群 health 查询失败，请手动检查：curl -fsS http://127.0.0.1:9200/_cluster/health"
  fi
  nodes_out="$(cluster_http_get '/_cat/nodes?h=name,version' || true)"
  if [ -n "${nodes_out}" ]; then
    printf '%s\n' "${nodes_out}"
  fi
  log_warn "如跨版本升级，全部节点完成后请检查 cluster health、索引读写与版本一致性；必要时可按官方文档手动调整 cluster.routing.allocation.exclusive / cluster.routing.allocation.exclude.* / cluster.routing.allocation.enable 等集群分片分配设置（升级期间如临时关闭分配，完成后务必恢复为 null/all）"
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
  single|docker|cluster) ;;
  *)
    echo "[ERROR] 未知形态：${FORM}（可选 single | docker | cluster）" >&2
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
  security)
           [ "${FORM}" = "single" ] || die "security 动作仅支持 single 裸机单机形态（docker/cluster/cluster-binary 为演练默认配置）"
           log_info "开始动作：single security ${ARG1:-status}"
           do_security "${ARG1}" ;;
  help|-h|--help)
           usage
           exit 0
           ;;
  "")
           echo "[ERROR] 缺少动作：请指定 <动作>（可选 deploy | status | start | stop | restart | verify | upgrade 等）" >&2
           usage >&2
           exit 1
           ;;
  *)
           die "未知动作：${ACTION}（执行 ./manage.sh help 查看用法）"
           ;;
esac
