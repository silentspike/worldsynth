// What the vocoders hear (WP-451): a sound file the engine plays to them, or
// (without one) the plugin's sidechain or the interface's first input, else
// silence. The engine answers the client that asked; what it plays comes
// to every client as `audio_in_state` (after connecting and when it
// changes), so that a window opened later shows it as well.

import { bridge } from '../bridge';
import { sameFile } from '../utils/file-name';

let file = $state('');
let playing = $state(false);
let busy = $state(false);
let lastError = $state('');
/** How long an answer of the engine is waited for. */
const ANSWER_MS = 4000;
let answerTimer: ReturnType<typeof setTimeout> | null = null;
let asked = '';

function ask(path: string | null): void {
  lastError = '';
  busy = true;
  asked = path ?? '';
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = setTimeout(() => {
    busy = false;
    lastError = 'the engine did not answer';
  }, ANSWER_MS);
  bridge.sendCommand({ cmd: 'audio_in_file', path });
}

function answered(): void {
  busy = false;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = null;
}

export const vocoderInputStore = {
  get file(): string { return file; },
  /** The file's path, as this window asked for it; none when another did (the engine says only the name). */
  get path(): string { return file.includes('/') ? file : ''; },
  get playing(): boolean { return playing; },
  get busy(): boolean { return busy; },
  get lastError(): string { return lastError; },

  /** Let the vocoders hear a WAV file (an absolute path on the engine's machine). */
  play(path: string): void {
    const trimmed = path.trim();
    if (!trimmed) {
      lastError = 'name a WAV file';
      return;
    }
    ask(trimmed);
  },

  /** No file: the live input again, or silence. */
  stop(): void {
    ask(null);
  },

  /** The engine's answer to `audio_in_file`. */
  receiveDone(action: string): void {
    answered();
    if (action === 'audio_in_file') {
      file = asked;
      playing = true;
    } else {
      file = '';
      playing = false;
    }
  },

  /** What the engine plays to the vocoders: `file` is a name, or null for none. */
  receiveState(name: string | null): void {
    // Nothing new (a window that connects again asks): the path asked for
    // here stays, and so does a refusal nobody has read yet.
    if (sameFile(playing ? file : '', name)) return;
    file = name ?? '';
    playing = name !== null && name !== '';
    // Another window's file plays now: what was refused here is over.
    lastError = '';
  },

  receiveError(message: string): void {
    answered();
    lastError = message.replace(/^audio_in_file: /, '');
  },
};
