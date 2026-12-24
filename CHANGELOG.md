# Changelog

本项目的版本记录，遵循 [SemVer](https://semver.org/lang/zh-CN/)。
版本号唯一来源为根目录 `VERSION` 文件，git tag `vX.Y.Z` 与其保持一致，发布后不可移动。

## [0.2.0] - 2026-12-24

### Added
- **新增 etcd 方案**：`etcd/01-standalone`（v3.7.5 二进制 + systemd）、`etcd/02-docker`（单机容器）、
  `etcd/03-cluster`（3 节点 Raft 静态集群，含 deploy/verify/stop-all）及 `etcd/manage.sh` 统一运维入口。
- **新增 MinIO 方案**：`minio/01-standalone`、`minio/02-docker`（源码构建镜像 `minio/minio:RELEASE.2025-10-15T17-29-55Z`）、
  `minio/03-cluster`（4 节点 Erasure Coding 分布式集群）及 `minio/manage.sh` 统一运维入口。
  社区版已改为 source-only 分发（dl.min.io 410、官方镜像不再提供），提供固定 tag 源码构建 Dockerfile/脚本与离线导入流程。
- **版本升级同步**：Redis 7.2.5 → **8.12.2**（源码仅编译核心 `make -C src`，避开随包模块的 Rust 依赖）；
  Nginx 1.26.3 → **1.30.9**（stable，镜像固定 `nginx:1.30.9-alpine`）；
  MySQL 8.0 → **8.4 LTS（8.4.13）**（EL7/Ubuntu 20.04 保留 8.0 兼容分支，适配 8.4 复制语法与半同步命名）；
  EMQX 5.8.3 → **5.8.9**（5.x 开源版最新稳定版；6.x 为 Enterprise）；Memcached 镜像固定 **1.6.47**。
- **工程化**：新增 GitHub Actions（`.github/workflows/ci.yml`）与 CNB 流水线（`.cnb.yml`）、
  本地共用脚本 `scripts/ci-validate.sh` / `scripts/ci-release.sh`、工具箱镜像 `Dockerfile`；
  VERSION 变化自动打 tag、发 Release（tar.gz + sha256）并推送 `sha-<7位>/latest/semver` 三标签镜像。
- **真机测试报告**：`docs/etcd-minio-test-report.md`（100/101/102 CentOS 7.9 离线验证）。

### Changed
- **EMQX 裸机安装源**：改用官方现行 `packagecloud.io/emqx/emqx` 源（旧 `repos.emqx.io/emqx-ce` 已停止更新）。
- **MySQL 8.4 兼容**：`SHOW BINARY LOG STATUS`、`Seconds_Behind_Source`、`semisync_source/replica.so` 等 8.4 语法与半同步命名适配。

## [0.1.2] - 2026-10-31

### Fixed
- **MySQL 03-master-slave**：从库 `my.cnf` 移除 `super_read_only = ON`（该参数没有账户管理语句豁免，
  会阻断官方 `mysql:8.0` 镜像首次初始化，报 `ERROR 1290 (HY000)`，root 密码设置失败、从库无法登录）。
- **MySQL 编排**：`setup-replication.sh` 与 `manage.sh`（docker/ms 两个 deploy 路径）启动前统一
  `chmod 644 conf/*.my.cnf`（MySQL 8.0 直接忽略全局可写配置文件，导致 `server-id`/`gtid_mode`/`read_only`
  全部不生效，复制搭建失败）。

## [0.1.1] - 2026-10-30

### Fixed
- **memcached manage.sh**：memcached 文本协议响应以 `\r\n` 结尾，`awk` 取出的数值尾部带 `\r`，
  进入 `$((...))` 算术运算报 `invalid arithmetic operator`（影响 `docker flush` 校验与集群 stats 求和）。
  解析前统一 `tr -d '\r'`。
- **memcached 03-cluster**：`nutcracker.yml` 的 `hash: ketama` 为非法配置（ketama 是 `distribution`
  的取值，proxy 直接拒绝启动）；且 twemproxy 的 `fnv1a_64` 实现因 uint32 截断 64 位 FNV 常量而严重劣化
  （实测 1000 key 分布 499/301/200 → 改 `hash: md5` 后 320/345/335）。
- **memcached 03-cluster**：twemproxy 自身 stats 是 JSON 且监听在独立 stats 端口（连接即返回），
  数据端口不响应 `stats`；compose 映射 `22222`/`22223`，`proxy_stats()` 改走 stats 端口；
  `cluster flush` 移除经 proxy 发送 `flush_all` 的无效路径（数据端口不转发该命令）。
- **memcached 03-cluster verify.sh**：改为基线增量校验（支持非空库），key 加时间戳保证唯一。

## [0.1.0] - 2026-10-30

### Added
- 初始方案库：**Redis / Nginx / MQTT(EMQX) / MySQL / Oracle / Memcached** 六中间件，
  每个中间件按 `01-standalone`（裸机）/ `02-docker`（Docker 单机）/ `03-cluster|ha|sentinel|dataguard`
  （集群或高可用）三形态组织，含构建、启动、验证与故障演练脚本。
- 根目录 `manage.sh` 统一运维入口（deploy/status/start/stop/restart/stats/flush/upgrade/verify 等动作）。
- `docs/server-plan.md` 服务器规划与 `docs/port-plan.md` 端口规划。
