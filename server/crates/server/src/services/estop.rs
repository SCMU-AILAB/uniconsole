//! 急停状态。全局急停与单机急停分开保存：解除全局急停不会解除单独急停的设备。
//!
//! 原则：
//! - 触发急停只改内存并下发，数据库在后台写入。数据库故障不影响急停生效；
//! - 解除必须明确下发 `release_estop`。机器人没确认时记为「待解除」，重连后补发；
//! - 机器人重连时在 hello 里报告自己是否锁着（[`EstopService::on_hello`]），两边不一致时以「仍在急停」为准。

use std::{sync::RwLock, time::Duration};

use chrono::{DateTime, Utc};
use dashmap::DashMap;
use serde::Serialize;
use sqlx::PgPool;
use uuid::Uuid;

use crate::{
    protocol::{Command, ServerEvent},
    services::events,
    state::AppState,
};

#[derive(Debug, Clone, Serialize)]
pub struct EstopInfo {
    pub by: String,
    pub at: DateTime<Utc>,
    #[serde(skip)]
    pub member_id: Option<Uuid>,
}

impl EstopInfo {
    fn new(by: &str, member_id: Option<Uuid>) -> Self {
        Self {
            by: by.to_owned(),
            at: Utc::now(),
            member_id,
        }
    }
}

#[derive(Default)]
pub struct EstopService {
    global: RwLock<Option<EstopInfo>>,
    devices: DashMap<String, EstopInfo>,
    /// 服务端已解除、机器人还没确认
    release_pending: DashMap<String, ()>,
    /// 写库串行化：每次都写「当前」状态，所以重试和乱序都不会留下旧值
    persist: tokio::sync::Mutex<()>,
}

type DeviceEstopRow = (String, bool, Option<String>, Option<DateTime<Utc>>, bool);

impl EstopService {
    pub async fn load(db: &PgPool) -> anyhow::Result<Self> {
        let s = Self::default();
        let (on, by, member_id, at): (bool, Option<String>, Option<Uuid>, Option<DateTime<Utc>>) =
            sqlx::query_as(
                "SELECT s.global_estop, m.name, s.estop_by, s.estop_at
                 FROM safety_state s LEFT JOIN members m ON m.id = s.estop_by WHERE s.id = 1",
            )
            .fetch_one(db)
            .await?;
        if on {
            *s.global.write().expect("estop lock") = Some(EstopInfo {
                by: by.unwrap_or_else(|| "未知".into()),
                at: at.unwrap_or_else(Utc::now),
                member_id,
            });
        }
        let rows: Vec<DeviceEstopRow> = sqlx::query_as(
            "SELECT id, estop, estop_by, estop_at, estop_release_pending FROM devices
             WHERE estop OR estop_release_pending",
        )
        .fetch_all(db)
        .await?;
        for (id, estop, by, at, pending) in rows {
            if estop {
                s.devices.insert(
                    id,
                    EstopInfo {
                        by: by.unwrap_or_else(|| "未知".into()),
                        at: at.unwrap_or_else(Utc::now),
                        member_id: None,
                    },
                );
            } else if pending {
                s.release_pending.insert(id, ());
            }
        }
        Ok(s)
    }

    pub fn global(&self) -> Option<EstopInfo> {
        self.global.read().expect("estop lock").clone()
    }

    pub fn is_global(&self) -> bool {
        self.global.read().expect("estop lock").is_some()
    }

    /// 单独对这台设备触发的急停（不含全局急停）
    pub fn device(&self, id: &str) -> Option<EstopInfo> {
        self.devices.get(id).map(|e| e.clone())
    }

    /// 这台设备是否处于急停（全局或单机）
    pub fn is_active(&self, id: &str) -> bool {
        self.is_global() || self.devices.contains_key(id)
    }

    pub fn is_release_pending(&self, id: &str) -> bool {
        self.release_pending.contains_key(id)
    }

    // ───────── 只改内存（立即生效） ─────────

    pub fn set_global(&self, by: &str, member_id: Uuid) {
        self.global
            .write()
            .expect("estop lock")
            .get_or_insert_with(|| EstopInfo::new(by, Some(member_id)));
        self.release_pending.clear();
    }

    pub fn clear_global(&self) {
        *self.global.write().expect("estop lock") = None;
    }

    /// 返回 true 表示之前没有急停
    pub fn set_device(&self, id: &str, by: &str) -> bool {
        self.release_pending.remove(id);
        match self.devices.entry(id.to_owned()) {
            dashmap::Entry::Occupied(_) => false,
            dashmap::Entry::Vacant(v) => {
                v.insert(EstopInfo::new(by, None));
                true
            }
        }
    }

    /// 返回 true 表示之前处于单机急停
    pub fn clear_device(&self, id: &str) -> bool {
        self.devices.remove(id).is_some()
    }

    pub fn set_release_pending(&self, id: &str, pending: bool) {
        if !pending {
            self.release_pending.remove(id);
        } else if !self.is_active(id) {
            self.release_pending.insert(id.to_owned(), ());
        }
    }

    /// 设备已删除
    pub fn forget(&self, id: &str) {
        self.devices.remove(id);
        self.release_pending.remove(id);
    }

    // ───────── 后台写库 ─────────

    async fn write_device(&self, db: &PgPool, id: &str) -> sqlx::Result<()> {
        let _guard = self.persist.lock().await;
        let info = self.device(id);
        sqlx::query(
            "UPDATE devices SET estop = $2, estop_by = $3, estop_at = $4, estop_release_pending = $5
             WHERE id = $1",
        )
        .bind(id)
        .bind(info.is_some())
        .bind(info.as_ref().map(|i| &i.by))
        .bind(info.as_ref().map(|i| i.at))
        .bind(self.is_release_pending(id))
        .execute(db)
        .await?;
        Ok(())
    }

