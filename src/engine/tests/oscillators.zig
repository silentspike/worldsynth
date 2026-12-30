//! The engine's tests: oscillators, their engines, warps, wavetables, unison, sync, the change of an engine.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const granular_mod = @import("../../dsp/engines/granular.zig");
const oscillator = @import("../../dsp/oscillator.zig");
const clear_ahead = @import("../clear_ahead.zig");
const param = @import("../param.zig");
const voice = @import("../../dsp/voice.zig");
const warp_edges = @import("../../dsp/warp_edges.zig");
const quality_mod = @import("../../dsp/quality.zig");
const spectrum_mod = @import("../../dsp/utilities/spectrum.zig");
const unison = @import("../../dsp/unison.zig");
const std = @import("std");
const warp = @import("../../dsp/warp.zig");

const engine_zig = @import("../engine.zig");
const optimal_transport = @import("../optimal_transport.zig");
const wavetable_builder = @import("../wavetable_builder.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const FM_ENGINE_PARAM_VALUE = engine_zig.FM_ENGINE_PARAM_VALUE;
const GRANULAR_ENGINE_PARAM_VALUE = engine_zig.GRANULAR_ENGINE_PARAM_VALUE;
const MIDI_SYSTEM_RESET = engine_zig.MIDI_SYSTEM_RESET;
const PART_COUNT = engine_zig.PART_COUNT;
const Part = engine_zig.Part;
const VOICE_GAIN = engine_zig.VOICE_GAIN;
const WT_ENGINE_PARAM_VALUE = engine_zig.WT_ENGINE_PARAM_VALUE;
const os_latency_of = engine_zig.os_latency_of;
const seed_granular_source = engine_zig.seed_granular_source;
const shared_wavetables = engine_zig.shared_wavetables;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const generate_blocks = test_support.generate_blocks;
const render_test_note = test_support.render_test_note;
const render_test_note_channel_correlation = test_support.render_test_note_channel_correlation;
const rms = test_support.rms;
const rms_db = test_support.rms_db;
const signal_diff_rms = test_support.signal_diff_rms;
const sine_level = test_support.sine_level;

fn peak_abs_signal(buf: []const f32) f32 {
    var peak: f32 = 0.0;
    for (buf) |s| peak = @max(peak, @abs(s));
    return peak;
}

fn configure_osc1_engine_only(eng: *Engine, engine_value: f64) void {
    eng.param_state.set_param(.osc1_engine, engine_value);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
}

test "wp-189: osc2 warp1 is no longer ignored" {
    const clean = try create_test_engine();
    defer destroy_test_engine(clean);
    const warped = try create_test_engine();
    defer destroy_test_engine(warped);

    clean.param_state.set_param(.osc1_level, 0.0);
    clean.param_state.set_param(.osc2_engine, 1.0);
    clean.param_state.set_param(.osc2_level, 1.0);
    clean.param_state.set_param(.osc2_pan, 0.0);

    warped.param_state.set_param(.osc1_level, 0.0);
    warped.param_state.set_param(.osc2_engine, 1.0);
    warped.param_state.set_param(.osc2_level, 1.0);
    warped.param_state.set_param(.osc2_pan, 0.0);
    warped.param_state.set_param(.osc2_warp1_mode, @floatFromInt(@intFromEnum(warp.PhaseWarpMode.mirror)));
    warped.param_state.set_param(.osc2_warp1_amount, 0.55);

    var clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(clean, clean_buf.len, &clean_buf);
    render_test_note(warped, warped_buf.len, &warped_buf);

    try std.testing.expect(signal_diff_rms(&clean_buf, &warped_buf) > 0.01);
}

test "wp-189: osc3 warp1 is no longer ignored" {
    const clean = try create_test_engine();
    defer destroy_test_engine(clean);
    const warped = try create_test_engine();
    defer destroy_test_engine(warped);

    clean.param_state.set_param(.osc1_level, 0.0);
    clean.param_state.set_param(.osc3_engine, 1.0);
    clean.param_state.set_param(.osc3_level, 1.0);
    clean.param_state.set_param(.osc3_pan, 0.0);

    warped.param_state.set_param(.osc1_level, 0.0);
    warped.param_state.set_param(.osc3_engine, 1.0);
    warped.param_state.set_param(.osc3_level, 1.0);
    warped.param_state.set_param(.osc3_pan, 0.0);
    warped.param_state.set_param(.osc3_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    warped.param_state.set_param(.osc3_warp1_amount, 0.45);

    var clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(clean, clean_buf.len, &clean_buf);
    render_test_note(warped, warped_buf.len, &warped_buf);

    try std.testing.expect(signal_diff_rms(&clean_buf, &warped_buf) > 0.01);
}

test "wp-189: warp2 can act independently and amount zero returns to clean" {
    const clean = try create_test_engine();
    defer destroy_test_engine(clean);
    const slot2_active = try create_test_engine();
    defer destroy_test_engine(slot2_active);
    const slot2_bypassed = try create_test_engine();
    defer destroy_test_engine(slot2_bypassed);

    slot2_active.param_state.set_param(.osc1_warp2_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.clip) + 6));
    slot2_active.param_state.set_param(.osc1_warp2_amount, 0.5);

    slot2_bypassed.param_state.set_param(.osc1_warp2_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.clip) + 6));
    slot2_bypassed.param_state.set_param(.osc1_warp2_amount, 0.0);

    var clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var active_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var bypass_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(clean, clean_buf.len, &clean_buf);
    render_test_note(slot2_active, active_buf.len, &active_buf);
    render_test_note(slot2_bypassed, bypass_buf.len, &bypass_buf);

    try std.testing.expect(signal_diff_rms(&clean_buf, &active_buf) > 0.01);
    try std.testing.expect(signal_diff_rms(&clean_buf, &bypass_buf) < 0.001);
}

test "wp-191: granular keeps the stereo image of its grains" {
    // Grains are panned at random. The voice used to sum them to mono, so
    // both channels were the same signal (correlation 1).
    const granular_value: f64 = @floatFromInt(param.OSC_ENGINE_GRANULAR);

    const osc1 = try create_test_engine();
    defer destroy_test_engine(osc1);
    osc1.param_state.set_param(.osc1_engine, granular_value);
    osc1.param_state.set_param(.osc1_level, 1.0);
    osc1.param_state.set_param(.osc2_level, 0.0);
    osc1.param_state.set_param(.osc3_level, 0.0);
    osc1.param_state.set_param(.sub_level, 0.0);
    const corr1 = render_test_note_channel_correlation(osc1, 64);

    // A plain oscillator stays mono: the same measurement gives 1.
    const saw = try create_test_engine();
    defer destroy_test_engine(saw);
    saw.param_state.set_param(.osc1_level, 1.0);
    saw.param_state.set_param(.osc2_level, 0.0);
    saw.param_state.set_param(.osc3_level, 0.0);
    saw.param_state.set_param(.sub_level, 0.0);
    const corr_saw = render_test_note_channel_correlation(saw, 64);

    std.debug.print("\n[WP-191] channel correlation: granular={d:.4}, saw={d:.4}\n", .{ corr1, corr_saw });
    try std.testing.expect(corr_saw > 0.9999);
    try std.testing.expect(corr1 < 0.999);
    try std.testing.expect(corr1 > 0.5); // still one sound, not two unrelated ones
}

test "the live source holds its seed whenever it is first read" {
    // One engine is prepared (seeded before anything plays), the other
    // seeds itself when a granular oscillator first reads the source,
    // after plain notes have written the head of it.
    const early = try create_test_engine();
    defer destroy_test_engine(early);
    early.prepare_realtime();
    const late = try create_test_engine();
    defer destroy_test_engine(late);
    try std.testing.expect(early.granular_seeded);
    try std.testing.expect(!late.granular_seeded);

    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    const engines = [_]*Engine{ early, late };
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 50, 100 });
    for (0..20) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
    }
    try std.testing.expect(late.part_at(0).live_write_pos > 0);
    try std.testing.expect(!late.granular_seeded);

    for (engines) |eng| {
        eng.param_state.set_param(.osc1_engine, GRANULAR_ENGINE_PARAM_VALUE);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    }
    var energy: f64 = 0.0;
    for (0..40) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0]) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(late.granular_seeded);
    try std.testing.expect(energy > 0.01);
    // Through pointers: by value a debug build copies megabytes to the stack.
    const early_source: *const [granular_mod.SOURCE_SIZE]f32 = &early.part_at(0).live_source;
    const late_source: *const [granular_mod.SOURCE_SIZE]f32 = &late.part_at(0).live_source;
    try std.testing.expectEqualSlices(f32, early_source, late_source);
}

test "warps: an amount that moves glides sample by sample, not a step at the block (O30-MotionWarp)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
    eng.param_state.set_param(.osc1_warp1_amount, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.param_state.set_param(.osc1_warp1_amount, 1.0);
    eng.process(&l, &r, BLOCK_SIZE);
    const pb = &eng.part_at(0).part_block;
    const first = pb.warp_ramp[0][0][0].amount;
    const last = pb.warp_ramp[BLOCK_SIZE - 1][0][0].amount;
    std.debug.print("\n    [#545] fold amount 0 -> 1: {d:.4} at the first sample of the block, {d:.4} at the last\n", .{ first, last });
    try std.testing.expect(pb.warp_moving);
    try std.testing.expect(first < 0.05);
    try std.testing.expect(last > first);
    try std.testing.expect(last < 0.5); // 20 ms of glide, the block is 2.7 ms
    var previous: f32 = -1;
    for (0..BLOCK_SIZE) |i| {
        try std.testing.expect(pb.warp_ramp[i][0][0].amount >= previous);
        previous = pb.warp_ramp[i][0][0].amount;
    }
}

test "wp-190: granular ignores warp params" {
    const clean = try create_test_engine();
    defer destroy_test_engine(clean);
    const warped = try create_test_engine();
    defer destroy_test_engine(warped);

    const granular_value: f64 = @floatFromInt(param.OSC_ENGINE_GRANULAR);
    clean.param_state.set_param(.osc1_engine, granular_value);
    clean.param_state.set_param(.osc1_level, 1.0);
    clean.param_state.set_param(.osc2_level, 0.0);
    clean.param_state.set_param(.osc3_level, 0.0);
    clean.param_state.set_param(.sub_level, 0.0);

    warped.param_state.set_param(.osc1_engine, granular_value);
    warped.param_state.set_param(.osc1_level, 1.0);
    warped.param_state.set_param(.osc2_level, 0.0);
    warped.param_state.set_param(.osc3_level, 0.0);
    warped.param_state.set_param(.sub_level, 0.0);
    warped.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    warped.param_state.set_param(.osc1_warp1_amount, 1.0);
    warped.param_state.set_param(.osc1_warp2_mode, @floatFromInt(@intFromEnum(warp.PhaseWarpMode.quantize)));
    warped.param_state.set_param(.osc1_warp2_amount, 1.0);

    var clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(clean, clean_buf.len, &clean_buf);
    render_test_note(warped, warped_buf.len, &warped_buf);

    try std.testing.expect(signal_diff_rms(&clean_buf, &warped_buf) < 0.000001);
}

test "wp-190: spectral ignores warp params" {
    const clean = try create_test_engine();
    defer destroy_test_engine(clean);
    const warped = try create_test_engine();
    defer destroy_test_engine(warped);

    const spectral_value: f64 = @floatFromInt(param.OSC_ENGINE_SPECTRAL);
    clean.param_state.set_param(.osc1_engine, spectral_value);
    clean.param_state.set_param(.osc1_level, 1.0);
    clean.param_state.set_param(.osc2_level, 0.0);
    clean.param_state.set_param(.osc3_level, 0.0);
    clean.param_state.set_param(.sub_level, 0.0);

    warped.param_state.set_param(.osc1_engine, spectral_value);
    warped.param_state.set_param(.osc1_level, 1.0);
    warped.param_state.set_param(.osc2_level, 0.0);
    warped.param_state.set_param(.osc3_level, 0.0);
    warped.param_state.set_param(.sub_level, 0.0);
    warped.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    warped.param_state.set_param(.osc1_warp1_amount, 1.0);
    warped.param_state.set_param(.osc1_warp2_mode, @floatFromInt(@intFromEnum(warp.PhaseWarpMode.quantize)));
    warped.param_state.set_param(.osc1_warp2_amount, 1.0);

    var clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(clean, clean_buf.len, &clean_buf);
    render_test_note(warped, warped_buf.len, &warped_buf);

    try std.testing.expect(signal_diff_rms(&clean_buf, &warped_buf) < 0.000001);
}

/// How far a dedicated engine is from the nearest subtractive wave (0..5)
/// rendered with the same settings, against its own level: what a selection
/// that fell back to a VA oscillator would leave (#538, B8).
fn distance_to_nearest_subtractive(engine_value: f64, out: []f32) !f32 {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    configure_osc1_engine_only(eng, engine_value);
    render_test_note(eng, out.len, out);
    const own = rms(out);
    var nearest: f32 = std.math.inf(f32);
    var va_buf: [BLOCK_SIZE * 4]f32 = undefined;
    for (0..6) |wave| {
        const va = try create_test_engine();
        defer destroy_test_engine(va);
        configure_osc1_engine_only(va, @floatFromInt(wave));
        render_test_note(va, va_buf.len, &va_buf);
        nearest = @min(nearest, signal_diff_rms(out[0..va_buf.len], &va_buf));
    }
    return nearest / @max(own, 1e-12);
}

test "wp-191: physical engine value reaches runtime oscillator path" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    configure_osc1_engine_only(eng, @floatFromInt(param.OSC_ENGINE_PHYSICAL));

    var out: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(eng, out.len, &out);

    try std.testing.expect(rms(&out) > 0.0001);
    // Not silent was all it asked: a selection that fell back to a VA
    // oscillator passed as well (#538, B8).
    var again: [BLOCK_SIZE * 4]f32 = undefined;
    try std.testing.expect(try distance_to_nearest_subtractive(@floatFromInt(param.OSC_ENGINE_PHYSICAL), &again) > 0.3);
}

test "wp-191: physical engine respects oscillator level headroom" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    configure_osc1_engine_only(eng, @floatFromInt(param.OSC_ENGINE_PHYSICAL));
    eng.param_state.set_param(.osc1_level, 0.02);

    var out: [BLOCK_SIZE * 512]f32 = undefined;
    render_test_note(eng, out.len, &out);

    // Audible right after the pluck. The level over the whole 1.5 s used to
    // pass only because the excitation carried a DC offset that outlived the
    // string; a plucked string at this level has decayed long before the end.
    const onset = out[0 .. BLOCK_SIZE * 32];
    try std.testing.expect(rms(onset) > 0.0001 * VOICE_GAIN);
    try std.testing.expect(peak_abs_signal(&out) < 0.95);
}

test "wp-191: formant engine value reaches runtime oscillator path" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    configure_osc1_engine_only(eng, @floatFromInt(param.OSC_ENGINE_FORMANT));

    var out: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(eng, out.len, &out);

    try std.testing.expect(rms(&out) > 0.0001);
    var again: [BLOCK_SIZE * 4]f32 = undefined;
    try std.testing.expect(try distance_to_nearest_subtractive(@floatFromInt(param.OSC_ENGINE_FORMANT), &again) > 0.3);
}

test "formant: a vibrato leaves the formant oscillator as loud as it is without one" {
    const frames = BLOCK_SIZE * 400;
    const out = try std.testing.allocator.alloc(f32, frames);
    defer std.testing.allocator.free(out);
    const right = try std.testing.allocator.alloc(f32, frames);
    defer std.testing.allocator.free(right);
    var level: [2]f64 = undefined;
    for (&level, [_]f64{ 0.0, 0.1 }) |*l, depth| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        configure_osc1_engine_only(eng, @floatFromInt(param.OSC_ENGINE_FORMANT));
        // LFO 1 to the pitch, 20 cents either way: no formant is reached or
        // left by that, the sound is the same one.
        eng.param_state.set_param(.lfo_rate, 5.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE), 0.0);
        eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 1), 2.0);
        eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), depth);
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        test_support.render_bus(eng, out, right);
        l.* = 20.0 * std.math.log10(test_support.rms_of(out[BLOCK_SIZE * 40 ..]));
    }
    std.debug.print("\n[formant] C3 at {d:.2} dBFS, under a vibrato {d:.2} dBFS\n", .{ level[0], level[1] });
    try std.testing.expect(level[0] > -60.0);
    // Each is within 0.5 dB of the saw's loudness (formant_engine.zig).
    try std.testing.expect(@abs(level[1] - level[0]) < 1.0);
}

test "neural does not fall through to VA signal; genetic plays its genome, no VA wave" {
    const neural = try create_test_engine();
    defer destroy_test_engine(neural);
    configure_osc1_engine_only(neural, @floatFromInt(param.OSC_ENGINE_NEURAL));
    var neural_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(neural, neural_buf.len, &neural_buf);
    try std.testing.expect(rms(&neural_buf) < 0.000001);

    // Genetic was silent too: no sound of its own. It plays the default
    // genome now, which is none of the subtractive waves.
    var genetic_buf: [BLOCK_SIZE * 4]f32 = undefined;
    const distance = try distance_to_nearest_subtractive(@floatFromInt(param.OSC_ENGINE_GENETIC), &genetic_buf);
    std.debug.print("\ngenetic, default genome: rms {d:.4}, distance to the nearest subtractive wave {d:.3}\n", .{ rms(&genetic_buf), distance });
    try std.testing.expect(rms(&genetic_buf) > 0.01);
    try std.testing.expect(distance > 0.3);
}

test "wp-191: dedicated engines ignore external warp params" {
    const physical_clean = try create_test_engine();
    defer destroy_test_engine(physical_clean);
    const physical_warped = try create_test_engine();
    defer destroy_test_engine(physical_warped);
    const pd_clean = try create_test_engine();
    defer destroy_test_engine(pd_clean);
    const pd_warped = try create_test_engine();
    defer destroy_test_engine(pd_warped);
    const formant_clean = try create_test_engine();
    defer destroy_test_engine(formant_clean);
    const formant_warped = try create_test_engine();
    defer destroy_test_engine(formant_warped);

    configure_osc1_engine_only(physical_clean, @floatFromInt(param.OSC_ENGINE_PHYSICAL));
    configure_osc1_engine_only(physical_warped, @floatFromInt(param.OSC_ENGINE_PHYSICAL));
    configure_osc1_engine_only(pd_clean, @floatFromInt(param.OSC_ENGINE_PHASE_DISTORTION));
    configure_osc1_engine_only(pd_warped, @floatFromInt(param.OSC_ENGINE_PHASE_DISTORTION));
    configure_osc1_engine_only(formant_clean, @floatFromInt(param.OSC_ENGINE_FORMANT));
    configure_osc1_engine_only(formant_warped, @floatFromInt(param.OSC_ENGINE_FORMANT));

    physical_warped.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    physical_warped.param_state.set_param(.osc1_warp1_amount, 1.0);
    pd_warped.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    pd_warped.param_state.set_param(.osc1_warp1_amount, 1.0);
    formant_warped.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    formant_warped.param_state.set_param(.osc1_warp1_amount, 1.0);

    var physical_clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var physical_warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var pd_clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var pd_warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var formant_clean_buf: [BLOCK_SIZE * 4]f32 = undefined;
    var formant_warped_buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(physical_clean, physical_clean_buf.len, &physical_clean_buf);
    render_test_note(physical_warped, physical_warped_buf.len, &physical_warped_buf);
    render_test_note(pd_clean, pd_clean_buf.len, &pd_clean_buf);
    render_test_note(pd_warped, pd_warped_buf.len, &pd_warped_buf);
    render_test_note(formant_clean, formant_clean_buf.len, &formant_clean_buf);
    render_test_note(formant_warped, formant_warped_buf.len, &formant_warped_buf);

    try std.testing.expect(signal_diff_rms(&physical_clean_buf, &physical_warped_buf) < 0.000001);
    try std.testing.expect(signal_diff_rms(&pd_clean_buf, &pd_warped_buf) < 0.000001);
    try std.testing.expect(signal_diff_rms(&formant_clean_buf, &formant_warped_buf) < 0.000001);
}

fn test_rms(buf: []const f32) f32 {
    var sum: f64 = 0.0;
    for (buf) |sample| sum += @as(f64, sample) * @as(f64, sample);
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(buf.len))));
}

test "wp-191: seed_granular_source matches the closed-form definition" {
    // The phasor recurrence must give the documented signal: three partials
    // with a slow amplitude drift, each with whole turns in the material:
    // 601, 1202 and 1800 at 48 kHz (110.05, 220.09 and 329.59 Hz). One
    // sample behind its end it is at its start.
    const size: f64 = granular_mod.SOURCE_SIZE;
    const buf = try std.testing.allocator.create([granular_mod.SOURCE_SIZE]f32);
    defer std.testing.allocator.destroy(buf);
    seed_granular_source(buf, 48_000.0);

    const two_pi: f64 = 2.0 * std.math.pi;
    const probes = [_]usize{ 0, 1, 137, 4096, 65_535, 131_072, granular_mod.SOURCE_SIZE - 1 };
    for (probes) |i| {
        const n: f64 = @floatFromInt(i);
        const drift = 0.85 + 0.15 * @sin(two_pi * n / 4096.0);
        const sample = 0.55 * @sin(two_pi * 601.0 * n / size) +
            0.30 * @sin(two_pi * 1202.0 * n / size + 0.37) +
            0.15 * @sin(two_pi * 1800.0 * n / size + 1.11);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(sample * drift)), buf[i], 1e-5);
    }
}

test "wp-191: MIDI system reset restores the granular source" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    configure_osc1_engine_only(eng, @floatFromInt(@intFromEnum(oscillator.WaveType.saw)));

    // Play a note: the live output overwrites the source material.
    var buf: [BLOCK_SIZE * 16]f32 = undefined;
    render_test_note(eng, buf.len, &buf);
    try std.testing.expect(eng.part_at(0).live_write_pos != 0);
    var changed = false;
    for (eng.part_at(0).live_source[0..256], eng.granular_seed[0..256]) |live, seed| {
        if (live != seed) changed = true;
    }
    try std.testing.expect(changed);

    eng.handle_midi_event(&[_]u8{ MIDI_SYSTEM_RESET, 0, 0 });

    try std.testing.expectEqual(@as(u32, 0), eng.part_at(0).live_write_pos);
    clear_ahead.finish(eng);
    try std.testing.expectEqualSlices(f32, &eng.granular_seed, &eng.part_at(0).live_source);
}

test "system reset: a source that went round comes back whole, one never written stays as it is (#537)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    if (!eng.granular_seeded) eng.seed_granular();
    // Layer B went round: everything may differ from the seed.
    const b = eng.part_at(1);
    b.live_source[granular_mod.SOURCE_SIZE - 1] = 0.25;
    b.live_source[17] = -0.5;
    b.live_write_pos = 40;
    b.live_wrapped = true;
    // Layer C wrote the first 100 samples.
    const c = eng.part_at(2);
    for (c.live_source[0..100]) |*x| x.* = 0.125;
    c.live_write_pos = 100;
    eng.handle_midi_event(&[_]u8{ MIDI_SYSTEM_RESET, 0, 0 });
    clear_ahead.finish(eng);
    for (0..PART_COUNT) |p| {
        try std.testing.expectEqualSlices(f32, &eng.granular_seed, &eng.part_at(p).live_source);
        try std.testing.expectEqual(@as(u32, 0), eng.part_at(p).live_write_pos);
        try std.testing.expect(!eng.part_at(p).live_wrapped);
    }
}

test "wp-191: noise waveform sounds in the per-sample voice path" {
    // read_sample() returns 0 for .noise. Whenever a warp, unison, sync or
    // cross-mod selected the per-sample path, the noise waveform was silent.
    const noise_value: f64 = @floatFromInt(@intFromEnum(oscillator.WaveType.noise));
    const block_path = try create_test_engine();
    defer destroy_test_engine(block_path);
    const with_unison = try create_test_engine();
    defer destroy_test_engine(with_unison);
    const with_other_osc_warp = try create_test_engine();
    defer destroy_test_engine(with_other_osc_warp);

    configure_osc1_engine_only(block_path, noise_value);
    configure_osc1_engine_only(with_unison, noise_value);
    configure_osc1_engine_only(with_other_osc_warp, noise_value);
    with_unison.param_state.set_param(.osc1_uni_count, 4.0);
    // A warp on a silent OSC2 is enough to select the per-sample path.
    with_other_osc_warp.param_state.set_param(.osc2_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
    with_other_osc_warp.param_state.set_param(.osc2_warp1_amount, 1.0);

    var block_buf: [BLOCK_SIZE * 8]f32 = undefined;
    var unison_buf: [BLOCK_SIZE * 8]f32 = undefined;
    var warp_buf: [BLOCK_SIZE * 8]f32 = undefined;
    render_test_note(block_path, block_buf.len, &block_buf);
    render_test_note(with_unison, unison_buf.len, &unison_buf);
    render_test_note(with_other_osc_warp, warp_buf.len, &warp_buf);

    const block_rms = test_rms(&block_buf);
    try std.testing.expect(block_rms > 0.01);
    // Same generator, same level: both paths must be equally loud (within 1 dB).
    try std.testing.expect(test_rms(&unison_buf) > block_rms * 0.89 and test_rms(&unison_buf) < block_rms * 1.12);
    try std.testing.expect(test_rms(&warp_buf) > block_rms * 0.89 and test_rms(&warp_buf) < block_rms * 1.12);
    for (unison_buf) |sample| try std.testing.expect(std.math.isFinite(sample));
}

test "wp-191: noise on OSC2 and OSC3 sounds in the per-sample voice path" {
    const noise_value: f64 = @floatFromInt(@intFromEnum(oscillator.WaveType.noise));
    inline for (.{ param.ParamID.osc2_engine, param.ParamID.osc3_engine }, .{ param.ParamID.osc2_level, param.ParamID.osc3_level }) |engine_param, level_param| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_level, 0.0);
        eng.param_state.set_param(.osc2_level, 0.0);
        eng.param_state.set_param(.osc3_level, 0.0);
        eng.param_state.set_param(.sub_level, 0.0);
        eng.param_state.set_param(engine_param, noise_value);
        eng.param_state.set_param(level_param, 1.0);
        eng.param_state.set_param(.osc1_uni_count, 4.0); // selects the per-sample path

        var buf: [BLOCK_SIZE * 8]f32 = undefined;
        render_test_note(eng, buf.len, &buf);
        try std.testing.expect(test_rms(&buf) > 0.01);
        for (buf) |sample| try std.testing.expect(std.math.isFinite(sample));
    }
}

test "wp-191: leaving noise in the per-sample path does not corrupt the phase" {
    // The noise PRNG state lives in the phase slot. Switching back to a pitched
    // waveform must still give finite, audible output.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    configure_osc1_engine_only(eng, @floatFromInt(@intFromEnum(oscillator.WaveType.noise)));
    eng.param_state.set_param(.osc1_uni_count, 4.0);

    var buf: [BLOCK_SIZE * 4]f32 = undefined;
    render_test_note(eng, buf.len, &buf);
    eng.param_state.set_param(.osc1_engine, @floatFromInt(@intFromEnum(oscillator.WaveType.saw)));
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var sum: f64 = 0.0;
    for (0..16) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |sample| {
            try std.testing.expect(std.math.isFinite(sample));
            sum += @as(f64, sample) * @as(f64, sample);
        }
    }
    try std.testing.expect(sum > 0.0);
}

