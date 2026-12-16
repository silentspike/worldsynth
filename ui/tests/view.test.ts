// The sections under {#key sectionEpoch} in App.svelte are made anew on every whole state of the engine (connecting, INIT,
// a reset) and on every change of the layer shown. What they hold of their own starts over then: whoever had MSEG 2 open
// worked on MSEG 1 afterwards. So what the player has chosen to look at stands in stores/view.svelte.ts, and a section may
// hold only what it reads from the engine again or what lasts for one gesture. That it stays is measured at the window
// (test_ui_view_stays.py); this test finds the section that starts to keep such a choice itself.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const SRC = fileURLToPath(new URL('../src/', import.meta.url));
const component = (name: string) => `${SRC}lib/components/${name}.svelte`;

/** State of a section that may start over, and why. */
const STARTS_OVER: Record<string, string> = {
  'ModMatrix.focusRow': 'where the keyboard is in the grid: the focus goes with the old cells',
  'ModMatrix.focusCol': 'as focusRow',
  'LfoSection.activeDrawer': 'App keeps it and hands it in (modDrawerView)',
  'LfoSection.activeLfo': 'App keeps it and hands it in (modLfo)',
  'LfoSection.chaosAmount': 'set from the route of the matrix as soon as the section stands',
  'LfoSection.depthBefore': 'the depth before DRAW took over, learned again from the engine',
  'GeneticBreeder.children': 'SEED stands only while nothing is bred: kept, there would be no way back to it',
  'GeneticBreeder.generation': 'as children',
  'GeneticBreeder.seeded': 'as children',
  'FxTab.slots': 'set from the bypass parameters as soon as the section stands',
  'OscSection.smpPath': 'set from the path in the engine as soon as the section stands',
  'OscSection.smpEditing': 'lasts while the field has the focus',
};
/** Names of what lasts for one gesture, one frame or one layout. */
const PASSING = /^(dragging\w*|drag(Source|Over)|drawing|sketch|editing|typed|moved|place|start[YV]\w*|frame|box[WH])$/;
/** Values the section reads from the engine when it is made: read…(), slotsFromStore(), paramStore.stored(…) and the like. */
const READ = /^\$state(\.raw)?(<[^(]*>)?\((read\w+\(|slotsFromStore\(|paramStore\.|allEnvelopes\[|vocoderInputStore\.)/;
/** A number the section's knobs show, followed from the store by an effect. */
const FOLLOWED = new Set(['FilterSection.cutoff', 'FilterSection.resonance', 'EnvelopeSection.allEnvelopes', 'Arpeggiator.rate', 'Arpeggiator.swing',
  'Arpeggiator.ratchet', 'Arpeggiator.probability', 'Arpeggiator.gate', 'LfoSection.knobRate', 'LfoSection.knobDepth', 'LfoSection.knobFadeIn',
  'LfoSection.knobPhaseOffset', 'LfoSection.knobMorph']);

export function ownState(source: string): { name: string; from: string }[] {
  return [...source.matchAll(/^\s*let (\w+)(?:: [^=\n]+)? = (\$state[^\n]*)/gm)].map((m) => ({ name: m[1], from: m[2] }));
}

function sections(): Set<string> {
  const app = readFileSync(`${SRC}App.svelte`, 'utf8');
  const keyed = [...app.matchAll(/\{#key sectionEpoch\}([\s\S]*?)\{\/key\}/g)].map((m) => m[1]);
  assert.ok(keyed.length >= 8, `${keyed.length} places of App.svelte are made anew`);
  const found = new Set<string>();
  const visit = (source: string): void => {
    for (const [, name] of source.matchAll(/<([A-Z]\w+)/g)) {
      if (found.has(name) || !existsSync(component(name))) continue;
      found.add(name);
      visit(readFileSync(component(name), 'utf8'));
    }
  };
  keyed.forEach(visit);
  return found;
}

test('a section that is made anew keeps no choice of the player to itself', () => {
  const kept: string[] = [];
  const seen = new Set<string>();
  for (const name of sections()) {
    for (const { name: state, from } of ownState(readFileSync(component(name), 'utf8'))) {
      const key = `${name}.${state}`;
      seen.add(key);
      if (READ.test(from) || PASSING.test(state) || FOLLOWED.has(key) || key in STARTS_OVER || /^\$state(<[^(]*>)?\(\);/.test(from)) continue;
      kept.push(`${key} = ${from}`);
    }
  }
  assert.deepEqual(kept, [], 'goes back to its start on every whole state: move it to stores/view.svelte.ts');
  for (const key of [...Object.keys(STARTS_OVER), ...FOLLOWED]) assert.ok(seen.has(key), `${key} is not there any more: take it off the list`);
});

test('the sections that have views take them from the store', () => {
  const views: Record<string, string[]> = {
    EnvelopeSection: ['envelope'], FilterSection: ['filter'], MSEG: ['mseg', 'msegPoint'], ModMatrix: ['route'], EqEditor: ['eqBand'],
    WavetableEditor: ['wavetableKey'], GeneticBreeder: ['breedMode', 'mutation'], Sequencer: ['seqStep'],
  };
  const store = readFileSync(`${SRC}lib/stores/view.svelte.ts`, 'utf8');
  const all = [...store.slice(store.indexOf('export const view')).matchAll(/^  (\w+):/gm)].map((m) => m[1]);
  assert.deepEqual(Object.values(views).flat().sort(), all.sort(), 'every view of the store has its section here');
  for (const [name, fields] of Object.entries(views)) {
    const source = readFileSync(component(name), 'utf8');
    for (const field of fields) assert.match(source, new RegExp(`view\\.${field}\\b`), `${name} shows view.${field}`);
  }
});
