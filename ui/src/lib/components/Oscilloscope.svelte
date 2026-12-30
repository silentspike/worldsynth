<script lang="ts">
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

  const SAMPLE_COUNT = 512;
  const GRID_DIVISIONS_X = 10;
  const GRID_DIVISIONS_Y = 8;

  // Gradient depth layers: each band fades from bright → transparent
  // [depth_start, depth_end, alpha_scale]
  const GRADIENT_BANDS = [
    { from: 0, to: 0.06, alpha: 0.14 },  // Tight inner glow
    { from: 0.06, to: 0.16, alpha: 0.08 }, // Mid atmosphere
    { from: 0.16, to: 0.35, alpha: 0.04 }, // Wide outer haze
  ];

  // Bloom offset passes for the main line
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

  // Wave vertex: depth perspective for line
  const WAVE_VERT = `#version 300 es
    in vec2 a_position;
    uniform vec2 u_offset;
    uniform float u_depth;
    void main() {
      float scale = 1.0 - u_depth * 0.45;
      vec2 pos = a_position + u_offset;
      pos.x *= scale;
      pos.y = pos.y * scale + u_depth * 0.55;
      gl_Position = vec4(pos, 0.0, 1.0);
    }`;

  const WAVE_FRAG = `#version 300 es
    precision mediump float;
    uniform vec3 u_color;
    uniform float u_alpha;
    out vec4 fragColor;
    void main() {
      fragColor = vec4(u_color, u_alpha);
    }`;

  // Gradient fill vertex: pre-transformed, with per-vertex alpha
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
  let waveProgram: WebGLProgram | null = null;
  let gradProgram: WebGLProgram | null = null;
  let positionBuffer: WebGLBuffer | null = null;
  let gradBuffer: WebGLBuffer | null = null;
  let gridBuffer: WebGLBuffer | null = null;
  let crosshairBuffer: WebGLBuffer | null = null;

  let waveColorLoc: WebGLUniformLocation | null = null;
  let waveAlphaLoc: WebGLUniformLocation | null = null;
  let waveOffsetLoc: WebGLUniformLocation | null = null;
  let waveDepthLoc: WebGLUniformLocation | null = null;
  let gradColorLoc: WebGLUniformLocation | null = null;
  let gradAlphaScaleLoc: WebGLUniformLocation | null = null;

  let gridLineCount = 0;
  let vertices = new Float32Array(SAMPLE_COUNT * 2);
  // Gradient fill: SAMPLE_COUNT * 2 verts * 3 floats (x, y, alpha)
  let gradVerts = new Float32Array(SAMPLE_COUNT * 2 * 3);
  let lastWaveform: Float32Array | null = null;

  // FPS measurement
  let frameCount = 0;
  let lastFpsTime = 0;
  let currentFps = $state(0);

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
    for (let i = 0; i <= GRID_DIVISIONS_X; i++) {
      const x = (i / GRID_DIVISIONS_X) * 2 - 1;
      lines.push(x, -1, x, 1);
    }
    for (let i = 0; i <= GRID_DIVISIONS_Y; i++) {
      const y = (i / GRID_DIVISIONS_Y) * 2 - 1;
      lines.push(-1, y, 1, y);
    }
    gridLineCount = (GRID_DIVISIONS_X + 1 + GRID_DIVISIONS_Y + 1) * 2;
    gridBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gridBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, new Float32Array(lines), ctx.STATIC_DRAW);

    crosshairBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, crosshairBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, new Float32Array([-1, 0, 1, 0, 0, -1, 0, 1]), ctx.STATIC_DRAW);
  }

  function initWebGL(ctx: WebGL2RenderingContext): boolean {
    waveProgram = createProgram(ctx, WAVE_VERT, WAVE_FRAG);
    if (!waveProgram) return false;
    gradProgram = createProgram(ctx, GRAD_VERT, GRAD_FRAG);
    if (!gradProgram) return false;

    positionBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, positionBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, vertices.byteLength, ctx.DYNAMIC_DRAW);

    gradBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gradBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, gradVerts.byteLength, ctx.DYNAMIC_DRAW);

    waveColorLoc = ctx.getUniformLocation(waveProgram, 'u_color');
    waveAlphaLoc = ctx.getUniformLocation(waveProgram, 'u_alpha');
    waveOffsetLoc = ctx.getUniformLocation(waveProgram, 'u_offset');
    waveDepthLoc = ctx.getUniformLocation(waveProgram, 'u_depth');

    gradColorLoc = ctx.getUniformLocation(gradProgram, 'u_color');
    gradAlphaScaleLoc = ctx.getUniformLocation(gradProgram, 'u_alphaScale');

    buildGridVertices(ctx);
    ctx.clearColor(0.075, 0.078, 0.085, 1.0);
    return true;
  }

  function updateVertices(waveform: Float32Array): void {
    for (let i = 0; i < SAMPLE_COUNT; i++) {
      vertices[i * 2] = (i / (SAMPLE_COUNT - 1)) * 2 - 1;
      vertices[i * 2 + 1] = waveform[i] ?? 0;
    }
  }

  // Perspective transform (matches vertex shader math)
  function perspXY(x: number, y: number, depth: number): [number, number] {
    const scale = 1.0 - depth * 0.45;
    return [x * scale, y * scale + depth * 0.55];
  }

  // Build gradient triangle strip between two depth levels
  function buildGradBand(fromDepth: number, toDepth: number): void {
    for (let i = 0; i < SAMPLE_COUNT; i++) {
      const x = vertices[i * 2];
      const y = vertices[i * 2 + 1];
      const [fx, fy] = perspXY(x, y, fromDepth);
      const [tx, ty] = perspXY(x, y, toDepth);
      const base = i * 6;
      // Top vertex (closer = brighter)
      gradVerts[base] = fx;
      gradVerts[base + 1] = fy;
      gradVerts[base + 2] = 1.0;
      // Bottom vertex (deeper = transparent)
      gradVerts[base + 3] = tx;
      gradVerts[base + 4] = ty;
      gradVerts[base + 5] = 0.0;
    }
  }

  function drawGrid(ctx: WebGL2RenderingContext): void {
    ctx.useProgram(waveProgram);
    ctx.uniform2f(waveOffsetLoc, 0, 0);
    ctx.uniform1f(waveDepthLoc, 0);

    ctx.uniform3f(waveColorLoc, color[0] * 0.35, color[1] * 0.35, color[2] * 0.35);
    ctx.uniform1f(waveAlphaLoc, 0.08);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, gridBuffer);
    const posLoc = ctx.getAttribLocation(waveProgram!, 'a_position');
    ctx.enableVertexAttribArray(posLoc);
    ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.LINES, 0, gridLineCount);

    ctx.bindBuffer(ctx.ARRAY_BUFFER, crosshairBuffer);
    ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);
    ctx.uniform3f(waveColorLoc, color[0] * 0.5, color[1] * 0.5, color[2] * 0.5);
    ctx.uniform1f(waveAlphaLoc, 0.18);
    ctx.drawArrays(ctx.LINES, 0, 4);
  }

  function drawWave(ctx: WebGL2RenderingContext, alpha: number, offsetY: number): void {
    ctx.useProgram(waveProgram);
    ctx.uniform3f(waveColorLoc, color[0], color[1], color[2]);
    ctx.uniform1f(waveAlphaLoc, alpha);
    ctx.uniform2f(waveOffsetLoc, 0, offsetY);
    ctx.uniform1f(waveDepthLoc, 0);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, positionBuffer);
    ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, vertices);
    const posLoc = ctx.getAttribLocation(waveProgram!, 'a_position');
    ctx.enableVertexAttribArray(posLoc);
    ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.LINE_STRIP, 0, SAMPLE_COUNT);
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
    ctx.drawArrays(ctx.TRIANGLE_STRIP, 0, SAMPLE_COUNT * 2);
  }

  function renderWebGL(ctx: WebGL2RenderingContext): void {
    ctx.viewport(0, 0, ctx.canvas.width, ctx.canvas.height);
    ctx.clear(ctx.COLOR_BUFFER_BIT);
    ctx.enable(ctx.BLEND);

    // 1. Grid (normal blending)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE_MINUS_SRC_ALPHA);
    drawGrid(ctx);

    // 2. Gradient depth fills (additive blending for glow)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE);
    for (let i = GRADIENT_BANDS.length - 1; i >= 0; i--) {
      const band = GRADIENT_BANDS[i];
      buildGradBand(band.from, band.to);
      drawGradBand(ctx, band.alpha);
    }

    // 3. Bloom on current waveform
    for (const pass of BLOOM_OFFSETS) {
      drawWave(ctx, pass.alpha, pass.dy);
    }

    // 4. Core pass (normal blending, solid bright line)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE_MINUS_SRC_ALPHA);
    drawWave(ctx, 1.0, 0);
  }

  function renderCanvas2D(ctx: CanvasRenderingContext2D): void {
    const w = ctx.canvas.width;
    const h = ctx.canvas.height;
    const centerY = h / 2;
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#131316';
    ctx.fillRect(0, 0, w, h);

    // Grid
    ctx.strokeStyle = `rgba(${color[0] * 89}, ${color[1] * 89}, ${color[2] * 89}, 0.08)`;
    ctx.lineWidth = 1;
    for (let i = 0; i <= GRID_DIVISIONS_X; i++) {
      const x = (i / GRID_DIVISIONS_X) * w;
      ctx.beginPath(); ctx.moveTo(x, 0); ctx.lineTo(x, h); ctx.stroke();
    }
    for (let i = 0; i <= GRID_DIVISIONS_Y; i++) {
      const y = (i / GRID_DIVISIONS_Y) * h;
      ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
    }
    ctx.strokeStyle = `rgba(${color[0] * 128}, ${color[1] * 128}, ${color[2] * 128}, 0.18)`;
    ctx.beginPath();
    ctx.moveTo(0, centerY); ctx.lineTo(w, centerY);
    ctx.moveTo(w / 2, 0); ctx.lineTo(w / 2, h);
    ctx.stroke();

    const waveform = meteringStore.waveform;

    // Gradient fills (2D fallback: use canvas gradient per column would be too slow,
    // so we approximate with a few filled bands at decreasing opacity)
    for (let b = GRADIENT_BANDS.length - 1; b >= 0; b--) {
      const band = GRADIENT_BANDS[b];
      ctx.fillStyle = `rgba(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255}, ${band.alpha})`;
      ctx.beginPath();
      // Top edge (waveform at fromDepth)
      for (let i = 0; i < SAMPLE_COUNT; i++) {
        const clipX = (i / (SAMPLE_COUNT - 1)) * 2 - 1;
        const clipY = waveform[i] ?? 0;
        const s0 = 1.0 - band.from * 0.45;
        const px = (clipX * s0 + 1) * w / 2;
        const py = centerY - (clipY * s0 + band.from * 0.55) * (h / 2);
        if (i === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
      }
      // Bottom edge (waveform at toDepth, reversed)
      for (let i = SAMPLE_COUNT - 1; i >= 0; i--) {
        const clipX = (i / (SAMPLE_COUNT - 1)) * 2 - 1;
        const clipY = waveform[i] ?? 0;
        const s1 = 1.0 - band.to * 0.45;
        const px = (clipX * s1 + 1) * w / 2;
        const py = centerY - (clipY * s1 + band.to * 0.55) * (h / 2);
        ctx.lineTo(px, py);
      }
      ctx.closePath();
      ctx.fill();
    }

    // Glow
    ctx.strokeStyle = `rgba(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255}, 0.3)`;
    ctx.lineWidth = 5;
    ctx.shadowColor = `rgb(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255})`;
    ctx.shadowBlur = 16;
    ctx.beginPath();
    for (let i = 0; i < SAMPLE_COUNT; i++) {
      const x = (i / (SAMPLE_COUNT - 1)) * w;
      const y = centerY - (waveform[i] ?? 0) * (h / 2);
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    }
    ctx.stroke();

    // Core
    ctx.shadowBlur = 0;
    ctx.strokeStyle = `rgb(${color[0] * 255}, ${color[1] * 255}, ${color[2] * 255})`;
    ctx.lineWidth = 1.5;
    ctx.beginPath();
    for (let i = 0; i < SAMPLE_COUNT; i++) {
      const x = (i / (SAMPLE_COUNT - 1)) * w;
      const y = centerY - (waveform[i] ?? 0) * (h / 2);
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    }
    ctx.stroke();
  }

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
    const drawnWave = new FrameMemo();

    function renderLoop(): void {
      const waveform = meteringStore.waveform;

      // Drawn when a picture has arrived (60 a second), not at every display
      // refresh: two of three pictures were the one before (#539 B2).
      // And only when it shows something else: in silence each frame is
      // the same flat line.
      if (waveform !== lastWaveform && drawnWave.changed(waveform)) {
        lastWaveform = waveform;
        updateVertices(waveform);

        if (gl && !fallback2D) {
          renderWebGL(gl);
        } else if (fallback2D) {
          const ctx2d = canvas!.getContext('2d');
          if (ctx2d) renderCanvas2D(ctx2d);
        }
        frameCount++;
      }

      const now = performance.now();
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
      if (gl && waveProgram) gl.deleteProgram(waveProgram);
      if (gl && gradProgram) gl.deleteProgram(gradProgram);
      if (gl && positionBuffer) gl.deleteBuffer(positionBuffer);
      if (gl && gradBuffer) gl.deleteBuffer(gradBuffer);
      if (gl && gridBuffer) gl.deleteBuffer(gridBuffer);
      if (gl && crosshairBuffer) gl.deleteBuffer(crosshairBuffer);
      waveProgram = null;
      gradProgram = null;
      positionBuffer = null;
      gradBuffer = null;
      gridBuffer = null;
      crosshairBuffer = null;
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

<div class="oscilloscope" bind:this={containerEl}>
  <canvas
    bind:this={canvas}
    aria-label="Oscilloscope Waveform Display"
    data-testid="canvas-oscilloscope"
  ></canvas>
  <div class="vignette"></div>
  <div class="floor-gradient"></div>
  <span class="title-badge">OSC</span>
  <span class="fps-badge" data-testid="fps-oscilloscope" data-test-text>{currentFps} fps</span>
</div>

<style>
/* ══ OSCILLOSCOPE ══════════════════════════════════════════
 * WAS: WebGL Oszilloskop mit Waveform-Anzeige
 * STIL: .oscilloscope, canvas
 * FIXIERT: Panel-right Bereich. preserveDrawingBuffer:true PFLICHT!
 * BODY: Waveform-Daten (von Metering-Frames)
 * ══════════════════════════════════════════════════════════ */
  .oscilloscope {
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
