<script lang="ts">
  /**
   * Layout Editor Overlay (WP-127)
   * Dev-only Figma-style editor for correcting layout positioning.
   */
  import { layoutStore } from '$lib/stores/layout.svelte';
  import { SELECTABLE_ELEMENTS, identifyElementFromPoint, resolveElement } from '$lib/layout/selectable-elements';
  import { snap, screenToLogical, domRectToRect, type Rect } from '$lib/layout/geometry';
  import type { DragState, TextEditState } from '$lib/layout/types';
  import { DEFAULT_OVERRIDE } from '$lib/layout/types';

  let { scale = 1 }: { scale?: number } = $props();

  let overlayEl = $state<HTMLElement>();
  let scalerEl = $state<HTMLElement | null>(null);
  let editingText = $state<TextEditState | null>(null);

  // Track selected element rects for rendering handles
  let selectedRects = $state<Array<{ id: string; rect: Rect }>>([]);
  let hoveredRect = $state<Rect | null>(null);
  let isDragging = $state(false);
  let dragStartPos = $state<{ x: number; y: number } | null>(null);
  let collisionDetected = $state(false);

  // Row info for drag handles and dividers
  let rowRects = $state<Array<{ id: string; y: number; h: number }>>([]);

  function getScalerRect(): DOMRect {
    if (!scalerEl) {
      scalerEl = document.querySelector('.device-scaler');
    }
    return scalerEl?.getBoundingClientRect() ?? new DOMRect(0, 0, 1600, 1000);
  }

  function getLogical(clientX: number, clientY: number): { x: number; y: number } {
    return screenToLogical(clientX, clientY, getScalerRect(), scale);
  }

  function getElementRect(id: string): Rect | null {
    const el = resolveElement(id);
    if (!el) return null;
    return domRectToRect(el.getBoundingClientRect(), getScalerRect(), scale);
  }

  function updateSelectedRects(): void {
    selectedRects = layoutStore.selection.selectedIds
      .map(id => {
        const rect = getElementRect(id);
        return rect ? { id, rect } : null;
      })
      .filter((r): r is { id: string; rect: Rect } => r !== null);
  }

  function updateRowRects(): void {
    const rows = layoutStore.data.rowOrder;
    const sr = getScalerRect();
    rowRects = rows.map(id => {
      const el = document.querySelector(`.${id}`) as HTMLElement | null;
      if (!el) return { id, y: 0, h: 0 };
      const r = el.getBoundingClientRect();
      return {
        id,
        y: (r.top - sr.top) / scale,
        h: r.height / scale,
      };
    });
  }

  // Refresh rects when selection or data changes
  $effect(() => {
    if (!layoutStore.active) return;
    // Reference reactive dependencies
    void layoutStore.selection.selectedIds;
    void layoutStore.data.overrides;
    void layoutStore.data.rowOrder;
    // Use rAF to ensure DOM has updated
    requestAnimationFrame(() => {
      updateSelectedRects();
      updateRowRects();
    });
  });

  // --- Pointer Events ---

  function handlePointerDown(e: PointerEvent): void {
    if (!overlayEl || !layoutStore.active) return;

    // Check if clicking on a handle (handled by handle's own onpointerdown)
    const target = e.target as HTMLElement;
    if (target.classList.contains('handle') || target.classList.contains('row-handle') || target.classList.contains('row-divider')) {
      return;
    }

    const logical = getLogical(e.clientX, e.clientY);

    // Check if clicking inside a selected element → start move drag
    for (const sr of selectedRects) {
      if (logical.x >= sr.rect.x && logical.x <= sr.rect.x + sr.rect.w &&
          logical.y >= sr.rect.y && logical.y <= sr.rect.y + sr.rect.h) {
        const ov = layoutStore.data.overrides[sr.id] ?? { ...DEFAULT_OVERRIDE };
        const el = resolveElement(sr.id);
        if (!el) continue;

        layoutStore.startDrag({
          type: 'move',
          elementId: sr.id,
          startX: e.clientX,
          startY: e.clientY,
          startRect: el.getBoundingClientRect(),
          originalOverride: { ...ov },
        });
        isDragging = true;
        dragStartPos = { x: e.clientX, y: e.clientY };
        overlayEl.setPointerCapture(e.pointerId);
        e.preventDefault();
        return;
      }
    }

    // Otherwise: identify element under cursor
    const id = identifyElementFromPoint(e.clientX, e.clientY, overlayEl);
    if (id) {
      layoutStore.select(id, e.shiftKey);
    } else {
      layoutStore.deselect();
    }
    requestAnimationFrame(() => updateSelectedRects());
  }

  function handlePointerMove(e: PointerEvent): void {
    if (!overlayEl || !layoutStore.active) return;

    if (isDragging && layoutStore.drag) {
      const drag = layoutStore.drag;
      const dx = snap((e.clientX - drag.startX) / scale, 1);
      const dy = snap((e.clientY - drag.startY) / scale, 1);

      if (drag.type === 'move') {
        const ov = layoutStore.data.overrides[drag.elementId] ?? { ...DEFAULT_OVERRIDE };
        const newOv = { ...ov, dx: drag.originalOverride.dx + dx, dy: drag.originalOverride.dy + dy };
        // Apply temporarily without pushing undo
        const moveEl = resolveElement(drag.elementId);
        if (moveEl) {
          moveEl.style.position = 'relative';
          moveEl.style.left = `${newOv.dx}px`;
          moveEl.style.top = `${newOv.dy}px`;
        }
        requestAnimationFrame(() => updateSelectedRects());
      } else if (drag.type === 'resize') {
        handleResizeDrag(drag, e);
      } else if (drag.type === 'row-height') {
        const newHeight = snap(drag.startRect.height / scale + dy, 1);
        if (newHeight > 50) {
          const el = document.querySelector(`.${drag.elementId}`) as HTMLElement | null;
          if (el) el.style.height = `${newHeight}px`;
          requestAnimationFrame(() => updateRowRects());
        }
      }
      return;
    }

    // Hover detection
    const id = identifyElementFromPoint(e.clientX, e.clientY, overlayEl);
    layoutStore.hover(id);
    if (id) {
      hoveredRect = getElementRect(id);
    } else {
      hoveredRect = null;
    }
  }

  function handlePointerUp(e: PointerEvent): void {
    if (!overlayEl || !layoutStore.active) return;

    if (isDragging && layoutStore.drag) {
      const drag = layoutStore.drag;
      const dx = snap((e.clientX - drag.startX) / scale, 1);
      const dy = snap((e.clientY - drag.startY) / scale, 1);

      if (drag.type === 'move') {
        layoutStore.setPosition(
          drag.elementId,
          drag.originalOverride.dx + dx,
          drag.originalOverride.dy + dy,
        );
      } else if (drag.type === 'resize') {
        finalizeResize(drag, e);
      } else if (drag.type === 'row-height') {
        const newHeight = snap(drag.startRect.height / scale + dy, 1);
        if (newHeight > 50) {
          layoutStore.setRowHeight(drag.elementId, newHeight);
        }
      }

      layoutStore.endDrag();
      isDragging = false;
      dragStartPos = null;
      collisionDetected = false;
      overlayEl.releasePointerCapture(e.pointerId);
      requestAnimationFrame(() => {
        updateSelectedRects();
        updateRowRects();
      });
    }
  }

  function handleDoubleClick(e: MouseEvent): void {
    if (!overlayEl || !layoutStore.active) return;
    const id = identifyElementFromPoint(e.clientX, e.clientY, overlayEl);
    if (!id) return;

    const el = resolveElement(id);
    if (!el) return;

    const titleEl = el.querySelector('h3, .section-title, .osc-header, .macro-label, .master-title, .fx-name') as HTMLElement | null;
    if (!titleEl) return;

    const logical = getLogical(e.clientX, e.clientY);
    const ov = layoutStore.data.overrides[id];
    editingText = {
      elementId: id,
      x: logical.x,
      y: logical.y - 30,
      value: titleEl.textContent ?? '',
      fontSize: ov?.fontSize ?? (parseInt(getComputedStyle(titleEl).fontSize) || 11),
      bold: ov?.fontWeight === 'bold' || getComputedStyle(titleEl).fontWeight === '700',
    };
  }

  // --- Resize ---

  function startResize(corner: 'nw' | 'ne' | 'sw' | 'se', elementId: string, e: PointerEvent): void {
    e.stopPropagation();
    if (!overlayEl) return;

    const el = resolveElement(elementId);
    if (!el) return;

    const ov = layoutStore.data.overrides[elementId] ?? { ...DEFAULT_OVERRIDE };
    layoutStore.startDrag({
      type: 'resize',
      elementId,
      startX: e.clientX,
      startY: e.clientY,
      startRect: el.getBoundingClientRect(),
      resizeCorner: corner,
      originalOverride: { ...ov },
    });
    isDragging = true;
    overlayEl.setPointerCapture(e.pointerId);
  }

  function handleResizeDrag(drag: DragState, e: PointerEvent): void {
    const dx = (e.clientX - drag.startX) / scale;
    const dy = (e.clientY - drag.startY) / scale;
    const origW = drag.startRect.width / scale;
    const origH = drag.startRect.height / scale;

    let newW = origW;
    let newH = origH;

    if (drag.resizeCorner === 'se') { newW = origW + dx; newH = origH + dy; }
    else if (drag.resizeCorner === 'sw') { newW = origW - dx; newH = origH + dy; }
    else if (drag.resizeCorner === 'ne') { newW = origW + dx; newH = origH - dy; }
    else if (drag.resizeCorner === 'nw') { newW = origW - dx; newH = origH - dy; }

    newW = snap(Math.max(20, newW), 1);
    newH = snap(Math.max(20, newH), 1);

    const resizeEl = resolveElement(drag.elementId);
    if (resizeEl) {
      resizeEl.style.width = `${newW}px`;
      resizeEl.style.height = `${newH}px`;
      resizeEl.style.flex = 'none';
    }
    requestAnimationFrame(() => updateSelectedRects());
  }

  function finalizeResize(drag: DragState, e: PointerEvent): void {
    const dx = (e.clientX - drag.startX) / scale;
    const dy = (e.clientY - drag.startY) / scale;
    const origW = drag.startRect.width / scale;
    const origH = drag.startRect.height / scale;

    let newW = origW;
    let newH = origH;

    if (drag.resizeCorner === 'se') { newW = origW + dx; newH = origH + dy; }
    else if (drag.resizeCorner === 'sw') { newW = origW - dx; newH = origH + dy; }
    else if (drag.resizeCorner === 'ne') { newW = origW + dx; newH = origH - dy; }
    else if (drag.resizeCorner === 'nw') { newW = origW - dx; newH = origH - dy; }

    layoutStore.resizeElement(
      drag.elementId,
      snap(Math.max(20, newW), 1),
      snap(Math.max(20, newH), 1),
    );
  }

  // --- Row Reorder ---

  function startRowReorder(rowId: string, e: PointerEvent): void {
    e.stopPropagation();
    if (!overlayEl) return;
    const el = document.querySelector(`.${rowId}`) as HTMLElement | null;
    if (!el) return;

    layoutStore.startDrag({
      type: 'row-reorder',
      elementId: rowId,
      startX: e.clientX,
      startY: e.clientY,
      startRect: el.getBoundingClientRect(),
      originalOverride: { ...DEFAULT_OVERRIDE },
    });
    isDragging = true;
    overlayEl.setPointerCapture(e.pointerId);
  }

  function startRowHeight(rowId: string, e: PointerEvent): void {
    e.stopPropagation();
    if (!overlayEl) return;
    const el = document.querySelector(`.${rowId}`) as HTMLElement | null;
    if (!el) return;

    layoutStore.startDrag({
      type: 'row-height',
      elementId: rowId,
      startX: e.clientX,
      startY: e.clientY,
      startRect: el.getBoundingClientRect(),
      originalOverride: { ...DEFAULT_OVERRIDE },
    });
    isDragging = true;
    overlayEl.setPointerCapture(e.pointerId);
  }

  // --- Keyboard ---

  function handleKeyDown(e: KeyboardEvent): void {
    if (!layoutStore.active) return;
    if (editingText) return; // Don't intercept while editing text

    const ids = layoutStore.selection.selectedIds;

    if (e.key === 'Escape') {
      if (ids.length > 0) {
        layoutStore.deselect();
      } else {
        layoutStore.toggle();
      }
      e.preventDefault();
      return;
    }

    if (ids.length === 0) return;

    const step = e.shiftKey ? 10 : 1;
    if (e.key === 'ArrowUp')    { for (const id of ids) layoutStore.moveElement(id, 0, -step); e.preventDefault(); }
    if (e.key === 'ArrowDown')  { for (const id of ids) layoutStore.moveElement(id, 0, step);  e.preventDefault(); }
    if (e.key === 'ArrowLeft')  { for (const id of ids) layoutStore.moveElement(id, -step, 0); e.preventDefault(); }
    if (e.key === 'ArrowRight') { for (const id of ids) layoutStore.moveElement(id, step, 0);  e.preventDefault(); }

    if (e.ctrlKey && e.key === 'z') { layoutStore.undo(); e.preventDefault(); }
    if (e.ctrlKey && e.key === 'y') { layoutStore.redo(); e.preventDefault(); }

    requestAnimationFrame(() => updateSelectedRects());
  }

  // --- Text Edit ---

  function finishTextEdit(): void {
    if (!editingText) return;
    layoutStore.setLabel(editingText.elementId, editingText.value);
    layoutStore.setFont(
      editingText.elementId,
      editingText.fontSize,
      editingText.bold ? 'bold' : 'normal',
    );
    editingText = null;
  }

  // --- Color helpers ---

  function getColor(prop: 'accent' | 'bg' | 'text' | 'border'): string {
    const id = layoutStore.selection.selectedIds[0];
    if (!id) return '#000000';
    const ov = layoutStore.data.overrides[id];
    if (!ov) return '#000000';
    const key = prop === 'accent' ? 'accentColor' : prop === 'bg' ? 'bgColor' : prop === 'text' ? 'textColor' : 'borderColor';
    return ov[key] ?? '#000000';
  }

  function setColor(prop: 'accent' | 'bg' | 'text' | 'border', e: Event): void {
    const value = (e.target as HTMLInputElement).value;
    for (const id of layoutStore.selection.selectedIds) {
      layoutStore.setColor(id, prop, value);
    }
  }

  // --- Toolbar values ---

  function getToolbarValue(field: 'x' | 'y' | 'w' | 'h'): number {
    if (selectedRects.length === 0) return 0;
    const r = selectedRects[0].rect;
    if (field === 'x') return Math.round(r.x);
    if (field === 'y') return Math.round(r.y);
    if (field === 'w') return Math.round(r.w);
    return Math.round(r.h);
  }

  function setToolbarPosition(e: Event, field: 'x' | 'y'): void {
    const value = parseFloat((e.target as HTMLInputElement).value) || 0;
    const id = layoutStore.selection.selectedIds[0];
    if (!id) return;
    const rect = getElementRect(id);
    if (!rect) return;
    const ov = layoutStore.data.overrides[id] ?? { ...DEFAULT_OVERRIDE };
    if (field === 'x') {
      layoutStore.setPosition(id, ov.dx + (value - rect.x), ov.dy);
    } else {
      layoutStore.setPosition(id, ov.dx, ov.dy + (value - rect.y));
    }
    requestAnimationFrame(() => updateSelectedRects());
  }

  function setToolbarSize(e: Event, field: 'w' | 'h'): void {
    const value = parseFloat((e.target as HTMLInputElement).value) || 0;
    const id = layoutStore.selection.selectedIds[0];
    if (!id) return;
    const rect = getElementRect(id);
    if (!rect) return;
    const ov = layoutStore.data.overrides[id] ?? { ...DEFAULT_OVERRIDE };
    if (field === 'w') {
      layoutStore.resizeElement(id, value, ov.height ?? rect.h);
    } else {
      layoutStore.resizeElement(id, ov.width ?? rect.w, value);
    }
    requestAnimationFrame(() => updateSelectedRects());
  }

  // --- Lifecycle ---

  $effect(() => {
    if (layoutStore.active) {
      window.addEventListener('keydown', handleKeyDown);
      return () => window.removeEventListener('keydown', handleKeyDown);
    }
  });
