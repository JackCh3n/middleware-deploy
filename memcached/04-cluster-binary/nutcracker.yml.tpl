# =============================================================================
# twemproxy(nutcracker) 代理配置模板（由 install-memcached-node.sh 替换占位符）
# 生成位置：/etc/nutcracker/nutcracker.yml（三台节点内容一致，共享同一 ketama 环）
# =============================================================================
mc_cluster:
  listen: 0.0.0.0:__PROXY_PORT__

  # hash 使用 md5，distribution 使用 ketama 一致性哈希（避免 fnv1a_64 实现缺陷）
  hash: md5
  distribution: ketama

  timeout: 500
  backlog: 512
  preconnect: true
  redis: false

  # 后端故障自动剔除与重试
  auto_eject_hosts: true
  server_retry_timeout: 2000
  server_failure_limit: 3

  # 三台节点的 memcached 后端（格式 ip:port:weight，三台等权）
  servers:
__BACKEND_SERVERS__