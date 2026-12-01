# 03-5｜阶段 3 收尾：WebSocket 修复、真实 IP、业务验收补项

- 日期：2026-10-20（VM 日志时间为 UTC，比北京时间晚 8 小时）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Nginx 1.28.3 + Gitea 28.1.0 容器；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- 访问端：Windows 宿主机（VMware NAT 中为 192.168.249.1），Chrome、Edge
- 以下输出均为实际操作结果的节选。“已确认”表示实际操作并核对了结果，本文未保留原始输出

本单元处理 03-4 留下的三项问题：WebSocket 握手失败、Gitea 记录不到真实访问者 IP、大纲 4.1 中尚未验证的业务项。

## 1. WebSocket 握手失败

### 现象

03-4 查看 Gitea 日志时发现（03-3 引入 Nginx 后即存在）：

```
2026/10/19 22:35:57 .../websocket/websocket.go:62:Serve() [E] websocket: accept failed: failed to accept WebSocket connection:
WebSocket protocol violation: handshake request must be at least HTTP/1.1: "HTTP/1.0"
```

网页浏览与 Git 读写不受影响；受影响的是 Gitea 网页的实时推送通道（`/-/ws`）。

### 原因

浏览器 → Nginx、Nginx → Gitea 是两条独立的连接，各自协商 HTTP 版本：

| 连接 | 协议 | 由谁决定 |
|---|---|---|
| ① 浏览器 → Nginx | HTTP/1.1 + TLS（未启用 HTTP/2） | `listen` 配置与浏览器 |
| ② Nginx → Gitea（`127.0.0.1:3000`） | 修复前为 HTTP/1.0（Nginx `proxy_http_version` 的默认值） | Nginx `location /` |

WebSocket 依赖 HTTP/1.1 的 `Upgrade` 机制。配置里虽已转发 `Upgrade` / `Connection` 头，但连接②仍是 HTTP/1.0，Gitea 按规范拒绝握手。连接②上 Nginx 是发起请求的一方，所以修改 Nginx，而不是 Gitea。

### 修复

在 443 server 的 `location /` 中加入（仓库 `configs/vm-a/nginx/gitea` 已同步）：

```nginx
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
```

`sudo nginx -t` 通过后 `sudo systemctl reload nginx`（已确认）。

### 验证

`sudo docker logs -n 100 gitea | grep websocket`：

```
2026/10/19 22:35:57 .../websocket/websocket.go:62:Serve() [E] websocket: accept failed: ... must be at least HTTP/1.1: "HTTP/1.0"
2026/10/19 22:37:02 HTTPRequest [I] router: polling   GET /-/ws for 172.18.0.1:48878, elapsed 3002.9ms @ websocket/websocket.go:50(websocket.Serve)
2026/10/19 22:37:07 HTTPRequest [I] router: polling   GET /-/ws for 172.18.0.1:56308, elapsed 3007.7ms @ websocket/websocket.go:50(websocket.Serve)
2026/10/19 22:37:11 HTTPRequest [I] router: polling   GET /-/ws for 172.18.0.1:56368, elapsed 3203.3ms @ websocket/websocket.go:50(websocket.Serve)
2026/10/19 22:43:28 HTTPRequest [I] router: polling   GET /-/ws for 172.18.0.1:48348, elapsed 3026.7ms @ websocket/websocket.go:50(websocket.Serve)
```

- 22:35:57 为修复前最后一条报错，之后再未出现
- `polling ... elapsed 3000ms` 表示请求在 3 秒后仍未结束：WebSocket 是长连接，握手成功后通道保持打开，Gitea 对长时间未结束的请求记录这类日志。日志中没有 `101`，因为状态码在请求结束时才记录
- 由前后两条日志推断 reload 发生在 22:35:57 至 22:37:02 之间

回退：用仓库中修改前的版本覆盖 `sites-available/gitea`，`sudo nginx -t` 后 reload。

## 2. Gitea 记录不到真实访问者 IP

### 现象

Nginx 访问日志中的来源是 `192.168.249.1`，而 Gitea 日志中所有请求都是 `for 172.18.0.1:端口`。

### 原因

请求经过三段连接：Windows → Nginx → docker-proxy（`127.0.0.1:3000`）→ 容器。docker-proxy 从 Compose 网络的网关地址把请求送进容器，所以 Gitea 看到的直接来源是网关。

Nginx 已用 `X-Real-IP` / `X-Forwarded-For` 传递真实地址，但这类请求头任何客户端都能伪造。Gitea 只在直接来源属于受信任代理时才采信它们，信任名单为 `[security] REVERSE_PROXY_TRUSTED_PROXIES`，默认 `127.0.0.0/8,::1/128`（依据 Gitea 源码 `custom/conf/app.example.ini` 与 `modules/setting/security.go`）。网关 `172.18.0.1` 不在名单中。

### 核实网关地址

