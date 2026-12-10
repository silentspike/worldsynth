/**
 * A recorded move of the XY pad, and what the engine plays of it
 * (src/engine/mod_recorder.zig). The engine keeps the corners of the move:
 * a point where a straight line between its neighbours would miss the hand
 * the most. Evenly spread points lose a quick wiggle; corners keep every
 * turn, a hold is two points and a jump is two points close together.
 */
import { MOD_REC_KNOTS } from '$lib/params/engine';

/** Where the pad was, `t` seconds into the recording. */
export interface Sample {
  t: number;
  x: number;
  y: number;
}

/** A corner of the gesture: `when` is 0 to 1 of its length. */
export interface Knot {
  when: number;
  x: number;
  y: number;
}

/** How long the way back to the first value of a loop takes (the engine's SEAM_S). */
export const SEAM_S = 0.03;
/** The seam is never more than this part of the loop. */
export const SEAM_PART = 0.25;
/** A point less than this off the straight line is not worth a corner (half a step of ten bits). */
const FINE = 1 / 2048;

function onTheLine(a: Sample, b: Sample, t: number): [number, number] {
  const along = b.t > a.t ? (t - a.t) / (b.t - a.t) : 1;
  return [a.x + (b.x - a.x) * along, a.y + (b.y - a.y) * along];
}

/** The indices of the samples kept as corners: again and again the sample the lines miss the most. */
function chosenCorners(samples: Sample[], count: number): number[] {
  const chosen = [0, samples.length - 1];
  while (chosen.length < count) {
    let worst = -1;
    let worstBy = FINE;
    let place = 0;
    for (let s = 0; s + 1 < chosen.length; s++) {
      const a = samples[chosen[s]];
      const b = samples[chosen[s + 1]];
      for (let k = chosen[s] + 1; k < chosen[s + 1]; k++) {
        const [x, y] = onTheLine(a, b, samples[k].t);
        const off = Math.max(Math.abs(samples[k].x - x), Math.abs(samples[k].y - y));
        if (off > worstBy) {
          worstBy = off;
          worst = k;
          place = s + 1;
        }
      }
    }
    if (worst < 0) break;
    chosen.splice(place, 0, worst);
  }
  return chosen;
}

/** The corners of a move, at most `count` of them. */
export function cornersOf(samples: Sample[], count: number = MOD_REC_KNOTS): Knot[] {
  if (samples.length === 0) return [];
  const start = samples[0].t;
  const length = samples[samples.length - 1].t - start;
  if (samples.length === 1 || !(length > 0)) return [{ when: 0, x: samples[0].x, y: samples[0].y }];
  return chosenCorners(samples, count).map((k) => ({
    when: (samples[k].t - start) / length,
    x: samples[k].x,
    y: samples[k].y,
  }));
}

/** How far the corners are off the move where they are off the most. */
export function worstMiss(samples: Sample[], knots: Knot[]): number {
  if (samples.length < 2 || knots.length === 0) return 0;
  const start = samples[0].t;
  const length = samples[samples.length - 1].t - start;
  let worst = 0;
  for (const sample of samples) {
    const [x, y] = gestureAt(knots, (sample.t - start) / length);
    worst = Math.max(worst, Math.abs(sample.x - x), Math.abs(sample.y - y));
  }
  return worst;
}

/** The corners as the engine reads them: `count` times (when, x, y); what is left over stands at the end. */
export function knotValues(knots: Knot[], count: number = MOD_REC_KNOTS): number[] {
  const out: number[] = [];
  const last = knots.length > 0 ? knots[knots.length - 1] : { when: 1, x: 0, y: 0 };
  for (let k = 0; k < count; k++) {
    const knot = k < knots.length ? knots[k] : { when: 1, x: last.x, y: last.y };
    out.push(knot.when, knot.x, knot.y);
  }
  return out;
}

/** The corners out of the engine's values. */
export function knotsFrom(values: ArrayLike<number>): Knot[] {
  const knots: Knot[] = [];
  const clean = (value: number): number => (Number.isFinite(value) ? Math.min(1, Math.max(0, value)) : 0);
  for (let k = 0; 3 * k + 2 < values.length; k++) {
    knots.push({ when: clean(values[3 * k]), x: clean(values[3 * k + 1]), y: clean(values[3 * k + 2]) });
  }
  return knots;
}

/** Where the gesture is at `phase` (0 to 1): the straight lines the engine draws. */
export function gestureAt(knots: Knot[], phase: number): [number, number] {
  if (knots.length === 0) return [0, 0];
  let time = knots[0].when;
  if (!(phase > time)) return [knots[0].x, knots[0].y];
  for (let k = 0; k + 1 < knots.length; k++) {
    const next = Math.max(time, knots[k + 1].when);
    if (phase < next) {
      const along = (phase - time) / (next - time);
      return [
        knots[k].x + (knots[k + 1].x - knots[k].x) * along,
        knots[k].y + (knots[k + 1].y - knots[k].y) * along,
      ];
    }
    time = next;
  }
  const last = knots[knots.length - 1];
  return [last.x, last.y];
}

/** The gesture as it is played: once as it is, in a loop with its end led back to its beginning. */
export function playingAt(knots: Knot[], phase: number, lengthS: number, loop: boolean): [number, number] {
  const out = gestureAt(knots, phase);
  if (!loop || !(lengthS > 0)) return out;
  const seam = Math.min(SEAM_S / lengthS, SEAM_PART);
  const into = phase - (1 - seam);
  if (!(into > 0)) return out;
  const weight = 0.5 - 0.5 * Math.cos(Math.PI * Math.min(into / seam, 1));
  const first = gestureAt(knots, 0);
  const last = gestureAt(knots, 1);
  const held = (value: number): number => Math.min(1, Math.max(0, value));
  return [held(out[0] + weight * (first[0] - last[0])), held(out[1] + weight * (first[1] - last[1]))];
}

/** A gesture of `seconds` at `bpm` in whole beats: the nearest, one at least. */
export function wholeBeats(seconds: number, bpm: number): number {
  return Math.max(1, Math.round((seconds * bpm) / 60));
}
