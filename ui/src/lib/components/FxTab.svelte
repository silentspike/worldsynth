<script module lang="ts">
  // Amount each effect had when it was last switched off. Kept outside the
  // component: the FX tab is rebuilt whenever the engine sends its whole
  // state, and the amount should survive that.
  const lastMix: Record<string, number> = {};
</script>

<script lang="ts">
  import { P } from '$lib/params/engine';
  import FxOrder from '$lib/components/FxOrder.svelte';
  import Knob from '$lib/components/Knob.svelte';
  import { paramStore } from '$lib/stores/params.svelte';
  import { vocoderInputStore } from '$lib/stores/vocoder-input.svelte';
  import { follow } from '$lib/stores/follow.svelte';
  import EqEditor from './EqEditor.svelte';

  // The gains of the eight bands stand one after the other in the engine.

  interface FxSlot {
    id: string;
    type: string;
    bypassed: boolean;
  }

  interface FxParam {
    label: string;
    displayLabel?: string;
    paramId: number;
    min?: number;
    max?: number;
    step?: number;
    scale?: 'linear' | 'log';
    unit?: string;
    defaultValue?: number;
  }

  interface FxOption {
    label: string;
    value: number;
  }

  const REVERB_KNOBS: FxParam[] = [
    { label: 'Reverb Mix', displayLabel: 'Mix', paramId: P.fx_reverb_mix, defaultValue: 0.3 },
    { label: 'Reverb Size', displayLabel: 'Size', paramId: P.fx_reverb_size, defaultValue: 0.5 },
    { label: 'Reverb Decay', displayLabel: 'Decay', paramId: P.fx_reverb_decay, defaultValue: 0.5 },
    { label: 'Reverb Damp', displayLabel: 'Damp', paramId: P.fx_reverb_damp, defaultValue: 0.5 },
  ];

  const DELAY_KNOBS: FxParam[] = [
    { label: 'Delay Mix', displayLabel: 'Mix', paramId: P.fx_delay_mix, defaultValue: 0.25 },
    { label: 'Delay Time L', displayLabel: 'Time L', paramId: P.fx_delay_time_l, min: 1, max: 2000, unit: 'ms', scale: 'log', defaultValue: 375 },
    { label: 'Delay Time R', displayLabel: 'Time R', paramId: P.fx_delay_time_r, min: 1, max: 2000, unit: 'ms', scale: 'log', defaultValue: 375 },
    { label: 'Delay Fdbk', displayLabel: 'Fdbk', paramId: P.fx_delay_feedback, max: 0.95, defaultValue: 0.4 },
    { label: 'Delay LP', displayLabel: 'LP', paramId: P.fx_delay_filter_lp, min: 200, max: 20000, unit: 'Hz', scale: 'log', defaultValue: 12000 },
    { label: 'Delay HP', displayLabel: 'HP', paramId: P.fx_delay_filter_hp, min: 20, max: 5000, unit: 'Hz', scale: 'log', defaultValue: 20 },
    { label: 'Delay Sat', displayLabel: 'Sat', paramId: P.fx_delay_saturation, defaultValue: 0 },
    { label: 'Delay X-FB', displayLabel: 'X-FB', paramId: P.fx_delay_cross_fb, max: 0.95, defaultValue: 0 },
    { label: 'Delay Width', displayLabel: 'Width', paramId: P.fx_delay_width, defaultValue: 1 },
    { label: 'Delay Diff', displayLabel: 'Diff', paramId: P.fx_delay_diffusion, defaultValue: 0 },
    { label: 'Delay Pitch', displayLabel: 'Pitch', paramId: P.fx_delay_pitch, min: -12, max: 12, unit: 'st', defaultValue: 0 },
    { label: 'Delay Pitch2', displayLabel: 'Pitch2', paramId: P.fx_delay_pitch_int2, min: -12, max: 12, unit: 'st', defaultValue: 0 },
    { label: 'Delay Duck', displayLabel: 'Duck', paramId: P.fx_delay_ducking, defaultValue: 0 },
    { label: 'Delay ModR', displayLabel: 'ModR', paramId: P.fx_delay_mod_rate, min: 0.01, max: 10, unit: 'Hz', defaultValue: 0.5 },
    { label: 'Delay ModD', displayLabel: 'ModD', paramId: P.fx_delay_mod_depth, defaultValue: 0 },
  ];

  const FX_KNOBS: Record<string, FxParam[]> = {
    Reverb: REVERB_KNOBS,
    Delay: DELAY_KNOBS,
    Chorus: [
      { label: 'Chorus Mix', displayLabel: 'Mix', paramId: P.fx_chorus_mix, defaultValue: 0.5 },
      { label: 'Chorus Rate', displayLabel: 'Rate', paramId: P.fx_chorus_rate, min: 0.01, max: 20, unit: 'Hz', scale: 'log', defaultValue: 0.6 },
      { label: 'Chorus Depth', displayLabel: 'Depth', paramId: P.fx_chorus_depth, defaultValue: 0.5 },
    ],
    Distortion: [
      { label: 'Distortion Drive', displayLabel: 'Drive', paramId: P.fx_distortion_drive, defaultValue: 0.5 },
      { label: 'Distortion Mix', displayLabel: 'Mix', paramId: P.fx_distortion_mix, defaultValue: 0.5 },
      { label: 'Distortion Tone', displayLabel: 'Tone', paramId: P.fx_distortion_tone, defaultValue: 0.5 },
    ],
    Stereo: [
      // An offset around unity: -1 is mono, 0 leaves the signal as it is, +1
      // doubles the side signal.
      { label: 'Stereo Width', displayLabel: 'Width', paramId: P.fx_stereo_width, min: -1, max: 1, defaultValue: 0 },
    ],
    Phaser: [
      { label: 'Phaser Mix', displayLabel: 'Mix', paramId: P.fx_phaser_mix, defaultValue: 1 },
      { label: 'Phaser Rate', displayLabel: 'Rate', paramId: P.fx_phaser_rate, min: 0.01, max: 10, unit: 'Hz', scale: 'log', defaultValue: 0.4 },
      { label: 'Phaser Depth', displayLabel: 'Depth', paramId: P.fx_phaser_depth, defaultValue: 0.5 },
      // 2 to 12, and anything in between: a stage fades in.
      { label: 'Phaser Stages', displayLabel: 'Stage', paramId: P.fx_phaser_stages, min: 2, max: 12, step: 0.1, defaultValue: 4 },
      // Above zero the peaks between the notches sharpen, below zero the
      // notches narrow.
      { label: 'Phaser Feedback', displayLabel: 'Fdbk', paramId: P.fx_phaser_feedback, min: -1, max: 1, defaultValue: 0 },
    ],
    // The ranges are the engine's (param.zig); Bands and Response belong to
    // Classic, the filter bank: Clear, the linear prediction, has neither.
    Vocoder: [
      { label: 'Vocoder Bands', displayLabel: 'Bands', paramId: P.fx_vocoder_bands, min: 8, max: 40, step: 1, defaultValue: 20 },
      { label: 'Vocoder Response', displayLabel: 'Resp', paramId: P.fx_vocoder_response, min: 1, max: 200, scale: 'log', unit: 'ms', defaultValue: 10 },
      { label: 'Vocoder Formant', displayLabel: 'Formant', paramId: P.fx_vocoder_formant, min: -12, max: 12, unit: 'st', defaultValue: 0 },
      { label: 'Vocoder Sibilance', displayLabel: 'Sibil', paramId: P.fx_vocoder_sibilance, defaultValue: 0.5 },
      { label: 'Vocoder Flatten', displayLabel: 'Flatten', paramId: P.fx_vocoder_flatten, defaultValue: 1 },
      { label: 'Vocoder Mix', displayLabel: 'Mix', paramId: P.fx_vocoder_mix, defaultValue: 0 },
    ],
    Formant: [
      // 0 to 1 from A over E (0.25), I (0.5) and O (0.75) to U.
      { label: 'Formant Vowel', displayLabel: 'Vowel', paramId: P.fx_formant_vowel, defaultValue: 0 },
      // Bass at -1, tenor in the middle, then countertenor, alto and soprano.
      { label: 'Formant Voice', displayLabel: 'Voice', paramId: P.fx_formant_voice, min: -1, max: 1, defaultValue: 0 },
      // The formants twice as wide as sung at -1, half as wide at 1.
      { label: 'Formant Sharp', displayLabel: 'Sharp', paramId: P.fx_formant_sharp, min: -1, max: 1, defaultValue: 0 },
      // How far the formants stand out: in full 24 dB. Zero is out of the signal.
      { label: 'Formant Mix', displayLabel: 'Mix', paramId: P.fx_formant_mix, defaultValue: 0.7 },
    ],
  };

  const REVERB_TYPES: FxOption[] = [
    { label: 'HALL', value: 0 },
    { label: 'ROOM', value: 1 },
    { label: 'PLATE', value: 2 },
    { label: 'CHAMBER', value: 3 },
    { label: 'SPRING', value: 4 },
    { label: 'CATHEDRAL', value: 5 },
  ];

  const DELAY_MODES: FxOption[] = [
    { label: 'STEREO', value: 0 },
    { label: 'P-PONG', value: 1 },
    { label: 'DUAL', value: 2 },
    { label: 'MONO', value: 3 },
  ];

  const DELAY_CHARACTERS: FxOption[] = [
    { label: 'CLEAN', value: 0 },
    { label: 'TAPE', value: 1 },
    { label: 'BBD', value: 2 },
    { label: 'LO-FI', value: 3 },
  ];

  const DELAY_DIVISIONS: FxOption[] = [
    { label: '1/1', value: 0 },
    { label: '1/2', value: 1 },
    { label: '1/4', value: 2 },
    { label: '1/8', value: 3 },
    { label: '1/16', value: 4 },
    { label: '1/8D', value: 5 },
    { label: '1/4T', value: 6 },
  ];

  const DISTORTION_MODES = ['TUBE', 'TAPE', 'FUZZ', 'FOLD', 'CRUSH', 'RECT', 'DIODE', 'CLIP'] as const;

  // The vocoder's two ways (WP-451): Classic,
  // a bank of band filters; Clear, linear prediction, the voice as spoken.
  const VOCODER_MODES = ['CLASSIC', 'CLEAR'] as const;
  /** The controls that only Classic has: shown in Clear as well, marked as not in use. */
  const VOCODER_CLASSIC_ONLY = new Set<number>([P.fx_vocoder_bands, P.fx_vocoder_response]);
  /** The delay character with a tape to saturate: the engine reads Sat for this one alone (delay.zig, process_feedback). */
  const DELAY_TAPE = 1;

  let slots = $state<FxSlot[]>([
    { id: 'rev', type: 'Reverb', bypassed: true },
    { id: 'del', type: 'Delay', bypassed: true },
    { id: 'cho', type: 'Chorus', bypassed: true },
    { id: 'dis', type: 'Distortion', bypassed: true },
    { id: 'ste', type: 'Stereo', bypassed: true },
    { id: 'pha', type: 'Phaser', bypassed: true },
    { id: 'voc', type: 'Vocoder', bypassed: true },
    { id: 'fmt', type: 'Formant', bypassed: true },
  ]);

  // Selects, pills and time fields start from what the engine holds and
  // follow it (follow.svelte.ts). The tab is rebuilt on a whole state only:
  // a single value another client, MIDI or the scene morph set did not reach
  // them (#539).
  const held = (id: number, fallback: number): number => paramStore.stored(id, fallback);
  const readReverbType = () => Math.round(held(83, 0));
  const readDelayMode = () => Math.round(held(86, 0));
  const readDelayLink = () => held(85, 1) >= 0.5;
  const readDelaySync = () => held(87, 0) >= 0.5;
  const readDelayCharacter = () => Math.round(held(98, 0));
  const readDelayFreeze = () => held(104, 0) >= 0.5;
  const readDelayResonator = () => held(111, 0) >= 0.5;
  const readDelayDivision = () => Math.round(held(108, 2));
  const readDistortionMode = () => Math.round(held(82, 0));
  const readVocoderMode = () => Math.round(held(P.fx_vocoder_mode, 0));
  const readDelayTimeL = () => held(66, 375);
  const readDelayTimeR = () => held(84, 375);
  let reverbType = $state(readReverbType());
  let delayMode = $state(readDelayMode());
  let delayLink = $state(readDelayLink());
  let delaySync = $state(readDelaySync());
  let delayCharacter = $state(readDelayCharacter());
  let delayFreeze = $state(readDelayFreeze());
  let delayResonator = $state(readDelayResonator());
  let delayDivision = $state(readDelayDivision());
  let distortionMode = $state(readDistortionMode());
  let vocoderMode = $state(readVocoderMode());
  let vocoderFile = $state(vocoderInputStore.path);
  let delayTimeL = $state(readDelayTimeL());
  let delayTimeR = $state(readDelayTimeR());
  follow(readReverbType, (v) => (reverbType = v));
  follow(readDelayMode, (v) => (delayMode = v));
  follow(readDelayLink, (v) => (delayLink = v));
  follow(readDelaySync, (v) => (delaySync = v));
  follow(readDelayCharacter, (v) => (delayCharacter = v));
  follow(readDelayFreeze, (v) => (delayFreeze = v));
  follow(readDelayResonator, (v) => (delayResonator = v));
  follow(readDelayDivision, (v) => (delayDivision = v));
  follow(readDistortionMode, (v) => (distortionMode = v));
  follow(readVocoderMode, (v) => (vocoderMode = v));
  follow(readDelayTimeL, (v) => (delayTimeL = v));
  follow(readDelayTimeR, (v) => (delayTimeR = v));

  function sendDiscrete(paramId: number, value: number): void {
    paramStore.send(paramId, value);
  }

  function cardKind(type: string): string {
    if (type === 'Delay') return 'delay-card';
    if (type === 'Reverb') return 'reverb-card';
    if (type === 'Distortion') return 'distortion-card';
    if (type === 'Formant') return 'compact-card formant-card';
    if (type === 'Vocoder') return 'compact-card vocoder-card';
    return 'compact-card';
  }

  function knobValue(param: FxParam): number {
    return param.defaultValue ?? 0;
  }

  // Effects the engine runs, with the parameter that carries their amount.
  // Such an effect is on while that amount is away from zero (the stereo
  // width goes both ways): the switch of its card shows that state and sets
  // it. The other cards are not in the engine yet; their switch only marks
  // the card.
  const FX_MIX_PARAM: Record<string, number> = { Reverb: 61, Delay: 65, Chorus: 68, Distortion: 72, Stereo: 74, Phaser: 153, Formant: 81, Vocoder: P.fx_vocoder_mix };
  // Amount an effect comes back with when it was never on before.
  const FX_MIX_DEFAULT: Record<string, number> = { Reverb: 0.3, Delay: 0.25, Chorus: 0.5, Distortion: 0.5, Stereo: 0.5, Phaser: 1, Formant: 0.7, Vocoder: 1 };
  const FX_ON_ABOVE = 0.001;

  function isBypassed(slot: FxSlot): boolean {
    const mixId = FX_MIX_PARAM[slot.type];
    if (mixId === undefined) return slot.bypassed;
    return Math.abs(paramStore.stored(mixId, 0)) <= FX_ON_ABOVE;
  }

  function toggleBypass(idx: number): void {
    const slot = slots[idx];
    const mixId = FX_MIX_PARAM[slot.type];
    if (mixId === undefined) {
      slots[idx] = { ...slot, bypassed: !slot.bypassed };
      return;
    }
    const mix = paramStore.stored(mixId, 0);
    if (Math.abs(mix) > FX_ON_ABOVE) {
      lastMix[slot.type] = mix;
      paramStore.send(mixId, 0);
    } else {
      paramStore.send(mixId, lastMix[slot.type] ?? FX_MIX_DEFAULT[slot.type]);
    }
  }

  function setReverbType(value: number): void {
    reverbType = value;
    sendDiscrete(83, value);
  }

  function setDelayMode(value: number): void {
    delayMode = value;
    sendDiscrete(86, value);
  }

  function setDelayToggle(kind: 'link' | 'sync' | 'freeze' | 'resonator'): void {
    if (kind === 'link') {
      delayLink = !delayLink;
      sendDiscrete(85, delayLink ? 1 : 0);
      if (delayLink) {
        delayTimeR = delayTimeL;
        sendDiscrete(84, delayTimeR);
      }
      return;
    }

    if (kind === 'sync') {
      delaySync = !delaySync;
      sendDiscrete(87, delaySync ? 1 : 0);
      return;
    }

    if (kind === 'freeze') {
      delayFreeze = !delayFreeze;
      sendDiscrete(104, delayFreeze ? 1 : 0);
      return;
    }

    delayResonator = !delayResonator;
    sendDiscrete(111, delayResonator ? 1 : 0);
    if (delayResonator && delayTimeL > 50) {
      delayTimeL = 50;
      sendDiscrete(66, delayTimeL);
    }
  }

  function setDelayCharacter(value: number): void {
    delayCharacter = value;
    sendDiscrete(98, value);
  }

  function setDelayDivision(value: number): void {
    delayDivision = value;
    sendDiscrete(108, value);
  }

  function setVocoderMode(index: number): void {
    vocoderMode = index;
    sendDiscrete(P.fx_vocoder_mode, index);
  }

  function setDistortionMode(index: number): void {
    distortionMode = index;
    // The engine's modes in this order (dsp/effects/distortion.zig); the
    // choice stayed on screen and the engine kept TUBE (#531).
    sendDiscrete(82, index);
  }

  // Link and resonator are the engine's (dsp/effects/delay.zig: linked, the
  // right time follows the left). Two effects enforced them here and sent
  // times whenever the tab was made, with a state of the engine or the host
  // the UI had not set: a full sync changed the sound (#539). The toggles
  // above still set what a player switches on.

  const visibleDelayKnobs = $derived.by(() => DELAY_KNOBS
    .filter((param) => {
      if (delaySync && (param.paramId === 66 || param.paramId === 84)) return false;
      if (delayLink && param.paramId === 84) return false;
      return true;
    })
    .map((param) => {
      if (param.paramId === 66) {
        return { ...param, max: delayResonator ? 50 : 2000 };
      }
      return param;
    }));

