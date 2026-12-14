# 07-3｜Ansible 自动化部署若依到阿里云 ECS

> 把 07-1 手动部署若依的步骤写成 Ansible 剧本，从 VM-A 一条命令部署到一台干净的阿里云 ECS，再用 07-2 的备份恢复数据。原则：**环境靠代码重建，数据靠备份恢复**。

---

## 1. 架构

```
VM-A 192.168.249.10（控制机：Ansible、实验 CA、war 包、备份副本）
   │ SSH（root + 密钥，ECS 已关闭密码登录）
   ▼
阿里云 ECS 47.114.82.228（Ubuntu 22.04，华东1 杭州）
   Nginx 1.18 :8443（TLS，证书由 VM-A 实验 CA 签发）
     └→ Tomcat 11.0.29 127.0.0.1:8080（若依 ROOT.war）
          └→ MySQL 8.0 localhost:3306（库 ry，账号 'ruoyi'@'localhost'）

Windows 浏览器（信任实验 CA）──https://47.114.82.228:8443──> ECS
```

| 项目 | 值 |
|---|---|
| 控制机 | VM-A，Ansible core 2.20，`community.mysql`、`community.crypto 3.0.5`；ECS 不装 Ansible |
| ECS | ecs.e-c1m4.large（2 vCPU、8 GiB），ESSD Entry 40 GiB，Ubuntu 22.04，按量付费，节省停机（再启动公网 IP 会变） |
| 安全组入方向 | TCP 22、TCP 8443、ICMP，来源均为 0.0.0.0/0（本机通过手机热点上网，出口 IP 不固定；22 端口靠关闭密码登录兜底，8443 靠若依登录密码兜底） |
| 软件 | MySQL `8.0.46-0ubuntu0.22.04.6`、OpenJDK 17 JRE（`openjdk-17-jre-headless`）、Tomcat 11.0.29、Nginx 1.18.0，版本由 apt 决定，剧本不写死（Tomcat 除外） |
| 访问地址 | `https://47.114.82.228:8443` |

---

## 2. 仓库文件

| 文件 | 作用 |
|---|---|
| [`ansible/inventory.ini`](../ansible/inventory.ini) | 清单：组 `ecs`，主机 `ruoyi-ecs`，`ansible_host` 为 ECS 公网 IP（IP 变了只改这里） |
| [`ansible/ruoyi.yml`](../ansible/ruoyi.yml) | 主剧本：从零部署环境，可反复运行 |
| [`ansible/restore.yml`](../ansible/restore.yml) | 恢复剧本：导入数据库和上传文件，**只在需要恢复时运行** |
| [`ansible/secrets.example.yml`](../ansible/secrets.example.yml) | 敏感变量示例；真实的 `secrets.yml` 在 `.gitignore` 中，不入库 |

运行（在 VM-A 的 `~/ansible/` 下，先把 `secrets.example.yml` 复制为 `secrets.yml` 并填入密码）：

```bash
ansible-playbook -i ~/ansible/inventory.ini ~/ansible/ruoyi.yml
ansible-playbook -i ~/ansible/inventory.ini ~/ansible/restore.yml   # 仅恢复时
```

---

## 3. 主剧本做了什么（`ruoyi.yml`）

| 顺序 | 任务 | 要点 |
|---|---|---|
| 1 | 安装并启动 MySQL、安装 PyMySQL | PyMySQL 供 `community.mysql` 模块使用；通过 unix socket 以 root 管理 |
| 2 | 创建 ry 库（utf8mb4）、`'ruoyi'@'localhost'` 账号 | 密码来自不入库的 `secrets.yml`，账号只允许本机连接 |
| 3 | 安装 Java 17 JRE | 只运行 war，不需要 JDK |
| 4 | 创建 tomcat 系统用户 | 无家目录、shell 为 `/usr/sbin/nologin` |
| 5 | 下载、解压 Tomcat | 版本只在 `vars: tomcat_version` 一处；从华为云镜像下载，用 Apache 官方 `.sha512` 校验；`creates` 保证只解压一次 |
| 6 | 写入 `tomcat.service` | 用环境变量 `SPRING_DATASOURCE_DRUID_MASTER_URL` 把数据库地址覆盖为 `localhost`，**war 包不改**，VM-A 与 ECS 用同一个包；systemd 中 `%` 需写成 `%%` |
| 7 | Tomcat 只监听 127.0.0.1 | `replace` 修改 `server.xml`（Tomcat 默认监听所有地址） |
| 8 | 创建上传目录、删除 Tomcat 自带应用、上传 war | 自带的 ROOT 会占用根路径，示例与管理程序有安全风险 |
| 9 | 安装 Nginx | |
| 10 | 生成私钥、证书申请、用实验 CA 签发证书 | 三个任务 `delegate_to: localhost`，在 VM-A 上完成；CA 私钥不离开 VM-A |
| 11 | 把证书和私钥送到 ECS | `/etc/ssl/certs/ruoyi-ecs.crt`（0644）、`/etc/ssl/private/ruoyi-ecs.key`（0600 root） |
| 12 | 写入 Nginx 配置、关闭默认站点 | `/etc/nginx/conf.d/ruoyi.conf` 监听 8443 ssl，反代到 `127.0.0.1:8080`；删除 `sites-enabled/default`，80 端口不再监听 |

