# 阿里云 lhrbest Oracle 镜像 108 实测报告

> 测试时间：2026-11-03 ~ 2026-11-04
> 测试机：10.24.36.108（Debian 12 / Docker 28.5.2 / **cgroup v2**）
> 起因：用户提供两篇文章（掘金 / 腾讯云开发者社区），其中汇总了阿里云
> `registry.cn-hangzhou.aliyuncs.com/lhrbest/` 下的 Oracle 镜像集合（10g ~ 23c）。
> 结论：**19c 镜像可在 108 上跑通并完成建库验证**，但官方文档的
> `docker run ... init` 一键用法在本机**不可直接使用**（cgroup v2 下 systemd 冻结），
> 需要按本文方法绕过。

## 1. 镜像清单（两篇文章汇总）

| 镜像 | 版本 | 备注 |
|---|---|---|
| `lhrbest/oracle19clhr_rpm_db_12.2.0.3:2.0` | **19c（rpm 安装版）** | 本文实测对象 |
| `lhrbest/oracle19clhr_asm_db_12.2.0.3:2.0` | 19c + ASM | 需宿主机装 oracleasm，不推荐容器用 |
| `lhrbest/oracle23cfree:1.0` | 23c 免费开发者版 | 带 VNC/rdp，同为 systemd 架构 |
| `lhrbest/oracle21c_ee_db_21.3.0.0` | 21c | — |
| `lhrbest/oracle18clhr_rpm_db_*` | 18c | — |
| `lhrbest/oracle_12cr2_ee_lhr_*` / `12cr1` / `11g` / `10g` | 老版本 | — |

## 2. 实测结论：可行，但有三道坎

### 2.1 拉取：可行，需重试

阿里云 registry 可达，但 `dockerauth.cn-hangzhou.aliyuncs.com` 对 108
**间歇性连接重置**（curl 偶尔成功、Docker 频繁失败，单次尝试常在第一层就断）。
对策：重试循环（Docker 会保留已下载层，续传有效）。实测第 1 次尝试坚持约
1.5 小时拉完 **16.5GB** 镜像，速度 0.7~2MB/s。

### 2.2 运行：systemd 在 cgroup v2 下冻结（核心坑）

文章的标准用法是：

```bash
docker run -itd -h oracle19c --name lhrora19c --privileged=true \
  -p 1521:1521 -p 5500:5500 -e ORACLE_SID=orcl -e ORACLE_PDB=orclPDB1 \
  -e ORACLE_PWD=123456 -e ORACLE_EDITION=standard -e ORACLE_CHARACTERSET=UTF8 \
  -v /mydata/oracle19c/oradata:/opt/oracle/oradata \
  lhrbest/oracle19clhr_rpm_db_12.2.0.3:2.0 init
```

容器能起来，但日志报 `Failed to allocate manager object, freezing`——
镜像是 **EL7 + systemd 219** 架构，而 108 是 Debian 12 / **cgroup v2**，
systemd 219 不认识 v2 层级，直接冻结。后果：

- 容器 `Up` 但 `systemctl` 不可用（`Failed to get D-Bus connection`）；
- 镜像里所有 Oracle 服务（监听、建库、开机自启）**都不会自动执行**；
- 官方文档里"等几分钟就能连"的流程在本机走不通。

> 对照实验：`centos:7.6.1810 + --privileged + 挂 /sys/fs/cgroup` 跑
> `/usr/sbin/init`，systemd 能作为 PID 1 运行——所以不是完全不能跑，
> 而是该镜像的服务编排依赖的 cgroup 能力在 v2 下不完整。

### 2.3 建库：DBCA 也不通，需手工 CREATE DATABASE

镜像自带 `/etc/rc.d/init.d/oracledb_ORCLCDB-19c configure`（调 DBCA），
但实测连续失败：

