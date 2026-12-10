// The MIDI clock that comes into the standalone (io/ws_clock.zig). The
// engine pushes `clock_state` when it changes; this holds what it said last.

export interface ClockState {
  /** False in a plugin: the host's transport is the clock there. */
  available: boolean;
  /** A clock comes in. */
  heard: boolean;
  /** It was started (Start or Continue, no Stop since). */
  running: boolean;
  bpm: number;
  /** Messages that came while no audio ran and were dropped. */
  dropped: number;
}

const NONE: ClockState = { available: false, heard: false, running: false, bpm: 0, dropped: 0 };

let state = $state<ClockState>(NONE);

export const clockStore = {
  get state() { return state; },

  receive(msg: Partial<ClockState>): void {
    state = { ...NONE, ...msg };
  },
};