```
$ sudo docker network inspect gitea_gitea | grep Gateway
                    "Gateway": "172.18.0.1"
```

同一输出中：网段 `172.18.0.0/16`，gitea 容器地址 `172.18.0.2/16`，网络由 Compose 创建（项目 `gitea`、网络 `gitea`）。

### 修复

compose `environment` 增加一行（仓库 `configs/vm-a/gitea/compose.yaml` 已同步）：

```yaml
      - GITEA__security__REVERSE_PROXY_TRUSTED_PROXIES=172.18.0.1
```

只信任网关这一个地址，而不是整个网段。在 `/opt/gitea` 下 `sudo docker compose up -d` 重建容器。

实际遇到的问题：

- 先执行 `docker compose restart gitea`：未加 sudo 报 `permission denied ... docker.sock`；加 sudo 后报 `no such service: gitea`。`docker compose` 子命令使用**服务名**（compose 中 `services:` 下的 `server`），`docker` 子命令使用**容器名**（`container_name: gitea`）
- `restart` 只重启现有容器，不会读取 compose 中新增的环境变量；环境变量在创建容器时写入，需要用 `up -d` 让 Compose 比对配置并重建

### 验证

修改后 `sudo docker logs -n 30 gitea` 节选：

```
2026/10/19 23:38:33 HTTPRequest [I] router: completed GET /zheng-admin for 192.168.249.1:0, 200 OK in 44.3ms @ user/home.go:705(user.UsernameSubRoute)
2026/10/19 23:38:39 HTTPRequest [I] router: completed GET /attachments/90ba348c-07ba-44cb-b4a3-b514c1c1f797 for 192.168.249.1:0, 304 Not Modified in 25.7ms @ repo/attachment.go:244(repo.GetAttachment)
2026/10/19 23:38:43 HTTPRequest [I] router: polling   GET /-/ws for 192.168.249.1:0, elapsed 3740.7ms @ websocket/websocket.go:50(websocket.Serve)
```

- 来源变为 Windows 的真实地址 `192.168.249.1`；WebSocket 仍正常
- 端口显示 `0`：请求头只携带 IP、不带端口，真实端口可在 Nginx 访问日志中查到

回退：该值在容器启动时写入 `app.ini`，只删除这一行不能回退；需改回默认值 `127.0.0.0/8,::1/128` 后重建容器。

**复现风险**：网关地址由 Docker 从地址池自动分配。网络被删除重建（如阶段 6 从零重建）后可能变化，表现为 Gitea 日志来源又变回网关地址。重建后需用 `docker network inspect` 核对，必要时同步修改此项。

## 3. 大纲 4.1 业务验收补项

03-4 已完成：私有仓库 HTTPS clone / commit / push / pull，未登录访问私有仓库不可见，两台主机同时重启后数据保留。本单元补充：

| 验证项 | 操作 | 结果 |
|---|---|---|
| 测试用户 | 管理员 `zheng-admin` 在管理后台创建普通用户 `tester1`（非管理员） | 已确认：创建成功 |
| 已登录但无权限 | `tester1` 在 Chrome 无痕窗口登录后访问 `https://192.168.249.10/zheng-admin/test-repo` | `404 Not Found`，“您正尝试访问的页面不存在或您尚未被授权查看该页面”。Gitea 对无权限者返回 404，不暴露仓库是否存在 |
| 公开仓库 | 创建公开仓库 `zheng-admin/tester1-public-demo`（初始化 README） | 创建成功 |
| Issue 与附件 | 在该仓库创建工单 #1“测试工单”，上传附件 `white.png`（645 KiB） | 工单与附件正常显示 |
| 匿名读取公开内容 | Edge 未登录访问该仓库与工单 #1 | 仓库、工单正文与附件均可见；页面提示“登录并参与到对话中” |

说明：

- 公开仓库和工单实际由 `zheng-admin` 创建，不是 `tester1`。不影响本项验证，如实记录
- 645 KiB 小于 Nginx 默认上传上限 1M，因此本次只证明附件上传正常，**没有检验** `client_max_body_size 512M` 是否生效
- 这里的“公开”指能访问到站点的人均可见。当前站点只在 VMware NAT 内网可达
- 这些测试数据是阶段 5 恢复后的核对对象：工单文字在 VM-B 的 gitea 库，附件和仓库文件在 VM-A 的 `/opt/gitea/data`（附件的具体子目录在阶段 5 实际核实）

## 4. 仓库配置同步

用 scp 从 VM-A 把正在生效的两个文件拉回 Windows 本地仓库，覆盖副本后 `git diff` 只有两处新增：

```diff
+        proxy_http_version 1.1;
+      - GITEA__security__REVERSE_PROXY_TRUSTED_PROXIES=172.18.0.1
```

说明 VM-A 上的实际配置与仓库副本在其他部分一致。`.env`（数据库密码）未复制、不进仓库。