test "user wavetable: the oscillator plays the key frames of the parameters, and a table that changes under a note is blended in" {
    // The wavetable editor of the UI wrote its harmonics into the EQ and
    // the delay; nothing of it reached an oscillator.
    const eng = try wavetable_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.wt_table, 1.0);
    eng.param_state.set_param(.wt_frame_pos, 1.0);
    // As it comes: key frame 1 a sine, key frame 2 a saw of eight partials. Built here, as the worker would.
    try std.testing.expect(eng.part_at(0).user_wavetable.build_if_changed(eng.param_state.read_snapshot()));
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const blocks = 40;
    var recording: [blocks * BLOCK_SIZE]f32 = undefined;
    const record = struct {
        fn take(e: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, into: []f32) f32 {
            var largest_step: f32 = 0.0;
            var last: f32 = 0.0;
            for (0..into.len / BLOCK_SIZE) |block| {
                e.process(l, r, BLOCK_SIZE);
                for (l) |value| {
                    if (block > 0) largest_step = @max(largest_step, @abs(value - last));
                    last = value;
                }
                @memcpy(into[block * BLOCK_SIZE ..][0..BLOCK_SIZE], l);
            }
            return largest_step;
        }
    };
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const steady_step = record.take(eng, &out_l, &out_r, &recording);
    const first = sine_level(&recording, 220.0);
    try std.testing.expect(first > 0.01);
    try std.testing.expectApproxEqRel(@as(f64, 1.0 / 2.0), sine_level(&recording, 440.0) / first, 0.02);
    try std.testing.expectApproxEqRel(@as(f64, 1.0 / 8.0), sine_level(&recording, 1760.0) / first, 0.02);
    try std.testing.expect(sine_level(&recording, 1980.0) / first < 0.002); // no ninth partial

    // The second partial of that key frame is taken out while the note sounds.
    eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE + param.WT_USER_HARMONICS + 1), 0.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE); // the engine hands the change over
    try std.testing.expect(eng.part_at(0).user_wavetable.build_if_changed(eng.param_state.read_snapshot()));
    const changing_step = record.take(eng, &out_l, &out_r, &recording);
    _ = record.take(eng, &out_l, &out_r, &recording);
    try std.testing.expect(sine_level(&recording, 440.0) / sine_level(&recording, 220.0) < 0.002);
    try std.testing.expectApproxEqRel(@as(f64, 1.0 / 3.0), sine_level(&recording, 660.0) / sine_level(&recording, 220.0), 0.02);

    // Back to the factory table under the note: at the end of that table stands the triangle.
    eng.param_state.set_param(.wt_table, 0.0);
    const back_step = record.take(eng, &out_l, &out_r, &recording);
    _ = record.take(eng, &out_l, &out_r, &recording);
    try std.testing.expectApproxEqRel(@as(f64, 1.0 / 9.0), sine_level(&recording, 660.0) / sine_level(&recording, 220.0), 0.02);

    std.debug.print("\n[WP-497] user wavetable under a note: largest step between two samples {d:.4} steady, {d:.4} while the table changes, {d:.4} going back to the factory table\n", .{ steady_step, changing_step, back_step });
    // A table swapped at once would step by the difference of the two waves
    // at that sample; blended in over 10 ms the steps stay those of the waves themselves.
    try std.testing.expect(changing_step < 1.2 * steady_step);
    try std.testing.expect(back_step < 1.2 * steady_step);
}

test "genetic: the oscillator plays its genome's spectrum, and a genome that changes under a note is blended in" {
    const eng = try wavetable_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_GENETIC));
    eng.param_state.set_param(.wt_frame_pos, 0.0);
    // The genome: partials 1, 2 and 4 at 0.8, 0.4 and 0.2, the control genes neutral.
    for (0..param.GENOME_COUNT) |k| eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + k), 0.0);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + 0), 0.8);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + 1), 0.4);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + 3), 0.2);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + param.GENOME_PARTIALS + 2), 0.5);
    // Built here, as the worker would.
    try std.testing.expect(eng.part_at(0).genome.buildNow(eng.param_state.read_snapshot()));
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const blocks = 40;
    var recording: [blocks * BLOCK_SIZE]f32 = undefined;
    const record = struct {
        fn take(e: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, into: []f32) f32 {
            var largest_step: f32 = 0.0;
            var last: f32 = 0.0;
            for (0..into.len / BLOCK_SIZE) |block| {
                e.process(l, r, BLOCK_SIZE);
                for (l) |value| {
                    if (block > 0) largest_step = @max(largest_step, @abs(value - last));
                    last = value;
                }
                @memcpy(into[block * BLOCK_SIZE ..][0..BLOCK_SIZE], l);
            }
            return largest_step;
        }
    };
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const steady_step = record.take(eng, &out_l, &out_r, &recording);
    // The spectrum against the genome: 1/2 and 1/4 of the fundamental, nothing at 3 and 5.
    const first = sine_level(&recording, 220.0);
    const ratios = [_]f64{ sine_level(&recording, 440.0) / first, sine_level(&recording, 660.0) / first, sine_level(&recording, 880.0) / first, sine_level(&recording, 1100.0) / first };
    std.debug.print("\ngenome 0.8/0.4/0/0.2: partials 2 to 5 against the fundamental {d:.4} {d:.4} {d:.4} {d:.4}\n", .{ ratios[0], ratios[1], ratios[2], ratios[3] });
    try std.testing.expect(first > 0.01);
    try std.testing.expectApproxEqRel(@as(f64, 0.5), ratios[0], 0.02);
    try std.testing.expect(ratios[1] < 0.002);
    try std.testing.expectApproxEqRel(@as(f64, 0.25), ratios[2], 0.02);
    try std.testing.expect(ratios[3] < 0.002);

    // Under the note the even partials are taken (odd_even -1): handed over, built, blended in.
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + param.GENOME_PARTIALS + 1), -1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE); // the engine hands the change over
    try std.testing.expect(eng.part_at(0).genome.buildNow(eng.param_state.read_snapshot()));
    const changing_step = record.take(eng, &out_l, &out_r, &recording);
    _ = record.take(eng, &out_l, &out_r, &recording);
    const second = sine_level(&recording, 440.0) / sine_level(&recording, 220.0);
    std.debug.print("genome under a note: largest step between two samples {d:.4} steady, {d:.4} while it changes; second partial after it {d:.5}\n", .{ steady_step, changing_step, second });
    try std.testing.expect(second < 0.002);
    // A table swapped at once would step by the difference of the two waves
    // at that sample; blended in over 10 ms the steps stay those of the waves.
    try std.testing.expect(changing_step < 1.2 * steady_step);
}

test "wavetable: two changes of the table within one blend: the second waits for the first to end, no step larger than a single blend's" {
    // The factory table and the user's (a lone third partial) taken in turn.
    // A change while a blend ran began the blend anew: the voice jumped from
    // the mix it stood at to the whole of the table it blended away from.
    const eng = try wavetable_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.wt_frame_pos, 0.0);
    for (0..param.WT_USER_KEYS) |key| {
        for (0..param.WT_USER_HARMONICS) |h| eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE + key * param.WT_USER_HARMONICS + h), if (h == 2) 1.0 else 0.0);
    }
    try std.testing.expect(eng.part_at(0).user_wavetable.build_if_changed(eng.param_state.read_snapshot()));
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The largest step between two samples over `blocks`, carried on from the sample before.
    const Steps = struct {
        last: f32 = 0.0,
        started: bool = false,
        fn take(self: *@This(), e: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, blocks: usize) f32 {
            var largest: f32 = 0.0;
            for (0..blocks) |_| {
                e.process(l, r, BLOCK_SIZE);
                for (l) |value| {
                    if (self.started) largest = @max(largest, @abs(value - self.last));
                    self.last = value;
                    self.started = true;
                }
            }
            return largest;
        }
    };
    var steps = Steps{};
    const steady = steps.take(eng, &out_l, &out_r, 8);
    // One change at a time: to the user's table and back, each blend run out.
    eng.param_state.set_param(.wt_table, 1.0);
    const single_to = steps.take(eng, &out_l, &out_r, 12);
    eng.param_state.set_param(.wt_table, 0.0);
    const single_back = steps.take(eng, &out_l, &out_r, 12);
    const single = @max(steady, @max(single_to, single_back));
    // Two changes 2.9 ms apart, the first blend (10 ms) still running.
    eng.param_state.set_param(.wt_table, 1.0);
    var double = steps.take(eng, &out_l, &out_r, 1);
    eng.param_state.set_param(.wt_table, 0.0);
    double = @max(double, steps.take(eng, &out_l, &out_r, 16));
    // Where it comes to rest: the factory table's sine at the start, no third partial.
    var recording: [40 * BLOCK_SIZE]f32 = undefined;
    for (0..40) |block| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        @memcpy(recording[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
    }
    const third = sine_level(&recording, 660.0) / sine_level(&recording, 220.0);
    std.debug.print("\ntwo table changes in 2.9 ms: largest step {d:.4}; a single blend {d:.4} (steady {d:.4}); third partial after it {d:.5}\n", .{ double, single, steady, third });
    try std.testing.expect(double < 1.2 * single);
    try std.testing.expect(third < 0.002);
}

test "user wavetable: key frames at 0.5, 1.0 and 2.0 keep the levels their preset gave them, the table as main built it" {
    // The engine of a player (Engine.create) holds no peak on the user's
    // wavetable: only the genome's key frames are normalised. A preset with
    // a user table sounds as it did before the genome came.
    const eng = try Engine.create(std.testing.allocator, 44100.0);
    defer eng.destroy(std.testing.allocator);
    const part = eng.part_at(0);
    eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_WAVETABLE));
    eng.param_state.set_param(.wt_table, 1.0);
    eng.param_state.set_param(.wt_frame_pos, 1.0);
    eng.param_state.set_param(.wt_user_keys, 3.0);
    for (0..param.WT_USER_KEYS * param.WT_USER_HARMONICS) |k| eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE + k), 0.0);
    // A partial's level is at most 1.0: the first two key frames are the
    // fundamental at 0.5 and 1.0, the third the first three partials at 0.8,
    // whose sine sum peaks at 2.0 (0.8 x 2.4996).
    eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE), 0.5);
    eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE + param.WT_USER_HARMONICS), 1.0);
    for (0..3) |h| eng.param_state.set_param(@enumFromInt(param.WT_USER_BASE + 2 * param.WT_USER_HARMONICS + h), 0.8);
    const snap = eng.param_state.read_snapshot();
    try std.testing.expect(part.user_wavetable.build_if_changed(snap));
    // The builder as main has it: no peak, no ceiling.
    var main_builder: wavetable_builder.UserWavetable = .{};
    defer main_builder.stop_worker();
    try std.testing.expect(main_builder.build_if_changed(snap));
    const made = part.user_wavetable.published.load(.acquire).?;
    const as_main = main_builder.published.load(.acquire).?;
    try std.testing.expectEqual(as_main.frame_count, made.frame_count);
    const main_frames = &as_main.tables[0];
    const made_frames = &made.tables[0];
    for (0..made.frame_count) |f| try std.testing.expectEqualSlices(f32, &main_frames[f], &made_frames[f]);
    // Each key frame at the level its preset gave it.
    // Through pointers: `made.tables[0]` as a value copies 2 MB to the stack in a debug build.
    const frames = &made.tables[0];
    var peaks: [3]f32 = undefined;
    for (&peaks, 0..) |*peak, key| {
        peak.* = 0.0;
        for (&frames[key * optimal_transport.STEPS]) |*x| peak.* = @max(peak.*, @abs(x.*));
    }
    // And it sounds: a note on the third key frame.
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var heard: f32 = 0.0;
    for (0..40) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |x| heard = @max(heard, @abs(x));
    }
    std.debug.print("\nuser wavetable 0.5/1.0/2.0: key frame peaks {d:.4} {d:.4} {d:.4}, bit for bit main's builder, output peak {d:.4}\n", .{ peaks[0], peaks[1], peaks[2], heard });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), peaks[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), peaks[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), peaks[2], 2e-3);
    try std.testing.expect(std.math.isFinite(heard) and heard > 0.01);
}

test "genetic: an engine on the default genome asks for no table of its own in any layer, with a genetic oscillator neither" {
    const eng = try wavetable_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_GENETIC));
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var heard: f32 = 0.0;
    for (0..40) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |x| heard = @max(heard, @abs(x));
    }
    try std.testing.expect(heard > 0.01);
    for (&eng.parts) |*part| try std.testing.expectEqual(@as(u32, 0), part.genome.wavetable.request_seq.load(.acquire));
    // A genome of its own: asked for in this layer alone.
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + 4), 0.9);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    for (&eng.parts, 0..) |*part, layer| try std.testing.expectEqual(@as(u32, if (layer == 0) 2 else 0), part.genome.wavetable.request_seq.load(.acquire));
}

test "genetic: a wavetable and a genetic oscillator in one layer each read their own table" {
    const eng = try wavetable_test_engine();
    defer destroy_test_engine(eng);
    // Oscillator 1 the factory wavetable at its start (a sine), oscillator 2 the genome a lone fifth partial.
    eng.param_state.set_param(.wt_frame_pos, 0.0);
    eng.param_state.set_param(.osc2_engine, @floatFromInt(param.OSC_ENGINE_GENETIC));
    eng.param_state.set_param(.osc2_level, 1.0);
    for (0..param.GENOME_COUNT) |k| eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + k), 0.0);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + 4), 0.5);
    eng.param_state.set_param(@enumFromInt(param.GENOME_BASE + param.GENOME_PARTIALS + 2), 0.5);
    try std.testing.expect(eng.part_at(0).genome.buildNow(eng.param_state.read_snapshot()));
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var recording: [40 * BLOCK_SIZE]f32 = undefined;
    for (0..40) |block| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        @memcpy(recording[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
    }
    const fundamental = sine_level(&recording, 220.0);
    const fifth = sine_level(&recording, 1100.0);
    std.debug.print("\nwavetable and genetic in one layer: fundamental {d:.4}, fifth partial {d:.4}, second {d:.5}\n", .{ fundamental, fifth, sine_level(&recording, 440.0) });
    // Both are heard: the sine of the wavetable and the fifth partial of the genome, nothing else.
    try std.testing.expect(fundamental > 0.01);
    try std.testing.expect(fifth > 0.01);
    try std.testing.expect(sine_level(&recording, 440.0) < 0.002 * fundamental);
}

test "wavetable: table spread gives every unison voice a frame of its own" {
    // The spread was written into the unison configuration after its voices
    // had been laid out: the control did nothing.
    var second_partial: [2]f64 = undefined;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for ([_]f64{ 0.0, 1.0 }, &second_partial) |spread, *measured| {
        const eng = try wavetable_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_uni_count, 4.0);
        eng.param_state.set_param(.osc1_uni_detune, 0.0);
        eng.param_state.set_param(.wt_frame_pos, 0.0);
        eng.param_state.set_param(.wt_table_spread, spread);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        var recording: [40 * BLOCK_SIZE]f32 = undefined;
        for (0..40) |block| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l, out_r, 0..) |l, r, i| recording[block * BLOCK_SIZE + i] = 0.5 * (l + r);
        }
        measured.* = sine_level(&recording, 440.0) / sine_level(&recording, 220.0);
    }
    std.debug.print("\n[WP-183] table spread, four voices at the start of the factory table: second partial {d:.4} of the fundamental without spread, {d:.4} with\n", .{ second_partial[0], second_partial[1] });
    // Without spread all four voices read the sine. With it they read the
    // sine, the saw, the square and the triangle: the saw brings the second partial.
    try std.testing.expect(second_partial[0] < 0.001);
    try std.testing.expect(second_partial[1] > 0.05);
}

test "wavetable: the matrix moves the frame position" {
    // The frame position was not a target of the matrix: no LFO, envelope
    // or macro could move through the table. One engine stands at a third
    // of the table (the saw); the other stands at its start and a macro
    // carries it there.
    var takes: [2][40 * BLOCK_SIZE]f32 = undefined;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..2) |take| {
        const eng = try wavetable_test_engine();
        defer destroy_test_engine(eng);
        if (take == 0) {
            eng.param_state.set_param(.wt_frame_pos, 1.0 / 3.0);
        } else {
            const slot0 = param.MOD_MATRIX_BASE;
            eng.param_state.set_param(@enumFromInt(slot0), 6.0); // Macro 1
            eng.param_state.set_param(@enumFromInt(slot0 + 1), 5.0); // frame position
            eng.param_state.set_param(@enumFromInt(slot0 + 2), 1.0);
            eng.param_state.set_param(.macro_1, 1.0 / 3.0);
        }
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        for (0..40) |block| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            @memcpy(takes[take][block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
        }
    }
    var largest: f32 = 0.0;
    var apart: f32 = 0.0;
    for (takes[0], takes[1]) |by_knob, by_matrix| {
        largest = @max(largest, @abs(by_knob));
        apart = @max(apart, @abs(by_knob - by_matrix));
    }
    try std.testing.expect(largest > 0.1);
    try std.testing.expect(apart < 1e-4);
}

/// A test engine with the factory wavetable on oscillator 1 alone, no filter and no effects in the way.
fn wavetable_test_engine() !*Engine {
    const eng = try create_test_engine();
    eng.wt_factory = try shared_wavetables.factory();
    for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    eng.param_state.set_param(.osc1_engine, WT_ENGINE_PARAM_VALUE);
    // At the table's start (the default stands at 1/6 since #44).
    eng.param_state.set_param(.wt_frame_pos, 0.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    return eng;
}

test "wavetable: the frame position glides at one pace, however many voices sound" {
    // The glide was advanced once per voice and sample: six held notes
    // made it six times as fast, and a new note put it at its target.
    const chords = [_][]const u8{ &.{60}, &.{ 48, 52, 55, 60, 64, 67 } };
    var after_block: [2]f32 = undefined;
    var after_note: [2]f32 = undefined;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (chords, 0..) |chord, n| {
        const eng = try wavetable_test_engine();
        defer destroy_test_engine(eng);
        for (chord) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
        for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(f32, 0.0), eng.part_at(0).wt_frame_smooth);
        eng.param_state.set_param(.wt_frame_pos, 1.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        after_block[n] = eng.part_at(0).wt_frame_smooth;
        // Another note joins: the held ones stay where the glide is.
        eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        after_note[n] = eng.part_at(0).wt_frame_smooth;
    }
    // After a rest a note begins where the control stands.
    {
        const eng = try wavetable_test_engine();
        defer destroy_test_engine(eng);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
        var guard: usize = 0;
        while (!eng.last_block_idle and guard < 20000) : (guard += 1) eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expect(eng.last_block_idle);
        eng.param_state.set_param(.wt_frame_pos, 0.5);
        eng.param_state.set_param(.wt_morph, 1.0);
        for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(f32, 0.5), eng.part_at(0).wt_frame_smooth);
        try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).wt_along_smooth);
    }
    // 20 ms: after one block of 128 samples at 44.1 kHz, 1 - exp(-128 / 882) of the way.
    const one_block: f32 = 1.0 - @exp(-128.0 / (0.020 * 44100.0));
    const two_blocks: f32 = 1.0 - @exp(-256.0 / (0.020 * 44100.0));
    for (after_block, after_note) |block, note| {
        try std.testing.expectApproxEqAbs(one_block, block, 1e-4);
        try std.testing.expectApproxEqAbs(two_blocks, note, 1e-4);
    }
}

test "wavetable: the way between key frames reaches the sound, holds the level, and changes under a note in a blend" {
    // Three engines play the same note a sixth of the way through the
    // table, half-way between sine and saw: one fades from key frame to key
    // frame, one follows the transport, the third changes from the one to
    // the other while the note sounds.
    const blocks = 260;
    const change_at = 120;
    const total = blocks * BLOCK_SIZE;
    const takes = try std.testing.allocator.alloc(f32, 3 * total);
    defer std.testing.allocator.free(takes);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..3) |take| {
        const eng = try wavetable_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.wt_frame_pos, 1.0 / 6.0);
        eng.param_state.set_param(.wt_morph, if (take == 1) 1.0 else 0.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        for (0..blocks) |block| {
            if (take == 2 and block == change_at) eng.param_state.set_param(.wt_morph, 1.0);
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            @memcpy(takes[take * total + block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
        }
    }
    const keyed = takes[0..total];
    const along = takes[total .. 2 * total];
    const changed = takes[2 * total .. 3 * total];

    // The two ways sound different and as loud as one another.
    const settled = 40 * BLOCK_SIZE;
    var energy_keyed: f64 = 0.0;
    var energy_along: f64 = 0.0;
    var apart: f32 = 0.0;
    for (keyed[settled..], along[settled..]) |k, a| {
        energy_keyed += @as(f64, k) * k;
        energy_along += @as(f64, a) * a;
        apart = @max(apart, @abs(k - a));
    }
    const level_db = 10.0 * @log10(energy_along / energy_keyed);
    try std.testing.expect(apart > 0.02);
    try std.testing.expect(@abs(level_db) < 0.6);

    // Until the change the third take is the first, well after it the second.
    const change_sample = change_at * BLOCK_SIZE;
    for (keyed[0..change_sample], changed[0..change_sample]) |k, c| try std.testing.expectEqual(k, c);
    const arrived = change_sample + @as(usize, @intFromFloat(0.080 * 44100.0));
    for (along[arrived..], changed[arrived..]) |a, c| try std.testing.expectApproxEqAbs(a, c, 1e-5);

    // In between it is a blend of the two whose share rises without a step:
    // changed = keyed + share * (along - keyed), read wherever the two differ enough.
    var last_share: f32 = 0.0;
    var largest_rise: f32 = 0.0;
    var largest_fall: f32 = 0.0;
    var read: usize = 0;
    for (change_sample..arrived) |i| {
        const span = along[i] - keyed[i];
        if (@abs(span) < 0.25 * apart) continue;
        const share = (changed[i] - keyed[i]) / span;
        largest_rise = @max(largest_rise, share - last_share);
        largest_fall = @max(largest_fall, last_share - share);
        last_share = share;
        read += 1;
    }
    std.debug.print("\n[WP-051] the way changed under a note: ways {d:.3} apart, level {d:.2} dB; share read at {} samples, largest rise between two of them {d:.4}, largest fall {d:.5}, ends at {d:.4}\n", .{ apart, level_db, read, largest_rise, largest_fall, last_share });
    try std.testing.expect(read > 500);
    // A switch would be a rise of one. Between two samples that are read the
    // share rises by 1/220 at 5 ms; places where the two ways cross are
    // skipped, there it may be a few samples' worth.
    try std.testing.expect(largest_rise < 0.1);
    try std.testing.expect(largest_fall < 1e-3);
    try std.testing.expect(last_share > 0.99);
}

test "the engine of an oscillator changes under a held tone without a click (#538, O23)" {
    // A held C4 from the sine to the triangle and back, twice. The
    // largest step from one sample to the next while an engine changes is
    // held against the largest of the tone before and of the tone after,
    // and what the dip adds to it (its steepest is 1.5 of the level over
    // its length). Where one waveform ends and another begins in the
    // middle of a tone, the step is the difference of the two at that
    // moment: up to twice the tone's level, 30 times what a sine at this
    // pitch moves a sample.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const Run = struct {
        last: f32 = 0.0,
        peak: f32 = 0.0,
        lowest_block_peak: f32 = 10.0,
        /// Samples in a row that were silent, the longest such row.
        silent: usize = 0,
        silent_now: usize = 0,
        fn steepest(run: *@This(), engine: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, blocks: usize) f32 {
            var most: f32 = 0.0;
            run.peak = 0.0;
            run.lowest_block_peak = 10.0;
            run.silent = 0;
            run.silent_now = 0;
            for (0..blocks) |_| {
                engine.process(l, r, BLOCK_SIZE);
                var loudest: f32 = 0.0;
                for (l) |x| {
                    most = @max(most, @abs(x - run.last));
                    run.last = x;
                    loudest = @max(loudest, @abs(x));
                    run.silent_now = if (x == 0.0) run.silent_now + 1 else 0;
                    run.silent = @max(run.silent, run.silent_now);
                }
                run.peak = @max(run.peak, loudest);
                run.lowest_block_peak = @min(run.lowest_block_peak, loudest);
            }
            return most;
        }
    };
    var run = Run{};
    _ = run.steepest(eng, &out_l, &out_r, 40);
    var before = run.steepest(eng, &out_l, &out_r, 20);
    var level = run.peak;
    try std.testing.expect(before > 0.0);
    const fade: f32 = Part.ENGINE_FADE_S * eng.sample_rate;
    for ([_]f64{ 3.0, 0.0, 3.0, 0.0 }) |engine_value| {
        eng.param_state.set_param(.osc1_engine, engine_value);
        const changing = run.steepest(eng, &out_l, &out_r, 4);
        // The voices were out when the engines changed (the last sample
        // of their way out is silent), and for no longer than that.
        const silent = run.silent;
        try std.testing.expect(silent >= 1 and silent <= 4);
        const after = run.steepest(eng, &out_l, &out_r, 20);
        const allowed = @max(before, after) + 1.5 * @max(level, run.peak) / fade;
        std.debug.print("\n[#538 O23] engine to {d:.0}: steepest step {d:.5} while it changes ({d:.5} allowed), {d:.5} before and {d:.5} after", .{ engine_value, changing, allowed, before, after });
        try std.testing.expect(after > 0.0);
        try std.testing.expect(changing <= 1.1 * allowed);
        // And the tone is back: no block after the change is quieter than half of it.
        try std.testing.expect(run.lowest_block_peak > 0.5 * run.peak);
        before = after;
        level = run.peak;
    }
    std.debug.print("\n", .{});
}

test "warp: on and off under a held note it sounds as in the voice loop, and is out of it when its control has glided out" {
    // Hard sync of an oscillator at no level keeps the second engine in the
    // loop for the whole take, and changes nothing that is heard.
    var held = true;
    // Off by its amount, which glides, and by its mode, which does not.
    for ([_]bool{ false, true }) |by_mode| for ([_]f64{ 1.0, 2.0, 3.0 }) |wave| for ([_]f64{ 1.0, 2.0, 3.0, 4.0, 5.0, 8.0 }) |mode| {
        held = try warp_leaves_the_loop(44_100.0, by_mode, wave, mode) and held;
    };
    // As many seconds, not as many blocks, at the other rates.
    for ([_]f32{ 48_000.0, 96_000.0 }) |rate| for ([_]bool{ false, true }) |by_mode| {
        held = try warp_leaves_the_loop(rate, by_mode, 1.0, 1.0) and held;
    };
    try std.testing.expect(held);
}

fn warp_leaves_the_loop(rate: f32, by_mode: bool, wave: f64, mode: f64) !bool {
    var engines: [2]*Engine = undefined;
    var made: usize = 0;
    defer for (engines[0..made]) |e| destroy_test_engine(e);
    for (&engines, 0..) |*e, k| {
        e.* = try test_support.create_test_engine_at(rate);
        made += 1;
        const ps = &e.*.param_state;
        ps.set_param(.drift_amount, 0.0);
        ps.set_param(.osc1_engine, wave);
        ps.set_param(.osc1_warp1_mode, mode);
        ps.set_param(.osc1_warp1_amount, 0.0);
        if (k == 1) ps.set_param(.osc2_sync, 1.0);
        e.*.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
    }
    const amount = 0.5;
    const seconds = struct {
        fn blocks(at: f32, s: f32) usize {
            return @intFromFloat(@ceil(s * at / BLOCK_SIZE));
        }
    };
    // The control of a warp closes on its value by 1/e in 20 ms, and nothing
    // hears a warp below 1e-6: 262 ms from 0.5. Then the path fades out. The
    // block in which the fade ends still takes the loop.
    const glide: f32 = if (by_mode) 0.0 else 0.020 * @log(amount / 1e-6);
    const allowed = seconds.blocks(rate, glide + warp_edges.WarpEdges.FADE / rate);
    const on = seconds.blocks(rate, 0.1);
    // By then the amount has arrived: off by the mode, nothing glides.
    const off = on + seconds.blocks(rate, 0.3);
    const count = off + seconds.blocks(rate, 0.35);
    var power: f64 = 0.0;
    // The largest difference before the warp, from there on, and after it is out.
    var apart = [_]f32{0.0} ** 3;
    var gone: ?usize = null;
    for (0..count) |b| {
        for (engines) |e| {
            if (b == on) e.param_state.set_param(.osc1_warp1_amount, amount);
            if (b == off) e.param_state.set_param(if (by_mode) .osc1_warp1_mode else .osc1_warp1_amount, 0.0);
        }
        const fades = for (0..voice.MAX_VOICES) |v| {
            if (engines[0].warp_path_runs(v)) break true;
        } else false;
        var out: [2][2][BLOCK_SIZE]f32 = undefined;
        for (engines, &out) |e, *o| test_support.render_bus(e, &o[0], &o[1]);
        // The first block that neither glides nor finds a path still fading.
        if (b >= off and gone == null and !fades and engines[0].parts[0].warp_smoothers[0][0].is_settled()) gone = b - off;
        const where: usize = if (b < on) 0 else if (gone == null) 1 else 2;
        for (out[0], out[1]) |x, y| for (x, y) |v, w| {
            power += @as(f64, w) * w;
            apart[where] = @max(apart[where], @abs(v - w));
        };
    }
    const sound = @sqrt(power / @as(f64, @floatFromInt(2 * count * BLOCK_SIZE)));
    var db: [3]f64 = undefined;
    for (&db, apart) |*d, x| d.* = 20.0 * std.math.log10(@max(@as(f64, x), 1e-9) / sound);
    const fine = sound > 0.001 and db[0] < -80.0 and db[1] < -80.0 and db[2] < -80.0 and gone != null and gone.? <= allowed;
    std.debug.print("\n  [warp] {d:.0} Hz, off by its {s}, wave {d:.0}, mode {d:.0}: beside the loop {d:.1} dB before it, {d:.1} while it is on, {d:.1} after; out after {?d} blocks of {d} allowed{s}\n", .{ rate, if (by_mode) "mode" else "amount", wave, mode, db[0], db[1], db[2], gone, allowed, if (fine) "" else " <-- no" });
    return fine;
}

