#!/usr/bin/env bash
# =============================================================================
# EMQX 裸机单机安装脚本（Ubuntu 20.04/22.04 + CentOS/RHEL 7/8/9 双分支）
#
# 软件源说明：
#   EMQX 官方 rpm/deb 源现已托管在 packagecloud（与 emqx.com 官网一键安装脚本
#   assets.emqx.com/scripts/install-emqx-deb.sh / install-emqx-rpm.sh 配置的源
#   完全一致）；旧的 repos.emqx.io/emqx-ce 源已停止更新、不含 5.x 新版本，
#   因此本脚本统一使用官方现行源 https://packagecloud.io/emqx/emqx。
#   官方下载页（amd64/arm64 的 RPM/DEB 包）：https://www.emqx.com/en/downloads/broker/5.8.9
#   GitHub Release：https://github.com/emqx/emqx/releases/tag/v5.8.9
#
# 用法：
#   sudo bash install-emqx.sh
#
# 安装完成后：
#   - 服务管理：systemctl start|stop|restart|status emqx（已设置开机自启）
#   - 控制台：  http://<本机IP>:18083（默认账号 admin/public，首次登录强制改密）
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
EMQX_VER="5.8.9"                                    # 安装的 EMQX 版本（需在官方源中存在）
KEY_URL="https://packagecloud.io/emqx/emqx/gpgkey"  # 官方 GPG 公钥地址
APT_REPO_BASE="https://packagecloud.io/emqx/emqx/ubuntu"  # 官方 apt 源（按系统代号区分套件）
YUM_REPO_BASE="https://packagecloud.io/emqx/emqx/el"      # 官方 yum 源（按系统主版本区分路径）
WAIT_TIMEOUT=120                                    # 等待 EMQX 启动的最长时间（秒）
# -----------------------------------------------------------------------------

echo "[INFO] 开始安装 EMQX ${EMQX_VER}（裸机单机形态）..."

# 必须以 root 身份运行（需要写系统目录、安装软件包）
if [ "$(id -u)" -ne 0 ]; then
  echo "[ERROR] 请使用 root 权限运行：sudo bash $0"
  exit 1
fi

# ------------------------------ 操作系统识别 ---------------------------------
if [ ! -f /etc/os-release ]; then
  echo "[ERROR] 未找到 /etc/os-release，无法识别操作系统，退出"
  exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
OS_VERSION_ID="${VERSION_ID:-}"
echo "[INFO] 检测到操作系统：${OS_ID} ${OS_VERSION_ID}"

# 判断节点是否就绪：以 emqx ctl status 退出码为准（与官方镜像 healthcheck 一致），
# 同时兼容输出文本 is started / is running 两种 5.x 小版本措辞
emqx_ready() {
  local out rc
  rc=0
  out="$(timeout 10 emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || echo "${out}" | grep -Eq 'is (started|running)'; then
    return 0
  fi
  return 1
}

case "${OS_ID}" in
  ubuntu)
    # ============================ Ubuntu 分支（apt） ============================
    # 识别版本代号：20.04=focal / 22.04=jammy
    CODENAME="${VERSION_CODENAME:-}"
    if [ -z "${CODENAME}" ] && command -v lsb_release >/dev/null 2>&1; then
      CODENAME="$(lsb_release -cs)"
    fi
    case "${CODENAME}" in
      focal|jammy) ;;
      *)
        echo "[ERROR] 仅支持 Ubuntu 20.04(focal)/22.04(jammy)，当前代号为 ${CODENAME:-未知}，退出"
        exit 1
        ;;
    esac

    echo "[INFO] [Ubuntu] 安装基础依赖（curl/gnupg/lsb-release/ca-certificates）..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y curl gnupg lsb-release ca-certificates

    echo "[INFO] [Ubuntu] 导入 EMQX 官方 GPG 公钥（keyrings + signed-by 方式）..."
    install -d -m 0755 /etc/apt/keyrings
    rm -f /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg
    curl -fsSL "${KEY_URL}" | gpg --dearmor -o /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg
    chmod 0644 /etc/apt/keyrings/emqx_emqx-archive-keyring.gpg

    echo "[INFO] [Ubuntu] 添加官方 apt 源（ubuntu/${CODENAME}）..."
    echo "deb [signed-by=/etc/apt/keyrings/emqx_emqx-archive-keyring.gpg] ${APT_REPO_BASE}/ ${CODENAME} main" \
      > /etc/apt/sources.list.d/emqx_emqx.list

    echo "[INFO] [Ubuntu] 安装 EMQX ${EMQX_VER}（版本精确锁定）..."
    apt-get update -y
    apt-get install -y "emqx=${EMQX_VER}"

    # 校验已安装版本与预期一致
    INSTALLED_VER="$(dpkg-query -W -f '${Version}' emqx 2>/dev/null || true)"
    if [ "${INSTALLED_VER}" != "${EMQX_VER}" ]; then
      echo "[ERROR] 已安装版本（${INSTALLED_VER:-未安装}）与期望版本（${EMQX_VER}）不一致，退出"
      exit 1
    fi
    echo "[INFO] [Ubuntu] 安装成功：emqx ${INSTALLED_VER}"
    ;;
  centos|rhel|rocky|almalinux|ol)
    # ========================== CentOS/RHEL 分支（yum） =========================
    RELEASE_MAJOR="$(echo "${OS_VERSION_ID}" | cut -d. -f1)"
    case "${RELEASE_MAJOR}" in
      7|8|9) ;;
      *)
        echo "[ERROR] 仅支持 CentOS/RHEL 7/8/9，当前主版本为 ${RELEASE_MAJOR:-未知}，退出"
        exit 1
        ;;
    esac

    echo "[INFO] [CentOS] 安装基础依赖（curl）..."
    yum install -y curl

    echo "[INFO] [CentOS] 添加官方 yum 源（el/${RELEASE_MAJOR}/\$basearch）..."
    cat > /etc/yum.repos.d/emqx_emqx.repo <<EOF
