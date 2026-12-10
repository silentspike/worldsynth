<script lang="ts">
  import { layerStore, LAYER_NAMES, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { P } from '$lib/params/engine';
  import { a11yStore } from '$lib/stores/accessibility.svelte';
</script>

<!-- Each layer: a switch (the dot) and the layer shown (the name). Switching
     a layer on or off was a right click on its name, which nobody sees
     (#539; the UI has no hidden functions). -->
<div class="layer-selector" role="group" aria-label="Synthesis layers">
  {#each LAYER_NAMES as name, i (i)}
    <div class="layer-cell" class:active={layerStore.active === i} class:disabled={!layerStore.enabled[i]}>
      <button
        class="layer-power"
        class:on={layerStore.enabled[i]}
        aria-pressed={layerStore.enabled[i]}
        aria-label="Layer {name} on"
        title="Layer {name} {layerStore.enabled[i] ? 'on: click to switch it off' : 'off: click to switch it on'}"
        data-testid="btn-layer-{name.toLowerCase()}-on"
        data-param-id={P.layer_on + i * LAYER_STRIDE} data-value={1} data-off={0} data-param-exact
        onclick={() => {
          layerStore.toggleEnabled(i);
          a11yStore.announce(`Layer ${name} ${layerStore.enabled[i] ? 'on' : 'off'}`);
        }}
      ><span class="layer-dot" class:on={layerStore.enabled[i]}></span></button>
      <button
        class="layer-btn"
        role="radio"
        aria-checked={layerStore.active === i}
        aria-label="Show layer {name}{!layerStore.enabled[i] ? ' (off)' : ''}"
        title="Show layer {name}"
        data-testid="radio-layer-{name.toLowerCase()}"
        onclick={() => { layerStore.select(i); a11yStore.announce(`Layer ${name}`); }}
      >{name}</button>
    </div>
  {/each}
</div>

<style>
/* ══ LAYERSELECTOR ═════════════════════════════════════════
 * WAS: Layer A/B/C/D Umschalter
 * STIL: .layer-selector, .layer-btn
 * FIXIERT: Höhe 24px, 4 Buttons gleich breit
 * BODY: Aktiver Layer
 * ══════════════════════════════════════════════════════════ */
  .layer-selector {
    display: flex;
    gap: 1px;
    background: var(--border-subtle);
    border-radius: 4px;
    overflow: hidden;
    height: 24px;
    flex-shrink: 0;
  }

  .layer-cell {
    flex: 1;
    display: flex;
    align-items: stretch;
    justify-content: center;
    background: var(--bg-panel);
    transition: all 0.12s ease;
  }

  .layer-cell.active {
    background: color-mix(in srgb, var(--color-osc) 15%, var(--bg-panel));
    box-shadow: inset 0 -2px 0 var(--color-osc);
  }

  /* The switch: the dot with room around it to be hit. */
  .layer-power {
    display: flex;
    align-items: center;
    justify-content: center;
    width: 24px;
    padding: 0;
    background: transparent;
    border: none;
    cursor: pointer;
  }

  .layer-power:hover .layer-dot {
    border-color: var(--color-osc);
    box-shadow: 0 0 0 3px color-mix(in srgb, var(--color-osc) 18%, transparent);
  }

  .layer-power:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: -2px;
  }

  .layer-btn {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 4px;
    background: transparent;
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    cursor: pointer;
    transition: all 0.12s ease;
    padding: 0 12px 0 2px;
  }

  .layer-cell:hover {
    background: color-mix(in srgb, var(--color-osc) 5%, var(--bg-panel));
  }

  .layer-cell.active:hover {
    background: color-mix(in srgb, var(--color-osc) 18%, var(--bg-panel));
  }

  .layer-btn:hover {
    color: var(--text-secondary);
  }

  .layer-cell.active .layer-btn {
    color: var(--color-osc);
  }

  /* A layer that is off stays readable: it is chosen to be switched on.
   * Its dot is hollow. */

  .layer-btn:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: -1px;
  }

  .layer-dot {
    width: 9px;
    height: 9px;
    border-radius: 50%;
    box-sizing: border-box;
    background: transparent;
    border: 1px solid var(--text-dim);
    transition: all 0.12s ease;
  }

  .layer-dot.on {
    background: var(--color-osc);
    border-color: var(--color-osc);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-osc) 50%, transparent);
  }
</style>
