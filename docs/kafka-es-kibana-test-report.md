# Kafka / Elasticsearch / Kibana 真机测试报告

> 测试时间：2026-12-25
> 测试机：三台本地 CentOS 7.9 虚拟机（无外网、无可用 Docker 镜像源，全部离线验证）
>
> | 编号 | VM 配置 | 实际 IP | 环境 | 用途 |
> |---|---|---|---|---|
> | 100 | `E:\VMware\centos\192.168.40.100` | 192.168.40.100 | CentOS 7.9 / Docker 26.1.4 / Compose v2.27.1 / 3.7G | Kafka 4.4.0 全形态与 `manage.sh` |
> | 101 | `E:\VMware\centos\192.168.40.101`（vmrun 恢复后 DHCP） | 192.168.40.167 | 同上 | Elasticsearch 9.6.0 全形态、Kibana 9.6.0 Docker、Compose 项目名隔离 |
> | 102 | `E:\VMware\centos\192.168.40.102`（vmrun 启动后 VMware Tools 未运行） | 未获取 | — | 本轮恢复失败，未用于测试 |

> 说明：测试全部通过 MCP（SSH/SFTP）操作，未编写额外的远程连接脚本。测试机无外网，tarball 与离线包由 SFTP 上传至 `/usr/local/src`；Docker 镜像在有网机器拉取 OCI 后转换为 `docker save` tar，上传测试机 `docker load` 导入（详见第 4 节）。

## 1. 测试矩阵与结论

### 1.1 Kafka 4.4.0（KRaft，无 ZooKeeper）

| 形态 | 测试机 | 结果 | 验证内容 |
|---|---|---|---|
| `01-standalone` 裸机单机 | 100 | ✅ | 本地 tarball SHA256 校验、自动安装 Temurin JDK 21 到 `/opt/java/temurin-21`、`kafka-storage.sh format --standalone`、systemd 启动、`kafka-metadata-quorum.sh describe --status`、版本 4.4.0、topic 创建 → produce → consume → 删除 |
| `02-docker` Docker 单机 | 100 | ✅ | 离线 `apache/kafka:4.4.0` 镜像、静态 voters + 固定 `CLUSTER_ID`、卷 `kafka-data`、端口 9092、healthcheck `kafka-cluster.sh cluster-id`、deploy/status/verify |
| `03-cluster` 3 节点集群 | 100 | ✅ | kafka1/kafka2/kafka3 三容器 healthy、3 voter、1 leader、3 broker 均未 fenced；`verify.sh` 校验 3 分区 3 副本 ISR=3 与跨节点读写（kafka1 写、kafka3 读） |
| `manage.sh` 生命周期 | 100 | ✅ | single/docker/cluster 的 deploy/status/verify/restart/stop/start 全部通过；重复 single deploy 检测到已有 `meta.properties` 并保留数据（不重复 format）；`single upgrade` 仅打印手动步骤；docker 与 cluster 模拟升级（本地复制 tag `4.5.0-test`）备份 compose、替换 tag、重建并回归通过 |
| 故障演练 | 100 | ✅ | `manage cluster node-stop kafka3`（停 1/3 节点）后 kafka1 `acks=all` 写入、kafka2 消费者读取成功；`node-start kafka3` 后 3 节点恢复健康，verify 通过 |

### 1.2 Elasticsearch 9.6.0

| 形态 | 测试机 | 结果 | 验证内容 |
|---|---|---|---|
| `01-standalone` 裸机单机 | 101 | ✅ | 官方 tarball SHA512 校验、自带 JDK、`elasticsearch` 非 root 用户、配置 `/etc/elasticsearch` 与 `jvm.options.d/heap.options`（512m）、`elasticsearch.keystore` 预创建、systemd 启动、`_cluster/health` green、版本 9.6.0、索引创建/写入/读取/删除 |
| `02-docker` Docker 单机 | 101 | ✅ | 离线镜像 `elasticsearch:9.6.0`、`vm.max_map_count` 自动由 65530 调整到 262144 并持久化、容器 `elasticsearch` healthy、`_cluster/health` yellow、deploy/status/verify/restart/stop/start 通过 |
| `03-cluster` 3 节点集群 | 101 | ✅ | `es1/es2/es3` 三容器 healthy、3 节点加入、health green、3 主分片 1 副本索引 green、6 个 STARTED 分片、es1 写 / es3 读跨节点数据一致、`verify.sh` 通过 |
| `manage.sh` 生命周期 | 101 | ✅ | single/docker/cluster 的 deploy/status/verify/restart/stop/start 全部通过；删除已有 keystore 后重跑 `single deploy` 验证预创建逻辑；`single upgrade` 仅打印手动步骤；docker 与 cluster 模拟升级（本地复制 tag `9.6.1-test`）通过，cluster 逐节点 es1→es2→es3 滚动重建并回归 |
| 故障演练 | 101 | ✅ | `manage cluster node-stop es1` 后 es2:9202 写入、es3:9204 读取成功；`node-start es1` 后恢复 3 节点并 verify 通过 |

