#!/usr/bin/env bash
# =============================================================================
# Redis 一键运维脚本（manage.sh）—— 四种部署形态的统一运维入口
# 形态：standalone（01 裸机 systemd） / docker（02 单容器）
#       / sentinel（03 一主二从三哨兵） / cluster（04 三主三从集群）
#       / cluster-binary（05 裸机二进制 3 节点 × 2 实例，3 主 3 从）
# 用法：./manage.sh <形态> <动作> [参数] [-y]
#       不带参数或 ./manage.sh help 打印完整用法矩阵
# 说明：
#   - -y 为全局标志，可放在任意参数位置，跳过破坏性动作（failover/upgrade/密码修改/重置）确认
#   - 部署时默认生成随机密码；也可通过 REDIS_PASS 环境变量指定部署密码
#   - 密码管理：show-password（查看）/ change-password [新密码]（已知旧密码在线修改）
#     / reset-password [新密码]（忘记旧密码时重写配置并重启，省略新密码则随机生成）
#   - 各形态密码自动保存于配置文件/凭据文件，脚本不再依赖写死的 REDIS_PASS
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_PASS="${REDIS_PASS:-}"               # 可选：覆盖当前操作使用的密码；留空则自动读取各形态配置/凭据
REDIS_NEW_PASS="${REDIS_NEW_PASS:-}"       # 可选：change/reset-password 未传命令行参数时使用的新密码
MASTER_NAME="mymaster"                     # 哨兵监控的主节点名称（与 03-sentinel/deploy.sh 一致）
# 裸机形态路径（与 01-standalone/install-redis.sh 顶部保持一致）
SA_INSTALL_DIR="/usr/local/redis"
SA_BIN="${SA_INSTALL_DIR}/bin"
SA_CLI="${SA_BIN}/redis-cli"
SA_CONF_DIR="${SA_INSTALL_DIR}/etc"
SA_CONF_FILE="${SA_CONF_DIR}/redis.conf"
SA_ENV_FILE="${SA_CONF_DIR}/redis.env"
SA_DATA_DIR="${SA_INSTALL_DIR}/data"
SA_SERVICE="redis"
SA_PORT="6379"
SA_LAYOUT="repo"                           # repo=01-standalone 安装布局；etc-redis=兼容 /etc/redis 扁平安装（redis-docker-build 产物包）
# 裸机哨兵形态路径（兼容 redis-docker-build/deploy-node.sh 的一机一实例生产布局）
SEN_LAYOUT="repo"                          # repo=03-sentinel Docker Compose；etc-redis=裸机 /etc/redis
SEN_BM_DIR="/etc/redis"
SEN_BM_REDIS_CONF="${SEN_BM_DIR}/redis.conf"
SEN_BM_SENTINEL_CONF="${SEN_BM_DIR}/sentinel.conf"
SEN_BM_CLI="/usr/local/bin/redis-cli"
SEN_BM_REDIS_SERVICE="redis"
SEN_BM_SENTINEL_SERVICE="redis-sentinel"
SEN_BM_REDIS_PORT="6379"
SEN_BM_SENTINEL_PORT="26379"
SEN_BM_MASTER_NAME="${MASTER_NAME}"
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SA_DIR="${ROOT_DIR}/01-standalone"
DC_DIR="${ROOT_DIR}/02-docker"
SEN_DIR="${ROOT_DIR}/03-sentinel"
CLU_DIR="${ROOT_DIR}/04-cluster"
# cluster-binary 裸机集群形态委托给 05-cluster-binary/manage-local.sh（仅操作本机节点）
# 兼容 -y/--yes 出现在 cluster-binary 之前的情况（全局标志可放在任意位置）
CB_FIRST=""
for _arg in "$@"; do
    case "${_arg}" in
        -y|--yes) continue ;;
        *)        CB_FIRST="${_arg}"; break ;;
    esac
done
if [ "${CB_FIRST}" = "cluster-binary" ]; then
    CB_ARGS=()
    _removed=0
    for _arg in "$@"; do
        if [ "${_removed}" -eq 0 ] && [ "${_arg}" = "cluster-binary" ]; then
            _removed=1
            continue
        fi
        CB_ARGS+=("${_arg}")
    done
    exec bash "${ROOT_DIR}/05-cluster-binary/manage-local.sh" ${CB_ARGS[@]+"${CB_ARGS[@]}"}
fi

ASSUME_YES=0   # -y 标志：1 表示跳过破坏性动作确认
FAILED=0       # verify 动作的失败断言计数

# ---------- 输出与通用辅助 ----------
info()  { echo "[INFO] ==> $*"; }
ok()    { echo "[OK] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

assert_root() {
    # 裸机形态需要 root（systemctl / 读写 /usr/local/redis）
    [ "$(id -u)" -eq 0 ] || error "standalone 形态需要 root 权限，请 sudo 后重试"
}

assert_root_bm() {
    # 裸机 /etc/redis 主从+哨兵布局需要 root 与 systemd
    [ "$(id -u)" -eq 0 ] || error "sentinel 裸机布局需要 root 权限，请 sudo 后重试"
    command -v systemctl >/dev/null 2>&1 || error "未检测到 systemctl，sentinel 裸机布局需要 systemd 托管"
}

assert_docker() {
    command -v docker >/dev/null 2>&1 || error "未安装 docker，请先安装 Docker 与 Compose V2 插件"
}

compose() {
    # 用法：compose <compose目录> <compose子命令...>
    # 清除当前进程可能残留的 REDIS_PASS，确保 02-docker 从 .env 读取最新密码
    local dir="$1"; shift
    (cd "${dir}" && env -u REDIS_PASS docker compose "$@")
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

# ---------- 密码与配置文件通用工具 ----------
gen_random_password() {  # 生成 20 位字母数字随机密码（避免特殊字符破坏配置/systemd 解析）
    local pw
    while :; do
        pw="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
        case "${pw}" in
            *[A-Za-z]*[0-9]*|*[0-9]*[A-Za-z]*) printf '%s\n' "${pw}"; return 0 ;;
        esac
    done
}

validate_redis_password() {
    local pw="$1"
    [ "${#pw}" -ge 8 ] || error "新密码长度至少 8 位，请使用强口令"
    printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,/?-]+$' \
        || error "新密码仅支持字母/数字/._@%+=:,/?-（避免空格、|、&、#、引号等特殊字符）"
}

resolve_new_password() {  # $1=命令行新密码（可空）；为空回退 REDIS_NEW_PASS，再为空则随机生成
    local given="${1:-${REDIS_NEW_PASS:-}}"
    if [ -n "${given}" ]; then
        validate_redis_password "${given}"
        printf '%s\n' "${given}"
    else
        gen_random_password
    fi
}

env_val() {  # $1=key $2=file
    [ -f "$2" ] || return 0
    grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

detect_sentinel_layout() {
    # 优先 03-sentinel Docker Compose 自身布局；若 03-sentinel/conf 不存在且
    # 机器上是 redis-docker-build/deploy-node.sh 生成的 /etc/redis 生产布局，
    # 则切换为 etc-redis 裸机布局（redis.conf + sentinel.conf + systemd 双服务）。
    SEN_LAYOUT="repo"
    if [ -f "${SEN_BM_REDIS_CONF}" ] && [ -f "${SEN_BM_SENTINEL_CONF}" ] \
        && [ ! -f "${SEN_DIR}/conf/master.conf" ]; then
        SEN_LAYOUT="etc-redis"
        if [ -x "/usr/local/bin/redis-cli" ]; then
            SEN_BM_CLI="/usr/local/bin/redis-cli"
        else
            SEN_BM_CLI="$(command -v redis-cli 2>/dev/null || echo /usr/local/bin/redis-cli)"
        fi
        local v name
        v="$(awk '{
            for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
            if ($1 == "port" && $2 != "") { print $2; exit }
        }' "${SEN_BM_REDIS_CONF}" 2>/dev/null || true)"
        case "${v}" in ''|*[!0-9]*) ;; *) SEN_BM_REDIS_PORT="${v}" ;; esac
        v="$(awk '{
            for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
            if ($1 == "port" && $2 != "") { print $2; exit }
        }' "${SEN_BM_SENTINEL_CONF}" 2>/dev/null || true)"
        case "${v}" in ''|*[!0-9]*) ;; *) SEN_BM_SENTINEL_PORT="${v}" ;; esac
        name="$(awk '{
            for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
            if ($1 == "sentinel" && $2 == "monitor" && $3 != "") { print $3; exit }
        }' "${SEN_BM_SENTINEL_CONF}" 2>/dev/null || true)"
        [ -n "${name}" ] && SEN_BM_MASTER_NAME="${name}"
    fi
}

# ---------- 裸机 /etc/redis 哨兵布局工具（兼容 deploy-node.sh 产物） ----------
conf_requirepass() {  # $1=配置文件；读取 requirepass 并去掉 CONFIG REWRITE/Sentinel 写入的引号
    [ -f "$1" ] || return 0
    awk '{
        for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
        if ($1 == "requirepass" && $2 != "") { print $2; exit }
    }' "$1" 2>/dev/null || true
}

bm_redis_password() {
    conf_requirepass "${SEN_BM_REDIS_CONF}"
}

bm_sentinel_own_password() {
    conf_requirepass "${SEN_BM_SENTINEL_CONF}"
}

