-- =============================================================================
-- 初始化示例脚本（容器首次启动时由 docker-entrypoint 自动执行）
--
-- 重要说明：
--   /docker-entrypoint-initdb.d 目录下的脚本仅在数据卷为空（首次初始化）时
--   按文件名顺序执行一次；数据卷已有数据后容器重启不会重复执行。
--   如需重新执行，必须先销毁数据卷：docker compose down -v
--
-- 背景说明：
--   compose 中 MYSQL_USER=app / MYSQL_DATABASE=appdb 已由镜像自动完成：
--     创建 app 账号并授予 appdb.* 的全部权限（ALL PRIVILEGES）。
--   如需将 app 收敛为仅增删改查的业务权限，可执行下方授权语句（幂等，可重复执行）。
-- =============================================================================

-- 业务库权限收敛：授予 app 账号 appdb 库的增删改查权限
GRANT SELECT, INSERT, UPDATE, DELETE ON appdb.* TO 'app'@'%';
FLUSH PRIVILEGES;

-- -----------------------------------------------------------------------------
-- 演示建表（仅注释示例，不实际创建业务表）：
-- 正式业务表请通过发布系统或 DBA 平台执行，不要写死在初始化目录中。
--
-- USE appdb;
-- CREATE TABLE IF NOT EXISTS t_demo (
--   id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT '主键',
--   name       VARCHAR(64)     NOT NULL COMMENT '名称',
--   created_at DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
--   PRIMARY KEY (id)
-- ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='演示表';
-- -----------------------------------------------------------------------------
