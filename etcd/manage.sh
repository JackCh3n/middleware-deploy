#!/usr/bin/env bash
# =============================================================================
# etcd 一键运维脚本 manage.sh —— 四种部署形态统一运维入口
#
# 形态：
#   single          裸机单机（01-standalone，systemd 服务 etcd，127.0.0.1:2379）
#   docker          Docker 单机（02-docker，容器名 etcd）
#   cluster         3 节点 Raft 集群（03-cluster，Docker Compose，etcd1/etcd2/etcd3）
#   cluster-binary  3 节点 Raft 集群（04-cluster-binary，裸机二进制 + systemd，每台 1 节点）
#
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#   全局参数 -y：跳过交互确认（破坏性动作 upgrade 默认要求输入 yes）
#
# 版本：etcd v3.7.5（裸机二进制 / Docker 镜像 quay.io/coreos/etcd:v3.7.5）
# 注意：etcdctl 3.x 默认使用 v3 API，不要设置 ETCDCTL_API=3（v3.7.5 会告警）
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
BINARY_CONF_FILE="/etc/etcd/etcd.conf.yml"       # 裸机二进制集群节点配置（解析 initial-cluster）
BINARY_CLIENT_PORT=2379                          # 裸机二进制集群客户端端口
BINARY_SERVICE_WAIT_TIMEOUT="${BINARY_SERVICE_WAIT_TIMEOUT:-60}"  # 本机端口就绪等待（秒）

CLUSTER_NODES=(etcd1 etcd2 etcd3)
NODE_WAIT_TIMEOUT=120               # 单节点等待 healthy 的超时（秒）
CLUSTER_WAIT_TIMEOUT=90             # 等待集群收敛超时（秒）
ETCDCTL_BIN="/usr/local/bin/etcdctl"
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
  single          裸机单机（01-standalone，systemd 服务 etcd）
  docker          Docker 单机（02-docker，容器名 etcd）
  cluster         3 节点集群（03-cluster，Docker Compose，etcd1/etcd2/etcd3）
  cluster-binary  3 节点集群（04-cluster-binary，裸机二进制 + systemd，每台 1 节点）

动作矩阵：
  四形态通用：
    deploy                  部署（single=执行 install-etcd.sh，需 root；
                            docker=compose up -d 并等待 healthy；
                            cluster=执行 deploy.sh 一键组网；
                            cluster-binary=执行 04-cluster-binary/install-etcd-node.sh 部署本机节点，
                            需提前设置 ETCD_CLUSTER_NODES，三台都部署后执行 verify）
    status                  查看状态（single=systemctl+健康+成员；
                            docker=compose ps+容器健康；cluster=三节点健康+成员+leader；
                            cluster-binary=本机 systemd+集群 endpoint health/member/status）
    start | stop | restart  服务启停（single/cluster-binary=systemctl；
                            docker/cluster=docker compose；cluster-binary 仅操作本机节点）
    verify                  验证（single/docker=健康+put/get；cluster=执行 03-cluster/verify.sh；
                            cluster-binary=执行 04-cluster-binary/verify.sh）
  升级：
    upgrade <版本> [-y]     single/cluster-binary=打印手动升级步骤（不自动执行）；
                            docker=替换镜像 tag + up -d --no-deps + 等待 healthy；
                            cluster=逐节点滚动升级 etcd1 -> etcd2 -> etcd3（每次 2 节点可用）

参数：
  <版本>     形如 3.7.6 或 v3.7.6（Docker 形态对应镜像 tag quay.io/coreos/etcd:v3.7.6；
             裸机形态对应官方 tarball 版本）
  -y         全局参数，位置不限；跳过交互确认

示例：
  ./manage.sh single deploy                 # 裸机一键安装
  ./manage.sh docker deploy                 # Docker 单机启动
  ./manage.sh cluster deploy                # 一条命令拉起 Docker 3 节点集群 + 校验
  ./manage.sh cluster verify                # 成员/leader/跨节点读写校验
  ./manage.sh cluster upgrade v3.7.6 -y     # Docker 集群滚动升级三节点
  ./manage.sh docker upgrade 3.7.6          # Docker 单机换镜像升级
  # 裸机二进制 3 节点集群（在三台机器上分别执行 deploy）：
  sudo ETCD_CLUSTER_NODES="etcd1=192.168.10.11,etcd2=192.168.10.12,etcd3=192.168.10.13" \
       ./manage.sh cluster-binary deploy
  ./manage.sh cluster-binary verify         # 三节点健康/成员/leader/跨节点读写
  ./manage.sh cluster-binary status         # 本机服务 + 三节点健康/成员/leader
  ./manage.sh cluster-binary restart        # 重启本机 etcd 节点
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

