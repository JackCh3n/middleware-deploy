# Elasticsearch 9.6.0 裸机单机形态（01-standalone）

本目录提供 Elasticsearch 9.6.0 在 Linux 裸机上的单机部署脚本：使用官方 tarball（**自带 JDK，无需系统 Java**），以 systemd 服务 `elasticsearch` 托管，单机发现模式（`discovery.type: single-node`）。

**默认启用安全模式（secure）**：自动生成自签 CA 与节点证书，开启 HTTP TLS（`https://IP:9200`）与 transport TLS，并生成随机强口令设置 `elastic` / `kibana_system` 用户（凭据保存到 `/etc/elasticsearch/credentials.env`，`0600 root:root`）。如确需隔离内网/测试用无认证明文 HTTP，可通过 `ES_SECURITY_MODE=insecure` 安装，或在安装后用 `./manage.sh single security insecure` 切换。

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
- 运行时依赖：**无系统 Java 依赖**（tarball 内含 `/opt/elasticsearch/jdk`）；系统需要 `curl`、`tar`、`sha512sum`、`openssl`（secure 模式生成证书）、`useradd`/`groupadd`、`systemctl`（缺失时才尝试通过 yum/apt 安装，已有时离线不访问软件源）
- 兼容系统：CentOS/RHEL 7/8/9（yum 分支）、银河麒麟 Kylin V10（yum 分支）、Ubuntu 20.04/22.04（apt 分支），支持 **x86_64 / aarch64**，要求 systemd 环境；**CentOS 7.9 可运行**
- 默认端口：HTTP **HTTPS** `9200`（`network.host: 0.0.0.0`；secure 模式为 HTTPS，insecure 模式为 HTTP）、transport `9300`（单机不参与集群通信；secure 模式启用 TLS）
- 默认安全配置（`ES_SECURITY_MODE=secure`）：
  - TLS：HTTP TLS + transport TLS（自签 CA + 节点证书，SAN 包含 `localhost`、本机主机名、`127.0.0.1` 与本机 IPv4）
  - 账号：`elastic`（超级管理员）与 `kibana_system`（Kibana 连接账号）均设置为随机 24 位强密码；凭据写入 `/etc/elasticsearch/credentials.env`（`0600 root:root`）
  - 其它：`xpack.ml.enabled: false`、`ingest.geoip.downloader.enabled: false`（低内存/离线环境默认）
- 显式不安全模式（`ES_SECURITY_MODE=insecure`）：`xpack.security.enabled: false`（无认证、明文 HTTP），仅用于隔离内网/测试环境，脚本会给出明显 `[WARN]` 提示
- 系统参数：`vm.max_map_count >= 262144`（默认通常为 65530，脚本会自动检查/设置并持久化到 `/etc/sysctl.d/99-elasticsearch.conf`）

## 1. 一键安装

```bash
cd elasticsearch/01-standalone
sudo bash install-elasticsearch.sh
# 或使用统一入口（需 root）
sudo ../manage.sh single deploy
```

默认安装为 **secure（TLS + 强口令）**。可选参数示例：

```bash
# 自定义 elastic / kibana_system 强密码（未设置则自动生成 24 位随机强密码）
sudo ES_ELASTIC_PASSWORD="<至少8位，建议16位以上强密码>" \
     ES_KIBANA_SYSTEM_PASSWORD="<强密码>" \
     bash install-elasticsearch.sh

# 显式安装为无认证、明文 HTTP（仅隔离内网/测试环境）
sudo ES_SECURITY_MODE=insecure bash install-elasticsearch.sh
```

脚本执行流程：

