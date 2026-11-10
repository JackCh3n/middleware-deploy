# ============================================================
# twemproxy(nutcracker) 源码编译镜像
#
# 说明:
#   - 需要联网构建: 从 GitHub 拉取 twitter/twemproxy 源码现场编译，
#     内网环境请先在有网机器 docker build 后导出镜像（docker save/load）
#   - 运行配置 /etc/nutcracker.yml 由 docker-compose 挂载注入，
#     镜像本身不含任何配置
#   - nutcracker 编译产物安装到 /usr/local/sbin/nutcracker，
#     容器默认 PATH 已包含 /usr/local/sbin
#   - stats 监控端口默认 22222（详见本目录 README.md 生产要点）
# ============================================================
FROM ubuntu:22.04

# 安装编译工具链（--no-install-recommends 精简依赖；ca-certificates 保证 git 走 https）
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential autoconf automake libtool git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# 拉取源码并编译安装 nutcracker，编译完成后清理源码减小镜像体积
RUN git clone https://github.com/twitter/twemproxy.git /tmp/twemproxy \
    && cd /tmp/twemproxy \
    && autoreconf -fi \
    && ./configure \
    && make -j"$(nproc)" \
    && make install \
    && rm -rf /tmp/twemproxy

# 对外服务端口 22121，与 nutcracker.yml 中 listen 保持一致
EXPOSE 22121

# 启动 nutcracker；配置文件路径由 CMD 指定，内容来自 compose 挂载
ENTRYPOINT ["nutcracker"]
CMD ["-c", "/etc/nutcracker.yml"]
