# 05-5｜Prometheus + Grafana 监控与告警

- 日期：2026-11-13 至 2026-11-14（北京时间）；VM 日志时间为 UTC（两台 VM 时区 `Etc/UTC`），Grafana 网页显示的是浏览器所在的北京时间
- 环境：VM-A `gitea-app-01`（192.168.249.10）、VM-B `gitea-db-01`（192.168.249.20），Ubuntu Server 26.04.1 LTS
- “已确认”表示实际操作并核对了结果；带输出的证据来自截图

本单元部署 node_exporter + Prometheus + Grafana，采集两台 VM 的关键指标，配置一条 Grafana 告警和一个邮件联系点，真实触发一次故障，确认收到告警邮件，再恢复并收到恢复邮件（大纲 4.4）。不部署独立的 Alertmanager，Shell 脚本不负责发通知。

## 1. 架构

```
node_exporter（VM-A、VM-B 各一个，9100）
        ↓ 每 15 秒被抓取一次
Prometheus（VM-A 容器，保存数据）
        ↓ 查询
Grafana（VM-A 容器，画图、每 30 秒评估告警）
        ↓ SMTP（smtp.163.com:465）
本人 163 邮箱（发给自己）
```

| 组件 | 位置 | 运行方式 | 版本 | 端口 |
|---|---|---|---|---|
| node_exporter | VM-A、VM-B | apt 包 `prometheus-node-exporter`，systemd 服务同名 | 1.10.2-1（Ubuntu 源） | `[::]:9100`（所有地址） |
| Prometheus | VM-A | Docker Compose，项目目录 `/opt/monitoring` | `prom/prometheus:v3.13.3` | `127.0.0.1:9090` |
| Grafana | VM-A | 同上 | `grafana/grafana:13.3.0` | `192.168.249.10:3001`（容器内 3000） |

## 2. 方案决定

- **安装方式：混合**。node_exporter 要读取宿主机本身的数据，直接用 apt 装在宿主机上最简单，不需要给容器配置 `/proc`、`/sys` 挂载；Prometheus 与 Grafana 用 Compose，版本写死，不额外添加 Grafana 的第三方 apt 源
- **监控范围：两台 VM 都监控**，体现跨机采集
- **告警指标：`up{job="node"}` 小于 1，持续 1 分钟**。`up` 是 Prometheus 为每个抓取目标自动生成的指标，抓取成功为 1、失败为 0。停掉 VM-B 的 node_exporter 即可安全触发，不影响 Gitea 与 MySQL
- **版本**：Prometheus 选 3.13 系列（支持期到 2027-07），没有选安全支持期到 2026-11-06 就结束的 3.15；Grafana 选 13.3.0
- **通知渠道：163 邮箱发给自己**（本人选择）。Grafana 发信用“用户名 + 密码”登录 SMTP 服务器；个人 Outlook 账号已于 2024-09-16 关闭这种登录方式，只能当收件人，所以发件人用 163 邮箱 + SMTP 授权码
- **数据用命名卷**：Prometheus 与 Grafana 镜像在容器内不以 zheng（UID 1000）运行，直接挂载宿主机目录容易没有写权限，改用 Docker 管理的命名卷 `prometheus-data`、`grafana-data`
- **Prometheus 抓取 VM-A 用 `192.168.249.10:9100`，不用 `127.0.0.1`**：Prometheus 在容器里，容器内的 127.0.0.1 是容器自己
- **Grafana 连接 Prometheus 用 `http://prometheus:9090`**：同一 Compose 项目的容器之间用服务名访问（与 Gitea 用 `redis:6379` 连接 Redis 相同）

## 3. 交付文件

| 仓库文件 | VM-A 实际位置 | 作用 |
|---|---|---|
| `configs/vm-a/monitoring/compose.yaml` | `/opt/monitoring/compose.yaml` | Prometheus 与 Grafana 两个服务；SMTP 设置用 `GF_SMTP_*` 环境变量 |
| `configs/vm-a/monitoring/prometheus.yml` | `/opt/monitoring/prometheus.yml` | 抓取间隔 15s，任务 `node`，两个目标 |
| `configs/vm-a/monitoring/.env.example` | `/opt/monitoring/.env`（600，不进仓库） | `SMTP_USER`（163 邮箱地址，2026-11-19 从 compose 移入）、`SMTP_PASSWORD`（163 授权码） |

`/opt/monitoring` 目录 owner 为 `zheng:zheng`（与 `/opt/gitea` 一致）。

Grafana 中在网页上建立、保存在 `grafana-data` 卷里的对象：

- 数据源：Prometheus，URL `http://prometheus:9090`，Save & test 成功
- 仪表盘：从 grafana.com 导入编号 1860 “Node Exporter Full”，两台 VM 的 CPU、内存、磁盘、网络均有数据（已确认）
- 联系点：`163-email`，Integration 为 Email，收件人为本人 163 邮箱
- 告警规则：`NodeDown`，见第 4 节

## 4. 告警规则 NodeDown

| 项 | 值 |
|---|---|
| 类型 | Grafana-managed alert rule |
| 查询 A | 数据源 Prometheus，`up{job="node"}`，结果为两条序列（每台 VM 一条） |
| 条件 C | Threshold：Input A **Is below 1** |
| 文件夹 / 评估组 | `gitea-lab` / `node`，评估间隔 30s |
| Pending period | 1m（条件连续成立 1 分钟才 Firing） |
| Keep firing for | 0s |
| 无数据 / 执行错误 | NoData / Error（默认值，未修改） |
| 联系点 | `163-email` |

三个时间的区别：Prometheus 每 15 秒抓一次数据；Grafana 每 30 秒评估一次规则；条件要连续保持 1 分钟才告警。从停掉服务到收到邮件，实测约 2～3 分钟（已确认，未精确计时）。