1. 校验 root、配套文件（`elasticsearch.yml` / `elasticsearch.service` / `es-security-lib.sh`）、版本号、CPU 架构（x86_64/aarch64，可用 `ES_ARCH` 覆盖）、安全模式（`ES_SECURITY_MODE=secure|insecure`）与参数合法性，识别操作系统（yum / apt 双分支）并检查基础工具（含 `openssl`；已有工具时不访问软件源）；
2. 检查 `vm.max_map_count`：小于 `262144` 时执行 `sysctl -w vm.max_map_count=262144` 并持久化写入 `/etc/sysctl.d/99-elasticsearch.conf`；设置/写入失败会明确报错并提示以 root 处理；
3. 定位本地安装包（优先 `ELASTICSEARCH_TARBALL` → `ES_TARBALL` → 脚本同目录 → `/usr/local/src/`），均未找到才按 `ELASTICSEARCH_DOWNLOAD_URL`（默认官方地址）下载；校验 SHA512（9.6.0 x86_64/aarch64 均内置官方值；支持 `ELASTICSEARCH_SHA512` 覆盖、`ELASTICSEARCH_SKIP_CHECKSUM=1` 跳过校验但仍做 `tar -tzf` 完整性检查），失败立即退出；
4. 使用 `tar --no-same-owner -xzf` 解压到临时目录，忽略大量“不可信的旧时间戳”stderr 警告，但严格检查退出码与解压结果（`bin/elasticsearch`、`config/jvm.options`、`config/log4j2.properties`）；
5. 停止已有 `elasticsearch` 服务并检查 `9200`/`9300` 端口；
6. 创建系统用户组/无登录系统用户 `elasticsearch`（nologin）；
7. 安装到 `/opt/elasticsearch`（替换旧二进制，保留 `/var/lib/elasticsearch` 数据）；
8. 复制包内 `config/` 到 `/etc/elasticsearch/`（含 `jvm.options`、`log4j2.properties` 等），按模板生成 `/etc/elasticsearch/elasticsearch.yml`，写入 `/etc/elasticsearch/jvm.options.d/heap.options`（`ES_HEAP_OPTS`）；
9. 按安全模式配置：
   - **secure（默认）**：生成或复用自签 CA（`/etc/elasticsearch/ca/ca.key`，`0600 root:root`；`ca/` 目录 `root:elasticsearch 0750`）与节点证书（`/etc/elasticsearch/certs/ca.crt`、`node.crt`、`node.key`，`0640 root:elasticsearch`），向 `elasticsearch.yml` 追加 HTTP/transport TLS 与 security 配置块，写入 `/etc/elasticsearch/security.env`；
   - **insecure**：向 `elasticsearch.yml` 追加 `xpack.security.enabled: false` 配置块并写入 `security.env`（仅隔离内网/测试）；
10. 配置目录 `root:elasticsearch 0750`、配置文件 `0640`；临时允许配置目录组写，以 `elasticsearch` 用户预创建 `/etc/elasticsearch/elasticsearch.keystore`（`elasticsearch:elasticsearch 0660`）并恢复目录 `0750`（ES 9.x 启动时若缺少 keystore 会试图在配置目录写临时文件，而目录不可写会报 exit code 78）；
11. 创建 `/var/lib/elasticsearch`（数据）与 `/var/log/elasticsearch`（日志），属主 `elasticsearch:elasticsearch`，权限 `0750`；
12. 安装 `/etc/systemd/system/elasticsearch.service`（`User/Group=elasticsearch`、`Environment=ES_PATH_CONF=/etc/elasticsearch`、`ExecStart=/opt/elasticsearch/bin/elasticsearch`、`LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`、`Restart=on-failure`、`RestartSec=10`、`SuccessExitStatus=143`），`daemon-reload`、`enable`、`restart`；
13. 等待就绪并初始化：
   - **secure**：等待 HTTPS 端口完成 TLS 握手 → 以 `elasticsearch-reset-password` 初始化 `elastic` / `kibana_system` 密码并通过安全 API 设置为强密码 → 写入 `/etc/elasticsearch/credentials.env`（`0600 root:root`）→ 验证带认证 `_cluster/health` 为 `green`/`yellow` 且未认证请求返回 `401/403`；
   - **insecure**：等待 `http://127.0.0.1:9200/_cluster/health` 可访问且 `status` 为 `green`/`yellow`（最多 120 秒）；
14. 校验根端点 `version.number` 为 `9.6.0`（secure 模式使用 HTTPS + CA + `elastic` 认证）；
15. 创建测试索引（1 主分片 / 0 副本）→ PUT 文档 → GET 校验内容 → 删除索引（失败时由 trap 清理）→ 输出汇总。

