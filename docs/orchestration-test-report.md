# 编排形态真机测试报告（Redis / Nginx / MySQL / Oracle）

> 测试时间：2026-10-31
> 测试机：**10.24.36.108**（Debian 12 / Docker 28.5.2 / 8G 内存，root 经 sudo）
> 与 **43.153.141.50**（Debian 12 / Docker 27.5.1 / **2C1.8G**，日本）
> 结论：**Redis / Nginx / MySQL / Oracle 四种中间件的 Docker 编排形态全部测试通过**；
> 过程中发现并修复 2 个 MySQL 编排 bug（详见第四节）。ARM（51）上的编排形态按计划后续再做。

## 1. 测试矩阵

| 中间件 | 形态 | 108（x86） | 50 日本（x86） | 说明 |
|---|---|---|---|---|
| Redis | 02-docker 单机 | ✅ | ✅ | 双机 set/get、auth、healthy |
| Redis | 03-sentinel 1主2从3哨兵 | ✅ | —（内存不足） | 含**故障转移演练** |
| Redis | 04-cluster 3主3从 | ✅ | — | 16384 slots、读写带 -c 重定向 |
| Nginx | 02-docker 单机 | ✅ | ✅ | HTTP 200（日本用 8080 override，见 3.2） |
| Nginx | 03-ha-keepalived | ⏸ 未测 | ⏸ 未测 | **需要同网段双机 + VIP**，两台测试机在不同网段，环境不具备 |
| MySQL | 02-docker 单机 | ✅ | ✅ | 8.0.46，建库建表插入查询 |
| MySQL | 03-master-slave 一主二从 | ✅ | —（内存不足） | GTID 复制 + `verify.sh` 数据级校验 |
| Oracle | 01-docker 23ai Free | ✅ | —（内存不足） | 23.26.3.0.0，FREEPDB1 READ WRITE |
| MQTT | 全部形态 | ⏸ 未测 | ⏸ 未测 | 本轮未覆盖 |
| Memcached | 全部形态 | ✅（前序已完成） | ✅ | 见 `memcached-test-report.md` / `memcached-arm-test-report.md` |

## 2. 各形态验证明细

### Redis 02-docker（双机）

- `manage.sh docker deploy` → 容器 healthy；`redis-cli -a *** set/get` 正确；`redis_version:7.2.17`

### Redis 03-sentinel（108）

- `deploy.sh` 生成 6 份配置并启动：master(6379) + replica1/2(6380/6381) + sentinel1/2/3(26379-26381)
- 主从复制：master `connected_slaves:2`，两副本 `state=online`
- **故障转移演练**（`failover-test.sh`）：停主库 → 哨兵提升新主 → 剩余副本 `master_link_status:up`
- 旧主 `docker start` 后**自动转从**（`role:slave` 指向新主，链路最终 up）

### Redis 04-cluster（108）

- `create-cluster.sh` 一键 6 节点：`cluster_state:ok`、`cluster_slots_assigned:16384`、3 主 3 从
- `-c set/get` 跨槽重定向读写正确

### Nginx 02-docker（双机）

- `manage.sh docker deploy` → `nginx/1.30.6`，HTTP 200，页面标题符合预期
- 日本机 80 被系统 nginx 占用，用 compose override 改 8080（见 3.2）

### MySQL 02-docker（双机）

- 8.0.46 healthy；建库建表插入查询通过（日本机仅 ~900M 可用内存也能跑）

### MySQL 03-master-slave（108）

- `setup-replication.sh`：三容器就绪 → 建 repl 账号 → 两从库 `CHANGE REPLICATION SOURCE`（GTID 自动定位）
- `verify.sh` 数据级校验：**master(2) = slave1(2) = slave2(2)**

### Oracle 01-docker（108，23ai Free）

- 镜像 `gvenzl/oracle-free:23-slim`（1.96GB），容器约 4 分钟就绪
- **Version 23.26.3.0.0**；`FREEPDB1` READ WRITE；SYSTEM/SYSAUX/UNDOTBS1/TEMP/USERS 全 ONLINE
- `appuser` 可连 `FREEPDB1`（compose 的 APP_USER 生效）
- ⚠️ EM Express(5500) 默认不监听（XDB 端口为 0），启用方法已写入 `oracle/01-docker/README.md`

## 3. 环境适配与限制

