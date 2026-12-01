-- =============================================================
-- 02-2 MySQL 基础 SQL 练习
-- 环境：VM-B gitea-db-01（192.168.249.20），MySQL 8.4.11（Ubuntu 官方源）
-- 运行：sudo mysql -t < sql/02-2-basic-sql.sql
-- 说明：脚本会删除并重建练习库 practice，可重复运行；
--       不涉及 Gitea 业务库。数据为练习用，test-* 主机为虚构。
-- =============================================================

DROP DATABASE IF EXISTS practice;
CREATE DATABASE practice CHARACTER SET utf8mb4;
USE practice;

-- ---------- 建表与插入 ----------
CREATE TABLE servers (
  id INT PRIMARY KEY AUTO_INCREMENT,
  hostname VARCHAR(50) NOT NULL,
  ip VARCHAR(15) NOT NULL,
  role VARCHAR(20),
  memory_gb INT
);

INSERT INTO servers (hostname, ip, role, memory_gb) VALUES
('gitea-app-01', '192.168.249.10', 'app', 4),
('gitea-db-01', '192.168.249.20', 'db', 2),
('test-web-01', '192.168.249.31', 'web', 2),
('test-web-02', '192.168.249.32', 'web', 4),
('test-cache-01', '192.168.249.40', 'cache', 1);

-- services.server_id 对应 servers.id
CREATE TABLE services (
  id INT PRIMARY KEY AUTO_INCREMENT,
  server_id INT NOT NULL,
  name VARCHAR(30) NOT NULL,
  port INT
);

INSERT INTO services (server_id, name, port) VALUES
(1, 'nginx', 80),
(1, 'gitea', 3000),
(2, 'mysql', 3306),
(3, 'nginx', 80);

-- ---------- 筛选 / 排序 / 聚合 ----------
-- 筛选：web 服务器
SELECT hostname, ip FROM servers WHERE role = 'web';

-- 筛选：内存 >= 4 GB
SELECT hostname, memory_gb FROM servers WHERE memory_gb >= 4;

-- 排序：按内存降序
SELECT hostname, memory_gb FROM servers ORDER BY memory_gb DESC;

-- 聚合：每种用途的服务器数量
SELECT role, COUNT(*) FROM servers GROUP BY role;

-- ---------- 修改：先 SELECT 确认范围，再带 WHERE 修改 ----------
SELECT hostname, memory_gb FROM servers WHERE hostname = 'test-cache-01';
UPDATE servers SET memory_gb = 8 WHERE hostname = 'test-cache-01';
SELECT hostname, memory_gb FROM servers WHERE hostname = 'test-cache-01';

-- ---------- 事务：模拟漏写 WHERE 的误删，再回滚 ----------
BEGIN;
DELETE FROM servers;
SELECT COUNT(*) AS rows_after_delete FROM servers;
ROLLBACK;
SELECT COUNT(*) AS rows_after_rollback FROM servers;

-- ---------- 多表关联 ----------
-- INNER JOIN：只保留两表都能匹配的行
SELECT servers.hostname, servers.ip, services.name, services.port
FROM servers
JOIN services ON servers.id = services.server_id;

-- LEFT JOIN：保留左表 servers 全部行，未匹配处为 NULL
SELECT servers.hostname, services.name, services.port
FROM servers
LEFT JOIN services ON servers.id = services.server_id;

-- 找出未运行任何服务的服务器
SELECT servers.hostname
FROM servers
LEFT JOIN services ON servers.id = services.server_id
WHERE services.id IS NULL;
