#!/usr/bin/env bash
# =============================================================================
# EMQX 一键运维脚本 manage.sh —— 三种部署形态的统一运维入口
#
# 形态：
#   single   裸机单机（01-standalone，systemd 托管）
#   docker   Docker 单机（02-docker，容器名 emqx）
#   cluster  3 节点集群（03-cluster，emqx1/emqx2/emqx3 静态集群）
#   cluster-binary  3 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   全局参数 -y：跳过交互确认（破坏性动作 node-leave / upgrade 默认要求输入 yes）
#
# 重点能力——集群滚动升级与节点摘除/回归：
#   滚动升级顺序 emqx3 -> emqx2 -> emqx1（种子节点最后）；
#   每个节点：leave（种子节点除外）-> 换镜像 -> 重建重启 -> 回归集群 -> 确认 3 节点后再进行下一个。
# =============================================================================
set -euo pipefail

# ------------------------------ 路径与常量 -----------------------------------
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
# cluster-binary 裸机集群形态委托给 04-cluster-binary/manage-local.sh（仅操作本机节点）
if [ "${1:-}" = "cluster-binary" ]; then
  shift
  exec bash "${ROOT_DIR}/04-cluster-binary/manage-local.sh" ${1+"$@"}
fi
SINGLE_DIR="${ROOT_DIR}/01-standalone"
DOCKER_DIR="${ROOT_DIR}/02-docker"
CLUSTER_DIR="${ROOT_DIR}/03-cluster"
DOCKER_COMPOSE_FILE="${DOCKER_DIR}/docker-compose.yml"
CLUSTER_COMPOSE_FILE="${CLUSTER_DIR}/docker-compose.yml"

CLUSTER_NODES=(emqx1 emqx2 emqx3)   # 集群节点：服务名 = 容器名 = 主机名
SEED_NODE="emqx1"                   # 种子节点（EMQX_CLUSTER__STATIC__SEEDS 首位，禁止直接摘除）
NODE_WAIT_TIMEOUT=180               # 单节点等待就绪超时（秒）
CLUSTER_WAIT_TIMEOUT=90             # 等待集群收敛超时（秒）
# ------------------------------------------------------------------------------

# ------------------------------ 日志与通用工具 --------------------------------
log_info() { echo "[INFO] ==> $*"; }        # 动作/步骤开始
log_sub()  { echo "[INFO]     $*"; }        # 子步骤说明
log_ok()   { echo "[OK] $*"; }              # 动作/步骤完成
log_warn() { echo "[WARN] $*"; }
die()      { echo "[ERROR] $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：./manage.sh <形态> <动作> [参数] [-y]

形态：
  single   裸机单机（01-standalone，systemd 托管）
  docker   Docker 单机（02-docker，容器名 emqx）
  cluster  3 节点集群（03-cluster，emqx1/emqx2/emqx3）
  cluster-binary  3 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）

动作矩阵：
  三形态通用：
    deploy                  部署（single=执行 install-emqx.sh，需 root；
                            docker=compose up -d 并等待运行；cluster=执行 deploy.sh，组网成功即完成）
    status                  查看状态（single=ctl status+版本+18083 提示；
                            docker=compose ps + docker exec emqx emqx ctl status；
                            cluster=三节点 ctl status + cluster status 全文）
    start | stop | restart  服务启停（single=systemctl emqx；docker/cluster=docker compose；
                            cluster 的 stop 使用 compose stop，保留容器与数据卷，不做 down -v）
    verify                  验证（single=ctl status + 18083 探活；docker=running 断言 + 18083 探活；
                            cluster=执行 03-cluster/verify.sh）
  仅 cluster：
    node-leave <节点>       摘除节点（cluster leave 后等集群收敛为 2 节点；
                            emqx1 为种子节点，禁止摘除；需确认）
    node-join <节点>        节点回归集群（cluster join emqx1@emqx1 后等 3 节点 running）
  升级：
    upgrade <目标版本>      single=打印手动升级步骤（不自动执行）；
                            docker=sed 替换镜像 tag + up -d --no-deps + 等运行 + 报版本；
                            cluster=滚动升级 emqx3 -> emqx2 -> emqx1（种子节点最后），需确认

参数：
  <节点>     仅 cluster 的 node-leave/node-join 使用，取值 emqx1 | emqx2 | emqx3
  <目标版本> 形如 5.8.9（必须是官方镜像仓库存在的 tag / 官方软件源存在的版本）
  -y         全局参数，位置不限；跳过交互确认（默认 node-leave/upgrade 需输入 yes）

示例：
  ./manage.sh cluster deploy                 # 一条命令拉起 3 节点集群
  ./manage.sh cluster upgrade 5.8.9 -y       # 滚动升级到 5.8.9（-y 跳过确认）
  ./manage.sh cluster node-leave emqx3       # 摘除 emqx3（需输入 yes）
  ./manage.sh cluster node-join emqx3        # emqx3 回归集群
  ./manage.sh docker upgrade 5.8.9           # Docker 单机换镜像升级
  ./manage.sh single upgrade 5.8.9           # 打印裸机手动升级步骤
  ./manage.sh help                           # 查看本用法
EOF
}