安装脚本可重复执行：已安装场景会先停旧服务、替换 `/opt/elasticsearch`、重新复制包内 config 并按模板重新生成配置/堆参数、保留数据目录与已有 TLS 证书；secure 模式下若已有 `/etc/elasticsearch/credentials.env` 且未通过环境变量指定新密码，则沿用既有密码（证书与凭据均保留），然后重启并重新验证。

> 说明：可以把本目录所有文件与 `elasticsearch/manage.sh` 平铺放到同一目录（例如 `/data/inspur/es/`）使用，`manage.sh` 会自动识别平铺目录并调用同目录的 `install-elasticsearch.sh` / `security-mode.sh`；也可直接执行 `sudo bash security-mode.sh status`。
>
> 说明：默认 secure 安装后，Kibana 裸机方案连接 ES 时需要同时配置 HTTPS 地址、`kibana_system` 凭据与 CA 证书（见第 10 节）；旧文档/演练脚本若假定 `http://127.0.0.1:9200` 无认证，请显式使用 `ES_SECURITY_MODE=insecure` 或在安装后切换。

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
| `ES_SECURITY_MODE` | `secure` | `secure`（默认，HTTP/transport TLS + 强口令）或 `insecure`（无认证、明文 HTTP，仅隔离内网/测试）；也接受 enabled/true/on、disabled/false/off 别名 |
| `ES_ELASTIC_PASSWORD` | 空（自动生成 24 位随机强密码） | 可选：自定义 `elastic` 用户密码；字符集仅支持字母/数字/`._@%+=:,!/-`，至少 8 位（建议 16 位以上） |
| `ES_KIBANA_SYSTEM_PASSWORD` | 空（自动生成 24 位随机强密码） | 可选：自定义 `kibana_system` 用户密码（Kibana 连接 ES 用）；规则同上 |
| `ELASTICSEARCH_TARBALL` | 空 | 指定本地安装包路径（最高优先级，跳过本地查找与下载） |
| `ES_TARBALL` | 空 | `ELASTICSEARCH_TARBALL` 的兼容别名 |
| `ELASTICSEARCH_DOWNLOAD_URL` | 官方 artifacts 地址 | 覆盖下载地址（例如内网镜像） |
| `ELASTICSEARCH_SHA512` | 9.6.0 x86_64/aarch64 内置值 | 覆盖安装包 SHA512（128 位 hex，大小写不敏感） |
| `ELASTICSEARCH_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 SHA512（仍做 tar 完整性检查） |
| `ES_CLUSTER_NAME` | `middleware-es` | `cluster.name` |
| `ES_NODE_NAME` | `es-node-1` | `node.name` |
| `ES_HTTP_HOST` | `0.0.0.0` | `network.host`（HTTP/HTTPS 监听地址）；设置为具体 IP 时脚本直接探测该地址 |
| `ES_HTTP_PORT` | `9200` | HTTP/HTTPS 端口 |
| `ES_TRANSPORT_PORT` | `9300` | `transport.port` |
| `ES_HEAP_OPTS` | `-Xms512m -Xmx512m` | JVM 堆参数，按空格拆分为多行写入 `/etc/elasticsearch/jvm.options.d/heap.options` |
| `ES_DATA_DIR` | `/var/lib/elasticsearch` | `path.data` 数据目录（绝对路径） |
| `ES_LOG_DIR` | `/var/log/elasticsearch` | `path.logs` 日志目录（绝对路径） |
| `WAIT_TIMEOUT` | `120` | 等待 HTTPS/health 就绪及密码初始化超时（秒） |

示例：

```bash
# 默认 secure（TLS + 强口令，密码自动生成并保存到 credentials.env）
sudo bash install-elasticsearch.sh

# 仅本机访问（只监听 127.0.0.1，证书 SAN 仍含 127.0.0.1）
sudo ES_HTTP_HOST=127.0.0.1 bash install-elasticsearch.sh

# 按机器内存调整堆
sudo ES_HEAP_OPTS="-Xms1g -Xmx1g" bash install-elasticsearch.sh

# 自定义强密码（未指定的另一个仍自动生成）
sudo ES_ELASTIC_PASSWORD="请替换为强密码" ES_KIBANA_SYSTEM_PASSWORD="请替换为强密码" bash install-elasticsearch.sh

