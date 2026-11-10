# Memcached 方案测试报告（10.24.36.108）

> 测试时间: 2026-10-30
> 测试人: 自动化测试（ZCode）
> 结论: **02-docker 与 03-cluster 两个 Docker 形态全部测试通过**；测试过程中发现并修复 4 个问题（详见第四节）。

## 1. 测试环境

| 项目 | 值 |
|---|---|
| 测试机 | 10.24.36.108（主机名 orange-xq） |
| 操作系统 | Debian GNU/Linux 12 (bookworm)，x86_64 |
| 内存 / 磁盘 | 7.7Gi 内存；数据盘 /vol1 剩余 86G（Docker data-root=/vol1/docker） |
| Docker | 28.5.2 + Compose v2.40.3（镜像源: docker.fnnas.com / registry.hub.docker.com） |
| 账号 | gm（docker 命令经 sudo 执行） |
| 方案代码 | ~/memcached（与仓库 memcached/ 目录一致，测试后已同步修复） |

## 2. 测试用例与结果

### 2.1 02-docker（Docker 单机，memcached:1.6-alpine）

| # | 用例 | 命令 | 结果 |
|---|---|---|---|
| 1 | 一键部署 + healthcheck | `./manage.sh docker deploy` | ✅ 容器 healthy，version 1.6.45，limit_maxbytes=1G（-m 1024 生效） |
| 2 | 状态查看 | `./manage.sh docker status` | ✅ compose ps + 核心 stats 正常 |
| 3 | 读写断言 | `./manage.sh docker verify` | ✅ set→STORED，get→VALUE，清理测试 key |
| 4 | 文本协议手工验证 | set/get/delete/version/stats | ✅ STORED / VALUE world / DELETED / VERSION 1.6.45；max_connections=8192（-c 生效） |
| 5 | UDP 禁用（安全红线） | 容器内 netstat | ✅ 仅 TCP 11211 监听，无 UDP（-U 0 生效） |
| 6 | 重启数据清空 | 写 k1 → `docker restart` → get k1 | ✅ 重启后 get miss、curr_items=0（纯内存预期行为） |
| 7 | 清空缓存 | `./manage.sh docker flush -y` | ✅ flush_all 返回 OK，curr_items 归零（修复 CRLF bug 后） |
| 8 | 版本升级 | `./manage.sh docker upgrade 1.6.38-alpine -y` | ✅ 换 tag→拉镜像→重建→healthy，version 1.6.38 |
| 9 | 升级回滚 | cp .bak compose → `up -d` | ✅ 回到 memcached:1.6-alpine（1.6.45） |

### 2.2 03-cluster（twemproxy ×2 + mc ×3，代理侧 ketama 分片）

| # | 用例 | 命令 | 结果 |
|---|---|---|---|
| 1 | 一键构建部署（5 容器） | `./manage.sh cluster deploy` | ✅ mc1/mc2/mc3 + twemproxy1/2 全部运行且 healthy（首次构建现场编译 nutcracker 约 2~3 分钟） |
| 2 | 分片验证 | `bash 03-cluster/verify.sh` | ✅ 20 key 全 STORED，三节点增量 9/5/6=20，经 proxy 读取命中 |
| 3 | 大样本分片均衡 | 经 proxy 写 1000 key | ✅ 分布 320/345/335（±2%，修复 hash 配置后；修复前为 499/301/200 严重倾斜，见 4.2） |
| 4 | 双 proxy 数据视图一致 | proxy1 写 → proxy2 读 | ✅ `get big42` 经 22122 命中 |
| 5 | 集群状态 | `./manage.sh cluster status` | ✅ 三节点 stats + 双 proxy 状态 + twemproxy1 自身 JSON stats（修复 stats 端口后） |
| 6 | 集群详细 stats | `./manage.sh cluster stats` | ✅ proxy 完整 JSON + 三节点分布对比（curr_items 求和） |
| 7 | 节点摘除 | `./manage.sh cluster drain mc2 -y` | ✅ mc2 从 ketama 环排除：摘除后写 60 key → mc1+29/mc3+31，mc2 增量 0 |
| 8 | 节点回归 | `./manage.sh cluster undrain mc2` | ✅ mc2 重新入环并接流（写 30 key → mc2+10） |
| 9 | 清空集群 | `./manage.sh cluster flush -y` | ✅ 逐节点 flush_all 返回 OK，三节点 curr_items 归零 |
| 10 | 滚动升级 | `./manage.sh cluster upgrade 1.6.38-alpine -y` | ✅ mc3→mc2→mc1 逐节点恢复 → 双 proxy `--no-cache` 重建 → 收尾 verify.sh 通过 |
| 11 | 升级回滚 | cp .bak compose → `up -d` | ✅ 回到 memcached:1.6-alpine（1.6.45），5 容器全部 healthy |

### 2.3 未测项

