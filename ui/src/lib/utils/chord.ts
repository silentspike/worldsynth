/** A key and the five notes the engine can play above it. */
export const CHORD_NOTES = 6;

/** The notes learned so far with one more. Each key counts as the key it is: an octave higher is another note (a ninth is not a second). */
export function learned(notes: readonly number[], note: number): number[] {
  if (notes.includes(note) || notes.length >= CHORD_NOTES) return [...notes];
  return [...notes, note].sort((a, b) => a - b);
}

/** The semitones of a chord above its lowest note, which is the key that plays it. */
export function intervalsOf(notes: readonly number[]): number[] {
  return notes.map((note) => note - notes[0]);
}

/** What ON plays when no chord was chosen yet. */
export const FIRST_CHORD: readonly number[] = [0, 4, 7];

/**
 * The chord a key plays, as the memory shows it: the key and the notes added to it.
 *
 * `added` is what the engine holds, 0 for a note that is not there. With none
 * the memory offers the first chord while it is off, and plays the key alone
 * while it is on.
 */
export function chordShown(added: readonly number[], on: boolean): readonly number[] {
  const chosen = added.filter((i) => i !== 0);
  return on || chosen.length > 0 ? [0, ...chosen] : FIRST_CHORD;
}
