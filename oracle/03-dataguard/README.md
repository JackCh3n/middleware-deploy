# 03-dataguard：Oracle 19c Data Guard 物理备库（主备高可用）

示例拓扑（两台裸机，均按 `../02-standalone/` 完成 19c 安装）：

| 角色 | IP | db_name | db_unique_name | TNS 别名 |
|------|----|---------|----------------|----------|
| 主库 primary | 192.168.10.31 | orcl | orclpri | pri |
| 备库 standby | 192.168.10.32 | orcl | orclstd | std |

传输模式：LGWR SYNC AFFIRM（同步传输 + 备库落盘确认，主库提交前等待备库收到日志，接近零丢失）。

## 一、架构图

```
  primary  192.168.10.31 (orclpri, 读写)          standby  192.168.10.32 (orclstd, 只读+实时应用)
  +--------------------------------+              +----------------------------------+
  |  业务读写流量                    |              |  只读查询 / 灾备接管              |
  |                                |              |                                  |
  |  online redo log               |  LGWR SYNC   |  RFS 进程接收                     |
  |       |                        |  AFFIRM      |       |                          |
  |       +------------------------|------------->|  standby redo log                 |
  |            (TNS 服务名 std, 端口 1521)         |       |                          |
  |                                |              |       v                          |
  |  归档缺口时 FAL 回补             |  <---------- |  MRP 进程实时应用 -> 数据文件      |
  +--------------------------------+   FAL 请求    +----------------------------------+
       主库 fal_server=std（角色互换后生效）            备库 fal_server=pri（当前回补源）
```

## 二、前置条件清单

- [ ] 两台都已按 `../02-standalone/` 装好 19c：**主库完整安装（含 dbca 建库）**；
      **备库仅安装软件**（`SOFTWARE_ONLY=1 bash install-oracle-19c.sh`，不建库）
- [ ] 主库已开启归档模式（ARCHIVELOG）并 FORCE LOGGING（`primary-setup.sh` 会检查/设置，
      若为 NOARCHIVELOG 需先在 mount 状态切换归档，见脚本提示）
- [ ] 两台 `$ORACLE_HOME/network/admin/tnsnames.ora` 均已配置 `pri`、`std` 两个别名，
      且互相 `tnsping` 可通（1521 防火墙放行），条目模板：

  ```
  PRI =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = TCP)(HOST = 192.168.10.31)(PORT = 1521))
      (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = orcl))
    )

  STD =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = TCP)(HOST = 192.168.10.32)(PORT = 1521))
      (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = orcl))
    )
  ```

- [ ] 主备密码文件一致：备库直接拷贝主库 `$ORACLE_HOME/dbs/orapworcl`
     （`create-standby.sh` 会尝试自动 scp，失败则按提示手工拷贝）
- [ ] 两台 /etc/hosts 互相可解析；时间同步（chrony/ntp）
- [ ] 脚本顶部变量按实际环境修改（IP、`SYS_PASS` 默认 `ChangeMe_123` 必须修改）

## 三、实施顺序

| 步骤 | 脚本 | 执行位置 | 作用 |
|------|------|----------|------|
| 1 | `primary-setup.sh` | 主库 192.168.10.31（root） | FORCE LOGGING/归档检查/DG 参数/standby 日志组 |
| 2 | `create-standby.sh` | 备库 192.168.10.32（root） | 拷贝密码文件、RMAN DUPLICATE 构建物理备库并开启实时应用 |
| 3 | `enable-dg-broker.sh std` | 备库（root） | 备库启动 broker（仅设参数） |
| 4 | `enable-dg-broker.sh pri` | 主库（root） | 主库启动 broker 并创建/启用 DG 配置 |
| 5 | `switchover-test.sh` | 任意一台（root） | 计划内主备切换演练 |

## 四、参数速查表

| 参数 | primary 值 | standby 值 | 作用 |
|------|-----------|-----------|------|
| db_unique_name | orclpri | orclstd | DG 拓扑内每个库的唯一标识 |
| log_archive_config | DG_CONFIG=(orclpri,orclstd) | 同左 | 声明 DG 拓扑成员，双向认证 |
| log_archive_dest_2 | SERVICE=std LGWR SYNC AFFIRM VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=orclstd | SERVICE=pri LGWR SYNC AFFIRM VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=orclpri | 重做日志传输目的地与传输/确认模式；备库侧配置在角色互换（变为主库）后生效 |
| fal_server | std | pri | 归档缺口回补来源（指向对端） |
| standby_file_management | AUTO | AUTO | 主库数据文件变更自动在备库同步创建/删除 |
| dg_broker_start | true | true | 启动 DG broker 守护进程（DMON），dgmgrl 管理的前提 |

## 五、演练命令

```bash
# 配置总览（SUCCESS 即正常；主备角色一目了然）
dgmgrl sys/密码@pri "show configuration"

# 计划内切换（无损、可来回切）—— 即 switchover-test.sh 做的事
dgmgrl sys/密码@pri "switchover to orclstd"

# 故障切换（主库失效时的紧急接管）
dgmgrl sys/密码@std "failover to orclstd"

# 主备应用进度对比（两边分别执行，sequence# 应一致或差 1-2 以内）
sqlplus / as sysdba -L <<'EOF'
select database_role,open_mode from v$database;
select max(sequence#) from v$archived_log;
select * from v$archive_gap;
EOF
```

**switchover 与 failover 区别（一句话）**：switchover 是计划内无损的主备角色互换（双方参与、
可反复来回切）；failover 是主库不可用时备库单方面接管（SYNC 模式基本不丢数据，ASYNC 可能丢
最后一段日志，且原主库需重建/闪回才能重新加入 DG）。

密码说明：本目录所有脚本顶部 `SYS_PASS` 默认 `ChangeMe_123`，**使用前必须修改**；
若密码含 `/` `@` 等特殊字符，请同步调整脚本中连接串的写法。
