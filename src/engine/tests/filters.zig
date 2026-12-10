//! The engine's tests: the filters, their routing, drive and changes.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const filter = @import("../../dsp/filter.zig");
const std = @import("std");
const voice = @import("../../dsp/voice.zig");
const filter_track = @import("../../dsp/filter_track.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const FilterDrive = engine_zig.FilterDrive;
const run_stepless_filter = engine_zig.run_stepless_filter;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const generate_blocks = test_support.generate_blocks;
const render_test_note = test_support.render_test_note;
const rms_db = test_support.rms_db;
const signal_diff_rms = test_support.signal_diff_rms;

/// White noise through the comb filter at `cutoff`, eight blocks of a held note.
fn render_comb_noise(cutoff: f64, morph: f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 4.0); // noise
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_type, 2.0); // comb
    eng.param_state.set_param(.filter_cutoff, cutoff);
    eng.param_state.set_param(.filter_resonance, 0.7);
    eng.param_state.set_param(.filter_morph, morph);
    // The cutoff glides to its new value (48 ms time constant): let it arrive.
    var silence_l: [BLOCK_SIZE]f32 = undefined;
    var silence_r: [BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| eng.process(&silence_l, &silence_r, BLOCK_SIZE);
    render_test_note(eng, out.len, out);
}

test "filter bypass: no filter parameter reaches the output" {
    // Two engines with the filters bypassed and as different a filter as
    // they can have: what they play is the same to the last bit. A third
    // one with the first filter in the signal plays something else.
    const a = try create_test_engine();
    defer destroy_test_engine(a);
    const b = try create_test_engine();
    defer destroy_test_engine(b);
    const filtered = try create_test_engine();
    defer destroy_test_engine(filtered);
    for ([_]*Engine{ a, filtered }) |eng| {
        eng.param_state.set_param(.filter_type, 0.0); // SVF low pass
        eng.param_state.set_param(.filter_cutoff, 300.0);
        eng.param_state.set_param(.filter_resonance, 0.8);
    }
    b.param_state.set_param(.filter_type, 2.0); // comb
    b.param_state.set_param(.filter_cutoff, 5000.0);
    b.param_state.set_param(.filter_resonance, 0.5);
    b.param_state.set_param(.filter_drive, 0.7);
    b.param_state.set_param(.filter2_type, 2.0);
    b.param_state.set_param(.filter_keytrack, 1.0);
    a.param_state.set_param(.filter_bypass, 1.0);
    b.param_state.set_param(.filter_bypass, 1.0);

    var out_l: [3][BLOCK_SIZE]f32 = undefined;
    var out_r: [3][BLOCK_SIZE]f32 = undefined;
    const engines = [_]*Engine{ a, b, filtered };
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
    var difference: f64 = 0.0;
    var energy: f64 = 0.0;
    for (0..60) |block| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        // The switch has faded after 8 ms; from then on nothing of a filter is left.
        if (block < 4) continue;
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0], out_l[2]) |plain, lowpassed| {
            difference += @as(f64, plain - lowpassed) * (plain - lowpassed);
            energy += @as(f64, plain) * plain;
        }
    }
    try std.testing.expectEqual(@as(f32, 0.0), a.part_at(0).filter_mix);
    try std.testing.expect(energy > 1.0);
    try std.testing.expect(difference > 0.1 * energy);
}

/// The power of `x` at `freq` (Goertzel).
fn tone_power(x: []const f32, freq: f64, sr: f64) f64 {
    const w = 2.0 * std.math.pi * freq / sr;
    const c = 2.0 * @cos(w);
    var s1: f64 = 0.0;
    var s2: f64 = 0.0;
    for (x) |v| {
        const s0 = @as(f64, v) + c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - c * s1 * s2;
}

test "filter drive: at rest it is not there, at full scale it stays at full scale, and a saw keeps its level" {
    const rest = FilterDrive.at(0.0, .svf);
    try std.testing.expectEqual(@as(f32, 1.0), rest.gain);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rest.back, 1e-6);
    try std.testing.expectEqual(@as(f32, 0.37), FilterDrive.into(0.37, 1.0));

    const drives = [_]f32{ 0.02, 0.25, 0.5, 0.75, 1.0 };
    for (drives) |drive| {
        const d = FilterDrive.at(drive, .svf);
        // Full scale stays full scale, and nothing goes beyond it.
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), FilterDrive.into(1.0, d.gain), 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), FilterDrive.into(-1.0, d.gain), 1e-5);
        // Near zero the slope is the gain: what is quiet goes in that much hotter.
        try std.testing.expectApproxEqRel(d.gain, FilterDrive.into(1e-4, d.gain) / 1e-4, 1e-3);
        // A saw (every value from -1 to 1 as often as any other) and a
        // sine come out of the clip and the gain back with the level they
        // had, the saw as much above as the sine below, and neither by
        // more than 0.75 dB.
        var saw: f64 = 0.0;
        var sine: f64 = 0.0;
        const n = 20000;
        for (0..n) |i| {
            const t = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, n);
            const ys = FilterDrive.into(-1.0 + 2.0 * t, d.gain) * d.back;
            saw += @as(f64, ys) * ys;
            const yq = FilterDrive.into(@sin(2.0 * std.math.pi * t), d.gain) * d.back;
            sine += @as(f64, yq) * yq;
        }
        const saw_db = 10.0 * @log10((saw / n) / (1.0 / 3.0));
        const sine_db = 10.0 * @log10((sine / n) / 0.5);
        try std.testing.expect(saw_db >= -0.01 and saw_db < 0.75);
        try std.testing.expectApproxEqAbs(saw_db, -sine_db, 0.01);
    }
    // 18 dB at the top of the control.
    try std.testing.expectApproxEqRel(@as(f32, 8.0), FilterDrive.at(1.0, .svf).gain, 1e-5);
    // A type with a saturation of its own gets back what that takes on top.
    try std.testing.expectApproxEqRel(@as(f32, 1.91), 20.0 * @log10(FilterDrive.at(1.0, .k35).back / FilterDrive.at(1.0, .svf).back), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), FilterDrive.at(0.0, .k35).back, 1e-6);
}

