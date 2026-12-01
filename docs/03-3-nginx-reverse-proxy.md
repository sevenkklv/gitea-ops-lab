# 03-3｜Nginx 反向代理与 Gitea 端口收紧记录

- 日期：2026-10-15 至 2026-10-18
- 环境：VM-A `gitea-app-01`（192.168.249.10），Gitea 28.1.0 容器（03-2），后端数据库 VM-B MySQL
- 访问端：Windows 宿主机浏览器，VMware NAT 网络中地址为 192.168.249.1
- 以下输出均为实际操作结果的节选，未虚构

## 1. 目标与最终结构

目标：外部访问只能经过 Nginx，Gitea 的 3000 端口不再对外开放。

```
浏览器 192.168.249.1
   │  http://192.168.249.10/        （80 端口）
   ▼
Nginx（VM-A 原生安装，systemd 管理）
   │  proxy_pass http://127.0.0.1:3000
   ▼
docker-proxy 127.0.0.1:3000          （Docker 端口发布，仅本机）
   ▼
gitea 容器 :3000  ──►  VM-B 192.168.249.20:3306（MySQL）
```

## 2. 安装 Nginx

- 来源：Ubuntu 官方源（VM-A 主源为清华 TUNA 镜像），未添加 nginx.org 源
- 安装前 `apt-cache policy nginx`：Candidate `1.28.3-2ubuntu1.11`（resolute-updates / resolute-security）
- 安装前 80 端口无人监听
- 安装后：

```
nginx.service - A high performance web server and a reverse proxy server
     Loaded: loaded (/usr/lib/systemd/system/nginx.service; enabled; preset: enabled)
     Active: active (running)
    Process: ExecStartPre=/usr/sbin/nginx -t -q -g daemon on; master_process on; (code=exited, status=0/SUCCESS)
     CGroup: ├─"nginx: master process /usr/sbin/nginx -g daemon on; master_process on;"
             ├─"nginx: worker process"
             └─"nginx: worker process"
```

```
LISTEN 0.0.0.0:80   users:(("nginx",...))
LISTEN [::]:80      users:(("nginx",...))
```

## 3. 配置组织方式

`/etc/nginx/nginx.conf` 的 `http { }` 中：

```
include /etc/nginx/conf.d/*.conf;
include /etc/nginx/sites-enabled/*;
```

- 网站配置写在 `/etc/nginx/sites-available/`，在 `sites-enabled/` 中建符号链接才会生效（Ubuntu/Debian 打包惯例）
- 不修改安装包自带的 `nginx.conf` 和 `default`，新增独立文件

## 4. Gitea 网站配置

文件：`/etc/nginx/sites-available/gitea`（仓库：`configs/vm-a/nginx/gitea`），依据 Gitea 官方反向代理文档示例：

```nginx
server {
    listen 80;
    listen [::]:80;
    server_name 192.168.249.10;

    location / {
        client_max_body_size 512M;
        proxy_pass http://127.0.0.1:3000;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Connection $http_connection;
        proxy_set_header Upgrade $http_upgrade;
    }
}
```

| 配置 | 作用 |
|---|---|
| `listen 80` | 在 80 端口接收请求（IPv4 / IPv6） |
| `server_name` | 暂无域名，使用 VM-A 的 IP |
| `proxy_pass` | 把请求转发给本机 3000 端口上的 Gitea |
| `client_max_body_size 512M` | Nginx 默认上限 1M，超出返回 413；放宽以支持 HTTP 推送和附件上传 |
| `Host` / `X-Real-IP` / `X-Forwarded-For` | 把访问者原始地址和真实 IP 转告 Gitea，否则 Gitea 只看到来自代理的请求 |
| `X-Forwarded-Proto` | 告诉 Gitea 访问者使用 http 还是 https（03-4 启用 HTTPS 时需要） |
| `Connection` / `Upgrade` | 支持 WebSocket 长连接 |

部署步骤：

```bash
sudo ln -s /etc/nginx/sites-available/gitea /etc/nginx/sites-enabled/gitea
sudo rm /etc/nginx/sites-enabled/default      # 只删链接，sites-available/default 保留
sudo nginx -t
sudo systemctl reload nginx
```

```
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
```

```
lrwxrwxrwx 1 root root 32 Oct 15 10:36 gitea -> /etc/nginx/sites-available/gitea
```

- 删除 `default` 链接的原因：保留时，Host 与 `server_name` 不匹配的请求（如本机访问 127.0.0.1）会落到 `default_server` 欢迎页，行为不确定；删除后 80 端口只有 gitea 一个站点
- 改配置的规范流程：先 `nginx -t` 再 `reload`。reload 不中断服务；配置有错时 reload 会被拒绝、继续使用旧配置
- 回退：删除 `sites-enabled/gitea` 链接，按需重建 `default` 链接，`nginx -t` 后 reload

