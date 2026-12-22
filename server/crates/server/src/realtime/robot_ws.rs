//! 机器人接入：`GET /api/v1/robot/ws`
//!
//! 认证头：`Authorization: Bearer <device_token>`、`X-Device-Id: <device_id>`。
//! 机器人主动外连（适配 NAT / 4G 场景），服务器经同一条连接下发指令。
//!
//! 每条连接三个任务：读（只改内存，不等数据库）、写（见 `hub::RobotOutbox`）、
//! 后台（写库与告警，按到达顺序处理）。数据库变慢时，回执、急停和心跳判断不受影响。

use std::time::{Duration, Instant};

use axum::{
    extract::{
        State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    http::{HeaderMap, header},
    response::Response,
};
use chrono::Utc;
use futures::{SinkExt, StreamExt};
use tokio::sync::{mpsc, watch};

use super::{Ack, TelemetrySample};
use crate::{
    auth::hash_device_token,
    error::{AppError, AppResult},
    models::DeviceStatus,
    protocol::{PROTOCOL_VERSION, RobotToServer, ServerEvent, ServerToRobot, Telemetry},
    services::{alerting, audit, estop::EstopService, events},
    state::AppState,
    util::constant_time_eq,
};

pub async fn robot_ws(
    State(st): State<AppState>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> AppResult<Response> {
    let device_id = headers
        .get("x-device-id")
        .and_then(|v| v.to_str().ok())
        .ok_or(AppError::Unauthorized)?
        .to_owned();
    let token = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .ok_or(AppError::Unauthorized)?;

    let stored: Option<(String,)> = sqlx::query_as("SELECT token_hash FROM devices WHERE id = $1")
        .bind(&device_id)
        .fetch_optional(&st.db)
        .await?;
    match stored {
        Some((hash,)) if constant_time_eq(hash.as_bytes(), hash_device_token(token).as_bytes()) => {
        }
        _ => {
            tracing::warn!(device = %device_id, "机器人认证失败");
            return Err(AppError::Unauthorized);
        }
    }

    Ok(ws.on_upgrade(move |socket| handle(st, device_id, socket)))
}

fn encode(msg: &ServerToRobot) -> Message {
    Message::Text(serde_json::to_string(msg).expect("serialize").into())
}

/// 需要写库的工作，由后台任务按顺序处理
enum Job {
    Online,
    Message(Box<RobotToServer>),
}

const JOB_QUEUE: usize = 256;
/// 单条下行消息写不出去的上限：超过说明链路已经堵死，断开让机器人重连
const SEND_TIMEOUT: Duration = Duration::from_secs(3);

type LatestTelemetry = Option<(Telemetry, Option<u32>)>;

async fn worker(
    st: AppState,
    device_id: String,
    mut jobs: mpsc::Receiver<Job>,
    mut telemetry: watch::Receiver<LatestTelemetry>,
) {
    loop {
        tokio::select! {
            biased;
            job = jobs.recv() => match job {
                None => break,
                Some(Job::Online) => set_online(&st, &device_id, true).await,
                Some(Job::Message(m)) => store_message(&st, &device_id, *m).await,
            },
            Ok(()) = telemetry.changed() => {
                // 只评估最新一帧：处理不过来时跳过中间帧
                let latest = telemetry.borrow_and_update().clone();
                if let Some((t, latency)) = latest {
                    st.alerts.evaluate(&st, &device_id, &t, latency).await;
                }
            }
        }
    }
}

async fn handle(st: AppState, device_id: String, socket: WebSocket) {
    let (mut sink, mut stream) = socket.split();
    let super::hub::Registered {
        conn_id,
        mut outbox,
        kick,
    } = st.hub.register_robot(&device_id);
    let policies = st.safety.policies();
    tracing::info!(device = %device_id, %conn_id, "机器人上线");

    let welcome = ServerToRobot::Welcome {
        protocol: PROTOCOL_VERSION,
        server_time: Utc::now(),
        estop: st.estop.is_active(&device_id),
        telemetry_hz: st.cfg.telemetry_hz,
        max_speed_mps: policies.speed_limit,
        max_yaw_rate: policies.max_yaw_rate,
        lost_link_action: policies.lost_link_action.clone(),
        heartbeat_timeout_ms: policies.heartbeat_timeout_ms,
    };
    let welcomed = tokio::time::timeout(SEND_TIMEOUT, sink.send(encode(&welcome))).await;
    if !matches!(welcomed, Ok(Ok(()))) {
        st.hub.unregister_robot(&device_id, conn_id);
        return;
    }

    let (jobs, jobs_rx) = mpsc::channel(JOB_QUEUE);
    let (telemetry_tx, telemetry_rx) = watch::channel(None);
    let worker = tokio::spawn(worker(st.clone(), device_id.clone(), jobs_rx, telemetry_rx));
    let _ = jobs.try_send(Job::Online);
    st.geofence.push_to_robot(&st, &device_id);

    // 写任务：下行指令 + 应用层 ping。机器人靠下行消息判断断联，ping 间隔取心跳超时的三分之一
    let ping_every = Duration::from_millis((policies.heartbeat_timeout_ms / 3).clamp(200, 1000));
    let mut writer = tokio::spawn(async move {
        let mut ping = tokio::time::interval(ping_every);
        ping.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            let msg = tokio::select! {
                biased;
                m = outbox.next() => match m { Some(m) => m, None => break }, // 被新连接替换
                _ = ping.tick() => ServerToRobot::Ping { nonce: Utc::now().timestamp_millis() as u64 },
            };
            let sent = tokio::time::timeout(SEND_TIMEOUT, sink.send(encode(&msg))).await;
            if !matches!(sent, Ok(Ok(()))) {
                break;
            }
        }
        let _ = tokio::time::timeout(Duration::from_secs(1), sink.close()).await;
    });

    let timeout = Duration::from_millis(policies.heartbeat_timeout_ms.max(st.cfg.robot_timeout_ms));
    let mut conn = Conn {
        id: conn_id,
        jobs,
        telemetry: telemetry_tx,
        last_persist: None,
    };

    loop {
        let frame = tokio::select! {
            f = tokio::time::timeout(timeout, stream.next()) => f,
            _ = &mut writer => break,
            _ = kick.notified() => {
                tracing::info!(device = %device_id, "连接被替换或令牌已失效，断开");
                break;
            }
        };
        let text = match frame {
            Err(_) => {
                tracing::warn!(device = %device_id, "机器人心跳超时");
                break;
            }
            Ok(None) | Ok(Some(Err(_))) | Ok(Some(Ok(Message::Close(_)))) => break,
            Ok(Some(Ok(Message::Text(t)))) => t,
            Ok(Some(Ok(Message::Binary(b)))) => {
                // 点云：[ts i64 LE][N × (f32 x, f32 y) LE]，机器人坐标系，+y 朝前、+x 朝右
                if b.len() >= 8 && (b.len() - 8) % 8 == 0 && b.len() <= 512 * 1024 {
                    st.hub.publish_pointcloud(&device_id, b);
                }
                continue;
            }
            Ok(Some(Ok(_))) => continue, // 协议层 ping / pong
        };
        let msg = match serde_json::from_str::<RobotToServer>(text.as_str()) {
            Ok(m) => m,
            Err(e) => {
                tracing::warn!(device = %device_id, error = %e, "无法解析机器人消息");
                continue;
            }
        };
        on_message(&st, &device_id, msg, &mut conn);
    }

    writer.abort();
    drop(conn); // 关闭队列，后台任务处理完剩余工作后退出
    if st.hub.unregister_robot(&device_id, conn_id) {
        st.webrtc.robot_gone(&st, &device_id);
        st.geofence.forget(&device_id);
        tracing::info!(device = %device_id, "机器人离线");
        let _ = tokio::time::timeout(Duration::from_secs(10), worker).await;
        // 收尾期间可能已经重连
        if !st.hub.is_online(&device_id) {
            set_online(&st, &device_id, false).await;
        }
    }
}

struct Conn {
    id: uuid::Uuid,
    jobs: mpsc::Sender<Job>,
    telemetry: watch::Sender<LatestTelemetry>,
    last_persist: Option<Instant>,
}

impl Conn {
    fn defer(&self, device_id: &str, msg: RobotToServer) {
        if self.jobs.try_send(Job::Message(Box::new(msg))).is_err() {
            tracing::error!(device = %device_id, "写库积压，丢弃一条机器人消息");
        }
    }
}

/// 处理一条机器人消息。这里只改内存和转发，不等待任何 IO
fn on_message(st: &AppState, device_id: &str, msg: RobotToServer, conn: &mut Conn) {
    match msg {
        RobotToServer::Telemetry(t) => {
            let latency = st.hub.live(device_id).latency_ms;
            st.hub.set_telemetry(device_id, t.clone());
            st.geofence.on_telemetry(st, device_id, &t);
            conn.telemetry.send_replace(Some((t.clone(), latency)));
            let every = Duration::from_millis(st.cfg.telemetry_persist_ms);
            if conn.last_persist.is_none_or(|at| at.elapsed() >= every) {
                conn.last_persist = Some(Instant::now());
                let _ = st.telemetry_tx.try_send(TelemetrySample {
                    device_id: device_id.to_owned(),
                    latency_ms: latency,
                    data: t.clone(),
                });
            }
            st.hub.publish(ServerEvent::Telemetry {
                device_id: device_id.to_owned(),
                latency_ms: latency,
                data: t,
            });
        }
        RobotToServer::Ack { cmd_id, ok, error } => {
            st.hub.resolve_ack(
                conn.id,
                cmd_id,
                Ack {
                    ok,
                    error: error.clone(),
                },
            );
            st.hub.publish(ServerEvent::CommandAck {
                device_id: device_id.to_owned(),
                cmd_id,
                ok,
                error,
            });
        }
        RobotToServer::Pong { nonce } => {
            let rtt = (Utc::now().timestamp_millis() as u64).saturating_sub(nonce);
            st.hub
                .set_latency(device_id, rtt.min(u32::MAX as u64) as u32);
        }
        msg @ (RobotToServer::WebrtcAnswer { .. }
        | RobotToServer::WebrtcIce { .. }
        | RobotToServer::WebrtcClose { .. }) => st.webrtc.from_robot(st, device_id, msg),
        RobotToServer::Event { ref code, .. } => {
            // 急停状态先在内存里生效，写库和告警放后台
            match code.as_str() {
                "estop" => EstopService::adopt(st, device_id, "设备", None),
                "estop_released" => EstopService::on_local_release(st, device_id),
                _ => {}
            }
            if code == "estop" || code == "fall" {
                st.missions
                    .interrupt_device(device_id, "设备触发急停或跌倒");
                st.fleet_player.interrupt_device(device_id);
            }
            conn.defer(device_id, msg);
        }
        RobotToServer::Hello {
            protocol,
            estop,
            ref estop_source,
            ..
        } => {
            if protocol != PROTOCOL_VERSION {
                tracing::warn!(device = %device_id, protocol, "机器人协议版本不一致");
            }
            EstopService::on_hello(st, device_id, estop, estop_source.as_deref());
            conn.defer(device_id, msg);
        }
        msg @ RobotToServer::State { .. } => conn.defer(device_id, msg),
    }
}

/// 后台任务：需要写库的消息
async fn store_message(st: &AppState, device_id: &str, msg: RobotToServer) {
    match msg {
        RobotToServer::Hello {
            model,
            firmware,
            sn,
            ip,
            capabilities,
            skills,
            sensors,
            ..
        } => {
            tracing::info!(device = %device_id, ?model, ?firmware, ?capabilities, "hello");
            let res = sqlx::query(
                "UPDATE devices SET firmware = COALESCE($2, firmware), sn = COALESCE($3, sn),
                 ip = COALESCE($4, ip),
                 meta = meta || jsonb_build_object('capabilities', $5::jsonb, 'skills', $6::jsonb)
                        || CASE WHEN $7::jsonb IS NULL THEN '{}'::jsonb
                                ELSE jsonb_build_object('sensors', $7::jsonb) END,
                 updated_at = now() WHERE id = $1",
            )
            .bind(device_id)
            .bind(firmware)
            .bind(sn)
            .bind(ip)
            .bind(serde_json::json!(capabilities))
            .bind(serde_json::json!(skills))
            .bind(sensors)
            .execute(&st.db)
            .await;
            if let Err(e) = res {
                tracing::warn!(error = %e, "更新设备信息失败");
            }
            st.hub
                .publish(ServerEvent::changed("devices", Some(device_id)));
        }
        RobotToServer::State {
            status,
            location,
            task,
        } => {
            // 有未处理告警时保持「告警」，机器人例行上报的状态不能把它盖掉
            let res = sqlx::query_scalar(
                "UPDATE devices d SET
                    status = CASE WHEN EXISTS (
                                 SELECT 1 FROM alerts a WHERE a.device_id = d.id
                                   AND a.state <> 'closed' AND a.severity <> 'info')
                             THEN 'alert'::device_status ELSE COALESCE($2, status) END,
                    location = COALESCE($3, location),
                    current_task = COALESCE($4, current_task), last_seen_at = now(), updated_at = now()
                 WHERE id = $1 RETURNING status",
            )
            .bind(device_id)
            .bind(status)
            .bind(&location)
            .bind(&task)
            .fetch_one(&st.db)
            .await;
            match res {
                Ok(status) => st.hub.publish(ServerEvent::DeviceStatus {
                    device_id: device_id.to_owned(),
                    status,
                    online: true,
                    location,
                    task,
                }),
                Err(e) => tracing::warn!(error = %e, "更新设备状态失败"),
            }
        }
        RobotToServer::Event {
            level,
            code,
            message,
        } => {
            if let Err(e) = st
                .alerts
                .raise_robot_event(st, device_id, &level, &code, &message)
                .await
            {
                tracing::error!(error = %e, "处理机器人事件失败");
            }
            let tone = match level.as_str() {
                "critical" | "error" => "critical",
                "warning" | "warn" => "warning",
                _ => "neutral",
            };
            events::record(st, device_id, message.clone(), tone).await;
            let log_level = match tone {
                "critical" => "error",
                "warning" => "warn",
                _ => "info",
            };
            let _ = sqlx::query(
                "INSERT INTO device_logs (device_id, level, message) VALUES ($1, $2, $3)",
            )
            .bind(device_id)
            .bind(log_level)
            .bind(format!("[{code}] {message}"))
            .execute(&st.db)
            .await;
            st.hub.publish(ServerEvent::RobotEvent {
                device_id: device_id.to_owned(),
                level,
                code,
                message,
            });
        }
        _ => {} // 其余消息在读循环里已处理
    }
}

async fn set_online(st: &AppState, device_id: &str, online: bool) {
    let sql = if online {
        alerting::ONLINE_STATUS_SQL
    } else {
        "UPDATE devices SET status = 'offline', last_seen_at = now() WHERE id = $1
         RETURNING status, location, current_task"
    };
    let row: Result<(DeviceStatus, Option<String>, Option<String>), _> =
        sqlx::query_as(sql).bind(device_id).fetch_one(&st.db).await;
    match row {
        Ok((status, location, task)) => st.hub.publish(ServerEvent::DeviceStatus {
            device_id: device_id.to_owned(),
            status,
            online,
            location,
            task,
        }),
        Err(e) => tracing::warn!(error = %e, "更新在线状态失败"),
    }
    events::record(
        st,
        device_id,
        if online {
            "设备上线"
        } else {
            "设备离线"
        },
        if online { "success" } else { "neutral" },
    )
    .await;
    // 断线后服务端已无法下发；停止由机器人端看门狗负责
    if !online {
        audit::record_system(
            st,
            audit::Kind::System,
            format!("{} 断开连接", audit::device_label(st, device_id).await),
            device_id,
            serde_json::json!({}),
        )
        .await;
    }
}
