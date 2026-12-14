<script lang="ts">
  import { barColor } from '$lib/theme';

  interface Props {
    pct: number;
    unstarted?: boolean;
  }
  let { pct, unstarted = false }: Props = $props();

  const clamped = $derived(Number.isFinite(pct) ? Math.round(Math.min(100, Math.max(0, pct))) : 0);
  const fill = $derived(barColor(clamped));
</script>

<!-- 7px tall progress bar; unstarted uses dashed low-saturation track -->
<div class="track" class:unstarted>
  {#if !unstarted}
    <div class="fill" style="width: {clamped}%; background-color: {fill};"></div>
  {/if}
</div>

<style>
.track {
  position: relative;
  width: 100%;
  height: 7px;
  background: rgba(255, 255, 255, 0.12);
  border-radius: 4px;
  overflow: hidden;
}

.track.unstarted {
  background: rgba(255, 255, 255, 0.04);
  border: 1px dashed rgba(255, 255, 255, 0.24);
}

.fill {
  position: absolute;
  top: 0;
  left: 0;
  height: 100%;
  border-radius: 4px;
  transition: width 0.4s ease-out;
}
</style>
