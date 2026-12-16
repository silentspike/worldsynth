import { GENOME_BASE, GENOME_PARTIALS } from './engine.ts';
import type { ParamMeta } from './registry';

/**
 * The genome of the genetic oscillator (engine/genome.zig): 32 partial
 * genes, a signed sine series from -1 to 1 as the user's wavetable keys are,
 * then five control genes that shape them and move them over the key frames
 * the wavetable position scans. They are parameters of a layer without a
 * name in the engine (GENOME_BASE on), so the UI names them here.
 */
export const GENOME_CONTROLS = [
  // name, label, min, max, default (param.zig init_defaults), what it does
  { key: 'tilt', label: 'Tilt', min: -1, max: 1, def: 0, unit: 'dB/oct', title: 'The slope of the partials: -12 to +12 dB an octave' },
  { key: 'odd_even', label: 'Odd/Even', min: -1, max: 1, def: -0.3, unit: '', title: 'Left the even partials go (hollow), right the odd ones (the fundamental stays)' },
  { key: 'formant', label: 'Formant', min: 0, max: 1, def: 0.5, unit: '', title: 'Where the resonant hump sits: partial 1 to 32 on a logarithmic scale' },
  { key: 'peak', label: 'Peak', min: 0, max: 1, def: 0.5, unit: 'dB', title: 'How high the hump is: 0 to +18 dB' },
  { key: 'motion', label: 'Motion', min: -1, max: 1, def: 0, unit: '', title: 'How far the spectrum moves over the four key frames the wavetable position scans' },
] as const;

export type GenomeControl = (typeof GENOME_CONTROLS)[number]['key'];

export const GENOME_COUNT = GENOME_PARTIALS + GENOME_CONTROLS.length;

/** The parameter of partial n (0 = the fundamental) in a layer. */
export function partialId(n: number): number {
  return GENOME_BASE + n;
}

/** The parameter of a control gene in a layer. */
export function controlId(key: GenomeControl): number {
  return GENOME_BASE + GENOME_PARTIALS + GENOME_CONTROLS.findIndex((c) => c.key === key);
}

/** The partials a layer starts with: every partial at 1/n (param.zig init_defaults). */
export function defaultPartial(n: number): number {
  return 1 / (n + 1);
}

/** The genes as parameters. */
export const GENE_PARAMS: ParamMeta[] = [
  ...Array.from({ length: GENOME_PARTIALS }, (_, n) => ({
    id: partialId(n), label: `Partial ${n + 1}`, group: 'OSC' as const,
    min: -1, max: 1, step: 0, unit: '', defaultValue: defaultPartial(n), perLayer: true, color: 'var(--color-osc)',
  })),
  ...GENOME_CONTROLS.map((c) => ({
    id: controlId(c.key), label: `Gene ${c.label}`, group: 'OSC' as const,
    min: c.min, max: c.max, step: 0, unit: c.unit, defaultValue: c.def, perLayer: true, color: 'var(--color-osc)',
  })),
];

/** A random number in [0, 1): Math.random, or a seeded one in the tests. */
export type Random = () => number;

const clamp = (v: number, lo: number, hi: number) => Math.min(hi, Math.max(lo, v));

/** How far a partial moves at rate 1, in dB either way. */
const PARTIAL_STEP_DB = 12;
/** The chance at rate 1 that one partial more or one less sounds. */
const COUNT_STEP = 4 / 3;
/** A partial this far under the loudest counts as silent, in dB. */
const SILENT_DB = -60;

/**
 * A near relative of a genome: what it inherits is the timbre, not the
 * numbers of its genes. Rate 0 is the genome itself.
 *
 * - Each partial moves by its level, up to rate * 12 dB either way. The same
 *   step on every gene, as large for partial 20 at 0.05 as for the
 *   fundamental, put a bed of new overtones under every sound.
 * - Now and then one partial wakes or one falls silent, as often the one as
 *   the other, so their number has no direction.
 * - The control genes move by up to a quarter of rate of their range.
 * - The brightness (the centre of the spectrum in octaves, over the four key
 *   frames) is inherited as a quantity of its own and takes one step, as
 *   likely up as down; the tilt gene is set so that the child has it. Left
 *   alone, 32 partials that wander each for itself make every line brighter:
 *   one of them comes out on top, and most of them are high ones.
 * - The partials are scaled together to the peak they had. Held each at 1,
 *   the fundamental could only fall. The engine plays the loudest frame at a
 *   fixed peak, so only the balance is heard.
 */
