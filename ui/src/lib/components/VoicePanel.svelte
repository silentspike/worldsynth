<script lang="ts">
  /**
   * Voice — how the voices of the layer shown play (#541): poly, mono or
   * legato and which key a mono layer plays; how far each voice drifts on
   * its own in pitch and cutoff; the glide between notes; how
   * the velocity is bent and what it moves; MPE on the MIDI input (one for
   * the engine); the most notes it sounds at a time. Every control is a
   * parameter of the engine (param.zig 287 to 294, 278, 285, 286, 391, 152).
   */
  import { P, SPEC } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import Knob from './Knob.svelte';

  const MODES = ['POLY', 'MONO', 'LEGATO'] as const;
  const PRIORITIES = ['LAST', 'LOW', 'HIGH'] as const;
  /** The glide a switch-on starts with when none was set. */
  const GLIDE_ON_S = 0.08;

  function stored(id: number): number {
    return paramStore.stored(id, SPEC[id]?.default ?? 0);
  }

  let mode = $derived(Math.round(stored(P.voice_mode)));
  let priority = $derived(Math.round(stored(P.mono_priority)));
  let glideTime = $derived(stored(P.glide_time));
  let glideOn = $derived(glideTime > 0);
  let glideLegato = $derived(stored(P.glide_legato) >= 0.5);
  let glideRate = $derived(stored(P.glide_rate) >= 0.5);
  let voiceLimit = $derived(Math.round(stored(P.voice_limit)));
  let mpeOn = $derived(stored(P.mpe_on) >= 0.5);
  let velCurve = $derived(stored(P.vel_curve));

  // The last glide time that was on, for the switch.
  let lastGlide = $state(GLIDE_ON_S);
  $effect(() => {
    if (glideTime > 0) lastGlide = glideTime;
  });

  function toggleGlide(): void {
    paramStore.send(P.glide_time, glideOn ? 0 : lastGlide);
  }

  /** The velocity curve as it is drawn: (v)^(4^-k), as the engine bends it. */
  const CURVE_W = 56;
  const CURVE_H = 40;
  let velPath = $derived.by(() => {
    const gamma = Math.pow(4, -velCurve);
    let d = '';
    for (let i = 0; i <= 32; i++) {
      const v = i / 32;
      const y = Math.pow(v, gamma);
      d += `${i === 0 ? 'M' : 'L'} ${(v * CURVE_W).toFixed(2)} ${(CURVE_H - y * CURVE_H).toFixed(2)} `;
    }
    return d;
  });

  function limitFormat(v: number): string {
    return Math.round(v) <= 0 ? 'ALL' : String(Math.round(v));
  }

  function glideFormat(v: number): string {
    if (v <= 0) return 'off';
    return v < 1 ? `${Math.round(v * 1000)} ms` : `${v.toFixed(2)} s`;
  }
</script>

