<script lang="ts">
  import { paramStore } from '$lib/stores/params.svelte';
  import { takesValue } from '$lib/utils/takesValue';
  import { P, SPEC } from '$lib/params/engine';

  // The nine routes from fm_matrix_00 on, row by row (WP-184).
  const FM_MOD_BASE = P.fm_matrix_00;
  const operators = ['A', 'B', 'C'] as const;

  // The modulation index of each route, as far as the engine takes it (its
  // spec). The UI held it to 0..1 and showed it as percent; and it started
  // at zero whatever the engine played (#539).
  const MAX_INDEX = SPEC[P.fm_matrix_00].max;
  const ROUTES = [0, 1, 2];
  let dragValue = $state<number | null>(null);
  let matrix = $derived(ROUTES.map((from) => ROUTES.map((to) => {
    if (dragging && dragging.from === from && dragging.to === to && dragValue !== null) return dragValue;
    return Math.max(0, Math.min(MAX_INDEX, paramStore.stored(FM_MOD_BASE + from * 3 + to, 0)));
  })));
  /** How much of the range a route uses, 0 to 1 (for the cables). */
  function share(value: number): number {
    return value / MAX_INDEX;
  }

  let dragging = $state<{ from: number; to: number } | null>(null);
  let dragStartY = $state(0);
  let dragStartVal = $state(0);

  // The stage is wide and flat, as its place beside the oscillators is (the
  // 400x300 drawing stood 17 px high there, #539): the operators in a row,
  // the ways forward as arcs above, the ways back below, an operator's own
  // feedback as a point in its box.
  const STAGE_W = 420;
  const STAGE_H = 84;
  const OP_W = 64;
  const OP_H = 24;
  const OP_Y = STAGE_H / 2;
  const OP_X = [70, 210, 350];
  /** How far an arc between neighbours and one across the row bows out. */
  const BOW_NEAR = 22;
  const BOW_FAR = 46;

  function getCablePoints(from: number, to: number): { x1: number; y1: number; x2: number; y2: number; cx: number; cy: number } {
    const x1 = OP_X[from];
    const x2 = OP_X[to];
    const bow = Math.abs(to - from) === 2 ? BOW_FAR : BOW_NEAR;
    // Forward above the row, back below it.
    const side = to > from ? -1 : 1;
    const edge = OP_Y + side * (OP_H / 2);
    return { x1, y1: edge, x2, y2: edge, cx: (x1 + x2) / 2, cy: edge + side * bow };
  }

  function getCablePath(from: number, to: number): string {
    const p = getCablePoints(from, to);
    return `M ${p.x1} ${p.y1} Q ${p.cx} ${p.cy}, ${p.x2} ${p.y2}`;
  }

  /** Where a route is held: the middle of its arc, or in the operator's box for its own feedback. */
  function getCableMidpoint(from: number, to: number): { x: number; y: number } {
    if (from === to) return { x: OP_X[from] + OP_W / 2 - 12, y: OP_Y };
    const p = getCablePoints(from, to);
    return { x: (p.x1 + 2 * p.cx + p.x2) / 4, y: (p.y1 + 2 * p.cy + p.y2) / 4 };
  }

  function onNodePointerDown(from: number, to: number, e: PointerEvent): void {
    dragStartVal = matrix[from][to];
    dragValue = dragStartVal;
    dragging = { from, to };
    dragStartY = e.clientY;
    (e.target as SVGElement).setPointerCapture(e.pointerId);
  }

  function onNodePointerMove(e: PointerEvent): void {
    if (!dragging) return;
    // 150 px for the whole range; with Shift ten times finer.
    const delta = ((dragStartY - e.clientY) / 150) * MAX_INDEX * (e.shiftKey ? 0.1 : 1);
    dragValue = Math.round(Math.max(0, Math.min(MAX_INDEX, dragStartVal + delta)) * 100) / 100;
  }

  function onNodePointerUp(): void {
    if (!dragging) return;
    if (dragValue !== null) paramStore.send(FM_MOD_BASE + dragging.from * 3 + dragging.to, dragValue);
    dragging = null;
    dragValue = null;
  }

  function set(from: number, to: number, value: number): boolean {
    if (!Number.isFinite(value)) return false;
    paramStore.send(FM_MOD_BASE + from * 3 + to, Math.round(Math.max(0, Math.min(MAX_INDEX, value)) * 100) / 100);
    return true;
  }

  function onNodeKeyDown(from: number, to: number, e: KeyboardEvent): void {
    const step = e.shiftKey ? 0.01 : 0.1;
    const now = matrix[from][to];
    let next = now;
    if (e.key === 'ArrowUp') next = Math.min(MAX_INDEX, now + step);
    else if (e.key === 'ArrowDown') next = Math.max(0, now - step);
    else if (e.key === 'Home') next = 0;
    else return;
    e.preventDefault();
    set(from, to, next);
  }
</script>

