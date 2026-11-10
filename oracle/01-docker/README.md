# 01-docker：Oracle Database 23ai Free

镜像 `gvenzl/oracle-free:23-slim`（社区精简镜像，自带可插拔库 FREEPDB1）。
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
| EM Express | `https://IP:5500/em`（端口 5500 已映射） |

注意：应用对象请建在 FREEPDB1（PDB）中，不要建在 CDB root。
