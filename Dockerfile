# 中间件部署方案库 运维工具箱镜像
# 镜像内包含全部部署脚本 / manage.sh / 文档，用于分发与在容器内查看、生成命令；
# 实际部署仍通过宿主机执行各中间件 manage.sh（或在宿主机 docker compose 部署）。
FROM alpine:3.20

LABEL org.opencontainers.image.title="middleware-deploy" \
      org.opencontainers.image.description="Redis/Nginx/MQTT/MySQL/Oracle/Memcached/etcd/MinIO 部署方案库" \
      org.opencontainers.image.licenses="MIT"

RUN apk add --no-cache \
      bash \
      ca-certificates \
      coreutils \
      curl \
      git \
      gzip \
      jq \
      openssh-client \
      tar

WORKDIR /opt/middleware-deploy
COPY . /opt/middleware-deploy

RUN chmod +x manage.sh \
             */manage.sh \
             */01-standalone/*.sh \
             */02-docker/*.sh \
             */03-*/*.sh \
             scripts/*.sh 2>/dev/null || true

CMD ["/bin/bash"]
