# Kibana 9.6.0 裸机单机形态（01-standalone）

本目录提供 Kibana 9.6.0 在 Linux 裸机上的单机部署脚本：使用官方 tarball（**自带 Node.js，无需系统 Node/Java**），以 systemd 服务 `kibana` 托管，默认监听 `0.0.0.0:5601`。**注意 `elasticsearch/01-standalone` 自本版本起默认 secure（HTTPS TLS + 强口令）**：连接该 ES 时需配置 `KIBANA_ES_HOSTS=https://127.0.0.1:9200`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（见 `/etc/elasticsearch/credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt`；只有 ES 显式使用 `ES_SECURITY_MODE=insecure`（或连接关闭 security 的 Docker ES）时才使用 `http://127.0.0.1:9200` 无认证连接。

## 1. 版本、安装包与事实

- 版本：**9.6.0**（与 `elasticsearch/01-standalone` 的 9.6.0 配套）
- 官方下载页：`https://www.elastic.co/downloads/kibana`（选择 Linux x86_64 / aarch64）
- 官方 tarball：`kibana-9.6.0-linux-x86_64.tar.gz` / `kibana-9.6.0-linux-aarch64.tar.gz`（两架构均内置官方 SHA512）
  - x86_64 下载地址：`https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-x86_64.tar.gz`
    - 大小：`474,664,158` 字节
    - SHA512：`d1ebb2e869da953e57cc96ea7a0125572d393c396be750fe6dfecfecc682e6b7360dc7b3ef7b070160b1c6e440ccd630c833e228c8e0f9647174343e4ba26d34`
  - aarch64 下载地址：`https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-aarch64.tar.gz`
    - 大小：`486,780,258` 字节
    - SHA512：`687912b7d521f9d7b43f7912bb642ba6551d2a735d4f2fbecc89cc1868d541ed3bce625fe57e53744d3749f38a5b8877b9e1957fdbf9d77ea96793f5845c0b0a`
  - tarball **自带 Node.js 运行时**（包内 `node/` 目录，含 `node/glibc-217` 兼容运行时；9.6.0 源码要求 Node 24.x），**无需系统 Java 或 Node**；
  - 解压时可能出现旧时间戳类 stderr 警告，脚本忽略但严格检查 tar 退出码和解压结果；
  - 安装脚本默认版本已内置 x86_64/aarch64 官方 SHA512；其它版本需通过 `KIBANA_SHA512` 指定或 `KIBANA_SKIP_CHECKSUM=1` 跳过（仍执行 tar 完整性检查）。
- 兼容系统：CentOS/RHEL/Rocky/Alma/OL 7/8/9（yum 分支）、银河麒麟 Kylin V10（yum 分支）、Ubuntu 20.04/22.04/24.04（apt 分支），要求 systemd 环境及可用的 Elasticsearch 9.6.0。
- 默认端口：HTTP `5601`；默认只监听 IPv4/主机名（不支持 IPv6 字面量）。
- 默认配置：`server.name: kibana`、`server.host: 0.0.0.0`、`server.port: 5601`、`path.data: /var/lib/kibana`、`telemetry.optIn: false`、`elasticsearch.hosts: ["http://127.0.0.1:9200"]`。
- 日志：Kibana 默认输出到 stdout，由 systemd journal 收集，使用 `journalctl -u kibana` 查看（不额外生成 `/var/log/kibana/kibana.log`）。

> 说明：本方案已通过静态校验（`bash -n` / `scripts/ci-validate.sh` / 参数与占位符检查），尚未在真机上完成一键安装实测；首次部署请在目标系统验证并关注 `journalctl -u kibana`。

## 2. 目录文件

| 文件 | 作用 |
| --- | --- |
| `install-kibana.sh` | 单机安装脚本：参数校验 → 系统/依赖 → ES 可达检查 → 定位/下载 tarball 并校验 SHA512 → 创建 `kibana` 用户/数据目录 → 安装 `/opt/kibana` → 生成 `/etc/kibana/kibana.yml` → 安装 systemd 服务 → 等待 `/api/status` available → 校验 ES 版本/health |
| `kibana.yml` | `kibana.yml` 配置模板（`server.port`/`server.host`/`server.name`/`path.data`/`telemetry.optIn`；ES 连接与可选安全项由脚本追加） |
| `kibana.service` | systemd 单元模板（`User=kibana`、`Group=kibana`、`KBN_PATH_CONF=/etc/kibana`、`ExecStart=/opt/kibana/bin/kibana`） |
| `manage-local.sh` | 本机运维入口（由 `../manage.sh single` 转发）：`deploy/status/start/stop/restart/verify/upgrade/logs` |
| `README.md` | 本文件 |

