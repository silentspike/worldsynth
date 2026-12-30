//! The engine's tests: the reference runs, sample for sample.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const arp_mod = @import("../../dsp/arpeggiator.zig");
const param = @import("../param.zig");
const std = @import("std");
const voice = @import("../../dsp/voice.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OutputBuses = engine_zig.OutputBuses;
const shared_wavetables = engine_zig.shared_wavetables;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const set_gesture = test_support.set_gesture;
const setup_bench_engine = test_support.setup_bench_engine;

// ── Reference sounds ─────────────────────────────────────────────────
// Eight runs that between them take every way through a block: each
// oscillator engine, wave, filter and effect, the modulators through the
// matrix, arpeggiator and chord memory, a full pool of voices, rest and
// waking. Each run is held as one number over every sample it gave.
//
// A change that is meant to leave the sound alone (the engine taken apart
// into parts for the layers, WP-499) leaves these numbers alone. A change
// that is meant to be heard changes the numbers of the runs it touches;
// they are recorded anew, with the reason in the commit.

const Reference = struct {
    eng: *Engine,
    hasher: std.hash.Wyhash = std.hash.Wyhash.init(0),
    buses: OutputBuses = .{},
    peak: f32 = 0.0,
    finite: bool = true,
    /// A value the engine does not take: the run is not what it says.
    refused: bool = false,

    fn begin() !Reference {
        const eng = try create_test_engine();
        eng.wt_factory = try shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
        return .{ .eng = eng };
    }

    fn set(self: *Reference, id: param.ParamID, value: f64) void {
        if (param.within_range(@intFromEnum(id), value) == null) {
            std.debug.print("[reference] parameter {d} has no {d}\n", .{ @intFromEnum(id), value });
            self.refused = true;
        }
        self.eng.param_state.set_param(id, value);
    }

    fn all(self: *Reference, values: anytype) void {
        inline for (values) |pair| self.set(pair[0], pair[1]);
    }

    fn midi(self: *Reference, bytes: []const u8) void {
        self.eng.handle_midi_event(bytes);
    }

    fn on(self: *Reference, note: usize, velocity: usize) void {
        self.midi(&[_]u8{ 0x90, @intCast(note), @intCast(velocity) });
    }

    fn off(self: *Reference, note: usize) void {
        self.midi(&[_]u8{ 0x80, @intCast(note), 0 });
    }

    fn matrix(self: *Reference, slot: usize, source: f64, target: f64, amount: f64) void {
        const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
        self.set(@enumFromInt(base), source);
        self.set(@enumFromInt(base + 1), target);
        self.set(@enumFromInt(base + 2), amount);
    }

    fn frames(self: *Reference, count: u32) void {
        self.eng.process_multi(&self.buses, count);
        for (self.buses.buses[0]) |channel| {
            self.hasher.update(std.mem.sliceAsBytes(channel[0..count]));
            for (channel[0..count]) |x| {
                if (!std.math.isFinite(x)) self.finite = false;
                self.peak = @max(self.peak, @abs(x));
            }
        }
    }

    fn run(self: *Reference, blocks: usize) void {
        for (0..blocks) |_| self.frames(BLOCK_SIZE);
    }
};

/// The eight filters, the seven shapes of the first, a second filter, the
/// filters out of the signal and back, a cutoff that moves under the note.
fn reference_filters(r: *Reference) void {
    r.all(.{
        .{ .filter_resonance, 0.55 }, .{ .filter_drive, 0.4 }, .{ .filter_keytrack, 0.6 }, .{ .env_attack, 0.004 },
        .{ .env_release, 0.03 },      .{ .osc2_level, 0.5 },   .{ .osc2_engine, 2.0 },     .{ .osc2_detune, 9.0 },
    });
    for (0..14) |round| {
        const kind: usize = if (round < 7) 0 else round - 6;
        const k: f64 = @floatFromInt(round);
        r.set(.filter_type, @floatFromInt(kind));
        r.set(.filter_sub_mode, @floatFromInt(round % 7));
        r.set(.filter_morph, 0.1 * k);
        r.set(.filter_cutoff, 300.0 + 450.0 * k);
        r.set(.osc1_engine, @floatFromInt(round % 6));
        r.set(.filter2_type, @floatFromInt(round % 8));
        r.set(.filter2_cutoff, 4000.0 - 200.0 * k);
        r.set(.filter2_resonance, 0.05 * k);
        r.set(.filter2_drive, 0.03 * k);
        r.on(40 + 3 * round, 70 + 4 * round);
        r.run(5);
        r.set(.filter_cutoff, 5000.0 - 300.0 * k);
        r.set(.filter_resonance, 0.2 + 0.05 * k);
        if (round % 4 == 2) r.set(.filter_bypass, 1.0);
        r.run(5);
        r.set(.filter_bypass, 0.0);
        r.off(40 + 3 * round);
        r.run(4);
    }
}

/// The six waves, sync, ring, the three kinds of cross modulation, unison,
/// the warps of both slots, sub and noise, drift, the tiers of quality.
fn reference_oscillators(r: *Reference) void {
    r.all(.{
        .{ .osc2_level, 0.7 },        .{ .osc3_level, 0.6 },        .{ .osc2_detune, 7.0 },       .{ .osc3_detune, -11.0 },
        .{ .osc3_octave, -1.0 },      .{ .osc1_pan, -0.3 },         .{ .osc2_pan, 0.5 },          .{ .osc3_pan, -0.7 },
        .{ .sub_level, 0.5 },         .{ .drift_amount, 0.6 },      .{ .osc2_xmod_amount, 0.4 },  .{ .osc3_xmod_amount, 0.6 },
        .{ .osc1_uni_detune, 0.3 },   .{ .osc1_uni_spread, 0.8 },   .{ .osc2_uni_detune, 0.2 },   .{ .osc2_uni_spread, 0.5 },
        .{ .osc3_uni_detune, 0.4 },   .{ .osc3_uni_spread, 1.0 },   .{ .filter_cutoff, 6000.0 },  .{ .env_release, 0.03 },
        .{ .osc1_warp1_amount, 0.4 }, .{ .osc1_warp2_amount, 0.6 }, .{ .osc2_warp1_amount, 0.5 }, .{ .osc2_warp2_amount, 0.3 },
        .{ .osc3_warp1_amount, 0.7 }, .{ .osc3_warp2_amount, 0.2 },
    });
    // The last warp and the last tier more than once: a number past them is
    // refused, and the run would hear the one before again.
    for (0..12) |v| {
        const f = struct {
            fn of(n: usize) f64 {
                return @floatFromInt(n);
            }
        }.of;
        r.all(.{
            .{ .osc1_engine, f(v % 6) },                                           .{ .osc2_engine, f((v + 1) % 6) },                                     .{ .osc3_engine, f((v + 3) % 6) },
            .{ .osc2_sync, f(v & 1) },                                             .{ .osc3_ring, f((v >> 1) & 1) },                                      .{ .osc3_sync, f(@intFromBool(v % 5 == 3)) },
            .{ .osc2_ring, f(@intFromBool(v % 5 == 4)) },                          .{ .osc2_xmod_mode, f(v % 4) },                                        .{ .osc3_xmod_mode, f((v + 2) % 4) },
            .{ .osc2_xmod_source, f(v % 2) },                                      .{ .osc3_xmod_source, f((v + 1) % 2) },                                .{ .osc1_uni_count, f(1 + (v % 3) * 3) },
            .{ .osc2_uni_count, f(1 + 2 * @as(usize, @intFromBool(v % 4 == 2))) }, .{ .osc3_uni_count, f(1 + 4 * @as(usize, @intFromBool(v % 6 == 5))) }, .{ .osc1_uni_curve, f(v % 3) },
            .{ .osc1_uni_phase, f(v % 2) },                                        .{ .osc1_uni_blend, 0.1 * f(v % 10) },                                 .{ .noise_color, f(v % 3) },
            .{ .noise_stereo, f(v & 1) },                                          .{ .noise_keytrack, 0.08 * f(v) },                                     .{ .sub_shape, f(v % 3) },
            .{ .sub_octave, f(v % 3) },                                            .{ .osc1_warp1_mode, @min(f(v), 9.0) },                                .{ .osc1_warp2_mode, @min(f((v + 5) % 12), 9.0) },
            .{ .osc2_warp1_mode, @min(f((2 * v) % 12), 9.0) },                     .{ .osc2_warp2_mode, @min(f((v + 7) % 12), 9.0) },                     .{ .osc3_warp1_mode, @min(f((3 * v) % 12), 9.0) },
            .{ .osc3_warp2_mode, @min(f((v + 2) % 12), 9.0) },                     .{ .osc1_phase_mode, f(v % 3) },                                       .{ .osc2_phase_mode, f((v + 1) % 3) },
            .{ .osc3_phase_mode, f((v + 2) % 3) },                                 .{ .quality_tier, @min(f(v % 4), 2.0) },                               .{ .quality_mode, f(v % 3) },
        });
        r.on(45 + 2 * v, 100);
        r.on(52 + 3 * v, 80);
        r.run(6);
        r.set(.osc1_level, 0.5 + 0.04 * f(v));
        r.set(.osc2_pan, 0.5 - 0.1 * f(v));
        r.run(4);
        r.off(45 + 2 * v);
        r.off(52 + 3 * v);
        r.run(4);
    }
}

/// The engines that are no plain wave, three at a time, with a wavetable of
/// the user's taken under a sounding note and given back.
fn reference_engines(r: *Reference) !void {
    r.all(.{
        .{ .osc2_level, 0.6 },    .{ .osc3_level, 0.6 },   .{ .fm_ratio_2, 3.0 },       .{ .fm_ratio_3, 0.5 },
        .{ .fm_level_2, 0.7 },    .{ .fm_level_3, 0.4 },   .{ .fm_matrix_01, 0.6 },     .{ .fm_matrix_12, 0.3 },
        .{ .fm_matrix_20, 0.2 },  .{ .fm_matrix_00, 0.1 }, .{ .fm_feedback, 0.2 },      .{ .wt_table_spread, 0.3 },
        .{ .gran_density, 40.0 }, .{ .gran_size, 0.08 },   .{ .gran_scatter, 0.4 },     .{ .gran_pitch_rand, 0.3 },
        .{ .spec_blur, 0.3 },     .{ .spec_shift, 5.0 },   .{ .filter_cutoff, 7000.0 }, .{ .env_release, 0.05 },
        .{ .wt_morph, 0.5 },
    });
    for (0..10) |e| {
        const k: f64 = @floatFromInt(e);
        r.set(.osc1_engine, @floatFromInt(6 + e));
        r.set(.osc2_engine, @floatFromInt(6 + (e + 3) % 10));
        r.set(.osc3_engine, @floatFromInt(6 + (e + 6) % 10));
        r.set(.wt_frame_pos, 0.1 * k);
        r.set(.spec_freeze, @floatFromInt(e % 2));
        r.set(.live_source_capture_enable, @floatFromInt(@intFromBool(e % 3 != 1)));
        if (e == 4) {
            r.set(.wt_table, 1.0);
            r.set(.wt_user_keys, 2.0);
            try std.testing.expect(r.eng.part_at(0).user_wavetable.build_if_changed(r.eng.param_state.read_snapshot()));
        }
        if (e == 8) r.set(.wt_table, 0.0);
        r.on(43 + 5 * e, 100);
        r.on(50 + 2 * e, 90);
        r.run(8);
        r.set(.wt_frame_pos, 1.0 - 0.1 * k);
        r.set(.wt_morph, 0.1 * k);
        r.run(4);
        r.off(43 + 5 * e);
        r.off(50 + 2 * e);
        r.run(3);
    }
}

/// Both LFOs in every shape, free and with the tempo, chaos, the macros, a
/// gesture of the recorder, wheel, bend, pressure and the follower through
/// all slots of the matrix onto every target.
fn reference_modulation(r: *Reference) void {
    r.all(.{
        .{ .osc1_engine, 7.0 },      .{ .osc2_level, 0.5 }, .{ .osc2_engine, 1.0 },      .{ .lfo_rate, 5.0 },
        .{ .lfo_depth, 1.0 },        .{ .lfo2_rate, 0.7 },  .{ .lfo2_depth, 0.8 },       .{ .lfo_fade_in, 0.05 },
        .{ .lfo2_fade_in, 0.1 },     .{ .chaos_type, 1.0 }, .{ .chaos_rate, 0.5 },       .{ .macro_1, 0.8 },
        .{ .macro_2, 0.3 },          .{ .macro_8, 0.6 },    .{ .filter_cutoff, 1200.0 }, .{ .filter_resonance, 0.5 },
        .{ .pitch_bend_range, 7.0 }, .{ .rec_length, 0.4 }, .{ .tempo, 96.0 },
    });
    r.matrix(0, 0.0, 0.0, 0.6);
    r.matrix(1, 1.0, 1.0, 0.4);
    r.matrix(2, 2.0, 2.0, 0.3);
    r.matrix(3, 3.0, 3.0, -0.5);
    r.matrix(4, 6.0, 4.0, 0.7);
    r.matrix(5, 7.0, 5.0, 0.8);
    r.matrix(6, 14.0, 3.0, -0.5);
    r.matrix(7, 13.0, 0.0, -0.4);
    set_gesture(r.eng, &.{ .{ 0.0, 0.0, 1.0 }, .{ 0.5, 1.0, 0.2 }, .{ 1.0, 0.3, 0.8 } });
    // The last wave and the last ratio more than once, as with the warps.
    for (0..10) |round| {
        const k: f64 = @floatFromInt(round);
        r.all(.{
            .{ .lfo_waveform, @min(k, 7.0) },                                                 .{ .lfo2_waveform, @min(@as(f64, @floatFromInt((round + 4) % 10)), 7.0) },
            .{ .lfo_sync, @as(f64, @floatFromInt(round & 1)) },                               .{ .lfo2_sync, @as(f64, @floatFromInt((round >> 1) & 1)) },
            .{ .lfo_ratio, @min(k, 4.0) },                                                    .{ .lfo2_ratio, @min(9.0 - k, 4.0) },
            .{ .lfo_retrigger, @as(f64, @floatFromInt(round % 3 & 1)) },                      .{ .lfo2_retrigger, @as(f64, @floatFromInt(round & 1)) },
            .{ .lfo_polarity, @as(f64, @floatFromInt(round % 2)) },                           .{ .lfo2_polarity, @as(f64, @floatFromInt((round + 1) % 2)) },
            .{ .lfo_phase_offset, 0.1 * k },                                                  .{ .lfo2_phase_offset, 0.9 - 0.1 * k },
            .{ .lfo_morph, 0.1 * k },                                                         .{ .lfo2_morph, 1.0 - 0.1 * k },
            .{ .lfo_bus, @as(f64, @floatFromInt(round % 2)) },                                .{ .chaos_type, @as(f64, @floatFromInt(round % 4)) },
            .{ .rec_play, @as(f64, @floatFromInt(@intFromBool(round >= 3 and round != 8))) }, .{ .rec_loop, @as(f64, @floatFromInt(@intFromBool(round >= 5))) },
            .{ .rec_trigger, @as(f64, @floatFromInt(@intFromBool(round == 6))) },             .{ .rec_beats, @as(f64, @floatFromInt(@intFromBool(round == 7))) },
        });
        r.on(50 + round, 60 + 6 * round);
        r.run(6);
        r.midi(&[_]u8{ 0xB0, 1, @intCast(12 * round) });
        r.midi(&[_]u8{ 0xE0, 0, @intCast(40 + 8 * round) });
        r.midi(&[_]u8{ 0xD0, @intCast(10 * round) });
        r.set(.macro_1, 0.1 * k);
        r.set(.tempo, 96.0 + 10.0 * k);
        r.run(8);
        r.off(50 + round);
        r.run(3);
    }
}

/// Arpeggiator and chord memory, switched under held keys: each of the four
/// modes twice, every rate, and every number of repeats and octaves. The
/// keys are down for three steps of the rate, so that the order the mode
/// plays them in is heard.
fn reference_arp_and_chords(r: *Reference) void {
    r.all(.{
        .{ .arp_on, 1.0 },           .{ .arp_gate, 0.5 },         .{ .env_release, 0.05 },      .{ .env_attack, 0.002 },
        .{ .chord_interval_1, 4.0 }, .{ .chord_interval_2, 7.0 }, .{ .chord_interval_3, 11.0 },
    });
    const third = struct {
        fn of(step: usize) f64 {
            return @as(f64, @floatFromInt(step % 4)) / 3.0;
        }
    }.of;
    const rates = arp_mod.Arpeggiator.STEP_BEATS;
    for (0..8) |round| {
        const k: f64 = @floatFromInt(round);
        const rate = (rates.len - 1 + round) % rates.len;
        r.all(.{
            .{ .arp_mode, third(round) },                                                           .{ .arp_ratchet, third(round / 2) },
            .{ .arp_swing, 0.08 * k },                                                              .{ .arp_probability, 1.0 - 0.07 * k },
            .{ .arp_rate, @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(rates.len - 1)) }, .{ .chord_on, @as(f64, @floatFromInt(round & 1)) },
            .{ .arp_octaves, third(1 + round % 3) },                                                .{ .tempo, 300.0 },
        });
        r.on(48 + round, 100);
        r.on(52 + round, 90);
        // A beat at 300 a minute is 0.2 s.
        const blocks = 3.0 * rates[rate] * 0.2 * r.eng.sample_rate / @as(f64, BLOCK_SIZE);
        r.run(@intFromFloat(@ceil(blocks)));
        // Under held keys: the chord goes or comes, the arpeggiator stops.
        r.set(.chord_on, @floatFromInt((round + 1) & 1));
        r.set(.tempo, 300.0 - 8.0 * k);
        r.run(18);
        if (round % 3 == 2) r.set(.arp_on, 0.0);
        r.run(6);
        r.off(48 + round);
        r.off(52 + round);
        r.set(.arp_on, 1.0);
        r.run(4);
    }
}

