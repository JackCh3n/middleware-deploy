# Elasticsearch 9.6.0 裸机单机形态（01-standalone）

本目录提供 Elasticsearch 9.6.0 在 Linux 裸机上的单机部署脚本：使用官方 tarball（**自带 JDK，无需系统 Java**），以 systemd 服务 `elasticsearch` 托管，单机发现模式（`discovery.type: single-node`）。内网演练默认关闭 security / enrollment / ML / GeoIP 在线下载，仅适用于隔离内网或测试环境。

- 版本：**9.6.0**
- 官方下载页：`https://www.elastic.co/downloads/elasticsearch`（选择 Linux x86_64 / aarch64）
- 官方 tarball（两架构均内置官方 SHA512）：
  - x86_64：`elasticsearch-9.6.0-linux-x86_64.tar.gz`
    - 下载地址：`https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz`
    - 大小：`851,238,622` 字节
    - SHA512：`7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e`
  - aarch64（ARM64）：`elasticsearch-9.6.0-linux-aarch64.tar.gz`
    - 下载地址：`https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-aarch64.tar.gz`
    - 大小：`699,175,368` 字节
    - SHA512：`bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd`
- 运行时依赖：**无系统 Java 依赖**（tarball 内含 `/opt/elasticsearch/jdk`）；系统需要 `curl`、`tar`、`sha512sum`、`useradd`/`groupadd`、`systemctl`（缺失时才尝试通过 yum/apt 安装，已有时离线不访问软件源）
- 兼容系统：CentOS/RHEL 7/8/9（yum 分支）、银河麒麟 Kylin V10（yum 分支）、Ubuntu 20.04/22.04（apt 分支），支持 **x86_64 / aarch64**，要求 systemd 环境；**CentOS 7.9 可运行**
- 默认端口：HTTP `9200`（`network.host: 0.0.0.0`）、transport `9300`（单机不参与集群通信）
- 默认配置：堆 `-Xms512m -Xmx512m`；`xpack.security.enabled: false`、`xpack.security.enrollment.enabled: false`、`xpack.ml.enabled: false`、`ingest.geoip.downloader.enabled: false`
- 系统参数：`vm.max_map_count >= 262144`（默认通常为 65530，脚本会自动检查/设置并持久化到 `/etc/sysctl.d/99-elasticsearch.conf`）

## 1. 一键安装

```bash
cd elasticsearch/01-standalone
sudo bash install-elasticsearch.sh
# 或使用统一入口（需 root）
sudo ../manage.sh single deploy
```

脚本执行流程：

