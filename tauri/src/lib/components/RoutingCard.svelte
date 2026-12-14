<script lang="ts">
  import type { PoolStatus, RoutingPoolKey, RoutingSnapshot } from '$lib/types';
  import { THEME_COLORS, tierColor, tierLabel } from '$lib/theme';

  interface Props {
    routing: RoutingSnapshot | null;
    collapsed?: boolean;
    initialDrawerOpen?: boolean;
    onToggleCollapse?: (next: boolean) => void;
    nowMs?: number;
  }

  let {
    routing,
    collapsed = false,
    initialDrawerOpen = false,
    onToggleCollapse,
    nowMs,
  }: Props = $props();

  let drawerOverride = $state<boolean | null>(null);
  const drawerOpen = $derived(drawerOverride ?? initialDrawerOpen);

  function toggleDrawer() {
    drawerOverride = !drawerOpen;
  }
  let liveNow = $state(Date.now());

  $effect(() => {
    if (nowMs !== undefined) return;
    if (typeof window === 'undefined') return;
    const timer = window.setInterval(() => {
      liveNow = Date.now();
    }, 30_000);
    return () => window.clearInterval(timer);
  });

  const effectiveNow = $derived(nowMs ?? liveNow);

  const hasAnyPool = $derived(
    routing != null &&
      (routing.pools.gemini.available ||
        routing.pools.claude.available ||
        routing.pools.codex.available)
  );

  function clampPct(v: number): number {
    return Math.min(100, Math.max(0, v));
  }

  function formatRemaining(v: number | null | undefined, prefix: string): string | null {
    if (v == null || !Number.isFinite(v)) return null;
    return `${prefix}剩${Math.round(clampPct(v))}%`;
  }

  function formatPace(v: number | null | undefined): string | null {
    if (v == null || !Number.isFinite(v)) return null;
    return `${v.toFixed(1)}x`;
  }

  function dotColor(pool: PoolStatus): string {
    if (!pool.available) return '#58585E';
    return tierColor(pool.tier);
  }

  const generatedMs = $derived(routing ? Date.parse(routing.generatedAt) : Number.NaN);
  const ageMs = $derived(
    Number.isFinite(generatedMs) ? Math.max(0, effectiveNow - generatedMs) : 0
  );
  const staleThresholdMs = $derived(
    routing && Number.isFinite(routing.staleAfterSeconds) && routing.staleAfterSeconds > 0
      ? routing.staleAfterSeconds * 1000
      : 900_000
  );

  const anyPoolStale = $derived(
    routing != null &&
      ((routing.pools.gemini.available && routing.pools.gemini.stale) ||
        (routing.pools.claude.available && routing.pools.claude.stale) ||
        (routing.pools.codex.available && routing.pools.codex.stale))
  );

  const isStale = $derived(
    routing != null &&
      ((Number.isFinite(generatedMs) && ageMs > staleThresholdMs) || anyPoolStale)
  );

  const staleBadgeText = $derived.by(() => {
    if (!isStale) return null;
    const mins = Math.max(1, Math.round(ageMs / 60_000));
    return `缓存 ${mins}m`;
  });

  interface PoolTileItem {
    key: RoutingPoolKey;
    name: string;
    short: string;
    accent: string;
    pool: PoolStatus;
  }

  const poolItems = $derived.by((): PoolTileItem[] => {
    if (!routing) return [];
    return [
      {
        key: 'gemini',
        name: 'Gemini',
        short: 'Gem',
        accent: THEME_COLORS.gemini,
        pool: routing.pools.gemini,
      },
      {
        key: 'claude',
        name: 'Claude',
        short: 'Cla',
        accent: THEME_COLORS.agyClaude,
        pool: routing.pools.claude,
      },
      {
        key: 'codex',
        name: 'Codex',
        short: 'Cdx',
        accent: THEME_COLORS.codex,
        pool: routing.pools.codex,
      },
    ];
  });

  function poolByKey(key: RoutingPoolKey): PoolStatus | null {
    if (!routing) return null;
    return routing.pools[key];
  }

  const bestBackup = $derived(routing?.pools.codex.bestBackup ?? null);
  const codexPrimary = $derived(routing?.pools.codex.primary ?? null);

  const actionsMentionBackup = $derived.by(() => {
    if (!routing || !bestBackup) return false;
    return routing.routing.actions.some(
      (a) =>
        a.targetShortId === bestBackup.shortId ||
        a.label.includes(bestBackup.shortId)
    );
  });

  function formatActionText(label: string, targetShortId: string | null): string {
    if (
      targetShortId &&
      bestBackup &&
      targetShortId === bestBackup.shortId &&
      !label.includes('%')
    ) {
      return `${label}（周剩${Math.round(clampPct(bestBackup.remWk))}%）`;
    }
    return label;
  }

  function handleToggleCollapse() {
    onToggleCollapse?.(!collapsed);
  }

  function handleHeaderKeydown(e: KeyboardEvent) {
    if (e.key === 'Enter' || e.key === ' ') {
      e.preventDefault();
      handleToggleCollapse();
    }
  }

  function handleChevronClick(e: MouseEvent) {
    e.stopPropagation();
    handleToggleCollapse();
  }
