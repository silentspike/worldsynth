<script lang="ts">
  import { P } from '$lib/params/engine';
  import { untrack } from 'svelte';
  import Knob from './Knob.svelte';
  import { formantShape, formantLevelDb, vowelAt } from '$lib/utils/formant';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import { layerStore, LAYER_COUNT, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { view } from '$lib/stores/view.svelte';

  // 8 filter algorithms (must match engine FilterAlgorithm enum order)
  const FILTER_TYPES = ['SVF', 'Ladder', 'Comb', 'Formant', 'Phaser', 'Diode', 'K35', 'SallenKey'] as const;
  // Filter 2: SVF sub-modes only (always SVF, serial)
  // The modes in the engine's order (filter.zig Mode: lp, hp, bp, notch, peak,
  // shelf, allpass; filter 2 with Off before them). "Allpass" stood where the
  // engine has the shelf: it played the shelf, and the allpass was out of
  // reach (#529).
  const FILTER2_TYPES = ['Off', 'LP', 'HP', 'BP', 'Notch', 'Peak', 'Shelf', 'Allpass'] as const;
  // SVF sub-modes (only shown when Filter 1 type = SVF)
  const SVF_MODES = ['LP', 'HP', 'BP', 'Notch', 'Peak', 'Shelf', 'Allpass'] as const;

  interface FilterState {
    type: string;
    cutoff: number;
    resonance: number;
    subMode: number;
    morph: number;
  }

  // Starts from what the parameter store knows (the engine reports its
  // values after connecting and after a reset), see OscSection.
  function storedInt(id: number): number {
    return Math.round(paramStore.stored(id, 0));
  }
  // ... and follows it (follow.svelte.ts): a type another client, MIDI or
  // the scene morph set is shown.
  const readFilters = (): FilterState[] =>
    Array.from({ length: LAYER_COUNT }, (_, l) => ({
      type: FILTER_TYPES[Math.round(paramStore.storedIn(l, 30, 0))] ?? 'SVF',
      cutoff: paramStore.storedIn(l, P.filter_cutoff, 8000),
      resonance: paramStore.storedIn(l, P.filter_resonance, 0),
      subMode: Math.min(SVF_MODES.length - 1, Math.max(0, Math.round(paramStore.storedIn(l, 38, 0)))),
      morph: paramStore.storedIn(l, P.filter_morph, 0),
    }));
  const readFilters2 = (): FilterState[] =>
    Array.from({ length: LAYER_COUNT }, (_, l) => ({
      type: FILTER2_TYPES[Math.round(paramStore.storedIn(l, 44, 0))] ?? 'Off',
      cutoff: paramStore.storedIn(l, P.filter2_cutoff, 1000),
      resonance: paramStore.storedIn(l, P.filter2_resonance, 0),
      subMode: 0,
      morph: 0,
    }));
  let allFilters = $state<FilterState[]>(readFilters());
  let allFilters2 = $state<FilterState[]>(readFilters2());
  follow(readFilters, (v) => (allFilters = v));
  follow(readFilters2, (v) => (allFilters2 = v));

  // The filters of all voices in or out of the signal. The engine holds the
  // state (0 = in), so the switch shows it after a connect, a reset and a
  // preset.
  const FILTER_BYPASS_PARAM_ID = P.filter_bypass;
  let filterBypassed = $derived(paramStore.stored(FILTER_BYPASS_PARAM_ID, 0) > 0.5);
  function toggleFilterBypass() {
    paramStore.send(FILTER_BYPASS_PARAM_ID, filterBypassed ? 0 : 1);
  }

  let layerOffset = $derived(layerStore.active * LAYER_STRIDE);
  let filterType = $derived(
    view.filter === 1 ? allFilters[layerStore.active].type : allFilters2[layerStore.active].type
  );
  let cutoff = $state(8000);
  let resonance = $state(0);

  // Is current filter 1 type SVF?
  let isSvf = $derived(view.filter === 1 && filterType === 'SVF');
  // Morph is the character control of the filter types that have one: the
  // blend LP-BP-HP of the SVF, the damping of the comb (from the metallic comb
  // to a string that loses its highs), the vowel of the formant filter. The
  // knob used to exist for the SVF only, so the other two could not be reached.
  let usesMorph = $derived(view.filter === 1 && (filterType === 'SVF' || filterType === 'Comb' || filterType === 'Formant'));
  let morphLabel = $derived(filterType === 'Comb' ? 'Damp' : filterType === 'Formant' ? 'Vowel' : 'Morph');
  // The formant filter's cutoff is where its formants stand and its resonance
  // how sharp they are (WP-444, formant_filter.zig): named as what they do.
  let isFormant = $derived(view.filter === 1 && filterType === 'Formant');
  let cutoffLabel = $derived(isFormant ? 'Place' : 'Cutoff');
  let resoLabel = $derived(isFormant ? 'Sharp' : 'Reso');
  let cutoffHint = $derived(isFormant ? 'Where the formants stand: at 1000 Hz as sung, each moved by the cube root of the ratio (Hz)' : '');
  let resoHint = $derived(isFormant ? 'How sharp the formants are: 0 as sung, 1 a quarter of their width' : '');
  let morphHint = $derived(isFormant ? 'The vowel: A 0, E 0.25, I 0.5, O 0.75, U 1, glided between' : '');

  // Dynamic ParamIDs
  let typeParamId = $derived(view.filter === 1 ? 30 + layerOffset : 44 + layerOffset);
  let cutoffParamId = $derived(view.filter === 1 ? 31 + layerOffset : 45 + layerOffset);
  let resoParamId = $derived(view.filter === 1 ? 32 + layerOffset : 46 + layerOffset);
  let driveParamId = $derived(view.filter === 1 ? 33 + layerOffset : 47 + layerOffset);
  let subModeParamId = $derived(38 + layerOffset);
  let morphParamId = $derived(39 + layerOffset);
  let keyTrackParamId = $derived(48 + layerOffset);
  // The morph as the engine holds it: the formant curve shows its vowel.
  let morph = $derived(paramStore.stored(morphParamId, 0));

  let currentTypes = $derived(view.filter === 1 ? FILTER_TYPES : FILTER2_TYPES);

  // Layer/tab switch → load values
  $effect(() => {
    const li = layerStore.active;
    const tab = view.filter;
    untrack(() => {
      const src = tab === 1 ? allFilters[li] : allFilters2[li];
      cutoff = src.cutoff;
      resonance = src.resonance;
    });
  });

  // Knob change → save values
  $effect(() => {
    const c = cutoff;
    const r = resonance;
    untrack(() => {
      const li = layerStore.active;
      if (view.filter === 1) {
        allFilters[li] = { ...allFilters[li], cutoff: c, resonance: r };
      } else {
        allFilters2[li] = { ...allFilters2[li], cutoff: c, resonance: r };
      }
    });
  });

  let curveCanvas: HTMLCanvasElement | undefined = $state();

  function onTypeChange(newType: string): void {
    const li = layerStore.active;
    if (view.filter === 1) {
      allFilters = allFilters.map((f, i) => (i === li ? { ...f, type: newType } : f));
      paramStore.send(P.filter_type + layerOffset, FILTER_TYPES.indexOf(newType as typeof FILTER_TYPES[number]));
    } else {
      allFilters2 = allFilters2.map((f, i) => (i === li ? { ...f, type: newType } : f));
      paramStore.send(P.filter2_type + layerOffset, FILTER2_TYPES.indexOf(newType as typeof FILTER2_TYPES[number]));
    }
  }

  function onSubModeChange(idx: number): void {
    const li = layerStore.active;
    allFilters[li] = { ...allFilters[li], subMode: idx };
    paramStore.send(subModeParamId, idx);
  }

  function freqToX(freq: number, w: number): number {
    return (Math.log(freq / 20) / Math.log(1000)) * w;
  }

  // The scale of the computed curves: what lies above and below 0 dB.
  const CURVE_DB_TOP = 24;
  const CURVE_DB_BOTTOM = -48;
  /** The damping the display stops at: the engine's k reaches 0 at full resonance. */
  const CURVE_K_MIN = 0.02;
  /** The formant curve's scale: its bands lift up to 35 dB (formant.ts). */
  const FORMANT_DB_TOP = 36;
  const FORMANT_DB_BOTTOM = -36;

  /**
   * The level in dB of the state-variable filter at `x` = frequency / cutoff,
   * with the damping `k` = 2 - 2 * resonance, as src/dsp/filter.zig mixes its
   * outputs (small signals; the level limit at high resonance is not in it).
   */
  function svfLevelDb(mode: string, x: number, k: number): number {
    const re = 1 - x * x;
    const im = k * x;
    const den = Math.hypot(re, im);
    let num = 1;
    switch (mode) {
      case 'HP': num = x * x; break;
      case 'BP': num = x; break;
      case 'Notch': num = Math.abs(re); break;
      case 'Peak': num = 1 + x * x; break;
      case 'Shelf': num = Math.hypot(re, 2 * im); break;
      case 'Allpass': num = den; break;
    }
    return 20 * Math.log10(Math.max(num / den, 1e-6));
  }

  function drawCurve(): void {
    if (!curveCanvas) return;
    const ctx = curveCanvas.getContext('2d');
    if (!ctx) return;

    const dpr = window.devicePixelRatio || 1;
    const rect = curveCanvas.getBoundingClientRect();
    const w = Math.round(rect.width * dpr);
    const h = Math.round(rect.height * dpr);

    if (curveCanvas.width !== w || curveCanvas.height !== h) {
      curveCanvas.width = w;
      curveCanvas.height = h;
    }

    ctx.clearRect(0, 0, w, h);

    const cutoffX = freqToX(cutoff, w);
    const peakHeight = resonance * h * 0.6;
    const baseY = h * 0.15;
    const ft = filterType;

    ctx.fillStyle = 'rgba(224, 64, 251, 0.08)';
    ctx.strokeStyle = '#e040fb';
    ctx.lineWidth = 1.5 * dpr;

    // Filter 2 and the SVF of filter 1 are the same state-variable filter:
    // their curve is computed. (A sketch of a low-pass stood for all of
    // filter 2's types, and for "Off".)
    const svfMode = view.filter === 2
      ? ft
      : ft === 'SVF' ? SVF_MODES[allFilters[layerStore.active]?.subMode ?? 0] : null;
    const dbToY = (db: number): number =>
      ((CURVE_DB_TOP - db) / (CURVE_DB_TOP - CURVE_DB_BOTTOM)) * h;

    if (svfMode !== null) {
      // 0 dB
      ctx.save();
      ctx.strokeStyle = 'rgba(255, 255, 255, 0.07)';
      ctx.lineWidth = dpr;
      ctx.beginPath();
      ctx.moveTo(0, dbToY(0));
      ctx.lineTo(w, dbToY(0));
      ctx.stroke();
      ctx.restore();
    }

    if (svfMode === 'Off') {
      // Not in the signal: the level stays where it is.
      ctx.strokeStyle = 'rgba(224, 64, 251, 0.35)';
      ctx.setLineDash([4 * dpr, 4 * dpr]);
      ctx.beginPath();
      ctx.moveTo(0, dbToY(0));
      ctx.lineTo(w, dbToY(0));
      ctx.stroke();
      ctx.setLineDash([]);
      ctx.font = `700 ${10 * dpr}px 'JetBrains Mono', monospace`;
      ctx.fillStyle = 'rgba(255, 255, 255, 0.35)';
      ctx.textAlign = 'center';
      ctx.fillText('FILTER 2 OFF', w / 2, dbToY(0) + 16 * dpr);
      ctx.textAlign = 'start';
    } else if (svfMode !== null) {
      const k = Math.max(CURVE_K_MIN, 2 - 2 * Math.max(0, Math.min(1, resonance)));
      ctx.beginPath();
      for (let x = 0; x <= w; x++) {
        const freq = 20 * Math.pow(1000, x / w);
        const db = svfLevelDb(svfMode, freq / Math.max(20, cutoff), k);
        const y = Math.max(dpr, Math.min(h, dbToY(db)));
        x === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y);
      }
      ctx.stroke();
      ctx.lineTo(w, h);
      ctx.lineTo(0, h);
      ctx.closePath();
      ctx.fill();
    } else if (ft === 'Comb') {
      // Comb: periodic peaks (kamm-muster)
      ctx.beginPath();
      const period = cutoffX > 0 ? w / Math.max(2, w / cutoffX) : w / 4;
      for (let x = 0; x < w; x++) {
        const comb = Math.abs(Math.sin(x / period * Math.PI));
        const y = baseY + (1 - comb * (0.5 + resonance * 0.4)) * (h * 0.7);
        x === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y);
      }
      ctx.stroke();
    } else if (ft === 'Formant') {
      // The five band-passes of formant_filter.zig, computed (formant.ts):
      // the vowel of the morph, placed by the cutoff, as sharp as the
      // resonance says. Their bands lift up to 35 dB, so this curve has its
      // own scale of the same 72 dB, 0 dB at its middle.
      const shape = formantShape(morph, cutoff, resonance);
      const fToY = (db: number): number =>
        ((FORMANT_DB_TOP - db) / (FORMANT_DB_TOP - FORMANT_DB_BOTTOM)) * h;
      ctx.save();
      ctx.strokeStyle = 'rgba(255, 255, 255, 0.07)';
      ctx.lineWidth = dpr;
      ctx.beginPath();
      ctx.moveTo(0, fToY(0));
      ctx.lineTo(w, fToY(0));
      ctx.stroke();
      ctx.restore();
      ctx.beginPath();
      for (let x = 0; x <= w; x++) {
        const freq = 20 * Math.pow(1000, x / w);
        const y = Math.max(dpr, Math.min(h, fToY(formantLevelDb(shape, freq))));
        x === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y);
      }
      ctx.stroke();
      ctx.lineTo(w, h);
      ctx.lineTo(0, h);
      ctx.closePath();
      ctx.fill();
    } else if (ft === 'Phaser') {
      // Phaser: notch-comb pattern
      ctx.beginPath();
      for (let x = 0; x < w; x++) {
        const freq = 20 * Math.pow(1000, x / w);
        const notch = Math.abs(Math.cos(Math.log2(freq / cutoff) * 4 * Math.PI));
        const y = baseY + (1 - notch * 0.7) * (h * 0.7);
        x === 0 ? ctx.moveTo(x, y) : ctx.lineTo(x, y);
      }
      ctx.stroke();
    } else {
      // LP-style: SVF, Ladder, Diode, K35, SallenKey (+ SVF sub-modes)
      const subMode = allFilters[layerStore.active]?.subMode ?? 0;
      const isHP = (ft === 'SVF' && view.filter === 1 && subMode === 1) ||
                   (view.filter === 2 && filterType === 'HP');
      const isBP = (ft === 'SVF' && view.filter === 1 && subMode === 2) ||
                   (view.filter === 2 && filterType === 'BP');
      const steep = ft === 'Ladder' || ft === 'Diode' || ft === 'K35'; // 24dB vs 12dB

      ctx.beginPath();
      if (isHP) {
        // HP curve: rolloff below cutoff
        ctx.moveTo(0, h * 0.85);
        const rollStart = Math.max(0, cutoffX - w * 0.35);
        ctx.quadraticCurveTo(rollStart + (cutoffX - rollStart) * 0.7, h * 0.15, cutoffX, baseY);
        if (resonance > 0.01) {
          ctx.quadraticCurveTo(cutoffX + peakHeight * 0.1, baseY - peakHeight, cutoffX + peakHeight * 0.3, baseY);
        }
        ctx.lineTo(w, baseY);
      } else if (isBP) {
        // BP curve: peak at cutoff
        const bw = w * 0.15 * (1 - resonance * 0.5);
        ctx.moveTo(0, h * 0.85);
        ctx.quadraticCurveTo(cutoffX - bw, h * 0.5, cutoffX, baseY - peakHeight * 0.5);
        ctx.quadraticCurveTo(cutoffX + bw, h * 0.5, w, h * 0.85);
      } else {
        // LP curve (default)
        ctx.moveTo(0, baseY);
        ctx.lineTo(cutoffX - peakHeight * 0.3, baseY);
        if (resonance > 0.01) {
          ctx.quadraticCurveTo(cutoffX, baseY - peakHeight, cutoffX + peakHeight * 0.15, baseY);
        } else {
          ctx.lineTo(cutoffX, baseY);
        }
        const slopeMultiplier = steep ? 0.2 : 0.35;
        const rolloffEnd = Math.min(cutoffX + w * slopeMultiplier, w);
        ctx.quadraticCurveTo(cutoffX + (rolloffEnd - cutoffX) * 0.3, baseY + h * 0.15, rolloffEnd, h * 0.85);
        ctx.lineTo(w, h * 0.85);
      }
      ctx.stroke();

      // Fill under curve
      ctx.lineTo(w, h);
      ctx.lineTo(0, h);
      ctx.closePath();
      ctx.fill();
    }
  }

  $effect(() => {
    cutoff; resonance; filterType; morph;
    drawCurve();
  });

  $effect(() => {
    if (!curveCanvas) return;
    const observer = new ResizeObserver(() => drawCurve());
    observer.observe(curveCanvas);
    return () => observer.disconnect();
  });
