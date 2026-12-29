# Oracle Database 运维子方案总览

> **重要许可说明**：Oracle Database 标准版/企业版（SE2/EE）用于**生产环境必须购买 Oracle 商业许可**
> （按 CPU 或命名用户计费），未购许可在生产运行为许可违规，存在合规与审计风险。
> **开发/测试环境推荐使用 Oracle Database 23ai Free**（Oracle 官方免费发行版），本方案
> Docker 形态采用社区广泛使用的 `gvenzl/oracle-free` 镜像交付。生产正式库请选用
> `02-standalone` / `03-dataguard` 的 19c 方案并完成许可采购。

## 一、三种部署形态

| 形态 | 目录 | 版本/交付方式 | 适用场景 | 复杂度 |
|------|------|---------------|----------|--------|
| Docker 容器 | `01-docker/` | 23ai Free（gvenzl 社区镜像，`docker compose up -d`） | 开发、测试、中间件联调、CI 环境 | 最低 |
| 裸机静默安装 | `02-standalone/` | 19c EE 单实例（rpm preinstall + runInstaller 静默 + dbca 静默） | 无容器环境的生产/准生产单机 | 中（需人工下载安装包） |
| Data Guard | `03-dataguard/` | 19c EE 主备物理备库（DG broker 管理） | 生产高可用、容灾 | 高（需两台裸机） |

选型建议：能接受容器即用 `01-docker`；生产单机用 `02-standalone`；生产要求高可用/容灾用
`03-dataguard`（其主备两台机器的 19c 软件安装复用 `02-standalone` 脚本）。

> 官方下载页（需 Oracle 账号）：`https://www.oracle.com/database/technologies/oracle19c-linux-downloads.html`。
> 注意：Oracle Database 19c Linux 官方仅提供 **x86_64** 安装包（`LINUX.X64_193000_db_home.zip`），无 ARM64（aarch64）版本；本目录 19c 裸机/Data Guard 方案仅支持 x86_64。

## 二、端口表

| 端口 | 协议 | 用途 |
|------|------|------|
| 1521 | TCP | TNS 监听（SQL*Net / JDBC / 所有客户端连接） |
| 5500 | TCP | EM Express（HTTPS 管理控制台，Docker 形态已映射） |

## 三、验证方式（三种形态通用）

```bash
# 1) 版本确认（期望输出 Oracle Database 19c / 23ai 的 banner）
sqlplus / as sysdba        # Docker 形态：sqlplus appuser/密码@//localhost:1521/FREEPDB1
SQL> select banner_full from v$version;

# 2) 打开状态（单机/主库期望 READ WRITE；DG 物理备库期望 READ ONLY WITH APPLY）
SQL> select open_mode, database_role from v$database;

# 3) 监听状态
lsnrctl status             # Docker 形态：docker exec oracle-free lsnrctl status
```

## 四、Data Guard 名词速查

| 名词 | 含义 |
|------|------|
| primary / standby | 主库（读写、对外服务）/ 物理备库（主库的块级一致副本，可只读查询或应用日志） |
| switchover / failover | 计划内主备角色互换（无损、可逆、可反复演练）/ 主库故障后备库紧急接管（可能丢最后一段日志，原主库需重建才能回接） |
| LGWR SYNC / ASYNC | 重做日志传输模式：SYNC 同步（主库提交需等备库收到日志才返回，接近零丢失）/ ASYNC 异步（不等备库，性能优先） |
| AFFIRM | 备库确认日志已**写入磁盘**（standby redo log 落盘）后才向主库回 ack，与 SYNC 搭配构成最大保护模式 |
| FAL | Fetch Archive Log，备库发现归档缺口时按 `fal_server` 指向的对端自动回补缺失归档 |

## 五、目录结构

