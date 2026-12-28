# =============================================================================
# Redis Cluster 单实例配置模板（由 install-redis-node.sh 替换占位符）
# 每台机器部署 2 个实例（默认 7000 / 7001，总线端口 17000 / 17001），
# 3 台机器共 6 个节点，组成 3 主 3 从集群。
# =============================================================================

# ---------- 网络 ----------
bind 0.0.0.0
protected-mode yes
port __PORT__
tcp-backlog 511
timeout 0
tcp-keepalive 300

# ---------- 进程与日志 ----------
daemonize no
supervised no
loglevel notice
logfile __LOG_FILE__
databases 16

# ---------- 持久化 ----------
save 3600 1 300 100 60 10000
stop-writes-on-bgsave-error yes
rdbcompression yes
rdbchecksum yes
dbfilename dump.rdb
dir __DATA_DIR__

# ---------- 安全 ----------
requirepass __REDIS_PASS__
masterauth __REDIS_PASS__

# ---------- 客户端与内存 ----------
maxclients 10000
maxmemory __MAXMEMORY__
maxmemory-policy allkeys-lru

# ---------- AOF ----------
appendonly yes
appendfilename "appendonly.aof"
appendfsync everysec
no-appendfsync-on-rewrite no
aof-use-rdb-preamble yes

# ---------- Cluster ----------
cluster-enabled yes
cluster-config-file nodes.conf
cluster-node-timeout 5000
cluster-announce-ip __NODE_IP__
cluster-announce-port __PORT__
cluster-announce-bus-port __BUS_PORT__