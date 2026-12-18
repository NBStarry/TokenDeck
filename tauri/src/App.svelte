<script lang="ts">
  import { onMount } from 'svelte';
  import {
    snapshots,
    config,
    routing,
    lastUpdated,
    isRefreshing,
    mobile,
    init,
    triggerRefresh,
  } from '$lib/store';
  import { quit, setRoutingCardCollapsed } from '$lib/api';
  import { hm } from '$lib/theme';
  import RoutingCard from '$lib/components/RoutingCard.svelte';
  import ServiceCard from '$lib/components/ServiceCard.svelte';
  import PairingView from '$lib/components/PairingView.svelte';
  import SettingsView from '$lib/components/SettingsView.svelte';

  let showingSettings = $state(false);
  let routingCollapsedOverride = $state<boolean | null>(null);
  let lastSyncedRoutingCollapsed: boolean | undefined = undefined;

  onMount(() => {
    try {
      const saved = localStorage.getItem('routingCardCollapsed');
      if (saved === 'true' || saved === 'false') {
        routingCollapsedOverride = saved === 'true';
      }
    } catch {
      /* Ignore storage unavailability. */
    }
    init();
  });

  $effect(() => {
    const cfgVal = $config?.routingCardCollapsed;
    if (cfgVal !== undefined && cfgVal !== lastSyncedRoutingCollapsed) {
      lastSyncedRoutingCollapsed = cfgVal;
      routingCollapsedOverride = cfgVal;
    }
  });

  const showingPairing = $derived(
    !showingSettings && $mobile && $config != null && !$config.relay?.enabled
  );
  const showRoutingCard = $derived($config?.display?.showRoutingCard ?? true);
  const routingCollapsed = $derived(
    routingCollapsedOverride ?? $config?.routingCardCollapsed ?? false
  );

  function toggleSettings() {
    showingSettings = !showingSettings;
  }

  function onToggleRoutingCollapse(next: boolean) {
    routingCollapsedOverride = next;
    try {
      localStorage.setItem('routingCardCollapsed', String(next));
    } catch {
      /* Ignore storage unavailability. */
    }
    setRoutingCardCollapsed(next).catch(() => {});
  }

  async function onRefresh() {
    await triggerRefresh();
  }

  async function onQuit() {
    await quit();
  }
</script>