## 5. 验证请求经过 Nginx

浏览器访问 `http://192.168.249.10/`（不带端口）显示 Gitea 首页。`/var/log/nginx/access.log` 节选：

```
192.168.249.1 - - [15/Oct/2026:11:30:33 +0000] "GET /assets/img/favicon.png HTTP/1.1" 200 4151 "http://192.168.249.10/" "Mozilla/5.0 (Windows NT 10.0; Win64; x64) ... Chrome/155.0.0.0 ..."
```

来源 192.168.249.1（Windows 宿主机），状态 200，说明请求由 Nginx 接收并转发成功。

## 6. 收紧 3000 端口

问题：`compose.yaml` 中 `"3000:3000"` 未写宿主机地址，Docker 默认绑定 `0.0.0.0`，同网段设备可绕过 Nginx 直连 Gitea。

修改前：

```
LISTEN 0.0.0.0:3000   users:(("docker-proxy",...))
LISTEN [::]:3000      users:(("docker-proxy",...))
```

修改 `/opt/gitea/compose.yaml`（仓库：`configs/vm-a/gitea/compose.yaml`）：

```yaml
    ports:
      - "127.0.0.1:3000:3000"
```

在 `/opt/gitea` 执行 `sudo docker compose up -d` 重建容器（数据在 `./data` 与 VM-B，不受影响）。修改后：

```
LISTEN 127.0.0.1:3000   users:(("docker-proxy",pid=2978,fd=8))
LISTEN 0.0.0.0:80       users:(("nginx",...))
LISTEN [::]:80          users:(("nginx",...))
```

```
CONTAINER ID   IMAGE                           STATUS          PORTS                               NAMES
326b55db82a6   docker.gitea.com/gitea:28.1.0   Up 16 minutes   22/tcp, 127.0.0.1:3000->3000/tcp    gitea
```

- 浏览器访问 `http://192.168.249.10:3000`：`ERR_CONNECTION_REFUSED`
- 浏览器访问 `http://192.168.249.10/`：Gitea 正常
- 选择改监听地址而非防火墙的原因：监听地址由监听程序（此处为 Docker / docker-proxy）决定，从源头限制最直接；且 Docker 发布的端口会绕过 ufw 规则，用 ufw 拦截不可靠
- 回退：改回 `"3000:3000"` 后再次 `sudo docker compose up -d`

## 7. 重启后自动恢复（观察）

2026-10-18 VM-A 重启后，未手动操作：

- `nginx.service`：`active (running) since Sun 2026-10-18 10:24:12 UTC`（enabled 生效）
- gitea 容器：`Created 46 hours ago`，`Up 16 minutes`（`restart: always` 生效）

这是一次实际观察，正式的重启验证在 03-4 进行。

## 8. 故障演练：后端停止时的 502

操作：`sudo docker stop gitea`，浏览器访问 `http://192.168.249.10/`，返回：

```
502 Bad Gateway
nginx/1.28.3 (Ubuntu)
```

`/var/log/nginx/error.log`：

```
2026/10/18 11:35:10 [error] 1479#1479: *3 connect() failed (111: Connection refused) while connecting to upstream, client: 192.168.249.1, server: 192.168.249.10, request: "GET / HTTP/1.1", upstream: "http://127.0.0.1:3000/", host: "192.168.249.10"
```

判断过程：

1. 页面是 Nginx 返回的 502（底部显示 nginx 版本），说明 Nginx 本身在运行，问题在它后面的上游服务
2. 错误日志：连接上游 `127.0.0.1:3000` 时 `111: Connection refused`，即该地址没有程序监听
3. 检查容器：gitea 容器已停止（docker-proxy 随之退出）
4. 重新启动容器后，浏览器恢复显示 Gitea 首页

要点：

- Nginx 处理请求的错误写在 `/var/log/nginx/error.log`，不在 `journalctl` 中；`journalctl` 中只有 nginx 服务启停记录
- 错误码 111 与 02-4 中 MySQL 客户端的 `2003 (111)`、浏览器的 `ERR_CONNECTION_REFUSED` 是同一类问题：目标地址和端口无人监听
- 如果 Nginx 本身停止，浏览器显示的是自己的“拒绝连接”页面，而不是 502

## 9. 未完成 / 留给 03-4

- 浏览器显示“不安全”：尚未启用 HTTPS
- Gitea 站点 URL（ROOT_URL）仍为 `http://192.168.249.10:3000/`
- Gitea 是否采信 `X-Real-IP` / `X-Forwarded-For`（与 Gitea 可信代理设置有关）未核实
- Git SSH 链路仍暂缓
