# 信创 / 离线环境部署指南（ARM64 麒麟 · Docker 离线安装）

> 适用场景：**银河麒麟 V10 / openEuler / 统信 UOS / 鲲鹏 920 等 aarch64 信创服务器**，
> 且**不能访问外网**（仅内网 yum 源），需要在本机跑本库的 Docker 形态方案。
>
> 本指南的每一条命令均在 `10.192.135.51`（麒麟 V10 aarch64 / Kunpeng-920）上实测通过，
> 实测结论见 [`memcached-arm-test-report.md`](memcached-arm-test-report.md)。

## 1. 为什么不能直接用 common/install-docker.sh

`common/install-docker.sh` 走的是 docker-ce 官方源（`mirrors.aliyun.com/docker-ce`），要求：

- 能访问 docker-ce 源（离线环境不可用）；
- 发行版是 CentOS/Rocky/Alma/Ubuntu/Debian（麒麟不在列表内）。

麒麟 V10 自带源里只有**很旧的** `docker-engine 18.09` + `docker-compose 1.22(v1)`——
`docker compose`（V2 插件）不存在，而本库所有 Compose 文件都是 V2 写法，直接用 v1 会报错。

因此信创离线环境使用**「静态二进制 + 镜像离线导入」**方案。

## 2. 第一步：准备离线包（在有外网的机器上）

以下在 x86_64 有网机器（如 `10.24.36.108`）执行，**不需要**有 aarch64 机器：

```bash
# 官方下载页/目录（Docker 静态二进制按架构提供 x86_64/aarch64 目录）：
#   https://download.docker.com/linux/static/stable/aarch64/ （本指南使用 ARM64 包）
# Compose V2 官方发布页：https://github.com/docker/compose/releases

# 2.1 Docker 静态包（aarch64）—— 含 dockerd/containerd/runc/ctr 等全部组件
curl -fsSLO https://download.docker.com/linux/static/stable/aarch64/docker-28.5.1.tgz

# 2.2 Compose V2 插件（aarch64，静态 Go 二进制，约 30MB）
#     GitHub 直连不通时用镜像站，例如 ghfast.top / gh-proxy.com
curl -fsSL -o docker-compose-linux-aarch64 \
  https://ghfast.top/https://github.com/docker/compose/releases/latest/download/docker-compose-linux-aarch64

# 2.3 方案所需镜像（在 x86 机器上指定平台拉取即可，无需 ARM 机器）
sudo docker pull --platform linux/arm64 memcached:1.6-alpine
sudo docker pull --platform linux/arm64 ubuntu:22.04          # 03-cluster 的 twemproxy 基础镜像
sudo docker save memcached:1.6-alpine | gzip -1 > memcached-arm64.tar.gz
sudo docker save ubuntu:22.04        | gzip -1 > ubuntu-2204-arm64.tar.gz
```

> **多架构镜像说明**：`memcached:1.6-alpine`、`ubuntu:22.04` 官方均提供 arm64 变体，
> x86 机器上 `--platform linux/arm64` 拉取后 `docker save` 得到的即是 arm64 镜像
> （`docker image inspect` 的 `.Architecture` 为 `arm64`），可直接 `docker load` 到 ARM 机器。

## 3. 第二步：ARM 机器离线安装 Docker + Compose V2

把 2.1~2.3 的文件拷到目标机（如 `/tmp`），然后：

```bash
cd /tmp
tar xzf docker-28.5.1.tgz
cp -f docker/docker docker/dockerd docker/containerd docker/containerd-shim-runc-v2 \
      docker/runc docker/docker-init docker/docker-proxy docker/ctr /usr/bin/
chmod +x /usr/bin/{docker,dockerd,containerd,containerd-shim-runc-v2,runc,docker-init,docker-proxy,ctr}

# Compose V2 插件放到 CLI 插件目录
mkdir -p /usr/local/lib/docker/cli-plugins
cp -f docker-compose-linux-aarch64 /usr/local/lib/docker/cli-plugins/docker-compose
chmod +x /usr/local/lib/docker/cli-plugins/docker-compose

# daemon 配置（日志滚动必须有，否则容器日志可能打满磁盘）
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "3" }
}
EOF
```

创建 systemd 单元（含 containerd）：

```bash
cat > /etc/systemd/system/containerd.service <<'EOF'
[Unit]
Description=containerd container runtime (static build)
After=network.target local-fs.target

[Service]
ExecStartPre=-/sbin/modprobe overlay
ExecStartPre=-/sbin/modprobe br_netfilter
ExecStart=/usr/bin/containerd
Type=notify
Delegate=yes
KillMode=process
Restart=always
RestartSec=5
LimitNPROC=infinity
LimitCORE=infinity
LimitNOFILE=infinity
TasksMax=infinity
OOMScoreAdjust=-999

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/docker.service <<'EOF'
[Unit]
Description=Docker Application Container Engine (static build)
After=network-online.target firewalld.service
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/dockerd --containerd=/run/containerd/containerd.sock
ExecReload=/bin/kill -s HUP $MAINPID
TimeoutStartSec=0
Restart=always
RestartSec=2
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
Delegate=yes
KillMode=process
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now containerd
systemctl enable --now docker
docker --version          # 期望 Docker version 28.5.1
docker compose version    # 期望 Docker Compose version v2.x
```

