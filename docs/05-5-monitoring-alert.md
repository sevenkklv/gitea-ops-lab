# 05-5｜Prometheus + Grafana 监控与告警

- 环境：VM-A `gitea-app-01`（192.168.249.10）、VM-B `gitea-db-01`（192.168.249.20），Ubuntu Server 26.04.1 LTS
- 两台 VM 时区为 `Etc/UTC`，日志时间为 UTC；Grafana 网页显示浏览器所在时区的时间
- “已确认”表示实际操作并核对了结果；带输出的证据来自截图

本单元部署 node_exporter + Prometheus + Grafana + blackbox_exporter，采集两台 VM 的关键指标并从用户角度探测 Gitea 网站，配置 5 条 Grafana 告警和一个邮件联系点，对机器掉线、磁盘阈值、网站不可用分别做真实触发，确认收到告警邮件和恢复邮件。不部署独立的 Alertmanager，Shell 脚本不负责发通知。

## 1. 架构

```
node_exporter（VM-A、VM-B 各一个，9100）      blackbox_exporter（VM-A 容器，9115）
        │                                          │ 被叫一次就访问一次 https://192.168.249.10/
        └──────────── 每 15 秒被抓取一次 ────────────┘
                           ↓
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
| blackbox_exporter | VM-A | 同上 | `prom/blackbox-exporter:v0.29.1` | 不发布端口，Compose 网络内 `blackbox:9115` |

两类监控的分工：

- **node_exporter（白盒）**：在机器内部读取 CPU、内存、磁盘等数据，回答“机器怎么样”
- **blackbox_exporter（黑盒）**：像用户一样从外部访问网站，只看能不能打开，回答“网站能不能用”。Gitea 容器停止时机器仍然正常，只有这一类能发现

## 2. 方案决定

- **安装方式：混合**。node_exporter 要读取宿主机本身的数据，直接用 apt 装在宿主机上最简单，不需要给容器配置 `/proc`、`/sys` 挂载；Prometheus、Grafana、blackbox_exporter 用 Compose，版本写死。blackbox 只发 HTTP 请求、不读宿主机数据，放进容器没有限制
- **监控范围：两台 VM 都监控**，体现跨机采集；网站探测目标为 Gitea 的 HTTPS 地址 `https://192.168.249.10/`，走完整的 Nginx → Gitea 链路
- **版本**：Prometheus 选 3.13 系列（支持期到 2027-07）；Grafana 选 13.3.0；blackbox_exporter 选官方最新正式版 v0.29.1
- **通知渠道：163 邮箱发给自己**（本人选择）。Grafana 发信用“用户名 + 密码”登录 SMTP 服务器；个人 Outlook 账号已关闭这种登录方式，只能当收件人，所以发件人用 163 邮箱 + SMTP 授权码
- **数据用命名卷**：Prometheus 与 Grafana 镜像在容器内不以 zheng（UID 1000）运行，直接挂载宿主机目录容易没有写权限，改用 Docker 管理的命名卷 `prometheus-data`、`grafana-data`。blackbox 不保存数据，不需要卷
- **Prometheus 抓取 VM-A 用 `192.168.249.10:9100`，不用 `127.0.0.1`**：Prometheus 在容器里，容器内的 127.0.0.1 是容器自己
- **容器之间用服务名访问**：Grafana 连接 Prometheus 用 `http://prometheus:9090`，Prometheus 连接 blackbox 用 `blackbox:9115`（与 Gitea 用 `redis:6379` 连接 Redis 相同）。blackbox 因此不需要发布端口
- **证书校验不关闭**：Gitea 证书由实验 CA 签发，blackbox 默认不信任。做法与巡检脚本里 `curl --cacert` 相同：把实验 CA 证书交给 blackbox（`ca_file`），不使用跳过校验的选项。这样证书过期或被替换时探测会失败
- **只给 blackbox 公开的 CA 证书**：VM-A 上 `/home/zheng/lab-ca/` 同时存放 CA 证书 `ca.crt` 和 CA 私钥 `ca.key`。只把 `ca.crt` 复制到 `/opt/monitoring/` 并只读挂载，CA 私钥不进入任何容器

## 3. 交付文件

