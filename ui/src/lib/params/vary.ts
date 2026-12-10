import { PARAM_REGISTRY, type ParamMeta } from '$lib/params/registry';
import { P } from '$lib/params/engine';

/**
 * What the breeder and the randomizer vary, and how (#510, #539): the
 * controls of the sound of a layer, each within its range and on its steps.
 *
 * Left alone: the master (volume, EQ, tempo), the layer's level, place and
 * ranges, how it is played (arpeggiator) and the macros (gestures of the XY
 * pad and the mod recorder).
 */
const LEFT_ALONE = new Set(['Master', 'Layer', 'Arp', 'Macros']);
/** Oscillator engines that need what may not be there (a sample, a model): not chosen by chance. */
const OSC_ENGINE_LAST_SAFE = 12;
const OSC_ENGINES = new Set<number>([P.osc1_engine, P.osc2_engine, P.osc3_engine]);
/** A state of playing, not of the sound: a frozen delay holds what it has, the live input
 *  listens or not. */
const STATES = new Set<number>([P.fx_delay_freeze, P.live_source_capture_enable]);
/** The vocoder's mix: without an input to speak through it the wet sound is silent, and a layer
 *  at a mix of 1 with it. Its other controls vary: they are heard once the mix is up. */
const NEEDS_INPUT = new Set<number>([P.fx_vocoder_mix]);
/** A control with this few steps is a choice or a switch: it moves a step at a time. */
const MOST_CHOICES = 16;

/** The controls of a layer's sound that may be varied. */
export const SOUND_PARAMS: ParamMeta[] = PARAM_REGISTRY.filter(
  (m) => m.perLayer && !LEFT_ALONE.has(m.group) && !STATES.has(m.id) && !NEEDS_INPUT.has(m.id) && m.max > m.min,
);

/** How many steps a control has (Infinity: continuous). */
export function choices(meta: ParamMeta): number {
  return meta.step > 0 ? Math.round((meta.max - meta.min) / meta.step) : Infinity;
}

/** A choice or a switch (waveforms, types, octaves). */
export function isChoice(meta: ParamMeta): boolean {
  return choices(meta) <= MOST_CHOICES;
}

/** The highest value chance may give. */
export function highest(meta: ParamMeta): number {
  return OSC_ENGINES.has(meta.id) ? Math.min(meta.max, OSC_ENGINE_LAST_SAFE) : meta.max;
}

/** Within the range and on a step of it. */
export function held(meta: ParamMeta, value: number): number {
  const top = highest(meta);
  const inside = Math.min(top, Math.max(meta.min, value));
  if (!(meta.step > 0)) return inside;
  const stepped = meta.min + Math.round((inside - meta.min) / meta.step) * meta.step;
  // Rounded to the step's own decimals, so that 0.1 + 0.2 stays 0.3.
  const decimals = Math.max(0, -Math.floor(Math.log10(meta.step)) + 1);
  return Math.min(top, Math.max(meta.min, Number(stepped.toFixed(decimals))));
}

/** A wide range of a positive quantity (Hz, seconds) moves by ratios. */
export function byRatio(meta: ParamMeta): boolean {
  return meta.min > 0 && meta.max / meta.min >= 100;
}

/** Where a value stands in its range, 0 to 1. */
export function position(meta: ParamMeta, value: number): number {
  if (byRatio(meta)) return Math.log(value / meta.min) / Math.log(meta.max / meta.min);
  return (value - meta.min) / (meta.max - meta.min);
}

/**
 * A value moved by up to `share` of its range either way (by ratios where
 * the range is wide); a choice is drawn anew with the chance `share`.
 */
export function moved(meta: ParamMeta, value: number, share: number, random: () => number = Math.random): number {
  if (isChoice(meta)) {
    if (random() >= share) return held(meta, value);
    const count = Math.round((highest(meta) - meta.min) / meta.step);
    return held(meta, meta.min + Math.floor(random() * (count + 1)) * meta.step);
  }
  const offset = (random() - 0.5) * 2 * share;
  if (byRatio(meta)) return held(meta, value * Math.pow(meta.max / meta.min, offset));
  return held(meta, value + offset * (meta.max - meta.min));
}
