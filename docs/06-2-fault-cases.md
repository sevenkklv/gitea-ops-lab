# 故障案例

- 范围：大纲“故障案例”要求的五类基础故障各一份真实记录，另附三个实施过程中真实遇到的补充案例
- 环境：VM-A `gitea-app-01`（192.168.249.10，Nginx、Compose 项目 `gitea` 与 `monitoring`）、VM-B `gitea-db-01`（192.168.249.20，MySQL 8.4.11），时区均为 UTC
- 性质：标注“演练”的是人为制造的故障；标注“真实”的是操作中实际发生的问题。所有证据来自当时的终端输出或截图，原始记录见各案例的“来源”

## 索引

| 编号 | 类别 | 案例 | 性质 | 关键证据 | 来源 |
|---|---|---|---|---|---|
| 1 | Nginx 上游故障 | 停止 Gitea 容器 → 502 | 演练 | Nginx `error.log`：`connect() failed (111: Connection refused)` | `docs/03-3-nginx-reverse-proxy.md` 第 8 节 |
| 2 | MySQL 网络／认证／权限 | 跨机连接按层报错 2003 / 1045 / 1044 | 真实 + 演练 | 三个 MySQL 错误码与 `ss` 输出 | `docs/02-4-mysql-cross-host.md` |
| 3 | Linux 目录权限 | 备份时 tar 未加 sudo，部分文件没打包 | 真实 | `tar: ... Cannot open: Permission denied` | `docs/05-1-backup-manual.md` 第 4 节 |
| 4 | 容器启动／挂载／配置 | Prometheus 配置冒号后缺空格 → 容器重启循环 | 演练 | `Restarting (2)`；日志 `line 2: cannot unmarshal !!str` | 本文（06-1） |
| 5 | Redis 连接／认证 | ① Redis 停止 → 仓库首页 500；② 缓存密码为空 → Gitea 起不来 | 演练 | ① `lookup redis ... server misbehaving`；② `[F] cache.Init failed: NOAUTH` | `docs/04-1-redis-cache.md` 第 5、6 节；本文（06-1） |
| 补 1 | 定时任务 | 巡检 cron 文件没建成，开机后不运行 | 真实 | `ls` 报文件不存在；`journalctl -u cron -b` 没有 `CMD` | `docs/05-4-check-script.md` 4.3 |
| 补 2 | 告警配置 | 告警条件写反，正常状态预览为 Firing | 真实 | 规则预览两条序列 Firing（`Is above 0`） | `docs/05-5-monitoring-alert.md` 5.1 |
| 补 3 | 主机资源 | VM 挂起恢复后 VM-A 内核卡死，SSH 超时 | 真实 | 控制台 `rcu_preempt detected stalls`；宿主机内存 94% | `docs/05-5-monitoring-alert.md` 第 6 节 |

---

## 案例 1｜Nginx 上游故障：502 Bad Gateway（演练，2026-10-18）

- **现象**：浏览器访问 `http://192.168.249.10/` 返回 `502 Bad Gateway`，页面底部显示 `nginx/1.28.3 (Ubuntu)`
- **影响**：整个 Gitea 网站不可用
- **证据**：`/var/log/nginx/error.log`

  ```
  2026/10/18 11:35:10 [error] 1479#1479: *3 connect() failed (111: Connection refused) while connecting to upstream, client: 192.168.249.1, server: 192.168.249.10, request: "GET / HTTP/1.1", upstream: "http://127.0.0.1:3000/", host: "192.168.249.10"
  ```

- **检查顺序**：
  1. 页面由 Nginx 返回（有 nginx 版本号）→ Nginx 本身在运行，问题在它后面的上游
  2. 错误日志：连接上游 `127.0.0.1:3000` 时 `111: Connection refused` → 这个地址没有程序在监听
  3. `docker ps`：gitea 容器已停止（制造故障时执行了 `sudo docker stop gitea`）
- **根因**：上游 Gitea 容器停止，`127.0.0.1:3000` 无人监听
- **修复**：启动 gitea 容器
- **复验**：浏览器恢复显示 Gitea 首页
- **要点**：Nginx 处理请求的错误在 `/var/log/nginx/error.log`，不在 `journalctl`；如果是 Nginx 本身停止，浏览器显示的是自己的“拒绝连接”页，而不是 502；错误码 111 与案例 2 的 `2003 (111)` 是同一类问题

## 案例 2｜MySQL：按层排查跨机连接（2026-10-13）

VM-A 用应用账号 `gitea` 连接 VM-B 的 MySQL，依次遇到三层报错：

