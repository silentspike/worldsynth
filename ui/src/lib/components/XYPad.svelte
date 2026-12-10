<script lang="ts">
  import { paramStore } from '$lib/stores/params.svelte';
  import { recorder } from '$lib/stores/recorder.svelte';
  import { P } from '$lib/params/engine';

  interface Props {
    paramX?: number;
    paramY?: number;
    labelX?: string;
    labelY?: string;
  }

  let {
    // Macro 1 and Macro 2: sources of the modulation matrix. (90 and 91,
    // which stood here, are two bands of the EQ.)
    paramX = P.macro_1,
    paramY = P.macro_2,
    labelX = 'X',
    labelY = 'Y',
  }: Props = $props();

  // The pad stands where its two parameters stand, in the layer shown. It
  // read them once: another layer, a scene, the randomizer, a preset or a
  // learned controller left the dot where it was (WP-499).
  let x = $derived(Math.max(0, Math.min(1, paramStore.stored(paramX, 0))));
  let y = $derived(Math.max(0, Math.min(1, paramStore.stored(paramY, 0))));
  let dragging = $state(false);
  let padEl: HTMLDivElement | undefined = $state();

  // While the mod recorder plays, the two macros are where its gesture has
  // them: the dot shows that, and a touch of the pad takes them back.
  let frame = $state(0);
  $effect(() => {
    if (!recorder.playing) return;
    let raf = requestAnimationFrame(function tick() {
      frame += 1;
      raf = requestAnimationFrame(tick);
    });
    return () => cancelAnimationFrame(raf);
  });
  let played = $derived.by(() => {
    void frame;
    return recorder.positionNow();
  });
  let shownX = $derived(played ? played[0] : x);
  let shownY = $derived(played ? played[1] : y);

  /** The dot stays this far inside the pad (see the style of its position). */
  const DOT_INSET = 6;

  function updatePosition(e: PointerEvent): void {
    if (!padEl) return;
    const rect = padEl.getBoundingClientRect();
    // The store takes the values at once, and the dot follows it.
    // As the dot is drawn: its range lies DOT_INSET px inside the pad.
    paramStore.send(paramX, Math.max(0, Math.min(1, (e.clientX - rect.left - DOT_INSET) / (rect.width - 2 * DOT_INSET))));
    paramStore.send(paramY, Math.max(0, Math.min(1, 1 - (e.clientY - rect.top - DOT_INSET) / (rect.height - 2 * DOT_INSET))));
  }

  // The pad from the keyboard (#539 A21): arrows move the dot by 0.02, with
  // shift by 0.005.
  function onKeyDown(e: KeyboardEvent): void {
    const step = e.shiftKey ? 0.005 : 0.02;
    const dx = e.key === 'ArrowRight' ? step : e.key === 'ArrowLeft' ? -step : 0;
    const dy = e.key === 'ArrowUp' ? step : e.key === 'ArrowDown' ? -step : 0;
    if (dx === 0 && dy === 0) return;
    e.preventDefault();
    recorder.takeOver();
    if (dx !== 0) paramStore.send(paramX, Math.max(0, Math.min(1, x + dx)));
    if (dy !== 0) paramStore.send(paramY, Math.max(0, Math.min(1, y + dy)));
  }

  function onPointerDown(e: PointerEvent): void {
    recorder.takeOver();
    dragging = true;
    try {
      (e.currentTarget as Element).setPointerCapture(e.pointerId);
    } catch {
      // A pointer that is not a real one (the test harness) cannot be captured.
    }
    updatePosition(e);
    e.preventDefault();
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    updatePosition(e);
  }

  function onPointerUp(): void {
    dragging = false;
  }
</script>

<!-- A control in two dimensions has no ARIA role of its own: "application"
     hands the arrows to it (they move the dot); the label says what the axes
     are, the readout (aria-describedby) where the dot stands. -->
<!-- svelte-ignore a11y_no_static_element_interactions, a11y_no_noninteractive_tabindex, a11y_no_noninteractive_element_interactions -->
<div
  class="xy-pad"
  bind:this={padEl}
  role="application"
  aria-label="XY Pad: {labelX} / {labelY}"
  aria-describedby="xy-readout-{paramX}"
  data-testid="pad-xy"
  data-param-id="{paramX} {paramY}" data-shown="{shownX} {shownY}"
  tabindex="0"
  onkeydown={onKeyDown}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
