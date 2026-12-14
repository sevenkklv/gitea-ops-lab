# Gitea 运维项目状态

> 各单元详细过程见 `docs/` 下对应文档；本文件只记结果、证据和遗留问题。

## 当前状态

- 阶段 1～6 已全部完成，之后统一了 Compose 服务名与容器名
- 阶段 7：07-1 用 Tomcat 部署若依（RuoYi），07-2 把若依接入备份、巡检和网站告警（最小可行版），07-3 用 Ansible 从 VM-A 把若依自动部署到阿里云 ECS 并用备份恢复数据（已完成）

| 单元 | 内容 |
|---|---|
| 01-1～01-3 | 宿主机核验、两台 VM 安装、Linux 基础、双机网络与静态 IP |
| 02-1～02-4 | MySQL 安装、基础 SQL、Gitea 库与账号、跨机连接 |
| 03-1～03-5 | Docker、Compose 运行 Gitea、Nginx 反代、HTTPS 与 Git、WebSocket 与真实 IP |
| 04-1 | Redis 缓存接入 |
| 05-1～05-5 | 手动备份、原地恢复、备份脚本、巡检脚本、Prometheus＋Grafana 监控告警与 blackbox 网站可用性监控 |
| 06-1～06-4 | 补做故障演练、故障案例文档、部署文档、README 与脱敏 |
| — | Compose 服务名与容器名统一为 `gitea`、`redis` |
| 07-1～07-2 | Tomcat 部署若依单体版、若依接入备份／巡检／网站告警 |
| 07-3 | Ansible 自动部署若依到阿里云 ECS（MySQL、Java、Tomcat、Nginx、实验 CA 签发证书）＋恢复剧本 |

---

## 环境

- 宿主机：Windows 11，i9-13900HX，约 16GB 内存；VMware Workstation Pro 26H1u1；项目目录 `D:\Code\gitea-ops-lab`，VM 目录 `D:\VMs\gitea-ops-lab`
- 两台 VM 均为 Ubuntu Server 26.04.1 LTS（ISO 已核对 SHA256），VMware NAT（VMnet8，`192.168.249.0/24`，网关与 DNS `192.168.249.2`），网卡 `ens33`，用户 `zheng`，时区 `Etc/UTC`，Netplan 静态 IP 已重启验证
- VM 经 VMware NAT 出网；拉取 Docker 镜像依赖宿主机网络能访问镜像仓库

| | VM-A `gitea-app-01` | VM-B `gitea-db-01` |
|---|---|---|
| IP | `192.168.249.10/24` | `192.168.249.20/24` |
| 规格 | 2 vCPU、4 GB、60 GB | 2 vCPU、2 GB（系统显示 1.6Gi）、40 GB |
| 存储 | `/boot` 独立 ext4；LVM：LV `ubuntu-lv` 50 GB 挂 `/`（`df` 显示约 49G），VG 空闲约 8 GB | `/boot` 独立；LV 19 GB 挂 `/`，VG 空闲约 19 GB |
| 服务 | Nginx 1.28.3（apt）；Docker 29.9.0 + Compose v5.6.0；Compose 项目 `gitea`（`/opt/gitea`）、`monitoring`（`/opt/monitoring`，含 Prometheus、Grafana、blackbox_exporter）；node_exporter 1.10.2；OpenJDK 17.0.21（apt）+ Tomcat 11.0.29（`/opt/tomcat`，systemd）运行若依 4.8.3；备份与巡检脚本 | MySQL 8.4.11（apt，库 `gitea`、`ry`）；node_exporter 1.10.2 |

- 阿里云 ECS（07-3 起，个人免费试用，按量付费）：华东1（杭州），ecs.e-c1m4.large（2 vCPU、8 GiB），ESSD Entry 40 GiB，Ubuntu 22.04；公网 IP 当前 `47.114.82.228`（节省停机后再启动会变）；安全组入方向 TCP 22、TCP 8443、ICMP；root 只允许密钥登录；VM-A 装 Ansible core 2.20 作为控制机