# 显式关闭安全（无认证、明文 HTTP，仅隔离内网/测试）
sudo ES_SECURITY_MODE=insecure bash install-elasticsearch.sh

# 显式指定包并自定义节点名
sudo ES_NODE_NAME=es-test-1 ELASTICSEARCH_TARBALL=/usr/local/src/elasticsearch-9.6.0-linux-x86_64.tar.gz bash install-elasticsearch.sh
```

参数约束：`ES_CLUSTER_NAME`/`ES_NODE_NAME` 仅支持字母/数字/`._-`；`ES_HTTP_HOST` 仅支持 IPv4 或主机名（如 `0.0.0.0`）；`ES_HTTP_PORT`/`ES_TRANSPORT_PORT` 必须在 1-65535 且不能相同；数据/日志目录必须为绝对路径且不能为 `/`；密码仅支持字母/数字/`._@%+=:,!/-`（避免空格、引号、反斜杠与 shell 特殊字符）。

## 4. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/elasticsearch` | Elasticsearch 9.6.0 二进制、模块与自带 JDK（`/opt/elasticsearch/jdk`） |
| `/etc/elasticsearch/elasticsearch.yml` | 单机配置（`cluster.name`、`node.name`、`discovery.type: single-node`、`network.host`、`http.port`、`transport.port`、`path.data`、`path.logs`、ML/GeoIP 开关），`root:elasticsearch 0640`；脚本在末尾维护安全配置块 |
| `/etc/elasticsearch/jvm.options` | 包内默认 JVM 选项（从 tarball `config/` 复制） |
| `/etc/elasticsearch/jvm.options.d/heap.options` | 堆参数（由 `ES_HEAP_OPTS` 生成），`root:elasticsearch 0640` |
| `/etc/elasticsearch/log4j2.properties` | 日志配置（从 tarball `config/` 复制） |
| `/etc/elasticsearch/` | 配置目录 `ES_PATH_CONF`，`root:elasticsearch 0750`，配置文件 `0640`（组不可写）；含预创建 `elasticsearch.keystore`（`elasticsearch:elasticsearch 0660`） |
| `/etc/elasticsearch/security.env` | 安全模式元数据（不含密码）：`ES_SECURITY_MODE`、`ES_HTTP_SCHEME`、`ES_HTTP_CA_CERT`，`root:root 0640` |
| `/etc/elasticsearch/credentials.env` | **仅 secure 模式生成**：`ES_ELASTIC_USER/PASSWORD`、`ES_KIBANA_SYSTEM_USER/PASSWORD`，`0600 root:root`；请备份并妥善保管 |
| `/etc/elasticsearch/certs/ca.crt` | 自签 CA 证书（`root:elasticsearch 0640`）；客户端/Kibana 需信任该 CA |
| `/etc/elasticsearch/certs/node.crt`、`node.key` | 节点证书/私钥（`root:elasticsearch 0640`，SAN 含 `localhost`、主机名、`127.0.0.1` 与本机 IPv4） |
| `/etc/elasticsearch/ca/ca.key` | CA 私钥（`root:root 0600`，所在目录 `root:elasticsearch 0750`）；仅用于重签证书，请严格保护/备份 |
| `/var/lib/elasticsearch` | 数据目录 `path.data`，`elasticsearch:elasticsearch 0750`；重复安装保留 |
| `/var/log/elasticsearch` | 日志目录 `path.logs`，`elasticsearch:elasticsearch 0750` |
| `/etc/systemd/system/elasticsearch.service` | systemd 单元（`User/Group=elasticsearch`、`ES_PATH_CONF=/etc/elasticsearch`、`ExecStart=/opt/elasticsearch/bin/elasticsearch`、`LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`、`Restart=on-failure`、`RestartSec=10`、`SuccessExitStatus=143`） |
| `/etc/sysctl.d/99-elasticsearch.conf` | `vm.max_map_count=262144`（仅当原值小于 262144 时写入） |
| 系统用户/组 `elasticsearch` | 无登录系统用户（nologin），Elasticsearch 禁止 root 运行 |

