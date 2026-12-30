<script lang="ts">
  import { paramStore } from '$lib/stores/params.svelte';
  import { pulled, takesBack, type Press } from '$lib/utils/pull';
  import { toSend } from '$lib/utils/sent';

  // A whole number of a parameter, set by dragging, the wheel, the arrow
  // keys or typing (the way the tempo field works). The number belongs to
  // the active layer unless it is one of the engine's own (paramStore).

  interface Props {
    /** The engine's number of the parameter (P.<name>). */
    paramId: number;
    /** Unique name for assistive technology and the test harness. */
    label: string;
    /** What the field shows in front of the value. */
    caption?: string;
    min: number;
    max: number;
    value: number;
    /** How a value is shown (a note name for a key). */
    format?: (value: number) => string;
    /** How typed text becomes a value (the inverse of format). */
    parse?: (text: string) => number;
    /** The value of a double-click with Ctrl, and of a reset. */
    defaultValue?: number;
    title?: string;
    testid: string;
  }

  let {
    paramId,
    label,
    caption = '',
    min,
    max,
    value: initial,
    format = (v: number) => v.toString(),
    parse = (text: string) => parseFloat(text.replace(',', '.')),
    defaultValue = initial,
    title = '',
    testid,
  }: Props = $props();

  /** Pixels of a drag for one step. */
  const DRAG_PX = 4;

  let el: HTMLDivElement | undefined = $state();
  let editing = $state(false);
  let typed = $state('');
  let touched = false; // whether anything was typed: a field left as it opened sets nothing
  let drag: (Press & { value: number; held: number }) | null = null; // held: as the engine has it, with every digit

  let value = $derived.by(() => {
    const stored = paramStore.stored(paramId, initial);
    return Number.isFinite(stored) ? Math.min(max, Math.max(min, Math.round(stored))) : initial;
  });
  let shown = $derived(format(value));

  function set(next: number): boolean {
    if (!Number.isFinite(next)) return false;
    const held = Math.min(max, Math.max(min, Math.round(next)));
    // A drag reports every move of the mouse: only a new value is sent.
    if (toSend(paramStore.sent(paramId), held, paramStore.stored(paramId, initial))) paramStore.send(paramId, held);
    return true;
  }

  // Test harness: set the value directly.
  $effect(() => {
    if (!el) return;
    const node = el;
    const handler = (e: Event) => {
      const asked = (e as CustomEvent<number>).detail;
      if (typeof asked !== 'number') return;
      if (set(asked)) e.preventDefault(); // taken
    };
    node.addEventListener('testsetvalue', handler);
    return () => node.removeEventListener('testsetvalue', handler);
  });

  function onPointerDown(e: PointerEvent): void {
    if (e.button !== 0 || editing) return;
    drag = { y: e.clientY, pulling: false, value, held: paramStore.stored(paramId, initial) };
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      // A pointer that is not a real one (the test harness) cannot be captured.
    }
  }

  function onPointerMove(e: PointerEvent): void {
    if (!drag) return;
    const up = pulled(drag, e.clientY);
    if (up === null) return;
    const steps = Math.round(up / DRAG_PX);
    if (steps !== 0) {
      drag.set = true;
      set(drag.value + steps);
    } else if (takesBack(drag) && toSend(paramStore.sent(paramId), drag.held, paramStore.stored(paramId, initial))) paramStore.send(paramId, drag.held);
  }

  function onPointerUp(): void {
    drag = null;
  }

  function onWheel(e: WheelEvent): void {
    e.preventDefault();
    set(value + (e.deltaY < 0 ? 1 : -1) * (e.shiftKey ? 12 : 1));
  }

  function onKeyDown(e: KeyboardEvent): void {
    if (editing) return;
    if (e.key === 'ArrowUp' || e.key === 'ArrowRight') set(value + 1);
    else if (e.key === 'ArrowDown' || e.key === 'ArrowLeft') set(value - 1);
    else if (e.key === 'PageUp') set(value + 12);
    else if (e.key === 'PageDown') set(value - 12);
    else if (e.key === 'Home') set(min);
    else if (e.key === 'End') set(max);
    else if (e.key === 'Enter') startTyping();
    else return;
    e.preventDefault();
  }

  function onDoubleClick(e: MouseEvent): void {
    if (e.ctrlKey || e.metaKey) set(defaultValue);
    else startTyping();
  }

  function startTyping(): void {
    if (editing) return; // a double-click in the open field marks its number
    typed = shown;
    touched = false;
    editing = true;
  }

  function endTyping(keep: boolean): void {
    if (!editing) return;
    editing = false;
    if (keep && touched) set(parse(typed.trim()));
  }

  function focusInput(node: HTMLInputElement): void {
    node.focus();
    node.select();
  }
</script>

<!-- svelte-ignore a11y_no_noninteractive_tabindex -->
<div
  class="field"
  bind:this={el}
  role="spinbutton"
  tabindex="0"
  aria-label={label}
  data-step={1}
  aria-valuemin={min}
  aria-valuemax={max}
  aria-valuenow={value}
  aria-valuetext={shown}
  title={title || `${label}. Drag up or down, turn the wheel or use the arrow keys; double-click to type, Ctrl+double-click for the default.`}
  data-testid={testid}
  data-param-id={paramId}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onpointercancel={onPointerUp}
  onwheel={onWheel}
  onkeydown={onKeyDown}
  ondblclick={onDoubleClick}
>
  {#if caption}<span class="field-caption">{caption}</span>{/if}
  {#if editing}
    <input
      class="field-input"
      data-testid="{testid}-typed"
      type="text"
      aria-label="{label}, typed"
      bind:value={typed}
      oninput={() => (touched = true)}
      use:focusInput
      onblur={() => endTyping(true)}
      onkeydown={(e) => {
        if (e.key === 'Enter') endTyping(true);
        else if (e.key === 'Escape') endTyping(false);
        e.stopPropagation();
      }}
    />
  {:else}
    <span class="field-value">{shown}</span>
  {/if}
</div>

<style>
  .field {
    display: inline-flex;
    align-items: baseline;
    gap: 0.25rem;
    padding: 1px 4px;
    border-radius: 3px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    cursor: ns-resize;
    user-select: none;
    touch-action: none;
  }

  .field:hover {
    border-color: var(--border-default, var(--border-subtle));
  }

  .field:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  .field-caption {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .field-value,
  .field-input {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    font-weight: 700;
    color: var(--text-primary);
    min-width: 2.25rem;
    text-align: right;
  }

  .field-input {
    width: 2.25rem;
    background: transparent;
    border: none;
    padding: 0;
    outline: none;
  }
</style>