/// Every effect in the signal, in four orders taken under the sound, with
/// the modes of each, the EQ, the pan and the volume of the master.
fn reference_effects(r: *Reference) void {
    r.all(.{
        .{ .fx_distortion_mix, 0.5 }, .{ .fx_distortion_drive, 0.6 }, .{ .fx_formant_mix, 0.6 },      .{ .fx_formant_vowel, 0.4 },
        .{ .fx_phaser_mix, 0.7 },     .{ .fx_phaser_feedback, 0.5 },  .{ .fx_chorus_mix, 0.5 },       .{ .fx_delay_mix, 0.4 },
        .{ .fx_delay_time_l, 90.0 },  .{ .fx_delay_time_r, 120.0 },   .{ .fx_delay_link, 0.0 },       .{ .fx_delay_feedback, 0.5 },
        .{ .fx_reverb_mix, 0.4 },     .{ .fx_stereo_width, 0.5 },     .{ .fx_order, 1234.0 },         .{ .eq_band_2_gain, 3.0 },
        .{ .eq_band_6_gain, -4.0 },   .{ .master_pan, 0.2 },          .{ .env_release, 0.05 },        .{ .fx_delay_mod_depth, 0.3 },
        .{ .fx_delay_mod_rate, 2.0 }, .{ .fx_delay_diffusion, 0.4 },  .{ .fx_delay_saturation, 0.3 }, .{ .fx_delay_cross_fb, 0.2 },
    });
    const orders = [_]f64{ 1234.0, 0.0, 4000.0, 5039.0, 77.0, 2520.0, 1.0, 3333.0 };
    for (orders, 0..) |order, round| {
        const k: f64 = @floatFromInt(round);
        r.on(45 + 4 * round, 100);
        r.on(52 + 4 * round, 100);
        r.run(8);
        r.all(.{
            .{ .fx_order, order },                                                  .{ .fx_distortion_mode, @as(f64, @floatFromInt(round % 5)) },
            .{ .fx_distortion_tone, 0.1 * k },                                      .{ .fx_reverb_type, @as(f64, @floatFromInt(round % 4)) },
            .{ .fx_reverb_size, 0.2 + 0.1 * k },                                    .{ .fx_reverb_decay, 0.3 + 0.05 * k },
            .{ .fx_reverb_damp, 0.1 * k },                                          .{ .fx_delay_mode, @as(f64, @floatFromInt(round % 4)) },
            .{ .fx_delay_sync, @as(f64, @floatFromInt(round & 1)) },                .{ .fx_delay_note_div, @min(k, 6.0) },
            .{ .fx_delay_character, @as(f64, @floatFromInt(round % 3)) },           .{ .fx_delay_width, 0.12 * k },
            .{ .fx_delay_ducking, 0.1 * k },                                        .{ .fx_delay_freeze, @as(f64, @floatFromInt(@intFromBool(round == 5))) },
            .{ .fx_delay_pitch, k - 3.0 },                                          .{ .fx_delay_pitch_int2, 2.0 * k - 5.0 },
            .{ .fx_delay_resonator, 0.1 * k },                                      .{ .fx_delay_filter_lp, 9000.0 - 900.0 * k },
            .{ .fx_delay_filter_hp, 40.0 + 50.0 * k },                              .{ .fx_delay_link, @as(f64, @floatFromInt(round & 1)) },
            .{ .fx_phaser_stages, 2.0 + 2.0 * @as(f64, @floatFromInt(round % 4)) }, .{ .fx_phaser_rate, 0.2 + 0.4 * k },
            .{ .fx_phaser_depth, 0.3 + 0.08 * k },                                  .{ .fx_chorus_rate, 0.3 + 0.3 * k },
            .{ .fx_chorus_depth, 0.2 + 0.1 * k },                                   .{ .fx_formant_vowel, 0.12 * k },
            .{ .fx_formant_voice, @as(f64, @floatFromInt(round % 3)) },             .{ .fx_formant_sharp, 0.1 * k },
            .{ .fx_stereo_width, 0.25 * k },                                        .{ .eq_band_0_gain, k - 4.0 },
            .{ .eq_band_7_gain, 4.0 - k },                                          .{ .master_pan, 0.2 - 0.1 * k },
            .{ .master_volume, 0.9 - 0.05 * k },
        });
        r.run(12);
        if (round == 3) r.all(.{ .{ .fx_reverb_mix, 0.0 }, .{ .fx_delay_mix, 0.0 }, .{ .fx_chorus_mix, 0.0 } });
        if (round == 4) r.all(.{ .{ .fx_reverb_mix, 0.5 }, .{ .fx_delay_mix, 0.3 }, .{ .fx_chorus_mix, 0.6 } });
        r.off(45 + 4 * round);
        r.off(52 + 4 * round);
        r.run(8);
    }
}

