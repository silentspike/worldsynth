// The engine's tuning (#535): a Scala scale and keyboard mapping, or
// standard tuning. The engine keeps it (engine/microtuning.zig) and tells
// every client in `tuning_state` when it or its reference changes; this
// store holds what it said last. Loading sends the files' text: the engine
// may run on another machine than this window.

import { bridge } from '../bridge';

export interface TuningMap {
  name: string;
  size: number;
  first: number;
  last: number;
  middle: number;
  octave_degree: number;
  /** A degree per key of the pattern, null where the key does not play. */
  map: (number | null)[];
}

export interface TuningState {
  on: boolean;
  source: 'none' | 'factory' | 'file' | 'text' | 'state';
  name: string;
  description: string;
  notes: number;
  period_cents: number;
  /** Degree 1 to the period, in cents above 1/1. */
  degrees: number[];
  kbm: TuningMap | null;
  root: number;
  ref_note: number;
  ref_hz: number;
  /** Each key's distance from 12-TET in cents; null: the key does not play. */
  keys: (number | null)[];
  factory: string[];
}

const STANDARD: TuningState = {
  on: false,
  source: 'none',
  name: '12-TET',
  description: '12 equal steps of the octave (standard tuning)',
  notes: 12,
  period_cents: 1200,
  degrees: Array.from({ length: 12 }, (_, i) => (i + 1) * 100),
  kbm: null,
  root: 60,
  ref_note: 69,
  ref_hz: 440,
  keys: Array.from({ length: 128 }, () => 0),
  factory: [],
};

/** How long an answer of the engine is waited for. */
const ANSWER_MS = 4000;

let state = $state<TuningState>(STANDARD);
/** The engine said something about its tuning (it has one). */
let known = $state(false);
let lastError = $state('');
let busy = $state(false);
let answerTimer: ReturnType<typeof setTimeout> | null = null;

function waitForAnswer(): void {
  lastError = '';
  busy = true;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = setTimeout(() => {
    busy = false;
    lastError = 'tuning: the engine did not answer';
  }, ANSWER_MS);
}

function answered(): void {
  busy = false;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = null;
}

/** The text of a file the user chose. */
function readText(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result ?? ''));
    reader.onerror = () => reject(reader.error ?? new Error('unreadable'));
    reader.readAsText(file);
  });
}

export const tuningStore = {
  get state() { return state; },
  get known() { return known; },
  get lastError() { return lastError; },
  get busy() { return busy; },

  /** The engine's `tuning_state`. */
  receive(msg: Partial<TuningState>): void {
    state = {
      ...STANDARD,
      ...msg,
      degrees: Array.isArray(msg.degrees) ? msg.degrees : STANDARD.degrees,
      keys: Array.isArray(msg.keys) ? msg.keys : STANDARD.keys,
      factory: Array.isArray(msg.factory) ? msg.factory : state.factory,
      kbm: msg.kbm ?? null,
    };
    known = true;
  },

  /** The engine's answer to tuning_load / tuning_off. */
  receiveDone(): void {
    answered();
  },

  receiveError(error: string): void {
    answered();
    lastError = error;
  },

  request(): void {
    bridge.sendCommand({ cmd: 'tuning_get' });
  },

  loadFactory(name: string): void {
    waitForAnswer();
    bridge.sendCommand({ cmd: 'tuning_load', factory: name });
  },

  off(): void {
    waitForAnswer();
    bridge.sendCommand({ cmd: 'tuning_off' });
  },

  /** A .scl and, optionally, a .kbm the user chose (in any order). */
  async loadFiles(files: File[]): Promise<void> {
    const scl = files.find((f) => f.name.toLowerCase().endsWith('.scl'));
    const kbm = files.find((f) => f.name.toLowerCase().endsWith('.kbm'));
    if (!scl) {
      lastError = 'tuning: choose a .scl file (and a .kbm with it, if you have one)';
      return;
    }
    waitForAnswer();
    try {
      const command: Record<string, unknown> = { cmd: 'tuning_load', scl: await readText(scl), name: scl.name };
      if (kbm) {
        command.kbm = await readText(kbm);
        command.kbm_name = kbm.name;
      }
      bridge.sendCommand(command);
    } catch {
      answered();
      lastError = 'tuning: the file could not be read';
    }
  },
};