validate_version() {  # 接受 3.7.6 / v3.7.6
  local ver="$1"
  if ! printf '%s' "${ver}" | grep -Eq '^v?[0-9]+(\.[0-9]+)+(-[0-9A-Za-z.]+)?$'; then
    die "版本号格式应为 X.Y.Z（例如 3.7.6 或 v3.7.6），当前输入：${ver}"
  fi
}

compose_image_tag() {  # $1=compose 文件 $2=服务名，输出 etcd 镜像 tag
  awk -v svc="$2" '
    /^[A-Za-z0-9_.-]+:/ { insvc = 0 }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { insvc = ($1 == svc ":") }
    insvc && /image:[[:space:]]*quay.io\/coreos\/etcd:/ {
      sub(/^.*image:[[:space:]]*quay.io\/coreos\/etcd:/, "")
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
    insvc && /image:[[:space:]]*quay.io\/coreos\/etcd:/ {
      sub(/quay.io\/coreos\/etcd:[^[:space:]]*/, "quay.io/coreos/etcd:" tag)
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

container_ready() {  # $1=容器名：running + healthy
  local c="$1" running health
  running="$(docker inspect -f '{{.State.Running}}' "${c}" 2>/dev/null || true)"
  health="$(docker inspect -f '{{.State.Health.Status}}' "${c}" 2>/dev/null || true)"
  [ "${running}" = "true" ] && [ "${health}" = "healthy" ]
}

wait_container_ready() {  # $1=容器名 $2=超时秒
  local c="$1" timeout="${2:-${NODE_WAIT_TIMEOUT}}" waited=0
  while :; do
    if container_ready "${c}"; then return 0; fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待容器 ${c} healthy 超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

etcdctl_in() {  # $1=容器名 $2=endpoints，其余为 etcdctl 参数
  local c="$1" eps="$2"
  shift 2
  docker exec "${c}" "${ETCDCTL_BIN}" --endpoints="${eps}" "$@"
}

node_is_leader() {  # $1=容器名 $2=endpoints：比较 endpoint status -w fields 的 MemberID 与 Leader
  local c="$1" eps="$2" out member_id leader_id
  out="$(etcdctl_in "${c}" "${eps}" endpoint status -w fields 2>/dev/null)" || return 1
  member_id="$(printf '%s\n' "${out}" | awk -F':' '/"MemberID"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  leader_id="$(printf '%s\n' "${out}" | awk -F':' '/"Leader"/ {gsub(/[^0-9]/, "", $2); print $2; exit}')"
  [ -n "${member_id}" ] && [ "${member_id}" = "${leader_id}" ]
}

cluster_ready_count() {  # 输出 health --cluster 中健康 endpoint 数
  local out
  out="$(etcdctl_in etcd1 "http://etcd1:2379,http://etcd2:2379,http://etcd3:2379" endpoint health --cluster 2>/dev/null || true)"
  printf '%s\n' "${out}" | grep -c 'is healthy' || true
}

# ------------------------------ 裸机二进制集群辅助函数 -----------------------
binary_etcdctl() {  # 输出可执行的 etcdctl 路径
  if [ -x "${ETCDCTL_BIN}" ]; then
    printf '%s' "${ETCDCTL_BIN}"
  elif command -v etcdctl >/dev/null 2>&1; then
    command -v etcdctl
  else
    return 1
  fi
}

binary_cluster_endpoints() {  # 从 /etc/etcd/etcd.conf.yml 的 initial-cluster 解析客户端 endpoints
  local conf="${BINARY_CONF_FILE}" line entry val host eps=""
  [ -f "${conf}" ] || return 1
  line="$(sed -n 's/^[[:space:]]*initial-cluster:[[:space:]]*//p' "${conf}" | head -n 1 | tr -d '\r')"
  [ -n "${line}" ] || return 1
  line="${line//\"/}"; line="${line//\'/}"; line="${line// /}"
  IFS=',' read -r -a entries <<< "${line}"
  for entry in "${entries[@]}"; do
    [ -n "${entry}" ] || continue
    val="${entry#*=}"
    host="${val#*://}"
    host="${host%%:*}"
    [ -n "${host}" ] || return 1
    [ -n "${eps}" ] && eps+=","
    eps+="http://${host}:${BINARY_CLIENT_PORT}"
  done
  [ -n "${eps}" ] || return 1
  printf '%s' "${eps}"
}

binary_port_open() {  # 本机 etcd 客户端端口是否监听
  (exec 3<>"/dev/tcp/127.0.0.1/${BINARY_CLIENT_PORT}") 2>/dev/null
}

wait_binary_local_ready() {  # 等待本机 etcd 进程运行 + 2379 端口监听（Type=notify 在无多数派时可能处于 activating）
  local timeout="${1:-${BINARY_SERVICE_WAIT_TIMEOUT}}" waited=0 main_pid=""
  while :; do
    main_pid="$(systemctl show -p MainPID etcd 2>/dev/null | cut -d= -f2 || true)"
    if [ -n "${main_pid}" ] && [ "${main_pid}" != "0" ] && kill -0 "${main_pid}" 2>/dev/null && binary_port_open; then
      return 0
    fi
    if [ "${waited}" -ge "${timeout}" ]; then
      echo "[WARN] 等待本机 etcd 启动/监听 ${BINARY_CLIENT_PORT} 超时（${timeout} 秒）" >&2
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
}

# ------------------------------ 动作：deploy ----------------------------------
do_deploy() {
  local form="$1"
  case "${form}" in
    single)
      require_root
      log_info "裸机单机部署：执行 ${SINGLE_DIR}/install-etcd.sh"
      bash "${SINGLE_DIR}/install-etcd.sh"
      log_ok "裸机单机 etcd 部署完成"
      ;;
    docker)
      require_compose
      [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
      log_info "Docker 单机部署：docker compose up -d"
      (cd "${DOCKER_DIR}" && docker compose up -d)
      log_sub "等待容器 etcd 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
      wait_container_ready "etcd" "${NODE_WAIT_TIMEOUT}" \
        || die "容器 etcd 未就绪，请查看日志：docker logs --tail 100 etcd"
      log_ok "Docker 单机 etcd 已运行：$(docker exec etcd /usr/local/bin/etcd --version 2>/dev/null | head -n 1 || true)"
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
      [ -f "${CLUSTER_BINARY_DIR}/install-etcd-node.sh" ] || die "未找到 ${CLUSTER_BINARY_DIR}/install-etcd-node.sh"
      [ -n "${ETCD_CLUSTER_NODES:-}" ] || die "cluster-binary 部署本机节点需要设置 ETCD_CLUSTER_NODES=\"etcd1=IP1,etcd2=IP2,etcd3=IP3\""
      log_info "裸机二进制集群部署（仅本机节点）：执行 ${CLUSTER_BINARY_DIR}/install-etcd-node.sh"
      bash "${CLUSTER_BINARY_DIR}/install-etcd-node.sh"
      log_ok "本机 etcd 节点部署完成；请在三台节点都执行 deploy 后运行：./manage.sh cluster-binary verify"
      ;;
  esac
}

# ------------------------------ 动作：status ----------------------------------
do_status() {
  local form="$1" fail=0 n out eps
  case "${form}" in
    single)
      systemctl status etcd --no-pager -l 2>&1 || fail=1
      echo "----- endpoint health -----"
      if ! etcdctl --endpoints=http://127.0.0.1:2379 endpoint health 2>&1; then
        fail=1
      fi
      echo "----- member list -----"
      etcdctl --endpoints=http://127.0.0.1:2379 member list -w table 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "裸机单机 etcd 状态异常"; fi
      log_ok "裸机单机 etcd 运行正常"
      ;;
    docker)
      require_compose
      (cd "${DOCKER_DIR}" && docker compose ps)
      echo "----- etcd 版本 / endpoint health -----"
      docker exec etcd /usr/local/bin/etcd --version 2>&1 | head -n 1 || true
      if ! etcdctl_in etcd "http://127.0.0.1:2379" endpoint health 2>&1; then
        fail=1
      fi
      if [ "${fail}" -eq 1 ]; then die "Docker 单机 etcd 未运行或健康检查失败"; fi
      log_ok "Docker 单机 etcd 运行正常"
      ;;
    cluster)
      require_compose
      (cd "${CLUSTER_DIR}" && docker compose ps)
      eps="http://etcd1:2379,http://etcd2:2379,http://etcd3:2379"
      for n in "${CLUSTER_NODES[@]}"; do
        echo "----- ${n} health -----"
        if ! etcdctl_in "${n}" "http://127.0.0.1:2379" endpoint health 2>&1; then
          fail=1
        fi
      done
      echo "----- endpoint status（三节点） -----"
      etcdctl_in etcd1 "${eps}" endpoint status -w table 2>&1 || fail=1
      echo "----- member list -----"
      etcdctl_in etcd1 "${eps}" member list -w table 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "集群存在异常节点"; fi
      log_ok "集群三节点运行正常"
      ;;
    cluster-binary)
      command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl（当前不是 systemd 环境）"
      local ctl eps
      ctl="$(binary_etcdctl)" || die "未找到 etcdctl（裸机二进制集群未安装）"
      eps="$(binary_cluster_endpoints)" || die "无法从 ${BINARY_CONF_FILE} 解析 initial-cluster（节点未安装或配置损坏）"
      systemctl status etcd --no-pager -l 2>&1 || fail=1
      echo "----- endpoint health --cluster -----"
      if ! "${ctl}" --endpoints="${eps}" endpoint health --cluster 2>&1; then
        fail=1
      fi
      echo "----- endpoint status（三节点） -----"
      "${ctl}" --endpoints="${eps}" endpoint status -w table 2>&1 || fail=1
      echo "----- member list -----"
      "${ctl}" --endpoints="${eps}" member list -w table 2>&1 || fail=1
      if [ "${fail}" -eq 1 ]; then die "裸机二进制集群或本机节点状态异常"; fi
      log_ok "裸机二进制集群三节点运行正常（本机 systemd etcd 正常）"
      ;;
  esac
}

