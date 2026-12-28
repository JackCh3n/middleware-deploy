#!/usr/bin/env bash
# =============================================================================
# Redis 一键运维脚本（manage.sh）—— 四种部署形态的统一运维入口
# 形态：standalone（01 裸机 systemd） / docker（02 单容器）
#       / sentinel（03 一主二从三哨兵） / cluster（04 三主三从集群）
#       / cluster-binary（05 裸机二进制 3 节点 × 2 实例，3 主 3 从）
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#       不带参数或 ./manage.sh help 打印完整用法矩阵
# 说明：
#   - -y 为全局标志，可放在任意参数位置，跳过破坏性动作（failover/upgrade）确认
#   - 修改密码时：除本脚本顶部 REDIS_PASS 外，请同步修改各子目录脚本/配置
#     （对照关系见 README.md 第 6.2 节）
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_PASS="${REDIS_PASS:-ChangeMe_123}"   # 统一密码：支持环境变量覆盖，须与各形态部署密码一致
MASTER_NAME="mymaster"                     # 哨兵监控的主节点名称（与 03-sentinel/deploy.sh 一致）
# 裸机形态路径（与 01-standalone/install-redis.sh 顶部保持一致）
SA_INSTALL_DIR="/usr/local/redis"
SA_BIN="${SA_INSTALL_DIR}/bin"
SA_CLI="${SA_BIN}/redis-cli"
SA_CONF_DIR="${SA_INSTALL_DIR}/etc"
SA_DATA_DIR="${SA_INSTALL_DIR}/data"
SA_SERVICE="redis"
SA_PORT="6379"
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SA_DIR="${ROOT_DIR}/01-standalone"
DC_DIR="${ROOT_DIR}/02-docker"
SEN_DIR="${ROOT_DIR}/03-sentinel"
CLU_DIR="${ROOT_DIR}/04-cluster"
# cluster-binary 裸机集群形态委托给 05-cluster-binary/manage-local.sh（仅操作本机节点）
if [ "${1:-}" = "cluster-binary" ]; then
    shift
    exec bash "${ROOT_DIR}/05-cluster-binary/manage-local.sh" ${1+"$@"}
fi

ASSUME_YES=0   # -y 标志：1 表示跳过破坏性动作确认
FAILED=0       # verify 动作的失败断言计数

# ---------- 输出与通用辅助 ----------
info()  { echo "[INFO] ==> $*"; }
ok()    { echo "[OK] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

assert_root() {
    # 裸机形态需要 root（systemctl / 读写 /usr/local/redis）
    [ "$(id -u)" -eq 0 ] || error "standalone 形态需要 root 权限，请 sudo 后重试"
}

assert_docker() {
    command -v docker >/dev/null 2>&1 || error "未安装 docker，请先安装 Docker 与 Compose V2 插件"
}

compose() {
    # 用法：compose <compose目录> <compose子命令...>
    local dir="$1"; shift
    (cd "${dir}" && docker compose "$@")
}

confirm_or_exit() {
    # 破性动作确认：-y 跳过；否则必须输入 yes
    if [ "${ASSUME_YES}" -eq 1 ]; then
        info "已指定 -y，跳过确认：$1"
        return 0
    fi
    local ans=""
    read -r -p "[确认] $1 确认执行? 输入 yes 继续: " ans || true
    [ "${ans}" = "yes" ] || error "已取消（未输入 yes）"
}

wait_healthy() {
    # 用法：wait_healthy <容器名> [最长秒数]；healthy 返回 0，超时返回 1
    local c="$1" max="${2:-90}" i st
    for i in $(seq 1 "${max}"); do
        st="$(docker inspect -f '{{.State.Health.Status}}' "${c}" 2>/dev/null || true)"
        if [ "${st}" = "healthy" ]; then return 0; fi
        sleep 1
    done
    return 1
}

wait_ping() {
    # 用法：wait_ping <容器名> [最长秒数]；容器内 redis-cli 认证 ping 返回 PONG 即成功
    local c="$1" max="${2:-30}" i out
    for i in $(seq 1 "${max}"); do
        out="$(docker exec "${c}" redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
        if [ "${out}" = "PONG" ]; then return 0; fi
        sleep 1
    done
    return 1
}

bgsave_wait_local() {
    # 裸机：触发 BGSAVE 并轮询 info persistence 直至落盘完成（最多 60 秒）
    "${SA_CLI}" -a "${REDIS_PASS}" --no-auth-warning -p "${SA_PORT}" bgsave >/dev/null 2>&1 || true
    local i out prog st
    for i in $(seq 1 30); do
        out="$("${SA_CLI}" -a "${REDIS_PASS}" --no-auth-warning -p "${SA_PORT}" info persistence 2>/dev/null | tr -d '\r' || true)"
        prog="$(echo "${out}" | grep '^rdb_bgsave_in_progress:' | cut -d: -f2)"
        st="$(echo "${out}" | grep '^rdb_last_bgsave_status:' | cut -d: -f2)"
        if [ "${prog:-1}" = "0" ] && [ "${st:-}" = "ok" ]; then return 0; fi
        sleep 2
    done
    error "裸机实例 BGSAVE 60 秒内未完成，请检查磁盘与负载后重试"
}

bgsave_wait_docker() {
    # 容器：触发 BGSAVE 并轮询 info persistence 直至落盘完成（最多 60 秒）
    local c="$1" i out prog st
    docker exec "${c}" redis-cli -a "${REDIS_PASS}" --no-auth-warning bgsave >/dev/null 2>&1 || true
    for i in $(seq 1 30); do
        out="$(docker exec "${c}" redis-cli -a "${REDIS_PASS}" --no-auth-warning info persistence 2>/dev/null | tr -d '\r' || true)"
        prog="$(echo "${out}" | grep '^rdb_bgsave_in_progress:' | cut -d: -f2)"
        st="$(echo "${out}" | grep '^rdb_last_bgsave_status:' | cut -d: -f2)"
        if [ "${prog:-1}" = "0" ] && [ "${st:-}" = "ok" ]; then return 0; fi
        sleep 2
    done
    error "容器 ${c} BGSAVE 60 秒内未完成，请检查磁盘与负载后重试"
}

sentinel_addr() {
    # 从哨兵1查询当前主节点地址（两行输出：主机名/端口；哨兵未设密码，无需 -a）
    docker exec redis-sentinel1 redis-cli -p 26379 \
        sentinel get-master-addr-by-name "${MASTER_NAME}" 2>/dev/null | tr -d '\r"' || true
}

cluster_topology() {
    # 集群精简拓扑：每节点一行（id 前 8 位 / 地址 / 角色 / 所属主节点）
    docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        cluster nodes 2>/dev/null | tr -d '\r' | awk '{
            id = substr($1, 1, 8)
            addr = $2; sub(/@.*/, "", addr)
            flags = $3; mid = $4
            role = (index("," flags ",", ",master,") > 0) ? "master" : "slave"
            printf "  %s  %-21s role:%-6s master:%s\n", id, addr, role, (mid == "-" ? "-" : substr(mid, 1, 8))
        }'
}