```
oracle/
├── README.md                  # 本文件：总览/选型/端口/验证方式/DG 名词
├── 01-docker/                 # Docker：Oracle 23ai Free（开发/测试）
│   ├── docker-compose.yml
│   └── README.md
├── 02-standalone/             # 裸机：19c EE 静默安装（单实例）
│   ├── install-oracle-19c.sh  # 一键静默安装脚本
│   ├── db_install.rsp         # runInstaller 响应文件
│   ├── oracle.service         # systemd 开机自启服务
│   └── README.md
└── 03-dataguard/              # 裸机：19c Data Guard 主备（高可用）
    ├── README.md
    ├── primary-setup.sh       # 主库初始化（FORCE LOGGING/参数/standby 日志组）
    ├── create-standby.sh      # 备库构建（RMAN DUPLICATE FROM ACTIVE DATABASE）
    ├── enable-dg-broker.sh    # 启用 DG broker
    └── switchover-test.sh     # 计划内切换演练
```

## 六、密码约定

所有脚本与编排文件中默认密码统一为 `ChangeMe_123`（SYS/SYSTEM/APP_USER 等），
**上线前必须修改**；各脚本把密码集中在文件顶部变量区，具体位置见各目录 README。

## 七、一键运维（manage.sh）

三种部署形态的统一运维入口，用法：`./manage.sh <形态> <动作> [参数] [-y]`，
形态取值 `docker` / `standalone` / `dg`。随时执行 `./manage.sh help` 查看完整中文用法矩阵。

动作矩阵：

| 形态 | 动作 | 说明 |
|------|------|------|
| docker | `deploy` | `docker compose up -d` 并轮询容器日志出现 `DATABASE IS READY TO USE`（最长 600 秒） |
| docker | `status` / `upgrade <新tag> [-y]` / `backup [目录]` | 容器状态与连接提示 / sed 换镜像 tag 后重建（如 `23-slim→23.6-slim`）/ 输出 expdp、RMAN 备份命令（给目录则生成可执行脚本） |
| standalone | `deploy` | 检查 root 与安装包后透传 `02-standalone/install-oracle-19c.sh` |
| standalone | `status` / `upgrade` / `backup [目录]` | 实例打开模式 + 监听摘要 / 打印 19c RU 补丁与 DBUA 升级步骤（不自动执行）/ RMAN 全备模板 |
| dg | `deploy` | 三步部署向导；`deploy dg setup` / `deploy dg standby` / `deploy dg broker pri\|std` 在本机直接执行对应脚本 |
| dg | `status` | 本库角色（`v$database`）+ `dgmgrl` SHOW CONFIGURATION |
| dg | `switchover [目标] [-y]` | **计划内无损切换**（默认切到 orclstd，转调 `03-dataguard/switchover-test.sh`；切回传 `orclpri`） |
| dg | `failover [目标] [-y]` | **主库宕机后故障接管**（默认 orclstd 升主，转调 `03-dataguard/failover.sh`；自动校验原主库确已不可达，并打印原主库恢复后 FLASHBACK/重建回接步骤） |
| dg | `upgrade` / `backup [目录]` | 打印 DG 滚动升级路线（先备库 RU → switchover → 原主库 RU）/ RMAN 模板（建议在备库备份） |

典型示例：

```bash
./manage.sh docker deploy                  # 起容器并等待就绪（打印连接串）
./manage.sh dg status                      # 查看主备角色与 broker 同步状态
./manage.sh dg switchover -y               # 一键计划内切换：orclstd 升主（无损、可逆）
./manage.sh dg switchover orclpri -y       # 切回原主库
./manage.sh dg failover -y                 # 主库宕机，备库紧急接管（打印原主库善后步骤）
./manage.sh docker upgrade 23.6-slim -y    # 容器镜像升级
```

`-y` 说明：破坏性动作（`dg switchover` / `dg failover` / `docker upgrade`）默认要求交互输入
`yes` 确认；追加 `-y`（位置不限）可跳过确认用于自动化，请确认已知晓影响后再使用。
`switchover` 与 `failover` 的本质区别：前者无损可逆、可反复演练；后者是主库故障时的
单方面接管，原主库恢复后**不能直接回接**，必须 FLASHBACK DATABASE 或 RMAN 重建为备库
（failover 动作结束时会在屏幕上打印完整善后步骤）。
