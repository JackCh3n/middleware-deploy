# Memcached 方案 ARM64 测试报告（10.192.135.51 · 麒麟 V10）

> 测试时间: 2026-10-30
> 结论: **02-docker 与 03-cluster 两个 Docker 形态在 aarch64 信创环境全部测试通过**；
> x86（108）测试见 [`memcached-test-report.md`](memcached-test-report.md)。
> 离线安装与跨架构构建步骤见 [`arm-offline-deploy.md`](arm-offline-deploy.md)。

## 1. 测试环境

| 项目 | 值 |
|---|---|
| 测试机 | 10.192.135.51（ARM 国产化服务器） |
| 操作系统 | 银河麒麟高级服务器操作系统 V10 (Lance)，aarch64 |
| 内核 | 4.19.90-52.39.v2207.ky10.aarch64 |
| CPU | Kunpeng-920 |
| **页大小** | **65536（64KB）** —— ARM 典型大页环境 |
| 内存 / 磁盘 | 7.9Gi；`/` 59G（剩余 45G） |
| cgroup | **v1**（cgroupfs driver） |
| SELinux / firewalld | Disabled / inactive |
| Docker | **28.5.1（静态二进制安装）**，Compose **V5.6.1** |
| 网络 | **无外网**；仅内网 Kylin yum 源（10.8.21.25）可达 |
| 账号 | root |

> 该机原本没有任何 Docker（Kylin 源只有 `docker-engine 18.09` + `docker-compose 1.22`，
> 不支持本库的 Compose V2 写法），本次按 [`arm-offline-deploy.md`](arm-offline-deploy.md)
> 的静态二进制方案安装，并离线导入 arm64 镜像。

## 2. 测试用例与结果

### 2.1 环境准备（全部通过）

| # | 项目 | 结果 |
|---|---|---|
| 1 | Docker 28.5.1 + Compose V5.6.1 静态安装、systemd 自启 | ✅ `docker version` / `docker compose version` 正常，containerd+docker 均 active |
| 2 | 镜像离线导入（`docker save` on x86 → `docker load` on ARM） | ✅ `memcached:1.6-alpine`、`ubuntu:22.04`、`memcached:1.6.38-alpine`、`twemproxy-arm64:0.5` 全部 arm64 |
| 3 | 64KB 页下 memcached 运行 | ✅ `memcached 1.6.45` 正常启动（memcached 不依赖 jemalloc，大页无影响） |
| 4 | cgroup v1 下容器运行 | ✅ `Cgroup Version: 1`，overlay2 正常 |
| 5 | 宿主工具补齐 | ✅ `yum install -y nmap-ncat` 提供 nc（麒麟最小化默认无 nc） |

### 2.2 02-docker（Docker 单机）

| # | 用例 | 命令 | 结果 |
|---|---|---|---|
| 1 | 部署 + healthcheck | `./manage.sh docker deploy` | ✅ healthy，version 1.6.45，limit_maxbytes=1G（-m 1024） |
| 2 | 状态 | `./manage.sh docker status` | ✅ compose ps + 核心 stats |
| 3 | 读写断言 | `./manage.sh docker verify` | ✅ STORED / VALUE 往返 |
| 4 | 文本协议 | set/get/delete | ✅ 全部符合预期 |
| 5 | UDP 禁用 | 容器内 netstat | ✅ 仅 TCP 11211，无 UDP |
| 6 | 重启数据清空 | 写 k1 → restart → get | ✅ miss、curr_items=0 |
| 7 | 清空缓存 | `./manage.sh docker flush -y` | ✅ 走「宿主无 nc → 容器内兜底」分支，flush 生效并归零 |
| 8 | 离线升级 | `./manage.sh docker upgrade 1.6.38-alpine -y` | ✅ **预导入镜像后**升级成功（version 1.6.38），随后回滚 1.6.45 |

> 说明：用例 7 的日志出现 `宿主无 nc，经容器内 nc 直发 flush_all` —— 这是 manage.sh 的
> 降级分支，本次在 ARM 上顺带验证了该分支可用；装 `nmap-ncat` 后即走宿主路径。

### 2.3 03-cluster（twemproxy ×2 + mc ×3）

