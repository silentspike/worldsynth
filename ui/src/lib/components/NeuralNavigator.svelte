<script lang="ts">

  const LATENT_DIMS = 16;
  // The neural engine has no latent position to steer yet (#461). This pad
  // used to write into the vowel and the mix of the formant effect.
  const MAX_BOOKMARKS = 8;

  let canvas: HTMLCanvasElement | undefined = $state();
  let gl: WebGL2RenderingContext | null = $state(null);

  let dimX = $state(0);
  let dimY = $state(1);
  let posX = $state(0.5);
  let posY = $state(0.5);
  let bookmarks = $state<{ x: number; y: number; label: string }[]>([]);
  let dragging = $state(false);
  let animFrame = 0;

  const dimensions = Array.from({ length: LATENT_DIMS }, (_, i) => `Dim ${i}`);

  // ── Shaders ──────────────────────────────────────────────────

  const VERT = `#version 300 es
    in vec2 a_position;
    void main() {
      gl_Position = vec4(a_position, 0.0, 1.0);
      gl_PointSize = 12.0;
    }`;

  const GRID_FRAG = `#version 300 es
    precision mediump float;
    uniform vec2 u_resolution;
    out vec4 fragColor;
    void main() {
      vec2 uv = gl_FragCoord.xy / u_resolution;
      float gridX = step(0.995, fract(uv.x * 10.0)) + step(0.995, fract(uv.y * 10.0));
      float center = step(0.998, abs(uv.x - 0.5)) * 0.3 + step(0.998, abs(uv.y - 0.5)) * 0.3;
      float alpha = gridX * 0.06 + center;
      fragColor = vec4(1.0, 1.0, 1.0, alpha);
    }`;

  const POINT_FRAG = `#version 300 es
    precision mediump float;
    uniform vec3 u_color;
    uniform float u_alpha;
    uniform float u_glow;
    out vec4 fragColor;
    void main() {
      vec2 center = gl_PointCoord - 0.5;
      float dist = length(center);
      if (dist > 0.5) discard;
      float falloff = 1.0 - smoothstep(0.0, 0.5, dist);
      float glow = exp(-dist * u_glow * 6.0);
      fragColor = vec4(u_color, u_alpha * (falloff * 0.8 + glow * 0.6));
    }`;

  // ── WebGL Setup ────────────────────────────────────────────

  function initWebGL(): void {
    if (!canvas) return;
    gl = canvas.getContext('webgl2', { alpha: true, antialias: true, preserveDrawingBuffer: true });
    if (!gl) return;

    gl.enable(gl.BLEND);
    gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
  }

  function compileShader(source: string, type: number): WebGLShader | null {
    if (!gl) return null;
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
      gl.deleteShader(shader);
      return null;
    }
    return shader;
  }

  function createProgram(vertSrc: string, fragSrc: string): WebGLProgram | null {
    if (!gl) return null;
    const vert = compileShader(vertSrc, gl.VERTEX_SHADER);
    const frag = compileShader(fragSrc, gl.FRAGMENT_SHADER);
    if (!vert || !frag) return null;
    const prog = gl.createProgram();
    if (!prog) return null;
    gl.attachShader(prog, vert);
    gl.attachShader(prog, frag);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      gl.deleteProgram(prog);
      return null;
    }
    return prog;
  }

  // ── Rendering ──────────────────────────────────────────────

  let gridProgram: WebGLProgram | null = null;
  let pointProgram: WebGLProgram | null = null;
  let quadVAO: WebGLVertexArrayObject | null = null;
  let pointVAO: WebGLVertexArrayObject | null = null;
  let pointVBO: WebGLBuffer | null = null;

  function setupBuffers(): void {
    if (!gl) return;

    gridProgram = createProgram(VERT, GRID_FRAG);
    pointProgram = createProgram(VERT, POINT_FRAG);

    // Fullscreen quad for grid
    const quadVerts = new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]);
    quadVAO = gl.createVertexArray();
    gl.bindVertexArray(quadVAO);
    const quadBuf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, quadBuf);
    gl.bufferData(gl.ARRAY_BUFFER, quadVerts, gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

    // Point buffer (cursor + bookmarks)
    pointVAO = gl.createVertexArray();
    gl.bindVertexArray(pointVAO);
    pointVBO = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, pointVBO);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array((MAX_BOOKMARKS + 1) * 2), gl.DYNAMIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

    gl.bindVertexArray(null);
  }

  function render(): void {
    if (!gl || !canvas || !gridProgram || !pointProgram || !quadVAO || !pointVAO || !pointVBO) {
      animFrame = requestAnimationFrame(render);
      return;
    }

    const w = canvas.clientWidth;
    const h = canvas.clientHeight;
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
    }

    gl.viewport(0, 0, w, h);
    gl.clearColor(0.09, 0.09, 0.09, 1.0);
    gl.clear(gl.COLOR_BUFFER_BIT);

    // Draw grid
    gl.useProgram(gridProgram);
    gl.uniform2f(gl.getUniformLocation(gridProgram, 'u_resolution'), w, h);
    gl.bindVertexArray(quadVAO);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

    // Draw bookmarks
    if (bookmarks.length > 0) {
      const bmData = new Float32Array(bookmarks.length * 2);
      for (let i = 0; i < bookmarks.length; i++) {
        bmData[i * 2] = bookmarks[i].x * 2 - 1;
        bmData[i * 2 + 1] = bookmarks[i].y * 2 - 1;
      }
      gl.useProgram(pointProgram);
      gl.uniform3f(gl.getUniformLocation(pointProgram, 'u_color'), 0, 0.898, 1);
      gl.uniform1f(gl.getUniformLocation(pointProgram, 'u_alpha'), 0.5);
      gl.uniform1f(gl.getUniformLocation(pointProgram, 'u_glow'), 0.5);
      gl.bindVertexArray(pointVAO);
      gl.bindBuffer(gl.ARRAY_BUFFER, pointVBO);
      gl.bufferSubData(gl.ARRAY_BUFFER, 0, bmData);
      gl.drawArrays(gl.POINTS, 0, bookmarks.length);
    }

    // Draw cursor
    const cursorData = new Float32Array([posX * 2 - 1, posY * 2 - 1]);
    gl.useProgram(pointProgram);
    gl.uniform3f(gl.getUniformLocation(pointProgram, 'u_color'), 0, 0.898, 1);
    gl.uniform1f(gl.getUniformLocation(pointProgram, 'u_alpha'), 1.0);
    gl.uniform1f(gl.getUniformLocation(pointProgram, 'u_glow'), 1.0);
    gl.bindVertexArray(pointVAO);
    gl.bindBuffer(gl.ARRAY_BUFFER, pointVBO);
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, cursorData);
    gl.drawArrays(gl.POINTS, 0, 1);

    animFrame = requestAnimationFrame(render);
  }

  // ── Interaction ────────────────────────────────────────────

  function updateLatent(): void {
  }

  function onPointerDown(e: PointerEvent): void {
    dragging = true;
    (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    updatePosition(e);
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    updatePosition(e);
  }

  function onPointerUp(): void {
    dragging = false;
  }

  function updatePosition(e: PointerEvent): void {
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    posX = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
    posY = Math.max(0, Math.min(1, 1 - (e.clientY - rect.top) / rect.height));
    updateLatent();
  }

  // Bookmarks at visible buttons (#540): one was set with a shift click and
  // removed with a right click near it, which nobody sees.
  function addBookmark(): void {
    if (bookmarks.length >= MAX_BOOKMARKS) return;
    bookmarks = [...bookmarks, { x: posX, y: posY, label: `P${bookmarks.length + 1}` }];
  }

  function removeBookmark(index: number): void {
    bookmarks = bookmarks.filter((_, i) => i !== index);
  }

  // ── Lifecycle ──────────────────────────────────────────────

  $effect(() => {
    if (!canvas) return;
    initWebGL();
    setupBuffers();
    animFrame = requestAnimationFrame(render);
    return () => cancelAnimationFrame(animFrame);
  });
</script>

<div class="neural-nav" role="application" aria-label="Neural Latent Space Navigator">
  <div class="nav-header">
    <h3 class="nav-title">NEURAL</h3>
    <span class="not-connected" data-testid="label-neural-not-connected" data-test-text title="The neural engine has no model yet (#461): this pad steers nothing until it has one">not connected (#461)</span>
    <div class="dim-selectors">
      <select
        class="dim-select"
        aria-label="X Dimension"
        data-testid="select-neural-dim-x"
        bind:value={dimX}
      >
        {#each dimensions as dim, i}
          <option value={i}>{dim}</option>
        {/each}
      </select>
      <span class="dim-sep">/</span>
      <select
        class="dim-select"
        aria-label="Y Dimension"
        data-testid="select-neural-dim-y"
        bind:value={dimY}
      >
        {#each dimensions as dim, i}
          <option value={i}>{dim}</option>
        {/each}
      </select>
    </div>
    <span class="pos-readout">{(posX * 2 - 1).toFixed(2)} / {(posY * 2 - 1).toFixed(2)}</span>
  </div>

  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <canvas
    class="latent-canvas"
    bind:this={canvas}
    aria-label="Neural Latent Space"
    data-testid="canvas-neural"
    onpointerdown={onPointerDown}
    onpointermove={onPointerMove}
    onpointerup={onPointerUp}
  ></canvas>

  <div class="bookmark-bar">
    <button
      class="bookmark-btn"
      data-testid="btn-neural-bookmark-add"
      aria-label="Bookmark this position"
      disabled={bookmarks.length >= MAX_BOOKMARKS}
      onclick={addBookmark}
    >+ BOOKMARK</button>
    {#each bookmarks as bm, i}
      <span class="bookmark">
        <button
          class="bookmark-btn"
          data-testid="btn-neural-bookmark-{i}"
          aria-label="Load bookmark {bm.label}"
          onclick={() => { posX = bm.x; posY = bm.y; updateLatent(); }}
        >{bm.label}</button>
        <button
          class="bookmark-btn bookmark-remove"
          data-testid="btn-neural-bookmark-{i}-remove"
          aria-label="Remove bookmark {bm.label}"
          onclick={() => removeBookmark(i)}
        >&times;</button>
      </span>
    {/each}
  </div>
</div>

<style>
/* ══ NEURALNAVIGATOR ═══════════════════════════════════════
 * WAS: Neural Audio Synthese Navigator
 * STIL: .neural-nav, canvas
 * FIXIERT: Panel-right Bereich
 * BODY: Neural-Parameter
 * ══════════════════════════════════════════════════════════ */
  .neural-nav {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    display: flex;
    flex-direction: column;
    height: 100%;
    overflow: hidden;
  }

  .nav-header {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 4px 8px;
    flex-shrink: 0;
  }

  .nav-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-osc);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  .dim-selectors {
    display: flex;
    align-items: center;
    gap: 2px;
  }

  /* Its own look, as the other selects have: left to the system it was a
     light grey field in the dark panel. */
  .dim-select {
    appearance: none;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    height: 20px;
    padding: 1px 16px 1px 6px;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%23888'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 5px center;
  }

  .dim-select:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .dim-sep {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .pos-readout {
    margin-left: auto;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    letter-spacing: 0.05em;
  }

  .latent-canvas {
    flex: 1;
    width: 100%;
    min-height: 0;
    cursor: crosshair;
    touch-action: none;
  }

  .bookmark-bar {
    display: flex;
    gap: 2px;
    padding: 3px 8px;
    flex-shrink: 0;
    border-top: 1px solid var(--border-subtle);
  }

  .bookmark-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 2px;
    color: var(--color-osc);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 2px 6px;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .bookmark {
    display: inline-flex;
    gap: 1px;
  }

  .bookmark-remove {
    padding-left: 4px;
    padding-right: 4px;
  }

  .bookmark-btn:disabled {
    opacity: 0.4;
    cursor: not-allowed;
  }

  .bookmark-btn:hover {
    border-color: var(--color-osc);
    box-shadow: 0 0 4px color-mix(in srgb, var(--color-osc) 30%, transparent);
  }

  .bookmark-btn:focus-visible {
    outline: 1px solid var(--color-osc);
  }
  /* Not connected yet (#461): the panel stays visible and says so. */
  .not-connected {
    font-size: 0.625rem;
    color: var(--text-dim);
    font-style: italic;
  }
</style>
