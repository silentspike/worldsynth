// The shapes of the MSEGs and the patterns of the step sequencer (#540, #29):
// they are not parameters, the engine keeps them in stores of their own and
// speaks of them in messages of their own (src/io/ws_shapes.zig):
//
//   mseg_set / mseg_get  → mseg_state  {layer, idx, points: [[x, y, curve, jitter, kind]], loop, release}
//   seq_set / seq_get    → seq_state   {layer, pattern, length, next, steps: [[…12]], locks: [[step, param, value]]}
//   mod_positions        {layer, mseg: [p0..p3] (-1: none plays), seq_pattern, seq_step (-1: stands)}
//
// The engine answers a set with what it plays (sanitized), and sends every
// UI a shape or pattern that changed. While this window edits one, those
// answers are kept aside and the last one is taken when the edit ends:
// otherwise an answer to the move before would pull a handle back.

import { bridge } from '../bridge';
import { LAYER_COUNT } from './layer.svelte';
import { registerObjectSource, toldObjectChange } from './changes';

export const MSEG_COUNT = 4;
export const MSEG_MAX_POINTS = 64;

/** The kinds of a segment (mseg.Kind): the bend family, an S of two halves, a hold. */
export const SEGMENT_KINDS = ['curve', 's_curve', 'hold'] as const;
/** How a key let go leaves the loop (mseg.Release). */
export const RELEASE_MODES = ['adaptive', 'finish', 'jump'] as const;

export interface MsegPoint {
  x: number;
  y: number;
  /** The bend of the segment that ends here, -1 to 1. */
  curve: number;
  /** The random range of y, 0 to 1. */
  jitter: number;
  /** The kind of the segment that ends here (SEGMENT_KINDS). */
  kind: number;
}

export interface MsegShape {
  points: MsegPoint[];
  /** From point to point; one point: a sustain. */
  loop: [number, number] | null;
  release: number;
}

/** What a shape the engine never wrote plays (mseg.DEFAULT): a triangle. */
export function defaultShape(): MsegShape {
  return {
    points: [
      { x: 0, y: 0, curve: 0, jitter: 0, kind: 0 },
      { x: 0.5, y: 1, curve: 0, jitter: 0, kind: 0 },
      { x: 1, y: 0, curve: 0, jitter: 0, kind: 0 },
    ],
    loop: null,
    release: 0,
  };
}

// ── The sequencer ─────────────────────────────────────────────────

export const SEQ_PATTERNS = 8;
export const SEQ_MAX_STEPS = 64;
export const SEQ_MAX_LOCKS = 256;
export const SEQ_DEFAULT_LENGTH = 16;

/** sequencer.Trig */
export const TRIG_OFF = 0;
export const TRIG_NOTE = 1;
export const TRIG_LOCK = 2;

/** sequencer.Cond, in its order. */
export const CONDITIONS = ['always', 'A:B', 'not A:B', 'FILL', 'not FILL', 'PRE', 'not PRE', '1ST', 'not 1ST'] as const;
export const COND_RATIO = 1;
export const COND_NOT_RATIO = 2;

export interface SeqStep {
  trig: number;
  /** Semitones from the key held (or C3), -48 to 48. */
  note: number;
  velocity: number;
  /** In steps, 0.05 to 16. */
  length: number;
  /** 0 to 100 (%). */
  chance: number;
  cond: number;
  a: number;
  b: number;
  /** In 128ths of a step, -64 to 63. */
  micro: number;
  /** Notes in the step, 1 to 8. */
  ratchet: number;
  /** The velocity's change over the ratchets, -127 to 127. */
  ratchetVelocity: number;
  slide: number;
}

export interface SeqLock {
  step: number;
  /** A parameter of the layer (its number within the layer). */
  param: number;
  value: number;
}

export interface SeqPattern {
  length: number;
  /** The next pattern of the chain; -1: it repeats. */
  next: number;
  /** Always SEQ_MAX_STEPS: those past the length are kept for a longer one. */
  steps: SeqStep[];
  locks: SeqLock[];
}