</script>

{#if layoutStore.active}
  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <div
    class="layout-overlay"
    data-testid="surface-layout"
    bind:this={overlayEl}
    onpointerdown={handlePointerDown}
    onpointermove={handlePointerMove}
    onpointerup={handlePointerUp}
    ondblclick={handleDoubleClick}
  >
    <!-- Toolbar -->
    {#if layoutStore.selection.selectedIds.length > 0}
      <div class="layout-toolbar">
        <div class="toolbar-group">
          <label class="toolbar-label">X
            <input type="number" class="toolbar-input" data-testid="input-layout-x" value={getToolbarValue('x')}
              onchange={(e) => setToolbarPosition(e, 'x')} />
          </label>
          <label class="toolbar-label">Y
            <input type="number" class="toolbar-input" data-testid="input-layout-y" value={getToolbarValue('y')}
              onchange={(e) => setToolbarPosition(e, 'y')} />
          </label>
          <label class="toolbar-label">W
            <input type="number" class="toolbar-input" data-testid="input-layout-w" value={getToolbarValue('w')}
              onchange={(e) => setToolbarSize(e, 'w')} />
          </label>
          <label class="toolbar-label">H
            <input type="number" class="toolbar-input" data-testid="input-layout-h" value={getToolbarValue('h')}
              onchange={(e) => setToolbarSize(e, 'h')} />
          </label>
        </div>

        <div class="toolbar-colors">
          <input type="color" class="color-dot" data-testid="input-layout-color-accent" value={getColor('accent')} title="Accent color"
            onchange={(e) => setColor('accent', e)} />
          <input type="color" class="color-dot" data-testid="input-layout-color-bg" value={getColor('bg')} title="Background color"
            onchange={(e) => setColor('bg', e)} />
          <input type="color" class="color-dot" data-testid="input-layout-color-text" value={getColor('text')} title="Text color"
            onchange={(e) => setColor('text', e)} />
          <input type="color" class="color-dot" data-testid="input-layout-color-border" value={getColor('border')} title="Border color"
            onchange={(e) => setColor('border', e)} />
        </div>

        <div class="toolbar-actions">
          <button class="toolbar-btn" data-testid="btn-layout-reset-element" onclick={() => {
            for (const id of layoutStore.selection.selectedIds) layoutStore.resetElement(id);
            requestAnimationFrame(() => updateSelectedRects());
          }}>↩ Element</button>
          <button class="toolbar-btn" data-testid="btn-layout-reset-all" onclick={() => {
            layoutStore.resetAll();
            requestAnimationFrame(() => { updateSelectedRects(); updateRowRects(); });
          }}>↩ Alles</button>
        </div>
      </div>
    {/if}

    <!-- Hover highlight -->
    {#if hoveredRect && !isDragging}
      <div class="hover-border" style="
        left: {hoveredRect.x}px; top: {hoveredRect.y}px;
        width: {hoveredRect.w}px; height: {hoveredRect.h}px;
      "></div>
    {/if}

    <!-- Selection borders + handles -->
    {#each selectedRects as sr (sr.id)}
      <div class="selection-border" class:collision={collisionDetected} style="
        left: {sr.rect.x}px; top: {sr.rect.y}px;
        width: {sr.rect.w}px; height: {sr.rect.h}px;
      ">
        <div class="handle nw" data-testid="handle-layout-nw-{sr.id}" onpointerdown={(e) => startResize('nw', sr.id, e)}></div>
        <div class="handle ne" data-testid="handle-layout-ne-{sr.id}" onpointerdown={(e) => startResize('ne', sr.id, e)}></div>
        <div class="handle sw" data-testid="handle-layout-sw-{sr.id}" onpointerdown={(e) => startResize('sw', sr.id, e)}></div>
        <div class="handle se" data-testid="handle-layout-se-{sr.id}" onpointerdown={(e) => startResize('se', sr.id, e)}></div>
      </div>
    {/each}

    <!-- Row drag handles -->
    {#each rowRects as row (row.id)}
      <div class="row-handle" data-testid="handle-layout-row-{row.id}" style="top: {row.y + row.h / 2 - 10}px"
        onpointerdown={(e) => startRowReorder(row.id, e)}>≡</div>
    {/each}

    <!-- Row height dividers -->
    {#each rowRects.slice(0, -1) as row, i (row.id)}
      <div class="row-divider" data-testid="handle-layout-height-{row.id}" style="top: {row.y + row.h - 2}px"
        onpointerdown={(e) => startRowHeight(row.id, e)}></div>
    {/each}

    <!-- Inline text editor -->
    {#if editingText}
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <div class="text-editor" data-testid="panel-layout-text" style="left: {editingText.x}px; top: {editingText.y}px"
        onpointerdown={(e) => e.stopPropagation()}>
        <input type="text" class="text-input" data-testid="input-layout-text" bind:value={editingText.value}
          onblur={finishTextEdit}
          onkeydown={(e) => { if (e.key === 'Enter') finishTextEdit(); }} />
        <select class="text-size" data-testid="select-layout-text-size" bind:value={editingText.fontSize}>
          {#each [10, 11, 12, 14, 16, 18, 20] as s}
            <option value={s}>{s}px</option>
          {/each}
        </select>
        <button class="text-bold" data-testid="btn-layout-text-bold" aria-label="Bold" aria-pressed={editingText.bold} class:active={editingText.bold}
          onclick={() => { if (editingText) editingText.bold = !editingText.bold; }}>B</button>
      </div>
    {/if}
  </div>
{/if}

<style>
/* ══ LAYOUTEDITOR ══════════════════════════════════════════
 * WAS: DEV-ONLY: Visueller Layout-Editor
 * STIL: .layout-editor
 * FIXIERT: Overlay über gesamtes UI
 * BODY: Layout-Werte (nur Dev-Modus)
 * ══════════════════════════════════════════════════════════ */
  .layout-overlay {
    position: absolute;
    inset: 0;
    z-index: 500;
    cursor: crosshair;
  }

  /* --- Toolbar --- */
  .layout-toolbar {
    position: absolute;
    top: 36px;
    left: 0;
    right: 0;
    height: 28px;
    background: rgba(20, 20, 26, 0.95);
    border-bottom: 1px solid rgba(255, 255, 255, 0.08);
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 0 12px;
    z-index: 501;
    backdrop-filter: blur(8px);
  }

  .toolbar-group {
    display: flex;
    gap: 6px;
    align-items: center;
  }

  .toolbar-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: rgba(255, 255, 255, 0.5);
    display: flex;
    align-items: center;
    gap: 3px;
  }

  .toolbar-input {
    width: 48px;
    background: rgba(0, 0, 0, 0.4);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 3px;
    color: #d4d4dc;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    padding: 2px 4px;
    text-align: center;
    outline: none;
  }

  .toolbar-input:focus {
    border-color: #4A90D9;
  }

  .toolbar-colors {
    display: flex;
    gap: 4px;
    align-items: center;
    margin-left: 8px;
  }

  .color-dot {
    width: 16px;
    height: 16px;
    border: 1px solid rgba(255, 255, 255, 0.15);
    border-radius: 50%;
    padding: 0;
    cursor: pointer;
    appearance: none;
    -webkit-appearance: none;
    background: none;
  }

  .color-dot::-webkit-color-swatch-wrapper { padding: 0; }
  .color-dot::-webkit-color-swatch { border: none; border-radius: 50%; }
  .color-dot::-moz-color-swatch { border: none; border-radius: 50%; }

  .toolbar-actions {
    display: flex;
    gap: 4px;
    margin-left: auto;
  }

  .toolbar-btn {
    background: rgba(255, 255, 255, 0.06);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 3px;
    color: rgba(255, 255, 255, 0.6);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    padding: 2px 8px;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .toolbar-btn:hover {
    background: rgba(255, 255, 255, 0.1);
    color: #fff;
  }

  /* --- Selection & Hover --- */
  .hover-border {
    position: absolute;
    border: 1px dashed rgba(74, 144, 217, 0.5);
    pointer-events: none;
    border-radius: 2px;
  }

  .selection-border {
    position: absolute;
    border: 2px solid #4A90D9;
    pointer-events: none;
    border-radius: 2px;
    box-shadow: 0 0 8px rgba(74, 144, 217, 0.3);
  }

  .selection-border.collision {
    border-color: #e53935;
    box-shadow: 0 0 8px rgba(229, 57, 53, 0.4);
  }

  /* --- Resize Handles --- */
  .handle {
    position: absolute;
    width: 6px;
    height: 6px;
    background: #4A90D9;
    border: 1px solid #fff;
    pointer-events: all;
    z-index: 2;
  }

  .handle.nw { top: -3px; left: -3px; cursor: nwse-resize; }
  .handle.ne { top: -3px; right: -3px; cursor: nesw-resize; }
  .handle.sw { bottom: -3px; left: -3px; cursor: nesw-resize; }
  .handle.se { bottom: -3px; right: -3px; cursor: nwse-resize; }

  /* --- Row Handles --- */
  .row-handle {
    position: absolute;
    left: -20px;
    width: 16px;
    height: 20px;
    background: rgba(74, 144, 217, 0.15);
    border: 1px solid rgba(74, 144, 217, 0.4);
    border-radius: 3px;
    color: rgba(74, 144, 217, 0.7);
    font-size: 0.75rem;
    display: flex;
    align-items: center;
    justify-content: center;
    cursor: grab;
    pointer-events: all;
    z-index: 2;
  }

  .row-handle:hover {
    background: rgba(74, 144, 217, 0.25);
    color: #4A90D9;
  }

  .row-divider {
    position: absolute;
    left: 0;
    right: 0;
    height: 4px;
    cursor: row-resize;
    pointer-events: all;
    z-index: 2;
  }

  .row-divider:hover {
    background: rgba(74, 144, 217, 0.2);
  }

  /* --- Text Editor --- */
  .text-editor {
    position: absolute;
    display: flex;
    gap: 4px;
    align-items: center;
    background: rgba(20, 20, 26, 0.95);
    border: 1px solid rgba(74, 144, 217, 0.5);
    border-radius: 4px;
    padding: 4px 6px;
    z-index: 502;
    backdrop-filter: blur(8px);
  }

  .text-input {
    width: 120px;
    background: rgba(0, 0, 0, 0.4);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 3px;
    color: #d4d4dc;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    padding: 2px 6px;
    outline: none;
  }

  .text-input:focus { border-color: #4A90D9; }

  .text-size {
    width: 52px;
    background: rgba(0, 0, 0, 0.4);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 3px;
    color: #d4d4dc;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    padding: 2px;
    outline: none;
    appearance: none;
    cursor: pointer;
  }

  .text-bold {
    width: 22px;
    height: 22px;
    background: rgba(255, 255, 255, 0.06);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 3px;
    color: rgba(255, 255, 255, 0.5);
    font-weight: 900;
    font-size: 0.6875rem;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 0;
  }

  .text-bold.active {
    background: rgba(74, 144, 217, 0.2);
    color: #4A90D9;
    border-color: #4A90D9;
  }
</style>
