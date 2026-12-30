const builtin = @import("builtin");
const std = @import("std");
const voice = @import("../dsp/voice.zig");
const vm = @import("../dsp/voice_manager.zig");
const param = @import("param.zig");
const scenes = @import("scenes.zig");
const fx_motion = @import("fx_motion.zig");
const clear_ahead = @import("clear_ahead.zig");
const driven_offset = @import("driven_offset.zig");
const filter_two = @import("filter_two.zig");
const dc_block = @import("../dsp/utilities/dc_block.zig");
const oscillator = @import("../dsp/oscillator.zig");
const warp = @import("../dsp/warp.zig");
const warp_edges = @import("../dsp/warp_edges.zig");
const unison_edges = @import("../dsp/unison_edges.zig");
const unison_run = @import("../dsp/unison_run.zig");
const cross_mod = @import("../dsp/cross_mod.zig");
const unison_mod = @import("../dsp/unison.zig");
const audio_in_mod = @import("audio_in.zig");
const input_pitch_mod = @import("input_pitch.zig");
comptime {
    if (audio_in_mod.BLOCK_SIZE != BLOCK_SIZE) @compileError("audio_in.BLOCK_SIZE is the engine's block");
}
const drift_mod = @import("../dsp/drift.zig");
const blep_mod = @import("../dsp/blep.zig");
const filter = @import("../dsp/filter.zig");
const ladder_mod = @import("../dsp/ladder.zig");
const ladder_queue = @import("ladder_queue.zig");
const audio_rate_mod = @import("audio_rate.zig");
const diode_mod = @import("../dsp/diode_filter.zig");
const formant_mod = @import("../dsp/formant_filter.zig");
const phaser_mod = @import("../dsp/phaser_filter.zig");
const comb_mod = @import("../dsp/comb_filter.zig");
const k35_mod = @import("../dsp/k35_filter.zig");
const sk_mod = @import("../dsp/sallen_key_filter.zig");
const envelope = @import("../dsp/envelope.zig");
const eq_mod = @import("../dsp/effects/eq.zig");
const dispersion_mod = @import("../dsp/utilities/dispersion.zig");
const eq_classic_mod = @import("../dsp/effects/eq_classic.zig");
const distortion = @import("../dsp/effects/distortion.zig");
const output_stage_mod = @import("../dsp/effects/output_stage.zig");
const reverb_fdn = @import("../dsp/effects/reverb_fdn.zig");
const delay_mod = @import("../dsp/effects/delay.zig");
const arp_mod = @import("../dsp/arpeggiator.zig");
const mseg_mod = @import("../dsp/mseg.zig");
const sequencer_mod = @import("../dsp/sequencer.zig");
const chord_mod = @import("../dsp/chord_memory.zig");
const mod_recorder = @import("mod_recorder.zig");
const osc_scope_mod = @import("osc_scope.zig");
const grain_scope_mod = @import("grain_scope.zig");
/// No voice for the scopes.
const NO_SCOPE_VOICE: usize = std.math.maxInt(usize);
const chorus_mod = @import("../dsp/effects/chorus.zig");
const stereo_mod = @import("../dsp/effects/stereo.zig");
const glide_mod = @import("../dsp/utilities/glide.zig");
const fx_phaser_mod = @import("../dsp/effects/phaser.zig");
const fx_formant_mod = @import("../dsp/effects/formant.zig");
const fx_vocoder_mod = @import("fx_vocoder.zig");
const lfo_mod = @import("../dsp/lfo.zig");
const chaos_mod = @import("../dsp/chaos.zig");
const env_follow_mod = @import("../dsp/env_follower.zig");
const mod_matrix_mod = @import("../dsp/mod_matrix.zig");
const param_smooth_mod = @import("param_smooth.zig");
const midi_learn_mod = @import("../io/midi_learn.zig");
const error_queue_mod = @import("../platform/error_queue.zig");
const zero_pages = @import("../platform/zero_pages.zig");
const wavetable_mod = @import("../dsp/engines/wavetable.zig");
const optimal_transport = @import("optimal_transport.zig");
const wavetable_builder = @import("wavetable_builder.zig");
const genome_mod = @import("genome.zig");
const fm_mod = @import("../dsp/engines/fm_engine.zig");
pub const sample_paths_mod = @import("sample_paths.zig");
const sample_slots = @import("sample_slots.zig");
const block_engines = @import("block_engines.zig");
const live_recorder = @import("live_recorder.zig");
const unison_sync = @import("unison_sync.zig");
const SpectralRuntimeState = block_engines.SpectralRuntimeState;
const granular_mod = @import("../dsp/engines/granular.zig");
const spectral_mod = @import("../dsp/engines/spectral.zig");
const physical_engine_mod = @import("../dsp/engines/physical.zig");
const formant_engine_mod = @import("../dsp/engines/formant_engine.zig");
const noise_mod = @import("../dsp/osc_sine_noise.zig");
const sub_mod = @import("../dsp/sub_harmonics.zig");
const oversampling = @import("../dsp/utilities/oversampling.zig");
const denormals = @import("../dsp/denormals.zig");
const quality_mod = @import("../dsp/quality.zig");
const voice_mod_mod = @import("voice_mod.zig");
const env_key_follow = @import("env_key_follow.zig");
const mono_mod = @import("mono.zig");
const note_route = @import("note_route.zig");
const mod_shapes_mod = @import("mod_shapes.zig");
const microtuning = @import("microtuning.zig");
const master_eq = @import("master_eq.zig");
const seq_patterns_mod = @import("seq_patterns.zig");
const step_seq = @import("step_seq.zig");
const mpe_mod = @import("mpe.zig");
const filter_track = @import("../dsp/filter_track.zig");

// ── Engine.process Core (WP-020) ──────────────────────────────────────
// Central audio engine: Voice loop with Osc→Filter→Envelope→Mix.
// MVCC snapshot at block start, filter coefficients once per block.
// ZERO heap in process(). No malloc/mutex/println/sleep.
//
// Usage:
//   var eng = try Engine.create(allocator, 44100);
//   defer eng.destroy(allocator);
//   eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
//   eng.process(out_l, out_r, 128);

pub const BLOCK_SIZE: usize = 128;
pub const OUTPUT_BUS_COUNT: usize = 9;

inline fn clamp_bus_target(bus_target: usize) u4 {
    return @intCast(@min(bus_target, OUTPUT_BUS_COUNT - 1));
}

inline fn clamp_layer_index(layer_idx: usize) usize {
    return @min(layer_idx, voice.MAX_LAYERS - 1);
}

pub const FM_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_FM);
pub const WT_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_WAVETABLE);
pub const GRANULAR_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_GRANULAR);
pub const SPECTRAL_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_SPECTRAL);
pub const PHYSICAL_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_PHYSICAL);
const PD_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_PHASE_DISTORTION);
pub const FORMANT_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_FORMANT);
const SAMPLE_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_SAMPLE);
const NEURAL_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_NEURAL);
const GENETIC_ENGINE_PARAM_VALUE: f32 = @floatFromInt(param.OSC_ENGINE_GENETIC);
const PD_ENGINE_DISTORTION: f32 = 0.65;
/// A sine with its phase bent keeps a sine's RMS, 1/sqrt(2): brought to the
/// saw's, 1/sqrt(3), as every engine stands (#44; fm_engine.OUTPUT_LEVEL).
const PD_ENGINE_LEVEL: f32 = 0.81649658;
/// The blend in which the way through the wavetable changes.
const WT_ALONG_GLIDE_S: f32 = 0.005;
/// The blend from one wavetable to another (factory and the user's, or the
/// user's rebuilt from changed key frames).
const WT_SWAP_S: f32 = 0.010;
/// The glide of the pitch wheel and the modulation wheel: a wheel sends
/// steps, often 128 over its whole way (3 cents each at two semitones).
const WHEEL_GLIDE_S: f32 = 0.005;

inline fn matches_engine_value(raw_value: f32, target: f32) bool {
    return raw_value >= target - 0.5 and raw_value < target + 0.5;
}

inline fn read_pd_sample(phase: f32) f32 {
    const warped = warp.apply_phase_warp(.phase_dist, phase, PD_ENGINE_DISTORTION);
    // The sine's polynomial, as the basic sine reads it, not libm's sin a
    // sample.
    return PD_ENGINE_LEVEL * oscillator.sine_of_phase(warped + 0.25);
}

/// White or colored noise for one block, advancing the PRNG state in `state`.
/// The frequency of key `note` in the engine's tuning (the key the noise's low-pass follows).
fn note_hz_of(keys: *const microtuning.KeyTable, note: anytype) f64 {
    return keys.key_hz64(@intCast(note & 0x7F));
}

inline fn render_noise_block(
    state: *f32,
    pink: *noise_mod.PinkState,
    brown: *noise_mod.BrownState,
    color: u8,
    sample_rate: f32,
    out: []f32,
) void {
    if (color > 0) {
        noise_mod.noise_block_color_n(state, pink, brown, color, sample_rate, out);
    } else {
        noise_mod.noise_block_n(state, out);
    }
}

inline fn read_voice_sample(
    is_wt: bool,
    is_pd: bool,
    wave_type: oscillator.WaveType,
    mip_level: usize,
    phase: f32,
    phase_inc: f32,
    wt_engine: *const wavetable_mod.WavetableEngine,
    wt_frame_pos: f32,
    wt_along: f32,
    wt_before: ?*const wavetable_mod.WavetableEngine,
    wt_swap: f32,
) f32 {
    if (is_wt) {
        const now = wt_engine.lookup_sample(phase, phase_inc, wt_frame_pos, wt_along);
        if (wt_swap >= 1.0) return now;
        // On the way from one table to another: both are read.
        const before = (wt_before orelse return now).lookup_sample(phase, phase_inc, wt_frame_pos, wt_along);
        return @mulAdd(f32, now - before, wt_swap, before);
    }
    if (is_pd) return read_pd_sample(phase);
    return oscillator.read_sample(wave_type, mip_level, phase);
}

pub const MIDI_SYSTEM_RESET: u8 = 0xFF;
/// After MIDI_SYSTEM_RESET: reset only the chance of the notes (reset_chance).
pub const CHANCE_ONLY: u8 = 1;

/// Unit phasor advanced by a fixed angle per sample.
const SeedPhasor = struct {
    sin: f64,
    cos: f64,
    step_sin: f64,
    step_cos: f64,

    fn init(step: f64, offset: f64) SeedPhasor {
        return .{ .sin = @sin(offset), .cos = @cos(offset), .step_sin = @sin(step), .step_cos = @cos(step) };
    }

    inline fn advance(self: *SeedPhasor) void {
        const next_sin = self.sin * self.step_cos + self.cos * self.step_sin;
        self.cos = self.cos * self.step_cos - self.sin * self.step_sin;
        self.sin = next_sin;
    }
};

// Modulation matrix sources: LFO1(0), LFO2(1), Chaos(2), EnvFollow(3),
// Velocity(4), Aftertouch(5), the eight macros (6 to 13).
const MOD_SOURCE_CHAOS_BIT: u16 = 1 << 2;
const MOD_SOURCE_ENV_FOLLOW_BIT: u16 = 1 << 3;
const MOD_SOURCE_MACRO_FIRST: usize = 6;
/// The level of a voice. An oscillator at full level, struck at full
/// velocity and standing in the middle, comes out a quarter of full scale:
/// 12 dB of room (#444). The equal-power pan of the
/// middle takes 3 dB of that, this gain the other 9.
///
/// It used to come out 3 dB below full scale, and everything more than one
/// plain voice ran into the output stage: two oscillators, a resonance, a
/// chord. To hide that, the gain of every voice was turned down by the
/// number of voices sounding (11.5 dB with eight): a held note got quieter
/// whenever another one was played.
pub const VOICE_GAIN: f32 = 0.35355339; // 1 / (2 * sqrt(2))
/// The master volume goes this far above unity (12 dB): the room a voice
/// leaves can be taken back where the whole sound is known.
pub const MASTER_VOLUME_MAX: f32 = 4.0;
/// The highest level of a layer (layer_level; 1 is as it is).
pub const LAYER_LEVEL_MAX: f32 = 2.0;
/// The level the effects work at. Inside the FX chain a voice at full
/// velocity stands where it always stood, 3 dB below the chain's full
/// scale: what depends on level there (distortion, the delay's tape and
/// ducking) is tuned to that and keeps its response. The chain's output is
/// brought back to the level of the voices.
pub const FX_REFERENCE_GAIN: f32 = 1.0 / VOICE_GAIN;

/// The oscillator mixer. Its levels are plain gains for as long as, taken
/// together, they carry no more power than one oscillator at full level;
/// beyond that the mix is held at that power. Adding an oscillator at full
/// level then makes a voice fuller, not louder, and a voice keeps the room
/// it has whatever is switched on.
///
/// (The mix was turned down in steps by the number of oscillators with a
/// level above a thousandth: 1, 0.84, 0.70, and 0.60 with the sub. A level
/// knob coming up from nothing dropped the whole voice by 1.5 dB.)
pub fn mixer_gain(levels: [4]f32) f32 {
    var power: f32 = 0.0;
    for (levels) |level| {
        const held = if (level == level) std.math.clamp(level, 0.0, 1.0) else 0.0;
        power += held * held;
    }
    return if (power > 1.0) 1.0 / @sqrt(power) else 1.0;
}

/// The effects of the stereo master whose order can be set.
/// The vocoder has the smallest number (WP-451): the orders 0..5039 of the
/// count over eight are those with it first and the other seven as they
/// were counted over seven, so every fx_order written before stays valid.
pub const FxKind = enum(u8) { vocoder = 0, distortion = 1, formant = 2, phaser = 3, chorus = 4, delay = 5, reverb = 6, width = 7 };
pub const FX_COUNT: usize = 8;
/// The order they had while it was fixed.
pub const FX_ORDER_DEFAULT = [FX_COUNT]FxKind{ .vocoder, .distortion, .formant, .phaser, .chorus, .delay, .reverb, .width };
/// The orders eight effects can stand in. The parameter fx_order is the
/// number of one of them, counted as a dictionary would list them: 0 is the
/// order they had while it was fixed, 1 has the last two changed round,
/// 40319 is the chain backwards. One number, so that an order is always
/// whole: eight parameters that arrive one by one name no order on the way,
/// and what the engine plays and what its parameters say can come apart.
pub const FX_ORDERS: usize = 40320;
/// How long each of the four fades of a change of the order takes: the
/// bus out, what goes into the effects that remember out, and both back.
const FX_SWITCH_FADE_S: f32 = 0.005;
/// Below this peak nothing reaches an effect (-120 dBFS).
const FX_NOTHING: f32 = 1e-6;
/// A change of the order under sound, step by step: the bus fades out
/// (out), then what goes into the effects that remember (duck). The
/// effects change places between two blocks (swap). What goes into them
/// comes back (unduck), then the bus (in).
pub const FxSwitch = enum(u8) { none = 0, out, duck, swap, unduck, in };

/// The highest level in a block.
fn block_peak(samples: []const f32) f32 {
    var peak: f32 = 0.0;
    for (samples) |sample| peak = @max(peak, @abs(sample));
    return peak;
}

/// The order with the number `index` (see FX_ORDERS).
pub fn fx_order_of(index: usize) [FX_COUNT]FxKind {
    var left = [FX_COUNT]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var order: [FX_COUNT]FxKind = undefined;
    var rest = index % FX_ORDERS;
    var orders_of_the_rest: usize = FX_ORDERS;
    for (0..FX_COUNT) |place| {
        const still_left = FX_COUNT - place;
        orders_of_the_rest /= still_left;
        const pick = rest / orders_of_the_rest;
        rest %= orders_of_the_rest;
        order[place] = @enumFromInt(left[pick]);
        for (pick..still_left - 1) |i| left[i] = left[i + 1];
    }
    return order;
}

/// The number of an order (see FX_ORDERS).
pub fn fx_order_index(order: [FX_COUNT]FxKind) usize {
    var index: usize = 0;
    var orders_of_the_rest: usize = FX_ORDERS;
    for (order, 0..) |kind, place| {
        orders_of_the_rest /= FX_COUNT - place;
        var smaller: usize = 0;
        for (order[place + 1 ..]) |later| {
            if (@intFromEnum(later) < @intFromEnum(kind)) smaller += 1;
        }
        index += smaller * orders_of_the_rest;
    }
    return index;
}

/// The tempo the engine runs with, in beats a minute.
const TEMPO_MIN: f32 = 20.0;
const TEMPO_MAX: f32 = 300.0;
const MOD_SOURCE_MACRO_COUNT: usize = 8;
const MOD_SOURCE_MOD_WHEEL: usize = MOD_SOURCE_MACRO_FIRST + MOD_SOURCE_MACRO_COUNT;
/// The last source: after the wheel the voices' own (voice_mod.zig, #541):
/// 15 the mod envelope, 16 slide, 17 the key, 18 a random value of each note.
const MOD_SOURCE_LAST: f32 = @floatFromInt(voice_mod_mod.SOURCE_LAST);
/// Target of the matrix: the frame position of the wavetable.
const MOD_TARGET_WT_FRAME: usize = 5;
/// The filter's morph (the SVF's LP to HP, the comb's damping, the formant
/// filter's vowel), 1 of a slot's amount the whole range (WP-513).
const MOD_TARGET_MORPH: usize = 6;

/// One bit per modulation source that an active matrix slot reads.
fn mod_sources_in_use(snap: anytype) u16 {
    var used: u16 = 0;
    for (0..param.MOD_MATRIX_SLOT_COUNT) |slot_i| {
        const base = param.MOD_MATRIX_BASE + slot_i * param.MOD_MATRIX_SLOT_STRIDE;
        const amt: f32 = @floatCast(snap.values[base + 2]);
        if (@abs(amt) > 0.001) {
            const src: u5 = @intFromFloat(@max(0.0, @min(MOD_SOURCE_LAST, @as(f32, @floatCast(snap.values[base])))));
            if (src < 16) used |= @as(u16, 1) << @intCast(src);
        }
    }
    return used;
}

/// Deterministic source material for the granular and spectral engines:
/// three partials (110 / 220 / 329.63 Hz) with a slow amplitude drift.
/// Rotating phasors replace four sin() calls per sample; with them, seeding
/// the 262144 samples was the bulk of Engine.create.
pub fn seed_granular_source(buf: *[granular_mod.SOURCE_SIZE]f32, sample_rate: f32) void {
    const two_pi: f64 = 2.0 * std.math.pi;
    // Whole turns of each partial in the material, which is played round and
    // round: its end goes on into its start. With 110, 220 and 329.63 Hz as
    // they are it stepped by 0.86 there, a click every 5.9 s of a held note.
    // The nearest are within 1 cent at 44.1 and 48 kHz and 2.2 at 192.
    const size: f64 = granular_mod.SOURCE_SIZE;
    const turns_a = @round(110.0 * size / sample_rate);
    const turns_c = @round(329.63 * size / sample_rate);
    var partial_a = SeedPhasor.init(two_pi * turns_a / size, 0.0);
    var partial_b = SeedPhasor.init(two_pi * 2.0 * turns_a / size, 0.37);
    var partial_c = SeedPhasor.init(two_pi * turns_c / size, 1.11);
    var drift_osc = SeedPhasor.init(two_pi / 4096.0, 0.0);

    for (buf) |*out| {
        const drift = 0.85 + 0.15 * drift_osc.sin;
        const sample = 0.55 * partial_a.sin + 0.30 * partial_b.sin + 0.15 * partial_c.sin;
        out.* = @floatCast(std.math.clamp(sample * drift, -1.0, 1.0));
        partial_a.advance();
        partial_b.advance();
        partial_c.advance();
        drift_osc.advance();
    }
}

inline fn is_warp_slot_active(slot: voice.WarpSlotState) bool {
    return slot.amount > 1e-6 and (slot.phase_mode != 0 or slot.wave_mode != 0);
}

/// The warp parameters of the three oscillators, two slots each.
const WARP_MODE_PARAMS = [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]param.ParamID{
    .{ .osc1_warp1_mode, .osc1_warp2_mode },
    .{ .osc2_warp1_mode, .osc2_warp2_mode },
    .{ .osc3_warp1_mode, .osc3_warp2_mode },
};
/// The amounts glide as the filter's values do: read once a block they
/// stepped, and a fold on the move (five folds at the top) clicked at every
/// block (oscillators suite, O30-MotionWarp).
const WARP_AMOUNT_PARAMS = [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]param.ParamID{
    .{ .osc1_warp1_amount, .osc1_warp2_amount },
    .{ .osc2_warp1_amount, .osc2_warp2_amount },
    .{ .osc3_warp1_amount, .osc3_warp2_amount },
};

inline fn decode_warp_slot(mode_raw: f32, amount_raw: f32) voice.WarpSlotState {
    const mode_int: u4 = @intFromFloat(@max(0.0, @min(9.0, mode_raw)));
    const wave_mode: u4 = if (mode_int >= 7) mode_int - 6 else 0;
    const amount = std.math.clamp(amount_raw, 0.0, 1.0);
    const c = warp.wave_coeffs(@enumFromInt(wave_mode), amount);
    return .{
        .phase_mode = if (mode_int <= 6) mode_int else 0,
        .wave_mode = wave_mode,
        .amount = amount,
        .wave_gain = c.gain,
        .wave_norm = c.norm,
    };
}

inline fn apply_phase_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState, phase: f32) f32 {
    var out = phase;
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        const mode: warp.PhaseWarpMode = @enumFromInt(slot.phase_mode);
        if (mode != .none and slot.amount > 1e-6) {
            out = warp.apply_phase_warp(mode, out, slot.amount);
        }
    }
    return out;
}

/// Whether a slot moves the phase: hard sync computes a naive saw or square
/// only where the phase runs straight (#530).
inline fn phase_warped(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) bool {
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const mode: warp.PhaseWarpMode = @enumFromInt(slots[slot_idx].phase_mode);
        if (mode != .none and slots[slot_idx].amount > 1e-6) return true;
    }
    return false;
}

/// Hard sync with a naive slave and a minimum-phase step at every jump
/// (#530): a saw or square of the basic oscillator, its phase straight and
/// not modulated by OSC1. A wavetable, phase distortion, triangle or sine
/// keeps the table read and reset into.
inline fn naive_sync(sync: bool, is_wt: bool, is_pd: bool, wave: oscillator.WaveType, slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState, xmod: cross_mod.Mode) bool {
    return sync and !is_wt and !is_pd and oscillator.sync_wave_of(wave) != null and xmod != .pm and !phase_warped(slots);
}

inline fn apply_wave_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState, sample: f32) f32 {
    var out = sample;
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        const mode: warp.WaveWarpMode = @enumFromInt(slot.wave_mode);
        if (mode != .none and slot.amount > 1e-6) {
            out = warp.apply_wave_warp_with(mode, out, .{ .gain = slot.wave_gain, .norm = slot.wave_norm });
        }
    }
    return out;
}

inline fn any_phase_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) bool {
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        if (slot.amount > 1e-6 and slot.phase_mode != 0) return true;
    }
    return false;
}

/// What each voice of a unison takes from its block (#544): worked out once
/// per block, not per sample and voice.
const UnisonBlock = struct {
    /// The detune as a ratio of the phase increment.
    ratio: [voice.MAX_UNISON]f32 = undefined,
    /// The mip level of its table at that increment.
    mip: [voice.MAX_UNISON]usize = undefined,
    /// Level, gain and equal-power pan of the voice, left and right.
    left: [voice.MAX_UNISON]f32 = undefined,
    right: [voice.MAX_UNISON]f32 = undefined,
    /// Over all voices: the oversampled warp of oscillator 1 goes left and
    /// right as the voices do on average.
    sum_left: f32 = 0.0,
    sum_right: f32 = 0.0,
    sum_gain: f32 = 0.0,

    fn of(config: anytype, n: usize, inc: f32, level: f32, pan: f32) UnisonBlock {
        var self: UnisonBlock = .{};
        // A single voice takes the path without unison, which reads none of
        // this: nothing to work out (it cost a voice 2 to 3 % of its block).
        if (n <= 1) return self;
        for (0..n) |u| {
            const uv = config.get_voice(u);
            self.ratio[u] = std.math.exp2(uv.detune_offset / 12.0);
            self.mip[u] = oscillator.select_mip_level(inc * self.ratio[u]);
            const theta = (std.math.clamp(pan + uv.pan, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
            self.left[u] = level * uv.gain * @cos(theta);
            self.right[u] = level * uv.gain * @sin(theta);
            self.sum_left += self.left[u];
            self.sum_right += self.right[u];
            self.sum_gain += uv.gain;
        }
        return self;
    }
};

/// The DC blocker of a modulated oscillator 2 or 3 at the start of a block:
/// its input and output before, as one signal or as two sides.
inline fn change_sides(now: bool, sides: *bool, gains: [2]f32, left: [2]*f32, right: [2]*f32) void {
    if (now == sides.*) return;
    sides.* = now;
    for (left, right) |l, r| {
        if (now) {
            l.*, r.* = dc_block.divided(l.*, gains);
        } else {
            l.* = dc_block.joined(.{ l.*, r.* }, gains);
        }
    }
}

/// Lanes of the unison kernel: eight voices in one AVX2 register (#544).
const UNI_LANES = 8;
const UniV = @Vector(UNI_LANES, f32);
/// Room for the side voices of a unison (up to 15) in whole vectors.
const UNI_SIDE_ROOM = 2 * UNI_LANES;

/// What the side voices of a unison give for one sample.
const SideSums = struct {
    /// The heard wave (warped, or unwarped for the oversampled pass) by gain, left, right.
    gain: f32,
    left: f32,
    right: f32,
    /// Unwarped and warped by gain.
    raw: f32,
    warped: f32,
};

/// The side voices of a unison (1 to n - 1), eight at a time (#544): their
/// phases for the block and what each takes from it. They went one by one
/// through the warps and the tables, most of the time of a big unison.
const UnisonSides = struct {
    phase: [UNI_SIDE_ROOM]f32 align(32) = .{0.0} ** UNI_SIDE_ROOM,
    inc: [UNI_SIDE_ROOM]f32 align(32) = .{0.0} ** UNI_SIDE_ROOM,
    // Zero in the lanes beyond the last voice: they add nothing.
    gain: [UNI_SIDE_ROOM]f32 align(32) = .{0.0} ** UNI_SIDE_ROOM,
    left: [UNI_SIDE_ROOM]f32 align(32) = .{0.0} ** UNI_SIDE_ROOM,
    right: [UNI_SIDE_ROOM]f32 align(32) = .{0.0} ** UNI_SIDE_ROOM,
    mip: [UNI_SIDE_ROOM]usize = .{0} ** UNI_SIDE_ROOM,
    count: usize = 0,
    vectors: usize = 0,

    fn of(block: *const UnisonBlock, config: anytype, n: usize, base_inc: f32, phases: *const [voice.MAX_UNISON]f32) UnisonSides {
        var self: UnisonSides = .{};
        if (n <= 1) return self;
        self.count = n - 1;
        self.vectors = (self.count + UNI_LANES - 1) / UNI_LANES;
        for (1..n) |u| {
            const k = u - 1;
            const uv = config.get_voice(u);
            self.phase[k] = phases[u];
            self.inc[k] = base_inc * block.ratio[u];
            self.gain[k] = uv.gain;
            self.left[k] = block.left[u];
            self.right[k] = block.right[u];
            self.mip[k] = block.mip[u];
        }
        return self;
    }

    /// The phases back where the voices keep them, after the block.
    fn store(self: *const UnisonSides, phases: *[voice.MAX_UNISON]f32) void {
        for (0..self.count) |k| phases[k + 1] = self.phase[k];
    }

    /// One sample: the voices read through the warps of `slots`, their
    /// phases moved on by `ramp` (the pitch of the sample). `pm` is added
    /// to the read phase (phase modulation by oscillator 1), `ring` scales
    /// the warped wave (ring and amplitude modulation). With `heard_raw`
    /// the heard wave is the unwarped one (the oversampled pass warps it).
    /// `edged`, where given, is what the warp path of each side voice makes
    /// of this sample, of which they take `edged_weight` (#530): the warped
    /// table blended to it by that much; the unwarped wave the same way, the
    /// oversampled pass is off then.
    inline fn step(
        self: *UnisonSides,
        wave: oscillator.WaveType,
        slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState,
        ramp: f32,
        comptime with_pm: bool,
        pm: f32,
        ring: f32,
        heard_raw: bool,
        edged: ?*const [unison_edges.ROOM]f32,
        edged_weight: f32,
    ) SideSums {
        const zero: UniV = @splat(0.0);
        var gain_sum = zero;
        var left_sum = zero;
        var right_sum = zero;
        var raw_sum = zero;
        var warped_sum = zero;
        var v: usize = 0;
        while (v < self.vectors) : (v += 1) {
            const at = v * UNI_LANES;
            const p: UniV = self.phase[at..][0..UNI_LANES].*;
            var raw: UniV = undefined;
            var wave_warped: UniV = undefined;
            if (edged != null and edged_weight >= 1.0) {
                // Wholly on the warp path (#530): no table read.
                raw = edged.?[at..][0..UNI_LANES].*;
                wave_warped = raw;
            } else {
                var look = p;
                if (with_pm) {
                    look = look + @as(UniV, @splat(pm));
                    look = look - @floor(look);
                }
                const warped_phase = apply_phase_warp_slots_v(slots, look);
                raw = oscillator.read_sample_v(UNI_LANES, wave, self.mip[at..][0..UNI_LANES], warped_phase);
                wave_warped = apply_wave_warp_slots_v(slots, raw);
                if (edged) |e| {
                    const w: UniV = @splat(edged_weight);
                    const path: UniV = e[at..][0..UNI_LANES].*;
                    wave_warped += w * (path - wave_warped);
                    raw += w * (path - raw);
                }
            }
            const warped = wave_warped * @as(UniV, @splat(ring));
            const heard = if (heard_raw) raw else warped;
            const g: UniV = self.gain[at..][0..UNI_LANES].*;
            gain_sum += heard * g;
            left_sum += heard * @as(UniV, self.left[at..][0..UNI_LANES].*);
            right_sum += heard * @as(UniV, self.right[at..][0..UNI_LANES].*);
            raw_sum += raw * g;
            warped_sum += warped * g;
            const next = p + @as(UniV, self.inc[at..][0..UNI_LANES].*) * @as(UniV, @splat(ramp));
            self.phase[at..][0..UNI_LANES].* = oscillator.in_cycle_v(UNI_LANES, next);
        }
        return .{
            .gain = @reduce(.Add, gain_sum),
            .left = @reduce(.Add, left_sum),
            .right = @reduce(.Add, right_sum),
            .raw = @reduce(.Add, raw_sum),
            .warped = @reduce(.Add, warped_sum),
        };
    }
};

inline fn apply_phase_warp_slots_v(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState, phase: UniV) UniV {
    var out = phase;
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        const mode: warp.PhaseWarpMode = @enumFromInt(slot.phase_mode);
        if (mode != .none and slot.amount > 1e-6) {
            out = warp.apply_phase_warp_v(UNI_LANES, mode, out, slot.amount);
        }
    }
    return out;
}

inline fn apply_wave_warp_slots_v(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState, sample: UniV) UniV {
    var out = sample;
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        const mode: warp.WaveWarpMode = @enumFromInt(slot.wave_mode);
        if (mode != .none and slot.amount > 1e-6) {
            out = warp.apply_wave_warp_with_v(UNI_LANES, mode, out, .{ .gain = slot.wave_gain, .norm = slot.wave_norm });
        }
    }
    return out;
}

/// How a note has sounded so far (voice_width).
const VoiceWidth = enum(u8) { new, middle, sides };

/// What a voice at High or Ultra keeps between its blocks so that oscillator
/// 1, warped at twice or four times the rate, is heard with the rest (#545).
const OsAlign = struct {
    /// The last samples of the mix of the oscillators that went into the
    /// delay, left and right.
    mix_l: [MIX_TAIL]f32,
    mix_r: [MIX_TAIL]f32,
    /// The last samples of oscillator 1 before its warp: the past the
    /// oversampler takes up when it starts, and the part the warped one
    /// replaces.
    dry: [DRY_TAIL]f32,
    /// The DC guard of the mix for what the warp adds (the guard is linear,
    /// so it may run on that part alone).
    dc_x: f32,
    dc_y: f32,
    /// How oscillator 1 went into the mix while the oversampled path ran,
    /// for its last block (see align_oscillators).
    gain_l: f32,
    gain_r: f32,
    /// The DC guard of the last block: the first `latency` samples of a
    /// block are its samples.
    dc_guard: bool,
    /// The warps at the high rate: `warp_now`, and `warp_before` for the
    /// first `before_left` samples there, which stand for input from before
    /// the block in which the warp changed.
    warp_before: [voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    warp_now: [voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    before_left: usize,
    /// The warps of the last input samples, oldest first. While an amount
    /// glides each sample at the high rate takes the warp of the input it
    /// stands for, up to a latency of the upsampler before the block.
    warp_tail: [WARP_TAIL][voice.WARP_SLOT_COUNT]voice.WarpSlotState,

    /// Input samples the upsampler reaches back (69 samples at 4x).
    const WARP_TAIL = (oversampling.UP_LATENCY_4X + 3) / 4;

    const MIX_TAIL = oversampling.LATENCY_4X;
    const DRY_TAIL = oversampling.PRIME_LEN;

    fn start(self: *OsAlign) void {
        @memset(&self.mix_l, 0.0);
        @memset(&self.mix_r, 0.0);
        @memset(&self.dry, 0.0);
        self.dc_x = 0.0;
        self.dc_y = 0.0;
        self.gain_l = 0.0;
        self.gain_r = 0.0;
        self.dc_guard = false;
        self.warp_before = .{voice.WarpSlotState{}} ** voice.WARP_SLOT_COUNT;
        self.warp_now = .{voice.WarpSlotState{}} ** voice.WARP_SLOT_COUNT;
        self.before_left = 0;
        self.warp_tail = .{.{voice.WarpSlotState{}} ** voice.WARP_SLOT_COUNT} ** WARP_TAIL;
    }

    /// The tail after a block of `n` inputs that followed `ramp`.
    fn push_tail_ramp(self: *OsAlign, n: usize, ramp: *const [BLOCK_SIZE][voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState) void {
        var next: [WARP_TAIL][voice.WARP_SLOT_COUNT]voice.WarpSlotState = undefined;
        for (&next, 0..) |*slot, k| {
            // Input k of the new tail is input n - WARP_TAIL + k of the block.
            slot.* = if (n + k >= WARP_TAIL) ramp[n + k - WARP_TAIL][0] else self.warp_tail[n + k];
        }
        self.warp_tail = next;
    }

    /// The tail after a block of `n` inputs that all had `slots`.
    fn push_tail_slots(self: *OsAlign, n: usize, slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) void {
        if (n >= WARP_TAIL) {
            self.warp_tail = .{slots} ** WARP_TAIL;
            return;
        }
        std.mem.copyForwards([voice.WARP_SLOT_COUNT]voice.WarpSlotState, self.warp_tail[0 .. WARP_TAIL - n], self.warp_tail[n..]);
        @memset(self.warp_tail[WARP_TAIL - n ..], slots);
    }
};

/// The latency of a note at a quality (see Engine.os_latency).
pub fn os_latency_of(tier: quality_mod.QualityTier) u8 {
    return switch (tier) {
        .eco => 0,
        .high => oversampling.LATENCY_2X,
        .ultra => oversampling.LATENCY_4X,
    };
}

inline fn any_wave_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) bool {
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        if (slot.amount > 1e-6 and slot.wave_mode != 0) return true;
    }
    return false;
}

/// Whether any slot warps, the phase or the wave.
inline fn any_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) bool {
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        if (is_warp_slot_active(slots[slot_idx])) return true;
    }
    return false;
}

inline fn any_pwm_warp_slots(slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState) bool {
    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
        const slot = slots[slot_idx];
        if (slot.amount > 1e-6 and slot.phase_mode == @intFromEnum(warp.PhaseWarpMode.pwm)) return true;
    }
    return false;
}

/// The sound the granular and spectral engines of a layer play back when
/// they are fed from the instrument itself: the layer behind its effects, in
/// front of its level, its place and the master, at the level of the FX
/// chain (until WP-499 the stereo master behind the EQ). There a voice
/// stands where the material these engines start with stands. (It was taken
/// behind the volume: a turn of the volume changed what they played, and
/// with a voice at its level of today it came back 9 dB lower.)
fn capture_live_source(part: *Part, sample_rate: f32, left: []const f32, right: []const f32) void {
    if (part.live_recorder.take(&part.live_source, &part.live_write_pos, sample_rate, left, right)) part.live_wrapped = true;
}

/// The gear of a voice: state that only some patches use (the comb and the
/// formant filter, the engines behind the oscillators, the oversampler),
/// one bit each.
///
/// A piece of gear is built when a voice first needs it, and put back into
/// its start state when a note first uses it. Before, all of it was built
/// with the engine and reset for every note, whatever the patch: a quarter
/// of a megabyte of writes per note start, most of it for the spectral
/// engines of a patch that has none.
const Gear = struct {
    const comb: u16 = 1 << 0;
    const formant_filter: u16 = 1 << 1;
    const fm: u16 = 1 << 2;
    const oversampler: u16 = 1 << 3;
    // One bit per oscillator from here on.
    const granular: u16 = 1 << 4;
    const grains: u16 = granular * 0b111;
    const spectral: u16 = 1 << 7;
    /// These two are new objects for every note; the pieces below them are
    /// built once and reset.
    const physical: u16 = 1 << 10;
    const formant_engine: u16 = 1 << 13;
    const count = 16;

    const Kind = enum { granular, spectral, physical, formant_engine };

    fn kind(bit: u16) Kind {
        return @enumFromInt((@as(usize, @ctz(bit)) - 4) / voice.OSC_COUNT);
    }

    fn oscillator(bit: u16) usize {
        return (@as(usize, @ctz(bit)) - 4) % voice.OSC_COUNT;
    }

    comptime {
        std.debug.assert(voice.OSC_COUNT == 3);
    }
};

/// Time over which `filter_bypass` fades the filters out of and into the signal.
const FILTER_FADE_S: f32 = 0.008;
/// The stereo width moves by 1 (from unity to mono, say) in no less than this.
const STEREO_WIDTH_GLIDE_S: f32 = 0.008;
/// Time constant of each of the two lowpasses the mix of an effect goes
/// through, and how often they are stepped.
const MIX_SMOOTH_S: f32 = 0.004;
const MIX_CONTROL_PERIOD: u32 = 16;
/// The same for the master gain: down fast, so that voices coming in are
/// made room for before their attack is up (nine tenths after 4 ms), up
/// more slowly, so that a voice ending does not pump the rest (20 ms).
const GAIN_DOWN_S: f32 = 0.001;
const GAIN_UP_S: f32 = 0.005;
/// The mix of an effect, on its way to where its control is: behind two
/// lowpasses in a row (utilities/glide.zig says why two), stepped every
/// MIX_CONTROL_PERIOD samples and in a straight line in between. Reverb
/// and delay read their mix once a block and used it as it came: every
/// move of the knob was a step in the dry signal. (The distortion has its
/// own glides, for all its controls: dsp/effects/distortion.zig.)
const MixGlide = struct {
    target: f32 = 0.0,
    /// The two lowpasses and the straight line between their steps:
    /// glide.Line, as the distortion's controls (it stood written
    /// out here a second time).
    line: glide_mod.Line(f32, MIX_CONTROL_PERIOD) = .{},
    countdown: u32 = 0,

    /// Be at `value` at once: nothing sounds that could step.
    fn put(self: *MixGlide, value: f32) void {
        self.* = .{ .target = value };
        self.line.put(value);
    }

    /// True while the effect is in the signal or on its way in or out.
    fn active(self: *const MixGlide) bool {
        return self.active_off(0.0);
    }

    /// True while it is anywhere but resting at `value`.
    fn active_off(self: *const MixGlide, value: f32) bool {
        return self.target != value or !self.line.is_at(value);
    }

    /// The mix for the next sample. `alpha` is the share of the way each
    /// lowpass goes in one control step.
    inline fn next(self: *MixGlide, alpha: f32) f32 {
        if (self.countdown == 0) {
            self.line.aim(self.target, alpha);
            self.countdown = MIX_CONTROL_PERIOD;
        }
        self.countdown -= 1;
        return self.line.advance();
    }

    /// Where the mix is now.
    pub fn now(self: *const MixGlide) f32 {
        return self.line.now;
    }
};

/// A difference between the host's timeline and the arpeggiator's count
/// that is a jump of the transport, not a tempo that moved within a call
/// (a millisecond at 60 bpm).
const ARP_JUMP_BEATS: f64 = 1e-3;

/// Tests: the notes the layers were given and the frame each came on.
const TestNotes = struct {
    pub const Entry = struct { frame: u64, note: u7, on: bool };
    /// The frame the stretch being made begins on.
    frame: u64 = 0,
    entries: [512]Entry = undefined,
    count: usize = 0,

    fn note(self: *TestNotes, on: bool, n: u7) void {
        if (self.count == self.entries.len) return;
        self.entries[self.count] = .{ .frame = self.frame, .note = n, .on = on };
        self.count += 1;
    }
};

pub const OutputBuses = struct {
    buses: [OUTPUT_BUS_COUNT][2][BLOCK_SIZE]f32 = std.mem.zeroes([OUTPUT_BUS_COUNT][2][BLOCK_SIZE]f32),
    /// Leading frames of every bus that are known to be zero (see `silence`).
    silent_frames: usize = 0,

    pub fn clear_all(self: *OutputBuses) void {
        for (&self.buses) |*bus| {
            @memset(bus[0][0..], 0.0);
            @memset(bus[1][0..], 0.0);
        }
    }

    /// Clear only 'n' frames per bus (for smaller buffer sizes).
    pub fn clear_n(self: *OutputBuses, n: usize) void {
        const len = @min(n, BLOCK_SIZE);
        for (&self.buses) |*bus| {
            @memset(bus[0][0..len], 0.0);
            @memset(bus[1][0..len], 0.0);
        }
    }

    /// Silence for `n` frames. An engine at rest calls this block after
    /// block; the nine stereo buses are only cleared when the last call left
    /// something in them.
    pub fn silence(self: *OutputBuses, n: usize) void {
        const len = @min(n, BLOCK_SIZE);
        if (self.silent_frames >= len) return;
        self.clear_n(len);
        self.silent_frames = len;
    }

    pub fn add_to_bus(self: *OutputBuses, bus_idx: u4, left: []const f32, right: []const f32) void {
        const frames = @min(@min(left.len, right.len), BLOCK_SIZE);
        const clamped_bus = clamp_bus_target(@intCast(bus_idx));
        for (0..frames) |i| {
            self.buses[clamped_bus][0][i] += left[i];
            self.buses[clamped_bus][1][i] += right[i];
        }
    }
};

/// How far the filters of a block are in the signal.
const FilterStage = enum { in, out, fading };

/// What one block of one sound is made with: its parameters as the voices
/// need them, with the modulators, the matrix, the glides and the ramps of
/// this block worked in. `make_part_block` fills it, `run_voices` reads it.
/// One sound has one; four layers have four (WP-499).
const PartBlock = struct {
    /// How far the drift of the voices goes: drift_amount of the layer.
    drift_intensity: f32 = 0.0,
    attack_s: f32,
    decay_s: f32,
    sustain: f32,
    release_s: f32,
    fmix_start: f32,
    fmix_step: f32,
    filter_stage: FilterStage,
    filter_waking: bool,
    filt_algo: voice.FilterAlgorithm,
    /// A change of the filter type fading: the type that was, whether the
    /// fade starts in this block, how far it is at the block's start and how
    /// long it is (0: no fade).
    filt_fade_from: voice.FilterAlgorithm,
    filt_fade_start: bool,
    filt_fade_pos: u32,
    filt_fade_len: u32,
    svf_sub_mode: filter.Mode,
    keytrack_amt: f32,
    cutoff_buf: [BLOCK_SIZE]f32,
    reso_buf: [BLOCK_SIZE]f32,
    drive_buf: [BLOCK_SIZE]f32,
    morph_buf: [BLOCK_SIZE]f32,
    svf_coeffs_buf: [BLOCK_SIZE]filter.SvfCoeffs,
    ladder_coeffs_buf: [BLOCK_SIZE]ladder_mod.LadderCoeffs,
    /// The phaser filter's allpass coefficients sample by sample, once for
    /// the part's voices (#513), as the SVF's.
    phaser_coeffs_buf: [BLOCK_SIZE]filter.SvfCoeffs,
    cutoff: f32,
    reso: f32,
    filter_drive: f32,
    /// Cutoff, resonance, drive and morph are the same for every sample of
    /// the block (smoothers settled, no LFO on the cutoff).
    filter_params_static: bool,
    pitch_mod_mult: f32,
    pitch_moving: bool,
    /// An LFO at audio rate is on the pitch, or was in the block before.
    has_pitch_slow: bool,
    /// The ramp of the pitch without that LFO; written only then.
    pitch_slow: [BLOCK_SIZE]f32,
    pitch_ramp: [BLOCK_SIZE]f32,
    level_mod: f32,
    pan_mod: f32,
    level_ramp: [BLOCK_SIZE]f32,
    level_moves: bool,
    pan_placed: bool,
    pan_before: f32,
    pan_ll: [BLOCK_SIZE]f32,
    pan_lr: [BLOCK_SIZE]f32,
    pan_rl: [BLOCK_SIZE]f32,
    pan_rr: [BLOCK_SIZE]f32,
    gran_density: f32,
    gran_size: f32,
    gran_pitch_rand: f32,
    gran_scatter_samples: f32,
    spec_freeze: bool,
    spec_blur: f32,
    phys_color: f32,
    spec_shift: f32,
    osc1_is_fm: bool,
    osc1_is_wt: bool,
    osc1_is_granular: bool,
    osc1_is_spectral: bool,
    osc1_is_physical: bool,
    osc1_is_sample: bool,
    /// The files of the sample engine of the three oscillators in this
    /// block and their controls (sample_slots.zig).
    samples: sample_slots.Block,
    osc1_is_pd: bool,
    osc1_is_formant_engine: bool,
    osc1_is_neural: bool,
    osc1_is_genetic: bool,
    osc1_is_dedicated_engine: bool,
    wave: oscillator.WaveType,
    osc1_level: f32,
    osc1_pan_val: f32,
    osc1_pitch_mult: f32,
    osc1_pan_l: f32,
    osc1_pan_r: f32,
    osc2_is_fm: bool,
    osc2_is_wt: bool,
    osc2_is_granular: bool,
    osc2_is_spectral: bool,
    osc2_is_physical: bool,
    osc2_is_sample: bool,
    osc2_is_pd: bool,
    osc2_is_formant_engine: bool,
    osc2_is_neural: bool,
    osc2_is_genetic: bool,
    osc2_is_dedicated_engine: bool,
    osc2_wave: oscillator.WaveType,
    osc2_level: f32,
    osc2_pitch_mult: f32,
    osc3_is_fm: bool,
    osc3_is_wt: bool,
    osc3_is_granular: bool,
    osc3_is_spectral: bool,
    osc3_is_physical: bool,
    osc3_is_sample: bool,
    osc3_is_pd: bool,
    osc3_is_formant_engine: bool,
    osc3_is_neural: bool,
    osc3_is_genetic: bool,
    osc3_is_dedicated_engine: bool,
    osc3_wave: oscillator.WaveType,
    osc3_level: f32,
    osc3_pitch_mult: f32,
    has_multi_osc: bool,
    osc2_pan_eff: f32,
    osc3_pan_eff: f32,
    osc2_pan_l: f32,
    osc2_pan_r: f32,
    osc3_pan_l: f32,
    osc3_pan_r: f32,
    osc2_sync: bool,
    osc3_sync: bool,
    osc2_ring: bool,
    osc3_ring: bool,
    xmod2_amount: f32,
    xmod3_amount: f32,
    xmod2_mode: cross_mod.Mode,
    xmod3_mode: cross_mod.Mode,
    any_xmod: bool,
    uni1: unison_mod.UnisonConfig,
    uni2: unison_mod.UnisonConfig,
    uni3: unison_mod.UnisonConfig,
    any_unison: bool,
    /// The unisons have nothing done to them: their voices take the block
    /// path, each in one go (unison_run.zig), with what they take from it.
    plain_unison: bool,
    unison_takes: unison_run.Takes,
    use_per_osc_stereo: bool,
    any_wt: bool,
    any_granular: bool,
    any_spectral: bool,
    /// Nothing sounds in the layer but oscillators that play back a source:
    /// its output would be what they read, quieter from turn to turn.
    readers_alone: bool,
    any_physical: bool,
    any_formant_engine: bool,
    any_neural: bool,
    any_genetic: bool,
    any_pd: bool,
    any_fm: bool,
    fm_ratio: [3]f32,
    fm_level: [3]f32,
    fm_matrix_vals: [3][3]f32,
    wt_frame_buf: [BLOCK_SIZE]f32,
    wt_along_buf: [BLOCK_SIZE]f32,
    wt_swap_buf: [BLOCK_SIZE]f32,
    noise_color: u8,
    /// How far the noise's low-pass follows the key (noise_track.zig).
    noise_keytrack: f32,
    noise_stereo: bool,
    sub_level_val: f32,
    sub_shape_val: u8,
    sub_octave_val: u8,
    multi_osc_headroom: f32,
    /// Filter 2 and how it stands to filter 1 (filter_two.zig).
    two: filter_two.Block,
    /// Filter 2 sample by sample: smoothed coefficients and drive (#529).
    f2_coeffs_buf: [BLOCK_SIZE]filter.SvfCoeffs,
    f2_drive_buf: [BLOCK_SIZE]f32,
    block_warp_slots: [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    /// While a warp amount glides: the slots of each sample (warp_moving).
    warp_moving: bool,
    warp_ramp: [BLOCK_SIZE][voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    /// While they glide, the slots of the samples after the block, as far as
    /// the warp path runs ahead (warp_edges.LOOKAHEAD): what it makes now is
    /// heard then (#530).
    warp_ahead: [warp_edges.LOOKAHEAD][voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    /// warp_edges.MeanCache of each oscillator for this block.
    warp_dc: [voice.OSC_COUNT]f32,
    /// Attack, decay, sustain or release moved since the last block.
    adsr_moved: bool,
    any_warp: bool,
    any_wave_warp: bool,
    any_pwm_warp: bool,
    quality_tier: quality_mod.QualityTier,
    choke_step: f32,
    fmix_target: f32,
    live_source_capture_enabled: bool,
    master_vol: f32,
};

/// How many sounds the engine plays at once: one per layer (WP-499).
pub const PART_COUNT: usize = param.LAYER_COUNT;

/// The order of a layer's fields in memory. Zig sorts them by alignment
/// alone and leaves those of one alignment in no order to count on: one
/// more `bool` moved small fields that `create` writes in between the
/// megabyte of the ring and the lines of the reverb and the delay, a page
/// each, in every layer (496 to 520 kB of a new engine). So: the buffers
/// nobody writes before a sound first, then what is written as a whole,
/// then everything small, side by side.
const BUFFER_ALIGN = 64;
const WRITTEN_ALIGN = 32;

/// What belongs to one sound and not to the engine: its effects, the state
/// of its filters and modulators, its wavetable, arpeggiator, chord memory
/// and recorder, and what its block is made with. The voices, the master
/// and the way in for parameters and notes are the engine's.
pub const Part = struct {
    /// Which layer this is (0 is A).
    index: u8 = 0,
    /// The bus of the layer, for B to D: its voices, then its chain, its
    /// level and its place, before it joins the stereo master. Layer A
    /// works on the stereo master itself.
    bus: [2][BLOCK_SIZE]f32 align(BUFFER_ALIGN) = undefined,
    /// A voice of the layer sounded on its bus this block.
    voice_on_bus: bool = false,
    /// The layer ran last block / is on (WP-499: see layers_running).
    ran: bool = false,
    was_on: bool = false,
    /// What the layer gave last block was more than nothing (a tail).
    rings: bool = false,
    /// The offset of driven filters, taken out in front of the chain.
    driven_offset: driven_offset.DrivenOffset = .{},
    /// Every effect of the chain rested at the end of its last block.
    chain_rests: bool = true,
    /// Where the stereo width of the chain was heading in its last block.
    width_target: f32 = 1.0,
    /// Nothing of the layer sounded in the block before: an effect switched
    /// on then is there at once.
    quiet_before: bool = true,
    /// Parameters changed during a rest, or the layer comes back after a
    /// pause: the first full block puts what glides on its value at once.
    rest_snap_pending: bool = false,
    /// The envelope follower of the layer (a source of its matrix).
    env_follower: env_follow_mod.EnvFollower = env_follow_mod.EnvFollower.init(10.0, 100.0, 48000.0),
    env_follow_value: f32 = 0.0,
    /// What its granular and spectral engines play back when they are fed
    /// from the layer itself (live_source_capture_enable): the layer behind
    /// its effects, at the level of the FX chain. One for each layer;
    /// it was one, of the stereo master.
    live_source: [granular_mod.SOURCE_SIZE]f32 align(BUFFER_ALIGN) = undefined,
    /// The file of the sample engine of each oscillator (#530), loaded off
    /// the audio thread (Engine.set_sample_file) and handed over here.
    samples: sample_slots.Slots = .{ .{}, .{}, .{} },
    live_write_pos: u32 = 0,
    live_recorder: live_recorder.LiveRecorder = .{},
    /// The output has been all the way round `live_source` since the last reset.
    live_wrapped: bool = false,
    /// Up to here `live_source` is still to be made its seed again, and
    /// whether that or an effect of the layer is (clear_ahead.zig).
    source_stale: u32 = 0,
    clearing: bool = false,
    /// The level and the place of the layer (layer_level, master_pan).
    level_glide: MixGlide = .{ .target = 1.0, .line = .{ .now = 1.0, .goal = .{ .first = 1.0, .now = 1.0 } } },
    balance_l: f32 = 1.0,
    balance_r: f32 = 1.0,
    /// The parameters as the audio thread sees them: the published state
    /// plus the parameter events of the host that arrived on the audio
    /// thread and are not published yet (see `set_param_rt_of`).
    params_local: param.ParamSnapshot align(WRITTEN_ALIGN) = undefined,
    /// Version of the published state that `params_local` was copied from.
    params_seen: u64 = std.math.maxInt(u64),
    /// Parameters set on the audio thread (the host's automation, learned
    /// controllers) and not published yet: a bit each, the newest value in
    /// `Engine.layer_rt_values`. A queue of 128 dropped its oldest entry when the lock
    /// stayed busy, and the next published state took that value back out
    /// of the sound too (#537).
    rt_dirty: [param.PARAM_WORDS]u64 = [_]u64{0} ** param.PARAM_WORDS,
    rt_dirty_count: usize = 0,
    /// What the block of the sound is made with (see PartBlock).
    part_block: PartBlock align(BUFFER_ALIGN),
    /// The order the effects run in, the order they are on their way to,
    /// and the fade around the change (see take_fx_order).
    fx_order: [FX_COUNT]FxKind = FX_ORDER_DEFAULT,
    fx_order_next: [FX_COUNT]FxKind = FX_ORDER_DEFAULT,
    fx_switch: FxSwitch = .none,
    fx_switch_at: f32 = 0.0,
    /// The value of the parameter fx_order the order was last read from.
    fx_order_number: f64 = 0.0,
    /// What the matrix made of the level and of the place between left and
    /// right of the voices at the end of the last block: both move from
    /// there to their new value sample by sample (see `level_ramp`).
    level_mod_prev: f32 = 1.0,
    pan_mod_prev: f32 = 0.0,
    /// Chorus on the master bus. At rest (not called) while its mix is zero.
    chorus: chorus_mod.Chorus align(BUFFER_ALIGN) = undefined,
    chorus_resting: bool = true,
    /// No voice has sounded on the bus since power-up or a System Reset:
    /// the motion of the effects, the LFOs and the chaos stays at its start
    /// until one does (fx_motion.zig). At power-up as after a reset, so
    /// that the first take after either is the same.
    motion_waits: bool = true,
    phaser: fx_phaser_mod.Phaser align(WRITTEN_ALIGN) = undefined,
    phaser_resting: bool = true,
    formant: fx_formant_mod.Formant align(WRITTEN_ALIGN) = undefined,
    /// The vocoder of the chain (WP-451, fx_vocoder.zig).
    vocoder: fx_vocoder_mod.VocoderFx align(BUFFER_ALIGN) = .{},
    formant_resting: bool = true,
    /// The distortion on the master bus: shapers above the sample rate,
    /// every control gliding. Out of the signal and not computed while its
    /// mix is zero.
    fx_distortion: distortion.Distortion align(WRITTEN_ALIGN) = .{},
    /// Nothing reached the distortion in the block before: it is there from
    /// the first sample of what comes. With its mix up the engine is never
    /// at rest, and `quiet_before` alone had it fade in over every attack.
    distortion_unfed: bool = true,
    /// Mix of delay and reverb on its way, and whether each is out of the
    /// signal. A delay or reverb at rest holds nothing: what it held is
    /// cleared when it comes to rest, so that switching it on again does
    /// not bring back the sound of before.
    dly_glide: MixGlide = .{},
    rev_glide: MixGlide = .{},
    /// How much of the sound delay and reverb are fed: from nothing to all
    /// of it when they come in under a sound. Fed a sound at full level from
    /// one sample to the next, a delay gives that edge back as its first
    /// echo.
    dly_onset: MixGlide = .{},
    rev_onset: MixGlide = .{},
    delay_resting: bool = true,
    /// The envelope's times and sustain as the sounding notes have them.
    adsr_applied: [4]f32 = .{0.0} ** 4,
    reverb_resting: bool = true,
    /// FDN Reverb (8ch, 6 types, diffusion, modulation, ER)
    reverb: reverb_fdn.FdnReverb align(BUFFER_ALIGN) = reverb_fdn.FdnReverb.init(),
    reverb_last_type: f32 = -1.0, // Cache for type-change detection
    /// Stereo Delay (SOTA 2026 — 12 features, 22 params)
    delay_stereo: delay_mod.StereoDelay align(BUFFER_ALIGN) = delay_mod.StereoDelay.init(48000.0),
    /// The arpeggiator: with it on, the keys are held there and come out in
    /// its pattern (see run_arpeggiator).
    /// Chord memory: one key plays a chord. It stands before the
    /// arpeggiator, which then plays the chord of a single key.
    chord: chord_mod.ChordMemory = .{},
    chord_on: bool = false,
    /// How many keys that are down ask for each note: a note that two chords
    /// share sounds until both keys are let go.
    chord_asked: [128]u8 = [_]u8{0} ** 128,
    /// For every key that is down, the notes it started.
    chord_started: [128][chord_mod.MAX_CHORD_NOTES]u8 align(BUFFER_ALIGN) = [_][chord_mod.MAX_CHORD_NOTES]u8{[_]u8{0} ** chord_mod.MAX_CHORD_NOTES} ** 128,
    chord_started_count: [128]u8 = [_]u8{0} ** 128,
    arp: arp_mod.Arpeggiator = .{},
    arp_on: bool = false,
    arp_beat: f64 = 0.0,
    /// The layer's step sequencer (#540, step_seq.zig).
    seq: step_seq.PartSeq align(BUFFER_ALIGN) = .{},
    /// Last note-on velocity (0-1, for ModMatrix source)
    last_velocity: f32 = 0.0,
    /// The key of the last note, for what of the layer follows the key.
    last_key: u7 = 60,
    /// The LFOs at audio rate (audio_rate.zig).
    audio_rate: audio_rate_mod.State = .{},
    /// LFO Pool: 4 active LFOs for modulation (configured per block from params)
    lfo_pool: lfo_mod.LFOPool align(WRITTEN_ALIGN) = lfo_mod.LFOPool.init(),
    /// LFO output buffers (4 LFOs × 128 samples)
    lfo_bufs: [4][BLOCK_SIZE]f32 align(BUFFER_ALIGN) = std.mem.zeroes([4][BLOCK_SIZE]f32),
    /// LFO current values (last sample of each LFO, for per-sample modulation)
    lfo_values: [4]f32 = [_]f32{0.0} ** 4,
    /// Chaos oscillator (Lorenz/Roessler/Henon/RandomWalk as mod source)
    chaos_osc: chaos_mod.ChaosOsc = chaos_mod.ChaosOsc.init(.lorenz),
    chaos_value: f32 = 0.0,
    /// Bit per modulation source that a matrix slot reads (see mod_sources_in_use).
    mod_sources_used: u16 = 0,
    /// Modulation Matrix: routes LFO/Chaos/Env → Parameters
    mod_matrix: mod_matrix_mod.ModMatrix align(WRITTEN_ALIGN) = mod_matrix_mod.ModMatrix.init(),
    /// Sample-rate parameter smoothers for filter automation.
    /// These advance once per sample and their trajectories are shared across voices,
    /// so host automation and sweeps do not jump in 128-sample block steps.
    cutoff_smoother: param_smooth_mod.ParamSmoother = undefined,
    reso_smoother: param_smooth_mod.ParamSmoother = undefined,
    /// Filter 2 glides as filter 1 does (#529): it jumped once a block.
    f2_cutoff_smoother: param_smooth_mod.ParamSmoother = undefined,
    f2_reso_smoother: param_smooth_mod.ParamSmoother = undefined,
    f2_drive_smoother: param_smooth_mod.ParamSmoother = undefined,
    /// The warp amounts of the oscillators (WARP_AMOUNT_PARAMS).
    warp_smoothers: [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]param_smooth_mod.ParamSmoother = undefined,
    /// The mean of each oscillator's warped wave, taken off on its warp path.
    warp_mean: [voice.OSC_COUNT]warp_edges.MeanCache = .{ .{}, .{}, .{} },
    drive_smoother: param_smooth_mod.ParamSmoother = undefined,
    morph_smoother: param_smooth_mod.ParamSmoother = undefined,
    /// Mod targets accumulator: offsets for cutoff(0), reso(1), pitch(2), level(3), pan(4), fx(5)
    mod_targets: [8]f32 = [_]f32{0.0} ** 8,
    /// Where the matrix had cutoff (octaves) and resonance at the end of the
    /// last block: the block goes from there to where they are now (#532).
    mod_cutoff_prev: f32 = 0.0,
    mod_reso_prev: f32 = 0.0,
    mod_morph_prev: f32 = 0.0,
    /// The wavetable the oscillators read; one per process, shared (WP-183).
    wt_engine: *const wavetable_mod.WavetableEngine = undefined,
    /// Smoothed frame position for click-free morphing (WP-183)
    wt_frame_smooth: f32 = 0.0,
    /// The user's wavetable: built off the audio thread from the key frames
    /// in the parameters, taken here at the start of a block.
    user_wavetable: wavetable_builder.UserWavetable align(BUFFER_ALIGN) = .{},
    /// The genome of the genetic oscillator: its builder and tables.
    genome: genome_mod.Genome = .{},
    /// The key frames last handed to the builder, and the version of the
    /// parameters they were read from.
    wt_user_asked: wavetable_builder.Source = .{},
    wt_user_version: u64 = 0,
    /// The table read before the one in use, and how far the blend from it
    /// has come (1: over).
    wt_before: ?*const wavetable_mod.WavetableEngine = null,
    wt_swap: f32 = 1.0,
    /// The way through the wavetable, gliding: 0 from key frame to key
    /// frame, 1 along the frames between them.
    wt_along_smooth: f32 = 0.0,
    /// Whether a voice sounded in the last block.
    had_voice: bool = false,
    /// What the unisons took at the end of the last block.
    unison_stand: unison_run.Stand = .{},
    /// Samples until every warp path has faded out since a warp was last on.
    warp_ebb: usize = 0,
    /// The engines of the three oscillators as they are rendered, and where
    /// a change of them stands (see take_engines).
    engines_shown: ?[3]f32 = null,
    engines_change: enum { none, out, in } = .none,
    engines_change_at: u32 = 0,
    /// Whether the last call of take_engines turned the voices down.
    engines_dipped: bool = false,
    /// Whether no voice is heard where the last call of take_engines begins:
    /// the place to change what they play.
    voices_out: bool = true,
    /// Mod recorder: the playback of the gesture, and where it puts Macro 1
    /// and Macro 2 in this block (null: nothing plays, the macros are their
    /// knobs).
    recorder: mod_recorder.Playback = .{},
    rec_values: ?[2]f32 = null,
    /// What the matrix added to the frame position at the end of the last block.
    wt_mod_prev: f32 = 0.0,
    /// The factor on the pitch of every voice (matrix and pitch wheel) at
    /// the end of the last block.
    pitch_mod_prev: f32 = 1.0,
    /// How far the filters are in the signal: 1 in, 0 out (`filter_bypass`),
    /// in between while the switch fades over FILTER_FADE_S.
    filter_mix: f32 = 1.0,
    /// Where that fade goes, 1 or 0.
    filter_mix_to: f32 = 1.0,
    /// The filter type in effect, and while a change of type fades over
    /// FILTER_FADE_S the type that was and the samples of the fade still to go.
    filt_algo_now: voice.FilterAlgorithm = .svf,
    filt_fade_from: voice.FilterAlgorithm = .svf,
    filt_fade_len: u32 = 0,
    filt_fade_left: u32 = 0,
    /// Filter 2, and while its type or its place changes what it was.
    two: filter_two.Change = .{},
    /// Stereo width in the signal right now: 1 is unity, 0 mono, 2 double.
    /// It glides to what the parameter says.
    stereo_width: f32 = 1.0,
    /// Delay and reverb are built (at their first block, or in `prepare_realtime`).
    fx_made: bool = false,

    /// How long the voices take to go out before the engine of an
    /// oscillator changes, and to come in again after: short enough that a
    /// tone loses a third of a dB over four periods of middle C, long
    /// enough that the edge of the dip stays out of the top of the band.
    pub const ENGINE_FADE_S: f32 = 0.001;

    /// A file has come for an oscillator that is heard on the sample engine.
    fn files_wait(self: *const Part) bool {
        const shown = self.engines_shown orelse return false;
        var plays: [voice.OSC_COUNT]bool = undefined;
        for (shown, &plays) |engine_value, *play| play.* = matches_engine_value(engine_value, SAMPLE_ENGINE_PARAM_VALUE);
        return sample_slots.waiting(&self.samples, plays);
    }

    /// The engines the three oscillators are rendered with in this stretch
    /// of a block, given what the controls ask for. A change is taken under
    /// a dip of the part's voices: they go out over `fade` samples with the
    /// old engines, the engines change where nothing sounds, and they come
    /// in again with the new ones. `ramp` is the level of the voices for
    /// each sample of the stretch, and is turned down by the dip.
    ///
    /// A dip, not a fade of one engine into the other: the engines are one
    /// setting for all voices of a part, and to render both for a moment
    /// every voice would need its state twice.
    ///
    /// `files`: a file waits for a sample engine. It is taken under the
    /// same dip (`voices_out`).
    ///
    /// The engines changed at the start of the block that saw the control:
    /// one waveform ended and another began in the middle of a tone, a
    /// click 19 to 21 dB under the tone (oscillator suite of the rig,
    /// O23, 2026-11-25).
    fn take_engines(self: *Part, wanted: [3]f32, files: bool, ramp: []f32, fade: u32) [3]f32 {
        const shown = self.engines_shown orelse wanted;
        self.engines_dipped = false;
        self.voices_out = false;
        if (self.engines_shown == null or !self.had_voice) {
            // Nothing sounds: there is nothing to take out.
            self.voices_out = true;
            self.engines_shown = wanted;
            self.engines_change = .none;
            return wanted;
        }
        if (self.engines_change == .none) {
            if (!files and std.mem.eql(f32, &shown, &wanted)) return shown;
            self.engines_change = .out;
            self.engines_change_at = 0;
        }
        if (self.engines_change == .out and self.engines_change_at >= fade) {
            self.engines_shown = wanted;
            self.voices_out = true;
            self.engines_change = .in;
            self.engines_change_at = 0;
        }
        self.engines_dipped = true;
        const coming_in = self.engines_change == .in;
        const inv = 1.0 / @as(f32, @floatFromInt(fade));
        if (!coming_in and self.engines_change_at == 0 and ramp.len >= fade) {
            // The way out ends where the stretch ends, and the engines
            // change with the next: begun at the start of the stretch it
            // left the rest of the block silent (1.7 ms at 128 samples,
            // and a tone a decibel down over four periods of middle C).
            for (ramp[ramp.len - fade ..], 0..) |*gain, i| {
                const t = @as(f32, @floatFromInt(i + 1)) * inv;
                gain.* *= 1.0 - t * t * (3.0 - 2.0 * t);
            }
            self.engines_change_at = fade;
            return shown;
        }
        for (ramp, 0..) |*gain, i| {
            const t = @min(1.0, @as(f32, @floatFromInt(self.engines_change_at + @as(u32, @intCast(i)) + 1)) * inv);
            const w = t * t * (3.0 - 2.0 * t);
            gain.* *= if (coming_in) w else 1.0 - w;
        }
        self.engines_change_at += @intCast(ramp.len);
        if (coming_in and self.engines_change_at >= fade) self.engines_change = .none;
        return self.engines_shown.?;
    }
};

/// The cutoff's range in octaves (log2 Hz), 20 Hz to 20 kHz.
const CUTOFF_LOW_OCT: f32 = 4.321928;
const CUTOFF_HIGH_OCT: f32 = 14.287712;

pub const Engine = struct {
    voice_pool: voice.VoicePool,
    voice_manager: vm.VoiceManager,
    param_state: param.ParamState,
    /// The parameters of layers B to D (WP-499); layer A's are `param_state`,
    /// which holds what the layers share as well.
    layer_params: [param.LAYER_COUNT - 1]param.ParamState,
    /// WP-193: 4-Corner Morph Scenes. Worker lebt in Engine, wird von
    /// Standalone (main.zig) oder CLAP (clap_plugin.zig plugin_activate)
    /// mit Notifier gestartet. CLAP persistiert via Copy-Pattern in Synth.
    scene_manager: scenes.SceneManager = .{},
    /// The scenes of layers B to D (WP-499); layer A's are `scene_manager`.
    layer_scenes: [param.LAYER_COUNT - 1]scenes.SceneManager = undefined,
    envelopes: [voice.MAX_VOICES]envelope.Envelope,
    /// What every voice has of its own (#541): its velocity, its filter and
    /// mod envelope, its glide, its expressions, its routes of the matrix.
    voice_mod: voice_mod_mod.VoiceMods,
    /// The keys of each layer, and its voice in mono and legato (#541).
    mono: [PART_COUNT]mono_mod.Layer,
    /// The shapes of the MSEGs, from the UI and the host's state (#540).
    mod_shapes: mod_shapes_mod.ShapeStore,
    /// Where each MSEG stands for the UI, 0 to 1 (an f32's bits; -1: none plays).
    mseg_shown: [mod_shapes_mod.LAYERS][mod_shapes_mod.COUNT]std.atomic.Value(u32),
    /// The patterns of the step sequencers (#540), and the step each plays
    /// for the UI (pattern * 256 + step; all ones: none).
    seq_patterns: seq_patterns_mod.PatternStore,
    seq_shown: [seq_patterns_mod.LAYERS]std.atomic.Value(u32),
    /// A note of the sequencer that slides from another: its glide (note_info).
    pending_slide: ?struct { from: u7, seconds: f32 } = null,
    /// MPE and the low bits of the velocity on the MIDI input (#541).
    mpe: mpe_mod.Mpe,
    /// The member channels of MPE that hold each key: a key let go on one
    /// channel stays held for the layers while another holds it.
    mpe_keys: [128]u16,
    /// The member channels whose note on a key the pedal holds.
    mpe_sustained: [128]u16,
    /// The velocity of the key being dispatched to its full resolution, 0 to
    /// 1 (a host's, or MIDI's with controller 88); below zero: none.
    velocity_fine: f32,
    /// The MPE member channel of the note being dispatched (voice_mod.NO_CHANNEL: none).
    pending_channel: u8,
    sample_rate: f32,
    voice_buf: [BLOCK_SIZE]f32,
    voice_buf_r: [BLOCK_SIZE]f32, // WP-182: stereo unison — right channel
    /// The sounds the engine plays (see Part). One until the layers are
    /// wired (WP-499).
    parts: [PART_COUNT]Part,
    osc_buf: [BLOCK_SIZE]f32,
    filter_buf: [BLOCK_SIZE]f32,
    filter_buf_r: [BLOCK_SIZE]f32, // WP-182: stereo unison — right channel filter
    output_buses: OutputBuses,
    /// The modulator input of the vocoders (#451): a file, the live input
    /// or silence, one mono buffer for the whole block (audio_in.zig).
    audio_in: audio_in_mod.AudioIn = .{},
    /// Where in the block the stretch being worked out begins (the
    /// vocoders read the modulator from there, WP-451).
    stretch_pos: usize = 0,
    /// The pitch of that input: sources 23 and 24, a layer playing it (#535).
    input_pitch: input_pitch_mod.InputPitch = .{},
    /// What came in live for the next block, set by the host or the device
    /// just before `process`; null where there is no input.
    live_in: [2]?[]const f32 = .{ null, null },
    /// A host's input for a whole callback, read block after block from
    /// `live_pos` on (set_live_source); used where `live_in` is not set.
    live_source: [2]?[*]const f32 = .{ null, null },
    live_pos: usize = 0,
    /// Where a stretch after the first of a block is made before it is
    /// copied behind the others (see `process_into_buses`).
    stretch_buses: OutputBuses,
    /// The host's transport plays and gives its timeline; the beat at the
    /// start of its last call, and whether no stretch has taken it yet.
    host_playing: bool = false,
    host_beat: f64 = 0.0,
    host_beat_fresh: bool = false,
    /// How many stereo outputs the host uses, the main one included (the
    /// plugin sets it each call; 1 in the standalone). A layer on an output
    /// beyond them stays on the main one.
    outputs_in_use: u8,
    /// Current master balance gains (smoothed towards the master_pan target).
    /// Tests only: compute the filter parameters for every sample even when
    /// they are static, to compare both paths.
    force_per_sample_filter_params: bool = false,
    /// For tests: every voice goes through the loops that read the ramps of
    /// level and place, also when nothing moves (see `plain` in the voice loop).
    force_voice_ramps: bool = false,
    /// Optional error queue for reporting audio-thread errors to IO thread (WP-091).
    error_queue: ?*error_queue_mod.ErrorQueue = null,
    /// Tests only: a bus that gets a NaN after the block, as an engine fault
    /// would leave one there. A NaN set as a parameter never reached a bus
    /// (the engine catches it before), so the guard went untested (#526).
    test_nan_into_bus: if (builtin.is_test) ?usize else void = if (builtin.is_test) null else {},
    /// Tests only: NaN and infinities into the stereo output of `process`,
    /// where a fault of the engine would leave them, before its guard.
    test_nan_into_stereo: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    /// Tests only: bytes the last piece cleared (clear_ahead.zig).
    test_cleared: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    /// Tests: the notes the layers were given, with the frame they came on.
    test_notes: if (builtin.is_test) TestNotes else void = if (builtin.is_test) .{} else {},
    /// Tests: every unison voice through the scalar path, to hold the
    /// vector kernel to it (#544).
    test_unison_way: if (builtin.is_test) enum { as_it_is, loop, one_by_one } else void = if (builtin.is_test) .as_it_is else {},
    /// The voices whose unisons went through the block, over all blocks.
    test_unison_runs: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    /// The master EQ, Analog (eq_design 1), and the lines of the other
    /// buses: pages of their own beside the engine, like the scope (#483).
    eq_far: *EqFar = undefined,
    /// The master EQ, Classic (eq_design 0, the default): the graphic EQ of
    /// before, left and right, as main had it (eq_classic.zig).
    eq_l: eq_classic_mod.EQ = undefined,
    eq_r: eq_classic_mod.EQ = undefined,
    /// Which of the two is in the signal.
    eq_analog: bool = false,
    /// What bounds the stereo output of `process` to [-1, 1]: a soft knee
    /// above the sample rate and a limiter behind it. Out of the signal
    /// while nothing passes its knee.
    output_stage: output_stage_mod.OutputStage = .{},
    /// The lines of the buses beside the main one (see pass_bus_lines), and
    /// whether anything has gone through them since they were cleared.
    bus_lines: [OUTPUT_BUS_COUNT - 1]output_stage_mod.Line = [_]output_stage_mod.Line{.{}} ** (OUTPUT_BUS_COUNT - 1),
    bus_lines_hold: bool = false,
    /// The three oscillators of the note played last, for the scopes of the
    /// UI (#540). Pages of its own: as a field its 96 KB moved the engine's
    /// other fields, and that alone cost one voice 5 % of its time.
    osc_scope: *osc_scope_mod.OscScope = undefined,
    /// The grains of the newest note, for the UI's grain cloud (#540); written only when asked.
    grain_scope: grain_scope_mod.GrainScope = .{},
    /// The voice the scopes take in this block (NO_SCOPE_VOICE: none).
    scope_voice: usize = NO_SCOPE_VOICE,
    /// The gain on every bus (the master volume) on its way, and how fast
    /// it goes down and up.
    gain_glide: MixGlide = .{ .target = 1.0, .line = .{ .now = 1.0, .goal = .{ .first = 1.0, .now = 1.0 } } },
    gain_down_alpha: f32 = 1.0,
    gain_up_alpha: f32 = 1.0,
    mix_alpha: f32 = 1.0,
    /// Nothing sounded in the block before this one (no voice, no effect
    /// still ringing). An effect switched on then is there at once: there is
    /// nothing a jump could be heard in, and the next note has it from its
    /// first sample.
    quiet_before: bool = true,
    /// MIDI Learn: CC→Parameter mapping (engine-side, no WS roundtrip)
    midi_learn: midi_learn_mod.MidiLearn = .{},
    /// The tempo of everything that runs with it (synced LFOs, arpeggiator,
    /// synced delay, mod recorder): the host's while it gives one, the
    /// parameter `tempo` otherwise. Set at the beginning of every block.
    bpm: f32 = 120.0,
    /// The tempo the host gave with its last block; 0: it gave none.
    host_bpm: f32 = 0.0,
    /// Last aftertouch value (0-1, for ModMatrix source)
    last_aftertouch: f32 = 0.0,
    /// Envelope follower: tracks output level as mod source
    /// Something changed since the last block (a parameter, from either
    /// side): the next block is rendered in full.
    params_changed: bool = true,
    /// The last full block ended with nothing sounding and nothing that
    /// could still sound; until a note or a parameter arrives a block is
    /// silence (see `process_idle`).
    idle_armed: bool = false,
    /// The block just processed was such a block.
    last_block_idle: bool = false,
    /// Tests switch the shortcut off to get a reference that renders every block in full.
    allow_idle: bool = true,
    /// Publish the audio thread's parameter events after every block (the
    /// standalone). The plugin publishes once a host call instead: a call
    /// split by events into many sub-blocks tried the lock and copied the
    /// state for each (#537).
    publish_each_block: bool = true,
    /// The values the audio thread set in each layer (Part.rt_dirty marks
    /// which). Here and not in the Part: nine kilobytes in each Part spread
    /// what a new engine writes over eight pages more (WP-090).
    layer_rt_values: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined,
    /// How often other threads had written each such parameter when its
    /// event came (ParamState.writes_of). Another thread that writes it
    /// afterwards counts on; its write is then the newer one and the waiting
    /// event is dropped (sync_params, #442 AC-2), whatever value it wrote.
    layer_rt_writes: [param.LAYER_COUNT][param.PARAM_COUNT]u32 = undefined,
    /// What the parameter changes since the last block touch (REST_* bits).
    rest_dirty: u8 = REST_ALL,
    /// Preallocated Comb filter pool (128 voices × 16KB delay buffer each = 2MB).
    /// Lives in Engine struct (heap-allocated at create()), zero-alloc in audio thread.
    comb_pool: [voice.MAX_VOICES]comb_mod.CombFilter = undefined,
    /// The right of a stereo voice through its own comb (#529): built and
    /// reset with the left one.
    comb_pool_r: [voice.MAX_VOICES]comb_mod.CombFilter = undefined,
    /// Preallocated Formant filter pool (128 voices × ~150B each = 19KB).
    formant_pool: [voice.MAX_VOICES]formant_mod.FormantFilter = undefined,
    /// The right of a stereo voice through its own resonators (#529).
    formant_pool_r: [voice.MAX_VOICES]formant_mod.FormantFilter = undefined,
    /// The formant filter of the voice being worked out, for its two channels.
    formant_track: formant_mod.Track = .{},
    /// Preallocated FM engine pool (128 voices × ~104B each = ~13KB, WP-184).
    /// One FM engine for each oscillator of a voice: two oscillators on FM
    /// shared one, stepped it twice a sample and played it at oscillator
    /// 1's pitch (#530).
    fm_pool: [voice.MAX_VOICES][3]fm_mod.FmEngine = undefined,
    /// The side voices of a unison of oscillators 2 and 3 under hard sync
    /// (#530: they ran on unsynced): their minimum-phase steps on the naive
    /// path, and the steps of their resets on the table path. Here, not in
    /// the voice pool: megabytes, touched only when used.
    uni_sync: [voice.MAX_VOICES]unison_sync.Sides = undefined,
    side_blep: [voice.MAX_VOICES]unison_sync.Steps = undefined,
    /// Where each note is in the file of each oscillator's sample engine.
    /// The paths of the files the sample engines hold, for a saved state.
    sample_paths: sample_paths_mod.PathStore = .{},
    sample_voices: [voice.MAX_VOICES]sample_slots.Voices = [_]sample_slots.Voices{.{ .{}, .{}, .{} }} ** voice.MAX_VOICES,
    /// Boot content of the live sources of the layers, kept so a reset can restore them from
    /// the audio thread with one copy instead of recomputing it.
    granular_seed: [granular_mod.SOURCE_SIZE]f32 = undefined,
    /// Per-voice, per-oscillator granular engines share the same live source
    /// but keep independent grain clouds/state.
    granular_pool: [voice.MAX_VOICES][voice.OSC_COUNT]granular_mod.GranularEngine = undefined,
    /// Per-voice, per-oscillator spectral runtime state (WP-190 P5).
    spectral_pool: [voice.MAX_VOICES][voice.OSC_COUNT]SpectralRuntimeState = undefined,
    /// Per-voice, per-oscillator Physical KS engines (WP-191).
    physical_pool: [voice.MAX_VOICES][voice.OSC_COUNT]physical_engine_mod.PhysicalEngine = undefined,
    /// Per-voice, per-oscillator Formant engines (WP-191).
    formant_engine_pool: [voice.MAX_VOICES][voice.OSC_COUNT]formant_engine_mod.FormantEngine = undefined,
    /// The factory wavetable (`wt_engine` is the table in use: this one or the user's).
    wt_factory: ?*const wavetable_mod.WavetableEngine = null,
    /// The vocoders' taps at the engine's rate, shared in the process: the
    /// effects are set up at their first block, which cannot design them.
    vocoder_taps: *const dispersion_mod.Taps = &dispersion_mod.NONE,
    /// Where the gesture stands, for the playhead of the UI: the bits of an
    /// f32, 0 to 1; -1 while nothing plays.
    rec_phase_shown: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, -1.0))),
    /// The same for layers B to D (WP-499); layer A's is `rec_phase_shown`.
    layer_rec_phases: [param.LAYER_COUNT - 1]std.atomic.Value(u32) = undefined,
    /// The tempo in effect, for the UI: the bits of an f32, beats a minute;
    /// below zero when it is the host's (the tempo parameter does nothing then).
    tempo_shown: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 120.0))),
    /// Pitch wheel, -1 to 1, as it last came in, and where the glide towards it stands.
    pitch_bend: f32 = 0.0,
    pitch_bend_now: f32 = 0.0,
    /// Modulation wheel, 0 to 1: CC 1, with CC 33 as its fine part where a
    /// controller sends one, and where the glide towards it stands.
    mod_wheel: f32 = 0.0,
    mod_wheel_now: f32 = 0.0,
    mod_wheel_coarse: u8 = 0,
    mod_wheel_fine: u8 = 0,
    mod_wheel_has_fine: bool = false,
    /// Analog drift state (WP-129)
    drift: drift_mod.Drift = undefined,
    /// WP-187: Oversampling pool per voice (~132 KB total)
    os_pool: [voice.MAX_VOICES]oversampling.Oversampler4x = undefined,
    /// #530: the warps of a saw, square, triangle or sine on the naive wave,
    /// one path per oscillator of a voice (warp_edges.zig). Set at every
    /// note start.
    edge_pool: [voice.MAX_VOICES][voice.OSC_COUNT]warp_edges.WarpEdges = undefined,
    /// The same for the side voices of a unison, eight to a vector, for the
    /// first unison_edges.POOL_VOICES voices (unison_edges.zig).
    /// (4.3 MB, a region of its own: inside the engine it moved everything
    /// after it, and voices without a unison took 8 to 16 % longer.)
    unison_edge_pool: *[unison_edges.POOL_VOICES][voice.OSC_COUNT]unison_edges.UnisonEdges = undefined,
    /// Ordinary voices whose ladders run together.
    ladders: ladder_queue.Queue = .{},
    /// Tests: every ladder by itself, to hold the queue to it.
    test_ladders_alone: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    /// The work space of the unison's passes over a block, one for all
    /// voices: they render one after another.
    unison_scratch: *unison_edges.Scratch = undefined,
    /// What they render for a block, the side voices of a sample next to
    /// one another (lane u - 1), and how much of it they take.
    unison_edge_out: [voice.OSC_COUNT][BLOCK_SIZE][unison_edges.ROOM]f32 = undefined,
    unison_edge_weight: [voice.OSC_COUNT][BLOCK_SIZE]f32 = undefined,
    /// WP-187: Scratch buffers for block OS pass (reused per voice)
    os_raw_buf: [BLOCK_SIZE]f32 = undefined,
    os_up2_buf: [BLOCK_SIZE * 2]f32 = undefined,
    os_up4_buf: [BLOCK_SIZE * 4]f32 = undefined,
    /// #545: the samples by which the oscillators of a voice come out late,
    /// fixed when its note starts: none at Eco, 23 at High, 34 at Ultra.
    /// Oscillator 1 through the oversampled warps is that late, and the rest
    /// of the voice is delayed by as much: the voice stays one sound, a
    /// little later, and the warps come and go without a gap or a jump.
    os_latency: [voice.MAX_VOICES]u8 = [_]u8{0} ** voice.MAX_VOICES,
    /// The oversampled path of the voice ran in its last block: its filters
    /// hold the recent past of oscillator 1.
    os_running: [voice.MAX_VOICES]bool = [_]bool{false} ** voice.MAX_VOICES,
    /// What the delay of a voice keeps between its blocks (see OsAlign).
    os_align: [voice.MAX_VOICES]OsAlign = undefined,
    /// The unfiltered voice while the filters fade in or out.
    dry_buf: [BLOCK_SIZE]f32 = undefined,
    dry_buf_r: [BLOCK_SIZE]f32 = undefined,
    /// Beside a split that comes or goes, what is the same on both sides.
    mono_buf: [BLOCK_SIZE]f32 = undefined,
    /// The filter type fading out after a change of type, left and right.
    fade_buf: [BLOCK_SIZE]f32 = undefined,
    fade_buf_r: [BLOCK_SIZE]f32 = undefined,
    /// The state of the filter type that fades out, per voice, left and
    /// right (#539): the types share flt_state. Here and not in VoiceCold,
    /// whose layout the voice loop is sensitive to.
    flt_fade_state: [voice.MAX_VOICES][16]f64 = undefined,
    flt_fade_state_r: [voice.MAX_VOICES][16]f64 = undefined,
    /// The same for filter 2.
    two_fades: filter_two.Fades(voice.MAX_VOICES) = .{},
    /// Bit per piece of a voice's gear (see `Gear`) that has been built.
    gear_made: [voice.MAX_VOICES]u16 = [_]u16{0} ** voice.MAX_VOICES,
    /// Bit per piece that is in its start state for the note the voice
    /// plays, or in use by that note. Cleared when a note starts.
    gear_fresh: [voice.MAX_VOICES]u16 = [_]u16{0} ** voice.MAX_VOICES,
    /// Where the live source stood when the note of the voice began: its
    /// grains start there (at the start of the built-in material, if the
    /// note plays that).
    note_source_pos: [voice.MAX_VOICES]u32 = [_]u32{0} ** voice.MAX_VOICES,
    /// The note of the voice plays the built-in material, not the output of
    /// its layer (see `readers_alone`). Held until it ends: another source
    /// in the middle of a note would be a step.
    note_on_material: [voice.MAX_VOICES]bool = [_]bool{false} ** voice.MAX_VOICES,
    /// How far into the built-in material the voice's note has come. It goes
    /// on with the time; `live_write_pos` stands still where the layer is
    /// next to silent, and a quiet note read from there was flat.
    material_pos: [voice.MAX_VOICES]u32 = [_]u32{0} ** voice.MAX_VOICES,
    /// How far the fade of a voice that has to end now has come: 0, it is
    /// not fading; 1, the fade is over (see envelope.choke_gain). A key
    /// struck again, a voice that gives way to a new note and a choke end a
    /// voice this way instead of from one sample to the next.
    choke_pos: [voice.MAX_VOICES]f32 = [_]f32{0.0} ** voice.MAX_VOICES,
    /// The age (VoiceCold.age) of the note each voice last started: another
    /// age in the pool is a new note.
    note_age: [voice.MAX_VOICES]u32 = [_]u32{vm.NO_NOTE_AGE} ** voice.MAX_VOICES,
    /// Whether the note of a voice has sounded, and in the middle or with two
    /// sides. Two sides stay until the note ends (see part_voice).
    voice_width: [voice.MAX_VOICES]VoiceWidth = [_]VoiceWidth{.new} ** voice.MAX_VOICES,
    /// What is left (in samples) of the block's length that a note let go
    /// before it sounded gets; 0 for every other voice.
    sound_left: [voice.MAX_VOICES]u16 = [_]u16{0} ** voice.MAX_VOICES,
    /// The host's id of the note each key holds (-1: none), so that a choke
    /// by id finds what the key started in the chord memory or the arpeggiator.
    key_note_id: [128]i32 = [_]i32{-1} ** 128,
    /// The channel of the host's note that holds each key (-1: not known).
    key_channel: [128]i16 = [_]i16{-1} ** 128,
    /// The channel of the host's note being dispatched (-1: none).
    pending_host_channel: i16 = -1,
    /// The layers each key was struck in, one bit a layer (WP-499).
    key_layers: [128]u8 = [_]u8{0} ** 128,
    /// The sustain pedal (CC 64) is down; keys let go while it is are in
    /// `sustained` and go when it comes up (#533).
    sustain_down: bool = false,
    sustained: [128]bool = [_]bool{false} ** 128,
    /// Tests: put all gear of a voice into its start state when a note
    /// begins, as the engine did for every note before. The reference for
    /// doing it only to what the note uses.
    eager_gear: bool = false,
    /// `granular_seed` is computed, and the live source of every layer holds
    /// it wherever the layer's output has not been written.
    granular_seeded: bool = false,
    /// The tuning (#535, microtuning.zig): what the UI and a state set, the
    /// keys as they play. Some 20 KB, read when a note starts: last, behind
    /// the fields every block reads.
    tuning: microtuning.Tuning,
    /// Tests: lets the test allocator notice an engine that is never destroyed.
    leak_canary: if (builtin.is_test) ?*u8 else void = if (builtin.is_test) null else {},

    /// A voice comes to its filters, by a note that begins or out of a
    /// bypass. A change of the part's filters may be fading already, and then
    /// what fades out starts in this voice at rest as well: it went on from
    /// where a fade of the note before had left it.
    fn filter_fades_begin(self: *Engine, voice_idx: usize) void {
        self.flt_fade_state[voice_idx] = .{0.0} ** 16;
        self.flt_fade_state_r[voice_idx] = .{0.0} ** 16;
        self.two_fades.note_begins(voice_idx);
    }

    /// Allocate and initialize an engine.
    ///
    /// The memory comes from the kernel as zero pages and only what is not
    /// zero is written, so most of the 42 MB is not resident afterwards. The
    /// gear of the voices, delay, reverb and the source of the granular
    /// engines are built at their first use. The engine is complete and
    /// plays the same either way, but a real-time thread must neither build
    /// state nor take page faults: call `prepare_realtime` before its first
    /// block.
    pub fn create(allocator: std.mem.Allocator, sample_rate: f32) !*Engine {
        const self = try zero_pages.create(Engine);
        errdefer zero_pages.destroy(Engine, self);
        try self.create_regions();
        errdefer self.destroy_regions();
        try self.init_state(sample_rate);
        self.wt_factory = try shared_wavetables.factory();
        for (&self.parts) |*part| part.wt_engine = self.wt_factory.?;
        const genome_default = try genome_mod.shared.defaultTable();
        for (&self.parts) |*part| part.genome.init(genome_default);
        if (builtin.is_test) {
            self.leak_canary = try allocator.create(u8);
        } else {
            // Without the worker the factory table stays the only one.
            for (&self.parts) |*part| {
                part.user_wavetable.start_worker() catch {};
                part.genome.wavetable.start_worker() catch {};
            }
        }
        return self;
    }

    const UnisonEdgePool = [unison_edges.POOL_VOICES][voice.OSC_COUNT]unison_edges.UnisonEdges;

    /// The regions of their own beside the engine (zero pages, like it):
    /// the oscillator scope and the unison's warp paths.
    pub fn create_regions(self: *Engine) !void {
        self.osc_scope = try zero_pages.create(osc_scope_mod.OscScope);
        errdefer zero_pages.destroy(osc_scope_mod.OscScope, self.osc_scope);
        self.unison_edge_pool = try zero_pages.create(UnisonEdgePool);
        errdefer zero_pages.destroy(UnisonEdgePool, self.unison_edge_pool);
        self.unison_scratch = try zero_pages.create(unison_edges.Scratch);
        errdefer zero_pages.destroy(unison_edges.Scratch, self.unison_scratch);
        self.eq_far = try zero_pages.create(EqFar);
    }

    fn destroy_regions(self: *Engine) void {
        zero_pages.destroy(EqFar, self.eq_far);
        zero_pages.destroy(unison_edges.Scratch, self.unison_scratch);
        zero_pages.destroy(UnisonEdgePool, self.unison_edge_pool);
        zero_pages.destroy(osc_scope_mod.OscScope, self.osc_scope);
    }

    /// Everything about a new engine that is not zero. `self` is memory from
    /// `zero_pages`: what is not written here (the voice pool, the capture
    /// buffer, the pools behind `Gear`, the flags of what is built) is zero
    /// and is not touched.
    /// The parameters of a layer (0 is A, whose state holds the shared ones).
    pub fn layer_state(self: *Engine, layer: usize) *param.ParamState {
        return if (layer == 0) &self.param_state else &self.layer_params[layer - 1];
    }

    /// Where the recorder of a layer stands, for the UI (0 is A).
    pub fn rec_phase_of(self: *Engine, layer: usize) *std.atomic.Value(u32) {
        return if (layer == 0) &self.rec_phase_shown else &self.layer_rec_phases[layer - 1];
    }

    /// The scenes of a layer (0 is A).
    pub fn scenes_of(self: *Engine, layer: usize) *scenes.SceneManager {
        return if (layer == 0) &self.scene_manager else &self.layer_scenes[layer - 1];
    }

    /// The scenes of every layer, A first.
    pub fn layer_scene_managers(self: *Engine) [param.LAYER_COUNT]*scenes.SceneManager {
        var managers: [param.LAYER_COUNT]*scenes.SceneManager = undefined;
        for (&managers, 0..) |*sm, layer| sm.* = self.scenes_of(layer);
        return managers;
    }

    /// A worker for the scenes of every layer, each on its layer's
    /// parameters. The notifier is told which layer's state it is.
    pub fn start_scene_workers(self: *Engine, notifier: scenes.SceneStateNotifier) !void {
        errdefer self.stop_scene_workers();
        for (0..param.LAYER_COUNT) |layer| try self.scenes_of(layer).start_worker(self.layer_state(layer), notifier);
    }

    pub fn stop_scene_workers(self: *Engine) void {
        for (0..param.LAYER_COUNT) |layer| self.scenes_of(layer).stop_worker();
    }

    /// Stop the scene workers while their scenes are rewritten (loading a
    /// state, #537): they read the scenes as they morph. Returns whether
    /// they ran, for `resume_scene_workers`.
    pub fn pause_scene_workers(self: *Engine) bool {
        var ran = false;
        for (0..param.LAYER_COUNT) |layer| {
            if (self.scenes_of(layer).worker_thread != null) ran = true;
        }
        if (ran) self.stop_scene_workers();
        return ran;
    }

    /// Start the scene workers again as they ran before `pause_scene_workers`.
    pub fn resume_scene_workers(self: *Engine, ran: bool) void {
        if (ran) self.start_scene_workers(self.scenes_of(0).notifier) catch {};
    }

    /// The parameters of every layer, A first.
    pub fn layer_states(self: *Engine) [param.LAYER_COUNT]*param.ParamState {
        var states: [param.LAYER_COUNT]*param.ParamState = undefined;
        for (&states, 0..) |*state, layer| state.* = self.layer_state(layer);
        return states;
    }

    /// One of the sounds. Read its fields through this pointer (or `&parts[i]`):
    /// `engine.parts[i].field` loads the whole part, megabytes, onto the
    /// stack before it takes the field.
    pub fn part_at(self: anytype, index: usize) @TypeOf(&self.parts[0]) {
        return &self.parts[index];
    }

    pub fn init_state(self: *Engine, sample_rate: f32) !void {
        self.vocoder_taps = try dispersion_mod.for_rate(sample_rate);
        // The band-limited tables of the oscillators, once in the process,
        // before any audio thread reads them (#530).
        oscillator.init_tables();
        self.voice_manager = vm.VoiceManager.init(&self.voice_pool, sample_rate);
        self.param_state.init();
        for (&self.layer_params, 1..) |*state, layer| state.init_of(layer);
        self.force_per_sample_filter_params = false;
        self.force_voice_ramps = false;
        // WP-193: SceneManager ist default-init ({}), Worker wird extern gestartet.
        // Every default of a SceneManager is zero bytes (scenes.zig tests it):
        // on the zero pages of a new engine only the layer is written. `.{}`
        // wrote four managers whole, pages a new engine never needs (WP-090).
        for (&self.layer_scenes, 1..) |*sm, layer| sm.layer = @intCast(layer);
        self.envelopes = [_]envelope.Envelope{.{}} ** voice.MAX_VOICES;
        // What a voice has of its own (#541): zero is no key held in mono,
        // no MPE key, no note pending; only what is not zero is written.
        self.voice_mod.init(sample_rate);
        self.mod_shapes.init();
        self.tuning.init();
        self.voice_manager.key_hz = &self.tuning.keys.hz;
        self.voice_manager.heard = &self.note_age;
        self.voice_mod.keys = &self.tuning.keys;
        self.seq_patterns.init();
        for (&self.seq_shown) |*a| a.* = std.atomic.Value(u32).init(std.math.maxInt(u32));
        for (&self.mseg_shown) |*row| for (row) |*a| {
            a.* = std.atomic.Value(u32).init(@bitCast(@as(f32, -1.0)));
        };
        self.mpe = .{};
        self.velocity_fine = -1.0;
        self.pending_channel = voice_mod_mod.NO_CHANNEL;
        self.pending_host_channel = -1;
        self.choke_pos = [_]f32{0.0} ** voice.MAX_VOICES;
        self.note_age = [_]u32{vm.NO_NOTE_AGE} ** voice.MAX_VOICES;
        self.sound_left = [_]u16{0} ** voice.MAX_VOICES;
        self.key_note_id = [_]i32{-1} ** 128;
        self.key_channel = [_]i16{-1} ** 128;
        self.key_layers = [_]u8{0} ** 128;
        self.sustain_down = false;
        self.sustained = [_]bool{false} ** 128;
        self.sample_rate = sample_rate;
        self.voice_buf = [_]f32{0.0} ** BLOCK_SIZE;
        self.voice_buf_r = [_]f32{0.0} ** BLOCK_SIZE;
        self.osc_buf = [_]f32{0.0} ** BLOCK_SIZE;
        self.filter_buf = [_]f32{0.0} ** BLOCK_SIZE;
        self.filter_buf_r = [_]f32{0.0} ** BLOCK_SIZE;
        self.output_buses = .{};
        self.stretch_buses = .{};
        self.outputs_in_use = 1;
        self.error_queue = null;
        self.eq_far.eq = eq_mod.EQ.init(sample_rate);
        self.eq_l = eq_classic_mod.EQ.init(sample_rate);
        self.eq_r = eq_classic_mod.EQ.init(sample_rate);
        self.eq_analog = false;
        self.eq_far.bus_lines = [_]EqLine{.{}} ** (OUTPUT_BUS_COUNT - 1);
        self.eq_far.bus_lines_hold = false;
        self.output_stage = .{};
        self.mix_alpha = glide_mod.alpha(f32, MIX_CONTROL_PERIOD, MIX_SMOOTH_S, sample_rate);
        self.gain_glide.put(1.0);
        self.gain_down_alpha = glide_mod.alpha(f32, MIX_CONTROL_PERIOD, GAIN_DOWN_S, sample_rate);
        self.gain_up_alpha = glide_mod.alpha(f32, MIX_CONTROL_PERIOD, GAIN_UP_S, sample_rate);
        self.quiet_before = true;
        // A new engine is zero pages (Engine.create): only what is not zero is written.
        self.midi_learn.init_on_zero();
        self.osc_scope.init_on_zero();
        // A new engine is zero pages: the defaults of the fields are not
        // there. The standalone published nothing the audio thread set
        // (learned controllers, automation) with this left at false.
        self.publish_each_block = true;
        self.bpm = 120.0;
        // The engine's memory comes zeroed: what does not begin at zero is set here.
        self.rec_phase_shown.store(@bitCast(@as(f32, -1.0)), .release);
        for (&self.layer_rec_phases) |*phase| phase.* = std.atomic.Value(u32).init(@bitCast(@as(f32, -1.0)));
        self.tempo_shown.store(@bitCast(@as(f32, 120.0)), .release);
        self.last_aftertouch = 0.0;
        self.pitch_bend = 0.0;
        self.pitch_bend_now = 0.0;
        self.mod_wheel = 0.0;
        self.mod_wheel_now = 0.0;
        self.mod_wheel_coarse = 0;
        self.mod_wheel_fine = 0;
        self.mod_wheel_has_fine = false;
        self.init_param_path();
        self.drift.init();
        for (&self.parts, 0..) |*part, index| self.init_part(part, index, sample_rate);
    }

    /// Everything about a new part that is not zero.
    fn init_part(self: *Engine, part: *Part, index: usize, sample_rate: f32) void {
        part.index = @intCast(index);
        // What a key asks before the first block (whether the layer plays
        // it) is read here; the first block copies the state again.
        self.layer_state(index).copy_latest(&part.params_local);
        part.ran = index == 0;
        part.was_on = index == 0;
        part.rings = false;
        part.chain_rests = true;
        part.width_target = 1.0;
        part.quiet_before = true;
        // Nothing has sounded yet: the first block puts what glides on its
        // value, as after a pause. It used to glide from the defaults, and
        // the first note of a bounce from sample 0 swept the filter.
        part.rest_snap_pending = true;
        part.env_follower = env_follow_mod.EnvFollower.init(10.0, 100.0, sample_rate);
        part.env_follow_value = 0.0;
        part.level_glide.put(1.0);
        part.balance_l = 1.0;
        part.balance_r = 1.0;
        part.level_mod_prev = 1.0;
        part.pan_mod_prev = 0.0;
        part.fx_order = FX_ORDER_DEFAULT;
        part.fx_order_next = FX_ORDER_DEFAULT;
        part.fx_switch = .none;
        part.fx_switch_at = 0.0;
        part.fx_order_number = 0.0;
        // A new engine is zero pages: the delay lines are left as they are.
        part.chorus.init_on_zero(.chorus);
        part.chorus_resting = true;
        part.phaser = fx_phaser_mod.Phaser.init();
        part.phaser_resting = true;
        part.formant = fx_formant_mod.Formant.init();
        // The vocoder is made with the delay and reverb (make_fx); until then
        // it is zero pages, and so it rests (`awake`).
        part.formant_resting = true;
        part.fx_distortion.init_on_zero();
        part.dly_glide = .{};
        part.rev_glide = .{};
        part.dly_onset = .{};
        part.rev_onset = .{};
        part.delay_resting = true;
        part.reverb_resting = true;
        part.reverb_last_type = -1.0;
        // The motion waits for the first note, as after a System Reset.
        part.motion_waits = true;
        part.last_velocity = 0.0;
        part.last_key = 60;
        part.audio_rate = .{};
        part.lfo_pool = lfo_mod.LFOPool.init_for(index);
        part.lfo_bufs = std.mem.zeroes([4][BLOCK_SIZE]f32);
        part.lfo_values = [_]f32{0.0} ** 4;
        part.chaos_osc = chaos_mod.ChaosOsc.init(.lorenz);
        part.chaos_value = 0.0;
        part.mod_sources_used = 0;
        part.recorder = .{};
        part.rec_values = null;
        // Zero pages have no seed, and xorshift stays at 0: until the first
        // reset the random order played the lowest key alone, and no step was
        // ever left out.
        part.arp.reset_chance();
        part.chord = .{};
        part.chord_on = false;
        part.chord_asked = [_]u8{0} ** 128;
        part.chord_started_count = [_]u8{0} ** 128;
        part.pitch_mod_prev = 1.0;
        part.wt_mod_prev = 0.0;
        part.mod_matrix = mod_matrix_mod.ModMatrix.init();
        part.mod_targets = [_]f32{0.0} ** 8;
        part.mod_cutoff_prev = 0.0;
        part.mod_reso_prev = 0.0;
        part.mod_morph_prev = 0.0;
        part.filter_mix = 1.0;
        part.filter_mix_to = 1.0;
        part.stereo_width = 1.0;
        init_filter_smoothers(part, sample_rate);
    }

    /// The voice of the newest note that sounds (NO_SCOPE_VOICE: none); the
    /// scopes follow its note.
    noinline fn newest_voice(self: *Engine) usize {
        var age: u32 = osc_scope_mod.NO_TAP;
        var found: usize = NO_SCOPE_VOICE;
        for (&self.voice_pool.hot, &self.voice_pool.cold, 0..) |*hot, *cold, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (hot.active[si] and cold.age[si] < age) {
                    age = cold.age[si];
                    found = ci * voice.CHUNK_SIZE + si;
                }
            }
        }
        self.osc_scope.follow(age);
        return found;
    }

    /// Get ready for a real-time thread: build what is otherwise built at
    /// its first use and make every page of the engine resident, so that
    /// the audio thread neither computes start states nor takes page faults.
    /// Changes nothing about what the engine plays. Takes milliseconds: call
    /// it before the first block, from a thread that may block.
    pub fn prepare_realtime(self: *Engine) void {
        if (!self.granular_seeded) self.seed_granular();
        for (&self.parts) |*part| {
            if (!part.fx_made) self.make_fx(part);
        }
        for (0..voice.MAX_VOICES) |voice_idx| {
            for (0..Gear.count) |index| {
                const bit = @as(u16, 1) << @intCast(index);
                if (self.gear_made[voice_idx] & bit == 0) self.build_gear(voice_idx, bit);
            }
        }
        zero_pages.populate(Engine, self);
        zero_pages.populate(osc_scope_mod.OscScope, self.osc_scope);
        zero_pages.populate(UnisonEdgePool, self.unison_edge_pool);
        zero_pages.populate(unison_edges.Scratch, self.unison_scratch);
        zero_pages.populate(EqFar, self.eq_far);
    }

    /// Delay (2 MB of lines) and reverb, before the first block that runs the effects.
    pub noinline fn make_fx(self: *Engine, part: *Part) void {
        part.reverb = reverb_fdn.FdnReverb.init();
        part.delay_stereo = delay_mod.StereoDelay.init(self.sample_rate);
        part.vocoder.init(self.sample_rate, self.vocoder_taps);
        part.fx_made = true;
    }

    /// Bring a piece of the gear of a voice into its start state, unless the
    /// note the voice plays has done so already.
    inline fn gear(self: *Engine, voice_idx: usize, bit: u16) void {
        if (self.gear_fresh[voice_idx] & bit == 0) self.refresh_gear(voice_idx, bit);
    }

    /// Filter 1 of a voice on one channel, with the drive of the filter
    /// section (see FilterDrive). With the drive at rest this is
    /// run_filter_channel_at_rest and nothing else: the driven case lives in
    /// a function of its own that is not inlined. Folded into the one
    /// function (a buffer for the driven sound, or the sound driven in
    /// place in `out`), the drive cost the loop over the voices 3 to 11 %
    /// while it was at rest (measured against main, 2026-11-25).
    inline fn run_filter_channel(
        self: *Engine,
        algo: voice.FilterAlgorithm,
        c: FilterChannelCtx,
        in: []const f32,
        out: []f32,
        state: *[16]f64,
        comb: *comb_mod.CombFilter,
        formant: *formant_mod.FormantFilter,
        voice_idx: usize,
        left: bool,
    ) void {
        if (c.drive_buf[0] > FilterDrive.REST or c.drive_buf[c.frames - 1] > FilterDrive.REST or FilterDrive.has_headroom(algo)) {
            @branchHint(.unlikely);
            self.run_filter_channel_driven(algo, &c, in, out, state, comb, formant, voice_idx, left);
        } else {
            self.run_filter_channel_at_rest(algo, c, in, out, state, comb, formant, voice_idx, left);
        }
    }

    /// The sound goes into the filter up to 18 dB hotter through a soft
    /// clip, and what comes out is turned down by as much as it got louder.
    noinline fn run_filter_channel_driven(
        self: *Engine,
        algo: voice.FilterAlgorithm,
        c: *const FilterChannelCtx,
        in: []const f32,
        out: []f32,
        state: *[16]f64,
        comb: *comb_mod.CombFilter,
        formant: *formant_mod.FormantFilter,
        voice_idx: usize,
        left: bool,
    ) void {
        const frames = c.frames;
        var driven: [BLOCK_SIZE]f32 = undefined;
        const from = FilterDrive.at(c.drive_buf[0], algo);
        const to = FilterDrive.at(c.drive_buf[frames - 1], algo);
        // The room the type's own saturation is given (has_headroom): it
        // goes in that much lower and comes out that much higher.
        const room_from = FilterDrive.headroom(algo, c.drive_buf[0], c.reso_buf[0]);
        const room_to = FilterDrive.headroom(algo, c.drive_buf[frames - 1], c.reso_buf[frames - 1]);
        const per_frame = 1.0 / @as(f32, @floatFromInt(frames));
        var gain = from.gain;
        const gain_step = (to.gain - from.gain) * per_frame;
        var room = room_from;
        const room_step = (room_to - room_from) * per_frame;
        for (in[0..frames], driven[0..frames]) |x, *d| {
            gain += gain_step;
            room += room_step;
            d.* = FilterDrive.into(x, gain) * room;
        }
        self.run_filter_channel_at_rest(algo, c.*, driven[0..frames], out, state, comb, formant, voice_idx, left);
        const back_from = from.back / room_from;
        const back_to = to.back / room_to;
        const back_step = (back_to - back_from) * per_frame;
        var back = back_from;
        for (out[0..frames]) |*y| {
            back += back_step;
            y.* *= back;
        }
    }

    /// The place the oscillators give a mono voice: their places, weighted
    /// by their levels.
    inline fn oscillators_place(levels: [3]f32, left: [3]f32, right: [3]f32) [2]f32 {
        const total = levels[0] + levels[1] + levels[2];
        if (!(total > 0.001)) return .{ left[0], right[0] };
        const inv_total = 1.0 / total;
        return .{
            (levels[0] * left[0] + levels[1] * left[1] + levels[2] * left[2]) * inv_total,
            (levels[0] * right[0] + levels[1] * right[1] + levels[2] * right[2]) * inv_total,
        };
    }

    /// Whether filter 1 runs at the drive's rest this block (what
    /// run_filter_channel decides).
    inline fn filter_at_rest(algo: voice.FilterAlgorithm, c: *const FilterChannelCtx) bool {
        return !(c.drive_buf[0] > FilterDrive.REST or c.drive_buf[c.frames - 1] > FilterDrive.REST or FilterDrive.has_headroom(algo));
    }

    /// The ladder of filter 1 on the left and the right of a voice at once,
    /// in the two lanes of a vector: the coefficients are the
    /// same for both, the chains independent.
    inline fn run_ladder_pair(self: *Engine, c: FilterChannelCtx, in_l: []const f32, in_r: []const f32, out_l: []f32, out_r: []f32, state_l: *[16]f64, state_r: *[16]f64) void {
        var lanes = ladder_mod.Lanes(2).load(.{ state_l, state_r });
        for (0..c.frames) |i| {
            const coeffs = if (c.kt_once) c.kt_ladder else if (c.keytrack_amt > 0.0)
                ladder_mod.make_coeffs(std.math.clamp(c.cutoff_buf[i] * c.keytrack_ratio, 20.0, 20000.0), c.reso_buf[i], self.sample_rate)
            else
                c.ladder_coeffs_buf[i];
            const y = lanes.step(.{ in_l[i], in_r[i] }, ladder_mod.LaneCoeffs(2).splat(coeffs));
            out_l[i] = y[0];
            out_r[i] = y[1];
        }
        lanes.store(.{ state_l, state_r });
    }

    /// Filter 1 of a voice on one channel: `algo` from `in` into `out`, with
    /// the channel's state and its comb and formant pools. Called for the
    /// type in effect, and while a change of type fades for the type that was
    /// on the copy of its state (#539). Only the left marks the pools in use.
    inline fn run_filter_channel_at_rest(
        self: *Engine,
        algo: voice.FilterAlgorithm,
        c: FilterChannelCtx,
        in: []const f32,
        out: []f32,
        state: *[16]f64,
        comb: *comb_mod.CombFilter,
        formant: *formant_mod.FormantFilter,
        voice_idx: usize,
        left: bool,
    ) void {
        // `c` by value: through a pointer, while `out` was written, its values
        // were loaded again each sample (+4 % for engine.process, 8 voices).
        const frames = c.frames;
        switch (algo) {
            .svf => {
                // SVF uses sample-accurate coeff trajectories to avoid 128-sample zipper steps.
                for (in[0..frames], out[0..frames], 0..) |s_in, *s_out, i| {
                    const coeffs = if (c.kt_once) c.kt_svf else if (c.keytrack_amt > 0.0)
                        filter.make_voice_coeffs(std.math.clamp(c.cutoff_buf[i] * c.keytrack_ratio, 20.0, 20000.0), c.reso_buf[i], self.sample_rate)
                    else
                        c.svf_coeffs_buf[i];
                    s_out.* = filter.process_sample_at(s_in, &state[0], &state[1], coeffs, c.svf_sub_mode, c.morph_buf[i]);
                }
            },
            .ladder => {
                const ladder_state: *[4]f64 = state[0..4];
                for (in[0..frames], out[0..frames], 0..) |s_in, *s_out, i| {
                    const coeffs = if (c.kt_once) c.kt_ladder else if (c.keytrack_amt > 0.0)
                        ladder_mod.make_coeffs(std.math.clamp(c.cutoff_buf[i] * c.keytrack_ratio, 20.0, 20000.0), c.reso_buf[i], self.sample_rate)
                    else
                        c.ladder_coeffs_buf[i];
                    s_out.* = ladder_mod.process_sample(s_in, ladder_state, coeffs);
                }
            },
            .diode, .k35, .sallen_key => run_stepless_filter(
                algo,
                in[0..frames],
                out[0..frames],
                state,
                c.cutoff_buf[0..frames],
                c.reso_buf[0..frames],
                c.keytrack_ratio,
                c.params_moving,
                self.sample_rate,
            ),
            .comb => {
                // Comb: the cutoff is the frequency of its resonance, per
                // sample and with key tracking like the SVF. The delay used
                // to be a whole number of samples set once per block: the
                // resonance sat up to a semitone off and a sweep moved in
                // steps (see comb_filter.zig, tuned comb).
                var comb_freq: [BLOCK_SIZE]f32 = undefined;
                for (comb_freq[0..frames], c.cutoff_buf[0..frames]) |*freq, base_cutoff| {
                    freq.* = std.math.clamp(base_cutoff * c.keytrack_ratio, 20.0, 20000.0);
                }
                // Comb feedback: map reso 0..1 → 0..0.82 (Plan B.4: start 0.70-0.82)
                if (left) self.gear(voice_idx, Gear.comb);
                comb.set_feedback(c.reso * 0.82);
                // Morph is the character of the comb: the damping of its
                // loop, from the metallic comb at 0 to a string that loses
                // its highs. Drive pushes the loop into its saturation.
                comb.process_block_tuned(in[0..frames], out[0..frames], comb_freq[0..frames], c.morph_buf[0..frames], c.filter_drive, self.sample_rate);
            },
            .formant => {
                // Formant: the morph is the vowel (A 0, E 0.25, I 0.5, O 0.75,
                // U 1), the cutoff where the formants stand (1 kHz as sung, a
                // third of its octaves), the resonance their sharpness (WP-513;
                // see formant_filter.zig).
                const formant_exciter_gain: f32 = if (c.noise) 0.34 else 0.28;
                if (left) self.gear(voice_idx, Gear.formant_filter);
                if (left) self.formant_track.set(.{
                    .morph = c.morph_buf[0..frames],
                    .cutoff = c.cutoff_buf[0..frames],
                    .ratio = c.keytrack_ratio,
                    .reso = c.reso_buf[0..frames],
                }, self.sample_rate);
                formant.run(in[0..frames], out[0..frames], formant_exciter_gain, &self.formant_track);
            },
            .phaser => {
                // Phaser8: use the state's [0..15] as 8 stages × 2 state vars
                var phaser_inst = phaser_mod.Phaser8.init(self.sample_rate);
                phaser_inst.z1 = state[0..8].*;
                phaser_inst.z2 = state[8..16].*;
                phaser_inst.set_base_freq(c.voice_cutoff);
                phaser_inst.resonance = c.reso;
                phaser_inst.set_mix(0.85);
                phaser_inst.set_frequency(c.voice_cutoff);
                // Its cutoff and resonance sample by sample while they move,
                // as the SVF follows them: once a block they stepped at the
                // block's edges, and where those fell in a note depended on
                // when the note came (#513: phaser_motion_pad with its LFO,
                // two takes apart). At rest, once a block as before.
                // The part's coefficients, worked out once for its voices
                // (as the SVF's); with key tracking or a filter of the
                // voice's own, the voice's.
                if (c.params_moving) {
                    if (c.phaser_coeffs_buf) |shared| {
                        for (in[0..frames], out[0..frames], shared[0..frames]) |s_in, *s_out, k| {
                            phaser_inst.coeffs = k;
                            s_out.* = phaser_inst.process_sample_static(s_in);
                        }
                    } else for (in[0..frames], out[0..frames], c.cutoff_buf[0..frames], c.reso_buf[0..frames]) |s_in, *s_out, f, q| {
                        phaser_inst.resonance = q;
                        phaser_inst.set_frequency(std.math.clamp(f * c.keytrack_ratio, 20.0, 20000.0));
                        s_out.* = phaser_inst.process_sample_static(s_in);
                    }
                } else for (in[0..frames], out[0..frames]) |s_in, *s_out| {
                    s_out.* = phaser_inst.process_sample_static(s_in);
                }
                state[0..8].* = phaser_inst.z1;
                state[8..16].* = phaser_inst.z2;
            },
        }
    }

    /// Whether a warp path of the voice still sounds (warp_edges.zig, unison_edges.zig).
    pub noinline fn warp_path_runs(self: *const Engine, voice_idx: usize) bool {
        for (&self.edge_pool[voice_idx]) |*path| if (path.running) return true;
        if (voice_idx < unison_edges.POOL_VOICES) {
            for (&self.unison_edge_pool[voice_idx]) |*path| if (path.running) return true;
        }
        return false;
    }

    /// The first samples of the note went by without its warp paths.
    noinline fn warp_paths_begun(self: *Engine, voice_idx: usize) void {
        for (&self.edge_pool[voice_idx]) |*path| path.fresh = false;
        if (voice_idx < unison_edges.POOL_VOICES) {
            for (&self.unison_edge_pool[voice_idx]) |*path| path.fresh = false;
        }
    }

    /// #545: delays the mix of the oscillators of a voice at High or Ultra by
    /// the latency of its note, and replaces oscillator 1 in it by the one
    /// warped at twice or four times the rate, which comes out exactly that
    /// late. The mix holds oscillator 1 unwarped, `os_raw_buf` the same
    /// before its level and pan, `gain_l`/`gain_r` say how it went in.
    noinline fn align_oscillators(
        self: *Engine,
        voice_idx: usize,
        frames: usize,
        stereo: bool,
        run_os: bool,
        slots: [voice.WARP_SLOT_COUNT]voice.WarpSlotState,
        ramp: ?*const [BLOCK_SIZE][voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState,
        gain_l: f32,
        gain_r: f32,
        dc_guard: bool,
    ) void {
        const al = &self.os_align[voice_idx];
        const d: usize = self.os_latency[voice_idx];
        const n = frames;
        const t = OsAlign.DRY_TAIL;
        // Oscillator 1 before its warp: the recent past, then this block.
        var dry: [OsAlign.DRY_TAIL + BLOCK_SIZE]f32 = undefined;
        @memcpy(dry[0..t], &al.dry);
        @memcpy(dry[t..][0..n], self.os_raw_buf[0..n]);
        @memcpy(&al.dry, dry[n..][0..t]);

        oversampling.delay_block(&al.mix_l, self.voice_buf[0..n], d);
        if (stereo) {
            oversampling.delay_block(&al.mix_r, self.voice_buf_r[0..n], d);
        } else {
            // While the mix is mono the right half follows the left, so it is
            // there should the voice turn stereo.
            al.mix_r = al.mix_l;
        }

        const was_running = self.os_running[voice_idx];
        const unwarped = [_]voice.WarpSlotState{.{}} ** voice.WARP_SLOT_COUNT;
        // The DC guard of this block, for what the warp adds.
        const guard_now = run_os and dc_guard;
        if (run_os or was_running) {
            // Off in this block: what the warp made of the last samples of the
            // block before is still in the filters and belongs to the first d
            // samples here, so the path runs once more, with oscillator 1 as it
            // went in then and the new samples unwarped. It used to stop at
            // once, and the warp went before it was due.
            var use_slots = slots;
            var g_l = gain_l;
            var g_r = gain_r;
            if (run_os) {
                al.gain_l = gain_l;
                al.gain_r = gain_r;
            } else {
                use_slots = unwarped;
                g_l = al.gain_l;
                g_r = al.gain_r;
            }
            const os = &self.os_pool[voice_idx];
            const four = d == oversampling.LATENCY_4X;
            var wet: [BLOCK_SIZE]f32 = undefined;
            if (!was_running) {
                // On in this block: the filters take up the recent past as if
                // they had run all along, unwarped, as the mix had it. They used
                // to start from nothing while the dry oscillator left the mix at
                // once, and oscillator 1 went missing for their length.
                self.gear(voice_idx, Gear.oversampler);
                os.reset();
                al.warp_now = unwarped;
                al.before_left = 0;
                self.oversample_warp(os, four, al, dry[t - oversampling.PRIME_LEN .. t], wet[0..oversampling.PRIME_LEN], null);
                al.dc_x = 0.0;
                al.dc_y = 0.0;
                al.dc_guard = false;
            }
            // While an amount glides the samples at the high rate follow it
            // sample by sample (oversample_warp); a warp off goes as below.
            const use_ramp = if (run_os) ramp else null;
            // A new warp starts at the sample at the high rate that stands for
            // the first input of this block: as at Eco, a latency later.
            if (use_ramp == null and !std.meta.eql(use_slots, al.warp_now)) {
                al.warp_before = al.warp_now;
                al.warp_now = use_slots;
                al.before_left = if (four) oversampling.UP_LATENCY_4X else oversampling.UP_LATENCY_2X;
            }
            self.oversample_warp(os, four, al, dry[t..][0..n], wet[0..n], use_ramp);
            const dc_r = dc_block.keep_for(5.0, self.sample_rate);
            for (0..n) |i| {
                // What the warp makes of oscillator 1, d samples ago as the mix.
                var delta = wet[i] - dry[t + i - d];
                // The guard of the block the sample comes from.
                if (if (i < d) al.dc_guard else guard_now) {
                    const hp = dc_block.step(f32, delta, &al.dc_x, &al.dc_y, dc_r);
                    delta = hp;
                }
                self.voice_buf[i] += delta * g_l;
                if (stereo) self.voice_buf_r[i] += delta * g_r;
            }
        }
        al.dc_guard = guard_now;
        self.os_running[voice_idx] = run_os;
    }

    /// Oscillator 1 up to twice or four times the rate, through the warps of
    /// the voice, and down again (`out` as long as `in`). The warps: with a
    /// ramp (an amount gliding) those of the input each sample at the high
    /// rate stands for, a latency of the upsampler later, as at Eco; without,
    /// al.warp_before for the first al.before_left samples there, then
    /// al.warp_now.
    fn oversample_warp(
        self: *Engine,
        os: *oversampling.Oversampler4x,
        four: bool,
        al: *OsAlign,
        in: []const f32,
        out: []f32,
        ramp: ?*const [BLOCK_SIZE][voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState,
    ) void {
        const up = if (four) self.os_up4_buf[0 .. in.len * 4] else self.os_up2_buf[0 .. in.len * 2];
        if (four) os.upsample_4x(in, up) else os.upsample_2x_only(in, up);
        if (ramp) |r| {
            const lat: isize = @intCast(if (four) oversampling.UP_LATENCY_4X else oversampling.UP_LATENCY_2X);
            const factor: isize = if (four) 4 else 2;
            for (up, 0..) |*x, j| {
                // The input this sample stands for: of this block, or of the tail.
                const q = @divFloor(@as(isize, @intCast(j)) - lat, factor);
                const slots = if (q >= 0) r[@intCast(q)][0] else al.warp_tail[@intCast(@as(isize, OsAlign.WARP_TAIL) + q)];
                x.* = apply_wave_warp_slots(slots, x.*);
            }
            al.push_tail_ramp(in.len, r);
            // Where the ramp ends is the warp in effect.
            al.warp_now = r[in.len - 1][0];
            al.before_left = 0;
        } else {
            const k = @min(al.before_left, up.len);
            for (up[0..k]) |*x| x.* = apply_wave_warp_slots(al.warp_before, x.*);
            for (up[k..]) |*x| x.* = apply_wave_warp_slots(al.warp_now, x.*);
            al.before_left -= k;
            al.push_tail_slots(in.len, al.warp_now);
        }
        if (four) os.downsample_4x(up, out) else os.downsample_2x_only(up, out);
    }

    /// A voice that sounded in the middle has two sides from here on: a
    /// second oscillator came in, or a unison. In the middle its place comes
    /// behind the filters, at the sides before them. So what the filters hold
    /// is taken to each side as the sound itself was. (The left went on with
    /// what it held, 3 dB too much, and the right from nothing: a click.)
    noinline fn part_voice(self: *Engine, voice_idx: usize, cold: *voice.VoiceCold, si: usize, to_left: f32, to_right: f32, two: *const filter_two.Block, fading: bool) void {
        const l: f64 = to_left;
        const r: f64 = to_right;
        self.two_fades.part(voice_idx, two, .{ &cold.flt2_state[si], &cold.flt2_state_r[si] }, .{ to_left, to_right });
        for (&cold.flt_state[si], &cold.flt_state_r[si]) |*a, *b| {
            b.* = a.* * r;
            a.* *= l;
        }
        if (fading) for (&self.flt_fade_state[voice_idx], &self.flt_fade_state_r[voice_idx]) |*a, *b| {
            b.* = a.* * r;
            a.* *= l;
        };
        cold.mix_dc_x_r[si] = cold.mix_dc_x_l[si] * to_right;
        cold.mix_dc_y_r[si] = cold.mix_dc_y_l[si] * to_right;
        cold.mix_dc_x_l[si] *= to_left;
        cold.mix_dc_y_l[si] *= to_left;
        if (self.os_latency[voice_idx] > 0) {
            const al = &self.os_align[voice_idx];
            for (&al.mix_l, &al.mix_r) |*a, *b| {
                b.* = a.* * to_right;
                a.* *= to_left;
            }
            al.gain_r = al.gain_l * to_right;
            al.gain_l *= to_left;
        }
        const gear_used = self.gear_fresh[voice_idx];
        if (gear_used & Gear.comb != 0) self.comb_pool[voice_idx].part(&self.comb_pool_r[voice_idx], to_left, to_right);
        if (gear_used & Gear.formant_filter != 0) self.formant_pool[voice_idx].part(&self.formant_pool_r[voice_idx], to_left, to_right);
    }

    noinline fn build_gear(self: *Engine, voice_idx: usize, bit: u16) void {
        switch (bit) {
            Gear.comb => {
                self.comb_pool[voice_idx] = comb_mod.CombFilter.init(comb_mod.MAX_DELAY - 1);
                self.comb_pool_r[voice_idx] = comb_mod.CombFilter.init(comb_mod.MAX_DELAY - 1);
            },
            Gear.formant_filter => {
                self.formant_pool[voice_idx] = formant_mod.FormantFilter.init(self.sample_rate);
                self.formant_pool_r[voice_idx] = formant_mod.FormantFilter.init(self.sample_rate);
            },
            Gear.fm => self.fm_pool[voice_idx] = [_]fm_mod.FmEngine{fm_mod.FmEngine.init(self.sample_rate)} ** 3,
            Gear.oversampler => self.os_pool[voice_idx] = oversampling.Oversampler4x.init(),
            else => {
                const osc_idx = Gear.oscillator(bit);
                switch (Gear.kind(bit)) {
                    .granular => {
                        const gran = &self.granular_pool[voice_idx][osc_idx];
                        gran.* = granular_mod.GranularEngine.init(self.sample_rate, &self.parts[0].live_source);
                        // A row of its own for each voice and oscillator (none is 0,
                        // where it would stand still): from one start, the notes of
                        // a chord after a reset scattered their grains alike.
                        gran.rng_state ^= @as(u32, @intCast(voice_idx * voice.OSC_COUNT + osc_idx)) *% 0x9E3779B9;
                    },
                    .spectral => self.spectral_pool[voice_idx][osc_idx] = SpectralRuntimeState.init(),
                    .physical => self.physical_pool[voice_idx][osc_idx] = physical_engine_mod.PhysicalEngine.init(.karplus, self.sample_rate),
                    .formant_engine => self.formant_engine_pool[voice_idx][osc_idx] = formant_engine_mod.FormantEngine.init(self.sample_rate),
                }
            },
        }
        self.gear_made[voice_idx] |= bit;
    }

    /// The start state of one piece of gear for a new note: exactly what the
    /// note start did to all of them before.
    noinline fn refresh_gear(self: *Engine, voice_idx: usize, bit: u16) void {
        if (bit < Gear.physical and self.gear_made[voice_idx] & bit == 0) self.build_gear(voice_idx, bit);
        switch (bit) {
            Gear.comb => {
                self.comb_pool[voice_idx].reset();
                self.comb_pool_r[voice_idx].reset();
            },
            Gear.formant_filter => {
                self.formant_pool[voice_idx].reset();
                self.formant_pool_r[voice_idx].reset();
            },
            Gear.fm => for (&self.fm_pool[voice_idx]) |*fm| fm.reset(), // WP-184: clear FM phase/feedback
            Gear.oversampler => self.os_pool[voice_idx].reset(), // WP-187: clear OS filter state
            else => {
                const osc_idx = Gear.oscillator(bit);
                switch (Gear.kind(bit)) {
                    .granular => {
                        const gran = &self.granular_pool[voice_idx][osc_idx];
                        gran.reset();
                        // Anchor new grains at the live-source head of the note
                        // start instead of a fixed midpoint; the deterministic
                        // seed around 50% can collapse baseline granular
                        // captures to near-silence.
                        gran.position = @floatFromInt(self.note_source_pos[voice_idx]);
                    },
                    .spectral => self.spectral_pool[voice_idx][osc_idx].reset(),
                    .physical => self.physical_pool[voice_idx][osc_idx] = physical_engine_mod.PhysicalEngine.init(.karplus, self.sample_rate),
                    .formant_engine => self.formant_engine_pool[voice_idx][osc_idx] = formant_engine_mod.FormantEngine.init(self.sample_rate),
                }
            },
        }
        self.gear_made[voice_idx] |= bit;
        self.gear_fresh[voice_idx] |= bit;
    }

    fn refresh_all_gear(self: *Engine, voice_idx: usize) void {
        for (0..Gear.count) |index| self.refresh_gear(voice_idx, @as(u16, 1) << @intCast(index));
    }

    /// Free engine resources.
    /// What the vocoders hear in the block that is being worked out, or
    /// null where nothing comes in (#451). A stretch from `pos` reads
    /// `modulator().?[pos..][0..len]`.
    pub fn modulator(self: *const Engine) ?[]const f32 {
        return if (self.audio_in.live) &self.audio_in.block else null;
    }

    /// The live input of the next block (`left` alone for a mono one); the
    /// slices have to hold until `process` returns.
    pub fn set_live_input(self: *Engine, left: ?[]const f32, right: ?[]const f32) void {
        self.live_in = .{ left, right };
    }

    /// The host's input for the callback that follows, `left` alone for a
    /// mono one, read block by block in order; null when it has none.
    pub fn set_live_source(self: *Engine, left: ?[*]const f32, right: ?[*]const f32) void {
        self.live_source = .{ left, right };
        self.live_pos = 0;
    }

    /// Off the audio thread: the modulator from the WAV file at `path` from
    /// now on, played over again; null: no file (#451).
    pub fn set_modulator_file(self: *Engine, path: ?[]const u8) audio_in_mod.LoadError!void {
        return self.audio_in.set_file(path, @intFromFloat(self.sample_rate));
    }

    /// Off the audio thread: the WAV file at `path` for the sample engine of
    /// oscillator `osc` (0 to 2) of layer `layer`, at any rate; null: none
    /// (#530). Its length in samples and its rate, or why not.
    pub fn set_sample_file(self: *Engine, layer: usize, osc: usize, path: ?[]const u8) (audio_in_mod.LoadError || error{OutOfRange})!sample_slots.Loaded {
        if (layer >= PART_COUNT or osc >= 3) return error.OutOfRange;
        return sample_slots.load(&self.part_at(layer).samples[osc], &self.sample_paths, layer, osc, path);
    }

    /// Off the audio thread: the files of a saved state into the sample
    /// engines (sample_slots.load_paths).
    pub fn load_sample_paths(self: *Engine, paths: *const sample_paths_mod.Paths) void {
        sample_slots.load_paths(self, paths);
    }

    pub fn destroy(self: *Engine, allocator: std.mem.Allocator) void {
        self.audio_in.deinit(std.heap.page_allocator);
        for (&self.parts) |*part| sample_slots.deinit(&part.samples);
        // WP-193: Scene-Worker MUSS vor Engine-Destroy gestoppt werden.
        // Andernfalls dangling pointer auf engine.param_state im Worker-Thread.
        self.stop_scene_workers();
        for (&self.parts) |*each| {
            each.user_wavetable.stop_worker();
            each.genome.wavetable.stop_worker();
        }
        if (builtin.is_test) {
            if (self.leak_canary) |canary| allocator.destroy(canary);
        }
        self.destroy_regions();
        zero_pages.destroy(Engine, self);
    }

    /// Dispatch a MIDI event to the voice manager + MIDI Learn CC mapping.
    /// Restore the source material of the granular and spectral engines to its
    /// boot content. Both engines read what the engine itself played last, so
    /// without this their output depends on everything that sounded before.
    pub fn reseed_granular_source(self: *Engine) void {
        if (!self.granular_seeded) {
            // Never seeded: all of every source takes the seed, what the
            // output wrote as well. It computed the seed and copied it back
            // only where the output had written, the rest stayed zero.
            for (&self.parts) |*part| {
                part.live_write_pos = 0;
                part.live_recorder.count = 0;
                part.live_wrapped = false;
                part.source_stale = 0;
            }
            self.seed_granular();
            return;
        }
        for (&self.parts) |*part| clear_ahead.source(part);
    }

    /// Compute the seed and give it to the live source wherever the output
    /// of the engine has not been written yet: the same content as a source
    /// that was seeded when the engine was created. Nothing depends on the
    /// source until the granular or spectral engines read it; this runs
    /// before their first block, or in `prepare_realtime`.
    pub noinline fn seed_granular(self: *Engine) void {
        seed_granular_source(&self.granular_seed, self.sample_rate);
        for (&self.parts) |*part| {
            if (part.live_wrapped) continue;
            const from: usize = part.live_write_pos;
            @memcpy(part.live_source[from..], self.granular_seed[from..]);
        }
        self.granular_seeded = true;
    }

    /// The sources of chance back at their start, at once (#513): the
    /// draws of the notes (phases in RND, the sub, unison), the voices' own
    /// chance (voice_mod) and the arpeggiators'. The voices are left as they
    /// are: what sounds rings on, and the next note draws as the first after
    /// power-up did. Different from note to note stays; different from run
    /// to run does not. (#614 also set the voices and the ages back, once no
    /// voice sounded: the engine fell silent after a reset.)
    fn reset_chance(self: *Engine) void {
        self.voice_manager.reset_chance();
        self.voice_mod.reset_chance();
        for (&self.parts) |*part| {
            part.arp.reset_chance();
            part.seq.seq.reset_chance();
        }
        // The grains of a voice draw from a row of its own, which ran on from
        // note to note: the next note builds them anew (one that sounds has
        // its gear and keeps it).
        for (&self.gear_made) |*made| made.* &= ~Gear.grains;
    }

    /// A layer's motion and effects as at power-up (fx_motion.zig).
    fn reset_fx_motion(self: *Engine, part: *Part) void {
        fx_motion.reset(part, self.sample_rate);
    }

    pub fn handle_midi_event(self: *Engine, data: []const u8) void {
        // MIDI System Reset: back to power-up state. Sent by the `reset`
        // command after All Sound Off; handled here because this runs on the
        // audio thread, which owns the source buffer.
        if (data.len >= 1 and data[0] == MIDI_SYSTEM_RESET) {
            if (data.len >= 3 and data[1] == mpe_mod.SLIDE_RESTS) return note_route.slide_rests(self, @truncate(data[2]));
            // A second byte 1 (not MIDI's: System Reset has none): only the
            // chance, for a preset loaded while it may sound.
            const chance_only = data.len >= 2 and data[1] == CHANCE_ONLY;
            if (!chance_only) {
                self.reseed_granular_source();
                // The drift's walk from its start; with sound on (a preset
                // load) it stays, its pitch would step.
                self.drift.init();
                // The effects' motion from its start too: two takes after a
                // reset sweep alike (#513: chorus, phaser and their LFOs ran
                // on and moved a pad by up to 2.4 dB between takes).
                for (&self.parts) |*part| self.reset_fx_motion(part);
                // And the phases of the voices at rest (FREE mode).
                self.voice_manager.reset_free_phases();
            }
            self.reset_chance();
            return;
        }
        // MPE and the low bits of the velocity (#541, note_route.zig).
        if (note_route.midi_mpe(self, data)) return;
        if (data.len >= 3) {
            const status = data[0] & 0xF0;
            const key: u7 = @intCast(data[1] & 0x7F);
            const velocity: u7 = @intCast(data[2] & 0x7F);
            if (status == 0x90 or status == 0x80) {
                const on = status == 0x90 and velocity > 0;
                const channel: i16 = data[0] & 0x0F;
                self.midi_holds(on, key, channel);
                self.pending_host_channel = if (on) channel else -1;
                defer self.pending_host_channel = -1;
                // MIDI has no names for its notes.
                self.key_event(on, key, velocity, -1);
                return;
            }
            // `key` and `velocity` are a controller's number and value here.
            if (status == 0xB0 and key == 64) self.sustain_pedal(velocity >= 64);
            if (status == 0xB0 and key == 121) self.reset_controllers();
            if (status == 0xB0 and (key == 120 or key == 123)) {
                // All sound off, all notes off: nothing is asked for any
                // more, in the chord memories and in the arpeggiators. The
                // note an arpeggiator sounds goes with the voices below
                // (into its release, or out now).
                self.let_go_of_every_key();
            }
        }
        self.dispatch_channel(data);
    }

    /// Whether a layer plays a key struck with this velocity: it is on, and
    /// the key and the velocity are in its ranges.
    fn takes(part: *const Part, key: u7, velocity: u7) bool {
        const v = &part.params_local.values;
        if (!(v[@intFromEnum(param.ParamID.layer_on)] >= 0.5)) return false;
        const k: f64 = @floatFromInt(key);
        const vel: f64 = @floatFromInt(velocity);
        return k >= v[@intFromEnum(param.ParamID.layer_key_low)] and k <= v[@intFromEnum(param.ParamID.layer_key_high)] and
            vel >= v[@intFromEnum(param.ParamID.layer_vel_low)] and vel <= v[@intFromEnum(param.ParamID.layer_vel_high)];
    }

    /// A key, from MIDI or a host, to every layer that plays it. A key is
    /// let go in the layers it was struck in, whatever the ranges say by
    /// then (a note-off has no velocity to choose by, and a range may have
    /// changed while the key was down).
    pub fn key_event(self: *Engine, on: bool, key: u7, velocity: u7, note_id: i32) void {
        // With the pedal down a key let go keeps sounding until it comes up;
        // struck again, it is a key held once more.
        if (!on and self.sustain_down) {
            self.sustained[key] = true;
            return;
        }
        if (on) {
            self.sustained[key] = false;
            self.take_note_reads(true);
        }
        var layers: u8 = 0;
        if (on) {
            for (&self.parts) |*part| {
                if (takes(part, key, velocity)) layers |= @as(u8, 1) << @intCast(part.index);
            }
            // Struck again before it was let go: the first stroke's layers
            // are let go with the second's.
            self.key_layers[key] |= layers;
        } else {
            layers = self.key_layers[key];
            self.key_layers[key] = 0;
        }
        for (&self.parts) |*part| {
            if (layers & (@as(u8, 1) << @intCast(part.index)) != 0) self.part_key(part, on, key, velocity, note_id);
        }
    }

    /// A key in one layer: through its chord memory and its arpeggiator
    /// when they are on, else to its voices.
    pub fn part_key(self: *Engine, part: *Part, on: bool, key: u7, velocity: u7, note_id: i32) void {
        // A struck key, before the chord memory and the arpeggiator make
        // their notes of it: those are not keys.
        if (on) key_was_struck(part);
        // With the chord memory on, a key is its chord. A key that was
        // pressed before it was switched on started no chord: its note-off
        // goes on as it is. The notes of a chord carry no id of the host.
        if (on and part.chord_on and part.chord_started_count[key] == 0) {
            const notes = part.chord.apply(key);
            var started: u8 = 0;
            for (notes[0..part.chord.count()]) |note| {
                // A chord that reaches the end of the keyboard would name its last note twice.
                if (std.mem.indexOfScalar(u8, part.chord_started[key][0..started], note) != null) continue;
                part.chord_started[key][started] = note;
                started += 1;
                if (part.chord_asked[note] == 0) self.route_keys(part, true, @intCast(note), velocity, -1);
                part.chord_asked[note] += 1;
            }
            part.chord_started_count[key] = started;
            return;
        }
        if (!on and part.chord_started_count[key] > 0) {
            for (part.chord_started[key][0..part.chord_started_count[key]]) |note| {
                part.chord_asked[note] -|= 1;
                if (part.chord_asked[note] == 0) self.route_keys(part, false, @intCast(note), 0, -1);
            }
            part.chord_started_count[key] = 0;
            return;
        }
        self.route_keys(part, on, key, velocity, note_id);
    }

    /// What a key (or a note of a chord) does: it goes to the arpeggiator
    /// when that is on, else to the voices.
    fn route_keys(self: *Engine, part: *Part, on: bool, note: u7, velocity: u7, note_id: i32) void {
        // The step sequencer playing with the keys takes them (#540).
        if (step_seq.take_key(&part.seq, &part.params_local.values, on, note, velocity)) return;
        // With the arpeggiator on, the keys are its to play. A key that was
        // pressed before it was switched on is not held there: its note-off
        // goes on to the voice it started.
        if (part.arp_on) {
            if (on) {
                part.arp.note_on(note, velocity);
                return;
            }
            if (part.arp.holds(note)) {
                part.arp.note_off(note);
                return;
            }
        }
        self.part_note(part, on, note, velocity, note_id);
    }

    /// A note of the step sequencer (#540): with a slide, it glides from the
    /// note before in the sequencer's slide time.
    pub fn seq_note(self: *Engine, part: *Part, note: u7, velocity: u7, slide_from: ?u7, slide_s: f32) void {
        if (slide_from) |from| self.pending_slide = .{ .from = from, .seconds = slide_s };
        defer self.pending_slide = null;
        self.part_note(part, true, note, velocity, -1);
    }

    /// A layer's parameters changed in place (a lock of the sequencer): as
    /// a new version of them would.
    pub fn layer_params_changed(self: *Engine, part: *Part) void {
        self.voice_mod.changed(part.index);
        self.params_changed = true;
        self.rest_dirty = REST_ALL;
    }

    /// Set pattern `idx` of `layer`'s step sequencer (the UI, a test); returns it as it plays.
    pub fn set_seq_pattern(self: *Engine, layer: usize, idx: usize, pattern: sequencer_mod.Pattern) ?sequencer_mod.Pattern {
        return self.seq_patterns.set(layer, idx, pattern);
    }

    fn take_seq_patterns(self: *Engine) void {
        var due = self.seq_patterns.take_due();
        while (due != 0) : (due &= due - 1) {
            const layer = @ctz(due) / seq_patterns_mod.PATTERNS;
            const k = @ctz(due) % seq_patterns_mod.PATTERNS;
            if (self.seq_patterns.take(layer, k)) |pattern| self.part_at(layer).seq.patterns[k] = pattern.*;
        }
    }

    /// The shapes of the MSEGs set since the last stretch go to the voices (#540).
    fn take_mod_shapes(self: *Engine) void {
        var due = self.mod_shapes.take_due();
        while (due != 0) : (due &= due - 1) {
            const layer = @ctz(due) / mod_shapes_mod.COUNT;
            const k = @ctz(due) % mod_shapes_mod.COUNT;
            if (self.mod_shapes.take(layer, k)) |shape| self.voice_mod.set_shape(layer, k, shape);
        }
    }

    /// Set the shape of MSEG `idx` of `layer` (the UI, a test); returns it as it plays.
    pub fn set_mod_shape(self: *Engine, layer: usize, idx: usize, shape: mseg_mod.Shape) ?mseg_mod.Shape {
        return self.mod_shapes.set(layer, idx, shape);
    }

    /// A note of a layer to its voices: from a key, a chord or the arpeggiator.
    /// In mono and legato the layer's one voice takes it (note_route.zig, #541).
    pub fn part_note(self: *Engine, part: *Part, on: bool, note: u7, velocity: u7, note_id: i32) void {
        if (builtin.is_test) self.test_notes.note(on and velocity > 0, note);
        const keys_before = self.mono[part.index].held() > 0;
        note_route.part_note(self, part, on, note, velocity, note_id);
        // The first key held, the last let go: the layer's MSEGs (#540).
        const keys_after = self.mono[part.index].held() > 0;
        if (keys_after != keys_before) self.voice_mod.part_keys(part.index, keys_after);
    }

    /// The tempo of this block. Until now nothing set it: synced LFOs, the
    /// arpeggiator and the synced delay ran at 120 whatever the host played.
    fn tempo_now(self: *const Engine, snap: *const param.ParamSnapshot) f32 {
        if (self.host_bpm > 0.0) return self.host_bpm;
        const asked: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.tempo)]);
        return if (asked == asked) std.math.clamp(asked, TEMPO_MIN, TEMPO_MAX) else 120.0;
    }

    /// The host's tempo for the blocks that follow (the plugin calls this
    /// with what the transport says); 0 or less: the host gives none.
    /// Where the host's timeline stands at the start of its call, in beats,
    /// or null if its transport does not play or gives no timeline. Synced,
    /// the arpeggiator's steps lie on that grid (#537).
    pub fn set_host_position(self: *Engine, beat: ?f64) void {
        if (beat) |b| {
            if (b == b and @abs(b) < 1e12) {
                self.host_playing = true;
                self.host_beat = b;
                self.host_beat_fresh = true;
                return;
            }
        }
        self.host_playing = false;
        self.host_beat_fresh = false;
    }

    pub fn set_host_tempo(self: *Engine, bpm: f64) void {
        self.host_bpm = if (bpm == bpm and bpm > 0.0) @floatCast(std.math.clamp(bpm, TEMPO_MIN, TEMPO_MAX)) else 0.0;
    }

    /// The mod recorder moves on, sounding or at rest: a loop that runs with
    /// the tempo stays where the beat is.
    fn run_mod_recorder(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, frames: usize) void {
        const v = &snap.values;
        var knobs: [2]f32 = undefined;
        inline for (0..2) |axis| {
            const knob: f32 = @floatCast(v[@intFromEnum(param.ParamID.macro_1) + axis]);
            knobs[axis] = if (knob == knob) std.math.clamp(knob, 0.0, 1.0) else 0.0;
        }
        part.rec_values = part.recorder.advance(mod_recorder.Gesture.of(v), .{
            .play = v[@intFromEnum(param.ParamID.rec_play)] >= 0.5,
            .loop = v[@intFromEnum(param.ParamID.rec_loop)] >= 0.5,
            .key_start = v[@intFromEnum(param.ParamID.rec_trigger)] >= 0.5,
            .length_s = mod_recorder.round_length(
                v[@intFromEnum(param.ParamID.rec_length)],
                v[@intFromEnum(param.ParamID.rec_beats)],
                @as(f64, self.bpm),
            ),
        }, knobs, @as(f64, @floatFromInt(frames)) / @as(f64, self.sample_rate));
        const shown: f32 = if (part.recorder.playing) @floatCast(part.recorder.phase) else -1.0;
        self.rec_phase_of(part.index).store(@bitCast(shown), .release);
    }

    /// A key struck: what every struck key does, whoever plays the note in
    /// the end (the key itself, its chord, the arpeggiator).
    fn key_was_struck(part: *Part) void {
        part.recorder.key_struck = true;
    }

    /// A key from a host that names its notes (CLAP note events). It takes
    /// the way of every key: through the chord memory and the arpeggiator
    /// when they are on, and with what a struck key sets off (the velocity
    /// for the matrix, the LFOs that start with a note, the mod recorder).
    /// These events went straight to the voices: in a host the chord memory
    /// and the arpeggiator did nothing, and no LFO started with a note.
    /// `note_id` is the host's name for the note; a note of a chord or of
    /// the arpeggiator has none. `channel` is the one it plays on.
    pub fn key_from_host(self: *Engine, on: bool, key: u7, velocity: u7, note_id: i32, channel: i16) void {
        // The id the key is held with. A note-off that names another note
        // of the key lets nothing go: a host that plays the same key twice
        // in a row may send the note-off of the first note after the
        // note-on of the second, and the key holds one note, the second.
        // The same holds for a note-off on another channel.
        if (on) {
            self.key_note_id[key] = note_id;
            self.key_channel[key] = channel;
        } else {
            if (note_id >= 0 and self.key_note_id[key] >= 0 and self.key_note_id[key] != note_id) return;
            if (!self.key_on_channel(key, channel)) return;
            // What the pedal holds keeps its name: a choke may still end it.
            if (!self.sustain_down) {
                self.key_note_id[key] = -1;
                self.key_channel[key] = -1;
            }
        }
        self.pending_host_channel = if (on) channel else -1;
        defer self.pending_host_channel = -1;
        // MIDI has no note-on with a velocity of nothing.
        self.key_event(on, key, if (on) @max(@as(u7, 1), velocity) else 0, note_id);
    }

    /// A note-off that names no key (CLAP: -1 is any): every key held with
    /// that id, on that channel. It was dropped, and the note hung.
    pub fn keys_off_from_host(self: *Engine, note_id: i32, channel: i16) void {
        for (0..128) |k| {
            if (self.key_layers[k] == 0) continue;
            if (note_id >= 0 and self.key_note_id[k] != note_id) continue;
            if (channel >= 0 and self.key_channel[k] != channel) continue;
            self.key_from_host(false, @intCast(k), 0, note_id, channel);
        }
    }

    /// A key struck or let go by MIDI. A host may send its notes as MIDI
    /// and end them by a CLAP event, or the other way round: what is known
    /// of the key is that of the note that holds it, not of one before.
    pub fn midi_holds(self: *Engine, on: bool, key: u7, channel: i16) void {
        self.key_note_id[key] = -1;
        self.key_channel[key] = if (on) channel else -1;
    }

    /// Whether a key is held on the channel a host names (below 0: any).
    fn key_on_channel(self: *const Engine, key: u7, channel: i16) bool {
        return channel < 0 or self.key_channel[key] < 0 or self.key_channel[key] == channel;
    }

    /// Whether a key of the host goes through the chord memory or the
    /// arpeggiator of a layer (or went through one of them when it was pressed).
    fn keys_go_through(part: *const Part, key: u7) bool {
        return part.chord_on or part.arp_on or part.chord_started_count[key] > 0 or part.arp.holds(key);
    }

    /// The chord memories and the arpeggiators forget every key.
    /// The sustain pedal (CC 64, down from 64 on). Up, the keys let go while
    /// it was down go now, in every layer they sound in (#533).
    fn sustain_pedal(self: *Engine, down: bool) void {
        if (down == self.sustain_down) return;
        self.sustain_down = down;
        if (down) return;
        // The MPE notes the pedal held, each by its channel (#541).
        for (&self.mpe_sustained, 0..) |*channels, k| {
            while (channels.* != 0) {
                const channel: u4 = @intCast(@ctz(channels.*));
                channels.* &= channels.* - 1;
                note_route.mpe_release(self, channel, @intCast(k));
            }
        }
        for (&self.sustained, 0..) |*held, k| {
            if (!held.*) continue;
            held.* = false;
            self.key_note_id[k] = -1;
            self.key_channel[k] = -1;
            self.key_event(false, @intCast(k), 0, -1);
        }
    }

    /// Reset All Controllers (CC 121, MIDI RP-015): the wheels to their rest,
    /// no pressure, the pedal up.
    fn reset_controllers(self: *Engine) void {
        self.pitch_bend = 0.0;
        self.mod_wheel_coarse = 0;
        self.mod_wheel_fine = 0;
        self.mod_wheel_has_fine = false;
        self.mod_wheel = 0.0;
        self.last_aftertouch = 0.0;
        self.sustain_pedal(false);
    }

    pub fn let_go_of_every_key(self: *Engine) void {
        for (&self.parts) |*part| {
            part.chord_asked = [_]u8{0} ** 128;
            part.chord_started_count = [_]u8{0} ** 128;
            // (The arpeggiator kept its keys through "all notes off" and went on playing.)
            while (part.arp.note_count > 0) part.arp.note_off(part.arp.held_notes[0]);
        }
        self.key_note_id = [_]i32{-1} ** 128;
        self.key_channel = [_]i16{-1} ** 128;
        self.key_layers = [_]u8{0} ** 128;
        // Nothing is waiting for the pedal any more.
        self.sustained = [_]bool{false} ** 128;
        // No key is held in mono, on no MPE channel (#541).
        for (&self.mono, 0..) |*layer, i| {
            layer.forget();
            self.voice_mod.part_keys(i, false);
        }
        // Nor in the step sequencers (#540).
        for (&self.parts) |*part| part.seq.keys.clear();
        self.mpe_keys = [_]u16{0} ** 128;
        self.mpe_sustained = [_]u16{0} ** 128;
    }

    /// A note of the host is to end now, without its release (CLAP note
    /// choke). A key, the id of a note and a channel name it, each that is
    /// given; none: every note.
    pub fn choke_from_host(self: *Engine, key: ?u7, note_id: i32, channel: i16) void {
        if (key) |k| {
            self.choke_key(k, note_id, channel);
        } else if (note_id < 0 and channel < 0) {
            // Every note. Not as a MIDI "all sound off": no controller was
            // moved, and MIDI learn and the controller display would take
            // it for one.
            self.let_go_of_every_key();
            self.voice_manager.choke(null, -1, -1);
        } else {
            // By its id or its channel: the keys that were pressed with them,
            // for what they started in the chord memory or the arpeggiator
            // (their voices carry no id), and then the voices that carry
            // them. A note that the chord of another key still asks for was
            // struck by this one and carries its channel: it sounds on.
            for (0..128) |k| {
                if (note_id >= 0 and self.key_note_id[k] != note_id) continue;
                if (channel >= 0 and self.key_channel[k] != channel) continue;
                self.choke_key(@intCast(k), note_id, channel);
            }
            for (&self.voice_pool.hot, &self.voice_pool.cold) |*hot, *cold| {
                for (0..voice.CHUNK_SIZE) |si| {
                    if (!hot.active[si] or !cold.is_named(si, null, note_id, channel)) continue;
                    if (self.part_at(cold.layer[si]).chord_asked[cold.note[si] & 0x7F] == 0) hot.env_stage[si] = .choke;
                }
            }
        }
    }

    /// A key let go whose note is to end now: the pedal does not hold it.
    fn let_go_now(self: *Engine, key: u7, note_id: i32, channel: i16) void {
        const pedal = self.sustain_down;
        self.sustain_down = false;
        defer self.sustain_down = pedal;
        self.sustained[key] = false;
        self.key_from_host(false, key, 0, note_id, channel);
    }

    fn choke_key(self: *Engine, key: u7, note_id: i32, channel: i16) void {
        // The layers the key went through a chord memory or an arpeggiator in.
        var through: u8 = 0;
        for (&self.parts) |*part| {
            if (keys_go_through(part, key)) through |= @as(u8, 1) << @intCast(part.index);
        }
        if (through == 0) {
            // No note-off follows a choke: the key is let go, in a mono layer
            // too, where the key under it takes the voice back.
            if ((note_id < 0 or self.key_note_id[key] == note_id) and self.key_on_channel(key, channel)) self.let_go_now(key, note_id, channel);
            // The voices of the key that carry the id (a voice of another
            // note of the key is not let go either).
            self.voice_manager.choke(key, note_id, channel);
            return;
        }
        // An id that is not the one the key is held with names another note
        // (or none: a key the host does not hold has no note to choke).
        if (note_id >= 0 and self.key_note_id[key] != note_id) return;
        if (!self.key_on_channel(key, channel)) return;
        // What the key started is let go first (its chord in the chord
        // memory, the key in the arpeggiator), so that nothing goes on
        // asking for it; then its voices end now.
        var chord_notes: [PART_COUNT][chord_mod.MAX_CHORD_NOTES]u8 = undefined;
        var chord_counts: [PART_COUNT]u8 = undefined;
        for (&self.parts, 0..) |*part, p| {
            chord_notes[p] = part.chord_started[key];
            chord_counts[p] = part.chord_started_count[key];
        }
        self.let_go_now(key, note_id, channel);
        for (&self.parts, 0..) |*part, p| {
            const layer: u2 = @intCast(part.index);
            // A key that went straight to the voices in this layer: they end.
            if (through & (@as(u8, 1) << layer) == 0) {
                self.voice_manager.choke_in(key, note_id, channel, layer);
                continue;
            }
            // The key's own note may be part of another chord that is still held.
            if (part.chord_asked[key] == 0) self.voice_manager.choke_in(key, -1, -1, layer);
            for (chord_notes[p][0..chord_counts[p]]) |note| {
                if (part.chord_asked[note] == 0) self.voice_manager.choke_in(@intCast(note & 0x7F), -1, -1, layer);
            }
            if (part.arp.note_count == 0) {
                if (part.arp.sounding) |note| self.voice_manager.choke_in(@intCast(note & 0x7F), -1, -1, layer);
            }
        }
    }

    /// What a note that starts sets off.
    pub fn note_begins(part: *Part, key: u7, velocity: u8) void {
        part.last_key = key;
        part.last_velocity = @as(f32, @floatFromInt(velocity)) / 127.0;
        part.lfo_pool.retrigger_all();
    }

    /// What a MIDI event that is no note does: once, for every layer.
    fn dispatch_channel(self: *Engine, data: []const u8) void {
        self.voice_manager.handle_midi(data);

        // Aftertouch (channel pressure)
        if (data.len >= 2 and (data[0] & 0xF0) == 0xD0) {
            self.last_aftertouch = @as(f32, @floatFromInt(data[1])) / 127.0;
        }
        // Poly aftertouch: the pressure of the notes of one key (#541).
        if (data.len >= 3 and (data[0] & 0xF0) == 0xA0) {
            self.voice_mod.key_pressure(&self.voice_pool, @intCast(data[1] & 0x7F), @as(f32, @floatFromInt(data[2] & 0x7F)) / 127.0);
        }

        // Pitch wheel: 14 bits, 8192 is the middle. The upper end is 8191
        // steps from it, the lower 8192; both ends are the full range.
        if (data.len >= 3 and (data[0] & 0xF0) == 0xE0) {
            const value: i32 = (@as(i32, data[2] & 0x7F) << 7) | @as(i32, data[1] & 0x7F);
            const from_middle: f32 = @floatFromInt(value - 8192);
            self.pitch_bend = if (value >= 8192) from_middle / 8191.0 else from_middle / 8192.0;
        }

        // CC→Param mapping via MidiLearn (engine-side, no WS roundtrip)
        if (data.len >= 3 and (data[0] & 0xF0) == 0xB0) {
            const cc: u7 = @intCast(data[1] & 0x7F);
            const val: u7 = @intCast(data[2] & 0x7F);
            // Modulation wheel. CC 1 is its coarse part and sets the fine
            // part back to nothing; a controller that never sends CC 33
            // reaches the top with 127.
            if (cc == 1 or cc == 33) {
                if (cc == 1) {
                    self.mod_wheel_coarse = val;
                    self.mod_wheel_fine = 0;
                    self.mod_wheel_has_fine = false;
                } else {
                    self.mod_wheel_fine = val;
                    self.mod_wheel_has_fine = true;
                }
                self.mod_wheel = if (self.mod_wheel_has_fine)
                    @as(f32, @floatFromInt(@as(u32, self.mod_wheel_coarse) * 128 + self.mod_wheel_fine)) / 16383.0
                else
                    @as(f32, @floatFromInt(self.mod_wheel_coarse)) / 127.0;
            }
            // A learned controller: on the way the host's automation takes,
            // which never waits (it used to take the lock of the UI thread
            // and copy the whole state, here on the audio thread), into the
            // layer whose parameter it is (WP-499).
            if (self.midi_learn.process_cc(cc, val)) |event| {
                if (param.numbered(event.param_id)) |named| {
                    self.set_param_rt_of(self.part_at(named.layer), @intFromEnum(named.id), @as(f64, event.value));
                }
            }
        }
    }

    /// The number of stereo outputs the host uses, the main one included.
    pub fn set_outputs_in_use(self: *Engine, count: u32) void {
        self.outputs_in_use = @intCast(std.math.clamp(count, 1, OUTPUT_BUS_COUNT));
    }

    /// The output a layer goes to: its parameter, if the host uses that
    /// output; the main one (0) otherwise.
    fn layer_output_of(self: *const Engine, snap: *const param.ParamSnapshot) usize {
        const asked = snap.values[@intFromEnum(param.ParamID.layer_output)];
        if (!(asked >= 0.5 and asked < @as(f64, @floatFromInt(OUTPUT_BUS_COUNT)) - 0.5)) return 0;
        const bus: usize = @intFromFloat(@round(asked));
        return if (bus < self.outputs_in_use) bus else 0;
    }

    fn init_param_path(self: *Engine) void {
        for (&self.parts) |*part| {
            part.params_seen = std.math.maxInt(u64);
            // Written only when something is marked: a new engine is zero
            // pages, and every write, of a zero too, makes its page resident.
            if (part.rt_dirty_count != 0) {
                part.rt_dirty = [_]u64{0} ** param.PARAM_WORDS;
                part.rt_dirty_count = 0;
            }
        }
        self.params_changed = true;
        self.idle_armed = false;
        self.last_block_idle = false;
        self.allow_idle = true;
        self.rest_dirty = REST_ALL;
        // As in a new part: nothing sounds yet.
        for (&self.parts) |*part| part.rest_snap_pending = true;
    }

    // What a parameter change means for an engine at rest.
    /// It may switch on something that sounds or holds sound without a note.
    const REST_WAKE: u8 = 1;
    /// It changes how LFOs and chaos move on.
    const REST_MODULATORS: u8 = 2;
    /// It changes what a note reads the moment it starts.
    const REST_NOTE_START: u8 = 4;
    const REST_ALL: u8 = REST_WAKE | REST_MODULATORS | REST_NOTE_START;

    fn rest_class(id: u16) u8 {
        return switch (id) {
            @intFromEnum(param.ParamID.fx_reverb_mix),
            @intFromEnum(param.ParamID.fx_delay_mix),
            @intFromEnum(param.ParamID.fx_chorus_mix),
            @intFromEnum(param.ParamID.fx_distortion_mix),
            @intFromEnum(param.ParamID.fx_phaser_mix),
            @intFromEnum(param.ParamID.fx_formant_mix),
            @intFromEnum(param.ParamID.fx_vocoder_mix),
            88...95, // EQ band gains
            param.MOD_MATRIX_BASE...param.MOD_MATRIX_BASE + param.MOD_MATRIX_SLOT_COUNT * param.MOD_MATRIX_SLOT_STRIDE - 1,
            => REST_WAKE,
            @intFromEnum(param.ParamID.lfo_waveform)...@intFromEnum(param.ParamID.lfo_morph),
            @intFromEnum(param.ParamID.lfo_step_count),
            120,
            121, // chaos type and rate
            122, // LFO bus
            @intFromEnum(param.ParamID.tempo), // the rate of a synced LFO
            130...139, // second LFO
            param.LFO_STEP_BASE...param.LFO_STEP_BASE + param.LFO_STEP_COUNT - 1,
            param.LFO_DRAW_BASE...param.LFO_DRAW_BASE + param.LFO_DRAW_COUNT - 1,
            => REST_MODULATORS,
            @intFromEnum(param.ParamID.osc1_phase_mode),
            @intFromEnum(param.ParamID.osc2_phase_mode),
            @intFromEnum(param.ParamID.osc3_phase_mode),
            @intFromEnum(param.ParamID.sub_octave),
            // Where oscillators 2 and 3 start beside oscillator 1, and noise beside the other layers' noise.
            @intFromEnum(param.ParamID.osc1_engine),
            @intFromEnum(param.ParamID.osc2_engine),
            @intFromEnum(param.ParamID.osc3_engine),
            @intFromEnum(param.ParamID.osc1_octave),
            @intFromEnum(param.ParamID.osc2_octave),
            @intFromEnum(param.ParamID.osc3_octave),
            @intFromEnum(param.ParamID.osc1_detune),
            @intFromEnum(param.ParamID.osc2_detune),
            @intFromEnum(param.ParamID.osc3_detune),
            @intFromEnum(param.ParamID.osc1_uni_phase),
            @intFromEnum(param.ParamID.osc2_uni_phase),
            @intFromEnum(param.ParamID.osc3_uni_phase),
            @intFromEnum(param.ParamID.osc1_uni_count),
            @intFromEnum(param.ParamID.osc2_uni_count),
            @intFromEnum(param.ParamID.osc3_uni_count),
            @intFromEnum(param.ParamID.voice_limit),
            @intFromEnum(param.ParamID.voice_mode), // the limit is for POLY
            @intFromEnum(param.ParamID.chord_on)...@intFromEnum(param.ParamID.chord_interval_5),
            @intFromEnum(param.ParamID.arp_on),
            @intFromEnum(param.ParamID.tuning_root)...@intFromEnum(param.ParamID.tuning_ref_hz),
            @intFromEnum(param.ParamID.mseg1_trigger)...@intFromEnum(param.ParamID.mseg4_phase),
            => REST_NOTE_START,
            // Switched on, a layer may wake a tail of its effects.
            @intFromEnum(param.ParamID.layer_on) => REST_WAKE,
            else => 0,
        };
    }

    /// A parameter change that arrives on the audio thread (automation from
    /// the host). It is in effect from the next block on.
    ///
    /// It used to go through `ParamState.set_param`: a mutex shared with the
    /// UI thread and a copy of the whole parameter set (8 kB) for every
    /// event, on the audio thread. Now the value goes into the copy the audio
    /// thread renders from, and is handed to the published state once per
    /// callback without waiting (`publish_params`).
    pub fn set_param_rt(self: *Engine, id: u16, value: f64) void {
        self.set_param_rt_of(&self.parts[0], id, value);
    }

    /// `set_param_rt` for a parameter of a layer.
    pub fn set_param_rt_of(self: *Engine, part: *Part, id: u16, from_outside: f64) void {
        if (id >= param.PARAM_COUNT) return;
        const value = param.within_range(id, from_outside) orelse return;
        // Marked once; a ramp of automation points leaves the newest value.
        const bit = @as(u64, 1) << @intCast(id % 64);
        if (part.rt_dirty[id / 64] & bit == 0) {
            self.layer_rt_writes[part.index][id] = self.layer_state(part.index).writes_of(id);
            part.rt_dirty[id / 64] |= bit;
            part.rt_dirty_count += 1;
        }
        part.params_local.values[id] = value;
        // A lock of the step sequencer holds it until its step ends (#540).
        step_seq.automated(part, id, value);
        self.voice_mod.changed(part.index);
        self.params_changed = true;
        self.rest_dirty |= rest_class(id);
        self.layer_rt_values[part.index][id] = value;
    }

    /// Hand the parameter events of the audio thread to the published state,
    /// where the UI and the host read them. Never waits: while another
    /// thread is writing they stay queued for the next call. Handed on as
    /// they are: each was held within its range as it came in.
    pub fn publish_params(self: *Engine) void {
        for (&self.parts) |*part| self.publish_params_of(part);
    }

    fn publish_params_of(self: *Engine, part: *Part) void {
        if (part.rt_dirty_count == 0) return;
        const version = self.layer_state(part.index).try_set_param_mask(&part.rt_dirty, &self.layer_rt_values[part.index]) orelse return;
        part.rt_dirty = [_]u64{0} ** param.PARAM_WORDS;
        part.rt_dirty_count = 0;
        // Nobody else wrote in between: the published state is what the
        // audio thread already holds, no copy needed.
        if (part.params_seen != std.math.maxInt(u64) and version == part.params_seen + 1) {
            part.params_seen = version;
            part.params_local.version = version;
        }
    }

    /// The parameters for this block. Copies the published state when it has
    /// changed and puts the unpublished events of the audio thread on top.
    /// Every layer takes what other threads published, as a block would. For
    /// the host's `params.flush`, which runs on the audio thread between
    /// blocks (#524).
    pub fn take_published_params(self: *Engine) void {
        for (&self.parts) |*part| _ = self.sync_params(part);
    }

    fn sync_params(self: *Engine, part: *Part) *const param.ParamSnapshot {
        const published = self.layer_state(part.index).read_snapshot();
        if (published.version != part.params_seen) {
            part.params_local = published.*;
            part.params_seen = published.version;
            self.voice_mod.changed(part.index);
            for (part.rt_dirty, 0..) |word, w| {
                var bits = word;
                while (bits != 0) : (bits &= bits - 1) {
                    const id = w * 64 + @ctz(bits);
                    // Another thread wrote this parameter after the event
                    // (the UI while the event waited for the lock): the value
                    // written last counts, the event is dropped (#442 AC-2),
                    // also where the UI wrote back the value the event had
                    // replaced.
                    if (self.layer_state(part.index).writes_of(id) != self.layer_rt_writes[part.index][id]) {
                        part.rt_dirty[w] &= ~(@as(u64, 1) << @intCast(id % 64));
                        part.rt_dirty_count -= 1;
                        continue;
                    }
                    part.params_local.values[id] = self.layer_rt_values[part.index][id];
                }
            }
            self.params_changed = true;
            self.rest_dirty = REST_ALL; // from another thread: any parameter
            // The locks of the sequencer's trig in play, into the new version (#540).
            step_seq.reapply(part);
        }
        return &part.params_local;
    }

    /// The steps the step sequencer of a layer runs through, 1 to 16 (#527).
    fn step_count_of(snap: *const param.ParamSnapshot) u8 {
        const raw: f64 = snap.values[@intFromEnum(param.ParamID.lfo_step_count)];
        const count = std.math.clamp(@round(raw), 1.0, @as(f64, @floatFromInt(lfo_mod.MAX_STEPS)));
        return @intFromFloat(count);
    }

    /// The rate of LFO `idx` that runs free: its knob, its audio switch and
    /// the key. The tempo's rate goes before all three.
    fn free_lfo_rate(self: *const Engine, part: *Part, snap: *const param.ParamSnapshot, comptime idx: usize, knob_hz: f32) f32 {
        const audio = snap.values[@intFromEnum(([_]param.ParamID{ .lfo_audio, .lfo2_audio })[idx])] > 0.5;
        const keytrack = snap.values[@intFromEnum(([_]param.ParamID{ .lfo_keytrack, .lfo2_keytrack })[idx])];
        const semis: f32 = if (keytrack > 0.0) self.tuning.keys.key_semis(part.last_key) else 60.0;
        const hz = audio_rate_mod.free_rate(knob_hz, audio, keytrack, semis, self.sample_rate);
        part.audio_rate.fast[idx] = audio or hz > audio_rate_mod.FAST_FROM_HZ;
        return hz;
    }

    /// LFOs and chaos as the parameters say (rate, shape, tempo sync, steps).
    fn configure_modulators(self: *Engine, part: *Part, snap: *const param.ParamSnapshot) void {
        // Read LFO params and configure pool
        const lfo_waveform = lfo_mod.waveform_of(snap.values[@intFromEnum(param.ParamID.lfo_waveform)]);
        // Held to its range: a state from elsewhere may hold any number, and
        // past the sample rate the phase runs away.
        const lfo_rate_raw: f32 = @floatCast(@min(20.0, @max(0.01, snap.values[@intFromEnum(param.ParamID.lfo_rate)])));
        const lfo_sync_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_sync)]);
        const lfo_ratio_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_ratio)]);
        // Tempo sync: if sync=1, rate = BPM-derived, ratio-adjusted
        const lfo_rate: f32 = if (lfo_sync_raw > 0.5) blk: {
            const base_rate = self.bpm / 60.0; // BPM → Hz (quarter notes)
            // 0 the rate itself, 1 to 4 the polyrhythmic ratios; a fifth
            // value played as the first (#539 A20, the spec's 0..4).
            const ratio_idx: usize = @intFromFloat(@max(0.0, @min(@as(f32, lfo_mod.poly_ratios.len), lfo_ratio_raw)));
            break :blk if (ratio_idx == 0) base_rate else lfo_mod.apply_ratio(base_rate, ratio_idx - 1);
        } else self.free_lfo_rate(part, snap, 0, lfo_rate_raw);
        if (lfo_sync_raw > 0.5) part.audio_rate.fast[0] = false;
        part.lfo_pool.lfos[0].in_band = part.audio_rate.fast[0];
        const lfo_depth: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_depth)])), 0.0, 1.0);
        const lfo_retrig_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_retrigger)]);
        const lfo_retrig: lfo_mod.RetriggerMode = @enumFromInt(@as(u2, @intFromFloat(@max(0.0, @min(2.0, lfo_retrig_raw)))));
        const lfo_polar_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_polarity)]);
        const lfo_polarity: lfo_mod.Polarity = @enumFromInt(@as(u1, @intFromFloat(@max(0.0, @min(1.0, lfo_polar_raw)))));
        const lfo_phase_off: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_phase_offset)])), 0.0, 1.0);
        const lfo_morph: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_morph)])), 0.0, 1.0);
        const lfo_fade_in: f32 = @max(0.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.lfo_fade_in)])));

        // Configure LFO slot 0 (primary LFO)
        part.lfo_pool.configure(0, lfo_rate, lfo_depth, lfo_waveform, lfo_retrig, lfo_polarity, lfo_phase_off, lfo_morph, lfo_fade_in, self.sample_rate);

        // Load step values from params (IDs 300-315) into LFO
        if (lfo_waveform == .step_seq) {
            // How many of them it runs through (#527): it ran through 8
            // whatever the UI showed, the count never reached the engine.
            part.lfo_pool.lfos[0].step_count = step_count_of(snap);
            for (0..lfo_mod.MAX_STEPS) |si| {
                part.lfo_pool.lfos[0].steps[si] = std.math.clamp(@as(f32, @floatCast(snap.values[param.LFO_STEP_BASE + si])), 0.0, 1.0);
            }
        }
        // Load custom drawable wavetable from raw indices 400-463
        if (lfo_waveform == .custom) {
            for (0..lfo_mod.CUSTOM_TABLE_SIZE) |ci| {
                part.lfo_pool.lfos[0].custom_table[ci] = std.math.clamp(@as(f32, @floatCast(snap.values[param.LFO_DRAW_BASE + ci])), -1.0, 1.0);
            }
        }

        // The second LFO (source 1 of the matrix): the same controls as the
        // first. It used to have waveform, rate and depth only, ran free and
        // bipolar, and was set up only once its rate or depth had been
        // touched. It shares the steps and the drawn curve of the first.
        {
            const v = &snap.values;
            const P = param.ParamID;
            const wave = lfo_mod.waveform_of(v[@intFromEnum(P.lfo2_waveform)]);
            const rate_raw: f32 = @floatCast(@min(20.0, @max(0.01, v[@intFromEnum(P.lfo2_rate)])));
            const rate: f32 = if (v[@intFromEnum(P.lfo2_sync)] > 0.5) blk: {
                const base_rate = self.bpm / 60.0;
                const ratio_idx: usize = @intFromFloat(std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_ratio)])), 0.0, @as(f32, lfo_mod.poly_ratios.len)));
                break :blk if (ratio_idx == 0) base_rate else lfo_mod.apply_ratio(base_rate, ratio_idx - 1);
            } else self.free_lfo_rate(part, snap, 1, rate_raw);
            if (v[@intFromEnum(P.lfo2_sync)] > 0.5) part.audio_rate.fast[1] = false;
            part.lfo_pool.lfos[1].in_band = part.audio_rate.fast[1];
            const depth: f32 = std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_depth)])), 0.0, 1.0);
            const retrig: lfo_mod.RetriggerMode = @enumFromInt(@as(u2, @intFromFloat(std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_retrigger)])), 0.0, 2.0))));
            const polarity: lfo_mod.Polarity = @enumFromInt(@as(u1, @intFromFloat(std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_polarity)])), 0.0, 1.0))));
            const phase_off: f32 = std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_phase_offset)])), 0.0, 1.0);
            const morph: f32 = std.math.clamp(@as(f32, @floatCast(v[@intFromEnum(P.lfo2_morph)])), 0.0, 1.0);
            const fade_in: f32 = @max(0.0, @as(f32, @floatCast(v[@intFromEnum(P.lfo2_fade_in)])));
            part.lfo_pool.configure(1, rate, depth, wave, retrig, polarity, phase_off, morph, fade_in, self.sample_rate);
            if (wave == .step_seq) {
                part.lfo_pool.lfos[1].step_count = step_count_of(snap);
                for (0..lfo_mod.MAX_STEPS) |si| {
                    part.lfo_pool.lfos[1].steps[si] = std.math.clamp(@as(f32, @floatCast(v[param.LFO_STEP_BASE + si])), 0.0, 1.0);
                }
            }
            if (wave == .custom) {
                for (0..lfo_mod.CUSTOM_TABLE_SIZE) |ci| {
                    part.lfo_pool.lfos[1].custom_table[ci] = std.math.clamp(@as(f32, @floatCast(v[param.LFO_DRAW_BASE + ci])), -1.0, 1.0);
                }
            }
        }

        // Configure the chaos oscillator: its type and its rate.
        const chaos_type_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.chaos_type)]);
        const chaos_type_int: u2 = @intFromFloat(@max(0.0, @min(3.0, chaos_type_raw)));
        const new_chaos_type: chaos_mod.ChaosType = @enumFromInt(chaos_type_int);
        if (new_chaos_type != part.chaos_osc.chaos_type) {
            part.chaos_osc = chaos_mod.ChaosOsc.init(new_chaos_type);
        }
        // Scale chaos speed: rate=1.0 → default dt, rate=10.0 → 10x faster
        const chaos_rate: f32 = @max(0.1, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.chaos_rate)])));
        const default_dt: f64 = switch (part.chaos_osc.chaos_type) {
            .lorenz => 0.008,
            .roessler => 0.001,
            .henon => 0.001,
            .random_walk => 0.02,
        };
        part.chaos_osc.dt = default_dt * @as(f64, chaos_rate);
    }

    /// Bring what a note reads in the moment it starts up to what is set: a
    /// note comes before the block that follows a change (a host sends both
    /// for one sample, a preset's first note comes while the engine is at
    /// rest). `published`: take what other threads set as well; a block has
    /// done so already. Every layer, also one that is off: it may be
    /// switched on next.
    fn take_note_reads(self: *Engine, published: bool) void {
        if (published) self.take_published_params();
        const dirty = self.rest_dirty & (REST_MODULATORS | REST_NOTE_START);
        if (dirty == 0) return;
        self.rest_dirty &= ~dirty;
        // The keys of an arpeggiator that goes off are struck here, with
        // nothing of the new key: not its fine velocity, not its channel.
        const fine = self.velocity_fine;
        const channel = self.pending_channel;
        self.velocity_fine = -1.0;
        self.pending_channel = voice_mod_mod.NO_CHANNEL;
        defer {
            self.velocity_fine = fine;
            self.pending_channel = channel;
        }
        if (dirty & REST_NOTE_START != 0) _ = self.tuning.update(&self.parts[0].params_local.values);
        for (&self.parts) |*part| {
            const snap = &part.params_local;
            // Switched off with the change: its keys go first, or those its
            // arpeggiator held would sound as they are when that goes off too.
            _ = self.switch_layer(part, snap);
            if (dirty & REST_MODULATORS != 0) self.configure_modulators(part, snap);
            if (dirty & REST_NOTE_START == 0) continue;
            self.configure_note_start(part, snap);
            self.voice_mod.take_msegs(part.index, snap);
            self.run_chord_memory(part, snap);
            self.switch_arpeggiator(part, snap);
        }
    }

    /// How far an oscillator's octave and detune move it from the key, in octaves.
    fn pitch_of(snap: *const param.ParamSnapshot, octave: param.ParamID, detune: param.ParamID) f32 {
        const octaves: f32 = @floatCast(snap.values[@intFromEnum(octave)]);
        const cents: f32 = @floatCast(snap.values[@intFromEnum(detune)]);
        return octaves + cents / 1200.0;
    }

    /// What a voice reads from the engine as it starts.
    fn configure_note_start(self: *Engine, part: *const Part, snap: *const param.ParamSnapshot) void {
        self.voice_manager.phase_modes[part.index][0] = @intFromFloat(@max(0.0, @min(2.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_phase_mode)])))));
        self.voice_manager.phase_modes[part.index][1] = @intFromFloat(@max(0.0, @min(2.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_phase_mode)])))));
        self.voice_manager.phase_modes[part.index][2] = @intFromFloat(@max(0.0, @min(2.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_phase_mode)])))));
        // The sub's octave, for where its phase starts.
        const sub_octave: u8 = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.sub_octave)])), 0.0, 2.0));
        self.voice_manager.sub_divs[part.index] = @as(f32, @floatFromInt(@as(u32, 2) << @intCast(sub_octave)));
        // The pitches of oscillators 2 and 3 over that of 1, for the same.
        const first = pitch_of(snap, .osc1_octave, .osc1_detune);
        self.voice_manager.pitch_ratios[part.index] = .{
            std.math.exp2(pitch_of(snap, .osc2_octave, .osc2_detune) - first),
            std.math.exp2(pitch_of(snap, .osc3_octave, .osc3_detune) - first),
        };
        // Noise takes its seed from where it starts.
        for (&self.voice_manager.noise[part.index], [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |*noise, id| {
            noise.* = @trunc(snap.values[@intFromEnum(id)]) == @intFromEnum(oscillator.WaveType.noise);
        }
        const limit: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.voice_limit)]);
        // A mono or legato layer has one voice: the limit is for POLY, and what rang there rings out.
        const poly = mono_mod.mode_of(snap.values[@intFromEnum(param.ParamID.voice_mode)]) == .poly;
        self.voice_manager.note_limit[part.index] = if (poly and limit == limit) @intFromFloat(std.math.clamp(@round(limit), 0.0, 128.0)) else 0;
        // Where the side voices of a unison start, by the same mode (#470).
        const phases = [_]param.ParamID{ .osc1_uni_phase, .osc2_uni_phase, .osc3_uni_phase };
        const counts = [_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count };
        for (phases, counts, 0..) |ph, cnt, o| {
            const spread: f32 = @floatCast(snap.values[@intFromEnum(ph)]);
            const count: f32 = @floatCast(snap.values[@intFromEnum(cnt)]);
            self.voice_manager.uni_phase[part.index][o] = if (spread == spread) std.math.clamp(spread, 0.0, 1.0) else 0.0;
            self.voice_manager.uni_count[part.index][o] = if (count == count) @intFromFloat(std.math.clamp(count, 1.0, @as(f32, voice.MAX_UNISON))) else 1;
        }
    }

    /// A parameter changed while the engine is at rest. True if it stays at
    /// rest: nothing was switched on that sounds or holds sound without a
    /// note. What would glide is put on its value, so the next note does not
    /// begin with a sweep. (What a note needs when it starts, and what moves
    /// on during the rest, take_note_reads has brought up to date.)
    fn rest_through_change(self: *Engine, snaps: *const [PART_COUNT]*const param.ParamSnapshot, running: u8) bool {
        const dirty = self.rest_dirty;
        if (dirty & REST_WAKE != 0) {
            for (snaps, 0..) |snap, p| {
                if (!runs(running, p)) continue;
                const v = &snap.values;
                if (v[@intFromEnum(param.ParamID.fx_distortion_mix)] > 0.001 or
                    v[@intFromEnum(param.ParamID.fx_delay_mix)] > 0.001 or
                    v[@intFromEnum(param.ParamID.fx_reverb_mix)] > 0.001 or
                    v[@intFromEnum(param.ParamID.fx_chorus_mix)] > 0.0005 or
                    v[@intFromEnum(param.ParamID.fx_phaser_mix)] > 0.0005 or
                    v[@intFromEnum(param.ParamID.fx_formant_mix)] > 0.0005 or
                    v[@intFromEnum(param.ParamID.fx_vocoder_mix)] > 0.0005) return false;
                if (mod_sources_in_use(snap) & MOD_SOURCE_ENV_FOLLOW_BIT != 0) return false;
            }
            inline for (0..eq_mod.NUM_BANDS) |band| {
                if (snaps[0].values[88 + band] != 0.0) return false;
            }
        }
        for (&self.parts) |*part| part.rest_snap_pending = true;
        self.set_drift(snaps, running);
        self.rest_dirty = 0;
        self.params_changed = false;
        return true;
    }

    /// A block of an engine at rest: no voice, no effect that could still
    /// ring, no parameter changed since the last full block. Only time moves
    /// on (free-running LFOs, drift, the capture of the output).
    ///
    /// A plugin spends most of its life like this, and a host calls it for
    /// every few samples between automation points; a full block computed
    /// filter and envelope coefficients and ran every per-sample loop of the
    /// master section for a result of zero.
    fn process_idle(self: *Engine, output_buses: *OutputBuses, frames: usize, running: u8) void {
        self.osc_scope.rest();
        // Without drift there is nothing to move on (the last full block left its offsets at zero).
        if (self.drift.intensity != 0.0) self.drift.advance(frames);
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            if (fx_motion.lfos_wait(part)) continue;
            part.lfo_pool.lfos[0].advance_silent(frames, self.sample_rate);
            if (part.lfo_pool.lfos[1].active) part.lfo_pool.lfos[1].advance_silent(frames, self.sample_rate);
        }
        for (&self.parts) |*part| part.quiet_before = true;
        output_buses.silence(frames);
        self.last_block_idle = true;
        self.quiet_before = true;
    }

    /// Hand changed key frames of the user's wavetable to its builder, and
    /// take the table the oscillators are to read: the factory table or the
    /// user's, as `wt_table` says and as soon as there is one. A change
    /// under a sounding voice is a blend.
    fn take_wavetable(self: *Engine, part: *Part, snap: *const param.ParamSnapshot) void {
        if (snap.version != part.wt_user_version or part.wt_user_asked.count == 0) {
            part.wt_user_version = snap.version;
            const source = wavetable_builder.Source.from(snap);
            if (!std.meta.eql(source, part.wt_user_asked)) {
                part.wt_user_asked = source;
                part.user_wavetable.ask(&source);
            }
        }
        const user = part.user_wavetable.published.load(.acquire);
        const wants_user = snap.values[@intFromEnum(param.ParamID.wt_table)] >= 0.5;
        const wanted: *const wavetable_mod.WavetableEngine = if (wants_user and user != null) user.? else (self.wt_factory orelse part.wt_engine);
        // The genome's table too: both share the one blend.
        part.genome.ask(snap);
        genome_mod.choose(&part.wt_engine, &part.wt_before, &part.genome.now, &part.genome.before, wanted, part.genome.wanted(), part.had_voice, &part.wt_swap);
        // For the builder: what is read here, so that it writes elsewhere.
        part.user_wavetable.reads(part.wt_engine, if (part.wt_swap < 1.0) part.wt_before else null);
        part.genome.reading(part.wt_swap);
    }

    /// Take the chord from its parameters. Switched off, the notes it added
    /// end and the keys that are still down sound on alone.
    fn run_chord_memory(self: *Engine, part: *Part, snap: *const param.ParamSnapshot) void {
        const v = &snap.values;
        const on = v[@intFromEnum(param.ParamID.chord_on)] > 0.5;
        if (on != part.chord_on) {
            part.chord_on = on;
            if (!on) {
                for (0..128) |note| {
                    // A note that is itself a key held down stays.
                    if (part.chord_asked[note] > 0 and part.chord_started_count[note] == 0) {
                        self.route_keys(part, false, @intCast(note), 0, -1);
                    }
                }
                part.chord_asked = [_]u8{0} ** 128;
                part.chord_started_count = [_]u8{0} ** 128;
            }
        }
        if (!on) return;
        // The key itself, then every interval that is set.
        part.chord.offsets[0] = 0;
        var count: u8 = 1;
        inline for (0..chord_mod.MAX_CHORD_NOTES - 1) |i| {
            const raw = v[@intFromEnum(param.ParamID.chord_interval_1) + i];
            const interval: i8 = if (raw == raw) @intFromFloat(std.math.clamp(@round(raw), -24.0, 24.0)) else 0;
            if (interval != 0) {
                part.chord.offsets[count] = interval;
                count += 1;
            }
        }
        part.chord.note_count = count;
    }

    /// The arpeggiator of a layer on or off, as its switch says.
    fn switch_arpeggiator(self: *Engine, part: *Part, snap: *const param.ParamSnapshot) void {
        const on = snap.values[@intFromEnum(param.ParamID.arp_on)] > 0.5;
        if (on == part.arp_on) return;
        part.arp_on = on;
        if (on) return;
        // Off: what it was playing ends, and the keys that are still down
        // sound as they are.
        if (part.arp.sounding) |note| self.part_note(part, false, @intCast(note), 0, -1);
        part.arp.sounding = null;
        part.arp.running = false;
        for (part.arp.held_notes[0..part.arp.note_count], part.arp.held_velocities[0..part.arp.note_count]) |note, velocity| {
            self.part_note(part, true, @intCast(note), @intCast(velocity), -1);
        }
        part.arp.note_count = 0;
    }

    /// The arpeggiator at the start of a stretch: what the controls say, the
    /// notes that fall on its first frame, and how many frames the stretch
    /// may have before the next one falls (`frames` if none does). Each
    /// note so begins on its own sample; they all began at the start of
    /// the block, up to 2.7 ms early at 128 frames and 48 kHz (#537).
    fn run_arpeggiator(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, frames: usize) usize {
        const v = &snap.values;
        // While the host's transport plays, its timeline is the clock: the
        // count is put where the host says at the start of each of its
        // calls, and a jump (the start, a loop that comes round, a
        // relocation) goes through the arpeggiator. Small differences (a
        // tempo that moves within a call) are taken up without one.
        part.arp.synced = self.host_playing;
        if (self.host_playing and self.host_beat_fresh) {
            if (@abs(self.host_beat - part.arp_beat) > ARP_JUMP_BEATS) part.arp.relocate(self.host_beat);
            part.arp_beat = self.host_beat;
        }
        self.switch_arpeggiator(part, snap);
        if (!part.arp_on) return frames;

        const unit = struct {
            inline fn of(value: f64) f64 {
                return if (value == value) std.math.clamp(value, 0.0, 1.0) else 0.0;
            }
        };
        const steps = arp_mod.Arpeggiator.STEP_BEATS;
        part.arp.mode = @enumFromInt(@as(u2, @intFromFloat(@round(unit.of(v[@intFromEnum(param.ParamID.arp_mode)]) * 3.0))));
        part.arp.octaves = @intFromFloat(std.math.clamp(@round(unit.of(v[@intFromEnum(param.ParamID.arp_octaves)]) * 3.0), 1.0, 3.0));
        part.arp.step_beats = steps[@intFromFloat(@round(unit.of(v[@intFromEnum(param.ParamID.arp_rate)]) * @as(f64, @floatFromInt(steps.len - 1))))];
        part.arp.swing = @floatCast(unit.of(v[@intFromEnum(param.ParamID.arp_swing)]));
        part.arp.ratchet_count = 1 + @as(u8, @intFromFloat(@round(unit.of(v[@intFromEnum(param.ParamID.arp_ratchet)]) * 3.0)));
        part.arp.probability = @floatCast(unit.of(v[@intFromEnum(param.ParamID.arp_probability)]));
        part.arp.gate = @floatCast(unit.of(v[@intFromEnum(param.ParamID.arp_gate)]));

        // A frame owns the beats from its own up to the next frame's.
        const frames_per_beat = 60.0 * @as(f64, self.sample_rate) / @as(f64, self.bpm);
        var events: [arp_mod.Arpeggiator.MAX_EVENTS]arp_mod.Arpeggiator.TimedEvent = undefined;
        const count = part.arp.advance(part.arp_beat, part.arp_beat + 1.0 / frames_per_beat, &events);
        for (events[0..count]) |event| {
            self.part_note(part, event.on, @intCast(event.note), @intCast(event.velocity), -1);
        }
        const next = part.arp.next_event_beat() orelse return frames;
        const at = @floor((next - part.arp_beat) * frames_per_beat);
        if (!(at < @as(f64, @floatFromInt(frames)))) return frames;
        // Not before the second frame: what is due now was taken above,
        // or (more than MAX_EVENTS at once) is taken on the next.
        return @intFromFloat(@max(at, 1.0));
    }

    /// The order of the effects the parameter names. `param.within_range`
    /// refuses a number that is no order; one that got past it (or is not a
    /// number) is the order the effects had while it was fixed. So is the 0
    /// a preset or the state of a host holds that was written before the
    /// order could be set.
    pub fn fx_order_asked(number: f64) [FX_COUNT]FxKind {
        if (!(number > -0.5 and number < @as(f64, FX_ORDERS) - 0.5)) return FX_ORDER_DEFAULT;
        return fx_order_of(@intFromFloat(@round(number)));
    }

    /// Whether an effect is in the signal (or still rings), so that where it stands can be heard.
    fn fx_heard(part: *const Part, kind: FxKind) bool {
        return switch (kind) {
            .vocoder => part.vocoder.awake,
            .distortion => !part.fx_distortion.resting,
            .formant => !part.formant_resting,
            .phaser => !part.phaser_resting,
            .chorus => !part.chorus_resting,
            .delay => !part.delay_resting,
            .reverb => !part.reverb_resting,
            .width => part.stereo_width != 1.0,
        };
    }

    /// Take a new order of the effects. If no effect that is heard changes
    /// its place among those that are heard, the order is taken at once.
    /// Otherwise each effect gets another input from one sample to the next,
    /// and those that remember (chorus, delay, reverb) would play that step
    /// back later, at full level. So the bus fades out first; then, unheard,
    /// what goes into those three fades out as well; the effects change
    /// places between two blocks, with nothing going into the three; and
    /// both come back the way they went (fx_switch_curves). The formant is
    /// faded with the three: its filters ring for up to 16 ms on a step,
    /// longer than the bus is silent, and an effect behind it that
    /// remembers would record that. What goes into the others is left as it
    /// is: a fade in front of every effect would be a fade of a fade down
    /// the chain, and the delay would record the sound coming back several
    /// times as fast as it does. The distortion is told instead
    /// (input_changes): its DC blocker finds the new constant part in a few
    /// milliseconds, not in thirty.
    fn take_fx_order(part: *Part, snap: *const param.ParamSnapshot) void {
        if (part.fx_switch == .swap) {
            part.fx_order = part.fx_order_next;
            part.fx_switch = .unduck;
            part.fx_switch_at = 0.0;
            if (!part.fx_distortion.resting) part.fx_distortion.input_changes();
        }
        const number = snap.values[@intFromEnum(param.ParamID.fx_order)];
        // By its bits: a NaN is not equal to itself.
        if (@as(u64, @bitCast(number)) == @as(u64, @bitCast(part.fx_order_number))) return;
        part.fx_order_number = number;
        const asked = fx_order_asked(number);
        const before_swap = part.fx_switch == .out or part.fx_switch == .duck;
        const goal = if (before_swap) part.fx_order_next else part.fx_order;
        if (std.mem.eql(FxKind, &asked, &goal)) return;
        if (before_swap) {
            if (std.mem.eql(FxKind, &asked, &part.fx_order)) {
                // Back to the order that still stands: it turns round where it is.
                part.fx_order_next = part.fx_order;
                part.fx_switch = if (part.fx_switch == .out) .in else .unduck;
                part.fx_switch_at = 1.0 - part.fx_switch_at;
            } else {
                // Another one on the way out: the newest is where it goes.
                part.fx_order_next = asked;
            }
            return;
        }
        var heard_before: [FX_COUNT]FxKind = undefined;
        var heard_after: [FX_COUNT]FxKind = undefined;
        var count_before: usize = 0;
        var count_after: usize = 0;
        for (part.fx_order) |kind| {
            if (fx_heard(part, kind)) {
                heard_before[count_before] = kind;
                count_before += 1;
            }
        }
        for (asked) |kind| {
            if (fx_heard(part, kind)) {
                heard_after[count_after] = kind;
                count_after += 1;
            }
        }
        if (part.quiet_before or std.mem.eql(FxKind, heard_before[0..count_before], heard_after[0..count_after])) {
            part.fx_order = asked;
            part.fx_order_next = asked;
            return;
        }
        part.fx_order_next = asked;
        switch (part.fx_switch) {
            .none => {
                part.fx_switch = .out;
                part.fx_switch_at = 0.0;
            },
            // On its way back: it turns round where it is.
            .in => {
                part.fx_switch = .out;
                part.fx_switch_at = 1.0 - part.fx_switch_at;
            },
            .unduck => {
                part.fx_switch = .duck;
                part.fx_switch_at = 1.0 - part.fx_switch_at;
            },
            // Not reached: on the way out the function has returned above, and
            // a swap that was due is done at its top.
            .out, .duck, .swap => {},
        }
    }

    /// The two gains of a change of the order, for the frames of a block:
    /// `stage` for what goes into the effects that remember, `bus` for what
    /// leaves the last effect. Each step is half a cosine: level where one
    /// step ends and the next begins, so that neither gain has a corner
    /// there. (Where a change turns round on its way, the gain goes on from
    /// its value and its slope turns over: a corner, at a level that is
    /// never the full one.)
    fn fx_switch_curves(self: *Engine, part: *Part, stage: []f32, bus: []f32) void {
        const step = 1.0 / (FX_SWITCH_FADE_S * self.sample_rate);
        for (stage, bus) |*into, *out_of| {
            switch (part.fx_switch) {
                .out, .duck, .unduck, .in => part.fx_switch_at = @min(1.0, part.fx_switch_at + step),
                .swap, .none => {},
            }
            const up: f32 = 0.5 - 0.5 * @cos(std.math.pi * part.fx_switch_at);
            switch (part.fx_switch) {
                .out => {
                    into.* = 1.0;
                    out_of.* = 1.0 - up;
                },
                .duck => {
                    into.* = 1.0 - up;
                    out_of.* = 0.0;
                },
                .swap => {
                    into.* = 0.0;
                    out_of.* = 0.0;
                },
                .unduck => {
                    into.* = up;
                    out_of.* = 0.0;
                },
                .in => {
                    into.* = 1.0;
                    out_of.* = up;
                },
                .none => {
                    into.* = 1.0;
                    out_of.* = 1.0;
                },
            }
            if (part.fx_switch_at >= 1.0) switch (part.fx_switch) {
                .out => {
                    part.fx_switch = .duck;
                    part.fx_switch_at = 0.0;
                },
                .duck => {
                    part.fx_switch = .swap;
                    part.fx_switch_at = 0.0;
                },
                .unduck => {
                    part.fx_switch = .in;
                    part.fx_switch_at = 0.0;
                },
                .in => {
                    part.fx_switch = .none;
                    part.fx_switch_at = 0.0;
                },
                .swap, .none => {},
            };
        }
    }

    /// Distortion — on bus 0 (master), first in the chain unless fx_order
    /// says otherwise. The shapers run above the sample rate (twice, four or
    /// eight times: what each needs to keep the promise of the quality
    /// tier), and drive, tone, mix and a change of shaper all glide. `fed`:
    /// a voice sounds on the bus, or an effect in front of this one still
    /// holds something.
    fn fx_run_distortion(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32, fed: bool, quality_tier: quality_mod.QualityTier) f32 {
        const dist_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_distortion_mix)]);
        const dist_mix: f32 = if (dist_mix_raw > 0.001) @min(dist_mix_raw, 1.0) else 0.0;
        if (!fed) {
            // Nothing reaches it: nothing to shape, and nothing to keep for
            // when there is.
            part.fx_distortion.rest();
            part.distortion_unfed = true;
        } else {
            const dist_mode_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_distortion_mode)]);
            const mode_int: u4 = @intFromFloat(std.math.clamp(dist_mode_raw, 0.0, 7.0));
            part.fx_distortion.set_mode(@enumFromInt(mode_int));
            part.fx_distortion.set_quality(quality_tier);
            part.fx_distortion.set_drive(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_distortion_drive)]));
            part.fx_distortion.set_tone(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_distortion_tone)]));
            part.fx_distortion.set_mix(dist_mix);
            part.fx_distortion.process(left, right, self.sample_rate, part.quiet_before or part.distortion_unfed);
            part.distortion_unfed = false;
        }
        return dist_mix;
    }

    /// Formant — a vowel over the sound, on bus 0. In the order the chain
    /// has unless fx_order says otherwise it stands behind the distortion
    /// (in front of it the distortion adds its own harmonics between the
    /// formants) and in front of the phaser and everything that moves or
    /// repeats the sound. Its mix is its depth: bells in series
    /// whose gains go to 0 dB, not a second path beside the dry one. At a
    /// mix of zero it is out of the signal and rests.
    fn fx_run_formant(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const fmt_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_formant_mix)]);
        const fmt_mix: f32 = if (fmt_mix_raw > 0.0005) @min(fmt_mix_raw, 1.0) else 0.0;
        if (fmt_mix > 0.0 or !part.formant_resting) {
            part.formant.set_vowel(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_formant_vowel)]));
            part.formant.set_voice(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_formant_voice)]));
            part.formant.set_sharp(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_formant_sharp)]));
            part.formant.set_depth(fmt_mix);
            if (part.formant_resting) {
                part.formant.wake(self.sample_rate);
                if (part.quiet_before) part.formant.arrive();
                part.formant_resting = false;
            }
            part.formant.process(left, right);
            if (part.formant.is_idle()) part.formant_resting = true;
        }
        return fmt_mix;
    }

    /// Phaser — on bus 0; unless fx_order says otherwise after the
    /// distortion and before the chorus, so that its notches are cut into
    /// the whole sound and the chorus, delay and reverb carry them on. At a
    /// mix of zero it is out of the
    /// signal and rests; it wakes from rest and fades in. Its filters
    /// hold what a stopped note leaves for a few milliseconds, so like
    /// the chorus it keeps running until it has faded out.
    fn fx_run_phaser(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const pha_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_phaser_mix)]);
        const pha_mix: f32 = if (pha_mix_raw > 0.0005) @min(pha_mix_raw, 1.0) else 0.0;
        if (pha_mix > 0.0 or !part.phaser_resting) {
            part.phaser.set_rate(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_phaser_rate)]));
            part.phaser.set_depth(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_phaser_depth)]));
            part.phaser.set_stages(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_phaser_stages)]));
            part.phaser.set_feedback(@floatCast(snap.values[@intFromEnum(param.ParamID.fx_phaser_feedback)]));
            part.phaser.set_mix(pha_mix);
            if (part.phaser_resting) {
                part.phaser.wake(self.sample_rate);
                if (part.quiet_before) part.phaser.feed_at_once();
                part.phaser_resting = false;
            }
            part.phaser.process_stereo(left, right, self.sample_rate);
            if (part.phaser.is_idle()) part.phaser_resting = true;
        }
        return pha_mix;
    }

    /// Chorus — on bus 0; unless fx_order says otherwise after the
    /// distortion and before delay and reverb, so that the echoes and the
    /// room repeat the widened sound. While the mix
    /// is zero it is not called at all; it fades out before it rests and
    /// fades in when it wakes. Like delay and reverb it does not depend on
    /// a voice sounding: its last milliseconds ring out after a note, and
    /// it can fade out while nothing plays.
    fn fx_run_chorus(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const cho_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_chorus_mix)]);
        const cho_mix: f32 = if (cho_mix_raw > 0.0005) @min(cho_mix_raw, 1.0) else 0.0;
        if (fx_motion.chorus_sleeps(part)) return cho_mix;
        if (cho_mix > 0.0 or !part.chorus_resting) {
            const cho_rate: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_chorus_rate)]);
            const cho_depth_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_chorus_depth)]);
            const cho_depth = if (cho_depth_raw == cho_depth_raw) std.math.clamp(cho_depth_raw, 0.0, 1.0) else 0.0;
            part.chorus.set_rate(cho_rate);
            // Squared: the lower half of the knob covers the subtle settings
            // (0.5 is 1.5 ms either way, 1.0 is 6 ms).
            part.chorus.set_depth_seconds(cho_depth * cho_depth * chorus_mod.MAX_DEPTH_S, self.sample_rate);
            part.chorus.set_mix(cho_mix);
            if (part.chorus_resting) {
                part.chorus.wake(self.sample_rate);
                part.chorus_resting = false;
            }
            part.chorus.process_stereo(left, right, self.sample_rate);
            if (part.chorus.is_idle()) part.chorus_resting = true;
        }
        return cho_mix;
    }

    /// Stereo delay — on bus 0; unless fx_order says otherwise after the
    /// distortion and before the reverb, so that its tails feed the room.
    fn fx_run_delay(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const frames = left.len;
        const dly_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_mix)]);
        const dly_mix: f32 = if (dly_mix_raw > 0.001) @min(dly_mix_raw, 1.0) else 0.0;
        // At rest and off it does nothing below: its controls are set when it
        // wakes, in the block that wakes it, before it runs. They were set in
        // every block, some 25 calls a layer (#531).
        if (part.delay_resting and dly_mix == 0.0) return 0.0;
        const dly_time_l: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_time_l)]);
        const dly_time_r: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_time_r)]);
        const dly_feedback: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_feedback)]);
        const dly_link: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_link)]);
        const dly_mode_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_mode)]);

        part.delay_stereo.set_time_l_ms(dly_time_l);
        part.delay_stereo.set_time_r_ms(dly_time_r);
        part.delay_stereo.set_feedback(dly_feedback);
        part.delay_stereo.set_link(dly_link > 0.5);
        const mode_int: u2 = @intFromFloat(std.math.clamp(dly_mode_raw, 0.0, 3.0));
        part.delay_stereo.set_mode(@enumFromInt(mode_int));
        // Feedback filters
        const dly_filter_lp: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_filter_lp)]);
        const dly_filter_hp: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_filter_hp)]);
        part.delay_stereo.set_filter_lp(dly_filter_lp);
        part.delay_stereo.set_filter_hp(dly_filter_hp);
        // Character + Saturation
        const dly_char_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_character)]);
        const dly_sat: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_saturation)]);
        const char_int: u2 = @intFromFloat(std.math.clamp(dly_char_raw, 0.0, 3.0));
        part.delay_stereo.set_character(@enumFromInt(char_int));
        part.delay_stereo.set_saturation(dly_sat);
        // Phase 4: Spatial params
        const dly_cross_fb: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_cross_fb)]);
        const dly_width: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_width)]);
        const dly_diffusion: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_diffusion)]);
        part.delay_stereo.set_cross_fb(dly_cross_fb);
        part.delay_stereo.set_width(dly_width);
        part.delay_stereo.set_diffusion(dly_diffusion);
        // Phase 5: Creative params
        const dly_pitch: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_pitch)]);
        const dly_pitch2: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_pitch_int2)]);
        const dly_freeze: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_freeze)]);
        const dly_resonator: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_resonator)]);
        part.delay_stereo.set_pitch(dly_pitch);
        part.delay_stereo.set_pitch_2(dly_pitch2);
        part.delay_stereo.set_freeze(dly_freeze > 0.5);
        part.delay_stereo.set_resonator(dly_resonator > 0.5);
        // Phase 6: Dynamics params
        const dly_ducking: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_ducking)]);
        const dly_mod_rate: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_mod_rate)]);
        const dly_mod_depth: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_mod_depth)]);
        const dly_sync: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_sync)]);
        const dly_note_div: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_delay_note_div)]);
        part.delay_stereo.set_ducking(dly_ducking);
        part.delay_stereo.set_mod_rate(dly_mod_rate);
        part.delay_stereo.set_mod_depth(dly_mod_depth);
        part.delay_stereo.set_bpm(self.bpm);
        part.delay_stereo.set_sync(dly_sync > 0.5);
        part.delay_stereo.set_note_div(@intFromFloat(std.math.clamp(dly_note_div, 0.0, 6.0)));

        // Delay MUST run even when no voices are active — the feedback buffer
        // contains the delay tail that needs to be output after note-off.
        // Its mix glides; at a mix of zero it has faded out, is cleared and
        // rests.
        part.dly_glide.target = dly_mix;
        if (part.delay_resting and part.quiet_before) part.dly_glide.put(dly_mix);
        if (part.dly_glide.active()) {
            if (part.delay_resting) {
                // Under a sound it is fed from nothing; with nothing
                // sounding there is no edge to feed it.
                part.dly_onset.put(if (part.quiet_before) 1.0 else 0.0);
                part.dly_onset.target = 1.0;
                part.delay_resting = false;
            }
            // The delay gives its wet signal alone; dry and wet are mixed
            // here, where the mix glides.
            part.delay_stereo.set_mix(1.0);
            for (0..frames) |i| {
                const mix_now = part.dly_glide.next(self.mix_alpha);
                const fed = part.dly_onset.next(self.mix_alpha);
                const dry_l = left[i];
                const dry_r = right[i];
                const wet = part.delay_stereo.process_stereo(dry_l * fed, dry_r * fed);
                left[i] = dry_l + mix_now * (wet[0] - dry_l);
                right[i] = dry_r + mix_now * (wet[1] - dry_r);
            }
            if (!part.dly_glide.active()) {
                part.delay_stereo.clear_later();
                part.clearing = true;
                part.delay_resting = true;
            }
        }
        return dly_mix;
    }

    /// Reverb — on bus 0; unless fx_order says otherwise after the delay.
    fn fx_run_reverb(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const frames = left.len;
        const rev_mix_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_reverb_mix)]);
        const rev_mix: f32 = if (rev_mix_raw > 0.001) @min(rev_mix_raw, 1.0) else 0.0;
        // At rest and off: set when it wakes (see fx_run_delay).
        if (part.reverb_resting and rev_mix == 0.0) return 0.0;
        const rev_size: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_reverb_size)]);
        const rev_decay: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_reverb_decay)]);
        const rev_damp: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_reverb_damp)]);
        const rev_type_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_reverb_type)]);

        // Type change detection — reload delay tables + clear state on switch
        if (rev_type_raw != part.reverb_last_type) {
            part.reverb_last_type = rev_type_raw;
            const type_int: u3 = @intFromFloat(std.math.clamp(rev_type_raw, 0.0, 5.0));
            // The reverb changes its type under a fade of its own; while it
            // rests the change is at once.
            part.reverb.set_type(@enumFromInt(type_int));
        }

        part.reverb.set_size(rev_size);
        part.reverb.set_damping(rev_damp);
        part.reverb.set_decay(0.2 + rev_decay * 9.8, self.sample_rate); // 0.2s–10.0s RT60

        // The mix glides; at a mix of zero the reverb has faded out, is
        // cleared and rests.
        part.rev_glide.target = rev_mix;
        if (part.reverb_resting and part.quiet_before) part.rev_glide.put(rev_mix);
        if (part.rev_glide.active()) {
            if (part.reverb_resting) {
                part.rev_onset.put(if (part.quiet_before) 1.0 else 0.0);
                part.rev_onset.target = 1.0;
                part.reverb_resting = false;
            }
            part.reverb.set_mix(1.0);
            for (0..frames) |i| {
                const mix_now = part.rev_glide.next(self.mix_alpha);
                const fed = part.rev_onset.next(self.mix_alpha);
                const dry_l = left[i];
                const dry_r = right[i];
                const wet = part.reverb.process_sample(dry_l * fed, dry_r * fed);
                left[i] = dry_l + mix_now * (wet[0] - dry_l);
                right[i] = dry_r + mix_now * (wet[1] - dry_r);
            }
            if (!part.rev_glide.active()) {
                part.reverb.clear_later();
                part.clearing = true;
                part.reverb_resting = true;
            }
        }
        return rev_mix;
    }

    /// Stereo width — mid/side on bus 0; unless fx_order says otherwise
    /// after the reverb, so that it acts on the whole picture. The
    /// parameter is an offset around unity. The
    /// mid signal is never touched: the mono sum stays what it was. At
    /// unity the stage is the identity and is skipped.
    fn fx_run_width(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) f32 {
        const frames = left.len;
        const width_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.fx_stereo_width)]);
        const width_target: f32 = if (width_raw == width_raw) 1.0 + std.math.clamp(width_raw, -1.0, 1.0) else 1.0;
        if (part.rest_snap_pending) part.stereo_width = width_target;
        if (part.stereo_width != 1.0 or width_target != 1.0) {
            // A move glides, so that a jump of the parameter is no step in
            // the side signal.
            const frames_f: f32 = @floatFromInt(frames);
            const most = frames_f / (STEREO_WIDTH_GLIDE_S * self.sample_rate);
            const way = width_target - part.stereo_width;
            const arrives = @abs(way) <= most;
            const step = (if (arrives) way else std.math.copysign(most, way)) / frames_f;
            const end = stereo_mod.StereoWidener.process_glide(
                left,
                right,
                part.stereo_width,
                step,
            );
            part.stereo_width = if (arrives) width_target else end;
        }
        return width_target;
    }

    /// Everything of a block that is the same for all voices of the sound:
    /// run the modulators and the matrix, move the glides, and work out
    /// what the voice loop reads.
    fn make_part_block(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, frames: usize, pb: *PartBlock) void {
        // Every call of an inline function in this body counts towards the
        // default quota of 1000, and the body is over it.
        @setEvalBranchQuota(4000);

        // What the voices have of their own (#541): after a pause the
        // amounts of their routes start where they are.
        if (part.rest_snap_pending or !part.had_voice) self.voice_mod.rest_part(part.index);
        const vm_setup = self.voice_mod.setup_part(part.index, snap);
        self.voice_mod.part_begin(part.index, frames);

        // Envelope coefficients — once per block
        const attack_s: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.env_attack)]);
        const decay_s: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.env_decay)]);
        const sustain: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.env_sustain)]);
        const release_s: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.env_release)]);
        // Moved since the last block: the sounding notes take it too (#532).
        const adsr = [4]f32{ attack_s, decay_s, sustain, release_s };
        pb.adsr_moved = !std.mem.eql(f32, &adsr, &part.adsr_applied);
        part.adsr_applied = adsr;
        const drift_amount: f32 = std.math.clamp(
            @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.drift_amount)])),
            0.0,
            1.0,
        );
        // How far the walk of its voices goes (see walk_drift).
        pb.drift_intensity = drift_amount;

        // ── LFO Processing (before filter — LFO modulates cutoff) ──
        {
            self.configure_modulators(part, snap);

            // Process LFO 1 first (can modulate LFO 2 via bus)
            // LFOs, chaos and drift advance by the frames of this call. They
            // used to advance by a whole block per call, so with the device at
            // 32 frames per period they ran four times too fast.
            if (part.lfo_pool.lfos[0].is_silent()) {
                // No depth: every sample would be zero. Keep the LFO in step
                // without rendering it (it was a sixth of an idle block).
                part.lfo_pool.lfos[0].advance_silent(frames, self.sample_rate);
                @memset(part.lfo_bufs[0][0..frames], 0.0);
                part.lfo_values[0] = 0.0;
            } else {
                part.lfo_pool.lfos[0].process_n(part.lfo_bufs[0][0..frames], self.sample_rate);
                // Use block average instead of last sample to smooth high-rate LFOs.
                // At 100Hz square, last-sample causes zipper; average smooths it.
                var lfo_sum: f32 = 0;
                for (part.lfo_bufs[0][0..frames]) |v| lfo_sum += v;
                part.lfo_values[0] = lfo_sum / @as(f32, @floatFromInt(frames));
            }

            // The second LFO. With the LFO bus on, the first moves its rate
            // by up to half (it used to do so always: the second LFO never
            // kept its own rate while the first had any depth, and the "Bus"
            // select of the UI switched nothing).
            if (part.lfo_pool.lfos[1].active and part.lfo_pool.lfos[1].is_silent()) {
                // No depth: in step without rendering, as the first (#532:
                // it rendered every sample at depth 0).
                part.lfo_pool.lfos[1].advance_silent(frames, self.sample_rate);
                @memset(part.lfo_bufs[1][0..frames], 0.0);
                part.lfo_values[1] = 0.0;
            } else if (part.lfo_pool.lfos[1].active) {
                const bus_on = snap.values[@intFromEnum(param.ParamID.lfo_bus)] >= 0.5;
                const lfo1_mod = if (bus_on) part.lfo_values[0] * 0.5 else 0.0;
                const base_rate2 = part.lfo_pool.lfos[1].rate;
                part.lfo_pool.lfos[1].rate = std.math.clamp(base_rate2 * (1.0 + lfo1_mod), 0.01, 0.5 * self.sample_rate);
                part.lfo_pool.lfos[1].process_n(part.lfo_bufs[1][0..frames], self.sample_rate);
                // The mean of the block, as for the first LFO.
                var lfo2_sum: f32 = 0;
                for (part.lfo_bufs[1][0..frames]) |value| lfo2_sum += value;
                part.lfo_values[1] = lfo2_sum / @as(f32, @floatFromInt(frames));
                part.lfo_pool.lfos[1].rate = base_rate2;
            } else {
                part.lfo_values[1] = 0.0;
            }

            // Which modulation sources any slot of the matrix reads. Chaos
            // and the envelope follower are heard through the matrix only,
            // so they rest while no slot uses them.
            part.mod_sources_used = mod_sources_in_use(snap);

            // Process Chaos oscillator
            if (part.mod_sources_used & MOD_SOURCE_CHAOS_BIT != 0) {
                var chaos_buf: [chaos_mod.BLOCK_SIZE]f32 = undefined;
                part.chaos_osc.process_n(chaos_buf[0..frames]);
                part.chaos_value = chaos_buf[frames - 1];
            } else {
                part.chaos_value = 0.0;
            }
        }

        // ── Modulation Matrix: read slots from params, apply routing ──
        // Rebuild matrix from params each block (8 slots × 3 params)
        part.mod_matrix = mod_matrix_mod.ModMatrix.init();
        for (0..param.MOD_MATRIX_SLOT_COUNT) |slot_i| {
            const base = param.MOD_MATRIX_BASE + slot_i * param.MOD_MATRIX_SLOT_STRIDE;
            const src_raw: f32 = @floatCast(snap.values[base]);
            const tgt_raw: f32 = @floatCast(snap.values[base + 1]);
            const amt: f32 = @floatCast(snap.values[base + 2]);
            if (@abs(amt) > 0.001) {
                const src: u16 = @intFromFloat(@max(0.0, @min(MOD_SOURCE_LAST, src_raw)));
                const tgt: u16 = @intFromFloat(@max(0.0, @min(7.0, tgt_raw)));
                // A route from a source of the voices to cutoff, resonance,
                // pitch, level or place is worked out for each voice
                // (voice_mod.zig); here it counts as a route and adds nothing.
                const here: f32 = if (voice_mod_mod.per_voice(src, tgt)) 0.0 else amt;
                _ = part.mod_matrix.add_slot(src, tgt, here, true);
            }
        }

        // Sources: LFO1(0), LFO2(1), Chaos(2), EnvFollow(3), Velocity(4),
        // Aftertouch(5), Macro 1 to 8 (6 to 13), modulation wheel (14).
        // Targets: Cutoff(0), Reso(1), Pitch(2), Level(3), Pan(4),
        // frame position of the wavetable (5).
        var mod_sources = [_]f32{0.0} ** 32;
        mod_sources[0] = part.lfo_values[0];
        mod_sources[1] = part.lfo_values[1];
        mod_sources[2] = part.chaos_value;
        mod_sources[3] = part.env_follow_value;
        // Velocity and pressure are each voice's own (voice_mod.zig, #541):
        // here, for the frame of the wavetable, which moves for the part,
        // those of the note struck last. Velocity is bipolar (0 → -1, 1 →
        // +1); pressure is 0 at rest, as the wheel (it was -1 at rest).
        mod_sources[4] = voice_mod_mod.VoiceMods.velocity_curve(part.last_velocity, vm_setup.vel_curve) * 2.0 - 1.0;
        mod_sources[5] = self.voice_mod.part_value(part.index, voice_mod_mod.SRC_PRESSURE, self.last_aftertouch);
        inline for (voice_mod_mod.SRC_MOD_ENV..voice_mod_mod.VOICE_SOURCE_LAST + 1) |src| {
            mod_sources[src] = self.voice_mod.part_value(part.index, src, self.last_aftertouch);
        }
        // A macro is its knob: at zero it adds nothing, whatever it is routed to.
        inline for (0..MOD_SOURCE_MACRO_COUNT) |i| {
            const knob: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.macro_1) + i]);
            mod_sources[MOD_SOURCE_MACRO_FIRST + i] = if (knob == knob) std.math.clamp(knob, 0.0, 1.0) else 0.0;
        }
        // The mod recorder plays its gesture into Macro 1 and Macro 2: while
        // it plays, the two macros are where the XY pad was when it was
        // recorded, whatever they are routed to.
        if (part.rec_values) |gesture| {
            mod_sources[MOD_SOURCE_MACRO_FIRST] = gesture[0];
            mod_sources[MOD_SOURCE_MACRO_FIRST + 1] = gesture[1];
        }
        // The wheels glided at the start of the block (glide_wheels).
        mod_sources[MOD_SOURCE_MOD_WHEEL] = self.mod_wheel_now;
        mod_sources[voice_mod_mod.SRC_IN_PITCH] = self.input_pitch.pitch;
        mod_sources[voice_mod_mod.SRC_IN_CONF] = self.input_pitch.confidence;
        @memset(&part.mod_targets, 0.0);

        // Asked once a block: what a sound without a fast LFO runs stays as it is.
        var fast: audio_rate_mod.Block = undefined;
        const any_fast = part.audio_rate.wanted();
        if (any_fast) {
            @branchHint(.unlikely);
            const lfos = &part.lfo_pool.lfos;
            fast.begin(&part.audio_rate, &part.mod_matrix, &mod_sources, .{ part.lfo_bufs[0][0..frames], part.lfo_bufs[1][0..frames] }, .{ lfos[0].depth, lfos[1].depth }, &part.mod_targets);
        } else if (part.mod_matrix.active_count > 0) {
            part.mod_matrix.process_block(&mod_sources, &part.mod_targets);
        }
        const fast_cutoff = any_fast and fast.cutoff;
        const fast_pitch = any_fast and fast.pitch;

        // Read mod target values for parameter application
        const mod_cutoff_amt = part.mod_targets[0];
        const mod_reso_amt = part.mod_targets[1];
        const mod_morph_amt = part.mod_targets[MOD_TARGET_MORPH];
        const mod_pitch_amt = part.mod_targets[2];
        const mod_level_amt = part.mod_targets[3];
        const mod_pan_amt = part.mod_targets[4];

        // Filter coefficients — sample-rate smoothing + optional modulation
        const raw_cutoff: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_cutoff)])), 20.0, 20000.0);
        const raw_reso: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_resonance)])), 0.0, 1.0);
        const raw_drive: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_drive)])), 0.0, 1.0);
        const raw_filter_morph: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_morph)])), 0.0, 1.0);
        part.cutoff_smoother.set_target(std.math.log2(raw_cutoff));
        part.reso_smoother.set_target(raw_reso);
        part.drive_smoother.set_target(raw_drive);
        part.morph_smoother.set_target(raw_filter_morph);
        part.f2_cutoff_smoother.set_target(std.math.log2(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_cutoff)])), 20.0, 20000.0)));
        part.f2_reso_smoother.set_target(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_resonance)])), 0.0, 1.0));
        part.f2_drive_smoother.set_target(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_drive)])), 0.0, 1.0));
        if (part.rest_snap_pending) {
            // Changed while nothing sounded: no sweep under the first note.
            part.cutoff_smoother.current = part.cutoff_smoother.target;
            part.reso_smoother.current = part.reso_smoother.target;
            part.drive_smoother.current = part.drive_smoother.target;
            part.morph_smoother.current = part.morph_smoother.target;
            part.f2_cutoff_smoother.current = part.f2_cutoff_smoother.target;
            part.f2_reso_smoother.current = part.f2_reso_smoother.target;
            part.f2_drive_smoother.current = part.f2_drive_smoother.target;
        }
        // Filter bypass: out of the signal means that no filter is computed
        // and the voice passes as it is. The switch fades over a few
        // milliseconds, because the filtered and the unfiltered voice differ
        // in level and phase and a hard change is a click.
        // Called back on its way, it goes to its end first, as the fades of
        // the types do: turned round there it had a corner.
        const fmix_wanted: f32 = if (snap.values[@intFromEnum(param.ParamID.filter_bypass)] > 0.5) 0.0 else 1.0;
        if (part.rest_snap_pending) part.filter_mix = fmix_wanted;
        if (part.rest_snap_pending or part.filter_mix == part.filter_mix_to) part.filter_mix_to = fmix_wanted;
        const fmix_target = part.filter_mix_to;
        const fmix_start = part.filter_mix;
        const fmix_per_sample = 1.0 / (FILTER_FADE_S * self.sample_rate);
        const fmix_step: f32 = if (fmix_target > fmix_start) fmix_per_sample else if (fmix_target < fmix_start) -fmix_per_sample else 0.0;
        const filter_stage: FilterStage = if (fmix_start == 1.0 and fmix_target == 1.0) .in else if (fmix_start == 0.0 and fmix_target == 0.0) .out else .fading;
        // Coming back from a bypass, the filters start from rest: their
        // states are from before the bypass.
        const filter_waking = fmix_start == 0.0 and fmix_target == 1.0;
        part.filter_mix = std.math.clamp(fmix_start + fmix_step * @as(f32, @floatFromInt(frames)), 0.0, 1.0);
        // Filter algorithm selection: 0=SVF, 1=Ladder, 2=Comb, 3=Formant, 4=Phaser, 5=Diode, 6=K35, 7=SallenKey
        const filt_algo_val: u8 = @intFromFloat(@max(0.0, @min(7.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_type)])))));
        const filt_algo: voice.FilterAlgorithm = @enumFromInt(filt_algo_val);
        // A change of the filter type fades over FILTER_FADE_S: the type that
        // was runs on in a copy of its state, the new one starts at rest. The
        // types share the state array, and the new one took the old one's
        // state for its own: S3-FilterSwitch heard 30 clicks in 40 switches,
        // the loudest 3 dB under the signal (#539).
        if (part.rest_snap_pending or !part.had_voice) {
            part.filt_algo_now = filt_algo;
            part.filt_fade_left = 0;
        }
        const filt_fade_start = filt_algo != part.filt_algo_now;
        if (filt_fade_start) {
            part.filt_fade_from = part.filt_algo_now;
            part.filt_algo_now = filt_algo;
            part.filt_fade_len = @max(1, @as(u32, @intFromFloat(FILTER_FADE_S * self.sample_rate)));
            part.filt_fade_left = part.filt_fade_len;
        }
        const filt_fade_len: u32 = if (part.filt_fade_left > 0) part.filt_fade_len else 0;
        const filt_fade_pos: u32 = part.filt_fade_len - part.filt_fade_left;
        const filt_fade_from = part.filt_fade_from;
        part.filt_fade_left -= @min(part.filt_fade_left, @as(u32, @intCast(frames)));
        // Filter 2 the same way, with its place (filter_two.zig).
        const two = part.two.next(
            filter_two.Arrangement.from(@floatCast(snap.values[@intFromEnum(param.ParamID.filter2_type)]), snap.values[@intFromEnum(param.ParamID.filter_routing)]),
            part.rest_snap_pending or !part.had_voice,
            @max(1, @as(u32, @intFromFloat(FILTER_FADE_S * self.sample_rate))),
            frames,
        );
        if (two.wakes) {
            part.f2_cutoff_smoother.current = part.f2_cutoff_smoother.target;
            part.f2_reso_smoother.current = part.f2_reso_smoother.target;
            part.f2_drive_smoother.current = part.f2_drive_smoother.target;
        }
        // SVF sub-mode: LP/HP/BP/Notch/Peak/Shelf/Allpass (only when algo=SVF)
        const svf_sub_val: u3 = @intFromFloat(@max(0.0, @min(6.0, @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_sub_mode)])))));
        const svf_sub_mode: filter.Mode = @enumFromInt(svf_sub_val);
        // Key tracking: MIDI note → cutoff modulation (0=off, 1=full tracking, C4=pivot)
        const keytrack_amt: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_keytrack)])), 0.0, 1.0);
        const need_svf_coeffs = (filt_algo == .svf or (filt_fade_len > 0 and filt_fade_from == .svf)) and keytrack_amt <= 0.0;
        const need_ladder_coeffs = (filt_algo == .ladder or (filt_fade_len > 0 and filt_fade_from == .ladder)) and keytrack_amt <= 0.0;
        const need_phaser_coeffs = (filt_algo == .phaser or (filt_fade_len > 0 and filt_fade_from == .phaser)) and keytrack_amt <= 0.0;
        const cutoff_buf = &pb.cutoff_buf;
        const reso_buf = &pb.reso_buf;
        const drive_buf = &pb.drive_buf;
        const morph_buf = &pb.morph_buf;
        const svf_coeffs_buf = &pb.svf_coeffs_buf;
        const ladder_coeffs_buf = &pb.ladder_coeffs_buf;
        const phaser_coeffs_buf = &pb.phaser_coeffs_buf;
        // Cutoff, resonance, drive and morph are smoothed per sample, and the
        // filter coefficients (a tan() each) follow them. When the smoothers
        // have settled and the cutoff is not swept by the LFO, every sample of
        // the block gets the same values: compute them once. This loop used to
        // cost about as much as several voices, also with no voice playing.
        //
        // The matrix gives cutoff and resonance once a block: they go from
        // where the last block left them to where they are, sample by sample.
        // At once, an LFO through the matrix stepped the cutoff every block
        // (2.7 ms), where the LFO's own route to it runs per sample (#532).
        // Nothing sounded: they start where they are.
        if (part.rest_snap_pending or !part.had_voice) {
            part.mod_cutoff_prev = mod_cutoff_amt;
            part.mod_reso_prev = mod_reso_amt;
            part.mod_morph_prev = mod_morph_amt;
        }
        const mod_cutoff_from = if (any_fast) fast.cutoff_from(&part.audio_rate, part.mod_cutoff_prev, mod_cutoff_amt, part.rest_snap_pending or !part.had_voice) else part.mod_cutoff_prev;
        const mod_reso_from = part.mod_reso_prev;
        const mod_morph_from = part.mod_morph_prev;
        const mod_moving = mod_cutoff_from != mod_cutoff_amt or mod_reso_from != mod_reso_amt or mod_morph_from != mod_morph_amt;
        part.mod_cutoff_prev = mod_cutoff_amt;
        part.mod_reso_prev = mod_reso_amt;
        part.mod_morph_prev = mod_morph_amt;
        const per_frame: f32 = 1.0 / @as(f32, @floatFromInt(@max(frames, 1)));
        const smoothers_settled = part.cutoff_smoother.is_settled() and part.reso_smoother.is_settled() and
            part.drive_smoother.is_settled() and part.morph_smoother.is_settled();
        const filter_params_static = !self.force_per_sample_filter_params and !mod_moving and !fast_cutoff and
            smoothers_settled;
        // Only the matrix moves them: the cutoff goes up or down by one factor
        // a sample (its ramp is straight in octaves), and so, near enough,
        // does the prewarped frequency. Two tan() a block instead of two a
        // sample: computed per sample, the ramp cost 17 % of a block of 8
        // voices under an LFO through the matrix.
        const ramp_step_oct = (mod_cutoff_amt - mod_cutoff_from) * per_frame;
        const ramp_first_oct = part.cutoff_smoother.current + mod_cutoff_from + ramp_step_oct;
        const ramp_last_oct = part.cutoff_smoother.current + mod_cutoff_amt;
        const ramp_only = !self.force_per_sample_filter_params and mod_moving and !fast_cutoff and
            smoothers_settled and frames > 1 and
            @min(ramp_first_oct, ramp_last_oct) >= CUTOFF_LOW_OCT and @max(ramp_first_oct, ramp_last_oct) <= CUTOFF_HIGH_OCT;
        if (ramp_only) {
            _ = part.cutoff_smoother.next();
            const reso_base = part.reso_smoother.next();
            const drive_now = std.math.clamp(part.drive_smoother.next(), 0.0, 1.0);
            const morph_base = part.morph_smoother.next();
            var cutoff_now = std.math.exp2(ramp_first_oct);
            const cutoff_by = std.math.exp2(ramp_step_oct);
            var g_now = filter.prewarp(cutoff_now, self.sample_rate);
            const g_last = filter.prewarp(std.math.exp2(ramp_last_oct), self.sample_rate);
            const g_by = std.math.pow(f64, g_last / g_now, 1.0 / @as(f64, @floatFromInt(frames - 1)));
            for (0..frames) |i| {
                const along = @as(f32, @floatFromInt(i + 1)) * per_frame;
                const reso = std.math.clamp(reso_base + (mod_reso_from + (mod_reso_amt - mod_reso_from) * along) * 0.5, 0.0, 1.0);
                cutoff_buf[i] = cutoff_now;
                reso_buf[i] = reso;
                drive_buf[i] = drive_now;
                morph_buf[i] = std.math.clamp(morph_base + mod_morph_from + (mod_morph_amt - mod_morph_from) * along, 0.0, 1.0);
                if (need_svf_coeffs) svf_coeffs_buf[i] = filter.voice_coeffs_for(g_now, reso);
                if (need_ladder_coeffs) ladder_coeffs_buf[i] = ladder_mod.coeffs_for(g_now, reso);
                if (need_phaser_coeffs) phaser_coeffs_buf[i] = filter.coeffs_for(g_now, reso);
                cutoff_now *= cutoff_by;
                g_now *= g_by;
            }
        }
        if (fast_cutoff) {
            @branchHint(.unlikely);
            fast.filter_params(&part.audio_rate, self.sample_rate, .{
                .cutoff_oct = &part.cutoff_smoother,
                .reso = &part.reso_smoother,
                .drive = &part.drive_smoother,
                .morph = &part.morph_smoother,
                .cutoff_out = cutoff_buf[0..frames],
                .reso_out = reso_buf[0..frames],
                .drive_out = drive_buf[0..frames],
                .morph_out = morph_buf[0..frames],
                .svf = if (need_svf_coeffs) svf_coeffs_buf[0..frames] else null,
                .ladder = if (need_ladder_coeffs) ladder_coeffs_buf[0..frames] else null,
                .phaser = if (need_phaser_coeffs) phaser_coeffs_buf[0..frames] else null,
            }, .{ mod_cutoff_from, mod_cutoff_amt }, .{ mod_reso_from, mod_reso_amt }, .{ mod_morph_from, mod_morph_amt });
        }
        const coeff_frames: usize = if (ramp_only or fast_cutoff) 0 else if (filter_params_static) 1 else frames;
        for (0..coeff_frames) |i| {
            const along = @as(f32, @floatFromInt(i + 1)) * per_frame;
            const cutoff_octave_mod = mod_cutoff_from + (mod_cutoff_amt - mod_cutoff_from) * along;
            const mod_reso_now = mod_reso_from + (mod_reso_amt - mod_reso_from) * along;
            const cutoff_mod = if (@abs(cutoff_octave_mod) > 0.001) std.math.exp2(cutoff_octave_mod) else 1.0;
            const base_cutoff = std.math.exp2(part.cutoff_smoother.next());
            const cutoff = std.math.clamp(base_cutoff * cutoff_mod, 20.0, 20000.0);
            const reso = std.math.clamp(part.reso_smoother.next() + mod_reso_now * 0.5, 0.0, 1.0);
            cutoff_buf[i] = cutoff;
            reso_buf[i] = reso;
            drive_buf[i] = std.math.clamp(part.drive_smoother.next(), 0.0, 1.0);
            morph_buf[i] = std.math.clamp(part.morph_smoother.next() + mod_morph_from + (mod_morph_amt - mod_morph_from) * along, 0.0, 1.0);
            if (need_svf_coeffs) svf_coeffs_buf[i] = filter.make_voice_coeffs(cutoff, reso, self.sample_rate);
            if (need_ladder_coeffs) ladder_coeffs_buf[i] = ladder_mod.make_coeffs(cutoff, reso, self.sample_rate);
            if (need_phaser_coeffs) phaser_coeffs_buf[i] = filter.make_coeffs(cutoff, reso, self.sample_rate);
        }
        if (filter_params_static) {
            @memset(cutoff_buf[1..frames], cutoff_buf[0]);
            @memset(reso_buf[1..frames], reso_buf[0]);
            @memset(drive_buf[1..frames], drive_buf[0]);
            @memset(morph_buf[1..frames], morph_buf[0]);
            if (need_svf_coeffs) @memset(svf_coeffs_buf[1..frames], svf_coeffs_buf[0]);
            if (need_ladder_coeffs) @memset(ladder_coeffs_buf[1..frames], ladder_coeffs_buf[0]);
            if (need_phaser_coeffs) @memset(phaser_coeffs_buf[1..frames], phaser_coeffs_buf[0]);
        }
        const cutoff = cutoff_buf[frames - 1];
        const reso = reso_buf[frames - 1];
        const filter_drive = drive_buf[frames - 1];

        // Pitch modulation from mod matrix: target[2] * 200 cents
        const lfo_pitch_cents: f32 = mod_pitch_amt * 200.0;

        // The pitch of the whole voice: what the matrix adds and the pitch
        // wheel, for every oscillator and the sub alike (the matrix used to
        // reach oscillator 1 only: a vibrato on three oscillators was a
        // beating). It moves in a straight line from its value at the end
        // of the last block to its value now, sample by sample: set once
        // per block it was a staircase of 344 steps a second that put
        // sidebands 50 dB beside a partial at 2 kHz under a mild vibrato.
        const bend_range: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.pitch_bend_range)])), 0.0, 24.0);
        const pitch_cents = lfo_pitch_cents + self.pitch_bend_now * bend_range * 100.0;
        // The factor on each sample's step of phase, against the pitch at the end of the block.
        const pitch_ramp = &pb.pitch_ramp;
        // Under an LFO at audio rate against the highest it can have.
        const fast_pitches: ?audio_rate_mod.Pitch = if (fast_pitch) fast.pitch_ramp(&part.audio_rate, pitch_cents, part.pitch_mod_prev, !part.had_voice, pitch_ramp[0..frames], pb.pitch_slow[0..frames]) else null;
        const pitch_mod_mult: f32 = if (fast_pitches) |p| p.top else std.math.exp2(pitch_cents / 1200.0);
        // Nothing sounded: a note begins at the pitch that stands.
        if (!part.had_voice) part.pitch_mod_prev = pitch_mod_mult;
        const pitch_moving = fast_pitch or part.pitch_mod_prev != pitch_mod_mult;
        if (fast_pitch) {
            // The ramp is written.
        } else if (pitch_moving) {
            const step = (pitch_mod_mult - part.pitch_mod_prev) / (@as(f32, @floatFromInt(frames)) * pitch_mod_mult);
            var value = part.pitch_mod_prev / pitch_mod_mult;
            for (pitch_ramp[0..frames]) |*scale| {
                value += step;
                scale.* = value;
            }
        } else {
            @memset(pitch_ramp[0..frames], 1.0);
        }
        // In the block after such an LFO the pitch without it has a way of its own.
        const pitch_slow = fast_pitch or (any_fast and audio_rate_mod.slow_goes_back(&part.audio_rate, pitch_cents, !part.had_voice, pb.pitch_slow[0..frames]));
        part.pitch_mod_prev = if (fast_pitches) |p| p.end else pitch_mod_mult;

        // The matrix on the level and on the place of the voices. Both are
        // the voice's: every oscillator, behind the filter. (They moved
        // oscillator 1 alone, before the filter, and once a block: a tremolo
        // was a staircase of 344.5 steps a second.) An amount of 1 doubles
        // the level, -1 takes it away. The place moves by the amount: 1 is
        // the way from the middle to one side. Nothing is turned down for
        // being on the other side: what stands left moves to the right.
        const level_mod: f32 = std.math.clamp(1.0 + mod_level_amt, 0.0, 2.0);
        const pan_mod: f32 = std.math.clamp(mod_pan_amt, -1.0, 1.0);
        if (!part.had_voice) {
            part.level_mod_prev = level_mod;
            part.pan_mod_prev = pan_mod;
        }
        const level_ramp = &pb.level_ramp;
        const level_moves = part.level_mod_prev != level_mod;
        if (level_moves) {
            const step = (level_mod - part.level_mod_prev) / @as(f32, @floatFromInt(frames));
            var value = part.level_mod_prev;
            for (level_ramp[0..frames]) |*gain| {
                value += step;
                gain.* = value;
            }
        } else {
            @memset(level_ramp[0..frames], level_mod);
        }
        part.level_mod_prev = level_mod;
        // A voice with a left and a right of its own (unison, oscillators
        // placed apart, grains) is moved channel by channel: each channel
        // has its place, the left one at -1 and the right one at 1, and the
        // one that is not on the side the voice moves to comes over, each
        // at equal power. In the middle of the way this is the identity; at
        // its end both stand on one side. What the two channels do not
        // share keeps its power all the way. (Which channel comes over
        // changes in the middle: the level of a channel has a corner there.
        // A law without it would not move the picture evenly, or would not
        // leave it whole in the middle.)
        const pan_placed = part.pan_mod_prev != 0.0 or pan_mod != 0.0;
        const pan_before = part.pan_mod_prev;
        const pan_ll = &pb.pan_ll;
        const pan_lr = &pb.pan_lr;
        const pan_rl = &pb.pan_rl;
        const pan_rr = &pb.pan_rr;
        if (pan_placed) {
            const step = (pan_mod - pan_before) / @as(f32, @floatFromInt(frames));
            var value = pan_before;
            for (0..frames) |i| {
                value += step;
                const left_angle = @max(0.0, value) * (std.math.pi / 2.0);
                const right_angle = (1.0 + @min(0.0, value)) * (std.math.pi / 2.0);
                pan_ll[i] = @cos(left_angle);
                pan_lr[i] = @sin(left_angle);
                pan_rl[i] = @cos(right_angle);
                pan_rr[i] = @sin(right_angle);
            }
        }
        part.pan_mod_prev = pan_mod;

        // Granular params (WP-190)
        const gran_density: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.gran_density)])), 0.0, 80.0);
        const gran_size: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.gran_size)])), 0.005, 0.25);
        const gran_scatter_norm: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.gran_scatter)])), 0.0, 1.0);
        const gran_pitch_rand: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.gran_pitch_rand)])), 0.0, 1.0);
        const gran_scatter_samples = gran_scatter_norm * @as(f32, @floatFromInt(granular_mod.SOURCE_SIZE)) * 0.25;
        const spec_freeze: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.spec_freeze)])) > 0.5;
        const spec_blur: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.spec_blur)])), 0.0, 1.0);
        const spec_shift: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.spec_shift)])), -24.0, 24.0);
        const phys_color: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.phys_excite_color)])), 0.0, 1.0);
        const live_source_capture_enabled: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.live_source_capture_enable)])) > 0.5;

        // The engines of the oscillators: what the controls ask for is taken
        // under a dip of the voices (see Part.take_engines).
        const engines = part.take_engines(.{
            @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_engine)]),
            @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_engine)]),
            @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_engine)]),
        }, part.files_wait(), level_ramp[0..frames], @max(1, @as(u32, @intFromFloat(Part.ENGINE_FADE_S * self.sample_rate))));
        // The voices take the ramp sample by sample only in a block that
        // is marked so; without the mark the dip was written and not heard.
        const engines_dip = part.engines_dipped;

        // OSC 1 parameters (aligned with UI paramBase(0) = 10)
        const wave_val: f32 = engines[0];
        const osc1_is_fm: bool = matches_engine_value(wave_val, FM_ENGINE_PARAM_VALUE);
        // The genetic oscillator reads its genome's table the wavetable's way.
        const osc1_is_wt: bool = matches_engine_value(wave_val, WT_ENGINE_PARAM_VALUE) or matches_engine_value(wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc1_is_granular: bool = matches_engine_value(wave_val, GRANULAR_ENGINE_PARAM_VALUE);
        const osc1_is_spectral: bool = matches_engine_value(wave_val, SPECTRAL_ENGINE_PARAM_VALUE);
        const osc1_is_physical: bool = matches_engine_value(wave_val, PHYSICAL_ENGINE_PARAM_VALUE);
        const osc1_is_sample: bool = matches_engine_value(wave_val, SAMPLE_ENGINE_PARAM_VALUE);
        const osc1_is_pd: bool = matches_engine_value(wave_val, PD_ENGINE_PARAM_VALUE);
        const osc1_is_formant_engine: bool = matches_engine_value(wave_val, FORMANT_ENGINE_PARAM_VALUE);
        const osc1_is_neural: bool = matches_engine_value(wave_val, NEURAL_ENGINE_PARAM_VALUE);
        const osc1_is_genetic: bool = matches_engine_value(wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc1_is_dedicated_engine = osc1_is_wt or osc1_is_fm or osc1_is_granular or osc1_is_spectral or osc1_is_physical or osc1_is_sample or osc1_is_pd or osc1_is_formant_engine or osc1_is_neural or osc1_is_genetic;
        const wave_int: u3 = if (!osc1_is_dedicated_engine) @intFromFloat(@max(0.0, @min(5.0, wave_val))) else 0;
        const wave: oscillator.WaveType = @enumFromInt(wave_int);
        const osc1_detune_cents: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
        const osc1_octave_val: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_octave)]);
        const base_osc1_level: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_level)]);
        const base_osc1_pan: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_pan)]);

        // The matrix moves the level and the place of the whole voice (see level_ramp), not of this oscillator.
        const osc1_level: f32 = std.math.clamp(base_osc1_level, 0.0, 1.0);
        const osc1_pan_val: f32 = std.math.clamp(base_osc1_pan, -1.0, 1.0);

        // OSC 1 pitch multiplier: octave shift and detune, times the pitch of the voice
        const osc1_pitch_mult = std.math.exp2(osc1_octave_val + osc1_detune_cents / 1200.0) * pitch_mod_mult;

        // OSC 1 equal-power pan: -3dB center, constant power across pan range
        const osc1_pan_theta = (std.math.clamp(osc1_pan_val, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
        const osc1_pan_l = @cos(osc1_pan_theta);
        const osc1_pan_r = @sin(osc1_pan_theta);

        // OSC 2 parameters (aligned with UI paramBase(1) = 15)
        const osc2_wave_val: f32 = engines[1];
        const osc2_is_fm: bool = matches_engine_value(osc2_wave_val, FM_ENGINE_PARAM_VALUE);
        // The genetic oscillator reads its genome's table the wavetable's way.
        const osc2_is_wt: bool = matches_engine_value(osc2_wave_val, WT_ENGINE_PARAM_VALUE) or matches_engine_value(osc2_wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc2_is_granular: bool = matches_engine_value(osc2_wave_val, GRANULAR_ENGINE_PARAM_VALUE);
        const osc2_is_spectral: bool = matches_engine_value(osc2_wave_val, SPECTRAL_ENGINE_PARAM_VALUE);
        const osc2_is_physical: bool = matches_engine_value(osc2_wave_val, PHYSICAL_ENGINE_PARAM_VALUE);
        const osc2_is_sample: bool = matches_engine_value(osc2_wave_val, SAMPLE_ENGINE_PARAM_VALUE);
        const osc2_is_pd: bool = matches_engine_value(osc2_wave_val, PD_ENGINE_PARAM_VALUE);
        const osc2_is_formant_engine: bool = matches_engine_value(osc2_wave_val, FORMANT_ENGINE_PARAM_VALUE);
        const osc2_is_neural: bool = matches_engine_value(osc2_wave_val, NEURAL_ENGINE_PARAM_VALUE);
        const osc2_is_genetic: bool = matches_engine_value(osc2_wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc2_is_dedicated_engine = osc2_is_wt or osc2_is_fm or osc2_is_granular or osc2_is_spectral or osc2_is_physical or osc2_is_sample or osc2_is_pd or osc2_is_formant_engine or osc2_is_neural or osc2_is_genetic;
        const osc2_wave_int: u3 = if (!osc2_is_dedicated_engine) @intFromFloat(@max(0.0, @min(5.0, osc2_wave_val))) else 0;
        const osc2_wave: oscillator.WaveType = @enumFromInt(osc2_wave_int);
        const osc2_detune_cents: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_detune)]);
        const osc2_octave_val: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_octave)]);
        const osc2_level: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_level)]);
        const osc2_pan_val: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_pan)]);
        const osc2_pitch_mult = std.math.exp2(osc2_octave_val + osc2_detune_cents / 1200.0) * pitch_mod_mult;

        // OSC 3 parameters (aligned with UI paramBase(2) = 20)
        const osc3_wave_val: f32 = engines[2];
        const osc3_is_fm: bool = matches_engine_value(osc3_wave_val, FM_ENGINE_PARAM_VALUE);
        // The genetic oscillator reads its genome's table the wavetable's way.
        const osc3_is_wt: bool = matches_engine_value(osc3_wave_val, WT_ENGINE_PARAM_VALUE) or matches_engine_value(osc3_wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc3_is_granular: bool = matches_engine_value(osc3_wave_val, GRANULAR_ENGINE_PARAM_VALUE);
        const osc3_is_spectral: bool = matches_engine_value(osc3_wave_val, SPECTRAL_ENGINE_PARAM_VALUE);
        const osc3_is_physical: bool = matches_engine_value(osc3_wave_val, PHYSICAL_ENGINE_PARAM_VALUE);
        const osc3_is_sample: bool = matches_engine_value(osc3_wave_val, SAMPLE_ENGINE_PARAM_VALUE);
        const osc3_is_pd: bool = matches_engine_value(osc3_wave_val, PD_ENGINE_PARAM_VALUE);
        const osc3_is_formant_engine: bool = matches_engine_value(osc3_wave_val, FORMANT_ENGINE_PARAM_VALUE);
        const osc3_is_neural: bool = matches_engine_value(osc3_wave_val, NEURAL_ENGINE_PARAM_VALUE);
        const osc3_is_genetic: bool = matches_engine_value(osc3_wave_val, GENETIC_ENGINE_PARAM_VALUE);
        const osc3_is_dedicated_engine = osc3_is_wt or osc3_is_fm or osc3_is_granular or osc3_is_spectral or osc3_is_physical or osc3_is_sample or osc3_is_pd or osc3_is_formant_engine or osc3_is_neural or osc3_is_genetic;
        const osc3_wave_int: u3 = if (!osc3_is_dedicated_engine) @intFromFloat(@max(0.0, @min(5.0, osc3_wave_val))) else 0;
        const osc3_wave: oscillator.WaveType = @enumFromInt(osc3_wave_int);
        const osc3_detune_cents: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_detune)]);
        const osc3_octave_val: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_octave)]);
        const osc3_level: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_level)]);
        const osc3_pan_val: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_pan)]);
        const osc3_pitch_mult = std.math.exp2(osc3_octave_val + osc3_detune_cents / 1200.0) * pitch_mod_mult;
        const has_multi_osc = osc2_level > 0.001 or osc3_level > 0.001;
        // Each oscillator where its pan knob says (#122). At pan 0 oscillators 2 and 3 were put at +0.7 and
        // -0.7 unseen, as soon as either had a level: oscillator 2 alone came
        // out on the right, a quarter of it on the left, while its knob read
        // the middle.
        const osc2_pan_eff: f32 = osc2_pan_val;
        const osc3_pan_eff: f32 = osc3_pan_val;
        const osc2_pan_theta = (std.math.clamp(osc2_pan_eff, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
        const osc2_pan_l = @cos(osc2_pan_theta);
        const osc2_pan_r = @sin(osc2_pan_theta);
        const osc3_pan_theta = (std.math.clamp(osc3_pan_eff, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
        const osc3_pan_l = @cos(osc3_pan_theta);
        const osc3_pan_r = @sin(osc3_pan_theta);

        // Sync/Ring parameters
        const osc2_sync: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_sync)])) > 0.5;
        const osc3_sync: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_sync)])) > 0.5;
        const osc2_ring: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_ring)])) > 0.5;
        const osc3_ring: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_ring)])) > 0.5;

        // Cross-Mod params (WP-179)
        const xmod2_mode_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_xmod_mode)]);
        const xmod2_amount: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_xmod_amount)])), 0.0, 1.0);
        const xmod3_mode_raw: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_xmod_mode)]);
        const xmod3_amount: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_xmod_amount)])), 0.0, 1.0);
        const xmod2_mode: cross_mod.Mode = @enumFromInt(@as(u2, @intFromFloat(@max(0.0, @min(3.0, xmod2_mode_raw)))));
        const xmod3_mode: cross_mod.Mode = @enumFromInt(@as(u2, @intFromFloat(@max(0.0, @min(3.0, xmod3_mode_raw)))));
        const any_xmod = xmod2_mode != .off or xmod3_mode != .off;

        // Table spread: each unison subvoice reads a different frame of the
        // wavetable. It has to stand in the configuration before the voices
        // are laid out (`recalculate`); set after it, as it was, every voice
        // read the same frame and the control did nothing.
        const wt_table_spread: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.wt_table_spread)])), 0.0, 1.0);

        // Unison params (WP-182) — 3 UnisonConfigs, once per block
        var uni1 = unison_mod.UnisonConfig.init();
        uni1.table_spread = wt_table_spread;
        uni1.count = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_count)])), 1.0, 16.0));
        uni1.detune = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_detune)])) / 100.0, 0.0, 4.0); // cents → semitones
        const uni1_spread_raw = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_spread)])), 0.0, 1.0);
        uni1.stereo_spread = if (uni1_spread_raw <= 0.0) 0.0 else std.math.clamp(@sqrt(uni1_spread_raw) * 1.15, 0.0, 1.0);
        uni1.curve = @enumFromInt(@as(u3, @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_curve)])), 0.0, 4.0))));
        uni1.phase_spread = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_phase)])), 0.0, 1.0);
        uni1.blend = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_uni_blend)])), 0.0, 1.0);
        uni1.recalculate();

        var uni2 = unison_mod.UnisonConfig.init();
        uni2.table_spread = wt_table_spread;
        uni2.count = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_count)])), 1.0, 16.0));
        uni2.detune = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_detune)])) / 100.0, 0.0, 4.0);
        const uni2_spread_raw = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_spread)])), 0.0, 1.0);
        uni2.stereo_spread = if (uni2_spread_raw <= 0.0) 0.0 else std.math.clamp(@sqrt(uni2_spread_raw) * 1.15, 0.0, 1.0);
        uni2.curve = @enumFromInt(@as(u3, @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_curve)])), 0.0, 4.0))));
        uni2.phase_spread = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_phase)])), 0.0, 1.0);
        uni2.blend = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_uni_blend)])), 0.0, 1.0);
        uni2.recalculate();

        var uni3 = unison_mod.UnisonConfig.init();
        uni3.table_spread = wt_table_spread;
        uni3.count = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_count)])), 1.0, 16.0));
        uni3.detune = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_detune)])) / 100.0, 0.0, 4.0);
        const uni3_spread_raw = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_spread)])), 0.0, 1.0);
        uni3.stereo_spread = if (uni3_spread_raw <= 0.0) 0.0 else std.math.clamp(@sqrt(uni3_spread_raw) * 1.15, 0.0, 1.0);
        uni3.curve = @enumFromInt(@as(u3, @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_curve)])), 0.0, 4.0))));
        uni3.phase_spread = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_phase)])), 0.0, 1.0);
        uni3.blend = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.osc3_uni_blend)])), 0.0, 1.0);
        uni3.recalculate();

        const any_unison = uni1.voice_count() > 1 or uni2.voice_count() > 1 or uni3.voice_count() > 1;
        // The granular engine pans its grains, so a voice with it is stereo.
        const granular_stereo = osc1_is_granular or (osc2_is_granular and osc2_level > 0.001) or (osc3_is_granular and osc3_level > 0.001);
        // The sub stands in the middle. With oscillator 1 beside it the two
        // have places of their own; the sub went along with the pan of
        // oscillator 1 while no other oscillator played, and to the middle
        // when one came in.
        const sub_beside = osc1_pan_val != 0.0 and @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.sub_level)])) > 0.001;
        const use_per_osc_stereo = any_unison or has_multi_osc or granular_stereo or sub_beside;

        // Wavetable params (WP-183)
        const any_wt = osc1_is_wt or osc2_is_wt or osc3_is_wt;
        const any_granular = osc1_is_granular or osc2_is_granular or osc3_is_granular;
        const any_spectral = osc1_is_spectral or osc2_is_spectral or osc3_is_spectral;
        const any_physical = osc1_is_physical or osc2_is_physical or osc3_is_physical;
        const any_formant_engine = osc1_is_formant_engine or osc2_is_formant_engine or osc3_is_formant_engine;
        // Both read the live source, which holds its seed from here on.
        if (any_granular or any_spectral) {
            if (!self.granular_seeded) self.seed_granular();
            if (part.source_stale != 0) clear_ahead.finish_source(part, &self.granular_seed);
        }
        const any_neural = osc1_is_neural or osc2_is_neural or osc3_is_neural;
        const any_genetic = osc1_is_genetic or osc2_is_genetic or osc3_is_genetic;
        const any_pd = osc1_is_pd or osc2_is_pd or osc3_is_pd;

        // FM params (WP-184) — read once per block
        const any_fm = osc1_is_fm or osc2_is_fm or osc3_is_fm;
        const fm_ratio = [3]f32{
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_ratio_1)])), 0.5, 16.0),
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_ratio_2)])), 0.5, 16.0),
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_ratio_3)])), 0.5, 16.0),
        };
        const fm_level = [3]f32{
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_level_1)])), 0.0, 1.0),
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_level_2)])), 0.0, 1.0),
            std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_level_3)])), 0.0, 1.0),
        };
        var fm_matrix_vals: [3][3]f32 = undefined;
        inline for (0..3) |src| {
            inline for (0..3) |dst| {
                fm_matrix_vals[src][dst] = std.math.clamp(@as(f32, @floatCast(snap.values[181 + src * 3 + dst])), 0.0, 10.0);
            }
        }
        const fm_feedback_global: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.fm_feedback)])), 0.0, 1.0);
        // Apply global feedback as multiplier on diagonal (self-modulation)
        if (fm_feedback_global > 0.001) {
            inline for (0..3) |fbi| {
                fm_matrix_vals[fbi][fbi] = @max(fm_matrix_vals[fbi][fbi], fm_feedback_global);
            }
        }
        const wt_frame_target: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.wt_frame_pos)])), 0.0, 1.0);
        // One-pole smoothing for click-free frame morphing (~20ms time constant at 48kHz)
        const wt_smooth_coeff: f32 = 1.0 - @exp(-1.0 / (0.020 * self.sample_rate));
        // The way through the table changes in a blend of a few milliseconds.
        const wt_along_target: f32 = if (snap.values[@intFromEnum(param.ParamID.wt_morph)] >= 0.5) 1.0 else 0.0;
        const wt_along_coeff: f32 = 1.0 - @exp(-1.0 / (WT_ALONG_GLIDE_S * self.sample_rate));
        // Frame position and way glide once per block, for every voice
        // alike. They used to be advanced inside the voice loop: with eight
        // voices the glide ran eight times as fast, each voice heard another
        // piece of it, and every new note put the held ones at the target at
        // once.
        const wt_frame_buf = &pb.wt_frame_buf;
        const wt_along_buf = &pb.wt_along_buf;
        const wt_swap_buf = &pb.wt_swap_buf;
        const wt_swap_step: f32 = 1.0 / (WT_SWAP_S * self.sample_rate);
        // What the matrix adds to the frame position goes in a straight
        // line from block to block and is not slowed by the glide of the
        // knob: an LFO moves the position as fast as it runs.
        const wt_mod_now: f32 = part.mod_targets[MOD_TARGET_WT_FRAME];
        if (!part.had_voice) {
            // Nothing sounded: a note begins where the controls stand.
            part.wt_frame_smooth = wt_frame_target;
            part.wt_along_smooth = wt_along_target;
            part.wt_mod_prev = wt_mod_now;
        }
        const wt_mod_step = (wt_mod_now - part.wt_mod_prev) / @as(f32, @floatFromInt(frames));
        var wt_mod = part.wt_mod_prev;
        for (0..frames) |i| {
            part.wt_frame_smooth += (wt_frame_target - part.wt_frame_smooth) * wt_smooth_coeff;
            part.wt_along_smooth += (wt_along_target - part.wt_along_smooth) * wt_along_coeff;
            // Arrived: one way is read again, not a blend of two.
            if (@abs(wt_along_target - part.wt_along_smooth) < 1e-4) part.wt_along_smooth = wt_along_target;
            wt_mod += wt_mod_step;
            wt_frame_buf[i] = std.math.clamp(part.wt_frame_smooth + wt_mod, 0.0, 1.0);
            wt_along_buf[i] = part.wt_along_smooth;
            part.wt_swap = @min(1.0, part.wt_swap + wt_swap_step);
            wt_swap_buf[i] = part.wt_swap;
        }
        part.wt_mod_prev = wt_mod_now;
        const had_voice = part.had_voice;
        part.had_voice = false;

        // Colored Noise + Sub-Osc params (WP-186)
        const noise_color: u8 = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.noise_color)])), 0.0, 2.0));
        const noise_stereo: bool = @as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.noise_stereo)])) > 0.5;
        const sub_level_val: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.sub_level)])), 0.0, 1.0);
        const sub_shape_val: u8 = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.sub_shape)])), 0.0, 2.0));
        const sub_octave_val: u8 = @intFromFloat(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.sub_octave)])), 0.0, 2.0));
        const multi_osc_headroom: f32 = mixer_gain(.{ osc1_level, osc2_level, osc3_level, sub_level_val });

        if (two.runs()) {
            // Smoothed as filter 1 is; one set of values while they rest.
            const f2_static = !self.force_per_sample_filter_params and part.f2_cutoff_smoother.is_settled() and
                part.f2_reso_smoother.is_settled() and part.f2_drive_smoother.is_settled();
            const f2_frames: usize = if (f2_static) 1 else frames;
            for (0..f2_frames) |i| {
                const f2_cutoff = std.math.exp2(part.f2_cutoff_smoother.next());
                const f2_reso = part.f2_reso_smoother.next();
                pb.f2_coeffs_buf[i] = filter.make_voice_coeffs(f2_cutoff, f2_reso, self.sample_rate);
                pb.f2_drive_buf[i] = part.f2_drive_smoother.next();
            }
            if (f2_static) {
                @memset(pb.f2_coeffs_buf[1..frames], pb.f2_coeffs_buf[0]);
                @memset(pb.f2_drive_buf[1..frames], pb.f2_drive_buf[0]);
            }
        }

        // Update phase modes on voice manager (applied on next note_on)
        self.configure_note_start(part, snap);

        // Warp params — 3 oscillators × 2 slots (WP-177 / WP-189); the amounts
        // glide (see WARP_AMOUNT_PARAMS).
        const warp_mode_params = WARP_MODE_PARAMS;
        const warp_bypass = [voice.OSC_COUNT]bool{
            osc1_is_granular or osc1_is_spectral or osc1_is_physical or osc1_is_sample or osc1_is_pd or osc1_is_formant_engine or osc1_is_neural,
            osc2_is_granular or osc2_is_spectral or osc2_is_physical or osc2_is_sample or osc2_is_pd or osc2_is_formant_engine or osc2_is_neural,
            osc3_is_granular or osc3_is_spectral or osc3_is_physical or osc3_is_sample or osc3_is_pd or osc3_is_formant_engine or osc3_is_neural,
        };
        var block_warp_slots: [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]voice.WarpSlotState = undefined;
        var any_warp = false;
        var any_wave_warp = false;
        var any_pwm_warp = false;
        // While an amount glides the slots are worked out for each sample
        // (pb.warp_ramp) and the voices read them sample by sample: once a
        // block for the part, not per voice.
        var warp_moving = false;
        inline for (0..voice.OSC_COUNT) |osc_idx| {
            inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
                const smoother = &part.warp_smoothers[osc_idx][slot_idx];
                smoother.set_target(std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(WARP_AMOUNT_PARAMS[osc_idx][slot_idx])])), 0.0, 1.0));
                // Below 1e-6 a slot does nothing. On the way to 0 the glide
                // reached its end only where the numbers do, 1.8 s later, and
                // as long the voices were worked out sample by sample.
                if (smoother.target <= 1e-6 and smoother.current <= 1e-6) smoother.current = smoother.target;
                if (!smoother.is_settled()) warp_moving = true;
            }
        }
        // Changed while nothing sounded: no glide under the first note.
        warp_moving = warp_moving and !part.rest_snap_pending;
        if (!warp_moving) {
            inline for (0..voice.OSC_COUNT) |osc_idx| {
                inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| part.warp_smoothers[osc_idx][slot_idx].current = part.warp_smoothers[osc_idx][slot_idx].target;
            }
        } else {
            for (0..frames) |i| {
                inline for (0..voice.OSC_COUNT) |osc_idx| {
                    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
                        const slot = decode_warp_slot(
                            @as(f32, @floatCast(snap.values[@intFromEnum(warp_mode_params[osc_idx][slot_idx])])),
                            part.warp_smoothers[osc_idx][slot_idx].next(),
                        );
                        pb.warp_ramp[i][osc_idx][slot_idx] = if (warp_bypass[osc_idx]) voice.WarpSlotState{} else slot;
                    }
                }
            }
            var modes: [voice.OSC_COUNT][voice.WARP_SLOT_COUNT]f32 = undefined;
            inline for (0..voice.OSC_COUNT) |osc_idx| {
                inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| modes[osc_idx][slot_idx] = @floatCast(snap.values[@intFromEnum(warp_mode_params[osc_idx][slot_idx])]);
            }
            warp_edges.look_ahead(&pb.warp_ahead, part.warp_smoothers, modes, warp_bypass, decode_warp_slot);
        }
        pb.warp_moving = warp_moving;
        part.warp_ebb -|= frames;
        inline for (0..voice.OSC_COUNT) |osc_idx| {
            inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
                // The slots of the block: where the amounts stand at its end.
                const raw_slot = decode_warp_slot(
                    @as(f32, @floatCast(snap.values[@intFromEnum(warp_mode_params[osc_idx][slot_idx])])),
                    part.warp_smoothers[osc_idx][slot_idx].current,
                );
                const slot = if (warp_bypass[osc_idx])
                    voice.WarpSlotState{}
                else
                    raw_slot;
                block_warp_slots[osc_idx][slot_idx] = slot;
                any_warp = any_warp or is_warp_slot_active(slot);
                any_wave_warp = any_wave_warp or (slot.amount > 1e-6 and slot.wave_mode != 0);
                any_pwm_warp = any_pwm_warp or (slot.amount > 1e-6 and slot.phase_mode == @intFromEnum(warp.PhaseWarpMode.pwm));
            }
        }

        // The fade of a path, and the block in which it starts.
        if (any_warp or warp_moving) part.warp_ebb = @as(usize, @intFromFloat(warp_edges.WarpEdges.FADE)) + 2 * BLOCK_SIZE;

        // WP-187: Quality tier (once per block)
        const quality_tier = quality_mod.from_param(snap.values[@intFromEnum(param.ParamID.quality_tier)]);

        // Master volume
        const master_vol: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.master_volume)]);

        // How far the fade of a voice that has to end now comes per sample.
        const choke_step: f32 = 1.0 / @max(1.0, envelope.CHOKE_S * self.sample_rate);

        // What the voices and the master are made with.
        pb.attack_s = attack_s;
        pb.decay_s = decay_s;
        pb.sustain = sustain;
        pb.release_s = release_s;
        pb.fmix_start = fmix_start;
        pb.fmix_step = fmix_step;
        pb.filter_stage = filter_stage;
        pb.filter_waking = filter_waking;
        pb.filt_algo = filt_algo;
        pb.filt_fade_from = filt_fade_from;
        pb.filt_fade_start = filt_fade_start;
        pb.filt_fade_pos = filt_fade_pos;
        pb.filt_fade_len = filt_fade_len;
        pb.svf_sub_mode = svf_sub_mode;
        pb.keytrack_amt = keytrack_amt;
        pb.cutoff = cutoff;
        pb.reso = reso;
        pb.filter_drive = filter_drive;
        pb.filter_params_static = filter_params_static;
        pb.pitch_mod_mult = pitch_mod_mult;
        pb.pitch_moving = pitch_moving;
        pb.has_pitch_slow = pitch_slow;
        pb.level_mod = level_mod;
        pb.pan_mod = pan_mod;
        pb.level_moves = level_moves or engines_dip;
        pb.pan_placed = pan_placed;
        pb.pan_before = pan_before;
        pb.gran_density = gran_density;
        pb.gran_size = gran_size;
        pb.gran_pitch_rand = gran_pitch_rand;
        pb.gran_scatter_samples = gran_scatter_samples;
        pb.spec_freeze = spec_freeze;
        pb.spec_blur = spec_blur;
        pb.phys_color = phys_color;
        pb.spec_shift = spec_shift;
        pb.osc1_is_fm = osc1_is_fm;
        pb.osc1_is_wt = osc1_is_wt;
        pb.osc1_is_granular = osc1_is_granular;
        pb.osc1_is_spectral = osc1_is_spectral;
        pb.osc1_is_physical = osc1_is_physical;
        pb.osc1_is_sample = osc1_is_sample;
        pb.samples = sample_slots.Block.take(&part.samples, .{ osc1_is_sample, osc2_is_sample, osc3_is_sample }, part.voices_out, snap);
        pb.osc1_is_pd = osc1_is_pd;
        pb.osc1_is_formant_engine = osc1_is_formant_engine;
        pb.osc1_is_neural = osc1_is_neural;
        pb.osc1_is_genetic = osc1_is_genetic;
        pb.osc1_is_dedicated_engine = osc1_is_dedicated_engine;
        pb.wave = wave;
        pb.osc1_level = osc1_level;
        pb.osc1_pan_val = osc1_pan_val;
        pb.osc1_pitch_mult = osc1_pitch_mult;
        pb.osc1_pan_l = osc1_pan_l;
        pb.osc1_pan_r = osc1_pan_r;
        pb.osc2_is_fm = osc2_is_fm;
        pb.osc2_is_wt = osc2_is_wt;
        pb.osc2_is_granular = osc2_is_granular;
        pb.osc2_is_spectral = osc2_is_spectral;
        pb.osc2_is_physical = osc2_is_physical;
        pb.osc2_is_sample = osc2_is_sample;
        pb.osc2_is_pd = osc2_is_pd;
        pb.osc2_is_formant_engine = osc2_is_formant_engine;
        pb.osc2_is_neural = osc2_is_neural;
        pb.osc2_is_genetic = osc2_is_genetic;
        pb.osc2_is_dedicated_engine = osc2_is_dedicated_engine;
        pb.osc2_wave = osc2_wave;
        pb.osc2_level = osc2_level;
        pb.osc2_pitch_mult = osc2_pitch_mult;
        pb.osc3_is_fm = osc3_is_fm;
        pb.osc3_is_wt = osc3_is_wt;
        pb.osc3_is_granular = osc3_is_granular;
        pb.osc3_is_spectral = osc3_is_spectral;
        pb.osc3_is_physical = osc3_is_physical;
        pb.osc3_is_sample = osc3_is_sample;
        pb.osc3_is_pd = osc3_is_pd;
        pb.osc3_is_formant_engine = osc3_is_formant_engine;
        pb.osc3_is_neural = osc3_is_neural;
        pb.osc3_is_genetic = osc3_is_genetic;
        pb.osc3_is_dedicated_engine = osc3_is_dedicated_engine;
        pb.osc3_wave = osc3_wave;
        pb.warp_dc = .{
            part.warp_mean[0].of(wave, block_warp_slots[0]),
            part.warp_mean[1].of(osc2_wave, block_warp_slots[1]),
            part.warp_mean[2].of(osc3_wave, block_warp_slots[2]),
        };
        pb.osc3_level = osc3_level;
        pb.osc3_pitch_mult = osc3_pitch_mult;
        pb.has_multi_osc = has_multi_osc;
        pb.osc2_pan_eff = osc2_pan_eff;
        pb.osc3_pan_eff = osc3_pan_eff;
        pb.osc2_pan_l = osc2_pan_l;
        pb.osc2_pan_r = osc2_pan_r;
        pb.osc3_pan_l = osc3_pan_l;
        pb.osc3_pan_r = osc3_pan_r;
        pb.osc2_sync = osc2_sync;
        pb.osc3_sync = osc3_sync;
        pb.osc2_ring = osc2_ring;
        pb.osc3_ring = osc3_ring;
        pb.xmod2_amount = xmod2_amount;
        pb.xmod3_amount = xmod3_amount;
        pb.xmod2_mode = xmod2_mode;
        pb.xmod3_mode = xmod3_mode;
        pb.any_xmod = any_xmod;
        pb.uni1 = uni1;
        pb.uni2 = uni2;
        pb.uni3 = uni3;
        pb.any_unison = any_unison;
        const unison_alike = pb.unison_takes.set(if (part.rest_snap_pending or !had_voice) null else &part.unison_stand, .{ &uni1, &uni2, &uni3 }, .{ wave, osc2_wave, osc3_wave }, .{ osc1_level, osc2_level, osc3_level }, .{ osc1_pan_val, osc2_pan_eff, osc3_pan_eff });
        part.unison_stand = pb.unison_takes.now;
        pb.plain_unison = any_unison and unison_alike and !(any_warp or warp_moving or osc2_sync or osc3_sync or osc2_ring or osc3_ring or any_xmod or
            any_wt or any_granular or any_spectral or any_physical or osc1_is_sample or osc2_is_sample or osc3_is_sample or
            any_formant_engine or any_neural or any_genetic or any_pd or any_fm);
        pb.use_per_osc_stereo = use_per_osc_stereo;
        pb.any_wt = any_wt;
        pb.any_granular = any_granular;
        pb.any_spectral = any_spectral;
        pb.readers_alone = live_source_capture_enabled and sub_level_val <= 0.001 and
            (osc1_is_granular or osc1_is_spectral or osc1_level <= 0.001) and
            (osc2_is_granular or osc2_is_spectral or osc2_level <= 0.001) and
            (osc3_is_granular or osc3_is_spectral or osc3_level <= 0.001);
        pb.any_physical = any_physical;
        pb.any_formant_engine = any_formant_engine;
        pb.any_neural = any_neural;
        pb.any_genetic = any_genetic;
        pb.any_pd = any_pd;
        pb.any_fm = any_fm;
        pb.fm_ratio = fm_ratio;
        pb.fm_level = fm_level;
        pb.fm_matrix_vals = fm_matrix_vals;
        pb.noise_color = noise_color;
        const noise_keytrack: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.noise_keytrack)]);
        pb.noise_keytrack = if (noise_keytrack == noise_keytrack) std.math.clamp(noise_keytrack, 0.0, 1.0) else 0.0;
        pb.noise_stereo = noise_stereo;
        pb.sub_level_val = sub_level_val;
        pb.sub_shape_val = sub_shape_val;
        pb.sub_octave_val = sub_octave_val;
        pb.multi_osc_headroom = multi_osc_headroom;
        pb.two = two;
        pb.block_warp_slots = block_warp_slots;
        pb.any_warp = any_warp;
        pb.any_wave_warp = any_wave_warp;
        pb.any_pwm_warp = any_pwm_warp;
        pb.quality_tier = quality_tier;
        pb.choke_step = choke_step;
        pb.fmix_target = fmix_target;
        pb.live_source_capture_enabled = live_source_capture_enabled;
        pb.master_vol = master_vol;
    }

    /// The envelopes of the notes of `part` that sound already take attack,
    /// decay, sustain and release as they are now (a note struck in this
    /// block starts with them anyway).
    fn apply_adsr_live(self: *Engine, part: *const Part, attack_s: f32, decay_s: f32, sustain: f32, release_s: f32) void {
        for (&self.voice_pool.hot, &self.voice_pool.cold, 0..) |*hot, *cold, ci| {
            if (!@reduce(.Or, @as(@Vector(voice.CHUNK_SIZE, bool), hot.active))) continue;
            for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si] or cold.layer[si] != part.index) continue;
                const voice_idx: usize = ci * voice.CHUNK_SIZE + si;
                if (cold.age[si] != self.note_age[voice_idx]) continue;
                const by = (&self.voice_mod.voices[voice_idx]).env_factor;
                self.envelopes[voice_idx].set_params_live(attack_s, env_key_follow.time(decay_s, by), sustain, env_key_follow.time(release_s, by), self.sample_rate);
            }
        }
    }

    /// The voices of the sound, mixed onto their buses. Returns one bit for
    /// each bus a voice went to.
    fn run_voices(self: *Engine, part: *Part, pb: *const PartBlock, main_bus: *[2][BLOCK_SIZE]f32, frames: usize) u16 {
        // The sample loop is there twice (with and without the scopes, #540).
        @setEvalBranchQuota(8000);

        // In locals, as they were before they had a struct: the loop below
        // reads them for every sample, and writes through other pointers.
        const drift_intensity = pb.drift_intensity;
        const attack_s = pb.attack_s;
        const decay_s = pb.decay_s;
        const sustain = pb.sustain;
        const release_s = pb.release_s;
        const fmix_start = pb.fmix_start;
        const fmix_step = pb.fmix_step;
        const filter_stage = pb.filter_stage;
        const filter_waking = pb.filter_waking;
        const filt_algo = pb.filt_algo;
        const filt_fade_from = pb.filt_fade_from;
        const filt_fade_start = pb.filt_fade_start;
        const filt_fade_pos = pb.filt_fade_pos;
        const filt_fade_len = pb.filt_fade_len;
        const svf_sub_mode = pb.svf_sub_mode;
        const keytrack_amt = pb.keytrack_amt;
        const cutoff_buf = &pb.cutoff_buf;
        const reso_buf = &pb.reso_buf;
        const drive_buf = &pb.drive_buf;
        const morph_buf = &pb.morph_buf;
        const svf_coeffs_buf = &pb.svf_coeffs_buf;
        const ladder_coeffs_buf = &pb.ladder_coeffs_buf;
        const phaser_coeffs_buf = &pb.phaser_coeffs_buf;
        const cutoff = pb.cutoff;
        const reso = pb.reso;
        const filter_drive = pb.filter_drive;
        const pitch_mod_mult = pb.pitch_mod_mult;
        // The part's pitch ramp; a voice with a pitch of its own (#541) has its own.
        const part_pitch_moving = pb.pitch_moving;
        const part_pitch_ramp = &pb.pitch_ramp;
        const level_mod = pb.level_mod;
        const pan_mod = pb.pan_mod;
        const level_ramp = &pb.level_ramp;
        const level_moves = pb.level_moves;
        const pan_placed = pb.pan_placed;
        const pan_before = pb.pan_before;
        const pan_ll = &pb.pan_ll;
        const pan_lr = &pb.pan_lr;
        const pan_rl = &pb.pan_rl;
        const pan_rr = &pb.pan_rr;
        const gran_density = pb.gran_density;
        const gran_size = pb.gran_size;
        const gran_pitch_rand = pb.gran_pitch_rand;
        const gran_scatter_samples = pb.gran_scatter_samples;
        const spec_freeze = pb.spec_freeze;
        const spec_blur = pb.spec_blur;
        const phys_color = pb.phys_color;
        const spec_shift = pb.spec_shift;
        const osc1_is_fm = pb.osc1_is_fm;
        const osc1_is_wt = pb.osc1_is_wt;
        const osc1_is_granular = pb.osc1_is_granular;
        const osc1_is_spectral = pb.osc1_is_spectral;
        const osc1_is_physical = pb.osc1_is_physical;
        const osc1_is_sample = pb.osc1_is_sample;
        const osc1_is_pd = pb.osc1_is_pd;
        const osc1_is_formant_engine = pb.osc1_is_formant_engine;
        const osc1_is_neural = pb.osc1_is_neural;
        const osc1_is_genetic = pb.osc1_is_genetic;
        const osc1_is_dedicated_engine = pb.osc1_is_dedicated_engine;
        const wave = pb.wave;
        const osc1_level = pb.osc1_level;
        const osc1_pan_val = pb.osc1_pan_val;
        const osc1_pitch_mult = pb.osc1_pitch_mult;
        const osc1_pan_l = pb.osc1_pan_l;
        const osc1_pan_r = pb.osc1_pan_r;
        const osc2_is_fm = pb.osc2_is_fm;
        const osc2_is_wt = pb.osc2_is_wt;
        const osc2_is_granular = pb.osc2_is_granular;
        const osc2_is_spectral = pb.osc2_is_spectral;
        const osc2_is_physical = pb.osc2_is_physical;
        const osc2_is_sample = pb.osc2_is_sample;
        const osc2_is_pd = pb.osc2_is_pd;
        const osc2_is_formant_engine = pb.osc2_is_formant_engine;
        const osc2_is_neural = pb.osc2_is_neural;
        const osc2_is_genetic = pb.osc2_is_genetic;
        const osc2_is_dedicated_engine = pb.osc2_is_dedicated_engine;
        const osc2_wave = pb.osc2_wave;
        const osc2_level = pb.osc2_level;
        const osc2_pitch_mult = pb.osc2_pitch_mult;
        const osc3_is_fm = pb.osc3_is_fm;
        const osc3_is_wt = pb.osc3_is_wt;
        const osc3_is_granular = pb.osc3_is_granular;
        const osc3_is_spectral = pb.osc3_is_spectral;
        const osc3_is_physical = pb.osc3_is_physical;
        const osc3_is_sample = pb.osc3_is_sample;
        const osc3_is_pd = pb.osc3_is_pd;
        const osc3_is_formant_engine = pb.osc3_is_formant_engine;
        const osc3_is_neural = pb.osc3_is_neural;
        const osc3_is_genetic = pb.osc3_is_genetic;
        // The table each oscillator reads, chosen once a block: a
        // genetic one its genome's, the others the wavetable's.
        const wt_now = [voice.OSC_COUNT]*const wavetable_mod.WavetableEngine{
            if (osc1_is_genetic) part.genome.now else part.wt_engine,
            if (osc2_is_genetic) part.genome.now else part.wt_engine,
            if (osc3_is_genetic) part.genome.now else part.wt_engine,
        };
        const wt_was = [voice.OSC_COUNT]?*const wavetable_mod.WavetableEngine{
            if (osc1_is_genetic) part.genome.before else part.wt_before,
            if (osc2_is_genetic) part.genome.before else part.wt_before,
            if (osc3_is_genetic) part.genome.before else part.wt_before,
        };
        const osc3_is_dedicated_engine = pb.osc3_is_dedicated_engine;
        const osc3_wave = pb.osc3_wave;
        const osc3_level = pb.osc3_level;
        const osc3_pitch_mult = pb.osc3_pitch_mult;
        const has_multi_osc = pb.has_multi_osc;
        const osc2_pan_eff = pb.osc2_pan_eff;
        const osc3_pan_eff = pb.osc3_pan_eff;
        const osc2_pan_l = pb.osc2_pan_l;
        const osc2_pan_r = pb.osc2_pan_r;
        const osc3_pan_l = pb.osc3_pan_l;
        const osc3_pan_r = pb.osc3_pan_r;
        const osc2_sync = pb.osc2_sync;
        const osc3_sync = pb.osc3_sync;
        const osc2_ring = pb.osc2_ring;
        const osc3_ring = pb.osc3_ring;
        const xmod2_amount = pb.xmod2_amount;
        const xmod3_amount = pb.xmod3_amount;
        const xmod2_mode = pb.xmod2_mode;
        const xmod3_mode = pb.xmod3_mode;
        const any_xmod = pb.any_xmod;
        const uni1 = pb.uni1;
        const uni2 = pb.uni2;
        const uni3 = pb.uni3;
        const any_unison = pb.any_unison;
        const any_wt = pb.any_wt;
        const any_granular = pb.any_granular;
        const any_spectral = pb.any_spectral;
        const any_physical = pb.any_physical;
        const any_formant_engine = pb.any_formant_engine;
        const any_neural = pb.any_neural;
        const any_genetic = pb.any_genetic;
        const any_pd = pb.any_pd;
        const any_fm = pb.any_fm;
        const fm_ratio = pb.fm_ratio;
        const fm_level = pb.fm_level;
        const fm_matrix_vals = pb.fm_matrix_vals;
        const wt_frame_buf = &pb.wt_frame_buf;
        const wt_along_buf = &pb.wt_along_buf;
        const wt_swap_buf = &pb.wt_swap_buf;
        const noise_color = pb.noise_color;
        const noise_stereo = pb.noise_stereo;
        const sub_level_val = pb.sub_level_val;
        const sub_shape_val = pb.sub_shape_val;
        const sub_octave_val = pb.sub_octave_val;
        const multi_osc_headroom = pb.multi_osc_headroom;
        const two = &pb.two;
        const block_warp_slots = pb.block_warp_slots;
        const any_warp = pb.any_warp;
        const any_wave_warp = pb.any_wave_warp;
        const any_pwm_warp = pb.any_pwm_warp;
        const quality_tier = pb.quality_tier;
        const choke_step = pb.choke_step;
        var active_bus_mask: u16 = 0;

        // Attack, decay, sustain or release moved: the notes that sound take
        // it (#532). Apart from the loop below, which runs every block: in it
        // the call cost the voices 1 to 2 % at 32 and 64 of them.
        if (pb.adsr_moved) self.apply_adsr_live(part, attack_s, decay_s, sustain, release_s);

        // What the part gives each voice for what it has of its own (#541).
        const vm_active = (&self.voice_mod.parts[part.index]).setup.active;
        const vm_ctx = voice_mod_mod.BlockCtx{
            .frames = frames,
            .cutoff = cutoff_buf,
            .reso = reso_buf,
            .morph = morph_buf,
            .part_static = pb.filter_params_static,
            .pitch_ramp = part_pitch_ramp,
            .pitch_moving = part_pitch_moving,
            .level_ramp = level_ramp,
            .keytrack = keytrack_amt,
            .algo = filt_algo,
            .need_svf = filt_algo == .svf or (filt_fade_len > 0 and filt_fade_from == .svf),
            .need_ladder = filt_algo == .ladder or (filt_fade_len > 0 and filt_fade_from == .ladder),
            .sample_rate = self.sample_rate,
        };

        // Whether an ordinary voice of this block leaves its ladder to the
        // queue (ladder_queue.zig); what a voice has of its own is asked below.
        const ladders_wait = filt_algo == .ladder and filter_stage == .in and filt_fade_len == 0 and !two.runs() and
            !pan_placed and !level_moves and !self.force_voice_ramps and
            drive_buf[0] <= FilterDrive.REST and drive_buf[frames - 1] <= FilterDrive.REST and
            !(builtin.is_test and self.test_ladders_alone);
        const ladders_moving: ?[*]const ladder_mod.LadderCoeffs = if (pb.filter_params_static) null else ladder_coeffs_buf;

        // AoSoA voice loop
        for (&self.voice_pool.hot, &self.voice_pool.cold, 0..) |*hot, *cold, ci| {
            // A chunk without a sounding voice is skipped as a whole: stepping
            // through its slots one by one was a quarter of an idle block.
            if (!@reduce(.Or, @as(@Vector(voice.CHUNK_SIZE, bool), hot.active))) continue;
            for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si]) continue;
                // The voices of other layers are theirs.
                if (cold.layer[si] != part.index) continue;
                part.had_voice = true;

                const voice_idx: usize = ci * voice.CHUNK_SIZE + si;
                const env = &self.envelopes[voice_idx];
                // A new note in this voice: the voice manager gives every
                // note its own age. (This was read from the stage: `attack`
                // on a voice whose envelope was not in its attack. A voice
                // taken while its envelope still was, or let go or choked
                // before its first block, was not seen as a new note: it
                // went on with the envelope, the filters' history and the
                // gear of the note before.)
                const note_started = cold.age[si] != self.note_age[voice_idx];
                // What the voice manager asks of the voice besides.
                const release_asked = hot.env_stage[si] == .release;
                // A mono voice that goes to another key (#541), before what
                // the voice manager asks besides: a move and the last key
                // let go in one block start the voice again and let it go.
                if (!note_started and self.voice_mod.live[voice_idx] and self.voice_mod.take_move(voice_idx, part.index, env, &hot.amplitude[si])) {
                    const by = (&self.voice_mod.voices[voice_idx]).env_factor;
                    env.set_params(attack_s, env_key_follow.time(decay_s, by), sustain, env_key_follow.time(release_s, by), self.sample_rate);
                }

                if (note_started and hot.env_stage[si] == .choke) {
                    // Ended before its first block (its key was struck
                    // again between two blocks, it gave way at once, or
                    // it was choked with its note-on): it never sounds.
                    self.note_age[voice_idx] = cold.age[si];
                    self.choke_pos[voice_idx] = 0.0;
                    self.sound_left[voice_idx] = 0;
                    env.stage = .idle;
                    env.value = 0.0;
                    hot.env_stage[si] = .idle;
                    hot.env_value[si] = 0.0;
                    hot.active[si] = false;
                    continue;
                }

                if (note_started) {
                    self.note_age[voice_idx] = cold.age[si];
                    self.voice_width[voice_idx] = .new;
                    // Reset per-voice state that lives outside VoiceCold/VoiceHot.
                    // Without this, reused voices can leak formant/comb history into
                    // the next note and create hard attack clicks.
                    hot.prev_output[si] = 0.0;
                    cold.phase_rest[si] = std.mem.zeroes(@TypeOf(cold.phase_rest[si]));
                    cold.mix_dc_x_l[si] = 0.0;
                    cold.mix_dc_y_l[si] = 0.0;
                    cold.mix_dc_x_r[si] = 0.0;
                    cold.mix_dc_y_r[si] = 0.0;
                    // The gear of the voice (comb, formant filter, the engines
                    // behind the oscillators, the oversampler) returns to its
                    // start state when this note first uses it; see `Gear`.
                    // The built-in material swells by 3 dB: a note on it
                    // starts where every other does, to be as loud.
                    self.note_source_pos[voice_idx] = if (pb.readers_alone) 0 else part.live_write_pos;
                    self.note_on_material[voice_idx] = pb.readers_alone;
                    self.material_pos[voice_idx] = 0;
                    self.gear_fresh[voice_idx] = 0;
                    self.filter_fades_begin(voice_idx);
                    if (self.eager_gear) self.refresh_all_gear(voice_idx);
                    // #545: the latency of the note, kept until it ends: a
                    // quality chosen while it sounds is for the notes after.
                    self.os_latency[voice_idx] = os_latency_of(quality_tier);
                    self.os_running[voice_idx] = false;
                    if (self.os_latency[voice_idx] > 0) self.os_align[voice_idx].start();
                    for (&self.edge_pool[voice_idx]) |*path| path.note_start();
                    // The side voices' sync steps start empty with the note (#530).
                    if (osc2_sync or osc3_sync) unison_sync.note_start(&self.uni_sync[voice_idx], &self.side_blep[voice_idx]);
                    cold.noise_track[si].note_start();
                    if (voice_idx < unison_edges.POOL_VOICES) {
                        for (&self.unison_edge_pool[voice_idx]) |*path| path.note_start();
                    }
                    // Its velocity, envelopes, glide and expressions (#541),
                    // and its level from its velocity and the velocity curve.
                    hot.amplitude[si] = self.voice_mod.note_start(voice_idx, part.index, @intCast(cold.note[si] & 0x7F), @intCast(cold.velocity[si] & 0x7F), hot.phase_inc[si]);
                    const by = (&self.voice_mod.voices[voice_idx]).env_factor;
                    env.set_params(attack_s, env_key_follow.time(decay_s, by), sustain, env_key_follow.time(release_s, by), self.sample_rate);
                    env.note_on();
                    // Let go before its first block (struck and let go
                    // between two blocks: a ratchet of the arpeggiator with
                    // a short gate): it sounds for the length of a block
                    // and is let go then. It used to be dropped without a
                    // sound. (Counted in samples: a host cuts its blocks
                    // where its events are, and the note must not last one
                    // sample because a parameter moved at that moment.)
                    self.sound_left[voice_idx] = if (release_asked) BLOCK_SIZE else 0;
                } else if (release_asked and self.sound_left[voice_idx] == 0 and env.stage != .release and env.stage != .idle) {
                    env.note_off();
                    self.voice_mod.release(voice_idx, part.index);
                }
                // Its key was struck again, or it gives way to a new note:
                // the voice fades out within a few milliseconds, whatever
                // its envelope does meanwhile. The fade is a ramp over its
                // level for this block; the envelope and the loops that mix
                // the voice stay as they are for every other voice.
                if (note_started) self.choke_pos[voice_idx] = 0.0;

                // What the voice has of its own in this block (#541): the
                // step of its phase at the end of the block and its own pitch
                // ramp, its own filter, level and place (voice_mod.zig).
                // Nothing of its own: the part's, as always.
                // A voice with nothing of its own is not asked (its step of
                // phase is its note's: the last block of its own put it back).
                // The analog drift moves its cutoff on either way.
                const drift_cutoff = self.drift.cutoff_offset(@intCast(voice_idx), drift_intensity);
                const stereo_noise = noise_stereo and wave == .noise;
                const width = self.voice_width[voice_idx];
                const use_per_osc_stereo = pb.use_per_osc_stereo or (width == .sides and !stereo_noise);
                if (width != .sides and (use_per_osc_stereo or stereo_noise)) {
                    @branchHint(.unlikely);
                    if (width == .middle) self.part_voice(voice_idx, cold, si, osc1_pan_l, osc1_pan_r, two, filt_fade_len > 0);
                    self.voice_width[voice_idx] = .sides;
                } else if (width == .new) self.voice_width[voice_idx] = .middle;

                const own: voice_mod_mod.Out = if (vm_active or self.voice_mod.live[voice_idx]) blk: {
                    const out = self.voice_mod.block(voice_idx, part.index, &vm_ctx, drift_cutoff / 12.0);
                    hot.phase_inc[si] = out.inc;
                    break :blk out;
                } else .{ .inc = 0.0 };
                const pitch_ramp: *const [BLOCK_SIZE]f32 = own.pitch_ramp orelse part_pitch_ramp;
                const pitch_moving = part_pitch_moving or own.pitch_ramp != null;
                // The pitch without an LFO at audio rate, for what cannot follow one.
                var slow_buf: [BLOCK_SIZE]f32 = undefined;
                const slow_pitch: ?[]const f32 = if (pb.has_pitch_slow) audio_rate_mod.slow_pitch(&pb.pitch_slow, part_pitch_ramp, if (own.pitch_ramp) |ramp| ramp else null, slow_buf[0..frames]) else if (pitch_moving) pitch_ramp[0..frames] else null;
                const slow_end: f32 = if (pb.has_pitch_slow) slow_pitch.?[frames - 1] else 1.0;
                const voice_level: *const [BLOCK_SIZE]f32 = own.level orelse level_ramp;

                const fading = hot.env_stage[si] == .choke or self.choke_pos[voice_idx] > 0.0;
                var fade_ramp: [BLOCK_SIZE]f32 = undefined;
                if (fading) {
                    @branchHint(.unlikely);
                    var pos = self.choke_pos[voice_idx];
                    for (fade_ramp[0..frames], voice_level[0..frames]) |*gain, level| {
                        pos += choke_step;
                        gain.* = level * envelope.choke_gain(pos);
                    }
                    self.choke_pos[voice_idx] = pos;
                }
                const voice_ramp: []const f32 = if (fading) fade_ramp[0..frames] else voice_level[0..frames];

                // Apply per-block warp params to this voice slot (WP-189)
                cold.warp_slots[si] = block_warp_slots;
                const drift_pitch_mult = std.math.exp2(
                    self.drift.pitch_offset(@intCast(voice_idx), drift_intensity) / 1200.0,
                );

                // OSC mix: per-sample path (sync/ring) or block path (fast default)
                const effective_phase_inc = hot.phase_inc[si] * osc1_pitch_mult * drift_pitch_mult;

                // The scopes of the UI show the oscillators of the note played
                // last, while a capture runs (#540).
                const scope_tap = voice_idx == self.scope_voice;

                // WP-186/368: Stereo noise, unison, or multi-OSC → use separate L/R filter + output.
                // On either path: the loop left the right side to whatever the
                // buffer held when a stereo noise was the only oscillator.
                const use_stereo_buf = use_per_osc_stereo or stereo_noise;

                // WP-176: Path selection — per-sample when warp/sync active
                // A warp just switched off: its path fades out in the loop. Asked only
                // while no warp keeps the voice there: the paths lie wide apart in memory.
                const path_fades = part.warp_ebb > 0 and !any_warp and !pb.warp_moving and self.warp_path_runs(voice_idx);
                // A unison with nothing done to it goes voice by voice
                // through the block.
                const run_unison = pb.plain_unison and !path_fades and !(builtin.is_test and self.test_unison_way != .as_it_is);
                if (builtin.is_test and run_unison) self.test_unison_runs += 1;
                const use_per_sample = osc2_sync or osc3_sync or osc2_ring or osc3_ring or
                    any_xmod or // WP-179: Cross-Mod needs per-sample path
                    (any_unison and !run_unison) or // WP-182: Unison needs per-sample for subvoice detuning
                    any_wt or // WP-183: Wavetable needs per-sample for frame morphing
                    any_granular or // WP-190: Granular is stateful and sample-driven
                    any_spectral or // WP-190: Spectral serves 128-sample slices from FFT frames
                    any_physical or // WP-191: Physical KS keeps per-voice delay-line state
                    osc1_is_sample or osc2_is_sample or osc3_is_sample or // #530: the sample engine reads its block per voice
                    any_formant_engine or // WP-191: Formant engine has oscillator/filter state
                    any_neural or // WP-191: Neural uses explicit silence/model policy, not VA fallback
                    any_genetic or // the genome's table, read the wavetable's way (also any_wt)
                    any_pd or // Phase Distortion is rendered from warped phase in the voice loop
                    any_fm or // WP-184: FM needs per-sample for operator feedback
                    any_warp or pb.warp_moving or // the amount may be 0 at the block's end and not at its start
                    path_fades;
                // The note has begun without a warp: one that comes now fades in.
                if (note_started and !use_per_sample) self.warp_paths_begun(voice_idx);

                // #545: while the note can take the oversampled path, oscillator 1
                // before its warp is kept for every block (os_raw_buf).
                const record_dry = self.os_latency[voice_idx] > 0;
                var os_run = false;
                var os_gain_l: f32 = 0.0;
                var os_gain_r: f32 = 0.0;
                var os_dc_guard = false;

                if (use_per_sample) {
                    // ── Per-Sample Loop (WP-176: sync/ring/warp) ──
                    const osc2_phase_inc = hot.phase_inc[si] * osc2_pitch_mult * drift_pitch_mult;
                    const osc3_phase_inc = hot.phase_inc[si] * osc3_pitch_mult * drift_pitch_mult;
                    const mip1 = oscillator.select_mip_level(effective_phase_inc);
                    const mip2 = oscillator.select_mip_level(osc2_phase_inc);
                    const mip3 = oscillator.select_mip_level(osc3_phase_inc);
                    // The oscillators for the scopes, into a buffer of this
                    // function's own: stored through the engine in the loop
                    // below, they cost 16 synced voices 5 % (every value read
                    // through the engine had to be read again after them).
                    var scope_buf: [osc_scope_mod.OSC_COUNT][BLOCK_SIZE]f32 = undefined;
                    if (scope_tap) {
                        self.osc_scope.set_pitch(0, if (wave == .noise and !osc1_is_dedicated_engine) 0.0 else effective_phase_inc * slow_end);
                        self.osc_scope.set_pitch(1, if (osc2_wave == .noise and !osc2_is_dedicated_engine) 0.0 else osc2_phase_inc * slow_end);
                        self.osc_scope.set_pitch(2, if (osc3_wave == .noise and !osc3_is_dedicated_engine) 0.0 else osc3_phase_inc * slow_end);
                    }
                    const read_source = block_engines.LiveSource{
                        .samples = if (self.note_on_material[voice_idx]) &self.granular_seed else &part.live_source,
                        .write_pos = if (self.note_on_material[voice_idx]) self.material_pos[voice_idx] else part.live_write_pos,
                    };
                    self.material_pos[voice_idx] = (self.material_pos[voice_idx] + @as(u32, @intCast(frames))) % granular_mod.SOURCE_SIZE;
                    if (any_granular) {
                        // The grains follow the key, the source sounding as it is
                        // at C4 (#530: every key played the same pitch).
                        const gran_incs = [voice.OSC_COUNT]f32{ effective_phase_inc * slow_end, osc2_phase_inc * slow_end, osc3_phase_inc * slow_end };
                        inline for (0..voice.OSC_COUNT) |osc_idx| {
                            self.gear(voice_idx, Gear.granular << osc_idx);
                            const gran = &self.granular_pool[voice_idx][osc_idx];
                            gran.source = read_source.samples;
                            gran.source_len = granular_mod.SOURCE_SIZE;
                            gran.grain_rate = gran_density;
                            gran.grain_duration = gran_size;
                            gran.scatter = gran_scatter_samples;
                            gran.grain_pitch = std.math.clamp(gran_incs[osc_idx] * self.sample_rate / block_engines.KEY_ROOT_HZ, 0.125, 4.0);
                            gran.pitch_random = gran_pitch_rand;
                            if (gran.active_grain_count() == 0 and gran.grain_rate > 0.0) {
                                gran.spawn_timer = gran.sample_rate / gran.grain_rate;
                            }
                        }
                    }
                    var osc1_warp_slots = cold.warp_slots[si][0];
                    var osc2_warp_slots = cold.warp_slots[si][1];
                    var osc3_warp_slots = cold.warp_slots[si][2];
                    const rm_dc_r = dc_block.keep_for(5.0, self.sample_rate);
                    const mix_dc_guard = any_wave_warp or any_pwm_warp or
                        osc2_ring or osc3_ring or
                        xmod2_mode == .rm or xmod2_mode == .am or
                        xmod3_mode == .rm or xmod3_mode == .am;
                    // VA noise keeps its PRNG state in the phase slot (as the block path
                    // does), so such a slot is neither read nor written as a phase here.
                    const osc1_is_noise = !osc1_is_dedicated_engine and wave == .noise;
                    // #545: the warps shape the analog, wavetable and phase
                    // distortion oscillators; the other engines and noise go
                    // without them at every quality (noise is the same warped
                    // at any rate), so they never take the oversampled path.
                    const osc1_takes_os = !(osc1_is_fm or osc1_is_granular or osc1_is_spectral or
                        osc1_is_physical or osc1_is_sample or osc1_is_formant_engine or osc1_is_neural or
                        osc1_is_noise);
                    // Ring and cross modulation hear oscillator 1 warped, as at Eco,
                    // also while the mix takes it unwarped for the oversampled pass.
                    const osc1_modulates = osc2_ring or osc3_ring or any_xmod;
                    const osc2_is_noise = !osc2_is_dedicated_engine and osc2_wave == .noise;
                    const osc3_is_noise = !osc3_is_dedicated_engine and osc3_wave == .noise;
                    var p1: f32 = if (osc1_is_noise) 0.0 else oscillator.sanitize_phase(hot.phase[si]);
                    var p2: f32 = if (osc2_is_noise) 0.0 else oscillator.sanitize_phase(hot.osc2_phase[si]);
                    var p3: f32 = if (osc3_is_noise) 0.0 else oscillator.sanitize_phase(hot.osc3_phase[si]);

                    // WP-184: Configure per-voice FM engine (once per block);
                    // its pitch follows the part's sample by sample (#530).
                    var fm_hz: [3]f32 = .{ 0.0, 0.0, 0.0 };
                    if (any_fm) {
                        self.gear(voice_idx, Gear.fm);
                        fm_hz = block_engines.configure_fm(&self.fm_pool[voice_idx], .{ osc1_is_fm, osc2_is_fm, osc3_is_fm }, hot.phase_inc[si] * self.sample_rate, .{ osc1_pitch_mult, osc2_pitch_mult, osc3_pitch_mult }, drift_pitch_mult, fm_ratio, fm_level, fm_matrix_vals);
                    }

                    // WP-184: No unison for FM (3 ops × 16 subvoices too expensive)
                    const uni1_n = if (osc1_is_fm or osc1_is_granular or osc1_is_spectral or osc1_is_physical or osc1_is_sample or osc1_is_formant_engine or osc1_is_neural) @as(usize, 1) else uni1.voice_count();
                    const uni2_n = if (osc2_is_fm or osc2_is_granular or osc2_is_spectral or osc2_is_physical or osc2_is_sample or osc2_is_formant_engine or osc2_is_neural or osc2_is_noise) @as(usize, 1) else uni2.voice_count();
                    const uni3_n = if (osc3_is_fm or osc3_is_granular or osc3_is_spectral or osc3_is_physical or osc3_is_sample or osc3_is_formant_engine or osc3_is_neural or osc3_is_noise) @as(usize, 1) else uni3.voice_count();

                    // #530: a warped saw, square, triangle or sine of the basic
                    // oscillator (fold, clip, bend, PWM, mirror, phase
                    // distortion) runs on the naive wave, its edges
                    // band-limited (warp_edges.zig): at every quality, on
                    // each of the three oscillators, and without latency.
                    // The center voice of a unison takes this path, its side
                    // voices theirs (unison_edges.zig). A synced or a
                    // phase-modulated oscillator keeps its table.
                    const edges = &self.edge_pool[voice_idx];
                    const edge_factor = warp_edges.factor_of(self.os_latency[voice_idx]);
                    const edges1_may = osc1_takes_os and !osc1_is_wt and !osc1_is_pd;
                    const edges2_may = !osc2_is_wt and !osc2_is_pd and !osc2_sync and xmod2_mode != .pm;
                    const edges3_may = !osc3_is_wt and !osc3_is_pd and !osc3_sync and xmod3_mode != .pm;
                    if (!edges1_may) edges[0].running = false;
                    if (!edges2_may) edges[1].running = false;
                    if (!edges3_may) edges[2].running = false;
                    // Such an oscillator 1 stays off the oversampled pass, also
                    // while its path goes out.
                    const edges1_busy = edges1_may and (edges[0].running or warp_edges.wave_of(wave, osc1_warp_slots) != null);
                    const needs_os = record_dry and osc1_takes_os and any_wave_warp_slots(osc1_warp_slots) and !edges1_busy;
                    // Whether the path of an oscillator has anything to do in this block.
                    const edges1_live = edges1_may and !needs_os and (edges[0].running or pb.warp_moving or any_warp_slots(osc1_warp_slots));
                    const edges2_live = edges2_may and (edges[1].running or pb.warp_moving or any_warp_slots(osc2_warp_slots));
                    const edges3_live = edges3_may and (edges[2].running or pb.warp_moving or any_warp_slots(osc3_warp_slots));
                    // The path renders the block of each such oscillator here,
                    // before the loop over the samples, which takes its wave
                    // and how much of it (warp_edges.WarpEdges.render). It ran
                    // a sample at a time inside the loop, and its state went
                    // through memory at every call (#530, 2026-11-26).
                    var edge_out: [voice.OSC_COUNT][BLOCK_SIZE]f32 = undefined;
                    var edge_weight: [voice.OSC_COUNT][BLOCK_SIZE]f32 = undefined;
                    const edge_ramp = if (pb.warp_moving) &pb.warp_ramp else null;
                    const edge_ahead = if (pb.warp_moving) &pb.warp_ahead else null;
                    const osc2_basic = !(osc2_is_fm or osc2_is_granular or osc2_is_spectral or osc2_is_physical or osc2_is_sample or
                        osc2_is_formant_engine or osc2_is_neural or osc2_is_noise) and osc2_level > 0.001;
                    const osc3_basic = !(osc3_is_fm or osc3_is_granular or osc3_is_spectral or osc3_is_physical or osc3_is_sample or
                        osc3_is_formant_engine or osc3_is_neural or osc3_is_noise) and osc3_level > 0.001;
                    const edge_block1 = warp_edges.WarpEdges.Block{
                        .wave = wave,
                        .slots = osc1_warp_slots,
                        .ramp = edge_ramp,
                        .ahead = edge_ahead,
                        .osc = 0,
                        .factor = edge_factor,
                        .phase = p1,
                        .inc = effective_phase_inc,
                        .pitch = if (pitch_moving) pitch_ramp[0..frames] else null,
                        .dc = pb.warp_dc[0],
                    };
                    const edges1_on = edges1_live and edges[0].render(edge_block1, edge_out[0][0..frames], edge_weight[0][0..frames]);
                    const edge_block2 = warp_edges.WarpEdges.Block{
                        .wave = osc2_wave,
                        .slots = osc2_warp_slots,
                        .ramp = edge_ramp,
                        .ahead = edge_ahead,
                        .osc = 1,
                        .factor = edge_factor,
                        .phase = p2,
                        .inc = osc2_phase_inc,
                        .pitch = if (pitch_moving) pitch_ramp[0..frames] else null,
                        .dc = pb.warp_dc[1],
                    };
                    const edges2_on = edges2_live and osc2_basic and edges[1].render(edge_block2, edge_out[1][0..frames], edge_weight[1][0..frames]);
                    const edge_block3 = warp_edges.WarpEdges.Block{
                        .wave = osc3_wave,
                        .slots = osc3_warp_slots,
                        .ramp = edge_ramp,
                        .ahead = edge_ahead,
                        .osc = 2,
                        .factor = edge_factor,
                        .phase = p3,
                        .inc = osc3_phase_inc,
                        .pitch = if (pitch_moving) pitch_ramp[0..frames] else null,
                        .dc = pb.warp_dc[2],
                    };
                    const edges3_on = edges3_live and osc3_basic and edges[2].render(edge_block3, edge_out[2][0..frames], edge_weight[2][0..frames]);
                    // A path that did not render this block has missed the
                    // note's first samples: one that starts later comes in
                    // over its table, it does not start whole (a fold
                    // switched on under a held note jumped onto the path).
                    if (!edges1_live) edges[0].fresh = false;
                    if (!(edges2_live and osc2_basic)) edges[1].fresh = false;
                    if (!(edges3_live and osc3_basic)) edges[2].fresh = false;

                    // #544: what each unison voice takes from its block, worked
                    // out once: the detune as a ratio, the mip level of its
                    // table, how loud it goes left and right. They were exp2,
                    // log2, cos and sin per sample and voice: with three
                    // oscillators of 16 voices most of the time of a block.
                    const ub1 = UnisonBlock.of(&uni1, uni1_n, effective_phase_inc, osc1_level, osc1_pan_val);
                    const ub2 = UnisonBlock.of(&uni2, uni2_n, osc2_phase_inc, osc2_level, osc2_pan_eff);
                    const ub3 = UnisonBlock.of(&uni3, uni3_n, osc3_phase_inc, osc3_level, osc3_pan_eff);
                    // #530: the side voices of a unison on the warp path (unison_edges.zig).
                    const uni_paths: ?*[voice.OSC_COUNT]unison_edges.UnisonEdges = if (voice_idx < unison_edges.POOL_VOICES) &self.unison_edge_pool[voice_idx] else null;
                    const sides1_edged = unison_edges.side_voices(if (uni_paths) |p| &p[0] else null, edges1_live, edge_block1, &uni1, uni1_n, &ub1.ratio, &cold.uni_phases1[si], &self.unison_edge_out[0], self.unison_edge_weight[0][0..frames], self.unison_scratch);
                    const sides2_edged = unison_edges.side_voices(if (uni_paths) |p| &p[1] else null, edges2_live and osc2_basic, edge_block2, &uni2, uni2_n, &ub2.ratio, &cold.uni_phases2[si], &self.unison_edge_out[1], self.unison_edge_weight[1][0..frames], self.unison_scratch);
                    const sides3_edged = unison_edges.side_voices(if (uni_paths) |p| &p[2] else null, edges3_live and osc3_basic, edge_block3, &uni3, uni3_n, &ub3.ratio, &cold.uni_phases3[si], &self.unison_edge_out[2], self.unison_edge_weight[2][0..frames], self.unison_scratch);
                    const scalar_unison = if (builtin.is_test) self.test_unison_way == .one_by_one else false;
                    const fast1 = !scalar_unison and uni1_n > 1 and !osc1_is_wt and !osc1_is_pd and oscillator.reads_tables(wave);
                    // Under hard sync the side voices are reset one by one (#530).
                    const fast2 = !scalar_unison and uni2_n > 1 and !osc2_is_wt and !osc2_is_pd and !osc2_sync and oscillator.reads_tables(osc2_wave);
                    const fast3 = !scalar_unison and uni3_n > 1 and !osc3_is_wt and !osc3_is_pd and !osc3_sync and oscillator.reads_tables(osc3_wave);
                    var sides1 = if (fast1) UnisonSides.of(&ub1, &uni1, uni1_n, effective_phase_inc, &cold.uni_phases1[si]) else UnisonSides{};
                    var sides2 = if (fast2) UnisonSides.of(&ub2, &uni2, uni2_n, osc2_phase_inc, &cold.uni_phases2[si]) else UnisonSides{};
                    var sides3 = if (fast3) UnisonSides.of(&ub3, &uni3, uni3_n, osc3_phase_inc, &cold.uni_phases3[si]) else UnisonSides{};
                    // Written where their engine plays, and read only there: cleared for
                    // every voice they were 4.6 KB of stores a block for nothing.
                    var spectral_buf1: [BLOCK_SIZE]f32 = undefined;
                    var spectral_buf2: [BLOCK_SIZE]f32 = undefined;
                    var spectral_buf3: [BLOCK_SIZE]f32 = undefined;
                    var physical_buf1: [BLOCK_SIZE]f32 = undefined;
                    var physical_buf2: [BLOCK_SIZE]f32 = undefined;
                    var physical_buf3: [BLOCK_SIZE]f32 = undefined;
                    var formant_engine_buf1: [BLOCK_SIZE]f32 = undefined;
                    var formant_engine_buf2: [BLOCK_SIZE]f32 = undefined;
                    var formant_engine_buf3: [BLOCK_SIZE]f32 = undefined;
                    // Noise is aperiodic: phase warps, sync and unison detune do not apply.
                    // It is rendered per block from its PRNG and read back per sample.
                    // read_sample() returns 0 for .noise, so without this the noise
                    // waveform was silent whenever any feature selected this path.
                    var noise_buf1: [BLOCK_SIZE]f32 = undefined;
                    var noise_buf1_r: [BLOCK_SIZE]f32 = undefined;
                    var noise_buf2: [BLOCK_SIZE]f32 = undefined;
                    var noise_buf3: [BLOCK_SIZE]f32 = undefined;
                    const osc1_noise_is_stereo = osc1_is_noise and noise_stereo;
                    // #540: the noise's low-pass follows the key.
                    const noise_lp = if (osc1_is_noise or osc2_is_noise or osc3_is_noise) cold.noise_track[si].block(note_hz_of(&self.tuning.keys, cold.note[si]), pb.noise_keytrack, @enumFromInt(noise_color), self.sample_rate, frames) else null;
                    if (osc1_is_noise) {
                        render_noise_block(&hot.phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC1_L], &cold.brown_state[si][voice.NOISE_STREAM_OSC1_L], noise_color, self.sample_rate, noise_buf1[0..frames]);
                        if (osc1_noise_is_stereo) {
                            // Decorrelated right channel with its own PRNG state.
                            if (@as(u32, @bitCast(cold.noise_phase_r[si])) == 0) {
                                cold.noise_phase_r[si] = @bitCast(@as(u32, @bitCast(hot.phase[si])) ^ 0xDEADBEEF);
                            }
                            render_noise_block(&cold.noise_phase_r[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC1_R], &cold.brown_state[si][voice.NOISE_STREAM_OSC1_R], noise_color, self.sample_rate, noise_buf1_r[0..frames]);
                            if (noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC1_R].process(b, noise_buf1_r[0..frames]);
                        }
                        if (noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC1_L].process(b, noise_buf1[0..frames]);
                    }
                    if (osc2_is_noise) {
                        render_noise_block(&hot.osc2_phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC2], &cold.brown_state[si][voice.NOISE_STREAM_OSC2], noise_color, self.sample_rate, noise_buf2[0..frames]);
                        if (noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC2].process(b, noise_buf2[0..frames]);
                    }
                    if (osc3_is_noise) {
                        render_noise_block(&hot.osc3_phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC3], &cold.brown_state[si][voice.NOISE_STREAM_OSC3], noise_color, self.sample_rate, noise_buf3[0..frames]);
                        if (noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC3].process(b, noise_buf3[0..frames]);
                    }
                    if (osc1_is_spectral) {
                        self.gear(voice_idx, Gear.spectral << 0);
                        block_engines.render_spectral_block(read_source, &self.spectral_pool[voice_idx][0], spec_freeze, spec_blur, spec_shift + block_engines.key_semitones(effective_phase_inc * slow_end, self.sample_rate), spectral_buf1[0..frames]);
                    }
                    if (osc2_is_spectral) {
                        self.gear(voice_idx, Gear.spectral << 1);
                        block_engines.render_spectral_block(read_source, &self.spectral_pool[voice_idx][1], spec_freeze, spec_blur, spec_shift + block_engines.key_semitones(osc2_phase_inc * slow_end, self.sample_rate), spectral_buf2[0..frames]);
                    }
                    if (osc3_is_spectral) {
                        self.gear(voice_idx, Gear.spectral << 2);
                        block_engines.render_spectral_block(read_source, &self.spectral_pool[voice_idx][2], spec_freeze, spec_blur, spec_shift + block_engines.key_semitones(osc3_phase_inc * slow_end, self.sample_rate), spectral_buf3[0..frames]);
                    }
                    if (osc1_is_physical) {
                        self.gear(voice_idx, Gear.physical << 0);
                        block_engines.render_physical_block(&self.physical_pool[voice_idx][0], effective_phase_inc * self.sample_rate, slow_pitch, note_started, phys_color, physical_buf1[0..frames]);
                    }
                    if (osc2_is_physical) {
                        self.gear(voice_idx, Gear.physical << 1);
                        block_engines.render_physical_block(&self.physical_pool[voice_idx][1], osc2_phase_inc * self.sample_rate, slow_pitch, note_started, phys_color, physical_buf2[0..frames]);
                    }
                    if (osc3_is_physical) {
                        self.gear(voice_idx, Gear.physical << 2);
                        block_engines.render_physical_block(&self.physical_pool[voice_idx][2], osc3_phase_inc * self.sample_rate, slow_pitch, note_started, phys_color, physical_buf3[0..frames]);
                    }
                    // The sample engine (#530): the file at the oscillator's
                    // pitch, sample by sample where the pitch moves.
                    var sample_buf: [3][BLOCK_SIZE]f32 = undefined;
                    sample_slots.render(&self.sample_voices[voice_idx], &pb.samples, .{ osc1_is_sample, osc2_is_sample, osc3_is_sample }, .{ effective_phase_inc, osc2_phase_inc, osc3_phase_inc }, self.sample_rate, note_started, if (pitch_moving) pitch_ramp[0..frames] else null, &sample_buf, frames);
                    if (osc1_is_formant_engine) {
                        self.gear(voice_idx, Gear.formant_engine << 0);
                        block_engines.render_formant_engine_block(&self.formant_engine_pool[voice_idx][0], effective_phase_inc * self.sample_rate, if (pitch_moving) pitch_ramp[0..frames] else null, slow_pitch, note_started, formant_engine_buf1[0..frames]);
                    }
                    if (osc2_is_formant_engine) {
                        self.gear(voice_idx, Gear.formant_engine << 1);
                        block_engines.render_formant_engine_block(&self.formant_engine_pool[voice_idx][1], osc2_phase_inc * self.sample_rate, if (pitch_moving) pitch_ramp[0..frames] else null, slow_pitch, note_started, formant_engine_buf2[0..frames]);
                    }
                    if (osc3_is_formant_engine) {
                        self.gear(voice_idx, Gear.formant_engine << 2);
                        block_engines.render_formant_engine_block(&self.formant_engine_pool[voice_idx][2], osc3_phase_inc * self.sample_rate, if (pitch_moving) pitch_ramp[0..frames] else null, slow_pitch, note_started, formant_engine_buf3[0..frames]);
                    }

                    // The DC blockers' state lives in registers for the block, written
                    // back after it: read through cold.*[si], every sample has to load
                    // and store it, as the loop's other stores could alias it.
                    var xmod_dc_x2 = cold.xmod_dc_x2[si];
                    var xmod_dc_y2 = cold.xmod_dc_y2[si];
                    var xmod_dc_x3 = cold.xmod_dc_x3[si];
                    var xmod_dc_y3 = cold.xmod_dc_y3[si];
                    // The right side of a unison on oscillator 2 or 3; the left one is in those above.
                    var xmod_dc_x2_r = cold.xmod_dc_x2_r[si];
                    var xmod_dc_y2_r = cold.xmod_dc_y2_r[si];
                    var xmod_dc_x3_r = cold.xmod_dc_x3_r[si];
                    var xmod_dc_y3_r = cold.xmod_dc_y3_r[si];
                    // The count of the voices turned under the note.
                    change_sides(uni2_n > 1, &cold.xmod_dc_sides[si][0], .{ osc2_level * osc2_pan_l, osc2_level * osc2_pan_r }, .{ &xmod_dc_x2, &xmod_dc_y2 }, .{ &xmod_dc_x2_r, &xmod_dc_y2_r });
                    change_sides(uni3_n > 1, &cold.xmod_dc_sides[si][1], .{ osc3_level * osc3_pan_l, osc3_level * osc3_pan_r }, .{ &xmod_dc_x3, &xmod_dc_y3 }, .{ &xmod_dc_x3_r, &xmod_dc_y3_r });
                    var mix_dc_x_l = cold.mix_dc_x_l[si];
                    var mix_dc_y_l = cold.mix_dc_y_l[si];
                    var mix_dc_x_r = cold.mix_dc_x_r[si];
                    var mix_dc_y_r = cold.mix_dc_y_r[si];
                    // The loop twice: with the scopes' stores for the voice
                    // they take, and without for all others. Present but never
                    // run, the stores still cost the loop 2 % (#540).
                    inline for (.{ false, true }) |tap_loop| if (scope_tap == tap_loop) {
                        for (0..frames) |i| {
                            // A gliding warp amount: the slots of this sample.
                            if (pb.warp_moving) {
                                osc1_warp_slots = pb.warp_ramp[i][0];
                                osc2_warp_slots = pb.warp_ramp[i][1];
                                osc3_warp_slots = pb.warp_ramp[i][2];
                            }
                            // WP-183: frame position smoothed per sample for click-free morphing
                            const wt_frame_pos = wt_frame_buf[i];
                            const wt_along = wt_along_buf[i];
                            const wt_swap = wt_swap_buf[i];

                            // WP-182: Per-subvoice stereo accumulators
                            var osc1_l: f32 = 0.0;
                            var osc1_r: f32 = 0.0;

                            // Step 1-3: OSC1 with Unison — per-subvoice L/R panning
                            var s1: f32 = 0.0; // mono sum for cross-mod/ring
                            var m1: f32 = 0.0; // oscillator 1 as ring and cross modulation hear it (#545)
                            var dry1: f32 = 0.0; // oscillator 1 before its warp (#545)
                            // WP-183/184: OSC1 phase for WT or VA (FM manages phases internally)
                            if (osc1_is_fm) {
                                // WP-184: FM Engine — no warps, no unison
                                self.fm_pool[voice_idx][0].set_note(fm_hz[0] * pitch_ramp[i]);
                                s1 = self.fm_pool[voice_idx][0].process_sample() * fm_mod.OUTPUT_LEVEL;
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else if (osc1_is_granular) {
                                const gran_s = self.granular_pool[voice_idx][0].process_sample();
                                s1 = 0.5 * (gran_s[0] + gran_s[1]);
                                // Keep the image of the panned grains; the mono
                                // sum above only feeds ring and cross modulation.
                                osc1_l = gran_s[0] * osc1_level * osc1_pan_l;
                                osc1_r = gran_s[1] * osc1_level * osc1_pan_r;
                            } else if (osc1_is_spectral) {
                                s1 = spectral_buf1[i];
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else if (osc1_is_physical) {
                                s1 = physical_buf1[i];
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else if (osc1_is_sample) {
                                s1 = sample_buf[0][i];
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else if (osc1_is_formant_engine) {
                                s1 = formant_engine_buf1[i];
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else if (osc1_is_neural) {
                                // Neural without a real model must not fall through to VA and
                                // create fake Audio-Ears signal evidence. Genetic reads
                                // its genome's table the wavetable's way.
                                s1 = 0.0;
                                osc1_l = 0.0;
                                osc1_r = 0.0;
                            } else if (osc1_is_noise) {
                                const raw1 = noise_buf1[i];
                                s1 = apply_wave_warp_slots(osc1_warp_slots, raw1);
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = if (osc1_noise_is_stereo)
                                    apply_wave_warp_slots(osc1_warp_slots, noise_buf1_r[i]) * osc1_level * osc1_pan_r
                                else
                                    s1 * osc1_level * osc1_pan_r;
                            } else if (uni1_n <= 1) {
                                // #530: the warp on the naive wave, where it takes it.
                                const w1: f32 = if (edges1_on) edge_weight[0][i] else 0.0;
                                if (w1 < 1.0) {
                                    const wp1 = apply_phase_warp_slots(osc1_warp_slots, p1);
                                    const raw1 = read_voice_sample(
                                        osc1_is_wt,
                                        osc1_is_pd,
                                        wave,
                                        mip1,
                                        wp1,
                                        effective_phase_inc,
                                        wt_now[0],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[0],
                                        wt_swap,
                                    );
                                    // #545: on the oversampled path the mix takes oscillator 1
                                    // unwarped, and the block pass adds what the warp makes of it.
                                    dry1 = raw1;
                                    if (needs_os) {
                                        s1 = raw1;
                                        m1 = if (osc1_modulates) apply_wave_warp_slots(osc1_warp_slots, raw1) else raw1;
                                    } else {
                                        s1 = apply_wave_warp_slots(osc1_warp_slots, raw1);
                                        m1 = s1;
                                    }
                                }
                                if (w1 > 0.0) {
                                    const edged1 = edge_out[0][i];
                                    s1 = if (w1 >= 1.0) edged1 else s1 + w1 * (edged1 - s1);
                                    m1 = s1;
                                    // The oversampled pass is off; its record takes the oscillator as it sounds.
                                    if (w1 >= 1.0) dry1 = s1;
                                }
                                osc1_l = s1 * osc1_level * osc1_pan_l;
                                osc1_r = s1 * osc1_level * osc1_pan_r;
                            } else {
                                // Center voice (u=0) uses main phase
                                const uv0 = uni1.get_voice(0);
                                // #530: the center voice on the oscillator's warp path;
                                // wholly on it, it reads no table.
                                const wc: f32 = if (edges1_on) edge_weight[0][i] else 0.0;
                                var s1_center: f32 = edge_out[0][i];
                                var center_dry: f32 = s1_center;
                                var center_mod: f32 = s1_center;
                                if (wc < 1.0) {
                                    const wp0 = apply_phase_warp_slots(osc1_warp_slots, p1);
                                    const center_raw = read_voice_sample(
                                        osc1_is_wt,
                                        osc1_is_pd,
                                        wave,
                                        mip1,
                                        wp0,
                                        effective_phase_inc,
                                        wt_now[0],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[0],
                                        wt_swap,
                                    );
                                    s1_center = if (needs_os) center_raw else apply_wave_warp_slots(osc1_warp_slots, center_raw);
                                    center_dry = center_raw;
                                    if (wc > 0.0) {
                                        s1_center += wc * (edge_out[0][i] - s1_center);
                                        center_dry += wc * (edge_out[0][i] - center_dry);
                                    }
                                    center_mod = if (needs_os) apply_wave_warp_slots(osc1_warp_slots, center_raw) else s1_center;
                                }
                                s1 += s1_center * uv0.gain;
                                dry1 += center_dry * uv0.gain;
                                if (osc1_modulates) m1 += center_mod * uv0.gain;
                                osc1_l += s1_center * ub1.left[0];
                                osc1_r += s1_center * ub1.right[0];
                                if (fast1) {
                                    // #544: the side voices eight at a time.
                                    const sums = sides1.step(wave, osc1_warp_slots, pitch_ramp[i], false, 0.0, 1.0, needs_os, if (sides1_edged) &self.unison_edge_out[0][i] else null, self.unison_edge_weight[0][i]);
                                    s1 += sums.gain;
                                    dry1 += sums.raw;
                                    if (osc1_modulates) m1 += sums.warped;
                                    osc1_l += sums.left;
                                    osc1_r += sums.right;
                                } else {
                                    // Side voices read cold.uni_phases1; where they stand
                                    // relative to each other the note start set (#470).
                                    for (1..uni1_n) |u| {
                                        const uv = uni1.get_voice(u);
                                        const sub_inc = effective_phase_inc * ub1.ratio[u];
                                        var sub_p = cold.uni_phases1[si][u];
                                        const wp = apply_phase_warp_slots(osc1_warp_slots, sub_p);
                                        const subvoice_frame = std.math.clamp(wt_frame_pos + uv.table_offset, 0.0, 1.0);
                                        const sub_raw = read_voice_sample(
                                            osc1_is_wt,
                                            osc1_is_pd,
                                            wave,
                                            ub1.mip[u],
                                            wp,
                                            sub_inc,
                                            wt_now[0],
                                            subvoice_frame,
                                            wt_along,
                                            wt_was[0],
                                            wt_swap,
                                        );
                                        var sub_s = if (needs_os) sub_raw else apply_wave_warp_slots(osc1_warp_slots, sub_raw);
                                        var sub_dry = sub_raw;
                                        if (sides1_edged) {
                                            // #530: the side voice's warp path, as far as it takes it.
                                            const w = self.unison_edge_weight[0][i];
                                            sub_s += w * (self.unison_edge_out[0][i][u - 1] - sub_s);
                                            sub_dry += w * (self.unison_edge_out[0][i][u - 1] - sub_dry);
                                        }
                                        s1 += sub_s * uv.gain;
                                        dry1 += sub_dry * uv.gain;
                                        if (osc1_modulates) m1 += (if (needs_os) apply_wave_warp_slots(osc1_warp_slots, sub_raw) else sub_s) * uv.gain;
                                        osc1_l += sub_s * ub1.left[u];
                                        osc1_r += sub_s * ub1.right[u];
                                        sub_p += sub_inc * pitch_ramp[i];
                                        sub_p = oscillator.in_cycle(sub_p);
                                        cold.uni_phases1[si][u] = sub_p;
                                    }
                                }
                            }
                            // What ring and cross modulation hear of oscillator 1, and
                            // oscillator 1 before its warp for the oversampled pass (#545).
                            const mod1 = if (osc1_takes_os) m1 else s1;
                            if (record_dry) self.os_raw_buf[i] = if (osc1_takes_os) dry1 else s1;

                            // Advance master phase + detect wrap (for sync)
                            var wrapped: bool = false;
                            // The samples from the master's wrap to the next sample,
                            // by the increment it moved with (#530).
                            var master_since: f32 = 0.0;
                            // The pitch of the part (bend, glide, the matrix) sample
                            // by sample, for the wavetable as for the waves (#530:
                            // the wavetable took it once a block and stepped).
                            const master_inc = effective_phase_inc * pitch_ramp[i];
                            p1 += master_inc;
                            wrapped = p1 >= 1.0;
                            if (wrapped) {
                                p1 = oscillator.in_cycle(p1);
                                master_since = p1 / @max(master_inc, 1e-10);
                            }

                            // Step 4: OSC2 (with MinBLEP sync, cross-mod, unison)
                            var s2: f32 = 0.0;
                            // Its unison left and right: every voice at its own place and level.
                            var s2_l: f32 = 0.0;
                            var s2_r: f32 = 0.0;
                            // Half the difference of the granular channels (see OSC1).
                            var gran2_side: f32 = 0.0;
                            if (osc2_is_fm and osc2_level > 0.001) {
                                // WP-184: FM Engine for OSC2 — no warps, no unison, no sync
                                self.fm_pool[voice_idx][1].set_note(fm_hz[1] * pitch_ramp[i]);
                                s2 = self.fm_pool[voice_idx][1].process_sample() * fm_mod.OUTPUT_LEVEL;
                            } else if (osc2_is_granular and osc2_level > 0.001) {
                                const gran_s = self.granular_pool[voice_idx][1].process_sample();
                                s2 = 0.5 * (gran_s[0] + gran_s[1]);
                                gran2_side = 0.5 * (gran_s[1] - gran_s[0]);
                            } else if (osc2_is_spectral and osc2_level > 0.001) {
                                s2 = spectral_buf2[i];
                            } else if (osc2_is_physical and osc2_level > 0.001) {
                                s2 = physical_buf2[i];
                            } else if (osc2_is_sample and osc2_level > 0.001) {
                                s2 = sample_buf[1][i];
                            } else if (osc2_is_formant_engine and osc2_level > 0.001) {
                                s2 = formant_engine_buf2[i];
                            } else if (osc2_is_neural and osc2_level > 0.001) {
                                s2 = 0.0;
                            } else if (osc2_is_noise and osc2_level > 0.001) {
                                s2 = apply_wave_warp_slots(osc2_warp_slots, noise_buf2[i]);
                                if (xmod2_mode == .rm or xmod2_mode == .am) {
                                    const cm2 = cross_mod.compute(xmod2_mode, cold.prev_osc1_out[si], xmod2_amount);
                                    s2 *= cm2.sample_mod;
                                }
                            } else if (osc2_level > 0.001) {
                                // Center voice (u=0) handles sync + cross-mod
                                const naive2 = naive_sync(osc2_sync, osc2_is_wt, osc2_is_pd, osc2_wave, osc2_warp_slots, xmod2_mode);
                                if (osc2_sync and wrapped and !naive2) {
                                    const overshoot = p1;
                                    const frac = 1.0 - master_since;
                                    const pre_val = read_voice_sample(
                                        osc2_is_wt,
                                        osc2_is_pd,
                                        osc2_wave,
                                        mip2,
                                        apply_phase_warp_slots(osc2_warp_slots, p2),
                                        osc2_phase_inc,
                                        wt_now[1],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[1],
                                        wt_swap,
                                    );
                                    const pre_warped = apply_wave_warp_slots(osc2_warp_slots, pre_val);
                                    p2 = overshoot * (osc2_phase_inc / @max(effective_phase_inc, 1e-10));
                                    p2 = oscillator.in_cycle(p2);
                                    const post_val = read_voice_sample(
                                        osc2_is_wt,
                                        osc2_is_pd,
                                        osc2_wave,
                                        mip2,
                                        apply_phase_warp_slots(osc2_warp_slots, p2),
                                        osc2_phase_inc,
                                        wt_now[1],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[1],
                                        wt_swap,
                                    );
                                    const post_warped = apply_wave_warp_slots(osc2_warp_slots, post_val);
                                    const step = post_warped - pre_warped;
                                    if (@abs(step) > 1e-6) {
                                        cold.blep_state2[si].insert(@max(0.0, @min(1.0 - 1e-6, frac)), step);
                                    }
                                }
                                var s2_center: f32 = undefined;
                                // #530: the warp on the naive wave, where it takes it.
                                const w2: f32 = if (edges2_on) edge_weight[1][i] else 0.0;
                                if (w2 >= 1.0) {
                                    s2_center = 0.0;
                                } else if (naive2) {
                                    s2_center = oscillator.naive_sync_sample(oscillator.sync_wave_of(osc2_wave) orelse .saw, p2, osc2_phase_inc * pitch_ramp[i], &cold.sync_blep2[si]);
                                } else {
                                    const osc2_lookup = if (xmod2_mode == .pm) blk: {
                                        const cm2 = cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod2_amount);
                                        break :blk cross_mod.wrap_phase(p2 + cm2.phase_mod);
                                    } else p2;
                                    s2_center = read_voice_sample(
                                        osc2_is_wt,
                                        osc2_is_pd,
                                        osc2_wave,
                                        mip2,
                                        apply_phase_warp_slots(osc2_warp_slots, osc2_lookup),
                                        osc2_phase_inc,
                                        wt_now[1],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[1],
                                        wt_swap,
                                    );
                                    s2_center += cold.blep_state2[si].read();
                                }
                                if (w2 < 1.0) s2_center = apply_wave_warp_slots(osc2_warp_slots, s2_center);
                                if (w2 > 0.0) {
                                    const edged2 = edge_out[1][i];
                                    s2_center = if (w2 >= 1.0) edged2 else s2_center + w2 * (edged2 - s2_center);
                                }
                                if (xmod2_mode == .rm or xmod2_mode == .am) {
                                    const cm2 = cross_mod.compute(xmod2_mode, cold.prev_osc1_out[si], xmod2_amount);
                                    s2_center *= cm2.sample_mod;
                                }
                                if (naive2) {
                                    // The reset belongs to the next sample: this one
                                    // still shows the slave before it (#530).
                                    p2 = oscillator.naive_sync_advance(oscillator.sync_wave_of(osc2_wave) orelse .saw, p2, osc2_phase_inc * pitch_ramp[i], if (wrapped) master_since else null, &cold.sync_blep2[si]);
                                } else {
                                    p2 += osc2_phase_inc * pitch_ramp[i];
                                    p2 = oscillator.in_cycle(p2);
                                }

                                if (uni2_n <= 1) {
                                    s2 = s2_center;
                                } else {
                                    // Unison: center voice with gain, plus side voices
                                    const uv0_2 = uni2.get_voice(0);
                                    s2 = s2_center * uv0_2.gain;
                                    s2_l = s2_center * ub2.left[0];
                                    s2_r = s2_center * ub2.right[0];
                                    if (fast2) {
                                        // #544: the side voices eight at a time.
                                        const cm2 = cross_mod.compute(xmod2_mode, cold.prev_osc1_out[si], xmod2_amount);
                                        const ring2: f32 = if (xmod2_mode == .rm or xmod2_mode == .am) cm2.sample_mod else 1.0;
                                        const sums = if (xmod2_mode == .pm)
                                            sides2.step(osc2_wave, osc2_warp_slots, pitch_ramp[i], true, cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod2_amount).phase_mod, ring2, false, null, 0.0)
                                        else
                                            sides2.step(osc2_wave, osc2_warp_slots, pitch_ramp[i], false, 0.0, ring2, false, if (sides2_edged) &self.unison_edge_out[1][i] else null, self.unison_edge_weight[1][i]);
                                        s2 += sums.gain;
                                        s2_l += sums.left;
                                        s2_r += sums.right;
                                    } else {
                                        for (1..uni2_n) |u| {
                                            const uv = uni2.get_voice(u);
                                            const sub_inc = osc2_phase_inc * ub2.ratio[u];
                                            var sub_p = cold.uni_phases2[si][u];
                                            // Hard sync resets every voice of the unison, not
                                            // only the centre (#530): each slave from where the
                                            // master's wrap puts it at its own pitch.
                                            if (naive2) {
                                                const side_sync = &self.uni_sync[voice_idx][0][u - 1];
                                                const step_inc = sub_inc * pitch_ramp[i];
                                                var synced = unison_sync.naive_side(osc2_wave, sub_p, step_inc, side_sync);
                                                synced = apply_wave_warp_slots(osc2_warp_slots, synced);
                                                if (xmod2_mode == .rm or xmod2_mode == .am) {
                                                    synced *= cross_mod.compute(xmod2_mode, cold.prev_osc1_out[si], xmod2_amount).sample_mod;
                                                }
                                                s2 += synced * uv.gain;
                                                s2_l += synced * ub2.left[u];
                                                s2_r += synced * ub2.right[u];
                                                cold.uni_phases2[si][u] = unison_sync.naive_advance(osc2_wave, sub_p, step_inc, if (wrapped) master_since else null, side_sync);
                                                continue;
                                            }
                                            if (osc2_sync and wrapped) {
                                                const frame_u = std.math.clamp(wt_frame_pos + uv.table_offset, 0.0, 1.0);
                                                const pre = apply_wave_warp_slots(osc2_warp_slots, read_voice_sample(osc2_is_wt, osc2_is_pd, osc2_wave, ub2.mip[u], apply_phase_warp_slots(osc2_warp_slots, sub_p), sub_inc, wt_now[1], frame_u, wt_along, wt_was[1], wt_swap));
                                                const reset = unison_sync.table_reset(p1, master_since, effective_phase_inc, sub_inc);
                                                sub_p = reset.phase;
                                                const post = apply_wave_warp_slots(osc2_warp_slots, read_voice_sample(osc2_is_wt, osc2_is_pd, osc2_wave, ub2.mip[u], apply_phase_warp_slots(osc2_warp_slots, sub_p), sub_inc, wt_now[1], frame_u, wt_along, wt_was[1], wt_swap));
                                                unison_sync.table_step(&self.side_blep[voice_idx][0], reset.frac, pre, post, .{ uv.gain, ub2.left[u], ub2.right[u] });
                                            }
                                            const sub_lookup = if (xmod2_mode == .pm) blk2: {
                                                const cm2 = cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod2_amount);
                                                break :blk2 cross_mod.wrap_phase(sub_p + cm2.phase_mod);
                                            } else sub_p;
                                            const subvoice_frame = std.math.clamp(wt_frame_pos + uv.table_offset, 0.0, 1.0);
                                            var sub_s = read_voice_sample(
                                                osc2_is_wt,
                                                osc2_is_pd,
                                                osc2_wave,
                                                ub2.mip[u],
                                                apply_phase_warp_slots(osc2_warp_slots, sub_lookup),
                                                sub_inc,
                                                wt_now[1],
                                                subvoice_frame,
                                                wt_along,
                                                wt_was[1],
                                                wt_swap,
                                            );
                                            sub_s = apply_wave_warp_slots(osc2_warp_slots, sub_s);
                                            if (sides2_edged) sub_s += self.unison_edge_weight[1][i] * (self.unison_edge_out[1][i][u - 1] - sub_s);
                                            if (xmod2_mode == .rm or xmod2_mode == .am) {
                                                const cm2 = cross_mod.compute(xmod2_mode, cold.prev_osc1_out[si], xmod2_amount);
                                                sub_s *= cm2.sample_mod;
                                            }
                                            s2 += sub_s * uv.gain;
                                            s2_l += sub_s * ub2.left[u];
                                            s2_r += sub_s * ub2.right[u];
                                            sub_p += sub_inc * pitch_ramp[i];
                                            sub_p = oscillator.in_cycle(sub_p);
                                            cold.uni_phases2[si][u] = sub_p;
                                        }
                                        // The side voices' reset steps on the table path.
                                        if (osc2_sync) {
                                            const steps = unison_sync.read_steps(&self.side_blep[voice_idx][0]);
                                            s2 += steps[0];
                                            s2_l += steps[1];
                                            s2_r += steps[2];
                                        }
                                    }
                                }
                            }

                            // Step 5: OSC3 (with MinBLEP sync, cross-mod, unison)
                            var s3: f32 = 0.0;
                            // Its unison left and right: every voice at its own place and level.
                            var s3_l: f32 = 0.0;
                            var s3_r: f32 = 0.0;
                            var gran3_side: f32 = 0.0;
                            if (osc3_is_fm and osc3_level > 0.001) {
                                // WP-184: FM Engine for OSC3 — no warps, no unison, no sync
                                self.fm_pool[voice_idx][2].set_note(fm_hz[2] * pitch_ramp[i]);
                                s3 = self.fm_pool[voice_idx][2].process_sample() * fm_mod.OUTPUT_LEVEL;
                            } else if (osc3_is_granular and osc3_level > 0.001) {
                                const gran_s = self.granular_pool[voice_idx][2].process_sample();
                                s3 = 0.5 * (gran_s[0] + gran_s[1]);
                                gran3_side = 0.5 * (gran_s[1] - gran_s[0]);
                            } else if (osc3_is_spectral and osc3_level > 0.001) {
                                s3 = spectral_buf3[i];
                            } else if (osc3_is_physical and osc3_level > 0.001) {
                                s3 = physical_buf3[i];
                            } else if (osc3_is_sample and osc3_level > 0.001) {
                                s3 = sample_buf[2][i];
                            } else if (osc3_is_formant_engine and osc3_level > 0.001) {
                                s3 = formant_engine_buf3[i];
                            } else if (osc3_is_neural and osc3_level > 0.001) {
                                s3 = 0.0;
                            } else if (osc3_is_noise and osc3_level > 0.001) {
                                s3 = apply_wave_warp_slots(osc3_warp_slots, noise_buf3[i]);
                                if (xmod3_mode == .rm or xmod3_mode == .am) {
                                    const cm3 = cross_mod.compute(xmod3_mode, cold.prev_osc1_out[si], xmod3_amount);
                                    s3 *= cm3.sample_mod;
                                }
                            } else if (osc3_level > 0.001) {
                                const naive3 = naive_sync(osc3_sync, osc3_is_wt, osc3_is_pd, osc3_wave, osc3_warp_slots, xmod3_mode);
                                if (osc3_sync and wrapped and !naive3) {
                                    const overshoot3 = p1;
                                    const frac3 = 1.0 - master_since;
                                    const pre3 = read_voice_sample(
                                        osc3_is_wt,
                                        osc3_is_pd,
                                        osc3_wave,
                                        mip3,
                                        apply_phase_warp_slots(osc3_warp_slots, p3),
                                        osc3_phase_inc,
                                        wt_now[2],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[2],
                                        wt_swap,
                                    );
                                    const pre3_warped = apply_wave_warp_slots(osc3_warp_slots, pre3);
                                    p3 = overshoot3 * (osc3_phase_inc / @max(effective_phase_inc, 1e-10));
                                    p3 = oscillator.in_cycle(p3);
                                    const post3 = read_voice_sample(
                                        osc3_is_wt,
                                        osc3_is_pd,
                                        osc3_wave,
                                        mip3,
                                        apply_phase_warp_slots(osc3_warp_slots, p3),
                                        osc3_phase_inc,
                                        wt_now[2],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[2],
                                        wt_swap,
                                    );
                                    const post3_warped = apply_wave_warp_slots(osc3_warp_slots, post3);
                                    const step3 = post3_warped - pre3_warped;
                                    if (@abs(step3) > 1e-6) {
                                        cold.blep_state3[si].insert(@max(0.0, @min(1.0 - 1e-6, frac3)), step3);
                                    }
                                }
                                var s3_center: f32 = undefined;
                                // #530: the warp on the naive wave, where it takes it.
                                const w3: f32 = if (edges3_on) edge_weight[2][i] else 0.0;
                                if (w3 >= 1.0) {
                                    s3_center = 0.0;
                                } else if (naive3) {
                                    s3_center = oscillator.naive_sync_sample(oscillator.sync_wave_of(osc3_wave) orelse .saw, p3, osc3_phase_inc * pitch_ramp[i], &cold.sync_blep3[si]);
                                } else {
                                    const osc3_lookup = if (xmod3_mode == .pm) blk: {
                                        const cm3 = cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod3_amount);
                                        break :blk cross_mod.wrap_phase(p3 + cm3.phase_mod);
                                    } else p3;
                                    s3_center = read_voice_sample(
                                        osc3_is_wt,
                                        osc3_is_pd,
                                        osc3_wave,
                                        mip3,
                                        apply_phase_warp_slots(osc3_warp_slots, osc3_lookup),
                                        osc3_phase_inc,
                                        wt_now[2],
                                        wt_frame_pos,
                                        wt_along,
                                        wt_was[2],
                                        wt_swap,
                                    );
                                    s3_center += cold.blep_state3[si].read();
                                }
                                if (w3 < 1.0) s3_center = apply_wave_warp_slots(osc3_warp_slots, s3_center);
                                if (w3 > 0.0) {
                                    const edged3 = edge_out[2][i];
                                    s3_center = if (w3 >= 1.0) edged3 else s3_center + w3 * (edged3 - s3_center);
                                }
                                if (xmod3_mode == .rm or xmod3_mode == .am) {
                                    const cm3 = cross_mod.compute(xmod3_mode, cold.prev_osc1_out[si], xmod3_amount);
                                    s3_center *= cm3.sample_mod;
                                }
                                if (naive3) {
                                    p3 = oscillator.naive_sync_advance(oscillator.sync_wave_of(osc3_wave) orelse .saw, p3, osc3_phase_inc * pitch_ramp[i], if (wrapped) master_since else null, &cold.sync_blep3[si]);
                                } else {
                                    p3 += osc3_phase_inc * pitch_ramp[i];
                                    p3 = oscillator.in_cycle(p3);
                                }

                                if (uni3_n <= 1) {
                                    s3 = s3_center;
                                } else {
                                    const uv0_3 = uni3.get_voice(0);
                                    s3 = s3_center * uv0_3.gain;
                                    s3_l = s3_center * ub3.left[0];
                                    s3_r = s3_center * ub3.right[0];
                                    if (fast3) {
                                        // #544: the side voices eight at a time.
                                        const cm3 = cross_mod.compute(xmod3_mode, cold.prev_osc1_out[si], xmod3_amount);
                                        const ring3: f32 = if (xmod3_mode == .rm or xmod3_mode == .am) cm3.sample_mod else 1.0;
                                        const sums = if (xmod3_mode == .pm)
                                            sides3.step(osc3_wave, osc3_warp_slots, pitch_ramp[i], true, cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod3_amount).phase_mod, ring3, false, null, 0.0)
                                        else
                                            sides3.step(osc3_wave, osc3_warp_slots, pitch_ramp[i], false, 0.0, ring3, false, if (sides3_edged) &self.unison_edge_out[2][i] else null, self.unison_edge_weight[2][i]);
                                        s3 += sums.gain;
                                        s3_l += sums.left;
                                        s3_r += sums.right;
                                    } else {
                                        for (1..uni3_n) |u| {
                                            const uv = uni3.get_voice(u);
                                            const sub_inc = osc3_phase_inc * ub3.ratio[u];
                                            var sub_p = cold.uni_phases3[si][u];
                                            // Hard sync resets every voice of the unison, not
                                            // only the centre (#530): each slave from where the
                                            // master's wrap puts it at its own pitch.
                                            if (naive3) {
                                                const side_sync = &self.uni_sync[voice_idx][1][u - 1];
                                                const step_inc = sub_inc * pitch_ramp[i];
                                                var synced = unison_sync.naive_side(osc3_wave, sub_p, step_inc, side_sync);
                                                synced = apply_wave_warp_slots(osc3_warp_slots, synced);
                                                if (xmod3_mode == .rm or xmod3_mode == .am) {
                                                    synced *= cross_mod.compute(xmod3_mode, cold.prev_osc1_out[si], xmod3_amount).sample_mod;
                                                }
                                                s3 += synced * uv.gain;
                                                s3_l += synced * ub3.left[u];
                                                s3_r += synced * ub3.right[u];
                                                cold.uni_phases3[si][u] = unison_sync.naive_advance(osc3_wave, sub_p, step_inc, if (wrapped) master_since else null, side_sync);
                                                continue;
                                            }
                                            if (osc3_sync and wrapped) {
                                                const frame_u = std.math.clamp(wt_frame_pos + uv.table_offset, 0.0, 1.0);
                                                const pre = apply_wave_warp_slots(osc3_warp_slots, read_voice_sample(osc3_is_wt, osc3_is_pd, osc3_wave, ub3.mip[u], apply_phase_warp_slots(osc3_warp_slots, sub_p), sub_inc, wt_now[2], frame_u, wt_along, wt_was[2], wt_swap));
                                                const reset = unison_sync.table_reset(p1, master_since, effective_phase_inc, sub_inc);
                                                sub_p = reset.phase;
                                                const post = apply_wave_warp_slots(osc3_warp_slots, read_voice_sample(osc3_is_wt, osc3_is_pd, osc3_wave, ub3.mip[u], apply_phase_warp_slots(osc3_warp_slots, sub_p), sub_inc, wt_now[2], frame_u, wt_along, wt_was[2], wt_swap));
                                                unison_sync.table_step(&self.side_blep[voice_idx][1], reset.frac, pre, post, .{ uv.gain, ub3.left[u], ub3.right[u] });
                                            }
                                            const sub_lookup = if (xmod3_mode == .pm) blk3: {
                                                const cm3 = cross_mod.compute(.pm, cold.prev_osc1_out[si], xmod3_amount);
                                                break :blk3 cross_mod.wrap_phase(sub_p + cm3.phase_mod);
                                            } else sub_p;
                                            const subvoice_frame = std.math.clamp(wt_frame_pos + uv.table_offset, 0.0, 1.0);
                                            var sub_s = read_voice_sample(
                                                osc3_is_wt,
                                                osc3_is_pd,
                                                osc3_wave,
                                                ub3.mip[u],
                                                apply_phase_warp_slots(osc3_warp_slots, sub_lookup),
                                                sub_inc,
                                                wt_now[2],
                                                subvoice_frame,
                                                wt_along,
                                                wt_was[2],
                                                wt_swap,
                                            );
                                            sub_s = apply_wave_warp_slots(osc3_warp_slots, sub_s);
                                            if (sides3_edged) sub_s += self.unison_edge_weight[2][i] * (self.unison_edge_out[2][i][u - 1] - sub_s);
                                            if (xmod3_mode == .rm or xmod3_mode == .am) {
                                                const cm3 = cross_mod.compute(xmod3_mode, cold.prev_osc1_out[si], xmod3_amount);
                                                sub_s *= cm3.sample_mod;
                                            }
                                            s3 += sub_s * uv.gain;
                                            s3_l += sub_s * ub3.left[u];
                                            s3_r += sub_s * ub3.right[u];
                                            sub_p += sub_inc * pitch_ramp[i];
                                            sub_p = oscillator.in_cycle(sub_p);
                                            cold.uni_phases3[si][u] = sub_p;
                                        }
                                        // The side voices' reset steps on the table path.
                                        if (osc3_sync) {
                                            const steps = unison_sync.read_steps(&self.side_blep[voice_idx][1]);
                                            s3 += steps[0];
                                            s3_l += steps[1];
                                            s3_r += steps[2];
                                        }
                                    }
                                }
                            }

                            if (tap_loop) {
                                scope_buf[0][i] = s1;
                                scope_buf[1][i] = s2;
                                scope_buf[2][i] = s3;
                            }

                            // Step 6: Mix OSCs into stereo voice buffers
                            if (use_stereo_buf) {
                                // OSC2 → L/R (subvoice-panned or mono-panned)
                                var osc2_l: f32 = 0.0;
                                var osc2_r: f32 = 0.0;
                                if (uni2_n > 1) {
                                    osc2_l = s2_l;
                                    osc2_r = s2_r;
                                    if (osc2_ring) {
                                        osc2_l *= mod1;
                                        osc2_r *= mod1;
                                    }
                                    if (osc2_ring or xmod2_mode == .rm or xmod2_mode == .am) {
                                        osc2_l = dc_block.step(f32, osc2_l, &xmod_dc_x2, &xmod_dc_y2, rm_dc_r);
                                        osc2_r = dc_block.step(f32, osc2_r, &xmod_dc_x2_r, &xmod_dc_y2_r, rm_dc_r);
                                    }
                                } else {
                                    var s2_sig = if (osc2_ring) mod1 * s2 else s2;
                                    if (osc2_ring or xmod2_mode == .rm or xmod2_mode == .am) {
                                        s2_sig = dc_block.step(f32, s2_sig, &xmod_dc_x2, &xmod_dc_y2, rm_dc_r);
                                    }
                                    // Ring modulation multiplies the mono sums; the image only exists without it.
                                    const side2 = if (osc2_ring) 0.0 else gran2_side;
                                    osc2_l = (s2_sig - side2) * osc2_level * osc2_pan_l;
                                    osc2_r = (s2_sig + side2) * osc2_level * osc2_pan_r;
                                }
                                // OSC3 → L/R
                                var osc3_l: f32 = 0.0;
                                var osc3_r: f32 = 0.0;
                                if (uni3_n > 1) {
                                    osc3_l = s3_l;
                                    osc3_r = s3_r;
                                    if (osc3_ring) {
                                        osc3_l *= mod1;
                                        osc3_r *= mod1;
                                    }
                                    if (osc3_ring or xmod3_mode == .rm or xmod3_mode == .am) {
                                        osc3_l = dc_block.step(f32, osc3_l, &xmod_dc_x3, &xmod_dc_y3, rm_dc_r);
                                        osc3_r = dc_block.step(f32, osc3_r, &xmod_dc_x3_r, &xmod_dc_y3_r, rm_dc_r);
                                    }
                                } else {
                                    var s3_sig = if (osc3_ring) mod1 * s3 else s3;
                                    if (osc3_ring or xmod3_mode == .rm or xmod3_mode == .am) {
                                        s3_sig = dc_block.step(f32, s3_sig, &xmod_dc_x3, &xmod_dc_y3, rm_dc_r);
                                    }
                                    const side3 = if (osc3_ring) 0.0 else gran3_side;
                                    osc3_l = (s3_sig - side3) * osc3_level * osc3_pan_l;
                                    osc3_r = (s3_sig + side3) * osc3_level * osc3_pan_r;
                                }
                                var mix_l = osc1_l + osc2_l + osc3_l;
                                var mix_r = osc1_r + osc2_r + osc3_r;
                                if (mix_dc_guard) {
                                    const hp_l = dc_block.step(f32, mix_l, &mix_dc_x_l, &mix_dc_y_l, rm_dc_r);
                                    const hp_r = dc_block.step(f32, mix_r, &mix_dc_x_r, &mix_dc_y_r, rm_dc_r);
                                    mix_l = hp_l;
                                    mix_r = hp_r;
                                }
                                self.voice_buf[i] = mix_l;
                                self.voice_buf_r[i] = mix_r;
                            } else {
                                // Mono path (no unison) — original behavior
                                var mixed = s1 * osc1_level;
                                var s2_sig = if (osc2_ring) mod1 * s2 else s2;
                                if (osc2_ring or xmod2_mode == .rm or xmod2_mode == .am) {
                                    const hp2 = dc_block.step(f32, s2_sig, &xmod_dc_x2, &xmod_dc_y2, rm_dc_r);
                                    s2_sig = hp2;
                                }
                                mixed += s2_sig * osc2_level;
                                var s3_sig = if (osc3_ring) mod1 * s3 else s3;
                                if (osc3_ring or xmod3_mode == .rm or xmod3_mode == .am) {
                                    const hp3 = dc_block.step(f32, s3_sig, &xmod_dc_x3, &xmod_dc_y3, rm_dc_r);
                                    s3_sig = hp3;
                                }
                                mixed += s3_sig * osc3_level;
                                if (mix_dc_guard) {
                                    const hp_m = dc_block.step(f32, mixed, &mix_dc_x_l, &mix_dc_y_l, rm_dc_r);
                                    mixed = hp_m;
                                }
                                self.voice_buf[i] = mixed;
                            }

                            // Step 7: Store prev for cross-mod (WP-179)
                            cold.prev_osc1_out[si] = mod1;
                        }
                    };
                    cold.xmod_dc_x2[si] = xmod_dc_x2;
                    cold.xmod_dc_y2[si] = xmod_dc_y2;
                    cold.xmod_dc_x3[si] = xmod_dc_x3;
                    cold.xmod_dc_y3[si] = xmod_dc_y3;
                    cold.xmod_dc_x2_r[si] = xmod_dc_x2_r;
                    cold.xmod_dc_y2_r[si] = xmod_dc_y2_r;
                    cold.xmod_dc_x3_r[si] = xmod_dc_x3_r;
                    cold.xmod_dc_y3_r[si] = xmod_dc_y3_r;
                    cold.mix_dc_x_l[si] = mix_dc_x_l;
                    cold.mix_dc_y_l[si] = mix_dc_y_l;
                    cold.mix_dc_x_r[si] = mix_dc_x_r;
                    cold.mix_dc_y_r[si] = mix_dc_y_r;
                    if (fast1) sides1.store(&cold.uni_phases1[si]);
                    if (fast2) sides2.store(&cold.uni_phases2[si]);
                    if (fast3) sides3.store(&cold.uni_phases3[si]);
                    if (!osc1_is_noise) hot.phase[si] = p1;
                    if (!osc2_is_noise) hot.osc2_phase[si] = p2;
                    if (!osc3_is_noise) hot.osc3_phase[si] = p3;
                    // Added up as floats, sync and warp included: no rest.
                    cold.phase_rest[si] = std.mem.zeroes(@TypeOf(cold.phase_rest[si]));
                    if (scope_tap) {
                        for (&scope_buf, 0..) |*samples, osc| self.osc_scope.put_block(osc, samples[0..frames]);
                    }

                    // #545: the oversampled pass runs once the whole mix is there
                    // (align_oscillators); here, how much of oscillator 1 goes left
                    // and right in the mix, for what the warp adds to it.
                    if (needs_os) {
                        os_run = true;
                        os_dc_guard = mix_dc_guard;
                        if (!use_stereo_buf) {
                            os_gain_l = osc1_level; // the mono mix takes s1 * osc1_level
                        } else if (uni1_n <= 1) {
                            os_gain_l = osc1_level * osc1_pan_l;
                            os_gain_r = osc1_level * osc1_pan_r;
                        } else {
                            // Unison: the warp acts on the sum of the voices, and
                            // its part goes left and right as the voices do on
                            // average.
                            if (ub1.sum_gain > 0.0) {
                                os_gain_l = ub1.sum_left / ub1.sum_gain;
                                os_gain_r = ub1.sum_right / ub1.sum_gain;
                            }
                        }
                    }
                } else {
                    // ─��� Block Path (fast, no sync/ring) ──
                    // The noise's low-pass follows the key.
                    const block_noise_lp = if (wave == .noise or (osc2_wave == .noise and osc2_level > 0.001) or (osc3_wave == .noise and osc3_level > 0.001)) cold.noise_track[si].block(note_hz_of(&self.tuning.keys, cold.note[si]), pb.noise_keytrack, @enumFromInt(noise_color), self.sample_rate, frames) else null;
                    var along: unison_run.Along = undefined;
                    if (run_unison) along.of(if (pitch_moving) pitch_ramp[0..frames] else null, frames, pb.unison_takes.bends);
                    const uni_takes = &pb.unison_takes;
                    if (run_unison and uni_takes.now.count[0] > 1) {
                        @memset(&self.voice_buf, 0.0);
                        @memset(&self.voice_buf_r, 0.0);
                        const mono: ?*[BLOCK_SIZE]f32 = if (record_dry) &self.os_raw_buf else if (scope_tap) &self.osc_buf else null;
                        if (mono) |m| @memset(m, 0.0);
                        // Not heard, only its phases go on, as they do sample by
                        // sample: where it stands when it is turned up hangs on
                        // nobody having looked at it.
                        if (mono != null or uni_takes.sounds(0)) {
                            uni_takes.play(0, effective_phase_inc, &hot.phase[si], &cold.uni_phases1[si], &cold.phase_rest[si][0], &along, frames, &self.voice_buf, &self.voice_buf_r, mono);
                        } else uni_takes.go_on(0, effective_phase_inc, &hot.phase[si], &cold.uni_phases1[si], &cold.phase_rest[si][0], &along, frames);
                        if (scope_tap) {
                            self.osc_scope.put_block(0, mono.?[0..frames]);
                            self.osc_scope.set_pitch(0, effective_phase_inc * slow_end);
                        }
                    } else {
                        // WP-186: Colored noise dispatch — if noise + color>0, use colored variant
                        cold.phase_rest[si][0][0] = 0;
                        if (wave == .noise and noise_color > 0) {
                            noise_mod.noise_block_color_n(&hot.phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC1_L], &cold.brown_state[si][voice.NOISE_STREAM_OSC1_L], noise_color, self.sample_rate, self.voice_buf[0..frames]);
                        } else {
                            if (pitch_moving) {
                                oscillator.process_block_ramp_n(&hot.phase[si], effective_phase_inc, pitch_ramp[0..frames], wave, self.voice_buf[0..frames]);
                            } else {
                                oscillator.process_block_n(&hot.phase[si], effective_phase_inc, wave, self.voice_buf[0..frames]);
                            }
                        }
                        if (wave == .noise) if (block_noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC1_L].process(b, self.voice_buf[0..frames]);
                        if (record_dry) @memcpy(self.os_raw_buf[0..frames], self.voice_buf[0..frames]);
                        if (scope_tap) {
                            self.osc_scope.put_block(0, self.voice_buf[0..frames]);
                            self.osc_scope.set_pitch(0, if (wave == .noise) 0.0 else effective_phase_inc * slow_end);
                        }
                        // WP-186: Stereo noise — decorrelated R channel with separate PRNG seed
                        if (wave == .noise and noise_stereo) {
                            // Seed R PRNG differently from L on first use
                            if (@as(u32, @bitCast(cold.noise_phase_r[si])) == 0) {
                                cold.noise_phase_r[si] = @bitCast(@as(u32, @bitCast(hot.phase[si])) ^ 0xDEADBEEF);
                            }
                            noise_mod.noise_block_color_n(&cold.noise_phase_r[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC1_R], &cold.brown_state[si][voice.NOISE_STREAM_OSC1_R], noise_color, self.sample_rate, self.voice_buf_r[0..frames]);
                            if (block_noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC1_R].process(b, self.voice_buf_r[0..frames]);
                            // Two noises that have nothing in common, each at the
                            // level its side of the oscillator's pan has, as on
                            // the path that runs sample by sample: in the middle
                            // they are together as loud as the mono noise. Each
                            // side was at the full level here, 3.01 dB more
                            // (measured with the noise suite of the rig,
                            // 2026-11-25).
                            for (0..frames) |i| self.voice_buf_r[i] *= osc1_level * osc1_pan_r;
                        }
                        if (use_per_osc_stereo and !(wave == .noise and noise_stereo)) {
                            for (0..frames) |i| {
                                const s = self.voice_buf[i] * osc1_level;
                                self.voice_buf[i] = s * osc1_pan_l;
                                self.voice_buf_r[i] = s * osc1_pan_r;
                            }
                        } else if (wave == .noise and noise_stereo) {
                            for (0..frames) |i| self.voice_buf[i] *= osc1_level * osc1_pan_l;
                        } else {
                            for (0..frames) |i| self.voice_buf[i] *= osc1_level;
                        }
                    }

                    if (run_unison and uni_takes.sounds(1)) {
                        const osc2_phase_inc = hot.phase_inc[si] * osc2_pitch_mult * drift_pitch_mult;
                        const mono: ?*[BLOCK_SIZE]f32 = if (scope_tap) &self.osc_buf else null;
                        if (mono) |m| @memset(m, 0.0);
                        uni_takes.play(1, osc2_phase_inc, &hot.osc2_phase[si], &cold.uni_phases2[si], &cold.phase_rest[si][1], &along, frames, &self.voice_buf, &self.voice_buf_r, mono);
                        if (mono) |m| {
                            self.osc_scope.put_block(1, m[0..frames]);
                            self.osc_scope.set_pitch(1, osc2_phase_inc * slow_end);
                        }
                    } else if (osc2_level > 0.001 and !(run_unison and uni_takes.now.count[1] > 1)) {
                        const osc2_phase_inc = hot.phase_inc[si] * osc2_pitch_mult * drift_pitch_mult;
                        cold.phase_rest[si][1][0] = 0;
                        if (osc2_wave == .noise and noise_color > 0) {
                            noise_mod.noise_block_color_n(&hot.osc2_phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC2], &cold.brown_state[si][voice.NOISE_STREAM_OSC2], noise_color, self.sample_rate, self.osc_buf[0..frames]);
                        } else {
                            if (pitch_moving) {
                                oscillator.process_block_ramp_n(&hot.osc2_phase[si], osc2_phase_inc, pitch_ramp[0..frames], osc2_wave, self.osc_buf[0..frames]);
                            } else {
                                oscillator.process_block_n(&hot.osc2_phase[si], osc2_phase_inc, osc2_wave, self.osc_buf[0..frames]);
                            }
                        }
                        if (osc2_wave == .noise) if (block_noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC2].process(b, self.osc_buf[0..frames]);
                        if (scope_tap) {
                            self.osc_scope.put_block(1, self.osc_buf[0..frames]);
                            self.osc_scope.set_pitch(1, if (osc2_wave == .noise) 0.0 else osc2_phase_inc * slow_end);
                        }
                        if (use_per_osc_stereo) {
                            for (0..frames) |i| {
                                const s = self.osc_buf[i] * osc2_level;
                                self.voice_buf[i] += s * osc2_pan_l;
                                self.voice_buf_r[i] += s * osc2_pan_r;
                            }
                        } else {
                            for (0..frames) |i| self.voice_buf[i] += self.osc_buf[i] * osc2_level;
                        }
                    }

                    if (run_unison and uni_takes.sounds(2)) {
                        const osc3_phase_inc = hot.phase_inc[si] * osc3_pitch_mult * drift_pitch_mult;
                        const mono: ?*[BLOCK_SIZE]f32 = if (scope_tap) &self.osc_buf else null;
                        if (mono) |m| @memset(m, 0.0);
                        uni_takes.play(2, osc3_phase_inc, &hot.osc3_phase[si], &cold.uni_phases3[si], &cold.phase_rest[si][2], &along, frames, &self.voice_buf, &self.voice_buf_r, mono);
                        if (mono) |m| {
                            self.osc_scope.put_block(2, m[0..frames]);
                            self.osc_scope.set_pitch(2, osc3_phase_inc * slow_end);
                        }
                    } else if (osc3_level > 0.001 and !(run_unison and uni_takes.now.count[2] > 1)) {
                        const osc3_phase_inc = hot.phase_inc[si] * osc3_pitch_mult * drift_pitch_mult;
                        cold.phase_rest[si][2][0] = 0;
                        if (osc3_wave == .noise and noise_color > 0) {
                            noise_mod.noise_block_color_n(&hot.osc3_phase[si], &cold.pink_state[si][voice.NOISE_STREAM_OSC3], &cold.brown_state[si][voice.NOISE_STREAM_OSC3], noise_color, self.sample_rate, self.osc_buf[0..frames]);
                        } else {
                            if (pitch_moving) {
                                oscillator.process_block_ramp_n(&hot.osc3_phase[si], osc3_phase_inc, pitch_ramp[0..frames], osc3_wave, self.osc_buf[0..frames]);
                            } else {
                                oscillator.process_block_n(&hot.osc3_phase[si], osc3_phase_inc, osc3_wave, self.osc_buf[0..frames]);
                            }
                        }
                        if (osc3_wave == .noise) if (block_noise_lp) |*b| cold.noise_track[si].filters[voice.NOISE_STREAM_OSC3].process(b, self.osc_buf[0..frames]);
                        if (scope_tap) {
                            self.osc_scope.put_block(2, self.osc_buf[0..frames]);
                            self.osc_scope.set_pitch(2, if (osc3_wave == .noise) 0.0 else osc3_phase_inc * slow_end);
                        }
                        if (use_per_osc_stereo) {
                            for (0..frames) |i| {
                                const s = self.osc_buf[i] * osc3_level;
                                self.voice_buf[i] += s * osc3_pan_l;
                                self.voice_buf_r[i] += s * osc3_pan_r;
                            }
                        } else {
                            for (0..frames) |i| self.voice_buf[i] += self.osc_buf[i] * osc3_level;
                        }
                    }
                }

                // Filter 2 in split: filter 1 on the left, filter 2 on the right (#529).
                const split_mono = two.splits() and filter_stage != .out and !use_stereo_buf;
                // Beside it a sound that is the same on both sides: while a
                // split comes or goes, and while the filters do (mono_buf).
                var mono_beside = split_mono and filter_stage == .fading;

                // WP-186: Sub-oscillator (after OSC mix, before filter)
                if (sub_level_val > 0.001) {
                    // The sub follows the pitch of the voice, sample by sample
                    // where it moves (#530).
                    const input_freq = hot.phase_inc[si] * self.sample_rate * pitch_mod_mult;
                    var sub = sub_mod.SubHarmonics{
                        .phase = cold.sub_phase[si],
                        .sub_octave = @enumFromInt(sub_octave_val),
                        .waveform = @enumFromInt(sub_shape_val),
                        .level = sub_level_val,
                    };
                    if (use_stereo_buf) {
                        @memset(self.osc_buf[0..frames], 0.0);
                        sub.process_block_ramp(input_freq, self.sample_rate, if (pitch_moving) pitch_ramp[0..frames] else null, self.osc_buf[0..frames]);
                        for (0..frames) |i| {
                            const centered = self.osc_buf[i] * 0.70710677;
                            self.voice_buf[i] += centered;
                            self.voice_buf_r[i] += centered;
                        }
                    } else {
                        sub.process_block_ramp(input_freq, self.sample_rate, if (pitch_moving) pitch_ramp[0..frames] else null, self.voice_buf[0..frames]);
                    }
                    cold.sub_phase[si] = sub.phase;
                }

                // #545: the oscillators of a note at High or Ultra come out as late
                // as oscillator 1 through the oversampled warps.
                if (record_dry) self.align_oscillators(voice_idx, frames, use_stereo_buf, os_run, cold.warp_slots[si][0], if (pb.warp_moving) &pb.warp_ramp else null, os_gain_l, os_gain_r, os_dc_guard);

                // The mixer: more power than one oscillator at full level is held at that power.
                if (multi_osc_headroom < 0.9999) {
                    for (self.voice_buf[0..frames]) |*s| s.* *= multi_osc_headroom;
                    if (use_stereo_buf) {
                        for (self.voice_buf_r[0..frames]) |*s| s.* *= multi_osc_headroom;
                    }
                }

                // Key tracking: adjust cutoff per-voice based on MIDI note
                // Analog drift moves each voice's cutoff along the same walk
                // as its pitch (up to 2 semitones; #530: it was worked out
                // and never applied). A voice with either has its own cutoff.
                const voice_tracks = keytrack_amt > 0.0 or drift_cutoff != 0.0;
                const keytrack_ratio = if (voice_tracks) blk: {
                    const note_f: f32 = self.tuning.keys.key_semis(@intCast(cold.note[si] & 0x7F));
                    // So many octaves for an octave of the keys, from C4. (In
                    // Hz, 1 + k (r - 1), half the tracking went up 3.1
                    // octaves to C8 and down 0.8 to C1.)
                    break :blk std.math.exp2((keytrack_amt * (note_f - 60.0) + drift_cutoff) / 12.0);
                } else 1.0;
                // A filter of the voice's own (#541): its cutoff, resonance and
                // coefficients sample by sample, key tracking included.
                const voice_cutoff = if (own.filter) own.cutoff_end else std.math.clamp(cutoff * keytrack_ratio, 20.0, 20000.0);
                const voice_reso = if (own.filter) own.reso_end else reso;
                // With key tracking the coefficients are the voice's own; while the
                // filter's values rest they are the same for the whole block: once a
                // block for the voice, not once a sample for each channel (#529).
                const kt_once = !own.filter and voice_tracks and pb.filter_params_static;
                const kt_svf: filter.SvfCoeffs = if (kt_once and (filt_algo == .svf or (filt_fade_len > 0 and filt_fade_from == .svf))) filter.make_voice_coeffs(voice_cutoff, reso_buf[0], self.sample_rate) else undefined;
                const kt_ladder: ladder_mod.LadderCoeffs = if (kt_once and (filt_algo == .ladder or (filt_fade_len > 0 and filt_fade_from == .ladder))) ladder_mod.make_coeffs(voice_cutoff, reso_buf[0], self.sample_rate) else undefined;

                if (ladders_wait and !fading and !own.filter and own.level == null and !own.pan and (kt_once or !voice_tracks)) {
                    if (!self.ladders.has_room(if (use_stereo_buf) 2 else 1)) self.ladders.flush(ladders_moving, main_bus, frames);
                    const w = self.ladders.add(use_stereo_buf);
                    @memcpy(w.sound[0][0..frames], self.voice_buf[0..frames]);
                    if (use_stereo_buf) @memcpy(w.sound[1][0..frames], self.voice_buf_r[0..frames]);
                    w.coeffs = if (kt_once) kt_ladder else ladder_coeffs_buf[0];
                    w.state = .{ &cold.flt_state[si], &cold.flt_state_r[si] };
                    // Read where the voice loop reads it, at both ends of the
                    // block: on a line between them while a value moves.
                    w.filter_gain = filter_track.GainLine.over(.ladder, .{ std.math.clamp(cutoff_buf[0] * keytrack_ratio, 20.0, 20000.0), voice_cutoff }, .{ reso_buf[0], voice_reso });
                    w.amp = hot.amplitude[si] * VOICE_GAIN;
                    w.level = level_mod;
                    const place = oscillators_place(.{ osc1_level, osc2_level, osc3_level }, .{ osc1_pan_l, osc2_pan_l, osc3_pan_l }, .{ osc1_pan_r, osc2_pan_r, osc3_pan_r });
                    w.pan_l = place[0];
                    w.pan_r = place[1];
                    w.spread = if (has_multi_osc) 0.12 * (1.0 - std.math.clamp(@abs(place[1] - place[0]), 0.0, 1.0)) else 0.0;
                    w.env = env;
                    w.hot = hot;
                    w.si = si;
                    w.choke_pos = &self.choke_pos[voice_idx];
                    w.let_go_later = self.sound_left[voice_idx] > 0;
                    if (w.let_go_later) self.sound_left[voice_idx] -|= @intCast(@min(frames, BLOCK_SIZE));
                    active_bus_mask = 1;
                    continue;
                }
                // A voice that goes its own way comes onto the bus behind
                // the ones that wait.
                self.ladders.flush(ladders_moving, main_bus, frames);

                filter_section: {
                    if (filter_stage == .out) {
                        @memcpy(self.filter_buf[0..frames], self.voice_buf[0..frames]);
                        if (use_stereo_buf) @memcpy(self.filter_buf_r[0..frames], self.voice_buf_r[0..frames]);
                        break :filter_section;
                    }
                    if (filter_stage == .fading) {
                        @memcpy(self.dry_buf[0..frames], self.voice_buf[0..frames]);
                        if (use_stereo_buf) @memcpy(self.dry_buf_r[0..frames], self.voice_buf_r[0..frames]);
                        if (filter_waking) {
                            cold.flt_state[si] = .{0.0} ** 16;
                            cold.flt2_state[si] = .{0.0} ** 4;
                            cold.flt_state_r[si] = .{0.0} ** 16;
                            cold.flt2_state_r[si] = .{0.0} ** 4;
                            self.filter_fades_begin(voice_idx);
                            self.gear_fresh[voice_idx] &= ~(Gear.comb | Gear.formant_filter);
                        }
                    }
                    // Filter 1 → filter_buf (dispatched by algorithm). While a
                    // change of type fades, the type that was runs on in the
                    // copy of its state and the two are crossfaded, each with
                    // its own output gain (#539).
                    var fctx = FilterChannelCtx{
                        .frames = frames,
                        .kt_once = kt_once,
                        .kt_svf = kt_svf,
                        .kt_ladder = kt_ladder,
                        // Only whether the voice has its own cutoff is read.
                        .keytrack_amt = if (voice_tracks) 1.0 else 0.0,
                        .keytrack_ratio = keytrack_ratio,
                        .cutoff_buf = cutoff_buf,
                        .reso_buf = reso_buf,
                        .drive_buf = drive_buf,
                        .morph_buf = morph_buf,
                        .svf_coeffs_buf = svf_coeffs_buf,
                        .ladder_coeffs_buf = ladder_coeffs_buf,
                        .phaser_coeffs_buf = if (keytrack_amt <= 0.0) phaser_coeffs_buf else null,
                        .svf_sub_mode = svf_sub_mode,
                        .params_moving = !pb.filter_params_static,
                        .voice_cutoff = voice_cutoff,
                        .reso = reso,
                        .filter_drive = filter_drive,
                        .noise = wave == .noise,
                    };
                    // A filter of the voice's own (#541): its cutoff,
                    // resonance and coefficients for each sample, key
                    // tracking in them. (Set over the part's here, not as a
                    // second literal: that cost every voice.)
                    if (own.filter) {
                        @branchHint(.unlikely);
                        fctx.kt_once = own.once;
                        fctx.kt_svf = self.voice_mod.svf_once;
                        fctx.kt_ladder = self.voice_mod.ladder_once;
                        fctx.keytrack_amt = 0.0;
                        fctx.keytrack_ratio = 1.0;
                        fctx.cutoff_buf = &self.voice_mod.hz;
                        fctx.reso_buf = &self.voice_mod.reso;
                        fctx.svf_coeffs_buf = &self.voice_mod.svf;
                        fctx.ladder_coeffs_buf = &self.voice_mod.ladder;
                        fctx.phaser_coeffs_buf = null;
                        fctx.params_moving = !own.once;
                        fctx.reso = voice_reso;
                    }
                    // Its own morph (a vowel for each note).
                    if (own.morph) |m| {
                        @branchHint(.unlikely);
                        fctx.morph_buf = m;
                    }
                    if (filt_fade_start) {
                        self.flt_fade_state[voice_idx] = cold.flt_state[si];
                        cold.flt_state[si] = .{0.0} ** 16;
                        self.flt_fade_state_r[voice_idx] = cold.flt_state_r[si];
                        cold.flt_state_r[si] = .{0.0} ** 16;
                        // A comb or formant coming in starts at rest as well; the
                        // comb into a sounding signal, its first echo faded in.
                        if (filt_algo == .comb) {
                            self.gear_fresh[voice_idx] &= ~Gear.comb;
                            self.gear(voice_idx, Gear.comb);
                            self.comb_pool[voice_idx].start_into_signal();
                            self.comb_pool_r[voice_idx].start_into_signal();
                        }
                        if (filt_algo == .formant) self.gear_fresh[voice_idx] &= ~Gear.formant_filter;
                    }
                    const filt_fading = filt_fade_len > 0;
                    // Output gain normalization: different filter topologies
                    // have naturally different output levels (filter_track.output_gain).
                    // Its cutoff and resonance are read where the filter reads them.
                    const gain_hz = [2]f32{ std.math.clamp(fctx.cutoff_buf[0] * fctx.keytrack_ratio, 20.0, 20000.0), voice_cutoff };
                    const gain_reso = [2]f32{ fctx.reso_buf[0], voice_reso };
                    const filter_gain = filter_track.GainLine.over(filt_algo, gain_hz, gain_reso);
                    const fade_gain = if (filt_fading) filter_track.GainLine.over(filt_fade_from, gain_hz, gain_reso) else filter_gain;
                    // A cutoff of the voice's own that moves: the gain of the
                    // type sample by sample (once a block it stepped under a sweep).
                    const own_gains: ?*const [BLOCK_SIZE]f32 = if (filt_fading) null else own.gains;
                    // While a change of type fades, the new type (at rest) is
                    // given its input faded in (filter_track.fade_in).
                    var faded_in: [BLOCK_SIZE]f32 = undefined;
                    const f1_in = if (filt_fading) filter_track.fade_in(self.voice_buf[0..frames], faded_in[0..frames], filt_fade_pos, filt_fade_len) else self.voice_buf[0..frames];
                    // The ladder on both sides at rest: the two in one loop.
                    const ladder_pair = filt_algo == .ladder and !filt_fading and use_stereo_buf and filter_at_rest(filt_algo, &fctx) and
                        !(builtin.is_test and self.test_ladders_alone);
                    if (ladder_pair)
                        self.run_ladder_pair(fctx, f1_in, self.voice_buf_r[0..frames], self.filter_buf[0..frames], self.filter_buf_r[0..frames], &cold.flt_state[si], &cold.flt_state_r[si])
                    else
                        self.run_filter_channel(filt_algo, fctx, f1_in, self.filter_buf[0..frames], &cold.flt_state[si], &self.comb_pool[voice_idx], &self.formant_pool[voice_idx], voice_idx, true);
                    if (filt_fading) {
                        self.run_filter_channel(filt_fade_from, fctx, self.voice_buf[0..frames], self.fade_buf[0..frames], &self.flt_fade_state[voice_idx], &self.comb_pool[voice_idx], &self.formant_pool[voice_idx], voice_idx, true);
                        filter_gain.apply(self.filter_buf[0..frames]);
                        fade_gain.apply(self.fade_buf[0..frames]);
                        filter_track.crossfade_faded_in(self.filter_buf[0..frames], self.fade_buf[0..frames], filt_fade_pos, filt_fade_len);
                    } else if (own_gains) |gains| {
                        for (self.filter_buf[0..frames], gains[0..frames]) |*s, g| s.* *= g;
                    } else filter_gain.apply(self.filter_buf[0..frames]);

                    // WP-182/186: Stereo unison or stereo noise — filter R channel with separate state
                    // (in split nobody hears it, but it runs on: the other places take it from there).
                    // The right through the same filter with its own state and
                    // pools (#529), faded as the left.
                    if (use_stereo_buf) {
                        const f1_in_r = if (filt_fading) filter_track.fade_in(self.voice_buf_r[0..frames], faded_in[0..frames], filt_fade_pos, filt_fade_len) else self.voice_buf_r[0..frames];
                        if (!ladder_pair) self.run_filter_channel(filt_algo, fctx, f1_in_r, self.filter_buf_r[0..frames], &cold.flt_state_r[si], &self.comb_pool_r[voice_idx], &self.formant_pool_r[voice_idx], voice_idx, false);
                        if (filt_fading) {
                            self.run_filter_channel(filt_fade_from, fctx, self.voice_buf_r[0..frames], self.fade_buf_r[0..frames], &self.flt_fade_state_r[voice_idx], &self.comb_pool_r[voice_idx], &self.formant_pool_r[voice_idx], voice_idx, false);
                            filter_gain.apply(self.filter_buf_r[0..frames]);
                            fade_gain.apply(self.fade_buf_r[0..frames]);
                            filter_track.crossfade_faded_in(self.filter_buf_r[0..frames], self.fade_buf_r[0..frames], filt_fade_pos, filt_fade_len);
                        } else if (own_gains) |gains| {
                            for (self.filter_buf_r[0..frames], gains[0..frames]) |*s, g| s.* *= g;
                        } else filter_gain.apply(self.filter_buf_r[0..frames]);
                    }

                    if (mono_beside) @memset(self.mono_buf[0..frames], 0.0);
                    if (two.runs()) {
                        const both = filter_two.Voice{
                            .frames = frames,
                            .stereo = use_stereo_buf,
                            .out = .{ &self.filter_buf, &self.filter_buf_r },
                            .in = .{ &self.voice_buf, &self.voice_buf_r },
                            .state = .{ &cold.flt2_state[si], &cold.flt2_state_r[si] },
                            .coeffs = pb.f2_coeffs_buf[0..frames],
                            .drive = pb.f2_drive_buf[0..frames],
                        };
                        if (self.two_fades.run(voice_idx, two, &both, &self.mono_buf)) mono_beside = true;
                    }

                    if (filter_stage == .fading) {
                        for (0..frames) |i| {
                            // A straight line has a corner at either end.
                            const mix = filter_track.smoothstep(std.math.clamp(fmix_start + fmix_step * @as(f32, @floatFromInt(i + 1)), 0.0, 1.0));
                            if (split_mono) {
                                self.mono_buf[i] = self.dry_buf[i] + mix * (self.mono_buf[i] - self.dry_buf[i]);
                                self.filter_buf[i] *= mix;
                                self.filter_buf_r[i] *= mix;
                                continue;
                            }
                            self.filter_buf[i] = self.dry_buf[i] + mix * (self.filter_buf[i] - self.dry_buf[i]);
                            if (use_stereo_buf) self.filter_buf_r[i] = self.dry_buf_r[i] + mix * (self.filter_buf_r[i] - self.dry_buf_r[i]);
                        }
                    }
                }

                // Every voice onto its layer's bus; where the layer goes
                // after its chain is the layer's output (#537). A voice of a
                // routed layer went straight to that output, past the chain,
                // the level and the place of its layer.
                active_bus_mask = 1;
                const bus = main_bus;

                // Per-OSC stereo pan: level-weighted individual pan coefficients
                // Applied to the filtered mono signal — gives correct stereo image
                // e.g. OSC1 pan=-1, OSC2 pan=+1 → true stereo separation
                const total_level = osc1_level + osc2_level + osc3_level;
                var pan_l: f32 = osc1_pan_l;
                var pan_r: f32 = osc1_pan_r;
                if (total_level > 0.001) {
                    const inv_total = 1.0 / total_level;
                    pan_l = (osc1_level * osc1_pan_l + osc2_level * osc2_pan_l + osc3_level * osc3_pan_l) * inv_total;
                    pan_r = (osc1_level * osc1_pan_r + osc2_level * osc2_pan_r + osc3_level * osc3_pan_r) * inv_total;
                }
                const centeredness = 1.0 - std.math.clamp(@abs(pan_r - pan_l), 0.0, 1.0);
                // Keep a centered single-OSC voice truly mono. The old synthetic
                // side injection widened even neutral center-panned tones and
                // showed up as mono-loss in O20 without adding meaningful quality.
                const stereo_spread = if (has_multi_osc) 0.12 * centeredness else 0.0;
                // Split of a mono voice (#529): the left of filter 1 and the
                // right of filter 2, at the place the oscillators give the voice.
                if (split_mono) {
                    for (self.filter_buf[0..frames]) |*x| x.* *= pan_l;
                    for (self.filter_buf_r[0..frames]) |*x| x.* *= pan_r;
                    // The sample before for a mono sound that comes later.
                    if (!mono_beside) hot.prev_output[si] = 0.0;
                }
                const stereo_out = use_stereo_buf or split_mono;

                // Envelope × velocity × the level of a voice → mix into the stereo bus.
                // The matrix's level and place of the voice go sample by sample.
                const amp = hot.amplitude[si] * VOICE_GAIN;
                // Nearly every voice of nearly every block: the matrix moves
                // neither its level nor its place, and it is not fading. Then
                // its level and its place are the same for the whole block,
                // and the loops below read no ramp. (The same arithmetic in
                // the same order as the loops that do: the sound is the same
                // to the last bit. Measured on the appliance, 8 voices: 14.4
                // us a block on main, 14.9 with the ramps read for every voice.)
                // The place of the voice: the part's, and its own (#541).
                const placed = pan_placed or own.pan;
                const place_from = if (own.pan) std.math.clamp(pan_before + own.pan_from, -1.0, 1.0) else pan_before;
                const place_to = if (own.pan) std.math.clamp(pan_mod + own.pan_to, -1.0, 1.0) else pan_mod;
                const own_place = &self.voice_mod.place;
                if (own.pan and stereo_out) voice_mod_mod.VoiceMods.pan_law(place_from, place_to, frames, &own_place[0], &own_place[1], &own_place[2], &own_place[3]);
                const p_ll: *const [BLOCK_SIZE]f32 = if (own.pan) &own_place[0] else pan_ll;
                const p_lr: *const [BLOCK_SIZE]f32 = if (own.pan) &own_place[1] else pan_lr;
                const p_rl: *const [BLOCK_SIZE]f32 = if (own.pan) &own_place[2] else pan_rl;
                const p_rr: *const [BLOCK_SIZE]f32 = if (own.pan) &own_place[3] else pan_rr;
                const plain = !placed and !fading and !level_moves and own.level == null and !self.force_voice_ramps and !mono_beside;
                if (plain and stereo_out) {
                    for (0..frames) |i| {
                        const env_val = env.process_sample();
                        const gain = amp * env_val * level_mod;
                        bus[0][i] += self.filter_buf[i] * gain;
                        bus[1][i] += self.filter_buf_r[i] * gain;
                    }
                } else if (plain) {
                    for (0..frames) |i| {
                        const env_val = env.process_sample();
                        const sample = self.filter_buf[i] * amp * env_val * level_mod;
                        const delayed = hot.prev_output[si];
                        const side = delayed * stereo_spread;
                        hot.prev_output[si] = sample;
                        bus[0][i] += sample * pan_l + side;
                        bus[1][i] += sample * pan_r - side;
                    }
                } else if (stereo_out and !mono_beside) {
                    // WP-182: True stereo unison / WP-186: Stereo noise — L/R separated
                    for (0..frames) |i| {
                        const env_val = env.process_sample();
                        const gain = amp * env_val * voice_ramp[i];
                        const left = self.filter_buf[i] * gain;
                        const right = self.filter_buf_r[i] * gain;
                        if (placed) {
                            bus[0][i] += left * p_ll[i] + right * p_rl[i];
                            bus[1][i] += left * p_lr[i] + right * p_rr[i];
                        } else {
                            bus[0][i] += left;
                            bus[1][i] += right;
                        }
                    }
                } else {
                    // One source at one place: the place the oscillators give
                    // it, moved by the matrix, at equal power. From the place
                    // at the end of the last block to the one at the end of
                    // this one in a straight line.
                    var place_l = pan_l;
                    var place_r = pan_r;
                    var place_step_l: f32 = 0.0;
                    var place_step_r: f32 = 0.0;
                    if (placed) {
                        const size = @sqrt(pan_l * pan_l + pan_r * pan_r);
                        const angle = std.math.atan2(pan_r, pan_l);
                        const from = std.math.clamp(angle + place_from * (std.math.pi / 4.0), 0.0, std.math.pi / 2.0);
                        const to = std.math.clamp(angle + place_to * (std.math.pi / 4.0), 0.0, std.math.pi / 2.0);
                        place_l = size * @cos(from);
                        place_r = size * @sin(from);
                        place_step_l = (size * @cos(to) - place_l) / @as(f32, @floatFromInt(frames));
                        place_step_r = (size * @sin(to) - place_r) / @as(f32, @floatFromInt(frames));
                    }
                    const mono: *const [BLOCK_SIZE]f32 = if (mono_beside) &self.mono_buf else &self.filter_buf;
                    switch (mono_beside) {
                        inline else => |split_too| for (0..frames) |i| {
                            const env_val = env.process_sample();
                            const sample = mono[i] * amp * env_val * voice_ramp[i];
                            const delayed = hot.prev_output[si];
                            const side = delayed * stereo_spread;
                            hot.prev_output[si] = sample;
                            place_l += place_step_l;
                            place_r += place_step_r;
                            bus[0][i] += sample * place_l + side;
                            bus[1][i] += sample * place_r - side;
                            if (split_too) {
                                const gain = amp * env_val * voice_ramp[i];
                                const left = self.filter_buf[i] * gain;
                                const right = self.filter_buf_r[i] * gain;
                                bus[0][i] += if (placed) left * p_ll[i] + right * p_rl[i] else left;
                                bus[1][i] += if (placed) left * p_lr[i] + right * p_rr[i] else right;
                            }
                        },
                    }
                }

                // A fade that has run out ends the voice.
                if (fading and self.choke_pos[voice_idx] >= 1.0) {
                    env.stage = .idle;
                    env.value = 0.0;
                }

                // Sync envelope state back to VoiceHot. A voice that is
                // fading stays marked as on its way out for the voice
                // manager, and one that was let go before its first block
                // keeps that request for the next.
                const let_go_later = self.sound_left[voice_idx] > 0;
                if (let_go_later) self.sound_left[voice_idx] -|= @intCast(@min(frames, BLOCK_SIZE));
                hot.env_stage[si] = if (env.stage == .idle)
                    .idle
                else if (fading)
                    .choke
                else if (let_go_later)
                    .release
                else
                    env.stage;
                hot.env_value[si] = if (fading) env.value * envelope.choke_gain(self.choke_pos[voice_idx]) else env.value;

                // Deactivate voice when envelope reaches idle
                if (env.stage == .idle) {
                    hot.active[si] = false;
                    self.choke_pos[voice_idx] = 0.0;
                }
            }
        }
        self.ladders.flush(ladders_moving, main_bus, frames);
        return active_bus_mask;
    }

    /// One block onto the buses. A note of the arpeggiator inside it ends a
    /// stretch: the stretch after it is made on its own and copied behind
    /// (#537). Without one the block is one stretch, as before.
    fn process_into_buses(self: *Engine, output_buses: *OutputBuses, frames: usize) void {
        // The modulator for the whole block, before any stretch reads it.
        if (self.live_in[0] == null) {
            if (self.live_source[0]) |l| {
                self.live_in[0] = l[self.live_pos..][0..frames];
                if (self.live_source[1]) |r| self.live_in[1] = r[self.live_pos..][0..frames];
                self.live_pos += frames;
            }
        }
        self.audio_in.take(self.live_in[0], self.live_in[1], frames);
        self.live_in = .{ null, null };
        self.input_pitch.run(self, frames);
        self.stretch_pos = 0;
        const first = self.render_stretch(output_buses, frames);
        if (first >= frames) return;
        var idle = self.last_block_idle;
        var pos = first;
        while (pos < frames) {
            self.stretch_pos = pos;
            const len = self.render_stretch(&self.stretch_buses, frames - pos);
            idle = idle and self.last_block_idle;
            for (&output_buses.buses, &self.stretch_buses.buses) |*to, *from| {
                @memcpy(to[0][pos .. pos + len], from[0][0..len]);
                @memcpy(to[1][pos .. pos + len], from[1][0..len]);
            }
            pos += len;
        }
        output_buses.silent_frames = @min(output_buses.silent_frames, first);
        // At rest only if every stretch was.
        self.last_block_idle = idle;
    }

    /// The frames of a block up to the next note of an arpeggiator (all of
    /// them if none comes), onto `output_buses` from its start. Returns how
    /// many it made.
    fn render_stretch(self: *Engine, output_buses: *OutputBuses, frames_asked: usize) usize {
        // Every call of an inline function in this body counts towards the
        // default quota of 1000, and the body is over it.
        @setEvalBranchQuota(4000);

        if (frames_asked == 0) {
            output_buses.clear_n(0);
            return 0;
        }
        // What other threads asked of the learned controllers (#537).
        self.midi_learn.apply_commands();

        // The published parameters of every layer, plus what the host sent
        // on this thread. Layer A's hold what the layers share (master
        // volume, EQ, tempo).
        var snaps: [PART_COUNT]*const param.ParamSnapshot = undefined;
        for (&self.parts, 0..) |*part, p| snaps[p] = self.sync_params(part);
        const master = snaps[0];
        // The tuning: a new one, or a moved root or reference (#535).
        _ = self.tuning.update(&master.values);
        // Before the question whether there is anything to do: between two
        // of its notes the engine may be at rest, and the next note has to
        // come all the same.
        const tempo = self.tempo_now(master);
        if (tempo != self.bpm) {
            self.bpm = tempo;
            // At rest too: a synced LFO runs on at the new tempo. (A tempo
            // from the host is no parameter, so nothing else says so.)
            self.rest_dirty |= REST_MODULATORS;
            self.params_changed = true;
        }
        self.tempo_shown.store(@bitCast(if (self.host_bpm > 0.0) -self.bpm else self.bpm), .release);
        const running = self.layers_running(&snaps);
        // Notes of the arpeggiators and sequencers start in the stretch.
        self.take_note_reads(false);
        // The arpeggiators first: the next note of any of them ends the stretch.
        var frames = frames_asked;
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            self.run_chord_memory(part, snaps[p]);
            frames = @min(frames, self.run_arpeggiator(part, snaps[p], frames_asked));
            frames = @min(frames, step_seq.run(self, part, frames_asked, ARP_JUMP_BEATS));
        }
        // The MSEGs: a shape set since the last stretch, and the tempo and the host's position (#540).
        self.take_mod_shapes();
        self.take_seq_patterns();
        self.voice_mod.set_time(self.bpm, self.host_playing, if (self.host_beat_fresh) self.host_beat else null);
        self.host_beat_fresh = false;
        const beats = @as(f64, @floatFromInt(frames)) * @as(f64, self.bpm) / (60.0 * @as(f64, self.sample_rate));
        if (builtin.is_test) self.test_notes.frame += frames;
        // What a reset left to clear: a piece of it.
        clear_ahead.step(self, frames);
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            if (part.arp_on) part.arp_beat += beats;
            step_seq.advance_time(&part.seq, beats);
            step_seq.hurry_locked(part, &WARP_AMOUNT_PARAMS, self.sample_rate, frames);
            self.run_mod_recorder(part, snaps[p], frames);
            self.take_wavetable(part, snaps[p]);
        }
        if (self.idle_armed and self.allow_idle and !self.voice_manager.any_active()) {
            if (!self.params_changed or self.rest_through_change(&snaps, running)) {
                // At rest nothing sounds: the next note begins where the
                // wavetable controls stand, not on the way there.
                for (&self.parts) |*part| part.had_voice = false;
                // No voice: the grain cloud gets an empty picture (#540).
                if (self.grain_scope.wanted()) self.grain_scope.capture(null);
                self.process_idle(output_buses, frames, running);
                // The silence counts as the live source's pause too.
                for (&self.parts, 0..) |*part, p| {
                    if (runs(running, p) and snaps[p].values[@intFromEnum(param.ParamID.live_source_capture_enable)] > 0.5) part.live_recorder.rest(frames, self.sample_rate);
                }
                return frames;
            }
        }

        // From rest into a note with no block between the two to take up
        // what changed: what glides starts on its value here too.
        if (self.quiet_before and self.params_changed) for (&self.parts) |*part| {
            part.rest_snap_pending = true;
        };

        // Every backend and the plugin come through here. Denormals are
        // switched off for the block and the caller's state is put back.
        const fp_state = denormals.enable();
        defer denormals.restore(fp_state);

        self.idle_armed = false;
        self.last_block_idle = false;
        self.params_changed = false;
        self.rest_dirty = 0;
        output_buses.clear_n(frames);
        output_buses.silent_frames = 0;

        // What the layers share and move once a block.
        self.glide_wheels(frames);
        self.set_drift(&snaps, running);
        self.drift.advance(frames);
        // The voices' own: the channel's pressure glides (#541).
        self.voice_mod.begin(frames, self.last_aftertouch);

        // While a capture for the scopes runs, the voice of the newest note:
        // chosen here, so the voices' loop only compares an index (#540).
        self.scope_voice = if (self.osc_scope.begin_block(frames)) self.newest_voice() else NO_SCOPE_VOICE;
        // Every layer that runs: its block, and its voices onto its bus.
        // Layer A on the main output works on the stereo master itself; the
        // others, and a layer on an output of its own, on a bus of their
        // own, which their chain works on before they join their output.
        var outputs: [PART_COUNT]usize = [_]usize{0} ** PART_COUNT;
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            const pb = &part.part_block;
            self.make_part_block(part, snaps[p], frames, pb);
            outputs[p] = self.layer_output_of(snaps[p]);
            const own_bus = p != 0 or outputs[p] != 0;
            const main_bus = if (own_bus) &part.bus else &output_buses.buses[0];
            if (own_bus) {
                @memset(part.bus[0][0..frames], 0.0);
                @memset(part.bus[1][0..frames], 0.0);
            }
            const mask = self.run_voices(part, pb, main_bus, frames);
            part.voice_on_bus = (mask & 1) != 0;
            for (&self.mseg_shown[p], 0..) |*shown, k| shown.store(@bitCast(self.voice_mod.shown_phase(p, k)), .release);
            self.seq_shown[p].store(part.seq.shown(), .release);
        }
        self.voice_mod.advance(frames);
        self.osc_scope.end_block();
        if (self.grain_scope.wanted()) self.grain_scope.capture_from(self);
        // What the master takes from layer A's block. (Through a pointer:
        // `self.parts[0].field` would copy the whole part onto the stack.)
        const first = &self.parts[0].part_block;
        const master_vol = first.master_vol;

        // The master volume moves to where it is set without a step: down
        // within a few milliseconds, up a little slower. The voices are not
        // turned down by their number any more (see VOICE_GAIN); what a
        // chord gets over full scale is the output stage's.
        //
        // It is the last gain of the stereo master, behind the effects and
        // the EQ. It stood in front of the distortion: turning the volume
        // down took the distortion away, and a reverb tail did not follow
        // the volume once the notes had ended. A layer on an output of its
        // own gets it where it joins that output.
        self.gain_glide.target = if (master_vol == master_vol) std.math.clamp(master_vol, 0.0, MASTER_VOLUME_MAX) else 1.0;
        if (self.quiet_before) self.gain_glide.put(self.gain_glide.target);
        const gain_alpha = if (self.gain_glide.target < self.gain_glide.now()) self.gain_down_alpha else self.gain_up_alpha;
        var gains: [BLOCK_SIZE]f32 = undefined;
        for (gains[0..frames]) |*g| g.* = self.gain_glide.next(gain_alpha);

        // Each layer's chain on its bus, then its level and its place. Layer
        // A on the main output works on the stereo master itself; the others
        // join their output after.
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            const bus = if (p != 0 or outputs[p] != 0) &part.bus else &output_buses.buses[0];
            const left = bus[0][0..frames];
            const right = bus[1][0..frames];
            if (part.voice_on_bus) {
                for (left, right) |*l, *r| {
                    l.* *= FX_REFERENCE_GAIN;
                    r.* *= FX_REFERENCE_GAIN;
                }
            }
            // The engine rests from the block the last voice ends in: it is not told of the silence.
            if (part.quiet_before) part.driven_offset.heard = false;
            part.driven_offset.run(snaps[p], left, right, part.voice_on_bus, self.sample_rate);
            self.run_part_chain(part, snaps[p], left, right);
            follow_part(part, left, right);
            if (part.part_block.live_source_capture_enabled) capture_live_source(part, self.sample_rate, left, right);
            self.place_part(part, snaps[p], left, right);
            if (p != 0) part.rings = @max(block_peak(left), block_peak(right)) > FX_NOTHING;
            if (outputs[p] != 0) {
                // An output of its own: at the level it has in the main mix,
                // the master volume with it; the master EQ and the output
                // stage are the main output's. The host mixes the rest.
                const out = &output_buses.buses[outputs[p]];
                for (out[0][0..frames], out[1][0..frames], left, right, gains[0..frames]) |*ol, *or_, l, r, g| {
                    ol.* += l * (g * VOICE_GAIN);
                    or_.* += r * (g * VOICE_GAIN);
                }
            } else if (p != 0) {
                for (output_buses.buses[0][0][0..frames], output_buses.buses[0][1][0..frames], left, right) |*ml, *mr, l, r| {
                    ml.* += l;
                    mr.* += r;
                }
            }
        }

        // Master EQ — on bus 0 (stereo master) after gain, before the output stage.
        master_eq.run(self, master, output_buses.buses[0][0][0..frames], output_buses.buses[0][1][0..frames]);

        // The master volume, and the way back from the level of the FX
        // chain to the level of the voices. Always: a tail of the delay or
        // the reverb follows the volume too.
        for (0..frames) |i| {
            const out_gain = gains[i] * VOICE_GAIN;
            output_buses.buses[0][0][i] *= out_gain;
            output_buses.buses[0][1][i] *= out_gain;
        }

        // At rest from the next block on? Nothing sounds, no effect of a
        // layer holds a tail (delay and reverb only run while their mix is
        // up, the chorus has faded out), the EQ is flat and nothing listens
        // to the output.
        var chains_rest = true;
        var follower_used = false;
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            chains_rest = chains_rest and part.chain_rests and !part.driven_offset.awake;
            follower_used = follower_used or (part.mod_sources_used & MOD_SOURCE_ENV_FOLLOW_BIT) != 0;
        }
        self.idle_armed = !self.voice_manager.any_active() and chains_rest and
            master_eq.is_flat(self) and !follower_used;
        for (&self.parts, 0..) |*part, p| {
            if (!runs(running, p)) continue;
            if (self.idle_armed) {
                // The filter smoothers stop where they were heading: the
                // next note starts on the values the parameters say.
                part.cutoff_smoother.current = part.cutoff_smoother.target;
                part.reso_smoother.current = part.reso_smoother.target;
                part.drive_smoother.current = part.drive_smoother.target;
                part.morph_smoother.current = part.morph_smoother.target;
                part.f2_cutoff_smoother.current = part.f2_cutoff_smoother.target;
                part.f2_reso_smoother.current = part.f2_reso_smoother.target;
                part.f2_drive_smoother.current = part.f2_drive_smoother.target;
                inline for (0..voice.OSC_COUNT) |osc_idx| {
                    inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| part.warp_smoothers[osc_idx][slot_idx].current = part.warp_smoothers[osc_idx][slot_idx].target;
                }
                part.filter_mix = part.part_block.fmix_target;
                part.stereo_width = part.width_target;
            }
        }
        self.quiet_before = self.idle_armed;
        // A layer that did not run comes in on a quiet bus.
        for (&self.parts, 0..) |*part, p| part.quiet_before = self.idle_armed or !runs(running, p);
        return frames;
    }

    /// One bit a layer.
    inline fn runs(running: u8, part: usize) bool {
        return running & (@as(u8, 1) << @intCast(part)) != 0;
    }

    /// The layers that run this block: A always (the master works on its
    /// bus), the others while they are on, have a voice, or their chain
    /// still gives something. A layer that is switched off takes no new
    /// notes and lets what it plays ring out.
    fn layers_running(self: *Engine, snaps: *const [PART_COUNT]*const param.ParamSnapshot) u8 {
        const sounding = self.voice_manager.layers_active();
        var running: u8 = 0;
        for (&self.parts, 0..) |*part, p| {
            const on = self.switch_layer(part, snaps[p]);
            const bit = @as(u8, 1) << @intCast(p);
            const go = p == 0 or on or sounding & bit != 0 or part.rings or part.fx_switch != .none;
            if (!go) continue;
            running |= bit;
            // Back after a pause: what glides starts on its value, and
            // nothing is left of the offset it had when it stopped (a layer
            // at level 0 is not waited for).
            if (!part.ran) {
                part.rest_snap_pending = true;
                part.driven_offset = .{};
            }
        }
        for (&self.parts, 0..) |*part, p| {
            part.ran = runs(running, p);
            // The recorder of a layer that does not run stands still: shown
            // as resting, not at the place it last had (WP-499).
            if (!part.ran) self.rec_phase_of(p).store(@bitCast(@as(f32, -1.0)), .release);
        }
        return running;
    }

    /// A layer on or off, as its switch says. Returns whether it is on.
    fn switch_layer(self: *Engine, part: *Part, snap: *const param.ParamSnapshot) bool {
        const on = snap.values[@intFromEnum(param.ParamID.layer_on)] >= 0.5;
        if (part.was_on and !on) self.let_go_of_layer(part);
        part.was_on = on;
        return on;
    }

    /// A layer switched off: its keys are let go, in its chord memory, its
    /// arpeggiator and its voices, which go into their release.
    fn let_go_of_layer(self: *Engine, part: *Part) void {
        part.chord_asked = [_]u8{0} ** 128;
        part.chord_started_count = [_]u8{0} ** 128;
        while (part.arp.note_count > 0) part.arp.note_off(part.arp.held_notes[0]);
        const bit = @as(u8, 1) << @intCast(part.index);
        for (&self.key_layers) |*layers| layers.* &= ~bit;
        self.mono[part.index].forget();
        self.voice_mod.part_keys(part.index, false);
        part.seq.keys.clear();
        self.voice_manager.all_notes_off_in(@intCast(part.index));
    }

    /// The wheels glide, once a block for every layer: at rest they add
    /// nothing, like a macro.
    fn glide_wheels(self: *Engine, frames: usize) void {
        const wheel_coeff: f32 = 1.0 - @exp(-@as(f32, @floatFromInt(frames)) / (WHEEL_GLIDE_S * self.sample_rate));
        self.mod_wheel_now += (self.mod_wheel - self.mod_wheel_now) * wheel_coeff;
        if (@abs(self.mod_wheel - self.mod_wheel_now) < 1e-6) self.mod_wheel_now = self.mod_wheel;
        self.pitch_bend_now += (self.pitch_bend - self.pitch_bend_now) * wheel_coeff;
        if (@abs(self.pitch_bend - self.pitch_bend_now) < 1e-6) self.pitch_bend_now = self.pitch_bend;
    }

    /// Each voice has its own slow walk; how far it goes is its layer's
    /// (drift_amount). The walk steps while any layer that runs drifts.
    fn set_drift(self: *Engine, snaps: *const [PART_COUNT]*const param.ParamSnapshot, running: u8) void {
        var most: f32 = 0.0;
        for (snaps, 0..) |snap, p| {
            if (!runs(running, p)) continue;
            most = @max(most, std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.drift_amount)])), 0.0, 1.0));
        }
        self.drift.set_intensity(most);
    }

    /// The chain of effects of a layer on its bus, in the order its
    /// parameter fx_order names (see take_fx_order). Each is out of the
    /// signal and at rest while its mix is zero, wherever it stands.
    fn run_part_chain(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, fx_left: []f32, fx_right: []f32) void {
        const frames = fx_left.len;
        const quality_tier = part.part_block.quality_tier;
        if (!part.fx_made) self.make_fx(part);
        take_fx_order(part, snap);
        const switching = part.fx_switch != .none;
        var into_those_that_remember: [BLOCK_SIZE]f32 = undefined;
        var out_of_last: [BLOCK_SIZE]f32 = undefined;
        if (switching) self.fx_switch_curves(part, into_those_that_remember[0..frames], out_of_last[0..frames]);
        var voc_mix: f32 = 0.0;
        var dist_mix: f32 = 0.0;
        var fmt_mix: f32 = 0.0;
        var pha_mix: f32 = 0.0;
        var cho_mix: f32 = 0.0;
        var dly_mix: f32 = 0.0;
        var rev_mix: f32 = 0.0;
        var width_target: f32 = part.stereo_width;
        const voice_on_the_bus = part.voice_on_bus;
        for (part.fx_order) |effect| {
            // The vocoder takes the fade only while it is in the signal: at
            // rest it passes the sound untouched, and a second fade there
            // would fade what reaches the next one twice.
            const remembers = effect == .formant or effect == .chorus or effect == .delay or effect == .reverb or
                (effect == .vocoder and part.vocoder.awake);
            if (switching and remembers) {
                for (fx_left, fx_right, into_those_that_remember[0..frames]) |*l, *r, gain| {
                    l.* *= gain;
                    r.* *= gain;
                }
            }
            switch (effect) {
                // Whether anything reaches the distortion: a voice on the
                // bus, or what the effects in front of it still give (the
                // tail of a room, an echo). While the order was fixed it
                // stood first and only a voice could reach it.
                .distortion => dist_mix = self.fx_run_distortion(part, snap, fx_left, fx_right, voice_on_the_bus or
                    @max(block_peak(fx_left), block_peak(fx_right)) > FX_NOTHING, quality_tier),
                // The modulator's part of the block this stretch is (WP-451).
                .vocoder => {
                    part.vocoder.quiet_before = part.quiet_before;
                    voc_mix = part.vocoder.run(&snap.values, fx_left, fx_right, if (self.modulator()) |m| m[self.stretch_pos..][0..fx_left.len] else null);
                },
                .formant => fmt_mix = self.fx_run_formant(part, snap, fx_left, fx_right),
                .phaser => pha_mix = self.fx_run_phaser(part, snap, fx_left, fx_right),
                .chorus => cho_mix = self.fx_run_chorus(part, snap, fx_left, fx_right),
                .delay => dly_mix = self.fx_run_delay(part, snap, fx_left, fx_right),
                .reverb => rev_mix = self.fx_run_reverb(part, snap, fx_left, fx_right),
                .width => width_target = self.fx_run_width(part, snap, fx_left, fx_right),
            }
        }
        if (switching) {
            for (fx_left, fx_right, out_of_last[0..frames]) |*l, *r, gain| {
                l.* *= gain;
                r.* *= gain;
            }
        }
        part.width_target = width_target;
        fx_motion.after_chain(part, voice_on_the_bus, self.sample_rate);
        part.chain_rests = dist_mix == 0.0 and dly_mix == 0.0 and rev_mix == 0.0 and
            part.fx_distortion.resting and part.delay_resting and part.reverb_resting and
            cho_mix == 0.0 and part.chorus_resting and
            pha_mix == 0.0 and part.phaser_resting and
            fmt_mix == 0.0 and part.formant_resting and
            voc_mix == 0.0 and !part.vocoder.awake and
            part.fx_switch == .none;
    }

    /// The envelope follower of a layer hears it behind its effects, at the
    /// level of the FX chain. (It heard the output of `process` behind the
    /// output stage: the volume changed what it sent to the matrix, and with
    /// separate outputs, `process_multi`, it heard nothing. Until WP-499 it
    /// heard the stereo master behind the EQ.)
    fn follow_part(part: *Part, left: []const f32, right: []const f32) void {
        if (part.mod_sources_used & MOD_SOURCE_ENV_FOLLOW_BIT != 0) {
            var env_input: [BLOCK_SIZE]f32 = undefined;
            var env_output: [BLOCK_SIZE]f32 = undefined;
            const frames = left.len;
            for (0..frames) |i| env_input[i] = (left[i] + right[i]) * 0.5;
            part.env_follower.process_block(env_input[0..frames], env_output[0..frames]);
            const followed = env_output[frames - 1];
            part.env_follow_value = if (followed == followed) std.math.clamp(followed, 0.0, 1.0) else 0.0;
        } else {
            // Starts from rest when a slot begins to use it.
            part.env_follower.reset();
            part.env_follow_value = 0.0;
        }
    }

    /// The level and the place of a layer, behind its chain (WP-499). The
    /// place (master_pan of the layer) is a balance: unity on both channels
    /// at centre, the opposite channel fades out with an equal-power curve.
    /// It was the pan of the stereo master, behind the EQ and the volume.
    fn place_part(self: *Engine, part: *Part, snap: *const param.ParamSnapshot, left: []f32, right: []f32) void {
        const frames = left.len;
        const asked_level: f32 = @floatCast(snap.values[@intFromEnum(param.ParamID.layer_level)]);
        part.level_glide.target = if (asked_level == asked_level) std.math.clamp(asked_level, 0.0, LAYER_LEVEL_MAX) else 1.0;
        if (part.quiet_before) part.level_glide.put(part.level_glide.target);
        if (part.level_glide.target != 1.0 or part.level_glide.active_off(1.0)) {
            const alpha = if (part.level_glide.target < part.level_glide.now()) self.gain_down_alpha else self.gain_up_alpha;
            for (left, right) |*l, *r| {
                const level = part.level_glide.next(alpha);
                l.* *= level;
                r.* *= level;
            }
        }

        const pan: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.master_pan)])), -1.0, 1.0);
        const balance_target_l = @cos(@max(0.0, pan) * (std.math.pi / 2.0));
        const balance_target_r = @cos(@max(0.0, -pan) * (std.math.pi / 2.0));
        if (part.rest_snap_pending) {
            part.balance_l = balance_target_l;
            part.balance_r = balance_target_r;
            part.rest_snap_pending = false;
        }
        if (balance_target_l != part.balance_l or balance_target_r != part.balance_r or
            balance_target_l != 1.0 or balance_target_r != 1.0)
        {
            // Linear ramp over the block avoids zipper noise on pan moves.
            const inv_frames = 1.0 / @as(f32, @floatFromInt(frames));
            const step_l = (balance_target_l - part.balance_l) * inv_frames;
            const step_r = (balance_target_r - part.balance_r) * inv_frames;
            var gain_l = part.balance_l;
            var gain_r = part.balance_r;
            for (left, right) |*l, *r| {
                gain_l += step_l;
                gain_r += step_r;
                l.* *= gain_l;
                r.* *= gain_r;
            }
            part.balance_l = balance_target_l;
            part.balance_r = balance_target_r;
        }
    }

    pub fn process_multi(self: *Engine, output_buses: *OutputBuses, n_frames: u32) void {
        @setFloatMode(.optimized);

        const frames: usize = @min(@as(usize, n_frames), BLOCK_SIZE);
        self.process_into_buses(output_buses, frames);
        // What came on the audio thread (automation, learned controllers),
        // to where the UI and the host read it.
        if (self.publish_each_block) self.publish_params();
        // Through a pointer: read as `self.parts[0].…`, a debug build copies
        // the whole part to the stack first.
        const master = &self.parts[0].params_local;
        const stage_wanted = master.values[@intFromEnum(param.ParamID.output_stage)] >= 0.5;
        // The EQ's lines first: the buses' signal as it stood beside the main
        // one before the EQ (the stage's lines come after, as its own does).
        master_eq.pass_bus_lines(self, output_buses, frames, self.last_block_idle);
        if (self.last_block_idle) {
            // At rest the buses are silent: nothing to check or bound. What
            // is still in the lines of the output stage comes out.
            if (stage_wanted) {
                const fp_state = denormals.enable();
                defer denormals.restore(fp_state);
                self.output_stage.idle(output_buses.buses[0][0][0..frames], output_buses.buses[0][1][0..frames], self.sample_rate);
                self.pass_bus_lines(output_buses, frames, true);
            } else {
                self.output_stage.clear();
                self.clear_bus_lines();
            }
            return;
        }
        if (builtin.is_test) {
            if (self.test_nan_into_bus) |bus| output_buses.buses[bus][1][frames / 2] = std.math.nan(f32);
        }
        // No NaN or infinity reaches the host (#526): in its mix bus one
        // would spoil every sum after it. Every bus, as the host may take
        // any of them.
        var nan_count: u32 = 0;
        for (&output_buses.buses) |*bus| {
            for (bus) |*channel| nan_count += sanitize_samples(channel[0..frames]);
        }
        self.report_nan(nan_count);
        // The output stage only if the host's user wants it (#526): in a
        // floating point mix bus a level above full scale is no fault, and
        // the stage would change the sound above -1 dBFS. On the main bus,
        // the one the layers share.
        if (stage_wanted) {
            // Within flush-to-zero as the block was (#537, H7): a limiter
            // that lets go decays towards zero through denormals.
            const fp_state = denormals.enable();
            defer denormals.restore(fp_state);
            self.output_stage.process(output_buses.buses[0][0][0..frames], output_buses.buses[0][1][0..frames], self.sample_rate);
            // The stage is behind its input by its line; the other buses
            // go through one each and stay in step with the main one.
            self.pass_bus_lines(output_buses, frames, false);
        } else {
            self.output_stage.clear();
            self.clear_bus_lines();
        }
    }

    /// How far the output is behind what the engine computes, in samples:
    /// the line of the output stage where it is in the signal, and the
    /// master EQ's where it is Analog below 80 kHz (#483). The
    /// standalone engine always has it; a plugin reports this to its host.
    pub fn output_latency(self: *const Engine) u32 {
        const master = &self.parts[0].params_local;
        const wanted = master.values[@intFromEnum(param.ParamID.output_stage)] >= 0.5;
        return (if (wanted) output_stage_mod.LATENCY else 0) + master_eq.latency(self);
    }

    /// The buses beside the main one through their lines. `only_what_is_left`:
    /// the buses are silent, and a line that is empty is left alone.
    fn pass_bus_lines(self: *Engine, output_buses: *OutputBuses, frames: usize, only_what_is_left: bool) void {
        for (self.bus_lines[0 .. self.outputs_in_use - 1], output_buses.buses[1..self.outputs_in_use]) |*line, *bus| {
            if (only_what_is_left and line.silent()) continue;
            line.pass(bus[0][0..frames], bus[1][0..frames]);
        }
        self.bus_lines_hold = true;
    }

    pub const EqLine = output_stage_mod.DelayLine(eq_mod.LATENCY);

    /// What only Analog uses: its EQ and, while it is late, the other
    /// buses' lines of the same latency (so that they stay in step).
    pub const EqFar = struct {
        eq: eq_mod.EQ,
        bus_lines: [OUTPUT_BUS_COUNT - 1]EqLine,
        bus_lines_hold: bool,
    };

    fn clear_bus_lines(self: *Engine) void {
        if (!self.bus_lines_hold) return;
        self.bus_lines = [_]output_stage_mod.Line{.{}} ** (OUTPUT_BUS_COUNT - 1);
        self.bus_lines_hold = false;
    }

    /// Non-finite samples to silence; returns how many there were. Eight
    /// at a time and without a branch: it runs over every bus of every block.
    pub fn sanitize_samples(samples: []f32) u32 {
        const lanes = 8;
        const V = @Vector(lanes, f32);
        const inf: V = @splat(std.math.inf(f32));
        const zero: V = @splat(0.0);
        var count: u32 = 0;
        var i: usize = 0;
        while (i + lanes <= samples.len) : (i += lanes) {
            const v: V = samples[i..][0..lanes].*;
            // False for NaN (no comparison holds) and for either infinity.
            const finite = @abs(v) < inf;
            samples[i..][0..lanes].* = @select(f32, finite, v, zero);
            count += lanes - @as(u32, @popCount(@as(u8, @bitCast(finite))));
        }
        for (samples[i..]) |*x| {
            if (!std.math.isFinite(x.*)) {
                x.* = 0.0;
                count += 1;
            }
        }
        return count;
    }

    fn report_nan(self: *Engine, count: u32) void {
        if (count == 0) return;
        if (self.error_queue) |eq| eq.push(.{ .code = .nan_detected, .detail = @intCast(@min(count, std.math.maxInt(u16))) });
    }

    /// Whether a host may stop calling until its next event
    /// (CLAP_PROCESS_SLEEP): at rest, and nothing that goes on by itself,
    /// an arpeggiator with keys or a gesture of the mod recorder (#537).
    pub fn may_sleep(self: *const Engine) bool {
        if (!self.last_block_idle) return false;
        // What is still in the line of the output stage has yet to come out.
        if (!self.output_stage.resting or !self.output_stage.silent()) return false;
        for (&self.parts) |*part| {
            if (part.arp.note_count > 0 or part.recorder.playing) return false;
        }
        return true;
    }

    /// Every voice ends now, without its release and without a fade.
    fn cut_every_voice(self: *Engine) void {
        for (&self.voice_pool.hot, 0..) |*hot, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si]) continue;
                const voice_idx: usize = ci * voice.CHUNK_SIZE + si;
                self.choke_pos[voice_idx] = 0.0;
                self.sound_left[voice_idx] = 0;
                self.envelopes[voice_idx].stage = .idle;
                self.envelopes[voice_idx].value = 0.0;
                hot.env_stage[si] = .idle;
                hot.env_value[si] = 0.0;
                hot.active[si] = false;
            }
        }
    }

    /// The host's reset (CLAP `reset`, on the audio thread): nothing sounds
    /// and nothing rings on. Every key let go, the voices cut, the effects
    /// and the output stage emptied. The parameters, the scenes and the
    /// learned controllers stay. It did nothing (#537).
    pub fn reset_processing(self: *Engine) void {
        // All sound off: the keys of every layer let go. Then every voice
        // ends at once: all sound off fades them out over a few
        // milliseconds, and that fade went into the effects emptied below
        // and rang on there (a delay with feedback for seconds).
        self.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
        self.cut_every_voice();
        self.sustain_down = false;
        self.sustained = [_]bool{false} ** 128;
        for (&self.parts) |*part| {
            part.quiet_before = true;
            part.arp.reset();
            part.chorus = chorus_mod.Chorus.init(.chorus);
            part.phaser = fx_phaser_mod.Phaser.init();
            part.formant = fx_formant_mod.Formant.init();
            part.vocoder.halt();
            part.fx_distortion = .{};
            part.phaser_resting = true;
            part.formant_resting = true;
        }
        // What moves by itself or is drawn by chance starts again as well, and
        // delay and reverb are emptied: the LFOs, the drift, the phases of the
        // voices, the draws of the notes, the material the output recorded. A
        // song rendered twice is the same (plugin.h: reset is a full one).
        self.handle_midi_event(&[_]u8{MIDI_SYSTEM_RESET});
        self.eq_far.eq.reset();
        self.eq_l.reset();
        self.eq_r.reset();
        self.eq_far.bus_lines = [_]EqLine{.{}} ** (OUTPUT_BUS_COUNT - 1);
        self.eq_far.bus_lines_hold = false;
        self.output_stage = .{};
        // As at the start: nothing sounds that a jump could be heard in, so
        // the next block puts what glides on its value. A song played again
        // swept the filter and the levels from where the last take had left
        // them, and faded the delay and the reverb in.
        self.quiet_before = true;
        self.params_changed = true;
        self.rest_dirty = REST_ALL;
    }

    /// Process one audio block. ZERO heap, no locks, no I/O.
    pub fn process(self: *Engine, out_l: []f32, out_r: []f32, n_frames: u32) void {
        @setFloatMode(.optimized);

        const frames: usize = @min(@min(@as(usize, n_frames), out_l.len), @min(out_r.len, BLOCK_SIZE));
        self.process_into_buses(&self.output_buses, frames);
        if (self.publish_each_block) self.publish_params();
        if (self.last_block_idle and frames > 0) {
            // At rest: silence, and nothing to bound, check or follow. What
            // is still in the line of the output stage comes out.
            @memset(out_l, 0.0);
            @memset(out_r, 0.0);
            const fp_state = denormals.enable();
            defer denormals.restore(fp_state);
            self.output_stage.idle(out_l[0..frames], out_r[0..frames], self.sample_rate);
            return;
        }
        @memcpy(out_l[0..frames], self.output_buses.buses[0][0][0..frames]);
        @memcpy(out_r[0..frames], self.output_buses.buses[0][1][0..frames]);
        if (builtin.is_test) {
            if (self.test_nan_into_stereo and frames >= 2) {
                out_l[0] = std.math.nan(f32);
                out_r[0] = std.math.nan(f32);
                out_l[1] = std.math.inf(f32);
                out_r[1] = -std.math.inf(f32);
            }
        }
        // NaN/Inf guard (WP-091): replace non-finite values with silence.
        // Before the output stage: it has a memory and would keep them.
        self.report_nan(sanitize_samples(out_l[0..frames]) + sanitize_samples(out_r[0..frames]));
        // The bound of the output: nothing below 0.9 is touched, what is
        // above is saturated without folding back and limited.
        {
            // Within flush-to-zero as the block was (#537, H7).
            const fp_state = denormals.enable();
            defer denormals.restore(fp_state);
            self.output_stage.process(out_l[0..frames], out_r[0..frames], self.sample_rate);
        }
        if (out_l.len > frames) @memset(out_l[frames..], 0.0);
        if (out_r.len > frames) @memset(out_r[frames..], 0.0);
    }
};

/// The four key frames of the factory wavetable: sine, saw, square and
/// triangle, each with every partial below half the frame length (WP-185:
/// band-limited, the raw formulas have edges that fold back).
fn factory_wt_keys() [4]optimal_transport.Partials {
    const half = optimal_transport.HALF;
    var sine = [_]f32{0.0} ** half;
    var saw = [_]f32{0.0} ** half;
    var square = [_]f32{0.0} ** half;
    var triangle = [_]f32{0.0} ** half;
    sine[1] = 1.0;
    for (1..half) |k| {
        const kf: f32 = @floatFromInt(k);
        // Saw: -2 / (pi k) on every partial.
        saw[k] = -2.0 / (std.math.pi * kf);
        if (k % 2 == 1) {
            // Square: 4 / (pi k) on the odd partials.
            square[k] = 4.0 / (std.math.pi * kf);
            // Triangle: 8 / (pi k)^2 on the odd partials, the sign alternating.
            const sign: f32 = if ((k / 2) % 2 == 0) 1.0 else -1.0;
            triangle[k] = 8.0 / (std.math.pi * std.math.pi * kf * kf) * sign;
        }
    }
    return .{
        optimal_transport.Partials.of_sine_series(&sine),
        optimal_transport.Partials.of_sine_series(&saw),
        optimal_transport.Partials.of_sine_series(&square),
        optimal_transport.Partials.of_sine_series(&triangle),
    };
}

/// Wavetables that every engine only reads exist once per process, built by
/// the first engine that asks. Each is 20 MB of address space, of which the
/// frames in use are resident.
pub const shared_wavetables = struct {
    var factory_once = std.once(build_factory);
    var factory_table: ?*wavetable_mod.WavetableEngine = null;
    var empty_once = std.once(build_empty);
    var empty_table: ?*wavetable_mod.WavetableEngine = null;

    fn build_factory() void {
        const wt = zero_pages.create(wavetable_mod.WavetableEngine) catch return;
        // The key frames laid on one another, with the frames of the way
        // between them: the table can be read from key frame to key frame
        // or along the way (ParamID.wt_morph).
        const keys = factory_wt_keys();
        optimal_transport.fill_wavetable(wt, &keys);
        factory_table = wt;
    }

    fn build_empty() void {
        empty_table = zero_pages.create(wavetable_mod.WavetableEngine) catch null;
    }

    /// Sine, saw, square and triangle, the ways between them and their mip maps.
    pub fn factory() error{OutOfMemory}!*const wavetable_mod.WavetableEngine {
        factory_once.call();
        return factory_table orelse error.OutOfMemory;
    }

    /// No frames: a wavetable oscillator is silent. The engine of the unit tests.
    pub fn empty() error{OutOfMemory}!*const wavetable_mod.WavetableEngine {
        empty_once.call();
        return empty_table orelse error.OutOfMemory;
    }
};

fn init_filter_smoothers(part: *Part, sample_rate: f32) void {
    // Before the audio thread runs: the part's copy of its layer's state.
    const snap = &part.params_local;
    const cutoff_hz = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_cutoff)])), 20.0, 20000.0);
    const reso: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_resonance)])), 0.0, 1.0);
    const drive: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_drive)])), 0.0, 1.0);
    const morph: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter_morph)])), 0.0, 1.0);
    // Cutoff glides in log-frequency space so low-end sweeps do not jump by huge ratios.
    part.cutoff_smoother = param_smooth_mod.ParamSmoother.init(std.math.log2(cutoff_hz), 48.0, sample_rate);
    part.reso_smoother = param_smooth_mod.ParamSmoother.init(reso, 56.0, sample_rate);
    part.drive_smoother = param_smooth_mod.ParamSmoother.init(drive, 20.0, sample_rate);
    part.morph_smoother = param_smooth_mod.ParamSmoother.init(morph, 28.0, sample_rate);
    inline for (0..voice.OSC_COUNT) |osc_idx| {
        inline for (0..voice.WARP_SLOT_COUNT) |slot_idx| {
            const amount: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(WARP_AMOUNT_PARAMS[osc_idx][slot_idx])])), 0.0, 1.0);
            part.warp_smoothers[osc_idx][slot_idx] = param_smooth_mod.ParamSmoother.init(amount, 20.0, sample_rate);
        }
    }
    const f2_cutoff_hz = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_cutoff)])), 20.0, 20000.0);
    const f2_reso: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_resonance)])), 0.0, 1.0);
    const f2_drive: f32 = std.math.clamp(@as(f32, @floatCast(snap.values[@intFromEnum(param.ParamID.filter2_drive)])), 0.0, 1.0);
    part.f2_cutoff_smoother = param_smooth_mod.ParamSmoother.init(std.math.log2(f2_cutoff_hz), 48.0, sample_rate);
    part.f2_reso_smoother = param_smooth_mod.ParamSmoother.init(f2_reso, 56.0, sample_rate);
    part.f2_drive_smoother = param_smooth_mod.ParamSmoother.init(f2_drive, 20.0, sample_rate);
}

/// Filter 2 (an SVF) over one channel, sample by sample with its smoothed
/// coefficients, its drive in front of it as filter 1 has it
/// (FilterDrive). It was a tanh with up to four times the gain in the loop,
/// whose coefficients were solved for a gain of 1: it whistled by itself and
/// stood up to an octave over its cutoff. `in` and `out` may be the
/// same buffer.
pub fn run_filter2(in: []const f32, out: []f32, state: *[4]f64, coeffs: []const filter.SvfCoeffs, drive: []const f32, mode: filter.Mode) void {
    const last = drive[drive.len - 1];
    if (drive[0] <= FilterDrive.REST and last <= FilterDrive.REST) {
        for (in, out, coeffs) |x, *y, c| y.* = filter.process_sample(x, &state[0], &state[1], c, mode);
        return;
    }
    const from = FilterDrive.at(drive[0], .svf);
    const to = FilterDrive.at(last, .svf);
    const per_frame = 1.0 / @as(f32, @floatFromInt(drive.len));
    const gain_step = (to.gain - from.gain) * per_frame;
    const back_step = (to.back - from.back) * per_frame;
    var gain = from.gain;
    var back = from.back;
    for (in, out, coeffs) |x, *y, c| {
        gain += gain_step;
        back += back_step;
        y.* = filter.process_sample(FilterDrive.into(x, gain), &state[0], &state[1], c, mode) * back;
    }
}

/// The diode, K35 or Sallen-Key of one channel of a voice (#529): the cutoff
/// (with the key tracking of the voice) and the resonance of each sample
/// while they move, one value for the block while they rest. They took the
/// value at the end of the block, the diode without key tracking: a sweep
/// moved in steps of a block.
/// What filter 1 of a voice reads beside its signal, for run_filter_channel.
/// The drive of the filter section. It reached two of the eight types (the
/// SVF, inside its loop, see run_filter2; and the loop of the comb), and
/// with ladder, diode, K35 and Sallen-Key the control did nothing at all
/// (measured with the filter-core suite,
/// 2026-11-25). Now, for every type: the sound goes into the filter hotter,
/// by up to 18 dB at the top of the control, through a soft clip that keeps
/// it within full scale; the filter's own saturation meets a hotter sound,
/// as a mixer overdriven into a filter does. What comes out is turned down
/// by as much as the sound got louder on the way in, so the drive changes
/// the colour and not the level: by the mean of what a sine and what a saw
/// at full level gain (the two ends of what an oscillator gives; at full
/// drive they are 1.5 dB apart, so either stays within 0.75 dB).
pub const FilterDrive = struct {
    /// Up to here the control is at rest and the sound passes untouched. The
    /// clip changes a full sound by less than 90 dB under it there: the first
    /// move of the knob is no step. (It was one of 61 dB at a thousandth.)
    pub const REST: f32 = 1e-5;
    /// 2 to the power of this at the top of the control: 8, 18 dB.
    pub const TOP_LOG2: f32 = 3.0;

    /// The gain going in.
    gain: f32,
    /// The gain coming out.
    back: f32,

    /// What a type's own saturation takes from the hotter sound on top, in
    /// dB at the top of the control, made up in proportion to the control.
    /// Measured with the filter-core suite (a sine and a saw at 220 Hz, a
    /// cutoff of 4 kHz, a resonance of 0.2) as what centres the two; at
    /// other settings a type's own saturation takes more or less.
    fn own_loss_db(algo: voice.FilterAlgorithm) f32 {
        return switch (algo) {
            // With the core's room at the drive's rest (headroom) measured
            // again (2026-11-26) as what centres a sine and a saw.
            .diode => 0.26,
            .k35 => 1.91,
            // Next to nothing to make up: what it took was the corner at its output.
            .sallen_key => -0.06,
            .comb => 0.17,
            .svf, .ladder, .formant, .phaser => 0.0,
        };
    }

    pub fn at(drive_set: f32, algo: voice.FilterAlgorithm) FilterDrive {
        const drive = std.math.clamp(drive_set, 0.0, 1.0);
        const gain = @exp2(TOP_LOG2 * drive);
        // The mean square of into(x) for x spread evenly over -1 to 1 (a
        // saw): (g² / k²) (1 - atan(k) / k) with k² = g² - 1; near k = 0
        // by its series, g² (1/3 - k²/5). It was 1/3 before the clip.
        const k2 = gain * gain - 1.0;
        const k = @sqrt(k2);
        const saw_square = if (k < 0.05)
            gain * gain * (1.0 / 3.0 - k2 / 5.0)
        else
            (gain * gain / k2) * (1.0 - std.math.atan(k) / k);
        // And of a sine at full level: g / (g + 1); 1/2 before.
        const sine_square = gain / (gain + 1.0);
        // The gain back is the geometric mean of what each would need.
        const made_up = std.math.pow(f32, 10.0, own_loss_db(algo) * drive / 20.0);
        return .{ .gain = gain, .back = made_up * @sqrt(@sqrt(((1.0 / 3.0) / saw_square) * (0.5 / sine_square))) };
    }

    /// The level a type's saturating core is given its sound at, below its
    /// own (1 for the others): at the drive's rest and a low resonance well
    /// below, so that it stays clean (a sine at full level: under 1 % of
    /// distortion; it was 5.8 % for the diode, 6.5
    /// for the K35, 3.0 for the Sallen-Key). It rises to 1 with the drive,
    /// where the core is driven as it always was and its character is the
    /// drive's top; and with the resonance, where the core's curve sets how
    /// loud the filter sings (given room there, it sang that much louder).
    pub fn headroom(algo: voice.FilterAlgorithm, drive_set: f32, reso_set: f32) f32 {
        const d = if (drive_set == drive_set) std.math.clamp(drive_set, 0.0, 1.0) else 0.0;
        // The diode ladder is clean at the drive's rest by itself; the drive
        // pushes its input pair further, as turning up what goes into a 303
        // does (1 + DIODE_DRIVE_ROOM at full drive): its own curve, not only
        // the common shaper in front, sets it apart under the drive.
        if (algo == .diode) return 1.0 + DIODE_DRIVE_ROOM * d;
        const low = low_headroom(algo);
        if (low >= 1.0) return 1.0;
        const r = if (reso_set == reso_set) std.math.clamp(reso_set, 0.0, 1.0) else 0.0;
        const at_rest = low + (1.0 - low) * resonance_curve(r);
        return std.math.pow(f32, at_rest, 1.0 - d);
    }

    /// 0 at no resonance to 1 at full, steep around 0.45: clean up to about
    /// 0.25, the core driven as before from about 0.7 on (the resonance's
    /// warmth, which the resonance test asks for, is the core's).
    fn resonance_curve(r: f32) f32 {
        const logistic = struct {
            fn f(x: f32) f32 {
                return 1.0 / (1.0 + @exp(-12.0 * (x - 0.45)));
            }
        }.f;
        return (logistic(r) - logistic(0.0)) / (logistic(1.0) - logistic(0.0));
    }

    pub fn has_headroom(algo: voice.FilterAlgorithm) bool {
        return algo == .diode or low_headroom(algo) < 1.0;
    }

    /// How much more the diode's input pair is given at full drive.
    pub const DIODE_DRIVE_ROOM: f32 = 3.0;

    fn low_headroom(algo: voice.FilterAlgorithm) f32 {
        return switch (algo) {
            // The diode ladder is clean at the drive's rest by itself (its
            // input pair sees x / (1 + k)): no room is needed.
            .k35 => 0.28,
            .sallen_key => 0.5,
            .svf, .ladder, .diode, .comb, .formant, .phaser => 1.0,
        };
    }

    /// The soft clip: x g / sqrt(1 + (g² - 1) x²). At a gain of 1 it is x
    /// itself, so the drive comes in from nothing; at full scale it gives
    /// 1 at any gain, and its slope at zero is the gain.
    pub inline fn into(x: f32, gain: f32) f32 {
        return x * gain / @sqrt(1.0 + (gain * gain - 1.0) * x * x);
    }
};

const FilterChannelCtx = struct {
    frames: usize,
    kt_once: bool,
    kt_svf: filter.SvfCoeffs,
    kt_ladder: ladder_mod.LadderCoeffs,
    keytrack_amt: f32,
    keytrack_ratio: f32,
    cutoff_buf: *const [BLOCK_SIZE]f32,
    reso_buf: *const [BLOCK_SIZE]f32,
    drive_buf: *const [BLOCK_SIZE]f32,
    morph_buf: *const [BLOCK_SIZE]f32,
    svf_coeffs_buf: *const [BLOCK_SIZE]filter.SvfCoeffs,
    ladder_coeffs_buf: *const [BLOCK_SIZE]ladder_mod.LadderCoeffs,
    /// The part's phaser coefficients, null where the voice's own are needed
    /// (key tracking, a filter of the voice's own).
    phaser_coeffs_buf: ?*const [BLOCK_SIZE]filter.SvfCoeffs,
    svf_sub_mode: filter.Mode,
    params_moving: bool,
    voice_cutoff: f32,
    reso: f32,
    filter_drive: f32,
    noise: bool,
};

/// Output gain of filter 1 by type: the topologies have different levels,
/// matched for equal loudness across the resonance range.
/// The new filter type in `new` (each type with its gain) faded in over the
/// one that was in `old`: sample n of the block is `pos + n + 1` of `len`.
/// The weight follows smoothstep: a straight ramp gave the new type, which
/// starts at rest, 1/len of the mix at once, a step of 1/len of the signal
/// where the fade began (S3-FilterSwitch heard it at block starts, 54 dB
/// under the signal), and a bend where it ended.
pub fn run_stepless_filter(
    algo: voice.FilterAlgorithm,
    in: []const f32,
    out: []f32,
    state: *[16]f64,
    cutoff_buf: []const f32,
    reso_buf: []const f32,
    keytrack_ratio: f32,
    moving: bool,
    sample_rate: f32,
) void {
    const last = in.len - 1;
    const block_cutoff = std.math.clamp(cutoff_buf[last] * keytrack_ratio, 20.0, 20000.0);
    switch (algo) {
        .diode => {
            // The state: the integrators and the ladder's input of the
            // sample before (the input pair's slope is taken from it).
            var diode = diode_mod.DiodeFilter.init(sample_rate);
            diode.z = state[0..4].*;
            diode.u = state[4];
            if (!moving) diode.set_params(block_cutoff, reso_buf[last]);
            for (in, out, 0..) |s_in, *s_out, i| {
                if (moving) diode.set_params(std.math.clamp(cutoff_buf[i] * keytrack_ratio, 20.0, 20000.0), reso_buf[i]);
                s_out.* = diode.process_sample(s_in);
            }
            state[0..4].* = diode.z;
            state[4] = diode.u;
        },
        .k35 => {
            const k35_state: *[4]f64 = state[0..4];
            if (!moving) {
                k35_mod.process_block(in, out, k35_state, block_cutoff, reso_buf[last], sample_rate);
            } else for (in, out, 0..) |s_in, *s_out, i| {
                s_out.* = k35_mod.process_sample(s_in, k35_state, std.math.clamp(cutoff_buf[i] * keytrack_ratio, 20.0, 20000.0), reso_buf[i], sample_rate);
            }
        },
        .sallen_key => {
            const sk_state: *[2]f64 = state[0..2];
            if (!moving) {
                sk_mod.process_block(in, out, sk_state, block_cutoff, reso_buf[last], sample_rate, .lp);
            } else for (in, out, 0..) |s_in, *s_out, i| {
                s_out.* = sk_mod.process_sample(s_in, sk_state, std.math.clamp(cutoff_buf[i] * keytrack_ratio, 20.0, 20000.0), reso_buf[i], sample_rate, .lp);
            }
        },
        else => unreachable,
    }
}

// ── Tests ─────────────────────────────────────────────────────────────
// The engine's tests stand in tests/, a file for each part of the engine
// (moved there on 2026-11-26, so that work on different parts does not meet
// at the end of this file). A new test goes into the file of its part.
comptime {
    if (builtin.is_test) {
        _ = @import("tests/support.zig");
        _ = @import("tests/benchmarks.zig");
        _ = @import("tests/reference.zig");
        _ = @import("tests/layers.zig");
        _ = @import("tests/sequencing.zig");
        _ = @import("tests/filters.zig");
        _ = @import("tests/effects.zig");
        _ = @import("tests/modulation.zig");
        _ = @import("tests/audio_rate.zig");
        _ = @import("audio_rate.zig");
        _ = @import("tests/oscillators.zig");
        _ = @import("tests/wave_folds.zig");
        _ = @import("tests/voice_range.zig");
        _ = @import("tests/voice_limit.zig");
        _ = @import("tests/env_key_follow.zig");
        _ = @import("tests/msegs.zig");
        _ = @import("mod_shapes.zig");
        _ = @import("mailbox.zig");
        _ = @import("seq_patterns.zig");
        _ = @import("step_seq.zig");
        _ = @import("tests/sequencer.zig");
        _ = @import("tests/voices.zig");
        _ = @import("tests/note_start.zig");
        _ = @import("tests/reset.zig");
        _ = @import("tests/tuning.zig");
        _ = @import("tests/input_pitch.zig");
        _ = @import("tests/every_param.zig");
    }
}
