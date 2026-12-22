//! 电子围栏（Safety.dc.html「安全区域」）在服务端的执行。
//!
//! 依据机器人遥测里的 `pose` + `map_id`（与 `/zones` 同一地图坐标系，米）判断设备在哪些区域里：
//! - `ban` 禁入区 / `wall` 虚拟墙：进入时立即停止，写设备事件并生成 warning 告警（`metric: geofence`）；
//! - `whitelist` 允许区：该地图上有适用的允许区、而设备不在任何一个里面时，同样停止并告警；
//! - `slow` 限速区：在区内时运动指令的速度上限取 `rule` 里的数字（如「限速 0.3 m/s」，缺省 0.3）。
//!
//! 进入违规时停车并告警一次，之后：
//! - 摇杆必须先回中（或松开 0.3 秒）才能继续，避免一直推着杆又开进去；
//! - 只能低速遥控开出来，导航、技能等自动动作被拒绝。
//!
//! `scope`：含「全部」或为空时适用所有设备，否则文本里出现设备的 id / 名称 / 编号才适用。
//!
//! `schedule`：「全天 / 始终」或空为一直生效；「22:00–06:00」这类时段（可跨零点）按排期时区解释；无法识别时一直生效。
//!
//! 遥测里没有 `map_id` 的设备（目前的 Go2）无法判断位置，围栏对它**不生效**，
//! `GET /safety` 的 `zones_unsupported` 会列出这些设备。
//!
//! 围栏同时下发给机器人（`zones` 消息），供机器人端以后在本地执行。

use std::{
    sync::RwLock,
    time::{Duration, Instant},
};

use chrono::{FixedOffset, NaiveTime, Utc};
use dashmap::DashMap;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::{
    error::{AppError, AppResult},
    models::{Zone, ZoneType},
    protocol::{Command, ServerToRobot, Telemetry},
    services::{
        control::{self, Actor},
        events,
    },
    state::AppState,
};

#[derive(Debug, Clone)]
pub struct ZoneRule {
    pub id: Uuid,
    pub map_id: String,
    pub name: String,
    pub kind: ZoneType,
    pub polygon: Vec<(f64, f64)>,
    /// 限速区的速度上限
    pub speed: Option<f32>,
    pub scope: String,
    /// 生效时段（本地时间）；None = 一直生效
    pub window: Option<(NaiveTime, NaiveTime)>,
}

/// 射线法判断点是否在多边形内
pub fn contains(poly: &[(f64, f64)], x: f64, y: f64) -> bool {
    if poly.len() < 3 {
        return false;
    }
    let mut inside = false;
    let mut j = poly.len() - 1;
    for i in 0..poly.len() {
        let (xi, yi) = poly[i];
        let (xj, yj) = poly[j];
        if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi {
            inside = !inside;
        }
        j = i;
    }
    inside
}

fn first_number(s: &str) -> Option<f32> {
    let mut buf = String::new();
    for c in s.chars() {
        if c.is_ascii_digit() || (c == '.' && !buf.is_empty() && !buf.contains('.')) {
            buf.push(c);
        } else if !buf.is_empty() {
            break;
        }
    }
    buf.trim_end_matches('.').parse().ok()
}

fn hhmm(s: &str) -> Option<NaiveTime> {
    let s = s.trim().replace('：', ":");
    let (h, m) = s.split_once(':')?;
    NaiveTime::from_hms_opt(h.trim().parse().ok()?, m.trim().parse().ok()?, 0)
}

/// 「22:00–06:00」「08:00-18:00」「9:00 至 17:30」→ 时段；其他 → None（一直生效）
pub fn parse_window(s: &str) -> Option<(NaiveTime, NaiveTime)> {
    for sep in ['–', '—', '-', '~', '～', '至', '到'] {
        if let Some((a, b)) = s.split_once(sep)
            && let (Some(a), Some(b)) = (hhmm(a), hhmm(b))
        {
            return Some((a, b));
        }
    }
    None
}

fn in_window(w: Option<(NaiveTime, NaiveTime)>, now: NaiveTime) -> bool {
    match w {
        None => true,
        Some((a, b)) if a <= b => now >= a && now < b,
        Some((a, b)) => now >= a || now < b, // 跨零点
    }
}

fn scope_applies(scope: &str, ids: &[&str]) -> bool {
    let scope = scope.trim().to_lowercase();
    scope.is_empty()
        || scope.contains("全部")
        || scope == "all"
        || ids
            .iter()
            .any(|i| !i.is_empty() && scope.contains(&i.to_lowercase()))
}