## 3. 部署前准备

1. **先部署可访问的 Elasticsearch 9.6.0**：裸机单机可执行 `elasticsearch/01-standalone/install-elasticsearch.sh`（默认 secure：HTTPS `https://0.0.0.0:9200` + 强口令）；也可连接已有 ES 单机/集群（`KIBANA_ES_HOSTS` 指向可达地址）。连接默认 secure 的裸机 ES 时，按下方示例传入 `kibana_system` 密码与 CA 证书；只有当 ES 显式 `ES_SECURITY_MODE=insecure` 或连接关闭 security 的 Docker ES 时才使用无认证 HTTP；
2. 准备 Linux 机器（systemd），root 或 sudo 权限；
3. 放通防火墙：本机/运维网段访问 Kibana `5601/tcp`；Kibana 到 ES `9200/tcp`（HTTPS 则为 443/自定义端口）需可达；**`5601` 仅建议对运维网段开放，禁止暴露公网**；
4. 将本目录放到目标机器；离线环境提前准备对应架构的 tarball（见第 5 节）；
5. 生产环境请同时准备 ES 认证账号/密码（推荐 `kibana_system`）与 CA 证书，并修改默认安全配置（见第 10 节）。

## 4. 一键安装

```bash
cd kibana/01-standalone
sudo bash install-kibana.sh
# 或通过统一入口（等价，需 root）
sudo ../manage.sh single deploy
```

指定 ES 地址/多节点集群与自定义参数示例：

```bash
sudo KIBANA_ES_HOSTS="http://192.168.10.11:9200,http://192.168.10.12:9200,http://192.168.10.13:9200" \
     KIBANA_HOST=0.0.0.0 KIBANA_PORT=5601 \
     bash install-kibana.sh
```

连接默认 secure 的裸机 ES 9.6.0（HTTPS + `kibana_system` 用户；密码在 `/etc/elasticsearch/credentials.env`，CA 证书在 `/etc/elasticsearch/certs/ca.crt`；凭据请通过受控环境注入，不要提交到仓库）：

```bash
# 查看/读取 ES 凭据（需 root；不要泄露到仓库或不可信日志）
sudo cat /etc/elasticsearch/credentials.env
ES_KIBANA_PASS="$(sudo sed -n "s/^ES_KIBANA_SYSTEM_PASSWORD='//;s/'$//p" /etc/elasticsearch/credentials.env)"

sudo KIBANA_ES_HOSTS="https://127.0.0.1:9200" \
     KIBANA_ES_USERNAME="kibana_system" KIBANA_ES_PASSWORD="$ES_KIBANA_PASS" \
     KIBANA_ES_CA_CERT="/etc/elasticsearch/certs/ca.crt" \
     KIBANA_SECURITY_ENCRYPTION_KEY="<至少32字符随机密钥>" \
     KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY="<至少32字符随机密钥>" \
     bash install-kibana.sh
```

> 如果 ES 显式使用 `ES_SECURITY_MODE=insecure`（无认证、明文 HTTP），则使用 `KIBANA_ES_HOSTS="http://127.0.0.1:9200"`，不传用户名/密码/CA 即可。

脚本执行流程：