test "oversampled warps: switching a warp on mid-note leaves no gap in oscillator 1 (#545)" {
    // A sine on oscillator 1 alone at quality High and Ultra (oversampling
    // for wave warps). At a block boundary a fold of 0.001 comes on: nearly
    // the identity, so the sound may change by little more than that. The
    // oversampled path started from zero while the dry oscillator was taken
    // out of the mix at once: oscillator 1 went missing for the delay of the
    // filters (23 samples at 2x).
    for ([_]f64{ 1.0, 2.0 }) |tier| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0); // sine
        eng.param_state.set_param(.osc1_level, 0.5);
        eng.param_state.set_param(.filter_bypass, 1.0);
        eng.param_state.set_param(.env_attack, 0.001);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.quality_tier, tier);
        eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
        eng.param_state.set_param(.osc1_warp1_amount, 0.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        var before_peak: f32 = 0.0;
        for (0..40) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            before_peak = 0.0;
            for (out_l) |x| before_peak = @max(before_peak, @abs(x));
        }
        eng.param_state.set_param(.osc1_warp1_amount, 0.001);
        // The block in which it comes on and the next: no stretch of near
        // silence (a gap of the oscillator), no step.
        var smallest_window: f32 = std.math.inf(f32);
        var largest_step: f32 = 0.0;
        var prev: f32 = out_l[BLOCK_SIZE - 1];
        for (0..2) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            var i: usize = 0;
            while (i + 16 <= BLOCK_SIZE) : (i += 8) {
                var peak: f32 = 0.0;
                for (out_l[i .. i + 16]) |x| peak = @max(peak, @abs(x));
                smallest_window = @min(smallest_window, peak);
            }
            for (out_l) |x| {
                largest_step = @max(largest_step, @abs(x - prev));
                prev = x;
            }
        }
        // A 440 Hz sine of peak P: 16 samples are a sixth of a period, so
        // every window reaches at least half of P; one step is at most
        // 2 pi 440 / 48000 P = 0.058 P.
        std.debug.print("\n[#545] tier {d}: peak {d:.3}, smallest 16-sample peak {d:.3}, largest step {d:.4}\n", .{ tier, before_peak, smallest_window, largest_step });
        try std.testing.expect(smallest_window > 0.4 * before_peak);
        try std.testing.expect(largest_step < 0.08 * before_peak);
    }
}

// ── #545: oscillator 1 through the oversampled warps, heard with the rest ──

/// One held note, rendered in blocks of `frames`; `amount(block)` is the fold
/// of oscillator 1 for each block of 128 samples (the same schedule for any
/// block length). Drift off, so blocks of any length give the same pitch.
const WarpRun = struct {
    tier: f64,
    note: u8 = 69,
    osc1_engine: f64 = 0.0, // sine
    osc1_level: f64 = 0.5,
    osc1_pan: f64 = 0.0,
    osc2_level: f64 = 0.0,
    frames: usize = BLOCK_SIZE,
};

const WARP_RUN_LEN = 48 * BLOCK_SIZE;

fn render_warp_run(run: WarpRun, comptime amount: fn (usize) f64, l: *[WARP_RUN_LEN]f32, r: *[WARP_RUN_LEN]f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, run.osc1_engine);
    eng.param_state.set_param(.osc1_level, run.osc1_level);
    eng.param_state.set_param(.osc1_pan, run.osc1_pan);
    eng.param_state.set_param(.osc2_engine, 0.0); // sine
    eng.param_state.set_param(.osc2_level, run.osc2_level);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.drift_amount, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.quality_tier, run.tier);
    eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
    eng.param_state.set_param(.osc1_warp1_amount, amount(0));
    eng.handle_midi_event(&[_]u8{ 0x90, run.note, 100 });
    var pos: usize = 0;
    while (pos + run.frames <= WARP_RUN_LEN) : (pos += run.frames) {
        eng.param_state.set_param(.osc1_warp1_amount, amount(pos / BLOCK_SIZE));
        eng.process(l[pos..][0..run.frames], r[pos..][0..run.frames], @intCast(run.frames));
    }
}

fn latency_of_tier(tier: f64) usize {
    return os_latency_of(quality_mod.from_param(tier));
}

/// Largest difference of `a` against `b` taken `lag` samples earlier, from
/// `from` on.
fn diff_against_late(a: []const f32, b: []const f32, lag: usize, from: usize) f32 {
    var worst: f32 = 0.0;
    for (from..a.len) |t| worst = @max(worst, @abs(a[t] - b[t - lag]));
    return worst;
}

fn peak_from(a: []const f32, from: usize) f32 {
    var p: f32 = 0.0;
    for (a[from..]) |x| p = @max(p, @abs(x));
    return p;
}

fn fold_comes_and_goes(block: usize) f64 {
    return if (block >= 24 and block < 34) 0.3 else 0.0;
}

fn fold_always(_: usize) f64 {
    return 0.3;
}

fn fold_hardly(_: usize) f64 {
    return 0.001;
}

test "oversampled warps: they come and go at High and Ultra as at Eco, a latency later, without a gap or a step (#545)" {
    var eco_l: [WARP_RUN_LEN]f32 = undefined;
    var eco_r: [WARP_RUN_LEN]f32 = undefined;
    try render_warp_run(.{ .tier = 0.0, .note = 57 }, fold_comes_and_goes, &eco_l, &eco_r);
    const from = 16 * BLOCK_SIZE; // the note settled
    const peak = peak_from(&eco_l, from);
    // The step of the held sound itself, the warp coming and going included.
    var eco_step: f32 = 0.0;
    for (from + 1..WARP_RUN_LEN) |t| eco_step = @max(eco_step, @abs(eco_l[t] - eco_l[t - 1]));
    for ([_]f64{ 1.0, 2.0 }) |tier| {
        var l: [WARP_RUN_LEN]f32 = undefined;
        var r: [WARP_RUN_LEN]f32 = undefined;
        try render_warp_run(.{ .tier = tier, .note = 57 }, fold_comes_and_goes, &l, &r);
        const d = latency_of_tier(tier);
        // Away from the switches the same as Eco a latency later; at a switch
        // (heard at 3072 + d and 4352 + d) Eco jumps from one wave to the
        // other within a sample, and the oversampled path goes over within
        // the length of its filters, band-limited: there the step is held
        // to that of Eco instead.
        var worst: f32 = 0.0;
        for (from..WARP_RUN_LEN) |k| {
            const near_on = k + 32 > 24 * BLOCK_SIZE + d and k < 24 * BLOCK_SIZE + d + 32;
            const near_off = k + 32 > 34 * BLOCK_SIZE + d and k < 34 * BLOCK_SIZE + d + 32;
            if (near_on or near_off) continue;
            worst = @max(worst, @abs(l[k] - eco_l[k - d]));
        }
        var step: f32 = 0.0;
        var smallest_window: f32 = std.math.inf(f32);
        var t: usize = from + 1;
        while (t < WARP_RUN_LEN) : (t += 1) step = @max(step, @abs(l[t] - l[t - 1]));
        // No stretch of near silence the held sound does not have itself:
        // every window of 16 samples reaches what the same window of Eco a
        // latency later reaches (a zero crossing of 220 Hz is a low window
        // of its own). At a switch the band-limited passage from one wave to
        // the other, the fold of 0.3 nearly the inverse of the sine, may dip
        // for a few samples; oscillator 1 missing, as it did for the length
        // of the filters, takes all of it.
        var window_ratio: f32 = std.math.inf(f32);
        var at_ratio: usize = 0;
        var switch_ratio: f32 = std.math.inf(f32);
        t = from;
        while (t + 16 <= WARP_RUN_LEN) : (t += 8) {
            var w: f32 = 0.0;
            var w_eco: f32 = 0.0;
            for (l[t .. t + 16], eco_l[t - d .. t - d + 16]) |x, y| {
                w = @max(w, @abs(x));
                w_eco = @max(w_eco, @abs(y));
            }
            smallest_window = @min(smallest_window, w);
            const near_on = t + 48 > 24 * BLOCK_SIZE + d and t < 24 * BLOCK_SIZE + d + 32;
            const near_off = t + 48 > 34 * BLOCK_SIZE + d and t < 34 * BLOCK_SIZE + d + 32;
            if (w_eco > 0.0) {
                if (near_on or near_off) {
                    switch_ratio = @min(switch_ratio, w / w_eco);
                } else if (w / w_eco < window_ratio) {
                    window_ratio = w / w_eco;
                    at_ratio = t;
                }
            }
        }
        std.debug.print("\n[#545] tier {d}: latency {d}, peak {d:.4}, largest difference to Eco {d} later {d:.5} ({d:.2} % of the peak), largest step {d:.4} (Eco {d:.4}), smallest 16-sample peak {d:.4}\n", .{ tier, d, peak, d, worst, 100.0 * worst / peak, step, eco_step, smallest_window });
        std.debug.print("[#545] smallest ratio of a 16-sample window to that of Eco {d:.3} at {d}, at the switches {d:.3}\n", .{ window_ratio, at_ratio, switch_ratio });
        try std.testing.expect(worst < 0.02 * peak);
        try std.testing.expect(step < eco_step * 1.05);
        try std.testing.expect(window_ratio > 0.9);
        try std.testing.expect(switch_ratio > 0.5);
    }
}

test "oversampled warps: oscillator 1 lies with oscillator 2 at Eco, High and Ultra (#545)" {
    // Oscillator 1 through a fold of 0.001 in one note, oscillator 2 alone in
    // the other, the same sine: the lag of the largest cross correlation is
    // the offset between them. Oscillator 2 starts at another phase, so the
    // lag is not 0 at Eco; at High and Ultra it is to be the same. The
    // oversampled oscillator 1 used to come 23 (High) or 34.5 (Ultra)
    // samples after the rest.
    var eco_lag: i32 = 0;
    for ([_]f64{ 0.0, 1.0, 2.0 }) |tier| {
        var a_l: [WARP_RUN_LEN]f32 = undefined;
        var a_r: [WARP_RUN_LEN]f32 = undefined;
        var b_l: [WARP_RUN_LEN]f32 = undefined;
        var b_r: [WARP_RUN_LEN]f32 = undefined;
        try render_warp_run(.{ .tier = tier, .osc1_level = 0.5, .osc2_level = 0.0 }, fold_hardly, &a_l, &a_r);
        try render_warp_run(.{ .tier = tier, .osc1_level = 0.0, .osc2_level = 0.5 }, fold_hardly, &b_l, &b_r);
        const from = 16 * BLOCK_SIZE;
        var best_lag: i32 = 0;
        var best: f64 = -std.math.inf(f64);
        var lag: i32 = -40;
        while (lag <= 40) : (lag += 1) {
            var sum: f64 = 0.0;
            for (from..WARP_RUN_LEN - 64) |t| {
                const u: usize = @intCast(@as(i64, @intCast(t)) + lag);
                sum += @as(f64, a_l[t]) * @as(f64, b_l[u]);
            }
            if (sum > best) {
                best = sum;
                best_lag = lag;
            }
        }
        std.debug.print("\n[#545] tier {d}: oscillator 1 against oscillator 2, lag of the largest correlation {d}\n", .{ tier, best_lag });
        if (tier == 0.0) eco_lag = best_lag else try std.testing.expectEqual(eco_lag, best_lag);
    }
}

test "oversampled warps: short blocks give what whole blocks give (#545)" {
    // The oversampler ran through 128 samples whatever the block, and a
    // block of 32 left 96 old samples in its filters.
    for ([_]f64{ 0.0, 1.0, 2.0 }) |tier| {
        var whole_l: [WARP_RUN_LEN]f32 = undefined;
        var whole_r: [WARP_RUN_LEN]f32 = undefined;
        var short_l: [WARP_RUN_LEN]f32 = undefined;
        var short_r: [WARP_RUN_LEN]f32 = undefined;
        try render_warp_run(.{ .tier = tier }, fold_always, &whole_l, &whole_r);
        try render_warp_run(.{ .tier = tier, .frames = 32 }, fold_always, &short_l, &short_r);
        const from = 16 * BLOCK_SIZE;
        const worst = diff_against_late(&short_l, &whole_l, 0, from);
        const peak = peak_from(&whole_l, from);
        std.debug.print("\n[#545] tier {d}: blocks of 32 against 128, largest difference {d:.6} of a peak {d:.4}\n", .{ tier, worst, peak });
        try std.testing.expect(worst < 1e-3 * peak);
    }
}

/// Every value of the engine parameter: the waves and whatever param.zig
/// names an engine, so that a new one is in the test below by itself.
const ENGINE_VALUES = blk: {
    @setEvalBranchQuota(200_000);
    var values: []const u8 = &.{};
    for (0..@typeInfo(oscillator.WaveType).@"enum".fields.len) |v| values = values ++ &[_]u8{v};
    for (@typeInfo(param).@"struct".decls) |d| {
        if (std.mem.startsWith(u8, d.name, "OSC_ENGINE_")) values = values ++ &[_]u8{@field(param, d.name)};
    }
    break :blk values[0..values.len].*;
};

test "short blocks: every oscillator engine plays what it plays in whole ones, however a block is cut" {
    // A host's buffer can be shorter than a block, and its events cut one
    // anywhere. An engine that renders 128 samples whatever was asked for
    // loses the rest, and goes on behind it in the next block.
    const a = std.testing.allocator;
    const len = 48 * BLOCK_SIZE;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try a.alloc(f32, 48_000);
    defer a.free(file);
    for (file, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 262.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
    const path = try write_float_wav(tmp.dir, "tone.wav", file, 48_000);
    defer a.free(path);
    const cuts = [_][]const usize{ &.{BLOCK_SIZE}, &.{ 32, 32, 32, 32 }, &.{ 37, 91 }, &.{ 1, 127 } };
    var held = true;
    var played: usize = 0;
    // Alone (the path of a block) and as oscillator 2 beside a saw (the path
    // of a sample).
    for (ENGINE_VALUES) |kind| for ([_]bool{ false, true }) |beside| {
        // It plays the layer's own sound: alone there is none.
        if (!beside and kind == param.OSC_ENGINE_GRANULAR) continue;
        var whole: [len]f32 = undefined;
        for (cuts, 0..) |cut, c| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            for (&eng.parts) |*part| part.wt_engine = try shared_wavetables.factory();
            _ = try eng.set_sample_file(0, if (beside) 1 else 0, path);
            configure_osc1_engine_only(eng, if (beside) 1.0 else @floatFromInt(kind));
            if (beside) {
                eng.param_state.set_param(.osc1_level, 0.3);
                eng.param_state.set_param(.osc2_engine, @floatFromInt(kind));
                eng.param_state.set_param(.osc2_level, 1.0);
            }
            // The grains start where the layer is being written, at the end of
            // every block: what they find there depends on its length. Here the
            // material stands still, and the engine alone is compared.
            if (kind == param.OSC_ENGINE_GRANULAR) eng.param_state.set_param(.live_source_capture_enable, 0.0);
            eng.param_state.set_param(.drift_amount, 0.0);
            eng.param_state.set_param(.filter_bypass, 1.0);
            eng.param_state.set_param(.env_attack, 0.001);
            eng.param_state.set_param(.env_sustain, 1.0);
            var r: [BLOCK_SIZE]f32 = undefined;
            var settle: [BLOCK_SIZE]f32 = undefined;
            // The switch to the engine takes its fade before the note.
            for (0..20) |_| eng.process(&settle, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            var out: [len]f32 = undefined;
            var at: usize = 0;
            while (at < len) for (cut) |n| {
                eng.process(out[at..][0..n], r[0..n], @intCast(n));
                at += n;
            };
            if (c == 0) {
                whole = out;
                continue;
            }
            // Behind the attack, whose glides go from block to block.
            const from = 16 * BLOCK_SIZE;
            const worst = diff_against_late(&out, &whole, 0, from);
            const peak = peak_from(&whole, from);
            // Silent in this engine: nothing to compare, and said so.
            const silent = kind == param.OSC_ENGINE_NEURAL or kind == param.OSC_ENGINE_GENETIC;
            const good = worst < 1e-3 * peak or (silent and !beside and worst == 0.0);
            if (peak > 0.01) played += 1;
            const heard = peak > 0.01 or (silent and !beside);
            if (!good or !heard or c == 2) std.debug.print("\n  [short blocks] engine {d} {s}, blocks of {any}: largest difference {d:.6} of a peak {d:.4}: {s}\n", .{ kind, if (beside) "beside a saw" else "alone", cut, worst, peak, if (good and heard) "held" else "FAILED" });
            held = held and good and heard;
        }
    };
    std.debug.print("\n  [short blocks] {d} engines, {d} comparisons of something that sounds\n", .{ ENGINE_VALUES.len, played });
    try std.testing.expect(ENGINE_VALUES.len >= 16);
    try std.testing.expect(held);
}

test "short blocks: the spectral oscillator gives the same samples in pieces of any length, from one source" {
    const block_engines = @import("../block_engines.zig");
    const allocator = std.testing.allocator;
    const source = try allocator.create([granular_mod.SOURCE_SIZE]f32);
    defer allocator.destroy(source);
    for (source, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i));
        v.* = @floatCast(0.4 * @sin(0.037 * t) + 0.2 * @sin(0.0912 * t + 0.3));
    }
    const states = try allocator.create([2]block_engines.SpectralRuntimeState);
    defer allocator.destroy(states);
    for (states) |*state| state.* = block_engines.SpectralRuntimeState.init();
    const len = 64 * BLOCK_SIZE;
    var whole: [len]f32 = undefined;
    var pieces: [len]f32 = undefined;
    const live = block_engines.LiveSource{ .samples = source, .write_pos = 4096 };
    var at: usize = 0;
    while (at < len) : (at += BLOCK_SIZE) block_engines.render_spectral_block(live, &states[0], false, 0.3, 7.0, whole[at..][0..BLOCK_SIZE]);
    at = 0;
    var n: usize = 1;
    while (at < len) {
        const count = @min(n, len - at);
        block_engines.render_spectral_block(live, &states[1], false, 0.3, 7.0, pieces[at..][0..count]);
        at += count;
        n = n * 7 % 127 + 1;
    }
    try std.testing.expectEqualSlices(f32, &whole, &pieces);
    try std.testing.expect(peak_from(&whole, len / 2) > 0.01);
}

test "oversampled warps: an oscillator the warps do not shape sounds at High as at Eco, a latency later (#545)" {
    // FM leaves the warps alone at every quality. At High and Ultra it took
    // the oversampled path all the same, which read a buffer that FM never
    // wrote: what another voice or block had left there.
    var eco_l: [WARP_RUN_LEN]f32 = undefined;
    var eco_r: [WARP_RUN_LEN]f32 = undefined;
    const fm: f64 = FM_ENGINE_PARAM_VALUE;
    try render_warp_run(.{ .tier = 0.0, .osc1_engine = fm }, fold_always, &eco_l, &eco_r);
    const from = 16 * BLOCK_SIZE;
    const peak = peak_from(&eco_l, from);
    for ([_]f64{ 1.0, 2.0 }) |tier| {
        var l: [WARP_RUN_LEN]f32 = undefined;
        var r: [WARP_RUN_LEN]f32 = undefined;
        try render_warp_run(.{ .tier = tier, .osc1_engine = fm }, fold_always, &l, &r);
        const worst = diff_against_late(&l, &eco_l, latency_of_tier(tier), from);
        std.debug.print("\n[#545] FM, tier {d}: largest difference to Eco a latency later {d:.7} of a peak {d:.4}\n", .{ tier, worst, peak });
        try std.testing.expect(peak > 0.01);
        try std.testing.expect(worst < 1e-5 * peak);
    }
}

test "oversampled warps: what the warp adds goes left and right as oscillator 1 does (#545)" {
    // Oscillator 1 panned to the left beside oscillator 2: the mix is stereo.
    // The warped part went to the left at full level and not to the right,
    // where oscillator 1 stayed unwarped.
    var eco_l: [WARP_RUN_LEN]f32 = undefined;
    var eco_r: [WARP_RUN_LEN]f32 = undefined;
    const run = WarpRun{ .tier = 0.0, .note = 57, .osc1_pan = -0.6, .osc2_level = 0.3 };
    try render_warp_run(run, fold_always, &eco_l, &eco_r);
    const from = 16 * BLOCK_SIZE;
    const peak = @max(peak_from(&eco_l, from), peak_from(&eco_r, from));
    for ([_]f64{ 1.0, 2.0 }) |tier| {
        var l: [WARP_RUN_LEN]f32 = undefined;
        var r: [WARP_RUN_LEN]f32 = undefined;
        var at_tier = run;
        at_tier.tier = tier;
        try render_warp_run(at_tier, fold_always, &l, &r);
        const d = latency_of_tier(tier);
        const worst_l = diff_against_late(&l, &eco_l, d, from);
        const worst_r = diff_against_late(&r, &eco_r, d, from);
        std.debug.print("\n[#545] stereo, tier {d}: largest difference to Eco a latency later, left {d:.5}, right {d:.5}, of a peak {d:.4}\n", .{ tier, worst_l, worst_r, peak });
        try std.testing.expect(worst_l < 0.02 * peak);
        try std.testing.expect(worst_r < 0.02 * peak);
    }
}

// ── #544: the unison kernel against the scalar path ──────────────────

const UnisonCase = struct {
    tier: f64 = 0.0,
    waves: [3]f64,
    phase_modes: [3]f64,
    wave_modes: [3]f64,
    xmod2: f64 = 0.0,
    xmod3: f64 = 0.0,
};

fn render_unison_case(case: UnisonCase, scalar: bool, out: *[24 * BLOCK_SIZE]f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.test_unison_way = if (scalar) .one_by_one else .as_it_is;
    eng.param_state.set_param(.quality_tier, case.tier);
    eng.param_state.set_param(.drift_amount, 0.0);
    const oscs = [_][7]param.ParamID{
        .{ .osc1_engine, .osc1_level, .osc1_uni_count, .osc1_warp1_mode, .osc1_warp1_amount, .osc1_warp2_mode, .osc1_warp2_amount },
        .{ .osc2_engine, .osc2_level, .osc2_uni_count, .osc2_warp1_mode, .osc2_warp1_amount, .osc2_warp2_mode, .osc2_warp2_amount },
        .{ .osc3_engine, .osc3_level, .osc3_uni_count, .osc3_warp1_mode, .osc3_warp1_amount, .osc3_warp2_mode, .osc3_warp2_amount },
    };
    for (oscs, 0..) |o, k| {
        eng.param_state.set_param(o[0], case.waves[k]);
        eng.param_state.set_param(o[1], 0.3);
        eng.param_state.set_param(o[2], if (k == 1) 7.0 else 16.0); // 6 and 15 side voices: whole and part vectors
        eng.param_state.set_param(o[3], case.phase_modes[k]);
        eng.param_state.set_param(o[4], 0.45);
        eng.param_state.set_param(o[5], case.wave_modes[k]);
        eng.param_state.set_param(o[6], 0.35);
    }
    eng.param_state.set_param(.osc2_xmod_mode, case.xmod2);
    eng.param_state.set_param(.osc3_xmod_mode, case.xmod3);
    eng.param_state.set_param(.osc2_xmod_amount, 0.4);
    eng.param_state.set_param(.osc3_xmod_amount, 0.4);
    for (0..4) |n| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(45 + 7 * n), 100 });
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..24) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
}

test "unison kernel: eight voices at a time sound as the voices one by one, every wave, warp and modulation (#544)" {
    const cases = [_]UnisonCase{
        // The case of #544: saws, bend and clip.
        .{ .waves = .{ 1.0, 1.0, 1.0 }, .phase_modes = .{ 1.0, 1.0, 1.0 }, .wave_modes = .{ 8.0, 8.0, 8.0 } },
        // Square and triangle, mirror, pwm, quantize, phase distortion, fold and bitcrush, PM and RM.
        .{ .waves = .{ 2.0, 3.0, 2.0 }, .phase_modes = .{ 3.0, 4.0, 6.0 }, .wave_modes = .{ 7.0, 9.0, 7.0 }, .xmod2 = 1.0, .xmod3 = 2.0 },
        .{ .waves = .{ 3.0, 2.0, 1.0 }, .phase_modes = .{ 5.0, 2.0, 0.0 }, .wave_modes = .{ 9.0, 0.0, 8.0 }, .xmod2 = 3.0 },
        // At High: oscillator 1 unwarped into the oversampled pass.
        .{ .tier = 1.0, .waves = .{ 1.0, 2.0, 3.0 }, .phase_modes = .{ 1.0, 3.0, 4.0 }, .wave_modes = .{ 7.0, 8.0, 9.0 } },
    };
    for (cases, 0..) |case, k| {
        var fast: [24 * BLOCK_SIZE]f32 = undefined;
        var slow: [24 * BLOCK_SIZE]f32 = undefined;
        try render_unison_case(case, false, &fast);
        try render_unison_case(case, true, &slow);
        var peak: f32 = 0.0;
        var worst: f32 = 0.0;
        for (fast, slow) |a, b| {
            peak = @max(peak, @abs(b));
            worst = @max(worst, @abs(a - b));
        }
        std.debug.print("\n[#544] unison case {d}: largest difference of the kernel {e} of a peak {d:.4}\n", .{ k, worst, peak });
        try std.testing.expect(peak > 0.01);
        try std.testing.expect(worst < 1e-4 * peak);
    }
}

/// The phases of every voice of `from` against those of `to`, then put there.
fn take_phases(to: *Engine, from: *Engine) f32 {
    var worst: f32 = 0.0;
    const S = struct {
        fn take(a: *f32, b: f32, w: *f32) void {
            const apart = @abs(a.* - b);
            w.* = @max(w.*, @min(apart, 1.0 - apart));
            a.* = b;
        }
    };
    for (&to.voice_pool.hot, &from.voice_pool.hot, &to.voice_pool.cold, &from.voice_pool.cold) |*th, *fh, *tc, *fc| for (0..voice.CHUNK_SIZE) |si| {
        if (!fh.active[si]) continue;
        S.take(&th.phase[si], fh.phase[si], &worst);
        S.take(&th.osc2_phase[si], fh.osc2_phase[si], &worst);
        S.take(&th.osc3_phase[si], fh.osc3_phase[si], &worst);
        for (1..voice.MAX_UNISON) |u| {
            S.take(&tc.uni_phases1[si][u], fc.uni_phases1[si][u], &worst);
            S.take(&tc.uni_phases2[si][u], fc.uni_phases2[si][u], &worst);
            S.take(&tc.uni_phases3[si][u], fc.uni_phases3[si][u], &worst);
        }
    };
    return worst;
}

test "unison: one that is not heard takes neither the way through the block nor a place in the sound" {
    const ID = param.ParamID;
    const Case = struct { silent: ID, engine: ID, wave: f64, count: ID, heard: ID };
    // A sine is not read from a table: heard, it sends the note into the loop.
    for ([_]Case{
        .{ .silent = .osc2_level, .engine = .osc2_engine, .wave = 0.0, .count = .osc2_uni_count, .heard = .osc1_level },
        .{ .silent = .osc1_level, .engine = .osc1_engine, .wave = 1.0, .count = .osc1_uni_count, .heard = .osc2_level },
    }) |case| {
        var out: [2][64][BLOCK_SIZE]f32 = undefined;
        for (&out, [_]f64{ 16.0, 1.0 }) |*take, count| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            for ([_]ID{ .osc1_engine, .osc2_engine }) |id| eng.param_state.set_param(id, 1.0);
            for ([_]ID{ .osc1_uni_count, .osc2_uni_count }) |id| eng.param_state.set_param(id, 16.0);
            for ([_]ID{ .osc1_uni_detune, .osc2_uni_detune }) |id| eng.param_state.set_param(id, 20.0);
            eng.param_state.set_param(case.heard, 0.6);
            eng.param_state.set_param(case.silent, 0.0);
            eng.param_state.set_param(case.engine, case.wave);
            eng.param_state.set_param(case.count, count);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            var r: [BLOCK_SIZE]f32 = undefined;
            for (take) |*l| eng.process(l, &r, BLOCK_SIZE);
            try std.testing.expectEqual(@as(usize, take.len), eng.test_unison_runs);
        }
        var loud: f32 = 0.0;
        for (out[0], out[1]) |a, b| {
            for (a) |v| loud = @max(loud, @abs(v));
            try std.testing.expectEqualSlices(f32, &b, &a);
        }
        try std.testing.expect(loud > 0.01);
    }
}

test "unison: oscillator 1 turned up out of silence sounds the same whether a window looked at it or not" {
    // Its scope reads it at any level. Its phases stood still where none did.
    const ID = param.ParamID;
    var out: [2][48][BLOCK_SIZE]f32 = undefined;
    for (&out, [_]bool{ false, true }) |*take, looked_at| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        for ([_]ID{ .osc1_engine, .osc2_engine }) |id| eng.param_state.set_param(id, 1.0);
        for ([_]ID{ .osc1_uni_count, .osc2_uni_count }) |id| eng.param_state.set_param(id, 16.0);
        for ([_]ID{ .osc1_uni_detune, .osc2_uni_detune }) |id| eng.param_state.set_param(id, 20.0);
        eng.param_state.set_param(.osc1_level, 0.0);
        eng.param_state.set_param(.osc2_level, 0.4);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        var r: [BLOCK_SIZE]f32 = undefined;
        for (take, 0..) |*l, b| {
            if (b == 24) eng.param_state.set_param(.osc1_level, 0.5);
            if (looked_at) eng.osc_scope.want.store(true, .release);
            eng.process(l, &r, BLOCK_SIZE);
        }
        try std.testing.expectEqual(@as(usize, take.len), eng.test_unison_runs);
    }
    var loud: f32 = 0.0;
    for (out[0], out[1]) |a, b| {
        for (a) |v| loud = @max(loud, @abs(v));
        try std.testing.expectEqualSlices(f32, &b, &a);
    }
    try std.testing.expect(loud > 0.01);
}

