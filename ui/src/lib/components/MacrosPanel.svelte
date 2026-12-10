<script lang="ts">
  import { P } from '$lib/params/engine';
  /**
   * Macros Panel — 8 freely assignable macro knobs. WP-123
   */
  import Knob from '$lib/components/Knob.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import { macroNames } from '$lib/stores/macros.svelte';

  // Parameters 250 to 257 of the engine: each macro is a source of the
  // modulation matrix (rows M1 to M8 there). They used to be sent on 130 to
  // 137, where the engine keeps waveform, rate and depth of the second LFO.
  const MACRO_PARAM = P.macro_1;

  // What the engine holds, and what it gets while the popover is open.
  const readValues = () => Array.from({ length: 8 }, (_, i) => paramStore.stored(MACRO_PARAM + i, 0));
  let values = $state(readValues());
  follow(readValues, (v) => (values = v));
  const labels = macroNames;
  let editingLabel = $state<number | null>(null);

  function startEdit(idx: number): void {
    editingLabel = idx;
  }

  function finishEdit(idx: number, e: Event): void {
    const input = e.target as HTMLInputElement;
    macroNames[idx] = input.value || `Macro ${idx + 1}`;
    editingLabel = null;
  }
</script>

<div class="macros-panel" role="group" aria-label="Macro Controls">
  <span class="macros-title">MACROS</span>
  <div class="macros-grid">
    {#each Array(8) as _, i (i)}
      <div class="macro-slot" data-testid="btn-macro-{i}">
        <Knob
          label={labels[i]}
          paramId={MACRO_PARAM + i}
          bind:value={values[i]}
          color="var(--color-master)"
          defaultValue={0}
        />
        {#if editingLabel === i}
          <input
            class="label-edit"
            data-testid="input-macro-name-{i}"
            type="text"
            value={labels[i]}
            onblur={(e) => finishEdit(i, e)}
            onkeydown={(e) => { if (e.key === 'Enter') (e.target as HTMLInputElement).blur(); }}
          />
        {:else}
          <!-- svelte-ignore a11y_no_static_element_interactions -->
          <span
            class="macro-label"
            data-testid="label-macro-{i}"
            data-test-text
            ondblclick={() => startEdit(i)}
            title="Double-click to rename"
          >{labels[i]}</span>
        {/if}
      </div>
    {/each}
  </div>
</div>

<style>
/* ══ MACROSPANEL ═══════════════════════════════════════════
 * WAS: Macro-Knobs Panel (Popover)
 * STIL: .macros-panel
 * FIXIERT: Popover-Overlay
 * BODY: Macro-Werte
 * ══════════════════════════════════════════════════════════ */
  .macros-panel {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px;
    min-width: 340px;
  }

  .macros-title {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-master);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-master) 40%, transparent);
    border-bottom: 1px solid var(--border-subtle);
    padding-bottom: 6px;
  }

  .macros-grid {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 8px;
  }

  .macro-slot {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 2px;
  }

  /* Hide Knob's built-in label — we use our own renameable label below */
  .macro-slot :global(.knob-label) {
    display: none;
  }

  .macro-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-secondary);
    cursor: default;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    max-width: 72px;
    text-align: center;
  }

  .label-edit {
    width: 72px;
    background: var(--bg-recessed);
    border: 1px solid var(--color-master);
    border-radius: 2px;
    color: var(--text-primary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    text-align: center;
    padding: 2px 4px;
    outline: none;
  }
</style>
