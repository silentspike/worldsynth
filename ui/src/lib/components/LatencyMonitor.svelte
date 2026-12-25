<script lang="ts">
  import { meteringStore } from '$lib/stores/params.svelte';

  let audioMs = $derived(meteringStore.audioLatencyMs);
  let wsMs = $derived(meteringStore.wsRttMs);
  // MIDI-to-sound estimate: USB (~1ms) + poll (0.5ms) + network one-way + audio buffer
  let midiMs = $derived(1.5 + wsMs / 2 + audioMs);
  let totalMs = $derived(audioMs + wsMs);

  let audioColor = $derived(audioMs > 20 ? '#ff4444' : audioMs > 10 ? '#ffaa00' : '#44cc44');
  let wsColor = $derived(wsMs > 50 ? '#ff4444' : wsMs > 20 ? '#ffaa00' : '#44cc44');
  let midiColor = $derived(midiMs > 25 ? '#ff4444' : midiMs > 12 ? '#ffaa00' : '#44cc44');

  /** In ms, of one width from 0.0 to 999: the bar keeps its place. */
  function shown(ms: number): string {
    return ms < 99.95 ? ms.toFixed(1) : Math.round(Math.min(ms, 999)).toString();
  }
</script>

<div class="latency-monitor" aria-label="Latency Monitor">
  <span class="lat-row" title="Latency of the audio buffer (size / sample rate)">
    <span class="lat-label">Audio</span>
    <span class="lat-value" style:color={audioColor}>{shown(audioMs)}</span>
  </span>
  <span class="lat-row" title="Round trip between the window and the engine">
    <span class="lat-label">Net</span>
    <span class="lat-value" style:color={wsColor}>{shown(wsMs)}</span>
  </span>
  <span class="lat-row" title="From the MIDI key to the audio output (estimated)">
    <span class="lat-label">MIDI</span>
    <span class="lat-value" style:color={midiColor}>{shown(midiMs)}</span>
  </span>
  <span class="lat-row" title="Both together (audio and net)">
    <span class="lat-label">Total</span>
    <span class="lat-value lat-total">{shown(totalMs)}</span>
  </span>
  <span class="lat-label lat-unit">ms</span>
</div>

<style>
/* ══ LATENCYMONITOR ════════════════════════════════════════
 * WAS: Audio/WS/MIDI Latenz-Anzeige
 * STIL: .latency-monitor, .lat-row
 * FIXIERT: zwei Zeilen zu 13px, eine Breite bis 999 ms
 * BODY: Latenz-Werte in ms
 * ══════════════════════════════════════════════════════════ */
  .latency-monitor {
    /* Two above two: in one line they ran under the button beside them. */
    display: grid;
    grid-template-rows: 13px 13px;
    grid-auto-flow: column;
    align-items: center;
    column-gap: 5px;
  }

  .lat-row {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 3px;
  }

  .lat-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-dim);
    letter-spacing: 0.03em;
    white-space: nowrap;
  }

  .lat-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    min-width: 4ch;
    text-align: right;
    white-space: nowrap;
  }

  .lat-unit {
    grid-row: 1 / 3;
  }

  .lat-total {
    color: var(--text-secondary);
  }
</style>