1. 校验 root、模板文件（`elasticsearch.yml` / `elasticsearch.service`）、版本号、CPU 架构（x86_64/aarch64，可用 `ES_ARCH` 覆盖）与参数合法性，识别操作系统（yum / apt 双分支）并检查基础工具（已有工具时不访问软件源）；
2. 检查 `vm.max_map_count`：小于 `262144` 时执行 `sysctl -w vm.max_map_count=262144` 并持久化写入 `/etc/sysctl.d/99-elasticsearch.conf`；设置/写入失败会明确报错并提示以 root 处理；
3. 定位本地安装包（优先 `ELASTICSEARCH_TARBALL` → `ES_TARBALL` → 脚本同目录 → `/usr/local/src/`），均未找到才按 `ELASTICSEARCH_DOWNLOAD_URL`（默认官方地址）下载；校验 SHA512（9.6.0 x86_64/aarch64 均内置官方值；支持 `ELASTICSEARCH_SHA512` 覆盖、`ELASTICSEARCH_SKIP_CHECKSUM=1` 跳过校验但仍做 `tar -tzf` 完整性检查），失败立即退出；
4. 使用 `tar --no-same-owner -xzf` 解压到临时目录，忽略大量“不可信的旧时间戳”stderr 警告，但严格检查退出码与解压结果（`bin/elasticsearch`、`config/jvm.options`、`config/log4j2.properties`）；
5. 停止已有 `elasticsearch` 服务并检查 `9200`/`9300` 端口；
6. 创建系统用户组/无登录系统用户 `elasticsearch`（nologin）；
7. 安装到 `/opt/elasticsearch`（替换旧二进制，保留 `/var/lib/elasticsearch` 数据）；
8. 复制包内 `config/` 到 `/etc/elasticsearch/`（含 `jvm.options`、`log4j2.properties` 等），按模板生成 `/etc/elasticsearch/elasticsearch.yml`，写入 `/etc/elasticsearch/jvm.options.d/heap.options`（`ES_HEAP_OPTS`）；配置目录 `root:elasticsearch 0750`，配置文件 `0640`（组不可写）；随后临时允许配置目录组写，以 `elasticsearch` 用户执行 `ES_PATH_CONF=/etc/elasticsearch /opt/elasticsearch/bin/elasticsearch-keystore create` 预创建 `/etc/elasticsearch/elasticsearch.keystore`（`elasticsearch:elasticsearch 0660`）并恢复目录 `0750`（ES 9.x 启动时若缺少 keystore 会试图在配置目录写临时文件，而目录不可写会报 exit code 78）；
9. 创建 `/var/lib/elasticsearch`（数据）与 `/var/log/elasticsearch`（日志），属主 `elasticsearch:elasticsearch`，权限 `0750`；
10. 安装 `/etc/systemd/system/elasticsearch.service`（`User/Group=elasticsearch`、`Environment=ES_PATH_CONF=/etc/elasticsearch`、`ExecStart=/opt/elasticsearch/bin/elasticsearch`、`LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`、`Restart=on-failure`、`RestartSec=10`、`SuccessExitStatus=143`），`daemon-reload`、`enable`、`restart`；
11. 等待 `http://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=5s` 可访问且 `status` 为 `green`/`yellow`（最多 120 秒）；超时输出 `systemctl status` 与 `journalctl` 尾部及排查建议；
12. 校验 `curl http://127.0.0.1:9200/` 的 `version.number` 为 `9.6.0`；
13. 创建测试索引（1 主分片 / 0 副本）→ PUT 文档 → GET 校验内容 → 删除索引（失败时由 trap 清理）→ 输出汇总。

安装脚本可重复执行：已安装场景会先停旧服务、替换 `/opt/elasticsearch`、重新复制包内 config 并按模板重新生成配置/堆参数、保留数据目录（不清空、不重新初始化），然后重启并重新验证。

## 2. 离线准备（无外网环境）

脚本优先使用本地安装包，不会访问网络。把下面对应架构的文件放到 `/usr/local/src/` 或 `01-standalone/` 目录即可（也可用环境变量显式指定）；官方下载页：`https://www.elastic.co/downloads/elasticsearch`：

| 文件 | 下载地址 | 大小 | SHA512 |
| --- | --- | --- | --- |
| `elasticsearch-9.6.0-linux-x86_64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz` | `851,238,622` 字节 | `7a8f2dc3e808ec3846da9cec21a5ddcba8cbac570d5180e35efe1dc990eef2399be25edebb21362524ad40b0cf8fdc7a956dffe95c99901dd15f4df1a54e255e` |
| `elasticsearch-9.6.0-linux-aarch64.tar.gz` | `https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-9.6.0-linux-aarch64.tar.gz` | `699,175,368` 字节 | `bfacf4602ce667a17fbc883de87b27bb2b41507c182d306a562b373daade0029490e2e488ec5f265ee099ed75d311e56ae844b31221ec40d8afbedaa90c90afd` |

说明：

- 安装包**自带 JDK**，无需准备系统 Java 或额外 JDK 包；
- 脚本按 `uname -m` 自动选择对应架构包（x86_64/aarch64），也可通过 `ES_ARCH=x86_64|aarch64` 显式指定；
- 不准备本地包且无法访问官方地址时，可设置 `ELASTICSEARCH_DOWNLOAD_URL` 指向内网镜像；
- 解压时可能出现大量 `time stamp ... is in the future` 类 stderr 警告（旧时间戳），脚本已忽略但仍检查 tar 退出码和解压结果；
- 离线校验示例：`sha512sum /usr/local/src/elasticsearch-9.6.0-linux-x86_64.tar.gz`（ARM64 替换为 `...-linux-aarch64.tar.gz`）；
- 若需跳过 SHA512（例如内网重新打包的包），设置 `ELASTICSEARCH_SKIP_CHECKSUM=1`，脚本仍会执行 `tar -tzf` 完整性检查；正式环境建议保持校验开启。

