// The presets (#540, #184, #202): the engine keeps them as files in two
// banks, the user's and the factory's, lists them with what each is
// (category, tags, author, description, the engines it plays), saves,
// loads, deletes and upgrades them; this store holds what it said last and
// filters the list for the browser.

import { bridge } from '../bridge';
import { isOlder } from '../utils/presetAge';
import { loadNote, outsideNote, shownName } from '../utils/presetNotes';

export type Bank = 'user' | 'factory';

export interface PresetEntry {
  name: string;
  bank: Bank;
  /** What the engine loads it by: the user's name, the factory's path. */
  ref: string;
  /** Seconds since 1970. */
  modified: number;
  /** The format it is written in, 1 for a state from before there was one; today's is `presetStore.format`. */
  version: number;
  category: string;
  tags: string[];
  author: string;
  description: string;
  engines: string[];
  /** What it sounds like (#201): brightness, warmth, movement, richness,
   * attack, each 0 to 1; null: not analysed. */
  character: number[] | null;
}

export interface Category {
  id: string;
  label: string;
}

export interface Facet {
  id: string;
  label: string;
  tags: string[];
}

export interface PresetMeta {
  category: string;
  tags: string[];
  author: string;
  description: string;
}

let current = $state<{ name: string; bank: Bank; ref: string }>({ name: 'Init', bank: 'user', ref: '' });
let list = $state<PresetEntry[]>([]);
let categories = $state<Category[]>([]);
let facets = $state<Facet[]>([]);
let more = $state(false);
let folder = $state('');
let format = $state(1);
let factoryFolders = $state<string[]>([]);
let dirty = $state(false);
let lastError = $state('');
let lastNote = $state('');
let currentNote = $state('');
let busy = $state(false);
/** How long an answer of the engine is waited for. */
const ANSWER_MS = 4000;
let answerTimer: ReturnType<typeof setTimeout> | null = null;

/** A character that could not be measured is said, not hidden. */
function noteFailed(msg: Record<string, unknown>, what: string): void {
  const failed = text(msg.character_error);
  if (!failed) return;
  lastNote = msg.character === 'kept_after_error'
    ? `${what}: its sound could not be measured (${failed}), the character it had is kept`
    : `${what}: its sound could not be measured (${failed}), so it is left out of "similar"`;
}

function waitForAnswer(): void {
  lastError = '';
  lastNote = '';
  busy = true;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = setTimeout(() => {
    busy = false;
    lastError = 'preset: the engine did not answer';
  }, ANSWER_MS);
}

function answered(): void {
  busy = false;
  if (answerTimer) clearTimeout(answerTimer);
  answerTimer = null;
}

function strings(v: unknown): string[] {
  return Array.isArray(v) ? v.filter((s): s is string => typeof s === 'string') : [];
}

function text(v: unknown): string {
  return typeof v === 'string' ? v : '';
}

function entryOf(p: Record<string, unknown>): PresetEntry {
  const bank: Bank = p.bank === 'factory' ? 'factory' : 'user';
  const name = text(p.name);
  return {
    name,
    bank,
    ref: text(p.ref) || name,
    modified: Number(p.modified) || 0,
    version: Number(p.version) || 1,
    category: text(p.category),
    tags: strings(p.tags),
    author: text(p.author),
    description: text(p.description),
    engines: strings(p.engines),
    character: Array.isArray(p.character) && p.character.length === 5 && p.character.every((v) => typeof v === 'number')
      ? (p.character as number[])
      : null,
  };
}

export interface Filter {
  query: string;
  bank: Bank | 'all';
  category: string;
  tags: string[];
}

/** The presets of the list a filter lets through: the bank, the category,
 * every tag chosen (of the tags or the engines), and every word of the
 * query in the name, category, tags, engines, author or description. */
export function filterPresets(entries: PresetEntry[], f: Filter): PresetEntry[] {
  const words = f.query.trim().toLowerCase().split(/\s+/).filter((w) => w.length > 0);
  return entries.filter((p) => {
    if (f.bank !== 'all' && p.bank !== f.bank) return false;
    if (f.category && p.category !== f.category) return false;
    for (const t of f.tags) {
      if (!p.tags.includes(t) && !p.engines.includes(t)) return false;
    }
    if (words.length === 0) return true;
    const hay = [p.name, p.category, p.author, p.description, ...p.tags, ...p.engines].join(' ').toLowerCase();
    return words.every((w) => hay.includes(w));
  });
}

