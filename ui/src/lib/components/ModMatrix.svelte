<script lang="ts">
  import { MOD_MATRIX_RAW_BASE, MOD_MATRIX_SLOT_STRIDE } from '$lib/params/raw';
  import { untrack } from 'svelte';
  import { paramStore } from '$lib/stores/params.svelte';

  import { P } from '$lib/params/engine';
  import { DRAW_PARAMS, DRAW_SHAPES, drawStroke, drawTable, pointAt, setDrawTable } from '$lib/params/lfoDraw';
  import { layerStore } from '$lib/stores/layer.svelte';
  import { view } from '$lib/stores/view.svelte';

  let { onswitch, drawMode = false }: {
    onswitch?: () => void;
    drawMode?: boolean;
  } = $props();

  // The drawn table of LFO 1, the one the LFO section draws too (#539).
  let largeDrawPoints = $derived(drawTable());
  let lastDrawIndex: number | null = null;
  /** Drawing plays the drawn table: LFO 1 takes the waveform Draw (6). */
  function useDrawWaveform(): void {
    if (Math.round(paramStore.stored(P.lfo_waveform, 0)) !== 6) paramStore.send(P.lfo_waveform, 6);
  }
  function drawPreset(values: readonly number[]): void {
    useDrawWaveform();
    setDrawTable(values);
  }

  let drawing = $state(false);

  interface ModSlot {
    id: number;
    source: string;
    destination: string;
    amount: number;
  }

  // The sources and targets of the engine, in its order (engine.zig, "Sources"
  // and "Targets" above the matrix). The grid used to list ten sources and
  // eight targets of which the engine knew two and two under those names:
  // "Env 1" was the chaos source, "Pitch 2" the level, "Level" nothing.
  // M1 to M8 are the eight macro knobs (sources 6 to 13 of the engine).
  // In the order of the engine's sources (engine.zig): the modulation wheel is the fifteenth.
  // After the wheel the voices' own (#541): the mod envelope, slide (MPE
  // controller 74, a host's brightness), the key and a random value of each
  // note; velocity and AT are each voice's too. Then the pitch found in the
  // audio input and how sure it is (#535), shown next to the envelope follower.
  const SOURCES = ['LFO 1', 'LFO 2', 'Chaos', 'Env Fol', 'Vel', 'AT', 'M1', 'M2', 'M3', 'M4', 'M5', 'M6', 'M7', 'M8', 'MW', 'Mod Env', 'Slide', 'Note', 'Rnd', 'MSEG 1', 'MSEG 2', 'MSEG 3', 'MSEG 4', 'In Pitch', 'In Conf'] as const;
  // The rows as they are shown: the wheel stands with velocity and aftertouch, the mod envelope next to the LFOs.
  const SOURCE_ROWS = ['LFO 1', 'LFO 2', 'Mod Env', 'MSEG 1', 'MSEG 2', 'MSEG 3', 'MSEG 4', 'Chaos', 'Env Fol', 'In Pitch', 'In Conf', 'Vel', 'AT', 'Slide', 'Note', 'Rnd', 'MW', 'M1', 'M2', 'M3', 'M4', 'M5', 'M6', 'M7', 'M8'] as const;
  // In the order of the engine's targets: the frame position of the wavetable is the sixth.
  const DESTINATIONS = ['Cutoff', 'Reso', 'Pitch', 'Level', 'Pan', 'Frame', 'Flt Morph'] as const;
  // The seventh is the filter's morph (not the layer morph): what it moves per filter type.
  const DEST_TITLES: Record<string, string> = {
    Frame: 'Frame: the position in the wavetable',
    'Flt Morph': "Filter morph: filter 1's LP-BP-HP (SVF), damping (Comb), vowel A..U (Formant)",
  };
  // How far the amount of a route reaches, and what 1 of it is in the
  // engine (engine.zig: the cutoff in octaves, the pitch 200 cents, the
  // resonance 0.5). One slider of -1..1 for all held the cutoff to one
  // octave and the pitch to two semitones (#539).
  const REACH: Record<string, { max: number; show: (amount: number) => string }> = {
    Cutoff: { max: 8, show: (a) => `${a.toFixed(2)} oct` },
    Reso: { max: 2, show: (a) => (a * 0.5).toFixed(2) },
    Pitch: { max: 12, show: (a) => `${(a * 2).toFixed(1)} st` },
    Level: { max: 1, show: (a) => a.toFixed(2) },
    Pan: { max: 1, show: (a) => a.toFixed(2) },
    Frame: { max: 1, show: (a) => a.toFixed(2) },
    'Flt Morph': { max: 1, show: (a) => a.toFixed(2) },
  };
  function reach(destination: string): number {
    return REACH[destination]?.max ?? 1;
  }
  const MAX_SLOTS = 8;
  /** What a new route starts with. */
  const NEW_ROUTE_AMOUNT = 0.5;

  /** Routes whose amount this hand took to 0. For the engine a slot without an amount is an empty one, so that
   * such a route is still wanted is known here alone, until the matrix is made anew. */
  const atZero = new Set<number>();

  /** The slots the engine holds: a slot counts when it has an amount, or when the hand has just taken it to 0. */
  function slotsFromStore(): ModSlot[] {
    const found: ModSlot[] = [];
    for (let id = 0; id < MAX_SLOTS; id += 1) {
      const base = MOD_MATRIX_RAW_BASE + id * MOD_MATRIX_SLOT_STRIDE;
      const amount = paramStore.stored(base + 2, 0);
      if (Math.abs(amount) > 0.001) atZero.delete(id);
      else if (!atZero.has(id)) continue;
      const source = Math.max(0, Math.round(paramStore.stored(base, 0)));
      const destination = Math.max(0, Math.round(paramStore.stored(base + 1, 0)));
      if (source >= SOURCES.length || destination >= DESTINATIONS.length) continue;
      found.push({ id, source: SOURCES[source], destination: DESTINATIONS[destination], amount });
    }
    return found;
  }

  let slots = $state<ModSlot[]>(slotsFromStore());
  // The layer these routes belong to: each has its own, and App.svelte makes the matrix anew for another one.
  const layer = layerStore.active;
  // The route whose amount is open, by its layer and its slot. Without its route it closes, and a new route in that slot does
  // not open it. While another layer is shown it waits for its own.
  let editingSlot = $derived(view.route?.layer === layer ? (slots.find((slot) => slot.id === view.route?.slot) ?? null) : null);
  $effect(() => {
    if (view.route?.layer === layer && !editingSlot) view.route = null;
  });

  // Follow the store: the LFO section and the engine change slots as well.
  $effect(() => {
    const next = slotsFromStore();
    untrack(() => {
      if (JSON.stringify(next) === JSON.stringify(slots)) return;
      slots = next;
    });
  });
  let dragSource = $state<string | null>(null);

  function findSlot(source: string, destination: string): ModSlot | undefined {
    return slots.find((s) => s.source === source && s.destination === destination);
  }

  function nextSlotId(): number | undefined {
    for (let id = 0; id < MAX_SLOTS; id += 1) {
      if (!slots.some((slot) => slot.id === id)) return id;
    }
    return undefined;
  }

  function addSlot(source: string, destination: string, amount: number = NEW_ROUTE_AMOUNT): void {
    const slotId = nextSlotId();
    if (slotId === undefined) return;
    if (findSlot(source, destination)) return;
    const slot: ModSlot = { id: slotId, source, destination, amount };
    slots = [...slots, slot];
    sendSlotParam(slot);
  }

  function removeSlot(source: string, destination: string): void {
    const slot = findSlot(source, destination);
    if (!slot) return;
    atZero.delete(slot.id);
    slots = slots.filter((s) => s !== slot);
    clearSlotParam(slot);
    if (view.route?.layer === layer && view.route.slot === slot.id) view.route = null;
  }

  /** The three parameters of a route (source, destination, amount): its slot's, or of the slot a new route would take. */
  function routeParams(slot: ModSlot | undefined): string | undefined {
    const id = slot?.id ?? nextSlotId();
    if (id === undefined) return undefined;
    const base = MOD_MATRIX_RAW_BASE + id * MOD_MATRIX_SLOT_STRIDE;
    return `${base} ${base + 1} ${base + 2}`;
  }

  function slotBase(slot: ModSlot): number {
    return MOD_MATRIX_RAW_BASE + slot.id * MOD_MATRIX_SLOT_STRIDE;
  }

  function sendSlotParam(slot: ModSlot): void {
    const base = slotBase(slot);
    paramStore.send(base, SOURCES.indexOf(slot.source as (typeof SOURCES)[number]));
    paramStore.send(base + 1, DESTINATIONS.indexOf(slot.destination as (typeof DESTINATIONS)[number]));
    paramStore.send(base + 2, slot.amount);
  }

  function clearSlotParam(slot: ModSlot): void {
    const base = slotBase(slot);
    paramStore.send(base, 0);
    paramStore.send(base + 1, 0);
    paramStore.send(base + 2, 0);
  }

  function onCellClick(source: string, destination: string): void {
    const existing = findSlot(source, destination);
    if (existing) {
      view.route = { layer, slot: existing.id };
    } else {
      addSlot(source, destination);
    }
  }

  // The matrix from the keyboard (#539 A21): one cell takes the focus, the
  // arrows move it, Enter or Space makes the route, + and - change its
  // amount by 0.05, Delete takes it out. The cells could not be reached.
  let focusRow = $state(0);
  let focusCol = $state(0);
  let gridEl: HTMLTableElement | undefined = $state();
  const AMOUNT_KEY_STEP = 0.05;

  function onCellKey(e: KeyboardEvent, row: number, col: number, source: string, destination: string): void {
    let toRow = row;
    let toCol = col;
    switch (e.key) {
      case 'ArrowUp': toRow = Math.max(0, row - 1); break;
      case 'ArrowDown': toRow = Math.min(SOURCE_ROWS.length - 1, row + 1); break;
      case 'ArrowLeft': toCol = Math.max(0, col - 1); break;
      case 'ArrowRight': toCol = Math.min(DESTINATIONS.length - 1, col + 1); break;
      case 'Enter':
      case ' ':
        e.preventDefault();
        onCellClick(source, destination);
        return;
      case 'Delete':
      case 'Backspace':
        e.preventDefault();
        removeSlot(source, destination);
        return;
      case '+':
      case '-': {
        const slot = findSlot(source, destination);
        if (!slot) return;
        e.preventDefault();
        const by = e.key === '+' ? AMOUNT_KEY_STEP : -AMOUNT_KEY_STEP;
        const limit = reach(slot.destination);
        onAmountChange(slot, Math.max(-limit, Math.min(limit, Math.round((slot.amount + by) * 100) / 100)));
        return;
      }
      default:
        return;
    }
    e.preventDefault();
    focusRow = toRow;
    focusCol = toCol;
    gridEl?.querySelector<HTMLElement>(`[data-cell="${toRow}-${toCol}"]`)?.focus();
  }


  // On its way from one sign to the other an amount passes 0. The route and its slider went there, and the drag with them.
  function onAmountChange(slot: ModSlot, value: number): void {
    if (Math.abs(value) <= 0.001) atZero.add(slot.id);
    slot.amount = value;
    slots = [...slots]; // trigger reactivity
    sendSlotParam(slot);
  }

  // Drag from a source onto a destination: the route is made where the
  // pointer is let go. The source captured the pointer, so no cell ever
  // heard it (#539); and a cell took it on entering, not on release.
  function onSourceDragStart(source: string, e: PointerEvent): void {
    dragSource = source;
    e.preventDefault();
    window.addEventListener('pointerup', onDragRelease, { once: true });
  }

  function onDragRelease(e: PointerEvent): void {
    const source = dragSource;
    dragSource = null;
    if (!source) return;
    const cell = document.elementFromPoint(e.clientX, e.clientY)?.closest<HTMLElement>('[data-dest]');
    const destination = cell?.dataset.dest;
    if (destination) addSlot(source, destination);
  }

  function dotSize(amount: number, destination: string): number {
    return Math.max(4, (Math.abs(amount) / reach(destination)) * 14);
  }