<div class="root" class:is-mobile={$mobile}>
  <!-- Fixed Header: gauge icon + title + settings toggle -->
  <div class="header">
    <span class="gauge-icon">◎</span>
    <span class="title">{showingSettings ? '显示设置' : '订阅用量'}</span>
    <button type="button" class="settings-btn" onclick={toggleSettings}>
      {#if showingSettings}
        <span class="btn-icon">✓</span>完成
      {:else}
        <span class="btn-icon">⚙</span>设置
      {/if}
    </button>
  </div>

  <!-- Scrollable Middle Body -->
  <div class="body-scroll">
    {#if showingSettings}
      <SettingsView />
    {:else if showingPairing}
      <PairingView />
    {:else}
      <div class="card-list">
        {#if showRoutingCard && $routing}
          <RoutingCard
            routing={$routing}
            collapsed={routingCollapsed}
            onToggleCollapse={onToggleRoutingCollapse}
          />
        {/if}

        {#if $snapshots.length === 0}
          <span class="empty-state">未选择任何渠道商</span>
        {:else}
          {#each $snapshots as snapshot (snapshot.config.id)}
            <ServiceCard {snapshot} />
          {/each}
        {/if}
      </div>
    {/if}
  </div>

  <!-- Fixed Footer: last updated + refresh + quit -->
  {#if !showingSettings && !showingPairing}
    <div class="footer">
      {#if $lastUpdated}
        <span class="updated-at">更新于 {hm($lastUpdated)}</span>
      {:else}
        <span class="updated-at"></span>
      {/if}
      <div class="footer-actions">
        <button
          type="button"
          class="action-btn"
          disabled={$isRefreshing}
          onclick={onRefresh}
        >
          {#if $isRefreshing}
            <span class="spinner"></span>刷新中
          {:else}
            ↻ 刷新
          {/if}
        </button>
        <!-- 移动端无"退出"概念(返回/Home 键管理生命周期),隐藏 quit。 -->
        {#if !$mobile}
          <button type="button" class="quit-btn" onclick={onQuit} title="退出">⏻</button>
        {/if}
      </div>
    </div>
  {/if}
</div>

<style>
:global(*, *::before, *::after) {
  box-sizing: border-box;
  margin: 0;
  padding: 0;
}

:global(html, body) {
  height: 100%;
  overflow: hidden;
  background: #141416;
  font-family: -apple-system, 'Segoe UI', Arial, sans-serif;
  font-size: 13px;
  line-height: 1.4;
  -webkit-font-smoothing: antialiased;
}

.root {
  display: flex;
  flex-direction: column;
  gap: 12px;
  /* 安全区:桌面端 env() 解析为 0,移动端避开状态栏/挖孔/底部手势条。 */
  padding: calc(16px + env(safe-area-inset-top)) calc(16px + env(safe-area-inset-right))
           calc(16px + env(safe-area-inset-bottom)) calc(16px + env(safe-area-inset-left));
  width: 100%;
  height: 100vh;
  height: 100dvh;
  overflow: hidden;
  background: #141416;
}

/* Header (fixed top bar) */
.header {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-shrink: 0;
}

.gauge-icon {
  font-size: 13px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.85);
  flex-shrink: 0;
  line-height: 1;
}

.title {
  font-size: 13px;
  font-weight: 600;
  color: white;
  flex: 1;
}

.settings-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  padding: 4px 9px;
  font-size: 11px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.88);
  background: rgba(255, 255, 255, 0.08);
  border: none;
  border-radius: 9999px;
  cursor: pointer;
  transition: background 0.12s;
}

.settings-btn:hover {
  background: rgba(255, 255, 255, 0.14);
}

.btn-icon {
  font-size: 11px;
  font-weight: 600;
}

/* Only the middle body scrolls */
.body-scroll {
  flex: 1 1 auto;
  min-height: 0;
  display: flex;
  flex-direction: column;
  overflow-y: auto;
  overflow-x: hidden;
  -webkit-overflow-scrolling: touch;
  padding-right: 2px;
}

/* Card list */
.card-list {
  display: flex;
  flex-direction: column;
  gap: 10px;
  padding-bottom: 2px;
}

.empty-state {
  font-size: 12px;
  color: #8E8E93;
  padding: 8px 0;
}

/* Footer (fixed bottom bar) */
.footer {
  display: flex;
  align-items: center;
  gap: 10px;
  padding-top: 2px;
  flex-shrink: 0;
}

.updated-at {
  font-size: 10px;
  color: #86868B;
  font-variant-numeric: tabular-nums;
  flex: 1;
}

.footer-actions {
  display: flex;
  align-items: center;
  gap: 8px;
}

.action-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  padding: 2px 4px;
  font-size: 11px;
  font-weight: 500;
  color: rgba(255, 255, 255, 0.9);
  background: none;
  border: none;
  border-radius: 6px;
  cursor: pointer;
  transition: opacity 0.12s;
}

.action-btn:disabled {
  opacity: 0.6;
  cursor: default;
}

.action-btn:not(:disabled):hover {
  opacity: 0.75;
}

.quit-btn {
  padding: 2px 4px;
  font-size: 11px;
  font-weight: 600;
  color: #8E8E93;
  background: none;
  border: none;
  border-radius: 6px;
  cursor: pointer;
  transition: opacity 0.12s;
  line-height: 1;
}

.quit-btn:hover {
  opacity: 0.7;
}

/* Spinner for refresh */
.spinner {
  display: inline-block;
  width: 10px;
  height: 10px;
  border: 1.5px solid rgba(255, 255, 255, 0.2);
  border-top-color: rgba(255, 255, 255, 0.85);
  border-radius: 50%;
  animation: spin 0.8s linear infinite;
  flex-shrink: 0;
}

@keyframes spin {
  to { transform: rotate(360deg); }
}

/* 移动端触控热区 >= 40px */
.is-mobile .settings-btn,
.is-mobile .action-btn {
  min-height: 40px;
  padding: 0 12px;
  font-size: 12px;
}

@media (pointer: coarse) {
  .settings-btn,
  .action-btn {
    min-height: 40px;
    padding: 0 12px;
    font-size: 12px;
  }
}
</style>
