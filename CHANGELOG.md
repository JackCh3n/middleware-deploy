# Changelog

本项目的版本记录，遵循 [SemVer](https://semver.org/lang/zh-CN/)。
版本号唯一来源为根目录 `VERSION` 文件，git tag `vX.Y.Z` 与其保持一致，发布后不可移动。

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
