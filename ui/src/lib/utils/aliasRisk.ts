// The alias risk of the quality meter: how much of what plays folds
// back, looked up in what was measured (audio_ears/suites/alias_map.py,
// ui/src/lib/data/alias-map.json), never guessed. A tier changes two stages
// (src/dsp/quality.zig): the wave warps of the oscillators and the distortion
// effect. For each active stage the map gives what a saw through it folds
// back at the highest note that sounds, moved by the octave and the detune of
// its oscillator; the worst stage is the figure. What the map was not measured
// for is named and given no number: a figure too good is worse than none.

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
  shift?: number;  // semitones its oscillator sounds above the key
  tier?: string;   // the tier it runs at whatever is set
}

/** An oscillator as its layer has it set. */
export interface OscState {
  n: number;
  engine: number;
  level: number;
  octave: number;      // -3..3
  detune: number;      // cents
  warps: [mode: number, amount: number][];
  sync: boolean;
  ring: boolean;
  xmodMode: number;    // 0 off, 1 to 3 PM, RM, AM
  xmodAmount: number;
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
/** The waves the map stands for (engine parameter of an oscillator, WaveType in oscillator.zig): sine, saw, square, triangle. */
const WAVES = new Set([0, 1, 2, 3]);
/** What makes its sound in another way: nothing of it was measured. Of a supersaw the partials of its detuned saws lie
 *  between the harmonics themselves, where the measurement looks for what folds back. */
const OTHER_SOUND: Record<number, string> = {
  4: 'noise', 5: 'supersaw', 6: 'FM', 7: 'wavetable', 8: 'granular', 9: 'spectral', 10: 'physical', 11: 'phase distortion', 12: 'formant', 13: 'sample',
  14: 'neural', 15: 'genetic',
};
const PM = 1;
const QUANTIZE = 5;
const BITCRUSH = 9;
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
    if (note < notes[0] || note > notes[notes.length - 1]) return null; // nothing is known there
    if (note === notes[0]) return row[String(note)] ?? null;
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

/** The distortion of a layer, as it is set. */
export interface DistState {
  mode: number;
  drive: number;
  mix: number;
}

/**
 * What of a layer the map can answer for, each oscillator at its own pitch, and what it cannot. An oscillator under hard
 * sync, ring or cross modulation is no longer the saw that was measured, and neither is one whose phase is warped. A
 * bitcrush, and a quantize beside another warp, takes an oscillator off the path the tiers oversample (warp_edges.zig,
 * wave_of): oscillator 1 then has another one, oscillators 2 and 3 run at 1x whatever the tier is. Phase
 * modulation takes an oscillator off that path even at an amount of 0. The distortion was measured behind a plain saw:
 * behind anything else it has no figure.
 */
export function layerStages(name: string, oscs: OscState[], dist: DistState): { stages: Stage[]; unmeasured: string[] } {
  const stages: Stage[] = [];
  const unmeasured: string[] = [];
  let shift = -Infinity;
  let plain = true;
  for (const osc of oscs) {
    if (osc.level <= 0) continue;
    const label = `${name} osc ${osc.n}`;
    const at = Math.round(12 * osc.octave + osc.detune / 100);
    shift = Math.max(shift, at);
    if (!WAVES.has(osc.engine)) {
      unmeasured.push(`${label} ${OTHER_SOUND[osc.engine] ?? 'engine'}`);
      plain = false;
      continue;
    }
    const active = osc.warps.map(([mode, amount]) => [Math.round(mode), amount] as const).filter(([mode, amount]) => mode > 0 && amount > 0);
    const waves = active.filter(([mode]) => WAVE_WARPS[mode]);
    if (active.length) plain = false;
    const crossed = osc.xmodMode > 0 && (osc.xmodAmount > 0 || (osc.xmodMode === PM && waves.length > 0));
    const modulated = [osc.sync && 'hard sync', osc.ring && 'ring', crossed && ['', 'PM', 'RM', 'AM'][osc.xmodMode]].filter(Boolean);
    if (modulated.length) {
      unmeasured.push(`${label} ${modulated.join(' and ')}`);
      plain = false;
      continue;
    }
    if (active.length > waves.length) {
      unmeasured.push(`${label} ${active.some(([mode]) => mode === QUANTIZE) ? 'quantize' : 'phase warp'}`);
      continue;
    }
    const crushed = waves.some(([mode]) => mode === BITCRUSH);
    for (const [mode, amount] of waves) {
      const warp = `${label} warp ${WAVE_WARPS[mode]}`;
      if (crushed && mode !== BITCRUSH) unmeasured.push(`${warp} beside a bitcrush`);
      else stages.push({ stage: `warp_${WAVE_WARPS[mode]}`, amount, label: warp, shift: at, ...(crushed && osc.n > 1 ? { tier: 'eco' } : {}) });
    }
    if (!waves.length) stages.push({ stage: 'saw', amount: 0, label, shift: at });
  }
  if (dist.mix > 0 && Number.isFinite(shift)) {
    const shaper = DIST_SHAPERS[dist.mode];
    if (!shaper) unmeasured.push(`${name} distortion (this shaper)`);
    else if (!plain) unmeasured.push(`${name} distortion ${shaper} behind more than a plain wave`);
    else stages.push({ stage: `dist_${shaper}`, amount: dist.drive, label: `${name} distortion ${shaper}`, shift });
  }
  return { stages, unmeasured };
}

/** C4 for 60. */
function keyName(note: number): string {
  return ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'][((note % 12) + 12) % 12] + (Math.floor(note / 12) - 1);
}

/** The risk of the stages that are active, at the highest note that sounds (null: none sounds). */
export function aliasRisk(m: AliasMap | null, stages: Stage[], tier: string, highestNote: number | null, unmeasured: string[] = []): AliasRisk {
  if (highestNote === null || m === null) return { db: null, grade: 'none', worst: null, unmeasured };
  let db: number | null = null;
  let worst: string | null = null;
  for (const s of stages) {
    const got = stageDb(m, s.stage, s.amount, s.tier ?? tier, highestNote + (s.shift ?? 0));
    if (got === null) {
      const note = highestNote + (s.shift ?? 0), low = m.notes[0], high = m.notes[m.notes.length - 1];
      unmeasured = [...unmeasured, s.label + (note > high ? ` above ${keyName(high)}` : note < low ? ` below ${keyName(low)}` : '')];
      continue;
    }
    if (db === null || got > db) {
      db = got;
      worst = s.label;
    }
  }
  return { db, grade: grade(db), worst, unmeasured };
}

/**
 * The colour the light may show. What was not measured can only add: beside it a figure that is harsh stays harsh, and
 * one that is clean or audible says nothing of the whole, so no light.
 */
export function shownGrade(risk: Pick<AliasRisk, 'grade' | 'unmeasured'>): AliasRisk['grade'] {
  return risk.unmeasured.length && risk.grade !== 'harsh' ? 'none' : risk.grade;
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
