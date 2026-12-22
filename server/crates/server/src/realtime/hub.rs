//! 进程内实时中枢：机器人连接表、最新遥测、指令回执、事件广播。
//!
//! 注意：这是单实例实现。多实例水平扩展时需要把「设备 → 所在实例」路由
//! 与事件广播迁移到 Redis / NATS / Postgres LISTEN-NOTIFY。

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use axum::body::Bytes;
use chrono::{DateTime, Utc};
use dashmap::DashMap;
use tokio::sync::{Notify, broadcast, mpsc, oneshot};
use uuid::Uuid;

use crate::{
    error::{AppError, AppResult},
    protocol::{Command, ServerEvent, ServerToRobot, Telemetry},
};

/// 每个机器人连接的出站队列长度；满了说明链路堵塞，新指令直接报错而不是无限堆积
const ROBOT_QUEUE: usize = 256;
const EVENT_BUS: usize = 8192;

/// 停止类指令的专用队列；不与普通下行共用，链路拥塞时也能插到最前
const HALT_QUEUE: usize = 64;

/// 普通下行。`epoch` 有值的消息会被之后的停止作废
struct Queued {
    epoch: Option<u64>,
    msg: ServerToRobot,
}

/// 一条机器人连接的下行通道：
/// 1. 停止类指令走独立队列，写任务总是先发它；
/// 2. 每次停止都让 `epoch` 加一，此前排队的运动指令（含解除急停）发出前会被丢弃，
///    所以停止插队之后不会再有旧的运动指令跟上；
/// 3. 摇杆 `move` 只保留最新一帧，链路变慢时不会堆积过期速度。
#[derive(Clone)]
struct RobotConn {
    conn_id: Uuid,
    halt: mpsc::Sender<ServerToRobot>,
    normal: mpsc::Sender<Queued>,
    latest_move: Arc<Mutex<Option<ServerToRobot>>>,
    wake: Arc<Notify>,
    epoch: Arc<AtomicU64>,
    kick: Arc<Notify>,
}

/// 写任务持有的接收端
pub struct RobotOutbox {
    halt: mpsc::Receiver<ServerToRobot>,
    normal: mpsc::Receiver<Queued>,
    latest_move: Arc<Mutex<Option<ServerToRobot>>>,
    wake: Arc<Notify>,
    epoch: Arc<AtomicU64>,
}

impl RobotOutbox {
    /// 下一条要发给机器人的消息；连接被替换时返回 None。
    /// 取消安全：可以放在 `select!` 里
    pub async fn next(&mut self) -> Option<ServerToRobot> {
        loop {
            tokio::select! {
                biased;
                m = self.halt.recv() => return m,
                q = self.normal.recv() => {
                    let q = q?;
                    if q.epoch.is_some_and(|e| e != self.epoch.load(Ordering::SeqCst)) {
                        continue; // 已被停止作废；等待回执的一方由 Hub::cancel_motion 通知
                    }
                    return Some(q.msg);
                }
                _ = self.wake.notified() => {
                    if let Some(m) = self.latest_move.lock().expect("move slot").take() {
                        return Some(m);
                    }
                }
            }
        }
    }
}

/// 登记机器人连接的结果
pub struct Registered {
    pub conn_id: Uuid,
    pub outbox: RobotOutbox,
    /// 被要求断开（令牌轮换、设备删除、连接被替换）
    pub kick: Arc<Notify>,
}

#[derive(Debug, Clone, Default)]
pub struct LiveInfo {
    pub telemetry: Option<Telemetry>,
    pub latency_ms: Option<u32>,
    pub connected_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone)]
pub struct Ack {
    pub ok: bool,
    pub error: Option<String>,
}

/// 等待回执的指令
struct Pending {
    conn_id: Uuid,
    /// 可被停止作废（运动指令、解除急停）
    cancelable: bool,
    tx: oneshot::Sender<Ack>,
}

/// 要求前端连接断开：令牌失效、权限变化。前端随后重连并按新权限建立会话
#[derive(Debug, Clone)]
pub struct Kick {
    pub member_id: Uuid,
    /// 只断开该登录会话的连接；None = 该成员的全部连接
    pub session_id: Option<Uuid>,
    /// 保留这个登录会话（改密码时保留当前设备）
    pub except: Option<Uuid>,
}

pub struct Hub {
    robots: DashMap<String, RobotConn>,
    live: DashMap<String, LiveInfo>,
    pending: DashMap<Uuid, Pending>,
    /// 成员 id → 在线前端连接数
    users: DashMap<Uuid, usize>,
    events: broadcast::Sender<Arc<ServerEvent>>,
    /// 点云二进制帧：(设备 id, 机器人原始帧)
    pointcloud: broadcast::Sender<Arc<(String, Bytes)>>,
    kicks: broadcast::Sender<Kick>,
}

