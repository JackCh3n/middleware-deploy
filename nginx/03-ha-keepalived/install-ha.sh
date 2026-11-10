#!/usr/bin/env bash
# =============================================================================
# Nginx + Keepalived 双机主备 VIP 高可用一键部署脚本
# 适用系统: CentOS 7/8/9 与 Ubuntu 20.04/22.04 双分支兼容
# 用法:
#   ./install-ha.sh master|backup [VIP] [网卡名]
#     主节点示例: ./install-ha.sh master 192.168.10.100 eth0
#     备节点示例: ./install-ha.sh backup  192.168.10.100 eth0
# 说明:
#   - 默认 VIP=192.168.10.100、网卡=eth0（CentOS 常为 ens33，用 ip addr 确认）
#   - 安装发行版 nginx + keepalived；生产环境可将 nginx 替换为
#     ../01-standalone 编译版（替换后保持 /etc/nginx/conf.d/nginx-lb.conf 引用即可）
#   - keepalived-master.conf / keepalived-backup.conf 中的 VIP 与网卡会被自动替换
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
ROLE="${1:-}"                    # 角色: master|backup（必填）
VIP="${2:-192.168.10.100}"       # 虚拟 IP，默认 192.168.10.100
IFACE="${3:-eth0}"               # VRRP 绑定网卡，默认 eth0
# -----------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KEEPALIVED_DIR="/etc/keepalived"
NGINX_CONFD="/etc/nginx/conf.d"

# 进度/出错输出工具函数
info()  { echo "[INFO] $*"; }
error() { echo "[ERROR] $*"; exit 1; }

# 1. 参数校验
if [ "${ROLE}" != "master" ] && [ "${ROLE}" != "backup" ]; then
    echo "用法: $0 master|backup [VIP] [网卡名]"
    error "第一个参数必须是 master 或 backup"