/// More notes than there are voices, a note of a host choked, a note let
/// go before its first block, all notes off.
fn reference_voices(r: *Reference) void {
    r.all(.{ .{ .env_attack, 0.003 }, .{ .env_release, 0.2 }, .{ .filter_cutoff, 3000.0 }, .{ .osc2_level, 0.4 }, .{ .osc2_engine, 3.0 } });
    for (0..128) |note| r.on(note, 40 + note % 80);
    r.run(3);
    for (0..12) |again| r.on(30 + 5 * again, 127);
    r.run(3);
    for (0..64) |note| r.off(2 * note);
    r.run(3);
    r.midi(&[_]u8{ 0xB0, 123, 0 });
    r.run(12);
    r.eng.key_from_host(true, 60, 100, 5, 0);
    r.eng.key_from_host(true, 64, 90, 6, 0);
    r.run(6);
    r.eng.choke_from_host(60, 5, -1);
    r.run(3);
    r.eng.choke_from_host(null, 6, -1);
    r.on(72, 100);
    r.off(72);
    r.run(20);
}

/// Silence until the engine rests, parameters that change while it does,
/// the note that wakes it; blocks shorter than a whole one.
fn reference_rest(r: *Reference) void {
    r.all(.{ .{ .env_release, 0.02 }, .{ .filter_cutoff, 900.0 }, .{ .filter_resonance, 0.4 } });
    r.matrix(0, 0.0, 0.0, 0.5);
    r.on(57, 100);
    r.run(10);
    r.off(57);
    r.run(60);
    r.all(.{ .{ .filter_cutoff, 4000.0 }, .{ .osc1_engine, 2.0 }, .{ .lfo_rate, 3.0 }, .{ .fx_stereo_width, 1.6 }, .{ .filter_bypass, 1.0 } });
    r.run(5);
    r.set(.filter_bypass, 0.0);
    r.on(60, 100);
    r.run(10);
    r.off(60);
    r.run(60);
    // With an effect that remembers: the engine waits for it.
    r.all(.{ .{ .fx_reverb_mix, 0.3 }, .{ .fx_delay_mix, 0.3 }, .{ .eq_band_3_gain, 2.0 } });
    r.on(64, 100);
    r.run(6);
    r.off(64);
    r.run(30);
    r.all(.{ .{ .fx_reverb_mix, 0.0 }, .{ .fx_delay_mix, 0.0 }, .{ .eq_band_3_gain, 0.0 } });
    r.run(60);
    r.on(67, 100);
    for ([_]u32{ 64, 37, 128, 1, 90, 128, 17 }) |count| r.frames(count);
    r.off(67);
    for ([_]u32{ 100, 28, 128, 128, 5 }) |count| r.frames(count);
    r.run(20);
}

