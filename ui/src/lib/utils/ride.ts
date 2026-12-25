/** The last stretch before a moment is waited for awake: a timer alone comes up to 5 ms late, and never early. */
const AWAKE_MS = 6;

export interface Clock {
  now(): number;
  sleep(ms: number): Promise<void>;
}

export const PAGE_CLOCK: Clock = {
  now: () => performance.now(),
  sleep: (ms) => new Promise((done) => setTimeout(done, ms)),
};

/**
 * Give each value at its time, `[ms from now, value]`, by one clock. Returns when each of them really went, in ms from
 * the same moment: one that was held up goes at once, and those after it at their own times again. Ends at the first
 * value that is not taken; then fewer times come back than values were asked for.
 */
export async function ride(points: [number, number][], give: (value: number) => boolean, clock: Clock = PAGE_CLOCK): Promise<number[]> {
  const begun = clock.now();
  const went: number[] = [];
  for (const [ms, value] of points) {
    const ahead = begun + ms - AWAKE_MS - clock.now();
    if (ahead > 0) await clock.sleep(ahead);
    while (clock.now() < begun + ms);
    const at = clock.now() - begun;
    if (!give(value)) break;
    went.push(at);
  }
  return went;
}
