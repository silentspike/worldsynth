<script lang="ts">
  import { OF_THE_PLAYER, P } from '$lib/params/engine';
  import Slider from '$lib/components/Slider.svelte';
  import { gainToDb, volumeTaper, MASTER_VOLUME_MAX } from '$lib/utils/gain';
  import Knob from '$lib/components/Knob.svelte';
  import OscSection from '$lib/components/OscSection.svelte';
  import { layerStore, LAYER_STRIDE } from '$lib/stores/layer.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import FilterSection from '$lib/components/FilterSection.svelte';
  import EnvelopeSection from '$lib/components/EnvelopeSection.svelte';
  import Keyboard from '$lib/components/Keyboard.svelte';
  import Oscilloscope from '$lib/components/Oscilloscope.svelte';
  import Spectrum from '$lib/components/Spectrum.svelte';
  import SignalFlow from '$lib/components/SignalFlow.svelte';
  import LfoSection from '$lib/components/LfoSection.svelte';
  import MSEG from '$lib/components/MSEG.svelte';
  import ModMatrix from '$lib/components/ModMatrix.svelte';
  import XYPad from '$lib/components/XYPad.svelte';
  import ModRecorder from '$lib/components/ModRecorder.svelte';
  import ClockIn from '$lib/components/ClockIn.svelte';
  import OutputLimit from '$lib/components/OutputLimit.svelte';
  import TempoField from '$lib/components/TempoField.svelte';
  import PresetBrowser from '$lib/components/PresetBrowser.svelte';
  import SceneManager from '$lib/components/SceneManager.svelte';
  import NeuralNavigator from '$lib/components/NeuralNavigator.svelte';
  import FxTab from '$lib/components/FxTab.svelte';
  import GeneticBreeder from '$lib/components/GeneticBreeder.svelte';
  import QualityGovernor from '$lib/components/QualityGovernor.svelte';
  import VoiceFreeze from '$lib/components/VoiceFreeze.svelte';
  import CpuMonitor from '$lib/components/CpuMonitor.svelte';
  import StereoMeter from '$lib/components/StereoMeter.svelte';
  import HeaderScopes from '$lib/components/HeaderScopes.svelte';
  import BufferSelector from '$lib/components/BufferSelector.svelte';
  import LatencyMonitor from '$lib/components/LatencyMonitor.svelte';
  import MidiPanic from '$lib/components/MidiPanic.svelte';
  import MidiLearnPanel from '$lib/components/MidiLearnPanel.svelte';
  import Sequencer from '$lib/components/Sequencer.svelte';
  import WavetableEditor from '$lib/components/WavetableEditor.svelte';
  import GenomeEditor from '$lib/components/GenomeEditor.svelte';
  import FmMatrix from '$lib/components/FmMatrix.svelte';
  import GrainCloud from '$lib/components/GrainCloud.svelte';
  import Arpeggiator from '$lib/components/Arpeggiator.svelte';
  import ChordMemory from '$lib/components/ChordMemory.svelte';
  import VoicePanel from '$lib/components/VoicePanel.svelte';
  import Randomizer from '$lib/components/Randomizer.svelte';
  import MorphSpace from '$lib/components/MorphSpace.svelte';
  import MacrosPanel from '$lib/components/MacrosPanel.svelte';
  import TuningPanel from '$lib/components/TuningPanel.svelte';
  import { tuningStore } from '$lib/stores/tuning.svelte';
  import InputPanel from '$lib/components/InputPanel.svelte';
  import { inputPitchStore } from '$lib/stores/input-pitch.svelte';
  import ScreenshotOverlay from '$lib/components/ScreenshotOverlay.svelte';
  import LayoutEditor from '$lib/components/LayoutEditor.svelte';
  import TestHarness from '$lib/components/TestHarness.svelte';
  import LayerSelector from '$lib/components/LayerSelector.svelte';
  import LayerStrip from '$lib/components/LayerStrip.svelte';
  import ParameterTable from '$lib/components/ParameterTable.svelte';
  import { a11yStore } from '$lib/stores/accessibility.svelte';
  import { presetStore } from '$lib/stores/presets.svelte';
  import { undoStore, describeStep } from '$lib/stores/undo.svelte';
  import { layoutStore } from '$lib/stores/layout.svelte';
  import { onMount, untrack } from 'svelte';

  let showPresets = $state(false);
  let showNeural = $state(false);
  let showBreeder = $state(false);
  let showA11y = $state(false);
  let showRandomizer = $state(false);
  let showMacros = $state(false);
  let showTuning = $state(false);
  let showInput = $state(false);
  let showMorph = $state(false);
  let showParams = $state(false);
  let screenshotActive = $state(false);
  let hasNeural = $state(false);
  let bottomView = $state<'keys' | 'seq' | 'arp' | 'chord' | 'voice'>('keys');
  let modDrawerView = $state<'lfo' | 'mseg' | 'matrix' | 'step' | 'draw' | 'chaos'>('lfo');
  /** The LFO the LFO section shows (1 or 2), kept over its remakes. */
  let modLfo = $state(0);

  import { paramStore } from '$lib/stores/params.svelte';
  import { onUserChange, onUserObjectChange } from '$lib/stores/changes';
  let hasWavetable = $state(false);
  let hasGenetic = $state(false);
  let hasGranular = $state(false);
  let hasFm = $state(false);

  // SUB oscillator state (moved from OscSection to Row 2)
  const SUB_SHAPES = ['Sine', 'Square', 'Triangle'] as const; // WP-186: +Triangle
  let subShape = $state('Sine');
  function onSubShapeChange(e: Event): void {
    const val = (e.target as HTMLSelectElement).value;
    subShape = val;
    paramStore.send(P.sub_shape + layerStore.active * LAYER_STRIDE, SUB_SHAPES.indexOf(val as typeof SUB_SHAPES[number]));
  }

  // SUB octave state (WP-186)
  const SUB_OCTAVES = ['-1', '-2', '-3'] as const;
  let subOctave = $state('-1');
  // Both follow the engine (a preset, another client, the layer shown):
  // kept as local state they showed what this window last picked.
  follow(() => SUB_SHAPES[Math.round(paramStore.stored(P.sub_shape + layerStore.active * LAYER_STRIDE, 0))] ?? 'Sine', (v) => (subShape = v));
  follow(() => SUB_OCTAVES[Math.round(paramStore.stored(P.sub_octave + layerStore.active * LAYER_STRIDE, 0))] ?? '-1', (v) => (subOctave = v));

  // INIT: the engine restores its init patch and broadcasts every parameter.
  // Knobs and sliders follow the parameter store. Selects and toggles keep
  // local state, so the control sections are re-created (keyed on initEpoch)
  // to bring them back to their defaults as well. Visualizers are not keyed.
  let initEpoch = $state(0);
  // The sections are also re-created when the engine reports its whole state
  // (after connecting, after a reset), and when another layer is shown: they
  // read their selects and toggles from the parameter store when they are
  // created, and write the layer shown (WP-499). Kept, the arpeggiator of
  // layer B showed A's state while it switched B's.
  let sectionEpoch = $derived(`${initEpoch}:${paramStore.fullSyncEpoch}:${layerStore.active}`);
  // The sub's selects show the layer shown and follow the engine: a shape
  // or octave another client, MIDI or the scene morph set (#539).
  follow(
    () => {
      const offset = layerStore.active * LAYER_STRIDE;
      return [
        SUB_SHAPES[Math.round(paramStore.storedExact(P.sub_shape + offset, 0))] ?? 'Sine',
        SUB_OCTAVES[Math.round(paramStore.storedExact(P.sub_octave + offset, 0))] ?? '-1',
      ] as const;
    },
    ([shape, octave]) => {
      subShape = shape;
      subOctave = octave;
    },
  );
  // A value this UI sends changes the sound: the preset shown is no longer
  // what plays (#540). Values the engine reports are not counted.
  // What the player sets for the instrument is no part of it.
  onUserChange((id) => {
    if (!OF_THE_PLAYER.includes(id)) presetStore.markDirty();
  });
  // A shape or a pattern is part of the preset too (#540).
  onUserObjectChange(() => presetStore.markDirty());

  function initPatch(): void {
    presetStore.init();
    a11yStore.announce('Init patch loaded');
    subShape = 'Sine';
    subOctave = '-1';
    hasNeural = false;
    hasWavetable = false;
    hasGranular = false;
    hasFm = false;
    // What the player has open stays open (stores/view.svelte.ts): INIT is for the sound.
    initEpoch += 1;
  }
  function onSubOctaveChange(e: Event): void {
    const val = (e.target as HTMLSelectElement).value;
    subOctave = val;
    paramStore.send(P.sub_octave + layerStore.active * LAYER_STRIDE, SUB_OCTAVES.indexOf(val as typeof SUB_OCTAVES[number]));
  }

  // TestHarness: always mounted (zero overhead when no commands are received)
  const testMode = true;

  // Fixed device dimensions — scales uniformly like hardware
  const BASE_W = 1600;
  const BASE_H = 1000;

  let baseScale = $state(1);
  let scale = $derived(baseScale * (a11yStore.uiScale / 100));

  function updateScale(): void {
    baseScale = Math.min(window.innerWidth / BASE_W, window.innerHeight / BASE_H);
  }

  const UI_SCALES = [100, 125, 150, 200];

  function onScaleKey(e: KeyboardEvent): void {
    if (!e.ctrlKey && !e.metaKey) return;
    // Ctrl+Z takes the last change back, Ctrl+Shift+Z or Ctrl+Y brings it
    // again (#540). In a text field the keys stay the field's.
    const inField = e.target instanceof HTMLElement && (e.target.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT'].includes(e.target.tagName));
    const key = e.key.toLowerCase();
    if (!inField && (key === 'z' || key === 'y')) {
      e.preventDefault();
      if (key === 'y' || e.shiftKey) undoStore.redo();
      else undoStore.undo();
      return;
    }
    const at = UI_SCALES.indexOf(a11yStore.uiScale);
    let next = at;
    if (e.key === '+' || e.key === '=') next = Math.min(UI_SCALES.length - 1, at + 1);
    else if (e.key === '-') next = Math.max(0, at - 1);
    else if (e.key === '0') next = 0;
    else return;
    e.preventDefault();
    a11yStore.setScale(UI_SCALES[next]);
    a11yStore.announce(`Size ${UI_SCALES[next]} percent`);
  }

  $effect(() => {
    updateScale();
    window.addEventListener('resize', updateScale);
    return () => window.removeEventListener('resize', updateScale);
  });

  $effect(() => {
    a11yStore.init();
  });
</script>

<!--
  Fixed 1600x1000 synth device layout.
  Scales uniformly on resize — no reflow, like real hardware.
  ┌──────────────────────────────────────────────────────────────────┐
  │ WORLDSYNTH                              [Volume] [Pan]          │ 36px
  ├──────────────────────────────────┬──────────────────────────────┤
  │  OSC 1   │  OSC 2   │  OSC 3   │       OSCILLOSCOPE           │ 230px
  ├──────────┬──────────┬───────────┼──────────────────────────────┤
  │  FILTER  │ ENVELOPE │   LFO    │       SPECTRUM                │ 210px
  ├──────────┴──────────┴───────────┼──────────────────────────────┤
  │           MSEG                  │       SIGNAL FLOW            │ 190px
  ├─────────────────────────────────┴──────────────────────────────┤
  │  FX CHAIN (5 slots)                    │     EQ (8-band)       │ 200px
  ├────────────────────────────────────────────────────────────────┤
  │                     KEYBOARD                                   │ 100px
  └────────────────────────────────────────────────────────────────┘
  Gaps: 4px × 5 = 20px  |  Padding: 4px × 2 = 8px  |  Total: 994px
-->
<!-- Larger than the window (ACCESS, 125 to 200 %) the device is scrolled:
     it was cut at the window's edge, and at 125 % the ACCESS button itself
     lay outside. Ctrl with +, - and 0 change the size from the keyboard. -->
<svelte:window onkeydown={onScaleKey} />
<div class="device-viewport" class:zoomed={a11yStore.uiScale > 100}>
<div class="device-sizer" style:width="{BASE_W * scale}px" style:height="{BASE_H * scale}px">
<div
  class="device-scaler"
  style:transform="scale({scale})"
  style:transform-origin="top left"
>
  <main class="app">
    <a href="#synth-body" class="skip-link">Skip to main content</a>
    <a href="#keyboard" class="skip-link">Skip to keyboard</a>
    <span class="sr-only" aria-live="polite" data-testid="live-announcer" data-test-text>{a11yStore.announcements}</span>
    <!-- ══ HEADER BAR ══════════════════════════════════════════════
         WAS: Top-Bar mit Logo, Preset, Scene, View-Toggles, Status
         STIL: .top-bar, .view-btn, .preset-btn (bestehendes Design)
         FIXIERT: Höhe 36px, horizontales Layout, Reihenfolge der Elemente
         BODY: Button-States (active/inactive) dürfen sich ändern
         ════════════════════════════════════════════════════════════ -->
    <header class="top-bar">
      <span class="logo">WORLDSYNTH</span>
      <button class="preset-btn" data-testid="btn-header-presets" aria-label={presetStore.currentNote ? `Open preset browser: ${presetStore.currentNote}` : 'Open preset browser'} aria-pressed={showPresets} onclick={() => showPresets = !showPresets}>
        <span class="preset-label">PRESETS</span>
        <!-- The preset the sound came from; a dot when it was changed since (#540), a mark
             when it does not sound as it was made: the browser behind the button says why. -->
        <span class="preset-active" data-testid="label-preset-current" data-test-text title={presetStore.current.name}><span class="preset-name">{presetStore.current.name}</span><span class="preset-dot">{presetStore.isDirty ? ' \u2022' : ''}</span>{#if presetStore.currentNote}<span class="preset-warning" data-testid="label-preset-warning" data-test-text title={presetStore.currentNote}>&nbsp;!</span>{/if}</span>
      </button>
      <button class="view-btn" data-testid="btn-header-init" aria-label="Initialize preset" onclick={initPatch}>INIT</button>
      <button class="view-btn" data-testid="btn-header-undo" aria-label="Undo" aria-disabled={!undoStore.canUndo} title={undoStore.canUndo ? `Undo ${describeStep(undoStore.nextUndo)} (${undoStore.undoCount} steps, Ctrl+Z)` : 'Nothing to undo'} onclick={() => undoStore.undo()} disabled={!undoStore.canUndo}>&larr;</button>
      <button class="view-btn" data-testid="btn-header-redo" aria-label="Redo" aria-disabled={!undoStore.canRedo} title={undoStore.canRedo ? `Redo ${describeStep(undoStore.nextRedo)} (${undoStore.redoCount} steps, Ctrl+Shift+Z)` : 'Nothing to redo'} onclick={() => undoStore.redo()} disabled={!undoStore.canRedo}>&rarr;</button>
      <SceneManager />
      <HeaderScopes />
      <div class="view-toggle">
        <button
          class="view-btn"
          class:active={!showNeural}
          data-testid="btn-header-osc-view"
          aria-label="Show Oscilloscope"
          aria-pressed={!showNeural}
          onclick={() => showNeural = false}
        >OSC</button>
        <button
          class="view-btn"
          class:active={showNeural}
          data-testid="btn-header-neural-view"
          aria-label="Show Neural Navigator"
          aria-pressed={showNeural}
          onclick={() => showNeural = true}
        >NEURAL</button>
      </div>
      <div class="view-toggle">
        <button
          class="view-btn"
          class:active={bottomView === 'keys'}
          data-testid="btn-header-keys"
          aria-label="Show Keyboard"
          aria-pressed={bottomView === 'keys'}
          onclick={() => bottomView = 'keys'}
        >KEYS</button>
        <button
          class="view-btn"
          class:active={bottomView === 'seq'}
          data-testid="btn-header-seq"
          aria-label="Show Sequencer"
          aria-pressed={bottomView === 'seq'}
          onclick={() => bottomView = 'seq'}
        >SEQ</button>
        <button
          class="view-btn"
          class:active={bottomView === 'arp'}
          data-testid="btn-header-arp"
          aria-label="Show Arpeggiator"
          aria-pressed={bottomView === 'arp'}
          onclick={() => bottomView = 'arp'}
        >ARP</button>
        <button
          class="view-btn"
          class:active={bottomView === 'chord'}
          data-testid="btn-header-chord"
          aria-label="Show Chord Memory"
          aria-pressed={bottomView === 'chord'}
          onclick={() => bottomView = 'chord'}
        >CHORD</button>
        <button
          class="view-btn"
          class:active={bottomView === 'voice'}
          data-testid="btn-header-voice"
          aria-label="Show Voice Settings"
          aria-pressed={bottomView === 'voice'}
          title="Poly, mono, legato, glide, velocity, MPE"
          onclick={() => bottomView = 'voice'}
        >VOICE</button>
      </div>
      <button
        class="view-btn"
        class:active={showMorph}
        data-testid="btn-header-morph"
        aria-label="Toggle Morph Space"
        aria-pressed={showMorph}
        onclick={() => showMorph = !showMorph}
      >MORPH</button>
      <button
        class="view-btn"
        class:active={showParams}
        data-testid="btn-header-params"
        aria-label="Toggle Parameter Table"
        aria-pressed={showParams}
        onclick={() => showParams = !showParams}
      >PARAMS</button>
      <div class="popover-wrapper">
        <button
          class="view-btn"
          class:active={showRandomizer}
          data-testid="btn-header-rand"
          aria-label="Toggle Randomizer"
          aria-pressed={showRandomizer}
          onclick={() => { showRandomizer = !showRandomizer; showMacros = false; showTuning = false; showInput = false; }}
        >RAND</button>
        {#if showRandomizer}
          <div class="header-popover">
            <Randomizer />
          </div>
        {/if}
      </div>
      <div class="popover-wrapper">
        <button
          class="view-btn"
          class:active={showMacros}
          data-testid="btn-header-macros"
          aria-label="Toggle Macros"
          aria-pressed={showMacros}
          onclick={() => { showMacros = !showMacros; showRandomizer = false; showTuning = false; showInput = false; }}
        >MACROS</button>
        {#if showMacros}
          <div class="header-popover">
            <MacrosPanel />
          </div>
        {/if}
      </div>
      <div class="popover-wrapper">
        <button
          class="view-btn"
          class:active={showTuning}
          class:tuned={tuningStore.state.on}
          data-testid="btn-header-tuning"
          aria-label="Toggle Tuning"
          aria-pressed={showTuning}
          title={tuningStore.state.on ? `Tuning: ${tuningStore.state.name}` : 'Tuning: 12-TET (standard). Scala scales and keyboard mappings.'}
          onclick={() => { showTuning = !showTuning; showMacros = false; showRandomizer = false; showInput = false; }}
        >TUNE</button>
        {#if showTuning}
          <div class="header-popover">
            <TuningPanel />
          </div>
        {/if}
      </div>
      <div class="popover-wrapper">
        <button
          class="view-btn"
          class:active={showInput}
          class:listening={inputPitchStore.state.running}
          data-testid="btn-header-input"
          aria-label="Toggle Input Pitch"
          aria-pressed={showInput}
          title="Input pitch: the matrix's In Pitch and In Conf, a layer playing the audio input"
          onclick={() => { showInput = !showInput; showMacros = false; showRandomizer = false; showTuning = false; }}
        >INPUT</button>
        {#if showInput}
          <div class="header-popover">
            <InputPanel />
          </div>
        {/if}
      </div>
      <div class="header-status">
        <VoiceFreeze visible={hasNeural} />
        <MidiLearnPanel />
        <MidiPanic />
        <LatencyMonitor />
      </div>
      <div class="a11y-wrapper">
        <button
          class="a11y-btn"
          class:active={showA11y}
          data-testid="btn-header-a11y"
          aria-label="Accessibility settings"
          aria-pressed={showA11y}
          onclick={() => showA11y = !showA11y}
        >ACCESS</button>
        {#if showA11y}
          <div class="a11y-popover" role="group" aria-label="Accessibility settings">
            <span class="a11y-title">ACCESSIBILITY</span>
            <label class="a11y-toggle">
              <input type="checkbox" data-testid="input-a11y-contrast" checked={a11yStore.highContrast} onchange={() => a11yStore.toggleHighContrast()} />
              <span>High Contrast</span>
            </label>
            <label class="a11y-toggle">
              <input type="checkbox" data-testid="input-a11y-colorblind" checked={a11yStore.colorblind} onchange={() => a11yStore.toggleColorblind()} />
              <span>Colorblind</span>
            </label>
            <div class="a11y-scale" role="radiogroup" aria-label="UI Scale">
              {#each UI_SCALES as s}
                <button
                  role="radio"
                  aria-checked={a11yStore.uiScale === s}
                  data-testid="radio-a11y-scale-{s}"
                  class="scale-btn"
                  class:active={a11yStore.uiScale === s}
                  onclick={() => a11yStore.setScale(s)}
                >{s}%</button>
              {/each}
            </div>
          </div>
        {/if}
      </div>
      {#if import.meta.env.DEV}
        <button
          class="view-btn layout-btn"
          class:active={layoutStore.active}
          data-testid="btn-header-layout"
          aria-label="Toggle Layout Editor"
          aria-pressed={layoutStore.active}
          onclick={() => layoutStore.toggle()}
        >LAYOUT</button>
      {/if}
    </header>

    {#if showPresets}
      <PresetBrowser onclose={() => showPresets = false} />
    {/if}

    {#if showMorph}
      <MorphSpace onclose={() => showMorph = false} />
    {/if}

    {#if showParams}
      <ParameterTable onclose={() => showParams = false} />
    {/if}

    <div class="synth-body" id="synth-body">
      <!-- Layer Selector A/B/C/D + Master OUT -->
      <div class="layer-master-row">
        <LayerSelector />
        <LayerStrip />
        <div class="master-strip-inline">
          <TempoField />
          <ClockIn />
          <h3 class="master-title" data-section="master">OUT</h3>
          <Slider label="Volume" paramId={P.master_volume} max={MASTER_VOLUME_MAX} taper={volumeTaper} mark={1} value={1} unit="dB" format={gainToDb} color="var(--color-master)" defaultValue={1} />
          <OutputLimit />
        </div>
      </div>

      <!-- ══ ROW 1: OSCILLATORS ═══════════════════════════════════════
           WAS: OSC1 + OSC2 + OSC3 + SUB | Oscilloscope/Neural
           STIL: .row-osc, .panel-left, .panel-right
           BODY: Engine-Auswahl, Knob-Werte
           ════════════════════════════════════════════════════════════ -->
      <div class="row row-osc">
        <div class="panel-left">
          {#key sectionEpoch}
            <OscSection onenginechange={(engines) => {
              hasNeural = engines.includes('Neural');
              hasWavetable = engines.includes('Wavetable');
              hasGenetic = engines.includes('Genetic');
              hasGranular = engines.includes('Granular');
              hasFm = engines.includes('FM');
            }} />
          {/key}
        </div>
        <div class="panel-right panel-right-col" class:wave-drawn={hasWavetable && !hasFm} class:wave-and-fm={hasWavetable && hasFm && !showNeural}
          style:--cards={2 + Number(hasGenetic) + Number(hasGranular)}>
          {#if showNeural}
            <NeuralNavigator />
          {:else}
            <Oscilloscope />
          {/if}
          {#if hasFm && !showNeural}
            <FmMatrix />
          {/if}
          {#if hasWavetable && !showNeural}
            <!-- Its table is the layer's own: read again for another layer (WP-499). -->
            {#key sectionEpoch}
              <WavetableEditor />
            {/key}
          {/if}
          {#if hasGenetic && !showNeural}
            <!-- The genes are the layer's own: read again for another layer. -->
            {#key sectionEpoch}
              <GenomeEditor />
            {/key}
          {/if}
          {#if hasGranular && !showNeural}
            <GrainCloud />
          {/if}
        </div>
      </div>

      <!-- ══ ROW 2: SHAPING ═══════════════════════════════════════════
           WAS: Filter(200px) + Envelope(270px) + LFO(flex) | Spectrum + Monitor
           STIL: .row-shaping, .shaping-panels (Breiten sind FIXIERT in CSS)
           FIXIERT: Die drei Panel-Breiten (200/270/flex). NICHT ändern!
           BODY: Filter-Typ, Envelope-Kurve, LFO Drawer-Tabs
           ════════════════════════════════════════════════════════════ -->
      <div class="row row-shaping">
        <div class="sub-strip" role="group" aria-label="Sub Oscillator">
          <h3 class="strip-title" data-section="osc">SUB</h3>
          <select
            class="sub-shape-sel"
            data-testid="select-osc-sub-shape"
            data-param-id={P.sub_shape}
            bind:value={subShape}
            aria-label="Sub Oscillator Shape"
            onchange={onSubShapeChange}
          >
            {#each SUB_SHAPES as shape, s}
              <option data-value={s} value={shape}>{shape}</option>
            {/each}
          </select>
          <select
            class="sub-shape-sel"
            data-testid="select-osc-sub-octave"
            data-param-id={P.sub_octave}
            bind:value={subOctave}
            aria-label="Sub Oscillator Octave"
            onchange={onSubOctaveChange}
          >
            {#each SUB_OCTAVES as oct, o}
              <option data-value={o} value={oct}>{oct}</option>
            {/each}
          </select>
          <Knob label="SUB Level" displayLabel="Level" paramId={P.sub_level + layerStore.active * LAYER_STRIDE} value={0.5} defaultValue={0} />
        </div>
        <div class="panel-left shaping-panels">
          {#key sectionEpoch}
            <FilterSection />
            <EnvelopeSection />
            <LfoSection drawer={modDrawerView} lfo={modLfo} ondrawerchange={(view) => modDrawerView = view} onlfochange={(idx) => modLfo = idx} />
          {/key}
        </div>
        <div class="panel-right panel-right-col">
          <div class="monitor-strip">
            {#key sectionEpoch}
              <QualityGovernor />
            {/key}
            <CpuMonitor />
          </div>
          <Spectrum />
          <div class="buffer-strip" data-testid="strip-buffer">
            <BufferSelector />
            <StereoMeter />
          </div>
        </div>
      </div>

      <!-- ══ ROW 3: MODULATION ═══════════════════════════════════════
           WAS: MSEG + ModMatrix/Breeder/DrawCanvas + XYPad+Recorder | SignalFlow
           STIL: .row-mod, .mod-panel (Breiten FIXIERT, keine flex-ratio Overrides!)
           FIXIERT: Alle Box-Größen sind fix. NUR der Body-Content wechselt.
                    ModMatrix Body zeigt Grid ODER Draw Canvas (je nach LFO Drawer).
                    Box-Rahmen, Header, Größe bleiben IMMER gleich.
           BODY: Matrix-Grid-Zellen, Draw-Wellenform, XY-Cursor-Position
           ════════════════════════════════════════════════════════════ -->
      <div class="row row-mod">
        <div class="panel-left mod-panel">
          {#key sectionEpoch}
          <MSEG />
          {#if showBreeder}
            <GeneticBreeder onswitch={() => showBreeder = false} />
          {:else}
            <ModMatrix onswitch={() => showBreeder = true} drawMode={modDrawerView === 'draw'} />
          {/if}
          <div class="mod-right-stack">
            <XYPad />
            <ModRecorder />
          </div>
          {/key}
        </div>
        <div class="panel-right">
          <SignalFlow />
        </div>
      </div>

      <!-- ══ ROW 4: FX CHAIN ══════════════════════════════════════════
           WAS: FxTab Component (Reverb, Delay, Chorus, Stereo, Distortion,
                Phaser, Vocoder, Formant + 8-Band EQ)
           STIL: .row-fx — FxTab füllt die gesamte Breite
           FIXIERT: FxTab Layout ist intern geregelt. NICHT von außen überschreiben.
           BODY: FX-Knob-Werte, Bypass-States, EQ-Band-Werte
           ════════════════════════════════════════════════════════════ -->
      <div class="row row-fx">
        {#key sectionEpoch}
          <FxTab />
        {/key}
      </div>
    </div>

    <!-- ══ BOTTOM: KEYBOARD / SEQ / ARP / CHORD ═══════════════════
         WAS: Wechselt zwischen Keyboard, Sequencer, Arpeggiator, ChordMemory
         STIL: Jede Component hat eigene Styles, 100px Höhe
         FIXIERT: Nur EINE Component gleichzeitig sichtbar
         BODY: Tasten-States, Sequencer-Steps, Arp-Pattern
         ════════════════════════════════════════════════════════════ -->
    {#if bottomView === 'keys'}
      <Keyboard />
    {:else if bottomView === 'seq'}
      <Sequencer />
    {:else if bottomView === 'arp'}
      {#key sectionEpoch}
        <Arpeggiator />
      {/key}
    {:else if bottomView === 'chord'}
      <ChordMemory />
    {:else}
      <VoicePanel />
    {/if}

    <ScreenshotOverlay active={screenshotActive} />

    {#if import.meta.env.DEV && layoutStore.active}
      <LayoutEditor {scale} />
    {/if}

    {#if testMode}
      <TestHarness />
    {/if}
  </main>
</div>
</div>
</div>

<style>
  /* ── Skip Links ── */
  .skip-link {
    position: absolute;
    top: -100%;
    left: 8px;
    z-index: 1000;
    background: var(--bg-surface);
    color: var(--color-osc);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.75rem;
    font-weight: 700;
    padding: 6px 12px;
    border-radius: 4px;
    border: 1px solid var(--color-osc);
    text-decoration: none;
    transition: top 0.15s ease;
  }

  .skip-link:focus {
    top: 4px;
  }

  .sr-only {
    position: absolute;
    width: 1px;
    height: 1px;
    padding: 0;
    margin: -1px;
    overflow: hidden;
    clip: rect(0, 0, 0, 0);
    white-space: nowrap;
    border: 0;
  }

  /* ── Device Scaler: fixed size, uniform scaling ── */
  .device-viewport {
    position: fixed;
    inset: 0;
    overflow: hidden;
  }

  .device-viewport.zoomed {
    overflow: auto;
  }

  .device-sizer {
    overflow: hidden;
  }

  .device-scaler {
    width: 1600px;
    height: 1000px;
    overflow: hidden;
  }

  .app {
    width: 1600px;
    height: 1000px;
    display: flex;
    flex-direction: column;
    overflow: hidden;
  }

  /* ── Header ── */
  .top-bar {
    display: flex;
    align-items: center;
    gap: 4px;
    padding: 0 6px;
    height: 36px;
    background: var(--bg-surface);
    border-bottom: 1px solid var(--border-subtle);
    overflow: visible;
  }

  .logo {
    font-family: 'JetBrains Mono', monospace;
    font-size: 11px;
    font-weight: 700;
    letter-spacing: 0.25em;
    color: var(--text-dim);
  }

  .preset-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-secondary);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    padding: 2px 10px;
    line-height: 13px;
    cursor: pointer;
    transition: all 0.15s ease;
    display: flex;
    flex-direction: column;
    align-items: flex-start;
  }

  .preset-label {
    color: var(--text-dim);
  }

  /* One line of one width under its label, whatever the name: the dot of a
     changed preset broke it in two and moved the whole bar. A long name is
     shortened, the dot and the mark behind it never. */
  .preset-active {
    color: var(--color-master);
    display: flex;
    width: 98px; /* 14 letters: what the bar has left at 1600 */
    text-align: left;
  }

  .preset-name {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .preset-dot {
    flex: none;
    white-space: pre;
  }

  .preset-warning {
    flex: none;
    color: #ff5252;
  }

  .preset-btn:hover {
    color: var(--color-master);
    border-color: var(--color-master);
  }

  .preset-btn:focus-visible {
    outline: 1px solid var(--color-master);
  }

  .layer-master-row {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .layer-master-row > :global(:first-child) {
    flex: 1;
    min-width: 0;
  }

  .sub-strip {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 0.25rem;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0;
    width: 2.25rem;
    flex-shrink: 0;
    box-sizing: border-box;
    box-shadow: var(--panel-shadow);
    flex-shrink: 0;
  }

  .strip-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-osc);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  .sub-strip :global(*) {
    max-width: 100%;
  }

  .sub-shape-sel {
    width: auto;
    appearance: none;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    padding: 1px 4px;
    font-size: 0.625rem;
    font-family: 'JetBrains Mono', monospace;
    cursor: pointer;
    box-shadow: inset 0 1px 2px rgba(0, 0, 0, 0.3);
  }

  .sub-shape-sel option {
    background: var(--bg-surface);
    color: var(--text-primary);
  }

  .master-strip-inline {
    display: flex;
    align-items: center;
    gap: 0.5rem;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.25rem 0.5rem;
    box-shadow: var(--panel-shadow);
    flex-shrink: 0;
  }

  .master-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-master);
    text-transform: uppercase;
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-master) 40%, transparent);
  }

  /* ── Synth Body ── */
  .synth-body {
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: 4px;
    /* 1000 - 36 (header) - 100 (keyboard) = 864px */
    height: 864px;
  }

  /* ── Rows: fixed heights ── */
  /* The four rows share what the body has: 864 - 8 (padding) - 16 (gaps)
     - 31 (layer strip) = 809 px. They added up to 824 since the layer strip
     came in (WP-499) and each was squeezed by a little: the last row of the
     LFO and of the effects was cut off. */
  .row {
    display: flex;
    gap: 4px;
    flex-shrink: 0;
  }

  .row-osc {
    height: 168px;
  }

  .row-shaping {
    height: 184px;
  }
  .row-shaping > .panel-left {
    width: 1132px;
  }

  .row-mod {
    height: 190px;
  }

  .row-fx {
    height: 267px;
  }

  /* ── Left/Right split: fixed widths ── */
  .panel-left {
    width: 1164px;
    overflow: hidden;
    display: flex;
    gap: 4px;
  }

  .panel-left > :global(:first-child) {
    flex: 1;
    min-width: 0;
  }

  .panel-right {
    width: 428px;
    display: flex;
    overflow: hidden;
  }

  .panel-right > :global(*) {
    width: 100%;
    height: 100%;
  }

  .panel-right-col {
    flex-direction: column;
    gap: 2px;
  }

  .panel-right-col > :global(*) {
    height: auto;
    flex: 1;
    min-height: 0;
  }

  /* The FM matrix is worked on, the scope beside it is watched: it gets
     the larger share of the column. */
  .panel-right-col > :global(.fm-matrix) {
    flex: 1.7;
  }

  /* So are the bars of the wavetable: at half the column they were 12 px
     high, twelve steps for a hand. */
  .wave-drawn > :global(.wt-editor) {
    flex: 2.4;
  }

  /* With the FM matrix there as well, the four of them would share 168 px of
     height, and the bars had none. The matrix is drawn five times as wide as
     high and left half of its width empty: it stands beside the scope, and
     the bars get the room under both. */
  .wave-and-fm {
    display: grid;
    grid-template-columns: 1fr 2.2fr;
    grid-auto-columns: 2fr;
    grid-template-rows: minmax(0, 68fr) minmax(0, 98fr);
    grid-auto-flow: column;
  }

  .wave-and-fm > :global(*) {
    grid-row: 1;
    min-width: 0;
  }

  .wave-and-fm > :global(.wt-editor) {
    grid-row: 2;
    grid-column: 1 / span var(--cards);
    padding: 4px;
    gap: 2px;
  }

  .monitor-strip {
    flex: 0 0 auto !important;
    height: auto !important;
    display: flex;
    gap: 8px;
    align-items: center;
    padding: 2px 8px;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
  }

  /* One panel around the buffer sizes and the stereo image, which has no room beside the CPU load. */
  .buffer-strip {
    flex: 0 0 auto !important;
    height: auto !important;
    display: flex;
    gap: 8px;
    align-items: center;
    padding: 2px 8px;
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
  }

  .buffer-strip > :global(.buffer-selector) {
    padding: 0;
    background: none;
    border: none;
  }

  /* ── View Toggle (OSC/NEURAL in header) ── */
  .view-toggle {
    display: flex;
    gap: 2px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    padding: 2px;
  }

  .view-btn {
    background: transparent;
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 5px;
    border-radius: 3px;
    cursor: pointer;
    white-space: nowrap;
    transition: all 0.15s ease;
  }

  .view-btn:hover {
    color: var(--text-secondary);
  }

  .view-btn.active {
    background: color-mix(in srgb, var(--color-osc) 20%, var(--bg-recessed));
    color: var(--color-osc);
    box-shadow: 0 0 6px color-mix(in srgb, var(--color-osc) 20%, transparent);
  }

  /* A tuning other than 12-TET plays (#535). */
  .view-btn.tuned {
    color: var(--color-master);
  }

  /* The input's pitch is listened for (#535). */
  .view-btn.listening:not(.active) {
    color: var(--color-mod);
  }

  .view-btn:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .header-status {
    display: flex;
    align-items: center;
    gap: 4px;
    margin-left: auto;
    flex-shrink: 0;
  }

  /* ══════════════════════════════════════════════════════════════════
   * LAYOUT WIDTHS — FIXED! DO NOT CHANGE!
   * These widths define the synth layout. Changing them breaks
   * the visual appearance of ALL panels.
   * If content doesn't fit → change the CONTENT, not the container.
   * ══════════════════════════════════════════════════════════════════ */

  /* ── Shaping panels: Filter + Envelope + LFO side by side ── */
  .shaping-panels {
    display: flex;
    gap: 4px;
  }

  .shaping-panels > :global(:nth-child(1)) {
    width: 200px; /* Filter — original width */
    flex-shrink: 0;
  }
  .shaping-panels > :global(:nth-child(2)) {
    width: 270px; /* Envelope — DO NOT CHANGE WIDTH */
    flex-shrink: 0;
  }
  .shaping-panels > :global(:nth-child(3)) {
    flex: 1; /* LFO — takes remaining space. DO NOT SET FIXED WIDTH */
    min-width: 0;
  }

  /* ── Mod panel: MSEG + ModMatrix + XYPad ──
   * ALL children have FIXED proportions. DO NOT add flex-ratio
   * overrides based on active tab. Only the CONTENT inside each
   * box changes — the box SIZE stays constant. */
  .mod-panel {
    display: flex;
    gap: 4px;
  }

  .mod-panel > :global(:nth-child(1)) {
    flex: 2;
    min-width: 0;
    height: 100%;
    transition: flex 0.18s ease, box-shadow 0.18s ease, border-color 0.18s ease;
  }

  .mod-panel > :global(:nth-child(2)) {
    flex: 3;
    min-width: 0;
    height: 100%;
    transition: flex 0.18s ease, box-shadow 0.18s ease, border-color 0.18s ease;
  }

  .mod-panel > :global(:nth-child(3)) {
    width: 178px;
    flex-shrink: 0;
    height: 100%;
  }

  /* Box widths are FIXED — only content changes, never the box size */


  /* ── Mod right stack: XYPad + ModRecorder vertically ── */
  .mod-right-stack {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .mod-right-stack > :global(*) {
    flex: 1;
    min-height: 0;
  }

  /* ── A11Y Settings ── */
  .a11y-wrapper {
    position: relative;
    display: flex;
    align-items: center;
  }

  .a11y-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 6px;
    cursor: pointer;
    transition: all 0.15s ease;
  }

  .a11y-btn:hover {
    color: var(--text-secondary);
  }

  .a11y-btn.active {
    color: var(--color-osc);
    border-color: var(--color-osc);
  }

  .a11y-btn:focus-visible {
    outline: 1px solid var(--color-osc);
  }

  .a11y-popover {
    position: absolute;
    top: 100%;
    right: 0;
    margin-top: 4px;
    background: var(--bg-elevated);
    border: 1px solid var(--border-glow);
    border-radius: 6px;
    padding: 8px;
    display: flex;
    flex-direction: column;
    gap: 6px;
    z-index: 200;
    min-width: 140px;
    box-shadow: 0 4px 12px rgba(0, 0, 0, 0.5);
  }

  .a11y-title {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--text-dim);
    text-transform: uppercase;
    border-bottom: 1px solid var(--border-subtle);
    padding-bottom: 4px;
  }

  .a11y-toggle {
    display: flex;
    align-items: center;
    gap: 6px;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-secondary);
    cursor: pointer;
  }

  .a11y-toggle input[type="checkbox"] {
    width: 12px;
    height: 12px;
    accent-color: var(--color-osc);
    cursor: pointer;
  }

  .a11y-scale {
    display: flex;
    gap: 1px;
    background: var(--border-subtle);
    border-radius: 3px;
    overflow: hidden;
  }

  .scale-btn {
    flex: 1;
    background: var(--bg-recessed);
    border: none;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 2px 0;
    cursor: pointer;
    transition: all 0.12s ease;
  }

  .scale-btn:hover {
    color: var(--text-secondary);
  }

  .scale-btn.active {
    background: color-mix(in srgb, var(--color-osc) 15%, var(--bg-recessed));
    color: var(--color-osc);
  }

  .scale-btn:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: -1px;
  }

  /* ── FX row: full width ── */
  .row-fx > :global(*) {
    width: 100%;
    height: 100%;
  }

  /* ── Popover wrapper (RAND, MACROS) ── */
  .popover-wrapper {
    position: relative;
    display: flex;
    align-items: center;
  }

  .layout-btn {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
  }

  .layout-btn.active {
    background: color-mix(in srgb, #ff6b35 25%, var(--bg-recessed));
    color: #ff6b35;
    border-color: #ff6b35;
    box-shadow: 0 0 8px color-mix(in srgb, #ff6b35 30%, transparent);
  }

  .header-popover {
    position: absolute;
    top: 100%;
    right: 0;
    margin-top: 4px;
    background: var(--bg-elevated);
    border: 1px solid var(--border-glow);
    border-radius: 6px;
    padding: 0;
    z-index: 200;
    box-shadow: 0 4px 12px rgba(0, 0, 0, 0.5);
  }
</style>