# 破坏性动作确认：ASSUME_YES=1（全局 -y）直接通过，否则必须交互输入 yes
confirm_danger() {
  local prompt="$1" reply=""
  if [ "${ASSUME_YES}" -eq 1 ]; then
    echo "[INFO] 已指定 -y 跳过确认：${prompt}"
    return 0
  fi
  read -r -p "[确认] ${prompt}（输入 yes 继续）：" reply || true
  if [ "${reply}" = "yes" ]; then
    return 0
  fi
  die "未输入 yes，已取消操作"
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "本操作需要 root 权限，请使用：sudo $0 ${FORM:-} ${ACTION:-}"
  fi
}

require_compose() {
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，请先安装 Docker"
  docker info >/dev/null 2>&1 || die "Docker 服务未运行或当前用户无权限（可将用户加入 docker 组）"
  docker compose version >/dev/null 2>&1 || die "未检测到 Docker Compose V2（docker compose 子命令）"
}

validate_version() {  # $1=版本号，格式应为 X.Y.Z（允许 -rc.1 之类后缀）
  local ver="$1"
  if ! printf '%s' "${ver}" | grep -Eq '^[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
    die "版本号格式应为 X.Y.Z（例如 5.8.9），当前输入：${ver}"
  fi
}

validate_node() {  # $1=节点名，必须是集群三节点之一
  local node="$1"
  case "${node}" in
    emqx1|emqx2|emqx3) return 0 ;;
    *) die "节点参数无效：${node:-（空）}，用法：./manage.sh cluster <node-leave|node-join> <emqx1|emqx2|emqx3> [-y]" ;;
  esac
}

# ------------------------------ 节点/集群状态工具 ------------------------------
# 容器内节点是否就绪：以 emqx ctl status 退出码为准（与官方镜像 healthcheck 一致），
# 兼容 is started / is running 两种 5.x 措辞（与 deploy.sh 保持一致）
node_ready() {  # $1=容器名
  local node="$1" out rc=0
  out="$(docker exec "${node}" emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || printf '%s' "${out}" | grep -Eq 'is (started|running)'; then
    return 0
  fi
  return 1
}

# 裸机节点是否就绪（同上判定逻辑）
single_ready() {
  local out rc=0
  out="$(timeout 10 emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || printf '%s' "${out}" | grep -Eq 'is (started|running)'; then
    return 0
  fi
  return 1
}