[emqx_emqx]
name=emqx_emqx
baseurl=${YUM_REPO_BASE}/${RELEASE_MAJOR}/\$basearch
repo_gpgcheck=1
gpgcheck=0
enabled=1
gpgkey=${KEY_URL}
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
metadata_expire=300
EOF

    # el7 老版 yum 校验仓库元数据签名依赖 pygpgme，缺失时按官方脚本做法降级为不校验元数据签名
    if [ "${RELEASE_MAJOR}" = "7" ]; then
      if ! yum install -y pygpgme --disablerepo='emqx_emqx' >/dev/null 2>&1; then
        echo "[WARN] pygpgme 安装失败（el7 无 EPEL 时常见），自动将 repo_gpgcheck 降级为 0 后继续"
        sed -i 's/repo_gpgcheck=1/repo_gpgcheck=0/' /etc/yum.repos.d/emqx_emqx.repo
      fi
    fi

    echo "[INFO] [CentOS] 安装 EMQX ${EMQX_VER}（版本精确锁定）..."
    yum install -y "emqx-${EMQX_VER}"

    # 校验已安装版本与预期一致
    if ! rpm -q emqx 2>/dev/null | grep -q "^emqx-${EMQX_VER}"; then
      echo "[ERROR] 已安装包（$(rpm -q emqx 2>/dev/null || echo 未安装)）与期望版本（emqx-${EMQX_VER}）不一致，退出"
      exit 1
    fi
    echo "[INFO] [CentOS] 安装成功：$(rpm -q emqx)"
    ;;
  *)
    echo "[ERROR] 不支持的操作系统：${OS_ID:-未知}（仅支持 ubuntu / centos|rhel|rocky|almalinux|ol），退出"
    exit 1
    ;;
esac

# ------------------------------ 启动服务 -------------------------------------
echo "[INFO] 启动 EMQX 服务并设置开机自启..."
systemctl daemon-reload
systemctl enable --now emqx

# ------------------------------ 等待就绪 -------------------------------------
echo "[INFO] 等待 EMQX 节点就绪（最多 ${WAIT_TIMEOUT} 秒）..."
SECONDS=0
until emqx_ready; do
  if [ "${SECONDS}" -ge "${WAIT_TIMEOUT}" ]; then
    echo "[ERROR] 等待 ${WAIT_TIMEOUT} 秒后 EMQX 仍未运行，当前状态："
    emqx ctl status 2>&1 || true
    echo "       请排查日志：journalctl -u emqx -n 100 --no-pager"
    exit 1
  fi
  sleep 2
done
echo "[INFO] EMQX 已就绪：$(emqx ctl status 2>/dev/null || true)"

# ------------------------------ 安装结果汇总 ---------------------------------
LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
if [ -z "${LOCAL_IP}" ]; then
  LOCAL_IP="127.0.0.1"
fi

echo "=============================================================="
echo "[INFO] EMQX ${EMQX_VER} 裸机单机安装完成！"
echo "[INFO] Dashboard 控制台：http://${LOCAL_IP}:18083"
echo "[INFO] 默认账号：admin / public（首次登录将被强制修改密码）"
echo "[INFO] 服务管理：systemctl status|start|stop|restart emqx"
echo "[INFO] 客户端接入：MQTT 1883 | MQTT/TLS 8883 | WS 8083 | WSS 8084"
echo "[INFO] 连通性验证：mosquitto_pub -h ${LOCAL_IP} -p 1883 -t t/test -m hello"
echo "[INFO] 提示：如需远程访问，请放行防火墙端口，例如："
echo "       CentOS: firewall-cmd --permanent --add-port=1883/tcp --add-port=18083/tcp && firewall-cmd --reload"
echo "       Ubuntu : ufw allow 1883/tcp && ufw allow 18083/tcp"
echo "=============================================================="
