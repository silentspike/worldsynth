// node --test ui/tests/ (Node 26 runs TypeScript directly)
//
// Every knob, slider and number field reaches what the engine takes for its parameter, no more and no less. Read from the
// drawn control, for most of them name their parameter by a calculation (`ids.rate`, `paramBase(i) + 1`): the LFO rate
// went to 20 Hz on its knob and to 20000 beside it, and the times of the delay end at 2000 ms where the engine takes 2700.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { svelte } from '@sveltejs/vite-plugin-svelte';
import { createServer, type ViteDevServer } from 'vite';

const UI = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const PARTS = 'src/lib/components/';
const FILES = ['src/App.svelte', ...readdirSync(path.join(UI, PARTS)).filter((f) => f.endsWith('.svelte') && f !== 'TestHarness.svelte').map((f) => PARTS + f)];
/** Drawn by others only: they need the props those give them. */
const FIELDS = ['Knob', 'Slider', 'NumberField', 'ScrubField'];
/** The one control that is narrower on purpose: as a resonator the delay is a string, and one of 50 ms or more is none (delay.zig). */
const RESONATOR = { state: 'fx_delay_resonator=1', name: 'fx_delay_time_l', max: 50 };
/** The controls the engine has no spec for under one parameter number: what each takes, and why. Without an entry here a control
 *  is off, and so is an entry no control answers to. `#` stands for a number. */
const WITHOUT_SPEC: Record<string, [min: number, max: number, why: string]> = {
  'handle-env-decay': [0, 1, 'moves decay and sustain; its value is the sustain'],
  'handle-fenv-decay': [0, 1, 'moves decay and sustain; its value is the sustain'],
  'handle-menv-decay': [0, 1, 'moves decay and sustain; its value is the sustain'],
  'handle-eq-band-#': [-12, 12, 'moves gain, frequency and Q; its value is the gain'],
  'handle-genome-partial-#': [-1, 1, 'a gene, not in the table of parameters: PARTIAL_RANGE of the genome'],
  'field-genome-tilt': [-1, 1, 'a gene, not in the table of parameters'],
  'field-genome-odd-even': [-1, 1, 'a gene, not in the table of parameters'],
  'field-genome-formant': [0, 1, 'a gene, not in the table of parameters'],
  'field-genome-peak': [0, 1, 'a gene, not in the table of parameters'],
  'field-genome-motion': [-1, 1, 'a gene, not in the table of parameters'],
  'handle-wavetable-harmonic-#': [0, 100, 'a drawn harmonic in percent; the engine takes -1 to 1, the page draws no turned ones'],
  'handle-mseg-node-#': [0, 1, "a point of a shape, no parameter: sanitize of the engine's MSEG"],
  'handle-mseg-bend-#': [-1, 1, "the curve of a segment, no parameter: sanitize of the engine's MSEG"],
  'field-mseg-bend': [-1, 1, "the curve of a segment, no parameter: sanitize of the engine's MSEG"],
  'field-mseg-jitter': [0, 1, "of a point, no parameter: sanitize of the engine's MSEG"],
  'field-seq-length': [1, 64, "of a pattern, no parameter: MAX_STEPS of the engine's sequencer"],
  'field-seq-note': [-48, 48, "of a step, no parameter: sanitize of the engine's sequencer"],
  'field-seq-velocity': [1, 127, "of a step, no parameter: sanitize of the engine's sequencer (0 reads as the default)"],
  'field-seq-step-length': [0.05, 16, "of a step, no parameter: sanitize of the engine's sequencer"],
  'field-seq-chance': [0, 100, "of a step, no parameter: sanitize of the engine's sequencer (kept as 1 to 101)"],
  'field-seq-cond-a': [1, 2, 'of a step, no parameter: at most its condition B, 2 here'],
  'field-seq-cond-b': [2, 8, "of a step, no parameter: sanitize of the engine's sequencer"],
  'field-seq-micro': [-64, 63, "of a step, no parameter: sanitize of the engine's sequencer"],
  'field-seq-ratchet': [1, 8, "of a step, no parameter: sanitize of the engine's sequencer"],
  'field-seq-ratchet-velocity': [-127, 127, "of a step, no parameter: sanitize of the engine's sequencer"],
  'knob-chaos-amount': [0, 4, 'the amount of a route of the matrix, which takes -12 to 12; narrower than that so far'],
};
/** What is off and known: a control that is put right turns the test red until its entry is gone. */
const OFF_SO_FAR: Record<string, string> = {
  // Found by this test. A time beyond 2000 stands at the end of the knob; the knobs are put right with their test at the window.
  'knob-delay-time-l': "fx_delay_time_l 1..2000, the engine's 1..2700",
  'knob-delay-time-r': "fx_delay_time_r 1..2000, the engine's 1..2700",
};

