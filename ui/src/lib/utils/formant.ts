/**
 * The response of the voice's formant filter (filter type 3), computed as
 * src/dsp/formant_filter.zig builds it, for the curve of the filter section.
 *
 * The three controls are those of a formant filter (WP-444): the morph is the
 * vowel (A 0, E 0.25, I 0.5, O 0.75, U 1), the cutoff is where the formants
 * stand (1 kHz: as sung, Peterson & Barney; each formant moves by the cube
 * root of cutoff / 1 kHz), the resonance is how sharp they are (0 as sung,
 * 1 a quarter of the width). Five band-passes in parallel, each a
 * state-variable filter whose outputs add up, so the curve is the sum of
 * their complex responses, not of their levels: between two formants the
 * phases partly cancel, as they do in the engine.
 */

/** F1..F5 in Hz of A, E, I, O, U (formant_filter.zig VOWEL_FORMANTS). */
export const VOWEL_FORMANTS: readonly (readonly number[])[] = [
  [730, 1090, 2440, 3400, 4500],
  [530, 1840, 2480, 3400, 4500],
  [270, 2290, 3010, 3400, 4500],
  [570, 840, 2410, 3400, 4500],
  [300, 870, 2240, 3400, 4500],
];

/** The weight of each band per vowel (formant_filter.zig VOWEL_GAINS). */
export const VOWEL_GAINS: readonly (readonly number[])[] = [
  [4.0, 2.0, 0.5, 0.03, 0.01],
  [1.5, 2.0, 0.5, 0.03, 0.01],
  [1.2, 1.8, 0.6, 0.03, 0.01],
  [3.5, 1.5, 0.4, 0.03, 0.01],
  [3.0, 1.0, 0.3, 0.03, 0.01],
];

/** The damping each band had before WP-529; a band keeps the power it had with it. */
const REFERENCE_K = [0.03, 0.04, 0.06, 0.14, 0.2];

/** The cutoff at which the formants stand as sung. */
export const PLACE_REF_HZ = 1000;

export const VOWELS = ['A', 'E', 'I', 'O', 'U'] as const;

const clamp = (x: number, lo: number, hi: number): number => Math.min(hi, Math.max(lo, x));

/** How far the formants move for a cutoff (formant_filter.zig place_ratio). */
export function placeRatio(cutoffHz: number): number {
  return Math.cbrt(clamp(cutoffHz, 20, 20000) / PLACE_REF_HZ);
}

/** How wide the formants are for a resonance (formant_filter.zig width_ratio). */
export function widthRatio(resonance: number): number {
  return Math.pow(2, -2 * clamp(resonance, 0, 1));
}

/** The width in Hz of a formant at `freq` as sung (formant_filter.zig bandwidth_hz). */
export function bandwidthHz(freq: number): number {
  return clamp(50 + 0.05 * freq, 50, 300);
}

export interface FormantBand {
  /** Centre in Hz. */
  freq: number;
  /** The SVF's damping k = 2 - 2r: the band is k * freq wide at -3 dB. */
  k: number;
  /** Its weight in the sum, with the level that keeps its power and the output gain. */
  gain: number;
}

export interface FormantShape {
  bands: FormantBand[];
  /** The vowel the morph stands nearest to, and how far it is towards the next. */
  vowel: (typeof VOWELS)[number];
}

/**
 * The five bands for a morph, a cutoff and a resonance at `sampleRate`, as
 * FormantFilter.set_shape sets them: between the two neighbouring vowels
 * each formant geometrically, F = F_a^(1-t) * F_b^t, its weight linearly;
 * then every formant `placeRatio(cutoff)` times its sung frequency (below
 * 0.45 of the rate), `widthRatio(resonance)` times as wide.
 */
export function formantShape(morph: number, cutoffHz: number, resonance: number, sampleRate = 48000): FormantShape {
  const idx = clamp(morph, 0, 1) * 4;
  const lo = Math.min(4, Math.floor(idx));
  const hi = Math.min(4, lo + 1);
  const t = idx - lo;
  const place = placeRatio(cutoffHz);
  const width = widthRatio(resonance);
  const top = 0.45 * sampleRate;
  const raw: { freq: number; k: number; weight: number }[] = [];
  let maxWeight = 0;
  for (let b = 0; b < 5; b++) {
    const sung = Math.exp(Math.log(VOWEL_FORMANTS[lo][b]) * (1 - t) + Math.log(VOWEL_FORMANTS[hi][b]) * t);
    const freq = place === 1 ? sung : Math.min(top, sung * place);
    // As wide as sung times the place, a vowel scaled as a whole.
    // band_coeffs_hz: r = 1 - width_in_hz / (2 f), clamped to 0..0.995; k = 2 - 2r.
    const r = clamp(1 - (bandwidthHz(sung) * place * width) / (2 * freq), 0, 0.995);
    const k = 2 - 2 * r;
    const weight = VOWEL_GAINS[lo][b] * (1 - t) + VOWEL_GAINS[hi][b] * t;
    maxWeight = Math.max(maxWeight, weight);
    raw.push({ freq, k, weight });
  }
  const outputGain = 0.7 / Math.sqrt(Math.max(maxWeight, 1));
  const bands = raw.map((band, b) => ({
    freq: band.freq,
    k: band.k,
    gain: band.weight * Math.sqrt(band.k / REFERENCE_K[b]) * outputGain,
  }));
  return { bands, vowel: vowelAt(morph) };
}

/** The vowel a morph stands nearest to. */
export function vowelAt(morph: number): (typeof VOWELS)[number] {
  return VOWELS[Math.round(clamp(morph, 0, 1) * 4)];
}

/**
 * The filter's level in dB at `freq`: the bands' band-pass outputs added as
 * complex values. Each band is the bilinear SVF of the engine, so its
 * response at `freq` is the analog band-pass jx / (1 - x^2 + jkx) at the
 * prewarped ratio x = tan(pi f / fs) / tan(pi f0 / fs).
 */
export function formantLevelDb(shape: FormantShape, freq: number, sampleRate = 48000): number {
  const w = Math.tan((Math.PI * Math.min(freq, 0.499 * sampleRate)) / sampleRate);
  let re = 0;
  let im = 0;
  for (const band of shape.bands) {
    const x = w / Math.tan((Math.PI * Math.min(band.freq, 0.499 * sampleRate)) / sampleRate);
    // jx / (a + jb) with a = 1 - x^2, b = kx: (jx)(a - jb) / (a^2 + b^2) = (bx + jax) / (a^2 + b^2)
    const a = 1 - x * x;
    const bk = band.k * x;
    const den = a * a + bk * bk;
    re += (band.gain * bk * x) / den;
    im += (band.gain * a * x) / den;
  }
  return 20 * Math.log10(Math.max(Math.hypot(re, im), 1e-6));
}
