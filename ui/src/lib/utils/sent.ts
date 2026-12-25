/** What a field sent last. */
export interface Sent {
  value?: number;
}

/**
 * Whether a field that is asked for `next` has to send it, where it shows `shown`. A drag reports every move of the
 * mouse, so what stands there already is not sent again. But what stands there is what the engine told last, and while a
 * morph glides it tells its values every 20 ms: one from before the field's own value arrived there comes after it. Led
 * to 0.1 and on to 0 in that moment, the field showed 0 and sent nothing, and the engine kept 0.1. So it is sent
 * unless it is also what the field sent last.
 */
export function toSend(sent: Sent, next: number, shown: number): boolean {
  if (next === shown && (sent.value === undefined || sent.value === next)) return false;
  sent.value = next;
  return true;
}
