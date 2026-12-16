// The genome of the genetic oscillator in the UI: its genes, what it plays, how it is mutated.
// Run: node --test ui/tests/genome.test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { GENE_PARAMS, GENOME_COUNT, GENOME_CONTROLS, brightness, controlId, defaultPartial, drawnBars, drawnFrames, keyFrames, mutateGenome, partialId } from '../src/lib/params/genome.ts';
import { GENOME_BASE, GENOME_PARTIALS } from '../src/lib/params/engine.ts';

function seeded(seed: number): () => number {
  let s = seed >>> 0;
  return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 4294967296);
}

test('the genes are the engine\'s 37 parameters from 830 on, in its order', () => {
  assert.equal(GENOME_BASE, 830);
  assert.equal(GENOME_COUNT, 37);
  assert.deepEqual(GENE_PARAMS.map((m) => m.id), Array.from({ length: 37 }, (_, i) => 830 + i));
  assert.equal(partialId(0), 830);
  assert.equal(controlId('tilt'), 830 + GENOME_PARTIALS);
  assert.equal(controlId('motion'), 866);
  // Defaults of param.zig init_defaults: partials 1/n, odd_even -0.3, formant 0.5, peak 0.5.
  assert.equal(defaultPartial(2), 1 / 3);
  assert.deepEqual(GENOME_CONTROLS.map((c) => c.def), [0, -0.3, 0.5, 0.5, 0]);
});

