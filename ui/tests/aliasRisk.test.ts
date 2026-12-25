// The alias risk of the quality meter: looked up, between the measured cells, never guessed.
// Run: node --test ui/tests/aliasRisk.test.ts
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { aliasRisk, grade, highestNote, oscillatorStages, stageDb, type AliasMap, type OscState } from '../src/lib/utils/aliasRisk.ts';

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

test('outside the grid: under it the lowest note, over it no figure, the last amount', () => {
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 36), -70);
  assert.equal(stageDb(map, 'warp_fold', 1, 'eco', 109), null);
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

const SAW = 1, FM = 6, WAVETABLE = 7, FOLD = 7, CLIP = 8, BITCRUSH = 9;
const osc = (n: number, set: Partial<OscState> = {}): OscState => ({
  n, engine: SAW, level: 1, octave: 0, detune: 0, warps: [[0, 0], [0, 0]], sync: false, ring: false, xmodMode: 0, xmodAmount: 0, ...set });
const risk = (oscs: OscState[], tier: string, key: number | null) => {
  const { stages, unmeasured } = oscillatorStages('A', oscs);
  return aliasRisk(map, stages, tier, key, unmeasured);
};

test('no note: nothing to judge; no stage: what the oscillator folds back alone', () => {
  assert.equal(risk([osc(1)], 'eco', null).grade, 'none');
  const alone = risk([osc(1)], 'eco', 108);
  assert.equal(alone.db, -80);
  assert.equal(alone.worst, 'A osc 1');
  assert.equal(risk([osc(1, { engine: WAVETABLE })], 'eco', 108).db, null, 'no basic waveform: no figure, not the saw\'s');
  assert.deepEqual(risk([osc(1, { engine: FM }), osc(2, { level: 0, engine: FM, sync: true })], 'eco', 60).unmeasured, ['A FM']);
  assert.equal(grade(-60), 'clean');
  assert.equal(grade(-40), 'audible');
  assert.equal(grade(-39.9), 'harsh');
});

test('an oscillator is looked up at the pitch it sounds at, not at the key', () => {
  const fold: OscState['warps'] = [[FOLD, 1], [0, 0]];
  assert.equal(risk([osc(1, { warps: fold })], 'eco', 60).db, -70);
  assert.equal(risk([osc(1, { warps: fold, octave: 3 })], 'eco', 60).db, -40); // C4 sounds as C7
  assert.equal(risk([osc(1, { warps: fold, octave: -1 })], 'eco', 96).db, -50); // C7 as C6
  // Each at its own: the plain saw three octaves up says more than the fold beside it says less.
  assert.equal(risk([osc(1), osc(2, { octave: 3 })], 'eco', 60).db, -85);
  // The distortion hears all of them: the highest.
  assert.equal(oscillatorStages('A', [osc(1), osc(2, { octave: 2, detune: 80 }), osc(3, { octave: 3, level: 0 })]).shift, 25);
  const over = risk([osc(1, { octave: 3 })], 'eco', 100);
  assert.equal(over.db, null);
  assert.deepEqual(over.unmeasured, ['A osc 1 above C8']);
});

test('a bitcrush on oscillators 2 and 3 runs at 1x in every tier and is read at Eco', () => {
  const crush: OscState['warps'] = [[BITCRUSH, 1], [0, 0]];
  const cells = { ...map, map: { ...map.map, warp_bitcrush: { '1': { eco: row(-30, -25, -22, -20), high: row(-34, -29, -27, -24), ultra: row(-40, -35, -32, -30) } } } };
  const at = (n: number) => aliasRisk(cells, oscillatorStages('A', [osc(n, { warps: crush })]).stages, 'ultra', 96).db;
  assert.deepEqual([at(1), at(2), at(3)], [-32, -22, -22]);
  // A fold beside it leaves the path that was measured, on every oscillator.
  const both = oscillatorStages('A', [osc(2, { warps: [[FOLD, 1], [BITCRUSH, 1]] })]);
  assert.deepEqual([both.stages.map((s) => s.stage), both.unmeasured], [['warp_bitcrush'], ['A osc 2 warp fold beside a bitcrush']]);
});

test('an oscillator that is no longer the saw that was measured has no figure and is named', () => {
  const cases: [Partial<OscState>, string][] = [
    [{ sync: true }, 'hard sync'], [{ ring: true }, 'ring'], [{ xmodMode: 1, xmodAmount: 0.5 }, 'PM'], [{ xmodMode: 2, xmodAmount: 0.5 }, 'RM'],
    [{ xmodMode: 3, xmodAmount: 0.5 }, 'AM'], [{ sync: true, ring: true }, 'hard sync and ring'], [{ warps: [[1, 0.5], [0, 0]] }, 'phase warp'], [{ warps: [[CLIP, 0.5], [5, 0.5]] }, 'quantize'],
  ];
  for (const [set, said] of cases) {
    const alone = risk([osc(1, { level: 0 }), osc(2, { warps: [[FOLD, 1], [0, 0]], ...set })], 'ultra', 60);
    assert.equal(alone.db, null, said);
    assert.deepEqual(alone.unmeasured, [`A osc 2 ${said}`]);
    assert.equal(risk([osc(1), osc(2, set)], 'eco', 60).worst, 'A osc 1', 'the one beside it keeps its own');
  }
  assert.deepEqual(risk([osc(2, { xmodMode: 1, xmodAmount: 0 })], 'eco', 60).unmeasured, [], 'a modulation of nothing changes nothing');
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
