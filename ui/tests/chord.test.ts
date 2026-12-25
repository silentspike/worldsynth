import { test } from 'node:test';
import assert from 'node:assert/strict';
import { FIRST_CHORD, chordShown } from '../src/lib/utils/chord.ts';

test('the memory shows what a key plays: the key alone when it is on without a note', () => {
  assert.deepEqual(chordShown([0, 0, 0, 0, 0], true), [0]);
  assert.deepEqual(chordShown([0, 0, 0, 0, 0], false), FIRST_CHORD, 'off, it offers the chord ON begins with');
  for (const on of [true, false]) assert.deepEqual(chordShown([0, 7, 0, -12, 0], on), [0, 7, -12], 'a gap is no note');
});
