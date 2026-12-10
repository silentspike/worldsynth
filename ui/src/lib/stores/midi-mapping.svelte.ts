// MIDI Learn and the controller mappings (#540).
//
// The engine learns a controller, plays it on the audio thread, keeps the
// mappings across starts and tells every client (`midi_map`: the mappings and
// what it is learning). This store shows that and asks the engine; it plays
// nothing itself. Before #540 the UI learned and played the mappings on its
// own: at 20 Hz, only the last controller of each tick, on a straight line,
// only while it was open, and forgot them when it closed.
//
// Learning is a visible mode (the LEARN button), not a right click: with it
// on, a click on a knob or slider asks the engine to learn that parameter.

import { inLayer } from './params.svelte';
import { bridge } from '../bridge';

export interface CcMapping {
  cc: number;
  /** The engine's number of the parameter, its layer included (WP-499). */
  paramId: number;
  min: number;
  max: number;
}

let mappings = $state<CcMapping[]>([]);
/** The engine number being learned, as the engine says; null when none. */
let learning = $state<number | null>(null);
/** The LEARN mode of the UI: clicks on controls arm them. */
let learnMode = $state(false);

export const midiMappingStore = {
  get mappings() { return mappings; },
  get learning() { return learning; },
  get learnMode() { return learnMode; },

  setLearnMode(on: boolean): void {
    learnMode = on;
    if (!on && learning !== null) bridge.sendCommand({ cmd: 'midi_learn_stop' });
  },

  /** Learn the parameter of a control (or stop, when it is being learned). */
  arm(paramId: number, min: number, max: number): void {
    const number = inLayer(paramId);
    if (learning === number) {
      bridge.sendCommand({ cmd: 'midi_learn_stop' });
      return;
    }
    bridge.sendCommand({ cmd: 'midi_learn_start', id: number, min, max });
  },

  stopLearn(): void {
    bridge.sendCommand({ cmd: 'midi_learn_stop' });
  },

  isLearning(paramId: number): boolean {
    return learning === inLayer(paramId);
  },

  isMapped(paramId: number): boolean {
    const number = inLayer(paramId);
    return mappings.some((m) => m.paramId === number);
  },

  getMappingForParam(paramId: number): CcMapping | undefined {
    const number = inLayer(paramId);
    return mappings.find((m) => m.paramId === number);
  },

  /** Remove the controller of one mapping. */
  unmap(cc: number): void {
    bridge.sendCommand({ cmd: 'midi_unmap', cc });
  },

  clearAll(): void {
    bridge.sendCommand({ cmd: 'midi_map_clear' });
  },

  /** Ask the engine for its mappings (after connecting). */
  request(): void {
    bridge.sendCommand({ cmd: 'midi_map_get' });
  },

  /** What the engine reported (`midi_map`). */
  receive(msg: { learning?: unknown; mappings?: unknown }): void {
    learning = typeof msg.learning === 'number' ? msg.learning : null;
    const list = Array.isArray(msg.mappings) ? msg.mappings : [];
    mappings = list
      .filter((m) => typeof m?.cc === 'number' && typeof m?.id === 'number')
      .map((m) => ({ cc: m.cc, paramId: m.id, min: Number(m.min), max: Number(m.max) }));
  },
} as const;