wait_node_ready() {  # $1=容器名 $2=超时秒（默认 NODE_WAIT_TIMEOUT）
  local node="$1" timeout="${2:-${NODE_WAIT_TIMEOUT}}" waited=0
  while :; do
    if node_ready "${node}"; then return 0; fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待节点 ${node} 就绪超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

wait_single_ready() {  # $1=超时秒
  local timeout="${1:-60}" waited=0
  while :; do
    if single_ready; then return 0; fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待 EMQX 就绪超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

# 截取 cluster status 输出中 running_nodes 部分（排除 stopped_nodes，避免误计）
cluster_running_segment() {  # $1=视角节点（默认 emqx1）
  local vp="${1:-emqx1}" out seg
  out="$(docker exec "${vp}" emqx ctl cluster status 2>/dev/null)" || out=""
  seg="$(printf '%s' "${out}" | tr '\n' ' ' | sed -n 's/.*running_nodes[[:space:]]*=>[[:space:]]*//p' | sed 's/stopped_nodes.*//')"
  if [ -z "${seg}" ]; then
    # 兼容段落式输出（“Running nodes:” 到 “Stopped nodes” 之间）
    seg="$(printf '%s\n' "${out}" | sed -n '/^Running nodes/,/^Stopped nodes/p' | sed '$d')"
  fi
  printf '%s' "${seg}"
}

# 统计视角节点看到的 running 节点个数（去重）；解析失败时退化为统计全文出现的节点名（与 deploy.sh 一致）
count_running_nodes() {  # $1=视角节点（默认 emqx1）
  local vp="${1:-emqx1}" seg cnt
  seg="$(cluster_running_segment "${vp}")"
  if [ -n "${seg}" ]; then
    cnt="$(printf '%s' "${seg}" | grep -oE "emqx[0-9]+@emqx[0-9]+" | sort -u | wc -l)"
  else
    cnt="$(docker exec "${vp}" emqx ctl cluster status 2>/dev/null | grep -oE "emqx[0-9]+@emqx[0-9]+" | sort -u | wc -l)"
  fi
  cnt="${cnt//[[:space:]]/}"
  printf '%s' "${cnt}"
  return 0
}

wait_cluster_count() {  # $1=期望 running 节点数 $2=超时秒 $3=视角节点（默认 emqx1）
  local expected="$1" timeout="${2:-${CLUSTER_WAIT_TIMEOUT}}" vp="${3:-emqx1}" waited=0 cnt=""
  while :; do
    cnt="$(count_running_nodes "${vp}")"
    if [ "${cnt}" = "${expected}" ]; then return 0; fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待集群达到 ${expected} 节点超时（${timeout} 秒），当前统计 ${cnt} 个（视角 ${vp}）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

# 判断某节点是否已出现在 emqx1 视角的 running_nodes 中
cluster_has_node() {  # $1=节点名
  local node="$1" seg
  seg="$(cluster_running_segment "emqx1")"
  if [ -n "${seg}" ]; then
    printf '%s' "${seg}" | grep -q "${node}@${node}" && return 0 || return 1
  fi
  docker exec emqx1 emqx ctl cluster status 2>/dev/null | grep -q "${node}@${node}" && return 0 || return 1
}

# ------------------------------ 版本与镜像工具 --------------------------------
# 容器节点版本：优先 emqx eval（精确），失败则从 ctl status 输出解析（剔除节点名中的数字干扰）
version_of() {  # $1=容器名
  local c="$1" v=""
  v="$(docker exec "${c}" emqx eval 'emqx_release:version()' 2>/dev/null | tr -d '" \r\n' || true)"
  if [ -z "${v}" ]; then
    v="$(docker exec "${c}" emqx ctl status 2>/dev/null | sed "s/^Node '[^']*'//" | grep -oE "[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.]+)?" | head -n 1 || true)"
  fi
  printf '%s' "${v}"
}

# 裸机版本：优先 emqx eval，失败则查包管理器
single_version() {
  local v=""
  if command -v emqx >/dev/null 2>&1; then
    v="$(emqx eval 'emqx_release:version()' 2>/dev/null | tr -d '" \r\n' || true)"
  fi
  if [ -z "${v}" ]; then
    v="$(dpkg-query -W -f '${Version}' emqx 2>/dev/null || true)"
  fi
  if [ -z "${v}" ]; then
    v="$(rpm -q emqx --queryformat '%{VERSION}-%{RELEASE}' 2>/dev/null || true)"
  fi
  printf '%s' "${v}"
}

# 读取 compose 文件中指定服务的镜像 tag（awk 定位服务段内的 image 行，兼容行尾注释）
compose_image_tag() {  # $1=compose 文件 $2=服务名
  awk -v svc="$2" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*emqx\/emqx:/ {
      sub(/^.*image:[[:space:]]*emqx\/emqx:/, "")
      sub(/[[:space:]].*$/, "")
      print
      exit
    }
  ' "$1"
}

# 修改 compose 文件中指定服务的镜像 tag（仅动该服务段，保留行尾注释与其他服务）
set_service_image() {  # $1=服务名 $2=新 tag $3=compose 文件
  local svc="$1" tag="$2" file="$3" tmp
  tmp="${file}.tmp$$"
  awk -v svc="${svc}" -v tag="${tag}" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*emqx\/emqx:/ {
      sub(/emqx\/emqx:[^[:space:]]*/, "emqx/emqx:" tag)
    }
    { print }
  ' "${file}" > "${tmp}" && mv "${tmp}" "${file}"
}

# 升级前一次性备份 compose 文件（.bak-时间戳，不会被 compose 加载）
backup_compose_file() {  # $1=compose 文件
  local file="$1" bak
  bak="${file}.bak-$(date +%Y%m%d%H%M%S)"
  cp -a "${file}" "${bak}"
  log_sub "已备份：${bak}"
}

# Dashboard 探活：curl 可用则取 HTTP 状态码（000/空视为失败），无 curl 则告警跳过
probe_dashboard() {  # $1=URL
  local url="$1" code
  if ! command -v curl >/dev/null 2>&1; then
    log_warn "未安装 curl，跳过 Dashboard 探活：${url}"
    return 0
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${url}" || true)"
  if [ -z "${code}" ] || [ "${code}" = "000" ]; then
    die "Dashboard 探活失败（无 HTTP 响应）：${url}"
  fi
  log_sub "Dashboard 探活：${url} -> HTTP ${code}"
}

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local form="$1"
  case "${form}" in
    single)
      require_root
      log_info "裸机单机部署：执行 ${SINGLE_DIR}/install-emqx.sh"
      bash "${SINGLE_DIR}/install-emqx.sh"
      log_ok "裸机单机 EMQX 部署完成"
      ;;
    docker)
      require_compose
      [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
      log_info "Docker 单机部署：docker compose up -d"
      (cd "${DOCKER_DIR}" && docker compose up -d)
      log_sub "等待容器 emqx 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
      wait_node_ready "emqx" "${NODE_WAIT_TIMEOUT}" \
        || die "容器 emqx 未就绪，请查看日志：docker logs --tail 100 emqx"
      log_ok "Docker 单机 EMQX 已运行：$(docker exec emqx emqx ctl status 2>/dev/null || true)"
      log_sub "Dashboard 控制台：http://127.0.0.1:18083（账号 admin / compose 中 EMQX_DASHBOARD__DEFAULT_PASSWORD）"
      ;;
    cluster)
      require_compose
      [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
      log_info "3 节点集群部署：执行 ${CLUSTER_DIR}/deploy.sh（组网成功即完成）"
      bash "${CLUSTER_DIR}/deploy.sh"
      log_ok "3 节点集群部署完成"
      ;;
  esac
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local form="$1" n fail=0 out
  case "${form}" in
    single)
      command -v emqx >/dev/null 2>&1 || die "未找到 emqx 命令（裸机未安装或不在 PATH）"
      log_info "裸机单机状态"
      out="$(emqx ctl status 2>&1 || true)"
      echo "${out}"
      echo "[INFO] 版本：$(single_version || true)（包管理器查询：$(dpkg-query -W -f '${Version}' emqx 2>/dev/null || rpm -q emqx 2>/dev/null || echo 未知)）"
      echo "[INFO] Dashboard 控制台：http://127.0.0.1:18083"
      if ! single_ready; then
        die "EMQX 未在运行，可执行：sudo systemctl start emqx"
      fi
      log_ok "裸机单机 EMQX 运行正常"
      ;;
    docker)
      require_compose
      log_info "Docker 单机状态"
      (cd "${DOCKER_DIR}" && docker compose ps)
      echo "----- docker exec emqx emqx ctl status -----"
      if ! docker exec emqx emqx ctl status 2>&1; then
        fail=1
        log_warn "容器 emqx 状态查询失败（可能未运行）"
      fi
      echo "[INFO] Dashboard 控制台：http://127.0.0.1:18083"
      if [ "${fail}" -eq 1 ]; then die "Docker 单机 EMQX 未在运行"; fi
      log_ok "Docker 单机 EMQX 运行正常"
      ;;
    cluster)
      require_compose
      log_info "3 节点集群状态"
      for n in "${CLUSTER_NODES[@]}"; do
        echo "----- ${n} -----"
        if ! docker exec "${n}" emqx ctl status 2>&1; then
          fail=1
          log_warn "节点 ${n} 状态查询失败（可能未运行）"
        fi
      done
      echo "----- 集群状态（emqx1 视角，全文） -----"
      if ! docker exec emqx1 emqx ctl cluster status 2>&1; then
        fail=1
        log_warn "集群状态查询失败（emqx1 可能未运行）"
      fi
      echo "[INFO] Dashboard：emqx1=http://127.0.0.1:18083  emqx2=http://127.0.0.1:18084  emqx3=http://127.0.0.1:18085"
      if [ "${fail}" -eq 1 ]; then die "集群存在未运行节点"; fi
      log_ok "集群三节点均正常，当前 running 节点数：$(count_running_nodes emqx1)"
      ;;
  esac
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=形态 $2=start|stop|restart
  local form="$1" action="$2" n
  case "${form}" in
    single)
      require_root
      command -v emqx >/dev/null 2>&1 || die "未找到 emqx 命令（裸机未安装或不在 PATH）"
      log_info "裸机服务操作：systemctl ${action} emqx"
      systemctl "${action}" emqx
      if [ "${action}" != "stop" ]; then
        log_sub "等待 EMQX 就绪..."
        wait_single_ready 60 || die "EMQX 在 60 秒内未就绪，请查看日志：journalctl -u emqx -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} emqx 完成（当前状态：$(systemctl is-active emqx 2>/dev/null || true)）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机操作：docker compose ${action}"
      (cd "${DOCKER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        wait_node_ready "emqx" || die "容器 emqx 未就绪，请查看日志：docker logs --tail 100 emqx"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster)
      require_compose
      # 说明：stop 使用 compose stop（保留容器与数据卷），与 stop-all.sh 的 down -v（连数据卷一起清空）不同
      log_info "集群操作：docker compose ${action}"
      (cd "${CLUSTER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        for n in "${CLUSTER_NODES[@]}"; do
          wait_node_ready "${n}" || die "节点 ${n} 未就绪，请查看日志：docker logs --tail 100 ${n}"
        done
        wait_cluster_count 3 "${CLUSTER_WAIT_TIMEOUT}" "emqx1" || die "集群未恢复 3 节点运行，请检查：docker exec emqx1 emqx ctl cluster status"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
  esac
}

# ------------------------------ 动作：cluster node-leave -----------------------
do_node_leave() {  # $1=节点名
  local node="$1"
  validate_node "${node}"
  require_compose
  # 拦截种子节点：emqx1 是三节点 EMQX_CLUSTER__STATIC__SEEDS 的首位种子，
  # 摘除它会让其余节点的静态发现失效、集群解散，因此禁止直接摘除
  if [ "${node}" = "${SEED_NODE}" ]; then
    die "禁止摘除种子节点 emqx1：其余节点 seeds 列表仍含 emqx1，直接摘除会导致集群解散。如确需摘除，请将 emqx1 放在最后操作，或先同步修改三节点的 EMQX_CLUSTER__STATIC__SEEDS 后再执行"
  fi
  node_ready "emqx1" || die "种子节点 emqx1 未运行，无法确认集群状态"
  node_ready "${node}" || die "节点 ${node} 未运行，无需摘除（如需移除容器请用 03-cluster/stop-all.sh）"
  confirm_danger "确认从集群摘除节点 ${node}（该节点上的会话/订阅将迁移或断开）" || exit 1
  log_info "摘除节点 ${node}：docker exec ${node} emqx ctl cluster leave"
  if ! docker exec "${node}" emqx ctl cluster leave; then
    die "cluster leave 执行失败（节点 ${node}）"
  fi
  log_sub "等待集群状态收敛为 2 节点（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
  wait_cluster_count 2 "${CLUSTER_WAIT_TIMEOUT}" "emqx1" \
    || die "集群未能收敛为 2 节点，当前状态：$(docker exec emqx1 emqx ctl cluster status 2>/dev/null || true)"
  log_ok "节点 ${node} 已摘除，集群以 2 节点运行"
  log_sub "该节点上的客户端会话与订阅将迁移至其余节点或断开，客户端重连后即可恢复业务"
  log_sub "回归集群：./manage.sh cluster node-join ${node}"
}

# ------------------------------ 动作：cluster node-join ------------------------
do_node_join() {  # $1=节点名
  local node="$1" target
  validate_node "${node}"
  require_compose
  node_ready "${node}" || die "节点 ${node} 未运行，请先执行：./manage.sh cluster start"
  # 已在集群中则直接完成
  if cluster_has_node "${node}"; then
    log_ok "节点 ${node} 已在集群中，无需加入（当前 running 节点数：$(count_running_nodes emqx1)）"
    return 0
  fi
  # join 目标默认为种子节点 emqx1；emqx1 自身回归时不能 join 自己，改用 emqx2
  target="${SEED_NODE}@${SEED_NODE}"
  if [ "${node}" = "${SEED_NODE}" ]; then
    node_ready "emqx2" || die "emqx2 未运行，emqx1 无法通过 emqx2 回归集群"
    target="emqx2@emqx2"
  else
    node_ready "emqx1" || die "种子节点 emqx1 未运行，join 目标不可达"
  fi
  log_info "节点 ${node} 回归集群：docker exec ${node} emqx ctl cluster join ${target}"
  if ! docker exec "${node}" emqx ctl cluster join "${target}"; then
    die "cluster join 执行失败（节点 ${node} -> ${target}）"
  fi
  log_sub "等待集群状态显示 3 节点 running（最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
  wait_cluster_count 3 "${CLUSTER_WAIT_TIMEOUT}" "emqx1" \
    || die "集群未达到 3 节点 running，当前状态：$(docker exec emqx1 emqx ctl cluster status 2>/dev/null || true)"
  log_ok "节点 ${node} 已回归集群（3 节点 running）"
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {  # $1=形态 $2=目标版本
  local form="$1" ver="$2"
  [ -n "${ver}" ] || die "用法：./manage.sh ${form} upgrade <目标版本> [-y]，例如：./manage.sh ${form} upgrade 5.8.9"
  validate_version "${ver}"
  case "${form}" in
    single) upgrade_single "${ver}" ;;
    docker) upgrade_docker "${ver}" ;;
    cluster) upgrade_cluster "${ver}" ;;
  esac
}

