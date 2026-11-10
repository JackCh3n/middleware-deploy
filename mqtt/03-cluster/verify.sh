#!/usr/bin/env bash
# =============================================================================
# EMQX 3 节点集群验证脚本
#
# 验证内容：
#   1. 集群状态（emqx1 视角，三个节点应全部出现在 running_nodes 中）
#   2. 节点统计（emqx2 的连接/主题/订阅等核心指标）
#   3. 跨节点消息路由：向 emqx1（宿主机 1883 端口）发布主题 t/cluster/test，
#      同时从 emqx3（宿主机 1885 端口）订阅，能收到消息即说明集群路由正常。
#      本机装有 mosquitto 客户端时会自动完成该验证，否则打印手动验证步骤。
#
# 用法：bash verify.sh
# =============================================================================
set -euo pipefail

# ------------------------------ 可修改参数 -----------------------------------
TEST_TOPIC="t/cluster/test"   # 跨节点验证使用的主题
TEST_QOS=1                    # 验证使用的 QoS 等级
# -----------------------------------------------------------------------------

echo "[INFO] ===== 1. 集群状态（emqx1 视角） ====="
docker exec emqx1 emqx ctl cluster status

echo ""
echo "[INFO] ===== 2. 节点统计（emqx2，前 10 行） ====="
STATS="$(docker exec emqx2 emqx ctl broker stats 2>&1 || true)"
echo "${STATS}" | head -n 10

echo ""
echo "[INFO] ===== 3. 跨节点消息路由验证 ====="
echo "原理：向 emqx1（宿主机 1883 端口）发布主题 ${TEST_TOPIC}，"
echo "      同时从 emqx3（宿主机 1885 端口）订阅同一主题，"
echo "      订阅端能收到消息，即说明集群内跨节点消息路由正常。"
echo "手动验证步骤（需要两个终端，可使用 mosquitto 或 MQTTX 客户端）："
echo "  终端 1（订阅，连接 emqx3 -> 宿主机 1885 端口）："
echo "    mosquitto_sub -h 127.0.0.1 -p 1885 -t '${TEST_TOPIC}' -v -q ${TEST_QOS}"
echo "  终端 2（发布，连接 emqx1 -> 宿主机 1883 端口）："
echo "    mosquitto_pub -h 127.0.0.1 -p 1883 -t '${TEST_TOPIC}' -m 'hello-cluster' -q ${TEST_QOS}"
echo "  终端 1 输出 ${TEST_TOPIC} hello-cluster 即验证通过。"
echo "  使用 MQTTX 图形客户端时同理：建立两个连接分别连 127.0.0.1:1883 与 127.0.0.1:1885，"
echo "  一个订阅主题、一个发布消息即可。"
echo ""

# 本机装有 mosquitto 客户端时，自动完成跨节点路由验证
if command -v mosquitto_sub >/dev/null 2>&1 && command -v mosquitto_pub >/dev/null 2>&1; then
  echo "[INFO] 检测到 mosquitto 客户端，开始自动化跨节点路由验证..."
  MSG="cluster-ok-$(date +%s)"
  OUT_FILE="$(mktemp)"
  trap 'rm -f "${OUT_FILE}"' EXIT

  # 后台订阅 emqx3（宿主机 1885 端口），收到 1 条消息或 10 秒超时后退出
  timeout 10 mosquitto_sub -h 127.0.0.1 -p 1885 -t "${TEST_TOPIC}" -q "${TEST_QOS}" -C 1 \
    >"${OUT_FILE}" 2>/dev/null &
  SUB_PID=$!
  sleep 2

  # 向 emqx1（宿主机 1883 端口）发布
  mosquitto_pub -h 127.0.0.1 -p 1883 -t "${TEST_TOPIC}" -m "${MSG}" -q "${TEST_QOS}"

  # 等待订阅进程退出（超时被 kill 时退出码非 0，属正常，不作为失败依据）
  wait "${SUB_PID}" || true

  if grep -q "${MSG}" "${OUT_FILE}"; then
    echo "[INFO] 自动化验证通过：消息从 emqx1 发布、在 emqx3 订阅端成功收到，集群路由正常"
  else
    echo "[ERROR] 未能从 emqx3 收到 emqx1 发布的消息，集群路由异常"
    echo "       请检查集群状态：docker exec emqx1 emqx ctl cluster status"
    exit 1
  fi
else
  echo "[WARN] 本机未安装 mosquitto 客户端（Ubuntu: apt install -y mosquitto-clients；CentOS: yum install -y mosquitto）"
  echo "       已跳过自动化验证，请按上方步骤手动验证"
fi