典型离线安装命令：

```bash
cd elasticsearch/01-standalone
sudo bash install-elasticsearch.sh
# 或显式指定包路径 / 使用内网镜像（ARM64 替换为 aarch64 包）
sudo ELASTICSEARCH_TARBALL=/usr/local/src/elasticsearch-9.6.0-linux-x86_64.tar.gz bash install-elasticsearch.sh
sudo ELASTICSEARCH_TARBALL=/usr/local/src/elasticsearch-9.6.0-linux-aarch64.tar.gz bash install-elasticsearch.sh
sudo ELASTICSEARCH_DOWNLOAD_URL=http://mirror.example.com/elasticsearch/elasticsearch-9.6.0-linux-x86_64.tar.gz bash install-elasticsearch.sh
```

## 3. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ES_VER` | `9.6.0` | 目标版本，也接受 `v9.6.0`（自动去掉 `v`）；非 9.6.0 未内置 SHA512，需配合 `ELASTICSEARCH_SHA512` 或跳过校验 |
| `ES_ARCH` | `uname -m` 自动识别 | 目标架构：`x86_64` / `aarch64`（也接受 `amd64` / `arm64`） |
| `ELASTICSEARCH_TARBALL` | 空 | 指定本地安装包路径（最高优先级，跳过本地查找与下载） |
| `ES_TARBALL` | 空 | `ELASTICSEARCH_TARBALL` 的兼容别名 |
| `ELASTICSEARCH_DOWNLOAD_URL` | 官方 artifacts 地址 | 覆盖下载地址（例如内网镜像） |
| `ELASTICSEARCH_SHA512` | 9.6.0 x86_64/aarch64 内置值 | 覆盖安装包 SHA512（128 位 hex，大小写不敏感） |
| `ELASTICSEARCH_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 SHA512（仍做 tar 完整性检查） |
| `ES_CLUSTER_NAME` | `middleware-es` | `cluster.name` |
| `ES_NODE_NAME` | `es-node-1` | `node.name` |
| `ES_HTTP_HOST` | `0.0.0.0` | `network.host`（`http.port` 绑定地址）；设置为具体 IP 时脚本直接探测该地址 |
| `ES_HTTP_PORT` | `9200` | `http.port` |
| `ES_TRANSPORT_PORT` | `9300` | `transport.port` |
| `ES_HEAP_OPTS` | `-Xms512m -Xmx512m` | JVM 堆参数，按空格拆分为多行写入 `/etc/elasticsearch/jvm.options.d/heap.options` |
| `ES_DATA_DIR` | `/var/lib/elasticsearch` | `path.data` 数据目录（绝对路径） |
| `ES_LOG_DIR` | `/var/log/elasticsearch` | `path.logs` 日志目录（绝对路径） |
| `WAIT_TIMEOUT` | `120` | 等待健康检查 `green`/`yellow` 超时（秒） |

示例：

```bash
# 仅本机访问（只监听 127.0.0.1）
sudo ES_HTTP_HOST=127.0.0.1 bash install-elasticsearch.sh

# 按机器内存调整堆
sudo ES_HEAP_OPTS="-Xms1g -Xmx1g" bash install-elasticsearch.sh