1. 校验 root、模板文件、版本号、架构、端口、数据目录、ES 地址、可选认证/CA/密钥参数合法性；
2. 识别操作系统（yum/apt 双分支：CentOS/RHEL/Rocky/Alma/OL 7/8/9、Kylin V10、Ubuntu 20.04/22.04/24.04），检查 systemd 与基础工具（已有工具时不访问软件源）；
3. 检查 Elasticsearch 可达（默认 `${KIBANA_ES_HOSTS}` 首个地址根端点；401/403 时提示配置认证凭据/CA；不可达直接失败并提示先启动 ES）；
4. 定位本地安装包（优先 `KIBANA_TARBALL` → `KIBANA_TGZ` → 脚本同目录 → `/usr/local/src/`），均未找到才按 `KIBANA_DOWNLOAD_URL` 下载；校验 SHA512（9.6.0 x86_64/aarch64 内置官方值；支持 `KIBANA_SHA512` 覆盖、`KIBANA_SKIP_CHECKSUM=1` 跳过但仍做 `tar -tzf` 检查）；
5. 解压到临时目录（`tar --no-same-owner`），定位 `bin/kibana` 与 `config/kibana.yml`；
6. 停止已有 `kibana` 服务并检查 `KIBANA_PORT` 未被占用；
7. 创建系统用户组/无登录系统用户 `kibana`，准备 `KIBANA_DATA_DIR`（默认 `/var/lib/kibana`，`kibana:kibana 0750`，重复安装保留数据）；
8. 安装到 `/opt/kibana`（替换旧二进制，保留数据目录）；
9. 复制包内 `config/` 到 `/etc/kibana/`（保留 `node.options`），按模板生成 `/etc/kibana/kibana.yml`；追加 `elasticsearch.hosts` 与可选认证/CA/加密密钥；如配置 `KIBANA_ES_CA_CERT`，复制到 `/etc/kibana/certs/es-ca.pem`；配置目录 `root:kibana 0750`、文件 `0640`；
10. 安装 `/etc/systemd/system/kibana.service`（`User/Group=kibana`、`Environment=KBN_PATH_CONF=/etc/kibana`、`Environment=HOME=/var/lib/kibana`、`ExecStart=/opt/kibana/bin/kibana`、`LimitNOFILE=65535`、`LimitNPROC=4096`、`TimeoutStartSec=120`、`Restart=on-failure`、`RestartSec=10`、`SuccessExitStatus=143`），`daemon-reload`、`enable`、`restart`；
11. 等待 `http://127.0.0.1:5601/api/status` 返回 HTTP 200 且 JSON 包含 `"level": "available"`（最多 `WAIT_TIMEOUT=300` 秒）；超时输出 `systemctl status`/`journalctl` 尾部与排查建议；
12. 校验 Elasticsearch 根端点/版本/health（非 red），输出汇总、访问地址、防火墙与安全提示。

安装脚本可重复执行：会停止旧服务、替换 `/opt/kibana`、按模板重新生成 `/etc/kibana/kibana.yml`，保留 `/var/lib/kibana` 数据；已在生产环境自定义过 `kibana.yml` 的，重跑前请先备份或通过环境变量重新传入认证/CA/密钥等配置。

## 5. 离线准备（无外网环境）

脚本优先使用本地安装包，不会访问网络。把对应架构的 tarball 放到 `/usr/local/src/` 或本目录即可（也可用环境变量显式指定）；官方下载页：`https://www.elastic.co/downloads/kibana`（选择 Linux x86_64 / aarch64）：

| 架构/文件 | 下载地址 | 大小 | SHA512 |
| --- | --- | --- | --- |
| x86_64 `kibana-9.6.0-linux-x86_64.tar.gz` | `https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-x86_64.tar.gz` | `474,664,158` 字节 | `d1ebb2e869da953e57cc96ea7a0125572d393c396be750fe6dfecfecc682e6b7360dc7b3ef7b070160b1c6e440ccd630c833e228c8e0f9647174343e4ba26d34` |
| aarch64 `kibana-9.6.0-linux-aarch64.tar.gz` | `https://artifacts.elastic.co/downloads/kibana/kibana-9.6.0-linux-aarch64.tar.gz` | `486,780,258` 字节 | `687912b7d521f9d7b43f7912bb642ba6551d2a735d4f2fbecc89cc1868d541ed3bce625fe57e53744d3749f38a5b8877b9e1957fdbf9d77ea96793f5845c0b0a` |

离线校验示例：

```bash
sha512sum /usr/local/src/kibana-9.6.0-linux-x86_64.tar.gz
# 或
sha512sum /usr/local/src/kibana-9.6.0-linux-aarch64.tar.gz
```

典型离线安装命令：

```bash
cd kibana/01-standalone
sudo bash install-kibana.sh
# 显式指定包路径 / 内网镜像
sudo KIBANA_TARBALL=/usr/local/src/kibana-9.6.0-linux-x86_64.tar.gz bash install-kibana.sh
sudo KIBANA_DOWNLOAD_URL=http://mirror.example.com/kibana/kibana-9.6.0-linux-x86_64.tar.gz bash install-kibana.sh
```

