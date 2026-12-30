// The reader of the engine's metering frame, with the frames of older and newer engines: node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { LIVE_PICTURE_BYTES, SMALL_SCOPES_BYTES, readLivePicture, readMeteringFrame, readSmallScopes } from '../src/lib/utils/metering-frame.ts';

/** The lengths the engine's frame has had, each with the fields before it (ws_server.zig METERING_*_AT). */
const CPU_ONLY = 4116;
const WITH_LATENCY = 4136;
const WITH_GRAINS = 6756;
const TODAY = 6764;

/** A frame of `bytes`, every field that fits into it set to a value of its own, at the offsets of the engine. */
function frame(bytes: number): ArrayBuffer {
  const data = new ArrayBuffer(bytes);
  const v = new DataView(data);
  const f32 = (at: number, x: number) => { if (at + 4 <= bytes) v.setFloat32(at, x, true); };
  const u32 = (at: number, x: number) => { if (at + 4 <= bytes) v.setUint32(at, x, true); };
  [0.1, 0.2, 0.3, 0.4].forEach((x, i) => f32(i * 4, x));
  f32(16 + 511 * 4, 0.5); // the last bin of the spectrum
  f32(2064, 0.6); // the first value of the waveform
  f32(4112, 0.7); // the CPU
  if (bytes >= 4132) v.setUint8(4116 + 7, 0x10); // note 60
  u32(4132, 12_000);
  f32(4136, 0.25);
  f32(4140, 128);
  u32(4144, 1);
  [0.5, 0.75, 1].forEach((x, i) => f32(4148 + i * 4, x));
  f32(4160 + 2 * 512, -0.5); // the third oscillator's first value
  [128, 48_000, 900, 1_800, 3, 4, 5].forEach((x, i) => u32(5696 + i * 4, x));
  u32(5728, 1);
  [0.1, 1, -1, 0.9].forEach((x, i) => f32(5732 + i * 4, x));
  f32(6756, -0.25);
  f32(6760, -6);
  // What an engine of tomorrow adds behind.
  for (let at = TODAY; at + 4 <= bytes; at += 4) f32(at, 99);
  return data;
}

const read = (bytes: number) => {
  const got = readMeteringFrame(frame(bytes));
  assert.ok(got, `a frame of ${bytes} bytes is read`);
  return got;
};

test("today's frame: every field from its place", () => {
  const m = read(TODAY);
  assert.deepEqual([...m.level, ...m.peak], [0.1, 0.2, 0.3, 0.4].map(Math.fround));
  assert.deepEqual([m.fft.length, m.fft[511], m.waveform.length, m.waveform[0]], [512, 0.5, 512, Math.fround(0.6)]);
  assert.equal(m.cpu, Math.fround(0.7));
  assert.equal(m.activeNotes[7], 0x10);
  assert.equal(m.audioLatencyMs, 12);
  assert.deepEqual(m.recPhases, [0.25, 0.5, 0.75, 1]);
  assert.deepEqual([m.tempo, m.tempoFromHost], [128, true]);
  assert.equal(m.oscWaves?.[2][0], -0.5);
  assert.deepEqual(m.runtime, { blockFrames: 128, sampleRate: 48_000, blockNs: 900, blockMaxNs: 1_800, lateBlocks: 3, deviceXruns: 4, voices: 5 });
  assert.deepEqual([...(m.grains ?? [])], [0.1, 1, -1, 0.9].map(Math.fround));
  assert.deepEqual(m.stereo, { correlation: -0.25, widthDb: -6 });
});

test('a frame of an older engine: what it carries is read, the rest is absent', () => {
  const grains = read(WITH_GRAINS);
  assert.equal(grains.stereo, undefined);
  assert.equal(grains.grains?.length, 4);
  assert.equal(grains.runtime?.voices, 5);
  const latency = read(WITH_LATENCY);
  assert.deepEqual([latency.audioLatencyMs, latency.recPhase, latency.tempo, latency.tempoFromHost], [12, -1, 0, false]);
  assert.deepEqual([latency.oscWaves, latency.runtime, latency.grains, latency.stereo], [undefined, undefined, undefined, undefined]);
  const least = read(CPU_ONLY);
  assert.deepEqual([least.cpu, least.audioLatencyMs, least.activeNotes.length], [Math.fround(0.7), 0, 16]);
});

test('a frame of a newer engine: what is behind the last field known is passed over', () => {
  const today = read(TODAY);
  for (const more of [4, 8, 1_024, 3]) {
    const m = read(TODAY + more);
    assert.deepEqual(m.stereo, today.stereo, `${more} bytes more`);
    assert.deepEqual([...(m.grains ?? [])], [...(today.grains ?? [])], `${more} bytes more`);
    assert.deepEqual(m.runtime, today.runtime, `${more} bytes more`);
  }
});

test('a frame too short for the CPU load is none', () => {
  assert.equal(readMeteringFrame(frame(CPU_ONLY - 4)), null);
  assert.equal(readMeteringFrame(new ArrayBuffer(0)), null);
});

test('silence has no stereo image: the engine sends NaN', () => {
  const data = frame(TODAY);
  new DataView(data).setFloat32(6756, NaN, true);
  new DataView(data).setFloat32(6760, NaN, true);
  assert.deepEqual(readMeteringFrame(data)?.stereo, { correlation: null, widthDb: null });
});

test('the picture between two frames: levels, spectrum and waveform from the places they have in a frame', () => {
  assert.equal(LIVE_PICTURE_BYTES, 4112);
  const shown = readLivePicture(frame(TODAY).slice(0, LIVE_PICTURE_BYTES));
  const { level, peak, fft, waveform } = read(TODAY);
  assert.deepEqual(shown, { level, peak, fft: fft.slice(), waveform: waveform.slice() });
  // Neither is taken for the other, whatever the engine's age.
  assert.equal(readMeteringFrame(frame(LIVE_PICTURE_BYTES)), null);
  for (const bytes of [CPU_ONLY, WITH_LATENCY, WITH_GRAINS, TODAY, TODAY + 64]) assert.equal(readLivePicture(frame(bytes)), null);
});

test('the small scopes between two frames: the oscillators and the grains, as a frame holds them', () => {
  assert.equal(SMALL_SCOPES_BYTES, 1536 + 4 + 64 * 16);
  const whole = frame(TODAY);
  const small = new Uint8Array(SMALL_SCOPES_BYTES);
  small.set(new Uint8Array(whole, 4160, 1536), 0);
  small.set(new Uint8Array(whole, 5728, 4 + 64 * 16), 1536);
  const { oscWaves, grains } = read(TODAY);
  const shown = readSmallScopes(small.buffer)!;
  assert.deepEqual(shown.oscWaves!.map((w) => [...w]), oscWaves!.map((w) => [...w]));
  assert.deepEqual([...shown.grains!], [...grains!]);
  // Not taken for a picture or a frame, nor the other way round.
  assert.equal(readMeteringFrame(small.buffer), null);
  assert.equal(readLivePicture(small.buffer), null);
  for (const bytes of [LIVE_PICTURE_BYTES, CPU_ONLY, TODAY]) assert.equal(readSmallScopes(frame(bytes)), null);
});
