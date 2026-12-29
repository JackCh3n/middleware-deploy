# MySQL 8.4 LTS / 5.7.44 兼容分支裸机单机形态（01-standalone）

本目录提供 MySQL 在 Linux 裸机上的单机安装脚本与生产调优配置：默认通过 MySQL 官方 YUM/APT 软件源安装 **MySQL 8.4 LTS（8.4.13）** 的 `mysql-community-server`（EL7 与 Ubuntu 20.04 自动回退到 MySQL 8.0 兼容分支），并可通过 `MYSQL_VERSION=5.7.44` 安装 **MySQL 5.7.44 兼容分支**（5.7 最终版，2023-10-31 已 EOL；仅 EL7 x86_64 官方 YUM 源），由 systemd 托管（EL/Kylin 服务名 `mysqld`，Ubuntu 服务名 `mysql`）。

- 默认版本基线：**MySQL 8.4 LTS（当前 8.4.13）**
- 可选兼容分支：**MySQL 5.7.44（`MYSQL_VERSION=5.7.44`，仅 EL7 x86_64 自动安装）**
- 官方下载页：`https://dev.mysql.com/downloads/mysql/`
- 官方仓库页面：
  - YUM 仓库：`https://dev.mysql.com/downloads/repo/yum/`
  - APT 仓库：`https://dev.mysql.com/downloads/repo/apt/`
- 官方 Linux Generic 通用包（**同时提供 x86_64 与 ARM64/aarch64**；需 glibc 2.28+）：

| 架构 | 文件名 | 官方直链 | 大小 | MD5（官方 `.md5`） |
| --- | --- | --- | --- | --- |
| x86_64 | `mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz` | `834,116,500` 字节 | `a9df9b2879009eb0bfdb9ece3315a3b1` |
| ARM64（aarch64） | `mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` | `823,781,920` 字节 | `93961907cdc7b106e5082399ce13ad54` |

> 校验文件示例：`https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-8.4.13-linux-glibc2.28-x86_64.tar.xz.md5`（aarch64 包同理为 `.tar.xz.md5`）。  
> 注：Linux Generic 包与脚本当前自动使用的官方 YUM/APT 源是两种安装途径；本目录 `install-mysql.sh` 使用官方软件源安装服务端，不使用 Generic tarball 自动解压安装；离线且无本地 MySQL 源时可在目标机手工解压部署 Generic 包（参考官方文档）后再用本目录配置/验证，或提前准备内网镜像源/已安装服务端。

**MySQL 5.7.44 官方 Generic 包（仅 x86_64，glibc 2.12+；无 aarch64 通用包）**：

| 架构 | 文件名 | 官方直链 | 大小 | MD5（官方 `.md5`） |
| --- | --- | --- | --- | --- |
| x86_64 | `mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz` | `https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz` | `694,785,800` 字节 | `d7c8436bbf456e9a4398011a0c52bc40` |

> 校验文件：`https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz.md5`。
> 5.7 官方 APT 仓库仅支持 Ubuntu bionic 且止步 5.7.42，不提供 5.7.44；EL8/EL9/Ubuntu/Kylin（非显式 EL7 尝试）请使用 Docker 形态 `mysql:5.7.44`（架构以 `docker manifest inspect mysql:5.7.44` 为准）或手工部署上述 Generic 包。
>
> **银河麒麟 V10 aarch64 等 ARM64 环境**：官方无 5.7.44 aarch64 二进制包，详见 [`mysql-5.7.44-kylin-v10-aarch64-source-build.md`](mysql-5.7.44-kylin-v10-aarch64-source-build.md)（Kylin V10 aarch64 64KB 页实测）。除本机按文档源码编译外，仓库 CI 已将该流程固化为构建脚本 [`scripts/build-mysql-5.7.44-aarch64.sh`](../../scripts/build-mysql-5.7.44-aarch64.sh)：GitHub Actions（`.github/workflows/mysql-5.7.44-aarch64.yml`，手动触发可发布 Release `mysql-5.7.44-aarch64` / Actions 制品）与 CNB（`mysql-5-7-44-aarch64-binaries` arm64 节点，commit 附件）会产出 `mysql-5.7.44-linux-aarch64.tar.gz`，可免编译直接解压到 `/data/mysql/5.7.44/mysql` 后按文档第 8~10 节部署。