bm_sentinel_auth_pass() {
    [ -f "${SEN_BM_SENTINEL_CONF}" ] || return 0
    awk -v name="${SEN_BM_MASTER_NAME}" '{
        for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
        if ($1 == "sentinel" && $2 == "auth-pass" && $3 == name && $4 != "") { print $4; exit }
    }' "${SEN_BM_SENTINEL_CONF}" 2>/dev/null || true
}

bm_sha256_hex() {  # $1=明文密码；输出小写 SHA256（Sentinel 改写出的 ACL #hash 使用同一算法）
    local h=""
    if command -v sha256sum >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}')"
    elif command -v openssl >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')"
    fi
    h="$(printf '%s' "${h}" | tr 'A-F' 'a-f')"
    [ "${#h}" = "64" ] || return 1
    [ -z "${h//[0-9a-f]/}" ] || return 1
    printf '%s\n' "${h}"
}

bm_acl_default_hash() {  # $1=配置文件；读取 ACL `user default` 行的密码哈希（无则空）
    [ -f "$1" ] || return 0
    awk '{
        for (i = 1; i <= NF; i++) gsub(/\r/, "", $i)
        if ($1 == "user" && $2 == "default") {
            for (i = 3; i <= NF; i++) {
                if (substr($i, 1, 1) == "#" && length($i) == 65 && $i ~ /^#[0-9a-fA-F]+$/) {
                    print tolower(substr($i, 2))
                    exit
                }
            }
        }
    }' "$1" 2>/dev/null || true
}

bm_update_user_default_password() {  # $1=配置文件 $2=新密码 SHA256；同步 Sentinel 改写的 `user default ... #hash`
    local file="$1" hash="$2" tmp
    [ -f "${file}" ] || return 0
    tmp="$(mktemp)"
    awk -v newhash="#${hash}" '
        /^[[:space:]]*user[[:space:]]+default([[:space:]]|$)/ {
            line = ""
            found = 0
            for (i = 1; i <= NF; i++) {
                tok = $i
                if (tok == "nopass") continue
                if (tok ~ /^[<>]/ || (substr(tok, 1, 1) == "#" && length(tok) == 65 && tok ~ /^#[0-9a-fA-F]+$/)) {
                    if (!found) { tok = newhash; found = 1 }
                    else continue
                }
                line = line (line == "" ? "" : " ") tok
            }
            if (!found) line = line (line == "" ? "" : " ") newhash
            print line
            next
        }
        { print }
    ' "${file}" > "${tmp}" || { rm -f "${tmp}"; return 1; }
    cat "${tmp}" > "${file}" || { rm -f "${tmp}"; return 1; }
    rm -f "${tmp}"
}

bm_cli_out() {  # host port pass [redis-cli 参数...]；仅返回 stdout（已去 CR）
    local host="$1" port="$2" pass="$3"
    shift 3
    local args=(-h "${host}" -p "${port}" --no-auth-warning)
    [ -n "${pass}" ] && args+=(-a "${pass}")
    "${SEN_BM_CLI}" "${args[@]}" "$@" 2>/dev/null | tr -d '\r'
}

bm_cli_run() {  # host port pass [redis-cli 参数...]；返回 stdout+stderr（用于写命令判断 OK/ERR，已去 CR）
    local host="$1" port="$2" pass="$3"
    shift 3
    local args=(-h "${host}" -p "${port}" --no-auth-warning)
    [ -n "${pass}" ] && args+=(-a "${pass}")
    "${SEN_BM_CLI}" "${args[@]}" "$@" 2>&1 | tr -d '\r'
}

bm_sentinel_ping_detail() {  # $1=哨兵 requirepass；合并 stdout/stderr 成单行诊断（NOAUTH/WRONGPASS 等）
    bm_cli_run 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "$1" ping 2>/dev/null \
        | tr '\n' ' ' | sed 's/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'
}

bm_sentinel_auth_hint() {  # $1=诊断文本；运行中哨兵仍用旧密码时给出处理提示
    case "$1" in
        *NOAUTH*|*WRONGPASS*|*"AUTH failed"*|*"invalid password"*)
            echo "  提示：哨兵未接受配置文件中的 requirepass。常见原因：①哨兵进程未重启；②Redis Sentinel 启动/改写的 sentinel.conf 中保留了自动生成的 ACL 行（user default ... #<旧密码哈希>），配置加载时会覆盖 requirepass。请用当前新版 manage.sh，在三台哨兵全部停止后逐台重新执行 change-password/reset-password（脚本会同步更新 requirepass、auth-pass 与 user default 哈希），三台完成后再启动哨兵。"
            ;;
    esac
}

bm_wait_local_ping() {  # $1=密码 $2=最长秒数
    local pass="$1" max="${2:-30}" i out
    for i in $(seq 1 "${max}"); do
        out="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${pass}" ping 2>/dev/null || true)"
        if [ "${out}" = "PONG" ]; then return 0; fi
        sleep 1
    done
    return 1
}

bm_wait_sentinel_ping() {  # $1=哨兵 requirepass（可空） $2=最长秒数
    local pass="$1" max="${2:-30}" i out
    for i in $(seq 1 "${max}"); do
        out="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${pass}" ping 2>/dev/null || true)"
        if [ "${out}" = "PONG" ]; then return 0; fi
        sleep 1
    done
    return 1
}

