<script lang="ts">
  import { P } from '$lib/params/engine';
  import { view } from '$lib/stores/view.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { pointIn } from '$lib/utils/drawing';
  import ScrubField from './ScrubField.svelte';
  import {
    EQ_BAND_FREQS, EQ_Q, EQ_FREQ_MIN, EQ_FREQ_MAX, EQ_Q_MIN, EQ_Q_MAX, bandShape, eqResponseDb, movedFreq, movedQ, formatFreq, parseFreq,
    type EqBandSpec,
  } from '$lib/utils/eq';

  // Each band's frequency (662-669), Q (670-677) and the two shelves (678, 679), #483.
  const EQ_FREQ_PARAMS: readonly number[] = [
    P.eq_band_0_freq, P.eq_band_1_freq, P.eq_band_2_freq, P.eq_band_3_freq,
    P.eq_band_4_freq, P.eq_band_5_freq, P.eq_band_6_freq, P.eq_band_7_freq,
  ];
  const EQ_Q_PARAMS: readonly number[] = [
    P.eq_band_0_q, P.eq_band_1_q, P.eq_band_2_q, P.eq_band_3_q,
    P.eq_band_4_q, P.eq_band_5_q, P.eq_band_6_q, P.eq_band_7_q,
  ];
  const EQ_LOW_SHELF_PARAM = P.eq_low_shelf;
  const EQ_HIGH_SHELF_PARAM = P.eq_high_shelf;
  // Classic (0): the graphic EQ, only the eight gains act, at the fixed
  // frequencies and Q; Analog (1): parametric, frequency, Q and the shelves
  // act, 47 samples of latency (eq_design, 680).
  const EQ_DESIGN_PARAM = P.eq_design;

  // The parametric master EQ (#483): eight bands, each a point. Sideways is
  // its frequency, up and down its gain, the wheel its Q; band 1 can be a low
  // shelf and band 8 a high shelf, each switched by a button that says so.
  // The line is what the EQ does to the sound: the bands' dB added with the
  // core's formulas ($lib/utils/eq), not a curve laid through the points.
  const GAIN_PARAM = P.eq_band_0_gain;
  const BANDS = EQ_BAND_FREQS.length;
  const MIN_GAIN = -12;
  const MAX_GAIN = 12;
  // Closer to the middle than this, a point is at 0 dB: only at exactly
  // zero does the engine take the band out of the signal.
  const ZERO_SNAP_DB = 0.15;

  const clampGain = (g: number) => Math.max(MIN_GAIN, Math.min(MAX_GAIN, g));
  let analog = $derived(paramStore.stored(EQ_DESIGN_PARAM, 0) >= 0.5);
  let lowShelf = $derived(paramStore.stored(EQ_LOW_SHELF_PARAM, 0) >= 0.5);
  let highShelf = $derived(paramStore.stored(EQ_HIGH_SHELF_PARAM, 0) >= 0.5);
  // What the engine plays: in Classic the fixed bells whatever frequency, Q
  // and shelves are set to (they stay stored for Analog).
  const bands = $derived<EqBandSpec[]>(EQ_BAND_FREQS.map((freq, b) => ({
    freq: analog ? paramStore.stored(EQ_FREQ_PARAMS[b], freq) : freq,
    gainDb: clampGain(paramStore.stored(GAIN_PARAM + b, 0)),
    q: analog ? paramStore.stored(EQ_Q_PARAMS[b], EQ_Q) : EQ_Q,
    shape: analog ? bandShape(b, lowShelf, highShelf) : 'bell',
  })));

  let dragging = $state<number | null>(null);
  let svgEl: SVGSVGElement | undefined = $state();

  function setGain(b: number, gain: number): void {
    const g = clampGain(gain);
    // What steps of a tenth leave over at the line is the line (0.1 up and 0.1 down are 0, not 1.5e-9).
    paramStore.send(GAIN_PARAM + b, Math.abs(g) < 0.001 ? 0 : g);
  }
  function setFreq(b: number, freq: number): void {
    if (!analog) return; // acts in Analog only
    paramStore.send(EQ_FREQ_PARAMS[b], Math.round(Math.min(EQ_FREQ_MAX, Math.max(EQ_FREQ_MIN, freq)) * 10) / 10);
  }
  function setQ(b: number, q: number): void {
    if (!analog) return; // acts in Analog only
    paramStore.send(EQ_Q_PARAMS[b], Math.round(q * 1000) / 1000);
  }

  // The drawing in the size and shape of its field (about 300 x 230 px).
  const W = 300;
  const H = 230;
  const LEFT = 26;
  const RIGHT = 8;
  const TOP = 8;
  const BOTTOM = 16;
  const BAND_R = 5;
  const FREQ_GRID = [50, 100, 200, 500, 1000, 2000, 5000, 10000];
  const GAIN_GRID = [-12, -6, 0, 6, 12];
  const LOG_MIN = Math.log10(EQ_FREQ_MIN);
  const LOG_MAX = Math.log10(EQ_FREQ_MAX);

  const freqToX = (f: number) => LEFT + ((Math.log10(f) - LOG_MIN) / (LOG_MAX - LOG_MIN)) * (W - LEFT - RIGHT);
  const xToFreq = (x: number) => Math.pow(10, LOG_MIN + ((x - LEFT) / (W - LEFT - RIGHT)) * (LOG_MAX - LOG_MIN));
  const gainToY = (g: number) => TOP + ((MAX_GAIN - g) / (MAX_GAIN - MIN_GAIN)) * (H - TOP - BOTTOM);
  const yToGain = (y: number) => clampGain(MAX_GAIN - ((y - TOP) / (H - TOP - BOTTOM)) * (MAX_GAIN - MIN_GAIN));

  function onBandDown(b: number, e: PointerEvent): void {
    dragging = b;
    view.eqBand = b;
    (e.target as Element).setPointerCapture(e.pointerId);
    e.preventDefault();
    e.stopPropagation();
  }
  function onMove(e: PointerEvent): void {
    if (dragging === null) return;
    const p = pointIn(svgEl, e);
    const band = bands[dragging];
    // Only what moved: a drag straight up or down leaves the frequency as it is.
    const freq = xToFreq(p.x);
    if (Math.abs(Math.log2(freq / band.freq)) > 1 / 96) setFreq(dragging, freq);
    const gain = yToGain(p.y);
    // Near the line a hand means the line; a key or a number says what it means.
    if (Math.abs(gain - band.gainDb) > 0.01) setGain(dragging, Math.abs(gain) < ZERO_SNAP_DB ? 0 : gain);
  }
  function onUp(): void {
    dragging = null;
  }
  // The wheel on a point: its Q, a twelfth of an octave of Q a notch.
  function onBandWheel(b: number, e: WheelEvent): void {
    e.preventDefault();
    view.eqBand = b;
    setQ(b, movedQ(bands[b].q, e.deltaY < 0 ? 1 : -1));
  }
  // A band from the keyboard: up and down its gain (0.5 dB, with shift 0.1),
  // sideways its frequency (a twelfth of an octave, with shift a 48th),
  // + and - its Q, home 0 dB.
  function onBandKey(b: number, e: KeyboardEvent): void {
    const band = bands[b];
    const fine = e.shiftKey;
    switch (e.key) {
      case 'ArrowUp': setGain(b, band.gainDb + (fine ? 0.1 : 0.5)); break;
      case 'ArrowDown': setGain(b, band.gainDb - (fine ? 0.1 : 0.5)); break;
      case 'ArrowRight': setFreq(b, movedFreq(band.freq, fine ? 1 / 48 : 1 / 12)); break;
      case 'ArrowLeft': setFreq(b, movedFreq(band.freq, fine ? -1 / 48 : -1 / 12)); break;
      case '+': case '=': setQ(b, movedQ(band.q, 1)); break;
      case '-': setQ(b, movedQ(band.q, -1)); break;
      case 'Home': setGain(b, 0); break;
      default: return;
    }
    view.eqBand = b;
    e.preventDefault();
  }

  const CURVE_STEPS = 200;
  const curve = $derived.by(() => {
    let d = '';
    for (let step = 0; step <= CURVE_STEPS; step++) {
      const f = EQ_FREQ_MIN * Math.pow(EQ_FREQ_MAX / EQ_FREQ_MIN, step / CURVE_STEPS);
      const db = clampGain(eqResponseDb(f, bands));
      d += `${step === 0 ? 'M' : ' L'} ${freqToX(f).toFixed(2)},${gainToY(db).toFixed(2)}`;
    }
    return d;
  });
  const fill = $derived(`${curve} L ${W - RIGHT},${H - BOTTOM} L ${LEFT},${H - BOTTOM} Z`);

  const gridLabel = (f: number) => (f >= 1000 ? `${f / 1000}k` : `${f}`);
  const shapeName = (b: EqBandSpec) => (b.shape === 'bell' ? 'bell' : b.shape === 'lowShelf' ? 'low shelf' : 'high shelf');
  const bandText = (i: number, b: EqBandSpec) =>
    `Band ${i + 1} (${shapeName(b)}): ${formatFreq(b.freq)}, ${b.gainDb > 0 ? '+' : ''}${b.gainDb.toFixed(1)} dB, Q ${b.q.toFixed(2)}`;
  const bandTitle = (i: number, b: EqBandSpec) => !analog
    ? `${bandText(i, b)}. Classic: drag up and down for the gain (dB); frequency, Q and shape act in Analog`
    : `${bandText(i, b)}. Drag sideways for the frequency (Hz), up and down for the gain (dB), the wheel for the Q (0.3 to 10)${b.shape === 'bell' ? '' : '; for a shelf the frequency is its corner, where it has half its gain'}`;