test "filter: diode, K35 and Sallen-Key follow the cutoff within the block and track the key (#529)" {
    // A saw under a cutoff that rises from 200 Hz to 8 kHz within the block:
    // followed sample by sample the first quarter is darker than under the
    // value at the end of the block, as the filters had it.
    var saw: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0;
    for (&saw) |*x| {
        x.* = 2.0 * phase - 1.0;
        phase += 220.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var sweep: [BLOCK_SIZE]f32 = undefined;
    for (&sweep, 0..) |*c, i| c.* = 200.0 * std.math.pow(f32, 40.0, @as(f32, @floatFromInt(i)) / (BLOCK_SIZE - 1));
    const reso = [_]f32{0.3} ** BLOCK_SIZE;
    for ([_]voice.FilterAlgorithm{ .diode, .k35, .sallen_key }) |algo| {
        var moving_out: [BLOCK_SIZE]f32 = undefined;
        var block_out: [BLOCK_SIZE]f32 = undefined;
        var state_a = [_]f64{0} ** 16;
        var state_b = [_]f64{0} ** 16;
        run_stepless_filter(algo, &saw, &moving_out, &state_a, &sweep, &reso, 1.0, true, 48000.0);
        run_stepless_filter(algo, &saw, &block_out, &state_b, &sweep, &reso, 1.0, false, 48000.0);
        var e_moving: f64 = 0;
        var e_block: f64 = 0;
        for (moving_out[1..32], moving_out[0..31], block_out[1..32], block_out[0..31]) |m, m0, b, b0| {
            e_moving += (m - m0) * (m - m0); // the highs: the change from sample to sample
            e_block += (b - b0) * (b - b0);
        }
        // An octave of key tracking lifts the cutoff an octave.
        var tracked: [BLOCK_SIZE]f32 = undefined;
        var state_c = [_]f64{0} ** 16;
        const low = [_]f32{400.0} ** BLOCK_SIZE;
        run_stepless_filter(algo, &saw, &tracked, &state_c, &low, &reso, 2.0, false, 48000.0);
        var state_d = [_]f64{0} ** 16;
        const high = [_]f32{800.0} ** BLOCK_SIZE;
        run_stepless_filter(algo, &saw, &block_out, &state_d, &high, &reso, 1.0, false, 48000.0);
        std.debug.print("\n    [#529] {s}: highs in the first quarter, followed {e:.2}, end of block {e:.2}\n", .{ @tagName(algo), e_moving, e_block });
        try std.testing.expect(e_moving < 0.5 * e_block);
        try std.testing.expectEqualSlices(f32, &block_out, &tracked);
    }
}

test "filter 2: serial, parallel and split as the routing says, its drive works, its cutoff glides (#529)" {
    // One saw at 220 Hz (a mono voice): filter 1 low pass at 500 Hz keeps the
    // fundamental, filter 2 high pass at 1 kHz keeps the eighth overtone
    // (1760 Hz). In series both go; beside each other both stay; in split
    // the left has the low, the right the high.
    const Got = struct { l_low: f64, l_high: f64, r_low: f64, r_high: f64 };
    var got: [3]Got = undefined;
    for (0..3) |routing| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.filter_cutoff, 500.0);
        eng.param_state.set_param(.filter_resonance, 0.0);
        eng.param_state.set_param(.filter2_type, 2.0); // HP
        eng.param_state.set_param(.filter2_cutoff, 1000.0);
        eng.param_state.set_param(.filter2_resonance, 0.0);
        eng.param_state.set_param(.filter_routing, @floatFromInt(routing));
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 }); // A3, 220 Hz
        var left: [24 * BLOCK_SIZE]f32 = undefined;
        var right: [24 * BLOCK_SIZE]f32 = undefined;
        for (0..24) |b| eng.process(left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        const sr: f64 = eng.sample_rate;
        const l = left[8 * BLOCK_SIZE ..];
        const r = right[8 * BLOCK_SIZE ..];
        got[routing] = .{ .l_low = tone_power(l, 220.0, sr), .l_high = tone_power(l, 1760.0, sr), .r_low = tone_power(r, 220.0, sr), .r_high = tone_power(r, 1760.0, sr) };
        const g = got[routing];
        std.debug.print("\n    [#529] filter 2 routing {d}: left 220/1760 Hz {e:.2}/{e:.2}, right {e:.2}/{e:.2}\n", .{ routing, g.l_low, g.l_high, g.r_low, g.r_high });
    }
    const serial = got[0];
    const parallel = got[1];
    const split = got[2];
    try std.testing.expect(parallel.l_low > 10.0 * serial.l_low);
    try std.testing.expect(parallel.l_high > 10.0 * serial.l_high);
    try std.testing.expect(split.l_low > 100.0 * split.l_high);
    try std.testing.expect(split.r_high > 3.0 * split.r_low);

    // Drive of filter 2 changes the sound; a new cutoff glides within the block.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.filter_cutoff, 20000.0);
    eng.param_state.set_param(.filter2_type, 1.0); // LP
    eng.param_state.set_param(.filter2_cutoff, 3000.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var clean_l: [8 * BLOCK_SIZE]f32 = undefined;
    var clean_r: [8 * BLOCK_SIZE]f32 = undefined;
    for (0..8) |b| eng.process(clean_l[b * BLOCK_SIZE ..][0..BLOCK_SIZE], clean_r[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
    eng.param_state.set_param(.filter2_drive, 1.0);
    eng.param_state.set_param(.filter2_cutoff, 300.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const pb = &eng.part_at(0).part_block;
    const g_first = pb.f2_coeffs_buf[0].g;
    const g_last = pb.f2_coeffs_buf[BLOCK_SIZE - 1].g;
    std.debug.print("\n    [#529] filter 2 cutoff 3000 -> 300 Hz: g {d:.4} at the first sample, {d:.4} at the last; drive {d:.3} -> {d:.3}\n", .{ g_first, g_last, pb.f2_drive_buf[0], pb.f2_drive_buf[BLOCK_SIZE - 1] });
    try std.testing.expect(g_first > g_last); // falling sample by sample
    try std.testing.expect(g_last > filter.make_coeffs(300.0, 0.0, eng.sample_rate).g); // not there yet: it glides
    try std.testing.expect(pb.f2_drive_buf[BLOCK_SIZE - 1] > pb.f2_drive_buf[0]);
}

test "filter: the right of a stereo voice goes through its own filter, for the comb, formant, phaser, diode, K35 and Sallen-Key (#529)" {
    // Oscillator 1 at 220 Hz all left, oscillator 2 an octave up all right:
    // the right must hold 440 Hz. These six copied the left to the right,
    // and the right held 220 Hz.
    const types = [_]struct { value: f64, name: []const u8 }{
        .{ .value = 2.0, .name = "comb" },
        .{ .value = 3.0, .name = "formant" },
        .{ .value = 4.0, .name = "phaser" },
        .{ .value = 5.0, .name = "diode" },
        .{ .value = 6.0, .name = "K35" },
        .{ .value = 7.0, .name = "Sallen-Key" },
    };
    for (types) |t| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0); // sine
        eng.param_state.set_param(.osc1_level, 0.5);
        eng.param_state.set_param(.osc1_pan, -1.0);
        eng.param_state.set_param(.osc2_engine, 0.0);
        eng.param_state.set_param(.osc2_level, 0.5);
        eng.param_state.set_param(.osc2_pan, 1.0);
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.filter_type, t.value);
        eng.param_state.set_param(.filter_cutoff, 3000.0);
        eng.param_state.set_param(.filter_resonance, 0.2);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 }); // A3, 220 Hz
        var left: [16 * BLOCK_SIZE]f32 = undefined;
        var right: [16 * BLOCK_SIZE]f32 = undefined;
        for (0..16) |b| eng.process(left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        const sr: f64 = eng.sample_rate;
        const l = left[4 * BLOCK_SIZE ..];
        const r = right[4 * BLOCK_SIZE ..];
        const l_low = tone_power(l, 220.0, sr);
        const l_high = tone_power(l, 440.0, sr);
        const r_low = tone_power(r, 220.0, sr);
        const r_high = tone_power(r, 440.0, sr);
        std.debug.print("\n[#529] {s}: left 220/440 Hz {e:.2}/{e:.2}, right {e:.2}/{e:.2}\n", .{ t.name, l_low, l_high, r_low, r_high });
        try std.testing.expect(l_low > 10.0 * l_high);
        try std.testing.expect(r_high > 10.0 * r_low);
    }
}

