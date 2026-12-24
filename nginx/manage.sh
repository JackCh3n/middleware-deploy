#!/usr/bin/env bash
# =============================================================================
# Nginx 一键运维入口: ./manage.sh <形态> <动作> [参数] [-y]
# 形态: single = 单机源码编译(01-standalone) | docker = 容器(02-docker)
#       ha = Keepalived 双机主备 VIP(03-ha-keepalived)
# 核心能力:
#   - single upgrade <版本>          源码二进制热升级(USR2/WINCH/QUIT，连接不中断)
#   - ha switch to-backup|to-master  VIP 主动切换(让出 / 抢回)
#   - ha upgrade <版本> master|backup 双机滚动升级向导(先 BACKUP 后 MASTER)
# 约定:
#   - 破坏性动作(switch/upgrade)默认要求输入 yes，全局参数 -y 跳过确认
#   - 动作开始输出 [INFO] ==> ...，成功完成输出 [OK] ...
#   - 脚本与 01-standalone / 02-docker / 03-ha-keepalived 三个子目录保持同级
# =============================================================================
set -euo pipefail

# ------------------------------ 固定路径(与子方案保持一致) --------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STANDALONE_DIR="${SCRIPT_DIR}/01-standalone"
DOCKER_DIR="${SCRIPT_DIR}/02-docker"
HA_DIR="${SCRIPT_DIR}/03-ha-keepalived"

NGINX_PREFIX="/usr/local/nginx"                 # 与 install-nginx.sh 的 INSTALL_DIR 一致
NGINX_BIN="${NGINX_PREFIX}/sbin/nginx"
NGINX_PID="${NGINX_PREFIX}/logs/nginx.pid"      # 与 nginx.conf 的 pid 指令一致
SRC_DIR="/usr/local/src"                        # 与 install-nginx.sh 的 SRC_DIR 一致
KEEPALIVED_CONF="/etc/keepalived/keepalived.conf"
DEFAULT_VIP="192.168.10.100"                    # 仅作提示展示，实际 VIP 从配置读取
# ------------------------------------------------------------------------------

ASSUME_YES=0
FORM=""
ACTION=""

# ------------------------------ 输出工具函数 ----------------------------------
info() { echo "[INFO] $*"; }
step() { echo "[INFO] ==> $*"; }                # 动作/子步骤开始
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*"; }
die()  { echo "[ERROR] $*"; exit 1; }

usage() {
    cat <<'EOF'
==============================================================================
 Nginx 一键运维 manage.sh 用法矩阵
 用法: ./manage.sh <形态> <动作> [参数] [-y]
 形态: single=单机源码编译(01)  docker=容器(02)  ha=双机主备VIP(03)
 全局: -y 跳过交互确认(switch/upgrade 破坏性动作默认需输入 yes)
==============================================================================
 [single 单机源码编译]
   ./manage.sh single deploy                        安装(root，转调 01-standalone/install-nginx.sh)
   ./manage.sh single status                        版本/服务状态/worker数/HTTP响应/stub_status
   ./manage.sh single start|stop|restart|reload     systemd 服务控制
   ./manage.sh single upgrade <版本> [-y]           源码热升级(USR2/WINCH/QUIT 不中断连接) 如: 1.31.11
   ./manage.sh single verify                        加强校验(nginx -t + HTTP 200 + 响应头)
 [docker 容器]
   ./manage.sh docker deploy                        启动(02-docker docker compose up -d)
   ./manage.sh docker status                        compose ps + 容器版本 + HTTP 响应
   ./manage.sh docker start|stop|restart|reload     容器生命周期(reload=容器内 nginx -s reload)
   ./manage.sh docker upgrade <镜像tag> [-y]        换镜像滚动重建 如: 1.31.11-alpine
   ./manage.sh docker verify                        healthy + HTTP 200 断言
 [ha 双机主备 VIP]
   ./manage.sh ha deploy master|backup [VIP] [网卡]  部署(转调 03-ha-keepalived/install-ha.sh)
   ./manage.sh ha status                            服务状态 + 本机角色(MASTER/BACKUP) + 是否持有VIP
   ./manage.sh ha start|stop|restart                systemd 控制(stop 先 keepalived 后 nginx)
   ./manage.sh ha reload                            仅热重载 nginx 配置(keepalived 不动，VIP 不受影响)
   ./manage.sh ha switch to-backup [-y]             主动让出 VIP(stop keepalived，VIP 漂到对端)
   ./manage.sh ha switch to-master [-y]             抢回 VIP(start keepalived，抢占模式自动切回)
   ./manage.sh ha upgrade <版本|tag> master|backup [-y]  双机滚动升级向导(先 backup 后 master)
   ./manage.sh ha verify                            服务/VIP/HTTP 断言 + check-nginx.sh 自愈测试建议
 典型示例:
   ./manage.sh single upgrade 1.31.11 -y             # 1.30.9 -> 1.31.11 热升级
   ./manage.sh ha switch to-backup                  # 计划内维护，VIP 切到对端
   ./manage.sh ha upgrade 1.31.11 backup             # 滚动升级第 1 步(BACKUP 机，业务无感)
   ./manage.sh ha upgrade 1.31.11 master             # 滚动升级第 2 步(MASTER 机，VIP 往返)
==============================================================================
EOF
}

# ------------------------------ 通用工具函数 ----------------------------------
require_root() {
    # 校验 root 权限(动作涉及 systemd/安装/VRRP 操作时使用)
    [ "$(id -u)" -eq 0 ] || die "本动作需要 root 权限(当前用户 $(id -un))，请用 root 或 sudo 执行"
}

require_cmd() {
    # 校验外部命令存在
    command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1，请先安装后再执行本动作"
}

