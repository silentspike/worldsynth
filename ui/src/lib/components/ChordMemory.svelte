<script lang="ts">
  /**
   * Chord Memory — Learn chords or use preset chord types.
   * Single-note input triggers full chord. WP-123
   */
  import { P } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import NumberField from './NumberField.svelte';

  const CHORD_TYPES = [
    { label: 'MAJ', intervals: [0, 4, 7] },
    { label: 'MIN', intervals: [0, 3, 7] },
    { label: '7TH', intervals: [0, 4, 7, 10] },
    { label: 'SUS', intervals: [0, 5, 7] },
    { label: 'ADD9', intervals: [0, 4, 7, 14] },
    { label: 'DIM', intervals: [0, 3, 6] },
    { label: 'AUG', intervals: [0, 4, 8] },
    { label: 'OCT', intervals: [0, 12] },
  ] as const;

  // The engine plays the chord: with `chord_on`, a key sounds itself and up
  // to five more notes, each `chord_interval_n` semitones from it.
  const INTERVAL_PARAMS = [P.chord_interval_1, P.chord_interval_2, P.chord_interval_3, P.chord_interval_4, P.chord_interval_5] as const;
  // What the chord memory of the layer shown holds, as the engine reports
  // it (WP-499: read once, it stayed the first layer's while the buttons
  // wrote the layer shown).
  let chordOn = $derived(paramStore.stored(P.chord_on, 0) >= 0.5);
  /** The chord the engine holds: the key and the intervals above it. */
  let storedIntervals = $derived([
    0,
    ...INTERVAL_PARAMS.map((id) => Math.round(paramStore.stored(id, 0))).filter((i) => i !== 0),
  ]);
  /** What ON plays when no chord was chosen yet. */
  const FIRST_CHORD = [0, 4, 7] as const;

  /** What the five interval parameters hold for a chord: its notes above the key, the rest 0. */
  function addedOf(intervals: readonly number[]): number[] {
    const added = intervals.filter((i) => i !== 0);
    return INTERVAL_PARAMS.map((_, n) => added[n] ?? 0);
  }

  function sendIntervals(intervals: readonly number[]): void {
    addedOf(intervals).forEach((semitones, n) => paramStore.send(INTERVAL_PARAMS[n], semitones));
  }

  function toggleChord(): void {
    const on = !chordOn;
    if (on) sendIntervals(activeIntervals);
    paramStore.send(P.chord_on, on ? 1 : 0);
  }

  let learning = $state(false);
  let learnedNotes = $state<number[]>([]);

  let activeIntervals = $derived<readonly number[]>(storedIntervals.length > 1 ? storedIntervals : FIRST_CHORD);
  /** The type the chord is, if it is one of them (a learned C E G is MAJ). */
  let activeChordType = $derived(
    learning && learnedNotes.length < 2
      ? -1
      : CHORD_TYPES.findIndex(
          (t) => t.intervals.length === activeIntervals.length && t.intervals.every((i) => activeIntervals.includes(i)),
        ),
  );

  // Note names for display
  const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

  /** The key of an octave a note falls on; a note below the key too. */
  const inOctave = (semitones: number) => ((semitones % 12) + 12) % 12;

  let chordDisplay = $derived(
    activeIntervals.map((i) => NOTE_NAMES[inOctave(i)]).join('+'),
  );

  const formatInterval = (i: number) => (i === 0 ? '–' : i > 0 ? `+${i}` : `${i}`);
  const parseInterval = (text: string) => (/^[–-]?$/.test(text) ? 0 : parseInt(text, 10));

  function selectChordType(idx: number): void {
    learning = false;
    learnedNotes = [];
    sendIntervals(CHORD_TYPES[idx].intervals);
  }

  function toggleLearn(): void {
    learning = !learning;
    if (learning) learnedNotes = [];
  }

  function addLearnedNote(note: number): void {
    if (!learning) return;
    const semitone = note % 12;
    if (!learnedNotes.includes(semitone)) {
      learnedNotes = [...learnedNotes, semitone].sort((a, b) => a - b);
      const root = learnedNotes[0];
      sendIntervals(learnedNotes.map((n) => n - root));
    }
  }

  // Mini-keyboard: 2 octaves (24 semitones)
  const MINI_KEYS = Array.from({ length: 24 }, (_, i) => ({
    note: i,
    isBlack: [1, 3, 6, 8, 10].includes(i % 12),
  }));
</script>

