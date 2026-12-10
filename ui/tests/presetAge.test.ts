// node --test ui/tests/. A preset is older than the format the engine names, not than a number written down here.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { isOlder } from '../src/lib/utils/presetAge.ts';

test('a preset of the user in any earlier format is older, one of today is not', () => {
  for (const format of [2, 3, 4]) {
    for (let version = 1; version <= format; version++) {
      assert.equal(isOlder({ bank: 'user', version }, format), version < format, `version ${version} of format ${format}`);
    }
  }
});

test('a factory preset cannot be rewritten, so it is never told as older', () => {
  assert.equal(isOlder({ bank: 'factory', version: 1 }, 3), false);
});
