#!/usr/bin/env bash
# ============================================================
# 脚本名称: manage.sh
# 功能说明: Memcached 三形态统一一键运维入口
#           1. deploy   部署（single=裸机安装脚本 / docker=compose 单机 / cluster=分片集群）
#           2. status   状态与核心统计
#           3. start|stop|restart  启停（cluster 用 compose stop/start，保留卷）
#           4. stats    详细统计（完整 stats + stats items + 集群分布对比）
#           5. flush    清空全部缓存（flush_all，破坏性，需 yes）
#           6. drain    cluster 安全摘除一个 mc 节点（运维窗口换机/换内存）
#           7. undrain  cluster 摘除节点回归 ketama 环
#           8. upgrade  滚动升级（cluster: mc3→mc2→mc1 逐节点 + 重建双 proxy）
#           9. verify   验证（cluster 调 verify.sh；single/docker 做 set/get 往返断言）
# 形态:     single  = 01-standalone（systemd 服务 memcached，127.0.0.1:11211）
#           docker  = 02-docker（容器 memcached，宿主 11211）
#           cluster = 03-cluster（mc1/mc2/mc3 宿主 11211-11213，
#                     twemproxy1/2 数据端口宿主 22121/22122，stats 端口 22222/22223，代理侧 ketama 分片)
#           cluster-binary = 04-cluster-binary（裸机 3 节点，每台 memcached 11211 + nutcracker 22121，systemd 托管）
# 使用方式: ./manage.sh <形态> <动作> [参数] [-y]
#           无参数或 help 打印中文用法矩阵；-y 跳过破坏性动作的 yes 确认
# ============================================================
set -euo pipefail

# 任何命令失败时打印出错行号并以退出码 1 中止
trap 'echo "[ERROR] 脚本在第 ${LINENO} 行执行失败（形态: ${FORM:-未知} 动作: ${ACTION:-未知}），已中止" >&2; exit 1' ERR

# ---------- 基础路径与常量 ----------
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # 本脚本所在目录 = memcached/
# cluster-binary 裸机集群形态委托给 04-cluster-binary/manage-local.sh（仅操作本机节点）
if [ "${1:-}" = "cluster-binary" ]; then
  shift
  exec bash "${BASE_DIR}/04-cluster-binary/manage-local.sh" ${1+"$@"}
fi
DIR_SINGLE="${BASE_DIR}/01-standalone"
DIR_DOCKER="${BASE_DIR}/02-docker"
DIR_CLUSTER="${BASE_DIR}/03-cluster"
NUT_FILE="${DIR_CLUSTER}/nutcracker.yml"   # twemproxy 配置（drain/undrain 修改对象）
MC_PORT=11211                              # 裸机 / docker / mc1 的宿主端口
PROXY1_PORT=22121                          # twemproxy1 数据端口（宿主）
PROXY2_PORT=22122                          # twemproxy2 数据端口（宿主）
STATS1_PORT=22222                          # twemproxy1 自身 stats 端口（宿主，连接即返回 JSON）
STATS2_PORT=22223                          # twemproxy2 自身 stats 端口（宿主，经 -s 改端口）
MC_NODES="mc1 mc2 mc3"                     # 集群后端节点（空格分隔，供 for 展开）
PROXIES="twemproxy1 twemproxy2"            # 集群双代理

# ---------- 输出工具：动作开始 [INFO] ==>，完成 [OK] ----------
step() { echo "[INFO] ==> $*"; }
info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

# compose02/compose03: 在对应子目录内执行 docker compose（子 shell cd，不影响当前目录）
compose02() { (cd "${DIR_DOCKER}"  && docker compose "$@"); }
compose03() { (cd "${DIR_CLUSTER}" && docker compose "$@"); }

# ---------- 前置依赖检查 ----------
require_docker() { command -v docker >/dev/null 2>&1 || fail "未找到 docker 命令，请先安装 Docker 与 Compose V2 插件"; }
require_nc()     { command -v nc >/dev/null 2>&1     || fail "未找到 nc 命令（CentOS: yum install -y nmap-ncat; Ubuntu: apt install -y netcat-openbsd）"; }
require_root()   { [ "$(id -u)" -eq 0 ] || fail "需要 root 权限，请使用: sudo ./manage.sh ${FORM} ${ACTION}"; }
has_nc()         { command -v nc >/dev/null 2>&1; }

# ---------- 破坏性动作确认（flush/drain/upgrade）：默认输入 yes，-y 跳过 ----------
ASSUME_YES=0
confirm_or_exit() {
  local msg="$1" answer=""
  if [ "${ASSUME_YES}" -eq 1 ]; then
    info "已指定 -y 跳过确认: ${msg}"
    return 0
  fi
  printf '[确认] %s\n[确认] 输入 yes 继续，其他任意输入取消: ' "${msg}"
  if ! read -r answer; then
    info "非交互环境且未指定 -y，已取消"
    exit 0
  fi
  if [ "${answer}" != "yes" ]; then
    info "已取消本次操作"
    exit 0
  fi
}

# ---------- memcached 文本协议工具 ----------
# 宿主侧 nc 交互: nc_send <端口> <payload(\r\n 以转义序列给出)>
# 统一 timeout 兜底：部分 nc 实现在服务端不主动断连时会一直等待
nc_send() {
  local port="$1" payload="$2"
  printf '%b' "${payload}" | timeout 5 nc 127.0.0.1 "${port}"
}

# 容器内 nc 交互: mc_exec <容器名> <payload(\r\n 以转义序列给出)>
# alpine 镜像自带 busybox nc，经 docker exec 直发可免宿主 nc；payload 末尾带 quit 让服务端主动断连
mc_exec() {
  local container="$1" payload="$2"
  docker exec -e MC_PAYLOAD="${payload}" "${container}" \
    sh -c 'printf "%b" "$MC_PAYLOAD" | nc 127.0.0.1 11211'
}

