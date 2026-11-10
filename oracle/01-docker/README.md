# 01-docker：Oracle Database 23ai Free

镜像 `gvenzl/oracle-free:23-slim`（社区精简镜像，自带可插拔库 FREEPDB1），已在 108 实测
（23.26.3.0.0，FREEPDB1 READ WRITE）。

> **需要 19c？** 可改用阿里云第三方仓库镜像
> `registry.cn-hangzhou.aliyuncs.com/lhrbest/oracle19clhr_rpm_db_12.2.0.3:2.0`，
> 但该镜像是 EL7+systemd 架构，在 cgroup v2 宿主（Debian 12 等）上 systemd 会冻结、
> 建库流程不自动执行，需手工绕过——完整实测步骤见
> [`../docs/oracle-aliyun-image-test.md`](../docs/oracle-aliyun-image-test.md)。
许可：23ai Free 是 Oracle 官方免费发行版，适合开发/测试（用途限制以 Oracle 官方条款为准）；
生产正式库请使用 `../02-standalone/` 或 `../03-dataguard/` 的 19c 商业版本方案。

## 使用步骤

1. 修改 `docker-compose.yml` 中的密码：`ORACLE_PASSWORD`、`APP_USER_PASSWORD`
   （默认 `ChangeMe_123`，**必须修改**）。
2. 启动：

   ```bash
   docker compose up -d
   ```

3. **首次启动需初始化数据库，约 3-5 分钟**；跟踪日志直到出现 `DATABASE IS READY TO USE!`：

   ```bash
   docker logs -f oracle-free
   ```

4. healthcheck 说明：gvenzl 镜像内置 `healthcheck.sh`，compose 中以
   `test: ["CMD", "healthcheck.sh"]` 调用；若所用镜像版本没有该脚本，删除 healthcheck 段即可。
5. 数据保存在 named volume `oracle-data`（容器内 /opt/oracle/oradata），删除重建容器不丢数据。
6. 容器内存建议 >= 2GB（compose 已设置 `shm_size: 2gb`）。

## 连接方式

| 场景 | 连接串 / 命令 |
|------|---------------|
| JDBC（应用数据源） | `jdbc:oracle:thin:@//IP:1521/FREEPDB1` |
| 本机 sqlplus（应用用户） | `sqlplus appuser/ChangeMe_123@//localhost:1521/FREEPDB1` |
| 进入容器后 DBA 登录 | `docker exec -it oracle-free bash` 后执行 `sqlplus system@localhost/FREEPDB1` |
| SYSDBA（容器内） | `docker exec -it oracle-free sqlplus / as sysdba` |
| EM Express | `https://IP:5500/em`（端口 5500 已映射；**默认未启用**，见下方「已知限制」） |

注意：应用对象请建在 FREEPDB1（PDB）中，不要建在 CDB root。

## 已知限制（2026-10-31 实测）

- **EM Express（5500）默认不监听**：`gvenzl/oracle-free:23-slim` 镜像的 XDB HTTP/HTTPS
  端口均为 0（`select dbms_xdb_config.gethttpport(), dbms_xdb_config.gethttpsport() from dual;`
  返回 `0 0`），compose 虽映射了 5500，但容器内无服务监听。如需使用：

  ```sql
  -- 以 SYSDBA 执行
  exec dbms_xdb_config.sethttpport(5500);
  exec dbms_xdb_config.sethttpsport(5501);
  ```

  若不需要 Web 控制台，可删除 compose 中的 5500 映射。
- **内存占用约 2.5GB**：`docker stats` 实测，部署前确认目标机可用内存
  （建议 ≥ 4GB；日本那台 2C1.8G 的机器跑不动，已改在 108 上验证）。
