//! 联调会话的公共逻辑：接口（`routes::fleet`）与自动收尾（操控者断线、权限被收回）共用。

use chrono::Utc;
use uuid::Uuid;

use crate::{
    error::{AppError, AppResult},
    models::FleetSession,
    protocol::{Command, ServerEvent},
    services::{
        control::{self, Actor},
        events, recordings,
    },
    state::AppState,
};

pub fn changed(st: &AppState, id: Uuid) {
    st.hub
        .publish(ServerEvent::changed("fleet_sessions", Some(id)));
}

pub async fn load(st: &AppState, id: Uuid) -> AppResult<FleetSession> {
    sqlx::query_as("SELECT * FROM fleet_sessions WHERE id = $1")
        .bind(id)
        .fetch_optional(&st.db)
        .await?
        .ok_or_else(|| AppError::not_found("联调会话不存在"))
}

pub fn session_label(s: &FleetSession) -> String {
    format!("联调会话 #{}「{}」", s.number, s.name)
}

pub async fn stop_devices(st: &AppState, ids: &[String]) {
    for d in ids {
        let _ = control::execute(st, Actor::System("联调结束"), d, Command::Stop, false).await;
    }
}

pub async fn end_session(st: &AppState, s: &FleetSession, by: &str) -> AppResult<()> {
    st.fleet_player.stop(s.id);
    stop_devices(st, &s.device_ids).await;
    if let Some(start) = s.started_at
        && !s.device_ids.is_empty()
    {
        let _ = recordings::auto_record(
            st,
            &session_label(s),
            &s.device_ids,
            start,
            Utc::now(),
            "fleet",
            &s.id.to_string(),
        )
        .await;
    }
    st.leases.release_session(s.id, None).await?;
    sqlx::query(
        "UPDATE fleet_sessions SET active = FALSE, paused = FALSE, updated_at = now() WHERE id = $1",
    )
    .bind(s.id)
    .execute(&st.db)
    .await?;
    for d in &s.device_ids {
        events::record(
            st,
            d,
            format!("{}结束（{by}）", session_label(s)),
            "neutral",
        )
        .await;
    }
    changed(st, s.id);
    Ok(())
}

/// 自动结束会话；已经结束的忽略
pub async fn end_by_id(st: &AppState, id: Uuid, why: &str) -> AppResult<()> {
    let s = load(st, id).await?;
    if s.active {
        end_session(st, &s, why).await?;
    }
    Ok(())
}
