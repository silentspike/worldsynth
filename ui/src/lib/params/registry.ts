import { P, SPEC, SHARED_PARAMS } from '$lib/params/engine';
/** Parameter registry (WP-124, WP-125): how the UI names, groups and colours the engine's
 *  parameters. Their range, default, step and unit are the engine's (`entry`, SPEC). */

export type ParamGroup =
  | 'Master'
  | 'Layer'
  | 'OSC'
  | 'Filter'
  | 'Envelope'
  | 'LFO'
  | 'FX'
  | 'Macros'
  | 'Arp';

export interface ParamMeta {
  id: number;
  label: string;
  group: ParamGroup;
  min: number;
  max: number;
  step: number;
  unit: string;
  defaultValue: number;
  /** Each layer has its own (every parameter but the shared ones, SHARED_PARAMS);
   *  `scripts/gen-ui-params.py --check` holds this in step with the engine. */
  perLayer: boolean;
  color: string;
}

/**
 * A parameter of the engine as the registry holds it: range, default, step
 * and unit from the engine's spec (param.zig, `SPEC` in engine.ts, #539
 * A20), each layer's or the engine's as `SHARED_PARAMS` says; here only how
 * the UI names, groups and colours it. The registry kept numbers of its own:
 * 100 of the 232 parameters were missing, 8 ranges and 16 defaults were off.
 */
function entry(id: number, label: string, group: ParamGroup, color: string): ParamMeta {
  const spec = SPEC[id];
  return {
    id,
    label,
    group,
    min: spec.min,
    max: spec.max,
    step: spec.step,
    unit: spec.unit,
    defaultValue: spec.default,
    perLayer: !SHARED_PARAMS.includes(id),
    color,
  };
}

