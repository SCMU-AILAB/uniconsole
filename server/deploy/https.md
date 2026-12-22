# HTTPS

目前公网入口是明文 HTTP：账号密码、登录令牌、机器人令牌和控制指令都能被中途窃听或篡改。
Let's Encrypt 可以直接给公网 IP 签发证书（有效期约 6 天，自动续期），不需要域名和备案。

```
客户端 / 机器人 ──TLS──▶ 云主机 frps :443 ──原样转发──▶ frpc ──▶ 本机 Caddy :8443 ──▶ uniconsole-server :8800
```

TLS 在后端服务器上终止，云主机只转发加密后的数据，看不到内容。

## 开启

1. 云安全组放行 **TCP 443 和 80**（80 用于证书验证和跳转）。确认云主机上没有别的程序占用这两个端口，
   frps 的 `allowPorts` 如有限制也要加上。
2. 按 `frpc-uniconsole.toml.example` 增加 `uniconsole-https` 和 `uniconsole-http` 两段，重启 `frpc-uniconsole.service`。
3. 在后端服务器上运行 `bash deploy/setup-https.sh <公网 IP>`，看到「HTTPS 可用」为止。
4. 客户端登录页的服务器地址改填公网 IP（不带端口，默认 https）；机器人 `.env` 的地址改成 `wss://<公网 IP>/api/v1/robot/ws`。
5. 全部切换后，删除 frpc 里明文的 `uniconsole-api` 一段并重启 frpc。
6. **第 5 步完成之后**，在 `.env` 设置 `TRUST_PROXY=true` 并重启服务。登录限流和审计从此使用真实客户端 IP。
   明文端口还开着时不能设置：从那里进来的请求可以伪造 `X-Forwarded-For`。
7. 轮换曾经在明文下传输过的凭据：机器人令牌（管理员调用 `POST /api/v1/devices/{id}/token` 重新生成，再写进机器人的 `.env`）、成员密码；重新生成 `JWT_SECRET` 会让所有人重新登录。

局域网内仍可用 `http://<内网 IP>:8800` 直连。

## 排查

- `sudo docker logs uniconsole-caddy`：申请失败多半是 443 / 80 没有从公网通到本机。
- 证书只有 6 天，机器连续离线超过这个时间后，重新上线会先续期，期间短暂不可用。
- Let's Encrypt 对同一地址有申请次数限制，不要反复删除 `uniconsole-caddy` 卷。
