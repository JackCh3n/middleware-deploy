# Changelog

本项目的版本记录，遵循 [SemVer](https://semver.org/lang/zh-CN/)。
版本号唯一来源为根目录 `VERSION` 文件，git tag `vX.Y.Z` 与其保持一致，发布后不可移动。

## [0.3.0] - 2026-12-25

### Added
- **Redis 密码全生命周期管理（五种形态）**：
  - 部署默认生成 20 位随机密码并打印，支持 `REDIS_PASS` 环境变量指定；重复部署/升级沿用已有密码；
  - `redis/manage.sh` 新增 `show-password`（读取并显示当前密码）、`change-password [新密码]`（验证旧密码后修改；standalone/cluster/cluster-binary 与 03-sentinel Docker 形态通过 `CONFIG SET` 在线生效，哨兵同步 `masterauth` 与全部哨兵 `auth-pass`；docker 单容器更新 `.env` 后重建；裸机 `/etc/redis` 哨兵布局见下）、`reset-password [新密码]`（忘记旧密码时不校验旧密码，重写配置/凭据并重启；省略新密码自动随机生成，支持 `-y` 免确认）；`cluster` 与 `cluster-binary` 均支持，裸机集群三台需依次执行相同操作/新密码；
  - `02-docker` 新增 `deploy.sh` 并生成 0600 `.env`（compose 通过 `--requirepass ${REDIS_PASS}` 注入，缺失 `.env` 拒绝启动）；`03-sentinel/deploy.sh` 与 `04-cluster/gen-configs.sh`/`create-cluster.sh` 生成随机或指定密码并写入 `conf/`；`05-cluster-binary/install-redis-node.sh` 首次安装自动生成随机密码并提示其余节点传入同一密码；
  - 密码落盘到 0600 凭据文件/生成配置，`02-docker/.env`、`03-sentinel/conf/`、`04-cluster/conf/` 加入 `.gitignore`；Compose healthcheck 改为从挂载配置读取 `requirepass`；`01-standalone` 与 `05-cluster-binary` 的 systemd 单元移除写死的 `ExecStop` 密码/EnvironmentFile，改由 SIGTERM 优雅落盘；
  - `redis/manage.sh standalone` 自动探测安装布局：兼容 `redis-docker-build` 产物包的 `/etc/redis/redis.conf` + `/usr/local/bin/redis-cli` + `/var/lib/redis` 扁平布局（其密码查看/修改/重置与 status/verify/backup 可用，upgrade 明确拒绝并提示使用原包 `install.sh`）；新密码允许字符集增加 `?`（如 `inspur2022A?`），并修复 `manage.sh` 在密码校验失败时错误信息被命令替换吞掉、静默退出的问题；
  - `redis/manage.sh sentinel` 自动探测 `redis-docker-build/deploy-node.sh` 的 `/etc/redis` 裸机主从+哨兵布局（`/etc/redis/redis.conf` + `/etc/redis/sentinel.conf` + `redis.service`/`redis-sentinel.service`）：`show-password` 分别显示数据节点密码、哨兵 `auth-pass` 与哨兵自身 `requirepass`；`change-password`/`reset-password` 需三台先停 `redis-sentinel`（脚本检查本机 unit 与 known-sentinel 对端端口）并显式传入同一新密码，本机备份 `*.bak-*` 后更新两份配置（同步更新 Redis Sentinel 自动写入的 `user default ... #<密码哈希>` ACL 行，避免启动时覆盖 `requirepass`）并重启 `redis.service`（哨兵保持停止，三台完成后逐台启动再 `verify`）；同时 `standalone change-password|reset-password` 在检测到 `/etc/redis/sentinel.conf` 时拒绝执行，避免误操作；`status`/`verify` 在本机哨兵返回 `NOAUTH`/`WRONGPASS` 时输出认证诊断并提示排查 ACL 哈希/重启哨兵；`show-password` 检测并警告 `user default` ACL 哈希与 `requirepass` 不一致；配置文件改密时合并同一字段的重复行（避免旧 `requirepass` 残留）。
- **新增 Kafka 方案（Apache Kafka 4.4.0，KRaft，无 ZooKeeper）**：
  - `kafka/01-standalone`（裸机单机）：CentOS/Ubuntu 双分支、systemd、本地包优先 + 内置 SHA256 校验；系统 Java 缺失或 < 17 时自动安装 Temurin JDK 21 到 `/opt/java/temurin-21`（离线包优先）；首次使用动态 quorum `kafka-storage.sh format --standalone`，已有 `meta.properties` 跳过格式化并保留数据；末尾自动验证版本 / metadata quorum / topic 创建-produce-consume-删除。
  - `kafka/02-docker`（Docker 单机）：`apache/kafka:4.4.0` 固定镜像，静态 voters（`1@localhost:9093`）与固定 `CLUSTER_ID`，卷 `kafka-data`，端口 9092，healthcheck 使用 `kafka-cluster.sh cluster-id`。
  - `kafka/03-cluster`（3 节点集群）：`kafka1`/`kafka2`/`kafka3` combined 集群，网络 `kafka-cluster-net`，宿主端口 9092/9094/9096，容器内 INTERNAL 29092 / CONTROLLER 9093；默认副本因子 3、min.insync.replicas 2；`deploy.sh` 等待 3 容器 healthy + 3 voter + 3 broker 未 fenced 并调用 `verify.sh`（3 分区 3 副本 ISR=3、跨节点读写），含 `stop-all.sh`。
  - `kafka/manage.sh`：`single|docker|cluster` 的 deploy/status/start/stop/restart/verify/upgrade；`cluster node-stop/node-start` 故障演练；docker/cluster 升级要求本地目标镜像并逐节点滚动重建（备份 compose）；single upgrade 仅打印手动步骤。
- **新增 Elasticsearch 方案（9.6.0）**：
  - `elasticsearch/01-standalone`（裸机单机）：官方 tarball（自带 JDK）+ systemd 非 root 用户 `elasticsearch`，配置 `/etc/elasticsearch`（`ES_PATH_CONF`、堆参数写入 `jvm.options.d/heap.options`），内置 SHA512 校验与离线包优先；自动检查并持久化 `vm.max_map_count=262144`；索引建/写/读/删验证。
  - `elasticsearch/02-docker`（Docker 单机）：`docker.elastic.co/elasticsearch/elasticsearch:9.6.0`，容器名/主机名 `elasticsearch`，显式网络 `es-net` 与卷 `es-data`，端口 9200，curl `_cluster/health` healthcheck；默认关闭 security/enrollment/ML/GeoIP（仅内网演练）。
  - `elasticsearch/03-cluster`（3 节点集群）：`es1`/`es2`/`es3`，网络 `es-cluster-net`，宿主端口 9200/9202/9204，`discovery.seed_hosts` / `cluster.initial_master_nodes`；`deploy.sh` + `verify.sh` 校验 3 节点、3 主分片 1 副本索引 health green、6 个 STARTED 分片、跨节点读写与清理，含 `stop-all.sh`。
  - `elasticsearch/manage.sh`：`single|docker|cluster` 的 deploy/status/start/stop/restart/verify/upgrade、`cluster node-stop/node-start`、逐节点滚动升级；Docker 入口自动检查/设置 `vm.max_map_count`。
- **新增 Kibana 方案（9.6.0，仅 Docker）**：`kibana/02-docker` 使用 `docker.elastic.co/kibana/kibana:9.6.0`，容器名 `kibana`，外部网络 `es-net`（依赖 ES 单机 Docker），端口 5601，healthcheck 校验 `/api/status` 的 `"level":"available"`；`kibana/manage.sh` 支持 `docker deploy/status/start/stop/restart/verify/upgrade`（检查 `es-net`、本地镜像、备份 compose）。
- **统一入口与文档**：根 `manage.sh` 纳入 `kafka`、`elasticsearch`（支持别名 `es`）、`kibana`；更新根 `README.md`、`docs/port-plan.md`（Kafka/ES/Kibana 端口与安全红线第 6 条）、`docs/server-plan.md`（机器分配/最低机器数/资源基线）。
- **真机测试报告**：新增 `docs/kafka-es-kibana-test-report.md`（100/101 CentOS 7.9 离线验证 Kafka / Elasticsearch / Kibana 全形态）。
- **MySQL 5.7.44 aarch64 源码构建流水线**：新增 `scripts/build-mysql-5.7.44-aarch64.sh`（固化 `mysql/01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md` 已验证的依赖安装、源码 MD5 校验、prctl 补丁、CMake 编译与安装流程，并增加初始化/启动/建库建表读写/关闭冒烟测试与 `mysql-5.7.44-linux-aarch64.tar.gz` + `SHA256SUMS` 打包）；新增 GitHub Actions `.github/workflows/mysql-5.7.44-aarch64.yml`（`ubuntu-24.04-arm` 上以 AlmaLinux 8.10 aarch64 容器构建，手动触发可发布 Release `mysql-5.7.44-aarch64`）与 CNB `mysql-5-7-44-aarch64-binaries` 流水线（`cnb:arch:arm64:v8` 节点构建并上传 commit 附件）；同步更新 Kylin 编译文档第 0 节与 MySQL/根 README。

### Fixed
- **Redis standalone（`redis-docker-build` 扁平布局）启动/改密诊断**：旧版产物包 `install.sh` 可能在 chown 之后以 root:root 0640 安装 `/etc/redis/redis.conf`，导致 `redis.service`（User=redis）启动报 `can't open config file '/etc/redis/redis.conf': Permission denied`；`manage.sh standalone change-password/reset-password` 现会在服务未运行时检查 redis 用户读取权限并提示 `chown redis:redis ... && chmod 0640 ...` 修复命令，`manage.sh standalone start|stop|restart` 现检查 systemctl 返回值并输出排查提示；`start|restart` 会在调用 `systemctl` 前预检旧版 unit `Type=notify` 与本项目默认 `USE_SYSTEMD=no` 构建（读取 `/etc/redis/BUILD-INFO.txt`）不匹配问题，提前中止并给出修复命令（避免等待约 90 秒超时），同时避免误报自行以 `--systemd yes` 构建的二进制；`redis/README.md` 同步更新旧版产物包权限、`ExecStop` 占位变量、示例配置 `bind 127.0.0.1 192.168.1.10` 占位 IP、`Type=notify` 90 秒超时处理方式，并说明新版 `redis-docker-build` 脚本/模板已修复且产物包自带 `manage.sh`（与本项目 `manage.sh` 语义一致，可按需任选）。
- **Kafka 裸机 systemd 停止状态**：Kafka 4.x 收到 SIGTERM 后以退出码 143 结束，原 `kafka.service` 无 `SuccessExitStatus`，`systemctl stop kafka` 后单元变为 `failed`；新增 `SuccessExitStatus=143`，停止后为 `inactive`。
- **Kafka 集群 quorum voter 计数**：Kafka 4.4 `CurrentVoters` 输出为带 `"id"` 的 JSON 数组，原按数字个数统计会把主机名 `kafka1/2/3` 与端口 `9093` 也计入（集群误判为 9 个 voter，部署等待超时）；改为按 `"id"` 精确计数，`deploy.sh`/`verify.sh`/`manage.sh` 集群就绪判断通过。
- **Elasticsearch 裸机启动 keystore 权限**：ES 9.x 首次启动若配置目录缺少 `elasticsearch.keystore` 会尝试创建临时文件，而配置目录 `root:elasticsearch 0750` 对 `elasticsearch` 用户不可写，导致 systemd 启动报 `exit code 78`；安装脚本已以 `elasticsearch` 用户预创建 `elasticsearch.keystore`（`0660`）并保持配置目录 `0750`，启动与验证通过。
- **Elasticsearch 裸机 systemd 停止状态**：ES 停止时主进程以 143 退出，原单元缺少 `SuccessExitStatus`，`systemctl stop elasticsearch` 后变为 `failed`；新增 `SuccessExitStatus=143`，停止后为 `inactive`。
- **Compose 项目名冲突（ES + Kibana orphan 警告）**：各中间件 `02-docker`/`03-cluster` 目录 basename 相同，Compose 默认项目名相同，ES 单机与 Kibana 同机部署时 Kibana 输出 `Found orphan containers ([elasticsearch]) for this project`；5 个新 compose 顶层显式固定 `name:`（`es-single`/`es-cluster`/`kibana`/`kafka-single`/`kafka-cluster`），实测 `docker compose ls` 项目独立、无 orphan 警告，Kibana `down -v` 不影响 ES 容器、`es-data` 与 `es-net`。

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
