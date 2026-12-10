<script lang="ts">
  /**
   * Randomizer — Selective/Constrained parameter randomization
   * with group selection and parameter locks. WP-123
   */
  import { paramStore } from '$lib/stores/params.svelte';
  import type { ParamGroup } from '$lib/params/registry';
  import { SOUND_PARAMS, moved } from '$lib/params/vary';

  // The groups of the registry, each control within its range and on its
  // steps (#539): the list of numbers held every value to 0..1 (the cutoff
  // below 1 Hz, the switches anywhere), and "Mod" was the EQ bands.
  const GROUPS: { label: string; group: ParamGroup }[] = [
    { label: 'OSC', group: 'OSC' },
    { label: 'Filter', group: 'Filter' },
    { label: 'Env', group: 'Envelope' },
    { label: 'LFO', group: 'LFO' },
    { label: 'FX', group: 'FX' },
  ];

  let groupEnabled = $state(GROUPS.map(() => true));
  let amount = $state(0.5);
  let constraint = $state(0.3);
  let lockedParams = $state<number[]>([]);

  /** Varies the layer shown (send and get are the active layer's). */
  function randomize(): void {
    // The share of its range a control may move either way; a choice is
    // drawn anew with this chance.
    const share = amount * (1 - constraint);
    for (let g = 0; g < GROUPS.length; g++) {
      if (!groupEnabled[g]) continue;
      for (const meta of SOUND_PARAMS) {
        if (meta.group !== GROUPS[g].group || lockedParams.includes(meta.id)) continue;
        const current = paramStore.stored(meta.id, meta.defaultValue);
        const next = moved(meta, current, share);
        if (next !== current) paramStore.send(meta.id, next);
      }
    }
  }

  function toggleGroup(idx: number): void {
    groupEnabled = groupEnabled.map((v, i) => (i === idx ? !v : v));
  }

  function removeLock(paramId: number): void {
    lockedParams = lockedParams.filter((p) => p !== paramId);
  }
</script>

<div class="randomizer" role="group" aria-label="Randomizer Settings">
  <span class="rand-title">RANDOMIZE</span>

  <div class="group-grid">
    {#each GROUPS as group, i (group.label)}
      <label class="group-check">
        <input
          type="checkbox"
          checked={groupEnabled[i]}
          onchange={() => toggleGroup(i)}
          data-testid="input-rand-{group.label.toLowerCase()}"
        />
        <span>{group.label}</span>
      </label>
    {/each}
  </div>

  <div class="rand-slider">
    <span class="slider-label">Amount</span>
    <input
      type="range"
      min="0"
      max="1"
      step="0.01"
      bind:value={amount}
      aria-label="Randomize Amount"
      data-testid="input-rand-amount"
    />
    <span class="slider-value">{Math.round(amount * 100)}%</span>
  </div>

  <div class="rand-slider">
    <span class="slider-label">Constrain</span>
    <input
      type="range"
      min="0"
      max="1"
      step="0.01"
      bind:value={constraint}
      aria-label="Constraint Amount"
      data-testid="input-rand-constraint"
    />
    <span class="slider-value">{Math.round(constraint * 100)}%</span>
  </div>

  {#if lockedParams.length > 0}
    <div class="locked-list">
      <span class="slider-label">Locked</span>
      <div class="lock-tags">
        {#each lockedParams as paramId (paramId)}
          <button class="lock-tag" data-testid="btn-rand-unlock-{paramId}" onclick={() => removeLock(paramId)} aria-label="Unlock parameter {paramId}">
            P{paramId} <span class="x">&times;</span>
          </button>
        {/each}
      </div>
    </div>
  {/if}

  <button class="randomize-btn" onclick={randomize} aria-label="Randomize Parameters" data-testid="btn-rand-go">
    RANDOMIZE
  </button>
</div>

<style>
/* ══ RANDOMIZER ════════════════════════════════════════════
 * WAS: Zufalls-Preset-Generator (Popover)
 * STIL: .randomizer
 * FIXIERT: Popover-Overlay
 * BODY: Randomize-Parameter
 * ══════════════════════════════════════════════════════════ */
  .randomizer {
    display: flex;
    flex-direction: column;
    gap: 6px;
    padding: 8px;
    min-width: 180px;
  }

  .rand-title {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--text-dim);
    text-transform: uppercase;
    border-bottom: 1px solid var(--border-subtle);
    padding-bottom: 4px;
  }

  .group-grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 3px;
  }

  .group-check {
    display: flex;
    align-items: center;
    gap: 4px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-secondary);
    cursor: pointer;
  }

  .group-check input[type="checkbox"] {
    width: 12px;
    height: 12px;
    accent-color: var(--color-mod);
    cursor: pointer;
  }

  .rand-slider {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .slider-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-dim);
    /* "Constrain" needs 58 px; at 48 its last letter lay under the slider. */
    width: 60px;
    flex-shrink: 0;
  }

  .rand-slider input[type="range"] {
    flex: 1;
    height: 4px;
    accent-color: var(--color-mod);
    cursor: pointer;
  }

  .slider-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-secondary);
    width: 28px;
    text-align: right;
  }

  .locked-list {
    display: flex;
    align-items: flex-start;
    gap: 4px;
  }

  .lock-tags {
    display: flex;
    flex-wrap: wrap;
    gap: 2px;
  }

  .lock-tag {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 1px 4px;
    cursor: pointer;
    display: flex;
    align-items: center;
    gap: 2px;
    transition: all 0.1s ease;
  }

  .lock-tag:hover {
    border-color: var(--color-osc);
    color: var(--color-osc);
  }

  .lock-tag .x {
    font-size: 0.625rem;
    line-height: 1;
  }

  .randomize-btn {
    margin-top: 2px;
    padding: 4px 8px;
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    border: 1px solid color-mix(in srgb, var(--color-mod) 30%, transparent);
    border-radius: 4px;
    color: var(--color-mod);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .randomize-btn:hover {
    background: color-mix(in srgb, var(--color-mod) 25%, var(--bg-recessed));
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-mod) 20%, transparent);
  }

  .randomize-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }
</style>
