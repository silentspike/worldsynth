<script lang="ts">
  import { clockStore } from '$lib/stores/clock.svelte';

  // The MIDI clock that comes into the standalone, and the tempo measured
  // from it. In a plugin there is none: the host's transport is the clock.

  let s = $derived(clockStore.state);
  let title = $derived(
    (s.heard
      ? `A MIDI clock comes in: ${s.bpm.toFixed(1)} BPM, ${s.running ? 'started' : 'not started'}.`
      : 'No MIDI clock comes in.')
    + ' Shown only: the synth keeps its own tempo.'
    + (s.dropped > 0 ? ` ${s.dropped} of its messages came while no audio ran and were dropped.` : ''),
  );
</script>

{#if s.available}
  <div class="clock" data-testid="clock-in" data-test-text {title}>
    <span class="led" class:lit={s.heard} class:run={s.heard && s.running}></span>
    <span class="label">CLK IN</span>
    <span class="value" class:none={!s.heard}>{s.heard ? s.bpm.toFixed(1) : '---'}</span>
  </div>
{/if}

<style>
  .clock {
    display: flex;
    align-items: center;
    gap: 0.25rem;
    padding-right: 0.5rem;
    margin-right: 0.125rem;
    border-right: 1px solid var(--border-subtle);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    white-space: nowrap;
    cursor: default;
  }

  .label {
    letter-spacing: 0.08em;
    color: var(--text-secondary);
  }

  .value {
    width: 2.5rem;
    text-align: right;
    color: var(--text-primary);
  }

  .value.none {
    color: var(--text-secondary);
  }

  .led {
    width: 6px;
    height: 6px;
    border-radius: 50%;
    background: color-mix(in srgb, var(--text-secondary) 35%, transparent);
  }

  .led.lit {
    background: var(--color-master);
  }

  /* Started: the song runs. */
  .led.run {
    box-shadow: 0 0 5px var(--color-master);
  }
</style>