| 仓库文件 | VM-A 实际位置 | 挂载到容器内 | 作用 |
|---|---|---|---|
| `configs/vm-a/monitoring/compose.yaml` | `/opt/monitoring/compose.yaml` | 不挂载 | Prometheus、Grafana、blackbox 三个服务；SMTP 设置用 `GF_SMTP_*` 环境变量 |
| `configs/vm-a/monitoring/prometheus.yml` | `/opt/monitoring/prometheus.yml` | prometheus：`/etc/prometheus/prometheus.yml`（只读） | 抓取间隔 15s；任务 `node`（两台 VM 的 9100）、任务 `blackbox`（探测 Gitea） |
| `configs/vm-a/monitoring/blackbox.yml` | `/opt/monitoring/blackbox.yml` | blackbox：`/etc/blackbox_exporter/config.yml`（只读） | 模块 `http_2xx`：HTTP 探测、超时 5s、用实验 CA 校验证书 |
| `certs/ca.crt` | `/opt/monitoring/ca.crt`（从 `/home/zheng/lab-ca/ca.crt` 复制） | blackbox：`/etc/blackbox_exporter/ca.crt`（只读） | 实验 CA 证书（公开部分） |
| `configs/vm-a/monitoring/.env.example` | `/opt/monitoring/.env`（600，不进仓库） | 不挂载，由 Compose 读取 | `SMTP_USER`（163 邮箱地址，`GF_SMTP_USER` 与 `GF_SMTP_FROM_ADDRESS` 都引用它）、`SMTP_PASSWORD`（163 授权码） |

`/opt/monitoring` 目录 owner 为 `zheng:zheng`（与 `/opt/gitea` 一致）。挂载不是复制：修改 VM-A 上的文件，容器内立即可见。修改 `compose.yaml` 用 `docker compose up -d` 重建容器；修改 `prometheus.yml` 先用 `docker exec prometheus promtool check config /etc/prometheus/prometheus.yml` 检查，再 `docker compose restart prometheus` 让程序重新读取。修改 `compose.yaml` 前用 `docker compose config --quiet` 检查格式（不加 `--quiet` 会把 `.env` 中的授权码打印出来）。

Grafana 中在网页上建立、保存在 `grafana-data` 卷里的对象：

- 数据源：Prometheus，URL `http://prometheus:9090`，Save & test 成功
- 仪表盘：从 grafana.com 导入编号 1860 “Node Exporter Full”，两台 VM 的 CPU、内存、磁盘、网络均有数据（已确认）
- 联系点：`163-email`，Integration 为 Email，收件人为本人 163 邮箱
- 告警规则：5 条，见第 5 节

## 4. 网站探测的工作方式

blackbox 平时不做任何事。Prometheus 每 15 秒访问一次：

```
http://blackbox:9115/probe?module=http_2xx&target=https://192.168.249.10/
```

blackbox 收到后当场用模块 `http_2xx` 访问一次目标，把结果作为指标交回。主要指标：

- `probe_success`：成功为 1，失败为 0。连不上、超时、证书校验失败、状态码不是 2xx（如 Nginx 的 502）都算失败
- `probe_http_status_code`、`probe_duration_seconds`、`probe_ssl_earliest_cert_expiry`（证书到期时间戳）

Prometheus 任务 `blackbox` 的写法：

- `metrics_path: /probe`、`params.module: [http_2xx]`
- `static_configs.targets` 写**被测网址**；要增加探测目标，只在这里加一项
- `relabel_configs` 三条（官方固定写法）：把目标放进 `target` 参数；`instance` 标签改为被测网址；实际连接地址改为 `blackbox:9115`

两个指标要区分：`up{job="blackbox"}` 表示 Prometheus 能否联系上 blackbox 本身；`probe_success` 表示网站是否正常。Gitea 停止时前者仍为 1，后者为 0；blackbox 容器停止时前者为 0，后者没有数据。

## 5. 告警规则

5 条规则均为 Grafana-managed alert rule，放在文件夹 `gitea-lab`，联系点 `163-email`；无数据 / 执行错误的处理保持默认（NoData / Error），Keep firing for 0s。

