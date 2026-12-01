# 05-4｜巡检脚本 + cron

- 日期：2026-11-11 至 2026-11-12（北京时间）；日志时间均为 UTC（两台 VM 时区 `Etc/UTC`）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Nginx 1.28.3、Compose 项目 `gitea`（Gitea 28.1.0、Redis 8.10.2）；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- “已确认”表示实际操作并核对了结果；带输出的证据来自终端截图

本单元在 VM-A 上编写巡检脚本，每次开机后由 cron 自动运行一次，按层次检查磁盘、服务、容器、跨机数据库、HTTPS、业务读取和证书有效期，结果写入日志，日志由 logrotate 管理（大纲 4.4）。本单元不发通知；告警由 05-5 的 Prometheus + Grafana 负责。

## 1. 交付文件

| 仓库文件 | VM-A 实际位置 | 作用 |
|---|---|---|
| `scripts/gitea-check.sh` | `/usr/local/sbin/gitea-check.sh`（root:root，755） | 巡检脚本 |
| `configs/vm-a/cron/gitea-check` | `/etc/cron.d/gitea-check` | 每次开机等待 120 秒后，以 root 运行一次 |
| `configs/vm-a/logrotate/gitea-check` | `/etc/logrotate.d/gitea-check` | 日志按月轮换，保留 6 份 |

运行时产生、不进仓库：

- 日志：`/var/log/gitea-check.log`（脚本 `log` 函数写入；cron 把脚本的屏幕输出和报错也追加进来）
- 锁：`/run/gitea-check.lock`

## 2. 方案决定

- **巡检与监控分工**：巡检是在固定时间点做一次完整体检并留下记录；监控是持续采集数据，并对重要指标告警。最初设计为每 10 分钟运行一次，这实际上是监控的工作，会和 05-5 重复，因此改为**每次开机运行一次**（本人选择）。VM 只在学习时开机，一次开机相当于一个工作日；开机期间的持续观察与告警交给 05-5
- **触发方式**：`@reboot` + `sleep 120`。刚开机时容器仍在启动，立即检查会产生无意义的 FAIL。关机期间不运行，需要时可手动执行
- **各项独立、失败后继续**：与备份脚本相反。备份的步骤前后依赖，遇到第一个失败就退出；巡检各项互不依赖，单项失败只记 `FAIL` 并计数，继续检查后面的项，最后统一汇总
- **退出码**：失败项数大于 0 时 `exit 1`，否则为 0。如果不显式设置，退出码等于最后一条命令（写汇总日志）的退出码，永远是 0
- **以 root 运行**：docker 命令需要 root（zheng 未加入 docker 组）；需读取 `/opt/gitea/.env` 中的数据库密码
- **锁文件不与备份共用**：巡检和备份互不影响，不应互相阻挡
- **HTTPS 校验用实验 CA**：`--cacert /home/zheng/lab-ca/ca.crt`，不使用 `-k` 跳过证书校验（大纲 4.1）
- **日志标记**：每行以大写 `OK` 或 `FAIL` 开头，可以用 `grep FAIL` 筛选，并与程序报错中常见的小写 `failed` 区分开
- **不加“最近一次备份是否过旧”**（本人决定）；**加证书剩余天数**（不足 30 天记 FAIL）

## 3. 脚本结构与检查项

| 顺序 | 内容 | 判断方式 |
|---|---|---|
| 头部 | `#!/bin/bash`、`set -u`、`LOG_FILE`、`FAILED=0`、`log` 函数 | — |
| 锁 | `exec 9>/run/gitea-check.lock` + `flock -n 9` | 已有巡检在运行时写日志并 `exit 1` |
| 1 磁盘 | `df --output=pcent / \| tail -n 1 \| tr -d ' %'` 取根分区使用率 | `-lt 80` |
| 2 nginx 服务 | `systemctl is-active --quiet nginx` | 退出码 |
| 3 docker 服务 | `systemctl is-active --quiet docker` | 退出码 |
| 4 gitea 容器 | `docker inspect -f '{{.State.Running}}' gitea` | 输出 `= "true"`（容器停止时命令仍返回 0，所以比较的是输出） |
| 5 gitea-redis 容器 | 同上，容器名 `gitea-redis` | 同上 |
| — | `source /opt/gitea/.env` | 失败时写 FAIL 并 `exit 1`（脚本开了 `set -u`，缺少密码变量会被强制终止且不留说明） |
| 6 VM-B MySQL | `timeout 10 mysql -h 192.168.249.20 -u gitea -p... -e "SELECT 1" gitea > /dev/null` | 退出码；网络、监听、认证、授权四层都要正常 |
| 7 HTTPS | `timeout 10 curl -s -o /dev/null -w "%{http_code}" --cacert ... https://192.168.249.10/` | 输出 `= "200"` |
| 8 业务可读 | `timeout 10 curl -s --cacert ... https://192.168.249.10/api/v1/repos/zheng-admin/tester1-public-demo \| grep -q '"full_name":"zheng-admin/tester1-public-demo"'` | 管道最后一条命令 `grep` 的退出码 |
| 9 证书 | `openssl x509 -checkend 2592000 -noout -in /etc/nginx/ssl/gitea.crt` | 退出码（2592000 秒 = 30 天） |
| 汇总 | `log "巡检结束，失败$FAILED 项"`；`[ "$FAILED" -gt 0 ]` 时 `exit 1` | — |

