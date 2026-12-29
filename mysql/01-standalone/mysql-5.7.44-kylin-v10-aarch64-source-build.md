# 银河麒麟 V10（aarch64）本机源码编译 MySQL 5.7.44 部署指南

> 适用场景：**银河麒麟 V10 aarch64（ARM64 服务器）**，官方没有 MySQL 5.7.44 的 aarch64 二进制包、Docker 官方镜像 `mysql:5.7.44` 也只有 `linux/amd64`，需要在目标机本机从源码编译部署 MySQL 5.7.44。
>
> 本文流程已在 **银河麒麟 V10 aarch64（64KB 页）** 环境验证：编译安装、初始化、启动、建库建表读写、`systemctl restart mysqld` 均通过。
>
> 注意：MySQL 5.7 已于 **2023-10-31 EOL**，5.7.44 是 5.7 最终版，仅建议用于存量系统兼容，新部署优先评估 MySQL 8.4 LTS（官方提供 aarch64 包/多架构镜像）。本文为独立手工编译文档，不依赖 `mysql/` 目录下面向 EL7 x86_64 / Docker 的自动安装脚本。

## 0. CI 预编译二进制包（推荐，免本机编译）

本仓库已将本文第 3~7 节的编译流程固化为构建脚本 [`scripts/build-mysql-5.7.44-aarch64.sh`](../../scripts/build-mysql-5.7.44-aarch64.sh)，并通过 GitHub Actions 与 CNB 的 arm64 构建节点产出可直接部署的二进制包；**目标机无需安装 gcc/cmake 等编译工具链**，下载解压后直接执行本文第 8~10 节即可完成初始化、systemd 托管与验证。

- **GitHub Actions**：`.github/workflows/mysql-5.7.44-aarch64.yml`
  - push `main`（本文档、构建脚本或 workflow 变更）自动在 `ubuntu-24.04-arm` 上构建并上传 Actions 制品（名称 `mysql-5.7.44-linux-aarch64`）；
  - Actions 页面选择 **MySQL 5.7.44 aarch64 Binaries → Run workflow** 可手动构建，默认创建/更新 Release **`mysql-5.7.44-aarch64`** 并上传附件；该 Release 已发布，可直接用下方固定地址下载。
- **CNB**：`.cnb.yml` 的 `mysql-5-7-44-aarch64-binaries` 流水线（`cnb:arch:arm64:v8` 节点 + `almalinux:8.10` 容器，`ifModify` 同上）自动构建，并上传为当前 **commit 附件**；国内节点构建前会自动将 AlmaLinux 8 仓库切换为阿里云镜像源以加速依赖安装。
- **构建环境**：CI 在 `almalinux:8.10` aarch64 容器（glibc 2.28 / OpenSSL 1.1.1 / GCC 8.5，与银河麒麟 V10 aarch64 的 glibc 2.28 / OpenSSL 1.1.1 / GCC 7.3 同代 ABI）中，使用与本文相同的源码包（MD5 校验）和 CMake 参数（`/data/mysql/5.7.44/mysql`、`/data/mysql/5.7.44/data`、`WITH_SSL=system`、`WITH_MYSQLX=OFF` 等）构建，并预先为 `sql/mysqld.cc` 补充 `#include <sys/prctl.h>`；构建后自动执行「初始化 → 启动 → 建库建表读写 → 关闭」冒烟测试。若需在 Kylin V10 本机逐项复现本文环境，仍按第 3~7 节操作。
- **产物**：

```text
mysql-5.7.44-linux-aarch64.tar.gz
SHA256SUMS
```

压缩包解压目录 `mysql-5.7.44-linux-aarch64/` 为完整 `make install` 安装树（`bin/`、`lib/`、`share/`、`support-files/` 等），另含：
- `my.cnf.example`：与本文 8.2 节一致的 `/etc/my.cnf` 模板（路径默认 `/data/mysql/5.7.44/...`）；
- `BUILD-INFO.txt`：源码包 MD5、CMake 参数、构建环境、`mysqld --version`、GLIBC/GLIBCXX 最高符号版本等；
- `COPYING` / `LICENSE`：MySQL 源码许可证文件。

下载、校验并解压到本文默认安装目录（basedir）：

