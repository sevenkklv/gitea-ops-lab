# 部署文档：Gitea + MySQL + Nginx/HTTPS + Redis + 监控 + 若依

本文按**最终状态**整理部署顺序：从两台装好 Ubuntu Server 的空机器开始，照做即可得到与本项目相同的环境。它把 02～05 各单元分散的步骤合并在一起，顺序与当时的实际操作顺序不完全相同（例如当时先用 3000 端口初始化 Gitea、后来才加 Nginx 和 HTTPS；这里直接按最终架构部署）。

- 每一步的原因、当时遇到的问题和证据，见“来源”指向的单元文档
- 文中所有配置文件都有仓库副本，部署时从仓库复制，不要凭记忆重写
- 密码、私钥不进仓库：文中生成密码的命令每次结果不同，生成后写进对应的 `.env`
- **本文未在全新环境中完整复现过**（项目只做过原地恢复，见 `docs/05-2-restore-in-place.md`），按记录整理；照做时以实际输出为准

## 0. 架构与清单

```
Windows（浏览器、Git，已信任实验 CA）
   │ https://192.168.249.10/        （http 80 → 301 → https 443）
   ▼
VM-A gitea-app-01  192.168.249.10
   Nginx（apt，systemd）  :80 / :443 / :8443
     ├─ :443  proxy_pass → 127.0.0.1:3000（Gitea）
     └─ :8443 proxy_pass → 127.0.0.1:8080（Tomcat / 若依）
   Compose 项目 gitea（/opt/gitea）
     ├─ gitea        docker.gitea.com/gitea:28.1.0   127.0.0.1:3000
     └─ redis        redis:8.10.2                    不发布端口，仅容器网络内访问
   Compose 项目 monitoring（/opt/monitoring）
     ├─ prometheus   prom/prometheus:v3.13.3         127.0.0.1:9090
     ├─ grafana      grafana/grafana:13.3.0          192.168.249.10:3001
     └─ blackbox     prom/blackbox-exporter:v0.29.1  不发布端口（探测 Gitea 与若依的 HTTPS 地址）
   Tomcat 11.0.29（systemd）  127.0.0.1:8080，运行若依 ROOT.war
   node_exporter（apt，systemd）  :9100
   备份脚本、巡检脚本（cron）
        │ MySQL 3306
        ▼
VM-B gitea-db-01  192.168.249.20
   MySQL 8.4.11（apt，systemd）  127.0.0.1:3306、192.168.249.20:3306（库 gitea、ry）
   node_exporter（apt，systemd）  :9100
```

| 项 | VM-A | VM-B |
|---|---|---|
| 系统 | Ubuntu Server 26.04.1 LTS | 同左 |
| 资源 | 2 vCPU、4 GB 内存、60 GB 磁盘 | 2 vCPU、2 GB 内存、40 GB 磁盘 |
| 网络 | VMware NAT（VMnet8，`192.168.249.0/24`），网卡 `ens33` | 同左 |
| 地址 | `192.168.249.10/24` | `192.168.249.20/24` |
| 网关 / DNS | `192.168.249.2` | 同左 |
| 普通用户 | `zheng`（UID 1000） | `zheng` |
| 时区 | `Etc/UTC` | 同左 |

| 仓库文件 | 部署位置 |
|---|---|
| `configs/vm-b/mysql/zz-gitea-lab.cnf` | VM-B `/etc/mysql/mysql.conf.d/zz-gitea-lab.cnf` |
| `sql/02-3-gitea-db.sql` | VM-B 上运行一次 |
| `sql/07-1-ruoyi-db.sql` | VM-B 上运行一次 |
| `configs/vm-a/gitea/compose.yaml`、`.env.example` | VM-A `/opt/gitea/compose.yaml`、`/opt/gitea/.env` |
| `configs/vm-a/nginx/gitea` | VM-A `/etc/nginx/sites-available/gitea` |
| `configs/vm-a/nginx/ruoyi` | VM-A `/etc/nginx/sites-available/ruoyi` |
| `configs/vm-a/systemd/tomcat.service` | VM-A `/etc/systemd/system/tomcat.service` |
| `certs/gitea.ext`、`certs/ca.crt` | 签发证书时使用；`ca.crt` 导入 Windows |
| `configs/vm-a/monitoring/compose.yaml`、`prometheus.yml`、`blackbox.yml`、`.env.example` | VM-A `/opt/monitoring/` |
| `scripts/gitea-backup.sh`、`scripts/gitea-check.sh` | VM-A `/usr/local/sbin/` |
| `configs/vm-a/cron/*`、`configs/vm-a/logrotate/*` | VM-A `/etc/cron.d/`、`/etc/logrotate.d/` |

