// 数据模型层:由后续任务(配置加载、取数、Tauri 命令、前端)逐步接入。

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

// 计费展示大类:订阅窗口型 vs API 余额/用量型。
// 未知未来枚举值回退 ApiUsage,避免前向契约变化击穿整包反序列化。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BillingCategory {
    Subscription,
    #[serde(other)]
    ApiUsage,
}

// 取数协议。新增渠道时优先复用 newAPI;特殊订阅号再新增具体 fetcher。
// 未知未来 fetcher(如 antigravityLocal / openRouter / 未来新渠道)安全落入 Unsupported。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FetcherKind {
    #[serde(alias = "claudeOAuth")]
    ClaudeOauth,
    CodexWham,
    #[serde(rename = "newAPI")]
    NewApi,
    Deepseek,
    Yicloud,
    Yichuan,
    PhanthyCode,
    #[serde(other)]
    Unsupported,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UsageAlertRule {
    UsageExceedsThresholdOnly,
    #[serde(other)]
    UsageExceedsElapsedWindowPercent,
}

// ---- 配置默认值 ----

fn default_true() -> bool {
    true
}

fn default_minimum_usage_percent() -> f64 {
    60.0
}

fn default_weekly_threshold() -> f64 {
    80.0
}

fn default_alert_rule() -> UsageAlertRule {
    UsageAlertRule::UsageExceedsElapsedWindowPercent
}

fn default_pace_multiplier() -> f64 {
    1.0
}

fn default_cooldown_seconds() -> i64 {
    1800
}

fn default_refresh_seconds() -> i64 {
    300
}

fn default_accent() -> String {
    "#8E8E93".to_string()
}

fn sanitize_percent(value: f64, fallback: f64) -> f64 {
    if value.is_finite() {
        value.clamp(0.0, 100.0)
    } else {
        fallback
    }
}

fn sanitize_pace(value: f64) -> f64 {
    if value.is_finite() && value > 0.0 {
        value
    } else {
        default_pace_multiplier()
    }
}

// 单个窗口的告警配置(阈值 + 规则各自独立,对齐 macOS Models.swift)。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowAlertConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_minimum_usage_percent")]
    pub threshold: f64,
    #[serde(default = "default_alert_rule")]
    pub rule: UsageAlertRule,
    #[serde(default = "default_pace_multiplier")]
    pub pace_multiplier: f64,
}

impl WindowAlertConfig {
    pub fn default_five_hour() -> Self {
        WindowAlertConfig {
            enabled: true,
            threshold: default_minimum_usage_percent(),
            rule: UsageAlertRule::UsageExceedsElapsedWindowPercent,
            pace_multiplier: default_pace_multiplier(),
        }
    }

    pub fn default_weekly() -> Self {
        WindowAlertConfig {
            enabled: true,
            threshold: default_weekly_threshold(),
            rule: UsageAlertRule::UsageExceedsThresholdOnly,
            pace_multiplier: default_pace_multiplier(),
        }
    }

    fn sanitized(mut self, fallback_threshold: f64) -> Self {
        self.threshold = sanitize_percent(self.threshold, fallback_threshold);
        self.pace_multiplier = sanitize_pace(self.pace_multiplier);
        self
    }
}

impl Default for WindowAlertConfig {
    fn default() -> Self {
        Self::default_five_hour()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "RawUsageAlertConfig")]
