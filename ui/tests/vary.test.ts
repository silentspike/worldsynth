// What the randomizer and the breeder vary: node --test ui/tests/ (Node 26 runs TypeScript directly)
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer, type ViteDevServer } from 'vite';

const UI = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
let vite: ViteDevServer;
let varied: Set<number>;
let P: Record<string, number>;

before(async () => {
  vite = await createServer({
    root: UI,
    configFile: false,
    logLevel: 'error',
    appType: 'custom',
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true },
    resolve: { alias: { $lib: path.resolve(UI, 'src/lib') } },
  });
  const { SOUND_PARAMS } = await vite.ssrLoadModule('/src/lib/params/vary.ts');
  varied = new Set(SOUND_PARAMS.map((m: { id: number }) => m.id));
  P = (await vite.ssrLoadModule('/src/lib/params/engine.ts')).P;
});

after(async () => {
  await vite?.close();
});

test('chance leaves the vocoder\'s mix alone: without an input to speak through it the layer would fall silent', () => {
  assert.ok(P.fx_vocoder_mix > 0);
  assert.ok(!varied.has(P.fx_vocoder_mix));
});

test('the sound is varied: the filter, the other effects\' mixes and the vocoder\'s other controls', () => {
  for (const name of ['filter_cutoff', 'fx_chorus_mix', 'fx_vocoder_mode', 'fx_vocoder_bands', 'fx_vocoder_formant']) {
    assert.ok(P[name] > 0, name);
    assert.ok(varied.has(P[name]), name);
  }
});

test('states of playing stay as they are', () => {
  for (const name of ['fx_delay_freeze', 'live_source_capture_enable']) assert.ok(!varied.has(P[name]), name);
});