### 1.3 Kibana 9.6.0（仅 Docker）

| 场景 | 测试机 | 结果 | 验证内容 |
|---|---|---|---|
| 依赖检查（无 `es-net`） | 101 | ✅ | 未部署 ES 单机 Docker 时 `kibana/manage.sh docker deploy` 明确报错并提示先部署 ES |
| Docker 单机部署 | 101 | ✅ | 依赖 ES 单机 Docker；容器 `kibana` healthy、`/api/status` HTTP 200 且 `overall.level=available`、`verify`（容器内 curl ES `/` 返回 9.6.0、`/_cluster/health` yellow 非 red）通过 |
| `manage.sh` 生命周期 | 101 | ✅ | `docker` 的 deploy/status/verify/restart/stop/start 全部通过 |
| 升级模拟 | 101 | ✅ | 本地复制 tag `9.6.1-test`，`manage.sh docker upgrade 9.6.1-test -y` 备份 compose、替换 tag、重建容器、等待 healthy 与 API available；升级后 verify 通过 |
| Compose 项目名隔离 | 101 | ✅ | 5 个新 compose 显式 `name:`（`kafka-single`/`kafka-cluster`/`es-single`/`es-cluster`/`kibana`）；重新部署 ES 单机 + Kibana 无 orphan 警告，`docker compose ls` 显示 `es-single`/`kibana` 两个独立项目；`kibana` 项目 `down -v` 不删除 `es-net`、ES 容器与 `es-data` |

## 2. 发现并修复的问题

### 2.1 Kafka 裸机 systemd 停止后单元变为 `failed`

- **现象**：`systemctl stop kafka` 后 `systemctl is-active kafka` 未回到预期的 inactive，`ActiveState=failed`、`Result=exit-code`、主进程 `status=143`。
- **根因**：Kafka 4.x 收到 SIGTERM 后完成清理并以退出码 143 结束，`kafka.service` 未声明该退出码为成功。
- **修复**：`kafka/01-standalone/kafka.service` 增加 `SuccessExitStatus=143`；同步文档。实测修复后 `start` 为 active，`stop` 为 inactive 且 `Result=success`。

### 2.2 Kafka 集群部署等待超时（quorum voter 计数错误）

- **现象**：`kafka/03-cluster/deploy.sh` 三容器均已 healthy，但一直等待集群就绪直到 180s 超时。
- **根因**：Kafka 4.4 `kafka-metadata-quorum.sh describe --status` 输出形如
  `CurrentVoters: [{"id": 1, "endpoints": ["CONTROLLER://kafka1:9093"]}, ...]`；原脚本用 `grep -oE '[0-9]+'` 统计数字，把主机名中的 `1/2/3` 与端口 `9093` 一并计入（误判为 9 个 voter，而期望 3）。
- **修复**：`deploy.sh` / `verify.sh` / `manage.sh` 改为按 `"id"` 字段计数（`grep -oE '"id"[[:space:]]*:[[:space:]]*[0-9]+'`）。修复后 `deploy.sh`、`verify.sh` 与 `manage.sh cluster status` 均通过；随后 `stop-all.sh` 后从零重新部署成功。

### 2.3 Elasticsearch 裸机启动报 keystore 权限错误（exit code 78）

- **现象**：`systemctl start elasticsearch` 反复失败，`journalctl` 显示
  `ERROR: unable to create temporary keystore at [/etc/elasticsearch/elasticsearch.keystore.tmp], write permissions required for [/etc/elasticsearch] ... exit code 78`。
- **根因**：配置目录为 `root:elasticsearch 0750`，`elasticsearch` 用户对目录不可写；ES 9.x 启动时若缺少 `elasticsearch.keystore` 会尝试在配置目录创建临时 keystore。
- **修复**：`elasticsearch/01-standalone/install-elasticsearch.sh` 在第 8 节后新增 **8.1 预创建 elasticsearch.keystore**：临时 `chmod 0770 /etc/elasticsearch`，以 `elasticsearch` 用户并设置 `ES_PATH_CONF=/etc/elasticsearch` 执行 `elasticsearch-keystore create`，恢复目录 `0750`，keystore 设为 `elasticsearch:elasticsearch 0660`。实测删除 keystore 后重新执行 `manage.sh single deploy` 完整通过。文档同步补充该问题与手工修复命令。

