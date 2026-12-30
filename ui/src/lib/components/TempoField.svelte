<script lang="ts">
  import { pulled, takesBack, type Press } from '$lib/utils/pull';
  import { toSend } from '$lib/utils/sent';
  import { paramStore, meteringStore } from '$lib/stores/params.svelte';
  import { P } from '$lib/params/engine';

  // The tempo of everything that runs with it: synced LFOs, the
  // arpeggiator, the synced delay, the mod recorder. (The engine had a
  // tempo that nothing could set: it ran at 120.)

  const MIN = 20;
  const MAX = 300;
  const DEFAULT = 120;
  /** Pixels of a drag for one beat a minute. */
  const DRAG_PX = 2;

  let el: HTMLDivElement | undefined = $state();
  let editing = $state(false);
  let typed = $state('');
  let touched = false; // whether anything was typed: a field left as it opened sets nothing
  let drag: (Press & { value: number; held: number }) | null = null; // held: as the engine has it, with every digit

  // In a host the tempo is the host's: the field shows it and cannot set it.
  let fromHost = $derived(meteringStore.tempoFromHost);
  // In the standalone a MIDI clock that comes in leads it the same way.
  let fromClock = $derived(meteringStore.tempoFromClock);
  let value = $derived.by(() => {
    if (fromHost) return meteringStore.tempo;
    const stored = paramStore.stored(P.tempo, DEFAULT);
    return Number.isFinite(stored) ? Math.min(MAX, Math.max(MIN, stored)) : DEFAULT;
  });
  let shown = $derived(Number.isInteger(value) ? value.toString() : value.toFixed(1));

  /** False when it takes no value: the host leads the tempo. */
  function set(next: number): boolean {
    if (!Number.isFinite(next) || fromHost) return false;
    const held = Math.min(MAX, Math.max(MIN, Math.round(next * 10) / 10));
    // A drag reports every move of the mouse: only a new value is sent.
    if (toSend(paramStore.sent(P.tempo), held, paramStore.stored(P.tempo, DEFAULT))) paramStore.send(P.tempo, held);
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
    if (e.button !== 0 || editing || fromHost) return;
    drag = { y: e.clientY, pulling: false, value, held: paramStore.stored(P.tempo, DEFAULT) };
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
      set(drag.value + steps * (e.shiftKey ? 0.1 : 1));
    } else if (takesBack(drag) && !fromHost && toSend(paramStore.sent(P.tempo), drag.held, paramStore.stored(P.tempo, DEFAULT))) paramStore.send(P.tempo, drag.held);
  }

  function onPointerUp(): void {
    drag = null;
  }

  function onWheel(e: WheelEvent): void {
    e.preventDefault();
    set(value + (e.deltaY < 0 ? 1 : -1) * (e.shiftKey ? 0.1 : 1));
  }

  function onKeyDown(e: KeyboardEvent): void {
    if (editing) return;
    const step = e.shiftKey ? 0.1 : 1;
    if (e.key === 'ArrowUp' || e.key === 'ArrowRight') set(value + step);
    else if (e.key === 'ArrowDown' || e.key === 'ArrowLeft') set(value - step);
    else if (e.key === 'PageUp') set(value + 10);
    else if (e.key === 'PageDown') set(value - 10);
    else if (e.key === 'Enter') startTyping();
    else return;
    e.preventDefault();
  }

  function startTyping(): void {
    if (fromHost || editing) return; // a double-click in the open field marks its number
    typed = shown;
    touched = false;
    editing = true;
  }

  function endTyping(keep: boolean): void {
    if (!editing) return;
    editing = false;
    if (keep && touched) set(parseFloat(typed.replace(',', '.')));
  }

  function focusInput(node: HTMLInputElement): void {
    node.focus();
    node.select();
  }
</script>

<!-- svelte-ignore a11y_no_noninteractive_tabindex -->
<div
  class="tempo"
  class:from-host={fromHost}
  bind:this={el}
  role="spinbutton"
  tabindex="0"
  aria-label="Tempo"
  data-step={0.1}
  aria-valuemin={MIN}
  aria-valuemax={MAX}
  aria-valuenow={value}
  aria-valuetext="{shown} beats a minute"
  aria-readonly={fromHost}
  title={fromClock
    ? 'The tempo of the MIDI clock that comes in. SYNC off gives it back to this field.'
    : fromHost
    ? 'The tempo of the host.'
    : 'Tempo. Drag up or down, turn the wheel or use the arrow keys (Shift: tenths); double-click to type.'}
  data-testid="field-tempo"
  data-param-id={P.tempo}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onpointercancel={onPointerUp}
  onwheel={onWheel}
  onkeydown={onKeyDown}
  ondblclick={startTyping}
>
  <span class="tempo-label">{fromClock ? 'CLK' : 'BPM'}</span>
  {#if editing}
    <input
      class="tempo-input"
      data-testid="field-tempo-typed"
      type="text"
      inputmode="decimal"
      aria-label="Tempo in beats a minute"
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
    <span class="tempo-value">{shown}</span>
  {/if}
</div>

<style>
  .tempo {
    display: flex;
    align-items: baseline;
    gap: 0.375rem;
    padding: 0 0.5rem 0 0;
    margin-right: 0.125rem;
    border-right: 1px solid var(--border-subtle);
    cursor: ns-resize;
    user-select: none;
    touch-action: none;
  }

  .tempo.from-host {
    cursor: default;
  }

  .tempo.from-host .tempo-value {
    color: var(--text-secondary);
  }

  .tempo:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 2px;
  }

  .tempo-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-master);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-master) 40%, transparent);
  }

  .tempo-value,
  .tempo-input {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.75rem;
    font-weight: 700;
    color: var(--text-primary);
    width: 2.75rem;
    text-align: right;
  }

  .tempo-input {
    background: var(--bg-recessed);
    border: 1px solid var(--color-master);
    border-radius: 3px;
    padding: 0 2px;
    outline: none;
  }
</style>