- `01-standalone`（裸机 systemd）: 本次按要求仅在 Docker 环境测试，未覆盖。
- memcached `stats items`、LRU 淘汰（evictions）行为、并发压测：属性能/容量专项，未在本次范围。

## 3. 测试机环境要点（复现须知）

1. `gm` 用户不在 docker 组，所有 docker/compose 命令需 `sudo`；`manage.sh` 整体用 `sudo bash ./manage.sh ...` 执行即可。
2. **03-cluster 与 02-docker 不可同时运行**：两者都映射宿主 11211（03-cluster README 已有说明）。先 `./manage.sh docker stop` 再启动集群。
3. 拉取 `ubuntu:22.04` 基础镜像时个别镜像源报 401，`docker pull ubuntu:22.04` 手动预拉后重新执行 `cluster deploy` 即可。
4. twemproxy 构建需联网 `git clone github.com`（108 可达）；内网环境需提前 `docker save/load`。

## 4. 测试发现的问题与修复（均已同步到仓库）

### 4.1 manage.sh: 文本协议 `\r` 污染数值解析（flush/stats 求和报错）

- **现象**: `docker flush` 在 flush_all 成功后报 `0: syntax error: invalid arithmetic operator`；cluster stats 求和同样受影响。
- **根因**: memcached 文本协议响应行尾为 `\r\n`，`awk '{print $3}'` 取出的 curr_items 尾部带 `\r`，进入 `$((...))` 算术运算报错；字符串比较 `= "0"` 也永远不成立。
- **修复**: `mc_curr_items`/`node_stat`/`verify_flush_zero_host`/`verify.sh` 统一在解析前 `tr -d '\r'`。

### 4.2 nutcracker.yml: `hash: ketama` 非法 + `fnv1a_64` 劣化（严重）

- **现象一**: twemproxy 循环重启，日志报 `conf: directive "hash" is not a valid hash`——`ketama` 是 `distribution:` 的取值，不能配到 `hash:`，原配置 proxy 根本起不来。
- **现象二（深挖）**: 改为 `fnv1a_64` 后集群能跑，但 1000 key 实测分布 **mc1=499 / mc2=301 / mc3=200**，严重倾斜且随 key 前缀漂移。
- **根因**: twemproxy 源码 `nc_fnv.c` 的 `hash_fnv1a_64` 误用 `uint32_t` 存放 64 位 FNV 初始值/素数（`0xcbf29ce484222325`→`0x84222325`、`0x100000001b3`→`0x1b3`=435），哈希退化为劣质 32 位运算。用 Python 精确复现 twemproxy 哈希环算法，模拟结果 **499/301/200 与实测完全一致**；同法模拟 `md5` 得 327/334/339（均匀）。
- **修复**: `hash: md5`（ketama 经典搭配），实测 1000 key 分布 **320/345/335**。结论已写入 `nutcracker.yml` 注释与 `03-cluster/README.md` 生产要点。

### 4.3 twemproxy 自身 stats 访问路径错误（manage.sh + compose）

- **现象**: `cluster status/stats` 中经数据端口 `nc 127.0.0.1 22121` 发 `stats` 无任何输出。
- **根因**: twemproxy 自身统计是 **JSON**、监听在独立 stats 端口（容器内 22222，**连接即返回**），数据端口 22121/22122 不响应 `stats` 命令；且原 compose 根本没映射 stats 端口。
- **修复**: compose 为两个 proxy 增加映射（twemproxy1 宿主 `22222`；twemproxy2 经 `-s 22223` 用宿主 `22223`）；`proxy_stats()` 改为连接 stats 端口取 JSON 并按逗号拆行展示。

### 4.4 verify.sh: 同名 key 覆盖写 + 空库假设

- **现象**: 集群非空库时断言 `curr_items 之和 == 20` 误报；同 key 重复执行时（set 覆盖写）增量恒为 0。
- **修复**: 写入前记录各节点 curr_items 基线，断言**增量之和**等于写入数；key 加时间戳标签（`k<时间戳>_N`）保证每次运行唯一。

## 5. 遗留事项与建议

1. `01-standalone` 裸机形态待后续找一台可装 systemd 服务的机器测试。
2. 仓库尚未配置 git 远端，按运维规范「本地 3 次提交推送 1 次」需先配置 remote。
3. twemproxy 已多年未活跃维护（0.5.0），生产大规模使用前建议评估 mcrouter 或客户端一致性哈希替代路线（方案 README 已有选型对比）。
4. 建议后续对 03-cluster 做一次 10 万 key 级分片均衡与 evictions 压测（108 单机 8G 内存可支撑）。

## 6. 最终状态（108 测试机）

- 03-cluster 保持运行：mc1/mc2/mc3（memcached 1.6.45）+ twemproxy1/twemproxy2 全部 healthy。
- 02-docker 容器已停止（与集群争用宿主 11211），`./manage.sh docker start` 可随时拉起。
- 数据已清空（flush 测试收尾），可直接复用该环境做后续测试。
