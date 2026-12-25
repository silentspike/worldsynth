import assert from 'node:assert/strict';
import { test } from 'node:test';
import { readFileSync } from 'node:fs';

import { PAGE_BYTES, pageOf } from '../src/lib/utils/pages.ts';

const pagesOf = <T>(entries: T[], bytes?: number): T[][] => {
  const pages: T[][] = [];
  for (let from = 0; from < entries.length; from += pages.at(-1)!.length) pages.push(pageOf(entries, from, bytes));
  return pages;
};

test('a long answer goes out in pages that each fit into a message, and together they are all of it', () => {
  // 900 entries as get_layout has them, with names of more than one byte a letter: over 100 KB in one piece.
  const entries = Array.from({ length: 900 }, (_, i) => [`Rückkopplung ${i}`, { x: i, y: i, w: 40, h: 40, r: 'slider', tid: `knob-osc-${i}`, pid: i }]);
  assert.ok(new TextEncoder().encode(JSON.stringify(entries)).length > 65536);
  const pages = pagesOf(entries);
  assert.ok(pages.length > 1);
  for (const page of pages) assert.ok(new TextEncoder().encode(JSON.stringify(page)).length <= PAGE_BYTES + 2);
  assert.deepEqual(pages.flat(), entries);
});

test('an entry longer than a page goes out alone, and nothing after the end', () => {
  assert.deepEqual(pagesOf(['a'.repeat(50), 'b', 'c'], 10), [['a'.repeat(50)], ['b', 'c']]);
  assert.deepEqual(pageOf(['a'], 1), []);
});

test('the two answers that hold the whole window go out in pages', () => {
  const page = readFileSync(new URL('../src/lib/components/TestHarness.svelte', import.meta.url), 'utf8');
  assert.match(page, /sendOk\('get_layout', \{ layout: Object\.fromEntries\(pageOf\(laidOut, from\)\), count: laidOut\.length \}/);
  assert.match(page, /sendOk\('controls', \{ controls: pageOf\(taken\.controls, from\), /);
});