生成的 `/etc/elasticsearch/elasticsearch.yml` 主要配置（默认 secure 模式）：

```yaml
cluster.name: middleware-es
node.name: es-node-1
discovery.type: single-node
network.host: 0.0.0.0
http.port: 9200
transport.port: 9300
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
xpack.ml.enabled: false
ingest.geoip.downloader.enabled: false

# >>> middleware-deploy ES security managed >>>
# 安全模式：secure（默认）—— HTTP TLS + transport TLS + 强口令
xpack.security.enabled: true
xpack.security.enrollment.enabled: false
xpack.security.autoconfiguration.enabled: false
xpack.security.http.ssl.enabled: true
xpack.security.http.ssl.key: certs/node.key
xpack.security.http.ssl.certificate: certs/node.crt
xpack.security.http.ssl.certificate_authorities: ["certs/ca.crt"]
xpack.security.transport.ssl.enabled: true
xpack.security.transport.ssl.verification_mode: certificate
xpack.security.transport.ssl.client_authentication: required
xpack.security.transport.ssl.key: certs/node.key
xpack.security.transport.ssl.certificate: certs/node.crt
xpack.security.transport.ssl.certificate_authorities: ["certs/ca.crt"]
# <<< middleware-deploy ES security managed <<<
```

`ES_SECURITY_MODE=insecure` 时，末尾安全块替换为：

```yaml
# >>> middleware-deploy ES security managed >>>
# 安全模式：insecure——仅用于隔离内网/测试环境（无认证、明文 HTTP）
xpack.security.enabled: false
xpack.security.enrollment.enabled: false
xpack.security.autoconfiguration.enabled: false
# <<< middleware-deploy ES security managed <<<
```

`jvm.options.d/heap.options` 示例：

```text
# Elasticsearch JVM 堆配置（由 install-elasticsearch.sh 生成）
# 覆盖 jvm.options 中的默认堆大小；修改后请重启 elasticsearch 服务
-Xms512m
-Xmx512m
```

## 5. 验证

安装脚本末尾已自动验证；后续可执行 `../manage.sh single verify`（自动识别当前 secure/insecure 模式），或手工执行。

### 5.1 secure 模式（默认）

```bash
systemctl status elasticsearch --no-pager

# 查看凭据（仅 root 可读 0600；请勿在终端历史/日志中泄露密码）
sudo cat /etc/elasticsearch/credentials.env
ES_USER="elastic"
ES_PASS="$(sudo sed -n "s/^ES_ELASTIC_PASSWORD='//;s/'$//p" /etc/elasticsearch/credentials.env)"
CA="/etc/elasticsearch/certs/ca.crt"

# 版本与健康检查（HTTPS + CA + elastic 认证）
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" https://127.0.0.1:9200/
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" 'https://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" 'https://127.0.0.1:9200/_cat/indices?v'

# 未认证请求应返回 401/403（确认安全模式生效）
curl -s -o /dev/null -w '%{http_code}\n' --cacert "$CA" https://127.0.0.1:9200/
```

索引创建/写入/读取/删除示例（secure）：

```bash
INDEX="es-verify-$(date +%Y%m%d%H%M%S)"
BASE="https://127.0.0.1:9200"
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" -X PUT -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' "${BASE}/${INDEX}"
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" -X PUT -H 'Content-Type: application/json' \
  -d '{"message":"hello-elasticsearch-9.6.0"}' "${BASE}/${INDEX}/_doc/1?refresh=true"
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" "${BASE}/${INDEX}/_doc/1"
curl -fsS --cacert "$CA" -u "${ES_USER}:${ES_PASS}" -X DELETE "${BASE}/${INDEX}"
```

### 5.2 insecure 模式（仅隔离内网/测试）

```bash
systemctl status elasticsearch --no-pager
curl -fsS http://127.0.0.1:9200/
curl -fsS 'http://127.0.0.1:9200/_cluster/health?pretty'
curl -fsS 'http://127.0.0.1:9200/_cat/indices?v'
# 索引创建/写入/读取/删除示例与上一节相同，去掉 --cacert / -u 并使用 http://
```

说明：