confirm_danger() {
    # 破坏性动作确认: -y 跳过，否则必须输入 yes
    local prompt="$1"
    if [ "${ASSUME_YES}" -eq 1 ]; then
        info "已指定 -y 跳过确认: ${prompt}"
        return 0
    fi
    local answer=""
    read -r -p "[确认] ${prompt} —— 输入 yes 继续: " answer || true
    if [ "${answer}" != "yes" ]; then
        die "未输入 yes，已取消(加 -y 可跳过确认)"
    fi
}

dc() {
    # 统一 compose 调用: 优先 docker compose 插件，回退 docker-compose
    if docker compose version >/dev/null 2>&1; then
        docker compose "$@"
    else
        command -v docker-compose >/dev/null 2>&1 || die "未找到 docker compose(插件与 docker-compose 均不存在)"
        docker-compose "$@"
    fi
}

http_code() {
    # 返回 URL 的 HTTP 状态码，失败返回 000
    curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" 2>/dev/null || echo 000
}

http_first_line() {
    # 返回 HEAD 响应首行，如 "HTTP/1.1 200 OK"
    curl -sI --max-time 3 "$1" 2>/dev/null | head -n1 || true
}

# ------------------------------ HA 辅助函数 -----------------------------------
ha_conf_state() {
    # 从 keepalived.conf 提取本机配置角色(MASTER/BACKUP)
    [ -f "${KEEPALIVED_CONF}" ] || return 0
    awk '/^[[:space:]]*state[[:space:]]+/{print $2; exit}' "${KEEPALIVED_CONF}"
}

ha_conf_vip() {
    # 从 keepalived.conf 的 virtual_ipaddress 块提取第一个 IP(去掉 /掩码)
    [ -f "${KEEPALIVED_CONF}" ] || return 0
    local v
    v="$(awk '/virtual_ipaddress[[:space:]]*\{/{f=1;next} f && /\}/ {f=0; next} f && NF {print $1; exit}' "${KEEPALIVED_CONF}")"
    echo "${v%%/*}"
}

ip_holds_vip() {
    # 判断本机任意网卡当前是否持有指定 VIP
    local vip="$1"
    [ -n "${vip}" ] || return 1
    ip -4 addr show 2>/dev/null | awk '{print $2}' | cut -d/ -f1 | grep -qx -- "${vip}"
}

ha_nginx_type() {
    # 识别 HA 节点上 nginx 的安装方式: source(源码) / distro(发行版包) / docker / none
    if [ -x "${NGINX_BIN}" ]; then
        echo source
    elif command -v nginx >/dev/null 2>&1 && [ -f /etc/nginx/conf.d/nginx-lb.conf ]; then
        echo distro
    elif command -v docker >/dev/null 2>&1 && docker inspect nginx-web >/dev/null 2>&1; then
        echo docker
    elif command -v nginx >/dev/null 2>&1; then
        echo distro
    else
        echo none
    fi
}

# =============================================================================
# single 形态
# =============================================================================
single_status() {
    step "查看 single(源码编译)形态状态"
    if [ -x "${NGINX_BIN}" ]; then
        info "nginx 版本    : $("${NGINX_BIN}" -v 2>&1)"
    else
        warn "未找到二进制 ${NGINX_BIN}(尚未执行 ./manage.sh single deploy ?)"
    fi
    local svc="unknown"
    svc="$(systemctl is-active nginx 2>/dev/null || true)"
    info "服务状态      : systemctl is-active nginx = ${svc}"
    if [ -f "${NGINX_PID}" ] && kill -0 "$(cat "${NGINX_PID}")" 2>/dev/null; then
        local master workers
        master="$(cat "${NGINX_PID}")"
        workers="$(pgrep -c -P "${master}" 2>/dev/null || echo 0)"
        info "进程          : master pid=${master}，worker 数=${workers}(worker_processes auto = CPU 逻辑核数)"
    else
        warn "PID 文件 ${NGINX_PID} 不存在或 master 进程未运行"
    fi
    local first=""
    first="$(http_first_line http://127.0.0.1/)"
    if [ -n "${first}" ]; then
        info "HTTP 探测     : ${first}"
    else
        warn "curl -sI http://127.0.0.1/ 无响应(服务未启动或防火墙拦截)"
    fi
    local stub=""
    stub="$(curl -s --max-time 3 http://127.0.0.1/nginx_status 2>/dev/null | head -n1 || true)"
    if [ -n "${stub}" ]; then
        info "stub_status   : ${stub}"
    else
        warn "stub_status(/nginx_status) 无数据(配置见 01-standalone/nginx.conf)"
    fi
    ok "single status 输出完毕(以上各项独立检查，WARN 项需人工确认)"
}

single_lifecycle() {
    # start|stop|restart|reload -> systemctl
    local act="$1"
    require_root
    step "systemctl ${act} nginx"
    systemctl "${act}" nginx
    ok "single ${act} 完成"
}

upgrade_fail() {
    # 热升级任一步失败: 打印当前状态与回滚指引后退出(运行中进程通常不受影响)
    local msg="$1"
    echo "[ERROR] ${msg}"
    cat <<EOF
[INFO] 现场检查命令:
  ps -ef | grep [n]ginx                              # 新旧 master/worker 是否并存
  ${NGINX_BIN} -v 2>&1                               # 磁盘二进制版本
  cat ${NGINX_PID} ${NGINX_PID}.oldbin 2>/dev/null   # 新/旧 master pid
  ${NGINX_BIN} -t && tail -50 ${NGINX_PREFIX}/logs/error.log
[INFO] 回滚指引(旧二进制备份: ${NGINX_PREFIX}/sbin/nginx.old 与 nginx.bak.<时间戳>):
  1) cp -a ${NGINX_PREFIX}/sbin/nginx.old ${NGINX_PREFIX}/sbin/nginx
  2) 若新旧 master 并存: 对旧 master 再走一遍 kill -USR2 / -QUIT 热切换流程
  3) 应急回退(会短暂断连): systemctl restart nginx