| 现象 | 原因 |
|---|---|
| `already configured` | 镜像预置了 `/etc/oratab` 条目，脚本据此跳过建库（且脚本的 grep 无行首锚定，注释掉也会命中） |
| `DBT-07503 listener already exists` | 残留 listener.ora |
| `DBT-06006 Unable to create directory` | 挂载目录 root 所有，oracle 用户写不了 |
| `ORA-00600 ksb_shut_detached_process3` / `CREATE CONTROLFILE failed` | DBCA 后台进程在容器里活不下来；重试又撞上残留状态 |
| `ORA-27037 unable to obtain file status` | 半成品状态 |

## 3. 跑通方案（完整步骤）

以下流程在 108 实测通过，产物：**Oracle 19.0.0.0.0，CDB(ORCLCDB) + PDB(ORCLPDB1) READ WRITE**，
监听、CRUD、SYSDBA 远程登录全部可用。

### 3.1 启动容器（端口避开已有实例）

```bash
mkdir -p /mydata/oracle19c/oradata && chmod 777 /mydata/oracle19c
docker run -itd -h oracle19c --name lhrora19c --privileged=true \
  -p 1522:1521 -p 5502:5500 -p 5503:5501 \
  -v /mydata/oracle19c/oradata:/opt/oracle/oradata \
  registry.cn-hangzhou.aliyuncs.com/lhrbest/oracle19clhr_rpm_db_12.2.0.3:2.0 init
```

### 3.2 准备 pfile（关键：用 sga_target，不用 memory_target）

Docker 默认 `/dev/shm` 只有 64M，`MEMORY_TARGET` 会报
`ORA-00845: MEMORY_TARGET not supported on this system`；改用
`sga_target/pga_aggregate_target`（走 shmget，不依赖 /dev/shm）：

```bash
docker exec lhrora19c sh -c 'cat > /opt/oracle/product/19c/dbhome_1/dbs/initORCLCDB.ora <<EOF
db_name="ORCLCDB"
sga_target=512M
pga_aggregate_target=256M
control_files=(/opt/oracle/oradata/ORCLCDB/control01.ctl,/opt/oracle/oradata/ORCLCDB/control02.ctl)
enable_pluggable_database=true
processes=300
db_create_file_dest=/opt/oracle/oradata
EOF
chown oracle:oinstall /opt/oracle/product/19c/dbhome_1/dbs/initORCLCDB.ora
mkdir -p /opt/oracle/oradata/ORCLCDB && chown -R oracle:oinstall /opt/oracle/oradata'
```

### 3.3 手工建库（单行 SQL，必须 LF 换行）

多行 `CREATE DATABASE` 在 sqlplus 脚本里会被拆成
`SP2-0734: unknown command`（Windows CRLF 会加剧），**每条语句写成一行**：

```sql
startup nomount pfile='/opt/oracle/product/19c/dbhome_1/dbs/initORCLCDB.ora';
CREATE DATABASE ORCLCDB USER SYS IDENTIFIED BY oracle USER SYSTEM IDENTIFIED BY oracle character set AL32UTF8 national character set AL16UTF16 extent management local default temporary tablespace temp undo tablespace undotbs1 enable pluggable database LOCAL UNDO ON;
@/opt/oracle/product/19c/dbhome_1/rdbms/admin/catalog.sql
@/opt/oracle/product/19c/dbhome_1/rdbms/admin/catproc.sql
conn sys/oracle as sysdba
@/opt/oracle/product/19c/dbhome_1/sqlplus/admin/pupbld.sql
CREATE PLUGGABLE DATABASE ORCLPDB1 ADMIN USER pdbadmin IDENTIFIED BY oracle;
ALTER PLUGGABLE DATABASE ORCLPDB1 OPEN;
ALTER PLUGGABLE DATABASE ORCLPDB1 SAVE STATE;
alter system register;
```

要点：

- 用 **OMF**（pfile 里 `db_create_file_dest`），`CREATE DATABASE` 不带任何文件路径——
  否则与 `seed file_name_convert` 冲突报 `ORA-65005`；