- 单机测试索引使用 1 主分片 0 副本，health 为 `green`（若索引有副本且只有单节点，health 可能为 `yellow`，属正常）；
- 若修改过 `ES_HTTP_HOST` 为非回环具体 IP，请把命令中的 `127.0.0.1` 替换为该地址（证书 SAN 已包含本机 IPv4 与主机名）；
- 若 CLI/curl 长时间无响应，检查主机名/DNS 解析与代理设置（脚本内 curl 使用 `--noproxy '*'` 访问本机），或用 `timeout 20 ...` 包裹命令。

## 6. 安全模式切换（安装后）

统一入口（需 root）：

```bash
cd elasticsearch
sudo ./manage.sh single security status     # 查看当前模式、协议、CA/凭据路径（不显示明文密码）
sudo ./manage.sh single security insecure   # 切换为无认证、明文 HTTP（仅隔离内网/测试；移除旧凭据文件）
sudo ./manage.sh single security secure     # 切换为 TLS + 强口令（生成/复用证书，重置/沿用强密码）
# 也可直接执行：
sudo bash 01-standalone/security-mode.sh secure|insecure|status
```

切换行为说明：

- **secure -> insecure**：将 `elasticsearch.yml` 安全块替换为 `xpack.security.enabled: false`（移除旧 `xpack.security.*` 行并写入受管块），`security.env` 标记 `insecure`，重启并等待无认证 HTTP health 通过；成功后移除旧的 `credentials.env`（避免残留无效凭据）。证书文件保留，便于再次切回 secure 时复用。
- **insecure -> secure**：生成/复用 TLS 证书（若已有 `certs/` 则复用），写入 secure 配置块，重启等待 HTTPS 就绪，调用 `elasticsearch-reset-password` + 安全 API 设置 `elastic` / `kibana_system` 强密码，写入 `credentials.env`（`0600 root:root`），验证带认证 health 且未认证请求返回 401/403。
- **secure -> secure（重复执行/轮换密码）**：默认沿用 `credentials.env` 中已有密码；如需轮换可传入新密码环境变量：
  ```bash
  sudo ES_ELASTIC_PASSWORD="新强密码" ES_KIBANA_SYSTEM_PASSWORD="新强密码" \
       ./manage.sh single security secure
  ```
- 切换前建议备份 `/etc/elasticsearch`（含证书/CA 私钥/凭据）与数据目录；切换只重启 `elasticsearch` 服务，不改动 `/var/lib/elasticsearch` 数据。
- 说明：`docker` / `cluster` / `cluster-binary` 形态默认仍为内网演练关闭 security，不在此 `security` 动作范围内。

## 7. systemd 管理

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

## 8. 升级与重复安装

- **重复执行安装脚本**：先停止旧服务 → 替换 `/opt/elasticsearch` → 复制包内 `config/` 并按模板重新生成 `/etc/elasticsearch/elasticsearch.yml` 与 `jvm.options.d/heap.options` → 按 `ES_SECURITY_MODE`（默认 secure）追加安全块；已有证书会复用，既有 `credentials.env` 中密码默认沿用（也可用环境变量覆盖）→ 保留 `/var/lib/elasticsearch` 数据 → 重启验证；如曾手工修改 `/etc/elasticsearch` 配置，重装前请先备份（模板文件会被覆盖）；
- **手动升级步骤**：执行 `../manage.sh single upgrade 9.7.0`（接受 `9.7.0` 或 `v9.7.0`）只打印步骤，不自动执行；大致流程：
  1. 停服并备份 `/etc/elasticsearch`（含 `certs/`、`ca/`、`security.env`、`credentials.env`）与 `/var/lib/elasticsearch`；
  2. 准备新版本对应架构的 `elasticsearch-<版本>-linux-<x86_64|aarch64>.tar.gz` 与官方 SHA512（下载页：`https://www.elastic.co/downloads/elasticsearch`）；
  3. 执行 `ES_VER=<版本> ELASTICSEARCH_TARBALL=/path/... ELASTICSEARCH_SHA512=<sha512> bash install-elasticsearch.sh`（保留数据/证书/凭据；如原为 insecure 且本次未传 `ES_SECURITY_MODE=insecure`，会按默认 secure 升级为 TLS + 强口令），或手工解压替换 `/opt/elasticsearch` 后 `systemctl restart elasticsearch`；
  4. 验证版本（`../manage.sh single verify` 或按第 5 节 curl 命令）、health；
  5. 回滚：停服后恢复备份的 `/opt/elasticsearch`（旧二进制）、`/etc/elasticsearch`（含证书/凭据）、`/var/lib/elasticsearch`，再启动验证。**Elasticsearch 不支持就地降级数据目录**，升级前必须备份数据目录或创建 Snapshot 快照，回滚需恢复升级前备份；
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