export const presetStore = {
  /** The preset the sound came from (Init after INIT). */
  get current() { return current; },
  get list() { return list; },
  get categories() { return categories; },
  get facets() { return facets; },
  /** The engine has more presets than it named. */
  get more() { return more; },
  /** Where the engine keeps the user's presets. */
  get folder() { return folder; },
  get factoryFolders() { return factoryFolders; },
  /** The sound was changed since it was loaded or saved. */
  get isDirty() { return dirty; },
  get lastError() { return lastError; },
  /** What of the sound that plays is not as its preset has it (a sound file missing, values clamped). */
  get currentNote() { return currentNote; },
  /** What the last command did beside its purpose (files upgraded, a path kept). */
  get lastNote() { return lastNote; },
  /** A command was sent and is not answered yet. */
  get busy() { return busy; },
  /** The format the engine writes a preset in. */
  get format() { return format; },
  /** How many of the user's presets are of an older format. */
  get olderCount() { return list.filter((p) => isOlder(p, format)).length; },

  requestList(): void {
    bridge.sendCommand({ cmd: 'preset_list' });
  },

  load(entry: PresetEntry): void {
    // Loading is one step of the history: the engine records it (#535).
    waitForAnswer();
    bridge.sendCommand({ cmd: 'preset_load', id_str: entry.ref, bank: entry.bank });
  },

  save(name: string, meta: PresetMeta): void {
    waitForAnswer();
    bridge.sendCommand({
      cmd: 'preset_save',
      id_str: name,
      category: meta.category,
      tags: meta.tags,
      author: meta.author,
      description: meta.description,
    });
  },

  remove(name: string): void {
    waitForAnswer();
    bridge.sendCommand({ cmd: 'preset_delete', id_str: name });
  },

  upgrade(): void {
    waitForAnswer();
    bridge.sendCommand({ cmd: 'preset_upgrade' });
  },

  /** The init patch (the INIT button): the engine resets every layer. */
  init(): void {
    bridge.loadPreset(0);
    current = { name: 'Init', bank: 'user', ref: '' };
    currentNote = '';
    dirty = false;
  },

  markDirty(): void {
    dirty = true;
  },

  receiveList(msg: Record<string, unknown>): void {
    const presets = Array.isArray(msg.presets) ? msg.presets : [];
    list = presets
      .filter((p): p is Record<string, unknown> => typeof (p as { name?: unknown })?.name === 'string')
      .map(entryOf);
    // A window that opens is told which preset sounds before it has the list.
    if (current.ref) current = { ...current, name: shownName(list, current.bank, current.ref) };
    more = msg.more === true;
    folder = text(msg.dir);
    format = Number(msg.format) || 1;
    factoryFolders = strings(msg.factory_dirs);
    const taxonomy = (msg.taxonomy ?? {}) as Record<string, unknown>;
    if (Array.isArray(taxonomy.categories)) {
      categories = (taxonomy.categories as Record<string, unknown>[]).map((c) => ({ id: text(c.id), label: text(c.label) }));
    }
    if (Array.isArray(taxonomy.facets)) {
      facets = (taxonomy.facets as Record<string, unknown>[]).map((f) => ({ id: text(f.id), label: text(f.label), tags: strings(f.tags) }));
    }
  },

  /** Every UI is told which preset sounds (`preset_current`). */
  receiveCurrent(msg: Record<string, unknown>): void {
    const bank: Bank = msg.bank === 'factory' ? 'factory' : 'user';
    const ref = text(msg.name);
    current = { name: shownName(list, bank, ref), bank, ref };
    dirty = false;
    currentNote = loadNote(msg.issues, msg.missing_samples);
    // The sound may be one nobody here asked for (the plugin's host, another
    // window): what was said of the one before is over.
    lastNote = '';
  },

  receiveDone(msg: Record<string, unknown>): void {
    answered();
    const action = text(msg.action);
    const name = text(msg.name);
    if (action === 'preset_saved') {
      current = { name, bank: 'user', ref: name };
      dirty = false;
      lastNote = outsideNote(msg.outside_samples) || lastNote;
      noteFailed(msg, 'saved');
    } else if (action === 'preset_deleted' && current.bank === 'user' && name === current.ref) {
      // The sound stays; it has no preset any more.
      dirty = true;
    } else if (action === 'preset_upgraded') {
      const kept = Number(msg.kept) || 0;
      lastNote = `${Number(msg.converted) || 0} older presets upgraded, the originals kept in .v1-backup`
        + (kept > 0 ? `; ${kept} left as they are: they hold a value this version does not know` : '')
        + (msg.measuring === true ? '; their sound is being measured for "similar"' : '');
    }
  },

  /** A preset measured after its save, or the folder after an upgrade
   *  (`preset_measured`); the list with the characters follows. */
  receiveMeasured(msg: Record<string, unknown>): void {
    const name = text(msg.name);
    if (name) {
      noteFailed(msg, `"${name}"`);
    } else {
      const failed = Number(msg.failed) || 0;
      lastNote = `${Number(msg.measured) || 0} presets measured for "similar"` + (failed ? `; ${failed} could not be measured and are left out of it` : '');
    }
  },

  receiveError(message: string): void {
    answered();
    lastError = message;
  },
} as const;