assert_eq() {
    # 用法：assert_eq <期望值> <实际值> <断言描述>
    if [ "$1" = "$2" ]; then
        echo "[PASS] $3（实际值：$2）"
    else
        echo "[FAIL] $3：期望 \"$1\"，实际 \"${2:-空}\""
        FAILED=$((FAILED + 1))
    fi
}

# ============================ 用法矩阵 ============================
usage() {
    cat <<'EOF'
==============================================================
Redis 一键运维脚本 manage.sh
用法：./manage.sh <形态> <动作> [参数] [-y]
      -y 可放在任意参数位置：跳过破坏性动作（failover/upgrade）的确认
形态：standalone（01 裸机）| docker（02 单容器）
      | sentinel（03 主从+哨兵）| cluster（04 三主三从集群）
      | cluster-binary（05 裸机二进制 3 节点 × 2 实例，3 主 3 从）

动作矩阵（Y 支持 / - 不适用）：
  动作                 standalone  docker  sentinel  cluster   说明
  -------------------  ----------  ------  --------  --------  ----------------------------------------
  deploy                   Y        Y        Y        Y      从零一键部署（cluster 可选传宿主机IP）
  status                   Y        Y        Y        Y      查看运行/复制/集群状态与拓扑
  start|stop|restart       Y        Y        Y        Y      启动/停止/重启（standalone 走 systemctl）
  failover                 -        -        Y        Y      手动故障转移（破坏性，需确认或 -y）
  backup [目录]            Y        Y        Y        Y      BGSAVE 在线备份（默认 ./backup-时间戳）
  upgrade <版本>           Y        Y        Y        Y      升级（破坏性，需确认或 -y；版本如 8.12.2）
  verify                   Y        Y        Y        Y      status + 完整健康断言

特殊参数：
  sentinel failover        无参数：哨兵对 mymaster 发起切换并验证新主
  cluster failover <端口>  端口取 7000-7005：指定主节点的从库执行 cluster failover 接管
  cluster deploy [IP]      多网卡机器建议显式传入宿主机 IP
  upgrade <版本>           版本号格式 X.Y 或 X.Y.Z（docker 形态即镜像 tag）

示例：
  ./manage.sh cluster deploy                    # 一键部署 3 主 3 从集群
  ./manage.sh cluster deploy 192.168.1.100      # 显式指定宿主机 IP
  ./manage.sh sentinel failover                 # 哨兵手动切换（交互确认）
  ./manage.sh cluster failover 7000 -y          # 让 7000 主节点的从库接管（免确认）
  ./manage.sh <形态> backup /data/bak          # 备份到指定目录（如 cluster backup /data/bak）
  ./manage.sh cluster upgrade 8.12.2 -y         # 集群滚动升级到 redis:8.12.2
  ./manage.sh sentinel verify                   # 哨兵健康断言（num-slaves=2 等）
==============================================================
EOF
}

