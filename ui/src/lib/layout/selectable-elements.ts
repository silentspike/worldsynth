/** Static registry of all selectable UI elements (WP-127) */
import type { SelectableElement } from './types';

export const SELECTABLE_ELEMENTS: Record<string, SelectableElement> = {
  // --- Rows ---
  'row-osc':     { selector: '.row-osc',     label: 'OSC Row',     level: 'row' },
  'row-shaping': { selector: '.row-shaping', label: 'Shaping Row', level: 'row' },
  'row-mod':     { selector: '.row-mod',     label: 'Mod Row',     level: 'row' },
  'row-fx':      { selector: '.row-fx',      label: 'FX Row',      level: 'row' },

  // --- Panels (Row 1) ---
  'panel-left-r1':  { selector: '.row-osc .panel-left',         label: 'OSC Left Panel',     level: 'panel' },
  'panel-right-r1': { selector: '.row-osc .panel-right',        label: 'OSC Right Panel',    level: 'panel' },
  'panel-left-r2':  { selector: '.row-shaping .panel-left',     label: 'Shaping Left Panel', level: 'panel' },
  'panel-right-r2': { selector: '.row-shaping .panel-right',    label: 'Shaping Right Panel', level: 'panel' },
  'panel-left-r3':  { selector: '.row-mod .panel-left',         label: 'Mod Left Panel',     level: 'panel' },
  'panel-right-r3': { selector: '.row-mod .panel-right',        label: 'Mod Right Panel',    level: 'panel' },

  // --- Components (Row 1: OSC) ---
  'osc-section':   { selector: '.osc-section',                  label: 'Oscillators',        level: 'component' },
  'osc-grid':      { selector: '.osc-grid',                     label: 'OSC Grid',           level: 'component' },
  'osc-card-0':    { selector: '.osc-card[aria-label="OSC 1"]', label: 'OSC 1',              level: 'component' },
  'osc-card-1':    { selector: '.osc-card[aria-label="OSC 2"]', label: 'OSC 2',              level: 'component' },
  'osc-card-2':    { selector: '.osc-card[aria-label="OSC 3"]', label: 'OSC 3',              level: 'component' },
  'sub-section':   { selector: '.sub-section',                  label: 'Sub Oscillator',     level: 'component' },
  'master-strip':  { selector: '.master-strip',                 label: 'Master Out',         level: 'component' },

  // --- Components (Row 1: Right) ---
  'oscilloscope':  { selector: '.oscilloscope',                 label: 'Oscilloscope',       level: 'component' },

  // --- Components (Row 2: Shaping) ---
  'filter-section':   { selector: '.filter-section',            label: 'Filter',             level: 'component' },
  'envelope-section': { selector: '.envelope-section',          label: 'Envelope',           level: 'component' },
  'lfo-section':      { selector: '.lfo-section',               label: 'LFO',                level: 'component' },
  'spectrum':         { selector: '.spectrum',                   label: 'Spectrum',           level: 'component' },

  // --- Components (Row 3: Mod) ---
  'mseg':            { selector: '.mseg-section',               label: 'MSEG',               level: 'component' },
  'mod-matrix':      { selector: '.mod-matrix',                 label: 'Mod Matrix',         level: 'component' },
  'genetic-breeder': { selector: '.genetic-breeder',            label: 'Genetic Breeder',    level: 'component' },
  'xy-pad':          { selector: '.xy-pad',                     label: 'XY Pad',             level: 'component' },
  'mod-recorder':    { selector: '.mod-recorder',               label: 'Mod Recorder',       level: 'component' },
  'signal-flow':     { selector: '.signal-flow',                label: 'Signal Flow',        level: 'component' },

  // --- Components (Row 4: FX) ---
  'fx-section':    { selector: '.fx-section',                   label: 'FX Section',         level: 'component' },
  'fx-chain-area': { selector: '.fx-chain-area',                label: 'FX Chain',           level: 'component' },
  'eq-area':       { selector: '.eq-area',                      label: 'EQ',                 level: 'component' },

  // --- Bottom View ---
  'keyboard':     { selector: '.keyboard-strip',                label: 'Keyboard',           level: 'component' },
  'sequencer':    { selector: '.sequencer-container',           label: 'Sequencer',          level: 'component' },
  'arpeggiator':  { selector: '.arp-container',                 label: 'Arpeggiator',        level: 'component' },
  'chord-memory': { selector: '.chord-memory',                  label: 'Chord Memory',       level: 'component' },

  // --- Header Elements ---
  'header-logo':      { selector: '.logo',             label: 'Logo',           level: 'header-element' },
  'header-presets':   { selector: '.preset-btn',       label: 'Presets Button', level: 'header-element' },
  'header-scopes':    { selector: '.header-scopes',    label: 'Header Scopes',  level: 'header-element' },
  'header-cpu':       { selector: '.cpu-monitor',      label: 'CPU Monitor',    level: 'header-element' },
  'header-scene':     { selector: '.scene-manager',    label: 'Scene Manager',  level: 'header-element' },
  'header-qg':        { selector: '.quality-governor', label: 'Quality Governor', level: 'header-element' },

  // --- Engine Visualizers (conditional) ---
  'fm-matrix':        { selector: '.fm-matrix-section',     label: 'FM Matrix',         level: 'component' },
  'wavetable-editor': { selector: '.wavetable-section',     label: 'Wavetable Editor',  level: 'component' },
  'grain-cloud':      { selector: '.grain-cloud-section',   label: 'Grain Cloud',       level: 'component' },
  'neural-navigator': { selector: '.neural-navigator',      label: 'Neural Navigator',  level: 'component' },
} as const;

