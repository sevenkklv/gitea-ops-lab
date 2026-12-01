# 05-1｜备份清单与手动一致性备份

- 日期：2026-10-26（北京时间）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Nginx 1.28.3 + Compose 项目 `gitea`（Gitea 28.1.0、Redis 8.10.2）；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- 管理端：Windows 宿主机
- 两台 VM 的 `ls` 时间显示为 UTC（推断：北京时间 01:00 左右建的目录显示为 `Oct 25 17:00`；未用 `timedatectl` 核实）。本文时间均为北京时间
- “已确认”表示实际操作并核对了结果，本文未保留原始输出

本单元按实际配置列出备份清单，在维护窗口内停止 Gitea，取得相互匹配的数据库导出与文件打包，检查后恢复服务、复验业务，并把备份复制到虚拟机之外（大纲 4.5 前半部分）。用这份备份做干净环境恢复是 05-2 的内容。

## 1. 备份清单

| 机器 | 对象 | 内容与原因 |
|---|---|---|
| VM-B | `gitea` 库 | 用户、仓库记录、权限、工单、附件记录 |
| VM-A | `/opt/gitea/data/` | `git/` 仓库本体；`gitea/` 附件与 `conf/app.ini`（含 Gitea 生成的 SECRET_KEY、INTERNAL_TOKEN 等密钥）；`ssh/` 容器 SSH 主机密钥（root 所有） |
| VM-A | `/opt/gitea/compose.yaml` | 实际生效的部署文件（仓库有副本） |
| VM-A | `/opt/gitea/.env` | 数据库密码、Redis 密码（不进仓库） |
| VM-A | `/etc/nginx/sites-available/gitea` | Nginx 站点配置 |
| VM-A | `/etc/nginx/ssl/` | Nginx 证书与私钥 |
| VM-A | `~/lab-ca/`（整个目录） | 实验 CA 私钥与证书，续签证书需要 |

不备份：

- Redis：纯缓存，已关闭持久化；缓存内容可由 Gitea 根据数据库和仓库文件重新生成。密码随 `.env` 备份
- `sites-enabled/` 下的符号链接：恢复时重建
- Docker 镜像：版本已写死在 compose.yaml，恢复时重新拉取

注意：

- MySQL 账号 `'gitea'@'192.168.249.10'` 及授权存放在 MySQL 系统库，**不在 gitea 库的导出文件中**。05-2 恢复时用 `sql/02-3-gitea-db.sql` 重建账号，密码取自备份中的 `.env`
- VM-B 的 `zz-gitea-lab.cnf` 以仓库 `configs/vm-b/mysql/` 中的副本为准

## 2. 方法：维护窗口内的一致性备份

一次 push 会同时写 VM-A 的仓库文件和 VM-B 的数据库。两份备份若不在同一时刻取得，恢复后可能出现“文件里有提交、数据库不知道”或“有附件记录、无附件文件”的不一致。

做法：停止 Gitea 服务（Compose 服务名 `server`，容器名 `gitea`）→ 确认网页入口与数据库连接都已停止 → 导出数据库并打包文件 → 检查 → 启动服务 → 复验业务。

- 只停 Nginx 不够：Gitea 后台任务仍会写入
- Redis 不停：其内容不属于备份范围
- `mysqldump --single-transaction` 只保证数据库内部是同一时刻，不能保证 VM-A 上的文件也停在同一时刻，所以仍需停服

## 3. 备份前基准

- `zheng-admin/test-repo`：main 分支 2 个提交，最新提交 `80510e0213`（“更新 README.md”）
- 已有测试数据（03-5）：用户 `tester1`、公开仓库 `zheng-admin/tester1-public-demo`、工单 #1 及附件 `white.png`

## 4. 第一次维护窗口（失败，备份弃用）

01:13 开始。

1. VM-A：`sudo docker compose stop server` → `Container gitea Stopped`；`sudo docker ps -a` → gitea `Exited (0)`，gitea-redis `Up`
2. Windows 浏览器访问 `https://192.168.249.10/` → `502 Bad Gateway`（已确认）
3. VM-B：`ss` 查看 3306，无来自 192.168.249.10 的已建立连接（已确认）
4. VM-B：`mysqldump` 第一次执行未加重定向，内容只打印到屏幕，未生成文件；重新执行并重定向到 `~/backup/gitea-db-20261026-0113.sql`，末行 `-- Dump completed on ...`，146K
5. VM-A：`tar -czf` **未加 sudo**，输出：

```
tar: /opt/gitea/data/ssh: Cannot open: Permission denied
tar: /etc/nginx/ssl/gitea.key: Cannot open: Permission denied
tar: Exiting with failure status due to previous errors
```

   生成的包为 678K，缺少容器 SSH 主机密钥和 Nginx 私钥。当时用 `tar -tzf | grep` 检查 `.env`、`app.ini`、`ca.key` 三个文件均存在，**检查未能发现缺失**：被选中检查的三个文件 zheng 本来就能读取

