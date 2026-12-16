<script lang="ts">
  // The four MSEGs of the layer shown (#540, #29): the shapes the engine plays
  // (mseg.zig), their seven parameters each (316 to 343) and where each one
  // stands (mod_positions). Matrix sources MSEG 1 to 4.
  import { paramStore } from '$lib/stores/params.svelte';
  import { layerStore, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { P } from '$lib/params/engine';
  import { pointIn } from '$lib/utils/drawing';
  import {
    modShapesStore,
    valueAt,
    unitCurve,
    MSEG_COUNT,
    MSEG_MAX_POINTS,
    SEGMENT_KINDS,
    RELEASE_MODES,
    type MsegShape,
    type MsegPoint,
  } from '$lib/stores/mod-shapes.svelte';
  import ScrubField from './ScrubField.svelte';
  import { view } from '$lib/stores/view.svelte';

  /** The parameters of an MSEG, in their order from mseg1_trigger (param.zig). */
  const PARAMS_PER_MSEG = P.mseg2_trigger - P.mseg1_trigger;
  const TRIGGERS = ['Voice', 'Layer', 'Free'] as const;
  const TRIGGER_TITLES = [
    'Started by each voice’s note',
    'One for the layer, from the first key held',
    'Free running (an LFO), at the song’s position while the host plays',
  ];
  /** mseg.BEATS, by name. */
  const BEATS = ['1/32', '1/16T', '1/16', '1/8T', '1/16D', '1/8', '1/4T', '1/8D', '1/4', '1/2T', '1/4D', '1/2', '1/1T', '1/2D', '1 bar', '1/1D', '2 bars', '4 bars', '8 bars', '16 bars', '32 bars'];
  const KIND_LABELS = ['CRV', 'S', 'HOLD'];
  const KIND_NAMES = ['curve', 's', 'hold'];
  const RELEASE_LABELS = ['Adaptive', 'Finish', 'Jump'];
  const RELEASE_TITLES = [
    'Letting go leaves the loop at once, from the value it has (no step)',
    'Letting go finishes the pass of the loop first',
    'Letting go jumps to the loop’s end point',
  ];


  let layer = $derived(layerStore.active);
  let shape = $derived(modShapesStore.shape(layer, view.mseg));
  let points = $derived(shape.points);
  let phase = $derived(modShapesStore.phase(layer, view.mseg));

  const paramBase = (k: number) => P.mseg1_trigger + k * PARAMS_PER_MSEG + layer * LAYER_STRIDE;
  let base = $derived(paramBase(view.mseg));
  let trigger = $derived(Math.round(paramStore.stored(base, 0)));
  let sync = $derived(paramStore.stored(base + 1, 0) >= 0.5);
  let time = $derived(paramStore.stored(base + 2, 1));
  let beats = $derived(Math.round(paramStore.stored(base + 3, 14)));
  let smooth = $derived(paramStore.stored(base + 4, 0));
  let bipolar = $derived(paramStore.stored(base + 5, 0) >= 0.5);
  let startPhase = $derived(paramStore.stored(base + 6, 0));

  // A selection past the points of another MSEG or of an answer of the engine.
  $effect(() => {
    if (view.msegPoint > points.length - 1) view.msegPoint = points.length - 1;
  });

  // ── Geometry: the drawing fills its box, 1 unit = 1 pixel ──────────
  let boxW = $state(300);
  let boxH = $state(110);
  const PAD = 7;
  const NODE_R = 5;
  const X = (x: number) => PAD + x * (boxW - 2 * PAD);
  const Y = (y: number) => PAD + (1 - y) * (boxH - 2 * PAD);
  const toX = (px: number) => Math.min(1, Math.max(0, (px - PAD) / (boxW - 2 * PAD)));
  const toY = (py: number) => Math.min(1, Math.max(0, 1 - (py - PAD) / (boxH - 2 * PAD)));

  /** The curve as the engine plays it (valueAt), a line every 2 pixels. */
  let path = $derived.by(() => {
    const n = Math.max(2, Math.round((boxW - 2 * PAD) / 2));
    let d = '';
    // Hold segments step at their end: sampled at the points too.
    const xs = new Set<number>();
    for (let i = 0; i <= n; i++) xs.add(i / n);
    for (const p of points) {
      xs.add(p.x);
      xs.add(Math.max(0, p.x - 1e-6));
    }
    const sorted = [...xs].sort((a, b) => a - b);
    sorted.forEach((x, i) => {
      d += `${i ? 'L' : 'M'}${X(x).toFixed(1)},${Y(valueAt(shape, x)).toFixed(1)} `;
    });
    return d;
  });
  let fill = $derived(`${path} L${X(1)},${Y(0)} L${X(0)},${Y(0)} Z`);

  /** Where the bend of the segment ending at point i is grabbed: its middle. */
  function bendHandle(i: number): { x: number; y: number } {
    const a = points[i - 1];
    const b = points[i];
    const y = a.y + (b.y - a.y) * unitCurve(b.kind, b.curve, 0.5);
    return { x: X((a.x + b.x) / 2), y: Y(y) };
  }

  let loopRange = $derived(
    shape.loop ? { from: X(points[shape.loop[0]]?.x ?? 0), to: X(points[shape.loop[1]]?.x ?? 0) } : null,
  );
  let sustain = $derived(shape.loop !== null && shape.loop[0] === shape.loop[1]);

  // ── Editing ──────────────────────────────────────────────────────
  let svgEl: SVGSVGElement | undefined = $state();
  type Drag =
    | { what: 'point'; i: number }
    | { what: 'bend'; i: number; y0: number; curve0: number; sign: number }
    | { what: 'loop'; end: 0 | 1 };
  let drag: Drag | null = null;

  function key(): string {
    return modShapesStore.shapeKey(layer, view.mseg);
  }

  function copy(): MsegShape {
    return { points: points.map((p) => ({ ...p })), loop: shape.loop ? [shape.loop[0], shape.loop[1]] : null, release: shape.release };
  }

  function commit(next: MsegShape, now = true): void {
    modShapesStore.setShape(layer, view.mseg, next, now);
  }

  function grab(e: PointerEvent, d: Drag): void {
    drag = d;
    modShapesStore.beginEdit(key());
    try {
      (e.currentTarget as Element).setPointerCapture(e.pointerId);
    } catch {
      // A synthetic event has no pointer to capture.
    }
    e.preventDefault();
    e.stopPropagation();
  }

  function onPointDown(i: number, e: PointerEvent): void {
    view.msegPoint = i;
    grab(e, { what: 'point', i });
  }

  function onBendDown(i: number, e: PointerEvent): void {
    view.msegPoint = i;
    // Up bends the middle up, whichever way the segment goes.
    const sign = points[i].y >= points[i - 1].y ? 1 : -1;
    grab(e, { what: 'bend', i, y0: e.clientY, curve0: points[i].curve, sign });
  }

  function movePoint(s: MsegShape, i: number, x: number, y: number): void {
    const p = s.points[i];
    p.y = y;
    if (i === 0) p.x = 0;
    else if (i === s.points.length - 1) p.x = 1;
    else p.x = Math.min(s.points[i + 1].x, Math.max(s.points[i - 1].x, x));
  }

  function onPointerMove(e: PointerEvent): void {
    if (!drag) return;
    const s = copy();
    if (drag.what === 'point') {
      const pt = pointIn(svgEl, e);
      movePoint(s, drag.i, toX(pt.x), toY(pt.y));
    } else if (drag.what === 'bend') {
      const fine = e.shiftKey ? 0.25 : 1;
      s.points[drag.i].curve = Math.min(1, Math.max(-1, drag.curve0 - ((e.clientY - drag.y0) / 80) * drag.sign * fine));
    } else if (s.loop) {
      const pt = pointIn(svgEl, e);
      const nearest = nearestPoint(toX(pt.x));
      if (drag.end === 0) s.loop = [Math.min(nearest, s.loop[1]), s.loop[1]];
      else s.loop = [s.loop[0], Math.max(nearest, s.loop[0], 1)];
    }
    commit(s, false);
  }

  function onPointerUp(): void {
    if (!drag) return;
    drag = null;
    modShapesStore.endEdit(key());
  }

  function nearestPoint(x: number): number {
    let best = 0;
    points.forEach((p, i) => {
      if (Math.abs(p.x - x) < Math.abs(points[best].x - x)) best = i;
    });
    return best;
  }

  /** A double click on a point removes it; elsewhere it adds one there. */
  function onDblClick(e: MouseEvent): void {
    const pt = pointIn(svgEl, e);
    const hit = points.findIndex((p) => Math.hypot(X(p.x) - pt.x, Y(p.y) - pt.y) < NODE_R * 2);
    if (hit >= 0) {
      view.msegPoint = hit;
      removePoint();
      return;
    }
    insertAt(toX(pt.x), toY(pt.y));
  }

  function insertAt(x: number, y: number): void {
    if (points.length >= MSEG_MAX_POINTS) return;
    const at = points.findIndex((p) => p.x > x);
    if (at <= 0) return;
    const s = copy();
    const kind = s.points[at].kind;
    s.points.splice(at, 0, { x, y, curve: 0, jitter: 0, kind });
    if (s.loop) s.loop = s.loop.map((k) => (k >= at ? k + 1 : k)) as [number, number];
    view.msegPoint = at;
    commit(s);
  }

  /** A point in the middle of the segment that ends at the selected one. */
  function addPoint(): void {
    const i = Math.max(1, view.msegPoint);
    const a = points[i - 1];
    const b = points[i];
    const x = (a.x + b.x) / 2;
    insertAt(x, valueAt(shape, x));
  }

  /** The selected point; the first and the last stay (they hold the ends). */
  function removePoint(): void {
    const i = view.msegPoint;
    if (i <= 0 || i >= points.length - 1 || points.length <= 2) return;
    const s = copy();
    s.points.splice(i, 1);
    // A loop that ends at the point goes with it; one past it moves along.
    if (s.loop) {
      const moved = s.loop.map((k) => (k > i ? k - 1 : k)) as [number, number];
      s.loop = s.loop.includes(i) || moved[1] < 1 ? null : moved;
    }
    view.msegPoint = Math.min(i, s.points.length - 2);
    commit(s);
  }

  function setPointField(field: 'kind' | 'curve' | 'jitter', value: number, now = true): void {
    const i = view.msegPoint;
    if (i < 1 && field !== 'jitter') return;
    const s = copy();
    s.points[i][field] = value;
    // A drag of the field: the engine's answers wait for its end (oncommit).
    if (!now) modShapesStore.beginEdit(key());
    commit(s, now);
  }

  /** A loop over the middle of the shape (the first and the last segment
   *  outside it: attack and release); off again. */
  function toggleLoop(): void {
    const s = copy();
    const n = s.points.length;
    if (s.loop && !sustain) s.loop = null;
    else s.loop = n >= 4 ? [1, n - 2] : [0, 1];
    commit(s);
  }

  /** The shape stops at the selected point while the key is held. */
  function toggleSustain(): void {
    const s = copy();
    s.loop = sustain && s.loop?.[0] === view.msegPoint ? null : [Math.max(1, view.msegPoint), Math.max(1, view.msegPoint)];
    commit(s);
  }

  function setRelease(mode: number): void {
    const s = copy();
    s.release = mode;
    commit(s);
  }

  /** The arrows move the selected point (Shift finer), Delete removes it. */
  function onPointKey(i: number, e: KeyboardEvent): void {
    const step = e.shiftKey ? 0.002 : 0.02;
    const p = points[i];
    let x = p.x;
    let y = p.y;
    if (e.key === 'ArrowLeft') x -= step;
    else if (e.key === 'ArrowRight') x += step;
    else if (e.key === 'ArrowUp') y += step;
    else if (e.key === 'ArrowDown') y -= step;
    else if (e.key === 'Delete' || e.key === 'Backspace') {
      view.msegPoint = i;
      removePoint();
      e.preventDefault();
      return;
    } else return;
    e.preventDefault();
    view.msegPoint = i;
    const s = copy();
    movePoint(s, i, Math.min(1, Math.max(0, x)), Math.min(1, Math.max(0, y)));
    commit(s);
  }

  /** Up and down bend the segment (Shift finer), Home straightens it. */
  function onBendKey(i: number, e: KeyboardEvent): void {
    const step = e.shiftKey ? 0.01 : 0.1;
    let c = points[i].curve;
    if (e.key === 'ArrowUp') c += step;
    else if (e.key === 'ArrowDown') c -= step;
    else if (e.key === 'Home') c = 0;
    else return;
    e.preventDefault();
    view.msegPoint = i;
    const s = copy();
    s.points[i].curve = Math.min(1, Math.max(-1, Number(c.toFixed(4))));
    commit(s);
  }

  function sendParam(offset: number, value: number): void {
    paramStore.send(base + offset, value);
  }

  const fmtTime = (v: number) => (v < 1 ? `${Math.round(v * 1000)}ms` : `${v.toFixed(v < 10 ? 2 : 1)}s`);
  const parseTime = (t: string) => (t.trim().endsWith('ms') ? parseFloat(t) / 1000 : parseFloat(t.replace(',', '.')));
  let point = $derived<MsegPoint | undefined>(points[view.msegPoint]);
</script>

<section class="mseg-section" aria-label="MSEG Editor">
  <div class="mseg-header">
    <h3 class="section-title" data-section="mod">MSEG</h3>
    <div class="mseg-tabs" role="tablist" aria-label="MSEG of layer {layerStore.activeName}">
      {#each Array(MSEG_COUNT) as _, k}
        <button
          class="mseg-tab"
          class:active={view.mseg === k}
          class:playing={modShapesStore.phase(layer, k) >= 0}
          role="tab"
          aria-selected={view.mseg === k}
          aria-label="MSEG {k + 1}"
          data-testid="btn-mseg-tab-{k + 1}"
          onclick={() => (view.mseg = k)}
        >{k + 1}</button>
      {/each}
    </div>
    <div class="mseg-tools" role="group" aria-label="Point {view.msegPoint + 1}">
      <span class="mseg-node" data-testid="label-mseg-node" data-test-text title="The selected point">P{view.msegPoint + 1}</span>
      {#each SEGMENT_KINDS as _, kind}
        <button
          class="mseg-tool"
          class:active={view.msegPoint > 0 && point?.kind === kind}
          aria-pressed={view.msegPoint > 0 && point?.kind === kind}
          aria-label="Segment to point {view.msegPoint + 1}: {KIND_NAMES[kind]}"
          data-testid="btn-mseg-kind-{KIND_NAMES[kind]}"
          disabled={view.msegPoint === 0}
          onclick={() => setPointField('kind', kind)}
        >{KIND_LABELS[kind]}</button>
      {/each}
      <ScrubField
        label="MSEG bend of point {view.msegPoint + 1}"
        caption="BEND"
        testid="field-mseg-bend"
        min={-1}
        max={1}
        step={0.01}
        defaultValue={0}
        disabled={view.msegPoint === 0 || point?.kind === 2}
        value={point?.curve ?? 0}
        onchange={(v) => setPointField('curve', v, false)}
        oncommit={() => modShapesStore.endEdit(key())}
      />
      <ScrubField
        label="MSEG random range of point {view.msegPoint + 1}"
        caption="RND"
        testid="field-mseg-jitter"
        min={0}
        max={1}
        step={0.01}
        defaultValue={0}
        value={point?.jitter ?? 0}
        onchange={(v) => setPointField('jitter', v, false)}
        oncommit={() => modShapesStore.endEdit(key())}
      />
      <button class="mseg-tool" aria-label="Add a point before point {Math.max(1, view.msegPoint) + 1}" data-testid="btn-mseg-node-add" disabled={points.length >= MSEG_MAX_POINTS} onclick={addPoint}>+</button>
      <button
        class="mseg-tool"
        aria-label="Remove point {view.msegPoint + 1}"
        data-testid="btn-mseg-node-remove"
        disabled={view.msegPoint <= 0 || view.msegPoint >= points.length - 1}
        onclick={removePoint}
      >&minus;</button>
    </div>
  </div>

  <div class="mseg-body">
    <div class="mseg-container" bind:clientWidth={boxW} bind:clientHeight={boxH}>
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <svg
        bind:this={svgEl}
        viewBox="0 0 {boxW} {boxH}"
        class="mseg-editor"
        data-testid="canvas-mseg"
        aria-label="MSEG {view.mseg + 1} shape"
        onpointermove={onPointerMove}
        onpointerup={onPointerUp}
        onlostpointercapture={onPointerUp}
        ondblclick={onDblClick}
      >
        {#if loopRange}
          <rect class="loop-region" x={loopRange.from} y={PAD} width={Math.max(1, loopRange.to - loopRange.from)} height={boxH - 2 * PAD} rx="2" />
        {/if}
        {#each [0.25, 0.5, 0.75] as t}
          <line class="grid" x1={X(t)} y1={PAD} x2={X(t)} y2={boxH - PAD} />
          <line class="grid" class:axis={bipolar && t === 0.5} x1={PAD} y1={Y(t)} x2={boxW - PAD} y2={Y(t)} />
        {/each}

        <path d={fill} class="shape-fill" />
        <path d={path} class="shape-line" />

        <!-- The random range of each point -->
        {#each points as p}
          {#if p.jitter > 0}
            <line class="jitter" x1={X(p.x)} x2={X(p.x)} y1={Y(Math.min(1, p.y + p.jitter))} y2={Y(Math.max(0, p.y - p.jitter))} />
          {/if}
        {/each}

        {#if shape.loop}
          {#each [0, 1] as end}
            {@const lx = X(points[shape.loop[end]]?.x ?? 0)}
            <line class="loop-line" x1={lx} y1={PAD} x2={lx} y2={boxH - PAD} />
            <rect
              x={lx - 4}
              y={end === 0 ? PAD - 2 : boxH - PAD - 10}
              width="8"
              height="12"
              rx="2"
              class="marker-handle"
              data-testid="handle-mseg-loop-{end === 0 ? 'start' : 'end'}"
              role="slider"
              tabindex="0"
              aria-label={end === 0 ? 'Loop start point' : 'Loop end point'}
              aria-valuemin={0}
              aria-valuemax={points.length - 1}
              aria-valuenow={shape.loop[end] + 1}
              onpointerdown={(e) => grab(e, { what: 'loop', end: end as 0 | 1 })}
            />
          {/each}
        {/if}

        <!-- The bend of each segment, grabbed at its middle -->
        {#each points as p, i}
          {#if i > 0 && p.kind !== 2 && X(p.x) - X(points[i - 1].x) > 3 * NODE_R}
            {@const h = bendHandle(i)}
            <circle
              cx={h.x}
              cy={h.y}
              r="3.5"
              class="bend-handle"
              class:bent={Math.abs(p.curve) > 1e-3}
              data-testid="handle-mseg-bend-{i}"
              role="slider"
              tabindex="0"
              aria-label="Bend of the segment to point {i + 1}"
              aria-valuemin={-1}
              aria-valuemax={1}
              aria-valuenow={p.curve}
              onpointerdown={(e) => onBendDown(i, e)}
              onkeydown={(e) => onBendKey(i, e)}
            />
          {/if}
        {/each}

        {#each points as p, i}
          <circle
            cx={X(p.x)}
            cy={Y(p.y)}
            r={NODE_R}
            class="node-handle"
            class:selected={view.msegPoint === i}
            class:sustain={sustain && shape.loop?.[0] === i}
            data-testid="handle-mseg-node-{i}"
            tabindex="0"
            role="slider"
            aria-label="MSEG point {i + 1}"
            aria-valuemin={0}
            aria-valuemax={1}
            aria-valuenow={p.y}
            aria-valuetext="time {p.x.toFixed(3)}, value {p.y.toFixed(3)}"
            onpointerdown={(e) => onPointDown(i, e)}
            onkeydown={(e) => onPointKey(i, e)}
            onfocus={() => (view.msegPoint = i)}
          />
        {/each}

        <!-- Where it stands -->
        {#if phase >= 0}
          <line class="playhead" x1={X(phase)} y1={PAD} x2={X(phase)} y2={boxH - PAD} data-testid="mseg-playhead" />
          <circle class="playhead-dot" cx={X(phase)} cy={Y(valueAt(shape, phase))} r="3" />
        {/if}
      </svg>
    </div>

    <div class="mseg-params" role="group" aria-label="MSEG {view.mseg + 1} settings">
      <select
        class="mseg-select"
        aria-label="MSEG {view.mseg + 1} trigger"
        title={TRIGGER_TITLES[trigger]}
        data-testid="select-mseg-trigger"
        data-param-id={base}
        value={String(trigger)}
        onchange={(e) => sendParam(0, Number((e.target as HTMLSelectElement).value))}
      >
        {#each TRIGGERS as name, t}
          <option data-value={t} value={String(t)}>{name}</option>
        {/each}
      </select>
      <div class="param-row">
        <button
          class="mseg-tool"
          class:active={sync}
          aria-pressed={sync}
          aria-label="MSEG {view.mseg + 1} tempo sync"
          title="Length in notes of the tempo"
          data-testid="btn-mseg-sync"
          data-param-id={base + 1} data-value={1} data-off={0}
          onclick={() => sendParam(1, sync ? 0 : 1)}
        >SYNC</button>
        <button
          class="mseg-tool"
          class:active={bipolar}
          aria-pressed={bipolar}
          aria-label="MSEG {view.mseg + 1} bipolar"
          title="Bipolar: -1 to 1 (off: 0 to 1)"
          data-testid="btn-mseg-bipolar"
          data-param-id={base + 5} data-value={1} data-off={0}
          onclick={() => sendParam(5, bipolar ? 0 : 1)}
        >±</button>
      </div>
      {#if sync}
        <select
          class="mseg-select"
          aria-label="MSEG {view.mseg + 1} length in notes"
          data-testid="select-mseg-beats"
          data-param-id={base + 3}
          value={String(beats)}
          onchange={(e) => sendParam(3, Number((e.target as HTMLSelectElement).value))}
        >
          {#each BEATS as name, b}
            <option data-value={b} value={String(b)}>{name}</option>
          {/each}
        </select>
      {:else}
        <ScrubField
          label="MSEG {view.mseg + 1} time"
          caption="TIME"
          testid="field-mseg-time" paramId={base + 2}
          min={0.001}
          max={60}
          step={0.001}
          log
          defaultValue={1}
          format={fmtTime}
          parse={parseTime}
          value={time}
          onchange={(v) => sendParam(2, v)}
        />
      {/if}
      <ScrubField
        label="MSEG {view.mseg + 1} smoothing"
        caption="SMTH"
        testid="field-mseg-smooth" paramId={base + 4}
        min={0}
        max={1}
        step={0.001}
        defaultValue={0}
        format={fmtTime}
        parse={parseTime}
        value={smooth}
        onchange={(v) => sendParam(4, v)}
      />
      <ScrubField
        label="MSEG {view.mseg + 1} start phase"
        caption="PHS"
        testid="field-mseg-phase" paramId={base + 6}
        min={0}
        max={1}
        step={0.01}
        defaultValue={0}
        format={(v) => `${Math.round(v * 360)}°`}
        parse={(t) => parseFloat(t) / 360}
        value={startPhase}
        onchange={(v) => sendParam(6, v)}
      />
      <div class="param-row">
        <button
          class="mseg-tool"
          class:active={shape.loop !== null && !sustain}
          aria-pressed={shape.loop !== null && !sustain}
          aria-label="MSEG {view.mseg + 1} loop"
          title="Loop between two points while the key is held"
          data-testid="btn-mseg-loop"
          disabled={points.length < 3}
          onclick={toggleLoop}
        >LOOP</button>
        <button
          class="mseg-tool"
          class:active={sustain}
          aria-pressed={sustain}
          aria-label="MSEG {view.mseg + 1} sustain at point {Math.max(1, view.msegPoint) + 1}"
          title="Stop at the selected point while the key is held"
          data-testid="btn-mseg-sustain"
          onclick={toggleSustain}
        >SUS</button>
      </div>
      <select
        class="mseg-select"
        aria-label="MSEG {view.mseg + 1} release"
        title={RELEASE_TITLES[shape.release] ?? ''}
        data-testid="select-mseg-release"
        disabled={shape.loop === null}
        value={String(shape.release)}
        onchange={(e) => setRelease(Number((e.target as HTMLSelectElement).value))}
      >
        {#each RELEASE_MODES as _, r}
          <option value={String(r)}>{RELEASE_LABELS[r]}</option>
        {/each}
      </select>
    </div>
  </div>
</section>

<style>
/* ══ MSEG ══════════════════════════════════════════════════
 * WAS: Die vier MSEGs des Layers: Form, Einstellungen, Laufposition
 * STIL: .mseg-section, .mseg-editor, .mseg-params
 * FIXIERT: Box-Größe FIXIERT (vom parent mod-panel)
 * BODY: Punkte, Schleife, Parameter 316–343
 * ══════════════════════════════════════════════════════════ */
  .mseg-section {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.375rem 0.5rem;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    box-shadow: var(--panel-shadow);
    min-width: 0;
  }

  .section-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-mod);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  .mseg-header {
    display: flex;
    align-items: center;
    gap: 6px;
    flex-wrap: nowrap;
    min-width: 0;
  }

  .mseg-tabs,
  .mseg-tools,
  .param-row {
    display: flex;
    align-items: center;
    gap: 2px;
  }

  .mseg-tab {
    width: 16px;
    height: 15px;
    padding: 0;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    cursor: pointer;
    position: relative;
  }

  .mseg-tab.active {
    color: var(--color-mod);
    border-color: var(--color-mod);
    background: color-mix(in srgb, var(--color-mod) 12%, var(--bg-recessed));
  }

  /* An MSEG that plays: a dot in the corner of its tab. */
  .mseg-tab.playing::after {
    content: '';
    position: absolute;
    top: 1px;
    right: 1px;
    width: 3px;
    height: 3px;
    border-radius: 50%;
    background: var(--color-mod);
  }

  /* The point the tools work on, set off from the tabs of the MSEGs. */
  .mseg-node {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-secondary);
    margin-right: 2px;
    padding-left: 6px;
    border-left: 1px solid var(--border-subtle);
    min-width: 1.4rem;
  }

  .mseg-tool {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    padding: 1px 4px;
    cursor: pointer;
    white-space: nowrap;
  }

  .mseg-tool.active {
    color: var(--color-mod);
    border-color: var(--color-mod);
  }

  .mseg-tool:disabled {
    opacity: 0.4;
    cursor: not-allowed;
  }

  .mseg-body {
    flex: 1;
    display: flex;
    gap: 6px;
    min-height: 0;
  }

  .mseg-container {
    position: relative;
    flex: 1;
    min-width: 0;
    min-height: 0;
  }

  .mseg-editor {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    border-radius: 4px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
    display: block;
    touch-action: none;
  }

  .mseg-params {
    display: flex;
    flex-direction: column;
    gap: 3px;
    width: 4.6rem;
    flex-shrink: 0;
  }

  .mseg-params :global(.scrub) {
    width: 100%;
    box-sizing: border-box;
  }

  .mseg-params .param-row .mseg-tool {
    flex: 1;
  }

  .mseg-select {
    width: 100%;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    height: 16px;
    appearance: none;
    cursor: pointer;
    padding: 0 0.9rem 0 4px;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='6' height='4'%3E%3Cpath d='M0 0l3 4 3-4z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 3px center;
  }

  .mseg-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .mseg-select:disabled {
    opacity: 0.4;
  }

  .grid {
    stroke: var(--bg-elevated);
    stroke-width: 0.5;
  }

  .grid.axis {
    stroke: var(--border-subtle);
    stroke-width: 1;
  }

  .loop-region {
    fill: color-mix(in srgb, var(--color-mod) 9%, transparent);
  }

  .loop-line {
    stroke: var(--color-mod);
    stroke-width: 1;
    stroke-dasharray: 4 2;
    opacity: 0.8;
  }

  .shape-fill {
    fill: color-mix(in srgb, var(--color-mod) 8%, transparent);
  }

  .shape-line {
    fill: none;
    stroke: var(--color-mod);
    stroke-width: 1.75;
    stroke-linejoin: round;
  }

  .jitter {
    stroke: var(--color-mod);
    stroke-width: 5;
    stroke-linecap: round;
    opacity: 0.22;
  }

  .node-handle {
    fill: var(--color-mod);
    stroke: var(--viz-bg);
    stroke-width: 1.5;
    cursor: grab;
    filter: drop-shadow(0 0 3px color-mix(in srgb, var(--color-mod) 50%, transparent));
  }

  .node-handle.selected {
    stroke: var(--text-primary);
    stroke-width: 1.5;
  }

  .node-handle.sustain {
    fill: var(--viz-bg);
    stroke: var(--color-mod);
    stroke-width: 2;
  }

  .node-handle:focus-visible,
  .bend-handle:focus-visible,
  .marker-handle:focus-visible {
    outline: none;
    stroke: var(--text-primary);
  }

  .bend-handle {
    fill: var(--viz-bg);
    stroke: var(--color-mod);
    stroke-width: 1.25;
    opacity: 0.7;
    cursor: ns-resize;
  }

  .bend-handle.bent,
  .bend-handle:hover {
    opacity: 1;
  }

  .marker-handle {
    fill: var(--color-mod);
    cursor: ew-resize;
  }

  .playhead {
    stroke: var(--color-master);
    stroke-width: 1.5;
    opacity: 0.9;
  }

  .playhead-dot {
    fill: var(--color-master);
    filter: drop-shadow(0 0 3px color-mix(in srgb, var(--color-master) 60%, transparent));
  }
</style>