/**
 * Dynamic selectable elements matched by attribute patterns.
 * Used for knobs, sliders, FX cards, section titles — things that repeat.
 */
const DYNAMIC_PATTERNS: Array<{
  match: (el: HTMLElement) => boolean;
  getId: (el: HTMLElement) => string;
  level: SelectableElement['level'];
}> = [
  // Knobs: .knob[aria-label="X"]
  {
    match: (el) => el.classList.contains('knob') && el.hasAttribute('aria-label'),
    getId: (el) => `knob:${el.getAttribute('aria-label')}`,
    level: 'control',
  },
  // Sliders: .slider[aria-label="X"]
  {
    match: (el) => el.classList.contains('slider') && el.hasAttribute('aria-label'),
    getId: (el) => `slider:${el.getAttribute('aria-label')}`,
    level: 'control',
  },
  // FX cards: .fx-card (identified by index within .fx-chain)
  {
    match: (el) => el.classList.contains('fx-card'),
    getId: (el) => {
      const parent = el.parentElement;
      if (!parent) return 'fx-card-0';
      const cards = Array.from(parent.querySelectorAll(':scope > .fx-card'));
      const idx = cards.indexOf(el);
      return `fx-card-${idx}`;
    },
    level: 'component',
  },
  // Section titles: h3, .section-title
  {
    match: (el) => el.tagName === 'H3' || el.classList.contains('section-title') || el.classList.contains('osc-header'),
    getId: (el) => {
      // Find parent component in registry
      let parent = el.parentElement;
      while (parent && !parent.classList.contains('app')) {
        for (const [id, info] of Object.entries(SELECTABLE_ELEMENTS)) {
          try { if (parent.matches(info.selector)) return `title:${id}`; } catch { /* skip */ }
        }
        parent = parent.parentElement;
      }
      return `title:unknown`;
    },
    level: 'label',
  },
];

/**
 * Identify the most specific selectable element at a DOM element.
 * First checks dynamic patterns, then walks up checking static registry.
 */
export function identifyElement(target: HTMLElement): string | null {
  let el: HTMLElement | null = target;

  while (el && !el.classList.contains('app')) {
    // Check dynamic patterns first (knobs, fx-cards, titles)
    for (const pattern of DYNAMIC_PATTERNS) {
      if (pattern.match(el)) {
        return pattern.getId(el);
      }
    }

    // Check static registry
    for (const [id, info] of Object.entries(SELECTABLE_ELEMENTS)) {
      try {
        if (el.matches(info.selector)) {
          return id;
        }
      } catch {
        // Invalid selector — skip
      }
    }
    el = el.parentElement;
  }

  return null;
}

/**
 * Find element from point using elementsFromPoint, matching against registry.
 * Temporarily hides the overlay to "see through" it.
 */
export function identifyElementFromPoint(
  clientX: number,
  clientY: number,
  overlayEl: HTMLElement,
): string | null {
  overlayEl.style.pointerEvents = 'none';
  const elements = document.elementsFromPoint(clientX, clientY);
  overlayEl.style.pointerEvents = 'all';

  for (const el of elements) {
    if (!(el instanceof HTMLElement)) continue;
    if (el === overlayEl || overlayEl.contains(el)) continue;

    // Check dynamic patterns first (most specific)
    for (const pattern of DYNAMIC_PATTERNS) {
      if (pattern.match(el)) {
        return pattern.getId(el);
      }
    }

    // Check static registry
    for (const [id, info] of Object.entries(SELECTABLE_ELEMENTS)) {
      try {
        if (el.matches(info.selector)) return id;
      } catch {
        // Invalid selector
      }
    }
  }
  return null;
}

/**
 * Resolve an element ID (static or dynamic) to a DOM element.
 */
export function resolveElement(id: string): HTMLElement | null {
  // Static registry
  const info = SELECTABLE_ELEMENTS[id];
  if (info) {
    return document.querySelector(info.selector) as HTMLElement | null;
  }

  // Dynamic: knob:Label → .knob[aria-label="Label"]
  if (id.startsWith('knob:')) {
    const label = id.slice(5);
    return document.querySelector(`.knob[aria-label="${CSS.escape(label)}"]`) as HTMLElement | null;
  }

  // Dynamic: slider:Label
  if (id.startsWith('slider:')) {
    const label = id.slice(7);
    return document.querySelector(`.slider[aria-label="${CSS.escape(label)}"]`) as HTMLElement | null;
  }

  // Dynamic: fx-card-N
  if (id.startsWith('fx-card-')) {
    const idx = parseInt(id.slice(8));
    const cards = document.querySelectorAll('.fx-chain > .fx-card');
    return (cards[idx] as HTMLElement) ?? null;
  }

  // Dynamic: title:parentId — find the title within the parent
  if (id.startsWith('title:')) {
    const parentId = id.slice(6);
    const parentEl = resolveElement(parentId);
    if (!parentEl) return null;
    return parentEl.querySelector('h3, .section-title, .osc-header') as HTMLElement | null;
  }

  return null;
}
