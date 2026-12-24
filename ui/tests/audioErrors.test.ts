import assert from 'node:assert/strict';
import { test } from 'node:test';
import { readFileSync } from 'node:fs';

import { addReport, countLabel, describeReports, totalReports, type AudioErrors } from '../src/lib/utils/audioErrors.ts';

test('reports of one kind add up, kinds stay apart, and each is named', () => {
  let errors: AudioErrors = {};
  assert.equal(totalReports(errors), 0);
  assert.match(describeReports(errors), /^No fault/);
  errors = addReport(errors, { code: 'nan_detected', reports: 3 });
  errors = addReport(errors, { code: 'nan_detected', reports: 16 });
  errors = addReport(errors, { code: 'buffer_underrun', reports: 1 });
  assert.equal(totalReports(errors), 20);
  assert.deepEqual(describeReports(errors).split('\n').map((line) => line.split(' ')[0]), ['19', '1']);
});

test('the header counts to 999, the text goes on', () => {
  assert.deepEqual([0, 999, 1000, 1350000].map((n) => countLabel({ nan_detected: n })), ['0', '999', '999+', '999+']);
  assert.match(describeReports({ nan_detected: 1350000 }), /^1350000 /);
});

test('a message that is none changes nothing', () => {
  const errors = addReport({}, { code: 'nan_detected', reports: 2 });
  for (const msg of [{}, { code: 'nan_detected' }, { code: 5, reports: 1 }, { code: 'x', reports: 0 }, { code: 'x', reports: -1 }, { code: 'x', reports: NaN }, { code: 'x', reports: '3' }]) {
    assert.equal(addReport(errors, msg), errors);
  }
});

test('every kind the engine has is told in words', () => {
  const source = readFileSync(new URL('../../src/platform/error_queue.zig', import.meta.url), 'utf8');
  const kinds = source.match(/pub const AudioError = enum\(u8\) \{([^}]*)\}/)![1].split(',').map((kind) => kind.trim()).filter(Boolean);
  assert.ok(kinds.length >= 6);
  for (const kind of kinds) assert.doesNotMatch(describeReports({ [kind]: 1 }), new RegExp(kind));
});
