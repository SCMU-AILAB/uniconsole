//! 登录会话：签发（登录 / 接受邀请 / API 令牌）、登录失败限流。

use std::time::{Duration, Instant};

use chrono::{Duration as ChronoDuration, Utc};
use dashmap::DashMap;
use serde::Serialize;
use uuid::Uuid;

use crate::{
    auth,
    error::{AppError, AppResult},
    extract::ClientInfo,
    models::{Member, MemberRow, SessionKind},
    services::members,
    state::AppState,
};

#[derive(Debug, Serialize)]
pub struct LoginResponse {
    pub token: String,
    pub expires_in: i64,
    pub session_id: Uuid,
    pub member: Member,
}

/// 为成员新建一个会话并签发 JWT
pub async fn issue(
    st: &AppState,
    member_id: Uuid,
    kind: SessionKind,
    name: &str,
    info: &ClientInfo,
    ttl_secs: i64,
) -> AppResult<(Uuid, String)> {
    let session_id: Uuid = sqlx::query_scalar(
        "INSERT INTO sessions (member_id, kind, name, client, ip, expires_at)
         VALUES ($1, $2, $3, $4, $5, $6) RETURNING id",
    )
    .bind(member_id)
    .bind(kind)
    .bind(name)
    .bind(&info.client)
    .bind(&info.ip)
    .bind(Utc::now() + ChronoDuration::seconds(ttl_secs))
    .fetch_one(&st.db)
    .await?;
    let token = auth::issue_token(&st.cfg.jwt_secret, ttl_secs, member_id, session_id)?;
    Ok((session_id, token))
}

/// 登录成功后的统一响应（登录、接受邀请都用它）
pub async fn login_response(
    st: &AppState,
    row: MemberRow,
    info: &ClientInfo,
    device_name: Option<String>,
) -> AppResult<LoginResponse> {
    let name = device_name
        .filter(|n| !n.trim().is_empty())
        .unwrap_or_else(|| default_session_name(&info.client));
    let ttl = st.cfg.jwt_ttl_secs;
    let (session_id, token) = issue(st, row.id, SessionKind::Login, &name, info, ttl).await?;
    sqlx::query("UPDATE members SET last_seen_at = now() WHERE id = $1")
        .bind(row.id)
        .execute(&st.db)
        .await?;
    Ok(LoginResponse {
        token,
        expires_in: ttl,
        session_id,
        member: members::view(st, row).await?,
    })
}

fn default_session_name(client: &str) -> String {
    // 「macOS · 1.0.0」→「macOS」
    client
        .split('·')
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("未知设备")
        .to_owned()
}

/// 账号状态检查（密码已验证之后）
pub fn ensure_active(row: &MemberRow) -> AppResult<()> {
    if row.disabled {
        return Err(AppError::forbidden("账号已停用"));
    }
    if row.expires_at.is_some_and(|e| e <= Utc::now()) {
        return Err(AppError::forbidden("账号已过期"));
    }
    Ok(())
}

// ───────── 登录失败限流 ─────────

const MAX_FAILURES: u32 = 5;
const LOCKOUT: Duration = Duration::from_secs(60);
const WINDOW: Duration = Duration::from_secs(15 * 60);

/// 同一 IP 一分钟内最多尝试登录的次数（不论账号），限制撞库
const MAX_PER_IP: u32 = 30;
const IP_WINDOW: Duration = Duration::from_secs(60);

/// 按「账号 + IP」计数：15 分钟内连续失败 5 次后锁定 60 秒。
///
/// 计数在校验密码**之前**加一（[`Self::attempt`]），成功后清零：
/// 并发发起的一批请求也只有前 5 个能真正校验密码
#[derive(Default)]
pub struct LoginLimiter {
    attempts: DashMap<String, (u32, Instant)>,
    by_ip: DashMap<String, (u32, Instant)>,
    /// 成员 → 用过的最大 TOTP 时间步，防止同一个验证码被重放
    totp_steps: DashMap<Uuid, i64>,
}