    async fn write_global(&self, db: &PgPool) -> sqlx::Result<()> {
        let _guard = self.persist.lock().await;
        let info = self.global();
        sqlx::query(
            "UPDATE safety_state SET global_estop = $1, estop_by = COALESCE($2, estop_by),
             estop_at = COALESCE($3, estop_at) WHERE id = 1",
        )
        .bind(info.is_some())
        .bind(info.as_ref().and_then(|i| i.member_id))
        .bind(info.as_ref().map(|i| i.at))
        .execute(db)
        .await?;
        Ok(())
    }

    /// 把当前状态写库；失败时隔一会儿重试。`device = None` 写全局急停
    pub fn persist(st: &AppState, device: Option<&str>) {
        let (st, device) = (st.clone(), device.map(str::to_owned));
        tokio::spawn(async move {
            for delay in [1, 5, 15, 60, 0] {
                let res = match &device {
                    Some(id) => st.estop.write_device(&st.db, id).await,
                    None => st.estop.write_global(&st.db).await,
                };
                let Err(e) = res else { return };
                tracing::error!(error = %e, ?device, "急停状态写库失败，稍后重试");
                if delay > 0 {
                    tokio::time::sleep(Duration::from_secs(delay)).await;
                }
            }
        });
    }

    // ───────── 与机器人对账 ─────────

    /// 设备自己触发了急停（本地按钮、遥控器、本地 API），或重连时仍锁着
    pub fn adopt(st: &AppState, id: &str, by: &str, text: Option<&str>) {
        if !st.estop.set_device(id, by) {
            return;
        }
        st.hub.publish(ServerEvent::Estop {
            device_id: Some(id.to_owned()),
            active: true,
            by: by.to_owned(),
        });
        Self::persist(st, Some(id));
        if let Some(text) = text {
            events::spawn_record(st, id, text, "critical");
        }
    }

    /// 设备在本地解除了急停
    pub fn on_local_release(st: &AppState, id: &str) {
        if st.estop.is_global() {
            // 全局急停期间不接受单机的本地解除：重新锁上
            let (st, id) = (st.clone(), id.to_owned());
            tokio::spawn(async move {
                let cmd = Command::Estop { drill: false };
                if let Err(e) = st.hub.dispatch(&id, cmd, None).await {
                    tracing::error!(device = %id, error = %e, "全局急停补发失败");
                }
            });
            return;
        }
        st.estop.set_release_pending(id, false);
        if st.estop.clear_device(id) {
            st.hub.publish(ServerEvent::Estop {
                device_id: Some(id.to_owned()),
                active: false,
                by: "设备".into(),
            });
        }
        Self::persist(st, Some(id));
    }

    /// 机器人连接后报告自己的急停状态
    pub fn on_hello(st: &AppState, id: &str, latched: bool, source: Option<&str>) {
        let from_server = source.is_none_or(|s| s == "server");
        if !latched {
            // 没锁着：待解除的已经不需要了；服务端要求急停的，welcome 里已经带上
            if st.estop.is_release_pending(id) {
                st.estop.set_release_pending(id, false);
                Self::persist(st, Some(id));
            }
            return;
        }
        if !from_server {
            // 设备本地触发的急停：即使全局急停中也单独记下，解除全局时不会连带解除它
            Self::adopt(st, id, "设备", Some("设备重连，仍处于本地触发的急停"));
            return;
        }
        if st.estop.is_active(id) {
            return;
        }
        if st.estop.is_release_pending(id) {
            let (st, id) = (st.clone(), id.to_owned());
            tokio::spawn(async move { Self::deliver_release(&st, &id).await });
        } else {
            // 服务端没有这次急停的记录（例如写库前崩溃）：不擅自解除，交给人确认
            Self::adopt(st, id, "系统", Some("设备重连，仍处于急停，请确认后解除"));
        }
    }

    /// 向机器人下发解除并等待确认；返回机器人是否确认。
    /// 没确认时保持「待解除」，重连后由 [`Self::on_hello`] 补发
    pub async fn deliver_release(st: &AppState, id: &str) -> bool {
        st.estop.set_release_pending(id, true);
        let wait = Duration::from_millis(st.cfg.command_timeout_ms);
        let ok = matches!(
            st.hub.dispatch(id, Command::ReleaseEstop, Some(wait)).await,
            Ok((_, Some(ack))) if ack.ok
        );
        if ok {
            st.estop.set_release_pending(id, false);
        }
        Self::persist(st, Some(id));
        ok
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn global_and_device_are_independent() {
        let s = EstopService::default();
        assert!(s.set_device("a", "林悦"));
        assert!(!s.set_device("a", "别人")); // 重复触发保留最初的触发人
        assert_eq!(s.device("a").unwrap().by, "林悦");
        s.set_global("Kanade", Uuid::nil());
        assert!(s.is_active("a") && s.is_active("b"));
        s.clear_global();
        assert!(s.is_active("a"), "解除全局不能解除单机急停");
        assert!(!s.is_active("b"));
        assert!(s.clear_device("a"));
        assert!(!s.is_active("a"));
    }

    #[test]
    fn new_estop_cancels_pending_release() {
        let s = EstopService::default();
        s.set_release_pending("a", true);
        s.set_release_pending("b", true);
        s.set_device("a", "x");
        assert!(!s.is_release_pending("a") && s.is_release_pending("b"));
        s.set_global("x", Uuid::nil());
        assert!(!s.is_release_pending("b"));
        s.set_release_pending("b", true); // 急停中不能登记待解除
        assert!(!s.is_release_pending("b"));
    }
}