### 导入镜像

```bash
docker load -i /tmp/memcached-arm64.tar.gz
docker load -i /tmp/ubuntu-2204-arm64.tar.gz
docker run --rm memcached:1.6-alpine memcached --version   # 期望 memcached 1.6.45
```

### 补齐宿主工具（可选但建议）

```bash
# 麒麟 V10 最小化安装常缺 nc，而 03-cluster/verify.sh、方案的文本协议验证都要用它
yum install -y nmap-ncat        # 提供 nc/ncat
```

## 4. 第三步：按方案部署（离线注意点）

### 4.1 02-docker（单机）

```bash
cd <方案目录>/memcached && ./manage.sh docker deploy
```

镜像已本地存在，`docker compose up -d` 不会联网，直接就绪。

### 4.2 03-cluster（twemproxy 分片集群）

离线环境**不能在目标机现场编译** twemproxy——原 `Dockerfile` 需要
`apt-get install build-essential` 和 `git clone github.com`，两者都要外网。
做法是**在有网机器上跨架构构建好 arm64 镜像再导入**：

```bash
# 有网 x86 机器（需 buildx + QEMU arm64）
docker buildx create --use --name armbuild 2>/dev/null || true
docker run --privileged --rm tonistiigi/binfmt --install arm64
docker buildx build --platform linux/arm64 -t twemproxy-arm64:0.5 --load <03-cluster 目录>
docker save twemproxy-arm64:0.5 | gzip -1 > twemproxy-arm64.tar.gz
```

目标机上导入并按 compose 期望的名字打标签，然后 **`--no-build`** 启动：

```bash
docker load -i twemproxy-arm64.tar.gz
docker tag twemproxy-arm64:0.5 03-cluster-twemproxy1:latest
docker tag twemproxy-arm64:0.5 03-cluster-twemproxy2:latest
cd 03-cluster && docker compose up -d --no-build
```

> `docker compose up -d --build` 在离线目标机会卡在 `apt-get update` 失败；
> `manage.sh cluster deploy` 内部就是 `--build`，离线时请手工用上面的 `--no-build` 启动。

### 4.3 升级（upgrade）

`manage.sh docker upgrade <tag>` / `cluster upgrade <tag>` 会拉取新镜像，
**离线环境必须先在有网机器上 `pull --platform linux/arm64` + `save` + 导入**，
再执行升级；否则会因拉取失败而中止。集群的 `cluster upgrade` 还会
`build --no-cache` 重建 proxy 镜像，离线时同样需先把 proxy 镜像备好。

## 5. 构建耗时的现实预期（QEMU 跨架构 vs 原生）

| 方式 | 说明 | 实测耗时 |
|---|---|---|
| x86 机器 buildx + QEMU 构建 arm64 twemproxy 镜像 | 无需 ARM 机器，`apt` + `autoreconf` + `make` 全程模拟执行 | **约 20 分钟**（其中 apt 约 10 分钟、configure 约 9 分钟、编译约 4 分钟） |
| ARM 机器原生编译 | 麒麟自带 gcc 7.3 + 内网源安装 autoconf/automake/libtool，源码在宿主编译后塞进镜像 | 数分钟，但需额外维护一套离线 Dockerfile |

> 参考项目 `redis-docker-build` 的 `build-native.sh` 走的就是「目标机原生编译」路线，
> 适用于需要与本机 glibc/OpenSSL 完全一致的场景；本项目 Docker 形态的镜像不涉及该问题
> （静态包 + 官方基础镜像），因此优先用 QEMU 跨架构构建，产物与 x86 完全同源。

## 6. ARM64 特有坑位（实测结论）

| 坑 | 是否会踩到 | 说明 |
|---|---|---|
| **64KB 页 + jemalloc** | ❌ 不会 | memcached 不用 jemalloc，官方镜像在 64KB 页机器上直接可跑。该坑主要影响**自编译**的 Redis（见 `redis-docker-build` 的 `--with-lg-page=16`） |
| **cgroup v1** | ✅ 可用 | 麒麟 V10 内核 4.19 为 cgroup v1，Docker 28.5.1 正常运行（`Cgroup Version: 1`） |
| **镜像架构不匹配** | ✅ 需注意 | 一律 `--platform linux/arm64` 拉取/构建，导入后用 `docker image inspect --format '{{.Architecture}}'` 核对 |
| **缺 nc** | ✅ 需注意 | 麒麟最小化无 nc，`yum install -y nmap-ncat` |
| **SELinux / firewalld** | ⚠️ 视情况 | 实测麒麟该机 SELinux=Disabled、firewalld=inactive；若开启需放行 11211-11213/22121-22123 并按需 `setsebool` |