/** An empty step as the engine reads a zeroed one (sequencer.Step). */
export function emptyStep(): SeqStep {
  return { trig: TRIG_OFF, note: 0, velocity: 100, length: 0.5, chance: 100, cond: 0, a: 1, b: 2, micro: 0, ratchet: 1, ratchetVelocity: 0, slide: 0 };
}

export function emptyPattern(): SeqPattern {
  return { length: SEQ_DEFAULT_LENGTH, next: -1, steps: Array.from({ length: SEQ_MAX_STEPS }, emptyStep), locks: [] };
}

// ── State ─────────────────────────────────────────────────────────

const shapes = $state<MsegShape[][]>(Array.from({ length: LAYER_COUNT }, () => Array.from({ length: MSEG_COUNT }, defaultShape)));
const patterns = $state<SeqPattern[][]>(Array.from({ length: LAYER_COUNT }, () => Array.from({ length: SEQ_PATTERNS }, emptyPattern)));
const phases = $state<number[][]>(Array.from({ length: LAYER_COUNT }, () => Array(MSEG_COUNT).fill(-1)));
const seqAt = $state<{ pattern: number; step: number }[]>(Array.from({ length: LAYER_COUNT }, () => ({ pattern: -1, step: -1 })));

/** What the engine said of a shape or pattern while this window edited it. */
const heldBack = new Map<string, () => void>();
const editing = new Set<string>();
/** What waits for the next frame to be sent. */
const queued = new Map<string, () => void>();
let frame = 0;

function flush(): void {
  frame = 0;
  for (const send of queued.values()) send();
  queued.clear();
}

function queue(key: string, send: () => void, now: boolean): void {
  if (now) {
    queued.delete(key);
    send();
    return;
  }
  queued.set(key, send);
  if (!frame) frame = requestAnimationFrame(flush);
}

function finite(v: unknown, fallback: number): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : fallback;
}

function layerOf(v: unknown): number | null {
  const l = finite(v, -1) | 0;
  return l >= 0 && l < LAYER_COUNT ? l : null;
}

function shapeMessage(layer: number, idx: number, s: MsegShape): Record<string, unknown> {
  return {
    cmd: 'mseg_set',
    layer,
    idx,
    points: s.points.map((p) => [p.x, p.y, p.curve, p.jitter, p.kind]),
    loop: s.loop,
    release: s.release,
  };
}

function patternMessage(layer: number, pattern: number, p: SeqPattern): Record<string, unknown> {
  // The engine finds a step's locks by a walk in step order.
  const locks = [...p.locks].sort((a, b) => a.step - b.step || a.param - b.param);
  return {
    cmd: 'seq_set',
    layer,
    pattern,
    length: p.length,
    next: p.next,
    steps: p.steps.map((s) => [s.trig, s.note, s.velocity, s.length, s.chance, s.cond, s.a, s.b, s.micro, s.ratchet, s.ratchetVelocity, s.slide]),
    locks: locks.map((l) => [l.step, l.param, l.value]),
  };
}

function edited(key: string, apply: () => void): void {
  if (editing.has(key)) heldBack.set(key, apply);
  else apply();
}

