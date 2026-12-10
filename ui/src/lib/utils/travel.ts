// How a knob or a slider moves: its grid, and the notch it has while it is dragged.

/** A value held to its range, and to the control's grid; `grid` 0: the parameter runs without steps, and so does its control. */
export function held(value: number, min: number, max: number, grid: number): number {
  const on = grid > 0 ? Math.round((value - min) / grid) * grid + min : value;
  return Math.min(max, Math.max(min, on));
}

/**
 * Where a drag stands, with the pixel next to `home` (the default) standing
 * exactly on it. A control without a grid would else pass the middle of a
 * balance or a detune of nothing, a fraction of a pixel beside it.
 */
export function notched(position: number, home: number | undefined, pixel: number): number {
  return home !== undefined && Math.abs(position - home) <= pixel / 2 ? home : position;
}

/**
 * Where `count` steps of a hundredth of the travel lead. Steps there and back
 * leave a rest of 1e-17 or so; beside the default that rest is taken off, or a
 * balance back in its middle would read -0.0.
 */
export function nudged(position: number, count: number, home: number | undefined): number {
  return notched(Math.min(1, Math.max(0, position + count / 100)), home, 1e-9);
}
