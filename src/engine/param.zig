const std = @import("std");
const builtin = @import("builtin");

// ── MVCC Param-System (WP-007) ──────────────────────────────────────
// Lock-free Parameter-Updates via Triple-Buffer Atomic Swap.
// UI-Thread schreibt (Mutex-geschuetzt), Audio-Thread liest (Atomic Load).
// Triple-Buffer: 3 Snapshots — Writer kann NIE den Buffer ueberschreiben
// den der Reader gerade liest. Korrekt unter beliebiger Contention.

// ── ParamID ──────────────────────────────────────────────────────────

pub const ParamID = enum(u16) {
    // Master
    master_volume = 5,
    master_pan = 6,
    // Phase modes (per-OSC): 0=fixed, 1=random, 2=free-running
    osc1_phase_mode = 7,
    osc2_phase_mode = 8,
    osc3_phase_mode = 9,
    // OSC 1 (aligned with UI paramBase(0) = 10)
    osc1_engine = 10,
    osc1_detune = 11,
    osc1_octave = 12,
    osc1_level = 13,
    osc1_pan = 14,
    // OSC 2 (aligned with UI paramBase(1) = 15)
    osc2_engine = 15,
    osc2_detune = 16,
    osc2_octave = 17,
    osc2_level = 18,
    osc2_pan = 19,
    // OSC 3 (aligned with UI paramBase(2) = 20)
    osc3_engine = 20,
    osc3_detune = 21,
    osc3_octave = 22,
    osc3_level = 23,
    osc3_pan = 24,
    // Sub Oscillator
    sub_shape = 26,
    sub_level = 27,
    /// 1 takes the filters of every voice out of the signal. Zero, which is
    /// what every preset and host state written before this parameter holds,
    /// leaves them in.
    filter_bypass = 28,
    // Filter (aligned with UI base 30)
    filter_type = 30,
    filter_cutoff = 31,
    filter_resonance = 32,
    filter_drive = 33,
    // Hard Sync + Ring Mod (OSC2/3 only, OSC1 is always master)
    osc2_sync = 34,
    osc3_sync = 35,
    osc2_ring = 36,
    osc3_ring = 37,
    // Filter extended params (SOTA 2026)
    filter_sub_mode = 38, // SVF sub-mode: LP/HP/BP/Notch/Peak/Shelf/Allpass (only when algo=SVF)
    filter_morph = 39, // LP↔BP↔HP continuous blend (0=LP, 0.5=BP, 1.0=HP, only SVF)
    // Envelope (aligned with UI base 40)
    env_attack = 40,
    env_decay = 41,
    env_sustain = 42,
    env_release = 43,
    // Filter 2 (serial, 0=off)
    filter2_type = 44,
    filter2_cutoff = 45,
    filter2_resonance = 46,
    filter2_drive = 47,
    // Filter extended params 2
    filter_keytrack = 48, // MIDI note → cutoff tracking (0=off, 1=full, C4=pivot)
    filter_routing = 49, // Dual filter routing: 0=serial, 1=parallel, 2=split
    // LFO (aligned with UI base 50)
    lfo_waveform = 50,
    lfo_rate = 51,
    lfo_depth = 52,
    lfo_sync = 53,
    lfo_ratio = 54,
    lfo_retrigger = 55,
    lfo_fade_in = 56,
    lfo_polarity = 57,
    lfo_phase_offset = 58,
    lfo_morph = 59,
    /// How many steps the step sequencer of the layer's LFOs runs through
    /// (1 to 16; both LFOs share the steps and their count) (#527).
    lfo_step_count = 60,
    // Quality
    quality_mode = 100, // the number the plugin's host knows quality_tier by (numbered, host_number_of)
    // Extended params use RAW INDICES (no enum) to avoid comptime switch explosion:
    // Arp UI:    snap.values[112..118] = mode/octave/rate/swing/ratchet/prob/gate
    // Chaos:     snap.values[120] = type (0-3), snap.values[121] = rate
    // LFO 2:     snap.values[130] = waveform, [131] = rate, [132] = depth
    // ModMatrix: snap.values[220 + slot*3] = source, [+1] = target, [+2] = amount
    // LFO Step:  snap.values[300 + step_idx] = step value (0-1)
    // LFO Draw:  snap.values[400 + point_idx] = drawable custom-table value
    // FX: Reverb
    fx_reverb_mix = 61,
    fx_reverb_size = 62,
    fx_reverb_decay = 63,
    fx_reverb_damp = 64,
    // FX: Distortion
    fx_distortion_drive = 71,
    fx_distortion_mix = 72,
    fx_distortion_tone = 73,
    fx_distortion_mode = 82,
    // FX: Reverb Type
    fx_reverb_type = 83,
    // FX: Delay (SOTA 2026 — Stereo, 6 Killer-Features)
    fx_delay_mix = 65,
    fx_delay_time_l = 66,
    fx_delay_feedback = 67,
    // FX: Chorus (stereo, four voices)
    fx_chorus_mix = 68,
    fx_chorus_rate = 69, // Hz, 0.01 to 20
    fx_chorus_depth = 70, // 0 to 1: modulation of the delays, up to 6 ms
    /// Stereo width as an offset: 0 leaves the signal as it is (and is what
    /// every preset and host state written before this parameter holds), -1
    /// is mono, +1 doubles the side signal.
    fx_stereo_width = 74,
    // FX: Phaser (stereo, 2 to 12 allpass stages). At a mix of zero it is
    // out of the signal; zero feedback is the plain phaser.
    fx_phaser_rate = 75, // Hz, 0.01 to 10
    fx_phaser_depth = 76, // 0 to 1: how far the sweep goes, up to 2.5 octaves either way of 800 Hz
    fx_phaser_stages = 77, // 2 to 12; between whole numbers the next stage is part of the way in
    fx_phaser_mix = 153, // 0 to 1
    fx_phaser_feedback = 154, // -1 to 1: above zero the peaks sharpen, below zero the notches narrow
    // FX: Formant (a vowel over the sound, five formants). At a mix of zero
    // it is out of the signal.
    // FX: Vocoder (WP-451). At a mix of zero it is out of the signal; the
    // modulator is the engine's audio input.
    fx_vocoder_bands = 78, // 8 to 40 (Classic)
    fx_vocoder_mix = 79, // 0 to 1
    fx_vocoder_mode = 297, // 0 Classic (filter bank), 1 Clear (linear prediction)
    fx_vocoder_formant = 298, // -12 to +12 semitones
    fx_vocoder_response = 299, // 1 to 200 ms (Classic)
    fx_vocoder_sibilance = 370, // 0 to 1 (300.. is the LFO's steps, raw; 352.. the sample engine)
    fx_vocoder_flatten = 371, // 0 to 1
    fx_formant_vowel = 80, // 0 to 1: A, E at 0.25, I at 0.5, O at 0.75, U
    fx_formant_mix = 81, // 0 to 1: how far the formants stand out; in full 24 dB
    fx_formant_voice = 213, // -1 to 1: bass, tenor at 0, countertenor, alto, soprano
    fx_formant_sharp = 214, // -1 to 1: the formants twice as wide as sung, as sung at 0, half as wide
    fx_delay_time_r = 84,
    fx_delay_link = 85,
    fx_delay_mode = 86, // 0=stereo, 1=ping_pong, 2=dual, 3=mono
    fx_delay_sync = 87,
    // EQ Band Gains (±12dB, 8 bands)
    eq_band_0_gain = 88,
    eq_band_1_gain = 89,
    eq_band_2_gain = 90,
    eq_band_3_gain = 91,
    eq_band_4_gain = 92,
    eq_band_5_gain = 93,
    eq_band_6_gain = 94,
    eq_band_7_gain = 95,
    // FX: Delay extended
    fx_delay_filter_lp = 96,
    fx_delay_filter_hp = 97,
    fx_delay_character = 98, // 0=clean, 1=tape, 2=bbd, 3=lofi
    fx_delay_saturation = 99,
    fx_delay_diffusion = 101,
    fx_delay_width = 102,
    fx_delay_ducking = 103,
    fx_delay_freeze = 104,
    fx_delay_pitch = 105, // semitones, -12 to +12
    fx_delay_mod_rate = 106,
    fx_delay_mod_depth = 107,
    fx_delay_note_div = 108, // 0-6: whole,half,quarter,eighth,sixteenth,dotted_eighth,triplet_quarter
    fx_delay_cross_fb = 109,
    fx_delay_pitch_int2 = 110, // second shimmer interval, -12 to +12
    fx_delay_resonator = 111,
    // Arpeggiator (WP-073). Mode and octaves arrive in thirds from the UI.
    arp_mode = 112, // 0, 1/3, 2/3, 1: up, down, up and down, random
    arp_octaves = 113, // 1/3, 2/3, 1: over one, two, three octaves
    arp_rate = 114, // 0 to 1 over the seven step lengths, whole note to thirty-second; the eighth in the middle
    arp_swing = 115, // 0 to 1: the even steps longer, the odd ones shorter, by up to half a step
    arp_ratchet = 116, // 0 to 1: one to four notes in a step
    arp_probability = 117, // 0 to 1: how many of the steps play
    arp_gate = 118, // 0 to 1: the share of its step a note sounds
    arp_on = 119,
    // Macros (WP-123): eight knobs, 0 to 1, each a source of the modulation
    // matrix (sources 6 to 13). The UI used to send them on 130 to 137,
    // where 130 to 132 are waveform, rate and depth of the second LFO.
    macro_1 = 250,
    macro_2 = 251,
    macro_3 = 252,
    macro_4 = 253,
    macro_5 = 254,
    macro_6 = 255,
    macro_7 = 256,
    macro_8 = 257,
    // Warp Slot 1 (WP-177)
    osc1_warp1_mode = 140,
    osc1_warp1_amount = 141,
    osc2_warp1_mode = 142,
    osc2_warp1_amount = 143,
    osc3_warp1_mode = 144,
    osc3_warp1_amount = 145,
    // Cross-Modulation Bus (WP-179)
    osc2_xmod_mode = 146, // 0=off, 1=PM, 2=RM, 3=AM
    osc2_xmod_amount = 147, // 0.0-1.0
    osc2_xmod_source = 148, // 0=OSC1 (reserved for future routing)
    osc3_xmod_mode = 149, // 0=off, 1=PM, 2=RM, 3=AM
    osc3_xmod_amount = 150, // 0.0-1.0
    osc3_xmod_source = 151, // 0=OSC1 (reserved for future routing)
    // Analog drift (WP-129)
    drift_amount = 152, // 0.0-1.0 drift intensity
    // Unison (WP-182) — 6 params per OSC × 3 OSCs = 18
    osc1_uni_count = 155, // 1-16 voices
    osc1_uni_detune = 156, // 0.0-1.0 → 0-4 semitones
    osc1_uni_spread = 157, // 0.0-1.0 stereo spread
    osc1_uni_curve = 158, // 0=linear, 1=exponential, 2=parabolic, 3=random, 4=harmonic
    osc1_uni_phase = 159, // 0.0-1.0 phase spread
    osc1_uni_blend = 160, // 0.0-1.0 center/detuned balance
    osc2_uni_count = 161,
    osc2_uni_detune = 162,
    osc2_uni_spread = 163,
    osc2_uni_curve = 164,
    osc2_uni_phase = 165,
    osc2_uni_blend = 166,
    osc3_uni_count = 167,
    osc3_uni_detune = 168,
    osc3_uni_spread = 169,
    osc3_uni_curve = 170,
    osc3_uni_phase = 171,
    osc3_uni_blend = 172,
    // Wavetable Engine (WP-183)
    wt_frame_pos = 173, // 0.0-1.0 wavetable frame position (morphing between frames)
    wt_table_spread = 174, // 0.0-1.0 frame spread across unison voices
    // FM Engine (WP-184)
    fm_ratio_1 = 175, // Operator 1 frequency ratio (0.5-16.0)
    fm_ratio_2 = 176, // Operator 2 frequency ratio
    fm_ratio_3 = 177, // Operator 3 frequency ratio
    fm_level_1 = 178, // Operator 1 output level (0.0-1.0)
    fm_level_2 = 179, // Operator 2 output level
    fm_level_3 = 180, // Operator 3 output level
    fm_matrix_00 = 181, // Matrix[0][0]: Op1→Op1 (self-feedback)
    fm_matrix_01 = 182, // Matrix[0][1]: Op1→Op2
    fm_matrix_02 = 183, // Matrix[0][2]: Op1→Op3 (carrier)
    fm_matrix_10 = 184, // Matrix[1][0]: Op2→Op1
    fm_matrix_11 = 185, // Matrix[1][1]: Op2→Op2 (self-feedback)
    fm_matrix_12 = 186, // Matrix[1][2]: Op2→Op3 (carrier)
    fm_matrix_20 = 187, // Matrix[2][0]: Op3→Op1
    fm_matrix_21 = 188, // Matrix[2][1]: Op3→Op2
    fm_matrix_22 = 189, // Matrix[2][2]: Op3→Op3 (self-feedback)
    fm_feedback = 190, // Global feedback multiplier (0.0-1.0)
    // Colored Noise + Sub-Osc (WP-186)
    noise_color = 191, // 0=white, 1=pink, 2=brown
    noise_stereo = 192, // 0=mono, 1=stereo (decorrelated L/R)
    noise_keytrack = 193, // 0..1: the noise's low-pass follows the key (noise_track.zig)
    sub_octave = 194, // 0=-1oct, 1=-2oct, 2=-3oct
    // Quality Tiers (WP-187)
    quality_tier = 195, // 0=eco, 1=high, 2=ultra
    // Warp Slot 2 (WP-189)
    osc1_warp2_mode = 196,
    osc1_warp2_amount = 197,
    osc2_warp2_mode = 198,
    osc2_warp2_amount = 199,
    osc3_warp2_mode = 200,
    osc3_warp2_amount = 201,
    // Granular + Spectral Activation (WP-190)
    gran_density = 202,
    gran_size = 203,
    gran_scatter = 204,
    gran_pitch_rand = 205,
    spec_freeze = 206,
    spec_blur = 207,
    spec_shift = 208,
    live_source_capture_enable = 209,
    // Morph Scenes (WP-193)
    scene_morph_x = 210,
    scene_morph_y = 211,
    scene_morph_enable = 212,
    // The way between the key frames of a wavetable (WP-051):
    // 0 = fade from key frame to key frame, 1 = follow the transport between
    // them (what a new sound does).
    wt_morph = 215,
    // How far the pitch wheel bends at its ends, in semitones (0 to 24).
    pitch_bend_range = 216,
    // Which wavetable the wavetable oscillators read: 0 = the factory table,
    // 1 = the table of the user's own key frames (WT_USER_BASE).
    wt_table = 217,
    // How many of the user's key frames are in use (1 to WT_USER_KEYS).
    wt_user_keys = 218,
    // Chaos modulator (source 2 of the matrix): 0 = Lorenz, 1 = Roessler,
    // 2 = Henon, 3 = random walk; and its rate.
    chaos_type = 120,
    chaos_rate = 121,
    // LFO bus: 0 = off, 1 = the first LFO moves the rate of the second by up to half.
    lfo_bus = 122,
    // Mod recorder: a recorded gesture of the XY pad (MOD_REC_BASE) is
    // played back into Macro 1 and Macro 2. Play, loop (off: once, and the
    // end is held), and the length of the gesture in seconds.
    rec_play = 123,
    rec_loop = 124,
    rec_length = 125,
    // The tempo in beats a minute (20 to 300), for everything that runs
    // with it: synced LFOs, the arpeggiator, the synced delay, the mod
    // recorder. A host that gives its tempo overrules it.
    tempo = 126,
    // Mod recorder with the tempo: the gesture lasts so many quarter notes
    // (0: `rec_length` seconds, whatever the tempo).
    rec_beats = 127,
    // Mod recorder: 1 = every key struck starts the gesture again.
    rec_trigger = 128,
    // The order of the effects of the stereo master, as one number: the
    // orders of the eight effects (engine.FxKind) counted as a dictionary
    // would list them, 0 to 40319 (engine.FX_ORDERS). 0 is vocoder,
    // distortion, formant, phaser, chorus, delay, reverb, stereo width. The
    // vocoder (WP-451) has the smallest number: 0 to 5039 are the orders of
    // the seven written before it, with the vocoder first.
    fx_order = 264,
    // The layer (WP-499; every layer has these, under its own number): on or
    // off (a layer switched off takes no new notes and lets what it plays
    // ring out), its level (0 to 2, 1 as it is), and the keys and the
    // velocities it plays (lowest to highest, both included).
    layer_on = 265,
    layer_level = 266,
    layer_key_low = 267,
    layer_key_high = 268,
    layer_vel_low = 269,
    layer_vel_high = 270,
    // The output stage in the plugin (#526): 1 = soft knee above 0.90 and
    // the limit at 0.985 on the main bus, 0 = what the engine makes goes
    // to the host as it is (a floating point mix bus has room above full
    // scale). Off unless switched on. The standalone always has the stage:
    // there it guards the converter. One for the engine, in layer A.
    output_stage = 271,
    // Where a layer goes (#537): 0 the main output, 1 to 8 the plugin's
    // auxiliary outputs, with its chain, level and place. A layer set to an
    // output the host does not use stays on the main one; the standalone
    // has the main output only.
    layer_output = 272,
    // Chord memory: with it on, one key plays itself and up to five more
    // notes, each so many semitones from it (-24 to 24; 0: not used).
    chord_on = 258,
    chord_interval_1 = 259,
    chord_interval_2 = 260,
    chord_interval_3 = 261,
    chord_interval_4 = 262,
    chord_interval_5 = 263,
    // Second LFO (source 1 of the matrix): waveform, rate in Hz, depth.
    lfo2_waveform = 130,
    lfo2_rate = 131,
    lfo2_depth = 132,
    // ... and what the first LFO has besides: tempo sync and its ratio,
    // retrigger, polarity, fade in (s), phase offset and morph.
    lfo2_sync = 133,
    lfo2_ratio = 134,
    lfo2_retrigger = 135,
    lfo2_polarity = 136,
    lfo2_fade_in = 137,
    lfo2_phase_offset = 138,
    lfo2_morph = 139,
    // The filter envelope of every voice (#541): how far it moves the cutoff
    // of filter 1 in octaves at its top (-8 to 8; 0 leaves it out), its
    // times and sustain, how much of that the velocity decides (0: none, 1:
    // all of it), and the bend of its segments: decay and release, and the
    // attack (-1 to 1; see dsp/mod_envelope.zig).
    fenv_amount = 273,
    fenv_attack = 274,
    fenv_decay = 275,
    fenv_sustain = 276,
    fenv_release = 277,
    fenv_velocity = 278,
    fenv_curve = 279,
    fenv_attack_curve = 295,
    // The modulation envelope of every voice: source 15 of the matrix.
    menv_attack = 280,
    menv_decay = 281,
    menv_sustain = 282,
    menv_release = 283,
    menv_curve = 284,
    menv_attack_curve = 296,
    // The velocity: its curve (-1 to 1, 0 as it comes: (v)^(4^-k)), and how
    // much of the level it decides (1: all, as it always did; 0: none).
    vel_curve = 285,
    vel_amp = 286,
    // The voices: 0 poly, 1 mono (each new note starts the envelopes again
    // from where they are), 2 legato (only from no key held); which key a
    // mono layer plays (0 the last, 1 the lowest, 2 the highest).
    voice_mode = 287,
    mono_priority = 288,
    // The glide (portamento): its time in seconds (0: none), whether only
    // while another key is held (1), whether the time is for an octave (1:
    // a constant rate) or for any step (0), and its curve (0 a straight
    // line in pitch, 1 as an analog glide, arriving at its time).
    glide_time = 289,
    glide_legato = 290,
    glide_rate = 291,
    glide_curve = 292,
    // MPE on the MIDI input (one for the engine): on, and the bend range of
    // the member channels in semitones (48 as the specification has it).
    mpe_on = 293,
    mpe_bend_range = 294,
    // The four MSEGs of a layer (#540), seven each from 316: how they are
    // started (0 by each voice's note, 1 one for the layer from the first
    // key held, 2 free: an LFO, at the song's position while the host
    // plays), whether their length is in seconds (0) or in notes of the
    // tempo (1), the time (s), the note (an index of mseg.BEATS), a
    // smoothing of the output (s), bipolar (1: -1 to 1, 0: 0 to 1) and
    // the phase they start at. The shapes have a way of their own (mod_shapes.zig).
    mseg1_trigger = 316,
    mseg1_sync = 317,
    mseg1_time = 318,
    mseg1_beats = 319,
    mseg1_smooth = 320,
    mseg1_bipolar = 321,
    mseg1_phase = 322,
    mseg2_trigger = 323,
    mseg2_sync = 324,
    mseg2_time = 325,
    mseg2_beats = 326,
    mseg2_smooth = 327,
    mseg2_bipolar = 328,
    mseg2_phase = 329,
    mseg3_trigger = 330,
    mseg3_sync = 331,
    mseg3_time = 332,
    mseg3_beats = 333,
    mseg3_smooth = 334,
    mseg3_bipolar = 335,
    mseg3_phase = 336,
    mseg4_trigger = 337,
    mseg4_sync = 338,
    mseg4_time = 339,
    mseg4_beats = 340,
    mseg4_smooth = 341,
    mseg4_bipolar = 342,
    mseg4_phase = 343,
    // The step sequencer of a layer (#540): on; with the keys (0, from the
    // key struck last) or always (1, while the host plays, from C3); the
    // length of a step (an index of sequencer.RATE_BEATS); swing (0 to 1:
    // the odd steps later by up to half a step); the pattern (0 to 7, taken
    // at the end of the one that plays); the fill; the time of a slide (s);
    // the lengths of the steps times this. The patterns have a way of their
    // own (seq_patterns.zig).
    seq_on = 344,
    seq_play = 345,
    seq_rate = 346,
    seq_swing = 347,
    seq_pattern = 348,
    seq_fill = 349,
    seq_slide_time = 350,
    seq_gate = 351,
    // The sample engine of each oscillator (#530, engine value 13,
    // dsp/engines/sampler.zig): the key the file sounds at as it is (MIDI
    // note); where a note starts in it (0 to 1 of the file); once (0), a
    // loop forward (1) or back and forth (2); the loop's points (0 to 1 of
    // the file); its crossfade (0 to 0.5 of the loop). The file itself is
    // loaded over the WebSocket (`sample_file`).
    osc1_smp_root = 352,
    osc1_smp_start = 353,
    osc1_smp_loop = 354,
    osc1_smp_loop_start = 355,
    osc1_smp_loop_end = 356,
    osc1_smp_xfade = 357,
    osc2_smp_root = 358,
    osc2_smp_start = 359,
    osc2_smp_loop = 360,
    osc2_smp_loop_start = 361,
    osc2_smp_loop_end = 362,
    osc2_smp_xfade = 363,
    osc3_smp_root = 364,
    osc3_smp_start = 365,
    osc3_smp_loop = 366,
    osc3_smp_loop_start = 367,
    osc3_smp_loop_end = 368,
    osc3_smp_xfade = 369,
    // The tuning (#535, microtuning.zig), the engine's as a whole: the key
    // that plays degree 0 of the scale, and a key with the frequency it
    // sounds at. A Scala .kbm sets the three when it is loaded; at their
    // defaults without a scale the engine plays standard tuning.
    tuning_root = 372,
    tuning_ref_note = 373,
    tuning_ref_hz = 374,
    // The color of the physical string's pluck (WP-530, physical.zig
    // `excite_color`): 0 a white burst (a plectrum, every build before),
    // 1 a burst of 1/k (a finger), steplessly between. A state or preset
    // without it was made with the white burst and loads it at 0
    // (ADDED_LATER).
    phys_excite_color = 379,
    // The audio input played by a layer (#535, engine/input_pitch.zig):
    // on, the layer plays one note that follows the pitch found in the
    // input; it sounds from the gate on (dBFS of the input's level).
    input_play = 380,
    input_gate = 381,
    // The most notes a layer sounds at a time; 0: as many as there are
    // voices (VoiceManager.make_room says which note gives way).
    voice_limit = 391,
    // How far the decay and release of a voice's three envelopes follow its
    // key (env_key_follow.zig): 0 not at all, 1 half the time an octave up.
    env_key_follow = 397,
    // The master EQ as a parametric EQ (#483, effects/eq.zig): each band's
    // frequency and Q, and the first and last band as shelves. At their
    // defaults it is the graphic EQ it was (60 Hz to 12 kHz, Q 1/0.71).
    // Numbered after the raw ranges of the mod recorder (464 to 661).
    eq_band_0_freq = 662,
    eq_band_1_freq = 663,
    eq_band_2_freq = 664,
    eq_band_3_freq = 665,
    eq_band_4_freq = 666,
    eq_band_5_freq = 667,
    eq_band_6_freq = 668,
    eq_band_7_freq = 669,
    eq_band_0_q = 670,
    eq_band_1_q = 671,
    eq_band_2_q = 672,
    eq_band_3_q = 673,
    eq_band_4_q = 674,
    eq_band_5_q = 675,
    eq_band_6_q = 676,
    eq_band_7_q = 677,
    eq_low_shelf = 678,
    eq_high_shelf = 679,
    // The master EQ's design (#483): 0 Classic, the graphic EQ of before
    // word for word (only the gains act; the default, and what a state or
    // preset without it loads); 1 Analog, the parametric bands at twice the
    // sample rate, a constant 47 samples late below 80 kHz, reported.
    eq_design = 680,
    _,
};

