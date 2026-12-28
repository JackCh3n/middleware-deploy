#!/usr/bin/env bash
# =============================================================================
# MinIO 一键运维脚本 manage.sh —— 三种部署形态统一运维入口
#
# 形态：
#   single   裸机单机（01-standalone，systemd 服务 minio，9000/9001）
#   docker   Docker 单机（02-docker，容器名 minio）
#   cluster  4 节点分布式集群（03-cluster，minio1~minio4，EC:2）
#   cluster-binary  4 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）
#
# 版本：RELEASE.2025-10-15T17-29-55Z（社区版已改为 source-only，镜像由
#       ../02-docker/Dockerfile 从固定源码 tag 构建，离线机用 docker load 导入）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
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

CLUSTER_NODES=(minio1 minio2 minio3 minio4)
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-ChangeMe_123}"
NODE_WAIT_TIMEOUT=120               # 单节点等待 healthy 超时（秒）
CLUSTER_WAIT_TIMEOUT=120            # 等待 4 节点 online 超时（秒）
MC_CONFIG_DIR_CONTAINER="/tmp/.mc-manage"
MC_CONFIG_DIR_LOCAL=""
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
  single   裸机单机（01-standalone，systemd 服务 minio）
  docker   Docker 单机（02-docker，容器名 minio）
  cluster  4 节点分布式集群（03-cluster，minio1~minio4）
  cluster-binary  4 节点裸机二进制集群（04-cluster-binary，systemd，每台 1 节点）

动作矩阵：
  三形态通用：
    deploy                  部署（single=install-minio.sh，需 root；
                            docker=compose up -d + 等待 healthy；cluster=deploy.sh 一键组网）
    status                  查看状态（服务/容器/版本/健康检查；cluster 附 mc admin info）
    start | stop | restart  服务启停（single=systemctl；docker/cluster=docker compose）
    verify                  验证（single/docker=健康 + mc 读写；cluster=verify.sh）
  仅 cluster：
    node-stop <节点>        单节点停机（故障演练，节点取值 minio1~minio4）
    node-start <节点>       单节点恢复并等待 healthy
  升级：
    upgrade <镜像tag> [-y]  single=打印手动升级步骤（不自动执行）；
                            docker=替换镜像 tag + 重建容器 + 等待 healthy；
                            cluster=逐节点滚动重建 minio1 -> minio4（每次 3 节点在线）

环境变量：
  MINIO_ROOT_USER / MINIO_ROOT_PASSWORD  验证时使用的账号密码（默认与 compose/install 一致，
                                        修改 compose 后请同步通过环境变量传入）

示例：
  ./manage.sh single deploy                 # 裸机一键安装
  ./manage.sh docker deploy                 # Docker 单机启动
  ./manage.sh cluster deploy                # 一键 4 节点分布式集群
  ./manage.sh cluster verify                # 4 节点 online + 跨节点对象读写
  ./manage.sh cluster node-stop minio4      # 停单节点（故障演练）
  ./manage.sh cluster node-start minio4
  ./manage.sh cluster upgrade RELEASE.2025-10-15T17-29-55Z -y
  ./manage.sh help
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

validate_tag() {  # 镜像 tag：RELEASE.2025-... 或普通 tag
  local tag="$1"
  printf '%s' "${tag}" | grep -Eq '^[a-zA-Z0-9][a-zA-Z0-9._-]*$' \
    || die "镜像 tag 非法：${tag}"
}

validate_node() {
  case "${1:-}" in
    minio1|minio2|minio3|minio4) ;;
    *) die "节点参数无效：${1:-（空）}，可选 minio1 | minio2 | minio3 | minio4" ;;
  esac
}

compose_image_tag() {  # $1=compose 文件 $2=服务名（为空则任意第一个匹配）
  awk -v svc="${2:-}" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = (svc == "" || $1 == svc ":") }
    (svc == "" || insvc) && /image:[[:space:]]*minio\/minio:/ {
      sub(/^.*image:[[:space:]]*minio\/minio:/, "")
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
    insvc && /image:[[:space:]]*minio\/minio:/ {
      sub(/minio\/minio:[^[:space:]]*/, "minio/minio:" tag)
    }
    { print }
  ' "${file}" > "${tmp}" && mv "${tmp}" "${file}"
}