# 裸机升级：仅输出操作步骤（裸机直接替换二进制风险高，不自动执行）
upgrade_single() {  # $1=目标版本
  local ver="$1" cur
  cur="$(single_version || true)"
  [ -n "${cur}" ] || cur="未知"
  if [ "${cur}" = "未知" ]; then
    ROLLBACK_VER="<已安装版本>"   # 未知时不猜版本，回滚命令留占位符
  else
    ROLLBACK_VER="${cur}"
  fi
  log_info "裸机升级路径输出：${cur} -> ${ver}（本脚本不自动执行，请在业务低峰期手动操作）"
  cat <<EOF
[INFO] 建议步骤（软件源已由 01-standalone/install-emqx.sh 配置为 packagecloud 官方源）：
  1. 备份数据（服务运行中执行，导出 JSON 并妥善保存）：
       sudo emqx ctl data export
  2. 停止服务：
       sudo systemctl stop emqx
  3. 安装目标版本 ${ver}：
       Ubuntu  : sudo apt-get update && sudo apt-get install emqx=${ver}
       CentOS  : sudo yum makecache && sudo yum install emqx-${ver}    # 或 sudo yum update emqx
  4. 启动并验证：
       sudo systemctl start emqx
       emqx ctl status                                                  # 应显示 ${ver} 且 is started
       curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18083  # Dashboard 探活
  5. 如需回滚（回到 ${cur}）：
       Ubuntu  : sudo apt-get install emqx=${ROLLBACK_VER}
       CentOS  : sudo yum downgrade emqx-${ROLLBACK_VER%%-*}
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

# Docker 单机升级：sed 换镜像 tag -> up -d --no-deps -> 等运行 -> 报告版本
upgrade_docker() {  # $1=目标版本
  local ver="$1" cur_tag v
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "emqx")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 emqx 服务镜像 tag"
  confirm_danger "将 Docker 单机 EMQX 由 emqx/emqx:${cur_tag} 升级到 emqx/emqx:${ver}（期间服务短暂中断）" || exit 1
  log_info "Docker 单机升级：emqx/emqx:${cur_tag} -> emqx/emqx:${ver}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  log_sub "修改镜像 tag：set ${DOCKER_COMPOSE_FILE} 中 emqx 服务 image"
  set_service_image "emqx" "${ver}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "emqx")" = "${ver}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "拉取新镜像并重建容器：docker compose up -d --no-deps emqx"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps emqx)
  log_sub "等待容器 emqx 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
  wait_node_ready "emqx" "${NODE_WAIT_TIMEOUT}" \
    || die "升级后容器 emqx 未就绪，请查看日志：docker logs --tail 100 emqx"
  v="$(version_of "emqx")"
  if [ -n "${v}" ]; then
    log_ok "Docker 单机 EMQX 升级完成，当前版本：${v}"
  else
    log_ok "Docker 单机 EMQX 升级完成，运行中镜像 tag：emqx/emqx:${ver}（容器内版本命令不可用，以镜像 tag 为准）"
  fi
  log_sub "Dashboard 控制台：http://127.0.0.1:18083"
}

