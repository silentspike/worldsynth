// What the audio thread reports of itself (`audio_error`, ws_server.zig),
// counted by kind: the first of a kind comes at once, a fault that stays once
// a second with its reports added up.

export type AudioErrors = Readonly<Record<string, number>>;

const MEANING: Record<string, string> = {
  nan_detected: 'times a value that is no number was found and silenced',
  inf_detected: 'times an infinite value was found and silenced',
  buffer_underrun: 'blocks that came too late',
  gpu_timeout: 'blocks the GPU did not deliver in time',
  worker_timeout: 'blocks a worker did not deliver in time',
  rt_setup_degraded: 'audio threads without the priority they asked for',
};

/** `errors` with a message added; a message that is none changes nothing. */
export function addReport(errors: AudioErrors, msg: { code?: unknown; reports?: unknown }): AudioErrors {
  if (typeof msg.code !== 'string' || typeof msg.reports !== 'number' || !(msg.reports > 0)) return errors;
  return { ...errors, [msg.code]: (errors[msg.code] ?? 0) + msg.reports };
}

export function totalReports(errors: AudioErrors): number {
  return Object.values(errors).reduce((sum, n) => sum + n, 0);
}

/** For the header line, whose width does not grow with a fault that stays; the text says how many. */
export function countLabel(errors: AudioErrors): string {
  const total = totalReports(errors);
  return total > 999 ? '999+' : String(total);
}

/** One line a kind; with none it says so. A kind this page does not know goes by its name. */
export function describeReports(errors: AudioErrors): string {
  const lines = Object.entries(errors).map(([code, n]) => `${n} ${MEANING[code] ?? code}`);
  return lines.length ? lines.join('\n') : 'No fault reported by the audio thread';
}
