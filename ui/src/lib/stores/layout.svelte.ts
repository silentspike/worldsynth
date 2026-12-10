/**
 * Layout Editor Store (WP-127) — dev-only state management
 */
import type { LayoutData, LayoutOverride, SelectionState, DragState } from '$lib/layout/types';
import { DEFAULT_OVERRIDE, DEFAULT_ROW_ORDER, createEmptyLayoutData } from '$lib/layout/types';
import { applyOverrides, clearAllOverrides } from '$lib/layout/apply-overrides';

const MAX_UNDO = 50;

let active = $state(false);
let data = $state<LayoutData>(createEmptyLayoutData());
let selection = $state<SelectionState>({ selectedIds: [], hoveredId: null });
let drag = $state<DragState | null>(null);
let undoStack = $state<LayoutData[]>([]);
let redoStack = $state<LayoutData[]>([]);
let saveTimer: ReturnType<typeof setTimeout> | null = null;

function cloneData(d: LayoutData): LayoutData {
  return JSON.parse(JSON.stringify(d));
}

function pushUndo(): void {
  undoStack = [...undoStack.slice(-(MAX_UNDO - 1)), cloneData(data)];
  redoStack = [];
}

function getOverride(id: string): LayoutOverride {
  return data.overrides[id] ?? { ...DEFAULT_OVERRIDE };
}

function setOverride(id: string, ov: LayoutOverride): void {
  data = {
    ...data,
    overrides: { ...data.overrides, [id]: ov },
  };
}

function debouncedSave(): void {
  if (saveTimer) clearTimeout(saveTimer);
  saveTimer = setTimeout(() => {
    layoutStore.save();
  }, 300);
}

function applyAndSave(): void {
  applyOverrides(data);
  debouncedSave();
}

export const layoutStore = {
  get active() { return active; },
  get data() { return data; },
  get selection() { return selection; },
  get drag() { return drag; },
  get canUndo() { return undoStack.length > 0; },
  get canRedo() { return redoStack.length > 0; },

  toggle(): void {
    active = !active;
    if (!active) {
      selection = { selectedIds: [], hoveredId: null };
      drag = null;
    }
  },

  // --- Selection ---

  select(id: string, additive: boolean): void {
    if (additive) {
      const ids = selection.selectedIds.includes(id)
        ? selection.selectedIds.filter(sid => sid !== id)
        : [...selection.selectedIds, id];
      selection = { ...selection, selectedIds: ids };
    } else {
      selection = { ...selection, selectedIds: [id] };
    }
  },

  deselect(): void {
    selection = { selectedIds: [], hoveredId: null };
  },

  hover(id: string | null): void {
    selection = { ...selection, hoveredId: id };
  },

  // --- Mutations ---

  moveElement(id: string, dx: number, dy: number): void {
    pushUndo();
    const ov = getOverride(id);
    setOverride(id, { ...ov, dx: ov.dx + dx, dy: ov.dy + dy });
    applyAndSave();
  },

  setPosition(id: string, dx: number, dy: number): void {
    pushUndo();
    const ov = getOverride(id);
    setOverride(id, { ...ov, dx, dy });
    applyAndSave();
  },

  resizeElement(id: string, width: number, height: number): void {
    pushUndo();
    const ov = getOverride(id);
    setOverride(id, { ...ov, width, height });
    applyAndSave();
  },

  setColor(id: string, prop: 'accent' | 'bg' | 'text' | 'border', value: string): void {
    pushUndo();
    const ov = getOverride(id);
    const key = prop === 'accent' ? 'accentColor'
      : prop === 'bg' ? 'bgColor'
      : prop === 'text' ? 'textColor'
      : 'borderColor';
    setOverride(id, { ...ov, [key]: value });
    applyAndSave();
  },

  setFont(id: string, fontSize: number | null, fontWeight: 'normal' | 'bold' | null): void {
    pushUndo();
    const ov = getOverride(id);
    setOverride(id, { ...ov, fontSize, fontWeight });
    applyAndSave();
  },

  setLabel(id: string, label: string): void {
    pushUndo();
    const ov = getOverride(id);
    setOverride(id, { ...ov, label });
    applyAndSave();
  },

  reorderRows(newOrder: string[]): void {
    pushUndo();
    data = { ...data, rowOrder: newOrder };
    applyAndSave();
  },

  setRowHeight(rowId: string, height: number): void {
    pushUndo();
    data = { ...data, rowHeights: { ...data.rowHeights, [rowId]: height } };
    applyAndSave();
  },

  resetElement(id: string): void {
    pushUndo();
    const overrides = { ...data.overrides };
    delete overrides[id];
    data = { ...data, overrides };
    applyAndSave();
  },

  resetAll(): void {
    pushUndo();
    clearAllOverrides(data);
    data = createEmptyLayoutData();
    debouncedSave();
  },

  // --- Undo/Redo ---

  undo(): void {
    if (undoStack.length === 0) return;
    redoStack = [...redoStack, cloneData(data)];
    const prev = undoStack[undoStack.length - 1];
    undoStack = undoStack.slice(0, -1);
    clearAllOverrides(data);
    data = prev;
    applyOverrides(data);
    debouncedSave();
  },

  redo(): void {
    if (redoStack.length === 0) return;
    undoStack = [...undoStack, cloneData(data)];
    const next = redoStack[redoStack.length - 1];
    redoStack = redoStack.slice(0, -1);
    clearAllOverrides(data);
    data = next;
    applyOverrides(data);
    debouncedSave();
  },

  // --- Drag ---

  startDrag(state: DragState): void {
    drag = state;
  },

  endDrag(): void {
    drag = null;
  },

  // --- Persistence ---

  async load(): Promise<void> {
    try {
      const res = await fetch('/api/save-layout');
      if (!res.ok) return;
      const json = await res.json();
      if (json && json.version === 1) {
        data = json as LayoutData;
        // Ensure rowOrder exists
        if (!data.rowOrder || data.rowOrder.length === 0) {
          data.rowOrder = [...DEFAULT_ROW_ORDER];
        }
        if (!data.rowHeights) data.rowHeights = {};
        if (!data.overrides) data.overrides = {};
        applyOverrides(data);
      }
    } catch {
      // No layout.json or server not available — that's fine
    }
  },

  async save(): Promise<void> {
    try {
      await fetch('/api/save-layout', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(data),
      });
    } catch {
      // Dev server not running — ignore
    }
  },
} as const;