pub struct UsageAlertConfig {
    pub enabled: bool,
    pub five_hour: WindowAlertConfig,
    pub weekly: WindowAlertConfig,
    // 向后兼容镜像字段(与 five_hour 保持同步,便于旧客户端/单测读取)。
    pub minimum_usage_percent: f64,
    pub rule: UsageAlertRule,
    pub pace_multiplier: f64,
    pub cooldown_seconds: i64,
    pub service_ids: Option<Vec<String>>,
    pub windows: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawUsageAlertConfig {
    #[serde(default = "default_true")]
    enabled: bool,
    #[serde(default)]
    five_hour: Option<WindowAlertConfig>,
    #[serde(default)]
    weekly: Option<WindowAlertConfig>,
    #[serde(default)]
    minimum_usage_percent: Option<f64>,
    #[serde(default)]
    rule: Option<UsageAlertRule>,
    #[serde(default)]
    pace_multiplier: Option<f64>,
    #[serde(default = "default_cooldown_seconds")]
    cooldown_seconds: i64,
    #[serde(default, alias = "serviceIDs")]
    service_ids: Option<Vec<String>>,
    #[serde(default)]
    windows: Option<Vec<String>>,
}

impl From<RawUsageAlertConfig> for UsageAlertConfig {
    fn from(raw: RawUsageAlertConfig) -> Self {
        let old_threshold = sanitize_percent(
            raw.minimum_usage_percent
                .unwrap_or_else(default_minimum_usage_percent),
            default_minimum_usage_percent(),
        );
        let old_rule = raw.rule.unwrap_or_else(default_alert_rule);
        let old_pace = sanitize_pace(raw.pace_multiplier.unwrap_or_else(default_pace_multiplier));

        let legacy_five_enabled = raw
            .windows
            .as_ref()
            .map(|ws| ws.iter().any(|w| w.contains("5 小时") || w == "fiveHour" || w == "5h"))
            .unwrap_or(true);
        let legacy_week_enabled = raw
            .windows
            .as_ref()
            .map(|ws| ws.iter().any(|w| w.contains('周') || w == "weekly"))
            .unwrap_or(true);

        let five_hour = match raw.five_hour {
            Some(w) => w.sanitized(default_minimum_usage_percent()),
            None => WindowAlertConfig {
                enabled: legacy_five_enabled,
                threshold: old_threshold,
                rule: old_rule,
                pace_multiplier: old_pace,
            },
        };
        let weekly = match raw.weekly {
            Some(w) => w.sanitized(default_weekly_threshold()),
            None => WindowAlertConfig {
                enabled: legacy_week_enabled,
                threshold: default_weekly_threshold(),
                rule: UsageAlertRule::UsageExceedsThresholdOnly,
                pace_multiplier: default_pace_multiplier(),
            },
        };

        UsageAlertConfig {
            enabled: raw.enabled,
            minimum_usage_percent: five_hour.threshold,
            rule: five_hour.rule,
            pace_multiplier: five_hour.pace_multiplier,
            five_hour,
            weekly,
            cooldown_seconds: raw.cooldown_seconds,
            service_ids: raw.service_ids,
            windows: raw.windows,
        }
    }
}

impl Default for UsageAlertConfig {
    fn default() -> Self {
        let five_hour = WindowAlertConfig::default_five_hour();
        let weekly = WindowAlertConfig::default_weekly();
        UsageAlertConfig {
            enabled: default_true(),
            minimum_usage_percent: five_hour.threshold,
            rule: five_hour.rule,
            pace_multiplier: five_hour.pace_multiplier,
            five_hour,
            weekly,
            cooldown_seconds: default_cooldown_seconds(),
            service_ids: None,
            windows: None,
        }
    }
}

// 全局展示配置(AppConfig.display,按 #11 契约向后兼容)。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayContent {
    #[serde(default = "default_true")]
    pub show_routing_card: bool,
}

impl Default for DisplayContent {
    fn default() -> Self {
        DisplayContent {
            show_routing_card: true,
        }
    }
}

// 卡片可单独控制的展示内容,缺省全开。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServiceDisplayOptions {
    #[serde(default = "default_true")]
    pub plan: bool,
    #[serde(default = "default_true")]
    pub five_hour: bool,
    #[serde(default = "default_true")]
    pub weekly: bool,
    #[serde(default = "default_true")]
    pub reset_countdown: bool,
    #[serde(default = "default_true")]
    pub updated_at: bool,
    #[serde(default = "default_true")]
    pub balance: bool,
    #[serde(default = "default_true")]
    pub used: bool,
    #[serde(default = "default_true")]
    pub request_count: bool,
    #[serde(default = "default_true")]
    pub models: bool,
}

