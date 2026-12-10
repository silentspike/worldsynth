<script lang="ts">
  import { PARAM_REGISTRY, PARAM_GROUPS, type ParamMeta, type ParamGroup } from '$lib/params/registry';
  import { paramStore, inLayer } from '$lib/stores/params.svelte';
  import { layerStore, LAYER_STRIDE, LAYER_NAMES } from '$lib/stores/layer.svelte';

  let { onclose }: { onclose: () => void } = $props();

  let searchQuery = $state('');
  let filterGroup = $state<ParamGroup | 'All'>('All');
  let sortKey = $state<'label' | 'id' | 'group' | 'value'>('group');
  let sortAsc = $state(true);
  let focusRow = $state(0);
  let focusCol = $state(0);
  // The parameter being edited, by its number: the rows move under a value
  // sort while the engine pushes values, and the row index of the edit
  // pointed at another parameter by the time it was committed (#539).
  let editing = $state<{ id: number; min: number; max: number } | null>(null);
  let editValue = $state('');

  const VALUE_COL = 1;
  const COLUMNS = ['Parameter', 'Value', 'Min', 'Max', 'Unit', 'Group'] as const;

  // Check if multiple layers are enabled
  let multiLayer = $derived(layerStore.enabled.filter(Boolean).length > 1);

  interface DisplayRow {
    param: ParamMeta;
    layerIndex: number;
    resolvedId: number;
    displayLabel: string;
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

    // Sort
    rows.sort((a, b) => {
      let cmp = 0;
      switch (sortKey) {
        case 'label':
          cmp = a.displayLabel.localeCompare(b.displayLabel);
          break;
        case 'id':
          cmp = a.resolvedId - b.resolvedId;
          break;
        case 'group':
          cmp = a.param.group.localeCompare(b.param.group) || a.resolvedId - b.resolvedId;
          break;
        case 'value':
          cmp = paramStore.storedExact(a.resolvedId, 0) - paramStore.storedExact(b.resolvedId, 0);
          break;
      }
      return sortAsc ? cmp : -cmp;
    });

    return rows;
  });

  function formatValue(row: DisplayRow): string {
    const val = paramStore.storedExact(row.resolvedId, 0);
    const range = row.param.max - row.param.min;
    if (range >= 10) return Math.round(val).toString();
    if (range >= 1) return val.toFixed(1);
    return val.toFixed(2);
  }

  function toggleSort(key: typeof sortKey): void {
    if (sortKey === key) {
      sortAsc = !sortAsc;
    } else {
      sortKey = key;
      sortAsc = true;
    }
  }

  function startEdit(rowIdx: number): void {
    const row = filteredRows[rowIdx];
    if (!row) return;
    editing = { id: row.resolvedId, min: row.param.min, max: row.param.max };
    editValue = formatValue(row);
  }

  function commitEdit(): void {
    if (editing === null) return;
    const val = parseFloat(editValue);
    if (!isNaN(val)) paramStore.sendExact(editing.id, Math.max(editing.min, Math.min(editing.max, val)));
    editing = null;
  }

  function cancelEdit(): void {
    editing = null;
  }

  function onGridKeyDown(e: KeyboardEvent): void {
    if (editing !== null) {
      if (e.key === 'Enter') { commitEdit(); e.preventDefault(); }
      else if (e.key === 'Escape') { cancelEdit(); e.preventDefault(); }
      return;
    }

    switch (e.key) {
      case 'ArrowDown':
        focusRow = Math.min(focusRow + 1, filteredRows.length - 1);
        e.preventDefault();
        break;
      case 'ArrowUp':
        focusRow = Math.max(focusRow - 1, 0);
        e.preventDefault();
        break;
      case 'ArrowRight':
        focusCol = Math.min(focusCol + 1, COLUMNS.length - 1);
        e.preventDefault();
        break;
      case 'ArrowLeft':
        focusCol = Math.max(focusCol - 1, 0);
        e.preventDefault();
        break;
      case 'Enter':
        if (focusCol === VALUE_COL) {
          startEdit(focusRow);
          e.preventDefault();
        }
        break;
      case 'Escape':
        onclose();
        e.preventDefault();
        break;
      case 'Home':
        focusRow = 0;
        e.preventDefault();
        break;
      case 'End':
        focusRow = filteredRows.length - 1;
        e.preventDefault();
        break;
    }
  }
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div class="param-table-overlay" data-testid="panel-param-table" onkeydown={onGridKeyDown}>
  <div class="param-table-header">
    <input
      type="text"
      class="param-search"
      data-testid="input-param-table-search"
      placeholder="Search..."
      bind:value={searchQuery}
      aria-label="Search parameters"
    />
    <select
      class="param-group-filter"
      data-testid="select-param-table-group"
      bind:value={filterGroup}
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
      aria-label="Parameter Table"
      aria-rowcount={filteredRows.length + 1}
    >
      <thead>
        <tr>
          {#each COLUMNS as col, ci (ci)}
            <th
              role="columnheader"
              class="col-header"
              data-testid="btn-param-table-sort-{col.toLowerCase()}"
              class:sorted={sortKey === (['label', 'value', 'id', 'id', 'id', 'group'][ci] as typeof sortKey)}
              onclick={() => {
                const key = (['label', 'value', 'id', 'id', 'id', 'group'] as const)[ci];
                toggleSort(key);
              }}
              aria-sort={sortKey === (['label', 'value', 'id', 'id', 'id', 'group'][ci] as typeof sortKey)
                ? (sortAsc ? 'ascending' : 'descending')
                : 'none'}
            >
              {col}
              {#if sortKey === (['label', 'value', 'id', 'id', 'id', 'group'][ci])}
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
            onclick={() => focusRow = ri}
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
                  type="number"
                  class="value-edit"
                  data-testid="input-param-value"
                  bind:value={editValue}
                  onblur={commitEdit}
                  onkeydown={(e) => {
                    // Enter takes the value, Escape leaves the parameter as it was.
                    if (e.key === 'Enter') commitEdit();
                    else if (e.key === 'Escape') editing = null;
                  }}
                  min={row.param.min}
                  max={row.param.max}
                  step={row.param.step}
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
