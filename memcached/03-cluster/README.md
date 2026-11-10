# twemproxy + 3 节点 Memcached「集群」（代理侧分片）

## 1. 架构

```text
                    +----------------------+
                    |      应用 / 客户端     |
                    +----------+-----------+
                               |  只需连一个地址
                               |  （keepalived VIP 或 proxy 列表）
              +----------------+----------------+
              |                                 |
      +-------v--------+                +-------v--------+
      |   twemproxy1   |                |   twemproxy2   |    代理层：ketama 一致性哈希分片
      | 宿主 :22121    |                | 宿主 :22122    |    （双 proxy 对冲单点；生产建议再加 keepalived VIP）
      | stats :22222   |                | stats :22223   |     （自身 JSON 统计，连接即返回）
      +-------+--------+                +-------+--------+
              |                                 |
              +----------------+----------------+
                               |
              +----------------+----------------+
              |                 |                 |
      +-------v--------+ +------v---------+ +-----v----------+
      |      mc1       | |      mc2       | |      mc3       |   存储层：纯内存、无副本
      | 宿主 :11211    | | 宿主 :11212    | | 宿主 :11213    |   （任一节点重启，其上数据丢失，回源重建）
      +----------------+ +----------------+ +----------------+
```

说明：Memcached 原生没有集群协议，这里的「集群」是**代理侧分片**——twemproxy 按 ketama 一致性哈希把 key 分发到 3 个后端节点；数据没有任何副本，可用性与容量都靠代理路由换来。

## 2. 启动 / 验证 / 停止

```bash
cd 03-cluster

# 启动（首次会现场编译 nutcracker，需要联网；内网环境请提前 docker save/load 镜像）
docker compose up -d --build

# 验证：写入 20 个 key，观察三节点分布，并通过 proxy 读取验证命中
bash verify.sh

# 直连单个后端调试（宿主端口 11211/11212/11213）
echo stats | nc 127.0.0.1 11212 | head

# 停止并清理（等价于 docker compose down -v --remove-orphans）
bash stop-all.sh
```

## 3. 生产要点

1. **proxy 高可用（必做）**：twemproxy 自身是单点，本方案虽起 twemproxy1/twemproxy2 两个实例，但若客户端只写死其中一个地址，该实例所在主机故障仍会中断服务。生产上二选一：
   - 双 proxy + **keepalived 漂移 VIP**，客户端只连 VIP（推荐，故障切换对应用无感）；
   - 客户端连接串配置**多个 proxy 地址**（22121/22122）做负载均衡与故障切换。
2. **后端增减节点 = 重建 hash 环，部分 key 失效**：ketama 一致性哈希保证只有环上相邻区间的 key 迁移，但迁移的 key 在新节点上必然 miss；且 memcached 无副本，被摘除节点上的数据直接丢失。扩缩容后需预热，并评估 miss 洪峰对数据库的影响。后端节点权重通过 `nutcracker.yml` 的 `ip:port:weight` 第三段调整。
3. **twemproxy stats 监控（宿主 22222 / 22223）**：nutcracker 自身统计是 **JSON 格式**、监听在独立的 stats 端口（默认 22222，`-s` 参数可改），**连接即返回**（无需发送命令）；注意**数据端口 22121/22122 不响应 stats 命令**。本 compose 已做映射：twemproxy1 → 宿主 `22222`，twemproxy2 → 宿主 `22223`（其容器内经 `-s 22223` 改端口）。宿主机直接采集：`nc 127.0.0.1 22222`；或进容器查看：`docker exec twemproxy1 bash -c 'exec 3<>/dev/tcp/127.0.0.1/22222; cat <&3'`。`./manage.sh cluster status|stats` 已自动经这两个端口打印 twemproxy1 的统计摘要。
4. **内存规划**：本示例 3 节点各 512MB（共 1.5GB），按需调整 compose 中 `command` 的 `-m` 值；注意监控后端 `evictions`（淘汰次数），持续增长说明内存不足。
5. **故障剔除行为**：`nutcracker.yml` 配置了 `auto_eject_hosts: true`，后端连续失败 3 次（`server_failure_limit`）会被临时摘除，2 秒（`server_retry_timeout`）后重试恢复；摘除期间其上 key 的读写会被路由到其余节点（未命中回源），属预期行为。
6. **哈希函数必须用 md5（实测结论，勿改）**：`hash:` 不能配 `ketama`（ketama 是 `distribution:` 的取值，配错 proxy 直接拒绝启动）；也不建议 `fnv1a_64`——twemproxy 源码（`nc_fnv.c` 的 `hash_fnv1a_64`）误用 `uint32_t` 截断了 64 位 FNV 初始值与素数，哈希严重劣化。实测 1000 key：`fnv1a_64` 分布 **499/301/200**（节点间倾斜最大近 30 个百分点，且随 key 前缀漂移），`md5` 分布 **320/345/335**（±2% 内，符合等权预期）。
