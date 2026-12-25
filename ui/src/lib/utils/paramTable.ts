/** The columns of the parameter table, and the order a click on each of their heads gives. */

export const TABLE_COLUMNS = [
  { name: 'Parameter', key: 'label' },
  { name: 'Value', key: 'value' },
  { name: 'Min', key: 'min' },
  { name: 'Max', key: 'max' },
  { name: 'Unit', key: 'unit' },
  { name: 'Group', key: 'group' },
] as const;

export type SortKey = (typeof TABLE_COLUMNS)[number]['key'];

/** What a row shows, as far as the order asks for it. */
export interface SortRow {
  id: number;
  label: string;
  value: number;
  min: number;
  max: number;
  unit: string;
  group: string;
}

/** The order of two rows by one column; rows alike in it go by their number. One without a unit comes last, either way. */
export function compareRows(a: SortRow, b: SortRow, key: SortKey, ascending: boolean): number {
  if (key === 'unit' && !a.unit !== !b.unit) return a.unit ? -1 : 1;
  const x = a[key];
  const y = b[key];
  const order = (typeof x === 'string' ? x.localeCompare(y as string) : x - (y as number)) || a.id - b.id;
  return ascending ? order : -order;
}

/** Where a key leads from a cell of the grid: [row, column], or null for a key that leads nowhere. A search may have left
 *  fewer rows than the one it stands on. */
export function gridMove(key: string, row: number, column: number, rows: number): [number, number] | null {
  const last = Math.max(0, rows - 1);
  const from = Math.min(row, last);
  switch (key) {
    case 'ArrowDown': return [Math.min(from + 1, last), column];
    case 'ArrowUp': return [Math.max(from - 1, 0), column];
    case 'ArrowRight': return [from, Math.min(column + 1, TABLE_COLUMNS.length - 1)];
    case 'ArrowLeft': return [from, Math.max(column - 1, 0)];
    case 'Home': return [0, column];
    case 'End': return [last, column];
    default: return null;
  }
}

/** Where the row of a parameter is in the order shown; the first row when it is not there. */
export function rowOf(ids: readonly number[], id: number | null): number {
  return id === null ? 0 : Math.max(0, ids.indexOf(id));
}