backup_compose_file() {
  local file="$1" bak
  bak="${file}.bak-$(date +%Y%m%d%H%M%S)"
  cp -a "${file}" "${bak}"
  log_sub "已备份：${bak}"
}

container_state() {  # $1=容器名：输出 "status/health"
  local c="$1"
  printf '%s/%s' \
    "$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || echo missing)" \
    "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || echo none)"
}

container_healthy() {
  local c="$1" st health
  st="$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${c}" 2>/dev/null || true)"
  [ "${st}" = "running" ] && [ "${health}" = "healthy" ]
}

wait_container_healthy() {  # $1=容器名 $2=超时秒
  local c="$1" timeout="${2:-${NODE_WAIT_TIMEOUT}}" waited=0
  while :; do
    if container_healthy "${c}"; then return 0; fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待容器 ${c} healthy 超时（${timeout} 秒，当前：$(container_state "${c}")）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

probe_health() {  # $1=URL
  local url="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${url}" 2>/dev/null || true)"
  [ "${code}" = "200" ]
}

mc_in_container() {  # $1=容器名，其余为 mc 参数（使用独立配置目录）
  local c="$1"
  shift
  docker exec -e MC_CONFIG_DIR="${MC_CONFIG_DIR_CONTAINER}" "${c}" /usr/bin/mc "$@"
}

mc_alias_setup() {  # $1=容器名 $2=endpoint
  mc_in_container "$1" alias set local "$2" "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null
}

cluster_online_count() {
  local out
  out="$(mc_in_container minio1 admin info --json local 2>/dev/null || true)"
  printf '%s' "${out}" | grep -oE '"state":[[:space:]]*"online"' | wc -l | tr -d '[:space:]'
}