// ── ParamSnapshot ────────────────────────────────────────────────────

pub const PARAM_COUNT: usize = 1024;
/// Words of a bit for each parameter.
pub const PARAM_WORDS: usize = PARAM_COUNT / 64;

// ── Layers (WP-499) ──────────────────────────────────────────────────
// Four layers, each a whole synth with every parameter of its own. A number
// from outside is layer * LAYER_STRIDE + the number within the layer, so
// layer A's numbers are what they always were. What the engine has once
// (master volume, master EQ, tempo) lives in layer A and has no number in
// another layer.

pub const LAYER_COUNT: usize = 4;
pub const LAYER_STRIDE: usize = 1000;

// A parameter numbered LAYER_STRIDE or above would be taken for one of the
// next layer: every named parameter and every raw range stays below it.
comptime {
    var highest: usize = 0;
    for (@typeInfo(ParamID).@"enum".fields) |field| highest = @max(highest, field.value);
    for (RAW_STATE_RANGES) |range| highest = @max(highest, @as(usize, range[0]) + range[1] - 1);
    if (highest >= LAYER_STRIDE) @compileError("a parameter's number reaches into the next layer's: raise LAYER_STRIDE");
}

/// The parameters of the engine as a whole, not of a layer (the UI reads
/// this list through scripts/gen-ui-params.py).
pub const SHARED_IDS = [_]ParamID{
    .master_volume,   .tempo,
    .output_stage,    .eq_band_0_gain,
    .eq_band_1_gain,  .eq_band_2_gain,
    .eq_band_3_gain,  .eq_band_4_gain,
    .eq_band_5_gain,  .eq_band_6_gain,
    .eq_band_7_gain,  .mpe_on,
    .mpe_bend_range,  .tuning_root,
    .tuning_ref_note, .tuning_ref_hz,
    .eq_band_0_freq,  .eq_band_1_freq,
    .eq_band_2_freq,  .eq_band_3_freq,
    .eq_band_4_freq,  .eq_band_5_freq,
    .eq_band_6_freq,  .eq_band_7_freq,
    .eq_band_0_q,     .eq_band_1_q,
    .eq_band_2_q,     .eq_band_3_q,
    .eq_band_4_q,     .eq_band_5_q,
    .eq_band_6_q,     .eq_band_7_q,
    .eq_low_shelf,    .eq_high_shelf,
    .eq_design,
};

