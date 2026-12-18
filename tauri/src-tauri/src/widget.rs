// 把当前用量快照写成 widget.json,供原生 App Widget(Kotlin)读取渲染。
// 仅移动端调用。写入 home_dir()/widget.json(= Kotlin 端 context.dataDir/widget.json)。
// 输出结构化数据(窗口型给 windows 的 label/pct,余额型给 balance,自动透传 antigravity-* 与精简 routing),
// 每个小组件实例绑定一个服务 id,单卡片展示。时间用 epoch 毫秒,由 Kotlin 本地化。

use chrono::{DateTime, Utc};
use serde_json::{json, Value};

use crate::models::RoutingSnapshot;
use crate::paths::{atomic_write, home_dir};
use crate::state::{ServiceSnapshot, ServiceStatus};

#[cfg(target_os = "android")]
fn notify_android_widgets() {
    use jni::objects::{JObject, JValue};

    let Some(ctx) = crate::android_context_safe() else {
        return;
    };
    if ctx.vm().is_null() || ctx.context().is_null() {
        return;
    }
    let vm = match unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) } {
        Ok(vm) => vm,
        Err(_) => return,
    };
    let mut env = match vm.attach_current_thread() {
        Ok(env) => env,
        Err(_) => return,
    };
    let context = unsafe { JObject::from_raw(ctx.context().cast()) };

    for provider in [
        "app.usagedashboard.UsageWidgetProvider",
        "app.usagedashboard.UsageDoubleWidgetProvider",
    ] {
        let action = match env.new_string("app.usagedashboard.WIDGET_RENDER") {
            Ok(action) => action,
            Err(_) => {
                let _ = env.exception_clear();
                continue;
            }
        };
        let action_obj = JObject::from(action);
        let intent = match env.new_object(
            "android/content/Intent",
            "(Ljava/lang/String;)V",
            &[JValue::Object(&action_obj)],
        ) {
            Ok(intent) => intent,
            Err(_) => {
                let _ = env.exception_clear();
                continue;
            }
        };

        let class_name = match env.new_string(provider) {
            Ok(class_name) => class_name,
            Err(_) => {
                let _ = env.exception_clear();
                continue;
            }
        };
        let class_name_obj = JObject::from(class_name);
        if env
            .call_method(
                &intent,
                "setClassName",
                "(Landroid/content/Context;Ljava/lang/String;)Landroid/content/Intent;",
                &[JValue::Object(&context), JValue::Object(&class_name_obj)],
            )
            .is_err()
        {
            let _ = env.exception_clear();
            continue;
        }

        if env
            .call_method(
                &context,
                "sendBroadcast",
                "(Landroid/content/Intent;)V",
                &[JValue::Object(&intent)],
            )
            .is_err()
        {
            let _ = env.exception_clear();
        }
    }
}

fn service_json(s: &ServiceSnapshot) -> Value {
    let title = if s.config.id == "codex" {
        "Codex"
    } else {
        s.config.title.as_str()
    };
    let mut v = json!({
        "id": s.config.id,
        "title": title,
        "accent": s.config.accent,
        "isCurrentAccount": s.is_current_account,
    });
    match &s.status {
        ServiceStatus::Loading => {
            v["kind"] = json!("loading");
        }
        ServiceStatus::Error { message } => {
            v["kind"] = json!("error");
            v["message"] = json!(message);
        }
        ServiceStatus::Ok { usage, .. } | ServiceStatus::Stale { usage, .. } => {
            v["kind"] = json!("ok");
            v["stale"] = json!(matches!(&s.status, ServiceStatus::Stale { .. }));
            v["apiInfo"] = json!(usage.api_info);
            v["resetCredits"] = json!(usage.reset_credits);
            if matches!(s.config.fetcher, crate::models::FetcherKind::CodexWham) && s.config.display.balance {
                v["codexCredits"] = json!(usage.codex_credits);
            }
            if let Some(p) = &usage.plan {
                v["plan"] = json!(p);
            }
            if let Some(b) = &usage.balance {
                v["balance"] = json!({
                    "balance": b.balance,
                    "used": b.used,
                    "currency": b.currency,
                    "requestCount": b.request_count,
                });
            } else {
                let wins: Vec<Value> = usage
                    .windows
                    .iter()
                    .map(|w| {
                        let mut wj = json!({ "label": w.label, "pct": w.pct });
                        if let Some(r) = w.reset_at {
                            wj["resetAtMs"] = json!(r.timestamp_millis());
                        }
                        wj
                    })
                    .collect();
                v["windows"] = json!(wins);
            }
        }
    }
    v
}

