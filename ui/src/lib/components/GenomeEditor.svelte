<script lang="ts">
  import { GENOME_PARTIALS } from '$lib/params/engine';
  import {
    GENE_PARAMS, GENOME_CONTROLS, GENOME_KEYS, drawnBars, drawnFrames, mutateGenome,
  } from '$lib/params/genome';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import ScrubField from './ScrubField.svelte';

  // The genome of the genetic oscillator: its 32 partial genes as
  // bars that point up or down (a signed sine series), the five control
  // genes below them, and over the bars what the engine plays of them in a
  // key frame (genome.ts drawnFrames, the formula of engine/genome.zig). The
  // genes are the layer's parameters: a preset or another client changes
  // them, and this follows (follow.svelte.ts).
  const readGenes = (): number[] => GENE_PARAMS.map((m) => paramStore.stored(m.id, m.defaultValue));
  let genes = $state<number[]>(readGenes());
  follow(readGenes, (v) => (genes = v));

  let frame = $state(0);
  /** The bar a drag set last and its value; null before the first. */
  let dragging = false;
  let last: { bar: number; value: number } | null = null;
  let bars: HTMLDivElement | undefined = $state();

  const played = $derived(drawnFrames(genes));
  const shown = $derived(played[frame]);

  function setGene(index: number, value: number): void {
    const meta = GENE_PARAMS[index];
    const held = Math.min(meta.max, Math.max(meta.min, value));
    genes[index] = held;
    paramStore.send(meta.id, held);
  }

  function partialAt(e: PointerEvent): void {
    if (!dragging || !bars) return;
    const rect = bars.getBoundingClientRect();
    // The middle line is 0: up to +1, down to -1. A quick drag passes bars between two events: those are set as well.
    const n = Math.max(0, Math.min(GENOME_PARTIALS - 1, Math.floor(((e.clientX - rect.left) / rect.width) * GENOME_PARTIALS)));
    const v = 1 - (2 * (e.clientY - rect.top)) / rect.height;
    const now = { bar: n, value: Math.round(Math.max(-1, Math.min(1, v)) * 100) / 100 };
    for (const { bar, value } of drawnBars(last, now)) setGene(bar, value);
    last = now;
  }

  function onBarsDown(e: PointerEvent): void {
    dragging = true;
    last = null;
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    partialAt(e);
  }

  function nudge(n: number, by: number): void {
    setGene(n, Math.round((genes[n] + by) * 100) / 100);
  }

  /** Test harness (set_knob): the value of one bar, as fine as a drag sets it. */
  function settable(node: HTMLElement, n: number) {
    const handler = (e: Event) => {
      const asked = (e as CustomEvent<number>).detail;
      if (typeof asked !== 'number' || !Number.isFinite(asked)) return;
      setGene(n, Math.round(asked * 100) / 100);
      e.preventDefault(); // taken
    };
    node.addEventListener('testsetvalue', handler);
    return { destroy: () => node.removeEventListener('testsetvalue', handler) };
  }

  /** The genome a layer starts with (param.zig init_defaults). */
  function reset(): void {
    GENE_PARAMS.forEach((m, i) => setGene(i, m.defaultValue));
  }

  /** A near relative of this genome: the timbre moved a little (rate 0.2). */
  function mutate(): void {
    mutateGenome(genes, 0.2).forEach((v, i) => setGene(i, v));
  }

  /** Bar height in % of half the field, a played value scaled the same. */
  const pct = (v: number) => Math.min(100, Math.abs(v) * 100);
</script>

