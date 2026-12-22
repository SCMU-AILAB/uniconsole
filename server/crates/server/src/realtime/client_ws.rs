//! 前端实时通道：`GET /api/v1/ws?token=<jwt>`
//!
//! - 下行：按订阅过滤的遥测、设备状态、租约、告警、急停事件
//! - 上行：订阅管理、摇杆 move（高频、无回执）、stop、触发急停
//!
//! 前端消费过慢时：遥测每台设备只保留最新一帧，点云只保留一帧；其余事件不丢，积压过多则断开重连。
//!
//! 登录会话被吊销、角色 / 授权变化时连接会被关闭（关闭码 4001），前端重连后按新权限建立会话。
//!
//! 断线保护：
//! - 连接断开时，对该连接驱动过的设备立即补发 Stop；
//! - 该成员所有连接都断开后，按策略 `disconnect_stop_secs` 停止其控制的全部设备，
//!   `disconnect_release_secs` 后仍未重连则释放其控制权。
//!
//! 点云：`{"type":"pointcloud","device_id","enable":true}` 开启后，服务端以二进制帧推送
//! `[device_id 长度 u8][device_id UTF-8][机器人原始帧：ts i64 LE + N × (f32 x, f32 y) LE]`。

use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    body::Bytes,
    extract::{
        State, WebSocketUpgrade,
        ws::{CloseFrame, Message, WebSocket},
    },
    response::Response,
};
use futures::{SinkExt, StreamExt};
use tokio::sync::{Notify, broadcast::error::RecvError, mpsc};
use uuid::Uuid;

use crate::{
    auth::AuthUser,
    error::{AppError, AppResult},
    protocol::{ClientToServer, Command, ServerEvent},
    realtime::webrtc::Offer,
    services::{
        access,
        control::{self, Actor},
        members,
    },
    state::AppState,
};

pub async fn client_ws(
    State(st): State<AppState>,
    user: AuthUser,
    ws: WebSocketUpgrade,
) -> AppResult<Response> {
    let visible = access::visible_devices(&st.db, &user).await?;
    Ok(ws.on_upgrade(move |socket| handle(st, user, visible.map(HashSet::from_iter), socket)))
}

enum Subs {
    All,
    Some(HashSet<String>),
}

/// 一条前端连接的状态
struct Conn {
    id: Uuid,
    subs: Subs,
    /// 本连接驱动过的设备（断开时补发停止）
    driving: HashSet<String>,
    /// 开启了点云的设备
    clouds: HashSet<String>,
}

fn json(ev: &ServerEvent) -> Message {
    let text = match ev {
        ServerEvent::Forward { payload, .. } => payload.to_string(),
        ev => serde_json::to_string(ev).expect("serialize"),
    };
    Message::Text(text.into())
}

/// 上行消息出错；`request` 与 `device_id` / `session_id` 让前端只处理受影响的部分
fn error(
    e: &AppError,
    request: &str,
    device_id: Option<&str>,
    session_id: Option<&str>,
) -> ServerEvent {
    ServerEvent::Error {
        code: e.code().to_owned(),
        message: e.to_string(),
        request: Some(request.to_owned()),
        device_id: device_id.map(str::to_owned),
        session_id: session_id.map(str::to_owned),
    }
}

fn denied(request: &str, device_id: &str) -> ServerEvent {
    let e = AppError::forbidden(format!("无权访问设备 {device_id}"));
    error(&e, request, Some(device_id), None)
}

/// 待发的遥测：每台设备只保留最新一帧
#[derive(Default)]
struct LatestTelemetry {
    /// 消息与发送顺序：先到先发，更新频繁的设备不会挤掉别的设备
    slots: Mutex<(HashMap<String, Message>, VecDeque<String>)>,
    wake: Notify,
}

