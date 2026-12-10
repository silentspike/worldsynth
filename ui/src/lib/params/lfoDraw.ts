import { paramStore } from '$lib/stores/params.svelte';
import { LFO_DRAW_RAW_BASE } from '$lib/params/raw';

/**
 * The drawn table of LFO 1, one for both drawing surfaces (#539): the LFO
 * section and the large canvas of the modulation panel kept a copy each
 * and wrote all 64 points (the large one with every move of the mouse, 65
 * messages), so each overwrote the other. Both read it from the store now
 * and send only the points that change.
 */
export const DRAW_POINTS = 64;

/** The parameters of the table, as the controls that set all of it name them (data-param-id). */
export const DRAW_PARAMS = Array.from({ length: DRAW_POINTS }, (_, i) => LFO_DRAW_RAW_BASE + i).join(' ');

/** The shapes of the buttons over both drawing surfaces. */
export const DRAW_SHAPES = {
  clear: Array.from({ length: DRAW_POINTS }, () => 0),
  sine: Array.from({ length: DRAW_POINTS }, (_, i) => Math.sin((i / DRAW_POINTS) * Math.PI * 2)),
  saw: Array.from({ length: DRAW_POINTS }, (_, i) => 1 - i / (DRAW_POINTS / 2)),
} as const;

/** The table as the engine has it (the store's values). */
export function drawTable(): number[] {
  return Array.from({ length: DRAW_POINTS }, (_, i) => paramStore.stored(LFO_DRAW_RAW_BASE + i, 0));
}

function clampPoint(value: number): number {
  return Math.max(-1, Math.min(1, value));
}

/** One point, sent if it changes. */
export function setDrawPoint(index: number, value: number): void {
  if (index < 0 || index >= DRAW_POINTS) return;
  const v = clampPoint(value);
  if (paramStore.stored(LFO_DRAW_RAW_BASE + index, NaN) !== v) paramStore.send(LFO_DRAW_RAW_BASE + index, v);
}

/** A stroke from one point to the next: the points between are drawn too. */
export function drawStroke(fromIndex: number | null, toIndex: number, value: number): void {
  if (fromIndex === null || fromIndex === toIndex) {
    setDrawPoint(toIndex, value);
    return;
  }
  const fromValue = paramStore.stored(LFO_DRAW_RAW_BASE + fromIndex, value);
  const steps = Math.abs(toIndex - fromIndex);
  const dir = toIndex > fromIndex ? 1 : -1;
  for (let k = 1; k <= steps; k++) setDrawPoint(fromIndex + k * dir, fromValue + ((value - fromValue) * k) / steps);
}

/** A whole table (a preset, clear): the changed points are sent. */
export function setDrawTable(values: readonly number[]): void {
  for (let i = 0; i < DRAW_POINTS; i++) setDrawPoint(i, values[i] ?? 0);
}

/** Point from a pointer over a surface: index 0..63 and value -1..1. */
export function pointAt(e: PointerEvent, el: Element): { index: number; value: number } {
  const rect = el.getBoundingClientRect();
  const x = (e.clientX - rect.left) / rect.width;
  const y = (e.clientY - rect.top) / rect.height;
  return { index: Math.min(DRAW_POINTS - 1, Math.max(0, Math.floor(x * DRAW_POINTS))), value: clampPoint(-(y * 2 - 1)) };
}