wait_cluster_online() {  # $1=期望在线数 $2=超时秒
  local expect="${1:-4}" timeout="${2:-${CLUSTER_WAIT_TIMEOUT}}" waited=0 cnt=0
  while :; do
    if mc_alias_setup minio1 "http://127.0.0.1:9000" 2>/dev/null; then
      cnt="$(cluster_online_count)"
      if [ "${cnt}" = "${expect}" ]; then return 0; fi
    fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待集群 ${expect} 节点 online 超时（${timeout} 秒），当前 ${cnt}" >&2
      return 1
    fi
    sleep 3
    waited=$((waited + 3))
  done
}

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local form="$1"
  case "${form}" in
    single)
      require_root
      log_info "裸机单机部署：执行 ${SINGLE_DIR}/install-minio.sh"
      bash "${SINGLE_DIR}/install-minio.sh"
      log_ok "裸机单机 MinIO 部署完成"
      ;;
    docker)
      require_compose
      [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
      log_info "Docker 单机部署：docker compose up -d"
      (cd "${DOCKER_DIR}" && docker compose up -d) \
        || die "docker compose up -d 失败。离线环境请先 docker load 导入固定 tag 镜像（见 02-docker/README.md）"
      log_sub "等待容器 minio healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
      wait_container_healthy "minio" "${NODE_WAIT_TIMEOUT}" \
        || die "容器 minio 未就绪，请查看日志：docker logs --tail 100 minio"
      log_ok "Docker 单机 MinIO 已运行：$(docker exec minio /usr/bin/minio --version 2>/dev/null | head -n 1 || true)"
      ;;
    cluster)
      require_compose
      [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
      log_info "4 节点分布式集群部署：执行 ${CLUSTER_DIR}/deploy.sh"
      bash "${CLUSTER_DIR}/deploy.sh"
      log_ok "4 节点分布式集群部署完成"
      ;;
  esac
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local form="$1" fail=0 n tag
  case "${form}" in
    single)
      systemctl status minio --no-pager -l 2>&1 || fail=1
      echo "----- 版本 / 健康检查 -----"
      minio --version 2>&1 | head -n 1 || true
      if probe_health "http://127.0.0.1:9000/minio/health/live"; then
        echo "健康检查：HTTP 200（http://127.0.0.1:9000/minio/health/live）"
      else
        echo "健康检查：失败"; fail=1
      fi
      if [ "${fail}" -eq 1 ]; then die "裸机单机 MinIO 状态异常"; fi
      log_ok "裸机单机 MinIO 运行正常"
      ;;
    docker)
      require_compose
      (cd "${DOCKER_DIR}" && docker compose ps)
      echo "----- 镜像 / 版本 / 健康检查 -----"
      tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "minio")"
      echo "镜像 tag：minio/minio:${tag}"
      docker exec minio /usr/bin/minio --version 2>&1 | head -n 1 || fail=1
      if probe_health "http://127.0.0.1:9000/minio/health/live"; then
        echo "健康检查：HTTP 200"
      else
        echo "健康检查：失败"; fail=1
      fi
      if [ "${fail}" -eq 1 ]; then die "Docker 单机 MinIO 状态异常"; fi
      log_ok "Docker 单机 MinIO 运行正常"
      ;;
    cluster)
      require_compose
      (cd "${CLUSTER_DIR}" && docker compose ps)
      echo "----- 节点版本 -----"
      for n in "${CLUSTER_NODES[@]}"; do
        printf '  %s: %s  (%s)\n' "${n}" \
          "$(docker exec "${n}" /usr/bin/minio --version 2>/dev/null | head -n 1 || echo 不可用)" \
          "$(container_state "${n}")"
      done
      echo "----- mc admin info local -----"
      mc_alias_setup minio1 "http://127.0.0.1:9000" || die "mc alias set 失败（minio1 未运行？）"
      mc_in_container minio1 admin info local || fail=1
      if [ "${fail}" -eq 1 ]; then die "集群状态异常"; fi
      log_ok "集群 4 节点 online：$(cluster_online_count)/4"
      ;;
  esac
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=形态 $2=start|stop|restart
  local form="$1" action="$2" n
  case "${form}" in
    single)
      require_root
      command -v minio >/dev/null 2>&1 || die "未找到 minio 命令（裸机未安装）"
      log_info "裸机服务操作：systemctl ${action} minio"
      systemctl "${action}" minio
      if [ "${action}" != "stop" ]; then
        sleep 2
        probe_health "http://127.0.0.1:9000/minio/health/live" \
          || die "MinIO 启动后健康检查失败，请查看：journalctl -u minio -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} minio 完成（$(systemctl is-active minio 2>/dev/null || true)）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机操作：docker compose ${action}"
      (cd "${DOCKER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        wait_container_healthy "minio" "${NODE_WAIT_TIMEOUT}" \
          || die "容器 minio 未就绪，请查看日志：docker logs --tail 100 minio"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster)
      require_compose
      log_info "集群操作：docker compose ${action}"
      (cd "${CLUSTER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        for n in "${CLUSTER_NODES[@]}"; do
          wait_container_healthy "${n}" "${NODE_WAIT_TIMEOUT}" \
            || die "节点 ${n} 未就绪，请查看日志：docker logs --tail 100 ${n}"
        done
        wait_cluster_online 4 "${CLUSTER_WAIT_TIMEOUT}" \
          || die "集群未恢复 4 节点 online，请执行：docker exec minio1 /usr/bin/mc admin info local（先 alias set）"
      fi
      log_ok "docker compose ${action} 完成"
      ;;
  esac
}

# ------------------------------ 动作：node-stop / node-start -------------------
do_node_action() {  # $1=stop|start $2=节点名
  local op="$1" node="$2"
  validate_node "${node}"
  require_compose
  if [ "${op}" = "stop" ]; then
    log_info "单节点停机（故障演练）：docker stop ${node}"
    docker stop "${node}" >/dev/null
    log_sub "等待集群状态更新（3 online / 1 offline）..."
    sleep 3
    if mc_alias_setup minio1 "http://127.0.0.1:9000" 2>/dev/null; then
      log_sub "当前 online 节点数：$(cluster_online_count)/4"
    fi
    log_ok "节点 ${node} 已停机"
    log_sub "恢复命令：./manage.sh cluster node-start ${node}"
  else
    log_info "单节点恢复：docker start ${node}"
    docker start "${node}" >/dev/null
    wait_container_healthy "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 启动后未 healthy，请查看日志：docker logs --tail 100 ${node}"
    wait_cluster_online 4 "${CLUSTER_WAIT_TIMEOUT}" \
      || die "集群未恢复到 4 节点 online"
    log_ok "节点 ${node} 已恢复（4 节点 online）"
  fi
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local form="$1" key val got
  case "${form}" in
    single)
      command -v minio >/dev/null 2>&1 || die "未找到 minio 命令（裸机未安装）"
      log_info "裸机单机验证：健康检查 + 版本 + S3 读写（需 mc）"
      probe_health "http://127.0.0.1:9000/minio/health/live" || die "健康检查失败（9000/minio/health/live）"
      minio --version | head -n 1
      if command -v mc >/dev/null 2>&1; then
        MC_CONFIG_DIR_LOCAL="$(mktemp -d)"
        trap 'rm -rf "${MC_CONFIG_DIR_LOCAL}"' EXIT
        MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc alias set local http://127.0.0.1:9000 \
          "${MINIO_ROOT_USER}" "${MINIO_ROOT_PASSWORD}" >/dev/null || die "mc alias set 失败"
        key="minio-verify-$$-$(date +%s)"
        val="ok-$(date +%s)"
        tmpf="$(mktemp)"
        printf '%s\n' "${val}" > "${tmpf}"
        MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc mb "local/${key}" >/dev/null || die "mc mb 失败"
        MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc cp "${tmpf}" "local/${key}/x.txt" >/dev/null || die "mc cp 失败"
        got="$(MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc cat "local/${key}/x.txt" | tr -d '\r')"
        [ "${got}" = "${val}" ] || die "mc 读取不一致：期望 ${val}，实际 ${got}"
        MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc rm "local/${key}/x.txt" >/dev/null 2>&1 || true
        MC_CONFIG_DIR="${MC_CONFIG_DIR_LOCAL}" mc rb "local/${key}" >/dev/null 2>&1 || true
        rm -f "${tmpf}"
      else
        log_warn "未找到 mc，跳过 S3 读写校验（健康检查已通过）"
      fi
      log_ok "裸机单机 MinIO 验证通过"
      ;;
    docker)
      require_compose
      log_info "Docker 单机验证：healthy + 健康检查 + 镜像内 mc 读写"
      container_healthy "minio" || die "容器 minio 不在 running/healthy 状态（$(container_state minio)）"
      probe_health "http://127.0.0.1:9000/minio/health/live" || die "健康检查失败"
      docker exec minio /usr/bin/minio --version 2>&1 | head -n 1
      mc_alias_setup minio "http://127.0.0.1:9000" || die "镜像内 mc alias set 失败"
      key="minio-verify-$$-$(date +%s)"
      val="ok-$(date +%s)"
      docker exec minio sh -c "printf '%s\n' '${val}' > /tmp/mc-verify.txt"
      mc_in_container minio mb "local/${key}" >/dev/null || die "mc mb 失败"
      mc_in_container minio cp /tmp/mc-verify.txt "local/${key}/x.txt" >/dev/null || die "mc cp 失败"
      got="$(mc_in_container minio cat "local/${key}/x.txt" | tr -d '\r')"
      [ "${got}" = "${val}" ] || die "mc 读取不一致：期望 ${val}，实际 ${got}"
      mc_in_container minio rb --force "local/${key}" >/dev/null 2>&1 || true
      docker exec minio rm -rf "${MC_CONFIG_DIR_CONTAINER}" /tmp/mc-verify.txt >/dev/null 2>&1 || true
      log_ok "Docker 单机 MinIO 验证通过"
      ;;
    cluster)
      require_compose
      log_info "集群验证：执行 ${CLUSTER_DIR}/verify.sh"
      bash "${CLUSTER_DIR}/verify.sh"
      log_ok "集群验证通过（4 节点 healthy / 4 online / 跨节点对象读写一致）"
      ;;
  esac
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {
  local form="$1" tag="$2"
  [ -n "${tag}" ] || die "用法：./manage.sh ${form} upgrade <镜像tag> [-y]，例如 RELEASE.2025-10-15T17-29-55Z"
  validate_tag "${tag}"
  case "${form}" in
    single) upgrade_single "${tag}" ;;
    docker) upgrade_docker "${tag}" ;;
    cluster) upgrade_cluster "${tag}" ;;
  esac
}