impl LatestTelemetry {
    fn put(&self, device_id: &str, msg: Message) {
        let mut slots = self.slots.lock().expect("telemetry slots");
        if slots.0.insert(device_id.to_owned(), msg).is_none() {
            slots.1.push_back(device_id.to_owned());
        }
        drop(slots);
        self.wake.notify_one();
    }

    /// 取消安全：取出后立即返回，没有中间等待
    async fn next(&self) -> Message {
        loop {
            {
                let mut slots = self.slots.lock().expect("telemetry slots");
                let id = slots.1.pop_front();
                if let Some(m) = id.and_then(|id| slots.0.remove(&id)) {
                    return m;
                }
            }
            self.wake.notified().await;
        }
    }
}

/// 权限变化或会话失效时返回。每 30 秒复查一次，兜住漏掉的通知
async fn watch_session(st: AppState, user: AuthUser) {
    let mut kicks = st.hub.subscribe_kicks();
    let mut tick = tokio::time::interval(Duration::from_secs(30));
    tick.tick().await; // 第一次立即触发，跳过：刚刚验证过
    loop {
        tokio::select! {
            k = kicks.recv() => match k {
                Ok(k) if k.member_id == user.id
                    && k.session_id.is_none_or(|s| s == user.session_id)
                    && k.except != Some(user.session_id) => return,
                Ok(_) => continue,
                Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => return,
            },
            _ = tick.tick() => {}
        }
        match user.still_valid(&st.db).await {
            Ok(true) => {}
            Ok(false) => return,
            // 数据库暂时不可用：不因此断开正在操控的人
            Err(e) => tracing::warn!(error = %e, "复查登录会话失败"),
        }
    }
}

fn cloud_frame(device_id: &str, frame: &Bytes) -> Message {
    let id = device_id.as_bytes();
    let mut out = Vec::with_capacity(1 + id.len() + frame.len());
    out.push(id.len().min(255) as u8);
    out.extend_from_slice(&id[..id.len().min(255)]);
    out.extend_from_slice(frame);
    Message::Binary(out.into())
}

