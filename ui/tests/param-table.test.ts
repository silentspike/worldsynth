// Every head of the parameter table sorts by what its column shows. Min, Max and Unit all sorted by the parameter's number.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { compareRows, gridMove, rowOf, TABLE_COLUMNS, type SortKey, type SortRow } from '../src/lib/utils/paramTable.ts';

// No two columns put these in the same order, and none in that of the numbers.
const ROWS: SortRow[] = [
  { id: 1, label: 'Cutoff', value: 900, min: 20, max: 20000, unit: 'Hz', group: 'Filter' },
  { id: 2, label: 'Attack', value: 5, min: 30, max: 10000, unit: 'ms', group: 'Envelope' },
  { id: 3, label: 'Pan', value: 0, min: -1, max: 1, unit: '', group: 'Master' },
  { id: 4, label: 'Drive', value: 12, min: 0, max: 24, unit: 'dB', group: 'Distortion' },
];

const sorted = (key: SortKey, ascending: boolean) => [...ROWS].sort((a, b) => compareRows(a, b, key, ascending)).map((r) => r.id);

test('each column sorts by its own content, up and down', () => {
  const up: Record<SortKey, number[]> = {
    label: [2, 1, 4, 3], value: [3, 2, 4, 1], min: [3, 4, 1, 2], max: [3, 4, 2, 1], unit: [4, 1, 2, 3], group: [4, 2, 1, 3],
  };
  for (const { key } of TABLE_COLUMNS) {
    assert.deepEqual(sorted(key, true), up[key], key);
    if (key !== 'unit') assert.deepEqual(sorted(key, false), [...up[key]].reverse(), `${key}, down`);
  }
});

test('a parameter without a unit comes last, either way', () => {
  assert.deepEqual(sorted('unit', false), [2, 1, 4, 3]);
});

test('no two heads share a key: only the one that was clicked shows its arrow', () => {
  assert.equal(new Set(TABLE_COLUMNS.map((c) => c.key)).size, TABLE_COLUMNS.length);
});

test('rows alike in the column go by their number', () => {
  const [a, b] = [{ ...ROWS[0], id: 9 }, { ...ROWS[0], id: 7, label: 'Other' }];
  for (const key of ['min', 'max', 'unit', 'group', 'value'] as const) assert.ok(compareRows(a, b, key, true) > 0, key);
});

test('the keys lead from cell to cell and stop at the edges', () => {
  const last = TABLE_COLUMNS.length - 1;
  assert.deepEqual(['ArrowDown', 'ArrowUp', 'ArrowRight', 'ArrowLeft', 'Home', 'End'].map((key) => gridMove(key, 2, 1, 9)),
    [[3, 1], [1, 1], [2, 2], [2, 0], [0, 1], [8, 1]]);
  assert.deepEqual([gridMove('ArrowDown', 8, 0, 9), gridMove('ArrowUp', 0, 0, 9), gridMove('ArrowRight', 0, last, 9), gridMove('ArrowLeft', 0, 0, 9)],
    [[8, 0], [0, 0], [0, last], [0, 0]]);
  assert.equal(gridMove('a', 2, 1, 9), null);
});

test('where a search left fewer rows the keys go on from the last, and in none nothing breaks', () => {
  assert.deepEqual([gridMove('ArrowUp', 40, 1, 3), gridMove('ArrowDown', 40, 1, 3)], [[1, 1], [2, 1]]);
  assert.deepEqual([gridMove('ArrowDown', 0, 1, 0), gridMove('End', 0, 1, 0)], [[0, 1], [0, 1]]);
});

test('the keys stay on their parameter when setting it moves its row', () => {
  const order = (rows: SortRow[]) => [...rows].sort((a, b) => compareRows(a, b, 'value', true)).map((r) => r.id);
  assert.equal(rowOf(order(ROWS), 2), 1);
  assert.equal(rowOf(order(ROWS.map((r) => (r.id === 2 ? { ...r, value: 5000 } : r))), 2), 3);
  assert.deepEqual([rowOf([1, 3], 2), rowOf([], 2), rowOf([1, 3], null)], [0, 0, 0]);
});

test('a field that opens holds its row, also the first one, on which the keys stand without having been led there', () => {
  const text = readFileSync(new URL('../src/lib/components/ParameterTable.svelte', import.meta.url), 'utf8');
  const start = text.slice(text.indexOf('function startEdit'), text.indexOf('function takesKeys'));
  assert.match(start, /focusId = row\.resolvedId;/);
});
