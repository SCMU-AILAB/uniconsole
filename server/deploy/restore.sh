#!/usr/bin/env bash
# 从备份恢复数据库（在服务器上运行）。先恢复到新库，检查无误后再替换，原库改名保留。
#   sudo systemctl stop uniconsole-server      # 先停服务
#   bash deploy/restore.sh ~/uniconsole-backups/uniconsole-20261222-030000.dump
#   sudo systemctl start uniconsole-server
set -euo pipefail

file=${1:?用法: bash deploy/restore.sh <备份文件>}
[[ -s $file ]] || { echo "文件不存在或为空：$file"; exit 1; }
DB_CONTAINER=${DB_CONTAINER:-uniconsole-db}
DB_NAME=${DB_NAME:-uniconsole}
DOCKER=(docker)
docker info >/dev/null 2>&1 || DOCKER=(sudo -n docker)
psql() { "${DOCKER[@]}" exec -i "$DB_CONTAINER" psql -U uniconsole -v ON_ERROR_STOP=1 -qAt "$@"; }

busy=$(psql -d postgres -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '$DB_NAME'")
[[ $busy == 0 ]] || { echo "还有 $busy 个连接在使用数据库，请先停止 uniconsole-server"; exit 1; }

new="${DB_NAME}_restore"
old="${DB_NAME}_before_$(date +%Y%m%d_%H%M%S)"
psql -d postgres -c "DROP DATABASE IF EXISTS $new" -c "CREATE DATABASE $new"
"${DOCKER[@]}" exec -i "$DB_CONTAINER" pg_restore -U uniconsole --exit-on-error --no-owner -d "$new" < "$file"
members=$(psql -d "$new" -c 'SELECT count(*) FROM members')
devices=$(psql -d "$new" -c 'SELECT count(*) FROM devices')
[[ $members -gt 0 ]] || { echo '备份里没有任何成员，已中止，原数据库没有改动'; exit 1; }
psql -d postgres -c "ALTER DATABASE $DB_NAME RENAME TO $old" -c "ALTER DATABASE $new RENAME TO $DB_NAME"
echo "已恢复：$members 个成员、$devices 台设备。原数据库保留为 $old，确认无误后再删除"
