/** A row of bars that is drawn on with the pointer: which bar, and how tall. */
export interface BarAt {
  index: number;
  /** 0 the foot of the row, 1 its top. */
  size: number;
}

/**
 * The bar under the pointer, and the size that puts its top there. `field` is
 * the room of the bars alone: counted with a headline above them or numbers
 * below, a bar does not stand where the pointer is. The last pixel at either
 * end is the end itself, or no hand would turn a bar off.
 */
export function barAt(e: { clientX: number; clientY: number }, field: { left: number; top: number; width: number; height: number }, count: number): BarAt {
  const index = Math.floor(((e.clientX - field.left) / field.width) * count);
  const size = 1 - (e.clientY - field.top) / field.height;
  const pixel = 1 / field.height;
  return {
    index: Math.max(0, Math.min(count - 1, index)),
    size: size < pixel ? 0 : size > 1 - pixel ? 1 : size,
  };
}

/** The partial of a bar of this size. Off is 0 and never -0, which has no direction to read back. */
export function swinging(size: number, turned: boolean): number {
  return size === 0 ? 0 : turned ? -size : size;
}

/** The bars a stroke passes from one place to the next: a quick hand skips none. Without the one it started from. */
export function stroke(from: BarAt | null, to: BarAt): BarAt[] {
  if (from === null || from.index === to.index) return [to];
  const steps = Math.abs(to.index - from.index);
  const way = Math.sign(to.index - from.index);
  return Array.from({ length: steps }, (_, s) => ({
    index: from.index + way * (s + 1),
    size: s + 1 === steps ? to.size : from.size + ((to.size - from.size) * (s + 1)) / steps,
  }));
}
