import { createServer } from 'vite';
import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';

const server = await createServer({ server: { middlewareMode: true }, appType: 'custom' });
try {
  const { render } = await server.ssrLoadModule('svelte/server');
  const { default: Card } = await server.ssrLoadModule('/src/lib/components/ServiceCard.svelte');
  const { default: RoutingCard } = await server.ssrLoadModule('/src/lib/components/RoutingCard.svelte');
  const { default: SettingsView } = await server.ssrLoadModule('/src/lib/components/SettingsView.svelte');
  const { config: configStore } = await server.ssrLoadModule('/src/lib/store.ts');
  const { cardSummary, cardSummarySegments } = await server.ssrLoadModule('/src/lib/cardSummary.ts');
  const { displayAccent, resetCountdown, isUnstartedFiveHourWindow } = await server.ssrLoadModule('/src/lib/theme.ts');

  const appHtml = await readFile('src/app.html', 'utf8');
  assert.match(appHtml, /<html lang="zh-CN">/);
  assert.match(appHtml, /<title>TokenDeck<\/title>/);

  const fixture = JSON.parse(await readFile('src-tauri/tests/fixtures/mac-relay.json', 'utf8'));
  const display = Object.fromEntries(
    ['plan', 'fiveHour', 'weekly', 'resetCountdown', 'updatedAt', 'balance', 'used', 'requestCount', 'models'].map(
      (key) => [key, true]
    )
  );
  const snapshots = fixture.services.map((s) => ({
    ...s,
    config: { ...s.config, display, accent: s.config.accent ?? '#4D6BFE' },
  }));
  const byId = (id) => {
    const found = snapshots.find((s) => s.config.id === id);
    assert.ok(found, `fixture missing service ${id}`);
    return found;
  };

  // ---- Existing relay fixture rendering checks ----
  const codexA = byId('codex-synthetic-a');
  const codexB = byId('codex-synthetic-b');
  const deepseek = byId('deepseek');
  const yicloud = byId('yicloud');

  const htmlCodexA = render(Card, { props: { snapshot: codexA } }).body;
  const htmlCodexB = render(Card, { props: { snapshot: codexB } }).body;
  const htmlDeepSeek = render(Card, { props: { snapshot: deepseek } }).body;
  const htmlYiCloud = render(Card, { props: { snapshot: yicloud } }).body;

  assert.match(htmlCodexA, /当前使用/);
  assert.match(htmlCodexA, /剩余 2 次/);
  assert.match(htmlCodexA, /到期时间未知/);
  assert.match(htmlCodexA, /aria-expanded="true"/);
  assert.match(htmlCodexB, /刷新失败/);
  assert.match(htmlDeepSeek, /CNY/);
  assert.match(htmlDeepSeek, /USD/);
  assert.match(htmlDeepSeek, /12\.34/);
  assert.doesNotMatch(htmlDeepSeek, /历史消耗/);
  assert.match(htmlYiCloud, /暂无|暂不提供额度查询/);
  assert.match(htmlYiCloud, /Kimi-K3/);

  const emptyModels = structuredClone(yicloud);
  emptyModels.status.usage.apiInfo.models = [];
  assert.match(render(Card, { props: { snapshot: emptyModels } }).body, /暂无授权模型/);

  const unavailableCredits = structuredClone(codexA);
  delete unavailableCredits.status.usage.resetCredits.credits;
  assert.match(render(Card, { props: { snapshot: unavailableCredits } }).body, /到期明细暂不可用/);

  // Codex with 5h + weekly hidden but resetCredits present should NOT display "无可展示内容"
  const creditsOnly = structuredClone(codexA);
  creditsOnly.config.display = { ...display, fiveHour: false, weekly: false };
  const htmlCreditsOnly = render(Card, { props: { snapshot: creditsOnly } }).body;
  assert.match(htmlCreditsOnly, /剩余 2 次/);
  assert.doesNotMatch(htmlCreditsOnly, /无可展示内容/);

  // ---- cardSummary plain-text backward compatibility ----
  const quotaStatus = {
    kind: 'ok',
    fetchedAt: '2030-01-01T00:00:00Z',
    usage: {
      plan: null,
      windows: [],
      balance: null,
      apiInfo: {
        quotas: [
          { id: 'cloud_desktop', name: '云桌面／服务器', used: 125.5, remaining: 874.5, total: 1000, resetsAt: '' },
          { id: 'non_cloud', name: '非云端', used: 20, remaining: 0, total: 20, resetsAt: '' },
        ],
      },
    },
  };
  assert.match(cardSummary(quotaStatus, display), /云余874.5.*非云余0/);
  assert.match(cardSummary({ ...quotaStatus, kind: 'stale', cachedAt: null, error: 'offline' }, display), /^缓存/);
  assert.equal(cardSummary({ kind: 'loading' }, display), '加载中…');
  assert.equal(cardSummary({ kind: 'error', message: 'failure' }, display), '加载失败');
  assert.equal(cardSummary(quotaStatus, { ...display, balance: false, used: false }), '额度已隐藏');
  assert.match(cardSummary(deepseek.status, display), /CNY.*USD/);
  assert.equal(
    cardSummary({ kind: 'ok', fetchedAt: '2030-01-01T00:00:00Z', usage: { plan: null, windows: [], balance: { balance: 0.04, used: 0, currency: '$', requestCount: null, models: [] } } }, display),
    '余$0.04'
  );

  // ---- Antigravity dual cards + 5h unstarted state ----
  const agyGemini = snapshots.find((s) => s.config.id === 'antigravity-gemini') ?? {
    config: {
      id: 'antigravity-gemini',
      title: 'Gemini',
      accent: '#669DF6',
      category: 'subscription',
      fetcher: 'unsupported',
      credentialFile: null,
      enabled: true,
      display,
    },
    status: {
      kind: 'ok',
      fetchedAt: '2030-01-01T00:00:00Z',
      usage: {
        plan: 'AGY · Neon/Carbon',
        windows: [
          { label: '5 小时', pct: 20, resetAt: '2030-01-01T00:30:00Z' },
          { label: '周', pct: 8, resetAt: '2030-01-06T12:00:00Z' },
        ],
        balance: null,
      },
    },
  };

  const agyClaude = snapshots.find((s) => s.config.id === 'antigravity-claude') ?? {
    config: {
      id: 'antigravity-claude',
      title: 'AGY Claude',
      accent: '#E88B6B',
      category: 'subscription',
      fetcher: 'unsupported',
      credentialFile: null,
      enabled: true,
      display,
    },
    status: {
      kind: 'ok',
      fetchedAt: '2030-01-01T00:00:00Z',
      usage: {
        plan: 'Opus 5.5 独立池',
        windows: [
          { label: '5 小时', pct: 0, resetAt: null },
          { label: '周', pct: 1, resetAt: '2030-01-04T08:00:00Z' },
        ],
        balance: null,
      },
    },
  };

  // Ensure unstarted 5h window detection & rendering (dashed track + 未启动 + 首次请求后启动)
  assert.equal(isUnstartedFiveHourWindow({ label: '5 小时', pct: 0, resetAt: null }), true);
  assert.equal(isUnstartedFiveHourWindow({ label: '5 小时', pct: 0, resetAt: '2030-01-01T03:00:00Z' }), false);
  assert.equal(isUnstartedFiveHourWindow({ label: '周', pct: 0, resetAt: null }), false);

  const htmlAgyGemini = render(Card, { props: { snapshot: agyGemini } }).body;
  assert.match(htmlAgyGemini, /Gemini/);
  assert.match(htmlAgyGemini, /#669DF6/i);

  const htmlAgyClaude = render(Card, { props: { snapshot: agyClaude } }).body;
  assert.match(htmlAgyClaude, /AGY Claude/);
  assert.match(htmlAgyClaude, /#E88B6B/i);
  assert.match(htmlAgyClaude, /未启动/);
  assert.match(htmlAgyClaude, /unstarted/);
  assert.match(htmlAgyClaude, /首次请求后启动 5 小时计时窗口/);

  // Collapsed Antigravity Claude shows "5时 未启" + vertical pipe separator + brand-colored title
  const htmlAgyClaudeCollapsed = render(Card, {
    props: { snapshot: agyClaude, initialCollapsed: true },
  }).body;
  assert.match(htmlAgyClaudeCollapsed, /aria-expanded="false"/);
  assert.match(htmlAgyClaudeCollapsed, /5时/);
  assert.match(htmlAgyClaudeCollapsed, /未启/);
  assert.match(htmlAgyClaudeCollapsed, /\|/);
  assert.match(cardSummary(agyClaude.status, display), /5时 未启 \| 周/);

  // Collapsed error card uses red #F85149 (class is-error) rather than amber
  const errorSnap = {
    config: { ...agyGemini.config, id: 'err-test', title: 'ErrorCard' },
    status: { kind: 'error', message: '认证失效' },
  };
  const htmlErrorCollapsed = render(Card, {
    props: { snapshot: errorSnap, initialCollapsed: true },
  }).body;
  assert.match(htmlErrorCollapsed, /is-error/);
  assert.match(htmlErrorCollapsed, /#F85149/i);
  const errorSegs = cardSummarySegments(errorSnap.status, display);
  assert.equal(errorSegs[0].color, '#F85149');

  // ---- OpenRouter rendering (fixture key scope + synthetic account scope) ----
  const openRouterFixture = byId('openrouter');
  const htmlORFixture = render(Card, { props: { snapshot: openRouterFixture } }).body;
  assert.match(htmlORFixture, /当前 Key · USD/);
  assert.match(htmlORFixture, /Key 剩余额度 \$37\.50/);
  assert.match(htmlORFixture, /Key 限额 \$50\.00/);
  assert.match(htmlORFixture, /Key 累计消耗 \$12\.50/);
  assert.match(htmlORFixture, /Key 限额重置周期：每月/);
  assert.match(htmlORFixture, /账户总余额需使用管理 Key 查询/);
  assert.match(htmlORFixture, /#B388FF/i);
  assert.equal(cardSummary(openRouterFixture.status, display), 'Key余$37.50');

  const openRouterAccount = {
    config: {
      id: 'openrouter-account-synthetic',
      title: 'OpenRouter',
      accent: '#A78BFA',
      category: 'apiUsage',
      fetcher: 'openRouter',
      credentialFile: null,
      enabled: true,
      display,
    },
    status: {
      kind: 'ok',
      fetchedAt: '2030-01-01T00:00:00Z',
      usage: {
        plan: null,
        windows: [],
        balance: null,
        apiInfo: {
          openRouter: {
            scope: 'account',
            used: 18.4,
            remaining: 31.6,
            limit: null,
            reset: null,
          },
        },
      },
    },
  };
  const htmlORAccount = render(Card, { props: { snapshot: openRouterAccount } }).body;
  assert.match(htmlORAccount, /账户额度 · USD/);
  assert.match(htmlORAccount, /#B388FF/i); // brightened from #A78BFA
  assert.match(htmlORAccount, /账户余额 \$31\.60/);
  assert.match(htmlORAccount, /账户累计消耗 \$18\.40/);
  assert.equal(cardSummary(openRouterAccount.status, display), '账户余$31.60');

  // ---- Theme WCAG AA contrast brightening & >=24h resetCountdown ----
  assert.equal(displayAccent('#A78BFA'), '#B388FF');
  assert.equal(displayAccent('#7C5CFC'), '#9B8CFF');
  assert.equal(displayAccent('#4D6BFE'), '#6CA0FF');
  assert.equal(displayAccent('#8E8E93', 'antigravity-gemini'), '#669DF6');
  assert.equal(displayAccent('#8E8E93', 'antigravity-claude'), '#E88B6B');

  const baseNow = Date.parse('2030-01-01T00:00:00Z');
  assert.equal(resetCountdown('2030-01-04T05:30:00Z', baseNow), '重置 3天5小时后');
  assert.equal(resetCountdown('2030-01-01T03:15:00Z', baseNow), '重置 3h 15m 后');
  assert.equal(resetCountdown('2030-01-01T00:45:00Z', baseNow), '重置 45m 后');

  // ---- RoutingCard rendering (from fixture.routing: expanded, collapsed, stale, T1-T7 drawer, read-only, unavailable) ----
  assert.ok(fixture.routing, 'fixture must include synthetic routing snapshot');
  const sampleRouting = fixture.routing;
  const backup = sampleRouting.pools.codex.bestBackup;
  assert.ok(backup, 'fixture routing must include codex bestBackup');

  // Expanded RoutingCard (default drawer closed)
  const htmlRoutingExpanded = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingExpanded, /智能分流/);
  assert.match(htmlRoutingExpanded, /5h剩\d+%/);
  assert.match(htmlRoutingExpanded, /周剩\d+%/);
  assert.match(htmlRoutingExpanded, /5h未启/);
  assert.ok(htmlRoutingExpanded.includes(backup.shortId), `expected backup shortId ${backup.shortId}`);
  assert.ok(
    htmlRoutingExpanded.includes(`${Math.round(backup.remWk)}%`),
    `expected backup remWk ${Math.round(backup.remWk)}%`
  );
  // Pure read-only: NO macOS local switch button
  assert.doesNotMatch(htmlRoutingExpanded, /<button[^>]*>[^<]*切\s*#/);
  // No status emoji
  assert.doesNotMatch(htmlRoutingExpanded, /[🟢🔵🟡🔴]/);
  // Every percentage in pool tiles explicitly carries "剩"
  assert.doesNotMatch(htmlRoutingExpanded, /5h\s*\d+%/);
  assert.doesNotMatch(htmlRoutingExpanded, /周\s*\d+%/);
  // Drawer collapsed by default
  assert.match(htmlRoutingExpanded, /aria-expanded="false"/);

  // Expanded drawer renders T1-T7 tasks
  const htmlRoutingDrawer = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, initialDrawerOpen: true, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingDrawer, /T1/);
  assert.match(htmlRoutingDrawer, /T7/);

  // Collapsed RoutingCard (36px single-line summary with Gem/Cla/Cdx + headline)
  const htmlRoutingCollapsed = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: true, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingCollapsed, /Gem/);
  assert.match(htmlRoutingCollapsed, /Cla/);
  assert.match(htmlRoutingCollapsed, /Cdx/);
  assert.match(htmlRoutingCollapsed, /aria-expanded="false"/);
  assert.doesNotMatch(htmlRoutingCollapsed, /[🟢🔵🟡🔴]/);

  // Stale RoutingCard shows amber "缓存 Xm" pill
  const htmlRoutingStale = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, nowMs: baseNow + 25 * 60_000 },
  }).body;
  assert.match(htmlRoutingStale, /缓存 25m/);

  // Partially unavailable pool shows "未接入" dashed tile
  const partialRouting = structuredClone(sampleRouting);
  partialRouting.pools.gemini.available = false;
  const htmlRoutingPartial = render(RoutingCard, {
    props: { routing: partialRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingPartial, /未接入/);

  // All pools unavailable -> hides completely
  const emptyRouting = structuredClone(sampleRouting);
  emptyRouting.pools.gemini.available = false;
  emptyRouting.pools.claude.available = false;
  emptyRouting.pools.codex.available = false;
  const htmlRoutingHidden = render(RoutingCard, {
    props: { routing: emptyRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.doesNotMatch(htmlRoutingHidden, /routing-card/);

  // ---- SettingsView renders routing toggle + 5h/weekly dual alert settings ----
  configStore.set({
    refreshSeconds: 300,
    display: { showRoutingCard: true },
    routingCardCollapsed: false,
    alerts: {
      enabled: true,
      fiveHour: { enabled: true, threshold: 60, rule: 'usageExceedsElapsedWindowPercent', paceMultiplier: 1 },
      weekly: { enabled: true, threshold: 80, rule: 'usageExceedsThresholdOnly', paceMultiplier: 1 },
      cooldownSeconds: 1800,
    },
    services: [agyGemini.config, agyClaude.config, openRouterAccount.config],
  });
  const htmlSettings = render(SettingsView).body;
  assert.match(htmlSettings, /显示智能分流建议/);
  assert.match(htmlSettings, /5 小时/);
  assert.match(htmlSettings, /周额度/);
  assert.match(htmlSettings, /60%/);
  assert.match(htmlSettings, /80%/);
  assert.match(htmlSettings, /OpenRouter/);

  console.log('Relay, Antigravity, OpenRouter, RoutingCard, and SettingsView rendering checks passed');
} finally {
  await server.close();
}