test "filter bypass: switching it makes no step" {
    // A sine through a low pass far below it: filtered and unfiltered differ
    // by 20 dB and in phase, so a hard switch would jump by a good part of
    // the amplitude. The steepest step of the sine itself is the yardstick.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.filter_cutoff, 150.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 81, 110 }); // 880 Hz

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var previous: f32 = 0.0;
    var steepest_plain: f32 = 0.0;
    var steepest_switching: f32 = 0.0;
    var loudest_plain: f32 = 0.0;
    var loudest_filtered: f32 = 0.0;
    for (0..200) |block| {
        if (block == 40) eng.param_state.set_param(.filter_bypass, 1.0);
        if (block == 120) eng.param_state.set_param(.filter_bypass, 0.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const step = @abs(value - previous);
            previous = value;
            if (block >= 30 and block < 40) loudest_filtered = @max(loudest_filtered, @abs(value));
            if (block >= 60 and block < 120) {
                steepest_plain = @max(steepest_plain, step);
                loudest_plain = @max(loudest_plain, @abs(value));
            }
            if ((block >= 40 and block < 46) or (block >= 120 and block < 126)) steepest_switching = @max(steepest_switching, step);
        }
    }
    std.debug.print("\n[WP-191] filter bypass on a sine: peak {d:.3} filtered, {d:.3} plain; steepest step {d:.4} while switching, {d:.4} of the plain sine\n", .{ loudest_filtered, loudest_plain, steepest_switching, steepest_plain });
    try std.testing.expect(loudest_plain > 5.0 * loudest_filtered);
    try std.testing.expect(steepest_switching <= steepest_plain * 1.05);
    try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).filter_mix);
}

test "filter bypass: switched at rest, the next note starts without a fade" {
    const settled = try create_test_engine();
    defer destroy_test_engine(settled);
    const switched = try create_test_engine();
    defer destroy_test_engine(switched);
    settled.param_state.set_param(.filter_bypass, 1.0);
    const engines = [_]*Engine{ settled, switched };
    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 50, 100 });
    for (0..400) |block| {
        if (block == 30) for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x80, 50, 0 });
        if (block == 300) switched.param_state.set_param(.filter_bypass, 1.0);
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
    }
    try std.testing.expect(switched.last_block_idle);
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var energy: f64 = 0.0;
    for (0..20) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0]) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(energy > 1.0);
}

test "comb filter: morph sets the damping of the loop" {
    // The filter suite sets the damping with morph (14-CombChar). The engine
    // read it from drive, so the two recordings of that test were identical.
    // What the damping does to the sound is measured in comb_filter.zig.
    var metallic: [BLOCK_SIZE * 8]f32 = undefined;
    var damped: [BLOCK_SIZE * 8]f32 = undefined;
    try render_comb_noise(440.0, 0.2, &metallic);
    try render_comb_noise(440.0, 0.8, &damped);
    const diff = signal_diff_rms(&metallic, &damped);
    std.debug.print("\n[WP-032] comb in the engine, rms difference between morph 0.2 and 0.8: {d:.4}\n", .{diff});
    try std.testing.expect(diff > 0.01);
}

test "comb filter: the cutoff is not rounded to whole samples" {
    // 48000 / 3100 and 48000 / 3200 both gave a delay of 15 samples: the two
    // settings were the same filter.
    var at_3100: [BLOCK_SIZE * 8]f32 = undefined;
    var at_3200: [BLOCK_SIZE * 8]f32 = undefined;
    try render_comb_noise(3100.0, 0.0, &at_3100);
    try render_comb_noise(3200.0, 0.0, &at_3200);
    try std.testing.expect(signal_diff_rms(&at_3100, &at_3200) > 0.001);
}

