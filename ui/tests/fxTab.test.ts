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
let layerStore: any;
let undoStore: any;
/** The page's connection, and what went over it while it was open. */
let engine: any;
let sent: any[] = [];
let fx: any;
let P: Record<string, number>;
let render: (component: any) => { body: string };

before(async () => {
  // What the bridge asks for when it is made: a window with the plugin's
  // message handler, and a socket that never opens (a real one would be
  // tried again for ever, and the test would not end).
  (globalThis as any).WebSocket = class extends EventTarget {
    static OPEN = 1;
    readyState = 0;
    constructor() {
      super();
      engine = this;
    }
    send(text: string) { sent.push(JSON.parse(text)); }
    close() {}
  };
  const quiet = { postMessage: () => {} };
  (globalThis as any).window = Object.assign(new EventTarget(), {
    location: { search: '?ws=ws://127.0.0.1:1/' },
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
  // The server half of the Svelte the components are compiled against, through
  // vite as they are: a second copy would not know of their rendering.
  render = (await vite.ssrLoadModule('svelte/server')).render;
  FxTab = (await vite.ssrLoadModule('/src/lib/components/FxTab.svelte')).default;
  paramStore = (await vite.ssrLoadModule('/src/lib/stores/params.svelte.ts')).paramStore;
  layerStore = (await vite.ssrLoadModule('/src/lib/stores/layer.svelte.ts')).layerStore;
  undoStore = (await vite.ssrLoadModule('/src/lib/stores/undo.svelte.ts')).undoStore;
  fx = await vite.ssrLoadModule('/src/lib/stores/fxSwitch.ts');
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

// ── The switch of a card ──────────────────────────────────────────

/** The effects by the names of their cards, and the engine number of a mix on a layer. */
const effects = (): string[] => Object.keys(fx.FX_MIX_PARAM);
const mixOf = (type: string, layer = 0): number => fx.FX_MIX_PARAM[type] + layer * 1000;
const at = (type: string, layer = 0): number => paramStore.getExact(mixOf(type, layer));
/** The engine's whole state, as after INIT, a preset or connecting. */
const wholeState = (mix: number): void => {
  const ids = [0, 1, 2, 3].flatMap((layer) => effects().map((type) => mixOf(type, layer)));
  paramStore.receiveFull(ids, ids.map(() => mix));
};

test('every card has the switch of its effect, drawn as the engine has it', () => {
  layerStore.select(0);
  for (const on of [true, false]) {
    wholeState(on ? 0.4 : 0);
    const drawn = [...render(FxTab).body.matchAll(/aria-pressed="(true|false)" data-testid="btn-fx-([a-z]+)-bypass" data-param-id="(\d+)"/g)];
    assert.deepEqual(drawn.map((m) => [m[2], Number(m[3]), m[1]]).sort(), effects().map((t) => [t.toLowerCase(), mixOf(t), String(on)]).sort());
  }
});

test('an effect comes back with the mix it had on its own layer', () => {
  wholeState(0);
  // Every card of every layer at a mix of its own, the stereo width to the narrow side.
  const own = (type: string, layer: number): number => (type === 'Stereo' ? -1 : 1) * (0.1 + 0.1 * effects().indexOf(type) + 0.02 * layer);
  const each = (step: (type: string, layer: number) => void): void => {
    for (const layer of [0, 1, 2, 3]) {
      layerStore.select(layer);
      for (const type of effects()) step(type, layer);
    }
  };
  each((type, layer) => paramStore.send(fx.FX_MIX_PARAM[type], own(type, layer)));
  each((type) => fx.switchEffect(type));
  each((type, layer) => assert.equal(at(type, layer), 0, `${type} of layer ${layer} is off`));
  each((type) => fx.switchEffect(type));
  each((type, layer) => assert.equal(at(type, layer), own(type, layer), `${type} of layer ${layer}`));
  layerStore.select(0);
});

test('the mix of another sound is not brought back', () => {
  for (const type of effects()) {
    wholeState(0.9);
    fx.switchEffect(type);
    wholeState(0);
    fx.switchEffect(type);
    assert.equal(at(type), fx.FX_MIX_DEFAULT[type], type);
  }
});

/** Runs `step` with the connection open; what the page sent. */
function connected(step: () => void): any[] {
  sent = [];
  engine.readyState = 1;
  step();
  engine.readyState = 0;
  return sent;
}
const says = (message: object): void => engine.onmessage({ data: JSON.stringify(message) });

test('the engine names the mixes the cards switch', () => {
  const source = readFileSync(path.resolve(UI, '../src/io/last_mix.zig'), 'utf8');
  const named = [.../const MIXES = [^{]*\{([^}]*)\}/.exec(source)![1].matchAll(/\.(\w+)/g)].map((m) => P[m[1]]);
  assert.deepEqual(named.toSorted(), effects().map((type) => mixOf(type)).toSorted());
});

test('the engine is told what an effect stood at before it goes off', () => {
  wholeState(0);
  layerStore.select(2);
  paramStore.send(mixOf('Delay'), 0.4);
  const told = connected(() => fx.switchEffect('Delay'));
  layerStore.select(0);
  assert.deepEqual(told, [{ cmd: 'last_mix', id: mixOf('Delay', 2), val: 0.4 }, { cmd: 'set_param', id: mixOf('Delay', 2), val: 0 }]);
  // By a step of the history too, and a value that is no effect's mix is not told.
  const level = P.osc1_level;
  const stepped = connected(() => {
    paramStore.send(mixOf('Reverb'), 0.7);
    paramStore.send(level, 0.7);
    undoStore.receive({ undo: 5, redo: 5, next_undo: { kind: 'edit' }, next_redo: null });
    undoStore.undo();
    paramStore.receive(level, 0);
    paramStore.receive(mixOf('Reverb'), 0);
  });
  assert.deepEqual(stepped.filter((m) => m.cmd === 'last_mix'), [{ cmd: 'last_mix', id: mixOf('Reverb'), val: 0.7 }]);
});

test('an effect comes back with its mix after a reload, a new connection and from another window', () => {
  const value = (type: string): number => (type === 'Stereo' ? -0.45 : 0.45);
  const ids = effects().map((type) => mixOf(type));
  // A page that knows nothing: the whole state comes, then what the engine kept.
  wholeState(0);
  says({ type: 'last_mix', ids, values: effects().map(value) });
  for (const type of effects()) {
    fx.switchEffect(type);
    assert.equal(at(type), value(type), type);
  }
  // Another window switches off: its mix, then the value; the one known here is older.
  says({ type: 'last_mix', ids: [mixOf('Chorus')], values: [0.8] });
  paramStore.receive(mixOf('Chorus'), 0);
  fx.switchEffect('Chorus');
  assert.equal(at('Chorus'), 0.8);
  // Another sound: the engine knows nothing, and neither does the page.
  // The list alone says so, with no whole state beside it.
  says({ type: 'last_mix', ids: [], values: [] });
  paramStore.receive(mixOf('Chorus'), 0);
  fx.switchEffect('Chorus');
  assert.equal(at('Chorus'), fx.FX_MIX_DEFAULT.Chorus);
});

test('undo and redo take the mix along', () => {
  const id = mixOf('Reverb');
  const step = (which: 'undo' | 'redo', kind: string, value: number): void => {
    undoStore.receive({ undo: 5, redo: 5, next_undo: { kind }, next_redo: { kind } });
    undoStore[which]();
    paramStore.receive(id, value);
  };
  const back = (): number => { fx.switchEffect('Reverb'); return at('Reverb'); };
  // Off at 0.3, on, up to 0.8, off; then back to the first off.
  wholeState(0);
  paramStore.send(id, 0.3);
  fx.switchEffect('Reverb');
  fx.switchEffect('Reverb');
  paramStore.send(id, 0.8);
  fx.switchEffect('Reverb');
  for (const value of [0.8, 0.3, 0]) step('undo', 'edit', value);
  assert.equal(back(), 0.3);
  // Off at 0.6, undone and done again: 0.6.
  paramStore.send(id, 0.6);
  fx.switchEffect('Reverb');
  step('undo', 'edit', 0.6);
  step('redo', 'edit', 0);
  assert.equal(back(), 0.6);
  // Back over a preset: what stood in it is another sound's.
  step('undo', 'preset', 0);
  assert.equal(back(), fx.FX_MIX_DEFAULT.Reverb);
});

test('a fade to zero from elsewhere is no switch', () => {
  wholeState(0);
  paramStore.send(mixOf('Delay'), 0.7);
  fx.switchEffect('Delay');
  fx.switchEffect('Delay');
  paramStore.receiveBatch([mixOf('Delay')], [0.01]);
  paramStore.receiveBatch([mixOf('Delay')], [0]);
  fx.switchEffect('Delay');
  assert.equal(at('Delay'), 0.7);
});
