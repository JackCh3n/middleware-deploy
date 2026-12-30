#!/usr/bin/env bash
# =============================================================================
# Redis 裸机源码编译安装脚本（CentOS 7/8/9 + Ubuntu 20.04/22.04 双分支兼容）
# 架构：x86_64 / aarch64 均使用同一份官方源码包编译；ARM64 自动使用 MALLOC=libc 规避 jemalloc 64KB 页问题
# 官方下载页：https://redis.io/downloads/ （源码包直链见 PKG_URL）
# 流程：装依赖 → 下载源码 → 仅编译安装核心（src/Makefile，不编译随包模块）
#       → 创建运行用户 → 部署配置与 systemd 服务 → 启动并验证（redis-cli ping）
# 用法：root 用户执行  bash install-redis.sh
#       指定密码：REDIS_PASS='你的强密码' bash install-redis.sh
#       未指定 REDIS_PASS 时：全新安装自动生成 20 位随机密码并打印；重复安装/升级沿用已有密码
# 密码管理：manage.sh standalone show-password | change-password [新密码] | reset-password [新密码]
# 说明：Redis 8.10+ 源码包自带 modules（RediSearch/JSON/TimeSeries/Bloom），
#       顶层默认 make 会尝试编译模块并要求 Rust/LLVM/CMake；本方案仅需核心，
#       故直接使用 make -C src，避免在 CentOS 7/Ubuntu 20.04 上因模块依赖失败。
# =============================================================================
set -euo pipefail

# ============================ 顶部变量（按需修改） ============================
REDIS_VER="${REDIS_VER:-8.12.2}"                     # Redis 版本（下载地址随之变化；支持环境变量覆盖，manage.sh 升级用）
REDIS_PASS="${REDIS_PASS:-}"                      # Redis 密码：留空则全新安装时自动生成随机密码
REDIS_PORT="6379"                                # 监听端口
INSTALL_DIR="/usr/local/redis"                   # 安装目录
DATA_DIR="${INSTALL_DIR}/data"                   # 数据目录（RDB/AOF 落盘位置）
LOG_DIR="${INSTALL_DIR}/log"                     # 日志目录
CONF_DIR="${INSTALL_DIR}/etc"                    # 配置目录（含 redis.conf 与 redis.env）
ENV_FILE="${CONF_DIR}/redis.env"                 # 凭据文件（0600 root:root，REDIS_PASS/REDISCLI_AUTH）
SRC_ROOT="/usr/local/src"                        # 源码存放根目录
BUILD_DIR="${SRC_ROOT}/redis-${REDIS_VER}"       # 编译目录
PKG_URL="https://download.redis.io/releases/redis-${REDIS_VER}.tar.gz"
TARBALL="${SRC_ROOT}/redis-${REDIS_VER}.tar.gz"
# =============================================================================

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

# 定位脚本所在目录（用于查找同目录的 redis.conf 与 redis.service）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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

read_env_value() {  # $1=key $2=file
    grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r' || true
}

# 读取已有安装的密码：优先 redis.env，其次已部署配置中的 requirepass
read_existing_password() {
    local pw=""
    if [ -f "${ENV_FILE}" ]; then
        pw="$(read_env_value REDISCLI_AUTH "${ENV_FILE}")"
        [ -n "${pw}" ] || pw="$(read_env_value REDIS_PASS "${ENV_FILE}")"
    fi
    if [ -z "${pw}" ] && [ -f "${CONF_DIR}/redis.conf" ]; then
        pw="$(awk '/^[[:space:]]*requirepass[[:space:]]/{print $2; exit}' "${CONF_DIR}/redis.conf" 2>/dev/null | tr -d '\r' || true)"
    fi
    printf '%s' "${pw}"
}

# ---------- 0. 前置检查：必须 root 执行；配套文件必须存在 ----------
[ "$(id -u)" -eq 0 ] || error "请使用 root 用户执行本脚本"
[ -f "${SCRIPT_DIR}/redis.conf" ]   || error "未找到 ${SCRIPT_DIR}/redis.conf"
[ -f "${SCRIPT_DIR}/redis.service" ] || error "未找到 ${SCRIPT_DIR}/redis.service"

# ---------- 0.1 密码解析：显式指定 > 已有安装沿用 > 随机生成 ----------
EXISTING_PASS="$(read_existing_password)"
if [ -z "${REDIS_PASS}" ]; then
    if [ -n "${EXISTING_PASS}" ]; then
        REDIS_PASS="${EXISTING_PASS}"
        info "未指定 REDIS_PASS，沿用已有安装的密码（如需修改请使用 manage.sh change-password）"
    else
        REDIS_PASS="$(gen_random_password)"
        info "未指定 REDIS_PASS，已自动生成 20 位随机密码"
    fi