## 6. 参数表（环境变量）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `KIBANA_VER` | `9.6.0` | 目标版本（接受 `v9.6.0`）；非 9.6.0 未内置 SHA512，需 `KIBANA_SHA512` 或跳过校验 |
| `KIBANA_ARCH` | `uname -m` 归一化 | `x86_64` 或 `aarch64`（也接受 amd64/x64/arm64） |
| `KIBANA_TARBALL` / `KIBANA_TGZ` | 空 | 指定本地安装包路径（最高优先级，跳过查找与下载） |
| `KIBANA_DOWNLOAD_URL` | 官方 artifacts 地址 | 覆盖下载地址（内网镜像） |
| `KIBANA_SHA512` | 9.6.0 内置值 | 覆盖安装包 SHA512（128 位 hex，大小写不敏感） |
| `KIBANA_SKIP_CHECKSUM` | `0` | 设为 `1` 跳过 SHA512（仍做 tar 完整性检查） |
| `KIBANA_SERVER_NAME` | `kibana` | `server.name` |
| `KIBANA_HOST` | `0.0.0.0` | `server.host`（IPv4 或主机名，不支持 IPv6 字面量） |
| `KIBANA_PORT` | `5601` | `server.port`（1-65535） |
| `KIBANA_ES_HOSTS` | `http://127.0.0.1:9200` | ES 地址（逗号分隔或 JSON 数组字符串；别名 `ELASTICSEARCH_HOSTS`） |
| `KIBANA_ES_USERNAME` / `KIBANA_ES_PASSWORD` | 空 | 可选；ES 开启 security 时的认证凭据（需同时设置，通常用 `kibana_system`） |
| `KIBANA_ES_CA_CERT` | 空 | 可选；ES HTTPS CA 证书绝对路径，复制到 `/etc/kibana/certs/es-ca.pem` 并写入 `elasticsearch.ssl.certificateAuthorities` |
| `KIBANA_SECURITY_ENCRYPTION_KEY` | 空 | 可选；至少 32 字符，写入 `xpack.security.encryptionKey` |
| `KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY` | 空 | 可选；至少 32 字符，写入 `xpack.encryptedSavedObjects.encryptionKey` |
| `KIBANA_DATA_DIR` | `/var/lib/kibana` | `path.data` 数据目录（绝对路径且不能为 `/`） |
| `WAIT_TIMEOUT` / `KIBANA_WAIT_TIMEOUT` | `300` | 等待 `/api/status` available 超时（秒） |

参数约束：`KIBANA_SERVER_NAME` 仅支持字母/数字/`._-`；`KIBANA_HOST` 仅支持 IPv4/主机名；`KIBANA_ES_HOSTS` 每项须以 `http://` 或 `https://` 开头且不含空白/引号/反斜杠；`KIBANA_DATA_DIR` 必须为绝对路径且不含空白/引号/`&`/`|`；认证用户名与密码必须同时设置。

## 7. 安装结果与关键路径

| 路径 | 说明 |
| --- | --- |
| `/opt/kibana` | Kibana 9.6.0 二进制、模块、插件与自带 Node.js（替换旧二进制，不存业务数据） |
| `/etc/kibana/kibana.yml` | 单机配置（`server.name`/`server.host`/`server.port`/`path.data`/`telemetry.optIn` 及脚本追加的 `elasticsearch.hosts`/认证/CA/加密密钥），`root:kibana 0640` |
| `/etc/kibana/` | 配置目录 `KBN_PATH_CONF`，`root:kibana 0750`；含包内 `node.options` 等 |
| `/etc/kibana/certs/es-ca.pem` | 仅在设置 `KIBANA_ES_CA_CERT` 时生成（`root:kibana 0640`） |
| `/var/lib/kibana` | `path.data` 数据目录（`kibana:kibana 0750`；重复安装保留） |
| `/etc/systemd/system/kibana.service` | systemd 单元（`User/Group=kibana`、`KBN_PATH_CONF=/etc/kibana`、`HOME=/var/lib/kibana`、`ExecStart=/opt/kibana/bin/kibana`） |
| 系统用户/组 `kibana` | 无登录系统用户（nologin）；Kibana 不建议以 root 运行 |