6. 恢复服务时 `docker compose up -d`、`docker restart server` 未加 sudo，且把服务名 `server` 当作容器名，报 `No such container: server`；最终 `sudo docker restart gitea` 恢复，约 02:10

失败处理：服务重启后数据可能已经变化，01:13 的数据库导出不再与“补打包”的时刻匹配，因此整对弃用，重新做一次完整窗口。不采用“只补打缺失路径”的做法，以免恢复时拼接两个包。

教训：判断备份是否成功，必须看命令的报错与退出码（tar 失败时退出码非 0），只抽查几个文件不足以发现缺失。05-3 备份脚本须检查每一步的退出码。

## 5. 第二次维护窗口（成功）

```bash
# VM-A
cd /opt/gitea
TZ=Asia/Shanghai date
sudo docker compose stop server
sudo docker ps -a

# VM-B
sudo ss -tnp | grep 192.168.249.10
sudo mysqldump --single-transaction --databases gitea > ~/backup/gitea-db-20261026-w2.sql; echo "exit=$?"
tail -n 1 ~/backup/gitea-db-20261026-w2.sql
chmod 600 ~/backup/gitea-db-20261026-w2.sql
ls -lh ~/backup

# VM-A
sudo tar -czf ~/backup/gitea-files-20261026-w2.tar.gz /opt/gitea /etc/nginx/sites-available/gitea /etc/nginx/ssl /home/zheng/lab-ca; echo "exit=$?"
sudo docker compose start server
sudo docker ps -a
TZ=Asia/Shanghai date
sudo chown zheng:zheng ~/backup/gitea-files-20261026-w2.tar.gz
chmod 600 ~/backup/gitea-files-20261026-w2.tar.gz
tar -tzf ~/backup/gitea-files-20261026-w2.tar.gz | grep -E "data/ssh/|gitea\.key"
ls -lh ~/backup
sha256sum ~/backup/gitea-files-20261026-w2.tar.gz

# VM-B
sha256sum ~/backup/gitea-db-20261026-w2.sql
```

- `--databases gitea`：导出文件包含带字符集与排序规则的 `CREATE DATABASE`，恢复时自动建库
- `sudo tar`：`data/ssh/` 与 `gitea.key` 仅 root 可读；打包结果先 chown 给 zheng，便于从 Windows 用 scp 拉取
- 两份文件都含敏感信息（密码哈希、`.env`、私钥），权限设为 `600`

结果（已确认）：

| 项目 | 结果 |
|---|---|
| 窗口 | 02:15 开始，02:17 结束，停服约 2 分钟 |
| mysqldump 退出码 | 0 |
| tar 退出码 | 0 |
| `gitea-db-20261026-w2.sql` | 146K |
| `gitea-files-20261026-w2.tar.gz` | 682K |
| 宿主机副本校验 | VM 上 `sha256sum` 与 Windows `Get-FileHash` 结果一致 |

## 6. 复制到虚拟机之外

```powershell
New-Item -ItemType Directory -Force D:\Backups\gitea-ops-lab\20261026-w2
scp zheng@192.168.249.20:/home/zheng/backup/gitea-db-20261026-w2.sql D:\Backups\gitea-ops-lab\20261026-w2\
scp zheng@192.168.249.10:/home/zheng/backup/gitea-files-20261026-w2.tar.gz D:\Backups\gitea-ops-lab\20261026-w2\
Get-FileHash D:\Backups\gitea-ops-lab\20261026-w2\*
```

- 位置 `D:\Backups\gitea-ops-lab\`：不在项目仓库内（防止误提交密钥），不在 `D:\VMs\` 内（删除或重建 VM 时不受影响）
- **限制**：C 盘、D 盘与 VM 磁盘在同一块物理硬盘上。该副本只防虚拟机层面的问题（虚拟磁盘损坏、VM 内误删、删除 VM），不防硬盘损坏或电脑丢失，不是异地备份，也不是容灾

## 7. 恢复服务后的业务复验

Windows `D:\Code\test-repo`：

- `git pull` → `Already up to date.`
- 修改 README.md 后 commit、push 成功，新提交 `fea339e`（提交信息 `05-1: commit after backup window`），浏览器中提交数变为 3（已确认）

`fea339e` 是在备份之后产生的。05-2 用 w2 备份恢复后，test-repo 应停在 `80510e0213`，不应出现 `fea339e`。

## 8. 遗留

- 第一次窗口的两份旧文件（`*-0113.*`）已弃用，05-2 已随 VM 内 `~/backup` 一并删除
- VM 内 `~/backup` 中的文件如何保留，在 05-3 制定保留策略时决定
- 宿主机副本与 VM 同盘，第二份介质（U 盘、移动硬盘或网盘）未做，大纲未要求
- VM 时区已在 05-2 用 `timedatectl` 核实为 `Etc/UTC`；05-3 脚本命名与 cron 时间需按 UTC 处理
