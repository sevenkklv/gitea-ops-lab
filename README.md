# 基于 Gitea 的代码托管服务部署与运维实践

个人运维实践项目：在两台 VMware Ubuntu Server 虚拟机上部署并维护开源代码托管服务 Gitea，完成数据库、反向代理、HTTPS、缓存、备份恢复、巡检、监控告警和故障排查。

> 这是个人实验环境，不是生产系统，没有真实用户和可用性指标。Gitea 是被运维的软件，本人不开发它的代码。

## 架构

```
Windows（浏览器、Git，信任实验 CA）
   │ https://192.168.249.10/
   ▼
VM-A 192.168.249.10  Ubuntu Server 26.04.1
   Nginx 1.28（反向代理 + TLS）:80 → 301 → :443
     └→ 127.0.0.1:3000
   Docker Compose：Gitea 28.1.0 + Redis 8.10（缓存，不对外发布端口）
   Docker Compose：Prometheus 3.13 + Grafana 13.3（监控与邮件告警）
   node_exporter、备份脚本、巡检脚本（cron）
        │ 3306（只允许 VM-A 来源的应用账号）
        ▼
VM-B 192.168.249.20  Ubuntu Server 26.04.1
   MySQL 8.4（systemd）、node_exporter
```

## 做了什么

| 方面 | 内容 | 详细记录 |
|---|---|---|
| 数据库 | MySQL 原生安装，开放内网监听，Gitea 专用库与最小权限账号（来源限定为 VM-A），按网络 / 监听 / 认证 / 授权四层排查跨机连接 | [`02-4`](docs/02-4-mysql-cross-host.md)、[`sql/`](sql/) |
| 应用容器化 | Compose 部署 Gitea，数据持久化，端口只绑定本机，密码放 `.env` 不进仓库 | [`compose.yaml`](configs/vm-a/gitea/compose.yaml) |
| 反向代理与 HTTPS | Nginx 反向代理、HTTP 跳转 HTTPS；自建实验 CA 签发证书，客户端真正信任（未关闭校验）；修复 WebSocket 与真实 IP 问题 | [`03-3`](docs/03-3-nginx-reverse-proxy.md)、[`03-4`](docs/03-4-https-git.md)、[`03-5`](docs/03-5-stage3-closeout.md) |
| 缓存 | Redis 作为 Gitea 缓存后端，开启认证、关闭持久化，验证真实调用与停机影响 | [`04-1`](docs/04-1-redis-cache.md) |
| 备份与恢复 | 维护窗口内取得匹配的数据库与文件备份；删除数据、配置、密钥、账号后**原地恢复**，核对用户、权限、提交、工单、附件并成功 push | [`05-1`](docs/05-1-backup-manual.md)、[`05-2`](docs/05-2-restore-in-place.md) |
| 自动化 | 备份脚本（cron 每天、保留 7 份、每步检查退出码、防重复运行）；开机巡检脚本（磁盘、服务、容器、MySQL、HTTPS、业务可读、证书有效期共 9 项） | [`scripts/`](scripts/)、[`05-3`](docs/05-3-backup-script.md)、[`05-4`](docs/05-4-check-script.md) |
| 监控告警 | node_exporter + Prometheus + Grafana；“目标掉线”告警规则，邮件联系点；真实触发并收到告警与恢复邮件 | [`05-5`](docs/05-5-monitoring-alert.md)、[`configs/vm-a/monitoring/`](configs/vm-a/monitoring/) |
| 故障排查 | Nginx 502、MySQL 2003/1045/1044、目录权限、容器配置错误重启循环、Redis 停止与认证失败，以及三个实施中真实遇到的问题 | [`06-2 故障案例`](docs/06-2-fault-cases.md) |

## 部分实测数据（实验测量，非生产承诺）

- 备份脚本停服时间约 2 秒；每份备份约 840 KB（数据库导出 154K + 文件包 683K）
- 原地恢复：数据与配置恢复到服务启动约 45 分钟（含中途返工，不是熟练操作时间）
- 告警：停止 VM-B 的 node_exporter 后约 2～3 分钟收到告警邮件（持续 1 分钟才触发）

## 仓库结构

| 路径 | 内容 |
|---|---|
| [`docs/06-3-deployment.md`](docs/06-3-deployment.md) | **部署文档**：从空机器按顺序部署整套环境 |
| [`docs/06-2-fault-cases.md`](docs/06-2-fault-cases.md) | **故障案例**：现象、证据、检查顺序、根因、修复、复验 |
| `docs/` 其余文件 | 各单元的实施与验证记录（编号对应阶段与单元） |
| `configs/vm-a/`、`configs/vm-b/` | 实际运行配置的副本：Compose、Nginx、MySQL、Prometheus、cron、logrotate；`.env.example` 只含占位值 |
| `scripts/` | 备份脚本、巡检脚本 |
| `sql/` | 建库建账号、基础 SQL 练习 |
| `certs/` | 实验 CA 证书（公开部分）与证书扩展清单；私钥不在仓库 |
| [`PROJECT_STATUS.md`](PROJECT_STATUS.md) | 各单元结果、关键决定与遗留问题 |

## 没有做 / 限制

- 恢复只在原地进行（软件层未重装），**没有做过干净环境恢复**；部署文档未在全新环境中完整复现
- Git SSH 访问链路未配置，只验证了 HTTPS 读写
- 监控与被监控同在 VM-A，VM-A 宕机时无法告警；只有一条告警规则；Grafana 未经 HTTPS
- 备份只在同一台宿主机上有副本，不是异地容灾
- CA 私钥与服务器同机、无口令（实验简化）
- 未做：高可用、MySQL 复制、Kubernetes、CI/CD、云服务器部署、版本升级与回退