# ============================ deploy：从零一键部署 ============================
cmd_deploy() {
    case "${FORM}" in
        standalone)
            assert_root
            info "standalone：调用 01-standalone/install-redis.sh（源码编译 + systemd）..."
            bash "${SA_DIR}/install-redis.sh"
            ok "standalone 部署完成（systemctl is-active 应为 active）"
            ;;
        docker)
            assert_docker
            info "docker：02-docker 目录执行 docker compose up -d ..."
            compose "${DC_DIR}" up -d
            info "等待容器 redis-standalone 变为 healthy（最多 90 秒）..."
            wait_healthy redis-standalone 90 || error "容器未在 90 秒内变为 healthy，请排查 docker logs redis-standalone"
            local p
            p="$(docker exec redis-standalone redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
            [ "${p}" = "PONG" ] || error "部署后 redis-cli ping 未返回 PONG"
            ok "docker 部署完成（redis-standalone healthy，ping PONG）"
            ;;
        sentinel)
            assert_docker
            info "sentinel：调用 03-sentinel/deploy.sh（生成 6 份配置并启动，等待复制建立）..."
            bash "${SEN_DIR}/deploy.sh"
            ok "sentinel 部署完成（一主二从三哨兵已就绪）"
            ;;
        cluster)
            assert_docker
            info "cluster：调用 04-cluster/create-cluster.sh（建群并验证 cluster_state:ok）..."
            if [ -n "${PARAM1:-}" ]; then
                bash "${CLU_DIR}/create-cluster.sh" "${PARAM1}"
            else
                bash "${CLU_DIR}/create-cluster.sh"
            fi
            ok "cluster 部署完成（3 主 3 从，cluster_state:ok）"
            ;;
    esac
}

# ============================ status：状态查看 ============================
cmd_status() {
    case "${FORM}" in
        standalone)
            local act p
            act="$(systemctl is-active "${SA_SERVICE}" 2>/dev/null || true)"
            echo "  systemctl is-active ${SA_SERVICE} → ${act:-unknown}"
            p="$("${SA_CLI}" -a "${REDIS_PASS}" --no-auth-warning -p "${SA_PORT}" ping 2>/dev/null || true)"
            echo "  本机 redis-cli ping → ${p:-FAIL}"
            [ "${act}" = "active" ] || error "redis 服务非 active（当前：${act:-unknown}）"
            [ "${p}" = "PONG" ] || error "redis-cli ping 未返回 PONG"
            ok "standalone 状态正常：active + PONG"
            ;;
        docker)
            assert_docker
            compose "${DC_DIR}" ps
            local p
            p="$(docker exec redis-standalone redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
            echo "  docker exec redis-standalone redis-cli ping → ${p:-FAIL}"
            [ "${p}" = "PONG" ] || error "redis-standalone ping 未返回 PONG（容器是否运行？）"
            ok "docker 状态正常：容器在运行且 ping PONG"
            ;;
        sentinel)
            assert_docker
            local mhost mport addr
            addr="$(sentinel_addr)"
            mhost="$(echo "${addr}" | sed -n '1p')"
            mport="$(echo "${addr}" | sed -n '2p')"
            if [ -n "${mhost}" ]; then
                echo "  哨兵视角当前主节点：${mhost}:${mport}"
                info "当前主库 info replication："
                docker exec "${mhost}" redis-cli -a "${REDIS_PASS}" --no-auth-warning \
                    info replication 2>/dev/null | tr -d '\r' | grep -E '^(role|connected_slaves|slave[0-9]+|master_)' || true
            else
                error "无法从哨兵获取主节点地址（redis-sentinel1 是否运行？）"
            fi
            info "哨兵1 视角：sentinel master ${MASTER_NAME}"
            docker exec redis-sentinel1 redis-cli -p 26379 sentinel master "${MASTER_NAME}" 2>/dev/null | tr -d '\r'
            ok "sentinel 状态输出完毕（关注 role:master、connected_slaves:2、num-slaves:2）"
            ;;
        cluster)
            assert_docker
            local n out ci
            info "逐节点 ping（redis-node-1..6）："
            for n in 1 2 3 4 5 6; do
                out="$(docker exec "redis-node-${n}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
                echo "  redis-node-${n}（宿主端口 $((6999 + n))）：${out:-FAIL}"
                [ "${out}" = "PONG" ] || error "redis-node-${n} ping 失败"
            done
            info "cluster info 关键指标（redis-node-1）："
            ci="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning cluster info 2>/dev/null | tr -d '\r' || true)"
            echo "${ci}" | grep -E '^cluster_(state|slots_ok|slots_assigned|known_nodes):' || true
            info "cluster nodes 精简拓扑（id/地址/角色/所属主）："
            cluster_topology
            ok "cluster 状态输出完毕（关注 cluster_state:ok 与 3 master + 3 slave）"
            ;;
    esac
}

