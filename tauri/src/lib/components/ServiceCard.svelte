<script lang="ts">
  import { creditText, creditInline } from '$lib/codexCredits';
  import { cardSummary, cardSummarySegments } from '$lib/cardSummary';
  import type { ServiceSnapshot, UsageWindow, Usage } from '$lib/types';
  import {
    barColor,
    displayAccent,
    hm,
    isFiveHourWindow,
    isUnstartedFiveHourWindow,
    isWeeklyWindow,
    resetCountdown,
  } from '$lib/theme';
  import ProgressBar from '$lib/components/ProgressBar.svelte';
  import BalanceBody from '$lib/components/BalanceBody.svelte';
  import ProviderBody from '$lib/components/ProviderBody.svelte';
  import ResetCreditsBody from '$lib/components/ResetCreditsBody.svelte';

  interface Props {
    snapshot: ServiceSnapshot;
    initialCollapsed?: boolean;
  }
  let { snapshot, initialCollapsed }: Props = $props();

  const config = $derived(snapshot.config);
  const status = $derived(snapshot.status);
  const display = $derived(config.display);
  const showCredits = $derived(config.fetcher === 'codexWham' && display.balance);
  const accent = $derived(displayAccent(config.accent, config.id));

  const storageKey = $derived('cardCollapsed.' + config.id);
  let collapsedOverride = $state<boolean | null>(null);
  let storedCollapsed = $state<boolean>(false);

  $effect(() => {
    const key = storageKey;
    if (initialCollapsed !== undefined) return;
    try {
      storedCollapsed = localStorage.getItem(key) === 'true';
    } catch {
      storedCollapsed = false;
    }
  });

  const collapsed = $derived(collapsedOverride ?? initialCollapsed ?? storedCollapsed);

  function toggleCollapsed() {
    const next = !collapsed;
    collapsedOverride = next;
    try {
      localStorage.setItem(storageKey, String(next));
    } catch {
      /* Keep the current interaction usable when storage is unavailable. */
    }
  }

  function handleHeaderKeydown(e: KeyboardEvent) {
    if (e.key === 'Enter' || e.key === ' ') {
      e.preventDefault();
      toggleCollapsed();
    }
  }

  function handleButtonClick(e: MouseEvent) {
    e.stopPropagation();
    toggleCollapsed();
  }

  const isCodex = $derived(config.fetcher === 'codexWham');
  const summary = $derived(cardSummary(status, display, isCodex));
  const summarySegments = $derived(cardSummarySegments(status, display, isCodex));
  const summaryPrefixes = $derived(summarySegments.filter((s) => s.isPrefix));
  const summaryItems = $derived(summarySegments.filter((s) => !s.isPrefix));

  const warning = $derived(
    status.kind === 'stale'
      ? '缓存 · ' + status.error
      : status.kind === 'error'
        ? status.message
        : null
  );

  const isAntigravity = $derived(
    config.fetcher === 'antigravityLocal' || config.id.startsWith('antigravity-')
  );

  // Extract plan from usage for ok/stale states (Antigravity cards omit model-name plans)
  const currentPlan = $derived(
    isAntigravity
      ? null
      : status.kind === 'ok'
        ? status.usage.plan
        : status.kind === 'stale'
          ? status.usage.plan
          : null
  );

  // Filter windows by display options
  function windowIsVisible(w: UsageWindow): boolean {
    if (isFiveHourWindow(w)) return display.fiveHour;
    if (isWeeklyWindow(w)) return display.weekly;
    return true;
  }

  function visibleWindows(usage: Usage): UsageWindow[] {
    return usage.windows.filter(windowIsVisible);
  }
</script>

