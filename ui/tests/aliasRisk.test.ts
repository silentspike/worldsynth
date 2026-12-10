// The alias risk of the quality meter: looked up, between the measured cells, never guessed.
// Run: node --test ui/tests/aliasRisk.test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { aliasRisk, grade, highestNote, stageDb, type AliasMap } from '../src/lib/utils/aliasRisk.ts';

const row = (c4: number, c6: number, c7: number, c8: number) => ({ '60': c4, '84': c6, '96': c7, '108': c8 });
const map: AliasMap = {
  notes: [60, 84, 96, 108],
  tiers: ['eco', 'high', 'ultra'],
  map: {
    saw: { '0': { eco: row(-95, -90, -85, -80), high: row(-95, -92, -90, -88), ultra: row(-95, -94, -93, -92) } },
    warp_fold: {
      '0.5': { eco: row(-80, -60, -50, -40), high: row(-90, -75, -65, -55), ultra: row(-95, -88, -80, -70) },
      '1': { eco: row(-70, -50, -40, -30), high: row(-85, -65, -55, -45), ultra: row(-92, -80, -72, -62) },
    },
    dist_fuzz: { '0.9': { eco: row(-75, -55, -45, -35), high: row(-85, -68, -58, -48), ultra: row(-90, -80, -72, -66) } },
  },
};

test('a cell measured is read as it is', () => {
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 96), -40);
  assert.equal(stageDb(map, 'warp_fold', 0.5, 'ultra', 108), -70);
});

test('between two notes the louder of them, between two amounts a line', () => {
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 90), -40); // C6 -50, C7 -40
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 84), -50); // on a measured note that note alone
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 85), -40);
  assert.equal(stageDb(map, 'warp_fold', 0.75, 'eco', 96), -45); // 0.5: -50, 1: -40
  assert.equal(stageDb(map, 'warp_fold', 0.25, 'eco', 60), -87.5); // saw -95, 0.5: -80
});

test('outside the grid: the nearest note, the last amount', () => {
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 36), -70);
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 120), -30);
  assert.equal(stageDb(map, 'dist_fuzz', 1, 'high', 108), -48);
});

test('the worst active stage gives the figure, and a stage the map lacks is named', () => {
  const got = aliasRisk(map, [
    { stage: 'warp_fold', amount: 0.5, label: 'Warp Fold' },
    { stage: 'dist_fuzz', amount: 0.9, label: 'Dist Fuzz' },
    { stage: 'dist_tube', amount: 0.9, label: 'Dist Tube' },
  ], 'eco', 108, ['FM']);
  assert.equal(got.db, -35);
  assert.equal(got.worst, 'Dist Fuzz');
  assert.equal(got.grade, 'harsh');
  assert.deepEqual(got.unmeasured, ['FM', 'Dist Tube']);
});

test('a higher tier gives the lower figure the engine measured for it', () => {
  const stages = [{ stage: 'warp_fold', amount: 1, label: 'Warp Fold' }];
  assert.equal(aliasRisk(map, stages, 'eco', 96).grade, 'audible');
  assert.equal(aliasRisk(map, stages, 'ultra', 96).grade, 'clean');
});

test('no note: nothing to judge; no stage: what the oscillator folds back alone', () => {
  assert.equal(aliasRisk(map, [], 'eco', null).grade, 'none');
  const alone = aliasRisk(map, [], 'eco', 108);
  assert.equal(alone.db, -80);
  assert.equal(alone.worst, 'oscillator');
  assert.equal(aliasRisk(map, [], 'eco', 108, [], false).db, null, 'no basic waveform: no figure, not the saw\'s');
  assert.equal(grade(-60), 'clean');
  assert.equal(grade(-40), 'audible');
  assert.equal(grade(-39.9), 'harsh');
});

test('the highest note of the engine\'s mask (note n at bit n % 8 of byte n / 8)', () => {
  const mask = new Uint8Array(16);
  assert.equal(highestNote(mask), null);
  mask[60 >> 3] |= 1 << (60 & 7);
  mask[72 >> 3] |= 1 << (72 & 7);
  assert.equal(highestNote(mask), 72);
  mask[127 >> 3] |= 1 << (127 & 7);
  assert.equal(highestNote(mask), 127);
});
