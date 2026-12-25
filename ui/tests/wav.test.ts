// The sine series a wavetable import sends (what the oscillator plays): node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { sineSeries } from '../src/lib/audio/wav.ts';

const wave = (parts: [number, number, number][]) =>
  Float32Array.from({ length: 2048 }, (_, i) => parts.reduce((sum, [n, size, phase]) => sum + size * Math.sin((2 * Math.PI * n * i) / 2048 + phase), 0));
const close = (got: number[], want: number[]) =>
  want.forEach((v, i) => assert.ok(Math.abs(got[i] - v) < 1e-5, `partial ${i + 1}: ${got[i]}, not ${v}`));

test('a sine series comes back with its sizes and signs', () => {
  close(sineSeries(wave([[1, 0.4, 0], [2, -0.3, 0], [4, 0.2, 0]]), 6), [0.4, -0.3, 0, 0.2, 0, 0]);
});

test('a partial of another phase keeps its whole size', () => {
  // A cosine has no sine part: taken by that alone it would be lost.
  const [first, second] = sineSeries(wave([[1, 0.5, 0], [2, 0.25, Math.PI / 2]]), 2);
  assert.ok(Math.abs(first - 0.5) < 1e-5 && Math.abs(Math.abs(second) - 0.25) < 1e-5);
});

test('none is larger than 1, and what is next to nothing is nothing', () => {
  close(sineSeries(wave([[1, 2, 0], [3, -1, 0]]), 3), [1, 0, -0.5]);
  assert.equal(sineSeries(wave([[1, 1, 0], [2, 5e-5, 0]]), 2)[1], 0);
});
