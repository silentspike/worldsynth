<script lang="ts">
  import { FrameMemo } from '../frame-memo';
  import { meteringStore } from '$lib/stores/params.svelte';

  // The canvases are as large as they are shown (times DPR): drawn at
  // 100 x 40 and shown at 36 x 24, their lines and labels were squeezed to
  // a third and could not be read.
  const OSC_W = 36;
  const MASTER_W = 44;
  const SPEC_W = 52;
  const H = 24;
  const DPR = 2;
  const MASTER_SAMPLES = 100;
  const SPEC_BINS = 26;

  let osc1Canvas = $state<HTMLCanvasElement>();
  let osc2Canvas = $state<HTMLCanvasElement>();
  let osc3Canvas = $state<HTMLCanvasElement>();
  let masterCanvas = $state<HTMLCanvasElement>();
  let specCanvas = $state<HTMLCanvasElement>();

  const OSC_COLOR = '#00e5ff';
  const MASTER_COLOR = '#ffea00';
  const SPEC_COLOR = '#00e5ff';
  const BG = '#131316';

  function clear(ctx: CanvasRenderingContext2D): void {
    const w = ctx.canvas.width;
    const h = ctx.canvas.height;
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = BG;
    ctx.fillRect(0, 0, w, h);
    ctx.strokeStyle = 'rgba(255,255,255,0.06)';
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(0, h / 2);
    ctx.lineTo(w, h / 2);
    ctx.stroke();
  }

  /** `count` values of `data`, spread over the canvas, at `gain`. */
  function trace(ctx: CanvasRenderingContext2D, data: ArrayLike<number>, count: number, gain: number, color: string): void {
    const w = ctx.canvas.width;
    const cy = ctx.canvas.height / 2;
    const stride = data.length / count;
    ctx.strokeStyle = color;
    ctx.lineWidth = 1.25 * DPR;
    ctx.lineJoin = 'round';
    ctx.beginPath();
    for (let i = 0; i < count; i++) {
      const sample = (data[Math.floor(i * stride)] ?? 0) * gain;
      const x = (i / (count - 1)) * w;
      const y = cy - Math.max(-1, Math.min(1, sample)) * (cy - 2 * DPR);
      if (i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
    ctx.stroke();
  }

  // An oscillator's scope: two periods of what the oscillator of the note
  // played last plays, before its level (the engine's osc_scope.zig). These
  // three drew the master's waveform, shifted by 30 and 60 samples (#540).
  function renderOsc(ctx: CanvasRenderingContext2D, wave: Float32Array | undefined): void {
    clear(ctx);
    if (!wave) return;
    // A unison sums its voices: what is over full scale is fitted in.
    let peak = 1;
    for (let i = 0; i < wave.length; i++) peak = Math.max(peak, Math.abs(wave[i]));
    trace(ctx, wave, wave.length, 1 / peak, OSC_COLOR);
  }

  function renderMaster(ctx: CanvasRenderingContext2D, data: Float32Array): void {
    clear(ctx);
    trace(ctx, data, MASTER_SAMPLES, 1, MASTER_COLOR);
  }

  function renderMiniSpectrum(ctx: CanvasRenderingContext2D, fft: Float32Array): void {
    const w = ctx.canvas.width;
    const h = ctx.canvas.height;
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = BG;
    ctx.fillRect(0, 0, w, h);

    const binStride = Math.floor(fft.length / SPEC_BINS);
    const barW = w / SPEC_BINS;
    ctx.fillStyle = SPEC_COLOR;
    ctx.globalAlpha = 0.6;
    for (let i = 0; i < SPEC_BINS; i++) {
      let mag = 0;
      const base = i * binStride;
      for (let j = 0; j < binStride; j++) {
        mag = Math.max(mag, Math.abs(fft[base + j] ?? 0));
      }
      const barH = mag * h * 0.9;
      ctx.fillRect(i * barW, h - barH, barW - 1, barH);
    }
    ctx.globalAlpha = 1.0;
  }

  let lastWaveformRef: Float32Array | null = null;
  let lastOscWavesRef: Float32Array[] | undefined | null = null;

  $effect(() => {
    const oscCanvases = [osc1Canvas, osc2Canvas, osc3Canvas];
    if (oscCanvases.some((c) => !c) || !masterCanvas || !specCanvas) return;

    let rafId: number;
    const drawnOsc = [new FrameMemo(), new FrameMemo(), new FrameMemo()];
    const drawnMaster = new FrameMemo();
    const drawnSpec = new FrameMemo();

    function renderAll(): void {
      const waveform = meteringStore.waveform;

      // Only when a picture has arrived, and each view only when it shows
      // something else (in silence none does). The oscillators' comes in a
      // message of its own.
      const oscWaves = meteringStore.oscWaves;
      if (oscWaves !== lastOscWavesRef) {
        lastOscWavesRef = oscWaves;
        oscCanvases.forEach((canvas, osc) => {
          if (!drawnOsc[osc].changed(oscWaves?.[osc])) return;
          const ctx = canvas!.getContext('2d');
          if (ctx) renderOsc(ctx, oscWaves?.[osc]);
        });
      }
      if (waveform !== lastWaveformRef) {
        lastWaveformRef = waveform;
        const ctxM = masterCanvas!.getContext('2d');
        const ctxS = specCanvas!.getContext('2d');
        if (ctxM && drawnMaster.changed(waveform)) renderMaster(ctxM, waveform);
        if (ctxS && drawnSpec.changed(meteringStore.fft)) renderMiniSpectrum(ctxS, meteringStore.fft);
      }

      rafId = requestAnimationFrame(renderAll);
    }

    rafId = requestAnimationFrame(renderAll);
    return () => cancelAnimationFrame(rafId);
  });
</script>

<div class="header-scopes" role="group" aria-label="Header Mini-Scopes">
  <div class="mini-scope" title="Oscillator 1 of the note played last: two periods, before its level">
    <canvas bind:this={osc1Canvas} width={OSC_W * DPR} height={H * DPR} aria-label="OSC 1 Waveform" data-testid="canvas-header-osc-1"></canvas>
    <span class="scope-name">1</span>
  </div>
  <div class="mini-scope" title="Oscillator 2 of the note played last: two periods, before its level">
    <canvas bind:this={osc2Canvas} width={OSC_W * DPR} height={H * DPR} aria-label="OSC 2 Waveform" data-testid="canvas-header-osc-2"></canvas>
    <span class="scope-name">2</span>
  </div>
  <div class="mini-scope" title="Oscillator 3 of the note played last: two periods, before its level">
    <canvas bind:this={osc3Canvas} width={OSC_W * DPR} height={H * DPR} aria-label="OSC 3 Waveform" data-testid="canvas-header-osc-3"></canvas>
    <span class="scope-name">3</span>
  </div>
  <div class="mini-scope master" title="Output waveform">
    <canvas bind:this={masterCanvas} width={MASTER_W * DPR} height={H * DPR} aria-label="Master Waveform" data-testid="canvas-header-master"></canvas>
    <span class="scope-name">OUT</span>
  </div>
  <div class="mini-spectrum" title="Output spectrum">
    <canvas bind:this={specCanvas} width={SPEC_W * DPR} height={H * DPR} aria-label="Mini Spectrum" data-testid="canvas-header-spectrum"></canvas>
    <span class="scope-name">SPEC</span>
  </div>
</div>

<style>
/* ══ HEADERSCOPES ══════════════════════════════════════════
 * WAS: Mini-Oszilloskope im Header (OSC1/2/3 + Master + Spectrum)
 * STIL: .header-scopes, .mini-scope
 * FIXIERT: 5 Canvas nebeneinander, Höhe 24px
 * BODY: Waveform-Daten
 * ══════════════════════════════════════════════════════════ */
  .header-scopes {
    display: flex;
    gap: 2px;
    align-items: center;
  }

  .mini-scope,
  .mini-spectrum {
    position: relative;
    height: 24px;
    border-radius: 2px;
    overflow: hidden;
    border: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .mini-scope {
    width: 36px;
  }

  .mini-scope.master {
    width: 44px;
    border-color: color-mix(in srgb, var(--color-master) 25%, var(--border-subtle));
  }

  .mini-spectrum {
    width: 52px;
  }

  .mini-scope canvas,
  .mini-spectrum canvas {
    display: block;
    width: 100%;
    height: 100%;
  }

  /* The name of a scope, as text at its real size: drawn into the canvas it
     shrank with it. */
  .scope-name {
    position: absolute;
    top: 0;
    left: 0;
    padding: 0 2px;
    /* Over the trace: the wave ran through the digit. */
    background: rgba(19, 19, 22, 0.8);
    border-bottom-right-radius: 2px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    line-height: 1.1;
    color: rgba(255, 255, 255, 0.45);
    pointer-events: none;
  }
</style>