detect_standalone_layout() {
    # 优先 middleware-deploy 自身布局；若不存在则兼容 redis-docker-build 产物包
    # 通过 install.sh 安装出的 /etc/redis/redis.conf + /usr/local/bin 布局。
    if [ -f "/usr/local/redis/etc/redis.conf" ]; then
        SA_LAYOUT="repo"
    elif [ -f "/etc/redis/redis.conf" ]; then
        SA_LAYOUT="etc-redis"
        SA_CONF_DIR="/etc/redis"
        SA_CONF_FILE="/etc/redis/redis.conf"
        SA_ENV_FILE="/etc/redis/redis.env"
        SA_DATA_DIR="/var/lib/redis"
        if [ -x "/usr/local/bin/redis-cli" ]; then
            SA_BIN="/usr/local/bin"
            SA_CLI="/usr/local/bin/redis-cli"
        else
            SA_CLI="$(command -v redis-cli 2>/dev/null || echo /usr/local/bin/redis-cli)"
            SA_BIN="$(dirname "${SA_CLI}")"
        fi
        # 数据目录以配置中的 dir 为准（仅采用绝对路径）
        local d
        d="$(awk '/^[[:space:]]*dir[[:space:]]/{print $2; exit}' "${SA_CONF_FILE}" 2>/dev/null | tr -d '\r' || true)"
        case "${d}" in /*) SA_DATA_DIR="${d}" ;; esac
    else
        SA_LAYOUT="repo"
    fi
    # 若配置中显式指定了 port，则以配置端口为准（默认 6379）
    if [ -f "${SA_CONF_FILE}" ]; then
        local p
        p="$(awk '/^[[:space:]]*port[[:space:]]/{print $2; exit}' "${SA_CONF_FILE}" 2>/dev/null | tr -d '\r' || true)"
        case "${p}" in ''|*[!0-9]*) ;; *) SA_PORT="${p}" ;; esac
    fi
}

set_conf_line() {  # $1=file $2=匹配行正则 $3=替换后的完整行（原地改写，保留 inode/属主/权限）
    local file="$1" pattern="$2" replacement="$3" tmp
    [ -f "${file}" ] || error "配置文件不存在：${file}"
    tmp="$(mktemp)"
    awk -v pat="${pattern}" -v repl="${replacement}" '
        $0 ~ pat {
            if (!done) { print repl; done = 1 }
            next
        }
        { print }
        END { if (!done) print repl }
    ' "${file}" > "${tmp}"
    cat "${tmp}" > "${file}"
    rm -f "${tmp}"
}

write_env_file() {  # $1=文件 $2=password（写入 REDIS_PASS 与 REDISCLI_AUTH，0600 root:root）
    local file="$1" pw="$2" tmp
    tmp="${file}.tmp.$$"
    (
        umask 077
        {
            echo "# Redis 运行凭据（root 0600；供 manage.sh 与运维脚本使用，勿提交仓库）"
            printf 'REDIS_PASS=%s\n' "${pw}"
            printf 'REDISCLI_AUTH=%s\n' "${pw}"
        } > "${tmp}"
    )
    chown root:root "${tmp}" 2>/dev/null || true
    chmod 0600 "${tmp}"
    mv -f "${tmp}" "${file}"
}

sa_saved_password() {
    local pw=""
    if [ -f "${SA_ENV_FILE}" ]; then
        pw="$(env_val REDISCLI_AUTH "${SA_ENV_FILE}")"
        [ -n "${pw}" ] || pw="$(env_val REDIS_PASS "${SA_ENV_FILE}")"
    fi
    if [ -z "${pw}" ] && [ -f "${SA_CONF_FILE}" ]; then
        pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${SA_CONF_FILE}" 2>/dev/null | tr -d '\r' || true)"
    fi
    printf '%s' "${pw}"
}

dc_saved_password() {
    env_val REDIS_PASS "${DC_DIR}/.env"
}

sen_saved_password() {
    if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        bm_redis_password
        return 0
    fi
    local f pw=""
    for f in "${SEN_DIR}/conf/master.conf" "${SEN_DIR}/conf/replica1.conf" "${SEN_DIR}/conf/replica2.conf"; do
        if [ -f "${f}" ]; then
            pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${f}" 2>/dev/null | tr -d '\r' || true)"
            [ -n "${pw}" ] && break
        fi
    done
    printf '%s' "${pw}"
}

clu_saved_password() {
    local f pw=""
    for f in "${CLU_DIR}"/conf/node-*.conf; do
        if [ -f "${f}" ]; then
            pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${f}" 2>/dev/null | tr -d '\r' || true)"
            [ -n "${pw}" ] && break
        fi
    done
    printf '%s' "${pw}"
}

docker_ping() {  # $1=容器名 $2=密码；输出 PONG 或空
    docker exec "$1" redis-cli -a "$2" --no-auth-warning ping 2>/dev/null | tr -d '\r' || true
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
  deploy                   Y        Y        Y        Y      从零一键部署（cluster 可选传宿主机IP；默认随机密码）
  status                   Y        Y        Y        Y      查看运行/复制/集群状态与拓扑
  start|stop|restart       Y        Y        Y        Y      启动/停止/重启（standalone 走 systemctl）
  show-password            Y        Y        Y        Y      查看当前保存的 Redis 密码
  change-password [新密码] Y        Y        Y        Y      已知旧密码时在线修改（省略新密码则随机生成，需确认或 -y）
  reset-password [新密码]  Y        Y        Y        Y      忘记旧密码时重写配置并重启（省略则随机生成，破坏性需确认/-y）
  failover                 -        -        Y        Y      手动故障转移（破坏性，需确认或 -y）
  backup [目录]            Y        Y        Y        Y      BGSAVE 在线备份（默认 ./backup-时间戳）
  upgrade <版本>           Y        Y        Y        Y      升级（破坏性，需确认或 -y；版本如 8.12.2）
  verify                   Y        Y        Y        Y      status + 完整健康断言

部署密码：
  - 未指定 REDIS_PASS 时自动生成 20 位随机密码并打印/写入对应配置或凭据文件；
  - 指定密码：REDIS_PASS='你的强密码' ./manage.sh <形态> deploy
  - 密码仅支持字母/数字/._@%+=:,/?-，长度至少 8 位
  - cluster-binary（裸机二进制集群）同样支持 show-password / change-password / reset-password，
    由 05-cluster-binary/manage-local.sh 在本机执行（三台节点需依次执行相同操作）
  - standalone 自动识别 middleware-deploy 布局（/usr/local/redis/etc）与
    redis-docker-build 扁平安装布局（/etc/redis/redis.conf，兼容其 install.sh 产物包）；
    若同时存在 /etc/redis/sentinel.conf，standalone change/reset-password 会拒绝执行
  - sentinel 自动识别 03-sentinel Docker Compose 布局与 redis-docker-build 裸机生产布局
    （/etc/redis/redis.conf + /etc/redis/sentinel.conf，systemd 单元 redis/redis-sentinel）；
    裸机布局支持 show-password/status/verify/start/stop/restart/change-password/reset-password，
    show-password 分别显示数据节点密码、哨兵 auth-pass 与哨兵自身 requirepass；
    change-password/reset-password 必须由三台显式传入同一新密码，且必须先在三台执行
    systemctl stop redis-sentinel（脚本会检查本机及 known-sentinel 对端端口，未全停会拒绝），
    本机将更新 redis.conf（requirepass/masterauth）与 sentinel.conf（requirepass/auth-pass），
    备份 *.bak-时间戳 后重启 redis.service（哨兵保持停止）；三台全部完成后逐台执行
    systemctl start redis-sentinel，再在任意节点执行 ./manage.sh sentinel verify；
    裸机布局的 deploy/upgrade/backup/failover 仍由原产物包 deploy-node.sh 或手工执行

特殊参数：
  sentinel failover        无参数：哨兵对 mymaster 发起切换并验证新主
  cluster failover <端口>  端口取 7000-7005：指定主节点的从库执行 cluster failover 接管
  cluster deploy [IP]      多网卡机器建议显式传入宿主机 IP
  upgrade <版本>           版本号格式 X.Y 或 X.Y.Z（docker 形态即镜像 tag）
  change-password [新密码] 省略新密码则随机生成（裸机哨兵布局必须显式传入同一新密码）；
                           旧密码无法认证时请改用 reset-password
  reset-password [新密码]  不校验旧密码；重写配置并重启服务/容器，可用 -y 免确认
                           （裸机哨兵布局需先停三台哨兵并显式传入同一新密码）

示例：
  ./manage.sh cluster deploy                    # 一键部署 3 主 3 从集群（随机密码）
  REDIS_PASS='Str0ngPass_2026' ./manage.sh cluster deploy 192.168.1.100  # 指定密码部署
  ./manage.sh standalone show-password          # 查看当前密码
  ./manage.sh cluster change-password 'NewPass_2026' -y  # 集群在线修改密码
  ./manage.sh sentinel reset-password -y        # 忘记密码时重置为随机密码并重启（Docker）
  ./manage.sh sentinel change-password 'NewPass_2026' -y  # 裸机哨兵：先停三台哨兵，三台执行相同新密码
  ./manage.sh sentinel start                    # 裸机哨兵：启动本机 redis 与 redis-sentinel
  ./manage.sh sentinel failover                 # 哨兵手动切换（交互确认，Docker 布局）
  ./manage.sh cluster failover 7000 -y          # 让 7000 主节点的从库接管（免确认）
  ./manage.sh <形态> backup /data/bak          # 备份到指定目录（如 cluster backup /data/bak）
  ./manage.sh cluster upgrade 8.12.2 -y         # 集群滚动升级到 redis:8.12.2
  ./manage.sh sentinel verify                   # 哨兵健康断言（num-slaves=2 等）
==============================================================
EOF
}

# ============================ deploy：从零一键部署 ============================
cmd_deploy() {
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        error "检测到已有 /etc/redis 裸机哨兵部署；不通过 manage.sh 覆盖部署，请使用 redis-docker-build 产物包内的 deploy-node.sh（或从零部署请先卸载旧实例）"
    fi
    case "${FORM}" in
        standalone)
            assert_root
            info "standalone：调用 01-standalone/install-redis.sh（源码编译 + systemd）..."
            bash "${SA_DIR}/install-redis.sh"
            ok "standalone 部署完成（systemctl is-active 应为 active）"
            ;;
        docker)
            assert_docker
            info "docker：调用 02-docker/deploy.sh（默认随机密码或指定 REDIS_PASS）..."
            bash "${DC_DIR}/deploy.sh"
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
            if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
                bm_status
            else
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
            fi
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
            case "${ACTION}" in
                start|restart) sa_precheck_etc_redis_start ;;
            esac
            info "systemctl ${ACTION} ${SA_SERVICE} ..."
            if ! systemctl "${ACTION}" "${SA_SERVICE}"; then
                sa_hint_etc_redis_start_issue "$(systemctl is-active "${SA_SERVICE}" 2>/dev/null || true)"
                error "systemctl ${ACTION} ${SA_SERVICE} 失败，请按上方提示排查"
            fi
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
            if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
                bm_svc
            else
                assert_docker
                info "03-sentinel：docker compose ${ACTION}（全部 6 个容器）..."
                compose "${SEN_DIR}" "${ACTION}" || error "docker compose ${ACTION} 失败：若容器尚未创建，请先执行 ./manage.sh sentinel deploy"
                ok "sentinel ${ACTION} 完成"
            fi
            ;;
        cluster)
            assert_docker
            info "04-cluster：docker compose ${ACTION}（全部 6 个节点）..."
            compose "${CLU_DIR}" "${ACTION}" || error "docker compose ${ACTION} 失败：若容器尚未创建，请先执行 ./manage.sh cluster deploy"
            ok "cluster ${ACTION} 完成"
            ;;
    esac
}

# ============================ 密码管理动作 ============================
sa_ping_pass() {
    local pass="$1"
    REDISCLI_AUTH="${pass}" "${SA_CLI}" -p "${SA_PORT}" --no-auth-warning ping 2>/dev/null | tr -d '\r' || true
}

sa_redis_build_uses_systemd() {
    # 读取 install.sh 留存的 /etc/redis/BUILD-INFO.txt：TLS / systemd : no / no
    [ -f "/etc/redis/BUILD-INFO.txt" ] || return 1
    local v=""
    v="$(sed -n 's/^[[:space:]]*TLS[[:space:]]*\/[[:space:]]*systemd[[:space:]]*:[[:space:]]*//p' \
        "/etc/redis/BUILD-INFO.txt" 2>/dev/null | head -n 1)"
    v="$(printf '%s' "${v}" | awk -F/ '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $NF); print $NF}')"
    case "${v}" in
        yes|YES|true|1) return 0 ;;
        *) return 1 ;;
    esac
}

sa_unit_uses_notify() {
    systemctl cat "${SA_SERVICE}" 2>/dev/null | grep -qE '^[[:space:]]*Type=notify[[:space:]]*$'
}

sa_print_type_notify_hint() {
    echo "  原因提示：${SA_SERVICE} 使用 Type=notify，但 redis-docker-build 默认构建未启用 USE_SYSTEMD（/etc/redis/BUILD-INFO.txt 中 'TLS / systemd' 为 no），Redis 不会发送 sd_notify READY，systemd 会等待约 90 秒后报 start operation timed out；请将 unit 改为 Type=simple、ExecStart 去掉 --supervised systemd，配置 supervised 改为 no，并删除 ExecStop 后 systemctl daemon-reload 再启动（新版 redis-docker-build 的 install.sh/redis.service/redis.conf.example 已修复）" >&2
}