EOF
    exit 1
}

source_hot_upgrade() {
    # 源码热升级核心流程: $1=目标版本(调用方已完成 root 校验与确认)
    local target="$1"
    require_cmd wget; require_cmd gcc; require_cmd make; require_cmd curl
    [ -x "${NGINX_BIN}" ] || die "未找到 ${NGINX_BIN}: single upgrade 仅适用于 01-standalone 源码编译版"
    [ -f "${NGINX_PID}" ] || upgrade_fail "PID 文件 ${NGINX_PID} 不存在(nginx 未运行)，热升级要求服务在线"

    local old_ver old_pid
    old_ver="$("${NGINX_BIN}" -v 2>&1 | awk -F/ '/^nginx version/{print $NF}')"
    old_pid="$(cat "${NGINX_PID}")"
    kill -0 "${old_pid}" 2>/dev/null || upgrade_fail "PID ${old_pid} 对应进程不存在(nginx 异常)"
    if [ "${target}" = "${old_ver}" ]; then
        die "目标版本 ${target} 与当前版本相同，无需升级"
    fi
    info "当前版本 ${old_ver} -> 目标版本 ${target}(旧 master pid=${old_pid})"

    # ---- 1. configure 参数复用: 优先读取 install-nginx.sh 的 CONFIGURE_MODULES，兜底用 nginx -V 原始参数
    # 注意: 提取正则允许变量行带行尾注释(install-nginx.sh 顶部参数行均为此风格)
    local modules="" run_user="" run_group="" full_args=""
    modules="$(sed -n 's/^CONFIGURE_MODULES="\([^"]*\)".*$/\1/p' "${STANDALONE_DIR}/install-nginx.sh" 2>/dev/null | head -n1 || true)"
    run_user="$(sed -n 's/^NGINX_USER="\([^"]*\)".*$/\1/p' "${STANDALONE_DIR}/install-nginx.sh" 2>/dev/null | head -n1 || true)"
    run_group="$(sed -n 's/^NGINX_GROUP="\([^"]*\)".*$/\1/p' "${STANDALONE_DIR}/install-nginx.sh" 2>/dev/null | head -n1 || true)"
    : "${run_user:=www}"
    : "${run_group:=www}"
    if [ -n "${modules}" ]; then
        info "复用 01-standalone/install-nginx.sh 编译参数: --prefix=${NGINX_PREFIX} --user=${run_user} --group=${run_group} ${modules}"
    else
        full_args="$("${NGINX_BIN}" -V 2>&1 | sed -n 's/^configure arguments: //p')"
        [ -n "${full_args}" ] || upgrade_fail "无法获取 configure 参数(install-nginx.sh 缺 CONFIGURE_MODULES 且 nginx -V 无输出)"
        info "install-nginx.sh 未提取到 CONFIGURE_MODULES，改用 nginx -V 的原始 configure 参数(与当前二进制完全一致)"
    fi

    # ---- 2. 下载并解压源码包
    local tarball="nginx-${target}.tar.gz"
    mkdir -p "${SRC_DIR}"
    step "下载源码包 http://nginx.org/download/${tarball} -> ${SRC_DIR}"
    if [ ! -f "${SRC_DIR}/${tarball}" ]; then
        wget -q -O "${SRC_DIR}/${tarball}" "http://nginx.org/download/${tarball}" \
            || upgrade_fail "源码包下载失败(检查网络与版本号 ${target} 是否存在)"
    else
        info "源码包已存在，复用: ${SRC_DIR}/${tarball}"
    fi
    step "解压并编译 nginx-${target}(仅 make，暂不 make install)"
    cd "${SRC_DIR}"
    rm -rf "nginx-${target}"
    tar -zxf "${tarball}" || upgrade_fail "解压失败(文件可能损坏，可 rm -f ${SRC_DIR}/${tarball} 后重试)"
    cd "nginx-${target}"
    if [ -n "${full_args}" ]; then
        # shellcheck disable=SC2086  # full_args 需按空格分词展开为多个 configure 参数
        ./configure ${full_args} || upgrade_fail "configure 失败(检查编译依赖 gcc/pcre/zlib/openssl)"
    else
        # shellcheck disable=SC2086  # modules 需按空格分词展开为多个 --with 参数
        ./configure --prefix="${NGINX_PREFIX}" --user="${run_user}" --group="${run_group}" ${modules} \
            || upgrade_fail "configure 失败(检查编译依赖 gcc/pcre/zlib/openssl)"
    fi
    make -j"$(nproc)" || upgrade_fail "make 编译失败(编译现场保留在 ${SRC_DIR}/nginx-${target})"

    # ---- 3. 备份旧二进制 -> make install(旧二进制自动改名为 nginx.old)
    local ts backup
    ts="$(date +%Y%m%d%H%M%S)"
    backup="${NGINX_PREFIX}/sbin/nginx.bak.${ts}"
    step "备份旧二进制: ${NGINX_BIN} -> ${backup}"
    cp -a "${NGINX_BIN}" "${backup}" || upgrade_fail "备份旧二进制失败"
    step "make install(安装新二进制，旧二进制自动改名为 nginx.old)"
    make install || upgrade_fail "make install 失败(新二进制未就位，运行中的旧进程不受影响)"
    if [ ! -f "${NGINX_PREFIX}/sbin/nginx.old" ]; then
        warn "未发现 nginx.old(可能此前为首次安装)，回滚请使用 ${backup}"
    fi
    "${NGINX_BIN}" -t || upgrade_fail "新二进制 nginx -t 校验失败(磁盘二进制已更换，运行中进程仍为旧版，可按回滚指引处理)"
    local new_bin_ver
    new_bin_ver="$("${NGINX_BIN}" -v 2>&1 | awk -F/ '/^nginx version/{print $NF}')"
    if [ "${new_bin_ver}" != "${target}" ]; then
        upgrade_fail "磁盘二进制版本 ${new_bin_ver} != 目标 ${target}"
    fi

    # ---- 4. USR2: 旧 master 以新二进制拉起新 master(nginx.pid -> nginx.pid.oldbin，新 nginx.pid 就位)
    step "kill -USR2 ${old_pid}(旧 master 拉起新 master，业务连接不中断)"
    kill -USR2 "${old_pid}" || upgrade_fail "发送 USR2 失败"
    sleep 2
    local new_pid=""
    new_pid="$(cat "${NGINX_PID}" 2>/dev/null || true)"
    if [ -z "${new_pid}" ] || [ "${new_pid}" = "${old_pid}" ] || ! kill -0 "${new_pid}" 2>/dev/null; then
        upgrade_fail "USR2 后未检测到新 master 进程(nginx.pid=${new_pid:-空})"
    fi
    ok "新 master 已启动: pid=${new_pid}(旧 master 保留在 ${NGINX_PID}.oldbin，pid=${old_pid})"

    # ---- 5. WINCH 平滑收缩旧 worker -> QUIT 优雅退出旧 master
    step "kill -WINCH ${old_pid}(平滑关闭旧 worker，存量请求处理完再退出)"
    kill -WINCH "${old_pid}" || upgrade_fail "发送 WINCH 失败(旧 worker 未收缩，可重发)"
    sleep 1
    step "kill -QUIT ${old_pid}(优雅退出旧 master)"
    kill -QUIT "${old_pid}" || upgrade_fail "发送 QUIT 失败"
    sleep 2
    if kill -0 "${old_pid}" 2>/dev/null; then
        warn "旧 master(pid=${old_pid}) 仍在退出中(可能存在未结束的长连接)，稍后自动退出，可 ps -ef | grep nginx 复查"
    else
        ok "旧 master(pid=${old_pid}) 已退出，进程热切换完成"
    fi

    # ---- 6. 升级后验证
    info "新二进制版本: $("${NGINX_BIN}" -v 2>&1)"
    local first=""
    first="$(http_first_line http://127.0.0.1/)"
    if ! echo "${first}" | grep -q "200"; then
        upgrade_fail "升级后 curl 127.0.0.1 响应异常: ${first:-无响应}"
    fi
    info "HTTP 探测: ${first}"
    info "注: systemd 记录的主 PID 仍为升级前旧值(nginx 原生热升级不通知 systemd)，属正常现象；如需对齐可在业务低峰 systemctl restart nginx"
    ok "single 热升级完成: ${old_ver} -> ${target}，全程业务连接不中断"
    info "回滚方法: cp -a ${NGINX_PREFIX}/sbin/nginx.old ${NGINX_BIN} 后执行 ./manage.sh single upgrade ${old_ver} -y(反向再走一遍 USR2 流程)；应急(会断连): systemctl restart nginx"
}

single_upgrade() {
    # 入口包装: 参数校验 + root + 确认，转调热升级核心流程
    local target="$1"
    if ! [[ "${target}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die "版本号格式应为 x.y.z(如 1.31.11)，收到: ${target}"
    fi
    require_root
    step "single upgrade: 准备热升级到 nginx-${target}(USR2/WINCH/QUIT 流程)"
    confirm_danger "确认将本机源码编译版 nginx 在线热升级到 ${target}(不中断现有连接)"
    source_hot_upgrade "${target}"
}

single_verify() {
    step "single 形态加强校验(nginx -t / 服务 / HTTP 200 / 响应头)"
    [ -x "${NGINX_BIN}" ] || die "未找到 ${NGINX_BIN}，请先 ./manage.sh single deploy"
    "${NGINX_BIN}" -t || die "nginx -t 配置校验失败"
    ok "nginx -t 配置语法通过"
    local svc=""
    svc="$(systemctl is-active nginx 2>/dev/null || true)"
    if [ "${svc}" != "active" ]; then
        die "systemctl is-active nginx = ${svc}(期望 active)"
    fi
    ok "nginx 服务 active"
    local code=""
    code="$(http_code http://127.0.0.1/)"
    if [ "${code}" != "200" ]; then
        die "curl http://127.0.0.1/ -> HTTP ${code}(期望 200)"
    fi
    ok "HTTP 探测 200: $(http_first_line http://127.0.0.1/)"
    local hdr=""
    hdr="$(curl -sI --max-time 3 http://127.0.0.1/ 2>/dev/null | awk -F': ' 'tolower($1)=="server"{sub(/\r$/,"");print}' || true)"
    if [ -n "${hdr}" ]; then
        ok "响应头断言: ${hdr}"
    else
        warn "未取到 Server 响应头(可能已被配置移除，人工确认)"
    fi
    ok "single verify 全部通过"
}

run_single() {
    case "${ACTION}" in
        deploy)
            require_root
            [ -f "${STANDALONE_DIR}/install-nginx.sh" ] || die "缺少 ${STANDALONE_DIR}/install-nginx.sh"
            step "single deploy: 执行 01-standalone/install-nginx.sh(源码编译安装)"
            bash "${STANDALONE_DIR}/install-nginx.sh"
            ok "single deploy 完成(安装脚本自带启动与自验证)"
            ;;
        status)   single_status ;;
        start|stop|restart|reload) single_lifecycle "${ACTION}" ;;
        upgrade)
            if [ "$#" -lt 1 ]; then
                die "用法: ./manage.sh single upgrade <目标版本> [-y]   例: ./manage.sh single upgrade 1.31.11"
            fi
            single_upgrade "$1"
            ;;
        verify)   single_verify ;;
        ""|help)  usage ;;
        *)        die "single 未知动作: ${ACTION}(执行 ./manage.sh help 查看用法矩阵)" ;;
    esac
}

# =============================================================================
# docker 形态
# =============================================================================
docker_status() {
    step "查看 docker 形态状态"
    require_cmd docker
    (cd "${DOCKER_DIR}" && dc ps)
    info "容器内版本: $(docker exec nginx-web nginx -v 2>&1 || true)"
    local first=""
    first="$(http_first_line http://127.0.0.1/)"
    if [ -n "${first}" ]; then
        info "HTTP 探测  : ${first}"
    else
        warn "宿主机 curl 127.0.0.1 无响应(检查端口映射与容器状态)"
    fi
    ok "docker status 输出完毕"
}

docker_lifecycle() {
    local act="$1"
    require_cmd docker
    case "${act}" in
        start)
            step "docker compose up -d(启动/重建 nginx-web)"
            (cd "${DOCKER_DIR}" && dc up -d)
            ;;
        stop)
            step "docker compose stop nginx-web"
            (cd "${DOCKER_DIR}" && dc stop nginx-web)
            ;;
        restart)
            step "docker compose restart nginx-web"
            (cd "${DOCKER_DIR}" && dc restart nginx-web)
            ;;
        reload)
            step "热重载容器内 nginx 配置(容器不重启，连接不中断)"
            docker exec nginx-web nginx -t
            docker exec nginx-web nginx -s reload
            ;;
    esac
    ok "docker ${act} 完成"
}

