<script lang="ts">
  import { firstCycle, parseWav } from '$lib/audio/wav';
  import { P, WT_USER_BASE, WT_USER_HARMONICS, WT_USER_KEYS } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import { barAt, stroke, swinging, type BarAt } from '$lib/utils/bars';
  import { view } from '$lib/stores/view.svelte';

  // The user's own wavetable. Its key frames are engine parameters: each a
  // sine series of WT_USER_HARMONICS partials, from WT_USER_BASE on. The
  // engine fills the frames between the key frames with their transport
  // (or fades between them: the Fade / Travel choice of the oscillator).
  const SAMPLES = 2048;
  const DPR = 2;

  // What a new engine holds: a sine, and a saw of eight partials.
  function fallback(key: number, n: number): number {
    if (key === 0) return n === 0 ? 1 : 0;
    if (key === 1) return n < 8 ? 1 / (n + 1) : 0;
    return 0;
  }
  function paramOf(key: number, n: number): number {
    return WT_USER_BASE + key * WT_USER_HARMONICS + n;
  }

  // Key frames, their count and the table in use follow the engine
  // (follow.svelte.ts): a preset or another client changes them too.
  const readKeys = (): number[][] =>
    Array.from({ length: WT_USER_KEYS }, (_, key) =>
      Array.from({ length: WT_USER_HARMONICS }, (_, n) => paramStore.stored(paramOf(key, n), fallback(key, n))),
    );
  const readKeyCount = () => Math.min(WT_USER_KEYS, Math.max(1, Math.round(paramStore.stored(P.wt_user_keys, 2))));
  const readUseUser = () => paramStore.stored(P.wt_table, 0) >= 0.5;
  let keys = $state<number[][]>(readKeys());
  let keyCount = $state(readKeyCount());
  let useUser = $state(readUseUser());
  follow(readKeys, (v) => (keys = v));
  follow(readKeyCount, (v) => (keyCount = v));
  follow(readUseUser, (v) => (useUser = v));
  $effect(() => {
    if (view.wavetableKey >= keyCount) view.wavetableKey = keyCount - 1;
  });
  // A wave while it is being drawn; null when the key frame itself is shown.
  let sketch = $state<Float32Array | null>(null);
  let lastDrawn = -1;
  // The bar drawn last while the pointer is down; null when it is up.
  let lastBar: BarAt | null = null;
  let canvas: HTMLCanvasElement | undefined = $state();
  let dragOver = $state(false);

  /** One cycle of a sine series, brought to a peak of one for the eye. */
  function waveOf(series: readonly number[]): Float32Array {
    const data = new Float32Array(SAMPLES);
    for (let n = 0; n < series.length; n++) {
      const amount = series[n];
      if (amount === 0) continue;
      for (let i = 0; i < SAMPLES; i++) data[i] += amount * Math.sin((2 * Math.PI * (n + 1) * i) / SAMPLES);
    }
    let peak = 0;
    for (let i = 0; i < SAMPLES; i++) peak = Math.max(peak, Math.abs(data[i]));
    if (peak > 0) for (let i = 0; i < SAMPLES; i++) data[i] /= peak;
    return data;
  }

  let waveformData = $derived(sketch ?? waveOf(keys[view.wavetableKey]));
  let harmonics = $derived(keys[view.wavetableKey].map((v) => Math.abs(v)));

  function setPartial(key: number, n: number, value: number): void {
    keys[key][n] = value;
    paramStore.send(paramOf(key, n), value);
  }

  function useKey(key: number): void {
    view.wavetableKey = key;
    // A key frame beyond the ones in use comes into use, with those before it.
    if (key >= keyCount) {
      keyCount = key + 1;
      paramStore.send(P.wt_user_keys, keyCount);
    }
  }

  function dropKey(): void {
    if (keyCount <= 1) return;
    keyCount -= 1;
    if (view.wavetableKey >= keyCount) view.wavetableKey = keyCount - 1;
    paramStore.send(P.wt_user_keys, keyCount);
  }

  function toggleUser(): void {
    useUser = !useUser;
    paramStore.send(P.wt_table, useUser ? 1 : 0);
  }

  /**
   * A wave becomes the key frame: the size of each of its first partials,
   * with the sign of its sine part. The oscillator plays a sine series, so
   * what is shown afterwards is that series, not the drawing: it sounds the
   * same and keeps what 32 partials can hold.
   */
  function takeWave(wave: Float32Array): void {
    const sizes: number[] = [];
    for (let n = 1; n <= WT_USER_HARMONICS; n++) {
      let sine = 0;
      let cosine = 0;
      for (let i = 0; i < SAMPLES; i++) {
        const angle = (2 * Math.PI * n * i) / SAMPLES;
        sine += wave[i] * Math.sin(angle);
        cosine += wave[i] * Math.cos(angle);
      }
      sizes.push((Math.hypot(sine, cosine) * 2) / SAMPLES * (sine < 0 ? -1 : 1));
    }
    const largest = Math.max(1, ...sizes.map((v) => Math.abs(v)));
    sizes.forEach((v, n) => setPartial(view.wavetableKey, n, Math.abs(v / largest) < 1e-4 ? 0 : v / largest));
  }

  function onCanvasPointerDown(e: PointerEvent): void {
    if (e.button !== 0) return;
    sketch = new Float32Array(waveformData);
    lastDrawn = -1;
    (e.target as HTMLCanvasElement).setPointerCapture(e.pointerId);
    drawAt(e);
  }

  function onCanvasPointerMove(e: PointerEvent): void {
    if (sketch) drawAt(e);
  }

  function drawAt(e: PointerEvent): void {
    if (!canvas || !sketch) return;
    const rect = canvas.getBoundingClientRect();
    const idx = Math.max(0, Math.min(SAMPLES - 1, Math.floor(((e.clientX - rect.left) / rect.width) * SAMPLES)));
    const value = Math.max(-1, Math.min(1, 1 - (2 * (e.clientY - rect.top)) / rect.height));
    const next = new Float32Array(sketch);
    // A straight line from where the pen was: a fast stroke leaves no gaps.
    const from = lastDrawn < 0 ? idx : lastDrawn;
    const start = next[from];
    const steps = Math.abs(idx - from);
    for (let s = 0; s <= steps; s++) {
      const at = from + Math.sign(idx - from) * s;
      next[at] = steps === 0 ? value : start + ((value - start) * s) / steps;
    }
    next[idx] = value;
    lastDrawn = idx;
    sketch = next;
  }

  function onCanvasPointerUp(): void {
    if (!sketch) return;
    const wave = sketch;
    sketch = null;
    takeWave(wave);
  }

  /** Which partials swing the other way round: as they did when the stroke began, or one through the foot would turn them. */
  let turned: boolean[] = [];
  const readTurned = () => keys[view.wavetableKey].map((partial) => partial < 0);

  /** A bar is the size of its partial; which way round the partial swings stays as it is. */
  function setSize(n: number, size: number): void {
    setPartial(view.wavetableKey, n, swinging(size, turned[n]));
  }

  /** The room of the bars alone, without the numbers below them. */
  function roomOf(grid: HTMLElement): { left: number; top: number; width: number; height: number } | null {
    const [first, last] = [grid.firstElementChild, grid.lastElementChild].map((column) => column?.firstElementChild?.getBoundingClientRect());
    return first && last ? { left: first.left, top: first.top, width: last.right - first.left, height: first.height } : null;
  }

  /** The bars are drawn like a curve: each takes the height of the pointer that passes over it. */
  function drawBars(e: PointerEvent): void {
    const grid = e.currentTarget as HTMLElement;
    const field = roomOf(grid);
    if (!field) return;
    const to = barAt(e, field, WT_USER_HARMONICS);
    for (const { index, size } of stroke(lastBar, to)) setSize(index, size);
    lastBar = to;
  }

  function onBarsPointerDown(e: PointerEvent): void {
    const field = roomOf(e.currentTarget as HTMLElement);
    // A press on the number below a bar is none on the bar: it would turn its partial off. A stroke may run out there.
    if (e.button !== 0 || !field || e.clientY >= field.top + field.height) return;
    lastBar = null;
    turned = readTurned();
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    drawBars(e);
  }

  function onBarsPointerMove(e: PointerEvent): void {
    if (lastBar) drawBars(e);
  }

  // A bar by the keys: up and down by a twentieth, Home to what a new sound has.
  function onBarKey(n: number, e: KeyboardEvent): void {
    const now = harmonics[n];
    turned = readTurned();
    if (e.key === 'Home') setPartial(view.wavetableKey, n, fallback(view.wavetableKey, n));
    else if (e.key === 'ArrowUp' || e.key === 'ArrowRight') setSize(n, Math.min(1, now + 0.05));
    else if (e.key === 'ArrowDown' || e.key === 'ArrowLeft') setSize(n, Math.max(0, now - 0.05));
    else return;
    e.preventDefault();
  }

  function onDrop(e: DragEvent): void {
    e.preventDefault();
    dragOver = false;
    const file = e.dataTransfer?.files[0];
    if (!file?.name.toLowerCase().endsWith('.wav')) return; // SAW.WAV too (#539)
    const reader = new FileReader();
    reader.onload = () => {
      const wav = parseWav(reader.result as ArrayBuffer);
      if (!wav) return;
      // The first cycle of the file (as long as the file says, or 2048, or
      // the whole file) becomes the key frame (audio/wav.ts, #539).
      takeWave(firstCycle(wav, SAMPLES));
    };
    reader.readAsArrayBuffer(file);
  }

  // Canvas rendering
  $effect(() => {
    if (!canvas) return;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    const w = canvas.width;
    const h = canvas.height;
    const cy = h / 2;

    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#131316';
    ctx.fillRect(0, 0, w, h);

    // Grid
    ctx.strokeStyle = 'rgba(0, 229, 255, 0.06)';
    ctx.lineWidth = 1;
    for (let i = 1; i < 8; i++) {
      const x = (i / 8) * w;
      ctx.beginPath(); ctx.moveTo(x, 0); ctx.lineTo(x, h); ctx.stroke();
    }
    // Center line
    ctx.strokeStyle = 'rgba(0, 229, 255, 0.15)';
    ctx.beginPath(); ctx.moveTo(0, cy); ctx.lineTo(w, cy); ctx.stroke();

    // Waveform
    const stride = SAMPLES / w;
    ctx.strokeStyle = '#00e5ff';
    ctx.lineWidth = 1.5 * DPR;
    ctx.beginPath();
    for (let px = 0; px < w; px++) {
      const idx = Math.floor(px * stride);
      const sample = waveformData[idx] ?? 0;
      const y = cy - sample * (cy - 4 * DPR);
      if (px === 0) ctx.moveTo(px, y);
      else ctx.lineTo(px, y);
    }
    ctx.stroke();

    // Drop zone indicator
    if (dragOver) {
      ctx.strokeStyle = 'rgba(0, 229, 255, 0.5)';
      ctx.lineWidth = 3 * DPR;
      ctx.setLineDash([8 * DPR, 4 * DPR]);
      ctx.strokeRect(4, 4, w - 8, h - 8);
      ctx.setLineDash([]);
      ctx.fillStyle = 'rgba(0, 229, 255, 0.08)';
      ctx.fillRect(0, 0, w, h);
    }
    // The drop hint is text over the canvas: drawn into it, it shrank with
    // it to a few pixels. The frame's name is gone from the curve: the key
    // buttons above show which frame it is.
  });
