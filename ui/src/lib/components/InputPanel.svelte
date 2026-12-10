<script lang="ts">
  import { P, LAYER_STRIDE } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import { layerStore } from '$lib/stores/layer.svelte';
  import { inputPitchStore } from '$lib/stores/input-pitch.svelte';
  import ScrubField from './ScrubField.svelte';

  // The pitch of the audio input (#535): what the engine hears in what
  // comes in (the plugin's sidechain, the standalone's --modulator-input, a
  // file set for a measurement), as the matrix's In Pitch and In Conf read
  // it, and each layer playing it: PLAY, and the level from which it sounds
  // (GATE). Within a note its voices follow the pitch without steps; a pitch
  // held more than three quarters of a semitone away is a new note.

  const NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
  const LAYERS = ['A', 'B', 'C', 'D'];
  /** The level bar from -80 dBFS to 0. */
  const FLOOR_DB = -80;

  let s = $derived(inputPitchStore.state);
  let heard = $derived(s.running && s.hz > 0);
  let nearest = $derived(Math.round(s.note));
  let cents = $derived((s.note - nearest) * 100);

  function noteName(n: number): string {
    return `${NAMES[((n % 12) + 12) % 12]}${Math.floor(n / 12) - 1}`;
  }

  function levelPart(db: number): number {
    return Math.max(0, Math.min(1, (db - FLOOR_DB) / -FLOOR_DB));
  }

  function plays(layer: number): boolean {
    return paramStore.storedIn(layer, P.input_play, 0) >= 0.5;
  }

  function gate(layer: number): number {
    return paramStore.storedIn(layer, P.input_gate, -45);
  }

  function togglePlay(layer: number): void {
    paramStore.sendExact(P.input_play + layer * LAYER_STRIDE, plays(layer) ? 0 : 1);
  }

  let activeGate = $derived(gate(layerStore.active));
</script>