### 3.1 日本机器（2C1.8G）

- Redis/Nginx 单机、MySQL 单机可跑；**MySQL 主从（3 实例）与 Oracle（需 ~2.5G）跑不动**，已安排在 108 验证。
- 该机已有系统 nginx 占用 80，测试用 8080。

### 3.2 Nginx 端口 override 的正确写法

compose 的 `ports` 列表**默认合并行为是追加**，直接写 `- "8080:80"` 的 override 文件
不会替换基文件的 `80:80`（会导致既绑 80 又绑 8080，80 冲突依旧失败）。
必须用 YAML 的 `!override` 标签整体替换：

```yaml
services:
  nginx-web:
    ports: !override
      - "8080:80"
```

### 3.3 Nginx 03-ha 未测原因

Keepalived 双机 VIP 漂移要求两节点**同一二层网络**；108（10.24.36.108）与日本
（43.153.141.50）分属不同网段，无法构造该场景。建议后续在同网段找两台机器补测。

## 4. 测试中发现并已修复的问题（版本 1.2）

### 4.1 `super_read_only = ON` 阻断 MySQL 镜像首次初始化

- **现象**：从库容器重启循环，`ERROR 1290 ... running with the --super-read-only option`，
  root 密码设置失败、从库无法登录（`Access denied`）。
- **根因**：MySQL 的 `read_only` 对**账户管理语句有豁免**（官方镜像初始化可完成），
  但 `super_read_only` **没有该豁免**。原配置注释中"不影响初始化"的说法是错的。
- **修复**：两个从库 my.cnf 移除 `super_read_only`，仅保留 `read_only = ON`；
  实测移除后初始化恢复正常。详见 `mysql/03-master-slave/README.md`「已知问题」。

### 4.2 配置文件「全局可写」被 MySQL 直接忽略

- **现象**：`@@SERVER_ID` 恒为 1、`@@GTID_MODE=OFF`，
  `CHANGE REPLICATION SOURCE` 报 `ERROR 1777 ... GTID_MODE = OFF`。
- **根因**：MySQL 8.0 安全策略——**o+w 的配置文件被直接忽略**
  （`my_print_defaults` 打 `[Warning] World-writable config file ... is ignored`）。
  Windows 打包/scp 常把文件权限带成 666。
- **修复**：`setup-replication.sh` 与 `manage.sh`（docker/ms 两个 deploy 路径）
  启动前统一 `chmod 644 conf/*.my.cnf`。

### 4.3 排障经验（已写入文档）

- `mysqladmin ping` **即使密码错误也返回 `mysqld is alive`**，compose 的 healthcheck
  通过并不代表 root 密码可用；判断就绪要用 `mysql -uroot -p<密码> -e 'SELECT 1'`。
- 判断 MySQL 配置是否生效，用 `docker exec <容器> my_print_defaults mysqld`
  （能看到警告）或直接查 `@@变量`，不要只看容器 healthy。

## 5. 阿里云 Oracle 9r 镜像的结论

用户提到"阿里云有个 9r 镜像"。实测调研结论：

- Oracle **没有 9r 这个版本号**；多引擎搜索（Bing/Sogou/DuckDuckGo）均无
  "阿里云 Oracle 9r" 的有效结果。
- 阿里云公开 registry（`registry.cn-hangzhou.aliyuncs.com`）上可见的 Oracle 镜像只有
  `helowin/oracle_11g` 与 `qida/oracle-xe-11g`（均为 11g，年代久远）；
  API 查询需鉴权（401），无法枚举全量。
- 本项目 Oracle 编排默认使用 `gvenzl/oracle-free:23-slim`（23ai Free），
  已在 108 实测可用，故未采用阿里云镜像。如确有内网/合规要求需指定镜像，
  提供准确地址后可再评估替换。

## 6. 遗留事项

1. **ARM（51）上的编排形态**：Redis/Nginx/MySQL/Oracle 的 aarch64 镜像与 compose
   均未在麒麟上验证（51 无外网，需先在 108 buildx 构建或经内网镜像源）。
2. **Nginx 03-ha**：需同网段双机。
3. **MQTT（EMQX）编排形态**：`middleware-deploy/mqtt` 未测（`emqx-docker-build`
   的离线包链路已在 108+51 双端验证过，两者互补）。
4. 各中间件 `01-standalone`（裸机）形态未测。