| 规则 | 类型 | 查询与条件 | 评估组（间隔） | Pending period |
|---|---|---|---|---|
| `NodeDown` | 存活 | `up{job="node"}` **Is below 1** | `node`（30s） | 1m |
| `DiskUsageHigh` | 阈值 | 根分区使用率 > 80% | `node`（30s） | 5m |
| `MemoryUsageHigh` | 阈值 | 内存使用率 > 90% | `node`（30s） | 5m |
| `CPUUsageHigh` | 阈值 | CPU 使用率 > 80% | `node`（30s） | 10m |
| `SiteDown` | 网站可用性 | `probe_success{job="blackbox"}` **Is below 1** | `site`（30s） | 1m |

- 存活类与阈值类的区别：存活类看“抓不抓得到”（`up`），阈值类看“抓到了但是否超标”
- 磁盘、内存使用率用 `1 - 可用 / 总量` 计算；CPU 的累计计数器用 `rate(...[5m])` 换算成使用率后按 `instance` 取平均
- CPU 的持续时间设为 10 分钟：CPU 短时冲高很常见，持续时间太短容易误报
- `SiteDown` 单独放在评估组 `site`，与机器类告警分开管理

三个时间的区别：Prometheus 每 15 秒抓一次数据；Grafana 每 30 秒评估一次规则；条件要连续保持 Pending period 才告警。以 NodeDown 和 SiteDown 为例，从故障到收到邮件约 2～3 分钟（已确认，未精确计时）。

## 6. 验证与证据

| 验收项 | 结果 |
|---|---|
| 两台 VM 的 node_exporter 运行并开机自启 | VM-A：`active (running)`、`enabled`，日志 `Listening on address=[::]:9100`（截图）；VM-B 同样安装并运行（已确认） |
| Prometheus 节点目标在线 | Grafana 查询 `up{job="node"}` 两条序列值均为 1（截图） |
| Grafana 连上 Prometheus，面板显示关键指标 | 数据源测试成功；1860 仪表盘两台 VM 均有数据（已确认） |
| 联系点测试邮件 | 收到 `[FIRING:1] TestAlert Grafana`，发件人与收件人均为本人 163 邮箱，页脚 `Sent by Grafana v13.3.0`（截图）。收到两封是因为测试按钮点了两次 |
| NodeDown 真实触发与恢复 | VM-B 执行 `sudo systemctl stop prometheus-node-exporter` 后收到告警邮件；`start` 后收到恢复邮件（已确认） |
| DiskUsageHigh 真实触发与恢复 | 阈值临时改为 35%，收到告警邮件；改回 80% 后收到恢复邮件（已确认） |
| blackbox 启动 | `docker compose config --quiet` 无输出；容器日志有 `Loaded config file`、`Listening on address=[::]:9115`（截图） |
| 手动探测 | 在 VM-A 上用 curl 请求 blackbox 的 `/probe`：`probe_success 1`、`probe_http_status_code 200`、耗时约 65 毫秒、证书签发者 `CN=gitea-ops-lab Lab CA`、`probe_ssl_earliest_cert_expiry` 换算为 `gitea.crt` 的到期日、TLS 1.3（截图） |
| Prometheus 抓取 blackbox | `promtool check config` 通过；Grafana 查询 `probe_success` 一条序列，值为 1，标签 `instance="https://192.168.249.10/"`、`job="blackbox"`（截图） |
| SiteDown 真实触发 | VM-A `/opt/gitea` 下 `sudo docker compose stop gitea`：浏览器 502，SiteDown 进入 Pending 后 Firing，收到告警邮件；NodeDown 保持 Normal（已确认） |
| SiteDown 恢复 | `sudo docker compose start gitea` 后网站恢复，SiteDown 回到 Normal（已确认） |
| 重启后自动恢复 | VM-A `sudo reboot` 后监控容器为 Up，告警规则仍在且为 Normal（已确认） |

### 6.1 配置中发现的问题：告警条件写反

第一次保存 NodeDown 时，阈值保留了 Grafana 默认的 **Is above 0**。两台 VM 的 `up` 都是 1，1 > 0，规则预览中两条序列都显示 Firing——即**正常状态反而触发告警**。规则刚保存、尚未评估，未发出误报邮件。改为 **Is below 1** 后两条均为 Normal。教训：配完告警先看预览结果，再做真实触发。

### 6.2 手动探测时的排查：`wget: bad address`