/// The attack curve of an envelope that is the charge of a capacitor
/// towards 1.5 (ln(3) / 5, dsp/mod_envelope.zig ATTACK_ANALOG).
pub const ATTACK_CURVE_ANALOG: f64 = 0.21972245773362196;

/// A parameter of the engine as a whole, not of a layer.
pub fn is_shared(id: usize) bool {
    inline for (SHARED_IDS) |shared| {
        if (id == @intFromEnum(shared)) return true;
    }
    return false;
}

/// What a parameter takes: its range, its default, whether it is whole and
/// its unit, in one place (#539 A20). The defaults of `init_defaults`, the
/// plugin's parameter table (clap_params.zig) and the UI's registry
/// (`scripts/gen-ui-params.py` writes them into ui/src/lib/params/engine.ts)
/// come from here; before, the UI kept a copy of its own, and 100 of the 232
/// parameters were missing from it, 8 ranges and 16 defaults were off
/// (filter types 6 and 7, the drawn LFO, the stereo width below 1 out of reach).
///
/// The range is what the engine reads: where the read site clamps, the
/// clamp; where it does not, what the controls offer. `whole` values are
/// read as integers (modes, switches, counts). `unread`: the engine keeps
/// the value but no sound depends on it yet (#540).
pub const Spec = struct {
    min: f64,
    max: f64,
    default: f64,
    whole: bool = false,
    /// A fraction the engine reads in steps of this (the arpeggiator keeps
    /// its modes, octaves, rates and ratchets as 0..1); 0: continuous.
    step: f64 = 0.0,
    unit: [:0]const u8 = "",
    unread: bool = false,
};

/// What each parameter takes, by its number: the named ones their spec's
/// range. The others are held within theirs where they are read, all but the
/// amount of a route in the modulation matrix: the furthest a control takes
/// it is 12 (the pitch, two octaves).
const RANGES: [PARAM_COUNT][2]f64 = blk: {
    @setEvalBranchQuota(400_000);
    const most: f64 = std.math.floatMax(f32);
    var ranges = [_][2]f64{.{ -most, most }} ** PARAM_COUNT;
    for (0..MOD_MATRIX_SLOT_COUNT) |slot| ranges[MOD_MATRIX_BASE + slot * MOD_MATRIX_SLOT_STRIDE + 2] = .{ -12.0, 12.0 };
    for (@typeInfo(ParamID).@"enum".fields) |field| {
        const s = spec(@enumFromInt(field.value));
        ranges[field.value] = .{ s.min, s.max };
    }
    break :blk ranges;
};

/// Whether the numbers of a parameter name one thing out of a list (an
/// engine, a filter type, an output) and do not count or measure one. The
/// number next to a name is another thing, not nearly the same. A switch
/// is none: it is on from one half up, whatever the number.
pub fn is_choice(id: ParamID) bool {
    const s = spec(id);
    return switch (id) {
        // Whole, and yet more or less of something.
        .osc1_octave, .osc2_octave, .osc3_octave, .sub_octave => false,
        .osc1_uni_count, .osc2_uni_count, .osc3_uni_count, .voice_limit => false,
        .chord_interval_1, .chord_interval_2, .chord_interval_3, .chord_interval_4, .chord_interval_5 => false,
        .layer_key_low, .layer_key_high, .layer_vel_low, .layer_vel_high => false,
        .osc1_smp_root, .osc2_smp_root, .osc3_smp_root, .tuning_root, .tuning_ref_note => false,
        .lfo_step_count, .fx_vocoder_bands, .wt_user_keys, .rec_beats, .pitch_bend_range, .mpe_bend_range => false,
        // Better and better: automation from when the host's Quality went to 3 asks for the best there is.
        .quality_tier => false,
        // Kept as 0 to 1.
        .arp_mode, .arp_rate => true,
        else => s.whole and s.max - s.min > 1.0,
    };
}

const CHOICES: [PARAM_COUNT]bool = blk: {
    @setEvalBranchQuota(400_000);
    var choices = [_]bool{false} ** PARAM_COUNT;
    for (@typeInfo(ParamID).@"enum".fields) |field| choices[field.value] = is_choice(@enumFromInt(field.value));
    break :blk choices;
};

/// A value from outside (the window, a host, OSC, a lock of the sequencer)
/// as parameter `id` takes it: held within its range, and null for what is
/// no number and for a choice there is not (is_choice); the parameter then
/// keeps what it has. Every way into the parameters goes
/// through here. A detune that was not a number stayed in the phase of the
/// oscillator after the parameter was back at its default, and an infinite
/// one was read behind the end of a table.
pub fn within_range(id: usize, value: f64) ?f64 {
    if (std.math.isNan(value)) return null;
    if (CHOICES[id] and (value < RANGES[id][0] or value > RANGES[id][1])) return null;
    return @max(RANGES[id][0], @min(RANGES[id][1], value));
}

