<script lang="ts">
  import type { PoolStatus, RoutingPoolKey, RoutingSnapshot } from '$lib/types';
  import { tierColor, tierLabel } from '$lib/theme';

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

  const isGeneratedStale = $derived(
    routing != null && Number.isFinite(generatedMs) && ageMs > staleThresholdMs
  );

  const availablePools = $derived.by(() => {
    if (!routing) return [];
    return [routing.pools.gemini, routing.pools.claude, routing.pools.codex].filter(
      (p) => p.available
    );
  });

  const allAvailableStale = $derived(
    availablePools.length > 0 && availablePools.every((p) => p.stale)
  );

  const isStale = $derived(routing != null && (isGeneratedStale || allAvailableStale));

  // Align with macOS QuotaRouter.staleAgeMinutes: require generatedAt expired OR all available pools stale,
  // and measure age from the oldest underlying source timestamp rather than only generatedAt.
  const staleBadgeText = $derived.by(() => {
    if (!routing || !isStale) return null;
    let oldestMs: number | null = isGeneratedStale ? generatedMs : null;
    for (const iso of [routing.sources.antigravityObservedAt, routing.sources.codexSyncedAt]) {
      if (!iso) continue;
      const parsed = Date.parse(iso);
      if (!Number.isFinite(parsed)) continue;
      oldestMs = oldestMs === null ? parsed : Math.min(oldestMs, parsed);
    }
    const refMs = oldestMs ?? (Number.isFinite(generatedMs) ? generatedMs : null);
    if (refMs === null) return null;
    const mins = Math.max(1, Math.floor(Math.max(0, effectiveNow - refMs) / 60_000));
    return `缓存 ${mins}m`;
  });

  interface PoolPillItem {
    key: RoutingPoolKey;
    name: string;
    pool: PoolStatus;
  }

  const poolItems = $derived.by((): PoolPillItem[] => {
    if (!routing) return [];
    return [
      { key: 'gemini', name: 'Gemini', pool: routing.pools.gemini },
      { key: 'claude', name: 'Claude', pool: routing.pools.claude },
      { key: 'codex', name: 'Codex', pool: routing.pools.codex },
    ];
  });

  const collapsedPoolsTitle = $derived(
    poolItems
      .map((item) => `${item.name} ${item.pool.available ? tierLabel(item.pool.tier) : '未接入'}`)
      .join(' · ')
  );

  function poolByKey(key: RoutingPoolKey): PoolStatus | null {
    if (!routing) return null;
    return routing.pools[key];
  }

  const bestBackup = $derived(routing?.pools.codex.bestBackup ?? null);
  const codexNeedsBackupHint = $derived(
    routing != null &&
      routing.pools.codex.available &&
      (routing.pools.codex.tier === 'THROTTLED' || routing.pools.codex.tier === 'CRITICAL')
  );

  const actionsMentionBackup = $derived.by(() => {
    if (!routing || !bestBackup) return false;
    return routing.routing.actions.some(
      (a) =>
        a.targetShortId === bestBackup.shortId ||
        a.label.includes(bestBackup.shortId)
    );
  });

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
      <!-- 折叠态: 36px 极简单行摘要（3 个状态点 + headline） -->
      <div
        class="collapsed-row"
        role="button"
        tabindex="0"
        onclick={handleToggleCollapse}
        onkeydown={handleHeaderKeydown}
      >
        <div class="mini-dots" title={collapsedPoolsTitle} aria-label={collapsedPoolsTitle}>
          {#each poolItems as item (item.key)}
            <span
              class="status-dot"
              class:muted-dot={!item.pool.available}
              style="background-color: {dotColor(item.pool)};"
              aria-hidden="true"
            ></span>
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

      <!-- 紧凑单行三池状态胶囊条（不重复展示余量百分比/节奏） -->
      <div class="pool-strip">
        {#each poolItems as item (item.key)}
          {#if !item.pool.available}
            <div class="pool-pill unavailable">
              <span class="pill-name muted-name">{item.name}</span>
              <span class="pill-state muted-state">未接入</span>
            </div>
          {:else}
            {@const tColor = tierColor(item.pool.tier)}
            <div class="pool-pill">
              <span
                class="status-dot"
                style="background-color: {tColor};"
                aria-hidden="true"
              ></span>
              <span class="pill-name">{item.name}</span>
              <span class="pill-state" style="color: {tColor};">{tierLabel(item.pool.tier)}</span>
            </div>
          {/if}
        {/each}
      </div>

      <!-- 简洁只读行动建议行（无 macOS 本地切号按钮） -->
      <div class="advice-box">
        <div class="advice-headline">{routing.routing.headline}</div>
        {#if routing.routing.actions.length > 0 || (codexNeedsBackupHint && bestBackup && !actionsMentionBackup)}
          <div class="advice-items">
            {#each routing.routing.actions as action, idx (`${action.kind}-${action.targetShortId ?? idx}`)}
              <span class="advice-chip">
                <span class="chip-dot" aria-hidden="true"></span>
                <span>{action.label}</span>
              </span>
            {/each}
            {#if codexNeedsBackupHint && bestBackup && !actionsMentionBackup}
              <span class="advice-chip backup-chip">
                <span class="chip-dot backup-dot" aria-hidden="true"></span>
                <span>建议在 Mac 切备用号 #{bestBackup.shortId}</span>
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
  gap: 8px;
  padding: 11px 14px;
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
  gap: 8px;
  min-height: 28px;
  cursor: pointer;
  user-select: none;
}

.mini-dots {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  flex-shrink: 0;
}

.status-dot {
  display: inline-block;
  width: 7px;
  height: 7px;
  border-radius: 50%;
  flex-shrink: 0;
}

.muted-dot {
  opacity: 0.45;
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

/* 紧凑单行三池状态胶囊条 */
.pool-strip {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 6px;
}

.pool-pill {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 4px;
  min-height: 27px;
  padding: 4px 6px;
  border-radius: 8px;
  background: rgba(255, 255, 255, 0.05);
  border: 1px solid rgba(255, 255, 255, 0.09);
  min-width: 0;
}

.pool-pill.unavailable {
  background: rgba(255, 255, 255, 0.02);
  border: 1px dashed rgba(255, 255, 255, 0.16);
}

.pill-name {
  font-size: 11px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.92);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.pill-state {
  font-size: 10.5px;
  font-weight: 600;
  white-space: nowrap;
  flex-shrink: 0;
}

.muted-name,
.muted-state {
  color: #86868B;
  font-weight: 500;
}

/* 简洁只读行动建议行 */
.advice-box {
  display: flex;
  flex-direction: column;
  gap: 5px;
  padding: 6px 9px;
  border-radius: 8px;
  background: rgba(255, 255, 255, 0.035);
  border: 1px solid rgba(255, 255, 255, 0.07);
}

.advice-headline {
  font-size: 11px;
  font-weight: 500;
  color: rgba(255, 255, 255, 0.92);
  line-height: 1.4;
}

.advice-items {
  display: flex;
  flex-wrap: wrap;
  gap: 5px;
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
  padding-top: 5px;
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
