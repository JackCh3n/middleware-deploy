# =============================================================================
# MySQL 裸机二进制一主二从 GTID 集群配置模板（默认 8.4 LTS，兼容 5.7.44）
# 由 install-mysql-node.sh 替换占位符生成：
#   CentOS/RHEL/Kylin：/etc/my.cnf
#   Ubuntu：/etc/mysql/mysql.conf.d/zz-middleware-cluster.cnf
# MYSQL_VERSION=5.7.44 时安装脚本自动改写：binlog_expire_logs_seconds -> expire_logs_days = 7，
# replica_parallel_workers -> slave_parallel_workers = 4 + slave_parallel_type = LOGICAL_CLOCK
#
# 角色约定：节点列表第 1 个节点（mysql1）为 master（read_only=OFF），
#           第 2、3 个节点（mysql2/mysql3）为 slave（read_only=ON）；
#           server-id 按节点顺序依次为 1/2/3，全集群唯一。
# =============================================================================

[mysqld]
# ------------------------------ 基础配置 ------------------------------
port                            = __PORT__
bind-address                    = 0.0.0.0
datadir                         = __DATADIR__
socket                          = __SOCKET__
user                            = __MYSQL_USER__
pid-file                        = __PID_FILE__
log-error                       = __LOG_ERROR__
server-id                       = __SERVER_ID__

# ------------------------------ 字符集 ------------------------------
character-set-server            = utf8mb4
collation-server                = utf8mb4_general_ci

# ------------------------------ 复制与 GTID ------------------------------
log_bin                         = binlog
binlog_format                   = ROW
binlog_row_image                = FULL
binlog_expire_logs_seconds      = 604800     # 5.7 改写为 expire_logs_days = 7
sync_binlog                     = 1
innodb_flush_log_at_trx_commit  = 1
gtid_mode                       = ON
enforce_gtid_consistency        = ON
relay_log                       = relay-bin
relay_log_recovery              = ON
replica_parallel_workers        = 4          # 5.7 改写为 slave_parallel_workers=4 + slave_parallel_type=LOGICAL_CLOCK
# 从库只读（master=OFF，slave=ON）；复制线程在只读豁免清单内，可正常回放
read_only                       = __READ_ONLY__

# ------------------------------ 连接与内存 ------------------------------
max_connections                 = 2000
wait_timeout                    = 28800
interactive_timeout             = 28800
max_allowed_packet              = 64M
sort_buffer_size                = 2M
join_buffer_size                = 2M
read_rnd_buffer_size            = 2M
table_open_cache                = 4096
tmp_table_size                  = 256M
max_heap_table_size             = 256M
thread_cache_size               = 64
innodb_buffer_pool_size         = __BUFFER_POOL__
innodb_buffer_pool_instances    = 2
innodb_log_file_size            = 512M
innodb_log_buffer_size          = 32M
innodb_lock_wait_timeout        = 30
innodb_io_capacity              = 1000

# ------------------------------ 慢查询日志 ------------------------------
slow_query_log                  = 1
long_query_time                 = 2
log_timestamps                  = SYSTEM

[client]
default-character-set           = utf8mb4