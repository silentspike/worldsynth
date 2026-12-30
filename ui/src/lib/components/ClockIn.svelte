<script lang="ts">
  import { clockStore } from '$lib/stores/clock.svelte';

  // The MIDI clock that comes into the standalone: SYNC follows it (its
  // tempo and beat lead synced LFOs, delays, the arpeggiator and the mod
  // recorder), and the tempo measured from it is shown whether followed or
  // not. CLK OUT sends one at the tempo in effect. In a plugin there is
  // neither: the host's transport leads.

  let s = $derived(clockStore.state);
  let heard = $derived(s.heard ? `${s.bpm.toFixed(1)} BPM, ${s.running ? 'started' : 'not started'}` : '');
  let title = $derived(
    (s.follow
      ? s.leading
        ? `SYNC: the MIDI clock that comes in leads (${heard || 'waiting for its ticks'}). Click to stop following.`
        : 'SYNC on: a MIDI clock that comes in leads the tempo; none comes now. Click to switch off.'
      : `SYNC off: ${heard ? `a MIDI clock comes in (${heard}) and is` : 'a MIDI clock that comes in is'} not followed. Click to follow it.`)
    + (s.dropped > 0 ? ` ${s.dropped} of its messages came while no audio ran and were dropped; the position was taken up again.` : ''),
  );
  let outTitle = $derived(
    !s.send
      ? 'CLK OUT off. Click to send a MIDI clock (Start, then 24 ticks a beat) at the tempo in effect.'
      : s.port
        ? 'CLK OUT: a MIDI clock is sent at the tempo in effect. Click to end it with Stop.'
        : 'CLK OUT on, but there is no MIDI output that could be opened. It is looked for every second and sent to as soon as it is there.',
  );
</script>

{#if s.available}
  <div class="clock" data-testid="clock-in">
    <button
      class="clock-btn"
      class:on={s.follow}
      data-testid="btn-clock-sync"
      aria-pressed={s.follow}
      aria-label="Follow MIDI clock"
      {title}
      onclick={() => clockStore.setFollow(!s.follow)}
    >
      <span class="led" class:lit={s.leading} class:waits={s.leading && !s.running}></span>SYNC
    </button>
    <span class="value" class:none={!s.heard} data-testid="clock-bpm" data-test-text {title}>{s.heard ? s.bpm.toFixed(1) : '---'}</span>
    <button
      class="clock-btn"
      class:on={s.send}
      class:fault={s.send && !s.port}
      data-testid="btn-clock-out"
      aria-pressed={s.send}
      aria-label="Send MIDI clock"
      title={outTitle}
      onclick={() => clockStore.setSend(!s.send)}
    >
      <span class="led" class:lit={s.send && s.port}></span>CLK OUT
    </button>
    {#if clockStore.refused}
      <!-- Shown where it was asked for, until read or the next click on SYNC or CLK OUT. -->
      <div role="alert">
        <button
          class="clock-error"
          data-testid="clock-error"
          data-test-text
          title={`MIDI clock: ${clockStore.refused}. Click to dismiss.`}
          onclick={() => clockStore.dismissError()}
        >{clockStore.refused}</button>
      </div>
    {/if}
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
  }

  .clock-btn {
    display: flex;
    align-items: center;
    gap: 0.25rem;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    white-space: nowrap;
    color: var(--text-secondary);
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    padding: 1px 5px;
    cursor: pointer;
  }

  .clock-btn.on {
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 50%, var(--border-subtle));
  }

  /* The engine opens the output a moment after the switch: a colour at once
     blinked on every start. */
  .clock-btn.fault {
    color: var(--color-warning, #e0a040);
    transition: color 0s 0.3s;
  }

  .clock-error {
    /* The whole refusal is read, in two lines where it is long: cut off
       with an ellipsis it was half shown. */
    flex-shrink: 0;
    max-width: 18rem;
    white-space: normal;
    overflow-wrap: anywhere;
    text-align: left;
    line-height: 1.15;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--color-warning, #e0a040);
    background: none;
    border: 1px solid color-mix(in srgb, var(--color-warning, #e0a040) 50%, transparent);
    border-radius: 3px;
    padding: 0.125rem 0.375rem;
    cursor: pointer;
  }

  .clock-btn:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  .value {
    width: 2.5rem;
    text-align: right;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-primary);
    cursor: default;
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
    box-shadow: 0 0 5px var(--color-master);
  }

  /* It leads and is not started: a ring. (Started it pulsed, always at the
     same rate, and beside the tempo that read as a wrong beat.) */
  .led.waits {
    background: none;
    box-shadow: inset 0 0 0 1.5px var(--color-master);
  }
</style>
