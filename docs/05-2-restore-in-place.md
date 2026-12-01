# 05-2｜原地恢复

- 日期：2026-10-26（北京时间；两台 VM 已用 `timedatectl` 核实为 `Etc/UTC`，本文时间均已换算为北京时间）
- 环境：VM-A `gitea-app-01`（192.168.249.10），VM-B `gitea-db-01`（192.168.249.20），软件版本同 05-1
- 备份来源：宿主机 `D:\Backups\gitea-ops-lab\20261026-w2\`（05-1 第二次维护窗口），`gitea-db-20261026-w2.sql` 与 `gitea-files-20261026-w2.tar.gz`
- “已确认”表示实际操作并核对了结果，本文未保留原始输出

本单元在原虚拟机上删除备份范围内的全部数据、配置和密钥，只用宿主机上的 w2 备份恢复，然后核对业务并 push。

## 1. 方式与范围

按 2026-10-26 修订后的大纲 4.5，恢复验证分两步：本单元为原地恢复；干净环境（未运行过本服务的机器）恢复并入阶段 6 重建。

- 保留：两台 VM 的系统与已安装软件（Docker Engine、Compose 插件、Nginx、MySQL Server）
- 删除并由备份或仓库恢复：MySQL `gitea` 库与 `'gitea'@'192.168.249.10'` 账号；VM-A 的两个容器、Compose 网络、两个镜像、`/opt/gitea`、`/etc/nginx/ssl`、Nginx 站点配置及 `sites-enabled` 链接、`~/lab-ca`；两台 VM 内的 `~/backup`（保证恢复只用宿主机副本，也一并清除 05-1 弃用的 `*-0113.*`）
- **限制**：软件层未重装，无法发现“备份清单外、但旧机器上残留”的依赖；这部分由阶段 6 干净环境恢复验证

## 2. 准备：快照与删除

1. 两台 VM 正常关机，各拍 VMware 快照 `05-2-before-wipe`（删除前状态，含 `fea339e`），再开机（先 B 后 A）。快照只用于实验回退，不是业务备份
2. VM-A：

```bash
cd /opt/gitea
sudo docker compose down
sudo docker rmi docker.gitea.com/gitea:28.1.0 redis:8.10.2
cd ~
sudo rm -r /opt/gitea /etc/nginx/ssl /etc/nginx/sites-available/gitea /etc/nginx/sites-enabled/gitea /home/zheng/lab-ca /home/zheng/backup
sudo systemctl restart nginx
```

3. VM-B：

```bash
sudo mysql -e "DROP DATABASE gitea; DROP USER 'gitea'@'192.168.249.10';"
rm -r ~/backup
```

删除后 `gitea` 库和账号均不存在，`https://192.168.249.10/` 无法访问（已确认）。

## 3. 恢复步骤

| 顺序 | 机器 | 操作 | 说明 |
|---|---|---|---|
| 1 | Windows | `scp` 把两个备份文件分别推送到 VM-B、VM-A 的 `/home/zheng/` | 计时起点 |
| 2 | 两台 VM + Windows | `sha256sum` 与 `Get-FileHash` 比对 | 传输未损坏 |
| 3 | VM-B | `sudo mysql < ~/gitea-db-20261026-w2.sql` | 导出含 `CREATE DATABASE`（`--databases`），自动建库并写回全部数据 |
| 4 | VM-A | `sudo tar -xzf ~/gitea-files-20261026-w2.tar.gz -C /` | 包内路径不含开头的 `/`，在 `/` 下解开即回到原位置；root 解包按原样还原 owner 与权限 |
| 5 | VM-A | 检查 `/opt/gitea`：`.env` 为 600、zheng；`data/git`、`data/gitea` 属 zheng；`data/ssh` 属 root | 与 03-2 一致（已确认） |
| 6 | VM-B | 用 `sql/02-3-gitea-db.sql` 重建应用账号，密码取自备份中的 `.env` | 见下 |
| 7 | VM-A | `sudo ln -s /etc/nginx/sites-available/gitea /etc/nginx/sites-enabled/` → `sudo nginx -t` → `sudo systemctl reload nginx` | 链接不在备份内，按惯例重建 |
| 8 | VM-A | `/opt/gitea` 下 `sudo docker compose up -d` | 自动重新拉取两个镜像并创建容器、网络 |

第 6 步命令：

```bash
sed "s/__GITEA_DB_PASSWORD__/<.env 中 GITEA_DB_PASSWD 的值>/" ~/02-3-gitea-db.sql | sudo mysql -t
```

- 这是 `sql/02-3-gitea-db.sql` **第一次整体运行**（阶段 2 遗留项）：`CREATE DATABASE IF NOT EXISTS` 因库已由导入重建只产生 warning；账号、授权、认证插件结果符合脚本中的期望；库排序规则为导出中保留的 `utf8mb4_0900_as_cs`（Gitea 03-2 首次启动时修改），与脚本注释中的 `utf8mb4_bin` 不同，属正常
- VM-B 上使用的 `~/02-3-gitea-db.sql` 修改时间为 2026-10-12（02-3 时传入的旧副本），大小 1865 字节，与仓库版本相同；未做哈希比对

账号必须单独重建的原因：账号与授权存放在 MySQL 系统库 `mysql` 中，05-1 只导出了 `gitea` 业务库。因此**恢复所需材料 = 备份对 + 项目仓库（`02-3` 脚本）**，只有备份对不够。