### 官方源地址与架构支持

| 项目 | 地址 / 说明 |
| --- | --- |
| MySQL 8.4 社区源 RPM（EL8） | `https://dev.mysql.com/get/mysql84-community-release-el8-3.noarch.rpm` |
| MySQL 8.4 社区源 RPM（EL9） | `https://dev.mysql.com/get/mysql84-community-release-el9-4.noarch.rpm` |
| MySQL 8.0 社区源 RPM（EL7 兼容分支，已 EOL） | `https://dev.mysql.com/get/mysql80-community-release-el7-11.noarch.rpm` |
| MySQL 5.7 社区源 RPM（EL7 x86_64，5.7.44 兼容分支，已 EOL） | `https://dev.mysql.com/get/mysql57-community-release-el7-11.noarch.rpm` |
| YUM 8.4 仓库 | `https://repo.mysql.com/yum/mysql-8.4-community/el/8/`、`.../el/9/`（均有 `x86_64/` 与 `aarch64/` 子目录；Kylin V10 默认用 `el/8`） |
| YUM 5.7 仓库 | `https://repo.mysql.com/yum/mysql-5.7-community/el/7/x86_64/`（仅 EL7 x86_64，最终版 `5.7.44-1.el7`） |
| APT GPG 公钥 | `https://repo.mysql.com/RPM-GPG-KEY-mysql-2025` |
| APT 8.4 仓库 | `https://repo.mysql.com/apt/ubuntu`（`jammy`/`noble` 的 `mysql-8.4-lts` 组件；当前仅提供 `amd64` 包，`binary-arm64` 不存在） |
| Ubuntu 22.04/24.04 ARM64 | 官方 APT 仓库未提供 aarch64 包，脚本检测到 Ubuntu ARM64 会明确报错；请使用上表 `mysql-8.4.13-linux-glibc2.28-aarch64.tar.xz` 手动部署，或改用 EL8/EL9 aarch64 官方 YUM 源 |
| EL8/EL9 ARM64、Kylin V10 ARM64 | 官方 YUM 仓库提供 aarch64 包，本脚本可直接安装（Kylin V10 默认 `el/8`，可用 `MYSQL_EL_REPO_MAJOR=7\|8\|9` 调整） |

## 1. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-mysql.sh` | 裸机单机安装脚本：OS/依赖检查 → 安装 MySQL 社区源/发行版包 → 备份并安装 `my.cnf` → 启动并设置 root 密码 → 验证 `mysqladmin ping` |
| `my.cnf` | 生产调优配置模板（按 8G 内存规划：utf8mb4、max_connections、InnoDB buffer pool 4G、GTID/binlog、慢查询等）；CentOS/Kylin 安装到 `/etc/my.cnf`，Ubuntu 安装到 `/etc/mysql/mysql.conf.d/zz-middleware.cnf` |
| `mysql-5.7.44-kylin-v10-aarch64-source-build.md` | 银河麒麟 V10 aarch64 本机源码编译 MySQL 5.7.44 部署指南（64KB 页环境已验证；第 0 节含 CI 预编译二进制包下载与解压步骤） |
| `README.md` | 本文件 |

## 2. 部署前准备

1. 准备 Linux 机器（CentOS/RHEL/Rocky/Alma/OL 7/8/9、银河麒麟 Kylin V10、Ubuntu 20.04/22.04/24.04 x86_64；Ubuntu ARM64 见上方限制），systemd 环境，root 或 sudo 权限；
2. 确认软件源可达（或提前配置内网镜像/预装 MySQL 服务端）；生产环境按需准备离线 Generic 包（上表 x86_64/aarch64）或内网 yum/apt 镜像；
3. 防火墙按需放行 `3306/tcp`（默认 `bind-address = 0.0.0.0` 监听所有网卡，**生产必须用防火墙/安全组限制来源，禁止暴露公网**）；
4. 修改 `install-mysql.sh` 顶部 `MYSQL_ROOT_PASS="ChangeMe_123"`（默认占位不满足 MySQL validate_password MEDIUM 策略，**上线前必须改为长度 ≥8 且含大小写字母、数字、特殊字符的强密码**）；
5. 默认数据目录 `/var/lib/mysql`（重复安装保留数据）；已存在旧 MySQL 实例时脚本会安装配置并尝试改密，操作前务必备份数据与配置。