# 取某容器的 curr_items（取不到时返回 0）
# 注意: memcached 文本协议响应以 \r\n 结尾，必须先剔除 \r，
#       否则取出的数值尾部带 \r，后续 $((...)) 算术运算会报 invalid arithmetic operator
mc_curr_items() {
  local out n
  out=$(mc_exec "$1" 'stats\r\nquit\r\n' 2>/dev/null | tr -d '\r' || true)
  n=$(printf '%s\n' "${out}" | awk '/^STAT curr_items/ {print $3; exit}')
  printf '%s' "${n:-0}"
}

# 取某容器指定统计键的值: node_stat <容器名> <键名，如 curr_items>（同样剔除 \r）
node_stat() {
  local out
  out=$(mc_exec "$1" 'stats\r\nquit\r\n' 2>/dev/null | tr -d '\r' || true)
  printf '%s\n' "${out}" | awk -v k="$2" '$1=="STAT" && $2==k {print $3; exit}'
}

# 等待后端 mc 容器 stats 恢复响应（部署/滚动升级后使用）
wait_mc_node() {
  local container="$1" i
  for i in $(seq 1 45); do
    if mc_exec "${container}" 'stats\r\nquit\r\n' 2>/dev/null | grep -q '^STAT '; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# 等待 twemproxy 容器内 22121 端口可连（ubuntu 镜像无 nc，用 bash 内建 /dev/tcp 探测）
wait_proxy() {
  local container="$1" i
  for i in $(seq 1 45); do
    if docker exec "${container}" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22121' 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# 等待声明了 healthcheck 的容器变为 healthy（docker inspect）
wait_health() {
  local container="$1" i st
  for i in $(seq 1 60); do
    st=$(docker inspect -f '{{.State.Health.Status}}' "${container}" 2>/dev/null || true)
    if [ "${st:-}" = "healthy" ]; then return 0; fi
    sleep 2
  done
  return 1
}

# 容器是否在运行: is_running <容器名>
is_running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }

# twemproxy 自身 stats: proxy_stats <proxy容器名> <stats宿主端口> [行数]
# twemproxy 自身统计是 JSON 格式、监听在独立 stats 端口（22222/22223，连接即输出，
# 无需发送任何命令；数据端口 22121/22122 不响应 stats 命令）。
# 优先宿主 nc 直连映射出的 stats 端口；宿主无 nc 时经容器内 bash /dev/tcp 兜底。
# 输出按逗号拆行便于阅读；行数仅截断展示长度，完整 JSON 可重定向保存。
proxy_stats() {
  local proxy="$1" stats_port="$2" lines="${3:-40}"
  if has_nc; then
    timeout 5 nc 127.0.0.1 "${stats_port}" 2>/dev/null | tr ',' '\n' | head -n "${lines}" || true
  else
    warn "宿主无 nc，改经 ${proxy} 容器内 /dev/tcp 获取 proxy 自身 stats（JSON）"
    docker exec "${proxy}" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22222; timeout 3 cat <&3' 2>/dev/null | tr ',' '\n' | head -n "${lines}" || true
  fi
}

# ============================================================
# 动作 1: deploy
# ============================================================
deploy_single() {
  require_root
  step "single deploy: 裸机安装 Memcached（执行 01-standalone/install-memcached.sh）"
  bash "${DIR_SINGLE}/install-memcached.sh"
  ok "single deploy 完成（systemd 服务 memcached，127.0.0.1:${MC_PORT}）"
}

deploy_docker() {
  require_docker
  step "docker deploy: 启动 02-docker 单机容器并等待 healthcheck"
  compose02 up -d
  if wait_health memcached; then
    info "容器 memcached 已 healthy，stats 摘要:"
    mc_exec memcached 'stats\r\nquit\r\n' 2>/dev/null | grep -E '^STAT (pid|version|curr_items|limit_maxbytes)' || true
    ok "docker deploy 完成（127.0.0.1:${MC_PORT}）"
  else
    fail "等待容器 memcached 健康超时，排查: cd 02-docker && docker compose ps -a && docker compose logs memcached"
  fi
}

deploy_cluster() {
  require_docker
  step "cluster deploy: 构建并启动 03-cluster（首次现场编译 nutcracker 可能需要几分钟）"
  compose03 up -d --build
  info "等待 mc1/mc2/mc3 与 twemproxy1/twemproxy2 五个容器运行 ..."
  local c ready=0 i n p
  for i in $(seq 1 90); do
    ready=1
    for c in mc1 mc2 mc3 twemproxy1 twemproxy2; do
      if ! is_running "${c}"; then ready=0; break; fi
    done
    if [ "${ready}" -eq 1 ]; then break; fi
    sleep 3
  done
  if [ "${ready}" -ne 1 ]; then
    fail "等待容器运行超时，排查: cd 03-cluster && docker compose ps -a && docker compose logs"
  fi
  info "5 个容器均已运行，进一步等待服务端口就绪 ..."
  for n in ${MC_NODES}; do
    wait_mc_node "${n}" || fail "${n} stats 未就绪，排查: docker compose logs ${n}"
  done
  for p in ${PROXIES}; do
    wait_proxy "${p}" || fail "${p} 22121 端口未就绪，排查: docker compose logs ${p}"
  done
  ok "cluster deploy 完成（mc1-3: 宿主 11211-11213，proxy: 22121/22122，proxy stats: 22222/22223）"
  info "建议执行分片验证: bash 03-cluster/verify.sh（写 20 个 key 观察三节点分布与读写命中）"
}

# ============================================================
# 动作 2: status
# ============================================================
status_single() {
  require_nc
  step "single status: systemd 服务状态 + 核心统计"
  local state out
  state=$(systemctl is-active memcached 2>/dev/null || true)
  info "systemctl is-active memcached => ${state:-unknown}"
  out=$(nc_send "${MC_PORT}" 'stats\r\nquit\r\n' || true)
  if printf '%s\n' "${out}" | grep -q '^STAT '; then
    printf '%s\n' "${out}" | grep -E '^STAT (curr_connections|curr_items|limit_maxbytes)' || true
  else
    warn "127.0.0.1:${MC_PORT} stats 无响应（服务未启动或防火墙拦截）"
  fi
  ok "single status 完成"
}

status_docker() {
  require_docker
  step "docker status: compose ps + 容器核心统计"
  compose02 ps || true
  if is_running memcached; then
    mc_exec memcached 'stats\r\nquit\r\n' 2>/dev/null | grep -E '^STAT (curr_connections|curr_items|limit_maxbytes)' || true
  else
    warn "容器 memcached 未运行"
    if has_nc; then
      nc_send "${MC_PORT}" 'stats\r\nquit\r\n' | grep -E '^STAT (curr_connections|curr_items|limit_maxbytes)' || true
    fi
  fi
  ok "docker status 完成"
}

status_cluster() {
  require_docker
  step "cluster status: 三节点统计摘要 + 双 proxy 状态 + proxy 自身 stats"
  local n out port
  for n in ${MC_NODES}; do
    port=$((11210 + ${n#mc}))   # mc1→11211 / mc2→11212 / mc3→11213
    echo "------ ${n}（宿主端口 ${port}）------"
    if is_running "${n}"; then
      out=$(mc_exec "${n}" 'stats\r\nquit\r\n' 2>/dev/null || true)
      if printf '%s\n' "${out}" | grep -q '^STAT '; then
        printf '%s\n' "${out}" | grep -E '^STAT (curr_items|total_items|evictions)' || true
      else
        warn "[${n}] stats 无响应"
      fi
    else
      warn "[${n}] 容器未运行"
    fi
  done
  echo "------ 代理容器状态 ------"
  docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' | grep -E 'NAMES|twemproxy' || warn "twemproxy1/twemproxy2 均未运行"
  echo "------ twemproxy1 自身 stats（stats 端口 ${STATS1_PORT}，JSON 拆行，前 25 行）------"
  proxy_stats twemproxy1 "${STATS1_PORT}" 25
  info "twemproxy2 同理，stats 端口 ${STATS2_PORT}: nc 127.0.0.1 ${STATS2_PORT}（连接即返回 JSON）"
  ok "cluster status 完成"
}

# ============================================================
# 动作 3: start / stop / restart
# ============================================================
lifecycle_single() { # $1=start|stop|restart
  local act="$1" state
  require_root
  step "single ${act}: systemctl ${act} memcached"
  systemctl "${act}" memcached
  state=$(systemctl is-active memcached 2>/dev/null || true)
  info "当前状态: systemctl is-active memcached => ${state:-unknown}"
  if [ "${act}" != "start" ]; then
    info "提醒: memcached 纯内存存储，${act} 后缓存清空，业务会集中回源数据库"
  fi
  ok "single ${act} 完成"
}

lifecycle_compose() { # $1=form(docker|cluster) $2=act(start|stop|restart)
  local form="$1" act="$2" run ids
  require_docker
  # 按形态选择 compose 目录包装函数
  if [ "${form}" = "docker" ]; then run=compose02; else run=compose03; fi
  step "${form} ${act}: docker compose ${act}（仅启停容器，保留容器/卷/网络，绝不 down -v）"
  if [ "${act}" = "start" ]; then
    # 容器从未创建时 compose start 会失败，先检测并给出指引
    ids=$(${run} ps -aq 2>/dev/null || true)
    if [ -z "$(printf '%s' "${ids}" | tr -d '[:space:]')" ]; then
      fail "尚未创建容器，请先执行: ./manage.sh ${form} deploy"
    fi
    ${run} start
  elif [ "${act}" = "stop" ]; then
    ${run} stop
  else
    ${run} restart
  fi
  if [ "${act}" != "stop" ]; then
    info "当前容器状态:"
    ${run} ps || true
  fi
  if [ "${act}" = "restart" ]; then
    info "提醒: memcached 纯内存存储，restart 后缓存清空，业务会集中回源数据库"
  fi
  ok "${form} ${act} 完成"
}

# ============================================================
# 动作 4: stats（详细版 status）
# ============================================================
stats_single() {
  require_nc
  step "single stats: 完整 stats 输出（127.0.0.1:${MC_PORT}）"
  nc_send "${MC_PORT}" 'stats\r\nquit\r\n' || warn "stats 无响应（服务未启动?）"
  step "single stats: stats items（前 20 行，观察各 slab class 的 item 数与年龄）"
  nc_send "${MC_PORT}" 'stats items\r\nquit\r\n' | head -n 20 || true
  ok "single stats 完成"
}

stats_docker() {
  require_docker
  is_running memcached || fail "容器 memcached 未运行，请先: ./manage.sh docker deploy"
  step "docker stats: 完整 stats 输出（经容器 memcached 内 nc）"
  mc_exec memcached 'stats\r\nquit\r\n' 2>/dev/null || true
  step "docker stats: stats items（前 20 行）"
  mc_exec memcached 'stats items\r\nquit\r\n' 2>/dev/null | head -n 20 || true
  ok "docker stats 完成"
}

stats_cluster() {
  require_docker
  step "cluster stats: twemproxy1 自身完整 stats（stats 端口 ${STATS1_PORT}，JSON 拆行，代理视角: 连接/转发/错误计数）"
  proxy_stats twemproxy1 "${STATS1_PORT}" 120
  step "cluster stats: 三节点 stats items 摘要（每节点前 8 行；proxy 不转发 stats items，故直连各节点）"
  local n
  for n in ${MC_NODES}; do
    echo "------ ${n} stats items ------"
    if is_running "${n}"; then
      mc_exec "${n}" 'stats items\r\nquit\r\n' 2>/dev/null | head -n 8 || true
    else
      warn "[${n}] 容器未运行"
    fi
  done
  step "cluster stats: 三节点 key 分布对比（curr_items 求和）"
  local total=0 ci ti ev
  printf '%-8s %-12s %-14s %-12s\n' "node" "curr_items" "total_items" "evictions"
  for n in ${MC_NODES}; do
    if is_running "${n}"; then
      ci=$(node_stat "${n}" curr_items);  ci="${ci:-0}"
      ti=$(node_stat "${n}" total_items); ti="${ti:-0}"
      ev=$(node_stat "${n}" evictions);   ev="${ev:-0}"
      total=$((total + ci))
    else
      ci="-"; ti="-"; ev="-"
    fi
    printf '%-8s %-12s %-14s %-12s\n' "${n}" "${ci}" "${ti}" "${ev}"
  done
  printf '%-8s %-12s\n' "SUM" "${total}"
  ok "cluster stats 完成（curr_items 合计 = ${total}；样本小或刚 drain/升级过时节点间不均属正常，ketama 只保证大样本均衡）"
}

# ============================================================
# 动作 5: flush（清空全部缓存，破坏性）
# ============================================================
# flush 后 curr_items 归零验证（宿主 nc 版）：flush_all 为惰性失效，轮询等待后台回收
# 注意: 剔除响应中的 \r 再解析数值（memcached 文本协议行尾为 \r\n）
verify_flush_zero_host() {
  local i n out
  n=1
  for i in $(seq 1 10); do
    out=$(nc_send "${MC_PORT}" 'stats\r\nquit\r\n' || true)
    n=$(printf '%s\n' "${out}" | tr -d '\r' | awk '/^STAT curr_items/ {print $3; exit}')
    if [ "${n:-1}" = "0" ]; then
      ok "验证通过: curr_items 已归零（flush 生效）"
      return 0
    fi
    sleep 2
  done
  warn "curr_items=${n:-?} 尚未归零: flush_all 为惰性失效，未再访问的条目由后台延迟物理回收；失效后 get 即 miss，效果等同清空"
}

# flush 后 curr_items 归零验证（容器版）: 参数为一个或多个容器名
verify_flush_zero_mc() {
  local i c n allzero sum
  sum=0
  for i in $(seq 1 10); do
    allzero=1; sum=0
    for c in "$@"; do
      n=$(mc_curr_items "${c}")
      sum=$((sum + n))
      if [ "${n}" -ne 0 ]; then allzero=0; fi
    done
    if [ "${allzero}" -eq 1 ]; then
      ok "验证通过: $* 的 curr_items 均已归零（flush 生效）"
      return 0
    fi
    sleep 2
  done
  warn "curr_items 合计=${sum} 尚未归零: flush_all 为惰性失效，条目由后台延迟物理回收；失效后 get 即 miss，效果等同清空"
}

flush_single() {
  require_nc
  step "single flush: 清空裸机 memcached 全部缓存"
  confirm_or_exit "将向 127.0.0.1:${MC_PORT} 发送 flush_all，缓存清空后业务会集中回源数据库"
  local out
  out=$(nc_send "${MC_PORT}" 'flush_all\r\nquit\r\n' || true)
  if printf '%s\n' "${out}" | grep -q '^OK'; then
    info "flush_all 已返回 OK"
  else
    fail "flush_all 未返回 OK，响应: ${out:-<空>}（服务未启动?）"
  fi
  verify_flush_zero_host
  ok "single flush 完成"
}

flush_docker() {
  require_docker
  step "docker flush: 清空容器 memcached 全部缓存"
  confirm_or_exit "将清空 127.0.0.1:${MC_PORT}（容器 memcached）的全部缓存，业务会集中回源数据库"
  local out
  if has_nc; then
    out=$(nc_send "${MC_PORT}" 'flush_all\r\nquit\r\n' || true)
  else
    info "宿主无 nc，经容器内 nc 直发 flush_all"
    out=$(mc_exec memcached 'flush_all\r\nquit\r\n' 2>/dev/null || true)
  fi
  if printf '%s\n' "${out}" | grep -q '^OK'; then
    info "flush_all 已返回 OK"
  else
    fail "flush_all 未返回 OK，响应: ${out:-<空>}（容器未运行?）"
  fi
  verify_flush_zero_mc memcached
  ok "docker flush 完成"
}

flush_cluster() {
  require_docker
  step "cluster flush: 清空集群全部缓存（逐节点直发 flush_all）"
  confirm_or_exit "将清空 mc1/mc2/mc3 全部缓存，业务会集中回源数据库"
  local n out
  # 说明: twemproxy 数据端口只转发 get/set/delete 等基础命令，不支持 flush_all
  # （实测经 proxy 发送无任何响应），因此直接对 mc1/mc2/mc3 各直发一次；
  # 逐节点直发同时也更彻底——可覆盖处于 drain 摘除状态、不在 ketama 环上的节点
  info "twemproxy 不转发 flush_all，直接对三节点逐个直发（含 drain 摘除中的节点，覆盖更彻底）"
  for n in ${MC_NODES}; do
    if is_running "${n}"; then
      out=$(mc_exec "${n}" 'flush_all\r\nquit\r\n' 2>/dev/null || true)
      if printf '%s\n' "${out}" | grep -q '^OK'; then
        info "[${n}] 直发 flush_all 返回 OK"
      else
        warn "[${n}] flush_all 响应异常: ${out:-<空>}"
      fi
    else
      warn "[${n}] 容器未运行，跳过直发"
    fi
  done
  # 验证 curr_items 归零
  verify_flush_zero_mc ${MC_NODES}
  ok "cluster flush 完成"
}

# ============================================================
# 动作 6/7: cluster drain / undrain（节点摘除与回归）
# ============================================================
validate_node() { # $1=节点名，仅允许 mc1|mc2|mc3
  case "$1" in
    mc1|mc2|mc3) ;;
    *) fail "节点名仅支持 mc1|mc2|mc3，收到: $1" ;;
  esac
}

drain_node() { # $1=mc1|mc2|mc3 安全摘除节点
  local node="$1" bak
  require_docker
  validate_node "${node}"
  step "cluster drain ${node}: 从 ketama 环摘除节点（mc 容器保留运行，便于 undrain 回归）"
  confirm_or_exit "将注释 ${NUT_FILE} 中的 ${node} servers 行并重启两个 twemproxy；该节点数据即被环排除，热 key 重新分布到剩余节点（miss 回源），建议低峰执行"
  # 状态校验: 在环中才可摘除；已注释则指引 undrain
  if grep -Eq "^[[:space:]]*-[[:space:]]*${node}:11211:" "${NUT_FILE}"; then
    :
  elif grep -Eq "^[[:space:]]*#[[:space:]]*-[[:space:]]*${node}:11211:" "${NUT_FILE}"; then
    fail "${node} 已处于摘除状态，如需恢复请执行: ./manage.sh cluster undrain ${node}"
  else
    fail "${NUT_FILE} 中未找到 ${node} 的 servers 行，请检查配置文件"
  fi
  # 备份并注释该 servers 行（保留原始缩进与 weight）
  bak="${NUT_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "${NUT_FILE}" "${bak}"
  info "已备份配置: ${bak}"
  sed -i -E "s|^([[:space:]]*)-([[:space:]]*${node}:11211:[0-9]+)[[:space:]]*\$|\1# - \2|" "${NUT_FILE}"
  info "修改后的 servers 段:"
  grep -n "${node}" "${NUT_FILE}" | sed 's/^/[INFO]   /' || true
  # 重启双 proxy 使新 hash 环生效
  info "重启两个 twemproxy 使配置生效 ..."
  compose03 restart twemproxy1 twemproxy2
  wait_proxy twemproxy1 || fail "twemproxy1 重启后未就绪，排查: docker compose logs twemproxy1"
  wait_proxy twemproxy2 || fail "twemproxy2 重启后未就绪，排查: docker compose logs twemproxy2"
  ok "cluster drain ${node} 完成: 该节点已从 ketama 环排除（mc 容器仍运行）"
  info "提示: 该节点数据已被 ketama 环排除，热 key 会重新分布到剩余节点并集中回源，建议低峰执行本操作"
  info "后续: 维护完成后执行 ./manage.sh cluster undrain ${node} 恢复；期间可直连宿主端口 $((11210 + ${node#mc})) 操作该节点"
}

undrain_node() { # $1=mc1|mc2|mc3 摘除节点回归
  local node="$1" bak
  require_docker
  validate_node "${node}"
  step "cluster undrain ${node}: 恢复节点加入 ketama 环"
  # 状态校验: 存在被注释的行才需恢复
  if grep -Eq "^[[:space:]]*#[[:space:]]*-[[:space:]]*${node}:11211:" "${NUT_FILE}"; then
    :
  elif grep -Eq "^[[:space:]]*-[[:space:]]*${node}:11211:" "${NUT_FILE}"; then
    fail "${node} 已在 ketama 环中，无需恢复"
  else
    fail "${NUT_FILE} 中未找到 ${node} 的 servers 行（含注释形态），请检查配置文件或用 .bak 备份手动恢复"
  fi
  # 备份并恢复该 servers 行
  bak="${NUT_FILE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "${NUT_FILE}" "${bak}"
  info "已备份当前配置: ${bak}"
  sed -i -E "s|^([[:space:]]*)#[[:space:]]*-([[:space:]]*${node}:11211:[0-9]+)[[:space:]]*\$|\1- \2|" "${NUT_FILE}"
  info "修改后的 servers 段:"
  grep -n "${node}" "${NUT_FILE}" | sed 's/^/[INFO]   /' || true
  # 节点若在运行则等其 stats 就绪，确保 proxy 预连接成功
  if is_running "${node}"; then
    wait_mc_node "${node}" || warn "${node} stats 未就绪（不影响 proxy 启动，auto_eject_hosts 会自动重试后端）"
  else
    warn "${node} 容器未运行，proxy 启动后该后端先被 auto_eject_hosts 机制隔离，待节点恢复自动回归"
  fi
  info "重启两个 twemproxy 使配置生效 ..."
  compose03 restart twemproxy1 twemproxy2
  wait_proxy twemproxy1 || fail "twemproxy1 重启后未就绪，排查: docker compose logs twemproxy1"
  wait_proxy twemproxy2 || fail "twemproxy2 重启后未就绪，排查: docker compose logs twemproxy2"
  ok "cluster undrain ${node} 完成: 节点已重新加入 ketama 环"
  info "提示: 回归节点冷启动（无任何数据），其上 key 首次访问必然 miss 回源，命中率会短暂下降，属预期现象"
}

# ============================================================
# 动作 8: upgrade（滚动升级）
# ============================================================
check_tag_safety() { # $1=目标 tag，拦截会破坏 sed 替换的特殊字符
  local re='[|&]'
  if [[ "${1}" =~ ${re} ]]; then
    fail "目标版本 tag 含非法字符（| 或 &）: ${1}"
  fi
}

upgrade_single() { # $1=目标版本（可选），仅打印指引，不自动执行
  local target="${1:-}"
  step "single upgrade: 打印裸机升级指引（manage.sh 不自动执行升级）"
  cat <<EOF
[INFO] 目标版本: ${target:-跟随发行版软件源内最新版}
[INFO] --------------------------------------------------------------
[INFO] 升级步骤（按发行版二选一）:
[INFO]   CentOS/RHEL/Rocky/Alma:  yum update -y memcached
[INFO]   Ubuntu:                  apt install --only-upgrade -y memcached
[INFO] 升级完成后重启服务（重启 = 进程重启、缓存全部清空，业务会集中回源，请务必低峰执行）:
[INFO]   systemctl restart memcached
[INFO] 版本验证:
[INFO]   echo version | nc 127.0.0.1 ${MC_PORT}
[INFO] --------------------------------------------------------------
[INFO] 注意:
[INFO]   1. 执行前建议先: systemctl status memcached 与 echo version | nc 127.0.0.1 ${MC_PORT} 记录当前版本
[INFO]   2. yum/apt 升级包安装阶段可能自动重启服务，请一律视为"缓存已清空"对待
[INFO]   3. 固定版本可用: yum update memcached-<完整rpm版本> 或 apt install memcached=<完整deb版本>
EOF
  ok "single upgrade 指引已打印（请人工评估回源影响后手动执行上述命令）"
}

upgrade_docker() { # $1=目标镜像 tag，如 1.6.47-alpine
  local target="${1:-}" compose_file old_tag bak ver out
  require_docker
  if [ -z "${target}" ]; then
    fail "用法: ./manage.sh docker upgrade <目标镜像tag，如 1.6.47-alpine> [-y]"
  fi
  check_tag_safety "${target}"
  step "docker upgrade: 升级 02-docker 镜像至 memcached:${target}"
  compose_file="${DIR_DOCKER}/docker-compose.yml"
  old_tag=$(grep -oE 'image:[[:space:]]*memcached:[^[:space:]]+' "${compose_file}" | head -n 1 | sed 's|.*memcached:||' || true)
  confirm_or_exit "将把 ${compose_file} 的镜像从 memcached:${old_tag:-未知} 改为 memcached:${target} 并重建容器（缓存清空，业务集中回源）"
  # 备份 compose 后 sed 替换镜像 tag
  bak="${compose_file}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "${compose_file}" "${bak}"
  info "已备份: ${bak}"
  sed -i -E "s|image:[[:space:]]*memcached:[^[:space:]]+|image: memcached:${target}|" "${compose_file}"
  info "当前镜像配置:"
  grep -n 'image:' "${compose_file}" | sed 's/^/[INFO]   /'
  # 拉取新镜像并重建容器
  info "docker compose up -d（自动拉取新镜像并重建容器）..."
  compose02 up -d
  if wait_health memcached; then
    info "容器已 healthy，当前运行版本:"
    ver=""
    if has_nc; then
      ver=$(nc_send "${MC_PORT}" 'version\r\nquit\r\n' 2>/dev/null | awk '/^VERSION/ {print $2; exit}' || true)
    fi
    if [ -z "${ver}" ]; then
      ver=$(mc_exec memcached 'version\r\nquit\r\n' 2>/dev/null | awk '/^VERSION/ {print $2; exit}' || true)
    fi
    ok "docker upgrade 完成: 镜像 memcached:${target}，运行版本 ${ver:-未知}（回滚: cp ${bak} ${compose_file} 后 docker compose up -d）"
  else
    fail "升级后健康检查超时，排查: cd 02-docker && docker compose logs memcached；回滚: cp ${bak} ${compose_file} && docker compose up -d"
  fi
}

upgrade_cluster() { # $1=目标镜像 tag，滚动升级 mc3→mc2→mc1 后重建双 proxy
  local target="${1:-}" compose_file old_tag bak n active_cnt
  require_docker
  if [ -z "${target}" ]; then
    fail "用法: ./manage.sh cluster upgrade <目标镜像tag，如 1.6.47-alpine> [-y]"
  fi
  check_tag_safety "${target}"
  step "cluster upgrade: mc 节点滚动升级（mc3→mc2→mc1）至 memcached:${target} + 重建双 twemproxy 镜像"
  compose_file="${DIR_CLUSTER}/docker-compose.yml"
  old_tag=$(grep -oE 'image:[[:space:]]*memcached:[^[:space:]]+' "${compose_file}" | head -n 1 | sed 's|.*memcached:||' || true)
  confirm_or_exit "将把 mc1/mc2/mc3 镜像从 memcached:${old_tag:-未知} 改为 memcached:${target} 并逐节点滚动重启（每节点重启即清空其上数据，miss 回源），随后 --no-cache 重建两个 twemproxy 镜像"
  # 备份 compose 后 sed 替换全部 mc 节点镜像 tag
  bak="${compose_file}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "${compose_file}" "${bak}"
  info "已备份: ${bak}"
  sed -i -E "s|image:[[:space:]]*memcached:[^[:space:]]+|image: memcached:${target}|" "${compose_file}"
  info "当前镜像配置:"
  grep -n 'image: memcached' "${compose_file}" | sed 's/^/[INFO]   /'
  # 滚动机制说明
  info "滚动升级机制说明: nutcracker.yml 配置了 auto_eject_hosts: true —— 后端连续失败 3 次"
  info "(server_failure_limit) 即被临时摘除，2 秒后(server_retry_timeout)自动重试恢复；节点 stop 期间其上"
  info "key 自动路由到剩余节点（miss 回源）。缓存类服务因此允许不摘流量直接滚动重启，无需 drain 摘除。"
  # 逐节点滚动: mc3 → mc2 → mc1（先升从角色靠后的节点，逐个等恢复再下一个）
  for n in mc3 mc2 mc1; do
    step "滚动升级 ${n}: docker compose stop ${n} && docker compose up -d ${n}"
    compose03 stop "${n}"
    compose03 up -d "${n}"
    info "等待 ${n} stats 恢复响应 ..."
    if wait_mc_node "${n}"; then
      ok "${n} 已恢复服务（停机期间其 key 由剩余节点接管，miss 回源）"
    else
      fail "${n} 升级后 stats 未恢复，中止滚动升级（已升级节点保持运行），排查: cd 03-cluster && docker compose logs ${n}"
    fi
  done
  # mc 全部完成后升级两个 twemproxy: 重建镜像以拉取最新 twemproxy 源码编译
  step "升级两个 twemproxy: docker compose build --no-cache（重新拉取最新 twemproxy 源码现场编译）"
  compose03 build --no-cache twemproxy1 twemproxy2
  info "两个 proxy 将先后重建，期间该 proxy 上的连接闪断，客户端多地址(22121/22122)或重连机制可对冲 ..."
  compose03 up -d --no-deps twemproxy1 twemproxy2
  wait_proxy twemproxy1 || fail "twemproxy1 升级后未就绪，排查: docker compose logs twemproxy1"
  wait_proxy twemproxy2 || fail "twemproxy2 升级后未就绪，排查: docker compose logs twemproxy2"
  ok "mc1/mc2/mc3 与 twemproxy1/twemproxy2 全部升级完成（回滚: cp ${bak} ${compose_file} 后重新执行本动作）"
  # 收尾验证: ketama 环完整（无 drain 节点）时直接跑 verify.sh，否则提示手动执行
  active_cnt=$(grep -cE '^[[:space:]]*-[[:space:]]*mc[123]:11211:' "${NUT_FILE}" || true)
  if [ "${active_cnt}" = "3" ]; then
    info "收尾执行 verify.sh 验证分片与读写命中 ..."
    if bash "${DIR_CLUSTER}/verify.sh"; then
      ok "集群升级完成并通过 verify.sh 验证"
    else
      warn "verify.sh 校验未通过（升级动作本身已完成），请人工复核"
    fi
  else
    warn "检测到 ketama 环上仅有 ${active_cnt} 个后端（有节点处于 drain 摘除状态），跳过 verify.sh（其三节点求和断言会误报）"
    info "如需完整验证，请先 ./manage.sh cluster undrain <节点>，再手动执行: bash 03-cluster/verify.sh"
  fi
}

# ============================================================
# 动作 9: verify
# ============================================================
assert_set_get() { # $1=set 响应 $2=get 响应 $3=key
  if printf '%s\n' "$1" | grep -q '^STORED'; then
    ok "set 写入成功（返回 STORED）"
  else
    fail "set 写入失败，响应: ${1:-<空>}（服务未启动?）"
  fi
  if printf '%s\n' "$2" | grep -q "^VALUE $3 "; then
    ok "get 读取命中（返回 VALUE $3 ...）"
  else
    fail "get 读取未命中，响应: ${2:-<空>}"
  fi
}

verify_single() {
  require_nc
  step "single verify: set/get 文本协议往返断言（127.0.0.1:${MC_PORT}）"
  local key="__manage_verify_single__" r1 r2
  r1=$(nc_send "${MC_PORT}" "set ${key} 0 60 2\r\nok\r\nquit\r\n" || true)
  r2=$(nc_send "${MC_PORT}" "get ${key}\r\nquit\r\n" || true)
  assert_set_get "${r1}" "${r2}" "${key}"
  nc_send "${MC_PORT}" "delete ${key}\r\nquit\r\n" >/dev/null 2>&1 || true
  info "已清理测试 key: ${key}"
  ok "single verify 通过"
}

verify_docker() {
  require_docker
  is_running memcached || fail "容器 memcached 未运行，请先: ./manage.sh docker deploy"
  step "docker verify: set/get 文本协议往返断言（经容器 memcached 内 nc）"
  local key="__manage_verify_docker__" r1 r2
  r1=$(mc_exec memcached "set ${key} 0 60 2\r\nok\r\nquit\r\n" 2>/dev/null || true)
  r2=$(mc_exec memcached "get ${key}\r\nquit\r\n" 2>/dev/null || true)
  assert_set_get "${r1}" "${r2}" "${key}"
  mc_exec memcached "delete ${key}\r\nquit\r\n" >/dev/null 2>&1 || true
  info "已清理测试 key: ${key}"
  ok "docker verify 通过"
}

verify_cluster() {
  require_docker
  step "cluster verify: 调用 03-cluster/verify.sh（写 20 个 key 验证 ketama 分片与读写命中）"
  if bash "${DIR_CLUSTER}/verify.sh"; then
    ok "cluster verify 通过"
  else
    fail "verify.sh 校验未通过（详见上方输出）"
  fi
}

# ============================================================
# 用法矩阵
# ============================================================
usage() {
  cat <<'USAGE_EOF'
====================== Memcached 一键运维 manage.sh ======================
用法: ./manage.sh <形态> <动作> [参数] [-y]
      无参数或 ./manage.sh help 打印本用法矩阵
      -y / --yes: 跳过破坏性动作(flush/drain/upgrade)的 yes 确认，可放在任意位置

形态:
  single   裸机单机（01-standalone，systemd 服务 memcached，127.0.0.1:11211）
  docker   Docker 单机（02-docker，容器 memcached，宿主 11211）
  cluster  twemproxy+3 节点分片集群（03-cluster，宿主 11211-11213 + 数据 22121/22122 + stats 22222/22223）
  cluster-binary  裸机 3 节点分片集群（04-cluster-binary，每台 memcached 11211 + nutcracker 22121/stats 22222）

动作矩阵:
  动作      single(裸机)                   docker(单容器)                 cluster(分片集群)
  --------  -----------------------------  -----------------------------  ------------------------------------
  deploy    root 检测后调安装脚本          compose up -d + 等健康检查     compose up -d --build + 等 5 容器就绪
  status    systemctl + 核心 stats         compose ps + 核心 stats        三节点 stats 摘要+双 proxy+proxy stats
  start     systemctl start                compose start（保留卷）        compose start（保留卷）
  stop      systemctl stop                 compose stop                   compose stop
  restart   systemctl restart              compose restart               compose restart
  stats     完整 stats + stats items       同左（经容器内 nc）            经 proxy 完整 stats+三节点分布对比
  flush  ⚠  flush_all（需 yes）           flush_all（需 yes）           双 proxy+逐节点各发一次（需 yes）
  drain  ⚠  -                             -                              drain <mc1|mc2|mc3> 摘除节点（需 yes）
  undrain   -                             -                              undrain <mc1|mc2|mc3> 节点回归
  upgrade⚠  打印 yum/apt 升级指引(不执行)  换镜像 tag + up -d + 版本验证  mc3→mc2→mc1 滚动升级+重建双 proxy
  verify    set/get 往返断言               set/get 往返断言              调 03-cluster/verify.sh

  ⚠ = 破坏性动作：默认需交互输入 yes 确认（缓存清空/节点摘除/服务重启，业务会集中回源）

典型示例:
  sudo ./manage.sh single deploy                  # 裸机一键安装（-m 2048 -c 65536）
  ./manage.sh docker status                       # 单机容器状态与核心统计
  ./manage.sh cluster deploy                      # 一键构建并启动分片集群
  ./manage.sh cluster stats                       # 三节点 key 分布对比（curr_items 求和）
  ./manage.sh cluster upgrade 1.6.47-alpine       # 滚动升级 mc3→mc2→mc1 + 重建双 proxy
  ./manage.sh cluster drain mc2                   # 运维窗口安全摘除 mc2（换机/换内存）
  ./manage.sh cluster undrain mc2                 # mc2 回归 ketama 环
  ./manage.sh cluster flush                       # 清空全部缓存（需输入 yes）
  sudo MEMCACHED_CLUSTER_NODES="mc1=IP1,mc2=IP2,mc3=IP3" ./manage.sh cluster-binary deploy  # 三台分别执行
  ./manage.sh cluster-binary verify               # 校验三节点分片与跨代理读写
==========================================================================
USAGE_EOF
}

# ============================================================
# 参数解析与分发
# ============================================================
# 全局扫描 -y/--yes（可出现在任意位置），其余按位置参数解析: 形态/动作/参数...
POS=()
for a in "$@"; do
  case "${a}" in
    -y|--yes) ASSUME_YES=1 ;;
    *) POS+=("${a}") ;;
  esac