>
  <h3 class="xy-title">XY PAD</h3>

  <!-- Grid lines -->
  <div class="grid-line grid-h" style:top="25%"></div>
  <div class="grid-line grid-h" style:top="50%"></div>
  <div class="grid-line grid-h" style:top="75%"></div>
  <div class="grid-line grid-v" style:left="25%"></div>
  <div class="grid-line grid-v" style:left="50%"></div>
  <div class="grid-line grid-v" style:left="75%"></div>

  <!-- Crosshairs -->
  <!-- The dot and its lines stay 6 px inside the pad: at 0 / 0 the dot was
       cut to a sliver by the pad's corner. -->
  <div class="crosshair crosshair-h" style:bottom="calc(6px + {shownY} * (100% - 12px))"></div>
  <div class="crosshair crosshair-v" style:left="calc(6px + {shownX} * (100% - 12px))"></div>

  <!-- Cursor dot -->
  <div
    class="xy-cursor"
    class:active={dragging}
    class:played={played !== null}
    style:left="calc(6px + {shownX} * (100% - 12px))"
    style:bottom="calc(6px + {shownY} * (100% - 12px))"
  ></div>

  <!-- Axis labels -->
  <span class="axis-label label-x">{labelX}</span>
  <span class="axis-label label-y">{labelY}</span>

  <!-- Value readout -->
  <span class="xy-readout" id="xy-readout-{paramX}">{shownX.toFixed(2)} / {shownY.toFixed(2)}</span>
</div>

<style>
/* ══ XYPAD ═════════════════════════════════════════════════
 * WAS: XY Modulations-Pad mit Cursor
 * STIL: .xy-pad, .xy-cursor
 * FIXIERT: Box 178x91px (mod-right-stack)
 * BODY: X/Y Werte (0-1)
 * ══════════════════════════════════════════════════════════ */
  .xy-pad {
    position: relative;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    overflow: hidden;
    cursor: crosshair;
    touch-action: none;
    display: flex;
    flex-direction: column;
    height: 100%;
  }

  .xy-title {
    margin: 0;
    padding: 0.375rem 0.5rem 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-mod);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
    pointer-events: none;
    z-index: 2;
  }

  .grid-line {
    position: absolute;
    pointer-events: none;
  }

  .grid-h {
    left: 0;
    right: 0;
    height: 1px;
    background: rgba(255, 255, 255, 0.04);
  }

  .grid-v {
    top: 0;
    bottom: 0;
    width: 1px;
    background: rgba(255, 255, 255, 0.04);
  }

  .crosshair {
    position: absolute;
    pointer-events: none;
    z-index: 1;
  }

  .crosshair-h {
    left: 0;
    right: 0;
    height: 1px;
    background: color-mix(in srgb, var(--color-mod) 25%, transparent);
  }

  .crosshair-v {
    top: 0;
    bottom: 0;
    width: 1px;
    background: color-mix(in srgb, var(--color-mod) 25%, transparent);
  }

  .xy-cursor {
    position: absolute;
    width: 10px;
    height: 10px;
    border-radius: 50%;
    background: var(--color-mod);
    border: 1px solid rgba(255, 255, 255, 0.3);
    transform: translate(-50%, 50%);
    pointer-events: none;
    z-index: 2;
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-mod) 50%, transparent);
    transition: box-shadow 0.1s ease;
  }

  /* The mod recorder has the two macros: the dot is where its gesture is. */
  .xy-cursor.played {
    background: var(--color-osc);
    box-shadow: 0 0 10px color-mix(in srgb, var(--color-osc) 70%, transparent);
  }

  .xy-cursor.active {
    box-shadow: 0 0 16px color-mix(in srgb, var(--color-mod) 70%, transparent);
  }

  .axis-label {
    position: absolute;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-dim);
    text-transform: uppercase;
    pointer-events: none;
    z-index: 2;
  }

  .label-x {
    bottom: 4px;
    right: 4px;
  }

  /* Upright: turned on its side the single letter read as ">". */
  .label-y {
    top: 22px;
    left: 5px;
  }

  /* At the top right: at the bottom left it lay under the dot at 0 / 0. */
  .xy-readout {
    position: absolute;
    top: 5px;
    right: 6px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    pointer-events: none;
    z-index: 2;
  }
</style>