async fn handle(st: AppState, user: AuthUser, visible: Option<HashSet<String>>, socket: WebSocket) {
    let (mut sink, mut stream) = socket.split();
    // 写出和接收分离：慢速公网点云不能阻塞上行 Stop / 急停。
    let (tx, mut replies) = mpsc::channel::<Message>(512);
    let (cloud_tx, mut cloud_out) = mpsc::channel::<Message>(1);
    let telemetry = Arc::new(LatestTelemetry::default());
    let latest = telemetry.clone();
    let mut writer = tokio::spawn(async move {
        loop {
            let frame = tokio::select! {
                biased;
                reply = replies.recv() => reply,
                t = latest.next() => Some(t),
                cloud = cloud_out.recv() => cloud,
            };
            let Some(frame) = frame else { break };
            let last = matches!(frame, Message::Close(_));
            if !matches!(
                tokio::time::timeout(Duration::from_secs(2), sink.send(frame)).await,
                Ok(Ok(()))
            ) || last
            {
                break;
            }
        }
    });
    // 视频信令要查库：放到单独任务按顺序处理，不挡住摇杆和停止
    let (signal_tx, mut signal_rx) = mpsc::channel::<ClientToServer>(64);
    let mut guard = tokio::spawn(watch_session(st.clone(), user.clone()));
    let mut events = st.hub.subscribe();
    let mut clouds_rx = st.hub.subscribe_pointcloud();
    let mut conn = Conn {
        id: Uuid::new_v4(),
        subs: Subs::Some(HashSet::new()),
        driving: HashSet::new(),
        clouds: HashSet::new(),
    };
    let visible = Arc::new(visible);
    let can_see = |id: &str| (*visible).as_ref().is_none_or(|v| v.contains(id));
    let signaling = tokio::spawn({
        let (st, user, tx, conn_id) = (st.clone(), user.clone(), tx.clone(), conn.id);
        async move {
            while let Some(msg) = signal_rx.recv().await {
                if let Some(e) = on_signal(&st, &user, conn_id, msg).await
                    && tx.try_send(json(&e)).is_err()
                {
                    break;
                }
            }
        }
    });

    tracing::debug!(user = %user.name, "前端已连接");
    st.hub.user_connected(user.id);
    st.hub
        .publish(ServerEvent::changed("members", Some(user.id)));

    loop {
        tokio::select! {
            _ = &mut writer => break,
            _ = &mut guard => {
                tracing::info!(user = %user.name, "登录状态或权限已变化，断开前端连接");
                let _ = tx.try_send(Message::Close(Some(CloseFrame {
                    code: SESSION_CHANGED,
                    reason: "登录状态或权限已变化".into(),
                })));
                let _ = tokio::time::timeout(Duration::from_secs(1), &mut writer).await;
                break;
            }
            frame = stream.next() => {
                let text = match frame {
                    Some(Ok(Message::Text(t))) => t,
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    Some(Ok(_)) => continue,
                };
                let reply = match serde_json::from_str::<ClientToServer>(text.as_str()) {
                    Err(e) => {
                        let e = AppError::bad_request(format!("无法解析消息：{e}"));
                        Some(error(&e, "unknown", None, None))
                    }
                    Ok(ClientToServer::Estop { device_id }) => {
                        if device_id.as_deref().is_some_and(|id| !can_see(id)) {
                            Some(denied("estop", device_id.as_deref().unwrap_or_default()))
                        } else if !user.may_estop((*visible).as_ref().is_none_or(|v| !v.is_empty())) {
                            Some(error(&AppError::forbidden(access::NO_DEVICE_ESTOP), "estop", None, None))
                        } else {
                            // 要等机器人确认：放到独立任务，期间继续收摇杆和停止
                            let (st, user, tx) = (st.clone(), user.clone(), tx.clone());
                            tokio::spawn(async move {
                                let r = estop(&st, &user, device_id).await;
                                let _ = tx.try_send(json(&r));
                            });
                            None
                        }
                    }
                    Ok(msg @ (ClientToServer::WebrtcOffer { .. }
                        | ClientToServer::WebrtcIce { .. }
                        | ClientToServer::WebrtcClose { .. })) => {
                        if let ClientToServer::WebrtcOffer { device_id, session_id, .. } = &msg
                            && !can_see(device_id)
                        {
                            let e = AppError::forbidden(format!("无权访问设备 {device_id}"));
                            Some(error(&e, "webrtc_offer", Some(device_id), Some(session_id)))
                        } else {
                            if signal_tx.try_send(msg).is_err() {
                                tracing::warn!(user = %user.name, "视频信令积压，丢弃一条");
                            }
                            None
                        }
                    }
                    Ok(msg) => on_message(&st, &user, msg, &mut conn, &can_see).await,
                };
                if let Some(r) = reply
                    && tx.try_send(json(&r)).is_err() { break; }
            }
            ev = events.recv() => {
                let ev = match ev {
                    Ok(ev) => ev,
                    Err(RecvError::Lagged(n)) => {
                        // 丢了哪些事件无从得知：让前端重新拉取
                        tracing::warn!(user = %user.name, skipped = n, "事件积压，要求前端重新同步");
                        if tx.try_send(json(&ServerEvent::Resync)).is_err() { break; }
                        continue;
                    }
                    Err(RecvError::Closed) => break,
                };
                let deliver = match (&*ev, ev.device_id()) {
                    (ServerEvent::Notice { member_id, .. } | ServerEvent::Forward { member_id, .. }, _) => {
                        *member_id == user.id
                    }
                    (e, _) if e.target_conn().is_some() => e.target_conn() == Some(conn.id),
                    (_, None) => true,
                    (_, Some(id)) => can_see(id) && match &conn.subs {
                        Subs::All => true,
                        Subs::Some(set) => set.contains(id),
                    },
                };
                if !deliver {
                    continue;
                }
                if let ServerEvent::Telemetry { device_id, .. } = &*ev {
                    if !user.video_only {
                        telemetry.put(device_id, json(&ev));
                    }
                } else if tx.try_send(json(&ev)).is_err() {
                    break;
                }
            }
            frame = clouds_rx.recv(), if !conn.clouds.is_empty() => {
                match frame {
                    Ok(f) if conn.clouds.contains(&f.0) => {
                        // 点云只保留一个待发帧；队列满即丢弃，避免累积过期数据。
                        let _ = cloud_tx.try_send(cloud_frame(&f.0, &f.1));
                    }
                    Ok(_) | Err(RecvError::Lagged(_)) => {}
                    Err(RecvError::Closed) => break,
                }
            }
        }
    }

    writer.abort();
    guard.abort();
    signaling.abort();

    st.webrtc.client_gone(&st, conn.id);
    for id in conn.driving {
        if let Err(e) = control::execute(
            &st,
            Actor::System("前端断线保护"),
            &id,
            Command::Stop,
            false,
        )
        .await
        {
            tracing::debug!(device = %id, error = %e, "断线保护停止失败");
        }
    }
    if st.hub.user_disconnected(user.id) {
        let _ = sqlx::query("UPDATE members SET last_seen_at = now() WHERE id = $1")
            .bind(user.id)
            .execute(&st.db)
            .await;
        st.hub
            .publish(ServerEvent::changed("members", Some(user.id)));
        if !st.leases.driven_by(user.id).is_empty() {
            tokio::spawn(disconnect_guard(st.clone(), user.clone()));
        }
    }
    tracing::debug!(user = %user.name, "前端已断开");
}

