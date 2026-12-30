/** How far a hand may slip up or down during a click, in pixels, before the press is a drag. */
export const SLIP_PX = 2;

/** A press on a field that is dragged up and down, `y` where its travel counts from. */
export interface Press {
  y: number;
  pulling: boolean;
  /** Whether the drag has set a value of its own. */
  set?: boolean;
}

/**
 * Pixels `press` is pulled up (down: negative) with the pointer at `y`, or null while it is still a click. The slip is
 * no part of the travel, so the value sets out without a jump. From then on 0 is a place like any other.
 */
export function pulled(press: Press, y: number): number | null {
  const up = press.y - y;
  if (!press.pulling) {
    if (Math.abs(up) <= SLIP_PX) return null;
    press.pulling = true;
    press.y -= Math.sign(up) * SLIP_PX;
  }
  return press.y - y;
}

/**
 * Whether a drag that is back at its beginning has a value of its own to take back. Only once: what a host, a preset or
 * another window set before the drag did, or sets after it was taken back, is not the drag's to undo.
 */
export function takesBack(press: Press): boolean {
  const own = press.set === true;
  press.set = false;
  return own;
}