upgrade_single() {  # $1=目标 tag
  local tag="$1" cur="未知"
  if command -v minio >/dev/null 2>&1; then
    cur="$(minio --version 2>/dev/null | head -n 1 || true)"
    [ -n "${cur}" ] || cur="未知"
  fi
  log_info "裸机升级路径输出：${cur} -> ${tag}（脚本不自动执行）"
  cat <<EOF
[INFO] MinIO 社区版已改为 source-only 分发（最后 tag RELEASE.2025-10-15T17-29-55Z），
       升级目标需自行从源码构建或获得新版本静态二进制，建议步骤：
  1. 备份数据目录与配置：
       cp -a /var/lib/minio/data /var/lib/minio/data.bak-\$(date +%F-%H%M%S)
       cp -a /etc/minio /etc/minio.bak-\$(date +%F-%H%M%S)
  2. 获取新版本二进制 minio/mc（固定源码 tag 构建，或官方发布制品），校验版本：
       minio --version
  3. 替换并重启：
       sudo systemctl stop minio
       sudo install -m 0755 minio /usr/local/bin/minio && sudo install -m 0755 mc /usr/local/bin/mc
       sudo systemctl start minio
  4. 验证：curl -fsS http://127.0.0.1:9000/minio/health/live && minio --version
  5. 回滚：恢复旧二进制（备份 /usr/local/bin/minio）后 systemctl restart minio；
     数据目录变更注意跨版本兼容，升级前务必保留备份。目标 tag：${tag}
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

check_new_image() {  # $1=目标镜像完整名
  docker image inspect "$1" >/dev/null 2>&1 \
    || die "本地未找到镜像 $1。离线环境请先在有网机器构建/docker save 并 docker load；或修改 02-docker/build-image.sh 的 MINIO_VERSION 后构建"
}

upgrade_docker() {  # $1=目标 tag
  local tag="$1" cur_tag
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "minio")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 minio 服务镜像 tag"
  check_new_image "minio/minio:${tag}"
  confirm_danger "将 Docker 单机 MinIO 由 minio/minio:${cur_tag} 升级到 minio/minio:${tag}（服务短暂中断）" || exit 1
  log_info "Docker 单机升级：minio/minio:${cur_tag} -> minio/minio:${tag}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  set_service_image "minio" "${tag}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "minio")" = "${tag}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "重建容器：docker compose up -d --no-deps minio"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps minio)
  log_sub "等待容器 minio healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
  wait_container_healthy "minio" "${NODE_WAIT_TIMEOUT}" \
    || die "升级后容器 minio 未就绪，请查看日志：docker logs --tail 100 minio"
  log_ok "Docker 单机 MinIO 升级完成，运行版本：$(docker exec minio /usr/bin/minio --version 2>/dev/null | head -n 1 || true)"
}