/// The spec of a parameter. Every named parameter has one: the compiler
/// refuses a parameter without (no `else`).
pub fn spec(id: ParamID) Spec {
    return switch (id) {
        .master_volume => .{ .min = 0.0, .max = 4.0, .default = 1.0 },
        .master_pan => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .osc1_phase_mode => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc2_phase_mode => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc3_phase_mode => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc1_engine => .{ .min = 0.0, .max = 15.0, .default = 0.0, .whole = true },
        .osc1_detune => .{ .min = -100.0, .max = 100.0, .default = 0.0, .unit = "ct" },
        .osc1_octave => .{ .min = -3.0, .max = 3.0, .default = 0.0, .whole = true },
        .osc1_level => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc1_pan => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .osc2_engine => .{ .min = 0.0, .max = 15.0, .default = 0.0, .whole = true },
        .osc2_detune => .{ .min = -100.0, .max = 100.0, .default = 0.0, .unit = "ct" },
        .osc2_octave => .{ .min = -3.0, .max = 3.0, .default = 0.0, .whole = true },
        .osc2_level => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_pan => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .osc3_engine => .{ .min = 0.0, .max = 15.0, .default = 0.0, .whole = true },
        .osc3_detune => .{ .min = -100.0, .max = 100.0, .default = 0.0, .unit = "ct" },
        .osc3_octave => .{ .min = -3.0, .max = 3.0, .default = 0.0, .whole = true },
        .osc3_level => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_pan => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .sub_shape => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .sub_level => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .filter_bypass => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .filter_type => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .filter_cutoff => .{ .min = 20.0, .max = 20000.0, .default = 1000.0, .unit = "Hz" },
        .filter_resonance => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .filter_drive => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .osc3_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .osc2_ring => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .osc3_ring => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .filter_sub_mode => .{ .min = 0.0, .max = 6.0, .default = 0.0, .whole = true },
        .filter_morph => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .env_attack => .{ .min = 0.001, .max = 10.0, .default = 0.01, .unit = "s" },
        .env_decay => .{ .min = 0.001, .max = 10.0, .default = 0.1, .unit = "s" },
        .env_sustain => .{ .min = 0.0, .max = 1.0, .default = 0.7 },
        .env_release => .{ .min = 0.001, .max = 10.0, .default = 0.3, .unit = "s" },
        .filter2_type => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .filter2_cutoff => .{ .min = 20.0, .max = 20000.0, .default = 1000.0, .unit = "Hz" },
        .filter2_resonance => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .filter2_drive => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .filter_keytrack => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .filter_routing => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .lfo_waveform => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .lfo_rate => .{ .min = 0.01, .max = 20.0, .default = 1.0, .unit = "Hz" },
        .lfo_depth => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .lfo_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .lfo_ratio => .{ .min = 0.0, .max = 4.0, .default = 0.0, .whole = true },
        .lfo_retrigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .lfo_fade_in => .{ .min = 0.0, .max = 5.0, .default = 0.0, .unit = "s" },
        .lfo_polarity => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .lfo_phase_offset => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .lfo_morph => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .lfo_step_count => .{ .min = 1.0, .max = 16.0, .default = 8.0, .whole = true },
        .fx_reverb_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_reverb_size => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_reverb_decay => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_reverb_damp => .{ .min = 0.0, .max = 1.0, .default = 0.3 },
        .fx_delay_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_delay_time_l => .{ .min = 1.0, .max = 2700.0, .default = 375.0, .unit = "ms" },
        .fx_delay_feedback => .{ .min = 0.0, .max = 0.95, .default = 0.4 },
        .fx_chorus_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_chorus_rate => .{ .min = 0.01, .max = 20.0, .default = 0.6, .unit = "Hz" },
        .fx_chorus_depth => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_distortion_drive => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_distortion_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_distortion_tone => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_stereo_width => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .fx_phaser_rate => .{ .min = 0.01, .max = 10.0, .default = 0.4, .unit = "Hz" },
        .fx_phaser_depth => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_phaser_stages => .{ .min = 2.0, .max = 12.0, .default = 4.0 },
        .fx_formant_vowel => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_formant_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_vocoder_bands => .{ .min = 8.0, .max = 40.0, .default = 20.0, .whole = true },
        .fx_vocoder_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_vocoder_mode => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .fx_vocoder_formant => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "st" },
        .fx_vocoder_response => .{ .min = 1.0, .max = 200.0, .default = 10.0, .unit = "ms" },
        .fx_vocoder_sibilance => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .fx_vocoder_flatten => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .fx_distortion_mode => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .fx_reverb_type => .{ .min = 0.0, .max = 5.0, .default = 0.0, .whole = true },
        .fx_delay_time_r => .{ .min = 1.0, .max = 2700.0, .default = 375.0, .unit = "ms" },
        .fx_delay_link => .{ .min = 0.0, .max = 1.0, .default = 1.0, .whole = true },
        .fx_delay_mode => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true },
        .fx_delay_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .eq_band_0_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_1_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_2_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_3_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_4_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_5_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_6_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .eq_band_7_gain => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "dB" },
        .fx_delay_filter_lp => .{ .min = 200.0, .max = 20000.0, .default = 12000.0, .unit = "Hz" },
        .fx_delay_filter_hp => .{ .min = 20.0, .max = 5000.0, .default = 20.0, .unit = "Hz" },
        .fx_delay_character => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true },
        .fx_delay_saturation => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .quality_mode => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true, .unread = true },
        .fx_delay_diffusion => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_delay_width => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .fx_delay_ducking => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_delay_freeze => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .fx_delay_pitch => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "st" },
        .fx_delay_mod_rate => .{ .min = 0.01, .max = 10.0, .default = 0.5, .unit = "Hz" },
        .fx_delay_mod_depth => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_delay_note_div => .{ .min = 0.0, .max = 6.0, .default = 2.0, .whole = true },
        .fx_delay_cross_fb => .{ .min = 0.0, .max = 0.95, .default = 0.0 },
        .fx_delay_pitch_int2 => .{ .min = -12.0, .max = 12.0, .default = 0.0, .unit = "st" },
        .fx_delay_resonator => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .arp_mode => .{ .min = 0.0, .max = 1.0, .default = 0.0, .step = 1.0 / 3.0 },
        .arp_octaves => .{ .min = 0.0, .max = 1.0, .default = 1.0 / 3.0, .step = 1.0 / 3.0 },
        .arp_rate => .{ .min = 0.0, .max = 1.0, .default = 0.5, .step = 1.0 / 6.0 },
        .arp_swing => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .arp_ratchet => .{ .min = 0.0, .max = 1.0, .default = 0.0, .step = 1.0 / 3.0 },
        .arp_probability => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .arp_gate => .{ .min = 0.0, .max = 1.0, .default = 0.75 },
        .arp_on => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .chaos_type => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true },
        .chaos_rate => .{ .min = 0.1, .max = 20.0, .default = 1.0, .unit = "Hz" },
        .lfo_bus => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .rec_play => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .rec_loop => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .rec_length => .{ .min = 0.0, .max = 120.0, .default = 0.0, .unit = "s" },
        .tempo => .{ .min = 20.0, .max = 300.0, .default = 120.0, .unit = "BPM" },
        .tuning_root => .{ .min = 0.0, .max = 127.0, .default = 60.0, .whole = true },
        .tuning_ref_note => .{ .min = 0.0, .max = 127.0, .default = 69.0, .whole = true },
        .tuning_ref_hz => .{ .min = 1.0, .max = 20000.0, .default = 440.0, .unit = "Hz" },
        .eq_band_0_freq => .{ .min = 20.0, .max = 20000.0, .default = 60.0, .unit = "Hz" },
        .eq_band_1_freq => .{ .min = 20.0, .max = 20000.0, .default = 170.0, .unit = "Hz" },
        .eq_band_2_freq => .{ .min = 20.0, .max = 20000.0, .default = 310.0, .unit = "Hz" },
        .eq_band_3_freq => .{ .min = 20.0, .max = 20000.0, .default = 600.0, .unit = "Hz" },
        .eq_band_4_freq => .{ .min = 20.0, .max = 20000.0, .default = 1000.0, .unit = "Hz" },
        .eq_band_5_freq => .{ .min = 20.0, .max = 20000.0, .default = 3000.0, .unit = "Hz" },
        .eq_band_6_freq => .{ .min = 20.0, .max = 20000.0, .default = 6000.0, .unit = "Hz" },
        .eq_band_7_freq => .{ .min = 20.0, .max = 20000.0, .default = 12000.0, .unit = "Hz" },
        .eq_band_0_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_1_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_2_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_3_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_4_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_5_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_6_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_band_7_q => .{ .min = 0.3, .max = 10.0, .default = 1.0 / 0.71 },
        .eq_low_shelf => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .eq_high_shelf => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .eq_design => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .phys_excite_color => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .rec_beats => .{ .min = 0.0, .max = 600.0, .default = 0.0, .whole = true },
        .rec_trigger => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .lfo2_waveform => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .lfo2_rate => .{ .min = 0.01, .max = 20.0, .default = 1.0, .unit = "Hz" },
        .lfo2_depth => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .lfo2_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .lfo2_ratio => .{ .min = 0.0, .max = 4.0, .default = 0.0, .whole = true },
        .lfo2_retrigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .lfo2_polarity => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .lfo2_fade_in => .{ .min = 0.0, .max = 5.0, .default = 0.0, .unit = "s" },
        .lfo2_phase_offset => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .lfo2_morph => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc1_warp1_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc1_warp1_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_warp1_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc2_warp1_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_warp1_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc3_warp1_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_xmod_mode => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true },
        .osc2_xmod_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_xmod_source => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true, .unread = true },
        .osc3_xmod_mode => .{ .min = 0.0, .max = 3.0, .default = 0.0, .whole = true },
        .osc3_xmod_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_xmod_source => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true, .unread = true },
        .drift_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_phaser_mix => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fx_phaser_feedback => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .osc1_uni_count => .{ .min = 1.0, .max = 16.0, .default = 1.0, .whole = true },
        .osc1_uni_detune => .{ .min = 0.0, .max = 400.0, .default = 0.0, .unit = "ct" },
        .osc1_uni_spread => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc1_uni_curve => .{ .min = 0.0, .max = 4.0, .default = 1.0, .whole = true },
        .osc1_uni_phase => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .osc1_uni_blend => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc2_uni_count => .{ .min = 1.0, .max = 16.0, .default = 1.0, .whole = true },
        .osc2_uni_detune => .{ .min = 0.0, .max = 400.0, .default = 0.0, .unit = "ct" },
        .osc2_uni_spread => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc2_uni_curve => .{ .min = 0.0, .max = 4.0, .default = 1.0, .whole = true },
        .osc2_uni_phase => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .osc2_uni_blend => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc3_uni_count => .{ .min = 1.0, .max = 16.0, .default = 1.0, .whole = true },
        .osc3_uni_detune => .{ .min = 0.0, .max = 400.0, .default = 0.0, .unit = "ct" },
        .osc3_uni_spread => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc3_uni_curve => .{ .min = 0.0, .max = 4.0, .default = 1.0, .whole = true },
        .osc3_uni_phase => .{ .min = 0.0, .max = 1.0, .default = 0.5 },
        .osc3_uni_blend => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        // The default sounds like a wavetable (#44): halfway on the
        // transport from the factory table's sine to its saw (key frames at
        // 0, 1/3, 2/3, 1), a frame no other engine has.
        .wt_frame_pos => .{ .min = 0.0, .max = 1.0, .default = 1.0 / 6.0 },
        .wt_table_spread => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fm_ratio_1 => .{ .min = 0.5, .max = 16.0, .default = 1.0 },
        .fm_ratio_2 => .{ .min = 0.5, .max = 16.0, .default = 2.0 },
        .fm_ratio_3 => .{ .min = 0.5, .max = 16.0, .default = 1.0 },
        .fm_level_1 => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .fm_level_2 => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .fm_level_3 => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .fm_matrix_00 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_01 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_02 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_10 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_11 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        // The default sounds like FM (#44): operator 2 (ratio 2) on the
        // carrier with an index of pi/2, odd partials that move with the
        // index; the sine it was is the subtractive engine's.
        .fm_matrix_12 => .{ .min = 0.0, .max = 10.0, .default = 0.25 },
        .fm_matrix_20 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_21 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_matrix_22 => .{ .min = 0.0, .max = 10.0, .default = 0.0 },
        .fm_feedback => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .noise_color => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .noise_stereo => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .noise_keytrack => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .sub_octave => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .quality_tier => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc1_warp2_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc1_warp2_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_warp2_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc2_warp2_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_warp2_mode => .{ .min = 0.0, .max = 9.0, .default = 0.0, .whole = true },
        .osc3_warp2_amount => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .gran_density => .{ .min = 0.0, .max = 80.0, .default = 20.0 },
        .gran_size => .{ .min = 0.005, .max = 0.25, .default = 0.05, .unit = "s" },
        .gran_scatter => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .gran_pitch_rand => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .spec_freeze => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .spec_blur => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .spec_shift => .{ .min = -24.0, .max = 24.0, .default = 0.0, .unit = "st" },
        .live_source_capture_enable => .{ .min = 0.0, .max = 1.0, .default = 1.0, .whole = true },
        .scene_morph_x => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .scene_morph_y => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .scene_morph_enable => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .fx_formant_voice => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .fx_formant_sharp => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .wt_morph => .{ .min = 0.0, .max = 1.0, .default = 1.0, .whole = true },
        .pitch_bend_range => .{ .min = 0.0, .max = 24.0, .default = 2.0, .whole = true, .unit = "st" },
        .wt_table => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .wt_user_keys => .{ .min = 1.0, .max = 4.0, .default = 2.0, .whole = true },
        .macro_1 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_2 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_3 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_4 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_5 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_6 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_7 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .macro_8 => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .chord_on => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .chord_interval_1 => .{ .min = -24.0, .max = 24.0, .default = 0.0, .whole = true, .unit = "st" },
        .chord_interval_2 => .{ .min = -24.0, .max = 24.0, .default = 0.0, .whole = true, .unit = "st" },
        .chord_interval_3 => .{ .min = -24.0, .max = 24.0, .default = 0.0, .whole = true, .unit = "st" },
        .chord_interval_4 => .{ .min = -24.0, .max = 24.0, .default = 0.0, .whole = true, .unit = "st" },
        .chord_interval_5 => .{ .min = -24.0, .max = 24.0, .default = 0.0, .whole = true, .unit = "st" },
        .fx_order => .{ .min = 0.0, .max = 40319.0, .default = 0.0, .whole = true },
        .layer_on => .{ .min = 0.0, .max = 1.0, .default = 1.0, .whole = true },
        .layer_level => .{ .min = 0.0, .max = 2.0, .default = 1.0 },
        .layer_key_low => .{ .min = 0.0, .max = 127.0, .default = 0.0, .whole = true },
        .layer_key_high => .{ .min = 0.0, .max = 127.0, .default = 127.0, .whole = true },
        .layer_vel_low => .{ .min = 1.0, .max = 127.0, .default = 1.0, .whole = true },
        .layer_vel_high => .{ .min = 1.0, .max = 127.0, .default = 127.0, .whole = true },
        .output_stage => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .layer_output => .{ .min = 0.0, .max = 8.0, .default = 0.0, .whole = true },
        .fenv_amount => .{ .min = -8.0, .max = 8.0, .default = 0.0, .unit = "oct" },
        .fenv_attack => .{ .min = 0.0005, .max = 10.0, .default = 0.003, .unit = "s" },
        .fenv_decay => .{ .min = 0.001, .max = 10.0, .default = 0.3, .unit = "s" },
        .fenv_sustain => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fenv_release => .{ .min = 0.001, .max = 10.0, .default = 0.3, .unit = "s" },
        .fenv_velocity => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .fenv_curve => .{ .min = -1.0, .max = 1.0, .default = 1.0 },
        .fenv_attack_curve => .{ .min = -1.0, .max = 1.0, .default = 0.21972245773362196 },
        .menv_attack => .{ .min = 0.0005, .max = 10.0, .default = 0.003, .unit = "s" },
        .menv_decay => .{ .min = 0.001, .max = 10.0, .default = 0.3, .unit = "s" },
        .menv_sustain => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .menv_release => .{ .min = 0.001, .max = 10.0, .default = 0.3, .unit = "s" },
        .menv_curve => .{ .min = -1.0, .max = 1.0, .default = 1.0 },
        .menv_attack_curve => .{ .min = -1.0, .max = 1.0, .default = 0.21972245773362196 },
        .vel_curve => .{ .min = -1.0, .max = 1.0, .default = 0.0 },
        .vel_amp => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .env_key_follow => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .voice_mode => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .mono_priority => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .glide_time => .{ .min = 0.0, .max = 10.0, .default = 0.0, .unit = "s" },
        .glide_legato => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .glide_rate => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .glide_curve => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .mpe_on => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mpe_bend_range => .{ .min = 0.0, .max = 96.0, .default = 48.0, .whole = true, .unit = "st" },
        .mseg1_trigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .mseg1_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg1_time => .{ .min = 0.001, .max = 60.0, .default = 1.0, .unit = "s" },
        .mseg1_beats => .{ .min = 0.0, .max = 20.0, .default = 14.0, .whole = true },
        .mseg1_smooth => .{ .min = 0.0, .max = 1.0, .default = 0.0, .unit = "s" },
        .mseg1_bipolar => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg1_phase => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .mseg2_trigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .mseg2_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg2_time => .{ .min = 0.001, .max = 60.0, .default = 1.0, .unit = "s" },
        .mseg2_beats => .{ .min = 0.0, .max = 20.0, .default = 14.0, .whole = true },
        .mseg2_smooth => .{ .min = 0.0, .max = 1.0, .default = 0.0, .unit = "s" },
        .mseg2_bipolar => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg2_phase => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .mseg3_trigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .mseg3_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg3_time => .{ .min = 0.001, .max = 60.0, .default = 1.0, .unit = "s" },
        .mseg3_beats => .{ .min = 0.0, .max = 20.0, .default = 14.0, .whole = true },
        .mseg3_smooth => .{ .min = 0.0, .max = 1.0, .default = 0.0, .unit = "s" },
        .mseg3_bipolar => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg3_phase => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .mseg4_trigger => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .mseg4_sync => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg4_time => .{ .min = 0.001, .max = 60.0, .default = 1.0, .unit = "s" },
        .mseg4_beats => .{ .min = 0.0, .max = 20.0, .default = 14.0, .whole = true },
        .mseg4_smooth => .{ .min = 0.0, .max = 1.0, .default = 0.0, .unit = "s" },
        .mseg4_bipolar => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .mseg4_phase => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .seq_on => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .seq_play => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .seq_rate => .{ .min = 0.0, .max = 8.0, .default = 2.0, .whole = true },
        .seq_swing => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .seq_pattern => .{ .min = 0.0, .max = 7.0, .default = 0.0, .whole = true },
        .seq_fill => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .seq_slide_time => .{ .min = 0.001, .max = 2.0, .default = 0.05, .unit = "s" },
        .seq_gate => .{ .min = 0.1, .max = 2.0, .default = 1.0 },
        .osc1_smp_root => .{ .min = 0.0, .max = 127.0, .default = 60.0, .whole = true },
        .osc1_smp_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc1_smp_loop => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc1_smp_loop_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc1_smp_loop_end => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc1_smp_xfade => .{ .min = 0.0, .max = 0.5, .default = 0.0 },
        .osc2_smp_root => .{ .min = 0.0, .max = 127.0, .default = 60.0, .whole = true },
        .osc2_smp_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_smp_loop => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc2_smp_loop_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc2_smp_loop_end => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc2_smp_xfade => .{ .min = 0.0, .max = 0.5, .default = 0.0 },
        .osc3_smp_root => .{ .min = 0.0, .max = 127.0, .default = 60.0, .whole = true },
        .osc3_smp_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_smp_loop => .{ .min = 0.0, .max = 2.0, .default = 0.0, .whole = true },
        .osc3_smp_loop_start => .{ .min = 0.0, .max = 1.0, .default = 0.0 },
        .osc3_smp_loop_end => .{ .min = 0.0, .max = 1.0, .default = 1.0 },
        .osc3_smp_xfade => .{ .min = 0.0, .max = 0.5, .default = 0.0 },
        .input_play => .{ .min = 0.0, .max = 1.0, .default = 0.0, .whole = true },
        .input_gate => .{ .min = -80.0, .max = 0.0, .default = -45.0, .unit = "dB" },
        .voice_limit => .{ .min = 0.0, .max = 128.0, .default = 0.0, .whole = true },
        _ => .{ .min = 0.0, .max = 0.0, .default = 0.0 },
    };
}

/// A parameter of one layer, as a number from outside names it.
pub const Numbered = struct {
    layer: usize,
    id: ParamID,
};

/// The layer and the parameter a number names; null for a number that names
/// none: beyond the layers, beyond a layer's parameters, or a parameter of
/// the engine as a whole under another layer than A.
pub fn numbered(number: u64) ?Numbered {
    const layer = number / LAYER_STRIDE;
    const id = number % LAYER_STRIDE;
    if (layer >= LAYER_COUNT or id >= PARAM_COUNT) return null;
    if (layer > 0 and is_shared(id)) return null;
    const named: ParamID = @enumFromInt(@as(u16, @intCast(id)));
    return .{ .layer = @intCast(layer), .id = if (named == .quality_mode) .quality_tier else named };
}

