<script lang="ts">
  import PairingView from '$lib/components/PairingView.svelte';
  import { config, mobile } from '$lib/store';
  import {
    setShowRoutingCard,
    setAlertsEnabled,
    setAlertThreshold,
    setAlertRule,
    setWindowAlertEnabled,
    setWindowAlertThreshold,
    setWindowAlertRule,
    setAlertCooldownMinutes,
    setServiceEnabled,
    moveService,
    setDisplayContent,
    setRelayConfig,
    requestPinWidget,
    requestPinDoubleWidget,
  } from '$lib/api';
  import { displayAccent, THEME_COLORS } from '$lib/theme';
  import type {
    AlertWindowKind,
    ServiceConfig,
    UsageAlertConfig,
    UsageAlertRule,
    WindowAlertConfig,
  } from '$lib/types';

  // Display option definitions per category, matching DisplayContent.options(for:) in Swift
  interface DisplayOption {
    key: string;
    label: string;
  }

  function displayOptions(cfg: ServiceConfig): DisplayOption[] {
    if (cfg.fetcher === 'deepseek') {
      return [
        { key: 'balance', label: '当前余额' },
        { key: 'updatedAt', label: '更新时间' },
      ];
    }
    if (cfg.fetcher === 'openRouter' || cfg.id === 'openrouter') {
      return [
        { key: 'balance', label: '当前余额' },
        { key: 'used', label: '历史消耗' },
        { key: 'updatedAt', label: '更新时间' },
      ];
    }
    if (cfg.fetcher === 'phanthyCode') {
      return [
        { key: 'balance', label: '当前余额' },
        { key: 'used', label: '历史消耗' },
        { key: 'resetCountdown', label: '重置倒计时' },
        { key: 'updatedAt', label: '更新时间' },
      ];
    }
    if (cfg.fetcher === 'yicloud' || cfg.fetcher === 'yichuan') {
      return [
        { key: 'models', label: '模型列表' },
        { key: 'updatedAt', label: '更新时间' },
      ];
    }
    if (cfg.category === 'subscription') {
      const isAntigravity = cfg.fetcher === 'antigravityLocal' || cfg.id.startsWith('antigravity-');
      return [
        ...(isAntigravity ? [] : [{ key: 'plan', label: '套餐' }]),
        { key: 'fiveHour', label: '5 小时' },
        { key: 'weekly', label: '周额度' },
        ...(cfg.fetcher === 'codexWham' ? [{ key: 'balance', label: '剩余额度' }] : []),
        { key: 'resetCountdown', label: '重置倒计时' },
        { key: 'updatedAt', label: '更新时间' },
      ];
    }
    // apiUsage
    return [
      { key: 'balance', label: '当前余额' },
      { key: 'used', label: '历史消耗' },
      { key: 'requestCount', label: '请求次数' },
      { key: 'models', label: '模型列表' },
      { key: 'updatedAt', label: '更新时间' },
    ];
  }

  // Alert rule label mapping matching UsageAlertRule.title in Swift
  function ruleLabel(rule: UsageAlertRule): string {
    if (rule === 'usageExceedsElapsedWindowPercent') return '跑赢时间进度';
    return '仅超过阈值';
  }

  const ALL_RULES: UsageAlertRule[] = [
    'usageExceedsElapsedWindowPercent',
    'usageExceedsThresholdOnly',
  ];

  interface AlertWindowMeta {
    kind: AlertWindowKind;
    title: string;
    dotColor: string;
  }

  const ALERT_WINDOWS: AlertWindowMeta[] = [
    { kind: 'fiveHour', title: '5 小时', dotColor: THEME_COLORS.red },
    { kind: 'weekly', title: '周额度', dotColor: THEME_COLORS.orange },
  ];

  function resolveWindowAlert(alerts: UsageAlertConfig, kind: AlertWindowKind): WindowAlertConfig {
    if (kind === 'fiveHour') {
      return (
        alerts.fiveHour ?? {
          enabled: true,
          threshold: alerts.minimumUsagePercent ?? 60,
          rule: alerts.rule ?? 'usageExceedsElapsedWindowPercent',
          paceMultiplier: alerts.paceMultiplier ?? 1,
        }
      );
    }
    return (
      alerts.weekly ?? {
        enabled: true,
        threshold: 80,
        rule: 'usageExceedsThresholdOnly',
        paceMultiplier: 1,
      }
    );
  }

  // --- Display handlers ---
  function onShowRoutingCard(e: Event) {
    const enabled = (e.target as HTMLInputElement).checked;
    setShowRoutingCard(enabled).catch(() => {});
  }

  // --- Alerts handlers ---
  function onAlertsEnabled(e: Event) {
    setAlertsEnabled((e.target as HTMLInputElement).checked).catch(() => {});
  }

  function onWindowAlertEnabled(kind: AlertWindowKind, e: Event) {
    const enabled = (e.target as HTMLInputElement).checked;
    setWindowAlertEnabled(kind, enabled).catch(() => {});
  }

  let draftThresholds = $state<Partial<Record<AlertWindowKind, number>>>({});

  function onWindowThresholdInput(kind: AlertWindowKind, e: Event) {
    const percent = Number((e.target as HTMLInputElement).value);
    if (!Number.isFinite(percent)) return;
    draftThresholds = { ...draftThresholds, [kind]: percent };
  }

  function onWindowThresholdCommit(kind: AlertWindowKind, e: Event) {
    const percent = Number((e.target as HTMLInputElement).value);
    if (!Number.isFinite(percent)) return;
    const nextDrafts = { ...draftThresholds };
    delete nextDrafts[kind];
    draftThresholds = nextDrafts;
    setWindowAlertThreshold(kind, percent).catch(() => {
      if (kind === 'fiveHour') {
        setAlertThreshold(percent).catch(() => {});
      }
    });
  }

  function onWindowRuleChange(kind: AlertWindowKind, rule: UsageAlertRule) {
    setWindowAlertRule(kind, rule).catch(() => {
      if (kind === 'fiveHour') {
        setAlertRule(rule).catch(() => {});
      }
    });
  }

  function onCooldownChange(delta: number) {
    if (!$config) return;
    const current = Math.max(1, Math.floor($config.alerts.cooldownSeconds / 60));
    const next = Math.min(240, Math.max(1, current + delta));
    setAlertCooldownMinutes(next).catch(() => {});
  }

  // --- Service handlers ---
  function onServiceEnabled(id: string, e: Event) {
    setServiceEnabled(id, (e.target as HTMLInputElement).checked).catch(() => {});
  }

  function onMoveService(id: string, delta: number) {
    moveService(id, delta).catch(() => {});
  }

  function onDisplayContent(id: string, key: string, e: Event) {
    setDisplayContent(id, key, (e.target as HTMLInputElement).checked).catch(() => {});
  }

  function displayIsEnabled(cfg: ServiceConfig, key: string): boolean {
    const d = cfg.display as unknown as Record<string, boolean>;
    return d[key] ?? false;
  }

  // --- 手机中转 ---
  // 从 Mac 拉用量:填 Mac 的中转地址 + 密钥,启用后手机直接显示 Mac 算好的数据。
  let relayUrl = $state('');
  let relaySecret = $state('');
  let relaySaving = $state(false);
  let relayMsg = $state('');
  let relayOk = $state(true);
  let relaySynced = false;
  $effect(() => {
    // 首次拿到 config 时预填 url;secret 不预填(敏感)。
    if (!relaySynced && $config) {
      relayUrl = $config.relay?.url ?? '';
      relaySynced = true;
    }
  });
  async function onSaveRelay() {
    const url = relayUrl.trim();
    const secret = relaySecret.trim();
    const hasSavedSecret = Boolean($config?.relay?.secret);
    if (!url) {
      relayOk = false;
      relayMsg = '请填写 Mac 中转地址';
      return;
    }
    if (!secret && !hasSavedSecret) {
      relayOk = false;
      relayMsg = '首次连接需要填写 Mac 端密钥';
      return;
    }
    relaySaving = true;
    relayMsg = '';
    relayOk = true;
    try {
      await setRelayConfig(url, secret, true);
      relaySecret = '';
      relayOk = true;
      relayMsg = '已保存并连接';
    } catch (e) {
      relayOk = false;
      relayMsg = `失败:${e}`;
    } finally {
      relaySaving = false;
    }
  }

  async function onDisableRelay() {
    relaySaving = true;
    relayMsg = '';
    relayOk = true;
    try {
      await setRelayConfig(relayUrl.trim(), '', false);
      relayOk = true;
      relayMsg = '已停用中转，切回本机直连';
    } catch (e) {
      relayOk = false;
      relayMsg = `失败:${e}`;
    } finally {
      relaySaving = false;
    }
  }

  // --- 主屏小组件(仅移动端)---
  let widgetMsg = $state('');
  async function onAddWidget(kind: 'single' | 'double') {
    widgetMsg = '';
    try {
      const ok = kind === 'double' ? await requestPinDoubleWidget() : await requestPinWidget();
      widgetMsg = ok ? '已请求,按系统提示确认添加' : '桌面未接受请求';
    } catch (e) {
      widgetMsg = `${e}`;
    }
  }