---

## 各单元记录

### 01｜Linux 基础与双机环境

- 实际使用过：文件与目录命令、`>`／`>>`、`chmod`／`chown`／`chgrp`、`systemctl status`、`ip`、`ss`、`journalctl`、`ip route`、`resolvectl`、Netplan（`generate`／`try`）、`ping`
- 两台 VM 由 DHCP 改为静态 IP（VM-B 曾出现 DHCP 地址变化），重启后保持；双向 ping 0% 丢包
- 缺口：计划中的“双机架构与网络说明”未单独成文（架构已写入 README 与部署文档）；Netplan 配置未入库

### 02｜MySQL

- VM-B 从 Ubuntu 源安装 MySQL 8.4.11；`root@localhost` 用 `auth_socket`；验证了 stop／start／restart
- 练习库 `practice`：建表、增删改查、`GROUP BY`、事务回滚、`JOIN`；`sql/02-2-basic-sql.sql` 可重复运行
- Gitea 库 `gitea`（utf8mb4）与账号 `'gitea'@'192.168.249.10'`（只允许 VM-A 来源，`ALL PRIVILEGES ON gitea.*`）；`sql/02-3-gitea-db.sql` 在 05-2 恢复时整体运行通过
- 跨机连接：`configs/vm-b/mysql/zz-gitea-lab.cnf` 设 `bind-address = 127.0.0.1,192.168.249.20`；按四层验证：修改前 `2003`（监听）、密码错误 `1045`（认证）、访问其他库 `1044`（授权）；详见 `docs/02-4-mysql-cross-host.md`

### 03｜Docker、Gitea、Nginx、HTTPS

- Docker 官方源安装；不把 zheng 加入 docker 组，docker 命令统一用 sudo
- Gitea 28.1.0：`compose.yaml` 由官方 MySQL 示例改写（删 MySQL 容器、数据库指向 VM-B、密码放 `.env`、删 `/etc/timezone` 挂载、暂不开 SSH 端口）；`data/` 挂到容器 `/data`；端口只绑 `127.0.0.1:3000`；关闭自助注册，管理员 `zheng-admin`
- Nginx：`configs/vm-a/nginx/gitea`，80 跳转 443，`proxy_pass http://127.0.0.1:3000`，`proxy_http_version 1.1`（修复 WebSocket）；502 故障演练（停 Gitea → `connect() failed (111)`）
- HTTPS：自建实验 CA（10 年）签发证书（365 天，SAN `IP:192.168.249.10`）；CA 在 `~/lab-ca/`，Nginx 证书在 `/etc/nginx/ssl/`，私钥均不入库；Windows 导入 CA 后浏览器和 Git 均正常校验，未关闭任何校验；`ROOT_URL` 改为 `https://192.168.249.10/`
- 真实 IP：信任 Docker 网关 `172.18.0.1`，Gitea 日志来源由网关变为 `192.168.249.1`
- 业务验证：私有仓库 HTTPS clone／push／pull；普通用户 `tester1` 访问私有仓库 404；公开仓库、工单、附件未登录可见；两台 VM 同时重启后全部自动恢复

### 04｜Redis 缓存

- Redis 8.10.2，与 Gitea 同一 Compose 网络，不发布端口；`--requirepass` 开启认证，关闭持久化，不挂载卷
- Gitea 缓存改用 Redis，访问仓库后 `DBSIZE` 增加，键名可见提交数等缓存
- 停机演练：Redis 停止后仓库首页 500（Docker 内置 DNS 解析不到 `redis`），启动后恢复；结论：Redis 是运行依赖
- 认证失败演练当时未取证，06-1 补齐

### 05｜备份、恢复、脚本、监控