```bash
# 从 GitHub Release 下载（也可用 Actions 制品或 CNB commit 附件）
curl -fLO https://github.com/JackCh3n/middleware-deploy/releases/download/mysql-5.7.44-aarch64/mysql-5.7.44-linux-aarch64.tar.gz
curl -fLO https://github.com/JackCh3n/middleware-deploy/releases/download/mysql-5.7.44-aarch64/SHA256SUMS
sha256sum -c SHA256SUMS

mkdir -p /data/mysql/5.7.44/mysql
tar -xzf mysql-5.7.44-linux-aarch64.tar.gz -C /data/mysql/5.7.44/mysql --strip-components=1

/data/mysql/5.7.44/mysql/bin/mysqld --version
# 期望：mysqld  Ver 5.7.44 for Linux on aarch64 (Source distribution)
```

> 二进制包编译期默认 `basedir` 为 `/data/mysql/5.7.44/mysql`、`datadir` 为 `/data/mysql/5.7.44/data`，与本文第 8 节配置一致；若解压到其他目录，请同步修改 `my.cnf` 的 `basedir`/`datadir`/`socket`/`log_bin` 等路径。随后从 **第 8.1 节创建 mysql 用户与目录** 继续执行（跳过第 3~7 节的依赖安装与源码编译；8.2 节可直接 `cp /data/mysql/5.7.44/mysql/my.cnf.example /etc/my.cnf`）。
>
> 离线环境：在有网机器下载压缩包与 `SHA256SUMS` 后通过 `scp`/移动介质传入目标机，校验后按上述命令解压即可。

## 1. 参考环境与验证项

### 1.1 参考环境

| 项目 | 建议/参考值 |
| --- | --- |
| 操作系统 | 银河麒麟 V10 aarch64（Kylin Linux Advanced Server V10） |
| 架构 | aarch64（ARM64） |
| 内核页大小 | 常见 `65536`（64KB），需按本文流程验证 |
| glibc | 2.28 或更高 |
| GCC / G++ | 7.3 及以上（麒麟 V10 默认工具链可用） |
| CMake | 3.x（如 3.16+） |
| OpenSSL | 1.1.1 系列（需安装 `openssl-devel`） |
| 内存 | 建议 8G 左右；小内存需降低编译并行度 |
| Docker | 非必需；本文采用宿主机原生部署 |
| 源码目录 | `/data/mysql/5.7.44` |
| 安装目录（basedir） | `/data/mysql/5.7.44/mysql` |
| 数据目录（datadir） | `/data/mysql/5.7.44/data` |
| 配置文件 | `/etc/my.cnf` |
| 服务管理 | systemd（`/etc/systemd/system/mysqld.service`） |

> 路径可按实际环境调整，但 `CMAKE_INSTALL_PREFIX`、`MYSQL_DATADIR`、`my.cnf` 中的 `basedir`/`datadir`/`socket`/`log_bin` 以及 systemd `ExecStart` 必须保持一致。

### 1.2 验证项

| 验证项 | 预期结果 |
| --- | --- |
| 编译 / `make install` | 成功 |
| `mysqld --initialize` | 成功，64KB 页下无 InnoDB / IO 报错 |
| 启动服务 | `active (running)` |
| `SELECT VERSION()` | `5.7.44-log`（开启 binlog 后带 `-log`，正常） |
| `@@version_compile_os` | `Linux` |
| `@@version_compile_machine` | `aarch64` |
| `@@innodb_page_size` | `16384`（InnoDB 内部页大小，与系统 64KB 页不同） |
| `@@innodb_buffer_pool_size` | 与 `my.cnf` 配置一致（示例为 1G） |
| 建库 / 建表 / 插入 / 查询 / 删库 | 成功 |
| `systemctl restart mysqld` | 成功，服务正常 |

## 2. 为什么需要源码编译

- MySQL 官方 5.7.44 的 Linux Generic 包仅有 `x86_64`，没有 aarch64；
- 官方 5.7 YUM 仓库仅 `el/7/x86_64`，没有 aarch64；APT 5.7 仓库仅 Ubuntu bionic 且止步 5.7.42；
- Docker 官方 `mysql:5.7.44` 镜像仅有 `linux/amd64`，在 ARM64 上无法拉取运行；
- 本仓库现有 5.7.44 自动安装脚本面向 EL7 x86_64 / Docker，不适用于 Kylin V10 aarch64；
- 目标机未安装 Docker，因此选择**本机源码编译 + systemd 托管**。

## 3. 编译前检查

