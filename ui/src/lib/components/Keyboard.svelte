<script lang="ts">
  import { P } from '$lib/params/engine';
  import { bridge, type MeteringData } from '$lib/bridge';
  import { paramStore } from '$lib/stores/params.svelte';
  import MpeVisualizer from './MpeVisualizer.svelte';

  interface MpeNoteData {
    pressure: number;
    slide: number;
    pitchBend: number;
  }

  const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
  const BLACK_SEMITONES = new Set([1, 3, 6, 8, 10]);
  const TOTAL_KEYS = 88;
  const FIRST_NOTE = 21; // A0
  const WHITE_KEY_W = 24;

  let octave = $state(4);
  let pressedNotes = $state<Set<number>>(new Set());
  let hwActiveNotes = $state<Set<number>>(new Set());
  let holdMode = $state(false);
  let pitchBend = $state(0); // -1 to 1
  let modWheel = $state(0); // 0 to 1
  let draggingWheel = $state<'pitch' | 'mod' | null>(null);
  let pitchWheelEl: HTMLDivElement | undefined = $state();
  let modWheelEl: HTMLDivElement | undefined = $state();
  let scrollContainer: HTMLDivElement | undefined = $state();

  // What each held key expresses, as sent to the engine (#541): the height
  // of the pointer on the key. Without MPE it is the note's own pressure
  // (poly aftertouch, 0xA0, read per voice by the engine); with MPE each key
  // has a member channel of its own (2 to 16, channel 1 is the master) and
  // the height is its slide (CC 74). The overlay used to show the strike's
  // velocity as pressure and a slide that reached nothing.
  let mpeNotes = $state<Map<number, MpeNoteData>>(new Map());
  let mpeOn = $derived(paramStore.stored(P.mpe_on, 0) >= 0.5);
  /** The member channel (0-based, 1 to 15) each key holds while MPE is on. */
  const memberOf = new Map<number, number>();
  const MPE_SLIDE_CC = 74;
  /** A key's title: its note, and what the height of the pointer on it does. */
  function keyTitle(note: number): string {
    return `${noteName(note)}: hold it and move up or down on the key for ${mpeOn ? 'its slide (CC 74 on its own MPE channel)' : 'its pressure (poly aftertouch)'}, 0 at the bottom to 127 at the top`;
  }
  function freeMember(): number | null {
    const taken = new Set(memberOf.values());
    for (let ch = 1; ch <= 15; ch++) if (!taken.has(ch)) return ch;
    return null;
  }

  // PC keyboard -> semitone offset from C
  const KEY_MAP: Record<string, number> = {
    a: 0, w: 1, s: 2, e: 3, d: 4,
    f: 5, t: 6, g: 7, y: 8, h: 9,
    u: 10, j: 11, k: 12,
  };

  function noteForKey(key: string): number | null {
    const offset = KEY_MAP[key.toLowerCase()];
    if (offset === undefined) return null;
    return (octave + 1) * 12 + offset;
  }

  function noteName(midi: number): string {
    const name = NOTE_NAMES[midi % 12];
    const oct = Math.floor(midi / 12) - 1;
    return `${name}${oct}`;
  }

  function isBlack(midi: number): boolean {
    return BLACK_SEMITONES.has(midi % 12);
  }

  function pressNote(note: number, velocity = 100): void {
    if (pressedNotes.has(note)) return;
    pressedNotes = new Set(pressedNotes).add(note);
    const member = mpeOn ? freeMember() : null;
    if (member !== null) {
      memberOf.set(note, member);
      bridge.sendMidi([0x90 | member, note, Math.max(1, Math.min(127, Math.round(velocity)))]);
    } else {
      bridge.sendNoteOn(note, velocity);
    }
    // Nothing expressed yet: pressure and slide start at rest.
    const next = new Map(mpeNotes);
    next.set(note, { pressure: 0, slide: 0, pitchBend: 0 });
    mpeNotes = next;
  }

  function releaseNote(note: number): void {
    if (!pressedNotes.has(note)) return;
    const next = new Set(pressedNotes);
    next.delete(note);
    pressedNotes = next;
    const member = memberOf.get(note);
    if (member !== undefined) {
      memberOf.delete(note);
      bridge.sendMidi([0x80 | member, note, 0]);
    } else {
      bridge.sendNoteOff(note);
    }
    const nextMpe = new Map(mpeNotes);
    nextMpe.delete(note);
    mpeNotes = nextMpe;
  }

  function handleKeyDown(note: number): void {
    if (holdMode) {
      if (pressedNotes.has(note)) {
        releaseNote(note);
      } else {
        pressNote(note);
      }
    } else {
      pressNote(note);
    }
  }

  function handleKeyUp(note: number): void {
    if (!holdMode) {
      releaseNote(note);
    }
  }

  function toggleHold(): void {
    const wasOn = holdMode;
    holdMode = !holdMode;
    if (wasOn) {
      for (const n of Array.from(pressedNotes)) {
        releaseNote(n);
      }
    }
  }

  function updateMpeSlide(note: number, e: PointerEvent): void {
    if (!pressedNotes.has(note)) return;
    const target = e.currentTarget as HTMLElement;
    const rect = target.getBoundingClientRect();
    const height = Math.round(Math.max(0, Math.min(127, (1 - (e.clientY - rect.top) / rect.height) * 127)));
    const existing = mpeNotes.get(note);
    if (!existing) return;
    const member = memberOf.get(note);
    if (member !== undefined) {
      if (existing.slide === height) return;
      bridge.sendMidi([0xb0 | member, MPE_SLIDE_CC, height]);
      const next = new Map(mpeNotes);
      next.set(note, { ...existing, slide: height });
      mpeNotes = next;
    } else {
      if (existing.pressure === height) return;
      bridge.sendMidi([0xa0, note, height]);
      const next = new Map(mpeNotes);
      next.set(note, { ...existing, pressure: height });
      mpeNotes = next;
    }
  }

  // The note each computer key started, by the physical key: released is
  // what was struck, whatever the octave is now. Computed at the release it
  // was the note of the new octave, and the struck one hung (#539).
  const keyNotes = new Map<string, number>();

  function physicalKey(e: KeyboardEvent): string {
    return e.code || e.key.toLowerCase();
  }

  /** A key typed into a field or with a modifier is not a note (#539). */
  function isTyping(e: KeyboardEvent): boolean {
    if (e.ctrlKey || e.metaKey || e.altKey) return true;
    const target = e.target as HTMLElement | null;
    if (!target) return false;
    if (target.isContentEditable) return true;
    const tag = target.tagName;
    if (tag === 'TEXTAREA' || tag === 'SELECT') return true;
    if (tag === 'INPUT') {
      const type = (target as HTMLInputElement).type;
      return type !== 'checkbox' && type !== 'radio' && type !== 'button' && type !== 'range';
    }
    return false;
  }

  function onKeyDown(e: KeyboardEvent): void {
    if (e.repeat || isTyping(e)) return;
    if (e.key === 'z' || e.key === 'Z') {
      octave = Math.max(0, octave - 1);
      return;
    }
    if (e.key === 'x' || e.key === 'X') {
      octave = Math.min(8, octave + 1);
      return;
    }
    const note = noteForKey(e.key);
    if (note !== null && note >= FIRST_NOTE && note <= FIRST_NOTE + TOTAL_KEYS - 1) {
      keyNotes.set(physicalKey(e), note);
      handleKeyDown(note);
    }
  }

  function onKeyUp(e: KeyboardEvent): void {
    const note = keyNotes.get(physicalKey(e));
    if (note === undefined) return;
    keyNotes.delete(physicalKey(e));
    handleKeyUp(note);
  }

  /** The window loses the keys while one is down: no key-up comes. */
  function onWindowBlur(): void {
    for (const note of keyNotes.values()) handleKeyUp(note);
    keyNotes.clear();
  }

  // Scroll to C4 on mount
  $effect(() => {
    if (scrollContainer) {
      const c4Index = 60 - FIRST_NOTE;
      let whiteCount = 0;
      for (let i = 0; i < c4Index; i++) {
        if (!isBlack(FIRST_NOTE + i)) whiteCount++;
      }
      scrollContainer.scrollLeft = whiteCount * WHITE_KEY_W - scrollContainer.clientWidth / 2;
    }
  });

  // Subscribe to active notes from engine (hardware MIDI keyboard)
  $effect(() => {
    const unsub = bridge.onMeteringData((data: MeteringData) => {
      const bitmask = data.activeNotes;
      const next = new Set<number>();
      for (let byte = 0; byte < 16; byte++) {
        if (bitmask[byte] === 0) continue;
        for (let bit = 0; bit < 8; bit++) {
          if (bitmask[byte] & (1 << bit)) {
            next.add(byte * 8 + bit);
          }
        }
      }
      // Only update state if changed (avoid unnecessary re-renders at 20Hz)
      if (next.size !== hwActiveNotes.size || ![...next].every(n => hwActiveNotes.has(n))) {
        hwActiveNotes = next;
      }
    });
    return unsub;
  });

  let whiteKeyCount = $derived.by(() => {
    let count = 0;
    for (let i = 0; i < TOTAL_KEYS; i++) {
      if (!isBlack(FIRST_NOTE + i)) count++;
    }
    return count;
  });

  // ── Wheel interaction ──

  // How far the pitch wheel bends at its ends (engine parameter 216, semitones).
  const BEND_RANGE_PARAM = P.pitch_bend_range;
  const BEND_RANGES = [1, 2, 3, 5, 7, 12, 24] as const;
  // The range of the layer shown (it is each layer's since WP-499), as the
  // engine reports it: read once, it stayed the first layer's.
  let bendRange = $derived(nearestBendRange(paramStore.stored(BEND_RANGE_PARAM, 2)));
  function nearestBendRange(value: number): number {
    return BEND_RANGES.reduce((best, r) => (Math.abs(r - value) < Math.abs(best - value) ? r : best), 2);
  }
  function onBendRangeChange(e: Event): void {
    paramStore.send(BEND_RANGE_PARAM, Number((e.target as HTMLSelectElement).value));
  }

  function updateWheel(which: 'pitch' | 'mod', e: PointerEvent): void {
    const el = which === 'pitch' ? pitchWheelEl : modWheelEl;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const t = Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height));
    if (which === 'pitch') {
      pitchBend = Math.max(-1, Math.min(1, 1 - t * 2));
      bridge.sendPitchBend(pitchBend);
    } else {
      modWheel = Math.max(0, Math.min(1, 1 - t));
      bridge.sendModWheel(modWheel);
    }
  }

  function onWheelDown(which: 'pitch' | 'mod', e: PointerEvent): void {
    draggingWheel = which;
    (e.currentTarget as Element).setPointerCapture(e.pointerId);
    updateWheel(which, e);
    e.preventDefault();
  }

  function pitchThumbPct(): number {
    return ((1 - pitchBend) / 2) * 80 + 10;
  }

  function modThumbPct(): number {
    return (1 - modWheel) * 80 + 10;
  }