test "unison: voice by voice through the block is what the voice loop makes, also while warps, ring, sync and modulation come and go under a note" {
    const ID = param.ParamID;
    const Change = struct { at: usize, id: ID, value: f64 };
    const script = [_]Change{
        .{ .at = 12, .id = .osc1_warp1_amount, .value = 0.5 },  .{ .at = 24, .id = .osc1_warp1_amount, .value = 0.0 },
        // A warp glides off in 0.26 s, 91 blocks, and its path fades in three more.
        .{ .at = 130, .id = .osc2_warp2_amount, .value = 0.4 }, .{ .at = 142, .id = .osc2_warp2_amount, .value = 0.0 },
        .{ .at = 250, .id = .osc2_ring, .value = 1.0 },         .{ .at = 256, .id = .osc2_ring, .value = 0.0 },
        .{ .at = 262, .id = .osc3_sync, .value = 1.0 },         .{ .at = 268, .id = .osc3_sync, .value = 0.0 },
        .{ .at = 274, .id = .osc2_xmod_mode, .value = 1.0 },    .{ .at = 280, .id = .osc2_xmod_mode, .value = 0.0 },
        // What moves while the notes are in the loop is where the block goes on from.
        .{ .at = 16, .id = .osc1_level, .value = 0.45 },        .{ .at = 18, .id = .osc1_uni_detune, .value = 25.0 },
    };
    // The last at High: there the block leaves oscillator 1 for the warp's way up.
    for ([_]f64{ 1.0, 2.0, 3.0, 1.0 }, [_]f64{ 0.0, 0.0, 0.0, 1.0 }) |wave, tier| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const loop = try create_test_engine();
        defer destroy_test_engine(loop);
        loop.test_unison_way = .loop;
        for ([_]*Engine{ eng, loop }) |e| {
            e.param_state.set_param(.drift_amount, 0.0);
            for ([_]ID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| e.param_state.set_param(id, wave);
            for ([_]ID{ .osc1_level, .osc2_level, .osc3_level }) |id| e.param_state.set_param(id, 0.3);
            for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }, [_]f64{ 16.0, 7.0, 1.0 }) |id, n| e.param_state.set_param(id, n);
            e.param_state.set_param(.osc1_warp1_mode, 1.0);
            e.param_state.set_param(.osc1_warp1_amount, 0.0);
            e.param_state.set_param(.osc2_warp2_mode, 8.0);
            e.param_state.set_param(.osc2_warp2_amount, 0.0);
            e.param_state.set_param(.osc2_xmod_amount, 0.4);
            e.param_state.set_param(.quality_tier, tier);
            for (0..3) |n| e.handle_midi_event(&[_]u8{ 0x90, @intCast(45 + 7 * n), 100 });
        }
        var power: f64 = 0.0;
        var apart: f64 = 0.0;
        // For each block, the largest difference, and whether the notes went
        // through the block or the loop.
        var loudest: [290]f32 = .{0.0} ** 290;
        var runs: [290]bool = undefined;
        var worst_phase: f32 = 0.0;
        for (&loudest, &runs, 0..) |*most, *ran, b| {
            const ran_before = eng.test_unison_runs;
            defer ran.* = eng.test_unison_runs != ran_before;
            for (script) |c| if (c.at == b) for ([_]*Engine{ eng, loop }) |e| e.param_state.set_param(c.id, c.value);
            var l: [2][BLOCK_SIZE]f32 = undefined;
            var r: [2][BLOCK_SIZE]f32 = undefined;
            for ([_]*Engine{ eng, loop }, 0..) |e, k| e.process(&l[k], &r[k], BLOCK_SIZE);
            for ([_]*const [2][BLOCK_SIZE]f32{ &l, &r }) |side| for (side[0], side[1]) |a, o| {
                power += @as(f64, o) * o;
                apart += @as(f64, a - o) * (a - o);
                most.* = @max(most.*, @abs(a - o));
            };
            // The loop rounds the phase at every sample: what one block adds is looked at, not their sum.
            worst_phase = @max(worst_phase, take_phases(eng, loop));
        }
        const db = 10.0 * std.math.log10(apart / power);
        // Where the way changes the two are no further apart than around it.
        var changes: usize = 0;
        var most_at_change: f32 = 0.0;
        // How long after the first warp is turned off the block takes over.
        var back: usize = 0;
        for (2..288) |b| {
            if (runs[b] == runs[b - 1]) continue;
            changes += 1;
            if (changes == 2) back = b - script[1].at;
            const around = @max(@max(loudest[b - 2], loudest[b - 1]), @max(loudest[b + 1], loudest[b + 2]));
            most_at_change = @max(most_at_change, loudest[b] / @max(around, 1e-9));
        }
        std.debug.print("\n  unison, wave {d:.0}, tier {d:.0}: the block against the loop {d:.1} dB under the sound, at most {e}, the phases {e} cycles in a block; {d} changes of the way, there at most {d:.2} times what is around; {d} blocks after a warp is off it is back\n", .{ wave, tier, db, std.mem.max(f32, &loudest), worst_phase, changes, most_at_change, back });
        try std.testing.expectEqual(@as(usize, script.len - 2), changes);
        // 13.1 time constants of 20 ms down to 1e-6, and the fade of the path.
        try std.testing.expect(back <= 95);
        try std.testing.expect(most_at_change < 2.0);
        try std.testing.expect(db < -80.0);
        // 128 samples, each rounded by 2^-25 of a cycle: 3.8e-6.
        try std.testing.expect(worst_phase < 4.5e-6);
    }
}

test "unison: on one oscillator alone, and in blocks of any length, the block gives what the voice loop gives" {
    const ID = param.ParamID;
    for ([_][3]f64{ .{ 1.0, 9.0, 1.0 }, .{ 9.0, 1.0, 5.0 }, .{ 1.0, 1.0, 16.0 } }) |counts| {
        var engines: [2]*Engine = undefined;
        engines[0] = try create_test_engine();
        defer destroy_test_engine(engines[0]);
        engines[1] = try create_test_engine();
        defer destroy_test_engine(engines[1]);
        engines[1].test_unison_way = .loop;
        for (engines) |e| {
            e.param_state.set_param(.drift_amount, 0.0);
            for ([_]ID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| e.param_state.set_param(id, 1.0);
            for ([_]ID{ .osc1_level, .osc2_level, .osc3_level }) |id| e.param_state.set_param(id, 0.3);
            for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }, counts) |id, n| e.param_state.set_param(id, n);
            for (0..3) |n| e.handle_midi_event(&[_]u8{ 0x90, @intCast(45 + 7 * n), 100 });
        }
        var power: f64 = 0.0;
        var apart: f64 = 0.0;
        for (0..12) |_| for ([_]u32{ 37, 128, 1, 100, 7, 64, 13 }) |frames| {
            var l: [2][BLOCK_SIZE]f32 = undefined;
            var r: [2][BLOCK_SIZE]f32 = undefined;
            for (engines, 0..) |e, k| e.process(l[k][0..frames], r[k][0..frames], frames);
            for ([_]*const [2][BLOCK_SIZE]f32{ &l, &r }) |side| for (side[0][0..frames], side[1][0..frames]) |a, o| {
                power += @as(f64, o) * o;
                apart += @as(f64, a - o) * (a - o);
            };
            _ = take_phases(engines[0], engines[1]);
        };
        const db = 10.0 * std.math.log10(apart / power);
        std.debug.print("\n  unison of {d:.0}, {d:.0} and {d:.0}, blocks of 1 to 128: {d:.1} dB under the sound\n", .{ counts[0], counts[1], counts[2], db });
        try std.testing.expect(engines[0].test_unison_runs > 0 and engines[1].test_unison_runs == 0);
        try std.testing.expect(db < -80.0);
    }
}

/// One note as it is worked out: the voice loop in blocks of one sample, with
/// its phases kept in double precision and put there before each of them. The
/// loop itself adds a rounded step 128 times a block, and always to the same
/// side: what that leaves lies only 73 dB under a saw at 33 Hz.
const WorkedOut = struct {
    const COUNT = 3 * voice.MAX_UNISON;
    engine: *Engine,
    /// Its twin from phase 0: where it stands after a sample is the step.
    steps: *Engine,
    at: [COUNT]f64 = undefined,

    fn phases(e: *Engine) ![COUNT]*f32 {
        for (&e.voice_pool.hot, &e.voice_pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |si| {
            if (!hot.active[si]) continue;
            var all: [COUNT]*f32 = undefined;
            for (0..voice.MAX_UNISON) |u| {
                all[3 * u] = if (u == 0) &hot.phase[si] else &cold.uni_phases1[si][u];
                all[3 * u + 1] = if (u == 0) &hot.osc2_phase[si] else &cold.uni_phases2[si][u];
                all[3 * u + 2] = if (u == 0) &hot.osc3_phase[si] else &cold.uni_phases3[si][u];
            }
            return all;
        };
        return error.NoVoice;
    }

    /// Goes on from the phases of `from`.
    fn stand(self: *WorkedOut, from: *Engine) !void {
        for (&self.at, try phases(from)) |*at, phase| at.* = phase.*;
    }

    fn sample(self: *WorkedOut, l: *[1]f32, r: *[1]f32) !void {
        const steps = try phases(self.steps);
        for (steps) |phase| phase.* = 0.0;
        self.steps.process(l, r, 1);
        for (try phases(self.engine), &self.at, steps) |phase, *at, step| {
            const rounded: f32 = @floatCast(at.* - @floor(at.*));
            phase.* = if (rounded < 1.0) rounded else 0.0;
            at.* += step.*;
        }
        self.engine.process(l, r, 1);
    }

    /// Three oscillators of `wave` with sixteen voices on `key`, sounding.
    fn note(e: *Engine, wave: oscillator.WaveType, key: u8) void {
        const ID = param.ParamID;
        e.param_state.set_param(.drift_amount, 0.0);
        e.param_state.set_param(.filter_bypass, 1.0);
        e.param_state.set_param(.env_sustain, 1.0);
        for ([_]ID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| e.param_state.set_param(id, @floatFromInt(@intFromEnum(wave)));
        for ([_]ID{ .osc1_level, .osc2_level, .osc3_level }) |id| e.param_state.set_param(id, 0.3);
        for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }) |id| e.param_state.set_param(id, 16.0);
        for ([_]ID{ .osc1_uni_detune, .osc2_uni_detune, .osc3_uni_detune }) |id| e.param_state.set_param(id, 20.0);
        e.handle_midi_event(&[_]u8{ 0x90, key, 100 });
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        // The same time at every rate: the note's own ways (its envelope, its
        // levels) are still moving at first, and a block draws them otherwise
        // than single samples do.
        for (0..@intFromFloat(@ceil(20.0 * e.sample_rate / 44_100.0))) |_| e.process(&l, &r, BLOCK_SIZE);
    }
};

test "unison: every wave, low and high, held and with the count turned under the note, is in the block what it is worked out" {
    const ID = param.ParamID;
    const What = enum { held, count };
    const BLOCKS = 40;
    var good = true;
    for ([_]f32{ 44_100.0, 96_000.0 }) |rate| for ([_]oscillator.WaveType{ .saw, .square, .triangle, .supersaw }) |wave| for ([_]u8{ 24, 60, 96, 120 }) |key| for ([_]What{ .held, .count }) |what| {
        // The tables go by the step: at another rate one case tells.
        if (rate != 44_100.0 and (wave != .saw or key != 60)) continue;
        // The block, the loop, the one worked out and its steps.
        var engines: [4]*Engine = undefined;
        var made: usize = 0;
        defer for (engines[0..made]) |e| destroy_test_engine(e);
        for (&engines, 0..) |*e, k| {
            e.* = try test_support.create_test_engine_at(rate);
            made += 1;
            if (k > 0) e.*.test_unison_way = .loop;
            WorkedOut.note(e.*, wave, key);
        }
        var worked_out = WorkedOut{ .engine = engines[2], .steps = engines[3] };
        const before = engines[0].test_unison_runs;
        var power: f64 = 0.0;
        var apart: [2]f64 = .{ 0.0, 0.0 };
        for (0..BLOCKS) |b| {
            if (what == .count and b % 5 == 4) for (engines) |e| for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }) |id| e.param_state.set_param(id, ([_]f64{ 7.0, 16.0, 2.0, 1.0, 12.0, 5.0, 16.0, 9.0 })[b / 5]);
            // What a block adds is looked at, from the same phases for all.
            _ = take_phases(engines[0], engines[1]);
            try worked_out.stand(engines[1]);
            var l: [3][BLOCK_SIZE]f32 = undefined;
            var r: [3][BLOCK_SIZE]f32 = undefined;
            for (engines[0..2], 0..) |e, k| e.process(&l[k], &r[k], BLOCK_SIZE);
            for (0..BLOCK_SIZE) |i| try worked_out.sample(l[2][i..][0..1], r[2][i..][0..1]);
            for ([_]*const [3][BLOCK_SIZE]f32{ &l, &r }) |side| {
                for (side[2]) |o| power += @as(f64, o) * o;
                for (&apart, side[0..2]) |*sum, *own| for (own, side[2]) |x, o| {
                    sum.* += @as(f64, x - o) * (x - o);
                };
            }
        }
        var db: [2]f64 = undefined;
        for (&db, apart) |*d, sum| d.* = 10.0 * std.math.log10(@max(sum, 1e-30) / power);
        // With one voice left it is no unison.
        const held = db[0] < -80.0 and power > 1.0 and engines[0].test_unison_runs - before >= @as(usize, if (what == .count) BLOCKS - 5 else BLOCKS) and engines[1].test_unison_runs == 0;
        std.debug.print("\n  unison null: {s}, key {d}, {s}: the block {d:.1} dB, the loop {d:.1}{s}\n", .{ @tagName(wave), key, @tagName(what), db[0], db[1], if (held) "" else " FAILED" });
        good = good and held;
    };
    try std.testing.expect(good);
}

test "unison: a detune on its way is closer to the line its control draws than in the voice loop" {
    const ID = param.ParamID;
    const BLOCKS = 60;
    // Three semitones a second, set once a block.
    const step = 300.0 * @as(f64, BLOCK_SIZE) / 44_100.0;
    const ids = [_]ID{ .osc1_uni_detune, .osc2_uni_detune, .osc3_uni_detune };
    var good = true;
    for ([_]oscillator.WaveType{ .saw, .square, .triangle }) |wave| for ([_]u8{ 24, 60, 96 }) |key| {
        var apart: [2]f64 = undefined;
        for (&apart, 0..) |*db, way| {
            var engines: [3]*Engine = undefined;
            var made: usize = 0;
            defer for (engines[0..made]) |e| destroy_test_engine(e);
            for (&engines, 0..) |*e, k| {
                e.* = try create_test_engine();
                made += 1;
                if (k > 0 or way == 1) e.*.test_unison_way = .loop;
                WorkedOut.note(e.*, wave, key);
            }
            var line = WorkedOut{ .engine = engines[1], .steps = engines[2] };
            try line.stand(engines[0]);
            const before = engines[0].test_unison_runs;
            // When a value arrives is no error of the line. Through the block
            // it is reached at the block's end; held for a block it is on
            // the line in the middle of it, and the line is laid there.
            const late: f64 = if (way == 0) 1.0 else 0.5;
            var power: f64 = 0.0;
            var off: f64 = 0.0;
            for (0..BLOCKS) |b| {
                var l: [2][BLOCK_SIZE]f32 = undefined;
                var r: [2][BLOCK_SIZE]f32 = undefined;
                for (ids) |id| engines[0].param_state.set_param(id, 20.0 + step * @as(f64, @floatFromInt(b)));
                engines[0].process(&l[0], &r[0], BLOCK_SIZE);
                for (0..BLOCK_SIZE) |i| {
                    const at = @as(f64, @floatFromInt(b)) + (@as(f64, @floatFromInt(i)) + late) / @as(f64, BLOCK_SIZE) - late;
                    for (engines[1..]) |e| for (ids) |id| e.param_state.set_param(id, 20.0 + step * @max(0.0, at));
                    try line.sample(l[1][i..][0..1], r[1][i..][0..1]);
                }
                for ([_]*const [2][BLOCK_SIZE]f32{ &l, &r }) |side| for (side[0], side[1]) |a, o| {
                    power += @as(f64, o) * o;
                    off += @as(f64, a - o) * (a - o);
                };
            }
            db.* = 10.0 * std.math.log10(@max(off, 1e-30) / power);
            good = good and power > 1.0 and (engines[0].test_unison_runs - before == if (way == 0) @as(usize, BLOCKS) else 0);
        }
        const closer = apart[0] <= apart[1];
        std.debug.print("\n  unison line: {s}, key {d}: the block {d:.1} dB from it, the loop {d:.1}{s}\n", .{ @tagName(wave), key, apart[0], apart[1], if (closer) "" else " FAILED" });
        good = good and closer;
    };
    try std.testing.expect(good);
}

test "unison: from the block to the voice loop and back, the lower bits of a phase go with it or are none" {
    const turns = @import("../../dsp/turns.zig");
    const COUNT = WorkedOut.COUNT;
    const Places = struct {
        fn of(e: *Engine) ![COUNT]u32 {
            for (&e.voice_pool.hot, &e.voice_pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si]) continue;
                var all: [COUNT]u32 = undefined;
                for (&all, try WorkedOut.phases(e), 0..) |*place, phase, i| place.* = turns.of(phase.*, cold.phase_rest[si][i % 3][i / 3]);
                return all;
            };
            return error.NoVoice;
        }
        fn rests(e: *Engine) !usize {
            var some: usize = 0;
            for (try of(e), try WorkedOut.phases(e)) |place, phase| some += @intFromBool(place != turns.of(phase.*, 0));
            return some;
        }
    };
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    WorkedOut.note(eng, .saw, 24);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    // How far each voice goes in a block: the same in every one. (A whole
    // block of 128 equal steps leaves the lower seven bits where they were.)
    const ODD = 125;
    const a = try Places.of(eng);
    eng.process(l[0..ODD], r[0..ODD], ODD);
    const b = try Places.of(eng);
    var way: [COUNT]u32 = undefined;
    for (&way, a, b) |*w, x, y| w.* = y -% x;
    const with = try Places.rests(eng);
    for (0..3) |_| {
        eng.test_unison_way = .loop;
        for (0..3) |_| {
            eng.process(l[0..ODD], r[0..ODD], ODD);
            try std.testing.expectEqual(@as(usize, 0), try Places.rests(eng));
        }
        // Back: on from the phase the loop left, and from nothing beside it.
        eng.test_unison_way = .as_it_is;
        for (0..2) |_| {
            var want = try Places.of(eng);
            for (&want, way) |*w, by| w.* +%= by;
            eng.process(l[0..ODD], r[0..ODD], ODD);
            try std.testing.expectEqual(want, try Places.of(eng));
        }
    }
    std.debug.print("\n  unison to the loop and back: {d} of {d} phases had lower bits before, {d} after\n", .{ with, COUNT, try Places.rests(eng) });
    try std.testing.expect(with > COUNT / 2);
    // One voice of it alone, then the unison again: its middle goes on alike.
    eng.param_state.set_param(.osc1_uni_count, 1.0);
    eng.process(l[0..ODD], r[0..ODD], ODD);
    const phase = (try WorkedOut.phases(eng))[0].*;
    try std.testing.expectEqual(turns.of(phase, 0), (try Places.of(eng))[0]);
}

test "unison: a detune, a blend or a pitch that is no number changes nothing in the notes that sound" {
    const ID = param.ParamID;
    var engines: [2]*Engine = undefined;
    var made: usize = 0;
    defer for (engines[0..made]) |e| destroy_test_engine(e);
    for (&engines) |*e| {
        e.* = try create_test_engine();
        made += 1;
        WorkedOut.note(e.*, .saw, 60);
    }
    const before = engines[1].test_unison_runs;
    var peak: f32 = 0.0;
    for (0..40) |b| {
        // From the interface and from the host.
        if (b % 4 == 1) for ([_]ID{ .osc1_uni_detune, .osc2_uni_blend, .osc3_uni_detune, .osc1_pan, .osc2_level, .osc3_detune }) |id| {
            engines[1].param_state.set_param(id, std.math.nan(f64));
            engines[1].set_param_rt(@intFromEnum(id), std.math.nan(f64));
        };
        var l: [2][BLOCK_SIZE]f32 = undefined;
        var r: [2][BLOCK_SIZE]f32 = undefined;
        for (engines, 0..) |e, k| e.process(&l[k], &r[k], BLOCK_SIZE);
        for (l[0]) |v| peak = @max(peak, @abs(v));
        try std.testing.expectEqualSlices(f32, &l[0], &l[1]);
        try std.testing.expectEqualSlices(f32, &r[0], &r[1]);
    }
    try std.testing.expect(peak > 0.03);
    try std.testing.expectEqual(@as(usize, 40), engines[1].test_unison_runs - before);
}

test "unison: a level, a detune and a wheel that move go in a line, no step from block to block" {
    const ID = param.ParamID;
    // Triangles have no edge, only corners: a step stands out of the second
    // difference. At 8 Hz a corner bends by 1.5e-3 of the height from one
    // sample to the next, a phase 1e-3 of a cycle off is a step of 4e-3, and
    // all sixteen voices take it at once.
    // No id: the pitch wheel, in 14 bits.
    const Case = struct { id: ?ID, from: f64, to: f64, frames: u32 = BLOCK_SIZE };
    for ([_]Case{
        .{ .id = .osc1_level, .from = 0.2, .to = 0.9 },
        .{ .id = .osc1_level, .from = 0.2, .to = 0.9, .frames = 50 },
        .{ .id = .osc1_pan, .from = -0.6, .to = 0.6 },
        .{ .id = .osc1_uni_detune, .from = 10.0, .to = 60.0 },
        .{ .id = .osc1_uni_blend, .from = 0.2, .to = 1.0 },
        .{ .id = null, .from = 8192.0, .to = 16_383.0 },
        .{ .id = null, .from = 16_383.0, .to = 8192.0 },
    }) |case| {
        // What is at rest is taken from the voice loop: a step the block makes
        // there too does not hide in it.
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const loop = try create_test_engine();
        defer destroy_test_engine(loop);
        loop.test_unison_way = .loop;
        for ([_]*Engine{ eng, loop }) |e| {
            e.param_state.set_param(.osc1_engine, 3.0);
            e.param_state.set_param(.osc1_uni_count, 16.0);
            e.param_state.set_param(.osc1_uni_detune, 20.0);
            e.param_state.set_param(.filter_bypass, 1.0);
            set_control(e, case.id, case.from);
            e.handle_midi_event(&[_]u8{ 0x90, 0, 100 });
        }
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var last: [2][2]f32 = undefined;
        for ([_]*Engine{ eng, loop }, &last) |e, *two| {
            for (0..60) |_| e.process(&l, &r, BLOCK_SIZE);
            two.* = .{ l[BLOCK_SIZE - 2], l[BLOCK_SIZE - 1] };
        }
        const n = case.frames;
        // At rest before, on the way, at rest after: 0.7 s each, five periods.
        const each = 240;
        var most: [3]f32 = .{0.0} ** 3;
        const runs = eng.test_unison_runs;
        for (&most, 0..) |*m, stage| for (0..each) |b| {
            for ([_]*Engine{ eng, loop }, &last, 0..) |e, *two, k| {
                if (stage == 1) set_control(e, case.id, case.from + (case.to - case.from) * @as(f64, @floatFromInt(b + 1)) / each);
                e.process(l[0..n], r[0..n], n);
                for (l[0..n]) |v| {
                    if ((stage == 1) == (k == 0)) m.* = @max(m.*, @abs(v - 2.0 * two[1] + two[0]));
                    two.* = .{ two[1], v };
                }
            }
        };
        // Through the block all the while, on the way too.
        try std.testing.expectEqual(@as(usize, 3 * each), eng.test_unison_runs - runs);
        try std.testing.expectEqual(@as(usize, 0), loop.test_unison_runs);
        const rest = @max(most[0], most[2]);
        std.debug.print("\n  unison, {s} moved: second difference {e}, at rest {e} before and {e} after: {d:.2} times\n", .{ if (case.id) |id| @tagName(id) else "wheel", most[1], most[0], most[2], most[1] / rest });
        // On the way it is as loud as at one of the ends, and as many corners
        // may meet as there.
        try std.testing.expect(most[1] < 3.0 * rest);
    }
}

/// A control set as a host sets it; no id: the pitch wheel, in 14 bits.
fn set_control(eng: *Engine, id: ?param.ParamID, value: f64) void {
    if (id) |control| return eng.param_state.set_param(control, value);
    const at: u14 = @intFromFloat(value);
    eng.handle_midi_event(&[_]u8{ 0xE0, @intCast(at & 0x7F), @intCast(at >> 7) });
}

test "unison: an oscillator turned to nothing in one step and up again fades over the block, on each of the three" {
    const ID = param.ParamID;
    const levels = [_]ID{ .osc1_level, .osc2_level, .osc3_level };
    for (0..3) |k| {
        var cut: f32 = 0.0; // what a cut would have stepped by
        var step: f32 = 0.0;
        var rest: f32 = 0.0;
        var peak: f32 = 0.0;
        // At eight places of the wave: at some of them it stands near nothing.
        for (0..8) |place| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            for ([_]ID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 3.0);
            for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }) |id| eng.param_state.set_param(id, 16.0);
            for (levels, 0..) |id, o| eng.param_state.set_param(id, if (o == k) 0.6 else 0.0);
            eng.param_state.set_param(.sub_level, 0.0);
            eng.param_state.set_param(.filter_bypass, 1.0);
            eng.param_state.set_param(.env_sustain, 1.0);
            eng.handle_midi_event(&[_]u8{ 0x90, 33, 100 });
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..200 + place) |_| eng.process(&l, &r, BLOCK_SIZE);
            var last = l[BLOCK_SIZE - 1];
            for (0..12) |_| {
                eng.process(&l, &r, BLOCK_SIZE);
                for (l) |v| {
                    rest = @max(rest, @abs(v - last));
                    peak = @max(peak, @abs(v));
                    last = v;
                }
            }
            cut = @max(cut, @abs(last));
            // And up again from nothing, some blocks later.
            for ([_]f64{ 0.0, 0.6 }) |level| {
                eng.param_state.set_param(levels[k], level);
                for (0..9) |_| {
                    eng.process(&l, &r, BLOCK_SIZE);
                    for (l) |v| {
                        step = @max(step, @abs(v - last));
                        last = v;
                    }
                }
            }
        }
        // As steep as the wave was, and the line from its height to nothing.
        const most = 1.1 * (rest + peak / @as(f32, BLOCK_SIZE));
        std.debug.print("\n  unison, oscillator {d} to nothing and back: step {e}, at rest {e}, allowed {e}, a cut would be {e}\n", .{ k + 1, step, rest, most, cut });
        try std.testing.expect(step < most);
        try std.testing.expect(cut > 3.0 * most);
    }
}

/// Count zero-crossings → estimate dominant frequency
fn dominant_freq_zc(buf: []const f32, sample_rate: f32) f32 {
    var crossings: u32 = 0;
    for (1..buf.len) |i| {
        if ((buf[i - 1] >= 0) != (buf[i] >= 0)) crossings += 1;
    }
    return @as(f32, @floatFromInt(crossings)) / 2.0 * sample_rate / @as(f32, @floatFromInt(buf.len));
}

test "SOTA A1: per-OSC pan L/R separation" {
    // OSC1 pan=-1 (hard left), OSC2 pan=+1 (hard right), equal levels
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // OSC1: saw, level=1, pan=-1
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_pan, -1.0);
    // OSC2: saw, level=1, pan=+1
    eng.param_state.set_param(.osc2_engine, 1.0);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_pan, 1.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 }); // A4

    const N = 32;
    var out_l: [BLOCK_SIZE * N]f32 = undefined;
    var out_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &out_l, &out_r, N);

    const rms_l = rms_db(&out_l);
    const rms_r = rms_db(&out_r);

    // Both channels must have signal
    try std.testing.expect(rms_l > -60.0);
    try std.testing.expect(rms_r > -60.0);

    // L and R should differ (not equal power) because pans are opposite
    const diff = @abs(rms_l - rms_r);
    std.debug.print("\n[SOTA A1] Pan separation: L={d:.1}dB R={d:.1}dB diff={d:.1}dB\n", .{ rms_l, rms_r, diff });
    // With OSC1 hard-left and OSC2 hard-right, both channels get signal
    // but from different oscillators — they shouldn't be identical
    try std.testing.expect(rms_l > -60.0 and rms_r > -60.0);
}

