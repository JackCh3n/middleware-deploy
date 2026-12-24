# Redis Cluster（3 主 3 从）部署说明

基于 Docker Compose 的 Redis Cluster 部署：6 个 `redis:8.12.2` 节点，`--cluster-replicas 1` 建群后为 3 主 3 从，16384 个 slot 均匀分布在 3 个主节点，任一主宕机其从节点自动接替。

- 宿主端口：数据 `7000-7005`、集群总线 `17000-17005`（两段端口必须同时放行，总线不通集群无法组建）。
- 密码：默认 `ChangeMe_123`（必须修改，见文末对照表）。
- 版本：镜像 `redis:8.12.2`（改 `docker-compose.yml` 的 `image` 字段即可换版本）。

## 1. 单机快速部署（推荐先跑通）

6 个节点全部跑在同一台机器上，一条命令完成"生成配置 → 启动容器 → 建群 → 验证"：

```bash
cd redis/04-cluster
vim redis-cluster.tpl.conf    # 修改 requirepass / masterauth（必须！）
vim create-cluster.sh         # 同步修改顶部 REDIS_PASS
bash create-cluster.sh        # 多网卡机器显式指定：bash create-cluster.sh 192.168.1.100
```

脚本内部流程（等价手动分步）：

```bash
bash gen-configs.sh 192.168.1.100                     # 1) 模板生成 conf/node-1..6.conf
docker compose up -d                                  # 2) 启动 6 个节点容器
docker exec redis-node-1 redis-cli -a 'ChangeMe_123' --no-auth-warning \
  --cluster create 192.168.1.100:7000 192.168.1.100:7001 192.168.1.100:7002 \
  192.168.1.100:7003 192.168.1.100:7004 192.168.1.100:7005 \
  --cluster-replicas 1 --cluster-yes                  # 3) 建群
```

验证：

```bash
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' cluster info     # cluster_state:ok
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' cluster nodes    # 3 master + 3 slave
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' --cluster check 192.168.1.100:7000
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' -c set hello ok  # 读写验证
```

## 2. 多机部署（每台机器 1 个节点）

6 台机器各跑 1 个节点（生产推荐，真正实现故障域隔离）。**IP 列表集中在 `create-cluster.sh` 顶部 `NODE_ADDRS` 变量**，端口映射无需改动（每台机器保留本机节点序号的默认映射即可，例如 node-2 所在机器仍映射 `7001:7000`/`17001:17000`）。

步骤（以下 `<本机IP>` 替换为各台机器的实际 IP，`K` 替换为节点序号 1-6）：

```bash
# 1) 将本目录（04-cluster/）完整拷贝到 6 台机器（scp/rsync 均可）
# 2) 每台机器生成自己的节点配置（生成 conf/node-K.conf，announce 该机 IP 与端口 700(K-1)/1700(K-1)）
bash gen-configs.sh <本机IP>
# 3) 每台机器只启动本机序号对应的节点服务（compose 只会拉起该服务）
docker compose up -d redis-node-K
# 4) 各机器防火墙放行本节点端口（node-K 对应 700(K-1) 与 1700(K-1)）
firewall-cmd --permanent --add-port=7001/tcp --add-port=17001/tcp && firewall-cmd --reload   # CentOS 示例
ufw allow 7001/tcp && ufw allow 17001/tcp                                                   # Ubuntu 示例
```

然后在 **redis-node-1 所在机器** 上修改 `create-cluster.sh` 顶部变量并建群：

```bash
NODE_ADDRS=("192.168.1.11:7000" "192.168.1.12:7001" "192.168.1.13:7002"
            "192.168.1.14:7003" "192.168.1.15:7004" "192.168.1.16:7005")
```

```bash
bash create-cluster.sh    # NODE_ADDRS 非空即进入多机模式：跳过本地生成/启动，直接探测并建群
```

多机模式说明：

- `create-cluster.sh` 的建群与探活命令通过 `docker exec redis-node-1` 执行，因此**必须在 redis-node-1 所在机器上运行**。
- `gen-configs.sh` 在每台机器上都会生成全部 6 份配置，但该机只会挂载并使用自己序号的 `conf/node-K.conf`，其余文件不生效，无需清理。

## 3. 日常运维命令

```bash
# 销毁集群（容器/网络/数据卷 + 生成的配置全部清理，可随时重建）
bash destroy.sh

# 查看集群状态 / 节点 / slot 分布
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' cluster info
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' cluster nodes

# 一致性检查（slot 覆盖与主从配对是否正常）
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' --cluster check 192.168.1.100:7000

# 手动故障转移演练（把 node-1 的主角色转给其从节点）
docker exec redis-node-1 redis-cli -p 7000 -a 'ChangeMe_123' cluster failover
```

扩缩容（add-node / reshard / del-node 完整命令）见上级目录 `redis/README.md` 第 5.2 节。

## 4. 密码修改对照表

| 文件 | 需要修改的内容 |
| --- | --- |
| `redis-cluster.tpl.conf` | `requirepass` 与 `masterauth`（两处保持一致） |
| `create-cluster.sh` | 顶部 `REDIS_PASS`（用于建群与探活认证，须与上一步一致） |

修改密码后必须重新执行 `bash gen-configs.sh <IP>`（重新生成 conf）并重建集群，或逐节点 `CONFIG SET` + `CONFIG REWRITE` 滚动修改。
