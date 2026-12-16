<script lang="ts">
  /**
   * The step sequencer of the layer shown (#540, #29): the eight patterns the
   * engine plays (sequencer.zig), its eight parameters (344 to 351) and the
   * step that plays (mod_positions). A step is a note trig, a lock trig or
   * off; it has its note, velocity, length, chance, condition, micro-timing,
   * ratchets, slide and parameter locks.
   */
  import { paramStore } from '$lib/stores/params.svelte';
  import { layerStore, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { onUserChange } from '$lib/stores/changes';
  import { P, SHARED_PARAMS } from '$lib/params/engine';
  import {
    modShapesStore,
    emptyStep,
    CONDITIONS,
    COND_RATIO,
    COND_NOT_RATIO,
    SEQ_PATTERNS,
    SEQ_MAX_STEPS,
    SEQ_MAX_LOCKS,
    TRIG_OFF,
    TRIG_NOTE,
    TRIG_LOCK,
    type SeqPattern,
    type SeqStep,
  } from '$lib/stores/mod-shapes.svelte';
  import ScrubField from './ScrubField.svelte';
  import { view } from '$lib/stores/view.svelte';

  const PATTERN_NAMES = ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'] as const;
  const QUICK_LENGTHS = [16, 32, 64] as const;
  /** sequencer.RATE_BEATS, by name. */
  const RATES = ['1/32', '1/16T', '1/16', '1/8T', '1/8', '1/4T', '1/4', '1/2', '1/1'];
  const TRIG_NAMES = ['Off', 'Note', 'Lock'];

  let layer = $derived(layerStore.active);
  const id = (p: number) => p + layer * LAYER_STRIDE;
  let seqOn = $derived(paramStore.stored(id(P.seq_on), 0) >= 0.5);
  let always = $derived(paramStore.stored(id(P.seq_play), 0) >= 0.5);
  let rate = $derived(Math.round(paramStore.stored(id(P.seq_rate), 2)));
  let swing = $derived(paramStore.stored(id(P.seq_swing), 0));
  let current = $derived(Math.round(paramStore.stored(id(P.seq_pattern), 0)));
  let fill = $derived(paramStore.stored(id(P.seq_fill), 0) >= 0.5);
  let slideTime = $derived(paramStore.stored(id(P.seq_slide_time), 0.05));
  let gate = $derived(paramStore.stored(id(P.seq_gate), 1));

  let pattern = $derived(modShapesStore.pattern(layer, current));
  let position = $derived(modShapesStore.seqPosition(layer));
  let playingStep = $derived(position.pattern === current ? position.step : -1);

  $effect(() => {
    if (view.seqStep >= pattern.length) view.seqStep = pattern.length - 1;
  });
  let step = $derived<SeqStep>(pattern.steps[view.seqStep] ?? emptyStep());
  let stepLocks = $derived(pattern.locks.filter((l) => l.step === view.seqStep));

  // ── Names of the parameters a lock can hold ─────────────────────
  const NAMES = new Map<number, string>(Object.entries(P).map(([name, n]) => [n as number, name.replace(/_/g, ' ')]));
  const SHARED = new Set<number>(SHARED_PARAMS);
  const SEQ_OWN = new Set<number>([P.seq_on, P.seq_play, P.seq_rate, P.seq_swing, P.seq_pattern, P.seq_fill, P.seq_slide_time, P.seq_gate]);

  /** The parameter of the layer this window changed last: what +LOCK takes. */
  let lastTouched = $state<number | null>(null);
  $effect(() =>
    onUserChange((n) => {
      const within = n % LAYER_STRIDE;
      if (SHARED.has(within) || SEQ_OWN.has(within)) return;
      if (Math.floor(n / LAYER_STRIDE) !== layerStore.active) return;
      lastTouched = within;
    }),
  );

  // ── Editing ──────────────────────────────────────────────────────

  function copy(): SeqPattern {
    return {
      length: pattern.length,
      next: pattern.next,
      steps: pattern.steps.map((s) => ({ ...s })),
      locks: pattern.locks.map((l) => ({ ...l })),
    };
  }

  function commit(p: SeqPattern, now = true): void {
    modShapesStore.setPattern(layer, current, p, now);
  }

  function editStep(i: number, change: Partial<SeqStep>, now = true): void {
    const p = copy();
    p.steps[i] = { ...p.steps[i], ...change };
    if (!now) modShapesStore.beginEdit(modShapesStore.patternKey(layer, current));
    commit(p, now);
  }

  function endEdit(): void {
    modShapesStore.endEdit(modShapesStore.patternKey(layer, current));
  }

  /** A click: a note where there was none, none where there was one (a lock trig keeps its locks as a note). */
  function toggle(i: number): void {
    const s = pattern.steps[i];
    editStep(i, { trig: s.trig === TRIG_NOTE ? TRIG_OFF : TRIG_NOTE });
  }

  function setLength(n: number): void {
    const p = copy();
    p.length = Math.max(1, Math.min(SEQ_MAX_STEPS, Math.round(n)));
    commit(p);
  }

  function setNext(next: number): void {
    const p = copy();
    p.next = next;
    commit(p);
  }

  function addLock(): void {
    if (lastTouched === null) return;
    const param = lastTouched;
    const value = paramStore.stored(id(param), 0);
    const p = copy();
    const at = p.locks.findIndex((l) => l.step === view.seqStep && l.param === param);
    if (at >= 0) p.locks[at].value = value;
    else if (p.locks.length < SEQ_MAX_LOCKS) p.locks.push({ step: view.seqStep, param, value });
    // A step with locks and no note is a lock trig.
    if (p.steps[view.seqStep].trig === TRIG_OFF) p.steps[view.seqStep].trig = TRIG_LOCK;
    commit(p);
  }

  function removeLock(param: number): void {
    const p = copy();
    p.locks = p.locks.filter((l) => !(l.step === view.seqStep && l.param === param));
    commit(p);
  }

  function clearPattern(): void {
    const p = copy();
    p.steps = p.steps.map(() => emptyStep());
    p.locks = [];
    commit(p);
  }

  /** The pattern into the next one (A into B …), for a variation of it. */
  function copyToNext(): void {
    const target = (current + 1) % SEQ_PATTERNS;
    const p = copy();
    p.next = -1;
    modShapesStore.setPattern(layer, target, p, true);
  }

  // A drag on a step with a note: its velocity. A click (also the
  // keyboard's and the harness's) turns the step on or off.
  let dragVel: { i: number; y: number; v: number; moved: boolean } | null = null;
  let afterDrag = false;

  function onStepDown(i: number, e: PointerEvent): void {
    view.seqStep = i;
    if (e.button !== 0 || pattern.steps[i].trig === TRIG_OFF) return;
    dragVel = { i, y: e.clientY, v: pattern.steps[i].velocity, moved: false };
    try {
      (e.currentTarget as Element).setPointerCapture(e.pointerId);
    } catch {
      // A synthetic event has no pointer to capture.
    }
  }

  function onStepMove(e: PointerEvent): void {
    if (!dragVel) return;
    if (Math.abs(e.clientY - dragVel.y) > 2) dragVel.moved = true;
    if (!dragVel.moved) return;
    const v = Math.round(Math.max(1, Math.min(127, dragVel.v + (dragVel.y - e.clientY) * 1.5)));
    if (v !== pattern.steps[dragVel.i].velocity) editStep(dragVel.i, { velocity: v }, false);
  }

  function onStepUp(): void {
    if (!dragVel) return;
    afterDrag = dragVel.moved;
    dragVel = null;
    endEdit();
  }

  function onStepClick(i: number): void {
    view.seqStep = i;
    // The click that ends a drag of the velocity is not one.
    if (afterDrag) {
      afterDrag = false;
      return;
    }
    toggle(i);
  }

  function onGridKeyDown(e: KeyboardEvent): void {
    const s = pattern.steps[view.seqStep];
    switch (e.key) {
      case 'ArrowLeft':
        view.seqStep = Math.max(0, view.seqStep - 1);
        break;
      case 'ArrowRight':
        view.seqStep = Math.min(pattern.length - 1, view.seqStep + 1);
        break;
      case 'ArrowUp':
        if (s.trig !== TRIG_OFF) editStep(view.seqStep, { velocity: Math.min(127, s.velocity + (e.shiftKey ? 1 : 8)) });
        break;
      case 'ArrowDown':
        if (s.trig !== TRIG_OFF) editStep(view.seqStep, { velocity: Math.max(1, s.velocity - (e.shiftKey ? 1 : 8)) });
        break;
      case ' ':
      case 'Enter':
        toggle(view.seqStep);
        break;
      default:
        return;
    }
    e.preventDefault();
    (document.querySelector(`[data-testid="cell-seq-step-${view.seqStep}"]`) as HTMLElement | null)?.focus();
  }

  function sendParam(p: number, v: number): void {
    paramStore.send(id(p), v);
  }

  const fmtSigned = (v: number) => (v > 0 ? `+${v}` : `${v}`);
  const fmtTime = (v: number) => (v < 1 ? `${Math.round(v * 1000)}ms` : `${v.toFixed(2)}s`);
  const parseTime = (t: string) => (t.trim().endsWith('ms') ? parseFloat(t) / 1000 : parseFloat(t.replace(',', '.')));
  const lockName = (param: number) => NAMES.get(param) ?? `#${param}`;
  const fmtLock = (v: number) => (Math.abs(v) >= 100 ? v.toFixed(0) : v.toFixed(2));
  let ratio = $derived(step.cond === COND_RATIO || step.cond === COND_NOT_RATIO);
  let usedPatterns = $derived(
    Array.from({ length: SEQ_PATTERNS }, (_, k) => modShapesStore.pattern(layer, k).steps.some((s) => s.trig !== TRIG_OFF)),
  );
</script>

<div class="sequencer" aria-label="Step Sequencer">
  <div class="pattern-bar">
    <button
      class="seq-btn on-btn"
      class:active={seqOn}
      aria-pressed={seqOn}
      aria-label="Sequencer on"
      data-testid="btn-seq-on"
      data-param-id={id(P.seq_on)} data-value={1} data-off={0}
      onclick={() => sendParam(P.seq_on, seqOn ? 0 : 1)}
    >SEQ</button>
    <select
      class="seq-select"
      aria-label="Sequencer plays"
      title="With the keys (from the key struck last) or always while the host plays (from C3)"
      data-testid="select-seq-play"
      data-param-id={id(P.seq_play)}
      value={always ? '1' : '0'}
      onchange={(e) => sendParam(P.seq_play, Number((e.target as HTMLSelectElement).value))}
    >
      <option data-value={0} value="0">Keys</option>
      <option data-value={1} value="1">Always</option>
    </select>

    <div class="pattern-buttons" role="radiogroup" aria-label="Pattern">
      {#each PATTERN_NAMES as name, k (name)}
        <button
          class="pattern-btn"
          class:active={current === k}
          class:used={usedPatterns[k]}
          class:playing={position.pattern === k}
          role="radio"
          aria-checked={current === k}
          aria-label="Pattern {name}"
          data-testid="radio-seq-pattern-{name.toLowerCase()}"
          data-param-id={id(P.seq_pattern)} data-value={k}
          title="Taken at the end of the pattern that plays"
          onclick={() => sendParam(P.seq_pattern, k)}
        >{name}</button>
      {/each}
    </div>
    <select
      class="seq-select"
      aria-label="Pattern {PATTERN_NAMES[current]}: next in the chain"
      title="The pattern that follows this one (a chain)"
      data-testid="select-seq-next"
      value={String(pattern.next)}
      onchange={(e) => setNext(Number((e.target as HTMLSelectElement).value))}
    >
      <option value="-1">→ repeat</option>
      {#each PATTERN_NAMES as name, k (name)}
        <option value={String(k)}>→ {name}</option>
      {/each}
    </select>

    <div class="step-count-buttons">
      {#each QUICK_LENGTHS as count (count)}
        <button
          class="seq-btn"
          class:active={pattern.length === count}
          aria-pressed={pattern.length === count}
          aria-label="{count} Steps"
          data-testid="radio-seq-steps-{count}"
          onclick={() => setLength(count)}
        >{count}</button>
      {/each}
      <ScrubField label="Pattern length" caption="LEN" testid="field-seq-length" min={1} max={SEQ_MAX_STEPS} step={1} defaultValue={16} value={pattern.length} onchange={setLength} />
    </div>

    <select
      class="seq-select"
      aria-label="Step length"
      data-testid="select-seq-rate"
      data-param-id={id(P.seq_rate)}
      value={String(rate)}
      onchange={(e) => sendParam(P.seq_rate, Number((e.target as HTMLSelectElement).value))}
    >
      {#each RATES as name, r}
        <option data-value={r} value={String(r)}>{name}</option>
      {/each}
    </select>
    <ScrubField label="Sequencer swing" caption="SWING" testid="field-seq-swing" paramId={id(P.seq_swing)} min={0} max={1} step={0.01} defaultValue={0} format={(v) => `${Math.round(v * 100)}%`} parse={(t) => parseFloat(t) / 100} value={swing} onchange={(v) => sendParam(P.seq_swing, v)} />
    <ScrubField label="Sequencer gate" caption="GATE" testid="field-seq-gate" paramId={id(P.seq_gate)} min={0.1} max={2} step={0.01} defaultValue={1} format={(v) => `${Math.round(v * 100)}%`} parse={(t) => parseFloat(t) / 100} value={gate} onchange={(v) => sendParam(P.seq_gate, v)} />
    <ScrubField label="Sequencer slide time" caption="SLIDE" testid="field-seq-slide-time" paramId={id(P.seq_slide_time)} min={0.001} max={2} step={0.001} log defaultValue={0.05} format={fmtTime} parse={parseTime} value={slideTime} onchange={(v) => sendParam(P.seq_slide_time, v)} />
    <button
      class="seq-btn"
      class:active={fill}
      aria-pressed={fill}
      aria-label="Fill"
      title="Steps with the condition FILL play, not FILL ones do not"
      data-testid="btn-seq-fill"
      data-param-id={id(P.seq_fill)} data-value={1} data-off={0}
      onclick={() => sendParam(P.seq_fill, fill ? 0 : 1)}
    >FILL</button>
    <span class="bar-spacer"></span>
    <button class="seq-btn" aria-label="Copy pattern {PATTERN_NAMES[current]} to {PATTERN_NAMES[(current + 1) % SEQ_PATTERNS]}" data-testid="btn-seq-copy-next" onclick={copyToNext}>COPY→{PATTERN_NAMES[(current + 1) % SEQ_PATTERNS]}</button>
    <button class="seq-btn" aria-label="Clear pattern {PATTERN_NAMES[current]}" data-testid="btn-seq-clear" onclick={clearPattern}>CLR</button>
  </div>

  <!-- svelte-ignore a11y_interactive_supports_focus -->
  <div
    class="step-grid"
    data-testid="grid-seq-steps"
    role="grid"
    aria-label="Sequencer Steps"
    style:grid-template-columns="repeat({pattern.length}, minmax(0, 1fr))"
    onkeydown={onGridKeyDown}
    onpointermove={onStepMove}
    onpointerup={onStepUp}
    onlostpointercapture={onStepUp}
  >
    {#each pattern.steps.slice(0, pattern.length) as s, i (i)}
      {@const locks = pattern.locks.filter((l) => l.step === i).length}
      <button
        class="step"
        class:note={s.trig === TRIG_NOTE}
        class:lock={s.trig === TRIG_LOCK}
        class:playing={playingStep === i}
        class:focused={view.seqStep === i}
        class:beat={i % 4 === 0}
        role="gridcell"
        aria-label="Step {i + 1}, {TRIG_NAMES[s.trig] ?? 'Off'}{s.trig === TRIG_NOTE ? `, velocity ${s.velocity}` : ''}"
        aria-selected={view.seqStep === i}
        data-testid="cell-seq-step-{i}"
        tabindex={view.seqStep === i ? 0 : -1}
        onpointerdown={(e) => onStepDown(i, e)}
        onclick={() => onStepClick(i)}
        onfocus={() => (view.seqStep = i)}
      >
        {#if s.trig === TRIG_NOTE}
          <span class="velocity-bar" style:height="{(s.velocity / 127) * 100}%"></span>
          <span class="len-bar" style:width="{Math.min(1, s.length) * 100}%" class:tie={s.length > 1}></span>
          {#if s.note !== 0}<span class="note-off">{fmtSigned(s.note)}</span>{/if}
          {#if s.ratchet > 1}<span class="ratchet">{'·'.repeat(Math.min(4, s.ratchet))}</span>{/if}
          {#if s.slide}<span class="slide" title="slide">⟋</span>{/if}
        {/if}
        {#if s.chance < 100 && s.trig !== TRIG_OFF}<span class="chance">{s.chance}%</span>{/if}
        {#if s.cond !== 0 && s.trig !== TRIG_OFF}<span class="cond-dot" title={CONDITIONS[s.cond]}></span>{/if}
        {#if locks > 0}<span class="lock-mark" title="{locks} lock(s)"></span>{/if}
        {#if s.micro !== 0 && s.trig !== TRIG_OFF}<span class="micro" style:left="{50 + (s.micro / 128) * 100}%"></span>{/if}
      </button>
    {/each}
  </div>

  <div class="inspector" role="group" aria-label="Step {view.seqStep + 1}">
    <span class="step-label" data-testid="label-seq-step" data-test-text>S{view.seqStep + 1}</span>
    <select
      class="seq-select"
      aria-label="Step {view.seqStep + 1} trig"
      data-testid="select-seq-trig"
      value={String(step.trig)}
      onchange={(e) => editStep(view.seqStep, { trig: Number((e.target as HTMLSelectElement).value) })}
    >
      {#each TRIG_NAMES as name, t}
        <option value={String(t)}>{name}</option>
      {/each}
    </select>
    <ScrubField label="Step {view.seqStep + 1} note" caption="NOTE" testid="field-seq-note" min={-48} max={48} step={1} defaultValue={0} format={(v) => `${fmtSigned(v)}st`} parse={(t) => parseInt(t)} value={step.note} onchange={(v) => editStep(view.seqStep, { note: v }, false)} oncommit={endEdit} />
    <ScrubField label="Step {view.seqStep + 1} velocity" caption="VEL" testid="field-seq-velocity" min={1} max={127} step={1} defaultValue={100} value={step.velocity} onchange={(v) => editStep(view.seqStep, { velocity: v }, false)} oncommit={endEdit} />
    <ScrubField label="Step {view.seqStep + 1} length" caption="LEN" testid="field-seq-step-length" min={0.05} max={16} step={0.01} log defaultValue={0.5} format={(v) => v.toFixed(2)} value={step.length} title="In steps; over 1 it ties into the steps after" onchange={(v) => editStep(view.seqStep, { length: v }, false)} oncommit={endEdit} />
    <ScrubField label="Step {view.seqStep + 1} chance" caption="PROB" testid="field-seq-chance" min={0} max={100} step={1} defaultValue={100} format={(v) => `${v}%`} parse={(t) => parseInt(t)} value={step.chance} onchange={(v) => editStep(view.seqStep, { chance: v }, false)} oncommit={endEdit} />
    <select
      class="seq-select"
      aria-label="Step {view.seqStep + 1} condition"
      title="A:B plays on pass A of every B; FILL with the fill on; PRE when the last condition was true; 1ST on the first pass"
      data-testid="select-seq-cond"
      value={String(step.cond)}
      onchange={(e) => editStep(view.seqStep, { cond: Number((e.target as HTMLSelectElement).value) })}
    >
      {#each CONDITIONS as name, c}
        <option value={String(c)}>{name}</option>
      {/each}
    </select>
    {#if ratio}
      <ScrubField label="Step {view.seqStep + 1} condition A" caption="A" testid="field-seq-cond-a" min={1} max={Math.max(1, step.b)} step={1} defaultValue={1} value={step.a} onchange={(v) => editStep(view.seqStep, { a: v })} />
      <ScrubField label="Step {view.seqStep + 1} condition B" caption="B" testid="field-seq-cond-b" min={2} max={8} step={1} defaultValue={2} value={step.b} onchange={(v) => editStep(view.seqStep, { b: v, a: Math.min(step.a, v) })} />
    {/if}
    <ScrubField label="Step {view.seqStep + 1} micro timing" caption="µ" testid="field-seq-micro" min={-64} max={63} step={1} defaultValue={0} format={(v) => `${fmtSigned(v)}/128`} parse={(t) => parseInt(t)} value={step.micro} title="Off the grid in 128ths of a step" onchange={(v) => editStep(view.seqStep, { micro: v }, false)} oncommit={endEdit} />
    <ScrubField label="Step {view.seqStep + 1} ratchets" caption="RAT" testid="field-seq-ratchet" min={1} max={8} step={1} defaultValue={1} format={(v) => `×${v}`} parse={(t) => parseInt(t.replace('×', ''))} value={step.ratchet} onchange={(v) => editStep(view.seqStep, { ratchet: v }, false)} oncommit={endEdit} />
    <ScrubField label="Step {view.seqStep + 1} ratchet velocity" caption="R.VEL" testid="field-seq-ratchet-velocity" min={-127} max={127} step={1} defaultValue={0} format={fmtSigned} parse={(t) => parseInt(t)} disabled={step.ratchet <= 1} value={step.ratchetVelocity} onchange={(v) => editStep(view.seqStep, { ratchetVelocity: v }, false)} oncommit={endEdit} />
    <button
      class="seq-btn"
      class:active={step.slide > 0}
      aria-pressed={step.slide > 0}
      aria-label="Step {view.seqStep + 1} slide"
      title="The note glides from the one before"
      data-testid="btn-seq-slide"
      onclick={() => editStep(view.seqStep, { slide: step.slide ? 0 : 1 })}
    >SLIDE</button>
    <span class="locks" role="list" aria-label="Locks of step {view.seqStep + 1}">
      {#each stepLocks as lk (lk.param)}
        <span class="lock-chip" role="listitem" data-testid="chip-seq-lock-{lk.param}">
          {lockName(lk.param)} {fmtLock(lk.value)}
          <button class="chip-x" data-testid="btn-seq-unlock-{lk.param}" aria-label="Remove the lock of {lockName(lk.param)} from step {view.seqStep + 1}" onclick={() => removeLock(lk.param)}>&times;</button>
        </span>
      {/each}
      <button
        class="seq-btn"
        aria-label={lastTouched === null ? 'Lock: move a control first' : `Lock ${lockName(lastTouched)} at its value to step ${view.seqStep + 1}`}
        title={lastTouched === null ? 'Move a control of the layer, then lock its value to this step' : `${lockName(lastTouched)} at ${fmtLock(paramStore.stored(id(lastTouched), 0))}`}
        data-testid="btn-seq-lock-add"
        disabled={lastTouched === null}
        onclick={addLock}
      >+LOCK{lastTouched === null ? '' : ` ${lockName(lastTouched)}`}</button>
    </span>
  </div>
</div>

<style>
/* ══ SEQUENCER ═════════════════════════════════════════════
 * WAS: Step-Sequencer des Layers, an die Engine angeschlossen
 * STIL: .sequencer, .step-grid, .inspector
 * FIXIERT: Keyboard-Bereich (100px Höhe)
 * BODY: Schritte, Muster, Locks
 * ══════════════════════════════════════════════════════════ */
  .sequencer {
    display: flex;
    flex-direction: column;
    gap: 2px;
    height: 100px;
    padding: 2px 8px 3px;
    box-sizing: border-box;
    background: linear-gradient(to bottom, var(--bg-surface) 0%, var(--bg-recessed) 4px, var(--bg-base) 4px);
    border-top: 1px solid var(--border-subtle);
    flex-shrink: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
  }

  .pattern-bar,
  .inspector {
    display: flex;
    align-items: center;
    gap: 5px;
    min-height: 17px;
    white-space: nowrap;
    overflow: hidden;
  }

  .pattern-buttons,
  .step-count-buttons {
    display: flex;
    align-items: center;
    gap: 2px;
  }

  .bar-spacer {
    flex: 1;
  }

  .seq-btn,
  .pattern-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: inherit;
    font-size: 0.625rem;
    padding: 1px 5px;
    cursor: pointer;
    line-height: 1.2;
  }

  .pattern-btn {
    width: 18px;
    padding: 1px 0;
    position: relative;
  }

  .seq-btn:hover,
  .pattern-btn:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .seq-btn.active,
  .pattern-btn.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 40%, transparent);
  }

  .seq-btn:disabled {
    opacity: 0.4;
    cursor: not-allowed;
  }

  .on-btn.active {
    background: color-mix(in srgb, var(--color-master) 20%, var(--bg-recessed));
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 45%, transparent);
  }

  /* A pattern with notes: a line under its letter; the one that plays: a dot. */
  .pattern-btn.used {
    box-shadow: inset 0 -2px 0 color-mix(in srgb, var(--color-mod) 55%, transparent);
  }

  .pattern-btn.playing::after {
    content: '';
    position: absolute;
    top: 1px;
    right: 1px;
    width: 3px;
    height: 3px;
    border-radius: 50%;
    background: var(--color-master);
  }

  .seq-select {
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    font-family: inherit;
    font-size: 0.625rem;
    height: 16px;
    appearance: none;
    cursor: pointer;
    padding: 0 0.9rem 0 4px;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='6' height='4'%3E%3Cpath d='M0 0l3 4 3-4z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 3px center;
  }

  .seq-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .step-grid {
    flex: 1;
    display: grid;
    gap: 2px;
    min-height: 0;
    touch-action: none;
  }

  .step {
    position: relative;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 2px;
    padding: 0;
    overflow: hidden;
    cursor: pointer;
    min-width: 0;
  }

  .step.beat {
    background: color-mix(in srgb, var(--text-dim) 7%, var(--bg-recessed));
  }

  .step:hover {
    border-color: var(--border-glow);
  }

  .step.note {
    border-color: color-mix(in srgb, var(--color-mod) 45%, var(--border-subtle));
  }

  .step.lock {
    border-color: color-mix(in srgb, var(--color-mod) 45%, var(--border-subtle));
    border-style: dashed;
  }

  .step.playing {
    border-color: var(--color-master);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-master) 35%, transparent);
  }

  .step.focused {
    outline: 1px solid var(--color-mod);
    outline-offset: 0;
  }

  .velocity-bar {
    position: absolute;
    left: 0;
    right: 0;
    bottom: 3px;
    background: color-mix(in srgb, var(--color-mod) 32%, transparent);
  }

  .len-bar {
    position: absolute;
    left: 0;
    bottom: 0;
    height: 2px;
    background: var(--color-mod);
  }

  .len-bar.tie {
    background: var(--color-master);
  }

  .note-off,
  .chance,
  .ratchet {
    position: absolute;
    font-size: 0.625rem;
    line-height: 1;
    color: var(--text-primary);
    pointer-events: none;
  }

  .note-off {
    top: 1px;
    left: 2px;
  }

  .chance {
    top: 1px;
    right: 2px;
    color: var(--text-secondary);
  }

  .ratchet {
    bottom: 4px;
    left: 2px;
    letter-spacing: -1px;
  }

  .slide {
    position: absolute;
    bottom: 3px;
    right: 2px;
    color: var(--color-master);
    font-size: 0.625rem;
    line-height: 1;
  }

  .cond-dot,
  .lock-mark {
    position: absolute;
    width: 4px;
    height: 4px;
    top: 50%;
  }

  .cond-dot {
    left: 2px;
    border-radius: 50%;
    background: var(--text-secondary);
  }

  .lock-mark {
    right: 2px;
    background: var(--color-master);
  }

  .micro {
    position: absolute;
    top: 0;
    width: 1px;
    height: 4px;
    background: var(--text-primary);
  }

  .step-label {
    min-width: 1.7rem;
    color: var(--color-mod);
    font-weight: 700;
  }

  .locks {
    display: inline-flex;
    align-items: center;
    gap: 3px;
    overflow: hidden;
  }

  .lock-chip {
    display: inline-flex;
    align-items: center;
    gap: 2px;
    padding: 0 0 0 4px;
    border: 1px solid color-mix(in srgb, var(--color-master) 45%, transparent);
    border-radius: 3px;
    color: var(--text-primary);
  }

  .chip-x {
    background: none;
    border: none;
    color: var(--text-secondary);
    cursor: pointer;
    font-size: 0.625rem;
    padding: 0 3px;
  }
</style>
