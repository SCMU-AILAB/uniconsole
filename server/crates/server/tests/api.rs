//! 端到端测试：真实 Postgres + 真实 HTTP / WebSocket，机器人用脚本模拟。
//! 需要 `DATABASE_URL`；每个测试由 sqlx 建立独立的临时数据库。

use std::{
    collections::VecDeque,
    net::SocketAddr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use futures::{SinkExt, StreamExt, stream::SplitSink};
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::net::TcpStream;
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};
use uniconsole_server::{app, auth, config::Config, state::AppState};
use uuid::Uuid;

const SECRET: &str = "integration-test-secret-integration-test";

type Ws = WebSocketStream<MaybeTlsStream<TcpStream>>;

struct Server {
    st: AppState,
    addr: SocketAddr,
    http: reqwest::Client,
}

struct User {
    id: Uuid,
    token: String,
}

fn config() -> Config {
    Config {
        bind_addr: "127.0.0.1:0".parse().unwrap(),
        database_url: String::new(),
        db_max_connections: 5,
        jwt_secret: SECRET.into(),
        jwt_ttl_secs: 3600,
        cors_origins: Vec::new(),
        trust_proxy: false,
        robot_timeout_ms: 5000,
        telemetry_hz: 10,
        telemetry_persist_ms: 1000,
        command_timeout_ms: 400,
        invite_url_base: "uniconsole://invite/".into(),
        invite_ttl_secs: 3600,
        api_token_ttl_days: 1,
        ice_servers: json!([]),
        turn_urls: Vec::new(),
        turn_secret: None,
        turn_ttl_secs: 600,
        agent_url: None,
        agent_token: None,
        mission_step_timeout_secs: 5,
        schedule_tz_offset_minutes: 480,
        smtp_url: None,
        mail_from: "UniConsole <test@example.com>".into(),
        registration_enabled: true,
        bootstrap_admin: None,
    }
}

impl Server {
    async fn start(db: PgPool) -> Self {
        Self::start_with(db, config()).await
    }

    async fn start_with(db: PgPool, cfg: Config) -> Self {
        // reqwest 用 rustls 且不自带加密实现，重复安装会返回错误，忽略即可
        let _ = rustls::crypto::ring::default_provider().install_default();
        let st = app::state_from(db, Arc::new(cfg)).await.unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let router = app::app(st.clone()).into_make_service_with_connect_info::<SocketAddr>();
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        Self {
            st,
            addr,
            http: reqwest::Client::new(),
        }
    }

    async fn user(&self, handle: &str, role: &str, devices: &[&str]) -> User {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO members (handle, name, role) VALUES ($1, $1, $2::member_role) RETURNING id",
        )
        .bind(handle)
        .bind(role)
        .fetch_one(&self.st.db)
        .await
        .unwrap();
        for d in devices {
            sqlx::query("INSERT INTO device_grants (member_id, device_id) VALUES ($1, $2)")
                .bind(id)
                .bind(d)
                .execute(&self.st.db)
                .await
                .unwrap();
        }
        let sid: Uuid = sqlx::query_scalar(
            "INSERT INTO sessions (member_id, expires_at) VALUES ($1, now() + interval '1 hour')
             RETURNING id",
        )
        .bind(id)
        .fetch_one(&self.st.db)
        .await
        .unwrap();
        let token = auth::issue_token(SECRET, 3600, id, sid).unwrap();
        User { id, token }
    }

    async fn device(&self, id: &str) {
        sqlx::query(
            "INSERT INTO devices (id, name, code, model, kind, token_hash)
             VALUES ($1, $1, $1, 'Test', 'dog', $2)",
        )
        .bind(id)
        .bind(auth::hash_device_token(id))
        .execute(&self.st.db)
        .await
        .unwrap();
    }

    async fn call(&self, u: &User, method: &str, path: &str, body: Value) -> (u16, Value) {
        let r = self
            .http
            .request(
                method.parse().unwrap(),
                format!("http://{}/api/v1{path}", self.addr),
            )
            .bearer_auth(&u.token)
            .json(&body)
            .send()
            .await
            .unwrap();
        let status = r.status().as_u16();
        let text = r.text().await.unwrap();
        (status, serde_json::from_str(&text).unwrap_or(Value::Null))
    }

    async fn command(&self, u: &User, device: &str, command: Value) -> (u16, Value) {
        let path = format!("/devices/{device}/commands");
        self.call(u, "POST", &path, json!({ "command": command }))
            .await
    }

    async fn client_ws(&self, u: &User) -> Ws {
        let url = format!("ws://{}/api/v1/ws?token={}", self.addr, u.token);
        connect_async(url).await.unwrap().0
    }
}

