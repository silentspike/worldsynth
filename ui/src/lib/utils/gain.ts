/** Linear gain as the text of a level in dB: 1 → "0.0", 0.5 → "-6.0", 0 → "-inf". */
export function gainToDb(gain: number): string {
  if (!(gain > 0)) return '-inf';
  const db = 20 * Math.log10(gain);
  return (Math.abs(db) < 0.05 ? 0 : db).toFixed(1);
}

/** The master volume goes this far above unity (the engine's MASTER_VOLUME_MAX): 12 dB. */
export const MASTER_VOLUME_MAX = 4;
/** Where unity stands on the way of the volume slider. */
const UNITY_AT = 0.75;
const VOLUME_BEND = Math.log(1 / MASTER_VOLUME_MAX) / Math.log(UNITY_AT);

/**
 * The way of the volume slider: nothing at its beginning, unity at three
 * quarters, 12 dB above it at its end. A voice leaves 12 dB of room; here
 * it can be taken back.
 */
export const volumeTaper = {
  toValue: (position: number): number => MASTER_VOLUME_MAX * Math.pow(Math.min(1, Math.max(0, position)), VOLUME_BEND),
  toPosition: (gain: number): number => Math.pow(Math.min(MASTER_VOLUME_MAX, Math.max(0, gain)) / MASTER_VOLUME_MAX, 1 / VOLUME_BEND),
};
