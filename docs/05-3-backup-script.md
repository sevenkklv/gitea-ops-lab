# 05-3｜备份脚本 + cron + 保留

- 日期：2026-10-27 至 2026-11-07（北京时间）；日志与文件夹名均为 UTC（两台 VM 时区 `Etc/UTC`）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Compose 项目 `gitea`（Gitea 28.1.0、Redis 8.10.2）、Nginx 1.28.3；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- “已确认”表示实际操作并核对了结果；带输出的证据来自终端截图

本单元把 05-1 手动执行的一致性备份流程写成 VM-A 上的 Shell 脚本，由 cron 每天定时以 root 运行，本地保留最近 7 份，并用 logrotate 管理脚本日志（大纲 4.4、4.5）。

## 1. 交付文件

| 仓库文件 | VM-A 实际位置 | 作用 |
|---|---|---|
| `scripts/gitea-backup.sh` | `/usr/local/sbin/gitea-backup.sh`（root:root，755） | 备份脚本 |
| `configs/vm-a/cron/gitea-backup` | `/etc/cron.d/gitea-backup` | 每天 UTC 13:00（北京时间 21:00）以 root 运行脚本 |
| `configs/vm-a/logrotate/gitea-backup` | `/etc/logrotate.d/gitea-backup` | 脚本日志按月轮换，保留 6 份 |

运行时产生、不进仓库：

- 备份：`/var/backups/gitea/YYYYMMDD-HHMM/`（目录 root:root，700），内含 `gitea-db.sql` 与 `gitea-files.tar.gz`
- 日志：`/var/log/gitea-backup.log`（脚本 `log` 函数写入；cron 把脚本屏幕输出也追加进来）
- 锁：`/run/gitea-backup.lock`

## 2. 方案决定

- **只有一个脚本，放在 VM-A**：停止／启动 Gitea 与打包文件都只能在 VM-A 做；由一个脚本按顺序指挥，保证“停服 → 导出 → 打包 → 启动”的先后关系。VM-B 上不放脚本
- **数据库导出由 VM-A 远程执行 mysqldump**：VM-A 已装 mysql-client 8.4.11（02-4）；用 `gitea` 账号连 VM-B 3306，密码由脚本 `source /opt/gitea/.env` 读取，不写进脚本。05-1 是在 VM-B 上 `sudo mysqldump`
  - 需加 `--no-tablespaces`：gitea 账号没有导出表空间信息所需的全局 PROCESS 权限
  - 没有新建只读备份账号（实验简化）：gitea 账号对 gitea 库有全部权限，备份脚本因此拥有超出“读”的权限
- **以 root 运行**：tar 需读取 root 专属的 `data/ssh/` 与 `/etc/nginx/ssl/gitea.key`（05-1 第一次失败原因）；docker 命令需要 root。cron 以 root 启动，无需 sudo 与密码
- **备份位置与命名**：固定绝对路径 `/var/backups/gitea/`（root 运行时 `~` 指 `/root`，不能沿用 05-1 的 `~/backup`）；每次一个以 UTC 时间命名的文件夹，数据库导出与文件包两个文件成对放在其中——与 05-1 一样按备份对象分成两个文件，恢复方法不同（`mysql <` 与 `tar -xzf -C /`）
- **保留最近 7 份（按份数，不按天数）**：VM 不是每天开机，按天数清理可能在长时间关机后一次删光旧备份
- **cron 时间 UTC 13:00**：VM 只在使用时开机，不存在“开机但无人使用”的时段；单人实验环境接受备份时 Gitea 停止数秒。关机时错过的任务不补跑，需要时手动运行脚本
- **复制到 VM 之外仍为手动**（Windows scp），未自动化

## 3. 脚本结构

| 顺序 | 内容 | 失败时 |
|---|---|---|
| 1 | `#!/bin/bash`、`set -u`（取未定义变量直接报错退出） | — |
| 2 | 变量：`BACKUP_ROOT`、`LOG_FILE`、`KEEP=7`、`TIMESTAMP`（`date -u "+%Y%m%d-%H%M"`）、`BACKUP_DIR` | — |
| 3 | `log` 函数：追加“UTC 时间 + 说明”到日志 | — |
| 4 | `exec 9>/run/gitea-backup.lock` + `flock -n 9`：防重复运行 | 写日志，`exit 1` |
| 5 | `mkdir` 本次目录 → `cd /opt/gitea` → `docker compose stop server` | 写日志，`exit 1`（Gitea 尚未停止，无需启动） |
| 6 | `fail` 函数：写日志 → `docker compose start server` → `exit 1` | — |
| 7 | `source /opt/gitea/.env` → `timeout 600 mysqldump ... > gitea-db.sql` → `timeout 600 tar -czf gitea-files.tar.gz ...` | 调用 `fail`，保证 Gitea 被重新启动 |
| 8 | `docker compose start server` → 日志“备份完成” | 写日志，`exit 1`（不调用 fail，避免重复启动） |
| 9 | `for` 循环：`ls -1` 按名字（即时间）排序，`head -n -"$KEEP"` 取出最新 7 份以外的文件夹，逐个 `rm -r` | 写日志，不退出（本次备份已成功） |