<section class="genome-editor" aria-label="Genome of the genetic oscillator" data-testid="genome-editor">
  <div class="gn-header">
    <h3 class="section-title" data-section="osc">GENOME</h3>
    <div class="frame-control">
      <span class="gn-label" title="What the engine plays of the genes in this key frame: the balance of the partials, every frame sounds at the same level (the wavetable position scans the four)">PLAYS</span>
      {#each Array.from({ length: GENOME_KEYS }) as _, k}
        <button
          class="gn-btn"
          class:active={frame === k}
          aria-pressed={frame === k}
          aria-label="Show what key frame {k + 1} plays"
          title="Key frame {k + 1}: motion moves the spectrum from frame 1 to frame 4"
          data-testid="btn-genome-frame-{k + 1}"
          onclick={() => (frame = k)}
        >{k + 1}</button>
      {/each}
      <button
        class="gn-btn"
        aria-label="Mutate the genome a little"
        title="Every gene moved a little: a near relative of this sound"
        data-testid="btn-genome-mutate"
        onclick={mutate}
      >MUTATE</button>
      <button
        class="gn-btn"
        aria-label="Reset the genome"
        title="The genome a layer starts with: partials at 1/n, a hump near the sixth"
        data-testid="btn-genome-reset"
        onclick={reset}
      >RESET</button>
    </div>
  </div>

  <div
    class="gn-bars"
    bind:this={bars}
    role="group"
    aria-label="Partial genes: drag up or down, the arrow keys on a bar"
    title="The 32 partial genes, -1 to 1 (below the middle an inverted partial): drag across the bars to draw them; the arrow keys move the bar in focus"
    data-testid="genome-partials"
    data-param-id={GENE_PARAMS.slice(0, GENOME_PARTIALS).map((m) => m.id).join(' ')} data-shown={genes.slice(0, GENOME_PARTIALS).join(' ')}
    onpointerdown={onBarsDown}
    onpointermove={partialAt}
    onpointerup={() => (dragging = false)}
    onpointercancel={() => (dragging = false)}
  >
    <div class="gn-zero"></div>
    {#each genes.slice(0, GENOME_PARTIALS) as g, n}
      <div class="gn-col">
        <div
          class="gn-gene"
          class:down={g < 0}
          role="slider"
          tabindex="0"
          aria-label="Partial {n + 1}"
          aria-valuenow={g}
          aria-valuemin="-1"
          aria-valuemax="1"
          aria-valuetext={g.toFixed(2)}
          data-step="0.01"
          data-param-id={GENE_PARAMS[n].id}
          use:settable={n}
          title="Partial {n + 1}: gene {g.toFixed(2)}, plays {shown[n].toFixed(2)}"
          data-testid="handle-genome-partial-{n}"
          style:height="{pct(g) / 2}%"
          onkeydown={(e) => {
            if (e.key === 'ArrowUp') { nudge(n, 0.05); e.preventDefault(); }
            if (e.key === 'ArrowDown') { nudge(n, -0.05); e.preventDefault(); }
          }}
        ></div>
        <div class="gn-play" class:down={shown[n] < 0} style:height="{pct(shown[n]) / 2}%" aria-hidden="true"></div>
      </div>
    {/each}
  </div>
  <div class="gn-axis" aria-hidden="true">
    {#each Array.from({ length: GENOME_PARTIALS }) as _, n}
      <span>{n === 0 || (n + 1) % 8 === 0 ? n + 1 : ''}</span>
    {/each}
  </div>

  <div class="gn-controls">
    {#each GENOME_CONTROLS as c, i}
      <ScrubField
        value={genes[GENOME_PARTIALS + i]}
        min={c.min}
        max={c.max}
        step={0.01}
        label={c.label.toUpperCase()}
        defaultValue={c.def}
        title={c.title}
        paramId={GENE_PARAMS[GENOME_PARTIALS + i].id}
        testid="field-genome-{c.key.replace('_', '-')}"
        onchange={(v) => setGene(GENOME_PARTIALS + i, v)}
      />
    {/each}
  </div>
</section>

<style>
/* ══ GENOMEEDITOR ══════════════════════════════════════════════
 * WAS: Genom des genetischen Oszillators: 32 Teiltongene
 *      (vorzeichenbehaftet), was der Schlüsselrahmen davon spielt,
 *      fünf Steuergene
 * STIL: wie der Wavetable-Editor (Farbe OSC)
 * ════════════════════════════════════════════════════════════ */
  .genome-editor {
    display: flex;
    flex-direction: column;
    height: 100%;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.375rem;
    gap: 0.25rem;
    box-shadow: var(--panel-shadow);
    overflow: hidden;
  }

  .gn-header {
    display: flex;
    align-items: center;
    gap: 0.75rem;
  }

  .section-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-osc);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  .frame-control {
    display: flex;
    align-items: center;
    gap: 0.375rem;
    margin-left: auto;
  }

  .gn-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-dim);
  }

  .gn-btn {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    min-width: 20px;
    height: 18px;
    padding: 0 5px;
    color: var(--text-secondary);
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    cursor: pointer;
  }

  .gn-btn.active {
    color: var(--color-osc);
    border-color: var(--color-osc);
  }

  .gn-bars {
    position: relative;
    flex: 1;
    min-height: 80px;
    display: flex;
    gap: 1px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0 2px;
    cursor: ns-resize;
    touch-action: none;
  }

  .gn-zero {
    position: absolute;
    left: 0;
    right: 0;
    top: 50%;
    border-top: 1px solid color-mix(in srgb, var(--color-osc) 25%, transparent);
    pointer-events: none;
  }

  .gn-col {
    position: relative;
    flex: 1;
    height: 100%;
  }

  /* A gene grows from the middle line: up when positive, down when negative. */
  .gn-gene,
  .gn-play {
    position: absolute;
    left: 0;
    right: 0;
    bottom: 50%;
  }

  .gn-gene.down,
  .gn-play.down {
    bottom: auto;
    top: 50%;
  }

  .gn-gene {
    background: color-mix(in srgb, var(--color-osc) 35%, transparent);
    min-height: 1px;
  }

  .gn-gene:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  /* What plays: a narrow bar inside the gene's, in the full colour. */
  .gn-play {
    left: 30%;
    right: 30%;
    background: var(--color-osc);
    pointer-events: none;
  }

  .gn-axis {
    display: flex;
    gap: 1px;
    padding: 0 2px;
  }

  .gn-axis span {
    flex: 1;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    text-align: center;
    min-height: 0.75rem;
  }

  .gn-controls {
    display: flex;
    gap: 0.375rem;
    flex-wrap: wrap;
  }
</style>