</script>

<section class="fx-section" aria-label="Effects Chain">
  <div class="fx-layout">
    <div class="fx-chain-area">
      <div class="fx-title-row">
        <h3 class="section-title" data-section="fx">FX CHAIN</h3>
        <!-- The order the engine runs the effects in. The cards below stay where they are. -->
        <FxOrder />
      </div>
      <div class="fx-chain">
        {#each slots as slot, i}
          <div
            class="fx-card {cardKind(slot.type)}"
            class:bypassed={isBypassed(slot)}
          >
            <div class="fx-header">
              <span class="fx-name">{slot.type}</span>
              <button
                class="bypass-btn"
                class:active={!isBypassed(slot)}
                aria-label="{slot.type} Bypass"
                aria-pressed={!isBypassed(slot)}
                data-testid="btn-fx-{slot.type.toLowerCase()}-bypass"
                data-param-id={FX_MIX_PARAM[slot.type]} data-value="on" data-off={0}
                onclick={() => toggleBypass(i)}
              >
                {isBypassed(slot) ? 'OFF' : 'ON'}
              </button>
            </div>

            {#if slot.type === 'Reverb'}
              <div class="fx-inline-panel fx-inline-panel--reverb">
                <div class="fx-knob-grid fx-knob-grid--reverb">
                  {#each REVERB_KNOBS as param}
                    <Knob
                      label={param.label}
                      displayLabel={param.displayLabel}
                      paramId={param.paramId}
                      value={knobValue(param)}
                      min={param.min ?? 0}
                      max={param.max ?? 1}
                      scale={param.scale ?? 'linear'}
                      unit={param.unit ?? ''}
                      color="var(--color-fx)"
                      defaultValue={param.defaultValue}
                    />
                  {/each}
                </div>
                <div class="fx-control-bank">
                  <span class="fx-control-label">TYPE</span>
                  <select
                    class="fx-select"
                    aria-label="Reverb Type"
                    data-testid="select-fx-reverb-type"
                    data-param-id={P.fx_reverb_type}
                    onchange={(e) => setReverbType(Number(e.currentTarget.value))}
                  >
                    {#each REVERB_TYPES as type}
                      <option data-value={type.value} value={type.value} selected={reverbType === type.value}>{type.label}</option>
                    {/each}
                  </select>
                </div>
              </div>
            {:else if slot.type === 'Delay'}
              <div class="delay-toolbar">
                <div class="delay-control-bank">
                  <span class="fx-control-label">MODE</span>
                  <div class="fx-pill-group fx-pill-group--mode">
                    {#each DELAY_MODES as mode}
                      <button
                        class="fx-pill"
                        class:active={delayMode === mode.value}
                        aria-label="Delay Mode {mode.label}"
                        aria-pressed={delayMode === mode.value}
                        data-testid="pill-fx-delay-mode-{mode.label.toLowerCase()}"
                        data-param-id={P.fx_delay_mode} data-value={mode.value}
                        onclick={() => setDelayMode(mode.value)}
                      >{mode.label}</button>
                    {/each}
                  </div>
                </div>
                <div class="delay-control-bank delay-control-bank--tight">
                  <span class="fx-control-label">TIME</span>
                  <div class="fx-pill-group fx-pill-group--toggle">
                    <button
                      class="fx-pill"
                      class:active={delayLink}
                      aria-label="Delay Link L/R"
                      aria-pressed={delayLink}
                      data-testid="pill-fx-delay-link"
                      data-param-id={P.fx_delay_link} data-value={1} data-off={0} data-moves={P.fx_delay_time_r}
                      onclick={() => setDelayToggle('link')}
                    >LINK</button>
                    <button
                      class="fx-pill"
                      class:active={delaySync}
                      aria-label="Delay Tempo Sync"
                      aria-pressed={delaySync}
                      data-testid="pill-fx-delay-sync"
                      data-param-id={P.fx_delay_sync} data-value={1} data-off={0}
                      onclick={() => setDelayToggle('sync')}
                    >SYNC</button>
                  </div>
                </div>
              </div>
              <div class="delay-toolbar delay-toolbar--secondary">
                <div class="delay-control-bank">
                  <span class="fx-control-label">CHAR</span>
                  <div class="fx-pill-group fx-pill-group--character">
                    {#each DELAY_CHARACTERS as character}
                      <button
                        class="fx-pill"
                        class:active={delayCharacter === character.value}
                        aria-label="Delay Character {character.label}"
                        aria-pressed={delayCharacter === character.value}
                        data-testid="pill-fx-delay-char-{character.label.toLowerCase()}"
                        data-param-id={P.fx_delay_character} data-value={character.value}
                        onclick={() => setDelayCharacter(character.value)}
                      >{character.label}</button>
                    {/each}
                  </div>
                </div>
                <div class="delay-control-bank delay-control-bank--tight">
                  <span class="fx-control-label">LIVE</span>
                  <div class="fx-pill-group fx-pill-group--toggle">
                    <button
                      class="fx-pill"
                      class:active={delayFreeze}
                      aria-label="Delay Freeze"
                      aria-pressed={delayFreeze}
                      data-testid="pill-fx-delay-freeze"
                      data-param-id={P.fx_delay_freeze} data-value={1} data-off={0}
                      onclick={() => setDelayToggle('freeze')}
                    >FRZ</button>
                    <button
                      class="fx-pill"
                      class:active={delayResonator}
                      aria-label="Delay Resonator"
                      aria-pressed={delayResonator}
                      data-testid="pill-fx-delay-resonator"
                      data-param-id={P.fx_delay_resonator} data-value={1} data-off={0} data-moves={P.fx_delay_time_l}
                      onclick={() => setDelayToggle('resonator')}
                    >RES</button>
                  </div>
                </div>
                {#if delaySync}
                  <div class="delay-control-bank">
                    <span class="fx-control-label">NOTE</span>
                    <div class="fx-pill-group fx-pill-group--division">
                      {#each DELAY_DIVISIONS as division}
                        <button
                          class="fx-pill"
                          class:active={delayDivision === division.value}
                          aria-label="Delay Division {division.label}"
                          aria-pressed={delayDivision === division.value}
                          data-testid="pill-fx-delay-div-{division.label}"
                          data-param-id={P.fx_delay_note_div} data-value={division.value}
                          onclick={() => setDelayDivision(division.value)}
                        >{division.label}</button>
                      {/each}
                    </div>
                  </div>
                {/if}
              </div>
              <div class="fx-knob-grid fx-knob-grid--delay">
                {#each visibleDelayKnobs as param}
                  {#if param.paramId === 66}
                    <Knob
                      label={param.label}
                      displayLabel={param.displayLabel}
                      paramId={param.paramId}
                      bind:value={delayTimeL}
                      min={param.min ?? 0}
                      max={param.max ?? 1}
                      scale={param.scale ?? 'linear'}
                      unit={param.unit ?? ''}
                      color="var(--color-fx)"
                      defaultValue={param.defaultValue}
                    />
                  {:else if param.paramId === 84}
                    <Knob
                      label={param.label}
                      displayLabel={param.displayLabel}
                      paramId={param.paramId}
                      bind:value={delayTimeR}
                      min={param.min ?? 0}
                      max={param.max ?? 1}
                      scale={param.scale ?? 'linear'}
                      unit={param.unit ?? ''}
                      color="var(--color-fx)"
                      defaultValue={param.defaultValue}
                    />
                  {:else}
                    {@const idle = param.paramId === P.fx_delay_saturation && delayCharacter !== DELAY_TAPE}
                    <div
                      class:knob--idle={idle}
                      title={idle ? 'Sat: Tape only, the other characters have no tape to saturate' : undefined}
                      data-testid="delay-knob-{param.displayLabel?.toLowerCase()}"
                      data-idle={idle ? 'true' : 'false'}
                    >
                      <Knob
                        label={param.label}
                        displayLabel={param.displayLabel}
                        paramId={param.paramId}
                        value={knobValue(param)}
                        min={param.min ?? 0}
                        max={param.max ?? 1}
                        scale={param.scale ?? 'linear'}
                        unit={param.unit ?? ''}
                        color="var(--color-fx)"
                        defaultValue={param.defaultValue}
                      />
                    </div>
                  {/if}
                {/each}
              </div>
            {:else if slot.type === 'Vocoder'}
              <div class="vocoder-toolbar">
                <span class="fx-control-label">MODE</span>
                <select
                  class="fx-select"
                  aria-label="Vocoder Mode"
                  data-testid="select-fx-vocoder-mode"
                  data-param-id={P.fx_vocoder_mode}
                  onchange={(e) => setVocoderMode(Number(e.currentTarget.value))}
                >
                  {#each VOCODER_MODES as mode, index}
                    <option data-value={index} value={index} selected={vocoderMode === index}>{mode}</option>
                  {/each}
                </select>
                <!-- What the vocoder hears: a WAV file the engine plays to it,
                     else the plugin's sidechain or the interface's first input
                     (engine started with --modulator-input), else silence. -->
                <div class="vocoder-input" data-testid="vocoder-input">
                  <span class="fx-control-label">MODULATOR</span>
                  <input
                    class="vocoder-input__file"
                    type="text"
                    placeholder="/path/to/voice.wav"
                    aria-label="Vocoder modulator file"
                    data-testid="input-vocoder-file"
                    bind:value={vocoderFile}
                    onkeydown={(e) => { if (e.key === 'Enter') vocoderInputStore.play(vocoderFile); }}
                  />
                  <button
                    class="fx-pill"
                    data-testid="btn-vocoder-file-play"
                    disabled={vocoderInputStore.busy}
                    onclick={() => vocoderInputStore.play(vocoderFile)}
                  >PLAY</button>
                  <button
                    class="fx-pill"
                    data-testid="btn-vocoder-file-off"
                    disabled={vocoderInputStore.busy || !vocoderInputStore.playing}
                    onclick={() => vocoderInputStore.stop()}
                  >OFF</button>
                  <span
                    class="vocoder-input__state"
                    class:vocoder-input__state--error={vocoderInputStore.lastError !== ''}
                    data-testid="label-vocoder-input"
                    data-test-text
                    title={vocoderInputStore.playing ? vocoderInputStore.file : 'Without a file: the plugin\'s sidechain or the interface\'s first input (--modulator-input), else silence'}
                  >
                    {#if vocoderInputStore.lastError}
                      {vocoderInputStore.lastError}
                    {:else if vocoderInputStore.playing}
                      {vocoderInputStore.file.split('/').pop()}
                    {:else}
                      live input or silence
                    {/if}
                  </span>
                </div>
              </div>
              <div class="fx-knob-grid fx-knob-grid--vocoder">
                {#each FX_KNOBS.Vocoder as param}
                  {@const idle = vocoderMode !== 0 && VOCODER_CLASSIC_ONLY.has(param.paramId)}
                  <div
                    class:knob--idle={idle}
                    title={idle ? `${param.displayLabel}: Classic only, Clear has no band filters` : undefined}
                    data-testid="vocoder-knob-{param.displayLabel?.toLowerCase()}"
                    data-idle={idle ? 'true' : 'false'}
                  >
                    <Knob
                      label={param.label}
                      displayLabel={param.displayLabel}
                      paramId={param.paramId}
                      value={knobValue(param)}
                      min={param.min ?? 0}
                      max={param.max ?? 1}
                      step={param.step}
                      scale={param.scale ?? 'linear'}
                      unit={param.unit ?? ''}
                      color="var(--color-fx)"
                      defaultValue={param.defaultValue}
                    />
                  </div>
                {/each}
              </div>
            {:else if slot.type === 'Distortion'}
              <div class="fx-inline-panel fx-inline-panel--distortion">
                <div class="fx-knob-grid fx-knob-grid--distortion">
                  {#each FX_KNOBS.Distortion as param}
                    <Knob
                      label={param.label}
                      displayLabel={param.displayLabel}
                      paramId={param.paramId}
                      value={knobValue(param)}
                      min={param.min ?? 0}
                      max={param.max ?? 1}
                      scale={param.scale ?? 'linear'}
                      unit={param.unit ?? ''}
                      color="var(--color-fx)"
                      defaultValue={param.defaultValue}
                    />
                  {/each}
                </div>
                <div class="fx-control-bank">
                  <span class="fx-control-label">MODE</span>
                  <select
                    class="fx-select"
                    aria-label="Distortion Mode"
                    data-testid="select-fx-distortion-mode"
                    data-param-id={P.fx_distortion_mode}
                    onchange={(e) => setDistortionMode(Number(e.currentTarget.value))}
                  >
                    {#each DISTORTION_MODES as mode, index}
                      <option data-value={index} value={index} selected={distortionMode === index}>{mode}</option>
                    {/each}
                  </select>
                </div>
              </div>
            {:else if FX_KNOBS[slot.type]}
              <div class="fx-knob-grid fx-knob-grid--compact" class:fx-knob-grid--five={FX_KNOBS[slot.type].length === 5}>
                {#each FX_KNOBS[slot.type] as param}
                  <Knob
                    label={param.label}
                    displayLabel={param.displayLabel}
                    paramId={param.paramId}
                    value={knobValue(param)}
                    min={param.min ?? 0}
                    max={param.max ?? 1}
                    step={param.step}
                    scale={param.scale ?? 'linear'}
                    unit={param.unit ?? ''}
                    color="var(--color-fx)"
                    defaultValue={param.defaultValue}
                  />
                {/each}
              </div>
            {/if}
          </div>
        {/each}
      </div>
    </div>

    <div class="eq-area">
      <h3 class="section-title">EQ</h3>
      <EqEditor />
    </div>
  </div>
</section>

<style>
/* ══ FXTAB ═════════════════════════════════════════════════
 * WAS: FX Chain mit 8 Effekten + 8-Band EQ
 * STIL: .fx-section, .fx-chain, .fx-card, .eq-area
 * FIXIERT: Gesamtlayout (fx-chain + eq nebeneinander), Card-Größen
 * BODY: FX-Knob-Werte, Bypass-States, EQ-Bänder
 * ══════════════════════════════════════════════════════════ */
  .fx-section {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    padding: 0.375rem;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    box-shadow: var(--panel-shadow);
    overflow: hidden;
    height: 100%;
  }

  .section-title {
    margin: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: var(--color-fx);
    text-shadow: 0 0 12px color-mix(in srgb, var(--color-fx) 40%, transparent);
    flex-shrink: 0;
  }

  .fx-layout {
    flex: 1;
    display: flex;
    gap: 6px;
    min-height: 0;
  }

  .fx-title-row {
    display: flex;
    align-items: center;
    gap: 0.75rem;
    min-width: 0;
    flex-shrink: 0;
  }

  .fx-chain-area {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-width: 0;
    min-height: 0;
  }

  .fx-chain {
    flex: 1;
    display: grid;
    grid-template-columns: repeat(6, minmax(0, 1fr));
    grid-template-rows: repeat(3, minmax(0, 1fr));
    grid-auto-flow: row dense;
    gap: 4px;
    min-height: 0;
  }

  .fx-card {
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    padding: 0.3rem 0.35rem;
    min-width: 0;
    min-height: 0;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 6px;
    overflow: hidden;
    transition: opacity 0.15s ease, border-color 0.15s ease, box-shadow 0.15s ease;
  }

  .fx-card.bypassed {
    opacity: 0.45;
  }

  .reverb-card {
    grid-column: span 2;
  }

  /* Three columns wide and two rows high: its fourteen knobs stand in two
     rows of seven. The column this leaves goes to the formant card. */
  .delay-card {
    grid-column: span 3;
    grid-row: span 2;
    /* Name, mode and time in one line; character and live in the second;
       the knobs under them. */
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto;
    grid-template-rows: auto auto minmax(0, 1fr);
    column-gap: 6px;
    row-gap: 3px;
    align-items: center;
  }

  /* The header gives its two pieces to the grid of the card: the name
     first, the switch at the right end, mode and time between them. */
  .delay-card > .fx-header {
    display: contents;
  }

  .delay-card > .fx-header > .fx-name {
    grid-column: 1;
    grid-row: 1;
  }

  .delay-card > .fx-header > .bypass-btn {
    grid-column: 3;
    grid-row: 1;
  }

  .delay-card > .delay-toolbar {
    grid-column: 2;
    grid-row: 1;
    flex-wrap: nowrap;
  }

  .delay-card > .delay-toolbar--secondary {
    grid-column: 1 / -1;
    grid-row: 2;
  }

  .delay-card > .fx-knob-grid--delay {
    grid-column: 1 / -1;
    grid-row: 3;
    align-self: start;
  }

  .formant-card {
    grid-column: span 2;
  }

  /* Three columns, the last row's free ones with its own: what it sings with
     and how in the line of its name, its six knobs in one row under it. In
     one column the three lay over each other. */
  .vocoder-card {
    grid-column: span 3;
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto;
    grid-template-rows: auto minmax(0, 1fr);
    column-gap: 10px;
    row-gap: 3px;
    align-items: center;
  }

  .vocoder-card > .fx-header {
    display: contents;
  }

  .vocoder-card > .fx-header > .fx-name {
    grid-column: 1;
    grid-row: 1;
  }

  .vocoder-card > .fx-header > .bypass-btn {
    grid-column: 3;
    grid-row: 1;
  }

  .vocoder-card > .vocoder-toolbar {
    grid-column: 2;
    grid-row: 1;
    display: flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
  }

  .vocoder-card > .fx-knob-grid--vocoder {
    grid-column: 1 / -1;
    grid-row: 2;
    grid-template-columns: repeat(6, minmax(0, 1fr));
  }

  .vocoder-input {
    display: flex;
    flex: 1 1 auto;
    align-items: center;
    gap: 6px;
    min-width: 0;
    margin-left: 6px;
  }

  .vocoder-input__file {
    flex: 1 1 6rem;
    min-width: 0;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    height: 20px;
    padding: 2px 6px;
    background: var(--bg-recessed);
    color: var(--text-primary);
    border: 1px solid var(--border-glow);
    border-radius: 3px;
  }

  .vocoder-input__state {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-secondary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    max-width: 12rem;
  }

  .vocoder-input__state--error {
    color: var(--color-filter);
  }

  .knob--idle {
    opacity: 0.45;
  }

  .distortion-card {
    grid-column: span 2;
  }

  .fx-inline-panel {
    display: grid;
    gap: 6px;
    flex: 1;
    min-height: 0;
    align-items: stretch;
  }

  .fx-inline-panel--reverb {
    grid-template-columns: minmax(0, 1.45fr) minmax(88px, 0.55fr);
  }

  .fx-inline-panel--distortion {
    grid-template-columns: minmax(0, 1.2fr) minmax(128px, 0.8fr);
  }

  .fx-header {
    display: flex;
    align-items: center;
    gap: 0.25rem;
    flex-shrink: 0;
  }

  .fx-name {
    color: var(--color-fx);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.6875rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    min-width: 0;
    flex: 1;
  }

  .bypass-btn {
    background: color-mix(in srgb, var(--color-fx) 10%, transparent);
    border: 1px solid color-mix(in srgb, var(--color-fx) 22%, transparent);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    padding: 0.1rem 0.35rem;
    cursor: pointer;
    transition: all 0.15s ease;
    flex-shrink: 0;
  }

  .bypass-btn.active {
    background: color-mix(in srgb, var(--color-fx) 24%, transparent);
    color: var(--color-fx);
    border-color: color-mix(in srgb, var(--color-fx) 42%, transparent);
  }

  .fx-pill-matrix {
    display: grid;
    gap: 2px;
    flex-shrink: 0;
  }

  .fx-pill-matrix--reverb {
    grid-template-columns: repeat(3, minmax(0, 1fr));
  }

  .fx-pill-matrix--distortion {
    grid-template-columns: repeat(4, minmax(0, 1fr));
  }

  .fx-control-bank {
    display: flex;
    flex-direction: column;
    gap: 4px;
    min-width: 0;
    min-height: 0;
    padding-left: 6px;
    border-left: 1px solid color-mix(in srgb, var(--border-subtle) 80%, transparent);
  }

  .fx-control-label {
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.1em;
    text-transform: uppercase;
    white-space: nowrap;
    flex-shrink: 0;
  }

  /* Its own look, as the selects of the oscillators: with the system's it
     stood as a light grey box in the dark card. */
  .fx-select {
    appearance: none;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 4px;
    color: var(--color-fx);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    padding: 2px 16px 2px 6px;
    height: 20px;
    cursor: pointer;
    outline: none;
    background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='8' height='5'%3E%3Cpath d='M0 0l4 5 4-5z' fill='%23888'/%3E%3C/svg%3E");
    background-repeat: no-repeat;
    background-position: right 5px center;
  }

  .fx-select:focus {
    border-color: var(--color-fx);
  }

  .fx-select option {
    background: var(--bg-panel);
    color: var(--text-primary);
  }

  .delay-toolbar {
    display: flex;
    flex-wrap: wrap;
    gap: 4px;
    align-items: flex-start;
    flex-shrink: 0;
  }

  .delay-toolbar--secondary {
    margin-top: -1px;
  }

  .delay-control-bank {
    display: flex;
    align-items: center;
    gap: 6px;
    padding: 2px 5px;
    border: 1px solid color-mix(in srgb, var(--border-subtle) 78%, transparent);
    border-radius: 4px;
    background: color-mix(in srgb, var(--bg-elevated) 40%, transparent);
    min-width: 0;
  }

  .delay-control-bank--tight {
    flex: 0 0 auto;
  }

  .fx-pill-group {
    display: flex;
    flex-wrap: wrap;
    gap: 2px;
    min-width: 0;
  }

  .fx-pill-group--mode {
    flex: 1 1 17rem;
  }

  .fx-pill-group--character {
    flex: 1 1 14rem;
  }

  .fx-pill-group--toggle {
    flex: 0 0 auto;
  }

  .fx-pill-group--division {
    flex: 1 1 14rem;
  }

  .fx-pill {
    min-width: 0;
    background: color-mix(in srgb, var(--color-fx) 8%, transparent);
    border: 1px solid color-mix(in srgb, var(--color-fx) 18%, transparent);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.06em;
    padding: 0.12rem 0.35rem;
    cursor: pointer;
    transition: all 0.12s ease;
    white-space: nowrap;
  }

  .fx-pill:hover {
    color: var(--text-primary);
    border-color: color-mix(in srgb, var(--color-fx) 35%, transparent);
  }

  .fx-pill.active {
    background: color-mix(in srgb, var(--color-fx) 24%, transparent);
    color: var(--color-fx);
    border-color: color-mix(in srgb, var(--color-fx) 45%, transparent);
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-fx) 18%, transparent);
  }

  .fx-knob-grid {
    display: grid;
    gap: 2px;
    justify-items: center;
    align-items: end;
    min-height: 0;
    flex: 1;
  }

  .fx-knob-grid--delay {
    grid-template-columns: repeat(7, minmax(0, 1fr));
    align-items: start;
    row-gap: 1px;
  }

  .fx-knob-grid--reverb {
    grid-template-columns: repeat(4, minmax(0, 1fr));
    align-items: center;
  }

  .fx-knob-grid--distortion {
    grid-template-columns: repeat(3, minmax(0, 1fr));
    align-items: center;
  }

  .fx-knob-grid--compact {
    grid-template-columns: repeat(auto-fit, minmax(52px, 1fr));
  }

  /* Five knobs in the width of one card: equal cells, smaller knobs. */
  .fx-knob-grid--five {
    grid-template-columns: repeat(5, minmax(0, 1fr));
  }

  .fx-knob-grid--five :global(.knob) {
    width: 100%;
    min-width: 0;
  }

  .fx-knob-grid--five :global(.knob-label) {
    letter-spacing: 0.02em;
  }

  .fx-knob-grid--five :global(.knob-visual) {
    width: 1.7rem;
    height: 1.7rem;
  }

  .fx-knob-grid--five :global(.knob-body) {
    width: 1.2rem;
    height: 1.2rem;
  }

  /* Two rows of seven in the height of two grid rows. */
  .delay-card :global(.knob) {
    width: 3.25rem;
    gap: 0.05rem;
  }

  .delay-card :global(.knob-visual) {
    width: 1.8rem;
    height: 1.8rem;
  }

  .delay-card :global(.knob-body) {
    width: 1.3rem;
    height: 1.3rem;
  }

  .reverb-card :global(.knob) {
    width: 2.05rem;
    gap: 0.05rem;
  }

  .distortion-card :global(.knob) {
    width: 2.55rem;
    gap: 0.1rem;
  }

  .compact-card :global(.knob) {
    width: 2.85rem;
    gap: 0.15rem;
  }

  .reverb-card :global(.knob-visual) {
    width: 1.45rem;
    height: 1.45rem;
  }

  .distortion-card :global(.knob-visual) {
    width: 1.7rem;
    height: 1.7rem;
  }

  .compact-card :global(.knob-visual) {
    width: 2rem;
    height: 2rem;
  }

  .reverb-card :global(.knob-body) {
    width: 0.98rem;
    height: 0.98rem;
  }

  .distortion-card :global(.knob-body) {
    width: 1.2rem;
    height: 1.2rem;
  }

  .compact-card :global(.knob-body) {
    width: 1.4rem;
    height: 1.4rem;
  }

  .reverb-card :global(.knob-label),
  .distortion-card :global(.knob-label),
  .compact-card :global(.knob-label) {
    font-size: 0.625rem;
    line-height: 1;
  }

  .eq-area {
    flex: 0 0 300px;
    display: flex;
    flex-direction: column;
    gap: 0.25rem;
    min-height: 0;
  }

</style>
