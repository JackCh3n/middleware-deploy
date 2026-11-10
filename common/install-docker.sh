#!/usr/bin/env bash
# =====================================================================
# 公共前置脚本：一键安装 Docker Engine + Docker Compose 插件
# 适用：CentOS 7/8/9、Rocky/Alma 8/9、Ubuntu 20.04/22.04（root 执行）
# 用法：
#   bash install-docker.sh            # 安装并运行 hello-world 自检
#   bash install-docker.sh --no-test  # 安装但跳过自检（离线/内网环境）
# 说明：
#   - 国内网络建议先在下方配置镜像加速地址 MIRROR_URL
#   - 重复执行安全（幂等），已安装的包会跳过或升级
#   - 【信创 / ARM64 / 离线环境】本脚本走 docker-ce 官方源，要求能访问外网；
#     银河麒麟 V10 / 统信 UOS / openEuler 等离线环境请勿使用本脚本，按
#     docs/arm-offline-deploy.md 用静态二进制 + 镜像离线导入方式安装
#     （麒麟自带源仅 docker-engine 18.09 + docker-compose 1.22，不支持 Compose V2）
# =====================================================================
set -euo pipefail

# ---------- 可修改变量 ----------
MIRROR_URL=""          # 镜像加速地址，如 "https://docker.m.daocloud.io"；留空则不配置
DOCKER_MIRROR_REG="https://mirrors.aliyun.com/docker-ce"   # docker-ce 安装源（apt/yum 共用）
# --------------------------------

info()  { echo "[INFO]  $*"; }
error() { echo "[ERROR] $*"; exit 1; }

[[ $EUID -eq 0 ]] || error "请用 root 执行本脚本（sudo bash install-docker.sh）"

# 跳过自检标志
RUN_TEST=1
[[ "${1:-}" == "--no-test" ]] && RUN_TEST=0

# ---------- 识别发行版 ----------
if [[ -r /etc/os-release ]]; then
    . /etc/os-release
else
    error "无法读取 /etc/os-release，不支持该系统"
fi

DISTRO="${ID:-}"
VERSION="${VERSION_ID:-}"
info "检测到系统：${PRETTY_NAME:-$DISTRO $VERSION}"

install_docker_centos() {
    # 清理可能冲突的旧版本（podman/runc 冲突时可先卸载）
    yum remove -y docker docker-client docker-client-latest docker-common \
        docker-latest docker-latest-logrotate docker-logrotate docker-engine 2>/dev/null || true
    yum install -y yum-utils
    yum-config-manager --add-repo "${DOCKER_MIRROR_REG}/linux/centos/docker-ce.repo"
    yum install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

install_docker_ubuntu() {
    apt-get update
    apt-get install -y ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "${DOCKER_MIRROR_REG}/linux/ubuntu/gpg" | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
${DOCKER_MIRROR_REG}/linux/ubuntu $(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list
    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
}

case "$DISTRO" in
    centos|rhel|rocky|almalinux)
        install_docker_centos
        ;;
    ubuntu|debian)
        install_docker_ubuntu
        ;;
    *)
        error "不支持的发行版：$DISTRO（本脚本支持 CentOS/Rocky/Alma/Ubuntu/Debian）
  信创/离线环境（银河麒麟、统信 UOS、openEuler 等）请改用静态二进制方案，
  详见 docs/arm-offline-deploy.md"
        ;;
esac

# ---------- 配置镜像加速（可选） ----------
mkdir -p /etc/docker
if [[ -n "$MIRROR_URL" ]]; then
    info "配置镜像加速：$MIRROR_URL"
    cat > /etc/docker/daemon.json <<EOF
{
  "registry-mirrors": ["$MIRROR_URL"],
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "3" }
}
EOF
else
    # 不加速也统一日志滚动，防止磁盘被容器日志打满
    cat > /etc/docker/daemon.json <<EOF
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "3" }
}
EOF
fi

# ---------- 启动并自检 ----------
systemctl daemon-reload
systemctl enable --now docker

info "Docker 版本：$(docker --version)"
info "Compose 版本：$(docker compose version)"

if [[ $RUN_TEST -eq 1 ]]; then
    info "拉取 hello-world 自检（内网环境可跳过：--no-test）..."
    if docker run --rm hello-world >/dev/null 2>&1; then
        info "自检通过，Docker 工作正常"
    else
        echo "[WARN]  hello-world 自检失败：多为网络/镜像源问题，请配置 MIRROR_URL 后重试，或直接进入各方案部署"
    fi
else
    info "已跳过 hello-world 自检"
fi

echo
info "Docker 环境就绪。下一步：进入各中间件目录（如 redis/04-cluster）按 README 部署"
