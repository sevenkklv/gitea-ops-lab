# 02-4｜MySQL 跨主机连接与四层排查验证记录

- 日期：2026-10-13
- 环境：VM-A `gitea-app-01`（192.168.249.10，客户端）→ VM-B `gitea-db-01`（192.168.249.20，MySQL 8.4.11）
- 客户端：VM-A 安装 `mysql-client` 8.4.11-0ubuntu0.26.04.1，与服务端版本一致（VM-A 主软件源为清华 TUNA 镜像）
- 账号：`'gitea'@'192.168.249.10'`，仅授权 `gitea` 库（见 `sql/02-3-gitea-db.sql`）
- 以下输出均为实际操作结果的节选，未虚构

## 1. 配置变更

MySQL 读取配置的方式：`/etc/mysql/my.cnf` 末尾为

```
!includedir /etc/mysql/conf.d/
!includedir /etc/mysql/mysql.conf.d/
```

默认 `bind-address = 127.0.0.1` 写在 `/etc/mysql/mysql.conf.d/mysqld.cnf` 第 31 行（安装包自带文件）。

做法：不修改安装包文件，新增覆盖文件
`/etc/mysql/mysql.conf.d/zz-gitea-lab.cnf`（仓库：`configs/vm-b/mysql/zz-gitea-lab.cnf`）：

```ini
[mysqld]
bind-address = 127.0.0.1,192.168.249.20
```

- 文件名以 `zz-` 开头，使其在 `mysqld.cnf` 之后读取、覆盖同名项；以 `.cnf` 结尾，否则会被忽略
- 只监听本机地址和内网地址，不使用 `0.0.0.0`；允许谁登录由账号的 host 部分（192.168.249.10）另行限制
- `mysqlx-bind-address`（33060，X Protocol）未改动，Gitea 不使用
- 部署：放置文件后 `sudo systemctl restart mysql`；回退：删除该文件后再重启

## 2. 修改前：卡在第 2 层（监听）

VM-B：

```
LISTEN 127.0.0.1:3306   users:(("mysqld",pid=1588,fd=23))
```

VM-A：

```
$ mysql -h 192.168.249.20 -u gitea -p
ERROR 2003 (HY000): Can't connect to MySQL server on '192.168.249.20:3306' (111)
```

`(111)` = Connection refused：数据包到达 VM-B，但 192.168.249.20:3306 上没有 socket 在监听。网络层正常。

## 3. 修改后：监听确认

重启后 `systemctl status mysql`：`active (running)`，Main PID 2422。

```
LISTEN 127.0.0.1:33060        users:(("mysqld",pid=2422,fd=21))
LISTEN 127.0.0.1:3306         users:(("mysqld",pid=2422,fd=22))
LISTEN 192.168.249.20:3306    users:(("mysqld",pid=2422,fd=25))
```

同一进程在 3306 上持有两个监听 socket（本机地址、内网地址）。

## 4. 第 3 层（认证）

密码手动输入错误时：

```
ERROR 1045 (28000): Access denied for user 'gitea'@'192.168.249.10' (using password: YES)
```

- 连接已建立，服务端识别出来源地址 192.168.249.10，与账号 host 部分一致
- 原因为密码错误；改为粘贴密码后登录成功

## 5. 第 4 层（授权）

以 gitea 账号从 VM-A 登录后：

```
mysql> SHOW DATABASES;
gitea / information_schema / performance_schema      -- 看不到 practice、mysql

mysql> USE practice;
ERROR 1044 (42000): Access denied for user 'gitea'@'192.168.249.10' to database 'practice'

mysql> USE pracste;            -- 不存在的库
ERROR 1044 (42000): Access denied for user 'gitea'@'192.168.249.10' to database 'pracste'

mysql> USE gitea;
Database changed
mysql> SELECT DATABASE();      -- gitea
```

对无权限的账号，不论库是否存在都返回 1044，不泄露库是否存在（对比：有权限的 root 访问不存在的库返回 1049 Unknown database）。

## 6. 连接两端的 socket

保持 VM-A 登录时，`sudo ss -tnp`：

```
VM-A  ESTAB  192.168.249.10:49338  ->  192.168.249.20:3306   mysql 客户端（pid 2387）
VM-B  ESTAB  192.168.249.20:3306   <-  192.168.249.10:49338  users:(("mysqld",pid=2422,fd=37))
```

- 客户端端口 49338 由 VM-A 临时分配，两端记录一致
- 服务端为该连接新建 socket（fd=37），不同于监听用的 fd=22/25
- MySQL 所见来源地址为 192.168.249.10（VM-A 宿主机直连情况；容器内 Gitea 连接时的来源地址在阶段 3 核对）

## 7. 四层排查对照

| 层 | 现象 | 检查方法 |
|---|---|---|
| 1 网络 | 超时（timed out）；ping 通但端口超时多为防火墙 | `ping`、`ip route`、防火墙规则 |
| 2 监听 | `2003 ... (111)` 拒绝 | `systemctl status mysql`、`ss -tlnp`、`bind-address` 配置 |
| 3 认证 | `1045 Access denied for user ...` | 核对密码；`mysql.user` 中账号 host 是否匹配来源 IP |
| 4 授权 | `1044 Access denied ... to database ...` | `SHOW GRANTS FOR ...` |

## 8. 操作过程中出现的其他报错

| 报错 | 原因 |
|---|---|
| `2002 Can't connect to local MySQL server through socket` | 在 VM-A 上不带 `-h` 运行，客户端去连本机 socket 文件，VM-A 无服务端 |
| `2005 Unknown MySQL server host 'gitea-db-01'` | 用主机名连接，实验网络无该名称的解析记录；改用 IP |
| `2013 Lost connection ... reading initial communication packet` | IP 误写为 192.249.168.20 |

## 9. 未覆盖

- VM-B 防火墙（ufw）状态本次未检查；连接已成功，说明当前未拦截 3306
- `sql/02-3-gitea-db.sql` 尚未整体运行验证（阶段 6 重建时验证）