fi
if ! [[ "${VIP}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    error "VIP 格式非法: ${VIP}（应为点分十进制 IPv4 地址）"
fi
[ "$(id -u)" -eq 0 ] || error "本脚本必须以 root 用户执行"

# 2. 检查同目录依赖文件
[ -f "${SCRIPT_DIR}/keepalived-${ROLE}.conf" ] || error "缺少 ${SCRIPT_DIR}/keepalived-${ROLE}.conf"
[ -f "${SCRIPT_DIR}/check-nginx.sh" ]          || error "缺少 ${SCRIPT_DIR}/check-nginx.sh"
[ -f "${SCRIPT_DIR}/nginx-lb.conf" ]           || error "缺少 ${SCRIPT_DIR}/nginx-lb.conf"

# 3. 校验网卡存在
if ! ip link show "${IFACE}" >/dev/null 2>&1; then
    error "网卡 ${IFACE} 不存在，请用 'ip addr' 查看实际网卡名后重新执行"
fi

# 4. 双分支安装 nginx + keepalived
if command -v dnf >/dev/null 2>&1; then
    info "CentOS 分支(dnf): 安装 nginx keepalived"
    dnf install -y nginx keepalived || error "dnf 安装 nginx/keepalived 失败"
elif command -v yum >/dev/null 2>&1; then
    info "CentOS 分支(yum): 安装 nginx keepalived"
    yum install -y nginx keepalived || error "yum 安装 nginx/keepalived 失败"
elif command -v apt-get >/dev/null 2>&1; then
    info "Ubuntu 分支(apt): 安装 nginx keepalived"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y || error "apt-get update 失败，请检查软件源配置"
    apt-get install -y nginx keepalived || error "apt 安装 nginx/keepalived 失败"
else
    error "未识别到 dnf/yum/apt-get，仅支持 CentOS 7/8/9 与 Ubuntu 20.04/22.04"
fi

# 5. 生成 keepalived 配置（自动替换 VIP 与网卡变量）
mkdir -p "${KEEPALIVED_DIR}"
if [ -f "${KEEPALIVED_DIR}/keepalived.conf" ]; then
    cp -f "${KEEPALIVED_DIR}/keepalived.conf" "${KEEPALIVED_DIR}/keepalived.conf.bak.$(date +%Y%m%d%H%M%S)"
    info "已备份原有 keepalived.conf"
fi
info "生成 ${KEEPALIVED_DIR}/keepalived.conf（角色=${ROLE} VIP=${VIP} 网卡=${IFACE}）"
sed -e "s/192\.168\.10\.100/${VIP}/g" -e "s/\beth0\b/${IFACE}/g" \
    "${SCRIPT_DIR}/keepalived-${ROLE}.conf" > "${KEEPALIVED_DIR}/keepalived.conf"

# 6. 安装 nginx 存活检测脚本（vrrp_script 调用，必须可执行）
info "安装存活检测脚本: ${SCRIPT_DIR}/check-nginx.sh -> ${KEEPALIVED_DIR}/check-nginx.sh"
cp -f "${SCRIPT_DIR}/check-nginx.sh" "${KEEPALIVED_DIR}/check-nginx.sh"
chmod 755 "${KEEPALIVED_DIR}/check-nginx.sh"

# 7. 安装负载均衡配置，并清理发行版默认站点（避免 listen 80 default_server 冲突）
mkdir -p "${NGINX_CONFD}"
info "安装负载均衡配置: ${SCRIPT_DIR}/nginx-lb.conf -> ${NGINX_CONFD}/nginx-lb.conf"
cp -f "${SCRIPT_DIR}/nginx-lb.conf" "${NGINX_CONFD}/nginx-lb.conf"
rm -f "${NGINX_CONFD}/default.conf" /etc/nginx/sites-enabled/default

# 8. 校验配置并启动服务（enable 开机自启 + restart 确保新配置生效）
info "校验 nginx 配置 ..."
nginx -t || error "nginx 配置校验失败，请检查 ${NGINX_CONFD}/nginx-lb.conf 后端地址"

info "启动 nginx / keepalived 并设置开机自启 ..."
systemctl enable nginx keepalived >/dev/null 2>&1
systemctl restart nginx
systemctl restart keepalived

# 9. 防火墙放行 80/443 与 VRRP 协议 112（仅 firewalld 运行时；云安全组需单独配置）
if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
    firewall-cmd --permanent --add-service=http --add-service=https >/dev/null
    firewall-cmd --permanent --add-rich-rule='rule protocol value="vrrp" accept' >/dev/null
    firewall-cmd --reload >/dev/null
    info "firewalld 已放行 80/443 与 VRRP 协议(112)"
fi

# 10. 验证 VIP 绑定状态（master 应持有 VIP；backup 正常时不持有）
sleep 3
if ip addr show "${IFACE}" | grep -qw "${VIP}"; then
    if [ "${ROLE}" = "master" ]; then
        info "验证通过: MASTER 节点已持有 VIP ${VIP}（网卡 ${IFACE}）"
    else
        info "注意: BACKUP 节点当前持有 VIP ${VIP}，请确认 MASTER 节点状态与 priority 配置（正常时 VIP 应在 MASTER）"
    fi
else
    if [ "${ROLE}" = "master" ]; then
        error "MASTER 节点未绑定 VIP ${VIP}，请执行 journalctl -u keepalived -e 排查（防火墙是否放行 VRRP 协议 112）"
    else
        info "验证通过: BACKUP 节点未持有 VIP ${VIP}（正常，MASTER 故障时自动接管）"
    fi
fi

info "部署完成。常用验证命令:"
info "  ip addr show ${IFACE}                # 查看 VIP 绑定"
info "  curl -I http://${VIP}/               # 通过 VIP 访问负载均衡"
info "  systemctl status keepalived nginx    # 服务状态"
info "  tail -f /var/log/messages            # VRRP 漂移日志（Ubuntu 为 /var/log/syslog）"
