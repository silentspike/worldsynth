<script lang="ts">
  import { P, MOD_MATRIX_SLOT_COUNT } from '$lib/params/engine';
  import { untrack } from 'svelte';
  import Knob from './Knob.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import { LFO_STEP_RAW_BASE } from '$lib/params/raw';
  import { firstFreeSlot, slotParam, slotsOfRoute, toggleRoute } from '$lib/params/modRoute';
  import { DRAW_PARAMS, DRAW_SHAPES, drawStroke, drawTable, pointAt, setDrawTable } from '$lib/params/lfoDraw';
  import { audioRate, lfoWaveAt } from '$lib/params/lfoWave';
  import { layerStore, LAYER_COUNT, LAYER_STRIDE } from '$lib/stores/layer.svelte';

  const LFO_WAVES = ['Sine', 'Triangle', 'Saw', 'Square', 'S&H', 'Random', 'Step', 'Draw'] as const;
  // Value of each waveform in the engine (dsp/lfo.zig: sine, saw, square,
  // triangle, sample_and_hold, step, draw, smooth_random). The list above is
  // the order on screen; its index used to be sent, which gave a saw for
  // "Triangle", a square for "Saw" and a triangle for "Square". S&H holds
  // each random value, Random glides from each to the next.
  // Step (5) and Draw (6) are waveforms like the others, chosen here: the
  // STEP and DRAW tabs only show their editors (#539: opening a tab switched
  // the waveform, and a waveform of 5 or 6 showed as 'Sine').
  const LFO_WAVE_VALUES: Record<string, number> = { Sine: 0, Saw: 1, Square: 2, Triangle: 3, 'S&H': 4, Step: 5, Draw: 6, Random: 7 };
  const LFO_WAVE_NAMES = ['Sine', 'Saw', 'Square', 'Triangle', 'S&H', 'Step', 'Draw', 'Random'] as const;
  function lfoWaveValue(name: string): number {
    return LFO_WAVE_VALUES[name] ?? 0;
  }
  // The engine has two LFOs (sources "LFO 1" and "LFO 2" of the matrix).
  const LFO_COUNT = 2;
  // The rate ratio of the LFO in the engine's order (dsp/lfo.zig: 0 is the
  // rate itself, then 3/4, 5/4, 7/8, 11/8). The list had 'Free' and '1/1'
  // as two entries: every ratio sat one off, '1/1' played 3/4 (#539).
  const POLY_RATIOS = ['1/1', '3/4', '5/4', '7/8', '11/8'] as const;
  const RETRIGGER_MODES = ['Free', 'Sync', 'Random'] as const;
  const POLARITY_MODES = ['Bi', 'Uni'] as const;
  // The modulation targets of the engine, in its order. "FX" was a sixth dot
  // for a target the engine does not have.
  const DESTINATIONS = ['Cut', 'Res', 'Pit', 'Lev', 'Pan'] as const;
  const DRAWER_ITEMS = [
    { id: 'lfo', label: 'LFO' },
    { id: 'mseg', label: 'MSEG' },
    { id: 'matrix', label: 'MATRIX' },
    { id: 'step', label: 'STEP' },
    { id: 'draw', label: 'DRAW' },
    { id: 'chaos', label: 'CHAOS' },
  ] as const;

  type DrawerTarget = typeof DRAWER_ITEMS[number]['id'];
  type Props = {
    ondrawerchange?: (target: DrawerTarget) => void;
    /** The drawer and the LFO shown when the section is made: a full sync of
     *  the engine makes it anew, and they jumped back to LFO 1 (#539). */
    drawer?: DrawerTarget;
    lfo?: number;
    onlfochange?: (idx: number) => void;
  };

  let { ondrawerchange, drawer = 'lfo', lfo = 0, onlfochange }: Props = $props();

  // A destination is on when a slot of the modulation matrix, whichever it
  // is, has the LFO as source, this destination as target and an amount: read
  // from the parameter store, so the dots show what the engine does. A new
  // sound begins with the route to the cutoff in the first slot. (Each dot
  // had a slot of its own: a route made in the matrix was written over by it.)
  const LFO_SOURCE = 0;
  const matrixNow = (id: number, fallback: number): number => paramStore.stored(id, fallback);
  let destActive = $derived(DESTINATIONS.map((_, i) => slotsOfRoute(matrixNow, MOD_MATRIX_SLOT_COUNT, LFO_SOURCE, i).length > 0));
  // What a dot brings in: to the cutoff the amount a new sound begins with.
  const DEST_AMOUNTS = [0.65, 1, 1, 1, 1];
  /** What a click on each dot writes; nothing while the matrix is full. */
  let destWrites = $derived(DESTINATIONS.map((_, i) => toggleRoute(matrixNow, MOD_MATRIX_SLOT_COUNT, LFO_SOURCE, i, DEST_AMOUNTS[i])));
  const destOn = (i: number): boolean => activeLfo === 0 && destActive[i];
  // The steps and their count are the engine's, of the layer shown (#527):
  // read from the parameter store, so a layer, a preset or a scene shows
  // what the LFO runs through, and sent on every change. They were copied
  // once into the component and never sent.
  const STEP_COUNT_MAX = 16;
  let stepCount = $derived(Math.min(STEP_COUNT_MAX, Math.max(1, Math.round(paramStore.stored(P.lfo_step_count, 8)))));
  let stepValues = $derived(Array.from({ length: STEP_COUNT_MAX }, (_, i) => paramStore.stored(LFO_STEP_RAW_BASE + i, 0)));

  function setStepCount(count: number): void {
    paramStore.send(P.lfo_step_count, count);
  }

  function setStep(i: number, e: PointerEvent): void {
    const rect = (e.currentTarget as HTMLElement).getBoundingClientRect();
    paramStore.send(LFO_STEP_RAW_BASE + i, 1 - Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height)));
  }

  // A step by the keys: up and down by a twentieth, Home and End to the ends.
  const STEP_KEY_INCREMENT = 0.05;
  function stepKey(i: number, e: KeyboardEvent): void {
    const now = stepValues[i];
    const next =
      e.key === 'ArrowUp' || e.key === 'ArrowRight' ? now + STEP_KEY_INCREMENT
      : e.key === 'ArrowDown' || e.key === 'ArrowLeft' ? now - STEP_KEY_INCREMENT
      : e.key === 'Home' ? 0
      : e.key === 'End' ? 1
      : null;
    if (next === null) return;
    e.preventDefault();
    paramStore.send(LFO_STEP_RAW_BASE + i, Math.max(0, Math.min(1, next)));
  }
  // The drawn table of LFO 1, one with the large canvas of the modulation
  // panel (params/lfoDraw.ts, #539).
  let drawPoints = $derived(drawTable());
  let lastDrawIndex: number | null = null;
  let drawing = $state(false);
  // Chaos reaches the cutoff through a slot of the matrix that routes source 2
  // (chaos) to target 0 (cutoff): the one that does, or none until the
  // button below makes one in a free slot (#539: opening the tab wrote slot
  // 0, and its amount knob wrote slot 0 whatever was there).
  const CHAOS_SOURCE = 2;
  const CUTOFF_TARGET = 0;
  let chaosSlot = $derived(slotsOfRoute(matrixNow, MOD_MATRIX_SLOT_COUNT, CHAOS_SOURCE, CUTOFF_TARGET)[0] ?? -1);
  const CHAOS_ROUTE = [CHAOS_SOURCE, CUTOFF_TARGET, 2.0];
  /** The first slot of the matrix without an amount is free; -1 when none is. */
  let freeSlot = $derived(firstFreeSlot(matrixNow, MOD_MATRIX_SLOT_COUNT));
  let freeSlotParams = $derived(freeSlot < 0 ? [] : [0, 1, 2].map((field) => slotParam(freeSlot, field)));
  function routeChaosToCutoff(): void {
    freeSlotParams.forEach((id, field) => paramStore.send(id, CHAOS_ROUTE[field]));
  }
  const readChaosType = () => Math.min(3, Math.max(0, Math.round(paramStore.stored(P.chaos_type, 0)))); // 0=Lorenz, 1=Roessler, 2=Henon, 3=RandomWalk
  let chaosType = $state(readChaosType());
  follow(readChaosType, (v) => (chaosType = v));
  let chaosAmount = $state(2.0);
  let chaosRate = $state(paramStore.stored(P.chaos_rate, 1.0) || 1.0);

  let drawPath = $derived.by(() => {
    return drawPoints.map((pt: number, i: number) =>
      `${i === 0 ? 'M' : 'L'} ${i * 10},${80 - pt * 70}`
    ).join(' ');
  });

  /** Drawing plays the drawn table: the LFO takes the waveform Draw. */
  function useDrawWaveform(): void {
    if (lfoStates[activeLfo].waveform !== 'Draw') {
      updateLfoState({ waveform: 'Draw' });
      paramStore.send(ids.waveform, lfoWaveValue('Draw'));
    }
  }
  function drawPreset(values: readonly number[]): void {
    useDrawWaveform();
    setDrawTable(values);
  }

  interface LfoState {
    waveform: string;
    rate: number;
    depth: number;
    sync: boolean;
    ratio: string;
    retrigger: string;
    polarity: string;
    fadeIn: number;
    phaseOffset: number;
    morph: number;
    audio: boolean;
    keytrack: number;
  }

  function defaultLfo(): LfoState {
    return {
      waveform: 'Sine',
      rate: 1,
      depth: 0.5,
      sync: false,
      ratio: '1/1',
      retrigger: 'Free',
      polarity: 'Bi',
      fadeIn: 0,
      phaseOffset: 0,
      morph: 0,
      audio: false,
      keytrack: 0,
    };
  }

  // The first LFO of a layer is the one the engine has (parameters 50 to 59).
  // It starts from what the parameter store knows, see OscSection.
  function storedLfo(layer: number): LfoState {
    const int = (id: number): number => Math.round(paramStore.storedIn(layer, id, 0));
    const fallback = defaultLfo();
    return {
      waveform: LFO_WAVE_NAMES[int(50)] ?? fallback.waveform,
      rate: paramStore.storedIn(layer, P.lfo_rate, fallback.rate),
      depth: paramStore.storedIn(layer, P.lfo_depth, fallback.depth),
      sync: int(53) >= 1,
      ratio: POLY_RATIOS[int(54)] ?? fallback.ratio,
      retrigger: RETRIGGER_MODES[int(55)] ?? fallback.retrigger,
      polarity: POLARITY_MODES[int(57)] ?? fallback.polarity,
      fadeIn: paramStore.storedIn(layer, P.lfo_fade_in, fallback.fadeIn),
      phaseOffset: paramStore.storedIn(layer, P.lfo_phase_offset, fallback.phaseOffset),
      morph: paramStore.storedIn(layer, P.lfo_morph, fallback.morph),
      audio: int(P.lfo_audio) >= 1,
      keytrack: paramStore.storedIn(layer, P.lfo_keytrack, fallback.keytrack),
    };
  }

  // The second LFO of a layer: the engine has one in each layer, as it has
  // the first (it was read from the layer shown and given to all four).
  function storedSecondLfo(layer: number): LfoState {
    const at = (id: number, fallback: number): number => paramStore.storedIn(layer, id, fallback);
    const int = (id: number): number => Math.round(at(id, 0));
    const fallback = defaultLfo();
    return {
      waveform: LFO_WAVE_NAMES[int(P.lfo2_waveform)] ?? fallback.waveform,
      rate: at(P.lfo2_rate, fallback.rate),
      depth: at(P.lfo2_depth, 0),
      sync: int(P.lfo2_sync) >= 1,
      ratio: POLY_RATIOS[int(P.lfo2_ratio)] ?? fallback.ratio,
      retrigger: RETRIGGER_MODES[int(P.lfo2_retrigger)] ?? fallback.retrigger,
      polarity: POLARITY_MODES[int(P.lfo2_polarity)] ?? fallback.polarity,
      fadeIn: at(P.lfo2_fade_in, fallback.fadeIn),
      phaseOffset: at(P.lfo2_phase_offset, fallback.phaseOffset),
      morph: at(P.lfo2_morph, fallback.morph),
      audio: int(P.lfo2_audio) >= 1,
      keytrack: at(P.lfo2_keytrack, fallback.keytrack),
    };
  }

  // ... and both follow it (follow.svelte.ts): a waveform, sync or polarity
  // another client, MIDI or the scene morph set is shown.
  const readAllLfos = () =>
    Array.from({ length: LAYER_COUNT }, (_, layer) =>
      Array.from({ length: LFO_COUNT }, (_, lfo) => (lfo === 0 ? storedLfo(layer) : storedSecondLfo(layer))));
  let allLayerLfos = $state(readAllLfos());
  follow(readAllLfos, (v) => (allLayerLfos = v));

  let activeDrawer = $state<DrawerTarget>(untrack(() => drawer));
  let activeLfo = $state(untrack(() => (lfo === 1 ? 1 : 0)));
  let layerOffset = $derived(layerStore.active * LAYER_STRIDE);
  // The parameters of the chosen LFO. The four tabs used to send all to the
  // first LFO: choosing a tab overwrote it, and the second could not be set.
  let ids = $derived(activeLfo === 0
    ? {
        waveform: P.lfo_waveform + layerOffset, rate: P.lfo_rate + layerOffset, depth: P.lfo_depth + layerOffset,
        sync: P.lfo_sync + layerOffset, ratio: P.lfo_ratio + layerOffset, retrigger: P.lfo_retrigger + layerOffset,
        fadeIn: P.lfo_fade_in + layerOffset, polarity: P.lfo_polarity + layerOffset,
        phaseOffset: P.lfo_phase_offset + layerOffset, morph: P.lfo_morph + layerOffset,
        audio: P.lfo_audio + layerOffset, keytrack: P.lfo_keytrack + layerOffset,
      }
    : {
        waveform: P.lfo2_waveform, rate: P.lfo2_rate, depth: P.lfo2_depth,
        sync: P.lfo2_sync, ratio: P.lfo2_ratio, retrigger: P.lfo2_retrigger,
        fadeIn: P.lfo2_fade_in, polarity: P.lfo2_polarity,
        phaseOffset: P.lfo2_phase_offset, morph: P.lfo2_morph,
        audio: P.lfo2_audio, keytrack: P.lfo2_keytrack,
      });
  const readLfoBus = () => (Math.round(paramStore.stored(P.lfo_bus, 0)) >= 1 ? 1 : 0);
  let lfoBus = $state(readLfoBus());
  follow(readLfoBus, (v) => (lfoBus = v));
  let lfoStates = $derived(allLayerLfos[layerStore.active]);

  let waveform = $derived(lfoStates[activeLfo].waveform);
  let knobRate = $state(1);
  let knobDepth = $state(0.5);
  let knobFadeIn = $state(0);
  let knobPhaseOffset = $state(0);
  let knobMorph = $state(0);
  let knobKeytrack = $state(0);
  let sync = $derived(lfoStates[activeLfo].sync);
  let ratio = $derived(lfoStates[activeLfo].ratio);
  // At audio rate the same knob runs from 2.5 Hz to 5 kHz (param.zig, AUDIO_RATE_FACTOR); a synced LFO keeps the beat.
  let audio = $derived(lfoStates[activeLfo].audio);
  let rateFormat = $derived(audio && !sync ? audioRate : undefined);
  let rateHint = $derived(!sync && knobKeytrack > 0 ? 'This is the rate at C4: it follows the key played last.' : '');
  let keytrackHint = $derived(sync
    ? 'No effect while the LFO follows the beat (BPM).'
    : 'How far the rate follows the key played last: 0 not at all, 1 an octave an octave, C4 the pivot. In a chord every note gets that rate.');
  const AUDIO_HINT = 'Audio rate: the LFO runs 250 times as fast, 2.5 Hz to 5 kHz. Cutoff and pitch follow it at every sample; '
    + 'every other target gets its average. The string, Granular and Spectral keep their pitch.';
  let retrigger = $derived(lfoStates[activeLfo].retrigger);
  let polarity = $derived(lfoStates[activeLfo].polarity);

  function focusLinkedPanel(label: string): void {
    document.querySelector<HTMLElement>(`[aria-label="${label}"]`)?.scrollIntoView({
      block: 'nearest',
      behavior: 'smooth',
    });
  }

  function setDrawer(target: DrawerTarget): void {
    activeDrawer = target;
    ondrawerchange?.(target);
    if (target === 'mseg') focusLinkedPanel('MSEG Editor');
    if (target === 'matrix') focusLinkedPanel('Modulation Matrix');
    // A tab shows; it changes nothing (#539). The waveform is chosen in its
    // select (Step, Draw among them), chaos is routed by its button.
  }

  const drawerStatus = $derived.by(() => {
    switch (activeDrawer) {
      case 'step':
        return 'STEP GRID';
      case 'draw':
        return 'DRAW CURVE';
      case 'chaos':
        return 'CHAOS MODE';
      case 'mseg':
        return 'LINKED MSEG';
      case 'matrix':
        return 'LINKED MATRIX';
      default:
        return waveform.toUpperCase();
    }
  });

  $effect(() => {
    const li = layerStore.active;
    const ai = activeLfo;
    untrack(() => {
      const state = allLayerLfos[li][ai];
      knobRate = state.rate;
      knobDepth = state.depth;
      knobFadeIn = state.fadeIn;
      knobPhaseOffset = state.phaseOffset;
      knobMorph = state.morph;
      knobKeytrack = state.keytrack;
    });
  });

  $effect(() => {
    const rate = knobRate;
    const depth = knobDepth;
    const fadeIn = knobFadeIn;
    const phaseOffset = knobPhaseOffset;
    const morph = knobMorph;
    const keytrack = knobKeytrack;
    untrack(() => {
      updateLfoState({ rate, depth, fadeIn, phaseOffset, morph, keytrack });
    });
  });

  function setRetrigger(mode: string): void {
    updateLfoState({ retrigger: mode });
    paramStore.send(ids.retrigger, RETRIGGER_MODES.indexOf(mode as typeof RETRIGGER_MODES[number]));
  }

  function setPolarity(mode: string): void {
    updateLfoState({ polarity: mode });
    paramStore.send(ids.polarity, POLARITY_MODES.indexOf(mode as typeof POLARITY_MODES[number]));
  }

  function updateLfoState(update: Partial<LfoState>): void {
    const li = layerStore.active;
    const ai = activeLfo;
    allLayerLfos = allLayerLfos.map((layer, layerIdx) => {
      if (layerIdx !== li) return layer;
      return layer.map((lfo, lfoIdx) => {
        if (lfoIdx !== ai) return lfo;
        return { ...lfo, ...update };
      });
    });
  }

  function onWaveformChange(newWaveform: string): void {
    // Step and Draw show their editors; the other waveforms the LFO.
    const view: DrawerTarget = newWaveform === 'Step' ? 'step' : newWaveform === 'Draw' ? 'draw' : 'lfo';
    activeDrawer = view;
    ondrawerchange?.(view);
    updateLfoState({ waveform: newWaveform });
    paramStore.send(ids.waveform, lfoWaveValue(newWaveform));
  }

  function toggleSync(): void {
    const newSync = !lfoStates[activeLfo].sync;
    updateLfoState({ sync: newSync });
    paramStore.send(ids.sync, newSync ? 1 : 0);
  }

  function toggleAudio(): void {
    const on = !lfoStates[activeLfo].audio;
    updateLfoState({ audio: on });
    paramStore.send(ids.audio, on ? 1 : 0);
  }

  function setRatio(newRatio: string): void {
    updateLfoState({ ratio: newRatio });
    paramStore.send(ids.ratio, POLY_RATIOS.indexOf(newRatio as typeof POLY_RATIOS[number]));
  }

  // On and off: the depth of the LFO that is shown.
  let lfoOn = $derived(paramStore.stored(ids.depth, 0) > 0.0005);
  let depthBefore = $state([0.5, 0.5]);
  function toggleLfoOn(): void {
    const depth = paramStore.stored(ids.depth, 0);
    if (depth > 0.0005) {
      depthBefore[activeLfo] = depth;
      paramStore.send(ids.depth, 0);
    } else {
      paramStore.send(ids.depth, depthBefore[activeLfo] > 0.0005 ? depthBefore[activeLfo] : 0.5);
    }
  }

  function selectLfo(idx: number): void {
    // Choosing an LFO shows it; it sends nothing.
    activeLfo = idx;
    onlfochange?.(idx);
  }

  const PREVIEW_W = 300;
  const PREVIEW_H = 80;
  const PREVIEW_STEPS = 120;

  const wavePath = $derived.by(() => {
    const pts: string[] = [];
    for (let i = 0; i <= PREVIEW_STEPS; i++) {
      const t = i / PREVIEW_STEPS;
      let y = lfoWaveAt(waveform, t);

      if (activeDrawer === 'step') {
        // The steps the LFO runs through (#527); it drew a staircase of a
        // sine whatever the steps were.
        y = stepValues[Math.min(stepCount - 1, Math.floor(t * stepCount))] * 2 - 1;
      } else if (activeDrawer === 'draw') {
        y = lfoWaveAt(waveform, t) * 0.65 + Math.sin(t * Math.PI * 4 + 0.4) * 0.2 + Math.sin(t * Math.PI * 1.5) * 0.15;
      } else if (activeDrawer === 'chaos') {
        y = Math.sin(Math.floor(t * 12) * 3.2 + 0.7) * 0.65 + Math.cos(Math.floor(t * 20) * 1.9) * 0.35;
      }

      const px = t * PREVIEW_W;
      const py = PREVIEW_H / 2 - y * (PREVIEW_H / 2 - 4);
      pts.push(`${i === 0 ? 'M' : 'L'} ${px.toFixed(1)},${py.toFixed(1)}`);
    }
    return pts.join(' ');
  });