</script>

<section class="wt-editor" aria-label="Wavetable Editor">
  <div class="wt-header">
    <h3 class="section-title" data-section="osc">WAVETABLE</h3>
    <div class="frame-control">
      <button
        class="wt-btn"
        class:active={useUser}
        aria-pressed={useUser}
        aria-label="Play the user wavetable"
        title="The wavetable oscillators play these key frames instead of the factory table"
        data-testid="btn-wavetable-user"
        data-param-id={P.wt_table} data-value={1} data-off={0}
        onclick={toggleUser}
      >USER</button>
      {#each keys as _, key}
        <button
          class="wt-btn"
          class:active={view.wavetableKey === key}
          class:unused={key >= keyCount}
          aria-pressed={view.wavetableKey === key}
          aria-label="Key frame {key + 1}{key >= keyCount ? ' (not in use)' : ''}"
          data-testid="btn-wavetable-key-{key + 1}"
          data-param-id={key >= keyCount ? P.wt_user_keys : undefined} data-value={key + 1}
          onclick={() => useKey(key)}
        >{key + 1}</button>
      {/each}
      <button
        class="wt-btn"
        aria-label="One key frame less"
        title="One key frame less"
        data-testid="btn-wavetable-key-less"
        data-param-id={P.wt_user_keys} data-value={Math.max(1, keyCount - 1)}
        disabled={keyCount <= 1}
        onclick={dropKey}
      >−</button>
    </div>
  </div>

  <div class="wt-body">
    <div
      class="canvas-wrap"
      data-testid="drop-wavetable"
      role="application"
      aria-label="Wavetable waveform editor — drag WAV files to import"
      ondrop={onDrop}
      ondragover={(e) => { e.preventDefault(); dragOver = true; }}
      ondragleave={() => dragOver = false}
    >
      <canvas
        bind:this={canvas}
        width={548 * DPR}
        height={180 * DPR}
        aria-label="Wavetable Waveform Editor Canvas"
        data-testid="canvas-wavetable"
        data-param-id={keys[view.wavetableKey].map((_, n) => paramOf(view.wavetableKey, n)).join(' ')} data-shown={keys[view.wavetableKey].join(' ')}
        onpointerdown={onCanvasPointerDown}
        onpointermove={onCanvasPointerMove}
        onpointerup={onCanvasPointerUp}
      ></canvas>
      {#if dragOver}
        <span class="drop-note">DROP WAV</span>
      {/if}
    </div>

    <div class="harmonics-container">
      <span class="harm-label">HARMONICS</span>
      <div
        class="harmonics-grid"
        role="group"
        aria-label="Sizes of the harmonics of key frame {view.wavetableKey + 1}"
        data-testid="area-wavetable-harmonics"
        onpointerdown={onBarsPointerDown}
        onpointermove={onBarsPointerMove}
        onpointerup={() => (lastBar = null)}
        onpointercancel={() => (lastBar = null)}
      >
        {#each harmonics as h, i}
          <div class="harmonic-col">
            <div
              class="harmonic-track"
              role="slider"
              tabindex="0"
              aria-label="Harmonic {i + 1}"
              aria-valuenow={Math.round(h * 100)}
              aria-valuemin="0"
              aria-valuemax="100"
              title="Harmonic {i + 1}: draw across the bars, or the arrow keys; Home for its default"
              data-testid="handle-wavetable-harmonic-{i}"
              data-param-id={paramOf(view.wavetableKey, i)} data-shown={h}
              onkeydown={(e) => onBarKey(i, e)}
            >
              <div class="harmonic-bar" style:height="{h * 100}%"></div>
            </div>
            <!-- Thirty-two numbers do not fit under the bars: the first and every fourth. -->
            <span class="harm-num">{i === 0 || (i + 1) % 4 === 0 ? i + 1 : ''}</span>
          </div>
        {/each}
      </div>
    </div>
  </div>
</section>

<style>
/* ══ WAVETABLEEDITOR ═══════════════════════════════════════
 * WAS: Wavetable Editor mit Frame-Auswahl
 * STIL: .wavetable-editor, canvas
 * FIXIERT: Panel-right Bereich
 * BODY: Frame-Position, Waveform
 * ══════════════════════════════════════════════════════════ */
  .wt-editor {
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

  .wt-header {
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

  .wt-btn {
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

  .wt-btn.active {
    color: var(--color-osc);
    border-color: var(--color-osc);
  }

  .wt-btn.unused {
    opacity: 0.45;
  }

  .wt-btn:disabled {
    opacity: 0.3;
    cursor: default;
  }

  .wt-body {
    flex: 1;
    display: flex;
    gap: 0.375rem;
    min-height: 0;
  }

  .canvas-wrap {
    position: relative;
    flex: 1;
    min-width: 0;
    border-radius: 4px;
    overflow: hidden;
    border: 1px solid var(--border-subtle);
    cursor: crosshair;
  }

  .canvas-wrap canvas {
    display: block;
    width: 100%;
    height: 100%;
  }

  .drop-note {
    position: absolute;
    inset: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.75rem;
    font-weight: 700;
    letter-spacing: 0.06em;
    color: var(--color-osc);
    pointer-events: none;
  }

  .harmonics-container {
    width: 236px;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    flex-shrink: 0;
  }

  .harm-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-dim);
    text-align: center;
  }

  .harmonics-grid {
    flex: 1;
    display: flex;
    min-height: 0;
    cursor: ns-resize;
    touch-action: none;
    background: var(--bg-recessed);
    border-radius: 4px;
    padding: 4px 2px;
    border: 1px solid var(--border-subtle);
  }

  .harmonic-col {
    flex: 1 1 0;
    min-width: 0;
    display: flex;
    flex-direction: column;
    align-items: center;
  }

  /* The room of a bar: the same for all, with a number below or without. */
  .harmonic-track {
    position: relative;
    flex: 1;
    min-height: 0;
    width: 100%;
  }

  .harmonic-bar {
    position: absolute;
    left: 0;
    right: 1px;
    bottom: 0;
    min-height: 2px;
    background: var(--color-osc);
    border-radius: 1px 1px 0 0;
    opacity: 0.8;
    transition: opacity 0.1s;
  }

  .harmonic-track:hover .harmonic-bar,
  .harmonic-track:focus-visible .harmonic-bar {
    opacity: 1;
  }

  .harmonic-track:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .harm-num {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    margin-top: 2px;
    height: 0.75rem;
    line-height: 0.75rem;
    white-space: nowrap;
    pointer-events: none;
  }
</style>