impl Default for ServiceDisplayOptions {
    fn default() -> Self {
        ServiceDisplayOptions {
            plan: true,
            five_hour: true,
            weekly: true,
            reset_countdown: true,
            updated_at: true,
            balance: true,
            used: true,
            request_count: true,
            models: true,
        }
    }
}

fn default_category(id: &str) -> BillingCategory {
    match id {
        "claude" | "codex" | "antigravity-gemini" | "antigravity-claude" => {
            BillingCategory::Subscription
        }
        _ => BillingCategory::ApiUsage,
    }
}

fn default_fetcher(id: &str, category: BillingCategory) -> FetcherKind {
    match id {
        "claude" => FetcherKind::ClaudeOauth,
        "codex" => FetcherKind::CodexWham,
        _ => {
            if category == BillingCategory::ApiUsage {
                FetcherKind::NewApi
            } else {
                FetcherKind::Unsupported
            }
        }
    }
}

// 单个服务的配置(由 config.json 控制显示/顺序/颜色/内容项)。
// 缺省时按 id 推断 category/fetcher,accent 缺省 #8E8E93。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "RawServiceConfig")]
pub struct ServiceConfig {
    pub id: String,
    pub title: String,
    pub accent: String,
    pub category: BillingCategory,
    pub fetcher: FetcherKind,
    pub credential_file: Option<String>,
    pub enabled: bool,
    pub display: ServiceDisplayOptions,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawServiceConfig {
    id: String,
    title: String,
    #[serde(default = "default_accent")]
    accent: String,
    #[serde(default)]
    category: Option<BillingCategory>,
    #[serde(default)]
    fetcher: Option<FetcherKind>,
    #[serde(default)]
    credential_file: Option<String>,
    #[serde(default = "default_true")]
    enabled: bool,
    #[serde(default)]
    display: ServiceDisplayOptions,
}

impl From<RawServiceConfig> for ServiceConfig {
    fn from(raw: RawServiceConfig) -> Self {
        let category = raw.category.unwrap_or_else(|| default_category(&raw.id));
        let fetcher = raw
            .fetcher
            .unwrap_or_else(|| default_fetcher(&raw.id, category));
        ServiceConfig {
            id: raw.id,
            title: raw.title,
            accent: raw.accent,
            category,
            fetcher,
            credential_file: raw.credential_file,
            enabled: raw.enabled,
            display: raw.display,
        }
    }
}

impl ServiceConfig {
    fn new(
        id: &str,
        title: &str,
        accent: &str,
        category: BillingCategory,
        fetcher: FetcherKind,
        credential_file: Option<&str>,
    ) -> Self {
        ServiceConfig {
            id: id.to_string(),
            title: title.to_string(),
            accent: accent.to_string(),
            category,
            fetcher,
            credential_file: credential_file.map(|s| s.to_string()),
            enabled: true,
            display: ServiceDisplayOptions::default(),
        }
    }
}

// relay 配置:手机端通过 relay 服务器中转取数请求。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayConfig {
    pub url: String,
    pub secret: String,
    #[serde(default)]
    pub enabled: bool,
}

// 整体配置。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "RawAppConfig")]
pub struct AppConfig {
    pub refresh_seconds: i64,
    pub alerts: UsageAlertConfig,
    pub services: Vec<ServiceConfig>,
    pub display: DisplayContent,
    pub routing_card_collapsed: bool,
    // 可选 HTTP 代理(如 http://127.0.0.1:7897 / 模拟器 http://10.0.2.2:7897)。
    // 设置后所有取数请求经此代理,由代理按规则分流(国内直连/国外走代理)。
    // 主要解决 GFW 下 Claude(api.anthropic.com)、Codex(chatgpt.com)无法直连。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy_url: Option<String>,
    // 可选 relay 服务器(手机端无法直连时经 relay 中转)。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relay: Option<RelayConfig>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawAppConfig {
    #[serde(default = "default_refresh_seconds")]
    refresh_seconds: i64,
    #[serde(default)]
    alerts: UsageAlertConfig,
    #[serde(default)]
    services: Option<Vec<ServiceConfig>>,
    #[serde(default)]
    display: DisplayContent,
    #[serde(default)]
    routing_card_collapsed: bool,
    #[serde(default)]
    proxy_url: Option<String>,
    #[serde(default)]
    relay: Option<RelayConfig>,
}

