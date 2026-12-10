<script lang="ts">
  import { P } from '$lib/params/engine';
  import Knob from './Knob.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import { layerStore, LAYER_COUNT, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { sampleFilesStore } from '$lib/stores/sample-files.svelte';

  let { onenginechange }: { onenginechange?: (engines: string[]) => void } = $props();

  const ENGINES = [
    'Subtraktiv', 'FM', 'Wavetable', 'Granular', 'Spectral',
    'Physical', 'Phase Distortion', 'Formant', 'Sample',
    'Neural', 'Genetic',
  ] as const;
  const NOT_WHOLE: Partial<Record<(typeof ENGINES)[number], { label: string; title: string }>> = {
    Neural: { label: 'Neural (not connected)', title: 'Not connected yet: the neural engine has no model to play; it stays selectable' },
    Genetic: { label: 'Genetic (editor not connected)', title: 'Plays the genome of the preset, or the default one. Its genes have no controls here yet' },
  };
  // What an engine takes of the oscillator's shaping (engine.zig, the
  // branches of the voice loop): the engines that make their own sound go
  // past warps and unison; Phase Distortion takes unison but no warps; noise
  // no unison. Their controls were shown and did nothing (#539).
  // Genetic reads its genome's table the wavetable's way (engine.zig
  // osc*_is_wt): warps, unison and the WT controls act on it as on Wavetable.
  const OWN_SOUND = new Set<string>(['FM', 'Granular', 'Spectral', 'Physical', 'Formant', 'Sample', 'Neural']);
  function takesWarps(i: number): boolean {
    return !OWN_SOUND.has(oscEngines[i]) && oscEngines[i] !== 'Phase Distortion';
  }
  function takesUnison(i: number): boolean {
    return !OWN_SOUND.has(oscEngines[i]) && !(oscEngines[i] === 'Subtraktiv' && oscWaveforms[i] === 'Noise');
  }
  // Engine param values: 0..5 stay reserved for subtractive waveforms.
  // Specialized engines start at 6 so square/noise/supersaw remain addressable.
  const ENGINE_PARAM_MAP = [0, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] as const;


  // WP-186: Waveform selection for Subtraktiv engine
  const WAVEFORMS = ['Sine', 'Saw', 'Square', 'Triangle', 'Noise', 'Supersaw'] as const;
  // WP-186: Noise color selection (only visible when waveform=Noise)
  const NOISE_COLORS = ['White', 'Pink', 'Brown'] as const;

  // Per-layer state. It starts from what the parameter store knows (the
  // engine reports its values after connecting and after a reset), so the
  // selects and toggles show the engine and not their own defaults.
  const OSCS = [0, 1, 2];
  function storedInt(id: number): number {
    return Math.round(paramStore.stored(id, 0));
  }
  /** A whole number of a parameter of the layer named (not the active one). */
  function storedIntIn(layer: number, id: number): number {
    return Math.round(paramStore.storedIn(layer, id, 0));
  }
  function storedEngine(layer: number, osc: number): string {
    const value = storedIntIn(layer, 10 + osc * 5);
    const index = (ENGINE_PARAM_MAP as readonly number[]).indexOf(value);
    return value >= 6 && index > 0 ? ENGINES[index] : 'Subtraktiv';
  }
  function storedWaveform(layer: number, osc: number): string {
    return WAVEFORMS[storedIntIn(layer, 10 + osc * 5)] ?? 'Sine';
  }
  function storedFlag(ids: readonly number[], layer: number, osc: number): boolean {
    return osc > 0 && storedIntIn(layer, ids[osc]) >= 1;
  }
  const STORED_SYNC_IDS = [0, P.osc2_sync, P.osc3_sync];
  const STORED_RING_IDS = [0, P.osc2_ring, P.osc3_ring];
  const STORED_PHASE_MODE_IDS = [P.osc1_phase_mode, P.osc2_phase_mode, P.osc3_phase_mode];
  // Each copy starts from the store and follows it (follow.svelte.ts).
  const perLayer = <T,>(of: (layer: number) => T): T[] => Array.from({ length: LAYER_COUNT }, (_, l) => of(l));
  const readEngines = () => perLayer((l) => OSCS.map((o) => storedEngine(l, o)));
  const readWaveforms = () => perLayer((l) => OSCS.map((o) => storedWaveform(l, o)));
  const readNoiseColor = () => perLayer((l) => OSCS.map(() => NOISE_COLORS[storedIntIn(l, 191)] ?? 'White'));
  const readSync = () => perLayer((l) => OSCS.map((o) => storedFlag(STORED_SYNC_IDS, l, o)));
  const readRing = () => perLayer((l) => OSCS.map((o) => storedFlag(STORED_RING_IDS, l, o)));
  const readPhaseMode = () => perLayer((l) => OSCS.map((o) => Math.min(2, Math.max(0, storedIntIn(l, STORED_PHASE_MODE_IDS[o]))))); // 0=Fixed, 1=Random, 2=Free
  let allEngines = $state(readEngines());
  let allWaveforms = $state(readWaveforms());
  let allNoiseColor = $state(readNoiseColor());
  let allSync = $state(readSync());
  let allRing = $state(readRing());
  let allPhaseMode = $state(readPhaseMode());
  follow(readEngines, (v) => (allEngines = v));
  follow(readWaveforms, (v) => (allWaveforms = v));
  follow(readNoiseColor, (v) => (allNoiseColor = v));
  follow(readSync, (v) => (allSync = v));
  follow(readRing, (v) => (allRing = v));
  follow(readPhaseMode, (v) => (allPhaseMode = v));

  // Derived for active layer
  let oscEngines = $derived(allEngines[layerStore.active]);
  let oscSync = $derived(allSync[layerStore.active]);
  let oscRing = $derived(allRing[layerStore.active]);
  // PWM is a warp of the engine (mode 4): the button shows whether a slot of
  // the oscillator has it and puts it in or takes it out (#539: it only lit
  // up and sent nothing).
  let oscPwm = $derived(OSCS.map((osc) => allWarpMode[layerStore.active][osc].includes(WARP_PWM)));
  let oscPhaseMode = $derived(allPhaseMode[layerStore.active]);
  let oscWaveforms = $derived(allWaveforms[layerStore.active]);
  let oscNoiseColor = $derived(allNoiseColor[layerStore.active]);
  let showGranularControls = $derived(oscEngines.some((engine) => engine === 'Granular'));
  let showSpectralControls = $derived(oscEngines.some((engine) => engine === 'Spectral'));

  let layerOffset = $derived(layerStore.active * LAYER_STRIDE);

  function paramBase(oscIdx: number): number {
    return 10 + oscIdx * 5 + layerOffset;
  }

  function onEngineChange(oscIdx: number): void {
    const engineIndex = ENGINES.indexOf(oscEngines[oscIdx] as typeof ENGINES[number]);
    if (oscEngines[oscIdx] === 'Subtraktiv') {
      // Send waveform value (not ENGINE_PARAM_MAP which is always 0=sine)
      const wfIndex = WAVEFORMS.indexOf(oscWaveforms[oscIdx] as typeof WAVEFORMS[number]);
      paramStore.send(paramBase(oscIdx), Math.max(0, wfIndex));
    } else {
      paramStore.send(paramBase(oscIdx), ENGINE_PARAM_MAP[engineIndex]);
    }
    onenginechange?.([...oscEngines]);
  }

  function onWaveformChange(oscIdx: number): void {
    const wfIndex = WAVEFORMS.indexOf(oscWaveforms[oscIdx] as typeof WAVEFORMS[number]);
    paramStore.send(paramBase(oscIdx), Math.max(0, wfIndex));
  }

  // The way between the key frames of the wavetable: fading from one to
  // the next, or travelling along the transport between them (engine
  // parameter 215, one for the whole instrument like the frame position).
  const WT_MORPH_PARAM = P.wt_morph;
  const WT_MORPHS = ['Fade', 'Travel'] as const;
  // A new sound travels (the engine's default).
  const readWtMorph = () => Math.min(1, Math.max(0, Math.round(paramStore.stored(WT_MORPH_PARAM, 1))));
  let wtMorph = $state(readWtMorph());
  follow(readWtMorph, (v) => (wtMorph = v));
  function onWtMorphChange(e: Event): void {
    wtMorph = Number((e.target as HTMLSelectElement).value);
    paramStore.send(WT_MORPH_PARAM, wtMorph);
  }

  // The first oscillator that plays noise: the noise's own controls stand there.
  let firstNoise = $derived(OSCS.findIndex((i) => oscEngines[i] === 'Subtraktiv' && oscWaveforms[i] === 'Noise'));
  // The physical string's pluck (WP-530): one colour a layer, from a
  // white burst (0, "Noise") to a 1/k spectrum (1, "Pluck"); its knob stands
  // with the first oscillator that plays the Physical engine.
  let firstPhysical = $derived(OSCS.findIndex((i) => oscEngines[i] === 'Physical'));
  let noiseStereo = $derived(paramStore.stored(P.noise_stereo + layerOffset, 0) >= 0.5);

  function onNoiseColorChange(oscIdx: number): void {
    const colorIndex = NOISE_COLORS.indexOf(oscNoiseColor[oscIdx] as typeof NOISE_COLORS[number]);
    paramStore.send(P.noise_color + layerOffset, Math.max(0, colorIndex));
  }


  // Dedicated ParamIDs for Sync/Ring (NOT offset-based — avoids collision with other OSC params)
  const SYNC_PARAM_IDS = [0, P.osc2_sync, P.osc3_sync]; // OSC1 has no sync, OSC2=34, OSC3=35
  const RING_PARAM_IDS = [0, P.osc2_ring, P.osc3_ring]; // OSC1 has no ring, OSC2=36, OSC3=37
  const PHASE_MODE_PARAM_IDS = [P.osc1_phase_mode, P.osc2_phase_mode, P.osc3_phase_mode]; // Per-OSC phase mode: 0=Fixed, 1=Random, 2=Free
  const PHASE_MODE_LABELS = ['FIX', 'RND', 'FREE'] as const;

  /** The warp slot that holds the PWM, else the one it goes into: a free slot, else the first. */
  function pwmSlot(slots: readonly number[]): number {
    if (slots.includes(WARP_PWM)) return slots.indexOf(WARP_PWM);
    return slots[0] === 0 ? 0 : slots[1] === 0 ? 1 : 0;
  }

  function toggleOscFlag(flag: 'sync' | 'ring' | 'pwm', idx: number): void {
    const li = layerStore.active;

    if (flag === 'sync') {
      if (idx === 0) return; // OSC1 cannot sync (it's the master)
      const arr = [...allSync[li]];
      arr[idx] = !arr[idx];
      allSync = allSync.map((s, i) => (i === li ? arr : s));
      paramStore.send(SYNC_PARAM_IDS[idx] + layerOffset, arr[idx] ? 1 : 0);
    } else if (flag === 'ring') {
      if (idx === 0) return; // OSC1 cannot ring (it's the carrier)
      const arr = [...allRing[li]];
      arr[idx] = !arr[idx];
      allRing = allRing.map((s, i) => (i === li ? arr : s));
      paramStore.send(RING_PARAM_IDS[idx] + layerOffset, arr[idx] ? 1 : 0);
    } else {
      const arr = allWarpMode[li].map((slots) => [...slots]);
      const slots = arr[idx];
      if (slots.includes(WARP_PWM)) {
        slots.forEach((mode, slot) => {
          if (mode !== WARP_PWM) return;
          slots[slot] = 0;
          paramStore.send(warpModeParamId(idx, slot), 0);
        });
      } else {
        // Heard at once.
        const slot = pwmSlot(slots);
        slots[slot] = WARP_PWM;
        paramStore.send(warpModeParamId(idx, slot), WARP_PWM);
        if (paramStore.stored(warpAmountParamId(idx, slot), 0) < 0.05) paramStore.send(warpAmountParamId(idx, slot), PWM_AMOUNT);
      }
      allWarpMode = allWarpMode.map((w, i) => (i === li ? arr : w));
    }
  }

  function setPhaseMode(oscIdx: number, mode: number): void {
    const li = layerStore.active;
    const arr = [...allPhaseMode[li]];
    arr[oscIdx] = mode;
    allPhaseMode = allPhaseMode.map((p, i) => (i === li ? arr : p));
    paramStore.send(PHASE_MODE_PARAM_IDS[oscIdx] + layerOffset, mode);
  }

  // Warp mode names for dropdown (WP-177)
  const WARP_MODES = [
    'None', 'Bend+', 'Bend−', 'Mirror', 'PWM', 'Quantize', 'PhaseDist',
    'Fold', 'Clip', 'BitCrush'
  ] as const;

  /** The warp PWM in the engine (dsp/warp.zig PhaseWarpMode.pwm) and the amount the button starts it with. */
  const WARP_PWM = 4;
  const PWM_AMOUNT = 0.5;

  // Warp ParamIDs: slot 1 = 140-145, slot 2 = 196-201
  const WARP_MODE_BASE = [140, 196] as const;
  const WARP_AMOUNT_BASE = [141, 197] as const;

  function warpModeParamId(oscIdx: number, slotIdx: number): number {
    return WARP_MODE_BASE[slotIdx] + oscIdx * 2;
  }

  function warpAmountParamId(oscIdx: number, slotIdx: number): number {
    return WARP_AMOUNT_BASE[slotIdx] + oscIdx * 2;
  }

  // Warp, cross modulation and unison curve are not per layer; like the
  // other selects they start from what the engine holds.
  const readWarpMode = () => perLayer((l) => OSCS.map((osc) => [storedIntIn(l, warpModeParamId(osc, 0)), storedIntIn(l, warpModeParamId(osc, 1))]));
  let allWarpMode = $state(readWarpMode());
  follow(readWarpMode, (v) => (allWarpMode = v));
  let oscWarpMode = $derived(allWarpMode[layerStore.active]);

  function onWarpModeChange(oscIdx: number, slotIdx: number, e: Event): void {
    const val = parseInt((e.target as HTMLSelectElement).value);
    const li = layerStore.active;
    const arr = allWarpMode[li].map((slots) => [...slots]);
    arr[oscIdx][slotIdx] = val;
    allWarpMode = allWarpMode.map((w, i) => (i === li ? arr : w));
    paramStore.send(warpModeParamId(oscIdx, slotIdx), val);
  }

  // Cross-Mod (WP-180)
  const XMOD_MODES = ['None', 'PM', 'RM', 'AM'] as const;
  const XMOD_MODE_PARAM_IDS = [0, P.osc2_xmod_mode, P.osc3_xmod_mode];   // OSC1=unused (source), OSC2=146, OSC3=149
  const XMOD_AMOUNT_PARAM_IDS = [0, P.osc2_xmod_amount, P.osc3_xmod_amount];  // OSC2=147, OSC3=150

  const readXmodMode = () => perLayer((l) => [0, storedIntIn(l, XMOD_MODE_PARAM_IDS[1]), storedIntIn(l, XMOD_MODE_PARAM_IDS[2])]);
  let allXmodMode = $state(readXmodMode());
  follow(readXmodMode, (v) => (allXmodMode = v));
  let oscXmodMode = $derived(allXmodMode[layerStore.active]);

  function onXmodModeChange(oscIdx: number, e: Event): void {
    const val = parseInt((e.target as HTMLSelectElement).value);
    const li = layerStore.active;
    const arr = [...allXmodMode[li]];
    arr[oscIdx] = val;
    allXmodMode = allXmodMode.map((w, i) => (i === li ? arr : w));
    paramStore.send(XMOD_MODE_PARAM_IDS[oscIdx], val);
  }

  // Unison (WP-182)
  const UNI_CURVE_LABELS = ['Linear', 'JP-8000', 'Vital', 'Random', 'Harmonic'] as const;
  const UNI_COUNT_IDS = [P.osc1_uni_count, P.osc2_uni_count, P.osc3_uni_count];
  // The sample engine (#530): six controls an oscillator, from its root on.
  const SMP_ROOT_IDS = [P.osc1_smp_root, P.osc2_smp_root, P.osc3_smp_root];
  const SMP = { root: 0, start: 1, loop: 2, loopStart: 3, loopEnd: 4, xfade: 5 } as const;
  const SMP_LOOP_LABELS = ['ONE SHOT', 'FORWARD', 'PING-PONG'] as const;
  const NOTE_NAMES = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'] as const;
  function noteName(midi: number): string {
    const n = Math.round(midi);
    return `${NOTE_NAMES[((n % 12) + 12) % 12]}${Math.floor(n / 12) - 1}`;
  }
  const readSmpLoop = () => OSCS.map((i) => Math.round(paramStore.stored(SMP_ROOT_IDS[i] + SMP.loop, 0)));
  const readSmpRoot = () => OSCS.map((i) => Math.round(paramStore.stored(SMP_ROOT_IDS[i] + SMP.root, 60)));
  let smpLoop = $state(readSmpLoop());
  let smpRoot = $state(readSmpRoot());
  follow(readSmpLoop, (v) => (smpLoop = v));
  follow(readSmpRoot, (v) => (smpRoot = v));
  /** Without a file the engine plays its built-in material (#530): rooted on C4,
   *  looped whole. Root, start and the loop act on a file only; they stay where they are, set
   *  for the next file, and say so. */
  const FILE_ONLY_TITLE = 'Only with a file: without one the built-in material plays, rooted on C4 and looped whole';
  const smpHasFile = (i: number) => !!sampleFilesStore.file(layerStore.active, i);
  /** The sound names a file the engine cannot read: the oscillator is silent until it is there again or another is loaded. */
  const smpMissing = (i: number) => sampleFilesStore.file(layerStore.active, i)?.missing === true;
  /** The path typed for each oscillator's file, until it is loaded. */
  let smpPath = $state<string[]>(['', '', '']);
  // The path field shows the file the engine holds, except while it is being typed in (#648
  // review): a path typed and not loaded, or the engine loading another (a preset, a second
  // window), no longer leaves the field naming a file the oscillator does not play.
  let smpEditing = $state<boolean[]>([false, false, false]);
  const smpEnginePath = (i: number): string => sampleFilesStore.file(layerStore.active, i)?.path ?? '';
  $effect(() => {
    for (let i = 0; i < 3; i++) {
      const held = smpEnginePath(i);  // tracked: the engine's file of this oscillator
      if (!smpEditing[i]) smpPath[i] = held;
    }
  });
  function sampleLength(i: number): string {
    const f = sampleFilesStore.file(layerStore.active, i);
    if (!f || f.rate <= 0) return '';
    return `${(f.frames / f.rate).toFixed(2)} s, ${(f.rate / 1000).toFixed(1)} kHz`;
  }
  const UNI_DETUNE_IDS = [P.osc1_uni_detune, P.osc2_uni_detune, P.osc3_uni_detune];
  const UNI_SPREAD_IDS = [P.osc1_uni_spread, P.osc2_uni_spread, P.osc3_uni_spread];
  const UNI_CURVE_IDS = [P.osc1_uni_curve, P.osc2_uni_curve, P.osc3_uni_curve];
  const UNI_PHASE_IDS = [P.osc1_uni_phase, P.osc2_uni_phase, P.osc3_uni_phase];
  const UNI_BLEND_IDS = [P.osc1_uni_blend, P.osc2_uni_blend, P.osc3_uni_blend];

  const readUniCurve = () => perLayer((l) => UNI_CURVE_IDS.map((id) => storedIntIn(l, id)));
  let allUniCurve = $state(readUniCurve());
  follow(readUniCurve, (v) => (allUniCurve = v));
  let oscUniCurve = $derived(allUniCurve[layerStore.active]);

  function onUniCurveChange(oscIdx: number, e: Event): void {
    const val = parseInt((e.target as HTMLSelectElement).value);
    const li = layerStore.active;
    const arr = [...allUniCurve[li]];
    arr[oscIdx] = val;
    allUniCurve = allUniCurve.map((w, i) => (i === li ? arr : w));
    paramStore.send(UNI_CURVE_IDS[oscIdx], val);
  }

  // Re-fire engine change callback when layer switches
  $effect(() => {
    const engines = allEngines[layerStore.active];
    onenginechange?.([...engines]);
  });