# ------------------------------ 动作：start/stop/restart -----------------------
do_service() {  # $1=形态 $2=start|stop|restart
  local form="$1" action="$2" n
  case "${form}" in
    single)
      require_root
      command -v etcd >/dev/null 2>&1 || die "未找到 etcd 命令（裸机未安装）"
      log_info "裸机服务操作：systemctl ${action} etcd"
      systemctl "${action}" etcd
      if [ "${action}" != "stop" ]; then
        sleep 2
        etcdctl --endpoints=http://127.0.0.1:2379 endpoint health >/dev/null 2>&1 \
          || die "etcd 启动后健康检查失败，请查看：journalctl -u etcd -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} etcd 完成（$(systemctl is-active etcd 2>/dev/null || true)）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机操作：docker compose ${action}"
      (cd "${DOCKER_DIR}" && docker compose "${action}")
      if [ "${action}" != "stop" ]; then
        wait_container_ready "etcd" "${NODE_WAIT_TIMEOUT}" \
          || die "容器 etcd 未就绪，请查看日志：docker logs --tail 100 etcd"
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
        # 等待多数派恢复（3 节点集群至少 2 节点健康 + 1 leader）
        waited=0
        until [ "$(cluster_ready_count)" -ge 3 ]; do
          if [ "${waited}" -ge "${CLUSTER_WAIT_TIMEOUT}" ]; then
            die "集群未恢复 3 节点健康，请执行：docker exec etcd1 /usr/local/bin/etcdctl --endpoints=http://etcd1:2379,http://etcd2:2379,http://etcd3:2379 endpoint health --cluster"
          fi
          sleep 2
          waited=$((waited + 2))
        done
      fi
      log_ok "docker compose ${action} 完成"
      ;;
    cluster-binary)
      require_root
      command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl（当前不是 systemd 环境）"
      log_info "裸机二进制集群本机服务操作：systemctl ${action} etcd"
      if [ "${action}" = "stop" ]; then
        systemctl stop etcd
      else
        systemctl --no-block "${action}" etcd
      fi
      if [ "${action}" != "stop" ]; then
        log_sub "等待本机 etcd 启动并监听 ${BINARY_CLIENT_PORT}（最多 ${BINARY_SERVICE_WAIT_TIMEOUT} 秒）..."
        wait_binary_local_ready "${BINARY_SERVICE_WAIT_TIMEOUT}" \
          || die "本机 etcd 启动后未就绪，请查看：systemctl status etcd --no-pager && journalctl -u etcd -n 100 --no-pager"
      fi
      log_ok "systemctl ${action} etcd 完成（本机状态：$(systemctl is-active etcd 2>/dev/null || true)）"
      ;;
  esac
}

