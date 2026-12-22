//! 告警通知（Alerts.dc.html 右栏「通知渠道」「值班」）。
//!
//! 通知渠道 `alert_channels`：`[{name, min_severity, kind?, url?, format?, to?}]`
//! - `kind: "in_app"`（缺省）：应用内推送，前端靠 WS `alert` 弹横幅，服务端无需额外发送；
//! - `kind: "webhook"`：告警触发 / 升级时 POST 到 `url`。`format` 决定请求体：
//!   `json`（缺省，完整告警对象）、`feishu`、`dingtalk`、`wecom`（企业微信）、`slack`（都是纯文本消息）；
//! - `kind: "email"`：发邮件给 `to` 里的每个地址，走 `SMTP_URL` 配置的发信服务器。
//!
//! 值班 `on_call`：`{weeks: [成员 id], escalate_after_secs, escalate_to_id}`
//! - 告警触发（warning 及以上）时给本周值班人（`weeks[0]`）发应用内提示；
//! - 超过 `escalate_after_secs` 仍未确认（state 仍为 open、未静默）则升级：提示 `escalate_to_id`，
//!   并再走一遍 webhook 和邮件渠道。每条告警只升级一次（`alerts.escalated_at`）。
//!
//! 每次通知 / 升级都写进告警时间线（tone = neutral）。

use std::time::Duration;

use serde_json::{Value, json};
use uuid::Uuid;

use crate::{
    error::{AppError, AppResult},
    models::{Alert, AlertSeverity},
    protocol::ServerEvent,
    services::{alerting::add_event, audit, settings},
    state::AppState,
};

fn rank(s: AlertSeverity) -> u8 {
    match s {
        AlertSeverity::Info => 0,
        AlertSeverity::Warning => 1,
        AlertSeverity::Critical => 2,
    }
}

fn severity_from(s: &str) -> Option<AlertSeverity> {
    Some(match s {
        "info" => AlertSeverity::Info,
        "warning" => AlertSeverity::Warning,
        "critical" => AlertSeverity::Critical,
        _ => return None,
    })
}

fn severity_label(s: AlertSeverity) -> &'static str {
    match s {
        AlertSeverity::Critical => "严重",
        AlertSeverity::Warning => "警告",
        AlertSeverity::Info => "提示",
    }
}

/// 一个邮件渠道最多多少个收件人
const MAX_RECIPIENTS: usize = 20;

pub const WEBHOOK_FORMATS: &[&str] = &["json", "feishu", "dingtalk", "wecom", "slack"];

/// 校验 PUT /alert-channels 的内容，返回给人看的错误
pub fn validate_channels(v: &Value) -> Result<(), String> {
    let Some(list) = v.as_array() else {
        return Err("格式应为 [{name, min_severity, kind?, url?, format?, to?}]".into());
    };
    let mut names = std::collections::HashSet::new();
    for c in list {
        let name = c["name"].as_str().unwrap_or_default().trim();
        if name.is_empty() {
            return Err("每个渠道都需要 name".into());
        }
        if !names.insert(name) {
            return Err(format!("渠道名称「{name}」重复"));
        }
        if c["min_severity"].as_str().and_then(severity_from).is_none() {
            return Err(format!(
                "渠道「{name}」的 min_severity 只能是 critical、warning、info"
            ));
        }
        match c["kind"].as_str().unwrap_or("in_app") {
            "in_app" => {}
            "webhook" => {
                let url = c["url"].as_str().unwrap_or_default();
                if !(url.starts_with("https://") || url.starts_with("http://")) {
                    return Err(format!("渠道「{name}」需要 http(s) 开头的 url"));
                }
                if !allowed_host(url) {
                    return Err(format!("渠道「{name}」的 url 不能指向本机或链路本地地址"));
                }
                let format = c["format"].as_str().unwrap_or("json");
                if !WEBHOOK_FORMATS.contains(&format) {
                    return Err(format!(
                        "渠道「{name}」的 format 只能是 {}",
                        WEBHOOK_FORMATS.join("、")
                    ));
                }
            }
            "email" => {
                let to = recipients(c);
                if to.is_empty() || to.len() > MAX_RECIPIENTS {
                    return Err(format!("渠道「{name}」需要 1–{MAX_RECIPIENTS} 个收件人"));
                }
                if let Some(bad) = to.iter().find(|a| a.parse::<lettre::Address>().is_err()) {
                    return Err(format!("渠道「{name}」的收件人「{bad}」不是有效的邮箱"));
                }
            }
            other => {
                return Err(format!(
                    "渠道「{name}」的 kind「{other}」不支持（in_app、webhook、email）"
                ));
            }
        }
    }
    Ok(())
}

