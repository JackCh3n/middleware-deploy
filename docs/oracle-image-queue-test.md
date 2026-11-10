# lhrbest Oracle 镜像队列测试结果（108 / Debian 12 / cgroup v2）

> 测试时间：2026-11-03 ~ 2026-11-04
> 目的：对两篇文章列出的阿里云 lhrbest Oracle 镜像**逐个**实测，不臆测。
> 方法：每个镜像 拉取（重试循环）→ 启动（文章参数）→ cgroup v2 绕过 → 建库/启动验证 → 记录 → 删镜像腾空间。

## 一、队列与结果总表

| # | 镜像 | 大小 | 拉取 | 启动 | systemd | 建库 | 连接验证 | 结论 |
|---|---|---|---|---|---|---|---|---|
| 0 | oracle19clhr_rpm_db_12.2.0.3:2.0（19c） | 16.5G | ✅ 重试后成功 | ✅ | ❌ 冻结 | ✅ 手工 CDB | ✅ 19.0.0.0.0 + CRUD + SYSDBA | **完全可用（需绕过）**，详见 [oracle-aliyun-image-test.md](oracle-aliyun-image-test.md) |
| 1 | oracle23cfree:1.0（23c free） | 11.9G | ✅ 一次成功 | ✅ | ⚠️ degraded | ✅ 手工 CDB | ✅ 23.0.0.0.0 + CRUD + SYSDBA | **完全可用**；**SID 必须 FREE**（ORA-00441） |
| 2 | oracle21c_ee_db_21.3.0.0:latest（21c） | 16.3G | ✅ 一次成功 | ✅ | ❌ 冻结 | ⚠️ CDB 可建/PDB 字典不全 | ⚠️ CDB$ROOT 可用/PDB 不可用 | **部分可用**：CDB$ROOT 完整，PDB 报 ORA-06553 |
| 3 | oracle18clhr_rpm_db_12.2.0.2:2.0（18c） | 16.9G | ✅ 一次成功 | ✅ | ❌ 冻结 | ⚠️ CDB 失败/非 CDB 成功 | ✅ 18.0.0.0.0 + 连接 + 端口映射 | **非 CDB 可用**；CDB 报 ORA-65093 |
| 4 | oracle_12cr2_ee_lhr_12.2.0.1:2.0（12c R2） | ~16G | ✅ 一次成功 | ✅ | ❌ 冻结 | ⚠️ CDB 未试/非 CDB 成功 | ✅ 12.2.0.1.0 + READ WRITE | **非 CDB 可用** |
| 5 | oracle_12cr1_ee_lhr_12.1.0.2:2.0（12c R1） | 16.9G | ✅ 一次成功 | ✅ | ❌ 冻结 | ⚠️ CDB 失败 ORA-65093/非 CDB 成功 | ✅ 12.1.0.2.0 + READ WRITE | **非 CDB 可用**；12.1 不支持 LOCAL UNDO |
| 6 | oracle_11g_ee_lhr_11.2.0.4:2.0（11g） | ~10G | ✅ 一次成功 | ❌ **Exited(139) 段错误** | — | — | — | **不可用**：连 /bin/bash 都段错误，userspace 与内核 6.18 不兼容 |
| 7 | oracle_10g_ee_lhr_10.2.0.5:2.0（10g） | ~8G | ✅ 一次成功 | ❌ **Exited(139) 段错误** | — | — | — | **不可用**：同 11g |
| 8 | oracle_10g_ee_lhr_10.2.0.1:2.0（10g 旧） | ~8G | ✅ 一次成功 | ❌ **Exited(139) 段错误** | — | — | — | **不可用**：同 11g |
| 9 | oracle19clhr_asm_db_12.2.0.3:2.0（19c ASM） | — | — | — | — | — | — | 需宿主机 oracleasm/kmod，不适用于容器场景 |

## 二、逐版本关键差异（逐个测试才暴露的事实）

