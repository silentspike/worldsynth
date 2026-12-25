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