impl Default for Hub {
    fn default() -> Self {
        Self::new()
    }
}

impl Hub {
    pub fn new() -> Self {
        let (events, _) = broadcast::channel(EVENT_BUS);
        let (pointcloud, _) = broadcast::channel(256);
        let (kicks, _) = broadcast::channel(256);
        Self {
            robots: DashMap::new(),
            live: DashMap::new(),
            pending: DashMap::new(),
            users: DashMap::new(),
            events,
            pointcloud,
            kicks,
        }
    }

    // ───────── 事件总线 ─────────

    pub fn subscribe(&self) -> broadcast::Receiver<Arc<ServerEvent>> {
        self.events.subscribe()
    }

    pub fn publish(&self, ev: ServerEvent) {
        // 没有订阅者时 send 返回 Err，可忽略
        let _ = self.events.send(Arc::new(ev));
    }

    pub fn subscribe_pointcloud(&self) -> broadcast::Receiver<Arc<(String, Bytes)>> {
        self.pointcloud.subscribe()
    }

    pub fn publish_pointcloud(&self, device_id: &str, frame: Bytes) {
        let _ = self
            .pointcloud
            .send(Arc::new((device_id.to_owned(), frame)));
    }

    // ───────── 机器人连接 ─────────

    /// 注册连接；同一设备重复连接时旧连接被替换并断开
    pub fn register_robot(&self, device_id: &str) -> Registered {
        let (halt, halt_rx) = mpsc::channel(HALT_QUEUE);
        let (normal, normal_rx) = mpsc::channel(ROBOT_QUEUE);
        let conn = RobotConn {
            conn_id: Uuid::new_v4(),
            halt,
            normal,
            latest_move: Arc::default(),
            wake: Arc::default(),
            epoch: Arc::default(),
            kick: Arc::default(),
        };
        let out = Registered {
            conn_id: conn.conn_id,
            outbox: RobotOutbox {
                halt: halt_rx,
                normal: normal_rx,
                latest_move: conn.latest_move.clone(),
                wake: conn.wake.clone(),
                epoch: conn.epoch.clone(),
            },
            kick: conn.kick.clone(),
        };
        if let Some(old) = self.robots.insert(device_id.to_owned(), conn) {
            old.kick.notify_one();
            self.fail_pending(old.conn_id);
        }
        self.live
            .entry(device_id.to_owned())
            .or_default()
            .connected_at = Some(Utc::now());
        out
    }

    /// 只有当前连接仍是 `conn_id` 时才移除，避免误删重连后的新连接。
    /// 等待这条连接回执的指令立即以「设备不在线」结束，不用等到超时
    pub fn unregister_robot(&self, device_id: &str, conn_id: Uuid) -> bool {
        let removed = self
            .robots
            .remove_if(device_id, |_, c| c.conn_id == conn_id)
            .is_some();
        if removed && let Some(mut l) = self.live.get_mut(device_id) {
            l.latency_ms = None;
            l.connected_at = None;
        }
        self.fail_pending(conn_id);
        removed
    }

    /// 断开机器人连接（令牌轮换、设备删除）；由连接任务完成离线收尾
    pub fn kick_robot(&self, device_id: &str) {
        if let Some(c) = self.robots.get(device_id) {
            c.kick.notify_one();
        }
    }

    /// 设备已删除：清掉最后的遥测
    pub fn forget_device(&self, device_id: &str) {
        self.live.remove(device_id);
    }

    fn fail_pending(&self, conn_id: Uuid) {
        // 丢弃发送端，等待方收到 RecvError
        self.pending.retain(|_, p| p.conn_id != conn_id);
    }

    pub fn is_online(&self, device_id: &str) -> bool {
        self.robots.contains_key(device_id)
    }

    pub fn online_ids(&self) -> Vec<String> {
        self.robots.iter().map(|e| e.key().clone()).collect()
    }

    pub fn live(&self, device_id: &str) -> LiveInfo {
        self.live
            .get(device_id)
            .map(|l| l.clone())
            .unwrap_or_default()
    }

    pub fn set_telemetry(&self, device_id: &str, t: Telemetry) {
        self.live.entry(device_id.to_owned()).or_default().telemetry = Some(t);
    }

    pub fn set_latency(&self, device_id: &str, ms: u32) {
        self.live
            .entry(device_id.to_owned())
            .or_default()
            .latency_ms = Some(ms);
    }

    // ───────── 前端在线状态 ─────────

    pub fn user_connected(&self, member_id: Uuid) {
        *self.users.entry(member_id).or_default() += 1;
    }

