// The MIDI clock of the standalone, in and out (io/ws_clock.zig). The
// engine pushes `clock_state` when it changes; this holds what it said last.

import { bridge } from '../bridge';

export interface ClockState {
  /** False in a plugin: the host's transport is the clock there. */
  available: boolean;
  /** The switch: a clock that comes in leads the tempo. */
  follow: boolean;
  /** The switch: the synth sends a clock. */
  send: boolean;
  /** There is a MIDI output, and it is open for it. */
  port: boolean;
  /** A clock comes in. */
  heard: boolean;
  /** It leads the tempo. */
  leading: boolean;
  /** It was started (Start or Continue, no Stop since). */
  running: boolean;
  bpm: number;
  /** Messages that came while no audio ran and were dropped. */
  dropped: number;
}

const NONE: ClockState = { available: false, follow: true, send: false, port: false, heard: false, leading: false, running: false, bpm: 0, dropped: 0 };

let state = $state<ClockState>(NONE);
let refused = $state('');

export const clockStore = {
  get state() { return state; },
  /** Why the last `clock_set` was refused or not saved; empty when it was not. */
  get refused() { return refused; },

  receive(msg: Partial<ClockState>): void {
    state = { ...NONE, ...msg };
    // A refusal stays until it is read or the switch is used again: while a
    // clock comes in the engine sends this by itself.
  },

  receiveError(error: string): void {
    refused = error;
  },

  dismissError(): void {
    refused = '';
  },

  setFollow(on: boolean): void {
    refused = '';
    bridge.sendCommand({ cmd: 'clock_set', follow: on });
  },

  setSend(on: boolean): void {
    refused = '';
    bridge.sendCommand({ cmd: 'clock_set', send: on });
  },
};
