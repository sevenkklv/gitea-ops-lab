# 03-4｜HTTPS、Git 读写链路与重启验证记录

- 日期：2026-10-19 至 2026-10-20（VM 日志时间为 UTC）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Nginx 1.28.3 + Gitea 28.1.0 容器；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- 访问端：Windows 宿主机（VMware NAT 中为 192.168.249.1），Chrome、Git for Windows
- 以下输出均为实际操作结果的节选。“已确认”表示该项实际操作并核对了结果，本文未保留原始输出

## 1. 目标与最终结构

目标：Gitea 只能通过 HTTPS 访问，客户端**真正信任**证书，不采用关闭校验的做法；Gitea 的站点地址与实际访问地址一致；用 Git 完成读写；两台主机重启后服务和数据自动恢复。

```
Windows（Chrome / Git，已信任实验 CA）
   │  https://192.168.249.10/          （443，TLS）
   │  http://192.168.249.10/  ──301──► https
   ▼
Nginx（VM-A，出示 gitea.crt，私钥 gitea.key 仅 root 可读）
   │  proxy_pass http://127.0.0.1:3000   （本机明文，不出 VM-A）
   ▼
docker-proxy 127.0.0.1:3000 ► gitea 容器 ► VM-B 192.168.249.20:3306（MySQL）
```

## 2. 证书方案：自建实验 CA

VM-A 只有内网 IP，没有域名，公共 CA（如 Let's Encrypt）无法签发证书。因此我们自建一个实验 CA，用它签发服务器证书，然后让 Windows 信任这个 CA。这比直接信任一张自签名服务器证书更接近企业内网的做法。

| 对象 | 私钥（保密） | 证书（公开） | 位置 |
|---|---|---|---|
| 实验 CA `gitea-ops-lab Lab CA` | `ca.key`（4096 位 RSA） | `ca.crt`，有效期 10 年 | VM-A `~/lab-ca/`，目录权限 `700`，`ca.key` 权限 `600`；`ca.crt` 副本在仓库 `certs/ca.crt` |
| Nginx 服务器证书 | `gitea.key`（2048 位 RSA） | `gitea.crt`，有效期 365 天，SAN `IP:192.168.249.10` | VM-A `/etc/nginx/ssl/`，均为 `root:root`；证书 `644`，私钥 `600` |

**实验环境简化**：
- CA 私钥与服务器放在同一台 VM，且未设置口令（`-nodes`）。在企业环境中，CA 私钥应放在单独的受控环境中。
- 两把私钥都**不进仓库**。

### 2.1 生成实验 CA（VM-A，`~/lab-ca`）

```bash
openssl req -x509 -newkey rsa:4096 -sha256 -days 3650 -nodes \
  -keyout ca.key -out ca.crt \
  -subj "/CN=gitea-ops-lab Lab CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign"
```

仓库副本 `certs/ca.crt` 的核对结果：

```
subject=CN = gitea-ops-lab Lab CA
issuer=CN = gitea-ops-lab Lab CA
notBefore=Oct 19 18:26:10 2026 GMT
notAfter=Oct 16 18:26:10 2036 GMT
X509v3 Basic Constraints: critical
    CA:TRUE
```

### 2.2 签发 Nginx 证书

扩展清单 `certs/gitea.ext`（仓库中保留）：

```
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:192.168.249.10
```

```bash
openssl req -new -newkey rsa:2048 -nodes \
  -keyout gitea.key -out gitea.csr -subj "/CN=192.168.249.10"

openssl x509 -req -in gitea.csr \
  -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out gitea.crt -days 365 -sha256 -extfile gitea.ext

openssl verify -CAfile ca.crt gitea.crt        # 已确认：gitea.crt: OK
```

```
$ openssl x509 -in gitea.crt -noout -text | grep Alternative -A 1
            X509v3 Subject Alternative Name:
                IP Address:192.168.249.10
```

- 现代客户端只校验 SAN，不再看 CN。IP 必须写成 `IP:` 类型；如果写成 `DNS:192.168.249.10`，就无法匹配。
- 签发完成后，`gitea.crt` 复制到 `/etc/nginx/ssl/`，`gitea.key` **移动**过去，家目录不保留私钥副本：

```
-rw-r--r-- 1 root root 1549 Oct 19 18:47 gitea.crt
-rw------- 1 root root 1704 Oct 19 18:29 gitea.key
```

## 3. Nginx 启用 HTTPS

配置文件 `/etc/nginx/sites-available/gitea`（仓库副本：`configs/vm-a/nginx/gitea`）：