sa_precheck_etc_redis_start() {
    # 启动/重启前拦截旧版 redis-docker-build 的两类常见故障，避免 systemctl 卡 90 秒
    [ "${SA_LAYOUT}" = "etc-redis" ] || return 0
    if [ -f "${SA_CONF_FILE}" ] && id redis >/dev/null 2>&1 && command -v su >/dev/null 2>&1 \
        && ! su -s /bin/sh redis -c "test -r '${SA_CONF_FILE}'" 2>/dev/null; then
        echo "  预检：redis 用户无法读取 ${SA_CONF_FILE}（旧版 redis-docker-build install.sh 可能将配置安装为 root:root 0640）；修复：chown redis:redis ${SA_CONF_FILE} && chmod 0640 ${SA_CONF_FILE}" >&2
        error "已中止 systemctl ${ACTION} ${SA_SERVICE}：请先修正配置文件权限后重试（或使用新版 redis-docker-build 产物包）"
    fi
    if sa_unit_uses_notify && ! sa_redis_build_uses_systemd; then
        sa_print_type_notify_hint
        error "已中止 systemctl ${ACTION} ${SA_SERVICE}：请先修正 systemd 单元/配置后重试（或使用新版 redis-docker-build 产物包）"
    fi
}

sa_hint_etc_redis_start_issue() {  # $1=systemctl is-active 结果；redis-docker-build 布局启动失败时给出排查提示
    local act="${1:-unknown}" hinted=0
    [ "${SA_LAYOUT}" = "etc-redis" ] || return 0
    echo "  当前 systemctl is-active ${SA_SERVICE} → ${act}" >&2
    if [ -f "${SA_CONF_FILE}" ] && id redis >/dev/null 2>&1 && command -v su >/dev/null 2>&1 \
        && ! su -s /bin/sh redis -c "test -r '${SA_CONF_FILE}'" 2>/dev/null; then
        echo "  原因提示：redis 用户无法读取 ${SA_CONF_FILE}（redis-docker-build install.sh 可能将配置安装为 root:root 0640）；请执行：chown redis:redis ${SA_CONF_FILE} && chmod 0640 ${SA_CONF_FILE} && systemctl start ${SA_SERVICE}" >&2
        hinted=1
    fi
    if sa_unit_uses_notify && ! sa_redis_build_uses_systemd; then
        sa_print_type_notify_hint
        hinted=1
    fi
    [ "${hinted}" = "1" ] || echo "  请排查：journalctl -u ${SA_SERVICE} -n 50 --no-pager" >&2
}

sa_change_password() {
    local new="$1" old p act
    assert_root
    [ -x "${SA_CLI}" ] || error "未找到 ${SA_CLI}，请先执行 ./manage.sh standalone deploy"
    [ -f "${SA_CONF_FILE}" ] || error "未检测到 ${SA_CONF_FILE}，请先执行 ./manage.sh standalone deploy"
    if [ "${SA_LAYOUT}" = "etc-redis" ] && [ -f "/etc/redis/sentinel.conf" ]; then
        error "检测到 /etc/redis/sentinel.conf：本机是主从+哨兵部署而非独立 standalone；请先停三台哨兵后使用 ./manage.sh sentinel change-password '<新密码>'（三台需相同新密码）"
    fi
    if [ "${SA_LAYOUT}" = "etc-redis" ]; then
        act="$(systemctl is-active "${SA_SERVICE}" 2>/dev/null || true)"
        if [ "${act}" != "active" ]; then
            sa_hint_etc_redis_start_issue "${act}"
            error "redis 服务未运行（${act:-unknown}），无法在线修改密码；请先启动 redis 后重试，或改用 ./manage.sh standalone reset-password"
        fi
    fi
    old="${REDIS_PASS:-$(sa_saved_password)}"
    [ -n "${old}" ] || error "未找到当前密码；请使用 ./manage.sh standalone reset-password 重置"
    p="$(sa_ping_pass "${old}")"
    [ "${p}" = "PONG" ] || error "当前密码无法认证（可用 reset-password 重置）"
    REDISCLI_AUTH="${old}" "${SA_CLI}" -p "${SA_PORT}" --no-auth-warning config set requirepass "${new}" >/dev/null \
        || error "CONFIG SET requirepass 失败"
    p="$(sa_ping_pass "${new}")"
    [ "${p}" = "PONG" ] || error "修改后新密码验证失败，请检查 Redis 状态"
    set_conf_line "${SA_CONF_FILE}" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
    write_env_file "${SA_ENV_FILE}" "${new}"
    REDIS_PASS="${new}"
    ok "standalone 密码已在线修改（无需重启）"
    echo "  新密码：${new}"
    echo "  已同步写入：${SA_CONF_FILE}、${SA_ENV_FILE}"
}

sa_reset_password() {
    local new="$1" i p
    assert_root
    [ -f "${SA_CONF_FILE}" ] || error "未检测到 ${SA_CONF_FILE}，请先执行 ./manage.sh standalone deploy"
    if [ "${SA_LAYOUT}" = "etc-redis" ] && [ -f "/etc/redis/sentinel.conf" ]; then
        error "检测到 /etc/redis/sentinel.conf：本机是主从+哨兵部署而非独立 standalone；请先停三台哨兵后使用 ./manage.sh sentinel reset-password '<新密码>'（三台需相同新密码）"
    fi
    set_conf_line "${SA_CONF_FILE}" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
    write_env_file "${SA_ENV_FILE}" "${new}"
    info "重启 redis 服务使新密码生效..."
    systemctl restart redis || {
        sa_hint_etc_redis_start_issue "$(systemctl is-active "${SA_SERVICE}" 2>/dev/null || true)"
        error "systemctl restart redis 失败，请排查 journalctl -u redis"
    }
    for i in $(seq 1 30); do
        p="$(sa_ping_pass "${new}")"
        if [ "${p}" = "PONG" ]; then break; fi
        sleep 1
    done
    [ "${p}" = "PONG" ] || error "重置后 redis 未在 30 秒内返回 PONG，请排查 journalctl -u redis"
    REDIS_PASS="${new}"
    ok "standalone 密码已重置并重启生效"
    echo "  新密码：${new}"
    echo "  已同步写入：${SA_CONF_FILE}、${SA_ENV_FILE}"
}

dc_change_password() {
    local new="$1" old p
    assert_docker
    old="${REDIS_PASS:-$(dc_saved_password)}"
    [ -n "${old}" ] || error "未找到当前密码；请使用 ./manage.sh docker reset-password 重置"
    p="$(docker_ping redis-standalone "${old}")"
    [ "${p}" = "PONG" ] || error "当前密码无法认证（可用 reset-password 重置；redis-standalone 是否在运行？）"
    write_env_file "${DC_DIR}/.env" "${new}"
    info "按新密码重建 redis-standalone 容器（数据卷 redis-data 保留）..."
    compose "${DC_DIR}" up -d --force-recreate || error "docker compose up -d --force-recreate 失败"
    wait_healthy redis-standalone 90 || error "重建后容器未在 90 秒内变为 healthy，请排查 docker logs redis-standalone"
    p="$(docker_ping redis-standalone "${new}")"
    [ "${p}" = "PONG" ] || error "修改后新密码验证失败，请排查 docker logs redis-standalone"
    REDIS_PASS="${new}"
    ok "docker 密码已修改并重建容器生效"
    echo "  新密码：${new}"
    echo "  已写入：${DC_DIR}/.env（0600）"
}

dc_reset_password() {
    local new="$1" p
    assert_docker
    if [ ! -f "${DC_DIR}/.env" ] && ! docker inspect redis-standalone >/dev/null 2>&1; then
        error "未检测到已部署的 redis-standalone，请先执行 ./manage.sh docker deploy"
    fi
    write_env_file "${DC_DIR}/.env" "${new}"
    info "按新密码重建 redis-standalone 容器（无需旧密码，数据卷 redis-data 保留）..."
    compose "${DC_DIR}" up -d --force-recreate || error "docker compose up -d --force-recreate 失败"
    wait_healthy redis-standalone 90 || error "重置后容器未在 90 秒内变为 healthy，请排查 docker logs redis-standalone"
    p="$(docker_ping redis-standalone "${new}")"
    [ "${p}" = "PONG" ] || error "重置后新密码验证失败，请排查 docker logs redis-standalone"
    REDIS_PASS="${new}"
    ok "docker 密码已重置并重建容器生效"
    echo "  新密码：${new}"
    echo "  已写入：${DC_DIR}/.env（0600）"
}

sen_conf_files_exist() {
    local n
    for n in master replica1 replica2; do
        [ -f "${SEN_DIR}/conf/${n}.conf" ] || return 1
    done
    for n in 1 2 3; do
        [ -f "${SEN_DIR}/conf/sentinel${n}.conf" ] || return 1
    done
}

sen_update_conf_files() {
    local new="$1" f n
    for f in master replica1 replica2; do
        set_conf_line "${SEN_DIR}/conf/${f}.conf" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
        set_conf_line "${SEN_DIR}/conf/${f}.conf" '^[[:space:]]*masterauth[[:space:]]' "masterauth ${new}"
    done
    for n in 1 2 3; do
        set_conf_line "${SEN_DIR}/conf/sentinel${n}.conf" \
            "^[[:space:]]*sentinel auth-pass ${MASTER_NAME}[[:space:]]" \
            "sentinel auth-pass ${MASTER_NAME} ${new}"
    done
}