</script>

<section class="lfo-section" aria-label="LFO">
  <div class="lfo-shell">
    <div class="drawer-strip" role="tablist" aria-label="LFO Drawer">
      {#each DRAWER_ITEMS as item}
        <button
          class="drawer-btn"
          class:active={activeDrawer === item.id}
          role="tab"
          aria-selected={activeDrawer === item.id}
          data-testid="tab-lfo-{item.id}"
          onclick={() => setDrawer(item.id)}
        >{item.label}</button>
      {/each}
    </div>

    <div class="lfo-panel">
      <div class="lfo-header">
        <div class="lfo-title-row">
          <h3 class="section-title" data-section="mod">LFO</h3>
          <span class="drawer-status">{drawerStatus}</span>
        </div>
        <div class="lfo-selector" role="radiogroup" aria-label="LFO Instance">
          {#each Array(LFO_COUNT) as _, i (i)}
            <button
              class="lfo-sel-btn"
              class:active={activeLfo === i}
              role="radio"
              aria-checked={activeLfo === i}
              aria-label="LFO {i + 1}"
              data-testid="radio-lfo-{i + 1}"
              onclick={() => selectLfo(i)}
            >{i + 1}</button>
          {/each}
        </div>
        <!-- On and off is the depth: off puts it to nothing, on brings back what it was. (This switch stood in an "LFO" box of the FX chain.) -->
        <button
          class="mini-btn lfo-on-btn"
          class:active={lfoOn}
          aria-label="LFO {activeLfo + 1} on"
          aria-pressed={lfoOn}
          title={lfoOn ? 'On: click to put the depth to nothing' : 'Off: click to bring the depth back'}
          data-testid="btn-lfo-on"
          data-param-id={ids.depth} data-value="on" data-off={0}
          onclick={toggleLfoOn}
        >{lfoOn ? 'ON' : 'OFF'}</button>
        <select
          class="wave-select"
          value={waveform}
          aria-label="LFO Waveform"
          data-testid="select-lfo-waveform"
          data-param-id={ids.waveform}
          onchange={(e) => onWaveformChange((e.target as HTMLSelectElement).value)}
        >
          {#each LFO_WAVES as wave}
            <option data-value={lfoWaveValue(wave)} value={wave}>{wave}</option>
          {/each}
        </select>
        <div class="retrig-group" role="radiogroup" aria-label="Retrigger Mode">
          {#each RETRIGGER_MODES as mode, m}
            <button class="mini-btn" role="radio" aria-checked={retrigger === mode} class:active={retrigger === mode} data-testid="radio-lfo-retrig-{mode.toLowerCase()}" data-param-id={ids.retrigger} data-value={m} onclick={() => setRetrigger(mode)}>{mode}</button>
          {/each}
        </div>
        <div class="polar-group" role="radiogroup" aria-label="Polarity">
          {#each POLARITY_MODES as mode, m}
            <button class="mini-btn" role="radio" aria-checked={polarity === mode} class:active={polarity === mode} data-testid="radio-lfo-polar-{mode.toLowerCase()}" data-param-id={ids.polarity} data-value={m} onclick={() => setPolarity(mode)}>{mode}</button>
          {/each}
        </div>
        <button
          class="sync-toggle"
          class:active={sync}
          aria-pressed={sync}
          aria-label="Tempo Sync"
          data-testid="btn-lfo-sync"
          data-param-id={ids.sync} data-value={1} data-off={0}
          onclick={toggleSync}
        >
          {sync ? 'BPM' : 'FREE'}
        </button>
        {#if sync}
          <select
            class="ratio-select"
            value={ratio}
            aria-label="Polyrhythmic Ratio"
            data-testid="select-lfo-ratio"
            data-param-id={ids.ratio}
            onchange={(e) => setRatio((e.target as HTMLSelectElement).value)}
          >
            {#each POLY_RATIOS as entry, r}
              <option data-value={r} value={entry}>{entry}</option>
            {/each}
          </select>
        {/if}
        <button
          class="audio-toggle"
          class:active={audio}
          class:idle={sync}
          aria-pressed={audio}
          aria-label="LFO {activeLfo + 1} at audio rate"
          title={sync
            ? 'No effect while the LFO follows the beat (BPM). Set it to FREE first.'
            : AUDIO_HINT}
          data-testid="btn-lfo-audio"
          data-param-id={ids.audio} data-value={1} data-off={0}
          onclick={toggleAudio}
        >AUDIO</button>
      </div>

      {#if activeDrawer === 'lfo'}
        <!-- LFO: Waveform preview + Knobs -->
        <div class="lfo-body">
          <div class="wave-preview">
            <svg viewBox="0 0 {PREVIEW_W} {PREVIEW_H}" class="wave-svg" aria-hidden="true">
              <line x1="0" y1={PREVIEW_H / 2} x2={PREVIEW_W} y2={PREVIEW_H / 2} stroke="var(--border-subtle)" stroke-width="0.5" />
              <path d={wavePath} fill="none" stroke="var(--color-mod)" stroke-width="1.5" stroke-linecap="round" />
            </svg>
          </div>
          <div class="knob-row six">
            <!-- Each LFO has its own two knobs: one knob for two parameters would show the value of the LFO left behind for a moment. -->
            {#if activeLfo === 1}
              <Knob label="LFO 2 Rate" displayLabel="Rate" paramId={ids.rate} min={0.01} max={20} scale="log" bind:value={knobRate} unit="Hz" format={rateFormat} hint={rateHint} color="var(--color-mod)" defaultValue={1} />
              <Knob label="LFO 2 Depth" displayLabel="Depth" paramId={ids.depth} min={0} max={1} bind:value={knobDepth} color="var(--color-mod)" defaultValue={0} />
              <div class:idle={sync}>
                <Knob label="LFO 2 Keytrack" displayLabel="Key" paramId={ids.keytrack} min={0} max={1} bind:value={knobKeytrack} hint={keytrackHint} color="var(--color-mod)" defaultValue={0} />
              </div>
            {:else}
              <Knob label="LFO Rate" displayLabel="Rate" paramId={ids.rate} min={0.01} max={20} scale="log" bind:value={knobRate} unit="Hz" format={rateFormat} hint={rateHint} color="var(--color-mod)" defaultValue={1} />
              <Knob label="LFO Depth" displayLabel="Depth" paramId={ids.depth} min={0} max={1} bind:value={knobDepth} color="var(--color-mod)" defaultValue={0} />
              <div class:idle={sync}>
                <Knob label="LFO Keytrack" displayLabel="Key" paramId={ids.keytrack} min={0} max={1} bind:value={knobKeytrack} hint={keytrackHint} color="var(--color-mod)" defaultValue={0} />
              </div>
            {/if}
            <Knob label="LFO Fade In" displayLabel="Fade In" paramId={ids.fadeIn} min={0} max={5} bind:value={knobFadeIn} unit="s" color="var(--color-mod)" defaultValue={0} />
            <Knob label="LFO Phase" displayLabel="Phase" paramId={ids.phaseOffset} min={0} max={1} bind:value={knobPhaseOffset} color="var(--color-mod)" defaultValue={0} />
            <Knob label="LFO Morph" displayLabel="Morph" paramId={ids.morph} min={0} max={1} bind:value={knobMorph} color="var(--color-mod)" defaultValue={0} />
          </div>
          <div class="lfo-bottom-row">
            <div class="dest-matrix" role="group" aria-label="LFO Destinations">
              {#each DESTINATIONS as dest, i}
                <button class="dest-dot" class:active={destOn(i)} aria-pressed={destOn(i)}
                  disabled={activeLfo !== 0 || destWrites[i].length === 0}
                  title={activeLfo !== 0 ? 'These are the routes of LFO 1. LFO 2 is routed in the matrix (row LFO 2).' : destWrites[i].length === 0 ? 'The matrix is full' : `LFO 1 to ${dest}`}
                  data-testid="btn-lfo-dest-{dest.toLowerCase()}"
                  data-param-id={destWrites[i].map(([id]) => id).join(' ') || undefined}
                  data-value="{LFO_SOURCE} {i} on" data-off="-1 {i} 0"
                  onclick={() => destWrites[i].forEach(([id, value]) => paramStore.send(id, value))}>{dest}</button>
              {/each}
            </div>
            <div class="lfo-bus" role="group" aria-label="LFO Bus">
              <span class="bus-label">Bus:</span>
              <!-- The first LFO moves the rate of the second by up to half. (This select used to write into the waveform of the second LFO.) -->
              <select class="bus-select" aria-label="Bus Source" data-testid="select-lfo-bus" data-param-id={P.lfo_bus}
                onchange={(e) => { lfoBus = parseInt((e.target as HTMLSelectElement).value); paramStore.send(P.lfo_bus, lfoBus); }}>
                <option data-value={0} value="0" selected={lfoBus === 0}>Off</option>
                <option data-value={1} value="1" selected={lfoBus === 1}>LFO1→2</option>
              </select>
            </div>
          </div>
        </div>
      {:else if activeDrawer === 'mseg'}
        <div class="drawer-content">
          <div class="drawer-hint">MSEG editor is focused below.</div>
        </div>
      {:else if activeDrawer === 'matrix'}
        <div class="drawer-content">
          <div class="drawer-hint">Mod Matrix is focused below.</div>
        </div>
      {:else if activeDrawer === 'step'}
        <div class="drawer-content">
          <div class="step-header">
            <h3 class="section-title" data-section="mod">STEP SEQ</h3>
            <span class="step-info">{stepCount} steps</span>
            <button class="mini-btn" aria-label="8 steps" aria-pressed={stepCount === 8} class:active={stepCount === 8} data-testid="btn-step-count-8" data-param-id={P.lfo_step_count} data-value={8} onclick={() => setStepCount(8)}>8</button>
            <button class="mini-btn" aria-label="16 steps" aria-pressed={stepCount === 16} class:active={stepCount === 16} data-testid="btn-step-count-16" data-param-id={P.lfo_step_count} data-value={16} onclick={() => setStepCount(16)}>16</button>
          </div>
          <div class="step-grid" role="group" aria-label="Step Sequencer">
            {#each Array(stepCount) as _, i (i)}
              <div
                class="step-bar-wrapper"
                role="slider"
                tabindex="0"
                aria-label="Step {i + 1}"
                aria-valuemin={0}
                aria-valuemax={1}
                aria-valuenow={stepValues[i]}
                data-testid="cell-step-{i}"
                data-param-id={LFO_STEP_RAW_BASE + i}
                onpointerdown={(e) => setStep(i, e)}
                onkeydown={(e) => stepKey(i, e)}
              >
                <div class="step-bar" style:height="{stepValues[i] * 100}%"></div>
              </div>
            {/each}
          </div>
          <!-- Rate/Depth controls are in FX Chain LFO box -->
        </div>
      {:else if activeDrawer === 'draw'}
        <div class="drawer-content">
          <div class="draw-header">
            <h3 class="section-title" data-section="mod">DRAW LFO</h3>
            <button class="mini-btn" data-testid="btn-draw-clear" data-param-id={DRAW_PARAMS} data-moves={ids.waveform} data-value={DRAW_SHAPES.clear.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.clear)}>Clear</button>
            <button class="mini-btn" data-testid="btn-draw-sine" data-param-id={DRAW_PARAMS} data-moves={ids.waveform} data-value={DRAW_SHAPES.sine.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.sine)}>Sine</button>
            <button class="mini-btn" data-testid="btn-draw-saw" data-param-id={DRAW_PARAMS} data-moves={ids.waveform} data-value={DRAW_SHAPES.saw.join(' ')} onclick={() => drawPreset(DRAW_SHAPES.saw)}>Saw</button>
          </div>
          <!-- svelte-ignore a11y_no_static_element_interactions -->
          <div class="draw-canvas" data-testid="canvas-lfo-draw" data-param-id={DRAW_PARAMS} data-moves={ids.waveform} data-shown={drawPoints.join(' ')}
            onpointerdown={(e) => {
              drawing = true;
              useDrawWaveform();
              const p = pointAt(e, e.currentTarget);
              drawStroke(null, p.index, p.value);
              lastDrawIndex = p.index;
              e.currentTarget.setPointerCapture(e.pointerId);
            }}
            onpointermove={(e) => {
              if (!drawing) return;
              const p = pointAt(e, e.currentTarget);
              drawStroke(lastDrawIndex, p.index, p.value);
              lastDrawIndex = p.index;
            }}
            onpointerup={() => { drawing = false; lastDrawIndex = null; }}
          >
            <svg viewBox="0 0 640 160" class="draw-svg">
              <line x1="0" y1="80" x2="640" y2="80" stroke="var(--border-subtle)" stroke-width="0.5"/>
              <path d={drawPath} fill="none" stroke="var(--color-mod)" stroke-width="2"/>
              {#each drawPoints as pt, i}
                <circle cx={i * 10} cy={80 - pt * 70} r="3" fill="var(--color-mod)" opacity="0.4"/>
              {/each}
            </svg>
          </div>
          <!-- Rate/Depth controls are in FX Chain LFO box -->
        </div>
      {:else if activeDrawer === 'chaos'}
        <div class="drawer-content">
          <div class="chaos-header">
            <h3 class="section-title" data-section="mod">CHAOS</h3>
            <select class="wave-select" aria-label="Chaos Type" data-testid="select-chaos-type" data-param-id={P.chaos_type} value={chaosType} onchange={(e) => { chaosType = parseInt((e.target as HTMLSelectElement).value); paramStore.send(P.chaos_type, chaosType); }}>
              <option data-value={0} value={0}>Lorenz</option>
              <option data-value={1} value={1}>Roessler</option>
              <option data-value={2} value={2}>Henon</option>
              <option data-value={3} value={3}>Random Walk</option>
            </select>
          </div>
          <div class="knob-row">
            <Knob label="Chaos Rate" displayLabel="Rate" paramId={P.chaos_rate} min={0.1} max={20} scale="log" bind:value={chaosRate} unit="Hz" color="var(--color-mod)" defaultValue={1} />
            {#if chaosSlot >= 0}
              <Knob label="Chaos Amount" displayLabel="Amount" paramId={slotParam(chaosSlot, 2)} min={0} max={4} bind:value={chaosAmount} color="var(--color-mod)" defaultValue={2} />
            {:else}
              <button class="mini-btn" data-testid="btn-chaos-route-cutoff" aria-label="Route chaos to the cutoff"
                data-param-id={freeSlotParams.join(' ') || undefined} data-value={CHAOS_ROUTE.join(' ')} disabled={freeSlot < 0}
                title={freeSlot < 0 ? 'The matrix is full' : 'Route chaos to the cutoff'}
                onclick={routeChaosToCutoff}>→ CUTOFF</button>
            {/if}
          </div>
        </div>
      {/if}
    </div>
  </div>
</section>

<style>
/* ══ LFOSECTION ════════════════════════════════════════════
 * WAS: LFO mit 6 Drawer-Tabs (LFO/MSEG/MATRIX/STEP/DRAW/CHAOS)
 * STIL: .lfo-section, .drawer-strip, .lfo-panel, .knob-row
 * FIXIERT: Drawer-Strip 50px links, Panel rechts daneben. Knobs im LFO-Tab: Rate/Depth/FadeIn/Phase/Morph
 * BODY: Drawer-Tab Auswahl, Knob-Werte, Draw-Points, Step-Values
 * ══════════════════════════════════════════════════════════ */
  .lfo-section {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.375rem;
    box-shadow: var(--panel-shadow);
    height: 100%;
    overflow: hidden;
  }

  .lfo-shell {
    display: flex;
    gap: 0.375rem;
    height: 100%;
    min-height: 0;
  }

  .drawer-strip {
    display: flex;
    flex-direction: column;
    gap: 2px;
    /* "MATRIX" reached both edges of its button at 3.1rem. */
    width: 3.6rem;
    flex-shrink: 0;
  }

  .drawer-btn {
    flex: 1;
    min-height: 1.1rem;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.06em;
    cursor: pointer;
    transition: all 0.12s ease;
    padding: 0;
  }

  .drawer-btn:hover {
    color: var(--text-secondary);
    border-color: var(--border-glow);
  }

  .drawer-btn.active {
    background: color-mix(in srgb, var(--color-mod) 16%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 32%, transparent);
  }

  .lfo-panel {
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-width: 0;
    min-height: 0;
    flex: 1;
  }

  .lfo-header {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 0.375rem;
  }

  .lfo-title-row {
    display: flex;
    align-items: center;
    gap: 0.35rem;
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

  .drawer-status {
    padding: 0.08rem 0.35rem;
    border-radius: 999px;
    background: color-mix(in srgb, var(--color-mod) 14%, transparent);
    color: var(--color-mod);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.06em;
  }

  .drawer-hint {
    padding: 0.16rem 0.4rem;
    border-radius: 4px;
    background: color-mix(in srgb, var(--color-mod) 10%, transparent);
    border: 1px solid color-mix(in srgb, var(--color-mod) 20%, transparent);
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    line-height: 1.2;
  }

  .wave-select {
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0.1875rem 1.25rem 0.1875rem 0.4rem;
    font-size: 0.6875rem;
    font-family: 'Outfit', sans-serif;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 0.4rem center;
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .wave-select:focus-visible {
    outline: 1px solid var(--color-mod);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3), 0 0 8px color-mix(in srgb, var(--color-mod) 25%, transparent);
  }

  .wave-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .sync-toggle,
  .audio-toggle {
    background: var(--bg-recessed);
    color: var(--text-secondary);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0.1875rem 0.5rem;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .sync-toggle {
    margin-left: auto;
  }

  /* Both can be set while the LFO follows the beat, and do nothing until it is free again. */
  .idle {
    opacity: 0.45;
  }

  .sync-toggle:hover,
  .audio-toggle:hover {
    color: var(--text-primary);
    border-color: var(--border-glow);
  }

  .sync-toggle:focus-visible,
  .audio-toggle:focus-visible {
    outline: 1px solid var(--color-mod);
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-mod) 25%, transparent);
  }

  .sync-toggle.active,
  .audio-toggle.active {
    background: color-mix(in srgb, var(--color-mod) 15%, var(--bg-recessed));
    color: var(--color-mod);
    border-color: color-mix(in srgb, var(--color-mod) 30%, transparent);
    box-shadow: 0 0 10px color-mix(in srgb, var(--color-mod) 15%, transparent);
  }

  .lfo-body {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-height: 0;
  }

  .wave-preview {
    flex: 1;
    /* 30 px, not 40: with 40 the row of destinations below the knobs was
       cut off by the card (the rows added up to more than its height). */
    min-height: 30px;
    background: var(--viz-bg);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    overflow: hidden;
    display: flex;
    align-items: center;
  }

  .wave-svg {
    width: 100%;
    height: 100%;
    display: block;
  }

  .knob-row {
    display: flex;
    gap: 0.375rem;
    justify-content: center;
    flex-shrink: 0;
    flex-wrap: wrap;
  }

  /* Six stand in one row: with the gaps between them the sixth went to a row of its own, and what is under it out of sight. */
  .knob-row.six {
    display: grid;
    grid-template-columns: repeat(6, minmax(0, 1fr));
    justify-items: center;
    gap: 0;
  }

  /* A button in a row of knobs keeps its own height (the chaos route was
     stretched to a box as high as the knob). */
  .knob-row .mini-btn {
    align-self: center;
    padding: 0.25rem 0.6rem;
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
  }

  .retrig-group,
  .polar-group,
  .lfo-selector {
    display: flex;
    gap: 1px;
    background: var(--border-subtle);
    border-radius: 3px;
    overflow: hidden;
  }

  .mini-btn {
    padding: 0.125rem 0.35rem;
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    cursor: pointer;
    transition: all 0.15s ease;
    min-height: 1.15rem;
  }

  .mini-btn:hover {
    color: var(--text-primary);
  }

  .mini-btn.active {
    background: var(--bg-elevated);
    color: var(--color-mod);
  }

  .lfo-bottom-row {
    display: flex;
    gap: 0.375rem;
    align-items: center;
    flex-shrink: 0;
    flex-wrap: wrap;
  }

  .dest-matrix {
    display: flex;
    gap: 2px;
    flex-wrap: wrap;
  }

  .dest-dot:disabled {
    opacity: 0.35;
    cursor: default;
  }

  .dest-dot {
    min-width: 1.8rem;
    height: 1.2rem;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    cursor: pointer;
    transition: all 0.15s ease;
    padding: 0 0.25rem;
  }

  .dest-dot:hover {
    border-color: var(--color-mod);
  }

  .dest-dot.active {
    background: var(--color-mod);
    color: var(--bg-base);
    border-color: var(--color-mod);
  }

  .lfo-bus {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .bus-label {
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
  }

  .bus-select,
  .ratio-select {
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0.15rem 0.35rem;
    font-size: 0.625rem;
    font-family: 'JetBrains Mono', monospace;
    font-weight: 600;
    cursor: pointer;
  }

  .lfo-sel-btn {
    width: 1.35rem;
    height: 1.2rem;
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    cursor: pointer;
    transition: all 0.1s ease;
    padding: 0;
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .lfo-sel-btn.active {
    background: color-mix(in srgb, var(--color-mod) 20%, var(--bg-recessed));
    color: var(--color-mod);
  }

  .lfo-sel-btn:focus-visible,
  .ratio-select:focus-visible,
  .bus-select:focus-visible {
    outline: 1px solid var(--color-mod);
    outline-offset: -1px;
  }

  .drawer-content {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-height: 0;
  }

  .drawer-hint {
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    text-align: center;
    padding: 0.5rem;
    background: var(--bg-recessed);
    border-radius: 4px;
  }

  .step-header, .draw-header, .chaos-header {
    display: flex;
    align-items: center;
    gap: 0.5rem;
    flex-shrink: 0;
  }

  .step-info {
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
  }

  .step-grid {
    flex: 1;
    display: flex;
    gap: 2px;
    align-items: flex-end;
    min-height: 0;
  }

  .step-bar-wrapper {
    flex: 1;
    height: 100%;
    background: var(--bg-recessed);
    border-radius: 2px;
    position: relative;
    cursor: pointer;
    display: flex;
    align-items: flex-end;
  }

  .step-bar {
    width: 100%;
    background: var(--color-mod);
    border-radius: 2px;
    opacity: 0.6;
    transition: height 0.05s;
  }

  .draw-canvas {
    flex: 1;
    min-height: 0;
    background: var(--viz-bg);
    border-radius: 4px;
    cursor: crosshair;
  }

  .draw-svg {
    width: 100%;
    height: 100%;
  }
</style>