部署顺序：1 系统与网络 → 2 VM-B MySQL → 3 VM-A Docker → 4 Gitea 与 Redis 容器 → 5 Nginx → 6 HTTPS → 7 Gitea 初始化与业务验证 → 8 监控 → 9 Tomcat 与若依 → 10 运维脚本 → 11 重启验证。

---

## 1. 系统与网络（两台）

来源：`PROJECT_STATUS.md` 01-1～01-3

1. 用 `ubuntu-26.04.1-live-server-amd64.iso`（先核对 SHA256）安装，磁盘使用 LVM，安装时勾选 OpenSSH Server，创建用户 `zheng`
2. 固定 IPv4：编辑 `/etc/netplan/00-installer-config.yaml`（先备份），VM-A 内容如下，VM-B 只把地址改为 `192.168.249.20/24`。仓库未收录原文件，以下按记录的值整理：

   ```yaml
   network:
     version: 2
     ethernets:
       ens33:
         dhcp4: false
         addresses:
           - 192.168.249.10/24
         routes:
           - to: default
             via: 192.168.249.2
         nameservers:
           addresses:
             - 192.168.249.2
   ```

   ```bash
   sudo netplan generate        # 检查语法
   sudo netplan try             # 试应用，不确认会自动回滚；SSH 中改 IP 会断开，用 VMware 控制台操作
   ```

   固定地址选在 VMware DHCP 地址池（`.128`～`.254`）之外
3. 验证：`ip -br address`、`ip route`、两台互相 `ping`，重启后再确认一次地址不变

## 2. VM-B：MySQL

来源：`PROJECT_STATUS.md` 02-1、02-3；`docs/02-4-mysql-cross-host.md`

1. 安装（Ubuntu 官方源，本项目实际版本 8.4.11）：

   ```bash
   sudo apt update && sudo apt upgrade
   apt-cache policy mysql-server
   sudo apt install mysql-server
   systemctl status mysql        # 期望 enabled + active (running)
   ```

   `root@localhost` 默认使用 `auth_socket`，只能 `sudo mysql` 登录，不设密码
2. 开放内网监听：把 `configs/vm-b/mysql/zz-gitea-lab.cnf` 放到 `/etc/mysql/mysql.conf.d/zz-gitea-lab.cnf`（内容：`[mysqld]` 下 `bind-address = 127.0.0.1,192.168.249.20`），不修改安装包自带的 `mysqld.cnf`

   ```bash
   sudo systemctl restart mysql
   sudo ss -tlnp | grep 3306     # 期望 127.0.0.1:3306 与 192.168.249.20:3306
   ```

   回退：删除该文件后重启 MySQL
3. 建库与应用账号：生成密码并记下（之后写进 VM-A 的 `/opt/gitea/.env`），把 `sql/02-3-gitea-db.sql` 复制到 VM-B 后运行：

   ```bash
   openssl rand -hex 20                  # 生成 Gitea 数据库密码
   read -s GITEA_DB_PASSWORD             # 粘贴上面的密码后回车
   [ -n "$GITEA_DB_PASSWORD" ] && sed "s/__GITEA_DB_PASSWORD__/$GITEA_DB_PASSWORD/" 02-3-gitea-db.sql | sudo mysql -t
   ```

   结果：库 `gitea`（`utf8mb4` / `utf8mb4_bin`），账号 `'gitea'@'192.168.249.10'`（只允许 VM-A 来源），只授予 `gitea.*`。脚本末尾的三条查询用来核对。Gitea 首次启动后会把库排序规则改为 `utf8mb4_0900_as_cs`，属正常现象
