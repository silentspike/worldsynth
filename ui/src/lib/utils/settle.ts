/**
 * Bring the CSS transitions under `target` to their end.
 *
 * A picture is drawn from the computed styles, and those of a control that was
 * just used are still on their way: a button that is on had the colours of off,
 * the longer the fewer frames the window draws. Animations stay as they are:
 * one that repeats has no end to go to.
 */
export function settle(target: Pick<Element, 'getAnimations'>): void {
  for (const animation of target.getAnimations({ subtree: true })) {
    if ('transitionProperty' in animation) animation.finish();
  }
}