| 层 | 现象（VM-A） | 证据 | 根因 | 修复 / 结论 |
|---|---|---|---|---|
| 监听（真实） | `ERROR 2003 (HY000): Can't connect to MySQL server on '192.168.249.20:3306' (111)` | VM-B `ss -tlnp` 只有 `127.0.0.1:3306` | MySQL 安装后默认只监听本机 | 新增 `/etc/mysql/mysql.conf.d/zz-gitea-lab.cnf`，`bind-address = 127.0.0.1,192.168.249.20`，重启后出现 `192.168.249.20:3306` |
| 认证（真实） | `ERROR 1045 (28000): Access denied for user 'gitea'@'192.168.249.10' (using password: YES)` | 来源地址已被识别为 192.168.249.10 | 手动输入的密码错误 | 改为粘贴密码后登录成功 |
| 授权（演练） | `USE practice;` → `ERROR 1044 (42000): Access denied ... to database 'practice'` | `SHOW DATABASES` 只看到 gitea 与两个系统 schema | 账号只被授予 `gitea.*` | 符合设计；对不存在的库同样返回 1044，不泄露库是否存在 |

- **影响**：在 Gitea 部署前发现，未影响业务
- **检查顺序**：报错码 → 判断层级 → 对应工具：网络（超时，`ping`）→ 监听（111，`systemctl status`、`ss -tlnp`、`bind-address`）→ 认证（1045，核对密码与 `mysql.user` 的 host）→ 授权（1044，`SHOW GRANTS`）
- **复验**：两端 `ss -tnp` 看到同一条连接：VM-A `192.168.249.10:49338` ↔ VM-B `192.168.249.20:3306`
- **要点**：ping 通不代表端口可达；MySQL 账号 = 用户名 + 来源地址

## 案例 3｜目录权限：备份时 tar 未加 sudo（真实，2026-10-26）

- **现象**：第一次维护窗口，在 VM-A 打包备份时输出：

  ```
  tar: /opt/gitea/data/ssh: Cannot open: Permission denied
  tar: /etc/nginx/ssl/gitea.key: Cannot open: Permission denied
  tar: Exiting with failure status due to previous errors
  ```

- **影响**：备份包缺少容器 SSH 主机密钥和 Nginx 私钥；用这份备份恢复会缺文件。维护窗口已经停服，这一轮备份全部作废
- **证据**：上面的报错；当时用 `tar -tzf | grep` 抽查 `.env`、`app.ini`、`ca.key` 三个文件都在，**抽查没能发现缺失**，因为这三个文件 zheng 本来就能读
- **根因**：`/opt/gitea/data/ssh`（容器生成，属 root）和 `/etc/nginx/ssl/gitea.key`（root，600）只有 root 能读，普通用户 zheng 运行的 tar 读不到
- **修复**：整对弃用（数据库导出与文件包必须是同一时刻），重新开一次维护窗口，用 `sudo tar` 打包，再把包 `chown` 给 zheng 以便 scp 拉取
- **复验**：第二次窗口 `sudo tar` 退出码 0，05-2 用这份备份原地恢复成功
- **要点**：判断备份是否成功要看命令的报错和退出码，抽查几个文件不够；这条教训直接用到了 05-3 备份脚本（每一步检查退出码）

## 案例 4｜容器配置错误：Prometheus 起不来（演练，2026-11-17）

- **制造方法**：备份 `/opt/monitoring/prometheus.yml` 后，把 `scrape_interval: 15s` 改为 `scrape_interval:15s`（冒号后缺空格，本人第一次写这份文件时犯过的错误），`sudo docker restart prometheus`
- **现象**：`sudo docker ps`

  ```
  97ba4999dd33   prom/prometheus:v3.13.3   "/bin/prometheus --c…"   4 days ago   Restarting (2) 4 seconds ago   prometheus
  ```

  容器以退出码 2 退出，`restart: always` 立即再拉起，又失败，形成重启循环
- **影响**：Prometheus 停止采集；Grafana 查询不到数据，发出数据源报错邮件（`DatasourceError`），回滚后收到恢复邮件（已确认）。Gitea 业务不受影响
- **证据**：`sudo docker logs --tail 20 prometheus`

  ```
  time=2026-11-17T12:55:44.817Z level=ERROR source=main.go:745 msg="Error loading config (--config.file=/etc/prometheus/prometheus.yml)" file=/etc/prometheus/prometheus.yml err="parsing YAML file /etc/prometheus/prometheus.yml: yaml: unmarshal errors:\n  line 2: cannot unmarshal !!str `scrape_...` into config.plain"
  ```

  之后每次重启都出现同一行（间隔逐渐拉长）