# 集群滚动升级：emqx3 -> emqx2 -> emqx1（种子节点最后）
upgrade_cluster() {  # $1=目标版本
  local ver="$1" node old_tag v
  require_compose
  [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
  # 前置检查：三节点必须全部运行正常，否则滚动升级无从谈起
  for node in "${CLUSTER_NODES[@]}"; do
    node_ready "${node}" || die "节点 ${node} 未就绪，滚动升级要求三节点全部健康运行"
  done
  old_tag="$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "emqx1")"
  [ -n "${old_tag}" ] || die "未能从 ${CLUSTER_COMPOSE_FILE} 解析出 emqx1 服务镜像 tag"
  confirm_danger "滚动升级 3 节点集群：emqx3 -> emqx2 -> emqx1，emqx/emqx:${old_tag} -> emqx/emqx:${ver}（逐节点 leave/换镜像/重启/join，期间集群始终 2 节点可用）" || exit 1
  log_info "集群滚动升级开始：emqx3 -> emqx2 -> emqx1，目标 emqx/emqx:${ver}"
  backup_compose_file "${CLUSTER_COMPOSE_FILE}"
  for node in emqx3 emqx2 emqx1; do
    log_info "===== 滚动升级节点 ${node} ====="
    if [ "${node}" != "${SEED_NODE}" ]; then
      log_sub "摘除 ${node}（cluster leave），集群降为 2 节点运行..."
      if ! docker exec "${node}" emqx ctl cluster leave; then
        die "节点 ${node} cluster leave 执行失败"
      fi
      wait_cluster_count 2 "${CLUSTER_WAIT_TIMEOUT}" "emqx1" \
        || die "集群未能收敛为 2 节点，当前状态：$(docker exec emqx1 emqx ctl cluster status 2>/dev/null || true)"
    else
      log_sub "种子节点 emqx1 不执行 leave：seeds 未变化，重建后将自动回归集群（期间集群短暂以 2 节点运行）"
    fi
    log_sub "修改 ${node} 镜像 tag：$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "${node}") -> ${ver}"
    set_service_image "${node}" "${ver}" "${CLUSTER_COMPOSE_FILE}"
    [ "$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "${node}")" = "${ver}" ] \
      || die "镜像 tag 修改失败（服务 ${node}），请人工检查 ${CLUSTER_COMPOSE_FILE}"
    log_sub "重建容器：docker compose up -d --no-deps ${node}"
    (cd "${CLUSTER_DIR}" && docker compose up -d --no-deps "${node}")
    log_sub "等待 ${node} 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_node_ready "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后未就绪，请查看日志：docker logs --tail 100 ${node}"
    log_sub "等待 ${node} 回归集群（静态 seeds 自动组网，最多 ${CLUSTER_WAIT_TIMEOUT} 秒）..."
    if ! wait_cluster_count 3 "${CLUSTER_WAIT_TIMEOUT}" "emqx1"; then
      # 未自动回归时手动 join：非种子节点 join emqx1；种子节点 emqx1 不能 join 自己，改 join emqx2
      if [ "${node}" = "${SEED_NODE}" ]; then
        log_sub "未自动回归，手动执行 join emqx2@emqx2..."
        if ! docker exec "${node}" emqx ctl cluster join "emqx2@emqx2"; then
          die "节点 emqx1 手动 join emqx2 失败，请人工检查集群状态"
        fi
      else
        log_sub "未自动回归，手动执行 join emqx1@emqx1..."
        if ! docker exec "${node}" emqx ctl cluster join "emqx1@emqx1"; then
          die "节点 ${node} 手动 join emqx1 失败，请人工检查集群状态"
        fi
      fi
      wait_cluster_count 3 "${CLUSTER_WAIT_TIMEOUT}" "emqx1" \
        || die "节点 ${node} 未能回归集群，请人工检查：docker exec emqx1 emqx ctl cluster status"
    fi
    log_ok "节点 ${node} 已升级到 ${ver} 并回归集群（3 节点 running）"
  done
  # 全部完成：打印集群状态与三节点状态
  log_ok "滚动升级全部完成（emqx3 -> emqx2 -> emqx1 -> ${ver}）"
  echo "[INFO] 集群状态（emqx1 视角）："
  docker exec emqx1 emqx ctl cluster status || true
  for node in "${CLUSTER_NODES[@]}"; do
    v="$(version_of "${node}")"
    echo "[INFO] ${node}: $(docker exec "${node}" emqx ctl status 2>/dev/null || true)（版本：${v:-未知，镜像 tag emqx/emqx:${ver}}）"
  done
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local form="$1" running
  case "${form}" in
    single)
      command -v emqx >/dev/null 2>&1 || die "未找到 emqx 命令（裸机未安装或不在 PATH）"
      log_info "裸机单机验证：emqx ctl status + Dashboard 探活"
      if ! emqx ctl status; then
        die "emqx ctl status 校验失败（服务未运行？）"
      fi
      probe_dashboard "http://127.0.0.1:18083"
      log_ok "裸机单机 EMQX 验证通过"
      ;;
    docker)
      require_compose
      log_info "Docker 单机验证：running 断言 + ctl status + Dashboard 探活"
      (cd "${DOCKER_DIR}" && docker compose ps)
      running="$(docker inspect -f '{{.State.Running}}' emqx 2>/dev/null || true)"
      [ "${running}" = "true" ] || die "容器 emqx 不在 running 状态（docker inspect 结果：${running:-容器不存在}）"
      if ! docker exec emqx emqx ctl status; then
        die "容器内 emqx ctl status 校验失败"
      fi
      probe_dashboard "http://127.0.0.1:18083"
      log_ok "Docker 单机 EMQX 验证通过"
      ;;
    cluster)
      require_compose
      log_info "集群验证：执行 ${CLUSTER_DIR}/verify.sh"
      if ! bash "${CLUSTER_DIR}/verify.sh"; then
        die "verify.sh 校验未通过，详情见上方输出"
      fi
      log_ok "集群验证通过（cluster status + broker stats + 跨节点路由）"
      ;;
  esac
}

