// Who is told of the values this UI sends (#540): the undo history and the
// mark of a changed preset. A module without imports of its own: the stores
// that listen (undo) and the one that tells (params) import each other
// through the bridge, and a list kept in params was not there yet when undo
// registered at load (the app did not start).

/** Told of every value this UI sends (not of values the engine reports). */
export type ChangeListener = (id: number, before: number | undefined, after: number) => void;

const listeners: ChangeListener[] = [];

export function onUserChange(listener: ChangeListener): () => void {
  listeners.push(listener);
  return () => {
    const at = listeners.indexOf(listener);
    if (at >= 0) listeners.splice(at, 1);
  };
}

export function toldChange(id: number, before: number | undefined, after: number): void {
  if (before === after) return;
  for (const listener of listeners) listener(id, before, after);
}

// ── Objects that are not parameters (#540): the MSEG shapes and the
// sequencer's patterns. A change is told with its key, the value before
// and after; a source gives every object it holds (for a whole-state
// checkpoint) and puts one back (undo, redo).

export type ObjectListener = (key: string, before: unknown, after: unknown) => void;

export interface ObjectSource {
  /** Every object of the source by key, as snapshots. */
  all(): Record<string, unknown>;
  /** Puts back an object of the source; false: the key is not one of its. */
  apply(key: string, value: unknown): boolean;
}

const objectListeners: ObjectListener[] = [];
const objectSources: ObjectSource[] = [];

export function onUserObjectChange(listener: ObjectListener): () => void {
  objectListeners.push(listener);
  return () => {
    const at = objectListeners.indexOf(listener);
    if (at >= 0) objectListeners.splice(at, 1);
  };
}

export function toldObjectChange(key: string, before: unknown, after: unknown): void {
  for (const listener of objectListeners) listener(key, before, after);
}

export function registerObjectSource(source: ObjectSource): void {
  objectSources.push(source);
}

/** Every object of every source. */
export function allObjects(): Record<string, unknown> {
  const all: Record<string, unknown> = {};
  for (const source of objectSources) Object.assign(all, source.all());
  return all;
}

export function applyObject(key: string, value: unknown): void {
  for (const source of objectSources) if (source.apply(key, value)) return;
}
