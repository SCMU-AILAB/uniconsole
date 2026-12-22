//! 指令下发的唯一入口：急停检查 → 控制权检查 → 安全限幅 → 下发 → 记录。
//!
//! HANDOFF §8 交互规则在服务端的落实：
//! 1. 急停永远可达：Stop / Estop 不需要控制权；急停期间所有运动指令被拒绝（423 estop_active）。
//!    停止类指令先下发再写库，数据库变慢或故障不会拖住它们。
//! 2. 控制权：运动指令必须由租约持有者发出。
//! 3. 任何停止都会中断正在这台设备上执行的任务和时间轴，不会停下后又被自动任务带走。
//! 4. 松开 300 ms 自动停止：由机器人端看门狗保证；前端断线时服务端补发 Stop。
//!
//! 除高频 `move` 外，每条指令（包括被拒绝的）都写进指令日志，`error` 为错误码。

use std::time::{Duration, Instant};

use futures::future::join_all;
use serde::Serialize;
use serde_json::json;
use uuid::Uuid;

use crate::{
    auth::AuthUser,
    error::{AppError, AppResult},
    models::Role,
    protocol::{Command, ServerEvent, ServerToRobot},
    services::{audit, estop::EstopService, events},
    state::AppState,
};

#[derive(Clone, Copy)]
pub enum Actor<'a> {
    User(&'a AuthUser),
    /// 不需要控制权的成员操作（告警「远程趴下」、播报）。仍受急停限制
    Override(&'a AuthUser),
    /// 系统自动动作（告警自动处理、租约过期、断线保护）
    System(&'a str),
    /// 任务、时间轴等流程自身的步骤。与 System 的区别：它的停止不会反过来中断自动流程
    Program(&'a str),
}

impl Actor<'_> {
    fn id(&self) -> Option<Uuid> {
        match self {
            Actor::User(u) | Actor::Override(u) => Some(u.id),
            Actor::System(_) | Actor::Program(_) => None,
        }
    }
    fn name(&self) -> &str {
        match self {
            Actor::User(u) | Actor::Override(u) => &u.name,
            Actor::System(s) | Actor::Program(s) => s,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct CommandResult {
    pub cmd_id: Uuid,
    /// None = 未等待回执（高频 move）
    pub ok: Option<bool>,
    /// 错误码：robot_error（机器人执行失败）等
    pub error: Option<String>,
    /// 给人看的错误说明
    pub message: Option<String>,
    /// 下发到收到回执的耗时
    pub latency_ms: Option<u64>,
}

fn is_manager(u: &AuthUser) -> bool {
    matches!(u.role, Role::Admin | Role::Owner)
}

/// 是否可以解除这台设备的急停
fn check_release(st: &AppState, actor: Actor<'_>, device_id: &str) -> AppResult<()> {
    if st.estop.is_global() {
        return Err(AppError::EstopActive);
    }
    if let Actor::User(u) | Actor::Override(u) = actor
        && !is_manager(u)
    {
        if st.safety.policies().release_needs_manager {
            return Err(AppError::forbidden("需要管理者解除"));
        }
        if !st.leases.can_drive(device_id, u.id) {
            return Err(AppError::forbidden("只有控制者或管理者可以解除急停"));
        }
    }
    Ok(())
}

/// 运动指令的检查与限幅。只读内存，不访问数据库
fn check_motion(
    st: &AppState,
    actor: Actor<'_>,
    device_id: &str,
    cmd: &mut Command,
) -> AppResult<()> {
    if st.estop.is_active(device_id) {
        return Err(AppError::EstopActive);
    }
    if let Actor::User(u) = actor
        && !st.leases.can_drive(device_id, u.id)
    {
        return Err(AppError::forbidden("你没有该设备的控制权（只读）"));
    }
    st.geofence.check_motion(device_id, cmd)?;
    let (speed, yaw) = speed_limits(st, device_id);
    cmd.clamp(speed, yaw);
    Ok(())
}

/// 当前速度上限：策略与限速区中较小的
fn speed_limits(st: &AppState, device_id: &str) -> (f32, f32) {
    let p = st.safety.policies();
    let speed = st
        .geofence
        .speed_cap(device_id)
        .map_or(p.speed_limit, |cap| cap.min(p.speed_limit));
    (speed, p.max_yaw_rate)
}

/// 把当前策略推给在线机器人：导航、技能这类由机器人自己控制速度的动作也要受限
pub fn push_policy(st: &AppState, device_id: &str) {
    let p = st.safety.policies();
    let (max_speed_mps, max_yaw_rate) = speed_limits(st, device_id);
    let _ = st.hub.send_raw(
        device_id,
        ServerToRobot::Policy {
            max_speed_mps,
            max_yaw_rate,
            lost_link_action: p.lost_link_action,
            heartbeat_timeout_ms: p.heartbeat_timeout_ms,
        },
    );
}

/// 停止到来：中断正在这台设备上执行的任务与时间轴
fn interrupt(st: &AppState, device_id: &str, why: &str) {
    st.missions.interrupt_device(device_id, why);
    st.fleet_player.interrupt_device(device_id);
}

fn publish_estop(st: &AppState, device_id: Option<&str>, active: bool, by: &str) {
    st.hub.publish(ServerEvent::Estop {
        device_id: device_id.map(str::to_owned),
        active,
        by: by.to_owned(),
    });
}

pub async fn execute(
    st: &AppState,
    actor: Actor<'_>,
    device_id: &str,
    cmd: Command,
    wait_ack: bool,
) -> AppResult<CommandResult> {
    let wait = wait_ack.then(|| Duration::from_millis(st.cfg.command_timeout_ms));
    execute_with_timeout(st, actor, device_id, cmd, wait).await
}

/// 同 [`execute`]，回执超时由调用方决定（导航这类长指令，机器人到达后才回执）
pub async fn execute_with_timeout(
    st: &AppState,
    actor: Actor<'_>,
    device_id: &str,
    mut cmd: Command,
    wait: Option<Duration>,
) -> AppResult<CommandResult> {
    let started = Instant::now();
    let halt = cmd.is_halt();
    if halt && !matches!(actor, Actor::Program(_)) {
        interrupt(st, device_id, &format!("{} 停止了设备", actor.name()));
    }

    let result = match &cmd {
        Command::Estop { drill: false } => {
            let first = st.estop.set_device(device_id, actor.name());
            publish_estop(st, Some(device_id), true, actor.name());
            let sent = st.hub.dispatch(device_id, cmd.clone(), wait).await;
            EstopService::persist(st, Some(device_id));
            if first {
                let text = format!("{} 触发急停", actor.name());
                events::spawn_record(st, device_id, text, "critical");
            }
            sent
        }
        Command::ReleaseEstop => match check_release(st, actor, device_id) {
            Ok(()) => release_device(st, device_id, actor.name(), wait).await,
            Err(e) => Err(e),
        },
        c if c.is_motion() => match check_motion(st, actor, device_id, &mut cmd) {
            Ok(()) => st.hub.dispatch(device_id, cmd.clone(), wait).await,
            Err(e) => Err(e),
        },
        _ => st.hub.dispatch(device_id, cmd.clone(), wait).await,
    };
    let latency_ms = wait.map(|_| started.elapsed().as_millis() as u64);

    if let (Actor::User(u), Ok(_)) = (actor, &result)
        && cmd.is_motion()
    {
        st.leases.touch(device_id, u.id);
    }

    if !matches!(cmd, Command::Move { .. }) {
        let entry = log_entry(actor, device_id, &cmd, &result);
        if halt {
            let db = st.db.clone();
            tokio::spawn(async move { entry.write(&db).await });
        } else {
            entry.write(&st.db).await;
        }
    }

    let (cmd_id, ack) = result?;
    Ok(CommandResult {
        cmd_id,
        ok: ack.as_ref().map(|a| a.ok),
        error: ack
            .as_ref()
            .and_then(|a| (!a.ok).then(|| "robot_error".to_owned())),
        message: ack.and_then(|a| a.error),
        latency_ms,
    })
}

type Dispatched = AppResult<(Uuid, Option<crate::realtime::Ack>)>;

/// 解除单机急停。机器人拒绝解除时恢复急停标记，两边保持一致
async fn release_device(
    st: &AppState,
    device_id: &str,
    by: &str,
    wait: Option<Duration>,
) -> Dispatched {
    let before = st.estop.device(device_id);
    st.estop.clear_device(device_id);
    st.estop.set_release_pending(device_id, true);
    let wait = wait.unwrap_or(Duration::from_millis(st.cfg.command_timeout_ms));
    let result = st
        .hub
        .dispatch(device_id, Command::ReleaseEstop, Some(wait))
        .await;
    match &result {
        Ok((_, Some(ack))) if ack.ok => st.estop.set_release_pending(device_id, false),
        Ok((_, Some(_))) => {
            st.estop.set_release_pending(device_id, false);
            st.estop
                .set_device(device_id, before.as_ref().map_or(by, |b| b.by.as_str()));
            EstopService::persist(st, Some(device_id));
            return result;
        }
        // 离线或超时：保持「待解除」，机器人重连后补发
        _ => {}
    }
    // 等待期间又有人触发了急停：不要再宣布已解除
    if !st.estop.is_active(device_id) {
        publish_estop(st, Some(device_id), false, by);
        events::spawn_record(st, device_id, format!("{by} 解除急停"), "success");
    }
    EstopService::persist(st, Some(device_id));
    result
}

struct LogEntry {
    cmd_id: Uuid,
    device_id: String,
    actor_id: Option<Uuid>,
    actor_name: String,
    command: serde_json::Value,
    ok: Option<bool>,
    code: Option<String>,
    message: Option<String>,
}

fn log_entry(actor: Actor<'_>, device_id: &str, cmd: &Command, result: &Dispatched) -> LogEntry {
    let (cmd_id, ok, code, message) = match result {
        Ok((id, Some(ack))) => (
            *id,
            Some(ack.ok),
            (!ack.ok).then(|| "robot_error".to_owned()),
            ack.error.clone(),
        ),
        Ok((id, None)) => (*id, None, None, None),
        Err(e) => (
            Uuid::new_v4(),
            Some(false),
            Some(e.code().to_owned()),
            Some(e.to_string()),
        ),
    };
    LogEntry {
        cmd_id,
        device_id: device_id.to_owned(),
        actor_id: actor.id(),
        actor_name: actor.name().to_owned(),
        command: json!(cmd),
        ok,
        code,
        message,
    }
}

impl LogEntry {
    async fn write(self, db: &sqlx::PgPool) {
        let res = sqlx::query(
            "INSERT INTO command_log (id, device_id, actor_id, actor_name, command, ok, error, error_code, acked_at)
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, CASE WHEN $6 IS NULL THEN NULL ELSE now() END)",
        )
        .bind(self.cmd_id)
        .bind(self.device_id)
        .bind(self.actor_id)
        .bind(self.actor_name)
        .bind(self.command)
        .bind(self.ok)
        .bind(self.message)
        .bind(self.code)
        .execute(db)
        .await;
        if let Err(e) = res {
            tracing::warn!(error = %e, "写指令日志失败");
        }
    }
}

/// 成员触发单机急停：等待机器人确认，审计在后台写
pub async fn estop_device(
    st: &AppState,
    user: &AuthUser,
    device_id: &str,
) -> AppResult<CommandResult> {
    let cmd = Command::Estop { drill: false };
    let result = execute(st, Actor::User(user), device_id, cmd, true).await;
    let confirmed = matches!(&result, Ok(r) if r.ok == Some(true));
    let (st, user, id) = (st.clone(), user.clone(), device_id.to_owned());
    tokio::spawn(async move {
        let label = audit::device_label(&st, &id).await;
        let text = format!("急停 {label}");
        let detail = json!({ "confirmed": confirmed });
        audit::record(&st, &user, audit::Kind::Control, text, &label, detail).await;
    });
    result
}

/// 全局急停 / 解除的结果
#[derive(Debug, Default, Serialize)]
pub struct GlobalEstopResult {
    pub global_estop: bool,
    /// 机器人确认已执行的设备
    pub confirmed: Vec<String>,
    /// 在线但没有确认（超时或执行失败）的设备：不能当作已经停下 / 已经解除
    pub unconfirmed: Vec<String>,
    /// 解除全局急停后，仍处于单机急停的设备
    pub still_stopped: Vec<String>,
}

/// 触发全局急停（Safety.dc.html、⌘⇧E）。先改内存并下发，数据库在后台写
pub async fn trigger_global_estop(st: &AppState, user: &AuthUser) -> GlobalEstopResult {
    st.estop.set_global(&user.name, user.id);
    publish_estop(st, None, true, &user.name);
    st.missions
        .interrupt_all(&format!("{} 触发全局急停", user.name));
    st.fleet_player.stop_all();

    let wait = Duration::from_millis(st.cfg.command_timeout_ms);
    let sends = join_all(st.hub.online_ids().into_iter().map(|id| async move {
        let cmd = Command::Estop { drill: false };
        let ok = match st.hub.dispatch(&id, cmd, Some(wait)).await {
            Ok((_, Some(ack))) => ack.ok,
            Ok(_) => false,
            Err(e) => {
                tracing::error!(device = %id, error = %e, "全局急停未得到确认");
                false
            }
        };
        (id, ok)
    }));
    let acks = sends.await;
    EstopService::persist(st, None);

    let mut out = GlobalEstopResult {
        global_estop: true,
        ..Default::default()
    };
    for (id, ok) in acks {
        let text = format!("{} 触发全局急停", user.name);
        events::spawn_record(st, &id, text, "critical");
        if ok {
            out.confirmed.push(id);
        } else {
            out.unconfirmed.push(id);
        }
    }
    let (st, user, detail) = (st.clone(), user.clone(), json!(out));
    tokio::spawn(async move {
        let paused = sqlx::query(
            "UPDATE fleet_sessions SET paused = TRUE, updated_at = now() WHERE active AND NOT paused",
        )
        .execute(&st.db)
        .await;
        if paused.is_ok_and(|r| r.rows_affected() > 0) {
            st.hub
                .publish(ServerEvent::changed("fleet_sessions", None::<String>));
        }
        let text = format!("{} 触发全局急停", user.name);
        audit::record(&st, &user, audit::Kind::Control, text, "全部设备", detail).await;
        st.hub
            .publish(ServerEvent::changed("safety", None::<String>));
    });
    out
}

/// 解除全局急停：影响所有设备，始终需要管理者。单独急停的设备保持急停
pub async fn release_global_estop(st: &AppState, user: &AuthUser) -> AppResult<GlobalEstopResult> {
    if !is_manager(user) {
        return Err(AppError::forbidden("需要管理者解除"));
    }
    // 离线设备可能带着全局急停的锁离线，登记为待解除，重连后补发。查询失败时只处理在线设备
    let mut ids = st.hub.online_ids();
    match sqlx::query_scalar::<_, String>("SELECT id FROM devices")
        .fetch_all(&st.db)
        .await
    {
        Ok(all) => ids = all,
        Err(e) => tracing::error!(error = %e, "读取设备列表失败，离线设备需要重连后手动解除"),
    }
    st.estop.clear_global();
    publish_estop(st, None, false, &user.name);
    EstopService::persist(st, None);

    let mut out = GlobalEstopResult::default();
    let mut online = Vec::new();
    for id in ids {
        if st.estop.is_active(&id) {
            out.still_stopped.push(id);
        } else if st.hub.is_online(&id) {
            online.push(id);
        } else {
            st.estop.set_release_pending(&id, true);
            EstopService::persist(st, Some(&id));
        }
    }
    let acks = join_all(online.into_iter().map(|id| async move {
        let ok = EstopService::deliver_release(st, &id).await;
        (id, ok)
    }))
    .await;
    for (id, ok) in acks {
        let text = format!("{} 解除全局急停", user.name);
        events::spawn_record(st, &id, text, "success");
        if ok {
            out.confirmed.push(id);
        } else {
            out.unconfirmed.push(id);
        }
    }
    audit::record(
        st,
        user,
        audit::Kind::Control,
        format!("{} 解除全局急停", user.name),
        "全部设备",
        json!(out),
    )
    .await;
    st.hub
        .publish(ServerEvent::changed("safety", None::<String>));
    Ok(out)
}