export const PARAM_REGISTRY: ParamMeta[] = [
  // ── Master ──
  entry(P.master_volume, 'Volume', 'Master', 'var(--color-master)'),
  entry(P.master_pan, 'Pan', 'Layer', 'var(--color-master)'),
  entry(P.layer_level, 'Layer Level', 'Layer', 'var(--color-master)'),
  entry(P.layer_key_low, 'Lowest Key', 'Layer', 'var(--color-master)'),
  entry(P.layer_key_high, 'Highest Key', 'Layer', 'var(--color-master)'),
  entry(P.layer_vel_low, 'Lowest Velocity', 'Layer', 'var(--color-master)'),
  entry(P.layer_vel_high, 'Highest Velocity', 'Layer', 'var(--color-master)'),
  entry(P.layer_output, 'Layer Output', 'Layer', 'var(--color-master)'),

  // ── Phase Modes (per-OSC) ──
  entry(P.osc1_phase_mode, 'OSC 1 Phase', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_phase_mode, 'OSC 2 Phase', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_phase_mode, 'OSC 3 Phase', 'OSC', 'var(--color-osc)'),

  // ── OSC 1 (base 10) ──
  entry(P.osc1_engine, 'OSC 1 Engine', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_detune, 'OSC 1 Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_octave, 'OSC 1 Octave', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_level, 'OSC 1 Level', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_pan, 'OSC 1 Pan', 'OSC', 'var(--color-osc)'),

  // ── OSC 2 (base 15) ──
  entry(P.osc2_engine, 'OSC 2 Engine', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_detune, 'OSC 2 Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_octave, 'OSC 2 Octave', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_level, 'OSC 2 Level', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_pan, 'OSC 2 Pan', 'OSC', 'var(--color-osc)'),

  // ── OSC 3 (base 20) ──
  entry(P.osc3_engine, 'OSC 3 Engine', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_detune, 'OSC 3 Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_octave, 'OSC 3 Octave', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_level, 'OSC 3 Level', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_pan, 'OSC 3 Pan', 'OSC', 'var(--color-osc)'),

  // ── Sync/Ring (OSC2/3 only) ──
  entry(P.osc2_sync, 'OSC 2 Sync', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_sync, 'OSC 3 Sync', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_ring, 'OSC 2 Ring', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_ring, 'OSC 3 Ring', 'OSC', 'var(--color-osc)'),

  // ── Sub Oscillator ──
  entry(P.sub_shape, 'Sub Shape', 'OSC', 'var(--color-osc)'),
  entry(P.sub_level, 'Sub Level', 'OSC', 'var(--color-osc)'),

  // ── Filter (base 30) ──
  entry(P.filter_type, 'Filter Type', 'Filter', 'var(--color-filter)'),
  entry(P.filter_cutoff, 'Cutoff', 'Filter', 'var(--color-filter)'),
  entry(P.filter_resonance, 'Resonance', 'Filter', 'var(--color-filter)'),
  entry(P.filter_drive, 'Drive', 'Filter', 'var(--color-filter)'),

  // ── Filter 2 (serial, 0=off) ──
  entry(P.filter2_type, 'Filter 2 Type', 'Filter', 'var(--color-filter)'),
  entry(P.filter2_cutoff, 'Filter 2 Cutoff', 'Filter', 'var(--color-filter)'),
  entry(P.filter2_resonance, 'Filter 2 Reso', 'Filter', 'var(--color-filter)'),
  entry(P.filter2_drive, 'Filter 2 Drive', 'Filter', 'var(--color-filter)'),

  // ── Filter Extended (SOTA 2026) ──
  entry(P.filter_sub_mode, 'Filter Sub Mode', 'Filter', 'var(--color-filter)'),
  entry(P.filter_morph, 'Filter Morph', 'Filter', 'var(--color-filter)'),

  // ── Envelope (base 40) ──
  entry(P.env_attack, 'Attack', 'Envelope', 'var(--color-mod)'),
  entry(P.env_decay, 'Decay', 'Envelope', 'var(--color-mod)'),
  entry(P.env_sustain, 'Sustain', 'Envelope', 'var(--color-mod)'),
  entry(P.env_release, 'Release', 'Envelope', 'var(--color-mod)'),
  entry(P.env_key_follow, 'Env Key Follow', 'Envelope', 'var(--color-mod)'),
  // The filter and the mod envelope of every voice (#541).
  entry(P.fenv_amount, 'F.Env Amount', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_attack, 'F.Env Attack', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_decay, 'F.Env Decay', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_sustain, 'F.Env Sustain', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_release, 'F.Env Release', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_velocity, 'F.Env Velocity', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_curve, 'F.Env Curve', 'Envelope', 'var(--color-filter)'),
  entry(P.fenv_attack_curve, 'F.Env Attack Curve', 'Envelope', 'var(--color-filter)'),
  entry(P.menv_attack, 'M.Env Attack', 'Envelope', 'var(--color-mod)'),
  entry(P.menv_decay, 'M.Env Decay', 'Envelope', 'var(--color-mod)'),
  entry(P.menv_sustain, 'M.Env Sustain', 'Envelope', 'var(--color-mod)'),
  entry(P.menv_release, 'M.Env Release', 'Envelope', 'var(--color-mod)'),
  entry(P.menv_curve, 'M.Env Curve', 'Envelope', 'var(--color-mod)'),
  entry(P.menv_attack_curve, 'M.Env Attack Curve', 'Envelope', 'var(--color-mod)'),

  // ── Filter Extended 2 ──
  entry(P.filter_keytrack, 'Filter Key Track', 'Filter', 'var(--color-filter)'),
  entry(P.filter_routing, 'Filter Routing', 'Filter', 'var(--color-filter)'),

  // ── LFO (base 50) ──
  entry(P.lfo_waveform, 'LFO Waveform', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_rate, 'LFO Rate', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_depth, 'LFO Depth', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_sync, 'LFO Sync', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_ratio, 'LFO Ratio', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_retrigger, 'LFO Retrigger', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_fade_in, 'LFO Fade In', 'LFO', 'var(--color-mod)'),
  // The four MSEGs of the layer (#540): how each starts, its length, smoothing, range, phase.
  entry(P.mseg1_trigger, 'MSEG 1 Trigger', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_sync, 'MSEG 1 Sync', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_time, 'MSEG 1 Time', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_beats, 'MSEG 1 Note', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_smooth, 'MSEG 1 Smooth', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_bipolar, 'MSEG 1 Bipolar', 'LFO', 'var(--color-mod)'),
  entry(P.mseg1_phase, 'MSEG 1 Phase', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_trigger, 'MSEG 2 Trigger', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_sync, 'MSEG 2 Sync', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_time, 'MSEG 2 Time', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_beats, 'MSEG 2 Note', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_smooth, 'MSEG 2 Smooth', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_bipolar, 'MSEG 2 Bipolar', 'LFO', 'var(--color-mod)'),
  entry(P.mseg2_phase, 'MSEG 2 Phase', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_trigger, 'MSEG 3 Trigger', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_sync, 'MSEG 3 Sync', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_time, 'MSEG 3 Time', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_beats, 'MSEG 3 Note', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_smooth, 'MSEG 3 Smooth', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_bipolar, 'MSEG 3 Bipolar', 'LFO', 'var(--color-mod)'),
  entry(P.mseg3_phase, 'MSEG 3 Phase', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_trigger, 'MSEG 4 Trigger', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_sync, 'MSEG 4 Sync', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_time, 'MSEG 4 Time', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_beats, 'MSEG 4 Note', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_smooth, 'MSEG 4 Smooth', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_bipolar, 'MSEG 4 Bipolar', 'LFO', 'var(--color-mod)'),
  entry(P.mseg4_phase, 'MSEG 4 Phase', 'LFO', 'var(--color-mod)'),
  // The step sequencer of the layer (#540).
  entry(P.seq_on, 'Sequencer', 'Arp', 'var(--color-mod)'),
  entry(P.seq_play, 'Sequencer Play', 'Arp', 'var(--color-mod)'),
  entry(P.seq_rate, 'Sequencer Rate', 'Arp', 'var(--color-mod)'),
  entry(P.seq_swing, 'Sequencer Swing', 'Arp', 'var(--color-mod)'),
  entry(P.seq_pattern, 'Sequencer Pattern', 'Arp', 'var(--color-mod)'),
  entry(P.seq_fill, 'Sequencer Fill', 'Arp', 'var(--color-mod)'),
  entry(P.seq_slide_time, 'Sequencer Slide', 'Arp', 'var(--color-mod)'),
  entry(P.seq_gate, 'Sequencer Gate', 'Arp', 'var(--color-mod)'),
  // The layer playing the audio input (#535).
  entry(P.input_play, 'Input Play', 'Arp', 'var(--color-mod)'),
  entry(P.input_gate, 'Input Gate', 'Arp', 'var(--color-mod)'),
  entry(P.lfo_polarity, 'LFO Polarity', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_phase_offset, 'LFO Phase', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_morph, 'LFO Morph', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_step_count, 'LFO Steps', 'LFO', 'var(--color-mod)'),

  // ── FX (global, base 61) ──
  entry(P.fx_reverb_mix, 'Reverb Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_reverb_size, 'Reverb Size', 'FX', 'var(--color-fx)'),
  entry(P.fx_reverb_decay, 'Reverb Decay', 'FX', 'var(--color-fx)'),
  entry(P.fx_reverb_damp, 'Reverb Damp', 'FX', 'var(--color-fx)'),
  entry(P.fx_reverb_type, 'Reverb Type', 'FX', 'var(--color-fx)'),
  // ── Delay (SOTA 2026 — 22 params) ──
  entry(P.fx_delay_mix, 'Delay Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_time_l, 'Delay Time L', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_feedback, 'Delay Feedback', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_time_r, 'Delay Time R', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_link, 'Delay Link', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_mode, 'Delay Mode', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_sync, 'Delay Sync', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_filter_lp, 'Delay Filter LP', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_filter_hp, 'Delay Filter HP', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_character, 'Delay Character', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_saturation, 'Delay Saturation', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_diffusion, 'Delay Diffusion', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_width, 'Delay Width', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_ducking, 'Delay Ducking', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_freeze, 'Delay Freeze', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_pitch, 'Delay Pitch', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_mod_rate, 'Delay Mod Rate', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_mod_depth, 'Delay Mod Depth', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_note_div, 'Delay Note Div', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_cross_fb, 'Delay Cross FB', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_pitch_int2, 'Delay Pitch 2', 'FX', 'var(--color-fx)'),
  entry(P.fx_delay_resonator, 'Delay Resonator', 'FX', 'var(--color-fx)'),
  entry(P.fx_chorus_mix, 'Chorus Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_chorus_rate, 'Chorus Rate', 'FX', 'var(--color-fx)'),
  entry(P.fx_chorus_depth, 'Chorus Depth', 'FX', 'var(--color-fx)'),
  entry(P.fx_distortion_drive, 'Distortion Drive', 'FX', 'var(--color-fx)'),
  entry(P.fx_distortion_mix, 'Distortion Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_distortion_tone, 'Distortion Tone', 'FX', 'var(--color-fx)'),
  entry(P.fx_stereo_width, 'Stereo Width', 'FX', 'var(--color-fx)'),
  entry(P.fx_phaser_rate, 'Phaser Rate', 'FX', 'var(--color-fx)'),
  entry(P.fx_phaser_depth, 'Phaser Depth', 'FX', 'var(--color-fx)'),
  entry(P.fx_phaser_stages, 'Phaser Stages', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_mode, 'Vocoder Mode', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_bands, 'Vocoder Bands', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_response, 'Vocoder Response', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_formant, 'Vocoder Formant', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_sibilance, 'Vocoder Sibilance', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_flatten, 'Vocoder Flatten', 'FX', 'var(--color-fx)'),
  entry(P.fx_vocoder_mix, 'Vocoder Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_formant_vowel, 'Formant Vowel', 'FX', 'var(--color-fx)'),
  entry(P.fx_formant_mix, 'Formant Mix', 'FX', 'var(--color-fx)'),

  // ── Arpeggiator (global, IDs 112-119, read by the engine) ──
  entry(P.arp_mode, 'Arp Mode', 'Arp', 'var(--color-mod)'),
  entry(P.arp_octaves, 'Arp Octave', 'Arp', 'var(--color-mod)'),
  entry(P.arp_rate, 'Arp Rate', 'Arp', 'var(--color-mod)'),
  entry(P.arp_swing, 'Arp Swing', 'Arp', 'var(--color-mod)'),
  entry(P.arp_ratchet, 'Arp Ratchet', 'Arp', 'var(--color-mod)'),
  entry(P.arp_probability, 'Arp Probability', 'Arp', 'var(--color-mod)'),
  entry(P.arp_gate, 'Arp Gate', 'Arp', 'var(--color-mod)'),
  entry(P.arp_on, 'Arp On', 'Arp', 'var(--color-mod)'),

  // ── Macros (global) ──
  entry(P.macro_1, 'Macro 1', 'Macros', 'var(--color-master)'),
  entry(P.macro_2, 'Macro 2', 'Macros', 'var(--color-master)'),
  entry(P.macro_3, 'Macro 3', 'Macros', 'var(--color-master)'),
  entry(P.macro_4, 'Macro 4', 'Macros', 'var(--color-master)'),
  entry(P.macro_5, 'Macro 5', 'Macros', 'var(--color-master)'),
  entry(P.macro_6, 'Macro 6', 'Macros', 'var(--color-master)'),
  entry(P.macro_7, 'Macro 7', 'Macros', 'var(--color-master)'),
  entry(P.macro_8, 'Macro 8', 'Macros', 'var(--color-master)'),

  // ── Warp Slot 2 (WP-189) ──
  entry(P.osc1_warp2_mode, 'OSC 1 Warp 2 Mode', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_warp2_amount, 'OSC 1 Warp 2 Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_warp2_mode, 'OSC 2 Warp 2 Mode', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_warp2_amount, 'OSC 2 Warp 2 Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_warp2_mode, 'OSC 3 Warp 2 Mode', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_warp2_amount, 'OSC 3 Warp 2 Amount', 'OSC', 'var(--color-osc)'),
  // ── Granular + Spectral (WP-190) ──
  entry(P.gran_density, 'Grain Density', 'OSC', 'var(--color-osc)'),
  entry(P.gran_size, 'Grain Size', 'OSC', 'var(--color-osc)'),
  entry(P.gran_scatter, 'Grain Scatter', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_root, 'OSC 1 Sample Root', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_start, 'OSC 1 Sample Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_loop, 'OSC 1 Sample Loop', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_loop_start, 'OSC 1 Sample Loop Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_loop_end, 'OSC 1 Sample Loop End', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_smp_xfade, 'OSC 1 Sample Loop Crossfade', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_root, 'OSC 2 Sample Root', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_start, 'OSC 2 Sample Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_loop, 'OSC 2 Sample Loop', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_loop_start, 'OSC 2 Sample Loop Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_loop_end, 'OSC 2 Sample Loop End', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_smp_xfade, 'OSC 2 Sample Loop Crossfade', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_root, 'OSC 3 Sample Root', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_start, 'OSC 3 Sample Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_loop, 'OSC 3 Sample Loop', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_loop_start, 'OSC 3 Sample Loop Start', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_loop_end, 'OSC 3 Sample Loop End', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_smp_xfade, 'OSC 3 Sample Loop Crossfade', 'OSC', 'var(--color-osc)'),
  entry(P.gran_pitch_rand, 'Grain Pitch Rand', 'OSC', 'var(--color-osc)'),
  entry(P.spec_freeze, 'Spectral Freeze', 'OSC', 'var(--color-osc)'),
  entry(P.spec_blur, 'Spectral Blur', 'OSC', 'var(--color-osc)'),
  entry(P.spec_shift, 'Spectral Shift', 'OSC', 'var(--color-osc)'),
  // ── Physical string (WP-530) ──
  entry(P.phys_excite_color, 'Physical Pluck Color', 'OSC', 'var(--color-osc)'),

  // ── Morph Scenes (WP-193) ──
  entry(P.scene_morph_x, 'Morph X', 'Macros', 'var(--color-mod)'),
  entry(P.scene_morph_y, 'Morph Y', 'Macros', 'var(--color-mod)'),
  entry(P.scene_morph_enable, 'Morph Enable', 'Macros', 'var(--color-mod)'),

  // ── Wavetable: fade between key frames (0) or travel along the transport (1) (WP-051) ──
  entry(P.pitch_bend_range, 'Bend Range', 'Master', 'var(--color-master)'),
  // How the voices play (#541): velocity, mono and legato, glide, MPE.
  entry(P.vel_curve, 'Velocity Curve', 'Layer', 'var(--color-osc)'),
  entry(P.vel_amp, 'Velocity To Level', 'Layer', 'var(--color-osc)'),
  entry(P.voice_mode, 'Voice Mode', 'Layer', 'var(--color-mod)'),
  entry(P.mono_priority, 'Mono Priority', 'Layer', 'var(--color-mod)'),
  entry(P.voice_limit, 'Voice Limit', 'Layer', 'var(--color-mod)'),
  entry(P.glide_time, 'Glide Time', 'Layer', 'var(--color-mod)'),
  entry(P.glide_legato, 'Glide Legato Only', 'Layer', 'var(--color-mod)'),
  entry(P.glide_rate, 'Glide Rate', 'Layer', 'var(--color-mod)'),
  entry(P.glide_curve, 'Glide Curve', 'Layer', 'var(--color-mod)'),
  entry(P.mpe_on, 'MPE', 'Master', 'var(--color-master)'),
  entry(P.mpe_bend_range, 'MPE Bend Range', 'Master', 'var(--color-master)'),
  entry(P.wt_morph, 'WT Morph', 'OSC', 'var(--color-osc)'),
  // ── Layer and master (#539 A20: were missing) ──
  entry(P.layer_on, 'Layer On', 'Layer', 'var(--color-master)'),
  entry(P.tempo, 'Tempo', 'Master', 'var(--color-master)'),
  // The tuning (#535, TuningPanel): the key of degree 0, the reference key and its frequency.
  entry(P.tuning_root, 'Tuning Root', 'Master', 'var(--color-master)'),
  entry(P.tuning_ref_note, 'Tuning Reference Key', 'Master', 'var(--color-master)'),
  entry(P.tuning_ref_hz, 'Tuning Reference Hz', 'Master', 'var(--color-master)'),
  entry(P.quality_tier, 'Quality', 'Master', 'var(--color-master)'),
  entry(P.output_stage, 'Output Stage', 'Master', 'var(--color-master)'),
  entry(P.eq_band_0_gain, 'EQ Band 1', 'Master', 'var(--color-master)'),
  entry(P.eq_band_1_gain, 'EQ Band 2', 'Master', 'var(--color-master)'),
  entry(P.eq_band_2_gain, 'EQ Band 3', 'Master', 'var(--color-master)'),
  entry(P.eq_band_3_gain, 'EQ Band 4', 'Master', 'var(--color-master)'),
  entry(P.eq_band_4_gain, 'EQ Band 5', 'Master', 'var(--color-master)'),
  entry(P.eq_band_5_gain, 'EQ Band 6', 'Master', 'var(--color-master)'),
  entry(P.eq_band_6_gain, 'EQ Band 7', 'Master', 'var(--color-master)'),
  entry(P.eq_band_7_gain, 'EQ Band 8', 'Master', 'var(--color-master)'),
  // ── Parametric master EQ (#483) ──
  entry(P.eq_band_0_freq, 'EQ Band 1 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_1_freq, 'EQ Band 2 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_2_freq, 'EQ Band 3 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_3_freq, 'EQ Band 4 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_4_freq, 'EQ Band 5 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_5_freq, 'EQ Band 6 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_6_freq, 'EQ Band 7 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_7_freq, 'EQ Band 8 Freq', 'Master', 'var(--color-master)'),
  entry(P.eq_band_0_q, 'EQ Band 1 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_1_q, 'EQ Band 2 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_2_q, 'EQ Band 3 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_3_q, 'EQ Band 4 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_4_q, 'EQ Band 5 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_5_q, 'EQ Band 6 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_6_q, 'EQ Band 7 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_band_7_q, 'EQ Band 8 Q', 'Master', 'var(--color-master)'),
  entry(P.eq_low_shelf, 'EQ Low Shelf', 'Master', 'var(--color-master)'),
  entry(P.eq_high_shelf, 'EQ High Shelf', 'Master', 'var(--color-master)'),
  entry(P.eq_design, 'EQ Design', 'Master', 'var(--color-master)'),
  // ── Oscillators: warps, cross modulation, drift, unison (#539 A20: were missing) ──
  entry(P.osc1_warp1_mode, 'OSC 1 Warp 1', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_warp1_mode, 'OSC 2 Warp 1', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_warp1_mode, 'OSC 3 Warp 1', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_warp1_amount, 'OSC 1 Warp 1 Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_warp1_amount, 'OSC 2 Warp 1 Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_warp1_amount, 'OSC 3 Warp 1 Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_xmod_mode, 'OSC 2 X-Mod', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_xmod_mode, 'OSC 3 X-Mod', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_xmod_amount, 'OSC 2 X-Mod Amount', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_xmod_amount, 'OSC 3 X-Mod Amount', 'OSC', 'var(--color-osc)'),
  entry(P.drift_amount, 'Drift', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_count, 'OSC 1 Unison Voices', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_detune, 'OSC 1 Unison Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_spread, 'OSC 1 Unison Spread', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_curve, 'OSC 1 Unison Curve', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_phase, 'OSC 1 Unison Phase', 'OSC', 'var(--color-osc)'),
  entry(P.osc1_uni_blend, 'OSC 1 Unison Blend', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_count, 'OSC 2 Unison Voices', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_detune, 'OSC 2 Unison Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_spread, 'OSC 2 Unison Spread', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_curve, 'OSC 2 Unison Curve', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_phase, 'OSC 2 Unison Phase', 'OSC', 'var(--color-osc)'),
  entry(P.osc2_uni_blend, 'OSC 2 Unison Blend', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_count, 'OSC 3 Unison Voices', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_detune, 'OSC 3 Unison Detune', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_spread, 'OSC 3 Unison Spread', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_curve, 'OSC 3 Unison Curve', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_phase, 'OSC 3 Unison Phase', 'OSC', 'var(--color-osc)'),
  entry(P.osc3_uni_blend, 'OSC 3 Unison Blend', 'OSC', 'var(--color-osc)'),

  // ── Wavetable, FM, noise, sub (#539 A20: were missing) ──
  entry(P.wt_frame_pos, 'WT Position', 'OSC', 'var(--color-osc)'),
  entry(P.wt_table_spread, 'WT Spread', 'OSC', 'var(--color-osc)'),
  entry(P.wt_table, 'WT User Table', 'OSC', 'var(--color-osc)'),
  entry(P.wt_user_keys, 'WT User Keys', 'OSC', 'var(--color-osc)'),
  entry(P.fm_ratio_1, 'FM Ratio 1', 'OSC', 'var(--color-osc)'),
  entry(P.fm_ratio_2, 'FM Ratio 2', 'OSC', 'var(--color-osc)'),
  entry(P.fm_ratio_3, 'FM Ratio 3', 'OSC', 'var(--color-osc)'),
  entry(P.fm_level_1, 'FM Level 1', 'OSC', 'var(--color-osc)'),
  entry(P.fm_level_2, 'FM Level 2', 'OSC', 'var(--color-osc)'),
  entry(P.fm_level_3, 'FM Level 3', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_00, 'FM 1→1', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_01, 'FM 1→2', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_02, 'FM 1→3', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_10, 'FM 2→1', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_11, 'FM 2→2', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_12, 'FM 2→3', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_20, 'FM 3→1', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_21, 'FM 3→2', 'OSC', 'var(--color-osc)'),
  entry(P.fm_matrix_22, 'FM 3→3', 'OSC', 'var(--color-osc)'),
  entry(P.fm_feedback, 'FM Feedback', 'OSC', 'var(--color-osc)'),
  entry(P.noise_color, 'Noise Color', 'OSC', 'var(--color-osc)'),
  entry(P.noise_stereo, 'Noise Stereo', 'OSC', 'var(--color-osc)'),
  entry(P.noise_keytrack, 'Noise Keytrack', 'OSC', 'var(--color-osc)'),
  entry(P.sub_octave, 'Sub Octave', 'OSC', 'var(--color-osc)'),
  entry(P.live_source_capture_enable, 'Live Input', 'OSC', 'var(--color-osc)'),
  // ── Filter (#539 A20: were missing) ──
  entry(P.filter_bypass, 'Filter Bypass', 'Filter', 'var(--color-filter)'),
  // ── LFO 2, chaos (#539 A20: were missing) ──
  entry(P.lfo2_waveform, 'LFO 2 Waveform', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_rate, 'LFO 2 Rate', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_depth, 'LFO 2 Depth', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_sync, 'LFO 2 Sync', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_ratio, 'LFO 2 Ratio', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_retrigger, 'LFO 2 Retrigger', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_polarity, 'LFO 2 Polarity', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_fade_in, 'LFO 2 Fade In', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_phase_offset, 'LFO 2 Phase', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_morph, 'LFO 2 Morph', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_audio, 'LFO Audio Rate', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_audio, 'LFO 2 Audio Rate', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_keytrack, 'LFO Keytrack', 'LFO', 'var(--color-mod)'),
  entry(P.lfo2_keytrack, 'LFO 2 Keytrack', 'LFO', 'var(--color-mod)'),
  entry(P.lfo_bus, 'LFO 1 → LFO 2 Rate', 'LFO', 'var(--color-mod)'),
  entry(P.chaos_type, 'Chaos Type', 'LFO', 'var(--color-mod)'),
  entry(P.chaos_rate, 'Chaos Rate', 'LFO', 'var(--color-mod)'),
  // ── Effects (#539 A20: were missing) ──
  entry(P.fx_distortion_mode, 'Distortion Mode', 'FX', 'var(--color-fx)'),
  entry(P.fx_phaser_mix, 'Phaser Mix', 'FX', 'var(--color-fx)'),
  entry(P.fx_phaser_feedback, 'Phaser Feedback', 'FX', 'var(--color-fx)'),
  entry(P.fx_formant_voice, 'Formant Voice', 'FX', 'var(--color-fx)'),
  entry(P.fx_formant_sharp, 'Formant Sharpness', 'FX', 'var(--color-fx)'),
  entry(P.fx_order, 'FX Order', 'FX', 'var(--color-fx)'),
  // ── Chords (played, as the arpeggiator) (#539 A20: were missing) ──
  entry(P.chord_on, 'Chord On', 'Arp', 'var(--color-mod)'),
  entry(P.chord_interval_1, 'Chord Interval 1', 'Arp', 'var(--color-mod)'),
  entry(P.chord_interval_2, 'Chord Interval 2', 'Arp', 'var(--color-mod)'),
  entry(P.chord_interval_3, 'Chord Interval 3', 'Arp', 'var(--color-mod)'),
  entry(P.chord_interval_4, 'Chord Interval 4', 'Arp', 'var(--color-mod)'),
  entry(P.chord_interval_5, 'Chord Interval 5', 'Arp', 'var(--color-mod)'),
  // ── Mod recorder (a gesture, as the macros) (#539 A20: were missing) ──
  entry(P.rec_play, 'Recorder Play', 'Macros', 'var(--color-mod)'),
  entry(P.rec_loop, 'Recorder Loop', 'Macros', 'var(--color-mod)'),
  entry(P.rec_length, 'Recorder Length', 'Macros', 'var(--color-mod)'),
  entry(P.rec_beats, 'Recorder Beats', 'Macros', 'var(--color-mod)'),
  entry(P.rec_trigger, 'Recorder Trigger', 'Macros', 'var(--color-mod)'),
];

/** Index by base paramId for O(1) lookup */
export const PARAM_BY_ID: Map<number, ParamMeta> = new Map(
  PARAM_REGISTRY.map((p) => [p.id, p]),
);

/** Get all params for a group */
export function getParamsByGroup(group: ParamGroup): ParamMeta[] {
  return PARAM_REGISTRY.filter((p) => p.group === group);
}

/** Get all unique groups */
export const PARAM_GROUPS: ParamGroup[] = [
  ...new Set(PARAM_REGISTRY.map((p) => p.group)),
];