# 显式指定包并自定义节点名
sudo ES_NODE_NAME=es-test-1 ELASTICSEARCH_TARBALL=/usr/local/src/elasticsearch-9.6.0-linux-x86_64.tar.gz bash install-elasticsearch.sh
```

参数约束：`ES_CLUSTER_NAME`/`ES_NODE_NAME` 仅支持字母/数字/`._-`；`ES_HTTP_HOST` 仅支持 IPv4 或主机名（如 `0.0.0.0`）；`ES_HTTP_PORT`/`ES_TRANSPORT_PORT` 必须在 1-65535 且不能相同；数据/日志目录必须为绝对路径且不能为 `/`。

## 4. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/elasticsearch` | Elasticsearch 9.6.0 二进制、模块与自带 JDK（`/opt/elasticsearch/jdk`） |
| `/etc/elasticsearch/elasticsearch.yml` | 单机配置（`cluster.name`、`node.name`、`discovery.type: single-node`、`network.host`、`http.port`、`transport.port`、`path.data`、`path.logs`、关闭 security/enrollment/ML/GeoIP），`root:elasticsearch 0640` |
| `/etc/elasticsearch/jvm.options` | 包内默认 JVM 选项（从 tarball `config/` 复制） |
| `/etc/elasticsearch/jvm.options.d/heap.options` | 堆参数（由 `ES_HEAP_OPTS` 生成），`root:elasticsearch 0640` |
| `/etc/elasticsearch/log4j2.properties` | 日志配置（从 tarball `config/` 复制） |
| `/etc/elasticsearch/` | 配置目录 `ES_PATH_CONF`，`root:elasticsearch 0750`，配置文件 `0640`（组不可写）；安装脚本预创建 `elasticsearch.keystore`（`elasticsearch:elasticsearch 0660`） |
| `/var/lib/elasticsearch` | 数据目录 `path.data`，`elasticsearch:elasticsearch 0750`；重复安装保留 |
| `/var/log/elasticsearch` | 日志目录 `path.logs`，`elasticsearch:elasticsearch 0750` |
| `/etc/systemd/system/elasticsearch.service` | systemd 单元（`User/Group=elasticsearch`、`ES_PATH_CONF=/etc/elasticsearch`、`ExecStart=/opt/elasticsearch/bin/elasticsearch`、`LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`、`Restart=on-failure`、`RestartSec=10`、`SuccessExitStatus=143`） |
| `/etc/sysctl.d/99-elasticsearch.conf` | `vm.max_map_count=262144`（仅当原值小于 262144 时写入） |
| 系统用户/组 `elasticsearch` | 无登录系统用户（nologin），Elasticsearch 禁止 root 运行 |

生成的 `/etc/elasticsearch/elasticsearch.yml` 主要配置：

```yaml
cluster.name: middleware-es
node.name: es-node-1
discovery.type: single-node
network.host: 0.0.0.0
http.port: 9200
transport.port: 9300
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
xpack.security.enabled: false
xpack.security.enrollment.enabled: false
xpack.ml.enabled: false
ingest.geoip.downloader.enabled: false
```

`jvm.options.d/heap.options` 示例：

```text
# Elasticsearch JVM 堆配置（由 install-elasticsearch.sh 生成）
# 覆盖 jvm.options 中的默认堆大小；修改后请重启 elasticsearch 服务
-Xms512m
-Xmx512m
```

## 5. 验证

安装脚本末尾已自动验证；后续可执行 `../manage.sh single verify`，或手工执行：

```bash
systemctl status elasticsearch --no-pager

# 版本与健康检查（默认无认证）
curl -fsS http://127.0.0.1:9200/
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'

# 索引创建 / 写入 / 读取 / 删除（测试索引名称带时间戳，验证后删除）
INDEX="es-verify-$(date +%Y%m%d%H%M%S)"
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' \
  "http://127.0.0.1:9200/${INDEX}"
curl -fsS -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"hello-elasticsearch-9.6.0"}' \
  "http://127.0.0.1:9200/${INDEX}/_doc/1?refresh=true"
curl -fsS "http://127.0.0.1:9200/${INDEX}/_doc/1"
curl -fsS -X DELETE "http://127.0.0.1:9200/${INDEX}"
```

说明：

- 单机测试索引使用 1 主分片 0 副本，health 为 `green`（若索引有副本且只有单节点，health 可能为 `yellow`，属正常）；
- 若修改过 `ES_HTTP_HOST` 为非回环具体 IP，请把命令中的 `127.0.0.1` 替换为该地址；`manage.sh single` 默认按 `127.0.0.1:9200` 访问；
- 若 CLI/curl 长时间无响应，检查主机名/DNS 解析与代理设置（脚本内 curl 使用 `--noproxy '*'` 访问本机），或用 `timeout 20 ...` 包裹命令。

