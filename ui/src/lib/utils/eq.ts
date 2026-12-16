/**
 * The master EQ as the engine runs it, for drawing it.
 *
 * Eight bells in series at fixed frequencies; what the engine takes for a
 * band is its gain (parameter 88 plus the band). A band set to the linear
 * gain G is, to within a quarter of a dB from 20 Hz to 20 kHz at any sample
 * rate, the analog bell
 *
 *     |H|² = ((1 - u)² + (G/Q²) u) / ((1 - u)² + u/(G Q²)),   u = (f/f0)²
 *
 * (src/dsp/effects/eq.zig: the filter there is matched to this bell, not a
 * transform of it). The bands are in series, so their gains in dB add.
 * test_eq_bands.py holds frequencies, Q and this formula against the engine.
 */
export const EQ_BAND_FREQS: readonly number[] = [60, 170, 310, 600, 1000, 3000, 6000, 12000];
export const EQ_Q = 1 / 0.71;

/** Gain in dB at `freq` of a band at `bandFreq` set to `gainDb`. */
export function bellDb(freq: number, bandFreq: number, gainDb: number): number {
  if (gainDb === 0) return 0;
  const gain = Math.pow(10, gainDb / 20);
  const u = (freq / bandFreq) * (freq / bandFreq);
  const gap = (1 - u) * (1 - u);
  const q2 = EQ_Q * EQ_Q;
  return 10 * Math.log10((gap + (gain / q2) * u) / (gap + u / (gain * q2)));
}

/** Gain in dB at `freq` of the whole EQ with its bands set to `gainsDb`. */
export function responseDb(freq: number, gainsDb: readonly number[]): number {
  let total = 0;
  for (let band = 0; band < EQ_BAND_FREQS.length; band++) {
    total += bellDb(freq, EQ_BAND_FREQS[band], gainsDb[band] ?? 0);
  }
  return total;
}

// ── The parametric master EQ (#483) ─────────────────────────────
// Each band has its own frequency (662 + band, 20 Hz to 20 kHz; its default
// the fixed frequency above), its own Q (670 + band, 0.3 to 10; default
// EQ_Q) beside its gain (88 + band, ±12 dB). Band 1 can be a low shelf
// (678) and band 8 a high shelf (679). The core follows the analog shapes
// below, the bells to 0.03 dB and the shelves to 0.34 dB up to 20 kHz, so
// the curve draws them analog, each band's dB added (2026-12-02).
// The parameters are named in EqEditor.svelte (P.eq_band_N_freq and the
// rest); this module stays free of imports so node runs its tests as is.

export const EQ_FREQ_MIN = 20;
export const EQ_FREQ_MAX = 20000;
export const EQ_Q_MIN = 0.3;
export const EQ_Q_MAX = 10;

export type EqShape = 'bell' | 'lowShelf' | 'highShelf';

export interface EqBandSpec {
  freq: number;
  gainDb: number;
  q: number;
  shape: EqShape;
}

/**
 * Gain in dB at `freq` of a shelf with its corner at `cornerFreq`: the analog
 * RBJ shelf with A = sqrt(G) and qs = Q * 0.71 / sqrt(2) (at the default Q,
 * 1/sqrt(2): no overshoot). At the corner it is half the gain in dB; the low
 * shelf reaches the whole gain below it, the high shelf above it.
 *
 *     low:  |H|² = A² ((A - u)² + (A/qs²) u) / ((1 - A u)² + (A/qs²) u)
 *     high: |H|² = A² ((1 - A u)² + (A/qs²) u) / ((A - u)² + (A/qs²) u)
 */
export function shelfDb(freq: number, cornerFreq: number, gainDb: number, q: number, high: boolean): number {
  if (gainDb === 0) return 0;
  const a = Math.pow(10, gainDb / 40);
  const qs = (q * 0.71) / Math.SQRT2;
  const u = (freq / cornerFreq) * (freq / cornerFreq);
  const damp = (a / (qs * qs)) * u;
  const lowSide = (a - u) * (a - u) + damp;
  const highSide = (1 - a * u) * (1 - a * u) + damp;
  return 10 * Math.log10((a * a * (high ? highSide : lowSide)) / (high ? lowSide : highSide));
}

/** Gain in dB at `freq` of a bell at `bandFreq` with its own Q. */
export function bellQDb(freq: number, bandFreq: number, gainDb: number, q: number): number {
  if (gainDb === 0) return 0;
  const gain = Math.pow(10, gainDb / 20);
  const u = (freq / bandFreq) * (freq / bandFreq);
  const gap = (1 - u) * (1 - u);
  const q2 = q * q;
  return 10 * Math.log10((gap + (gain / q2) * u) / (gap + u / (gain * q2)));
}

/** Gain in dB at `freq` of one band of the parametric EQ. */
export function bandDb(freq: number, band: EqBandSpec): number {
  if (band.shape === 'bell') return bellQDb(freq, band.freq, band.gainDb, band.q);
  return shelfDb(freq, band.freq, band.gainDb, band.q, band.shape === 'highShelf');
}

/** Gain in dB at `freq` of the whole parametric EQ: the bands in series, their dB added. */
export function eqResponseDb(freq: number, bands: readonly EqBandSpec[]): number {
  let total = 0;
  for (const band of bands) total += bandDb(freq, band);
  return total;
}

/** The shape of band `index` (0..7) with the two shelf switches. */
export function bandShape(index: number, lowShelf: boolean, highShelf: boolean): EqShape {
  if (index === 0 && lowShelf) return 'lowShelf';
  if (index === EQ_BAND_FREQS.length - 1 && highShelf) return 'highShelf';
  return 'bell';
}

/** A frequency moved by `octaves` (a drag or an arrow key), kept in 20 Hz..20 kHz. */
export function movedFreq(freq: number, octaves: number): number {
  return Math.min(EQ_FREQ_MAX, Math.max(EQ_FREQ_MIN, freq * Math.pow(2, octaves)));
}

/** A Q moved by `steps` of the wheel, a twelfth of an octave each, kept in 0.3..10. */
export function movedQ(q: number, steps: number): number {
  return Math.min(EQ_Q_MAX, Math.max(EQ_Q_MIN, q * Math.pow(2, steps / 12)));
}

/** "60 Hz", "1.2 kHz", for titles and labels. */
export function formatFreq(freq: number): string {
  if (freq >= 1000) return `${(freq / 1000).toFixed(freq >= 10000 ? 1 : 2)} kHz`;
  return `${Math.round(freq)} Hz`;
}

/**
 * What was typed for a frequency: "1500", "1.5k", "1,5 kHz", and with its
 * thousands apart "1 500", "1,500", "12.000 Hz" (the field goes in tenths, so
 * three digits behind the mark are no fraction). NaN for what is no number.
 */
export function parseFreq(text: string): number {
  const said = text.trim().replace(/(\d)\s+(?=\d)/g, '$1');
  const thousands = /^(\d{1,2})[.,](\d{3})(?!\d)(?!\s*k)/i.exec(said);
  if (thousands) return Number(thousands[1] + thousands[2]);
  const number = said.replace(',', '.');
  return parseFloat(number) * (/^[\d.]+\s*k/i.test(number) ? 1000 : 1);
}