- 清理放在“备份完成”之后：前面任何一步失败都已由 `fail` 退出，只有备份成功才会清理
- 打包范围与 05-1 清单一致：`/opt/gitea`、`/etc/nginx/sites-available/gitea`、`/etc/nginx/ssl`、`/home/zheng/lab-ca`；Redis 不备份（纯缓存），镜像与 sites-enabled 链接恢复时重建

## 4. 测试与证据

### 4.1 手动运行与 cron 运行

- 2026-11-06 10:54:19–10:54:22（UTC）手动运行成功
- 2026-11-06 10:57:01–10:57:03（UTC）由 cron 运行成功（测试时间临时设为 `57 10`，之后改为正式的 `0 13`）。`journalctl -u cron`：`(root) CMD (/usr/local/sbin/gitea-backup.sh >> /var/log/gitea-backup.log 2>&1)`

cron 运行时的日志（摘自轮换后的 `gitea-backup.log.1.gz`）：

```
2026-11-06 10:57:01 开始备份
 Container gitea Stopping
 Container gitea Stopped
2026-11-06 10:57:01 gitea服务已经停止
mysqldump: [Warning] Using a password on the command line interface can be insecure.
2026-11-06 10:57:02 数据库导出成功
tar: Removing leading `/' from member names
tar: Removing leading `/' from hard link targets
2026-11-06 10:57:03 打包文件成功
 Container gitea Starting
 Container gitea Started
2026-11-06 10:57:03 备份完成
```

- 停服约 2 秒（05-1 手动窗口约 2 分钟）
- 每份备份：`gitea-db.sql` 154K、`gitea-files.tar.gz` 683K，合计约 840K（`sudo ls -lhR /var/backups/gitea`）
- 打包内容检查：`tar -tzf ... | grep -E "data/ssh/|gitea\.key"` 能列出 SSH 主机密钥与 Nginx 私钥（已确认）

### 4.2 失败可被发现，且 Gitea 被自动拉起

两次真实失败（均为编写错误，非刻意演练）：

1. **tar 输出路径写成相对路径**（2026-10-28）：脚本已 `cd /opt/gitea`，包被建在 `/opt/gitea/gitea-files.tar.gz`，而该目录本身在打包范围内，tar 报 `file changed as we read it` 并以失败退出。日志记录“打包文件失败”，`fail` 自动启动 Gitea（`docker ps` 为 `Up About a minute`）。修正为 `"$BACKUP_DIR/gitea-files.tar.gz"`，并删除误建的包（内含密钥）
2. **加 timeout 时命令名重复**（2026-11-06 10:38 手动、10:48 cron）：`mysqldump` 被多写一次，第二个被当成库名，报 `1044: Access denied for user 'gitea'@'192.168.249.10' to database 'mysqldump'`（授权层）。日志记录“导出数据库失败”，随后 `Container gitea Started`。整行重写后恢复

对照 05-1：第一次 tar 漏 sudo 失败时没有被发现；本单元每一步都检查退出码，两次失败都当场写入日志，且服务没有停留在停止状态。

### 4.3 防重复运行

窗口 1 执行 `sudo flock /run/gitea-backup.lock sleep 60` 占住锁，窗口 2 运行脚本：退出码 1，日志“已有备份在运行，本次退出”（2026-11-06 10:37:45），未停服、未建目录；锁释放后再次运行成功（已确认）。

### 4.4 保留策略：先演练，再启用

1. 演练：循环内只写日志“将删除旧备份”，临时 `KEEP=2` 运行。7 个文件夹中列出最旧的 5 个，保留 `20261028-1829` 与 `20261106-1024`，结果正确
2. 启用：改为 `rm -r`，仍用 `KEEP=2` 运行一次，删除最旧的 6 个（含前期测试留下的不完整文件夹），之后改回 `KEEP=7`

### 4.5 logrotate

- 单独测试本配置时，logrotate 拒绝处理：`parent directory has insecure permissions (It's world writable or writable by group which is not "root")`。`/var/log` 对 syslog 组可写；系统每日运行时读取的总配置 `/etc/logrotate.conf` 有全局 `su`，单独测试时读不到。在本配置内加 `su root root`，不依赖全局设置
- `logrotate -d` 无 error；`logrotate -f` 强制轮换后生成 `gitea-backup.log.1.gz`（694 字节）；新的 `gitea-backup.log` 由脚本下次写入时创建

## 5. 限制与遗留

- 备份只在 VM-A 本地自动保留；复制到 VM 之外需手动 scp，且宿主机副本与 VM 同一块物理硬盘（同 05-1）
- 本单元生成的备份**尚未做恢复验证**；恢复流程与 05-2 相同（文件结构相同，文件名改为 `gitea-db.sql`、`gitea-files.tar.gz`）
- 失败的备份文件夹（只有 sql 或为空）会计入 7 份；清理只在成功后执行，最新一份总是完整的
- 文件夹为 700，但其中备份文件为 644（依赖目录权限保护，未设 umask）
- `rm -r` 失败时会同时写“删除旧备份失败”和“已删除旧备份”两条日志（日志措辞问题，不影响备份）
- 密码通过 `-p` 出现在 mysqldump 的命令行参数中，运行期间在进程列表可见（实验简化）
- 未新建最小权限的只读备份账号（见第 2 节）
- VM-A 家目录仍有 05-2 恢复时推送的 `~/gitea-files-20261026-w2.tar.gz`（含密钥，已过时）；VM-B 家目录可能有同期的 `gitea-db-20261026-w2.sql`，待清理
