<script lang="ts">
  import { bridge } from '$lib/bridge';
  import { meteringStore } from '$lib/stores/params.svelte';
  import { BUFFER_SIZES, bufferNow, bufferSizeForLatency, queuedFrames } from '$lib/utils/buffer';

  const SIZES = BUFFER_SIZES;

  let audioMs = $derived(meteringStore.audioLatencyMs);

  // The engine says its block size and rate (#540); an older engine only its
  // output latency (the frames queued in the device, two periods or three
  // at 32 frames), from which the size was guessed at 48 kHz.
  let runtime = $derived(meteringStore.runtime);
  let rateKhz = $derived(runtime && runtime.sampleRate > 0 ? runtime.sampleRate / 1000 : 48);
  let activeSize = $derived(runtime && runtime.blockFrames > 0 ? runtime.blockFrames : bufferSizeForLatency(audioMs));

  // In a plugin the size is the host's. The row shows it and says so.
  let fromHost = $derived(meteringStore.bufferFromHost);

  function setSize(frames: number): void {
    bridge.setBufferSize(frames);
  }

  function latencyLabel(frames: number): string {
    return (queuedFrames(frames) / rateKhz).toFixed(1);
  }
</script>

<div class="buffer-selector" class:from-host={fromHost} role="radiogroup" aria-label="Audio Buffer Size" aria-disabled={fromHost}>
  <span class="buf-label">Buffer</span>
  {#each SIZES as size}
    <button
      class="buf-btn"
      role="radio"
      aria-checked={activeSize === size}
      data-testid="btn-buffer-{size}"
      class:active={activeSize === size}
      class:danger={size <= 64}
      class:extreme={size <= 32}
      disabled={fromHost}
      onclick={() => setSize(size)}
      title={fromHost
        ? 'The buffer size of the host. Set it there.'
        : `${size} frames a period, ${latencyLabel(size)} ms queued in the device at ${rateKhz} kHz`}
    >
      {size}
    </button>
  {/each}
  <span
    class="buf-ms"
    data-testid="label-buffer-now"
    data-test-text
    title={!fromHost
      ? 'What the device keeps queued'
      : activeSize > 0
        ? `The host plays blocks of ${activeSize} samples, ${(activeSize / rateKhz).toFixed(1)} ms at ${rateKhz} kHz`
        : 'The host has played nothing yet'}>{bufferNow(fromHost, activeSize, audioMs)}</span>
</div>

<style>
/* ══ BUFFERSELECTOR ════════════════════════════════════════
 * WAS: Audio Buffer-Größe Auswahl (32/64/128/256/512/1024)
 * STIL: .buf-btn, .buffer-strip
 * FIXIERT: Button-Reihe, Höhe 23px
 * BODY: Aktiver Buffer-Wert
 * ══════════════════════════════════════════════════════════ */
  .buffer-selector {
    display: flex;
    align-items: center;
    gap: 3px;
    padding: 2px 8px;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    flex: 0 0 auto !important;
    height: auto !important;
  }

  .buf-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-dim);
    margin-right: 4px;
    white-space: nowrap;
  }

  .buf-btn {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    padding: 1px 5px;
    border: 1px solid var(--border-subtle, rgba(255,255,255,0.08));
    border-radius: 3px;
    background: transparent;
    color: var(--text-dim);
    cursor: pointer;
    transition: all 0.15s;
  }

  .buf-btn:hover {
    background: rgba(255, 255, 255, 0.06);
    color: var(--text-secondary);
  }

  .buffer-selector.from-host .buf-btn {
    cursor: default;
  }

  .buffer-selector.from-host .buf-btn:not(.active):hover {
    background: transparent;
    color: var(--text-dim);
  }

  .buf-btn.active {
    background: rgba(68, 204, 68, 0.15);
    border-color: rgba(68, 204, 68, 0.4);
    color: #44cc44;
  }

  .buf-btn.active.danger {
    background: rgba(255, 170, 0, 0.15);
    border-color: rgba(255, 170, 0, 0.4);
    color: #ffaa00;
  }

  .buf-btn.active.extreme {
    background: rgba(255, 68, 68, 0.15);
    border-color: rgba(255, 68, 68, 0.4);
    color: #ff4444;
  }

  .buf-ms {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-secondary);
    margin-left: 4px;
    min-width: 32px;
    text-align: right;
  }
</style>