<div class="chord-memory" aria-label="Chord Memory">
  <div class="chord-bar">
    <button
      class="learn-btn"
      class:active={chordOn}
      aria-label={chordOn ? 'Chord memory off' : 'Chord memory on'}
      aria-pressed={chordOn}
      title="One key plays the chord"
      data-testid="btn-chord-on"
      data-param-id={P.chord_on} data-value={1} data-off={0} data-moves={INTERVAL_PARAMS.join(' ')}
      onclick={toggleChord}
    >ON</button>

    <button
      class="learn-btn"
      class:active={learning}
      aria-label={learning ? 'Stop Learning' : 'Learn Chord'}
      aria-pressed={learning}
      data-testid="btn-chord-learn"
      onclick={toggleLearn}
    >LEARN</button>

    <div class="chord-types" role="radiogroup" aria-label="Chord Type">
      {#each CHORD_TYPES as chord, i (chord.label)}
        <button
          class="chord-btn"
          class:active={activeChordType === i}
          role="radio"
          aria-checked={activeChordType === i}
          data-testid="radio-chord-type-{chord.label.toLowerCase()}"
          data-param-id={INTERVAL_PARAMS.join(' ')} data-value={addedOf(chord.intervals).join(' ')}
          onclick={() => selectChordType(i)}
        >{chord.label}</button>
      {/each}
    </div>

    <!-- Each added note as the engine holds it, from two octaves below the key to two above. -->
    <div class="chord-notes" role="group" aria-label="Added notes, in semitones from the key">
      {#each INTERVAL_PARAMS as id, n (id)}
        <NumberField
          paramId={id} label="Chord note {n + 2}" testid="field-chord-note-{n + 2}"
          min={-24} max={24} value={0} format={formatInterval} parse={parseInterval}
          title="Note {n + 2} of the chord, in semitones from the key played (– plays none): drag, wheel, arrow keys, or double-click to type"
        />
      {/each}
    </div>

    <span class="chord-display" aria-live="polite">
      {chordDisplay}
    </span>
  </div>

  <!-- Mini Keyboard -->
  <div class="mini-keyboard" role="img" aria-label="Chord visualization">
    {#each MINI_KEYS as key (key.note)}
      {@const isInChord = activeIntervals.includes(key.note % 12)}
      <button
        class="mini-key"
        class:black={key.isBlack}
        class:in-chord={isInChord}
        aria-label="{NOTE_NAMES[key.note % 12]}{isInChord ? ' (in chord)' : ''}"
        data-testid="key-chord-{NOTE_NAMES[key.note % 12].toLowerCase().replace('#', 's')}{key.note >= 12 ? '-2' : ''}"
        onclick={() => addLearnedNote(key.note)}
        tabindex={-1}
      ></button>
    {/each}
  </div>
</div>

<style>
/* ══ CHORDMEMORY ═══════════════════════════════════════════
 * WAS: Chord-Speicher mit Voicing und Strum
 * STIL: .chord-section, .chord-grid
 * FIXIERT: Grid-Layout
 * BODY: Gespeicherte Akkorde
 * ══════════════════════════════════════════════════════════ */
  .chord-memory {
    display: flex;
    flex-direction: column;
    height: 100px;
    background: linear-gradient(to bottom, var(--bg-surface) 0%, var(--bg-recessed) 4px, var(--bg-base) 4px);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .chord-bar {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 2px 8px;
    height: 24px;
    flex-shrink: 0;
  }

  .learn-btn {
    height: 18px;
    padding: 0 8px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
    transition: all 0.1s ease;
  }

  .learn-btn.active {
    background: color-mix(in srgb, var(--color-osc) 25%, var(--bg-recessed));
    color: var(--color-osc);
    border-color: var(--color-osc);
    animation: pulse-learn 1s ease infinite;
  }

  @keyframes pulse-learn {
    0%, 100% { opacity: 1; }
    50% { opacity: 0.6; }
  }

  .learn-btn:focus-visible { outline: 1px solid var(--color-osc); }

  .chord-types {
    display: flex;
    gap: 2px;
  }

  .chord-btn {
    height: 18px;
    padding: 0 6px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
    transition: all 0.1s ease;
  }

  .chord-btn.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 30%, transparent);
  }

  .chord-btn:focus-visible { outline: 1px solid var(--color-mod); }

  .chord-notes {
    display: flex;
    gap: 2px;
  }

  .chord-display {
    margin-left: auto;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--color-mod);
    letter-spacing: 0.06em;
  }

  .mini-keyboard {
    flex: 1;
    display: flex;
    gap: 1px;
    padding: 4px 8px;
    min-height: 0;
  }

  .mini-key {
    flex: 1;
    background: var(--bg-surface);
    border: 1px solid var(--border-subtle);
    border-radius: 0 0 3px 3px;
    cursor: pointer;
    padding: 0;
    transition: background 0.08s ease;
  }

  .mini-key.black {
    background: #1a1a1a;
    flex: 0.6;
    margin: 0 -2px;
    z-index: 1;
    height: 55%;
    align-self: flex-start;
    border-radius: 0 0 2px 2px;
  }

  .mini-key.in-chord {
    background: color-mix(in srgb, var(--color-mod) 40%, var(--bg-surface));
    border-color: var(--color-mod);
    box-shadow: 0 0 4px color-mix(in srgb, var(--color-mod) 30%, transparent);
  }

  .mini-key.black.in-chord {
    background: color-mix(in srgb, var(--color-mod) 50%, #1a1a1a);
  }
</style>
