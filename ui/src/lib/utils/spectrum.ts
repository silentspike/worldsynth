// The spectrum's display (Spectrum.svelte): log-spaced display points over
// the engine's FFT bins. Here, apart from the component, so that a test can
// read which bins a display point shows (#539 A7).

/** Bins of the engine's spectrum in a metering frame (0 to Nyquist). */
export const FFT_BINS = 512;
export const MIN_FREQ = 20;
export const MAX_FREQ = 20000;
/** Display points: log-spaced resampling for a smooth picture. */
export const DISPLAY_BINS = 256;

/** The frequency of each display point, log-spaced from MIN_FREQ to MAX_FREQ. */
export const displayFreqs: Float32Array = (() => {
  const freqs = new Float32Array(DISPLAY_BINS);
  for (let i = 0; i < DISPLAY_BINS; i++) {
    const t = i / (DISPLAY_BINS - 1);
    freqs[i] = MIN_FREQ * Math.pow(MAX_FREQ / MIN_FREQ, t);
  }
  return freqs;
})();

/** The FFT bins under each display point, at the engine's rate: with a
 *  fixed 44.1 kHz every peak of a 48 kHz engine sat 147 cents low (#539). */
export function computeBinRanges(sampleRate: number): [number, number][] {
  const nyquist = sampleRate / 2;
  const ranges: [number, number][] = [];
  for (let i = 0; i < DISPLAY_BINS; i++) {
    const freqLow = i === 0
      ? 0
      : (displayFreqs[i - 1] + displayFreqs[i]) / 2;
    const freqHigh = i === DISPLAY_BINS - 1
      ? nyquist
      : (displayFreqs[i] + displayFreqs[i + 1]) / 2;
    const binLow = Math.floor(freqLow / nyquist * FFT_BINS);
    const binHigh = Math.ceil(freqHigh / nyquist * FFT_BINS);
    ranges.push([Math.max(0, binLow), Math.min(FFT_BINS - 1, binHigh)]);
  }
  return ranges;
}