impl ZoneRule {
    pub fn from_zone(z: &Zone) -> Option<Self> {
        let polygon: Vec<(f64, f64)> = z
            .polygon
            .as_array()?
            .iter()
            .filter_map(|p| Some((p[0].as_f64()?, p[1].as_f64()?)))
            .collect();
        (polygon.len() >= 3).then(|| ZoneRule {
            id: z.id,
            map_id: z.map_id.clone(),
            name: z.name.clone(),
            kind: z.zone_type,
            polygon,
            speed: (z.zone_type == ZoneType::Slow).then(|| first_number(&z.rule).unwrap_or(0.3)),
            scope: z.scope.clone(),
            window: parse_window(&z.schedule),
        })
    }

    /// 下发给机器人的形状
    fn to_robot(&self) -> Value {
        json!({
            "id": self.id, "map_id": self.map_id, "name": self.name, "zone_type": self.kind,
            "polygon": self.polygon.iter().map(|(x, y)| [x, y]).collect::<Vec<_>>(),
            "speed_limit_mps": self.speed,
        })
    }
}

/// 一台设备在某一时刻的围栏判定
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Verdict {
    /// 违规：(区域 id, 说明)
    pub violation: Option<(Uuid, String)>,
    pub speed_cap: Option<f32>,
}

pub fn judge(
    zones: &[ZoneRule],
    ids: &[&str],
    map_id: &str,
    x: f64,
    y: f64,
    now: NaiveTime,
) -> Verdict {
    let applicable: Vec<&ZoneRule> = zones
        .iter()
        .filter(|z| z.map_id == map_id && in_window(z.window, now) && scope_applies(&z.scope, ids))
        .collect();
    let mut v = Verdict::default();
    for z in &applicable {
        let inside = contains(&z.polygon, x, y);
        match z.kind {
            ZoneType::Ban | ZoneType::Wall if inside && v.violation.is_none() => {
                let what = if z.kind == ZoneType::Ban {
                    "禁入区"
                } else {
                    "虚拟墙"
                };
                v.violation = Some((z.id, format!("进入{what}「{}」", z.name)));
            }
            ZoneType::Slow if inside => {
                let s = z.speed.unwrap_or(0.3);
                v.speed_cap = Some(v.speed_cap.map_or(s, |c: f32| c.min(s)));
            }
            _ => {}
        }
    }
    let whitelists: Vec<&&ZoneRule> = applicable
        .iter()
        .filter(|z| z.kind == ZoneType::Whitelist)
        .collect();
    if v.violation.is_none()
        && !whitelists.is_empty()
        && !whitelists.iter().any(|z| contains(&z.polygon, x, y))
    {
        let first = whitelists[0];
        v.violation = Some((first.id, format!("离开允许区「{}」", first.name)));
    }
    v
}

/// 违规期间遥控开出的速度上限（m/s）
const EXIT_SPEED: f32 = 0.3;
/// 与机器人端看门狗一致：这么久没有 move 视为已松开摇杆
const NEUTRAL_GAP: Duration = Duration::from_millis(300);

#[derive(Default)]
pub struct Geofence {
    zones: RwLock<Vec<ZoneRule>>,
    /// 设备 → 上一次的判定
    state: DashMap<String, Verdict>,
    /// 刚进入违规、等摇杆回中的设备 → 最近一次非零 move
    hold: DashMap<String, Instant>,
    /// 设备 → (名称, 编号)，用于匹配 scope
    labels: DashMap<String, (String, String)>,
}

impl Geofence {
    pub async fn load(db: &PgPool) -> anyhow::Result<Self> {
        let g = Self::default();
        g.reload(db).await?;
        Ok(g)
    }

    pub async fn reload(&self, db: &PgPool) -> anyhow::Result<()> {
        let zones: Vec<Zone> = sqlx::query_as("SELECT * FROM zones WHERE enabled")
            .fetch_all(db)
            .await?;
        *self.zones.write().expect("zones lock") =
            zones.iter().filter_map(ZoneRule::from_zone).collect();
        self.reload_labels(db).await
    }

    /// 设备新增、改名后调用
    pub async fn reload_labels(&self, db: &PgPool) -> anyhow::Result<()> {
        let rows: Vec<(String, String, String)> =
            sqlx::query_as("SELECT id, name, code FROM devices")
                .fetch_all(db)
                .await?;
        self.labels.retain(|id, _| rows.iter().any(|r| r.0 == *id));
        for (id, name, code) in rows {
            self.labels.insert(id, (name, code));
        }
        Ok(())
    }

    /// 围栏变化后：重新加载并下发给所有在线机器人
    pub async fn changed(&self, st: &AppState) {
        if let Err(e) = self.reload(&st.db).await {
            tracing::error!(error = %e, "重新加载围栏失败");
            return;
        }
        for id in st.hub.online_ids() {
            self.push_to_robot(st, &id);
        }
    }