| # | 用例 | 命令 | 结果 |
|---|---|---|---|
| 1 | arm64 proxy 镜像（buildx+QEMU 于 x86 构建） | `docker buildx build --platform linux/arm64` | ✅ 约 20 分钟构建成功，`Architecture: arm64`，346MB |
| 2 | 五容器启动（`--no-build`） | `docker compose up -d --no-build` | ✅ mc1-3 + twemproxy1/2 全部 healthy |
| 3 | 分片验证 | `bash 03-cluster/verify.sh` | ✅ 20 key 全 STORED，三节点增量合计 20，proxy 读取命中 |
| 4 | 大样本均衡 | 经 proxy 写 1000 key | ✅ 分布 **322 / 353 / 325**（±3%，与 x86 结论一致，`hash: md5` 生效） |
| 5 | 双 proxy 数据视图 | proxy1 写 → proxy2 读 | ✅ `get arm42` 经 22122 命中 |
| 6 | 集群状态 | `./manage.sh cluster status` | ✅ 三节点 stats + 双 proxy + proxy1 JSON stats |
| 7 | 节点摘除 | `./manage.sh cluster drain mc2 -y` | ✅ 摘除期写 60 key：mc1 +29 / mc3 +31 / **mc2 增量 0** |
| 8 | 节点回归 | `./manage.sh cluster undrain mc2` | ✅ mc2 重新接流（30 key：mc1+11 / mc2+10 / mc3+9） |
| 9 | 清空集群 | `./manage.sh cluster flush -y` | ✅ 逐节点 flush_all 返回 OK，三节点归零 |
| 10 | proxy1 自身 stats | `nc 127.0.0.1 22222` | ✅ JSON 正常返回（`server_ejects: 0`） |

## 3. ARM 与 x86 结果对比

| 项目 | x86（10.24.36.108 / Debian 12） | ARM64（10.192.135.51 / 麒麟 V10） |
|---|---|---|
| Docker | 28.5.2（发行版包） | 28.5.1（静态二进制） |
| Compose | v2.40.3 | v5.6.1 |
| memcached 版本 | 1.6.45 | 1.6.45 |
| 1000 key 分布 | 320 / 345 / 335 | 322 / 353 / 325 |
| drain 摘除正确性 | ✅ mc2 增量 0 | ✅ mc2 增量 0 |
| flush 归零 | ✅ | ✅（宿主 nc 路径 + 容器内兜底路径都验证过） |
| 升级 | ✅（在线拉取） | ✅（**预导入镜像**后离线升级） |
| 结论差异 | 无行为差异；仅部署前置（离线镜像准备）不同 | |

## 4. 本次 ARM 测试新增发现

1. **Kylin 源里的 Docker 版本不可用**：只有 `docker-engine 18.09` + `docker-compose 1.22(v1)`，
   与本库的 Compose V2 写法不兼容 → 必须走静态二进制安装（已整理为
   [`arm-offline-deploy.md`](arm-offline-deploy.md)）。
2. **`docker compose up -d --build` 在离线目标机不可用**：原 Dockerfile 依赖
   `apt-get` + `git clone`；离线须先在联网机器跨架构构建好镜像，目标机用 `--no-build`。
   `manage.sh cluster deploy` 内部是 `--build`，离线场景需手工执行 `--no-build`（已在文档注明）。
3. **升级动作依赖镜像可得性**：`docker upgrade` / `cluster upgrade` 会拉取新镜像，
   离线须先导入；实测预导入 `1.6.38-alpine` 后升级正常。
4. **麒麟最小化缺 nc**：`verify.sh` 与部分 stats 采集需要宿主 nc，需 `yum install -y nmap-ncat`。
5. **64KB 页不影响 memcached**：与参考项目 `redis-docker-build` 中 Redis + jemalloc 的
   大页陷阱不同，memcached 官方镜像在 64KB 页机器上开箱可用。

## 5. 遗留事项

- ARM 机型下 `01-standalone`（裸机 systemd）与 `docker compose` 在线路径未测（无外网）。
- 其余中间件（Redis/Nginx/MQTT/MySQL/Oracle）的 ARM 形态尚未测试；
  Redis 若走本库 `01-standalone` 源码编译路线，需按 `redis-docker-build` 的做法处理
  jemalloc 64KB 页问题（`--with-lg-page=16` 或 `--malloc libc`），否则会在本机启动失败。
- 测试完成后 51 上保留 03-cluster 运行（5 容器 healthy，数据已 flush），02-docker 已停止
  （两者争用宿主 11211）。