# ------------------------------ 参数解析与分发 --------------------------------
ASSUME_YES=0
ARGS=()
for a in "$@"; do
  case "${a}" in
    -y|--yes) ASSUME_YES=1 ;;      # 全局 -y：跳过确认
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
    echo "[ERROR] 未知形态：${FORM}（可选 single | docker | cluster | cluster-binary）" >&2
    usage
    exit 1
    ;;
esac
if [ "$#" -gt 0 ]; then shift; fi
if [ "$#" -gt 0 ]; then shift; fi

NODE_ARG="${1:-}"
VER_ARG="${1:-}"

case "${ACTION}" in
  deploy)  log_info "开始动作：${FORM} deploy";  do_deploy "${FORM}" ;;
  status)  log_info "开始动作：${FORM} status";  do_status "${FORM}" ;;
  start|stop|restart)
           log_info "开始动作：${FORM} ${ACTION}"; do_service "${FORM}" "${ACTION}" ;;
  node-leave)
           [ "${FORM}" = "cluster" ] || die "node-leave 仅支持 cluster 形态"
           log_info "开始动作：cluster node-leave ${NODE_ARG}"
           do_node_leave "${NODE_ARG}" ;;
  node-join)
           [ "${FORM}" = "cluster" ] || die "node-join 仅支持 cluster 形态"
           log_info "开始动作：cluster node-join ${NODE_ARG}"
           do_node_join "${NODE_ARG}" ;;
  upgrade)
           log_info "开始动作：${FORM} upgrade ${VER_ARG}"
           do_upgrade "${FORM}" "${VER_ARG}" ;;
  verify)  log_info "开始动作：${FORM} verify";  do_verify "${FORM}" ;;
  ""|help)
           usage
           exit 0
           ;;
  *)
           die "未知动作：${ACTION}（执行 ./manage.sh help 查看用法）"
           ;;
esac