/// 邮件渠道的收件人
fn recipients(channel: &Value) -> Vec<&str> {
    channel["to"]
        .as_array()
        .map(|a| a.iter().map(|v| v.as_str().unwrap_or_default()).collect())
        .unwrap_or_default()
}

/// 渠道列表里有没有邮件渠道
pub fn uses_email(channels: &Value) -> bool {
    channels
        .as_array()
        .is_some_and(|l| l.iter().any(|c| c["kind"] == "email"))
}

/// 不允许 webhook 指向服务器自己和云主机元数据地址（169.254.169.254）。
/// 局域网地址允许：内网部署的通知服务是正常用法
fn allowed_host(url: &str) -> bool {
    let Ok(u) = reqwest::Url::parse(url) else {
        return false;
    };
    let Some(host) = u.host_str() else {
        return false;
    };
    let host = host.trim_matches(['[', ']']).to_lowercase();
    if host == "localhost" || host.ends_with(".localhost") {
        return false;
    }
    match host.parse::<std::net::IpAddr>().map(|ip| ip.to_canonical()) {
        Ok(std::net::IpAddr::V4(ip)) => {
            !(ip.is_loopback() || ip.is_link_local() || ip.is_unspecified())
        }
        Ok(std::net::IpAddr::V6(ip)) => {
            !(ip.is_loopback() || ip.is_unspecified() || ip.is_unicast_link_local())
        }
        Err(_) => true,
    }
}

/// 群机器人出错时仍返回 HTTP 200，错误码在响应体里
fn body_error(format: &str, body: &str) -> Option<String> {
    let v: Value = serde_json::from_str(body).unwrap_or_default();
    let (code, msg) = match format {
        "feishu" => (&v["code"], &v["msg"]),
        "dingtalk" | "wecom" => (&v["errcode"], &v["errmsg"]),
        _ => return None,
    };
    let code = code.as_i64().filter(|c| *c != 0)?;
    Some(format!("{code} {}", msg.as_str().unwrap_or_default()))
}

/// 发送一次；`Err((说明, 是否值得重试))`
async fn post_webhook(
    st: &AppState,
    url: &str,
    format: &str,
    body: &Value,
) -> Result<(), (String, bool)> {
    let r = st
        .http
        .post(url)
        .timeout(Duration::from_secs(10))
        .json(body)
        .send()
        .await
        .map_err(|_| ("无法连接".to_owned(), true))?;
    let status = r.status();
    if !status.is_success() {
        let retry = status.is_server_error() || status.as_u16() == 429;
        return Err((format!("HTTP {}", status.as_u16()), retry));
    }
    let text = r.text().await.unwrap_or_default();
    match body_error(format, &text) {
        Some(e) => Err((e, false)),
        None => Ok(()),
    }
}

/// webhook 地址里通常带密钥，收件人是私人邮箱：非管理员只看到协议和主机、收件人数量
pub fn mask_channels(v: &Value) -> Value {
    let mut v = v.clone();
    if let Some(list) = v.as_array_mut() {
        for c in list {
            if let Some(url) = c.get("url").and_then(Value::as_str) {
                let host = url
                    .split_once("://")
                    .map(|(scheme, rest)| {
                        format!(
                            "{scheme}://{}/…",
                            rest.split('/').next().unwrap_or_default()
                        )
                    })
                    .unwrap_or_else(|| "…".into());
                c["url"] = json!(host);
            }
            if c["kind"] == "email" {
                let n = recipients(c).len();
                if let Some(o) = c.as_object_mut() {
                    o.remove("to");
                    o.insert("to_count".into(), json!(n));
                }
            }
        }
    }
    v
}

