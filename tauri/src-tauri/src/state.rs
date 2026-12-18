// 应用运行态:状态表、刷新编排、配置变更与告警冷却。
// 行为对齐 Sources/UsageBar/UsageStore.swift(refresh / apply / rebuildStates / updateAlerts)。
//
// 关键约束:
// - apply_outcome / evaluate_relay_alerts 只负责"更新状态 + 写缓存 + 评估告警(返回应触发的通知)",
//   不依赖 AppHandle,以便单测(无 Tauri 运行时)。通知/事件/托盘由 refresh 在持有 AppHandle 时处理。
// - refresh 中绝不跨 .await 持有 Mutex guard:先锁取配置克隆 → 放锁 → 并发取数 → 逐个回锁 apply。

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use chrono::{DateTime, Utc};
use serde::{de, Deserialize, Deserializer, Serialize};
use tauri::{AppHandle, Emitter};
#[cfg(not(mobile))]
use tauri_plugin_notification::NotificationExt;
use tokio::sync::Notify;

use crate::alerts;
use crate::cache;
use crate::config_store;
use crate::fetchers;
use crate::models::{
    AppConfig, FetcherKind, RelayConfig, RoutingSnapshot, ServiceConfig, Usage, UsageAlertRule,
};

// 单个服务的运行态。带内部 `kind` tag 供前端区分。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ServiceStatus {
    Loading,
    // 注意:enum 的 rename_all 只改变体名,不改结构变体内的字段。
    // 这些字段必须显式 rename 成 camelCase,否则前端读到的是 undefined
    // (历史 bug:fetched_at 序列化为 snake_case → hm(undefined) 抛错 → 渲染中断)。
    Ok {
        usage: Usage,
        #[serde(rename = "fetchedAt")]
        fetched_at: DateTime<Utc>,
    },
    Stale {
        usage: Usage,
        #[serde(rename = "cachedAt")]
        cached_at: Option<DateTime<Utc>>,
        error: String,
    },
    Error {
        message: String,
    },
}

// 前端列表项:配置 + 状态。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServiceSnapshot {
    pub config: ServiceConfig,
    pub status: ServiceStatus,
    #[serde(default)]
    pub is_current_account: bool,
}

// 隔离单条异常服务:单条结构不合规跳过,不连坐整包;若非空数组全部解析失败则报错防空覆盖。
fn deserialize_services_resilient<'de, D>(
    deserializer: D,
) -> Result<Vec<ServiceSnapshot>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw = Vec::<serde_json::Value>::deserialize(deserializer)?;
    if raw.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::with_capacity(raw.len());
    for item in raw {
        if let Ok(snap) = serde_json::from_value::<ServiceSnapshot>(item) {
            out.push(snap);
        }
    }
    if out.is_empty() {
        return Err(de::Error::custom("relay services payload contained no valid entries"));
    }
    Ok(out)
}

// 隔离可选顶层 routing 字段异常:结构损坏时回退 None,绝不连坐 services。
fn deserialize_routing_resilient<'de, D>(
    deserializer: D,
) -> Result<Option<RoutingSnapshot>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw = Option::<serde_json::Value>::deserialize(deserializer)?;
    match raw {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => Ok(serde_json::from_value::<RoutingSnapshot>(v).ok()),
    }
}

// 隔离可选顶层 config 字段异常:结构损坏时回退 None,绝不连坐 services。
fn deserialize_config_resilient<'de, D>(
    deserializer: D,
) -> Result<Option<RelayDisplayConfig>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw = Option::<serde_json::Value>::deserialize(deserializer)?;
    match raw {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => Ok(serde_json::from_value::<RelayDisplayConfig>(v).ok()),
    }
}

fn default_relay_refresh_seconds() -> i64 {
    300
}

// relay 下发的可选展示配置(仅跨设备同步展示/告警设置,不含桌面凭据路径)。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayDisplayConfig {
    #[serde(default = "default_relay_refresh_seconds")]
    pub refresh_seconds: i64,
    #[serde(default)]
    pub alerts: crate::models::UsageAlertConfig,
    #[serde(default)]
    pub services: Vec<ServiceConfig>,
}

// relay 模式下从 Mac 拉取的中转快照(契约 JSON 顶层结构)。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayPayload {
    #[serde(default)]
    pub ts: Option<String>,
    #[serde(default, deserialize_with = "deserialize_services_resilient")]
    pub services: Vec<ServiceSnapshot>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_config_resilient"
    )]
    pub config: Option<RelayDisplayConfig>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_routing_resilient"
    )]
    pub routing: Option<RoutingSnapshot>,
}