export const modShapesStore = {
  shape(layer: number, idx: number): MsegShape {
    return shapes[layer][idx];
  },
  pattern(layer: number, index: number): SeqPattern {
    return patterns[layer][index];
  },
  /** Where MSEG `idx` of `layer` stands, 0 to 1; -1: none plays. */
  phase(layer: number, idx: number): number {
    return phases[layer][idx];
  },
  /** The pattern and step the sequencer of `layer` plays; -1: it stands. */
  seqPosition(layer: number): { pattern: number; step: number } {
    return seqAt[layer];
  },

  /** Everything the engine has (after connecting: it sends only what changes). */
  requestAll(): void {
    for (let layer = 0; layer < LAYER_COUNT; layer++) {
      for (let idx = 0; idx < MSEG_COUNT; idx++) bridge.sendCommand({ cmd: 'mseg_get', layer, idx });
      for (let pattern = 0; pattern < SEQ_PATTERNS; pattern++) bridge.sendCommand({ cmd: 'seq_get', layer, pattern });
    }
  },

  // ── Editing ─────────────────────────────────────────────────

  /** An edit begins (a drag): answers of the engine wait for its end. */
  beginEdit(key: string): void {
    editing.add(key);
  },
  /** The edit ends: what it made goes out now, and the engine's last word is taken. */
  endEdit(key: string): void {
    const pending = queued.get(key);
    if (pending) {
      queued.delete(key);
      pending();
    }
    editing.delete(key);
    const last = heldBack.get(key);
    heldBack.delete(key);
    last?.();
  },
  shapeKey(layer: number, idx: number): string {
    return `mseg:${layer}:${idx}`;
  },
  patternKey(layer: number, pattern: number): string {
    return `seq:${layer}:${pattern}`;
  },

  /** A new shape: shown at once, sent at most once a frame (now: at once). */
  setShape(layer: number, idx: number, s: MsegShape, now = false): void {
    const before = $state.snapshot(shapes[layer][idx]);
    shapes[layer][idx] = s;
    const snapshot = $state.snapshot(s) as MsegShape;
    toldObjectChange(this.shapeKey(layer, idx), before, snapshot);
    queue(this.shapeKey(layer, idx), () => bridge.sendCommand(shapeMessage(layer, idx, snapshot)), now);
  },

  setPattern(layer: number, index: number, p: SeqPattern, now = false): void {
    const before = $state.snapshot(patterns[layer][index]);
    patterns[layer][index] = p;
    const snapshot = $state.snapshot(p) as SeqPattern;
    toldObjectChange(this.patternKey(layer, index), before, snapshot);
    queue(this.patternKey(layer, index), () => bridge.sendCommand(patternMessage(layer, index, snapshot)), now);
  },

  // ── From the engine ─────────────────────────────────────────

  receiveShape(msg: Record<string, unknown>): void {
    const layer = layerOf(msg.layer);
    const idx = finite(msg.idx, -1) | 0;
    if (layer === null || idx < 0 || idx >= MSEG_COUNT || !Array.isArray(msg.points)) return;
    const points: MsegPoint[] = (msg.points as unknown[][]).slice(0, MSEG_MAX_POINTS).map((p) => ({
      x: finite(p[0], 0),
      y: finite(p[1], 0),
      curve: finite(p[2], 0),
      jitter: finite(p[3], 0),
      kind: finite(p[4], 0) | 0,
    }));
    if (points.length < 2) return;
    const loop = Array.isArray(msg.loop) && msg.loop.length === 2 ? ([finite(msg.loop[0], 0) | 0, finite(msg.loop[1], 0) | 0] as [number, number]) : null;
    const shape: MsegShape = { points, loop, release: finite(msg.release, 0) | 0 };
    edited(this.shapeKey(layer, idx), () => {
      shapes[layer][idx] = shape;
    });
  },

  receivePattern(msg: Record<string, unknown>): void {
    const layer = layerOf(msg.layer);
    const index = finite(msg.pattern, -1) | 0;
    if (layer === null || index < 0 || index >= SEQ_PATTERNS || !Array.isArray(msg.steps)) return;
    const length = Math.max(1, Math.min(SEQ_MAX_STEPS, finite(msg.length, SEQ_DEFAULT_LENGTH) | 0));
    const apply = () => {
      const before = patterns[layer][index];
      // The engine sends the steps in use; those after them are kept.
      const steps = before.steps.map((old, i) => {
        const s = (msg.steps as unknown[][])[i];
        if (!s) return old;
        return {
          trig: finite(s[0], 0),
          note: finite(s[1], 0),
          velocity: finite(s[2], 100),
          length: finite(s[3], 0.5),
          chance: finite(s[4], 100),
          cond: finite(s[5], 0),
          a: finite(s[6], 1),
          b: finite(s[7], 2),
          micro: finite(s[8], 0),
          ratchet: finite(s[9], 1),
          ratchetVelocity: finite(s[10], 0),
          slide: finite(s[11], 0),
        };
      });
      const locks = Array.isArray(msg.locks)
        ? (msg.locks as unknown[][]).slice(0, SEQ_MAX_LOCKS).map((l) => ({ step: finite(l[0], 0) | 0, param: finite(l[1], 0) | 0, value: finite(l[2], 0) }))
        : [];
      patterns[layer][index] = { length, next: finite(msg.next, -1) | 0, steps, locks };
    };
    edited(this.patternKey(layer, index), apply);
  },

  receivePositions(msg: Record<string, unknown>): void {
    const layer = layerOf(msg.layer);
    if (layer === null) return;
    if (Array.isArray(msg.mseg)) {
      for (let k = 0; k < MSEG_COUNT; k++) {
        const p = finite(msg.mseg[k], -1);
        if (phases[layer][k] !== p) phases[layer][k] = p;
      }
    }
    const pattern = finite(msg.seq_pattern, -1) | 0;
    const step = finite(msg.seq_step, -1) | 0;
    if (seqAt[layer].pattern !== pattern || seqAt[layer].step !== step) seqAt[layer] = { pattern, step };
  },

  /** The connection is gone: nothing plays that this window knows of. */
  disconnected(): void {
    for (let layer = 0; layer < LAYER_COUNT; layer++) {
      phases[layer] = Array(MSEG_COUNT).fill(-1);
      seqAt[layer] = { pattern: -1, step: -1 };
    }
  },
};

