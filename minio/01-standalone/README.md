# MinIO 裸机单机形态（01-standalone）

本目录用 `install-minio.sh` 在裸机/虚机上安装并运行单节点 MinIO（S3 API `9000`，Console `9001`），
由 systemd 托管，支持完全离线安装。

## 1. 制品来源

MinIO 社区版已改为 **Source-Only 分发**（`dl.min.io` 返回 410，官方不再提供预编译二进制；GitHub
`minio/minio` 已归档，最后 tag `RELEASE.2025-10-15T17-29-55Z`）。安装脚本按以下优先级获取二进制：

1. **本地预置二进制**（离线最推荐）：`MINIO_BIN=/path/to/minio`，或自动探测
   `/usr/local/src/minio`、脚本同目录 `minio`、`/root/minio`；可选 `MC_BIN`（默认探测 `/usr/local/src/mc`、脚本同目录 `mc`、`/root/mc`）。
2. **固定 tag 源码构建**：本机有 Go >= 1.24.8 时，从本地源码包 `MINIO_SRC_TARBALL` 或
   `https://codeload.github.com/minio/minio/tar.gz/refs/tags/RELEASE.2025-10-15T17-29-55Z` 构建；
   可用 `MINIO_BUILD_FROM_SOURCE=0` 禁用该兜底。
3. **官方归档 URL**：`MINIO_DOWNLOAD_URL` 可覆盖为内网镜像（默认 dl.min.io 当前为 410，仅兼容入口）。

官方归档发布页：`https://github.com/minio/minio/releases/tag/RELEASE.2025-10-15T17-29-55Z`；历史下载页：`https://min.io/download`。归档前官方预编译二进制地址（现已返回 410，仅作内网镜像/打包参考），提供 x86_64 与 ARM64 两架构：
- x86_64：`https://dl.min.io/server/minio/release/linux-amd64/archive/minio.RELEASE.2025-10-15T17-29-55Z`
- ARM64：`https://dl.min.io/server/minio/release/linux-arm64/archive/minio.RELEASE.2025-10-15T17-29-55Z`

### CI 构建二进制（推荐，免本地 Go）

仓库已提供共享脚本 `scripts/build-minio-binaries.sh` 与 CI 流水线，可直接下载 CI 构建好的静态二进制（`CGO_ENABLED=0`，兼容 CentOS 7）：

- **GitHub Actions**：`.github/workflows/minio-binaries.yml`，push `main`（`minio/**`、构建脚本或 workflow 变更）自动构建并上传 Actions 制品；手动执行 **MinIO Binaries → Run workflow** 默认创建/更新 Release `minio-RELEASE.2025-10-15T17-29-55Z` 并上传附件；
- **CNB**：`.cnb.yml` 的 `minio-binaries` 流水线（`golang:1.24.8`）自动构建并上传为当前 commit 附件；
- 产物：`minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64.tar.gz`、`minio-RELEASE.2025-10-15T17-29-55Z-linux-arm64.tar.gz`、`SHA256SUMS`。

下载后校验并放置到脚本默认识别路径：

```bash
sha256sum -c SHA256SUMS
tar -xzf minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64.tar.gz   # ARM64 改 linux-arm64
sudo install -m 0755 minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64/minio /usr/local/src/minio
sudo install -m 0755 minio-RELEASE.2025-10-15T17-29-55Z-linux-amd64/mc    /usr/local/src/mc
sudo bash install-minio.sh
```

### 手工交叉编译（本地无 CI 时）

```bash
# 需要 Go 1.24.8。MinIO 源码 tag RELEASE.2025-10-15T17-29-55Z
# commit 9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a
tar -xzf minio-RELEASE.2025-10-15T17-29-55Z.tar.gz -C minio-src --strip-components=1
(
  cd minio-src
  CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOTOOLCHAIN=local \
    go build -tags kqueue -trimpath \
    -ldflags "-s -w \
      -X github.com/minio/minio/cmd.Version=RELEASE.2025-10-15T17-29-55Z \
      -X github.com/minio/minio/cmd.ReleaseTag=RELEASE.2025-10-15T17-29-55Z \
      -X github.com/minio/minio/cmd.CommitID=9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a \
      -X github.com/minio/minio/cmd.ShortCommitID=9e49d5e7a648 \
      -X github.com/minio/minio/cmd.CopyrightYear=2025" \
    -o ../minio-linux-amd64 .
)
# ARM64：同一源码改为 GOARCH=arm64、输出名改为 minio-linux-arm64 即可

# 可选 mc 客户端：tag RELEASE.2025-08-13T08-35-41Z
# commit 7394ce0dd2a80935aded936b09fa12cbb3cb8096
tar -xzf mc-RELEASE.2025-08-13T08-35-41Z.tar.gz -C mc-src --strip-components=1
(
  cd mc-src
  CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOTOOLCHAIN=local \
    go build -tags kqueue -trimpath \
    -ldflags "-s -w \
      -X github.com/minio/mc/cmd.Version=RELEASE.2025-08-13T08-35-41Z \
      -X github.com/minio/mc/cmd.ReleaseTag=RELEASE.2025-08-13T08-35-41Z \
      -X github.com/minio/mc/cmd.CommitID=7394ce0dd2a80935aded936b09fa12cbb3cb8096 \
      -X github.com/minio/mc/cmd.ShortCommitID=7394ce0dd2a8 \
      -X github.com/minio/mc/cmd.CopyrightYear=2025" \
    -o ../mc-linux-amd64 .
)
# ARM64：同一源码改为 GOARCH=arm64、输出名改为 mc-linux-arm64 即可
```

