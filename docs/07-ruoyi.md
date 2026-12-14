# 07｜若依（RuoYi）部署与接入运维体系

> 07-1：在 VM-A 上用 Tomcat 部署若依单体版，Nginx 提供 HTTPS；07-2：用最小工作量把若依接入现有的备份、巡检和网站告警。07-3（Ansible 部署到阿里云 ECS）见 [`07-3-ansible-ecs.md`](07-3-ansible-ecs.md)。

---

## 1. 部署概要（07-1）

```
浏览器 ──HTTPS 8443──> Nginx（VM-A）──HTTP──> Tomcat 127.0.0.1:8080（VM-A）──> MySQL ry 库（VM-B 192.168.249.20）
```

| 项目 | 值 |
|---|---|
| 应用 | RuoYi 4.8.3 单体版（Spring Boot 4.1.2），OpenJDK 17.0.21（apt） |
| Tomcat | 11.0.29，`/opt/tomcat`，只监听 `127.0.0.1:8080` |
| 服务 | `/etc/systemd/system/tomcat.service`：`User=tomcat`、`CATALINA_OPTS=-Xms256m -Xmx512m`、`ExecStart=/opt/tomcat/bin/catalina.sh run`、`SuccessExitStatus=143`、`Restart=on-failure` |
| 部署包 | `/opt/tomcat/webapps/ROOT.war`（属主 tomcat） |
| Nginx | `/etc/nginx/sites-available/ruoyi`：监听 8443，`proxy_pass http://127.0.0.1:8080`，`proxy_redirect http:// https://`；证书与 Gitea 共用 `/etc/nginx/ssl/gitea.crt`（SAN 只有 `IP:192.168.249.10`） |
| 数据库 | VM-B MySQL 8.4.11，库 `ry`，账号 `'ruoyi'@'192.168.249.10'`，只授权 `ry.*` |
| 访问地址 | `https://192.168.249.10:8443` |

**源码改动**（VM-A `~/RuoYi`）

| 文件 | 改动 |
|---|---|
| `ruoyi-admin/pom.xml` | 打包方式改为 war；`spring-boot-starter-tomcat` 设为 provided |
| `ruoyi-admin/src/main/resources/application-druid.yml` | 数据库主机 `192.168.249.20`、用户 `ruoyi` |
| `ruoyi-admin/src/main/resources/logback.xml` | `log.path=/opt/tomcat/logs/ruoyi` |
| `ruoyi-admin/src/main/resources/application.yml` | `ruoyi.profile=/opt/ruoyi/uploadPath`（07-2 改） |

**打包与部署**

```bash
cd ~/RuoYi && mvn clean package -DskipTests
sudo systemctl stop tomcat
sudo cp ~/RuoYi/ruoyi-admin/target/ruoyi-admin.war /opt/tomcat/webapps/ROOT.war && sudo chown tomcat:tomcat /opt/tomcat/webapps/ROOT.war
sudo systemctl start tomcat
```

---

## 2. 07-1 问题记录

**首次部署失败：页面 404**

- 现象：浏览器访问返回 404，Tomcat 日志显示部署只用了约 3.7 秒（正常的 Spring Boot 应用启动远不止这么快）
- 定位：`journalctl -u tomcat` 过滤 `error` / `caused by`，找到无法创建目录 `/home/ruoyi/logs`
- 原因：`logback.xml` 默认日志路径 `/home/ruoyi/logs`，系统里没有这个目录，tomcat 账号也无权创建，应用启动失败
- 解决：把 `log.path` 改为 `/opt/tomcat/logs/ruoyi`，重新打包部署
- 验证：返回 200，日志目录下生成了日志文件

<!-- 07-1 如有其他问题，在这里补充 -->

---

## 3. 07-2 接入运维体系

**原则**：备份只管数据（数据库 + 上传文件）；Tomcat、war、配置的重建留给阶段 3 的 Ansible，本单元不备份。

| # | 改了什么 | 验证结果 |
|---|---|---|
| 1 | 若依 admin 默认密码 admin123 改掉 | 旧密码无法登录 |
| 2 | `application.yml` 中 `ruoyi.profile` 从 `D:/ruoyi/uploadPath` 改为 `/opt/ruoyi/uploadPath`（目录属主 tomcat），重新打包部署 | 上传头像后，文件出现在 `/opt/ruoyi/uploadPath/avatar/2026/12/05/`，属主 tomcat |
| 3 | `/usr/local/sbin/gitea-backup.sh` 在 Gitea 部分之后增加：ry 库导出 `ruoyi-db.sql`、上传目录打包 `ruoyi-files.tar.gz`；数据库密码放在 `/etc/ruoyi-backup.env`（root，600，不入库） | 手动运行：同一备份目录下 4 个文件（ruoyi-db.sql 79K、ruoyi-files.tar.gz 219K），SQL 中 `sys_user` 出现 34 次；Gitea 停服约 1 秒 |
| 4 | `prometheus.yml` 的 blackbox 探测目标增加 `https://192.168.249.10:8443/`；SiteDown 规则不变（自动覆盖 job 下所有目标） | 两个目标 `probe_success` 均为 1；停 Tomcat 后收到 SiteDown 告警邮件，启动后收到恢复邮件 |
| 5 | `/usr/local/sbin/gitea-check.sh` 增加 2 项：tomcat 服务是否运行、`https://192.168.249.10:8443/login` 是否返回 200（共 11 项） | 正常时退出码 0；停 Tomcat 后两项 FAIL、退出码 1 |

**设计取舍**

- **为什么改 `ruoyi.profile`**：Windows 默认路径在 Linux 上会被当成相对路径，上传文件位置不确定或写入失败；新目录不放在 `webapps/ROOT/` 里，因为重新部署时 Tomcat 会删掉并重新解压该目录
- **备份时不停 Tomcat**：若依重启需要半分钟以上，可能触发 SiteDown 告警；ry 库导出用 `--single-transaction` 保证一致
- **巡检检查 `/login` 而不是 `/`**：未登录访问 `/` 返回 302（跳转登录页），`/login` 返回 200；blackbox 默认跟随跳转，探测 `/` 即可
- **脚本名保留 gitea-backup / gitea-check**：cron、logrotate、日志、锁文件都引用这个名字，改名牵涉多处，留到阶段 3 统一处理

---

## 4. 已知限制

- 未做若依的恢复演练
- 备份不含 Tomcat、war 和配置；07-3 已用 Ansible 剧本在 ECS 上从零重建环境，VM-A 本机的环境仍是手动部署
- 备份时不停 Tomcat：导出期间如有上传，数据库记录和文件可能对不上
- 备份文件权限为 644，VM-A 上任何账号都能读（含用户密码哈希），Gitea 备份同样如此
- 若依日志 `/opt/tomcat/logs/ruoyi` 未配置轮转
- 脚本名仍为 gitea-*，但已同时覆盖若依