# ------------------------------ 动作：verify ----------------------------------
do_verify() {
  local form="$1" key val got
  case "${form}" in
    single)
      command -v etcdctl >/dev/null 2>&1 || die "未找到 etcdctl 命令（裸机未安装）"
      log_info "裸机单机验证：endpoint health + put/get/del"
      etcdctl --endpoints=http://127.0.0.1:2379 endpoint health || die "endpoint health 失败"
      key="/middleware-deploy/etcd/verify-$$-$(date +%s)"
      val="ok-$(date +%s)"
      etcdctl --endpoints=http://127.0.0.1:2379 put "${key}" "${val}" >/dev/null || die "put 失败"
      got="$(etcdctl --endpoints=http://127.0.0.1:2379 get "${key}" --print-value-only | tr -d '\r')"
      [ "${got}" = "${val}" ] || die "get 结果不一致（期望 ${val}，实际 ${got:-空}）"
      etcdctl --endpoints=http://127.0.0.1:2379 del "${key}" >/dev/null 2>&1 || true
      log_ok "裸机单机 etcd 验证通过（put/get/del）"
      ;;
    docker)
      require_compose
      log_info "Docker 单机验证：容器 running+healthy + put/get/del"
      container_ready "etcd" || die "容器 etcd 不在 running/healthy 状态"
      etcdctl_in etcd "http://127.0.0.1:2379" endpoint health || die "容器内 endpoint health 失败"
      key="/middleware-deploy/etcd/verify-$$-$(date +%s)"
      val="ok-$(date +%s)"
      etcdctl_in etcd "http://127.0.0.1:2379" put "${key}" "${val}" >/dev/null || die "put 失败"
      got="$(etcdctl_in etcd "http://127.0.0.1:2379" get "${key}" --print-value-only | tr -d '\r')"
      [ "${got}" = "${val}" ] || die "get 结果不一致（期望 ${val}，实际 ${got:-空}）"
      etcdctl_in etcd "http://127.0.0.1:2379" del "${key}" >/dev/null 2>&1 || true
      log_ok "Docker 单机 etcd 验证通过"
      ;;
    cluster)
      require_compose
      log_info "集群验证：执行 ${CLUSTER_DIR}/verify.sh"
      bash "${CLUSTER_DIR}/verify.sh"
      log_ok "集群验证通过（3 节点健康 / 3 成员 / 1 leader / 跨节点读写一致）"
      ;;
    cluster-binary)
      [ -f "${CLUSTER_BINARY_DIR}/verify.sh" ] || die "未找到 ${CLUSTER_BINARY_DIR}/verify.sh"
      log_info "裸机二进制集群验证：执行 ${CLUSTER_BINARY_DIR}/verify.sh"
      bash "${CLUSTER_BINARY_DIR}/verify.sh"
      log_ok "裸机二进制集群验证通过（3 节点健康 / 3 成员 / 1 leader / 跨节点读写一致）"
      ;;
  esac
}

