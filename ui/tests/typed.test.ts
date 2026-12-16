// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { intervalsOf, learned } from '../src/lib/utils/chord.ts';

test('every field that can be typed into sets a value only when something was typed', () => {
  const dir = new URL('../src/lib/components/', import.meta.url);
  const fields = readdirSync(dir).filter((name) => name.endsWith('.svelte')).map((name) => [name, readFileSync(new URL(name, dir), 'utf8')] as const)
    .filter(([, text]) => /onblur=\{/.test(text) && /bind:value=\{(typed|editValue)\}/.test(text));
  assert.deepEqual(fields.map(([name]) => name).sort(), ['NumberField.svelte', 'ParameterTable.svelte', 'ScrubField.svelte', 'TempoField.svelte']);
  for (const [name, text] of fields) {
    assert.match(text, /oninput=\{\(\) => \(touched = true\)\}/, `${name}: typing is not noticed`);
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