test "static filter parameters give the same output as per-sample parameters" {
    // SVF and ladder, with a settled and with a moving cutoff.
    inline for (.{ 0.0, 1.0 }) |filter_type| {
        const fast = try create_test_engine();
        defer destroy_test_engine(fast);
        const reference = try create_test_engine();
        defer destroy_test_engine(reference);
        reference.force_per_sample_filter_params = true;

        for ([_]*Engine{ fast, reference }) |eng| {
            eng.param_state.set_param(.osc1_engine, 1.0);
            eng.param_state.set_param(.filter_type, filter_type);
            eng.param_state.set_param(.filter_cutoff, 1800.0);
            eng.param_state.set_param(.filter_resonance, 0.4);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
        }
        var fast_l: [BLOCK_SIZE]f32 = undefined;
        var fast_r: [BLOCK_SIZE]f32 = undefined;
        var ref_l: [BLOCK_SIZE]f32 = undefined;
        var ref_r: [BLOCK_SIZE]f32 = undefined;
        var static_blocks: usize = 0;
        for (0..400) |block| {
            if (block == 250) {
                // Move the cutoff: the smoother leaves its fixed point.
                fast.param_state.set_param(.filter_cutoff, 5200.0);
                reference.param_state.set_param(.filter_cutoff, 5200.0);
            }
            if (fast.part_at(0).cutoff_smoother.is_settled()) static_blocks += 1;
            fast.process(&fast_l, &fast_r, BLOCK_SIZE);
            reference.process(&ref_l, &ref_r, BLOCK_SIZE);
            for (0..BLOCK_SIZE) |i| {
                try std.testing.expectEqual(ref_l[i], fast_l[i]);
                try std.testing.expectEqual(ref_r[i], fast_r[i]);
            }
        }
        // Both paths were exercised.
        try std.testing.expect(static_blocks > 100 and static_blocks < 400);
    }
}

/// The largest fourth difference of a signal: a jump of height d shows as up
/// to 6 d, a tone at 3 kHz as about 2 % of its amplitude.
fn largest_fourth_difference(x: []const f32) f32 {
    var worst: f32 = 0.0;
    var i: usize = 4;
    while (i < x.len) : (i += 1) {
        const d = x[i] - 4.0 * x[i - 1] + 6.0 * x[i - 2] - 4.0 * x[i - 3] + x[i - 4];
        worst = @max(worst, @abs(d));
    }
    return worst;
}

/// A sine chord through the filter, its type changed every `every` blocks
/// through all eight (or held at `held`); the left output after the attack.
fn render_filter_switches(every: usize, held: ?f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.filter_cutoff, 1500.0);
    eng.param_state.set_param(.filter_resonance, 0.4);
    eng.param_state.set_param(.filter_type, held orelse 0.0);
    for ([_]u8{ 48, 55, 60, 64, 67 }) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 90 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..40) |_| eng.process(&l, &r, BLOCK_SIZE); // past the attack
    var block: usize = 0;
    while (block * BLOCK_SIZE < out.len) : (block += 1) {
        if (held == null and block % every == 0) {
            eng.param_state.set_param(.filter_type, @floatFromInt((block / every) % 8));
        }
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
    }
}

test "filter: a change of type fades, the switch stands out no more than the types do (#539)" {
    // The types share their state, and a new type took the old one's state
    // for its own: S3-FilterSwitch heard 30 clicks in 40 switches, the
    // loudest 3 dB under the signal. The type that was now runs on in a copy
    // of its state, the new one starts at rest, and the two are crossfaded
    // over FILTER_FADE_S.
    var held_worst: f32 = 0.0;
    var buf: [BLOCK_SIZE * 64]f32 = undefined;
    for (0..8) |kind| {
        try render_filter_switches(4, @floatFromInt(kind), &buf);
        held_worst = @max(held_worst, largest_fourth_difference(&buf));
    }
    try render_filter_switches(4, null, &buf);
    const switched_worst = largest_fourth_difference(&buf);
    std.debug.print("\n[#539] fourth difference: switching every 4 blocks {d:.5}, the types held {d:.5}", .{ switched_worst, held_worst });
    try std.testing.expect(held_worst > 0.0);
    try std.testing.expect(switched_worst <= 1.5 * held_worst);
}

/// A sixth-order Butterworth high-pass at `hz` (three biquads), forward
/// over `x` into `out`: the high-pass of the stress suite's `hf_bursts`.
fn butterworth_highpass6(x: []const f32, out: []f64, hz: f64, sr: f64) void {
    for (x, out) |v, *o| o.* = v;
    for ([_]f64{ 0.5176380902, 0.7071067812, 1.9318516526 }) |q| {
        const w0 = 2.0 * std.math.pi * hz / sr;
        const cw = @cos(w0);
        const alpha = @sin(w0) / (2.0 * q);
        const a0 = 1.0 + alpha;
        const b0 = (1.0 + cw) / 2.0 / a0;
        const b1 = -(1.0 + cw) / a0;
        const a1 = -2.0 * cw / a0;
        const a2 = (1.0 - alpha) / a0;
        var x1: f64 = 0.0;
        var x2: f64 = 0.0;
        var y1: f64 = 0.0;
        var y2: f64 = 0.0;
        for (out) |*v| {
            const y = b0 * v.* + b1 * x1 + b0 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = v.*;
            y2 = y1;
            y1 = y;
            v.* = y;
        }
    }
}

fn median_of(values: []const f64) f64 {
    var sorted: [32]f64 = undefined;
    const n = @min(values.len, sorted.len);
    @memcpy(sorted[0..n], values[0..n]);
    std.mem.sort(f64, sorted[0..n], {}, std.sort.asc(f64));
    return if (n % 2 == 1) sorted[n / 2] else 0.5 * (sorted[n / 2 - 1] + sorted[n / 2]);
}