# ------------------------------ 动作：upgrade ---------------------------------
do_upgrade() {
  local form="$1" ver="$2" tag cur
  [ -n "${ver}" ] || die "用法：./manage.sh ${form} upgrade <版本> [-y]，例如：./manage.sh ${form} upgrade 3.7.6"
  validate_version "${ver}"
  tag="v${ver#v}"
  case "${form}" in
    single) upgrade_single "${ver#v}" ;;
    docker) upgrade_docker "${tag}" ;;
    cluster) upgrade_cluster "${tag}" ;;
    cluster-binary) upgrade_cluster_binary "${ver#v}" ;;
  esac
}

upgrade_single() {  # $1=版本号（无 v）
  local ver="$1" cur="未知"
  if command -v etcd >/dev/null 2>&1; then
    cur="$(etcd --version 2>/dev/null | sed -n 's/^etcd Version:[[:space:]]*//p' | head -n 1 || true)"
    [ -n "${cur}" ] || cur="未知"
  fi
  log_info "裸机升级路径输出：${cur} -> ${ver}（脚本不自动执行，请在业务低峰期手动操作）"
  cat <<EOF
[INFO] 建议步骤（三节点集群应逐节点滚动升级，保持多数派可用）：
  1. 备份快照：
       etcdctl --endpoints=http://127.0.0.1:2379 snapshot save /var/lib/etcd/snapshot-\$(date +%F-%H%M%S).db
  2. 下载 v${ver} 静态二进制并校验后替换（保留旧二进制备份）：
       ETCD_VER=v${ver} ETCD_TARBALL=/path/etcd-v${ver}-linux-amd64.tar.gz bash ${SINGLE_DIR}/install-etcd.sh
       # 或手工解压后 cp etcd etcdctl etcdutl /usr/local/bin/ 并 systemctl restart etcd
  3. 启动并验证：
       sudo systemctl restart etcd
       etcdctl --endpoints=http://127.0.0.1:2379 endpoint health
       etcdctl --endpoints=http://127.0.0.1:2379 endpoint status -w table
  4. 回滚：恢复旧二进制后 systemctl restart etcd；数据目录 /var/lib/etcd 升级前建议整体备份
EOF
  log_ok "升级步骤已输出（未自动执行）"
}