# ============================ start|stop|restart ============================
cmd_svc() {
    case "${FORM}" in
        standalone)
            assert_root
            info "systemctl ${ACTION} ${SA_SERVICE} ..."
            systemctl "${ACTION}" "${SA_SERVICE}"
            sleep 1
            echo "  当前状态：systemctl is-active → $(systemctl is-active "${SA_SERVICE}" 2>/dev/null || true)"
            ok "standalone ${ACTION} 完成"
            ;;
        docker)
            assert_docker
            info "02-docker：docker compose ${ACTION} ..."
            compose "${DC_DIR}" "${ACTION}" || error "docker compose ${ACTION} 失败：若容器尚未创建，请先执行 ./manage.sh docker deploy"
            ok "docker ${ACTION} 完成"
            ;;
        sentinel)
            assert_docker
            info "03-sentinel：docker compose ${ACTION}（全部 6 个容器）..."
            compose "${SEN_DIR}" "${ACTION}" || error "docker compose ${ACTION} 失败：若容器尚未创建，请先执行 ./manage.sh sentinel deploy"
            ok "sentinel ${ACTION} 完成"
            ;;
        cluster)
            assert_docker
            info "04-cluster：docker compose ${ACTION}（全部 6 个节点）..."
            compose "${CLU_DIR}" "${ACTION}" || error "docker compose ${ACTION} 失败：若容器尚未创建，请先执行 ./manage.sh cluster deploy"
            ok "cluster ${ACTION} 完成"
            ;;
    esac
}

# ============================ sentinel failover：哨兵手动切换 ============================
cmd_sentinel_failover() {
    assert_docker
    confirm_or_exit "将触发哨兵手动故障转移（当前主会被降级为副本，可能出现秒级写中断）"
    local addr old_host old_port new_host="" new_port="" i
    addr="$(sentinel_addr)"
    old_host="$(echo "${addr}" | sed -n '1p')"
    old_port="$(echo "${addr}" | sed -n '2p')"
    [ -n "${old_host}" ] || error "无法从哨兵获取当前主地址（redis-sentinel1 是否运行？）"
    info "切换前主节点：${old_host}:${old_port}"
    info "发送 sentinel failover ${MASTER_NAME}（哨兵未设密码，无需认证）..."
    docker exec redis-sentinel1 redis-cli -p 26379 sentinel failover "${MASTER_NAME}"
    info "轮询哨兵等待主节点切换（最多 30 秒）..."
    for i in $(seq 1 30); do
        addr="$(sentinel_addr)"
        new_host="$(echo "${addr}" | sed -n '1p')"
        new_port="$(echo "${addr}" | sed -n '2p')"
        if [ -n "${new_host}" ] && [ "${new_host}" != "${old_host}" ]; then
            break
        fi
        sleep 1
    done
    if [ -z "${new_host}" ] || [ "${new_host}" = "${old_host}" ]; then
        error "30 秒内主节点未切换（仍为 ${old_host}），请查看 docker logs redis-sentinel1"
    fi
    ok "切换完成：新主节点 = ${new_host}:${new_port}（原主 ${old_host}:${old_port}）"
    info "各节点当前角色确认（info replication）："
    local c r
    for c in redis-master redis-replica1 redis-replica2; do
        r="$(docker exec "${c}" redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null \
            | tr -d '\r' | grep -E '^(role|master_host|master_port):' | tr '\n' ' ' || true)"
        echo "  ${c}: ${r:-无法获取（容器未运行？）}"
    done
    ok "sentinel failover 完成（应恰好 1 个节点 role:master，其余为 slave）"
}