// ── The quality under its first number ──────────────────────────
// The plugin has shown its host a "Quality" under number 100 since its first
// build, and the engine read none of it: the tier it renders with got a
// number of its own, 195. A host keeps its automation by the number, so 100
// stays what the host knows, and means the tier: `numbered` for what comes
// in, `host_number_of` for what goes out. What an older state holds under
// 100 itself is passed over, as it was when it was saved.

/// The number the plugin's host knows a parameter of a layer by.
pub fn host_number_of(layer: usize, id: ParamID) u32 {
    return number_of(layer, if (id == .quality_tier) .quality_mode else id);
}

/// The number from outside of a parameter of a layer.
pub fn number_of(layer: usize, id: ParamID) u32 {
    return @intCast(layer * LAYER_STRIDE + @intFromEnum(id));
}

// Raw parameter buses. Keep these centralized so UI and engine do not drift.
pub const MOD_MATRIX_BASE: usize = 220;
pub const MOD_MATRIX_SLOT_STRIDE: usize = 3;
pub const MOD_MATRIX_SLOT_COUNT: usize = 8;
pub const LFO_STEP_BASE: usize = 300;
pub const LFO_DRAW_BASE: usize = 400;
pub const LFO_STEP_COUNT: usize = 16;
pub const LFO_DRAW_COUNT: usize = 64;
/// The gesture of the mod recorder: MOD_REC_KNOTS corners of the move, each
/// three values: when (0 to 1 of the gesture), Macro 1, Macro 2 (0 to 1).
/// Corners not used stand at the end (when = 1) on the last values. See
/// engine/mod_recorder.zig.
pub const MOD_REC_BASE: usize = 464;
pub const MOD_REC_KNOTS: usize = 66;
/// The user's own wavetable: WT_USER_KEYS key frames, each a sine series of
/// WT_USER_HARMONICS partials (-1 to 1, the sign turns a partial over).
/// Partial n (from 1) of key frame k (from 0) is WT_USER_BASE + k *
/// WT_USER_HARMONICS + n - 1. The frames between the key frames are their
/// transport (engine/optimal_transport.zig), built off the audio thread.
pub const WT_USER_BASE: usize = 700;
pub const WT_USER_KEYS: usize = 4;
pub const WT_USER_HARMONICS: usize = 32;
/// The genome of the genetic oscillator (engine/genome.zig): 32
/// partials (-1 to 1, a signed sine series as WT_USER's), then the control
/// genes tilt, odd_even (-1 to 1), formant, peak (0 to 1) and motion (-1 to
/// 1), at GENOME_BASE to GENOME_BASE + GENOME_COUNT - 1.
pub const GENOME_BASE: usize = 830;
pub const GENOME_PARTIALS: usize = 32;
pub const GENOME_COUNT: usize = GENOME_PARTIALS + 5;

/// A parameter added later whose default is not what a sound from before
/// it played. A state or preset that does not hold it loads it at
/// `value`, the sound of then: in a plugin state a whole state without its
/// entry, a state without a whole state, a layer a build without layers
/// left out (clap_state.zig); a preset file that names it in none of its
/// layers (presets/format.zig). One of now holds every parameter.
pub const AddedLater = struct { id: ParamID, value: f64 };
pub const ADDED_LATER = [_]AddedLater{
    // WP-530: the physical string's burst was white; new sounds pluck it
    // at 1/k, the default 1.
    .{ .id = .phys_excite_color, .value = 0.0 },
};

/// Parameters without a name in `ParamID` that are part of what the UI
/// shows, as { first index, count }. They belong to the complete state the
/// engine reports; without them the controls for them cannot know it.
pub const RAW_STATE_RANGES = [_][2]u16{
    .{ MOD_MATRIX_BASE, MOD_MATRIX_SLOT_COUNT * MOD_MATRIX_SLOT_STRIDE },
    .{ LFO_STEP_BASE, LFO_STEP_COUNT },
    .{ LFO_DRAW_BASE, LFO_DRAW_COUNT },
    .{ WT_USER_BASE, WT_USER_KEYS * WT_USER_HARMONICS },
    .{ MOD_REC_BASE, 3 * MOD_REC_KNOTS },
    .{ GENOME_BASE, GENOME_COUNT },
};

// Canonical raw osc_engine values.
// 0..5 remain subtractive waveforms (sine, saw, square, triangle, noise, supersaw).
// Specialized engines start at 6 so subtractive shapes stay directly addressable.
pub const OSC_ENGINE_FM: u8 = 6;
pub const OSC_ENGINE_WAVETABLE: u8 = 7;
pub const OSC_ENGINE_GRANULAR: u8 = 8;
pub const OSC_ENGINE_SPECTRAL: u8 = 9;
pub const OSC_ENGINE_PHYSICAL: u8 = 10;
pub const OSC_ENGINE_PHASE_DISTORTION: u8 = 11;
pub const OSC_ENGINE_FORMANT: u8 = 12;
pub const OSC_ENGINE_SAMPLE: u8 = 13;
pub const OSC_ENGINE_NEURAL: u8 = 14;
pub const OSC_ENGINE_GENETIC: u8 = 15;

pub const ParamSnapshot = struct {
    values: [PARAM_COUNT]f64,
    version: u64,

    /// The defaults of a layer: those of layer A, with B to D switched off.
    pub fn init_defaults_of(layer: usize) ParamSnapshot {
        var snap = init_defaults();
        if (layer > 0) snap.values[@intFromEnum(ParamID.layer_on)] = 0.0;
        return snap;
    }

    /// Returns a snapshot initialized with sensible defaults.
    pub fn init_defaults() ParamSnapshot {
        var snap = ParamSnapshot{
            .values = [_]f64{0.0} ** PARAM_COUNT,
            .version = 0,
        };
        // Every parameter at its default (spec, the one place for range and
        // default, #539 A20); the blocks below have defaults of their own.
        @setEvalBranchQuota(100_000);
        inline for (@typeInfo(ParamID).@"enum".fields) |field| {
            snap.values[field.value] = spec(@enumFromInt(field.value)).default;
        }
        // The user wavetable: key 0 a sine, key 1 a saw of eight harmonics.
        snap.values[WT_USER_BASE] = 1.0;
        for (0..8) |n| snap.values[WT_USER_BASE + WT_USER_HARMONICS + n] = 1.0 / @as(f64, @floatFromInt(n + 1));
        // The genome: every partial at 1/n, slightly hollow, a hump
        // of +9 dB near the sixth partial; no tilt, no motion.
        for (0..GENOME_PARTIALS) |n| snap.values[GENOME_BASE + n] = 1.0 / @as(f64, @floatFromInt(n + 1));
        snap.values[GENOME_BASE + GENOME_PARTIALS + 1] = -0.3;
        snap.values[GENOME_BASE + GENOME_PARTIALS + 2] = 0.5;
        snap.values[GENOME_BASE + GENOME_PARTIALS + 3] = 0.5;
        return snap;
    }
};

// ── ParamState (Triple-Buffer + Atomic Swap) ─────────────────────────
// 3 Slots: Reader besitzt einen, Writer schreibt in einen, der dritte
// ist frei. Writer waehlt immer den Slot der NICHT latest und NICHT
// reading ist. Dadurch wird der Reader-Slot nie ueberschrieben.

pub const SLOT_NONE: u8 = 3; // Sentinel: Reader liest gerade keinen Slot

/// What the player sets for the instrument and not for a sound. A preset
/// names them and INIT has a default for them, and neither changes them; the
/// project of a host does. The output stage: every factory preset says off,
/// so that looking through them took the limiter away without a word, and
/// asked the host to start the plugin again for the new latency.
pub const OF_THE_PLAYER = [_]ParamID{.output_stage};