/// The bursts the stress suite's `hf_bursts` hears (#538, A11): each 1 ms
/// window of the signal above 6 kHz against the larger median of the 20 ms
/// before and after it, two windows left out next to it; a burst stands
/// 20 dB above that and no more than `under_db` under the signal (the
/// suite: 60). Writes the window of each burst's start into `at` and the dB
/// it lies under the signal into `under`; returns how many there are.
fn hf_bursts_of(x: []const f32, sr: f64, under_db: f64, at: []usize, under: []f64) !usize {
    const alloc = std.testing.allocator;
    const hp = try alloc.alloc(f64, x.len);
    defer alloc.free(hp);
    butterworth_highpass6(x, hp, 6000.0, sr);
    const win: usize = @intFromFloat(@round(sr / 1000.0));
    const n = x.len / win;
    const env = try alloc.alloc(f64, n);
    defer alloc.free(env);
    for (env, 0..) |*e, w| {
        var sum: f64 = 0.0;
        for (hp[w * win ..][0..win]) |v| sum += v * v;
        e.* = @sqrt(sum / @as(f64, @floatFromInt(win)) + 1e-30);
    }
    var power: f64 = 0.0;
    for (x) |v| power += @as(f64, v) * v;
    const sig_rms = @sqrt(power / @as(f64, @floatFromInt(x.len)) + 1e-30);
    const floor = sig_rms * std.math.pow(f64, 10.0, -under_db / 20.0);
    const ctx: usize = 20;
    const gap: usize = 2;
    var count: usize = 0;
    var peak: f64 = 0.0;
    var i: usize = ctx + gap;
    while (i + ctx + gap < n) : (i += 1) {
        const context = @max(median_of(env[i - gap - ctx .. i - gap]), median_of(env[i + gap + 1 ..][0..ctx]));
        const hot = env[i] > floor and env[i] > 10.0 * context;
        if (hot) {
            if (peak == 0.0 and count < at.len) at[count] = i;
            peak = @max(peak, env[i]);
        } else if (peak > 0.0) {
            if (count < under.len) under[count] = 20.0 * @log10(sig_rms / peak);
            count += 1;
            peak = 0.0;
        }
    }
    if (peak > 0.0) {
        if (count < under.len) under[count] = 20.0 * @log10(sig_rms / peak);
        count += 1;
    }
    return count;
}

test "filter: forty changes of type at the pace of S3-FilterSwitch leave no burst above 6 kHz that its detector hears (#539)" {
    // The suite switches every 50 ms through all eight types under a sine
    // chord and hears with `hf_bursts`. With a straight crossfade it heard
    // 3 bursts in 40 switches, the loudest 54 dB under the signal, where
    // the fourth difference above saw nothing; here they lay just under its
    // 60 dB, so the engine is held 20 dB under the suite's bound.
    const under_db = 80.0;
    const every: usize = 17; // 50 ms of 128-sample blocks at 44.1 kHz
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(f32, BLOCK_SIZE * every * 42);
    defer alloc.free(buf);
    var at: [64]usize = undefined;
    var under: [64]f64 = undefined;
    for (0..8) |kind| {
        try render_filter_switches(every, @floatFromInt(kind), buf);
        const held = try hf_bursts_of(buf, 44100.0, under_db, &at, &under);
        if (held != 0) std.debug.print("\n[#539] type {d} held: {d} bursts, the first {d:.1} dB under the signal", .{ kind, held, under[0] });
        try std.testing.expectEqual(@as(usize, 0), held);
    }
    try render_filter_switches(every, null, buf);
    const count = try hf_bursts_of(buf, 44100.0, under_db, &at, &under);
    for (at[0..@min(count, at.len)], under[0..@min(count, under.len)]) |w, db| {
        // The switch it follows: windows of 1 ms, a switch every `every` blocks.
        const switch_n = (w * 44 + 22) / (every * BLOCK_SIZE);
        std.debug.print("\n[#539] burst at {d} ms, after switch {d} (type {d} -> {d}), {d:.1} dB under the signal", .{ w, switch_n, (switch_n + 7) % 8, switch_n % 8, db });
    }
    std.debug.print("\n[#539] {d} bursts in {d} switches\n", .{ count, buf.len / (every * BLOCK_SIZE) });
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "param change affects filter" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    // Process with default cutoff (1000 Hz)
    var out_default: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r1: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_default, &out_r1, BLOCK_SIZE);

    // New engine with very low cutoff (50 Hz)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);

    eng2.param_state.set_param(.filter_cutoff, 50.0);
    eng2.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var out_low: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r2: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng2.process(&out_low, &out_r2, BLOCK_SIZE);

    // Low cutoff should attenuate more (lower RMS)
    var rms_default: f64 = 0;
    var rms_low: f64 = 0;
    for (out_default, out_low) |d, l| {
        rms_default += @as(f64, d) * @as(f64, d);
        rms_low += @as(f64, l) * @as(f64, l);
    }
    // Default cutoff 1000 Hz should pass more energy than 50 Hz for A4 (440 Hz)
    try std.testing.expect(rms_default > rms_low);
}

test "SOTA A10: filter dispatch — SVF vs Ladder produce different output" {
    // SVF (type=0, 12dB/oct LP) vs Ladder (type=1, 24dB/oct LP)
    // Both LP, same cutoff — Ladder should be steeper (less high-freq energy).
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw (rich harmonics)
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.filter_type, 1.0); // Ladder (24dB/oct)
    eng.param_state.set_param(.filter_cutoff, 1000.0);
    eng.param_state.set_param(.filter_resonance, 0.3);

    eng.handle_midi_event(&[_]u8{ 0x90, 36, 127 }); // C2

    const N = 64;
    var ladder_l: [BLOCK_SIZE * N]f32 = undefined;
    var ladder_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &ladder_l, &ladder_r, N);
    const ladder_rms = rms_db(&ladder_l);

    // Same signal through SVF LP (type=0, 12dB/oct)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 1.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.filter_type, 0.0); // SVF LP (12dB/oct)
    eng2.param_state.set_param(.filter_cutoff, 1000.0);
    eng2.param_state.set_param(.filter_resonance, 0.3);

    eng2.handle_midi_event(&[_]u8{ 0x90, 36, 127 });

    var svf_l: [BLOCK_SIZE * N]f32 = undefined;
    var svf_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng2, &svf_l, &svf_r, N);
    const svf_rms = rms_db(&svf_l);

    std.debug.print("\n[SOTA A10] SVF vs Ladder at C2: SVF={d:.1}dB Ladder={d:.1}dB diff={d:.1}dB\n", .{ svf_rms, ladder_rms, svf_rms - ladder_rms });
    // Both should produce signal
    try std.testing.expect(svf_rms > -60.0);
    try std.testing.expect(ladder_rms > -60.0);
    // They should sound DIFFERENT (dispatch works)
    // Ladder has steeper slope → less total energy for rich harmonics
    // Allow small difference — what matters is they're not identical
    const diff = @abs(svf_rms - ladder_rms);
    try std.testing.expect(diff > 0.1); // Must differ by at least 0.1 dB
}

