// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { held, notched, nudged } from '../src/lib/utils/travel.ts';

test('a control without a grid holds any value of its range', () => {
  assert.equal(held(7, -100, 100, 0), 7); // the grid of a hundredth of the range made 8 of it
  assert.equal(held(0.333, 0, 1, 0), 0.333);
  assert.equal(held(101, -100, 100, 0), 100);
});

test('a control with a grid holds its steps', () => {
  assert.equal(held(2.6, -3, 3, 1), 3);
  assert.ok(Math.abs(held(0.4, 0, 1, 1 / 3) - 1 / 3) < 1e-12);
});

test('a drag comes to stand on the default from wherever it began', () => {
  const pixel = 1 / 200;
  for (const start of [0.1234, 0.3777, 0.9001]) {
    const places = Array.from({ length: 401 }, (_, n) => notched(start + (n - 200) * pixel, 0.5, pixel));
    assert.equal(places.filter((place) => place === 0.5).length, 1, `from ${start}`);
  }
  assert.equal(notched(0.51, 0.5, pixel), 0.51);
  assert.equal(notched(0.51, undefined, pixel), 0.51);
});

test('steps there and back end on the default, with nothing left over', () => {
  const [min, max] = [-24, 24];
  let plain = 0;
  for (let there = 1; there <= 50; there++) {
    let [position, added] = [0.5, 0];
    for (let n = 0; n < there; n++) { position = nudged(position, 1, 0.5); added += (max - min) / 100; }
    for (let n = 0; n < there; n++) { position = nudged(position, -1, 0.5); added -= (max - min) / 100; }
    assert.equal(position, 0.5, `${there} steps`);
    if (added !== 0) plain += 1;
  }
  assert.ok(plain > 0); // adding to the value itself leaves a rest
  assert.ok(Math.abs(nudged(0.5, 1, 0.5) - 0.51) < 1e-12);
});