4. 跨机验证（VM-A）：

   ```bash
   sudo apt install mysql-client
   mysql -h 192.168.249.20 -u gitea -p   # 登录成功；SHOW DATABASES 只看到 gitea 与系统 schema
   ```

   报错按层判断：`2003 (111)` 监听 → `1045` 认证 → `1044` 授权（见 `docs/06-2-fault-cases.md` 案例 2）

## 3. VM-A：Docker Engine 与 Compose

来源：`PROJECT_STATUS.md` 03-1

按 Docker 官方文档从 `download.docker.com` 安装（不用 Ubuntu 源的 `docker.io`）。具体命令以安装时的官方文档为准，本项目当时的做法：

```bash
sudo apt-get update
sudo apt-get install ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
sudo apt-get update
sudo apt-get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo docker run hello-world
```

- 本项目实际版本：Docker Engine 29.9.0、Compose 插件 v5.6.0
- 不把 `zheng` 加入 `docker` 组（该组权限近似 root），docker 命令统一加 `sudo`
- 拉取镜像需要 VM-A 能访问镜像仓库，网络不通时 `docker pull` 会失败

## 4. VM-A：Gitea 与 Redis 容器

来源：`PROJECT_STATUS.md` 03-2；`docs/04-1-redis-cache.md`；`docs/03-5-stage3-closeout.md`

1. 项目目录（`/opt` 本身保持 root，项目目录交给 zheng；`data/` 先手动建好，保证属于 zheng，与容器内 `USER_UID/GID=1000` 一致）：

   ```bash
   sudo mkdir /opt/gitea
   sudo chown zheng:zheng /opt/gitea
   mkdir /opt/gitea/data
   ```

2. 密码文件 `/opt/gitea/.env`（权限 600，不进仓库），两行：`GITEA_DB_PASSWD=` 后接第 2 节生成的数据库密码；`REDIS_PASSWORD=` 后接新生成的 Redis 密码（用十六进制，因为它要拼进 `redis://:密码@...` 地址，`@`、`:`、`/` 会破坏解析）：

   ```bash
   openssl rand -hex 16          # 生成 Redis 密码
   nano /opt/gitea/.env
   chmod 600 /opt/gitea/.env
   ```

3. 把仓库的 `configs/vm-a/gitea/compose.yaml` 复制为 `/opt/gitea/compose.yaml`。要点：
   - `gitea`（服务名与容器名相同）：镜像 `docker.gitea.com/gitea:28.1.0`；数据库指向 `192.168.249.20:3306`，密码取 `${GITEA_DB_PASSWD}`；`ROOT_URL=https://192.168.249.10/`；缓存 `ADAPTER=redis`、`HOST=redis://:${REDIS_PASSWORD}@redis:6379/0`；端口只发布到 `127.0.0.1:3000`；挂载 `./data:/data` 与 `/etc/localtime`（Ubuntu 26.04 没有 `/etc/timezone`，不要挂载）；Git SSH 暂缓，未发布 22 端口
   - `redis`（服务名与容器名相同）：`--requirepass ${REDIS_PASSWORD}`，`--save ""`、`--appendonly no` 关闭持久化（纯缓存，不需要备份），不发布端口，与 gitea 同在网络 `gitea`
   - `REVERSE_PROXY_TRUSTED_PROXIES=172.18.0.1`：信任 Docker 网络网关，Gitea 才会采信 Nginx 传来的真实 IP。**这个地址取决于 Docker 实际分配的网段**，启动后要核对（第 4 步）
4. 检查并启动（必须在 `/opt/gitea` 下执行）：

   ```bash
   cd /opt/gitea
   sudo docker compose config          # 检查语法与变量替换；有 WARN 说明 .env 变量没取到
   sudo docker compose up -d
   sudo docker compose ps              # gitea、redis 都是 Up
   sudo docker network inspect gitea_gitea | grep Gateway   # 应为 172.18.0.1；不同则改 compose 后再 up -d
   ```

   - Gitea 启动时必须连上 Redis，Redis 密码错误会导致 Gitea 重启循环（`docker logs gitea` 出现 `[F] cache.Init failed: NOAUTH`）
   - 此时 3000 只在本机监听，浏览器还访问不到，网页初始化放到第 7 节
   - 改了 `compose.yaml` 或 `.env` 要用 `up -d` 重建，`restart` 不会读取新配置