/// Three oscillators of sixteen unison voices each and nothing that needs the
/// voice loop, so that they go through the block: at rest, under the wheel,
/// with a level and a detune that move. Then a warp comes in and goes again,
/// and the notes go over to the loop and back. The run says itself that it
/// took both ways: the one called "oscillators" plays its unisons with ring,
/// sync and cross modulation, all of them in the loop.
fn reference_unison(r: *Reference) !void {
    r.all(.{
        .{ .osc1_engine, 1.0 },       .{ .osc2_engine, 2.0 },      .{ .osc3_engine, 3.0 },
        .{ .osc1_level, 0.5 },        .{ .osc2_level, 0.4 },       .{ .osc3_level, 0.4 },
        .{ .osc1_uni_count, 16.0 },   .{ .osc2_uni_count, 16.0 },  .{ .osc3_uni_count, 16.0 },
        .{ .osc1_uni_detune, 30.0 },  .{ .osc2_uni_detune, 20.0 }, .{ .osc3_uni_detune, 40.0 },
        .{ .osc1_uni_spread, 0.8 },   .{ .osc2_uni_spread, 0.5 },  .{ .osc3_uni_spread, 1.0 },
        .{ .osc2_detune, 7.0 },       .{ .osc3_detune, -11.0 },    .{ .osc1_warp1_mode, 1.0 },
        .{ .osc1_warp1_amount, 0.0 }, .{ .filter_cutoff, 6000.0 }, .{ .env_release, 0.03 },
    });
    for ([_]usize{ 33, 57, 81 }) |note| r.on(note, 100);
    r.run(6);
    r.midi(&[_]u8{ 0xE0, 0, 90 });
    r.run(4);
    r.all(.{ .{ .osc2_level, 0.6 }, .{ .osc1_uni_detune, 50.0 } });
    r.run(4);
    // Blocks that are no whole one.
    for ([_]u32{ 64, 37, 1, 90 }) |count| r.frames(count);
    const through_block = r.eng.test_unison_runs;
    try std.testing.expect(through_block > 0);

    r.set(.osc1_warp1_amount, 0.5);
    r.run(8);
    try std.testing.expectEqual(through_block, r.eng.test_unison_runs);

    // The warp glides off in 91 blocks and its path fades in three more.
    r.set(.osc1_warp1_amount, 0.0);
    r.run(100);
    try std.testing.expect(r.eng.test_unison_runs > through_block);
    for ([_]usize{ 33, 57, 81 }) |note| r.off(note);
    r.run(8);
}

