use std::net::{IpAddr, SocketAddr};

use axum::{
    extract::{ConnectInfo, FromRef, FromRequestParts},
    http::{header, request::Parts},
};
use chrono::{DateTime, Utc};
use uuid::Uuid;

use crate::{error::AppError, models::Role, state::AppState};
use uniconsole_auth::{Access, Perm, rbac, verify_token};

/// 已认证的前端用户。令牌来源：`Authorization: Bearer <jwt>`，
/// 或 WebSocket 场景下的 `?token=<jwt>` 查询参数。
///
/// 每次请求都会按 JWT 中的会话 id 查库：会话被吊销（退出登录）、成员被停用 / 过期、
/// 角色被修改，都会立即生效。
#[derive(Debug, Clone)]
pub struct AuthUser {
    pub id: Uuid,
    pub session_id: Uuid,
    pub name: String,
    pub role: Role,
    /// 只能看视频（访客观察者）：不提供遥测、点云、日志与录制
    pub video_only: bool,
    /// X-Client（审计日志「客户端」列，如「macOS · 1.0.0」）
    pub client: String,
    pub ip: String,
}

impl AuthUser {
    pub fn access(&self, perm: Perm) -> Access {
        rbac::access(self.role, perm)
    }

    /// 非设备相关的权限检查：Scoped 也算有权限
    pub fn require(&self, perm: Perm) -> Result<(), AppError> {
        if self.access(perm) == Access::None {
            return Err(AppError::forbidden("没有权限执行该操作"));
        }
        Ok(())
    }

    /// 遥测、点云、日志、录制等传感器数据
    pub fn require_sensor_data(&self) -> Result<(), AppError> {
        if self.video_only {
            return Err(AppError::forbidden("该账号只能查看视频"));
        }
        self.require(Perm::ViewSensors)
    }

    /// 能否触发急停，见 `access::require_estop`
    pub fn may_estop(&self, sees_any_device: bool) -> bool {
        sees_any_device || matches!(self.role, Role::Admin | Role::Owner)
    }

    /// 长连接复查：会话未吊销，且角色与建立连接时相同
    pub async fn still_valid(&self, db: &sqlx::PgPool) -> sqlx::Result<bool> {
        sqlx::query_scalar(
            "SELECT EXISTS (
                 SELECT 1 FROM sessions s JOIN members m ON m.id = s.member_id
                 WHERE s.id = $1 AND s.revoked_at IS NULL AND s.expires_at > now()
                   AND m.role = $2 AND (m.video_only AND m.role = 'viewer') = $3 AND NOT m.disabled
                   AND (m.expires_at IS NULL OR m.expires_at > now()))",
        )
        .bind(self.session_id)
        .bind(self.role)
        .bind(self.video_only)
        .fetch_one(db)
        .await
    }

    pub fn is_admin(&self) -> bool {
        self.role == Role::Admin
    }
}

fn bearer(parts: &Parts) -> Option<String> {
    if let Some(v) = parts
        .headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
    {
        return v.strip_prefix("Bearer ").map(str::to_owned);
    }
    parts.uri.query().and_then(|q| {
        q.split('&')
            .filter_map(|kv| kv.split_once('='))
            .find(|(k, _)| *k == "token")
            .map(|(_, v)| v.to_owned())
    })
}

/// 头部值按 UTF-8 解码，失败时按 Latin-1（Dart 的 HttpClient 以 Latin-1 发送 `·` 等字符）
fn decode_header(bytes: &[u8]) -> String {
    match std::str::from_utf8(bytes) {
        Ok(s) => s.to_owned(),
        Err(_) => bytes.iter().map(|&b| b as char).collect(),
    }
}

/// 请求方的客户端信息（X-Client、IP），登录等未认证接口也会用到
#[derive(Debug, Clone, Default)]
pub struct ClientInfo {
    pub client: String,
    pub ip: String,
}

impl ClientInfo {
    pub fn from_parts(parts: &Parts, trust_proxy: bool) -> Self {
        let client = parts
            .headers
            .get("x-client")
            .or_else(|| parts.headers.get(header::USER_AGENT))
            .map(|v| decode_header(v.as_bytes()))
            .unwrap_or_default()
            .chars()
            .filter(|c| !c.is_control())
            .take(64)
            .collect();
        let peer = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|c| c.0.ip().to_canonical());
        // 只取最后一段：它由我们自己的代理追加，前面的可以由客户端随意填写
        let forwarded = parts
            .headers
            .get("x-forwarded-for")
            .filter(|_| trust_proxy && peer.is_some_and(|p| p.is_loopback()))
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.rsplit(',').next())
            .and_then(|v| v.trim().parse::<IpAddr>().ok());
        let ip = forwarded
            .or(peer)
            .map(|ip| ip.to_string())
            .unwrap_or_default();
        Self { client, ip }
    }
}

impl<S> FromRequestParts<S> for ClientInfo
where
    AppState: FromRef<S>,
    S: Send + Sync,
{
    type Rejection = std::convert::Infallible;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        let trust = AppState::from_ref(state).cfg.trust_proxy;
        Ok(Self::from_parts(parts, trust))
    }
}

type SessionLookup = (
    Uuid,
    String,
    Role,
    bool,
    Option<DateTime<Utc>>,
    Option<DateTime<Utc>>,
    DateTime<Utc>,
    bool,
);