## 5. VM-A：Nginx 反向代理

来源：`docs/03-3-nginx-reverse-proxy.md`、`docs/03-5-stage3-closeout.md`

1. 安装（Ubuntu 源，本项目实际版本 1.28.3）：

   ```bash
   apt-cache policy nginx
   sudo apt install nginx
   ```

2. 网站配置：把仓库的 `configs/vm-a/nginx/gitea` 复制为 `/etc/nginx/sites-available/gitea`。它已经包含第 6 节的 HTTPS 设置，所以**先完成第 6 节签发证书，再启用**；否则 `nginx -t` 会因为找不到证书失败。配置要点：80 只做 `301` 跳转到 https；443 `listen ssl`，TLS 1.2/1.3；`proxy_pass http://127.0.0.1:3000`；`proxy_http_version 1.1`（WebSocket 需要）；传递 `Host`、`X-Real-IP`、`X-Forwarded-For`、`X-Forwarded-Proto`、`Upgrade`、`Connection`；`client_max_body_size 512M`
3. 启用（证书就位后）：

   ```bash
   sudo ln -s /etc/nginx/sites-available/gitea /etc/nginx/sites-enabled/gitea
   sudo rm /etc/nginx/sites-enabled/default      # 只删链接，sites-available/default 保留
   sudo nginx -t                                 # 必须 sudo：要读取只有 root 可读的私钥
   sudo systemctl reload nginx
   sudo ss -tlnp | grep -E ':80|:443|:3000'      # nginx 80/443，docker-proxy 127.0.0.1:3000
   ```

   - 先 `nginx -t` 再 `reload`；配置有错时 reload 会被拒绝，继续使用旧配置
   - 不用 ufw 限制 3000：Docker 发布的端口会绕过 ufw，所以在 compose 里把端口绑定到 `127.0.0.1`，从源头限制
   - Nginx 请求错误在 `/var/log/nginx/error.log`，不在 `journalctl`

## 6. HTTPS：实验 CA 与客户端信任

来源：`docs/03-4-https-git.md`

VM-A 只有内网 IP，公共 CA 无法签发证书，所以自建实验 CA，用它签发 Nginx 证书，再让 Windows 信任这个 CA。

1. 生成 CA（VM-A，`~/lab-ca`，目录 700）：

   ```bash
   mkdir -m 700 ~/lab-ca && cd ~/lab-ca
   openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
     -keyout ca.key -out ca.crt \
     -subj "/CN=gitea-ops-lab Lab CA" \
     -addext "basicConstraints=critical,CA:TRUE" \
     -addext "keyUsage=critical,keyCertSign,cRLSign"
   chmod 600 ca.key
   ```

2. 签发 Nginx 证书（把仓库的 `certs/gitea.ext` 复制到 `~/lab-ca`，其中 `subjectAltName = IP:192.168.249.10`，必须是 `IP:` 类型）：

   ```bash
   openssl req -new -newkey rsa:2048 -nodes \
     -keyout gitea.key -out gitea.csr -subj "/CN=192.168.249.10"
   openssl x509 -req -in gitea.csr \
     -CA ca.crt -CAkey ca.key -CAcreateserial \
     -out gitea.crt -days 365 -sha256 -extfile gitea.ext
   openssl verify -CAfile ca.crt gitea.crt       # 期望 gitea.crt: OK
   ```

3. 放到 Nginx 目录（私钥**移动**过去，家目录不留副本）：

   ```bash
   sudo mkdir /etc/nginx/ssl
   sudo cp gitea.crt /etc/nginx/ssl/
   sudo mv gitea.key /etc/nginx/ssl/
   sudo chown root:root /etc/nginx/ssl/gitea.*
   sudo chmod 644 /etc/nginx/ssl/gitea.crt
   sudo chmod 600 /etc/nginx/ssl/gitea.key
   ```

   然后回到第 5 节第 3 步启用 Nginx 配置
