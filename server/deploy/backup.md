# 数据库备份与恢复

```bash
BACKUP_REMOTE=user@host:dir bash deploy/setup-backup.sh   # 开启每日备份（03:30），并立即备份一次
bash deploy/backup.sh                                     # 手动备份
systemctl status uniconsole-backup.service                # 最近一次结果
```

- 文件在 `~/uniconsole-backups/`，保留 14 天（`BACKUP_KEEP_DAYS`）。每次备份都会检查文件完整。
- **设置 `BACKUP_REMOTE`**，否则磁盘损坏时备份会一起丢失。需要到对方机器的免密 SSH。
- 备份里有密码哈希、二次验证密钥和邮箱，按敏感数据保管。
- `.env`（JWT 密钥、数据库密码）不在备份里，请另外安全保存一份。
- `deploy.sh` 每次重启前也会备份一次。

恢复：

```bash
sudo systemctl stop uniconsole-server
bash deploy/restore.sh ~/uniconsole-backups/uniconsole-<时间>.dump
sudo systemctl start uniconsole-server
```

恢复先写入新库，成功后才替换；原库改名为 `uniconsole_before_<时间>` 保留。
建议每季度在另一台机器上实际恢复一次，确认备份真的能用。
