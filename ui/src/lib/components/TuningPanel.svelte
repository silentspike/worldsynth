<script lang="ts">
  import { P } from '$lib/params/engine';
  import { paramStore } from '$lib/stores/params.svelte';
  import { tuningStore } from '$lib/stores/tuning.svelte';
  import NumberField from './NumberField.svelte';
  import ScrubField from './ScrubField.svelte';
  import { noteName, parseNote, isBlackKey } from '$lib/utils/notes';

  // The engine's tuning (#535): a scale of the engine's own or a Scala file
  // (.scl, with a .kbm keyboard mapping if there is one), the key of degree
  // 0 and a reference key with its frequency. The keys below show where
  // each key sounds against the nearest 12-TET note (a tuner's view: it
  // reads for 12-note temperaments and for other divisions alike), as the
  // engine plays it; a key's tooltip gives its frequency.

  /** The keys the strip shows: C1 to C8. */
  const FIRST_KEY = 24;
  const LAST_KEY = 108;
  // Colours of the bars (attributes: the test harness draws SVG by them).
  const UP_COLOR = '#ffea00';
  const DOWN_COLOR = '#00e5ff';
  const UNMAPPED_COLOR = '#e040fb';
  /** Cents of deviation that fill half a key's height. */
  const FULL_CENTS = 50;

  let fileInput: HTMLInputElement | undefined = $state();
  let select: HTMLSelectElement | undefined = $state();
  let t = $derived(tuningStore.state);
  let refHz = $derived(paramStore.stored(P.tuning_ref_hz, 440));

  $effect(() => {
    // The state once on opening (the engine sends changes by itself).
    if (!tuningStore.known) tuningStore.request();
  });

  /** The option of what the engine plays ('' for a tuning from a file). */
  let playing = $derived(!t.on ? '12-TET' : t.source === 'factory' ? t.name : '');

  $effect(() => {
    // The list shows what plays, also after a choice the engine refused
    // (its state did not change, and the options' selected marks with it).
    void tuningStore.lastError;
    void tuningStore.busy;
    if (select && select.value !== playing) select.value = playing;
  });

  function onFactory(e: Event): void {
    const name = (e.target as HTMLSelectElement).value;
    if (name === '12-TET') tuningStore.off();
    else if (name) tuningStore.loadFactory(name);
  }

  function onFiles(e: Event): void {
    const input = e.target as HTMLInputElement;
    const files = Array.from(input.files ?? []);
    if (files.length > 0) void tuningStore.loadFiles(files);
    input.value = '';
  }

  function onDrop(e: DragEvent): void {
    e.preventDefault();
    const files = Array.from(e.dataTransfer?.files ?? []);
    if (files.length > 0) void tuningStore.loadFiles(files);
  }

  function keyHz(key: number, cents: number): number {
    return 440 * Math.pow(2, (key - 69) / 12 + cents / 1200);
  }

  function keyTitle(key: number, cents: number | null): string {
    if (cents === null) return `${noteName(key)} (${key}): does not play`;
    const hz = keyHz(key, cents);
    // The 12-TET note it sounds nearest to, and how far from it.
    const semis = 69 + 12 * Math.log2(hz / 440);
    const nearest = Math.round(semis);
    const off = (semis - nearest) * 100;
    return `${noteName(key)} (${key}): ${hz.toFixed(2)} Hz, ${noteName(nearest)} ${off >= 0 ? '+' : ''}${off.toFixed(2)} ct`;
  }

  function formatCents(c: number): string {
    return c.toFixed(3);
  }

  /** How far a degree is from the nearest 12-TET step. */
  function offStep(c: number): string {
    const d = c - Math.round(c / 100) * 100;
    return `${d >= 0 ? '+' : ''}${d.toFixed(1)}`;
  }

  let keys = $derived(Array.from({ length: LAST_KEY - FIRST_KEY + 1 }, (_, i) => FIRST_KEY + i));
  let mapping = $derived(t.kbm ? `${t.kbm.name}: ${t.kbm.size === 0 ? 'every key one degree' : `${t.kbm.size} keys a pattern`}, keys ${noteName(t.kbm.first)} to ${noteName(t.kbm.last)}` : 'every key one degree');
</script>

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div
  class="tuning-panel"
  role="group"
  aria-label="Tuning"
  data-testid="popover-tuning"
  ondragover={(e) => e.preventDefault()}
  ondrop={onDrop}