impl<S> FromRequestParts<S> for AuthUser
where
    AppState: FromRef<S>,
    S: Send + Sync,
{
    type Rejection = AppError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        let app = AppState::from_ref(state);
        let token = bearer(parts).ok_or(AppError::Unauthorized)?;
        let claims = verify_token(&app.cfg.jwt_secret, &token).ok_or(AppError::Unauthorized)?;

        // 顺带刷新会话最近活动时间（每分钟最多写一次）
        let row: Option<SessionLookup> = sqlx::query_as(
            "WITH touch AS (
                 UPDATE sessions SET last_seen_at = now()
                 WHERE id = $1 AND last_seen_at < now() - interval '60 seconds'
             )
             SELECT m.id, m.name, m.role, m.disabled, m.expires_at, s.revoked_at, s.expires_at,
                    m.video_only AND m.role = 'viewer'
             FROM sessions s JOIN members m ON m.id = s.member_id
             WHERE s.id = $1",
        )
        .bind(claims.sid)
        .fetch_optional(&app.db)
        .await?;

        let Some((
            member_id,
            name,
            role,
            disabled,
            member_expires,
            revoked,
            session_expires,
            video_only,
        )) = row
        else {
            return Err(AppError::Unauthorized);
        };
        let now = Utc::now();
        if member_id != claims.sub || revoked.is_some() || session_expires <= now {
            return Err(AppError::Unauthorized);
        }
        if disabled {
            return Err(AppError::forbidden("账号已停用"));
        }
        if member_expires.is_some_and(|e| e <= now) {
            return Err(AppError::forbidden("账号已过期"));
        }

        let info = ClientInfo::from_parts(parts, app.cfg.trust_proxy);
        Ok(AuthUser {
            id: member_id,
            session_id: claims.sid,
            name,
            role,
            video_only,
            client: info.client,
            ip: info.ip,
        })
    }
}

#[cfg(test)]
mod tests {
    use std::net::SocketAddr;

    use axum::{extract::ConnectInfo, http::Request};

    use super::{ClientInfo, decode_header};

    #[test]
    fn forwarded_ip_only_from_trusted_local_proxy() {
        let ip = |peer: &str, trust| {
            let (mut parts, ()) = Request::builder()
                .header("x-forwarded-for", "6.6.6.6, 1.2.3.4")
                .body(())
                .unwrap()
                .into_parts();
            let peer: SocketAddr = peer.parse().unwrap();
            parts.extensions.insert(ConnectInfo(peer));
            ClientInfo::from_parts(&parts, trust).ip
        };
        assert_eq!(ip("127.0.0.1:1", true), "1.2.3.4");
        assert_eq!(ip("127.0.0.1:1", false), "127.0.0.1");
        assert_eq!(ip("9.9.9.9:1", true), "9.9.9.9");
    }

    #[test]
    fn x_client_encodings() {
        assert_eq!(decode_header("macOS · 1.0.0".as_bytes()), "macOS · 1.0.0");
        assert_eq!(decode_header(b"macOS \xb7 1.0.0"), "macOS · 1.0.0");
        assert_eq!(decode_header(b"iOS 1.0"), "iOS 1.0");
    }
}

/// 可选的 JSON 请求体：没有 body 或 body 为空时为 None（无论有没有 `Content-Type: application/json`）。
/// axum 的 `Option<Json<T>>` 在带了 JSON Content-Type 但 body 为空时会返回 400，
/// 而很多 HTTP 客户端（包括前端的 ApiClient）对 DELETE / 无参 POST 也带这个头。
pub struct MaybeJson<T>(pub Option<T>);

impl<S, T> axum::extract::FromRequest<S> for MaybeJson<T>
where
    S: Send + Sync,
    T: serde::de::DeserializeOwned,
{
    type Rejection = AppError;

    async fn from_request(req: axum::extract::Request, state: &S) -> Result<Self, AppError> {
        let bytes = axum::body::Bytes::from_request(req, state)
            .await
            .map_err(|e| AppError::bad_request(e.body_text()))?;
        if bytes.iter().all(u8::is_ascii_whitespace) {
            return Ok(Self(None));
        }
        serde_json::from_slice(&bytes)
            .map(|v| Self(Some(v)))
            .map_err(|e| AppError::bad_request(format!("请求体不是合法的 JSON：{e}")))
    }
}

impl<T> MaybeJson<T> {
    pub fn into_inner(self) -> Option<T> {
        self.0
    }
}

#[cfg(test)]
mod maybe_json_tests {
    use axum::{body::Body, extract::FromRequest, http::Request};

    use super::MaybeJson;

    #[derive(serde::Deserialize, Debug)]
    struct B {
        reason: Option<String>,
    }

    async fn parse(body: &'static str, json_header: bool) -> Result<Option<B>, super::AppError> {
        let mut r = Request::builder().method("DELETE").uri("/x");
        if json_header {
            r = r.header("content-type", "application/json");
        }
        MaybeJson::<B>::from_request(r.body(Body::from(body)).unwrap(), &())
            .await
            .map(MaybeJson::into_inner)
    }

    #[tokio::test]
    async fn empty_body_is_none() {
        assert!(parse("", true).await.unwrap().is_none());
        assert!(parse("", false).await.unwrap().is_none());
        assert_eq!(
            parse(r#"{"reason":"x"}"#, true)
                .await
                .unwrap()
                .unwrap()
                .reason
                .as_deref(),
            Some("x")
        );
        assert!(parse("{", true).await.is_err());
    }
}
