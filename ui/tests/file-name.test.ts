// A file the engine names without its folder against the path asked for here.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { sameFile } from '../src/lib/utils/file-name.ts';

test('a path and its name are the same file, another name or none is not', () => {
  assert.equal(sameFile('/x/y/speech.wav', 'speech.wav'), true);
  assert.equal(sameFile('speech.wav', 'speech.wav'), true);
  assert.equal(sameFile('/x/y/speech.wav', 'h.wav'), false);
  assert.equal(sameFile('/x/y/speech.wav', null), false);
  assert.equal(sameFile('', 'speech.wav'), false);
  assert.equal(sameFile('', null), true);
});