/// 权限变化、会话被吊销时的关闭码（4000–4999 为应用自定义）
const SESSION_CHANGED: u16 = 4001;

/// 上行急停：触发并汇总机器人的确认结果
async fn estop(st: &AppState, user: &AuthUser, device_id: Option<String>) -> ServerEvent {
    let Some(id) = device_id else {
        let r = control::trigger_global_estop(st, user).await;
        return ServerEvent::EstopResult {
            device_id: None,
            confirmed: r.confirmed,
            unconfirmed: r.unconfirmed,
        };
    };
    let ok = matches!(
        control::estop_device(st, user, &id).await,
        Ok(r) if r.ok == Some(true)
    );
    let (confirmed, unconfirmed) = if ok {
        (vec![id.clone()], vec![])
    } else {
        (vec![], vec![id.clone()])
    };
    ServerEvent::EstopResult {
        device_id: Some(id),
        confirmed,
        unconfirmed,
    }
}

/// 操控者所有连接都断开后的保护：先停车，再释放控制权（重连则取消）。
/// 覆盖单机控制和自己发起的联调会话
async fn disconnect_guard(st: AppState, user: AuthUser) {
    let p = st.safety.policies();
    let stop_after = Duration::from_secs(p.disconnect_stop_secs.max(0) as u64);
    let release_after = Duration::from_secs(p.disconnect_release_secs.max(0) as u64);

    tokio::time::sleep(stop_after).await;
    if st.hub.is_user_online(user.id) {
        return;
    }
    for lease in st.leases.driven_by(user.id) {
        let _ = control::execute(
            &st,
            Actor::System("操控者断线"),
            &lease.device_id,
            Command::Stop,
            false,
        )
        .await;
    }

    tokio::time::sleep(release_after.saturating_sub(stop_after)).await;
    if st.hub.is_user_online(user.id) {
        return;
    }
    let why = format!(
        "{} 断线超过 {} 秒，自动释放控制权",
        user.name,
        release_after.as_secs()
    );
    members::release_all(&st, user.id, &why).await;
}