# ============================ cluster failover：指定主的从库接管 ============================
cmd_cluster_failover() {
    assert_docker
    local port="${PARAM1:-}"
    [[ "${port}" =~ ^(700[0-5])$ ]] || error "用法：./manage.sh cluster failover <master端口> [-y]（端口取 7000-7005）"
    local idx=$((port - 6999))
    local mid role
    mid="$(docker exec "redis-node-${idx}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        cluster myid 2>/dev/null | tr -d '\r' || true)"
    [ -n "${mid}" ] || error "无法获取 redis-node-${idx} 的节点 ID（容器是否在运行？）"
    role="$(docker exec "redis-node-${idx}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        info replication 2>/dev/null | tr -d '\r' | grep '^role:' | cut -d: -f2 || true)"
    [ "${role:-}" = "master" ] \
        || error "redis-node-${idx}（端口 ${port}）当前角色为 ${role:-未知}，仅支持对 master 端口执行 failover"
    # 在 cluster nodes 中找到该 master 名下的一个健康 slave（第 4 列为所属主节点 ID）
    local nodes slave_port="" nid saddr sflags smid _rest
    nodes="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        cluster nodes 2>/dev/null | tr -d '\r' || true)"
    [ -n "${nodes}" ] || error "无法读取 cluster nodes（集群是否在运行？）"
    while read -r nid saddr sflags smid _rest; do
        [ -n "${nid}" ] || continue
        [ "${smid}" = "${mid}" ] || continue
        case ",${sflags}," in *,fail,*) continue ;; esac   # 跳过已故障的从节点
        slave_port="${saddr%%@*}"
        slave_port="${slave_port##*:}"
        break
    done <<< "${nodes}"
    [ -n "${slave_port}" ] || error "未找到端口 ${port} 主节点的健康从库，无法执行接管"
    local sidx=$((slave_port - 6999))
    confirm_or_exit "将对主节点 redis-node-${idx}（端口 ${port}）执行手动故障转移，由从库 redis-node-${sidx}（端口 ${slave_port}）接管"
    info "在 redis-node-${sidx} 上执行 cluster failover（容器内监听 7000）..."
    docker exec "redis-node-${sidx}" redis-cli -c -p 7000 -a "${REDIS_PASS}" --no-auth-warning cluster failover
    info "等待从库完成接管（最多 30 秒，轮询其 role 是否变为 master）..."
    local i newrole=""
    for i in $(seq 1 30); do
        newrole="$(docker exec "redis-node-${sidx}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
            info replication 2>/dev/null | tr -d '\r' | grep '^role:' | cut -d: -f2 || true)"
        if [ "${newrole:-}" = "master" ]; then break; fi
        sleep 1
    done
    [ "${newrole:-}" = "master" ] \
        || error "30 秒内 redis-node-${sidx} 未完成接管（role 仍为 ${newrole:-未知}），请查看 docker logs redis-node-${sidx}"
    ok "故障转移完成：redis-node-${sidx}（端口 ${slave_port}）已升为主"
    info "重新打印拓扑验证（原主 redis-node-${idx} 应变为 slave）："
    cluster_topology
    local oldrole
    oldrole="$(docker exec "redis-node-${idx}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        info replication 2>/dev/null | tr -d '\r' | grep '^role:' | cut -d: -f2 || true)"
    ok "原主 redis-node-${idx} 当前角色：${oldrole:-未知}（预期 slave）"
}

# ============================ backup：在线备份 ============================
cmd_backup() {
    local dir="${PARAM1:-}"
    if [ -z "${dir}" ]; then
        dir="${ROOT_DIR}/backup-$(date +%Y%m%d-%H%M%S)"
    fi
    mkdir -p "${dir}"
    info "备份落盘目录：${dir}"
    case "${FORM}" in
        standalone)
            assert_root
            [ -d "${SA_DATA_DIR}" ] || error "未找到数据目录 ${SA_DATA_DIR}，请先执行 ./manage.sh standalone deploy"
            info "触发 BGSAVE 并等待落盘（本机 6379）..."
            bgsave_wait_local
            cp -a "${SA_DATA_DIR}/dump.rdb" "${dir}/"
            if [ -d "${SA_DATA_DIR}/appendonlydir" ]; then
                cp -a "${SA_DATA_DIR}/appendonlydir" "${dir}/"
            fi
            ok "standalone 备份完成：${dir}"
            echo "  恢复要点：systemctl stop redis 后，将备份的 dump.rdb（及 appendonlydir/）覆盖回 ${SA_DATA_DIR}/ 并 chown redis:redis，再 systemctl start redis。"
            ;;
        docker)
            assert_docker
            info "触发 BGSAVE 并等待落盘（redis-standalone）..."
            bgsave_wait_docker redis-standalone
            docker cp redis-standalone:/data/dump.rdb "${dir}/"
            if docker exec redis-standalone test -d /data/appendonlydir 2>/dev/null; then
                docker cp redis-standalone:/data/appendonlydir "${dir}/"
            fi
            ok "docker 备份完成：${dir}"
            echo "  恢复要点：docker compose stop redis 后，用 docker cp 将备份的 dump.rdb / appendonlydir 覆盖回容器 /data/，再 docker compose start redis。"
            ;;
        sentinel)
            assert_docker
            local mhost
            mhost="$(sentinel_addr | sed -n '1p')"
            [ -n "${mhost}" ] || mhost="redis-master"
            info "哨兵视角当前主库为 ${mhost}，对主库执行备份..."
            bgsave_wait_docker "${mhost}"
            docker cp "${mhost}:/data/dump.rdb" "${dir}/"
            if docker exec "${mhost}" test -d /data/appendonlydir 2>/dev/null; then
                docker cp "${mhost}:/data/appendonlydir" "${dir}/"
            fi
            ok "sentinel 备份完成（主库 ${mhost}）：${dir}"
            echo "  恢复要点：恢复前先让哨兵把该库选为主（或直接停写入），docker compose stop 后将备份覆盖回容器 /data/ 再启动。"
            ;;
        cluster)
            assert_docker
            local n
            for n in 1 2 3 4 5 6; do
                info "redis-node-${n}：BGSAVE 并等待落盘..."
                bgsave_wait_docker "redis-node-${n}"
                mkdir -p "${dir}/node-${n}"
                docker cp "redis-node-${n}:/data/." "${dir}/node-${n}/"
                echo "  已拷贝 redis-node-${n} 数据目录 → ${dir}/node-${n}/"
            done
            ok "cluster 备份完成（6 个节点）：${dir}"
            echo "  恢复要点：整集群停止后，将各节点备份分别覆盖回对应容器的 /data/（dump.rdb 与 appendonlydir/ 一并还原），再整体启动。"
            ;;
    esac
}

