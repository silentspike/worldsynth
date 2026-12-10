export const BUFFER_SIZES = [32, 64, 128, 256, 512, 1024] as const;

/** Frames the engine keeps queued in the device for a period size: two
 *  periods, three at 32 frames (PERIODS_PER_BUFFER in src/io/alsa.zig). */
export function queuedFrames(period: number): number {
  return period * (period <= 32 ? 3 : 2);
}

/** Period size that belongs to the output latency the engine reports (the
 *  queued frames, not one period). 0 while no latency is known. */
export function bufferSizeForLatency(latencyMs: number, sampleRate = 48000): number {
  const frames = (latencyMs * sampleRate) / 1000;
  if (!(frames > 0)) return 0;
  let best = 0;
  let bestError = Infinity;
  for (const size of BUFFER_SIZES) {
    const error = Math.abs(Math.log(frames / queuedFrames(size)));
    if (error < bestError) {
      bestError = error;
      best = size;
    }
  }
  return best;
}