impl From<RawAppConfig> for AppConfig {
    fn from(raw: RawAppConfig) -> Self {
        AppConfig {
            refresh_seconds: raw.refresh_seconds,
            alerts: raw.alerts,
            services: raw
                .services
                .unwrap_or_else(|| AppConfig::default().services),
            display: raw.display,
            routing_card_collapsed: raw.routing_card_collapsed,
            proxy_url: raw.proxy_url,
            relay: raw.relay,
        }
    }
}

impl Default for AppConfig {
    fn default() -> Self {
        AppConfig {
            refresh_seconds: 300,
            alerts: UsageAlertConfig::default(),
            display: DisplayContent::default(),
            routing_card_collapsed: false,
            proxy_url: None,
            relay: None,
            services: vec![
                ServiceConfig::new(
                    "claude",
                    "Claude",
                    "#D97757",
                    BillingCategory::Subscription,
                    FetcherKind::ClaudeOauth,
                    None,
                ),
                ServiceConfig::new(
                    "codex",
                    "Codex",
                    "#10A37F",
                    BillingCategory::Subscription,
                    FetcherKind::CodexWham,
                    None,
                ),
                ServiceConfig::new(
                    "phanrouter",
                    "PhanRouter",
                    "#7C5CFC",
                    BillingCategory::ApiUsage,
                    FetcherKind::NewApi,
                    Some("phanrouter.json"),
                ),
            ],
        }
    }
}

// ---- 运行态(供前端消费) ----

// 归一化后的单个用量窗口(5 小时 / 周)。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UsageWindow {
    pub label: String,
    pub pct: f64,
    pub reset_at: Option<DateTime<Utc>>,
}

// 模型广场里的一个模型(用于按来源/厂商分类展示)。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelEntry {
    pub name: String,
    pub vendor: String,
}