const REFERENCE_RUNS = [_][]const u8{ "filters", "oscillators", "engines", "modulation", "arp and chords", "effects", "voices", "rest", "unison" };
/// Recorded on 2026-11-22 from the engine before it was taken apart
/// (main at 1f25636), debug build. "effects" again with the layers
/// (WP-499): the pan is the layer's now and stands in front of the master
/// EQ, not behind it; moved within a block it does not commute with the
/// EQ (the largest difference 3.3e-4 at a peak of 0.147, -53 dB; with the
/// pan at its old place the run is what it was, sample for sample).
///
/// "filters" and "engines" again after the filters of #529 (main at
/// 2aae890): the ladder and the diode take the feedback of their sample, the
/// SVF holds its level at the top of its resonance, the right of a stereo
/// voice goes through its own filter, the formant bands are as wide as in
/// speech (the formant oscillator of "engines" shares them).
///
/// Again with block 3 (WP-544/545), all but "arp and chords": a new engine
/// puts what glides on its value in its first block, where these runs play
/// their first notes; before, the cutoff, the warps and the rest glided in
/// from their defaults. Measured against the old start, run by run, in
/// windows of 11.6 ms: the level of the first window off by 0.01 to 1.67
/// dB, within 0.1 dB after 0.06 to 0.19 s, at most 0.087 dB after 0.1 s
/// (the samples differ to the end: the phases of the oscillators). And the
/// warps with polynomials (within 1e-6 of pow and tanh), oscillator 1
/// through the oversampled warps with the rest of the voice, warp amounts
/// that glide.
///
/// "modulation", "effects" and "rest" again after #531 and #532: a unipolar
/// LFO runs from 0 to its depth (it ran from -depth/2); the delay reads its
/// lines at whole and fractional samples counted apart and shifts pitch with
/// two Hann grains; the FDN reverb loses as set in every line (Jot), its
/// damping a shelf above 2 kHz, and blocks DC before both of its paths. With the LFO, the delay and the
/// reverb of main at 2db4be5 in this tree all eight runs are what they were,
/// sample for sample: the moving ADSR, the resting effects and the silent
/// LFO 2 change none of them.
///
/// Both together (block 3 merged with main at f1e8754): "modulation",
/// "effects" and "rest" are changed by both and measured anew; the other
/// runs are block 3's, sample for sample.
///
/// "modulation" again when the matrix's cutoff and resonance go from block
/// to block sample by sample (#532): its routes move both; no other run
/// has a route to them and none changes.
///
/// "voices" plays 140 notes: with a pool of 128 voices the oldest give way,
/// with 512 none has to (WP-499, step 6); its number is the one of the pool
/// it is built with (`-Dvoices`), checked with 128 against the number
/// recorded before. Another size has none recorded and is not compared.
///
/// "filters" and "oscillators" anew for #538: the K35 is the Korg35 and
/// the unison voices sit by their place in the detune. With the code of
/// main for both (and for the ramp path's table), all eight are what they
/// were.
///
/// "filters" anew for #539: it changes the filter type every round, and a
/// change of type now fades (on smoothstep since the S3 bursts).
/// "oscillators" and "filters" anew for #538 B14: the sine is a polynomial
/// in f64 on a phase taken as frac(phase + i * inc), within 3e-8 of the true
/// sine where @sin on a phase summed in f32 was ("filters" plays a sine).
/// "oscillators" anew again for #530: the corrections of a slave's jumps
/// under hard sync are reset when a voice starts a note; a voice used again
/// carried those of its last note into the new one. The other six do not
/// change.
/// "arp and chords" anew for #537: a note of the arpeggiator begins on the
/// sample its beat falls on, in a stretch of the block of its own; it
/// began at the start of the block. The other seven, which run the same
/// path in one stretch a block, do not change.
/// "modulation" anew for #539 A20: the LFOs' ratio ends at the last of the
/// four polyrhythmic ratios; a value above (this run sets up to 9) played
/// the plain rate before. With the old bound and the rest of the change
/// the run is what it was, sample for sample; the other seven do not change.
/// "filters" and "effects" anew for #538, after what the measurement rig
/// found on 2026-11-25. "filters": the drive reaches every type (it did
/// nothing with ladder, diode, K35 and Sallen-Key), and the Sallen-Key
/// sits on its cutoff (it sat 30 % above, and higher still with its
/// resonance). "effects": the delay's tape character lets its repeats die
/// away, its diffusion has all-passes of its own for each side, and a time
/// that is turned is carried in f64. The other six do not change.
/// "oscillators", "effects" and "rest" anew for #538, second block of what
/// the rig found (2026-11-26): brown noise falls by 6 dB an octave all the
/// way down, stereo noise is as loud as mono, the sub's square and triangle
/// are band-limited ("oscillators" and "rest" play them), and the reverb's
/// early reflections come at the sample their table says ("effects"). The
/// other five do not change.
/// "effects" and "rest" anew for #538, third block (2026-11-26), both play
/// the reverb: its input diffusion is four allpasses (they were combs that
/// coloured the tail), its lines are mixed by a Hadamard matrix (it was a
/// Householder matrix, every line feeding itself at 0.75), their lengths
/// are primes at every size, and the damping is a shelf of second order
/// that leaves the band below its knee at the decay that is set. The other
/// six do not change.
/// "filters", "oscillators" and "engines" anew for #538 (O23, 2026-11-26):
/// each changes the engines of its oscillators every round, while the notes
/// of the round before still ring. The voices now go out, the engines
/// change, and the voices come in again (Part.take_engines); the engines
/// changed in the middle of the tone. The other five do not change.
/// "effects" anew for #538 (4-TierUnderNote, 2026-11-26): the distortion
/// at twice the sample rate holds its output back by a sample, so that all
/// its rates are as late as each other, and another rate comes in over the
/// one before while both run; the path went out and came back. The other
/// seven do not change.
/// "oscillators" anew for #530 (1-AliasPerTier, 2026-11-26): the run folds
/// and clips saws and squares, and those warps now run on the naive wave
/// with the edges band-limited (warp_edges.zig); they ran on the wave of
/// the mip table, whose reset the warp spread far over half the sample
/// rate. The other seven do not change.
/// All eight anew for #530 (2026-11-26): every run plays the saw, square or
/// triangle of the basic oscillator, and their tables are new (a level
/// every quarter octave with every harmonic below half the rate and no
/// taper, read with their exact slopes, mip_tables.zig); the phase warps
/// run on the naive wave as well. The voices run anew for both pools.
/// Five anew for #530 C, #470 and #122 (2026-11-26): the side voices of a
/// unison take the warp path and start where the phase mode puts them
/// (oscillators); oscillators 2 and 3 stand where their pan knobs say,
/// not at +0.7 and -0.7 (filters, engines, modulation, voices). Effects,
/// arpeggiator and chords, and the rest do not change.
/// The oscillators anew for #513 (2026-11-26): the sub starts with its note
/// by oscillator 1's phase mode, not where the voice's last note left it.
/// The filters anew for #444 (2026-11-30): the TB-303 diode ladder, the
/// cores' room at the drive's rest, the level per resonance and the new
/// type faded in on its input.
/// Three anew for the rest of #530 (2026-11-30): the wavetable, the sub, FM,
/// the physical and formant engines follow the pitch sample by sample, not
/// once a block (modulation: its wavetable under pitch bend); every
/// oscillator on FM has its own engine at its own pitch, the spectral
/// oscillator is a phase vocoder (its blur a wash at the level of what it
/// smears), granular and spectral
/// follow the key, and
/// hard sync resets the side voices of a unison (engines, oscillators).
/// Filters, arpeggiator and chords, effects, voices and the rest do not
/// change.
/// Engines and modulation anew for #44 (2026-12-02): the engines at the
/// saw's loudness (formant per note, the physical pluck, FM and phase
/// distortion at the saw's RMS) and the FM and wavetable defaults with
/// their character.
/// "engines" anew for WP-530: the physical string's pluck is the
/// finger's soft burst (phys_excite_color 1, 1/k) where it was white. With
/// the color at 0 the run is 0x03236ca8cde6af2e again, as before;
/// no other run changes.
/// The effects anew for #513 (2026-12-02): the chorus holds after waking
/// and settles its glides sample by sample, not per call.
/// The engines anew for the genetic oscillator: oscillator 1 on engine 15 plays
/// its genome (it was silent); the user's wavetable is built as before.
/// The other seven runs do not change.
/// The filters anew for #513 (2026-12-02): the phaser filter follows a
/// cutoff that moves under the note sample by sample, as the SVF does,
/// not once a block. The other seven runs did not change.
/// "filters" anew for the formant filter of WP-444/WP-513: its vowel comes from
/// the morph, and each band is as wide as sung times the place, so the
/// cutoff moves the vowel as a whole.
/// "effects" anew for WP-451: another shaper of the distortion comes in as a
/// stage of its own over the one before, not with the wet signal taken out.
/// The filters anew: the SVF goes into its morph and its drive over the
/// first hundredth of their value instead of at once, and the run turns both
/// under the note. With the old threshold it is what it was.
/// "modulation" anew for the LFO's random waves: the run steps the wave from
/// 0 to 9. 7 and up were held at 6, the drawn curve, and are smooth random
/// now; LFO 2 draws values of its own and not those of LFO 1; a retrigger
/// draws a new one; and the morph of the square moves toward the held value.
/// It was 0xcee6a1557cbb3144. The other seven do not change.
/// The engines anew: the built-in material of the granular and the spectral
/// oscillator goes round without a seam, its partials at most 1 cent away,
/// and the spectral one reads it where it plays alone.
/// Each run has its name on a line of its own, which stays as it is, and below
/// it why the number changed last: two changes to different runs do not meet.
const REFERENCE_HASHES = [REFERENCE_RUNS.len]u64{
    // filters
    // Anew: the run has a key tracking of 0.6, which moves the cutoff by 0.6
    // octaves an octave of the keys now. And for the SVF's drive: it saturates
    // what goes into the filter, not the state in its loop.
    // And for the blocker behind driven filters (driven_offset.zig).
    // And for the level of a filter's type, which went in steps under a moving
    // cutoff or resonance (filter_track.GainLine).
    // And for the Sallen-Key's output, which had a corner at 0.95.
    // And for filter 2 and the bypass, which the run turns under its notes:
    // they fade without a step or a corner.
    // And for the phase mode FIX: oscillators 2 and 3 start where their pitch
    // brings them beside oscillator 1, not at places of their own.
    // And for the SVF's damping, solved for the sample it works on, and for the
    // glides of cutoff, resonance and drive, which carry what a step loses to
    // rounding and end at their target.
    // And for the level at which two sides go into the filters: the louder one
    // as one side does (sides_gain.zig).
    // And for a type or a place chosen while the filters are out of the signal:
    // it does not fade.
    0xe0f0e2d61df011d4,
    // oscillators
    // Anew: in five of the twelve sounds of the run oscillator 2 plays a
    // unison of three or oscillator 3 one of five. Their voices stand at
    // their own places and levels now; they were one signal, panned. And the
    // blocker of a ring or amplitude modulated one goes on where it is when
    // the count is turned under the notes; without that the run is
    // 0xe8b1001ac4253569.
    // And for a note that starts with the unison and the phases set right before
    // it, and for where a unison's voices start (unison.START_PLACES).
    // And for the noise's key tracking, which is turned under the notes here:
    // it glides in 5 ms, and its level comes from another grid.
    // The colour is turned there too: its own level comes with it at once.
    // And for the phase mode FREE, which the run plays: its first notes start at
    // places of their own, not all at 0.
    // And for the phase mode FIX: oscillators 2 and 3 start where their pitch
    // brings them beside oscillator 1, not at places of their own.
    // And for the level at which two sides go into the filters: the louder one
    // as one side does (sides_gain.zig).
    0x331fc7eb3b54a363,
    // engines
    // Anew for the plucked string's burst, worked out eight samples at a time:
    // 112 dB under the one before it differs from it.
    // And for the phase mode FIX: oscillators 2 and 3 start where their pitch
    // brings them beside oscillator 1, not at places of their own.
    // And for the live source, which the run plays: it keeps the quiet samples
    // of a sound too.
    // And for the spectral oscillator: away from its source's key a partial
    // goes by its frequency, not by the number of the bin it stands in, and is
    // as loud between two bins as on one. (What its blur lets run free lies on
    // the middle of a bin and is made no louder.)
    // And for the grains: each voice and oscillator draws from a start of its own.
    // And for the wavetable on oscillator 1, which starts at its phase, not at 0,
    // and adds it up in 32 bits as on the other two.
    // And for the level at which two sides go into the filters: the louder one
    // as one side does (sides_gain.zig).
    0x10406ff27056050e,
    // modulation
    // Anew for the level of a filter's type, as the filters: the matrix and the
    // LFO move cutoff and resonance here.
    // And for a note that starts with the LFO's retrigger set right before it.
    // And for the wavetable on oscillator 1, as the engines.
    // And for the phase mode FIX: oscillators 2 and 3 start where their pitch
    // brings them beside oscillator 1, not at places of their own.
    // And for the level at which two sides go into the filters: the louder one
    // as one side does (sides_gain.zig).
    0x068e225400ae7875,
    // arp and chords
    // Anew for a note that starts with the chord memory and the arpeggiator set
    // right before it.
    // And for the run itself: it plays every mode, rate, number of repeats and
    // of octaves, where it played the first and the last mode at the fastest
    // rate. Only the run changed for that, not the engine.
    // And for the seed of the arpeggiator, which a new engine did not have:
    // its random order played the lowest key alone.
    0xaf466105c8fd762a,
    // effects
    // Anew for the distortion: its first way up closes at half the sample
    // rate, and its shapers are averaged with a triangle around each sample.
    // And for the last steps of a glide in f32: the mix and the onset of the
    // delay and the reverb go on where the first lowpass stood 1e-7 before its
    // target. 7.5e-9 at most, 161.6 dB under the run.
    0xd0c4b83c561d1a08,
    // voices
    voices_reference_hash(voice.MAX_VOICES) orelse 0,
    // rest
    0x09c70db7a0d59a7a,
    // unison
    // Three oscillators of sixteen voices through the block, with a warp that comes and goes.
    // Anew for the phase mode FIX: oscillators 2 and 3 start on the shape oscillator 1 has.
    // And for the level at which two sides go into the filters: the louder one
    // as one side does (sides_gain.zig).
    0x28ca5a4083a08703,
};

