// node --test ui/tests/ (Node 26 runs TypeScript directly)
//
// What the page did more than once and is one now: a whole state of the engine comes as a message a layer and made
// every section anew four times; the two surfaces that draw the table of LFO 1 kept a copy each, and each wrote all 64
// points of its own over the other's. At the window: test_ui_full_state.py and test_ui_mod_routes.py.
import { after, before, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import { createServer, type ViteDevServer } from 'vite';

const UI = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const LAYERS = 4;
const LAYER_STRIDE = 1000;

let vite: ViteDevServer;
let paramStore: any;
let draw: any;
let surfaces: { name: string; shown: () => string }[];
let first = 0;
let sent: [id: number, val: number][] = [];

before(async () => {
  (globalThis as any).WebSocket = class extends EventTarget {
    send() {}
    close() {}
  };
  const quiet = { postMessage: () => {} };
  (globalThis as any).window = Object.assign(new EventTarget(), {
    location: { search: '' },
    webkit: { messageHandlers: { synth: quiet, sceneCommand: quiet } },
  });
  vite = await createServer({
    root: UI,
    configFile: false,
    logLevel: 'error',
    appType: 'custom',
    server: { middlewareMode: true, hmr: false, ws: false, watch: null },
    optimizeDeps: { noDiscovery: true },
    plugins: [svelte()],
    resolve: { alias: { $lib: path.resolve(UI, 'src/lib') } },
  });
  const { render } = await vite.ssrLoadModule('svelte/server');
  paramStore = (await vite.ssrLoadModule('/src/lib/stores/params.svelte.ts')).paramStore;
  (await vite.ssrLoadModule('/src/lib/bridge.ts')).bridge.sendParam = (id: number, val: number) => sent.push([id, val]);
  draw = await vite.ssrLoadModule('/src/lib/params/lfoDraw.ts');
  first = (await vite.ssrLoadModule('/src/lib/params/engine.ts')).LFO_DRAW_BASE;
  const LfoSection = (await vite.ssrLoadModule('/src/lib/components/LfoSection.svelte')).default;
  const ModMatrix = (await vite.ssrLoadModule('/src/lib/components/ModMatrix.svelte')).default;
  const shown = (component: any, props: object, testid: string): string => {
    const tag = new RegExp(`<div[^>]*data-testid="${testid}"[^>]*>`).exec(render(component, { props }).body)?.[0];
    assert.ok(tag, `${testid} is drawn`);
    return /data-shown="([^"]*)"/.exec(tag)![1];
  };
  surfaces = [
    { name: 'the LFO section', shown: () => shown(LfoSection, { drawer: 'draw' }, 'canvas-lfo-draw') },
    { name: 'the large canvas', shown: () => shown(ModMatrix, { drawMode: true }, 'canvas-mod-draw') },
  ];
});

after(async () => {
  await vite?.close();
});

const flat = (value: number): void => paramStore.receiveFull(Array.from({ length: 64 }, (_, i) => first + i), Array(64).fill(value));
/** The points of the table that went to the engine, by their index. */
const points = (): Map<number, number> => new Map(sent.map(([id, val]) => [id - first, val]));

beforeEach(() => {
  flat(0.25);
  sent = [];
});

test('a whole state, a message a layer, makes the sections anew once', async () => {
  const settled = () => new Promise((done) => setTimeout(done, 100));
  await settled();
  const before = paramStore.fullSyncEpoch;
  for (let layer = 0; layer < LAYERS; layer++) paramStore.receiveFull([13 + layer * LAYER_STRIDE], [0.1 * (layer + 1)]);
  assert.equal(paramStore.fullSyncEpoch, before, 'not before all of it is in');
  await settled();
  assert.equal(paramStore.fullSyncEpoch, before + 1);
  for (let layer = 0; layer < LAYERS; layer++) assert.equal(paramStore.storedIn(layer, 13, NaN), 0.1 * (layer + 1), `layer ${layer}`);
  // The next one makes them anew again.
  paramStore.receiveFull([13], [0.5]);
  await settled();
  assert.equal(paramStore.fullSyncEpoch, before + 2);
});

test('both surfaces show the one table, whichever drew it and wherever it came from', () => {
  const table = () => Array.from({ length: 64 }, (_, i) => paramStore.stored(first + i, NaN)).join(' ');
  for (const { name, shown } of surfaces) assert.equal(shown(), Array(64).fill(0.25).join(' '), `${name}, from the engine`);
  draw.drawStroke(null, 20, 0.5);
  draw.drawStroke(20, 24, -0.5);
  assert.notEqual(table(), Array(64).fill(0.25).join(' '));
  for (const { name, shown } of surfaces) assert.equal(shown(), table(), `${name}, after a stroke`);
});

test('a stroke sends the points it changes and no other', () => {
  draw.drawStroke(null, 20, 0.5);
  draw.drawStroke(20, 22, 0.5);
  assert.deepEqual([...points()], [[20, 0.5], [21, 0.5], [22, 0.5]]);
  sent = [];
  draw.drawStroke(null, 40, -0.5);
  draw.drawStroke(40, 40, -0.5); // the pointer rests
  assert.deepEqual([...points()], [[40, -0.5]]);
  assert.equal(sent.length, 1);
  // A whole table: what stands there already is not sent again.
  sent = [];
  draw.setDrawTable(Array(64).fill(0.25));
  assert.deepEqual([...points().keys()], [20, 21, 22, 40]);
});