```bash
cat /etc/os-release
uname -m
getconf PAGESIZE
ldd --version | head -n1
gcc --version | head -n1
cmake --version | head -n1
openssl version
free -h
df -h / /data
```

关注点：

- `uname -m` 必须为 `aarch64`；
- `getconf PAGESIZE` 在 ARM64 麒麟上常见 `65536`（64KB），MySQL 5.7 非官方支持组合，需要按本文流程验证；
- 建议按内存选择编译并行度：4 核 / 8G 左右使用 `make -j2`，内存较小时使用 `make -j1`；
- 确认 `/data` 分区空间足够（源码、编译产物、安装目录、数据目录均在 `/data/mysql/5.7.44` 下）；
- `cmake` 未安装时在下一步通过 yum 安装。

## 4. 安装编译依赖

```bash
yum install -y gcc gcc-c++ make cmake ncurses-devel openssl-devel \
  libaio-devel numactl-devel bison wget tar
```

检查关键依赖：

```bash
cmake --version
rpm -q openssl-devel libaio-devel numactl-devel ncurses-devel
```

### 4.1 安装 libtirpc-devel 与 rpcgen

MySQL 5.7.44 编译 Group Replication 需要 `rpc/rpc.h`、`libtirpc.pc` 和 `rpcgen`。Kylin V10 的 glibc 2.28 已移除 Sun RPC 头文件，必须额外安装：

```bash
rpm -q libtirpc libtirpc-devel rpcgen
```

如果缺少，先查看仓库可用版本，并安装与已安装 `libtirpc` 版本匹配的 `libtirpc-devel` 和 `rpcgen`：

```bash
yum list available libtirpc-devel
rpm -q libtirpc
# 将 <匹配版本> 替换为与已安装 libtirpc 一致的版本
yum install -y libtirpc-devel-<匹配版本> rpcgen
# 如果仓库默认版本可直接解析，也可尝试：
# yum install -y libtirpc-devel rpcgen
```

> 注意：直接执行 `yum install -y libtirpc-devel rpcgen` 时可能出现只降级了 `libtirpc`、没有安装 `libtirpc-devel` 的情况；务必用 `rpm -q libtirpc-devel` 确认。若仓库版本不一致，可显式指定与已安装 `libtirpc` 匹配的版本，或执行 `yum upgrade -y libtirpc libtirpc-devel`。

安装后验证：

```bash
rpm -q libtirpc-devel rpcgen
ls -l /usr/include/tirpc/rpc/rpc.h
pkg-config --cflags --libs libtirpc
which rpcgen
```

正常输出应包含：

```text
libtirpc-devel-<版本>.aarch64
rpcgen-<版本>.aarch64
/usr/include/tirpc/rpc/rpc.h
-I/usr/include/tirpc -ltirpc
/usr/bin/rpcgen
```

> 备选方案：如果确实无法安装 `libtirpc-devel`，且不需要 Group Replication / MySQL X Plugin，可在 CMake 配置时增加 `-DWITH_RAPID=OFF` 跳过 `rapid/plugin` 下的插件。该方案未在本文验证流程中采用；核心 `mysqld`、InnoDB、主从复制仍可用。

## 5. 下载并解压源码

建议使用自带 Boost 1.59 的源码包，避免单独下载 Boost：

```bash
mkdir -p /data/mysql/5.7.44
cd /data/mysql/5.7.44

wget https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-boost-5.7.44.tar.gz
md5sum mysql-boost-5.7.44.tar.gz
# 期望：1a637fce4599d9bf5f1c81699f086274

tar -xzf mysql-boost-5.7.44.tar.gz
cd mysql-5.7.44
mkdir build && cd build

ls ../boost/boost_1_59_0/boost/config.hpp
```

源码包信息：

| 文件 | 地址 | 大小 | MD5 |
| --- | --- | --- | --- |
| 含 Boost 源码包（推荐） | `https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-boost-5.7.44.tar.gz` | `53,298,645` 字节 | `1a637fce4599d9bf5f1c81699f086274` |
| 普通源码包 | `https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-5.7.44.tar.gz` | `56,570,597` 字节 | `ae41273621d44307ab6f3f7fd77baa44` |

离线环境处理：在有外网的机器下载后校验 MD5，再通过 `scp`/移动介质传到目标机 `/data/mysql/5.7.44/` 下解压。

## 6. CMake 配置

