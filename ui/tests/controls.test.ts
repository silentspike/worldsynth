// Every control in the source names the engine parameter it sets, or stands in the list of those that set none, with the
// reason: node --test ui/tests/. What each control DOES is measured at the window (UITestClient.controls()); this test
// keeps that list whole, so a control that is added cannot be left out of it.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parse } from 'svelte/compiler';

const SRC = fileURLToPath(new URL('../src', import.meta.url));
const HANDLERS = new Set(['onclick', 'ondblclick', 'onpointerdown', 'onmousedown', 'onkeydown', 'onchange', 'oninput', 'onwheel', 'ondrop']);
const FORM = new Set(['button', 'select', 'input', 'textarea']);
const ROLES = new Set(['slider', 'switch', 'spinbutton', 'radio']);
/** The components that are a control: they get the parameter as a prop. */
const FIELDS = new Set(['Knob', 'Slider', 'NumberField', 'ScrubField']);

type Node = { type: string; name?: string; start: number; end: number; attributes?: Node[]; [key: string]: unknown };
export type Control = { file: string; line: number; tag: string; testid: string | null; param: boolean; value: boolean; off: boolean; pressed: boolean; coloured: boolean; options: number; optionsWithout: number };

/** `btn-osc-{i + 1}-sync` as `btn-osc-{}-sync`: the name without what the code fills in. */
export function pattern(source: string): string {
  let out = '';
  let depth = 0;
  for (const c of source.replace(/^"|"$/g, '')) {
    if (c === '{') { if (depth === 0) out += '{}'; depth += 1; }
    else if (c === '}') depth -= 1;
    else if (depth === 0) out += c;
  }
  return out;
}

export function controlsOf(source: string, file: string): Control[] {
  const found: Control[] = [];
  const visit = (x: unknown): void => {
    if (Array.isArray(x)) { x.forEach(visit); return; }
    if (!x || typeof x !== 'object') return;
    const node = x as Node;
    const at = new Map((node.attributes ?? []).filter((a) => a.type === 'Attribute').map((a) => [a.name!, a]));
    const text = (name: string): string | null => {
      const a = at.get(name);
      return a ? source.slice(a.start, a.end).replace(/^[\w-]+=/, '') : null;
    };
    const base = () => ({ file, line: source.slice(0, node.start).split('\n').length, tag: node.name! });
    if (node.type === 'Component' && FIELDS.has(node.name!)) {
      const testid = text('testid') ?? text('label');
      found.push({ ...base(), testid: testid === null ? null : pattern(testid), param: at.has('paramId'), value: true, off: true, pressed: false, coloured: false, options: 0, optionsWithout: 0 });
    }
    if (node.type === 'RegularElement') {
      const role = (text('role') ?? '').replace(/"/g, '');
      if (FORM.has(node.name!) || ROLES.has(role) || [...at.keys()].some((k) => HANDLERS.has(k))) {
        const options: Node[] = [];
        const collect = (y: unknown): void => {
          if (Array.isArray(y)) { y.forEach(collect); return; }
          if (!y || typeof y !== 'object') return;
          if ((y as Node).type === 'RegularElement' && (y as Node).name === 'option') options.push(y as Node);
          for (const [k, v] of Object.entries(y)) if (k !== 'parent') collect(v);
        };
        if (node.name === 'select') collect(node.fragment);
        const testid = text('data-testid');
        found.push({
          ...base(), testid: testid === null ? null : pattern(testid), param: at.has('data-param-id'), value: at.has('data-value'), off: at.has('data-off'),
          pressed: ['aria-pressed', 'aria-checked', 'aria-selected', 'aria-expanded'].some((name) => at.has(name)),
          coloured: (node.attributes ?? []).some((a) => a.type === 'ClassDirective' && a.name === 'active'), options: options.length,
          optionsWithout: options.filter((o) => !(o.attributes ?? []).some((a) => a.name === 'data-value')).length,
        });
      }
    }
    for (const [k, v] of Object.entries(node)) if (k !== 'parent' && typeof v === 'object') visit(v);
  };
  visit(parse(source, { modern: true }).fragment);
  return found;
}

/** What is wrong with the controls of a file, given the list of those without a parameter. */
export function faults(controls: Control[], without: Record<string, string>): string[] {
  const out: string[] = [];
  for (const c of controls) {
    const where = `${c.file}:${c.line} <${c.tag}> ${c.testid ?? '(no testid)'}`;
    if (c.testid === null) { out.push(`${where}: no data-testid, no test can reach it`); continue; }
    const listed = Object.hasOwn(without, c.testid);
    if (c.param && listed) out.push(`${where}: names a parameter and is listed as having none`);
    if (!c.param && !listed) out.push(`${where}: names no parameter (data-param-id) and is not listed in controls-without-parameter.json`);
    if (c.param && c.tag === 'button' && !c.value && !c.testid.startsWith('chip-')) out.push(`${where}: does not say what the parameter holds once it is pressed (data-value)`);
    if (c.tag === 'button' && c.coloured && !c.pressed) out.push(`${where}: only its colour shows that it is on (aria-pressed, or aria-checked in a radiogroup)`);
    if (c.param && c.optionsWithout > 0) out.push(`${where}: ${c.optionsWithout} of its options do not say what the parameter holds (data-value)`);
  }
  return out;
}

function files(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    const path = join(dir, e.name);
    return e.isDirectory() ? files(path) : e.name.endsWith('.svelte') && e.name !== 'TestHarness.svelte' ? [path] : [];
  });
}

