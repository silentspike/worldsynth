<script lang="ts">
  import { meteringStore } from '$lib/stores/params.svelte';
  const VERT_SRC = `#version 300 es
    in vec2 a_position;
    in float a_size;
    in vec3 a_color;
    out vec3 v_color;
    out float v_alpha;
    void main() {
      vec2 clip = a_position * 2.0 - 1.0;
      clip.y = -clip.y;
      gl_Position = vec4(clip, 0.0, 1.0);
      gl_PointSize = a_size;
      v_color = a_color;
      v_alpha = clamp(a_size / 12.0, 0.3, 1.0);
    }`;

  const FRAG_SRC = `#version 300 es
    precision mediump float;
    in vec3 v_color;
    in float v_alpha;
    out vec4 fragColor;
    void main() {
      vec2 cxy = 2.0 * gl_PointCoord - 1.0;
      float r = dot(cxy, cxy);
      if (r > 1.0) discard;
      float soft = 1.0 - smoothstep(0.4, 1.0, r);
      fragColor = vec4(v_color, v_alpha * soft);
    }`;

  const GRID_VERT = `#version 300 es
    in vec2 a_position;
    void main() {
      gl_Position = vec4(a_position, 0.0, 1.0);
    }`;

  const GRID_FRAG = `#version 300 es
    precision mediump float;
    uniform vec4 u_color;
    out vec4 fragColor;
    void main() {
      fragColor = u_color;
    }`;

  const MAX_GRAINS = 512;
  const FLOATS_PER_GRAIN = 6; // x, y, size, r, g, b

  let canvas: HTMLCanvasElement | undefined = $state();
  let currentFps = $state(0);

  // Pan color mapping: -1=blue, 0=white, +1=red
  function panToColor(pan: number): [number, number, number] {
    if (pan < 0) {
      const t = -pan;
      return [
        (1 - t) * 1.0 + t * 0.31,
        (1 - t) * 1.0 + t * 0.55,
        1.0,
      ];
    } else {
      const t = pan;
      return [
        1.0,
        (1 - t) * 1.0 + t * 0.39,
        (1 - t) * 1.0 + t * 0.31,
      ];
    }
  }

  function createShader(gl: WebGL2RenderingContext, type: number, source: string): WebGLShader | null {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
      console.error('Shader compile error:', gl.getShaderInfoLog(shader));
      gl.deleteShader(shader);
      return null;
    }
    return shader;
  }

  function createProgram(gl: WebGL2RenderingContext, vs: string, fs: string): WebGLProgram | null {
    const vert = createShader(gl, gl.VERTEX_SHADER, vs);
    const frag = createShader(gl, gl.FRAGMENT_SHADER, fs);
    if (!vert || !frag) return null;
    const prog = gl.createProgram();
    if (!prog) return null;
    gl.attachShader(prog, vert);
    gl.attachShader(prog, frag);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      console.error('Program link error:', gl.getProgramInfoLog(prog));
      gl.deleteProgram(prog);
      return null;
    }
    return prog;
  }

  // The grains the engine plays (#540): it drew made-up ones, sine
  // functions of time and of their number, with or without a note.
  // x: where in the source a grain reads (time), y: its pitch (two octaves
  // up at the top, two down at the bottom), size: the level of its window,
  // colour: its pan.
  const OCTAVES_SHOWN = 2;
  let grainCount = $state(0);

  function grainVertices(grains: Float32Array | undefined): Float32Array {
    const count = grains ? Math.min(MAX_GRAINS, Math.floor(grains.length / 4)) : 0;
    const data = new Float32Array(count * FLOATS_PER_GRAIN);
    for (let i = 0; i < count; i++) {
      const g = i * 4;
      const position = grains![g];
      const octaves = grains![g + 1];
      const pan = grains![g + 2];
      const level = grains![g + 3];
      const o = i * FLOATS_PER_GRAIN;
      data[o] = Math.max(0, Math.min(1, position));
      data[o + 1] = 0.5 - Math.max(-1, Math.min(1, octaves / OCTAVES_SHOWN)) * 0.45;
      data[o + 2] = 2 + Math.max(0, Math.min(1, level)) * 12;
      const [r, g2, b] = panToColor(Math.max(-1, Math.min(1, pan)));
      data[o + 3] = r;
      data[o + 4] = g2;
      data[o + 5] = b;
    }
    return data;
  }

  $effect(() => {
    if (!canvas) return;

    const gl = canvas.getContext('webgl2', { preserveDrawingBuffer: true });
    if (!gl) return;

    // Grain program
    const grainProg = createProgram(gl, VERT_SRC, FRAG_SRC);
    const gridProg = createProgram(gl, GRID_VERT, GRID_FRAG);
    if (!grainProg || !gridProg) return;

    // Grain attributes
    const aPos = gl.getAttribLocation(grainProg, 'a_position');
    const aSize = gl.getAttribLocation(grainProg, 'a_size');
    const aColor = gl.getAttribLocation(grainProg, 'a_color');

    // Grid uniform
    const uGridColor = gl.getUniformLocation(gridProg, 'u_color');
    const aGridPos = gl.getAttribLocation(gridProg, 'a_position');

    // Grain buffer
    const grainBuf = gl.createBuffer();

    // Grid buffer
    const gridVerts: number[] = [];
    // Vertical lines
    for (let i = 0; i <= 8; i++) {
      const x = (i / 8) * 2 - 1;
      gridVerts.push(x, -1, x, 1);
    }
    // Horizontal lines
    for (let i = 0; i <= 4; i++) {
      const y = (i / 4) * 2 - 1;
      gridVerts.push(-1, y, 1, y);
    }
    const gridBuf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, gridBuf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(gridVerts), gl.STATIC_DRAW);

    let rafId: number;
    let frameCount = 0;
    let lastFpsTime = performance.now();
    // Drawn when a picture of the grains has arrived (60 a second while they move), and once
    // more when they are gone: not at every display refresh (#539 B2).
    let lastGrains: Float32Array | undefined | null = null;

    function render(): void {
      const now = performance.now();
      const grains = meteringStore.grains;
      if (grains === lastGrains) {
        rafId = requestAnimationFrame(render);
        if (now - lastFpsTime >= 1000) {
          currentFps = Math.round(frameCount * 1000 / (now - lastFpsTime));
          frameCount = 0;
          lastFpsTime = now;
        }
        return;
      }
      lastGrains = grains;
      const grainData = grainVertices(grains);
      const shown = grainData.length / FLOATS_PER_GRAIN;
      grainCount = shown;

      gl!.viewport(0, 0, canvas!.width, canvas!.height);
      gl!.clearColor(0.075, 0.075, 0.086, 1);
      gl!.clear(gl!.COLOR_BUFFER_BIT);

      // Grid
      gl!.useProgram(gridProg!);
      gl!.bindBuffer(gl!.ARRAY_BUFFER, gridBuf!);
      gl!.enableVertexAttribArray(aGridPos);
      gl!.vertexAttribPointer(aGridPos, 2, gl!.FLOAT, false, 0, 0);
      gl!.uniform4f(uGridColor!, 0, 0.9, 1, 0.04);
      gl!.drawArrays(gl!.LINES, 0, gridVerts.length / 2);

      // Grains
      gl!.useProgram(grainProg!);
      gl!.bindBuffer(gl!.ARRAY_BUFFER, grainBuf!);
      gl!.bufferData(gl!.ARRAY_BUFFER, grainData, gl!.DYNAMIC_DRAW);

      const stride = FLOATS_PER_GRAIN * 4;
      gl!.enableVertexAttribArray(aPos);
      gl!.vertexAttribPointer(aPos, 2, gl!.FLOAT, false, stride, 0);
      gl!.enableVertexAttribArray(aSize);
      gl!.vertexAttribPointer(aSize, 1, gl!.FLOAT, false, stride, 8);
      gl!.enableVertexAttribArray(aColor);
      gl!.vertexAttribPointer(aColor, 3, gl!.FLOAT, false, stride, 12);

      gl!.enable(gl!.BLEND);
      gl!.blendFunc(gl!.SRC_ALPHA, gl!.ONE);
      if (shown > 0) gl!.drawArrays(gl!.POINTS, 0, shown);
      gl!.disable(gl!.BLEND);

      // FPS
      frameCount++;
      if (now - lastFpsTime >= 1000) {
        currentFps = Math.round(frameCount * 1000 / (now - lastFpsTime));
        frameCount = 0;
        lastFpsTime = now;
      }

      rafId = requestAnimationFrame(render);
    }

    rafId = requestAnimationFrame(render);
    return () => cancelAnimationFrame(rafId);
  });