</script>

<div class="eq-editor-wrap">
  <div class="eq-design">
    <div class="eq-bands" role="radiogroup" aria-label="EQ Design">
    <button
      class="shelf-btn"
      class:active={!analog}
      role="radio"
      aria-checked={!analog}
      data-testid="btn-eq-design-classic"
      data-param-id={EQ_DESIGN_PARAM} data-value={0}
      title="Classic: the graphic EQ, eight bells at fixed frequencies; only their gains act, no latency"
      onclick={() => paramStore.send(EQ_DESIGN_PARAM, 0)}
    >CLASSIC</button>
    <button
      class="shelf-btn"
      class:active={analog}
      role="radio"
      aria-checked={analog}
      data-testid="btn-eq-design-analog"
      data-param-id={EQ_DESIGN_PARAM} data-value={1}
      title="Analog: parametric, each band's frequency, Q and the two shelves act; 23 samples of latency, told to the host"
      onclick={() => paramStore.send(EQ_DESIGN_PARAM, 1)}
    >ANALOG</button>
    </div>
    <div class="eq-bands" role="radiogroup" aria-label="EQ Band">
      {#each bands as band, i}
        <button
          class="shelf-btn"
          class:active={i === view.eqBand}
          role="radio"
          aria-checked={i === view.eqBand}
          aria-label="EQ band {i + 1}"
          data-testid="radio-eq-band-{i + 1}"
          title="{bandText(i, band)}: choose it for the number fields"
          onclick={() => { view.eqBand = i; }}
        >{i + 1}</button>
      {/each}
    </div>
  </div>
  <div class="eq-head">
    <button
      class="shelf-btn"
      class:active={lowShelf}
      class:inactive={!analog}
      aria-pressed={lowShelf}
      aria-disabled={!analog}
      data-testid="btn-eq-low-shelf"
      data-param-id={EQ_LOW_SHELF_PARAM} data-value={1} data-off={0}
      title={analog ? 'Band 1 as a low shelf: its gain below its corner frequency instead of a bell around it' : 'Band 1 as a low shelf: acts in Analog only'}
      onclick={() => { if (analog) paramStore.send(EQ_LOW_SHELF_PARAM, lowShelf ? 0 : 1); }}
    >1 SHELF</button>
    <div class="eq-fields" role="group" aria-label={bandText(view.eqBand, bands[view.eqBand])}>
      <ScrubField
        label="EQ band {view.eqBand + 1} frequency" testid="field-eq-freq" paramId={EQ_FREQ_PARAMS[view.eqBand]}
        min={EQ_FREQ_MIN} max={EQ_FREQ_MAX} step={0.1} log defaultValue={EQ_BAND_FREQS[view.eqBand]}
        value={bands[view.eqBand].freq} disabled={!analog} format={formatFreq} parse={parseFreq}
        title={analog ? `Frequency of band ${view.eqBand + 1}: drag, wheel, arrow keys, or double-click to type (1.5k is 1500 Hz)` : 'Classic plays its bands at fixed frequencies; this acts in Analog'}
        onchange={(hz) => setFreq(view.eqBand, hz)}
      />
      <ScrubField
        label="EQ band {view.eqBand + 1} gain" testid="field-eq-gain" paramId={GAIN_PARAM + view.eqBand}
        min={MIN_GAIN} max={MAX_GAIN} step={0.1} defaultValue={0}
        value={bands[view.eqBand].gainDb} format={(db) => `${db > 0 ? '+' : ''}${db.toFixed(1)} dB`}
        title="Gain of band {view.eqBand + 1}: drag, wheel, arrow keys, or double-click to type"
        onchange={(db) => setGain(view.eqBand, db)}
      />
      <ScrubField
        label="EQ band {view.eqBand + 1} Q" caption="Q" testid="field-eq-q" paramId={EQ_Q_PARAMS[view.eqBand]}
        min={EQ_Q_MIN} max={EQ_Q_MAX} step={0.001} log defaultValue={EQ_Q}
        value={bands[view.eqBand].q} disabled={!analog} format={(q) => q.toFixed(2)}
        title={analog ? `Q of band ${view.eqBand + 1}: drag, wheel, arrow keys, or double-click to type` : 'Classic plays its bands at a fixed Q; this acts in Analog'}
        onchange={(q) => setQ(view.eqBand, q)}
      />
    </div>
    <button
      class="shelf-btn"
      class:active={highShelf}
      class:inactive={!analog}
      aria-pressed={highShelf}
      aria-disabled={!analog}
      data-testid="btn-eq-high-shelf"
      data-param-id={EQ_HIGH_SHELF_PARAM} data-value={1} data-off={0}
      title={analog ? 'Band 8 as a high shelf: its gain above its corner frequency instead of a bell around it' : 'Band 8 as a high shelf: acts in Analog only'}
      onclick={() => { if (analog) paramStore.send(EQ_HIGH_SHELF_PARAM, highShelf ? 0 : 1); }}
    >8 SHELF</button>
  </div>
  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <svg
    bind:this={svgEl}
    viewBox="0 0 {W} {H}"
    preserveAspectRatio="xMidYMid meet"
    class="eq-editor"
    aria-label="Parametric Equalizer"
    data-testid="canvas-eq"
    onpointermove={onMove}
    onpointerup={onUp}
  >
    <title>The master EQ: eight bands in series, the line what they do together (dB over Hz)</title>
    {#each FREQ_GRID as f}
      <line x1={freqToX(f)} y1={TOP} x2={freqToX(f)} y2={H - BOTTOM} stroke="var(--bg-elevated)" stroke-width="0.5" />
      <text x={freqToX(f)} y={H - 4} fill="var(--text-dim)" font-size="10" text-anchor="middle" font-family="'JetBrains Mono', monospace">{gridLabel(f)}</text>
    {/each}
    {#each GAIN_GRID as g}
      <line x1={LEFT} y1={gainToY(g)} x2={W - RIGHT} y2={gainToY(g)}
        stroke={g === 0 ? 'var(--border-glow)' : 'var(--bg-elevated)'} stroke-width={g === 0 ? 1 : 0.5} />
      <text x={LEFT - 4} y={gainToY(g) + 3.5} fill="var(--text-dim)" font-size="10" text-anchor="end" font-family="'JetBrains Mono', monospace">{g > 0 ? '+' : ''}{g}</text>
    {/each}

    <path d={fill} fill="rgba(255, 145, 0, 0.06)" />
    <path d={curve} fill="none" stroke="var(--color-fx)" stroke-width="2" stroke-linecap="round" data-testid="path-eq-curve" />

    {#each bands as band, i}
      <g class="eq-band" class:selected={i === view.eqBand}>
        <circle
          cx={freqToX(band.freq)}
          cy={gainToY(band.gainDb)}
          r={BAND_R}
          class="eq-handle"
          class:shelf={band.shape !== 'bell'}
          role="slider"
          tabindex="0"
          aria-label={bandText(i, band)}
          aria-valuemin={MIN_GAIN}
          aria-valuemax={MAX_GAIN}
          aria-valuenow={band.gainDb}
          data-testid="handle-eq-band-{i + 1}"
          data-param-id="{GAIN_PARAM + i} {EQ_FREQ_PARAMS[i]} {EQ_Q_PARAMS[i]}" data-shown="{band.gainDb} {band.freq} {band.q}"
          data-drag-unit={gainToY(1) - gainToY(0)}
          data-freq={band.freq}
          data-q={band.q}
          onpointerdown={(e) => onBandDown(i, e)}
          onwheel={(e) => onBandWheel(i, e)}
          onkeydown={(e) => onBandKey(i, e)}
          onfocus={() => { view.eqBand = i; }}
        ><title>{bandTitle(i, band)}</title></circle>
        <text x={freqToX(band.freq)} y={gainToY(band.gainDb) - BAND_R - 3} fill="var(--text-dim)" font-size="10"
          text-anchor="middle" font-family="'JetBrains Mono', monospace" pointer-events="none">{i + 1}</text>
      </g>
    {/each}
  </svg>
</div>

<style>
  .eq-editor-wrap {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-height: 0;
  }
  .eq-head {
    display: flex;
    align-items: center;
    gap: 0.25rem;
  }
  .eq-fields {
    flex: 1;
    display: flex;
    justify-content: center;
    gap: 0.25rem;
    min-width: 0;
  }
  .eq-bands {
    display: flex;
    gap: 2px;
  }
  .eq-design {
    display: flex;
    gap: 4px;
    justify-content: space-between;
    margin-bottom: 4px;
  }

  /* A control that acts in the other design: seen, not working. */
  .shelf-btn.inactive {
    opacity: 0.45;
    cursor: default;
  }

  .shelf-btn {
    padding: 0.125rem 0.35rem;
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    cursor: pointer;
    min-height: 1.15rem;
  }
  .shelf-btn:hover {
    color: var(--text-primary);
  }
  .shelf-btn.active {
    background: var(--bg-elevated);
    color: var(--color-fx);
  }
  .eq-editor {
    flex: 1;
    width: 100%;
    min-height: 0;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    display: block;
  }
  .eq-handle {
    fill: var(--color-fx);
    stroke: var(--viz-bg);
    stroke-width: 2;
    cursor: move;
    transition: r 0.1s ease;
    filter: drop-shadow(0 0 4px color-mix(in srgb, var(--color-fx) 50%, transparent));
  }
  .eq-handle.shelf {
    stroke: var(--color-fx);
    fill: var(--viz-bg);
  }
  .eq-band.selected .eq-handle,
  .eq-handle:hover,
  .eq-handle:active {
    r: 8;
  }
</style>