4. Windows 信任：把 `ca.crt` 复制到 Windows，导入“当前用户 → 受信任的根证书颁发机构”，重启浏览器。只导入 CA 证书，不涉及私钥。导入前浏览器报 `NET::ERR_CERT_AUTHORITY_INVALID`，导入后显示“连接是安全的”。Git for Windows 无需额外配置
5. 有效期：`gitea.crt` 365 天、CA 10 年。巡检脚本检查 `gitea.crt` 剩余天数（不足 30 天记 FAIL）

实验简化：CA 私钥与服务器同机且无口令；两把私钥都不进仓库，但必须纳入备份（`~/lab-ca/`、`/etc/nginx/ssl/`）。

## 7. Gitea 初始化与业务验证

来源：`PROJECT_STATUS.md` 03-2；`docs/03-4-https-git.md`；`docs/03-5-stage3-closeout.md`

1. Windows 浏览器访问 `https://192.168.249.10/`，出现 Gitea 安装页。数据库设置已由环境变量填好，核对站点 URL 为 `https://192.168.249.10/`；勾选“仅管理员可创建账号”（关闭自助注册）；创建管理员 `zheng-admin`
2. 业务验证：

   | 项 | 方法 | 期望 |
   |---|---|---|
   | 读写 | 建私有仓库，Windows `git clone https://192.168.249.10/zheng-admin/test-repo.git`，提交并 `git push`，网页修改后 `git pull` | 全部成功，无证书警告 |
   | 未登录 | 无痕窗口访问私有仓库 | 看不到内容 |
   | 已登录无权限 | 管理后台建普通用户 `tester1`，用它访问私有仓库 | `404` |
   | 公开仓库、工单、附件 | 建公开仓库、工单并上传附件 | 正常 |
   | 真实 IP | `sudo docker logs -n 30 gitea` | 请求来源为 `192.168.249.1`，不是 `172.18.0.1` |
   | 缓存 | `sudo docker exec redis redis-cli -a 密码 dbsize` 在访问仓库页面后大于 0 | Gitea 确实在用 Redis |

## 8. 监控：node_exporter + Prometheus + Grafana

来源：`docs/05-5-monitoring-alert.md`

1. 两台 VM 安装 node_exporter（Ubuntu 源，本项目实际版本 1.10.2-1；装完自动 enabled 并运行，监听 `[::]:9100`）：

   ```bash
   apt-cache policy prometheus-node-exporter
   sudo apt install prometheus-node-exporter
   systemctl status prometheus-node-exporter --no-pager
   curl -s http://127.0.0.1:9100/metrics | head -n 5
   ```

2. VM-A 项目目录：

   ```bash
   sudo mkdir /opt/monitoring
   sudo chown zheng:zheng /opt/monitoring
   ```

3. 把仓库 `configs/vm-a/monitoring/` 的 `compose.yaml`、`prometheus.yml` 复制到 `/opt/monitoring/`。新建 `/opt/monitoring/.env`（600），两行：`SMTP_USER=` 后接 163 邮箱地址，`SMTP_PASSWORD=` 后接该邮箱的 SMTP 授权码（在 163 网页版“设置 → POP3/SMTP/IMAP”开启 SMTP 后生成，不是登录密码）
   - `prometheus.yml`：每 15 秒抓取任务 `node` 的两个目标 `192.168.249.10:9100`、`192.168.249.20:9100`（Prometheus 在容器里，不能用 `localhost`）
   - `compose.yaml`：Prometheus 只发布 `127.0.0.1:9090`；Grafana 发布 `192.168.249.10:3001`（3000 已被 Gitea 占用）；数据用命名卷；邮件通过 `GF_SMTP_*` 环境变量登录 `smtp.163.com:465`
4. 启动与检查：

   ```bash
   cd /opt/monitoring
   sudo docker compose up -d
   sudo docker compose ps
   curl -s http://127.0.0.1:9090/api/v1/targets | grep -o '"health":"[a-z]*"'   # 两行 "health":"up"
   ```

