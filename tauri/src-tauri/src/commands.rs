// Tauri 命令层:前端 invoke 的入口。
// 约定:全部返回 Result<_, String>;改配置后 save 并 emit("config-updated")。
// 行为对齐 Sources/UsageBar/UsageStore.swift 的各 mutator。

use tauri::{AppHandle, Emitter, State};
#[cfg(not(mobile))]
use tauri_plugin_notification::NotificationExt;

use crate::models::{AppConfig, RoutingSnapshot, UsageAlertRule};
use crate::state::{AppState, ServiceSnapshot};

// 改配置后统一:重建状态 → 保存 → emit config-updated。
fn commit_config(app: &AppHandle, state: &AppState) -> Result<(), String> {
    state.rebuild_states();
    state.save_config()?;
    let _ = app.emit("config-updated", ());
    Ok(())
}

#[tauri::command]
pub fn get_snapshots(state: State<'_, AppState>) -> Vec<ServiceSnapshot> {
    state.snapshots()
}

#[tauri::command]
pub fn get_routing(state: State<'_, AppState>) -> Option<RoutingSnapshot> {
    state.routing()
}

#[tauri::command]
pub fn get_config(state: State<'_, AppState>) -> AppConfig {
    state.config.lock().unwrap().clone()
}

#[tauri::command]
pub async fn refresh_now(app: AppHandle, state: State<'_, AppState>) -> Result<(), String> {
    state.refresh(&app).await;
    Ok(())
}

#[tauri::command]
pub fn set_show_routing_card(
    app: AppHandle,
    state: State<'_, AppState>,
    enabled: bool,
) -> Result<(), String> {
    state.config.lock().unwrap().display.show_routing_card = enabled;
    commit_config(&app, &state)?;
    Ok(())
}

#[tauri::command]
pub fn set_routing_card_collapsed(
    app: AppHandle,
    state: State<'_, AppState>,
    collapsed: bool,
) -> Result<(), String> {
    state.config.lock().unwrap().routing_card_collapsed = collapsed;
    commit_config(&app, &state)?;
    Ok(())
}

#[tauri::command]
pub fn set_service_enabled(
    app: AppHandle,
    state: State<'_, AppState>,
    id: String,
    enabled: bool,
) -> Result<(), String> {
    {
        let mut config = state.config.lock().unwrap();
        let Some(svc) = config.services.iter_mut().find(|c| c.id == id) else {
            return Err(format!("未知服务:{}", id));
        };
        svc.enabled = enabled;
    }
    commit_config(&app, &state)?;
    Ok(())
}

#[tauri::command]
pub fn move_service(
    app: AppHandle,
    state: State<'_, AppState>,
    id: String,
    delta: i64,
) -> Result<(), String> {
    {
        let mut config = state.config.lock().unwrap();
        let Some(idx) = config.services.iter().position(|c| c.id == id) else {
            return Err(format!("未知服务:{}", id));
        };
        let len = config.services.len() as i64;
        let new_index = (idx as i64 + delta).clamp(0, len - 1) as usize;
        if new_index == idx {
            return Ok(());
        }
        let item = config.services.remove(idx);
        config.services.insert(new_index, item);
    }
    commit_config(&app, &state)?;
    Ok(())
}

#[tauri::command]
pub fn set_display_content(
    app: AppHandle,
    state: State<'_, AppState>,
    id: String,
    item: String,
    enabled: bool,
) -> Result<(), String> {
    {
        let mut config = state.config.lock().unwrap();
        let Some(svc) = config.services.iter_mut().find(|c| c.id == id) else {
            return Err(format!("未知服务:{}", id));
        };
        let d = &mut svc.display;
        match item.as_str() {
            "plan" => d.plan = enabled,
            "fiveHour" => d.five_hour = enabled,
            "weekly" => d.weekly = enabled,
            "resetCountdown" => d.reset_countdown = enabled,
            "updatedAt" => d.updated_at = enabled,
            "balance" => d.balance = enabled,
            "used" => d.used = enabled,
            "requestCount" => d.request_count = enabled,
            "models" => d.models = enabled,
            other => return Err(format!("未知展示项:{}", other)),
        }
    }
    commit_config(&app, &state)?;
    Ok(())
}