/// 模拟的机器人：记录收到的指令，默认全部回执成功
struct Robot {
    seen: Arc<Mutex<VecDeque<Value>>>,
    silent: Arc<AtomicBool>,
    closed: Arc<AtomicBool>,
    /// 收到的 welcome 要求保持急停
    held: Arc<AtomicBool>,
    sink: Arc<tokio::sync::Mutex<SplitSink<Ws, Message>>>,
}

impl Robot {
    async fn connect(s: &Server, id: &str, estop: bool) -> Self {
        let mut req = format!("ws://{}/api/v1/robot/ws", s.addr)
            .into_client_request()
            .unwrap();
        req.headers_mut().insert("x-device-id", id.parse().unwrap());
        req.headers_mut()
            .insert("authorization", format!("Bearer {id}").parse().unwrap());
        let (sink, mut stream) = connect_async(req).await.unwrap().0.split();
        let robot = Self {
            seen: Arc::default(),
            silent: Arc::default(),
            closed: Arc::default(),
            held: Arc::default(),
            sink: Arc::new(tokio::sync::Mutex::new(sink)),
        };
        robot
            .send(json!({ "type": "hello", "protocol": 1, "estop": estop,
                          "estop_source": estop.then_some("remote") }))
            .await;
        let held = robot.held.clone();
        let (seen, silent, closed, sink) = (
            robot.seen.clone(),
            robot.silent.clone(),
            robot.closed.clone(),
            robot.sink.clone(),
        );
        tokio::spawn(async move {
            while let Some(Ok(m)) = stream.next().await {
                let Message::Text(t) = m else { continue };
                let v: Value = serde_json::from_str(&t).unwrap();
                match v["type"].as_str().unwrap() {
                    "welcome" => held.store(v["estop"] == true, Ordering::SeqCst),
                    "ping" => {
                        let pong = json!({ "type": "pong", "nonce": v["nonce"] });
                        let _ = sink.lock().await.send(pong.to_string().into()).await;
                    }
                    "command" => {
                        seen.lock().unwrap().push_back(v["command"].clone());
                        if !silent.load(Ordering::SeqCst) {
                            let ack = json!({ "type": "ack", "cmd_id": v["cmd_id"], "ok": true });
                            let _ = sink.lock().await.send(ack.to_string().into()).await;
                        }
                    }
                    _ => {}
                }
            }
            closed.store(true, Ordering::SeqCst);
        });
        eventually("机器人上线", || {
            s.st.hub.online_ids().contains(&id.to_owned())
        })
        .await;
        robot
    }

    async fn send(&self, v: Value) {
        self.sink
            .lock()
            .await
            .send(v.to_string().into())
            .await
            .unwrap();
    }

    fn kinds(&self) -> Vec<String> {
        let seen = self.seen.lock().unwrap();
        seen.iter()
            .map(|c| c["kind"].as_str().unwrap().to_owned())
            .collect()
    }

    fn got(&self, kind: &str) -> bool {
        self.kinds().iter().any(|k| k == kind)
    }
}

async fn eventually(what: &str, f: impl Fn() -> bool) {
    for _ in 0..100 {
        if f() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    panic!("等待超时：{what}");
}

/// 读到指定类型的消息为止
async fn wait_event(ws: &mut Ws, kind: &str) -> Value {
    tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(Ok(m)) = ws.next().await {
            if let Message::Text(t) = m {
                let v: Value = serde_json::from_str(&t).unwrap();
                if v["type"] == kind {
                    return v;
                }
            }
        }
        panic!("连接已关闭，没有等到 {kind}");
    })
    .await
    .unwrap_or_else(|_| panic!("没有等到 {kind}"))
}

