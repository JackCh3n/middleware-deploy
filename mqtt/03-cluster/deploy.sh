#!/usr/bin/env bash
# =============================================================================
# EMQX 3 节点集群一键部署脚本（单机多容器演示形态）
#
# 功能：
#   1. docker compose up -d 拉起 emqx1/emqx2/emqx3 三个容器
#   2. 循环等待三个节点的 emqx ctl status 全部正常（单节点最多 120 秒）
#   3. 等待三个节点自动组建集群并打印集群状态
#   4. 打印三个节点的 Dashboard 地址与默认账号
#
# 用法：bash deploy.sh
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
WAIT_TIMEOUT=120          # 单个节点等待启动的最长时间（秒）
CLUSTER_TIMEOUT=60        # 等待三个节点完成组网的最长时间（秒）
# -----------------------------------------------------------------------------

cd "$(dirname "$0")"

echo "[INFO] 开始部署 EMQX 3 节点集群（单机多容器演示形态）..."

# 检查 Docker Compose V2 是否可用
if ! docker compose version >/dev/null 2>&1; then
  echo "[ERROR] 未检测到 Docker Compose V2（docker compose 子命令），请先安装 Docker 及 compose 插件"
  exit 1
fi

# 判断某个容器内节点是否就绪：以 emqx ctl status 退出码为准（与官方镜像 healthcheck 一致），
# 同时兼容输出文本 is started / is running 两种 5.x 小版本措辞
node_ready() {
  local node="$1" out rc
  rc=0
  out="$(docker exec "${node}" emqx ctl status 2>&1)" || rc=$?
  if [ "${rc}" -eq 0 ] || echo "${out}" | grep -Eq 'is (started|running)'; then
    return 0
  fi
  return 1
}

# ------------------------------ 拉起容器 -------------------------------------
echo "[INFO] 启动 emqx1 / emqx2 / emqx3 三个容器..."
docker compose up -d

# ------------------------------ 逐节点等待就绪 -------------------------------
for NODE in emqx1 emqx2 emqx3; do
  echo "[INFO] 等待节点 ${NODE} 启动（最多 ${WAIT_TIMEOUT} 秒）..."
  SECONDS=0
  until node_ready "${NODE}"; do
    if [ "${SECONDS}" -ge "${WAIT_TIMEOUT}" ]; then
      echo "[ERROR] 节点 ${NODE} 在 ${WAIT_TIMEOUT} 秒内未能启动，当前状态："
      docker exec "${NODE}" emqx ctl status 2>&1 || true
      echo "       请排查日志：docker logs --tail 100 ${NODE}"
      exit 1
    fi
    sleep 2
  done
  echo "[INFO] 节点 ${NODE} 已就绪"
done

# ------------------------------ 等待集群组建 ---------------------------------
echo "[INFO] 等待三个节点自动组建集群（最多 ${CLUSTER_TIMEOUT} 秒）..."
SECONDS=0
while true; do
  CLUSTER_OUT="$(docker exec emqx1 emqx ctl cluster status 2>&1 || true)"
  # 集群状态输出中统计出现的节点名个数（3 个即组网完成）
  RUNNING_COUNT="$(echo "${CLUSTER_OUT}" | grep -oE "emqx[0-9]+@emqx[0-9]+" | sort -u | wc -l || true)"
  if [ "${RUNNING_COUNT}" -ge 3 ]; then
    echo "[INFO] 集群组建完成（发现 ${RUNNING_COUNT} 个节点）"
    break
  fi
  if [ "${SECONDS}" -ge "${CLUSTER_TIMEOUT}" ]; then
    echo "[ERROR] ${CLUSTER_TIMEOUT} 秒内集群未能组建完成，当前集群状态："
    echo "${CLUSTER_OUT}"
    echo "       请排查日志：docker logs --tail 100 emqx1 / emqx2 / emqx3"
    exit 1
  fi
  sleep 2
done

# ------------------------------ 部署结果汇总 ---------------------------------
echo "[INFO] 集群状态（emqx1 视角，三个节点应全部为 running_nodes）："
docker exec emqx1 emqx ctl cluster status

echo "=============================================================="
echo "[INFO] EMQX 3 节点集群部署完成！"
echo "[INFO] Dashboard 控制台地址（三个节点任选其一登录，数据实时同步）："
echo "        emqx1: http://127.0.0.1:18083"
echo "        emqx2: http://127.0.0.1:18084"
echo "        emqx3: http://127.0.0.1:18085"
echo "[INFO] 默认账号：admin / ChangeMe_123（即 compose 中 EMQX_DASHBOARD__DEFAULT_PASSWORD 的值，请自行修改）"
echo "[INFO] 客户端接入端口：emqx1=1883，emqx2=1884，emqx3=1885"
echo "[INFO] 下一步：执行 bash verify.sh 验证集群状态与跨节点消息路由"
echo "=============================================================="