</script>

<section class="osc-section" aria-label="Oscillators">
  <div class="osc-grid">
    {#each [0, 1, 2] as i (i)}
      <div class="osc-card" role="group" aria-label="OSC {i + 1}">
        <div class="osc-title-row">
          <h3 class="osc-header" data-section="osc">OSC {i + 1}</h3>
          <select
            class="engine-select"
            data-testid="select-osc-{i + 1}-engine"
            data-param-id={paramBase(i)}
            bind:value={allEngines[layerStore.active][i]}
            aria-label="OSC {i + 1} Engine"
            onchange={() => onEngineChange(i)}
          >
            {#each ENGINES as engine, e}
              <!-- Engines that are not whole yet stay selectable and say what is missing. -->
              <option data-value={engine === 'Subtraktiv' ? Math.max(0, WAVEFORMS.indexOf(oscWaveforms[i] as typeof WAVEFORMS[number])) : ENGINE_PARAM_MAP[e]} value={engine} title={NOT_WHOLE[engine]?.title}>{NOT_WHOLE[engine]?.label ?? engine}</option>
            {/each}
          </select>
          {#if oscEngines[i] === 'Sample'}
            <span
              class="sample-file__state"
              class:sample-file__state--error={sampleFilesStore.error(layerStore.active, i) !== '' || smpMissing(i)}
              title={smpMissing(i) ? `The engine cannot read ${smpEnginePath(i)}: this oscillator is silent. The sound keeps the path; put the file back or load another` : undefined}
              data-testid="label-osc-{i + 1}-sample"
              data-test-text
            >
              {#if sampleFilesStore.error(layerStore.active, i)}
                {sampleFilesStore.error(layerStore.active, i)}
              {:else if smpMissing(i)}
                {sampleFilesStore.file(layerStore.active, i)?.name} missing
              {:else if sampleFilesStore.file(layerStore.active, i)}
                {sampleFilesStore.file(layerStore.active, i)?.name} · {sampleLength(i)}
              {:else}
                built-in material, C4
              {/if}
            </span>
          {/if}
          {#if oscEngines[i] === 'Subtraktiv'}
            <select
              class="waveform-select"
              data-testid="select-osc-{i + 1}-waveform"
              data-param-id={paramBase(i)}
              bind:value={allWaveforms[layerStore.active][i]}
              aria-label="OSC {i + 1} Waveform"
              onchange={() => onWaveformChange(i)}
            >
              {#each WAVEFORMS as wf, w}
                <option data-value={w} value={wf}>{wf}</option>
              {/each}
            </select>
            {#if oscWaveforms[i] === 'Noise'}
              <select
                class="waveform-select"
                data-testid="select-osc-{i + 1}-noise-color"
                data-param-id={P.noise_color + layerOffset}
                bind:value={allNoiseColor[layerStore.active][i]}
                aria-label="OSC {i + 1} Noise Color"
                onchange={() => onNoiseColorChange(i)}
              >
                {#each NOISE_COLORS as color, c}
                  <option data-value={c} value={color}>{color}</option>
                {/each}
              </select>
              <!-- The noise's stereo and keytrack are one each for every
                   oscillator that plays noise: shown at the first of them
                   only (two knobs of one parameter show nothing right). -->
              {#if i === firstNoise}
                <button
                  class="phase-btn noise-st"
                  class:active={noiseStereo}
                  data-testid="btn-noise-stereo"
                  data-param-id={P.noise_stereo + layerOffset} data-value={1} data-off={0}
                  aria-label="Noise Stereo"
                  aria-pressed={noiseStereo}
                  title="Noise decorrelated left and right"
                  onclick={() => paramStore.send(P.noise_stereo + layerOffset, noiseStereo ? 0 : 1)}
                >ST</button>
              {/if}
            {/if}
          {/if}
        </div>

        <div class="phase-toggle-row">
          <div class="phase-mode" role="radiogroup" aria-label="OSC {i + 1} Phase Mode">
            {#each PHASE_MODE_LABELS as label, mode (mode)}
              <button
                class="phase-btn"
                data-testid="radio-osc-{i + 1}-phase-{['fixed', 'random', 'free'][mode]}"
                data-param-id={PHASE_MODE_PARAM_IDS[i] + layerOffset} data-value={mode}
                class:active={oscPhaseMode[i] === mode}
                aria-pressed={oscPhaseMode[i] === mode}
                aria-label="{['Fixed', 'Random', 'Free-running'][mode]}"
                onclick={() => setPhaseMode(i, mode)}
              >{label}</button>
            {/each}
          </div>
          <div class="osc-toggles">
            {#if i > 0}
              <button class="osc-toggle" data-testid="btn-osc-{i + 1}-sync" data-param-id={SYNC_PARAM_IDS[i] + layerOffset} data-value={1} data-off={0} class:active={oscSync[i]} aria-pressed={oscSync[i]} onclick={() => toggleOscFlag('sync', i)}>SYNC</button>
              <button class="osc-toggle" data-testid="btn-osc-{i + 1}-ring" data-param-id={RING_PARAM_IDS[i] + layerOffset} data-value={1} data-off={0} class:active={oscRing[i]} aria-pressed={oscRing[i]} onclick={() => toggleOscFlag('ring', i)}>RING</button>
            {/if}
            {#if takesWarps(i)}
              <button class="osc-toggle" data-testid="btn-osc-{i + 1}-pwm" data-param-id={warpModeParamId(i, pwmSlot(oscWarpMode[i]))} data-value={WARP_PWM} data-off={0} data-moves={warpAmountParamId(i, pwmSlot(oscWarpMode[i]))} class:active={oscPwm[i]} aria-pressed={oscPwm[i]} onclick={() => toggleOscFlag('pwm', i)}>PWM</button>
            {/if}
          </div>
          {#if takesUnison(i)}
            <select
              class="warp-select"
              data-testid="select-osc-{i + 1}-uni-curve"
              data-param-id={UNI_CURVE_IDS[i]}
              aria-label="OSC {i + 1} Unison Curve"
              onchange={(e) => onUniCurveChange(i, e)}
            >
              {#each UNI_CURVE_LABELS as label, ci}
                <option data-value={ci} value={ci} selected={oscUniCurve[i] === ci}>{label}</option>
              {/each}
            </select>
          {/if}
        </div>

        {#if oscEngines[i] !== 'FM'}
        {#if takesWarps(i)}
        <div class="warp-row">
          <select
            class="warp-select"
            data-testid="select-osc-{i + 1}-warp-1"
            data-param-id={warpModeParamId(i, 0)}
            aria-label="OSC {i + 1} Warp 1 Mode"
            onchange={(e) => onWarpModeChange(i, 0, e)}
          >
            {#each WARP_MODES as mode, mi}
              <option data-value={mi} value={mi} selected={oscWarpMode[i][0] === mi}>{mi === 0 ? 'Warp 1' : mode}</option>
            {/each}
          </select>
          <select
            class="warp-select"
            data-testid="select-osc-{i + 1}-warp-2"
            data-param-id={warpModeParamId(i, 1)}
            aria-label="OSC {i + 1} Warp 2 Mode"
            onchange={(e) => onWarpModeChange(i, 1, e)}
          >
            {#each WARP_MODES as mode, mi}
              <option data-value={mi} value={mi} selected={oscWarpMode[i][1] === mi}>{mi === 0 ? 'Warp 2' : mode}</option>
            {/each}
          </select>
        </div>
        {/if}
        <div class="warp-row">
          {#if i > 0}
            <select
              class="warp-select"
              data-testid="select-osc-{i + 1}-xmod-mode"
              data-param-id={XMOD_MODE_PARAM_IDS[i]}
              aria-label="OSC {i + 1} Cross-Mod"
              onchange={(e) => onXmodModeChange(i, e)}
            >
              {#each XMOD_MODES as mode, mi}
                <option data-value={mi} value={mi} selected={oscXmodMode[i] === mi}>{mi === 0 ? 'Cross-Mod' : mode}</option>
              {/each}
            </select>
          {/if}
        </div>
        {#if (takesWarps(i) && (oscWarpMode[i][0] > 0 || oscWarpMode[i][1] > 0)) || (i > 0 && oscXmodMode[i] > 0)}
          <div class="warp-row">
            {#if takesWarps(i) && oscWarpMode[i][0] > 0}
              <Knob label="OSC {i+1} Warp 1 Amt" displayLabel="Warp1" paramId={warpAmountParamId(i, 0)} value={0} defaultValue={0} />
            {/if}
            {#if takesWarps(i) && oscWarpMode[i][1] > 0}
              <Knob label="OSC {i+1} Warp 2 Amt" displayLabel="Warp2" paramId={warpAmountParamId(i, 1)} value={0} defaultValue={0} />
            {/if}
            {#if i > 0 && oscXmodMode[i] > 0}
              <Knob label="OSC {i+1} XMod Amt" displayLabel="XMod" paramId={XMOD_AMOUNT_PARAM_IDS[i]} value={0} defaultValue={0} />
            {/if}
          </div>
        {/if}
        {/if}
        {#if oscEngines[i] === 'Sample'}
        <!-- The sample engine (#530): a WAV file the engine loads for this
             oscillator, the key it sounds at its own pitch, where it starts
             and how it loops. -->
        <div class="sample-file" data-testid="sample-file-osc-{i + 1}">
          <input
            class="sample-file__path"
            type="text"
            placeholder={sampleFilesStore.file(layerStore.active, i)?.name ?? '/path/to/sample.wav'}
            aria-label="OSC {i + 1} Sample File"
            data-testid="input-osc-{i + 1}-sample-file"
            bind:value={smpPath[i]}
            onfocus={() => { smpEditing[i] = true; }}
            onblur={() => { smpEditing[i] = false; smpPath[i] = smpEnginePath(i); }}
            onkeydown={(e) => {
              if (e.key === 'Enter') sampleFilesStore.load(layerStore.active, i, smpPath[i]);
              if (e.key === 'Escape') (e.currentTarget as HTMLInputElement).blur();
            }}
          />
          <button
            class="osc-toggle"
            data-testid="btn-osc-{i + 1}-sample-load"
            disabled={sampleFilesStore.busy(layerStore.active, i)}
            onclick={() => sampleFilesStore.load(layerStore.active, i, smpPath[i])}
          >LOAD</button>
          <button
            class="osc-toggle"
            data-testid="btn-osc-{i + 1}-sample-clear"
            disabled={sampleFilesStore.busy(layerStore.active, i) || !sampleFilesStore.file(layerStore.active, i)}
            onclick={() => sampleFilesStore.clear(layerStore.active, i)}
          >CLEAR</button>
          <select
            class="warp-select sample-file__loop"
            data-testid="select-osc-{i + 1}-sample-loop"
            data-param-id={SMP_ROOT_IDS[i] + SMP.loop}
            aria-label="OSC {i + 1} Sample Loop"
            class:sample-file-only--idle={!smpHasFile(i)}
            aria-disabled={!smpHasFile(i)}
            data-test-title
            title={smpHasFile(i) ? 'Crossfade works on forward loops only' : FILE_ONLY_TITLE}
            onchange={(e) => paramStore.send(SMP_ROOT_IDS[i] + SMP.loop, Number(e.currentTarget.value))}
          >
            {#each SMP_LOOP_LABELS as label, mode}
              <option data-value={mode} value={mode} selected={smpLoop[i] === mode}>{label}</option>
            {/each}
          </select>
        </div>
        {/if}
        {#if oscEngines[i] !== 'FM'}
        <div class="knob-flow">
          {#if oscEngines[i] === 'Sample'}
          <div
            class="sample-file-only"
            class:sample-file-only--idle={!smpHasFile(i)}
            aria-disabled={!smpHasFile(i)}
            data-testid="group-osc-{i + 1}-sample-file-only"
            data-test-title
            title={smpHasFile(i) ? '' : FILE_ONLY_TITLE}
          >
          <Knob label="OSC {i+1} Sample Root" displayLabel="Root {noteName(smpRoot[i])}" paramId={SMP_ROOT_IDS[i] + SMP.root} min={0} max={127} step={1} value={60} defaultValue={60} />
          <Knob label="OSC {i+1} Sample Start" displayLabel="Start" paramId={SMP_ROOT_IDS[i] + SMP.start} min={0} max={1} value={0} defaultValue={0} />
          <Knob label="OSC {i+1} Sample Loop Start" displayLabel="L.Start" paramId={SMP_ROOT_IDS[i] + SMP.loopStart} min={0} max={1} value={0} defaultValue={0} />
          <Knob label="OSC {i+1} Sample Loop End" displayLabel="L.End" paramId={SMP_ROOT_IDS[i] + SMP.loopEnd} min={0} max={1} value={1} defaultValue={1} />
          <Knob label="OSC {i+1} Sample Crossfade" displayLabel="X-Fade" paramId={SMP_ROOT_IDS[i] + SMP.xfade} min={0} max={0.5} value={0} defaultValue={0} />
          </div>
          {/if}
          {#if takesUnison(i)}
          <Knob label="OSC {i+1} Uni" displayLabel="Voices" paramId={UNI_COUNT_IDS[i]} min={1} max={16} step={1} value={1} defaultValue={1} />
          <Knob label="OSC {i+1} Uni Det" displayLabel="U.Det" paramId={UNI_DETUNE_IDS[i]} min={0} max={400} value={0} unit="ct" defaultValue={0} />
          <Knob label="OSC {i+1} Uni Spr" displayLabel="Spread" paramId={UNI_SPREAD_IDS[i]} min={0} max={1} value={1} defaultValue={1} />
          <Knob label="OSC {i+1} Uni Phs" displayLabel="Phase" paramId={UNI_PHASE_IDS[i]} min={0} max={1} value={0} defaultValue={0.5} />
          <Knob label="OSC {i+1} Uni Bld" displayLabel="Blend" paramId={UNI_BLEND_IDS[i]} min={0} max={1} value={1} defaultValue={1} />
          {/if}
          <Knob label="OSC {i+1} Detune" displayLabel="Detune" paramId={paramBase(i) + 1} min={-100} max={100} value={0} unit="ct" defaultValue={0} />
          <Knob label="OSC {i+1} Octave" displayLabel="Oct" paramId={paramBase(i) + 2} min={-3} max={3} step={1} value={0} defaultValue={0} />
          <Knob label="OSC {i+1} Level" displayLabel="Level" paramId={paramBase(i) + 3} value={1} defaultValue={i === 0 ? 1 : 0} />
          {#if i === firstNoise}
            <Knob label="Noise Keytrack" displayLabel="Track" paramId={P.noise_keytrack + layerOffset} min={0} max={1} value={paramStore.stored(P.noise_keytrack + layerOffset, 0)} defaultValue={0} />
          {/if}
          {#if i === firstPhysical}
            <div class="pluck-color" title="The physical string's pluck: from a white burst (Noise, 0) to a pluck whose partials fall as 1/k (Pluck, 1)">
              <Knob label="Physical Pluck Color" displayLabel="Color" paramId={P.phys_excite_color + layerOffset} min={0} max={1} value={paramStore.stored(P.phys_excite_color + layerOffset, 1)} defaultValue={1} />
              <span class="pluck-color__ends" data-testid="label-physical-pluck-ends" data-test-text>Noise · Pluck</span>
            </div>
          {/if}
          <Knob label="OSC {i+1} Pan" displayLabel="Pan" paramId={paramBase(i) + 4} min={-1} max={1} value={0} defaultValue={0} />
        </div>
        {:else}
        <!-- The FM operators are one set in the engine: their knobs stand at
             the first FM oscillator (a second knob of the same parameter
             breaks both). A second FM oscillator showed nothing, not even
             its level (#539). -->
        <!-- Seven operator knobs in a row of their own, across the card: in
             one flow with the four below, their labels ran into each other. -->
        {#if oscEngines.indexOf('FM') === i}
        <div class="knob-flow fm-ops">
          <Knob label="FM Ratio 1" displayLabel="Ratio 1" paramId={P.fm_ratio_1} min={0.5} max={16} step={0.05} value={1} defaultValue={1} />
          <Knob label="FM Ratio 2" displayLabel="Ratio 2" paramId={P.fm_ratio_2} min={0.5} max={16} step={0.05} value={2} defaultValue={2} />
          <Knob label="FM Ratio 3" displayLabel="Ratio 3" paramId={P.fm_ratio_3} min={0.5} max={16} step={0.05} value={1} defaultValue={1} />
          <Knob label="FM Level 1" displayLabel="Level 1" paramId={P.fm_level_1} min={0} max={1} value={1} defaultValue={1} />
          <Knob label="FM Level 2" displayLabel="Level 2" paramId={P.fm_level_2} min={0} max={1} value={1} defaultValue={1} />
          <Knob label="FM Level 3" displayLabel="Level 3" paramId={P.fm_level_3} min={0} max={1} value={1} defaultValue={1} />
          <Knob label="FM Feedback" displayLabel="Feedbk" paramId={P.fm_feedback} min={0} max={1} value={0} defaultValue={0} />
        </div>
        {:else}
        <span class="fm-shared" data-testid="note-osc-{i + 1}-fm-shared" data-test-text>Operators at OSC {oscEngines.indexOf('FM') + 1}</span>
        {/if}
        <div class="knob-flow">
          <Knob label="OSC {i+1} Detune" displayLabel="Detune" paramId={paramBase(i) + 1} min={-100} max={100} value={0} unit="ct" defaultValue={0} />
          <Knob label="OSC {i+1} Octave" displayLabel="Oct" paramId={paramBase(i) + 2} min={-3} max={3} step={1} value={0} defaultValue={0} />
          <Knob label="OSC {i+1} Level" displayLabel="Level" paramId={paramBase(i) + 3} value={1} defaultValue={i === 0 ? 1 : 0} />
          <Knob label="OSC {i+1} Pan" displayLabel="Pan" paramId={paramBase(i) + 4} min={-1} max={1} value={0} defaultValue={0} />
        </div>
        {/if}
      </div>
    {/each}
  </div>

  {#if oscEngines.some(e => e === 'Wavetable' || e === 'Genetic')}
    <div class="wt-section" role="group" aria-label="Wavetable Controls">
      <h3 class="osc-header" data-section="wt">WT</h3>
      <div class="wt-knobs">
        <Knob label="WT Frame" displayLabel="Frame" paramId={P.wt_frame_pos} min={0} max={1} value={0} defaultValue={0} />
        <Knob label="WT Spread" displayLabel="TblSpr" paramId={P.wt_table_spread} min={0} max={1} value={0} defaultValue={0} />
      </div>
      <select
        class="warp-select wt-morph-select"
        data-testid="select-wt-morph"
        data-param-id={WT_MORPH_PARAM}
        aria-label="Wavetable morph: fade between key frames or travel between them"
        title="Fade: one key frame fades into the next. Travel: the partials move from one to the next."
        onchange={onWtMorphChange}
      >
        {#each WT_MORPHS as name, mi}
          <option data-value={mi} value={mi} selected={wtMorph === mi}>{name}</option>
        {/each}
      </select>
    </div>
  {/if}

  {#if showGranularControls}
    <div class="engine-extra-section" role="group" aria-label="Granular Controls">
      <h3 class="osc-header" data-section="gran">GRAN</h3>
      <div class="engine-extra-knobs">
        <Knob label="Gran Density" displayLabel="Density" paramId={P.gran_density + layerOffset} min={0} max={80} value={20} defaultValue={20} />
        <Knob label="Gran Size" displayLabel="Size" paramId={P.gran_size + layerOffset} min={0.005} max={0.25} value={0.05} defaultValue={0.05} />
        <Knob label="Gran Scatter" displayLabel="Scatter" paramId={P.gran_scatter + layerOffset} min={0} max={1} value={0} defaultValue={0} />
        <Knob label="Gran Pitch Rand" displayLabel="PitchRnd" paramId={P.gran_pitch_rand + layerOffset} min={0} max={1} value={0} defaultValue={0} />
      </div>
    </div>
  {/if}

  {#if showSpectralControls}
    <div class="engine-extra-section" role="group" aria-label="Spectral Controls">
      <h3 class="osc-header" data-section="spec">SPEC</h3>
      <div class="engine-extra-knobs">
        <Knob label="Spectral Freeze" displayLabel="Freeze" paramId={P.spec_freeze + layerOffset} min={0} max={1} step={1} value={0} defaultValue={0} />
        <Knob label="Spectral Blur" displayLabel="Blur" paramId={P.spec_blur + layerOffset} min={0} max={1} value={0} defaultValue={0} />
        <Knob label="Spectral Shift" displayLabel="Shift" paramId={P.spec_shift + layerOffset} min={-24} max={24} step={1} value={0} unit="semi" defaultValue={0} />
      </div>
    </div>
  {/if}

</section>

<style>
  .fm-shared {
    align-self: flex-start;
    font-size: 10px;
    color: var(--text-muted, #8a8f98);
    letter-spacing: 0.04em;
    padding: 0 6px;
  }
/* ══ OSCSECTION ════════════════════════════════════════════
 * WAS: 3 Oszillatoren + Sub mit Knobs und Engine-Auswahl
 * STIL: .osc-section, .osc-card, .osc-grid, .knob-grid
 * FIXIERT: 3 Cards gleich breit + Sub 80px. Knob-Labels mit OSC-Prefix (OSC 1 Detune etc.)
 * BODY: Engine-Typ, Knob-Werte, Sync/Ring/PWM Toggles
 * ══════════════════════════════════════════════════════════ */
  .osc-section {
    display: flex;
    gap: 4px;
    height: 100%;
  }

  .osc-grid {
    display: flex;
    gap: 4px;
    flex: 1;
  }

  .osc-card {
    flex: 1;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.5rem;
    display: flex;
    flex-direction: column;
    gap: 0.3rem;
    box-shadow: var(--panel-shadow);
  }

  .osc-title-row {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .osc-header {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-osc);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
    white-space: nowrap;
  }

  .engine-select {
    flex: 1;
    min-width: 0;
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 0.25rem 0.4rem;
    font-size: 0.6875rem;
    font-family: 'Outfit', sans-serif;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 0.4rem center;
    padding-right: 1.25rem;
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .engine-select:focus-visible {
    outline: 1px solid var(--color-osc);
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3), 0 0 8px color-mix(in srgb, var(--color-osc) 25%, transparent);
  }

  .engine-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .waveform-select {
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-secondary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    padding: 1px 1rem 1px 4px;
    font-size: 0.6rem;
    font-family: 'JetBrains Mono', monospace;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='6' height='4'%3E%3Cpath d='M0 0l3 4 3-4z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 3px center;
  }

  .waveform-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .wt-section {
    display: flex;
    flex-direction: column;
    align-items: center;
    /* Two knobs and the choice of the way below them have to fit the height of the oscillator row. */
    gap: 0.2rem;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.3rem 0.5rem;
    width: 80px;
    box-shadow: var(--panel-shadow);
  }

  .wt-morph-select {
    flex: none;
    width: 100%;
  }

  .wt-knobs {
    display: flex;
    flex-direction: column;
    gap: 2px;
    align-items: center;
  }

  .engine-extra-section {
    display: flex;
    flex-direction: column;
    gap: 0.375rem;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.5rem;
    width: 148px;
    box-shadow: var(--panel-shadow);
  }

  .engine-extra-knobs {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 4px;
    justify-items: center;
  }

  .engine-extra-knobs :global(.knob) {
    width: 3rem;
  }


  .phase-toggle-row {
    display: flex;
    gap: 4px;
    align-items: center;
  }

  .osc-toggles {
    display: flex;
    gap: 2px;
  }

  .osc-toggle {
    flex: 1;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    padding: 1px 0;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .osc-toggle:hover {
    color: var(--text-secondary);
    border-color: var(--border-glow);
  }

  .osc-toggle.active {
    background: color-mix(in srgb, var(--color-osc) 15%, var(--bg-recessed));
    color: var(--color-osc);
    border-color: color-mix(in srgb, var(--color-osc) 30%, transparent);
  }

  .osc-toggle:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .phase-mode {
    display: flex;
    gap: 2px;
  }

  .phase-btn {
    flex: 1;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 0 0;
    height: 16px;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  /* In the header row: as wide as its label, beside the noise colour. */
  .noise-st {
    flex: 0 0 auto;
    padding: 0 6px;
    align-self: center;
  }

  .phase-btn:hover {
    color: var(--text-secondary);
    border-color: var(--border-glow);
  }

  .phase-btn.active {
    background: color-mix(in srgb, var(--color-osc) 15%, var(--bg-recessed));
    color: var(--color-osc);
    border-color: color-mix(in srgb, var(--color-osc) 30%, transparent);
  }

  .phase-btn:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .warp-row {
    display: flex;
    gap: 4px;
    align-items: center;
    margin-top: 2px;
  }

  /* The knobs of a card in nine equal columns across it, at its bottom: in
     a flow of 36 px columns the labels ran into each other ("DETUNEOCTAVE"),
     and the rows of the three cards stood at different heights. */
  /* The pluck colour's knob with the names of its two ends under it. */
  .pluck-color {
    display: flex;
    flex-direction: column;
    align-items: center;
  }

  .pluck-color__ends {
    font-size: 10px;
    color: var(--text-secondary);
    white-space: nowrap;
  }

  .knob-flow {
    display: grid;
    grid-template-columns: repeat(9, minmax(0, 1fr));
    align-items: start;
    justify-items: center;
    margin-top: auto;
  }

  .knob-flow.fm-ops {
    grid-template-columns: repeat(7, minmax(0, 1fr));
    margin-top: 2px;
  }

  .knob-flow :global(.knob) {
    width: 100%;
  }
  .knob-flow :global(.knob-visual) {
    width: 1.875rem;
    height: 1.875rem;
  }
  .knob-flow :global(.knob-body) {
    width: 1.25rem;
    height: 1.25rem;
  }
  .knob-flow :global(.knob-label) {
    font-size: 0.625rem;
    letter-spacing: 0.02em;
  }

  .warp-select {
    flex: 1;
    min-width: 0;
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-secondary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    padding: 1px 4px;
    padding-right: 14px;
    height: 18px;
    cursor: pointer;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%236b6b78'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 3px center;
    background-size: 6px;
    box-shadow: inset 0 1px 2px rgba(0, 0, 0, 0.3);
  }

  .warp-select option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }


  .sample-file {
    display: flex;
    align-items: center;
    gap: 6px;
    margin: 4px 0;
    min-width: 0;
  }

  .sample-file__path {
    flex: 1 1 auto;
    min-width: 0;
    font-size: 0.6875rem;
    padding: 2px 6px;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
  }

  /* The loop's select as wide as its longest mode (PING-PONG); shrunk
     with the row, it cut the T of ONE SHOT. The path takes the rest. */
  .sample-file__loop {
    flex: 0 0 auto;
    min-width: max-content;
  }

  .sample-file__state {
    font-size: 0.625rem;
    color: var(--text-secondary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    max-width: 10rem;
  }

  /* Root, start and the loop, five columns of the knob grid as before
     (subgrid), dimmed while the built-in material plays: they act on a
     file only. Dimmed, not hidden, and still to be set for the next file. */
  .sample-file-only {
    grid-column: span 5;
    display: grid;
    grid-template-columns: subgrid;
    align-items: start;
    justify-items: center;
  }

  .sample-file-only--idle {
    opacity: 0.45;
  }

  .sample-file__state--error {
    color: var(--color-filter);
  }
</style>