### 版本与系统分支说明

- **EL8/EL9、Kylin V10（`MYSQL_EL_REPO_MAJOR` 默认 8）、Ubuntu 22.04/24.04 x86_64**：安装 MySQL **8.4 LTS（当前 8.4.13）** 官方源；
- **EL7**：MySQL 8.4.11 起官方移除 EL7 支持，脚本默认使用 `mysql80-community-release-el7-11` 兼容源安装 **MySQL 8.0.46（已 EOL）** 并告警；设置 `MYSQL_VERSION=5.7.44` 时改用 `mysql57-community-release-el7-11` 安装 **MySQL 5.7.44（已 EOL）**；
- **MySQL 5.7.44 兼容分支（`MYSQL_VERSION=5.7.44`）**：仅 **EL7 x86_64** 官方 YUM 源支持自动安装（固定安装 `mysql-community-server-5.7.44` 并校验版本）；EL8/EL9、Ubuntu 会明确报错，请使用 Docker 形态（`mysql:5.7.44`）或手工部署 Generic 包；Kylin V10 需显式 `MYSQL_EL_REPO_MAJOR=7` 才尝试（不保证兼容）。5.7 配置自动把 `binlog_expire_logs_seconds` 改写为 `expire_logs_days = 7`；已安装 8.x 的主机不支持原地降级到 5.7.44；
- **Ubuntu 20.04（focal）**：官方 APT 源未提供 `mysql-8.4-lts` 组件，脚本保留发行版 `mysql-server` 8.0 兼容分支（已 EOL）并告警；
- **Ubuntu 22.04/24.04 ARM64**：官方 APT 仓库无 `arm64` 包，脚本会提前报错退出，请改用 Generic aarch64 通用包手动部署或 EL8/EL9 aarch64；
- **8.4 兼容提示**：默认禁用 `mysql_native_password`（本方案统一使用 `caching_sha2_password`）；`SHOW MASTER STATUS` 已移除，改用 `SHOW BINARY LOG STATUS`；半同步复制插件使用 `semisync_source.so` / `semisync_replica.so`。
- **5.7 兼容提示**：默认认证插件为 `mysql_native_password`；使用 `expire_logs_days`、`slave_parallel_workers`、`CHANGE MASTER TO` / `START SLAVE` / `SHOW SLAVE STATUS`；不支持 `SET PERSIST`、`--get-server-public-key`；5.7 已于 2023-10-31 EOL，仅用于存量系统过渡。

## 3. 一键安装

```bash
cd mysql/01-standalone
# 先修改 install-mysql.sh 顶部 MYSQL_ROOT_PASS（生产必须使用强密码）
sudo bash install-mysql.sh

# 5.7.44 兼容分支（仅 EL7 x86_64；5.7 默认未启用 validate_password，仍建议强密码）
sudo MYSQL_VERSION=5.7.44 bash install-mysql.sh

# 或通过统一运维入口（等价，需 root）
cd mysql
sudo ./manage.sh single deploy
sudo MYSQL_VERSION=5.7.44 ./manage.sh single deploy   # 5.7.44 兼容分支
```

安装脚本执行流程：