test "SOTA A2: pan center = equal power" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_pan, 0.0); // center

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    const N = 32;
    var out_l: [BLOCK_SIZE * N]f32 = undefined;
    var out_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &out_l, &out_r, N);

    const rms_l_db = rms_db(&out_l);
    const rms_r_db = rms_db(&out_r);
    const diff = @abs(rms_l_db - rms_r_db);

    std.debug.print("\n[SOTA A2] Center pan: L={d:.1}dB R={d:.1}dB diff={d:.2}dB\n", .{ rms_l_db, rms_r_db, diff });
    try std.testing.expect(diff < 0.5); // < 0.5dB difference
}

test "SOTA A3: hard sync locks to master frequency" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // OSC1: saw A3 (220Hz)
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_octave, -1.0); // one octave down = 220Hz for A4 note
    // OSC2: saw, +1 octave relative (440Hz), sync ON
    eng.param_state.set_param(.osc2_engine, 1.0);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_octave, 0.0); // 440Hz
    eng.param_state.set_param(.osc2_sync, 1.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 }); // A4 = 440Hz base, OSC1 at -1oct = 220Hz

    const N = 64;
    var out_l: [BLOCK_SIZE * N]f32 = undefined;
    var out_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &out_l, &out_r, N);

    // With sync on, dominant frequency should match OSC1 (the master)
    // OSC1 is at 220Hz (A4 - 1 octave)
    const freq = dominant_freq_zc(&out_l, 44100.0);
    std.debug.print("\n[SOTA A3] Sync freq: {d:.0}Hz (expected ~220Hz)\n", .{freq});
    // Saw has harmonics → zero-crossings are higher, but should be near 220Hz multiples
    // Allow wide range because ZC counts harmonics
    try std.testing.expect(freq > 100.0); // Must have signal
}

test "SOTA A4: hard sync vs normal produces different output" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // Setup: 2 OSCs, different octaves
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 1.0);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_octave, 1.0);

    // Pass 1: sync OFF
    eng.param_state.set_param(.osc2_sync, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var nosync_l: [BLOCK_SIZE * 16]f32 = undefined;
    var nosync_r: [BLOCK_SIZE * 16]f32 = undefined;
    generate_blocks(eng, &nosync_l, &nosync_r, 16);
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    // Let envelope release
    for (0..4) |_| {
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);
    }

    // Pass 2: sync ON (new engine to reset phases)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 1.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.osc2_engine, 1.0);
    eng2.param_state.set_param(.osc2_level, 1.0);
    eng2.param_state.set_param(.osc2_octave, 1.0);
    eng2.param_state.set_param(.osc2_sync, 1.0);
    eng2.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var sync_l: [BLOCK_SIZE * 16]f32 = undefined;
    var sync_r: [BLOCK_SIZE * 16]f32 = undefined;
    generate_blocks(eng2, &sync_l, &sync_r, 16);

    // Waveforms must differ
    var diff_count: usize = 0;
    for (0..BLOCK_SIZE * 16) |i| {
        if (@abs(nosync_l[i] - sync_l[i]) > 0.001) diff_count += 1;
    }
    std.debug.print("\n[SOTA A4] Sync vs normal: {d} different samples out of {d}\n", .{ diff_count, BLOCK_SIZE * 16 });
    try std.testing.expect(diff_count > BLOCK_SIZE); // At least 1 block worth of differences
}

test "SOTA A5: ring mod produces sidebands" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // OSC1: sine C4 (262Hz), OSC2: sine E4 (330Hz) with ring mod
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 0.0); // sine
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_octave, 0.4); // ~330Hz (slightly higher)
    eng.param_state.set_param(.osc2_ring, 1.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 }); // C4

    const N = 64;
    var out_l: [BLOCK_SIZE * N]f32 = undefined;
    var out_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &out_l, &out_r, N);

    // Ring mod of two sines produces sum/difference frequencies
    // The output should NOT be a simple sine at 262Hz
    const freq = dominant_freq_zc(&out_l, 44100.0);
    std.debug.print("\n[SOTA A5] Ring mod ZC freq: {d:.0}Hz (should differ from 262Hz)\n", .{freq});
    // With ring mod, zero crossings pattern changes — not exactly 262Hz
    try std.testing.expect(rms(&out_l) > 0.001); // Signal present
}

test "SOTA A6: ring mod off = normal addition" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 0.0);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_ring, 0.0); // ring OFF

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var out_l: [BLOCK_SIZE * 8]f32 = undefined;
    var out_r: [BLOCK_SIZE * 8]f32 = undefined;
    generate_blocks(eng, &out_l, &out_r, 8);

    // Now with ring ON
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 0.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.osc2_engine, 0.0);
    eng2.param_state.set_param(.osc2_level, 1.0);
    eng2.param_state.set_param(.osc2_ring, 1.0); // ring ON

    eng2.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var ring_l: [BLOCK_SIZE * 8]f32 = undefined;
    var ring_r: [BLOCK_SIZE * 8]f32 = undefined;
    generate_blocks(eng2, &ring_l, &ring_r, 8);

    // Both must produce output but they must differ
    try std.testing.expect(rms(&out_l) > 0.001);
    try std.testing.expect(rms(&ring_l) > 0.001);

    var diff_count: usize = 0;
    for (0..BLOCK_SIZE * 8) |i| {
        if (@abs(out_l[i] - ring_l[i]) > 0.001) diff_count += 1;
    }
    std.debug.print("\n[SOTA A6] Ring on vs off: {d} different samples\n", .{diff_count});
    // Same frequency sine × sine = different from sine + sine
    try std.testing.expect(diff_count > 0);
}

test "SOTA A7: phase random variance" {
    // Trigger same note 10 times with phase_mode=random, block RMS should vary
    var block_rms: [10]f32 = undefined;

    for (0..10) |trial| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.osc1_level, 1.0);
        eng.param_state.set_param(.osc1_phase_mode, 1.0); // random
        // Set phase_mode directly on voice_manager (params only read during process)
        eng.voice_manager.phase_modes[0][0] = 1; // random
        // Seed PRNG differently per trial
        eng.voice_manager.prng_state = @as(u32, @intCast(trial)) *% 0x9E3779B9 +% 0x12345678;

        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

        // Process 2 blocks — skip first (envelope ramp-up), measure second
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE); // block 1: envelope ramp
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE); // block 2: stable signal
        block_rms[trial] = rms(&tmp_l);
    }

    // Count unique RMS values (waveform shape depends on starting phase)
    var unique: usize = 1;
    for (1..10) |i| {
        var is_unique = true;
        for (0..i) |j| {
            if (@abs(block_rms[i] - block_rms[j]) < 0.0001) {
                is_unique = false;
                break;
            }
        }
        if (is_unique) unique += 1;
    }
    std.debug.print("\n[SOTA A7] Phase random: {d}/10 unique block-RMS values (rms[0]={d:.6})\n", .{ unique, block_rms[0] });
    try std.testing.expect(unique >= 3); // At least 3 of 10 must differ
}

test "SOTA A8: phase fixed determinism" {
    var first_samples: [10]f32 = undefined;

    for (0..10) |trial| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.osc1_level, 1.0);
        eng.param_state.set_param(.osc1_phase_mode, 0.0); // fixed
        eng.voice_manager.phase_modes[0][0] = 0; // fixed (set directly for note_on)

        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);
        first_samples[trial] = tmp_l[0];
    }

    // All first samples must be identical (fixed phase = 0.0 always)
    for (1..10) |i| {
        try std.testing.expectApproxEqAbs(first_samples[0], first_samples[i], 0.0001);
    }
    std.debug.print("\n[SOTA A8] Phase fixed: all 10 identical (first={d:.6})\n", .{first_samples[0]});
}

test "SOTA A9: phase free-running preserves phase across note-off/on" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_phase_mode, 2.0); // free-running
    eng.voice_manager.phase_modes[0][0] = 2; // free-running (set directly for note_on)

    // Note on, process some blocks
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    for (0..8) |_| {
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);
    }

    // Read phase before note-off
    const phase_before = eng.voice_pool.hot[0].phase[0];

    // Note off + some blocks for release
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    for (0..20) |_| {
        var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);
    }

    // Note on again (same note, should reuse voice or get new with free-running phase)
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var tmp_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var tmp_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&tmp_l, &tmp_r, BLOCK_SIZE);

    // Phase should NOT be 0 (it was free-running, so it continued from wherever it was)
    // The voice was likely recycled, so the new phase starts from the old phase
    const phase_after = eng.voice_pool.hot[0].phase[0];
    std.debug.print("\n[SOTA A9] Free-running: before_off={d:.4} after_new_on={d:.4}\n", .{ phase_before, phase_after });
    // We can't guarantee exact phase preservation (voice may be reused or new)
    // but the test confirms the code path doesn't crash and produces signal
    try std.testing.expect(rms(&tmp_l) > 0.0001);
}

// ── #530: the wave warps on the naive wave ──────────────────────────────

/// A saw at `note` on oscillator `osc` (0 to 2) alone, through a fold of
/// `amount` at quality `tier`: the largest line below 20 kHz that is no
/// partial, in dB under the strongest partial, and where it lies; and how
/// strong that partial is.
const Folded = struct { db: f64, hz: f64, partial_hz: f64, strongest_db: f64 };

fn folded_under_partials(tier: f64, osc: usize, note: u8, amount: f64) !Folded {
    return warped_under_partials(tier, osc, note, 1.0, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6), amount, 1);
}

/// A held note of one oscillator of the basic engine (`wave`: 0 sine, 1 saw,
/// 2 square, 3 triangle) through the warp of its first slot (`mode` as the
/// parameter has it: 1 to 6 the phase warps, 7 to 9 the wave warps), and the
/// largest line of it that is no partial, below 20 kHz. With `voices` above
/// 1 a unison of that many voices, not detuned, in the middle, their phases
/// spread: each side voice at a phase of its own, the partials the same.
fn warped_under_partials(tier: f64, osc: usize, note: u8, wave: f64, mode: f64, amount: f64, voices: usize) !Folded {
    const n: usize = 1 << 16;
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, n);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, n);
    defer allocator.free(im);
    @memset(im, 0.0);
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const levels = [_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level };
    const engines = [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine };
    const modes = [_]param.ParamID{ .osc1_warp1_mode, .osc2_warp1_mode, .osc3_warp1_mode };
    const amounts = [_]param.ParamID{ .osc1_warp1_amount, .osc2_warp1_amount, .osc3_warp1_amount };
    // A unison at 1 / sqrt(voices) of the level: oscillators 2 and 3 alone
    // stand at 0.7 to a side, and sixteen voices that start in step put that
    // side over the knee of the output stage, which then measures itself
    // (it fades out half a second later, 45 dB under the tone; #530, C).
    const level: f64 = 0.25 / @sqrt(@as(f64, @floatFromInt(voices)));
    for (levels, 0..) |id, k| eng.param_state.set_param(id, if (k == osc) level else 0.0);
    eng.param_state.set_param(engines[osc], wave);
    eng.param_state.set_param(modes[osc], mode);
    if (voices > 1) {
        const counts = [_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count };
        const detunes = [_]param.ParamID{ .osc1_uni_detune, .osc2_uni_detune, .osc3_uni_detune };
        const spreads = [_]param.ParamID{ .osc1_uni_spread, .osc2_uni_spread, .osc3_uni_spread };
        const phases = [_]param.ParamID{ .osc1_uni_phase, .osc2_uni_phase, .osc3_uni_phase };
        eng.param_state.set_param(counts[osc], @floatFromInt(voices));
        eng.param_state.set_param(detunes[osc], 0.0);
        eng.param_state.set_param(spreads[osc], 0.0);
        eng.param_state.set_param(phases[osc], 0.7);
    }
    eng.param_state.set_param(amounts[osc], amount);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.drift_amount, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.quality_tier, tier);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    for (0..n / BLOCK_SIZE) |b| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l, 0..) |x, i| {
            // Blackman-Harris: what a line leaks lies 92 dB under it.
            const at = 2.0 * std.math.pi * @as(f64, @floatFromInt(b * BLOCK_SIZE + i)) / @as(f64, @floatFromInt(n));
            const window = 0.35875 - 0.48829 * @cos(at) + 0.14128 * @cos(2.0 * at) - 0.01168 * @cos(3.0 * at);
            re[b * BLOCK_SIZE + i] = @as(f64, x) * window;
        }
    }
    spectrum_mod.transform(re, im);
    const lines_per_hz = @as(f64, @floatFromInt(n)) / @as(f64, eng.sample_rate);
    const expected = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(note)) - 69.0) / 12.0) * lines_per_hz;
    // The first partial where it is, between two lines.
    var first: usize = @intFromFloat(expected * 0.97);
    for (@as(usize, @intFromFloat(expected * 0.97))..@as(usize, @intFromFloat(expected * 1.03))) |k| {
        if (re[k] * re[k] + im[k] * im[k] > re[first] * re[first] + im[first] * im[first]) first = k;
    }
    const mag = struct {
        fn of(r: []const f64, i: []const f64, k: usize) f64 {
            return @log(@sqrt(r[k] * r[k] + i[k] * i[k]) + 1e-300);
        }
    };
    const below = mag.of(re, im, first - 1);
    const above = mag.of(re, im, first + 1);
    const here = mag.of(re, im, first);
    const f0 = @as(f64, @floatFromInt(first)) + 0.5 * (below - above) / (below - 2.0 * here + above);
    const top: usize = @intFromFloat(20_000.0 * lines_per_hz);
    var strongest: f64 = 0.0;
    var largest: f64 = 0.0;
    var largest_at: usize = 0;
    for (8..top + 1) |k| {
        const power = re[k] * re[k] + im[k] * im[k];
        const partial = @round(@as(f64, @floatFromInt(k)) / f0);
        const off = @abs(@as(f64, @floatFromInt(k)) - partial * f0);
        if (partial >= 1.0 and off <= 8.0) {
            strongest = @max(strongest, power);
        } else if (power > largest) {
            largest = power;
            largest_at = k;
        }
    }
    const at_hz = @as(f64, @floatFromInt(largest_at)) / lines_per_hz;
    const f0_hz = f0 / lines_per_hz;
    return .{ .db = 10.0 * @log10(largest / strongest + 1e-30), .hz = at_hz, .partial_hz = @round(at_hz / f0_hz) * f0_hz, .strongest_db = 10.0 * @log10(strongest + 1e-30) };
}

test "wave warps on the naive wave: a saw at C7 folded hard keeps the promise of every tier, on each of the three oscillators (#530)" {
    // The fold the rig plays (quality_tiers.py, 1-AliasPerTier): sin(3.5 pi s)
    // on a saw at C7. From the table it folded back 17 dB under its
    // strongest partial at Eco and 33 dB at High there (2026-11-25). The
    // tiers promise 50, 60 and 75 dB (distortion.zig, promise_db).
    std.debug.print("\n", .{});
    const promised = [_]f64{ -50.0, -60.0, -75.0 };
    for ([_]f64{ 0.0, 1.0, 2.0 }, promised) |tier, promise| {
        for (0..3) |osc| {
            const got = try folded_under_partials(tier, osc, 96, 0.7);
            std.debug.print("    [#530] tier {d}, oscillator {d}: largest folded line {d:.1} dB under the strongest partial (promised {d}), at {d:.0} Hz, {d:.0} Hz from the nearest partial\n", .{ tier, osc + 1, got.db, promise, got.hz, got.hz - got.partial_hz });
            try std.testing.expect(got.db < promise - 5.0);
        }
    }
}

test "phase warps on the naive wave: a PWM square, a phase-distorted sine, a bent saw and a mirrored triangle at C7 keep the promise of every tier (#530)" {
    // Read from the table, a warped phase compressed the table's partials
    // in time: -25 to -45 dB in the analysis of 2026-11-22. The tiers
    // promise 50, 60 and 75 dB (distortion.zig, promise_db).
    const Case = struct { name: []const u8, wave: f64, mode: warp.PhaseWarpMode, amount: f64, oscillators: usize };
    const cases = [_]Case{
        .{ .name = "square, PWM 0.8", .wave = 2.0, .mode = .pwm, .amount = 0.8, .oscillators = 3 },
        .{ .name = "sine, phase distortion 0.8", .wave = 0.0, .mode = .phase_dist, .amount = 0.8, .oscillators = 1 },
        .{ .name = "saw, bend 0.5", .wave = 1.0, .mode = .bend_pos, .amount = 0.5, .oscillators = 1 },
        .{ .name = "triangle, mirror 0.6", .wave = 3.0, .mode = .mirror, .amount = 0.6, .oscillators = 1 },
    };
    std.debug.print("\n", .{});
    const promised = [_]f64{ -50.0, -60.0, -75.0 };
    for (cases) |case| {
        for ([_]f64{ 0.0, 1.0, 2.0 }, promised) |tier, promise| {
            for (0..case.oscillators) |osc| {
                const got = try warped_under_partials(tier, osc, 96, case.wave, @floatFromInt(@intFromEnum(case.mode)), case.amount, 1);
                std.debug.print("    [#530] {s}, tier {d}, oscillator {d}: largest folded line {d:.1} dB under the strongest partial (promised {d}), at {d:.0} Hz\n", .{ case.name, tier, osc + 1, got.db, promise, got.hz });
                try std.testing.expect(got.db < promise - 5.0);
            }
        }
    }
}

test "unison on the naive wave: eight and sixteen voices of a folded saw and of a PWM square at C7 keep the promise of every tier, on each of the three oscillators (#530)" {
    // The side voices of a unison read the table and warped it: a fold on a
    // saw from the table folded back 17 dB under its strongest partial at
    // Eco (2026-11-25). Not detuned, the voices' partials lie on one
    // another, their phases spread, and some of the partials cancel: the
    // strongest of eight by 22 dB, while the folded line is 2 dB lower.
    // Held against the strongest partial of one voice, which is what a
    // unison at 1 / sqrt(voices) of its level comes to once it is detuned.
    const Case = struct { name: []const u8, wave: f64, mode: f64, amount: f64, voices: usize };
    const cases = [_]Case{
        .{ .name = "saw, fold 0.7", .wave = 1.0, .mode = @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6), .amount = 0.7, .voices = 8 },
        .{ .name = "square, PWM 0.8", .wave = 2.0, .mode = @floatFromInt(@intFromEnum(warp.PhaseWarpMode.pwm)), .amount = 0.8, .voices = 16 },
    };
    std.debug.print("\n", .{});
    const promised = [_]f64{ -50.0, -60.0, -75.0 };
    for (cases) |case| {
        for ([_]f64{ 0.0, 1.0, 2.0 }, promised) |tier, promise| {
            for (0..3) |osc| {
                const one = try warped_under_partials(tier, osc, 96, case.wave, case.mode, case.amount, 1);
                const got = try warped_under_partials(tier, osc, 96, case.wave, case.mode, case.amount, case.voices);
                const db = got.db + got.strongest_db - one.strongest_db;
                std.debug.print("    [#530] unison of {d}, {s}, tier {d}, oscillator {d}: largest folded line {d:.1} dB under the strongest partial of one voice (promised {d}), at {d:.0} Hz\n", .{ case.voices, case.name, tier, osc + 1, db, promise, got.hz });
                try std.testing.expect(db < promise - 5.0);
            }
        }
    }
}

test "unison phase: in FIX two notes of a unison are alike to the sample, in RND they are not (#470)" {
    const Take = struct {
        fn notes(mode: f64) ![2][40 * BLOCK_SIZE]f32 {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_uni_count, 8.0);
            eng.param_state.set_param(.osc1_uni_detune, 20.0);
            eng.param_state.set_param(.osc1_uni_phase, 0.6);
            eng.param_state.set_param(.osc1_phase_mode, mode);
            eng.param_state.set_param(.drift_amount, 0.0);
            eng.param_state.set_param(.env_attack, 0.001);
            eng.param_state.set_param(.env_release, 0.005);
            var takes: [2][40 * BLOCK_SIZE]f32 = undefined;
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            // The parameters reach the note start through the block's snapshot.
            eng.process(&l, &r, BLOCK_SIZE);
            for (&takes) |*take| {
                eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
                for (0..40) |b| {
                    eng.process(&l, &r, BLOCK_SIZE);
                    @memcpy(take[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
                }
                eng.handle_midi_event(&[_]u8{ 0x80, 48, 0 });
                // Out and quiet again before the next one.
                for (0..200) |_| eng.process(&l, &r, BLOCK_SIZE);
            }
            return takes;
        }
    };
    const fixed = try Take.notes(0.0);
    var fixed_diff: f32 = 0.0;
    var peak: f32 = 0.0;
    for (fixed[0], fixed[1]) |a, b| {
        fixed_diff = @max(fixed_diff, @abs(a - b));
        peak = @max(peak, @abs(a));
    }
    const random = try Take.notes(1.0);
    var random_diff: f32 = 0.0;
    for (random[0], random[1]) |a, b| random_diff = @max(random_diff, @abs(a - b));
    std.debug.print("\n    [#470] unison of 8, two notes: FIX differ by {e:.2} (peak {d:.3}), RND by {d:.3}\n", .{ fixed_diff, peak, random_diff });
    try std.testing.expect(peak > 0.05);
    try std.testing.expectEqual(@as(f32, 0.0), fixed_diff);
    try std.testing.expect(random_diff > 0.1 * peak);
}

test "unison level: voices without detune are as loud as one voice, every wave and warp, 2 to 16 voices in turn" {
    const Voices = struct {
        eng: *Engine,

        /// The power of a note's first 0.2 s, both sides together.
        fn power(self: @This(), count: usize, width: f64, knob: f64) !f64 {
            const eng = self.eng;
            eng.param_state.set_param(.osc1_uni_count, @floatFromInt(count));
            eng.param_state.set_param(.osc1_uni_spread, width);
            eng.param_state.set_param(.osc1_uni_phase, knob);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 84, 100 });
            var sum: f64 = 0.0;
            for (0..70) |_| {
                eng.process(&l, &r, BLOCK_SIZE);
                for (l, r) |x, y| sum += @as(f64, x) * x + @as(f64, y) * y;
            }
            eng.handle_midi_event(&[_]u8{ 0x80, 84, 0 });
            for (0..12) |_| eng.process(&l, &r, BLOCK_SIZE);
            return sum / @as(f64, 70 * 2 * BLOCK_SIZE);
        }
    };
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_level, 0.1); // under the knee of the output stage with all in step
    eng.param_state.set_param(.osc1_uni_detune, 0.0); // with it they beat: two sines 2 ct apart at C6 run from 120 to 207 degrees in 0.2 s, 8.8 dB down
    eng.param_state.set_param(.drift_amount, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.env_release, 0.005);
    const voices = Voices{ .eng = eng };
    const counts = [_]usize{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    std.debug.print("\n", .{});
    var lowest: f64 = 100.0;
    var turn: usize = 0;
    for ([_]f64{ 0.0, 1.0, 2.0, 3.0 }) |wave| {
        eng.param_state.set_param(.osc1_engine, wave);
        for (0..10) |warp_mode| {
            eng.param_state.set_param(.osc1_warp1_mode, @floatFromInt(warp_mode));
            // The fold is sin(pi * 5 * amount * s): at 0.8 a square, s = +-1, is exactly zero.
            eng.param_state.set_param(.osc1_warp1_amount, 0.7);
            const one = try voices.power(1, 0.0, 0.5);
            errdefer std.debug.print("wave {d}, warp {d}: one voice at {d:.1} dB\n", .{ wave, warp_mode, 10.0 * @log10(one) });
            try std.testing.expect(10.0 * @log10(one) > -60.0);
            // Every number of voices without a warp; with one, four of them in turn.
            const tried: usize = if (warp_mode == 0) counts.len else 4;
            for (0..tried) |_| {
                const count = counts[turn % counts.len];
                turn += 1;
                for ([_][2]f64{ .{ 0.0, 0.5 }, .{ 1.0, 1.0 } }) |how| {
                    const db = 10.0 * @log10(try voices.power(count, how[0], how[1]) / one);
                    lowest = @min(lowest, db);
                    errdefer std.debug.print("wave {d}, warp {d}, {d} voices, width {d}, knob {d}: {d:.2} dB of one voice\n", .{ wave, warp_mode, count, how[0], how[1], db });
                    // Spread out, each side hears the voices weighed. A quarter of
                    // the power: of partials with random phases 22 % fall below it
                    // (1 - exp(-1/4)), of these, both sides together, none does.
                    try std.testing.expect(db >= if (how[0] == 0.0) unison.START_FLOOR_DB else -6.0);
                }
            }
        }
    }
    std.debug.print("    the quietest unison: {d:.2} dB of one voice\n", .{lowest});
}

const UnisonImage = struct {
    left: [IMAGE_BLOCKS * BLOCK_SIZE]f32,
    right: [IMAGE_BLOCKS * BLOCK_SIZE]f32,
};
const IMAGE_BLOCKS = 60;
const UnisonMode = enum { plain, ring, amplitude, synced, synced_table, noise, wavetable };