</script>

{#if routing && hasAnyPool}
  <section class="routing-card" class:collapsed aria-label="智能分流建议">
    {#if collapsed}
      <!-- 折叠态: 36px 单行摘要, 整行可点展开 -->
      <div
        class="collapsed-row"
        role="button"
        tabindex="0"
        onclick={handleToggleCollapse}
        onkeydown={handleHeaderKeydown}
      >
        <div class="mini-pools" aria-label="三池水位">
          {#each poolItems as item (item.key)}
            <span class="mini-pool" class:muted={!item.pool.available}>
              <span
                class="status-dot"
                style="background-color: {dotColor(item.pool)};"
                aria-hidden="true"
              ></span>
              <span class="mini-label">{item.short}</span>
            </span>
          {/each}
        </div>
        <span class="collapsed-headline" title={routing.routing.headline}>
          {routing.routing.headline}
        </span>
        {#if staleBadgeText}
          <span class="stale-pill">{staleBadgeText}</span>
        {/if}
        <button
          type="button"
          class="collapse-btn"
          onclick={handleChevronClick}
          aria-expanded="false"
          aria-label="展开智能分流"
          title="展开"
        >⌄</button>
      </div>
    {:else}
      <!-- 展开态头部: 整行可点折叠 -->
      <div
        class="expanded-header"
        role="button"
        tabindex="0"
        onclick={handleToggleCollapse}
        onkeydown={handleHeaderKeydown}
      >
        <span class="card-title">智能分流</span>
        {#if staleBadgeText}
          <span class="stale-pill">{staleBadgeText}</span>
        {/if}
        <span class="header-spacer"></span>
        <button
          type="button"
          class="collapse-btn"
          onclick={handleChevronClick}
          aria-expanded="true"
          aria-label="折叠智能分流"
          title="折叠"
        >⌃</button>
      </div>

      <!-- 三池等宽磁贴 -->
      <div class="pool-grid">
        {#each poolItems as item (item.key)}
          {#if !item.pool.available}
            <div class="pool-tile unavailable">
              <div class="tile-head">
                <span class="status-dot" style="background-color: #58585E;" aria-hidden="true"></span>
                <span class="tile-name muted-name">{item.name}</span>
              </div>
              <span class="unconnected-label">未接入</span>
            </div>
          {:else}
            {@const tColor = tierColor(item.pool.tier)}
            {@const rem5hText = formatRemaining(item.pool.rem5h, '5h')}
            {@const remWkText = formatRemaining(item.pool.remWk, '周')}
            {@const paceText = formatPace(item.pool.paceRatio)}
            <div class="pool-tile" style="--tier-color: {tColor};">
              <div class="tile-head">
                <span class="status-dot" style="background-color: {tColor};" aria-hidden="true"></span>
                <span class="tile-name" style="color: {item.accent};">{item.name}</span>
              </div>
              <div class="tile-tier-row">
                <span class="tier-word" style="color: {tColor};">{tierLabel(item.pool.tier)}</span>
                {#if paceText}
                  <span class="pace-ratio tabular">{paceText}</span>
                {/if}
              </div>
              <div class="tile-metrics tabular">
                {#if item.pool.unstarted5h}
                  <span class="metric-muted">5h未启</span>
                {:else if rem5hText}
                  <span class="metric-val">{rem5hText}</span>
                {:else}
                  <span class="metric-muted">5h --</span>
                {/if}
                {#if remWkText}
                  <span class="metric-val">{remWkText}</span>
                {:else}
                  <span class="metric-muted">周 --</span>
                {/if}
              </div>
              {#if item.key === 'codex' && codexPrimary}
                <div class="tile-codex-meta tabular">
                  #{codexPrimary.shortId}{#if codexPrimary.resetCreditsApplicable > 0} · 券×{codexPrimary.resetCreditsApplicable}{/if}
                </div>
              {/if}
            </div>
          {/if}
        {/each}
      </div>

      <!-- 行动建议区（纯只读，不提供 macOS 本地切号按钮） -->
      <div class="advice-box">
        <div class="advice-headline">{routing.routing.headline}</div>
        {#if routing.routing.summary && routing.routing.summary !== routing.routing.headline}
          <div class="advice-summary">{routing.routing.summary}</div>
        {/if}

        {#if routing.routing.actions.length > 0 || bestBackup}
          <div class="advice-items">
            {#each routing.routing.actions as action, idx (`${action.kind}-${action.targetShortId ?? idx}`)}
              <span class="advice-chip">
                <span class="chip-dot" aria-hidden="true"></span>
                <span class="tabular">{formatActionText(action.label, action.targetShortId)}</span>
              </span>
            {/each}
            {#if bestBackup && !actionsMentionBackup}
              <span class="advice-chip backup-chip">
                <span class="chip-dot backup-dot" aria-hidden="true"></span>
                <span class="tabular">
                  备用号 #{bestBackup.shortId} · 周剩{Math.round(clampPct(bestBackup.remWk))}%
                </span>
              </span>
            {/if}
          </div>
        {/if}
      </div>

      <!-- 可展开 T1–T7 任务分流抽屉（默认收起） -->
      {#if routing.routing.tasks && routing.routing.tasks.length > 0}
        <div class="drawer">
          <button
            type="button"
            class="drawer-toggle"
            onclick={toggleDrawer}
            aria-expanded={drawerOpen}
          >
            <span class="drawer-title">任务分流建议（T1–T{routing.routing.tasks.length}）</span>
            <span class="drawer-chevron">{drawerOpen ? '⌃' : '⌄'}</span>
          </button>

          {#if drawerOpen}
            <div class="task-list">
              {#each routing.routing.tasks as task (task.id)}
                {@const taskPool = poolByKey(task.pool)}
                {@const taskDot = taskPool && taskPool.available ? tierColor(taskPool.tier) : '#86868B'}
                <div class="task-row">
                  <div class="task-main">
                    <span class="task-id tabular">{task.id}</span>
                    <span class="task-label">{task.label}</span>
                    <span class="task-route">
                      <span class="status-dot" style="background-color: {taskDot};" aria-hidden="true"></span>
                      <span class="task-model">{task.model}</span>
                      <span class="effort-badge">{task.effort}</span>
                    </span>
                  </div>
                  {#if task.overflow || task.note}
                    <div class="task-sub">
                      {#if task.overflow}<span>溢出: {task.overflow}</span>{/if}
                      {#if task.overflow && task.note}<span> · </span>{/if}
                      {#if task.note}<span>{task.note}</span>{/if}
                    </div>
                  {/if}
                </div>
              {/each}
            </div>
          {/if}
        </div>
      {/if}
    {/if}
  </section>
{/if}

<style>
.routing-card {
  display: flex;
  flex-direction: column;
  gap: 9px;
  padding: 12px 14px;
  background: rgba(28, 28, 30, 0.92);
  border-radius: 14px;
  border: 1px solid rgba(255, 255, 255, 0.09);
}

.routing-card.collapsed {
  padding: 4px 12px;
  min-height: 36px;
  justify-content: center;
}

.collapsed-row {
  display: flex;
  align-items: center;
  gap: 7px;
  min-height: 28px;
  cursor: pointer;
  user-select: none;
}

.mini-pools {
  display: flex;
  align-items: center;
  gap: 6px;
  flex-shrink: 0;
}

.mini-pool {
  display: inline-flex;
  align-items: center;
  gap: 3px;
}

.mini-pool.muted {
  opacity: 0.45;
}

.mini-label {
  font-size: 10px;
  font-weight: 600;
  color: #D8D8DA;
}

.status-dot {
  display: inline-block;
  width: 7px;
  height: 7px;
  border-radius: 50%;
  flex-shrink: 0;
}

.collapsed-headline {
  flex: 1;
  min-width: 0;
  font-size: 11px;
  color: #D8D8DA;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.expanded-header {
  display: flex;
  align-items: center;
  gap: 8px;
  cursor: pointer;
  user-select: none;
}

.card-title {
  font-size: 13px;
  font-weight: 600;
  color: #FFFFFF;
}

.header-spacer {
  flex: 1;
}

.stale-pill {
  font-size: 10px;
  font-weight: 600;
  color: #D29922;
  background: rgba(210, 153, 34, 0.14);
  border: 1px solid rgba(210, 153, 34, 0.32);
  border-radius: 9999px;
  padding: 1px 6px;
  white-space: nowrap;
  flex-shrink: 0;
}

.collapse-btn {
  flex: 0 0 28px;
  width: 28px;
  height: 28px;
  border: 0;
  padding: 0;
  border-radius: 6px;
  background: transparent;
  color: #8E8E93;
  cursor: pointer;
  font-size: 16px;
  line-height: 1;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}

.collapse-btn:hover {
  color: #D8D8DA;
  background: rgba(255, 255, 255, 0.06);
}

.collapse-btn:focus-visible,
.collapsed-row:focus-visible,
.expanded-header:focus-visible,
.drawer-toggle:focus-visible {
  outline: 2px solid #9B8CFF;
  outline-offset: 2px;
  border-radius: 6px;
}

/* 三池等宽磁贴 */
.pool-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 7px;
}

.pool-tile {
  display: flex;
  flex-direction: column;
  gap: 3px;
  padding: 8px 8px 7px;
  border-radius: 9px;
  background: rgba(255, 255, 255, 0.04);
  border: 1px solid rgba(255, 255, 255, 0.08);
  min-width: 0;
}

.pool-tile.unavailable {
  background: rgba(255, 255, 255, 0.02);
  border: 1px dashed rgba(255, 255, 255, 0.16);
  justify-content: space-between;
}

.tile-head {
  display: flex;
  align-items: center;
  gap: 5px;
  min-width: 0;
}

.tile-name {
  font-size: 11px;
  font-weight: 600;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.muted-name {
  color: #86868B;
}

.unconnected-label {
  font-size: 11px;
  color: #86868B;
  margin-top: 6px;
}

.tile-tier-row {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 4px;
}

.tier-word {
  font-size: 11px;
  font-weight: 600;
}

.pace-ratio {
  font-size: 10px;
  color: #8E8E93;
}

.tile-metrics {
  display: flex;
  flex-direction: column;
  gap: 1px;
  margin-top: 1px;
  font-size: 10px;
  line-height: 1.35;
}

.metric-val {
  color: #D8D8DA;
}

.metric-muted {
  color: #86868B;
}

.tile-codex-meta {
  font-size: 9.5px;
  color: #86868B;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
  margin-top: 1px;
}

/* 行动建议区（纯只读） */
.advice-box {
  display: flex;
  flex-direction: column;
  gap: 5px;
  padding: 7px 9px;
  border-radius: 8px;
  background: rgba(255, 255, 255, 0.035);
  border: 1px solid rgba(255, 255, 255, 0.07);
}

.advice-headline {
  font-size: 11px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.94);
  line-height: 1.4;
}

.advice-summary {
  font-size: 10.5px;
  color: #C7C7CC;
  line-height: 1.4;
}

.advice-items {
  display: flex;
  flex-wrap: wrap;
  gap: 5px;
  margin-top: 1px;
}

.advice-chip {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 2px 7px;
  border-radius: 9999px;
  background: rgba(255, 255, 255, 0.07);
  border: 1px solid rgba(255, 255, 255, 0.11);
  font-size: 10px;
  color: #E5E5EA;
  line-height: 1.35;
}

.backup-chip {
  background: rgba(63, 185, 80, 0.1);
  border-color: rgba(63, 185, 80, 0.25);
  color: #D8F5DD;
}

.chip-dot {
  width: 5px;
  height: 5px;
  border-radius: 50%;
  background: #58A6FF;
  flex-shrink: 0;
}

.backup-dot {
  background: #3FB950;
}

/* T1-T7 任务分流抽屉 */
.drawer {
  border-top: 1px solid rgba(255, 255, 255, 0.08);
  padding-top: 6px;
}

.drawer-toggle {
  width: 100%;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 3px 2px;
  background: transparent;
  border: 0;
  color: #8E8E93;
  font-size: 11px;
  font-weight: 500;
  cursor: pointer;
}

.drawer-toggle:hover {
  color: #D8D8DA;
}

.drawer-chevron {
  font-size: 14px;
  line-height: 1;
}

.task-list {
  display: flex;
  flex-direction: column;
  gap: 6px;
  margin-top: 6px;
}

.task-row {
  display: flex;
  flex-direction: column;
  gap: 2px;
  padding: 5px 7px;
  border-radius: 7px;
  background: rgba(255, 255, 255, 0.03);
}

.task-main {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
  flex-wrap: wrap;
}

.task-id {
  font-size: 10px;
  font-weight: 700;
  color: #D8D8DA;
  background: rgba(255, 255, 255, 0.09);
  padding: 1px 5px;
  border-radius: 4px;
  flex-shrink: 0;
}

.task-label {
  font-size: 11px;
  font-weight: 500;
  color: rgba(255, 255, 255, 0.9);
  flex: 1;
  min-width: 72px;
}

.task-route {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  flex-shrink: 0;
}

.task-model {
  font-size: 10.5px;
  font-weight: 600;
  color: #E5E5EA;
}

.effort-badge {
  font-size: 9.5px;
  font-weight: 600;
  color: #D8D8DA;
  background: rgba(255, 255, 255, 0.1);
  border: 1px solid rgba(255, 255, 255, 0.14);
  border-radius: 9999px;
  padding: 0 5px;
  line-height: 1.5;
}

.task-sub {
  font-size: 10px;
  color: #86868B;
  line-height: 1.35;
}

.tabular {
  font-variant-numeric: tabular-nums;
}

/* 移动端触控热区 >= 40px */
:global(.is-mobile) .collapsed-row,
:global(.is-mobile) .expanded-header,
:global(.is-mobile) .drawer-toggle {
  min-height: 40px;
}

:global(.is-mobile) .collapse-btn {
  flex: 0 0 40px;
  width: 40px;
  height: 40px;
}

@media (pointer: coarse) {
  .collapsed-row,
  .expanded-header,
  .drawer-toggle {
    min-height: 40px;
  }

  .collapse-btn {
    flex: 0 0 40px;
    width: 40px;
    height: 40px;
  }
}
</style>
