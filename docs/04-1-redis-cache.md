# 04-1｜Redis 部署与 Gitea 缓存接入

- 日期：2026-10-20 至 2026-10-25（容器日志时间为 UTC，比北京时间晚 8 小时）
- 环境：VM-A `gitea-app-01`（192.168.249.10）：Nginx 1.28.3 + Compose 项目 `gitea`（Gitea 28.1.0、Redis 8.10.2）；VM-B `gitea-db-01`（192.168.249.20）：MySQL 8.4.11
- 访问端：Windows 宿主机（192.168.249.1），Chrome
- 以下输出均为实际操作结果的节选。“已确认”表示实际操作并核对了结果，本文未保留原始输出。密码一律以 `***` 代替

本单元把 Gitea 的缓存从默认的进程内存（`memory`）改为独立的 Redis 容器，并验证认证、真实缓存写入、停机影响与恢复（大纲 4.3）。

## 1. 接入前状态

`/opt/gitea/data/gitea/conf/app.ini` 中查找 `cache`，无任何输出：没有 `[cache]` 段，Gitea 使用默认值 `ADAPTER = memory`。缓存存在 Gitea 进程内存中，容器重启即清空。

## 2. 部署 Redis

### 2.1 密码

- 用 `openssl rand -hex 16` 生成 16 字节随机串（32 个十六进制字符）
- 以 `REDIS_PASSWORD=...` 追加到 `/opt/gitea/.env`，`.env` 仍为 `600`（`-rw------- zheng zheng`），不进仓库；仓库 `configs/vm-a/gitea/.env.example` 增加占位行
- 使用十六进制的原因：密码要拼进 `redis://:密码@主机:端口/库号` 形式的连接地址，`@`、`:`、`/` 等字符会破坏地址解析

### 2.2 Redis 服务段

服务段写法（仓库 `configs/vm-a/gitea/compose.yaml`）：

```yaml
  redis:
    image: redis:8.10.2
    networks:
      - gitea
    container_name: gitea-redis
    restart: always
    command:
      - redis-server
      - --requirepass
      - ${REDIS_PASSWORD}
      - --save
      - ""
      - --appendonly
      - no
```

| 设置 | 作用 |
|---|---|
| `image: redis:8.10.2` | Docker Hub 官方镜像，写死版本号（2026-09-17 发布的 8.10 最新补丁） |
| `networks: gitea` | 与 Gitea 同在 Compose 网络 `gitea_gitea`（172.18.0.0/16），Gitea 可用服务名 `redis` 连接 |
| 不写 `ports` | 6379 不发布到 VM-A，只能从同一 Docker 网络内访问 |
| `--requirepass` | 开启密码认证（Redis 默认无认证） |
| `--save ""`、`--appendonly no` | 关闭 RDB 快照与 AOF 日志：只做纯内存缓存，缓存不属于必须恢复的数据 |
| 不挂载卷 | 同上 |

编写过程中实际遇到的问题：

- 未写 `networks` 时，`docker compose config` 显示 redis 被放进自动生成的 `gitea_default` 网络，与 server 不在同一网络
- `-gitea` 缺少 `-` 后的空格，YAML 不把它当列表项，Compose 报错
- `docker compose config` 必须在 `/opt/gitea` 下执行；在家目录执行报 `no configuration file provided`

### 2.3 启动

`sudo docker compose up -d`：

```
 ✔ Image redis:8.10.2      Pulled
 ✔ Container gitea         Running
 ✔ Container gitea-redis   Started
```

`sudo docker ps`：gitea 的 CREATED 仍为 4 days ago（未被重建）；gitea-redis 的 PORTS 为 `6379/tcp`（无 `->`，未发布到宿主机），gitea 为 `127.0.0.1:3000->3000/tcp`。

### 2.4 认证验证

| 命令 | 结果 |
|---|---|
| `sudo docker exec gitea-redis redis-cli ping` | `NOAUTH Authentication required.` |
| `sudo docker exec gitea-redis redis-cli -a *** ping` | `PONG`（已确认） |

## 3. Gitea 接入 Redis

server 的 `environment` 增加两行：

```yaml
      - GITEA__cache__ADAPTER=redis
      - GITEA__cache__HOST=redis://:${REDIS_PASSWORD}@redis:6379/0
```

- `ADAPTER`：缓存后端，由默认 `memory` 改为 `redis`
- `HOST`：用户名留空（Redis 默认用户）、密码来自 `.env`、主机名为服务名 `redis`、端口 6379、0 号库

实际遇到的问题：两行先被误加在 redis 服务下，且字段名拼成 `enviroment`，`up -d` 报 `go-yaml load error ... did not find expected key`。环境变量只传给所在服务的容器，`GITEA__` 变量必须写在 server 下。

`sudo docker compose up -d` 后 gitea 为 `Started`（重建），gitea-redis 为 `Running`。`grep -A 2 cache app.ini`：

