# 02-standalone：Oracle Database 19c EE 裸机静默安装（单实例）

适用平台：RHEL / OEL / CentOS 7/8/9 x86_64。

> 许可提醒：19c EE 为商业版本，**生产环境使用必须购买 Oracle 许可**。

## 一、安装前置要求

| 项目 | 要求 |
|------|------|
| 操作系统 | RHEL/OEL/CentOS 7/8/9 x86_64（脚本会自检，不符即退出） |
| 内存 | >= 8 GB（dbca 配置为物理内存的 40%） |
| Swap | >= 8 GB（与内存同量级，参考 Oracle 官方安装文档的 swap 矩阵） |
| /tmp 空间 | >= 2 GB 可用（安装器临时目录） |
| /u01 空间 | >= 60 GB（软件 + 数据文件 + 归档） |
| 防火墙 | 放行 1521/TCP：`firewall-cmd --permanent --add-port=1521/tcp && firewall-cmd --reload` |
| hostname | `hostname` 必须可解析（写入 /etc/hosts），否则监听注册异常 |
| 网络 | 需可访问 yum 源（安装 preinstall 依赖） |

## 二、下载安装包（需 Oracle 账号，免费注册）

下载地址（文件约 2.9GB，文件名 `LINUX.X64_193000_db_home.zip`）：

https://www.oracle.com/database/technologies/oracle19c-linux-downloads.html

> **架构说明**：Oracle Database 19c Linux 官方下载页仅提供 **x86_64** 安装包（`LINUX.X64_193000_db_home.zip`），没有 ARM64（aarch64）版本，因此本方案仅支持 x86_64；如需 ARM64，请以 Oracle 官方支持矩阵为准选择支持 ARM64 的数据库版本/镜像。

下载后放到主机的 `/tmp/LINUX.X64_193000_db_home.zip`（与脚本 `ZIP_FILE` 变量一致）。

## 三、执行步骤

把 `install-oracle-19c.sh`、`db_install.rsp`、`oracle.service` 三个文件放到同一目录，
然后以 root 执行：

```bash
# 1. 修改脚本顶部密码变量（默认 ChangeMe_123，必须修改）
vi install-oracle-19c.sh        # 修改 SYS_PASS

# 2. 完整安装（软件 + 建库 + 监听 + systemd 自启），全程约 30-60 分钟
bash install-oracle-19c.sh

# 仅 Data Guard 备库机器使用：只安装软件、不建库
SOFTWARE_ONLY=1 bash install-oracle-19c.sh
```

脚本幂等性说明：用户/组、目录、preinstall 均已存在时自动跳过；dbca 建库步骤不可重复执行
（重复运行前需先删除已有实例）。

## 四、安装完成后的登录验证

```bash
su - oracle
sqlplus / as sysdba

SQL> select banner from v$version;                   -- Oracle Database 19c Enterprise Edition ...
SQL> select open_mode from v$database;               -- READ WRITE
SQL> select instance_name,status from v$instance;    -- ORCL / OPEN
SQL> archive log list;                               -- 若后续做 DG，需 No Archive Mode -> Archive Mode
```

远程连接（应用/客户端）：

```bash
sqlplus system/密码@//主机IP:1521/orcl
# JDBC: jdbc:oracle:thin:@//主机IP:1521/orcl
```

## 五、日常服务管理

```bash
systemctl start oracle      # 启动监听 + 数据库
systemctl stop oracle       # shutdown immediate + 停监听
systemctl status oracle
lsnrctl status              # su - oracle 后执行
```

密码说明：脚本内 `SYS_PASS` 默认 `ChangeMe_123`，同时被用作 SYS/SYSTEM 口令与 oracle
系统用户口令，**上线前必须修改**（两处用途建议分别设置不同强口令）。