- **现象**：在 prometheus 容器内执行 `docker exec prometheus wget -qO- 'http://blackbox:9115/probe?...'`，报 `wget: bad address 'blackbox:9115'`，请求没有发出
- **两种可能**：blackbox 与 prometheus 不在同一网络；或镜像内的 wget 本身不能解析名字
- **对照**：同样用 wget 访问一定可达的 `grafana:3000`，同样报 `bad address`；`docker network inspect monitoring_default` 显示 grafana、prometheus、blackbox 三个容器都在该网络中
- **结论**：问题在 prometheus 镜像内的精简版 wget，与网络和 blackbox 无关。Grafana 一直能用 `http://prometheus:9090` 连接 Prometheus，说明 Docker 的名字解析正常；Prometheus 程序抓取时不使用这个 wget
- **处理**：在 VM-A 宿主机上用 curl 直接访问 blackbox 的容器 IP 完成手动探测。容器 IP 重建后可能变化，只用于临时测试，正式配置一律用服务名
- 另一个操作要点：带 `&` 的地址必须加引号，否则 shell 会在 `&` 处把命令切开并放到后台运行

## 7. 实施期间的真实故障：VM-A 无响应（阶段 6 故障案例素材）

- **现象**：两台 VM 从挂起状态恢复后，Windows 上 `ssh zheng@192.168.249.10` 报 `Connection timed out`
- **分层排查**：
  1. 对照：VM-B 可以 SSH 登录 → Windows、VMnet8、SSH 客户端正常，问题在 VM-A
  2. 网络层：Windows `ping 192.168.249.10` 失败
  3. 控制台：VM-A 控制台不断打印内核警告 `rcu: INFO: rcu_preempt detected stalls on CPUs/tasks`、`rcu_preempt kthread starved for 59998 jiffies`（截图）——内核长时间分不到 CPU，网络协议栈无法处理数据包，所以表现为超时而不是 `Connection refused`
  4. 宿主机：任务管理器 CPU 4%，**内存 14.7/15.7 GB（94%）**（截图）。两台 VM 共占约 6 GB，进程列表看不到 VM 内存
- **处理**：VMware `VM → Power → Reset` 强制重启。刚重启时 SSH 仍超时（开机未完成）；随后控制台登录正常，`ens33` 为 `192.168.249.10/24`，ping 与 SSH 恢复（已确认）
- **事后取证**：
  - `journalctl -b -1 -k | grep -i stall` 无结果：卡死期间内核警告只打印到控制台，没来得及写盘，Reset 后丢失。**控制台截图是唯一直接证据**
  - `journalctl -b -1 -n 5`：上一次开机的最后一条日志正是挂起的时间，恢复挂起后没有任何日志写入
- **结论（推断）**：VM 挂起后恢复（内存整体读回、时间跳变），叠加宿主机内存只剩约 5%，导致 VM-A 内核卡死。证据链完整，但没有在宿主机侧直接观测到 VM 被换页
- **预防**：在 VM 内执行 `sudo poweroff` 正常关机，不再挂起；开 VM 时关闭不用的大程序
- 排查中的错误：第一次用 `grep -i rcu` 过滤，只得到开机时的正常 RCU 信息，换成 `stall` 后才对准

## 8. 限制与遗留

- **Grafana 内的对象没有备份**：数据源、仪表盘、联系点、5 条告警规则都存在 `grafana-data` 卷里，不在 05-3 备份脚本范围内，仓库里只有本文档的文字记录。可以从 Grafana 导出告警规则 YAML 放进仓库（未做）
- Prometheus 历史数据不备份（可重新采集）
- 监控与被监控在同一台机器上：VM-A 宕机时无法告警；网站探测也从 VM-A 自己发起，不能代表外部用户的网络视角
- VM-B 关机而 VM-A 开机时 NodeDown 会触发（真实情况，不是误报）
- blackbox 容器以 root 运行（官方镜像未指定用户），可在 compose 中改为普通用户（未做）
- Grafana 用 HTTP 直接暴露在 `192.168.249.10:3001`，没有经过 Nginx/HTTPS；admin 密码不记录在仓库
- node_exporter 的 9100 端口对局域网开放且无认证；VM-B 防火墙状态仍未检查
- `prometheus.yml` 目标写死 IP（`static_configs`）
- 告警邮件的具体收到时间未记录；从故障到通知的耗时只是粗略观察
