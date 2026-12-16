<script lang="ts">
  import { presetStore, filterPresets, type PresetEntry, type Bank } from '$lib/stores/presets.svelte';
  import { rank, similar, words } from '$lib/stores/presetSemantic';
  import { isOlder } from '$lib/utils/presetAge';

  interface Props {
    onclose: () => void;
  }

  let { onclose }: Props = $props();

  // The timbre of a sound (#201) is drawn from the preset's character; one
  // not analysed yet says so. The semantic search (#316) ranks by words of
  // category, tags and timbre, "similar" by the distance of the characters.
  const TIMBRAL_AXES = ['Brightness', 'Warmth', 'Movement', 'Richness', 'Attack'] as const;
  const AXIS_COUNT = TIMBRAL_AXES.length;
  const RADAR_CX = 100;
  const RADAR_CY = 100;
  // 60: with the labels at 1.2 radii the chart fits its 200 units, and the
  // labels keep their 10 px ("Attack" and "Warmth" were cut at 75).
  const RADAR_R = 60;
  /** How long the second click of a delete is waited for. */
  const CONFIRM_MS = 4000;
  const BANKS: { id: Bank | 'all'; label: string }[] = [
    { id: 'all', label: 'All' },
    { id: 'factory', label: 'Factory' },
    { id: 'user', label: 'User' },
  ];

  let searchQuery = $state('');
  let semanticQuery = $state('');
  /** The preset the list is ranked by nearness to; null: not. */
  let similarTo = $state<PresetEntry | null>(null);
  let bank = $state<Bank | 'all'>('all');
  let category = $state('');
  let chosenTags = $state<string[]>([]);
  let selected = $state<PresetEntry | null>(null);
  let saveName = $state(presetStore.current.bank === 'user' ? presetStore.current.ref : '');
  let saveCategory = $state('');
  let saveTags = $state('');
  let saveAuthor = $state('');
  let saveDescription = $state('');
  let confirmDelete = $state(false);
  let confirmTimer: ReturnType<typeof setTimeout> | null = null;

  // The engine's list, asked for whenever the browser opens.
  $effect(() => {
    presetStore.requestList();
  });

  let baseFiltered = $derived(filterPresets(presetStore.list, { query: searchQuery, bank, category, tags: chosenTags }));
  let categoryLabels = $derived(Object.fromEntries(presetStore.categories.map((c) => [c.id, c.label])));
  let filteredPresets = $derived.by((): PresetEntry[] => {
    if (similarTo) return similar(baseFiltered, similarTo);
    // A query of no word yet (the first letter typed) leaves the list as it is.
    if (words(semanticQuery).length > 0) return rank(baseFiltered, semanticQuery, categoryLabels);
    return baseFiltered;
  });

  /** How many presets of the bank chosen are in each category. */
  let categoryCounts = $derived.by(() => {
    const counts = new Map<string, number>();
    for (const p of filterPresets(presetStore.list, { query: '', bank, category: '', tags: [] })) {
      counts.set(p.category, (counts.get(p.category) ?? 0) + 1);
    }
    return counts;
  });

  /** The tags (and engines) the presets shown carry, facet by facet, with how many carry each. */
  let tagGroups = $derived.by(() => {
    const counts = new Map<string, number>();
    for (const p of filteredPresets) {
      for (const t of new Set([...p.tags, ...p.engines])) counts.set(t, (counts.get(t) ?? 0) + 1);
    }
    const groups = presetStore.facets
      .map((f) => ({ id: f.id, label: f.label, tags: f.tags.filter((t) => counts.has(t) || chosenTags.includes(t)) }))
      .filter((g) => g.tags.length > 0);
    // Words of the user's own presets outside the vocabulary.
    const known = new Set(presetStore.facets.flatMap((f) => f.tags));
    const own = [...counts.keys()].filter((t) => !known.has(t)).sort();
    if (own.length > 0) groups.push({ id: 'own', label: 'Own', tags: own });
    return { groups, counts };
  });

  let saveNameTrimmed = $derived(saveName.trim());
  let saveExists = $derived(presetStore.list.some((p) => p.bank === 'user' && p.ref === saveNameTrimmed));
  // Tags are separated by commas; within one, spaces become hyphens ("lo fi" is lo-fi).
  let saveTagList = $derived(saveTags.split(',').map((t) => t.trim().toLowerCase().replace(/\s+/g, '-')).filter((t) => t.length > 0));
  let badTags = $derived(saveTagList.filter((t) => !/^[a-z0-9]+(-[a-z0-9]+)*$/.test(t) || t.length < 2 || t.length > 24));

  function labelOf(id: string): string {
    return presetStore.categories.find((c) => c.id === id)?.label ?? id;
  }

  function isCurrent(p: PresetEntry): boolean {
    return presetStore.current.bank === p.bank && presetStore.current.ref === p.ref;
  }

  function keyOf(p: PresetEntry): string {
    return `${p.bank}:${p.ref}`;
  }

  function select(p: PresetEntry): void {
    selected = p;
    cancelDelete();
    if (p.bank === 'user') {
      saveName = p.name;
    }
    // What the preset says is what a save keeps, unless changed here.
    saveCategory = p.category;
    saveTags = p.tags.join(', ');
    saveAuthor = p.author;
    saveDescription = p.description;
  }

  function toggleTag(t: string): void {
    chosenTags = chosenTags.includes(t) ? chosenTags.filter((x) => x !== t) : [...chosenTags, t];
  }

  function loadSelected(): void {
    if (!selected) return;
    presetStore.load(selected);
    onclose();
  }

  function saveCurrent(): void {
    if (!saveNameTrimmed || badTags.length > 0) return;
    presetStore.save(saveNameTrimmed, {
      category: saveCategory,
      tags: saveTagList,
      author: saveAuthor.trim(),
      description: saveDescription.trim(),
    });
  }

  function cancelDelete(): void {
    confirmDelete = false;
    if (confirmTimer) clearTimeout(confirmTimer);
    confirmTimer = null;
  }

  // A delete takes two clicks on the same button: the first asks
  // ("Confirm delete"), the second deletes. Factory presets are not deleted.
  function deleteSelected(): void {
    if (!selected || selected.bank !== 'user') return;
    if (!confirmDelete) {
      confirmDelete = true;
      confirmTimer = setTimeout(cancelDelete, CONFIRM_MS);
      return;
    }
    presetStore.remove(selected.ref);
    selected = null;
    cancelDelete();
  }

  function shownDate(seconds: number): string {
    if (!seconds) return '';
    const d = new Date(seconds * 1000);
    const pad = (n: number) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  }

  function testidOf(name: string): string {
    return name.toLowerCase().replace(/[^a-z0-9]+/g, '-');
  }

  function showSimilar(): void {
    if (!selected?.character) return;
    similarTo = selected;
    semanticQuery = '';
  }

  /** The polygon of a character on the radar. */
  function characterPoints(c: number[]): string {
    return c.map((v, i) => {
      const p = axisPoint(i, Math.max(0.04, v));
      return `${p.x},${p.y}`;
    }).join(' ');
  }

  function axisPoint(index: number, value: number): { x: number; y: number } {
    const angle = (index / AXIS_COUNT) * Math.PI * 2 - Math.PI / 2;
    return {
      x: RADAR_CX + Math.cos(angle) * RADAR_R * value,
      y: RADAR_CY + Math.sin(angle) * RADAR_R * value,
    };
  }

  function handleKeydown(e: KeyboardEvent): void {
    if (e.key === 'Escape') onclose();
  }