#[tauri::command]
pub fn set_alerts_enabled(
    app: AppHandle,
    state: State<'_, AppState>,
    enabled: bool,
) -> Result<(), String> {
    state.config.lock().unwrap().alerts.enabled = enabled;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_alert_threshold(
    app: AppHandle,
    state: State<'_, AppState>,
    percent: f64,
) -> Result<(), String> {
    state.set_window_alert_threshold("fiveHour", percent)?;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_alert_rule(
    app: AppHandle,
    state: State<'_, AppState>,
    rule: UsageAlertRule,
) -> Result<(), String> {
    state.set_window_alert_rule("fiveHour", rule)?;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_window_alert_enabled(
    app: AppHandle,
    state: State<'_, AppState>,
    window: String,
    enabled: bool,
) -> Result<(), String> {
    state.set_window_alert_enabled(&window, enabled)?;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_window_alert_threshold(
    app: AppHandle,
    state: State<'_, AppState>,
    window: String,
    percent: f64,
) -> Result<(), String> {
    state.set_window_alert_threshold(&window, percent)?;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_window_alert_rule(
    app: AppHandle,
    state: State<'_, AppState>,
    window: String,
    rule: UsageAlertRule,
) -> Result<(), String> {
    state.set_window_alert_rule(&window, rule)?;
    commit_config(&app, &state)?;
    state.refresh_active_alerts();
    let _ = app.emit("usage-updated", ());
    Ok(())
}

#[tauri::command]
pub fn set_alert_cooldown_minutes(
    app: AppHandle,
    state: State<'_, AppState>,
    minutes: i64,
) -> Result<(), String> {
    // 对齐 Swift:cooldownSeconds = max(60, minutes * 60)。
    state.config.lock().unwrap().alerts.cooldown_seconds = minutes.saturating_mul(60).max(60);
    commit_config(&app, &state)?;
    Ok(())
}

// 请求把主屏小组件固定到桌面(弹系统确认框)。仅 Android,经 JNI 调
// AppWidgetManager.requestPinAppWidget(只用 framework 类,避开 JNI 找不到 app 类的问题)。
#[cfg(target_os = "android")]
fn request_pin_widget_provider(provider_class: &str) -> Result<bool, String> {
    use jni::objects::{JObject, JValue};
    let ctx = crate::android_context_safe()
        .ok_or_else(|| "Android 上下文尚未初始化,请稍后重试".to_string())?;
    if ctx.vm().is_null() || ctx.context().is_null() {
        return Err("Android 上下文无效".to_string());
    }
    let vm = unsafe { jni::JavaVM::from_raw(ctx.vm().cast()) }.map_err(|e| format!("vm:{e}"))?;
    let mut env = vm
        .attach_current_thread()
        .map_err(|e| format!("attach:{e}"))?;
    let context = unsafe { JObject::from_raw(ctx.context().cast()) };

    let mgr = match env
        .call_static_method(
            "android/appwidget/AppWidgetManager",
            "getInstance",
            "(Landroid/content/Context;)Landroid/appwidget/AppWidgetManager;",
            &[JValue::Object(&context)],
        )
        .and_then(|v| v.l())
    {
        Ok(m) => m,
        Err(e) => {
            let _ = env.exception_clear();
            return Err(format!("getInstance:{e}"));
        }
    };

    let supported = match env
        .call_method(&mgr, "isRequestPinAppWidgetSupported", "()Z", &[])
        .and_then(|v| v.z())
    {
        Ok(v) => v,
        Err(e) => {
            let _ = env.exception_clear();
            return Err(format!("supported:{e}"));
        }
    };
    if !supported {
        return Err("当前桌面不支持一键添加,请从微件列表手动拖入".to_string());
    }

    let name = match env.new_string(provider_class) {
        Ok(s) => s,
        Err(e) => {
            let _ = env.exception_clear();
            return Err(format!("str:{e}"));
        }
    };
    let name_obj = JObject::from(name);
    let cn = match env.new_object(
        "android/content/ComponentName",
        "(Landroid/content/Context;Ljava/lang/String;)V",
        &[JValue::Object(&context), JValue::Object(&name_obj)],
    ) {
        Ok(o) => o,
        Err(e) => {
            let _ = env.exception_clear();
            return Err(format!("componentName:{e}"));
        }
    };

    let ok = match env
        .call_method(
            &mgr,
            "requestPinAppWidget",
            "(Landroid/content/ComponentName;Landroid/os/Bundle;Landroid/app/PendingIntent;)Z",
            &[
                JValue::Object(&cn),
                JValue::Object(&JObject::null()),
                JValue::Object(&JObject::null()),
            ],
        )
        .and_then(|v| v.z())
    {
        Ok(v) => v,
        Err(e) => {
            let _ = env.exception_clear();
            return Err(format!("requestPin:{e}"));
        }
    };
    Ok(ok)
}

#[cfg(target_os = "android")]
#[tauri::command]
pub fn request_pin_widget() -> Result<bool, String> {
    request_pin_widget_provider("app.usagedashboard.UsageWidgetProvider")
}

#[cfg(target_os = "android")]
#[tauri::command]
pub fn request_pin_double_widget() -> Result<bool, String> {
    request_pin_widget_provider("app.usagedashboard.UsageDoubleWidgetProvider")
}

#[cfg(not(target_os = "android"))]
#[tauri::command]
pub fn request_pin_widget() -> Result<bool, String> {
    Err("仅 Android 支持添加主屏小组件".to_string())
}

#[cfg(not(target_os = "android"))]
#[tauri::command]
pub fn request_pin_double_widget() -> Result<bool, String> {
    Err("仅 Android 支持添加主屏小组件".to_string())
}

// 启用时首次必填密钥，后续可留空沿用已保存的密钥。
#[tauri::command]
pub async fn set_relay_config(
    app: AppHandle,
    state: State<'_, AppState>,
    url: String,
    secret: String,
    enabled: bool,
) -> Result<(), String> {
    if !enabled {
        state.disable_relay().await?;
        let _ = app.emit("config-updated", ());
        // 切换模式后的首刷不能与尚未结束的中转刷新合并。
        state.refresh_direct(&app).await;
        return Ok(());
    }
    let secret = if secret.trim().is_empty() {
        state.config.lock().unwrap().relay.as_ref().map(|r| r.secret.clone()).unwrap_or_default()
    } else { secret };
    let relay = crate::pairing::validate_relay(&url, &secret)?;
    finish_pairing(&app, &state, relay).await
}

#[tauri::command]
pub async fn pair_relay(
    app: AppHandle,
    state: State<'_, AppState>,
    code: String,
) -> Result<(), String> {
    let relay = crate::pairing::parse_code(&code)?;
    finish_pairing(&app, &state, relay).await
}

async fn finish_pairing(
    app: &AppHandle,
    state: &AppState,
    relay: crate::models::RelayConfig,
) -> Result<(), String> {
    let _operation = state.relay_operation.lock().await;
    let payload = crate::pairing::connect(state, relay).await?;
    if state.apply_relay_payload(payload.clone()) {
        crate::cache::write_relay_payload(&payload);
        let lu = payload
            .ts
            .as_deref()
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.with_timezone(&chrono::Utc))
            .unwrap_or_else(chrono::Utc::now);
        *state.last_updated.lock().unwrap() = Some(lu);
        #[cfg(not(mobile))]
        {
            let pending = state.evaluate_relay_alerts(&payload.services, true);
            for (title, body) in pending {
                let _ = app
                    .notification()
                    .builder()
                    .title(title)
                    .body(body)
                    .show();
            }
        }
    }
    #[cfg(mobile)]
    {
        let snaps = state.snapshots();
        let lu = *state.last_updated.lock().unwrap();
        let routing = state.routing();
        crate::widget::write_snapshot(&snaps, lu, routing.as_ref());
    }
    let _ = app.emit("config-updated", ());
    let _ = app.emit("usage-updated", ());
    Ok(())
}

// 前端据此切换移动端布局(隐藏 quit、安全区 padding)。
// cfg!(mobile) 由 tauri-build 注入,Android/iOS 为 true,桌面为 false。
#[tauri::command]
pub fn is_mobile() -> bool {
    cfg!(mobile)
}

#[tauri::command]
pub fn quit(app: AppHandle) {
    app.exit(0);
}
