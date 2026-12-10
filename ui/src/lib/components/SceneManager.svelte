<script lang="ts">
  // WP-193: Header-Recall-Quick-Access.
  // 4 Mini-Buttons A/B/C/D. Read-only View auf sceneStateStore (Engine-SSOT).
  // onclick -> bridge.sceneRecall(i): Engine schreibt Scene-Werte + Corner-morph_x/y atomic.
  // Save + Enable + Pad leben im MorphSpace-Overlay (Task 15).
  import { bridge } from '$lib/bridge';
  import { sceneStateStore } from '$lib/stores/sceneState.svelte';

  const LABELS = ['A', 'B', 'C', 'D'] as const;
  type SlotIdx = 0 | 1 | 2 | 3;

  function onRecall(idx: SlotIdx): void {
    if (!sceneStateStore.saved[idx]) return;
    // A recall is one step of the history: the engine records it (#535).
    bridge.sceneRecall(idx);
  }
</script>

<div class="scene-manager" role="group" aria-label="Scene Recall">
  <span class="scene-label">SCENES</span>
  <div class="scene-slots">
    {#each LABELS as label, i}
      {@const saved = sceneStateStore.saved[i] === true}
      {@const dominant = sceneStateStore.dominant === i && sceneStateStore.allSaved}
      <button
        type="button"
        class="scene-btn"
        class:saved
        class:dominant
        aria-label="Recall Scene {label}{saved ? '' : ' (empty)'}{dominant ? ' (dominant)' : ''}"
        aria-disabled={!saved}
        data-testid="btn-scene-recall-{label.toLowerCase()}"
        disabled={!saved}
        onclick={() => onRecall(i as SlotIdx)}
      >
        <span class="slot-label">{label}</span>
        <span
          class="saved-led"
          class:on={saved}
          aria-hidden="true"
          data-testid="led-scene-saved-{label.toLowerCase()}"
        ></span>
      </button>
    {/each}
  </div>
  <span
    class="dominant-led"
    class:active={sceneStateStore.allSaved}
    aria-label="Dominant Scene Indicator"
    data-testid="led-scene-dominant"
    data-dominant={sceneStateStore.allSaved ? LABELS[sceneStateStore.dominant] : ''}
  >
    {sceneStateStore.allSaved ? LABELS[sceneStateStore.dominant] : '-'}
  </span>
</div>

<style>
/* ══ SCENEMANAGER (WP-193) ══════════════════════════════════════
 * WAS: 4-Slot Recall-Quick-Access (A/B/C/D) im 36px-Header
 * STIL: .scene-manager, .scene-slots
 * FIXIERT: Header 36px; 4 Buttons 24x22px + Dominant-LED 18x22px
 * BODY: Read-only View auf sceneStateStore; keine lokale Morph-Logik.
 * ══════════════════════════════════════════════════════════════ */
  .scene-manager {
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .scene-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    color: var(--text-dim);
    text-transform: uppercase;
  }

  .scene-slots {
    display: flex;
    gap: 2px;
  }

  .scene-btn {
    position: relative;
    width: 24px;
    height: 22px;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    background: var(--bg-recessed);
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: all 0.12s ease;
    padding: 0;
  }

  .scene-btn:hover:not(:disabled) {
    border-color: var(--color-master);
    color: var(--text-secondary);
  }

  .scene-btn.saved {
    color: var(--text-secondary);
  }

  .scene-btn.dominant {
    background: color-mix(in srgb, var(--color-master) 25%, var(--bg-recessed));
    border-color: var(--color-master);
    color: var(--color-master);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-master) 45%, transparent);
  }

  .scene-btn:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  .scene-btn:disabled {
    cursor: not-allowed;
    opacity: 0.55;
  }

  .slot-label {
    line-height: 1;
  }

  .saved-led {
    position: absolute;
    bottom: 2px;
    left: 50%;
    transform: translateX(-50%);
    width: 4px;
    height: 4px;
    border-radius: 50%;
    background: var(--border-subtle);
    opacity: 0.5;
    transition: background 0.12s ease, opacity 0.12s ease;
  }

  .saved-led.on {
    background: var(--color-master);
    opacity: 1;
  }

  .dominant-led {
    min-width: 18px;
    height: 22px;
    padding: 0 4px;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    background: var(--bg-recessed);
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    display: flex;
    align-items: center;
    justify-content: center;
    letter-spacing: 0.05em;
  }

  .dominant-led.active {
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 65%, var(--border-subtle));
    box-shadow: inset 0 0 4px color-mix(in srgb, var(--color-master) 25%, transparent);
  }
</style>