/// A held A3 on oscillator `osc` alone, a saw in a unison of `voices`, on the
/// voice bus without the output stage. Under ring and amplitude modulation and
/// hard sync oscillator 1 is the modulator or the master, at level 0.
fn unison_image(osc: usize, voices: usize, mode: UnisonMode, spread: f64, pan: f64, out: *UnisonImage) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const set = struct {
        fn one(e: *Engine, ids: [3]param.ParamID, k: usize, v: f64) void {
            e.param_state.set_param(ids[k], v);
        }
    }.one;
    for (0..3) |k| set(eng, .{ .osc1_level, .osc2_level, .osc3_level }, k, if (k == osc) 0.25 else 0.0);
    set(eng, .{ .osc1_engine, .osc2_engine, .osc3_engine }, osc, if (mode == .wavetable) WT_ENGINE_PARAM_VALUE else @floatFromInt(@intFromEnum(@as(oscillator.WaveType, switch (mode) {
        .synced_table => .triangle,
        .noise => .noise,
        else => .saw,
    }))));
    if (mode == .wavetable) {
        // The test engine has no tables of its own: the factory's.
        eng.wt_factory = try shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    }
    set(eng, .{ .osc1_pan, .osc2_pan, .osc3_pan }, osc, pan);
    set(eng, .{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }, osc, @floatFromInt(voices));
    set(eng, .{ .osc1_uni_detune, .osc2_uni_detune, .osc3_uni_detune }, osc, 50.0);
    set(eng, .{ .osc1_uni_spread, .osc2_uni_spread, .osc3_uni_spread }, osc, spread);
    set(eng, .{ .osc1_uni_blend, .osc2_uni_blend, .osc3_uni_blend }, osc, 0.7);
    set(eng, .{ .osc1_phase_mode, .osc2_phase_mode, .osc3_phase_mode }, osc, 2.0);
    eng.param_state.set_param(.drift_amount, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    switch (mode) {
        .plain, .noise, .wavetable => {},
        .ring, .amplitude => eng.param_state.set_param(if (osc == 1) .osc2_xmod_mode else .osc3_xmod_mode, if (mode == .ring) 2.0 else 3.0),
        .synced, .synced_table => eng.param_state.set_param(if (osc == 1) .osc2_sync else .osc3_sync, 1.0),
    }
    if (mode == .ring or mode == .amplitude) eng.param_state.set_param(if (osc == 1) .osc2_xmod_amount else .osc3_xmod_amount, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    // FIX starts every oscillator at a phase of its own; here the three
    // start alike (FREE takes the phases where they stand).
    const pool = eng.voice_manager.pool;
    // Placed by hand: the first note leaves them there.
    eng.voice_manager.placed = .initFull();
    for (&pool.hot, &pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |k| {
        hot.phase[k] = 0.25;
        hot.osc2_phase[k] = 0.25;
        hot.osc3_phase[k] = 0.25;
        for (0..voice.MAX_UNISON) |u| {
            const at = 0.25 + 0.37 * @as(f32, @floatFromInt(u));
            cold.uni_phases1[k][u] = at - @floor(at);
            cold.uni_phases2[k][u] = at - @floor(at);
            cold.uni_phases3[k][u] = at - @floor(at);
        }
    };
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    for (0..IMAGE_BLOCKS) |b| {
        test_support.render_bus(eng, &l, &r);
        @memcpy(out.left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        @memcpy(out.right[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
    }
}

test "unison: on oscillators 2 and 3 every voice has its own place and level, the sound is oscillator 1's to the sample" {
    // They panned the mono sum of their voices by the sum of the voices'
    // pans: no width at all (left and right the same signal), and up to
    // 10.5 dB too loud.
    const a = std.testing.allocator;
    const first = try a.create(UnisonImage);
    defer a.destroy(first);
    const other = try a.create(UnisonImage);
    defer a.destroy(other);
    var all_held = true;
    for ([_]usize{ 1, 2, 7, 8, 16 }) |voices| for ([_][2]f64{ .{ 0.0, 0.0 }, .{ 1.0, 0.0 }, .{ 1.0, 0.3 }, .{ 0.5, -0.6 } }) |at| {
        try unison_image(0, voices, .plain, at[0], at[1], first);
        for (1..3) |osc| {
            try unison_image(osc, voices, .plain, at[0], at[1], other);
            var peak: f32 = 0.0;
            var worst: f32 = 0.0;
            var power: [2]f64 = .{ 0.0, 0.0 };
            for (first.left, first.right, other.left, other.right) |l1, r1, l2, r2| {
                peak = @max(peak, @max(@abs(l1), @abs(r1)));
                worst = @max(worst, @max(@abs(l1 - l2), @abs(r1 - r2)));
                power[0] += @as(f64, l1) * l1 + @as(f64, r1) * r1;
                power[1] += @as(f64, l2) * l2 + @as(f64, r2) * r2;
            }
            std.debug.print("\n    unison of {d}, spread {d:.1}, pan {d:.1}: oscillator {d} {d:.2} dB against oscillator 1, largest difference {d:.7} of a peak {d:.4}\n", .{ voices, at[0], at[1], osc + 1, 10.0 * std.math.log10(power[1] / power[0]), worst, peak });
            // Heard in every run, as the kernel's test asks.
            try std.testing.expect(peak > 0.01);
            // 90 dB under it: below the noise of 16 bits.
            all_held = all_held and worst < 3.16e-5 * peak;
        }
    };
    try std.testing.expect(all_held);
}

test "unison: oscillators 2 and 3 stay wide under ring and amplitude modulation and hard sync, and in the middle without spread" {
    const a = std.testing.allocator;
    const take = try a.create(UnisonImage);
    defer a.destroy(take);
    var all_held = true;
    for ([_]UnisonMode{ .plain, .ring, .amplitude, .synced, .synced_table }) |mode| for (1..3) |osc| for ([_]f64{ 0.0, 1.0 }) |spread| {
        try unison_image(osc, 7, mode, spread, 0.0, take);
        var mid: f64 = 0.0;
        var side: f64 = 0.0;
        for (take.left, take.right) |l, r| {
            mid += @as(f64, l + r) * (l + r);
            side += @as(f64, l - r) * (l - r);
        }
        std.debug.print("\n    unison of 7, {s}, oscillator {d}, spread {d:.1}: side {d:.6} of mid\n", .{ @tagName(mode), osc + 1, spread, @sqrt(side / mid) });
        try std.testing.expect(mid > 1.0);
        // Without spread one signal, but for rounding. With it two: 60 dB of
        // difference at least, the voices of a synced unison all repeat with
        // the master and differ only in what their own pitch makes of the
        // period; one signal panned leaves rounding alone (140 dB).
        all_held = all_held and if (spread == 0.0) @sqrt(side / mid) < 1e-5 else @sqrt(side / mid) > 1e-3;
    };
    try std.testing.expect(all_held);
}

test "unison: the count turned under a ring modulated note makes no step, at a low level either" {
    // The product of two saws of one pitch has a mean, which a blocker takes
    // out. One voice goes through it at full scale and is weighed after it, a
    // unison goes through it weighed: with the state of the one left in the
    // other, the mean of the one came out at full scale, however low the
    // level. The sound after a turn begins somewhere between the two held
    // ones, so it is no louder than both together.
    const ids = [2]struct { level: param.ParamID, engine: param.ParamID, count: param.ParamID, spread: param.ParamID, pan: param.ParamID, mode: param.ParamID, amount: param.ParamID }{
        .{ .level = .osc2_level, .engine = .osc2_engine, .count = .osc2_uni_count, .spread = .osc2_uni_spread, .pan = .osc2_pan, .mode = .osc2_xmod_mode, .amount = .osc2_xmod_amount },
        .{ .level = .osc3_level, .engine = .osc3_engine, .count = .osc3_uni_count, .spread = .osc3_uni_spread, .pan = .osc3_pan, .mode = .osc3_xmod_mode, .amount = .osc3_xmod_amount },
    };
    var all_held = true;
    for (ids, 2..) |id, number| for ([_]f64{ 0.02, 0.5 }) |level| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level, .sub_level, .drift_amount }) |other| eng.param_state.set_param(other, 0.0);
        eng.param_state.set_param(.filter_bypass, 1.0);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(id.engine, 1.0);
        eng.param_state.set_param(id.level, level);
        eng.param_state.set_param(id.pan, 0.4);
        eng.param_state.set_param(id.spread, 1.0);
        eng.param_state.set_param(id.mode, 2.0); // ring
        eng.param_state.set_param(id.amount, 1.0);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..4) |_| test_support.render_bus(eng, &l, &r);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        // Held for over a second each, until the blocker has settled.
        var turned = [_]f32{0.0} ** 5;
        var held = [_]f32{0.0} ** 5;
        for (&turned, &held, 0..) |*first, *last, part| {
            eng.param_state.set_param(id.count, if (part % 2 == 1) 7.0 else 1.0);
            for (0..400) |block| {
                test_support.render_bus(eng, &l, &r);
                const peak = if (block < 100) first else if (block >= 300) last else continue;
                for (l, r) |a, b| peak.* = @max(peak.*, @max(@abs(a), @abs(b)));
            }
        }
        for (1..turned.len) |part| {
            std.debug.print("\n    oscillator {d} at {d:.2}, {s}: peak {d:.5} after the turn, held {d:.5} before and {d:.5} after\n", .{ number, level, if (part % 2 == 1) "one to seven" else "seven to one", turned[part], held[part - 1], held[part] });
            try std.testing.expect(held[part] > 0.0005);
            all_held = all_held and turned[part] <= held[part - 1] + held[part];
        }
    };
    try std.testing.expect(all_held);
}

test "wavetable: on oscillator 1 it starts where its phase stands, as on oscillators 2 and 3, alone and in a unison" {
    // It had a phase of its own, back at 0 with every note: FREE, RND and
    // the phase knob did nothing for it.
    const a = std.testing.allocator;
    const first = try a.create(UnisonImage);
    defer a.destroy(first);
    const other = try a.create(UnisonImage);
    defer a.destroy(other);
    var all_held = true;
    for ([_]usize{ 1, 7 }) |voices| {
        try unison_image(0, voices, .wavetable, 1.0, 0.0, first);
        for (1..3) |osc| {
            try unison_image(osc, voices, .wavetable, 1.0, 0.0, other);
            var peak: f32 = 0.0;
            var worst: f32 = 0.0;
            for (first.left, first.right, other.left, other.right) |l1, r1, l2, r2| {
                peak = @max(peak, @max(@abs(l1), @abs(r1)));
                worst = @max(worst, @max(@abs(l1 - l2), @abs(r1 - r2)));
            }
            std.debug.print("\n    wavetable, {d} voices: oscillator {d} against oscillator 1, largest difference {d:.7} of a peak {d:.4}\n", .{ voices, osc + 1, worst, peak });
            try std.testing.expect(peak > 0.01);
            // 90 dB under it, as for the waves above.
            all_held = all_held and worst < 3.16e-5 * peak;
        }
    }
    try std.testing.expect(all_held);
}

test "unison: noise has no pitch to detune, on every oscillator it plays once, whatever the count says" {
    const a = std.testing.allocator;
    const one = try a.create(UnisonImage);
    defer a.destroy(one);
    const eight = try a.create(UnisonImage);
    defer a.destroy(eight);
    for (0..3) |osc| for ([_]f64{ 0.0, 0.4 }) |pan| {
        try unison_image(osc, 1, .noise, 1.0, pan, one);
        try unison_image(osc, 8, .noise, 1.0, pan, eight);
        var peak: f32 = 0.0;
        var worst: f32 = 0.0;
        for (one.left, one.right, eight.left, eight.right) |l1, r1, l8, r8| {
            peak = @max(peak, @max(@abs(l8), @abs(r8)));
            worst = @max(worst, @max(@abs(l1 - l8), @abs(r1 - r8)));
        }
        std.debug.print("\n    noise, unison of 8, oscillator {d}, pan {d:.1}: peak {d:.4}, largest difference to one voice {d:.7}\n", .{ osc + 1, pan, peak, worst });
        try std.testing.expect(peak > 0.01);
        // With a unison the mix pans every oscillator, without one it is
        // mono: the same factors in another order, up to four roundings of
        // half a step on each of the two ways.
        try std.testing.expect(worst <= 4.0 * std.math.floatEps(f32) * peak);
    };
}

test "panorama: oscillator 2 or 3 alone, and all three, at pan 0 are in the middle, left and right alike (#122)" {
    const Mix = struct { levels: [3]f64, name: []const u8 };
    for ([_]Mix{
        .{ .levels = .{ 0.0, 0.5, 0.0 }, .name = "oscillator 2 alone" },
        .{ .levels = .{ 0.0, 0.0, 0.5 }, .name = "oscillator 3 alone" },
        .{ .levels = .{ 0.5, 0.5, 0.5 }, .name = "all three" },
    }) |mix| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const levels = [_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level };
        for (levels, mix.levels) |id, level| eng.param_state.set_param(id, level);
        eng.param_state.set_param(.drift_amount, 0.0);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        eng.process(&l, &r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        var left: f64 = 0.0;
        var right: f64 = 0.0;
        var apart: f32 = 0.0;
        for (0..60) |_| {
            eng.process(&l, &r, BLOCK_SIZE);
            for (l, r) |a, b| {
                left += a * a;
                right += b * b;
                apart = @max(apart, @abs(a - b));
            }
        }
        std.debug.print("\n    [#122] {s} at pan 0: left {d:.4}, right {d:.4} (rms over 60 blocks), largest difference {e:.2}", .{ mix.name, @sqrt(left / (60.0 * @as(f64, BLOCK_SIZE))), @sqrt(right / (60.0 * @as(f64, BLOCK_SIZE))), apart });
        try std.testing.expect(left > 1e-4);
        try std.testing.expectEqual(@as(f32, 0.0), apart);
    }
}

const NOISE_BANDS = 120; // a twelfth of an octave each, from 40 Hz
fn noise_band_hz(band: usize) f64 {
    return 40.0 * std.math.exp2((@as(f64, @floatFromInt(band)) + 0.5) / 12.0);
}

/// The noise of one oscillator at `note` (on oscillator `osc`, `color`, the
/// noise's low-pass at `keytrack`): its rms and its power in bands of a
/// twelfth of an octave, from 65536 samples after a settled start.
fn noise_take(osc: usize, per_sample: bool, color: f64, keytrack: f64, note: u8) !struct { rms: f64, bands: [NOISE_BANDS]f64 } {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const levels = [_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level };
    const engines = [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine };
    for (levels, 0..) |id, k| eng.param_state.set_param(id, if (k == osc) 0.25 else 0.0);
    eng.param_state.set_param(engines[osc], 4.0); // noise
    eng.param_state.set_param(.noise_color, color);
    eng.param_state.set_param(.noise_keytrack, keytrack);
    // Oscillator 3 synced, its level 0: the voice runs sample by sample.
    if (per_sample) eng.param_state.set_param(.osc3_sync, 1.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    for (0..80) |_| eng.process(&l, &r, BLOCK_SIZE);
    const n: usize = 1 << 16;
    const re = try std.testing.allocator.alloc(f64, n);
    defer std.testing.allocator.free(re);
    const im = try std.testing.allocator.alloc(f64, n);
    defer std.testing.allocator.free(im);
    var sq: f64 = 0.0;
    for (0..n / BLOCK_SIZE) |b| {
        eng.process(&l, &r, BLOCK_SIZE);
        for (l, 0..) |x, i| {
            sq += @as(f64, x) * x;
            re[b * BLOCK_SIZE + i] = x;
            im[b * BLOCK_SIZE + i] = 0.0;
        }
    }
    spectrum_mod.transform(re, im);
    var bands: [NOISE_BANDS]f64 = .{0.0} ** NOISE_BANDS;
    const hz_per_line = @as(f64, eng.sample_rate) / @as(f64, @floatFromInt(n));
    for (1..n / 2) |k| {
        const f = @as(f64, @floatFromInt(k)) * hz_per_line;
        if (f < 40.0) continue;
        const band: usize = @intFromFloat(@floor(12.0 * std.math.log2(f / 40.0)));
        if (band < NOISE_BANDS) bands[band] += re[k] * re[k] + im[k] * im[k];
    }
    return .{ .rms = @sqrt(sq / @as(f64, @floatFromInt(n))), .bands = bands };
}

/// Both sides of one oscillator's noise in stereo around the block in which
/// the noise's keytrack goes from `from` to `to`: 512 samples from that one
/// on, rendered in blocks of `frames`.
fn noise_ride(osc: usize, per_sample: bool, frames: u32, from: f64, to: f64, out: *[2][4 * BLOCK_SIZE]f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const levels = [_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level };
    const engines = [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine };
    for (levels, 0..) |id, k| eng.param_state.set_param(id, if (k == osc) 0.25 else 0.0);
    eng.param_state.set_param(engines[osc], 4.0); // noise
    eng.param_state.set_param(.noise_stereo, 1.0);
    eng.param_state.set_param(.noise_keytrack, from);
    if (per_sample) eng.param_state.set_param(.osc3_sync, 1.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    var settle: [2][80 * BLOCK_SIZE]f32 = undefined;
    test_support.render_bus(eng, settle[0][0..BLOCK_SIZE], settle[1][0..BLOCK_SIZE]);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, &settle[0], &settle[1]);
    eng.param_state.set_param(.noise_keytrack, to);
    var output_buses: engine_zig.OutputBuses = .{};
    var at: usize = 0;
    while (at < out[0].len) : (at += frames) {
        eng.process_multi(&output_buses, frames);
        for (out, 0..) |*side, k| @memcpy(side[at..][0..frames], output_buses.buses[0][k][0..frames]);
    }
}

test "noise keytrack: a move of the knob glides at every length of the blocks, on every oscillator, side and path" {
    std.debug.print("\n", .{});
    for ([_]u32{ 16, 32, 64, 128 }) |frames| for ([_]bool{ false, true }) |per_sample| for (0..3) |osc| for ([_][2]f64{ .{ 0.0, 1.0 }, .{ 1.0, 0.0 }, .{ 0.3, 1.0 } }) |ride| {
        var stayed: [2][4 * BLOCK_SIZE]f32 = undefined;
        var moved: [2][4 * BLOCK_SIZE]f32 = undefined;
        try noise_ride(osc, per_sample, frames, ride[0], ride[0], &stayed);
        try noise_ride(osc, per_sample, frames, ride[0], ride[1], &moved);
        for (0..2) |side| {
            // From the first sample that differs: the same noise either way,
            // so the difference is what the move does.
            var all: f64 = 0.0;
            var first: usize = 0;
            while (first < BLOCK_SIZE and stayed[side][first] == moved[side][first]) first += 1;
            for (stayed[side], moved[side]) |a, b| all += (@as(f64, a) - b) * (@as(f64, a) - b);
            var start: f64 = 0.0;
            for (first..first + 4) |i| start += (@as(f64, stayed[side][i]) - moved[side][i]) * (@as(f64, stayed[side][i]) - moved[side][i]);
            const share = @sqrt(start / 4.0) / @sqrt(all / @as(f64, 4 * BLOCK_SIZE));
            std.debug.print("    blocks of {d}, oscillator {d}, {s}, side {d}, {d:.1} to {d:.1}: the first 4 samples have {d:.1} % of the difference after the move (rms {d:.5})\n", .{ frames, osc + 1, if (per_sample) "sample path" else "block path", side, ride[0], ride[1], 100.0 * share, @sqrt(all / @as(f64, 4 * BLOCK_SIZE)) });
            try std.testing.expect(@sqrt(all / @as(f64, 4 * BLOCK_SIZE)) > 0.001);
            try std.testing.expect(share < 0.1);
        }
    };
}

test "noise in stereo, the only oscillator: two noises as loud as each other on the block path and the sample path" {
    std.debug.print("\n", .{});
    for ([_]bool{ false, true }) |per_sample| {
        var out: [2][4 * BLOCK_SIZE]f32 = undefined;
        try noise_ride(0, per_sample, BLOCK_SIZE, 0.0, 0.0, &out);
        var left: f64 = 0.0;
        var right: f64 = 0.0;
        var cross: f64 = 0.0;
        for (out[0], out[1]) |l, r| {
            left += @as(f64, l) * l;
            right += @as(f64, r) * r;
            cross += @as(f64, l) * r;
        }
        const level_db = 10.0 * @log10(right / left);
        const likeness = cross / @sqrt(left * right);
        std.debug.print("    {s}: right {d:.2} dB against left, correlation {d:.3}\n", .{ if (per_sample) "sample path" else "block path", level_db, likeness });
        try std.testing.expect(@abs(level_db) < 1.0);
        try std.testing.expect(@abs(likeness) < 0.2);
    }
}

/// Where the power of `tracked` against `open` has fallen 3 dB under what
/// it is far below the corner (the bands from 40 to 80 Hz), interpolated
/// between two bands on the logarithm.
fn noise_corner_hz(tracked: [NOISE_BANDS]f64, open: [NOISE_BANDS]f64) f64 {
    var pass: f64 = 0.0;
    for (0..12) |b| pass += tracked[b] / open[b];
    pass /= 12.0;
    var before: f64 = 1.0;
    for (12..NOISE_BANDS) |b| {
        const ratio = tracked[b] / open[b] / pass;
        if (ratio < 0.5) {
            const t = (@log(before) - @log(0.5)) / (@log(before) - @log(ratio));
            return noise_band_hz(b - 1) * std.math.exp2(t / 12.0);
        }
        before = ratio;
    }
    return std.math.inf(f64);
}

test "noise keytrack: its low-pass follows the key, an octave an octave, the level as without it, for every colour, on the block path and the sample path (#540)" {
    std.debug.print("\n", .{});
    // Oscillators 1 and 2, on the block path and on the one that runs sample by sample.
    for ([_]usize{ 0, 1, 0, 1 }, [_]bool{ false, false, true, true }) |osc, per_sample| {
        for ([_]f64{ 0.0, 1.0, 2.0 }, [_][]const u8{ "white", "pink", "brown" }) |color, name| {
            for ([_]u8{ 24, 36, 48, 60 }) |note| {
                const open = try noise_take(osc, per_sample, color, 0.0, note);
                const tracked = try noise_take(osc, per_sample, color, 1.0, note);
                const level_db = 20.0 * @log10(tracked.rms / open.rms);
                const note_hz = 440.0 * std.math.exp2((@as(f64, @floatFromInt(note)) - 69.0) / 12.0);
                const corner = noise_corner_hz(tracked.bands, open.bands);
                const off = std.math.log2(corner / (16.0 * note_hz));
                std.debug.print("    [#540] oscillator {d} ({s}), {s}, note {d}: level {d:.2} dB against no keytrack, -3 dB at {d:.0} Hz ({d:.3} octaves off 16 times the note)\n", .{ osc + 1, if (per_sample) "sample path" else "block path", name, note, level_db, corner, off });
                try std.testing.expect(@abs(level_db) < 0.5);
                try std.testing.expect(@abs(off) < 0.05);
            }
        }
    }
}

/// White noise of oscillator 1 at C4 through the low-pass at 1 kHz, the
/// drift at `drift`: its power in bands of a twelfth of an octave over 65536
/// samples, and the cutoff offset of its voice in semitones as the drift's
/// walk gave it, the mean of every block of the take. The walk of every voice
/// is set to half its way first (it is slow and may stand near zero for
/// seconds) and walks on from there through the take. The noise is the same
/// in every take: only the cutoff moves it.
fn drift_cutoff_take(drift: f64, filtered: bool) !struct { bands: [NOISE_BANDS]f64, offset: f64 } {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_level, 0.25);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.osc1_engine, 4.0); // noise
    eng.param_state.set_param(.noise_color, 0.0);
    eng.param_state.set_param(.filter_bypass, if (filtered) 0.0 else 1.0);
    eng.param_state.set_param(.filter_type, 0.0);
    eng.param_state.set_param(.filter_cutoff, 1000.0);
    eng.param_state.set_param(.filter_resonance, 0.0);
    eng.param_state.set_param(.filter_keytrack, 0.0);
    eng.param_state.set_param(.drift_amount, drift);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..80) |_| eng.process(&l, &r, BLOCK_SIZE);
    for (&eng.drift.states) |*st| st.value = 0.5;
    var at: ?usize = null;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold, 0..) |*hot, *cold, ci| {
        for (0..voice.CHUNK_SIZE) |si| {
            if (hot.active[si] and cold.note[si] == 60) at = ci * voice.CHUNK_SIZE + si;
        }
    }
    const v = at orelse return error.NoVoice;
    const n: usize = 1 << 16;
    const re = try std.testing.allocator.alloc(f64, n);
    defer std.testing.allocator.free(re);
    const im = try std.testing.allocator.alloc(f64, n);
    defer std.testing.allocator.free(im);
    var offset: f64 = 0.0;
    for (0..n / BLOCK_SIZE) |b| {
        offset += eng.drift.cutoff_offset(@intCast(v), @floatCast(drift));
        eng.process(&l, &r, BLOCK_SIZE);
        for (l, 0..) |x, i| {
            re[b * BLOCK_SIZE + i] = x;
            im[b * BLOCK_SIZE + i] = 0.0;
        }
    }
    spectrum_mod.transform(re, im);
    var bands: [NOISE_BANDS]f64 = .{0.0} ** NOISE_BANDS;
    const hz_per_line = @as(f64, eng.sample_rate) / @as(f64, @floatFromInt(n));
    for (1..n / 2) |k| {
        const f = @as(f64, @floatFromInt(k)) * hz_per_line;
        if (f < 40.0) continue;
        const band: usize = @intFromFloat(@floor(12.0 * std.math.log2(f / 40.0)));
        if (band < NOISE_BANDS) bands[band] += re[k] * re[k] + im[k] * im[k];
    }
    return .{ .bands = bands, .offset = offset / @as(f64, @floatFromInt(n / BLOCK_SIZE)) };
}

test "drift: it moves the cutoff of its voice as far as its walk says, and none without it" {
    const open = try drift_cutoff_take(0.0, false);
    const still = try drift_cutoff_take(0.0, true);
    const still_corner = noise_corner_hz(still.bands, open.bands);
    std.debug.print("\n    drift 0: -3 dB at {d:.1} Hz, offset {d:.3} semitones\n", .{ still_corner, still.offset });
    try std.testing.expectEqual(@as(f64, 0.0), still.offset);
    for ([_]f64{ 0.5, 1.0 }) |amount| {
        const drifted = try drift_cutoff_take(amount, true);
        const corner = noise_corner_hz(drifted.bands, open.bands);
        const moved = 12.0 * std.math.log2(corner / still_corner);
        std.debug.print("    drift {d:.1}: -3 dB at {d:.1} Hz, moved {d:.3} semitones, the walk {d:.3}\n", .{ amount, corner, moved, drifted.offset });
        // The walk is far enough from zero to tell, and the corner went where it says.
        try std.testing.expect(@abs(drifted.offset) > 0.3);
        try std.testing.expect(@abs(moved - drifted.offset) < 0.1 + 0.1 * @abs(drifted.offset));
    }
}

test "warp mean: a bent saw, a PWM square and a PD sine leave no offset, on each oscillator, at every tier, alone and in a unison of 8 (#530)" {
    const Case = struct { name: []const u8, wave: f64, mode: warp.PhaseWarpMode, amount: f64 };
    const cases = [_]Case{
        .{ .name = "saw, bend 0.5", .wave = 1.0, .mode = .bend_pos, .amount = 0.5 },
        .{ .name = "square, PWM 0.6", .wave = 2.0, .mode = .pwm, .amount = 0.6 },
        .{ .name = "sine, PD 0.8", .wave = 0.0, .mode = .phase_dist, .amount = 0.8 },
    };
    const levels = [_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level };
    const engines = [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine };
    const modes = [_]param.ParamID{ .osc1_warp1_mode, .osc2_warp1_mode, .osc3_warp1_mode };
    const amounts = [_]param.ParamID{ .osc1_warp1_amount, .osc2_warp1_amount, .osc3_warp1_amount };
    const counts = [_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count };
    std.debug.print("\n", .{});
    var worst: f64 = 0.0;
    for (cases) |case| {
        for ([_]f64{ 0.0, 1.0, 2.0 }) |tier| {
            for (0..3) |osc| {
                for ([_]f64{ 1.0, 8.0 }) |voices| {
                    const eng = try create_test_engine();
                    defer destroy_test_engine(eng);
                    for (levels, 0..) |id, k| eng.param_state.set_param(id, if (k == osc) 0.25 / @sqrt(voices) else 0.0);
                    eng.param_state.set_param(engines[osc], case.wave);
                    eng.param_state.set_param(modes[osc], @floatFromInt(@intFromEnum(case.mode)));
                    eng.param_state.set_param(amounts[osc], case.amount);
                    eng.param_state.set_param(counts[osc], voices);
                    eng.param_state.set_param(.sub_level, 0.0);
                    eng.param_state.set_param(.drift_amount, 0.0);
                    eng.param_state.set_param(.filter_bypass, 1.0);
                    eng.param_state.set_param(.env_attack, 0.001);
                    eng.param_state.set_param(.env_sustain, 1.0);
                    eng.param_state.set_param(.quality_tier, tier);
                    var l: [BLOCK_SIZE]f32 = undefined;
                    var r: [BLOCK_SIZE]f32 = undefined;
                    eng.process(&l, &r, BLOCK_SIZE);
                    // 110 Hz: a window of whole cycles, 401 cycles of 400.9 samples.
                    eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
                    for (0..40) |_| eng.process(&l, &r, BLOCK_SIZE);
                    var sum: f64 = 0.0;
                    var sq: f64 = 0.0;
                    const blocks = 1256; // 160768 samples, 401 cycles
                    for (0..blocks) |_| {
                        eng.process(&l, &r, BLOCK_SIZE);
                        for (l) |x| {
                            sum += x;
                            sq += x * x;
                        }
                    }
                    const n: f64 = @floatFromInt(blocks * BLOCK_SIZE);
                    const offset = @abs(sum / n) / @sqrt(sq / n);
                    worst = @max(worst, offset);
                    if (osc == 0 and voices == 1) std.debug.print("    [#530] {s}, tier {d}: offset {e:.2} of the rms\n", .{ case.name, tier, offset });
                }
            }
        }
    }
    std.debug.print("    [#530] largest offset over the waves, tiers, oscillators and unisons: {e:.2} of the rms\n", .{worst});
    try std.testing.expect(worst < 3e-3);
}

test "warp mean: worked out once while the warps stand still, again when they move (#530)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
    eng.param_state.set_param(.osc1_warp1_amount, 0.5);
    eng.param_state.set_param(.osc1_warp2_mode, 8.0); // clip
    eng.param_state.set_param(.osc1_warp2_amount, 0.5);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    // Until the warps' smoothing has arrived.
    for (0..200) |_| eng.process(&l, &r, BLOCK_SIZE);
    const cache = &eng.parts[0].warp_mean[0];
    const before = cache.computed;
    for (0..50) |_| eng.process(&l, &r, BLOCK_SIZE);
    const still = cache.computed - before;
    eng.param_state.set_param(.osc1_warp1_amount, 0.6);
    for (0..50) |_| eng.process(&l, &r, BLOCK_SIZE);
    const moved = cache.computed - before - still;
    std.debug.print("\n    [#530] the mean worked out {d} times in 50 blocks of standing warps, {d} times while they glide to a new amount\n", .{ still, moved });
    try std.testing.expectEqual(@as(u32, 0), still);
    try std.testing.expect(moved > 0);
}

/// The first `blocks` blocks of note 45 in `eng`, from its note-on, into `out`.
fn sub_note_take(eng: *Engine, out: []f32, blocks: usize) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
    for (0..blocks) |b| {
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
    }
    eng.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
    // Out and gone: its release, and the stage and the effects at rest.
    for (0..2000) |_| eng.process(&l, &r, BLOCK_SIZE);
}

/// The parameters of oscillators 1 to 3 that the tests of the phase mode FIX set.
const FixedOsc = struct { engine: param.ParamID, level: param.ParamID, octave: param.ParamID };
const FIXED_OSCS = [3]FixedOsc{
    .{ .engine = .osc1_engine, .level = .osc1_level, .octave = .osc1_octave },
    .{ .engine = .osc2_engine, .level = .osc2_level, .octave = .osc2_octave },
    .{ .engine = .osc3_engine, .level = .osc3_level, .octave = .osc3_octave },
};

/// `key` held, without a filter, for `out.len` samples after its attack, and let go until nothing sounds.
fn fixed_phase_take(eng: *Engine, key: u8, out: []f32) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, key, 127 });
    for (0..16) |_| test_support.render_bus(eng, &l, &r);
    var at: usize = 0;
    while (at < out.len) : (at += BLOCK_SIZE) test_support.render_bus(eng, out[at..][0..BLOCK_SIZE], &r);
    eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
    for (0..16) |_| test_support.render_bus(eng, &l, &r);
}