**handler**：`重启 Tomcat`（服务文件、监听地址、war 变化时）、`重载 Nginx`（证书、私钥、Nginx 配置、默认站点变化时）。只有任务真的产生变化才触发，且每个 handler 每次运行只执行一次。

### 证书方案：剧本自动用实验 CA 签发

- ECS 用节省停机，公网 IP 每次启动都会变，证书 SAN 必须随之更新
- 证书申请的 SAN 取自清单：`IP:{{ hostvars[inventory_hostname]['ansible_host'] }}`。不用 `{{ ansible_host }}`，因为任务委托给 localhost 时它可能取到 localhost 的地址
- IP 变化后只需改清单、重跑主剧本：重新生成申请、重新签发、送到 ECS、重载 Nginx
- 生成的 `ecs.key`／`ecs.csr`／`ecs.crt` 放在 VM-A `~/lab-ca/`，不在仓库内
- 不采用的方案：ECS 自签名（浏览器无法验证身份，需手动放行）；在 ECS 上另建 CA（CA 私钥放在公网服务器上，且需再导入 Windows）；域名 + 正规证书（国内服务器一般需备案）

---

## 4. 恢复剧本（`restore.yml`）

- 单独成文件：主剧本会反复运行，若包含导入，每次都会覆盖数据
- 固定读取 VM-A `~/restore/` 下的 `ruoyi-db.sql`、`ruoyi-files.tar.gz`，要用哪份备份就把哪份复制进去（本次使用 `20261209-1300`）
- 步骤：SQL 传到 ECS `/tmp` → `mysql_db state: import` 导入 ry 库 → 上传文件包解压到 `/`（包内路径为 `opt/ruoyi/uploadPath/...`）→ 上传目录属主改为 tomcat → 重启 Tomcat

---

## 5. 验证

| 检查 | 结果 |
|---|---|
| 恢复后在 ECS 本机访问 `http://127.0.0.1:8080/login` | `200` |
| ECS 本机 `nginx -t`，访问 `https://127.0.0.1:8443/login`（`-k`） | 配置检查通过，`200` |
| `ss -tlnp` 查看 Nginx 监听 | 只有 `0.0.0.0:8443`，无 80 |
| 签发的证书 | issuer `CN=gitea-ops-lab Lab CA`，SAN `IP Address:47.114.82.228`，有效期 365 天 |
| Windows 浏览器访问 `https://47.114.82.228:8443` | 无证书警告；admin 登录成功；用户列表与 VM-A 数据一致；头像正常显示 |
| 主剧本第二遍运行 | `changed=0`、`failed=0`，无 handler 执行（幂等） |

---

## 6. 问题记录

**浏览器 400 Bad Request**
- 现象：`The plain HTTP request was sent to HTTPS port`
- 原因：地址栏是 `http://47.114.82.228:8443`，用明文 HTTP 访问了 HTTPS 端口
- 解决：使用 `https://`；Nginx 配置无需修改

**“安装nginx”任务报 ok，但 Nginx 并未安装**
- 现象：新任务第一次运行就是 `ok`；`dpkg.log` 中没有安装记录，`systemctl is-active nginx` 为 `inactive`
- 原因：任务照“安装 MySQL”复制，`name:` 仍是 `mysql-server`（Ansible 只认 `name:`，不看任务标题）
- 解决：改为 `nginx` 后显示 `changed`
- 经验：新增的安装类任务第一次运行应为 `changed`，若是 `ok` 要先核对

**运行剧本漏写 `-i`**
- 现象：`No inventory was parsed`，并把 `inventory.ini` 当剧本解析，报 `YAML parsing failed`
- 原因：`ansible-playbook` 把不带 `-i` 的文件都当作剧本
- 解决：清单前加 `-i`

**数据库地址覆盖**
- 若依 war 中数据库主机写的是 VM-B `192.168.249.20`；服务文件加入环境变量后，日志报错从连接失败变为 `Table 'ry.sys_config' doesn't exist`，说明已连上 ECS 本机库，导入数据后正常

**运行时警告（未处理）**
- “创建 ry 库”出现 `community.mysql` 内部使用 `to_native` 的 DEPRECATION WARNING（ansible-core 2.24 移除），属模块自身问题，不影响结果
- Gathering Facts 提示自动发现的 Python 解释器 `/usr/bin/python3.10`，不影响结果

---

## 7. 已知限制

- ECS 公网 IP 每次启动都变：要手动改清单、首次 SSH 确认主机指纹，再重跑主剧本以重签证书
- 安全组 22、8443 对 0.0.0.0/0 开放；8443 只靠若依登录密码保护
- `secrets.yml` 未用 ansible-vault 加密，只靠不入库保护；剧本运行依赖 VM-A 上的该文件
- 主剧本依赖 VM-A 本地文件（war、实验 CA、`secrets.yml`），换控制机需一并迁移
- Tomcat 升级：改 `tomcat_version` 不会重新解压（`creates` 跳过），升级需另行处理
- 恢复剧本不幂等（每次导入覆盖），也未做导入前校验
- 未做：ECS 上的备份、巡检与监控；VPC 规划；OSS 异地备份（留给 07-4）
