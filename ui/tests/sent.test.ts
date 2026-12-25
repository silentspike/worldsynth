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
