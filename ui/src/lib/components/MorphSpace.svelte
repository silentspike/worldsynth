<script lang="ts">
  import { P, SCENE_PARAMS } from '$lib/params/engine';
  // WP-193: 4-Corner Morph Overlay.
  // 4 feste Corner A=(0,0) B=(1,0) C=(0,1) D=(1,1).
  // Cursor-Position bidirektional an die Morph-Parameter des aktiven Layers gebunden.
  // Save lebt hier (nicht im Header). Enable-Toggle gated Pad-Interaktion.
  // Bestehendes showMorph-Overlay + btn-morph-close + canvas-morph-space testids erhalten.
  import { paramStore } from '$lib/stores/params.svelte';
  import { sceneStateStore } from '$lib/stores/sceneState.svelte';
  import { bridge } from '$lib/bridge';
  import ScrubField from './ScrubField.svelte';

  const PARAM_MORPH_X = P.scene_morph_x;
  const PARAM_MORPH_Y = P.scene_morph_y;
  const PARAM_MORPH_ENABLE = P.scene_morph_enable;
  const CORNER_RECALL_RADIUS = 0.1;

  type SlotIdx = 0 | 1 | 2 | 3;

  interface Corner {
    idx: SlotIdx;
    label: string;
    x: 0 | 1;
    y: 0 | 1;
  }
  const CORNERS: readonly Corner[] = [
    { idx: 0, label: 'A', x: 0, y: 0 },
    { idx: 1, label: 'B', x: 1, y: 0 },
    { idx: 2, label: 'C', x: 0, y: 1 },
    { idx: 3, label: 'D', x: 1, y: 1 },
  ] as const;

  let { onclose }: { onclose: () => void } = $props();

  let canvasEl: HTMLDivElement | undefined = $state();
  let dragging = $state(false);

  const cursorX = $derived(
    Math.max(0, Math.min(1, paramStore.get(PARAM_MORPH_X))),
  );
  const cursorY = $derived(
    Math.max(0, Math.min(1, paramStore.get(PARAM_MORPH_Y))),
  );
  const enable = $derived(paramStore.get(PARAM_MORPH_ENABLE) >= 0.5);
  const allSaved = $derived(sceneStateStore.allSaved);
  const padEnabled = $derived(allSaved && enable);
  const saveAllowed = $derived(!enable);

  function bilinearWeights(x: number, y: number): [number, number, number, number] {
    const fx = Math.max(0, Math.min(1, x));
    const fy = Math.max(0, Math.min(1, y));
    return [
      (1 - fx) * (1 - fy),
      fx * (1 - fy),
      (1 - fx) * fy,
      fx * fy,
    ];
  }
  const weights = $derived(bilinearWeights(cursorX, cursorY));

  function toCanvasCoords(e: PointerEvent): { x: number; y: number } {
    if (!canvasEl) return { x: 0.5, y: 0.5 };
    const rect = canvasEl.getBoundingClientRect();
    return {
      x: Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width)),
      y: Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height)),
    };
  }

  function cornerHit(pos: { x: number; y: number }): Corner | null {
    for (const c of CORNERS) {
      const dx = pos.x - c.x;
      const dy = pos.y - c.y;
      if (Math.sqrt(dx * dx + dy * dy) < CORNER_RECALL_RADIUS) return c;
    }
    return null;
  }

  function sendMorph(x: number, y: number): void {
    paramStore.send(PARAM_MORPH_X, x);
    paramStore.send(PARAM_MORPH_Y, y);
  }

  function onPointerDown(e: PointerEvent): void {
    const pos = toCanvasCoords(e);
    const corner = cornerHit(pos);
    if (corner && sceneStateStore.saved[corner.idx]) {
      // Corner-Recall ist immer erlaubt wenn slot saved, unabhaengig von enable.
      // A recall is one step of the history: the engine records it (#535).
      bridge.sceneRecall(corner.idx);
      return;
    }
    if (!padEnabled) return;
    dragging = true;
    (e.currentTarget as Element).setPointerCapture(e.pointerId);
    sendMorph(pos.x, pos.y);
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging || !padEnabled) return;
    const pos = toCanvasCoords(e);
    sendMorph(pos.x, pos.y);
  }

  function onPointerUp(e: PointerEvent): void {
    if (!dragging) return;
    dragging = false;
    try {
      (e.currentTarget as Element).releasePointerCapture(e.pointerId);
    } catch {
      /* pointer capture may already be released */
    }
  }

  function onKeyDown(e: KeyboardEvent): void {
    if (e.key === 'Escape') {
      onclose();
      return;
    }
    if (!padEnabled) return;
    const step = 0.02;
    switch (e.key) {
      case 'ArrowLeft':
        sendMorph(Math.max(0, cursorX - step), cursorY);
        e.preventDefault();
        break;
      case 'ArrowRight':
        sendMorph(Math.min(1, cursorX + step), cursorY);
        e.preventDefault();
        break;
      case 'ArrowUp':
        sendMorph(cursorX, Math.max(0, cursorY - step));
        e.preventDefault();
        break;
      case 'ArrowDown':
        sendMorph(cursorX, Math.min(1, cursorY + step));
        e.preventDefault();
        break;
    }
  }

  function onSaveClick(idx: SlotIdx): void {
    if (!saveAllowed) return;
    bridge.sceneSave(idx);
  }

  function onEnableToggle(): void {
    if (!allSaved) return;
    paramStore.send(PARAM_MORPH_ENABLE, enable ? 0 : 1);
  }

  const enableTitle = $derived(
    !allSaved
      ? 'Save all 4 scenes first'
      : enable
        ? 'Disable morph (allow saves)'
        : 'Enable morph (bilinear interpolation)',
  );
  const saveTitle = $derived(
    saveAllowed ? 'Save current sound to this scene slot' : 'Disable morph to save',
  );
  const hint = $derived(
    !allSaved
      ? 'Save all 4 scenes to enable the morph pad'
      : !enable
        ? 'Enable morph to drag the cursor'
        : '',
  );
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div class="morph-overlay" aria-label="Scene Morph Overlay" role="application">
  <div class="morph-header">
    <span class="morph-title">MORPH SPACE</span>

    <div class="weight-display" aria-label="Corner weights">
      {#each CORNERS as c, i (c.idx)}
        {@const isDominant = sceneStateStore.dominant === c.idx && allSaved && enable}
        <span
          class="weight-tag"
          class:dominant={isDominant}
          style:opacity={Math.max(0.25, 0.25 + weights[i] * 0.75)}
          data-testid="weight-scene-{c.label.toLowerCase()}"
        >
          {c.label}: {Math.round(weights[i] * 100)}%
        </span>
      {/each}
    </div>

    <div class="place" role="group" aria-label="Place in the morph space">
      <ScrubField
        label="Scene morph X" caption="X" testid="field-scene-morph-x" paramId={PARAM_MORPH_X} leads={SCENE_PARAMS}
        min={0} max={1} step={0.001} value={cursorX} disabled={!padEnabled} format={(v) => v.toFixed(3)}
        title="From A and C (0) to B and D (1): drag, wheel, arrow keys, or double-click to type"
        onchange={(x) => paramStore.send(PARAM_MORPH_X, x)}
      />
      <ScrubField
        label="Scene morph Y" caption="Y" testid="field-scene-morph-y" paramId={PARAM_MORPH_Y} leads={SCENE_PARAMS}
        min={0} max={1} step={0.001} value={cursorY} disabled={!padEnabled} format={(v) => v.toFixed(3)}
        title="From A and B (0) to C and D (1): drag, wheel, arrow keys, or double-click to type"
        onchange={(y) => paramStore.send(PARAM_MORPH_Y, y)}
      />
    </div>

    <button
      type="button"
      class="enable-btn"
      class:on={enable}
      onclick={onEnableToggle}
      disabled={!allSaved}
      aria-pressed={enable}
      aria-label="Morph Enable Toggle"
      title={enableTitle}
      data-testid="btn-morph-enable"
      data-param-id={PARAM_MORPH_ENABLE} data-value={1} data-off={0} data-leads={SCENE_PARAMS.join(' ')}
    >
      {enable ? 'MORPH ON' : 'MORPH OFF'}
    </button>

    <button
      type="button"
      class="close-btn"
      onclick={onclose}
      aria-label="Close Morph Space"
      data-testid="btn-morph-close"
    >&times;</button>
  </div>

  <!-- svelte-ignore a11y_no_noninteractive_tabindex -->
  <!-- svelte-ignore a11y_no_noninteractive_element_interactions -->
  <div
    class="morph-canvas"
    class:disabled={!padEnabled}
    bind:this={canvasEl}
    onpointerdown={onPointerDown}
    onpointermove={onPointerMove}
    onpointerup={onPointerUp}
    onpointercancel={onPointerUp}
    onkeydown={onKeyDown}
    tabindex="0"
    role="application"
    aria-label="Scene Morph XY Pad"
    aria-disabled={!padEnabled}
    data-testid="canvas-scene-morph-pad"
    data-param-id="{PARAM_MORPH_X} {PARAM_MORPH_Y}" data-shown="{cursorX} {cursorY}"
  >
    <!-- Alias-Layer fuer Rueckwaertskompat: bestehende Tests referenzieren canvas-morph-space -->
    <div class="canvas-alias" aria-hidden="true" data-testid="canvas-morph-space"></div>

    <!-- Grid lines — subtle cross-hatch -->
    <svg class="grid-svg" viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
      <defs>
        <radialGradient id="grid-vignette" cx="50%" cy="50%" r="70%">
          <stop offset="0%" stop-color="var(--color-mod)" stop-opacity="0.04" />
          <stop offset="100%" stop-color="transparent" stop-opacity="0" />
        </radialGradient>
      </defs>
      <rect x="0" y="0" width="100" height="100" fill="url(#grid-vignette)" />
      {#each [10, 20, 30, 40, 60, 70, 80, 90] as pos}
        <line x1={pos} y1="0" x2={pos} y2="100" stroke="var(--border-subtle)" stroke-width="0.15" stroke-opacity="0.35" />
        <line x1="0" y1={pos} x2="100" y2={pos} stroke="var(--border-subtle)" stroke-width="0.15" stroke-opacity="0.35" />
      {/each}
      <!-- accent gridlines at the 50/50 crossing -->
      <line x1="50" y1="0" x2="50" y2="100" stroke="var(--color-mod)" stroke-width="0.15" stroke-opacity="0.25" stroke-dasharray="0.8 1.6" />
      <line x1="0" y1="50" x2="100" y2="50" stroke="var(--color-mod)" stroke-width="0.15" stroke-opacity="0.25" stroke-dasharray="0.8 1.6" />
    </svg>

    <!-- Energy-flow connection lines: cursor ↔ corners -->
    <svg class="lines-svg" viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
      <defs>
        <!-- Outer glow filter -->
        <filter id="line-glow" x="-50%" y="-50%" width="200%" height="200%">
          <feGaussianBlur stdDeviation="0.9" result="blur" />
          <feMerge>
            <feMergeNode in="blur" />
            <feMergeNode in="SourceGraphic" />
          </feMerge>
        </filter>
        <!-- Per-corner gradients: cursor-end = bright master, corner-end = colored mod -->
        {#each CORNERS as c (c.idx)}
          <linearGradient
            id="line-grad-{c.label}"
            x1={cursorX * 100}
            y1={cursorY * 100}
            x2={c.x * 100}
            y2={c.y * 100}
            gradientUnits="userSpaceOnUse"
          >
            <stop offset="0%" stop-color="var(--color-master)" stop-opacity="0.95" />
            <stop offset="55%" stop-color="var(--color-mod)" stop-opacity="0.8" />
            <stop offset="100%" stop-color="var(--color-mod)" stop-opacity="0.35" />
          </linearGradient>
        {/each}
      </defs>

      {#each CORNERS as c, i (c.idx)}
        {@const active = allSaved && enable}
        {@const w = weights[i]}
        {@const flowDur = Math.max(0.45, 1.6 - w * 1.1)}
        <!-- Wide glow halo (behind) -->
        <line
          x1={cursorX * 100}
          y1={cursorY * 100}
          x2={c.x * 100}
          y2={c.y * 100}
          stroke="url(#line-grad-{c.label})"
          stroke-width={(1.0 + w * 3.2) * (active ? 1 : 0.4)}
          stroke-opacity={(0.12 + w * 0.25) * (active ? 1 : 0.25)}
          stroke-linecap="round"
          filter="url(#line-glow)"
        />
        <!-- Core body -->
        <line
          x1={cursorX * 100}
          y1={cursorY * 100}
          x2={c.x * 100}
          y2={c.y * 100}
          stroke="url(#line-grad-{c.label})"
          stroke-width={(0.25 + w * 1.4) * (active ? 1 : 0.6)}
          stroke-opacity={(0.35 + w * 0.55) * (active ? 1 : 0.35)}
          stroke-linecap="round"
        />
        <!-- Flow dashes — energy pulses toward corner -->
        {#if active && w > 0.05}
          <line
            x1={cursorX * 100}
            y1={cursorY * 100}
            x2={c.x * 100}
            y2={c.y * 100}
            stroke="var(--color-master)"
            stroke-width={(0.18 + w * 0.6)}
            stroke-opacity={0.25 + w * 0.55}
            stroke-linecap="round"
            stroke-dasharray="1.4 3.2"
          >
            <animate
              attributeName="stroke-dashoffset"
              from="0"
              to="-4.6"
              dur="{flowDur}s"
              repeatCount="indefinite"
            />
          </line>
        {/if}
      {/each}
    </svg>

    <!-- Corner nodes: label + save-button -->
    {#each CORNERS as c, i (c.idx)}
      {@const saved = sceneStateStore.saved[c.idx] === true}
      {@const isDominant = sceneStateStore.dominant === c.idx && allSaved && enable}
      <div
        class="morph-corner"
        class:saved
        class:dominant={isDominant}
        class:corner-tl={c.x === 0 && c.y === 0}
        class:corner-tr={c.x === 1 && c.y === 0}
        class:corner-bl={c.x === 0 && c.y === 1}
        class:corner-br={c.x === 1 && c.y === 1}
        style:left="{c.x * 100}%"
        style:top="{c.y * 100}%"
        style:--corner-weight={weights[i]}
      >
        <div class="corner-dot"></div>
        <div class="corner-stack">
          <span class="corner-label">Scene {c.label}</span>
          <button
            type="button"
            class="corner-save"
            class:saved
            onclick={(e) => {
              e.stopPropagation();
              onSaveClick(c.idx);
            }}
            disabled={!saveAllowed}
            aria-label="Save Scene {c.label}"
            title={saveTitle}
            data-testid="btn-scene-save-{c.label.toLowerCase()}"
          >{saved ? 'RESAVE' : 'SAVE'}</button>
        </div>
      </div>
    {/each}

    <!-- Cursor crosshair -->
    <div
      class="morph-cursor"
      class:visible={allSaved}
      style:left="{cursorX * 100}%"
      style:top="{cursorY * 100}%"
      aria-hidden="true"
    >
      <div class="cursor-h"></div>
      <div class="cursor-v"></div>
      <div class="cursor-dot"></div>
    </div>

    {#if hint !== ''}
      <div class="morph-hint" data-testid="hint-morph-state">{hint}</div>
    {/if}
  </div>
</div>

<style>
/* ══ MORPHSPACE (WP-193) ══════════════════════════════════════
 * WAS: 4-Corner Scene-Morph Fullscreen-Overlay
 * STIL: .morph-overlay / .morph-canvas
 * FIXIERT: Overlay-Container inset: 36px 0 100px 0
 * BODY: XY-Pad, 4 Corner-Save-Buttons, Enable-Toggle, Weight-Display
 * ══════════════════════════════════════════════════════════════ */
  .morph-overlay {
    position: absolute;
    inset: 36px 0 100px 0;
    z-index: 100;
    /* Opaque: through 95 % the whole synth showed as a restless pattern under the pad. */
    background: var(--bg-base);
    backdrop-filter: blur(8px);
    display: flex;
    flex-direction: column;
  }

  .morph-header {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 8px 12px;
    border-bottom: 1px solid var(--border-subtle);
    height: 32px;
    flex-shrink: 0;
  }

  .morph-title {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.15em;
    color: var(--text-dim);
  }

  .weight-display {
    display: flex;
    gap: 10px;
    flex: 1;
    align-items: center;
  }

  .weight-tag {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--color-mod);
    letter-spacing: 0.05em;
    transition: opacity 0.1s ease, color 0.12s ease;
  }

  .weight-tag.dominant {
    color: var(--color-master);
    text-shadow: 0 0 4px color-mix(in srgb, var(--color-master) 35%, transparent);
  }

  .place {
    display: flex;
    gap: 4px;
  }

  .enable-btn {
    min-width: 76px;
    height: 22px;
    padding: 0 10px;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    background: var(--bg-recessed);
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .enable-btn.on {
    background: color-mix(in srgb, var(--color-master) 25%, var(--bg-recessed));
    border-color: var(--color-master);
    color: var(--color-master);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-master) 35%, transparent);
  }

  .enable-btn:hover:not(:disabled) {
    border-color: var(--color-master);
    color: var(--text-secondary);
  }

  .enable-btn:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  .enable-btn:disabled {
    cursor: not-allowed;
    opacity: 0.5;
  }

  .close-btn {
    width: 24px;
    height: 24px;
    background: none;
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-dim);
    font-size: 1rem;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: all 0.1s ease;
  }

  .close-btn:hover { color: var(--text-primary); border-color: var(--text-primary); }
  .close-btn:focus-visible { outline: 1px solid var(--color-mod); }

  .morph-canvas {
    flex: 1;
    position: relative;
    cursor: crosshair;
    touch-action: none;
    overflow: hidden;
  }

  .morph-canvas.disabled {
    cursor: not-allowed;
  }

  .morph-canvas:focus-visible {
    outline: 2px solid var(--color-mod);
    outline-offset: -2px;
  }

  .canvas-alias {
    position: absolute;
    inset: 0;
    pointer-events: none;
  }

  .grid-svg, .lines-svg {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    pointer-events: none;
  }

  .morph-corner {
    position: absolute;
    transform: translate(-50%, -50%);
    pointer-events: none;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 6px;
    z-index: 2;
  }

  .corner-dot {
    width: 14px;
    height: 14px;
    border-radius: 50%;
    background: var(--color-mod);
    border: 2px solid var(--bg-surface);
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-mod) calc(var(--corner-weight, 0.25) * 80%), transparent);
    transform: scale(calc(0.85 + var(--corner-weight, 0.25) * 0.8));
    transition: transform 0.1s ease, background 0.12s ease;
  }

  .morph-corner.saved .corner-dot {
    background: var(--color-master);
    box-shadow: 0 0 10px color-mix(in srgb, var(--color-master) calc(var(--corner-weight, 0.25) * 80%), transparent);
  }

  .morph-corner.dominant .corner-dot {
    transform: scale(1.4);
    box-shadow: 0 0 12px var(--color-master);
  }

  .corner-stack {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 4px;
    pointer-events: auto;
  }

  .corner-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-secondary);
    white-space: nowrap;
    text-shadow: 0 1px 3px var(--bg-base);
  }

  .morph-corner.dominant .corner-label {
    color: var(--color-master);
  }

  .corner-save {
    min-width: 58px;
    height: 20px;
    padding: 0 8px;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    background: var(--bg-recessed);
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .corner-save:hover:not(:disabled) {
    border-color: var(--color-master);
    color: var(--text-secondary);
  }

  .corner-save.saved {
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 60%, var(--border-subtle));
  }

  .corner-save:disabled {
    cursor: not-allowed;
    opacity: 0.45;
  }

  .corner-save:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 1px;
  }

  /* Corner stack positioning: keep labels inside the canvas, away from the dot edge. */
  .morph-corner.corner-tl { align-items: flex-start; transform: translate(0, 0); padding: 10px; }
  .morph-corner.corner-tr { align-items: flex-end;   transform: translate(-100%, 0); padding: 10px; }
  .morph-corner.corner-bl { align-items: flex-start; transform: translate(0, -100%); padding: 10px; }
  .morph-corner.corner-br { align-items: flex-end;   transform: translate(-100%, -100%); padding: 10px; }

  .morph-corner.corner-tl .corner-stack,
  .morph-corner.corner-tr .corner-stack { margin-top: 4px; }
  .morph-corner.corner-bl .corner-stack,
  .morph-corner.corner-br .corner-stack { margin-top: 0; margin-bottom: 4px; order: -1; flex-direction: column-reverse; }

  .morph-cursor {
    position: absolute;
    transform: translate(-50%, -50%);
    pointer-events: none;
    z-index: 5;
    opacity: 0;
    transition: opacity 0.12s ease;
  }

  .morph-cursor.visible {
    opacity: 1;
  }

  .cursor-h, .cursor-v {
    position: absolute;
    background: var(--color-master);
    opacity: 0.5;
  }

  .cursor-h {
    width: 22px;
    height: 1px;
    top: 0;
    left: -11px;
  }

  .cursor-v {
    width: 1px;
    height: 22px;
    left: 0;
    top: -11px;
  }

  .cursor-dot {
    width: 7px;
    height: 7px;
    border-radius: 50%;
    background: var(--color-master);
    position: absolute;
    top: -3.5px;
    left: -3.5px;
    box-shadow: 0 0 8px var(--color-master);
  }

  .morph-hint {
    position: absolute;
    bottom: 12px;
    left: 50%;
    transform: translateX(-50%);
    padding: 6px 14px;
    background: color-mix(in srgb, var(--bg-surface) 80%, transparent);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    color: var(--text-dim);
    pointer-events: none;
    z-index: 6;
  }
</style>