# ============================ upgrade：升级 ============================
upgrade_standalone() {
    local ver="$1"
    assert_root
    [ -d "${SA_CONF_DIR}" ] || error "未检测到已安装的 ${SA_INSTALL_DIR}，请先执行 ./manage.sh standalone deploy"
    local bdir="${ROOT_DIR}/backup-upgrade-$(date +%Y%m%d-%H%M%S)"
    info "升级前备份 ${SA_CONF_DIR} 与 ${SA_DATA_DIR} → ${bdir}"
    mkdir -p "${bdir}"
    cp -a "${SA_CONF_DIR}" "${bdir}/etc"
    cp -a "${SA_DATA_DIR}" "${bdir}/data"
    info "以 REDIS_VER=${ver} 重新执行 01-standalone/install-redis.sh（systemd 会重启服务）..."
    REDIS_VER="${ver}" bash "${SA_DIR}/install-redis.sh"
    local v
    v="$("${SA_BIN}/redis-server" --version 2>/dev/null || true)"
    echo "${v}" | grep -q "${ver}" || error "版本验证失败：${v:-无输出}"
    ok "standalone 升级完成：${v}"
}

upgrade_docker() {
    local ver="$1" f="${DC_DIR}/docker-compose.yml" old v
    old="$(grep -m1 -E '^[[:space:]]*image:[[:space:]]*redis:' "${f}" | sed -E 's|.*redis:([0-9][0-9.]*)|\1|')"
    info "当前镜像 redis:${old:-未知} → 目标 redis:${ver}（sed 替换 02-docker/docker-compose.yml）"
    sed -i -E "s|^([[:space:]]*image:[[:space:]]*)redis:[^[:space:]]+|\1redis:${ver}|" "${f}"
    grep -q "image: redis:${ver}" "${f}" || error "镜像 tag 替换失败，请检查 ${f}"
    compose "${DC_DIR}" up -d
    info "等待容器 redis-standalone 变为 healthy（最多 90 秒）..."
    wait_healthy redis-standalone 90 || error "升级后容器未恢复 healthy，请排查 docker logs redis-standalone"
    v="$(docker exec redis-standalone redis-server --version 2>/dev/null || true)"
    echo "${v}" | grep -q "${ver}" || error "版本验证失败：${v:-无输出}"
    ok "docker 升级完成：${v}"
}

upgrade_sentinel() {
    local ver="$1" f="${SEN_DIR}/docker-compose.yml"
    info "sed 替换 03-sentinel/docker-compose.yml 全部镜像 tag → redis:${ver}"
    sed -i -E "s|^([[:space:]]*image:[[:space:]]*)redis:[^[:space:]]+|\1redis:${ver}|" "${f}"
    info "第一步：先升级两个副本容器（--no-deps 避免连带重建主库）..."
    compose "${SEN_DIR}" up -d --no-deps redis-replica1 redis-replica2
    info "等待两个副本与主库重新同步（master_link_status:up，最多 60 秒）..."
    local i up1=0 up2=0
    for i in $(seq 1 30); do
        up1="$(docker exec redis-replica1 redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null \
            | tr -d '\r' | grep -c '^master_link_status:up' || true)"
        up2="$(docker exec redis-replica2 redis-cli -a "${REDIS_PASS}" --no-auth-warning info replication 2>/dev/null \
            | tr -d '\r' | grep -c '^master_link_status:up' || true)"
        if [ "${up1:-0}" -ge 1 ] 2>/dev/null && [ "${up2:-0}" -ge 1 ] 2>/dev/null; then
            break
        fi
        sleep 2
    done
    if [ "${up1:-0}" -lt 1 ] || [ "${up2:-0}" -lt 1 ]; then
        error "副本 60 秒内未与主库同步（master_link_status 非 up），已中止，主库未动"
    fi
    ok "两个副本已同步（master_link_status:up）"
    info "第二步：升级主容器 redis-master..."
    compose "${SEN_DIR}" up -d --no-deps redis-master
    info "等待主库恢复（redis-cli ping，最多 60 秒）..."
    wait_ping redis-master 60 || error "主库升级后 ping 失败，请排查 docker logs redis-master"
    info "第三步：同步升级三个哨兵容器（无状态，直接重建）..."
    compose "${SEN_DIR}" up -d --no-deps sentinel1 sentinel2 sentinel3
    wait_ping_sentinel || error "哨兵升级后 ping 失败，请排查 docker logs redis-sentinel1"
    local v
    v="$(docker exec redis-master redis-server --version 2>/dev/null || true)"
    echo "${v}" | grep -q "${ver}" || error "版本验证失败：${v:-无输出}"
    ok "sentinel 升级完成（先从后主）：${v}"
}

