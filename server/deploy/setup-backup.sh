#!/usr/bin/env bash
# 在服务器上运行（幂等）：每天 03:30 自动备份数据库。
#   BACKUP_REMOTE=user@host:dir bash deploy/setup-backup.sh   # 另存一份到其他机器（推荐）
set -euo pipefail
cd "$(dirname "$0")/.."

sudo tee /etc/systemd/system/uniconsole-backup.service >/dev/null <<EOF
[Unit]
Description=UniConsole database backup
After=docker.service

[Service]
Type=oneshot
User=$(id -un)
Environment="BACKUP_REMOTE=${BACKUP_REMOTE:-}"
Environment="BACKUP_KEEP_DAYS=${BACKUP_KEEP_DAYS:-14}"
ExecStart=/usr/bin/env bash $PWD/deploy/backup.sh
EOF
sudo tee /etc/systemd/system/uniconsole-backup.timer >/dev/null <<'EOF'
[Unit]
Description=Daily UniConsole database backup

[Timer]
OnCalendar=*-*-* 03:30:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now uniconsole-backup.timer
sudo systemctl start uniconsole-backup.service   # 立即备份一次，确认可用
systemctl --no-pager list-timers uniconsole-backup.timer
[[ -n "${BACKUP_REMOTE:-}" ]] || echo '注意：备份只存在本机。磁盘损坏时会一起丢失，建议设置 BACKUP_REMOTE。'
