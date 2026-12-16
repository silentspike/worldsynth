// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { barAt, stroke } from '../src/lib/utils/bars.ts';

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
