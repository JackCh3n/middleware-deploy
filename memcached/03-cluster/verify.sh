#!/usr/bin/env bash
# ============================================================
# 脚本名称: verify.sh
# 功能说明: 验证 twemproxy + 3 节点 memcached「集群」（代理侧 ketama 分片）
#           1. 等待 mc1/mc2/mc3/twemproxy1/twemproxy2 容器全部就绪
#           2. 通过 twemproxy(127.0.0.1:22121) 循环写入 key k1..k20
#           3. 查询 mc1/mc2/mc3 的 curr_items/total_items，观察分片分布
#           4. 通过 proxy 读取其中一个 key 验证命中
# 前置条件: 已在本目录执行 docker compose up -d --build
# 使用方式: bash verify.sh
# ============================================================
set -euo pipefail

# 任何命令失败时打印出错行号并以退出码 1 中止
trap 'echo "[ERROR] 脚本在第 ${LINENO} 行执行失败，已中止" >&2; exit 1' ERR

PROXY_HOST="127.0.0.1"   # twemproxy1 宿主侧地址
PROXY_PORT="22121"       # twemproxy1 宿主侧端口
KEY_COUNT=20             # 测试写入的 key 数量
# key 加时间戳标签: memcached 同名 set 是覆盖写（curr_items 不变），
# 固定 key 会导致重复执行时"增量校验"恒为 0，必须保证每次运行的 key 唯一
RUN_TAG="$(date +%s)"

# ---------- 0. 前置检查 ----------
if ! command -v docker >/dev/null 2>&1; then
  echo "[ERROR] 未找到 docker 命令，请先安装 Docker"
  exit 1
fi
if ! command -v nc >/dev/null 2>&1; then
  echo "[ERROR] 未找到 nc 命令（CentOS: yum install -y nmap-ncat; Ubuntu: apt install -y netcat-openbsd）"
  exit 1
fi

# ---------- 1. 等待容器就绪 ----------
echo "[INFO] 等待 mc1/mc2/mc3/twemproxy1/twemproxy2 容器就绪（首次构建 nutcracker 可能需要几分钟）..."
ready=0
for i in $(seq 1 90); do
  ready=1
  for c in mc1 mc2 mc3 twemproxy1 twemproxy2; do
    if ! docker ps --format '{{.Names}}' | grep -qx "${c}"; then
      ready=0
      break
    fi
  done
  if [ "${ready}" -eq 1 ]; then
    break
  fi
  sleep 3
done
if [ "${ready}" -ne 1 ]; then
  echo "[ERROR] 等待超时，仍有容器未运行。请先执行: docker compose up -d --build，并排查: docker compose ps -a"
  exit 1
fi
echo "[INFO] 5 个容器均已运行"

# nutcracker 配置了 preconnect: true，稍等片刻让代理完成后端预连接，避免首写失败
echo "[INFO] 等待 5 秒让 twemproxy 完成后端预连接 ..."
sleep 5

# ---------- 2. 通过 proxy 循环写入 k1..k20 ----------
# 循环生成 set 命令后经同一条 TCP 连接流水线发送，减少连接开销
# （set 格式: set <key> <flags> <exptime> <bytes>，value 为 5 字节）
echo "[INFO] 通过 ${PROXY_HOST}:${PROXY_PORT} 循环写入 k${RUN_TAG}_1 .. k${RUN_TAG}_${KEY_COUNT} ..."

# 先记录各节点 curr_items 基线: 集群可能已有其他数据（不必为空库），
# 校验以"本次写入的增量"为准，而非 curr_items 绝对值
get_curr_items() { # $1=容器名（输出剔除 \r 后的 curr_items 数值）
  docker exec "$1" sh -c "echo stats | nc 127.0.0.1 11211 | tr -d '\r' | grep -E '^STAT curr_items' | awk '{print \$3}'"
}
for c in mc1 mc2 mc3; do
  n=$(get_curr_items "${c}"); n="${n:-0}"
  eval "base_${c}=${n}"
done

stored_count=$(
  for i in $(seq 1 "${KEY_COUNT}"); do
    printf "set k%s_%d 0 0 5\r\nvalue\r\n" "${RUN_TAG}" "${i}"
  done | timeout 5 nc "${PROXY_HOST}" "${PROXY_PORT}" | tr -d '\r' | grep -c '^STORED$' || true
)
if [ "${stored_count}" -ne "${KEY_COUNT}" ]; then
  echo "[ERROR] 仅 ${stored_count}/${KEY_COUNT} 个 key 写入成功，请排查: docker compose logs twemproxy1 twemproxy2"
  exit 1
fi
echo "[INFO] ${KEY_COUNT} 个 key 全部写入成功（均返回 STORED）"

# ---------- 3. 查看三节点 key 分布（ketama 分片结果，与基线比较取增量） ----------
# curr_items = 当前驻留 key 数；total_items = 历史累计写入条数
echo "[INFO] 三个后端节点的 key 分布（本测试净增/基线）:"
sum_delta=0
for c in mc1 mc2 mc3; do
  echo "------ ${c} ------"
  docker exec "${c}" sh -c "echo stats | nc 127.0.0.1 11211 | grep -E 'total_items|curr_items'"
  # 注意: memcached 文本协议行尾为 \r\n，先剔除 \r 再取数值，
  #       否则 $((...)) 求和会报 invalid arithmetic operator
  eval "base=\${base_${c}}"
  n=$(get_curr_items "${c}"); n="${n:-0}"
  delta=$((n - base))
  echo "STAT delta_items ${delta} (写入前基线 ${base} -> 当前 ${n})"
  sum_delta=$((sum_delta + delta))
done
if [ "${sum_delta}" -ne "${KEY_COUNT}" ]; then
  echo "[ERROR] 三节点 curr_items 增量之和为 ${sum_delta}，应为 ${KEY_COUNT}，分片数据不完整，请排查 proxy 日志"
  exit 1
fi
echo "[INFO] 三节点 curr_items 增量之和 = ${sum_delta}，与写入数量一致（样本仅 20 个 key，各节点数字不均甚至个别为 0 属正常，ketama 只保证大样本下均衡）"

# ---------- 4. 通过 proxy 读取其中一个 key 验证命中 ----------
TEST_KEY="k${RUN_TAG}_1"
echo "[INFO] 通过 proxy 读取 ${TEST_KEY} 验证命中 ..."
get_result=$(printf "get %s\r\n" "${TEST_KEY}" | timeout 5 nc "${PROXY_HOST}" "${PROXY_PORT}" | tr -d '\r' || true)
if printf '%s\n' "${get_result}" | grep -q "^VALUE ${TEST_KEY} "; then
  echo "[INFO] ${TEST_KEY} 命中，proxy 返回内容:"
  printf '%s\n' "${get_result}"
else
  echo "[ERROR] 通过 proxy 读取 ${TEST_KEY} 未命中，响应: ${get_result}"
  exit 1
fi

# ---------- 5. 结论 ----------
echo "[INFO] ==================== 验证结论 ===================="
echo "[INFO] 1. ${KEY_COUNT} 个 key 经 twemproxy 按 ketama 一致性哈希分散到 mc1/mc2/mc3（分布见上方 curr_items）"
echo "[INFO] 2. 通过 proxy 写入（set）与读取（get）均正常，代理侧分片集群工作正常"
echo "[INFO] 3. 可选: 将 nc 目标换成 127.0.0.1:22122 可同样验证 twemproxy2（两台 proxy 共享同一 hash 环与数据视图）"
echo "[INFO] ===================================================="