// 余额型服务(PhanRouter 等 New-API 网关)的归一化数据。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BalanceInfo {
    pub balance: f64,
    pub used: f64,
    pub currency: String,
    pub request_count: Option<i64>,
    pub models: Vec<ModelEntry>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiBalance {
    pub currency: String,
    pub total: f64,
    pub topped_up: f64,
    pub granted: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OpenRouterScope {
    Account,
    #[serde(other)]
    Key,
}

fn default_open_router_scope() -> OpenRouterScope {
    OpenRouterScope::Key
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenRouterInfo {
    #[serde(default = "default_open_router_scope")]
    pub scope: OpenRouterScope,
    #[serde(default)]
    pub used: f64,
    #[serde(default)]
    pub remaining: Option<f64>,
    #[serde(default)]
    pub limit: Option<f64>,
    #[serde(default)]
    pub reset: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnvironmentQuota {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub used: f64,
    #[serde(default)]
    pub remaining: f64,
    #[serde(default)]
    pub total: f64,
    #[serde(default)]
    pub resets_at: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiInfo {
    #[serde(default)]
    pub balances: Option<Vec<ApiBalance>>,
    #[serde(default)]
    pub is_available: Option<bool>,
    #[serde(default)]
    pub models: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub open_router: Option<OpenRouterInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quotas: Option<Vec<EnvironmentQuota>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResetCredit {
    pub expires_at: Option<DateTime<Utc>>,
    pub applicable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResetCredits {
    pub available_count: u32,
    pub applicable_count: Option<u32>,
    pub credits: Option<Vec<ResetCredit>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CodexCredits {
    #[serde(default)]
    pub balance: Option<f64>,
    #[serde(default)]
    pub unlimited: bool,
}

impl CodexCredits {
    pub fn parse(value: &serde_json::Value) -> Option<Self> {
        let raw = value.as_object()?;
        let balance = raw
            .get("balance")
            .and_then(|v| v.as_f64().or_else(|| v.as_str()?.parse().ok()))
            .filter(|n| n.is_finite() && *n >= 0.0);
        Some(Self {
            balance,
            unlimited: raw
                .get("unlimited")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
        })
    }
}

// 一个服务的归一化用量。windows 用于用量窗口型(Claude/Codex/Antigravity),balance 用于余额型(PhanRouter)。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Usage {
    #[serde(default)]
    pub plan: Option<String>,
    #[serde(default)]
    pub windows: Vec<UsageWindow>,
    #[serde(default)]
    pub balance: Option<BalanceInfo>,
    #[serde(default)]
    pub api_info: Option<ApiInfo>,
    #[serde(default)]
    pub reset_credits: Option<ResetCredits>,
    #[serde(default)]
    pub codex_credits: Option<CodexCredits>,
}

// ---- SSOT 路由快照(严格匹配统一契约 v1) ----

fn default_routing_schema_version() -> u32 {
    1
}

fn default_stale_after_seconds() -> u64 {
    900
}

fn default_unknown_tier() -> String {
    "UNKNOWN".to_string()
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingSources {
    pub antigravity_observed_at: Option<String>,
    pub codex_synced_at: Option<String>,
    pub codex_active_detected: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PoolStatus {
    pub available: bool,
    pub stale: bool,
    #[serde(default = "default_unknown_tier")]
    pub tier: String,
    pub prev_tier: Option<String>,
    pub tier_changed_at: Option<String>,
    #[serde(rename = "rem5h")]
    pub rem_5h: Option<f64>,
    #[serde(rename = "reset5hAt")]
    pub reset_5h_at: Option<String>,
    #[serde(rename = "unstarted5h")]
    pub unstarted_5h: bool,
    pub rem_wk: Option<f64>,
    pub reset_wk_at: Option<String>,
    pub elapsed_wk_pct: Option<f64>,
    pub pace_ratio: Option<f64>,
}

impl Default for PoolStatus {
    fn default() -> Self {
        PoolStatus {
            available: false,
            stale: false,
            tier: default_unknown_tier(),
            prev_tier: None,
            tier_changed_at: None,
            rem_5h: None,
            reset_5h_at: None,
            unstarted_5h: false,
            rem_wk: None,
            reset_wk_at: None,
            elapsed_wk_pct: None,
            pace_ratio: None,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CodexPrimaryInfo {
    pub short_id: String,
    pub service_id: String,
    pub is_exact_current: bool,
    pub plan: Option<String>,
    pub reset_credits_applicable: u32,
    pub earliest_credit_expires_at: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CodexBackupInfo {
    pub short_id: String,
    pub service_id: String,
    pub rem_wk: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CodexPoolStatus {
    pub available: bool,
    pub stale: bool,
    #[serde(default = "default_unknown_tier")]
    pub tier: String,
    pub prev_tier: Option<String>,
    pub tier_changed_at: Option<String>,
    #[serde(rename = "rem5h")]
    pub rem_5h: Option<f64>,
    #[serde(rename = "reset5hAt")]
    pub reset_5h_at: Option<String>,
    #[serde(rename = "unstarted5h")]
    pub unstarted_5h: bool,
    pub rem_wk: Option<f64>,
    pub reset_wk_at: Option<String>,
    pub elapsed_wk_pct: Option<f64>,
    pub pace_ratio: Option<f64>,
    pub primary: Option<CodexPrimaryInfo>,
    pub best_backup: Option<CodexBackupInfo>,
    pub healthy_account_count: u32,
}

impl Default for CodexPoolStatus {
    fn default() -> Self {
        CodexPoolStatus {
            available: false,
            stale: false,
            tier: default_unknown_tier(),
            prev_tier: None,
            tier_changed_at: None,
            rem_5h: None,
            reset_5h_at: None,
            unstarted_5h: false,
            rem_wk: None,
            reset_wk_at: None,
            elapsed_wk_pct: None,
            pace_ratio: None,
            primary: None,
            best_backup: None,
            healthy_account_count: 0,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingPools {
    pub gemini: PoolStatus,
    pub claude: PoolStatus,
    pub codex: CodexPoolStatus,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingAction {
    pub kind: String,
    pub label: String,
    pub target_short_id: Option<String>,
    pub target_service_id: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingTask {
    pub id: String,
    pub label: String,
    pub pool: String,
    pub model: String,
    pub effort: String,
    pub overflow: String,
    pub note: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingAdvice {
    pub headline: String,
    pub summary: String,
    pub actions: Vec<RoutingAction>,
    pub tasks: Vec<RoutingTask>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RoutingSnapshot {
    #[serde(default = "default_routing_schema_version")]
    pub schema_version: u32,
    pub producer: String,
    pub generated_at: String,
    #[serde(default = "default_stale_after_seconds")]
    pub stale_after_seconds: u64,
    pub sources: RoutingSources,
    pub pools: RoutingPools,
    pub routing: RoutingAdvice,
}

impl Default for RoutingSnapshot {
    fn default() -> Self {
        RoutingSnapshot {
            schema_version: default_routing_schema_version(),
            producer: String::new(),
            generated_at: String::new(),
            stale_after_seconds: default_stale_after_seconds(),
            sources: RoutingSources::default(),
            pools: RoutingPools::default(),
            routing: RoutingAdvice::default(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_config_has_three_services() {
        let c = AppConfig::default();
        assert_eq!(c.refresh_seconds, 300);
        let ids: Vec<_> = c.services.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(ids, ["claude", "codex", "phanrouter"]);
        assert_eq!(c.services[2].fetcher, FetcherKind::NewApi);
        assert_eq!(c.services[2].credential_file.as_deref(), Some("phanrouter.json"));
        assert_eq!(c.alerts.minimum_usage_percent, 60.0);
    }

    #[test]
    fn service_config_infers_defaults_from_id() {
        let json = serde_json::json!({"id":"claude","title":"Claude"});
        let s: ServiceConfig = serde_json::from_value(json).unwrap();
        assert_eq!(s.accent, "#8E8E93");
        assert_eq!(s.category, BillingCategory::Subscription);
        assert_eq!(s.fetcher, FetcherKind::ClaudeOauth);
        assert!(s.enabled);
        assert!(s.display.five_hour);
    }

    #[test]
    fn alert_config_fills_missing_fields() {
        let a: UsageAlertConfig = serde_json::from_value(serde_json::json!({})).unwrap();
        assert!(a.enabled);
        assert_eq!(a.cooldown_seconds, 1800);
        assert_eq!(a.rule, UsageAlertRule::UsageExceedsElapsedWindowPercent);
    }

    #[test]
    fn relay_config_roundtrips() {
        let json = r#"{"refreshSeconds":300,"alerts":{},"services":[{"id":"claude","title":"Claude"}],"relay":{"url":"http://100.64.0.1:8787","secret":"abc","enabled":true}}"#;
        let cfg: AppConfig = serde_json::from_str(json).unwrap();
        let r = cfg.relay.clone().unwrap();
        assert_eq!(r.url, "http://100.64.0.1:8787");
        assert!(r.enabled);
        assert!(cfg.display.show_routing_card);
        assert!(!cfg.routing_card_collapsed);
        let back = serde_json::to_string(&cfg).unwrap();
        assert!(back.contains("\"relay\""));
        assert!(back.contains("\"showRoutingCard\":true"));
        assert!(back.contains("\"routingCardCollapsed\":false"));
    }

    #[test]
    fn forward_compatible_enums_never_fail_deserialization() {
        let svc: ServiceConfig = serde_json::from_value(serde_json::json!({
            "id": "future-svc",
            "title": "Future",
            "category": "futureBillingCategory",
            "fetcher": "antigravityLocal"
        }))
        .unwrap();
        assert_eq!(svc.category, BillingCategory::ApiUsage);
        assert_eq!(svc.fetcher, FetcherKind::Unsupported);

        let openrouter_svc: ServiceConfig = serde_json::from_value(serde_json::json!({
            "id": "openrouter",
            "title": "OpenRouter",
            "category": "apiUsage",
            "fetcher": "openRouter"
        }))
        .unwrap();
        assert_eq!(openrouter_svc.fetcher, FetcherKind::Unsupported);

        let alert: UsageAlertConfig = serde_json::from_value(serde_json::json!({
            "rule": "someFutureRule",
            "fiveHour": { "rule": "anotherFutureRule", "threshold": 70.0 },
            "weekly": { "rule": "usageExceedsThresholdOnly", "threshold": 85.0 }
        }))
        .unwrap();
        assert_eq!(alert.five_hour.rule, UsageAlertRule::UsageExceedsElapsedWindowPercent);
        assert_eq!(alert.five_hour.threshold, 70.0);
        assert_eq!(alert.weekly.rule, UsageAlertRule::UsageExceedsThresholdOnly);
        assert_eq!(alert.weekly.threshold, 85.0);
    }

    #[test]
    fn legacy_alert_config_migrates_into_five_hour_and_weekly() {
        let alert: UsageAlertConfig = serde_json::from_value(serde_json::json!({
            "enabled": true,
            "minimumUsagePercent": 55.0,
            "rule": "usageExceedsThresholdOnly",
            "paceMultiplier": 1.25,
            "windows": ["5 小时"]
        }))
        .unwrap();
        assert!(alert.five_hour.enabled);
        assert_eq!(alert.five_hour.threshold, 55.0);
        assert_eq!(alert.five_hour.rule, UsageAlertRule::UsageExceedsThresholdOnly);
        assert_eq!(alert.five_hour.pace_multiplier, 1.25);
        assert!(!alert.weekly.enabled);
        assert_eq!(alert.weekly.threshold, 80.0);
        assert_eq!(alert.weekly.rule, UsageAlertRule::UsageExceedsThresholdOnly);
    }

    #[test]
    fn open_router_api_info_and_routing_snapshot_roundtrip() {
        let api: ApiInfo = serde_json::from_value(serde_json::json!({
            "openRouter": {
                "scope": "key",
                "used": 12.5,
                "remaining": 37.5,
                "limit": 50.0,
                "reset": "monthly"
            }
        }))
        .unwrap();
        let or = api.open_router.as_ref().unwrap();
        assert_eq!(or.scope, OpenRouterScope::Key);
        assert_eq!(or.used, 12.5);
        assert_eq!(or.remaining, Some(37.5));
        assert_eq!(or.limit, Some(50.0));
        assert_eq!(or.reset.as_deref(), Some("monthly"));

        let empty_routing: RoutingSnapshot = serde_json::from_str("{}").unwrap();
        assert_eq!(empty_routing.schema_version, 1);
        assert_eq!(empty_routing.stale_after_seconds, 900);
        assert_eq!(empty_routing.pools.gemini.tier, "UNKNOWN");
        assert_eq!(empty_routing.pools.claude.tier, "UNKNOWN");
        assert_eq!(empty_routing.pools.codex.tier, "UNKNOWN");

        let serialized = serde_json::to_value(&empty_routing).unwrap();
        assert!(serialized["pools"]["gemini"].get("rem5h").is_some());
        assert!(serialized["pools"]["gemini"].get("reset5hAt").is_some());
        assert!(serialized["pools"]["gemini"].get("unstarted5h").is_some());
        assert!(serialized["pools"]["codex"].get("healthyAccountCount").is_some());
    }

}
