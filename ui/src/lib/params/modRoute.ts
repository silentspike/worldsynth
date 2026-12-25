import { MOD_MATRIX_BASE, MOD_MATRIX_SLOT_STRIDE } from './engine.ts';

// Where a route of the modulation matrix stands. A slot is three numbers:
// source, target, amount. Any slot can hold any route, so one is looked for,
// never counted on.

/** An amount this small moves nothing: the engine leaves the slot out. */
const NO_AMOUNT = 0.001;

/** Reads a number of the matrix, `fallback` where none is known yet. */
type Read = (param: number, fallback: number) => number;

export function slotParam(slot: number, field: number): number {
  return MOD_MATRIX_BASE + slot * MOD_MATRIX_SLOT_STRIDE + field;
}

/** Every slot that routes `source` to `target`. */
export function slotsOfRoute(read: Read, slots: number, source: number, target: number): number[] {
  return Array.from({ length: slots }, (_, slot) => slot).filter((slot) =>
    Math.round(read(slotParam(slot, 0), -1)) === source
      && Math.round(read(slotParam(slot, 1), -1)) === target
      && Math.abs(read(slotParam(slot, 2), 0)) > NO_AMOUNT);
}

/** The first slot without an amount; -1 when the matrix is full. */
export function firstFreeSlot(read: Read, slots: number): number {
  return Array.from({ length: slots }, (_, slot) => slot).findIndex((slot) => Math.abs(read(slotParam(slot, 2), 0)) <= NO_AMOUNT);
}

/** What a switch of a route writes, as [number, value]: off in every slot that
 *  holds the route, or on with `amount` in the first free one. None when the
 *  matrix is full. */
export function toggleRoute(read: Read, slots: number, source: number, target: number, amount: number): [number, number][] {
  const held = slotsOfRoute(read, slots, source, target);
  const write = (slot: number, values: number[]) => values.map((value, field): [number, number] => [slotParam(slot, field), value]);
  if (held.length > 0) return held.flatMap((slot) => write(slot, [-1, target, 0]));
  const free = firstFreeSlot(read, slots);
  return free < 0 ? [] : write(free, [source, target, amount]);
}
