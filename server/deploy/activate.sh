#!/usr/bin/env bash
# 由 deploy.sh 在服务器上调用：编译 → 备份数据库 → 重启 → 健康检查，失败时换回旧版本并返回非零。
#   bash deploy/activate.sh [--rollback]
# 换回旧版本只换程序，不动数据库：迁移都是只增不改的，旧版本可以继续使用新表结构。
set -euo pipefail

cd "$(dirname "$0")/.."
BIN=target/release/uniconsole-server
PREV=releases/uniconsole-server.prev
port=$(sed -nE 's/^BIND_ADDR=.*:([0-9]+)$/\1/p' .env)
: "${port:?读不到 .env 里的 BIND_ADDR 端口}"

healthy() {
  for _ in $(seq 1 30); do
    curl --noproxy '*' -sf -m 2 "http://127.0.0.1:$port/healthz" && echo && return 0
    sleep 1
  done
  return 1
}

# 先写成新文件再改名：正在运行的程序文件不能直接覆盖
install_bin() { cp "$1" "$BIN.tmp" && mv -f "$BIN.tmp" "$BIN"; }

if [[ ${1:-} == --rollback ]]; then
  [[ -x $PREV ]] || { echo '没有可以换回的旧版本'; exit 1; }
  install_bin "$PREV"
  sudo systemctl restart uniconsole-server
  healthy || { echo '旧版本也没有通过健康检查，请查看 journalctl -u uniconsole-server'; exit 1; }
  echo '已换回上一个版本'
  exit
fi

mkdir -p releases
[[ -x $BIN ]] && cp "$BIN" releases/uniconsole-server.current
"$HOME/.cargo/bin/cargo" build --release -p uniconsole-server
bash deploy/backup.sh
[[ -x releases/uniconsole-server.current ]] && mv -f releases/uniconsole-server.current "$PREV"
sudo systemctl restart uniconsole-server
if healthy; then
  echo '部署完成'
  exit
fi

echo '新版本没有通过健康检查，最近的日志：'
sudo journalctl -u uniconsole-server -n 30 --no-pager || true
if [[ -x $PREV ]]; then
  install_bin "$PREV"
  sudo systemctl restart uniconsole-server
  healthy && echo '已自动换回旧版本' || echo '旧版本也没有起来，请立即处理'
fi
exit 1