    /// 返回 true 表示该成员的最后一个连接已断开
    pub fn user_disconnected(&self, member_id: Uuid) -> bool {
        let mut gone = false;
        if let Some(mut n) = self.users.get_mut(&member_id) {
            *n = n.saturating_sub(1);
            gone = *n == 0;
        }
        if gone {
            self.users.remove_if(&member_id, |_, n| *n == 0);
        }
        gone
    }

    pub fn is_user_online(&self, member_id: Uuid) -> bool {
        self.users.get(&member_id).is_some_and(|n| *n > 0)
    }

    // ───────── 断开前端连接 ─────────

    pub fn subscribe_kicks(&self) -> broadcast::Receiver<Kick> {
        self.kicks.subscribe()
    }

    pub fn kick_user(&self, kick: Kick) {
        let _ = self.kicks.send(kick);
    }

    // ───────── 指令下发 ─────────

    fn conn(&self, device_id: &str) -> AppResult<RobotConn> {
        self.robots
            .get(device_id)
            .map(|c| c.clone())
            .ok_or_else(|| AppError::RobotOffline(device_id.to_owned()))
    }

    fn enqueue<T>(tx: &mpsc::Sender<T>, msg: T, device_id: &str) -> AppResult<()> {
        tx.try_send(msg).map_err(|e| match e {
            mpsc::error::TrySendError::Full(_) => {
                AppError::Internal(anyhow::anyhow!("设备 {device_id} 下行队列已满"))
            }
            mpsc::error::TrySendError::Closed(_) => AppError::RobotOffline(device_id.to_owned()),
        })
    }

    /// 下发非指令消息（策略、围栏、信令）
    pub fn send_raw(&self, device_id: &str, msg: ServerToRobot) -> AppResult<()> {
        let conn = self.conn(device_id)?;
        Self::enqueue(&conn.normal, Queued { epoch: None, msg }, device_id)
    }

