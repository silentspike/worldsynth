// The pitch of the audio input (#535): what the engine's follower finds in
// what comes in (a file, the plugin's sidechain, the standalone's
// --modulator-input). The engine sends `input_pitch` twenty times a second
// while a slot of the matrix reads In Pitch or In Conf or a layer plays the
// input, and once with `running: false` when nothing uses it any more.

export interface InputPitchState {
  /** The follower runs (something uses it). */
  running: boolean;
  /** Hz; 0 where no pitch is heard. */
  hz: number;
  /** MIDI note with its fraction; 0 where no pitch is heard. */
  note: number;
  /** How sure the follower is, 0 to 1. */
  conf: number;
  /** Level of what comes in, dBFS. */
  level_db: number;
}

const IDLE: InputPitchState = { running: false, hz: 0, note: 0, conf: 0, level_db: -120 };

let state = $state<InputPitchState>({ ...IDLE });

function num(v: unknown, fallback: number): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : fallback;
}

export const inputPitchStore = {
  get state(): InputPitchState {
    return state;
  },
  receive(msg: Record<string, unknown>): void {
    if (msg.running !== true) {
      state = { ...IDLE };
      return;
    }
    state = {
      running: true,
      hz: num(msg.hz, 0),
      note: num(msg.note, 0),
      conf: num(msg.conf, 0),
      level_db: num(msg.level_db, -120),
    };
  },
};