**05-1 手动备份**（`docs/05-1-backup-manual.md`）
- 备份清单：VM-B `gitea` 库；VM-A `/opt/gitea`（data、compose、.env）、`/etc/nginx/sites-available/gitea`、`/etc/nginx/ssl/`、`~/lab-ca/`。Redis 不备份；MySQL 账号不在库导出中，恢复时用 `02-3` 脚本重建
- 方法：停 Gitea → `mysqldump --single-transaction` → `tar -czf` → 启动 Gitea
- 第一次失败：tar 未加 sudo，`data/ssh/` 与私钥读不到，未及时发现，整份作废。第二次成功，停服约 2 分钟，副本复制到宿主机并核对 sha256

**05-2 原地恢复**（`docs/05-2-restore-in-place.md`）
- 快照后删除两台 VM 上的数据库、账号、数据目录、证书、Nginx 配置、CA；只用备份 + 仓库恢复
- 核对全部通过：提交数与备份一致、备份后的提交不存在、权限与公开内容正确、恢复后 push 成功
- 耗时约 45 分钟（含中途返工）；限制：软件层未重装，没有干净环境恢复

**05-3 备份脚本**（`scripts/gitea-backup.sh`，`docs/05-3-backup-script.md`）
- 07-2 起同时备份若依（见 07）
- VM-A root cron 每天 UTC 13:00；flock 防重复、`set -u`、远程 mysqldump、tar、`timeout 600`、失败自动启动 Gitea、保留 7 份；日志 logrotate 按月
- 证据：cron 实际运行成功，停服约 2 秒，每份约 840 KB；两次编写错误都被日志发现并自动拉起 Gitea

**05-4 巡检脚本**（`scripts/gitea-check.sh`，`docs/05-4-check-script.md`）
- 07-2 起增至 11 项（见 07）
- 开机后 cron 等 120 秒运行一次；9 项：根分区 < 80%、nginx 与 docker 服务、gitea 与 redis 容器、VM-B MySQL、HTTPS 200（用实验 CA 校验）、API 读公开仓库、证书 30 天内不过期；任一失败退出码 1
- 证据：全部 OK 退出码 0；停 Redis 后只有该项 FAIL、退出码 1；发现 API 业务检查不经过缓存

**05-5 监控告警**（`configs/vm-a/monitoring/`，`docs/05-5-monitoring-alert.md`）
- 两台 VM apt 安装 node_exporter；VM-A Compose 运行 Prometheus 3.13.3（只绑 127.0.0.1:9090）+ Grafana 13.3.0（`192.168.249.10:3001`）+ blackbox_exporter 0.29.1（不发布端口），数据用命名卷
- Prometheus 任务：`node`（两台 VM 的 9100）、`blackbox`（探测 `https://192.168.249.10/`，07-2 起加上若依 `https://192.168.249.10:8443/`，relabel 后实际连接 `blackbox:9115`）
- blackbox 模块 `http_2xx`，超时 5s，用实验 CA 校验证书（不关闭校验）；只把公开的 `ca.crt` 复制到 `/opt/monitoring/` 只读挂载，CA 私钥不进容器
- Grafana：仪表盘 1860；163 邮箱联系点；5 条告警：`NodeDown`（`up{job="node"}` < 1，1m）、`DiskUsageHigh`（根分区 > 80%，5m）、`MemoryUsageHigh`（> 90%，5m）、`CPUUsageHigh`（> 80%，10m）、`SiteDown`（`probe_success{job="blackbox"}` < 1，1m）
- 证据：停 VM-B node_exporter 收到 NodeDown 告警与恢复邮件；磁盘阈值临时改为 35% 触发并收到告警，改回后收到恢复邮件；停 Gitea 后 SiteDown 触发并收到告警邮件，NodeDown 保持 Normal；手动探测 `probe_success 1`、状态码 200、签发者为实验 CA；VM-A 重启后监控自动恢复
- 问题：NodeDown 首次保存条件写反，发现后改正；手动探测时 prometheus 镜像内 wget 报 `bad address`，对照访问 grafana 同样失败，确认是工具问题而非网络问题
- 期间真实故障：VM 从挂起恢复后 VM-A 内核卡死（宿主机内存 94%），Reset 恢复；之后改用 `sudo poweroff` 关机

