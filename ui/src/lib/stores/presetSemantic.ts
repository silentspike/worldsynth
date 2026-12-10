// The semantic search of the presets (#316): words of a sound ("warm pad",
// "aggressive bass", "slow evolving") against what each preset is called,
// filed and tagged as and what it sounds like (meta.character, #201: five
// axes 0 to 1). Words name categories and tags directly; words of timbre
// pull the axes. "Similar to" ranks by the distance of the characters.
// Plain functions on the list the engine sends: no network, no model.

/** The axes of a character, in the order the engine sends them. */
export const AXES = ['brightness', 'warmth', 'movement', 'richness', 'attack'] as const;
export type Axis = (typeof AXES)[number];

export interface SemanticEntry {
  name: string;
  category: string;
  tags: string[];
  engines: string[];
  description: string;
  /** Null: not analysed. */
  character: number[] | null;
}

/** What a word of timbre asks of each axis: +1 towards 1, -1 towards 0. */
export const LEXICON: Record<string, Partial<Record<Axis, number>>> = {
  bright: { brightness: 1 },
  brilliant: { brightness: 1 },
  shiny: { brightness: 0.8 },
  airy: { brightness: 0.5, richness: 0.3 },
  dark: { brightness: -1 },
  dull: { brightness: -0.8 },
  muffled: { brightness: -0.8 },
  warm: { warmth: 1, brightness: -0.3 },
  deep: { warmth: 0.8, brightness: -0.6 },
  low: { warmth: 0.6, brightness: -0.5 },
  sub: { warmth: 1, brightness: -0.8 },
  cold: { warmth: -1 },
  cool: { warmth: -0.6 },
  thin: { warmth: -0.8, richness: -0.4 },
  harsh: { brightness: 0.8, richness: 0.6, warmth: -0.4 },
  aggressive: { brightness: 0.7, richness: 0.6, attack: 0.5 },
  edgy: { brightness: 0.7, attack: 0.4 },
  soft: { attack: -0.6, brightness: -0.4 },
  gentle: { attack: -0.6, brightness: -0.3 },
  mellow: { brightness: -0.6, attack: -0.3 },
  smooth: { richness: -0.3, attack: -0.4 },
  punchy: { attack: 1 },
  snappy: { attack: 1 },
  plucky: { attack: 1, movement: -0.2 },
  percussive: { attack: 1 },
  slow: { attack: -1 },
  swell: { attack: -1 },
  swelling: { attack: -1 },
  evolving: { movement: 1 },
  moving: { movement: 1 },
  animated: { movement: 1 },
  sweeping: { movement: 1 },
  static: { movement: -1 },
  still: { movement: -1 },
  steady: { movement: -0.8 },
  rich: { richness: 1, warmth: 0.3 },
  lush: { richness: 0.8, warmth: 0.4, movement: 0.3 },
  thick: { richness: 0.8, warmth: 0.5 },
  fat: { richness: 0.7, warmth: 0.6 },
  full: { richness: 0.6, warmth: 0.4 },
  pure: { richness: -1 },
  clean: { richness: -0.7 },
  simple: { richness: -0.6 },
  noisy: { richness: 0.8, brightness: 0.3 },
  gritty: { richness: 0.7, brightness: 0.4 },
  dirty: { richness: 0.7, brightness: 0.3 },
};

export function words(query: string): string[] {
  return query.toLowerCase().split(/[^\p{L}\p{N}-]+/u).filter((w) => w.length > 1);
}

/** What the timbre words of a query ask of each axis (summed); null when they ask nothing. */
export function targetOf(query: string): Partial<Record<Axis, number>> | null {
  const target: Partial<Record<Axis, number>> = {};
  let any = false;
  for (const w of words(query)) {
    const pull = LEXICON[w];
    if (!pull) continue;
    any = true;
    for (const [axis, v] of Object.entries(pull) as [Axis, number][]) target[axis] = (target[axis] ?? 0) + v;
  }
  return any ? target : null;
}

/** How well a preset answers a query: categories, tags and engines named
 * (1, 0.8), words of its name or description (0.5, 0.2), and how far its
 * character leans where the timbre words pull (half the pull at most, per
 * axis). 0: not at all. */
export function scoreOf(entry: SemanticEntry, query: string, categoryLabels: Record<string, string> = {}): number {
  const ws = words(query);
  if (ws.length === 0) return 0;
  let score = 0;
  const name = entry.name.toLowerCase();
  const nameWords = name.split(/[^\p{L}\p{N}]+/u);
  const description = entry.description.toLowerCase();
  const categoryLabel = (categoryLabels[entry.category] ?? '').toLowerCase();
  for (const w of ws) {
    if (w === entry.category || (categoryLabel && categoryLabel.split(/\W+/).includes(w))) score += 1;
    else if (entry.tags.includes(w) || entry.engines.includes(w)) score += 0.8;
    else if (nameWords.includes(w)) score += 0.5;
    else if (description.includes(w)) score += 0.2;
  }
  const target = targetOf(query);
  if (target && entry.character) {
    for (const [axis, pull] of Object.entries(target) as [Axis, number][]) {
      const value = entry.character[AXES.indexOf(axis)];
      // From the middle of the axis, towards the pull: -0.5 to 0.5 per unit of pull.
      score += (value - 0.5) * pull;
    }
  }
  return score;
}

/** The presets a query finds, best first; those it does not answer are left out. */
export function rank<T extends SemanticEntry>(entries: T[], query: string, categoryLabels: Record<string, string> = {}): T[] {
  return entries
    .map((e) => ({ e, s: scoreOf(e, query, categoryLabels) }))
    .filter((x) => x.s > 0)
    .sort((a, b) => b.s - a.s)
    .map((x) => x.e);
}

/** Distance of two characters (Euclidean over the five axes). */
export function distance(a: number[], b: number[]): number {
  let d = 0;
  for (let i = 0; i < AXES.length; i++) d += (a[i] - b[i]) ** 2;
  return Math.sqrt(d);
}

/** The presets nearest to `anchor` in character, nearest first (the anchor itself first);
 * those not analysed are left out. */
export function similar<T extends SemanticEntry>(entries: T[], anchor: SemanticEntry): T[] {
  const c = anchor.character;
  if (!c) return [];
  return entries
    .filter((e) => e.character !== null)
    .map((e) => ({ e, d: distance(e.character as number[], c) }))
    .sort((a, b) => a.d - b.d)
    .map((x) => x.e);
}