在 `/data/mysql/5.7.44/mysql-5.7.44/build` 目录执行：

```bash
cmake .. \
  -DCMAKE_INSTALL_PREFIX=/data/mysql/5.7.44/mysql \
  -DMYSQL_DATADIR=/data/mysql/5.7.44/data \
  -DSYSCONFDIR=/etc \
  -DWITH_SSL=system \
  -DWITH_BOOST=../boost/boost_1_59_0 \
  -DWITH_UNIT_TESTS=OFF \
  -DWITH_MYSQLX=OFF \
  -DWITH_EMBEDDED_SERVER=OFF \
  -DENABLE_DOWNLOADS=0 \
  -DENABLE_DTRACE=OFF \
  -DCMAKE_C_FLAGS="-O2" \
  -DCMAKE_CXX_FLAGS="-O2"
```

参数说明：

- `CMAKE_INSTALL_PREFIX`：安装目录，后续 `my.cnf` 的 `basedir` 必须与之一致；
- `MYSQL_DATADIR`：数据目录，后续 `my.cnf` 的 `datadir` 必须与之一致；
- `WITH_SSL=system`：使用系统 OpenSSL 1.1.1f；
- `WITH_BOOST=../boost/boost_1_59_0`：指向源码包自带的 Boost 1.59；
- `WITH_UNIT_TESTS=OFF`：不编译单元测试，减少编译量；
- `WITH_MYSQLX=OFF`：不编译 MySQL X Plugin；
- `WITH_EMBEDDED_SERVER=OFF`：不编译嵌入式服务器；
- `ENABLE_DOWNLOADS=0`：禁止联网下载依赖（5.7.44 中该变量未被使用，会有一条警告，不影响）；
- `ENABLE_DTRACE=OFF`：关闭 DTrace；
- `CMAKE_C_FLAGS` / `CMAKE_CXX_FLAGS`：追加 `-O2`。

注意：

- 不要重复写 `-DCMAKE_INSTALL_PREFIX` / `-DMYSQL_DATADIR`，CMake 以最后一次为准，容易配错路径；
- 若此前配置失败，先清理缓存再重跑：
  ```bash
  rm -rf CMakeCache.txt CMakeFiles
  ```
- 配置成功末尾应出现：
  ```text
  -- Configuring done
  -- Generating done
  -- Build files have been written to: /data/mysql/5.7.44/mysql-5.7.44/build
  ```
- `CMAKE_BUILD_TYPE` 默认为 `RelWithDebInfo`（带 `-O3 -g`，产物含调试符号），属于正常现象；`ENABLE_DOWNLOADS` 未使用警告可忽略。

## 7. 编译与安装

```bash
make -j2 2>&1 | tee /tmp/mysql-build.log
make install
```

验证安装产物：

```bash
/data/mysql/5.7.44/mysql/bin/mysqld --version
```

预期输出：

```text
mysqld  Ver 5.7.44 for Linux on aarch64 (Source distribution)
```

注意事项：

- 建议按内存选择并行度：4 核 / 8G 左右使用 `make -j2`；如链接阶段内存不足，改用 `make -j1`；
- 如编译报 `prctl was not declared in this scope`，编辑 `sql/mysqld.cc`，在头文件区域增加 `#include <sys/prctl.h>`，然后重新执行 `make -j2`；
- 编译成功末尾会显示 `[100%] Built target ...`，随后执行 `make install` 安装到 `/data/mysql/5.7.44/mysql`。

## 8. 初始化与 `/etc/my.cnf`

### 8.1 创建 mysql 用户和目录

```bash
groupadd -r mysql 2>/dev/null || true
id mysql >/dev/null 2>&1 || useradd -r -g mysql -s /sbin/nologin mysql

mkdir -p /data/mysql/5.7.44/{data,run,log}
chown -R mysql:mysql /data/mysql/5.7.44/data \
                    /data/mysql/5.7.44/run \
                    /data/mysql/5.7.44/log
chmod 750 /data/mysql/5.7.44/data
```

### 8.2 配置 `/etc/my.cnf`

