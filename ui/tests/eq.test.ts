// The parametric master EQ's curve (#483): node --test ui/tests/ (Node 26 runs TypeScript directly)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  EQ_Q, bellDb, bellQDb, shelfDb, bandDb, eqResponseDb, bandShape, movedFreq, movedQ, formatFreq, parseFreq,
} from '../src/lib/utils/eq.ts';

const near = (a: number, b: number, tol: number, what: string) => assert.ok(Math.abs(a - b) <= tol, `${what}: ${a} against ${b}`);

/**
 * The RBJ analog shelf as a transfer function, evaluated at s = j f/f0, an
 * implementation of its own: H(s) = A (s² + (√A/qs) s + A) / (A s² + (√A/qs) s + 1)
 * for the low shelf, the high shelf with s and 1/s exchanged.
 */
function rbjShelfDb(freq: number, f0: number, gainDb: number, q: number, high: boolean): number {
  const a = Math.pow(10, gainDb / 40);
  const qs = (q * 0.71) / Math.SQRT2;
  const w = high ? f0 / freq : freq / f0;
  const sa = Math.sqrt(a) / qs;
  // s = jw: s² = -w², s = jw
  const numRe = a - w * w, numIm = sa * w;
  const denRe = 1 - a * w * w, denIm = sa * w;
  const mag = (a * Math.hypot(numRe, numIm)) / Math.hypot(denRe, denIm);
  return 20 * Math.log10(mag);
}

test('the shelves are the RBJ analog shelves, at every frequency, gain and Q', () => {
  for (const high of [false, true]) {
    for (const gain of [-12, -3, 6, 12]) {
      for (const q of [0.3, EQ_Q, 4]) {
        for (const f of [20, 80, 250, 1000, 3000, 12000, 20000]) {
          near(shelfDb(f, 500, gain, q, high), rbjShelfDb(f, 500, gain, q, high), 1e-9, `${high ? 'high' : 'low'} ${gain} dB Q ${q} at ${f} Hz`);
        }
      }
    }
  }
});

test('a low shelf has its gain below, nothing above and half in dB at its corner; the high shelf the other way', () => {
  near(shelfDb(1, 1000, 9, EQ_Q, false), 9, 1e-3, 'low shelf far below');
  near(shelfDb(1e6, 1000, 9, EQ_Q, false), 0, 1e-3, 'low shelf far above');
  near(shelfDb(1000, 1000, 9, EQ_Q, false), 4.5, 1e-9, 'low shelf at its corner');
  near(shelfDb(1, 1000, -9, EQ_Q, true), 0, 1e-3, 'high shelf far below');
  near(shelfDb(1e6, 1000, -9, EQ_Q, true), -9, 1e-3, 'high shelf far above');
  near(shelfDb(1000, 1000, -9, EQ_Q, true), -4.5, 1e-9, 'high shelf at its corner');
});

test('at the default Q a shelf does not overshoot; at 0 dB every band is the identity', () => {
  for (let i = 0; i <= 400; i++) {
    const f = 20 * Math.pow(1000, i / 400);
    const low = shelfDb(f, 200, 12, EQ_Q, false);
    const high = shelfDb(f, 5000, 12, EQ_Q, true);
    assert.ok(low <= 12 + 1e-9 && low >= -1e-9, `low shelf at ${f} Hz: ${low}`);
    assert.ok(high <= 12 + 1e-9 && high >= -1e-9, `high shelf at ${f} Hz: ${high}`);
    for (const shape of ['bell', 'lowShelf', 'highShelf'] as const) {
      assert.equal(bandDb(f, { freq: 700, gainDb: 0, q: 3, shape }), 0);
    }
  }
});

test('a bell at the default Q is the bell the EQ had; its Q narrows it', () => {
  for (const f of [30, 100, 600, 2000, 15000]) near(bellQDb(f, 600, 8, EQ_Q), bellDb(f, 600, 8), 1e-12, `bell at ${f} Hz`);
  near(bellQDb(600, 600, 8, 7), 8, 1e-9, 'its gain at its frequency at any Q');
  assert.ok(bellQDb(800, 600, 8, 7) < bellQDb(800, 600, 8, 0.7), 'a higher Q is narrower');
});

test('the curve is the bands in dB added, each with its own frequency, Q and shape', () => {
  const bands = [
    { freq: 80, gainDb: 6, q: EQ_Q, shape: 'lowShelf' as const },
    { freq: 900, gainDb: -4, q: 3, shape: 'bell' as const },
    { freq: 8000, gainDb: 5, q: 1, shape: 'highShelf' as const },
  ];
  for (const f of [40, 300, 900, 4000, 16000]) {
    near(eqResponseDb(f, bands), shelfDb(f, 80, 6, EQ_Q, false) + bellQDb(f, 900, -4, 3) + shelfDb(f, 8000, 5, 1, true), 1e-12, `at ${f} Hz`);
  }
});

test('only band 1 can be the low shelf and band 8 the high shelf; drags and the wheel stay in range', () => {
  assert.equal(bandShape(0, true, false), 'lowShelf');
  assert.equal(bandShape(7, false, true), 'highShelf');
  assert.equal(bandShape(3, true, true), 'bell');
  assert.equal(bandShape(0, false, true), 'bell');
  assert.equal(movedFreq(10000, 2), 20000);
  assert.equal(movedFreq(30, -3), 20);
  near(movedFreq(1000, 1), 2000, 1e-9, 'an octave up');
  assert.equal(movedQ(9.5, 12), 10);
  assert.equal(movedQ(0.35, -12), 0.3);
  near(movedQ(1, 12), 2, 1e-12, 'twelve wheel steps double the Q');
  assert.equal(formatFreq(60), '60 Hz');
  assert.equal(formatFreq(1234), '1.23 kHz');
  assert.equal(formatFreq(12000), '12.0 kHz');
});

test('a typed frequency is read with and without its unit', () => {
  for (const [text, hz] of [['1500', 1500], ['1.5k', 1500], ['1,5 kHz', 1500], ['60 Hz', 60], ['12.0 kHz', 12000], [' 440.5 ', 440.5],
    ['1 500', 1500], ['1,500', 1500], ['12.000 Hz', 12000], ['1 500,5', 1500.5], ['1.234k', 1234], ['1,234 kHz', 1234], ['99.9', 99.9]] as const) {
    assert.equal(parseFreq(text), hz, text);
  }
  assert.ok(Number.isNaN(parseFreq('low')));
});
