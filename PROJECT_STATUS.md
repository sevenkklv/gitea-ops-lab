# Gitea 运维项目状态

> 更新：2026-12-01。各单元详细过程见 `docs/` 下对应文档；本文件只记结果、证据和遗留问题。

## 当前状态

- 阶段 1～6 已于 2026-11-19 全部完成；2026-11-26 统一了 Compose 服务名与容器名

| 单元 | 内容 | 日期 |
|---|---|---|
| 01-1～01-3 | 宿主机核验、两台 VM 安装、Linux 基础、双机网络与静态 IP | 09-30～10-07 |
| 02-1～02-4 | MySQL 安装、基础 SQL、Gitea 库与账号、跨机连接 | 10-10～10-13 |
| 03-1～03-5 | Docker、Compose 运行 Gitea、Nginx 反代、HTTPS 与 Git、WebSocket 与真实 IP | 10-14～10-20 |
| 04-1 | Redis 缓存接入 | 10-20～10-25 |
| 05-1～05-5 | 手动备份、原地恢复、备份脚本、巡检脚本、Prometheus＋Grafana 告警 | 10-26～11-14 |
| 06-1～06-4 | 补做故障演练、故障案例文档、部署文档、README 与脱敏 | 11-17～11-19 |
| — | Compose 服务名与容器名统一为 `gitea`、`redis` | 11-26 |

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
| 服务 | Nginx 1.28.3（apt）；Docker 29.9.0 + Compose v5.6.0；Compose 项目 `gitea`（`/opt/gitea`）、`monitoring`（`/opt/monitoring`）；node_exporter 1.10.2；备份与巡检脚本 | MySQL 8.4.11（apt）；node_exporter 1.10.2 |

---

## 各单元记录

### 01｜Linux 基础与双机环境（09-30～10-10）

- 实际使用过：文件与目录命令、`>`／`>>`、`chmod`／`chown`／`chgrp`、`systemctl status`、`ip`、`ss`、`journalctl`、`ip route`、`resolvectl`、Netplan（`generate`／`try`）、`ping`
- 两台 VM 由 DHCP 改为静态 IP（VM-B 曾出现 DHCP 地址变化），重启后保持；双向 ping 0% 丢包
- 缺口：大纲要求的“双机架构与网络说明”未单独成文（架构已写入 README 与部署文档）；Netplan 配置未入库

### 02｜MySQL（10-10～10-13）

- VM-B 从 Ubuntu 源安装 MySQL 8.4.11；`root@localhost` 用 `auth_socket`；验证了 stop／start／restart
- 练习库 `practice`：建表、增删改查、`GROUP BY`、事务回滚、`JOIN`；`sql/02-2-basic-sql.sql` 可重复运行
- Gitea 库 `gitea`（utf8mb4）与账号 `'gitea'@'192.168.249.10'`（只允许 VM-A 来源，`ALL PRIVILEGES ON gitea.*`）；`sql/02-3-gitea-db.sql` 在 05-2 恢复时整体运行通过
- 跨机连接：`configs/vm-b/mysql/zz-gitea-lab.cnf` 设 `bind-address = 127.0.0.1,192.168.249.20`；按四层验证：修改前 `2003`（监听）、密码错误 `1045`（认证）、访问其他库 `1044`（授权）；详见 `docs/02-4-mysql-cross-host.md`

### 03｜Docker、Gitea、Nginx、HTTPS（10-14～10-20）

- Docker 官方源安装；不把 zheng 加入 docker 组，docker 命令统一用 sudo
- Gitea 28.1.0：`compose.yaml` 由官方 MySQL 示例改写（删 MySQL 容器、数据库指向 VM-B、密码放 `.env`、删 `/etc/timezone` 挂载、暂不开 SSH 端口）；`data/` 挂到容器 `/data`；端口只绑 `127.0.0.1:3000`；关闭自助注册，管理员 `zheng-admin`
- Nginx：`configs/vm-a/nginx/gitea`，80 跳转 443，`proxy_pass http://127.0.0.1:3000`，`proxy_http_version 1.1`（修复 WebSocket）；502 故障演练（停 Gitea → `connect() failed (111)`）
- HTTPS：自建实验 CA（10 年）签发证书（365 天，SAN `IP:192.168.249.10`）；CA 在 `~/lab-ca/`，Nginx 证书在 `/etc/nginx/ssl/`，私钥均不入库；Windows 导入 CA 后浏览器和 Git 均正常校验，未关闭任何校验；`ROOT_URL` 改为 `https://192.168.249.10/`
- 真实 IP：信任 Docker 网关 `172.18.0.1`，Gitea 日志来源由网关变为 `192.168.249.1`
- 业务验证：私有仓库 HTTPS clone／push／pull；普通用户 `tester1` 访问私有仓库 404；公开仓库、工单、附件未登录可见；两台 VM 同时重启后全部自动恢复

### 04｜Redis 缓存（10-20～10-25）

- Redis 8.10.2，与 Gitea 同一 Compose 网络，不发布端口；`--requirepass` 开启认证，关闭持久化，不挂载卷
- Gitea 缓存改用 Redis，访问仓库后 `DBSIZE` 增加，键名可见提交数等缓存
- 停机演练：Redis 停止后仓库首页 500（Docker 内置 DNS 解析不到 `redis`），启动后恢复；结论：Redis 是运行依赖
- 认证失败演练当时未取证，06-1 补齐

### 05｜备份、恢复、脚本、监控（10-26～11-14）