    pub fn push_to_robot(&self, st: &AppState, device_id: &str) {
        let zones: Vec<Value> = self
            .zones
            .read()
            .expect("zones lock")
            .iter()
            .map(ZoneRule::to_robot)
            .collect();
        let _ = st.hub.send_raw(device_id, ServerToRobot::Zones { zones });
    }

    /// 当前的速度上限：限速区，或违规期间的开出速度
    pub fn speed_cap(&self, device_id: &str) -> Option<f32> {
        let v = self.state.get(device_id)?;
        if v.violation.is_some() {
            return Some(v.speed_cap.map_or(EXIT_SPEED, |c| c.min(EXIT_SPEED)));
        }
        v.speed_cap
    }

    /// 违规期间哪些运动指令可以执行
    pub fn check_motion(&self, device_id: &str, cmd: &Command) -> AppResult<()> {
        let violation = self
            .state
            .get(device_id)
            .and_then(|v| v.violation.as_ref().map(|(_, text)| text.clone()));
        let Some(text) = violation else {
            return Ok(());
        };
        match cmd {
            Command::Move { vx, vy, wz } => {
                let neutral = *vx == 0.0 && *vy == 0.0 && *wz == 0.0;
                if let Some(mut last) = self.hold.get_mut(device_id) {
                    if !neutral && last.elapsed() < NEUTRAL_GAP {
                        *last = Instant::now();
                        return Err(AppError::conflict(format!(
                            "{text}：请先松开摇杆，再低速开出"
                        )));
                    }
                    drop(last);
                    self.hold.remove(device_id);
                }
                Ok(())
            }
            Command::Action { .. } => Err(AppError::conflict(format!(
                "{text}：只能低速遥控开出，不能执行自动动作"
            ))),
            _ => Ok(()),
        }
    }

    /// 是否存在启用的围栏
    pub fn has_zones(&self) -> bool {
        !self.zones.read().expect("zones lock").is_empty()
    }

    pub fn forget(&self, device_id: &str) {
        self.state.remove(device_id);
        self.hold.remove(device_id);
    }