export function mutateGenome(genes: number[], rate: number, random: Random = Math.random): number[] {
  if (!(rate > 0)) return [...genes];
  const N = GENOME_PARTIALS;
  const child = genes.map((v, i) => {
    const step = random() * 2 - 1;
    if (i < N) return v * Math.pow(10, (step * rate * PARTIAL_STEP_DB) / 20);
    const { min, max } = GENE_PARAMS[i];
    return clamp(v + (step * rate * (max - min)) / 4, min, max);
  });
  if (random() < rate * COUNT_STEP) wakeOrSilence(child, random);
  toPeak(child, peakOf(genes));

  const step = (random() * 2 - 1) * rate;
  const before = brightness(genes);
  // A sine has no brightness to step from: what wakes over it gives it one.
  return before > 0 && brightness(child) > 0 ? withBrightness(child, stepped(before, step)) : child;
}

function peakOf(genes: readonly number[]): number {
  let peak = 0;
  for (let i = 0; i < GENOME_PARTIALS; i++) peak = Math.max(peak, Math.abs(genes[i]));
  return peak;
}

/** The partials scaled together so that the largest is `peak`. */
function toPeak(genes: number[], peak: number): void {
  const now = peakOf(genes);
  if (now > 0) for (let i = 0; i < GENOME_PARTIALS; i++) genes[i] *= peak / now;
}

/** One partial more or one less, by a coin; where only one of the two can be, that one. */
function wakeOrSilence(genes: number[], random: Random): void {
  const peak = peakOf(genes);
  if (peak === 0) return;
  const floor = peak * Math.pow(10, SILENT_DB / 20);
  const all = Array.from({ length: GENOME_PARTIALS }, (_, i) => i);
  const silent = all.filter((i) => Math.abs(genes[i]) < floor);
  const sounding = all.filter((i) => Math.abs(genes[i]) >= floor && Math.abs(genes[i]) < peak);
  const wakes = random() < 0.5 ? silent.length > 0 : sounding.length === 0;
  const place = random(), level = random(), sign = random() < 0.5 ? 1 : -1;
  if (!wakes) {
    if (sounding.length > 0) genes[sounding[Math.floor(place * sounding.length)]] = 0;
    return;
  }
  // Low ones sooner than high ones, as the ear counts octaves.
  let at = place * silent.reduce((sum, i) => sum + 1 / (i + 1), 0);
  const i = silent.find((n) => (at -= 1 / (n + 1)) < 0) ?? silent[silent.length - 1];
  // 3 to 18 dB under the line 1/n from the partials that sound, so it joins the sound and does not cover it.
  const line = sounding.concat(all.filter((n) => Math.abs(genes[n]) === peak))
    .reduce((top, n) => Math.max(top, Math.abs(genes[n]) * Math.min(1, (n + 1) / (i + 1))), 0);
  genes[i] = sign * line * Math.pow(10, -(3 + 15 * level) / 20);
}

/** What each partial sounds with in each key frame, as energy. */
function energies(genes: readonly number[]): number[][] {
  return keyFrames(genes).map((frame) => frame.map((v) => v * v));
}

/** The centre of these energies in octaves over the fundamental, the mean of the frames, under a slope in dB an octave. */
function centre(frames: readonly number[][], slope = 0): number {
  let sum = 0;
  for (const frame of frames) {
    let energy = 0, weighted = 0;
    frame.forEach((e, i) => {
      const heard = e * Math.pow(10, (slope * Math.log2(i + 1)) / 10);
      energy += heard;
      weighted += heard * (i + 1);
    });
    if (energy > 0) sum += Math.log2(weighted / energy);
  }
  return sum / frames.length;
}

/** How bright a genome is: the centre of what it plays, in octaves over the fundamental (0: a sine). */
export function brightness(genes: readonly number[]): number {
  return centre(energies(genes));
}

/** The brightest a genome can be: all in the last partial. */
const BRIGHTEST = Math.log2(GENOME_PARTIALS);

/** A brightness one step on, on a scale without ends, so that up and down are alike also near them. */
function stepped(octaves: number, step: number): number {
  const share = Math.min(1 - 1e-6, octaves / BRIGHTEST);
  const at = Math.log(share / (1 - share)) + step;
  return BRIGHTEST / (1 + Math.exp(-at));
}

/** A slope laid over the genome, in dB an octave: in the tilt gene as far as it goes, the rest in the partials. */
function withSlope(genes: readonly number[], slope: number): number[] {
  const out = [...genes];
  const { min, max } = GENE_PARAMS[GENOME_PARTIALS];
  const tilt = clamp(genes[GENOME_PARTIALS] + slope / TILT_DB, min, max);
  const rest = slope - (tilt - genes[GENOME_PARTIALS]) * TILT_DB;
  out[GENOME_PARTIALS] = tilt;
  if (rest !== 0) {
    for (let i = 1; i < GENOME_PARTIALS; i++) out[i] *= Math.pow(10, (rest * Math.log2(i + 1)) / 20);
    toPeak(out, peakOf(genes));
  }
  return out;
}