upgrade_docker() {  # $1=目标 tag（vX.Y.Z）
  local tag="$1" cur_tag
  require_compose
  [ -f "${DOCKER_COMPOSE_FILE}" ] || die "未找到 ${DOCKER_COMPOSE_FILE}"
  cur_tag="$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "etcd")"
  [ -n "${cur_tag}" ] || die "未能从 ${DOCKER_COMPOSE_FILE} 解析出 etcd 服务镜像 tag"
  confirm_danger "将 Docker 单机 etcd 由 quay.io/coreos/etcd:${cur_tag} 升级到 quay.io/coreos/etcd:${tag}（服务短暂中断）" || exit 1
  log_info "Docker 单机升级：quay.io/coreos/etcd:${cur_tag} -> ${tag}"
  backup_compose_file "${DOCKER_COMPOSE_FILE}"
  set_service_image "etcd" "${tag}" "${DOCKER_COMPOSE_FILE}"
  [ "$(compose_image_tag "${DOCKER_COMPOSE_FILE}" "etcd")" = "${tag}" ] \
    || die "镜像 tag 修改失败，请人工检查 ${DOCKER_COMPOSE_FILE}"
  log_sub "拉取新镜像并重建容器：docker compose up -d --no-deps etcd"
  (cd "${DOCKER_DIR}" && docker compose up -d --no-deps etcd)
  log_sub "等待容器 etcd 就绪（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
  wait_container_ready "etcd" "${NODE_WAIT_TIMEOUT}" \
    || die "升级后容器 etcd 未就绪，请查看日志：docker logs --tail 100 etcd"
  log_ok "Docker 单机 etcd 升级完成，镜像 tag：quay.io/coreos/etcd:${tag}"
}

