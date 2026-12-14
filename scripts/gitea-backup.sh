#!/bin/bash
# 用来备份 gitea 和若依

set -u

BACKUP_ROOT=/var/backups/gitea
LOG_FILE=/var/log/gitea-backup.log
KEEP=7
TIMESTAMP=$(date -u "+%Y%m%d-%H%M")
BACKUP_DIR="$BACKUP_ROOT/$TIMESTAMP"

log() {
    echo "$(date -u "+%Y-%m-%d %H:%M:%S") $1" >> "$LOG_FILE"
}

exec 9>/run/gitea-backup.lock
flock -n 9 || { log "已有备份在运行，本次退出"; exit 1; }

log "开始备份"

mkdir "$BACKUP_DIR" || { log "创建备份目录失败"; exit 1; }

cd /opt/gitea || { log "进入 /opt/gitea 失败"; exit 1; }
docker compose stop gitea || { log "停止 Gitea 失败"; exit 1; }
log "gitea服务已经停止"


#定义一个失败处理函数
fail() {
    log "$1"
    docker compose start gitea
    exit 1
}

source /opt/gitea/.env || fail "读取 .env 失败"

timeout 600 mysqldump -h 192.168.249.20  -u gitea -p"$GITEA_DB_PASSWD" --single-transaction --no-tablespaces --databases gitea > "$BACKUP_DIR/gitea-db.sql" || fail "导出数据库失败"
log "数据库导出成功"

timeout 600  tar -czf "$BACKUP_DIR/gitea-files.tar.gz" /opt/gitea /etc/nginx/sites-available/gitea /etc/nginx/ssl /home/zheng/lab-ca || fail "打包文件失败"
log "打包文件成功"

docker compose start gitea || { log "启动 Gitea 失败"; exit 1; }

# 若依：不停 Tomcat，库用 --single-transaction 保证一致
source /etc/ruoyi-backup.env || { log "读取 ruoyi-backup.env 失败"; exit 1; }

timeout 600 mysqldump -h 192.168.249.20 -u ruoyi -p"$RUOYI_DB_PASSWD" --single-transaction --no-tablespaces --databases ry > "$BACKUP_DIR/ruoyi-db.sql" || { log "导出若依数据库失败"; exit 1; }
log "若依数据库导出成功"

timeout 600 tar -czf "$BACKUP_DIR/ruoyi-files.tar.gz" /opt/ruoyi/uploadPath || { log "打包若依上传文件失败"; exit 1; }
log "若依上传文件打包成功"

log "备份完成"
for OLD in $(ls -1 "$BACKUP_ROOT" | head -n -"$KEEP"); do
    rm -r "$BACKUP_ROOT/$OLD" || log "删除旧备份失败 $OLD"
    log "已删除旧备份 $OLD"
done