sen_wait_replication() {  # $1=密码 $2=最长秒数；主节点 connected_slaves>=2 且三节点 PONG
    local pass="$1" max="${2:-60}" i mhost slaves p c ok
    for i in $(seq 1 "${max}"); do
        ok=1
        for c in redis-master redis-replica1 redis-replica2; do
            p="$(docker_ping "${c}" "${pass}")"
            [ "${p}" = "PONG" ] || ok=0
        done
        if [ "${ok}" -eq 1 ]; then
            mhost="$(sentinel_addr | sed -n '1p')"
            [ -n "${mhost}" ] || mhost="redis-master"
            slaves="$(docker exec "${mhost}" redis-cli -a "${pass}" --no-auth-warning info replication 2>/dev/null \
                | tr -d '\r' | awk -F: '/^connected_slaves:/{print $2}' || true)"
            case "${slaves:-}" in
                ''|*[!0-9]*) slaves=0 ;;
            esac
            if [ "${slaves}" -ge 2 ]; then return 0; fi
        fi
        sleep 1
    done
    return 1
}

sen_change_password() {
    local new="$1" old c s p
    assert_docker
    sen_conf_files_exist || error "03-sentinel 配置不完整，请先执行 ./manage.sh sentinel deploy"
    old="${REDIS_PASS:-$(sen_saved_password)}"
    [ -n "${old}" ] || error "未找到当前密码；请使用 ./manage.sh sentinel reset-password 重置"
    for c in redis-master redis-replica1 redis-replica2; do
        p="$(docker_ping "${c}" "${old}")"
        [ "${p}" = "PONG" ] || error "当前密码无法认证（${c}；可用 reset-password 重置）"
    done
    # 1) 先更新全部节点 masterauth，保证后续重连使用新密码
    for c in redis-master redis-replica1 redis-replica2; do
        docker exec "${c}" redis-cli -a "${old}" --no-auth-warning config set masterauth "${new}" >/dev/null \
            || error "CONFIG SET masterauth 失败：${c}"
    done
    # 2) 先改主节点 requirepass，再同步哨兵 auth-pass，最后改两个副本
    docker exec redis-master redis-cli -a "${old}" --no-auth-warning config set requirepass "${new}" >/dev/null \
        || error "CONFIG SET requirepass 失败：redis-master"
    for s in 1 2 3; do
        docker exec "redis-sentinel${s}" redis-cli -p 26379 sentinel set "${MASTER_NAME}" auth-pass "${new}" >/dev/null \
            || error "SENTINEL SET auth-pass 失败：redis-sentinel${s}"
    done
    for c in redis-replica1 redis-replica2; do
        docker exec "${c}" redis-cli -a "${old}" --no-auth-warning config set requirepass "${new}" >/dev/null \
            || error "CONFIG SET requirepass 失败：${c}"
    done
    sen_update_conf_files "${new}"
    sen_wait_replication "${new}" 60 \
        || error "密码已修改但主从复制未在 60 秒内恢复（connected_slaves 应为 2），请排查哨兵/主从日志"
    REDIS_PASS="${new}"
    ok "sentinel 密码已在线修改（主从 + 哨兵统一生效，无需重启）"
    echo "  新密码：${new}"
    echo "  已同步写入：${SEN_DIR}/conf/master.conf、replica1/2.conf、sentinel1/2/3.conf"
}

sen_reset_password() {
    local new="$1" p
    assert_docker
    sen_conf_files_exist || error "03-sentinel 配置不完整，请先执行 ./manage.sh sentinel deploy"
    info "以新密码重新生成 6 份配置并重启全部容器（无需旧密码，数据卷保留）..."
    REDIS_PASS="${new}" bash "${SEN_DIR}/deploy.sh" || error "03-sentinel/deploy.sh 重置失败"
    sen_wait_replication "${new}" 60 \
        || error "重置后主从复制未在 60 秒内恢复（三节点 PONG 且 connected_slaves=2），请排查 docker logs redis-master"
    p="$(docker exec redis-sentinel1 redis-cli -p 26379 ping 2>/dev/null | tr -d '\r' || true)"
    [ "${p}" = "PONG" ] || error "重置后哨兵 redis-sentinel1 未就绪，请排查 docker logs redis-sentinel1"
    REDIS_PASS="${new}"
    ok "sentinel 密码已重置并重建全部容器生效"
    echo "  新密码：${new}"
    echo "  已同步写入：${SEN_DIR}/conf/master.conf、replica1/2.conf、sentinel1/2/3.conf"
}

# ---------- 裸机 /etc/redis 主从+哨兵布局（redis-docker-build deploy-node.sh） ----------
bm_show_password() {
    assert_root_bm
    local dpw apw spw r_acl s_acl want_r want_s
    dpw="$(bm_redis_password)"
    apw="$(bm_sentinel_auth_pass)"
    spw="$(bm_sentinel_own_password)"
    if [ -z "${dpw}" ] && [ -z "${apw}" ] && [ -z "${spw}" ]; then
        error "未找到已保存的 Redis 密码：未检测到可读的 ${SEN_BM_REDIS_CONF} / ${SEN_BM_SENTINEL_CONF}（sentinel 裸机布局是否已部署？）"
    fi
    echo "=============================================================="
    echo "形态：sentinel（裸机 /etc/redis 布局）"
    echo "密码：${dpw:-未找到}（数据节点 requirepass + masterauth）"
    echo "  来源：${SEN_BM_REDIS_CONF}"
    echo "哨兵 auth-pass（哨兵连接数据节点）：${apw:-未找到}"
    echo "哨兵 requirepass（客户端连接哨兵自身）：${spw:-未找到}"
    echo "  来源：${SEN_BM_SENTINEL_CONF}"
    r_acl="$(bm_acl_default_hash "${SEN_BM_REDIS_CONF}")"
    s_acl="$(bm_acl_default_hash "${SEN_BM_SENTINEL_CONF}")"
    if [ -n "${r_acl}" ] && [ -n "${dpw}" ]; then
        want_r="$(bm_sha256_hex "${dpw}" 2>/dev/null || true)"
        if [ -n "${want_r}" ] && [ "${r_acl}" != "${want_r}" ]; then
            echo "警告：${SEN_BM_REDIS_CONF} 的 ACL 行 user default 保存的密码哈希与 requirepass 不一致，Redis 启动时会以 ACL 行为准（可能导致 AUTH 仍为旧密码）；请重新执行 ./manage.sh sentinel change-password/reset-password。"
        fi
    fi
    if [ -n "${s_acl}" ] && [ -n "${spw}" ]; then
        want_s="$(bm_sha256_hex "${spw}" 2>/dev/null || true)"
        if [ -n "${want_s}" ] && [ "${s_acl}" != "${want_s}" ]; then
            echo "警告：${SEN_BM_SENTINEL_CONF} 的 ACL 行 user default 保存的密码哈希与 requirepass 不一致，Sentinel 启动时会以 ACL 行为准（会导致哨兵 AUTH 仍为旧密码）；请重新执行 ./manage.sh sentinel change-password/reset-password。"
        fi
    fi
    if [ -n "${REDIS_PASS}" ] && [ "${REDIS_PASS}" != "${dpw}" ]; then
        echo "提示：当前环境变量 REDIS_PASS 与保存值不同，实际操作优先使用环境变量"
    fi
    echo "=============================================================="
}

bm_status() {
    assert_root_bm
    [ -x "${SEN_BM_CLI}" ] || error "未找到 ${SEN_BM_CLI}，请确认已按 deploy-node.sh 安装 Redis 二进制"
    local act_r act_s dpw sp p sping sdiag mname addr mhost mport sm fl ns nos mp rinfo role link
    dpw="${REDIS_PASS:-$(bm_redis_password)}"
    sp="$(bm_sentinel_own_password)"
    act_r="$(systemctl is-active "${SEN_BM_REDIS_SERVICE}" 2>/dev/null || true)"
    act_s="$(systemctl is-active "${SEN_BM_SENTINEL_SERVICE}" 2>/dev/null || true)"
    echo "  systemctl is-active ${SEN_BM_REDIS_SERVICE}（本机数据节点）→ ${act_r:-unknown}"
    echo "  systemctl is-active ${SEN_BM_SENTINEL_SERVICE}（本机哨兵）→ ${act_s:-unknown}"
    p="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${dpw}" ping 2>/dev/null || true)"
    echo "  本机数据节点 redis-cli ping → ${p:-FAIL}"
    if [ "${p}" = "PONG" ]; then
        rinfo="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${dpw}" --raw info replication 2>/dev/null || true)"
        role="$(echo "${rinfo}" | awk -F: '/^role:/{print $2}')"
        link="$(echo "${rinfo}" | awk -F: '/^master_link_status:/{print $2}')"
        echo "  本机数据节点角色 → ${role:-未知}${link:+（master_link_status=${link}）}"
    fi
    sping="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" ping 2>/dev/null || true)"
    echo "  本机哨兵 redis-cli ping → ${sping:-FAIL}"
    if [ "${sping}" != "PONG" ]; then
        sdiag="$(bm_sentinel_ping_detail "${sp}")"
        [ -n "${sdiag}" ] && echo "  哨兵认证/响应详情 → ${sdiag}"
        bm_sentinel_auth_hint "${sdiag}"
    fi
    if [ "${sping}" = "PONG" ]; then
        mname="${SEN_BM_MASTER_NAME}"
        addr="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" --raw sentinel get-master-addr-by-name "${mname}" 2>/dev/null || true)"
        mhost="$(echo "${addr}" | sed -n '1p')"
        mport="$(echo "${addr}" | sed -n '2p')"
        echo "  哨兵视角当前主节点 → ${mhost:-未知}:${mport:-未知}"
        sm="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" --raw sentinel master "${mname}" 2>/dev/null || true)"
        fl="$(sm_val "${sm}" flags)"
        ns="$(sm_val "${sm}" num-slaves)"
        nos="$(sm_val "${sm}" num-other-sentinels)"
        echo "  sentinel master ${mname}：flags=${fl:-未知} num-slaves=${ns:-未知} num-other-sentinels=${nos:-未知}"
        if [ -n "${mhost}" ] && [ -n "${mport}" ]; then
            mp="$(bm_cli_out "${mhost}" "${mport}" "${dpw}" ping 2>/dev/null || true)"
            echo "  当前主库（${mhost}:${mport}）ping → ${mp:-FAIL}"
        fi
    fi
    [ "${act_r}" = "active" ] || error "redis 服务非 active（当前：${act_r:-unknown}）"
    [ "${p}" = "PONG" ] || error "本机数据节点 redis-cli ping 未返回 PONG（密码不匹配或服务未就绪？）"
    [ "${act_s}" = "active" ] || error "redis-sentinel 服务非 active（当前：${act_s:-unknown}；密码维护期间已停止时属预期，三台完成后请启动）"
    [ "${sping}" = "PONG" ] || error "本机哨兵 redis-cli ping 未返回 PONG（哨兵 requirepass/运行进程或 sentinel.conf 的 ACL user default 哈希不一致，或服务未就绪；请按上方提示处理）"
    ok "sentinel（etc-redis）状态正常：数据节点 active+PONG，哨兵 active+PONG"
}

