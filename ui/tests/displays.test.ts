// node --test ui/tests/ (Node 26 runs TypeScript directly)
//
// The displays show what the engine plays: the grain cloud drew grains it made up from the time, with or without a
// note, and the three scopes of the oscillators drew the master's waveform. The script of the component runs here as it is,
// with canvases that write down what is drawn on them, on frames as the store hands them out.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { fileURLToPath } from 'node:url';
import { FrameMemo } from '../src/lib/frame-memo.ts';

/** Runs the script of a component, its canvases bound; gives the step of one display refresh. */
function run(component: string, canvases: Record<string, unknown>, meteringStore: object): () => void {
  const source = readFileSync(fileURLToPath(new URL(`../src/lib/components/${component}.svelte`, import.meta.url)), 'utf8');
  const script = /<script lang="ts">([\s\S]*?)<\/script>/.exec(source);
  assert.ok(script, component);
  const code = stripTypeScriptTypes(script[1]).replace(/^\s*import [^;]*;/gm, '');
  let refresh: (() => void) | null = null;
  const effects: (() => void)[] = [];
  const known = {
    $state: (value: unknown) => value,
    $effect: (effect: () => void) => effects.push(effect),
    requestAnimationFrame: (step: () => void) => { refresh = step; return 1; },
    cancelAnimationFrame: () => {},
    FrameMemo,
    meteringStore,
  };
  const names = Object.keys(canvases);
  for (const name of names) assert.match(code, new RegExp(`let ${name}\\b`), `${component} has no ${name}`);
  new Function(...Object.keys(known), '$canvases', `${code}\n;({ ${names.join(', ')} } = $canvases);`)(...Object.values(known), canvases);
  effects.forEach((effect) => effect());
  assert.ok(refresh, `${component} draws at the display's refresh`);
  return () => refresh!();
}

/** A 2D canvas that keeps the lines of its last picture, as values from -1 to 1. */
function plane() {
  const lines: number[][] = [];
  const canvas = { width: 72, height: 48, getContext: () => ctx };
  const ctx: any = new Proxy({ canvas } as any, {
    get: (own, name) => {
      if (name in own) return own[name];
      if (name === 'clearRect') return () => { lines.length = 0; };
      if (name === 'beginPath') return () => lines.push([]);
      if (name === 'moveTo' || name === 'lineTo') return (_x: number, y: number) => lines.at(-1)!.push((canvas.height / 2 - y) / (canvas.height / 2 - 4));
      return () => {};
    },
  });
  return { canvas, trace: () => lines.at(-1) ?? [] };
}

const near = (drawn: number[], wave: ArrayLike<number>, what: string): void => {
  assert.equal(drawn.length, wave.length, what);
  drawn.forEach((y, i) => assert.ok(Math.abs(y - wave[i]) < 1e-5, `${what}, point ${i}: ${y}, not ${wave[i]}`));
};

test('each scope of the header draws its own oscillator, the fourth the master', () => {
  const at = (periods: number, count: number, height: number) => Float32Array.from({ length: count }, (_, i) => height * Math.sin((i / count) * periods * 2 * Math.PI));
  const oscWaves = [at(2, 64, 0.9), at(2, 64, -0.5), new Float32Array(64)];
  const waveform = at(5, 100, 0.7);
  const frame = { waveform, oscWaves, fft: new Float32Array(512) };
  const [osc1, osc2, osc3, master, spec] = [plane(), plane(), plane(), plane(), plane()];
  const refresh = run('HeaderScopes', { osc1Canvas: osc1.canvas, osc2Canvas: osc2.canvas, osc3Canvas: osc3.canvas, masterCanvas: master.canvas, specCanvas: spec.canvas }, frame);
  refresh();
  [osc1, osc2, osc3].forEach((scope, osc) => near(scope.trace(), oscWaves[osc], `oscillator ${osc + 1}`));
  near(master.trace(), waveform, 'the master');
  // Another picture of oscillator 3 alone.
  frame.oscWaves = [oscWaves[0], oscWaves[1], at(2, 64, 0.25)];
  frame.waveform = waveform.slice();
  refresh();
  near(osc3.trace(), frame.oscWaves[2], 'oscillator 3 begins');
  near(osc1.trace(), oscWaves[0], 'oscillator 1 stays');
});

test('the grain cloud draws the grains the engine plays, and none without a note', () => {
  let data = new Float32Array();
  let points = 0;
  const gl: any = new Proxy({ POINTS: 'points', DYNAMIC_DRAW: 'grains' } as any, {
    get: (own, name) => {
      if (name in own) return own[name];
      if (name === 'bufferData') return (_target: unknown, values: Float32Array, use: unknown) => { if (use === 'grains') data = values; };
      if (name === 'drawArrays') return (mode: unknown, _first: number, count: number) => { if (mode === 'points') points = count; };
      if (name === 'clear') return () => { points = 0; };
      return () => 1;
    },
  });
  const frame: { grains: Float32Array | undefined } = { grains: undefined };
  const refresh = run('GrainCloud', { canvas: { width: 1096, height: 400, getContext: () => gl } }, frame);
  const places = () => Array.from({ length: points }, (_, i) => [...data.subarray(i * 6, i * 6 + 3)].map((v) => Math.round(v * 1000) / 1000));
  refresh();
  assert.deepEqual(places(), [], 'before a frame');
  // Position, octaves, pan and level each: across, up (an octave is a quarter of what is shown), by the level.
  frame.grains = Float32Array.from([0.25, 1, -1, 1, 0.5, 0, 1, 0]);
  refresh();
  assert.deepEqual(places(), [[0.25, 0.275, 14], [0.5, 0.5, 2]]);
  assert.ok(data[3] < data[5], 'left is blue');
  assert.ok(data[6 + 3] > data[6 + 5], 'right is red');
  // The same frame at the next refresh: the same picture. The note ends: none.
  refresh();
  assert.equal(points, 2);
  frame.grains = new Float32Array();
  refresh();
  assert.deepEqual(places(), []);
});