- **检查顺序**：
  1. `docker ps`：状态 `Restarting` → 容器启动后马上退出
  2. `docker logs`：加载配置失败，指向容器内 `/etc/prometheus/prometheus.yml` 第 2 行，内容被当成字符串（`!!str`）
  3. 容器内路径对应宿主机哪个文件：`sudo docker inspect prometheus` 的 Mounts，`Source` 为 `/opt/monitoring/prometheus.yml`，`Destination` 为 `/etc/prometheus/prometheus.yml`（与 `compose.yaml` 的挂载 `./prometheus.yml:/etc/prometheus/prometheus.yml:ro` 一致）
  4. 查看宿主机文件第 2 行：冒号后缺空格，YAML 把整行当成一个字符串，而不是“键: 值”
- **根因**：配置文件 YAML 语法错误
- **修复**：回滚，`cp prometheus.yml.bak prometheus.yml`，`sudo docker restart prometheus`
- **复验**：`docker ps` 为 `Up`；`/api/v1/targets` 两个目标 `"health":"up"`
- **要点**：容器起不来先看 `docker ps` 的状态和退出码，再看 `docker logs`；日志里是**容器内**路径，要通过挂载关系找到宿主机上的文件；`.bak` 文件没被挂载，Prometheus 看不到它；改配置前先备份，出问题直接回滚

## 案例 5｜Redis：停止与认证失败

### 5-1 Redis 停止 → 仓库首页 500（演练，2026-10-25）

- **制造方法**：`sudo docker stop gitea-redis`（手动 stop 的容器不会被 `restart: always` 拉起）
- **现象**：工单、探索、通知等页面 `200`；`zheng-admin/test-repo` 首页 `500 Internal Server Error`，页面显示 `GetCommitsCount, error: dial tcp: lookup redis on 127.0.0.11:53: server misbehaving`
- **证据**：`sudo docker logs -n 30 gitea`

  ```
  redis: 2026/10/25 12:00:57 pool.go:762: redis: connection pool: failed to dial after 5 attempts: dial tcp: lookup redis on 127.0.0.11:53: server misbehaving
  2026/10/25 12:00:58 HTTPRequest [I] router: completed GET /zheng-admin/test-repo for 192.168.249.1:0, 500 Internal Server Error in 1847.7ms
  ```

- **根因**：redis 容器停止后从 Docker 网络撤下，容器内置 DNS（`127.0.0.11:53`）解析不到服务名 `redis`；仓库首页的提交数等内容存放在缓存中，Gitea 重试 5 次后返回 500
- **修复**：`sudo docker start gitea-redis`
- **复验**：刷新 `test-repo` 恢复正常（已确认）
- **要点**：500 由 Gitea 返回（Gitea 在运行，只是读缓存失败），与案例 1 由 Nginx 返回的 502 不同；05-4 巡检发现“业务可读”检查走的是 API，直接读 MySQL，Redis 停止时仍为 OK

### 5-2 缓存密码为空 → Gitea 起不来（演练，2026-11-17）

04-1 第一次做这个演练时只看到 Nginx 502，改回配置时旧容器日志随重建删除，没有根因证据；本次补做。

- **制造方法**：备份 `/opt/gitea/compose.yaml`，把 `GITEA__cache__HOST=redis://:${REDIS_PASSWORD}@redis:6379/0` 里的变量改成 `${wrongpass}`，`sudo docker compose up -d`（只重建配置改变的 gitea 容器）
  - 计划是写成固定的错误密码 `wrongpass`，实际保留了 `${ }`。Compose 提示 `WARN[0000] The "wrongpass" variable is not set. Defaulting to a blank string.`，结果 Gitea 用**空密码**连接 Redis，同样属于认证失败
- **现象**：`sudo docker compose ps`

  ```
  gitea         docker.gitea.com/gitea:28.1.0   "/usr/bin/entrypoint…"   server   15 seconds ago   Restarting (0) 4 seconds ago
  gitea-redis   redis:8.10.2                    "docker-entrypoint.s…"   redis    3 weeks ago      Up 7 hours
  ```

- **影响**：Gitea 无法启动，整个网站不可用
- **证据**：`sudo docker logs --tail 30 gitea`，启动信息之后：

  ```
  2026/11/17 13:49:55 routers/init.go:65:mustInit() [F] gitea.dev/modules/cache.Init failed: NOAUTH Authentication required.
  Received signal 15; terminating.
  ```

  `NOAUTH Authentication required` 是 Redis 返回的错误；`[F]` 是致命级别，Gitea 直接退出
- **未取证**：浏览器访问与 Nginx `error.log` 未在故障期间执行，本次没有 502 页面和对应日志（同类 502 见案例 1）
- **根因**：Gitea 启动时必须先初始化缓存，Redis 要求密码而 Gitea 提供的是空密码，初始化失败按致命错误退出
- **修复**：`cp compose.yaml.bak compose.yaml`，`sudo docker compose up -d`
- **复验**：两个容器 `Up`，`WARN` 消失；浏览器 `https://192.168.249.10/` 首页正常（已确认）
- **要点**：
  - 同是 Redis 出问题：运行中 Redis 停止 → 只有用到缓存的页面 500；**启动时**连不上 Redis → Gitea 根本起不来，全站不可用
  - `compose.yaml` 里 `${名字}` 是变量替换，变量不存在时替换为空字符串，Compose 只给警告、照样启动
  - 改的是 `compose.yaml`，所以要用 `up -d` 重建，`restart` 不会重新读取 compose 文件