docker_upgrade_core() {
    # 换镜像滚动重建核心流程: $1=目标 tag(调用方已完成确认)
    local tag="$1"
    local compose="${DOCKER_DIR}/docker-compose.yml"
    local old_tag=""
    [ -f "${compose}" ] || die "缺少 ${compose}"
    old_tag="$(sed -n 's/^[[:space:]]*image:[[:space:]]*nginx:\([^[:space:]#]*\).*$/\1/p' "${compose}" | head -n1)"
    [ -n "${old_tag}" ] || die "未能从 ${compose} 解析出 image: nginx:<tag> 行"

    step "sed 替换镜像 tag: nginx:${old_tag} -> nginx:${tag}"
    sed -i -e "s|^\([[:space:]]*image:[[:space:]]*nginx:\)[^[:space:]#]*|\1${tag}|" "${compose}"
    local check=""
    check="$(sed -n 's/^[[:space:]]*image:[[:space:]]*nginx:\([^[:space:]#]*\).*$/\1/p' "${compose}" | head -n1)"
    if [ "${check}" != "${tag}" ]; then
        die "镜像替换结果校验失败(当前: ${check}，期望: ${tag})"
    fi

    step "docker compose up -d --no-deps nginx-web(仅重建 nginx-web，不影响网络与其他服务)"
    (cd "${DOCKER_DIR}" && dc up -d --no-deps nginx-web)

    step "等待容器变为 healthy(healthcheck 探测 80 端口，最长 60 秒)"
    local i st="unknown"
    for i in $(seq 1 30); do
        st="$(docker inspect -f '{{.State.Health.Status}}' nginx-web 2>/dev/null || echo unknown)"
        if [ "${st}" = "healthy" ]; then
            break
        fi
        sleep 2
    done
    if [ "${st}" != "healthy" ]; then
        die "容器未在 60 秒内变为 healthy(当前: ${st})。排查: docker logs --tail 50 nginx-web；回滚: ./manage.sh docker upgrade ${old_tag}"
    fi
    ok "容器 nginx-web 已 healthy"
    info "容器内版本: $(docker exec nginx-web nginx -v 2>&1)"
    ok "docker upgrade 完成: nginx:${old_tag} -> nginx:${tag}"
    info "回滚方法: ./manage.sh docker upgrade ${old_tag}(sed 改回旧 tag 后重新 up -d --no-deps nginx-web)"
}