/// 按渠道格式生成请求体
pub fn webhook_body(format: &str, text: &str, alert: &Value) -> Value {
    match format {
        "feishu" => json!({ "msg_type": "text", "content": { "text": text } }),
        "dingtalk" | "wecom" => json!({ "msgtype": "text", "text": { "content": text } }),
        "slack" => json!({ "text": text }),
        _ => json!({ "text": text, "alert": alert }),
    }
}

async fn load(st: &AppState, alert_id: Uuid) -> AppResult<Option<Alert>> {
    Ok(sqlx::query_as("SELECT * FROM alerts WHERE id = $1")
        .bind(alert_id)
        .fetch_optional(&st.db)
        .await?)
}

async fn device_name(st: &AppState, device_id: Option<&str>) -> String {
    match device_id {
        Some(id) => audit::device_label(st, id).await,
        None => "系统".into(),
    }
}

async fn member_name(st: &AppState, id: Uuid) -> Option<String> {
    sqlx::query_scalar("SELECT name FROM members WHERE id = $1 AND NOT disabled")
        .bind(id)
        .fetch_optional(&st.db)
        .await
        .ok()
        .flatten()
}

/// 通过一个渠道发送一次消息；`Err((说明, 是否值得重试))`
async fn deliver(
    st: &AppState,
    channel: &Value,
    text: &str,
    alert: &Value,
) -> Result<(), (String, bool)> {
    if channel["kind"] == "email" {
        if !st.mailer.configured() {
            return Err(("服务器没有配置 SMTP_URL，不能发邮件".into(), false));
        }
        // 每人单独一封，互相看不到地址；一个地址失败不影响其他人
        let to = recipients(channel);
        let sent = futures::future::join_all(to.iter().map(|a| {
            st.mailer
                .send(a, text, format!("{text}\n\n请打开 UniConsole 处理。\n"))
        }))
        .await;
        let failed = sent.iter().filter(|r| r.is_err()).count();
        // 部分成功时不重试，免得已收到的人再收一遍
        return match failed {
            0 => Ok(()),
            n if n == to.len() => Err(("邮件发送失败".into(), true)),
            n => Err((format!("{} 人中有 {n} 人发送失败", to.len()), false)),
        };
    }
    let url = channel["url"].as_str().unwrap_or_default();
    let format = channel["format"].as_str().unwrap_or("json");
    post_webhook(st, url, format, &webhook_body(format, text, alert)).await
}

/// 管理员在界面上点「发送测试」：只发一次，返回失败原因
pub async fn send_test(st: &AppState, name: &str) -> AppResult<()> {
    let channels = settings::get(st, "alert_channels", json!([])).await?;
    let channel = channels
        .as_array()
        .and_then(|l| l.iter().find(|c| c["name"] == name))
        .ok_or_else(|| AppError::not_found("通知渠道不存在"))?;
    if !matches!(channel["kind"].as_str(), Some("webhook" | "email")) {
        return Err(AppError::bad_request("应用内推送不需要测试"));
    }
    let text = format!("【测试】这是「{name}」的测试消息，不是真实告警");
    deliver(st, channel, &text, &json!({ "test": true }))
        .await
        .map_err(|(why, _)| AppError::Upstream(format!("通过「{name}」发送失败：{why}")))
}

