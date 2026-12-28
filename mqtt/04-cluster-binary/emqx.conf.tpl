# =============================================================================
# EMQX 5.8.9 裸机三节点集群配置模板（由 install-emqx-node.sh 替换占位符生成）
# 生成位置：/etc/emqx/emqx.conf（0640 root:emqx）
#
# 说明：
#   - 三台节点使用静态发现（discovery_strategy = static），seeds 为三节点
#     name@IP 列表，三台完全一致；
#   - node.cookie 三台必须一致且为强随机值（默认占位值生产必须修改）；
#   - Dashboard 默认账号仅首次初始化数据目录时生效，安装脚本启动后还会通过
#     emqx ctl admins passwd 同步密码；
#   - 默认未配置客户端认证器/ACL/TLS，仅适用于隔离内网演练；生产必须开启认证、
#     ACL、TLS 并限制端口来源。
# =============================================================================

node {
  name = "__NODE_NAME__"
  cookie = "__NODE_COOKIE__"
  data_dir = "/var/lib/emqx"
}

cluster {
  name = "__CLUSTER_NAME__"
  discovery_strategy = static
  static {
    seeds = __SEEDS__
  }
}

dashboard {
  listeners.http {
    bind = __DASHBOARD_PORT__
  }
  default_username = "__DASHBOARD_USER__"
  default_password = "__DASHBOARD_PASS__"
}

listeners.tcp.default {
  bind = "0.0.0.0:__MQTT_PORT__"
  max_connections = 1024000
}