pub struct AppState {
    pub config: Mutex<AppConfig>,
    pub relay_operation: tokio::sync::Mutex<()>,
    pub statuses: Mutex<HashMap<String, ServiceStatus>>,
    pub last_alert_at: Mutex<HashMap<String, DateTime<Utc>>>,
    pub active_alert_keys: Mutex<HashMap<String, HashSet<String>>>,
    pub last_updated: Mutex<Option<DateTime<Utc>>>,
    pub relay_snapshots: Mutex<Option<Vec<ServiceSnapshot>>>,
    pub routing: Mutex<Option<RoutingSnapshot>>,
    refresh_in_flight: AtomicBool,
    refresh_done: Notify,
}

impl AppState {
    pub fn new(config: AppConfig) -> Self {
        // 启动时用缓存预填,避免空白(对齐 Swift init)。
        let mut statuses = HashMap::new();
        for cfg in config.services.iter().filter(|c| c.enabled) {
            if let Some(cached) = cache::read(&cfg.id) {
                statuses.insert(
                    cfg.id.clone(),
                    ServiceStatus::Stale {
                        usage: cached.usage,
                        cached_at: cached.ts,
                        error: "加载中…".to_string(),
                    },
                );
            } else {
                statuses.insert(cfg.id.clone(), ServiceStatus::Loading);
            }
        }
        let state = AppState {
            config: Mutex::new(config),
            relay_operation: tokio::sync::Mutex::new(()),
            statuses: Mutex::new(statuses),
            last_alert_at: Mutex::new(HashMap::new()),
            active_alert_keys: Mutex::new(HashMap::new()),
            last_updated: Mutex::new(None),
            relay_snapshots: Mutex::new(None),
            routing: Mutex::new(None),
            refresh_in_flight: AtomicBool::new(false),
            refresh_done: Notify::new(),
        };
        state.hydrate_relay_cache();
        state
    }