- 80 端口的 server 只做 `return 301 https://$host$request_uri;`
- 443 端口的 server 使用 `listen 443 ssl`、`ssl_certificate` 和 `ssl_certificate_key`，并设置 `ssl_protocols TLSv1.2 TLSv1.3`
- `location /` 与 03-3 相同，`X-Forwarded-Proto $scheme` 的值现在为 `https`

**以普通用户执行 `nginx -t` 失败（实际遇到）**：

```
[warn] the "user" directive makes sense only if the master process runs with super-user privileges ...
[emerg] cannot load certificate key "/etc/nginx/ssl/gitea.key": BIO_new_file() failed
        (SSL: error:8000000D:system library::Permission denied ...)
nginx: configuration file /etc/nginx/nginx.conf test failed
```

失败原因：`nginx -t` 会实际打开证书和私钥文件，而私钥只有 root 能读。这不是配置错误，反而证明私钥保护生效。改用 `sudo nginx -t` 后通过：

```
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
```

执行 `sudo systemctl reload nginx` 后，监听状态如下（节选）：

```
LISTEN 0.0.0.0:80      users:(("nginx",...))
LISTEN 0.0.0.0:443     users:(("nginx",...))
LISTEN 127.0.0.1:3000  users:(("docker-proxy",...))
LISTEN [::]:80         users:(("nginx",...))
LISTEN [::]:443        users:(("nginx",...))
```

**回退**：从仓库取回 03-3 版本的 `configs/vm-a/nginx/gitea`，覆盖 `sites-available/gitea`，然后执行 `sudo nginx -t` 和 `sudo systemctl reload nginx`。

## 4. 客户端信任

| 阶段 | 浏览器访问 `http://192.168.249.10/` 的结果 |
|---|---|
| Windows 尚未信任 CA | 自动跳转到 `https://`，然后显示“您的连接不是私密连接”，`NET::ERR_CERT_AUTHORITY_INVALID`（签发机构不受信任；SAN 匹配，所以不是地址不匹配错误） |
| 导入 `ca.crt` 到 Windows“当前用户 → 受信任的根证书颁发机构”并重启 Chrome 后 | 自动跳转到 `https://`，显示“连接是安全的”和“证书有效”，正常显示 Gitea |

- Windows 只导入 **CA 证书**，不涉及任何私钥。
- 信任了这个 CA，就意味着凡是 `ca.key` 签发的证书都会被这台 Windows 信任，所以 `ca.key` 必须妥善保管。
- 不再需要时，可在 `certmgr.msc` 的“受信任的根证书颁发机构”中删除 `gitea-ops-lab Lab CA`。
- Git for Windows 未做额外配置，直接 clone 成功，说明 Git 也信任这个 CA。推断它使用 Windows 证书库（schannel），但 `http.sslBackend` 的值未核实。

## 5. Gitea 站点地址 ROOT_URL

- 修改前，`app.ini`（容器内 `/data/gitea/conf/app.ini`，对应 VM-A 上的 `/opt/gitea/data/gitea/conf/app.ini`，需要 sudo 才能读取）中的值为：
  ```
  ROOT_URL = http://192.168.249.10:3000/
  ```
- **实际观察**：修改前，新建仓库页面上的 HTTPS 克隆地址已经显示为 `https://192.168.249.10/zheng-admin/test-repo.git`，没有带 3000 端口。推测 Gitea 28.1.0 在生成网页链接时，会参考 Nginx 传来的 `Host` 和 `X-Forwarded-Proto`。官方文档要求反向代理传递这两个头，但没有说明它们与 ROOT_URL 的优先级。
- 仍然需要修改的原因：邮件、webhook、OAuth2 跳转等场景没有浏览器请求，Gitea 只能使用 ROOT_URL；地址不一致时，Gitea 也会提示链接可能出错。
- 修改方法：在 compose 的 `environment` 中加入 `GITEA__server__ROOT_URL=https://192.168.249.10/`（仓库：`configs/vm-a/gitea/compose.yaml`）。Gitea 镜像在**容器启动时**把这个值写入 `app.ini`。
- 实际遇到的问题：只修改了 `compose.yaml`，没有重建容器，结果 `app.ini` 未变化。在 `/opt/gitea` 执行 `sudo docker compose up -d` 重建容器后，值变为 `https://192.168.249.10/`。
- 回退：把这一项的值改回原地址后重建容器。注意，只删除这一行不能回退，因为新值已经写入 `app.ini`。

## 6. Git 读写链路（Windows，HTTPS）