### 06｜故障案例、部署文档、README

- 06-1 补做演练：Prometheus 配置冒号后缺空格 → 重启循环，用 `docker logs` 定位、对照挂载找到宿主机文件、回滚；Redis 缓存密码错误 → Gitea 启动时 `NOAUTH` 致命错误退出，全站不可用
- 06-2 `docs/06-2-fault-cases.md`：Nginx 502、MySQL 2003／1045／1044、目录权限（05-1 tar）、容器配置错误、Redis 停止与认证失败，另有 cron 文件未建成、告警条件写反、VM 挂起后卡死三个真实问题
- 06-3 `docs/06-3-deployment.md`：按最终架构的完整部署步骤（未在全新环境复现）
- 06-4 `README.md` 项目入口；脱敏检查无密码、私钥、令牌；163 邮箱地址移入 `.env`

### 07｜Tomcat 与若依（`docs/07-ruoyi.md`）

**07-1 部署**
- 若依 RuoYi 4.8.3 单体版（Spring Boot 4.1.2）打成 war，以 `ROOT.war` 部署到 Tomcat 11.0.29；systemd 服务以 `tomcat` 账号运行，只监听 `127.0.0.1:8080`，`-Xms256m -Xmx512m`
- Nginx 新站点 `ruoyi` 监听 8443（HTTPS，与 Gitea 共用证书），`proxy_pass http://127.0.0.1:8080`
- VM-B 新库 `ry`，账号 `'ruoyi'@'192.168.249.10'` 只授权 `ry.*`
- 源码改动：`pom.xml`（war、tomcat provided）、`application-druid.yml`（数据库）、`logback.xml`（日志路径）
- 问题：首次部署 404、部署仅约 3.7 秒 → `journalctl` 过滤 error／caused by → 无法创建 `/home/ruoyi/logs` → 改 `log.path` 重新打包 → 200，日志生成

**07-2 接入运维体系**（备份只管数据，环境重建留给阶段 3 Ansible）
- admin 默认密码已修改
- `ruoyi.profile` 改为 `/opt/ruoyi/uploadPath`（属主 tomcat），上传头像后文件出现在该目录
- 备份脚本增加 ry 库导出与上传目录打包；数据库密码放 `/etc/ruoyi-backup.env`（root，600，不入库）；不停 Tomcat，依赖 `--single-transaction`
- blackbox 增加 8443 探测，SiteDown 规则不变；停 Tomcat 收到告警邮件，启动后收到恢复邮件
- 巡检增加 tomcat 服务、`https://192.168.249.10:8443/login` 返回 200 两项（`/` 返回 302）
- 证据：手动备份生成 4 个文件，`ruoyi-db.sql` 含 `sys_user`；巡检正常退出码 0，停 Tomcat 后 2 项 FAIL、退出码 1

