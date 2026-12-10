<script lang="ts">
  import Slider from './Slider.svelte';
  import NumberField from './NumberField.svelte';
  import { P } from '$lib/params/engine';
  import { layerStore, LAYER_NAMES } from '$lib/stores/layer.svelte';
  import { gainToDb } from '$lib/utils/gain';

  // What the layer shown has of its own besides its sound (WP-499): on or
  // off, its level and place in the mix, the keys and velocities it plays,
  // and the output it goes to (#537). Every control writes the active
  // layer's parameter (paramStore).

  const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

  /** MIDI note 60 is C4. */
  function noteName(note: number): string {
    return `${NOTE_NAMES[note % 12]}${Math.floor(note / 12) - 1}`;
  }

  /** A note name (C4, F#2, Bb-1) or a number. */
  function parseNote(text: string): number {
    const asNumber = Number(text);
    if (text !== '' && Number.isFinite(asNumber)) return asNumber;
    const m = /^([A-Ga-g])([#b]?)(-?\d+)$/.exec(text);
    if (!m) return NaN;
    const base = NOTE_NAMES.indexOf(m[1].toUpperCase());
    const shift = m[2] === '#' ? 1 : m[2] === 'b' ? -1 : 0;
    return (parseInt(m[3], 10) + 1) * 12 + base + shift;
  }

  /** The layer's output: the main one, or one of the plugin's eight auxiliary outputs. */
  function outputName(bus: number): string {
    return bus < 0.5 ? 'Main' : `Aux ${Math.round(bus)}`;
  }

  /** "Main", "Aux 3", "a3" or a number. */
  function parseOutput(text: string): number {
    const t = text.trim().toLowerCase();
    if (t === 'main' || t === 'm') return 0;
    const m = /^(?:aux|a)?\s*(\d)$/.exec(t);
    return m ? Number(m[1]) : NaN;
  }

  let name = $derived(LAYER_NAMES[layerStore.active]);
  let on = $derived(layerStore.enabled[layerStore.active]);
</script>

<div class="layer-strip" class:off={!on} data-testid="layer-strip">
  <button
    class="layer-power"
    class:on
    aria-pressed={on}
    aria-label="Layer {name} on"
    title="Layer {name} {on ? 'on' : 'off'}. Off, it takes no new notes and lets what it plays ring out."
    data-testid="toggle-layer-on"
    data-param-id={P.layer_on} data-value={1} data-off={0}
    onclick={() => layerStore.toggleEnabled(layerStore.active)}
  >
    {name}
  </button>
  <Slider
    label="Level"
    paramId={P.layer_level}
    max={2}
    mark={1}
    value={1}
    unit="dB"
    format={gainToDb}
    color="var(--color-master)"
    defaultValue={1}
  />
  <Slider label="Pan" paramId={P.master_pan} min={-1} max={1} value={0} mark={0} fillFrom={0} color="var(--color-master)" defaultValue={0} />
  <div class="range" role="group" aria-label="Keys of layer {name}">
    <span class="range-caption">KEYS</span>
    <NumberField paramId={P.layer_key_low} label="Lowest key" min={0} max={127} value={0} format={noteName} parse={parseNote} testid="field-layer-key-low" />
    <span class="range-dash">–</span>
    <NumberField paramId={P.layer_key_high} label="Highest key" min={0} max={127} value={127} format={noteName} parse={parseNote} testid="field-layer-key-high" />
  </div>
  <div class="range" role="group" aria-label="Velocities of layer {name}">
    <span class="range-caption">VEL</span>
    <NumberField paramId={P.layer_vel_low} label="Lowest velocity" min={1} max={127} value={1} testid="field-layer-vel-low" />
    <span class="range-dash">–</span>
    <NumberField paramId={P.layer_vel_high} label="Highest velocity" min={1} max={127} value={127} testid="field-layer-vel-high" />
  </div>
  <div class="range" role="group" aria-label="Output of layer {name}">
    <!-- BUS, not OUT: the master strip beside it says OUT for its volume. -->
    <span class="range-caption">BUS</span>
    <NumberField
      paramId={P.layer_output}
      label="Output of layer {name}"
      title="Where layer {name} goes with its effects, level and pan: the main output, or one of the plugin's auxiliary outputs 1 to 8. An output the host does not use, and the standalone, keep it on Main."
      min={0}
      max={8}
      value={0}
      defaultValue={0}
      format={outputName}
      parse={parseOutput}
      testid="field-layer-output"
    />
  </div>
</div>

<style>
/* ══ LAYERSTRIP ════════════════════════════════════════════
 * WAS: Ein/Aus, Pegel, Pan, Tasten- und Velocity-Bereich, Ausgang des aktiven Layers
 * STIL: .layer-strip wie .master-strip-inline
 * ══════════════════════════════════════════════════════════ */
  .layer-strip {
    display: flex;
    align-items: center;
    gap: 0.5rem;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.25rem 0.5rem;
    box-shadow: var(--panel-shadow);
    flex-shrink: 0;
  }

  .layer-strip.off :global(.slider),
  .layer-strip.off .range {
    opacity: 0.45;
  }

  .layer-power {
    min-width: 1.5rem;
    height: 1.25rem;
    border-radius: 3px;
    border: 1px solid var(--border-subtle);
    background: var(--bg-recessed);
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    font-weight: 700;
    cursor: pointer;
    padding: 0 0.375rem;
  }

  .layer-power.on {
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 60%, transparent);
    text-shadow: 0 0 10px color-mix(in srgb, var(--color-master) 50%, transparent);
  }

  .layer-power:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  .range {
    display: flex;
    align-items: center;
    gap: 0.25rem;
  }

  .range-caption {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-master);
  }

  .range-dash {
    font-size: 0.6875rem;
    color: var(--text-dim);
  }
</style>