    /// 下发指令。`wait = Some(t)` 时等待机器人回执，否则立即返回。
    pub async fn dispatch(
        &self,
        device_id: &str,
        command: Command,
        wait: Option<Duration>,
    ) -> AppResult<(Uuid, Option<Ack>)> {
        let conn = self.conn(device_id)?;
        let cmd_id = Uuid::new_v4();
        let halt = command.is_halt();
        let is_move = matches!(command, Command::Move { .. });
        let cancelable = command.is_motion() || matches!(command, Command::ReleaseEstop);
        // 先取 epoch 再入队：入队前发生的停止也会作废它
        let epoch = conn.epoch.load(Ordering::SeqCst);
        let msg = ServerToRobot::Command { cmd_id, command };

        let rx = wait.map(|_| {
            let (tx, rx) = oneshot::channel();
            self.pending.insert(
                cmd_id,
                Pending {
                    conn_id: conn.conn_id,
                    cancelable,
                    tx,
                },
            );
            rx
        });

        let sent = if halt {
            conn.epoch.fetch_add(1, Ordering::SeqCst);
            *conn.latest_move.lock().expect("move slot") = None;
            self.cancel_motion(conn.conn_id);
            Self::enqueue(&conn.halt, msg, device_id)
        } else if is_move {
            let mut slot = conn.latest_move.lock().expect("move slot");
            // 取锁期间可能刚好来了停止：过期的 move 直接丢弃
            if conn.epoch.load(Ordering::SeqCst) == epoch {
                *slot = Some(msg);
                conn.wake.notify_one();
            }
            Ok(())
        } else {
            let epoch = cancelable.then_some(epoch);
            Self::enqueue(&conn.normal, Queued { epoch, msg }, device_id)
        };
        if let Err(e) = sent {
            self.pending.remove(&cmd_id);
            return Err(e);
        }

        let (Some(rx), Some(timeout)) = (rx, wait) else {
            return Ok((cmd_id, None));
        };
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(ack)) => Ok((cmd_id, Some(ack))),
            Ok(Err(_)) => Err(AppError::RobotOffline(device_id.to_owned())),
            Err(_) => {
                self.pending.remove(&cmd_id);
                Err(AppError::Timeout)
            }
        }
    }

    /// 停止到来：正在等待回执的运动指令立即结束。
    /// 已经发到机器人的那些也一样——机器人端收到停止后同样会中断它们
    fn cancel_motion(&self, conn_id: Uuid) {
        let ids: Vec<Uuid> = self
            .pending
            .iter()
            .filter(|p| p.conn_id == conn_id && p.cancelable)
            .map(|p| *p.key())
            .collect();
        for id in ids {
            if let Some((_, p)) = self.pending.remove(&id) {
                let _ = p.tx.send(Ack {
                    ok: false,
                    error: Some("已被停止指令取消".into()),
                });
            }
        }
    }

    /// 机器人回执到达；只接受下发时那条连接的回执
    pub fn resolve_ack(&self, conn_id: Uuid, cmd_id: Uuid, ack: Ack) {
        if let Some((_, p)) = self.pending.remove_if(&cmd_id, |_, p| p.conn_id == conn_id) {
            let _ = p.tx.send(ack);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MOVE: Command = Command::Move {
        vx: 0.5,
        vy: 0.0,
        wz: 0.0,
    };

    fn hello() -> Command {
        Command::Action {
            name: "hello".into(),
            params: serde_json::Value::Null,
        }
    }

    fn command(msg: Option<ServerToRobot>) -> Command {
        match msg {
            Some(ServerToRobot::Command { command, .. }) => command,
            other => panic!("unexpected {other:?}"),
        }
    }

    async fn is_empty(out: &mut RobotOutbox) -> bool {
        tokio::time::timeout(Duration::from_millis(20), out.next())
            .await
            .is_err()
    }

    #[tokio::test]
    async fn dispatch_and_ack() {
        let hub = Arc::new(Hub::new());
        let mut reg = hub.register_robot("robot-01");

        let h = hub.clone();
        let robot = tokio::spawn(async move {
            if let Some(ServerToRobot::Command { cmd_id, .. }) = reg.outbox.next().await {
                let ok = |ok| Ack { ok, error: None };
                h.resolve_ack(Uuid::new_v4(), cmd_id, ok(false)); // 别的连接冒充：忽略
                h.resolve_ack(reg.conn_id, cmd_id, ok(true));
            }
        });

        let (_, ack) = hub
            .dispatch("robot-01", Command::Stop, Some(Duration::from_millis(500)))
            .await
            .unwrap();
        assert!(ack.unwrap().ok);
        robot.await.unwrap();
    }

    #[tokio::test]
    async fn offline_and_timeout() {
        let hub = Hub::new();
        assert!(matches!(
            hub.dispatch("nope", Command::Stop, None).await,
            Err(AppError::RobotOffline(_))
        ));

        let _reg = hub.register_robot("robot-02");
        assert!(matches!(
            hub.dispatch("robot-02", Command::Stop, Some(Duration::from_millis(20)))
                .await,
            Err(AppError::Timeout)
        ));
    }

    #[test]
    fn reconnect_keeps_new_connection() {
        let hub = Hub::new();
        let old = hub.register_robot("robot-01");
        let _new = hub.register_robot("robot-01");
        assert!(!hub.unregister_robot("robot-01", old.conn_id));
        assert!(hub.is_online("robot-01"));
    }

    /// 停止插队，且排在它前面的运动指令和解除急停都不会再发出
    #[tokio::test]
    async fn halt_jumps_queue_and_voids_earlier_motion() {
        let hub = Hub::new();
        let mut out = hub.register_robot("r").outbox;
        for _ in 0..20 {
            hub.dispatch("r", hello(), None).await.unwrap();
        }
        hub.dispatch("r", Command::ReleaseEstop, None)
            .await
            .unwrap();
        hub.dispatch("r", MOVE, None).await.unwrap();
        hub.dispatch("r", Command::Estop { drill: false }, None)
            .await
            .unwrap();
        assert_eq!(command(out.next().await), Command::Estop { drill: false });
        assert!(is_empty(&mut out).await);
        // 停止之后的新指令照常
        hub.dispatch("r", hello(), None).await.unwrap();
        assert_eq!(command(out.next().await), hello());
    }

    #[tokio::test]
    async fn only_latest_move_is_kept() {
        let hub = Hub::new();
        let mut out = hub.register_robot("r").outbox;
        for i in 0..1000 {
            let cmd = Command::Move {
                vx: i as f32,
                vy: 0.0,
                wz: 0.0,
            };
            hub.dispatch("r", cmd, None).await.unwrap();
        }
        assert!(matches!(command(out.next().await), Command::Move { vx, .. } if vx == 999.0));
        assert!(is_empty(&mut out).await);
    }

    #[tokio::test]
    async fn waiting_commands_end_on_halt_and_disconnect() {
        let hub = Arc::new(Hub::new());
        let reg = hub.register_robot("r");
        let wait = Some(Duration::from_secs(30));
        let h = hub.clone();
        let nav = tokio::spawn(async move { h.dispatch("r", hello(), wait).await });
        tokio::task::yield_now().await;
        hub.dispatch("r", Command::Stop, None).await.unwrap();
        let (_, ack) = nav.await.unwrap().unwrap();
        assert!(!ack.unwrap().ok);

        let h = hub.clone();
        let nav = tokio::spawn(async move { h.dispatch("r", hello(), wait).await });
        tokio::task::yield_now().await;
        hub.unregister_robot("r", reg.conn_id);
        assert!(matches!(nav.await.unwrap(), Err(AppError::RobotOffline(_))));
    }
}
