#!/usr/bin/env bash
# =============================================================================
# Nginx 源码编译安装脚本
# 适用系统: CentOS 7/8/9 与 Ubuntu 20.04/22.04 双分支兼容
# 功能: 安装 nginx-1.30.9 到 /usr/local/nginx，并安装生产配置 nginx.conf
#       与 systemd 服务 nginx.service（与本脚本同目录），最后启动并验证
# 使用方法: 以 root 身份执行  ./install-nginx.sh
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数（按需调整） -----------------------
NGINX_VER="1.30.9"                 # Nginx 版本号（stable 分支）
INSTALL_DIR="/usr/local/nginx"     # 安装目录（修改时需同步修改 nginx.service 路径）
SRC_DIR="/usr/local/src"           # 源码包下载与编译目录
NGINX_USER="www"                   # Nginx 运行用户（无登录权限）
NGINX_GROUP="www"                  # Nginx 运行用户组
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARBALL="nginx-${NGINX_VER}.tar.gz"
DOWNLOAD_URL="http://nginx.org/download/${TARBALL}"

# 进度/出错输出工具函数
info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

# 1. 前置检查：root 权限、同目录依赖文件
[ "$(id -u)" -eq 0 ] || error "本脚本必须以 root 用户执行"
[ -f "${SCRIPT_DIR}/nginx.conf" ]    || error "缺少同目录文件 ${SCRIPT_DIR}/nginx.conf"
[ -f "${SCRIPT_DIR}/nginx.service" ] || error "缺少同目录文件 ${SCRIPT_DIR}/nginx.service"

# 2. 识别包管理器（双分支: dnf/yum 为 CentOS 系，apt-get 为 Ubuntu 系）
PKG=""
if command -v dnf >/dev/null 2>&1; then
    PKG="dnf"
elif command -v yum >/dev/null 2>&1; then
    PKG="yum"
elif command -v apt-get >/dev/null 2>&1; then
    PKG="apt"
else
    error "未识别到 dnf/yum/apt-get，仅支持 CentOS 7/8/9 与 Ubuntu 20.04/22.04"
fi

# 3. 安装编译依赖（双分支）
if [ "${PKG}" = "apt" ]; then
    info "Ubuntu 分支: 安装编译依赖 build-essential libpcre3-dev zlib1g-dev libssl-dev wget"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || error "apt-get update 失败，请检查软件源配置"
    apt-get install -y build-essential libpcre3-dev zlib1g-dev libssl-dev wget \
        || error "Ubuntu 分支依赖安装失败"
else
    info "CentOS 分支(${PKG}): 安装编译依赖 gcc gcc-c++ make wget pcre-devel zlib-devel openssl-devel"
    ${PKG} install -y gcc gcc-c++ make wget pcre-devel zlib-devel openssl-devel \
        || error "CentOS 分支依赖安装失败"
fi

# 4. 创建 www 运行用户（系统用户、无登录 Shell）
if id "${NGINX_USER}" >/dev/null 2>&1; then
    info "用户 ${NGINX_USER} 已存在，跳过创建"
else
    NOLOGIN_SHELL="$(command -v nologin || true)"
    [ -n "${NOLOGIN_SHELL}" ] || NOLOGIN_SHELL="/sbin/nologin"
    useradd -r -M -s "${NOLOGIN_SHELL}" "${NGINX_USER}"
    info "已创建运行用户 ${NGINX_USER}（登录 Shell: ${NOLOGIN_SHELL}）"
fi

# 5. 下载源码包（已存在则复用）
mkdir -p "${SRC_DIR}"
cd "${SRC_DIR}"
if [ -f "${TARBALL}" ]; then
    info "源码包已存在，跳过下载: ${SRC_DIR}/${TARBALL}"
else
    info "下载源码包: ${DOWNLOAD_URL}"
    wget -q "${DOWNLOAD_URL}" || error "源码包下载失败，请检查网络或 NGINX_VER；官方下载页：https://nginx.org/en/download.html"