**05-1 手动备份**（`docs/05-1-backup-manual.md`）
- 备份清单：VM-B `gitea` 库；VM-A `/opt/gitea`（data、compose、.env）、`/etc/nginx/sites-available/gitea`、`/etc/nginx/ssl/`、`~/lab-ca/`。Redis 不备份；MySQL 账号不在库导出中，恢复时用 `02-3` 脚本重建
- 方法：停 Gitea → `mysqldump --single-transaction` → `tar -czf` → 启动 Gitea
- 第一次失败：tar 未加 sudo，`data/ssh/` 与私钥读不到，未及时发现，整份作废。第二次成功，停服约 2 分钟，副本复制到宿主机并核对 sha256

**05-2 原地恢复**（`docs/05-2-restore-in-place.md`）
- 快照后删除两台 VM 上的数据库、账号、数据目录、证书、Nginx 配置、CA；只用备份 + 仓库恢复
- 核对全部通过：提交数与备份一致、备份后的提交不存在、权限与公开内容正确、恢复后 push 成功
- 耗时约 45 分钟（含中途返工）；限制：软件层未重装，没有干净环境恢复

**05-3 备份脚本**（`scripts/gitea-backup.sh`，`docs/05-3-backup-script.md`）
- VM-A root cron 每天 UTC 13:00；flock 防重复、`set -u`、远程 mysqldump、tar、`timeout 600`、失败自动启动 Gitea、保留 7 份；日志 logrotate 按月
- 证据：cron 实际运行成功，停服约 2 秒，每份约 840 KB；两次编写错误都被日志发现并自动拉起 Gitea

**05-4 巡检脚本**（`scripts/gitea-check.sh`，`docs/05-4-check-script.md`）
- 开机后 cron 等 120 秒运行一次；9 项：根分区 < 80%、nginx 与 docker 服务、gitea 与 redis 容器、VM-B MySQL、HTTPS 200（用实验 CA 校验）、API 读公开仓库、证书 30 天内不过期；任一失败退出码 1
- 证据：全部 OK 退出码 0；停 Redis 后只有该项 FAIL、退出码 1；发现 API 业务检查不经过缓存

**05-5 监控告警**（`configs/vm-a/monitoring/`，`docs/05-5-monitoring-alert.md`）
- 两台 VM apt 安装 node_exporter；VM-A Compose 运行 Prometheus 3.13.3（只绑 127.0.0.1:9090）+ Grafana 13.3.0（`192.168.249.10:3001`），数据用命名卷
- Grafana：仪表盘 1860；163 邮箱联系点；告警 `NodeDown`（`up{job="node"}` < 1 持续 1 分钟）。首次保存条件写反，发现后改正
- 证据：停 VM-B node_exporter 收到告警邮件，恢复后收到恢复邮件；VM-A 重启后监控自动恢复
- 期间真实故障：VM 从挂起恢复后 VM-A 内核卡死（宿主机内存 94%），Reset 恢复；之后改用 `sudo poweroff` 关机

### 06｜故障案例、部署文档、README（11-17～11-19）

- 06-1 补做演练：Prometheus 配置冒号后缺空格 → 重启循环，用 `docker logs` 定位、对照挂载找到宿主机文件、回滚；Redis 缓存密码错误 → Gitea 启动时 `NOAUTH` 致命错误退出，全站不可用
- 06-2 `docs/06-2-fault-cases.md`：Nginx 502、MySQL 2003／1045／1044、目录权限（05-1 tar）、容器配置错误、Redis 停止与认证失败，另有 cron 文件未建成、告警条件写反、VM 挂起后卡死三个真实问题
- 06-3 `docs/06-3-deployment.md`：按最终架构的完整部署步骤（未在全新环境复现）
- 06-4 `README.md` 项目入口；脱敏检查无密码、私钥、令牌；163 邮箱地址移入 `.env`

---

## 服务名统一（11-26）

- Gitea 项目的服务名与容器名统一为 `gitea`、`redis`（原服务名 `server`、容器名 `gitea-redis`），避免 `docker` 与 `docker compose` 命令混用名字出错
- 步骤：确认当天 cron 备份成功 → 用旧 compose 文件 `down` → 改名 → `up -d` → 核对 Compose 网络网关仍为 `172.18.0.1`（真实 IP 配置依赖它）→ 修改并测试两份脚本中的容器名 → 同步仓库与 06-3 部署文档

---

## 已知限制与遗留

- 恢复只做过原地恢复，没有干净环境恢复；部署文档未在全新环境复现
- Git SSH 未配置（compose 未开 22 端口，Gitea SSH 域名为 `localhost`）
- 真实 IP 依赖网关 `172.18.0.1`，Docker 网络重建后要核对（11-26 重建后已核对未变）
- `client_max_body_size 512M` 未经大文件验证
- Redis：密码经 `command` 传入，`docker inspect` 可见；持久化关闭未用 `CONFIG GET` 核对
- 备份：机外副本手动复制，且与 VM 在同一块物理硬盘；脚本里 mysql 密码在命令行参数中
- 监控：Grafana 规则、联系点、仪表盘未导出入库；只有一条告警；监控与被监控同在 VM-A；Grafana 走 HTTP，9100 对局域网开放
- VM-B 防火墙状态未检查；VM-A `chronyd` 时间同步失败（对时流量受宿主机网络环境影响），未处理
- 宿主机内存紧张：开 VM 时关闭不用的大程序，用 `sudo poweroff` 关机，不挂起
- 证书到期：`gitea.crt` 约 2027-10-19，CA 2036-10-16（巡检脚本会检查）

---

## 下一步

1. 导出 Grafana 告警规则、联系点、仪表盘并入库
2. 巡检脚本小整理：openssl 一行加 `> /dev/null`、统一计数写法
3. 补做干净环境恢复，验证部署文档
4. 扩展：Tomcat、版本升级与回退、云服务器部署
