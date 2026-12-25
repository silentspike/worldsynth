/**
 * The mod recorder: it records where Macro 1 and Macro 2 are (the XY pad)
 * and has the engine play that gesture back into them. What is recorded
 * lives in the engine's parameters, so a preset and the plugin state keep
 * it; this store only records, and shows what the engine has.
 */
import { paramStore, meteringStore } from './params.svelte';
import { P, MOD_REC_BASE, MOD_REC_KNOTS } from '$lib/params/engine';
import { cornersOf, knotValues, knotsFrom, playingAt, wholeBeats, type Knot, type Sample } from '$lib/utils/gesture';

/** A recording ends by itself after this long. */
export const MAX_RECORDING_S = 10;
/** Shorter than this is a click, not a gesture. */
const MIN_RECORDING_S = 0.1;

let recording = $state(false);
/** What has been recorded so far, for the display while recording. */
let taken = $state<Sample[]>([]);
let startedAt = 0;
let raf = 0;
/** Whether the next recording is fitted to the tempo. */
let syncWanted = $state(false);

function on(id: number): boolean {
  return paramStore.stored(id, 0) >= 0.5;
}

const knots = $derived.by<Knot[]>(() => {
  const values: number[] = [];
  for (let i = 0; i < 3 * MOD_REC_KNOTS; i++) values.push(paramStore.stored(MOD_REC_BASE + i, i % 3 === 0 ? 1 : 0));
  return knotsFrom(values);
});

/** The tempo the engine runs at: in a host that is the host's, not the tempo parameter. */
function tempo(): number {
  return meteringStore.tempo;
}

function beats(): number {
  return paramStore.stored(P.rec_beats, 0);
}

function lengthS(): number {
  const count = beats();
  return count >= 0.5 ? (count * 60) / tempo() : paramStore.stored(P.rec_length, 0);
}

function sample(): void {
  if (!recording) return;
  const t = (performance.now() - startedAt) / 1000;
  taken.push({ t, x: paramStore.stored(P.macro_1, 0), y: paramStore.stored(P.macro_2, 0) });
  if (t >= MAX_RECORDING_S) {
    recorder.stop();
    return;
  }
  raf = requestAnimationFrame(sample);
}

export const recorder = {
  get recording(): boolean {
    return recording;
  },
  /** The samples of a recording under way. */
  get taken(): Sample[] {
    return taken;
  },
  /** The corners the engine has. */
  get knots(): Knot[] {
    return knots;
  },
  /** Whether there is a gesture to play. */
  get recorded(): boolean {
    return paramStore.stored(P.rec_length, 0) >= MIN_RECORDING_S / 2;
  },
  /** How long a round lasts, in seconds, at the tempo of now. */
  get lengthS(): number {
    return lengthS();
  },
  /** The length in beats while it runs with the tempo, 0 otherwise. */
  get beats(): number {
    return beats();
  },
  get playing(): boolean {
    return on(P.rec_play);
  },
  get loop(): boolean {
    return on(P.rec_loop);
  },
  /** Runs with the tempo: the gesture has a length in beats, or the next one will get one. */
  get sync(): boolean {
    return beats() >= 0.5 || (!this.recorded && syncWanted);
  },
  get keyStart(): boolean {
    return on(P.rec_trigger);
  },
  /**
   * Where the gesture stands now (0 to 1), or -1 while nothing plays. The
   * engine says so 20 times a second; between two of its words the time
   * that has passed is added.
   */
  phaseNow(now: number = performance.now()): number {
    const heard = meteringStore.recPhase;
    if (!(heard >= 0) || !this.playing) return -1;
    const length = lengthS();
    if (!(length > 0)) return heard;
    const phase = heard + Math.min(0.2, Math.max(0, now - meteringStore.arrivedAt) / 1000) / length;
    return this.loop ? phase % 1 : Math.min(1, phase);
  },
  /** Where the gesture has the two macros now, or null while nothing plays. */
  positionNow(now: number = performance.now()): [number, number] | null {
    const phase = this.phaseNow(now);
    if (phase < 0) return null;
    return playingAt(knots, phase, lengthS(), this.loop);
  },

  start(): void {
    if (recording) return;
    // What SYNC shows is what the new gesture gets (after a reload it shows the gesture that is there).
    syncWanted = this.sync;
    // While a gesture plays the macros are not the pad's: give them back first.
    if (this.playing) paramStore.send(P.rec_play, 0);
    taken = [];
    startedAt = performance.now();
    recording = true;
    sample();
  },
  stop(): void {
    if (!recording) return;
    recording = false;
    if (raf) cancelAnimationFrame(raf);
    raf = 0;
    const length = taken.length > 0 ? taken[taken.length - 1].t : 0;
    if (length < MIN_RECORDING_S) {
      taken = [];
      return;
    }
    const values = knotValues(cornersOf(taken));
    for (let i = 0; i < values.length; i++) paramStore.send(MOD_REC_BASE + i, values[i]);
    paramStore.send(P.rec_length, length);
    paramStore.send(P.rec_beats, syncWanted ? wholeBeats(length, tempo()) : 0);
    taken = [];
    // Like a looper: what was played comes back at once.
    paramStore.send(P.rec_play, 1);
  },
  toggleRecord(): void {
    if (recording) this.stop();
    else this.start();
  },
  togglePlay(): void {
    if (recording || !this.recorded) return;
    paramStore.send(P.rec_play, this.playing ? 0 : 1);
  },
  toggleLoop(): void {
    paramStore.send(P.rec_loop, this.loop ? 0 : 1);
  },
  toggleSync(): void {
    const wanted = !this.sync;
    syncWanted = wanted;
    // Off takes the beats away, also those set by hand before anything is recorded.
    if (!wanted) paramStore.send(P.rec_beats, 0);
    else if (this.recorded) paramStore.send(P.rec_beats, wholeBeats(paramStore.stored(P.rec_length, 0), tempo()));
  },
  toggleKeyStart(): void {
    paramStore.send(P.rec_trigger, this.keyStart ? 0 : 1);
  },
  /** The pad was touched while a gesture plays: the hand has the macros again. */
  takeOver(): void {
    if (this.playing) paramStore.send(P.rec_play, 0);
  },
  clear(): void {
    if (recording) {
      recording = false;
      if (raf) cancelAnimationFrame(raf);
      raf = 0;
      taken = [];
    }
    paramStore.send(P.rec_play, 0);
    paramStore.send(P.rec_length, 0);
    paramStore.send(P.rec_beats, 0);
  },
};
