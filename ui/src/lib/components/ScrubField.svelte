<script lang="ts">
  // A value that has no knob: a point of an MSEG, a step of the sequencer, a
  // parameter that needs a number (the place between the scenes): dragged up and down, the wheel, the arrow keys
  // (Shift finer), Home for its default, or typed after a double click.
  // NumberField is the same for a whole-number parameter.
  import { pulled, takesBack, type Press } from '$lib/utils/pull';
  import { toSend, type Sent } from '$lib/utils/sent';
  import { paramStore } from '$lib/stores/params.svelte';

  interface Props {
    value: number;
    min: number;
    max: number;
    /** The smallest change; a whole-number field has 1. */
    step?: number;
    /** Unique name for assistive technology and the test harness. */
    label: string;
    /** What the field shows in front of the value. */
    caption?: string;
    format?: (value: number) => string;
    parse?: (text: string) => number;
    defaultValue?: number;
    title?: string;
    testid: string;
    /** The engine parameter it sets, where it is one (an MSEG point is none); `exact`: the number as it is, not the shown layer's. */
    paramId?: number;
    exact?: boolean;
    /** What the engine sets by this value (the scenes, by the place between them). */
    leads?: readonly number[];
    disabled?: boolean;
    /** Dragged and stepped on a logarithmic scale (a time from 1 ms to 60 s); min above 0. */
    log?: boolean;
    /** Every new value, while dragging too. */
    onchange: (value: number) => void;
    /** The end of a drag or an edit (for what is sent once). */
    oncommit?: () => void;
  }

  let {
    value,
    min,
    max,
    step = 0.01,
    label,
    caption = '',
    format = (v: number) => (step >= 1 ? Math.round(v).toString() : v.toFixed(2)),
    parse = (text: string) => parseFloat(text.replace(',', '.')),
    defaultValue = min,
    title = '',
    testid,
    disabled = false,
    log = false,
    onchange,
    oncommit,
    paramId,
    exact = false,
    leads,
  }: Props = $props();

  /** A drag over this many pixels goes through the whole range. */
  const RANGE_PX = 160;

  const own: Sent = {}; // of a value that is no parameter
  const sent = (): Sent => (paramId === undefined ? own : paramStore.sent(paramId, exact));
  let el: HTMLDivElement | undefined = $state();
  let editing = $state(false);
  let typed = $state('');
  let touched = false; // whether anything was typed: a field left as it opened sets nothing
  let drag: (Press & { value: number; held: number }) | null = null; // held: as it was given, with every digit

  // The scale a drag and a step move on: the value, or its logarithm.
  const toScale = (v: number) => (log ? Math.log(Math.max(v, min)) : v);
  const fromScale = (u: number) => (log ? Math.exp(u) : u);
  const span = () => toScale(max) - toScale(min);

  function held(v: number): number {
    const snapped = Math.round(v / step) * step;
    return Math.min(max, Math.max(min, Number(snapped.toFixed(6))));
  }

  /** False when it takes no value: it is disabled. */
  function set(next: number): boolean {
    if (disabled || !Number.isFinite(next)) return false;
    const v = held(next);
    if (toSend(sent(), v, value)) onchange(v);
    return true;
  }

  // Test harness (set_knob): the value directly.
  $effect(() => {
    if (!el) return;
    const node = el;
    const handler = (e: Event) => {
      const asked = (e as CustomEvent<number>).detail;
      if (typeof asked === 'number' && set(asked)) {
        oncommit?.();
        e.preventDefault(); // taken
      }
    };
    node.addEventListener('testsetvalue', handler);
    return () => node.removeEventListener('testsetvalue', handler);
  });

  function onPointerDown(e: PointerEvent): void {
    if (e.button !== 0 || editing || disabled) return;
    drag = { y: e.clientY, pulling: false, value: toScale(value), held: value };
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      // A synthetic event has no pointer to capture.
    }
    e.preventDefault();
  }

  function onPointerMove(e: PointerEvent): void {
    if (!drag || disabled) return;
    const up = pulled(drag, e.clientY);
    if (up === null) return;
    const next = fromScale(drag.value + (up / RANGE_PX) * span() * (e.shiftKey ? 0.1 : 1));
    if (held(next) !== held(drag.held)) {
      drag.set = true;
      set(next);
    } else if (takesBack(drag) && toSend(sent(), drag.held, value)) onchange(drag.held); // back on its step: the value it had
  }

  function onPointerUp(): void {
    const pulling = drag?.pulling;
    drag = null;
    if (pulling) oncommit?.(); // a click changed nothing
  }

  function onWheel(e: WheelEvent): void {
    if (disabled) return;
    e.preventDefault();
    nudge(e.deltaY < 0 ? 1 : -1, e.shiftKey);
    oncommit?.();
  }

  /** A notch of the wheel or an arrow: a hundredth of the range (fine: a
   *  thousandth), at least a step. */
  function nudge(direction: number, fine: boolean): void {
    if (log) {
      set(fromScale(toScale(value) + direction * span() / (fine ? 1000 : 100)));
      return;
    }
    const n = fine ? 1 : Math.max(1, Math.round((max - min) / 100 / step));
    set(value + direction * step * n);
  }

  function onKeyDown(e: KeyboardEvent): void {
    if (editing || disabled) return;
    let next: number | null = null;
    if (e.key === 'ArrowUp' || e.key === 'ArrowRight' || e.key === 'ArrowDown' || e.key === 'ArrowLeft') {
      e.preventDefault();
      nudge(e.key === 'ArrowUp' || e.key === 'ArrowRight' ? 1 : -1, e.shiftKey);
      oncommit?.();
      return;
    } else if (e.key === 'PageUp') next = fromScale(toScale(value) + span() / 10);
    else if (e.key === 'PageDown') next = fromScale(toScale(value) - span() / 10);
    else if (e.key === 'Home') next = defaultValue;
    else if (e.key === 'Enter') {
      startEdit();
      e.preventDefault();
      return;
    }
    if (next === null) return;
    e.preventDefault();
    set(next);
    oncommit?.();
  }

  function startEdit(): void {
    if (disabled || editing) return; // a double-click in the open field marks its number
    typed = format(value);
    touched = false;
    editing = true;
  }

  function finishEdit(accept: boolean): void {
    if (!editing) return;
    editing = false;
    if (accept && touched) {
      set(parse(typed));
      oncommit?.();
    }
    // Ended by a key it keeps the keyboard; what the hand went on to has it otherwise.
    if (el?.contains(document.activeElement)) el.focus();
  }

  // What is typed belongs to what the field stood for when it was typed. A
  // press or the wheel on another point (a band of the EQ, a point of an MSEG,
  // a step of the sequencer) chooses that one at once, while the field loses
  // the keyboard only after it or, with the wheel, not at all. So the number
  // is set before the press arrives there: the window hears it first.
  $effect(() => {
    if (!editing) return;
    const elsewhere = (e: Event) => {
      if (!el?.contains(e.target as Node)) finishEdit(true);
    };
    window.addEventListener('pointerdown', elsewhere, true);
    window.addEventListener('wheel', elsewhere, { capture: true, passive: true });
    return () => {
      window.removeEventListener('pointerdown', elsewhere, true);
      window.removeEventListener('wheel', elsewhere, { capture: true });
    };
  });

  function focusInput(node: HTMLInputElement): void {
    node.focus();
    node.select();
  }