docker_upgrade() {
    local tag="$1"
    if ! [[ "${tag}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        die "镜像 tag 非法: ${tag}(示例: 1.31.11-alpine / 1.30.9-alpine)"
    fi
    require_cmd docker
    step "docker upgrade: 准备将 nginx-web 切换到 nginx:${tag}"
    confirm_danger "确认滚动升级容器 nginx-web 到镜像 nginx:${tag}(容器重建，秒级中断)"
    docker_upgrade_core "${tag}"
}

docker_verify() {
    step "docker 形态加强校验(healthy / HTTP 200 / 容器内配置)"
    require_cmd docker
    (cd "${DOCKER_DIR}" && dc ps)
    local health=""
    health="$(docker inspect -f '{{.State.Health.Status}}' nginx-web 2>/dev/null || echo missing)"
    if [ "${health}" != "healthy" ]; then
        die "容器 nginx-web 健康状态 = ${health}(期望 healthy)"
    fi
    ok "容器 nginx-web healthy"
    local code=""
    code="$(http_code http://127.0.0.1/)"
    if [ "${code}" != "200" ]; then
        die "curl http://127.0.0.1/ -> HTTP ${code}(期望 200)"
    fi
    ok "HTTP 探测 200: $(http_first_line http://127.0.0.1/)"
    docker exec nginx-web nginx -t || die "容器内 nginx -t 校验失败"
    ok "容器内 nginx -t 通过"
    ok "docker verify 全部通过"
}

run_docker() {
    case "${ACTION}" in
        deploy)
            require_cmd docker
            step "docker deploy: cd 02-docker && docker compose up -d"
            (cd "${DOCKER_DIR}" && dc up -d)
            ok "docker deploy 完成(验证: ./manage.sh docker status)"
            ;;
        status)   docker_status ;;
        start|stop|restart|reload) docker_lifecycle "${ACTION}" ;;
        upgrade)
            if [ "$#" -lt 1 ]; then
                die "用法: ./manage.sh docker upgrade <镜像tag> [-y]   例: ./manage.sh docker upgrade 1.31.11-alpine"
            fi
            docker_upgrade "$1"
            ;;
        verify)   docker_verify ;;
        ""|help)  usage ;;
        *)        die "docker 未知动作: ${ACTION}(执行 ./manage.sh help 查看用法矩阵)" ;;
    esac
}

