#!/usr/bin/env bash
# 在后端服务器上运行（幂等）：启动 Caddy，自动申请并续期证书。
#   bash deploy/setup-https.sh <公网 IPv4 或域名>
# 前提：公网 443 和 80 已由 frp 转发到本机 8443 / 8880，见 deploy/https.md。
set -euo pipefail

cd "$(dirname "$0")/.."
PUBLIC_HOST=${1:?用法: bash deploy/setup-https.sh <公网 IPv4 或域名>}
[[ $PUBLIC_HOST =~ ^[A-Za-z0-9.-]+$ ]] || { echo '地址只能是 IPv4 或域名，不带协议和端口'; exit 1; }
UPSTREAM_PORT=${UPSTREAM_PORT:-$(sed -nE 's/^BIND_ADDR=.*:([0-9]+)$/\1/p' .env)}
: "${UPSTREAM_PORT:?读不到 .env 里的 BIND_ADDR 端口}"
IMAGE=caddy:2

# IP 证书需要较新的 Caddy，先更新镜像
sudo docker pull -q "$IMAGE" >/dev/null
run=(--network host
  -e "PUBLIC_HOST=$PUBLIC_HOST" -e "UPSTREAM_PORT=$UPSTREAM_PORT"
  -v "$PWD/deploy/Caddyfile:/etc/caddy/Caddyfile:ro")
sudo docker run --rm "${run[@]}" "$IMAGE" caddy validate --config /etc/caddy/Caddyfile >/dev/null

sudo docker rm -f uniconsole-caddy >/dev/null 2>&1 || true
# 证书和 ACME 账号在 uniconsole-caddy 卷里，重建容器不会重复申请
sudo docker run -d --name uniconsole-caddy --restart unless-stopped "${run[@]}" \
  -v uniconsole-caddy:/data "$IMAGE" >/dev/null

echo "等待证书…"
for _ in $(seq 1 60); do
  if curl --noproxy '*' -sf -m 5 "https://$PUBLIC_HOST/healthz" >/dev/null; then
    echo "HTTPS 可用：https://$PUBLIC_HOST"
    echo '接下来：按 deploy/https.md 关闭公网明文端口，再设置 TRUST_PROXY=true'
    exit 0
  fi
  sleep 2
done
echo '两分钟内没有拿到可用的 HTTPS。最近的日志：'
sudo docker logs --tail 20 uniconsole-caddy
exit 1
