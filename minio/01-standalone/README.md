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

### 离线准备二进制示例（在联网机器交叉编译）

```bash
# 需要 Go 1.24.8 与 MinIO 源码 tag RELEASE.2025-10-15T17-29-55Z（commit 9e49d5e7a648...）
tar -xzf minio-RELEASE.2025-10-15T17-29-55Z.tar.gz -C minio-src --strip-components=1
cd minio-src
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
  go build -tags kqueue -trimpath \
  -ldflags "-s -w \
    -X github.com/minio/minio/cmd.Version=RELEASE.2025-10-15T17-29-55Z \
    -X github.com/minio/minio/cmd.ReleaseTag=RELEASE.2025-10-15T17-29-55Z \
    -X github.com/minio/minio/cmd.CommitID=b63f0dca577417d8f0f17359e7b38a3d3183acdc" \
  -o minio-linux-amd64 .

# 可选 mc 客户端（tag RELEASE.2025-08-13T08-35-41Z）
# CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags kqueue -trimpath -o mc-linux-amd64 .

# ARM64（aarch64）交叉编译：同一源码 tag，将 GOARCH=amd64 改为 arm64、输出名改为
# minio-linux-arm64 / mc-linux-arm64 即可（ldflags 不变）：
# CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
#   go build -tags kqueue -trimpath \
#   -ldflags "-s -w \
#     -X github.com/minio/minio/cmd.Version=RELEASE.2025-10-15T17-29-55Z \
#     -X github.com/minio/minio/cmd.ReleaseTag=RELEASE.2025-10-15T17-29-55Z \
#     -X github.com/minio/minio/cmd.CommitID=b63f0dca577417d8f0f17359e7b38a3d3183acdc" \
#   -o minio-linux-arm64 .
# CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -tags kqueue -trimpath -o mc-linux-arm64 .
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
5. 生成 `/etc/minio/minio.env`（权限 0640 root:minio，含 `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` / `MINIO_BROWSER`）；
6. 写入 `/etc/systemd/system/minio.service`（兼容 CentOS 7 systemd 219），`enable` + `restart`；
7. 等待 `http://127.0.0.1:9000/minio/health/live` 返回 200，并在有 `mc` 时做 alias/mb/cp/cat 读写校验。

### 可修改参数 / 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `MINIO_BIN` / `MC_BIN` | 自动探测 `/usr/local/src/minio`、`/usr/local/src/mc` | 离线二进制路径 |
| `MINIO_VERSION` | `RELEASE.2025-10-15T17-29-55Z` | 固定源码 tag |
| `MINIO_ROOT_USER` | `minioadmin` | root 账号（至少 3 位，生产修改） |
| `MINIO_ROOT_PASSWORD` | `ChangeMe_123` | root 密码（**至少 8 位，投产必须修改**） |
| `MINIO_API_PORT` | `9000` | S3 API 端口 |
| `MINIO_CONSOLE_PORT` | `9001` | Console 端口 |
| `MINIO_DATA_DIR` | `/var/lib/minio/data` | 数据目录 |
| `WAIT_TIMEOUT` | `90` | 等待健康检查超时（秒） |

> 已存在 `/etc/minio/minio.env` 时脚本会保留现有账号密码（不覆盖）；如需重置请先备份并删除该文件。

## 3. 验证与管理

```bash
systemctl status minio --no-pager
minio --version
curl -fsS http://127.0.0.1:9000/minio/health/live && echo live-ok
journalctl -u minio -n 100 --no-pager

# S3 读写（/usr/local/bin/mc）
MC_CONFIG_DIR=/tmp/.mc bash -c '
  mc alias set local http://127.0.0.1:9000 minioadmin ChangeMe_123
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
- 修改账号密码需编辑 `/etc/minio/minio.env` 后 `systemctl restart minio`；
- 升级前请完整备份 `/var/lib/minio/data` 与 `/etc/minio`；
- 真机测试记录见 [`docs/etcd-minio-test-report.md`](../../docs/etcd-minio-test-report.md)。