```
[cache]
ADAPTER = redis
HOST = redis://:***@redis:6379/0
```

## 4. 真实调用验证

浏览器访问 `test-repo` 首页、工单 #1 等页面后：

- `redis-cli -a *** DBSIZE` → `4`
- `redis-cli -a *** KEYS '*'`：

```
MacaronCache
git-commits-count:repo-1:s-refs/heads/main
git-last-commit:repo-1:80510e0213be349fd7a0702147578679f30f8648:s-
git-last-commit:repo-1:80510e0213be349fd7a0702147578679f30f8648:s-README.md
```

`repo-1` 为 `zheng-admin/test-repo` 在 Gitea 中的内部编号。三条 `git-*` 键对应仓库首页显示的提交次数与“最近一次提交”信息，说明 Gitea 把这些 Git 计算结果写进了 Redis。`MacaronCache` 从名称看是 Gitea 缓存组件自身使用的键，未进一步核实。

## 5. 停机演练：Redis 停止

`sudo docker stop gitea-redis`（手动 stop 的容器不受 `restart: always` 自动拉起）。

| 页面 | 结果 |
|---|---|
| 工单、探索、通知等（11:58） | `200 OK`，不受影响 |
| `zheng-admin/test-repo` 首页（12:00:58） | `500 Internal Server Error`，页面显示 `GetCommitsCount, error: dial tcp: lookup redis on 127.0.0.11:53: server misbehaving` |

`sudo docker logs -n 30 gitea` 节选：

```
redis: 2026/10/25 12:00:57 pool.go:762: redis: connection pool: failed to dial after 5 attempts: dial tcp: lookup redis on 127.0.0.11:53: server misbehaving
2026/10/25 12:00:58 HTTPRequest [I] router: completed GET /zheng-admin/test-repo for 192.168.249.1:0, 500 Internal Server Error in 1847.7ms @ context/repo.go:953(context.RepoRefByType)
```

分析：

- `127.0.0.11:53` 是 Docker 在容器内提供的内置 DNS。redis 容器停止后从网络中撤下，服务名 `redis` 无法解析
- Gitea 对需要缓存的页面没有绕过缓存直接计算，而是重试 5 次后返回 500，耗时约 1.8 秒
- 结论：在本部署中 Redis 是 Gitea 的运行依赖，停机会直接影响仓库首页等业务页面

恢复：`sudo docker start gitea-redis` 后刷新 `test-repo`，页面恢复正常（已确认）。由于关闭了持久化，Redis 重启后缓存为空，由 Gitea 访问时重新生成（重启后的 DBSIZE 未记录）。

## 6. 认证失败演练（证据不完整）

把 server 的 `GITEA__cache__HOST` 中的密码临时改为错误值后重建 gitea：

- 第一次误写为 `$wrongpass`：Compose 把 `$wrongpass` 当作变量替换，变量不存在时替换为空字符串，结果等于“无密码”而非“错误密码”。该次修改后页面正常，是否已重建容器未确认
- 改为 `wrongpass` 并 `up -d` 后，浏览器访问 `test-repo` 返回 Nginx 的 `502 Bad Gateway`

**未取证**：502 表示 Nginx 连不上 `127.0.0.1:3000` 上的 Gitea，推测 Gitea 因缓存认证失败未能正常启动，但改回正确密码并重建容器时旧容器日志一并删除，未保留 `docker ps` 状态和日志证据。按本人决定本单元不重做，阶段 6 复验“Redis 连接／认证”类故障时补齐证据。

改回 `${REDIS_PASSWORD}` 并 `up -d` 后，Gitea 日志 12:19:02 正常启动并监听 3000，12:19:06 `GET /zheng-admin/test-repo` 返回 `200 OK`。

| 故障 | 返回方 | 状态码 | 含义 |
|---|---|---|---|
| Redis 停止 | Gitea | 500 | Gitea 在运行，读取缓存失败 |
| Gitea 缓存密码错误 | Nginx | 502 | Nginx 的上游 Gitea 无响应（根因未取证） |

## 7. 仓库同步

- `configs/vm-a/gitea/compose.yaml`：从 VM-A 拉回实际生效的文件，`git diff` 为 server 新增两行缓存配置、新增 redis 服务段
- `configs/vm-a/gitea/.env.example`：新增 `REDIS_PASSWORD=change-me` 占位行
- 真实 `.env` 不进仓库

## 8. 遗留

- 认证失败演练缺少日志证据（见第 6 节），阶段 6 补
- 未做 VM-A 重启后 Redis 与 Gitea 的自动恢复验证
- 未用 `CONFIG GET save` / `appendonly` 核对持久化确已关闭（只核对了启动参数）
- 为演示方便，`redis-cli -a` 把密码写在命令行；密码经 `command` 传入，`docker inspect` 可见明文，属实验简化
