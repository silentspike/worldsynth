<script lang="ts">
  import { P } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';

  const QUALITY_PARAM_ID = P.quality_tier; // WP-187: quality_tier (0=eco, 1=high, 2=ultra)

  // `note` stands in the strip beside the CPU meter and has to fit it (the
  // whole sentence pushed the meter's breakdown out of the strip); the
  // sentence is the button's tooltip.
  const modes = [
    { id: 0, label: 'ECO', note: '1x', tooltip: 'No oversampling, least CPU' },
    { id: 1, label: 'HIGH', note: '2x OS', tooltip: '2x oversampling at the nonlinear stages' },
    { id: 2, label: 'ULTRA', note: '4x OS', tooltip: '4x oversampling at the nonlinear stages' },
  ] as const;

  // Read from the parameter store: the switch shows the tier of the engine.
  let activeMode = $derived(Math.min(2, Math.max(0, Math.round(paramStore.stored(QUALITY_PARAM_ID, 0)))));

  let activeDescription = $derived(modes[activeMode].note);

  function setMode(id: number): void {
    paramStore.send(QUALITY_PARAM_ID, id);
  }
</script>

<div class="quality-governor">
  <div class="qg-toggle" role="radiogroup" aria-label="Quality Tier" data-testid="select-quality-tier">
    {#each modes as mode}
      <button
        role="radio"
        aria-checked={activeMode === mode.id}
        class="qg-btn"
        class:active={activeMode === mode.id}
        onclick={() => setMode(mode.id)}
        title={mode.tooltip}
        data-testid="btn-quality-{mode.label.toLowerCase()}"
        data-param-id={QUALITY_PARAM_ID} data-value={mode.id}
      >
        {mode.label}
      </button>
    {/each}
  </div>
  <span class="qg-desc">{activeDescription}</span>
</div>

<style>
/* ══ QUALITYGOVERNOR ═══════════════════════════════════════
 * WAS: Oversampling/Quality Mode Auswahl
 * STIL: .quality-governor, .quality-mode
 * FIXIERT: Monitor-Strip, Höhe 19px
 * BODY: Quality-Modus (LIVE/STD/HQ)
 * ══════════════════════════════════════════════════════════ */
  .quality-governor {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .qg-toggle {
    display: flex;
    gap: 1px;
    background: var(--border-subtle);
    border-radius: 4px;
    overflow: hidden;
  }

  .qg-desc {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-dim);
    white-space: nowrap;
  }

  .qg-btn {
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 7px;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .qg-btn:hover {
    color: var(--text-secondary);
  }

  .qg-btn.active {
    background: color-mix(in srgb, var(--color-master) 15%, var(--bg-recessed));
    color: var(--color-master);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-master) 20%, transparent);
  }

  .qg-btn:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: -1px;
  }
</style>