/// 依次发送 webhook 和邮件渠道，结果写进告警时间线
async fn send_channels(st: &AppState, alert: &Alert, text: &str) {
    let channels = settings::get(st, "alert_channels", json!([]))
        .await
        .unwrap_or_default();
    let payload = serde_json::to_value(alert).unwrap_or_default();
    for c in channels.as_array().map(Vec::as_slice).unwrap_or_default() {
        if !matches!(c["kind"].as_str(), Some("webhook" | "email")) {
            continue;
        }
        let min = c["min_severity"]
            .as_str()
            .and_then(severity_from)
            .unwrap_or(AlertSeverity::Info);
        if rank(alert.severity) < rank(min) {
            continue;
        }
        let name = c["name"].as_str().unwrap_or("通知渠道");
        let mut result = deliver(st, c, text, &payload).await;
        for delay in [2, 10] {
            if !matches!(result, Err((_, true))) {
                break;
            }
            tokio::time::sleep(Duration::from_secs(delay)).await;
            result = deliver(st, c, text, &payload).await;
        }
        let msg = match result {
            Ok(()) => format!("已通过「{name}」通知"),
            Err((why, _)) => {
                tracing::warn!(channel = name, why, "告警通知发送失败");
                format!("通过「{name}」通知失败：{why}")
            }
        };
        let _ = add_event(&st.db, alert.id, "neutral", &msg, None).await;
    }
}

/// 告警刚触发：webhook 和邮件渠道 + 本周值班人。在独立任务里调用（不阻塞机器人读循环）
pub async fn alert_raised(st: &AppState, alert_id: Uuid) {
    let Ok(Some(alert)) = load(st, alert_id).await else {
        return;
    };
    let device = device_name(st, alert.device_id.as_deref()).await;
    let location = alert
        .location
        .as_deref()
        .map(|l| format!(" · {l}"))
        .unwrap_or_default();
    let text = format!(
        "【{}】{device} {}{location}",
        severity_label(alert.severity),
        alert.title
    );
    send_channels(st, &alert, &text).await;

    if rank(alert.severity) >= rank(AlertSeverity::Warning) {
        let on_call = settings::get(st, "on_call", json!({}))
            .await
            .unwrap_or_default();
        if let Some(id) = on_call["weeks"][0]
            .as_str()
            .and_then(|s| s.parse::<Uuid>().ok())
            && let Some(name) = member_name(st, id).await
        {
            st.hub.publish(ServerEvent::Notice {
                member_id: id,
                level: "warning".into(),
                text: format!("值班告警：{device} {}", alert.title),
            });
            let _ = add_event(
                &st.db,
                alert.id,
                "neutral",
                &format!("已通知值班人 {name}"),
                None,
            )
            .await;
        }
    }
    st.hub
        .publish(ServerEvent::changed("alerts", Some(alert.id)));
}

/// 后台：每 30 秒检查一次需要升级的告警
pub async fn escalator(st: AppState) {
    let mut tick = tokio::time::interval(Duration::from_secs(30));
    loop {
        tick.tick().await;
        if let Err(e) = escalate_due(&st).await {
            tracing::warn!(error = %e, "检查告警升级失败");
        }
    }
}

