// node --test ui/tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { toSend, type Sent } from '../src/lib/utils/sent.ts';

/** A field at an engine: what it is led to, and what the engine told it. */
function field(shown: number) {
  const sent: Sent = {}, engine: number[] = [];
  return {
    engine,
    lead: (next: number) => {
      if (!toSend(sent, next, shown)) return;
      shown = next;
      engine.push(next);
    },
    told: (value: number) => { shown = value; },
  };
}

test('a value the engine told from before the last one keeps no field from sending', () => {
  const y = field(0);
  y.lead(0.1);
  y.told(0); // on its way when 0.1 arrived there
  y.lead(0);
  assert.deepEqual(y.engine, [0.1, 0]);
});

/**
 * The window and the engine by the clock, in ms. The engine tells its value every 20 ms while a morph glides, the way
 * takes `way` to either side, and the page has one place for the value: what it sent or was told last (paramStore).
 * The field is led to 0.1 and `gap` later on to 0. What the engine holds in the end.
 */
function heldAfter(asks: (sent: Sent, next: number, shown: number) => boolean, way: number, phase: number, gap: number): number {
  const sent: Sent = {}, toEngine = new Map<number, number>(), toPage = new Map<number, number>();
  let engine = 0, shown = 0;
  for (let now = 0; now < 400; now++) {
    engine = toEngine.get(now) ?? engine;
    if (now % 20 === phase) toPage.set(now + way, engine);
    shown = toPage.get(now) ?? shown;
    const next = now === 100 ? 0.1 : now === 100 + gap ? 0 : undefined;
    if (next !== undefined && asks(sent, next, shown)) {
      shown = next;
      toEngine.set(now + way, next);
    }
  }
  return engine;
}

/** In how many of all phases and gaps up to 60 ms the engine keeps the value before the last. */
function lost(asks: (sent: Sent, next: number, shown: number) => boolean, way: number): number {
  let count = 0;
  for (let phase = 0; phase < 20; phase++) for (let gap = 1; gap <= 60; gap++) count += Number(heldAfter(asks, way, phase, gap) !== 0);
  return count;
}

test('the engine holds what the field was led to last, whenever it tells its own value', () => {
  // Asked only what it shows, a field loses the last value: in 20 of 1200 cases where the engine is on the same
  // machine, in 1009 over a network. The first two numbers are the proof that this clock has the fault in it.
  const byWhatItShows = (_: Sent, next: number, shown: number): boolean => next !== shown;
  const before = [1, 30].map((way) => lost(byWhatItShows, way));
  assert.ok(before[0] > 0 && before[0] < 1200 * 0.1, `on one machine ${before[0]} of 1200`);
  assert.ok(before[1] > 1200 * 0.4, `over a network ${before[1]} of 1200`);
  for (const way of [1, 5, 30, 60]) assert.equal(lost(toSend, way), 0, `${way} ms`);
});

test('what stands there is not sent again', () => {
  const y = field(0.5);
  y.lead(0.5);
  assert.deepEqual(y.engine, []); // left alone
  y.lead(0.6);
  y.lead(0.6);
  y.told(0.6);
  y.lead(0.6);
  assert.deepEqual(y.engine, [0.6]);
});

test('what somebody else set since is led back', () => {
  const y = field(0);
  y.lead(0.1);
  y.told(0.7);
  y.lead(0.1);
  assert.deepEqual(y.engine, [0.1, 0.1]);
});

test('no field asks only what it shows whether it has to send', () => {
  const dir = new URL('../src/lib/components/', import.meta.url);
  const fields = readdirSync(dir).filter((name) => /Field\.svelte$/.test(name)).map((name) => [name, readFileSync(new URL(name, dir), 'utf8')] as const)
    .filter(([, text]) => text.includes('testsetvalue'));
  assert.deepEqual(fields.map(([name]) => name).sort(), ['NumberField.svelte', 'ScrubField.svelte', 'TempoField.svelte']);
  for (const [name, text] of fields) {
    assert.match(text, /if \(toSend\(sent, /, name);
    assert.doesNotMatch(text, /!== (value|paramStore\.stored)/, name);
  }
});
