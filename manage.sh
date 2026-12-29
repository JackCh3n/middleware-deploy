#!/usr/bin/env bash
# =============================================================================
# 中间件部署方案库 —— 根目录统一运维入口
#
# 作用：把十一个中间件各自的 manage.sh 统一到一个入口，任意目录一条命令操作：
#   ./manage.sh redis   cluster deploy        # 等价于 cd redis && ./manage.sh cluster deploy
#   ./manage.sh mysql     ms switchover -y    # 一键主从无损切换
#   ./manage.sh oracle    dg failover         # DG 故障接管
#   ./manage.sh kafka     cluster deploy      # 一键 Kafka 3 节点 KRaft 集群（Docker）
#   ./manage.sh kafka     cluster-binary verify # Kafka 裸机二进制 3 节点集群验证
#   ./manage.sh etcd      cluster-binary verify # etcd 裸机二进制 3 节点集群验证
#   ./manage.sh redis     cluster-binary verify # Redis 裸机二进制 3 节点集群验证
#   ./manage.sh mysql     cluster-binary verify # MySQL 裸机二进制一主二从集群验证
#   ./manage.sh minio     cluster-binary verify # MinIO 裸机二进制 4 节点集群验证
#   ./manage.sh mqtt      cluster-binary verify # EMQX 裸机二进制 3 节点集群验证
#   ./manage.sh memcached cluster-binary verify # Memcached 裸机二进制 3 节点分片验证
#   ./manage.sh elasticsearch cluster-binary verify # ES 裸机二进制 3 节点集群验证
#   ./manage.sh es        docker deploy       # es 为 elasticsearch 别名，启动 ES Docker 单机
#   ./manage.sh kibana    single deploy       # 启动 Kibana 裸机单机（需 ES 9.6.0 可达）
#   ./manage.sh kibana    docker deploy       # 启动 Kibana Docker（依赖 ES 单机 Docker 的 es-net）
#   ./manage.sh help                          # 打印全局用法矩阵
#
# 形态与动作由各中间件自己的 manage.sh 定义与校验，本脚本只做转发。
# =============================================================================
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 支持的中间件清单（同时也是子目录名）
MIDDLEWARES=(redis nginx mqtt mysql oracle memcached etcd minio kafka elasticsearch kibana)

usage() {
  cat <<'EOF'
==============================================================
 中间件部署方案库 · 统一运维入口
 用法：./manage.sh <中间件> <形态> <动作> [参数...] [-y]
       ./manage.sh help            打印本帮助
       ./manage.sh <中间件> help   查看该中间件的详细用法矩阵
--------------------------------------------------------------
 中间件   可用形态                                   典型一键场景
 redis    standalone|docker|sentinel|cluster        cluster deploy            一键 3主3从
          |cluster-binary                            sentinel failover         哨兵手动切换
                                                     cluster upgrade <版本>    集群滚动升级(先从后主)
                                                     cluster-binary deploy     裸机二进制 3节点×2实例(每台执行一次)
 nginx    single|docker|ha                           ha deploy master|backup   双机高可用部署
                                                     ha switch to-backup       VIP 主动切换
                                                     single upgrade <版本>     源码热升级(不中断)
 mqtt     single|docker|cluster|cluster-binary       cluster deploy            一键 3 节点集群
                                                     cluster node-leave/join   节点摘除/回归
                                                     cluster upgrade <版本>    滚动升级(种子最后)
                                                     cluster-binary deploy     裸机二进制 3节点(每台执行一次)
 mysql    single|docker|ms|cluster-binary            ms deploy                 一键主从部署+验证
                                                     ms switchover [从库]      计划内无损切换
                                                     ms failover [从库]        主库宕机故障提升
                                                     cluster-binary deploy     裸机二进制一主二从(每台执行一次)
 oracle   docker|standalone|dg                       dg switchover [目标]      DG 计划内切换
                                                     dg failover [目标]        DG 故障接管
 memcached single|docker|cluster|cluster-binary      cluster deploy            一键分片集群
                                                     cluster drain/undrain     节点摘除/回归
                                                     cluster upgrade <tag>     滚动升级
                                                     cluster-binary deploy     裸机二进制 3节点分片(每台执行一次)
 etcd     single|docker|cluster|cluster-binary      cluster deploy            一键 Docker 3 节点 Raft 集群
                                                     cluster-binary deploy     裸机二进制 3 节点(每台执行一次)
                                                     cluster-binary verify     二进制集群健康/成员/跨节点读写
                                                     upgrade <版本>            滚动升级
 minio    single|docker|cluster|cluster-binary       cluster deploy            一键 4 节点分布式集群
                                                     cluster verify            4 节点 online/对象读写
                                                     cluster-binary deploy     裸机二进制 4节点(每台执行一次)
                                                     upgrade <版本/tag>        升级镜像 tag
 kafka    single|docker|cluster|cluster-binary      cluster deploy            一键 Docker 3 节点 KRaft 集群
                                                     cluster-binary deploy     裸机二进制 3 节点(每台执行一次)
                                                     cluster-binary verify     二进制集群 3 broker/ISR/跨节点读写
                                                     upgrade <版本>            滚动升级(需本地镜像/裸机步骤)
 elasticsearch                                     deploy/status/verify      单机与 3 节点集群
 (别名 es) single|docker|cluster|cluster-binary     cluster node-stop/start   故障演练启停单节点
                                                     cluster-binary deploy     裸机二进制 3节点(每台执行一次)
                                                     upgrade <版本>            逐节点滚动升级(需本地镜像)
 kibana   single|docker                              single deploy             裸机单机(需 ES 9.6.0 可达, root)
                                                     single verify             systemd/API available/ES 连通校验
                                                     docker deploy             依赖 ES 单机 Docker(es-net)
                                                     docker verify             容器/API/ES 连通校验
--------------------------------------------------------------
 说明：
   1. -y 放在参数任意位置可跳过破坏性动作（切换/升级/清缓存等）的 yes 确认；
   2. 具体动作以各中间件 manage.sh 为准：./manage.sh <中间件> help；
   3. 裸机安装类动作需要 root（脚本内部会自检）。
==============================================================
EOF
}

# 无参数或 help：打印全局矩阵
if [[ $# -eq 0 || "${1:-}" == "help" || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

MW="${1}"
shift

# 兼容别名：es -> elasticsearch
if [[ "${MW}" == "es" ]]; then
  MW="elasticsearch"
fi

# 校验中间件名
VALID=0
for m in "${MIDDLEWARES[@]}"; do
  [[ "${MW}" == "${m}" ]] && VALID=1 && break
done
if [[ ${VALID} -ne 1 ]]; then
  echo "[ERROR] 未知中间件：${MW}（可选：${MIDDLEWARES[*]}）"
  exit 1
fi

SUB="${BASE_DIR}/${MW}/manage.sh"
if [[ ! -f "${SUB}" ]]; then
  echo "[ERROR] 未找到 ${MW}/manage.sh，请检查目录完整性"
  exit 1
fi

echo "[INFO] ==> 转发到 ${MW}/manage.sh $*"
exec bash "${SUB}" "$@"
