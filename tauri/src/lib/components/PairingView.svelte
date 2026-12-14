<script lang="ts">
  import { onDestroy } from 'svelte';
  import { config } from '$lib/store';
  import { pairRelay } from '$lib/api';
  import { scan, cancel, checkPermissions, requestPermissions, openAppSettings, Format } from '@tauri-apps/plugin-barcode-scanner';

  let { compact = false }: { compact?: boolean } = $props();
  let busy = $state(false);
  let scanning = $state(false);
  let message = $state('');
  let failed = $state(false);
  let denied = $state(false);
  let pastedCode = $state('');
  let cancelled = false;

  function endCamera() {
    scanning = false;
    if (typeof document !== 'undefined') document.documentElement.classList.remove('pairing-camera');
  }

  async function importCode(code: string) {
    message = '正在连接 Mac 并同步配置…';
    await pairRelay(code);
    pastedCode = '';
    message = '已连接，配置与用量已同步。';
  }

  async function startScan() {
    if (busy) return;
    busy = true;
    failed = false;
    denied = false;
    cancelled = false;
    message = '';
    try {
      let permission = await checkPermissions();
      if (permission !== 'granted') permission = await requestPermissions();
      if (permission !== 'granted') {
        denied = true;
        throw new Error('请允许相机权限后扫码，也可粘贴配对码。');
      }
      scanning = true;
      document.documentElement.classList.add('pairing-camera');
      const result = await scan({ formats: [Format.QRCode], cameraDirection: 'back', windowed: true });
      endCamera();
      if (!cancelled) await importCode(result.content);
    } catch (error) {
      if (!cancelled) { failed = true; message = String(error); }
    } finally {
      endCamera();
      busy = false;
    }
  }

  async function cancelScan() {
    cancelled = true;
    try { await cancel(); } finally { endCamera(); busy = false; message = '已取消，可重新扫码。'; }
  }

  async function pastePairing() {
    if (busy || !pastedCode.trim()) return;
    busy = true;
    failed = false;
    try { await importCode(pastedCode.trim()); }
    catch (error) { failed = true; message = String(error); }
    finally { busy = false; }
  }

  onDestroy(() => {
    if (scanning) { cancelled = true; void cancel().catch(() => {}); }
    endCamera();
  });
</script>

<section class="pairing" class:compact>
  <div class="mark" aria-hidden="true">▦</div>
  <h1>{compact && $config?.relay?.enabled ? '已连接 Mac' : '把 Mac 用量带到手机'}</h1>
  <p>在 Mac TokenDeck 设置中生成配对二维码。扫码后，渠道、显示设置和用量自动同步。</p>
  {#if compact && $config?.relay?.enabled}
    <p class="address">{$config.relay.url}</p>
  {:else}
    <ol><li>打开 Mac TokenDeck → 设置 → 连接手机</li><li>选择连接方式，生成配对二维码</li><li>点击下方按钮，扫描 Mac 上的二维码</li></ol>
  {/if}
  <button class="primary" disabled={busy} onclick={startScan}>{busy ? '连接中…' : compact && $config?.relay?.enabled ? '重新扫码连接' : '扫码连接 Mac'}</button>
  <p class="hint">同一局域网可直接连接；跨网络时，请先让两台设备连接 Tailscale。Mac TokenDeck 需保持运行。</p>
  {#if message}<p role="status" class:error={failed}>{message}</p>{/if}
  {#if denied}<button class="secondary" onclick={() => openAppSettings()}>打开相机权限设置</button>{/if}
  <details><summary>无法扫码？粘贴配对码</summary>
    <label for="pairing-code">配对码</label>
    <textarea id="pairing-code" autocomplete="off" spellcheck="false" bind:value={pastedCode} placeholder="粘贴 Mac 生成的完整配对码"></textarea>
    <button class="secondary" disabled={busy || !pastedCode.trim()} onclick={pastePairing}>连接并同步</button>
  </details>
</section>

{#if scanning}
  <div class="scanner-overlay">
    <p>将 Mac 上的配对二维码放入框内</p>
    <div class="scan-frame"></div>
    <button class="secondary" onclick={cancelScan}>取消扫码</button>
  </div>
{/if}

<style>
  .pairing { padding: 24px 18px; border: 1px solid #343438; border-radius: 20px; background: #1c1c1f; color: #f5f5f7; display: flex; flex-direction: column; gap: 16px; margin: auto 0; }
  .compact { padding: 18px; margin: 0; }
  .mark { font-size: 40px; color: #72dbb6; }
  .compact .mark { display: none; }
  h1 { font-size: 24px; line-height: 1.3; }
  .compact h1 { font-size: 18px; }
  p, li { font-size: 14px; line-height: 1.65; color: #c9c9d0; overflow-wrap: anywhere; }
  ol { padding-left: 20px; display: grid; gap: 10px; }
  .hint { font-size: 12px; color: #9b9ba6; }
  .address { font-size: 12px; }
  button { min-height: 48px; padding: 12px 18px; border-radius: 12px; border: 0; font-weight: 600; font-size: 15px; }
  .primary { background: #72dbb6; color: #10251e; }
  .secondary { color: white; background: #38383f; }
  button:disabled { opacity: .5; }
  details { font-size: 12px; color: #aaaab4; }
  summary { min-height: 44px; padding: 12px 0; }
  label { display: block; }
  textarea { width: 100%; min-height: 80px; border-radius: 8px; border: 1px solid #52525b; background: #141416; color: white; padding: 10px; margin: 8px 0; }
  .error { color: #ff9898; }
  :global(html.pairing-camera), :global(html.pairing-camera body), :global(html.pairing-camera .root) { background: transparent !important; }
  :global(html.pairing-camera .root) { visibility: hidden; }
  .scanner-overlay { visibility: visible; position: fixed; inset: 0; z-index: 999; display: flex; align-items: center; justify-content: center; flex-direction: column; gap: 28px; padding: 24px; background: #0003; }
  .scanner-overlay p { color: white; background: #0009; padding: 12px; border-radius: 12px; }
  .scan-frame { width: min(72vw, 300px); aspect-ratio: 1; border: 3px solid #72dbb6; border-radius: 24px; }
</style>