wait_ping_sentinel() {
    # 等待哨兵1恢复（哨兵无密码，普通 ping）
    local i out
    for i in $(seq 1 30); do
        out="$(docker exec redis-sentinel1 redis-cli -p 26379 ping 2>/dev/null || true)"
        if [ "${out}" = "PONG" ]; then return 0; fi
        sleep 1
    done
    return 1
}

upgrade_cluster() {
    local ver="$1" f="${CLU_DIR}/docker-compose.yml"
    # 用 cluster nodes 判断实际角色（第 2 列地址中的宿主端口 → 节点序号）
    local nodes
    nodes="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        cluster nodes 2>/dev/null | tr -d '\r' || true)"
    [ -n "${nodes}" ] || error "无法读取 cluster nodes（集群是否在运行？）"
    local MPORTS="" SPORTS="" nid addr flags mid _rest hp p
    while read -r nid addr flags mid _rest; do
        [ -n "${nid}" ] || continue
        hp="${addr%%@*}"; p="${hp##*:}"
        case ",${flags}," in
            *,master,*) MPORTS="${MPORTS} ${p}" ;;
            *)           SPORTS="${SPORTS} ${p}" ;;
        esac
    done <<< "${nodes}"
    info "当前角色（按 cluster nodes 实际判断）：master 端口[${MPORTS:- 无}]，slave 端口[${SPORTS:- 无}]"
    info "sed 替换 04-cluster/docker-compose.yml 镜像 tag（YAML 锚点单处 image，全体服务生效）→ redis:${ver}"
    sed -i -E "s|^([[:space:]]*image:[[:space:]]*)redis:[^[:space:]]+|\1redis:${ver}|" "${f}"
    grep -q "image: redis:${ver}" "${f}" || error "镜像 tag 替换失败，请检查 ${f}"
    # 逐节点滚动：先升全部 slave，再升 master；每节点 stop → up -d → 等 ping + cluster_state:ok
    local target svc n i okp st
    for target in ${SPORTS} ${MPORTS}; do
        n=$((target - 6999))
        svc="redis-node-${n}"
        info "滚动升级 ${svc}（宿主端口 ${target}）：stop → up -d ..."
        compose "${CLU_DIR}" stop "${svc}"
        compose "${CLU_DIR}" up -d "${svc}"
        for i in $(seq 1 60); do
            okp="$(docker exec "${svc}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || true)"
            st="$(docker exec "${svc}" redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
                cluster info 2>/dev/null | tr -d '\r' | grep '^cluster_state:' | cut -d: -f2 || true)"
            if [ "${okp}" = "PONG" ] && [ "${st:-}" = "ok" ]; then
                ok "${svc} 已恢复（ping PONG，cluster_state:ok）"
                break
            fi
            if [ "${i}" -eq 60 ]; then
                error "${svc} 升级后 60 秒内未恢复（ping=${okp:-无}，cluster_state=${st:-无}）"
            fi
            sleep 1
        done
    done
    info "升级后 cluster info（redis-node-1）："
    docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning \
        cluster info 2>/dev/null | tr -d '\r' | grep -E '^cluster_(state|slots_assigned|slots_ok|known_nodes):' || true
    info "各节点版本："
    local n2
    for n2 in 1 2 3 4 5 6; do
        echo "  redis-node-${n2}: $(docker exec "redis-node-${n2}" redis-server --version 2>/dev/null || echo 获取失败)"
    done
    ok "cluster 滚动升级完成（先从后主，redis:${ver}）"
}

cmd_upgrade() {
    local ver="$1"
    [[ "${ver}" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] \
        || error "版本号格式应为 X.Y 或 X.Y.Z（如 8.12 / 8.12.2），收到：${ver}"
    confirm_or_exit "将把 ${FORM} 形态升级到 redis ${ver}（升级期间服务会重启，请避开业务高峰）"
    case "${FORM}" in
        standalone) upgrade_standalone "${ver}" ;;
        docker)     assert_docker; upgrade_docker "${ver}" ;;
        sentinel)   assert_docker; upgrade_sentinel "${ver}" ;;
        cluster)    assert_docker; upgrade_cluster "${ver}" ;;
    esac
}

# ============================ verify：完整健康断言 ============================
sm_val() {
    # 从 `sentinel master` 的 键/值 交替输出中取值：上一行等于键名则打印当前行
    echo "$1" | awk -v k="$2" 'p==k{print;exit}{p=$0}'
}

