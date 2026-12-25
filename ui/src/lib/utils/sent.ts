/** What was sent last. */
export interface Sent {
  value?: number;
}

/**
 * Whether a field that is asked for `next` has to send it, where it shows `shown`. A drag reports every move of the
 * mouse, so what stands there already is not sent again. But what stands there is what the engine told last, and while a
 * morph glides it tells its values every 20 ms: one from before the last value arrived there comes after it. Led to 0.1
 * and on to 0 in that moment, the field showed 0 and sent nothing, and the engine kept 0.1. So it is sent unless it is
 * also what was sent last, by this field or by any other control of the parameter (`sentTo`).
 */
export function toSend(sent: Sent, next: number, shown: number): boolean {
  if (next === shown && (sent.value === undefined || sent.value === next)) return false;
  sent.value = next;
  return true;
}

const byNumber = new Map<number, Sent>();

/** What went last to the engine's parameter of this number, whichever control sent it: paramStore keeps it. */
export function sentTo(number: number): Sent {
  let sent = byNumber.get(number);
  if (sent === undefined) byNumber.set(number, (sent = {}));
  return sent;
}