bm_svc() {
    assert_root_bm
    local sp sdiag
    sp="$(bm_sentinel_own_password)"
    case "${ACTION}" in
        start)
            info "systemctl start ${SEN_BM_REDIS_SERVICE} ..."
            systemctl start "${SEN_BM_REDIS_SERVICE}" || error "systemctl start ${SEN_BM_REDIS_SERVICE} 失败"
            bm_wait_local_ping "${REDIS_PASS}" 30 \
                || error "数据节点启动后 30 秒内未返回 PONG，请排查 journalctl -u ${SEN_BM_REDIS_SERVICE}"
            sp="$(bm_sentinel_own_password)"
            info "systemctl start ${SEN_BM_SENTINEL_SERVICE} ..."
            systemctl start "${SEN_BM_SENTINEL_SERVICE}" || error "systemctl start ${SEN_BM_SENTINEL_SERVICE} 失败"
            if ! bm_wait_sentinel_ping "${sp}" 30; then
                sdiag="$(bm_sentinel_ping_detail "${sp}")"
                [ -n "${sdiag}" ] && echo "  哨兵认证/响应详情 → ${sdiag}"
                bm_sentinel_auth_hint "${sdiag}"
                error "哨兵启动后 30 秒内未返回 PONG，请排查 journalctl -u ${SEN_BM_SENTINEL_SERVICE}"
            fi
            ;;
        stop)
            info "systemctl stop ${SEN_BM_SENTINEL_SERVICE} ..."
            systemctl stop "${SEN_BM_SENTINEL_SERVICE}" || error "systemctl stop ${SEN_BM_SENTINEL_SERVICE} 失败"
            info "systemctl stop ${SEN_BM_REDIS_SERVICE} ..."
            systemctl stop "${SEN_BM_REDIS_SERVICE}" || error "systemctl stop ${SEN_BM_REDIS_SERVICE} 失败"
            ;;
        restart)
            info "systemctl restart ${SEN_BM_REDIS_SERVICE} ..."
            systemctl restart "${SEN_BM_REDIS_SERVICE}" || error "systemctl restart ${SEN_BM_REDIS_SERVICE} 失败"
            bm_wait_local_ping "${REDIS_PASS}" 30 \
                || error "数据节点重启后 30 秒内未返回 PONG，请排查 journalctl -u ${SEN_BM_REDIS_SERVICE}"
            sp="$(bm_sentinel_own_password)"
            info "systemctl restart ${SEN_BM_SENTINEL_SERVICE} ..."
            systemctl restart "${SEN_BM_SENTINEL_SERVICE}" || error "systemctl restart ${SEN_BM_SENTINEL_SERVICE} 失败"
            if ! bm_wait_sentinel_ping "${sp}" 30; then
                sdiag="$(bm_sentinel_ping_detail "${sp}")"
                [ -n "${sdiag}" ] && echo "  哨兵认证/响应详情 → ${sdiag}"
                bm_sentinel_auth_hint "${sdiag}"
                error "哨兵重启后 30 秒内未返回 PONG，请排查 journalctl -u ${SEN_BM_SENTINEL_SERVICE}"
            fi
            ;;
    esac
    sleep 1
    echo "  当前状态：${SEN_BM_REDIS_SERVICE}=$(systemctl is-active "${SEN_BM_REDIS_SERVICE}" 2>/dev/null || true) ${SEN_BM_SENTINEL_SERVICE}=$(systemctl is-active "${SEN_BM_SENTINEL_SERVICE}" 2>/dev/null || true)"
    ok "sentinel（etc-redis）${ACTION} 完成"
}

bm_check_sentinels_stopped() {
    # 改密前强制要求三台哨兵全部停止：先查本机 unit，再探测本机 sentinel.conf 中
    # known-sentinel 记录的对端哨兵端口，避免密码切换窗口内触发误切换。
    local act ip port peers=0
    act="$(systemctl is-active "${SEN_BM_SENTINEL_SERVICE}" 2>/dev/null || true)"
    case "${act}" in
        active|activating|reloading)
            error "本机哨兵 ${SEN_BM_SENTINEL_SERVICE} 仍为 ${act}；请先在三台都执行 systemctl stop ${SEN_BM_SENTINEL_SERVICE} 后再修改密码（避免密码切换期间触发误切换）"
            ;;
    esac
    [ -f "${SEN_BM_SENTINEL_CONF}" ] || return 0
    while read -r ip port; do
        [ -n "${ip}" ] || continue
        peers=$((peers + 1))
        if command -v timeout >/dev/null 2>&1; then
            if timeout 2 bash -c "exec 3<>/dev/tcp/${ip}/${port}" >/dev/null 2>&1; then
                error "检测到远端哨兵 ${ip}:${port} 端口仍可连接（哨兵未全部停止）；请先在三台都执行 systemctl stop ${SEN_BM_SENTINEL_SERVICE} 后再修改密码"
            fi
        fi
    done < <(awk -v name="${SEN_BM_MASTER_NAME}" '{
        for (i = 1; i <= NF; i++) { gsub(/\r/, "", $i); gsub(/"/, "", $i) }
        if ($1 == "sentinel" && $2 == "known-sentinel" && $3 == name && $4 != "" && $5 != "") print $4, $5
    }' "${SEN_BM_SENTINEL_CONF}" 2>/dev/null | sort -u)
    if [ "${peers}" -eq 0 ]; then
        echo "[WARN] 未在 ${SEN_BM_SENTINEL_CONF} 找到 known-sentinel 对端记录，无法自动探测远端哨兵端口；请确认三台 redis-sentinel 均已停止" >&2
    fi
    if ! command -v timeout >/dev/null 2>&1; then
        echo "[WARN] 未找到 timeout 命令，跳过对端哨兵端口探测；请确认三台 redis-sentinel 均已停止" >&2
    fi
}

bm_backup_conf_files() {
    local ts f
    ts="$(date +%Y%m%d%H%M%S)"
    for f in "${SEN_BM_REDIS_CONF}" "${SEN_BM_SENTINEL_CONF}"; do
        [ -f "${f}" ] || continue
        cp -a "${f}" "${f}.bak-${ts}" || error "备份 ${f} 失败"
        chmod 0600 "${f}.bak-${ts}" 2>/dev/null || true
        echo "  已备份：${f}.bak-${ts}"
    done
}

bm_apply_local_password() {  # $1=新密码 $2=change|reset
    local new="$1" mode="$2" old p i act_s new_hash
    assert_root_bm
    [ -x "${SEN_BM_CLI}" ] || error "未找到 ${SEN_BM_CLI}，请确认已按 deploy-node.sh 安装"
    [ -f "${SEN_BM_REDIS_CONF}" ] || error "未检测到 ${SEN_BM_REDIS_CONF}"
    [ -f "${SEN_BM_SENTINEL_CONF}" ] || error "未检测到 ${SEN_BM_SENTINEL_CONF}"
    bm_check_sentinels_stopped
    if [ "${mode}" = "change" ]; then
        old="${REDIS_PASS:-$(bm_redis_password)}"
        [ -n "${old}" ] || error "未找到当前数据节点密码；如已忘记请使用 ./manage.sh sentinel reset-password"
        p="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${old}" ping 2>/dev/null || true)"
        [ "${p}" = "PONG" ] || error "当前密码无法认证本机数据节点（可用 ./manage.sh sentinel reset-password 重置；本机 Redis 是否在运行？）"
    fi
    new_hash="$(bm_sha256_hex "${new}")" || error "无法计算新密码的 SHA256（需要 sha256sum 或 openssl）"
    info "备份本机配置文件（保留属主/权限）..."
    bm_backup_conf_files
    info "更新 ${SEN_BM_REDIS_CONF}（requirepass/masterauth/ACL user default）..."
    set_conf_line "${SEN_BM_REDIS_CONF}" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
    set_conf_line "${SEN_BM_REDIS_CONF}" '^[[:space:]]*masterauth[[:space:]]' "masterauth ${new}"
    bm_update_user_default_password "${SEN_BM_REDIS_CONF}" "${new_hash}" \
        || error "更新 ${SEN_BM_REDIS_CONF} 的 ACL user default 密码失败"
    info "更新 ${SEN_BM_SENTINEL_CONF}（requirepass/sentinel auth-pass/ACL user default）..."
    set_conf_line "${SEN_BM_SENTINEL_CONF}" '^[[:space:]]*requirepass[[:space:]]' "requirepass \"${new}\""
    set_conf_line "${SEN_BM_SENTINEL_CONF}" \
        "^[[:space:]]*sentinel[[:space:]]+auth-pass[[:space:]]+\"?${SEN_BM_MASTER_NAME}\"?[[:space:]]" \
        "sentinel auth-pass ${SEN_BM_MASTER_NAME} ${new}"
    bm_update_user_default_password "${SEN_BM_SENTINEL_CONF}" "${new_hash}" \
        || error "更新 ${SEN_BM_SENTINEL_CONF} 的 ACL user default 密码失败"
    info "重启本机数据节点 ${SEN_BM_REDIS_SERVICE}（哨兵保持停止，待三台都完成后再启动哨兵）..."
    systemctl restart "${SEN_BM_REDIS_SERVICE}" \
        || error "systemctl restart ${SEN_BM_REDIS_SERVICE} 失败，请排查 journalctl -u ${SEN_BM_REDIS_SERVICE}"
    for i in $(seq 1 30); do
        p="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${new}" ping 2>/dev/null || true)"
        if [ "${p}" = "PONG" ]; then break; fi
        sleep 1
    done
    [ "${p}" = "PONG" ] || error "修改后数据节点未在 30 秒内以新密码返回 PONG，请排查 journalctl -u ${SEN_BM_REDIS_SERVICE}"
    act_s="$(systemctl is-active "${SEN_BM_SENTINEL_SERVICE}" 2>/dev/null || true)"
    case "${act_s}" in
        active|activating|reloading)
            error "数据节点已切换新密码，但检测到本机哨兵处于 ${act_s}；请立即在三台停止哨兵，待三台数据节点全部完成后统一启动哨兵"
            ;;
    esac
    REDIS_PASS="${new}"
    ok "sentinel（etc-redis）本机密码已修改并重启生效（${mode}）"
    echo "  新密码：${new}"
    echo "  已更新：${SEN_BM_REDIS_CONF}（requirepass/masterauth/ACL）、${SEN_BM_SENTINEL_CONF}（requirepass/auth-pass/ACL user default）"
    echo "  哨兵 ${SEN_BM_SENTINEL_SERVICE} 保持停止；必须等三台节点都用相同新密码执行完成后，再逐台启动：systemctl start ${SEN_BM_SENTINEL_SERVICE}"
    echo "  三台启动哨兵后，在任意节点执行：./manage.sh sentinel verify"
}

