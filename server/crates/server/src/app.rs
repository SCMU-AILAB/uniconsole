//! 应用装配：数据库、迁移、共享状态、后台任务、路由与中间件、HTTP 服务。

use std::{sync::Arc, time::Duration};

use anyhow::Context;
use axum::{
    Router,
    http::{HeaderValue, Method, header},
};
use serde_json::json;
use sqlx::{PgPool, postgres::PgPoolOptions};
use tower_http::{
    cors::{AllowOrigin, Any, CorsLayer},
    trace::TraceLayer,
};

use crate::{
    auth,
    config::Config,
    models::Role,
    protocol::{Command, ServerEvent},
    realtime::{Hub, spawn_telemetry_writer},
    routes,
    services::{
        alerting::AlertEngine,
        audit,
        control::{self, Actor},
        estop::EstopService,
        events,
        leases::LeaseService,
        missions::{self, MissionRunner},
        safety::SafetyService,
        sessions::LoginLimiter,
    },
    state::AppState,
};

/// 连接数据库、执行迁移、创建初始管理员，并加载各服务的内存状态
pub async fn build_state(cfg: Arc<Config>) -> anyhow::Result<AppState> {
    let db = PgPoolOptions::new()
        .max_connections(cfg.db_max_connections)
        .acquire_timeout(Duration::from_secs(5))
        .connect(&cfg.database_url)
        .await
        .context("连接数据库失败")?;
    // 回滚到旧版本时，库里会有旧版本不认识的迁移；迁移只增不改，可以忽略
    let mut migrator = sqlx::migrate!("../../migrations");
    migrator.set_ignore_missing(true);
    migrator.run(&db).await.context("数据库迁移失败")?;
    state_from(db, cfg).await
}

/// 用已迁移好的数据库组装共享状态（集成测试直接用它）
pub async fn state_from(db: PgPool, cfg: Arc<Config>) -> anyhow::Result<AppState> {
    bootstrap_admin(&db, &cfg).await?;

    // 启动时所有设备都视为离线，等待机器人重新连接
    sqlx::query("UPDATE devices SET status = 'offline' WHERE status <> 'offline'")
        .execute(&db)
        .await?;
    // 时间轴播放只存在于内存，重启后都已中断
    sqlx::query("UPDATE fleet_sessions SET playback_started_at = NULL WHERE playback_started_at IS NOT NULL")
        .execute(&db)
        .await?;

    // reqwest 与 sqlx 共用 rustls：显式选 ring 作为加密实现（不引入 aws-lc 的 C 构建）
    let _ = rustls::crypto::ring::default_provider().install_default();
    let http = reqwest::Client::builder()
        .user_agent(concat!("UniConsole/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(5))
        // 不跟随跳转：否则通过校验的 webhook 地址可以跳到内网
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .context("创建 HTTP 客户端失败")?;

    let hub = Arc::new(Hub::new());
    Ok(AppState {
        http,
        leases: Arc::new(LeaseService::load(db.clone(), hub.clone()).await?),
        safety: Arc::new(SafetyService::load(&db).await?),
        estop: Arc::new(EstopService::load(&db).await?),
        alerts: Arc::new(AlertEngine::load(&db).await?),
        missions: Arc::new(MissionRunner::default()),
        fleet_player: Arc::default(),
        webrtc: Arc::default(),
        geofence: Arc::new(crate::services::geofence::Geofence::load(&db).await?),
        telemetry_tx: spawn_telemetry_writer(db.clone()),
        login_limiter: Arc::new(LoginLimiter::default()),
        mailer: Arc::new(crate::services::mailer::Mailer::from_config(&cfg)?),
        code_limiter: Arc::default(),
        hub,
        cfg,
        db,
    })
}

/// 完整的 HTTP 应用（路由 + CORS + 请求日志）
pub fn app(state: AppState) -> Router {
    let cors = cors(&state.cfg);
    routes::router(state)
        .layer(cors)
        // 默认的 span 会带上完整 URI；WS 和下载链接的令牌在查询串里，日志只记路径
        .layer(
            TraceLayer::new_for_http().make_span_with(|r: &axum::http::Request<_>| {
                tracing::info_span!("request", method = %r.method(), path = r.uri().path())
            }),
        )
}

/// 启动服务直到收到 Ctrl-C / SIGTERM
pub async fn run(cfg: Config) -> anyhow::Result<()> {
    let cfg = Arc::new(cfg);
    let state = build_state(cfg.clone()).await?;
    tokio::spawn(lease_sweeper(state.clone()));
    tokio::spawn(retention_cleaner(state.clone()));
    tokio::spawn(missions::scheduler(state.clone()));
    tokio::spawn(crate::services::notify::escalator(state.clone()));

    let listener = tokio::net::TcpListener::bind(cfg.bind_addr).await?;
    tracing::info!("UniConsole 服务已启动：http://{}", cfg.bind_addr);
    axum::serve(
        listener,
        app(state).into_make_service_with_connect_info::<std::net::SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal())
    .await?;
    Ok(())
}

fn cors(cfg: &Config) -> CorsLayer {
    let layer = CorsLayer::new()
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PUT,
            Method::PATCH,
            Method::DELETE,
        ])
        .allow_headers([
            header::AUTHORIZATION,
            header::CONTENT_TYPE,
            "x-client".parse().unwrap(),
        ]);
    if cfg.cors_origins.iter().any(|o| o == "*") {
        tracing::warn!("CORS_ORIGINS=*，允许任意网页访问（仅限开发环境）");
        layer.allow_origin(Any)
    } else {
        let origins: Vec<HeaderValue> = cfg
            .cors_origins
            .iter()
            .filter_map(|o| o.parse().ok())
            .collect();
        layer.allow_origin(AllowOrigin::list(origins))
    }
}

