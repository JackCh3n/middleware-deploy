#!/usr/bin/env bash
# ============================================================
# 脚本名称: install-memcached.sh
# 功能说明: 裸机一键安装并配置单机 Memcached
#           （双分支兼容 CentOS 7/8/9 与 Ubuntu 20.04/22.04）
#           1. 识别发行版，走 yum（先装 EPEL）或 apt 分支安装
#           2. 写入统一配置（内存 / 最大连接 / 监听地址 / 禁用 UDP）
#           3. 设置开机自启并启动服务
#           4. 输出防火墙限源提示
#           5. 本机 stats 连通性验证
# 使用方式: sudo bash install-memcached.sh
# ============================================================
set -euo pipefail

# 任何命令失败时打印出错行号并以退出码 1 中止
trap 'echo "[ERROR] 脚本在第 ${LINENO} 行执行失败，已中止" >&2; exit 1' ERR

# ---------- 可调参数（按机器内存与业务连接数调整） ----------
MEM_SIZE_MB=2048      # 缓存内存大小（MB），对应 -m，建议不超过物理内存的 60%~70%
MAX_CONN=65536        # 最大并发连接数，对应 -c
BIND_ADDR=0.0.0.0     # 监听地址；0.0.0.0=全部网卡，务必配合防火墙限制来源
MEMCACHED_PORT=11211  # 监听端口

# ---------- root 权限检查 ----------
if [ "$(id -u)" -ne 0 ]; then
  echo "[ERROR] 本脚本需要 root 权限，请使用: sudo bash $0"
  exit 1
fi

# ---------- 发行版识别 ----------
if [ ! -r /etc/os-release ]; then
  echo "[ERROR] 无法读取 /etc/os-release，不支持的操作系统"
  exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
echo "[INFO] 检测到操作系统: ${PRETTY_NAME:-${OS_ID}}"

# ---------- 安装与配置（双分支） ----------
case "${OS_ID}" in
  centos|rhel|rocky|almalinux)
    echo "[INFO] 走 CentOS/RHEL（yum）分支 ..."

    # memcached 在 base 源，libmemcached 工具库在 EPEL，先装 epel-release
    echo "[INFO] [CentOS] 安装 epel-release ..."
    yum install -y epel-release

    echo "[INFO] [CentOS] 安装 memcached 与 libmemcached ..."
    yum install -y memcached libmemcached

    echo "[INFO] [CentOS] 安装 nc（nmap-ncat）用于连通性验证 ..."
    yum install -y nmap-ncat

    # 写入 systemd 环境配置文件（memcached.service 的 EnvironmentFile）
    echo "[INFO] [CentOS] 写入配置 /etc/sysconfig/memcached ..."
    if [ -f /etc/sysconfig/memcached ]; then
      cp -f /etc/sysconfig/memcached "/etc/sysconfig/memcached.bak.$(date +%Y%m%d%H%M%S)"
    fi
    cat > /etc/sysconfig/memcached <<EOF
# Memcached 配置文件（由 install-memcached.sh 生成）
# PORT=监听端口  USER=运行用户  MAXCONN=最大连接数(-c)  CACHESIZE=内存大小 MB(-m)
# OPTIONS: -l 监听地址; -U 0 禁用 UDP 监听（防 UDP 反射放大攻击，必设）
PORT="${MEMCACHED_PORT}"
USER="memcached"
MAXCONN="${MAX_CONN}"
CACHESIZE="${MEM_SIZE_MB}"
OPTIONS="-l ${BIND_ADDR} -U 0"
EOF
    echo "[INFO] [CentOS] 配置写入完成"
    ;;

  ubuntu)
    echo "[INFO] 走 Ubuntu（apt）分支 ..."
    export DEBIAN_FRONTEND=noninteractive

    echo "[INFO] [Ubuntu] 更新软件索引 ..."
    apt-get update

    echo "[INFO] [Ubuntu] 安装 memcached ..."
    apt install -y memcached

    echo "[INFO] [Ubuntu] 安装 netcat-openbsd 用于连通性验证 ..."
    apt install -y netcat-openbsd

    # 调整 /etc/memcached.conf：先注释默认项，再追加统一配置块
    echo "[INFO] [Ubuntu] 调整配置 /etc/memcached.conf ..."
    if [ -f /etc/memcached.conf ]; then
      cp -f /etc/memcached.conf "/etc/memcached.conf.bak.$(date +%Y%m%d%H%M%S)"
    fi

    # 重点处理默认的 -l 127.0.0.1 行：memcached 支持多个 -l 同时监听，
    # 不注释掉默认值会出现双监听（127.0.0.1 与新地址并存），语义混乱
    sed -i 's/^-l[[:space:]]/## [install-memcached.sh 禁用原值] -l /' /etc/memcached.conf
    # 同理注释默认 -m/-c/-U/-u 行，避免与追加的统一配置重复
    sed -i 's/^-m[[:space:]]/## [install-memcached.sh 禁用原值] -m /' /etc/memcached.conf
    sed -i 's/^-c[[:space:]]/## [install-memcached.sh 禁用原值] -c /' /etc/memcached.conf
    sed -i 's/^-U[[:space:]]/## [install-memcached.sh 禁用原值] -U /' /etc/memcached.conf
    sed -i 's/^-u[[:space:]]/## [install-memcached.sh 禁用原值] -u /' /etc/memcached.conf

    # 追加统一配置块（注意：memcached.conf 不支持行内注释，注释必须独立成行）
    cat >> /etc/memcached.conf <<EOF

