/**
 * A control that is not one of the fields takes a value from the test
 * harness (set_knob) as they do: `set` brings it through the control's own
 * range and steps, and says false where the control takes none.
 */
export function takesValue(node: HTMLElement, set: (value: number) => boolean): { update: (next: typeof set) => void; destroy: () => void } {
  let take = set;
  const handler = (e: Event) => {
    const asked = (e as CustomEvent<number>).detail;
    if (typeof asked === 'number' && take(asked)) e.preventDefault(); // taken
  };
  node.addEventListener('testsetvalue', handler);
  return {
    update: (next) => { take = next; },
    destroy: () => node.removeEventListener('testsetvalue', handler),
  };
}