impl LoginLimiter {
    pub fn key(handle: &str, ip: &str) -> String {
        format!("{}|{ip}", handle.to_lowercase())
    }

    /// 登记一次尝试；超过上限返回 429
    pub fn attempt(&self, key: &str) -> AppResult<()> {
        if self.attempts.len() > 10_000 {
            self.attempts.retain(|_, (_, t)| t.elapsed() < WINDOW);
        }
        let mut e = self
            .attempts
            .entry(key.to_owned())
            .or_insert((0, Instant::now()));
        let (count, last) = *e;
        if count >= MAX_FAILURES && last.elapsed() < LOCKOUT {
            let wait = (LOCKOUT - last.elapsed()).as_secs().max(1);
            return Err(AppError::TooManyRequests(format!(
                "失败次数过多，请 {wait} 秒后再试"
            )));
        }
        let expired = last.elapsed() > WINDOW || count >= MAX_FAILURES;
        *e = (if expired { 1 } else { count + 1 }, Instant::now());
        Ok(())
    }

    /// 登记该 IP 的一次登录请求；超过上限返回 429
    pub fn attempt_ip(&self, ip: &str) -> AppResult<()> {
        if self.by_ip.len() > 10_000 {
            self.by_ip.retain(|_, (_, t)| t.elapsed() < IP_WINDOW);
        }
        let mut e = self
            .by_ip
            .entry(ip.to_owned())
            .or_insert((0, Instant::now()));
        if e.1.elapsed() >= IP_WINDOW {
            *e = (0, Instant::now());
        }
        if e.0 >= MAX_PER_IP {
            return Err(AppError::TooManyRequests("登录过于频繁，请稍后再试".into()));
        }
        e.0 += 1;
        Ok(())
    }

    pub fn reset(&self, key: &str) {
        self.attempts.remove(key);
    }

    /// 校验 TOTP；通过后该验证码（及更早的）作废
    pub fn verify_totp(&self, member: Uuid, secret: &str, code: &str) -> bool {
        let Some(step) = auth::totp::matching_step(secret, code, Utc::now().timestamp()) else {
            return false;
        };
        let mut used = self.totp_steps.entry(member).or_insert(0);
        let fresh = step > *used;
        if fresh {
            *used = step;
        }
        fresh
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locks_after_five_attempts() {
        let l = LoginLimiter::default();
        let k = LoginLimiter::key("Kanade", "1.2.3.4");
        for _ in 0..5 {
            assert!(l.attempt(&k).is_ok());
        }
        assert!(matches!(l.attempt(&k), Err(AppError::TooManyRequests(_))));
        assert!(l.attempt(&LoginLimiter::key("Kanade", "5.6.7.8")).is_ok());
        l.reset(&k);
        assert!(l.attempt(&k).is_ok());
        assert_eq!(k, "kanade|1.2.3.4");
    }

    #[test]
    fn ip_wide_limit() {
        let l = LoginLimiter::default();
        for _ in 0..MAX_PER_IP {
            assert!(l.attempt_ip("1.2.3.4").is_ok());
        }
        assert!(l.attempt_ip("1.2.3.4").is_err());
        assert!(l.attempt_ip("5.6.7.8").is_ok());
    }

    #[test]
    fn totp_code_is_single_use() {
        let l = LoginLimiter::default();
        let secret = auth::totp::generate_secret();
        let code = auth::totp::code_at(&secret, Utc::now().timestamp()).unwrap();
        assert!(l.verify_totp(Uuid::nil(), &secret, &code));
        assert!(!l.verify_totp(Uuid::nil(), &secret, &code));
    }

    #[test]
    fn session_names() {
        assert_eq!(default_session_name("macOS · 1.0.0"), "macOS");
        assert_eq!(default_session_name(""), "未知设备");
    }
}