>
  <div class="tuning-head">
    <span class="tuning-title">TUNING</span>
    <span class="tuning-state" class:on={t.on} data-testid="tuning-status">{t.on ? 'ON' : '12-TET'}</span>
  </div>

  <div class="tuning-row">
    <select
      class="tuning-select"
      aria-label="Tuning of the engine"
      data-testid="select-tuning-factory"
      bind:this={select}
      onchange={onFactory}
      disabled={tuningStore.busy}
    >
      <option value="12-TET" selected={!t.on}>12-TET (standard)</option>
      {#if t.on && t.source !== 'factory'}
        <option value="" disabled selected>{t.name} (file)</option>
      {/if}
      {#each t.factory as name (name)}
        <option value={name} selected={t.on && t.source === 'factory' && t.name === name}>{name}</option>
      {/each}
    </select>
    <button
      class="tuning-btn"
      data-testid="btn-tuning-load"
      aria-label="Load a Scala .scl file, with a .kbm mapping"
      title="Load a Scala scale (.scl), and its keyboard mapping (.kbm) if you have one: choose both at once. Files can be dropped here too."
      disabled={tuningStore.busy}
      onclick={() => fileInput?.click()}
    >LOAD .SCL / .KBM</button>
    <button
      class="tuning-btn"
      data-testid="btn-tuning-off"
      aria-label="Standard tuning"
      title="Back to 12-TET (the reference stays)"
      disabled={tuningStore.busy || !t.on}
      onclick={() => tuningStore.off()}
    >12-TET</button>
    <input
      class="tuning-file"
      type="file"
      accept=".scl,.kbm"
      multiple
      bind:this={fileInput}
      data-testid="input-tuning-file"
      aria-label="Scala files"
      onchange={onFiles}
    />
  </div>

  <div class="tuning-info">
    <span class="tuning-name" data-testid="tuning-name">{t.name}</span>
    <span class="tuning-desc" data-testid="tuning-description">{t.description || '(no description)'}</span>
    <span class="tuning-meta" data-testid="tuning-meta">
      {t.notes} {t.notes === 1 ? 'degree' : 'degrees'} · period {t.period_cents.toFixed(3)} ct · {mapping}
    </span>
  </div>

  <div class="tuning-row tuning-ref">
    <NumberField paramId={P.tuning_root} label="Tuning root key" caption="ROOT" min={0} max={127} value={60} format={noteName} parse={parseNote} testid="field-tuning-root"
      title="The key that plays degree 0 of the scale (1/1). Drag, wheel or arrow keys; double-click to type a note (C4) or a number." />
    <NumberField paramId={P.tuning_ref_note} label="Tuning reference key" caption="REF" min={0} max={127} value={69} format={noteName} parse={parseNote} testid="field-tuning-ref-note"
      title="The key that sounds at the reference frequency." />
    <ScrubField
      label="Tuning reference frequency"
      caption="="
      testid="field-tuning-ref-hz"
      paramId={P.tuning_ref_hz}
      min={1}
      max={20000}
      step={0.01}
      log
      defaultValue={440}
      value={refHz}
      format={(v) => `${v.toFixed(2)} Hz`}
      parse={(text) => parseFloat(text.replace(',', '.'))}
      title="The frequency of the reference key (A4 = 440 Hz, 432, 415.3 ...). Shift drags finer; double-click to type."
      onchange={(v) => paramStore.send(P.tuning_ref_hz, Math.round(v * 100) / 100)}
    />
  </div>

  <svg
    class="tuning-keys"
    viewBox="0 0 {keys.length * 6} 48"
    preserveAspectRatio="none"
    role="img"
    aria-label="How far each key sounds from 12-TET"
    data-testid="tuning-keys"
  >
    <line x1="0" y1="24" x2={keys.length * 6} y2="24" stroke="#44444f" stroke-width="0.5" />
    {#each keys as key, i (key)}
      {@const cents = t.keys[key] ?? null}
      <g data-key={key}>
        <title>{keyTitle(key, cents)}</title>
        <rect x={i * 6} y="0" width="6" height="48" fill={isBlackKey(key) ? '#111115' : '#1a1a20'} stroke={key % 12 === 0 ? '#33333d' : '#0a0a0d'} stroke-width="0.4" />
        {#if cents === null}
          <line x1={i * 6 + 1} y1="20" x2={i * 6 + 5} y2="28" stroke={UNMAPPED_COLOR} stroke-width="0.8" />
          <line x1={i * 6 + 5} y1="20" x2={i * 6 + 1} y2="28" stroke={UNMAPPED_COLOR} stroke-width="0.8" />
        {:else}
          {@const near = cents - Math.round(cents / 100) * 100}
          {@const h = Math.max(-24, Math.min(24, (near / FULL_CENTS) * 24))}
          <rect x={i * 6 + 1} y={h >= 0 ? 24 - h : 24} width="4" height={Math.max(0.6, Math.abs(h))} fill={near >= 0 ? UP_COLOR : DOWN_COLOR} />
        {/if}
      </g>
    {/each}
  </svg>
  <div class="tuning-keys-legend">
    <span>{noteName(FIRST_KEY)}</span>
    <span>cents to the nearest 12-TET note · × silent</span>
    <span>{noteName(LAST_KEY)}</span>
  </div>

  <div class="tuning-degrees" data-testid="tuning-degrees" role="list" aria-label="Degrees of the scale">
    {#each t.degrees as c, i (i)}
      <span class="degree" role="listitem" title="degree {i + 1}: {formatCents(c)} ct above 1/1">
        <span class="degree-n">{i + 1}</span>
        <span class="degree-c">{formatCents(c)}</span>
        <span class="degree-d">{offStep(c)}</span>
      </span>
    {/each}
  </div>

  {#if tuningStore.lastError}
    <span class="tuning-error" role="alert" data-testid="tuning-error">{tuningStore.lastError}</span>
  {/if}
</div>

<style>
/* ══ TUNINGPANEL ═══════════════════════════════════════════
 * WAS: Stimmung der Engine (Popover der Kopfzeile, #535)
 * STIL: .tuning-panel, wie .macros-panel
 * BODY: Werksstimmungen, Laden, Grundton, Bezug, Tasten, Stufen
 * ══════════════════════════════════════════════════════════ */
  .tuning-panel {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px;
    width: 540px;
    font-family: 'JetBrains Mono', monospace;
  }

  .tuning-head {
    display: flex;
    justify-content: space-between;
    align-items: baseline;
    border-bottom: 1px solid var(--border-subtle);
    padding-bottom: 6px;
  }

  .tuning-title {
    font-size: 0.6875rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-master);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-master) 40%, transparent);
  }

  .tuning-state {
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-secondary);
  }

  .tuning-state.on {
    color: var(--color-master);
  }

  .tuning-row {
    display: flex;
    gap: 6px;
    align-items: center;
    flex-wrap: wrap;
  }

  .tuning-select {
    flex: 1 1 140px;
    min-width: 0;
    appearance: none;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 0.4rem center;
    background-color: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
    font-family: inherit;
    font-size: 0.6875rem;
    padding: 3px 4px;
  }

  .tuning-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .tuning-btn {
    white-space: nowrap;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
    font-family: inherit;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.06em;
    padding: 4px 7px;
    cursor: pointer;
  }

  .tuning-btn:hover:not(:disabled) {
    border-color: var(--color-master);
    color: var(--color-master);
  }

  .tuning-btn:disabled {
    opacity: 0.45;
    cursor: default;
  }

  .tuning-file {
    display: none;
  }

  .tuning-info {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .tuning-name {
    font-size: 0.8125rem;
    font-weight: 700;
    color: var(--text-primary);
  }

  .tuning-desc,
  .tuning-meta {
    font-size: 0.625rem;
    color: var(--text-secondary);
    overflow-wrap: anywhere;
  }

  .tuning-ref {
    gap: 10px;
  }

  .tuning-keys {
    width: 100%;
    height: 56px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
  }

  .tuning-keys-legend {
    white-space: nowrap;
    display: flex;
    justify-content: space-between;
    font-size: 0.625rem;
    color: var(--text-secondary);
    margin-top: -4px;
  }

  .tuning-degrees {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 2px 10px;
    max-height: 116px;
    overflow-y: auto;
    padding: 4px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
  }

  .degree {
    display: grid;
    grid-template-columns: 2.2em 1fr 3.6em;
    font-size: 0.625rem;
    color: var(--text-primary);
  }

  .degree-n {
    color: var(--text-secondary);
  }

  .degree-d {
    color: var(--text-secondary);
    text-align: right;
  }

  .tuning-error {
    font-size: 0.6875rem;
    color: var(--color-filter);
    overflow-wrap: anywhere;
  }
</style>
