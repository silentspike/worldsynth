<script lang="ts">
  import { tick } from 'svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { P } from '$lib/params/engine';
  import { fxOrderNumber, fxOrderOf } from '$lib/utils/fxOrder';

  // The effects of the stereo master in the order the engine runs them
  // (parameter fx_order, one number for the whole order; the index here is
  // the engine's FxKind). A chip is dragged to another place, or moved with
  // the arrow keys. (The cards of the FX chain had handles that moved the
  // cards and nothing else: the engine ran the effects in one fixed order.)
  const KINDS = [
    // `mix` is the control that puts the effect into the signal, `out` its value when the effect is not in it.
    { slug: 'vocoder', name: 'Vocoder', label: 'Vocoder', mix: P.fx_vocoder_mix, out: 0 },
    { slug: 'distortion', name: 'Dist', label: 'Distortion', mix: P.fx_distortion_mix, out: 0 },
    { slug: 'formant', name: 'Formant', label: 'Formant', mix: P.fx_formant_mix, out: 0 },
    { slug: 'phaser', name: 'Phaser', label: 'Phaser', mix: P.fx_phaser_mix, out: 0 },
    { slug: 'chorus', name: 'Chorus', label: 'Chorus', mix: P.fx_chorus_mix, out: 0 },
    { slug: 'delay', name: 'Delay', label: 'Delay', mix: P.fx_delay_mix, out: 0 },
    { slug: 'reverb', name: 'Reverb', label: 'Reverb', mix: P.fx_reverb_mix, out: 0 },
    // The width is an offset around unity: at 0 it leaves the signal as it is.
    { slug: 'stereo', name: 'Stereo', label: 'Stereo width', mix: P.fx_stereo_width, out: 0 },
  ] as const;
  const COUNT = KINDS.length;

  /** The order the engine holds. */
  let order = $derived<number[]>(fxOrderOf(paramStore.stored(P.fx_order, 0)));

  let strip: HTMLDivElement | undefined = $state();
  /** The effect that is being moved, and the place it would take. */
  let moved = $state<number | null>(null);
  /** The pointer that moves it: a second finger does not take over. */
  let pointer: number | null = null;
  let place = $state(0);
  /** Where the other chips stood when the move began (their middles). */
  let middles: number[] = [];

  let shown = $derived.by<number[]>(() => {
    if (moved === null) return order;
    const kind = moved;
    const others = order.filter((other) => other !== kind);
    others.splice(place, 0, kind);
    return others;
  });

  function isOn(kind: number): boolean {
    return Math.abs(paramStore.stored(KINDS[kind].mix, KINDS[kind].out) - KINDS[kind].out) > 0.001;
  }

  function send(next: number[]): void {
    // The number, not the order: one that names no order is shown, and played, as the fixed one, and is not its number.
    const number = fxOrderNumber(next);
    if (number !== paramStore.stored(P.fx_order, 0)) paramStore.send(P.fx_order, number);
  }

  function chipAt(clientX: number, clientY: number): number | null {
    if (!strip) return null;
    for (const chip of strip.querySelectorAll<HTMLElement>('[data-kind]')) {
      const rect = chip.getBoundingClientRect();
      if (clientX >= rect.left && clientX <= rect.right && clientY >= rect.top - 4 && clientY <= rect.bottom + 4) {
        return Number(chip.dataset.kind);
      }
    }
    return null;
  }

  function placeFor(clientX: number): number {
    return middles.filter((middle) => middle < clientX).length;
  }

  function onPointerDown(e: PointerEvent): void {
    if (e.button !== 0 || !strip || moved !== null) return;
    const kind = chipAt(e.clientX, e.clientY);
    if (kind === null) return;
    middles = [];
    for (const chip of strip.querySelectorAll<HTMLElement>('[data-kind]')) {
      if (Number(chip.dataset.kind) === kind) continue;
      const rect = chip.getBoundingClientRect();
      middles.push(rect.left + rect.width / 2);
    }
    place = order.indexOf(kind);
    moved = kind;
    pointer = e.pointerId;
    try {
      strip.setPointerCapture(e.pointerId);
    } catch {
      // A pointer that is not a real one (the test harness) cannot be captured.
    }
    e.preventDefault();
  }

  function onPointerMove(e: PointerEvent): void {
    if (moved === null || e.pointerId !== pointer) return;
    place = placeFor(e.clientX);
  }

  function onPointerUp(e: PointerEvent): void {
    if (moved === null || e.pointerId !== pointer) return;
    const next = shown;
    moved = null;
    pointer = null;
    send(next);
  }

  /** The move ends without a new order: the pointer was taken away (another window, a gesture of the system). */
  function onPointerGone(e: PointerEvent): void {
    if (e.pointerId !== pointer) return;
    moved = null;
    pointer = null;
  }

  function onKeyDown(e: KeyboardEvent, kind: number): void {
    const step = e.key === 'ArrowLeft' ? -1 : e.key === 'ArrowRight' ? 1 : 0;
    if (step === 0) return;
    e.preventDefault();
    const from = order.indexOf(kind);
    const to = Math.min(COUNT - 1, Math.max(0, from + step));
    if (to === from) return;
    const next = order.filter((other) => other !== kind);
    next.splice(to, 0, kind);
    send(next);
    // The chips are put in their new places; the one that was moved keeps
    // the keyboard, so that it can be moved on.
    void tick().then(() => strip?.querySelector<HTMLElement>(`[data-kind="${kind}"]`)?.focus());
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
  class="fx-order"
  bind:this={strip}
  role="group"
  aria-label="Order of the effects"
  data-testid="strip-fx-order"
  data-param-id={P.fx_order} data-shown={fxOrderNumber(shown)}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onpointercancel={onPointerGone}
  onlostpointercapture={onPointerGone}
>
  <span class="order-end">IN</span>
  {#each shown as kind, at (kind)}
    <span class="order-arrow" aria-hidden="true">›</span>
    <button
      type="button"
      class="order-chip"
      class:on={isOn(kind)}
      class:moved={moved === kind}
      data-kind={kind}
      data-testid="chip-fx-order-{KINDS[kind].slug}"
      data-param-id={P.fx_order} data-shown={fxOrderNumber(shown)} data-place={at}
      aria-label="{KINDS[kind].label}, place {at + 1} of {COUNT}. Drag, or move with the arrow keys."
      title="{KINDS[kind].label}: place {at + 1} of {COUNT} in the chain. Drag it, or move it with the arrow keys."
      onkeydown={(e) => onKeyDown(e, kind)}
    >{KINDS[kind].name}</button>
  {/each}
  <span class="order-arrow" aria-hidden="true">›</span>
  <span class="order-end">EQ</span>
</div>

<style>
  .fx-order {
    display: flex;
    align-items: center;
    gap: 3px;
    min-width: 0;
    touch-action: none;
    user-select: none;
  }

  .order-end,
  .order-arrow {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .order-end {
    letter-spacing: 0.1em;
  }

  .order-chip {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    line-height: 1;
    padding: 3px 7px;
    border-radius: 9px;
    border: 1px solid var(--border-subtle);
    background: var(--bg-recessed);
    color: var(--text-dim);
    cursor: grab;
    transition: border-color 0.15s ease, color 0.15s ease, box-shadow 0.15s ease;
  }

  /* An effect that is in the signal. */
  .order-chip.on {
    color: var(--color-fx);
    border-color: color-mix(in srgb, var(--color-fx) 55%, transparent);
  }

  .order-chip.moved {
    cursor: grabbing;
    color: var(--text-primary);
    border-color: var(--color-fx);
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-fx) 45%, transparent);
  }

  .order-chip:focus-visible {
    outline: 1px solid var(--color-fx);
    outline-offset: 1px;
  }
</style>
