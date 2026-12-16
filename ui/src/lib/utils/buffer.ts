export const BUFFER_SIZES = [32, 64, 128, 256, 512, 1024] as const;

/** Frames the engine keeps queued in the device for a period size: two
 *  periods, three at 32 frames (PERIODS_PER_BUFFER in src/io/alsa.zig). */
export function queuedFrames(period: number): number {
  return period * (period <= 32 ? 3 : 2);
}

/** What stands beside the row: what the device keeps queued, or in a plugin the block its host plays. A host
 *  plays any size, 480 for one, and none of the six buttons is that. Until it has played one there is no number. */
export function bufferNow(fromHost: boolean, frames: number, queuedMs: number): string {
  if (!fromHost) return `${queuedMs.toFixed(1)}ms`;
  return frames > 0 ? `${frames} smp` : '-';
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