<div class="input-panel" data-testid="input-panel">
  <div class="input-head">
    <span class="input-title">INPUT PITCH</span>
    <span class="input-state" class:on={s.running} data-testid="input-state" title="LISTENING: the follower runs; HEARD: it has found a pitch; NOT IN USE: nothing routes or plays the input">
      {s.running ? (heard ? 'HEARD' : 'LISTENING') : 'NOT IN USE'}
    </span>
  </div>

  <div class="input-readout" data-testid="input-readout" title="The pitch the follower hears: the nearest note, its offset in cents and its frequency in Hz">
    <span class="input-note" class:dim={!heard}>{heard ? noteName(nearest) : '--'}</span>
    <span class="input-cents" class:dim={!heard}>{heard ? `${cents >= 0 ? '+' : ''}${cents.toFixed(1)} ct` : ''}</span>
    <span class="input-hz" class:dim={!heard}>{heard ? `${s.hz.toFixed(2)} Hz` : ''}</span>
  </div>

  <div class="input-meter" title="How sure the pitch follower is, 0 to 1 (the matrix's In Conf)">
    <span class="meter-label">CONF</span>
    <div class="meter-track" data-testid="input-conf">
      <div class="meter-fill conf" style="width: {(s.running ? s.conf : 0) * 100}%"></div>
    </div>
    <span class="meter-value">{s.running ? s.conf.toFixed(2) : '--'}</span>
  </div>
  <div class="input-meter" title="The level of the input; the mark is the gate of the layer shown">
    <span class="meter-label">LEVEL</span>
    <div class="meter-track" data-testid="input-level">
      <div class="meter-fill level" style="width: {(s.running ? levelPart(s.level_db) : 0) * 100}%"></div>
      <div class="meter-gate" style="left: {levelPart(activeGate) * 100}%"></div>
    </div>
    <span class="meter-value">{s.running ? `${s.level_db.toFixed(0)} dB` : '--'}</span>
  </div>

  <div class="input-layers">
    {#each LAYERS as name, layer}
      <div class="input-layer" class:active={layer === layerStore.active}>
        <span class="layer-name">{name}</span>
        <button
          class="play-btn"
          class:on={plays(layer)}
          data-testid="input-play-{name.toLowerCase()}"
          data-param-id={P.input_play + layer * LAYER_STRIDE} data-value={1} data-off={0} data-param-exact
          aria-pressed={plays(layer)}
          title="Layer {name} plays the input: one note that follows its pitch"
          onclick={() => togglePlay(layer)}
        >PLAY</button>
        <ScrubField
          value={gate(layer)}
          min={-80}
          max={0}
          step={1}
          label="GATE"
          defaultValue={-45}
          format={(v) => `${Math.round(v)} dB`}
          title="Layer {name} sounds from this level of the input on (dBFS)"
          testid="input-gate-{name.toLowerCase()}"
          paramId={P.input_gate + layer * LAYER_STRIDE}
          exact
          onchange={(v) => paramStore.sendExact(P.input_gate + layer * LAYER_STRIDE, v)}
        />
      </div>
    {/each}
  </div>

  <div class="input-note-line">
    The matrix reads it as In Pitch (as Note) and In Conf. It listens only while one of them is routed or a layer plays.
  </div>
</div>

<style>
/* ══ INPUTPANEL ════════════════════════════════════════════
 * WAS: Tonhöhe des Audio-Eingangs (Popover der Kopfzeile, #535)
 * STIL: .input-panel, wie .tuning-panel
 * BODY: Anzeige Note/Cent/Hz, CONF, LEVEL mit Gate, je Layer PLAY und GATE
 * ══════════════════════════════════════════════════════════ */
  .input-panel {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px;
    width: 340px;
    font-family: 'JetBrains Mono', monospace;
  }

  .input-head {
    display: flex;
    justify-content: space-between;
    align-items: baseline;
    border-bottom: 1px solid var(--border-subtle);
    padding-bottom: 6px;
  }

  .input-title {
    font-size: 0.6875rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-mod);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  .input-state {
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-secondary);
  }

  .input-state.on {
    color: var(--color-mod);
  }

  .input-readout {
    display: flex;
    align-items: baseline;
    gap: 10px;
    min-height: 28px;
  }

  .input-note {
    font-size: 1.375rem;
    font-weight: 700;
    color: var(--text-primary);
    min-width: 56px;
  }

  .input-cents,
  .input-hz {
    font-size: 0.6875rem;
    color: var(--text-secondary);
  }

  .dim {
    color: var(--text-muted, var(--text-secondary));
    opacity: 0.6;
  }

  .input-meter {
    display: grid;
    grid-template-columns: 44px 1fr 52px;
    align-items: center;
    gap: 6px;
  }

  .meter-label,
  .meter-value {
    font-size: 0.625rem;
    color: var(--text-secondary);
    letter-spacing: 0.06em;
  }

  .meter-value {
    text-align: right;
  }

  .meter-track {
    position: relative;
    height: 8px;
    background: var(--bg-surface, rgba(255, 255, 255, 0.05));
    border: 1px solid var(--border-subtle);
    border-radius: 2px;
    overflow: hidden;
  }

  .meter-fill {
    height: 100%;
  }

  .meter-fill.conf {
    background: var(--color-mod);
  }

  .meter-fill.level {
    background: var(--color-master);
  }

  .meter-gate {
    position: absolute;
    top: 0;
    bottom: 0;
    width: 2px;
    background: var(--text-primary);
  }

  .input-layers {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 6px;
    border-top: 1px solid var(--border-subtle);
    padding-top: 8px;
  }

  .input-layer {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 4px;
    border: 1px solid transparent;
    border-radius: 4px;
  }

  .input-layer.active {
    border-color: var(--border-subtle);
  }

  .layer-name {
    font-size: 0.6875rem;
    font-weight: 700;
    color: var(--text-secondary);
    width: 12px;
  }

  .play-btn {
    font-family: inherit;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 6px;
    background: transparent;
    color: var(--text-secondary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    cursor: pointer;
  }

  .play-btn.on {
    color: var(--bg-elevated);
    background: var(--color-mod);
    border-color: var(--color-mod);
  }

  .input-note-line {
    font-size: 0.625rem;
    color: var(--text-secondary);
    line-height: 1.4;
  }
</style>