cmd_verify() {
    info "verify：先执行 status，再做健康断言"
    cmd_status
    echo "  ---- 健康断言 ----"
    case "${FORM}" in
        standalone)
            assert_eq "active" "$(systemctl is-active "${SA_SERVICE}" 2>/dev/null || echo inactive)" "systemctl is-active 为 active"
            assert_eq "PONG" "$("${SA_CLI}" -a "${REDIS_PASS}" --no-auth-warning -p "${SA_PORT}" ping 2>/dev/null || echo FAIL)" "本机 redis-cli ping 返回 PONG"
            ;;
        docker)
            assert_eq "healthy" "$(docker inspect -f '{{.State.Health.Status}}' redis-standalone 2>/dev/null || echo unavailable)" "容器健康状态 healthy"
            assert_eq "PONG" "$(docker exec redis-standalone redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || echo FAIL)" "redis-cli ping 返回 PONG"
            ;;
        sentinel)
            local SM ns nos fl mhost mp
            SM="$(docker exec redis-sentinel1 redis-cli -p 26379 sentinel master "${MASTER_NAME}" 2>/dev/null | tr -d '\r' || true)"
            [ -n "${SM}" ] || error "无法获取 sentinel master ${MASTER_NAME} 输出"
            ns="$(sm_val "${SM}" num-slaves)"
            nos="$(sm_val "${SM}" num-other-sentinels)"
            fl="$(sm_val "${SM}" flags)"
            assert_eq "2" "${ns:-}" "哨兵视角 num-slaves = 2"
            assert_eq "2" "${nos:-}" "哨兵视角 num-other-sentinels = 2"
            case ",${fl:-}," in
                *,master,*) echo "[PASS] 哨兵 flags 含 master（${fl}）" ;;
                *) echo "[FAIL] 哨兵 flags 不含 master（${fl:-空}）"; FAILED=$((FAILED + 1)) ;;
            esac
            mhost="$(sentinel_addr | sed -n '1p')"
            mp="$(docker exec "${mhost:-redis-master}" redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null || echo FAIL)"
            assert_eq "PONG" "${mp}" "当前主库（${mhost:-redis-master}）ping 返回 PONG"
            ;;
        cluster)
            local ci state sok kn nodes mcnt scnt
            ci="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning cluster info 2>/dev/null | tr -d '\r' || true)"
            state="$(echo "${ci}" | grep '^cluster_state:' | cut -d: -f2)"
            sok="$(echo "${ci}" | grep '^cluster_slots_ok:' | cut -d: -f2)"
            kn="$(echo "${ci}" | grep '^cluster_known_nodes:' | cut -d: -f2)"
            assert_eq "ok" "${state:-}" "cluster_state = ok"
            assert_eq "16384" "${sok:-}" "cluster_slots_ok = 16384"
            assert_eq "6" "${kn:-}" "cluster_known_nodes = 6"
            nodes="$(docker exec redis-node-1 redis-cli -p 7000 -a "${REDIS_PASS}" --no-auth-warning cluster nodes 2>/dev/null | tr -d '\r' || true)"
            mcnt="$(echo "${nodes}" | awk -F' ' 'index(","$3",",",master,")>0{m++} END{print m+0}')"
            scnt="$(echo "${nodes}" | awk -F' ' 'index(","$3",",",slave,")>0{s++} END{print s+0}')"
            assert_eq "3" "${mcnt}" "主节点数量 = 3"
            assert_eq "3" "${scnt}" "从节点数量 = 3"
            ;;
    esac
    if [ "${FAILED}" -gt 0 ]; then
        error "健康断言有 ${FAILED} 项未通过"
    fi
    ok "verify 全部通过：${FORM} 形态健康"
}

# ============================ 参数解析与分发 ============================
# 全局 -y 标志：可在任意参数位置，剔除后剩余按 <形态> <动作> [参数] 解析
FILTERED=()
for a in "$@"; do
    case "${a}" in
        -y|--yes) ASSUME_YES=1 ;;
        *)        FILTERED+=("$a") ;;
    esac
done
set -- ${FILTERED[@]+"${FILTERED[@]}"}

FORM="${1:-}"
ACTION="${2:-}"
PARAM1="${3:-}"

if [ -z "${FORM}" ] || [ "${FORM}" = "help" ] || [ -z "${ACTION}" ]; then
    usage
    # help 主动查询正常退出；参数缺失视为用法错误
    if [ "${FORM}" = "help" ]; then exit 0; else exit 1; fi
fi

case "${FORM}" in
    standalone|docker|sentinel|cluster) ;;
    *) usage; error "未知形态：${FORM}（可选 standalone|docker|sentinel|cluster|cluster-binary）" ;;
esac

case "${ACTION}" in
    deploy)   cmd_deploy ;;
    status)   cmd_status ;;
    start|stop|restart) cmd_svc ;;
    failover)
        case "${FORM}" in
            sentinel) cmd_sentinel_failover ;;
            cluster)  cmd_cluster_failover ;;
            *)        error "failover 仅支持 sentinel / cluster 形态" ;;
        esac
        ;;
    backup)   cmd_backup ;;
    upgrade)
        [ -n "${PARAM1}" ] || error "用法：./manage.sh ${FORM} upgrade <目标版本> [-y]（版本如 8.12 或 8.12.2）"
        cmd_upgrade "${PARAM1}"
        ;;
    verify)   cmd_verify ;;
    *)        usage; error "未知动作：${ACTION}" ;;
esac