// Undo and redo (undo.svelte.ts) see the shapes and patterns by their keys.
registerObjectSource({
  all() {
    const all: Record<string, unknown> = {};
    for (let layer = 0; layer < LAYER_COUNT; layer++) {
      for (let idx = 0; idx < MSEG_COUNT; idx++) all[modShapesStore.shapeKey(layer, idx)] = $state.snapshot(shapes[layer][idx]);
      for (let k = 0; k < SEQ_PATTERNS; k++) all[modShapesStore.patternKey(layer, k)] = $state.snapshot(patterns[layer][k]);
    }
    return all;
  },
  apply(key, value) {
    const [kind, l, k] = key.split(':');
    const layer = Number(l);
    const index = Number(k);
    if (!(layer >= 0 && layer < LAYER_COUNT)) return false;
    if (kind === 'mseg' && index >= 0 && index < MSEG_COUNT) {
      modShapesStore.setShape(layer, index, $state.snapshot(value) as MsegShape, true);
      return true;
    }
    if (kind === 'seq' && index >= 0 && index < SEQ_PATTERNS) {
      modShapesStore.setPattern(layer, index, $state.snapshot(value) as SeqPattern, true);
      return true;
    }
    return false;
  },
});

// ── The drawing of a shape (mseg.zig value_at, unit_curve) ───────────

/** c of a bend of 1 (mseg.CURVE_C). */
export const CURVE_C = 10;

/** The envelopes' curve S(t) = (1 - e^(-c t)) / (1 - e^(-c)) (mod_envelope.shape). */
export function bend(t: number, c: number): number {
  if (Math.abs(c) < 1e-4) return t;
  return (1 - Math.exp(-c * t)) / (1 - Math.exp(-c));
}

/** A segment from 0 to 1 at t in [0, 1] (mseg.unit_curve). */
export function unitCurve(kind: number, curve: number, t: number): number {
  const c = curve * CURVE_C;
  if (kind === 1) return t < 0.5 ? 0.5 * bend(2 * t, c) : 0.5 + 0.5 * bend(2 * t - 1, -c);
  if (kind === 2) return t < 1 ? 0 : 1;
  return bend(t, c);
}

/** The value of a shape at a phase without its random ranges (mseg.value_at). */
export function valueAt(s: MsegShape, phase: number): number {
  const pts = s.points;
  const n = pts.length;
  if (n < 2) return 0;
  const x = Math.min(1, Math.max(0, phase));
  let i = 1;
  while (i < n - 1 && pts[i].x <= x) i++;
  const a = pts[i - 1];
  const b = pts[i];
  const span = b.x - a.x;
  if (span <= 0) return b.y;
  const t = Math.min(1, Math.max(0, (x - a.x) / span));
  return a.y + (b.y - a.y) * unitCurve(b.kind, b.curve, t);
}