检查顺序按“地基 → 服务 → 容器 → 数据库 → 访问链路 → 业务”由下往上排列，哪一项 FAIL 就能看出问题出在哪一层。

## 4. 测试与证据

### 4.1 正常运行

2026-11-12 14:51:49–14:51:50（UTC）手动运行（当时为 8 项，还没有磁盘检查），全部 OK，`echo $?` 为 0：

```
2026-11-12 14:51:49 OK nginx 服务在运行
2026-11-12 14:51:49 OK docker 服务在运行
2026-11-12 14:51:49 OK gitea容器在运行
2026-11-12 14:51:49 OK redis容器在运行
2026-11-12 14:51:49 OK MySQL 连通检查成功
2026-11-12 14:51:49 OK HTTPS 检查通过
2026-11-12 14:51:50 OK 业务可读检查成功
2026-11-12 14:51:50 OK 证书过期检查成功
2026-11-12 14:51:50 巡检结束，失败0 项
```

补上磁盘检查后，9 项全部 OK，退出码为 0（已确认）。

### 4.2 故障测试：停止 Redis

`sudo docker stop gitea-redis` 后运行：

```
2026-11-12 14:54:44 OK nginx 服务在运行
2026-11-12 14:54:44 OK docker 服务在运行
2026-11-12 14:54:44 OK gitea容器在运行
2026-11-12 14:54:44 FAIL redis容器不在运行
2026-11-12 14:54:44 OK MySQL 连通检查成功
2026-11-12 14:54:44 OK HTTPS 检查通过
2026-11-12 14:54:44 OK 业务可读检查成功
2026-11-12 14:54:44 OK 证书过期检查成功
2026-11-12 14:54:44 巡检结束，失败1 项
```

- 14:57:13 再次运行，结果相同，退出码为 1（已确认）。重启 VM-A 后 Redis 由 `restart: always` 自动拉起
- **发现：Redis 停止时，“业务可读”仍为 OK。** 04-1 停止 Redis 时 test-repo 首页报 500，因为首页要读取存放在缓存中的提交数、最后一次提交（`git-commits-count:…`、`git-last-commit:…`）；巡检读取的 API 仓库基本信息直接来自 MySQL，不经过缓存。因此第 8 项覆盖的是 **MySQL 读取链路，不包括缓存链路**，Redis 故障只能由第 5 项的容器检查发现

### 4.3 开机自动运行

- 第一次重启（15:01:22 UTC 开机）后日志没有新记录。排查：`ls -l /etc/cron.d/gitea-check` 报 `No such file or directory`；`journalctl -u cron -b` 中只有 `(CRON) INFO (Running @reboot jobs)`，下面没有 `CMD`。原因是 cron 文件没有建成。同时出现的 `Referenced but unset environment variable ... EXTRA_OPTS` 是 Ubuntu cron 服务的默认提示，与此无关
- 用 root 权限重新建好文件并再次重启后，开机约 2 分钟时出现一轮完整巡检，`journalctl -u cron -b` 有 root 运行脚本的 `CMD` 记录（已确认）

### 4.4 logrotate

`sudo logrotate -d /etc/logrotate.d/gitea-check` 无 error（已确认）。配置与备份日志相同（monthly、rotate 6、compress、missingok、notifempty、`su root root`），尚未到实际轮换时间。

### 4.5 编写过程中被日志发现的问题

- HTTPS 那一行两次漏写或写错 `$( )`（先是整条命令放在双引号里，后来写成 `$"(`），curl 没有真正运行，14:45:51 那一轮记为 `FAIL HTTPS 检查失败`、“失败1 项”。改正后为 OK。这说明计数和汇总在真实失败时能正常工作
- 汇总行变量名写成 `$FIELD`，被 `set -u` 发现（未定义的变量）

## 5. 限制与遗留

- **只在开机时检查一次**：开机之后服务出了问题，要等下次开机或手动运行才能发现；持续观察与告警由 05-5 负责
- **不发通知**：结果只写日志，需要本人去看
- **从 VM-A 访问自己**：HTTPS 和业务检查不经过 Windows → VM-A 这一段网络
- **业务检查不覆盖缓存**（见 4.2）
- 磁盘只检查根分区 `/`（`/boot` 等未检查）
- VM-B 未开机时，MySQL 一项为 FAIL（结果真实，不是误报）
- 读取 `.env` 失败时脚本直接退出，不写汇总行
- 密码通过 `-p` 出现在 mysql 命令行参数中，每次运行日志里都会有一行 `mysql: [Warning] Using a password on the command line interface can be insecure.`（与 05-3 相同的实验简化）
- 小问题（不影响结果）：openssl 一行没有 `> /dev/null`，每次运行日志里会多一行 `Certificate will not expire`；8 处计数写成 `FAILED=$((FAILED=FAILED+1))`（结果正确，但做了两次赋值，标准写法是 `FAILED=$((FAILED + 1))`）；全部通过时依赖 `if` 未执行时退出码为 0，脚本末尾没有显式写 `exit 0`