## 9. 卸载 / 重置

完全卸载（**会删除全部 Elasticsearch 数据、TLS 证书/CA 私钥与凭据**，请先确认已备份）：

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

仅重置 Elasticsearch 数据（保留配置、证书与二进制，重新初始化数据目录）：

```bash
sudo systemctl stop elasticsearch
sudo rm -rf /var/lib/elasticsearch/*
sudo chown -R elasticsearch:elasticsearch /var/lib/elasticsearch
sudo systemctl start elasticsearch
# 等待 health 恢复后执行 ../manage.sh single verify
```

> 说明：重置数据目录后，内置用户（elastic / kibana_system）密码可能随安全索引重建需要重新设置；如出现认证失败，可执行 `sudo ./manage.sh single security secure`（若 `credentials.env` 仍存在且未指定新密码，会沿用原密码并重新应用；否则生成新密码并写入凭据文件）。

## 10. 注意事项与安全红线

- **默认安全模式（secure）**：默认启用 `xpack.security.enabled: true`、HTTP TLS（`https://IP:9200`）与 transport TLS，并设置 `elastic` / `kibana_system` 强随机密码；**自动生成的自签 CA 证书仅用于本方案内部信任**，生产如已有企业 CA/正式证书，可替换 `/etc/elasticsearch/certs/` 下证书并保持 `elasticsearch.yml` 中 TLS 配置（或直接改用正式 CA 签发的证书），替换后重启并执行 `../manage.sh single verify`。
- **凭据与 CA 私钥保护**：
  - `credentials.env`（`0600 root:root`）含明文密码，`ca/ca.key`（`0600 root:root`）是 CA 私钥；严禁提交仓库、发送到不可信渠道或放宽文件权限；
  - 备份 `/etc/elasticsearch`（含证书/CA/凭据）到安全位置；建议定期轮换 `elastic`/`kibana_system` 密码（见第 6 节）；
  - 生产建议为管理员创建独立账号/角色（最小权限 RBAC），避免日常使用 `elastic` 超级用户。
- **显式 insecure 模式风险**：`ES_SECURITY_MODE=insecure` 或 `single security insecure` 会关闭认证且明文 HTTP，**仅允许隔离内网/测试环境**；任何能访问 `9200` 的客户端均可读写/管理索引，严禁暴露到公网或不可信网络；脚本会输出 `[WARN]` 提示。
- **Kibana 连接 secure ES**：裸机 Kibana（`kibana/01-standalone`）默认连接 `http://127.0.0.1:9200` 无认证；对接默认 secure 的 ES 时请传入：
  ```bash
  sudo KIBANA_ES_HOSTS="https://127.0.0.1:9200" \
       KIBANA_ES_USERNAME="kibana_system" \
       KIBANA_ES_PASSWORD="<credentials.env 中的 ES_KIBANA_SYSTEM_PASSWORD>" \
       KIBANA_ES_CA_CERT="/etc/elasticsearch/certs/ca.crt" \
       bash kibana/01-standalone/install-kibana.sh
  ```
  若 ES 使用 `ES_SECURITY_MODE=insecure`，Kibana 可使用 `KIBANA_ES_HOSTS=http://127.0.0.1:9200`（无认证）。
- **防火墙（按需，仅内网/运维网段）**：
  - CentOS/Kylin：`firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="<内网网段>" port port=9200 protocol=tcp accept' && firewall-cmd --reload`
  - Ubuntu：`ufw allow from <内网网段> to any port 9200 proto tcp`
  - `9300/tcp` 仅本机/集群内网使用；单机形态不建议暴露到业务网段或公网。
