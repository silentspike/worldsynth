<script lang="ts">
  import { paramStore } from '$lib/stores/params.svelte';
  import type { ParamMeta } from '$lib/params/registry';
  import { SOUND_PARAMS, byRatio, held, isChoice, position } from '$lib/params/vary';
  import { view } from '$lib/stores/view.svelte';

  let { onswitch }: { onswitch?: () => void } = $props();

  // What the breeder varies is the sound of the layer shown (#510): the
  // controls of the registry, each within its range and on its steps. It
  // took every value of the store, moved it and held it to 0..1, and sent
  // all of them: the cutoff ended below 1 Hz, the tempo at the bottom, the
  // switches anywhere, and with the layers every layer and the engine's own.
  // What is varied and how is shared with the randomizer (params/vary.ts).
  const GENES: ParamMeta[] = SOUND_PARAMS;

  function mutate(meta: ParamMeta, value: number, rate: number, deep: boolean): number {
    if (isChoice(meta)) {
      // Quick leaves the choices (waveforms, types, octaves) as they are;
      // deep moves one now and then by a step.
      if (!deep || Math.random() >= rate * 0.5) return held(meta, value);
      return held(meta, value + (Math.random() < 0.5 ? -meta.step : meta.step));
    }
    const amount = (Math.random() - 0.5) * rate * 0.5;
    if (byRatio(meta)) return held(meta, value * Math.pow(meta.max / meta.min, amount));
    return held(meta, value + amount * (meta.max - meta.min));
  }

  interface Child {
    id: number;
    selected: boolean;
    playing: boolean;
    /** Values by the number of the parameter in a layer. */
    params: Record<number, number>;
  }

  let children = $state<Child[]>(
    Array.from({ length: 8 }, (_, i) => ({
      id: i, selected: false, playing: false, params: {}
    }))
  );
  let generation = $state(0);
  let seeded = $state(false);

  function seedFromCurrent(): void {
    const deep = view.breedMode === 'deep';
    children = children.map((_, i) => {
      const params: Record<number, number> = {};
      for (const meta of GENES) {
        params[meta.id] = mutate(meta, paramStore.stored(meta.id, meta.defaultValue), view.mutation, deep);
      }
      return { id: i, selected: false, playing: false, params };
    });
    seeded = true;
    generation = 0;
  }

  function breed(): void {
    const parents = children.filter(c => c.selected);
    if (parents.length < 1) return;
    const deep = view.breedMode === 'deep';
    generation++;
    children = children.map((_, i) => {
      const parentA = parents[Math.floor(Math.random() * parents.length)];
      const parentB = parents[Math.floor(Math.random() * parents.length)];
      const params: Record<number, number> = {};
      for (const meta of GENES) {
        // Each control from one parent or the other, then mutated.
        const from = Math.random() < 0.5 ? parentA : parentB;
        const inherited = from.params[meta.id] ?? paramStore.stored(meta.id, meta.defaultValue);
        params[meta.id] = mutate(meta, inherited, view.mutation, deep);
      }
      return { id: i, selected: false, playing: false, params };
    });
  }

  function play(idx: number): void {
    children.forEach(c => c.playing = false);
    children[idx].playing = true;
    // Into the layer shown, changed values only.
    for (const meta of GENES) {
      const value = children[idx].params[meta.id];
      if (value === undefined || value === paramStore.stored(meta.id, NaN)) continue;
      paramStore.send(meta.id, value);
    }
  }

  function toggleSelect(idx: number): void {
    children[idx].selected = !children[idx].selected;
    children = [...children];
  }

  let selectedCount = $derived(children.filter(c => c.selected).length);
  /** Four controls the cells show as bars (where each stands in its range). */
  const SHOWN = GENES.filter((m) => !isChoice(m)).slice(0, 4);
</script>