## 4. 业务核对

| 项目 | 方法 | 结果 |
|---|---|---|
| HTTPS 与证书 | Windows 浏览器访问 `https://192.168.249.10/` | 无证书警告：恢复的证书、私钥可用，Windows 对实验 CA 的信任不受影响 |
| 管理员与 commit | `zheng-admin` 登录，查看 `zheng-admin/test-repo` | 2 个提交，最新 `80510e0213`，**无 `fea339e`**；该页面依赖 Redis 缓存（04-1），能打开也说明 Gitea 与 Redis 连接正常 |
| 私有仓库权限 | `tester1` 登录访问 `zheng-admin/test-repo` | 404 |
| 公开仓库、工单、附件 | Edge InPrivate 未登录访问 `zheng-admin/tester1-public-demo` 工单 #1 | 仓库、工单可见，附件 `white.png` 可打开（数据库附件记录与 `data/gitea/attachments/` 文件均已恢复） |
| hooks | 查看 `data/git/repositories/zheng-admin/test-repo.git/hooks/pre-receive.d/gitea` | 引用容器内路径 `/usr/local/bin/gitea` 与 `/data/gitea/conf/app.ini`；镜像版本与挂载 `./data:/data` 均未变，路径有效（已确认） |
| 恢复后 push | Windows 新克隆到 `D:\Code\test-repo-restore`，改 README，提交 `05-2: push after restore` 并 push | 克隆结果为 2 个提交；push 成功，网页提交数变为 3（已确认） |

均通过（已确认）。

## 5. 恢复中的问题与处理

1. **scp 推送写错参数位置**：`zheng@192.168.249.10:` 前缀加在 Windows 路径前，scp 去 VM-A 上找 `D:/Backups/...`，报 `No such file or directory`。前缀标记的是远程一端，推送时应为 `scp 本机路径 zheng@IP:远程目录`
2. **站点链接建成硬链接**：漏写 `-s`，`ln` 建出硬链接（Nginx 可用，但与惯例和 03-3 不一致，且看不出指向）。删除后用 `ln -s` 重建，`ls -l` 显示 `gitea -> /etc/nginx/sites-available/gitea`
3. **恢复后 Git 客户端认证失败**：首次 clone 报 `remote: Failed to authenticate user`，Gitea 日志为 `Failed to verify user: user does not exist [uid: 0, name: OAUTH_USER]`。Windows 凭据管理器中保存的是 Gitea 发给 Git Credential Manager 的 OAuth 令牌（`cmdkey` 中为 `git:https://refresh_token.192.168.249.10`），不是用户密码。
   - 推断原因（未进一步验证）：05-1 备份后的 push 更新过令牌状态，恢复后的数据库退回备份时刻，不再接受客户端手中较新的令牌
   - 处理：`cmdkey /delete:git:https://refresh_token.192.168.249.10` 后重新 clone 并重新授权
   - 结论：**恢复到过去的时间点后，备份之后签发给客户端的令牌可能失效，客户端需要重新登录**；这是回到旧时间点的正常结果，不是备份缺陷
4. 启动 VM-A 时出现 GRUB 启动菜单（推测因关机/快照被识别为非正常关机），选默认 `Ubuntu` 继续；VMware 中释放鼠标键盘用 `Ctrl + Alt`

## 6. 耗时（实验测量）

本单元中途中断过夜，开始时间未当场记录，以下时间由各步骤留下的时间戳还原（UTC 已换算为北京时间）：

| 时间（2026-10-26） | 事件 | 来源 |
|---|---|---|
| 03:57:47 | 文件包到达 VM-A | 文件修改时间 |
| 03:58:22 | 数据库导出到达 VM-B | 文件修改时间 |
| 04:20:14 | `gitea` 账号重建（数据库导入在此之前） | `mysql.user.password_last_changed` |
| 04:38:54 | `sites-enabled/gitea` 符号链接建立 | 链接修改时间 |
| 04:42:25 | `gitea`、`gitea-redis` 容器创建 | `docker inspect` 的 `Created` |
| （中断过夜） | | |
| 20:44:16 | 首次 clone 认证失败 | Gitea 日志 |
| 约 21:10 | 恢复后 push 成功 | 用户报告（按 21:10 理解） |

- **数据与配置恢复到服务启动：约 45 分钟**（03:57 → 04:42）。期间包含硬链接返工等中断，不是熟练操作的纯执行时间
- **业务核对与 push**：起点未记录；从首次 clone 失败到 push 成功约 26 分钟（含凭据问题处理）
- 以上为个人实验环境下的一次测量，不代表生产恢复时间目标（RTO）

## 7. 遗留

- 两台 VM 的快照 `05-2-before-wipe` 保留至本单元提交后，确认不再需要时删除（快照会随磁盘变化持续占用空间）
- Windows 旧本地仓库 `D:\Code\test-repo` 仍含 `fea339e`，与服务器历史已分叉，不要再从它 push；可删除，之后使用 `D:\Code\test-repo-restore`
- 本次恢复后服务器上的数据以 05-2 为新起点（3 个提交，最新为 `05-2: push after restore`），05-1 的 w2 备份不再与当前状态一致，05-3 将产生新的备份
- 干净环境恢复（软件层重装、发现清单遗漏）在阶段 6 进行