## 5. 验证与证据

| 验收项（大纲 4.4） | 结果 |
|---|---|
| 两台 VM 的 node_exporter 运行并开机自启 | VM-A：`active (running)`、`enabled`，日志 `Listening on address=[::]:9100`（2026-11-13 01:29:43 UTC 启动，截图）；VM-B 同样安装并运行（已确认） |
| Prometheus 两个目标都在线 | Grafana 查询 `up{job="node"}` 两条序列值均为 1（截图） |
| Grafana 连上 Prometheus，面板显示关键指标 | 数据源测试成功；1860 仪表盘两台 VM 均有数据（已确认） |
| 联系点测试邮件 | 2026-11-14 09:34（北京时间）收到 `[FIRING:1] TestAlert Grafana`，发件人与收件人均为本人 163 邮箱，页脚 `Sent by Grafana v13.3.0`（截图）。收到两封是因为测试按钮点了两次 |
| 告警规则保存并关联联系点 | 规则页显示 `Notifications are delivered to 163-email`、`Every 30s`、Pending 1m、`Is below 1`、两条序列 Normal（截图） |
| 真实触发 | VM-B 执行 `sudo systemctl stop prometheus-node-exporter` 后收到 NodeDown 告警邮件（已确认） |
| 恢复 | VM-B 执行 `sudo systemctl start prometheus-node-exporter` 后收到恢复邮件（已确认） |
| 重启后自动恢复 | VM-A `sudo reboot` 后 `prometheus`、`grafana` 容器为 Up，告警规则仍在且两条序列为 Normal（已确认） |

### 5.1 配置中发现的问题：告警条件写反

第一次保存规则时，阈值保留了 Grafana 默认的 **Is above 0**。两台 VM 的 `up` 都是 1，1 > 0，规则预览中两条序列都显示 Firing——即**正常状态反而触发告警**。规则当时刚保存、尚未评估，状态仍为 Normal，未发出误报邮件。改为 **Is below 1** 后两条均为 Normal（09:48:24 保存）。教训：配完告警先看预览结果，再做真实触发。

## 6. 单元期间的真实故障：VM-A 无响应（阶段 6 故障案例素材）

- **现象**：2026-11-13 两台 VM 从挂起状态恢复后，Windows 上 `ssh zheng@192.168.249.10` 报 `Connection timed out`
- **分层排查**：
  1. 对照：VM-B 可以 SSH 登录 → Windows、VMnet8、SSH 客户端正常，问题在 VM-A
  2. 网络层：Windows `ping 192.168.249.10` 失败
  3. 控制台：VM-A 控制台不断打印内核警告 `rcu: INFO: rcu_preempt detected stalls on CPUs/tasks`、`rcu_preempt kthread starved for 59998 jiffies`（开机计时约 9004 秒，截图）——内核长时间分不到 CPU，网络协议栈无法处理数据包，所以表现为超时而不是 `Connection refused`
  4. 宿主机：任务管理器 CPU 4%，**内存 14.7/15.7 GB（94%）**（截图）。两台 VM 共占约 6 GB，进程列表看不到 VM 内存
- **处理**：VMware `VM → Power → Reset` 强制重启。刚重启时 SSH 仍超时（开机未完成）；随后控制台登录正常，`ens33` 为 `192.168.249.10/24`，ping 与 SSH 恢复（已确认）
- **事后取证**：
  - `journalctl -b -1 -k | grep -i stall` 无结果：卡死期间内核警告只打印到控制台，没来得及写盘，Reset 后丢失。**控制台截图是唯一直接证据**
  - `journalctl -b -1 -n 5`：上一次开机的最后一条日志为 `Nov 12 17:30:19`（UTC），即前一天挂起的时间；上一次开机时间为 `Nov 12 15:10:38`（05-4 测试重启）。恢复挂起后没有任何日志写入
- **结论（推断）**：VM 挂起后恢复（内存整体读回、时间跳变），叠加宿主机内存只剩约 5%，导致 VM-A 内核卡死。证据链完整，但没有在宿主机侧直接观测到 VM 被换页
- **预防**：学完在 VM 内执行 `sudo poweroff` 正常关机，不再挂起；开 VM 时关闭不用的大程序
- 排查中的错误：第一次用 `grep -i rcu` 过滤，只得到开机时的正常 RCU 信息，换成 `stall` 后才对准

## 7. 限制与遗留

- **Grafana 内的对象没有备份**：数据源、仪表盘、联系点、告警规则都存在 `grafana-data` 卷里，不在 05-3 备份脚本范围内，仓库里只有本文档的文字记录。可以从 Grafana 导出告警规则 YAML 放进仓库（未做）
- Prometheus 历史数据不备份（可重新采集）
- VM-A 自己（Prometheus、Grafana 所在机器）宕机时无法告警：监控与被监控在同一台机器上，实验简化
- 告警只覆盖“目标掉线”，没有 CPU、内存、磁盘阈值告警；VM-B 关机而 VM-A 开机时这条告警会触发（真实情况，不是误报）
- Grafana 用 HTTP 直接暴露在 `192.168.249.10:3001`，没有经过 Nginx/HTTPS；admin 密码不记录在仓库
- node_exporter 的 9100 端口对局域网开放且无认证；VM-B 防火墙状态仍未检查
- `prometheus.yml` 目标写死 IP（`static_configs`）
- 告警邮件的具体收到时间未记录；从故障到通知的耗时只是粗略观察
- 顺带发现：VM-A 的 `chronyd` 连接 `198.18.0.x:4460` 做时间同步失败（TLS 握手失败）。`198.18.0.0/15` 不是正常的公网地址，说明对时流量被宿主机网络环境改写，未处理
