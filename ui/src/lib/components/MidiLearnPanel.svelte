<script lang="ts">
  // The LEARN mode of the header and what the engine has learned (#540).
  // With the mode on a click on any knob or slider asks the engine to learn
  // it; the next controller moved is its controller. The list shows every
  // mapping the engine plays, each with its own remove button.
  import { midiMappingStore } from '$lib/stores/midi-mapping.svelte';
  import { P, LAYER_STRIDE } from '$lib/params/engine';
  import { LAYER_NAMES } from '$lib/stores/layer.svelte';

  const NAMES: Record<number, string> = Object.fromEntries(
    Object.entries(P).map(([name, id]) => [id, name.replace(/_/g, ' ')]),
  );

  function nameOf(number: number): string {
    const layer = Math.floor(number / LAYER_STRIDE);
    const id = number % LAYER_STRIDE;
    const name = NAMES[id] ?? `parameter ${id}`;
    return layer > 0 ? `${name} (${LAYER_NAMES[layer] ?? layer})` : name;
  }

  function onKey(e: KeyboardEvent): void {
    if (e.key === 'Escape' && midiMappingStore.learnMode) midiMappingStore.setLearnMode(false);
  }
</script>

<svelte:window onkeydown={onKey} />

<div class="learn-wrapper">
  <button
    class="learn-btn"
    class:active={midiMappingStore.learnMode}
    aria-pressed={midiMappingStore.learnMode}
    aria-label="MIDI learn: click a control, then move a controller"
    title="MIDI learn: click a control, then move a controller"
    data-testid="btn-header-learn"
    onclick={() => midiMappingStore.setLearnMode(!midiMappingStore.learnMode)}
  >LEARN</button>
  {#if midiMappingStore.learnMode}
    <div class="learn-panel" role="region" aria-label="MIDI learn" data-testid="panel-midi-learn">
      <span class="learn-hint" data-testid="label-midi-learning" data-test-text>
        {#if midiMappingStore.learning !== null}
          Move a controller for {nameOf(midiMappingStore.learning)}
        {:else}
          Click a knob or slider, then move a controller
        {/if}
      </span>
      {#if midiMappingStore.mappings.length === 0}
        <span class="learn-empty">No controller mapped</span>
      {:else}
        <ul class="learn-list">
          {#each midiMappingStore.mappings as m (m.cc)}
            <li>
              <span class="learn-cc">CC {m.cc}</span>
              <span class="learn-target">{nameOf(m.paramId)}</span>
              <button
                class="learn-remove"
                aria-label="Remove the controller CC {m.cc} from {nameOf(m.paramId)}"
                data-testid="btn-midi-unmap-{m.cc}"
                onclick={() => midiMappingStore.unmap(m.cc)}
              >&times;</button>
            </li>
          {/each}
        </ul>
        <button class="learn-clear" data-testid="btn-midi-clear" onclick={() => midiMappingStore.clearAll()}>Remove all</button>
      {/if}
    </div>
  {/if}
</div>

<style>
  .learn-wrapper {
    position: relative;
  }

  /* As the view buttons of the header (App.svelte .view-btn). */
  .learn-btn {
    background: transparent;
    border: 1px solid transparent;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 5px;
    border-radius: 3px;
    cursor: pointer;
    white-space: nowrap;
    transition: all 0.15s ease;
  }

  .learn-btn:hover {
    color: var(--text-secondary);
  }

  .learn-btn.active {
    color: #ff6600;
    border-color: #ff6600;
    background: color-mix(in srgb, #ff6600 12%, transparent);
  }

  .learn-panel {
    position: absolute;
    top: calc(100% + 6px);
    right: 0;
    z-index: 120;
    width: 280px;
    max-height: 320px;
    overflow-y: auto;
    padding: 10px;
    display: flex;
    flex-direction: column;
    gap: 6px;
    background: var(--bg-elevated);
    border: 1px solid #ff6600;
    border-radius: 6px;
    box-shadow: 0 8px 24px rgba(0, 0, 0, 0.6);
  }

  .learn-hint,
  .learn-empty {
    font-family: 'Outfit', sans-serif;
    font-size: 0.6875rem;
    color: var(--text-primary);
  }

  .learn-empty {
    color: var(--text-secondary);
  }

  .learn-list {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 3px;
  }

  .learn-list li {
    display: flex;
    align-items: center;
    gap: 8px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
  }

  .learn-cc {
    color: #ff6600;
    min-width: 44px;
  }

  .learn-target {
    flex: 1;
    color: var(--text-primary);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .learn-remove,
  .learn-clear {
    background: var(--bg-recessed);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    cursor: pointer;
  }

  .learn-remove {
    width: 20px;
    height: 18px;
    padding: 0;
  }

  .learn-clear {
    align-self: flex-end;
    padding: 3px 8px;
  }

  .learn-remove:hover,
  .learn-clear:hover {
    color: #ff5252;
    border-color: #ff5252;
  }
</style>
