import { bridge, type MeteringData, type RuntimeData, type StereoImage } from '../bridge';
import type { LivePicture, SmallScopes } from '../utils/metering-frame';
import { P, SHARED_PARAMS, LAYER_STRIDE } from '$lib/params/engine';
import { layerStore, connectLayerSwitches } from './layer.svelte';
import { toldChange } from './changes';
import { forgetLastOn, historyLeft, reported } from './lastOn';
import { sentTo, type Sent } from '$lib/utils/sent';

const SHARED = new Set<number>(SHARED_PARAMS);

connectLayerSwitches(
  (layer) => (values[P.layer_on + layer * LAYER_STRIDE] ?? (layer === 0 ? 1 : 0)) >= 0.5,
  (layer, on) => paramStore.sendExact(P.layer_on + layer * LAYER_STRIDE, on ? 1 : 0),
);

/** The number of a parameter in the active layer (WP-499). A number below
 *  LAYER_STRIDE is a layer's own as the components name it and becomes the
 *  active layer's; the engine's shared ones (master volume, EQ, tempo) and
 *  a number a component already gave its layer stand as they are. */
export function inLayer(id: number): number {
  if (id >= LAYER_STRIDE || SHARED.has(id)) return id;
  return id + layerStore.active * LAYER_STRIDE;
}

const TEMPO_PARAM = P.tempo;

// ── Parameter Store (CQRS: Command + Query) ──────────────────

let values = $state<Record<string, number>>({});
// Counts the complete parameter states received from the engine (after
// connecting and after a reset). Controls that keep state of their own
// (selects, toggles) are rebuilt when it changes and read their state here.
let fullSyncEpoch = $state(0);
let fullSyncPending = false;

export const paramStore = {
  get values() {
    return values;
  },
  get(id: number): number {
    return values[inLayer(id)] ?? 0;
  },
  /** Value the engine reported or the UI sent, `fallback` if none is known yet. */
  stored(id: number, fallback: number): number {
    return values[inLayer(id)] ?? fallback;
  },
  /** The value of a parameter of a named layer (shared ones are the engine's). */
  storedIn(layer: number, id: number, fallback: number): number {
    return values[SHARED.has(id) ? id : id + layer * LAYER_STRIDE] ?? fallback;
  },
  /** The value under an engine number as it is (no layer is added). */
  storedExact(id: number, fallback: number): number {
    return values[id] ?? fallback;
  },
  /** The value under an engine number as it is (no layer is added). */
  getExact(id: number): number | undefined {
    return values[id];
  },
  get fullSyncEpoch(): number {
    return fullSyncEpoch;
  },
  /** The whole parameter state of the engine (message `param_values` with `full`). */
  receiveFull(ids: ArrayLike<number>, vals: ArrayLike<number>): void {
    forgetLastOn();
    for (let i = 0; i < ids.length; i++) {
      values[ids[i]] = vals[i];
    }
    // The engine sends a whole state as one message a layer: the sections
    // are made anew once for all of them, not four times (#539).
    if (fullSyncPending) return;
    fullSyncPending = true;
    const soon = (step: () => void) => (typeof requestAnimationFrame === 'function' ? requestAnimationFrame(step) : setTimeout(step, 16));
    const bump = () => {
      // A number that is being typed would go with its section. The values are
      // in already; the sections wait until the field is closed.
      if (typeof document !== 'undefined' && document.activeElement?.hasAttribute('data-typing')) {
        soon(bump);
        return;
      }
      fullSyncPending = false;
      fullSyncEpoch += 1;
    };
    soon(bump);
  },
  /** What any control sent last for this parameter (utils/sent.ts); `exact`: the engine's number as it is. */
  sent(id: number, exact = false): Sent {
    return sentTo(exact ? id : inLayer(id));
  },
  send(id: number, val: number): void {
    const number = inLayer(id);
    const before = values[number];
    values[number] = val;
    sentTo(number).value = val;
    bridge.sendParam(number, val);
    historyLeft();
    toldChange(number, before, val);
  },
  /** A control of parameter `id` (of the layer shown) taken or let go (#524). */
  gesture(id: number, begin: boolean): void {
    bridge.sendGesture(inLayer(id), begin);
  },
  /** `send` to an engine number as it is (no layer is added). */
  sendExact(id: number, val: number): void {
    const before = values[id];
    values[id] = val;
    sentTo(id).value = val;
    bridge.sendParam(id, val);
    historyLeft();
    toldChange(id, before, val);
  },
  /** WP-193: Engine → UI Readback. Setzt den lokalen Wert OHNE an die Engine
   *  zurückzuschicken (sonst Feedback-Loop). Svelte-Reactivity triggert
   *  automatisch weil `values` ein $state-Objekt ist. */
  receive(id: number, val: number): void {
    reported(id, values[id], val);
    values[id] = val;
  },
  /** WP-193: Batch-Variante für param_values-Push vom Scene-Worker.
   *  ArrayLike erlaubt Array<number> UND TypedArray (Float64Array etc.). */
  receiveBatch(ids: ArrayLike<number>, vals: ArrayLike<number>): void {
    for (let i = 0; i < ids.length; i++) {
      reported(ids[i], values[ids[i]], vals[i]);
      values[ids[i]] = vals[i];
    }
  },
};

