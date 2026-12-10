<script lang="ts">
  // What the engine makes of rate and ratchet (dsp/arpeggiator.zig
  // STEP_BEATS: 4, 2, 1, 1/2, 1/3, 1/4, 1/8 beats; 1 to 4 notes a step).
  // The knobs read 0.00 to 1.00 (#539).
  const RATE_NOTES = ['1/1', '1/2', '1/4', '1/8', '1/8T', '1/16', '1/32'] as const;
  function rateNote(value: number): string {
    return RATE_NOTES[Math.round(Math.max(0, Math.min(1, value)) * (RATE_NOTES.length - 1))];
  }
  function ratchetCount(value: number): string {
    return `${1 + Math.round(Math.max(0, Math.min(1, value)) * 3)}x`;
  }
  import { P } from '$lib/params/engine';
  /**
   * Arpeggiator — Up/Down/UpDown/Random patterns, Ratchet,
   * Probability, Swing, Octave range, Gate. WP-123
   */
  import Knob from '$lib/components/Knob.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';

  const MODES = ['UP', 'DOWN', 'UP/DN', 'RAND'] as const;
  const OCTAVES = [1, 2, 3] as const;
  const ARP_MODE_PARAM = P.arp_mode;
  const ARP_OCTAVE_PARAM = P.arp_octaves;
  const ARP_RATE_PARAM = P.arp_rate;
  const ARP_SWING_PARAM = P.arp_swing;
  const ARP_RATCHET_PARAM = P.arp_ratchet;
  const ARP_PROBABILITY_PARAM = P.arp_probability;
  const ARP_GATE_PARAM = P.arp_gate;
  const ARP_ON_PARAM = P.arp_on;

  // Stored as thirds (see setMode / setOctave); 0 for the octaves means "never set".
  // Mode, octaves and the switch follow the engine (follow.svelte.ts).
  const readMode = () => Math.min(3, Math.max(0, Math.round(paramStore.stored(ARP_MODE_PARAM, 0) * 3)));
  const readOctaveRange = () => Math.min(3, Math.max(1, Math.round(paramStore.stored(ARP_OCTAVE_PARAM, 1 / 3) * 3)));
  const readPlaying = () => paramStore.stored(ARP_ON_PARAM, 0) > 0.5;
  let mode = $state(readMode());
  let octaveRange = $state(readOctaveRange());
  follow(readMode, (v) => (mode = v));
  follow(readOctaveRange, (v) => (octaveRange = v));
  let rate = $state(0.5);
  let swing = $state(0);
  let ratchet = $state(0);
  let probability = $state(1);
  let gate = $state(0.75);
  // The switch of the arpeggiator in the engine: with it on, the keys that
  // are held come out as the pattern. (This button used to move a light
  // across the steps and nothing else.)
  let playing = $state(readPlaying());
  follow(readPlaying, (v) => (playing = v));

  function togglePlay(): void {
    playing = !playing;
    paramStore.send(ARP_ON_PARAM, playing ? 1 : 0);
  }

  function setMode(idx: number): void {
    mode = idx;
    paramStore.send(ARP_MODE_PARAM, idx / 3);
  }

  function setOctave(oct: number): void {
    octaveRange = oct;
    paramStore.send(ARP_OCTAVE_PARAM, oct / 3);
  }
</script>

