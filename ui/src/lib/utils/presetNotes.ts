// What the preset browser says about the sound files of a preset.

interface Missing { layer: number; osc: number; name: string }

function missingOf(v: unknown): Missing[] {
  if (!Array.isArray(v)) return [];
  return v.filter((m): m is Missing => typeof m?.name === 'string' && Number.isInteger(m.layer) && Number.isInteger(m.osc));
}

/** After a load (`preset_current`): what of it does not sound as it was made; "" when all does. */
export function loadNote(issues: unknown, missingSamples: unknown): string {
  const missing = missingOf(missingSamples);
  const notes = missing.length === 0 ? [] : [
    `sound file missing: ${missing.map((m) => `${m.name} (layer ${'ABCD'[m.layer] ?? m.layer + 1}, oscillator ${m.osc + 1})`).join(', ')}; without it that oscillator is silent`,
  ];
  const others = (Number(issues) || 0) - missing.length;
  if (others > 0) notes.push(`${others} values of the preset were not taken as they stand (outside their range or unknown to this build)`);
  return notes.join('; ');
}

/** The name of a loaded sound that is in no list: a project of the plugin's host has none, and is called what it is. */
export function shownName(ref: string): string {
  return ref || 'Project';
}

/** After a save: whether it plays whole on another machine; "" when it does. */
export function outsideNote(outside: unknown): string {
  const n = Number(outside) || 0;
  if (n <= 0) return '';
  return `saved, but ${n === 1 ? 'a sound file of it lies' : `${n} sound files of it lie`} outside the preset folder: on another machine it plays without ${n === 1 ? 'it' : 'them'} (files in the folder's "samples" are kept by name)`;
}