</script>

<div class="mod-matrix" role="grid" aria-label="Modulation Matrix">
  <div class="matrix-header">
    <span class="nav-label active">MOD MATRIX</span>
    {#if onswitch}
      <span class="nav-sep"> / </span>
      <button class="nav-label" aria-label="Show Genetic Breeder" data-testid="btn-mod-breed" onclick={onswitch}>BREED</button>
    {/if}
  </div>

  {#if drawMode}
    <!-- LFO Draw Canvas — replaces matrix grid when DRAW tab active -->
    <div class="draw-body">
      <div class="draw-toolbar">
        <button class="nav-label" aria-label="Draw Clear" data-testid="btn-mod-draw-clear" data-param-id={DRAW_PARAMS} data-moves={P.lfo_waveform} data-value={DRAW_SHAPES.clear.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.clear)}>Clear</button>
        <button class="nav-label" aria-label="Draw Sine" data-testid="btn-mod-draw-sine" data-param-id={DRAW_PARAMS} data-moves={P.lfo_waveform} data-value={DRAW_SHAPES.sine.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.sine)}>Sine</button>
        <button class="nav-label" aria-label="Draw Saw" data-testid="btn-mod-draw-saw" data-param-id={DRAW_PARAMS} data-moves={P.lfo_waveform} data-value={DRAW_SHAPES.saw.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.saw)}>Saw</button>
      </div>
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <div class="draw-canvas-body" aria-label="Draw Canvas Large" data-testid="canvas-mod-draw" data-param-id={DRAW_PARAMS} data-moves={P.lfo_waveform} data-shown={largeDrawPoints.join(' ')}
        onpointerdown={(e) => {
          drawing = true;
          useDrawWaveform();
          const p = pointAt(e, e.currentTarget);
          drawStroke(null, p.index, p.value);
          lastDrawIndex = p.index;
          e.currentTarget.setPointerCapture(e.pointerId);
        }}
        onpointermove={(e) => {
          if (!drawing) return;
          const p = pointAt(e, e.currentTarget);
          drawStroke(lastDrawIndex, p.index, p.value);
          lastDrawIndex = p.index;
        }}
        onpointerup={() => { drawing = false; lastDrawIndex = null; }}
      >
        <svg viewBox="0 0 640 200" preserveAspectRatio="none" style="width:100%;height:100%;display:block">
          <line x1="0" y1="100" x2="640" y2="100" stroke="var(--border-subtle)" stroke-width="0.5"/>
          <path d={largeDrawPoints.map((pt, i) => `${i === 0 ? 'M' : 'L'} ${i * 10},${100 - pt * 90}`).join(' ')} fill="none" stroke="var(--color-mod)" stroke-width="2"/>
          {#each largeDrawPoints as pt, i}
            <circle cx={i * 10} cy={100 - pt * 90} r="3" fill="var(--color-mod)" opacity="0.4"/>
          {/each}
        </svg>
      </div>
    </div>
  {:else}
  <div class="matrix-scroll">
    <table class="matrix-grid" role="grid" aria-label="Modulation routes: sources down, destinations across" bind:this={gridEl}>
      <thead>
        <tr>
          <th class="corner"></th>
          {#each DESTINATIONS as dest}
            <th class="dest-header" title={DEST_TITLES[dest] ?? dest}>{dest}</th>
          {/each}
        </tr>
      </thead>
      <tbody>
        {#each SOURCE_ROWS as source, ri}
          <tr>
            <!-- svelte-ignore a11y_no_static_element_interactions -->
            <td
              class="source-label"
              data-testid="src-mod-{source.toLowerCase().replace(/ /g, '-')}"
              class:dragging={dragSource === source}
              onpointerdown={(e) => onSourceDragStart(source, e)}
              title="Drag to assign"
            >{source}</td>
            {#each DESTINATIONS as dest, ci}
              {@const slot = findSlot(source, dest)}
              <!-- svelte-ignore a11y_no_static_element_interactions -->
              <td
                class="matrix-cell"
                class:active={!!slot}
                class:editing={editingSlot === slot && slot !== undefined}
                class:drag-target={dragSource === source}
                aria-label="{source} → {dest}{slot ? `: ${slot.amount.toFixed(2)}` : ''}"
                role="gridcell"
                data-testid="cell-mod-{source.toLowerCase().replace(/ /g, '-')}-{dest.toLowerCase().replace(/ /g, '-')}"
                data-param-id={routeParams(slot)} data-value="{SOURCES.indexOf(source)} {ci} {slot?.amount ?? NEW_ROUTE_AMOUNT}" data-shown={slot ? `${SOURCES.indexOf(source)} ${ci} ${slot.amount}` : undefined}
                data-dest={dest}
                data-cell="{ri}-{ci}"
                tabindex={ri === focusRow && ci === focusCol ? 0 : -1}
                onfocus={() => { focusRow = ri; focusCol = ci; }}
                onkeydown={(e) => onCellKey(e, ri, ci, source, dest)}
                onclick={() => onCellClick(source, dest)}
              >
                {#if slot}
                  <div
                    class="mod-dot"
                    class:negative={slot.amount < 0}
                    style:width="{dotSize(slot.amount, slot.destination)}px"
                    style:height="{dotSize(slot.amount, slot.destination)}px"
                  ></div>
                {/if}
              </td>
            {/each}
          </tr>
        {/each}
      </tbody>
    </table>
  </div>
  {/if}

  <!-- Edit bar for selected slot -->
  {#if editingSlot}
    <div class="edit-bar">
      <span class="edit-label">{editingSlot.source} → {editingSlot.destination}</span>
      <input
        type="range"
        class="amount-slider"
        min={-reach(editingSlot.destination)}
        max={reach(editingSlot.destination)}
        step="0.01"
        value={editingSlot.amount}
        aria-label="Modulation amount"
        data-testid="input-mod-amount"
        data-param-id={slotBase(editingSlot) + 2}
        oninput={(e) => {
          if (editingSlot) onAmountChange(editingSlot, parseFloat((e.currentTarget as HTMLInputElement).value));
        }}
      />
      <span class="edit-value">{REACH[editingSlot.destination]?.show(editingSlot.amount) ?? editingSlot.amount.toFixed(2)}</span>
      <button
        class="delete-btn"
        aria-label="Delete modulation slot"
        data-testid="btn-mod-delete"
        data-param-id={slotBase(editingSlot) + 2} data-value={0} data-moves="{slotBase(editingSlot)} {slotBase(editingSlot) + 1}"
        onclick={() => {
          if (editingSlot) {
            removeSlot(editingSlot.source, editingSlot.destination);
          }
        }}
      >×</button>
    </div>
  {/if}
</div>

<style>
/* ══ MODMATRIX ═════════════════════════════════════════════
 * WAS: Modulations-Matrix Grid ODER LFO Draw Canvas
 * STIL: .mod-matrix, .matrix-header, .matrix-scroll, .matrix-grid, .draw-body
 * FIXIERT: Box-Größe FIXIERT (vom parent mod-panel). Header 'MOD MATRIX / BREED' ändert sich NIE. Nur der Body-Content wechselt (Grid oder Draw Canvas). Buttons im Draw-Modus nutzen nav-label Klasse.
 * BODY: Matrix-Cell-Werte, Draw-Wellenform
 * ══════════════════════════════════════════════════════════ */
  /* ══════════════════════════════════════════════════════════════════
   * MOD MATRIX CONTAINER — DO NOT CHANGE SIZE OR STYLE!
   * This box has FIXED dimensions controlled by the parent mod-panel.
   * The HEADER always shows "MOD MATRIX / BREED" — never changes.
   * Only the BODY content switches (matrix grid OR draw canvas).
   * New buttons inside must use the existing "nav-label" CSS class.
   * DO NOT: change width, add borders, add box-shadow overrides,
   *         create new CSS classes for buttons, change header text.
   * ══════════════════════════════════════════════════════════════════ */
  .mod-matrix {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    display: flex;
    flex-direction: column;
    height: 100%;
    overflow: hidden;
  }

  .matrix-header {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 0.25rem 0.5rem;
    height: 1.25rem;
    flex-shrink: 0;
  }

  .nav-label {
    background: none;
    border: none;
    padding: 0;
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--text-dim);
    cursor: pointer;
    transition: color 0.12s ease;
  }

  .nav-label.active {
    color: var(--color-mod);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
    cursor: default;
  }

  .nav-label:not(.active):hover {
    color: var(--color-mod);
  }

  .nav-label:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .nav-sep {
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
  }

  .matrix-scroll {
    flex: 1;
    overflow: auto;
    scrollbar-width: thin;
    scrollbar-color: var(--border-subtle) transparent;
  }

  .matrix-grid {
    border-collapse: collapse;
    width: 100%;
    table-layout: fixed;
  }

  .corner {
    width: 56px;
    min-width: 56px;
  }

  /* The headings stay while the nineteen sources scroll under them. */
  .matrix-grid thead th {
    position: sticky;
    top: 0;
    z-index: 1;
    /* The panel's own colour, plain: its gradient would start anew in every heading. */
    background: var(--bg-surface);
  }

  .dest-header {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    color: var(--text-dim);
    text-transform: uppercase;
    padding: 3px 2px;
    text-align: center;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    border-bottom: 1px solid rgba(255, 255, 255, 0.04);
  }

  .source-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    color: var(--text-dim);
    text-transform: uppercase;
    padding: 3px 4px;
    white-space: nowrap;
    cursor: grab;
    border-right: 1px solid rgba(255, 255, 255, 0.04);
    user-select: none;
    touch-action: none;
  }

  .source-label:hover {
    color: var(--color-mod);
  }

  .source-label.dragging {
    color: var(--color-mod);
    text-shadow: 0 0 8px color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  /* Inside the cell: the default ring lies outside and is cut by the table. */
  .matrix-cell:focus-visible {
    outline: 2px solid var(--color-mod);
    outline-offset: -2px;
  }

  .matrix-cell {
    width: 22px;
    height: 18px;
    border: 1px solid rgba(255, 255, 255, 0.02);
    cursor: pointer;
    position: relative;
    text-align: center;
    vertical-align: middle;
    transition: background 0.1s ease;
  }

  .matrix-cell:hover {
    background: rgba(255, 255, 255, 0.03);
    border-color: rgba(255, 255, 255, 0.06);
  }

  .matrix-cell.active {
    background: color-mix(in srgb, var(--color-mod) 8%, transparent);
  }

  .matrix-cell.editing {
    border-color: var(--color-mod);
    box-shadow: inset 0 0 4px color-mix(in srgb, var(--color-mod) 20%, transparent);
  }

  .matrix-cell.drag-target {
    background: color-mix(in srgb, var(--color-mod) 5%, transparent);
  }

  .mod-dot {
    position: absolute;
    top: 50%;
    left: 50%;
    transform: translate(-50%, -50%);
    border-radius: 50%;
    background: var(--color-mod);
    box-shadow: 0 0 4px color-mix(in srgb, var(--color-mod) 40%, transparent);
    pointer-events: none;
  }

  .mod-dot.negative {
    background: color-mix(in srgb, var(--color-mod) 60%, #ff4444);
  }

  /* Edit bar */
  .edit-bar {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 3px 6px;
    background: var(--bg-recessed);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .edit-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--color-mod);
    white-space: nowrap;
    min-width: 80px;
  }

  .amount-slider {
    flex: 1;
    height: 4px;
    appearance: none;
    background: var(--bg-surface);
    border-radius: 2px;
    cursor: pointer;
  }

  .amount-slider::-webkit-slider-thumb {
    appearance: none;
    width: 10px;
    height: 10px;
    border-radius: 50%;
    background: var(--color-mod);
    cursor: pointer;
  }

  .amount-slider::-moz-range-thumb {
    width: 10px;
    height: 10px;
    border-radius: 50%;
    background: var(--color-mod);
    border: none;
    cursor: pointer;
  }

  .edit-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-secondary);
    min-width: 30px;
    text-align: right;
  }

  .delete-btn {
    background: none;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-size: 0.625rem;
    width: 16px;
    height: 16px;
    display: flex;
    align-items: center;
    justify-content: center;
    cursor: pointer;
    padding: 0;
    line-height: 1;
  }

  .delete-btn:hover {
    color: #ff4444;
    border-color: #ff4444;
  }

  .delete-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  /* ── Draw Canvas (replaces matrix grid) ── */
  .draw-body {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-height: 0;
    padding: 0 0.375rem 0.375rem;
  }
  .draw-toolbar {
    display: flex;
    gap: 4px;
    flex-shrink: 0;
  }
  .draw-canvas-body {
    flex: 1;
    min-height: 0;
    background: var(--viz-bg);
    border-radius: 4px;
    cursor: crosshair;
  }
</style>
