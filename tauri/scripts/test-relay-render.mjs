import { createServer } from 'vite';
import { readFile } from 'node:fs/promises';
import assert from 'node:assert/strict';

const server = await createServer({ server: { middlewareMode: true }, appType: 'custom' });
try {
  const { render } = await server.ssrLoadModule('svelte/server');
  const { default: Card } = await server.ssrLoadModule('/src/lib/components/ServiceCard.svelte');
  const { default: RoutingCard } = await server.ssrLoadModule('/src/lib/components/RoutingCard.svelte');
  const { default: SettingsView } = await server.ssrLoadModule('/src/lib/components/SettingsView.svelte');
  const { default: Pairing } = await server.ssrLoadModule('/src/lib/components/PairingView.svelte');
  const { default: Page } = await server.ssrLoadModule('/src/App.svelte');
  const { config: configStore, mobile: mobileStore } = await server.ssrLoadModule('/src/lib/store.ts');
  const { cardSummary, cardSummarySegments, collapsedQuotaBriefs } = await server.ssrLoadModule('/src/lib/cardSummary.ts');
  const { creditAmount } = await server.ssrLoadModule('/src/lib/codexCredits.ts');
  const { brandColor, displayAccent, resetCountdown, isUnstartedFiveHourWindow, tierLabel } = await server.ssrLoadModule('/src/lib/theme.ts');

  const appHtml = await readFile('index.html', 'utf8');
  assert.match(appHtml, /<html lang="zh-CN">/);
  assert.match(appHtml, /<title>TokenDeck<\/title>/);
  assert.doesNotMatch(appHtml, /<script(?![^>]*\bsrc=)[^>]*>/i);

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

  // ---- Existing relay fixture rendering checks (Codex, DeepSeek, YiCloud, Phanthy) ----
  const codexA = byId('codex-synthetic-a');
  const codexB = byId('codex-synthetic-b');
  const deepseek = byId('deepseek');
  const yicloud = byId('yicloud');
  const phanthy = byId('phanthy-code');

  const htmlCodexA = render(Card, { props: { snapshot: codexA } }).body;
  const htmlCodexB = render(Card, { props: { snapshot: codexB } }).body;
  const htmlDeepSeek = render(Card, { props: { snapshot: deepseek } }).body;
  const htmlYiCloud = render(Card, { props: { snapshot: yicloud } }).body;
  const htmlPhanthy = render(Card, { props: { snapshot: phanthy } }).body;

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

  const yichuan = byId('yichuan');
  const htmlYichuan = render(Card, { props: { snapshot: yichuan } }).body;
  assert.match(htmlYichuan, /Yichuan/);
  assert.match(htmlYichuan, /#0EA5E9/i);
  assert.match(htmlYichuan, /密钥查询正常/);
  assert.match(htmlYichuan, /暂不提供额度查询/);
  assert.match(htmlYichuan, /授权模型 · 2/);
  assert.match(htmlYichuan, /model-a.*model-z/s);
  assert.equal(cardSummary(yichuan.status, display), '暂无额度查询');

  // Phanthy dual quotas rendering
  assert.match(htmlPhanthy, /云桌面／服务器/);
  assert.match(htmlPhanthy, /非云端/);
  assert.match(htmlPhanthy, /874\.5/);
  assert.match(htmlPhanthy, /12\.6%/);
  assert.match(htmlPhanthy, /重置：/);
  assert.doesNotMatch(htmlPhanthy, /5 小时|周额度/);
  assert.match(htmlPhanthy, /aria-expanded="true"/);

  const quotaStale = structuredClone(phanthy);
  quotaStale.status.kind = 'stale';
  quotaStale.status.cachedAt = quotaStale.status.fetchedAt;
  quotaStale.status.error = '认证失败';
  assert.match(render(Card, { props: { snapshot: quotaStale } }).body, /刷新失败/);
  quotaStale.status.usage.apiInfo.quotas[0].total = 0;
  assert.match(render(Card, { props: { snapshot: quotaStale } }).body, /比例不可用/);

  const emptyModels = structuredClone(yicloud);
  emptyModels.status.usage.apiInfo.models = [];
  assert.match(render(Card, { props: { snapshot: emptyModels } }).body, /暂无授权模型/);

  const unavailableCredits = structuredClone(codexA);
  delete unavailableCredits.status.usage.resetCredits.credits;
  assert.match(render(Card, { props: { snapshot: unavailableCredits } }).body, /到期明细暂不可用/);

  // ---- cardSummary & collapsedQuotaBriefs (macOS parity) ----
  assert.equal(cardSummary(phanthy.status, display), '云 12.6% · 本地 100%');
  assert.match(cardSummary(quotaStale.status, display), /^缓存 · 云 比例不可用 · 本地 100%/);
  assert.equal(cardSummary({ kind: 'loading' }, display), '加载中…');
  assert.equal(cardSummary({ kind: 'error', message: 'failure' }, display), '加载失败');
  assert.equal(cardSummary(phanthy.status, { ...display, used: false }), '额度已隐藏');
  assert.equal(cardSummary(deepseek.status, display), 'CNY 0.00 / USD 12.34');
  assert.equal(
    cardSummary(
      {
        kind: 'ok',
        fetchedAt: '2030-01-01T00:00:00Z',
        usage: {
          plan: null,
          windows: [],
          balance: { balance: 0.04, used: 0, currency: '$', requestCount: null, models: [] },
        },
      },
      display
    ),
    '余$0.04'
  );

  // collapsedQuotaBriefs: Phanthy dual pools + invalid total + hidden
  const phanthyBriefs = collapsedQuotaBriefs(phanthy.status, display);
  assert.deepEqual(
    phanthyBriefs.map((b) => [b.label, b.valueText, b.valueColor]),
    [
      ['云', '12.6%', '#3FB950'],
      ['本地', '100%', '#F85149'],
    ]
  );
  const invalidPhanthyBriefs = collapsedQuotaBriefs(quotaStale.status, display);
  assert.equal(invalidPhanthyBriefs[0].valueText, '未知');
  assert.equal(invalidPhanthyBriefs[0].tooltipText, '云 比例不可用');
  assert.equal(invalidPhanthyBriefs[0].valueColor, '#8E8E93');
  assert.deepEqual(collapsedQuotaBriefs(phanthy.status, { ...display, used: false }), []);

  // Raw threshold boundary semantics (74.9 stays green, 75 amber, 89.9 amber, 90 red)
  const thresholdStatus = {
    kind: 'ok',
    fetchedAt: '2030-01-01T00:00:00Z',
    usage: {
      plan: null,
      windows: [
        { label: '5 小时', pct: 74.9, resetAt: '2030-01-01T03:00:00Z' },
        { label: '周', pct: 89.9, resetAt: '2030-01-05T00:00:00Z' },
      ],
      balance: null,
    },
  };
  const thresholdBriefs = collapsedQuotaBriefs(thresholdStatus, display);
  assert.equal(thresholdBriefs[0].valueText, '75%');
  assert.equal(thresholdBriefs[0].valueColor, '#3FB950');
  assert.equal(thresholdBriefs[1].valueText, '90%');
  assert.equal(thresholdBriefs[1].valueColor, '#D29922');

  // Balance / OpenRouter / DeepSeek collapsed summary preserves 11px regular + accent exception
  const deepseekSegs = cardSummarySegments(deepseek.status, display, false, '#6CA0FF');
  assert.equal(deepseekSegs.length, 2);
  assert.equal(deepseekSegs[0].weight, 'regular');
  assert.equal(deepseekSegs[0].fontSize, 11);
  assert.equal(deepseekSegs[0].color, '#6CA0FF');
  assert.equal(deepseekSegs[0].separator, 'slash');
  assert.equal(deepseekSegs[0].tightLabel, false);

  // Symbol currency in apiInfo.balances keeps space ("¥ 12.34"), and non-finite balances never emit NaN/Infinity
  const symbolAndBadBalanceStatus = {
    kind: 'ok',
    fetchedAt: '2030-01-01T00:00:00Z',
    usage: {
      plan: null,
      windows: [],
      balance: null,
      apiInfo: {
        balances: [
          { currency: '¥', total: 12.34, toppedUp: 12.34, granted: 0 },
          { currency: 'USD', total: Number.NaN, toppedUp: 0, granted: 0 },
        ],
      },
    },
  };
  assert.equal(cardSummary(symbolAndBadBalanceStatus, display), '¥ 12.34 / USD --');
  assert.doesNotMatch(cardSummary(symbolAndBadBalanceStatus, display), /NaN|Infinity/);

  // Long custom Phanthy title must NOT receive brand-fixed (allowing clean tail ellipsis instead of clipping)
  const longPhanthy = structuredClone(phanthy);
  longPhanthy.config.title = 'Phanthy Code · 超长自定义账号名称';
  const htmlLongPhanthyCollapsed = render(Card, { props: { snapshot: longPhanthy, initialCollapsed: true } }).body;
  assert.doesNotMatch(htmlLongPhanthyCollapsed, /brand-fixed/);
  const htmlDefaultPhanthyCollapsed = render(Card, { props: { snapshot: phanthy, initialCollapsed: true } }).body;
  assert.match(htmlDefaultPhanthyCollapsed, /brand-fixed/);

  // ---- Codex Credits rendering & helpers (oct-ui-baseline) ----
  for (const balance of [0.125, 1e-20, Number.MIN_VALUE]) {
    assert.notEqual(creditAmount({ balance, unlimited: false }), '0 credits');
  }
  for (const balance of [null, -1, NaN, Infinity, true]) {
    assert.equal(creditAmount({ balance, unlimited: false }), '暂不可用');
  }
  assert.equal(creditAmount({ balance: -1, unlimited: true }), '不限额');
  assert.equal(creditAmount({ balance: 0, unlimited: false }), '0 credits');

  assert.match(htmlCodexA, /余12,345\.6789 credits/);
  assert.match(htmlCodexB, /剩余额度.*暂不可用/);
  assert.doesNotMatch(htmlDeepSeek, /剩余额度/);
  // Collapsed Codex omits credits (macOS parity) so narrow cards retain account name + full quota %
  assert.equal(cardSummary(codexA.status, display, true), '周 42%');
  assert.doesNotMatch(cardSummary(codexA.status, display, true), /credits/);
  assert.doesNotMatch(cardSummary(codexA.status, { ...display, balance: false }, true), /credits/);

  // Collapsed Codex card retains full multi-account title, current pill, quota brief, and no redundant "缓存 ·" text on stale
  const htmlCodexACollapsed = render(Card, { props: { snapshot: codexA, initialCollapsed: true } }).body;
  assert.match(htmlCodexACollapsed, /Codex · 示例甲/);
  assert.match(htmlCodexACollapsed, /current-pill/);
  assert.match(htmlCodexACollapsed, /class="title[^"]*"[^>]*style="color: #FFFFFF;"/i);
  assert.match(htmlCodexACollapsed, /quota-briefs/);
  assert.doesNotMatch(htmlCodexACollapsed, /credits/);

  const htmlCodexBCollapsed = render(Card, { props: { snapshot: codexB, initialCollapsed: true } }).body;
  assert.match(htmlCodexBCollapsed, /Codex · 示例乙/);
  assert.match(htmlCodexBCollapsed, /class="warning\b/);
  assert.doesNotMatch(htmlCodexBCollapsed, /summary-prefix/);

  const hiddenCredits = structuredClone(codexA);
  hiddenCredits.config.display.balance = false;
  assert.doesNotMatch(render(Card, { props: { snapshot: hiddenCredits } }).body, /剩余额度/);

  const hiddenWindowsWithCodexCredits = structuredClone(codexA);
  hiddenWindowsWithCodexCredits.config.display.fiveHour = false;
  hiddenWindowsWithCodexCredits.config.display.weekly = false;
  const noWindowsHTML = render(Card, { props: { snapshot: hiddenWindowsWithCodexCredits } }).body;
  assert.match(noWindowsHTML, /剩余额度/);
  assert.doesNotMatch(noWindowsHTML, /无可展示内容|window-header/);

  // Codex with 5h + weekly + balance hidden, only resetCredits visible -> must NOT say "无可展示内容"
  const resetCreditsOnly = structuredClone(codexA);
  resetCreditsOnly.config.display = { ...display, fiveHour: false, weekly: false, balance: false };
  const htmlResetCreditsOnly = render(Card, { props: { snapshot: resetCreditsOnly } }).body;
  assert.match(htmlResetCreditsOnly, /剩余 2 次/);
  assert.doesNotMatch(htmlResetCreditsOnly, /无可展示内容/);

  // Dual windows render codex-credits inline exactly once on the first visible window
  const dual = structuredClone(codexA);
  dual.status.usage.windows.unshift({ label: '5 小时', pct: 13, resetAt: null });
  assert.equal((render(Card, { props: { snapshot: dual } }).body.match(/class="codex-credits/g) || []).length, 1);
  dual.config.display.fiveHour = false;
  assert.equal((render(Card, { props: { snapshot: dual } }).body.match(/class="codex-credits/g) || []).length, 1);

  const legacyCodex = structuredClone(codexA);
  delete legacyCodex.status.usage.codexCredits;
  assert.match(render(Card, { props: { snapshot: legacyCodex } }).body, /暂不可用/);

  // ---- Antigravity dual cards + 5h unstarted state + integer pct + no model-name plan ----
  const agyGemini = byId('antigravity-gemini');
  const agyClaude = byId('antigravity-claude');

  assert.equal(isUnstartedFiveHourWindow({ label: '5 小时', pct: 0, resetAt: null }), true);
  assert.equal(isUnstartedFiveHourWindow({ label: '5 小时', pct: 0, resetAt: '2030-01-01T03:00:00Z' }), false);
  assert.equal(isUnstartedFiveHourWindow({ label: '周', pct: 0, resetAt: null }), false);

  const htmlAgyGemini = render(Card, { props: { snapshot: agyGemini } }).body;
  assert.match(htmlAgyGemini, /Gemini/);
  assert.match(htmlAgyGemini, /#669DF6/i);
  assert.doesNotMatch(htmlAgyGemini, /Neon|Carbon|plan-badge/);

  // Even if legacy payload carries a model-name plan or fractional pct, Antigravity card omits model name & rounds to integer %
  const legacyFractionalAgy = structuredClone(agyGemini);
  legacyFractionalAgy.status.usage.plan = 'AGY · Neon/Carbon';
  legacyFractionalAgy.status.usage.windows = [
    { label: '5 小时', pct: 9.2, resetAt: '2030-01-01T04:00:00Z' },
    { label: '周', pct: 10.6, resetAt: '2030-01-06T12:00:00Z' },
  ];
  const htmlLegacyAgy = render(Card, { props: { snapshot: legacyFractionalAgy } }).body;
  assert.doesNotMatch(htmlLegacyAgy, /Neon|Carbon|plan-badge/);
  assert.match(htmlLegacyAgy, />9%</);
  assert.match(htmlLegacyAgy, />11%</);
  assert.doesNotMatch(htmlLegacyAgy, /9\.2%|10\.6%/);
  assert.equal(cardSummary(legacyFractionalAgy.status, display), '5时 9% | 周 11%');

  const htmlAgyClaude = render(Card, { props: { snapshot: agyClaude } }).body;
  assert.match(htmlAgyClaude, /AGY Claude/);
  assert.match(htmlAgyClaude, /#E88B6B/i);
  assert.match(htmlAgyClaude, /未启动/);
  assert.match(htmlAgyClaude, /unstarted/);
  assert.match(htmlAgyClaude, /首次请求后启动 5 小时计时窗口/);
  assert.doesNotMatch(htmlAgyClaude, /Opus|Neon|Carbon|plan-badge/);

  // Collapsed Antigravity Claude shows "5时 未启" + vertical divider + brand-colored title
  const htmlAgyClaudeCollapsed = render(Card, {
    props: { snapshot: agyClaude, initialCollapsed: true },
  }).body;
  assert.match(htmlAgyClaudeCollapsed, /aria-expanded="false"/);
  assert.match(htmlAgyClaudeCollapsed, /5时/);
  assert.match(htmlAgyClaudeCollapsed, /未启/);
  assert.match(htmlAgyClaudeCollapsed, /quota-divider/);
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

  // ---- Theme brandColor (macOS parity), WCAG AA contrast brightening & >=24h resetCountdown ----
  assert.equal(brandColor({ id: 'codex-1', title: 'Codex · 北桥', accent: '#10A37F', fetcher: 'codexWham' }), '#FFFFFF');
  assert.equal(brandColor({ id: 'phanthy-code', title: 'Phanthy Code', accent: '#614AFC', fetcher: 'phanthyCode' }), '#27BFAE');
  assert.equal(brandColor({ id: 'claude', title: 'Claude', accent: '#FFFFFF', fetcher: 'claudeOauth' }), '#D97757');
  assert.equal(brandColor({ id: 'deepseek', title: 'DeepSeek', accent: '#4D6BFE', fetcher: 'deepseek' }), '#6CA0FF');
  assert.equal(brandColor({ id: 'openrouter', title: 'OpenRouter', accent: '#A78BFA', fetcher: 'unsupported' }), '#B388FF');
  assert.equal(brandColor({ id: 'phanrouter', title: 'PhanRouter', accent: '#7C5CFC', fetcher: 'newAPI' }), '#9B8CFF');
  assert.equal(brandColor({ id: 'antigravity-gemini', title: 'Gemini', accent: '#8E8E93', fetcher: 'unsupported' }), '#669DF6');
  assert.equal(brandColor({ id: 'antigravity-claude', title: 'AGY Claude', accent: '#8E8E93', fetcher: 'unsupported' }), '#E88B6B');
  assert.equal(brandColor({ id: 'yicloud', title: '易云', accent: '#4D6BFE', fetcher: 'yicloud' }), '#8B5CF6');
  assert.equal(brandColor({ id: 'yichuan', title: 'Yichuan', accent: '#4D6BFE', fetcher: 'yichuan' }), '#0EA5E9');
  assert.equal(displayAccent('#A78BFA'), '#B388FF');
  assert.equal(displayAccent('#7C5CFC'), '#9B8CFF');
  assert.equal(displayAccent('#4D6BFE'), '#6CA0FF');
  assert.equal(displayAccent('#8E8E93', 'antigravity-gemini'), '#669DF6');
  assert.equal(displayAccent('#8E8E93', 'antigravity-claude'), '#E88B6B');

  const baseNow = Date.parse('2030-01-01T00:00:00Z');
  assert.equal(resetCountdown('2030-01-04T05:30:00Z', baseNow), '重置 3天5小时后');
  assert.equal(resetCountdown('2030-01-01T03:15:00Z', baseNow), '重置 3h 15m 后');
  assert.equal(resetCountdown('2030-01-01T00:45:00Z', baseNow), '重置 45m 后');

  // ---- RoutingCard rendering (compact 3-pool status pills, no duplicate remaining %) ----
  assert.ok(fixture.routing, 'fixture must include synthetic routing snapshot');
  const sampleRouting = fixture.routing;
  const backup = sampleRouting.pools.codex.bestBackup;
  assert.ok(backup, 'fixture routing must include codex bestBackup');

  const htmlRoutingExpanded = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingExpanded, /智能分流/);
  assert.match(htmlRoutingExpanded, /Gemini/);
  assert.match(htmlRoutingExpanded, /正常/);
  assert.match(htmlRoutingExpanded, /Claude/);
  assert.match(htmlRoutingExpanded, /过剩/);
  assert.match(htmlRoutingExpanded, /Codex/);
  assert.match(htmlRoutingExpanded, /偏紧/);
  assert.ok(htmlRoutingExpanded.includes(backup.shortId), `expected backup shortId ${backup.shortId}`);
  // Compact pills must NOT repeat quota percentages, unstarted labels, pace ratios, or credit counts
  assert.doesNotMatch(htmlRoutingExpanded, /5h剩|周剩|5h未启|券×|0\.37x|0\.98x|88%/);
  // Pure read-only: NO macOS local switch button
  assert.doesNotMatch(htmlRoutingExpanded, /<button[^>]*>[^<]*切\s*#/);
  // No status emoji
  assert.doesNotMatch(htmlRoutingExpanded, /[🟢🔵🟡🔴]/);
  // Drawer collapsed by default
  assert.match(htmlRoutingExpanded, /aria-expanded="false"/);

  const htmlRoutingDrawer = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, initialDrawerOpen: true, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingDrawer, /T1/);
  assert.match(htmlRoutingDrawer, /T7/);

  const htmlRoutingCollapsed = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: true, nowMs: baseNow },
  }).body;
  assert.ok(htmlRoutingCollapsed.includes(sampleRouting.routing.headline));
  assert.match(htmlRoutingCollapsed, /status-dot/);
  assert.match(htmlRoutingCollapsed, /aria-expanded="false"/);
  assert.doesNotMatch(htmlRoutingCollapsed, /[🟢🔵🟡🔴]/);

  assert.equal(tierLabel('UNKNOWN'), '未接入');
  assert.equal(tierLabel(undefined), '未接入');

  const htmlRoutingStale = render(RoutingCard, {
    props: { routing: sampleRouting, collapsed: false, nowMs: baseNow + 25 * 60_000 },
  }).body;
  assert.match(htmlRoutingStale, /缓存 25m/);

  // TD-6: single stale pool must NOT mark whole card stale; all available stale must measure from oldest source (180m), not generatedAt (1m)
  const singleStaleRouting = structuredClone(sampleRouting);
  singleStaleRouting.pools.codex.stale = true;
  const htmlSingleStale = render(RoutingCard, {
    props: { routing: singleStaleRouting, collapsed: false, nowMs: baseNow + 60_000 },
  }).body;
  assert.doesNotMatch(htmlSingleStale, /stale-pill/);

  const allStaleOldSource = structuredClone(sampleRouting);
  allStaleOldSource.pools.gemini.stale = true;
  allStaleOldSource.pools.claude.stale = true;
  allStaleOldSource.pools.codex.stale = true;
  allStaleOldSource.generatedAt = '2030-01-01T00:00:00Z';
  allStaleOldSource.sources.antigravityObservedAt = '2029-12-31T23:55:00Z';
  allStaleOldSource.sources.codexSyncedAt = '2029-12-31T21:00:00Z';
  const htmlOldSourceStale = render(RoutingCard, {
    props: { routing: allStaleOldSource, collapsed: false, nowMs: baseNow + 60_000 },
  }).body;
  assert.match(htmlOldSourceStale, /缓存 181m/);

  const partialRouting = structuredClone(sampleRouting);
  partialRouting.pools.gemini.available = false;
  const htmlRoutingPartial = render(RoutingCard, {
    props: { routing: partialRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.match(htmlRoutingPartial, /未接入/);

  const emptyRouting = structuredClone(sampleRouting);
  emptyRouting.pools.gemini.available = false;
  emptyRouting.pools.claude.available = false;
  emptyRouting.pools.codex.available = false;
  const htmlRoutingHidden = render(RoutingCard, {
    props: { routing: emptyRouting, collapsed: false, nowMs: baseNow },
  }).body;
  assert.doesNotMatch(htmlRoutingHidden, /routing-card/);

  // ---- Mobile Pairing onboarding & SettingsView (desktop + mobile) ----
  mobileStore.set(true);
  configStore.set({
    services: [],
    alerts: { enabled: true, cooldownSeconds: 1800 },
    refreshSeconds: 300,
    display: { showRoutingCard: true },
  });
  const firstRun = render(Page).body;
  assert.match(firstRun, /扫码连接 Mac/);
  assert.doesNotMatch(firstRun, /请先配置手机中转|密钥 secret/);

  configStore.set({
    services: [],
    alerts: { enabled: true, cooldownSeconds: 1800 },
    refreshSeconds: 300,
    display: { showRoutingCard: true },
    relay: { enabled: true, url: 'http://192.168.1.2:8787', secret: 'must-not-render' },
  });
  const paired = render(Pairing, { props: { compact: true } }).body;
  assert.match(paired, /重新扫码连接/);
  assert.doesNotMatch(paired, /must-not-render/);

  const htmlMobileSettings = render(SettingsView).body;
  assert.match(htmlMobileSettings, /重新扫码连接/);
  assert.match(htmlMobileSettings, /显示智能分流建议/);
  assert.match(htmlMobileSettings, /自动跟随 Mac/);

  // Desktop SettingsView renders routing toggle + 5h/weekly dual alert settings + service list
  mobileStore.set(false);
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
    services: [agyGemini.config, agyClaude.config, openRouterAccount.config, phanthy.config],
  });
  const htmlDesktopSettings = render(SettingsView).body;
  assert.match(htmlDesktopSettings, /显示智能分流建议/);
  assert.match(htmlDesktopSettings, /5 小时/);
  assert.match(htmlDesktopSettings, /周额度/);
  assert.match(htmlDesktopSettings, /60%/);
  assert.match(htmlDesktopSettings, /80%/);
  assert.match(htmlDesktopSettings, /OpenRouter/);
  assert.match(htmlDesktopSettings, /Phanthy Code/);
  assert.doesNotMatch(htmlDesktopSettings, /<button[^>]*>\s*停用中转\s*<\/button>/);

  // TD-7: desktop SettingsView exposes disable-relay button when relay is active
  configStore.update((cfg) => ({
    ...cfg,
    relay: { enabled: true, url: 'http://100.64.0.1:8787', secret: 'must-not-render' },
  }));
  const htmlDesktopRelayActive = render(SettingsView).body;
  assert.match(htmlDesktopRelayActive, /已启用/);
  assert.match(htmlDesktopRelayActive, /<button[^>]*>\s*停用中转\s*<\/button>/);
  assert.doesNotMatch(htmlDesktopRelayActive, /must-not-render/);

  configStore.update((cfg) => ({ ...cfg, services: [yichuan.config] }));
  const yichuanSettings = render(SettingsView).body;
  assert.match(yichuanSettings, /Yichuan.*模型列表.*更新时间/s);
  assert.doesNotMatch(yichuanSettings, /当前余额|历史消耗|请求次数/);

  console.log('Relay, Yichuan, Phanthy, CodexCredits, Pairing, Antigravity, OpenRouter, RoutingCard, and SettingsView rendering checks passed');
} finally {
  await server.close();
}
