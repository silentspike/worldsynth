<script lang="ts">
  import { PARAM_REGISTRY, PARAM_GROUPS, type ParamMeta, type ParamGroup } from '$lib/params/registry';
  import { paramStore, inLayer } from '$lib/stores/params.svelte';
  import { compareRows, gridMove, rowOf, TABLE_COLUMNS, type SortKey, type SortRow } from '$lib/utils/paramTable';
  import { layerStore, LAYER_STRIDE, LAYER_NAMES } from '$lib/stores/layer.svelte';

  let { onclose }: { onclose: () => void } = $props();

  let searchQuery = $state('');
  let filterGroup = $state<ParamGroup | 'All'>('All');
  let sortKey = $state<SortKey>('group');
  let sortAsc = $state(true);
  // The row the keys stand on, by its parameter: sorted by the value, a row moves when it is set. Null: the first one.
  let focusId = $state<number | null>(null);
  let focusCol = $state(0);
  // The parameter being edited, by its number: the rows move under a value
  // sort while the engine pushes values, and the row index of the edit
  // pointed at another parameter by the time it was committed (#539).
  let editing = $state<{ id: number; min: number; max: number } | null>(null);
  let editValue = $state('');
  let touched = false; // whether anything was typed: a field left as it opened sets nothing

  const VALUE_COL = 1;

  // Check if multiple layers are enabled
  let multiLayer = $derived(layerStore.enabled.filter(Boolean).length > 1);

  interface DisplayRow {
    param: ParamMeta;
    layerIndex: number;
    resolvedId: number;
    displayLabel: string;
  }

  function sortRow(row: DisplayRow): SortRow {
    const { min, max, unit, group } = row.param;
    // Read only where it is asked for: else every value the engine pushes sorted the table again.
    const value = sortKey === 'value' ? paramStore.storedExact(row.resolvedId, 0) : 0;
    return { id: row.resolvedId, label: row.displayLabel, value, min, max, unit, group };
  }

  let filteredRows = $derived.by(() => {
    let rows: DisplayRow[] = [];
    const q = searchQuery.toLowerCase();

    for (const param of PARAM_REGISTRY) {
      if (filterGroup !== 'All' && param.group !== filterGroup) continue;
      if (q && !param.label.toLowerCase().includes(q)) continue;

      if (param.perLayer && multiLayer) {
        // Show one row per enabled layer
        for (let li = 0; li < layerStore.enabled.length; li++) {
          if (!layerStore.enabled[li]) continue;
          rows.push({
            param,
            layerIndex: li,
            resolvedId: param.id + li * LAYER_STRIDE,
            displayLabel: `${LAYER_NAMES[li]}:${param.label}`,
          });
        }
      } else {
        rows.push({
          param,
          layerIndex: 0,
          resolvedId: inLayer(param.id),
          displayLabel: param.label,
        });
      }
    }

    const keys = new Map(rows.map((row) => [row, sortRow(row)]));
    rows.sort((a, b) => compareRows(keys.get(a)!, keys.get(b)!, sortKey, sortAsc));

    return rows;
  });

  let focusRow = $derived(rowOf(filteredRows.map((row) => row.resolvedId), focusId));

  function standOn(rowIdx: number): void {
    focusId = filteredRows[rowIdx]?.resolvedId ?? null;
  }

  function formatValue(row: DisplayRow): string {
    const val = paramStore.storedExact(row.resolvedId, 0);
    const range = row.param.max - row.param.min;
    if (range >= 10) return Math.round(val).toString();
    if (range >= 1) return val.toFixed(1);
    return val.toFixed(2);
  }

  function toggleSort(key: SortKey): void {
    if (sortKey === key) {
      sortAsc = !sortAsc;
    } else {
      sortKey = key;
      sortAsc = true;
    }
  }

  function startEdit(rowIdx: number): void {
    const row = filteredRows[rowIdx];
    if (!row || editing?.id === row.resolvedId) return; // a double-click in the open field marks its number
    focusId = row.resolvedId;
    editing = { id: row.resolvedId, min: row.param.min, max: row.param.max };
    editValue = formatValue(row);
    touched = false;
  }

  // The grid has the keyboard from the start, and again after each edit.
  let grid = $state<HTMLTableElement>();
  $effect(() => grid?.focus({ preventScroll: true }));

  /** The field of a value has the keyboard as soon as it opens, what it holds selected: the first key types over it. */
  function takesKeys(field: HTMLInputElement): void {
    field.focus();
    field.select();
  }

  function commitEdit(): void {
    if (editing === null) return;
    const val = parseFloat(editValue.replace(',', '.'));
    if (touched && !isNaN(val)) paramStore.sendExact(editing.id, Math.max(editing.min, Math.min(editing.max, val)));
    editing = null;
  }

  // The keys of an open field end here: on the grid the same Enter would open it again, the same Escape close the table.
  function onFieldKeyDown(e: KeyboardEvent): void {
    e.stopPropagation();
    if (e.key === 'Enter') commitEdit();
    else if (e.key === 'Escape') editing = null;
    else return;
    e.preventDefault();
    grid?.focus({ preventScroll: true });
  }

  // The search field keeps its keys (Home, End and the arrows sideways move its cursor); down leads into the rows.
  function onSearchKeyDown(e: KeyboardEvent): void {
    if (e.key !== 'ArrowDown') return;
    e.preventDefault();
    focusId = null;
    grid?.focus({ preventScroll: true });
  }

  function onTableKeyDown(e: KeyboardEvent): void {
    if (e.key !== 'Escape') return;
    e.preventDefault();
    onclose();
  }

  function onGridKeyDown(e: KeyboardEvent): void {
    if (e.key === 'Enter' && focusCol === VALUE_COL) {
      startEdit(focusRow);
      e.preventDefault();
      return;
    }
    const to = gridMove(e.key, focusRow, focusCol, filteredRows.length);
    if (to === null) return;
    e.preventDefault();
    standOn(to[0]);
    focusCol = to[1];
    grid?.querySelector(`tbody tr:nth-child(${to[0] + 1})`)?.scrollIntoView({ block: 'nearest' });
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div class="param-table-overlay" data-testid="panel-param-table" onkeydown={onTableKeyDown}>
  <div class="param-table-header">
    <input
      type="text"
      class="param-search"
      data-testid="input-param-table-search"
      placeholder="Search..."
      bind:value={searchQuery}
      oninput={() => (focusId = null)}
      onkeydown={onSearchKeyDown}
      aria-label="Search parameters"
    />
    <select
      class="param-group-filter"
      data-testid="select-param-table-group"
      bind:value={filterGroup}
      onchange={() => (focusId = null)}
      aria-label="Filter by group"
    >
      <option value="All">All</option>
      {#each PARAM_GROUPS as g}
        <option value={g}>{g}</option>
      {/each}
    </select>
    <span class="param-count">{filteredRows.length} params</span>
    <button class="param-close" data-testid="btn-param-table-close" onclick={onclose} aria-label="Close parameter table">X</button>
  </div>

  <div class="param-table-scroll">
    <table
      class="param-grid"
      role="grid"
      tabindex="0"
      data-testid="grid-param-table"
      bind:this={grid}
      onkeydown={onGridKeyDown}
      aria-label="Parameter Table"
      aria-rowcount={filteredRows.length + 1}
    >
      <thead>
        <tr>
          {#each TABLE_COLUMNS as col (col.key)}
            <th
              role="columnheader"
              class="col-header"
              data-testid="btn-param-table-sort-{col.name.toLowerCase()}"
              class:sorted={sortKey === col.key}
              onclick={() => toggleSort(col.key)}
              aria-sort={sortKey !== col.key ? 'none' : sortAsc ? 'ascending' : 'descending'}
            >
              {col.name}
              {#if sortKey === col.key}
                <span class="sort-indicator">{sortAsc ? '\u25B2' : '\u25BC'}</span>
              {/if}
            </th>
          {/each}
        </tr>
      </thead>
      <tbody>
        {#each filteredRows as row, ri (row.resolvedId)}
          <tr
            class="param-row"
            data-testid="row-param-{row.resolvedId}"
            class:focused={focusRow === ri}
            onclick={() => standOn(ri)}
          >
            <td
              role="gridcell"
              class="cell cell-label"
              class:cell-focused={focusRow === ri && focusCol === 0}
              style:color={row.param.color}
            >{row.displayLabel}</td>
            <td
              role="gridcell"
              class="cell cell-value"
              class:cell-focused={focusRow === ri && focusCol === 1}
              data-testid="cell-param-value-{row.resolvedId}"
              data-test-text
              ondblclick={() => startEdit(ri)}
            >
              {#if editing?.id === row.resolvedId}
                <input
                  type="text"
                  inputmode="decimal"
                  class="value-edit"
                  data-testid="input-param-value"
                  bind:value={editValue}
                  oninput={() => (touched = true)}
                  onblur={commitEdit}
                  onkeydown={onFieldKeyDown}
                  use:takesKeys
                />
              {:else}
                {formatValue(row)}
              {/if}
            </td>
            <td role="gridcell" class="cell cell-num" class:cell-focused={focusRow === ri && focusCol === 2}>{row.param.min}</td>
            <td role="gridcell" class="cell cell-num" class:cell-focused={focusRow === ri && focusCol === 3}>{row.param.max}</td>
            <td role="gridcell" class="cell cell-unit" class:cell-focused={focusRow === ri && focusCol === 4}>{row.param.unit}</td>
            <td role="gridcell" class="cell cell-group" class:cell-focused={focusRow === ri && focusCol === 5}>{row.param.group}</td>
          </tr>
        {/each}
      </tbody>
    </table>
  </div>
</div>

<style>
/* ══ PARAMETERTABLE ════════════════════════════════════════
 * WAS: Parameter-Tabelle (alle Params als Liste)
 * STIL: .param-table
 * FIXIERT: Overlay
 * BODY: Param-Werte
 * ══════════════════════════════════════════════════════════ */
  .param-table-overlay {
    position: absolute;
    inset: 36px 0 0 0;
    z-index: 100;
    background: var(--bg-base);
    display: flex;
    flex-direction: column;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
  }

  .param-table-header {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 6px 12px;
    background: var(--bg-surface);
    border-bottom: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .param-search {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-primary);
    padding: 3px 8px;
    font-family: inherit;
    font-size: inherit;
    width: 180px;
  }

  .param-search:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .param-group-filter {
    appearance: none;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-primary);
    padding: 3px 24px 3px 8px;
    font-family: inherit;
    font-size: inherit;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 6px center;
  }

  .param-group-filter option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .param-count {
    color: var(--text-dim);
    margin-left: auto;
  }

  .param-close {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-secondary);
    padding: 2px 8px;
    font-family: inherit;
    font-size: inherit;
    font-weight: 700;
    cursor: pointer;
  }

  .param-close:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .param-table-scroll {
    flex: 1;
    overflow-y: auto;
    overflow-x: hidden;
  }

  .param-grid {
    width: 100%;
    border-collapse: collapse;
    outline: none; /* the cell that has the keyboard is outlined */
  }

  .col-header {
    position: sticky;
    top: 0;
    background: var(--bg-surface);
    border-bottom: 1px solid var(--border-subtle);
    padding: 4px 8px;
    text-align: left;
    color: var(--text-secondary);
    font-weight: 700;
    font-size: 0.625rem;
    letter-spacing: 0.08em;
    text-transform: uppercase;
    cursor: pointer;
    user-select: none;
    white-space: nowrap;
  }

  .col-header:hover {
    color: var(--text-primary);
  }

  .col-header.sorted {
    color: var(--color-osc);
  }

  .sort-indicator {
    font-size: 0.625rem;
    margin-left: 4px;
  }

  .param-row {
    scroll-margin-top: 24px; /* below the head, which stays in place */
    border-bottom: 1px solid color-mix(in srgb, var(--border-subtle) 40%, transparent);
    transition: background 0.08s ease;
  }

  .param-row:hover {
    background: color-mix(in srgb, var(--color-osc) 3%, transparent);
  }

  .param-row.focused {
    background: color-mix(in srgb, var(--color-osc) 8%, transparent);
  }

  .cell {
    padding: 3px 8px;
    color: var(--text-primary);
    white-space: nowrap;
  }

  .cell-focused {
    outline: 1px solid color-mix(in srgb, var(--color-osc) 50%, transparent);
    outline-offset: -1px;
  }

  .cell-label {
    font-weight: 600;
  }

  .cell-value {
    cursor: pointer;
    color: var(--text-primary);
    font-weight: 600;
  }

  .cell-value:hover {
    background: color-mix(in srgb, var(--color-osc) 10%, transparent);
  }

  .cell-num {
    color: var(--text-dim);
    font-size: 0.625rem;
  }

  .cell-unit {
    color: var(--text-dim);
  }

  .cell-group {
    color: var(--text-dim);
    font-size: 0.625rem;
    text-transform: uppercase;
    letter-spacing: 0.05em;
  }

  .value-edit {
    background: var(--bg-recessed);
    border: 1px solid var(--color-osc);
    border-radius: 3px;
    color: var(--text-primary);
    padding: 1px 4px;
    font-family: inherit;
    font-size: inherit;
    width: 80px;
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-osc) 30%, transparent);
  }

  .value-edit:focus {
    outline: none;
  }
</style>
