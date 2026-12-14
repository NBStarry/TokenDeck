use chrono::{DateTime, Utc};
#[cfg(not(mobile))]
use chrono::SecondsFormat;
use serde_json::Value;
use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::models::{BalanceInfo, ModelEntry, Usage, UsageWindow};
use crate::paths::{atomic_write, cache_dir};
use crate::state::RelayPayload;

pub struct Cached {
    pub usage: Usage,
    pub ts: Option<DateTime<Utc>>,
}

/// 校验服务缓存键,禁止路径穿越、分隔符、隐藏前缀及控制字符。
fn safe_cache_path(service: &str) -> Option<PathBuf> {
    if service.is_empty() || service.len() > 128 {
        return None;
    }
    if service.starts_with('.') || service.contains("..") {
        return None;
    }
    if service
        .chars()
        .any(|c| c == '/' || c == '\\' || c == ':' || c == '\0' || c.is_control())
    {
        return None;
    }
    let filename = format!("{service}.json");
    let mut comps = Path::new(&filename).components();
    match (comps.next(), comps.next()) {
        (Some(Component::Normal(name)), None) if name == filename.as_str() => {
            Some(cache_dir().join(filename))
        }
        _ => None,
    }
}

fn relay_payload_path() -> PathBuf {
    cache_dir().join("relay-payload.json")
}

/// 原子持久化最后一次成功拉取的 RelayPayload,支持手机/中转模式离线冷启。
pub fn write_relay_payload(payload: &RelayPayload) {
    if let Ok(data) = serde_json::to_vec(payload) {
        let _ = atomic_write(&relay_payload_path(), &data, true);
    }
}

/// 读取上次持久化的 RelayPayload(文件缺失或损坏返回 None)。
pub fn read_relay_payload() -> Option<RelayPayload> {
    let data = fs::read(relay_payload_path()).ok()?;
    serde_json::from_slice::<RelayPayload>(&data).ok()
}

/// 辅助：从 JSON Value 中提取数值(对齐 Swift 的 num(_:) — 容忍 number/string)。
fn num(v: &Value) -> Option<f64> {
    let n = match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.parse::<f64>().ok(),
        _ => None,
    }?;
    n.is_finite().then_some(n)
}

/// 写 `cache_dir()/<service>.json`，格式与 Swift 兼容：
/// 窗口型 `{"ts","plan","windows":[{"label","pct","resetAt"}]}`
/// 余额型 `{"ts","balance":{"balance","used","currency","requestCount","models":[{"name","vendor"}]}}`
#[cfg(not(mobile))]
pub fn write(usage: &Usage, service: &str) {
    let Some(path) = safe_cache_path(service) else {
        return;
    };

    let ts = Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true);

    let windows: Vec<Value> = usage
        .windows
        .iter()
        .map(|w| {
            let reset_at = w
                .reset_at
                .map(|t| Value::String(t.to_rfc3339_opts(SecondsFormat::Secs, true)))
                .unwrap_or(Value::Null);
            serde_json::json!({
                "label": w.label,
                "pct": w.pct,
                "resetAt": reset_at,
            })
        })
        .collect();

    let mut obj = serde_json::json!({
        "ts": ts,
        "plan": usage.plan.as_ref().map(|s| Value::String(s.clone())).unwrap_or(Value::Null),
        "windows": windows,
    });

    obj["apiInfo"] = serde_json::json!(usage.api_info);
    obj["resetCredits"] = serde_json::json!(usage.reset_credits);
    obj["codexCredits"] = serde_json::json!(usage.codex_credits);

    if let Some(b) = &usage.balance {
        let models: Vec<Value> = b
            .models
            .iter()
            .map(|m| serde_json::json!({"name": m.name, "vendor": m.vendor}))
            .collect();

        let request_count = b
            .request_count
            .map(|rc| Value::Number(rc.into()))
            .unwrap_or(Value::Null);

        obj["balance"] = serde_json::json!({
            "balance": b.balance,
            "used": b.used,
            "currency": b.currency,
            "requestCount": request_count,
            "models": models,
        });
    }

    if let Ok(data) = serde_json::to_vec(&obj) {
        let _ = atomic_write(&path, &data, true);
    }
}

