<script lang="ts">
  import AliasMeter from './AliasMeter.svelte';
  import { FFT_BINS, MIN_FREQ, MAX_FREQ, DISPLAY_BINS, displayFreqs, computeBinRanges } from '$lib/utils/spectrum';
  import { FrameMemo } from '../frame-memo';
  import { meteringStore } from '$lib/stores/params.svelte';

  interface Props {
    color?: [number, number, number];
  }

  let {
    color = [0, 0.898, 1], // #00e5ff cyan
  }: Props = $props();

  let canvas: HTMLCanvasElement | undefined = $state();
  let containerEl: HTMLDivElement | undefined = $state();
  let fallback2D = $state(false);

  const LOG_RANGE = Math.log10(MAX_FREQ / MIN_FREQ);
  const MIN_DB = -60;
  const MAX_DB = 0;
  const DB_RANGE = MAX_DB - MIN_DB;

  // Temporal smoothing: what is left of a bar's fall after one sixtieth of a
  // second. Applied by the time that has passed: taken once a picture, a
  // display of 144 Hz let the bars fall 2.4 times as fast as one of 60.
  const DECAY = 0.92;
  const DECAY_STEP_MS = 1000 / 60;
  /** A bar within this of its level has arrived (dB). */
  const SETTLED_DB = 0.05;
  const NOISE_GATE = -55;   // dB below this fades to silence
  const SMOOTH_RADIUS = 4;  // gaussian kernel radius for spectral smoothing

  // The display points and the FFT bins under them (utils/spectrum.ts, #539).
  const binRanges = $derived(computeBinRanges(meteringStore.sampleRate));

  // Pre-compute gaussian kernel for spectral smoothing
  const KERNEL_SIZE = SMOOTH_RADIUS * 2 + 1;
  const gaussKernel = new Float32Array(KERNEL_SIZE);
  let kernelSum = 0;
  const sigma = SMOOTH_RADIUS * 0.6;
  for (let k = 0; k < KERNEL_SIZE; k++) {
    const d = k - SMOOTH_RADIUS;
    gaussKernel[k] = Math.exp(-0.5 * (d / sigma) * (d / sigma));
    kernelSum += gaussKernel[k];
  }
  for (let k = 0; k < KERNEL_SIZE; k++) gaussKernel[k] /= kernelSum;

  // Working buffers for smoothing pipeline
  let rawDb = new Float32Array(DISPLAY_BINS).fill(MIN_DB);
  let smoothedDb = new Float32Array(DISPLAY_BINS).fill(MIN_DB);
  let spectralSmoothed = new Float32Array(DISPLAY_BINS).fill(MIN_DB);

  // Grid lines
  const FREQ_GRID = [50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000];
  const DB_GRID = [-50, -40, -30, -20, -10, 0];

  // Depth bands for 3D effect (matching Oscilloscope)
  const GRADIENT_BANDS = [
    { from: 0, to: 0.06, alpha: 0.14 },
    { from: 0.06, to: 0.16, alpha: 0.08 },
    { from: 0.16, to: 0.35, alpha: 0.04 },
  ];

  // 7 bloom passes (matching Oscilloscope)
  const BLOOM_OFFSETS = [
    { dy: 0.0, alpha: 0.45 },
    { dy: 0.005, alpha: 0.15 },
    { dy: -0.005, alpha: 0.15 },
    { dy: 0.012, alpha: 0.07 },
    { dy: -0.012, alpha: 0.07 },
    { dy: 0.022, alpha: 0.03 },
    { dy: -0.022, alpha: 0.03 },
  ];

  // ── Shaders ──────────────────────────────────────────────────

  const FILL_VERT = `#version 300 es
    in vec3 a_pos_height;
    out float v_height;
    void main() {
      gl_Position = vec4(a_pos_height.xy, 0.0, 1.0);
      v_height = a_pos_height.z;
    }`;

  const FILL_FRAG = `#version 300 es
    precision mediump float;
    in float v_height;
    out vec4 fragColor;
    void main() {
      vec3 low = vec3(0.0, 0.05, 0.15);
      vec3 mid = vec3(0.0, 0.7, 0.85);
      vec3 high = vec3(0.8, 0.95, 1.0);
      vec3 col;
      if (v_height < 0.4) {
        col = mix(low, mid, v_height / 0.4);
      } else {
        col = mix(mid, high, (v_height - 0.4) / 0.6);
      }
      float alpha = mix(0.12, 0.80, v_height);
      fragColor = vec4(col, alpha);
    }`;

  const LINE_VERT = `#version 300 es
    in vec2 a_position;
    uniform vec2 u_offset;
    uniform float u_depth;
    void main() {
      float scale = 1.0 - u_depth * 0.35;
      vec2 pos = a_position + u_offset;
      pos.x *= scale;
      pos.y = pos.y * scale + u_depth * 0.4;
      gl_Position = vec4(pos, 0.0, 1.0);
    }`;

  const LINE_FRAG = `#version 300 es
    precision mediump float;
    uniform vec3 u_color;
    uniform float u_alpha;
    out vec4 fragColor;
    void main() {
      fragColor = vec4(u_color, u_alpha);
    }`;

  // Peak line: gradient-colored per vertex (matches fill colors)
  const PEAK_VERT = `#version 300 es
    in vec3 a_pos_height;
    uniform vec2 u_offset;
    out float v_height;
    void main() {
      gl_Position = vec4(a_pos_height.xy + u_offset, 0.0, 1.0);
      v_height = a_pos_height.z;
    }`;

  const PEAK_FRAG = `#version 300 es
    precision mediump float;
    in float v_height;
    uniform float u_alpha;
    out vec4 fragColor;
    void main() {
      vec3 low = vec3(0.0, 0.05, 0.15);
      vec3 mid = vec3(0.0, 0.7, 0.85);
      vec3 high = vec3(0.8, 0.95, 1.0);
      vec3 col;
      if (v_height < 0.4) {
        col = mix(low, mid, v_height / 0.4);
      } else {
        col = mix(mid, high, (v_height - 0.4) / 0.6);
      }
      fragColor = vec4(col, u_alpha);
    }`;

  const GRAD_VERT = `#version 300 es
    in vec3 a_pos_alpha;
    out float v_alpha;
    void main() {
      gl_Position = vec4(a_pos_alpha.xy, 0.0, 1.0);
      v_alpha = a_pos_alpha.z;
    }`;

  const GRAD_FRAG = `#version 300 es
    precision mediump float;
    uniform vec3 u_color;
    uniform float u_alphaScale;
    in float v_alpha;
    out vec4 fragColor;
    void main() {
      fragColor = vec4(u_color, v_alpha * u_alphaScale);
    }`;

  // ── WebGL state ──────────────────────────────────────────────

  let gl: WebGL2RenderingContext | null = null;
  let fillProgram: WebGLProgram | null = null;
  let lineProgram: WebGLProgram | null = null;
  let peakProgram: WebGLProgram | null = null;
  let gradProgram: WebGLProgram | null = null;
  let fillBuffer: WebGLBuffer | null = null;
  let peakBuffer: WebGLBuffer | null = null;
  let gridBuffer: WebGLBuffer | null = null;
  let gradBuffer: WebGLBuffer | null = null;

  let lineColorLoc: WebGLUniformLocation | null = null;
  let lineAlphaLoc: WebGLUniformLocation | null = null;
  let lineOffsetLoc: WebGLUniformLocation | null = null;
  let lineDepthLoc: WebGLUniformLocation | null = null;
  let peakAlphaLoc: WebGLUniformLocation | null = null;
  let peakOffsetLoc: WebGLUniformLocation | null = null;
  let gradColorLoc: WebGLUniformLocation | null = null;
  let gradAlphaScaleLoc: WebGLUniformLocation | null = null;

  let fillVerts = new Float32Array(DISPLAY_BINS * 2 * 3);
  // Peak line: x, y, height per vertex
  let peakVerts = new Float32Array(DISPLAY_BINS * 3);
  let gradVerts = new Float32Array(DISPLAY_BINS * 2 * 3);
  let gridLineCount = 0;
  let lastFft: Float32Array | null = null;

  let frameCount = 0;
  let lastFpsTime = 0;
  let currentFps = $state(0);

  // ── Helpers ──────────────────────────────────────────────────

  function freqToX(freq: number): number {
    if (freq <= MIN_FREQ) return -1;
    if (freq >= MAX_FREQ) return 1;
    return Math.log10(freq / MIN_FREQ) / LOG_RANGE * 2 - 1;
  }

  function magToDb(mag: number): number {
    return Math.max(MIN_DB, 20 * Math.log10(Math.max(mag, 1e-10)));
  }

  function dbToY(db: number): number {
    return (db - MIN_DB) / DB_RANGE * 2 - 1;
  }

  function perspXY(x: number, y: number, depth: number): [number, number] {
    const scale = 1.0 - depth * 0.35;
    return [x * scale, y * scale + depth * 0.4];
  }

  // ── WebGL setup ──────────────────────────────────────────────

  function compileShader(ctx: WebGL2RenderingContext, type: number, source: string): WebGLShader | null {
    const shader = ctx.createShader(type);
    if (!shader) return null;
    ctx.shaderSource(shader, source);
    ctx.compileShader(shader);
    if (!ctx.getShaderParameter(shader, ctx.COMPILE_STATUS)) {
      console.error('Shader compile error:', ctx.getShaderInfoLog(shader));
      ctx.deleteShader(shader);
      return null;
    }
    return shader;
  }

  function createProgram(ctx: WebGL2RenderingContext, vSrc: string, fSrc: string): WebGLProgram | null {
    const vs = compileShader(ctx, ctx.VERTEX_SHADER, vSrc);
    const fs = compileShader(ctx, ctx.FRAGMENT_SHADER, fSrc);
    if (!vs || !fs) return null;
    const prog = ctx.createProgram();
    if (!prog) return null;
    ctx.attachShader(prog, vs);
    ctx.attachShader(prog, fs);
    ctx.linkProgram(prog);
    ctx.deleteShader(vs);
    ctx.deleteShader(fs);
    if (!ctx.getProgramParameter(prog, ctx.LINK_STATUS)) {
      console.error('Program link error:', ctx.getProgramInfoLog(prog));
      ctx.deleteProgram(prog);
      return null;
    }
    return prog;
  }

  function buildGridVertices(ctx: WebGL2RenderingContext): void {
    const lines: number[] = [];
    for (const freq of FREQ_GRID) {
      const x = freqToX(freq);
      if (x > -1 && x < 1) lines.push(x, -1, x, 1);
    }
    for (const db of DB_GRID) {
      const y = dbToY(db);
      lines.push(-1, y, 1, y);
    }
    gridLineCount = lines.length / 2;
    gridBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gridBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, new Float32Array(lines), ctx.STATIC_DRAW);
  }

  function initWebGL(ctx: WebGL2RenderingContext): boolean {
    fillProgram = createProgram(ctx, FILL_VERT, FILL_FRAG);
    if (!fillProgram) return false;
    lineProgram = createProgram(ctx, LINE_VERT, LINE_FRAG);
    if (!lineProgram) return false;
    peakProgram = createProgram(ctx, PEAK_VERT, PEAK_FRAG);
    if (!peakProgram) return false;
    gradProgram = createProgram(ctx, GRAD_VERT, GRAD_FRAG);
    if (!gradProgram) return false;

    fillBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, fillBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, fillVerts.byteLength, ctx.DYNAMIC_DRAW);

    peakBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, peakBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, peakVerts.byteLength, ctx.DYNAMIC_DRAW);

    gradBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gradBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, gradVerts.byteLength, ctx.DYNAMIC_DRAW);

    lineColorLoc = ctx.getUniformLocation(lineProgram, 'u_color');
    lineAlphaLoc = ctx.getUniformLocation(lineProgram, 'u_alpha');
    lineOffsetLoc = ctx.getUniformLocation(lineProgram, 'u_offset');
    lineDepthLoc = ctx.getUniformLocation(lineProgram, 'u_depth');

    peakAlphaLoc = ctx.getUniformLocation(peakProgram, 'u_alpha');
    peakOffsetLoc = ctx.getUniformLocation(peakProgram, 'u_offset');

    gradColorLoc = ctx.getUniformLocation(gradProgram, 'u_color');
    gradAlphaScaleLoc = ctx.getUniformLocation(gradProgram, 'u_alphaScale');

    buildGridVertices(ctx);
    ctx.clearColor(0.075, 0.078, 0.085, 1.0);
    return true;
  }

  // ── Data pipeline ────────────────────────────────────────────

  /** Whether the bars still move towards the levels of the last frame. */
  let falling = true;

  function updateVertices(fft: Float32Array, elapsedMs: number): void {
    const keep = Math.pow(DECAY, Math.max(0, Math.min(elapsedMs, 250)) / DECAY_STEP_MS);
    falling = false;
    // Pass 1: Resample FFT bins to log-spaced display bins
    for (let i = 0; i < DISPLAY_BINS; i++) {
      const [binLow, binHigh] = binRanges[i];
      let maxMag = 0;
      for (let b = binLow; b <= binHigh; b++) {
        const v = fft[b] ?? 0;
        if (v > maxMag) maxMag = v;
      }
      rawDb[i] = magToDb(maxMag);
    }

    // Pass 2: Temporal smoothing (instant attack, slow release)
    for (let i = 0; i < DISPLAY_BINS; i++) {
      if (rawDb[i] > smoothedDb[i]) {
        smoothedDb[i] = rawDb[i];
      } else {
        smoothedDb[i] = smoothedDb[i] * keep + rawDb[i] * (1 - keep);
        if (smoothedDb[i] - rawDb[i] > SETTLED_DB) falling = true;
      }
    }

    // Pass 3: Gaussian spectral smoothing for buttery curve
    for (let i = 0; i < DISPLAY_BINS; i++) {
      let sum = 0;
      for (let k = 0; k < KERNEL_SIZE; k++) {
        const j = i + k - SMOOTH_RADIUS;
        const clamped = Math.max(0, Math.min(DISPLAY_BINS - 1, j));
        sum += smoothedDb[clamped] * gaussKernel[k];
      }
      // Smoothing fills the valleys; a peak keeps its level. Averaged in dB a
      // tone on one bin sank toward the floor (a sine at -24 dB showed near
      // -54, #539).
      spectralSmoothed[i] = Math.max(sum, smoothedDb[i]);
    }

    // Pass 4: Noise gate + vertex generation
    for (let i = 0; i < DISPLAY_BINS; i++) {
      let db = spectralSmoothed[i];

      // Noise gate: fade to silence below threshold
      if (db < NOISE_GATE) {
        const fade = Math.max(0, (db - MIN_DB) / (NOISE_GATE - MIN_DB));
        db = MIN_DB + (db - MIN_DB) * fade * fade;
      }

      const x = freqToX(displayFreqs[i]);
      const y = dbToY(db);
      const height = Math.max(0, (db - MIN_DB) / DB_RANGE);

      // Fill: triangle strip — top then bottom
      const fi = i * 6;
      fillVerts[fi] = x;
      fillVerts[fi + 1] = y;
      fillVerts[fi + 2] = height;
      fillVerts[fi + 3] = x;
      fillVerts[fi + 4] = -1;
      fillVerts[fi + 5] = 0;

      // Peak line (x, y, height)
      peakVerts[i * 3] = x;
      peakVerts[i * 3 + 1] = y;
      peakVerts[i * 3 + 2] = height;
    }
  }

  function buildGradBand(fromDepth: number, toDepth: number): void {
    for (let i = 0; i < DISPLAY_BINS; i++) {
      const x = peakVerts[i * 3];
      const y = peakVerts[i * 3 + 1];
      const [fx, fy] = perspXY(x, y, fromDepth);
      const [tx, ty] = perspXY(x, y, toDepth);
      const base = i * 6;
      gradVerts[base] = fx;
      gradVerts[base + 1] = fy;
      gradVerts[base + 2] = 1.0;
      gradVerts[base + 3] = tx;
      gradVerts[base + 4] = ty;
      gradVerts[base + 5] = 0.0;
    }
  }

  // ── WebGL rendering ──────────────────────────────────────────

  function drawGrid(ctx: WebGL2RenderingContext): void {
    ctx.useProgram(lineProgram);
    ctx.uniform3f(lineColorLoc, color[0] * 0.35, color[1] * 0.35, color[2] * 0.35);
    ctx.uniform1f(lineAlphaLoc, 0.10);
    ctx.uniform2f(lineOffsetLoc, 0, 0);
    ctx.uniform1f(lineDepthLoc, 0);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gridBuffer);
    const posLoc = ctx.getAttribLocation(lineProgram!, 'a_position');
    ctx.enableVertexAttribArray(posLoc);
    ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.LINES, 0, gridLineCount);
  }

  function drawFill(ctx: WebGL2RenderingContext): void {
    ctx.useProgram(fillProgram);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, fillBuffer);
    ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, fillVerts);
    const posHeightLoc = ctx.getAttribLocation(fillProgram!, 'a_pos_height');
    ctx.enableVertexAttribArray(posHeightLoc);
    ctx.vertexAttribPointer(posHeightLoc, 3, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.TRIANGLE_STRIP, 0, DISPLAY_BINS * 2);
  }

  function drawGradBand(ctx: WebGL2RenderingContext, alphaScale: number): void {
    ctx.useProgram(gradProgram);
    ctx.uniform3f(gradColorLoc, color[0], color[1], color[2]);
    ctx.uniform1f(gradAlphaScaleLoc, alphaScale);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gradBuffer);
    ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, gradVerts);
    const posAlphaLoc = ctx.getAttribLocation(gradProgram!, 'a_pos_alpha');
    ctx.enableVertexAttribArray(posAlphaLoc);
    ctx.vertexAttribPointer(posAlphaLoc, 3, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.TRIANGLE_STRIP, 0, DISPLAY_BINS * 2);
  }

  function drawPeakLine(ctx: WebGL2RenderingContext, alpha: number, offsetY: number): void {
    ctx.useProgram(peakProgram);
    ctx.uniform1f(peakAlphaLoc, alpha);
    ctx.uniform2f(peakOffsetLoc, 0, offsetY);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, peakBuffer);
    ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, peakVerts);
    const posHeightLoc = ctx.getAttribLocation(peakProgram!, 'a_pos_height');
    ctx.enableVertexAttribArray(posHeightLoc);
    ctx.vertexAttribPointer(posHeightLoc, 3, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.LINE_STRIP, 0, DISPLAY_BINS);
  }

  function renderWebGL(ctx: WebGL2RenderingContext): void {
    ctx.viewport(0, 0, ctx.canvas.width, ctx.canvas.height);
    ctx.clear(ctx.COLOR_BUFFER_BIT);
    ctx.enable(ctx.BLEND);

    // 1. Grid
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE_MINUS_SRC_ALPHA);
    drawGrid(ctx);

    // 2. Depth gradient bands (additive, back to front)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE);
    for (let i = GRADIENT_BANDS.length - 1; i >= 0; i--) {
      const band = GRADIENT_BANDS[i];
      buildGradBand(band.from, band.to);
      drawGradBand(ctx, band.alpha);
    }

    // 3. Colorful spectrum fill (additive)
    drawFill(ctx);

    // 4. Peak line bloom (additive)
    for (const pass of BLOOM_OFFSETS) {
      drawPeakLine(ctx, pass.alpha, pass.dy);
    }

    // 5. Core peak line
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE_MINUS_SRC_ALPHA);
    drawPeakLine(ctx, 0.9, 0);
  }

  // ── Canvas 2D fallback ───────────────────────────────────────

  function renderCanvas2D(ctx: CanvasRenderingContext2D): void {
    const w = ctx.canvas.width;
    const h = ctx.canvas.height;
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#131316';
    ctx.fillRect(0, 0, w, h);

    // Grid
    ctx.strokeStyle = `rgba(${color[0] * 89}, ${color[1] * 89}, ${color[2] * 89}, 0.10)`;
    ctx.lineWidth = 1;
    for (const freq of FREQ_GRID) {
      const t = Math.log10(freq / MIN_FREQ) / LOG_RANGE;
      const x = t * w;
      ctx.beginPath(); ctx.moveTo(x, 0); ctx.lineTo(x, h); ctx.stroke();
    }
    for (const db of DB_GRID) {
      const t = (db - MIN_DB) / DB_RANGE;
      const y = h - t * h;
      ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
    }

    // Filled spectrum with gradient
    ctx.beginPath();
    ctx.moveTo(0, h);
    for (let i = 0; i < DISPLAY_BINS; i++) {
      const t = Math.log10(displayFreqs[i] / MIN_FREQ) / LOG_RANGE;
      const x = t * w;
      const yt = (smoothedDb[i] - MIN_DB) / DB_RANGE;
      const y = h - yt * h;
      ctx.lineTo(x, y);
    }
    ctx.lineTo(w, h);
    ctx.closePath();

    const grad = ctx.createLinearGradient(0, h, 0, 0);
    grad.addColorStop(0, 'rgba(0,13,38,0.15)');
    grad.addColorStop(0.4, 'rgba(0,179,217,0.5)');
    grad.addColorStop(1, 'rgba(204,242,255,0.85)');
    ctx.fillStyle = grad;
    ctx.fill();

    // Peak line glow
    ctx.strokeStyle = `rgba(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255}, 0.5)`;
    ctx.lineWidth = 3;
    ctx.shadowColor = `rgb(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255})`;
    ctx.shadowBlur = 16;
    ctx.beginPath();
    for (let i = 0; i < DISPLAY_BINS; i++) {
      const t = Math.log10(displayFreqs[i] / MIN_FREQ) / LOG_RANGE;
      const x = t * w;
      const yt = (smoothedDb[i] - MIN_DB) / DB_RANGE;
      const y = h - yt * h;
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    }
    ctx.stroke();
    ctx.shadowBlur = 0;
  }

  // ── Lifecycle ────────────────────────────────────────────────

  $effect(() => {
    if (!canvas) return;

    // preserveDrawingBuffer: true is REQUIRED — without it, GTK screenshots show black canvas
    const glCtx = canvas.getContext('webgl2', { preserveDrawingBuffer: true });
    if (glCtx && initWebGL(glCtx)) {
      gl = glCtx;
      fallback2D = false;
    } else {
      gl = null;
      fallback2D = true;
    }

    lastFpsTime = performance.now();
    frameCount = 0;

    let rafId: number;

    let lastDrawn = performance.now();
    const drawnFft = new FrameMemo();

    function renderLoop(): void {
      const fft = meteringStore.fft;
      const now = performance.now();
      // Drawn when a frame has arrived or while the bars still fall, not at
      // every display refresh: at rest every picture was the one before
      // (#539 B2).
      // A frame with the same bars as the last one drawn is no new picture
      // (in silence all of them are); falling bars still move.
      if ((fft !== lastFft && drawnFft.changed(fft)) || falling) {
        lastFft = fft;
        updateVertices(fft, now - lastDrawn);
        lastDrawn = now;

        if (gl && !fallback2D) {
          renderWebGL(gl);
        } else if (fallback2D) {
          const ctx2d = canvas!.getContext('2d');
          if (ctx2d) renderCanvas2D(ctx2d);
        }
        frameCount++;
      }

      if (now - lastFpsTime >= 1000) {
        currentFps = frameCount;
        frameCount = 0;
        lastFpsTime = now;
      }

      rafId = requestAnimationFrame(renderLoop);
    }

    rafId = requestAnimationFrame(renderLoop);

    return () => {
      cancelAnimationFrame(rafId);
      if (gl && fillProgram) gl.deleteProgram(fillProgram);
      if (gl && lineProgram) gl.deleteProgram(lineProgram);
      if (gl && peakProgram) gl.deleteProgram(peakProgram);
      if (gl && gradProgram) gl.deleteProgram(gradProgram);
      if (gl && fillBuffer) gl.deleteBuffer(fillBuffer);
      if (gl && peakBuffer) gl.deleteBuffer(peakBuffer);
      if (gl && gridBuffer) gl.deleteBuffer(gridBuffer);
      if (gl && gradBuffer) gl.deleteBuffer(gradBuffer);
      fillProgram = null;
      lineProgram = null;
      peakProgram = null;
      gradProgram = null;
      fillBuffer = null;
      peakBuffer = null;
      gridBuffer = null;
      gradBuffer = null;
      gl = null;
    };
  });

  $effect(() => {
    if (!containerEl || !canvas) return;
    const observer = new ResizeObserver((entries) => {
      for (const entry of entries) {
        const { width: w, height: h } = entry.contentRect;
        const dpr = window.devicePixelRatio || 1;
        canvas!.width = Math.round(w * dpr);
        canvas!.height = Math.round(h * dpr);
        canvas!.style.width = `${w}px`;
        canvas!.style.height = `${h}px`;
      }
    });
    observer.observe(containerEl);
    return () => observer.disconnect();
  });