### 1. 19c rpm 版 —— 完全可用（基准参照）
- OL7 + systemd，cgroup v2 下冻结，需手工建库。
- `CREATE DATABASE ... enable pluggable database LOCAL UNDO ON` **直接成功**，
  PDB$SEED 自带完整字典，PDB 克隆即可用。
- 详见 [oracle-aliyun-image-test.md](oracle-aliyun-image-test.md)。

### 2. 23c free 版 —— 完全可用，但 SID 强制 FREE
- 基镜像为 **Oracle Linux 8.7**（非 OL7），systemd 为 degraded 而非完全冻结。
- ORACLE_HOME 为 `/opt/oracle/product/23c/dbhomeFree`（**不是 dbhome_1**，
  目录探测必须兼容）。
- **ORA-00441: Oracle Free Edition SID violation. Expected:free** ——
  23c Free 版强制 SID 必须为 `free`，用 ORCLCDB 建库直接失败。
  正确参数：SID=FREE、PDB=FREEPDB1。
- 手工 CDB 建库流程与 19c 相同，catalog 后可正常 CRUD、SYSDBA 远程登录。

### 3. 21c —— 部分可用（CDB 可建、PDB 字典不全）
- ORACLE_HOME 为 `/u01/app/oracle/product/21c/dbhome_1`（OL7 风格）。
- CDB$ROOT 手工建库成功，`all_objects` 23113 条，DUAL/PL/SQL 正常。
- **PDB 不可用**：克隆自 PDB$SEED 的 PDB 报
  `ORA-06553: PLS-213: package STANDARD not accessible`。
- 根因：**21c 的 PDB$SEED 不带完整字典**，需在 seed 里补跑
  catalog/catproc（19c 不需要）。补跑时有两个坑：
  1. seed 默认 READ ONLY，必须 `close immediate` 后再
     `open read write`（直接 open 会报 ORA-65019 already open 且保持只读，
     后续 catalog 全部 ORA-16000）；
  2. 残留会话会造成 catalog 内 ORA-04020 死锁，需先杀净 oracle 进程
     并清理 IPC（ipcs -m/-s）。
- 结论：21c 要用 PDB 的话，必须额外做 PDB$SEED catalog 补跑。

### 4b. 12c R1 / R2 —— 非 CDB 可用，CDB 失败（同 18c）
- 12cr1（12.1.0.2）与 12cr2（12.2.0.1）的 CDB 建库同样报
  `ORA-65093: multitenant container database not set up properly`，
  与 18c 同症；改非 CDB 后均成功（12.1.0.2.0 / 12.2.0.1.0，READ WRITE，连接验证通过）。
- **12.1 不支持 `LOCAL UNDO ON`**（12.2 才引入），建库语句必须去掉该子句，
  测试脚本已按版本分支处理。
- 规律：**12.1 / 12.2 / 18c 这批镜像 CDB 建库均失败，19c / 21c / 23c 成功**；
  失败者按非 CDB 单库使用没有问题。

### 4. 18c —— 非 CDB 可用，CDB 失败
- ORACLE_HOME 为 `/opt/oracle/product/18c/dbhome_1`。
- **CDB 建库失败**：`ORA-65093: multitenant container database not set up properly`
  （试过带/不带 seed 子句、带/不带 pfile CDB 参数均失败）。
- **非 CDB 建库成功**：去掉 `enable pluggable database` 后
  `CREATE DATABASE ... LOCAL UNDO ON` 直接成功，catalog/catproc 正常，
  监听、连接（18.0.0.0.0，READ WRITE）、宿主端口映射全部通过。
- 结论：18c 按非 CDB 单库使用没有问题；要 CDB 需另找原因
  （可能与该镜像的构建方式有关）。

### 5. 11g / 10g —— 在现代内核上根本无法启动（段错误）
- 三个镜像（11.2.0.4、10.2.0.5、10.2.0.1）拉取都成功，但容器**启动即
  Exited(139)**（SIGSEGV）。