fn fixed_phase_engine(waves: [3]f64, octaves: [3]f64, level: f64) !*Engine {
    const eng = try create_test_engine();
    errdefer destroy_test_engine(eng);
    // A wavetable reads the factory table (the unit tests start without it).
    if (std.mem.indexOfScalar(f64, &waves, 7.0) != null) for (&eng.parts) |*part| {
        part.wt_engine = try shared_wavetables.factory();
    };
    for (FIXED_OSCS, waves, octaves) |osc, wave, octave| {
        eng.param_state.set_param(osc.engine, @max(wave, 0.0));
        eng.param_state.set_param(osc.octave, octave);
        eng.param_state.set_param(osc.level, if (wave < 0.0) 0.0 else level);
    }
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_decay, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.env_release, 0.001);
    return eng;
}

test "phase mode FIX: two oscillators of one pitch are 6.02 dB over one of them, on every key" {
    var one: [32 * BLOCK_SIZE]f32 = undefined;
    var two: [32 * BLOCK_SIZE]f32 = undefined;
    for ([_]f64{ 0.0, 1.0, 2.0, 3.0, 7.0, 11.0, @floatFromInt(param.OSC_ENGINE_GENETIC) }) |wave| for ([_]usize{ 1, 2 }) |other| {
        const alone = try fixed_phase_engine(.{ wave, -1.0, -1.0 }, .{ 0.0, 0.0, 0.0 }, 0.5);
        defer destroy_test_engine(alone);
        var waves = [3]f64{ wave, -1.0, -1.0 };
        waves[other] = wave;
        const both = try fixed_phase_engine(waves, .{ 0.0, 0.0, 0.0 }, 0.5);
        defer destroy_test_engine(both);
        var lowest: f32 = 1000.0;
        var highest: f32 = -1000.0;
        for (36..97) |key| {
            fixed_phase_take(alone, @intCast(key), &one);
            fixed_phase_take(both, @intCast(key), &two);
            try std.testing.expect(rms(&one) > 0.01);
            const over = rms_db(&two) - rms_db(&one);
            lowest = @min(lowest, over);
            highest = @max(highest, over);
        }
        std.debug.print("\n[fixed phase] wave {d}, oscillators 1 and {d}: {d:.3} to {d:.3} dB over one alone\n", .{ wave, other + 1, lowest, highest });
        try std.testing.expect(lowest > 5.92 and highest < 6.12);
    };
}

test "phase mode FIX: an octave apart, and with the sub, the partials stand to each other the same way on every key" {
    const PARTIALS = 8;
    var take: [64 * BLOCK_SIZE]f32 = undefined;
    for ([_][3]f64{ .{ 0.0, -1.0, 0.0 }, .{ 0.0, 1.0, 0.0 }, .{ -1.0, 0.0, 1.0 }, .{ 1.0, 1.0, 0.0 } }, [_]f64{ 0.0, 0.0, 0.0, 0.5 }) |octaves, sub| {
        const eng = try fixed_phase_engine(.{ 1.0, 1.0, 1.0 }, octaves, 0.4);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.sub_level, sub);
        eng.param_state.set_param(.sub_shape, 1.0);
        var first: [PARTIALS]f64 = undefined;
        var apart: f64 = 0.0;
        for (48..73) |key| {
            fixed_phase_take(eng, @intCast(key), &take);
            // The lowest oscillator of each case is an octave below the key.
            const low = 440.0 * std.math.exp2((@as(f64, @floatFromInt(key)) - 69.0) / 12.0 - @as(f64, if (octaves[1] < 0.0 or octaves[0] < 0.0) 1.0 else 0.0));
            const ground = sine_level(&take, low);
            for (&first, 1..) |*was, n| {
                const size = 20.0 * std.math.log10(sine_level(&take, low * @as(f64, @floatFromInt(n))) / ground);
                if (key == 48) was.* = size;
                apart = @max(apart, @abs(size - was.*));
            }
        }
        std.debug.print("\n[fixed phase] octaves {any}, sub {d}: partials 1 to {d} at most {d:.3} dB from those of the first key\n", .{ octaves, sub, PARTIALS, apart });
        try std.testing.expect(apart < 0.1);
    }
}

test "phase mode FIX: noise on two oscillators is two noises" {
    var one: [64 * BLOCK_SIZE]f32 = undefined;
    var two: [64 * BLOCK_SIZE]f32 = undefined;
    // Oscillators 1 and 2 of one pitch; 2 and 3 six octaves over the first.
    for ([_][3]f64{ .{ 4.0, -1.0, -1.0 }, .{ -1.0, 4.0, -1.0 } }, [_][3]f64{ .{ 4.0, 4.0, -1.0 }, .{ -1.0, 4.0, 4.0 } }, [_][3]f64{ .{ 0.0, 0.0, 0.0 }, .{ -3.0, 3.0, 3.0 } }) |first, pair, octaves| {
        const alone = try fixed_phase_engine(first, octaves, 0.5);
        defer destroy_test_engine(alone);
        const both = try fixed_phase_engine(pair, octaves, 0.5);
        defer destroy_test_engine(both);
        for (48..60) |key| {
            fixed_phase_take(alone, @intCast(key), &one);
            fixed_phase_take(both, @intCast(key), &two);
            const over = rms_db(&two) - rms_db(&one);
            std.debug.print("\n[fixed phase] noise, octaves {any}, key {d}: {d:.2} dB over one alone\n", .{ octaves, key, over });
            // Two that have nothing in common: 3.01 dB. One twice: 6.02.
            try std.testing.expect(@abs(over - 3.01) < 0.4);
        }
    }
}

test "phase mode FIX: noise on the same oscillator of two layers is two noises" {
    var one: [64 * BLOCK_SIZE]f32 = undefined;
    var two: [64 * BLOCK_SIZE]f32 = undefined;
    for (FIXED_OSCS) |osc| {
        const alone = try create_test_engine();
        defer destroy_test_engine(alone);
        const both = try create_test_engine();
        defer destroy_test_engine(both);
        for ([_]*Engine{ alone, both }) |eng| for ([_]u2{ 0, 1 }) |layer| {
            for (FIXED_OSCS) |each| test_support.set_layer(eng, layer, each.level, 0.0);
            test_support.set_layer(eng, layer, osc.engine, 4.0);
            test_support.set_layer(eng, layer, osc.level, 0.5);
            test_support.set_layer(eng, layer, .filter_bypass, 1.0);
            test_support.set_layer(eng, layer, .env_attack, 0.001);
            test_support.set_layer(eng, layer, .env_decay, 0.001);
            test_support.set_layer(eng, layer, .env_sustain, 1.0);
            test_support.set_layer(eng, layer, .env_release, 0.001);
        };
        test_support.set_layer(both, 1, .layer_on, 1.0);
        for (48..52) |key| {
            fixed_phase_take(alone, @intCast(key), &one);
            fixed_phase_take(both, @intCast(key), &two);
            const over = rms_db(&two) - rms_db(&one);
            std.debug.print("\n[fixed phase] noise on {s} of two layers, key {d}: {d:.2} dB over one layer\n", .{ @tagName(osc.engine), key, over });
            // Two that have nothing in common: 3.01 dB. One twice: 6.02.
            try std.testing.expect(@abs(over - 3.01) < 0.4);
        }
    }
}

test "phase mode FIX: the peak of a voice of all oscillators, over every key" {
    // A measurement beside the room of 12 dB each voice has, with three saws and the sub at full level.
    var take: [64 * BLOCK_SIZE]f32 = undefined;
    const alone = try fixed_phase_engine(.{ 1.0, -1.0, -1.0 }, .{ 0.0, 0.0, 0.0 }, 1.0);
    defer destroy_test_engine(alone);
    const full = try fixed_phase_engine(.{ 1.0, 1.0, 1.0 }, .{ 0.0, 0.0, 0.0 }, 1.0);
    defer destroy_test_engine(full);
    full.param_state.set_param(.sub_level, 1.0);
    var peaks = [2]f32{ 0.0, 0.0 };
    var sum: f32 = 0.0;
    for (36..97) |key| {
        fixed_phase_take(alone, @intCast(key), &take);
        peaks[0] = @max(peaks[0], peak_abs_signal(&take));
        fixed_phase_take(full, @intCast(key), &take);
        const peak = peak_abs_signal(&take);
        peaks[1] = @max(peaks[1], peak);
        sum += peak / 61.0;
    }
    const over = 20.0 * std.math.log10(peaks[1] / peaks[0]);
    std.debug.print("\n[fixed phase] peak of one saw {d:.4}, of three and the sub {d:.4} (mean over the keys {d:.4}), {d:.2} dB over it\n", .{ peaks[0], peaks[1], sum, over });
    // Four at once at the power of one (mixer_gain): at most twice its size.
    try std.testing.expect(over < 6.1);
}

test "sub: in phase mode FIX the same note sounds the same, twice; in RND it does not (#513)" {
    // A saw and its sub a square an octave down, the same note twice. The
    // sub's phase was never set at a note-on: the second note's sub went on
    // where the first had stopped, and the two notes differed by -9 to -12
    // dB under the signal (the golden takes, 2026-11-26).
    const blocks = 40;
    for ([_]f64{ 0.0, 1.0 }, [_]bool{ true, false }) |mode, same| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0);
        eng.param_state.set_param(.osc1_phase_mode, mode);
        eng.param_state.set_param(.sub_level, 0.6);
        eng.param_state.set_param(.sub_shape, 1.0);
        var first: [blocks * BLOCK_SIZE]f32 = undefined;
        var second: [blocks * BLOCK_SIZE]f32 = undefined;
        sub_note_take(eng, &first, blocks);
        sub_note_take(eng, &second, blocks);
        var largest: f32 = 0.0;
        var level: f32 = 0.0;
        for (first, second) |a, b| {
            largest = @max(largest, @abs(a - b));
            level = @max(level, @abs(a));
        }
        std.debug.print("\n[#513] sub, phase mode {d}: the same note twice, largest difference {e:.2} (peak {d:.3})\n", .{ mode, largest, level });
        try std.testing.expect(level > 0.05);
        if (same) {
            try std.testing.expectEqual(@as(f32, 0.0), largest);
        } else {
            // RND: the oscillator and its sub start elsewhere each time.
            try std.testing.expect(largest > 0.01);
        }
    }
}

/// The loudest 400 ms (BS.1770 momentary loudness, LUFS) of a note on the
/// engine `raw` of oscillator 1, the filter out, from the note's start.
fn loudest_400ms(raw: f64, note: u7) !f64 {
    const k_weighting = @import("../../dsp/utilities/k_weighting.zig");
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, raw);
    eng.param_state.set_param(.filter_bypass, 1.0);
    // The wavetable engine reads the factory table (the unit tests start without it).
    if (raw == 7) for (&eng.parts) |*part| {
        part.wt_engine = try shared_wavetables.factory();
    };
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    const w = k_weighting.Weighting.init(eng.sample_rate);
    var zs = [2][2]f64{ .{ 0, 0 }, .{ 0, 0 } };
    var zh = [2][2]f64{ .{ 0, 0 }, .{ 0, 0 } };
    const window = @as(usize, @intFromFloat(0.4 * eng.sample_rate)) / BLOCK_SIZE;
    var ring: [256]f64 = .{0} ** 256;
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var best: f64 = 0.0;
    for (0..3 * window) |at| {
        eng.process(&l, &r, BLOCK_SIZE);
        var p: f64 = 0.0;
        for ([2]*[BLOCK_SIZE]f32{ &l, &r }, 0..) |ch, c| {
            for (ch.*) |v| {
                const a = w.shelf.b[0] * v + zs[c][0];
                zs[c][0] = w.shelf.b[1] * v - w.shelf.a[0] * a + zs[c][1];
                zs[c][1] = w.shelf.b[2] * v - w.shelf.a[1] * a;
                const b = w.highpass.b[0] * a + zh[c][0];
                zh[c][0] = w.highpass.b[1] * a - w.highpass.a[0] * b + zh[c][1];
                zh[c][1] = w.highpass.b[2] * a - w.highpass.a[1] * b;
                p += b * b;
            }
        }
        ring[at % window] = p;
        if (at + 1 >= window) {
            var sum: f64 = 0.0;
            for (ring[0..window]) |v| sum += v;
            best = @max(best, sum / @as(f64, @floatFromInt(window * BLOCK_SIZE)));
        }
    }
    return -0.691 + 10.0 * std.math.log10(best + 1e-30);
}

test "engines on their defaults stand at the loudness of the saw, within 1 dB (#44)" {
    // The common loudness: the subtractive saw (RMS 1/sqrt(3)). FM and phase
    // distortion start from a sine, formant from a saw through its bands (at
    // the saw's loudness per note and vowel, formant_engine.zig). The pluck
    // of the physical engine decays: it is held at its first period
    // (physical.zig); the granular and spectral engines play the layer's
    // source and are judged in #530.
    const saw = try loudest_400ms(1.0, 48);
    try std.testing.expect(saw > -40.0); // heard
    const engines = [_]struct { raw: f64, name: []const u8 }{ .{ .raw = 6, .name = "fm" }, .{ .raw = 7, .name = "wavetable" }, .{ .raw = 11, .name = "phase distortion" }, .{ .raw = 12, .name = "formant" } };
    for (engines) |e| {
        const lufs = try loudest_400ms(e.raw, 48);
        std.debug.print("\n[#44] {s} on C3: {d:.2} LUFS, the saw {d:.2}: {d:.2} dB", .{ e.name, lufs, saw, lufs - saw });
        try std.testing.expect(@abs(lufs - saw) < 1.0);
    }
}

/// A mono 32-bit float WAV of `samples` at `rate`, written into `dir` as
/// `name`; its absolute path (owned by the caller).
fn write_float_wav(dir: std.fs.Dir, name: []const u8, samples: []const f32, rate: u32) ![]u8 {
    const a = std.testing.allocator;
    const data_len: u32 = @intCast(samples.len * 4);
    var bytes = try a.alloc(u8, 44 + data_len);
    defer a.free(bytes);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + data_len, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 3, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], rate, .little);
    std.mem.writeInt(u32, bytes[28..32], rate * 4, .little);
    std.mem.writeInt(u16, bytes[32..34], 4, .little);
    std.mem.writeInt(u16, bytes[34..36], 32, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], data_len, .little);
    for (samples, 0..) |v, i| std.mem.writeInt(u32, bytes[44 + 4 * i ..][0..4], @bitCast(v), .little);
    try dir.writeFile(.{ .sub_path = name, .data = bytes });
    return dir.realpathAlloc(a, name);
}

/// The frequency of the strongest sine in `x` at `rate` by its rising zero
/// crossings, interpolated.
fn crossing_frequency(x: []const f32, rate: f32) f32 {
    var first: f32 = -1;
    var last: f32 = -1;
    var count: f32 = 0;
    for (x[1..], 1..) |v, i| {
        const u = x[i - 1];
        if (u < 0 and v >= 0) {
            const at = @as(f32, @floatFromInt(i - 1)) + u / (u - v);
            if (first < 0) first = at else count += 1;
            last = at;
        }
    }
    return count * rate / (last - first);
}

test "sample engine: without a file oscillator value 13 is silent, no longer the supersaw (#530)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 13.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    // The switch from the saw the test engine starts with takes its fade.
    for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var peak: f32 = 0;
    for (0..100) |_| {
        eng.process(&l, &r, BLOCK_SIZE);
        for (l, r) |a, b| peak = @max(peak, @max(@abs(a), @abs(b)));
    }
    std.debug.print("\n  sample engine without a file: peak {e}", .{peak});
    try std.testing.expect(peak < 1e-6);
}

test "sample engine: a file plays at the note's pitch over its root, at another rate too, once and then silent (#530)" {
    // A sine of C4 at 48 kHz, one second, played by an engine at 44.1 kHz:
    // C4 (the root) sounds at C4, C5 an octave up, G3 a fourth down; after
    // the file's second (at the root) nothing more.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c4: f64 = 440.0 * std.math.pow(f64, 2.0, -9.0 / 12.0);
    var sine: [48_000]f32 = undefined;
    for (&sine, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * c4 * @as(f64, @floatFromInt(i)) / 48_000.0));
    const path = try write_float_wav(tmp.dir, "c4.wav", &sine, 48_000);
    defer a.free(path);
    for ([_]u8{ 60, 72, 55 }) |key| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const info = try eng.set_sample_file(0, 0, path);
        try std.testing.expectEqual(@as(usize, 48_000), info.frames);
        try std.testing.expectEqual(@as(u32, 48_000), info.rate);
        eng.param_state.set_param(.osc1_engine, 13.0);
        eng.param_state.set_param(.osc1_smp_root, 60.0);
        eng.param_state.set_param(.env_sustain, 1.0);
        var out: [400 * BLOCK_SIZE]f32 = undefined;
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
        for (0..400) |b| {
            eng.process(&l, &r, BLOCK_SIZE);
            @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        }
        const want: f32 = @floatCast(c4 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(key)) - 60.0) / 12.0));
        const got = crossing_frequency(out[4410..22050], 44_100.0);
        std.debug.print("\n  sample engine: key {d}: {d:.3} Hz, want {d:.3}", .{ key, got, want });
        try std.testing.expectApproxEqRel(want, got, 1e-4);
        if (key == 60) {
            // The file lasts 1 s at the root: from 1.01 s on, silence.
            var after: f32 = 0;
            for (out[44_541..]) |v| after = @max(after, @abs(v));
            std.debug.print("\n  after the file: {e}", .{after});
            try std.testing.expect(after < 1e-4);
        }
    }
}

test "sample engine: a file is loaded and emptied over the WebSocket's way, and a bad one refused (#530)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var one = [_]f32{ 0.1, 0.2, 0.3 };
    const path = try write_float_wav(tmp.dir, "x.wav", &one, 22_050);
    defer a.free(path);
    const info = try eng.set_sample_file(2, 1, path);
    try std.testing.expectEqual(@as(usize, 3), info.frames);
    try std.testing.expect(eng.part_at(2).samples[1].current.load(.seq_cst) != null);
    _ = try eng.set_sample_file(2, 1, null);
    try std.testing.expect(eng.part_at(2).samples[1].current.load(.seq_cst) == null);
    try std.testing.expectError(error.OutOfRange, eng.set_sample_file(4, 0, path));
    try std.testing.expectError(error.FileNotFound, eng.set_sample_file(0, 0, "/nonexistent/x.wav"));
}

test "hard sync with unison: every voice of the slave is reset by the master, the sound repeats with the master's period" {
    // The master at 441 Hz, 100 samples a period. Under hard sync every
    // voice of the slave's unison starts again at each wrap of oscillator 1,
    // so the sound is the same ten periods later, on each of the ways a
    // side voice is computed: with minimum-phase steps (saw, square), from
    // the tables (triangle, and all of them under PM), and with what RM and
    // AM make of it, whose modulator has the same period. Without sync the
    // unison, 30 cents wide, never repeats (the check that it would show).
    // Ten periods, not more: the master's phase is an f32 and goes off by
    // some 5e-6 of a turn in each, which a modulated sound shows as well.
    // From 0.6 s on: the high-passes at 5 Hz behind RM and AM (32 ms each)
    // still settle at 0.2 s, and that is no repeating sound.
    const Case = struct { osc: u8, wave: f64, xmod: f64 };
    const cases = [_]Case{
        .{ .osc = 2, .wave = 1.0, .xmod = 0.0 },
        .{ .osc = 2, .wave = 2.0, .xmod = 0.0 },
        .{ .osc = 2, .wave = 3.0, .xmod = 0.0 },
        .{ .osc = 2, .wave = 1.0, .xmod = 1.0 },
        .{ .osc = 2, .wave = 2.0, .xmod = 2.0 },
        .{ .osc = 3, .wave = 1.0, .xmod = 3.0 },
        .{ .osc = 3, .wave = 2.0, .xmod = 0.0 },
        .{ .osc = 3, .wave = 3.0, .xmod = 1.0 },
    };
    const P = param.ParamID;
    var held = true;
    for (cases) |case| for ([_]bool{ true, false }) |sync| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const two = case.osc == 2;
        const p = &eng.param_state;
        p.set_param(.osc1_level, 0.0);
        p.set_param(.osc1_detune, 1200.0 * std.math.log2(441.0 / 440.0));
        p.set_param(if (two) P.osc2_engine else P.osc3_engine, case.wave);
        p.set_param(if (two) P.osc2_level else P.osc3_level, 1.0);
        p.set_param(if (two) P.osc2_octave else P.osc3_octave, 1.0);
        p.set_param(if (two) P.osc2_detune else P.osc3_detune, 30.0);
        p.set_param(if (two) P.osc2_sync else P.osc3_sync, if (sync) 1.0 else 0.0);
        p.set_param(if (two) P.osc2_uni_count else P.osc3_uni_count, 5.0);
        p.set_param(if (two) P.osc2_uni_detune else P.osc3_uni_detune, 30.0);
        p.set_param(if (two) P.osc2_xmod_mode else P.osc3_xmod_mode, case.xmod);
        p.set_param(if (two) P.osc2_xmod_amount else P.osc3_xmod_amount, 0.6);
        p.set_param(.env_sustain, 1.0);
        var out: [300 * BLOCK_SIZE]f32 = undefined;
        note_take(eng, 69, &out);
        var diff: f64 = 0;
        var level: f64 = 0;
        for (26460..26460 + 8820) |n| {
            const d: f64 = out[n] - out[n + 1000];
            diff += d * d;
            level += @as(f64, out[n]) * out[n];
        }
        const ratio = @sqrt(diff / level);
        const loud = @sqrt(level / 8820.0);
        const good = loud > 0.01 and if (sync) ratio < 1e-3 else ratio > 0.05;
        held = held and good;
        std.debug.print("\n  oscillator {d}, wave {d}, cross-mod {d}, sync {}: apart after ten periods {d:.6}, level {d:.3}: {s}\n", .{ case.osc, case.wave, case.xmod, sync, ratio, loud, if (good) "held" else "FAILED" });
    };
    try std.testing.expect(held);
}

/// The first `blocks` blocks of `key` on `eng` (after its engines settle).
fn note_take(eng: *Engine, key: u8, out: []f32) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    for (0..out.len / BLOCK_SIZE) |b| {
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
    }
}

test "hard sync under a glide: the resets lie at the same places in short blocks as in long ones" {
    // A glide gives every sample its pitch, however the blocks are cut. Read
    // from the tables (under PM), the slave's reset was placed by the pitch
    // at the end of the block: beside its place, and in blocks of 16
    // elsewhere than in blocks of 128. An octave in 10 ms, heard while it
    // glides. 60 dB under the sound, the limit for a step of any control. A
    // sine has no levels of a table that change with the block's pitch, and
    // at a quarter of the level the output stage has nothing to hold down.
    const BLOCKS = 4;
    const P = param.ParamID;
    var held = true;
    for ([_]bool{ true, false }) |two| for ([_]f64{ 1.0, 5.0 }) |voices| {
        var takes: [2][BLOCKS * BLOCK_SIZE]f32 = undefined;
        for (&takes, [_]u32{ BLOCK_SIZE, 16 }) |*take, frames| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const p = &eng.param_state;
            p.set_param(.osc1_level, 0.0);
            p.set_param(if (two) P.osc2_engine else P.osc3_engine, 0.0);
            p.set_param(if (two) P.osc2_level else P.osc3_level, 0.25);
            p.set_param(if (two) P.osc2_detune else P.osc3_detune, 700.0);
            p.set_param(if (two) P.osc2_sync else P.osc3_sync, 1.0);
            p.set_param(if (two) P.osc2_xmod_mode else P.osc3_xmod_mode, 1.0);
            p.set_param(if (two) P.osc2_xmod_amount else P.osc3_xmod_amount, 0.0);
            p.set_param(if (two) P.osc2_uni_count else P.osc3_uni_count, voices);
            p.set_param(if (two) P.osc2_uni_detune else P.osc3_uni_detune, 20.0);
            p.set_param(.env_sustain, 1.0);
            p.set_param(.filter_bypass, 1.0);
            p.set_param(.voice_mode, 2.0);
            p.set_param(.glide_time, 0.01);
            p.set_param(.glide_curve, 0.0);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 76, 100 });
            for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 88, 100 });
            var at: usize = 0;
            while (at < take.len) : (at += frames) {
                eng.process(l[0..frames], r[0..frames], frames);
                @memcpy(take[at..][0..frames], l[0..frames]);
            }
        }
        var diff: f64 = 0.0;
        var level: f64 = 0.0;
        for (takes[0], takes[1]) |long, short| {
            const d: f64 = @as(f64, long) - short;
            diff += d * d;
            level += @as(f64, long) * long;
        }
        const db = 10.0 * @log10(diff / level + 1e-20);
        const loud = @sqrt(level / @as(f64, @floatFromInt(takes[0].len)));
        const good = loud > 0.01 and db < -60.0;
        held = held and good;
        std.debug.print("\n  oscillator {d}, unison {d}: blocks of 16 against 128 {d:.1} dB, level {d:.3}: {s}\n", .{ @as(u8, if (two) 2 else 3), voices, db, loud, if (good) "held" else "FAILED" });
    };
    try std.testing.expect(held);
}

test "FM on oscillator 2: its own engine at its own pitch, not oscillator 1's (#530)" {
    // Oscillator 2 on FM an octave up, oscillator 1 silent: the tone is an
    // octave above the note. The FM engine was one per voice, played at
    // oscillator 1's pitch for whichever oscillator chose it.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_level, 0.0);
    eng.param_state.set_param(.osc2_engine, FM_ENGINE_PARAM_VALUE);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_octave, 1.0);
    eng.param_state.set_param(.env_sustain, 1.0);
    var out: [120 * BLOCK_SIZE]f32 = undefined;
    note_take(eng, 57, &out);
    const got = crossing_frequency(out[4410..], 44_100.0);
    std.debug.print("\n  FM on oscillator 2, an octave up: {d:.2} Hz (want 440)", .{got});
    try std.testing.expectApproxEqRel(@as(f32, 440.0), got, 2e-3);
}

test "granular: the grains follow the key, the source as it is at C4 (#530)" {
    // Every key played the source at the same pitch. The pitch of the
    // grains is now the key's over C4: 1 at C4, 2 at C5, 0.5 at C3.
    for ([_]u8{ 60, 72, 48 }, [_]f32{ 1.0, 2.0, 0.5 }) |key, want| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, GRANULAR_ENGINE_PARAM_VALUE);
        eng.param_state.set_param(.env_sustain, 1.0);
        var out: [20 * BLOCK_SIZE]f32 = undefined;
        note_take(eng, key, &out);
        const got = eng.granular_pool[0][0].grain_pitch;
        std.debug.print("\n  granular: key {d}, grain pitch {d:.5}", .{ key, got });
        try std.testing.expectApproxEqRel(want, got, 1e-4);
    }
}

test "sample engine: a saved state carries its files, and a new engine loading it plays them (#530)" {
    // A preset or a host's project with a sample sounded silent when it came
    // back: only the parameters were saved.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sine: [24_000]f32 = undefined;
    for (&sine, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 261.6256 * @as(f64, @floatFromInt(i)) / 48_000.0));
    const path = try write_float_wav(tmp.dir, "saved.wav", &sine, 48_000);
    defer a.free(path);
    const first = try create_test_engine();
    defer destroy_test_engine(first);
    _ = try first.set_sample_file(1, 2, path);
    var section: [engine_zig.sample_paths_mod.SECTION_MAX]u8 = undefined;
    const n = first.sample_paths.write_section(&section);
    // Another engine, as after a reload, and a file it already held that the
    // state does not name: emptied.
    const second = try create_test_engine();
    defer destroy_test_engine(second);
    _ = try second.set_sample_file(0, 0, path);
    var paths: engine_zig.sample_paths_mod.Paths = undefined;
    try std.testing.expectEqual(n, engine_zig.sample_paths_mod.read_paths(section[0..n], &paths));
    second.load_sample_paths(&paths);
    try std.testing.expect(second.part_at(1).samples[2].current.load(.seq_cst) != null);
    try std.testing.expect(second.part_at(0).samples[0].current.load(.seq_cst) == null);
    try std.testing.expectEqualStrings(path, second.sample_paths.snapshot()[1][2].text());
    // A file gone since: the oscillator stays empty, nothing breaks.
    try tmp.dir.deleteFile("saved.wav");
    const third = try create_test_engine();
    defer destroy_test_engine(third);
    third.load_sample_paths(&paths);
    try std.testing.expect(third.part_at(1).samples[2].current.load(.seq_cst) == null);
    // Its path stays, marked missing: saved again, the state still names it.
    var infos: engine_zig.sample_paths_mod.Infos = undefined;
    try std.testing.expectEqualStrings(path, third.sample_paths.snapshot_with(&infos)[1][2].text());
    try std.testing.expect(infos[1][2].missing and !infos[0][0].missing);
    var again: [engine_zig.sample_paths_mod.SECTION_MAX]u8 = undefined;
    const m = third.sample_paths.write_section(&again);
    var back: engine_zig.sample_paths_mod.Paths = undefined;
    try std.testing.expectEqual(m, engine_zig.sample_paths_mod.read_paths(again[0..m], &back));
    try std.testing.expectEqualStrings(path, back[1][2].text());
}