/// 视频信令
async fn on_signal(
    st: &AppState,
    user: &AuthUser,
    conn_id: Uuid,
    msg: ClientToServer,
) -> Option<ServerEvent> {
    let (request, device_id, session_id, result) = match msg {
        ClientToServer::WebrtcOffer {
            device_id,
            session_id,
            sdp,
            streams,
        } => {
            let offer = Offer {
                device_id: device_id.clone(),
                session_id: session_id.clone(),
                sdp,
                streams,
            };
            let r = st.webrtc.offer(st, user, conn_id, offer).await;
            ("webrtc_offer", device_id, session_id, r)
        }
        ClientToServer::WebrtcIce {
            device_id,
            session_id,
            candidate,
        } => {
            let r = st
                .webrtc
                .ice(st, conn_id, &device_id, &session_id, candidate);
            ("webrtc_ice", device_id, session_id, r)
        }
        ClientToServer::WebrtcClose {
            device_id,
            session_id,
        } => {
            let r = st.webrtc.close(st, conn_id, &device_id, &session_id);
            ("webrtc_close", device_id, session_id, r)
        }
        _ => return None,
    };
    let e = result.err()?;
    Some(error(&e, request, Some(&device_id), Some(&session_id)))
}

async fn on_message(
    st: &AppState,
    user: &AuthUser,
    msg: ClientToServer,
    conn: &mut Conn,
    can_see: &impl Fn(&str) -> bool,
) -> Option<ServerEvent> {
    let Conn {
        id: _,
        subs,
        driving,
        clouds,
    } = conn;
    match msg {
        ClientToServer::Subscribe { device_ids } => {
            if device_ids.is_empty() {
                *subs = Subs::All;
            } else {
                let set = match subs {
                    Subs::Some(set) => set,
                    Subs::All => return None,
                };
                set.extend(device_ids.into_iter().filter(|id| can_see(id)));
            }
            None
        }
        ClientToServer::Unsubscribe { device_ids } => {
            if let Subs::Some(set) = subs {
                for id in &device_ids {
                    set.remove(id);
                }
            } else {
                // 从「全部」退订部分设备：转为显式列表
                let all: HashSet<String> = st
                    .hub
                    .online_ids()
                    .into_iter()
                    .filter(|id| !device_ids.contains(id))
                    .collect();
                *subs = Subs::Some(all);
            }
            None
        }
        ClientToServer::Move {
            device_id,
            vx,
            vy,
            wz,
        } => {
            if !can_see(&device_id) {
                return Some(denied("move", &device_id));
            }
            match control::execute(
                st,
                Actor::User(user),
                &device_id,
                Command::Move { vx, vy, wz },
                false,
            )
            .await
            {
                Ok(_) => {
                    driving.insert(device_id);
                    None
                }
                Err(e) => Some(error(&e, "move", Some(&device_id), None)),
            }
        }
        ClientToServer::Stop { device_id } => {
            if !can_see(&device_id) {
                return Some(denied("stop", &device_id));
            }
            driving.remove(&device_id);
            control::execute(st, Actor::User(user), &device_id, Command::Stop, false)
                .await
                .err()
                .map(|e| error(&e, "stop", Some(&device_id), None))
        }
        ClientToServer::Pointcloud { device_id, enable } => {
            if !can_see(&device_id) {
                return Some(denied("pointcloud", &device_id));
            }
            if enable && user.video_only {
                let e = AppError::forbidden("该账号只能查看视频");
                return Some(error(&e, "pointcloud", Some(&device_id), None));
            }
            if enable {
                clouds.insert(device_id);
            } else {
                clouds.remove(&device_id);
            }
            None
        }
        ClientToServer::Ping { nonce } => Some(ServerEvent::Pong { nonce }),
        // 在 handle 里单独处理
        ClientToServer::Estop { .. }
        | ClientToServer::WebrtcOffer { .. }
        | ClientToServer::WebrtcIce { .. }
        | ClientToServer::WebrtcClose { .. } => None,
    }
}