### 2.4 Elasticsearch 裸机 systemd 停止后单元变为 `failed`

- **现象**：`manage.sh single stop` 输出 `完成（failed）`，`journalctl` 显示 `main process exited, code=exited, status=143/n/a`。
- **修复**：`elasticsearch/01-standalone/elasticsearch.service` 增加 `SuccessExitStatus=143`；同步文档。实测 `stop` 后 `ActiveState=inactive`、`SubState=dead`。

### 2.5 Compose 项目名冲突导致 Kibana 与 ES 出现 orphan 警告

- **现象**：同机部署 ES 单机 Docker 与 Kibana 时，Kibana `docker compose up -d` 输出
  `Found orphan containers ([elasticsearch]) for this project`。
- **根因**：各中间件方案目录 basename 相同（`02-docker` / `03-cluster`），Compose 默认项目名取目录名，ES 单机与 Kibana 同属一个项目；Kibana 重建/升级时可能把 ES 容器识别为 orphan（甚至存在误清理风险）。
- **修复**：为 5 个新增 compose 顶层显式固定 `name:`：`kafka-single`、`kafka-cluster`、`es-single`、`es-cluster`、`kibana`。
- **实测复验**：在 101 上传更新后的 compose 并 `docker compose config -q` 通过；清理旧容器/卷/网络后重新部署 ES 单机（`es-single`）与 Kibana（`kibana`），日志无 orphan 警告，`docker compose ls` 显示两个独立项目运行；Kibana `down -v` 仅删除自己的容器与 `kibana-data`，ES 容器、`es-net`、`es-data` 均保留。`kafka/02-docker`、`kafka/03-cluster` 的新 compose 也已在 100 上通过 `docker compose config -q`（`name: kafka-single` / `name: kafka-cluster`）。

### 2.6 102 测试机恢复失败（环境问题，非代码问题）

- `vmrun start` 启动 102 后无法通过 VMware Tools 获取 guest IP，Tools 未处于运行状态；尝试 `runProgramInGuest` / `captureScreen` 等均失败，无法 SSH 连接。
- 本轮 Kafka/ES/Kibana 测试全部在 100/101 完成；102 未参与功能验证，最后通过 `vmrun suspend ... hard` 挂起（soft 挂起在 Tools 未运行时阻塞，120 秒超时后终止）。

## 3. 离线验证要点（可复用）

```bash
# Kafka 单机（离线包放在 /usr/local/src/）
# 需要：kafka_2.13-4.4.0.tgz、OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz
cd kafka && bash manage.sh single deploy

# Kafka Docker 单机（先 docker load -i apache-kafka-4.4.0.tar）
cd kafka && bash manage.sh docker deploy && bash manage.sh docker verify

# Kafka 3 节点集群
cd kafka/03-cluster && bash deploy.sh && bash verify.sh

# Elasticsearch 单机（离线 tarball 放在 /usr/local/src/）
cd elasticsearch && bash manage.sh single deploy

# Elasticsearch Docker 单机（先 docker load -i elasticsearch-9.6.0.tar）
cd elasticsearch && bash manage.sh docker deploy && bash manage.sh docker verify

# Elasticsearch 3 节点集群
cd elasticsearch/03-cluster && bash deploy.sh && bash verify.sh

# Kibana Docker（依赖 ES 单机 Docker 的 es-net；先 docker load -i kibana-9.6.0.tar）
cd kibana && bash manage.sh docker deploy && bash manage.sh docker verify
```

### 3.1 离线镜像获取与导入

测试机无外网，无法直接 `docker pull`。本轮在有网机器采用 OCI 拉取 + 转换脚本：

1. 本地通过 registry API 拉取镜像 OCI layout（`pull_image.py`，支持多架构 manifest 选择 linux/amd64）；
2. 转换 OCI layout 为 `docker save` 格式 tar（`oci_to_docker_save.py`，因测试机 Docker 26.1.4 不接受 `docker load` 直接导入 OCI layout tar）；
3. MCP SFTP 上传 tar 到测试机；
4. 测试机执行 `docker load -i <tar>` 后按上述命令部署。

导入的镜像：
- `apache/kafka:4.4.0`
- `docker.elastic.co/elasticsearch/elasticsearch:9.6.0`
- `docker.elastic.co/kibana/kibana:9.6.0`