// ── Metering Store (Query-only, readonly) ────────────────────

let meteringAt = 0;
// The rate the engine runs at, from its `engine_info` (#539): the spectrum
// places its bins by it. 48 kHz until the engine says.
let engineSampleRate = $state(48000);

/** Sets the engine's sample rate (from `engine_info`); ignores what is not a rate. */
export function setEngineSampleRate(rate: unknown): void {
  if (typeof rate === 'number' && Number.isFinite(rate) && rate >= 8000 && rate <= 768000) engineSampleRate = rate;
}
// Raw: a frame replaces the whole object twenty times a second, and nothing
// in it is changed in place. As a deep proxy every reader of any field ran
// again through the proxy of every array (#539 B5).
let metering = $state.raw<MeteringData>({
  level: [0, 0],
  peak: [0, 0],
  fft: new Float32Array(512),
  waveform: new Float32Array(512),
  cpu: 0,
  activeNotes: new Uint8Array(16),
  audioLatencyMs: 0,
  wsRttMs: 0,
  recPhase: -1,
  tempo: 0,
  tempoFromHost: false,
});

// What the scopes draw, apart from the rest: it comes sixty times a second, a
// frame twenty times, and a reader of the CPU figure need not run for it.
let picture = $state.raw<LivePicture>({
  level: [0, 0],
  peak: [0, 0],
  fft: new Float32Array(512),
  waveform: new Float32Array(512),
});
/** The small scopes: a message of their own, so that a reader of one kind does not run for the other. */
let smallScopes = $state.raw<SmallScopes>({});

export const meteringStore = {
  /** The sample rate the engine runs at (Hz). */
  get sampleRate() {
    return engineSampleRate;
  },
  get level() {
    return picture.level;
  },
  get peak() {
    return picture.peak;
  },
  get fft() {
    return picture.fft;
  },
  /** The notes that sound, a 128-bit mask (note n at bit n % 8 of byte n / 8). */
  get activeNotes(): Uint8Array {
    return metering.activeNotes;
  },
  get waveform() {
    return picture.waveform;
  },
  /** The grains of the newest note: position, octaves, pan, level each (#540); undefined from an engine that does not send them. */
  get grains(): Float32Array | undefined {
    return smallScopes.grains;
  },
  /** What the audio callback measured (#540); undefined from an engine that does not send it. */
  get runtime(): RuntimeData | undefined {
    return metering.runtime;
  },
  /** The stereo image of the output; undefined from an engine that does not measure it. */
  get stereo(): StereoImage | undefined {
    return metering.stereo;
  },
  /** Two periods of each oscillator of the note played last; undefined from an engine that does not send them. */
  get oscWaves(): Float32Array[] | undefined {
    return smallScopes.oscWaves;
  },
  get cpu() {
    return metering.cpu;
  },
  get audioLatencyMs() {
    return metering.audioLatencyMs;
  },
  /** Where the recorder of the layer shown stands (WP-499). */
  get recPhase() {
    return metering.recPhases?.[layerStore.active] ?? metering.recPhase;
  },
  /** The tempo in effect in the engine (the host's while it gives one), or the tempo parameter until the engine says. */
  get tempo(): number {
    if (metering.tempo > 0) return metering.tempo;
    const set = values[TEMPO_PARAM] ?? 120;
    return Number.isFinite(set) && set > 0 ? set : 120;
  },
  /** The tempo is the host's: the tempo parameter does nothing. */
  get tempoFromHost(): boolean {
    return metering.tempoFromHost;
  },
  /** When the last metering frame arrived (performance.now()). */
  get arrivedAt() {
    return meteringAt;
  },
  get wsRttMs() {
    return metering.wsRttMs;
  },
} as const;

// Bridge → Store: Metering-Daten empfangen
bridge.onMeteringData((data: MeteringData) => {
  metering = data;
  picture = data;
  smallScopes = data;
  meteringAt = performance.now();
});
bridge.onLivePicture((shown) => {
  if ('fft' in shown) picture = shown;
  else smallScopes = shown;
});
