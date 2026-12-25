import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { AUDIO_RATE_FACTOR, audioRate, HELD_PERIODS, lfoWaveAt } from '../src/lib/params/lfoWave.ts';

// The engine's own formulas (dsp/lfo.zig, waveform_at), read there: a waveform changed in the engine is red here.
const ENGINE: Record<string, { line: string; at: (ph: number) => number }> = {
  Sine: { line: '.sine => fast_math.sin_pi(@floatCast(2.0 * ph))', at: (ph) => Math.sin(2 * Math.PI * ph) },
  Saw: { line: '.saw => @as(f32, @floatCast(2.0 * ph - 1.0))', at: (ph) => 2 * ph - 1 },
  Square: { line: '.square => if (ph < 0.5) @as(f32, 1.0) else @as(f32, -1.0)', at: (ph) => (ph < 0.5 ? 1 : -1) },
  Triangle: { line: '.triangle => @as(f32, @floatCast(4.0 * @abs(ph - 0.5) - 1.0))', at: (ph) => 4 * Math.abs(ph - 0.5) - 1 },
};

test('the picture of each waveform is what the engine plays', () => {
  const source = readFileSync(fileURLToPath(new URL('../../src/dsp/lfo.zig', import.meta.url)), 'utf8');
  for (const [name, { line, at }] of Object.entries(ENGINE)) {
    assert.ok(source.includes(line), `dsp/lfo.zig plays ${name} in another way now`);
    for (let i = 0; i < 64; i++) {
      assert.ok(Math.abs(lfoWaveAt(name, i / 64) - at(i / 64)) < 1e-12, `${name} at ${i / 64}`);
    }
  }
});

test('random starts each period at the value sample and hold has there, and glides without a step', () => {
  for (let k = 0; k < HELD_PERIODS; k++) {
    assert.equal(lfoWaveAt('Random', k / HELD_PERIODS), lfoWaveAt('S&H', k / HELD_PERIODS));
  }
  // The steepest place of the glide is 1.5 times the straight line between two values at most 2 apart.
  const n = 4000;
  for (let i = 0; i < n; i++) {
    const step = Math.abs(lfoWaveAt('Random', (i + 1) / n) - lfoWaveAt('Random', i / n));
    assert.ok(step <= (1.5 * 2 * HELD_PERIODS) / n + 1e-12, `a step of ${step} at ${i / n}`);
  }
});

test('at audio rate the knob shows what the engine plays: 2.5 Hz to 5 kHz', () => {
  const source = readFileSync(fileURLToPath(new URL('../../src/engine/param.zig', import.meta.url)), 'utf8');
  assert.ok(source.includes(`AUDIO_RATE_FACTOR: f32 = ${AUDIO_RATE_FACTOR}.0`), 'the engine takes the rate times something else');
  assert.equal(audioRate(0.01), '2.5');
  assert.equal(audioRate(1), '250');
  assert.equal(audioRate(20), '5000');
});
