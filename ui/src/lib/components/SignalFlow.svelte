<script lang="ts">
  import { meteringStore } from '$lib/stores/params.svelte';

  interface Props {
    particleCount?: number;
  }

  let {
    particleCount = 150,
  }: Props = $props();

  let canvas: HTMLCanvasElement | undefined = $state();
  let containerEl: HTMLDivElement | undefined = $state();
  let fallback2D = $state(false);

  const MAX_PARTICLES = 300;
  const TWO_PI = Math.PI * 2;
  const PATH_AMPLITUDE = 0.15;

  // Pre-allocated particle pool
  const positions = new Float32Array(MAX_PARTICLES);
  const yOffsets = new Float32Array(MAX_PARTICLES);
  const speedFactors = new Float32Array(MAX_PARTICLES);

  // Initialize particles with random positions and offsets
  for (let i = 0; i < MAX_PARTICLES; i++) {
    positions[i] = Math.random();
    yOffsets[i] = (Math.random() - 0.5) * 0.1;
    speedFactors[i] = 0.8 + Math.random() * 0.4; // ±20%
  }

  // VBO data: position(0..1), y_offset, size per particle
  let particleVerts = new Float32Array(MAX_PARTICLES * 3);

  // Stage colors for 2D fallback
  const STAGE_COLORS: [number, number, number][] = [
    [0, 229, 255],     // Cyan (OSC)
    [224, 64, 251],     // Magenta (Filter)
    [255, 145, 0],      // Orange (FX)
    [255, 234, 0],      // Yellow (Output)
  ];

  // Path guide line vertices
  const PATH_SEGMENTS = 64;

  // ── Shaders ──────────────────────────────────────────────────

  const PARTICLE_VERT = `#version 300 es
    in vec3 a_particle;
    out float v_position;
    out float v_alpha;
    void main() {
      float t = a_particle.x;
      float x = t * 2.0 - 1.0;
      float y = sin(t * 6.283185) * ${PATH_AMPLITUDE.toFixed(4)} + a_particle.y;
      gl_Position = vec4(x, y, 0.0, 1.0);
      gl_PointSize = a_particle.z;
      v_position = t;
      v_alpha = smoothstep(0.0, 0.05, t) * smoothstep(1.0, 0.95, t);
    }`;

  const PARTICLE_FRAG = `#version 300 es
    precision mediump float;
    in float v_position;
    in float v_alpha;
    uniform float u_alpha;
    out vec4 fragColor;
    void main() {
      vec2 c = gl_PointCoord * 2.0 - 1.0;
      float dist = dot(c, c);
      if (dist > 1.0) discard;
      float soft = 1.0 - smoothstep(0.5, 1.0, dist);
      vec3 cyan    = vec3(0.0, 0.898, 1.0);
      vec3 magenta = vec3(0.878, 0.251, 0.984);
      vec3 orange  = vec3(1.0, 0.569, 0.0);
      vec3 yellow  = vec3(1.0, 0.918, 0.0);
      vec3 col;
      if (v_position < 0.333) {
        col = mix(cyan, magenta, v_position / 0.333);
      } else if (v_position < 0.667) {
        col = mix(magenta, orange, (v_position - 0.333) / 0.334);
      } else {
        col = mix(orange, yellow, (v_position - 0.667) / 0.333);
      }
      fragColor = vec4(col, soft * v_alpha * u_alpha);
    }`;

  const LINE_VERT = `#version 300 es
    in vec2 a_position;
    void main() {
      gl_Position = vec4(a_position, 0.0, 1.0);
    }`;

  const LINE_FRAG = `#version 300 es
    precision mediump float;
    uniform vec4 u_color;
    out vec4 fragColor;
    void main() {
      fragColor = u_color;
    }`;

  // ── WebGL state ──────────────────────────────────────────────

  let gl: WebGL2RenderingContext | null = null;
  let particleProgram: WebGLProgram | null = null;
  let lineProgram: WebGLProgram | null = null;
  let particleBuffer: WebGLBuffer | null = null;
  let pathBuffer: WebGLBuffer | null = null;

  let particleAlphaLoc: WebGLUniformLocation | null = null;
  let lineColorLoc: WebGLUniformLocation | null = null;

  let frameCount = 0;
  let lastFpsTime = 0;
  let currentFps = $state(0);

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

  function buildPathVertices(ctx: WebGL2RenderingContext): void {
    const verts = new Float32Array(PATH_SEGMENTS * 2);
    for (let i = 0; i < PATH_SEGMENTS; i++) {
      const t = i / (PATH_SEGMENTS - 1);
      verts[i * 2] = t * 2 - 1;
      verts[i * 2 + 1] = Math.sin(t * TWO_PI) * PATH_AMPLITUDE;
    }
    pathBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, pathBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, verts, ctx.STATIC_DRAW);
  }

  function initWebGL(ctx: WebGL2RenderingContext): boolean {
    particleProgram = createProgram(ctx, PARTICLE_VERT, PARTICLE_FRAG);
    if (!particleProgram) return false;
    lineProgram = createProgram(ctx, LINE_VERT, LINE_FRAG);
    if (!lineProgram) return false;

    particleBuffer = ctx.createBuffer();
    ctx.bindBuffer(ctx.ARRAY_BUFFER, particleBuffer);
    ctx.bufferData(ctx.ARRAY_BUFFER, particleVerts.byteLength, ctx.DYNAMIC_DRAW);

    particleAlphaLoc = ctx.getUniformLocation(particleProgram, 'u_alpha');
    lineColorLoc = ctx.getUniformLocation(lineProgram, 'u_color');

    buildPathVertices(ctx);
    ctx.clearColor(0.075, 0.078, 0.085, 1.0);
    return true;
  }

  // ── Particle update ──────────────────────────────────────────

  // The flow is the signal: its speed is the level. Measured in time, not in
  // pictures (a display of 144 Hz moved it 2.4 times as fast as one of 60),
  // and without a signal nothing flows: the particles used to drift on at
  // 0.0005 a picture through silence, drawn sixty times a second (#539 B2).
  /** Part of the path a particle travels in one sixtieth of a second at full level. */
  const SPEED_AT_FULL = 0.015;
  const STEP_MS = 1000 / 60;
  /** Below this level (about -80 dBFS) nothing flows. */
  const SILENT_LEVEL = 1e-4;

  function updateParticles(audioLevel: number, elapsedMs: number): void {
    const baseVelocity = audioLevel * SPEED_AT_FULL * (elapsedMs / STEP_MS);
    const baseSize = 2.0 + audioLevel * 6.0;
    const count = Math.min(particleCount, MAX_PARTICLES);

    for (let i = 0; i < count; i++) {
      positions[i] += baseVelocity * speedFactors[i];
      if (positions[i] > 1.0) positions[i] -= 1.0;

      const idx = i * 3;
      particleVerts[idx] = positions[i];
      particleVerts[idx + 1] = yOffsets[i];
      particleVerts[idx + 2] = baseSize * (0.7 + speedFactors[i] * 0.5);
    }
  }

  // ── WebGL rendering ──────────────────────────────────────────

  function drawPath(ctx: WebGL2RenderingContext): void {
    ctx.useProgram(lineProgram);
    ctx.uniform4f(lineColorLoc, 0.3, 0.3, 0.35, 0.06);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, pathBuffer);
    const posLoc = ctx.getAttribLocation(lineProgram!, 'a_position');
    ctx.enableVertexAttribArray(posLoc);
    ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);
    ctx.drawArrays(ctx.LINE_STRIP, 0, PATH_SEGMENTS);
  }

  function drawParticles(ctx: WebGL2RenderingContext, alpha: number, sizeScale: number): void {
    ctx.useProgram(particleProgram);
    ctx.uniform1f(particleAlphaLoc, alpha);
    ctx.bindBuffer(ctx.ARRAY_BUFFER, particleBuffer);
    ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, particleVerts);
    const attrLoc = ctx.getAttribLocation(particleProgram!, 'a_particle');
    ctx.enableVertexAttribArray(attrLoc);
    ctx.vertexAttribPointer(attrLoc, 3, ctx.FLOAT, false, 0, 0);

    // Scale point sizes for glow pass
    if (sizeScale !== 1.0) {
      const count = Math.min(particleCount, MAX_PARTICLES);
      for (let i = 0; i < count; i++) {
        particleVerts[i * 3 + 2] *= sizeScale;
      }
      ctx.bufferSubData(ctx.ARRAY_BUFFER, 0, particleVerts);
      ctx.drawArrays(ctx.POINTS, 0, count);
      // Restore original sizes
      for (let i = 0; i < count; i++) {
        particleVerts[i * 3 + 2] /= sizeScale;
      }
    } else {
      ctx.drawArrays(ctx.POINTS, 0, Math.min(particleCount, MAX_PARTICLES));
    }
  }

  function renderWebGL(ctx: WebGL2RenderingContext): void {
    ctx.viewport(0, 0, ctx.canvas.width, ctx.canvas.height);
    ctx.clear(ctx.COLOR_BUFFER_BIT);
    ctx.enable(ctx.BLEND);

    // 1. Path guide line (normal blending)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE_MINUS_SRC_ALPHA);
    drawPath(ctx);

    // 2. Glow pass (additive blending, larger + dimmer)
    ctx.blendFunc(ctx.SRC_ALPHA, ctx.ONE);
    drawParticles(ctx, 0.15, 2.5);

    // 3. Core particles (additive)
    drawParticles(ctx, 0.85, 1.0);
  }

  // ── Canvas 2D fallback ───────────────────────────────────────

  function stageColor(t: number): string {
    const idx = Math.min(3, Math.floor(t * 4));
    const c = STAGE_COLORS[idx];
    return `rgb(${c[0]},${c[1]},${c[2]})`;
  }

  function renderCanvas2D(ctx: CanvasRenderingContext2D): void {
    const w = ctx.canvas.width;
    const h = ctx.canvas.height;
    const centerY = h / 2;
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#131316';
    ctx.fillRect(0, 0, w, h);

    // Path guide
    ctx.strokeStyle = 'rgba(77, 77, 89, 0.06)';
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let i = 0; i < PATH_SEGMENTS; i++) {
      const t = i / (PATH_SEGMENTS - 1);
      const x = t * w;
      const y = centerY - Math.sin(t * TWO_PI) * PATH_AMPLITUDE * h / 2;
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    }
    ctx.stroke();

    // Particles
    const count = Math.min(particleCount, MAX_PARTICLES);
    for (let i = 0; i < count; i++) {
      const t = positions[i];
      const x = t * w;
      const y = centerY - (Math.sin(t * TWO_PI) * PATH_AMPLITUDE + yOffsets[i]) * h / 2;
      const size = particleVerts[i * 3 + 2] || 3;
      ctx.fillStyle = stageColor(t);
      ctx.globalAlpha = 0.7;
      ctx.beginPath();
      ctx.arc(x, y, size / 2, 0, TWO_PI);
      ctx.fill();
    }
    ctx.globalAlpha = 1;
  }

  // ── Lifecycle ────────────────────────────────────────────────

  $effect(() => {
    if (!canvas) return;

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

    let lastStep = performance.now();
    // Silence drawn once: while it lasts, every further picture would be the same.
    let stillDrawn = false;

    function renderLoop(): void {
      const level = meteringStore.level;
      const audioLevel = (level[0] + level[1]) / 2;
      const now = performance.now();
      const silent = !(audioLevel >= SILENT_LEVEL);

      if (!(silent && stillDrawn)) {
        updateParticles(silent ? 0 : audioLevel, Math.min(now - lastStep, 100));

        if (gl && !fallback2D) {
          renderWebGL(gl);
        } else if (fallback2D) {
          const ctx2d = canvas!.getContext('2d');
          if (ctx2d) renderCanvas2D(ctx2d);
        }
        frameCount++;
        stillDrawn = silent;
      }
      lastStep = now;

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
      if (gl && particleProgram) gl.deleteProgram(particleProgram);
      if (gl && lineProgram) gl.deleteProgram(lineProgram);
      if (gl && particleBuffer) gl.deleteBuffer(particleBuffer);
      if (gl && pathBuffer) gl.deleteBuffer(pathBuffer);
      particleProgram = null;
      lineProgram = null;
      particleBuffer = null;
      pathBuffer = null;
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

<div class="signal-flow" bind:this={containerEl}>
  <canvas
    bind:this={canvas}
    aria-label="Signal Flow Visualization"
    data-testid="canvas-signal-flow"
  ></canvas>
  <div class="vignette"></div>
  <div class="floor-gradient"></div>
  <span class="title-badge">SIGNAL FLOW</span>
  <span class="fps-badge" data-testid="fps-signal-flow" data-test-text>{currentFps} fps</span>
  <div class="stage-labels">
    <span class="stage-label stage-osc">OSC</span>
    <span class="stage-label stage-filter">FILTER</span>
    <span class="stage-label stage-fx">FX</span>
    <span class="stage-label stage-output">OUTPUT</span>
  </div>
</div>

<style>
/* ══ SIGNALFLOW ════════════════════════════════════════════
 * WAS: WebGL Signal-Flow Visualisierung mit Partikeln
 * STIL: .signal-flow, canvas
 * FIXIERT: Panel-right Bereich. preserveDrawingBuffer:true PFLICHT!
 * BODY: Partikel-Animation (von Audio-Level)
 * ══════════════════════════════════════════════════════════ */
  .signal-flow {
    position: relative;
    width: 100%;
    height: 8rem;
    background: #131316;
    border-radius: 6px;
    border: 1px solid var(--bg-elevated);
    overflow: hidden;
    box-shadow:
      inset 0 2px 6px rgba(0, 0, 0, 0.7),
      0 0 24px rgba(0, 229, 255, 0.02),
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
      ellipse 80% 70% at 50% 50%,
      transparent 40%,
      rgba(0, 0, 0, 0.4) 100%
    );
  }

  .floor-gradient {
    position: absolute;
    inset: 0;
    pointer-events: none;
    background: linear-gradient(
      to bottom,
      transparent 40%,
      rgba(0, 0, 0, 0.15) 100%
    );
  }

  .title-badge {
    position: absolute;
    top: 0.375rem;
    left: 0.5rem;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--color-mod);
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

  .stage-labels {
    position: absolute;
    bottom: 0.375rem;
    left: 0;
    right: 0;
    display: flex;
    pointer-events: none;
  }

  .stage-label {
    flex: 1;
    text-align: center;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    opacity: 0.35;
  }

  .stage-osc { color: var(--color-osc); }
  .stage-filter { color: var(--color-filter); }
  .stage-fx { color: var(--color-fx); }
  .stage-output { color: var(--color-master); }
</style>
