// Undo/Redo: the engine keeps the history (#535, engine/undo.zig), one for
// every client. Before #535 this store kept a history of its own: a second
// window, a reload of the page, the command line and the engine's own
// changes (INIT, a preset, a scene, a tuning) were not in it, or only
// because each place remembered to take a checkpoint.
//
// This store tells the engine where a gesture of this window begins and
// ends (pointer down to up: a knob dragged, the XY pad, a point of an
// MSEG are one step), sends undo and redo, and shows what the engine
// says in `undo_state`: how many steps there are and what the next one is.

import { bridge } from '../bridge';
import { PARAM_BY_ID } from '../params/registry';
import { LAYER_STRIDE } from '../params/engine';
import { historyStep } from './lastOn';

export interface UndoStep {
  kind: 'edit' | 'init' | 'preset' | 'scene' | 'tuning';
  label: string;
  layer: number;
  id: number;
  params: number;
  objects: number;
  object: 'mseg' | 'pattern' | 'tuning' | 'sample' | null;
}

interface UndoState {
  undo: number;
  redo: number;
  next_undo: UndoStep | null;
  next_redo: UndoStep | null;
}

const LAYER_NAMES = ['A', 'B', 'C', 'D'];

let state = $state<UndoState>({ undo: 0, redo: 0, next_undo: null, next_redo: null });

/** What a step is called in the tooltip of the arrows. */
export function describeStep(step: UndoStep | null): string {
  if (!step) return '';
  switch (step.kind) {
    case 'init': return 'INIT';
    case 'preset': return `preset ${step.label}`;
    case 'scene': return step.label;
    case 'tuning': return `tuning ${step.label}`;
    default: break;
  }
  const layer = step.layer > 0 ? `${LAYER_NAMES[step.layer] ?? step.layer} ` : '';
  if (step.params > 0) {
    const meta = PARAM_BY_ID.get(step.id) ?? PARAM_BY_ID.get(step.layer * LAYER_STRIDE + step.id);
    const name = meta?.label ?? `parameter ${step.id}`;
    const more = step.params + step.objects - 1;
    return `${layer}${name}${more > 0 ? ` and ${more} more` : ''}`;
  }
  if (step.object === 'mseg') return `${layer}MSEG shape`;
  if (step.object === 'pattern') return `${layer}sequencer pattern`;
  if (step.object === 'tuning') return 'tuning';
  if (step.object === 'sample') return `${layer}oscillator ${step.id + 1} sample`;
  return 'change';
}

let pointerHeld = false;

if (typeof window !== 'undefined') {
  // Capture: before any control handles the event. The engine closes a
  // step of this window on the gesture's end (or after a pause without one).
  window.addEventListener('pointerdown', () => {
    if (pointerHeld) return;
    pointerHeld = true;
    bridge.sendCommand({ cmd: 'undo_gesture', val: 1 });
  }, true);
  const release = () => {
    if (!pointerHeld) return;
    pointerHeld = false;
    bridge.sendCommand({ cmd: 'undo_gesture', val: 0 });
  };
  window.addEventListener('pointerup', release, true);
  window.addEventListener('pointercancel', release, true);
}

export const undoStore = {
  get canUndo() { return state.undo > 0; },
  get canRedo() { return state.redo > 0; },
  get undoCount() { return state.undo; },
  get redoCount() { return state.redo; },
  get nextUndo() { return state.next_undo; },
  get nextRedo() { return state.next_redo; },

  /** The engine's `undo_state`. */
  receive(msg: Partial<UndoState>): void {
    state = {
      undo: typeof msg.undo === 'number' ? msg.undo : 0,
      redo: typeof msg.redo === 'number' ? msg.redo : 0,
      next_undo: msg.next_undo ?? null,
      next_redo: msg.next_redo ?? null,
    };
  },

  undo(): void {
    historyStep(state.next_undo?.kind);
    bridge.sendCommand({ cmd: 'undo' });
  },

  redo(): void {
    historyStep(state.next_redo?.kind);
    bridge.sendCommand({ cmd: 'redo' });
  },
} as const;