生成的 `/etc/kibana/kibana.yml` 主要配置示例（默认演练）：

```yaml
server.port: 5601
server.host: "0.0.0.0"
server.name: "kibana"
path.data: /var/lib/kibana
telemetry.optIn: false

# ===== Elasticsearch 连接（由 install-kibana.sh 生成）=====
elasticsearch.hosts: ["http://127.0.0.1:9200"]
```

## 8. 验证

安装脚本末尾已自动验证；后续可在 `kibana/` 目录执行 `./manage.sh single verify`，或手工执行：

```bash
systemctl status kibana --no-pager

# Kibana 状态接口（应 HTTP 200 且 overall level=available）
curl -fsS http://127.0.0.1:5601/api/status

# 浏览器访问：http://<宿主机IP>:5601

# ES 连通与健康（默认无认证）
curl -fsS http://127.0.0.1:9200/
curl -fsS http://127.0.0.1:9200/_cluster/health

# 日志
journalctl -u kibana -n 100 --no-pager
journalctl -u kibana -f
```

说明：

- 若模板默认 `server.host` 被改为非回环具体 IP，请把命令中的 `127.0.0.1` 替换为该地址；
- 若配置了 ES 认证/CA，手工 curl 时请加 `-u <user>:<password>` 与 `--cacert /etc/kibana/certs/es-ca.pem`；
- 健康检查以 `/api/status` 的 `"level": "available"` 为准；`/api/status` 是 JSON API，浏览器访问根路径 `/` 才是 Kibana Web UI。

## 9. 运维、升级与回滚

统一入口（需 root，除升级为只打印步骤）：

```bash
cd kibana
sudo ./manage.sh single deploy
./manage.sh single status
./manage.sh single verify
./manage.sh single start
./manage.sh single stop
./manage.sh single restart
./manage.sh single upgrade 9.7.0
./manage.sh single logs
```

systemd 管理：

```bash
systemctl status kibana --no-pager
systemctl start kibana
systemctl stop kibana
systemctl restart kibana
systemctl enable kibana
journalctl -u kibana -n 100 --no-pager
```

**升级（手动步骤）**：

1. 备份 `/opt/kibana`、`/etc/kibana`（及按需备份 `/var/lib/kibana`）；
2. 确认 Elasticsearch 健康且版本与目标 Kibana 兼容（建议先升级 ES；Kibana 版本不应高于 ES；跨版本遵循 Elastic 官方兼容矩阵）；
3. 准备目标版本对应架构 tarball：`kibana-<版本>-linux-<x86_64|aarch64>.tar.gz`，放到 `/usr/local/src/` 或本目录，或用 `KIBANA_TARBALL` 指定；
4. 执行安装脚本（保留 `/var/lib/kibana` 数据，重新生成 `/etc/kibana/kibana.yml`；如已配置 ES 认证/CA/自定义地址/加密密钥，请带上原环境变量）：

   ```bash
   sudo systemctl stop kibana
   sudo KIBANA_VER=9.7.0 KIBANA_TARBALL=/usr/local/src/kibana-9.7.0-linux-x86_64.tar.gz \
        [KIBANA_ES_HOSTS=... KIBANA_ES_USERNAME=... KIBANA_ES_PASSWORD=... KIBANA_ES_CA_CERT=...] \
        bash install-kibana.sh
   ```

5. 验证：`./manage.sh single verify`；
6. 回滚：停止服务，恢复备份的 `/opt/kibana` 与 `/etc/kibana`（必要时数据目录），启动并验证。

> 非 9.6.0 版本未内置 SHA512，需设置 `KIBANA_SHA512=<128位hex>` 或 `KIBANA_SKIP_CHECKSUM=1`（仍做 tar 完整性检查）。

## 10. 安全与注意事项（红线）

