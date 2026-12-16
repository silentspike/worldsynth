<script lang="ts">
  import { paramStore } from '$lib/stores/params.svelte';
  import { SPEC, LAYER_STRIDE } from '$lib/params/engine';
  import { midiMappingStore } from '$lib/stores/midi-mapping.svelte';
  import { slugify } from '$lib/utils/testid';
  import { held, notched, nudged } from '$lib/utils/travel';

  interface Props {
    value?: number;
    min?: number;
    max?: number;
    step?: number;
    label: string;
    unit?: string;
    paramId: number;
    color?: string;
    defaultValue?: number;
    vertical?: boolean;
    /** Text for the value when it is not the number itself (e.g. a linear gain shown in dB). */
    format?: (value: number) => string;
    /** The way of the slider when it is not a straight line from min to max: position (0 to 1) to value and back. */
    taper?: { toValue: (position: number) => number; toPosition: (value: number) => number };
    /** A value that gets a mark on the track (the unity of a volume, the middle of a balance). */
    mark?: number;
    /** The value the fill starts at: the middle of a balance, so that it shows the side and how far. From min when not given. */
    fillFrom?: number;
  }

  let {
    value = $bindable(0),
    min = 0,
    max = 1,
    step: stepProp,
    label,
    unit = '',
    paramId,
    color = 'var(--color-osc)',
    defaultValue,
    vertical = false,
    format,
    taper,
    mark,
    fillFrom,
  }: Props = $props();

  let sliderEl: HTMLDivElement;
  let dragging = $state(false);
  let trackEl: HTMLDivElement | undefined = $state();

  let learning = $derived(midiMappingStore.isLearning(paramId));
  let mapped = $derived(midiMappingStore.isMapped(paramId));

  // Sync value from paramStore (MIDI CC mapping writes there)
  let storeValue = $derived(paramStore.get(paramId));
  $effect(() => {
    if (!dragging && storeValue !== value) {
      value = storeValue;
    }
  });

  // The grid: the control's own, or the parameter's. Most run without steps (0), and their control does too: a hundredth
  // of the range stood here, and a detune of 7 ct or a gain of 1 dB could not be set at all.
  let step = $derived(stepProp ?? SPEC[paramId % LAYER_STRIDE]?.step ?? 0);
  // Where a double click goes and a drag has its notch: the engine's default (param.zig spec()), where the parameter has
  // one. The defaults written at the controls had drifted from it (cutoff 8000 against 1000, sub level 0.5 against 0);
  // `defaultValue` is for a control without a spec.
  let home = $derived.by(() => {
    const reset = SPEC[paramId % LAYER_STRIDE]?.default ?? defaultValue;
    return reset === undefined ? undefined : Math.max(min, Math.min(max, reset));
  });

  /** Where a value sits on the way of the slider, 0 to 1. */
  function positionOf(val: number): number {
    return Math.min(1, Math.max(0, taper ? taper.toPosition(val) : (val - min) / (max - min)));
  }
  let homeAt = $derived(home === undefined ? undefined : positionOf(home));

  /** The value at a point of the way; at the default's point exactly the default. */
  function valueAt(position: number): number {
    if (home !== undefined && position === homeAt) return home;
    return taper ? taper.toValue(position) : min + position * (max - min);
  }

  let normalized = $derived(positionOf(value));

  let markAt = $derived(
    mark === undefined ? undefined : Math.min(1, Math.max(0, taper ? taper.toPosition(mark) : (mark - min) / (max - min))),
  );

  // The fill runs from fillFrom to the value, on whichever side it is.
  let fillStart = $derived(
    fillFrom === undefined ? 0 : Math.min(1, Math.max(0, taper ? taper.toPosition(fillFrom) : (fillFrom - min) / (max - min))),
  );
  let fillLow = $derived(Math.min(fillStart, normalized));
  let fillSize = $derived(Math.abs(normalized - fillStart));

  let displayValue = $derived.by(() => {
    if (format) return format(value);
    if (max - min >= 10) return Math.round(value).toString();
    if (max - min >= 1) return value.toFixed(1);
    return value.toFixed(2);
  });

  function clamp(val: number): number {
    // On a tapered way the steps are steps of the way, not of the value.
    if (taper) return Math.min(max, Math.max(min, val));
    return held(val, min, max, step);
  }

  /** The value a number of steps along the way from where the slider stands. */
  function stepped(count: number): number {
    if (!taper && step > 0) return value + count * step;
    return valueAt(nudged(positionOf(value), count, homeAt));
  }

  // Test Harness: allow programmatic value setting
  $effect(() => {
    if (!sliderEl) return;
    const handler = (e: Event) => {
      const val = (e as CustomEvent<number>).detail;
      if (typeof val !== 'number') return;
      updateValue(val);
      e.preventDefault(); // taken
    };
    sliderEl.addEventListener('testsetvalue', handler);
    return () => sliderEl.removeEventListener('testsetvalue', handler);
  });

  function updateValue(newValue: number): void {
    value = clamp(newValue);
    paramStore.send(paramId, value);
  }

  function valueFromPointer(e: PointerEvent): number {
    if (!trackEl) return value;
    const rect = trackEl.getBoundingClientRect();
    let ratio: number;
    if (vertical) {
      ratio = 1 - (e.clientY - rect.top) / rect.height;
    } else {
      ratio = (e.clientX - rect.left) / rect.width;
    }
    ratio = Math.max(0, Math.min(1, ratio));
    return valueAt(notched(ratio, homeAt, 1 / Math.max(1, vertical ? rect.height : rect.width)));
  }

  function onPointerDown(e: PointerEvent): void {
    if (e.button !== 0) return;
    if (armLearn(e)) return;
    dragging = true;
    // The move begins: a plugin's host groups its values (#524 AC-2).
    paramStore.gesture(paramId, true);
    // A pointer that is no real one (the test harness's) cannot be captured.
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      /* the moves still come to this control */
    }
    updateValue(valueFromPointer(e));
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    updateValue(valueFromPointer(e));
  }

  function onPointerUp(): void {
    // Also when the pointer is lost (lostpointercapture): a begun move ends.
    if (dragging) paramStore.gesture(paramId, false);
    dragging = false;
  }

  function onDblClick(): void {
    if (home !== undefined) updateValue(home);
  }

  // MIDI Learn is the LEARN mode of the header (#540): with it on, a click
  // or Enter on the control asks the engine to learn this parameter (a
  // right click did, which nobody sees). The gesture is not a change then.
  function armLearn(e: Event): boolean {
    if (!midiMappingStore.learnMode) return false;
    e.preventDefault();
    e.stopPropagation();
    midiMappingStore.arm(paramId, min, max);
    return true;
  }

  function onKeyDown(e: KeyboardEvent): void {
    if ((e.key === 'Enter' || e.key === ' ') && armLearn(e)) return;
    switch (e.key) {
      case 'ArrowUp':
      case 'ArrowRight':
        e.preventDefault();
        updateValue(stepped(1));
        break;
      case 'ArrowDown':
      case 'ArrowLeft':
        e.preventDefault();
        updateValue(stepped(-1));
        break;
      case 'PageUp':
        e.preventDefault();
        updateValue(stepped(10));
        break;
      case 'PageDown':
        e.preventDefault();
        updateValue(stepped(-10));
        break;
      case 'Home':
        e.preventDefault();
        updateValue(min);
        break;
      case 'End':
        e.preventDefault();
        updateValue(max);
        break;
    }
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
  bind:this={sliderEl}
  class="slider"
  data-testid="slider-{slugify(label)}"
  data-param-id={paramId}
  class:vertical
  class:midi-learn={learning}
  class:midi-mapped={mapped}
  class:learn-armed={midiMappingStore.learnMode}
  role="slider"
  tabindex="0"
  aria-label={label}
  aria-valuenow={value}
  data-step={taper ? 0 : step}
  aria-valuemin={min}
  aria-valuemax={max}
  aria-valuetext="{displayValue}{unit ? ` ${unit}` : ''}"
  aria-orientation={vertical ? 'vertical' : 'horizontal'}
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onlostpointercapture={onPointerUp}
  ondblclick={onDblClick}
  onkeydown={onKeyDown}
  style:--slider-color={color}
>
  <div class="slider-track" bind:this={trackEl}>
    {#if markAt !== undefined}
      <div class="slider-mark" style={vertical ? `bottom:${markAt * 100}%` : `left:${markAt * 100}%`}></div>
    {/if}
    <div
      class="slider-fill"
      style={vertical
        ? `bottom:${fillLow * 100}%;height:${fillSize * 100}%`
        : `left:${fillLow * 100}%;width:${fillSize * 100}%`}
    ></div>
    <div
      class="slider-thumb"
      style={vertical ? `bottom:${normalized * 100}%` : `left:${normalized * 100}%`}
    ></div>
  </div>
  <span class="slider-label">{label}</span>
</div>

<style>
/* ══ SLIDER ════════════════════════════════════════════════
 * WAS: Universeller Horizontal/Vertikal-Slider
 * STIL: .slider, .slider-track, .slider-thumb
 * FIXIERT: Slider-Größe vom Parent bestimmt
 * BODY: Wert (aria-valuenow)
 * ══════════════════════════════════════════════════════════ */
  .slider {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 0.2rem;
    cursor: grab;
    touch-action: none;
    user-select: none;
    outline: none;
  }

  .slider:active {
    cursor: grabbing;
  }

  .slider:focus-visible .slider-thumb {
    box-shadow:
      0 0 0 2px var(--slider-color),
      0 0 10px color-mix(in srgb, var(--slider-color) 30%, transparent);
  }

  .slider-track {
    position: relative;
    background: var(--bg-recessed);
    border-radius: 3px;
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.4);
  }

  .slider:not(.vertical) .slider-track {
    width: 5rem;
    height: 0.25rem;
  }

  .slider.vertical .slider-track {
    width: 0.25rem;
    height: 5rem;
  }

  .slider-fill {
    position: absolute;
    background: var(--slider-color);
    border-radius: 3px;
    box-shadow: 0 0 6px color-mix(in srgb, var(--slider-color) 40%, transparent);
  }

  .slider:not(.vertical) .slider-fill {
    top: 0;
    height: 100%;
  }

  .slider.vertical .slider-fill {
    left: 0;
    width: 100%;
  }

  .slider-thumb {
    position: absolute;
    width: 0.75rem;
    height: 0.75rem;
    border-radius: 50%;
    background:
      radial-gradient(circle at 40% 35%, #44444a 0%, #2a2a30 100%);
    box-shadow:
      0 1px 4px rgba(0, 0, 0, 0.6),
      0 0 1px rgba(255, 255, 255, 0.05);
    transform: translate(-50%, -50%);
  }

  .slider:not(.vertical) .slider-thumb {
    top: 50%;
  }

  .slider.vertical .slider-thumb {
    left: 50%;
    transform: translate(-50%, 50%);
  }

  /* A mark on the way: where the value named by `mark` stands. */
  .slider-mark {
    position: absolute;
    background: var(--text-secondary);
    opacity: 0.8;
    pointer-events: none;
  }

  .slider:not(.vertical) .slider-mark {
    width: 1px;
    height: 0.625rem;
    top: 50%;
    transform: translate(-50%, -50%);
  }

  .slider.vertical .slider-mark {
    height: 1px;
    width: 0.625rem;
    left: 50%;
    transform: translate(-50%, 50%);
  }

  .slider-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 500;
    color: var(--text-secondary);
    letter-spacing: 0.08em;
    text-transform: uppercase;
    white-space: nowrap;
  }

  .slider.learn-armed .slider-track {
    outline: 1px dashed rgba(255, 102, 0, 0.7);
    outline-offset: 2px;
    cursor: crosshair;
  }

  .slider.midi-learn .slider-track {
    box-shadow:
      inset 0 1px 3px rgba(0, 0, 0, 0.4),
      0 0 0 2px #ff6600,
      0 0 10px rgba(255, 102, 0, 0.4);
    animation: midi-pulse 0.8s ease-in-out infinite alternate;
  }

  .slider.midi-mapped .slider-track {
    box-shadow:
      inset 0 1px 3px rgba(0, 0, 0, 0.4),
      0 0 0 1px rgba(0, 200, 120, 0.4),
      0 0 6px rgba(0, 200, 120, 0.15);
  }

  @keyframes midi-pulse {
    from { box-shadow: inset 0 1px 3px rgba(0,0,0,0.4), 0 0 0 2px #ff6600, 0 0 6px rgba(255,102,0,0.3); }
    to { box-shadow: inset 0 1px 3px rgba(0,0,0,0.4), 0 0 0 2px #ff8833, 0 0 14px rgba(255,102,0,0.5); }
  }
</style>
