#!/usr/bin/env bash
# 在开发机运行：同步 server/ 到服务器、编译、备份、重启；新版本起不来时自动换回旧版本。
#   deploy/deploy.sh                       # 默认 yaoyifeng@192.168.0.239
#   deploy/deploy.sh user@host --setup     # 首次部署：额外执行 setup.sh
#   deploy/deploy.sh user@host --rollback  # 换回上一个版本
set -euo pipefail

HOST=${1:-yaoyifeng@192.168.0.239}
MODE=${2:-}
REMOTE_DIR=${REMOTE_DIR:-uniconsole/server}
cd "$(dirname "$0")/.."

# 复用同一条 SSH 连接（服务器对频繁新建连接有限流）
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/cm-%r@%h:%p" -o ControlPersist=120 -o ConnectTimeout=15)
ssh() { command ssh "${SSH_OPTS[@]}" "$@"; }

if [[ $MODE != --rollback ]]; then
  # shellcheck disable=SC2029 # REMOTE_DIR 就是要在本机展开
  ssh "$HOST" "mkdir -p $REMOTE_DIR"
  # .env、target 和旧版本留在服务器上（--delete 不会删除被排除的文件）
  rsync -az --delete --exclude target --exclude .env --exclude releases \
    -e "ssh ${SSH_OPTS[*]}" ./ "$HOST:$REMOTE_DIR/"
fi

if [[ $MODE == --setup ]]; then
  # shellcheck disable=SC2029
  ssh -t "$HOST" "cd $REMOTE_DIR && bash deploy/setup.sh"
  exit
fi

# shellcheck disable=SC2029
ssh "$HOST" "cd $REMOTE_DIR && bash deploy/activate.sh $MODE"