</script>

<div class="settings-root">
  {#if $config}
    {#if $mobile}
      <PairingView compact />
    {:else}
      <!-- Mac 中转:从 Mac 拉用量，支持启停切换并保留本机代理配置。 -->
      <div class="panel">
        <div class="relay-header">
          <span class="label-semibold" style="font-size:12px;color:rgba(255,255,255,0.96);">Mac 中转（从 Mac 取用量）</span>
          {#if $config.relay?.enabled}
            <span class="relay-active-badge">已启用</span>
          {/if}
        </div>
        <div class="cred-form" style="margin-top:8px;">
          <input class="cred-input" type="text" placeholder="Mac 地址 http://100.x.x.x:8787" bind:value={relayUrl} />
          <input class="cred-input" type="password" placeholder={$config.relay?.secret ? '密钥 secret（已保存，可留空）' : '密钥 secret'} bind:value={relaySecret} />
          <div class="cred-actions">
            <button type="button" class="cred-save" disabled={relaySaving} onclick={onSaveRelay}>
              {relaySaving ? '处理中…' : '保存并连接'}
            </button>
            {#if $config.relay?.enabled}
              <button type="button" class="cred-secondary" disabled={relaySaving} onclick={onDisableRelay}>
                停用中转
              </button>
            {/if}
            {#if relayMsg}
              <span class="cred-msg" style="color: {relayOk ? '#3FB950' : '#F85149'};">{relayMsg}</span>
            {/if}
          </div>
          <span class="hint">启用后直接显示 Mac 算好的用量，密钥已保存后改地址可留空；可随时停用中转切回本机直连。</span>
        </div>
      </div>
    {/if}

    {#if $mobile}
      <!-- 主屏小组件 -->
      <div class="panel">
        <div class="cred-actions">
          <button type="button" class="cred-save" onclick={() => onAddWidget('single')}>添加 2x1 小组件</button>
          <button type="button" class="cred-save" onclick={() => onAddWidget('double')}>添加 2x2 小组件</button>
          {#if widgetMsg}
            <span class="cred-msg" style="color: rgba(255,255,255,0.7);">{widgetMsg}</span>
          {/if}
        </div>
        <span class="hint">把用量小组件固定到桌面;也可长按桌面→微件→TokenDeck 手动添加。</span>
      </div>
    {/if}

    <!-- 智能分流展示开关 -->
    <div class="panel">
      <label class="checkbox-row">
        <input
          type="checkbox"
          checked={$config.display?.showRoutingCard ?? true}
          onchange={onShowRoutingCard}
        />
        <span class="label-semibold" style="font-size: 12px; color: rgba(255,255,255,0.96);">显示智能分流建议</span>
      </label>
      <span class="hint" style="display: block; margin-top: 6px;">
        在列表顶部展示 Gemini / Claude / Codex 三池实时水位与分流建议（只读）。
      </span>
    </div>

    {#if $mobile}
      <div class="panel">
        <span class="hint">渠道、排序、显示选项与告警设置自动跟随 Mac。请在 Mac 修改，手机刷新后生效。</span>
      </div>
    {:else}
      <!-- Alerts panel: 5h & weekly independent threshold + rule -->
      <div class="panel">
        <div class="alerts-header">
          <label class="checkbox-row">
            <input
              type="checkbox"
              checked={$config.alerts.enabled}
              onchange={onAlertsEnabled}
            />
            <span class="label-semibold" style="font-size: 12px; color: rgba(255,255,255,0.96);">订阅号告警</span>
          </label>
        </div>

        <div class="alerts-body" style="opacity: {$config.alerts.enabled ? 1 : 0.55};">
          {#each ALERT_WINDOWS as meta (meta.kind)}
            {@const wcfg = resolveWindowAlert($config.alerts, meta.kind)}
            {@const rowEnabled = $config.alerts.enabled && wcfg.enabled}
            {@const displayThreshold = draftThresholds[meta.kind] ?? wcfg.threshold}
            <div class="window-alert-group" style="opacity: {rowEnabled ? 1 : 0.58};">
              <label class="checkbox-row">
                <input
                  type="checkbox"
                  checked={wcfg.enabled}
                  disabled={!$config.alerts.enabled}
                  onchange={(e) => onWindowAlertEnabled(meta.kind, e)}
                />
                <span class="alert-dot" style="background-color: {meta.dotColor};"></span>
                <span class="label-semibold" style="font-size: 11px; color: rgba(255,255,255,0.92);">
                  {meta.title}
                </span>
              </label>

              <div class="threshold-row">
                <span class="label-medium" style="font-size: 11px; color: rgba(255,255,255,0.82);">阈值</span>
                <span class="label-semibold tabular" style="font-size: 11px; color: rgba(255,255,255,0.9);">
                  {Math.round(displayThreshold)}%
                </span>
              </div>
              <input
                type="range"
                min="0"
                max="100"
                step="5"
                value={displayThreshold}
                oninput={(e) => onWindowThresholdInput(meta.kind, e)}
                onchange={(e) => onWindowThresholdCommit(meta.kind, e)}
                disabled={!rowEnabled}
                class="slider"
              />

              <div class="rule-row">
                {#each ALL_RULES as rule}
                  <button
                    type="button"
                    class="rule-btn"
                    class:rule-btn-active={wcfg.rule === rule}
                    disabled={!rowEnabled}
                    onclick={() => onWindowRuleChange(meta.kind, rule)}
                  >
                    {ruleLabel(rule)}
                  </button>
                {/each}
              </div>
            </div>
          {/each}

          <!-- Cooldown stepper -->
          <div class="stepper-row">
            <span class="label-medium tabular" style="font-size: 11px; color: rgba(255,255,255,0.86);">
              冷却 {Math.max(1, Math.floor($config.alerts.cooldownSeconds / 60))} 分钟
            </span>
            <div class="stepper-btns">
              <button
                type="button"
                class="stepper-btn"
                disabled={!$config.alerts.enabled || Math.max(1, Math.floor($config.alerts.cooldownSeconds / 60)) <= 1}
                onclick={() => onCooldownChange(-5)}
              >−</button>
              <button
                type="button"
                class="stepper-btn"
                disabled={!$config.alerts.enabled || Math.max(1, Math.floor($config.alerts.cooldownSeconds / 60)) >= 240}
                onclick={() => onCooldownChange(5)}
              >+</button>
            </div>
          </div>
        </div>
      </div>

      <!-- Service list label -->
      <span class="label-semibold" style="font-size: 12px; color: rgba(255,255,255,0.92); padding: 0 2px;">渠道商</span>

      <!-- Single-scroll service list (no nested overflow container) -->
      <div class="service-list">
        {#each $config.services as cfg, index (cfg.id)}
          {@const isEnabled = cfg.enabled}
          {@const isFirst = index === 0}
          {@const isLast = index === $config.services.length - 1}
          {@const options = displayOptions(cfg)}
          {@const dotColor = displayAccent(cfg.accent, cfg.id)}

          <div class="panel service-row">
            <!-- Service header: checkbox + title + category badge + move buttons -->
            <div class="service-header">
              <label class="checkbox-row" style="flex: 1; min-width: 0;">
                <input
                  type="checkbox"
                  checked={cfg.enabled}
                  onchange={(e) => onServiceEnabled(cfg.id, e)}
                />
                <span
                  class="accent-dot"
                  style="background-color: {dotColor};"
                ></span>
                <span
                  class="label-semibold"
                  style="font-size: 12px; color: rgba(255,255,255,{isEnabled ? 0.96 : 0.58}); white-space: nowrap; overflow: hidden; text-overflow: ellipsis;"
                >{cfg.title}</span>
                <span
                  class="category-badge"
                  style="color: rgba(255,255,255,{isEnabled ? 0.72 : 0.38});"
                >
                  {cfg.category === 'subscription' ? '订阅号' : 'API 用量'}
                </span>
              </label>

              <div class="move-btns">
                <button
                  type="button"
                  class="move-btn"
                  disabled={isFirst}
                  style="color: rgba(255,255,255,{isFirst ? 0.28 : 0.86});"
                  title="上移"
                  onclick={() => onMoveService(cfg.id, -1)}
                >▲</button>
                <button
                  type="button"
                  class="move-btn"
                  disabled={isLast}
                  style="color: rgba(255,255,255,{isLast ? 0.28 : 0.86});"
                  title="下移"
                  onclick={() => onMoveService(cfg.id, 1)}
                >▼</button>
              </div>
            </div>

            <!-- Display options grid -->
            <div class="display-grid" style="opacity: {isEnabled ? 1 : 0.68};">
              {#each options as opt}
                <label class="checkbox-row">
                  <input
                    type="checkbox"
                    checked={displayIsEnabled(cfg, opt.key)}
                    disabled={!isEnabled}
                    onchange={(e) => onDisplayContent(cfg.id, opt.key, e)}
                  />
                  <span
                    class="label-medium"
                    style="font-size: 11px; color: rgba(255,255,255,{isEnabled ? 0.86 : 0.42});"
                  >{opt.label}</span>
                </label>
              {/each}
            </div>
          </div>
        {/each}
      </div>

      <span class="hint">保存到 %APPDATA%\usage-bar\config.json</span>
    {/if}
  {:else}
    <span class="hint">加载中…</span>
  {/if}
</div>

<style>
.settings-root {
  display: flex;
  flex-direction: column;
  gap: 10px;
  padding: 2px 0 6px;
}

/* Panel: bg rgba(0,0,0,0.24) + 1px rgba(255,255,255,0.16) border, radius 8 */
.panel {
  background: rgba(0, 0, 0, 0.24);
  border: 1px solid rgba(255, 255, 255, 0.16);
  border-radius: 8px;
  padding: 10px;
}

.alerts-header {
  margin-bottom: 9px;
}

.alerts-body {
  display: flex;
  flex-direction: column;
  gap: 9px;
  transition: opacity 0.15s;
}

.window-alert-group {
  display: flex;
  flex-direction: column;
  gap: 7px;
  padding: 8px;
  border-radius: 6px;
  background: rgba(255, 255, 255, 0.05);
  transition: opacity 0.15s;
}

.alert-dot {
  display: inline-block;
  width: 8px;
  height: 8px;
  border-radius: 50%;
  flex-shrink: 0;
}

.threshold-row {
  display: flex;
  justify-content: space-between;
  align-items: center;
}

.slider {
  width: 100%;
  accent-color: #0A84FF;
}

/* Segmented rule picker */
.rule-row {
  display: flex;
  border-radius: 6px;
  overflow: hidden;
  border: 1px solid rgba(255, 255, 255, 0.14);
}

.rule-btn {
  flex: 1;
  padding: 5px 6px;
  font-size: 10px;
  font-weight: 500;
  background: rgba(255, 255, 255, 0.06);
  color: rgba(255, 255, 255, 0.7);
  border: none;
  cursor: pointer;
  transition: background 0.12s, color 0.12s;
}

.rule-btn:not(:last-child) {
  border-right: 1px solid rgba(255, 255, 255, 0.14);
}

.rule-btn-active {
  background: rgba(255, 255, 255, 0.18);
  color: rgba(255, 255, 255, 0.96);
  font-weight: 600;
}

.rule-btn:disabled {
  cursor: default;
}

/* Cooldown stepper */
.stepper-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
}

.stepper-btns {
  display: flex;
  gap: 4px;
}

.stepper-btn {
  width: 24px;
  height: 24px;
  border-radius: 4px;
  border: 1px solid rgba(255, 255, 255, 0.16);
  background: rgba(255, 255, 255, 0.07);
  color: rgba(255, 255, 255, 0.86);
  font-size: 14px;
  font-weight: 600;
  cursor: pointer;
  display: flex;
  align-items: center;
  justify-content: center;
  line-height: 1;
}

.stepper-btn:disabled {
  opacity: 0.4;
  cursor: default;
}

/* Service list: flows naturally inside outer .body-scroll (no nested scrollbar) */
.service-list {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.service-header {
  display: flex;
  align-items: center;
  gap: 8px;
  margin-bottom: 8px;
}

.accent-dot {
  display: inline-block;
  width: 8px;
  height: 8px;
  border-radius: 50%;
  flex-shrink: 0;
}

.category-badge {
  font-size: 9px;
  font-weight: 500;
  padding: 1px 5px;
  background: rgba(255, 255, 255, 0.09);
  border-radius: 9999px;
  white-space: nowrap;
  flex-shrink: 0;
}

.move-btns {
  display: flex;
  flex-direction: column;
  gap: 2px;
  flex-shrink: 0;
}

.move-btn {
  background: none;
  border: none;
  cursor: pointer;
  font-size: 10px;
  font-weight: 600;
  padding: 2px 4px;
  line-height: 1;
  border-radius: 4px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}

.move-btn:disabled {
  cursor: default;
}

/* Display options grid: adaptive min 86px columns, gap 6px, indent 18px */
.display-grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(86px, 1fr));
  gap: 6px;
  padding-left: 18px;
  transition: opacity 0.15s;
}

/* Shared checkbox + label layout */
.checkbox-row {
  display: flex;
  align-items: center;
  gap: 6px;
  cursor: pointer;
}

.checkbox-row input[type='checkbox'] {
  accent-color: #0A84FF;
  flex-shrink: 0;
  cursor: pointer;
}

.label-semibold {
  font-weight: 600;
}

.label-medium {
  font-weight: 500;
}

.tabular {
  font-variant-numeric: tabular-nums;
}

.hint {
  font-size: 10px;
  color: #86868B;
}

.cred-form {
  display: flex;
  flex-direction: column;
  gap: 6px;
  margin-top: 8px;
}

.cred-input {
  width: 100%;
  padding: 6px 8px;
  font-size: 11px;
  color: rgba(255, 255, 255, 0.92);
  background: rgba(255, 255, 255, 0.06);
  border: 1px solid rgba(255, 255, 255, 0.16);
  border-radius: 5px;
  outline: none;
}

.cred-input::placeholder {
  color: rgba(255, 255, 255, 0.4);
}

.cred-input:focus {
  border-color: rgba(10, 132, 255, 0.7);
}

.cred-actions {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 8px;
}

.relay-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.relay-active-badge {
  font-size: 10px;
  font-weight: 600;
  color: #3FB950;
  background: rgba(63, 185, 80, 0.14);
  border: 1px solid rgba(63, 185, 80, 0.3);
  border-radius: 9999px;
  padding: 1px 6px;
}

.cred-save {
  padding: 6px 12px;
  font-size: 11px;
  font-weight: 600;
  color: white;
  background: #0a84ff;
  border: none;
  border-radius: 6px;
  cursor: pointer;
}

.cred-secondary {
  padding: 6px 10px;
  font-size: 11px;
  font-weight: 600;
  color: rgba(255, 255, 255, 0.88);
  background: rgba(255, 255, 255, 0.1);
  border: 1px solid rgba(255, 255, 255, 0.18);
  border-radius: 6px;
  cursor: pointer;
}

.cred-save:disabled,
.cred-secondary:disabled {
  opacity: 0.55;
  cursor: default;
}

.cred-msg {
  font-size: 10px;
  font-weight: 500;
}

/* 移动端触控热区 >= 40px */
:global(.is-mobile) .checkbox-row,
:global(.is-mobile) .rule-btn,
:global(.is-mobile) .cred-save,
:global(.is-mobile) .cred-input {
  min-height: 40px;
}

:global(.is-mobile) .stepper-btn,
:global(.is-mobile) .move-btn {
  min-width: 40px;
  min-height: 40px;
  font-size: 14px;
}

:global(.is-mobile) .move-btns {
  flex-direction: row;
  gap: 4px;
}

@media (pointer: coarse) {
  .checkbox-row,
  .rule-btn,
  .cred-save,
  .cred-secondary,
  .cred-input {
    min-height: 40px;
  }

  .stepper-btn,
  .move-btn {
    min-width: 40px;
    min-height: 40px;
    font-size: 14px;
  }

  .move-btns {
    flex-direction: row;
    gap: 4px;
  }
}
</style>