done
FORM="${POS[0]:-}"
ACTION="${POS[1]:-}"
PARAMS=()
if [ "${#POS[@]}" -gt 2 ]; then
  PARAMS=("${POS[@]:2}")
fi

# 无参数 / help / -h / --help 均打印用法矩阵
if [ -z "${FORM}" ] || [ "${FORM}" = "help" ] || [ "${FORM}" = "-h" ] || [ "${FORM}" = "--help" ]; then
  usage
  exit 0
fi

case "${FORM}" in
  single|docker|cluster) ;;
  *)
    echo "[ERROR] 未知形态: ${FORM}（仅支持 single|docker|cluster）" >&2
    usage
    exit 1
    ;;
esac

case "${ACTION}" in
  help|-h|--help) usage; exit 0 ;;
  "") echo "[ERROR] 缺少动作参数，用法: ./manage.sh ${FORM} <动作>" >&2; usage; exit 1 ;;
esac

case "${FORM}:${ACTION}" in
  # deploy
  single:deploy)   deploy_single ;;
  docker:deploy)   deploy_docker ;;
  cluster:deploy)  deploy_cluster ;;
  # status
  single:status)   status_single ;;
  docker:status)   status_docker ;;
  cluster:status)  status_cluster ;;
  # start / stop / restart
  single:start|single:stop|single:restart)       lifecycle_single "${ACTION}" ;;
  docker:start|docker:stop|docker:restart)       lifecycle_compose docker "${ACTION}" ;;
  cluster:start|cluster:stop|cluster:restart)    lifecycle_compose cluster "${ACTION}" ;;
  # stats
  single:stats)    stats_single ;;
  docker:stats)    stats_docker ;;
  cluster:stats)   stats_cluster ;;
  # flush（破坏性）
  single:flush)    flush_single ;;
  docker:flush)    flush_docker ;;
  cluster:flush)   flush_cluster ;;
  # drain / undrain（仅 cluster）
  cluster:drain)
    [ -n "${PARAMS[0]:-}" ] || fail "用法: ./manage.sh cluster drain <mc1|mc2|mc3> [-y]"
    drain_node "${PARAMS[0]}"
    ;;
  cluster:undrain)
    [ -n "${PARAMS[0]:-}" ] || fail "用法: ./manage.sh cluster undrain <mc1|mc2|mc3>"
    undrain_node "${PARAMS[0]}"
    ;;
  # upgrade（破坏性）
  single:upgrade)  upgrade_single "${PARAMS[0]:-}" ;;
  docker:upgrade)  upgrade_docker  "${PARAMS[0]:-}" ;;
  cluster:upgrade) upgrade_cluster "${PARAMS[0]:-}" ;;
  # verify
  single:verify)   verify_single ;;
  docker:verify)   verify_docker ;;
  cluster:verify)  verify_cluster ;;
  # 兜底
  *)
    echo "[ERROR] 形态 ${FORM} 不支持动作: ${ACTION}" >&2
    usage
    exit 1
    ;;
esac