fi
[ -f "${TARBALL}" ] || error "源码包不存在: ${SRC_DIR}/${TARBALL}"

# 6. 解压并编译安装
info "解压源码包 ..."
rm -rf "nginx-${NGINX_VER}"
tar -zxf "${TARBALL}"
cd "nginx-${NGINX_VER}"

# 编译模块参数集中为一个变量：manage.sh single upgrade 热升级时会读取本行，
# 复用同一组 --with 参数编译新版本，保证升级前后模块一致（修改模块只需改这一处）
CONFIGURE_MODULES="--with-http_ssl_module --with-http_v2_module --with-http_realip_module --with-http_stub_status_module --with-http_gzip_static_module --with-threads --with-stream --with-pcre-jit"

info "configure（启用 ssl/v2/realip/stub_status/gzip_static/threads/stream/pcre-jit）..."
# shellcheck disable=SC2086  # CONFIGURE_MODULES 需按空格分词展开为多个参数
./configure \
    --prefix="${INSTALL_DIR}" \
    --user="${NGINX_USER}" \
    --group="${NGINX_GROUP}" \
    ${CONFIGURE_MODULES} \
    || error "configure 失败，请检查编译依赖是否安装完整（pcre/zlib/openssl/gcc）"

info "编译中: make -j$(nproc) ..."
make -j"$(nproc)" || error "编译失败，请将完整报错日志与系统版本一起反馈"

# 若旧实例正在运行，先停止，避免 make install 覆盖二进制时报"text file busy"
if systemctl is-active nginx >/dev/null 2>&1; then
    info "检测到 nginx 正在运行，先停止旧实例再安装"
    systemctl stop nginx
fi

info "安装到 ${INSTALL_DIR} ..."
make install || error "make install 失败"

# 7. 创建 conf.d 与 logs 目录
mkdir -p "${INSTALL_DIR}/conf/conf.d" "${INSTALL_DIR}/logs"
info "已创建目录: ${INSTALL_DIR}/conf/conf.d 与 ${INSTALL_DIR}/logs"

# 8. 安装生产配置与 systemd 服务
info "安装主配置: ${SCRIPT_DIR}/nginx.conf -> ${INSTALL_DIR}/conf/nginx.conf"
cp -f "${SCRIPT_DIR}/nginx.conf" "${INSTALL_DIR}/conf/nginx.conf"

info "安装服务单元: ${SCRIPT_DIR}/nginx.service -> /etc/systemd/system/nginx.service"
cp -f "${SCRIPT_DIR}/nginx.service" /etc/systemd/system/nginx.service
systemctl daemon-reload

# 9. 防火墙放行 80/443（仅 firewalld 处于运行状态时执行；Ubuntu/安全组环境自行处理）
if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
    firewall-cmd --permanent --add-service=http --add-service=https >/dev/null
    firewall-cmd --reload >/dev/null
    info "firewalld 已放行 80/443 端口"
fi

# 10. 启动并设置开机自启
info "启动 nginx 并设置开机自启 ..."
systemctl enable --now nginx

# 11. 验证: curl -I http://127.0.0.1/（无 curl 时降级用 wget 探测）
sleep 1
info "验证服务: curl -I http://127.0.0.1/"
HTTP_CODE="000"
if command -v curl >/dev/null 2>&1; then
    HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/)"
elif wget -q --spider http://127.0.0.1/; then
    HTTP_CODE="200"
fi
if [ "${HTTP_CODE}" = "200" ]; then
    info "Nginx ${NGINX_VER} 安装并启动成功（HTTP ${HTTP_CODE}）"
    info "状态监控页: curl http://127.0.0.1/nginx_status"
    info "常用命令: systemctl status nginx | ${INSTALL_DIR}/sbin/nginx -t | systemctl reload nginx"
else
    error "验证失败（HTTP_CODE=${HTTP_CODE}），请执行 ${INSTALL_DIR}/sbin/nginx -t 与 journalctl -u nginx -e 排查"
fi