- **`vm.max_map_count`**：Elasticsearch 要求 `>= 262144`（默认常见为 65530）；脚本会自动 `sysctl -w` 并写入 `/etc/sysctl.d/99-elasticsearch.conf`；若机器权限不足/内核只读会明确报错，请以 root 执行或联系管理员。
- **端口冲突**：同一台机器不要同时运行裸机单机与 Docker 单机/集群（都会占用宿主机 `9200`；集群的 `es1` 也映射 `9200`）。
- **单机发现模式限制**：`discovery.type: single-node` 只能作为单节点运行，不能直接改成集群成员；如需集群请参考 `../03-cluster/` 或多节点部署改法。
- **数据目录权限**：`/var/lib/elasticsearch`、`/var/log/elasticsearch` 必须为 `elasticsearch:elasticsearch` 且可写（`0750`）；若手动修改目录或从备份恢复，请重新 `chown -R elasticsearch:elasticsearch`。
- **配置文件权限**：`/etc/elasticsearch` 为 `root:elasticsearch 0750`，配置文件 `0640`（组不可写）；`certs/` 为 `root:elasticsearch 0750`（证书/私钥 `0640`）；`ca/` 为 `root:elasticsearch 0750`（`ca.key` `0600 root:root`，仅 root 可读）；Elasticsearch 以 `elasticsearch` 用户运行，禁止 root 启动。
- **启动报 `failed to start watching users file` / `AccessDeniedException: /etc/elasticsearch/ca`**：ES 9.6 的 `FileUserPasswdStore` 会递归监听整个配置目录（含 `ca/` 子目录），ES 进程需能列出 `ca/` 目录；若 `ca/` 为 `root:root 0700`（旧版脚本生成），服务启动失败。修复命令：
  ```bash
  sudo chown root:elasticsearch /etc/elasticsearch/ca
  sudo chmod 0750 /etc/elasticsearch/ca
  sudo chown root:root /etc/elasticsearch/ca/ca.key
  sudo chmod 0600 /etc/elasticsearch/ca/ca.key
  sudo systemctl restart elasticsearch
  ```
  或直接重新执行 `sudo bash security-mode.sh secure`（会自动修复目录权限并继续初始化强口令）。
- **启动报 `exit code 78` / `unable to create temporary keystore`**：ES 9.x 首次启动若配置目录缺少 `elasticsearch.keystore`，会尝试在配置目录创建临时 keystore，但 `root:elasticsearch 0750` 下 `elasticsearch` 用户无写权限。安装脚本已预创建该文件（临时 `0770` 创建后恢复 `0750`）；若手工部署，请以 `elasticsearch` 用户执行：`chmod 0770 /etc/elasticsearch && runuser -u elasticsearch -- env ES_PATH_CONF=/etc/elasticsearch /opt/elasticsearch/bin/elasticsearch-keystore create && chmod 0750 /etc/elasticsearch`。
- **`elasticsearch-reset-password` 使用**：脚本在 secure 安装/切换时以 `elasticsearch` 用户调用该工具初始化/重置内置用户密码（临时允许配置目录组写，完成后恢复 `0750`）；如需手工重置：
  `sudo -u elasticsearch env ES_PATH_CONF=/etc/elasticsearch /opt/elasticsearch/bin/elasticsearch-reset-password --url https://127.0.0.1:9200 -u elastic -i`（需确保配置目录对该用户可写或按其提示操作，并同步更新 `credentials.env`）。
- **内存**：默认堆 `-Xms512m -Xmx512m`（适配 3.7GB 内存测试机）；生产按数据量与机器内存通过 `ES_HEAP_OPTS` 调整（一般不超过物理内存的 50%）。
- **离线/安全功能关闭**：`xpack.ml.enabled: false` 与 `ingest.geoip.downloader.enabled: false` 为离线环境/低内存所需；如启用需保证网络与资源充足。
- **CentOS 7.9 兼容**：官方 tarball 携带自带 JDK，可直接在 CentOS 7.9 上运行；解压时旧时间戳警告为正常现象（脚本已忽略但检查结果）。