**07-3 Ansible 部署到阿里云 ECS**（`ansible/`，`docs/07-3-ansible-ecs.md`）
- 原则：环境靠代码重建，数据靠备份恢复；VM-A 作控制机，ECS 不装 Ansible
- 主剧本 `ruoyi.yml`：MySQL 8.0（apt，不写死版本）、ry 库与 `'ruoyi'@'localhost'`、Java 17 JRE、tomcat 系统用户、Tomcat 11.0.29（华为云镜像下载＋官方 sha512 校验）、`tomcat.service`、Tomcat 只监听 127.0.0.1、删除自带应用、部署 war、Nginx 8443 反代、关闭默认站点；handler `重启 Tomcat`、`重载 Nginx`
- 数据库地址用 systemd 环境变量 `SPRING_DATASOURCE_DRUID_MASTER_URL` 覆盖为 localhost，war 包不改
- 证书：剧本在 VM-A 上（`delegate_to: localhost`）用实验 CA 按清单中的 ECS IP 签发证书（365 天）并送到 ECS；IP 变了改清单重跑即可；CA 私钥不离开 VM-A
- 恢复剧本 `restore.yml` 单独运行：导入 `20261209-1300` 备份的 ry 库与上传文件
- 密码放不入库的 `ansible/secrets.yml`（`.gitignore`），仓库只有 `secrets.example.yml`；未使用 ansible-vault
- 证据：恢复后 ECS 本机 `/login` 200；Nginx 只监听 8443；Windows 浏览器 `https://47.114.82.228:8443` 无证书警告、admin 登录成功、用户数据与头像正常；主剧本第二遍 `changed=0`
- 问题：安装 nginx 任务复制后包名仍为 `mysql-server`，首次运行报 ok 而未安装，核对 dpkg 日志后发现；浏览器用 `http://` 访问 8443 返回 400；漏写 `-i` 导致清单被当剧本解析

---

## 服务名统一

- Gitea 项目的服务名与容器名统一为 `gitea`、`redis`（原服务名 `server`、容器名 `gitea-redis`），避免 `docker` 与 `docker compose` 命令混用名字出错
- 步骤：确认当天 cron 备份成功 → 用旧 compose 文件 `down` → 改名 → `up -d` → 核对 Compose 网络网关仍为 `172.18.0.1`（真实 IP 配置依赖它）→ 修改并测试两份脚本中的容器名 → 同步仓库与 06-3 部署文档

---

## 已知限制与遗留

- 恢复只做过原地恢复，没有干净环境恢复；部署文档未在全新环境复现
- Git SSH 未配置（compose 未开 22 端口，Gitea SSH 域名为 `localhost`）
- 真实 IP 依赖网关 `172.18.0.1`，Docker 网络重建后要核对（统一服务名重建后已核对未变）
- `client_max_body_size 512M` 未经大文件验证
- Redis：密码经 `command` 传入，`docker inspect` 可见；持久化关闭未用 `CONFIG GET` 核对
- 备份：机外副本手动复制，且与 VM 在同一块物理硬盘；脚本里 mysql 密码在命令行参数中
- 监控：Grafana 规则、联系点、仪表盘未导出入库；监控与被监控同在 VM-A，网站探测也从 VM-A 发起；blackbox 容器以 root 运行（镜像未指定用户）；Grafana 走 HTTP，9100 对局域网开放
- VM-B 防火墙状态未检查
- 若依：未做恢复演练；备份不含 Tomcat、war 与配置；Nginx `ruoyi` 站点与 `tomcat.service` 未入库；备份时不停 Tomcat，库与上传文件可能短暂不一致；备份文件权限 644；若依日志未轮转；脚本名仍为 gitea-* 但已覆盖若依
- 证书到期：`gitea.crt` 约 2027-10-19，CA 2036-10-16（巡检脚本会检查）；ECS 证书 2027-12-12（未纳入巡检）
- ECS（07-3）：公网 IP 每次启动会变，需改清单、确认 SSH 主机指纹后重跑剧本；22、8443 对全网开放；`secrets.yml` 未加密、只靠不入库；剧本依赖 VM-A 上的 war、实验 CA 和 `secrets.yml`；Tomcat 升级不能只改版本号；恢复剧本不幂等；ECS 上无备份、巡检、监控

---

## 下一步

1. 导出 Grafana 告警规则、联系点、仪表盘并入库
2. 巡检脚本小整理：openssl 一行加 `> /dev/null`、统一计数写法
3. 补做干净环境恢复，验证部署文档
4. 07-4：ECS 侧的 VPC 规划、OSS 异地备份、Prometheus 监控 ECS
5. 扩展：版本升级与回退