</script>

<section class="grain-cloud" aria-label="Grain Cloud Visualizer">
  <div class="gc-header">
    <h3 class="section-title" data-section="osc">GRAIN CLOUD</h3>
    <!-- What the axes are, beside the title: over the cloud the two labels
         lay under grains and lines. -->
    <span class="axes-note">pitch ↑ &nbsp;time →</span>
    <span class="grain-count" data-testid="label-grain-count" data-test-text>{grainCount} grains</span>
    <span class="fps-badge" data-testid="fps-grain-cloud" data-test-text>{currentFps} fps</span>
  </div>
  <div class="gc-body">
    <canvas
      bind:this={canvas}
      width={1096}
      height={400}
      aria-label="Grain Cloud Particle Display"
      data-testid="canvas-grain-cloud"
    ></canvas>
    <div class="pan-legend">
      <span class="legend-l">L</span>
      <div class="legend-bar"></div>
      <span class="legend-r">R</span>
    </div>
  </div>
</section>

<style>
/* ══ GRAINCLOUD ════════════════════════════════════════════
 * WAS: Granular-Synthese WebGL Visualisierung
 * STIL: .grain-section, canvas
 * FIXIERT: Canvas-Größe
 * BODY: Grain-Parameter
 * ══════════════════════════════════════════════════════════ */
  .grain-cloud {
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
    container-type: inline-size;
  }

  .gc-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    white-space: nowrap;
  }

  /* Beside the scope and the FM matrix: two short lines, and the cloud keeps the rest. */
  @container (max-width: 220px) {
    .gc-header {
      flex-wrap: wrap;
      line-height: 1.2;
    }

    .gc-header .axes-note {
      order: 1;
      margin-left: 0;
    }

    .gc-header .fps-badge {
      order: 2;
    }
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

  .grain-count {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-secondary);
    margin-left: auto;
  }

  .fps-badge {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .gc-body {
    flex: 1;
    position: relative;
    border-radius: 4px;
    overflow: hidden;
    border: 1px solid var(--border-subtle);
    min-height: 0;
  }

  .gc-body canvas {
    display: block;
    width: 100%;
    height: 100%;
  }

  .axes-note {
    margin-right: auto;
    margin-left: 0.75rem;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .pan-legend {
    position: absolute;
    top: 4px;
    right: 8px;
    display: flex;
    align-items: center;
    gap: 4px;
    pointer-events: none;
  }

  .legend-l, .legend-r {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
  }

  .legend-l { color: rgb(80, 140, 255); }
  .legend-r { color: rgb(255, 100, 80); }

  .legend-bar {
    width: 40px;
    height: 4px;
    border-radius: 2px;
    background: linear-gradient(to right, rgb(80, 140, 255), white, rgb(255, 100, 80));
    opacity: 0.6;
  }
</style>
