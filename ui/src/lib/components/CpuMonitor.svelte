<script lang="ts">
  import { meteringStore } from '$lib/stores/params.svelte';
  import { audioErrorStore } from '$lib/stores/audioErrors.svelte';

  // What the engine measured (#540): the load of its last block against the
  // time the block had (its frames at its rate), the longest block since it
  // started, the blocks that took longer than they had and the underruns of
  // the device. "XR:0" stood here for ever, and the CPU figure was against
  // 128 frames at 48 kHz whatever the engine ran.
  let runtime = $derived(meteringStore.runtime);
  let cpuPercent = $derived(Math.min(999, Math.round(meteringStore.cpu * 100)));
  let budgetNs = $derived(runtime && runtime.sampleRate > 0 ? (runtime.blockFrames / runtime.sampleRate) * 1e9 : 0);
  let peakPercent = $derived(runtime && budgetNs > 0 ? Math.round((runtime.blockMaxNs / budgetNs) * 100) : null);
  let xruns = $derived(runtime ? runtime.lateBlocks + runtime.deviceXruns : null);
  let xrunTitle = $derived(runtime
    ? `${runtime.lateBlocks} blocks took longer than they had, ${runtime.deviceXruns} underruns of the device`
    : 'The engine does not say');
  let cpuTitle = $derived(runtime
    ? `Last block ${(runtime.blockNs / 1000).toFixed(0)} µs of ${(budgetNs / 1000).toFixed(0)} µs (${runtime.blockFrames} frames at ${runtime.sampleRate} Hz); longest since the start ${peakPercent ?? 0}%; ${runtime.voices} voices`
    : 'CPU load of the last block');

  let barColor = $derived(
    cpuPercent > 80 ? '#ff4444' :
    cpuPercent > 50 ? '#ffaa00' :
    '#44cc44'
  );
</script>

<div class="cpu-monitor" aria-label="CPU Monitor">
  <span class="cpu-label">CPU</span>
  <div
    class="cpu-bar"
    role="meter"
    aria-valuenow={cpuPercent}
    aria-valuemin={0}
    aria-valuemax={100}
    aria-label="CPU usage {cpuPercent}%"
  >
    <div
      class="cpu-fill"
      style:transform="translateX({Math.min(cpuPercent, 100) - 100}%)"
      style:background={barColor}
    ></div>
  </div>
  <span class="cpu-value" title={cpuTitle} data-testid="label-cpu" data-test-text>{cpuPercent}%</span>
  <span class="xrun-counter" class:bad={(xruns ?? 0) > 0} title={xrunTitle} data-testid="label-xruns" data-test-text>XR:{xruns ?? '–'}</span>
  <span class="xrun-counter" class:bad={audioErrorStore.total > 0} title={audioErrorStore.text} data-testid="label-audio-errors" data-test-text>ERR:{audioErrorStore.count}</span>
  <!-- The share of each module is not measured by the engine yet: shown as
       such, not as numbers made up from the total (#540). -->
  <div class="cpu-breakdown not-measured" title="Share of each module: not measured by the engine yet" data-testid="label-cpu-modules">
    <span class="bd-seg" style:color="var(--color-osc)">OSC</span>
    <span class="bd-seg" style:color="var(--color-filter)">FLT</span>
    <span class="bd-seg" style:color="var(--color-fx)">FX</span>
  </div>
</div>

<style>
/* ══ CPUMONITOR ════════════════════════════════════════════
 * WAS: CPU-Last Anzeige (Prozent + Balken)
 * STIL: .cpu-monitor, .cpu-bar
 * FIXIERT: Höhe 13px, Breite flex
 * BODY: CPU-Wert (0-100%)
 * ══════════════════════════════════════════════════════════ */
  .cpu-monitor {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .cpu-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-dim);
    letter-spacing: 0.08em;
  }

  .cpu-bar {
    width: 40px;
    height: 8px;
    background: var(--bg-recessed);
    border-radius: 2px;
    overflow: hidden;
    border: 1px solid var(--border-subtle);
  }

  .cpu-fill {
    height: 100%;
    border-radius: 1px;
    /* Moved, not widened: a new width twenty times a second was a new layout for every picture. */
    transition: transform 0.15s ease, background 0.3s ease;
  }

  .cpu-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-secondary);
    min-width: 22px;
    text-align: right;
  }

  .xrun-counter {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-dim);
  }

  .cpu-breakdown {
    display: flex;
    gap: 4px;
    align-items: center;
  }

  .bd-seg {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    display: flex;
    align-items: center;
    gap: 2px;
  }

  .xrun-counter.bad {
    color: #ff4444;
  }

  /* Not measured yet: the labels stay, dimmed and struck through. */
  .cpu-breakdown.not-measured .bd-seg {
    opacity: 0.4;
    text-decoration: line-through;
  }
</style>