5. Grafana（浏览器 `http://192.168.249.10:3001`，初始 `admin` / `admin`，首次登录改密码）：
   - 数据源：Prometheus，URL `http://prometheus:9090`（同一 Compose 项目内用服务名访问），Save & test
   - 仪表盘：Import 编号 `1860`（Node Exporter Full）
   - 联系点：`163-email`，Integration 为 Email，收件人为本人 163 邮箱，点 Test 确认收到邮件
   - 告警规则 `NodeDown`：查询 `up{job="node"}`；条件 **Is below 1**（不要保留默认的 Is above 0）；文件夹 `gitea-lab`，评估组 `node` 每 30s；Pending period 1m；联系点 `163-email`
6. 验证：VM-B `sudo systemctl stop prometheus-node-exporter` → 2～3 分钟内收到告警邮件；`start` 后收到恢复邮件

Grafana 里的数据源、仪表盘、联系点、告警规则保存在 `grafana-data` 卷中，没有纳入备份，重建时按本节手动配置。

## 9. VM-A：Tomcat 与若依（Java 应用）

来源：`docs/07-ruoyi.md`；Tomcat 安装方式与 `ansible/ruoyi.yml` 相同

若依（RuoYi 4.8.3 单体版）打成 war 包，由 Tomcat 运行，只监听本机 8080；Nginx 8443 提供 HTTPS（与 Gitea 共用第 6 节的证书）；数据库用 VM-B 上单独的 `ry` 库。

1. **VM-B 建库与账号**：生成密码并记下（之后写进若依源码配置和 `/etc/ruoyi-backup.env`），把 `sql/07-1-ruoyi-db.sql` 复制到 VM-B 后运行：

   ```bash
   openssl rand -hex 16                  # 生成若依数据库密码
   read -s RUOYI_DB_PASSWORD             # 粘贴上面的密码后回车
   [ -n "$RUOYI_DB_PASSWORD" ] && sed "s/__RUOYI_DB_PASSWORD__/$RUOYI_DB_PASSWORD/" 07-1-ruoyi-db.sql | sudo mysql -t
   ```

   结果：库 `ry`（`utf8mb4` / `utf8mb4_general_ci`），账号 `'ruoyi'@'192.168.249.10'`，只授予 `ry.*`。VM-B 的 3306 已在第 2 节对 VM-A 开放，无需再改

2. **VM-A 打包环境**（Ubuntu 源；本项目实际版本 OpenJDK 17.0.21、Maven 3.9.12）：

   ```bash
   sudo apt install openjdk-17-jdk-headless maven
   mvn -v                                # 期望 Apache Maven 3.9.x，Java version 17
   ```

3. **源码修改、建表与打包**：若依源码放在 VM-A `~/RuoYi`，修改 4 个文件（详见 `docs/07-ruoyi.md` 第 1 节）：

   | 文件 | 改动 |
   |---|---|
   | `ruoyi-admin/pom.xml` | 打包方式改为 war；`spring-boot-starter-tomcat` 设为 provided |
   | `ruoyi-admin/src/main/resources/application-druid.yml` | 数据库主机 `192.168.249.20`、用户 `ruoyi`、第 1 步的密码（真实密码只在 VM-A 源码里，不进仓库） |
   | `ruoyi-admin/src/main/resources/logback.xml` | `log.path=/opt/tomcat/logs/ruoyi`（默认 `/home/ruoyi/logs` 不存在会导致启动失败） |
   | `ruoyi-admin/src/main/resources/application.yml` | `ruoyi.profile=/opt/ruoyi/uploadPath`（默认是 Windows 路径） |

   导入若依自带的建表脚本，然后打包：

   ```bash
   mysql -h 192.168.249.20 -u ruoyi -p ry < ~/RuoYi/sql/ry_20261117.sql
   mysql -h 192.168.249.20 -u ruoyi -p ry < ~/RuoYi/sql/quartz.sql
   cd ~/RuoYi && mvn clean package -DskipTests
   ls -lh ~/RuoYi/ruoyi-admin/target/ruoyi-admin.war
   ```