# ===== 以下配置由 install-memcached.sh 追加（前面同名默认项已被注释禁用） =====
# 最大缓存内存（MB）
-m ${MEM_SIZE_MB}
# 最大并发连接数
-c ${MAX_CONN}
# 监听地址（0.0.0.0=全部网卡，务必配合防火墙/安全组限制来源）
-l ${BIND_ADDR}
# 禁用 UDP 监听，防 UDP 反射放大攻击
-U 0
# 运行用户
-u memcache
EOF
    echo "[INFO] [Ubuntu] 配置写入完成"
    ;;

  *)
    echo "[ERROR] 不支持的操作系统: ${OS_ID}（仅支持 CentOS 7/8/9 与 Ubuntu 20.04/22.04）"
    exit 1
    ;;
esac

# ---------- 启动并设置开机自启 ----------
echo "[INFO] 设置开机自启并启动 memcached ..."
# 注: CentOS 7 的 systemd(219) 不支持 enable --now，失败时降级为分步执行
if ! systemctl enable --now memcached 2>/dev/null; then
  echo "[INFO] 当前 systemd 不支持 enable --now，改用 enable + start 分步执行"
  systemctl enable memcached
  systemctl start memcached
fi

if ! systemctl is-active --quiet memcached; then
  echo "[ERROR] memcached 服务未正常运行，排查命令: systemctl status memcached; journalctl -u memcached -n 50"
  exit 1
fi
echo "[INFO] memcached 已启动并设为开机自启"

# ---------- 防火墙提示 ----------
# memcached 无内建鉴权，11211 必须限源，以下为 firewalld 放行示例（未自动执行）
echo "[INFO] ------------------------------------------------------------------"
echo "[INFO] 防火墙提示: memcached 无内建鉴权，${MEMCACHED_PORT} 端口严禁对公网开放"
echo "[INFO] firewalld 限源放行示例（仅允许 10.0.0.0/8 网段访问，请按实际网段修改）:"
echo "[INFO]   firewall-cmd --permanent --add-rich-rule='rule family=ipv4 source address=10.0.0.0/8 port port=11211 protocol=tcp accept'"
echo "[INFO]   firewall-cmd --reload"
echo "[INFO] 云环境请同时在安全组放行 ${MEMCACHED_PORT} 并将来源限制为应用服务器网段"
echo "[INFO] ------------------------------------------------------------------"

# ---------- 本机连通性验证 ----------
# timeout 包裹: 部分 nc 实现在服务端不主动断连时会等待，统一由 timeout 兜底
echo "[INFO] 执行验证: echo stats | nc 127.0.0.1 ${MEMCACHED_PORT} | head"
stats_result=$(echo stats | timeout 5 nc 127.0.0.1 "${MEMCACHED_PORT}" || true)
if printf '%s\n' "${stats_result}" | grep -q 'STAT pid'; then
  echo "[INFO] stats 探活成功，输出前 10 行:"
  printf '%s\n' "${stats_result}" | head
else
  echo "[ERROR] stats 探活失败，请检查: systemctl status memcached; journalctl -u memcached -n 50"
  exit 1
fi

echo "[INFO] Memcached 单机安装完成（内存 ${MEM_SIZE_MB}MB / 最大连接 ${MAX_CONN} / 监听 ${BIND_ADDR}:${MEMCACHED_PORT} / UDP 已禁用）"