/// 首次启动且没有任何成员时，按环境变量创建平台管理员
async fn bootstrap_admin(db: &PgPool, cfg: &Config) -> anyhow::Result<()> {
    let (count,): (i64,) = sqlx::query_as("SELECT count(*) FROM members")
        .fetch_one(db)
        .await?;
    if count > 0 {
        return Ok(());
    }
    let Some((handle, password)) = &cfg.bootstrap_admin else {
        tracing::warn!("数据库中没有任何成员，请设置 BOOTSTRAP_ADMIN / BOOTSTRAP_PASSWORD 后重启");
        return Ok(());
    };
    let hash = auth::hash_password_async(password.clone()).await?;
    sqlx::query("INSERT INTO members (handle, name, password_hash, role, color) VALUES ($1, $1, $2, $3, '#5856D6')")
        .bind(handle)
        .bind(hash)
        .bind(Role::Admin)
        .execute(db)
        .await?;
    tracing::info!(handle, "已创建初始管理员");
    Ok(())
}

/// 每秒检查租约（Safety.dc.html）：
/// - 过期：`stop_release` 停止并释放；`stop_only` 只停止，持有者可续回，其他人也可直接申请
/// - 空闲：持有者超过 `idle_release_secs` 没有任何操作则释放
async fn lease_sweeper(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    let mut round = 0u32;
    loop {
        tick.tick().await;
        round = round.wrapping_add(1);
        if round.is_multiple_of(10)
            && let Err(e) = st.leases.reconcile().await
        {
            tracing::warn!(error = %e, "校正租约缓存失败");
        }
        let p = st.safety.policies();
        let release = p.lease_expiry_action == "stop_release";
        match st.leases.sweep_expired(release).await {
            Ok(expired) => {
                for lease in expired {
                    lease_ended(
                        &st,
                        &lease,
                        if release {
                            "控制权到期，已停止并释放"
                        } else {
                            "控制权到期，已停止"
                        },
                    )
                    .await;
                }
            }
            Err(e) => tracing::error!(error = %e, "检查过期租约失败"),
        }
        if p.idle_release_secs > 0 {
            match st
                .leases
                .sweep_idle(Duration::from_secs(p.idle_release_secs as u64))
                .await
            {
                Ok(idle) => {
                    for lease in idle {
                        let text =
                            format!("持有者 {} 秒无操作，自动释放控制权", p.idle_release_secs);
                        lease_ended(&st, &lease, &text).await;
                    }
                }
                Err(e) => tracing::error!(error = %e, "检查空闲租约失败"),
            }
        }
    }
}

async fn lease_ended(st: &AppState, lease: &crate::models::Lease, text: &str) {
    let _ = control::execute(
        st,
        Actor::System("租约到期"),
        &lease.device_id,
        Command::Stop,
        false,
    )
    .await;
    let label = audit::device_label(st, &lease.device_id).await;
    events::record(st, &lease.device_id, text, "warning").await;
    if let Some(holder) = lease.holder_id {
        st.hub.publish(ServerEvent::Notice {
            member_id: holder,
            level: "warning".into(),
            text: format!("{label}：{text}"),
        });
    }
    audit::record_system(
        st,
        audit::Kind::Control,
        format!("{label} {text}"),
        &label,
        json!({ "holder": lease.holder() }),
    )
    .await;
}

/// 每小时清理超过保留期（默认 30 天）的数据。
/// 自动录制（告警、联调）到期一起清理；手动录制和剪辑的片段连同其中的遥测与指令保留
async fn retention_cleaner(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(3600));
    loop {
        tick.tick().await;
        let days = crate::services::settings::get(&st, "recording_retention_days", json!(30))
            .await
            .ok()
            .and_then(|v| v.as_i64())
            .unwrap_or(30)
            .max(1);
        if let Err(e) = sqlx::query(
            "DELETE FROM recordings WHERE end_at < now() - make_interval(days => $1)
               AND created_by IS NULL AND clip_of IS NULL
               AND NOT EXISTS (SELECT 1 FROM recordings c WHERE c.clip_of = recordings.id)",
        )
        .bind(days as i32)
        .execute(&st.db)
        .await
        {
            tracing::warn!(error = %e, "清理过期录制失败");
        }
        for table in ["telemetry", "command_log", "device_logs", "device_events"] {
            let col = match table {
                "telemetry" => "ts",
                "command_log" => "created_at",
                _ => "at",
            };
            let keep = if matches!(table, "telemetry" | "command_log") {
                format!(
                    " AND NOT EXISTS (SELECT 1 FROM recordings r
                       WHERE t.device_id = ANY(r.device_ids) AND t.{col} BETWEEN r.start_at AND r.end_at)"
                )
            } else {
                String::new()
            };
            let sql = format!(
                "DELETE FROM {table} t WHERE t.{col} < now() - make_interval(days => $1){keep}"
            );
            if let Err(e) = sqlx::query(sqlx::AssertSqlSafe(sql))
                .bind(days as i32)
                .execute(&st.db)
                .await
            {
                tracing::warn!(error = %e, table, "清理过期数据失败");
            }
        }
        let _ = sqlx::query("DELETE FROM email_codes WHERE expires_at < now()")
            .execute(&st.db)
            .await;
    }
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        if let Ok(mut s) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            s.recv().await;
        }
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! { _ = ctrl_c => {}, _ = term => {} }
    tracing::info!("正在关闭服务…");
}