pub const ParamState = struct {
    snapshots: [3]ParamSnapshot,
    // Cache-line aligned: latest (writer stores) und reading (reader stores)
    // auf separaten Cache-Lines um False Sharing zu vermeiden.
    latest: std.atomic.Value(u8) align(64), // Index des neuesten Snapshots (0, 1, 2)
    reading: std.atomic.Value(u8) align(64), // Index den der Reader gerade liest (0-2, oder SLOT_NONE)
    mutex: std.Thread.Mutex,
    /// The layer these are the parameters of (its defaults; WP-499).
    layer: u8 = 0,
    /// For each slot, the parameters in which it is behind the latest one.
    /// A writer brings the slot it writes up to date in those alone: every
    /// publication copied all 1024 values (8 KB) to change one (#537).
    /// Under the mutex, like the slots being written.
    stale: [3][PARAM_WORDS]u64 = [_][PARAM_WORDS]u64{[_]u64{0} ** PARAM_WORDS} ** 3,
    /// How often a thread other than the audio thread wrote each parameter
    /// (set_param, set_param_batch, reset_to_defaults, replace_with), bumped
    /// before the write is published. The audio thread tells by it whether
    /// another thread wrote a parameter after its own unpublished event
    /// (#442 AC-2). Comparing values could not: the UI writing back the
    /// very value the event replaced (a reset to the default) looked like
    /// no write, and the older event won.
    writes: [PARAM_COUNT]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** PARAM_COUNT,

    /// In-place initialization. All 3 snapshots get defaults, latest=0.
    pub fn init(self: *ParamState) void {
        self.init_of(0);
    }

    /// `init` for the parameters of a layer.
    pub fn init_of(self: *ParamState, layer: usize) void {
        self.layer = @intCast(layer);
        for (&self.snapshots) |*s| s.* = ParamSnapshot.init_defaults_of(layer);
        self.stale = [_][PARAM_WORDS]u64{[_]u64{0} ** PARAM_WORDS} ** 3;
        for (&self.writes) |*w| w.* = std.atomic.Value(u32).init(0);
        self.latest = std.atomic.Value(u8).init(0);
        self.reading = std.atomic.Value(u8).init(SLOT_NONE);
        self.mutex = .{};
    }

    /// Set a parameter value. Mutex-protected — UI-Thread only!
    /// Picks a free slot (not latest, not reading), brings it up to latest where it is behind,
    /// applies change, publishes with .release.
    pub fn set_param(self: *ParamState, id: ParamID, value: f64) void {
        const held = within_range(@intFromEnum(id), value) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        // Every access of `latest` and `reading` is sequentially consistent:
        // the reader stores `reading` and then loads `latest`, and with
        // release and acquire alone the processor may let that load go
        // first (x86 does). A writer could then still see the slot before
        // and write into the one being read (a torn read, found by the
        // stress test below once in a full run, 2026-11-22).
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);

        self.catch_up(dst, src);
        self.snapshots[dst].values[@intFromEnum(id)] = held;
        self.mark_written(dst, @intFromEnum(id));
        self.wrote(@intFromEnum(id));
        self.snapshots[dst].version = self.snapshots[src].version + 1;
        self.latest.store(dst, .seq_cst);
    }

    /// Restore every parameter to its default in ONE snapshot swap (init patch).
    /// Mutex-protected. Use from the UI or a command thread ONLY, never from
    /// the audio callback.
    pub fn reset_to_defaults(self: *ParamState) void {
        self.reset_keeping(&.{});
    }

    /// The init patch, with what the player set for the instrument as it is
    /// (`OF_THE_PLAYER`), in the same swap: the audio thread never sees it
    /// at its default in between.
    pub fn reset_sound(self: *ParamState) void {
        self.reset_keeping(&OF_THE_PLAYER);
    }

    fn reset_keeping(self: *ParamState, kept: []const ParamID) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);

        const version = self.snapshots[src].version + 1;
        self.snapshots[dst] = ParamSnapshot.init_defaults_of(self.layer);
        for (kept) |id| self.snapshots[dst].values[@intFromEnum(id)] = self.snapshots[src].values[@intFromEnum(id)];
        self.snapshots[dst].version = version;
        self.mark_all_written(dst);
        for (0..PARAM_COUNT) |id| self.wrote(id);
        self.latest.store(dst, .seq_cst);
    }

    /// The values of `OF_THE_PLAYER`, for states nothing plays from: taken
    /// before a preset is read into them, and put back with `set_players_own`.
    pub fn players_own(self: *ParamState) [OF_THE_PLAYER.len]f64 {
        var now: ParamSnapshot = undefined;
        self.copy_latest(&now);
        var own: [OF_THE_PLAYER.len]f64 = undefined;
        for (OF_THE_PLAYER, &own) |id, *value| value.* = now.values[@intFromEnum(id)];
        return own;
    }

    pub fn set_players_own(self: *ParamState, own: [OF_THE_PLAYER.len]f64) void {
        self.set_param_batch(&OF_THE_PLAYER, &own);
    }

    /// Atomically write N parameters in ONE snapshot-swap. Mutex-protected.
    /// Use from UI-Thread or Scene-Worker-Thread ONLY — NEVER from Audio-Callback.
    /// Semantics: one mutex-lock, one free_slot pick, the values the slot is behind in brought up,
    /// N writes to the new slot, ONE version-bump, ONE latest.store(.release).
    /// ids.len must equal values.len.
    pub fn set_param_batch(self: *ParamState, ids: []const ParamID, values: []const f64) void {
        std.debug.assert(ids.len == values.len);
        if (ids.len == 0) return;

        self.mutex.lock();
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);

        self.catch_up(dst, src);
        for (ids, values) |id, val| {
            self.snapshots[dst].values[@intFromEnum(id)] = within_range(@intFromEnum(id), val) orelse continue;
            self.mark_written(dst, @intFromEnum(id));
            self.wrote(@intFromEnum(id));
        }
        self.snapshots[dst].version = self.snapshots[src].version + 1;
        self.latest.store(dst, .seq_cst);
    }

    /// `set_param_batch` for a writer that comes back to the same parameters
    /// again and again and is not their only one (the morph). One that
    /// no longer holds what this writer left there (`left`) was set by
    /// somebody else: it is `theirs` from then on, whatever it holds later,
    /// and stays as it is. `all`: the writer takes them all again. Looked at
    /// and written under one lock, or a value set in between were lost.
    /// Whether it wrote: where nothing changes there is no new version.
    pub fn set_where_left(self: *ParamState, ids: []const ParamID, values: []const f64, left: []f64, theirs: []bool, all: bool) bool {
        std.debug.assert(ids.len == values.len and ids.len == left.len and ids.len == theirs.len);
        self.mutex.lock();
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        const held = &self.snapshots[src].values;
        var to: ?u8 = null;
        for (ids, values, left, theirs) |id, value, *kept, *others| {
            const k = @intFromEnum(id);
            if (all) {
                others.* = false;
                kept.* = held[k];
            } else if (held[k] != kept.*) others.* = true;
            if (others.*) continue;
            const next = within_range(k, value) orelse continue;
            if (next == held[k]) continue;
            const dst = to orelse free_slot(src, self.reading.load(.seq_cst));
            if (to == null) self.catch_up(dst, src);
            to = dst;
            kept.* = next;
            self.snapshots[dst].values[k] = next;
            self.mark_written(dst, k);
            self.wrote(k);
        }
        const dst = to orelse return false;
        self.snapshots[dst].version = self.snapshots[src].version + 1;
        self.latest.store(dst, .seq_cst);
        return true;
    }

    /// `set_param_batch` for the audio thread: it never waits. Returns the
    /// version it published, or null while a writer on another thread holds
    /// the lock; the caller keeps its changes and tries again with the next
    /// block. `ids` are raw indices below PARAM_COUNT.
    /// Like `try_set_param_batch`, for the parameters whose bit is set in
    /// `mask`, each with its value in `values` (the audio thread's
    /// unpublished parameters, #537). Null while another thread writes.
    pub fn try_set_param_mask(self: *ParamState, mask: *const [PARAM_WORDS]u64, values: *const [PARAM_COUNT]f64) ?u64 {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);

        self.catch_up(dst, src);
        for (mask, 0..) |word, w| {
            for (&self.stale, 0..) |*behind, slot| {
                if (slot != dst) behind[w] |= word;
            }
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const id = w * 64 + @ctz(bits);
                // (Held within the range where they came in: set_param_rt_of.)
                self.snapshots[dst].values[id] = values[id];
            }
        }
        const version = self.snapshots[src].version + 1;
        self.snapshots[dst].version = version;
        self.latest.store(dst, .seq_cst);
        return version;
    }

    pub fn try_set_param_batch(self: *ParamState, ids: []const u16, values: []const f64) ?u64 {
        std.debug.assert(ids.len == values.len);
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock();

        const src = self.latest.load(.seq_cst);
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);

        self.catch_up(dst, src);
        for (ids, values) |id, val| {
            self.snapshots[dst].values[id] = within_range(id, val) orelse continue;
            self.mark_written(dst, id);
        }
        const version = self.snapshots[src].version + 1;
        self.snapshots[dst].version = version;
        self.latest.store(dst, .seq_cst);
        return version;
    }

    /// Every value of `from`'s latest snapshot, in one version: a reader sees
    /// the values before or after, never some of each (loading a state,
    /// #537). Not for the audio thread. Copied as they are: `from` took each
    /// through `set_param`, which holds it within its range.
    pub fn replace_with(self: *ParamState, from: *ParamState) void {
        self.replace_keeping(from, &.{});
    }

    /// The sound of `from`, with what the player set for the instrument as it
    /// is here at that moment (`OF_THE_PLAYER`): for a preset.
    pub fn replace_sound(self: *ParamState, from: *ParamState) void {
        self.replace_keeping(from, &OF_THE_PLAYER);
    }

    fn replace_keeping(self: *ParamState, from: *ParamState, kept: []const ParamID) void {
        var taken: ParamSnapshot = undefined;
        from.copy_latest(&taken);
        self.mutex.lock();
        defer self.mutex.unlock();
        const src = self.latest.load(.seq_cst);
        const rdr = self.reading.load(.seq_cst);
        const dst = free_slot(src, rdr);
        const version = self.snapshots[src].version + 1;
        self.snapshots[dst] = taken;
        for (kept) |id| self.snapshots[dst].values[@intFromEnum(id)] = self.snapshots[src].values[@intFromEnum(id)];
        self.snapshots[dst].version = version;
        self.mark_all_written(dst);
        for (0..PARAM_COUNT) |id| self.wrote(id);
        self.latest.store(dst, .seq_cst);
    }

    /// A write of parameter `id` by a thread other than the audio thread.
    fn wrote(self: *ParamState, id: usize) void {
        _ = self.writes[id].fetchAdd(1, .monotonic);
    }

    /// How often threads other than the audio thread have written parameter
    /// `id` (wrapping); lock-free, for the audio thread.
    pub fn writes_of(self: *const ParamState, id: usize) u32 {
        return self.writes[id].load(.monotonic);
    }

    /// Read current parameter snapshot. Lock-free — NO mutex, NO blocking.
    /// Sets reading index so writer avoids this slot. Retry if latest
    /// changed between load and announce (practically never happens).
    ///
    /// For ONE reader only, the audio thread (#533): `reading` holds the
    /// slot of the one who announced last, so with a second reader a
    /// writer may take the slot the audio thread is still copying. Every
    /// other thread reads with `copy_latest` or `latest_value`.
    pub inline fn read_snapshot(self: *ParamState) *const ParamSnapshot {
        while (true) {
            const idx = self.latest.load(.seq_cst);
            self.reading.store(idx, .seq_cst);
            // Verify: if latest hasn't changed, writer knows to avoid our slot
            if (self.latest.load(.seq_cst) == idx) return &self.snapshots[idx];
        }
    }

    /// A copy of the latest parameters, for any thread but the audio thread.
    /// Under the lock no writer runs, so the latest slot stands still.
    pub fn copy_latest(self: *ParamState, out: *ParamSnapshot) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        out.* = self.snapshots[self.latest.load(.seq_cst)];
    }

    /// One parameter's latest value, for any thread but the audio thread.
    pub fn latest_value(self: *ParamState, index: usize) f64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.snapshots[self.latest.load(.seq_cst)].values[index];
    }

    /// Several latest values under one lock, for any thread but the audio
    /// thread (the scene worker reads three; it copied all 1024, #537).
    pub fn latest_values(self: *ParamState, ids: []const ParamID, out: []f64) void {
        std.debug.assert(ids.len == out.len);
        self.mutex.lock();
        defer self.mutex.unlock();
        const snap = &self.snapshots[self.latest.load(.seq_cst)];
        for (ids, out) |id, *value| value.* = snap.values[@intFromEnum(id)];
    }

    /// The latest version, for any thread but the audio thread.
    pub fn latest_version(self: *ParamState) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.snapshots[self.latest.load(.seq_cst)].version;
    }

    /// Bring slot `dst` up to the latest slot `src` in the parameters it is
    /// behind in. A word with many of them is copied whole, which bounds the
    /// cost after a state was replaced at that of copying the snapshot.
    fn catch_up(self: *ParamState, dst: u8, src: u8) void {
        const to = &self.snapshots[dst].values;
        const from = &self.snapshots[src].values;
        for (&self.stale[dst], 0..) |*behind, w| {
            var bits = behind.*;
            if (bits == 0) continue;
            behind.* = 0;
            if (@popCount(bits) > 8) {
                @memcpy(to[w * 64 ..][0..64], from[w * 64 ..][0..64]);
                continue;
            }
            while (bits != 0) : (bits &= bits - 1) {
                const id = w * 64 + @ctz(bits);
                to[id] = from[id];
            }
        }
    }

    /// Parameter `id` written into `dst`: the other two slots are behind in it.
    inline fn mark_written(self: *ParamState, dst: u8, id: usize) void {
        const bit = @as(u64, 1) << @intCast(id % 64);
        for (&self.stale, 0..) |*behind, slot| {
            if (slot != dst) behind[id / 64] |= bit;
        }
    }

    /// Every parameter written into `dst`: the other two are behind in all.
    fn mark_all_written(self: *ParamState, dst: u8) void {
        for (&self.stale, 0..) |*behind, slot| {
            behind.* = if (slot == dst) [_]u64{0} ** PARAM_WORDS else [_]u64{std.math.maxInt(u64)} ** PARAM_WORDS;
        }
    }

    /// Find a slot that is not a and not b. Always succeeds for 3 slots.
    fn free_slot(a: u8, b: u8) u8 {
        if (a != 0 and b != 0) return 0;
        if (a != 1 and b != 1) return 1;
        return 2;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "a second reader copies under the lock and never opens the audio thread's slot to a writer (#533)" {
    // The writer sets two parameters that belong together in one swap; the
    // audio thread must never see one without the other. A second reader
    // that announced itself in `reading` (as the scene worker, the server and
    // the host's main thread did) let the writer take the slot the audio
    // thread was still copying.
    //
    // Nobody writes before both readers run, and the writing ends only when
    // the audio thread's side has read often: on a full machine the writer
    // was done before a reader had a core, and nothing was tested.
    //
    // The audio side holds its slot, as a block does, until the writer has
    // written and the second reader has read since: what would open the slot
    // has then had its chance in every read, whoever has a core and when.
    const WRITES = 20_000;
    const READS = 1000;
    const WRITES_HELD = 4; // more than there are slots
    const COPIES_HELD = 2;
    const state = try std.testing.allocator.create(ParamState);
    defer std.testing.allocator.destroy(state);
    state.init();
    var done = std.atomic.Value(bool).init(false);
    var ready = std.atomic.Value(u32).init(0);
    var reads = std.atomic.Value(u32).init(0);
    var writes = std.atomic.Value(u32).init(0);
    var copies = std.atomic.Value(u32).init(0);
    const ids = [_]ParamID{ .filter_cutoff, .filter_resonance };
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(st: *ParamState, stop: *std.atomic.Value(bool), readers: *std.atomic.Value(u32), audio_reads: *std.atomic.Value(u32), written: *std.atomic.Value(u32)) void {
            while (readers.load(.acquire) < 2) std.Thread.yield() catch {};
            var i: u32 = 0;
            while (i < WRITES or audio_reads.load(.monotonic) < READS) : (i +%= 1) {
                const v: f64 = @floatFromInt(i % 900 + 2); // both within their ranges
                st.set_param_batch(&ids, &.{ v * 10.0, v / 1000.0 });
                _ = written.fetchAdd(1, .release);
            }
            stop.store(true, .release);
        }
    }.run, .{ state, &done, &ready, &reads, &writes });
    const other = try std.Thread.spawn(.{}, struct {
        fn run(st: *ParamState, stop: *std.atomic.Value(bool), readers: *std.atomic.Value(u32), copied: *std.atomic.Value(u32)) void {
            var copy: ParamSnapshot = undefined;
            _ = readers.fetchAdd(1, .release);
            while (!stop.load(.acquire)) : (_ = copied.fetchAdd(1, .release)) st.copy_latest(&copy);
        }
    }.run, .{ state, &done, &ready, &copies });
    var torn: usize = 0;
    _ = ready.fetchAdd(1, .release);
    while (!done.load(.acquire)) : (_ = reads.fetchAdd(1, .monotonic)) {
        const snap = state.read_snapshot();
        const cutoff = snap.values[@intFromEnum(ParamID.filter_cutoff)];
        const written = writes.load(.acquire);
        const copied = copies.load(.acquire);
        while ((writes.load(.acquire) -% written < WRITES_HELD or copies.load(.acquire) -% copied < COPIES_HELD) and !done.load(.acquire))
            std.Thread.yield() catch {};
        const reso = snap.values[@intFromEnum(ParamID.filter_resonance)];
        // The defaults (1000, 0) or a pair the writer wrote together.
        const default_pair = cutoff == 1000.0 and reso == 0.0;
        if (!default_pair and @abs(cutoff / 10.0 - reso * 1000.0) > 1e-9) torn += 1;
    }
    writer.join();
    other.join();
    try std.testing.expectEqual(@as(usize, 0), torn);
    try std.testing.expect(reads.load(.monotonic) >= READS);
}

test "every parameter has a spec: its default within its range, whole values whole (#539 A20)" {
    @setEvalBranchQuota(100_000);
    var count: usize = 0;
    inline for (@typeInfo(ParamID).@"enum".fields) |field| {
        const s = spec(@enumFromInt(field.value));
        errdefer std.debug.print("spec of {s}: {d}..{d}, default {d}\n", .{ field.name, s.min, s.max, s.default });
        try std.testing.expect(s.min < s.max);
        try std.testing.expect(s.min <= s.default and s.default <= s.max);
        if (s.whole) {
            try std.testing.expectEqual(@round(s.min), s.min);
            try std.testing.expectEqual(@round(s.max), s.max);
            try std.testing.expectEqual(@round(s.default), s.default);
            try std.testing.expectEqual(@as(f64, 0.0), s.step);
        }
        if (s.step > 0.0) {
            // The range in whole steps, the default on one of them.
            const steps = (s.max - s.min) / s.step;
            try std.testing.expectApproxEqAbs(@round(steps), steps, 1e-9);
            const at = (s.default - s.min) / s.step;
            try std.testing.expectApproxEqAbs(@round(at), at, 1e-9);
        }
        count += 1;
    }
    // 232, the 24 of #541 (filter and mod envelope, velocity, voices, glide, MPE), the 28 of the MSEGs and the 8 of the sequencer (#540).
    // 292 + the 18 of the sample engine (#530) + the 3 of the tuning (#535) + the 2 of the input's pitch (#535).
    // 315 + the 18 of the parametric master EQ (WP-483: frequency, Q and shape of its eight bands) + its design (680).
    // + the physical string's pluck color (WP-530).
    // + the 7 of the vocoder (WP-451).
    // + the voice limit of a layer.
    // + the envelopes' times following the key.
    try std.testing.expectEqual(@as(usize, 344), count);
}

