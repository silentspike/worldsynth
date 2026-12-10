// Names of MIDI keys (60 is C4) and back.

export const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'] as const;

/** MIDI note 60 is C4. */
export function noteName(note: number): string {
  const n = Math.round(note);
  return `${NOTE_NAMES[((n % 12) + 12) % 12]}${Math.floor(n / 12) - 1}`;
}

/** A note name (C4, F#2, Bb-1) or a number; NaN for anything else. */
export function parseNote(text: string): number {
  const asNumber = Number(text);
  if (text !== '' && Number.isFinite(asNumber)) return asNumber;
  const m = /^([A-Ga-g])([#b]?)(-?\d+)$/.exec(text.trim());
  if (!m) return NaN;
  const base = NOTE_NAMES.indexOf(m[1].toUpperCase() as (typeof NOTE_NAMES)[number]);
  const shift = m[2] === '#' ? 1 : m[2] === 'b' ? -1 : 0;
  return (parseInt(m[3], 10) + 1) * 12 + base + shift;
}

/** Whether a key is a black one. */
export function isBlackKey(note: number): boolean {
  return [1, 3, 6, 8, 10].includes(((note % 12) + 12) % 12);
}
