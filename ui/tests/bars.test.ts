// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { barAt, stroke, swinging } from '../src/lib/utils/bars.ts';

const FIELD = { left: 40, top: 100, width: 224, height: 150 };
const at = (x: number, y: number) => barAt({ clientX: x, clientY: y }, FIELD, 32);

test('the top of the bar is where the pointer is', () => {
  for (const y of [110, 140.5, 175, 230]) {
    const { size } = at(43, y);
    assert.ok(Math.abs(FIELD.top + (1 - size) * FIELD.height - y) < 1e-9, `${y}: ${size}`);
  }
});

test('every bar is found, and a pointer beside the row draws the bar at its end', () => {
  for (let i = 0; i < 32; i++) assert.equal(at(40 + 7 * i + 3.5, 150).index, i);
  assert.equal(at(-500, 150).index, 0);
  assert.equal(at(5000, 150).index, 31);
});

test('the last pixel turns a bar off, or fully on', () => {
  assert.equal(at(43, 249.5).size, 0);
  assert.equal(at(43, 900).size, 0);
  assert.equal(at(43, 100.5).size, 1);
  assert.equal(at(43, -20).size, 1);
  assert.ok(at(43, 248).size > 0 && at(43, 102).size < 1);
});

test('a quick stroke skips no bar, in either direction', () => {
  assert.deepEqual(stroke(null, { index: 4, size: 0.5 }), [{ index: 4, size: 0.5 }]);
  assert.deepEqual(stroke({ index: 4, size: 0.5 }, { index: 4, size: 0.2 }), [{ index: 4, size: 0.2 }]);
  assert.deepEqual(stroke({ index: 2, size: 0 }, { index: 6, size: 1 }), [
    { index: 3, size: 0.25 }, { index: 4, size: 0.5 }, { index: 5, size: 0.75 }, { index: 6, size: 1 },
  ]);
  assert.deepEqual(stroke({ index: 6, size: 1 }, { index: 4, size: 0 }).map(({ index }) => index), [5, 4]);
});

test('a bar keeps the way its partial swings, and off is a plain 0', () => {
  assert.equal(swinging(0.4, true), -0.4);
  assert.equal(swinging(0.4, false), 0.4);
  assert.ok(Object.is(swinging(0, true), 0));
});

// The editor itself, read as text: what it draws is tested in a window (test_ui_wavetable_bars.py).
const editor = readFileSync(new URL('../src/lib/components/WavetableEditor.svelte', import.meta.url), 'utf8');

test('every partial the engine plays has its bar', () => {
  // It showed the first 16 of 32.
  assert.match(editor, /let harmonics = \$derived\(keys\[[\w.]+\]\.map\(/);
  assert.match(editor, /\{#each harmonics as h, i\}/);
  assert.match(editor, /barAt\(e, field, WT_USER_HARMONICS\)/);
});

test('a bar is measured in its own room, not in the box with the headline and the numbers', () => {
  // Over the whole box the top of a bar stood off the pointer.
  assert.doesNotMatch(editor, /harmonics-container'\)/);
  assert.match(editor, /column\?\.firstElementChild\?\.getBoundingClientRect\(\)/);
  assert.equal(editor.match(/const field = roomOf\(/g)?.length, 2);
  assert.match(editor, /class="harmonic-col">\s*<div\s+class="harmonic-track"/);
});

test('a press on the number below a bar is none on the bar', () => {
  // It turned the partial off.
  assert.match(editor, /if \(e\.button !== 0 \|\| !field \|\| e\.clientY >= field\.top \+ field\.height\) return;/);
});
