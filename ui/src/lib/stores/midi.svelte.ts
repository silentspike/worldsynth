// MIDI State Store — tracks active notes, CC values, MIDI learn (WP-123)

interface NoteData {
  velocity: number;
  channel: number;
}

let activeNotes = $state<Map<number, NoteData>>(new Map());
let ccValues = $state<Map<number, number>>(new Map());
let midiLearnTarget = $state<number | null>(null);

export const midiStore = {
  get activeNotes() { return activeNotes; },
  get ccValues() { return ccValues; },
  get midiLearnTarget() { return midiLearnTarget; },

  noteOn(note: number, velocity: number, channel = 0): void {
    const next = new Map(activeNotes);
    next.set(note, { velocity, channel });
    activeNotes = next;
  },

  noteOff(note: number): void {
    const next = new Map(activeNotes);
    next.delete(note);
    activeNotes = next;
  },

  ccChange(cc: number, value: number): void {
    const next = new Map(ccValues);
    next.set(cc, value);
    ccValues = next;
  },

  startLearn(paramId: number): void {
    midiLearnTarget = paramId;
  },

  stopLearn(): void {
    midiLearnTarget = null;
  },

  clear(): void {
    activeNotes = new Map();
  },
} as const;
