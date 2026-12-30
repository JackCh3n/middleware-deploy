# Redis Cluster（3 主 3 从）部署说明

基于 Docker Compose 的 Redis Cluster 部署：6 个 `redis:8.12.2` 节点，`--cluster-replicas 1` 建群后为 3 主 3 从，16384 个 slot 均匀分布在 3 个主节点，任一主宕机其从节点自动接替。

- 宿主端口：数据 `7000-7005`、集群总线 `17000-17005`（两段端口必须同时放行，总线不通集群无法组建）。
- 密码：**部署默认生成 20 位随机密码**（未指定 `REDIS_PASS` 且无已有配置时自动生成并打印）；支持 `REDIS_PASS='强密码' bash create-cluster.sh` 指定；密码写入 `conf/node-1..6.conf`（已加入 `.gitignore`）。查看/修改/重置统一使用 `../manage.sh cluster show-password | change-password [新密码] | reset-password [新密码]`。
- 版本：镜像 `redis:8.12.2`（改 `docker-compose.yml` 的 `image` 字段即可换版本）。

## 1. 单机快速部署（推荐先跑通）

6 个节点全部跑在同一台机器上，一条命令完成"生成配置 → 启动容器 → 建群 → 验证"：

```bash
cd redis/04-cluster
bash create-cluster.sh                              # 默认随机密码
# 或指定密码：
REDIS_PASS='Str0ngPass_2026' bash create-cluster.sh
# 多网卡机器显式指定宿主机 IP：
bash create-cluster.sh 192.168.1.100
```

脚本内部流程（等价手动分步）：

```bash
bash gen-configs.sh 192.168.1.100                     # 1) 模板生成 conf/node-1..6.conf（默认随机密码）
docker compose up -d                                  # 2) 启动 6 个节点容器
PASS="$(../manage.sh cluster show-password | sed -n 's/^密码：//p')"  # 或从 conf/node-1.conf 读取 requirepass
docker exec redis-node-1 redis-cli -a "$PASS" --no-auth-warning \
  --cluster create 192.168.1.100:7000 192.168.1.100:7001 192.168.1.100:7002 \
  192.168.1.100:7003 192.168.1.100:7004 192.168.1.100:7005 \
  --cluster-replicas 1 --cluster-yes                  # 3) 建群
```

验证（先用 `../manage.sh cluster show-password` 获取当前密码）：

```bash
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning cluster info     # cluster_state:ok
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning cluster nodes    # 3 master + 3 slave
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning --cluster check 192.168.1.100:7000
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --no-auth-warning -c set hello ok  # 读写验证
```

## 2. 多机部署（每台机器 1 个节点）

6 台机器各跑 1 个节点（生产推荐，真正实现故障域隔离）。**IP 列表集中在 `create-cluster.sh` 顶部 `NODE_ADDRS` 变量**，端口映射无需改动（每台机器保留本机节点序号的默认映射即可，例如 node-2 所在机器仍映射 `7001:7000`/`17001:17000`）。

步骤（以下 `<本机IP>` 替换为各台机器的实际 IP，`K` 替换为节点序号 1-6）：

```bash
# 1) 将本目录（04-cluster/）完整拷贝到各台机器（scp/rsync 均可）
# 2) 每台机器以同一个 REDIS_PASS 生成自己的节点配置（生成 conf/node-K.conf，announce 该机 IP 与端口 700(K-1)/1700(K-1)）
#    注意：多机部署必须显式传入同一密码；若不传，每台首次会各自随机生成不同密码导致建群失败
REDIS_PASS='Str0ngPass_2026' bash gen-configs.sh <本机IP>
# 3) 每台机器只启动本机序号对应的节点服务（compose 只会拉起该服务）
docker compose up -d redis-node-K
# 4) 各机器防火墙放行本节点端口（node-K 对应 700(K-1) 与 1700(K-1)）
firewall-cmd --permanent --add-port=7001/tcp --add-port=17001/tcp && firewall-cmd --reload   # CentOS 示例
ufw allow 7001/tcp && ufw allow 17001/tcp                                                   # Ubuntu 示例
```

然后在 **redis-node-1 所在机器** 上修改 `create-cluster.sh` 顶部 `NODE_ADDRS` 变量并以同一密码建群：

```bash
NODE_ADDRS=("192.168.1.11:7000" "192.168.1.12:7001" "192.168.1.13:7002"
            "192.168.1.14:7003" "192.168.1.15:7004" "192.168.1.16:7005")
```

```bash
REDIS_PASS='Str0ngPass_2026' bash create-cluster.sh    # NODE_ADDRS 非空即进入多机模式：跳过本地生成/启动，直接探测并建群
```

多机模式说明：

- `create-cluster.sh` 的建群与探活命令通过 `docker exec redis-node-1` 执行，因此**必须在 redis-node-1 所在机器上运行**。
- `gen-configs.sh` 在每台机器上都会生成全部 6 份配置，但该机只会挂载并使用自己序号的 `conf/node-K.conf`，其余文件不生效，无需清理。
- 多机部署各机器之间无共享存储：密码查看用 `../manage.sh cluster show-password`（读取本机 conf）；修改/重置密码需在每台机器以相同 `REDIS_PASS` 重新执行 `gen-configs.sh <本机IP>` 并重启本机节点容器（或逐节点手工 `CONFIG SET` 并同步配置），保证 6 节点密码一致。

## 3. 日常运维命令

```bash
# 销毁集群（容器/网络/数据卷 + 生成的配置全部清理，可随时重建）
bash destroy.sh

# 查看/修改/重置密码（单机 6 容器形态，一条命令更新全部节点；支持 -y 免确认）
../manage.sh cluster show-password
../manage.sh cluster change-password 'NewPass_2026' -y
../manage.sh cluster reset-password -y

# 查看集群状态 / 节点 / slot 分布（<密码> 可用 ../manage.sh cluster show-password 获取）
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' cluster info
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' cluster nodes

# 一致性检查（slot 覆盖与主从配对是否正常）
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' --cluster check 192.168.1.100:7000

# 手动故障转移演练（把 node-1 的主角色转给其从节点）
docker exec redis-node-1 redis-cli -p 7000 -a '<密码>' cluster failover
```

扩缩容（add-node / reshard / del-node 完整命令）见上级目录 `redis/README.md` 第 5.2 节。

## 4. 密码管理

模板 `redis-cluster.tpl.conf` 中 `requirepass`/`masterauth` 使用占位符 `@@REDIS_PASS@@`，由 `gen-configs.sh` 注入；`create-cluster.sh` 按"显式 `REDIS_PASS` > 已有 `conf/node-1.conf` 密码 > 单机随机生成 / 多机要求显式指定"解析，并打印当前密码。

单机 6 容器形态：

- `../manage.sh cluster show-password`：查看当前密码（读取 `conf/node-1.conf`）；
- `../manage.sh cluster change-password [新密码]`：验证旧密码后在线 `CONFIG SET` 更新 6 节点的 `requirepass`/`masterauth`，并同步写回 `conf/node-1..6.conf`；
- `../manage.sh cluster reset-password [新密码]`：不校验旧密码，重写 6 份节点配置并 `--force-recreate` 重建全部容器（数据卷与 `nodes.conf` 保留），等待 `cluster_state:ok`。

多机形态（每台 1 节点）：`../manage.sh cluster` 的密码动作仅适用于单机 Compose 形态；多机请在三台/六台机器统一用同一 `REDIS_PASS` 重新生成配置并重启节点容器，或在每台机器分别执行等价变更，确保所有节点密码一致后再验证 `cluster info`。