    /// 每帧遥测调用。只读内存、不等待，不会拖住机器人的读循环
    pub fn on_telemetry(&self, st: &AppState, device_id: &str, t: &Telemetry) {
        let (Some(pose), Some(map_id)) = (&t.pose, &t.map_id) else {
            // 定位丢失时保留上一次的判定：限速和违规状态不能因为丢定位而解除
            return;
        };
        if !self.has_zones() && !self.state.contains_key(device_id) {
            return;
        }
        let (name, code) = self
            .labels
            .get(device_id)
            .map(|l| l.clone())
            .unwrap_or_default();
        let now = Utc::now()
            .with_timezone(
                &FixedOffset::east_opt(st.cfg.schedule_tz_offset_minutes * 60)
                    .unwrap_or_else(|| FixedOffset::east_opt(0).expect("utc")),
            )
            .time();
        let verdict = {
            let zones = self.zones.read().expect("zones lock");
            judge(
                &zones,
                &[device_id, &name, &code],
                map_id,
                f64::from(pose.x),
                f64::from(pose.y),
                now,
            )
        };
        let entered = verdict.violation.is_some();
        let before = self.state.insert(device_id.to_owned(), verdict.clone());
        let was = before.as_ref().and_then(|v| v.violation.clone());
        let cap_before = before.as_ref().and_then(|v| v.speed_cap);
        let changed = was.as_ref().map(|v| v.0) != verdict.violation.as_ref().map(|v| v.0);
        if changed || cap_before != verdict.speed_cap {
            // 导航、技能由机器人自己控制速度：上限变化要同步过去
            control::push_policy(st, device_id);
        }
        if !changed {
            return;
        }
        if entered {
            self.hold.insert(device_id.to_owned(), Instant::now());
        }
        // 违规处理要发指令、写库：放到独立任务，不阻塞机器人读循环
        let (st, device) = (st.clone(), device_id.to_owned());
        tokio::spawn(async move {
            if let Some((_, text)) = &verdict.violation {
                let _ = control::execute(
                    &st,
                    Actor::System("电子围栏"),
                    &device,
                    Command::Stop,
                    false,
                )
                .await;
                events::record(&st, &device, format!("{text}，已停止"), "warning").await;
                if let Err(e) = st
                    .alerts
                    .raise_robot_event(&st, &device, "warning", "geofence", text)
                    .await
                {
                    tracing::warn!(error = %e, "生成围栏告警失败");
                }
            } else if let Some((_, text)) = was {
                events::record(&st, &device, format!("已解除：{text}"), "info").await;
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(
        kind: ZoneType,
        poly: &[(f64, f64)],
        scope: &str,
        schedule: &str,
        rule: &str,
    ) -> ZoneRule {
        ZoneRule::from_zone(&Zone {
            id: Uuid::new_v4(),
            map_id: "b2".into(),
            name: "z".into(),
            zone_type: kind,
            polygon: json!(poly.iter().map(|(x, y)| [x, y]).collect::<Vec<_>>()),
            rule: rule.into(),
            scope: scope.into(),
            schedule: schedule.into(),
            action: String::new(),
            enabled: true,
            created_at: Utc::now(),
            updated_at: Utc::now(),
        })
        .unwrap()
    }

    const SQUARE: &[(f64, f64)] = &[(0.0, 0.0), (2.0, 0.0), (2.0, 2.0), (0.0, 2.0)];
    const BIG: &[(f64, f64)] = &[(0.0, 0.0), (10.0, 0.0), (10.0, 10.0), (0.0, 10.0)];

    fn noon() -> NaiveTime {
        NaiveTime::from_hms_opt(12, 0, 0).unwrap()
    }

    #[test]
    fn point_in_polygon() {
        assert!(contains(SQUARE, 1.0, 1.0));
        assert!(!contains(SQUARE, 3.0, 1.0));
        assert!(!contains(&[(0.0, 0.0), (1.0, 0.0)], 0.5, 0.0));
    }

    #[test]
    fn ban_and_slow() {
        let zones = vec![
            rule(ZoneType::Ban, SQUARE, "全部设备", "全天", ""),
            rule(ZoneType::Slow, BIG, "全部设备", "全天", "限速 0.5 m/s"),
        ];
        let v = judge(&zones, &["robot-01"], "b2", 1.0, 1.0, noon());
        assert!(v.violation.unwrap().1.contains("禁入区"));
        let v = judge(&zones, &["robot-01"], "b2", 5.0, 5.0, noon());
        assert_eq!(
            v,
            Verdict {
                violation: None,
                speed_cap: Some(0.5)
            }
        );
        assert_eq!(
            judge(&zones, &["robot-01"], "other", 1.0, 1.0, noon()),
            Verdict::default()
        );
    }

    #[test]
    fn whitelist_scope_and_window() {
        let zones = vec![rule(
            ZoneType::Whitelist,
            BIG,
            "Alpha、Bravo",
            "22:00–06:00",
            "",
        )];
        let night = NaiveTime::from_hms_opt(23, 0, 0).unwrap();
        // 范围外的设备不受限
        assert_eq!(
            judge(
                &zones,
                &["robot-03", "Charlie", "ROBOT-03"],
                "b2",
                20.0,
                0.0,
                night
            ),
            Verdict::default()
        );
        // 白天不生效
        assert_eq!(
            judge(
                &zones,
                &["robot-01", "Alpha", "ROBOT-01"],
                "b2",
                20.0,
                0.0,
                noon()
            ),
            Verdict::default()
        );
        let v = judge(
            &zones,
            &["robot-01", "Alpha", "ROBOT-01"],
            "b2",
            20.0,
            0.0,
            night,
        );
        assert!(v.violation.unwrap().1.contains("允许区"));
        assert!(
            judge(
                &zones,
                &["robot-01", "Alpha", "ROBOT-01"],
                "b2",
                5.0,
                5.0,
                night
            )
            .violation
            .is_none()
        );
    }

    #[test]
    fn violation_needs_neutral_then_slow_exit() {
        let g = Geofence::default();
        let push = Command::Move {
            vx: 1.0,
            vy: 0.0,
            wz: 0.0,
        };
        let zero = Command::Move {
            vx: 0.0,
            vy: 0.0,
            wz: 0.0,
        };
        assert!(g.check_motion("a", &push).is_ok());
        g.state.insert(
            "a".into(),
            Verdict {
                violation: Some((Uuid::nil(), "进入禁入区「z」".into())),
                speed_cap: None,
            },
        );
        g.hold.insert("a".into(), Instant::now());
        assert!(g.check_motion("a", &push).is_err(), "一直推着杆不能继续");
        assert!(g.check_motion("a", &zero).is_ok());
        assert!(g.check_motion("a", &push).is_ok(), "回中后可以开出");
        assert_eq!(g.speed_cap("a"), Some(EXIT_SPEED));
        let nav = Command::Action {
            name: "navigate_to".into(),
            params: Value::Null,
        };
        assert!(g.check_motion("a", &nav).is_err());
    }

    #[test]
    fn windows() {
        let w = parse_window("08:00-18:00").unwrap();
        assert!(in_window(Some(w), noon()));
        assert!(parse_window("全天").is_none());
        assert!(parse_window("9:00 至 17:30").is_some());
    }
}
