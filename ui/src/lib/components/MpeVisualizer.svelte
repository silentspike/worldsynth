<script lang="ts">
  /**
   * MPE Visualizer: overlay on the keyboard, per held key what it sends
   * (#541): its pressure as the fill, and with MPE its slide as a line at
   * its height. `mode` says which the height on the key plays.
   */

  const WHITE_KEY_W = 24;
  const BLACK_KEY_W = 14;
  const BLACK_KEY_H_PCT = 0.58;
  const BLACK_SEMITONES = new Set([1, 3, 6, 8, 10]);
  const FIRST_NOTE = 21;
  const TOTAL_KEYS = 88;

  interface MpeNoteData {
    pressure: number;  // 0–127
    slide: number;     // 0–127
    pitchBend: number; // -8192..8191
  }

  let { activeNotes = new Map<number, MpeNoteData>(), mode = 'pressure' }: {
    activeNotes?: Map<number, MpeNoteData>;
    mode?: 'pressure' | 'slide';
  } = $props();

  function isBlack(midi: number): boolean {
    return BLACK_SEMITONES.has(midi % 12);
  }

  function whitesBefore(noteIndex: number): number {
    let count = 0;
    for (let j = 0; j < noteIndex; j++) {
      if (!isBlack(FIRST_NOTE + j)) count++;
    }
    return count;
  }

  let whiteKeyCount = $derived.by(() => {
    let count = 0;
    for (let i = 0; i < TOTAL_KEYS; i++) {
      if (!isBlack(FIRST_NOTE + i)) count++;
    }
    return count;
  });

  // Compute overlay rectangles for active notes
  let overlayRects = $derived.by(() => {
    const rects: Array<{
      x: number;
      y: number;
      width: number;
      height: string;
      pressure: number;
      slide: number;
      note: number;
      isBlack: boolean;
    }> = [];

    for (const [note, data] of activeNotes) {
      const idx = note - FIRST_NOTE;
      if (idx < 0 || idx >= TOTAL_KEYS) continue;

      const black = isBlack(note);
      const whites = whitesBefore(idx);

      if (black) {
        rects.push({
          x: whites * WHITE_KEY_W - 7,
          y: 0,
          width: BLACK_KEY_W,
          height: `${BLACK_KEY_H_PCT * 100}%`,
          pressure: data.pressure,
          slide: data.slide,
          note,
          isBlack: true,
        });
      } else {
        // Find which white key index this is
        rects.push({
          x: whites * WHITE_KEY_W,
          y: 0,
          width: WHITE_KEY_W,
          height: '100%',
          pressure: data.pressure,
          slide: data.slide,
          note,
          isBlack: false,
        });
      }
    }

    return rects;
  });
</script>

<svg
  class="mpe-overlay"
  role="img"
  aria-label="MPE Expression Overlay"
  viewBox="0 0 {whiteKeyCount * WHITE_KEY_W} 100"
  preserveAspectRatio="none"
  style:width="{whiteKeyCount * WHITE_KEY_W}px"
>
  {#each overlayRects as rect (rect.note)}
    {@const opacity = Math.max(0.05, rect.pressure / 127)}
    {@const slideY = 100 - (rect.slide / 127) * (rect.isBlack ? BLACK_KEY_H_PCT * 100 : 100)}
    {@const rectH = rect.isBlack ? BLACK_KEY_H_PCT * 100 : 100}

    <!-- Pressure color fill -->
    <rect
      x={rect.x}
      y={rect.y}
      width={rect.width}
      height={rectH}
      fill="var(--color-osc)"
      fill-opacity={opacity * 0.6}
      rx={rect.isBlack ? 2 : 3}
    />

    <!-- Slide indicator line -->
    {#if mode === 'slide' && rect.slide > 0}
      <line
        x1={rect.x + 2}
        y1={slideY}
        x2={rect.x + rect.width - 2}
        y2={slideY}
        stroke="var(--color-master)"
        stroke-width="2"
        stroke-linecap="round"
        opacity={0.8}
      />
    {/if}
  {/each}
</svg>

<style>
/* ══ MPEVISUALIZER ═════════════════════════════════════════
 * WAS: MPE Polyphonic Expression Visualisierung
 * STIL: .mpe-viz
 * FIXIERT: Canvas
 * BODY: MPE-Daten
 * ══════════════════════════════════════════════════════════ */
  .mpe-overlay {
    position: absolute;
    top: 0;
    left: 0;
    height: 100%;
    pointer-events: none;
    z-index: 2;
    overflow: visible;
  }
</style>
