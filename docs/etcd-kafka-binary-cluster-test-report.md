# etcd / Kafka 裸机二进制 3 节点集群真机测试报告

- 测试日期：2026-12-28
- 测试环境：VMware Workstation 虚机 `100` / `101` / `102`（CentOS 7.9 x86_64，均以 root 执行）
- 部署形态：`etcd/04-cluster-binary`（etcd v3.7.5 + systemd）、`kafka/04-cluster-binary`（Kafka 4.4.0 + Temurin JDK 21 + systemd）
- 节点地址（测试时实际 IP，101/102 为 DHCP）：
  - `etcd1` / `kafka1`：`192.168.40.100`
  - `etcd2` / `kafka2`：`192.168.40.167`
  - `etcd3` / `kafka3`：`192.168.40.178`

## 1. 测试准备

1. 三台虚机恢复后确认网络、时钟正常，分别放置 `etcd/04-cluster-binary`、`kafka/04-cluster-binary`、各中间件 `manage.sh` 及离线安装包到 `/root/mw-test/` 与 `/usr/local/src/`；
2. 离线安装包 SHA256 与脚本内置值一致：
   - `etcd-v3.7.5-linux-amd64.tar.gz`：`c94423a71b2fd7ce4f291968ae7d7bc76194ee16b99d2d8a83001f25f64712b4`
   - `kafka_2.13-4.4.0.tgz`：`5d46df16e8dbd228fed83c3e6fc4306916cf3d9156184a7fc2462e9ad9711a7d`
   - `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`：`bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e`
3. 三台虚机 firewalld 默认拦截节点间端口，按 README 放通 `2379/2380`（etcd）与 `9092/9093`（Kafka）后开始验证；
4. 两台 DHCP 虚机 `/etc/hosts` 缺少本机主机名映射，Kafka CLI 出现 18~19 秒启动耗时（见第 4 节），已在安装脚本中自动补充 `127.0.0.1 <hostname>`。

## 2. etcd 裸机二进制集群验证结果

部署命令（三台分别执行，节点列表三台一致）：

```bash
ETCD_CLUSTER_NODES="etcd1=192.168.40.100,etcd2=192.168.40.167,etcd3=192.168.40.178" \
  bash etcd/04-cluster-binary/install-etcd-node.sh
```

| 验证项 | 结果 |
| --- | --- |
| 三台节点安装、systemd 启动、2379 监听 | 通过（`etcd Version: 3.7.5`，离线包 + SHA256 校验） |
| `verify.sh`：`endpoint health --cluster` | 通过：3/3 健康 |
| `verify.sh`：`member list` | 通过：3 个 `started` 成员 `etcd1/etcd2/etcd3`，client/peer 地址与节点列表一致 |
| `verify.sh`：Leader 检查 | 通过：逐节点 `endpoint status -w fields` 比较 `MemberID==Leader`，恰好 1 个 leader（多次重启后正常选主） |
| `verify.sh`：跨节点读写 | 通过：etcd1 写、etcd2/etcd3 读一致，测试 key 已删除 |
| `manage.sh cluster-binary status` | 通过：本机 systemd、三节点 health/status/member 均正常 |
| `manage.sh cluster-binary verify` | 通过 |
| `manage.sh cluster-binary upgrade 3.7.6` | 通过：输出逐节点滚动升级步骤（不自动执行） |
| `manage.sh cluster-binary restart`（102 节点） | 通过：重启后集群恢复，`verify.sh` 通过 |
| 故障演练：停 leader 节点（102） | 通过：剩余 etcd1/etcd2 仍健康并自动选出新 leader，`put/get/del` 正常；`systemctl start` 恢复后 `verify.sh` 通过 |
| 重复安装节点（100，`WAIT_CLUSTER_TIMEOUT=60`） | 通过：停止旧服务、替换二进制、保留 `/var/lib/etcd` 数据、重新启动并等待集群健康收敛，`verify.sh` 通过 |

## 3. Kafka 裸机二进制集群验证结果

部署命令（第 1 台生成 cluster id `sI63ES6FSruDTTTcb_CpZw`，第 2/3 台传入同一值）：

```bash
# 第 1 台
KAFKA_CLUSTER_NODES="kafka1=192.168.40.100,kafka2=192.168.40.167,kafka3=192.168.40.178" \
  bash kafka/04-cluster-binary/install-kafka-node.sh
# 第 2/3 台
KAFKA_CLUSTER_NODES="kafka1=192.168.40.100,kafka2=192.168.40.167,kafka3=192.168.40.178" \
  KAFKA_CLUSTER_ID="sI63ES6FSruDTTTcb_CpZw" \
  bash kafka/04-cluster-binary/install-kafka-node.sh
```