</script>

<svelte:window onkeydown={handleKeydown} />

<!-- svelte-ignore a11y_no_static_element_interactions -->
<div class="preset-overlay" role="dialog" aria-label="Preset Browser">
  <!-- Header -->
  <div class="preset-header">
    <h2 class="preset-title">PRESETS</h2>
    <div class="bank-switch" role="group" aria-label="Bank">
      {#each BANKS as b}
        <button
          class="bank-btn"
          class:active={bank === b.id}
          aria-pressed={bank === b.id}
          data-testid="btn-preset-bank-{b.id}"
          onclick={() => { bank = b.id; }}
        >{b.label}</button>
      {/each}
    </div>
    <input
      type="text"
      class="search-input"
      placeholder="Search name, category, tag, author, description..."
      aria-label="Search presets"
      data-testid="input-preset-search"
      bind:value={searchQuery}
    />
    {#if presetStore.olderCount > 0}
      <button
        class="upgrade-btn"
        data-testid="btn-preset-upgrade"
        title="Rewrite the older presets in the current format; the originals are kept in .v1-backup"
        disabled={presetStore.busy}
        onclick={() => presetStore.upgrade()}
      >UPGRADE {presetStore.olderCount} OLDER</button>
    {/if}
    <button class="close-btn" aria-label="Close preset browser" data-testid="btn-preset-close" onclick={onclose}>
      <svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2">
        <path d="M4 4l8 8M12 4l-8 8" />
      </svg>
    </button>
  </div>

  <!-- Above everything that scrolls: the mark in the top bar leads here. -->
  {#if presetStore.currentNote}
    <p class="current-note" role="status" data-testid="label-preset-current-note" data-test-text>{presetStore.current.name}: {presetStore.currentNote}</p>
  {/if}

  <div class="preset-body">
    <!-- Left sidebar: categories, tags, semantic -->
    <div class="sidebar">
      <div class="tag-section">
        <span class="section-label">CATEGORY</span>
        <div class="category-list">
          <button
            class="category-btn"
            class:active={category === ''}
            aria-pressed={category === ''}
            data-testid="btn-preset-category-all"
            onclick={() => { category = ''; }}
          >All</button>
          {#each presetStore.categories as c}
            {#if categoryCounts.has(c.id) || category === c.id}
              <button
                class="category-btn"
                class:active={category === c.id}
                aria-pressed={category === c.id}
                data-testid="btn-preset-category-{c.id}"
                onclick={() => { category = category === c.id ? '' : c.id; }}
              >{c.label} <span class="count">{categoryCounts.get(c.id) ?? 0}</span></button>
            {/if}
          {/each}
        </div>
      </div>

      <div class="tag-section">
        <span class="section-label">TAGS</span>
        {#each tagGroups.groups as g}
          <span class="facet-label">{g.label}</span>
          <div class="tag-list">
            {#each g.tags as t}
              <button
                class="tag-btn"
                class:active={chosenTags.includes(t)}
                aria-pressed={chosenTags.includes(t)}
                aria-label="Filter by {t}"
                data-testid="btn-preset-tag-{testidOf(t)}"
                onclick={() => toggleTag(t)}
              >{t}</button>
            {/each}
          </div>
        {/each}
        {#if tagGroups.groups.length === 0}
          <span class="not-connected">the presets shown carry no tags</span>
        {/if}
      </div>

      <div class="semantic-section">
        <span class="section-label">SEMANTIC</span>
        <input
          type="text"
          class="semantic-input"
          data-testid="input-preset-semantic"
          placeholder="warm evolving pad..."
          aria-label="Semantic search: words of category, tags and timbre"
          title="Words of a sound: categories and tags, and timbre (bright, dark, warm, evolving, punchy, rich...); the best first"
          bind:value={semanticQuery}
          oninput={() => { similarTo = null; }}
        />
        {#if similarTo}
          <button class="tag-btn active" data-testid="btn-preset-similar-clear" onclick={() => { similarTo = null; }}>similar to {similarTo.name} ×</button>
        {/if}
      </div>
    </div>

    <!-- Center: Preset list -->
    <div class="preset-list" role="listbox" aria-label="Presets">
      {#each filteredPresets as preset (keyOf(preset))}
        <!-- svelte-ignore a11y_click_events_have_key_events -->
        <div
          class="preset-item"
          class:selected={selected !== null && keyOf(selected) === keyOf(preset)}
          class:current={isCurrent(preset)}
          role="option"
          tabindex="0"
          aria-selected={selected !== null && keyOf(selected) === keyOf(preset)}
          data-testid="btn-preset-item-{preset.bank}-{testidOf(preset.ref)}"
          onclick={() => select(preset)}
          onkeydown={(e) => {
            if (e.key === ' ') { e.preventDefault(); select(preset); }
            else if (e.key === 'Enter') { e.preventDefault(); select(preset); loadSelected(); }
          }}
        >
          <span class="preset-name">{preset.name}</span>
          <span class="preset-category">
            {#if isOlder(preset, presetStore.format)}<span class="older" title="Written in an older format: UPGRADE rewrites it">v{preset.version}</span>{/if}
            {labelOf(preset.category)}
            <span class="bank-mark" title={preset.bank === 'factory' ? 'factory bank' : 'user bank'}>{preset.bank === 'factory' ? 'F' : 'U'}</span>
          </span>
        </div>
      {/each}
      {#if filteredPresets.length === 0}
        <div class="no-results">{presetStore.list.length === 0 ? 'No presets yet: save the sound on the right' : 'No presets found'}</div>
      {/if}
      {#if presetStore.more}
        <div class="no-results">More presets are in the folders than are named here</div>
      {/if}
    </div>

    <!-- Right: timbre, the preset chosen, saving -->
    <div class="radar-section">
      <svg class="radar-chart" viewBox="0 16 200 160" aria-label="Timbral Radar Chart">
        {#each [0.33, 0.66, 1.0] as ring}
          <polygon
            points={Array.from({ length: AXIS_COUNT }, (_, i) => {
              const p = axisPoint(i, ring);
              return `${p.x},${p.y}`;
            }).join(' ')}
            fill="none"
            stroke="rgba(255,255,255,0.06)"
            stroke-width="0.5"
          />
        {/each}
        {#each Array.from({ length: AXIS_COUNT }) as _, i}
          {@const end = axisPoint(i, 1)}
          <line x1={RADAR_CX} y1={RADAR_CY} x2={end.x} y2={end.y} stroke="rgba(255,255,255,0.08)" stroke-width="0.5" />
        {/each}
        {#each TIMBRAL_AXES as label, i}
          {@const p = axisPoint(i, 1.2)}
          <text x={p.x} y={p.y} text-anchor="middle" dominant-baseline="middle" class="axis-label">{label}</text>
        {/each}
        {#if selected?.character}
          <polygon class="character" points={characterPoints(selected.character)} data-testid="radar-preset-character" />
        {/if}
      </svg>

      {#if selected && !selected.character}
        <span class="not-connected" data-testid="label-preset-timbre" data-test-text>timbre: not analysed yet</span>
      {:else if selected?.character}
        <span class="timbre-values" data-testid="label-preset-timbre" data-test-text>{TIMBRAL_AXES.map((a, i) => `${a.slice(0, 3)} ${Math.round((selected?.character?.[i] ?? 0) * 100)}`).join(' · ')}</span>
      {/if}

      <div class="radar-info">
        {#if selected}
          <span class="radar-preset-name" data-testid="label-preset-selected">{selected.name}</span>
          <div class="preset-facts" data-testid="label-preset-facts">
            <span>{labelOf(selected.category) || 'no category'} · {selected.bank === 'factory' ? 'Factory' : 'User'}{selected.author ? ` · ${selected.author}` : ''}</span>
            {#if selected.engines.length > 0}<span>{selected.engines.join(', ')}</span>{/if}
            {#if selected.tags.length > 0}<span class="fact-tags">{selected.tags.join(' · ')}</span>{/if}
            {#if selected.description}<span class="fact-description">{selected.description}</span>{/if}
            {#if selected.modified}<span class="fact-date">{shownDate(selected.modified)}</span>{/if}
          </div>
          <div class="preset-actions">
            <button
              class="load-btn"
              aria-label="Load preset {selected.name}"
              data-testid="btn-preset-load"
              disabled={presetStore.busy}
              onclick={loadSelected}
            >LOAD</button>
            <button
              class="delete-btn"
              data-testid="btn-preset-similar"
              title={selected.character ? 'The presets nearest to this one in timbre, nearest first' : 'Not analysed yet: no timbre to compare'}
              disabled={!selected.character}
              onclick={showSimilar}
            >SIMILAR</button>
            <button
              class="delete-btn"
              class:confirm={confirmDelete}
              aria-label={selected.bank === 'factory' ? 'Factory presets are not deleted' : confirmDelete ? `Confirm: delete preset ${selected.name}` : `Delete preset ${selected.name}`}
              title={selected.bank === 'factory' ? 'Factory presets are not deleted; save it under a name of your own to change it' : ''}
              data-testid="btn-preset-delete"
              disabled={presetStore.busy || selected.bank === 'factory'}
              onclick={deleteSelected}
            >{confirmDelete ? 'CONFIRM DELETE' : 'DELETE'}</button>
          </div>
        {:else}
          <span class="radar-hint">Select a preset</span>
        {/if}

        <div class="save-box" role="group" aria-label="Save the sound">
          <span class="section-label">SAVE THE SOUND{presetStore.isDirty ? ' (changed)' : ''}</span>
          <input
            type="text"
            class="save-input"
            maxlength="64"
            placeholder="Name"
            aria-label="Name of the preset"
            data-testid="input-preset-name"
            bind:value={saveName}
            onkeydown={(e) => { if (e.key === 'Enter') { e.preventDefault(); saveCurrent(); } }}
          />
          <select class="save-input save-select" aria-label="Category of the preset" data-testid="select-preset-category" bind:value={saveCategory}>
            <option value="">No category</option>
            {#each presetStore.categories as c}
              <option value={c.id}>{c.label}</option>
            {/each}
          </select>
          <input
            type="text"
            class="save-input"
            class:invalid={badTags.length > 0}
            placeholder="Tags: warm, evolving"
            aria-label="Tags of the preset, separated by commas"
            title="Lowercase words joined by hyphens, separated by commas"
            data-testid="input-preset-tags"
            bind:value={saveTags}
          />
          <input
            type="text"
            class="save-input"
            maxlength="64"
            placeholder="Author"
            aria-label="Author of the preset"
            data-testid="input-preset-author"
            bind:value={saveAuthor}
          />
          <textarea
            class="save-input save-description"
            maxlength="1024"
            rows="2"
            placeholder="Description"
            aria-label="Description of the preset"
            data-testid="input-preset-description"
            bind:value={saveDescription}
          ></textarea>
          {#if badTags.length > 0}
            <span class="preset-error" data-testid="label-preset-tag-error">not a tag: {badTags.join(', ')} (lowercase words joined by hyphens)</span>
          {/if}
          <button
            class="load-btn"
            aria-label={saveExists ? `Overwrite preset ${saveNameTrimmed}` : `Save as ${saveNameTrimmed}`}
            data-testid="btn-preset-save"
            disabled={!saveNameTrimmed || badTags.length > 0 || presetStore.busy}
            onclick={saveCurrent}
          >{saveExists ? 'OVERWRITE' : 'SAVE'}</button>
          {#if presetStore.lastError}
            <span class="preset-error" role="alert" data-testid="label-preset-error" data-test-text>{presetStore.lastError}</span>
          {/if}
          {#if presetStore.lastNote}
            <span class="preset-note" data-testid="label-preset-note">{presetStore.lastNote}</span>
          {/if}
          {#if presetStore.folder}
            <span class="preset-folder" title={presetStore.folder}>{presetStore.folder}</span>
          {/if}
        </div>
      </div>
    </div>
  </div>
</div>

<style>
/* ══ PRESETBROWSER ═════════════════════════════════════════
 * WAS: Preset-Browser (Fullscreen Overlay)
 * STIL: .preset-browser
 * FIXIERT: Overlay über gesamtes UI
 * BODY: Preset-Liste, Suchfeld
 * ══════════════════════════════════════════════════════════ */
  .preset-overlay {
    position: absolute;
    inset: 36px 0 0 0;
    z-index: 100;
    background: var(--bg-base);
    display: flex;
    flex-direction: column;
    border-top: 1px solid var(--border-subtle);
  }

  .preset-header {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 8px 12px;
    background: var(--bg-surface);
    border-bottom: 1px solid var(--border-subtle);
    flex-shrink: 0;
  }

  .preset-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.15em;
    color: var(--color-master);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-master) 40%, transparent);
    text-transform: uppercase;
  }

  .search-input {
    flex: 1;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 4px 8px;
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: var(--text-primary);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .search-input::placeholder {
    color: var(--text-dim);
  }

  .search-input:focus {
    outline: 1px solid var(--color-master);
    border-color: var(--color-master);
  }

  .close-btn {
    background: none;
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-dim);
    cursor: pointer;
    padding: 4px;
    display: flex;
    align-items: center;
    justify-content: center;
    transition: all 0.15s ease;
  }

  .close-btn:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .close-btn:focus-visible {
    outline: 1px solid var(--color-master);
  }

  .preset-body {
    flex: 1;
    display: flex;
    gap: 4px;
    padding: 4px;
    min-height: 0;
  }

  /* ── Sidebar ── */
  .sidebar {
    width: 140px;
    flex-shrink: 0;
    display: flex;
    flex-direction: column;
    gap: 12px;
    padding: 8px;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
  }

  .section-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    color: var(--text-dim);
    text-transform: uppercase;
  }

  .tag-section {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .tag-list {
    display: flex;
    flex-wrap: wrap;
    gap: 4px;
  }

  .tag-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    padding: 2px 6px;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .tag-btn:hover {
    border-color: var(--border-glow);
    color: var(--text-primary);
  }


  .tag-btn:focus-visible {
    outline: 1px solid var(--color-master);
  }

  .semantic-section {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .semantic-input {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 4px 6px;
    font-family: 'Outfit', sans-serif;
    font-size: 0.6875rem;
    color: var(--text-primary);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .semantic-input::placeholder {
    color: var(--text-dim);
    font-size: 0.625rem;
  }

  .semantic-input:focus {
    outline: 1px solid var(--color-master);
    border-color: var(--color-master);
  }

  /* ── Preset List ── */
  .preset-list {
    flex: 1;
    overflow-y: auto;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    scrollbar-width: thin;
    scrollbar-color: var(--border-subtle) transparent;
  }

  .preset-item {
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 6px 10px;
    cursor: pointer;
    border-bottom: 1px solid rgba(255, 255, 255, 0.02);
    transition: background 0.1s ease;
  }

  .preset-item:hover {
    background: rgba(255, 255, 255, 0.03);
  }

  .preset-item.selected {
    background: color-mix(in srgb, var(--color-master) 10%, transparent);
    border-left: 2px solid var(--color-master);
  }

  .preset-name {
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: var(--text-primary);
  }

  .preset-category {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    color: var(--text-dim);
    text-transform: uppercase;
  }

  .no-results {
    padding: 20px;
    text-align: center;
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: var(--text-dim);
  }

  /* ── Radar Section ── */
  .radar-section {
    width: 220px;
    flex-shrink: 0;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 8px;
    padding: 8px;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
  }

  .radar-chart {
    width: 100%;
    max-width: 200px;
    aspect-ratio: 200 / 160;
  }

  .axis-label {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    fill: var(--text-dim);
    letter-spacing: 0.05em;
  }

  /* As wide as its column, not as the longest word in it (a path, a name): the fields take their width from it. */
  .radar-info {
    width: 100%;
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 4px;
  }

  .radar-preset-name {
    font-family: 'Outfit', sans-serif;
    font-size: 0.8125rem;
    font-weight: 600;
    color: var(--color-master);
    text-align: center;
    max-width: 100%;
    overflow-wrap: anywhere;
  }

  .radar-hint {
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: var(--text-dim);
  }

  .load-btn {
    margin-top: 6px;
    background: color-mix(in srgb, var(--color-master) 15%, var(--bg-recessed));
    border: 1px solid var(--color-master);
    border-radius: 4px;
    color: var(--color-master);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    padding: 5px 24px;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .load-btn:hover {
    background: color-mix(in srgb, var(--color-master) 25%, var(--bg-recessed));
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-master) 30%, transparent);
  }

  .load-btn:focus-visible {
    outline: 1px solid var(--color-master);
    outline-offset: 2px;
  }

  /* Not connected yet (#540): the control stays visible and says so. */
  .not-connected {
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    color: var(--text-dim);
    font-style: italic;
  }

  .tag-btn:disabled,
  .semantic-input:disabled {
    opacity: 0.45;
    cursor: not-allowed;
  }

  /* The preset the sound came from. */
  .preset-item.current .preset-name::after {
    content: ' \25CF';
    color: var(--color-master);
  }

  .preset-actions {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 6px;
  }

  /* Three buttons share the column (LOAD, SIMILAR, DELETE). */
  .preset-actions .load-btn,
  .preset-actions .delete-btn {
    padding: 5px 10px;
  }

  .load-btn:disabled,
  .delete-btn:disabled {
    opacity: 0.45;
    cursor: not-allowed;
  }

  .delete-btn {
    margin-top: 6px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-glow);
    border-radius: 4px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    padding: 5px 14px;
    cursor: pointer;
  }

  .delete-btn.confirm {
    border-color: #ff5252;
    color: #ff5252;
    background: color-mix(in srgb, #ff5252 12%, var(--bg-recessed));
  }

  .save-box {
    margin-top: 14px;
    padding-top: 10px;
    border-top: 1px solid var(--border-subtle);
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 4px;
    width: 100%;
  }

  .save-input {
    width: 85%;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 4px 8px;
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: var(--text-primary);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .preset-error {
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    color: #ff5252;
    text-align: center;
    max-width: 90%;
  }

  .preset-folder {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    max-width: 90%;
    text-align: center;
    overflow-wrap: anywhere;
  }

  /* Banks, categories, tags chosen (#202) */
  .sidebar {
    width: 170px;
    overflow-y: auto;
  }

  .radar-section {
    overflow-y: auto;
  }
  .bank-switch {
    display: flex;
    gap: 2px;
  }

  .bank-btn,
  .category-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-secondary);
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    padding: 2px 8px;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .category-list {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .category-btn {
    display: flex;
    justify-content: space-between;
    text-align: left;
  }

  .bank-btn.active,
  .category-btn.active,
  .tag-btn.active {
    border-color: var(--color-master);
    color: var(--color-master);
    background: color-mix(in srgb, var(--color-master) 12%, var(--bg-recessed));
  }

  .count {
    color: var(--text-dim);
  }

  .facet-label {
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    color: var(--text-dim);
  }

  .upgrade-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--color-master);
    border-radius: 4px;
    color: var(--color-master);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 4px 10px;
    cursor: pointer;
  }

  .older {
    font-family: 'JetBrains Mono', monospace;
    color: var(--color-master);
    margin-right: 4px;
  }

  .bank-mark {
    font-family: 'JetBrains Mono', monospace;
    margin-left: 6px;
    color: var(--text-dim);
  }

  .preset-facts {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 2px;
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    color: var(--text-secondary);
    text-align: center;
    max-width: 95%;
  }

  .fact-description {
    color: var(--text-dim);
    max-height: 4.2em;
    overflow: hidden;
  }

  .fact-date,
  .fact-tags {
    color: var(--text-dim);
  }

  .save-description {
    resize: none;
  }

  .character {
    fill: color-mix(in srgb, var(--color-master) 22%, transparent);
    stroke: var(--color-master);
    stroke-width: 1;
  }

  .timbre-values {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-secondary);
  }

  /* As the other selects of the UI (FilterSection .type-select): WebKitGTK
   * draws a native select white on the dark panel otherwise. */
  .save-select {
    appearance: none;
    cursor: pointer;
    background-color: var(--bg-recessed);
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 0.5rem center;
    padding-right: 1.4rem;
  }

  .save-input.invalid {
    border-color: #ff5252;
  }

  .current-note {
    flex: none;
    margin: 0;
    padding: 0.4rem 1rem;
    font-family: 'Outfit', sans-serif;
    font-size: 0.75rem;
    color: #ff5252;
    border-bottom: 1px solid var(--border-subtle);
  }

  .preset-note {
    font-family: 'Outfit', sans-serif;
    font-size: 0.625rem;
    color: var(--text-secondary);
    text-align: center;
    max-width: 90%;
  }
</style>