test "SOTA A11: filter 2 serial creates bandpass" {
    // F1 = LP 3kHz, F2 = HP 500Hz → serial bandpass, test with rich harmonics low note
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    // Filter 1: LP at 3kHz
    eng.param_state.set_param(.filter_type, 0.0); // LP
    eng.param_state.set_param(.filter_cutoff, 3000.0);
    eng.param_state.set_param(.filter_resonance, 0.0);
    // Filter 2: HP at 500Hz (type=2 means HP, but filter2_type: 0=off, 1=lp, 2=hp)
    eng.param_state.set_param(.filter2_type, 2.0); // HP
    eng.param_state.set_param(.filter2_cutoff, 500.0);
    eng.param_state.set_param(.filter2_resonance, 0.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 36, 127 }); // C2 (65Hz) — mostly below passband

    const N = 64;
    var bp_l: [BLOCK_SIZE * N]f32 = undefined;
    var bp_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &bp_l, &bp_r, N);
    const bp_rms = rms_db(&bp_l);

    // Compare with no Filter 2 (just LP)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 1.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.filter_type, 0.0); // LP
    eng2.param_state.set_param(.filter_cutoff, 3000.0);
    eng2.param_state.set_param(.filter_resonance, 0.0);
    eng2.param_state.set_param(.filter2_type, 0.0); // OFF

    eng2.handle_midi_event(&[_]u8{ 0x90, 36, 127 });

    var lp_l: [BLOCK_SIZE * N]f32 = undefined;
    var lp_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng2, &lp_l, &lp_r, N);
    const lp_rms = rms_db(&lp_l);

    std.debug.print("\n[SOTA A11] Serial BP vs LP-only at C2: BP={d:.1}dB LP={d:.1}dB diff={d:.1}dB\n", .{ bp_rms, lp_rms, lp_rms - bp_rms });
    // HP at 500Hz should significantly attenuate the 65Hz fundamental
    // LP-only should be louder by >3dB
    try std.testing.expect(lp_rms - bp_rms > 3.0);
}

/// A held A3 of `wave` through filter `ftype` at a cutoff of 4 kHz, the drive and resonance given (filter-core).
fn drive_render(ftype: f64, wave: f64, drive: f64, reso: f64, note: u8, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, wave);
    eng.param_state.set_param(.filter_type, ftype);
    eng.param_state.set_param(.filter_cutoff, 4000.0);
    eng.param_state.set_param(.filter_resonance, reso);
    eng.param_state.set_param(.filter_drive, drive);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    var i: usize = 0;
    while (i < out.len) : (i += BLOCK_SIZE) {
        eng.process(&l, &r, BLOCK_SIZE);
        const m = @min(BLOCK_SIZE, out.len - i);
        @memcpy(out[i..][0..m], l[0..m]);
    }
}

/// The distortion of a tone at f0 in percent (partials 2 to 10).
fn drive_thd(x: []const f32, f0: f64) f64 {
    const fund = tone_power(x, f0, 44100.0);
    var h: f64 = 0;
    var k: f64 = 2;
    while (k <= 10) : (k += 1) h += tone_power(x, f0 * k, 44100.0);
    return 100.0 * @sqrt(h / fund);
}

fn drive_db(x: []const f32) f64 {
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * v;
    return 10.0 * std.math.log10(s / @as(f64, @floatFromInt(x.len)));
}

test "filter drive: at rest the diode, K35 and Sallen-Key stay clean, at the top they are driven as before, and they sing as loud as before" {
    // A sine at full level, A3, cutoff 4 kHz, resonance 0.2 (filter-core).
    // Before: 5.8 %, 6.5 % and 3.0 % of distortion with the drive at rest.
    const types = [_]f64{ 5, 6, 7 };
    var buf: [44100]f32 = undefined;
    const f0 = 440.0 * std.math.pow(f64, 2.0, (57.0 - 69.0) / 12.0);
    for (types) |t| {
        try drive_render(t, 0, 0, 0.2, 57, &buf);
        const clean = drive_thd(buf[8820..], f0);
        const rest_db = drive_db(buf[8820..]);
        try drive_render(t, 0, 1, 0.2, 57, &buf);
        const driven = drive_thd(buf[8820..], f0);
        const top_db = drive_db(buf[8820..]);
        try drive_render(t, 1, 0, 0.2, 57, &buf);
        const saw_rest = drive_db(buf[8820..]);
        try drive_render(t, 1, 1, 0.2, 57, &buf);
        const saw_top = drive_db(buf[8820..]);
        try std.testing.expect(clean < 1.0);
        try std.testing.expect(driven > 30.0);
        // The drive changes the colour, not the level (within 1 dB for either).
        try std.testing.expect(@abs(top_db - rest_db) < 1.0);
        try std.testing.expect(@abs(saw_top - saw_rest) < 1.0);
    }
    // Self-oscillating, the core's curve sets the level: given no room there.
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.diode, 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.k35, 1.0, 0.2));
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.svf, 0.0, 0.0));
}

fn probe_gen(ftype: f64, wave: f64, cutoff: f64, drive: f64, reso: f64, note: u8, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, wave);
    eng.param_state.set_param(.filter_type, ftype);
    eng.param_state.set_param(.filter_cutoff, cutoff);
    eng.param_state.set_param(.filter_resonance, reso);
    eng.param_state.set_param(.filter_drive, drive);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    var i: usize = 0;
    while (i < out.len) : (i += BLOCK_SIZE) {
        eng.process(&l, &r, BLOCK_SIZE);
        const m = @min(BLOCK_SIZE, out.len - i);
        @memcpy(out[i..][0..m], l[0..m]);
    }
}