```bash
cat > /etc/my.cnf <<'EOF'
[mysqld]
user = mysql
basedir = /data/mysql/5.7.44/mysql
datadir = /data/mysql/5.7.44/data
socket = /data/mysql/5.7.44/run/mysql.sock
pid-file = /data/mysql/5.7.44/run/mysqld.pid
log-error = /data/mysql/5.7.44/log/mysqld.log
port = 3306
server-id = 1

character-set-server = utf8mb4
collation-server = utf8mb4_general_ci

log_bin = /data/mysql/5.7.44/data/mysql-bin
binlog_format = ROW
binlog_row_image = FULL
expire_logs_days = 7

gtid_mode = ON
enforce_gtid_consistency = ON

innodb_buffer_pool_size = 1G
innodb_log_file_size = 256M
innodb_flush_method = fsync
skip_name_resolve = ON

[client]
socket = /data/mysql/5.7.44/run/mysql.sock
default-character-set = utf8mb4
EOF
```

配置说明：

- 8G 内存主机初始 `innodb_buffer_pool_size = 1G`，可按实际业务内存调整；
- 5.7 使用 `expire_logs_days`，不要写成 8.0+ 的 `binlog_expire_logs_seconds`；
- 64KB 页环境使用 `innodb_flush_method = fsync`，避免 O_DIRECT 对齐问题；
- 如应用要求表名大小写不敏感，**必须在初始化前**在 `[mysqld]` 中增加 `lower_case_table_names = 1`，初始化后不能再改；
- 若初始化时报 libaio / `io_setup` 相关错误，可追加 `innodb_use_native_aio = 0` 后清空数据目录重试。

### 8.3 初始化数据目录

```bash
/data/mysql/5.7.44/mysql/bin/mysqld \
  --defaults-file=/etc/my.cnf \
  --initialize \
  --user=mysql
```

获取临时密码：

```bash
grep 'temporary password' /data/mysql/5.7.44/log/mysqld.log
```

查看初始化日志：

```bash
tail -n 100 /data/mysql/5.7.44/log/mysqld.log
```

以下日志属于正常提示，不影响启动：

- `TIMESTAMP with implicit DEFAULT value is deprecated`；
- `A deprecated TLS version TLSv1/TLSv1.1 is enabled`；
- `CA certificate ca.pem is self signed`；
- `Gtid table is not ready to be used`（初始化阶段）。

## 9. 配置 systemd 服务

```bash
cat > /etc/systemd/system/mysqld.service <<'EOF'
[Unit]
Description=MySQL 5.7.44 Server
After=network.target

[Service]
Type=simple
User=mysql
Group=mysql
ExecStart=/data/mysql/5.7.44/mysql/bin/mysqld --defaults-file=/etc/my.cnf
ExecStop=/bin/kill -TERM $MAINPID
Restart=on-failure
LimitNOFILE=65535
LimitNPROC=65535

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now mysqld
systemctl status mysqld --no-pager
```

确认启动状态、日志和端口：

```bash
systemctl status mysqld --no-pager
tail -n 50 /data/mysql/5.7.44/log/mysqld.log
ss -lntp | grep 3306
```

正常状态应为 `active (running)`。

## 10. 首次登录、改密与验证

### 10.1 登录并修改 root 密码

临时密码可能包含 `<`、`?`、`#`、`=` 等特殊字符，必须用单引号包住，或直接 `-p` 交互输入：

```bash
/data/mysql/5.7.44/mysql/bin/mysql \
  -uroot -p \
  -S /data/mysql/5.7.44/run/mysql.sock
```

登录后立即修改密码：

```sql
ALTER USER 'root'@'localhost' IDENTIFIED BY '你的强密码';
FLUSH PRIVILEGES;
```

### 10.2 版本与参数验证

```sql
SELECT VERSION(),
       @@version_compile_os,
       @@version_compile_machine,
       @@innodb_page_size,
       @@innodb_buffer_pool_size;
```

预期结果：

```text
VERSION(): 5.7.44-log
@@version_compile_os: Linux
@@version_compile_machine: aarch64
@@innodb_page_size: 16384
@@innodb_buffer_pool_size: 1073741824（示例配置 1G，以实际配置为准）
```

### 10.3 读写与重启验证

```sql
CREATE DATABASE test_arm;
USE test_arm;
CREATE TABLE t (
  id INT PRIMARY KEY AUTO_INCREMENT,
  name VARCHAR(50),
  ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
INSERT INTO t(name) VALUES ('ok');
SELECT * FROM t;
DROP DATABASE test_arm;
```

重启服务：

```bash
systemctl restart mysqld
systemctl status mysqld --no-pager
```

重启后服务应正常处于 `active (running)`。

## 11. 修改监听端口

