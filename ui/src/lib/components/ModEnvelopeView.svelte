<script lang="ts">
  /**
   * The filter envelope or the mod envelope of the layer shown (#541): its
   * shape as the engine runs it (dsp/mod_envelope.zig: each segment
   * S(x) = (1 - e^(-c x)) / (1 - e^(-c)), c = 5 k), with handles for its
   * times, its sustain and the bend of attack and of decay/release, and its
   * knobs. The filter envelope has its amount (octaves) besides.
   */
  import { P, SPEC } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import { pointIn } from '$lib/utils/drawing';
  import Knob from './Knob.svelte';

  let { kind }: { kind: 'flt' | 'mod' } = $props();

  const IDS = {
    flt: {
      attack: P.fenv_attack, decay: P.fenv_decay, sustain: P.fenv_sustain, release: P.fenv_release,
      attackCurve: P.fenv_attack_curve, curve: P.fenv_curve, prefix: 'F.Env', slug: 'fenv',
    },
    mod: {
      attack: P.menv_attack, decay: P.menv_decay, sustain: P.menv_sustain, release: P.menv_release,
      attackCurve: P.menv_attack_curve, curve: P.menv_curve, prefix: 'M.Env', slug: 'menv',
    },
  } as const;
  let ids = $derived(IDS[kind]);
  let color = $derived(kind === 'flt' ? 'var(--color-filter)' : 'var(--color-mod)');

  function stored(id: number): number {
    return paramStore.stored(id, SPEC[id]?.default ?? 0);
  }

  let attack = $derived(stored(ids.attack));
  let decay = $derived(stored(ids.decay));
  let sustain = $derived(stored(ids.sustain));
  let release = $derived(stored(ids.release));
  let attackCurve = $derived(stored(ids.attackCurve));
  let curve = $derived(stored(ids.curve));

  // The drawing: the shape of the amp envelope's field and the same time scale.
  const W = 300;
  const H = 83;
  const PAD = 10;
  const INNER_W = W - 2 * PAD;
  const INNER_H = H - 2 * PAD;
  const SEGMENT_W = INNER_W * 0.25;
  const MAX_TIME_S = 10;
  const TIME_KNEE_S = 0.01;
  const TIME_SPAN = Math.log(1 + MAX_TIME_S / TIME_KNEE_S);
  const CURVE_C = 5;
  // A bend is dragged up or down: so far for 1, and this close to the straight line it is straight
  // (a little more than a pixel, which a pointer cannot hit between).
  const BEND_UNIT = 30;
  const BEND_SNAP = 0.05;

  function timeToWidth(t: number): number {
    return (Math.log(1 + Math.max(0, t) / TIME_KNEE_S) / TIME_SPAN) * SEGMENT_W;
  }
  function widthToTime(w: number, min: number): number {
    const share = Math.max(0, Math.min(1, w / SEGMENT_W));
    return Math.max(min, Math.min(MAX_TIME_S, TIME_KNEE_S * (Math.exp(share * TIME_SPAN) - 1)));
  }

  /** S(x) of the engine. */
  function shape(x: number, k: number): number {
    const c = CURVE_C * k;
    if (Math.abs(c) < 1e-4) return x;
    return (1 - Math.exp(-c * x)) / (1 - Math.exp(-c));
  }
  function shapeInverse(y: number, k: number): number {
    const c = CURVE_C * k;
    const v = Math.max(0, Math.min(1, y));
    if (Math.abs(c) < 1e-4) return v;
    return Math.max(0, Math.min(1, -Math.log(Math.max(1e-30, 1 - v * (1 - Math.exp(-c)))) / c));
  }

  const yOf = (level: number): number => PAD + (1 - level) * INNER_H;

  let attackX = $derived(PAD + timeToWidth(attack));
  let decayX = $derived(attackX + timeToWidth(decay));
  let sustainY = $derived(yOf(sustain));
  let sustainEndX = $derived(decayX + SEGMENT_W * 0.6);
  // From the sustain the release runs the rest of the way down from full
  // (shorter from below); its handle stands at the time of the whole way.
  let releaseFrom = $derived(shapeInverse(1 - sustain, curve));
  let releaseX = $derived(sustainEndX + timeToWidth(release));

  function segment(x0: number, x1: number, from: number, to: number, k: number, x_from = 0): string {
    let d = '';
    const n = 24;
    for (let i = 1; i <= n; i++) {
      const t = i / n;
      const x = x_from + (1 - x_from) * t;
      const level = from + (to - from) * shape(x, k);
      d += ` L ${(x0 + (x1 - x0) * t).toFixed(2)} ${yOf(level).toFixed(2)}`;
    }
    return d;
  }

  let path = $derived(
    `M ${PAD} ${yOf(0)}` +
      segment(PAD, attackX, 0, 1, attackCurve) +
      segment(attackX, decayX, 1, sustain, curve) +
      ` L ${sustainEndX} ${sustainY}` +
      segment(sustainEndX, sustainEndX + timeToWidth(release * (1 - releaseFrom)), 1, 0, curve, releaseFrom),
  );
  // Where the release from the sustain ends; the handle stands at its whole time.
  let releaseEndX = $derived(sustainEndX + timeToWidth(release * (1 - releaseFrom)));
  let fillPath = $derived(`${path} L ${releaseEndX} ${yOf(0)} L ${PAD} ${yOf(0)} Z`);

  // The handles of the bends sit on their segments, halfway in time.
  let attackCurveY = $derived(yOf(shape(0.5, attackCurve)));
  let decayCurveY = $derived(yOf(1 + (sustain - 1) * shape(0.5, curve)));

  let dragging: string | null = $state(null);
  let dragStartY = 0;
  let dragStartValue = 0;
  let svgEl: SVGSVGElement | undefined = $state();

  function onPointerDown(handle: string, e: PointerEvent): void {
    dragging = handle;
    const pt = pointIn(svgEl, e);
    dragStartY = pt.y;
    dragStartValue = handle === 'attackCurve' ? attackCurve : curve;
    (e.target as Element).setPointerCapture(e.pointerId);
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    const pt = pointIn(svgEl, e);
    const level = Math.max(0, Math.min(1, 1 - (pt.y - PAD) / INNER_H));
    switch (dragging) {
      case 'attack':
        paramStore.send(ids.attack, widthToTime(pt.x - PAD, SPEC[ids.attack].min));
        break;
      case 'decay':
        paramStore.send(ids.decay, widthToTime(pt.x - attackX, SPEC[ids.decay].min));
        paramStore.send(ids.sustain, level);
        break;
      case 'sustain':
        paramStore.send(ids.sustain, level);
        break;
      case 'release':
        paramStore.send(ids.release, widthToTime(pt.x - sustainEndX, SPEC[ids.release].min));
        break;
      case 'attackCurve':
      case 'curve': {
        // Up bends the segment towards a quick start (as an analog one), down the other way.
        const k = Math.max(-1, Math.min(1, dragStartValue + (dragStartY - pt.y) / BEND_UNIT));
        paramStore.send(dragging === 'attackCurve' ? ids.attackCurve : ids.curve, Math.abs(k) < BEND_SNAP ? 0 : k);
        break;
      }
    }
  }

  function onPointerUp(): void {
    dragging = null;
  }

  // The keyboard moves every handle, as at the amp envelope (#539 A21): a
  // handle that only the pointer could move was a slider in name only.
  // Left and right move a time, up and down a level or a bend; Shift is
  // finer; Home puts the handle's parameter at the engine's default.
  type Handle = 'attack' | 'decay' | 'sustain' | 'release' | 'attackCurve' | 'curve';
  function onHandleKey(handle: Handle, e: KeyboardEvent): void {
    const along = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0;
    const up = e.key === 'ArrowUp' ? 1 : e.key === 'ArrowDown' ? -1 : 0;
    const home = e.key === 'Home';
    if (along === 0 && up === 0 && !home) return;
    e.preventDefault();
    const fine = e.shiftKey ? 0.25 : 1;
    const timeStep = (SEGMENT_W / 40) * fine;
    const moved = (id: number, t: number, dir: number) => widthToTime(timeToWidth(t) + dir * timeStep, SPEC[id].min);
    const id = handle === 'attack' ? ids.attack : handle === 'decay' ? ids.decay : handle === 'sustain' ? ids.sustain
      : handle === 'release' ? ids.release : handle === 'attackCurve' ? ids.attackCurve : ids.curve;
    if (home) {
      paramStore.send(id, SPEC[id].default);
      return;
    }
    if (handle === 'sustain' || (handle === 'decay' && up !== 0)) {
      const dir = up !== 0 ? up : along;
      paramStore.send(ids.sustain, Math.max(0, Math.min(1, sustain + dir * 0.02 * fine)));
      return;
    }
    if (handle === 'attackCurve' || handle === 'curve') {
      const dir = up !== 0 ? up : along;
      const value = handle === 'attackCurve' ? attackCurve : curve;
      paramStore.send(id, Math.max(-1, Math.min(1, value + dir * 0.05 * fine)));
      return;
    }
    const dir = along !== 0 ? along : up;
    const value = handle === 'attack' ? attack : handle === 'decay' ? decay : release;
    paramStore.send(id, moved(id, value, dir));
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<svg
  bind:this={svgEl}
  viewBox="0 0 {W} {H}"
  class="env-curve"
  aria-label="{ids.prefix} Curve"
  data-testid="canvas-{ids.slug}-curve"
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
>
  <path d={fillPath} style:fill="color-mix(in srgb, {color} 8%, transparent)" />
  <path d={path} fill="none" style:stroke={color} stroke-width="1.5" stroke-linecap="round" />

  <circle cx={(PAD + attackX) / 2} cy={attackCurveY} r="3" class="handle bend" style:--handle-color={color}
    data-testid="handle-{ids.slug}-attack-curve" data-param-id={ids.attackCurve} data-drag-unit={-BEND_UNIT} tabindex="0" role="slider"
    aria-label="{ids.prefix} Attack Curve" aria-valuemin={-1} aria-valuemax={1} aria-valuenow={attackCurve}
    onpointerdown={(e) => onPointerDown('attackCurve', e)} onkeydown={(e) => onHandleKey('attackCurve', e)} />
  <circle cx={(attackX + decayX) / 2} cy={decayCurveY} r="3" class="handle bend" style:--handle-color={color}
    data-testid="handle-{ids.slug}-curve" data-param-id={ids.curve} data-drag-unit={-BEND_UNIT} tabindex="0" role="slider"
    aria-label="{ids.prefix} Decay And Release Curve" aria-valuemin={-1} aria-valuemax={1} aria-valuenow={curve}
    onpointerdown={(e) => onPointerDown('curve', e)} onkeydown={(e) => onHandleKey('curve', e)} />
  <circle cx={attackX} cy={PAD} r="4" class="handle" style:--handle-color={color}
    data-testid="handle-{ids.slug}-attack" data-param-id={ids.attack} tabindex="0" role="slider" aria-label="{ids.prefix} Attack Time"
    aria-valuemin={SPEC[ids.attack].min} aria-valuemax={10} aria-valuenow={attack}
    onpointerdown={(e) => onPointerDown('attack', e)} onkeydown={(e) => onHandleKey('attack', e)} />
  <circle cx={decayX} cy={sustainY} r="4" class="handle" style:--handle-color={color}
    data-testid="handle-{ids.slug}-decay" data-param-id="{ids.decay} {ids.sustain}" data-shown="{decay} {sustain}" tabindex="0" role="slider" aria-label="{ids.prefix} Decay Time And Sustain Level"
    aria-valuemin={0} aria-valuemax={1} aria-valuenow={sustain}
    onpointerdown={(e) => onPointerDown('decay', e)} onkeydown={(e) => onHandleKey('decay', e)} />
  <circle cx={(decayX + sustainEndX) / 2} cy={sustainY} r="4" class="handle" style:--handle-color={color}
    data-testid="handle-{ids.slug}-sustain" data-param-id={ids.sustain} tabindex="0" role="slider" aria-label="{ids.prefix} Sustain Level"
    aria-valuemin={0} aria-valuemax={1} aria-valuenow={sustain}
    onpointerdown={(e) => onPointerDown('sustain', e)} onkeydown={(e) => onHandleKey('sustain', e)} />
  <circle cx={releaseX} cy={yOf(0)} r="4" class="handle" style:--handle-color={color}
    data-testid="handle-{ids.slug}-release" data-param-id={ids.release} tabindex="0" role="slider" aria-label="{ids.prefix} Release Time"
    aria-valuemin={SPEC[ids.release].min} aria-valuemax={10} aria-valuenow={release}
    onpointerdown={(e) => onPointerDown('release', e)} onkeydown={(e) => onHandleKey('release', e)} />
</svg>

<div class="knob-row">
  {#if kind === 'flt'}
    <Knob label="F.Env Amount" displayLabel="Amount" paramId={P.fenv_amount} min={-8} max={8} value={stored(P.fenv_amount)} unit="oct" color="var(--color-filter)" defaultValue={SPEC[P.fenv_amount].default} />
  {/if}
  <Knob label="{ids.prefix} Attack" displayLabel="Attack" paramId={ids.attack} min={SPEC[ids.attack].min} max={10} scale="log" value={attack} unit="s" {color} defaultValue={SPEC[ids.attack].default} />
  <Knob label="{ids.prefix} Decay" displayLabel="Decay" paramId={ids.decay} min={SPEC[ids.decay].min} max={10} scale="log" value={decay} unit="s" {color} defaultValue={SPEC[ids.decay].default} />
  <Knob label="{ids.prefix} Sustain" displayLabel="Sustain" paramId={ids.sustain} min={0} max={1} value={sustain} {color} defaultValue={SPEC[ids.sustain].default} />
  <Knob label="{ids.prefix} Release" displayLabel="Release" paramId={ids.release} min={SPEC[ids.release].min} max={10} scale="log" value={release} unit="s" {color} defaultValue={SPEC[ids.release].default} />
</div>

<style>
  .env-curve {
    width: 100%;
    height: 4.5rem;
    border-radius: 4px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
  }

  .handle {
    fill: var(--handle-color);
    stroke: var(--viz-bg);
    stroke-width: 2;
    cursor: grab;
    transition: r 0.1s;
    filter: drop-shadow(0 0 4px color-mix(in srgb, var(--handle-color) 50%, transparent));
  }

  .handle.bend {
    fill: var(--viz-bg);
    stroke: var(--handle-color);
    stroke-width: 1.5;
    cursor: ns-resize;
  }

  .handle:hover,
  .handle:active {
    r: 6;
  }

  .knob-row {
    display: flex;
    gap: 0.125rem;
    justify-content: center;
  }
</style>