test "filter drive: the types keep their order of warmth at half the drive, and one level at none" {
    // A sine at A4 through the cutoff of 2 kHz at a resonance of 0.7
    // (filters, 4-ResoChar), at a drive of 0.5: the SVF is the cleanest,
    // the ladder warmer, the diode warmest. At the drive's rest every type
    // is clean, the diode ladder by itself:
    // its input pair sees only x / (1 + k) of a tone below its peak.
    var buf: [44100]f32 = undefined;
    var thd: [3]f64 = undefined;
    for ([_]f64{ 0, 1, 5 }, 0..) |t, i| {
        try probe_gen(t, 0, 2000, 0.5, 0.7, 69, &buf);
        thd[i] = drive_thd(buf[8820..], 440.0);
    }
    try std.testing.expect(thd[0] < thd[1] and thd[1] < thd[2]);
    try probe_gen(5, 0, 2000, 0, 0.7, 69, &buf);
    try std.testing.expect(drive_thd(buf[8820..], 440.0) < 1.0);
    // A saw at A4, 2 kHz, no resonance (18-GainMatch): one level for all.
    var gain: [5]f64 = undefined;
    for ([_]f64{ 0, 7, 1, 5, 6 }, 0..) |t, i| {
        try probe_gen(t, 1, 2000, 0, 0.0, 69, &buf);
        gain[i] = drive_db(buf[8820..]);
    }
    try std.testing.expect(std.mem.max(f64, &gain) - std.mem.min(f64, &gain) < 1.0);
}

test "filter level: the five low-pass types sing at one level from no resonance to 0.7, at the drive's rest (filter_track.level_trim, 2026-11-26)" {
    // 18-GainMatch asks it at no resonance, P6-TopoMorph at 0.4. Before the
    // table: the diode 2.5 dB above the others at none and 2.8 dB below at
    // 0.7, the K35 1.8 dB above at 0.4.
    var buf: [44100]f32 = undefined;
    const ft = [_]f64{ 0, 1, 5, 6, 7 };
    // The settings of the two tests (A4 at 2 kHz, C4 at 1.5 kHz) and A4 at
    // 1.5 kHz up to 0.7. Not asked: the SVF and the ladder themselves part
    // by up to 1 dB at C4 through 2 kHz from 0.4 on, by 3 dB self-oscillating.
    // Without resonance the diode ladder is matched in the mean of six
    // settings only: its slope begins at a tenth of its cutoff, and what it
    // takes of a saw depends on the note against the cutoff (1.5 to 8.5 dB,
    // LEVEL_TRIM_DB). There it is held to 3 dB, the others to 1 dB.
    for ([_][3]f64{ .{ 69, 2000, 0.0 }, .{ 60, 1500, 0.4 }, .{ 69, 1500, 0.0 }, .{ 69, 1500, 0.4 }, .{ 69, 1500, 0.7 } }) |at| {
        const r = at[2];
        var lv: [5]f64 = undefined;
        for (ft, 0..) |t, i| {
            try probe_gen(t, 1, at[1], 0, r, @intFromFloat(at[0]), &buf);
            lv[i] = drive_db(buf[8820..]);
        }
        const others = [4]f64{ lv[0], lv[1], lv[3], lv[4] };
        try std.testing.expect(std.mem.max(f64, &others) - std.mem.min(f64, &others) < 1.0);
        const mean = 0.25 * (others[0] + others[1] + others[2] + others[3]);
        try std.testing.expect(@abs(lv[2] - mean) < (if (r == 0.0) @as(f64, 3.0) else 1.0));
    }
}

test "filter drive: the same note twice through a driven, resonant filter is the same, sample for sample, for every type (#513)" {
    // Two takes of diode_acid_lead differed from the first sample at a drive
    // above 0 (-25 dB under the signal, 2026-11-26): a state the note
    // did not start from.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var first: [BLOCK_SIZE * 40]f32 = undefined;
    var second: [BLOCK_SIZE * 40]f32 = undefined;
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for ([_]f64{ 0, 1, 5, 6, 7 }) |t| {
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.filter_type, t);
        eng.param_state.set_param(.filter_cutoff, 900.0);
        eng.param_state.set_param(.filter_resonance, 0.75);
        eng.param_state.set_param(.filter_drive, 0.35);
        eng.param_state.set_param(.env_release, 0.01);
        for (0..400) |_| eng.process(&l, &r, BLOCK_SIZE);
        for ([_]*[BLOCK_SIZE * 40]f32{ &first, &second }) |take| {
            eng.handle_midi_event(&[_]u8{ 0x90, 45, 110 });
            var i: usize = 0;
            while (i < take.len) : (i += BLOCK_SIZE) {
                eng.process(&l, &r, BLOCK_SIZE);
                @memcpy(take[i..][0..BLOCK_SIZE], l[0..]);
            }
            eng.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
            for (0..400) |_| eng.process(&l, &r, BLOCK_SIZE);
        }
        var worst: f32 = 0.0;
        var top: f32 = 0.0;
        var top_second: f32 = 0.0;
        for (first, second) |a, b| {
            worst = @max(worst, @abs(a - b));
            top = @max(top, @abs(a));
            top_second = @max(top_second, @abs(b));
        }
        if (worst != 0.0) std.debug.print("\n[#513] type {d}: takes apart by {d:.1} dB under the signal\n", .{ t, 20.0 * @log10(worst / top) });
        // Both takes are heard (-40 dB at least): two silent ones are equal too.
        try std.testing.expect(top > 0.01 and top_second > 0.01);
        try std.testing.expectEqual(@as(f32, 0.0), worst);
    }
}

/// A minute of playing in small: `blocks` blocks of a part whose voices go
/// through the ladder, the sound into `out` (left and right after another).
const LadderScene = struct {
    name: []const u8,
    /// Oscillator 1's unison (a voice with a left and a right) and spread.
    unison: f64 = 1.0,
    oscillators: usize = 1,
    keytrack: f64 = 0.0,
    /// The cutoff moves under the notes.
    sweep: bool = false,
    /// A resonance above which the bass compensation bends.
    resonance: f64 = 0.6,
    /// Every key glides to its pitch, 2.8 blocks long: with key tracking its
    /// voice has a filter of its own that long, the others wait in the queue.
    glide: f64 = 0.0,
};

const LADDER_BLOCKS = 100;

/// Chains of each block: in lanes of four, and one or two at a time.
const LadderChains = [LADDER_BLOCKS][2]usize;