- `enable pluggable database` 必须配 OMF 或 `seed file_name_convert`，
  否则报 `ORA-65008: missing or invalid SEED clause`；
- catalog/catproc 共约 10~15 分钟，日志里大量
  `ORA-01432/ORA-04043` 是正常噪音；
- 以 oracle 用户执行：`su - oracle -c "export ORACLE_SID=ORCLCDB ...; sqlplus -s / as sysdba @脚本"`。

### 3.4 启动监听 + 建密码文件

```bash
# 监听（systemd 冻结，手工起）
docker exec -u oracle -e ORACLE_SID=ORCLCDB \
  -e ORACLE_HOME=/opt/oracle/product/19c/dbhome_1 \
  -e PATH=/opt/oracle/product/19c/dbhome_1/bin:$PATH \
  lhrora19c lsnrctl start

# 密码文件（否则 SYSDBA 经监听登录报 ORA-01017）
docker exec ... lhrora19c orapwd \
  file=/opt/oracle/product/19c/dbhome_1/dbs/orapwORCLCDB \
  password='<强密码>' entries=10 force=y
```

### 3.5 验证结果（实测输出）

```
$ sqlplus -s system/oracle@localhost:1521/ORCLPDB1   # 宿主机经 1522 映射
create table t_verify(id number primary key, note varchar2(50));
insert into t_verify values(1,'lhrbest-19c-arm-test');
select * from t_verify;      --> 1  lhrbest-19c-arm-test
drop table t_verify;

$ sqlplus -s sys/<orapwd密码>@localhost:1521/ORCLCDB as sysdba
19.0.0.0.0                    # v$instance.version
PDB$SEED        READ ONLY
ORCLPDB1        READ WRITE    # v$pdbs
```

## 4. 容器重启后的恢复

systemd 冻结意味着**容器重启后 Oracle 不会自动起**。恢复步骤：

```bash
docker start lhrora19c
docker exec -u oracle -e ORACLE_SID=ORCLCDB -e ORACLE_HOME=... -e PATH=... lhrora19c sh -c \
  'lsnrctl start; sqlplus -s / as sysdba <<< "startup; alter pluggable database all open; alter system register;"'
```

## 5. 与项目现有方案的取舍

| 方案 | 来源 | 108 可用性 | 适用 |
|---|---|---|---|
| `gvenzl/oracle-free:23-slim` | Docker Hub 社区 | ✅ **开箱即用**（已验证 23.26.3.0.0） | 23ai Free、快速测试 |
| `lhrbest/oracle19clhr_rpm_db_12.2.0.3:2.0` | 阿里云第三方仓库 | ⚠️ 需按本文绕过 systemd/手工建库 | 需要 **19c** 的场景 |
| 官方 `container-registry.oracle.com` | Oracle 官方 | 需 Oracle SSO 登录 | 生产正式版 |

建议：默认仍用 gvenzl（省事）；需要 19c 时用 lhrbest + 本文流程。
**注意 lhrbest 是第三方个人仓库镜像，无官方保证，生产使用前必须自行审计内容与许可。**

## 6. 108 镜像清理记录（2026-11-03）

| 删除项 | 释放 |
|---|---|
| `03-cluster-twemproxy1/2`（memcached 集群测试残留） | 734M |
| `twemproxy-arm64:0.5` | 346M |
| `memcached-builder` x86_64+aarch64、`mysql-builder` | 2.5G |
| 悬空镜像 + 构建缓存 | 1G |
| `memcached:1.6.38-alpine` | 13.5M |

镜像 23 → 12 个，占用 6.6G → 3.8G；磁盘可用 75G（后拉入 19c 镜像 16.5G，仍余 ~58G）。
保留：`gvenzl/oracle-free:23-slim`、`mysql:8.0`、`redis:7.2`、`nginx`、
`memcached:1.6-alpine`、`ubuntu:22.04`、`centos:7.6.1810`/`7.9.2009`、`arm64v8/centos:7` 等运行时镜像。