<section class="fm-matrix" role="group" aria-label="FM Routing Matrix">
  <h3 class="section-title" data-section="osc">FM MATRIX</h3>
  <!-- Only operator C sounds (dsp/engines/fm_engine.zig, the carrier): A and B
       are heard through what they modulate, A into B only with B into C. -->
  <span
    class="fm-out"
    data-testid="note-fm-carrier"
    data-test-text
    title="Only operator C sounds. A and B are heard through what they modulate: A into B needs B into C (or A into C)."
  >OUT = C</span>

  <div class="fm-stage" style:aspect-ratio="{STAGE_W} / {STAGE_H}">
    <svg viewBox="0 0 {STAGE_W} {STAGE_H}" class="fm-svg" data-testid="canvas-fm-matrix" aria-hidden="true">
      <!-- Cables -->
      {#each ROUTES as from}
        {#each ROUTES as to}
          {@const val = matrix[from][to]}
          {#if from !== to}
            <path
              d={getCablePath(from, to)}
              fill="none"
              stroke="var(--color-osc)"
              stroke-width={1 + share(val) * 3}
              stroke-opacity={0.14 + share(val) * 0.7}
              stroke-linecap="round"
            />
          {/if}
        {/each}
      {/each}

      <!-- Operator blocks -->
      {#each OP_X as x, i}
        <rect
          x={x - OP_W / 2}
          y={OP_Y - OP_H / 2}
          width={OP_W}
          height={OP_H}
          rx="5"
          fill="var(--bg-recessed)"
          stroke="var(--color-osc)"
          stroke-width="1"
          stroke-opacity="0.5"
        />
        <text
          x={x - OP_W / 2 + 9}
          y={OP_Y + 4.5}
          fill="var(--color-osc)"
          font-family="'JetBrains Mono', monospace"
          font-size="13"
          font-weight="700"
        >{operators[i]}</text>
      {/each}

      <!-- Points the routes are held at -->
      {#each ROUTES as from}
        {#each ROUTES as to}
          {@const mid = getCableMidpoint(from, to)}
          {@const val = matrix[from][to]}
          <circle
            cx={mid.x}
            cy={mid.y}
            r={5 + share(val) * 3}
            fill={val > 0.01 ? 'var(--color-osc)' : 'var(--bg-surface)'}
            fill-opacity={0.25 + share(val) * 0.6}
            stroke="var(--color-osc)"
            stroke-width="1.5"
            stroke-opacity={0.4 + share(val) * 0.6}
            class="crossing-point"
          />
        {/each}
      {/each}
    </svg>

    <!-- The points as controls: over the drawing, in its own frame, so that
         each lies on its point (they were placed in percent of the whole
         card while the drawing was fitted into it). -->
    <div class="crossing-overlay">
      {#each ROUTES as from}
        {#each ROUTES as to}
          {@const mid = getCableMidpoint(from, to)}
          <div
            class="crossing-handle"
            class:set={matrix[from][to] > 0.01}
            class:below={to < from}
            data-testid="handle-fm-{operators[from].toLowerCase()}-{operators[to].toLowerCase()}"
            data-param-id={FM_MOD_BASE + from * 3 + to}
            role="slider"
            tabindex="0"
            aria-label="Op {operators[from]} → Op {operators[to]} Modulation"
            aria-valuenow={matrix[from][to]}
            aria-valuemin="0"
            aria-valuemax={MAX_INDEX}
            data-step={0.01}
            title="Op {operators[from]} → Op {operators[to]}: drag up or down, the arrow keys (Shift finer), double-click or Home for none"
            use:takesValue={(value) => set(from, to, value)}
            ondblclick={() => set(from, to, 0)}
            style:left="{(mid.x / STAGE_W) * 100}%"
            style:top="{(mid.y / STAGE_H) * 100}%"
            onpointerdown={(e) => onNodePointerDown(from, to, e)}
            onpointermove={onNodePointerMove}
            onpointerup={onNodePointerUp}
            onkeydown={(e) => onNodeKeyDown(from, to, e)}
          >
            <span class="crossing-value">{matrix[from][to].toFixed(1)}</span>
          </div>
        {/each}
      {/each}
    </div>
  </div>
</section>

<style>
/* ══ FMMATRIX ══════════════════════════════════════════════
 * WAS: FM Synthese Matrix (Operator-Routing)
 * STIL: .fm-matrix, .fm-grid
 * FIXIERT: Grid-Layout
 * BODY: Operator-Verbindungen
 * ══════════════════════════════════════════════════════════ */
  .fm-matrix {
    flex: 3;
    display: flex;
    flex-direction: column;
    align-items: center;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.375rem;
    gap: 0.25rem;
    box-shadow: var(--panel-shadow);
    position: relative;
    overflow: hidden;
    container-type: size;
  }

  .section-title {
    position: absolute;
    top: 0.375rem;
    left: 0.5rem;
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-osc);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  /* The drawing and its controls share one frame of the drawing's shape,
     as large as the card allows. */
  .fm-stage {
    position: relative;
    /* As wide as the card, or as wide as its height allows at this shape. The words stand in the upper corners, where
       the drawing has nothing: in a row above it they pushed its lowest points out of the card. */
    width: min(100cqw, 100cqh * 5);
    margin: auto auto 0;
  }

  .fm-svg {
    display: block;
    width: 100%;
    height: 100%;
  }

  .crossing-point {
    cursor: ns-resize;
    transition: r 0.1s ease, fill-opacity 0.1s ease;
  }

  .crossing-overlay {
    position: absolute;
    inset: 0;
    pointer-events: none;
  }

  .crossing-handle {
    position: absolute;
    width: 20px;
    height: 20px;
    transform: translate(-50%, -50%);
    pointer-events: all;
    cursor: ns-resize;
    border-radius: 50%;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .crossing-handle:focus-visible {
    outline: 2px solid var(--color-osc);
    outline-offset: 2px;
    box-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  /* The index beside its point: shown for a route in use, and for any
     under the pointer or the focus. */
  .crossing-value {
    position: absolute;
    left: 100%;
    margin-left: 3px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--color-osc);
    opacity: 0;
    transition: opacity 0.15s;
    pointer-events: none;
    white-space: nowrap;
  }

  .crossing-handle.set .crossing-value,
  .crossing-handle:hover .crossing-value,
  .crossing-handle:focus-visible .crossing-value {
    opacity: 1;
  }

  .fm-out {
    position: absolute;
    top: 0.375rem;
    right: 0.5rem;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-dim);
  }
</style>
