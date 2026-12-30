#!/usr/bin/env bash
# =============================================================================
# Redis 单容器部署脚本（02-docker，Compose V2）
# 用法：
#   bash deploy.sh                              # 自动生成 20 位随机密码并部署
#   REDIS_PASS='你的强密码' bash deploy.sh       # 指定密码部署
#   ../manage.sh docker deploy                  # 统一入口（等价，可带 REDIS_PASS）
# 密码管理：../manage.sh docker show-password | change-password | reset-password
# 说明：
#   - 密码写入 02-docker/.env（0600，已被 .gitignore 忽略），compose 通过
#     --requirepass ${REDIS_PASS} 注入 Redis，不修改受版本控制的 conf/redis.conf
#   - 重复执行未指定 REDIS_PASS 时沿用已有 .env 密码；显式指定则覆盖
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ENV_FILE="${SCRIPT_DIR}/.env"
CONF_FILE="${SCRIPT_DIR}/conf/redis.conf"
REDIS_PASS="${REDIS_PASS:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-90}"

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*" >&2; exit 1; }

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
    [ "${#pw}" -ge 8 ] || error "REDIS_PASS 长度至少 8 位，请使用强口令"
    printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,/?-]+$' \
        || error "REDIS_PASS 仅支持字母/数字/._@%+=:,/?-（避免空格、|、&、#、引号等特殊字符）"
}

read_env_value() {  # $1=key
    [ -f "${ENV_FILE}" ] || return 0
    grep -E "^$1=" "${ENV_FILE}" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

write_env_file() {  # $1=password
    local tmp="${ENV_FILE}.tmp.$$"
    (
        umask 077
        {
            echo "# Redis 单容器访问密码（deploy.sh / manage.sh 维护，0600，切勿提交仓库）"
            printf 'REDIS_PASS=%s\n' "$1"
        } > "${tmp}"
    )
    chmod 0600 "${tmp}"
    mv -f "${tmp}" "${ENV_FILE}"
}

command -v docker >/dev/null 2>&1 || error "未安装 docker，请先安装 Docker 与 Compose V2 插件"
docker compose version >/dev/null 2>&1 || error "未检测到 docker compose V2 插件"
[ -f "${CONF_FILE}" ] || error "未找到 ${CONF_FILE}"

# ---------- 1. 解析密码：显式指定 > 已有 .env 沿用 > 随机生成 ----------
EXISTING_PASS="$(read_env_value REDIS_PASS)"
if [ -z "${REDIS_PASS}" ]; then
    if [ -n "${EXISTING_PASS}" ]; then
        REDIS_PASS="${EXISTING_PASS}"
        info "未指定 REDIS_PASS，沿用 ${ENV_FILE} 中的密码"
    else
        REDIS_PASS="$(gen_random_password)"
        info "未指定 REDIS_PASS，已自动生成 20 位随机密码"
    fi
fi
validate_redis_password "${REDIS_PASS}"
[ "${REDIS_PASS}" != "ChangeMe_123" ] || warn "当前使用示例密码 ChangeMe_123，建议部署后执行 ../manage.sh docker change-password 修改"

# ---------- 2. 写入 .env 并启动容器 ----------
info "写入 ${ENV_FILE}（0600）..."
write_env_file "${REDIS_PASS}"

info "启动 Redis 单容器（docker compose up -d --force-recreate）..."
docker compose up -d --force-recreate

info "等待容器 redis-standalone 变为 healthy（最多 ${WAIT_TIMEOUT} 秒）..."
HEALTH_OK=0
for i in $(seq 1 "${WAIT_TIMEOUT}"); do
    st="$(docker inspect -f '{{.State.Health.Status}}' redis-standalone 2>/dev/null || true)"
    if [ "${st}" = "healthy" ]; then
        HEALTH_OK=1
        break
    fi
    sleep 1
done
if [ "${HEALTH_OK}" -ne 1 ]; then
    echo "[ERROR] 容器未在 ${WAIT_TIMEOUT} 秒内变为 healthy，最近日志：" >&2
    docker logs --tail 60 redis-standalone 2>&1 || true
    exit 1
fi

PONG="$(docker exec redis-standalone redis-cli -a "${REDIS_PASS}" --no-auth-warning ping 2>/dev/null | tr -d '\r' || true)"
[ "${PONG}" = "PONG" ] || error "部署后 redis-cli ping 未返回 PONG，请排查 docker logs redis-standalone"

echo "=============================================================="
info "Redis 单容器部署完成（redis-standalone healthy，ping PONG）"
info "访问地址：<宿主机IP>:6379"
info "访问密码：${REDIS_PASS}"
info "密码文件：${ENV_FILE}（0600）"
info "密码管理：../manage.sh docker show-password"
info "          ../manage.sh docker change-password [新密码]"
info "          ../manage.sh docker reset-password [新密码]"
echo "=============================================================="