1. 校验 root、同目录 `my.cnf` 是否存在；识别操作系统与版本分支（yum / apt 双分支）；
2. 解析软件源分支（见上），安装 MySQL 官方社区源 RPM 或配置官方 APT 源（Ubuntu 22.04/24.04 jammy/noble 使用 `repo.mysql.com` 的 `mysql-8.4-lts` 组件；Ubuntu 20.04 使用发行版 `mysql-server` 8.0；Kylin 默认 `el/8`）；EL8 先禁用 AppStream 内置 `mysql` 模块；
3. 备份原配置并安装 `my.cnf`：CentOS/Kylin 写到 `/etc/my.cnf`（原文件备份 `.bak.时间戳`）；Ubuntu 写到 `/etc/mysql/mysql.conf.d/zz-middleware.cnf`（Ubuntu 的 mysqld 不读取 `/etc/my.cnf`，必须走 `/etc/mysql/my.cnf` include 链）并改写 socket 路径为 `/var/run/mysqld/mysqld.sock`；配置权限设为 `0644`；`MYSQL_VERSION=5.7.44` 时自动把 `binlog_expire_logs_seconds` 改写为 `expire_logs_days = 7`；
4. `systemctl enable --now` 启动服务（服务名 `mysqld`/`mysql`），等待 `mysqladmin ping` 就绪；
5. root 密码初始化：
   - EL：从 `/var/log/mysqld.log` 提取 `temporary password`，用 `--connect-expired-password` 执行 `ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}'`；
   - Ubuntu：root@localhost 默认 `auth_socket`（本机 root 免密），脚本尝试切换为 `caching_sha2_password` 并设置 `MYSQL_ROOT_PASS`；
   - 自动改密失败（如密码不满足策略）时打印手工 SQL 指引；
6. `mysqladmin ping` 验证并输出配置文件、服务管理、连接命令；提示按需放行 3306。

## 4. 验证

```bash
mysqladmin -uroot -p'你的密码' ping          # 期望输出 mysqld is alive
mysql -uroot -p'你的密码' -e "SELECT VERSION();"   # 期望 8.4.x（8.0 兼容分支为 8.0.x；5.7 兼容分支为 5.7.44）
mysql -uroot -p'你的密码' -e "SELECT @@bind_address, @@port, @@gtid_mode, @@log_bin;"

systemctl status mysqld --no-pager          # EL/Kylin
systemctl status mysql --no-pager           # Ubuntu
tail -n 100 /var/log/mysqld.log             # EL/Kylin 错误与慢查询日志
journalctl -u mysql -n 100 --no-pager       # Ubuntu
```

统一入口 `manage.sh single` 动作：

```bash
cd mysql
sudo ./manage.sh single deploy              # 安装（已运行则跳过）
./manage.sh single status                   # mysqladmin ping + 版本
./manage.sh single verify                   # db_health_check 表读写往返
./manage.sh single backup [目录]            # 本机 mysqldump 全量备份（默认 mysql/backups/）
./manage.sh single upgrade 8.4.13           # 打印升级步骤（不自动执行）
```

## 5. 关键路径与配置

| 路径 | 说明 |
| --- | --- |
| `/etc/my.cnf`（EL/Kylin）或 `/etc/mysql/mysql.conf.d/zz-middleware.cnf`（Ubuntu） | 安装后的生产配置（`my.cnf` 模板） |
| `/var/lib/mysql` | 数据目录（`datadir`，重复安装保留） |
| `/var/log/mysqld.log`（EL/Kylin）或 `/var/log/mysql/error.log` / journald（Ubuntu） | 错误日志；EL 首次临时密码在 `/var/log/mysqld.log` |
| `/var/run/mysqld/mysqld.pid`、socket | 运行时 PID/socket（EL 默认 socket `/var/lib/mysql/mysql.sock`，Ubuntu `/var/run/mysqld/mysqld.sock`） |
| `systemctl` 服务 | EL/Kylin：`mysqld`；Ubuntu：`mysql` |

`my.cnf` 主要配置：`port=3306`、`bind-address=0.0.0.0`、`utf8mb4`、`max_connections=2000`、`innodb_buffer_pool_size=4G`（按 8G 内存规划，生产按实际内存调整）、`log_bin=binlog`、`binlog_format=ROW`、`gtid_mode=ON`、慢查询 `long_query_time=2` 等；详见 [`my.cnf`](my.cnf)。

## 6. 升级与备份

- **备份**：`./manage.sh single backup /data/mysql-bak`（等价 `mysqldump --single-transaction --set-gtid-purged=OFF --all-databases --triggers --routines --events`）；升级/改配置前务必备份 `/var/lib/mysql` 与 `/etc/my.cnf`（Ubuntu `/etc/mysql`）；
- **升级步骤（`./manage.sh single upgrade <版本>` 仅打印，不自动执行）**：
  1. 备份；
  2. EL：`yum update mysql-community-server`（或锁定小版本 `yum install mysql-community-server-8.4.XX`）；Ubuntu：`apt update && apt install mysql-server=<目标版本>`；
  3. 重启 `mysqld`/`mysql`；8.x 小版本首次启动自动升级数据字典，8.0 → 8.4 跨版本需确认官方升级路径并注意 8.4 默认禁用 `mysql_native_password`；
  4. 验证 `SELECT VERSION();` 与错误日志；
