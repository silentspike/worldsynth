// What a parameter stood at before it went to zero, by its engine number: an
// effect is off while its mix is zero, and its switch has to bring back the
// mix it had. Each layer has effects of its own, so each has its own value.
//
// The engine keeps it for all windows (last_mix.zig): what goes off here is
// told to it, and what it knows comes back after every whole state, so ON
// brings the mix back after a reload and in another window too.
//
// A module without imports: the parameter store, the undo store, the bridge
// and the effect cards all use it.

/** Closer to zero than this an effect is off. */
export const ON_ABOVE = 0.001;

const last = new Map<number, number>();
let stepping = false;
let tell: (id: number, value: number) => void = () => {};

/** `listener` hears of every value that is kept here because it went to zero in this window. */
export function onSwitchedOff(listener: (id: number, value: number) => void): void {
  tell = listener;
}

/** All the engine knows (its message `last_mix`): what it does not name is not known. */
export function receiveLastOn(ids: ArrayLike<number>, values: ArrayLike<number>): void {
  last.clear();
  for (let i = 0; i < ids.length; i++) last.set(ids[i], values[i]);
}

export const isOn = (value: number): boolean => Math.abs(value) > ON_ABOVE;

/** The value `id` had before it was switched off; undefined: not known. */
export const lastOn = (id: number): number | undefined => last.get(id);

/** `id` goes to zero by its switch. */
export function switchedOff(id: number, value: number): void {
  last.set(id, value);
  tell(id, value);
}

/** Another sound is loaded: what its effects stood at is not known. */
export function forgetLastOn(): void {
  last.clear();
  stepping = false;
}

/** This window steps through the history. Over an edit the value follows: what
 *  the engine reports then are the ends of steps, not a fade that passes by.
 *  So a mix that was turned up from zero and taken back is brought back by ON:
 *  the last one that was heard. Over INIT, a preset or a scene it is another
 *  sound. Until this window sends a value again (historyLeft). */
export function historyStep(kind: string | undefined): void {
  if (kind === 'edit') stepping = true;
  else forgetLastOn();
}

/** This window sent a value: what the engine reports from here on is not the history. */
export function historyLeft(): void {
  stepping = false;
}

/** The engine reports `after` for `id`. */
export function reported(id: number, before: number | undefined, after: number): void {
  if (stepping && before !== undefined && isOn(before) && !isOn(after)) switchedOff(id, before);
}
