/** The engine hands on at most 64 KB a message between the tests and the window: one byte more, and the window loses its
 *  connection. A long answer goes out in pages, with room left for what stands around them. */
export const PAGE_BYTES = 48 * 1024;

/** The entries from `from` on that fit into one message, always at least one while there are any. */
export function pageOf<T>(entries: readonly T[], from: number, bytes = PAGE_BYTES): T[] {
  const page: T[] = [];
  let size = 0;
  for (const entry of entries.slice(from)) {
    size += new TextEncoder().encode(JSON.stringify(entry)).length + 1;
    if (page.length > 0 && size > bytes) break;
    page.push(entry);
  }
  return page;
}
