// Svelte writable stores for app state.
// init() fetches initial values from Tauri commands and registers event listeners
// that refresh the stores whenever the backend emits usage-updated / config-updated.

import { writable } from 'svelte/store';
import type { AppConfig, RoutingSnapshot, ServiceSnapshot } from '$lib/types';
import {
  getSnapshots,
  getConfig,
  getRouting,
  isMobile,
  refreshNow,
  onUsageUpdated,
  onConfigUpdated,
} from '$lib/api';

export const snapshots = writable<ServiceSnapshot[]>([]);
export const config = writable<AppConfig | null>(null);
export const routing = writable<RoutingSnapshot | null>(null);
export const lastUpdated = writable<Date | null>(null);
export const isRefreshing = writable<boolean>(false);

// 移动端(Android/iOS):隐藏 quit、安全区 padding。init() 时从后端一次性读取。
export const mobile = writable<boolean>(false);

function displayTitle(id: string, title: string): string {
  return id === 'codex' ? 'Codex' : title;
}

function normalizeConfig(data: AppConfig): AppConfig {
  return {
    ...data,
    display: {
      showRoutingCard: data.display?.showRoutingCard ?? true,
    },
    routingCardCollapsed: data.routingCardCollapsed ?? false,
    services: data.services.map((service) => ({
      ...service,
      title: displayTitle(service.id, service.title),
    })),
  };
}

function normalizeSnapshotTitles(data: ServiceSnapshot[]): ServiceSnapshot[] {
  return data.map((snapshot) => ({
    ...snapshot,
    config: {
      ...snapshot.config,
      title: displayTitle(snapshot.config.id, snapshot.config.title),
    },
  }));
}

// Fetch snapshots and update stores.
async function refreshSnapshots(): Promise<void> {
  const data = await getSnapshots();
  snapshots.set(normalizeSnapshotTitles(data));
  lastUpdated.set(new Date());
}

// Fetch routing snapshot without ever blocking or breaking snapshot updates.
async function refreshRouting(): Promise<void> {
  try {
    const data = await getRouting();
    routing.set(data);
  } catch {
    routing.set(null);
  }
}

// Fetch config and update store.
async function refreshConfig(): Promise<void> {
  const data = await getConfig();
  config.set(normalizeConfig(data));
}

let manualRefreshInFlight = false;

// Trigger a backend refresh with visible spinner feedback and single-flight guard.
export async function triggerRefresh(): Promise<void> {
  if (manualRefreshInFlight) return;
  manualRefreshInFlight = true;
  isRefreshing.set(true);
  try {
    await refreshNow();
    await Promise.all([refreshSnapshots(), refreshRouting()]);
  } catch {
    // Errors are surfaced via stale/error service statuses from the backend.
  } finally {
    manualRefreshInFlight = false;
    isRefreshing.set(false);
  }
}

// init() should be called once from the root layout on mount.
// Fetches initial state then registers event listeners for live updates.
export async function init(): Promise<void> {
  // 平台标志一次性读取(运行期不变)。失败时保守按桌面端处理。
  isMobile().then((m) => mobile.set(m)).catch(() => {});

  // Register listeners FIRST so the backend's startup-refresh emit isn't missed
  // (the Rust first refresh can complete before the initial fetch below resolves).
  await onUsageUpdated(async () => {
    await Promise.all([refreshSnapshots(), refreshRouting()]);
  });
  await onConfigUpdated(async () => {
    await refreshConfig();
  });

  // 回到前台时重新取数:打开 app 时刷新最新用量。
  if (typeof document !== 'undefined') {
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') {
        triggerRefresh().catch(() => {});
      }
    });
  }

  isRefreshing.set(true);
  try {
    await Promise.all([refreshSnapshots(), refreshConfig(), refreshRouting()]);
  } finally {
    isRefreshing.set(false);
  }
}
