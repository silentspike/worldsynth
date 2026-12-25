/**
 * One period of each LFO waveform as the engine plays it (dsp/lfo.zig,
 * waveform_at), for the picture in the LFO section: `t` from 0 to 1, the
 * value from -1 to 1. The saw was drawn falling and the triangle from its
 * middle, while the engine's saw rises and its triangle starts at the top.
 *
 * Sample and hold, and the random waveform that glides between its values,
 * are shown over several periods, with values that stand for the random ones.
 */
export const HELD_PERIODS = 8;

/** The value sample and hold keeps through a period, for the picture. */
function held(period: number): number {
  return Math.sin(period * 1.7 + 0.3) * 0.8 + Math.cos(period * 2.3) * 0.2;
}

export function lfoWaveAt(waveform: string, t: number): number {
  switch (waveform) {
    case 'Sine':
      return Math.sin(t * Math.PI * 2);
    case 'Triangle':
      return 4 * Math.abs(t - 0.5) - 1;
    case 'Saw':
      return 2 * t - 1;
    case 'Square':
      return t < 0.5 ? 1 : -1;
    case 'S&H':
      return held(Math.floor(t * HELD_PERIODS));
    case 'Random': {
      // From the value held to the next, without a corner at either.
      const period = Math.floor(t * HELD_PERIODS);
      const p = t * HELD_PERIODS - period;
      return held(period) + (held(period + 1) - held(period)) * p * p * (3 - 2 * p);
    }
    default:
      return 0;
  }
}

/** What the engine makes of the rate at audio rate (param.zig, AUDIO_RATE_FACTOR): 0.01 to 20 Hz are 2.5 Hz to 5 kHz. */
export const AUDIO_RATE_FACTOR = 250;

/** The rate of an LFO at audio rate as the knob shows it, in Hz. */
export function audioRate(rate: number): string {
  const hz = rate * AUDIO_RATE_FACTOR;
  return hz < 10 ? hz.toFixed(1) : Math.round(hz).toString();
}
