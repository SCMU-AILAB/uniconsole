#!/usr/bin/env bash
# 用临时数据库 + 本机服务端 + 模拟机器人跑 test/e2e/live_console_e2e_test.dart。
# 前提：本机 Postgres（server/docker-compose.yml 的 db）、已编译的服务端（cargo build）、robot/.venv（uv sync）、jq。
# 只监听 127.0.0.1；结束后删除临时数据库，不碰开发库和真机。
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
db=uniconsole_console_e2e
pg=${E2E_PG:-postgres://uniconsole:uniconsole@127.0.0.1:5432}
port=${E2E_PORT:-18080}
api=http://127.0.0.1:$port/api/v1
tmp=$(mktemp -d)
pids=()
sql() { docker compose -f "$root/server/docker-compose.yml" exec -T db psql -q -U uniconsole -d postgres -c "$1"; }
cleanup() {
  ((${#pids[@]})) && kill "${pids[@]}" 2>/dev/null
  wait 2>/dev/null
  sql "DROP DATABASE IF EXISTS $db WITH (FORCE)" || true
  rm -rf "$tmp"
}
trap cleanup EXIT

sql "DROP DATABASE IF EXISTS $db WITH (FORCE)"
sql "CREATE DATABASE $db"
password=$(openssl rand -hex 12)
# 在空目录启动，避免读到开发用的 .env。
(cd "$tmp" && exec env BIND_ADDR=127.0.0.1:"$port" DATABASE_URL="$pg/$db" JWT_SECRET="$(openssl rand -hex 32)" \
  BOOTSTRAP_ADMIN=e2e BOOTSTRAP_PASSWORD="$password" "$root/server/target/debug/uniconsole-server" >"$tmp/server.log" 2>&1) &
pids+=($!)
for _ in $(seq 60); do curl -sf -m 2 "http://127.0.0.1:$port/healthz" >/dev/null && break; sleep .25; done

post() { curl -sf -X POST "$api$1" -H 'content-type: application/json' ${token:+-H "authorization: Bearer $token"} -d "$2"; }
token=
token=$(post /auth/login "{\"handle\":\"e2e\",\"password\":\"$password\"}" | jq -er .token) || { cat "$tmp/server.log"; exit 1; }
device=mock-01
device_token=$(post /devices "{\"id\":\"$device\",\"name\":\"Mock\",\"code\":\"MOCK-01\",\"model\":\"Mock Dog\",\"kind\":\"dog\"}" | jq -er .token)
(cd "$tmp" && exec env SERVER_URL="ws://127.0.0.1:$port/api/v1/robot/ws" DEVICE_ID=$device DEVICE_TOKEN="$device_token" \
  ADAPTER=mock API_PORT=$((port + 1)) "$root/robot/.venv/bin/uniagent" >"$tmp/robot.log" 2>&1) &
pids+=($!)
sleep 7 # 攒几秒遥测供录制测试使用

cd "$root/frontend"
HOME_DOWNLOADS=$tmp/Downloads
mkdir -p "$HOME_DOWNLOADS"
if ! UNICONSOLE_E2E_CONSOLE_URL=http://127.0.0.1:$port UNICONSOLE_E2E_TOKEN=$token UNICONSOLE_E2E_DEVICE=$device \
  UNICONSOLE_E2E_DOWNLOADS=$HOME_DOWNLOADS flutter test --no-pub -r expanded test/e2e/live_console_e2e_test.dart; then
  echo "--- server.log"; tail -30 "$tmp/server.log"
  echo "--- robot.log"; tail -15 "$tmp/robot.log"
  exit 1
fi