// 构建精简 widget.json 文档:透传全部服务(含 antigravity-gemini / antigravity-claude / openRouter),
// 并附带可选精简 routing(仅 headline + tiers)。
pub fn build_widget_doc(
    snapshots: &[ServiceSnapshot],
    last_updated: Option<DateTime<Utc>>,
    routing: Option<&RoutingSnapshot>,
) -> Value {
    let updated_ms = last_updated.map(|t| t.timestamp_millis()).unwrap_or(0);
    let services: Vec<Value> = snapshots.iter().map(service_json).collect();
    let mut doc = json!({ "updatedAtMs": updated_ms, "services": services });
    if let Some(r) = routing {
        doc["routing"] = json!({
            "headline": r.routing.headline,
            "generatedAt": r.generated_at,
            "tiers": {
                "gemini": r.pools.gemini.tier,
                "claude": r.pools.claude.tier,
                "codex": r.pools.codex.tier,
            }
        });
    }
    doc
}

#[cfg_attr(not(mobile), allow(dead_code))]
pub fn write_snapshot(
    snapshots: &[ServiceSnapshot],
    last_updated: Option<DateTime<Utc>>,
    routing: Option<&RoutingSnapshot>,
) {
    let doc = build_widget_doc(snapshots, last_updated, routing);
    if let Some(home) = home_dir() {
        if atomic_write(&home.join("widget.json"), doc.to_string().as_bytes(), true).is_ok() {
            #[cfg(target_os = "android")]
            notify_android_widgets();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;

    #[test]
    fn mac_payload_preserves_providers_credits_antigravity_and_routing() {
        let payload: crate::state::RelayPayload =
            serde_json::from_str(include_str!("../tests/fixtures/mac-relay.json")).unwrap();
        let doc = build_widget_doc(&payload.services, None, payload.routing.as_ref());
        let services = doc["services"].as_array().unwrap();
        assert_eq!(services[0]["isCurrentAccount"], true);
        assert_eq!(services[0]["windows"][0]["label"], "周");
        assert_eq!(services[0]["resetCredits"]["availableCount"], 2);
        assert_eq!(services[0]["codexCredits"]["balance"], 12345.6789);
        assert!(services[1].get("codexCredits").unwrap().is_null());
        assert!(services[2].get("codexCredits").is_none());
        let mut hidden = payload.services[0].clone();
        hidden.config.display.balance = false;
        assert!(service_json(&hidden).get("codexCredits").is_none());
        assert_eq!(services[1]["stale"], true);
        assert_eq!(services[2]["apiInfo"]["balances"][0]["total"], 0.0);
        assert_eq!(services[3]["apiInfo"]["models"].as_array().unwrap().len(), 2);
        let yichuan = payload.services.iter().position(|s| s.config.id == "yichuan").unwrap();
        assert_eq!(payload.services[yichuan].config.fetcher, crate::models::FetcherKind::Yichuan);
        assert_eq!(services[yichuan]["id"], "yichuan");
        assert_eq!(services[yichuan]["title"], "安澜智能");
        assert_eq!(services[yichuan]["apiInfo"]["models"], json!(["model-a", "model-z"]));
        assert_eq!(services[4]["apiInfo"]["quotas"][0]["remaining"], 874.5);
        assert_eq!(services[4]["apiInfo"]["quotas"][1]["resetsAt"], "2030-01-02T16:00:00Z");

        // 验证透传 openRouter / antigravity-gemini / antigravity-claude 与精简 routing
        assert!(services
            .iter()
            .any(|s| s["id"] == "openrouter" && s["apiInfo"]["openRouter"]["used"] == 12.5));
        assert!(services
            .iter()
            .any(|s| s["id"] == "antigravity-gemini" && s["title"] == "Gemini"));
        assert!(services
            .iter()
            .any(|s| s["id"] == "antigravity-claude" && s["title"] == "AGY Claude"));
        assert_eq!(doc["routing"]["tiers"]["gemini"], "NORMAL");
        assert_eq!(doc["routing"]["tiers"]["claude"], "SURPLUS");
        assert_eq!(doc["routing"]["tiers"]["codex"], "THROTTLED");
        assert!(doc["routing"]["headline"].as_str().unwrap().len() > 0);
        let state = crate::state::AppState::new(crate::models::AppConfig::default());
        state.apply_relay(payload.services);
        state.mark_relay_stale();
        let retained = state.relay_snapshots.lock().unwrap();
        let stale = service_json(&retained.as_ref().unwrap()[2]);
        assert_eq!(stale["stale"], true);
        assert_eq!(stale["apiInfo"]["balances"][1]["currency"], "USD");
    }

    #[test]
    #[serial]
    fn write_snapshot_writes_atomically() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let payload: crate::state::RelayPayload =
            serde_json::from_str(include_str!("../tests/fixtures/mac-relay.json")).unwrap();
        write_snapshot(&payload.services, Some(Utc::now()), payload.routing.as_ref());
        let raw = std::fs::read_to_string(dir.path().join("widget.json")).unwrap();
        let parsed: Value = serde_json::from_str(&raw).unwrap();
        assert!(parsed["updatedAtMs"].as_i64().unwrap() > 0);
        assert!(parsed["routing"]["headline"].is_string());
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }
}