</script>

<section class="filter-section" aria-label="Filter">
  <div class="filter-header">
    <h3 class="section-title" data-section="filter">FILTER</h3>
    <button
      class="tab-btn power-btn"
      data-testid="btn-filter-power"
      data-param-id={FILTER_BYPASS_PARAM_ID} data-value={0} data-off={1}
      class:active={!filterBypassed}
      aria-pressed={!filterBypassed}
      aria-label="Filter On"
      title={filterBypassed ? 'Filter is bypassed' : 'Filter is in the signal'}
      onclick={toggleFilterBypass}
    >{filterBypassed ? 'OFF' : 'ON'}</button>
    <div class="filter-tab-toggle" role="radiogroup" aria-label="Filter Select">
      <button
        class="tab-btn"
        data-testid="tab-filter-1"
        class:active={view.filter === 1}
        aria-pressed={view.filter === 1}
        aria-label="Filter 1"
        onclick={() => view.filter = 1}
      >1</button>
      <button
        class="tab-btn"
        data-testid="tab-filter-2"
        class:active={view.filter === 2}
        aria-pressed={view.filter === 2}
        aria-label="Filter 2"
        onclick={() => view.filter = 2}
      >2</button>
    </div>
    <select
      class="type-select"
      data-testid="select-filter-{view.filter}-type"
      data-param-id={typeParamId}
      value={filterType}
      aria-label="Filter {view.filter} Type"
      onchange={(e) => onTypeChange((e.target as HTMLSelectElement).value)}
    >
      {#each currentTypes as ft, t}
        <option data-value={t} value={ft}>{ft}</option>
      {/each}
    </select>
    {#if isSvf}
      <select
        class="type-select sub-mode-select"
        data-testid="select-filter-{view.filter}-submode"
        data-param-id={subModeParamId}
        value={SVF_MODES[allFilters[layerStore.active]?.subMode ?? 0]}
        aria-label="SVF Sub-Mode"
        onchange={(e) => onSubModeChange(SVF_MODES.indexOf((e.target as HTMLSelectElement).value as typeof SVF_MODES[number]))}
      >
        {#each SVF_MODES as mode, m}
          <option data-value={m} value={mode}>{mode}</option>
        {/each}
      </select>
    {/if}
    <!-- In the header: under the knobs it sat on the card's lower edge. -->
    {#if view.filter === 2}
    <div class="routing-toggle" role="radiogroup" aria-label="Filter Routing" title="How filter 2 stands to filter 1: in series, in parallel, or split">
      {#each ['SER', 'PAR', 'SPLIT'] as mode, idx}
        <button
          class="routing-btn"
          class:active={paramStore.get(49 + layerOffset) === idx}
          data-testid="radio-filter-routing-{mode.toLowerCase()}"
          data-param-id={P.filter_routing + layerOffset} data-value={idx}
          aria-label="Routing {mode}"
          aria-pressed={paramStore.get(49 + layerOffset) === idx}
          onclick={() => paramStore.send(P.filter_routing + layerOffset, idx)}
        >{mode}</button>
      {/each}
    </div>
    {/if}
  </div>

  <div class="curve-wrap">
    <canvas
      bind:this={curveCanvas}
      class="filter-curve"
      data-testid="canvas-filter-curve"
      aria-label="Filter Response Curve"
    ></canvas>
    {#if isFormant}
      <!-- The vowel the morph stands nearest to: the knob says 0..1, this says which. -->
      <span class="curve-vowel" data-testid="label-filter-vowel" data-test-text title="The vowel of the formant filter: Vowel (morph) A 0, E 0.25, I 0.5, O 0.75, U 1; Place moves the formants, Sharp narrows them">VOWEL {vowelAt(morph)}</span>
    {/if}
  </div>

  <div class="knob-row">
    <Knob label="Filter Cutoff" displayLabel={cutoffLabel} hint={cutoffHint} paramId={cutoffParamId} min={20} max={20000} scale="log" bind:value={cutoff} unit="Hz" color="var(--color-filter)" defaultValue={1000} />
    <Knob label="Filter Reso" displayLabel={resoLabel} hint={resoHint} paramId={resoParamId} min={0} max={1} bind:value={resonance} color="var(--color-filter)" defaultValue={0} />
    <Knob label="Filter Drive" displayLabel="Drive" paramId={driveParamId} min={0} max={1} value={0} color="var(--color-filter)" defaultValue={0} />
    {#if usesMorph}
      <Knob label="Filter Morph" displayLabel={morphLabel} hint={morphHint} paramId={morphParamId} min={0} max={1} value={0} color="var(--color-filter)" defaultValue={0} />
    {/if}
    {#if view.filter === 1}
      <Knob label="Filter Key Track" displayLabel="KeyTrk" paramId={keyTrackParamId} min={0} max={1} value={0} color="var(--color-filter)" defaultValue={0} />
    {/if}
  </div>
</section>

<style>
/* ══ FILTERSECTION ═════════════════════════════════════════
 * WAS: Filter mit Kurven-Canvas + Cutoff/Reso/Drive/Morph Knobs
 * STIL: .filter-section, .filter-curve, .type-select
 * FIXIERT: Box-Größe (200px von parent), Canvas-Höhe
 * BODY: Cutoff/Reso/Drive/Morph Werte, Filter-Typ, Sub-Mode
 * ══════════════════════════════════════════════════════════ */
  .filter-section {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.5rem;
    display: flex;
    flex-direction: column;
    gap: 0.375rem;
    box-shadow: var(--panel-shadow);
  }

  .filter-header {
    display: flex;
    align-items: center;
    gap: 0.5rem;
  }

  .section-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-filter);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-filter) 40%, transparent);
  }

  .filter-tab-toggle {
    display: flex;
    gap: 1px;
  }

  .tab-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    width: 18px;
    height: 16px;
    padding: 0;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .tab-btn.power-btn {
    width: 28px;
  }

  .tab-btn:hover {
    color: var(--text-secondary);
    border-color: var(--border-glow);
  }

  .tab-btn.active {
    background: color-mix(in srgb, var(--color-filter) 15%, var(--bg-recessed));
    color: var(--color-filter);
    border-color: color-mix(in srgb, var(--color-filter) 30%, transparent);
  }

  .tab-btn:focus-visible {
    outline: 1px solid var(--color-filter);
  }

  .type-select {
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0.1875rem 0.4rem;
    font-size: 0.6875rem;
    font-family: 'Outfit', sans-serif;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 0.4rem center;
    padding-right: 1.25rem;
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .sub-mode-select {
    max-width: 4rem;
    font-size: 0.6rem;
  }

  .type-select:focus-visible {
    outline: 1px solid var(--color-filter);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3), 0 0 8px color-mix(in srgb, var(--color-filter) 25%, transparent);
  }

  .type-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .curve-wrap {
    position: relative;
  }
  .curve-vowel {
    position: absolute;
    top: 2px;
    right: 5px;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-dim);
    pointer-events: none;
  }
  .filter-curve {
    width: 100%;
    height: 3.5rem;
    border-radius: 4px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
  }

  .knob-row {
    display: flex;
    gap: 0.375rem;
    justify-content: center;
  }

  .routing-toggle {
    display: flex;
    gap: 1px;
    margin-left: auto;
  }

  .routing-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 0.125rem 0.375rem;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .routing-btn:hover {
    color: var(--text-secondary);
    border-color: var(--border-glow);
  }

  .routing-btn.active {
    background: color-mix(in srgb, var(--color-filter) 15%, var(--bg-recessed));
    color: var(--color-filter);
    border-color: color-mix(in srgb, var(--color-filter) 30%, transparent);
  }
</style>
