#!/bin/bash
#巡检脚本

set -u

LOG_FILE=/var/log/gitea-check.log
FAILED=0

log() {
    echo "$(date -u "+%Y-%m-%d %H:%M:%S") $1" >> "$LOG_FILE"
}

exec 9>/run/gitea-check.lock
flock -n 9 || { log "已有巡检在运行，本次退出"; exit 1; }

USAGE=$(df --output=pcent / | tail -n 1 | tr -d ' %')
if [ "$USAGE" -lt 80 ]; then
    log "OK 根分区使用率 $USAGE%"
else
    log "FAIL 根分区使用率 $USAGE%，超过 80%"
    FAILED=$((FAILED + 1))
fi

if systemctl is-active --quiet nginx; then
    log "OK nginx 服务在运行"
else
    log "FAIL nginx 服务不在运行"
    FAILED=$((FAILED=FAILED+1))
fi

if systemctl is-active --quiet docker; then
    log "OK docker 服务在运行"
else
    log "FAIL docker 服务不在运行"
    FAILED=$((FAILED=FAILED+1))
fi

if [ "$(docker inspect -f '{{.State.Running}}' gitea)" = "true" ]; then
    log "OK gitea容器在运行"
else
    log "FAIL gitea容器不在运行"
    FAILED=$((FAILED=FAILED+1))
fi

if [ "$(docker inspect -f '{{.State.Running}}' redis)" = "true" ]; then
    log "OK redis容器在运行"
else
    log "FAIL redis容器不在运行"
    FAILED=$((FAILED=FAILED+1))
fi

source /opt/gitea/.env || { log "FAIL 读取 .env 失败，巡检中止" ;exit 1; }

if timeout 10 mysql -h 192.168.249.20 -u gitea -p"$GITEA_DB_PASSWD" -e "SELECT 1" gitea > /dev/null; then
    log "OK MySQL 连通检查成功"
else
    log "FAIL  MySQL 连通检查失败"
    FAILED=$((FAILED=FAILED+1))
fi

if [ "$(timeout 10 curl -s -o /dev/null -w "%{http_code}" --cacert /home/zheng/lab-ca/ca.crt https://192.168.249.10/)" = "200" ]; then
    log "OK HTTPS 检查通过"
else
    log "FAIL HTTPS 检查失败"
    FAILED=$((FAILED=FAILED+1))
fi

if timeout 10 curl -s --cacert /home/zheng/lab-ca/ca.crt https://192.168.249.10/api/v1/repos/zheng-admin/tester1-public-demo | grep -q '"full_name":"zheng-admin/tester1-public-demo"'; then
    log "OK 业务可读检查成功"
else
    log "FAIL 业务可读检查失败"
    FAILED=$((FAILED=FAILED+1))
fi

if openssl x509 -checkend 2592000 -noout -in /etc/nginx/ssl/gitea.crt; then
    log "OK 证书过期检查成功"
else
    log "FAIL 证书过期检查失败"
    FAILED=$((FAILED=FAILED+1))
fi

if systemctl is-active --quiet tomcat; then
    log "OK tomcat 服务在运行"
else
    log "FAIL tomcat 服务不在运行"
    FAILED=$((FAILED + 1))
fi

if [ "$(timeout 10 curl -s -o /dev/null -w "%{http_code}" --cacert /home/zheng/lab-ca/ca.crt https://192.168.249.10:8443/login)" = "200" ]; then
    log "OK 若依 HTTPS 检查通过"
else
    log "FAIL 若依 HTTPS 检查失败"
    FAILED=$((FAILED + 1))
fi

log "巡检结束，失败$FAILED 项"

if [ "$FAILED" -gt 0 ]; then
    exit 1
fi
