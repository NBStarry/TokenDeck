<script lang="ts">
  import type { APIInfo, ServiceDisplayOptions } from '$lib/types';

  let { info, accent, display }: { info: APIInfo; accent: string; display: ServiceDisplayOptions } = $props();

  function resetCycleLabel(reset: string): string {
    if (reset === 'daily') return '每日';
    if (reset === 'weekly') return '每周';
    if (reset === 'monthly') return '每月';
    return reset;
  }

  function formatQuotaReset(raw: string): string {
    if (!raw) return '';
    const date = new Date(raw);
    return Number.isFinite(date.getTime()) ? date.toLocaleString() : raw;
  }
</script>

<div class="provider">
  {#if info.openRouter}
    {@const router = info.openRouter}
    <div class="section">
      <span class="label-title">{router.scope === 'account' ? '账户额度 · USD' : '当前 Key · USD'}</span>
      {#if display.balance}
        {#if router.remaining != null && Number.isFinite(router.remaining)}
          <strong class="metric-openrouter tabular" style:color={accent}>
            {router.scope === 'account' ? '账户余额' : 'Key 剩余额度'} ${router.remaining.toFixed(2)}
          </strong>
        {:else}
          <small>{router.limit == null ? 'Key 未设限额' : 'Key 剩余额度未知'}</small>
        {/if}
        {#if router.limit != null && Number.isFinite(router.limit)}
          <small class="tabular">Key 限额 ${router.limit.toFixed(2)}</small>
        {/if}
      {/if}
      {#if display.used}
        <small class="tabular">
          {router.scope === 'account' ? '账户累计消耗' : 'Key 累计消耗'} ${router.used.toFixed(2)}
        </small>
      {/if}
      {#if !display.balance && !display.used}
        <small>额度展示已关闭</small>
      {/if}
      {#if router.scope === 'key'}
        {#if router.reset}
          <small>Key 限额重置周期：{resetCycleLabel(router.reset)}</small>
        {/if}
        <small>账户总余额需使用管理 Key 查询</small>
      {/if}
    </div>
  {/if}

  {#if info.quotas}
    {#each info.quotas as quota (quota.id)}
      <div class="quota">
        <span>{quota.name} · 每日额度</span>
        {#if display.balance}
          <span class="tabular" style:color={accent}>
            剩余 {quota.remaining.toLocaleString()} / {quota.total.toLocaleString()}
          </span>
        {/if}
        {#if display.used}
          <small class="tabular">
            已用 {quota.used.toLocaleString()} · {quota.total > 0 ? `${Math.min(100, Math.max(0, (quota.used / quota.total) * 100)).toFixed(1)}%` : '比例不可用'}
          </small>
        {/if}
        {#if display.resetCountdown && quota.resetsAt}
          <small class="tabular">重置：{formatQuotaReset(quota.resetsAt)}</small>
        {/if}
      </div>
    {/each}
    {#if !display.balance && !display.used}
      <small>额度展示已关闭</small>
    {/if}
  {/if}

  {#if info.balances}
    {#if display.balance}
      {#each info.balances as balance}
        <div class="balance">
          <span>总余额 · {balance.currency}</span>
          <strong class="tabular" style:color={accent}>{balance.total.toFixed(2)}</strong>
          <small class="tabular">充值余额 {balance.toppedUp.toFixed(2)} · 赠金余额 {balance.granted.toFixed(2)}</small>
        </div>
      {/each}
    {/if}
    {#if info.isAvailable === false}
      <span class="warning">余额不足，当前不可调用</span>
    {:else if !display.balance}
      <small>余额展示已关闭</small>
    {/if}
  {/if}

  {#if info.models}
    <span style:color={accent}>密钥查询正常</span>
    <small>暂不提供额度查询</small>
    {#if display.models}
      {#if info.models.length === 0}
        <small>暂无授权模型</small>
      {:else}
        <details>
          <summary>授权模型 · {info.models.length}</summary>
          <div class="models">
            {#each info.models as model}
              <div>{model}</div>
            {/each}
          </div>
        </details>
      {/if}
    {/if}
  {/if}
</div>

<style>
.provider,
.section,
.balance,
.quota {
  display: flex;
  flex-direction: column;
  gap: 7px;
  font-size: 12px;
  color: #D8D8DA;
}

.label-title {
  color: #D8D8DA;
  font-size: 11px;
}

.balance strong {
  font-size: 24px;
  line-height: 1.2;
}

.metric-openrouter {
  font-size: 18px;
  font-weight: 600;
  line-height: 1.25;
}

.tabular {
  font-variant-numeric: tabular-nums;
}

small {
  color: #8E8E93;
  font-size: 11px;
  overflow-wrap: anywhere;
}

.warning {
  color: #D29922;
}

summary {
  cursor: pointer;
  padding: 8px 0;
}

.models {
  max-height: 180px;
  overflow-y: auto;
  overflow-wrap: anywhere;
  line-height: 1.8;
}

:global(.is-mobile) summary {
  min-height: 40px;
  display: flex;
  align-items: center;
}

@media (pointer: coarse) {
  summary {
    min-height: 40px;
    display: flex;
    align-items: center;
  }
}
</style>