const WITHOUT: Record<string, string> = JSON.parse(readFileSync(new URL('./controls-without-parameter.json', import.meta.url), 'utf8'));
const all = files(SRC).flatMap((path) => controlsOf(readFileSync(path, 'utf8'), relative(SRC, path).replace('lib/components/', '')));

test('every control names its parameter, or is listed with the reason it has none', () => {
  // The scan has to find the controls to say anything about them.
  assert.ok(all.length > 300, `only ${all.length} controls found`);
  assert.deepEqual(faults(all, WITHOUT), []);
});

test('the list holds no control that is gone, and gives a reason for each', () => {
  const there = new Set(all.map((c) => c.testid));
  assert.deepEqual(Object.keys(WITHOUT).filter((id) => !there.has(id)), []);
  assert.deepEqual(Object.entries(WITHOUT).filter(([, why]) => why.trim().length < 10).map(([id]) => id), []);
});

test('a control without a parameter, a testid, its values or its state is found', () => {
  const one = (markup: string, without = {}) => faults(controlsOf(markup, 'X.svelte'), without);
  assert.equal(one('<button data-testid="btn-x" onclick={f}>X</button>').length, 1);
  assert.equal(one('<button data-param-id={3} data-value={1} onclick={f}>X</button>').length, 1);
  assert.equal(one('<button data-testid="btn-x" data-param-id={3} onclick={f}>X</button>').length, 1);
  assert.equal(one('<select data-testid="select-x" data-param-id={3}><option value="a">A</option></select>').length, 1);
  assert.equal(one('<div data-testid="pad" onpointerdown={f}></div>').length, 1);
  assert.equal(one('<Knob label="Drive" />').length, 1);
  assert.equal(one('<button data-testid="btn-{i + 1}" data-param-id={3} data-value={1} onclick={f}>X</button>', { 'btn-{}': 'a view' }).length, 1);
  assert.deepEqual(one('<button data-testid="btn-{i + 1}" onclick={f}>X</button>', { 'btn-{}': 'a view' }), []);
  assert.equal(one('<button data-testid="btn-x" class:active={on} onclick={f}>X</button>', { 'btn-x': 'a view' }).length, 1);
  assert.deepEqual(one('<button data-testid="btn-x" class:active={on} aria-pressed={on} onclick={f}>X</button>', { 'btn-x': 'a view' }), []);
  assert.deepEqual(one('<button data-testid="btn-x" data-param-id={3} data-value={1} onclick={f}>X</button>'), []);
});