/// The keys down in block `b` of the scene below.
fn ladder_keys_down(b: usize) usize {
    if (b < 44) return b / 4 + 1;
    if (b < 60) return 11;
    return 11 -| ((b - 60) / 3 + 1);
}

/// Whether a key that is down glides in block `b` (LadderScene.glide).
fn ladder_key_glides(b: usize) bool {
    return (b < 44 and b % 4 < 3) or (b >= 50 and b < 53);
}

fn render_ladder_scene(scene: LadderScene, alone: bool, out: []f32, chains: *LadderChains) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.test_ladders_alone = alone;
    eng.param_state.set_param(.filter_type, 1.0);
    eng.param_state.set_param(.filter_cutoff, 900.0);
    eng.param_state.set_param(.filter_resonance, scene.resonance);
    eng.param_state.set_param(.filter_keytrack, scene.keytrack);
    eng.param_state.set_param(.glide_time, scene.glide);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_uni_count, scene.unison);
    eng.param_state.set_param(.osc1_uni_detune, 0.2);
    eng.param_state.set_param(.osc1_uni_spread, 0.8);
    if (scene.oscillators > 1) {
        eng.param_state.set_param(.osc2_engine, 2.0);
        eng.param_state.set_param(.osc2_level, 0.5);
        eng.param_state.set_param(.osc2_pan, 0.5);
    }
    eng.param_state.set_param(.env_release, 0.03);
    const blocks = LADDER_BLOCKS;
    for (0..blocks) |b| {
        const before = [2]usize{ eng.ladders.ran_in_four, eng.ladders.ran_short };
        // One note more every four blocks up to eleven (groups of one to
        // four chains and what is left over), then one let go after another,
        // some in the block they came in, and one key struck again.
        if (b < 44 and b % 4 == 0) eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + 3 * (b / 4)), 100 });
        if (b == 30) {
            eng.handle_midi_event(&[_]u8{ 0x90, 80, 90 });
            eng.handle_midi_event(&[_]u8{ 0x80, 80, 0 });
        }
        // The sixth key of the eleven: voices wait in the queue before it, and
        // it must not come onto the bus ahead of them.
        if (b == 50) eng.handle_midi_event(&[_]u8{ 0x90, 51, 70 });
        if (b >= 60 and b % 3 == 0) eng.handle_midi_event(&[_]u8{ 0x80, @intCast(36 + 3 * @as(usize, @min((b - 60) / 3, 10))), 0 });
        if (scene.sweep) eng.param_state.set_param(.filter_cutoff, 300.0 + 60.0 * @as(f64, @floatFromInt(b)));
        eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], out[(blocks + b) * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        chains[b] = .{ eng.ladders.ran_in_four - before[0], eng.ladders.ran_short - before[1] };
    }
}

test "ladder: the voices' ladders run four at a time are bit for bit the voices one by one, mono and stereo, key tracked, under a sweep, coming and going" {
    const scenes = [_]LadderScene{
        .{ .name = "mono" },
        .{ .name = "mono, two oscillators at two places", .oscillators = 2 },
        .{ .name = "stereo unison", .unison = 4.0 },
        .{ .name = "mono, key tracked", .keytrack = 0.7 },
        .{ .name = "mono under a sweep", .sweep = true },
        .{ .name = "stereo, key tracked, under a sweep", .unison = 3.0, .keytrack = 0.5, .sweep = true },
        .{ .name = "mono, resonance 0.95", .resonance = 0.95 },
        .{ .name = "key tracked, the new key glides beside the others", .keytrack = 0.5, .glide = 0.008 },
    };
    const blocks = LADDER_BLOCKS;
    const a = std.testing.allocator;
    const one = try a.alloc(f32, 2 * blocks * BLOCK_SIZE);
    defer a.free(one);
    const four = try a.alloc(f32, 2 * blocks * BLOCK_SIZE);
    defer a.free(four);
    for (scenes) |scene| {
        var none: LadderChains = undefined;
        var chains: LadderChains = undefined;
        try render_ladder_scene(scene, true, one, &none);
        try render_ladder_scene(scene, false, four, &chains);
        var in_four: usize = 0;
        var short: usize = 0;
        for (chains) |c| {
            in_four += c[0];
            short += c[1];
        }
        var peak: f32 = 0.0;
        var apart: f32 = 0.0;
        for (one, four) |x, y| {
            peak = @max(peak, @abs(x));
            apart = @max(apart, @abs(x - y));
        }
        std.debug.print("\n  [ladder] {s}: {d} chains in lanes of four, {d} in one or two, largest difference {d:.9}, peak {d:.4}\n", .{ scene.name, in_four, short, apart, peak });
        for (none) |c| try std.testing.expectEqual([2]usize{ 0, 0 }, c);
        const sides: usize = if (scene.unison > 1.0) 2 else 1;
        for (chains, 0..) |c, b| {
            // A key tracked sweep works its coefficients out a voice and
            // sample: such voices go their own way. (In the first block the
            // cutoff stands at the sweep's start.)
            if (b > 0 and scene.sweep and scene.keytrack > 0.0) {
                try std.testing.expectEqual([2]usize{ 0, 0 }, c);
                continue;
            }
            // Every key that is down goes through the queue, and at most two
            // chains a block are left over from the fours; two more where
            // the voice of the key struck again (block 50) goes out its own
            // way and the queue is emptied before it.
            errdefer std.debug.print("\n  block {d}: {d} chains in four, {d} short, {d} keys\n", .{ b, c[0], c[1], ladder_keys_down(b) });
            if (scene.glide > 0.0) {
                // The voice that glides goes out its own way, and only that
                // one (up to block 30 no other voice sounds).
                const waiting = ladder_keys_down(b) - @intFromBool(ladder_key_glides(b));
                try std.testing.expect(c[0] + c[1] >= sides * waiting);
                if (b >= 4 and b < 30) try std.testing.expectEqual(sides * waiting, c[0] + c[1]);
                continue;
            }
            try std.testing.expect(c[0] + c[1] >= sides * ladder_keys_down(b));
            try std.testing.expect(c[1] <= @as(usize, if (b >= 50 and b < 54) 4 else 2));
        }
        try std.testing.expect(peak > 0.05);
        try std.testing.expectEqualSlices(u32, @ptrCast(one), @ptrCast(four));
    }
}
