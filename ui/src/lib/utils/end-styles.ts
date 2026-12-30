/**
 * What `read` gives while no CSS transition runs in `doc`: every computed
 * style is then the one its control ends at.
 *
 * A picture is drawn from the computed styles. Those of a transition move on
 * only when the window draws a frame, and a window that draws few showed the
 * button before as the one that is on. Finishing the transitions is not
 * enough: the styles still wait for the next frame.
 */
export function atTheirEnd<T>(doc: Pick<Document, 'createElement' | 'head'>, read: () => T): T {
  const still = doc.createElement('style');
  still.textContent = '*, *::before, *::after { transition: none !important; }';
  doc.head.append(still);
  try {
    return read();
  } finally {
    still.remove();
  }
}