- 进一步把入口改成 `/bin/bash -c 'echo ALIVE; sleep 20'`（去掉 init、
  去掉 --privileged）**仍然 Exited(139)**，连一行输出都没有——说明不是
  systemd 的问题，而是镜像里的**基础二进制（bash/glibc）本身就段错误**。
- 根因：这批镜像的 userspace 太老（Oracle 10g/11g 时代，glibc 2.5~2.12），
  依赖旧内核的 vsyscall/系统调用行为；108 的内核为 **6.18**，默认 vsyscall
  模式不再兼容，导致 exec 即段错误。
- 结论：**10g/11g 镜像不能在本机（现代内核）运行**。若确需使用，要么换
  老内核宿主（如 CentOS 7 / 内核 3.10~4.x），要么在内核启动参数加
  `vsyscall=emulate`（宿主级改动，需单独评估），要么改用官方/社区维护的
   newer 基础镜像重打包。本次不做宿主内核改动。

### 6. 补充：文章来源的 helowin/oracle_11g（summerking1 博客）—— 同样不可用
用户另提供一篇博客（summerking1.github.io）用的 11g 镜像
`registry.cn-hangzhou.aliyuncs.com/helowin/oracle_11g`（自带预建库 SID=helowin），
单独实测，链路如下：
1. **Docker 28 拒绝拉取**：该镜像是 **schema1/v1 老格式**，Docker 28 已移除支持
   （报 "Docker Image Format v1 ... support has been removed"）。crane 也不支持
   schema1（issue #377）。
2. **skopeo 转换成功**：`apt install skopeo` 后
   `skopeo copy docker://... docker-archive:/vol1/helowin11g.tar:...` 转成 schema2
   并 `docker load` 成功（6.5G）。
   - 坑：skopeo 临时 blob 硬编码写 /var/tmp（系统盘 32G），曾把系统盘写满 100%；
     通过临时 `mount --bind /vol1/sk-tmp /var/tmp` 解决，完成后已 umount 恢复。
3. **运行仍段错误**：load 后 `docker run`（含改 `--entrypoint /bin/bash`）均
   **Exited(139)**，连一行输出都没有。
4. 结论：与 lhrbest 11g 同因——**11g 的 userspace 与内核 6.18 不兼容（vsyscall）**，
   与镜像来源/格式无关。换镜像源救不了 11g；要跑 11g 需老内核宿主或
   `vsyscall=emulate` 启动参数（宿主级改动，未做）。

## 三、通用结论（对全部镜像成立）

1. **全部镜像的 systemd 在 cgroup v2 宿主上都不正常工作**（OL7 镜像冻结，
   OL8 镜像 degraded），官方文档的 `docker run ... init` 一键用法均不可用，
   必须手工建库/启动。
2. **手工建库通用要点**：
   - pfile 用 `sga_target` 而非 `memory_target`（Docker /dev/shm 默认 64M，
     MEMORY_TARGET 报 ORA-00845）；
   - 用 OMF（`db_create_file_dest`）避免文件路径与 seed 子句冲突
     （ORA-65005）；
   - SQL 脚本必须 LF 换行、单行语句（CRLF/多行会被 sqlplus 拆散报 SP2-0734）；
   - catalog 日志里大量 ORA-00942/01432/04043 是正常噪音；
   - 远程 SYSDBA 需 orapwd 密码文件（本地 OS 认证不受影响）。
3. **每个版本的 ORACLE_HOME、SID 约束、CDB 支持度都不同**，
   脚本必须按版本适配，不能一套参数通用。

## 四、记录规则

- 「建库」列：✅ 手工 / ✅ DBCA / ❌ 失败（原因记入备注）
- 「连接验证」：sqlplus 经监听完成一次查询 + 建表插入即记 ✅
- 每个镜像测完立即 `docker rmi` 释放磁盘（除非结论需要保留）