</script>

<div
  bind:this={el}
  class="scrub"
  class:disabled
  role="slider"
  tabindex={disabled ? -1 : 0}
  aria-label={label}
  data-step={step}
  aria-valuemin={min}
  aria-valuemax={max}
  aria-valuenow={value}
  aria-valuetext={format(value)}
  aria-disabled={disabled}
  title={title || label}
  data-testid={testid}
  data-param-id={paramId} data-param-exact={exact ? '' : undefined} data-leads={leads?.join(' ')}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onlostpointercapture={onPointerUp}
  onwheel={onWheel}
  onkeydown={onKeyDown}
  ondblclick={startEdit}
>
  {#if caption}<span class="caption">{caption}</span>{/if}
  {#if editing}
    <input
      class="typed"
      data-testid="{testid}-typed"
      data-typing
      aria-label="{label} (typed)"
      bind:value={typed}
      oninput={() => (touched = true)}
      use:focusInput
      onkeydown={(e) => {
        if (e.key === 'Enter') finishEdit(true);
        else if (e.key === 'Escape') finishEdit(false);
        e.stopPropagation();
      }}
      onblur={() => finishEdit(true)}
    />
  {:else}
    <span class="value">{format(value)}</span>
  {/if}
</div>

<style>
  .scrub {
    display: inline-flex;
    align-items: baseline;
    gap: 3px;
    padding: 1px 4px;
    min-width: 2.2rem;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-primary);
    cursor: ns-resize;
    user-select: none;
    touch-action: none;
    white-space: nowrap;
  }

  .scrub:focus-visible {
    outline: 1px solid var(--color-mod);
    outline-offset: 1px;
  }

  .scrub.disabled {
    opacity: 0.4;
    cursor: default;
  }

  .caption {
    color: var(--text-dim);
    font-size: 0.625rem;
  }

  .value {
    margin-left: auto;
  }

  .typed {
    width: 3rem;
    font: inherit;
    color: inherit;
    background: transparent;
    border: none;
    outline: none;
    padding: 0;
  }
</style>