# =============================================================================
# ha 形态
# =============================================================================
ha_status() {
    step "查看 ha(keepalived 主备)形态状态"
    local ka="" ng="" role="" vip="" holds=""
    ka="$(systemctl is-active keepalived 2>/dev/null || true)"
    ng="$(systemctl is-active nginx 2>/dev/null || true)"
    info "systemctl is-active keepalived : ${ka}"
    info "systemctl is-active nginx      : ${ng}"
    if command -v nginx >/dev/null 2>&1; then
        info "nginx 版本: $(nginx -v 2>&1)"
    elif [ -x "${NGINX_BIN}" ]; then
        info "nginx 版本: $("${NGINX_BIN}" -v 2>&1)(源码编译版)"
    fi
    if [ ! -f "${KEEPALIVED_CONF}" ]; then
        warn "未找到 ${KEEPALIVED_CONF}(本机未部署 ha? 先执行 ./manage.sh ha deploy master|backup)"
        ok "ha status 输出完毕"
        return 0
    fi
    role="$(ha_conf_state)"
    vip="$(ha_conf_vip)"
    if ip_holds_vip "${vip}"; then holds="是"; else holds="否"; fi
    info "keepalived.conf 配置角色: ${role:-未知}    VIP: ${vip:-未知}(默认提示值 ${DEFAULT_VIP})    本机是否持有 VIP: ${holds}"
    if [ "${role}" = "MASTER" ] && [ "${holds}" = "是" ]; then
        ok "本机角色(MASTER) + 持有 VIP，正在承担业务流量(主节点正常状态)"
    elif [ "${role}" = "BACKUP" ] && [ "${holds}" = "否" ]; then
        ok "本机角色(BACKUP) + 未持有 VIP，热备待命(备节点正常状态)"
    else
        warn "角色与 VIP 持有状态为非常规组合(可能正在漂移/人工切换/主故障接管中)，请结合对端 ./manage.sh ha status 与 journalctl -u keepalived -e 判断"
    fi
    ok "ha status 输出完毕"
}

ha_lifecycle() {
    local act="$1"
    require_root
    case "${act}" in
        start)
            step "systemctl start nginx 后 start keepalived(先服务后 VIP，避免 VIP 到达时 nginx 未就绪)"
            systemctl start nginx
            systemctl start keepalived
            ;;
        stop)
            step "systemctl stop keepalived 后 stop nginx(先释放 VIP 再停服务；本操作会使 VIP 漂移到对端)"
            systemctl stop keepalived
            systemctl stop nginx
            ;;
        restart)
            step "systemctl restart nginx 后 restart keepalived(VIP 会随 keepalived 重启短暂漂移)"
            systemctl restart nginx
            systemctl restart keepalived
            ;;
        reload)
            step "仅热重载 nginx 配置: systemctl reload nginx(keepalived 不动，VIP 不受影响)"
            systemctl reload nginx
            info "keepalived 未做任何操作(ha reload 语义只针对 nginx 配置)"
            ;;
    esac
    ok "ha ${act} 完成"
}

ha_switch() {
    local direction="$1"
    require_root
    [ -f "${KEEPALIVED_CONF}" ] || die "未找到 ${KEEPALIVED_CONF}，请先执行 ./manage.sh ha deploy master|backup"
    local role="" vip=""
    role="$(ha_conf_state)"
    vip="$(ha_conf_vip)"
    step "ha switch ${direction}(VIP=${vip:-未知}，本机配置角色=${role:-未知})"

    case "${direction}" in
        to-backup)
            # 主动让出 VIP: 本机(MASTER)停 keepalived，VIP 漂到对端 BACKUP
            confirm_danger "切换方向 to-backup: 本机 stop keepalived 让出 VIP ${vip}，业务将漂移到对端 BACKUP 节点"
            if [ "${role}" = "BACKUP" ] && ip_holds_vip "${vip}"; then
                die "本机角色为 BACKUP 且当前持有 VIP(属故障接管状态)，此时让出将导致 VIP 无人持有、业务中断；请先恢复 MASTER 机"
            fi
            if [ "$(systemctl is-active keepalived 2>/dev/null || true)" != "active" ]; then
                die "本机 keepalived 未运行，无 VIP 可让出(当前状态可用 ./manage.sh ha status 查看)"
            fi
            if ! ip_holds_vip "${vip}"; then
                warn "本机当前未持有 VIP(角色=${role})，仍将执行 stop keepalived 确保让出语义"
            fi
            step "systemctl stop keepalived(触发 VIP 漂移)"
            systemctl stop keepalived
            sleep 3
            if ip_holds_vip "${vip}"; then
                warn "本机仍可见 VIP ${vip}，请检查对端 keepalived 状态与 VRRP(协议 112)放行情况"
            else
                ok "本机已让出 VIP ${vip}，应已漂移到对端 BACKUP 节点(约 1-3 秒完成)"
            fi
            info "请在【对端机器】执行 ./manage.sh ha status 验证其已持有 VIP 并正常响应业务"
            info "观测建议: 对端执行 ping -c 5 ${vip} 可见漂移期间 1-3 个丢包后恢复；tcpdump -ni any vrrp 可见 VRRP 通告易主"
            ;;
        to-master)
            # 抢回 VIP: 在 MASTER 角色机器上重新 start keepalived(priority 高，抢占切回)
            confirm_danger "切换方向 to-master: 本机 start keepalived 抢回 VIP ${vip}"
            if [ "${role}" != "MASTER" ]; then
                die "本机 keepalived.conf 配置角色为 ${role:-未知}，to-master 仅允许在 MASTER 角色机器(priority 100)上执行"
            fi
            step "systemctl start keepalived"
            systemctl start keepalived
            info "当前配置为抢占模式(未设置 nopreempt)，本机 priority 更高，VIP 将回到本机"
            sleep 3
            if ip_holds_vip "${vip}"; then
                ok "本机已抢回 VIP ${vip}"
            else
                warn "本机尚未见到 VIP ${vip}，请检查对端是否仍持有及 VRRP 通告情况(ip addr; journalctl -u keepalived -e)"
            fi
            info "观测建议: 本机执行 ping -c 5 ${vip} 与 tcpdump -ni any vrrp，观察 VRRP 抢占与 VIP 切换过程"
            ;;
        *)
            die "用法: ./manage.sh ha switch to-backup|to-master [-y]"
            ;;
    esac
}