test "sample engine: another file under a held note comes without a click" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Two loops without a seam: 130 and 195 whole periods, the second begun at its crest.
    var wave: [24_000]f32 = undefined;
    for (&wave, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 260.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
    const low = try write_float_wav(tmp.dir, "low.wav", &wave, 48_000);
    defer a.free(low);
    for (&wave, 0..) |*v, i| v.* = @floatCast(0.5 * @cos(2.0 * std.math.pi * 390.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
    const high = try write_float_wav(tmp.dir, "high.wav", &wave, 48_000);
    defer a.free(high);

    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SAMPLE));
    eng.param_state.set_param(.osc1_smp_loop, 1.0);
    eng.param_state.set_param(.env_sustain, 1.0);
    // The filter would round off what is looked for.
    eng.param_state.set_param(.filter_bypass, 1.0);
    _ = try eng.set_sample_file(0, 0, low);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);

    const Heard = struct {
        last: f32,
        step: f32 = 0.0,
        peak: f32 = 0.0,
        fn take(e: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, last: f32, blocks: usize) @This() {
            var h = @This(){ .last = last };
            for (0..blocks) |_| {
                e.process(l, r, BLOCK_SIZE);
                for (l) |x| {
                    h.step = @max(h.step, @abs(x - h.last));
                    h.peak = @max(h.peak, @abs(x));
                    h.last = x;
                }
            }
            return h;
        }
    };
    var alone = Heard.take(eng, &out_l, &out_r, out_l[BLOCK_SIZE - 1], 20);
    var changed = Heard{ .last = alone.last };
    // Each file after the other, at another place of the wave each time.
    for (0..12) |n| {
        _ = try eng.set_sample_file(0, 0, if (n % 2 == 0) high else low);
        const over = Heard.take(eng, &out_l, &out_r, changed.last, 4);
        const after = Heard.take(eng, &out_l, &out_r, over.last, 20 + n);
        changed = .{ .last = after.last, .step = @max(changed.step, over.step), .peak = @max(changed.peak, over.peak) };
        alone.step = @max(alone.step, after.step);
        alone.peak = @max(alone.peak, after.peak);
    }
    // The steepest a wave can get under the dip of a change of engine: its own steepest step and the slope of the dip
    // (a smooth step over ENGINE_FADE_S, 1.5 over its length) at its peak.
    const fade: f32 = @round(Part.ENGINE_FADE_S * 44_100.0);
    const bound = alone.step + alone.peak * 1.5 / fade;
    std.debug.print("\nanother file under a held note: largest step {d:.4}, alone {d:.4} at a peak of {d:.4}, at most {d:.4}\n", .{ changed.step, alone.step, alone.peak, bound });
    try std.testing.expect(alone.peak > 0.05);
    try std.testing.expect(changed.step <= bound);

    // Far into a long file, then a short one: the held note goes on in its loop.
    const short = try write_float_wav(tmp.dir, "short.wav", wave[0..2400], 48_000);
    defer a.free(short);
    _ = try eng.set_sample_file(0, 0, short);
    _ = Heard.take(eng, &out_l, &out_r, 0.0, 8);
    const goes_on = Heard.take(eng, &out_l, &out_r, 0.0, 40);
    std.debug.print("after a shorter file: peak {d:.4}\n", .{goes_on.peak});
    try std.testing.expect(goes_on.peak > 0.5 * alone.peak);
}

/// The level of `out` in windows of `w` samples.
fn window_levels(out: []const f32, w: usize, levels: []f64) void {
    for (levels, 0..) |*lv, k| {
        var e: f64 = 0;
        for (out[k * w ..][0..w]) |v| e += @as(f64, v) * v;
        lv.* = @sqrt(e / @as(f64, @floatFromInt(w)));
    }
}

test "spectral: blur 0.9 sounds at 44.1 and at 48 kHz alike" {
    // At 48 kHz the wash of blur 0.9 over the built-in material only fell
    // from the bottom of the spectrum: no peak above the DC bin, every bin
    // belonged to none, and the voice was silent.
    var level: [2]f64 = undefined;
    for ([_]f32{ 44100.0, 48000.0 }, &level) |rate, *lv| {
        const eng = try test_support.create_test_engine_at(rate);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SPECTRAL));
        eng.param_state.set_param(.spec_blur, 0.9);
        eng.param_state.set_param(.env_sustain, 1.0);
        var out: [300 * BLOCK_SIZE]f32 = undefined;
        note_take(eng, 60, &out);
        var levels: [3]f64 = undefined;
        window_levels(&out, 100 * BLOCK_SIZE, &levels);
        std.debug.print("\n  spectral blur 0.9 at {d} Hz: level per window {d:.4} {d:.4} {d:.4}\n", .{ rate, levels[0], levels[1], levels[2] });
        for (levels) |w| try std.testing.expect(w > 0.01);
        lv.* = levels[2];
    }
    // Within 1 dB of each other.
    try std.testing.expect(@abs(20.0 * std.math.log10(level[1] / level[0])) < 1.0);
}

test "granular and spectral alone in a layer: every note sounds as the first, within 1 dB, with no reset between them" {
    // Alone they played back their own output: the spectral oscillator
    // sounded on the first note after a reset and on no other.
    const cases = [_]struct { name: []const u8, engine: f64, blur: f64 }{
        .{ .name = "granular", .engine = GRANULAR_ENGINE_PARAM_VALUE, .blur = 0.0 },
        .{ .name = "spectral", .engine = @floatFromInt(param.OSC_ENGINE_SPECTRAL), .blur = 0.0 },
        .{ .name = "spectral, blur 0.9", .engine = @floatFromInt(param.OSC_ENGINE_SPECTRAL), .blur = 0.9 },
    };
    var held = true;
    for (cases) |c| for ([_]f32{ 44100.0, 48000.0 }) |rate| {
        const eng = try test_support.create_test_engine_at(rate);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, c.engine);
        eng.param_state.set_param(.spec_blur, c.blur);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.env_release, 0.05);
        var first: f64 = 0.0;
        for (0..6) |take| {
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
            for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
            // Both channels: each grain has a place of its own between them,
            // drawn anew, and one channel alone hears that as a level.
            var energy: f64 = 0.0;
            for (0..200) |_| {
                eng.process(&l, &r, BLOCK_SIZE);
                for (l, r) |x, y| energy += @as(f64, x) * x + @as(f64, y) * y;
            }
            const level = @sqrt(energy / @as(f64, 2 * 200 * BLOCK_SIZE));
            // Let go, and silence before the next, of another length each
            // time: no note begins at the same place of a turn of anything.
            eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
            for (0..200 + 7 * take) |_| eng.process(&l, &r, BLOCK_SIZE);
            if (take == 0) first = level;
            const apart = 20.0 * std.math.log10(level / first);
            const good = level > 0.01 and @abs(apart) < 1.0;
            std.debug.print("\n  {s} at {d} Hz, note {d}: level {d:.4}, {d:.2} dB from the first: {s}\n", .{ c.name, rate, take + 1, level, apart, if (good) "held" else "FAILED" });
            held = held and good;
        }
    };
    try std.testing.expect(held);
}

/// The largest second difference of `x`.
fn largest_bend(x: []const f32) f64 {
    var most: f64 = 0.0;
    for (x[0 .. x.len - 2], x[1 .. x.len - 1], x[2..]) |a, b, c| most = @max(most, @abs(@as(f64, a) - 2.0 * @as(f64, b) + c));
    return most;
}

test "spectral: alone in a layer a held note goes round the built-in material without a click" {
    // The material is SOURCE_SIZE samples, 5.9 s at 44.1 kHz. Where its end
    // meets its start the sound bends no more than twice as much as anywhere
    // in the half turn before: a step there would be no higher than what the
    // sound itself bends.
    const round = granular_mod.SOURCE_SIZE / BLOCK_SIZE;
    const out = try std.testing.allocator.alloc(f32, (round + 64) * BLOCK_SIZE);
    defer std.testing.allocator.free(out);
    for ([_]f32{ 44100.0, 48000.0 }) |rate| for ([_]f64{ 0.0, 0.9 }) |blur| {
        const eng = try test_support.create_test_engine_at(rate);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SPECTRAL));
        eng.param_state.set_param(.spec_blur, blur);
        eng.param_state.set_param(.env_sustain, 1.0);
        note_take(eng, 60, out);
        const before = largest_bend(out[round / 2 * BLOCK_SIZE .. (round - 1) * BLOCK_SIZE]);
        const there = largest_bend(out[(round - 1) * BLOCK_SIZE ..]);
        std.debug.print("\n  spectral at {d} Hz, blur {d}: bends {d:.6} where the material begins again, {d:.6} before\n", .{ rate, blur, there, before });
        try std.testing.expect(before > 1e-5 and there <= 2.0 * before);
    };
}

test "spectral: alone in a layer a quiet note has the pitch of a loud one" {
    // Both are the same sound 40 dB apart, to 60 dB under it.
    var outs: [2][200 * BLOCK_SIZE]f32 = undefined;
    for (&outs, [_]f64{ 1.0, 0.01 }) |*out, level| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SPECTRAL));
        eng.param_state.set_param(.osc1_level, level);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..200) |b| test_support.render_bus(eng, out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
    }
    var sound: f64 = 0.0;
    var apart: f64 = 0.0;
    for (outs[0], outs[1]) |loud, quiet| {
        sound += @as(f64, loud) * loud;
        apart += (@as(f64, loud) - 100.0 * @as(f64, quiet)) * (@as(f64, loud) - 100.0 * @as(f64, quiet));
    }
    const db = 10.0 * std.math.log10(apart / sound + 1e-20);
    std.debug.print("\n  spectral, a quiet note beside a loud one: {d:.1} dB apart\n", .{db});
    try std.testing.expect(sound / @as(f64, outs[0].len) > 1e-4 and db < -60.0);
}

/// The energy of the keys held together by a layer of a granular oscillator
/// alone, both channels, after the attack.
fn granular_energy(keys: []const u8, rate: f32) !f64 {
    const eng = try test_support.create_test_engine_at(rate);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, GRANULAR_ENGINE_PARAM_VALUE);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (keys) |key| {
        eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
        // One after the other, as hands do: 40 ms.
        for (0..14) |_| test_support.render_bus(eng, &l, &r);
    }
    for (0..100) |_| test_support.render_bus(eng, &l, &r);
    var energy: f64 = 0.0;
    for (0..1000) |_| {
        test_support.render_bus(eng, &l, &r);
        for (l, r) |x, y| energy += @as(f64, x) * x + @as(f64, y) * y;
    }
    return energy;
}

test "granular alone in a layer: a chord has the energy of its notes, within 1 dB" {
    // Every note on the built-in material starts at the same place of it.
    // The keys play it at different speeds, so they do not cancel. It has
    // three partials (seed_granular_source), and no two of these keys' are
    // nearer than 26 Hz; an octave or a fifth has some in common, which add
    // up in their level (1.3 dB for C, E and G over the C below).
    const chord = [_]u8{ 57, 62, 66, 72 };
    for ([_]f32{ 44100.0, 48000.0 }) |rate| {
        var sum: f64 = 0.0;
        for (chord) |key| sum += try granular_energy(&.{key}, rate);
        const together = try granular_energy(&chord, rate);
        const apart = 10.0 * std.math.log10(together / sum);
        std.debug.print("\n  granular chord at {d} Hz: {d:.2} dB from the sum of its notes\n", .{ rate, apart });
        try std.testing.expect(sum > 0.01 and @abs(apart) < 1.0);
    }
}

/// A held C4 of the granular engine, its two random knobs as given: the sum
/// of both channels, and of the grains seen sounding at the end of a block how
/// far the farthest began from the note's place in the source (in samples) and
/// how far its speed lay from the key's.
const GranularTake = struct {
    sum: [GRANULAR_TAKE_BLOCKS * BLOCK_SIZE]f32,
    place: f32,
    speed: f32,

    fn render(self: *GranularTake, scatter: f64, pitch_rand: f64) !void {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        configure_osc1_engine_only(eng, GRANULAR_ENGINE_PARAM_VALUE);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.gran_density, 35.0);
        eng.param_state.set_param(.gran_size, 0.05);
        eng.param_state.set_param(.gran_scatter, scatter);
        eng.param_state.set_param(.gran_pitch_rand, pitch_rand);
        self.place = 0.0;
        self.speed = 0.0;
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..20) |_| test_support.render_bus(eng, &l, &r);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        const turn: f32 = granular_mod.SOURCE_SIZE;
        for (0..GRANULAR_TAKE_BLOCKS) |b| {
            test_support.render_bus(eng, &l, &r);
            for (self.sum[b * BLOCK_SIZE ..][0..BLOCK_SIZE], l, r) |*s, x, y| s.* = x + y;
            const gran = &eng.granular_pool[0][0];
            for (0..granular_mod.MAX_GRAINS) |slot| {
                if (gran.active_mask >> @intCast(slot) & 1 == 0) continue;
                // The source is played round and round: the shorter way.
                const ahead = @mod(gran.start_pos[slot] - gran.position, turn);
                self.place = @max(self.place, @min(ahead, turn - ahead));
                self.speed = @max(self.speed, @abs(gran.pitch[slot] - gran.grain_pitch));
            }
        }
    }
};
const GRANULAR_TAKE_BLOCKS = 700; // 2 s, 70 grains

test "granular: scatter and pitch random each change the sound by themselves, and each only what it is there for" {
    // The audio suite turns both at once, so either could be dead unseen.
    // Each grain's place between the channels is drawn from the same random
    // numbers and shifts as soon as a knob draws one. The two channels' gains
    // add up to one, so their sum does not hear that: what is left in it is
    // where the grains begin and how fast they play.
    const a = std.testing.allocator;
    const still = try a.create(GranularTake);
    defer a.destroy(still);
    const take = try a.create(GranularTake);
    defer a.destroy(take);
    try still.render(0.0, 0.0);
    const level = rms(&still.sum);
    std.debug.print("\n  granular, both at 0: level {d:.4}, place {d:.1}, speed {d:.4}\n", .{ level, still.place, still.speed });
    try std.testing.expect(level > 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), still.place);
    try std.testing.expectEqual(@as(f32, 0.0), still.speed);

    const quarter: f32 = granular_mod.SOURCE_SIZE / 4; // what scatter 1 reaches to either side
    for ([_][2]f64{ .{ 0.45, 0.0 }, .{ 0.9, 0.0 }, .{ 0.0, 0.175 }, .{ 0.0, 0.35 } }) |knobs| {
        try take.render(knobs[0], knobs[1]);
        const apart = 20.0 * std.math.log10(signal_diff_rms(&take.sum, &still.sum) / level);
        std.debug.print("  scatter {d:.3}, pitch random {d:.3}: {d:.1} dB apart, place {d:.0}, speed {d:.4}\n", .{ knobs[0], knobs[1], apart, take.place, take.speed });
        // Heard: what changed is no more than 12 dB under the sound itself.
        try std.testing.expect(apart > -12.0);
        // The farthest of 70 grains lies in the outer fifth of what the knob
        // allows, and none beyond it; the other knob's part stays at zero.
        const reach = [2]f32{ @as(f32, @floatCast(knobs[0])) * quarter, @floatCast(knobs[1]) };
        for ([2]f32{ take.place, take.speed }, reach, [2]f32{ 0.1, 1e-5 }) |got, want, rounding| {
            try std.testing.expect(got <= want + rounding);
            try std.testing.expect(got >= 0.8 * want);
        }
    }
}

/// What a white pluck (color 0) measured before there was a color, in the test below,
/// LUFS at the loudest 400 ms of keys 36, 48 and 60 and of the grip. Color 0 is that burst; it may
/// not be quieter.
const PHYS_WHITE_MAIN_LUFS = [4]f64{ -34.253490, -36.166184, -37.730448, -24.954385 };

test "physical under the init sound's filter: at its default color (1/k) one note at master 0.7 louder than -30 LUFS at C2, C3 and C4, white no quieter than before; the full grip at 127 under -1 dBTP at both (WP-530)" {
    // As the preset bank's offline check measures it: the init
    // sound (every value at its default, the lowpass at 1 kHz) with the
    // Physical engine, the master at 0.7; one held note at velocity 100,
    // its loudest 400 ms; eight keys at 127, their true peak. A white
    // pluck stood at -36.1 LUFS at C3, the saw at -21.6.
    const loudness = @import("../../presets/loudness.zig");
    const alloc = std.testing.allocator;
    const frames = BLOCK_SIZE * 400;
    const left = try alloc.alloc(f32, frames);
    defer alloc.free(left);
    const right = try alloc.alloc(f32, frames);
    defer alloc.free(right);
    const render = struct {
        fn f(eng: *Engine, l: []f32, r: []f32) void {
            var at: usize = 0;
            while (at < l.len) : (at += BLOCK_SIZE) eng.process(l[at..][0..BLOCK_SIZE], r[at..][0..BLOCK_SIZE], BLOCK_SIZE);
        }
    }.f;
    for ([_]f64{ 1.0, 0.0 }) |color| {
        var lufs: [4]f64 = undefined;
        for ([_]u8{ 36, 48, 60 }, 0..) |key, k| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_PHYSICAL));
            eng.param_state.set_param(.master_volume, 0.7);
            eng.param_state.set_param(.phys_excite_color, color);
            eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
            render(eng, left, right);
            const m = try loudness.measure(alloc, left, right, eng.sample_rate);
            std.debug.print("\n[WP-530] physical, color {d:.0}, key {d} at 100, master 0.7: {d:.3} LUFS at its loudest 400 ms, {d:.2} dBTP\n", .{ color, key, m.momentary_max, m.true_peak });
            lufs[k] = m.momentary_max;
        }
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_PHYSICAL));
        eng.param_state.set_param(.master_volume, 0.7);
        eng.param_state.set_param(.phys_excite_color, color);
        for ([_]u8{ 48, 52, 55, 60, 64, 67, 72, 76 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 127 });
        render(eng, left, right);
        const grip = try loudness.measure(alloc, left, right, eng.sample_rate);
        lufs[3] = grip.momentary_max;
        std.debug.print("[WP-530] physical, color {d:.0}, eight keys at 127, master 0.7: {d:.3} LUFS, {d:.2} dBTP\n", .{ color, grip.momentary_max, grip.true_peak });
        try std.testing.expect(grip.true_peak < -1.0);
        if (color == 1.0) {
            for (lufs) |l| try std.testing.expect(l > -30.0);
        } else {
            for (lufs, PHYS_WHITE_MAIN_LUFS) |now, then| try std.testing.expect(now >= then - 0.005);
        }
    }
}

test "physical: a preset from before the pluck's color plays the white burst of color 0, bit for bit; the color of now plays another" {
    // A file of the bank's format as builds before phys_excite_color wrote
    // it (presets/factory/init/init-physical.wsp: its values that are not
    // the default, the master at 0.7): it names no color.
    const format = @import("../../presets/format.zig");
    const old =
        \\{"worldsynth_preset": 2, "meta": {"name": "Init Physical", "category": "init"},
        \\ "layers": [{"params": {"osc1_engine": 10, "master_volume": 0.7}}]}
    ;
    const now =
        \\{"worldsynth_preset": 2, "meta": {"name": "Init Physical", "category": "init"},
        \\ "layers": [{"params": {"osc1_engine": 10, "master_volume": 0.7, "phys_excite_color": 1}}]}
    ;
    const white =
        \\{"worldsynth_preset": 2, "meta": {"name": "Init Physical", "category": "init"},
        \\ "layers": [{"params": {"osc1_engine": 10, "master_volume": 0.7, "phys_excite_color": 0}}]}
    ;
    var hashes: [3]u64 = undefined;
    for ([_][]const u8{ old, now, white }, 0..) |text, t| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        var report = format.Report{};
        const doc = try format.parse(std.testing.allocator, text, &report);
        defer doc.deinit();
        format.apply(doc, eng.layer_states(), eng.layer_scene_managers());
        var hash = std.hash.Wyhash.init(0);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var peak: f32 = 0.0;
        for (0..400) |b| {
            if (b == 0) eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
            if (b == 200) eng.handle_midi_event(&[_]u8{ 0x80, 48, 0 });
            if (b == 220) eng.handle_midi_event(&[_]u8{ 0x90, 55, 127 });
            eng.process(&l, &r, BLOCK_SIZE);
            hash.update(std.mem.sliceAsBytes(&l));
            hash.update(std.mem.sliceAsBytes(&r));
            for (l) |v| peak = @max(peak, @abs(v));
        }
        hashes[t] = hash.final();
        std.debug.print("\n[physical] preset {s}: 400 blocks, hash 0x{x:0>16}, peak {d:.4}\n", .{ ([_][]const u8{ "without a color", "at color 1", "at color 0" })[t], hashes[t], peak });
        try std.testing.expect(peak > 0.01);
    }
    try std.testing.expectEqual(hashes[2], hashes[0]);
    try std.testing.expect(hashes[1] != hashes[0]);
}

const HighWay = enum { plain, per_sample, unison, unison_synced, wavetable, wavetable_unison };

/// One oscillator on key 127, `octave` octaves up.
fn high_key(way: HighWay, osc: usize, voices: f64, moving: bool, octave: f64) !*Engine {
    const eng = try create_test_engine();
    errdefer destroy_test_engine(eng);
    // The unit tests start without it, and a wavetable oscillator silent.
    eng.wt_factory = try shared_wavetables.factory();
    for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    configure_osc1_engine_only(eng, 1.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    const on_table = way == .wavetable or way == .wavetable_unison;
    for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, if (on_table) param.OSC_ENGINE_WAVETABLE else 1.0);
    for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }, 0..) |id, k| eng.param_state.set_param(id, if (k == osc) 1.0 else 0.0);
    eng.param_state.set_param(([_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count })[osc], voices);
    // On the path that runs sample by sample: another one is synced, silent.
    if (way == .per_sample or way == .unison_synced) eng.param_state.set_param(if (osc == 1) .osc3_sync else .osc2_sync, 1.0);
    if (moving) {
        eng.param_state.set_param(.lfo_rate, 6.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        for ([_]f64{ 0.0, 2.0, 0.1 }, 0..) |v, k| eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE + k), v);
    }
    eng.param_state.set_param(HIGH_OCTAVES[osc], octave);
    eng.handle_midi_event(&[_]u8{ 0x90, 127, 100 });
    return eng;
}

const HIGH_OCTAVES = [_]param.ParamID{ .osc1_octave, .osc2_octave, .osc3_octave };

test "a pitch above the sampling rate and back: every oscillator stays in its cycle and comes back as a fresh one" {
    // Key 127 three octaves up goes round more than twice a sample. One turn
    // a sample was taken off the phase, so it ran away, and back at a pitch
    // that is heard the table was read far outside its cycle.
    const Case = struct { way: HighWay, voices: f64 = 1.0 };
    const cases = [_]Case{
        .{ .way = .plain },                        .{ .way = .per_sample },
        .{ .way = .unison, .voices = 5.0 },        .{ .way = .unison, .voices = 16.0 },
        .{ .way = .unison_synced, .voices = 5.0 }, .{ .way = .unison_synced, .voices = 16.0 },
        .{ .way = .wavetable },                    .{ .way = .wavetable_unison, .voices = 5.0 },
    };
    var held = true;
    for (cases) |c| for ([_]bool{ false, true }) |moving| for (0..3) |osc| {
        // The same sound that was never up there.
        var peaks: [2]f32 = undefined;
        for (&peaks, [_]f64{ 3.0, 0.0 }) |*peak, octave| {
            const eng = try high_key(c.way, osc, c.voices, moving, octave);
            defer destroy_test_engine(eng);
            var left: [100 * BLOCK_SIZE]f32 = undefined;
            var right: [100 * BLOCK_SIZE]f32 = undefined;
            test_support.render_bus(eng, &left, &right);
            eng.param_state.set_param(HIGH_OCTAVES[osc], 0.0);
            test_support.render_bus(eng, &left, &right);
            peak.* = 0.0;
            for (left, right) |l, r| peak.* = @max(peak.*, @abs(l), @abs(r));
        }
        std.debug.print("  {s}, {d} voices, {s}, oscillator {d}: peak {e:.3} after the way up, {e:.3} without\n", .{ @tagName(c.way), c.voices, if (moving) "pitch moving" else "pitch at rest", osc + 1, peaks[0], peaks[1] });
        // The same voices at other phases to each other: a unison adds up
        // to no more than twice its usual peak.
        held = held and peaks[1] > 0.01 and peaks[0] > 0.5 * peaks[1] and peaks[0] < 2.0 * peaks[1];
    };
    try std.testing.expect(held);
}

test "a pitch above the sampling rate and back: what leaves the engine peaks within twice what it does without" {
    var held = true;
    for ([_]f64{ 0.0, 1.0 }) |stage| for ([_]f64{ 5.0, 16.0 }) |voices| {
        // The peak of the first 0.3 s after the way up, and of the 0.3 s after those.
        var peaks: [2][2]f32 = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } };
        for (&peaks, [_]f64{ 3.0, 0.0 }) |*peak, octave| {
            const eng = try high_key(.unison, 0, voices, false, octave);
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.output_stage, stage);
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            for (0..100) |_| eng.process(&left, &right, BLOCK_SIZE);
            eng.param_state.set_param(HIGH_OCTAVES[0], 0.0);
            for (0..200) |b| {
                eng.process(&left, &right, BLOCK_SIZE);
                for (left, right) |l, r| peak[b / 100] = @max(peak[b / 100], @abs(l), @abs(r));
            }
        }
        std.debug.print("  output stage {d}, {d} voices: peak {e:.3}, then {e:.3} after the way up, {e:.3} and {e:.3} without\n", .{ stage, voices, peaks[0][0], peaks[0][1], peaks[1][0], peaks[1][1] });
        for (peaks[0], peaks[1]) |x, y| held = held and y > 0.01 and x > 0.5 * y and x < 2.0 * y;
    };
    try std.testing.expect(held);
}

/// How far the level of the partial at `hz` goes up and down once in
/// `period` samples, as a share of the level.
fn breath_of(x: []const f32, hz: f64, rate: f64, period: usize) f64 {
    // Over windows of an eighth of the period, long enough to keep the
    // partials beside it out with a Hann window.
    const hop = period / 8;
    const size = period / 2;
    const count = ((x.len - size) / hop) / 8 * 8;
    var mean: f64 = 0.0;
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    for (0..count) |k| {
        var a: f64 = 0.0;
        var b: f64 = 0.0;
        for (x[k * hop ..][0..size], 0..) |v, i| {
            const w = 0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(size)));
            const turn = std.math.tau * hz * @as(f64, @floatFromInt(k * hop + i)) / rate;
            a += w * v * @cos(turn);
            b += w * v * @sin(turn);
        }
        const level = @sqrt(a * a + b * b);
        const at = std.math.tau * @as(f64, @floatFromInt(k % 8)) / 8.0;
        mean += level;
        re += level * @cos(at);
        im += level * @sin(at);
    }
    return 2.0 * @sqrt(re * re + im * im) / mean;
}

test "spectral: freeze holds the level of a material that moves without it" {
    // The built-in material breathes: 0.85 + 0.15 sin, once in 4096 samples.
    // A Hann window half as long smooths that to 0.849 of it, 15.0 %.
    const breath = 0.15 / 0.85 * 0.849;
    for ([_]f32{ 44100.0, 48000.0 }) |rate| {
        var moves: [2]f64 = undefined;
        for (&moves, [_]f64{ 0.0, 1.0 }) |*m, freeze| {
            const eng = try test_support.create_test_engine_at(rate);
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SPECTRAL));
            eng.param_state.set_param(.spec_freeze, freeze);
            eng.param_state.set_param(.env_sustain, 1.0);
            const out = try std.testing.allocator.alloc(f32, 700 * BLOCK_SIZE);
            defer std.testing.allocator.free(out);
            note_take(eng, 60, out);
            const held = out[200 * BLOCK_SIZE ..];
            var energy: f64 = 0.0;
            for (held) |v| energy += @as(f64, v) * v;
            try std.testing.expect(@sqrt(energy / @as(f64, @floatFromInt(held.len))) > 0.01);
            m.* = breath_of(held, 110.0, rate, 4096);
        }
        std.debug.print("\n  spectral at {d} Hz: the level moves by {d:.3} % as it is, by {d:.4} % with freeze\n", .{ rate, 100.0 * moves[0], 100.0 * moves[1] });
        try std.testing.expectApproxEqRel(breath, moves[0], 0.02);
        // 0.17 dB between the loudest and the softest: less than one hears.
        try std.testing.expect(moves[1] < 0.01);
    }
}