## 6. systemd 管理

```bash
systemctl status elasticsearch --no-pager
systemctl start elasticsearch
systemctl stop elasticsearch
systemctl restart elasticsearch
systemctl enable elasticsearch
journalctl -u elasticsearch -n 100 --no-pager
journalctl -u elasticsearch -f
```

- 服务单元：`/etc/systemd/system/elasticsearch.service`；运行用户/组 `elasticsearch:elasticsearch`；
- 配置目录：`/etc/elasticsearch`（`ES_PATH_CONF`）；修改 `elasticsearch.yml`、`jvm.options.d/heap.options` 后执行 `systemctl restart elasticsearch` 生效；
- 数据/日志：`/var/lib/elasticsearch`、`/var/log/elasticsearch`；
- `Restart=on-failure`：异常退出 10 秒后自动拉起；正常 `systemctl stop` 不拉起；
- `LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`；
- `SuccessExitStatus=143`：Elasticsearch 停止时主进程以 143 退出，视为正常停止（否则 `systemctl stop` 会把单元标成 `failed`）。

## 7. 升级与重复安装

- **重复执行安装脚本**：先停止旧服务 → 替换 `/opt/elasticsearch` → 复制包内 `config/` 并按模板重新生成 `/etc/elasticsearch/elasticsearch.yml` 与 `jvm.options.d/heap.options` → 保留 `/var/lib/elasticsearch` 数据 → 重启验证；如曾手工修改 `/etc/elasticsearch` 配置，重装前请先备份（模板文件会被覆盖）；
- **手动升级步骤**：执行 `../manage.sh single upgrade 9.7.0`（接受 `9.7.0` 或 `v9.7.0`）只打印步骤，不自动执行；大致流程：
  1. 停服并备份 `/etc/elasticsearch`、`/var/lib/elasticsearch`；
  2. 准备新版本对应架构的 `elasticsearch-<版本>-linux-<x86_64|aarch64>.tar.gz` 与官方 SHA512（下载页：`https://www.elastic.co/downloads/elasticsearch`）；
  3. 执行 `ES_VER=<版本> ELASTICSEARCH_TARBALL=/path/... ELASTICSEARCH_SHA512=<sha512> bash install-elasticsearch.sh`（脚本保留数据目录、重新生成配置并重启验证），或手工解压替换 `/opt/elasticsearch` 后 `systemctl restart elasticsearch`；
  4. 验证版本（`curl http://127.0.0.1:9200/` 的 `version.number`）、health 与 `../manage.sh single verify`；
  5. 回滚：停服后恢复备份的 `/opt/elasticsearch`（旧二进制）、`/etc/elasticsearch`、`/var/lib/elasticsearch`，再启动验证。**Elasticsearch 不支持就地降级数据目录**，升级前必须备份数据目录或创建 Snapshot 快照，回滚需恢复升级前备份；
- **跨版本与多节点注意**：先确认官方 Upgrade 文档的升级路径与兼容矩阵；多节点集群必须逐节点滚动升级，禁止同时重启全部节点；滚动前可临时关闭分片重分配：
  ```bash
  PUT _cluster/settings
  {"persistent":{"cluster.routing.allocation.enable":"primaries"}}
  ```
  逐节点升级并等待集群恢复 `green`/`yellow`，全部节点升级完成后恢复：
  ```bash
  PUT _cluster/settings
  {"persistent":{"cluster.routing.allocation.enable":null}}
  ```
  不要长期保持 `primaries`（副本将无法分配）；升级过程中不要调整副本数/分片分配。

## 8. 卸载 / 重置

完全卸载（**会删除全部 Elasticsearch 数据**，请先确认已备份）：

```bash
sudo systemctl stop elasticsearch
sudo systemctl disable elasticsearch
sudo rm -f /etc/systemd/system/elasticsearch.service
sudo systemctl daemon-reload
sudo rm -rf /opt/elasticsearch /etc/elasticsearch /var/lib/elasticsearch /var/log/elasticsearch
sudo userdel elasticsearch 2>/dev/null || true
sudo groupdel elasticsearch 2>/dev/null || true
# 如不再需要 vm.max_map_count 持久化（且机器上没有其他 ES 实例）：
sudo rm -f /etc/sysctl.d/99-elasticsearch.conf
```