upgrade_cluster() {  # $1=目标 tag，逐节点滚动重建
  local tag="$1" node cur_tag
  require_compose
  [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    container_healthy "${node}" || die "节点 ${node} 未 healthy，滚动升级要求四节点全部健康"
  done
  cur_tag="$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "minio1")"
  [ -n "${cur_tag}" ] || die "未能从 ${CLUSTER_COMPOSE_FILE} 解析出 minio1 镜像 tag"
  check_new_image "minio/minio:${tag}"
  confirm_danger "滚动升级 MinIO 4 节点集群：minio/minio:${cur_tag} -> minio/minio:${tag}（逐节点重建，每次保持 3 节点在线可读写）" || exit 1
  log_info "集群滚动升级开始：目标 minio/minio:${tag}"
  backup_compose_file "${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    log_info "===== 滚动升级节点 ${node} ====="
    set_service_image "${node}" "${tag}" "${CLUSTER_COMPOSE_FILE}"
    [ "$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "${node}")" = "${tag}" ] \
      || die "镜像 tag 修改失败（服务 ${node}），请检查 ${CLUSTER_COMPOSE_FILE}"
    log_sub "重建容器：docker compose up -d --no-deps ${node}"
    (cd "${CLUSTER_DIR}" && docker compose up -d --no-deps "${node}")
    log_sub "等待 ${node} healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_container_healthy "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后未就绪，请查看日志：docker logs --tail 100 ${node}"
    log_sub "等待集群 4 节点全部 online..."
    if [ "${node}" != "minio1" ]; then
      wait_cluster_online 4 "${CLUSTER_WAIT_TIMEOUT}" \
        || die "节点 ${node} 升级后集群未恢复 4 节点 online"
    else
      # minio1 重建期间 mc 从 minio1 执行可能短暂失败，等待其 healthy 后稍候即可
      sleep 5
      wait_cluster_online 4 "${CLUSTER_WAIT_TIMEOUT}" \
        || die "节点 ${node} 升级后集群未恢复 4 节点 online"
    fi
    log_ok "节点 ${node} 已升级到 ${tag} 并回归集群"
  done
  log_ok "集群滚动升级全部完成（minio1 -> minio4 -> ${tag}）"
  mc_in_container minio1 admin info local || true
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
