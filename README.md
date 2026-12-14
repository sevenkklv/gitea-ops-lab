# 基于混合云架构的多业务系统自动化运维

个人运维实践项目：本地两台 VMware Ubuntu Server 虚拟机作为测试环境，阿里云 ECS 作为云端业务环境，部署并运维代码托管平台 Gitea 与 Java 业务系统若依（RuoYi），覆盖数据库、网关代理与 HTTPS、缓存、自动化部署、备份恢复、巡检、监控告警和故障排查。

## 架构

```
Windows（浏览器、Git，信任实验 CA）
   │ https://192.168.249.10/
   ▼
VM-A 192.168.249.10  Ubuntu Server 26.04.1
   Nginx 1.28（反向代理 + TLS）:80 → 301 → :443
     └→ 127.0.0.1:3000
   Docker Compose：Gitea 28.1.0 + Redis 8.10（缓存，不对外发布端口）
   Docker Compose：Prometheus 3.13 + Grafana 13.3 + blackbox_exporter 0.29（监控、网站探测与邮件告警）
   node_exporter、备份脚本、巡检脚本（cron）
        │ 3306（只允许 VM-A 来源的应用账号）
        ▼
VM-B 192.168.249.20  Ubuntu Server 26.04.1
   MySQL 8.4（systemd）、node_exporter

VM-A（Ansible 控制机）──SSH 密钥──> 阿里云 ECS（Ubuntu 22.04）
   Nginx :8443（实验 CA 签发证书）→ Tomcat 127.0.0.1:8080（若依）→ MySQL 8.0（本机）
```

## 做了什么

| 方面 | 内容 | 详细记录 |
|---|---|---|
| 混合云与多业务架构 | 本地测试环境与阿里云 ECS（专有网络 VPC + 安全组）分离；本地用 Docker Compose 编排 Gitea 代码平台与 Redis 缓存，用 Tomcat 11 + JDK 17 + systemd 部署 Java 业务系统若依；MySQL 8.4 独立部署在数据节点 VM-B，应用与数据解耦；ECS 承载若依业务环境，root 只允许 SSH 密钥登录 | [`compose.yaml`](configs/vm-a/gitea/compose.yaml)、[`07-ruoyi`](docs/07-ruoyi.md)、[`07-3`](docs/07-3-ansible-ecs.md) |
| 网关代理与安全管控 | Nginx 按站点分流（Gitea 443、若依 8443），HTTP 跳转 HTTPS；自建私有 CA 签发证书，浏览器与 Git 真正校验通过（未关闭校验）；解决 WebSocket 代理与客户端真实 IP 透传；MySQL 账号限定来源 IP、只授权本库，跨机连接按监听 / 认证 / 授权分层排查；ECS 安全组只开放 22、8443 | [`03-3`](docs/03-3-nginx-reverse-proxy.md)、[`03-4`](docs/03-4-https-git.md)、[`03-5`](docs/03-5-stage3-closeout.md)、[`02-4`](docs/02-4-mysql-cross-host.md) |
| 自动化部署与备份恢复 | Ansible Playbook 从本地控制机一键部署完整业务环境到 ECS（MySQL、Java、Tomcat、Nginx，证书按清单 IP 自动签发），恢复剧本导入备份数据；重复执行 `changed=0`，密码放不入库的变量文件。Shell 备份脚本由 cron 每天运行，取得一致的数据库与文件备份，防重复执行、失败自动拉起服务、保留 7 份；删除数据、配置、密钥、账号后原地恢复验证通过 | [`ansible/`](ansible/)、[`scripts/`](scripts/)、[`05-1`](docs/05-1-backup-manual.md)、[`05-2`](docs/05-2-restore-in-place.md)、[`05-3`](docs/05-3-backup-script.md) |
| 监控告警与排障闭环 | Prometheus + Grafana + node_exporter + blackbox_exporter，覆盖主机存活、磁盘 / 内存 / CPU 阈值，以及 Gitea 与若依的 HTTPS 可用性探测，邮件告警均经真实触发验证；11 项开机巡检脚本核验服务、容器、数据库、HTTPS、业务页面与证书有效期；定位并处理 Nginx 502、跨节点数据库连接异常、Redis 认证失败、容器配置错误重启循环等故障，整理部署与故障案例文档 | [`05-4`](docs/05-4-check-script.md)、[`05-5`](docs/05-5-monitoring-alert.md)、[`06-2`](docs/06-2-fault-cases.md)、[`06-3`](docs/06-3-deployment.md) |

## 部分实测数据（实验测量，非生产承诺）

- 备份脚本停服时间约 2 秒；每份备份约 840 KB（数据库导出 154K + 文件包 683K）
- 原地恢复：数据与配置恢复到服务启动约 45 分钟（含中途返工，不是熟练操作时间）
- 告警：停止 VM-B 的 node_exporter 后约 2～3 分钟收到告警邮件（持续 1 分钟才触发）
- 网站探测：blackbox 访问一次 Gitea 首页约 65 毫秒（单次测量），探测超时设为 5 秒

## 仓库结构

| 路径 | 内容 |
|---|---|
| [`docs/06-3-deployment.md`](docs/06-3-deployment.md) | **部署文档**：从空机器按顺序部署整套环境 |
| [`docs/06-2-fault-cases.md`](docs/06-2-fault-cases.md) | **故障案例**：现象、证据、检查顺序、根因、修复、复验 |
| `docs/` 其余文件 | 各单元的实施与验证记录（编号对应阶段与单元） |
| `configs/vm-a/`、`configs/vm-b/` | 实际运行配置的副本：Compose、Nginx、systemd、MySQL、Prometheus、cron、logrotate；`.env.example` 只含占位值 |
| `scripts/` | 备份脚本、巡检脚本 |
| `ansible/` | 部署到 ECS 的清单、主剧本、恢复剧本；`secrets.example.yml` 只含占位值 |
| `sql/` | 建库建账号、基础 SQL 练习 |
| `certs/` | 实验 CA 证书（公开部分）与证书扩展清单；私钥不在仓库 |
| [`PROJECT_STATUS.md`](PROJECT_STATUS.md) | 各单元结果、关键决定与遗留问题 |
