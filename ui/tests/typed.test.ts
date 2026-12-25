// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { intervalsOf, learned } from '../src/lib/utils/chord.ts';
import { pulled, SLIP_PX, takesBack, type Press } from '../src/lib/utils/pull.ts';

test('every field that can be typed into sets a value only when something was typed', () => {
  const dir = new URL('../src/lib/components/', import.meta.url);
  const fields = readdirSync(dir).filter((name) => name.endsWith('.svelte')).map((name) => [name, readFileSync(new URL(name, dir), 'utf8')] as const)
    .filter(([, text]) => /onblur=\{/.test(text) && /bind:value=\{(typed|editValue)\}/.test(text));
  assert.deepEqual(fields.map(([name]) => name).sort(), ['NumberField.svelte', 'ParameterTable.svelte', 'ScrubField.svelte', 'TempoField.svelte']);
  for (const [name, text] of fields) {
    assert.match(text, /oninput=\{\(\) => \(touched = true\)\}/, `${name}: typing is not noticed`);
    assert.doesNotMatch(text, /type="number"/, `${name}: the wheel over the open field would set it`);
    assert.match(text, /touched = false;\n/, `${name}: the next edit begins as typed`);
    assert.match(text, /if \((accept && |keep && )?touched\b/, `${name}: it sets without asking`);
  }
});

test('a chord is learned with the octave of its notes', () => {
  const press = (...keys: number[]) => intervalsOf(keys.reduce<number[]>((notes, key) => learned(notes, key), []));
  assert.deepEqual(press(0, 4, 7, 14), [0, 4, 7, 14]); // add9: the ninth an octave above the second
  assert.deepEqual(press(0, 12), [0, 12]);
  assert.deepEqual(press(14, 2, 9, 6), [0, 4, 7, 12]); // in any order, from any key
  assert.deepEqual(press(0, 4, 4, 0), [0, 4]);
});

test('a seventh note has no place and changes nothing', () => {
  const six = [0, 2, 4, 5, 7, 9];
  assert.deepEqual(learned(six, 11), six);
});

test('a hand that slips during a click pulls nothing, and a drag sets out without a jump', () => {
  const click = { y: 100, pulling: false };
  for (const y of [100, 100 - SLIP_PX, 100 + SLIP_PX, 101]) assert.equal(pulled(click, y), null);
  assert.equal(click.pulling, false);
  for (const way of [1, -1]) {
    const press = { y: 100, pulling: false };
    const at = (up: number) => pulled(press, 100 - way * up);
    assert.equal(at(SLIP_PX), null);
    assert.equal(at(SLIP_PX + 1), way);
    assert.equal(at(SLIP_PX + 40), way * 40);
    assert.equal(at(SLIP_PX), 0); // once it is a drag, its beginning is a place like any other
    assert.equal(at(0), way * -SLIP_PX);
  }
});

test('every field that is dragged up and down asks whether it is a drag, and back at its beginning has the value it had', () => {
  for (const name of ['NumberField', 'ScrubField', 'TempoField']) {
    const text = readFileSync(new URL(`../src/lib/components/${name}.svelte`, import.meta.url), 'utf8');
    const move = text.slice(text.indexOf('function onPointerMove'), text.indexOf('function onPointerUp'));
    assert.match(move, /const up = pulled\(drag, e\.clientY\);\n\s+if \(up === null\) return;/, name);
    assert.match(move, /drag\.set = true;\n\s+set\([\s\S]*else if \(takesBack\(drag\) && .*(send\(.*drag\.held\)|onchange\(drag\.held\))/, name);
  }
});

test('a drag takes back what it set, and nothing that was set by another', () => {
  const press: Press = { y: 100, pulling: true };
  assert.equal(takesBack(press), false); // a host set the tempo during the first pixels
  press.set = true;
  assert.equal(takesBack(press), true);
  assert.equal(takesBack(press), false); // and again after the drag was back
});