<div class="breeder" role="group" aria-label="Genetic Breeder">
  <div class="breeder-header">
    {#if onswitch}
      <button class="nav-label" aria-label="Show Mod Matrix" data-testid="btn-breed-to-mod" onclick={onswitch}>MOD MATRIX</button>
      <span class="nav-sep"> / </span>
    {/if}
    <span class="nav-label active">BREED</span>
    <span class="gen-badge">G{generation}</span>
    <div class="mode-toggle" role="radiogroup" aria-label="Breed mode">
      <button
        class="mode-btn"
        data-testid="radio-breed-mode-quick"
        title="Quick: the continuous controls only"
        class:active={view.breedMode === 'quick'}
        role="radio"
        aria-checked={view.breedMode === 'quick'}
        onclick={() => view.breedMode = 'quick'}
      >Q</button>
      <button
        class="mode-btn"
        data-testid="radio-breed-mode-deep"
        title="Deep: the choices too (waveforms, types, octaves), a step at a time"
        class:active={view.breedMode === 'deep'}
        role="radio"
        aria-checked={view.breedMode === 'deep'}
        onclick={() => view.breedMode = 'deep'}
      >D</button>
    </div>
  </div>

  {#if !seeded}
    <div class="seed-area">
      <button class="seed-btn" aria-label="Seed from current" data-testid="btn-breed-seed" onclick={seedFromCurrent}>SEED</button>
    </div>
  {:else}
    <div class="breed-grid">
      {#each children as child, i}
        <div
          class="breed-cell"
          class:selected={child.selected}
          class:playing={child.playing}
        >
          <div class="cell-bars">
            {#each SHOWN as meta (meta.id)}
              <div class="bar" style:height="{Math.round(position(meta, child.params[meta.id] ?? meta.defaultValue) * 100)}%"></div>
            {/each}
          </div>
          <div class="cell-actions">
            <button
              class="cell-btn"
              class:active={child.playing}
              aria-label="Play Child {i + 1}"
              aria-pressed={child.playing}
              data-testid="btn-breed-play-{i}"
              onclick={() => play(i)}
            >&#9654;</button>
            <button
              class="cell-btn sel-btn"
              class:active={child.selected}
              aria-label="Select Child {i + 1}"
              aria-pressed={child.selected}
              data-testid="btn-breed-select-{i}"
              onclick={() => toggleSelect(i)}
            >{child.selected ? 'P' : 'S'}</button>
          </div>
        </div>
      {/each}
    </div>

    <div class="breed-footer">
      <input
        type="range"
        class="mut-slider"
        min="0"
        max="1"
        step="0.01"
        bind:value={view.mutation}
        aria-label="Mutation rate"
        data-testid="input-breed-mutation"
        title="Mutation {Math.round(view.mutation * 100)}%"
      />
      <button
        class="breed-btn"
        aria-label="Breed new generation"
        data-testid="btn-breed-go"
        disabled={selectedCount < 1}
        onclick={breed}
      >BREED</button>
    </div>
  {/if}
</div>

<style>
/* ══ GENETICBREEDER ════════════════════════════════════════
 * WAS: Genetischer Preset-Breeder (Crossover/Mutation)
 * STIL: .breeder, .breed-grid
 * FIXIERT: Box-Größe (gleich wie ModMatrix)
 * BODY: Breeding-Parameter
 * ══════════════════════════════════════════════════════════ */
  .breeder {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    display: flex;
    flex-direction: column;
    height: 100%;
    overflow: hidden;
  }

  .breeder-header {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 0.25rem 0.5rem;
    height: 1.25rem;
    flex-shrink: 0;
  }

  .nav-label {
    background: none;
    border: none;
    padding: 0;
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--text-dim);
    cursor: pointer;
    transition: color 0.12s ease;
  }

  .nav-label.active {
    color: var(--color-mod);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
    cursor: default;
  }

  .nav-label:not(.active):hover {
    color: var(--color-mod);
  }

  .nav-label:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .nav-sep {
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
  }

  .gen-badge {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    margin-left: auto;
  }

  .mode-toggle {
    display: flex;
    gap: 1px;
    background: var(--border-subtle);
    border-radius: 3px;
    overflow: hidden;
  }

  .mode-btn {
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 2px 5px;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .mode-btn.active {
    background: color-mix(in srgb, var(--color-mod) 20%, var(--bg-recessed));
    color: var(--color-mod);
  }

  .mode-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  /* Seed */
  .seed-area {
    flex: 1;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .seed-btn {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    border: 1px solid var(--color-mod);
    border-radius: 3px;
    color: var(--color-mod);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    padding: 4px 12px;
    cursor: pointer;
  }

  .seed-btn:hover {
    background: color-mix(in srgb, var(--color-mod) 25%, var(--bg-recessed));
  }

  .seed-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  /* Grid */
  .breed-grid {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    grid-template-rows: 1fr 1fr;
    gap: 2px;
    padding: 2px;
    flex: 1;
    min-height: 0;
  }

  .breed-cell {
    background: var(--bg-recessed);
    border: 1px solid rgba(255, 255, 255, 0.03);
    border-radius: 3px;
    display: flex;
    flex-direction: column;
    padding: 2px;
    transition: border-color 0.12s ease;
    overflow: hidden;
  }

  .breed-cell.selected {
    border-color: var(--color-mod);
  }

  .breed-cell.playing {
    border-color: var(--color-osc);
    box-shadow: inset 0 0 6px color-mix(in srgb, var(--color-osc) 15%, transparent);
  }

  .cell-bars {
    display: flex;
    gap: 1px;
    align-items: flex-end;
    flex: 1;
    min-height: 0;
  }

  .bar {
    flex: 1;
    min-height: 1px;
    background: color-mix(in srgb, var(--color-mod) 35%, var(--bg-surface));
    border-radius: 1px;
  }

  .breed-cell.selected .bar {
    background: color-mix(in srgb, var(--color-mod) 55%, var(--bg-surface));
  }

  .breed-cell.playing .bar {
    background: color-mix(in srgb, var(--color-osc) 45%, var(--bg-surface));
  }

  .cell-actions {
    display: flex;
    gap: 2px;
    margin-top: 2px;
  }

  .cell-btn {
    flex: 1;
    background: var(--bg-surface);
    border: 1px solid rgba(255, 255, 255, 0.04);
    border-radius: 2px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 1px 2px;
    cursor: pointer;
    color: var(--text-dim);
    transition: all 0.1s ease;
  }

  .cell-btn:hover,
  .cell-btn.active {
    color: var(--color-osc);
    border-color: var(--color-osc);
  }

  .sel-btn:hover,
  .sel-btn.active {
    color: var(--color-mod);
    border-color: var(--color-mod);
  }

  .cell-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  /* Footer */
  .breed-footer {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 3px 4px;
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .mut-slider {
    flex: 1;
    height: 3px;
    appearance: none;
    background: var(--bg-surface);
    border-radius: 2px;
    cursor: pointer;
  }

  .mut-slider::-webkit-slider-thumb {
    appearance: none;
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--color-mod);
  }

  .mut-slider::-moz-range-thumb {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--color-mod);
    border: none;
  }

  .mut-slider:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .breed-btn {
    background: color-mix(in srgb, var(--color-mod) 20%, var(--bg-recessed));
    border: 1px solid var(--color-mod);
    border-radius: 3px;
    color: var(--color-mod);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 2px 8px;
    cursor: pointer;
  }

  .breed-btn:hover:not(:disabled) {
    background: color-mix(in srgb, var(--color-mod) 30%, var(--bg-recessed));
  }

  .breed-btn:disabled {
    opacity: 0.4;
    cursor: not-allowed;
  }

  .breed-btn:focus-visible {
    outline: 1px solid var(--color-mod);
  }
</style>