<div class="arpeggiator" aria-label="Arpeggiator">
  <!-- Control Bar -->
  <div class="arp-bar">
    <button
      class="play-btn"
      class:playing
      aria-label={playing ? 'Arpeggiator off' : 'Arpeggiator on'}
      aria-pressed={playing}
      data-testid="btn-arp-play"
      data-param-id={ARP_ON_PARAM} data-value={1} data-off={0}
      onclick={togglePlay}
    >{playing ? '■' : '▶'}</button>

    <div class="mode-buttons" role="radiogroup" aria-label="Arpeggiator Mode">
      {#each MODES as label, i (label)}
        <button
          class="mode-btn"
          class:active={mode === i}
          role="radio"
          aria-checked={mode === i}
          data-testid="radio-arp-mode-{label.toLowerCase().replace(/[^a-z0-9]+/g, '-')}"
          data-param-id={ARP_MODE_PARAM} data-value={i / 3}
          onclick={() => setMode(i)}
        >{label}</button>
      {/each}
    </div>

    <div class="oct-buttons" role="radiogroup" aria-label="Octave Range">
      <span class="label">OCT</span>
      {#each OCTAVES as oct (oct)}
        <button
          class="oct-btn"
          class:active={octaveRange === oct}
          role="radio"
          aria-checked={octaveRange === oct}
          data-testid="radio-arp-octave-{oct}"
          data-param-id={ARP_OCTAVE_PARAM} data-value={oct / 3}
          onclick={() => setOctave(oct)}
        >{oct}</button>
      {/each}
    </div>
  </div>

  <!-- Step Display -->
  <div class="step-display" role="img" aria-label="Arpeggiator pattern visualization">
    {#each Array(16) as _, i (i)}
      <div
        class="arp-step"
        class:active={i % (4 - mode) === 0}
      ></div>
    {/each}
  </div>

  <!-- The knobs in a column of their own, at their size: in the 24 px bar
       they stood at 55 % and their labels were cut (#539). -->
  <div class="arp-knobs">
    <Knob label="Rate" paramId={ARP_RATE_PARAM} bind:value={rate} step={1 / (RATE_NOTES.length - 1)} format={rateNote} color="var(--color-mod)" defaultValue={0.5} />
    <Knob label="Swing" paramId={ARP_SWING_PARAM} bind:value={swing} color="var(--color-mod)" defaultValue={0} />
    <Knob label="Ratch" paramId={ARP_RATCHET_PARAM} bind:value={ratchet} step={1 / 3} format={ratchetCount} color="var(--color-mod)" defaultValue={0} />
    <Knob label="Prob" paramId={ARP_PROBABILITY_PARAM} bind:value={probability} color="var(--color-mod)" defaultValue={1} />
    <Knob label="Gate" paramId={ARP_GATE_PARAM} bind:value={gate} color="var(--color-mod)" defaultValue={0.75} />
  </div>
</div>

<style>
/* ══ ARPEGGIATOR ═══════════════════════════════════════════
 * WAS: Arpeggiator-Pattern Editor mit Steps und Oktav-Range
 * STIL: .arp-section, .arp-grid, .arp-btn
 * FIXIERT: Pattern-Grid Breite, Button-Stil
 * BODY: Step-Werte, Pattern-Auswahl
 * ══════════════════════════════════════════════════════════ */
  .arpeggiator {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    grid-template-rows: 24px minmax(0, 1fr);
    height: 100px;
    background: linear-gradient(to bottom, var(--bg-surface) 0%, var(--bg-recessed) 4px, var(--bg-base) 4px);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .arp-bar {
    grid-column: 1;
    grid-row: 1;
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 2px 8px;
    height: 24px;
    flex-shrink: 0;
  }

  .play-btn {
    width: 24px;
    height: 18px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-size: 0.625rem;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 0;
    transition: all 0.1s ease;
  }

  .play-btn.playing {
    background: color-mix(in srgb, var(--color-mod) 20%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  .play-btn:focus-visible { outline: 1px solid var(--color-mod); }

  .mode-buttons, .oct-buttons {
    display: flex;
    gap: 2px;
  }

  .mode-btn, .oct-btn {
    height: 18px;
    padding: 0 6px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
    transition: all 0.1s ease;
  }

  .mode-btn.active, .oct-btn.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 30%, transparent);
  }

  .mode-btn:focus-visible, .oct-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .oct-buttons .label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-dim);
    letter-spacing: 0.08em;
    align-self: center;
    margin-right: 2px;
  }

  .arp-knobs {
    grid-column: 2;
    grid-row: 1 / span 2;
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 0 8px;
    border-left: 1px solid var(--border-subtle);
  }

  .step-display {
    grid-column: 1;
    grid-row: 2;
    display: grid;
    grid-template-columns: repeat(16, 1fr);
    gap: 2px;
    padding: 2px 4px 4px;
    min-height: 0;
  }

  .arp-step {
    position: relative;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 2px;
    overflow: hidden;
  }

  .arp-step.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    border-color: color-mix(in srgb, var(--color-mod) 30%, var(--border-subtle));
  }
</style>