async fn escalate_due(st: &AppState) -> AppResult<()> {
    let on_call = settings::get(st, "on_call", json!({})).await?;
    let Some(secs) = on_call["escalate_after_secs"].as_i64().filter(|s| *s > 0) else {
        return Ok(());
    };
    let target = on_call["escalate_to_id"]
        .as_str()
        .and_then(|s| s.parse::<Uuid>().ok());
    let due: Vec<Alert> = sqlx::query_as(
        "UPDATE alerts SET escalated_at = now()
         WHERE state = 'open' AND escalated_at IS NULL AND severity <> 'info'
           AND created_at < now() - make_interval(secs => $1)
           AND (silenced_until IS NULL OR silenced_until < now())
         RETURNING *",
    )
    .bind(secs as f64)
    .fetch_all(&st.db)
    .await?;
    for alert in due {
        let device = device_name(st, alert.device_id.as_deref()).await;
        let waited = if secs < 60 {
            format!("{secs} 秒")
        } else {
            format!("{} 分钟", (secs + 59) / 60)
        };
        let who = match target {
            Some(id) => member_name(st, id).await.map(|n| (id, n)),
            None => None,
        };
        if let Some((id, _)) = &who {
            st.hub.publish(ServerEvent::Notice {
                member_id: *id,
                level: "warning".into(),
                text: format!("告警升级：{device} {} 已 {waited}无人确认", alert.title),
            });
        }
        let msg = match &who {
            Some((_, name)) => format!("{waited}无人确认，已升级给 {name}"),
            None => format!("{waited}无人确认，已升级"),
        };
        add_event(&st.db, alert.id, "neutral", &msg, None).await?;
        let text = format!(
            "【升级 · {}】{device} {} 已 {waited}无人确认",
            severity_label(alert.severity),
            alert.title
        );
        send_channels(st, &alert, &text).await;
        st.hub
            .publish(ServerEvent::changed("alerts", Some(alert.id)));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_channels() {
        assert!(
            validate_channels(&json!([{"name": "应用内推送", "min_severity": "info"}])).is_ok()
        );
        assert!(
            validate_channels(&json!([{"name": "飞书", "min_severity": "critical", "kind": "webhook",
                                      "url": "https://open.feishu.cn/open-apis/bot/v2/hook/x", "format": "feishu"}]))
            .is_ok()
        );
        assert!(validate_channels(&json!([{"name": "x", "min_severity": "high"}])).is_err());
        assert!(
            validate_channels(&json!([{"name": "x", "min_severity": "info", "kind": "webhook"}]))
                .is_err()
        );
        assert!(
            validate_channels(
                &json!([{"name": "x", "min_severity": "info", "kind": "webhook",
                                      "url": "https://a", "format": "telegram"}])
            )
            .is_err()
        );
        assert!(
            validate_channels(&json!([{"name": "x", "min_severity": "info", "kind": "sms"}]))
                .is_err()
        );
        let email = |to: Value| {
            validate_channels(
                &json!([{"name": "邮件", "min_severity": "warning", "kind": "email", "to": to}]),
            )
        };
        assert!(email(json!(["ops@example.com", "b@example.com"])).is_ok());
        for bad in [
            json!(null),
            json!([]),
            json!(["not-an-email"]),
            json!([1]),
            json!(["a@example.com\r\nBcc: x@example.com"]),
            json!(vec!["a@example.com"; MAX_RECIPIENTS + 1]),
        ] {
            assert!(email(bad.clone()).is_err(), "{bad}");
        }
        let twice =
            json!([{"name": "a", "min_severity": "info"}, {"name": "a", "min_severity": "info"}]);
        assert!(validate_channels(&twice).is_err());
    }

    #[test]
    fn webhook_hosts() {
        for bad in [
            "http://localhost:8080/x",
            "http://127.0.0.1/x",
            "http://169.254.169.254/latest/meta-data",
            "http://[::1]/x",
            "http://[::ffff:127.0.0.1]/x",
            "http://0.0.0.0/x",
        ] {
            assert!(!allowed_host(bad), "{bad}");
        }
        assert!(allowed_host("https://open.feishu.cn/hook"));
        assert!(allowed_host("http://10.0.0.5/hook"));
    }

    #[test]
    fn errors_inside_http_200() {
        assert!(body_error("feishu", r#"{"code":19001,"msg":"token invalid"}"#).is_some());
        assert!(body_error("feishu", r#"{"code":0}"#).is_none());
        assert!(body_error("wecom", r#"{"errcode":93000,"errmsg":"x"}"#).is_some());
        assert!(body_error("json", "whatever").is_none());
    }

    #[test]
    fn masks_urls() {
        let v = mask_channels(
            &json!([{"name": "飞书", "url": "https://open.feishu.cn/open-apis/bot/v2/hook/secret"},
                                      {"name": "应用内"},
                                      {"name": "邮件", "kind": "email", "to": ["a@example.com"]}]),
        );
        assert_eq!(
            v[2],
            json!({"name": "邮件", "kind": "email", "to_count": 1})
        );
        assert_eq!(v[0]["url"], "https://open.feishu.cn/…");
        assert!(v[1].get("url").is_none());
    }

    #[test]
    fn bodies() {
        assert_eq!(
            webhook_body("feishu", "t", &json!({}))["content"]["text"],
            "t"
        );
        assert_eq!(
            webhook_body("dingtalk", "t", &json!({}))["text"]["content"],
            "t"
        );
        assert_eq!(
            webhook_body("json", "t", &json!({"id": 1}))["alert"]["id"],
            1
        );
    }
}
