-- =============================================================
-- 02-3 Gitea 专用数据库与应用账号
-- 环境：VM-B gitea-db-01（192.168.249.20），MySQL 8.4.11（Ubuntu 官方源）
-- 作用：创建 Gitea 业务库 gitea，以及应用账号 gitea@192.168.249.10（只允许 VM-A 连接）。
--       账号只拥有 gitea 库内权限，没有全局权限；Gitea 不使用 MySQL root。
-- 密码：本文件只含占位符 __GITEA_DB_PASSWORD__，运行时替换，真实密码不进仓库。
-- 运行（在 VM-B 上，进入本文件所在目录）：
--   read -s GITEA_DB_PASSWORD
--   [ -n "$GITEA_DB_PASSWORD" ] && sed "s/__GITEA_DB_PASSWORD__/$GITEA_DB_PASSWORD/" 02-3-gitea-db.sql | sudo mysql -t
-- 可重复运行：库和账号已存在时不会删除、不会修改密码，只产生 warning。
-- 参考：https://docs.gitea.com/installation/database-prep
-- =============================================================

-- 业务库：utf8mb4 + utf8mb4_bin（Gitea 官方推荐，区分大小写）
CREATE DATABASE IF NOT EXISTS gitea CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;

-- 应用账号：来源限定为 VM-A
CREATE USER IF NOT EXISTS 'gitea'@'192.168.249.10' IDENTIFIED BY '__GITEA_DB_PASSWORD__';

-- 授权：只限 gitea 库（Gitea 启动和升级时需要自行建表、改表）
GRANT ALL PRIVILEGES ON gitea.* TO 'gitea'@'192.168.249.10';

-- ---------- 验证 ----------
-- 期望：全局一行为 USAGE（无全局权限），另一行为 gitea 库 ALL PRIVILEGES
SHOW GRANTS FOR 'gitea'@'192.168.249.10';

-- 期望：host 为 192.168.249.10，plugin 为 caching_sha2_password
SELECT user, host, plugin FROM mysql.user WHERE user = 'gitea';

-- 期望：utf8mb4 / utf8mb4_bin
SELECT schema_name, default_character_set_name, default_collation_name
FROM information_schema.schemata
WHERE schema_name = 'gitea';