默认端口为 `3306`。如需改为其他端口（例如 `3307`），按以下步骤操作。

### 11.1 修改 `/etc/my.cnf`

编辑 `/etc/my.cnf` 的 `[mysqld]` 段：

```ini
[mysqld]
port = 3307
```

说明：

- `port` 控制 TCP 监听端口，本地 socket 连接不受影响；
- `[client]` 段不需要配置 `port`（本地默认走 socket）；远程客户端需用 `-P 3307` 或连接串中指定新端口；
- 如果后续配置主从复制，从库 `CHANGE MASTER TO` 中的 `MASTER_PORT` 也要同步改为新端口。

### 11.2 重启服务并确认监听

```bash
systemctl restart mysqld
systemctl status mysqld --no-pager
ss -lntp | grep 3307
```

如果启动失败，查看错误日志：

```bash
tail -n 100 /data/mysql/5.7.44/log/mysqld.log
```

常见原因：端口被占用、配置写错位置、非标准端口被 SELinux/kysec 策略拦截。

### 11.3 验证端口生效

通过本地 socket 查看实际端口：

```bash
/data/mysql/5.7.44/mysql/bin/mysql \
  -uroot -p \
  -S /data/mysql/5.7.44/run/mysql.sock \
  -e "SHOW GLOBAL VARIABLES LIKE 'port';"
```

如需通过 TCP 验证，请使用已授权对应来源的账号（例如业务账号）：

```bash
/data/mysql/5.7.44/mysql/bin/mysql \
  -h127.0.0.1 -P3307 -uapp_user -p \
  -e "SELECT @@port;"
```

### 11.4 更新防火墙和访问策略

如果之前放行过 3306，需要改为新端口。例如按业务网段限制：

```bash
# 添加新端口规则
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="业务网段/24" port port="3307" protocol="tcp" accept'

# 如旧规则存在，移除 3306
firewall-cmd --permanent --remove-rich-rule='rule family="ipv4" source address="业务网段/24" port port="3306" protocol="tcp" accept'

firewall-cmd --reload
```

如果只是简单开放端口（不推荐对公网开放）：

```bash
firewall-cmd --permanent --add-port=3307/tcp
firewall-cmd --permanent --remove-port=3306/tcp
firewall-cmd --reload
```

如系统开启 SELinux 且使用非标准端口，可能需要为新端口添加 MySQL 端口标签：

```bash
semanage port -a -t mysqld_port_t -p tcp 3307
# 查看已有标签
semanage port -l | grep mysqld
```

### 11.5 同步更新客户端与运维配置

修改端口后，以下位置需要同步更新：

- 应用连接串 / JDBC URL / 配置文件中的端口；
- 监控、备份、巡检脚本中的端口；
- 主从复制配置中的 `MASTER_PORT`（从库执行 `STOP SLAVE; CHANGE MASTER TO MASTER_PORT=3307, ...; START SLAVE;`）；
- 防火墙、安全组、负载均衡/代理后端端口；
- 文档和运维交接记录。

## 12. 常见问题排查

### 12.1 `Could not find rpc/rpc.h` / `Package 'libtirpc' was not found`

原因：未安装 `libtirpc-devel` 或版本与已安装 `libtirpc` 不匹配。

处理：

```bash
rpm -q libtirpc libtirpc-devel rpcgen
yum list available libtirpc-devel
rpm -q libtirpc
# 安装与已安装 libtirpc 匹配的版本
yum install -y libtirpc-devel-<匹配版本> rpcgen
# 验证
ls -l /usr/include/tirpc/rpc/rpc.h
pkg-config --cflags --libs libtirpc
which rpcgen
```

如仍无法安装且不需要 Group Replication/X Plugin，可清理缓存后加 `-DWITH_RAPID=OFF` 重新配置。

### 12.2 `yum install libtirpc-devel` 只降级了 libtirpc，没有安装 devel

部分环境可能出现该现象。直接指定匹配版本安装：

```bash
rpm -q libtirpc
yum install -y libtirpc-devel-<匹配版本>
rpm -q libtirpc-devel
```

如仓库只有更新版本，尝试：

```bash
yum upgrade -y libtirpc libtirpc-devel
```

### 12.3 找不到 Boost

确认路径：

```bash
ls ../boost/boost_1_59_0/boost/config.hpp
```