upgrade_cluster() {  # $1=目标 tag（vX.Y.Z），逐节点滚动升级
  local tag="$1" node cur_tag eps="http://etcd1:2379,http://etcd2:2379,http://etcd3:2379" waited
  require_compose
  [ -f "${CLUSTER_COMPOSE_FILE}" ] || die "未找到 ${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    container_ready "${node}" || die "节点 ${node} 未 healthy，滚动升级要求三节点全部健康"
  done
  cur_tag="$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "etcd1")"
  [ -n "${cur_tag}" ] || die "未能从 ${CLUSTER_COMPOSE_FILE} 解析出 etcd1 镜像 tag"
  confirm_danger "滚动升级 etcd 3 节点集群：quay.io/coreos/etcd:${cur_tag} -> ${tag}（逐节点重建，每次 2 节点保持多数派可用）" || exit 1
  log_info "集群滚动升级开始：目标 quay.io/coreos/etcd:${tag}"
  backup_compose_file "${CLUSTER_COMPOSE_FILE}"
  for node in "${CLUSTER_NODES[@]}"; do
    log_info "===== 滚动升级节点 ${node} ====="
    set_service_image "${node}" "${tag}" "${CLUSTER_COMPOSE_FILE}"
    [ "$(compose_image_tag "${CLUSTER_COMPOSE_FILE}" "${node}")" = "${tag}" ] \
      || die "镜像 tag 修改失败（服务 ${node}），请检查 ${CLUSTER_COMPOSE_FILE}"
    log_sub "重建容器：docker compose up -d --no-deps ${node}"
    (cd "${CLUSTER_DIR}" && docker compose up -d --no-deps "${node}")
    log_sub "等待 ${node} healthy（最多 ${NODE_WAIT_TIMEOUT} 秒）..."
    wait_container_ready "${node}" "${NODE_WAIT_TIMEOUT}" \
      || die "节点 ${node} 升级后未就绪，请查看日志：docker logs --tail 100 ${node}"
    # 等待集群恢复 3 节点健康（新节点回归后 Raft 重新达成多数派）
    waited=0
    until [ "$(cluster_ready_count)" -ge 3 ]; do
      if [ "${waited}" -ge "${CLUSTER_WAIT_TIMEOUT}" ]; then
        die "节点 ${node} 升级后集群未恢复 3 节点健康，请人工检查：docker exec etcd1 /usr/local/bin/etcdctl --endpoints=${eps} endpoint health --cluster"
      fi
      sleep 2
      waited=$((waited + 2))
    done
    log_ok "节点 ${node} 已升级到 ${tag} 并回归集群"
  done
  log_ok "滚动升级全部完成（etcd1 -> etcd2 -> etcd3 -> ${tag}）"
  echo "----- 当前成员与状态 -----"
  etcdctl_in etcd1 "${eps}" member list -w table || true
  etcdctl_in etcd1 "${eps}" endpoint status -w table || true
}

upgrade_cluster_binary() {  # $1=目标版本号（无 v），裸机二进制 3 节点滚动升级步骤
  local ver="$1" cur="未知" eps=""
  if command -v etcd >/dev/null 2>&1; then
    cur="$(etcd --version 2>/dev/null | sed -n 's/^etcd Version:[[:space:]]*//p' | head -n 1 || true)"
    [ -n "${cur}" ] || cur="未知"
  fi
  eps="$(binary_cluster_endpoints 2>/dev/null || true)"
  log_info "裸机二进制集群升级路径输出：${cur} -> ${ver}（逐节点滚动，每次保持 2/3 多数派可用；脚本不自动执行）"
  cat <<EOF
[INFO] 滚动升级步骤（etcd1 -> etcd2 -> etcd3，每台一次只升级 1 个节点）：
  1. 在任意节点保存快照并备份当前二进制/配置：
       ${ETCDCTL_BIN} --endpoints=${eps:-http://<节点IP>:2379} snapshot save /var/lib/etcd/snapshot-\$(date +%F-%H%M%S).db
       cp -a /etc/etcd/etcd.conf.yml /root/etcd.conf.yml.bak-\$(date +%F-%H%M%S)
       cp -a /usr/local/bin/{etcd,etcdctl,etcdutl} /root/ 2>/dev/null || true
  2. 准备 etcd-v${ver}-linux-amd64.tar.gz 并放到目标节点 /usr/local/src 或脚本同目录；
  3. 登录当前要升级的节点，使用原集群节点列表执行（ETCD_CLUSTER_NODES 三台保持一致）：
       sudo ETCD_VER=${ver} ETCD_CLUSTER_NODES="<原 ETCD_CLUSTER_NODES>" \\
            bash ${CLUSTER_BINARY_DIR}/install-etcd-node.sh
       # 安装脚本会停服、替换 /usr/local/bin/etcd*、按模板重写 /etc/etcd/etcd.conf.yml 并启动
       # 如曾手工修改 /etc/etcd/etcd.conf.yml，请先备份并在升级后核对差异
  4. 等待集群恢复 3 节点健康后再升级下一台：
       bash ${CLUSTER_BINARY_DIR}/verify.sh
       # 或 ./manage.sh cluster-binary verify
  5. 三台全部升级完成后再次执行 verify.sh，确认成员/leader/跨节点读写正常；
  6. 回滚：停服后恢复旧二进制与备份配置，再 systemctl start etcd，并执行 verify.sh。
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