test "a new sound is every parameter at its spec's default, in every layer (#539 A20)" {
    @setEvalBranchQuota(100_000);
    for (0..LAYER_COUNT) |layer| {
        const snap = ParamSnapshot.init_defaults_of(layer);
        inline for (@typeInfo(ParamID).@"enum".fields) |field| {
            const id: ParamID = @enumFromInt(field.value);
            // Layers B to D start switched off.
            const want = if (id == .layer_on and layer > 0) 0.0 else spec(id).default;
            errdefer std.debug.print("layer {d}, {s}\n", .{ layer, field.name });
            try std.testing.expectEqual(want, snap.values[field.value]);
        }
    }
    // The chaos oscillator ran at 0 and the engine read it as 0.1; the
    // control showed 1. The spec says 1, and the engine reads 1.
    try std.testing.expectEqual(@as(f64, 1.0), ParamSnapshot.init_defaults().values[@intFromEnum(ParamID.chaos_rate)]);
}

test "init sets default values" {
    var state: ParamState = undefined;
    state.init();
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 1000.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.master_volume)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.osc1_level)]);
    try std.testing.expectEqual(@as(f64, 0.7), snap.values[@intFromEnum(ParamID.env_sustain)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.osc1_warp2_mode)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.osc3_warp2_amount)]);
    try std.testing.expectEqual(@as(f64, 20.0), snap.values[@intFromEnum(ParamID.gran_density)]);
    try std.testing.expectEqual(@as(f64, 0.05), snap.values[@intFromEnum(ParamID.gran_size)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.gran_scatter)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.gran_pitch_rand)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.spec_freeze)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.spec_blur)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.spec_shift)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.live_source_capture_enable)]);
    try std.testing.expectEqual(@as(u64, 0), snap.version);
}

test "a new sound: the tempo is 120, a wavetable travels between its key frames, both LFOs run at 1 Hz and do nothing yet" {
    var state: ParamState = undefined;
    state.init();
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 120.0), snap.values[@intFromEnum(ParamID.tempo)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.wt_morph)]);
    // The LFOs stood at a rate of 0 (0.01 Hz): turning the depth up moved nothing one could hear.
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.lfo_rate)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.lfo2_rate)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.lfo_depth)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.lfo2_depth)]);
    // The mod recorder has nothing to play.
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.rec_play)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.rec_length)]);
}

test "warp slot 2 param ids are reserved as specified" {
    try std.testing.expectEqual(@as(u16, 196), @intFromEnum(ParamID.osc1_warp2_mode));
    try std.testing.expectEqual(@as(u16, 197), @intFromEnum(ParamID.osc1_warp2_amount));
    try std.testing.expectEqual(@as(u16, 198), @intFromEnum(ParamID.osc2_warp2_mode));
    try std.testing.expectEqual(@as(u16, 199), @intFromEnum(ParamID.osc2_warp2_amount));
    try std.testing.expectEqual(@as(u16, 200), @intFromEnum(ParamID.osc3_warp2_mode));
    try std.testing.expectEqual(@as(u16, 201), @intFromEnum(ParamID.osc3_warp2_amount));
    try std.testing.expectEqual(@as(u16, 202), @intFromEnum(ParamID.gran_density));
    try std.testing.expectEqual(@as(u16, 203), @intFromEnum(ParamID.gran_size));
    try std.testing.expectEqual(@as(u16, 204), @intFromEnum(ParamID.gran_scatter));
    try std.testing.expectEqual(@as(u16, 205), @intFromEnum(ParamID.gran_pitch_rand));
    try std.testing.expectEqual(@as(u16, 206), @intFromEnum(ParamID.spec_freeze));
    try std.testing.expectEqual(@as(u16, 207), @intFromEnum(ParamID.spec_blur));
    try std.testing.expectEqual(@as(u16, 208), @intFromEnum(ParamID.spec_shift));
    try std.testing.expectEqual(@as(u16, 209), @intFromEnum(ParamID.live_source_capture_enable));
}

test "set_param changes value and increments version" {
    var state: ParamState = undefined;
    state.init();
    state.set_param(.filter_cutoff, 2000.0);
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 2000.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(u64, 1), snap.version);
}

test "set_param does not affect other parameters" {
    var state: ParamState = undefined;
    state.init();
    state.set_param(.filter_cutoff, 5000.0);
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 5000.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
    // Other defaults unchanged
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(ParamID.master_volume)]);
    try std.testing.expectEqual(@as(f64, 0.01), snap.values[@intFromEnum(ParamID.env_attack)]);
}

test "multiple set_param calls increment version" {
    var state: ParamState = undefined;
    state.init();
    state.set_param(.filter_cutoff, 100.0);
    state.set_param(.filter_cutoff, 200.0);
    state.set_param(.filter_resonance, 0.5);
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(u64, 3), snap.version);
    try std.testing.expectEqual(@as(f64, 200.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, 0.5), snap.values[@intFromEnum(ParamID.filter_resonance)]);
}

test "read_snapshot is lock-free (no mutex)" {
    // Structural test: read_snapshot uses only atomic load/store, no mutex.
    // Verified via grep in AC-N2. Here we test it returns valid data.
    var state: ParamState = undefined;
    state.init();
    const snap1 = state.read_snapshot();
    const snap2 = state.read_snapshot();
    // Multiple reads return same snapshot (no writes in between)
    try std.testing.expectEqual(snap1.version, snap2.version);
}

test "triple-buffer uses 3 distinct slots" {
    var state: ParamState = undefined;
    state.init();
    const snap0 = state.read_snapshot();
    // Initially points to snapshots[0]
    try std.testing.expect(snap0 == &state.snapshots[0]);
    state.set_param(.filter_cutoff, 999.0);
    const snap1 = state.read_snapshot();
    // After one set_param, latest moved to a different slot
    try std.testing.expect(snap1 != snap0);
    try std.testing.expectEqual(@as(f64, 999.0), snap1.values[@intFromEnum(ParamID.filter_cutoff)]);
    state.set_param(.filter_cutoff, 888.0);
    const snap2 = state.read_snapshot();
    // After second set_param, latest moved again
    try std.testing.expect(snap2 != snap1);
    try std.testing.expectEqual(@as(f64, 888.0), snap2.values[@intFromEnum(ParamID.filter_cutoff)]);
    state.set_param(.filter_cutoff, 777.0);
    const snap3 = state.read_snapshot();
    // Third set_param — all 3 slots have been used
    try std.testing.expectEqual(@as(f64, 777.0), snap3.values[@intFromEnum(ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(u64, 3), snap3.version);
}

test "free_slot returns slot not equal to either argument" {
    // Exhaustive test: all 4x4 combinations of (a, b) where a,b in {0,1,2,SLOT_NONE}
    const slots = [_]u8{ 0, 1, 2, SLOT_NONE };
    for (slots) |a| {
        for (slots) |b| {
            const f = ParamState.free_slot(a, b);
            try std.testing.expect(f <= 2);
            try std.testing.expect(f != a or a == SLOT_NONE);
            try std.testing.expect(f != b or b == SLOT_NONE);
        }
    }
}

test "multi-thread: writer + reader, no torn reads" {
    var state: ParamState = undefined;
    state.init();

    var writer_done = std.atomic.Value(bool).init(false);

    // Writer thread: alternates filter_cutoff between 20.0 and 10000.0
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(s: *ParamState, done: *std.atomic.Value(bool)) void {
            for (0..10_000) |i| {
                const val: f64 = if (i % 2 == 0) 20.0 else 10000.0;
                s.set_param(.filter_cutoff, val);
            }
            done.store(true, .release);
        }
    }.run, .{ &state, &writer_done });

    // Reader (main thread): check cutoff is always 20.0, 10000.0, or default 1000.0
    var torn_read = false;
    var reads: usize = 0;
    while (!writer_done.load(.acquire) or reads < 1000) : (reads += 1) {
        const snap = state.read_snapshot();
        const cutoff = snap.values[@intFromEnum(ParamID.filter_cutoff)];
        if (cutoff != 20.0 and cutoff != 10000.0 and cutoff != 1000.0) {
            torn_read = true;
            break;
        }
    }

    writer.join();
    try std.testing.expect(!torn_read);
    try std.testing.expect(reads > 0);
}

test "multi-thread: version monotonically increases" {
    var state: ParamState = undefined;
    state.init();

    var writer_done = std.atomic.Value(bool).init(false);

    const writer = try std.Thread.spawn(.{}, struct {
        fn run(s: *ParamState, done: *std.atomic.Value(bool)) void {
            for (0..10_000) |i| {
                s.set_param(.master_volume, @as(f64, @floatFromInt(i)) * 0.0001);
            }
            done.store(true, .release);
        }
    }.run, .{ &state, &writer_done });

    var last_version: u64 = 0;
    var monotonic = true;
    while (!writer_done.load(.acquire)) {
        const snap = state.read_snapshot();
        if (snap.version < last_version) {
            monotonic = false;
            break;
        }
        last_version = snap.version;
    }

    writer.join();
    try std.testing.expect(monotonic);
}

test "multi-thread: 1M stress test, slot isolation (AC-8)" {
    var state: ParamState = undefined;
    state.init();

    const STRESS_ITERS: usize = if (builtin.mode == .Debug) 250_000 else 1_000_000;
    var writer_done = std.atomic.Value(bool).init(false);

    // Writer: 1M set_param, alternating values
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(s: *ParamState, done: *std.atomic.Value(bool)) void {
            for (0..STRESS_ITERS) |i| {
                const val: f64 = if (i % 2 == 0) 20.0 else 10000.0;
                s.set_param(.filter_cutoff, val);
            }
            done.store(true, .release);
        }
    }.run, .{ &state, &writer_done });

    // Reader (main thread): concurrent reads, check consistency
    var torn_read = false;
    var monotonic = true;
    var last_version: u64 = 0;
    var reads: usize = 0;
    while (!writer_done.load(.acquire) or reads < 100_000) : (reads += 1) {
        const snap = state.read_snapshot();
        const cutoff = snap.values[@intFromEnum(ParamID.filter_cutoff)];
        if (cutoff != 20.0 and cutoff != 10000.0 and cutoff != 1000.0) {
            torn_read = true;
            break;
        }
        if (snap.version < last_version) {
            monotonic = false;
            break;
        }
        last_version = snap.version;
    }

    writer.join();
    try std.testing.expect(!torn_read);
    try std.testing.expect(monotonic);
    try std.testing.expect(reads > 0);
}

// ── set_param_batch Tests (WP-193) ────────────────────────────────────

test "set_param_batch: roundtrip with 3 ids" {
    var state: ParamState = undefined;
    state.init();

    const ids = [_]ParamID{ .filter_cutoff, .filter_resonance, .master_volume };
    const vals = [_]f64{ 500.0, 0.75, 0.5 };

    const initial_version = state.read_snapshot().version;
    state.set_param_batch(&ids, &vals);

    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 500.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, 0.75), snap.values[@intFromEnum(ParamID.filter_resonance)]);
    try std.testing.expectEqual(@as(f64, 0.5), snap.values[@intFromEnum(ParamID.master_volume)]);
    // ONE version bump for N writes (atomicity)
    try std.testing.expectEqual(initial_version + 1, snap.version);
}

test "set_param_batch: empty input is no-op" {
    var state: ParamState = undefined;
    state.init();

    const ids: []const ParamID = &.{};
    const vals: []const f64 = &.{};

    const initial_version = state.read_snapshot().version;
    state.set_param_batch(ids, vals);
    try std.testing.expectEqual(initial_version, state.read_snapshot().version);
}

test "set_param_batch: single version bump per call (atomicity)" {
    var state: ParamState = undefined;
    state.init();

    const ids = [_]ParamID{ .filter_cutoff, .filter_resonance, .master_volume, .env_attack, .env_decay };
    const vals = [_]f64{ 111.0, 0.22, 0.33, 0.44, 0.55 };

    const before = state.read_snapshot().version;
    state.set_param_batch(&ids, &vals);
    const after = state.read_snapshot().version;

    // Atomicity: 5 writes -> exactly ONE version bump, not 5
    try std.testing.expectEqual(before + 1, after);
}