{#snippet usageBody(usage: Usage)}
  {#if usage.apiInfo}
    <ProviderBody info={usage.apiInfo} {accent} {display} />
  {:else if usage.balance}
    <BalanceBody info={usage.balance} {accent} {display} />
  {:else}
    {@const visible = visibleWindows(usage)}
    {#if visible.length === 0}
      {#if showCredits}
        <span
          class="empty-content sub-gray tabular"
          style="font-size: 12px;"
          title={creditText(usage.codexCredits)}
        >{creditInline(usage.codexCredits)}</span>
      {:else if !usage.resetCredits}
        <span class="empty-content sub-gray" style="font-size: 12px;">无可展示内容</span>
      {/if}
    {:else}
      <div class="windows">
        {#each visible as w, index}
          {@const unstarted = isUnstartedFiveHourWindow(w)}
          {@const pct = Number.isFinite(w.pct) ? Math.round(Math.min(100, Math.max(0, w.pct))) : 0}
          <div class="window-item">
            <div class="window-header">
              <span class="label-gray" style="font-size: 11px;">{w.label}</span>
              {#if index === 0 && showCredits}
                <span
                  class="codex-credits tabular"
                  title={creditText(usage.codexCredits)}
                  aria-label={creditText(usage.codexCredits)}
                >{creditInline(usage.codexCredits)}</span>
              {/if}
              {#if unstarted}
                <span class="sub-gray" style="font-size: 11px; font-weight: 600;">未启动</span>
              {:else}
                <span class="tabular" style="font-size: 11px; font-weight: 600; color: {barColor(pct)};">
                  {pct}%
                </span>
              {/if}
            </div>
            <ProgressBar {pct} {unstarted} />
            {#if display.resetCountdown}
              {#if unstarted}
                <span class="sub-gray" style="font-size: 10px;">首次请求后启动 5 小时计时窗口</span>
              {:else}
                {@const rc = resetCountdown(w.resetAt)}
                {#if rc}
                  <span class="sub-gray tabular" style="font-size: 10px;">{rc}</span>
                {/if}
              {/if}
            {/if}
          </div>
        {/each}
      </div>
    {/if}
  {/if}
  {#if usage.resetCredits}
    <ResetCreditsBody info={usage.resetCredits} />
  {/if}
{/snippet}

<!-- Card: radius 14, bg rgba(28,28,30,0.9), 1px rgba(255,255,255,0.08) border, aligned with macOS unified UI -->
<div class="card" class:collapsed>
  <!-- Header: entire row clickable to collapse/expand; buttons stopPropagation -->
  <div
    class="header"
    role="button"
    tabindex="0"
    onclick={toggleCollapsed}
    onkeydown={handleHeaderKeydown}
  >
    <span
      class="title"
      style:color={accent}
      title={config.title}
    >{config.title}</span>

    {#if snapshot.isCurrentAccount && collapsed}
      <span class="current-pill" title="当前使用" aria-label="当前使用">当前</span>
    {/if}

    {#if collapsed}
      <span class="summary" title={summary}>
        {#each summaryPrefixes as pref, idx}
          {#if idx > 0}<span class="summary-dot">·</span>{/if}
          <span class="summary-prefix" style:color={pref.color}>{pref.value}</span>
        {/each}
        {#if summaryPrefixes.length > 0 && summaryItems.length > 0}
          <span class="summary-dot">·</span>
        {/if}
        {#each summaryItems as seg, idx}
          {#if idx > 0}<span class="summary-sep" aria-hidden="true">|</span>{/if}
          <span class="summary-seg">
            {#if seg.label}
              <span class="summary-label">{seg.label}</span>
            {/if}
            <span
              class="summary-val"
              class:tabular={seg.tabular}
              style:color={seg.color}
            >{seg.value}</span>
          </span>
        {/each}
      </span>
      {#if warning}
        <span
          class="warning"
          class:is-error={status.kind === 'error'}
          title={warning}
          aria-label={warning}
        >⚠</span>
      {/if}
    {/if}

    {#if !collapsed && display.plan && currentPlan}
      <span class="plan-badge">{currentPlan}</span>
    {/if}

    <button
      type="button"
      class="collapse-button"
      onclick={handleButtonClick}
      aria-expanded={!collapsed}
      aria-label={(collapsed ? '展开 ' : '折叠 ') + config.title}
      title={collapsed ? '展开' : '折叠'}
    >{collapsed ? '⌄' : '⌃'}</button>
  </div>

  {#if !collapsed}
    {#if snapshot.isCurrentAccount}
      <span class="current-account">当前使用</span>
    {/if}

    <!-- Content by status.kind -->
    {#if status.kind === 'loading'}
      <div class="loading-row">
        <span class="spinner"></span>
        <span class="sub-gray" style="font-size: 12px;">加载中…</span>
      </div>

    {:else if status.kind === 'ok'}
      {@render usageBody(status.usage)}
      {#if display.updatedAt}
        <div class="footer-ok">
          <span class="foot-gray tabular" style="font-size: 10px;">更新于 {hm(status.fetchedAt)}</span>
        </div>
      {/if}

    {:else if status.kind === 'stale'}
      {@render usageBody(status.usage)}
      <div class="footer-stale">
        <span class="tabular" style="font-size: 10px; color: #D29922; text-align: right;">
          ⚠ 刷新失败,显示上次结果{status.cachedAt ? ' · ' + hm(status.cachedAt) : ''}
        </span>
      </div>

    {:else if status.kind === 'error'}
      <span class="error-message">{status.message}</span>
    {/if}
  {/if}
</div>

<style>
.card {
  display: flex;
  flex-direction: column;
  padding: 12px 14px 14px;
  background: rgba(28, 28, 30, 0.9);
  border-radius: 14px;
  border: 1px solid rgba(255, 255, 255, 0.08);
}

.card.collapsed {
  padding: 8px 14px;
}

.header {
  display: flex;
  align-items: center;
  gap: 6px;
  padding-bottom: 10px;
  cursor: pointer;
  user-select: none;
}

.collapsed .header {
  padding-bottom: 0;
  gap: 5px;
}

.header:focus-visible {
  outline: 2px solid #9B8CFF;
  outline-offset: 2px;
  border-radius: 6px;
}

.title {
  font-size: 14px;
  font-weight: 600;
  color: white;
  flex: 1;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.collapsed .title {
  flex: 0 1 auto;
  min-width: 42px;
}

.current-pill {
  color: #3FB950;
  background: rgba(16, 163, 127, 0.14);
  border: 1px solid rgba(16, 163, 127, 0.3);
  border-radius: 9999px;
  padding: 0 5px;
  font-size: 9px;
  font-weight: 600;
  line-height: 1.5;
  flex-shrink: 0;
}

.current-account {
  align-self: flex-start;
  color: #3FB950;
  background: rgba(16, 163, 127, 0.14);
  border: 1px solid rgba(16, 163, 127, 0.3);
  border-radius: 9999px;
  padding: 1px 7px;
  font-size: 10px;
  font-weight: 600;
  margin-bottom: 8px;
}

.summary {
  display: inline-flex;
  align-items: center;
  justify-content: flex-end;
  gap: 4px;
  margin-left: auto;
  color: #D8D8DA;
  font-size: 10.5px;
  white-space: nowrap;
  flex: 1 1 auto;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
}

.summary-seg {
  display: inline-flex;
  align-items: baseline;
  gap: 2.5px;
  flex-shrink: 0;
}

.summary-label {
  color: #8E8E93;
  font-weight: 500;
}

.summary-val {
  color: #E5E5EA;
  font-weight: 600;
}

.summary-prefix {
  font-weight: 600;
  flex-shrink: 0;
}

.summary-sep {
  color: rgba(255, 255, 255, 0.22);
  font-size: 10px;
  padding: 0 1px;
  flex-shrink: 0;
}

.summary-dot {
  color: rgba(255, 255, 255, 0.28);
  flex-shrink: 0;
}

.warning {
  color: #D29922;
  flex-shrink: 0;
  font-size: 11px;
}

.warning.is-error {
  color: #F85149;
}

.plan-badge {
  font-size: 10px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.92);
  padding: 2px 7px;
  background: rgba(255, 255, 255, 0.1);
  border: 1px solid rgba(255, 255, 255, 0.14);
  border-radius: 9999px;
  white-space: nowrap;
  flex-shrink: 0;
}

.collapse-button {
  flex: 0 0 28px;
  width: 28px;
  height: 28px;
  border: 0;
  padding: 0;
  border-radius: 6px;
  background: transparent;
  color: #8E8E93;
  cursor: pointer;
  font-size: 17px;
  line-height: 1;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}

.collapse-button:hover {
  color: #D8D8DA;
  background: rgba(255, 255, 255, 0.06);
}

.collapse-button:focus-visible {
  outline: 2px solid #9B8CFF;
  outline-offset: 2px;
}

.loading-row {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 4px 0;
}

.spinner {
  display: inline-block;
  width: 12px;
  height: 12px;
  border: 2px solid rgba(255, 255, 255, 0.2);
  border-top-color: rgba(255, 255, 255, 0.7);
  border-radius: 50%;
  animation: spin 0.8s linear infinite;
}

@keyframes spin {
  to { transform: rotate(360deg); }
}

.windows {
  display: flex;
  flex-direction: column;
  gap: 11px;
}

.window-item {
  display: flex;
  flex-direction: column;
  gap: 5px;
}

.window-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
}

.empty-content {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.window-header > span:not(.codex-credits) {
  flex-shrink: 0;
}

.codex-credits {
  flex: 1;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  text-align: center;
  font-size: 10px;
  line-height: 1;
  color: #8E8E93;
  margin: 0 6px;
}

.footer-ok {
  display: flex;
  justify-content: flex-end;
  padding-top: 8px;
}

.footer-stale {
  display: flex;
  justify-content: flex-end;
  padding-top: 8px;
}

.error-message {
  font-size: 12px;
  color: #F85149;
  line-height: 1.4;
}

.tabular {
  font-variant-numeric: tabular-nums;
}

.label-gray { color: #D8D8DA; }
.sub-gray   { color: #8E8E93; }
.foot-gray  { color: #86868B; }

/* 移动端触控热区 >= 40px */
:global(.is-mobile) .header {
  min-height: 44px;
}

:global(.is-mobile) .collapse-button {
  flex: 0 0 40px;
  width: 40px;
  height: 40px;
}

@media (pointer: coarse) {
  .header {
    min-height: 44px;
  }

  .collapse-button {
    flex: 0 0 40px;
    width: 40px;
    height: 40px;
  }
}
</style>