4. **安装 Tomcat 11.0.29**（华为云镜像下载，用 Apache 官方 sha512 校验）：

   ```bash
   sudo useradd --system --no-create-home --shell /usr/sbin/nologin tomcat
   cd /tmp
   curl -fLO https://repo.huaweicloud.com/apache/tomcat/tomcat-11/v11.0.29/bin/apache-tomcat-11.0.29.tar.gz
   curl -fLO https://archive.apache.org/dist/tomcat/tomcat-11/v11.0.29/bin/apache-tomcat-11.0.29.tar.gz.sha512
   sha512sum -c apache-tomcat-11.0.29.tar.gz.sha512        # 期望 OK
   sudo mkdir /opt/tomcat
   sudo tar -xzf apache-tomcat-11.0.29.tar.gz -C /opt/tomcat --strip-components=1
   sudo sed -i 's/<Connector port="8080"/<Connector address="127.0.0.1" port="8080"/' /opt/tomcat/conf/server.xml
   sudo rm -rf /opt/tomcat/webapps/*                       # 删除自带的 ROOT、docs、examples、manager 等示例应用
   sudo chown -R tomcat:tomcat /opt/tomcat
   sudo mkdir -p /opt/ruoyi/uploadPath
   sudo chown tomcat:tomcat /opt/ruoyi/uploadPath
   ```

   上传目录不放在 `webapps/ROOT/` 里：重新部署时 Tomcat 会删掉并重新解压该目录

5. **部署 war 并启动**：把仓库的 `configs/vm-a/systemd/tomcat.service` 复制为 `/etc/systemd/system/tomcat.service`（`User=tomcat`，`-Xms256m -Xmx512m`，`Restart=on-failure`），然后：

   ```bash
   sudo cp ~/RuoYi/ruoyi-admin/target/ruoyi-admin.war /opt/tomcat/webapps/ROOT.war
   sudo chown tomcat:tomcat /opt/tomcat/webapps/ROOT.war
   sudo systemctl daemon-reload
   sudo systemctl enable --now tomcat
   sudo ss -tlnp | grep 8080                                # 期望只有 127.0.0.1:8080
   curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8080/login   # 期望 200
   ```

   - 若依启动需要半分钟以上，刚启动时 curl 失败属正常，稍等再试
   - 返回 404 且日志里部署只用了几秒，说明应用启动失败：`sudo journalctl -u tomcat` 过滤 `error`／`caused by` 找原因（见 `docs/07-ruoyi.md` 第 2 节）

6. **Nginx 8443**：把仓库的 `configs/vm-a/nginx/ruoyi` 复制为 `/etc/nginx/sites-available/ruoyi`（监听 8443 ssl，证书用第 6 节的 `gitea.crt`／`gitea.key`，`proxy_pass http://127.0.0.1:8080`，`proxy_redirect http:// https://`），启用：

   ```bash
   sudo ln -s /etc/nginx/sites-available/ruoyi /etc/nginx/sites-enabled/ruoyi
   sudo nginx -t
   sudo systemctl reload nginx
   sudo ss -tlnp | grep 8443                                # 期望 nginx
   ```

7. **验证**：Windows 浏览器访问 `https://192.168.249.10:8443`（必须写 `https://`，用 `http://` 访问 8443 会返回 400），无证书警告；用默认账号 `admin` 登录后**立即修改默认密码**；上传头像后，VM-A 的 `/opt/ruoyi/uploadPath/avatar/` 下出现文件，属主 tomcat

8. **接入监控**：仓库中的 `prometheus.yml` 已包含 blackbox 探测目标 `https://192.168.249.10:8443/`，SiteDown 告警自动覆盖；停 Tomcat 应收到 SiteDown 告警邮件

## 10. 运维脚本

来源：`docs/05-3-backup-script.md`、`docs/05-4-check-script.md`

先把仓库的 `scripts/` 与 `configs/vm-a/` 复制到 VM-A 的 `~/gitea-ops-lab/`（同样的目录结构），再执行：

