use chrono::{DateTime, Utc};

use crate::models::{
    BillingCategory, FetcherKind, ServiceConfig, Usage, UsageAlertConfig, UsageAlertRule,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowKind {
    FiveHour,
    Weekly,
}

// 结果结构体:本次判定出的活跃 key 集合 + 应触发的告警列表。
pub struct EvalResult {
    pub active_keys: Vec<String>,
    pub fires: Vec<AlertFire>,
}

pub struct AlertFire {
    pub key: String,
    pub title: String,
    pub body: String,
}

fn is_five_hour_label(label: &str) -> bool {
    let norm = label.trim().to_lowercase();
    if matches!(norm.as_str(), "fivehour" | "five_hour" | "five-hour") {
        return true;
    }
    for (idx, ch) in norm.char_indices() {
        if ch != '5' {
            continue;
        }
        // 拒绝相邻数字或小数点(防 "15h" / "25 小时" / "5.5" / "Opus 5.5" 误匹配)。
        if let Some(prev) = norm[..idx].chars().next_back() {
            if prev.is_ascii_digit() || prev == '.' {
                continue;
            }
        }
        let after = &norm[idx + 1..];
        if after.starts_with('.') || after.chars().next().is_some_and(|c| c.is_ascii_digit()) {
            continue;
        }
        let unit = after.trim_start();
        if unit.starts_with("小时")
            || unit.starts_with("时")
            || unit.starts_with("hour")
            || unit.starts_with("hr")
        {
            return true;
        }
        if let Some(rest) = unit.strip_prefix('h') {
            if rest.is_empty() || !rest.chars().next().unwrap().is_alphanumeric() {
                return true;
            }
        }
    }
    false
}

/// 严格推断窗口类型:区分 5 小时窗口与周窗口,避免 "5.5" / "Opus 5.5" 等模型名误判。
pub fn infer_window_kind(label: &str) -> Option<WindowKind> {
    let norm = label.trim().to_lowercase();
    if norm.contains('周')
        || norm.contains("week")
        || norm == "7d"
        || norm.contains("7 day")
        || norm.contains("7天")
        || norm.contains("7 天")
    {
        return Some(WindowKind::Weekly);
    }
    if is_five_hour_label(&norm) {
        return Some(WindowKind::FiveHour);
    }
    None
}

/// 窗口标签 → 持续秒数。5 小时→5h，周→7d，其余 None。
pub fn window_duration_seconds(label: &str) -> Option<f64> {
    match infer_window_kind(label)? {
        WindowKind::FiveHour => Some(5.0 * 60.0 * 60.0),
        WindowKind::Weekly => Some(7.0 * 24.0 * 60.0 * 60.0),
    }
}

/// 窗口已流逝百分比（0–100，clamp）。
/// elapsed = duration - (reset_at - now)
pub fn elapsed_window_percent(
    label: &str,
    reset_at: Option<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> Option<f64> {
    let reset_at = reset_at?;
    let duration = window_duration_seconds(label)?;
    let remaining = (reset_at - now).num_milliseconds() as f64 / 1000.0;
    let elapsed = duration - remaining;
    let pct = elapsed / duration * 100.0;
    if !pct.is_finite() {
        return None;
    }
    Some(pct.clamp(0.0, 100.0))
}

/// 告警规则是否命中。
/// - 任何非有限浮点(NaN/Inf)直接返回 false。
/// - ThresholdOnly：前提已过最小阈值，恒返回 true。
/// - ElapsedWindowPercent：usage_pct > clamp(elapsed_pct * max(0.1, pace), 0, 100)。
pub fn rule_matches(
    rule: UsageAlertRule,
    usage_pct: f64,
    elapsed_pct: Option<f64>,
    pace: f64,
) -> bool {
    if !usage_pct.is_finite() {
        return false;
    }
    match rule {
        UsageAlertRule::UsageExceedsThresholdOnly => true,
        UsageAlertRule::UsageExceedsElapsedWindowPercent => {
            if !pace.is_finite() {
                return false;
            }
            let Some(elapsed_pct) = elapsed_pct else {
                return false;
            };
            if !elapsed_pct.is_finite() {
                return false;
            }
            let target = (elapsed_pct * pace.max(0.1)).clamp(0.0, 100.0);
            usage_pct > target
        }
    }
}

/// 告警去重键："{service_id}:{label}:{reset_bucket}:{rule_raw}"。
/// reset_at 按 5 分钟桶量化,防止接口秒级抖动击穿冷却去重。
pub fn alert_key(
    service_id: &str,
    label: &str,
    reset_at: Option<DateTime<Utc>>,
    rule: UsageAlertRule,
) -> String {
    let reset_bucket = reset_at
        .map(|t| t.timestamp().div_euclid(300) * 300)
        .unwrap_or(0);
    let rule_raw = match rule {
        UsageAlertRule::UsageExceedsThresholdOnly => "usageExceedsThresholdOnly",
        UsageAlertRule::UsageExceedsElapsedWindowPercent => "usageExceedsElapsedWindowPercent",
    };
    format!("{service_id}:{label}:{reset_bucket}:{rule_raw}")
}

/// 告警正文，对齐 Swift alertBody。
fn alert_body(
    service_title: &str,
    label: &str,
    usage_pct: f64,
    elapsed_pct: Option<f64>,
    minimum_usage_percent: f64,
    rule: UsageAlertRule,
) -> String {
    let usage_text = format!("{}%", usage_pct.round() as i64);
    let threshold_text = format!("{}%", minimum_usage_percent.round() as i64);
    match rule {
        UsageAlertRule::UsageExceedsThresholdOnly => {
            format!(
                "{service_title} {label} 用量 {usage_text},已超过 {threshold_text} 阈值。"
            )
        }
        UsageAlertRule::UsageExceedsElapsedWindowPercent => {
            let elapsed_text = elapsed_pct
                .map(|p| format!("{}%", p.round() as i64))
                .unwrap_or_else(|| "未知".to_string());
            format!(
                "{service_title} {label} 用量 {usage_text},窗口时间进度 {elapsed_text},已超过 {threshold_text} 阈值。"
            )
        }
    }
}

/// 主判定入口。对齐 macOS UsageStore.updateAlerts(fiveHour / weekly 独立阈值与规则)。
/// 仅 subscription category 服务参与判定。
pub fn evaluate(
    service: &ServiceConfig,
    usage: &Usage,
    alerts: &UsageAlertConfig,
    now: DateTime<Utc>,
) -> EvalResult {
    // 非 subscription 或告警未启用 → 空
    if !alerts.enabled || service.category != BillingCategory::Subscription {
        return EvalResult {
            active_keys: vec![],
            fires: vec![],
        };
    }
    // serviceIDs 过滤(对齐 macOS:codex 多账号允许通过 "codex" 匹配)
    if let Some(ref ids) = alerts.service_ids {
        let matched = ids.contains(&service.id)
            || (service.fetcher == FetcherKind::CodexWham && ids.iter().any(|s| s == "codex"));
        if !matched {
            return EvalResult {
                active_keys: vec![],
                fires: vec![],
            };
        }
    }

    let mut active_keys = Vec::new();
    let mut fires = Vec::new();

    for window in &usage.windows {
        // 旧版 windows 标签过滤向后兼容
        if let Some(ref allowed) = alerts.windows {
            if !allowed.contains(&window.label) {
                continue;
            }
        }

        // 跳过已过期窗口,避免旧缓存/跨重置边界触发假告警
        if window.reset_at.is_some_and(|r| r <= now) {
            continue;
        }

        let Some(kind) = infer_window_kind(&window.label) else {
            continue;
        };
        let wcfg = match kind {
            WindowKind::FiveHour => &alerts.five_hour,
            WindowKind::Weekly => &alerts.weekly,
        };
        if !wcfg.enabled {
            continue;
        }

        if !window.pct.is_finite() || !wcfg.threshold.is_finite() {
            continue;
        }
        let usage_pct = window.pct.clamp(0.0, 100.0);
        let threshold = wcfg.threshold.clamp(0.0, 100.0);
        if usage_pct < threshold {
            continue;
        }

        let elapsed_pct = elapsed_window_percent(&window.label, window.reset_at, now);
        if !rule_matches(wcfg.rule, usage_pct, elapsed_pct, wcfg.pace_multiplier) {
            continue;
        }

        let key = alert_key(&service.id, &window.label, window.reset_at, wcfg.rule);
        active_keys.push(key.clone());

        let title = format!("{} 用量提醒", service.title);
        let body = alert_body(
            &service.title,
            &window.label,
            usage_pct,
            elapsed_pct,
            threshold,
            wcfg.rule,
        );
        fires.push(AlertFire { key, title, body });
    }

    EvalResult { active_keys, fires }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::*;
    use chrono::{Duration, Utc};

    fn sub_service() -> ServiceConfig {
        serde_json::from_value(serde_json::json!({"id":"claude","title":"Claude"})).unwrap()
    }

    #[test]
    fn threshold_only_fires_above_minimum() {
        let now = Utc::now();
        let svc = sub_service();
        let usage = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 80.0,
                reset_at: Some(now + Duration::hours(1)),
            }],
        };
        let mut a = UsageAlertConfig::default();
        a.five_hour.rule = UsageAlertRule::UsageExceedsThresholdOnly;
        a.five_hour.threshold = 60.0;
        let r = evaluate(&svc, &usage, &a, now);
        assert_eq!(r.fires.len(), 1);
        assert_eq!(r.active_keys.len(), 1);
    }

    #[test]
    fn below_threshold_no_fire() {
        let now = Utc::now();
        let svc = sub_service();
        let usage = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 50.0,
                reset_at: Some(now + Duration::hours(1)),
            }],
        };
        let mut a = UsageAlertConfig::default();
        a.five_hour.threshold = 60.0;
        assert!(evaluate(&svc, &usage, &a, now).fires.is_empty());
    }

    #[test]
    fn elapsed_rule_requires_outpacing_time() {
        let now = Utc::now();
        // 5h 窗口，还剩 1h → 已流逝 80%
        let reset = now + Duration::hours(1);
        let svc = sub_service();
        let mut a = UsageAlertConfig::default();
        a.five_hour.rule = UsageAlertRule::UsageExceedsElapsedWindowPercent;
        a.five_hour.threshold = 60.0;
        a.five_hour.pace_multiplier = 1.0;
        let over = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 90.0,
                reset_at: Some(reset),
            }],
        };
        assert_eq!(evaluate(&svc, &over, &a, now).fires.len(), 1);
        let under = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 70.0,
                reset_at: Some(reset),
            }],
        };
        assert!(evaluate(&svc, &under, &a, now).fires.is_empty());
    }

    #[test]
    fn weekly_uses_independent_threshold_and_rule() {
        let now = Utc::now();
        let svc = sub_service();
        // 默认:5h=60%/elapsed, weekly=80%/thresholdOnly
        let a = UsageAlertConfig::default();
        let usage = Usage {
            api_info: None,
            reset_credits: None,
            codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![
                // 5h 用量 75%,但时间流逝 80% → 不告警
                UsageWindow {
                    label: "5 小时".into(),
                    pct: 75.0,
                    reset_at: Some(now + Duration::hours(1)),
                },
                // 周用量 82% > 80% (thresholdOnly),即使 reset_at 很近也触发
                UsageWindow {
                    label: "周".into(),
                    pct: 82.0,
                    reset_at: Some(now + Duration::hours(2)),
                },
            ],
        };
        let r = evaluate(&svc, &usage, &a, now);
        assert_eq!(r.fires.len(), 1);
        assert!(r.fires[0].body.contains("周"));
    }

    #[test]
    fn guards_nan_and_5_5_false_matches_and_expired_windows() {
        assert_eq!(infer_window_kind("5 小时"), Some(WindowKind::FiveHour));
        assert_eq!(infer_window_kind("5h"), Some(WindowKind::FiveHour));
        assert_eq!(infer_window_kind("周"), Some(WindowKind::Weekly));
        assert_eq!(infer_window_kind("Opus 5.5"), None);
        assert_eq!(infer_window_kind("5.5 小时"), None);
        assert_eq!(infer_window_kind("15h"), None);

        let now = Utc::now();
        let svc = sub_service();
        let mut a = UsageAlertConfig::default();
        a.five_hour.rule = UsageAlertRule::UsageExceedsThresholdOnly;
        let usage = Usage {
            api_info: None,
            reset_credits: None,
            codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![
                UsageWindow {
                    label: "5 小时".into(),
                    pct: f64::NAN,
                    reset_at: Some(now + Duration::hours(1)),
                },
                UsageWindow {
                    label: "Opus 5.5".into(),
                    pct: 99.0,
                    reset_at: Some(now + Duration::hours(1)),
                },
                UsageWindow {
                    label: "5 小时".into(),
                    pct: 95.0,
                    reset_at: Some(now - Duration::minutes(1)),
                },
            ],
        };
        assert!(evaluate(&svc, &usage, &a, now).fires.is_empty());

        let mut nan_cfg = UsageAlertConfig::default();
        nan_cfg.five_hour.threshold = f64::NAN;
        let normal = Usage {
            api_info: None,
            reset_credits: None,
            codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 95.0,
                reset_at: Some(now + Duration::hours(1)),
            }],
        };
        assert!(evaluate(&svc, &normal, &nan_cfg, now).fires.is_empty());
    }

    #[test]
    fn api_usage_service_never_alerts() {
        let now = Utc::now();
        let svc: ServiceConfig = serde_json::from_value(
            serde_json::json!({"id":"phanrouter","title":"P","category":"apiUsage"}),
        )
        .unwrap();
        let usage = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            balance: None,
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 99.0,
                reset_at: Some(now + Duration::hours(1)),
            }],
        };
        let a = UsageAlertConfig::default();
        assert!(evaluate(&svc, &usage, &a, now).fires.is_empty());
    }
}