bm_change_password() {
    bm_apply_local_password "$1" change
}

bm_reset_password() {
    bm_apply_local_password "$1" reset
}

bm_verify_assertions() {
    local act_r act_s dpw sp p sping sdiag sm ns nos fl addr mhost mport mp mrole mslaves
    dpw="${REDIS_PASS:-$(bm_redis_password)}"
    sp="$(bm_sentinel_own_password)"
    act_r="$(systemctl is-active "${SEN_BM_REDIS_SERVICE}" 2>/dev/null || echo inactive)"
    assert_eq "active" "${act_r}" "redis.service 为 active"
    p="$(bm_cli_out 127.0.0.1 "${SEN_BM_REDIS_PORT}" "${dpw}" ping 2>/dev/null || echo FAIL)"
    assert_eq "PONG" "${p}" "本机数据节点 ping 返回 PONG"
    act_s="$(systemctl is-active "${SEN_BM_SENTINEL_SERVICE}" 2>/dev/null || echo inactive)"
    assert_eq "active" "${act_s}" "redis-sentinel.service 为 active"
    sping="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" ping 2>/dev/null || echo FAIL)"
    if [ "${sping}" != "PONG" ]; then
        sdiag="$(bm_sentinel_ping_detail "${sp}")"
        echo "[HINT] 本机哨兵认证/响应详情：${sdiag:-无输出}"
        bm_sentinel_auth_hint "${sdiag}"
        error "本机哨兵 ping 未返回 PONG，无法继续获取 sentinel master 状态（请按上方提示处理）"
    fi
    assert_eq "PONG" "${sping}" "本机哨兵 ping 返回 PONG"
    sm="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" --raw sentinel master "${SEN_BM_MASTER_NAME}" 2>/dev/null || true)"
    [ -n "${sm}" ] || error "无法获取 sentinel master ${SEN_BM_MASTER_NAME} 输出"
    ns="$(sm_val "${sm}" num-slaves)"
    nos="$(sm_val "${sm}" num-other-sentinels)"
    fl="$(sm_val "${sm}" flags)"
    assert_eq "2" "${ns:-}" "哨兵视角 num-slaves = 2"
    assert_eq "2" "${nos:-}" "哨兵视角 num-other-sentinels = 2"
    case ",${fl:-}," in
        *,master,*) echo "[PASS] 哨兵 flags 含 master（${fl}）" ;;
        *) echo "[FAIL] 哨兵 flags 不含 master（${fl:-空}）"; FAILED=$((FAILED + 1)) ;;
    esac
    addr="$(bm_cli_out 127.0.0.1 "${SEN_BM_SENTINEL_PORT}" "${sp}" --raw sentinel get-master-addr-by-name "${SEN_BM_MASTER_NAME}" 2>/dev/null || true)"
    mhost="$(echo "${addr}" | sed -n '1p')"
    mport="$(echo "${addr}" | sed -n '2p')"
    if [ -n "${mhost}" ] && [ -n "${mport}" ]; then
        mp="$(bm_cli_out "${mhost}" "${mport}" "${dpw}" ping 2>/dev/null || echo FAIL)"
    else
        mp="FAIL"
    fi
    assert_eq "PONG" "${mp}" "当前主库（${mhost:-未知}:${mport:-未知}）ping 返回 PONG"
    if [ -n "${mhost}" ] && [ -n "${mport}" ]; then
        local minfo
        minfo="$(bm_cli_out "${mhost}" "${mport}" "${dpw}" --raw info replication 2>/dev/null || true)"
        mrole="$(echo "${minfo}" | awk -F: '/^role:/{print $2}')"
        mslaves="$(echo "${minfo}" | awk -F: '/^connected_slaves:/{print $2}')"
    else
        mrole=""; mslaves=""
    fi
    assert_eq "master" "${mrole:-}" "主库 role = master"
    assert_eq "2" "${mslaves:-}" "主库 connected_slaves = 2"
}

clu_conf_files_exist() {
    local n
    for n in 1 2 3 4 5 6; do
        [ -f "${CLU_DIR}/conf/node-${n}.conf" ] || return 1
    done
}

clu_update_conf_files() {
    local new="$1" n
    for n in 1 2 3 4 5 6; do
        set_conf_line "${CLU_DIR}/conf/node-${n}.conf" '^[[:space:]]*requirepass[[:space:]]' "requirepass ${new}"
        set_conf_line "${CLU_DIR}/conf/node-${n}.conf" '^[[:space:]]*masterauth[[:space:]]' "masterauth ${new}"
    done
}

clu_ping_node() {  # $1=节点序号 $2=密码
    docker exec "redis-node-$1" redis-cli -p 7000 -a "$2" --no-auth-warning ping 2>/dev/null | tr -d '\r' || true
}

clu_wait_ok() {  # $1=密码 $2=最长秒数：6 节点 PONG 且 cluster_state:ok
    local pass="$1" max="${2:-60}" i n p st ok
    for i in $(seq 1 "${max}"); do
        ok=1
        for n in 1 2 3 4 5 6; do
            p="$(clu_ping_node "${n}" "${pass}")"
            [ "${p}" = "PONG" ] || ok=0
        done
        if [ "${ok}" -eq 1 ]; then
            st="$(docker exec redis-node-1 redis-cli -p 7000 -a "${pass}" --no-auth-warning cluster info 2>/dev/null \
                | tr -d '\r' | awk -F: '/^cluster_state:/{print $2}' || true)"
            if [ "${st}" = "ok" ]; then return 0; fi
        fi
        sleep 1
    done
    return 1
}