distro_pkg_upgrade() {
    # 发行版包方式升级 HA 节点 nginx(yum/apt)，需重启进程加载新二进制(此时 VIP 已在对端)
    step "发行版包方式升级 nginx(包管理器升级到仓库最新版)"
    if command -v dnf >/dev/null 2>&1; then
        dnf update -y nginx || die "dnf update nginx 失败(回滚: dnf downgrade nginx)"
    elif command -v yum >/dev/null 2>&1; then
        yum update -y nginx || die "yum update nginx 失败(回滚: yum downgrade nginx)"
    elif command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1 || true
        apt-get install -y nginx || die "apt 安装 nginx 失败(回滚: apt-get install nginx=<旧版本号>)"
    else
        die "未识别到 dnf/yum/apt-get 包管理器"
    fi
    nginx -t || die "包升级后 nginx -t 校验失败(回滚见上一步提示)"
    step "systemctl restart nginx(包管理器替换了磁盘二进制，需重启进程加载；此时 VIP 已在对端，瞬断不影响业务)"
    systemctl restart nginx
    ok "发行版 nginx 已升级并重启: $(nginx -v 2>&1)"
    info "回滚提示: CentOS 可 yum/dnf downgrade nginx-<旧版本>；Ubuntu 可 apt-get install nginx=<旧版本>"
}

ha_upgrade_local() {
    # 按检测到的安装方式升级本机 nginx: $1=方式 $2=目标版本/镜像tag
    local type="$1" target="$2"
    case "${type}" in
        source)
            info "本机 nginx 为源码编译版(/usr/local/nginx)，采用 USR2 热升级(不中断连接)"
            source_hot_upgrade "${target}"
            ;;
        docker)
            info "本机 nginx 为容器(nginx-web)，采用换镜像滚动重建"
            docker_upgrade_core "${target}"
            ;;
        distro)
            info "本机 nginx 为发行版包(yum/apt)。注意: 包方式将升级到仓库最新版，目标参数 ${target} 仅作记录不生效"
            distro_pkg_upgrade
            ;;
        *)
            die "未检测到本机 nginx(源码/发行版包/容器均未发现)"
            ;;
    esac
}

ha_upgrade() {
    # 双机滚动升级向导: $1=目标版本(源码)或镜像tag(docker) $2=本机角色
    # 脚本无法 ssh 对端，采用"本机执行 + 输出对端要执行的命令"模式
    local target="$1" role="$2"
    case "${role}" in
        master|backup) ;;
        *) die "用法: ./manage.sh ha upgrade <目标版本|镜像tag> <master|backup> [-y]" ;;
    esac
    require_root
    [ -f "${KEEPALIVED_CONF}" ] || die "未找到 ${KEEPALIVED_CONF}，请先执行 ./manage.sh ha deploy master|backup"
    local vip="" type=""
    vip="$(ha_conf_vip)"
    type="$(ha_nginx_type)"
    info "本机 nginx 安装方式: ${type}(source=源码热升级 / docker=换镜像 / distro=包管理器)"
    info "滚动升级正确顺序: 【先 BACKUP 机(第 1/2 步) -> 后 MASTER 机(第 2/2 步)】，当前执行角色=${role}"
    confirm_danger "HA 滚动升级(角色=${role}，升级方式=${type}，目标=${target})"

    case "${role}" in
        backup)
            # BACKUP 机正常不持有 VIP(VIP 在 MASTER 机)，升级本机不影响业务
            info "本机为 BACKUP 节点(第 1/2 步)。正常情况下 VIP ${vip} 在 MASTER 机，此时升级本机不影响业务"
            ha_upgrade_local "${type}" "${target}"
            ok "BACKUP 节点升级完成(VIP 与业务未受影响)"
            info "下一步请在【MASTER 机】执行: ./manage.sh ha upgrade ${target} master"
            info "MASTER 分支将自动: stop keepalived(VIP 漂到本机) -> 升级 MASTER 机 nginx -> start keepalived(VIP 抢回)"
            ;;
        master)
            # MASTER 机: 先让 VIP 漂到对端 -> 升级本机 -> 视策略抢回
            info "本机为 MASTER 节点(第 2/2 步)"
            warn "请确认对端 BACKUP 机已成功执行: ./manage.sh ha upgrade ${target} backup(否则先在对端完成第 1 步)"
            step "systemctl stop keepalived(VIP ${vip} 漂移到对端 BACKUP，升级期间业务由对端承接)"
            systemctl stop keepalived
            sleep 3
            if ip_holds_vip "${vip}"; then
                warn "本机仍可见 VIP ${vip}，请确认对端 keepalived 已接管(ip addr; 对端执行 ./manage.sh ha status)"
            else
                ok "VIP ${vip} 已让出，业务流量已切到对端 BACKUP 节点"
            fi
            ha_upgrade_local "${type}" "${target}"
            step "systemctl start keepalived"
            systemctl start keepalived
            info "当前配置为抢占模式，VIP 将抢回本机；如需 VIP 留在对端，可保持 keepalived 停止，或两端 keepalived.conf 的 vrrp_instance 中加 nopreempt 改为非抢占模式"
            sleep 3
            if ip_holds_vip "${vip}"; then
                ok "VIP ${vip} 已抢回本机"
            else
                warn "本机尚未见到 VIP ${vip}，请用 ./manage.sh ha status 与 journalctl -u keepalived -e 排查"
            fi
            ok "双机滚动升级完成: 本机(MASTER)与对端(BACKUP)均已升级到 ${target}"
            info "收尾建议: 两台机器分别执行 ./manage.sh ha verify，并 curl -I http://${vip}/ 做全链路复核"
            ;;
    esac
}