/// 读 `cache_dir()/<service>.json`。
/// 优先解析 apiInfo / balance；否则解析 windows；windows 为空且无 balance 返回 None。
pub fn read(service: &str) -> Option<Cached> {
    let path = safe_cache_path(service)?;
    let data = fs::read(path).ok()?;
    let obj: Value = serde_json::from_slice(&data).ok()?;

    let ts = obj["ts"]
        .as_str()
        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
        .map(|dt| dt.with_timezone(&Utc));

    let plan = obj["plan"].as_str().map(|s| s.to_string());

    if let Some(value) = obj.get("apiInfo").filter(|v| v.is_object()) {
        let info = serde_json::from_value(value.clone()).ok()?;
        return Some(Cached {
            usage: Usage {
                plan,
                windows: vec![],
                balance: None,
                api_info: Some(info),
                reset_credits: None,
                codex_credits: None,
            },
            ts,
        });
    }
    // 余额型
    if let Some(b) = obj.get("balance").filter(|v| v.is_object()) {
        if let Some(bal) = num(&b["balance"]) {
            let used = num(&b["used"]).unwrap_or(0.0);
            let currency = b["currency"]
                .as_str()
                .unwrap_or("$")
                .to_string();
            let request_count = b["requestCount"].as_i64();
            let models = b["models"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|m| {
                            let name = m["name"].as_str()?.to_string();
                            let vendor = m["vendor"]
                                .as_str()
                                .unwrap_or("其他")
                                .to_string();
                            Some(ModelEntry { name, vendor })
                        })
                        .collect()
                })
                .unwrap_or_default();

            return Some(Cached {
                usage: Usage {
                    api_info: None,
                    reset_credits: None, codex_credits: None,
                    plan: None,
                    windows: vec![],
                    balance: Some(BalanceInfo {
                        balance: bal,
                        used,
                        currency,
                        request_count,
                        models,
                    }),
                },
                ts,
            });
        }
    }

    // 用量窗口型
    let raw_windows = obj["windows"].as_array()?;
    let windows: Vec<UsageWindow> = raw_windows
        .iter()
        .filter_map(|w| {
            let label = w["label"].as_str()?.to_string();
            let pct = num(&w["pct"])?;
            let reset_at = w["resetAt"]
                .as_str()
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&Utc));
            Some(UsageWindow { label, pct, reset_at })
        })
        .collect();

    if windows.is_empty() {
        return None;
    }

    Some(Cached {
        usage: Usage {
            api_info: None,
            reset_credits: obj
                .get("resetCredits")
                .and_then(|v| serde_json::from_value(v.clone()).ok()),
            codex_credits: obj
                .get("codexCredits")
                .and_then(crate::models::CodexCredits::parse),
            plan,
            windows,
            balance: None,
        },
        ts,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::*;
    use serial_test::serial;

    #[test]
    #[serial]
    fn window_usage_roundtrips() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let u = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: Some("Pro".into()),
            windows: vec![UsageWindow {
                label: "5 小时".into(),
                pct: 72.0,
                reset_at: None,
            }],
            balance: None,
        };
        write(&u, "claude");
        let got = read("claude").unwrap();
        assert_eq!(got.usage.plan.as_deref(), Some("Pro"));
        assert_eq!(got.usage.windows[0].pct, 72.0);
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn balance_usage_roundtrips() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let u = Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: None,
            windows: vec![],
            balance: Some(BalanceInfo {
                balance: 18.42,
                used: 31.58,
                currency: "$".into(),
                request_count: Some(12),
                models: vec![ModelEntry {
                    name: "gpt-4.1".into(),
                    vendor: "OpenAI".into(),
                }],
            }),
        };
        write(&u, "phanrouter");
        let got = read("phanrouter").unwrap();
        let b = got.usage.balance.unwrap();
        assert_eq!(b.balance, 18.42);
        assert_eq!(b.models[0].vendor, "OpenAI");
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn credits_missing_on_success_clears_previous_cache() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let payload: crate::state::RelayPayload = serde_json::from_str(include_str!("../tests/fixtures/mac-relay.json")).unwrap();
        let mut usage = match &payload.services[0].status { crate::state::ServiceStatus::Ok { usage, .. } => usage.clone(), _ => panic!() };
        write(&usage, "codex-a");
        assert!(read("codex-a").unwrap().usage.codex_credits.is_some());
        usage.codex_credits = None;
        write(&usage, "codex-a");
        assert!(read("codex-a").unwrap().usage.codex_credits.is_none());
        assert!(read("codex-b").is_none());
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn read_missing_returns_none() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        assert!(read("nope").is_none());
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn rejects_invalid_cache_keys_on_write_and_read() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let u = Usage {
            api_info: None,
            reset_credits: None,
            codex_credits: None,
            plan: Some("Pro".into()),
            windows: vec![UsageWindow {
                label: "周".into(),
                pct: 10.0,
                reset_at: None,
            }],
            balance: None,
        };
        for bad in ["", ".", "..", "../escape", "sub/dir", "a\\b", ".hidden", "x:y"] {
            assert!(safe_cache_path(bad).is_none(), "should reject {bad:?}");
            write(&u, bad);
            assert!(read(bad).is_none());
        }
        assert!(!dir.path().join("escape.json").exists());
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn relay_usage_extensions_roundtrip_without_credentials() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let payload: crate::state::RelayPayload =
            serde_json::from_str(include_str!("../tests/fixtures/mac-relay.json")).unwrap();
        for service in payload.services {
            let usage = match service.status {
                crate::state::ServiceStatus::Ok { usage, .. }
                | crate::state::ServiceStatus::Stale { usage, .. } => usage,
                _ => panic!("missing test usage"),
            };
            write(&usage, &service.config.id);
            let got = read(&service.config.id).unwrap();
            assert_eq!(
                serde_json::to_value(&usage.api_info).unwrap(),
                serde_json::to_value(&got.usage.api_info).unwrap()
            );
            assert_eq!(
                serde_json::to_value(&usage.reset_credits).unwrap(),
                serde_json::to_value(&got.usage.reset_credits).unwrap()
            );
            assert_eq!(
                serde_json::to_value(&usage.codex_credits).unwrap(),
                serde_json::to_value(&got.usage.codex_credits).unwrap()
            );
        }
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }
}
