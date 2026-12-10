// The files of the sample engine (#530): one for each oscillator of each
// layer, loaded by the engine (`sample_file`) and named in its answer with
// its length and rate. What the engine holds comes as `sample_state` to
// every client (after connecting and when it changes): a window opened
// later, or a second one, shows the files the engine plays, not "none".

import { bridge } from '../bridge';
import { LAYER_COUNT } from './layer.svelte';

export interface SampleFile {
  name: string;
  /** The path the engine loaded it from, where it says so (the path field shows it). */
  path?: string;
  frames: number;
  rate: number;
  /** The sound names this file, the engine could not read it: the oscillator is silent. */
  missing?: boolean;
}

const OSCS = 3;
let files = $state<(SampleFile | null)[][]>(Array.from({ length: LAYER_COUNT }, () => Array(OSCS).fill(null)));
let errors = $state<string[][]>(Array.from({ length: LAYER_COUNT }, () => Array(OSCS).fill('')));
let busy = $state<{ layer: number; osc: number } | null>(null);
/** How long an answer of the engine is waited for (a long file takes a moment to read). */
const ANSWER_MS = 8000;
let answerTimer: ReturnType<typeof setTimeout> | null = null;

function ask(layer: number, osc: number, path: string | null): void {
  errors[layer][osc] = '';
  busy = { layer, osc };
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = setTimeout(() => {
    if (busy) errors[busy.layer][busy.osc] = 'the engine did not answer';
    busy = null;
  }, ANSWER_MS);
  bridge.sendCommand({ cmd: 'sample_file', layer, osc, path });
}

function answered(): void {
  busy = null;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = null;
}

export const sampleFilesStore = {
  file(layer: number, osc: number): SampleFile | null { return files[layer]?.[osc] ?? null; },
  error(layer: number, osc: number): string { return errors[layer]?.[osc] ?? ''; },
  busy(layer: number, osc: number): boolean { return busy !== null && busy.layer === layer && busy.osc === osc; },

  /** A WAV file for the oscillator (an absolute path on the engine's machine). */
  load(layer: number, osc: number, path: string): void {
    const trimmed = path.trim();
    if (!trimmed) {
      errors[layer][osc] = 'name a WAV file';
      return;
    }
    ask(layer, osc, trimmed);
  },

  /** The oscillator's file emptied: the sample engine plays silence. */
  clear(layer: number, osc: number): void {
    ask(layer, osc, null);
  },

  /** The engine's answer to `sample_file`. */
  receiveDone(msg: { action: string; layer?: number; osc?: number; name?: string; path?: string; frames?: number; rate?: number }): void {
    const layer = msg.layer ?? busy?.layer ?? 0;
    const osc = msg.osc ?? busy?.osc ?? 0;
    answered();
    if (layer < 0 || layer >= LAYER_COUNT || osc < 0 || osc >= OSCS) return;
    files[layer][osc] = msg.action === 'sample_file'
      ? { name: msg.name ?? '', path: msg.path, frames: msg.frames ?? 0, rate: msg.rate ?? 0 }
      : null;
    errors[layer][osc] = '';
  },

  /** What the engine holds: `files`, one entry each oscillator of each
   *  layer that has one ({layer, osc, name, path, frames, rate}, and
   *  `missing` where the file cannot be read); those not named have none. */
  receiveState(entries: { layer: number; osc: number; name: string; path?: string; frames: number; rate: number; missing?: boolean }[]): void {
    const next: (SampleFile | null)[][] = Array.from({ length: LAYER_COUNT }, () => Array(OSCS).fill(null));
    for (const e of entries) {
      if (e.layer >= 0 && e.layer < LAYER_COUNT && e.osc >= 0 && e.osc < OSCS) {
        next[e.layer][e.osc] = { name: e.name, path: e.path, frames: e.frames, rate: e.rate, missing: e.missing };
      }
    }
    files = next;
  },

  /** A refusal: it belongs to the request that waits for its answer. */
  receiveError(message: string): void {
    if (busy) errors[busy.layer][busy.osc] = message.replace(/^sample_file: /, '');
    answered();
  },
};
