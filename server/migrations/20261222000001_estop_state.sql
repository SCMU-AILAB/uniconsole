-- 单机急停持久化。全局急停仍在 safety_state，两者互不覆盖：
-- 解除全局急停不会解除单独急停的设备，服务重启后单机急停也不会丢失。
ALTER TABLE devices
    ADD COLUMN estop    BOOLEAN NOT NULL DEFAULT FALSE,
    ADD COLUMN estop_by TEXT,
    ADD COLUMN estop_at TIMESTAMPTZ,
    -- 服务端已解除、但还没得到机器人确认：机器人重连后若仍锁着，补发解除
    ADD COLUMN estop_release_pending BOOLEAN NOT NULL DEFAULT FALSE;

-- 自动排期被人删除后只标记，不真删：重启或跨天重新生成排期时不会又出现
ALTER TABLE schedule_entries ADD COLUMN cancelled BOOLEAN NOT NULL DEFAULT FALSE;
CREATE INDEX schedule_entries_due ON schedule_entries (starts_at) WHERE kind = 'run' AND NOT cancelled;

-- 按时间清理与按告警查询用到的索引
CREATE INDEX telemetry_ts_brin ON telemetry USING brin (ts);
CREATE INDEX command_log_ts_brin ON command_log USING brin (created_at);
CREATE INDEX alert_events_alert ON alert_events (alert_id, ts);
CREATE INDEX alerts_device_ts ON alerts (device_id, created_at DESC);
CREATE INDEX audit_log_kind ON audit_log (kind, id DESC);
