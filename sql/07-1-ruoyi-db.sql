-- =============================================================
-- 07-1 若依专用数据库与应用账号
-- 环境：VM-B gitea-db-01（192.168.249.20），MySQL 8.4.11（Ubuntu 官方源）
-- 作用：创建若依业务库 ry，以及应用账号 ruoyi@192.168.249.10（只允许 VM-A 连接）。
--       账号只拥有 ry 库内权限，没有全局权限。
-- 密码：本文件只含占位符 __RUOYI_DB_PASSWORD__，运行时替换，真实密码不进仓库。
-- 运行（在 VM-B 上，进入本文件所在目录）：
--   read -s RUOYI_DB_PASSWORD
--   [ -n "$RUOYI_DB_PASSWORD" ] && sed "s/__RUOYI_DB_PASSWORD__/$RUOYI_DB_PASSWORD/" 07-1-ruoyi-db.sql | sudo mysql -t
-- 可重复运行：库和账号已存在时不会删除、不会修改密码，只产生 warning。
-- 建表不在本文件：之后从 VM-A 导入若依源码 sql/ 目录下的脚本（见 docs/06-3-deployment.md）。
-- =============================================================

-- 业务库：utf8mb4 + utf8mb4_general_ci（与实际运行环境一致）
CREATE DATABASE IF NOT EXISTS ry CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;

-- 应用账号：来源限定为 VM-A
CREATE USER IF NOT EXISTS 'ruoyi'@'192.168.249.10' IDENTIFIED BY '__RUOYI_DB_PASSWORD__';

-- 授权：只限 ry 库
GRANT ALL PRIVILEGES ON ry.* TO 'ruoyi'@'192.168.249.10';

-- ---------- 验证 ----------
-- 期望：全局一行为 USAGE（无全局权限），另一行为 ry 库 ALL PRIVILEGES
SHOW GRANTS FOR 'ruoyi'@'192.168.249.10';

-- 期望：utf8mb4 / utf8mb4_general_ci
SELECT schema_name, default_character_set_name, default_collation_name
FROM information_schema.schemata
WHERE schema_name = 'ry';