将对应架构的 `minio-linux-amd64` / `minio-linux-arm64` 与 `mc-linux-amd64` / `mc-linux-arm64` 上传到目标机 `/usr/local/src/minio`、`/usr/local/src/mc`（x86_64 用 amd64，ARM64 用 arm64）并 `chmod +x`，
然后执行 `bash install-minio.sh`。

## 2. 一键安装

```bash
sudo bash install-minio.sh
# 或指定离线二进制
sudo MINIO_BIN=/usr/local/src/minio MC_BIN=/usr/local/src/mc bash install-minio.sh
```

脚本执行流程：
1. 识别 CentOS/Ubuntu 双分支（已具备 curl/tar 等基础命令时跳过包管理器，兼容离线）；
2. 按优先级准备 `minio`（与可选 `mc`）二进制并校验版本；
3. 创建无登录系统用户 `minio`；
4. 创建数据目录 `/var/lib/minio/data` 与配置目录 `/etc/minio`；
5. 生成 `/etc/minio/minio.env`（权限 0640 root:minio，含 `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` / `MINIO_BROWSER`；未指定 `MINIO_ROOT_PASSWORD` 时自动生成 20 位随机密码并在安装结果中打印）；
6. 写入 `/etc/systemd/system/minio.service`（兼容 CentOS 7 systemd 219），`enable` + `restart`；
7. 等待 `http://127.0.0.1:9000/minio/health/live` 返回 200，并在有 `mc` 时做 alias/mb/cp/cat 读写校验。

### 可修改参数 / 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `MINIO_BIN` / `MC_BIN` | 自动探测 `/usr/local/src/minio`、`/usr/local/src/mc` | 离线二进制路径 |
| `MINIO_VERSION` | `RELEASE.2025-10-15T17-29-55Z` | 固定源码 tag |
| `MINIO_ROOT_USER` | `minioadmin` | root 账号（至少 3 位，生产修改） |
| `MINIO_ROOT_PASSWORD` | 安装时随机生成（20 位字母数字） | root 密码；显式指定时**至少 8 位**，后期可用 `--pwd` 重置 |
| `MINIO_API_PORT` | `9000` | S3 API 端口 |
| `MINIO_CONSOLE_PORT` | `9001` | Console 端口 |
| `MINIO_DATA_DIR` | `/var/lib/minio/data` | 数据目录 |
| `WAIT_TIMEOUT` | `90` | 等待健康检查超时（秒） |

> 已存在 `/etc/minio/minio.env` 时脚本会保留现有账号密码（不覆盖）；如需重置密码请使用 `--pwd`（见下）。

### 重置 / 设置密码（`--pwd`）

```bash
sudo bash install-minio.sh --pwd            # 随机生成新密码并重启服务
sudo bash install-minio.sh --pwd 新密码      # 设置为指定密码（至少 8 位）
sudo bash install-minio.sh --help           # 查看用法
```

`--pwd` 只更新 `/etc/minio/minio.env` 中的 `MINIO_ROOT_PASSWORD`（保留文件属主与权限），随后 `systemctl restart minio` 并等待健康检查通过，不重跑安装流程。

注意事项：
- 需 root 执行，且机器上已存在 `/etc/minio/minio.env`（未安装会提示先安装）；
- 指定密码至少 8 位，建议只用字母数字（避免空格/引号等 systemd `EnvironmentFile` 解析问题）；省略新密码时自动生成的随机密码只含字母数字；
- 只重置密码，不修改账号 `MINIO_ROOT_USER`、数据目录与已有数据；
- 非默认端口安装的实例，重置时需带上相同的 `MINIO_API_PORT`（默认 9000），否则健康检查地址不一致；
- 重置后使用旧密码的 `mc` 客户端/应用需同步更新凭据。

## 3. 验证与管理

```bash
systemctl status minio --no-pager
minio --version
curl -fsS http://127.0.0.1:9000/minio/health/live && echo live-ok
journalctl -u minio -n 100 --no-pager

# S3 读写（/usr/local/bin/mc；账号密码从 /etc/minio/minio.env 读取）
MC_CONFIG_DIR=/tmp/.mc bash -c '
  . /etc/minio/minio.env
  mc alias set local http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD"
  mc mb local/demo
  echo hello-minio > /tmp/hello.txt
  mc cp /tmp/hello.txt local/demo/hello.txt
  mc cat local/demo/hello.txt
'
```

浏览器访问 `http://<宿主机IP>:9001`（账号 `minioadmin` / `/etc/minio/minio.env` 中设置的密码）。

防火墙（仅内网）：

```bash
firewall-cmd --permanent --add-port=9000/tcp
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="192.168.10.0/24" port port="9001" protocol="tcp" accept'
firewall-cmd --reload
```

## 4. 卸载 / 重置

```bash
sudo systemctl disable --now minio
sudo rm -f /etc/systemd/system/minio.service && sudo systemctl daemon-reload
# 数据与配置按需删除（谨慎）：
# sudo rm -rf /var/lib/minio /etc/minio /usr/local/bin/minio /usr/local/bin/mc
```

## 5. 注意事项

- 社区版已归档不再接收安全更新；默认明文 HTTP 仅适合内网，生产建议前置 TLS 反向代理并限制来源；
- 重置密码优先用 `sudo bash install-minio.sh --pwd [新密码]`（自动更新 `/etc/minio/minio.env`、重启并做健康检查）；手工编辑 `/etc/minio/minio.env` 后需 `systemctl restart minio`；
- 升级前请完整备份 `/var/lib/minio/data` 与 `/etc/minio`；
- 真机测试记录见 [`docs/etcd-minio-test-report.md`](../../docs/etcd-minio-test-report.md)。