```bash
cd ~/gitea-ops-lab
sudo cp scripts/gitea-backup.sh scripts/gitea-check.sh /usr/local/sbin/
sudo chown root:root /usr/local/sbin/gitea-backup.sh /usr/local/sbin/gitea-check.sh
sudo chmod 755 /usr/local/sbin/gitea-backup.sh /usr/local/sbin/gitea-check.sh
sudo cp configs/vm-a/cron/gitea-backup configs/vm-a/cron/gitea-check /etc/cron.d/
sudo cp configs/vm-a/logrotate/gitea-backup configs/vm-a/logrotate/gitea-check /etc/logrotate.d/
```

cron 与 logrotate 的文件同名但内容不同，分别来自两个目录。

备份脚本还会导出若依的库，需要若依数据库密码文件（root，600，不进仓库），内容一行：`RUOYI_DB_PASSWD=` 后接第 9 节第 1 步的密码：

```bash
sudo install -m 600 -o root -g root /dev/null /etc/ruoyi-backup.env
sudo nano /etc/ruoyi-backup.env
```

- 备份：每天 UTC 13:00 以 root 运行，停 Gitea → 远程 `mysqldump` VM-B → `tar` 打包 `/opt/gitea` 等 → 启动 Gitea；之后导出 `ry` 库、打包 `/opt/ruoyi/uploadPath`（不停 Tomcat）。保存在 `/var/backups/gitea/`，保留 7 份
- 巡检：每次开机等待 120 秒后运行一次，11 项检查（含 tomcat 服务与 `https://192.168.249.10:8443/login` 返回 200），日志 `/var/log/gitea-check.log`
- 手动各运行一次，确认日志无 FAIL：`sudo /usr/local/sbin/gitea-backup.sh`、`sudo /usr/local/sbin/gitea-check.sh`
- cron 文件必须用 root 权限写入 `/etc/cron.d/`；开机后用 `journalctl -u cron -b` 确认有 `CMD` 记录

## 11. 重启验证

两台 VM 同时 `sudo reboot`，不做任何手动操作：

- VM-B：`systemctl status mysql`、`systemctl status prometheus-node-exporter` 为 running
- VM-A：`sudo docker ps` 五个容器都是 Up（`restart: always`）；`systemctl status tomcat` 为 running；`sudo ss -tlnp` 有 80、443、8443、`127.0.0.1:3000`、`127.0.0.1:8080`、9100
- Windows：`https://192.168.249.10/` 正常、无证书警告，`git pull` 正常；`https://192.168.249.10:8443` 能登录若依；Grafana 告警规则全部 Normal
- 约 2 分钟后 `/var/log/gitea-check.log` 出现一轮全部 OK 的巡检

## 12. 日常注意

- VM 学完用 `sudo poweroff` 正常关机，不要挂起（见 `docs/06-2-fault-cases.md` 补充案例 3）；开 VM 时关闭宿主机上不用的大程序
- 改配置前先备份，改完先检查（`nginx -t`、`docker compose config`），出问题先回滚
- `docker compose` 命令用**服务名**，`docker` 命令用**容器名**。本项目两者相同：`gitea`、`redis`、`prometheus`、`grafana`（统一前 Gitea 服务名为 `server`、Redis 容器名为 `gitea-redis`，03～06-2 的单元文档与故障案例保留当时的名称）
- 忘了文件在哪：`sudo docker compose ls` 看 Compose 文件位置，`sudo docker inspect 容器名` 看挂载

## 13. 已知限制

- 未在全新环境中按本文完整复现；第 9 节若依按 07 单元记录与 07-3 剧本整理，VM-A 上的若依当时是手动部署，未按本节重装验证
- Git SSH 链路未配置
- Grafana 走 HTTP，未经 Nginx/HTTPS；node_exporter 9100 无认证对局域网开放；VM-B 防火墙状态未检查
- 监控与被监控同在 VM-A，VM-A 宕机时无法告警
- CA 私钥与服务器同机、无口令；`redis-cli -a`、`mysql -p` 把密码写在命令行（实验简化）