| 验证项 | 操作 | 结果 |
|---|---|---|
| 读（首次） | `git clone https://192.168.249.10/zheng-admin/test-repo.git`（私有空仓库，使用 zheng-admin 登录） | 成功，提示 `You appear to have cloned an empty repository.` |
| 写 | 新建 `README.md`，然后执行 `git add`、`git commit -m`、`git push` | 成功，Gitea 页面显示 README 和提交记录 |
| 读（更新） | 在 Gitea 网页编辑 README 并提交，然后在本地执行 `git pull` | 已确认：本地同步成功 |
| 未登录访问私有仓库 | 在 Chrome 无痕窗口访问 `https://192.168.249.10/zheng-admin/test-repo` | 已确认：看不到仓库内容 |

Gitea 日志（`sudo docker logs --tail 20 gitea`）中的 HTTP 认证过程如下。第一次请求没有带凭据，返回 401；客户端随后带上凭据重试，返回 200：

```
completed GET /zheng-admin/test-repo.git/info/refs?service=git-upload-pack for 172.18.0.1:49590, 401 Unauthorized in 5.1ms
completed GET /zheng-admin/test-repo.git/info/refs?service=git-upload-pack for 172.18.0.1:42104, 200 OK in 11.5ms
completed POST /zheng-admin/test-repo.git/git-upload-pack for 172.18.0.1:42112, 200 OK in 12.5ms
```

实际遇到的问题：

- 执行 `git commit` 时没有带 `-m`，Git 调用了 Windows 上配置的编辑器（VS Code），编辑器启动失败，提交被取消。随后 `git push` 报 `src refspec refs/heads/main does not match any`，原因是本地分支还没有任何提交。改用 `-m` 提交后解决。
- 在不是 Git 仓库的目录执行 `git push`，报 `not a git repository`。

## 7. 正式重启验证

VM-A 和 VM-B **同时**执行 `sudo reboot`，重启后不做任何手动操作。同时重启的目的是检验：当 Gitea 可能先于 MySQL 启动时，Gitea 能否自行恢复。

- VM-B：MySQL 为 `active (running)`（已确认）
- VM-A：容器在重启后被 Docker 自动拉起（`restart: always`）：
  ```
  CONTAINER ID   IMAGE                           CREATED          STATUS         PORTS                              NAMES
  df7e2e54475f   docker.gitea.com/gitea:28.1.0   28 minutes ago   Up 3 minutes   22/tcp, 127.0.0.1:3000->3000/tcp   gitea
  ```
- VM-A 监听状态：重启后进程号已全部变化，端口仍为 `0.0.0.0:80`、`0.0.0.0:443`、`[::]:80`、`[::]:443`（nginx）和 `127.0.0.1:3000`（docker-proxy）
- Windows：浏览器 HTTPS 访问正常、没有证书警告；`test-repo` 执行 `git pull` 正常，仓库数据还在（已确认）

## 8. 日志中发现、尚未处理的问题

1. **Gitea 看到的访问者 IP 是 `172.18.0.1`**，也就是 Docker 网络网关，不是 Windows 的 `192.168.249.1`。说明 Gitea 没有采信 Nginx 传来的 `X-Real-IP` / `X-Forwarded-For`。Gitea 的访问日志因此无法区分真实来源。待查阅 Gitea 可信代理相关配置后处理。
2. **WebSocket 握手失败，持续报错**：
   ```
   websocket: accept failed: ... WebSocket protocol violation: handshake request must be at least HTTP/1.1: "HTTP/1.0"
   ```
   Nginx 向上游转发请求时，默认使用 HTTP/1.0，而 WebSocket 要求 HTTP/1.1。配置里虽然传了 `Upgrade` / `Connection` 头，但缺少 `proxy_http_version 1.1;`。这个问题从 03-3 起就存在。初步判断，修复方法是在 `location /` 中加入 `proxy_http_version 1.1;`，然后检查配置、reload，并确认日志里不再出现这条报错。**尚未实施和验证。**

## 9. 未完成

- 大纲 4.1 中，还没有验证非管理员测试用户、公开仓库、Issue 和附件，也没有验证“已登录但无权限的账号”不能读取私有仓库（本次只验证了未登录状态）
- Git SSH 链路仍然暂缓；Gitea 配置摘要中，SSH 服务器域名当前为 `localhost`
- 证书到期日：`gitea.crt` 约 2027-10-19，CA 2036-10-16。需要续签提醒，可以在阶段 5 的巡检中检查剩余天数