| 验证项 | 结果 |
| --- | --- |
| 三台节点安装（Temurin JDK 21 + Kafka 4.4.0 + systemd + 静态 voters + 首次 format） | 通过；三节点 cluster id 一致，voters=`1@192.168.40.100:9093,2@192.168.40.167:9093,3@192.168.40.178:9093` |
| `verify.sh`：metadata quorum | 通过：`ClusterId`/`LeaderId` 非空，`CurrentVoters` 3 个 `"id"` 且包含三个节点 `IP:9093` |
| `verify.sh`：broker 注册 | 通过：`192.168.40.100/167/178:9092` 三个 broker 均注册且 `isFenced=false` |
| `verify.sh`：测试 topic（3 分区/3 副本） | 通过：`PartitionCount=3`、`ReplicationFactor=3`、3 个分区 `Replicas=3` 且 `ISR=3`（`min.insync.replicas=2`） |
| `verify.sh`：跨节点读写 | 通过：向 `192.168.40.100:9092` 生产 3 条，从 `192.168.40.178:9092` 消费 3 条且内容一致，测试 topic 已删除 |
| 从 100 / 102 节点分别执行 `manage.sh cluster-binary verify` | 通过（102 修复 hosts 后耗时约 15 秒） |
| `manage.sh cluster-binary status` | 通过：本机 systemd、版本、metadata quorum、3 broker 注册与 topic 列表正常 |
| `manage.sh cluster-binary upgrade 4.5.0` | 通过：输出逐节点滚动升级步骤（不自动执行） |
| `manage.sh cluster-binary restart`（102 节点） | 通过：重启后集群恢复，`verify.sh` 通过 |
| 故障演练：停 kafka3（102） | 通过：剩余 2 节点保持 2/3 controller 多数派；测试 topic 的 3 个分区 ISR 收敛为 2（`Isr: 1,2`），`acks=all` 生产 3 条、从 kafka2 消费 3 条成功；恢复 kafka3 后 `verify.sh` 3 broker/ISR=3 通过 |
| 重复安装（100 未传参数，自动读取 `/etc/kafka/cluster.env`） | 通过：保留 `/var/lib/kafka/data` 与 `meta.properties`，跳过 format，沿用原 cluster id，集群健康收敛，`verify.sh` 通过 |
| 重复安装（101、102 节点） | 通过：补齐 `/etc/hosts` 主机名映射，跳过 format，集群恢复 3 broker/ISR=3 |

## 4. 发现的问题与修复

1. **etcd 逐台部署时安装脚本卡住**：`etcd.service` 为 `Type=notify`，etcd 只有在集群选出 leader 后才发送 READY；第 1 台启动时无多数派，`systemctl restart etcd` 一直阻塞（超过 180 秒），且后续重装时 `systemctl is-active` 对 `activating` 状态返回非 0 导致未停止旧进程、端口占用。
   - 修复：安装脚本改用 `systemctl --no-block restart etcd`，以 `MainPID` 存活 + 2379 端口监听判断本机启动成功；停止旧服务前同时检查 `ActiveState` 为 `active/activating/reloading`；`manage.sh cluster-binary start/restart` 同样使用 `--no-block` 并按进程/端口等待。
2. **配置模板注释被占位符替换**：`etcd.conf.yml`、Kafka `server.properties` 模板头部注释包含 `__NODE_NAME__`/`__NODE_ID__` 等占位符，`sed` 替换后注释被插入实际值，影响可读性。
   - 修复：模板注释改为不含占位符的说明文字，仅配置字段使用占位符。
3. **测试机 firewalld 拦截节点间端口**：三台 CentOS 7.9 默认 firewalld 拒绝 `2379/2380/9092/9093`，导致 etcd/kafka 节点互相报 `no route to host` / `i/o timeout`。
   - 处理：测试前按 README 放通端口；脚本保持只打印防火墙命令、不自动修改 firewalld（与仓库现有中间件脚本一致），文档已明确端口清单。
4. **Kafka CLI 在 101/102 上启动耗时 18~19 秒，导致验证超时/偶发失败**：`getent hosts $(hostname)` 返回多个 IPv6 link-local 地址（`fe80::...`）且解析耗时 4~6 秒，Java CLI 每次启动都受 DNS 解析拖累；`kafka-topics.sh --describe` 多次触发 `run_timeout 20` 超时，验证失败且清理删除 topic 也被拖慢。
   - 修复：`install-kafka-node.sh` 新增 `ensure_hostname_hosts`，自动向 `/etc/hosts` 补充 `127.0.0.1 <hostname>`（幂等）；修复后 `kafka-topics.sh --version` 由 ~18.6 秒降至 ~1.5 秒，`verify.sh` 在 102 上由超时降至约 15 秒。
   - 文档：`kafka/04-cluster-binary/README.md` 常见问题已补充说明。
5. **Kafka 节点重启后 `manage.sh restart` 返回偏早**：原先只等进程稳定 5 秒即返回，此时端口可能尚未监听；现已改为进程稳定后继续等待 9092 监听（最多再等 15 秒，无多数派时仍返回并打印告警），`status` 输出精简为 systemd 状态摘要。

## 5. 清理与虚机状态

- 测试完成后三台虚机均停止并禁用 `etcd`/`kafka` systemd 服务，删除测试安装的 `/opt/kafka`、`/opt/java/temurin-21`、`/etc/etcd`、`/etc/kafka`、`/var/lib/etcd`、`/var/lib/kafka`、`/var/log/etcd`、`/var/log/kafka`、`/usr/local/bin/etcd*`、`/root/mw-test` 及上传的离线安装包；删除测试用户/组 `etcd`/`kafka`，恢复测试期间临时放通的防火墙端口；
- 三台虚机均已挂起，`vmrun list` 输出 `Total running VMs: 0`。

## 6. 未覆盖项

- 本次在三台 CentOS 7.9 虚机上验证，未覆盖 Ubuntu 20.04/22.04、ARM64 环境（脚本沿用 `01-standalone` 的双分支与离线包逻辑）；
- 未执行真实跨版本二进制滚动升级（仅验证了升级步骤输出、重复安装保留数据与二进制替换/重启路径）；
- 未启用 TLS/RBAC/SASL，默认仍为内网明文模式，生产使用前需按 README 安全说明加固；
- 未覆盖跨物理机网络抖动/时钟偏移场景（仅做停 1 节点故障演练）。