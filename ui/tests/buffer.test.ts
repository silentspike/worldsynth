import { test } from 'node:test';
import assert from 'node:assert/strict';
import { bufferNow } from '../src/lib/utils/buffer.ts';

test('beside the row stands what the device keeps queued, and in a plugin the block of the host, whatever its size', () => {
  assert.equal(bufferNow(false, 128, 5.333), '5.3ms');
  for (const frames of [64, 480, 2048]) assert.equal(bufferNow(true, frames, 0), `${frames} smp`);
  assert.equal(bufferNow(true, 0, 0), '-');
});