如果目录层级不同，调整 `-DWITH_BOOST` 为实际 `boost_1_59_0` 路径；推荐直接使用 `mysql-boost-5.7.44.tar.gz`。

### 12.4 编译报 `prctl was not declared in this scope`

编辑 `sql/mysqld.cc`，增加：

```cpp
#include <sys/prctl.h>
```

然后重新执行 `make -j2`。

### 12.5 编译或链接内存不足

将 `make -j2` 改为 `make -j1`，或检查 `free -h` 确认 Swap 生效。

### 12.6 64KB 页环境 InnoDB / IO 报错

- 确认 `my.cnf` 使用 `innodb_flush_method = fsync`；
- 如报 `io_setup` / libaio 相关错误，增加 `innodb_use_native_aio = 0`；
- 清空 `/data/mysql/5.7.44/data` 后重新 `--initialize`；
- 可检查文件系统块大小 `xfs_info /`；在麒麟 V10 aarch64 64KB 页环境使用 `fsync` 初始化、启动、读写、重启均正常。

### 12.7 `VERSION()` 显示 `5.7.44-log`

因为启用了 `log_bin`，MySQL 版本号会追加 `-log`，属于正常现象。

### 12.8 TLS / TIMESTAMP 警告

初始化日志中的 `TIMESTAMP with implicit DEFAULT value is deprecated`、`TLSv1/TLSv1.1 enabled` 属于提示。可在 `/etc/my.cnf` 中按需追加：

```ini
tls_version = TLSv1.2
```

`explicit_defaults_for_timestamp` 不要随意开启，可能影响旧应用对 TIMESTAMP 默认值的预期。

### 12.9 `lower_case_table_names` 修改后启动报错

该参数必须在 `mysqld --initialize` 之前设置，初始化后不可修改；如需更改只能重新初始化数据目录并导入数据。

### 12.10 远程无法连接

- 确认防火墙已放行 3306，并限制来源网段；
- 创建允许远程来源的账号并授权，不要直接开放 `root@'%'`；
- 检查 `/etc/my.cnf` 中 `bind-address`（本文配置未限制，默认监听全部地址，请用防火墙和账号来源限制访问）。

## 13. 安全与运维建议

1. **修改初始密码**：不要使用临时密码或临时密码简单变形；不要将密码写在命令行历史中。
2. **创建业务账号**：按最小权限授权，限制来源 IP，例如：
   ```sql
   CREATE USER 'app_user'@'10.%' IDENTIFIED BY '业务强密码';
   GRANT SELECT, INSERT, UPDATE, DELETE ON your_db.* TO 'app_user'@'10.%';
   FLUSH PRIVILEGES;
   ```
3. **防火墙限制**：仅对业务网段开放 3306，例如：
   ```bash
   firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="业务网段/24" port port="3306" protocol="tcp" accept'
   firewall-cmd --reload
   ```
4. **备份**：定期逻辑备份示例：
   ```bash
   mkdir -p /data/backup
   /data/mysql/5.7.44/mysql/bin/mysqldump -uroot -p \
     --single-transaction --routines --triggers --events --all-databases \
     > /data/backup/mysql_$(date +%F).sql
   ```
   如需物理备份，XtraBackup 在 aarch64 上通常需要自行编译，需单独验证。
5. **容量与日志**：监控 `/data` 分区、数据目录和 binlog 增长；已配置 `expire_logs_days = 7`。
6. **EOL 风险**：MySQL 5.7 已停止官方维护，无后续安全补丁；如业务允许，建议升级到官方支持 aarch64 的 MySQL 8.4 LTS 或 8.0.30+ 方案。

## 14. 附录：路径与文件清单

| 路径 | 说明 |
| --- | --- |
| `/data/mysql/5.7.44/mysql-5.7.44/` | MySQL 源码目录 |
| `/data/mysql/5.7.44/mysql-5.7.44/build/` | CMake 编译目录 |
| `/data/mysql/5.7.44/mysql/` | MySQL 安装目录（basedir） |
| `/data/mysql/5.7.44/data/` | 数据目录（datadir） |
| `/data/mysql/5.7.44/run/` | socket、pid 文件目录 |
| `/data/mysql/5.7.44/log/` | 错误日志目录 |
| `/etc/my.cnf` | MySQL 配置文件 |
| `/etc/systemd/system/mysqld.service` | systemd 服务单元 |
| `/tmp/mysql-build.log` | 编译日志（建议保留排查用） |