仅重置 Elasticsearch 数据（保留配置与二进制，重新初始化数据目录）：

```bash
sudo systemctl stop elasticsearch
sudo rm -rf /var/lib/elasticsearch/*
sudo chown -R elasticsearch:elasticsearch /var/lib/elasticsearch
sudo systemctl start elasticsearch
# 等待 health 恢复后执行 ../manage.sh single verify
```

## 9. 注意事项与安全红线

- **默认关闭安全认证（仅内网/测试）**：本形态默认 `xpack.security.enabled: false`、`xpack.security.enrollment.enabled: false`，**无认证、无 TLS 加密、无默认账号口令**；任何能访问 `9200` 的客户端都可以读写索引、创建/删除索引、执行管理 API。只允许在隔离内网使用，严禁暴露到公网或不可信网络。
- **生产安全要求**：必须开启 `xpack.security.enabled: true`（Elasticsearch 9.6 默认即为开启），配置 TLS/HTTPS、强口令用户与角色权限（RBAC），并按最小权限限制 `9200/tcp` 来源网段；`9300/tcp` 仅集群节点内网互信，不要暴露给业务网段或公网。
- **防火墙（按需）**：
  - CentOS：`firewall-cmd --permanent --add-port=9200/tcp && firewall-cmd --reload`（建议用 rich rule 限制来源网段）
  - Ubuntu：`ufw allow from <内网网段> to any port 9200 proto tcp`
- **`vm.max_map_count`**：Elasticsearch 要求 `>= 262144`（默认常见为 65530）；脚本会自动 `sysctl -w` 并写入 `/etc/sysctl.d/99-elasticsearch.conf`；若机器权限不足/内核只读会明确报错，请以 root 执行或联系管理员。
- **端口冲突**：同一台机器不要同时运行裸机单机与 Docker 单机/集群（都会占用宿主机 `9200`；集群的 `es1` 也映射 `9200`）。
- **单机发现模式限制**：`discovery.type: single-node` 只能作为单节点运行，不能直接改成集群成员；如需集群请参考 `../03-cluster/` 或多机部署改法。
- **数据目录权限**：`/var/lib/elasticsearch`、`/var/log/elasticsearch` 必须为 `elasticsearch:elasticsearch` 且可写（`0750`）；若手动修改目录或从备份恢复，请重新 `chown -R elasticsearch:elasticsearch`。
- **配置文件权限**：`/etc/elasticsearch` 为 `root:elasticsearch 0750`，配置文件 `0640`（组不可写）；Elasticsearch 以 `elasticsearch` 用户运行，禁止 root 启动。
- **启动报 `exit code 78` / `unable to create temporary keystore`**：ES 9.x 首次启动若配置目录缺少 `elasticsearch.keystore`，会尝试在配置目录创建临时 keystore，但 `root:elasticsearch 0750` 下 `elasticsearch` 用户无写权限。安装脚本已预创建该文件（临时 `0770` 创建后恢复 `0750`）；若手工部署，请以 `elasticsearch` 用户执行：`chmod 0770 /etc/elasticsearch && runuser -u elasticsearch -- env ES_PATH_CONF=/etc/elasticsearch /opt/elasticsearch/bin/elasticsearch-keystore create && chmod 0750 /etc/elasticsearch`。
- **内存**：默认堆 `-Xms512m -Xmx512m`（适配 3.7GB 内存测试机）；生产按数据量与机器内存通过 `ES_HEAP_OPTS` 调整（一般不超过物理内存的 50%）。
- **离线/安全功能关闭**：`xpack.ml.enabled: false` 与 `ingest.geoip.downloader.enabled: false` 为离线环境/低内存所需；如启用需保证网络与资源充足。
- **CentOS 7.9 兼容**：官方 tarball 携带自带 JDK，可直接在 CentOS 7.9 上运行；解压时旧时间戳警告为正常现象（脚本已忽略但检查结果）。