---

## 补充案例 1｜巡检 cron 文件没建成（真实，2026-11-12）

- **现象**：配置 `@reboot` 巡检后重启 VM-A（15:01:22 UTC 开机），`/var/log/gitea-check.log` 没有新记录
- **检查顺序**：`ls -l /etc/cron.d/gitea-check` → `No such file or directory`；`journalctl -u cron -b` 只有 `(CRON) INFO (Running @reboot jobs)`，下面没有执行命令的 `CMD` 记录
- **根因**：cron 文件没有建成（写入 `/etc/cron.d/` 需要 root 权限）
- **修复**：用 root 权限重新建好文件
- **复验**：再次重启，开机约 2 分钟出现一轮完整巡检，`journalctl -u cron -b` 有 root 运行脚本的 `CMD` 记录（已确认）
- **要点**：同时出现的 `Referenced but unset environment variable ... EXTRA_OPTS` 是 Ubuntu cron 服务的默认提示，与问题无关，排查时要能区分

## 补充案例 2｜告警条件写反（真实，2026-11-14）

- **现象**：第一次保存 Grafana 告警规则 NodeDown 后，规则预览中两台 VM 都显示 `Firing`，而两台 VM 都在线
- **根因**：阈值保留了 Grafana 默认的 `Is above 0`；`up` 正常为 1，1 > 0，于是正常状态满足了告警条件
- **影响**：规则刚保存、尚未评估就被发现，未发出误报邮件
- **修复**：改为 `Is below 1`
- **复验**：两条序列 `Normal`；之后停止 VM-B 的 node_exporter 收到告警邮件，恢复后收到恢复邮件
- **要点**：配完告警先看预览结果，再做真实触发

## 补充案例 3｜VM 挂起恢复后 VM-A 内核卡死（真实，2026-11-13）

- **现象**：两台 VM 从挂起状态恢复后，Windows `ssh zheng@192.168.249.10` 报 `Connection timed out`
- **检查顺序**：
  1. 对照：VM-B 可以 SSH → Windows、VMnet8、SSH 客户端正常，问题在 VM-A
  2. 网络层：`ping 192.168.249.10` 失败
  3. VM-A 控制台：不断打印内核警告 `rcu: INFO: rcu_preempt detected stalls on CPUs/tasks`、`rcu_preempt kthread starved for 59998 jiffies`（开机计时约 9004 秒）→ 内核长时间分不到 CPU，网络协议栈无法处理数据包，所以表现为超时而不是 `Connection refused`
  4. 宿主机任务管理器：CPU 4%，内存 14.7/15.7 GB（94%）
- **修复**：VMware `VM → Power → Reset`。刚重启时 SSH 仍超时（开机未完成），随后控制台登录正常，`ens33` 为 `192.168.249.10/24`，ping 与 SSH 恢复
- **事后取证**：`journalctl -b -1 -k | grep -i stall` 无结果，卡死期间的警告没来得及写盘，Reset 后丢失，**控制台截图是唯一直接证据**；`journalctl -b -1 -n 5` 显示上一次开机最后一条日志在 `Nov 12 17:30:19` UTC，即挂起的时间
- **根因（推断）**：挂起后恢复（内存整体读回、时间跳变），叠加宿主机内存只剩约 5%，VM-A 内核卡死。没有在宿主机侧直接观测到 VM 被换页
- **预防**：在 VM 内用 `sudo poweroff` 正常关机，不再挂起；开 VM 时关闭不用的大程序

---

## 共通的排查方法

1. **先确认谁返回的错误**：Nginx 的 502 与 Gitea 的 500 处在不同层；浏览器自己的“拒绝连接 / 超时”又是另一层
2. **用对照缩小范围**：另一台机器、另一个页面是否正常
3. **按层往下查**：网络（ping / 超时）→ 监听（`ss`、111 拒绝）→ 服务 / 容器状态（`systemctl status`、`docker ps`）→ 程序日志（`error.log`、`docker logs`、`journalctl`）→ 配置文件
4. **容器内外路径要对应起来**：日志里是容器内路径，通过挂载（`docker inspect` 的 Mounts 或 `compose.yaml` 的 `volumes`）找到宿主机文件
5. **改配置前先备份**，出问题先回滚恢复服务，再分析原因
6. **证据当场保存**：重建容器会删除旧容器日志；系统卡死时日志可能来不及写盘