fi
validate_redis_password "${REDIS_PASS}"
[ "${REDIS_PASS}" != "ChangeMe_123" ] || warn "当前使用示例密码 ChangeMe_123，建议安装后执行 manage.sh standalone change-password 修改"

# ---------- 1. 安装编译依赖（yum / apt 双分支） ----------
if command -v yum >/dev/null 2>&1; then
    info "检测到 CentOS/RHEL 系，使用 yum 安装依赖..."
    # epel-release 非编译必需，安装失败不影响主流程
    yum install -y epel-release || info "epel-release 安装失败，已忽略（非必需依赖）"
    yum install -y gcc make wget tar
    # Redis 8.x 推荐 gcc 10+；CentOS 7 自带 gcc 4.8 过旧，redis 7.2 起即缺少 C11 特性。
    # 若系统已安装 SCL devtoolset-11 则自动启用；未安装时下方给出明确报错与安装指引。
    if [ -f /opt/rh/devtoolset-11/enable ]; then
        # shellcheck disable=SC1091
        . /opt/rh/devtoolset-11/enable
        info "已启用 SCL devtoolset-11（gcc $(gcc -dumpversion)）"
    fi
elif command -v apt-get >/dev/null 2>&1; then
    info "检测到 Ubuntu/Debian 系，使用 apt 安装依赖..."
    apt-get update
    apt-get install -y gcc make wget tar
else
    error "未识别的包管理器（既无 yum 也无 apt-get），请手工安装 gcc make wget tar 后重试"
fi

# 编译器版本检查：Redis 8.x 上游测试基线为 GCC 10+（Ubuntu 20.04 用 gcc-10、
# EL8/EL9 用 gcc-toolset-13）；GCC 4.8 等旧版本无法编译，提前给出可操作提示
GCC_MAJOR="$(gcc -dumpversion 2>/dev/null | cut -d. -f1 || echo 0)"
if [ "${GCC_MAJOR:-0}" -lt 8 ]; then
    error "当前 gcc 版本过旧（$(gcc --version 2>/dev/null | head -n1)），Redis ${REDIS_VER} 需要较新的 C 工具链。修复方式：CentOS 7 执行 yum install -y centos-release-scl && yum install -y devtoolset-11-gcc devtoolset-11-gcc-c++ devtoolset-11-make，然后 source /opt/rh/devtoolset-11/enable 后重跑本脚本；或改用 02-docker 镜像部署"
elif [ "${GCC_MAJOR}" -lt 10 ]; then
    warn "当前 gcc 主版本为 ${GCC_MAJOR}，低于 Redis 8.x 上游测试基线（GCC 10+）；如核心编译失败请升级编译器工具链（CentOS 7/EL8 建议 devtoolset-11/gcc-toolset-13，Ubuntu 20.04 建议 apt install -y gcc-10 并切换默认 gcc）"
fi

# ---------- 2. 下载源码包（已存在则跳过） ----------
mkdir -p "${SRC_ROOT}"
if [ -f "${TARBALL}" ]; then
    info "源码包已存在，跳过下载：${TARBALL}"
else
    info "下载 Redis 源码：${PKG_URL}"
    wget -O "${TARBALL}" "${PKG_URL}" || error "下载失败，请检查网络或手动下载到 ${TARBALL}；官方下载页：https://redis.io/downloads/"
fi

# ---------- 3. 解压并编译安装 ----------
info "解压源码到 ${BUILD_DIR} ..."
rm -rf "${BUILD_DIR}"
tar -zxf "${TARBALL}" -C "${SRC_ROOT}"
cd "${BUILD_DIR}"
info "开始编译核心（make -C src -j$(nproc)，不编译随包模块，可能需要数分钟）..."
# ARM64 平台（如麒麟 V10 64KB 页）使用 libc 分配器，避免 Redis 自带 jemalloc 启动失败
MAKE_MALLOC_OPT=""
case "$(uname -m)" in
    aarch64|arm64)
        MAKE_MALLOC_OPT="MALLOC=libc"
        info "检测到 ARM64 架构：源码编译使用 MALLOC=libc 规避 jemalloc 64KB 页问题"
        ;;
esac
if [ -n "${MAKE_MALLOC_OPT}" ]; then
    make -C src -j"$(nproc)" "${MAKE_MALLOC_OPT}"
else
    make -C src -j"$(nproc)"
fi
info "安装到 ${INSTALL_DIR} ..."
make -C src install PREFIX="${INSTALL_DIR}"