</script>

<svelte:window onkeydown={onKeyDown} onkeyup={onKeyUp} onblur={onWindowBlur} />

<div class="keyboard-strip" id="keyboard">
  <!-- Left: Pitch + Mod Wheels -->
  <div class="wheel-area">
    <div class="wheel-wrapper">
      <select
        class="bend-range"
        data-testid="select-kbd-bend-range"
        data-param-id={BEND_RANGE_PARAM}
        aria-label="Pitch wheel range in semitones"
        title="Pitch wheel: how far it bends at its ends, in semitones"
        onchange={onBendRangeChange}
      >
        {#each BEND_RANGES as semitones}
          <option data-value={semitones} value={semitones} selected={bendRange === semitones}>PB±{semitones}</option>
        {/each}
      </select>
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <div
        class="wheel"
        bind:this={pitchWheelEl}
        data-testid="slider-kbd-pitch"
        title="Pitch wheel: drag up or down to bend the pitch; it springs back to the middle when let go"
        onpointerdown={(e) => onWheelDown('pitch', e)}
        onpointermove={(e) => { if (draggingWheel === 'pitch') updateWheel('pitch', e); }}
        onpointerup={() => { pitchBend = 0; bridge.sendPitchBend(0); draggingWheel = null; }}
      >
        <div class="wheel-track"></div>
        <div class="wheel-center-mark"></div>
        <div class="wheel-thumb" style:top="{pitchThumbPct()}%"></div>
      </div>
    </div>
    <div class="wheel-wrapper">
      <span class="wheel-label">MOD</span>
      <!-- svelte-ignore a11y_no_static_element_interactions -->
      <div
        class="wheel"
        bind:this={modWheelEl}
        data-testid="slider-kbd-mod"
        title="Mod wheel: drag up or down to set the modulation wheel (CC 1), 0 at the bottom to 127 at the top"
        onpointerdown={(e) => onWheelDown('mod', e)}
        onpointermove={(e) => { if (draggingWheel === 'mod') updateWheel('mod', e); }}
        onpointerup={() => { draggingWheel = null; }}
      >
        <div class="wheel-track"></div>
        <div class="wheel-thumb" style:top="{modThumbPct()}%"></div>
      </div>
    </div>
  </div>

  <!-- Center: Piano Keys -->
  <div class="keyboard-center" bind:this={scrollContainer}>
    <div
      class="keyboard"
      role="group"
      aria-label="Piano Keyboard (Octave {octave})"
      style:width="{whiteKeyCount * WHITE_KEY_W}px"
    >
      {#each { length: TOTAL_KEYS } as _, i}
        {@const note = FIRST_NOTE + i}
        {@const black = isBlack(note)}
        {@const pressed = pressedNotes.has(note) || hwActiveNotes.has(note)}
        {#if !black}
          <button
            class="key white"
            class:pressed
            data-testid="key-{noteName(note).toLowerCase().replace('#', 's')}"
            onpointerdown={() => handleKeyDown(note)}
            onpointermove={(e) => updateMpeSlide(note, e)}
            onpointerup={() => handleKeyUp(note)}
            onpointerleave={() => handleKeyUp(note)}
            aria-label={noteName(note)}
            title={keyTitle(note)}
          ></button>
        {/if}
      {/each}
      {#each { length: TOTAL_KEYS } as _, i}
        {@const note = FIRST_NOTE + i}
        {@const black = isBlack(note)}
        {@const pressed = pressedNotes.has(note) || hwActiveNotes.has(note)}
        {#if black}
          {@const whitesBefore = (() => {
            let count = 0;
            for (let j = 0; j < i; j++) {
              if (!isBlack(FIRST_NOTE + j)) count++;
            }
            return count;
          })()}
          <button
            class="key black"
            class:pressed
            style:left="{whitesBefore * WHITE_KEY_W - 7}px"
            data-testid="key-{noteName(note).toLowerCase().replace('#', 's')}"
            onpointerdown={() => handleKeyDown(note)}
            onpointermove={(e) => updateMpeSlide(note, e)}
            onpointerup={() => handleKeyUp(note)}
            onpointerleave={() => handleKeyUp(note)}
            aria-label={noteName(note)}
            title={keyTitle(note)}
          ></button>
        {/if}
      {/each}
      <MpeVisualizer activeNotes={mpeNotes} mode={mpeOn ? 'slide' : 'pressure'} />
    </div>
  </div>

  <!-- Right: Octave Controls -->
  <div class="octave-area">
    <span class="oct-label">OCT</span>
    <span class="oct-value">{octave}</span>
    <div class="oct-buttons">
      <button
        class="oct-btn"
        aria-label="Octave Up"
        data-testid="btn-kbd-octave-up"
        title="The keys one octave higher (up to octave 8)"
        onclick={() => octave = Math.min(8, octave + 1)}
      >+</button>
      <button
        class="oct-btn"
        aria-label="Octave Down"
        data-testid="btn-kbd-octave-down"
        title="The keys one octave lower (down to octave 0)"
        onclick={() => octave = Math.max(0, octave - 1)}
      >-</button>
    </div>
    <button
      type="button"
      class="hold-btn"
      class:on={holdMode}
      aria-label="Hold Mode"
      aria-pressed={holdMode}
      title={holdMode ? 'Hold ON — click keys to toggle' : 'Hold OFF — keys release on up'}
      data-testid="btn-kbd-hold"
      onclick={toggleHold}
    >HOLD</button>
    <!-- What the height on a held key plays: shown, not guessed (#541). -->
    <span
      class="expr-label"
      data-testid="label-kbd-expression"
      data-test-text
      title={mpeOn ? 'Height on a held key: its slide (CC 74 on its own MPE channel)' : 'Height on a held key: its own pressure (poly aftertouch)'}
    >Y: {mpeOn ? 'SLIDE' : 'PRESS'}</span>
  </div>
</div>

<style>
/* ══ KEYBOARD ══════════════════════════════════════════════
 * WAS: 88-Tasten Piano-Keyboard mit Pitch/Mod Wheels
 * STIL: .keyboard-strip, .key, .white, .black
 * FIXIERT: Tasten-Größen (24px weiß, 14px schwarz), Höhe 100px
 * BODY: Gedrückte Tasten, Oktave
 * ══════════════════════════════════════════════════════════ */
  .keyboard-strip {
    display: flex;
    height: 100px;
    background: linear-gradient(to bottom, var(--bg-surface) 0%, var(--bg-recessed) 4px, var(--bg-base) 4px);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  /* ── Wheel Area (left) ── */

  .wheel-area {
    width: 160px;
    display: flex;
    align-items: center;
    justify-content: center;
    gap: 12px;
    padding: 6px 12px;
    flex-shrink: 0;
  }

  .wheel-wrapper {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 3px;
  }

  .wheel-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    color: var(--text-dim);
    text-transform: uppercase;
  }

  .bend-range {
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-dim);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 0 3px;
    height: 14px;
    cursor: pointer;
    text-align: center;
  }

  .wheel {
    width: 32px;
    height: 68px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    position: relative;
    cursor: ns-resize;
    touch-action: none;
    box-shadow: inset 0 1px 4px rgba(0, 0, 0, 0.5);
    overflow: hidden;
  }

  .wheel-track {
    position: absolute;
    left: 50%;
    top: 8px;
    bottom: 8px;
    width: 2px;
    transform: translateX(-50%);
    background: rgba(255, 255, 255, 0.03);
    border-radius: 1px;
  }

  .wheel-center-mark {
    position: absolute;
    left: 6px;
    right: 6px;
    top: 50%;
    height: 1px;
    background: rgba(255, 255, 255, 0.08);
    transform: translateY(-50%);
  }

  .wheel-thumb {
    position: absolute;
    left: 3px;
    right: 3px;
    height: 8px;
    background: linear-gradient(to bottom, var(--bg-elevated), #2a2a30);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
    transform: translateY(-50%);
    pointer-events: none;
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  /* ── Keyboard Center ── */

  .keyboard-center {
    flex: 1;
    display: flex;
    justify-content: center;
    overflow-x: auto;
    overflow-y: hidden;
    scrollbar-width: none;
  }

  .keyboard-center::-webkit-scrollbar {
    display: none;
  }

  .keyboard {
    position: relative;
    height: 100%;
    display: flex;
    flex-shrink: 0;
  }

  .key {
    border: none;
    cursor: pointer;
    padding: 0;
    transition: background 0.04s ease;
  }

  .key.white {
    width: 24px;
    height: 100%;
    background: linear-gradient(to bottom, #e8e8ea 0%, #c8c8cc 90%, #b0b0b5 100%);
    border-right: 1px solid rgba(0, 0, 0, 0.12);
    border-radius: 0 0 3px 3px;
    z-index: 0;
    box-shadow: inset 0 -1px 0 rgba(0, 0, 0, 0.08);
  }

  .key.white:active,
  .key.white.pressed {
    background: linear-gradient(to bottom,
      color-mix(in srgb, var(--color-osc) 80%, white) 0%,
      var(--color-osc) 100%);
    box-shadow:
      inset 0 -1px 0 rgba(0, 0, 0, 0.1),
      0 0 12px color-mix(in srgb, var(--color-osc) 50%, transparent);
  }

  .key.black {
    position: absolute;
    top: 0;
    width: 14px;
    height: 58%;
    background: linear-gradient(to bottom, #2a2a2e 0%, #0e0e10 80%, #060608 100%);
    border-radius: 0 0 2px 2px;
    box-shadow:
      0 2px 4px rgba(0, 0, 0, 0.7),
      inset 0 -1px 0 rgba(255, 255, 255, 0.04);
    z-index: 1;
  }

  .key.black:active,
  .key.black.pressed {
    background: linear-gradient(to bottom,
      color-mix(in srgb, var(--color-osc) 60%, #1a1a1e) 0%,
      color-mix(in srgb, var(--color-osc) 30%, #0a0a0d) 100%);
    box-shadow:
      0 1px 2px rgba(0, 0, 0, 0.5),
      0 0 8px color-mix(in srgb, var(--color-osc) 30%, transparent);
  }

  .key:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: -1px;
  }

  /* ── Octave Area (right) ── */

  .octave-area {
    width: 160px;
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 4px;
    flex-shrink: 0;
    padding: 6px 12px;
  }

  .oct-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    color: var(--text-dim);
    text-transform: uppercase;
  }

  .oct-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 1.5rem;
    font-weight: 700;
    color: var(--color-osc);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 30%, transparent);
    line-height: 1;
  }

  .oct-buttons {
    display: flex;
    gap: 4px;
  }

  .oct-btn {
    width: 28px;
    height: 22px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.75rem;
    font-weight: 700;
    cursor: pointer;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: all 0.15s ease;
  }

  .oct-btn:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .oct-btn:active {
    background: color-mix(in srgb, var(--color-osc) 10%, var(--bg-recessed));
  }

  .oct-btn:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .expr-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    letter-spacing: 0.06em;
    color: var(--text-secondary);
    text-align: center;
  }

  .hold-btn {
    width: 60px;
    height: 22px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .hold-btn:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .hold-btn.on {
    background: color-mix(in srgb, var(--color-osc) 25%, var(--bg-recessed));
    border-color: var(--color-osc);
    color: var(--color-osc);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-osc) 35%, transparent);
  }

  .hold-btn:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: 1px;
  }
</style>
