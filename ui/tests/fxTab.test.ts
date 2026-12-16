// node --test ui/tests/ (Node 26 runs TypeScript directly)
//
// The FX tab as it is drawn: every effect the engine knows has its card and
// its chip, whatever the order. svelte-check does not see an effect that is
// missing in a table: when the engine's eighth effect, the vocoder, came
// without its card, the chip of kind 7 read a field of nothing, and the
// whole window stayed black (WP-451).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import { createServer, type ViteDevServer } from 'vite';
import { FX_COUNT, fxOrderNumber } from '../src/lib/utils/fxOrder.ts';

const UI = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ENGINE = path.resolve(UI, '../src/engine/engine.zig');

let vite: ViteDevServer;
let FxTab: any;
let paramStore: any;
let P: Record<string, number>;
let render: (component: any) => { body: string };

before(async () => {
  // What the bridge asks for when it is made: a window with the plugin's
  // message handler, and a socket that never opens (a real one would be
  // tried again for ever, and the test would not end).
  (globalThis as any).WebSocket = class extends EventTarget {
    send() {}
    close() {}
  };
  const sent = { postMessage: () => {} };
  (globalThis as any).window = Object.assign(new EventTarget(), {
    location: { search: '' },
    webkit: { messageHandlers: { synth: sent, sceneCommand: sent } },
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
  // The server half of the Svelte the components are compiled against, through
  // vite as they are: a second copy would not know of their rendering.
  render = (await vite.ssrLoadModule('svelte/server')).render;
  FxTab = (await vite.ssrLoadModule('/src/lib/components/FxTab.svelte')).default;
  paramStore = (await vite.ssrLoadModule('/src/lib/stores/params.svelte.ts')).paramStore;
  P = (await vite.ssrLoadModule('/src/lib/params/engine.ts')).P;
});

after(async () => {
  await vite?.close();
});

/** The engine's effects in the order of their numbers, read from its source: `pub const FxKind = enum(u8) { … }`. */
function engineKinds(): string[] {
  const body = /const FxKind = enum[^{]*\{([^}]*)\}/.exec(readFileSync(ENGINE, 'utf8'));
  assert.ok(body, 'FxKind not found in engine.zig');
  // The UI calls the stereo width by the card it stands on.
  return [...body[1].matchAll(/([a-z_]+)\s*=\s*\d+/g)].map((m) => (m[1] === 'width' ? 'stereo' : m[1]));
}

test('the UI counts the effects the engine has', () => {
  assert.equal(engineKinds().length, FX_COUNT);
});

test('the FX tab draws a chip and a card for every effect, each of them first in the order once', () => {
  const kinds = engineKinds();
  for (let first = 0; first < kinds.length; first++) {
    const order = [first, ...kinds.keys().filter((k) => k !== first)];
    paramStore.receive(P.fx_order, fxOrderNumber(order));
    const html = render(FxTab).body;
    const chips = [...html.matchAll(/data-testid="chip-fx-order-([a-z]+)"/g)].map((m) => m[1]);
    assert.deepEqual(chips, order.map((k) => kinds[k]));
    const cards = [...html.matchAll(/data-testid="btn-fx-([a-z]+)-bypass"/g)].map((m) => m[1]);
    assert.deepEqual(cards.toSorted(), kinds.toSorted());
  }
});

/** The knobs of a card that are drawn as not in use. */
function idleKnobs(card: string): string[] {
  const knobs = [...render(FxTab).body.matchAll(new RegExp(`data-testid="${card}-knob-([^"]+)" data-idle="(true|false)"`, 'g'))];
  assert.ok(knobs.length > 0, `no knob of the ${card} found`);
  return knobs.filter((m) => m[2] === 'true').map((m) => m[1]);
}

test('Sat of the delay is drawn as in use for Tape alone, and stays on the card for every character', () => {
  for (const [character, idle] of [[0, ['sat']], [1, []], [2, ['sat']], [3, ['sat']]] as const) {
    paramStore.receive(P.fx_delay_character, character);
    assert.deepEqual(idleKnobs('delay'), idle, `character ${character}`);
    assert.ok(render(FxTab).body.includes('data-testid="knob-delay-sat"'), `no knob for character ${character}`);
  }
});

test('Bands and Resp of the vocoder are drawn as not in use in Clear', () => {
  for (const [mode, idle] of [[0, []], [1, ['bands', 'resp']]] as const) {
    paramStore.receive(P.fx_vocoder_mode, mode);
    assert.deepEqual(idleKnobs('vocoder'), idle, `mode ${mode}`);
  }
});
