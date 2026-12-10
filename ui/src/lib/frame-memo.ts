/**
 * What a scope drew last, to tell whether a new frame shows anything else.
 *
 * The engine sends 20 frames a second also in silence, each in a buffer of
 * its own. The scopes drew every one of them: 20 pictures a second of the
 * same flat line. On the development desktop, where the page is put together in
 * software, the WebKit process took three cores for that in silence, and
 * 3 % with the engine stopped (#539).
 *
 * No imports: the scopes and stores that use it load in any order.
 */
export class FrameMemo {
  private last: Float32Array | null = null;
  private drawn = false;

  /** Whether `values` differ from what was taken last (the first call: yes); takes them if so. */
  changed(values: ArrayLike<number> | null | undefined): boolean {
    if (!this.drawn) {
      this.drawn = true;
      this.last = values ? Float32Array.from(values) : null;
      return true;
    }
    if (!values) {
      const had = this.last !== null;
      this.last = null;
      return had;
    }
    const last = this.last;
    if (last && last.length === values.length) {
      let same = true;
      for (let i = 0; i < values.length; i++) {
        if (last[i] !== values[i]) {
          same = false;
          break;
        }
      }
      if (same) return false;
    }
    if (!last || last.length !== values.length) this.last = new Float32Array(values.length);
    this.last!.set(values as ArrayLike<number>);
    return true;
  }
}
