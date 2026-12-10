// node --test ui/tests/ (Node 26 runs TypeScript directly)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { formantShape, formantLevelDb, placeRatio, widthRatio, VOWEL_FORMANTS, type FormantShape } from '../src/lib/utils/formant.ts';

const FS = 48000;

/**
 * The filter as the engine runs it, sample by sample: the Cytomic SVF of
 * src/dsp/filter.zig (process_sample, linear: nl = 0), band-pass output v1,
 * five in parallel with their gains. A sine at `freq` goes through; the
 * level is that of the last second against the sine's.
 */
function simulatedLevelDb(shape: FormantShape, freq: number): number {
  const bands = shape.bands.map((b) => {
    const g = Math.tan((Math.PI * Math.min(Math.max(b.freq, 20), FS * 0.499)) / FS);
    const a1 = 1 / (1 + g * (g + b.k));
    const a2 = g * a1;
    return { a1, a2, a3: g * a2, gain: b.gain, z1: 0, z2: 0 };
  });
  const n = FS;
  let sum2 = 0;
  for (let i = 0; i < 2 * n; i++) {
    const v0 = Math.sin((2 * Math.PI * freq * i) / FS);
    let out = 0;
    for (const s of bands) {
      const v3 = v0 - s.z2;
      const v1 = s.a1 * s.z1 + s.a2 * v3;
      const v2 = s.z2 + s.a2 * s.z1 + s.a3 * v3;
      s.z1 = 2 * v1 - s.z1;
      s.z2 = 2 * v2 - s.z2;
      out += v1 * s.gain;
    }
    if (i >= n) sum2 += out * out;
  }
  return 20 * Math.log10(Math.sqrt(sum2 / n) / Math.SQRT1_2);
}

test('as sung (cutoff 1 kHz, resonance 0) the formants are those of the vowel', () => {
  for (let v = 0; v < 5; v++) {
    const shape = formantShape(v / 4, 1000, 0);
    assert.deepEqual(shape.bands.map((b) => Math.round(b.freq * 1e6) / 1e6), [...VOWEL_FORMANTS[v]]);
  }
  assert.equal(formantShape(0.5, 1000, 0).vowel, 'I');
});

test('between two vowels each formant lies geometrically between theirs', () => {
  const half = formantShape(0.125, 1000, 0); // halfway from A to E
  assert.ok(Math.abs(half.bands[0].freq - Math.sqrt(730 * 530)) < 1e-9);
  assert.ok(Math.abs(half.bands[1].freq - Math.sqrt(1090 * 1840)) < 1e-9);
});

test('the cutoff moves every formant by the cube root of cutoff / 1 kHz', () => {
  assert.ok(Math.abs(placeRatio(8000) - 2) < 1e-12);
  const sung = formantShape(0, 1000, 0);
  const up = formantShape(0, 8000, 0);
  for (let b = 0; b < 5; b++) assert.ok(Math.abs(up.bands[b].freq - 2 * sung.bands[b].freq) < 1e-9);
  // ... and none goes past 0.45 of the rate.
  for (const b of formantShape(0, 20000, 0).bands) assert.ok(b.freq <= 0.45 * FS + 1e-9);
});

test('the resonance narrows every formant to a quarter at 1', () => {
  assert.equal(widthRatio(1), 0.25);
  const sung = formantShape(0, 1000, 0);
  const sharp = formantShape(0, 1000, 1);
  for (let b = 0; b < 5; b++) assert.ok(Math.abs(sharp.bands[b].k / sung.bands[b].k - 0.25) < 1e-9, `band ${b}`);
});

test('the curve is the response of the engine\'s five SVFs, phases included', () => {
  // Across vowels, places and sharpness; between formants as well as on them.
  const cases: [number, number, number][] = [[0, 1000, 0], [0.37, 2500, 0.6], [1, 300, 1]];
  for (const [morph, cutoff, reso] of cases) {
    const shape = formantShape(morph, cutoff, reso);
    for (const f of [150, 450, 800, 1300, 2000, 3000, 5000]) {
      const want = simulatedLevelDb(shape, f);
      const got = formantLevelDb(shape, f);
      assert.ok(Math.abs(got - want) < 0.05, `morph ${morph} cutoff ${cutoff} reso ${reso} at ${f} Hz: ${got.toFixed(3)} against ${want.toFixed(3)} dB`);
    }
  }
});

test('the curve peaks on the vowel\'s first two formants', () => {
  const shape = formantShape(0, 1000, 0.5); // A
  const at = (f: number) => formantLevelDb(shape, f);
  for (const f of [730, 1090]) {
    assert.ok(at(f) > at(f * 0.85) && at(f) > at(f * 1.15), `${f} Hz is a peak`);
  }
});

test('every formant is as wide as the engine makes it, wherever it stands', () => {
  // Morph, cutoff, resonance, and the five widths in Hz at 48 kHz: the table
  // of formant_filter.zig, where the filter itself is tested against it.
  const cases: [[number, number, number], number[]][] = [
    [[0, 20, 0], [23.48, 28.37, 46.69, 59.72, 74.65]],
    [[0, 1000, 0], [86.50, 104.50, 172.00, 220.00, 275.00]],
    [[0, 20000, 0], [234.80, 283.66, 466.88, 597.17, 746.47]],
    [[0.25, 250, 0.5], [24.10, 44.73, 54.81, 69.30, 86.62]],
    [[0.5, 4000, 0], [100.80, 261.13, 318.27, 349.23, 436.54]],
    [[0.375, 8000, 1], [34.46, 76.32, 93.30, 110.00, 137.50]],
  ];
  for (const [[morph, cutoff, reso], widths] of cases) {
    const { bands } = formantShape(morph, cutoff, reso);
    widths.forEach((want, b) => {
      const got = bands[b].k * bands[b].freq;
      assert.ok(Math.abs(got / want - 1) < 1e-3, `morph ${morph} cutoff ${cutoff} reso ${reso}, F${b + 1}: ${got.toFixed(2)} against ${want} Hz`);
    });
  }
});
