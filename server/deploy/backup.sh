#!/usr/bin/env bash
# 备份数据库（在服务器上运行，由 uniconsole-backup.timer 每天调用；部署前也会调用）。
#   bash deploy/backup.sh
# 可选环境变量：BACKUP_DIR（缺省 ~/uniconsole-backups）、BACKUP_KEEP_DAYS（缺省 14）、
#   BACKUP_REMOTE（如 user@host:dir，再复制一份到别的机器）、DB_CONTAINER、DB_NAME。
set -euo pipefail

DB_CONTAINER=${DB_CONTAINER:-uniconsole-db}
DB_NAME=${DB_NAME:-uniconsole}
DIR=${BACKUP_DIR:-$HOME/uniconsole-backups}
KEEP_DAYS=${BACKUP_KEEP_DAYS:-14}
DOCKER=(docker)
docker info >/dev/null 2>&1 || DOCKER=(sudo -n docker)

umask 077
mkdir -p "$DIR"
file="$DIR/uniconsole-$(date +%Y%m%d-%H%M%S).dump"
trap 'rm -f "$file.part"' EXIT

"${DOCKER[@]}" exec "$DB_CONTAINER" pg_dump -U uniconsole -Fc "$DB_NAME" > "$file.part"
# 能完整列出目录才算数，截断的文件不能冒充备份
"${DOCKER[@]}" exec -i "$DB_CONTAINER" pg_restore --list < "$file.part" | grep 'TABLE DATA public members' >/dev/null \
  || { echo '备份校验失败：文件不完整' >&2; exit 1; }
mv "$file.part" "$file"
echo "已备份：$file（$(du -h "$file" | cut -f1)）"

if [[ -n "${BACKUP_REMOTE:-}" ]]; then
  rsync -a --timeout=60 "$file" "$BACKUP_REMOTE/"
  echo "已复制到 $BACKUP_REMOTE"
fi
# 新备份成功之后才清理旧的
find "$DIR" -maxdepth 1 -name 'uniconsole-*.dump' -mtime "+$KEEP_DAYS" -delete
