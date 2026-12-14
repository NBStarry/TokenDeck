// TS interfaces mirroring Rust models/state serialization (camelCase via serde rename_all).
// ServiceStatus mirrors state.rs ServiceStatus with internal `kind` tag (serde tag = "kind").

// models.rs: BillingCategory
export type BillingCategory = 'subscription' | 'apiUsage';

// models.rs: FetcherKind — note NewApi serializes as "newAPI" (serde rename)
export type FetcherKind =
  | 'claudeOauth'
  | 'codexWham'
  | 'newAPI'
  | 'deepseek'
  | 'yicloud'
  | 'yichuan'
  | 'phanthyCode'
  | 'openRouter'
  | 'antigravityLocal'
  | 'unsupported';

export interface CodexCredits {
  balance: number | null;
  unlimited: boolean;
}

// models.rs: UsageAlertRule
export type UsageAlertRule =
  | 'usageExceedsElapsedWindowPercent'
  | 'usageExceedsThresholdOnly';

export type AlertWindowKind = 'fiveHour' | 'weekly';

// models.rs: UsageWindow — reset_at → resetAt (RFC3339 string | null)
export interface UsageWindow {
  label: string;
  pct: number;
  resetAt: string | null;
}

// models.rs: ModelEntry
export interface ModelEntry {
  name: string;
  vendor: string;
}

// models.rs: BalanceInfo — request_count → requestCount
export interface BalanceInfo {
  balance: number;
  used: number;
  currency: string;
  requestCount: number | null;
  models: ModelEntry[];
}

export type OpenRouterScope = 'account' | 'key';

export interface OpenRouterInfo {
  scope: OpenRouterScope;
  used: number;
  remaining?: number | null;
  limit?: number | null;
  reset?: string | null;
}

export interface APIInfo {
  quotas?: { id: string; name: string; used: number; remaining: number; total: number; resetsAt: string }[] | null;
  balances?: { currency: string; total: number; toppedUp: number; granted: number }[] | null;
  isAvailable?: boolean | null;
  models?: string[] | null;
  openRouter?: OpenRouterInfo | null;
}

export interface ResetCredits {
  availableCount: number;
  applicableCount?: number | null;
  credits?: { expiresAt: string | null; applicable: boolean }[] | null;
}

// models.rs: Usage
export interface Usage {
  plan: string | null;
  windows: UsageWindow[];
  balance: BalanceInfo | null;
  apiInfo?: APIInfo | null;
  resetCredits?: ResetCredits | null;
  codexCredits?: CodexCredits | null;
}

// models.rs: ServiceDisplayOptions — all five_hour→fiveHour, reset_countdown→resetCountdown, etc.
export interface ServiceDisplayOptions {
  plan: boolean;
  fiveHour: boolean;
  weekly: boolean;
  resetCountdown: boolean;
  updatedAt: boolean;
  balance: boolean;
  used: boolean;
  requestCount: boolean;
  models: boolean;
}

// models.rs: ServiceConfig
export interface ServiceConfig {
  id: string;
  title: string;
  accent: string;
  category: BillingCategory;
  fetcher: FetcherKind;
  credentialFile: string | null;
  enabled: boolean;
  display: ServiceDisplayOptions;
}

// models.rs: WindowAlertConfig (5h / weekly independent thresholds & rules)
export interface WindowAlertConfig {
  enabled: boolean;
  threshold: number;
  rule: UsageAlertRule;
  paceMultiplier: number;
}

// models.rs: UsageAlertConfig — supports both dual-window fiveHour/weekly and legacy flat fields.
export interface UsageAlertConfig {
  enabled: boolean;
  fiveHour?: WindowAlertConfig;
  weekly?: WindowAlertConfig;
  minimumUsagePercent?: number;
  rule?: UsageAlertRule;
  paceMultiplier?: number;
  cooldownSeconds: number;
  serviceIds?: string[] | null;
  windows?: string[] | null;
}

// models.rs: RelayConfig
export interface RelayConfig {
  url: string;
  secret: string;
  enabled: boolean;
}

// models.rs: AppDisplayConfig
export interface AppDisplayConfig {
  showRoutingCard: boolean;
}

// models.rs: AppConfig — refresh_seconds→refreshSeconds
export interface AppConfig {
  refreshSeconds: number;
  alerts: UsageAlertConfig;
  services: ServiceConfig[];
  proxyUrl?: string | null;
  relay?: RelayConfig | null;
  display?: AppDisplayConfig | null;
  routingCardCollapsed?: boolean;
}

// state.rs: ServiceStatus — discriminated union on `kind` (serde tag = "kind", rename_all = "camelCase")
// Loading: { kind: "loading" }
// Ok: { kind: "ok", usage: Usage, fetchedAt: string }
// Stale: { kind: "stale", usage: Usage, cachedAt: string | null, error: string }
// Error: { kind: "error", message: string }
export type ServiceStatus =
  | { kind: 'loading' }
  | { kind: 'ok'; usage: Usage; fetchedAt: string }
  | { kind: 'stale'; usage: Usage; cachedAt: string | null; error: string }
  | { kind: 'error'; message: string };

// state.rs: ServiceSnapshot
export interface ServiceSnapshot {
  isCurrentAccount?: boolean;
  config: ServiceConfig;
  status: ServiceStatus;
}

// ---- SSOT Quota Routing Snapshot (Unified Contract v1) ----

export type RoutingTier = 'SURPLUS' | 'NORMAL' | 'THROTTLED' | 'CRITICAL' | 'UNKNOWN';
export type RoutingPoolKey = 'gemini' | 'claude' | 'codex';
export type RoutingEffort = 'low' | 'med' | 'high' | 'xhigh';

export interface RoutingSources {
  antigravityObservedAt: string | null;
  codexSyncedAt: string | null;
  codexActiveDetected: boolean;
}

export interface PoolStatus {
  available: boolean;
  stale: boolean;
  tier: RoutingTier;
  prevTier: string | null;
  tierChangedAt: string | null;
  rem5h: number | null;
  reset5hAt: string | null;
  unstarted5h: boolean;
  remWk: number | null;
  resetWkAt: string | null;
  elapsedWkPct: number | null;
  paceRatio: number | null;
}

export interface CodexPrimaryInfo {
  shortId: string;
  serviceId: string;
  isExactCurrent: boolean;
  plan: string | null;
  resetCreditsApplicable: number;
  earliestCreditExpiresAt: string | null;
}

export interface CodexBackupInfo {
  shortId: string;
  serviceId: string;
  remWk: number;
}

export interface CodexPoolStatus extends PoolStatus {
  primary: CodexPrimaryInfo | null;
  bestBackup: CodexBackupInfo | null;
  healthyAccountCount: number;
}

export interface RoutingPools {
  gemini: PoolStatus;
  claude: PoolStatus;
  codex: CodexPoolStatus;
}

export interface RoutingAction {
  kind: string;
  label: string;
  targetShortId: string | null;
  targetServiceId: string | null;
}

export interface RoutingTask {
  id: string;
  label: string;
  pool: RoutingPoolKey;
  model: string;
  effort: RoutingEffort;
  overflow: string;
  note: string;
}

export interface RoutingAdvice {
  headline: string;
  summary: string;
  actions: RoutingAction[];
  tasks: RoutingTask[];
}

export interface RoutingSnapshot {
  schemaVersion: number;
  producer: string;
  generatedAt: string;
  staleAfterSeconds: number;
  sources: RoutingSources;
  pools: RoutingPools;
  routing: RoutingAdvice;
}
