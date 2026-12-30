import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ride, type Clock } from '../src/lib/utils/ride.ts';

/** A clock that moves when it is read, and by what a sleep takes: `late(n)` ms too long the nth time. */
function clock(late: (n: number) => number = () => 0): Clock {
  let now = 1000;
  let slept = 0;
  return {
    now: () => (now += 0.01),
    sleep: async (ms) => { now += ms + late(slept++); },
  };
}

const POINTS: [number, number][] = Array.from({ length: 41 }, (_, i) => [400 + 25 * i, i / 40]);

test('every value goes at its time, though each timer comes up to 5 ms late', async () => {
  const given: number[] = [];
  const went = await ride(POINTS, (value) => { given.push(value); return true; }, clock((n) => n % 6));
  assert.deepEqual(given, POINTS.map(([, value]) => value));
  went.forEach((at, i) => assert.ok(at >= POINTS[i][0] && at < POINTS[i][0] + 0.1, `${i}: ${at}`));
});

test('a page that stood still says so, and the values after it go at their own times again', async () => {
  const went = await ride(POINTS, () => true, clock((n) => (n === 10 ? 60 : 0)));
  const late = went.map((at, i) => at - POINTS[i][0]);
  assert.ok(late[10] > 50 && late[11] > 25 && late[12] > 0, String(late.slice(9, 14)));
  assert.ok(late.slice(13).every((ms) => ms < 0.1) && late.slice(0, 10).every((ms) => ms < 0.1));
});

test('it ends at the first value the control does not take', async () => {
  let left = 5;
  assert.equal((await ride(POINTS, () => left-- > 0, clock())).length, 5);
});