<div class="voice-panel" aria-label="Voice">
  <div class="group">
    <span class="group-title">VOICE</span>
    <div class="seg" role="radiogroup" aria-label="Voice Mode" data-testid="radio-voice-mode" data-param-id={P.voice_mode}>
      {#each MODES as label, idx}
        <button
          class="seg-btn"
          class:active={mode === idx}
          data-testid="btn-voice-{label.toLowerCase()}"
          data-param-id={P.voice_mode} data-value={idx}
          aria-label="Voice Mode {label}"
          aria-pressed={mode === idx}
          onclick={() => paramStore.send(P.voice_mode, idx)}
        >{label}</button>
      {/each}
    </div>
    <div class="seg" role="radiogroup" aria-label="Mono Priority" data-testid="radio-voice-priority" data-param-id={P.mono_priority}>
      {#each PRIORITIES as label, idx}
        <button
          class="seg-btn"
          class:active={priority === idx}
          class:muted={mode === 0}
          data-testid="btn-priority-{label.toLowerCase()}"
          data-param-id={P.mono_priority} data-value={idx}
          aria-label="Mono Priority {label}"
          aria-pressed={priority === idx}
          title="Which held key a mono or legato layer plays"
          onclick={() => paramStore.send(P.mono_priority, idx)}
        >{label}</button>
      {/each}
    </div>
  </div>
  <div
    class="knobs"
    class:idle={mode !== 0}
    data-testid="voice-limit"
    title={mode === 0
      ? 'The most notes this layer sounds at a time. A note let go gives way first, the quietest of them; then the oldest held, but not the lowest'
      : 'A mono or legato layer sounds one note: the limit is for POLY'}
  >
    <Knob label="Voice Limit" displayLabel="Limit" paramId={P.voice_limit} min={0} max={128} step={1} value={voiceLimit} color="var(--color-mod)" defaultValue={SPEC[P.voice_limit].default} format={limitFormat} />
  </div>

  <div class="knobs">
    <Knob label="Voice Drift" displayLabel="Drift" paramId={P.drift_amount} min={0} max={1} value={stored(P.drift_amount)} color="var(--color-osc)" defaultValue={SPEC[P.drift_amount].default} />
  </div>

  <div class="divider" aria-hidden="true"></div>

  <div class="group">
    <span class="group-title">GLIDE</span>
    <div class="row">
      <button
        class="seg-btn solo"
        class:active={glideOn}
        data-testid="btn-glide-on"
        data-param-id={P.glide_time} data-value="on" data-off={0}
        aria-label="Glide On"
        aria-pressed={glideOn}
        onclick={toggleGlide}
      >{glideOn ? 'ON' : 'OFF'}</button>
      <div class="seg" role="radiogroup" aria-label="Glide When" data-testid="radio-glide-when" data-param-id={P.glide_legato}>
        <button class="seg-btn" class:active={!glideLegato} data-testid="btn-glide-always" data-param-id={P.glide_legato} data-value={0} aria-label="Glide Always" aria-pressed={!glideLegato} onclick={() => paramStore.send(P.glide_legato, 0)}>ALWAYS</button>
        <button class="seg-btn" class:active={glideLegato} data-testid="btn-glide-legato" data-param-id={P.glide_legato} data-value={1} aria-label="Glide Legato Only" aria-pressed={glideLegato} onclick={() => paramStore.send(P.glide_legato, 1)}>LEGATO</button>
      </div>
    </div>
    <div class="seg" role="radiogroup" aria-label="Glide Time Or Rate" data-testid="radio-glide-rate" data-param-id={P.glide_rate}>
      <button class="seg-btn" class:active={!glideRate} data-testid="btn-glide-time" data-param-id={P.glide_rate} data-value={0} aria-label="Glide Constant Time" aria-pressed={!glideRate} title="The same time for every step" onclick={() => paramStore.send(P.glide_rate, 0)}>TIME</button>
      <button class="seg-btn" class:active={glideRate} data-testid="btn-glide-rate" data-param-id={P.glide_rate} data-value={1} aria-label="Glide Constant Rate" aria-pressed={glideRate} title="The time is for an octave: a longer step takes longer" onclick={() => paramStore.send(P.glide_rate, 1)}>RATE</button>
    </div>
  </div>
  <div class="knobs">
    <Knob label="Glide Time" displayLabel={glideRate ? 'Oct' : 'Time'} paramId={P.glide_time} min={0} max={10} scale="time" value={glideTime} unit="s" color="var(--color-mod)" defaultValue={GLIDE_ON_S} format={glideFormat} />
    <Knob label="Glide Curve" displayLabel="Curve" paramId={P.glide_curve} min={0} max={1} value={stored(P.glide_curve)} color="var(--color-mod)" defaultValue={SPEC[P.glide_curve].default} />
  </div>

  <div class="divider" aria-hidden="true"></div>

  <div class="group">
    <span class="group-title">VELOCITY</span>
    <svg class="vel-curve" viewBox="0 0 {CURVE_W} {CURVE_H}" aria-label="Velocity Curve Shape" data-testid="canvas-velocity-curve">
      <path d="M 0 {CURVE_H} L {CURVE_W} 0" class="vel-ref" />
      <path d={velPath} class="vel-line" />
    </svg>
  </div>
  <div class="knobs">
    <Knob label="Velocity Curve" displayLabel="Curve" paramId={P.vel_curve} min={-1} max={1} value={velCurve} color="var(--color-osc)" defaultValue={SPEC[P.vel_curve].default} />
    <Knob label="Velocity To Level" displayLabel="→Level" paramId={P.vel_amp} min={0} max={1} value={stored(P.vel_amp)} color="var(--color-osc)" defaultValue={SPEC[P.vel_amp].default} />
    <Knob label="Velocity To Filter Env" displayLabel="→F.Env" paramId={P.fenv_velocity} min={0} max={1} value={stored(P.fenv_velocity)} color="var(--color-filter)" defaultValue={SPEC[P.fenv_velocity].default} />
  </div>

  <div class="divider" aria-hidden="true"></div>

  <div class="group">
    <span class="group-title">MPE</span>
    <button
      class="seg-btn solo"
      class:active={mpeOn}
      data-testid="btn-mpe-on"
      data-param-id={P.mpe_on} data-value={1} data-off={0}
      aria-label="MPE On"
      aria-pressed={mpeOn}
      title="MPE on the MIDI input: each note on a channel of its own, its bend, pressure and slide its own"
      onclick={() => paramStore.send(P.mpe_on, mpeOn ? 0 : 1)}
    >{mpeOn ? 'ON' : 'OFF'}</button>
  </div>
  <div class="knobs">
    <Knob label="MPE Bend Range" displayLabel="Bend" paramId={P.mpe_bend_range} min={0} max={96} step={1} value={stored(P.mpe_bend_range)} unit="st" color="var(--color-osc)" defaultValue={SPEC[P.mpe_bend_range].default} />
  </div>
</div>

<style>
/* ══ VOICEPANEL ════════════════════════════════════════════
 * WAS: Stimmen (Poly/Mono/Legato, Priorität), Glide, Velocity, MPE (#541)
 * STIL: wie ChordMemory/Arpeggiator: 100px hoch, Gruppen nebeneinander
 * FIXIERT: Höhe 100px
 * BODY: Modus, Glide-Zeit und -Art, Velocity-Kurve, MPE
 * ══════════════════════════════════════════════════════════ */
  .voice-panel {
    display: flex;
    align-items: center;
    gap: 12px;
    height: 100px;
    padding: 0 12px;
    background: linear-gradient(to bottom, var(--bg-surface) 0%, var(--bg-recessed) 4px, var(--bg-base) 4px);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .group {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .group-title {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-mod);
  }

  .row {
    display: flex;
    gap: 6px;
  }

  .seg {
    display: flex;
    gap: 1px;
  }

  .seg-btn {
    height: 20px;
    padding: 0 7px;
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

  .seg-btn.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 35%, transparent);
  }

  .seg-btn.muted:not(.active) {
    opacity: 0.55;
  }

  .seg-btn.solo {
    min-width: 40px;
  }

  .seg-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .knobs {
    display: flex;
    gap: 4px;
    align-items: center;
  }

  /* Without effect in this mode: there, and said so (title). */
  .knobs.idle {
    opacity: 0.55;
  }

  .divider {
    width: 1px;
    align-self: stretch;
    margin: 12px 0;
    background: var(--border-subtle);
  }

  .vel-curve {
    width: 56px;
    height: 40px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
  }

  .vel-ref {
    stroke: var(--border-subtle);
    stroke-width: 1;
    stroke-dasharray: 2 2;
    fill: none;
  }

  .vel-line {
    stroke: var(--color-osc);
    stroke-width: 1.5;
    fill: none;
  }
</style>