- **不支持降级**：升级后无法原地回退，只能通过备份恢复；EL7/Ubuntu 20.04 的 8.0 兼容分支已 EOL，建议尽快升级操作系统到 8.4 LTS 支持范围。

## 7. 安全与注意事项

- **密码**：默认 `ChangeMe_123` 仅占位且不满足 `validate_password` MEDIUM 策略，必须改为强密码（长度 ≥8，同时包含大写/小写/数字/特殊字符）；`bind-address=0.0.0.0` 时尤其要限制来源；
- **端口与防火墙**：`3306/tcp` 仅放行应用网段或运维白名单，严禁暴露公网；
  ```bash
  # EL/Kylin
  firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="<内网网段>" port port="3306" protocol="tcp" accept' && firewall-cmd --reload
  # Ubuntu
  ufw allow from <内网网段> to any port 3306 proto tcp
  ```
- **配置权限**：`/etc/my.cnf`、`/etc/mysql/mysql.conf.d/zz-middleware.cnf` 必须 `644/640` 且不能 world-writable（否则 MySQL 忽略该配置）；
- **账号权限**：裸机单机默认仅配置 root@localhost；业务账号/最小权限请按业务建库建用户，不要使用 root 做为应用账号；
- **Generic 包说明**：`mysql-8.4.13-linux-glibc2.28-*.tar.xz` 需目标系统 glibc ≥ 2.28（EL8/EL9、Kylin V10、Ubuntu 22.04+ 满足；CentOS 7 glibc 2.17 不适用，EL7 请使用 8.0 或 5.7.44 兼容源）；5.7.44 仅提供 `mysql-5.7.44-linux-glibc2.12-x86_64.tar.gz`（无 aarch64）；从 tarball 手工部署时需自行初始化、配置 `/etc/my.cnf` 与 systemd 服务，并确保 `mysql` 运行用户、数据目录权限正确。
- **5.7.44 安全与升级**：5.7 已 EOL，仅用于存量系统兼容；`manage.sh single upgrade 5.7.44` 会打印 EL7 安装步骤；不支持 5.7 -> 8.4 直接原地升级（需经 8.0 中转或备份导入新实例）；生产环境请限制 3306 来源并尽快规划迁移到 8.4 LTS。

## 8. 常见问题

- **脚本报 `仅支持 ...` 或 Ubuntu ARM64 报错**：检查 `/etc/os-release` 的系统与架构；Ubuntu 22.04/24.04 ARM64 官方 APT 仓库无 aarch64 包，请用 Generic aarch64 tarball 手动部署或切换 EL8/EL9 aarch64；
- **自动改密失败 / 无法登录 root**：确认 `MYSQL_ROOT_PASS` 满足 MEDIUM 密码策略（≥8 位且含大小写、数字、特殊字符）；查看错误日志手工执行 `ALTER USER 'root'@'localhost' IDENTIFIED BY '新密码';`；Ubuntu 可用 `sudo mysql`（auth_socket）进入；
- **`mysqladmin ping` 返回 alive 但密码错误**：`mysqladmin ping` 在部分版本即使密码错误也可能返回 alive，验证请使用 `mysql -uroot -p'密码' -e 'SELECT 1'`；
- **服务启动失败**：查看 `systemctl status mysqld|mysql`、`/var/log/mysqld.log` 或 `journalctl -u mysql -n 100`；重点检查配置权限、`/var/lib/mysql` 权限（`mysql:mysql`）与磁盘空间；
- **重复安装/已有数据**：脚本保留 `/var/lib/mysql` 数据；若已有实例 root 密码不同，请先手工登录改密或恢复备份，不要清空数据目录；
- **更多共享复制/半同步说明**：见 [`../README.md`](../README.md)。