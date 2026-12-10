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
    /**
     * 'log': equal turns of the knob are equal ratios of the value (rates,
     * frequencies). Needs min > 0. The value is not snapped to a grid.
     */
    scale?: 'linear' | 'log' | 'time';
    label: string;
    displayLabel?: string;
    /** One sentence after the value in the title: what the knob does and in which unit. */
    hint?: string;
    unit?: string;
    paramId: number;
    color?: string;
    defaultValue?: number;
    /** How the value reads (a note value, a count); the number otherwise. */
    format?: (value: number) => string;
  }

  let {
    value = $bindable(0),
    min = 0,
    max = 1,
    step: stepProp,
    scale = 'linear',
    label,
    displayLabel,
    hint = '',
    unit = '',
    paramId,
    color = 'var(--color-osc)',
    defaultValue,
    format,
  }: Props = $props();

  // label = unique aria-label for TestHarness (e.g. "LFO Rate")
  // displayLabel = short visible text (e.g. "Rate"). Falls back to label.
  const visibleLabel = $derived(displayLabel ?? label);

  const ARC_START = -135;
  const ARC_END = 135;
  const ARC_RANGE = ARC_END - ARC_START;
  const RADIUS = 18;
  const CIRCUMFERENCE = 2 * Math.PI * RADIUS;
  // Arc fraction: 270deg / 360deg = 0.75
  const ARC_LENGTH = CIRCUMFERENCE * 0.75;

  let knobEl: HTMLDivElement;
  let dragging = $state(false);
  let startY = $state(0);
  let startValue = $state(0);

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
  const logScale = $derived(scale === 'log' && min > 0 && max > min);
  // 'time': from 0 (off) on, short times fine and long ones coarse, as the
  // envelopes draw their times: value = knee ((1 + max/knee)^t - 1).
  const timeScale = $derived(scale === 'time' && min === 0 && max > 0);
  const TIME_KNEE = 0.01;

  /** Where a value sits on the travel of the knob, 0 to 1. */
  function toTravel(val: number): number {
    const inRange = Math.min(max, Math.max(min, val));
    if (logScale) return Math.log(inRange / min) / Math.log(max / min);
    if (timeScale) return Math.log(1 + inRange / TIME_KNEE) / Math.log(1 + max / TIME_KNEE);
    return (inRange - min) / (max - min);
  }

  let homeAt = $derived(home === undefined ? undefined : toTravel(home));

  /** The value at a point of the travel; at the default's point exactly the default. */
  function fromTravel(travel: number): number {
    if (home !== undefined && travel === homeAt) return home;
    const t = Math.min(1, Math.max(0, travel));
    if (logScale) return min * Math.pow(max / min, t);
    if (timeScale) return TIME_KNEE * (Math.pow(1 + max / TIME_KNEE, t) - 1);
    return min + t * (max - min);
  }

  let normalized = $derived(toTravel(value));
  let rotation = $derived(ARC_START + normalized * ARC_RANGE);
  let ringOffset = $derived(ARC_LENGTH - normalized * ARC_LENGTH);

  let displayValue = $derived.by(() => {
    if (format) return format(value);
    // A value that runs over decades needs its digits where it is small.
    if (logScale) return value < 1 ? value.toFixed(2) : value < 10 ? value.toFixed(1) : Math.round(value).toString();
    if (max - min >= 10) return Math.round(value).toString();
    if (max - min >= 1) return value.toFixed(1);
    return value.toFixed(2);
  });

  function clamp(val: number): number {
    // A logarithmic knob has no grid: its steps are ratios.
    if (logScale || timeScale) return Math.min(max, Math.max(min, val));
    return held(val, min, max, step);
  }

  function updateValue(newValue: number): void {
    value = clamp(newValue);
    paramStore.send(paramId, value);
  }

  function onPointerDown(e: PointerEvent): void {
    if (e.button !== 0) return;
    if (armLearn(e)) return;
    dragging = true;
    // The move begins: a plugin's host groups its values (#524 AC-2).
    paramStore.gesture(paramId, true);
    startY = e.clientY;
    startValue = value;
    // A pointer that is no real one (the test harness's) cannot be captured.
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      /* the moves still come to this control */
    }
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    const sensitivity = e.shiftKey ? 0.1 : 1;
    // 200px drag = full travel
    const pixel = sensitivity / 200;
    updateValue(fromTravel(notched(toTravel(startValue) + (startY - e.clientY) * pixel, homeAt, pixel)));
  }

  function onPointerUp(): void {
    // Also when the pointer is lost (lostpointercapture): a begun move ends.
    if (dragging) paramStore.gesture(paramId, false);
    dragging = false;
  }

  function onDblClick(): void {
    if (home !== undefined) updateValue(home);
  }

  // Test Harness: allow programmatic value setting via CustomEvent
  $effect(() => {
    if (!knobEl) return;
    const handler = (e: Event) => {
      const val = (e as CustomEvent<number>).detail;
      if (typeof val !== 'number') return;
      updateValue(val);
      e.preventDefault(); // taken
    };
    knobEl.addEventListener('testsetvalue', handler);
    return () => knobEl.removeEventListener('testsetvalue', handler);
  });

  function onWheel(e: WheelEvent): void {
    e.preventDefault();
    const direction = e.deltaY < 0 ? 1 : -1;
    updateValue(stepped(direction));
  }

  /** The value `steps` steps on: steps of the grid, or hundredths of the travel. */
  function stepped(steps: number): number {
    if (logScale || timeScale || step <= 0) return fromTravel(nudged(toTravel(value), steps, homeAt));
    return value + steps * step;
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
  bind:this={knobEl}
  class="knob"
  data-testid="knob-{slugify(label)}"
  data-param-id={paramId}
  data-step={logScale || timeScale ? 0 : step}
  class:midi-learn={learning}
  class:midi-mapped={mapped}
  class:learn-armed={midiMappingStore.learnMode}
  role="slider"
  tabindex="0"
  aria-label={label}
  aria-valuenow={value}
  aria-valuemin={min}
  aria-valuemax={max}
  aria-valuetext="{displayValue}{unit ? ` ${unit}` : ''}"
  onpointerdown={onPointerDown}
  onpointermove={onPointerMove}
  onpointerup={onPointerUp}
  onlostpointercapture={onPointerUp}
  ondblclick={onDblClick}
  onwheel={onWheel}
  onkeydown={onKeyDown}
  style:--knob-color={color}
>
  <div class="knob-visual" title="{visibleLabel}: {displayValue}{unit ? ` ${unit}` : ''}{hint ? `. ${hint}` : ''}">
    <svg class="knob-ring" viewBox="0 0 48 48" aria-hidden="true">
      <!-- Track (background arc) -->
      <circle
        class="knob-track"
        cx="24"
        cy="24"
        r={RADIUS}
        fill="none"
        stroke="var(--bg-elevated)"
        stroke-width="3"
        stroke-dasharray="{ARC_LENGTH} {CIRCUMFERENCE}"
        stroke-dashoffset="0"
        stroke-linecap="round"
        transform="rotate(135, 24, 24)"
      />
      <!-- Value arc -->
      <circle
        class="knob-value"
        cx="24"
        cy="24"
        r={RADIUS}
        fill="none"
        stroke={color}
        stroke-width="3"
        stroke-dasharray="{ARC_LENGTH} {CIRCUMFERENCE}"
        stroke-dashoffset={ringOffset}
        stroke-linecap="round"
        transform="rotate(135, 24, 24)"
      />
    </svg>

    <div class="knob-body" style:transform="rotate({rotation}deg)">
      <div class="knob-indicator"></div>
    </div>
  </div>

  <span class="knob-label" data-testid="knob-label-{slugify(label)}" data-test-text>{visibleLabel}</span>
</div>

<style>
/* ══ KNOB ══════════════════════════════════════════════════
 * WAS: Universeller Dreh-Knob mit SVG-Ring und Label
 * STIL: .knob, .knob-visual, .knob-label
 * FIXIERT: Knob-Größe (44x44px), Label darunter
 * BODY: Wert (aria-valuenow), data-param-id
 * ══════════════════════════════════════════════════════════ */
  .knob {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 0.2rem;
    width: 3.5rem;
    cursor: grab;
    touch-action: none;
    user-select: none;
    outline: none;
  }

  .knob:active {
    cursor: grabbing;
  }

  .knob:focus-visible .knob-body {
    box-shadow:
      inset 0 -2px 6px rgba(0, 0, 0, 0.6),
      inset 0 1px 3px rgba(255, 255, 255, 0.05),
      0 0 0 2px var(--knob-color),
      0 0 12px color-mix(in srgb, var(--knob-color) 30%, transparent);
  }

  .knob-visual {
    position: relative;
    width: 2.75rem;
    height: 2.75rem;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .knob-ring {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    pointer-events: none;
  }

  .knob-value {
    filter: drop-shadow(0 0 4px var(--knob-color));
    transition: stroke-dashoffset 0.05s ease-out;
  }

  .knob-body {
    position: relative;
    width: 2rem;
    height: 2rem;
    border-radius: 50%;
    background:
      radial-gradient(circle at 40% 35%, #3a3a42 0%, #28282e 50%, #1a1a1f 100%);
    box-shadow:
      inset 0 -1px 4px rgba(0, 0, 0, 0.6),
      inset 0 1px 2px rgba(255, 255, 255, 0.04),
      0 2px 6px rgba(0, 0, 0, 0.6),
      0 0 1px rgba(255, 255, 255, 0.05);
    transition: transform 0.05s ease-out;
  }

  .knob-indicator {
    position: absolute;
    top: 3px;
    left: 50%;
    width: 2px;
    height: 0.4rem;
    margin-left: -1px;
    border-radius: 1px;
    background: var(--knob-color);
    box-shadow: 0 0 6px var(--knob-color);
  }

  .knob-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 500;
    color: var(--text-secondary);
    letter-spacing: 0.08em;
    text-transform: uppercase;
    white-space: nowrap;
  }

  /* The LEARN mode is on: every control can be clicked to learn it. */
  .knob.learn-armed .knob-body {
    outline: 1px dashed rgba(255, 102, 0, 0.7);
    outline-offset: 2px;
    cursor: crosshair;
  }

  .knob.midi-learn .knob-body {
    box-shadow:
      inset 0 -1px 4px rgba(0, 0, 0, 0.6),
      inset 0 1px 2px rgba(255, 255, 255, 0.04),
      0 0 0 2px #ff6600,
      0 0 12px rgba(255, 102, 0, 0.4);
    animation: midi-pulse 0.8s ease-in-out infinite alternate;
  }

  .knob.midi-mapped .knob-body {
    box-shadow:
      inset 0 -1px 4px rgba(0, 0, 0, 0.6),
      inset 0 1px 2px rgba(255, 255, 255, 0.04),
      0 0 0 1px rgba(0, 200, 120, 0.4),
      0 0 6px rgba(0, 200, 120, 0.15);
  }

  @keyframes midi-pulse {
    from { box-shadow: inset 0 -1px 4px rgba(0,0,0,0.6), 0 0 0 2px #ff6600, 0 0 8px rgba(255,102,0,0.3); }
    to { box-shadow: inset 0 -1px 4px rgba(0,0,0,0.6), 0 0 0 2px #ff8833, 0 0 16px rgba(255,102,0,0.5); }
  }
</style>