/** The genome with the slope that makes it as bright as asked: the steeper up the brighter, so it is found by halving. */
function withBrightness(genes: readonly number[], octaves: number): number[] {
  const frames = energies(genes);
  let low = -48, high = 48;
  for (let i = 0; i < 30; i++) {
    const middle = (low + high) / 2;
    if (centre(frames, middle) < octaves) low = middle;
    else high = middle;
  }
  return withSlope(genes, (low + high) / 2);
}

/** What the tilt gene at 1 does, in dB an octave (genome.zig `gain`). */
const TILT_DB = 12;

/** The key frames the wavetable position scans (engine/wavetable_builder.zig KEYS). */
export const GENOME_KEYS = 4;

/** NaN and values outside are held to the range; a NaN takes the default (genome.zig clampOr). */
function clampOr(v: number, lo: number, hi: number, def: number): number {
  return Number.isNaN(v) ? def : clamp(v, lo, hi);
}

/**
 * The gain of partial n (from 1) in key frame `key` (from 0): genome.zig
 * `gain`, the same formula, so that the pad shows what the engine plays.
 */
export function partialGain(genes: readonly number[], n: number, key: number): number {
  const P = GENOME_PARTIALS;
  const [tilt, oddEven, formant, peak, motion] = [0, 1, 2, 3, 4].map((i) => genes[P + i]);
  const octaves = Math.log2(n);
  const m = clampOr(motion, -1, 1, 0);
  const slope = TILT_DB * clampOr(tilt, -1, 1, 0) + 6 * m * key;
  let db = slope * octaves;
  const centre = 5 * clampOr(formant, 0, 1, 0.5) + (m * key) / 3;
  const d = (octaves - centre) / (1 / 3);
  db += 18 * clampOr(peak, 0, 1, 0) * Math.exp(-0.5 * d * d);
  let g = Math.pow(10, db / 20);
  const oe = clampOr(oddEven, -1, 1, 0);
  if (n > 1) {
    const even = n % 2 === 0;
    if (even && oe < 0) g *= 1 + oe;
    if (!even && oe > 0) g *= 1 - oe;
  }
  return g;
}

/**
 * The four key frames a genome plays (genome.zig `keyFrames`): each partial
 * gene times its gain, the loudest partial of the loudest frame held at the
 * peak of the partial genes.
 */
export function keyFrames(genes: readonly number[]): number[][] {
  const P = GENOME_PARTIALS;
  let loudestGene = 0;
  for (let i = 0; i < P; i++) loudestGene = Math.max(loudestGene, Math.abs(clampOr(genes[i], -1, 1, 0)));
  let loudest = 0;
  const frames = Array.from({ length: GENOME_KEYS }, (_, key) =>
    Array.from({ length: P }, (_, i) => {
      const v = clampOr(genes[i], -1, 1, 0) * partialGain(genes, i + 1, key);
      loudest = Math.max(loudest, Math.abs(v));
      return v;
    }),
  );
  if (loudest > 0) {
    const scale = loudestGene / loudest;
    for (const f of frames) for (let i = 0; i < P; i++) f[i] *= scale;
  }
  return frames;
}

/**
 * The key frames as the editor draws them: each with its loudest partial at
 * the height of the loudest partial gene. The engine brings every frame to
 * the same peak, so a frame that motion made small sounds no softer, and what
 * is to be seen of it is the balance of its partials.
 */
export function drawnFrames(genes: readonly number[]): number[][] {
  const loudest = (values: readonly number[]) => values.reduce((top, v) => Math.max(top, Math.abs(v)), 0);
  const height = loudest(genes.slice(0, GENOME_PARTIALS).map((g) => clampOr(g, -1, 1, 0)));
  return keyFrames(genes).map((frame) => {
    const top = loudest(frame);
    return top > 0 ? frame.map((v) => (v * height) / top) : frame;
  });
}

/** A bar of the partial field and the value a drag gives it. */
export type DrawnBar = { bar: number; value: number };

/**
 * The bars a drag sets on its way from where it was last to where it is now:
 * every bar between the two on the straight line, and the one it is on. The
 * one it was on has its value already.
 */
export function drawnBars(from: DrawnBar | null, to: DrawnBar): DrawnBar[] {
  if (!from || from.bar === to.bar) return [to];
  const count = Math.abs(to.bar - from.bar);
  const way = Math.sign(to.bar - from.bar);
  return Array.from({ length: count }, (_, i) => ({
    bar: from.bar + way * (i + 1),
    value: i + 1 === count ? to.value : Math.round((from.value + ((to.value - from.value) * (i + 1)) / count) * 100) / 100,
  }));
}