# ---------- 4. 创建无登录系统用户 redis（已存在则跳过） ----------
if id redis >/dev/null 2>&1; then
    info "系统用户 redis 已存在，跳过创建"
else
    info "创建系统用户 redis（无登录 shell）..."
    useradd --system --no-create-home --shell /sbin/nologin redis
fi

# ---------- 5. 创建 etc/log/data 目录并授权 ----------
info "创建目录 ${CONF_DIR}、${LOG_DIR}、${DATA_DIR} ..."
mkdir -p "${CONF_DIR}" "${LOG_DIR}" "${DATA_DIR}"
# 配置目录不允许 redis 运行用户写入（防止篡改配置/删除凭据文件）；日志与数据目录归 redis
chown root:redis "${CONF_DIR}"
chmod 0750 "${CONF_DIR}"
chown redis:redis "${LOG_DIR}" "${DATA_DIR}"

# ---------- 6. 部署配置文件与凭据文件 ----------
info "部署 redis.conf 到 ${CONF_DIR} ..."
cp "${SCRIPT_DIR}/redis.conf" "${CONF_DIR}/redis.conf"
sed -i "s|^requirepass .*|requirepass ${REDIS_PASS}|" "${CONF_DIR}/redis.conf"
grep -Fqx "requirepass ${REDIS_PASS}" "${CONF_DIR}/redis.conf" \
    || error "写入 requirepass 失败，请检查 ${CONF_DIR}/redis.conf"
chown root:redis "${CONF_DIR}/redis.conf"
chmod 0640 "${CONF_DIR}/redis.conf"

info "写入凭据文件 ${ENV_FILE}（0600 root:root）..."
ENV_TMP="${ENV_FILE}.tmp.$$"
(
    umask 077
    {
        echo "# Redis 运行凭据（root 0600；供 manage.sh 读取/维护，勿泄露）"
        printf 'REDIS_PASS=%s\n' "${REDIS_PASS}"
        printf 'REDISCLI_AUTH=%s\n' "${REDIS_PASS}"
    } > "${ENV_TMP}"
)
chown root:root "${ENV_TMP}"
chmod 0600 "${ENV_TMP}"
mv -f "${ENV_TMP}" "${ENV_FILE}"

# ---------- 7. 部署 systemd 服务（单元内不写死密码，停止由 SIGTERM 优雅处理） ----------
info "部署 redis.service 到 /etc/systemd/system/ ..."
install -m 0644 "${SCRIPT_DIR}/redis.service" /etc/systemd/system/redis.service

# ---------- 8. 启动服务（enable + restart 兼容 CentOS 7 systemd 219；重复安装/升级时重启加载新配置与二进制） ----------
info "启动 redis 服务并设置开机自启..."
systemctl daemon-reload
systemctl enable redis
systemctl restart redis || error "启动 redis 服务失败，请排查 journalctl -u redis"

# ---------- 9. 验证（最多等待 10 秒） ----------
info "等待服务就绪并验证（redis-cli ping）..."
PING_OK=0
for i in $(seq 1 10); do
    PING_OUT="$("${INSTALL_DIR}/bin/redis-cli" -a "${REDIS_PASS}" -p "${REDIS_PORT}" --no-auth-warning ping 2>/dev/null || true)"
    if [ "${PING_OUT}" = "PONG" ]; then
        PING_OK=1
        break
    fi
    sleep 1
done

if [ "${PING_OK}" -eq 1 ]; then
    echo "=============================================================="
    info "安装成功！redis-cli -a \$REDIS_PASS ping 返回 PONG"
    info "安装目录：${INSTALL_DIR}（bin/etc/log/data）"
    info "数据目录：${DATA_DIR}；日志文件：${LOG_DIR}/redis.log"
    info "访问密码：${REDIS_PASS}"
    info "密码文件：${ENV_FILE}（root 0600）"
    info "常用命令：systemctl status redis | systemctl restart redis | journalctl -u redis -f"
    info "连接命令：${INSTALL_DIR}/bin/redis-cli -a '<密码>' -p ${REDIS_PORT}"
    info "密码管理：bash ${SCRIPT_DIR}/../manage.sh standalone show-password"
    info "          bash ${SCRIPT_DIR}/../manage.sh standalone change-password [新密码]"
    info "          bash ${SCRIPT_DIR}/../manage.sh standalone reset-password [新密码]"
    echo "=============================================================="
else
    error "验证失败：redis-cli ping 未返回 PONG，请排查 journalctl -u redis 与 ${LOG_DIR}/redis.log"
fi