    // 中转模式冷启预热:从上次原子持久化的 relay-payload.json 恢复离线快照与路由状态。
    pub fn hydrate_relay_cache(&self) {
        if !self.relay_enabled() {
            return;
        }
        let Some(mut payload) = cache::read_relay_payload() else {
            return;
        };
        if !payload.services.is_empty() {
            for svc in &mut payload.services {
                if let ServiceStatus::Ok { usage, fetched_at } = &svc.status {
                    svc.status = ServiceStatus::Stale {
                        usage: usage.clone(),
                        cached_at: Some(*fetched_at),
                        error: "加载中…".to_string(),
                    };
                }
            }
            *self.relay_snapshots.lock().unwrap() = Some(payload.services);
        }
        if payload.routing.is_some() {
            *self.routing.lock().unwrap() = payload.routing;
        }
        if let Some(lu) = payload
            .ts
            .as_deref()
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.with_timezone(&Utc))
        {
            *self.last_updated.lock().unwrap() = Some(lu);
        }
    }

    // relay 模式是否启用。
    fn relay_enabled(&self) -> bool {
        self.config
            .lock()
            .unwrap()
            .relay
            .as_ref()
            .map(|r| r.enabled)
            .unwrap_or(false)
    }

    pub fn routing(&self) -> Option<RoutingSnapshot> {
        self.routing.lock().unwrap().clone()
    }

    pub async fn disable_relay(&self) -> Result<(), String> {
        let _operation = self.relay_operation.lock().await;
        {
            let mut config = self.config.lock().unwrap();
            let mut next = config.clone();
            if let Some(relay) = &mut next.relay {
                relay.enabled = false;
            }
            config_store::save(&next).map_err(|e| format!("配置保存失败:{e}"))?;
            *config = next;
        }
        *self.relay_snapshots.lock().unwrap() = None;
        *self.routing.lock().unwrap() = None;
        self.rebuild_states();
        Ok(())
    }

    // 将中转快照写入 relay_snapshots(保留既有签名兼容单测)。
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn apply_relay(&self, services: Vec<ServiceSnapshot>) {
        if !services.is_empty() {
            *self.relay_snapshots.lock().unwrap() = Some(services);
        }
    }

    // 应用完整中转载荷:
    // - 当 payload.config.is_none() && payload.services.is_empty() 时,拒绝覆盖已有 config.services 与快照;
    // - 支持可选顶层 routing 更新。
    pub fn apply_relay_payload(&self, payload: RelayPayload) -> bool {
        if payload.config.is_none() && payload.services.is_empty() {
            if let Some(routing) = payload.routing {
                *self.routing.lock().unwrap() = Some(routing);
            }
            return false;
        }
        if let Some(remote_cfg) = payload.config {
            if !remote_cfg.services.is_empty() {
                let mut cfg = self.config.lock().unwrap();
                cfg.services = remote_cfg.services;
            }
        }
        if !payload.services.is_empty() {
            *self.relay_snapshots.lock().unwrap() = Some(payload.services);
        }
        *self.routing.lock().unwrap() = payload.routing;
        true
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub fn mark_relay_stale(&self) {
        self.mark_relay_stale_with_error("中转刷新失败，显示上次数据");
    }

    pub fn mark_relay_stale_with_error(&self, message: &str) {
        if let Some(services) = self.relay_snapshots.lock().unwrap().as_mut() {
            for service in services {
                match &mut service.status {
                    ServiceStatus::Ok { usage, fetched_at } => {
                        service.status = ServiceStatus::Stale {
                            usage: usage.clone(),
                            cached_at: Some(*fetched_at),
                            error: message.to_string(),
                        };
                    }
                    ServiceStatus::Stale { error, .. } => {
                        *error = message.to_string();
                    }
                    _ => {}
                }
            }
        }
    }

    fn set_enabled_errors(&self, message: &str) {
        let config = self.config.lock().unwrap();
        let mut statuses = self.statuses.lock().unwrap();
        statuses.clear();
        for cfg in config.services.iter().filter(|c| c.enabled) {
            statuses.insert(
                cfg.id.clone(),
                ServiceStatus::Error {
                    message: message.to_string(),
                },
            );
        }
    }

    // 按 config 顺序、仅 enabled 输出快照;状态缺失时用 cache→Stale("加载中…") 或 Loading。
    pub fn snapshots(&self) -> Vec<ServiceSnapshot> {
        // relay 模式:若已有中转快照直接返回,跳过本地取数结果。
        if self.relay_enabled() {
            if let Some(s) = self.relay_snapshots.lock().unwrap().clone() {
                return s;
            }
        }
        let config = self.config.lock().unwrap();
        let statuses = self.statuses.lock().unwrap();
        config
            .services
            .iter()
            .filter(|c| c.enabled)
            .map(|cfg| {
                let status = match statuses.get(&cfg.id) {
                    Some(s) => s.clone(),
                    None => match cache::read(&cfg.id) {
                        Some(cached) => ServiceStatus::Stale {
                            usage: cached.usage,
                            cached_at: cached.ts,
                            error: "加载中…".to_string(),
                        },
                        None => ServiceStatus::Loading,
                    },
                };
                ServiceSnapshot {
                    is_current_account: false,
                    config: cfg.clone(),
                    status,
                }
            })
            .collect()
    }

    // 托盘徽标据此计数切换告警图标(lib.rs 的 usage-updated 监听器消费)。
    #[cfg(desktop)]
    pub fn active_alert_count(&self) -> usize {
        self.active_alert_keys
            .lock()
            .unwrap()
            .values()
            .map(|s| s.len())
            .sum()
    }

    // 更新单个服务状态 + 写缓存 + 评估告警。
    // 返回应触发的通知(标题, 正文)列表;不依赖 AppHandle，便于单测。
    // 冷却在此处理:`now - last < max(60, cooldown)` 则跳过通知,但仍计入 active_keys(对齐 Swift)。
    #[cfg(not(mobile))]
    pub fn apply_outcome(
        &self,
        id: &str,
        outcome: Result<Usage, String>,
    ) -> Vec<(String, String)> {
        match outcome {
            Ok(usage) => {
                cache::write(&usage, id);
                let pending = self.evaluate_alerts(id, &usage, true);
                let mut statuses = self.statuses.lock().unwrap();
                statuses.insert(
                    id.to_string(),
                    ServiceStatus::Ok {
                        usage,
                        fetched_at: Utc::now(),
                    },
                );
                pending
            }
            Err(msg) => {
                let status = match cache::read(id) {
                    Some(cached) => ServiceStatus::Stale {
                        usage: cached.usage,
                        cached_at: cached.ts,
                        error: msg,
                    },
                    None => ServiceStatus::Error { message: msg },
                };
                self.statuses.lock().unwrap().insert(id.to_string(), status);
                Vec::new()
            }
        }
    }

    fn evaluate_service_alerts(
        &self,
        service: &ServiceConfig,
        usage: &Usage,
        send_notifications: bool,
    ) -> Vec<(String, String)> {
        let alerts = self.config.lock().unwrap().alerts.clone();
        let now = Utc::now();
        let result = alerts::evaluate(service, usage, &alerts, now);

        // active_keys 始终更新(无论冷却)。
        self.active_alert_keys
            .lock()
            .unwrap()
            .insert(service.id.clone(), result.active_keys.iter().cloned().collect());

        if !send_notifications {
            return Vec::new();
        }

        let cooldown = alerts.cooldown_seconds.max(60);
        let mut last_alert_at = self.last_alert_at.lock().unwrap();
        let mut pending = Vec::new();
        for fire in result.fires {
            if let Some(last) = last_alert_at.get(&fire.key) {
                if (now - *last).num_seconds() < cooldown {
                    continue;
                }
            }
            last_alert_at.insert(fire.key.clone(), now);
            pending.push((fire.title, fire.body));
        }
        pending
    }

    // 评估某服务告警:更新 active_alert_keys,处理冷却,返回应发送的通知。
    // send_notifications=false 时只刷新 active_keys(用于配置变更后的重算)。
    fn evaluate_alerts(
        &self,
        id: &str,
        usage: &Usage,
        send_notifications: bool,
    ) -> Vec<(String, String)> {
        let service = {
            let config = self.config.lock().unwrap();
            config.services.iter().find(|c| c.id == id).cloned()
        };
        let Some(service) = service else {
            return Vec::new();
        };
        self.evaluate_service_alerts(&service, usage, send_notifications)
    }

    // 中转模式下评估桌面告警(多账号 Codex 仅对 isCurrentAccount 生效,对齐 macOS)。
    pub fn evaluate_relay_alerts(
        &self,
        services: &[ServiceSnapshot],
        send_notifications: bool,
    ) -> Vec<(String, String)> {
        if !self.config.lock().unwrap().alerts.enabled {
            self.active_alert_keys.lock().unwrap().clear();
            return Vec::new();
        }
        let present_ids: HashSet<String> = services.iter().map(|s| s.config.id.clone()).collect();
        self.active_alert_keys
            .lock()
            .unwrap()
            .retain(|sid, _| present_ids.contains(sid));

        let has_current_codex = services
            .iter()
            .any(|s| s.config.fetcher == FetcherKind::CodexWham && s.is_current_account);

        let mut pending = Vec::new();
        for snap in services {
            if has_current_codex
                && snap.config.fetcher == FetcherKind::CodexWham
                && !snap.is_current_account
            {
                self.active_alert_keys
                    .lock()
                    .unwrap()
                    .insert(snap.config.id.clone(), HashSet::new());
                continue;
            }
            match &snap.status {
                ServiceStatus::Ok { usage, .. } => {
                    pending.extend(self.evaluate_service_alerts(
                        &snap.config,
                        usage,
                        send_notifications,
                    ));
                }
                ServiceStatus::Stale { usage, .. } => {
                    self.evaluate_service_alerts(&snap.config, usage, false);
                }
                ServiceStatus::Loading | ServiceStatus::Error { .. } => {
                    self.active_alert_keys
                        .lock()
                        .unwrap()
                        .insert(snap.config.id.clone(), HashSet::new());
                }
            }
        }
        pending
    }

    // Single-flight 并发防抖:同一时刻仅执行 1 次真实刷新,并发调用方等待本轮完成后返回。
    async fn run_single_flight<F, Fut>(&self, work: F)
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = ()>,
    {
        let notified = self.refresh_done.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if self
            .refresh_in_flight
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            struct ResetGuard<'a>(&'a AtomicBool, &'a Notify);
            impl Drop for ResetGuard<'_> {
                fn drop(&mut self) {
                    self.0.store(false, Ordering::Release);
                    self.1.notify_waiters();
                }
            }
            let _guard = ResetGuard(&self.refresh_in_flight, &self.refresh_done);
            work().await;
            return;
        }
        notified.await;
    }

    // 中转模式单次拉取核心逻辑(无 AppHandle 依赖,便于 single-flight 与 401/离线单测)。
    // 返回 (待发桌面告警列表, 是否同步更新了本地展示配置)。
    pub async fn refresh_relay_once(&self, relay: &RelayConfig) -> (Vec<(String, String)>, bool) {
        #[allow(unused_mut)]
        let mut pending = Vec::new();
        let mut config_changed = false;
        #[cfg(not(mobile))]
        let pending_ref = &mut pending;
        let config_changed_ref = &mut config_changed;
        self.run_single_flight(|| async move {
            let _operation = self.relay_operation.lock().await;
            if !self.relay_enabled() {
                return;
            }
            match fetchers::fetch_relay(relay).await {
                Ok(payload) => {
                    // 若拉取期间用户已重新配对新中转地址/密钥,丢弃过期响应。
                    {
                        let current_relay = self.config.lock().unwrap().relay.clone();
                        if current_relay.as_ref() != Some(relay) {
                            return;
                        }
                    }
                    if payload.config.is_none() && payload.services.is_empty() {
                        if let Some(routing) = payload.routing {
                            *self.routing.lock().unwrap() = Some(routing);
                        }
                        self.mark_relay_stale_with_error("中转返回空服务列表，保留上次数据");
                        return;
                    }
                    // 融合十月配对展示配置同步(merged_config 已内置空 services 防覆写保护)。
                    {
                        let mut config = self.config.lock().unwrap();
                        if config.relay.as_ref() != Some(relay) {
                            return;
                        }
                        let next = crate::pairing::merged_config(&config, relay.clone(), &payload);
                        if *config != next && config_store::save(&next).is_ok() {
                            *config = next;
                            *config_changed_ref = true;
                        }
                    }
                    if !payload.services.is_empty() {
                        *self.relay_snapshots.lock().unwrap() = Some(payload.services.clone());
                    }
                    *self.routing.lock().unwrap() = payload.routing.clone();
                    cache::write_relay_payload(&payload);
                    let lu = payload
                        .ts
                        .as_deref()
                        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                        .map(|dt| dt.with_timezone(&Utc))
                        .unwrap_or_else(Utc::now);
                    *self.last_updated.lock().unwrap() = Some(lu);
                    #[cfg(not(mobile))]
                    {
                        *pending_ref = self.evaluate_relay_alerts(&payload.services, true);
                    }
                }
                Err(e) => {
                    // 保留真实错误(含 HTTP 401 密钥失效),同时不覆写上次有效数据与更新时间。
                    self.mark_relay_stale_with_error(&e);
                    if self.relay_snapshots.lock().unwrap().is_none() {
                        self.set_enabled_errors(&e);
                    }
                }
            }
        })
        .await;
        (pending, config_changed)
    }

    // 全量刷新:带 single-flight 防并发重复请求;对中转/直连分别处理并 emit("usage-updated")。
    pub async fn refresh(&self, app: &AppHandle) {
        // 中转模式:从 Mac 拉快照,跳过本地取数。
        let relay = self.config.lock().unwrap().relay.clone();
        if let Some(r) = relay.filter(|r| r.enabled) {
            let (pending, config_changed) = self.refresh_relay_once(&r).await;
            if config_changed {
                let _ = app.emit("config-updated", ());
            }
            #[cfg(not(mobile))]
            for (title, body) in pending {
                let _ = app
                    .notification()
                    .builder()
                    .title(title)
                    .body(body)
                    .show();
            }
            #[cfg(mobile)]
            {
                let _ = pending;
                let snaps = self.snapshots();
                let lu = *self.last_updated.lock().unwrap();
                let routing = self.routing();
                crate::widget::write_snapshot(&snaps, lu, routing.as_ref());
            }
            let _ = app.emit("usage-updated", ());
            return;
        }

        self.run_single_flight(|| self.refresh_direct(app)).await;
    }

    pub async fn refresh_direct(&self, app: &AppHandle) {
        let _operation = self.relay_operation.lock().await;
        if self.relay_enabled() {
            return;
        }
        #[cfg(mobile)]
        {
            self.set_enabled_errors("请先配置手机中转");
            *self.last_updated.lock().unwrap() = None;
            let snaps = self.snapshots();
            let routing = self.routing();
            crate::widget::write_snapshot(&snaps, None, routing.as_ref());
            let _ = app.emit("usage-updated", ());
            return;
        }

        #[cfg(not(mobile))]
        {
            // 1) 锁取需要的 enabled 配置克隆,随即放锁。
            let services = {
                let config = self.config.lock().unwrap();
                config
                    .services
                    .iter()
                    .filter(|c| c.enabled)
                    .cloned()
                    .collect::<Vec<_>>()
            };

            // 2) 并发取数:各服务独立,一个失败不影响其他。
            let mut set = tokio::task::JoinSet::new();
            for cfg in services {
                set.spawn(async move {
                    let outcome = fetchers::fetch_service(&cfg).await;
                    (cfg.id, outcome)
                });
            }

            // 3) 逐个回锁 apply,收集待发通知。
            let mut pending: Vec<(String, String)> = Vec::new();
            while let Some(res) = set.join_next().await {
                if let Ok((id, outcome)) = res {
                    pending.extend(self.apply_outcome(&id, outcome));
                }
            }

            // 4) 发送通知(在持有 AppHandle 时)。
            for (title, body) in pending {
                let _ = app
                    .notification()
                    .builder()
                    .title(title)
                    .body(body)
                    .show();
            }

            *self.last_updated.lock().unwrap() = Some(Utc::now());

            let _ = app.emit("usage-updated", ());
        }
    }

    // 配置变更后:重建状态表(保留已有状态,缺失补 cache/Loading)+ 清理失效服务的告警键。
    // 对齐 Swift rebuildStates。
    pub fn rebuild_states(&self) {
        let config = self.config.lock().unwrap();
        let enabled_ids: HashSet<String> = config
            .services
            .iter()
            .filter(|c| c.enabled)
            .map(|c| c.id.clone())
            .collect();

        let mut statuses = self.statuses.lock().unwrap();
        let mut next: HashMap<String, ServiceStatus> = HashMap::new();
        for cfg in config.services.iter().filter(|c| c.enabled) {
            if let Some(existing) = statuses.get(&cfg.id) {
                next.insert(cfg.id.clone(), existing.clone());
            } else if let Some(cached) = cache::read(&cfg.id) {
                next.insert(
                    cfg.id.clone(),
                    ServiceStatus::Stale {
                        usage: cached.usage,
                        cached_at: cached.ts,
                        error: "加载中…".to_string(),
                    },
                );
            } else {
                next.insert(cfg.id.clone(), ServiceStatus::Loading);
            }
        }
        *statuses = next;
        drop(statuses);
        drop(config);

        if !self.relay_enabled() {
            // 清理已失效服务的活跃告警键。
            self.active_alert_keys
                .lock()
                .unwrap()
                .retain(|sid, _| enabled_ids.contains(sid));
        }
    }

    // 在当前已知用量上重算活跃告警(不发通知)。用于告警相关配置变更后(对齐 Swift refreshActiveAlertsFromCurrentStates)。
    pub fn refresh_active_alerts(&self) {
        let alerts_enabled = self.config.lock().unwrap().alerts.enabled;
        if !alerts_enabled {
            self.active_alert_keys.lock().unwrap().clear();
            return;
        }
        if self.relay_enabled() {
            if let Some(snaps) = self.relay_snapshots.lock().unwrap().clone() {
                self.evaluate_relay_alerts(&snaps, false);
                return;
            }
        }
        // 收集 (id, usage) 供重算,避免在评估时持有 statuses 锁。
        let snapshots: Vec<(String, Option<Usage>)> = {
            let statuses = self.statuses.lock().unwrap();
            statuses
                .iter()
                .map(|(id, status)| {
                    let usage = match status {
                        ServiceStatus::Ok { usage, .. }
                        | ServiceStatus::Stale { usage, .. } => Some(usage.clone()),
                        ServiceStatus::Loading | ServiceStatus::Error { .. } => None,
                    };
                    (id.clone(), usage)
                })
                .collect()
        };
        for (id, usage) in snapshots {
            match usage {
                Some(u) => {
                    self.evaluate_alerts(&id, &u, false);
                }
                None => {
                    self.active_alert_keys
                        .lock()
                        .unwrap()
                        .insert(id, HashSet::new());
                }
            }
        }
    }

    // 更新指定窗口告警阈值(供命令层与单测复用,严格校验 is_finite)。
    pub fn set_window_alert_threshold(&self, window: &str, percent: f64) -> Result<(), String> {
        if !percent.is_finite() {
            return Err("告警阈值必须为有效数字".to_string());
        }
        let clamped = percent.clamp(0.0, 100.0);
        let mut cfg = self.config.lock().unwrap();
        match window {
            "fiveHour" => {
                cfg.alerts.five_hour.threshold = clamped;
                cfg.alerts.minimum_usage_percent = clamped;
            }
            "weekly" => {
                cfg.alerts.weekly.threshold = clamped;
            }
            other => return Err(format!("未知告警窗口:{}", other)),
        }
        Ok(())
    }

    pub fn set_window_alert_rule(&self, window: &str, rule: UsageAlertRule) -> Result<(), String> {
        let mut cfg = self.config.lock().unwrap();
        match window {
            "fiveHour" => {
                cfg.alerts.five_hour.rule = rule;
                cfg.alerts.rule = rule;
            }
            "weekly" => {
                cfg.alerts.weekly.rule = rule;
            }
            other => return Err(format!("未知告警窗口:{}", other)),
        }
        Ok(())
    }

    pub fn set_window_alert_enabled(&self, window: &str, enabled: bool) -> Result<(), String> {
        let mut cfg = self.config.lock().unwrap();
        match window {
            "fiveHour" => cfg.alerts.five_hour.enabled = enabled,
            "weekly" => cfg.alerts.weekly.enabled = enabled,
            other => return Err(format!("未知告警窗口:{}", other)),
        }
        Ok(())
    }

    // 持久化当前配置。
    pub fn save_config(&self) -> Result<(), String> {
        let config = self.config.lock().unwrap();
        config_store::save(&config).map_err(|e| format!("配置保存失败:{}", e))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Duration;
    use serial_test::serial;
    use std::sync::Arc;
    use wiremock::matchers::{method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    #[test]
    #[serial]
    fn deserialize_relay_payload() {
        let json = r##"{"ts":"2026-06-25T05:56:00Z","services":[
          {"config":{"id":"claude","title":"Claude","accent":"#D97757","category":"subscription","fetcher":"claudeOauth","credentialFile":null,"enabled":true,
            "display":{"plan":true,"fiveHour":true,"weekly":true,"resetCountdown":true,"updatedAt":true,"balance":true,"used":true,"requestCount":true,"models":true}},
           "status":{"kind":"ok","usage":{"plan":null,"windows":[{"label":"周","pct":35,"resetAt":null}],"balance":null},"fetchedAt":"2026-06-25T05:56:00Z"}}]}"##;
        let p: RelayPayload = serde_json::from_str(json).unwrap();
        assert_eq!(p.services.len(), 1);
        assert!(p.routing.is_none());
        match &p.services[0].status {
            ServiceStatus::Ok { usage, .. } => assert_eq!(usage.windows[0].pct, 35.0),
            _ => panic!("expected ok"),
        }
    }

    #[test]
    #[serial]
    fn relay_payload_isolates_bad_routing_and_bad_service_entry() {
        let json = r##"{"ts":"2030-01-01T00:00:00Z",
          "routing":"corrupt-not-an-object",
          "services":[
            {"broken":"entry"},
            {"config":{"id":"antigravity-gemini","title":"Gemini","accent":"#669DF6","category":"subscription","fetcher":"futureFetcher"},
             "status":{"kind":"ok","usage":{"plan":"AGY · Neon/Carbon","windows":[{"label":"5 小时","pct":0,"resetAt":null},{"label":"周","pct":12,"resetAt":"2030-01-05T00:00:00Z"}]},"fetchedAt":"2030-01-01T00:00:00Z"}}
          ]}"##;
        let p: RelayPayload = serde_json::from_str(json).unwrap();
        assert!(p.routing.is_none());
        assert_eq!(p.services.len(), 1);
        assert_eq!(p.services[0].config.id, "antigravity-gemini");
        assert_eq!(p.services[0].config.fetcher, FetcherKind::Unsupported);
    }

    #[test]
    #[serial]
    fn empty_relay_payload_without_config_refuses_to_overwrite_services() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let st = AppState::new(AppConfig::default());
        let initial_len = st.config.lock().unwrap().services.len();
        assert_eq!(initial_len, 3);

        let existing: RelayPayload =
            serde_json::from_str(include_str!("../tests/fixtures/mac-relay.json")).unwrap();
        assert!(st.apply_relay_payload(existing));
        let prev_count = st.relay_snapshots.lock().unwrap().as_ref().unwrap().len();

        let empty = RelayPayload {
            ts: Some("2030-01-02T00:00:00Z".into()),
            services: vec![],
            config: None,
            routing: None,
        };
        assert!(!st.apply_relay_payload(empty));
        assert_eq!(st.config.lock().unwrap().services.len(), initial_len);
        assert_eq!(
            st.relay_snapshots.lock().unwrap().as_ref().unwrap().len(),
            prev_count
        );
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn failure_falls_back_to_cache_as_stale() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let st = AppState::new(crate::models::AppConfig::default());
        // 预置缓存
        let u = crate::models::Usage {
            api_info: None,
            reset_credits: None, codex_credits: None,
            plan: Some("Pro".into()),
            windows: vec![crate::models::UsageWindow {
                label: "周".into(),
                pct: 10.0,
                reset_at: None,
            }],
            balance: None,
        };
        crate::cache::write(&u, "claude");
        st.apply_outcome("claude", Err("boom".into()));
        let s = st.statuses.lock().unwrap();
        match s.get("claude").unwrap() {
            ServiceStatus::Stale { error, .. } => assert_eq!(error, "boom"),
            _ => panic!("expected stale"),
        }
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn failure_without_cache_is_error() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let st = AppState::new(crate::models::AppConfig::default());
        st.apply_outcome("codex", Err("nope".into()));
        let s = st.statuses.lock().unwrap();
        assert!(matches!(s.get("codex").unwrap(), ServiceStatus::Error { .. }));
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn rejects_non_finite_alert_thresholds() {
        let st = AppState::new(AppConfig::default());
        assert!(st.set_window_alert_threshold("fiveHour", f64::NAN).is_err());
        assert!(st.set_window_alert_threshold("weekly", f64::INFINITY).is_err());
        assert!(st.set_window_alert_threshold("unknown", 50.0).is_err());
        st.set_window_alert_threshold("weekly", 88.0).unwrap();
        assert_eq!(st.config.lock().unwrap().alerts.weekly.threshold, 88.0);
        assert_eq!(st.config.lock().unwrap().alerts.five_hour.threshold, 60.0);
    }

    #[tokio::test]
    #[serial]
    async fn disabling_relay_survives_in_flight_and_queued_refreshes() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/usage"))
            .respond_with(ResponseTemplate::new(200).set_body_raw(
                include_str!("../tests/fixtures/mac-relay.json"),
                "application/json",
            ))
            .expect(1)
            .mount(&server)
            .await;
        let mut relay = crate::pairing::validate_relay(&server.uri(), "test").unwrap();
        let mut config = AppConfig::default();
        config.relay = Some(relay.clone());
        config.proxy_url = Some("http://127.0.0.1:7897".into());
        let state = AppState::new(config);

        let (_, disabled) = tokio::join!(biased; state.refresh_relay_once(&relay), state.disable_relay());
        disabled.unwrap();
        state.refresh_relay_once(&relay).await;
        assert!(!state.relay_enabled());
        assert!(state.routing().is_none());
        assert!(state.relay_snapshots.lock().unwrap().is_none());
        let saved = config_store::load();
        relay.enabled = false;
        assert_eq!(saved.relay, Some(relay));
        assert_eq!(saved.proxy_url.as_deref(), Some("http://127.0.0.1:7897"));
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[tokio::test]
    #[serial]
    async fn relay_persists_offline_cache_preserves_401_and_deduplicates_single_flight() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());

        let server = MockServer::start().await;
        let fixture = include_str!("../tests/fixtures/mac-relay.json");
        Mock::given(method("GET"))
            .and(path("/usage"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_delay(std::time::Duration::from_millis(80))
                    .set_body_raw(fixture, "application/json"),
            )
            .expect(1)
            .mount(&server)
            .await;

        let relay = RelayConfig {
            url: server.uri(),
            secret: "test-secret".into(),
            enabled: true,
        };
        let mut cfg = AppConfig::default();
        cfg.relay = Some(relay.clone());
        let st = Arc::new(AppState::new(cfg.clone()));

        // 5 并发刷新应合并为恰好 1 次 GET /usage(由 Mock::expect(1) 断言)
        let mut handles = Vec::new();
        for _ in 0..5 {
            let s = st.clone();
            let r = relay.clone();
            handles.push(tokio::spawn(async move { s.refresh_relay_once(&r).await }));
        }
        for h in handles {
            let _ = h.await.unwrap();
        }
        assert!(st.routing().is_some());

        // 离线冷启:重新构造 AppState 应直接从磁盘恢复上次成功中转快照与 routing
        let cold = AppState::new(cfg.clone());
        assert!(cold.routing().is_some());
        let cold_snaps = cold.snapshots();
        assert!(!cold_snaps.is_empty());
        assert!(matches!(cold_snaps[0].status, ServiceStatus::Stale { .. }));

        // 401 真实错误必须保留在 Stale.error 中(不得被通用文案吞掉)
        let bad_server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/usage"))
            .respond_with(ResponseTemplate::new(401).set_body_string("Unauthorized"))
            .mount(&bad_server)
            .await;
        let bad_relay = RelayConfig {
            url: bad_server.uri(),
            secret: "wrong".into(),
            enabled: true,
        };
        cold.refresh_relay_once(&bad_relay).await;
        let after_401 = cold.snapshots();
        match &after_401[0].status {
            ServiceStatus::Stale { error, .. } => assert!(error.contains("密钥无效"), "got {error}"),
            other => panic!("expected stale with 401 message, got {other:?}"),
        }

        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn relay_mode_evaluates_desktop_alerts_for_active_subscription() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let st = AppState::new(AppConfig::default());
        let future = Utc::now() + Duration::hours(24);
        let services = vec![
            ServiceSnapshot {
                config: serde_json::from_value(serde_json::json!({
                    "id": "codex-a",
                    "title": "Codex A",
                    "category": "subscription",
                    "fetcher": "codexWham"
                }))
                .unwrap(),
                is_current_account: true,
                status: ServiceStatus::Ok {
                    fetched_at: Utc::now(),
                    usage: Usage {
                        plan: Some("Plus".into()),
                        windows: vec![crate::models::UsageWindow {
                            label: "周".into(),
                            pct: 92.0,
                            reset_at: Some(future),
                        }],
                        balance: None,
                        api_info: None,
                        reset_credits: None,
                        codex_credits: None,
                    },
                },
            },
            ServiceSnapshot {
                config: serde_json::from_value(serde_json::json!({
                    "id": "codex-b",
                    "title": "Codex B",
                    "category": "subscription",
                    "fetcher": "codexWham"
                }))
                .unwrap(),
                is_current_account: false,
                status: ServiceStatus::Ok {
                    fetched_at: Utc::now(),
                    usage: Usage {
                        plan: Some("Plus".into()),
                        windows: vec![crate::models::UsageWindow {
                            label: "周".into(),
                            pct: 99.0,
                            reset_at: Some(future),
                        }],
                        balance: None,
                        api_info: None,
                        reset_credits: None,
                        codex_credits: None,
                    },
                },
            },
        ];
        let fired = st.evaluate_relay_alerts(&services, true);
        // 仅当前账号 codex-a 触发周告警,非当前账号 codex-b 不误报
        assert_eq!(fired.len(), 1);
        assert!(fired[0].0.contains("Codex A"));
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }
}