fn voices_reference_hash(pool: usize) ?u64 {
    return switch (pool) {
        128 => 0x175919aced82844e,
        512 => 0x80b1340fe48fea81,
        else => null,
    };
}

fn reference_run(which: usize) !u64 {
    var r = try Reference.begin();
    defer destroy_test_engine(r.eng);
    switch (which) {
        0 => reference_filters(&r),
        1 => reference_oscillators(&r),
        2 => try reference_engines(&r),
        3 => reference_modulation(&r),
        4 => reference_arp_and_chords(&r),
        5 => reference_effects(&r),
        6 => reference_voices(&r),
        7 => reference_rest(&r),
        else => try reference_unison(&r),
    }
    // A run that gave silence, or something that is no number, shows nothing.
    try std.testing.expect(r.finite and !r.refused);
    try std.testing.expect(r.peak > 0.01);
    return r.hasher.final();
}

test "reference: nine runs through the engine are sample for sample what they were" {
    const debug = @import("builtin").mode == .Debug;
    var as_recorded = true;
    for (REFERENCE_RUNS, REFERENCE_HASHES, 0..) |name, recorded, which| {
        const hash = try reference_run(which);
        // The same run twice gives the same samples, or the number says nothing.
        if (which == 0 or which == 4) try std.testing.expectEqual(hash, try reference_run(which));
        // With optimisation the compiler orders the arithmetic of the DSP
        // that allows it as it sees fit; the numbers are those of a debug
        // build. An optimised build prints its own, to hold two builds
        // against each other.
        if (!debug or hash != recorded) std.debug.print("\n[reference] {s}: 0x{x:0>16}", .{ name, hash });
        const compared = !std.mem.eql(u8, name, "voices") or voices_reference_hash(voice.MAX_VOICES) != null;
        if (debug and compared and hash != recorded) as_recorded = false;
    }
    if (!debug) std.debug.print("\n", .{});
    try std.testing.expect(as_recorded);
}

test "profile: engine.process loop for a sampling profiler" {
    // Not a benchmark: a long loop to attach a profiler to, e.g.
    //   WORLDSYNTH_PROFILE_VOICES=0 perf record ./zig-out/bin/test --test-filter="profile: engine.process"
    // Skipped unless the variable is set.
    const voices_text = std.posix.getenv("WORLDSYNTH_PROFILE_VOICES") orelse return error.SkipZigTest;
    const voices = std.fmt.parseInt(u7, voices_text, 10) catch return error.SkipZigTest;
    const eng = try setup_bench_engine(voices);
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    const blocks: usize = 400_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..blocks) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        std.mem.doNotOptimizeAway(&out_l);
    }
    std.debug.print("\n[profile] engine.process, {d} voices: {d} ns per block\n", .{ voices, timer.read() / blocks });
}