let vite: ViteDevServer;
let P: Record<string, number>;
/** What is off, by control, and where it was seen; and the testid of every control drawn. */
const off = new Map<string, string>();
const seen = new Map<string, string>();
const drawn = new Set<string>();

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
  const engine = await vite.ssrLoadModule('/src/lib/params/engine.ts');
  const { paramStore } = await vite.ssrLoadModule('/src/lib/stores/params.svelte.ts');
  const { view } = await vite.ssrLoadModule('/src/lib/stores/view.svelte.ts');
  P = engine.P;
  const names = new Map(Object.entries(P).map(([name, id]) => [id, name]));

  const look = (html: string, state: string): void => {
    for (const [tag] of html.matchAll(/<\w+[^>]*role="(?:slider|spinbutton)"[^>]*>/g)) {
      const has = (name: string): string => new RegExp(`\\s${name}="([^"]*)"`).exec(tag)?.[1] ?? '';
      const testid = has('data-testid');
      drawn.add(testid);
      const id = /^\d+$/.test(has('data-param-id')) ? Number(has('data-param-id')) % engine.LAYER_STRIDE : -1;
      const listed = WITHOUT_SPEC[testid.replace(/\d+/g, '#')];
      const spec = engine.SPEC[id] ?? (listed && { min: listed[0], max: listed[1] });
      if (!spec) {
        off.set(testid, `parameter "${has('data-param-id')}" has no spec, and WITHOUT_SPEC has no reason`);
        seen.set(testid, state);
        continue;
      }
      const narrow = state === RESONATOR.state && names.get(id) === RESONATOR.name;
      const [min, max] = [spec.min, narrow ? RESONATOR.max : spec.max];
      if (Number(has('aria-valuemin')) !== min || Number(has('aria-valuemax')) !== max) {
        off.set(testid, `${names.get(id) ?? 'no parameter'} ${has('aria-valuemin')}..${has('aria-valuemax')}, the engine's ${min}..${max}`);
        seen.set(testid, state);
      }
    }
  };
  const parts: [name: string, component: any][] = [];
  for (const file of FILES) {
    const name = path.basename(file, '.svelte');
    if (!new RegExp(`<(${FIELDS.join('|')})\\b|role="(slider|spinbutton)"`).test(readFileSync(path.join(UI, file), 'utf8'))) continue;
    if (!FIELDS.includes(name) && name !== 'ModEnvelopeView') parts.push([name, (await vite.ssrLoadModule('/' + file)).default]);
  }
  const drawAll = (state: string): void => {
    for (const [name, component] of parts) if (name !== 'App' || state === 'as it starts') look(render(component, { props: {} }).body, state);
  };

  drawAll('as it starts');
  // Behind a tab: the page's own choices.
  const part = (name: string): any => parts.find(([n]) => n === name)![1];
  for (const envelope of ['flt', 'mod']) {
    view.envelope = envelope;
    look(render(part('EnvelopeSection'), { props: {} }).body, `envelope ${envelope}`);
  }
  view.envelope = 'amp';
  look(render(part('LfoSection'), { props: { lfo: 1 } }).body, 'LFO 2');
  const source = paramStore.getExact(engine.MOD_MATRIX_BASE);
  const amount = paramStore.getExact(engine.MOD_MATRIX_BASE + 2);
  paramStore.receive(engine.MOD_MATRIX_BASE, 2); // a route of the matrix from chaos
  paramStore.receive(engine.MOD_MATRIX_BASE + 2, 1);
  look(render(part('LfoSection'), { props: { drawer: 'chaos' } }).body, 'chaos');
  paramStore.receive(engine.MOD_MATRIX_BASE, source);
  paramStore.receive(engine.MOD_MATRIX_BASE + 2, amount);
  const { modShapesStore } = await vite.ssrLoadModule('/src/lib/stores/mod-shapes.svelte.ts');
  for (let condition = 0; condition < 8; condition++) {
    modShapesStore.receivePattern({ type: 'seq_state', layer: 0, pattern: 0, length: 16, steps: [[1, 0, 100, 0.5, 100, condition, 1, 2, 0, 1, 0, 0]] });
    look(render(part('Sequencer'), { props: {} }).body, `condition ${condition} of a step`);
  }
  // And every choice of the sound: which engine, mode or character a card shows, its own controls with it.
  for (const [name, id] of Object.entries(P)) {
    const spec = engine.SPEC[id];
    if (!spec || spec.step !== 1 || spec.max - spec.min > 16) continue;
    const was = paramStore.getExact(id);
    for (let value = spec.min; value <= spec.max; value++) {
      if (value === was) continue;
      paramStore.receive(id, value);
      drawAll(`${name}=${value}`);
    }
    paramStore.receive(id, was);
  }
});

after(() => vite?.close());

test('every control reaches what the engine takes, no more and no less', () => {
  assert.deepEqual(Object.fromEntries(off), OFF_SO_FAR, `drawn with ${[...seen].map((at) => at.join(': ')).join(', ')}`);
});

test('no control was left out, and no reason is left over', () => {
  // As testid.ts has it, with `{…}` for what the code fills in.
  const slug = (label: string): string => label.toLowerCase().replace(/[^a-z0-9*]+/g, '-').replace(/^-|-$/g, '');
  const missing: string[] = [];
  let found = 0;
  for (const file of FILES) {
    for (const [, tag, props] of readFileSync(path.join(UI, file), 'utf8').matchAll(new RegExp(`<(${FIELDS.join('|')})\\b([\\s\\S]*?)/>`, 'g'))) {
      found += 1;
      const label = /\btestid="([^"]*)"/.exec(props)?.[1] ?? /\blabel="([^"]*)"/.exec(props)?.[1] ?? '{}';
      const pattern = new RegExp(`(^|-)${slug(label.replace(/\{[^}]*\}/g, '*')).replaceAll('*', '.+')}$`);
      if (![...drawn].some((testid) => pattern.test(testid))) missing.push(`${file} <${tag}> ${label}`);
    }
  }
  assert.ok(found > 80, `only ${found} controls found`);
  assert.deepEqual(missing, []);
  const kinds = new Set([...drawn].map((testid) => testid.replace(/\d+/g, '#')));
  assert.deepEqual(Object.keys(WITHOUT_SPEC).filter((kind) => !kinds.has(kind)), []);
});