- **ES 安全模式与默认连接**：`elasticsearch/01-standalone` 默认 secure（HTTPS TLS + 强口令），Kibana 必须通过 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（见 `/etc/elasticsearch/credentials.env`）与 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt` 连接；若 ES 显式 `ES_SECURITY_MODE=insecure` 或连接关闭 security 的 Docker ES，则可使用 `http://` 无认证连接（仅隔离内网/测试环境）；
- **生产必须开启 ES security + TLS + 强口令**：
  - ES 启用 `xpack.security.enabled: true`、HTTP TLS、用户/角色（RBAC）；
  - Kibana 通过 `KIBANA_ES_HOSTS=https://...`、`KIBANA_ES_USERNAME` / `KIBANA_ES_PASSWORD`（使用 `kibana_system` 等最小权限内置用户）、`KIBANA_ES_CA_CERT` 配置连接；
  - 配置 Kibana 加密密钥：`KIBANA_SECURITY_ENCRYPTION_KEY` 与 `KIBANA_ENCRYPTED_SAVED_OBJECTS_ENCRYPTION_KEY`（至少 32 字符随机值；多实例部署必须一致，建议用 `openssl rand -hex 32` 或安装后的 `/opt/kibana/bin/kibana-encryption-keys generate` 生成，凭据/密钥不要提交仓库）；
  - Kibana 对外启用 HTTPS（可通过 `server.ssl.enabled`/`server.ssl.certificate`/`server.ssl.key` 配置，或前置 Nginx/HAProxy 终止 TLS，并限制来源）；
- **端口限制**：`5601` 仅对运维网段开放，禁止暴露公网/不可信网络；`9200` 由 ES 侧限制来源，默认仅内网；
- **多实例说明**：Kibana 没有类似 Elasticsearch 的集群共识/选主；多实例高可用时，多台 Kibana 共享同一个 ES 并配置相同的 ES 地址与加密密钥，前置负载均衡，且 `server.publicBaseUrl` 等保持一致；
- **凭据/密钥管理**：`/etc/kibana/kibana.yml` 权限 `root:kibana 0640`，包含认证密码/密钥时严禁放宽权限或提交仓库；
- **升级顺序**：先升级 ES 并确认健康，再升级 Kibana；Kibana 版本不要高于所连接的 ES 版本。

## 11. 常见问题

- **安装时提示无法访问 Elasticsearch**：先确认 ES 已启动且根端点可访问；若连接默认 secure 的裸机 ES，请使用 `curl -fsS --cacert /etc/elasticsearch/certs/ca.crt -u "elastic:<密码>" https://127.0.0.1:9200/` 验证，并为 Kibana 设置 `KIBANA_ES_HOSTS=https://127.0.0.1:9200`、`KIBANA_ES_USERNAME=kibana_system`、`KIBANA_ES_PASSWORD`（来自 `/etc/elasticsearch/credentials.env`）及 `KIBANA_ES_CA_CERT=/etc/elasticsearch/certs/ca.crt`；若 ES 在其它机器/端口，用 `KIBANA_ES_HOSTS` 指定；若返回 401/403，请检查 Kibana 凭据（及 HTTPS 的 CA 证书）；
- **安装提示“未内置 Kibana <版本> 的 SHA512”**：非 9.6.0 版本未内置官方校验值，设置 `KIBANA_SHA512=<128位hex>`（可从官方 `.sha512` 文件获取）或仅测试时可 `KIBANA_SKIP_CHECKSUM=1`；正式环境建议保持校验；
- **等待 `/api/status` 超时**：查看 `journalctl -u kibana -n 100 --no-pager`；常见原因：ES 不可达/认证失败、端口 5601 被占用、内存不足（Kibana 常驻约数百 MB~1GB，建议至少 2GB 可用内存）、`/var/lib/kibana` 权限不是 `kibana:kibana`、`server.host` 配置为不可达地址；
- **启动日志出现 `threatIntel` / `.elser-2-elasticsearch` / `entityAnalytics.migration` 等 ERROR/WARN**：在关闭 ES security/ML/推断端点的演练环境属已知后台噪声，不影响 `/api/status` overall available，可忽略或按需关闭相关功能（详见 [`../README.md`](../README.md) 第 12 节）；
- **修改 `kibana.yml` 后如何生效**：`systemctl restart kibana`，等待 `/api/status` again available；注意重新执行安装脚本会按模板重写 `kibana.yml`，自定义配置请同时保留环境变量或先备份；
- **与 Docker 形态的关系**：裸机单机直接监听本机 `5601` 并连接 ES 地址，不依赖 Docker/es-net；Docker 形态（`02-docker`）仍复用 `elasticsearch/02-docker` 的 `es-net` 与 `elasticsearch:9200`。两种形态不要在同一台机器上同时占用 `5601`。