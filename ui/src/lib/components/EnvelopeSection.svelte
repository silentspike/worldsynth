<script lang="ts">
  import { P } from '$lib/params/engine';
  import { untrack } from 'svelte';
  import Knob from './Knob.svelte';
  import ModEnvelopeView from './ModEnvelopeView.svelte';

  // The three envelopes of a voice (#541): the amp envelope, the filter
  // envelope and the mod envelope (a source of the matrix).
  const KINDS = [
    { id: 'amp', label: 'AMP', title: 'Amp envelope: the level of every voice' },
    { id: 'flt', label: 'FLT', title: 'Filter envelope: moves the cutoff of filter 1 by its amount' },
    { id: 'mod', label: 'MOD', title: 'Mod envelope: a source of the matrix (Mod Env)' },
  ] as const;
  import { paramStore } from '$lib/stores/params.svelte';
  import { layerStore, LAYER_COUNT, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { pointIn } from '$lib/utils/drawing';
  import { view } from '$lib/stores/view.svelte';

  // Per-layer ADSR state
  interface EnvState {
    attack: number;
    decay: number;
    sustain: number;
    release: number;
  }

  let allEnvelopes = $state<EnvState[]>(
    // From the parameter store, so that graph and handles show the envelope
    // of the engine and not this default.
    Array.from({ length: LAYER_COUNT }, (_, layer) => ({
      attack: paramStore.storedIn(layer, P.env_attack, 0.01),
      decay: paramStore.storedIn(layer, P.env_decay, 0.3),
      sustain: paramStore.storedIn(layer, P.env_sustain, 0.7),
      release: paramStore.storedIn(layer, P.env_release, 0.5),
    })),
  );

  let layerOffset = $derived(layerStore.active * LAYER_STRIDE);

  let attack = $state(allEnvelopes[layerStore.active].attack);
  let decay = $state(allEnvelopes[layerStore.active].decay);
  let sustain = $state(allEnvelopes[layerStore.active].sustain);
  let releaseTime = $state(allEnvelopes[layerStore.active].release);

  // Layer switch → load values (tracks only layerStore.active)
  $effect(() => {
    const li = layerStore.active;
    untrack(() => {
      const env = allEnvelopes[li];
      attack = env.attack;
      decay = env.decay;
      sustain = env.sustain;
      releaseTime = env.release;
    });
  });

  // Value change → save to per-layer state (tracks only local values)
  $effect(() => {
    const a = attack;
    const d = decay;
    const s = sustain;
    const r = releaseTime;
    untrack(() => {
      const li = layerStore.active;
      allEnvelopes[li] = { attack: a, decay: d, sustain: s, release: r };
    });
  });

  let dragging: string | null = $state(null);
  let svgEl: SVGSVGElement | undefined = $state();

  // The drawing has the shape of its field (250 x 69 px in the layout): at
  // 300 x 120 it was fitted in with empty sides, and a drag was read against
  // the whole field, beside the handle.
  const W = 300;
  const H = 83;
  const PAD = 10;
  const INNER_W = W - 2 * PAD;
  const INNER_H = H - 2 * PAD;

  // Each time has a quarter of the width, on a scale that shows short times
  // (as the knobs turn): 10 ms a tenth of its quarter, 100 ms a third, 1 s
  // two thirds. On a straight scale to 10 s an attack of 10 ms and a decay
  // of 100 ms were a hair's breadth, and the curve stood in a seventh of
  // its field.
  const SEGMENT_W = INNER_W * 0.25;
  const MAX_TIME_S = 10;
  const TIME_KNEE_S = 0.01;
  const TIME_SPAN = Math.log(1 + MAX_TIME_S / TIME_KNEE_S);
  function timeToWidth(t: number): number {
    return (Math.log(1 + Math.max(0, t) / TIME_KNEE_S) / TIME_SPAN) * SEGMENT_W;
  }
  function widthToTime(w: number): number {
    const share = Math.max(0, Math.min(1, w / SEGMENT_W));
    return Math.max(0.001, Math.min(MAX_TIME_S, TIME_KNEE_S * (Math.exp(share * TIME_SPAN) - 1)));
  }

  const attackX = $derived(PAD + timeToWidth(attack));
  const decayX = $derived(attackX + timeToWidth(decay));
  const sustainY = $derived(PAD + (1 - sustain) * INNER_H);
  const sustainEndX = $derived(decayX + SEGMENT_W);
  const releaseX = $derived(sustainEndX + timeToWidth(releaseTime));

  // Exponential bezier control points
  const attackPath = $derived(
    `M ${PAD},${H - PAD} C ${PAD + (attackX - PAD) * 0.1},${H - PAD} ${attackX - (attackX - PAD) * 0.1},${PAD} ${attackX},${PAD}`,
  );

  const decayPath = $derived(
    `C ${attackX},${PAD + (sustainY - PAD) * 0.1} ${decayX - (decayX - attackX) * 0.1},${sustainY} ${decayX},${sustainY}`,
  );

  const sustainPath = $derived(
    `L ${sustainEndX},${sustainY}`,
  );

  const releasePath = $derived(
    `C ${sustainEndX + (releaseX - sustainEndX) * 0.1},${sustainY} ${releaseX - (releaseX - sustainEndX) * 0.1},${H - PAD} ${releaseX},${H - PAD}`,
  );

  const fullPath = $derived(`${attackPath} ${decayPath} ${sustainPath} ${releasePath}`);

  const fillPath = $derived(`${fullPath} L ${releaseX},${H - PAD} L ${PAD},${H - PAD} Z`);

  // A handle from the keyboard: they took the focus (role slider, tabindex
  // 0) and then did nothing (#539 A21). Left and right move the time by a
  // fortieth of its scale (with shift a tenth of that), up and down the
  // sustain level by 0.02 (0.005).
  function onHandleKey(handle: 'attack' | 'decay' | 'sustain' | 'release', e: KeyboardEvent): void {
    const along = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0;
    const up = e.key === 'ArrowUp' ? 1 : e.key === 'ArrowDown' ? -1 : 0;
    if (along === 0 && up === 0) return;
    e.preventDefault();
    const fine = e.shiftKey ? 0.1 : 1;
    const timeStep = (SEGMENT_W / 40) * fine;
    const levelStep = 0.02 * (e.shiftKey ? 0.25 : 1);
    const moved = (t: number, dir: number) => widthToTime(timeToWidth(t) + dir * timeStep);
    if (handle === 'sustain' || (handle === 'decay' && up !== 0)) {
      const dir = up !== 0 ? up : along;
      sustain = Math.max(0, Math.min(1, sustain + dir * levelStep));
      paramStore.send(P.env_sustain + layerOffset, sustain);
      return;
    }
    const dir = along !== 0 ? along : up;
    if (handle === 'attack') {
      attack = moved(attack, dir);
      paramStore.send(P.env_attack + layerOffset, attack);
    } else if (handle === 'decay') {
      decay = moved(decay, dir);
      paramStore.send(P.env_decay + layerOffset, decay);
    } else {
      releaseTime = moved(releaseTime, dir);
      paramStore.send(P.env_release + layerOffset, releaseTime);
    }
  }

  function onPointerDown(handle: string, e: PointerEvent): void {
    dragging = handle;
    (e.target as Element).setPointerCapture(e.pointerId);
  }

  function onPointerMove(e: PointerEvent): void {
    if (!dragging) return;
    const pt = pointIn(svgEl, e);

    if (dragging === 'attack') {
      const t = widthToTime(pt.x - PAD);
      attack = t;
      paramStore.send(P.env_attack + layerOffset, attack);
    } else if (dragging === 'decay') {
      const t = widthToTime(pt.x - attackX);
      decay = t;
      const s = Math.max(0, Math.min(1, 1 - (pt.y - PAD) / INNER_H));
      sustain = s;
      paramStore.send(P.env_decay + layerOffset, decay);
      paramStore.send(P.env_sustain + layerOffset, sustain);
    } else if (dragging === 'sustain') {
      const s = Math.max(0, Math.min(1, 1 - (pt.y - PAD) / INNER_H));
      sustain = s;
      paramStore.send(P.env_sustain + layerOffset, sustain);
    } else if (dragging === 'release') {
      const t = widthToTime(pt.x - sustainEndX);
      releaseTime = t;
      paramStore.send(P.env_release + layerOffset, releaseTime);
    }
  }

  function onPointerUp(): void {
    dragging = null;
  }
</script>

<section class="envelope-section" aria-label="Envelope">
  <div class="env-header">
    <h3 class="section-title">ENVELOPE</h3>
    <div class="env-tabs" role="tablist" aria-label="Envelope">
      {#each KINDS as k}
        <button
          class="env-tab"
          class:active={view.envelope === k.id}
          role="tab"
          aria-selected={view.envelope === k.id}
          aria-label="Envelope {k.label}"
          data-testid="tab-env-{k.id}"
          title={k.title}
          onclick={() => view.envelope = k.id}
        >{k.label}</button>
      {/each}
    </div>
  </div>

  {#if view.envelope === 'amp'}

  <!-- svelte-ignore a11y_no_static_element_interactions -->
  <svg
    bind:this={svgEl}
    viewBox="0 0 {W} {H}"
    class="adsr-curve"
    aria-label="ADSR Envelope Curve"
    onpointermove={onPointerMove}
    onpointerup={onPointerUp}
  >
    <!-- Fill -->
    <path d={fillPath} fill="rgba(105, 240, 174, 0.06)" />

    <!-- Stroke -->
    <path d={fullPath} fill="none" stroke="var(--color-mod)" stroke-width="1.5" stroke-linecap="round" />

    <!-- Drag handles -->
    <circle
      cx={attackX} cy={PAD} r="4"
      class="handle"
      data-testid="handle-env-attack"
      data-param-id={P.env_attack + layerOffset}
      tabindex="0"
      role="slider"
      aria-label="Attack Time"
      aria-valuemin={0.001}
      aria-valuemax={10}
      aria-valuenow={attack}
      onpointerdown={(e) => onPointerDown('attack', e)}
      onkeydown={(e) => onHandleKey('attack', e)}
    />
    <circle
      cx={decayX} cy={sustainY} r="4"
      class="handle"
      data-testid="handle-env-decay"
      data-param-id="{P.env_decay + layerOffset} {P.env_sustain + layerOffset}" data-shown="{decay} {sustain}"
      tabindex="0"
      role="slider"
      aria-label="Decay Time and Sustain Level"
      aria-valuemin={0}
      aria-valuemax={1}
      aria-valuenow={sustain}
      onpointerdown={(e) => onPointerDown('decay', e)}
      onkeydown={(e) => onHandleKey('decay', e)}
    />
    <circle
      cx={(decayX + sustainEndX) / 2} cy={sustainY} r="4"
      class="handle"
      data-testid="handle-env-sustain"
      data-param-id={P.env_sustain + layerOffset}
      tabindex="0"
      role="slider"
      aria-label="Sustain Level"
      aria-valuemin={0}
      aria-valuemax={1}
      aria-valuenow={sustain}
      onpointerdown={(e) => onPointerDown('sustain', e)}
      onkeydown={(e) => onHandleKey('sustain', e)}
    />
    <circle
      cx={releaseX} cy={H - PAD} r="4"
      class="handle"
      data-testid="handle-env-release"
      data-param-id={P.env_release + layerOffset}
      tabindex="0"
      role="slider"
      aria-label="Release Time"
      aria-valuemin={0.001}
      aria-valuemax={10}
      aria-valuenow={releaseTime}
      onpointerdown={(e) => onPointerDown('release', e)}
      onkeydown={(e) => onHandleKey('release', e)}
    />
  </svg>

  <div class="knob-row">
    <Knob label="Env Attack" displayLabel="Attack" paramId={P.env_attack + layerOffset} min={0.001} max={10} scale="log" bind:value={attack} unit="s" color="var(--color-mod)" defaultValue={0.01} />
    <Knob label="Env Decay" displayLabel="Decay" paramId={P.env_decay + layerOffset} min={0.001} max={10} scale="log" bind:value={decay} unit="s" color="var(--color-mod)" defaultValue={0.3} />
    <Knob label="Env Sustain" displayLabel="Sustain" paramId={P.env_sustain + layerOffset} min={0} max={1} bind:value={sustain} color="var(--color-mod)" defaultValue={0.7} />
    <Knob label="Env Release" displayLabel="Release" paramId={P.env_release + layerOffset} min={0.001} max={10} scale="log" bind:value={releaseTime} unit="s" color="var(--color-mod)" defaultValue={0.5} />
    <Knob label="Env Key Follow" displayLabel="KeyFol" paramId={P.env_key_follow + layerOffset} min={0} max={1} value={paramStore.stored(P.env_key_follow + layerOffset, 0)} color="var(--color-mod)" defaultValue={0} hint="higher keys decay and release faster, in all three envelopes" />
  </div>
  {:else}
    <ModEnvelopeView kind={view.envelope} />
  {/if}
</section>

<style>
/* ══ ENVELOPESECTION ═══════════════════════════════════════
 * WAS: ADSR Envelope Editor mit SVG-Kurve + 5 Knobs
 * STIL: .envelope-section, .env-canvas
 * FIXIERT: Box-Größe (270px von parent), Knob-Reihe
 * BODY: ADSR-Werte, Kurven-Form
 * ══════════════════════════════════════════════════════════ */
  .envelope-section {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.5rem;
    display: flex;
    flex-direction: column;
    gap: 0.375rem;
    box-shadow: var(--panel-shadow);
  }

  .section-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-mod);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  .env-header {
    display: flex;
    align-items: center;
    gap: 0.5rem;
  }

  .env-tabs {
    display: flex;
    gap: 1px;
  }

  .env-tab {
    height: 16px;
    padding: 0 6px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
  }

  .env-tab.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 35%, transparent);
  }

  .env-tab:focus-visible {
    outline: 1px solid var(--color-mod);
  }

  .adsr-curve {
    width: 100%;
    height: 4.5rem;
    border-radius: 4px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
  }

  .handle {
    fill: var(--color-mod);
    stroke: var(--viz-bg);
    stroke-width: 2;
    cursor: grab;
    transition: r 0.1s;
    filter: drop-shadow(0 0 4px color-mix(in srgb, var(--color-mod) 50%, transparent));
  }

  .handle:hover {
    r: 7;
  }

  .handle:active {
    cursor: grabbing;
    r: 7;
  }

  .knob-row {
    display: flex;
    gap: 0.125rem;
    justify-content: center;
  }
</style>
