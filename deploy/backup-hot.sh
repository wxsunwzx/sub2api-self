#!/usr/bin/env bash
# Sub2API 不停机热备份脚本（不中断在线 SSE 流式请求）
# 建议 Crontab: 30 3 * * * /opt/sub2api-self/deploy/backup-hot.sh >> /var/log/sub2api-backup.log 2>&1
set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/sub2api-self/deploy}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/sub2api}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
TARGET_DIR="${BACKUP_ROOT}/${TIMESTAMP}"

mkdir -p "${TARGET_DIR}"

if [[ -f "${DEPLOY_DIR}/.env" ]]; then
  # shellcheck disable=SC1090
  source <(grep -E '^(POSTGRES_USER|POSTGRES_DB)=' "${DEPLOY_DIR}/.env" || true)
  cp "${DEPLOY_DIR}/.env" "${TARGET_DIR}/.env"
  chmod 600 "${TARGET_DIR}/.env"
fi

PG_USER="${POSTGRES_USER:-sub2api}"
PG_DB="${POSTGRES_DB:-sub2api}"

echo "[$(date -Iseconds)] 开始 PostgreSQL 在线热备份 (${PG_DB})..."
sudo docker exec sub2api-postgres pg_dump -U "${PG_USER}" -d "${PG_DB}" -Fc > "${TARGET_DIR}/postgres.dump"

echo "[$(date -Iseconds)] 触发 Redis BGSAVE 快照..."
sudo docker exec sub2api-redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli BGSAVE' >/dev/null || true

if [[ -d "${DEPLOY_DIR}/data" ]]; then
  tar czf "${TARGET_DIR}/app-data.tar.gz" -C "${DEPLOY_DIR}" data
fi

tar czf "${BACKUP_ROOT}/sub2api-hot-${TIMESTAMP}.tar.gz" -C "${BACKUP_ROOT}" "${TIMESTAMP}"
rm -rf "${TARGET_DIR}"
chmod 600 "${BACKUP_ROOT}/sub2api-hot-${TIMESTAMP}.tar.gz"

find "${BACKUP_ROOT}" -maxdepth 1 -name "sub2api-hot-*.tar.gz" -mtime +"${RETENTION_DAYS}" -delete
echo "[$(date -Iseconds)] 热备份完成: ${BACKUP_ROOT}/sub2api-hot-${TIMESTAMP}.tar.gz"