</script>

<div class="spectrum" data-testid="panel-spectrum" bind:this={containerEl}>
  <canvas
    bind:this={canvas}
    aria-label="FFT Spectrum Analyzer"
    data-testid="canvas-spectrum"
  ></canvas>
  <div class="vignette"></div>
  <div class="floor-gradient"></div>
  <span class="title-badge">SPECTRUM</span>
  <div class="alias-place"><AliasMeter /></div>
  <span class="fps-badge" data-testid="fps-spectrum" data-test-text>{currentFps} fps</span>
</div>

<style>
/* ══ SPECTRUM ══════════════════════════════════════════════
 * WAS: WebGL FFT Spectrum Analyzer
 * STIL: .spectrum, canvas
 * FIXIERT: Panel-right Bereich. preserveDrawingBuffer:true PFLICHT!
 * BODY: FFT-Daten (von Metering-Frames)
 * ══════════════════════════════════════════════════════════ */
  .spectrum {
    position: relative;
    width: 100%;
    height: 14rem;
    background: #131316;
    border-radius: 6px;
    border: 1px solid var(--bg-elevated);
    overflow: hidden;
    box-shadow:
      inset 0 2px 6px rgba(0, 0, 0, 0.7),
      0 0 24px rgba(0, 229, 255, 0.03),
      0 1px 0 rgba(255, 255, 255, 0.03);
  }

  canvas {
    display: block;
    width: 100%;
    height: 100%;
  }

  .vignette {
    position: absolute;
    inset: 0;
    pointer-events: none;
    background: radial-gradient(
      ellipse 70% 60% at 50% 45%,
      transparent 40%,
      rgba(0, 0, 0, 0.45) 100%
    );
  }

  .floor-gradient {
    position: absolute;
    inset: 0;
    pointer-events: none;
    background: linear-gradient(
      to bottom,
      transparent 40%,
      rgba(0, 0, 0, 0.18) 100%
    );
  }

  .title-badge {
    position: absolute;
    top: 0.375rem;
    left: 0.5rem;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--color-osc);
    opacity: 0.5;
    pointer-events: none;
  }

  /* What of the spectrum is folded back, left of the frame rate. */
  .alias-place {
    position: absolute;
    top: 0.25rem;
    right: 4rem;
    padding: 0 4px;
    border-radius: 3px;
    background: rgba(19, 19, 22, 0.75);
  }

  .fps-badge {
    position: absolute;
    top: 0.375rem;
    right: 0.5rem;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-secondary);
    opacity: 0.4;
    font-variant-numeric: tabular-nums;
    pointer-events: none;
  }
</style>