### 3.2 测试机环境注意点

- 100 测试裸机 JDK 安装/验证期间曾临时在 `/etc/hosts` 追加 `127.0.0.1 centos7.6.qq.com`（避免离线主机名解析超时），测试结束后已用备份 `/tmp/hosts.bak` 恢复并删除临时备份。
- 101 测试前 `vm.max_map_count` 为 65530；ES 单机 Docker / `manage.sh` 自动将其调整为 262144 并写入 `/etc/sysctl.d/99-elasticsearch.conf`；测试结束后已删除该文件并运行时恢复为 65530。
- 101 上 ES/Kibana 三容器同机运行内存较紧张（3 容器各 512m 堆，总内存使用约 3GB/3.7GB），启动/重启健康等待约 60~80 秒；裸机 ES 首次启动约 70~80 秒。相关脚本等待超时均足够覆盖。
- Kibana 日志中出现的 `plugins.securitySolution.threatIntel` 找不到 `.elser-2-elasticsearch`、`entityAnalytics.migration` 等后台 ERROR/WARN，源于演练环境关闭 ES security/ML/推断端点，不影响 `/api/status` 的 `overall.level=available`，已在 Kibana 文档中说明。

## 4. 清理与挂起结果

- **100**：已停止并移除 Kafka 裸机安装（`/opt/kafka`、`/opt/java`、`/etc/kafka`、`/var/lib/kafka`、`/var/log/kafka`、`/etc/profile.d/kafka-java.sh`、systemd unit 与 `kafka` 用户/组）；已删除 `/root/kafka-test`、`/root/kafka-src.tar.gz`、`/usr/local/src` 下 Kafka/JDK 离线包与测试临时日志；已删除测试镜像 `apache/kafka:4.4.0`、清理测试产生的匿名卷；`/etc/hosts` 已恢复；保留原有 `docker.1ms.run/library/centos:7.6.1810` 基础镜像。
- **101**：已移除 ES 裸机安装（`/opt/elasticsearch`、`/etc/elasticsearch`、`/var/lib/elasticsearch`、`/var/log/elasticsearch`、systemd unit、`elasticsearch` 用户/组、`estest` 临时测试用户/组）与 `/etc/sysctl.d/99-elasticsearch.conf`，`vm.max_map_count` 恢复为 65530；已删除 `/root/es-test`、`/root/kb-test`、源码 tar、`/usr/local/src` 离线 tarball、测试临时文件；已删除 ES/Kibana 测试容器、卷、网络与镜像 `elasticsearch:9.6.0`、`kibana:9.6.0`；保留原有 centos 基础镜像。
- **102**：未安装/清理任何测试软件，无残留；因 VMware Tools 未运行采用 `vmrun suspend ... hard` 挂起。
- **挂起结果**：100、101 使用 `vmrun suspend ... soft` 挂起成功；102 使用 hard 挂起成功；最终 `vmrun list` 显示 `Total running VMs: 0`。

## 5. 未覆盖项

1. 102 测试机本轮无法通过 VMware Tools 恢复，未参与测试（功能验证全部在 100/101 完成）。
2. 真实跨版本升级未做：100/101 离线环境没有新版本官方包/镜像，docker 与 cluster 升级演练采用本地同镜像复制 tag（`4.5.0-test` / `9.6.1-test`）模拟目标镜像名，验证的是升级脚本流程（备份 compose、替换 tag、逐节点滚动重建、等待就绪、verify 回归），未验证真实跨版本数据兼容性。
3. 安全认证/TLS 未测：Kafka 为 PLAINTEXT（无 SASL/ACL/TLS），ES/Kibana 为 `xpack.security.enabled=false`（无认证/HTTPS），仅面向隔离内网演练；生产开启安全配置的完整链路未验证。
4. Kibana 浏览器页面 UI 未做人工/浏览器自动化验证，仅验证容器 healthy、`/api/status` 与容器内到 ES 的网络连通及 API 健康。
5. 3 节点集群为单机多容器演示形态，未在多台独立物理/虚拟主机上验证跨机网络与磁盘故障。
6. 集群降级场景仅演练停 1 个节点（Kafka 停 kafka3、ES 停 es1）并恢复；未演练停 2 个 Kafka 节点导致 ISR 不足拒绝写入、ES 多节点连续故障等更极端场景，也未记录选主恢复耗时。
7. ARM（aarch64）平台未测试；本轮 100/101 均为 x86_64 CentOS 7.9。