clu_change_password() {
    local new="$1" old n p
    assert_docker
    clu_conf_files_exist || error "04-cluster 节点配置不完整，请先执行 ./manage.sh cluster deploy"
    old="${REDIS_PASS:-$(clu_saved_password)}"
    [ -n "${old}" ] || error "未找到当前密码；请使用 ./manage.sh cluster reset-password 重置"
    for n in 1 2 3 4 5 6; do
        p="$(clu_ping_node "${n}" "${old}")"
        [ "${p}" = "PONG" ] || error "当前密码无法认证（redis-node-${n}；可用 reset-password 重置）"
    done
    # 1) 全部节点先更新 masterauth；2) 再逐个更新 requirepass
    for n in 1 2 3 4 5 6; do
        docker exec "redis-node-${n}" redis-cli -p 7000 -a "${old}" --no-auth-warning config set masterauth "${new}" >/dev/null \
            || error "CONFIG SET masterauth 失败：redis-node-${n}"
    done
    for n in 1 2 3 4 5 6; do
        docker exec "redis-node-${n}" redis-cli -p 7000 -a "${old}" --no-auth-warning config set requirepass "${new}" >/dev/null \
            || error "CONFIG SET requirepass 失败：redis-node-${n}"
    done
    clu_update_conf_files "${new}"
    clu_wait_ok "${new}" 60 \
        || error "密码已修改但集群未在 60 秒内恢复（6 节点 PONG 且 cluster_state:ok），请排查 docker logs redis-node-1"
    REDIS_PASS="${new}"
    ok "cluster 密码已在线修改（6 节点统一生效，无需重启）"
    echo "  新密码：${new}"
    echo "  已同步写入：${CLU_DIR}/conf/node-1..6.conf"
}

clu_reset_password() {
    local new="$1"
    assert_docker
    clu_conf_files_exist || error "04-cluster 节点配置不完整，请先执行 ./manage.sh cluster deploy"
    clu_update_conf_files "${new}"
    info "重建全部 6 个节点容器（无需旧密码，数据卷与 nodes.conf 保留）..."
    compose "${CLU_DIR}" up -d --force-recreate || error "docker compose up -d --force-recreate 失败"
    clu_wait_ok "${new}" 60 \
        || error "重置后集群未在 60 秒内恢复（6 节点 PONG 且 cluster_state:ok），请排查 docker logs redis-node-1"
    REDIS_PASS="${new}"
    ok "cluster 密码已重置并重建全部节点生效"
    echo "  新密码：${new}"
    echo "  已重置写入：${CLU_DIR}/conf/node-1..6.conf"
}

cmd_show_password() {
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        bm_show_password
        return 0
    fi
    local pw="" src=""
    case "${FORM}" in
        standalone)
            assert_root
            pw="$(sa_saved_password)"
            if [ -f "${SA_ENV_FILE}" ]; then
                src="${SA_ENV_FILE} / ${SA_CONF_FILE}"
            else
                src="${SA_CONF_FILE}"
            fi
            ;;
        docker)
            pw="$(dc_saved_password)"
            src="${DC_DIR}/.env"
            ;;
        sentinel)
            pw="$(sen_saved_password)"
            src="${SEN_DIR}/conf/*.conf"
            ;;
        cluster)
            pw="$(clu_saved_password)"
            src="${CLU_DIR}/conf/node-*.conf"
            ;;
    esac
    if [ "${FORM}" = "standalone" ] && [ -z "${pw}" ]; then
        error "未找到已保存的 Redis 密码：未检测到 ${SA_CONF_FILE} 或 ${SA_ENV_FILE}（standalone 是否尚未部署？）"
    fi
    [ -n "${pw}" ] || error "未找到已保存的 Redis 密码（${FORM} 是否尚未部署？）"
    echo "=============================================================="
    echo "形态：${FORM}"
    echo "密码：${pw}"
    echo "来源：${src}"
    if [ "${FORM}" = "standalone" ] && [ "${SA_LAYOUT}" = "etc-redis" ] && [ -f "/etc/redis/sentinel.conf" ]; then
        echo "提示：检测到 /etc/redis/sentinel.conf（主从+哨兵部署）；改密/重置请用 ./manage.sh sentinel change-password/reset-password，勿用 standalone 改密。"
    fi
    if [ -n "${REDIS_PASS}" ] && [ "${REDIS_PASS}" != "${pw}" ]; then
        echo "提示：当前环境变量 REDIS_PASS 与保存值不同，实际操作优先使用环境变量"
    fi
    echo "=============================================================="
}

cmd_change_password() {
    local new
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ] \
        && [ -z "${PARAM1:-}" ] && [ -z "${REDIS_NEW_PASS:-}" ]; then
        error "裸机主从+哨兵改密要求三台使用同一新密码，请显式传入：./manage.sh sentinel change-password '<新密码>' -y"
    fi
    new="$(resolve_new_password "${PARAM1:-}")"
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        confirm_or_exit "将修改本机 Redis + 哨兵密码：需先停止三台 redis-sentinel；本机会更新 /etc/redis/redis.conf 与 sentinel.conf 并重启 redis.service（哨兵保持停止），三台需执行相同新密码，客户端需同步更新"
        bm_change_password "${new}"
        return 0
    fi
    confirm_or_exit "将修改 ${FORM} 的 Redis 访问密码（旧密码失效，客户端需同步更新）"
    case "${FORM}" in
        standalone) sa_change_password "${new}" ;;
        docker)     dc_change_password "${new}" ;;
        sentinel)   sen_change_password "${new}" ;;
        cluster)    clu_change_password "${new}" ;;
    esac
}

cmd_reset_password() {
    local new
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ] \
        && [ -z "${PARAM1:-}" ] && [ -z "${REDIS_NEW_PASS:-}" ]; then
        error "裸机主从+哨兵重置密码要求三台使用同一新密码，请显式传入：./manage.sh sentinel reset-password '<新密码>' -y"
    fi
    new="$(resolve_new_password "${PARAM1:-}")"
    if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        confirm_or_exit "将重置本机 Redis + 哨兵密码：需先停止三台 redis-sentinel；本机会重写 /etc/redis/redis.conf 与 sentinel.conf 并重启 redis.service（哨兵保持停止），三台需执行相同新密码"
        bm_reset_password "${new}"
        return 0
    fi
    confirm_or_exit "将重置 ${FORM} 的 Redis 密码并重启服务/容器（重置期间连接中断）"
    case "${FORM}" in
        standalone) sa_reset_password "${new}" ;;
        docker)     dc_reset_password "${new}" ;;
        sentinel)   sen_reset_password "${new}" ;;
        cluster)    clu_reset_password "${new}" ;;
    esac
}

# ============================ sentinel failover：哨兵手动切换 ============================
cmd_sentinel_failover() {
    if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
        error "裸机 /etc/redis 哨兵布局暂不支持 manage.sh sentinel failover；可手工执行：${SEN_BM_CLI} -p ${SEN_BM_SENTINEL_PORT} -a '<哨兵requirepass>' --no-auth-warning sentinel failover ${SEN_BM_MASTER_NAME}"
    fi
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
            if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
                error "裸机 /etc/redis 哨兵布局暂不支持 manage.sh sentinel backup（数据目录在远端主库本机）；请在当前主库执行 redis-cli -a '<密码>' --no-auth-warning bgsave 后备份其数据目录（通常 /var/lib/redis/dump.rdb 与 appendonlydir/）"
            fi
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
    if [ "${SA_LAYOUT}" = "etc-redis" ]; then
        error "检测到 /etc/redis/redis.conf 扁平安装布局（redis-docker-build 产物包），不能使用 middleware-deploy 的 upgrade；请用原产物包的 install.sh 升级（会保留 /etc/redis/redis.conf）"
    fi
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
        sentinel)   if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
                        error "检测到 /etc/redis 裸机哨兵布局（deploy-node.sh 产物），manage.sh 不支持其升级；请使用原产物包部署脚本升级"
                    fi
                    assert_docker; upgrade_sentinel "${ver}" ;;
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
            if [ "${SEN_LAYOUT}" = "etc-redis" ]; then
                bm_verify_assertions
            else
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
            fi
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

# standalone：探测实际安装布局（/usr/local/redis/etc 或兼容 /etc/redis）
if [ "${FORM}" = "standalone" ]; then
    detect_standalone_layout
fi

# sentinel：探测 03-sentinel Docker Compose 布局或裸机 /etc/redis 布局
if [ "${FORM}" = "sentinel" ]; then
    detect_sentinel_layout
fi
if [ "${FORM}" = "sentinel" ] && [ "${SEN_LAYOUT}" = "etc-redis" ]; then
    case "${ACTION}" in
        show-password|status|verify|change-password|reset-password|start|stop|restart)
            assert_root_bm
            ;;
    esac
fi

# 非部署/查看/重置动作：未显式指定 REDIS_PASS 时，自动读取对应形态保存的密码
if [ "${ACTION}" != "deploy" ] && [ "${ACTION}" != "show-password" ] && [ "${ACTION}" != "reset-password" ] && [ -z "${REDIS_PASS}" ]; then
    case "${FORM}" in
        standalone) REDIS_PASS="$(sa_saved_password)" ;;
        docker)     REDIS_PASS="$(dc_saved_password)" ;;
        sentinel)   REDIS_PASS="$(sen_saved_password)" ;;
        cluster)    REDIS_PASS="$(clu_saved_password)" ;;
    esac
fi

case "${ACTION}" in
    status|verify|backup|failover|upgrade|change-password)
        if [ -z "${REDIS_PASS}" ]; then
            error "未找到 Redis 密码：请确认已部署，或通过 REDIS_PASS 环境变量指定当前密码（忘记密码请使用 reset-password）"
        fi
        ;;
esac

case "${ACTION}" in
    deploy)   cmd_deploy ;;
    status)   cmd_status ;;
    start|stop|restart) cmd_svc ;;
    show-password)   cmd_show_password ;;
    change-password) cmd_change_password ;;
    reset-password)  cmd_reset_password ;;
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
