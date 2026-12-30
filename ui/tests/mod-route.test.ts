// The dots of the LFO section: a route is found in whichever slot it stands,
// and a click on one dot writes no slot that another route holds.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { firstFreeSlot, slotParam, slotsOfRoute, toggleRoute } from '../src/lib/params/modRoute.ts';

const SLOTS = 8, LFO_1 = 0, LFO_2 = 1, CUTOFF = 0, RESONANCE = 1, PITCH = 2;
type Route = [number, number, number];

function matrix(...routes: Route[]) {
  const held = new Map<number, number>();
  const write = (pairs: [number, number][]) => pairs.forEach(([param, value]) => held.set(param, value));
  routes.forEach((route, slot) => write(route.map((value, field) => [slotParam(slot, field), value])));
  const read = (param: number, fallback: number) => held.get(param) ?? fallback;
  const slot = (n: number) => [0, 1, 2].map((field) => read(slotParam(n, field), 0));
  return { read, write, slot };
}

test('a route made in the matrix stays when another is switched on beside it', () => {
  const m = matrix([LFO_1, CUTOFF, 0.65], [LFO_2, PITCH, 0.3]);
  m.write(toggleRoute(m.read, SLOTS, LFO_1, RESONANCE, 1));
  assert.deepEqual(m.slot(0), [LFO_1, CUTOFF, 0.65]);
  assert.deepEqual(m.slot(1), [LFO_2, PITCH, 0.3]);
  assert.deepEqual(m.slot(2), [LFO_1, RESONANCE, 1]);
});

test('a route is found in any slot, and not by another source, target or an amount of 0', () => {
  const m = matrix([LFO_2, RESONANCE, 1], [LFO_1, PITCH, 1], [LFO_1, RESONANCE, 0], [LFO_1, RESONANCE, -0.4]);
  assert.deepEqual(slotsOfRoute(m.read, SLOTS, LFO_1, RESONANCE), [3]);
  assert.deepEqual(slotsOfRoute(m.read, SLOTS, LFO_1, CUTOFF), []);
});

test('off takes the route out of every slot that holds it, and only that route', () => {
  const m = matrix([LFO_1, CUTOFF, 0.65], [LFO_2, CUTOFF, 0.5], [LFO_1, CUTOFF, 0.2]);
  m.write(toggleRoute(m.read, SLOTS, LFO_1, CUTOFF, 0.65));
  assert.deepEqual(slotsOfRoute(m.read, SLOTS, LFO_1, CUTOFF), []);
  assert.deepEqual(m.slot(1), [LFO_2, CUTOFF, 0.5]);
});

test('off and on again is the amount a new sound begins with', () => {
  const m = matrix([LFO_1, CUTOFF, 0.65]);
  m.write(toggleRoute(m.read, SLOTS, LFO_1, CUTOFF, 0.65));
  m.write(toggleRoute(m.read, SLOTS, LFO_1, CUTOFF, 0.65));
  assert.deepEqual(m.slot(0), [LFO_1, CUTOFF, 0.65]);
});

test('a full matrix takes no route, and still gives one back', () => {
  const m = matrix(...Array.from({ length: SLOTS }, (_, i): Route => [2 + i, PITCH, 1]));
  assert.equal(firstFreeSlot(m.read, SLOTS), -1);
  assert.deepEqual(toggleRoute(m.read, SLOTS, LFO_1, CUTOFF, 0.65), []);
  assert.equal(toggleRoute(m.read, SLOTS, 2, PITCH, 1).length, 3);
});