#[sqlx::test(migrations = "../../migrations")]
async fn global_estop_reports_who_confirmed(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    s.device("b").await;
    let admin = s.user("admin", "admin", &[]).await;
    let viewer = s.user("viewer", "viewer", &["a"]).await;
    let stranger = s.user("stranger", "viewer", &[]).await;
    let a = Robot::connect(&s, "a", false).await;
    let b = Robot::connect(&s, "b", false).await;
    b.silent.store(true, Ordering::SeqCst);

    // 没有任何设备权限的账号不能让全场停下
    let body = json!({ "active": true });
    let (code, _) = s
        .call(&stranger, "POST", "/safety/estop", body.clone())
        .await;
    assert_eq!(code, 403);
    assert!(!s.st.estop.is_global());

    let (code, r) = s.call(&viewer, "POST", "/safety/estop", body).await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["global_estop"], true);
    assert_eq!(r["confirmed"], json!(["a"]));
    assert_eq!(r["unconfirmed"], json!(["b"]));
    assert!(a.got("estop") && b.got("estop"));

    // 急停期间运动指令被拒绝，停止仍然可用
    let _ = s.call(&admin, "POST", "/devices/a/lease", json!({})).await;
    let (code, _) = s
        .command(&admin, "a", json!({ "kind": "set_mode", "mode": "stand" }))
        .await;
    assert_eq!(code, 423);
    let (code, _) = s.command(&viewer, "a", json!({ "kind": "stop" })).await;
    assert_eq!(code, 200);

    // 解除要求管理者
    let body = json!({ "active": false });
    let (code, _) = s.call(&viewer, "POST", "/safety/estop", body.clone()).await;
    assert_eq!(code, 403);
    let (code, r) = s.call(&admin, "POST", "/safety/estop", body).await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["global_estop"], false);
    assert!(a.got("release_estop"));
}

