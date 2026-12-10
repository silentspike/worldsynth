// The order of the eight effects of the master as the engine's parameter
// fx_order names it: one number, 0 to 40319, the orders counted as a
// dictionary would list them (src/engine/engine.zig: FX_ORDERS,
// fx_order_of, fx_order_index). An effect is its place in the order that
// was fixed (engine.FxKind): 0 vocoder, 1 distortion, 2 formant, 3 phaser,
// 4 chorus, 5 delay, 6 reverb, 7 stereo width. The vocoder (WP-451) came
// last and has the smallest number: 0 to 5039 are the orders of the seven
// before it, with the vocoder first.

export const FX_COUNT = 8;
export const FX_ORDERS = 40320;

/** The order with the number `value`. What is no number of an order is the order that was fixed, as in the engine. */
export function fxOrderOf(value: number): number[] {
  const left = Array.from({ length: FX_COUNT }, (_, kind) => kind);
  if (!(value > -0.5 && value < FX_ORDERS - 0.5)) return left;
  let rest = Math.round(value);
  let ordersOfTheRest = FX_ORDERS;
  const order: number[] = [];
  for (let place = 0; place < FX_COUNT; place++) {
    ordersOfTheRest /= FX_COUNT - place;
    const pick = Math.floor(rest / ordersOfTheRest);
    rest %= ordersOfTheRest;
    order.push(left.splice(pick, 1)[0]);
  }
  return order;
}

/** The number of an order. */
export function fxOrderNumber(order: readonly number[]): number {
  let index = 0;
  let ordersOfTheRest = FX_ORDERS;
  for (let place = 0; place < FX_COUNT; place++) {
    ordersOfTheRest /= FX_COUNT - place;
    let smaller = 0;
    for (let later = place + 1; later < FX_COUNT; later++) {
      if (order[later] < order[place]) smaller++;
    }
    index += smaller * ordersOfTheRest;
  }
  return index;
}