ha_verify() {
    step "ha 形态加强校验(keepalived/nginx/VIP/HTTP) + 自愈测试建议"
    local ka="" ng="" role="" vip="" code=""
    ka="$(systemctl is-active keepalived 2>/dev/null || true)"
    ng="$(systemctl is-active nginx 2>/dev/null || true)"
    if [ "${ka}" != "active" ]; then
        die "systemctl is-active keepalived = ${ka}(期望 active)"
    fi
    ok "keepalived 服务 active"
    if [ "${ng}" != "active" ]; then
        die "systemctl is-active nginx = ${ng}(期望 active)"
    fi
    ok "nginx 服务 active"
    [ -f "${KEEPALIVED_CONF}" ] || die "未找到 ${KEEPALIVED_CONF}"
    role="$(ha_conf_state)"
    vip="$(ha_conf_vip)"
    if ip_holds_vip "${vip}"; then
        ok "本机(角色=${role})持有 VIP ${vip}"
        code="$(http_code "http://${vip}/")"
        if [ "${code}" != "200" ]; then
            die "curl http://${vip}/ -> HTTP ${code}(期望 200，经 VIP 访问失败)"
        fi
        ok "经 VIP 访问 HTTP 200: $(http_first_line "http://${vip}/")"
    else
        info "本机(角色=${role})未持有 VIP ${vip}(BACKUP 待命或已切出)，跳过经 VIP 的断言"
    fi
    code="$(http_code http://127.0.0.1/)"
    if [ "${code}" != "200" ]; then
        die "curl http://127.0.0.1/ -> HTTP ${code}(期望 200)"
    fi
    ok "本机 HTTP 探测 200: $(http_first_line http://127.0.0.1/)"
    info "check-nginx.sh 自愈测试建议(验证 keepalived vrrp_script 联动自愈，建议业务低峰演练):"
    echo "  1) killall nginx 或 pkill -x nginx                # 模拟 nginx 进程崩溃"
    echo "  2) sleep 5 后 pgrep -x nginx                      # 应有进程 —— check-nginx.sh 已自动 systemctl restart nginx 拉起"
    echo "  3) tail -20 /var/log/chk-nginx.log                # 查看自愈记录"
    echo "  4) 若自愈连续失败 2 次，weight -30 触发 VIP 漂移到对端(预期行为)；演练时同步在对端执行 ./manage.sh ha status 观察"
    ok "ha verify 全部通过"
}

run_ha() {
    case "${ACTION}" in
        deploy)
            require_root
            if [ "$#" -lt 1 ]; then
                die "用法: ./manage.sh ha deploy master|backup [VIP] [网卡]   例: ./manage.sh ha deploy master 192.168.10.100 eth0"
            fi
            case "$1" in
                master|backup) ;;
                *) die "ha deploy 角色必须是 master 或 backup(收到: $1)" ;;
            esac
            [ -f "${HA_DIR}/install-ha.sh" ] || die "缺少 ${HA_DIR}/install-ha.sh"
            step "ha deploy: 转调 03-ha-keepalived/install-ha.sh $*"
            bash "${HA_DIR}/install-ha.sh" "$@"
            ok "ha deploy 完成(安装脚本自带 keepalived/nginx 启动与 VIP 验证)"
            ;;
        status)   ha_status ;;
        start|stop|restart|reload) ha_lifecycle "${ACTION}" ;;
        switch)
            if [ "$#" -lt 1 ]; then
                die "用法: ./manage.sh ha switch to-backup|to-master [-y]"
            fi
            ha_switch "$1"
            ;;
        upgrade)
            if [ "$#" -lt 2 ]; then
                die "用法: ./manage.sh ha upgrade <目标版本|镜像tag> <master|backup> [-y]   例: ./manage.sh ha upgrade 1.31.11 backup"
            fi
            ha_upgrade "$1" "$2"
            ;;
        verify)   ha_verify ;;
        ""|help)  usage ;;
        *)        die "ha 未知动作: ${ACTION}(执行 ./manage.sh help 查看用法矩阵)" ;;
    esac
}

# ------------------------------ 主入口 ----------------------------------------
main() {
    # 提取全局 -y/--yes 参数(可在任意位置)，剩余参数原样参与形态/动作解析
    local args=() a
    for a in "$@"; do
        case "${a}" in
            -y|--yes) ASSUME_YES=1 ;;
            *)        args+=("${a}") ;;
        esac
    done
    set -- ${args[@]+"${args[@]}"}

    if [ "$#" -eq 0 ]; then
        usage
        exit 0
    fi
    FORM="$1"
    if [ "$#" -ge 2 ]; then
        ACTION="$2"
        shift 2
    else
        shift 1
    fi

    case "${FORM}" in
        help|-h|--help) usage; exit 0 ;;
        single|docker|ha) ;;
        *) usage; die "未知形态: ${FORM}(有效值: single | docker | ha)" ;;
    esac

    case "${FORM}" in
        single) run_single "$@" ;;
        docker) run_docker "$@" ;;
        ha)     run_ha "$@" ;;
    esac
}

main "$@"
