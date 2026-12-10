// The alias risk of the quality meter: how much of what plays folds
// back, looked up in what was measured (audio_ears/suites/alias_map.py,
// ui/src/lib/data/alias-map.json), never guessed. A tier changes two stages
// (src/dsp/quality.zig): the wave warps of oscillator 1 and the distortion
// effect. For each active stage the map gives what a saw through it folds
// back at the highest note that sounds; the worst stage is the figure.
// FM and the filter's drive run at 1x in every tier and are not in the map:
// they are named as not measured, not given a number.

export type Cells = Record<string, Record<string, Record<string, Record<string, number | null>>>>;

export interface AliasMap {
  notes: number[];
  tiers: string[];
  map: Cells;
}

export interface Stage {
  stage: string;   // a key of the map: warp_fold, dist_tube, ...
  amount: number;  // the warp's amount or the distortion's drive, 0..1
  label: string;   // what the meter names
}

export interface AliasRisk {
  db: number | null;            // all that folds back under the harmonics, dB; null: nothing to judge
  grade: 'none' | 'clean' | 'audible' | 'harsh';
  worst: string | null;         // the stage that gives the figure
  unmeasured: string[];         // active stages the map does not cover
}

/** What the shapers of the distortion are called in the map (distortion mode parameter). */
export const DIST_SHAPERS: Record<number, string> = { 0: 'tube', 1: 'tape', 2: 'fuzz', 3: 'fold', 5: 'rectify', 6: 'diode', 7: 'clip' };
/** The wave warps (warp mode 7 to 9) in the map. */
export const WAVE_WARPS: Record<number, string> = { 7: 'fold', 8: 'clip', 9: 'bitcrush' };
/** 50 dB down is hard to find under a tone, 60 dB is not found (distortion.zig promise_db). */
export const CLEAN_DB = -60;
export const AUDIBLE_DB = -40;

function lerp(a: number, b: number, t: number): number {
  return a + (b - a) * t;
}

/**
 * The cell of `stage` at `amount` for `tier` and `note`, in dB. Between two measured notes the louder of them: how much
 * folds back goes by where the last harmonic lies and not evenly with the pitch. Linear between two measured amounts.
 */
export function stageDb(m: AliasMap, stage: string, amount: number, tier: string, note: number): number | null {
  const amounts = m.map[stage];
  const base = m.map.saw?.['0']?.[tier];
  if (!amounts || !base) return null;
  const at = (row: Record<string, number | null> | undefined): number | null => {
    if (!row) return null;
    const notes = m.notes;
    // Outside of what was measured: as the nearest note.
    if (note <= notes[0]) return row[String(notes[0])] ?? null;
    if (note >= notes[notes.length - 1]) return row[String(notes[notes.length - 1])] ?? null;
    for (let i = 1; i < notes.length; i++) {
      if (note <= notes[i]) {
        const lo = row[String(notes[i - 1])];
        const hi = row[String(notes[i])];
        if (lo == null || hi == null) return null;
        return note === notes[i] ? hi : Math.max(lo, hi);
      }
    }
    return null;
  };
  // The plain saw stands for amount 0; between the measured amounts linear; above the last as the last.
  const points: [number, number | null][] = [[0, at(base)]];
  for (const key of Object.keys(amounts).sort((a, b) => Number(a) - Number(b))) points.push([Number(key), at(amounts[key]?.[tier])]);
  const a = Math.max(0, amount);
  for (let i = 1; i < points.length; i++) {
    const [x1, y1] = points[i];
    const [x0, y0] = points[i - 1];
    if (a <= x1) {
      if (y0 == null || y1 == null) return null;
      return lerp(y0, y1, x1 === x0 ? 1 : (a - x0) / (x1 - x0));
    }
  }
  return points[points.length - 1][1];
}

export function grade(db: number | null): AliasRisk['grade'] {
  if (db === null) return 'none';
  return db <= CLEAN_DB ? 'clean' : db <= AUDIBLE_DB ? 'audible' : 'harsh';
}

/** The risk of the stages that are active, at the highest note that sounds (null: none sounds). */
/** `plainSaw`: a basic waveform sounds (its figure without a stage is the saw's); without one there is no figure. */
export function aliasRisk(m: AliasMap | null, stages: Stage[], tier: string, highestNote: number | null, unmeasured: string[] = [], plainSaw = true): AliasRisk {
  if (highestNote === null || m === null) return { db: null, grade: 'none', worst: null, unmeasured };
  let db: number | null = null;
  let worst: string | null = null;
  for (const s of stages) {
    const got = stageDb(m, s.stage, s.amount, tier, highestNote);
    if (got === null) {
      unmeasured = [...unmeasured, s.label];
      continue;
    }
    if (db === null || got > db) {
      db = got;
      worst = s.label;
    }
  }
  // No shaping stage: what the oscillator folds back by itself.
  if (db === null && stages.length === 0 && plainSaw) {
    db = stageDb(m, 'saw', 0, tier, highestNote);
    worst = db === null ? null : 'oscillator';
  }
  return { db, grade: grade(db), worst, unmeasured };
}

/** The highest note in a 128-bit mask of sounding notes (16 bytes, note n at bit n % 8 of byte n / 8). */
export function highestNote(mask: Uint8Array | undefined): number | null {
  if (!mask) return null;
  for (let byte = Math.min(15, mask.length - 1); byte >= 0; byte--) {
    const v = mask[byte];
    if (v) for (let bit = 7; bit >= 0; bit--) if (v & (1 << bit)) return byte * 8 + bit;
  }
  return null;
}