function drawing(seed: number): () => number {
  let a = seed | 0;
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

type Mutate = (genes: number[], rate: number, random: () => number) => number[];

/** The counter-proof: every gene moved by the same absolute step, a partial at 0.05 as far as the fundamental. */
const sameStep: Mutate = (genes, rate, random) => genes.map((v, i) => {
  const { min, max } = GENE_PARAMS[i];
  return Math.min(max, Math.max(min, v + (random() - 0.5) * rate * 0.5 * (max - min)));
});

const spectrum = (of: (n: number) => number) => [...Array.from({ length: GENOME_PARTIALS }, (_, i) => of(i + 1)), 0, 0, 0.5, 0, 0];
const SINE = spectrum((n) => (n === 1 ? 1 : 0));
const DARK = spectrum((n) => 1 / (n * n));
const HOLLOW = spectrum((n) => (n % 2 === 1 ? 1 / n : 0));
const PARENTS: Record<string, number[]> = {
  default: GENE_PARAMS.map((m) => m.defaultValue), saw: spectrum((n) => 1 / n), hollow: HOLLOW, dark: DARK,
};

/** What is heard of a genome, in dB under its loudest partial, down to -60. */
function heard(genes: number[]): number[] {
  const frame = keyFrames(genes)[0].map(Math.abs);
  const peak = Math.max(...frame);
  return frame.map((v) => Math.max(-60, 20 * Math.log10(v / peak)));
}

/** How far two sounds are apart: the mean difference of their partials in dB. */
function apart(a: number[], b: number[]): number {
  const x = heard(a), y = heard(b);
  return x.reduce((sum, v, i) => sum + Math.abs(v - y[i]), 0) / x.length;
}

const median = (values: number[]) => [...values].sort((a, b) => a - b)[values.length >> 1];
const RATE = 0.3; // the breeder's own

function line(mutate: Mutate, parent: number[], generations: number, seed: number): number[] {
  const random = drawing(seed);
  let genes = parent;
  for (let i = 0; i < generations; i++) genes = mutate(genes, RATE, random);
  return genes;
}

test('a child is at most half as far from its parent as two different sounds are from each other', (t) => {
  const limit = apart(DARK, HOLLOW) / 2;
  const far = (mutate: Mutate, parent: number[]) => median(Array.from({ length: 200 }, (_, s) => apart(parent, line(mutate, parent, 1, s + 1))));
  for (const [name, parent] of Object.entries(PARENTS)) {
    const d = far(mutateGenome, parent);
    t.diagnostic(`${name}: ${d.toFixed(1)} dB from its parent, limit ${limit.toFixed(1)}`);
    assert.ok(d > 0.5 && d <= limit, `${name}: ${d.toFixed(1)} dB, limit ${limit.toFixed(1)}`);
  }
  assert.ok(far(sameStep, DARK) > limit && far(sameStep, HOLLOW) > limit, 'counter-proof: the same step for every partial replaces the sound');
});

// A line nobody selects has no direction: after 20 generations a child is as
// often brighter than its ancestor as darker, within three standard
// deviations of 400 tosses of a coin (7.5 %). A sine is at the edge, it can
// only become brighter, so it is not asked.
const LINES = 400;
const TOSS = 3 * Math.sqrt(0.25 / LINES);
const brighter = (lines: number[][], parent: number[]) => lines.filter((g) => brightness(g) > brightness(parent)).length / LINES;
const descend = (mutate: Mutate, parent: number[], generations: number) => Array.from({ length: LINES }, (_, s) => line(mutate, parent, generations, s + 1));

test('lines without selection drift neither to bright nor to dark, and go on moving apart', (t) => {
  // The lines among themselves: each against the next.
  const among = (lines: number[][]) => median(lines.map((g, i) => apart(g, lines[(i + 1) % LINES])));
  for (const [name, parent] of Object.entries(PARENTS)) {
    const first = descend(mutateGenome, parent, 1), last = descend(mutateGenome, parent, 20);
    const share = brighter(last, parent);
    t.diagnostic(`${name}: ${(100 * share).toFixed(1)} % brighter after 20 generations, ${median(last.map((g) => apart(parent, g))).toFixed(1)} dB from the ancestor, lines ${among(first).toFixed(1)} -> ${among(last).toFixed(1)} dB apart`);
    assert.ok(Math.abs(share - 0.5) <= TOSS, `${name}: ${(100 * share).toFixed(1)} % brighter`);
    assert.ok(among(last) > among(first), `${name}: the lines run together`);
  }
  assert.ok(brighter(descend(sameStep, DARK, 20), DARK) > 0.5 + TOSS, 'counter-proof: the same step for every partial makes every line brighter');
});

test('a tilt gene at its end loses no step: the partials take what it cannot', () => {
  for (const tilt of [-1, 1]) {
    const parent = [...PARENTS.default];
    parent[GENOME_PARTIALS] = tilt;
    const children = descend(mutateGenome, parent, 1);
    const share = brighter(children, parent);
    assert.ok(Math.abs(share - 0.5) <= TOSS, `tilt ${tilt}: ${(100 * share).toFixed(1)} % brighter`);
    assert.ok(children.some((g) => g[GENOME_PARTIALS] === tilt), 'some children stay at the end of the gene');
  }
});

test('a sine gets overtones in some of its children and stays a sine in most', (t) => {
  // The grid shows eight children. That all eight are still sines is to
  // happen in less than one of twenty grids: p >= 1 - 0.05^(1/8) = 31.2 %.
  // Most inherit: p <= 50 %. An overtone counts from -40 dB on (1 % THD).
  const children = Array.from({ length: 2000 }, (_, s) => line(mutateGenome, SINE, 1, s + 1));
  const share = children.filter((g) => {
    const [fundamental, ...rest] = keyFrames(g)[0].map((v) => v * v);
    return rest.reduce((a, b) => a + b, 0) / fundamental >= 1e-4;
  }).length / children.length;
  t.diagnostic(`${(100 * share).toFixed(1)} % of a sine's children have overtones`);
  assert.ok(share >= 1 - 0.05 ** (1 / 8) && share <= 0.5, `${(100 * share).toFixed(1)} %`);
});

test('a mutated genome keeps every gene in its range and its peak, the same seed gives the same child', () => {
  for (const parent of [...Object.values(PARENTS), SINE, GENE_PARAMS.map((m) => m.max), GENE_PARAMS.map((m) => m.min), GENE_PARAMS.map(() => 0)]) {
    const peak = (g: number[]) => Math.max(...g.slice(0, GENOME_PARTIALS).map(Math.abs));
    for (const rate of [0.05, 0.3, 1]) {
      for (let seed = 1; seed <= 40; seed++) {
        const child = mutateGenome(parent, rate, drawing(seed));
        child.forEach((v, i) => assert.ok(v >= GENE_PARAMS[i].min && v <= GENE_PARAMS[i].max, `gene ${i}: ${v}`));
        assert.ok(Math.abs(peak(child) - peak(parent)) < 1e-9);
        assert.deepEqual(child, mutateGenome(parent, rate, drawing(seed)));
      }
    }
    assert.deepEqual(mutateGenome(parent, 0, drawing(1)), parent, 'rate 0 is the genome itself');
  }
});

test('the genes are those of the engine: ranges, defaults, numbers and the slope of tilt, read from its source', () => {
  const read = (file: string) => readFileSync(new URL(`../../src/engine/${file}`, import.meta.url), 'utf8');
  const one = (text: string, pattern: RegExp) => {
    const found = [...text.matchAll(new RegExp(pattern, 'g'))];
    assert.equal(found.length, 1, `${pattern} found ${found.length} times`);
    return found[0];
  };
  const genome = read('genome.zig'), param = read('param.zig');
  // The ranges the engine holds the genes to, and the value a NaN plays as.
  const RANGE = /\.\{ \.name = "(\w+)", \.min = (-?[\d.]+), \.max = (-?[\d.]+), \.nan_value = (-?[\d.]+) \}/;
  const rangesOf = (text: string) => [...text.matchAll(new RegExp(RANGE, 'g'))].map((r) => ({ key: r[1], min: Number(r[2]), max: Number(r[3]), nan: Number(r[4]) }));
  const table = one(genome, /pub const CONTROL_RANGES = \[CONTROLS\]GeneRange\{([^;]*)\};/)[1];
  // In the order of the genes, and no entry the pattern passed over.
  const controls = rangesOf(table);
  assert.equal(controls.length, table.split('.name').length - 1, 'an entry of CONTROL_RANGES is written another way');
  assert.deepEqual(controls.map(({ key, min, max }) => ({ key, min, max })), GENOME_CONTROLS.map(({ key, min, max }) => ({ key, min, max })));
  const [partial, ...more] = rangesOf(one(genome, /pub const PARTIAL_RANGE: GeneRange = ([^;]*);/)[1]);
  assert.equal(more.length, 0);
  assert.ok(GENE_PARAMS.slice(0, GENOME_PARTIALS).every((m) => m.min === partial.min && m.max === partial.max), `the partials go from ${partial.min} to ${partial.max}`);
  // A NaN plays as the gene of an empty genome (`Genes`).
  const empty = one(genome, /pub const Genes = struct \{([\s\S]*?)\n\};/)[1];
  for (const r of controls) assert.equal(r.nan, Number(one(empty, new RegExp(`\\b${r.key}: f32 = (-?[\\d.]+),`))[1]), `a NaN of ${r.key}`);
  assert.equal(partial.nan, Number(one(empty, /partials: \[PARTIALS\]f32 = \[_\]f32\{(-?[\d.]+)\} \*\* PARTIALS,/)[1]), 'a NaN of a partial');
  // Where it plays a gene, it holds it to the range of that gene.
  for (const c of GENOME_CONTROLS) {
    const held = [...genome.matchAll(new RegExp(`held\\(genes\\.${c.key}, rangeOf\\("(\\w+)"\\)\\)`, 'g'))];
    assert.ok(held.length > 0, `genome.zig holds ${c.key} to no range`);
    for (const h of held) assert.equal(h[1], c.key);
  }
  const partials = [...genome.matchAll(/held\(genes\.partials\[[^\]]*\], (\w+)\)/g)];
  assert.ok(partials.length > 0, 'genome.zig holds the partials to no range');
  for (const h of partials) assert.equal(h[1], 'PARTIAL_RANGE');
  assert.equal(GENOME_BASE, Number(one(param, /pub const GENOME_BASE: usize = (\d+);/)[1]));
  assert.equal(GENOME_PARTIALS, Number(one(param, /pub const GENOME_PARTIALS: usize = (\d+);/)[1]));
  one(param, /for \(0\.\.GENOME_PARTIALS\) \|n\| snap\.values\[GENOME_BASE \+ n\] = 1\.0 \/ @as\(f64, @floatFromInt\(n \+ 1\)\);/);
  const defaults = GENOME_CONTROLS.map(() => 0);
  for (const m of param.matchAll(/snap\.values\[GENOME_BASE \+ GENOME_PARTIALS(?: \+ (\d))?\] = (-?[\d.]+);/g)) defaults[Number(m[1] ?? 0)] = Number(m[2]);
  assert.deepEqual(GENOME_CONTROLS.map((c) => c.def), defaults);
  // The slope the mutation hands to the tilt gene, played back: 12 dB an octave at 1.
  const slope = Number(one(genome, /const slope = ([\d.]+) \* held\(genes\.tilt/)[1]);
  const steep = spectrum((n) => (n <= 2 ? 0.1 : 0)); steep[GENOME_PARTIALS] = 1;
  const [first, second] = keyFrames(steep)[0];
  assert.ok(Math.abs(20 * Math.log10(second / first) - slope) < 1e-9);
});

const defaults = () => GENE_PARAMS.map((m) => m.defaultValue);
const neutral = (partials: number[]) => [...partials, 0, 0, 0.5, 0, 0];

test('what the default genome plays, against an independent computation of genome.zig keyFrames', () => {
  // Python, double precision, from genome.zig gain/keyFrames (the engine computes in f32).
  const want = [1.0, 0.350014530268, 0.341408868982, 0.244980580272, 0.491121563698, 0.318100198821, 0.281234399094, 0.122490290136];
  const got = keyFrames(defaults())[0].slice(0, 8);
  got.forEach((v, i) => assert.ok(Math.abs(v - want[i]) < 1e-9, `partial ${i + 1}: ${v} against ${want[i]}`));
});

test('neutral control genes leave the partial genes as they are, in every key frame', () => {
  const partials = Array.from({ length: GENOME_PARTIALS }, (_, n) => (n % 3 === 0 ? -1 : 1) / (n + 1));
  for (const frame of keyFrames(neutral(partials))) frame.forEach((v, n) => assert.ok(Math.abs(v - partials[n]) < 1e-12));
});

test('odd and even take the even or the odd partials, never the fundamental', () => {
  const ones = new Array(GENOME_PARTIALS).fill(0.5);
  const hollow = neutral(ones); hollow[GENOME_PARTIALS + 1] = -1;
  const f = keyFrames(hollow)[0];
  assert.ok(f[0] > 0 && f[1] === 0 && f[2] > 0 && f[3] === 0);
  const odd = neutral(ones); odd[GENOME_PARTIALS + 1] = 1;
  const g = keyFrames(odd)[0];
  assert.ok(g[0] > 0 && g[1] > 0 && g[2] === 0 && g[3] > 0);
});

test('motion moves the key frames, none holds them still', () => {
  const g = defaults(); g[GENOME_PARTIALS + 4] = 1;
  const f = keyFrames(g);
  assert.ok(f[0].some((v, i) => Math.abs(v - f[3][i]) > 0.01));
  const still = keyFrames(defaults());
  still.forEach((frame) => frame.forEach((v, i) => assert.ok(Math.abs(v - still[0][i]) < 1e-12)));
});

test('a drag sets every bar it passes, also those between two events of the pointer', () => {
  assert.deepEqual(drawnBars(null, { bar: 3, value: 0.5 }), [{ bar: 3, value: 0.5 }]);
  assert.deepEqual(drawnBars({ bar: 3, value: 0.5 }, { bar: 3, value: 0.7 }), [{ bar: 3, value: 0.7 }]);
  assert.deepEqual(drawnBars({ bar: 2, value: 0 }, { bar: 6, value: 1 }), [
    { bar: 3, value: 0.25 }, { bar: 4, value: 0.5 }, { bar: 5, value: 0.75 }, { bar: 6, value: 1 }]);
  assert.deepEqual(drawnBars({ bar: 6, value: -1 }, { bar: 4, value: 1 }), [{ bar: 5, value: 0 }, { bar: 4, value: 1 }]);
  assert.equal(drawnBars({ bar: 0, value: 0 }, { bar: GENOME_PARTIALS - 1, value: 0.33 }).length, GENOME_PARTIALS - 1);
});

test('every key frame is drawn at the height of the partial genes, with its own balance', () => {
  const top = (frame: number[]) => Math.max(...frame.map(Math.abs));
  const moving = [...neutral(GENE_PARAMS.slice(0, GENOME_PARTIALS).map((m) => m.defaultValue))];
  moving[GENOME_COUNT - 1] = 1;
  const plays = keyFrames(moving), drawn = drawnFrames(moving);
  assert.ok(top(plays[0]) < 0.5, `the first frame is small before: ${top(plays[0])}`);
  drawn.forEach((frame, k) => {
    assert.ok(Math.abs(top(frame) - 1) < 1e-9);
    frame.forEach((v, i) => assert.ok(Math.abs(v * top(plays[k]) - plays[k][i]) < 1e-9));
  });
  assert.deepEqual(drawnFrames(new Array(GENOME_COUNT).fill(0)).flat().filter((v) => v !== 0), []);
});