#[sqlx::test(migrations = "../../migrations")]
async fn estop_survives_restart_and_offline(db: PgPool) {
    let s = Server::start(db.clone()).await;
    s.device("a").await;
    let owner = s.user("owner", "admin", &[]).await;
    let (code, r) = s
        .call(
            &owner,
            "POST",
            "/devices/a/estop",
            json!({ "active": true }),
        )
        .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(
        (&r["estop"], &r["delivered"]),
        (&json!(true), &json!(false))
    );

    // 状态写库在后台进行
    for _ in 0..100 {
        let on: bool = sqlx::query_scalar("SELECT estop FROM devices WHERE id = 'a'")
            .fetch_one(&db)
            .await
            .unwrap();
        if on {
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    let s2 = Server::start(db).await;
    assert!(s2.st.estop.is_active("a"));
    let robot = Robot::connect(&s2, "a", false).await;
    eventually("上线时要求保持急停", || {
        robot.held.load(Ordering::SeqCst)
    })
    .await;
}

#[sqlx::test(migrations = "../../migrations")]
async fn robot_side_estop_is_adopted(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let _robot = Robot::connect(&s, "a", true).await;
    eventually("采纳机器人本地急停", || s.st.estop.is_active("a")).await;
    let admin = s.user("admin", "admin", &[]).await;
    let (_, v) = s.call(&admin, "GET", "/devices/a", Value::Null).await;
    assert_eq!(v["estop"], true);
    assert!(v["estop_by"].is_string());
}

#[sqlx::test(migrations = "../../migrations")]
async fn unconfirmed_estop_is_not_reported_as_stopped(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let u = s.user("u", "user", &["a"]).await;
    let robot = Robot::connect(&s, "a", false).await;
    robot.silent.store(true, Ordering::SeqCst);
    let (code, r) = s
        .call(&u, "POST", "/devices/a/estop", json!({ "active": true }))
        .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["estop"], true);
    assert_eq!(r["confirmed"], false);
}

#[sqlx::test(migrations = "../../migrations")]
async fn estop_over_websocket(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    s.device("b").await;
    let u = s.user("u", "viewer", &["a"]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let mut ws = s.client_ws(&u).await;
    ws.send(
        json!({ "type": "estop", "device_id": "b" })
            .to_string()
            .into(),
    )
    .await
    .unwrap();
    let e = wait_event(&mut ws, "error").await;
    assert_eq!(
        (&e["request"], &e["device_id"]),
        (&json!("estop"), &json!("b"))
    );
    assert!(!s.st.estop.is_active("b"));

    ws.send(
        json!({ "type": "estop", "device_id": "a" })
            .to_string()
            .into(),
    )
    .await
    .unwrap();
    let r = wait_event(&mut ws, "estop_result").await;
    assert_eq!(r["confirmed"], json!(["a"]));
    assert!(robot.got("estop"));
}

#[sqlx::test(migrations = "../../migrations")]
async fn lease_is_required_and_handover_stops(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let u1 = s.user("u1", "user", &["a"]).await;
    let u2 = s.user("u2", "user", &["a"]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let stand = json!({ "kind": "set_mode", "mode": "stand" });

    let (code, _) = s.command(&u1, "a", stand.clone()).await;
    assert_eq!(code, 403);
    let (code, _) = s.call(&u1, "POST", "/devices/a/lease", json!({})).await;
    assert_eq!(code, 200);
    let (code, r) = s.command(&u1, "a", stand.clone()).await;
    assert_eq!((code, &r["ok"]), (200, &json!(true)));
    let (code, _) = s.command(&u2, "a", stand).await;
    assert_eq!(code, 403);

    let before = robot.kinds().iter().filter(|k| *k == "stop").count();
    let target = json!({ "kind": "user", "id": u2.id });
    let (code, r) = s
        .call(&u1, "POST", "/devices/a/lease/transfer", target)
        .await;
    assert_eq!(code, 200, "{r}");
    assert!(robot.kinds().iter().filter(|k| *k == "stop").count() > before);
}

#[sqlx::test(migrations = "../../migrations")]
async fn revoking_access_takes_effect_at_once(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let admin = s.user("admin", "admin", &[]).await;
    let u = s.user("u", "user", &["a"]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let (code, _) = s.call(&u, "POST", "/devices/a/lease", json!({})).await;
    assert_eq!(code, 200);
    let mut ws = s.client_ws(&u).await;

    let path = format!("/members/{}/devices", u.id);
    let (code, r) = s
        .call(&admin, "PUT", &path, json!({ "device_ids": [] }))
        .await;
    assert_eq!(code, 200, "{r}");
    assert!(robot.got("stop"));
    assert!(!s.st.leases.can_drive("a", u.id));
    let close = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match ws.next().await {
                Some(Ok(Message::Close(f))) => return f.map(|f| u16::from(f.code)),
                Some(Ok(_)) => {}
                _ => return None,
            }
        }
    })
    .await
    .expect("实时连接应当被断开");
    assert_eq!(close, Some(4001));
}

#[sqlx::test(migrations = "../../migrations")]
async fn removing_a_device_or_member(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    s.device("b").await;
    let admin = s.user("admin", "admin", &[]).await;
    let u = s.user("u", "user", &["b"]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let (code, _) = s.call(&admin, "DELETE", "/devices/a", Value::Null).await;
    assert_eq!(code, 204);
    eventually("连接被断开", || robot.closed.load(Ordering::SeqCst)).await;

    let rb = Robot::connect(&s, "b", false).await;
    let _ = s.call(&u, "POST", "/devices/b/lease", json!({})).await;
    sqlx::query("INSERT INTO fleet_sessions (name, owner_id, device_ids) VALUES ('x', $1, '{b}')")
        .bind(u.id)
        .execute(&s.st.db)
        .await
        .unwrap();
    let path = format!("/members/{}", u.id);
    let (code, r) = s.call(&admin, "DELETE", &path, Value::Null).await;
    assert_eq!(code, 204, "{r}");
    assert!(rb.got("stop"));
    let (_, d) = s.call(&admin, "GET", "/devices/b", Value::Null).await;
    assert!(d["lease"].is_null());
}

#[sqlx::test(migrations = "../../migrations")]
async fn recordings_require_every_device(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    s.device("b").await;
    let admin = s.user("admin", "admin", &[]).await;
    let u = s.user("u", "user", &["a"]).await;
    let mut ids = Vec::new();
    for devices in [json!(["a"]), json!(["a", "b"])] {
        let (code, r) = s
            .call(
                &admin,
                "POST",
                "/recordings",
                json!({ "name": "r", "device_ids": devices,
                        "start": "2026-01-01T00:00:00Z", "end": "2026-01-01T00:10:00Z" }),
            )
            .await;
        assert_eq!(code, 201, "{r}");
        ids.push(r["id"].as_str().unwrap().to_owned());
    }
    let (_, list) = s.call(&u, "GET", "/recordings", Value::Null).await;
    assert_eq!(list.as_array().unwrap().len(), 1, "{list}");
    let (code, _) = s
        .call(&u, "GET", &format!("/recordings/{}", ids[0]), Value::Null)
        .await;
    assert_eq!(code, 200);
    for (method, tail) in [("GET", ""), ("GET", "/samples"), ("POST", "/export")] {
        let path = format!("/recordings/{}{tail}", ids[1]);
        let (code, _) = s.call(&u, method, &path, json!({})).await;
        assert!(matches!(code, 403 | 404), "{method} {tail} → {code}");
    }
}

#[sqlx::test(migrations = "../../migrations")]
async fn account_without_devices_learns_nothing(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    s.user("admin", "admin", &[]).await;
    let u = s.user("new", "viewer", &[]).await;
    let (_, members) = s.call(&u, "GET", "/members", Value::Null).await;
    assert_eq!(members.as_array().unwrap().len(), 1);
    for path in ["/devices", "/missions", "/fleet-sessions", "/schedule"] {
        let (code, v) = s.call(&u, "GET", path, Value::Null).await;
        assert_eq!((code, v.as_array().unwrap().len()), (200, 0), "{path}");
    }
}

/// 机器人不支持导航时任务要暂停，不能假装跑完
#[sqlx::test(migrations = "../../migrations")]
async fn mission_pauses_when_robot_cannot_navigate(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let admin = s.user("admin", "admin", &[]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let (code, m) = s
        .call(
            &admin,
            "POST",
            "/missions",
            json!({ "name": "巡检", "map_id": "", "state": "running",
                    "waypoints": [{ "name": "P1", "x": 1.0, "y": 0.0 }],
                    "assignee": { "device_id": "a" } }),
        )
        .await;
    if code != 201 {
        panic!("建任务失败 {code} {m}");
    }
    let id: Uuid = m["id"].as_str().unwrap().parse().unwrap();
    let _ = robot;
    for _ in 0..200 {
        let (_, v) = s
            .call(&admin, "GET", &format!("/missions/{id}"), Value::Null)
            .await;
        if v["state"] == "paused" {
            return;
        }
        assert_ne!(v["state"], "done");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("不支持导航的机器人应当让任务暂停");
}

/// 地图：校验输入，还有任务或围栏在用时不能删
#[sqlx::test(migrations = "../../migrations")]
async fn maps_are_validated_and_protected(db: PgPool) {
    let s = Server::start(db).await;
    let admin = s.user("admin", "admin", &[]).await;
    let viewer = s.user("viewer", "viewer", &[]).await;
    let map =
        json!({ "id": "hall", "name": "大厅", "width_m": 40, "height_m": 20, "origin": [-10, -5] });
    assert_eq!(s.call(&viewer, "POST", "/maps", map.clone()).await.0, 403);
    for (k, v) in [
        ("id", json!("a/b")),
        ("name", json!(" ")),
        ("origin", json!([1])),
        ("width_m", json!(0)),
    ] {
        let mut bad = map.clone();
        bad[k] = v;
        assert_eq!(s.call(&admin, "POST", "/maps", bad).await.0, 400, "{k}");
    }
    assert_eq!(s.call(&admin, "POST", "/maps", map.clone()).await.0, 201);
    assert_eq!(s.call(&admin, "POST", "/maps", map).await.0, 409);

    let task = json!({ "name": "巡检", "map_id": "hall" });
    let (code, m) = s.call(&admin, "POST", "/missions", task).await;
    assert_eq!(code, 201, "{m}");
    let (code, e) = s.call(&admin, "DELETE", "/maps/hall", Value::Null).await;
    assert_eq!(code, 409);
    assert!(e["error"]["message"].as_str().unwrap().contains("1 个任务"));
    let path = format!("/missions/{}", m["id"].as_str().unwrap());
    assert_eq!(s.call(&admin, "DELETE", &path, Value::Null).await.0, 204);
    assert_eq!(
        s.call(&admin, "DELETE", "/maps/hall", Value::Null).await.0,
        204
    );
}

/// 动作编排：错误的编排存不进去；执行时动作真的发到机器人，急停会打断
#[sqlx::test(migrations = "../../migrations")]
async fn choreography_is_checked_played_and_interrupted(db: PgPool) {
    let s = Server::start(db).await;
    s.device("a").await;
    let admin = s.user("admin", "admin", &[]).await;
    let robot = Robot::connect(&s, "a", false).await;
    let (code, f) = s
        .call(
            &admin,
            "POST",
            "/fleet-sessions?start=true",
            json!({ "title": "测试", "device_ids": ["a"] }),
        )
        .await;
    assert_eq!(code, 201, "{f}");
    let path = format!("/fleet-sessions/{}", f["id"].as_str().unwrap());
    let act = |start: u64, end: u64, kind: &str, action: &str| json!({ "device_id": "a", "start_ms": start, "end_ms": end, "kind": kind, "action": action });
    for bad in [
        json!([act(0, 500, "pose", "跳舞")]),
        json!([
            act(0, 500, "pose", "站立"),
            act(400, 900, "move", "前进 1 m")
        ]),
        json!([act(500, 500, "pose", "站立")]),
    ] {
        let (code, e) = s
            .call(&admin, "PATCH", &path, json!({ "timeline": bad }))
            .await;
        assert_eq!(code, 400, "{e}");
    }
    let good = json!([
        act(0, 200, "pose", "站立"),
        act(200, 20_000, "move", "前进 1 m")
    ]);
    let (code, f) = s
        .call(&admin, "PATCH", &path, json!({ "timeline": good }))
        .await;
    assert_eq!(code, 200, "{f}");
    assert_eq!(f["timeline_length_ms"], 20_000);

    let play = format!("{path}/play");
    let (code, f) = s.call(&admin, "POST", &play, json!({})).await;
    assert_eq!(code, 200, "{f}");
    assert!(f["playback_started_at"].is_string());
    assert_eq!(s.call(&admin, "POST", &play, json!({})).await.0, 409);
    eventually("收到站立和移动", || {
        robot.got("set_mode") && robot.got("move")
    })
    .await;

    let estop = json!({ "active": true });
    assert_eq!(
        s.call(&admin, "POST", "/devices/a/estop", estop).await.0,
        200
    );
    eventually("收到急停", || robot.got("estop")).await;
    for _ in 0..100 {
        let (_, f) = s.call(&admin, "GET", &path, Value::Null).await;
        if f["playback_started_at"].is_null() {
            assert_eq!(f["last_receipt"]["acks"][0]["ok"], false);
            let moves = robot.kinds().iter().filter(|k| *k == "move").count();
            tokio::time::sleep(Duration::from_millis(300)).await;
            let after = robot.kinds().iter().filter(|k| *k == "move").count();
            assert_eq!(moves, after, "急停后还在发移动指令");
            assert_eq!(s.call(&admin, "POST", &play, json!({})).await.0, 423);
            return;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    panic!("急停没有中止编排");
}

/// 只会收信的 SMTP 服务器：返回收到的「收件人 + 正文」
async fn smtp_server() -> (String, Arc<Mutex<Vec<(String, String)>>>) {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("smtp://{}", listener.local_addr().unwrap());
    let mails: Arc<Mutex<Vec<(String, String)>>> = Arc::default();
    let out = mails.clone();
    tokio::spawn(async move {
        while let Ok((sock, _)) = listener.accept().await {
            let mails = mails.clone();
            tokio::spawn(async move {
                let (r, mut w) = sock.into_split();
                let mut lines = BufReader::new(r).lines();
                w.write_all(b"220 test\r\n").await.unwrap();
                let (mut to, mut body, mut data) = (String::new(), String::new(), false);
                while let Ok(Some(l)) = lines.next_line().await {
                    if data && l != "." {
                        body.push_str(&l);
                        body.push('\n');
                        continue;
                    }
                    let reply = if data {
                        data = false;
                        mails
                            .lock()
                            .unwrap()
                            .push((std::mem::take(&mut to), std::mem::take(&mut body)));
                        "250 ok"
                    } else if l.starts_with("DATA") {
                        data = true;
                        "354 go"
                    } else if l.starts_with("RCPT TO:<bad@") {
                        "550 no such user"
                    } else {
                        if let Some(a) = l.strip_prefix("RCPT TO:") {
                            to = a.to_owned();
                        }
                        "250 ok"
                    };
                    let _ = w.write_all(format!("{reply}\r\n").as_bytes()).await;
                }
            });
        }
    });
    (url, out)
}

/// 邮件渠道：没配置发信时不能用；配置后测试消息和真实告警都要寄到，非管理员看不到地址
#[sqlx::test(migrations = "../../migrations")]
async fn email_channel_delivers(db: PgPool) {
    let plain = Server::start(db.clone()).await;
    plain.device("a").await;
    let admin = plain.user("admin", "admin", &[]).await;
    let viewer = plain.user("viewer", "viewer", &["a"]).await;
    let channel = |to: Value| json!([{ "name": "邮件", "min_severity": "warning", "kind": "email", "to": to }]);
    let good = channel(json!(["ops@example.com"]));
    let put = |s: &Server, v: Value| {
        let (http, url, token) = (
            s.http.clone(),
            format!("http://{}/api/v1/alert-channels", s.addr),
            admin.token.clone(),
        );
        async move {
            let r = http.put(url).bearer_auth(token).json(&v).send().await;
            r.unwrap().status().as_u16()
        }
    };
    assert_eq!(put(&plain, good.clone()).await, 400, "没有 SMTP_URL");

    let (smtp, mails) = smtp_server().await;
    let mut cfg = config();
    cfg.smtp_url = Some(smtp);
    let s = Server::start_with(db, cfg).await;
    assert_eq!(put(&s, good).await, 200);
    let (_, seen) = s.call(&viewer, "GET", "/alert-channels", Value::Null).await;
    assert!(!seen.to_string().contains("ops@example.com"), "{seen}");
    assert_eq!(seen[0]["to_count"], 1);

    let test = json!({ "name": "邮件" });
    let path = "/alert-channels/test";
    assert_eq!(s.call(&viewer, "POST", path, test.clone()).await.0, 403);
    assert_eq!(s.call(&admin, "POST", path, test.clone()).await.0, 204);
    assert_eq!(mails.lock().unwrap().len(), 1);
    assert!(mails.lock().unwrap()[0].0.contains("ops@example.com"));

    let alert: Uuid = sqlx::query_scalar(
        "INSERT INTO alerts (severity, title, device_id) VALUES ('critical', '电机过热', 'a')
         RETURNING id",
    )
    .fetch_one(&s.st.db)
    .await
    .unwrap();
    uniconsole_server::services::notify::alert_raised(&s.st, alert).await;
    assert_eq!(mails.lock().unwrap().len(), 2);
    let timeline = |v: Value| v["events"].to_string();
    let (_, v) = s
        .call(&admin, "GET", &format!("/alerts/{alert}"), Value::Null)
        .await;
    assert!(timeline(v).contains("已通过「邮件」通知"));

    // 有人收不到时要说清楚，不能算成功
    let mixed = channel(json!(["ops@example.com", "bad@example.com"]));
    assert_eq!(put(&s, mixed).await, 200);
    let (code, e) = s.call(&admin, "POST", path, test).await;
    assert_eq!(code, 502);
    assert!(
        e["error"]["message"]
            .as_str()
            .unwrap()
            .contains("2 人中有 1 人")
    );
}