test "set_param_batch: 56 ids atomic (full scene batch size)" {
    var state: ParamState = undefined;
    state.init();

    // Simulate a scene-worker tick: 56 whitelist params in one batch
    var ids: [56]ParamID = undefined;
    var vals: [56]f64 = undefined;
    const continuous_ids = [_]ParamID{
        .osc1_detune,       .osc2_detune,       .osc3_detune,
        .osc1_level,        .osc2_level,        .osc3_level,
        .osc1_pan,          .osc2_pan,          .osc3_pan,
        .osc2_xmod_amount,  .osc3_xmod_amount,  .osc1_warp1_amount,
        .osc2_warp1_amount, .osc3_warp1_amount, .osc1_warp2_amount,
        .osc2_warp2_amount, .osc3_warp2_amount, .osc1_uni_detune,
        .osc2_uni_detune,   .osc3_uni_detune,   .osc1_uni_spread,
        .osc2_uni_spread,   .osc3_uni_spread,   .osc1_uni_phase,
        .osc2_uni_phase,    .osc3_uni_phase,    .osc1_uni_blend,
        .osc2_uni_blend,    .osc3_uni_blend,
    };
    const discrete_ids = [_]ParamID{
        .osc1_engine,     .osc2_engine,     .osc3_engine,
        .osc1_phase_mode, .osc2_phase_mode, .osc3_phase_mode,
        .osc1_octave,     .osc2_octave,     .osc3_octave,
        .osc2_sync,       .osc3_sync,       .osc2_ring,
        .osc3_ring,       .osc2_xmod_mode,  .osc3_xmod_mode,
        .osc1_uni_count,  .osc2_uni_count,  .osc3_uni_count,
        .osc1_uni_curve,  .osc2_uni_curve,  .osc3_uni_curve,
        .osc1_warp1_mode, .osc2_warp1_mode, .osc3_warp1_mode,
        .osc1_warp2_mode, .osc2_warp2_mode, .osc3_warp2_mode,
    };
    try std.testing.expectEqual(@as(usize, 29), continuous_ids.len);
    try std.testing.expectEqual(@as(usize, 27), discrete_ids.len);

    inline for (continuous_ids, 0..) |id, i| {
        ids[i] = id;
        vals[i] = @as(f64, @floatFromInt(i)) * 0.01;
    }
    inline for (discrete_ids, 0..) |id, i| {
        ids[29 + i] = id;
        // Within their ranges: the choices go round, the counts are held.
        vals[29 + i] = within_range(@intFromEnum(id), @mod(@as(f64, @floatFromInt(i)), spec(id).max + 1.0)).?;
    }

    const before = state.read_snapshot().version;
    state.set_param_batch(&ids, &vals);
    const snap = state.read_snapshot();

    // Exactly ONE version bump for 56 writes
    try std.testing.expectEqual(before + 1, snap.version);
    // Spot-check values
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.osc1_detune)]);
    try std.testing.expectEqual(@as(f64, 0.28), snap.values[@intFromEnum(ParamID.osc3_uni_blend)]);
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(ParamID.osc1_engine)]);
    try std.testing.expectEqual(@as(f64, 6.0), snap.values[@intFromEnum(ParamID.osc3_warp2_mode)]);
}

test "batch multi-thread stress: writer + reader, no torn reads" {
    var state: ParamState = undefined;
    state.init();

    var writer_done = std.atomic.Value(bool).init(false);

    // Writer thread: alternates batch-writes of (cutoff, resonance)
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(s: *ParamState, done: *std.atomic.Value(bool)) void {
            const ids = [_]ParamID{ .filter_cutoff, .filter_resonance };
            for (0..10_000) |i| {
                const vals: [2]f64 = if (i % 2 == 0) .{ 20.0, 0.0 } else .{ 10000.0, 0.99 };
                s.set_param_batch(&ids, &vals);
            }
            done.store(true, .release);
        }
    }.run, .{ &state, &writer_done });

    // Reader: verify (cutoff, resonance) is always consistent pair
    var torn: bool = false;
    var reads: usize = 0;
    while (!writer_done.load(.acquire) or reads < 1000) : (reads += 1) {
        const snap = state.read_snapshot();
        const c = snap.values[@intFromEnum(ParamID.filter_cutoff)];
        const r = snap.values[@intFromEnum(ParamID.filter_resonance)];
        // Valid pairs: init defaults, (20, 0), (10000, 0.99)
        const init_pair = (c == 1000.0 and r == 0.0);
        const low_pair = (c == 20.0 and r == 0.0);
        const max_pair = (c == 10000.0 and r == 0.99);
        if (!init_pair and !low_pair and !max_pair) {
            torn = true;
            break;
        }
    }
    writer.join();
    try std.testing.expect(!torn);
    try std.testing.expect(reads > 0);
}

test "reset_to_defaults restores the init patch in one swap" {
    var state: ParamState = undefined;
    state.init();
    const defaults = ParamSnapshot.init_defaults();

    state.set_param(.osc1_warp1_mode, 7.0);
    state.set_param(.osc1_warp1_amount, 0.8);
    state.set_param(.osc1_uni_count, 8.0);
    state.set_param(.filter_cutoff, 123.0);
    const before = state.read_snapshot().version;

    state.reset_to_defaults();

    const snap = state.read_snapshot();
    try std.testing.expectEqual(before + 1, snap.version);
    for (snap.values, defaults.values) |value, default| {
        try std.testing.expectEqual(default, value);
    }
}

test "reset_to_defaults keeps working across repeated swaps" {
    var state: ParamState = undefined;
    state.init();
    const defaults = ParamSnapshot.init_defaults();
    for (0..10) |round| {
        state.set_param(.filter_cutoff, @floatFromInt(100 + round));
        _ = state.read_snapshot();
        state.reset_to_defaults();
        try std.testing.expectEqual(
            defaults.values[@intFromEnum(ParamID.filter_cutoff)],
            state.read_snapshot().values[@intFromEnum(ParamID.filter_cutoff)],
        );
    }
}

/// A value within the range of parameter `id`, another for every `n`.
fn another_value(id: usize, n: usize) f64 {
    const low = @max(RANGES[id][0], -1000.0);
    const high = @min(RANGES[id][1], 1000.0);
    const along = @as(f64, @floatFromInt(n)) * 0.6180339887498949;
    return low + (high - low) * (along - @floor(along));
}

test "every writer leaves the slot it publishes equal to all values written so far, though it brings up only what that slot is behind in (#537)" {
    var state: ParamState = undefined;
    state.init();
    var from: ParamState = undefined;
    from.init();
    var model: [PARAM_COUNT]f64 = state.read_snapshot().values;
    const defaults: [PARAM_COUNT]f64 = model;
    var prng = std.Random.DefaultPrng.init(0x537);
    const rnd = prng.random();
    var mask: [PARAM_WORDS]u64 = undefined;
    var mask_values: [PARAM_COUNT]f64 = undefined;
    var ids: [12]u16 = undefined;
    var named: [12]ParamID = undefined;
    var values: [12]f64 = undefined;
    for (0..6000) |round| {
        const base = round * 1024;
        // Reads now and then, so the free slot is now one, now another.
        if (rnd.boolean()) _ = state.read_snapshot();
        switch (rnd.uintLessThan(u8, 7)) {
            0 => {
                const id = rnd.uintLessThan(u16, PARAM_COUNT);
                model[id] = another_value(id, base);
                state.set_param(@enumFromInt(id), model[id]);
            },
            1 => {
                const n = 1 + rnd.uintLessThan(usize, ids.len);
                for (0..n) |k| {
                    named[k] = @enumFromInt(rnd.uintLessThan(u16, PARAM_COUNT));
                    values[k] = another_value(@intFromEnum(named[k]), base + k);
                    model[@intFromEnum(named[k])] = values[k];
                }
                state.set_param_batch(named[0..n], values[0..n]);
            },
            2 => {
                const n = 1 + rnd.uintLessThan(usize, ids.len);
                for (0..n) |k| {
                    ids[k] = rnd.uintLessThan(u16, PARAM_COUNT);
                    values[k] = another_value(ids[k], base + k);
                    model[ids[k]] = values[k];
                }
                try std.testing.expect(state.try_set_param_batch(ids[0..n], values[0..n]) != null);
            },
            3 => {
                // A whole word of the mask now and then: the path that copies a word.
                mask = [_]u64{0} ** PARAM_WORDS;
                if (rnd.uintLessThan(u8, 4) == 0) mask[rnd.uintLessThan(usize, PARAM_WORDS)] = std.math.maxInt(u64);
                for (0..1 + rnd.uintLessThan(usize, 20)) |_| {
                    const id = rnd.uintLessThan(usize, PARAM_COUNT);
                    mask[id / 64] |= @as(u64, 1) << @intCast(id % 64);
                }
                for (&mask_values, 0..) |*v, id| v.* = another_value(id, base + id);
                for (mask, 0..) |word, w| {
                    for (0..64) |b| {
                        if (word & (@as(u64, 1) << @intCast(b)) != 0) model[w * 64 + b] = mask_values[w * 64 + b];
                    }
                }
                try std.testing.expect(state.try_set_param_mask(&mask, &mask_values) != null);
            },
            4 => if (rnd.uintLessThan(u8, 8) == 0) {
                state.reset_to_defaults();
                model = defaults;
            },
            5 => if (rnd.uintLessThan(u8, 8) == 0) {
                for (&model, 0..) |*v, id| {
                    v.* = another_value(id, base + id);
                    from.set_param(@enumFromInt(@as(u16, @intCast(id))), v.*);
                }
                state.replace_with(&from);
            },
            else => {},
        }
        try std.testing.expectEqualSlices(f64, &model, &state.read_snapshot().values);
    }
}

test "the number of a parameter of a layer, and what has no number (WP-499)" {
    // Layer A's numbers are what they always were.
    try std.testing.expectEqual(Numbered{ .layer = 0, .id = .filter_cutoff }, numbered(31).?);
    try std.testing.expectEqual(Numbered{ .layer = 1, .id = .filter_cutoff }, numbered(1031).?);
    try std.testing.expectEqual(Numbered{ .layer = 3, .id = .fx_order }, numbered(3264).?);
    // A raw parameter of a layer: a slot of the matrix of layer C.
    try std.testing.expectEqual(@as(usize, 2), numbered(2000 + MOD_MATRIX_BASE).?.layer);
    try std.testing.expectEqual(@as(u32, 2031), number_of(2, .filter_cutoff));
    // Beyond the layers; the master volume, the EQ and the tempo under
    // another layer than A.
    try std.testing.expect(numbered(4031) == null);
    try std.testing.expect(numbered(1005) == null);
    try std.testing.expect(numbered(2000 + @intFromEnum(ParamID.eq_band_3_gain)) == null);
    try std.testing.expect(numbered(3126) == null);
    try std.testing.expect(numbered(5) != null);
    // The quality has two numbers: the host's 100 and the engine's own, on every layer.
    try std.testing.expectEqual(Numbered{ .layer = 0, .id = .quality_tier }, numbered(100).?);
    try std.testing.expectEqual(Numbered{ .layer = 2, .id = .quality_tier }, numbered(2195).?);
    try std.testing.expectEqual(@as(u32, 2100), host_number_of(2, .quality_tier));
    try std.testing.expectEqual(@as(u32, 2031), host_number_of(2, .filter_cutoff));
    // Layer A is on, B to D are off; otherwise their defaults are A's.
    try std.testing.expectEqual(@as(f64, 1.0), ParamSnapshot.init_defaults_of(0).values[@intFromEnum(ParamID.layer_on)]);
    for (1..LAYER_COUNT) |layer| {
        const b = ParamSnapshot.init_defaults_of(layer);
        const a = ParamSnapshot.init_defaults_of(0);
        try std.testing.expectEqual(@as(f64, 0.0), b.values[@intFromEnum(ParamID.layer_on)]);
        var differing: usize = 0;
        for (a.values, b.values) |x, y| differing += @intFromBool(x != y);
        try std.testing.expectEqual(@as(usize, 1), differing);
    }
}

test "a value from outside: every way in holds it within the parameter's range, and what is no number or no choice changes nothing" {
    var state: ParamState = undefined;
    state.init();
    for (std.enums.values(ParamID)) |id| {
        const s = spec(id);
        const at: u16 = @intFromEnum(id);
        const before = s.min + (s.max - s.min) * 0.5;
        for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), s.max + 1e9, s.min - 1e9, s.min, s.max }) |value| {
            const none = std.math.isNan(value) or (is_choice(id) and (value < s.min or value > s.max));
            const want = if (none) before else std.math.clamp(value, s.min, s.max);
            state.set_param(id, before);
            state.set_param(id, value);
            try std.testing.expectEqual(want, state.latest_value(at));
            state.set_param_batch(&.{id}, &.{before});
            state.set_param_batch(&.{id}, &.{value});
            try std.testing.expectEqual(want, state.latest_value(at));
            state.set_param(id, before);
            _ = state.try_set_param_batch(&.{at}, &.{value}) orelse return error.Held;
            try std.testing.expectEqual(want, state.latest_value(at));
        }
    }
    // The two kinds told apart, at one of each.
    state.set_param(.layer_output, 3.0);
    state.set_param(.layer_output, 99.0);
    try std.testing.expectEqual(@as(f64, 3.0), state.latest_value(@intFromEnum(ParamID.layer_output)));
    state.set_param(.osc1_uni_count, 99.0);
    try std.testing.expectEqual(@as(f64, 16.0), state.latest_value(@intFromEnum(ParamID.osc1_uni_count)));
    state.set_param(.layer_on, 0.0);
    state.set_param(.layer_on, 127.0);
    try std.testing.expectEqual(@as(f64, 1.0), state.latest_value(@intFromEnum(ParamID.layer_on)));
    // Without a name: nothing that is no number, the amount of a route as far as a control takes it.
    const amount: ParamID = @enumFromInt(MOD_MATRIX_BASE + 2);
    state.set_param(amount, std.math.inf(f64));
    try std.testing.expectEqual(@as(f64, 12.0), state.latest_value(MOD_MATRIX_BASE + 2));
    state.set_param(@enumFromInt(LFO_STEP_BASE), 0.25);
    state.set_param(@enumFromInt(LFO_STEP_BASE), std.math.nan(f64));
    try std.testing.expectEqual(@as(f64, 0.25), state.latest_value(LFO_STEP_BASE));
}
