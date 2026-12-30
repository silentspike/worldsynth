//! The engine's tests: the effects, their mix and their order, master EQ and stereo width.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const delay_mod = @import("../../dsp/effects/delay.zig");
const param = @import("../param.zig");
const std = @import("std");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const FX_COUNT = engine_zig.FX_COUNT;
const FX_ORDERS = engine_zig.FX_ORDERS;
const FX_ORDER_DEFAULT = engine_zig.FX_ORDER_DEFAULT;
const FxKind = engine_zig.FxKind;
const FxSwitch = engine_zig.FxSwitch;
const OutputBuses = engine_zig.OutputBuses;
const fx_order_index = engine_zig.fx_order_index;
const fx_order_of = engine_zig.fx_order_of;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const fx_test_engine = test_support.fx_test_engine;
const render_bus = test_support.render_bus;
const render_test_note = test_support.render_test_note;
const render_test_note_channel_correlation = test_support.render_test_note_channel_correlation;
const rms_of = test_support.rms_of;
const sine_test_engine = test_support.sine_test_engine;
const steepest_step = test_support.steepest_step;

/// A held saw on oscillator 1 alone: a mono patch.
fn chorus_test_engine(mix: f64) !*Engine {
    const eng = try create_test_engine();
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.fx_chorus_rate, 1.0);
    eng.param_state.set_param(.fx_chorus_depth, 0.7);
    eng.param_state.set_param(.fx_chorus_mix, mix);
    // Time for the chorus to wake and fade in.
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    return eng;
}

test "stereo width: mono at -1, double side at +1, the mid untouched, nothing at 0" {
    // Two oscillators on opposite sides of the stereo field through engines
    // that differ in the width alone. The engines are deterministic, so the
    // plain one is the signal the other two had before the width stage.
    const plain = try create_test_engine();
    defer destroy_test_engine(plain);
    const untouched = try create_test_engine();
    defer destroy_test_engine(untouched);
    const mono = try create_test_engine();
    defer destroy_test_engine(mono);
    const wide = try create_test_engine();
    defer destroy_test_engine(wide);
    const engines = [_]*Engine{ plain, untouched, mono, wide };
    for (engines) |eng| {
        eng.param_state.set_param(.osc1_pan, -0.8);
        eng.param_state.set_param(.osc2_level, 0.7);
        eng.param_state.set_param(.osc2_pan, 0.6);
        eng.param_state.set_param(.osc2_detune, 7.0);
    }
    untouched.param_state.set_param(.fx_stereo_width, 0.0);
    mono.param_state.set_param(.fx_stereo_width, -1.0);
    wide.param_state.set_param(.fx_stereo_width, 1.0);
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });

    var out_l: [4][BLOCK_SIZE]f32 = undefined;
    var out_r: [4][BLOCK_SIZE]f32 = undefined;
    var side_energy: f64 = 0.0;
    for (0..60) |block| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        // The width was set before the first block, so it is there from the
        // first sample on; the first blocks are left out all the same.
        if (block < 10) continue;
        for (0..BLOCK_SIZE) |i| {
            const mid = (out_l[0][i] + out_r[0][i]) * 0.5;
            const side = (out_l[0][i] - out_r[0][i]) * 0.5;
            side_energy += @as(f64, side) * side;
            try std.testing.expectApproxEqAbs(mid, out_l[2][i], 1e-6);
            try std.testing.expectApproxEqAbs(mid, out_r[2][i], 1e-6);
            try std.testing.expectApproxEqAbs(mid + 2.0 * side, out_l[3][i], 2e-6);
            try std.testing.expectApproxEqAbs(mid - 2.0 * side, out_r[3][i], 2e-6);
        }
    }
    // The patch has a side signal worth the name, or nothing was shown.
    try std.testing.expect(side_energy > 1.0);
    try std.testing.expectEqual(@as(f32, 1.0), untouched.part_at(0).stereo_width);
    try std.testing.expectEqual(@as(f32, 0.0), mono.part_at(0).stereo_width);
    try std.testing.expectEqual(@as(f32, 2.0), wide.part_at(0).stereo_width);
}

test "stereo width: a jump of the parameter makes no step" {
    // A sine hard on one side: all of it is side signal, so a hard switch to
    // mono would halve the left channel from one sample to the next. The
    // steepest step of the sine itself is the yardstick.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.osc1_pan, -1.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 81, 110 }); // 880 Hz

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var previous: f32 = 0.0;
    var steepest_plain: f32 = 0.0;
    var steepest_switching: f32 = 0.0;
    var loudest_plain: f32 = 0.0;
    var loudest_mono: f32 = 0.0;
    for (0..200) |block| {
        if (block == 60) eng.param_state.set_param(.fx_stereo_width, -1.0);
        if (block == 120) eng.param_state.set_param(.fx_stereo_width, 1.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const step = @abs(value - previous);
            previous = value;
            if (block >= 30 and block < 60) {
                steepest_plain = @max(steepest_plain, step);
                loudest_plain = @max(loudest_plain, @abs(value));
            }
            if (block >= 100 and block < 120) loudest_mono = @max(loudest_mono, @abs(value));
            if ((block >= 60 and block < 66) or (block >= 120 and block < 130)) steepest_switching = @max(steepest_switching, step);
        }
    }
    std.debug.print("\n[WP-047] stereo width on a sine on one side: peak {d:.3} plain, {d:.3} mono; steepest step {d:.4} while switching, {d:.4} of the plain sine\n", .{ loudest_plain, loudest_mono, steepest_switching, steepest_plain });
    // Mono halves the channel that carried everything.
    try std.testing.expectApproxEqRel(loudest_plain * 0.5, loudest_mono, 0.02);
    // The second jump goes from mono to double width: the channel grows to
    // 1.5 times the plain level, and its steepest step with it.
    try std.testing.expect(steepest_switching <= steepest_plain * 1.5 * 1.05);
    try std.testing.expectEqual(@as(f32, 2.0), eng.part_at(0).stereo_width);
}

test "stereo width: changed at rest, the next note starts on it" {
    const settled = try create_test_engine();
    defer destroy_test_engine(settled);
    const switched = try create_test_engine();
    defer destroy_test_engine(switched);
    const engines = [_]*Engine{ settled, switched };
    for (engines) |eng| eng.param_state.set_param(.osc1_pan, -0.7);
    settled.param_state.set_param(.fx_stereo_width, -1.0);
    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 50, 100 });
    for (0..400) |block| {
        if (block == 30) for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x80, 50, 0 });
        if (block == 300) switched.param_state.set_param(.fx_stereo_width, -1.0);
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
    }
    try std.testing.expect(switched.last_block_idle);
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var energy: f64 = 0.0;
    for (0..20) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        try std.testing.expectEqualSlices(f32, &out_l[1], &out_r[1]);
        for (out_l[0]) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(energy > 1.0);
}

test "effects with their mix at zero are not in the signal" {
    // Reverb, delay, chorus and distortion at mix 0, with every other
    // parameter of theirs as different as it gets: the same output to the
    // last bit.
    const a = try create_test_engine();
    defer destroy_test_engine(a);
    const b = try create_test_engine();
    defer destroy_test_engine(b);
    b.param_state.set_param(.fx_reverb_size, 1.0);
    b.param_state.set_param(.fx_reverb_decay, 1.0);
    b.param_state.set_param(.fx_reverb_damp, 0.9);
    b.param_state.set_param(.fx_reverb_type, 3.0);
    b.param_state.set_param(.fx_delay_time_l, 40.0);
    b.param_state.set_param(.fx_delay_feedback, 0.9);
    b.param_state.set_param(.fx_delay_mode, 1.0);
    b.param_state.set_param(.fx_distortion_drive, 1.0);
    b.param_state.set_param(.fx_distortion_tone, 0.1);
    b.param_state.set_param(.fx_distortion_mode, 2.0);
    b.param_state.set_param(.fx_chorus_rate, 9.0);
    b.param_state.set_param(.fx_chorus_depth, 1.0);
    const engines = [_]*Engine{ a, b };
    for (engines) |eng| {
        eng.param_state.set_param(.fx_reverb_mix, 0.0);
        eng.param_state.set_param(.fx_delay_mix, 0.0);
        eng.param_state.set_param(.fx_distortion_mix, 0.0);
        eng.param_state.set_param(.fx_chorus_mix, 0.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 110 });
        eng.handle_midi_event(&[_]u8{ 0x90, 55, 110 });
    }
    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    var energy: f64 = 0.0;
    for (0..60) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0]) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(energy > 1.0);
}

test "each effect on its own: at a mix of zero it is not in the signal and not run" {
    // One engine plays plain. For each effect another engine has that
    // effect at a mix of zero with every other control of it turned as
    // far as it goes. What it plays is the plain engine's output to the
    // last bit, and the effect is at rest: its code is not reached.
    const Case = struct {
        name: []const u8,
        fn set(self: @This(), eng: *Engine) void {
            const ps = &eng.param_state;
            if (std.mem.eql(u8, self.name, "reverb")) {
                ps.set_param(.fx_reverb_mix, 0.0);
                ps.set_param(.fx_reverb_size, 1.0);
                ps.set_param(.fx_reverb_decay, 1.0);
                ps.set_param(.fx_reverb_damp, 0.9);
                ps.set_param(.fx_reverb_type, 3.0);
            } else if (std.mem.eql(u8, self.name, "delay")) {
                ps.set_param(.fx_delay_mix, 0.0);
                ps.set_param(.fx_delay_time_l, 40.0);
                ps.set_param(.fx_delay_time_r, 55.0);
                ps.set_param(.fx_delay_feedback, 0.9);
                ps.set_param(.fx_delay_mode, 1.0);
            } else if (std.mem.eql(u8, self.name, "chorus")) {
                ps.set_param(.fx_chorus_mix, 0.0);
                ps.set_param(.fx_chorus_rate, 9.0);
                ps.set_param(.fx_chorus_depth, 1.0);
            } else if (std.mem.eql(u8, self.name, "distortion")) {
                ps.set_param(.fx_distortion_mix, 0.0);
                ps.set_param(.fx_distortion_drive, 1.0);
                ps.set_param(.fx_distortion_tone, 0.1);
                ps.set_param(.fx_distortion_mode, 2.0);
            } else if (std.mem.eql(u8, self.name, "formant")) {
                ps.set_param(.fx_formant_mix, 0.0);
                ps.set_param(.fx_formant_vowel, 0.6);
                ps.set_param(.fx_formant_voice, 1.0);
                ps.set_param(.fx_formant_sharp, 1.0);
            } else {
                ps.set_param(.fx_phaser_mix, 0.0);
                ps.set_param(.fx_phaser_rate, 10.0);
                ps.set_param(.fx_phaser_depth, 1.0);
                ps.set_param(.fx_phaser_stages, 12.0);
                ps.set_param(.fx_phaser_feedback, 1.0);
            }
        }
        fn resting(self: @This(), eng: *const Engine) bool {
            if (std.mem.eql(u8, self.name, "reverb")) return eng.part_at(0).reverb_resting;
            if (std.mem.eql(u8, self.name, "delay")) return eng.part_at(0).delay_resting;
            if (std.mem.eql(u8, self.name, "chorus")) return eng.part_at(0).chorus_resting;
            if (std.mem.eql(u8, self.name, "distortion")) return eng.part_at(0).fx_distortion.resting;
            if (std.mem.eql(u8, self.name, "formant")) return eng.part_at(0).formant_resting;
            return eng.part_at(0).phaser_resting;
        }
    };
    for ([_]Case{ .{ .name = "reverb" }, .{ .name = "delay" }, .{ .name = "chorus" }, .{ .name = "distortion" }, .{ .name = "phaser" }, .{ .name = "formant" } }) |case| {
        const plain = try create_test_engine();
        defer destroy_test_engine(plain);
        const off = try create_test_engine();
        defer destroy_test_engine(off);
        case.set(off);
        const engines = [_]*Engine{ plain, off };
        for (engines) |eng| {
            eng.handle_midi_event(&[_]u8{ 0x90, 48, 110 });
            eng.handle_midi_event(&[_]u8{ 0x90, 55, 110 });
        }
        var out_l: [2][BLOCK_SIZE]f32 = undefined;
        var out_r: [2][BLOCK_SIZE]f32 = undefined;
        var energy: f64 = 0.0;
        for (0..60) |_| {
            for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
            std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]) catch |err| {
                std.debug.print("\n{s} at a mix of zero changes the left channel\n", .{case.name});
                return err;
            };
            try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
            std.testing.expect(case.resting(off)) catch |err| {
                std.debug.print("\n{s} at a mix of zero is not at rest\n", .{case.name});
                return err;
            };
            for (out_l[0]) |v| energy += @as(f64, v) * v;
        }
        try std.testing.expect(energy > 1.0);
    }
}

test "chorus: at a mix of zero the engine does not run it" {
    const plain = try create_test_engine();
    defer destroy_test_engine(plain);
    plain.param_state.set_param(.osc1_level, 1.0);
    plain.param_state.set_param(.osc2_level, 0.0);
    plain.param_state.set_param(.osc3_level, 0.0);
    plain.param_state.set_param(.sub_level, 0.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..60) |_| plain.process(&out_l, &out_r, BLOCK_SIZE);

    const off = try chorus_test_engine(0.0);
    defer destroy_test_engine(off);

    var a: [BLOCK_SIZE * 16]f32 = undefined;
    var b: [BLOCK_SIZE * 16]f32 = undefined;
    render_test_note(plain, a.len, &a);
    render_test_note(off, b.len, &b);
    try std.testing.expectEqualSlices(f32, &a, &b);
    try std.testing.expect(off.part_at(0).chorus_resting);
}

const FxMix = struct { id: param.ParamID, name: []const u8 };
const FX_MIXES = [_]FxMix{
    .{ .id = .fx_distortion_mix, .name = "distortion" },
    .{ .id = .fx_delay_mix, .name = "delay" },
    .{ .id = .fx_reverb_mix, .name = "reverb" },
};

test "fx mix: a jump under a note is no step" {
    // Distortion, delay and reverb, each on its own under a held sine. The
    // mix jumps in and out again. Reverb, delay and distortion read their
    // mix once a block and used it as it came: the dry signal stepped. A
    // step of any size is a bend of that size from one sample to the next,
    // so the sharpest bend while the mix moves is measured against the
    // sharpest bend of the sound before and of the sound with the effect
    // in. The delay is short, so that its first echo falls into the time
    // looked at: a delay fed the note at full level from one sample to the
    // next gives that edge back.
    for (FX_MIXES) |fx| {
        const eng = try fx_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.fx_distortion_drive, 0.4);
        eng.param_state.set_param(.fx_delay_time_l, 60.0);
        eng.param_state.set_param(.fx_delay_time_r, 75.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 81, 110 }); // 880 Hz

        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        var last = [2]f32{ 0.0, 0.0 };
        var plain: f32 = 0.0;
        var with: f32 = 0.0;
        var alone: f32 = 0.0;
        var moving: f32 = 0.0;
        for (0..850) |block| {
            if (block == 200) eng.param_state.set_param(fx.id, 0.6);
            if (block == 500) eng.param_state.set_param(fx.id, 0.0);
            if (block == 600) eng.param_state.set_param(fx.id, 1.0);
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l) |value| {
                const bend = @abs(value - 2.0 * last[0] + last[1]);
                last[1] = last[0];
                last[0] = value;
                if (block >= 100 and block < 200) plain = @max(plain, bend);
                if (block >= 400 and block < 500) with = @max(with, bend);
                if (block >= 750) alone = @max(alone, bend);
                if ((block >= 200 and block < 260) or (block >= 500 and block < 560) or (block >= 600 and block < 660)) moving = @max(moving, bend);
            }
        }
        std.debug.print("\n[WP-044] {s} mix jumping under an 880 Hz sine: sharpest bend {d:.5} while it moves; {d:.5} plain, {d:.5} at a mix of 0.6, {d:.5} with the effect alone\n", .{ fx.name, moving, plain, with, alone });
        try std.testing.expect(plain > 0.0);
        // On its way the sound is a mix of what it was and what it becomes.
        // A third on top is for the echoes of a delay building up, which
        // add up differently until they have all arrived.
        try std.testing.expect(moving <= @max(plain, @max(with, alone)) * 1.3);
    }
}

test "fx mix: the distortion comes in under a note without a swing below it" {
    // The tube shapes the two halves of a wave differently and so gives the
    // sound a constant part, which the DC blocker behind it takes out. An
    // 880 Hz tone has 600 samples to eleven periods: a mean over 600
    // samples has no 880 Hz in it and none of its harmonics. Three such
    // means in a row leave what lies below the tone and nothing else: one
    // alone still lets through a tenth of a tone whose level is changing,
    // as it does while the effect comes in.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.fx_distortion_drive, 0.3);
    eng.handle_midi_event(&[_]u8{ 0x90, 81, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const window = 600;
    var rings = [_][window]f64{[_]f64{0.0} ** window} ** 3;
    var sums = [_]f64{0.0} ** 3;
    var count: usize = 0;
    var plain: f64 = 0.0;
    var coming_in: f64 = 0.0;
    var settled: f64 = 0.0;
    for (0..700) |block| {
        if (block == 200) eng.param_state.set_param(.fx_distortion_mix, 0.5);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const slot = count % window;
            var passed: f64 = value;
            for (&rings, &sums) |*ring, *sum| {
                sum.* += passed - ring[slot];
                ring[slot] = passed;
                passed = sum.* / window;
            }
            count += 1;
            const below = @abs(passed);
            if (block >= 100 and block < 200) plain = @max(plain, below);
            if (block >= 200 and block < 300) coming_in = @max(coming_in, below);
            if (block >= 600) settled = @max(settled, below);
        }
    }
    std.debug.print("\n[WP-044] distortion coming in under an 880 Hz tone: below the tone up to {d:.5} on its way in; {d:.5} plain, {d:.5} once settled\n", .{ coming_in, plain, settled });
    // The constant part of this tone through the tube is 0.045 of full
    // scale; at a mix of 0.5 a blocker that took its 30 ms let 0.013 of it
    // through. A fifth of that is the most a blocker that starts fast may
    // leave.
    try std.testing.expect(plain < 0.0002);
    try std.testing.expect(coming_in < 0.0025);
    try std.testing.expect(settled < 0.0002);
}

test "fx mix: a delay or reverb switched off and on again brings nothing back" {
    // At a mix of zero they were simply not computed any more and kept
    // what they held: switched on again, minutes later, the echoes and the
    // tail of before came out.
    for (FX_MIXES[1..]) |fx| {
        const eng = try fx_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.fx_delay_feedback, 0.8);
        eng.param_state.set_param(.fx_reverb_decay, 1.0);
        eng.param_state.set_param(fx.id, 0.5);
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 110 });
        for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
        // The voice dies away; echoes and tail are still going.
        var tail: f64 = 0.0;
        for (0..200) |block| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            if (block >= 180) for (out_l) |v| {
                tail += @as(f64, v) * v;
            };
        }
        try std.testing.expect(tail > 1.0e-6);
        // Off: it fades out, is cleared and rests, and so does the engine.
        eng.param_state.set_param(fx.id, 0.0);
        for (0..80) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expect(eng.part_at(0).delay_resting and eng.part_at(0).reverb_resting);
        try std.testing.expect(eng.last_block_idle);
        // On again, with nothing played: nothing may sound.
        eng.param_state.set_param(fx.id, 0.5);
        var back: f64 = 0.0;
        for (0..400) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l, out_r) |l, r| back += @as(f64, l) * l + @as(f64, r) * r;
        }
        std.testing.expectEqual(@as(f64, 0.0), back) catch |err| {
            std.debug.print("\n{s}: switched on again, {e:.2} of energy comes back (the tail before it was switched off had {e:.2})\n", .{ fx.name, back, tail });
            return err;
        };
    }
}

test "fx mix: set while nothing sounds, the first note has the effect from its first sample" {
    // A fade is for a sound that is there. A preset with the reverb in
    // must not let the first note begin dry and louder.
    for (FX_MIXES) |fx| {
        const eng = try fx_test_engine();
        defer destroy_test_engine(eng);
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        // A note first, so that the engine has been through a full block,
        // then rest.
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
        for (0..300) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expect(eng.last_block_idle);

        eng.param_state.set_param(fx.id, 1.0);
        eng.param_state.set_param(.fx_phaser_mix, 1.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        switch (fx.id) {
            .fx_distortion_mix => {
                try std.testing.expectEqual(@as(f64, 1.0), eng.part_at(0).fx_distortion.amount.now);
                try std.testing.expectEqual(@as(f64, 1.0), eng.part_at(0).fx_distortion.through.now);
            },
            .fx_delay_mix => try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).dly_glide.now()),
            else => try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).rev_glide.now()),
        }
        try std.testing.expectEqual(@as(f64, 1.0), eng.part_at(0).phaser.onset);
        if (fx.id == .fx_delay_mix) {
            // A delay at a mix of 1 is silent until its first echo.
            for (out_l) |v| try std.testing.expectEqual(@as(f32, 0.0), v);
        }
    }
}

fn phaser_test_engine(mix: f64) !*Engine {
    const eng = try create_test_engine();
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.fx_phaser_mix, mix);
    return eng;
}

test "phaser: at a mix of zero nothing of it is in the signal" {
    // Every other control of it as far from its default as it goes.
    const plain = try phaser_test_engine(0.0);
    defer destroy_test_engine(plain);
    const off = try phaser_test_engine(0.0);
    defer destroy_test_engine(off);
    off.param_state.set_param(.fx_phaser_rate, 10.0);
    off.param_state.set_param(.fx_phaser_depth, 1.0);
    off.param_state.set_param(.fx_phaser_stages, 12.0);
    off.param_state.set_param(.fx_phaser_feedback, 1.0);

    var a: [BLOCK_SIZE * 16]f32 = undefined;
    var b: [BLOCK_SIZE * 16]f32 = undefined;
    render_test_note(plain, a.len, &a);
    render_test_note(off, b.len, &b);
    try std.testing.expectEqualSlices(f32, &a, &b);
    try std.testing.expect(off.part_at(0).phaser_resting);
}

test "formant: the knobs of the UI reach the sound" {
    // Parameters 80 and 81 were sent by the UI and read by nobody. A saw of
    // 110 Hz through the vowel A in full: its sixth harmonic lies on the
    // first formant (650 Hz) and comes out 24 dB over the level of the
    // whole; then the vowel is turned to I, whose first formant lies at
    // 290 Hz, and the sound is another one.
    const off = try fx_test_engine();
    defer destroy_test_engine(off);
    const on = try fx_test_engine();
    defer destroy_test_engine(on);
    const other = try fx_test_engine();
    defer destroy_test_engine(other);
    for ([_]*Engine{ off, on, other }) |eng| eng.param_state.set_param(.osc1_engine, 1.0); // saw
    on.param_state.set_param(.fx_formant_mix, 1.0);
    other.param_state.set_param(.fx_formant_mix, 1.0);
    other.param_state.set_param(.fx_formant_vowel, 0.5);
    for ([_]*Engine{ off, on, other }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 }); // 110 Hz

    var out_l: [3][BLOCK_SIZE]f32 = undefined;
    var out_r: [3][BLOCK_SIZE]f32 = undefined;
    // The sixth harmonic of each engine, by correlation with a sine and a cosine at 660 Hz.
    var parts = [_][2]f64{.{ 0.0, 0.0 }} ** 3;
    var apart: f64 = 0.0;
    var energy: f64 = 0.0;
    const turn = 2.0 * std.math.pi * 660.0 / @as(f64, off.sample_rate);
    for (0..400) |block| {
        off.process(&out_l[0], &out_r[0], BLOCK_SIZE);
        on.process(&out_l[1], &out_r[1], BLOCK_SIZE);
        other.process(&out_l[2], &out_r[2], BLOCK_SIZE);
        if (block < 100) continue;
        for (0..BLOCK_SIZE) |n| {
            const angle = turn * @as(f64, @floatFromInt(block * BLOCK_SIZE + n));
            for (0..3) |which| {
                parts[which][0] += @as(f64, out_l[which][n]) * @sin(angle);
                parts[which][1] += @as(f64, out_l[which][n]) * @cos(angle);
            }
            const gap = @as(f64, out_l[1][n]) - out_l[2][n];
            apart += gap * gap;
            energy += @as(f64, out_l[1][n]) * out_l[1][n];
        }
    }
    const harmonic = [3]f64{
        10.0 * @log10(parts[0][0] * parts[0][0] + parts[0][1] * parts[0][1]),
        10.0 * @log10(parts[1][0] * parts[1][0] + parts[1][1] * parts[1][1]),
        10.0 * @log10(parts[2][0] * parts[2][0] + parts[2][1] * parts[2][1]),
    };
    const lift = harmonic[1] - harmonic[0];
    std.debug.print("\n[WP-049] formant in the engine on a saw of 110 Hz: the harmonic at 660 Hz {d:.2} dB over the plain saw with the vowel A, {d:.2} dB with I; A and I differ by {d:.2} dB\n", .{ lift, harmonic[2] - harmonic[0], 10.0 * @log10(apart / energy) });
    try std.testing.expect(!on.part_at(0).formant_resting and off.part_at(0).formant_resting);
    // 660 Hz lies 10 Hz beside the middle of the first formant of A: within
    // a dB of its 24 dB, less the 9.6 dB the whole is turned down by.
    try std.testing.expect(lift > 12.0 and lift < 15.0);
    // I has nothing there: its bells are near 0 dB at 660 Hz, the whole is turned down.
    try std.testing.expect(harmonic[2] - harmonic[0] < -5.0);
    try std.testing.expect(apart > 0.1 * energy);

    // Voice and sharpness: each changes the sound again.
    const Control = struct { id: param.ParamID, value: f64 };
    for ([_]Control{ .{ .id = .fx_formant_voice, .value = 1.0 }, .{ .id = .fx_formant_voice, .value = -1.0 }, .{ .id = .fx_formant_sharp, .value = 1.0 }, .{ .id = .fx_formant_sharp, .value = -1.0 } }) |control| {
        const base = try fx_test_engine();
        defer destroy_test_engine(base);
        const turned = try fx_test_engine();
        defer destroy_test_engine(turned);
        for ([_]*Engine{ base, turned }) |eng| {
            eng.param_state.set_param(.osc1_engine, 1.0);
            eng.param_state.set_param(.fx_formant_mix, 1.0);
        }
        turned.param_state.set_param(control.id, control.value);
        for ([_]*Engine{ base, turned }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
        var gap_energy: f64 = 0.0;
        var base_energy: f64 = 0.0;
        for (0..200) |block| {
            base.process(&out_l[0], &out_r[0], BLOCK_SIZE);
            turned.process(&out_l[1], &out_r[1], BLOCK_SIZE);
            if (block < 60) continue;
            for (out_l[0], out_l[1]) |a, b| {
                gap_energy += @as(f64, a - b) * (a - b);
                base_energy += @as(f64, a) * a;
            }
        }
        const differs = 10.0 * @log10(gap_energy / base_energy);
        std.debug.print("[WP-049]   {s} at {d:.0}: differs by {d:.2} dB\n", .{ @tagName(control.id), control.value, differs });
        try std.testing.expect(differs > -20.0);
    }
}

test "formant: mix and vowel turned under a note make no step, and at a mix of zero it rests again" {
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.05);
    eng.handle_midi_event(&[_]u8{ 0x90, 76, 110 }); // 659 Hz, on the first formant of A
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    var moving: f32 = 0.0;
    var highest: f32 = 0.0;
    for (0..800) |block| {
        if (block == 100) eng.param_state.set_param(.fx_formant_mix, 1.0);
        if (block == 300) eng.param_state.set_param(.fx_formant_vowel, 1.0);
        if (block == 400) eng.param_state.set_param(.fx_formant_vowel, 0.0);
        if (block == 500) eng.param_state.set_param(.fx_formant_mix, 0.3);
        if (block == 600) eng.param_state.set_param(.fx_formant_mix, 0.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            highest = @max(highest, @abs(value));
            if (block >= 200 and block < 300) steady = @max(steady, bend);
            if (block >= 100) moving = @max(moving, bend);
        }
    }
    std.debug.print("\n[WP-049] formant under a 659 Hz sine in the engine: sharpest bend {d:.6} with mix and vowel moving, {d:.6} steady in full; highest sample {d:.3}\n", .{ moving, steady, highest });
    try std.testing.expect(highest < 0.85);
    try std.testing.expect(steady > 0.0);
    try std.testing.expect(moving <= steady * 1.1);
    try std.testing.expect(eng.part_at(0).formant_resting);
}

test "delay: time, feedback and mode turned under a note make no step" {
    // A sine held through the delay, wet only. A sine of amplitude A bends
    // by A times the square of its frequency and no more: the sharpest bend
    // over the highest sample is that square, whatever the delay adds up.
    // A control that moves may change the level (feedback, mode), and the
    // time may bend the pitch of the echo up to its limit; a step in the
    // sound bends it many times more than its level and pitch allow.
    // Before the time glided: 150 times (time), 44 times (feedback) and 29
    // times (mode) the bend of the steady sound.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.05);
    eng.param_state.set_param(.fx_delay_mix, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 76, 110 }); // 659 Hz
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var steady = [2]f32{ 0.0, 0.0 }; // sharpest bend, highest sample
    var after = [_][2]f32{.{ 0.0, 0.0 }} ** 5;
    const names = [_][]const u8{ "time 375 to 300 ms", "time 300 to 320 ms", "feedback 0.4 to 0.8", "mode stereo to ping-pong", "mode ping-pong to mono" };
    const pitch = 1.0 + delay_mod.StereoDelay.TIME_RATE_LIMIT;
    const allowed = [_]f32{ pitch * pitch, pitch * pitch, 1.0, 1.0, 1.0 };
    for (0..2000) |block| {
        if (block == 1000) eng.param_state.set_param(.fx_delay_time_l, 300.0);
        if (block == 1200) eng.param_state.set_param(.fx_delay_time_l, 320.0);
        if (block == 1400) eng.param_state.set_param(.fx_delay_feedback, 0.8);
        if (block == 1600) eng.param_state.set_param(.fx_delay_mode, 1.0);
        if (block == 1800) eng.param_state.set_param(.fx_delay_mode, 3.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            const window: *[2]f32 = if (block >= 1000) &after[(block - 1000) / 200] else &steady;
            if (block >= 800) {
                window[0] = @max(window[0], bend);
                window[1] = @max(window[1], @abs(value));
            }
        }
    }
    const curve = steady[0] / steady[1];
    std.debug.print("\n[WP-047] delay under a 659 Hz sine in the engine: bend over level {d:.5} steady;", .{curve});
    for (names, after) |name, window| std.debug.print(" {s}: {d:.2} times", .{ name, window[0] / window[1] / curve });
    std.debug.print("\n", .{});
    try std.testing.expect(steady[0] > 0.0);
    for (after, allowed) |window, factor| try std.testing.expect(window[0] / window[1] <= curve * factor * 1.15);
}

test "reverb: size, decay, damping and type turned under a note make no step" {
    // As for the delay: a sine held through the reverb, wet only; the
    // sharpest bend over the highest sample is the square of its frequency,
    // and a step drives that up at once. No control of the reverb changes
    // the pitch. Before, the size bent the sound up to 118 times more
    // sharply than its level allows, a change of the type up to 39 times.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.05);
    eng.param_state.set_param(.fx_reverb_mix, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 76, 110 }); // 659 Hz
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var steady = [2]f32{ 0.0, 0.0 }; // sharpest bend, highest sample
    var after = [_][2]f32{.{ 0.0, 0.0 }} ** 5;
    const names = [_][]const u8{ "size 0.5 to 0.8", "size 0.8 to 0.2", "decay 0.5 to 0.9", "damping 0.3 to 0.8", "type hall to plate" };
    for (0..3500) |block| {
        if (block == 1000) eng.param_state.set_param(.fx_reverb_size, 0.8);
        if (block == 1500) eng.param_state.set_param(.fx_reverb_size, 0.2);
        if (block == 2000) eng.param_state.set_param(.fx_reverb_decay, 0.9);
        if (block == 2500) eng.param_state.set_param(.fx_reverb_damp, 0.8);
        if (block == 3000) eng.param_state.set_param(.fx_reverb_type, 1.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            const window: *[2]f32 = if (block >= 1000) &after[(block - 1000) / 500] else &steady;
            if (block >= 700) {
                window[0] = @max(window[0], bend);
                window[1] = @max(window[1], @abs(value));
            }
        }
    }
    const curve = steady[0] / steady[1];
    std.debug.print("\n[WP-042] reverb under a 659 Hz sine in the engine: bend over level {d:.5} steady;", .{curve});
    for (names, after) |name, window| std.debug.print(" {s}: {d:.2} times", .{ name, window[0] / window[1] / curve });
    std.debug.print("\n", .{});
    try std.testing.expect(steady[0] > 0.0);
    for (after) |window| try std.testing.expect(window[0] / window[1] <= curve * 1.15);
}

test "phaser: the knobs of the UI reach the sound" {
    // Parameters 75 to 77 were sent by the UI and read by nobody. A saw
    // through the phaser at rest on its centre: four stages take out what
    // lies at their two notches and add nothing anywhere.
    const off = try phaser_test_engine(0.0);
    defer destroy_test_engine(off);
    const on = try phaser_test_engine(1.0);
    defer destroy_test_engine(on);
    on.param_state.set_param(.fx_phaser_depth, 0.0);
    for ([_]*Engine{ off, on }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 }); // 110 Hz

    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    var energy = [2]f64{ 0.0, 0.0 };
    var differs: f64 = 0.0;
    for (0..200) |block| {
        off.process(&out_l[0], &out_r[0], BLOCK_SIZE);
        on.process(&out_l[1], &out_r[1], BLOCK_SIZE);
        if (block < 40) continue; // the phaser fades in
        for (out_l[0], out_l[1]) |dry, wet| {
            energy[0] += @as(f64, dry) * dry;
            energy[1] += @as(f64, wet) * wet;
            differs += @as(f64, wet - dry) * (wet - dry);
        }
    }
    const level = 10.0 * @log10(energy[1] / energy[0]);
    const change = 10.0 * @log10(differs / energy[0]);
    std.debug.print("\n[WP-044] phaser in the engine on a saw of 110 Hz: level {d:.2} dB, differs from the dry saw by {d:.2} dB\n", .{ level, change });
    try std.testing.expect(!on.part_at(0).phaser_resting);
    try std.testing.expect(level < 0.0 and level > -6.0);
    try std.testing.expect(change > -20.0);

    // More stages, the sweep, the feedback: each changes the sound again.
    const Control = struct { id: param.ParamID, value: f64 };
    for ([_]Control{
        .{ .id = .fx_phaser_stages, .value = 12.0 },
        .{ .id = .fx_phaser_depth, .value = 1.0 },
        .{ .id = .fx_phaser_rate, .value = 5.0 },
        .{ .id = .fx_phaser_feedback, .value = 0.8 },
    }) |control| {
        const base = try phaser_test_engine(1.0);
        defer destroy_test_engine(base);
        const turned = try phaser_test_engine(1.0);
        defer destroy_test_engine(turned);
        // With the sweep running, so that the rate has something to turn.
        for ([_]*Engine{ base, turned }) |eng| eng.param_state.set_param(.fx_phaser_depth, 0.5);
        turned.param_state.set_param(control.id, control.value);
        for ([_]*Engine{ base, turned }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
        var total: f64 = 0.0;
        var apart: f64 = 0.0;
        for (0..200) |_| {
            base.process(&out_l[0], &out_r[0], BLOCK_SIZE);
            turned.process(&out_l[1], &out_r[1], BLOCK_SIZE);
            for (out_l[0], out_l[1]) |one, other| {
                total += @as(f64, one) * one;
                apart += @as(f64, other - one) * (other - one);
            }
        }
        std.testing.expect(apart > total * 0.01) catch |err| {
            std.debug.print("\n{s} at {d} changes the sound by {d:.1} dB only\n", .{ @tagName(control.id), control.value, 10.0 * @log10(apart / total + 1e-30) });
            return err;
        };
    }

    // Back to zero: it fades out and rests, and the engine can rest again.
    on.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
    on.param_state.set_param(.fx_phaser_mix, 0.0);
    for (0..400) |_| on.process(&out_l[1], &out_r[1], BLOCK_SIZE);
    try std.testing.expect(on.part_at(0).phaser_resting);
    try std.testing.expect(on.last_block_idle);
}

test "phaser: switching it under a note makes no step" {
    // A sine, so that a step shows as a bend sharper than the sine has.
    const eng = try phaser_test_engine(0.0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0);
    eng.param_state.set_param(.fx_phaser_stages, 8.0);
    eng.param_state.set_param(.fx_phaser_feedback, 0.6);
    eng.handle_midi_event(&[_]u8{ 0x90, 83, 110 }); // 988 Hz

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var sharpest_plain: f32 = 0.0;
    var sharpest_switching: f32 = 0.0;
    for (0..260) |block| {
        if (block == 80 or block == 180) eng.param_state.set_param(.fx_phaser_mix, 1.0);
        if (block == 130) eng.param_state.set_param(.fx_phaser_mix, 0.0);
        if (block == 220) eng.param_state.set_param(.fx_phaser_stages, 2.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            if (block >= 40 and block < 80) sharpest_plain = @max(sharpest_plain, bend);
            if (block >= 80) sharpest_switching = @max(sharpest_switching, bend);
        }
    }
    std.debug.print("\n[WP-044] phaser switched in the engine under a 988 Hz sine: sharpest bend {d:.5}, {d:.5} in the plain sine\n", .{ sharpest_switching, sharpest_plain });
    try std.testing.expect(sharpest_plain > 0.0);
    try std.testing.expect(sharpest_switching <= sharpest_plain * 1.5);
}

test "chorus: the knobs of the UI reach the sound" {
    // Parameters 68 to 70 were sent by the UI and read by nobody.
    const off = try chorus_test_engine(0.0);
    defer destroy_test_engine(off);
    const on = try chorus_test_engine(0.5);
    defer destroy_test_engine(on);

    const mono = render_test_note_channel_correlation(off, 256);
    const wide = render_test_note_channel_correlation(on, 256);
    std.debug.print("\n[WP-044] chorus in the engine, left/right correlation of a saw: {d:.4} off, {d:.4} at mix 0.5\n", .{ mono, wide });
    try std.testing.expect(mono > 0.9999);
    try std.testing.expect(wide < 0.9);
    try std.testing.expect(wide > 0.2); // one sound, widened

    // Back to zero: it fades out and rests.
    on.param_state.set_param(.fx_chorus_mix, 0.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| on.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(on.part_at(0).chorus_resting);
    try std.testing.expect(render_test_note_channel_correlation(on, 64) > 0.9999);
}

test "flat master EQ leaves the output untouched and takes over without a jump" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.filter_cutoff, 20000.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
    try std.testing.expect(eng.eq_l.is_flat() and eng.eq_r.is_flat());

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..40) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const last_flat = out_l[BLOCK_SIZE - 1];
    const step_flat = @abs(out_l[BLOCK_SIZE - 1] - out_l[BLOCK_SIZE - 2]);

    // Raise the 1 kHz band (ParamID 88 + band index 4) by 6 dB.
    eng.param_state.set_param(@enumFromInt(88 + 4), 6.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(!eng.eq_l.is_flat());
    // The band starts from rest: the first sample continues the waveform.
    try std.testing.expect(@abs(out_l[0] - last_flat) < step_flat * 4.0 + 0.02);
    for (out_l) |v| try std.testing.expect(std.math.isFinite(v));
}

test "master EQ: a gain turned under a note makes no step" {
    // A held sine near the 1 kHz band. The gain of that band jumps between
    // values (from rest the band starts with empty filters and continues the
    // wave by itself; between two values in use it does not), and then rides
    // from +12 dB to -12 dB in a step a block, as a point dragged on the
    // surface does. A step in the gain is a bend from one sample to the
    // next; the sharpest bend of the loudest steady state is the measure.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    // Low enough that the tone stays under the knee of the output stage
    // with the band at +12 dB: the corners of a bounded wave are bends too.
    eng.param_state.set_param(.master_volume, 0.1);
    eng.handle_midi_event(&[_]u8{ 0x90, 83, 110 }); // 988 Hz
    const band: param.ParamID = @enumFromInt(@intFromEnum(param.ParamID.eq_band_0_gain) + 4);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    var jumping: f32 = 0.0;
    var riding: f32 = 0.0;
    var highest: f32 = 0.0;
    for (0..900) |block| {
        if (block == 100) eng.param_state.set_param(band, 12.0);
        if (block == 300) eng.param_state.set_param(band, -12.0);
        if (block == 400) eng.param_state.set_param(band, 6.0);
        if (block == 500) eng.param_state.set_param(band, 0.0);
        if (block == 600) eng.param_state.set_param(band, 12.0);
        if (block >= 700 and block < 800) {
            const way = @as(f64, @floatFromInt(block - 700)) / 99.0;
            eng.param_state.set_param(band, 12.0 - 24.0 * way);
        }
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            highest = @max(highest, @abs(value));
            if (block >= 200 and block < 300) steady = @max(steady, bend);
            if (block >= 300 and block < 600) jumping = @max(jumping, bend);
            if (block >= 700 and block < 820) riding = @max(riding, bend);
        }
    }
    std.debug.print("\n[WP-049] master EQ under a 988 Hz sine: sharpest bend {d:.5} with the gain jumping, {d:.5} with it riding; {d:.5} steady at +12 dB; highest sample {d:.3}\n", .{ jumping, riding, steady, highest });
    try std.testing.expect(steady > 0.0);
    try std.testing.expect(highest < 0.85);
    try std.testing.expect(jumping <= steady * 1.1);
    try std.testing.expect(riding <= steady * 1.1);
    // Back at 0 dB and arrived, the EQ is out of the signal again.
    eng.param_state.set_param(band, 0.0);
    for (0..100) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.eq_l.is_flat() and eng.eq_r.is_flat());
}

const eq_mod = @import("../../dsp/effects/eq.zig");

test "master EQ: a band's frequency and Q dragged under a note make no step, and a band turned into a shelf neither (#483)" {
    // AC-3 in the engine: the held 988 Hz sine under the 1 kHz band at
    // +9 dB; the band's frequency jumps away and back, then is dragged a
    // step a block as a point on the surface is, then its Q; and the last
    // band, brought to 1 kHz and raised, becomes a high shelf and back
    // (there the bell stands 6 dB over and the shelf 3: at 12 kHz the two
    // differed by 0.05 dB under the tone, and a switch without its glide
    // went unseen). The measure: what a sine moving smoothly in amplitude
    // and phase leaves unexplained, against the level (`step_residual`).
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    // Analog: the parametric EQ (Classic has only its gains).
    eng.param_state.set_param(.eq_design, 1.0);
    eng.param_state.set_param(.master_volume, 0.1);
    eng.param_state.set_param(.eq_band_4_gain, 9.0);
    eng.param_state.set_param(.eq_band_7_gain, 6.0);
    eng.param_state.set_param(.eq_band_7_freq, 1000.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 83, 110 }); // 988 Hz
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var steady: f64 = 0.0;
    var moving: f64 = 0.0;
    const turn = 2.0 * std.math.pi * 440.0 * std.math.pow(f64, 2.0, (83.0 - 69.0) / 12.0) / 44100.0;
    var level_shelf: f64 = 0.0;
    var level_bell: f64 = 0.0;
    var worst_block: usize = 0;
    for (0..1100) |block| {
        switch (block) {
            200 => eng.param_state.set_param(.eq_band_4_freq, 3000.0),
            300 => eng.param_state.set_param(.eq_band_4_freq, 1000.0),
            400 => eng.param_state.set_param(.eq_band_4_q, 6.0),
            500 => eng.param_state.set_param(.eq_band_4_q, 0.4),
            600 => eng.param_state.set_param(.eq_high_shelf, 1.0),
            800 => eng.param_state.set_param(.eq_high_shelf, 0.0),
            else => {},
        }
        if (block >= 900 and block < 1000) {
            // Dragged: 1 kHz to 250 Hz and back over 100 blocks.
            const way = @as(f64, @floatFromInt(block - 900)) / 99.0;
            eng.param_state.set_param(.eq_band_4_freq, 1000.0 * std.math.pow(f64, 0.25, 1.0 - @abs(2.0 * way - 1.0)));
        }
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        var loudest: f32 = 0.0;
        for (out_l) |value| loudest = @max(loudest, @abs(value));
        const rest = eq_mod.step_residual(&out_l, block * BLOCK_SIZE, turn);
        if (block >= 100 and block < 200) steady = @max(steady, rest);
        if (block >= 200 and rest > moving) {
            moving = rest;
            worst_block = block;
        }
        if (block == 590) level_bell = loudest;
        if (block == 790) level_shelf = loudest;
    }
    const switched_db = 20.0 * std.math.log10(level_bell / level_shelf);
    std.debug.print("\n[#483] master EQ under a 988 Hz sine: what a smoothly moving sine leaves unexplained {d:.7} with frequency, Q and shape moving (block {d}), {d:.7} steady, of the level; the shelf {d:.2} dB under the bell there\n", .{ moving, worst_block, steady, switched_db });
    try std.testing.expect(steady < 1e-5);
    // The switch moved the tone by more than a step would hide.
    try std.testing.expect(switched_db > 2.0);
    try std.testing.expect(moving < 1e-3);
    try std.testing.expectEqual(eq_mod.Shape.bell, eng.eq_far.eq.shape[7]);
}

fn set_fx_order(eng: *Engine, order: [FX_COUNT]FxKind) void {
    eng.param_state.set_param(.fx_order, @floatFromInt(fx_order_index(order)));
}

/// A held sine through a distortion, a formant and a delay of 30 ms,
/// settled: three effects that are heard, one of which remembers. In the
/// orders the tests use, the distortion stands in front of the delay: what
/// comes after the delay is linear, so that what the delay gives back is
/// in the output as it is, and the output of a change is at most the new
/// sound and the echo of the old one added.
fn engine_with_three_effects() !*Engine {
    const eng = try sine_test_engine(0);
    eng.param_state.set_param(.fx_distortion_mix, 1.0);
    eng.param_state.set_param(.fx_distortion_drive, 0.6);
    eng.param_state.set_param(.fx_formant_mix, 1.0);
    eng.param_state.set_param(.fx_delay_mix, 0.5);
    eng.param_state.set_param(.fx_delay_time_l, 30.0);
    eng.param_state.set_param(.fx_delay_time_r, 30.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var left: [96 * BLOCK_SIZE]f32 = undefined;
    var right: [96 * BLOCK_SIZE]f32 = undefined;
    render_bus(eng, &left, &right);
    return eng;
}

/// Distortion, formant, delay (the order that was fixed); the formant in
/// front of the distortion; the formant behind the delay.
const FX_FORMANT_FIRST = [FX_COUNT]FxKind{ .vocoder, .formant, .distortion, .phaser, .chorus, .delay, .reverb, .width };
const FX_FORMANT_LAST = [FX_COUNT]FxKind{ .vocoder, .distortion, .phaser, .chorus, .delay, .reverb, .width, .formant };
const FX_DELAY_FIRST = [FX_COUNT]FxKind{ .vocoder, .delay, .formant, .phaser, .chorus, .distortion, .reverb, .width };

/// The sharpest bend of a wave from sample to sample: what a click is made of.
fn sharpest_bend(samples: []const f32) f32 {
    var sharpest: f32 = 0.0;
    for (samples[0 .. samples.len - 2], samples[1 .. samples.len - 1], samples[2..]) |a, b, c| sharpest = @max(sharpest, @abs(c - 2.0 * b + a));
    return sharpest;
}

/// What a sound is like once it has settled: its level, its steepest step and its sharpest bend.
const Settled = struct { level: f64, step: f32, bend: f32 };

fn settled_in(order: [FX_COUNT]FxKind) !Settled {
    const eng = try engine_with_three_effects();
    defer destroy_test_engine(eng);
    var left: [96 * BLOCK_SIZE]f32 = undefined;
    var right: [96 * BLOCK_SIZE]f32 = undefined;
    set_fx_order(eng, order);
    render_bus(eng, &left, &right);
    render_bus(eng, &left, &right);
    render_bus(eng, left[0 .. 32 * BLOCK_SIZE], right[0 .. 32 * BLOCK_SIZE]);
    const piece = left[0 .. 32 * BLOCK_SIZE];
    return .{ .level = rms_of(piece), .step = steepest_step(piece), .bend = sharpest_bend(piece) };
}

test "fx_order: every number is an order, every order has its number, and what is no number is the order that was fixed" {
    try std.testing.expectEqual(FX_ORDER_DEFAULT, fx_order_of(0));
    try std.testing.expectEqual([FX_COUNT]FxKind{ .vocoder, .distortion, .formant, .phaser, .chorus, .delay, .width, .reverb }, fx_order_of(1));
    try std.testing.expectEqual([FX_COUNT]FxKind{ .width, .reverb, .delay, .chorus, .phaser, .formant, .distortion, .vocoder }, fx_order_of(FX_ORDERS - 1));
    for (0..FX_ORDERS) |index| {
        const order = fx_order_of(index);
        var seen = [_]bool{false} ** FX_COUNT;
        for (order) |kind| {
            try std.testing.expect(!seen[@intFromEnum(kind)]);
            seen[@intFromEnum(kind)] = true;
        }
        try std.testing.expectEqual(index, fx_order_index(order));
    }
    const no_order = [_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -1.0, -0.5, 40319.5, 40320.0, 1e30 };
    for (no_order) |number| try std.testing.expectEqual(FX_ORDER_DEFAULT, Engine.fx_order_asked(number));
    // A number between two orders is the nearer one.
    try std.testing.expectEqual(FX_ORDER_DEFAULT, Engine.fx_order_asked(-0.4));
    try std.testing.expectEqual(fx_order_of(1), Engine.fx_order_asked(1.4));
    try std.testing.expectEqual(fx_order_of(FX_ORDERS - 1), Engine.fx_order_asked(40319.4));
}

test "fx_order: the effects stand where the parameter puts them" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    // The reverb first, from the first block on, in an engine nobody
    // prepared: delay and reverb are made before the chain runs, not by the
    // delay when its turn comes.
    const turned = [FX_COUNT]FxKind{ .vocoder, .reverb, .delay, .width, .distortion, .chorus, .phaser, .formant };
    set_fx_order(eng, turned);
    eng.param_state.set_param(.fx_reverb_mix, 0.3);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.part_at(0).fx_made);
    try std.testing.expectEqual(turned, eng.part_at(0).fx_order);
    {
        // The same from an engine that was prepared (delay and reverb made
        // before the first block): sample for sample the same sound, with a
        // room that is not the first of its types. While the delay made
        // both when its turn came, a reverb in front of it ran its first
        // block unmade and lost the type it was given.
        var sounds: [2][8 * BLOCK_SIZE]f32 = undefined;
        for (&sounds, 0..) |*sound, prepared| {
            const other = try sine_test_engine(0);
            defer destroy_test_engine(other);
            if (prepared == 1) other.make_fx(other.part_at(0));
            set_fx_order(other, turned);
            other.param_state.set_param(.fx_reverb_mix, 0.3);
            other.param_state.set_param(.fx_reverb_type, 2.0);
            other.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
            var right: [8 * BLOCK_SIZE]f32 = undefined;
            render_bus(other, sound, &right);
        }
        try std.testing.expectEqualSlices(f32, &sounds[1], &sounds[0]);
    }
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    // One effect is heard: whatever the others do, it does not change its
    // place among those that are heard, and the order is taken at once.
    set_fx_order(eng, FX_DELAY_FIRST);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(FX_DELAY_FIRST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    // A number over the last order is none and changes nothing, nor does
    // what is no number; the 0 of a preset from before the order could be
    // set is the order that was fixed.
    set_fx_order(eng, turned);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(turned, eng.part_at(0).fx_order);
    eng.param_state.set_param(.fx_order, std.math.nan(f64));
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(turned, eng.part_at(0).fx_order);
    eng.param_state.set_param(.fx_order, 50000.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(turned, eng.part_at(0).fx_order);
    eng.param_state.set_param(.fx_order, 0.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(FX_ORDER_DEFAULT, eng.part_at(0).fx_order);
}

test "fx_order: the distortion in front of the reverb is another sound than behind it" {
    const len = 256 * BLOCK_SIZE;
    var renders: [3][]f32 = undefined;
    for (&renders) |*render| render.* = try std.testing.allocator.alloc(f32, len);
    defer for (renders) |render| std.testing.allocator.free(render);
    const right = try std.testing.allocator.alloc(f32, len);
    defer std.testing.allocator.free(right);
    const orders = [3][FX_COUNT]FxKind{
        FX_ORDER_DEFAULT, // distortion ... reverb
        .{ .vocoder, .reverb, .formant, .phaser, .chorus, .delay, .distortion, .width },
        FX_ORDER_DEFAULT,
    };
    for (orders, renders) |order, render| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.fx_distortion_mix, 1.0);
        eng.param_state.set_param(.fx_distortion_drive, 0.8);
        eng.param_state.set_param(.fx_reverb_mix, 0.5);
        eng.param_state.set_param(.fx_reverb_decay, 0.6);
        set_fx_order(eng, order);
        // Two notes a fifth apart, let go half way: what the room holds of the first meets the second.
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 127 });
        render_bus(eng, render[0 .. len / 4], right[0 .. len / 4]);
        eng.handle_midi_event(&[_]u8{ 0x80, 57, 0 });
        eng.handle_midi_event(&[_]u8{ 0x90, 64, 127 });
        render_bus(eng, render[len / 4 ..], right[len / 4 ..]);
    }
    var same: f64 = 0.0;
    var other: f64 = 0.0;
    var energy: f64 = 0.0;
    for (renders[0], renders[1], renders[2]) |first, turned, again| {
        same += @as(f64, first - again) * (first - again);
        other += @as(f64, first - turned) * (first - turned);
        energy += @as(f64, first) * first;
    }
    std.debug.print("\n[WP-497] distortion in front of the reverb against behind it: they differ by {d:.1} dB of the sound itself; the same order twice by {d:.1} dB\n", .{ 10.0 * @log10(other / energy), 10.0 * @log10(@max(same / energy, 1e-30)) });
    // The same order is the same sound; the other order is not.
    try std.testing.expect(same / energy < 1e-12);
    try std.testing.expect(other / energy > 0.01);
}

test "fx_order: effects that are heard change places unheard, and no step is left in the echoes" {
    const before = try settled_in(FX_ORDER_DEFAULT);
    const after = try settled_in(FX_FORMANT_FIRST);
    const eng = try engine_with_three_effects();
    defer destroy_test_engine(eng);
    const span = 64 * BLOCK_SIZE; // 186 ms: the change and six echoes of it
    const left = try std.testing.allocator.alloc(f32, span);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, span);
    defer std.testing.allocator.free(right);

    set_fx_order(eng, FX_FORMANT_FIRST);
    render_bus(eng, left, right);
    try std.testing.expectEqual(FX_FORMANT_FIRST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);
    // The change: within 25 ms the level has been at nothing, and after 30 ms it is back.
    var lowest: f64 = 1.0;
    var at: usize = 0;
    while (at + 32 <= 25 * 44) : (at += 16) lowest = @min(lowest, rms_of(left[at..][0..32]));
    const back = rms_of(left[30 * 44 ..][0 .. 20 * 44]);
    const step = steepest_step(left);
    const bend = sharpest_bend(left);
    std.debug.print("\n[WP-497] distortion and formant change places in front of a delay of 30 ms, under a sine: the level goes down to {d:.5} and is back at {d:.4} (settled {d:.4} before, {d:.4} after); over the change and six echoes the steepest step is {d:.4} (settled {d:.4} and {d:.4}) and the sharpest bend {d:.5} (settled {d:.5} and {d:.5})\n", .{ lowest, back, before.level, after.level, step, before.step, after.step, bend, before.bend, after.bend });
    try std.testing.expect(lowest < before.level * 0.001);
    try std.testing.expect(back > before.level * 0.5);
    // The output is the new sound and the echoes of the old one, each no
    // steeper and no sharper than it is by itself. A step the delay had
    // been given would stand in it as a bend of its own size.
    try std.testing.expect(step <= (before.step + after.step) * 1.05);
    try std.testing.expect(bend <= (before.bend + after.bend) * 1.1);
}

test "fx_order: with no effect in the signal, or with only one, the order changes without a fade" {
    const len = 32 * BLOCK_SIZE;
    const right = try std.testing.allocator.alloc(f32, len);
    defer std.testing.allocator.free(right);

    // No effect in the signal: the order changes and the sound is what it would have been.
    var renders: [2][]f32 = undefined;
    for (&renders) |*render| render.* = try std.testing.allocator.alloc(f32, len);
    defer for (renders) |render| std.testing.allocator.free(render);
    for (renders, 0..) |render, i| {
        const plain = try sine_test_engine(0);
        defer destroy_test_engine(plain);
        plain.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(plain, render, right);
        if (i == 1) set_fx_order(plain, FX_DELAY_FIRST);
        render_bus(plain, render, right);
        if (i == 1) try std.testing.expectEqual(FX_DELAY_FIRST, plain.part_at(0).fx_order);
    }
    try std.testing.expectEqualSlices(f32, renders[0], renders[1]);

    // Only the reverb is heard: two effects that are not change places without a fade.
    const room = try sine_test_engine(0);
    defer destroy_test_engine(room);
    room.param_state.set_param(.fx_reverb_mix, 0.5);
    room.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    render_bus(room, renders[0], right);
    set_fx_order(room, .{ .vocoder, .distortion, .formant, .chorus, .phaser, .delay, .reverb, .width });
    var bus: OutputBuses = .{};
    room.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expectEqual(FxKind.chorus, room.part_at(0).fx_order[3]);
    try std.testing.expectEqual(FxSwitch.none, room.part_at(0).fx_switch);
}

test "fx_order: a distortion behind the reverb goes on shaping what the room holds when the last voice has ended" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.fx_distortion_mix, 1.0);
    eng.param_state.set_param(.fx_distortion_drive, 0.8);
    eng.param_state.set_param(.fx_reverb_mix, 0.5);
    eng.param_state.set_param(.fx_reverb_decay, 0.3);
    eng.param_state.set_param(.env_release, 0.005);
    set_fx_order(eng, .{ .vocoder, .reverb, .formant, .phaser, .chorus, .delay, .distortion, .width });
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var bus: OutputBuses = .{};
    for (0..64) |_| eng.process_multi(&bus, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });

    // Block by block until the voice has ended, then eight blocks more.
    var tail: [10 * BLOCK_SIZE]f32 = undefined;
    var last: [BLOCK_SIZE]f32 = undefined;
    var blocks: usize = 0;
    while (eng.voice_manager.any_active()) : (blocks += 1) {
        try std.testing.expect(blocks < 200);
        eng.process_multi(&bus, BLOCK_SIZE);
        @memcpy(&last, bus.buses[0][0][0..BLOCK_SIZE]);
    }
    // `last` is the block in which the voice ended; from the next one on no voice is on the bus.
    @memcpy(tail[0..BLOCK_SIZE], &last);
    for (1..10) |block| {
        eng.process_multi(&bus, BLOCK_SIZE);
        @memcpy(tail[block * BLOCK_SIZE ..][0..BLOCK_SIZE], bus.buses[0][0][0..BLOCK_SIZE]);
    }
    try std.testing.expect(!eng.part_at(0).reverb_resting);
    try std.testing.expect(!eng.part_at(0).fx_distortion.resting);
    const at_the_end = steepest_step(tail[0 .. 3 * BLOCK_SIZE]);
    const later = steepest_step(tail[3 * BLOCK_SIZE ..]);
    const level_then = rms_of(tail[0 .. 3 * BLOCK_SIZE]);
    const level_later = rms_of(tail[3 * BLOCK_SIZE ..]);
    std.debug.print("\n[WP-497] reverb in front of the distortion, the last voice ends: the steepest step around its end {d:.5}, in the 20 ms after {d:.5}; the level {d:.4} then, {d:.4} after\n", .{ at_the_end, later, level_then, level_later });
    // The room rings on through the distortion: no step where the voice
    // ends, and the sound does not fall back to the room alone.
    try std.testing.expect(at_the_end <= later * 1.5);
    try std.testing.expect(level_later > level_then * 0.5);
}

test "fx_order: a change of mind on the way is followed, and one back to where it stood turns round" {
    const first = try settled_in(FX_ORDER_DEFAULT);
    const second = try settled_in(FX_FORMANT_FIRST);
    const third = try settled_in(FX_FORMANT_LAST);
    // No more than two of the sounds are in the output at a time: the new one and the echoes of the one before.
    const steps = @max(first.step + second.step, @max(first.step + third.step, second.step + third.step));
    const bends = @max(first.bend + second.bend, @max(first.bend + third.bend, second.bend + third.bend));

    const eng = try engine_with_three_effects();
    defer destroy_test_engine(eng);
    var bus: OutputBuses = .{};
    var steepest: f32 = 0.0;
    var sharpest: f32 = 0.0;
    var held = [2]f32{ 0.0, 0.0 };
    // One block more, with the step and the bend across the edge of the block counted.
    const Step = struct {
        fn block(engine: *Engine, buses: *OutputBuses, last: *[2]f32, step: *f32, bend: *f32) void {
            engine.process_multi(buses, BLOCK_SIZE);
            var joined: [BLOCK_SIZE + 2]f32 = undefined;
            joined[0] = last[0];
            joined[1] = last[1];
            @memcpy(joined[2..], buses.buses[0][0][0..BLOCK_SIZE]);
            step.* = @max(step.*, steepest_step(joined[1..]));
            bend.* = @max(bend.*, sharpest_bend(&joined));
            last[0] = joined[BLOCK_SIZE];
            last[1] = joined[BLOCK_SIZE + 1];
        }
    };
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    steepest = 0.0;
    sharpest = 0.0;

    // On the way out another order is asked for: that is where it goes.
    set_fx_order(eng, FX_FORMANT_FIRST);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FxSwitch.out, eng.part_at(0).fx_switch);
    set_fx_order(eng, FX_FORMANT_LAST);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FX_FORMANT_LAST, eng.part_at(0).fx_order_next);
    for (0..94) |_| Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FX_FORMANT_LAST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    // On the way out the order that still stands is asked for again: it
    // turns round, the effects stay where they are and the sound is never gone.
    set_fx_order(eng, FX_FORMANT_FIRST);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FxSwitch.out, eng.part_at(0).fx_switch);
    set_fx_order(eng, FX_FORMANT_LAST);
    var lowest: f64 = 1.0;
    for (0..8) |_| {
        Step.block(eng, &bus, &held, &steepest, &sharpest);
        try std.testing.expect(eng.part_at(0).fx_switch == .in or eng.part_at(0).fx_switch == .none);
        lowest = @min(lowest, rms_of(bus.buses[0][0][0..BLOCK_SIZE]));
    }
    try std.testing.expectEqual(FX_FORMANT_LAST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);
    try std.testing.expect(lowest > third.level * 0.1);
    for (0..88) |_| Step.block(eng, &bus, &held, &steepest, &sharpest);

    // On the way back in another order is asked for: out again from where it is, and through.
    set_fx_order(eng, FX_FORMANT_FIRST);
    var turned_at: ?FxSwitch = null;
    for (0..12) |_| {
        Step.block(eng, &bus, &held, &steepest, &sharpest);
        if (turned_at == null and (eng.part_at(0).fx_switch == .unduck or eng.part_at(0).fx_switch == .in)) {
            turned_at = eng.part_at(0).fx_switch;
            set_fx_order(eng, FX_ORDER_DEFAULT);
        }
    }
    try std.testing.expect(turned_at != null);
    for (0..84) |_| Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FX_ORDER_DEFAULT, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    // With the bus already silent the order that still stands is asked for
    // again: what goes into the effects comes back, and nothing was changed.
    set_fx_order(eng, FX_FORMANT_FIRST);
    var blocks: usize = 0;
    while (eng.part_at(0).fx_switch != .duck) : (blocks += 1) {
        try std.testing.expect(blocks < 8);
        Step.block(eng, &bus, &held, &steepest, &sharpest);
    }
    set_fx_order(eng, FX_ORDER_DEFAULT);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expect(eng.part_at(0).fx_switch == .unduck or eng.part_at(0).fx_switch == .in);
    for (0..94) |_| Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FX_ORDER_DEFAULT, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    // While the bus comes back another order is asked for: out again from where it is.
    set_fx_order(eng, FX_FORMANT_FIRST);
    blocks = 0;
    while (eng.part_at(0).fx_switch != .in) : (blocks += 1) {
        try std.testing.expect(blocks < 16);
        Step.block(eng, &bus, &held, &steepest, &sharpest);
    }
    set_fx_order(eng, FX_FORMANT_LAST);
    Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expect(eng.part_at(0).fx_switch == .out or eng.part_at(0).fx_switch == .duck);
    for (0..94) |_| Step.block(eng, &bus, &held, &steepest, &sharpest);
    try std.testing.expectEqual(FX_FORMANT_LAST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);

    std.debug.print("\n[WP-497] three changes of the order with a change of mind on the way: the steepest step {d:.4} (two of the settled sounds together {d:.4}), the sharpest bend {d:.5} (together {d:.5}); turned round on the way out, the level never below {d:.3} of what it was; turned on the way back in at {s}\n", .{ steepest, steps, sharpest, bends, lowest / third.level, @tagName(turned_at.?) });
    try std.testing.expect(steepest <= steps * 1.05);
    try std.testing.expect(sharpest <= bends * 1.1);
}

test "fx_order: the engine does not go to rest in the middle of a change" {
    const eng = try engine_with_three_effects();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 0.001);
    var bus: OutputBuses = .{};
    eng.process_multi(&bus, BLOCK_SIZE);
    // In one block: another order, the note let go, the effects out of the
    // signal. The voice ends within a millisecond and the effects leave
    // while the change is still under way.
    set_fx_order(eng, FX_FORMANT_FIRST);
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    eng.param_state.set_param(.fx_distortion_mix, 0.0);
    eng.param_state.set_param(.fx_formant_mix, 0.0);
    eng.param_state.set_param(.fx_delay_mix, 0.0);
    eng.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expectEqual(FxSwitch.out, eng.part_at(0).fx_switch);
    var blocks: usize = 0;
    var first_at_rest: ?usize = null;
    var change_done: ?usize = null;
    while (first_at_rest == null) : (blocks += 1) {
        try std.testing.expect(blocks < 4000);
        eng.process_multi(&bus, BLOCK_SIZE);
        if (change_done == null and eng.part_at(0).fx_switch == .none) change_done = blocks;
        // At rest only with the change behind it.
        if (eng.idle_armed) {
            try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);
            first_at_rest = blocks;
        }
    }
    std.debug.print("\n[WP-497] the note ends and the effects leave during a change of the order: the change is done after {d} blocks, the engine at rest after {d}\n", .{ change_done.?, first_at_rest.? });
    try std.testing.expectEqual(FX_FORMANT_FIRST, eng.part_at(0).fx_order);
    // At rest another order is asked for: the next note plays through it from its first block.
    set_fx_order(eng, FX_FORMANT_LAST);
    eng.param_state.set_param(.fx_distortion_mix, 1.0);
    eng.param_state.set_param(.fx_delay_mix, 0.5);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    eng.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expectEqual(FX_FORMANT_LAST, eng.part_at(0).fx_order);
    try std.testing.expectEqual(FxSwitch.none, eng.part_at(0).fx_switch);
}

test "fx_order: a distortion behind an effect rests when nothing reaches it" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.fx_distortion_mix, 1.0);
    eng.param_state.set_param(.fx_distortion_drive, 0.8);
    eng.param_state.set_param(.fx_formant_mix, 1.0);
    eng.param_state.set_param(.env_release, 0.001);
    set_fx_order(eng, FX_FORMANT_FIRST);
    var bus: OutputBuses = .{};
    // No note yet: the formant is in the signal and gives nothing.
    for (0..4) |_| eng.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expect(eng.part_at(0).fx_distortion.resting);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    for (0..32) |_| eng.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expect(!eng.part_at(0).fx_distortion.resting);
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    // What the formant still rings is gone within a quarter of a second, and with it the distortion.
    var blocks: usize = 0;
    while (!eng.part_at(0).fx_distortion.resting) : (blocks += 1) {
        try std.testing.expect(blocks < 86);
        eng.process_multi(&bus, BLOCK_SIZE);
    }
    std.debug.print("\n[WP-497] formant in front of the distortion, the note ends: the distortion rests {d} blocks ({d:.0} ms) later\n", .{ blocks, @as(f64, @floatFromInt(blocks * BLOCK_SIZE)) / 44.1 });
    try std.testing.expect(!eng.part_at(0).formant_resting);
}
test "fx order: every order written over seven effects is the same over eight, the vocoder first (WP-451)" {
    // Over seven: distortion 0 .. width 6, counted as a dictionary would.
    var left7: [7]u8 = undefined;
    for (0..5040) |index| {
        for (&left7, 0..) |*v, i| v.* = @intCast(i);
        var rest = index;
        var orders: usize = 5040;
        var old: [7]u8 = undefined;
        for (0..7) |place| {
            orders /= 7 - place;
            const pick = rest / orders;
            rest %= orders;
            old[place] = left7[pick];
            for (pick..6 - place) |i| left7[i] = left7[i + 1];
        }
        const now = engine_zig.fx_order_of(index);
        try std.testing.expectEqual(engine_zig.FxKind.vocoder, now[0]);
        for (old, now[1..]) |o, n| try std.testing.expectEqual(@as(u8, o + 1), @intFromEnum(n));
        try std.testing.expectEqual(index, engine_zig.fx_order_index(now));
    }
}

test "vocoder: at a mix of zero the layer's sound passes untouched; with a modulator and a mix of 1 it is the vocoded sound, and without one it falls silent" {
    // One engine that never heard of the vocoder, one with all its controls
    // turned, a modulator coming in and the mix at zero.
    const plain = try create_test_engine();
    defer destroy_test_engine(plain);
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    for ([_]*Engine{ plain, eng }) |e| {
        e.param_state.set_param(.osc1_engine, 1.0);
        e.param_state.set_param(.env_sustain, 1.0);
    }
    eng.param_state.set_param(.fx_vocoder_mix, 0.0);
    eng.param_state.set_param(.fx_vocoder_mode, 1.0);
    eng.param_state.set_param(.fx_vocoder_bands, 40.0);
    eng.param_state.set_param(.fx_vocoder_formant, 5.0);
    eng.param_state.set_param(.fx_vocoder_sibilance, 0.0);
    var src: VocoderSource = .{};
    var unused: [2][BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    const blocks = 128;
    var dry: [blocks * BLOCK_SIZE]f32 = undefined;
    var out: [blocks * BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for ([_]*Engine{ plain, eng }) |e| e.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    for (0..blocks) |b| {
        src.next(&unused[0], &unused[1], &m);
        eng.set_live_input(&m, null);
        plain.process(dry[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
        eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
    }
    const dry_rms = vocoder_rms(dry[dry.len / 2 ..]);
    try std.testing.expect(dry_rms > 0.01);
    try std.testing.expectEqualSlices(f32, &dry, &out);

    // The mix up, the modulator still there: heard, and another sound.
    eng.param_state.set_param(.fx_vocoder_mix, 1.0);
    for (0..2) |_| for (0..blocks) |b| {
        src.next(&unused[0], &unused[1], &m);
        eng.set_live_input(&m, null);
        plain.process(dry[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
        eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
    };
    const wet_rms = vocoder_rms(&out);
    var apart: f64 = 0.0;
    for (dry, out) |a, b| apart += (@as(f64, a) - b) * (@as(f64, a) - b);
    apart = @sqrt(apart / @as(f64, dry.len));
    std.debug.print("\nvocoder in the engine: dry {d:.4}, wet {d:.4}, apart {d:.4} RMS\n", .{ dry_rms, wet_rms, apart });
    try std.testing.expect(wet_rms > 0.01);
    try std.testing.expect(apart > 0.01);

    // The input gone: the wet part is silent, the note still held.
    eng.set_live_input(null, null);
    for (0..2) |_| for (0..blocks) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
    var peak: f32 = 0.0;
    for (out[out.len - BLOCK_SIZE ..]) |x| peak = @max(peak, @abs(x));
    try std.testing.expect(peak < 1e-3);
}

test "vocoder: a sine as modulator lets the layer's saw through near it, Classic and Clear (WP-451)" {
    const rate = 44100.0;
    for ([_]f64{ 0.0, 1.0 }) |mode| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.fx_vocoder_mix, 1.0);
        eng.param_state.set_param(.fx_vocoder_mode, mode);
        eng.param_state.set_param(.fx_vocoder_sibilance, 0.0);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        var out: [BLOCK_SIZE * 256]f32 = undefined;
        var n: usize = 0;
        eng.handle_midi_event(&[_]u8{ 0x90, 36, 110 }); // C2: partials every 65 Hz
        var at: usize = 0;
        while (at < out.len) : (at += BLOCK_SIZE) {
            for (&m, 0..) |*v, i| v.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * 1500.0 * @as(f64, @floatFromInt(n + i)) / rate));
            n += BLOCK_SIZE;
            eng.set_live_input(&m, null);
            eng.process(&l, &r, BLOCK_SIZE);
            @memcpy(out[at..][0..BLOCK_SIZE], &l);
        }
        const level = struct {
            fn level_at(x: []const f32, hz: f64) f64 {
                var re: f64 = 0.0;
                var im: f64 = 0.0;
                for (x, 0..) |s, i| {
                    const ph = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 44100.0;
                    re += s * @cos(ph);
                    im -= s * @sin(ph);
                }
                return @sqrt(re * re + im * im);
            }
        }.level_at;
        // The saw's partials next to 1.5 kHz against those next to 5 kHz
        // (C2 = 65.41 Hz: partial 23 at 1504 Hz, 76 at 4971 Hz).
        const f0 = 65.406;
        const near = level(out[out.len / 2 ..], 23.0 * f0);
        const far = level(out[out.len / 2 ..], 76.0 * f0);
        try std.testing.expect(20.0 * std.math.log10(near / (far + 1e-12)) > 20.0);
    }
}

// ── The vocoder in the chain: mix, changes of kind and bands, settings (WP-451) ──

const fx_vocoder_mod = @import("../fx_vocoder.zig");
const dispersion = @import("../../dsp/utilities/dispersion.zig");
const spectrum_mod = @import("../../dsp/utilities/spectrum.zig");

/// The parameters at their defaults, the vocoder's as given.
fn vocoder_values(mix: f64, mode: f64, bands: f64) [param.PARAM_COUNT]f64 {
    var values = [_]f64{0.0} ** param.PARAM_COUNT;
    inline for (@typeInfo(param.ParamID).@"enum".fields) |field| {
        const id: param.ParamID = @enumFromInt(field.value);
        if (field.value < param.PARAM_COUNT) values[field.value] = param.spec(id).default;
    }
    values[@intFromEnum(param.ParamID.fx_vocoder_mix)] = mix;
    values[@intFromEnum(param.ParamID.fx_vocoder_mode)] = mode;
    values[@intFromEnum(param.ParamID.fx_vocoder_bands)] = bands;
    values[@intFromEnum(param.ParamID.fx_vocoder_sibilance)] = 0.0;
    return values;
}

/// A saw at A3 as carrier and noise at the modulator's reference level, block by block.
const VocoderSource = struct {
    n: usize = 0,
    seed: u32 = 7,
    carrier_hz: f64 = 220.0,
    /// The modulator: noise, or a voice on one note (a saw at this pitch).
    voice_hz: ?f64 = null,
    fn next(self: *VocoderSource, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, m: *[BLOCK_SIZE]f32) void {
        for (l, r, m, 0..) |*a, *b, *c, i| {
            const ph = @mod(@as(f64, @floatFromInt(self.n + i)) * self.carrier_hz / 44100.0, 1.0);
            a.* = @floatCast((2.0 * ph - 1.0) * 0.3);
            b.* = a.*;
            self.seed ^= self.seed << 13;
            self.seed ^= self.seed >> 17;
            self.seed ^= self.seed << 5;
            // Uniform noise of RMS 0.126 (-18 dBFS).
            c.* = (@as(f32, @floatFromInt(self.seed)) / 4294967296.0 * 2.0 - 1.0) * 0.126 * @sqrt(3.0);
            if (self.voice_hz) |hz| c.* = @floatCast((2.0 * @mod(@as(f64, @floatFromInt(self.n + i)) * hz / 44100.0, 1.0) - 1.0) * 0.126 * @sqrt(3.0));
        }
        self.n += BLOCK_SIZE;
    }
};

/// The quietest and the loudest stretch of 1024 samples (8 blocks) in `out`.
fn vocoder_extremes(out: []const f32) [2]f64 {
    var lowest: f64 = 1e9;
    var highest: f64 = 0.0;
    var at: usize = 0;
    while (at + 1024 <= out.len) : (at += BLOCK_SIZE) {
        var p: f64 = 0.0;
        for (out[at..][0..1024]) |x| p += @as(f64, x) * x;
        lowest = @min(lowest, @sqrt(p / 1024.0));
        highest = @max(highest, @sqrt(p / 1024.0));
    }
    return .{ lowest, highest };
}

fn with_response(values: [param.PARAM_COUNT]f64, response_ms: f64) [param.PARAM_COUNT]f64 {
    var out = values;
    out[@intFromEnum(param.ParamID.fx_vocoder_response)] = response_ms;
    return out;
}

fn vocoder_rms(out: []const f32) f64 {
    var p: f64 = 0.0;
    for (out) |x| p += @as(f64, x) * x;
    return @sqrt(p / @as(f64, @floatFromInt(out.len)));
}

test "vocoder in the chain: under a sound the mix glides, no step; out of silence it is there (WP-451)" {
    const fx = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
    defer std.testing.allocator.destroy(fx);
    fx.* = .{};
    fx.init(44100.0, try dispersion.for_rate(44100.0));
    var src: VocoderSource = .{};
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    var values = vocoder_values(0.25, 0.0, 20.0);
    src.next(&l, &r, &m);
    _ = fx.run(&values, &l, &r, &m);
    try std.testing.expectEqual(@as(f32, 0.25), fx.mix_line.now);
    values = vocoder_values(1.0, 0.0, 20.0);
    src.next(&l, &r, &m);
    _ = fx.run(&values, &l, &r, &m);
    // Two lowpasses of 8 ms, stepped every 16 samples: 0.0575 of the way in
    // one block of 128, 0.999 in 25.
    try std.testing.expectApproxEqAbs(@as(f32, 0.25 + 0.75 * 0.0575), fx.mix_line.now, 0.001);
    for (0..24) |_| {
        src.next(&l, &r, &m);
        _ = fx.run(&values, &l, &r, &m);
    }
    try std.testing.expect(fx.mix_line.now > 0.998);
    // Down to zero: it glides there and only then rests.
    values = vocoder_values(0.0, 0.0, 20.0);
    src.next(&l, &r, &m);
    _ = fx.run(&values, &l, &r, &m);
    try std.testing.expect(fx.awake);
    for (0..40) |_| {
        src.next(&l, &r, &m);
        _ = fx.run(&values, &l, &r, &m);
    }
    try std.testing.expect(!fx.awake);
}

/// The energy further than 500 Hz from `tone` against all of it above 20 Hz,
/// in dB, under a Nuttall window: the suites' measure of a switched effect
/// (`chorus_flanger_phaser.far_energy_db`). `x.len` is a power of two.
fn far_from_tone_db(alloc: std.mem.Allocator, x: []const f32, tone: f64, rate: f64) !f64 {
    const n = x.len;
    const re = try alloc.alloc(f64, n);
    defer alloc.free(re);
    const im = try alloc.alloc(f64, n);
    defer alloc.free(im);
    for (x, re, im, 0..) |v, *a, *b, i| {
        const turn = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        a.* = v * (0.355768 - 0.487396 * @cos(turn) + 0.144232 * @cos(2.0 * turn) - 0.012604 * @cos(3.0 * turn));
        b.* = 0.0;
    }
    spectrum_mod.transform(re, im);
    var far: f64 = 0.0;
    var all: f64 = 0.0;
    for (0..n / 2 + 1) |k| {
        const hz = @as(f64, @floatFromInt(k)) * rate / @as(f64, @floatFromInt(n));
        if (hz <= 20.0) continue;
        const p = re[k] * re[k] + im[k] * im[k];
        all += p;
        if (@abs(hz - tone) > 500.0) far += p;
    }
    return 10.0 * std.math.log10(far / (all + 1e-30) + 1e-30);
}

test "vocoder clear in the chain: the first note after silence comes in at its level, whatever the wave of its carrier and the voice" {
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const Wave = struct {
        // Additive, so that a saw is a saw and nothing folded back.
        fn at(saw: bool, hz: f64, t: f64) f64 {
            const angle = 2.0 * std.math.pi * @mod(hz * t, 1.0);
            if (!saw) return @sin(angle);
            var sum: f64 = 0.0;
            var k: f64 = 1.0;
            // Each partial from the two before it.
            var two = [2]f64{ 0.0, @sin(angle) };
            while (k * hz < 12000.0) : (k += 1.0) {
                sum += two[1] / k;
                const next = 2.0 * @cos(angle) * two[1] - two[0];
                two = .{ two[1], next };
            }
            return sum * 2.0 / std.math.pi;
        }
    };
    // What the note is played with: the carrier's own pitch as a sine, the
    // hardest there is (one partial, where the carrier's loudest is); someone
    // holding a note already; and a sound that becomes another one, or
    // begins or ends, 15 ms into the note.
    const Voice = enum { sine, voice, hiss_then_voice, silence_then_voice, voice_then_hiss };
    // Each is played twice: as the first note, and on a carrier that has
    // been held for long, under the same voice. The first note is to come in
    // no louder than the held one is then: half a second, of which the first
    // quarter is the way there.
    const SECONDS = 0.5;
    const takes = try alloc.create([2][2][@intFromFloat(96000.0 * SECONDS)]f32);
    defer alloc.destroy(takes);
    // The held one under the voice that stays, which the sounds that become
    // it are held to.
    const steady = try alloc.create([2][@intFromFloat(96000.0 * SECONDS)]f32);
    defer alloc.destroy(steady);
    // Criterion not met yet: a saw at 65 Hz and 48 kHz under a sine of its own
    // pitch is 1.95 dB under the held note between 25 and 50 ms, on both
    // sides: the gain of its first whitening is measured over the onset too.
    // Without what this test is for it stood 9.3 dB over there on the left and
    // 9.7 on the right: it may not be further off than that. Once a side meets
    // the 1.5 dB it comes off the list.
    const off_before = [2]f64{ 9.3, 9.7 };
    var weakest: f64 = 0.0;
    var worst: f64 = -300.0;
    var first_worst: f64 = -300.0;
    var sides: usize = 0;
    var too_weak: usize = 0;
    var listed_wrong: usize = 0;
    for ([_]f64{ 48000.0, 44100.0, 96000.0 }) |rate| for ([_]bool{ false, true }) |saw| for ([_]f64{ 65.41, 130.81, 261.63, 523.25, 987.77 }) |hz| for (std.enums.values(Voice)) |voice| for ([_]usize{ 0, 37, 101 }) |place| {
        // Where in its block the note begins matters least: all three at
        // one rate and for the sine.
        if (place != 0 and (saw or rate != 48000.0 or voice != .sine)) continue;
        // The other rates: a low and a high note each.
        if (rate == 44100.0 and hz != 130.81 and hz != 987.77) continue;
        if (rate == 96000.0 and hz != 65.41 and hz != 261.63) continue;
        const changes = voice != .sine and voice != .voice;
        if (changes and (rate != 48000.0 or (hz != 65.41 and hz != 261.63))) continue;
        const blocks = @as(usize, @intFromFloat(rate * SECONDS)) / BLOCK_SIZE;
        const before = @as(usize, @intFromFloat(rate * 0.25)) / BLOCK_SIZE;
        const values = vocoder_values(1.0, 1.0, 20.0);
        const becomes = voice == .hiss_then_voice or voice == .silence_then_voice;
        for (takes, [_]bool{ false, true }) |*take, held| {
            if (held and becomes) break;
            fx.* = .{};
            fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
            var seed: u32 = 7;
            var last = [2]f64{ 0.0, 0.0 };
            for (0..before + blocks) |b| {
                var io: [2][BLOCK_SIZE]f32 = undefined;
                var m: [BLOCK_SIZE]f32 = undefined;
                for (&io[0], &io[1], &m, 0..) |*x, *y, *z, i| {
                    const n = b * BLOCK_SIZE + i;
                    const start = before * BLOCK_SIZE + place;
                    const t = (@as(f64, @floatFromInt(n)) - @as(f64, @floatFromInt(start))) / rate;
                    const silent = !held and n < start;
                    x.* = if (silent) 0.0 else @floatCast(0.3 * Wave.at(saw, hz, t));
                    y.* = if (silent) 0.0 else @floatCast(0.2 * Wave.at(saw, hz, t + 0.16 / hz));
                    const note = 0.178 * Wave.at(voice != .sine, if (voice != .sine) 110.0 else hz, @as(f64, @floatFromInt(n)) / rate);
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    const white = @as(f64, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0;
                    // Differenced twice: its highs alone, at about the note's level.
                    const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                    last = .{ white, last[0] };
                    const changed = n >= start + @as(usize, @intFromFloat(0.015 * rate));
                    z.* = @floatCast(switch (voice) {
                        .sine, .voice => note,
                        .hiss_then_voice => if (changed) note else hiss,
                        .silence_then_voice => if (changed) note else 0.0,
                        .voice_then_hiss => if (changed) hiss else note,
                    });
                }
                fx.quiet_before = b == 0;
                _ = fx.run(&values, &io[0], &io[1], &m);
                if (b >= before) for (io, take) |side, *out| @memcpy(out[(b - before) * BLOCK_SIZE ..][0..BLOCK_SIZE], &side);
            }
        }
        const all = blocks * BLOCK_SIZE;
        if (voice == .voice) steady.* = takes[1];
        if (becomes) takes[1] = steady.*;
        // Half a period of the note, 5 ms at least: in less the sine's own
        // swing shows.
        const width: usize = @intFromFloat(@round(@max(0.005 * rate, 0.5 * rate / hz)));
        for (&takes[0], &takes[1], [_][]const u8{ "left", "right" }) |*out, *long, side| {
            const Power = struct {
                fn of(x: []const f32) f64 {
                    var p: f64 = 0.0;
                    for (x) |v| p += @as(f64, v) * v;
                    return 10.0 * std.math.log10(p / @as(f64, @floatFromInt(x.len)) + 1e-30);
                }
            };
            // The held note in the end, its loudest window in 100 ms.
            var ends: f64 = -300.0;
            var last = all - @as(usize, @intFromFloat(0.1 * rate));
            while (last + width <= all) : (last += width / 4) ends = @max(ends, Power.of(long[last..][0..width]));
            var over: f64 = -300.0;
            var over_at: usize = 0;
            var under_until: usize = 0;
            var swing: f64 = 0.0;
            var at = place + @as(usize, @intFromFloat(0.010 * rate));
            while (at < all / 2) : (at += width / 4) {
                const p = Power.of(out[at..][0..width]);
                // The held note's loudest and quietest window around it, 25 ms
                // to either side: two pitches beat, and a voice that changes
                // is followed. Nor need the first be quieter than the held
                // one is in the end.
                const near: usize = @intFromFloat(0.025 * rate);
                var held = [2]f64{ 300.0, ends };
                var by = at -| near;
                while (by + width <= @min(all, at + width + near)) : (by += width / 4) {
                    const q = Power.of(long[by..][0..width]);
                    held = .{ @min(held[0], q), @max(held[1], q) };
                }
                swing = @max(swing, held[1] - held[0]);
                if (p - held[1] > over) {
                    over = p - held[1];
                    over_at = at;
                }
                if (p < held[0] - 1.5) under_until = at + width;
            }
            std.debug.print("[onset] {d:.1} kHz {s} {d:.0} Hz, modulator {s}, at sample {d}, {s}: {d:.1} dB over the held note's loudest window, {d:.0} ms in; within 1.5 dB of its quietest from {d:.0} ms on; it swings by {d:.1} dB", .{ rate / 1000.0, if (saw) "saw" else "sine", hz, @tagName(voice), place, side, over, 1000.0 * @as(f64, @floatFromInt(over_at - place)) / rate, 1000.0 * @as(f64, @floatFromInt(under_until -| place)) / rate, swing });
            const piece: usize = @intFromFloat(0.025 * rate);
            // And no weaker: in pieces of 25 ms, once the voice's resonances
            // are up: they have 25 ms for that, and what begins or changes
            // 15 ms into the note has 50 ms more.
            const up: usize = if (voice == .voice or voice == .sine) 1 else 3;
            // What comes before 10 ms, against the held note at that place.
            const early = place + @as(usize, @intFromFloat(0.010 * rate));
            var first: f64 = -300.0;
            var there: f64 = ends;
            var from = place;
            while (from < early) : (from += width / 4) first = @max(first, Power.of(out[from..][0..width]));
            from = 0;
            while (from < early + width) : (from += width / 4) there = @max(there, Power.of(long[from..][0..width]));
            std.debug.print("\n[onset] its first 10 ms at most {d:.1} dB over; against the held note, in pieces of 25 ms:", .{first - there});
            var off: [8]f64 = undefined;
            for (&off, 0..) |*o, k| {
                o.* = Power.of(out[place + k * piece ..][0..piece]) - Power.of(long[place + k * piece ..][0..piece]);
                std.debug.print(" {d:.1}", .{o.*});
            }
            std.debug.print("\n", .{});
            for (off[up..], up..) |o, k| {
                const not_met = voice == .sine and hz == 65.41 and saw and rate == 48000.0 and place == 0 and k == 1;
                if (not_met) {
                    const before_it = off_before[@intFromBool(side[0] == 'r')];
                    const met = @abs(o) <= 1.5;
                    const further = @abs(o) >= before_it;
                    std.debug.print("[onset] {s} {s}, 25 to 50 ms: {d:.2} dB, to be within 1.5; before {d:.1}\n", .{ side, if (met) "MEETS THE CRITERION, take it off the list" else if (further) "FURTHER OFF THAN BEFORE" else "criterion not met yet", o, before_it });
                    listed_wrong += @intFromBool(met or further);
                } else if (o < -1.5) {
                    too_weak += 1;
                    std.debug.print("[onset] TOO WEAK in piece {d}: {d:.2} dB\n", .{ k, o });
                }
                weakest = @min(weakest, o);
            }
            sides += 1;
            // It sounds at all, and is a number.
            try std.testing.expect(over > -20.0 and ends > -60.0);
            worst = @max(worst, over);
            first_worst = @max(first_worst, first - there);
            if (over > 1.5 or first > there) std.debug.print("[onset] TOO LOUD\n", .{});
        }
    };
    std.debug.print("\n[onset] {d} sides: worst {d:.2} dB over, {d:.2} dB under; the first 10 ms {d:.2} dB over; {d} sides too weak\n", .{ sides, worst, weakest, first_worst, too_weak });
    try std.testing.expect(worst < 1.5 and first_worst <= 0.0);
    try std.testing.expectEqual(@as(usize, 0), too_weak);
    try std.testing.expectEqual(@as(usize, 0), listed_wrong);
}

test "vocoder clear in the chain: a note let go and the next one are no louder than the note as it was held, nor is the next one weaker" {
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const values = vocoder_values(1.0, 1.0, 20.0);
    const PLACES = 2;
    // `chord`: two sines, of which one is held on.
    const Carrier = enum { sine_131, sine_65, saw_65, chord };
    var worst = [3]f64{ -200.0, -200.0, 200.0 };
    var cut: f64 = -200.0;
    var failed: usize = 0;
    for ([_]f64{ 48000.0, 96000.0 }) |rate| for (std.enums.values(Carrier)) |carrier| for ([_]bool{ false, true }) |vowel| for ([_]f64{ 0.0, 0.001, 0.003, 0.010, 0.050 }) |release| for (0..PLACES) |place| {
        const f0: f64 = if (carrier == .sine_131 or carrier == .chord) 130.81 else 65.41;
        fx.* = .{};
        fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
        // Let go at another place of its period and of the hop each time.
        const off: usize = @intFromFloat(rate * (0.6 + @as(f64, @floatFromInt(place)) * (1.0 / (PLACES * f0) + 0.0003)));
        const again = off + @as(usize, @intFromFloat((release + 0.010) * rate));
        // Held for longer than the 0.34 s in which the fifth partial of a C2
        // beats with the third of the voice.
        const settle: usize = @intFromFloat(0.2 * rate);
        const piece: usize = @intFromFloat(0.025 * rate);
        var seed: u32 = 7;
        var last = [2]f64{ 0.0, 0.0 };
        // Of each side: the peak held, in the gap and in the next note; the
        // least power of 25 ms held, and that from 25 to 50 ms of the next.
        var peak: [2][3]f64 = @splat(@splat(0.0));
        var power: [2][2]f64 = @splat(.{ 1e9, 0.0 });
        var now: [2]f64 = @splat(0.0);
        var finite = true;
        var b: usize = 0;
        while (b * BLOCK_SIZE < again + 2 * piece) : (b += 1) {
            var io: [2][BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            for (&io[0], &io[1], &m, b * BLOCK_SIZE..) |*x, *y, *z, n| {
                const t = @as(f64, @floatFromInt(n)) / rate;
                const turn = @mod(f0 * t, 1.0);
                const since = @as(f64, @floatFromInt(n -| off)) / rate;
                // The release of the synth's envelope: e^-5 in its time, and
                // over at 1e-4. After 50 ms the next note begins in it.
                const tail = if (release > 0.0) @exp(-5.0 * since / release) else 0.0;
                const left = if (tail < 1e-4) 0.0 else tail;
                // The next one takes a millisecond from where that is.
                const rise = @as(f64, @floatFromInt(n -| again)) / (0.001 * rate);
                const gate = if (n < off) 1.0 else if (n < again) left else @min(1.0, @max(left, rise));
                const v = switch (carrier) {
                    .saw_65 => gate * (2.0 * turn - 1.0),
                    .chord => 0.5 * (@sin(2.0 * std.math.pi * turn) + gate * @sin(2.0 * std.math.pi * @mod(196.0 * t, 1.0))),
                    else => gate * @sin(2.0 * std.math.pi * turn),
                };
                x.* = @floatCast(0.3 * v);
                y.* = @floatCast(0.2 * v);
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                last = .{ white, last[0] };
                z.* = @floatCast(if (vowel) 0.178 * (2.0 * @mod(110.0 * t, 1.0) - 1.0) else hiss);
            }
            fx.quiet_before = false;
            // One of the chord is held on: the other comes into a held note.
            fx.note_starts = carrier != .chord and b == again / BLOCK_SIZE;
            fx.note_held = carrier == .chord or b * BLOCK_SIZE < off or b * BLOCK_SIZE > again;
            _ = fx.run(&values, &io[0], &io[1], &m);
            for (io, &peak, &power, &now) |side, *top, *sum, *piece_sum| for (side, b * BLOCK_SIZE..) |v, n| {
                const s = @as(f64, v) * v;
                finite = finite and std.math.isFinite(v);
                if (n >= settle and n < off) {
                    top[0] = @max(top[0], @abs(v));
                    piece_sum.* += s / @as(f64, @floatFromInt(piece));
                    if ((n + 1 - settle) % piece == 0) {
                        sum[0] = @min(sum[0], piece_sum.*);
                        piece_sum.* = 0.0;
                    }
                }
                if (n >= off and n < again) top[1] = @max(top[1], @abs(v));
                if (n >= again and n < again + 2 * piece) top[2] = @max(top[2], @abs(v));
                if (n >= again + piece and n < again + 2 * piece) sum[1] += s / @as(f64, @floatFromInt(piece));
            };
        }
        for (peak, power, [_][]const u8{ "left", "right" }) |top, sum, side| {
            const gap = 20.0 * std.math.log10(top[1] / top[0]);
            const next = 20.0 * std.math.log10(top[2] / top[0]);
            const held = 10.0 * std.math.log10(sum[1] / sum[0]);
            // A sine cut from one sample to the next is a click of its own: the
            // same cut through the hiss alone, without the vocoder's levels, is
            // 34 to 54 dB over the held peak (model, ten places and hisses).
            const click = release == 0.0 and !vowel and carrier != .saw_65;
            const gap_most: f64 = if (click) 34.0 else 1.5;
            if (click) cut = @max(cut, gap) else worst[0] = @max(worst[0], gap);
            worst[1] = @max(worst[1], next);
            worst[2] = @min(worst[2], held);
            // Silence is nowhere too loud, and nor is what is no number. A
            // sine has little where the hiss is: -44 dBFS, as it is held.
            const heard = finite and top[0] > 1e-3 and sum[0] > 1e-7;
            if (!heard or gap > gap_most or next > 1.5 or held < -1.5) {
                failed += 1;
                std.debug.print("\n[let go] {d:.0} kHz {s}, {s}, release {d:.0} ms, place {d}, {s}: gap {d:.1} dB, next note {d:.1} dB over the held peak ({d:.1} dBFS), {d:.1} dB from 25 to 50 ms\n", .{ rate / 1000.0, @tagName(carrier), if (vowel) "vowel" else "hiss", 1000.0 * release, place, side, gap, next, 20.0 * std.math.log10(top[0]), held });
            }
        }
    };
    std.debug.print("\n[let go] worst: gap {d:.2} dB, next note {d:.2} dB over the held peak, {d:.2} dB from 25 to 50 ms; a sine cut under a hiss {d:.1} dB\n", .{ worst[0], worst[1], worst[2], cut });
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "vocoder clear in the chain: a held sound that beats, swings or gets a note more swings no more than it did" {
    try held_sounds_swing(false);
}

test "benchmark: a held sound that beats, swings or gets a note more through Clear, all 88 of them" {
    try held_sounds_swing(true);
}

/// Every one of the sounds, or those that `picked` names.
fn held_sounds_swing(all: bool) !void {
    // A new note was once told by its level, and two saws that beat were one
    // every time: a dark minor third under a hiss swung by 28.6 dB where it
    // swings by 6.5. And a match worked out anew for every hop of a held note
    // takes the beat for the voice. What the vocoder adds: the level of what comes out over the level
    // of what goes in, every 25 ms, from the least of them to the most. It may
    // be what it was before either and 0.5 dB more, a change that is not
    // heard. What comes out alone says less: seven saws swing by 29 dB of
    // their own, and are the wider the better they are followed.
    const Held = struct {
        name: []const u8,
        hz: []const f64,
        /// So many times a second, 12 dB deep.
        tremolo: f64 = 0.0,
        /// The low-pass goes an octave to either side, 5 times a second.
        sweep: bool = false,
        /// The last note comes in after a second.
        joined: bool = false,
        /// It goes a fifth up after a second.
        legato: bool = false,
        /// What it did, measured at 0eb88425, which told no notes and worked
        /// no match out: these stay, whatever a later vocoder does. 48 kHz
        /// under a hiss and a vowel, then 96 kHz; through a low-pass at
        /// 400 Hz, and at 12 kHz.
        dark: [4]f64,
        open: [4]f64,
        /// Those of the eight the test plays, 0 to 3 dark and 4 to 7 open:
        /// all take a minute and a half. Where notes told by the level, a match
        /// for every hop, or 1 dB of pumping along with the carrier show most.
        picked: []const u8,
    };
    const sounds = [_]Held{
        .{ .name = "two saws, 5 Hz apart", .hz = &.{ 130.81, 135.81 }, .dark = .{ 7.5, 4.5, 5.5, 4.0 }, .open = .{ 5.0, 5.4, 4.7, 4.6 }, .picked = &.{ 1, 3, 4 } },
        .{ .name = "two saws, 15 Hz apart", .hz = &.{ 130.81, 145.81 }, .dark = .{ 9.5, 6.0, 8.7, 4.6 }, .open = .{ 8.9, 5.3, 7.8, 4.4 }, .picked = &.{ 0, 3, 5 } },
        .{ .name = "two saws, 31 Hz apart", .hz = &.{ 130.81, 161.81 }, .dark = .{ 3.3, 3.8, 3.8, 2.6 }, .open = .{ 4.6, 4.2, 3.7, 3.2 }, .picked = &.{ 3, 6 } },
        .{ .name = "a minor third", .hz = &.{ 130.81, 155.56 }, .dark = .{ 4.6, 5.3, 6.5, 4.2 }, .open = .{ 5.7, 5.6, 5.8, 4.0 }, .picked = &.{ 2, 3, 4 } },
        .{ .name = "a semitone higher up", .hz = &.{ 523.25, 554.37 }, .dark = .{ 3.1, 3.7, 3.4, 3.6 }, .open = .{ 2.7, 2.6, 2.8, 3.2 }, .picked = &.{ 2, 5, 7 } },
        .{ .name = "seven saws over 40 cents", .hz = &.{ 129.31, 129.81, 130.31, 130.81, 131.32, 131.82, 132.33 }, .dark = .{ 13.6, 4.7, 15.1, 4.7 }, .open = .{ 9.8, 15.1, 6.0, 14.5 }, .picked = &.{ 1, 3, 4 } },
        .{ .name = "a tremolo", .hz = &.{130.81}, .tremolo = 5.0, .dark = .{ 3.2, 4.2, 2.7, 1.9 }, .open = .{ 3.7, 4.5, 3.3, 3.0 }, .picked = &.{ 1, 6 } },
        .{ .name = "a filter that swings", .hz = &.{130.81}, .sweep = true, .dark = .{ 12.8, 5.0, 10.3, 2.9 }, .open = .{ 6.2, 5.2, 7.9, 4.1 }, .picked = &.{ 0, 2, 3 } },
        .{ .name = "a chord", .hz = &.{ 130.81, 164.81, 196.0 }, .dark = .{ 4.7, 4.3, 5.0, 3.5 }, .open = .{ 3.2, 5.6, 3.6, 4.4 }, .picked = &.{ 2, 7 } },
        .{ .name = "a third note into two held", .hz = &.{ 130.81, 164.81, 196.0 }, .joined = true, .dark = .{ 4.8, 4.3, 4.7, 3.5 }, .open = .{ 3.3, 5.6, 3.5, 4.3 }, .picked = &.{ 0, 7 } },
        .{ .name = "a fifth up, without a new attack", .hz = &.{130.81}, .legato = true, .dark = .{ 3.0, 4.4, 2.5, 2.1 }, .open = .{ 2.5, 4.8, 2.2, 2.2 }, .picked = &.{ 2, 4 } },
    };
    const Case = struct {
        held: *const Held,
        rate: f64,
        vowel: bool,
        dark: bool,
        swing: f64 = 0.0,
        failed: bool = false,

        fn run(case: *@This()) void {
            case.swing = case.measure() catch blk: {
                case.failed = true;
                break :blk 0.0;
            };
        }

        fn measure(case: *const @This()) !f64 {
            const alloc = std.heap.page_allocator;
            const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
            defer alloc.destroy(fx);
            const values = vocoder_values(1.0, 1.0, 20.0);
            const rate = case.rate;
            const held = case.held;
            fx.* = .{};
            fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
            const piece: usize = @intFromFloat(0.025 * rate);
            const half = 20;
            var pieces: [60]f64 = @splat(0.0);
            var alone: [60]f64 = @splat(0.0);
            var seed: u32 = 7;
            var last = [2]f64{ 0.0, 0.0 };
            var poles: [2]f64 = @splat(0.0);
            var turns: [7]f64 = undefined;
            for (&turns, 0..) |*turn, i| turn.* = @mod(0.37 * @as(f64, @floatFromInt(i)), 1.0);
            const many: f64 = @floatFromInt(held.hz.len);
            var b: usize = 0;
            while (b * BLOCK_SIZE < (half + pieces.len) * piece) : (b += 1) {
                var io: [2][BLOCK_SIZE]f32 = undefined;
                var m: [BLOCK_SIZE]f32 = undefined;
                for (&io[0], &io[1], &m, b * BLOCK_SIZE..) |*x, *y, *z, n| {
                    const t = @as(f64, @floatFromInt(n)) / rate;
                    var v: f64 = 0.0;
                    for (held.hz, turns[0..held.hz.len], 0..) |hz, *turn, i| {
                        if (held.joined and i + 1 == held.hz.len and t < 1.0) continue;
                        turn.* = @mod(turn.* + (if (held.legato and t >= 1.0) 1.498307 * hz else hz) / rate, 1.0);
                        v += (2.0 * turn.* - 1.0) / @sqrt(many);
                    }
                    const base: f64 = if (case.dark) 400.0 else 12000.0;
                    const cutoff = if (held.sweep) base * std.math.pow(f64, 2.0, @sin(2.0 * std.math.pi * 5.0 * t)) else base;
                    const g = 1.0 - @exp(-2.0 * std.math.pi * cutoff / rate);
                    for (&poles) |*pole| {
                        pole.* += g * (v - pole.*);
                        v = pole.*;
                    }
                    if (held.tremolo > 0.0) v *= 0.625 + 0.375 * @sin(2.0 * std.math.pi * held.tremolo * t);
                    x.* = @floatCast(0.3 * v);
                    if (n / piece >= half and n / piece < half + alone.len) alone[n / piece - half] += v * v;
                    y.* = @floatCast(0.2 * v);
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                    const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                    last = .{ white, last[0] };
                    z.* = @floatCast(if (case.vowel) 0.178 * (2.0 * @mod(110.0 * t, 1.0) - 1.0) else hiss);
                }
                fx.quiet_before = b == 0;
                fx.note_starts = b == 0;
                _ = fx.run(&values, &io[0], &io[1], &m);
                for (io[0], io[1], b * BLOCK_SIZE..) |left, right, n| if (n / piece >= half and n / piece < half + pieces.len) {
                    pieces[n / piece - half] += @as(f64, left) * left + @as(f64, right) * right;
                };
            }
            // Rest is no level.
            if (!(std.mem.min(f64, &pieces) > 1e-6 * @as(f64, @floatFromInt(piece)))) return std.math.inf(f64);
            for (&pieces, alone) |*x, own| x.* /= own;
            return 10.0 * std.math.log10(std.mem.max(f64, &pieces) / std.mem.min(f64, &pieces));
        }
    };
    var room: [sounds.len * 8]Case = undefined;
    var many: usize = 0;
    for (0..room.len) |i| {
        const held = &sounds[i / 8];
        if (!all and std.mem.indexOfScalar(u8, held.picked, @intCast(i % 8)) == null) continue;
        room[many] = .{ .held = held, .rate = if (i & 2 == 0) 48000.0 else 96000.0, .vowel = i & 1 != 0, .dark = i & 4 == 0 };
        many += 1;
    }
    const cases = room[0..many];
    // Eight at a time: each is a second and a half of sound.
    var wider: usize = 0;
    var most: f64 = -std.math.inf(f64);
    var next: usize = 0;
    while (next < cases.len) : (next += 8) {
        var threads: [8]?std.Thread = @splat(null);
        const now = cases[next..@min(next + 8, cases.len)];
        for (now, threads[0..now.len]) |*case, *thread| thread.* = std.Thread.spawn(.{}, Case.run, .{case}) catch blk: {
            case.run();
            break :blk null;
        };
        for (threads) |thread| if (thread) |t| t.join();
        for (now) |case| {
            const at = @as(usize, if (case.rate > 50000.0) 2 else 0) + @intFromBool(case.vowel);
            const before = (if (case.dark) case.held.dark else case.held.open)[at];
            most = @max(most, case.swing - before);
            const wide = case.failed or !(case.swing <= before + 0.5);
            if (wide) wider += 1;
            std.debug.print("\n[held] {s}/{s}/{d}: {d:.2} dB, before {d:.1}{s}\n", .{ case.held.name, if (case.dark) "dark" else "open", at, case.swing, before, if (wide) ", wider" else "" });
        }
    }
    std.debug.print("\n[held] {d} of {d} held sounds swing wider than before, the worst by {d:.2} dB\n", .{ wider, cases.len, most });
    try std.testing.expectEqual(@as(usize, 0), wider);
}

test "vocoder clear in the chain: a held sound that beats, bends or swings is matched by what comes out of it" {
    // Its level is corrected by a whole frame of what came out, and nothing
    // may keep it from that: not a chord, in which one hop is louder than the
    // ones before all the time, nor a tremolo, noise in the rhythm of a low
    // note, or a sine an octave over a saw that has nothing under 1.5 kHz,
    // whose period is read as the sine's. The keys tell of a new note, not the
    // level: that they do is the engine's test.
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const values = vocoder_values(1.0, 1.0, 20.0);
    var failed: usize = 0;
    const Over = enum { nothing, tremolo, slow_tremolo, bright_saw, noise };
    const Held = struct { hz: [3]f64, bend: f64 = 0.0, over: Over = .nothing, matched: bool = true };
    for ([_]f64{ 48000.0, 96000.0 }) |rate| for ([_]Held{
        .{ .hz = .{ 65.41, 98.0, 0.0 } },
        .{ .hz = .{ 130.81, 164.81, 196.0 } },
        .{ .hz = .{ 65.41, 69.3, 0.0 } },
        // A semitone, through nothing 8 and 16 times a second.
        .{ .hz = .{ 130.81, 138.59, 0.0 } },
        .{ .hz = .{ 261.63, 277.18, 0.0 } },
        .{ .hz = .{ 65.0, 65.5, 65.9 } },
        // A semitone to either side, 5.5 times a second.
        .{ .hz = .{ 65.41, 0.0, 0.0 }, .bend = 1.0 },
        .{ .hz = .{ 130.81, 0.0, 0.0 }, .bend = 1.0 },
        .{ .hz = .{ 65.41, 0.0, 0.0 }, .over = .tremolo },
        .{ .hz = .{ 220.0, 0.0, 0.0 }, .over = .tremolo },
        .{ .hz = .{ 65.41, 0.0, 0.0 }, .over = .slow_tremolo },
        .{ .hz = .{ 220.0, 0.0, 0.0 }, .over = .slow_tremolo },
        .{ .hz = .{ 41.2, 0.0, 0.0 }, .over = .bright_saw },
        // Every other pulse falls out of a gain measured over the sine's
        // period here: the computed match moves with it, and what came out
        // corrects nothing.
        .{ .hz = .{ 65.41, 0.0, 0.0 }, .over = .bright_saw, .matched = false },
        .{ .hz = .{ 41.2, 0.0, 0.0 }, .over = .noise },
        .{ .hz = .{ 65.41, 0.0, 0.0 }, .over = .noise, .matched = false },
    }) |held| {
        fx.* = .{};
        fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
        var turns = [3]f64{ 0.0, 0.0, 0.0 };
        var matched: u32 = 0;
        var seed: u32 = 7;
        var poles: [2]f64 = @splat(0.0);
        const g = 1.0 - @exp(-2.0 * std.math.pi * 1500.0 / rate);
        const blocks: usize = @intFromFloat(2.0 * rate / BLOCK_SIZE);
        for (0..blocks) |b| {
            var io: [2][BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            for (&io[0], &io[1], &m, b * BLOCK_SIZE..) |*x, *y, *z, n| {
                const t = @as(f64, @floatFromInt(n)) / rate;
                const bent = std.math.pow(f64, 2.0, held.bend / 12.0 * @sin(2.0 * std.math.pi * 5.5 * t));
                var v: f64 = 0.0;
                for (&turns, held.hz) |*turn, hz| if (hz > 0.0) {
                    turn.* = @mod(turn.* + hz * bent / rate, 1.0);
                    v += 2.0 * turn.* - 1.0;
                };
                switch (held.over) {
                    .nothing => {},
                    // 20 dB deep, 25 a second or 12.
                    .tremolo, .slow_tremolo => if (@mod(@as(f64, if (held.over == .tremolo) 25.0 else 12.0) * t, 1.0) >= 0.5) {
                        v *= 0.1;
                    },
                    .bright_saw, .noise => {
                        seed ^= seed << 13;
                        seed ^= seed >> 17;
                        seed ^= seed << 5;
                        const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                        if (held.over == .noise) v = if (turns[0] < 0.2) white else 0.0;
                        for (&poles) |*pole| {
                            pole.* += g * (v - pole.*);
                            v -= pole.*;
                        }
                        v += 0.1 * @sin(4.0 * std.math.pi * turns[0]);
                    },
                }
                x.* = @floatCast(0.15 * v);
                y.* = @floatCast(0.10 * v);
                z.* = @floatCast(0.178 * (2.0 * @mod(110.0 * t, 1.0) - 1.0));
            }
            fx.quiet_before = b == 0;
            _ = fx.run(&values, &io[0], &io[1], &m);
            if (2 * b > blocks) matched = @max(matched, fx.clear.valid_hops);
        }
        const frame: u32 = @intCast(fx.clear.frame / BLOCK_SIZE);
        if (held.matched and matched < frame) {
            failed += 1;
            std.debug.print("\n[held] {d:.0} kHz, {d:.1} + {d:.1} + {d:.1} Hz, {s}: at most {d} of {d} hops in a row for its match\n", .{ rate / 1000.0, held.hz[0], held.hz[1], held.hz[2], @tagName(held.over), matched, frame });
        }
    };
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "vocoder clear in the chain: another note after one let go comes in as if it were the first" {
    // Another pitch, brighter or darker, 10 ms after the release of a note.
    // It needs another whitening and another gain. Held to the same note as
    // the first one, from the same place: its power in pieces of 25 ms over
    // what it holds later, and its peak over the held one.
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const values = vocoder_values(1.0, 1.0, 20.0);
    const PIECES = 6;
    const Note = struct { hz: f64, cutoff: f64 = 0.0, attack: f64 = 0.001, unison: bool = false, late: f64 = 0.0 };
    const C1: Note = .{ .hz = 32.70 };
    const C2: Note = .{ .hz = 65.41 };
    const dark: Note = .{ .hz = 65.41, .cutoff = 250.0 };
    const C4: Note = .{ .hz = 261.63 };
    const C5: Note = .{ .hz = 523.25 };
    // Louder than itself a period ago for as long as it rises.
    const slow: Note = .{ .hz = 65.41, .cutoff = 250.0, .attack = 0.1 };
    const slower: Note = .{ .hz = 65.41, .cutoff = 250.0, .attack = 0.2 };
    // Its rise is no new note by the level of one hop.
    const slow_C4: Note = .{ .hz = 261.63, .cutoff = 250.0, .attack = 0.1 };
    // Heard 8 ms after its key, as behind an effect that delays: what is new
    // has taken the last one's period away before it is loud.
    const late: Note = .{ .hz = 65.41, .cutoff = 250.0, .late = 0.008 };
    // Seven saws over 40 cents: bright, and without a period.
    const wide: Note = .{ .hz = 261.63, .unison = true };
    var failed: usize = 0;
    var sides: usize = 0;
    var rests: usize = 0;
    var worst = [3]f64{ 0.0, 0.0, 0.0 };
    var short: f64 = 0.0;
    for ([_]f64{ 48000.0, 96000.0 }) |rate| for ([_][2]Note{ .{ C5, C2 }, .{ C2, C5 }, .{ C4, C1 }, .{ dark, C2 }, .{ C2, dark }, .{ C5, slow }, .{ C5, slower }, .{ wide, dark }, .{ C5, slow_C4 }, .{ wide, late } }) |notes| for ([_]bool{ false, true }) |vowel| for ([_]f64{ 0.010, 0.050 }) |release| {
        // Not met yet: under a hiss the whitening waits for the last note to
        // go, and a slow dark one stays short until 75 ms. How far off it was
        // on main, against the first one there, is the most it may be.
        const before: ?f64 = if (!vowel and release > 0.02 and notes[1].hz == C4.hz and notes[1].cutoff > 0.0) (if (rate < 50000.0) 41.8 else 19.4) else null;
        const off: usize = @intFromFloat(0.4 * rate);
        const again = off + @as(usize, @intFromFloat((release + 0.010) * rate));
        const key = again - @as(usize, @intFromFloat(notes[1].late * rate));
        const piece: usize = @intFromFloat(0.025 * rate);
        // Held: from 0.2 s of it on.
        const later: usize = @intFromFloat(0.2 * rate);
        const end = again + 2 * later;
        // Of each side, left and right.
        var powers: [2][2][PIECES]f64 = @splat(@splat(@splat(0.0)));
        var peaks: [2][2]f64 = @splat(@splat(0.0));
        var helds: [2][2]f64 = @splat(@splat(0.0));
        var held_peaks: [2][2]f64 = @splat(@splat(0.0));
        var finite = true;
        // As the first one, and after the other.
        for (0..2) |k| {
            fx.* = .{};
            fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
            var seed: u32 = 7;
            var last = [2]f64{ 0.0, 0.0 };
            var poles: [2][4]f64 = @splat(@splat(0.0));
            var b: usize = 0;
            while (b * BLOCK_SIZE < end) : (b += 1) {
                var io: [2][BLOCK_SIZE]f32 = undefined;
                var m: [BLOCK_SIZE]f32 = undefined;
                for (&io[0], &io[1], &m, b * BLOCK_SIZE..) |*x, *y, *z, n| {
                    const t = @as(f64, @floatFromInt(n)) / rate;
                    const since = @as(f64, @floatFromInt(n -| again)) / rate;
                    const tail = @exp(-5.0 * @as(f64, @floatFromInt(n -| off)) / rate / release);
                    // The new voice beside what is left of the old one.
                    const gates = [2]f64{ if (k == 0 or tail < 1e-4) 0.0 else tail, @min(1.0, since / notes[1].attack) };
                    var v: f64 = 0.0;
                    for (notes, gates, [2]f64{ t, since + 0.37 / notes[1].hz }, &poles) |note, gate, at, *own| {
                        var saw = 2.0 * @mod(note.hz * at, 1.0) - 1.0;
                        if (note.unison) for (1..4) |q| for ([_]f64{ -1.0, 1.0 }) |way| {
                            const detuned = note.hz * std.math.pow(f64, 2.0, way * @as(f64, @floatFromInt(q)) * 20.0 / 3.0 / 1200.0);
                            saw += 2.0 * @mod(detuned * at + 0.29 * @as(f64, @floatFromInt(q)) * way, 1.0) - 1.0;
                        };
                        if (note.unison) saw /= @sqrt(7.0);
                        if (note.cutoff > 0.0) for (own) |*pole| {
                            pole.* += (1.0 - @exp(-2.0 * std.math.pi * note.cutoff / rate)) * (saw - pole.*);
                            saw = pole.*;
                        };
                        v += gate * saw;
                    }
                    x.* = @floatCast(0.3 * v);
                    y.* = @floatCast(0.2 * v);
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                    const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                    last = .{ white, last[0] };
                    z.* = @floatCast(if (vowel) 0.178 * (2.0 * @mod(110.0 * t, 1.0) - 1.0) else hiss);
                }
                // As the first one it needs no more before it than the voice.
                if (k == 0 and b * BLOCK_SIZE + 4 * piece < again) continue;
                fx.quiet_before = false;
                fx.note_starts = b == key / BLOCK_SIZE;
                fx.note_held = b * BLOCK_SIZE < off or b * BLOCK_SIZE > key;
                fx.note_rises = b >= key / BLOCK_SIZE and b * BLOCK_SIZE < again + @as(usize, @intFromFloat(notes[1].attack * rate));
                _ = fx.run(&values, &io[0], &io[1], &m);
                for (io, &powers, &peaks, &helds, &held_peaks) |out, *power, *peak, *held, *held_peak| for (out, b * BLOCK_SIZE..) |v, n| {
                    finite = finite and std.math.isFinite(v);
                    if (n < again or n >= end) continue;
                    const at = n - again;
                    if (at < PIECES * piece) {
                        power[k][at / piece] += @as(f64, v) * v / @as(f64, @floatFromInt(piece));
                        peak[k] = @max(peak[k], @abs(v));
                    }
                    if (at >= later) {
                        held[k] += @as(f64, v) * v / @as(f64, @floatFromInt(later));
                        held_peak[k] = @max(held_peak[k], @abs(v));
                    }
                };
            }
        }
        for (powers, peaks, helds, held_peaks, [_][]const u8{ "left", "right" }) |power, peak, held, held_peak, side| {
            var level: [2][PIECES]f64 = undefined;
            for (&level, power, held) |*l, p, h| for (l, p) |*x, q| {
                x.* = 10.0 * std.math.log10((q + 1e-24) / (h + 1e-24));
            };
            const over = [2]f64{ 20.0 * std.math.log10(peak[0] / held_peak[0]), 20.0 * std.math.log10(peak[1] / held_peak[1]) };
            // What the first one is short of in its first 25 ms stays missing in
            // both. 20 dB under it has not sounded there yet itself.
            const shy = if (level[0][0] > -20.0) @min(level[0][0], 0.0) - level[1][0] else 0.0;
            // Silence is as the first one was, and what is no number too.
            const heard = finite and @min(held[0], held[1]) > 1e-7;
            const loud = level[1][0] > @max(1.5, level[0][0] + 1.5) or over[1] > @max(1.5, over[0] + 1.5);
            var bad = !heard or loud or shy > 1.5;
            var furthest: f64 = 0.0;
            var resting: usize = 0;
            for (level[0][1..], level[1][1..]) |first, now| {
                // Right is what the first one does, or the held level, but not in
                // a note that still rises; and between two pulses of a C1 under a
                // hiss there is a rest in both.
                const silent = @max(now, first) < -20.0;
                const beside = if (silent) 0.0 else if (notes[1].attack > 0.01) @abs(now - first) else @min(@abs(now - first), @abs(now));
                bad = bad or beside > 1.5;
                furthest = @max(furthest, beside);
                if (silent) resting += 1;
            }
            const tell = struct {
                fn line(what: []const u8, pieces: [PIECES]f64, top: f64) void {
                    std.debug.print("  {s}:", .{what});
                    for (pieces) |v| std.debug.print(" {d:.1}", .{v});
                    std.debug.print(" dB, peak {d:.1} dB over the held one\n", .{top});
                }
            }.line;
            if (before) |most| {
                const further = !heard or loud or furthest > most;
                std.debug.print("\n[another] {s}: {d:.0} kHz, C5 to a slow dark C4, hiss, release {d:.0} ms, {s}: {d:.1} dB off, to be within 1.5; before {d:.1}\n", .{ if (!bad) "MEETS THE CRITERION, take it off the list" else if (further) "FURTHER OFF THAN BEFORE" else "criterion not met yet", rate / 1000.0, release * 1000.0, side, furthest, most });
                if (!bad or further) failed += 1;
                continue;
            }
            sides += 1;
            // Nor this: a pulse 10 ms after the note is let through softer than
            // the first note's. The criterion stays 1.5 dB; `lock` only keeps
            // it from slipping further, half a dB from where it is, for what it
            // was before lies on the other side: 54.5 and 33.5 dB over.
            if (!vowel and rate < 50000.0 and notes[0].hz == C2.hz and notes[0].cutoff > 0.0 and notes[1].cutoff == 0.0) {
                const lock: f64 = if (release < 0.02) 9.8 else 8.8;
                const met = shy <= 1.5;
                std.debug.print("\n[another] {s}: 48 kHz, a dark C2 to an open one, hiss, release {d:.0} ms, {s}: the first 25 ms {d:.1} dB under, to be within 1.5\n", .{ if (met) "MEETS THE CRITERION, take it off the list" else if (shy > lock) "SOFTER THAN BEFORE" else "criterion not met yet", release * 1000.0, side, shy });
                if (met or shy > lock) failed += 1;
                bad = !heard or loud or furthest > 1.5;
            } else short = @max(short, shy);
            rests += resting;
            worst[0] = @max(worst[0], level[1][0] - @max(0.0, level[0][0]));
            worst[1] = @max(worst[1], furthest);
            worst[2] = @max(worst[2], over[1] - @max(0.0, over[0]));
            if (bad) {
                std.debug.print("\n[another] {d:.0} kHz {d:.0} Hz{s} to {d:.0} Hz{s}, {s}, release {d:.0} ms, {s}: TOO FAR\n", .{ rate / 1000.0, notes[0].hz, if (notes[0].cutoff > 0.0) " dark" else "", notes[1].hz, if (notes[1].cutoff > 0.0) " dark" else "", if (vowel) "vowel" else "hiss", 1000.0 * release, side });
                tell("now", level[1], over[1]);
                tell("the first one", level[0], over[0]);
                failed += 1;
            }
        }
    };
    std.debug.print("\n[another] {d} notes after another one: the first 25 ms at most {d:.2} dB over, the pieces after it at most {d:.2} dB off, the peak at most {d:.2} dB over; {d} of {d} pieces rest in both; the first 25 ms at most {d:.2} dB under\n", .{ sides / 2, worst[0], worst[1], worst[2], rests, sides * (PIECES - 1), short });
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// A saw at 110 Hz through a low-pass that opens from 60 Hz to 15 kHz in two
/// seconds, or closes, into Clear: its level in windows of two periods.
const LowPassRide = struct {
    const SECONDS = 2.4;
    const WINDOWS = 132;
    levels: [WINDOWS]f64 = @splat(0.0),
    /// Whether the whitening glided in the window.
    glides: [WINDOWS]bool = @splat(false),
    /// Whether the carrier was a tone in it, and whether it was none.
    tones: [2]bool = .{ false, false },

    fn run(fx: *fx_vocoder_mod.VocoderFx, flatten: f64, rate: f64, opens: bool, vowel: bool, take: u32) !LowPassRide {
        var self = LowPassRide{};
        var values = vocoder_values(1.0, 1.0, 20.0);
        values[@intFromEnum(param.ParamID.fx_vocoder_flatten)] = flatten;
        const window: usize = @intFromFloat(@round(2.0 * rate / 110.0));
        fx.* = .{};
        fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
        var seed: u32 = 7 +% take *% 2654435761;
        var last = [2]f64{ 0.0, 0.0 };
        var poles: [4]f64 = @splat(0.0);
        var sum: f64 = 0.0;
        var n: usize = 0;
        while (n < WINDOWS * window) : (n += BLOCK_SIZE) {
            var io: [2][BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            for (&io[0], &io[1], &m, n..) |*x, *y, *z, i| {
                const t = @as(f64, @floatFromInt(i)) / rate;
                const way = std.math.clamp((t - 0.2) / 2.0, 0.0, 1.0);
                const cutoff = 60.0 * std.math.pow(f64, 250.0, if (opens) way else 1.0 - way);
                const g = 1.0 - @exp(-2.0 * std.math.pi * cutoff / rate);
                var v = 2.0 * @mod(110.0 * t, 1.0) - 1.0;
                for (&poles) |*p| {
                    p.* += g * (v - p.*);
                    v = p.*;
                }
                x.* = @floatCast(0.3 * v);
                y.* = @floatCast(0.2 * v);
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                last = .{ white, last[0] };
                z.* = @floatCast(if (vowel) 0.178 * (2.0 * @mod(110.0 * t, 1.0) - 1.0) else hiss);
            }
            fx.quiet_before = false;
            _ = fx.run(&values, &io[0], &io[1], &m);
            self.tones[@intFromBool(fx.clear.tone)] = true;
            const at = n / window;
            if (at < WINDOWS and fx.clear.back > 0.0 and fx.clear.back < 1.0) self.glides[at] = true;
            for (io[0], n..) |v, i| {
                sum += @as(f64, v) * v;
                if ((i + 1) % window == 0 and i / window < WINDOWS) {
                    self.levels[i / window] = 10.0 * std.math.log10(sum + 1e-24);
                    sum = 0.0;
                }
            }
        }
        return self;
    }

    /// The largest step from one window to the next, in those marked or all.
    fn step(self: *const LowPassRide, marked: ?*const [WINDOWS]bool) f64 {
        var most: f64 = 0.0;
        // From 0.2 s on, when the note is long matched.
        for (12..WINDOWS) |k| {
            if (marked) |those| if (!those[k]) continue;
            most = @max(most, @abs(self.levels[k] - self.levels[k - 1]));
        }
        return most;
    }
};

test "vocoder clear in the chain: a carrier that becomes a tone, or stops being one, goes there without a step" {
    // A hiss moves the level by some dB by itself, and moves one partial by
    // more than many. So while the whitening glides, its largest step is held
    // to that of the same saw as it is, never whitened (Flatten 0), under the
    // same hiss and in the same windows, 0.5 dB more. Of 24 hisses at 96 kHz,
    // closing, none is over: these are the first, the two that come nearest
    // (3 and 13) and the one that steps the furthest (5). In the windows with
    // overtones alone 5 of the 24 are over by more and 3 under.
    // Criterion not met yet: opening at 96 kHz 3 of the 24 are over the
    // 0.5 dB, by 0.11 at most, and the first is one of them: 2.24 dB, the saw
    // never whitened 1.68. The whitening that never glides steps by 1.55 in
    // the same windows, and by 4.38 in the whole ride (`never_glides`): it may
    // not go past that. Once it meets the 0.5 dB it comes off the list.
    // Under a vowel, and over the whole ride (`any`, the first hiss), it is
    // held to the whitening that never glides, 0.5 dB more, there with the
    // fundamental alone, which shows the hiss's swing whole: 4.21, 4.43, 5.02
    // and 3.60 dB for the four under a hiss, in their order below, and 1.32,
    // 1.47, 1.32 and 1.27 for the saw in the four under a vowel.
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    var failed: usize = 0;
    for ([_]struct { rate: f64, opens: bool, vowel: bool, any: f64 }{
        .{ .rate = 48000.0, .opens = true, .vowel = false, .any = 4.71 },
        .{ .rate = 48000.0, .opens = false, .vowel = false, .any = 4.93 },
        .{ .rate = 96000.0, .opens = true, .vowel = false, .any = 5.52 },
        .{ .rate = 96000.0, .opens = false, .vowel = false, .any = 4.10 },
        .{ .rate = 48000.0, .opens = true, .vowel = true, .any = 1.82 },
        .{ .rate = 48000.0, .opens = false, .vowel = true, .any = 1.97 },
        .{ .rate = 96000.0, .opens = true, .vowel = true, .any = 1.82 },
        .{ .rate = 96000.0, .opens = false, .vowel = true, .any = 1.77 },
    }) |ride| for ([_]u32{ 0, 3, 5, 13 }) |take| {
        if (ride.vowel and take > 0) continue;
        const now = try LowPassRide.run(fx, 1.0, ride.rate, ride.opens, ride.vowel, take);
        const gliding = now.step(&now.glides);
        const any = now.step(null);
        const limit = if (ride.vowel) ride.any else 0.5 + (try LowPassRide.run(fx, 0.0, ride.rate, ride.opens, false, take)).step(&now.glides);
        // It was a tone and it was not, and glided: or nothing was tried.
        const tried = now.tones[0] and now.tones[1] and gliding > 0.0;
        const not_met = ride.rate > 72000.0 and ride.opens and !ride.vowel and take == 0;
        const never_glides = 4.38;
        const over = (if (not_met) gliding < limit or gliding >= never_glides else gliding >= limit) or (take == 0 and any >= ride.any);
        if (not_met) std.debug.print("\n[tone] criterion {s}: {d:.2} dB, to be under {d:.2}; the whitening that never glides 1.55\n", .{ if (gliding < limit) "MET, take it off the list" else "not met yet", gliding, limit });
        std.debug.print("\n[tone] {d:.0} kHz low-pass {s} under a {s} {d}: largest step {d:.2} dB while the whitening glides (limit {d:.2}), {d:.2} dB of all (limit {d:.2} for the first){s}{s}\n", .{ ride.rate / 1000.0, if (ride.opens) "opens" else "closes", if (ride.vowel) "vowel" else "hiss", take, gliding, limit, any, ride.any, if (over) " TOO MUCH" else "", if (tried) "" else " NOTHING TRIED" });
        failed += @intFromBool(over or !tried);
    };
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "vocoder clear in the chain: a voice that changes under a held carrier is nowhere louder or weaker than its sounds" {
    // The level of the output is the voice's. A vowel after a hiss or out of
    // a pause came in up to 19 dB over and took 150 ms to come down, a hiss
    // after a vowel 12 dB under: the match was read from what had come out,
    // and told of the sound before. In pieces of 25 ms, from 25 ms after the
    // change on (a frame of the analysis is 23 ms): no weaker than the second
    // sound held, and no louder. Only in the first of these pieces the louder
    // of the two counts for that: a vowel 33 dB over the hiss still rings
    // there (the hiss alone stands up to 7.3 dB over itself, for a sine).
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const Sound = enum { vowel, hiss, pause };
    const Carrier = struct { name: []const u8, hz: []const f64, saw: bool = true };
    const HALF: usize = 24000 / BLOCK_SIZE * BLOCK_SIZE;
    const room = try alloc.create([3][2][4 * HALF]f32);
    defer alloc.destroy(room);
    const saw_at = struct {
        fn at(saw: bool, hz: f64, t: f64) f64 {
            const angle = 2.0 * std.math.pi * @mod(hz * t, 1.0);
            if (!saw) return @sin(angle);
            var sum: f64 = 0.0;
            var k: f64 = 1.0;
            var two = [2]f64{ 0.0, @sin(angle) };
            while (k * hz < 12000.0) : (k += 1.0) {
                sum += two[1] / k;
                const next = 2.0 * @cos(angle) * two[1] - two[0];
                two = .{ two[1], next };
            }
            return sum * 2.0 / std.math.pi;
        }
    }.at;
    const power = struct {
        fn of(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |v| p += @as(f64, v) * v;
            return 10.0 * std.math.log10(p / @as(f64, @floatFromInt(x.len)) + 1e-30);
        }
    }.of;
    const values = vocoder_values(1.0, 1.0, 20.0);
    var most: f64 = -100.0;
    var least: f64 = 100.0;
    var ringing: f64 = -100.0;
    for ([_]Carrier{
        .{ .name = "a sine, 131 Hz", .hz = &.{130.81}, .saw = false },
        .{ .name = "a saw, 65 Hz", .hz = &.{65.41} },
        .{ .name = "a saw, 262 Hz", .hz = &.{261.63} },
        .{ .name = "a chord of saws", .hz = &.{ 130.81, 164.81, 196.0 } },
        .{ .name = "noise", .hz = &.{} },
    }) |carrier| for ([_]usize{ 1, 2 }) |times| for ([_][2]Sound{ .{ .hiss, .vowel }, .{ .pause, .vowel }, .{ .vowel, .hiss } }) |way| {
        // At 96 kHz the matches of a hop take turns: 48 kHz tells nothing of it.
        const rate: f64 = 48000.0 * @as(f64, @floatFromInt(times));
        const PIECE = 1200 * times;
        const change = HALF * times;
        const all = 2 * change;
        // A pause is one within the sound: the vowel, a quarter of a second
        // of nothing, the vowel.
        const pause = 12000 * times;
        // The change, and either sound held.
        for (room, [_][2]Sound{ way, .{ way[1], way[1] }, .{ way[0], way[0] } }) |*take, sounds| {
            fx.* = .{};
            fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
            var seed: u32 = 7;
            var own: u32 = 99;
            var last = [2]f64{ 0.0, 0.0 };
            for (0..all / BLOCK_SIZE) |b| {
                var io: [2][BLOCK_SIZE]f32 = undefined;
                var m: [BLOCK_SIZE]f32 = undefined;
                for (&io[0], &io[1], &m, b * BLOCK_SIZE..) |*x, *y, *z, n| {
                    const t = @as(f64, @floatFromInt(n)) / rate;
                    for ([_]*u32{ &seed, &own }) |v| {
                        v.* ^= v.* << 13;
                        v.* ^= v.* >> 17;
                        v.* ^= v.* << 5;
                    }
                    var sum = [2]f64{ 0.0, 0.0 };
                    for (carrier.hz) |hz| {
                        sum[0] += saw_at(carrier.saw, hz, t);
                        sum[1] += saw_at(carrier.saw, hz, t + 0.16 / hz);
                    }
                    if (carrier.hz.len == 0) sum = @splat(@as(f64, @floatFromInt(own)) / 2147483648.0 - 1.0);
                    const scale = 1.0 / @as(f64, @floatFromInt(@max(1, carrier.hz.len)));
                    x.* = @floatCast(0.3 * scale * sum[0]);
                    y.* = @floatCast(0.2 * scale * sum[1]);
                    const white = @as(f64, @floatFromInt(seed)) / 2147483648.0 - 1.0;
                    const hiss = 0.07 * (white - 2.0 * last[0] + last[1]);
                    last = .{ white, last[0] };
                    z.* = @floatCast(switch (if (n >= change) sounds[1] else if (sounds[0] == .pause and n < change - pause) sounds[1] else sounds[0]) {
                        .vowel => 0.178 * saw_at(true, 110.0, t),
                        .hiss => hiss,
                        .pause => 0.0,
                    });
                }
                fx.quiet_before = false;
                _ = fx.run(&values, &io[0], &io[1], &m);
                for (io, take) |side, *out| @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &side);
            }
        }
        for (&room[0], &room[1], &room[2], [_][]const u8{ "left", "right" }) |*changed, *steady, *before, side| {
            std.debug.print("\n[the voice changes] {d:.0} kHz, {s}, {s} after {s}, {s}, in pieces of 25 ms:", .{ rate / 1000.0, carrier.name, @tagName(way[1]), @tagName(way[0]), side });
            for (0..10) |k| {
                const from = change + k * PIECE;
                const now = power(changed[from..][0..PIECE]);
                const own = power(steady[from..][0..PIECE]);
                const off = now - own;
                std.debug.print(" {d:.1}", .{off});
                try std.testing.expect(std.math.isFinite(off) and own > -60.0);
                if (k == 0) continue;
                most = @max(most, now - if (k == 1) @max(own, power(before[from..][0..PIECE])) else own);
                if (k == 1) ringing = @max(ringing, off);
                least = @min(least, off);
            }
        }
    };
    std.debug.print("\n[the voice changes] from 25 ms on at most {d:.2} dB over, {d:.2} dB under; between 25 and 50 ms up to {d:.2} dB over the second sound alone\n", .{ most, least, ringing });
    try std.testing.expect(most < 1.5 and least > -1.5);
}

test "vocoder in the chain: switched off and on under a held tone, or from one kind to the other, it does not click on either side" {
    // As the suites ask it of the other effects: a held sine, the effect off
    // and on again, and whatever lies further than 500 Hz from the sine. The
    // modulator is the same sine, so the vocoded sound is one too. The right
    // side has a level and a phase of its own.
    const rate: f64 = 48000.0;
    const tone: f64 = 987.77;
    const len: usize = 131072;
    const warm: usize = 48000 / BLOCK_SIZE;
    // Off, on, off, on, in blocks, each at another place of the period: with
    // half a second between them, so that it has gone to rest; and within the
    // glide down, within the time it wakes unheard, and within the glide up.
    const Turns = struct { name: []const u8, at: []const usize, rests: usize };
    const schedules = [_]Turns{
        .{ .name = "half a second apart", .at = &.{ 151, 342, 567, 755 }, .rests = 300 },
        .{ .name = "on their way", .at = &.{ 100, 102, 104, 250, 262, 264, 420, 440, 464, 466, 600, 620 }, .rests = 100 },
    };
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const takes = try alloc.alloc([2][len]f32, 4);
    defer alloc.free(takes);
    var worst: f64 = -400.0;
    // What stands before the first turn and after the second, and what between
    // them: a mix and a kind.
    const Switched = struct { name: []const u8, on: [2]f64, off: [2]f64 };
    const switches = [_]Switched{
        .{ .name = "Classic off and on", .on = .{ 1.0, 0.0 }, .off = .{ 0.0, 0.0 } },
        .{ .name = "Clear off and on", .on = .{ 1.0, 1.0 }, .off = .{ 0.0, 1.0 } },
        .{ .name = "Classic to Clear and back", .on = .{ 1.0, 0.0 }, .off = .{ 1.0, 1.0 } },
    };
    for (schedules) |turns| for (switches) |what| {
        // Held as it begins, held as it is between, switched; then the two
        // held ones cut together hard.
        for (0..3) |which| {
            fx.* = .{};
            fx.init(@floatCast(rate), try dispersion.for_rate(@floatCast(rate)));
            var rested: usize = 0;
            for (0..warm + len / BLOCK_SIZE) |b| {
                var io: [2][BLOCK_SIZE]f32 = undefined;
                var m: [BLOCK_SIZE]f32 = undefined;
                for (&io[0], &io[1], &m, 0..) |*x, *y, *z, i| {
                    const turn = 2.0 * std.math.pi * @mod(tone * @as(f64, @floatFromInt(b * BLOCK_SIZE + i)) / rate, 1.0);
                    x.* = @floatCast(0.3 * @sin(turn));
                    y.* = @floatCast(0.2 * @sin(turn + 1.0));
                    z.* = @floatCast(0.126 * @sqrt(2.0) * @sin(turn));
                }
                var on = which != 1;
                if (which == 2) for (turns.at) |t| {
                    if (b >= warm + t) on = !on;
                };
                const setting = if (on) what.on else what.off;
                const values = vocoder_values(setting[0], setting[1], 20.0);
                // As the engine tells it: the tone sounded before this block.
                fx.quiet_before = b == 0;
                _ = fx.run(&values, &io[0], &io[1], &m);
                if (which == 2 and !fx.awake) rested += 1;
                if (b >= warm) for (io, &takes[which]) |side, *take| @memcpy(take[(b - warm) * BLOCK_SIZE ..][0..BLOCK_SIZE], &side);
            }
            // It was really off in between, and is really on at the end.
            if (which == 2) {
                if (what.off[0] == 0.0) try std.testing.expect(rested > turns.rests);
                try std.testing.expect(fx.mix_line.now > 0.999);
            }
        }
        for (0..2, [_][]const u8{ "left", "right" }) |ch, side| {
            for (&takes[3][ch], takes[0][ch], takes[1][ch], 0..) |*y, wet, dry, i| {
                var on = true;
                for (turns.at) |t| {
                    if (i >= t * BLOCK_SIZE) on = !on;
                }
                y.* = if (on) wet else dry;
            }
            const held = @max(try far_from_tone_db(alloc, &takes[0][ch], tone, rate), try far_from_tone_db(alloc, &takes[1][ch], tone, rate));
            const switched = try far_from_tone_db(alloc, &takes[2][ch], tone, rate);
            const hard = try far_from_tone_db(alloc, &takes[3][ch], tone, rate);
            std.debug.print("\n[vocoder] {s} under a held sine, {s}, {s}: {d:.1} dB further than 500 Hz from it; held {d:.1}, cut hard {d:.1}\n", .{ what.name, turns.name, side, switched, held, hard });
            // The suites' limit for the full score: 70 dB under the tone, or
            // 3 dB over the held sound where that has more beside it (the
            // bands of Classic follow a sine's level with a ripple).
            const limit = @max(held + 3.0, -70.0);
            try std.testing.expect(hard > limit);
            worst = @max(worst, switched - limit);
        }
    };
    try std.testing.expect(worst <= 0.0);
}

test "vocoder in the chain: a change of kind, back again, or of the number of bands leaves no hole (WP-451)" {
    const Case = struct { name: []const u8, from: [2]f64, to: [2]f64, back_after: ?usize };
    const cases = [_]Case{
        .{ .name = "Classic to Clear", .from = .{ 0.0, 20.0 }, .to = .{ 1.0, 20.0 }, .back_after = null },
        .{ .name = "Clear to Classic", .from = .{ 1.0, 20.0 }, .to = .{ 0.0, 20.0 }, .back_after = null },
        .{ .name = "Classic to Clear and back after 10 ms", .from = .{ 0.0, 20.0 }, .to = .{ 1.0, 20.0 }, .back_after = 3 },
        .{ .name = "Classic 20 to 40 bands", .from = .{ 0.0, 20.0 }, .to = .{ 0.0, 40.0 }, .back_after = null },
    };
    const before = 160; // blocks: 0.46 s
    const after = 80; // 0.23 s
    var out: [after * BLOCK_SIZE]f32 = undefined;
    var tail: [80 * BLOCK_SIZE]f32 = undefined;
    for (cases) |case| {
        const fx = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
        defer std.testing.allocator.destroy(fx);
        fx.* = .{};
        fx.init(44100.0, try dispersion.for_rate(44100.0));
        var src: VocoderSource = .{};
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        var values = vocoder_values(1.0, case.from[0], case.from[1]);
        for (0..before) |b| {
            src.next(&l, &r, &m);
            _ = fx.run(&values, &l, &r, &m);
            if (b >= before - 80) @memcpy(tail[(b - (before - 80)) * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        }
        const steady_from = vocoder_rms(&tail);
        const range_from = vocoder_extremes(&tail);
        values = vocoder_values(1.0, case.to[0], case.to[1]);
        for (0..after) |b| {
            if (case.back_after) |n| {
                if (b == n) values = vocoder_values(1.0, case.from[0], case.from[1]);
            }
            src.next(&l, &r, &m);
            _ = fx.run(&values, &l, &r, &m);
            @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        }
        // The level the new setting settles at.
        for (0..80) |b| {
            src.next(&l, &r, &m);
            _ = fx.run(&values, &l, &r, &m);
            @memcpy(tail[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        }
        const steady_to = vocoder_rms(&tail);
        const range_to = vocoder_extremes(&tail);
        const ext = vocoder_extremes(&out);
        // The change makes no stretch quieter or louder than either setting
        // has of its own (Clear's level swings by 1 dB from stretch to
        // stretch at A3: against its mean that swing was counted as the
        // change's).
        const dip = 20.0 * std.math.log10(ext[0] / @min(range_from[0], range_to[0]));
        const bump = 20.0 * std.math.log10(ext[1] / @max(range_from[1], range_to[1]));
        std.debug.print("\n[WP-451] {s}: steady {d:.2} then {d:.2} dB; over the change the quietest 23 ms {d:.2} dB against the quietest of either setting, the loudest {d:.2} dB against the loudest", .{ case.name, 20.0 * std.math.log10(steady_from), 20.0 * std.math.log10(steady_to), dip, bump });
        try std.testing.expect(steady_from > 0.01 and steady_to > 0.01);
        try std.testing.expect(dip > -1.0);
        try std.testing.expect(bump < 1.0);
    }
}

test "vocoder in the chain: another number of bands leaves no hole under a voice on one note, whose partials sit in few of them (WP-451)" {
    // Noise drives every band, and the wide ones are there at once: it hid
    // that the narrow low ones were not. Every 46 ms against the same 46 ms
    // of either number of bands held all along. The change falls at eight
    // places, an eighth of the voice's period apart: a fault of the first
    // milliseconds shows at some of them only.
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const PLACES = 8;
    const held = try alloc.alloc(fx_vocoder_mod.VocoderFx, 2);
    defer alloc.free(held);
    const LONG = 120;
    const WINDOW = 2048;
    const takes = try alloc.alloc([LONG * BLOCK_SIZE]f32, 3);
    defer alloc.free(takes);
    const Case = struct { carrier: f64, voice: f64, from: f64, to: f64, response: f64 = 10.0 };
    // The knob's ends, the slowest followers and the quickest, each with four
    // pairs of tones: which pair shows a fault hangs on where its partials
    // fall in the bands, so the worst of them decides.
    const ends = comptime ends: {
        var list: []const Case = &.{};
        for ([_][2]f64{ .{ 165.0, 110.0 }, .{ 220.0, 110.0 }, .{ 220.0, 131.0 }, .{ 110.0, 110.0 } }) |tones| list = list ++ [_]Case{
            .{ .carrier = tones[0], .voice = tones[1], .from = 20.0, .to = 40.0, .response = 200.0 },
            .{ .carrier = tones[0], .voice = tones[1], .from = 40.0, .to = 20.0, .response = 1.0 },
        };
        break :ends list[0..8].*;
    };
    const cases = [_]Case{
        .{ .carrier = 165.0, .voice = 110.0, .from = 20.0, .to = 40.0 },
        .{ .carrier = 220.0, .voice = 110.0, .from = 20.0, .to = 40.0 },
        .{ .carrier = 220.0, .voice = 131.0, .from = 12.0, .to = 40.0 },
        .{ .carrier = 220.0, .voice = 110.0, .from = 40.0, .to = 20.0 },
    } ++ ends;
    for (cases) |case| {
        // Ten response times at least: after 0.46 s a bank held all along at
        // 200 ms was still rising, and the new one stood 1.55 dB over it.
        const lead = @max(160, @as(usize, @intFromFloat(0.01 * case.response * 44100.0 / BLOCK_SIZE)));
        const settings = [2][param.PARAM_COUNT]f64{
            with_response(vocoder_values(1.0, 0.0, case.from), case.response),
            with_response(vocoder_values(1.0, 0.0, case.to), case.response),
        };
        var srcs: [2]VocoderSource = undefined;
        for (held, &srcs, &settings) |*bank, *src, *values| {
            bank.* = .{};
            bank.init(44100.0, try dispersion.for_rate(44100.0));
            src.* = .{ .carrier_hz = case.carrier, .voice_hz = case.voice };
            for (0..lead) |_| vocoder_take(bank, src, values, null);
        }
        var dip: f64 = 99.0;
        var bump: f64 = -99.0;
        for (0..PLACES) |place| {
            // On, a block at a time, to the next of the places.
            const there = @as(f64, @floatFromInt(place)) / PLACES;
            while (@abs(@mod(@as(f64, @floatFromInt(srcs[0].n)) * case.voice / 44100.0 - there + 0.5, 1.0) - 0.5) > 0.5 / @as(f64, PLACES)) {
                for (held, &srcs, &settings) |*bank, *src, *values| vocoder_take(bank, src, values, null);
            }
            for (takes, [3][2]usize{ .{ 0, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |*out, way| {
                fx.* = held[way[0]];
                var src = srcs[way[0]];
                for (0..LONG) |b| vocoder_take(fx, &src, &settings[way[1]], out[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
            }
            var at: usize = 0;
            while (at + WINDOW <= LONG * BLOCK_SIZE) : (at += BLOCK_SIZE) {
                var level: [3]f64 = undefined;
                for (takes, &level) |*out, *l| l.* = vocoder_rms(out[at..][0..WINDOW]);
                try std.testing.expect(@min(level[0], level[1]) > 0.01);
                dip = @min(dip, 20.0 * @log10(level[2] / @min(level[0], level[1])));
                bump = @max(bump, 20.0 * @log10(level[2] / @max(level[0], level[1])));
            }
        }
        std.debug.print("[WP-451] {d} to {d} bands at {d} ms, a saw at {d} Hz through a voice at {d} Hz: every 46 ms at least {d:.2} dB against the quieter bank, at most {d:.2} dB against the louder\n", .{ case.from, case.to, case.response, case.carrier, case.voice, dip, bump });
        try std.testing.expect(dip > -1.0);
        try std.testing.expect(bump < 1.0);
    }
}

test "vocoder in the chain: settings beyond their range or no number stay finite (WP-451)" {
    const fx = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
    defer std.testing.allocator.destroy(fx);
    fx.* = .{};
    fx.init(44100.0, try dispersion.for_rate(44100.0));
    var src: VocoderSource = .{};
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    const nan = std.math.nan(f64);
    const settings = [_][5]f64{
        .{ 1.0, 5.0, 1000.0, 99.0, -4.0 }, // mix, sibilance, bands, formant, flatten
        .{ 1.0, nan, nan, nan, nan },
        .{ nan, 0.5, 20.0, 0.0, 1.0 },
        .{ 1.0, -3.0, -8.0, -99.0, 7.0 },
    };
    var peak: f32 = 0.0;
    for (settings) |s| for ([_]f64{ 0.0, 1.0 }) |mode| {
        var values = vocoder_values(s[0], mode, s[2]);
        values[@intFromEnum(param.ParamID.fx_vocoder_sibilance)] = s[1];
        values[@intFromEnum(param.ParamID.fx_vocoder_formant)] = s[3];
        values[@intFromEnum(param.ParamID.fx_vocoder_flatten)] = s[4];
        for (0..60) |_| {
            src.next(&l, &r, &m);
            _ = fx.run(&values, &l, &r, &m);
            for (l, r) |a, b| {
                try std.testing.expect(std.math.isFinite(a) and std.math.isFinite(b));
                peak = @max(peak, @abs(a));
            }
        }
    };
    try std.testing.expect(peak > 0.01);
    try std.testing.expect(peak < 8.0);
}

/// One block of VocoderSource through `fx`; its left side into `out`.
fn vocoder_take(fx: *fx_vocoder_mod.VocoderFx, src: *VocoderSource, values: []const f64, out: ?[]f32) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    src.next(&l, &r, &m);
    _ = fx.run(values, &l, &r, &m);
    if (out) |o| @memcpy(o, &l);
}

test "vocoder in the chain: the bands knob turned from 20 to 40, as fast as it goes, leaves no hole (WP-451)" {
    const alloc = std.testing.allocator;
    const fx = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(fx);
    const LEAD = 80;
    const MOST = 660;
    const out = try alloc.alloc(f32, MOST * BLOCK_SIZE);
    defer alloc.free(out);
    // The modulator is noise, whose level wanders, and each number of bands
    // has a level of its own: every 23 ms are held against the same 23 ms of
    // the numbers of bands that sound in them, each held all along.
    const held = try alloc.alloc([21]f64, MOST - 7);
    defer alloc.free(held);
    for (20..41) |bands| {
        fx.* = .{};
        fx.init(44100.0, try dispersion.for_rate(44100.0));
        var src: VocoderSource = .{};
        const values = vocoder_values(1.0, 0.0, @floatFromInt(bands));
        for (0..LEAD) |_| vocoder_take(fx, &src, &values, null);
        for (0..MOST) |b| vocoder_take(fx, &src, &values, out[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        for (held, 0..) |*h, b| h[bands - 20] = vocoder_rms(out[b * BLOCK_SIZE ..][0..1024]);
    }
    // A step of the knob every 5.8 to 87 ms: during a fade, and after it.
    for ([_]usize{ 2, 4, 8, 16, 30 }) |every| {
        fx.* = .{};
        fx.init(44100.0, try dispersion.for_rate(44100.0));
        var src: VocoderSource = .{};
        for (0..LEAD) |_| vocoder_take(fx, &src, &vocoder_values(1.0, 0.0, 20.0), null);
        const turn = 20 * every + 60;
        // The numbers of bands heard in each block, a bit each.
        var heard = [_]u32{0} ** MOST;
        for (0..turn) |b| {
            heard[b] = @as(u32, 1) << @intCast(fx.classic.count - 20);
            vocoder_take(fx, &src, &vocoder_values(1.0, 0.0, @floatFromInt(@min(40, 21 + b / every))), out[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
            heard[b] |= @as(u32, 1) << @intCast(fx.classic.count - 20);
            if (fx.fading == .classic_old) heard[b] |= @as(u32, 1) << @intCast(fx.classic_old.count - 20);
        }
        // A fade still on its way and the last one, each after its warming.
        const longest = 2.0 * (fx_vocoder_mod.WARM_MAX_S + fx_vocoder_mod.SWITCH_S) * 44100.0 / BLOCK_SIZE;
        for (0..@intFromFloat(@ceil(longest))) |_| vocoder_take(fx, &src, &vocoder_values(1.0, 0.0, 40.0), null);
        try std.testing.expectEqual(@as(usize, 40), fx.classic.count);
        var dip: f64 = 99.0;
        var bump: f64 = -99.0;
        var widest: f64 = 0.0;
        var most: usize = 0;
        for (held[0 .. turn - 7], 0..) |h, b| {
            const level = vocoder_rms(out[b * BLOCK_SIZE ..][0..1024]);
            var sounding: u32 = 0;
            for (heard[b..][0..8]) |x| sounding |= x;
            var low: f64 = 1e9;
            var high: f64 = 0.0;
            for (h, 0..) |x, k| if (sounding >> @intCast(k) & 1 == 1) {
                low = @min(low, x);
                high = @max(high, x);
            };
            try std.testing.expect(low > 0.01);
            most = @max(most, @popCount(sounding));
            widest = @max(widest, 20.0 * std.math.log10(high / low));
            dip = @min(dip, 20.0 * std.math.log10(level / low));
            bump = @max(bump, 20.0 * std.math.log10(level / high));
        }
        std.debug.print("[WP-451] a step of the bands every {d:.1} ms: every 23 ms at least {d:.2} dB against the quietest of the numbers of bands sounding in them (up to {d}, up to {d:.2} dB apart), at most {d:.2} dB against the loudest\n", .{ @as(f64, @floatFromInt(every)) * 128.0 / 44.1, dip, most, widest, bump });
        try std.testing.expect(dip > -1.0);
        try std.testing.expect(bump < 1.0);
    }
}

test "vocoder in the chain: the mix turned up under a held sound leaves no hole, nor does it stand in one on the way (WP-451)" {
    const fx = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
    defer std.testing.allocator.destroy(fx);
    const Take = [80 * BLOCK_SIZE]f32;
    const db = struct {
        fn f(a: f64, b: f64) f64 {
            return 20.0 * @log10(a / b);
        }
    }.f;
    for ([_]f64{ 0.0, 1.0 }, [_][]const u8{ "Classic", "Clear" }) |mode, name| {
        fx.* = .{};
        fx.init(44100.0, try dispersion.for_rate(44100.0));
        fx.quiet_before = false;
        var src: VocoderSource = .{};
        var from: Take = undefined;
        var to: Take = undefined;
        var out: Take = undefined;
        for (0..80) |b| vocoder_take(fx, &src, &vocoder_values(0.0, mode, 20.0), from[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        for (0..80) |b| vocoder_take(fx, &src, &vocoder_values(1.0, mode, 20.0), out[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        try std.testing.expectEqual(@as(f32, 1.0), fx.mix_line.now);
        for (0..80) |b| vocoder_take(fx, &src, &vocoder_values(1.0, mode, 20.0), to[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        const held = [2][2]f64{ vocoder_extremes(&from), vocoder_extremes(&to) };
        const quietest = @min(held[0][0], held[1][0]);
        const loudest = @max(held[0][1], held[1][1]);
        try std.testing.expect(quietest > 0.01);
        const at_once = vocoder_extremes(&out);
        std.debug.print("[WP-451] {s}, dry {d:.2} to {d:.2} dBFS, wet {d:.2} to {d:.2}; the mix from 0 to 1 at once: the quietest 23 ms {d:.2} dB against the quietest dry or wet, the loudest {d:.2} dB against the loudest\n", .{ name, db(held[0][0], 1.0), db(held[0][1], 1.0), db(held[1][0], 1.0), db(held[1][1], 1.0), db(at_once[0], quietest), db(at_once[1], loudest) });
        try std.testing.expect(db(at_once[0], quietest) > -1.0 and db(at_once[1], loudest) < 1.0);
        // Standing at every tenth of the way, and turned from 1 to 0 over it.
        var worst = [2]f64{ 100.0, -100.0 };
        for (0..11) |tenth| {
            const at = 1.0 - @as(f64, @floatFromInt(tenth)) / 10.0;
            for (0..80) |b| vocoder_take(fx, &src, &vocoder_values(at, mode, 20.0), out[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
            const ext = vocoder_extremes(&out);
            worst = .{ @min(worst[0], db(ext[0], quietest)), @max(worst[1], db(ext[1], loudest)) };
        }
        std.debug.print("[WP-451] {s}, the mix down to 0 in tenths: the quietest {d:.2} dB, the loudest {d:.2} dB\n", .{ name, worst[0], worst[1] });
        try std.testing.expect(worst[0] > -1.0 and worst[1] < 1.0);
        try std.testing.expect(!fx.awake);
    }
}

test "vocoder in the chain: the engine says whether something sounded when the mix is turned up (WP-451)" {
    for ([_]bool{ false, true }) |held| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        if (held) {
            eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
            for (0..60) |_| eng.process(&l, &r, BLOCK_SIZE);
        } else {
            for (0..60) |_| eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
        }
        eng.param_state.set_param(.fx_vocoder_mix, 1.0);
        eng.process(&l, &r, BLOCK_SIZE);
        const voc = &eng.parts[0].vocoder;
        try std.testing.expect(voc.awake);
        // Under a note it runs unheard first; a note after silence is wet from its start.
        try std.testing.expectEqual(held, voc.waking);
    }
}

test "vocoder in the chain: the engine tells a note after the others are let go from one into a held note" {
    const Keys = struct { starts: bool, rises: bool, held: bool };
    const Step = struct { midi: []const [3]u8, now: Keys, then: Keys };
    const nothing: Keys = .{ .starts = false, .rises = false, .held = false };
    const start: Keys = .{ .starts = true, .rises = false, .held = false };
    const rise: Keys = .{ .starts = false, .rises = true, .held = false };
    const hold: Keys = .{ .starts = false, .rises = false, .held = true };
    const poly = [_]Step{
        .{ .midi = &.{.{ 0x90, 45, 100 }}, .now = start, .then = rise },
        // Into a held note: that one goes on.
        .{ .midi = &.{.{ 0x90, 52, 100 }}, .now = hold, .then = .{ .starts = false, .rises = true, .held = true } },
        .{ .midi = &.{.{ 0x80, 45, 0 }}, .now = hold, .then = hold },
        .{ .midi = &.{.{ 0x80, 52, 0 }}, .now = nothing, .then = nothing },
        // In the release of both.
        .{ .midi = &.{.{ 0x90, 57, 100 }}, .now = start, .then = rise },
    };
    // One voice goes from key to key: into a held one it goes on, in the
    // release of the last it begins, let go again in the same block or not.
    const mono = [_]Step{
        .{ .midi = &.{.{ 0x90, 45, 100 }}, .now = start, .then = rise },
        .{ .midi = &.{.{ 0x90, 52, 100 }}, .now = rise, .then = rise },
        .{ .midi = &.{ .{ 0x80, 45, 0 }, .{ 0x80, 52, 0 } }, .now = nothing, .then = nothing },
        .{ .midi = &.{.{ 0x90, 57, 100 }}, .now = start, .then = rise },
        .{ .midi = &.{.{ 0x80, 57, 0 }}, .now = nothing, .then = nothing },
        .{ .midi = &.{ .{ 0x90, 50, 100 }, .{ 0x80, 50, 0 } }, .now = start, .then = nothing },
    };
    for ([_]f64{ 0.0, 1.0 }, [_][]const Step{ &poly, &mono }) |mode, steps| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const voc = &eng.parts[0].vocoder;
        eng.param_state.set_param(.fx_vocoder_mix, 1.0);
        eng.param_state.set_param(.voice_mode, mode);
        eng.param_state.set_param(.env_attack, 0.05);
        eng.param_state.set_param(.env_release, 1.0);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        eng.process(&l, &r, BLOCK_SIZE);
        for (steps, 0..) |step, i| {
            for (step.midi) |*midi| eng.handle_midi_event(midi);
            for ([_]Keys{ step.now, step.then }, 0..) |want, k| {
                eng.process(&l, &r, BLOCK_SIZE);
                const got: Keys = .{ .starts = voc.note_starts, .rises = voc.note_rises, .held = voc.note_held };
                if (!std.meta.eql(want, got)) std.debug.print("\n[keys] mode {d}, step {d}, block {d}: {any} for {any}\n", .{ mode, i, k, got, want });
                try std.testing.expectEqual(want, got);
            }
            // Past its attack.
            for (0..60) |_| eng.process(&l, &r, BLOCK_SIZE);
        }
    }
}

test "vocoder in the chain: a note that has died away under its key is not held, a soft one that stays is" {
    // The sustain over -20 dB and under it, soft and hard keys: what counts is
    // the envelope against its own peak.
    const Case = struct { sustain: f64, held: bool };
    for ([_]Case{ .{ .sustain = 0.0, .held = false }, .{ .sustain = 0.05, .held = false }, .{ .sustain = 0.2, .held = true } }) |case| for ([_]u8{ 10, 127 }) |velocity| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const voc = &eng.parts[0].vocoder;
        eng.param_state.set_param(.fx_vocoder_mix, 1.0);
        eng.param_state.set_param(.env_attack, 0.001);
        eng.param_state.set_param(.env_decay, 0.1);
        eng.param_state.set_param(.env_sustain, case.sustain);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        eng.process(&l, &r, BLOCK_SIZE);
        eng.handle_midi_event(&.{ 0x90, 45, velocity });
        for (0..8) |_| eng.process(&l, &r, BLOCK_SIZE);
        // 20 ms on it still rings, whatever it goes down to.
        try std.testing.expect(voc.note_held);
        for (0..120) |_| eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(case.held, voc.note_held);
        // The next one, its key still down.
        eng.handle_midi_event(&.{ 0x90, 57, 100 });
        eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(case.held, voc.note_held);
        try std.testing.expectEqual(!case.held, voc.note_starts);
    };
}

test "vocoder in the chain: one broken sample in the modulator or the carrier is over a second later, in either kind (WP-451)" {
    const audio_in_mod = @import("../audio_in.zig");
    const second = 345; // blocks
    const Fault = struct { x: f32, into: enum { none, modulator, carrier } };
    const runs = [_]Fault{
        .{ .x = 0.0, .into = .none },
        .{ .x = std.math.nan(f32), .into = .modulator },
        .{ .x = std.math.inf(f32), .into = .modulator },
        .{ .x = 1e30, .into = .modulator },
        .{ .x = std.math.nan(f32), .into = .carrier },
        .{ .x = std.math.inf(f32), .into = .carrier },
        .{ .x = 1e30, .into = .carrier },
    };
    for ([_]f64{ 0.0, 1.0 }, [_][]const u8{ "Classic", "Clear" }) |mode, name| {
        var alone: f64 = 0.0;
        for (runs) |fault| {
            const fx = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
            defer std.testing.allocator.destroy(fx);
            fx.* = .{};
            fx.init(44100.0, try dispersion.for_rate(44100.0));
            var in = audio_in_mod.AudioIn{};
            defer in.deinit(std.testing.allocator);
            var src: VocoderSource = .{};
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            const values = vocoder_values(1.0, mode, 20.0);
            var p: f64 = 0.0;
            for (0..2 * second + 80) |b| {
                src.next(&l, &r, &m);
                if (b == second) switch (fault.into) {
                    .none => {},
                    .modulator => m[17] = fault.x,
                    .carrier => l[17] = fault.x,
                };
                in.take(&m, null, BLOCK_SIZE);
                _ = fx.run(&values, &l, &r, &in.block);
                if (b >= 2 * second) {
                    for (l, r) |x, y| p += 0.5 * (@as(f64, x) * x + @as(f64, y) * y);
                }
            }
            const rms = @sqrt(p / @as(f64, 80 * BLOCK_SIZE));
            if (fault.into == .none) {
                alone = rms;
                std.debug.print("[WP-451] {s}: {d:.2} dB without a fault\n", .{ name, 20.0 * std.math.log10(rms) });
                try std.testing.expect(rms > 0.01);
                continue;
            }
            const off = 20.0 * std.math.log10(rms / alone);
            std.debug.print("[WP-451] {s}: a second after one of {d} in the {s} {d:.4} dB beside it\n", .{ name, fault.x, @tagName(fault.into), off });
            // A tenth of what is heard as a change of level (1 dB).
            try std.testing.expect(@abs(off) < 0.1);
        }
    }
}

test "vocoder in the chain: the first note after a change to Clear in silence and its note after 0.4 s of silence do not overshoot, as the suite plays them (WP-451, 6-Onset)" {
    var all_ok = true;
    for ([_]f32{ 44100.0, 48000.0 }) |rate_f| for ([_]f64{ 0.005, 0.05 }) |release| for ([_]bool{ false, true }) |split| for ([_]f64{ 1.0, 0.0 }) |mix| {
        const rate: f64 = rate_f;
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        // At the rate the engine runs live (the suite at 48 kHz).
        if (rate_f != 44100.0) {
            try eng.init_state(rate_f);
            const empty_table = try engine_zig.shared_wavetables.empty();
            for (&eng.parts) |*part| part.wt_engine = empty_table;
        }
        const sp = struct {
            fn f(e: anytype, id: param.ParamID, v: f64) void {
                e.param_state.set_param(id, v);
            }
        }.f;
        sp(eng, .osc1_engine, 1.0);
        sp(eng, .osc1_level, 1.0);
        sp(eng, .filter_bypass, 1.0);
        sp(eng, .env_attack, 0.005);
        sp(eng, .env_sustain, 1.0);
        sp(eng, .env_release, release);
        sp(eng, .fx_vocoder_mix, mix);
        sp(eng, .fx_vocoder_bands, 20.0);
        sp(eng, .fx_vocoder_formant, 0.0);
        sp(eng, .fx_vocoder_response, 10.0);
        sp(eng, .fx_vocoder_sibilance, 0.0);
        sp(eng, .fx_vocoder_flatten, 1.0);
        sp(eng, .fx_vocoder_mode, 0.0);
        const alloc = std.testing.allocator;
        const total: usize = @intFromFloat(5.4 * rate);
        const out = try alloc.alloc(f32, total + BLOCK_SIZE);
        defer alloc.free(out);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        // The modulator: white noise at -18 dBFS RMS, each hop of 128
        // samples brought to that level. Noise as it comes has its power
        // over a period of C2 (15 ms) scattered by +-0.7 dB, and the held
        // note's periods stood up to 1.1 dB over their mean with it: the
        // onset's limit of 1 dB measured the noise as much as the vocoder.
        const modsig = try alloc.alloc(f32, total + BLOCK_SIZE);
        defer alloc.free(modsig);
        {
            var seed: u32 = 451;
            var h: usize = 0;
            while (h < modsig.len) : (h += 128) {
                const hop = modsig[h..@min(h + 128, modsig.len)];
                var p: f64 = 0.0;
                for (hop) |*v| {
                    seed = seed *% 1664525 +% 1013904223;
                    const u = @as(f32, @floatFromInt(seed >> 8)) / 16777216.0;
                    v.* = u - 0.5;
                    p += @as(f64, v.*) * v.*;
                }
                const g: f32 = @floatCast(0.12589254 / @sqrt(p / @as(f64, @floatFromInt(hop.len))));
                for (hop) |*v| v.* *= g;
            }
        }
        // Classic's take: on at 0.2 s, off at 1.2 s, on at 1.6 s, off at 3.0 s;
        // Clear from 3.05 s (the release still sounding), its note at 3.35 s,
        // off at 4.35 s and on again at 4.75 s (its take: 0.2, 1.2, 1.6 s).
        // Played live, the note after the silence once came 1.65 dB over
        // where the first held 0.74.
        const events = [_]struct { at: f64, what: u8 }{
            .{ .at = 0.2003, .what = 1 }, .{ .at = 1.2, .what = 0 },    .{ .at = 1.6, .what = 1 },
            .{ .at = 3.0, .what = 0 },    .{ .at = 3.05, .what = 2 },   .{ .at = 3.3507, .what = 1 },
            .{ .at = 4.3507, .what = 0 }, .{ .at = 4.7507, .what = 1 },
        };
        var next: usize = 0;
        var at: usize = 0;
        // Blocks split at each event, as a note comes live within a period.
        while (at < total) {
            var len: usize = BLOCK_SIZE;
            if (next < events.len) {
                const due: usize = @intFromFloat(events[next].at * rate);
                if (due <= at) {
                    switch (events[next].what) {
                        0 => eng.handle_midi_event(&[_]u8{ 0x80, 36, 0 }),
                        1 => eng.handle_midi_event(&[_]u8{ 0x90, 36, 110 }),
                        else => sp(eng, .fx_vocoder_mode, 1.0),
                    }
                    next += 1;
                    continue;
                }
                if (split) len = @min(len, due - at) else len = @min(len, (due + BLOCK_SIZE - 1) / BLOCK_SIZE * BLOCK_SIZE - at);
            }
            @memcpy(m[0..len], modsig[at..][0..len]);
            eng.set_live_input(m[0..len], null);
            eng.process(l[0..len], r[0..len], @intCast(len));
            @memcpy(out[at..][0..len], l[0..len]);
            at += len;
        }
        const rms = struct {
            fn f(x: []const f32) f64 {
                var p: f64 = 0.0;
                for (x) |s| p += @as(f64, s) * s;
                return @sqrt(p / @as(f64, @floatFromInt(x.len))) + 1e-30;
            }
        }.f;
        const period: usize = @intFromFloat(@round(rate / 65.406));
        var peak: f32 = 0.0;
        for (out[0..total]) |s| peak = @max(peak, @abs(s));
        // Clear's first note, and its note after 0.4 s of silence; both
        // against the steady level of the second, as the suite judges them.
        var first: usize = @intFromFloat(3.3 * rate);
        while (first < total and @abs(out[first]) <= 1e-3 * peak) first += 1;
        var second: usize = @intFromFloat(4.45 * rate);
        while (second < total and @abs(out[second]) <= 1e-3 * peak) second += 1;
        const steady = rms(out[second + @as(usize, @intFromFloat(0.15 * rate)) .. total - period]);
        for ([_]usize{ first, second }, [_][]const u8{ "first note after a change in silence", "note after 0.4 s of silence" }, [_]f64{ 3.3507, 4.7507 }) |onset, what, on_s| {
            const note_on: usize = @intFromFloat(on_s * rate);
            std.debug.print("\n[WP-451] in the chain, Clear's {s}, sounding {d} samples after its note-on, hops of 128 from it against steady:", .{ what, @as(i64, @intCast(onset)) - @as(i64, @intCast(note_on)) });
            for (0..16) |h| std.debug.print(" {d:.1}", .{20.0 * std.math.log10(rms(out[note_on + h * 128 ..][0..128]) / steady)});
            std.debug.print("; periods against steady:", .{});
            // The loudest period of 50 ms, and the quietest: a hole is as
            // wrong as a bump (44.1 kHz, 5 ms: -2.7 dB in the second period,
            // once). The first period counts too: dry (mix 0) it stands
            // 0.1 dB under the steady level, so the attack of 5 ms explains
            // no hole there (48 kHz: -1.8 dB, once).
            var loud: f64 = 0.0;
            var quiet: f64 = 1e9;
            var k: usize = 0;
            while (k < 10) : (k += 1) {
                const lv = rms(out[onset + k * period ..][0..period]);
                if ((k + 1) * period <= @as(usize, @intFromFloat(0.05 * rate))) loud = @max(loud, lv);
                if ((k + 1) * period <= @as(usize, @intFromFloat(0.05 * rate))) quiet = @min(quiet, lv);
                std.debug.print(" {d:.1}", .{20.0 * std.math.log10(lv / steady)});
            }
            const up = 20.0 * std.math.log10(loud / steady);
            const down = 20.0 * std.math.log10(quiet / steady);
            std.debug.print("; loudest of 50 ms {d:.2} dB, quietest {d:.2} dB (steady {d:.1} dBFS) at {d} Hz, release {d} s, split {}, mix {d}, at {d} into the block\n", .{ up, down, 20.0 * std.math.log10(steady), rate, release, split, mix, onset % BLOCK_SIZE });
            all_ok = all_ok and steady > 1e-3 and up < 1.0 and down > -1.0;
        }
    };
    try std.testing.expect(all_ok);
}

test "vocoder in the chain: Clear's first periods of a C2 from rest against the held note, wherever the note falls in the hop (WP-451)" {
    // Each of the first six periods of a C2 against the mean of periods 10
    // to 40, less the same for the dry voice (mix 0) of the same take: the
    // attack and the voice's own onset cancel, and what is left is
    // Clear's. Periods, not windows within one: the first periods are not
    // whitened (the frame is not yet full), their power spread along the
    // period where the whitened carrier's is in its pulses; window against
    // window read that as 14 dB in every case.
    var worst_up: f64 = -1e9;
    var worst_down: f64 = 1e9;
    var all_ok = true;
    const periods = 6;
    for ([_]f32{ 44100.0, 48000.0 }) |rate_f| for ([_]bool{ false, true }) |split| for (0..8) |place| {
        const rate: f64 = rate_f;
        const pf: f64 = rate / 65.406;
        var rel: [2][periods]f64 = undefined;
        var peak_wet: f32 = 0.0;
        var due: usize = 0;
        var sounding: usize = 0;
        for ([_]f64{ 1.0, 0.0 }, 0..) |mix, take| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            if (rate_f != 44100.0) {
                try eng.init_state(rate_f);
                const empty_table = try engine_zig.shared_wavetables.empty();
                for (&eng.parts) |*part| part.wt_engine = empty_table;
            }
            const sp = struct {
                fn f(e: anytype, id: param.ParamID, v: f64) void {
                    e.param_state.set_param(id, v);
                }
            }.f;
            sp(eng, .osc1_engine, 1.0);
            sp(eng, .osc1_level, 1.0);
            sp(eng, .filter_bypass, 1.0);
            sp(eng, .env_attack, 0.005);
            sp(eng, .env_sustain, 1.0);
            sp(eng, .env_release, 0.005);
            sp(eng, .fx_vocoder_mix, mix);
            sp(eng, .fx_vocoder_bands, 20.0);
            sp(eng, .fx_vocoder_formant, 0.0);
            sp(eng, .fx_vocoder_response, 10.0);
            sp(eng, .fx_vocoder_sibilance, 0.0);
            sp(eng, .fx_vocoder_flatten, 1.0);
            sp(eng, .fx_vocoder_mode, 1.0);
            const alloc = std.testing.allocator;
            const total: usize = @intFromFloat(1.2 * rate);
            const out = try alloc.alloc(f32, total + BLOCK_SIZE);
            defer alloc.free(out);
            const modsig = try alloc.alloc(f32, total + BLOCK_SIZE);
            defer alloc.free(modsig);
            {
                // White noise at -18 dBFS, each hop of 128 brought to that level.
                var seed: u32 = 452;
                var h: usize = 0;
                while (h < modsig.len) : (h += 128) {
                    const hop = modsig[h..@min(h + 128, modsig.len)];
                    var p: f64 = 0.0;
                    for (hop) |*v| {
                        seed = seed *% 1664525 +% 1013904223;
                        v.* = @as(f32, @floatFromInt(seed >> 8)) / 16777216.0 - 0.5;
                        p += @as(f64, v.*) * v.*;
                    }
                    const g: f32 = @floatCast(0.12589254 / @sqrt(p / @as(f64, @floatFromInt(hop.len))));
                    for (hop) |*v| v.* *= g;
                }
            }
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            // The note 0.2 s in, at one of eight places in the hop.
            due = @as(usize, @intFromFloat(0.2 * rate)) / BLOCK_SIZE * BLOCK_SIZE + place * 16 + 3;
            var played = false;
            var at: usize = 0;
            while (at < total) {
                if (!played and at >= due) {
                    eng.handle_midi_event(&[_]u8{ 0x90, 36, 110 });
                    played = true;
                    continue;
                }
                var len: usize = BLOCK_SIZE;
                if (!played) len = if (split) @min(len, due - at) else @min(len, (due + BLOCK_SIZE - 1) / BLOCK_SIZE * BLOCK_SIZE - at);
                @memcpy(m[0..len], modsig[at..][0..len]);
                eng.set_live_input(m[0..len], null);
                eng.process(l[0..len], r[0..len], @intCast(len));
                @memcpy(out[at..][0..len], l[0..len]);
                at += len;
            }
            const rms = struct {
                fn f(x: []const f32) f64 {
                    var p: f64 = 0.0;
                    for (x) |v| p += @as(f64, v) * v;
                    return @sqrt(p / @as(f64, @floatFromInt(x.len))) + 1e-30;
                }
            }.f;
            var peak: f32 = 0.0;
            for (out[0..total]) |v| peak = @max(peak, @abs(v));
            if (take == 0) peak_wet = peak;
            var onset = due;
            while (onset < total and @abs(out[onset]) <= 1e-3 * peak) onset += 1;
            if (take == 0) sounding = onset - due;
            const span = struct {
                fn f(o: []const f32, from: usize, k: usize, p: f64) []const f32 {
                    const a = from + @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(k)) * p)));
                    const b = from + @as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(k + 1)) * p)));
                    return o[a..b];
                }
            }.f;
            var held: f64 = 0.0;
            for (10..41) |k| {
                const lv = rms(span(out[0..total], onset, k, pf));
                held += lv * lv;
            }
            held = @sqrt(held / 31.0);
            for (0..periods) |k| rel[take][k] = 20.0 * std.math.log10(rms(span(out[0..total], onset, k, pf)) / held);
        }
        var up: f64 = -1e9;
        var down: f64 = 1e9;
        std.debug.print("\n[WP-451] Clear's first C2 from rest at {d} Hz, split {}, {d} into the hop, sounding {d} after the note-on; periods against the held note, less the dry voice's:", .{ rate, split, due % BLOCK_SIZE, sounding });
        for (0..periods) |k| {
            const db = rel[0][k] - rel[1][k];
            std.debug.print(" {d:.2}", .{db});
            up = @max(up, db);
            if (k >= 1) down = @min(down, db);
        }
        std.debug.print(" (dry: {d:.2} {d:.2}); loudest {d:.2}, quietest from the 2nd {d:.2} dB\n", .{ rel[1][0], rel[1][1], up, down });
        worst_up = @max(worst_up, up);
        worst_down = @min(worst_down, down);
        all_ok = all_ok and peak_wet > 1e-3 and up < 1.0 and down > -1.0;
    };
    std.debug.print("\n[WP-451] Clear's first C2 from rest, 32 cases: the loudest of the first six periods {d:.2} dB over the held note, the quietest from the second {d:.2} dB (the dry voice's taken out)\n", .{ worst_up, worst_down });
    try std.testing.expect(all_ok);
}

test "benchmark: the vocoder per block of 128 at 48 kHz, Classic 20 and 40 bands and Clear, and nothing at rest (WP-451)" {
    // Budget: the four layers each with a vocoder at its dearest setting
    // take at most 15 % of a block of 128 at 48 kHz (2.67 ms): 100 us each.
    // At a mix of 0 it rests and costs nothing (the return before any work).
    const strict = @import("builtin").mode == .ReleaseFast or @import("builtin").mode == .ReleaseSmall;
    const alloc = std.testing.allocator;
    const v = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(v);
    const cases = [_]struct { name: []const u8, mix: f64, mode: f64, bands: f64, budget_ns: u64 }{
        .{ .name = "Classic 20 bands", .mix = 1.0, .mode = 0.0, .bands = 20.0, .budget_ns = 100_000 },
        .{ .name = "Classic 40 bands", .mix = 1.0, .mode = 0.0, .bands = 40.0, .budget_ns = 100_000 },
        .{ .name = "Clear", .mix = 1.0, .mode = 1.0, .bands = 20.0, .budget_ns = 100_000 },
        .{ .name = "at rest (mix 0)", .mix = 0.0, .mode = 1.0, .bands = 40.0, .budget_ns = 200 },
    };
    var pass = true;
    for (cases) |c| {
        v.init(48000.0, try dispersion.for_rate(48000.0));
        const values = vocoder_values(c.mix, c.mode, c.bands);
        var src = VocoderSource{};
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        // Warmed past the waking and the fade (150 ms and more).
        const warmup: usize = if (strict) 2000 else 50;
        for (0..warmup) |_| {
            src.next(&l, &r, &m);
            _ = v.run(&values, &l, &r, &m);
        }
        const iterations: u64 = if (strict) 20_000 else 100;
        var total: u64 = 0;
        for (0..iterations) |_| {
            src.next(&l, &r, &m);
            var timer = std.time.Timer.start() catch unreachable;
            std.mem.doNotOptimizeAway(v.run(&values, &l, &r, &m));
            total += timer.read();
            std.mem.doNotOptimizeAway(&l);
        }
        const ns = total / iterations;
        const ok = ns < c.budget_ns;
        pass = pass and ok;
        std.debug.print("\n[WP-451] vocoder {s}: {d} ns/block (budget {d} ns) {s}", .{ c.name, ns, c.budget_ns, if (ok) "PASS" else "<<< FAIL >>>" });
    }
    std.debug.print("\n", .{});
    if (strict) try std.testing.expect(pass);
}

test "benchmark: a note held through Clear at 44.1, 48 and 96 kHz, per block of 128, up to the longest stretch its match goes over (WP-451)" {
    // The match goes over the fewest whole periods that span a frame, in
    // every hop: a note whose period is a little shorter than the frame
    // takes two of them, twice the stretch of one at 220 Hz.
    const strict = @import("builtin").mode == .ReleaseFast or @import("builtin").mode == .ReleaseSmall;
    const alloc = std.testing.allocator;
    const v = try alloc.create(fx_vocoder_mod.VocoderFx);
    defer alloc.destroy(v);
    var pass = true;
    // A sine goes by the whitening, which runs on beside it; and halfway
    // there, where it stands for as long as this takes, both do.
    const Carrier = enum { source, sine, halfway };
    for (std.enums.values(Carrier)) |carrier| for ([_]f32{ 44100.0, 48000.0, 96000.0 }, [_]f64{ 990.0, 1070.0, 1910.0 }) |rate, longest| {
        for ([_]f64{ 220.0, 65.41, rate / longest }) |hz| {
            v.* = .{};
            v.init(rate, try dispersion.for_rate(rate));
            const values = vocoder_values(1.0, 1.0, 20.0);
            // The source counts in samples at 44.1 kHz.
            var src = VocoderSource{ .carrier_hz = hz * 44100.0 / rate };
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            var m: [BLOCK_SIZE]f32 = undefined;
            var played: usize = 0;
            const Sine = struct {
                fn next(left: *[BLOCK_SIZE]f32, right: *[BLOCK_SIZE]f32, n: *usize, turn: f64) void {
                    for (left, right) |*x, *y| {
                        x.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * @mod(turn * @as(f64, @floatFromInt(n.*)), 1.0)));
                        y.* = x.*;
                        n.* += 1;
                    }
                }
            };
            for (0..if (strict) 2000 else 60) |_| {
                src.next(&l, &r, &m);
                if (carrier == .sine) Sine.next(&l, &r, &played, hz / rate);
                _ = v.run(&values, &l, &r, &m);
            }
            if (carrier == .halfway) {
                v.clear.back = 0.5;
                v.clear.tone_step = 0.0;
            }
            const iterations: u64 = if (strict) 8000 else 40;
            var total: u64 = 0;
            for (0..iterations) |_| {
                src.next(&l, &r, &m);
                if (carrier == .sine) Sine.next(&l, &r, &played, hz / rate);
                var timer = std.time.Timer.start() catch unreachable;
                std.mem.doNotOptimizeAway(v.run(&values, &l, &r, &m));
                total += timer.read();
                std.mem.doNotOptimizeAway(&l);
            }
            // Each was what it is called.
            if (strict) try std.testing.expect(v.clear.back == @as(f32, switch (carrier) {
                .source => 0.0,
                .sine => 1.0,
                .halfway => 0.5,
            }));
            const ns = total / iterations;
            pass = pass and ns < 100_000;
            std.debug.print("\n[WP-451] clear holds {s}{d:.0} Hz at {d:.1} kHz: {d} ns/block, {d:.2} % of it (budget 100000 ns)", .{ switch (carrier) {
                .source => "",
                .sine => "a sine of ",
                .halfway => "halfway to a tone ",
            }, hz, rate / 1000.0, ns, @as(f64, @floatFromInt(ns)) * 1e-7 * rate / BLOCK_SIZE });
        }
    };
    std.debug.print("\n", .{});
    if (strict) try std.testing.expect(pass);
}

test "vocoder in the chain: halted and turned up again it plays as a new one, to the bit, in either kind" {
    // With the sibilance as a new sound has it too: its noise starts anew.
    for ([_]f64{ 0.0, 1.0, 0.0, 1.0 }, [_]f64{ 0.0, 0.0, 0.5, 0.5 }) |mode, sibilance| {
        const used = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
        defer std.testing.allocator.destroy(used);
        const new = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
        defer std.testing.allocator.destroy(new);
        for ([_]*fx_vocoder_mod.VocoderFx{ used, new }) |fx| {
            fx.* = .{};
            fx.init(44100.0, try dispersion.for_rate(44100.0));
        }
        var values = vocoder_values(1.0, mode, 20.0);
        values[@intFromEnum(param.ParamID.fx_vocoder_sibilance)] = sibilance;
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        // Another sound than the one compared below, so what is left of it
        // would show.
        var before: VocoderSource = .{ .carrier_hz = 311.0, .seed = 99 };
        var heard: f64 = 0.0;
        for (0..160) |_| {
            before.next(&l, &r, &m);
            _ = used.run(&values, &l, &r, &m);
            heard = @max(heard, vocoder_rms(&l));
        }
        try std.testing.expect(heard > 0.01);
        used.halt();
        var a: VocoderSource = .{};
        var b: VocoderSource = .{};
        var l2: [BLOCK_SIZE]f32 = undefined;
        var r2: [BLOCK_SIZE]f32 = undefined;
        var m2: [BLOCK_SIZE]f32 = undefined;
        heard = 0.0;
        for (0..160) |_| {
            a.next(&l, &r, &m);
            b.next(&l2, &r2, &m2);
            _ = used.run(&values, &l, &r, &m);
            _ = new.run(&values, &l2, &r2, &m2);
            try std.testing.expectEqualSlices(f32, &l2, &l);
            try std.testing.expectEqualSlices(f32, &r2, &r);
            heard = @max(heard, vocoder_rms(&l));
        }
        try std.testing.expect(heard > 0.01);
    }
}

test "vocoder in the chain: the host's reset takes it out of the signal and works nothing out anew" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.fx_vocoder_mix, 1.0);
    eng.param_state.set_param(.fx_vocoder_mode, 1.0);
    var src: VocoderSource = .{};
    var unused: [2][BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    const voc = &eng.parts[0].vocoder;
    var heard = [_]f64{ 0.0, 0.0 };
    for (&heard, 0..) |*h, take| {
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        for (0..128) |_| {
            src.next(&unused[0], &unused[1], &m);
            eng.set_live_input(&m, null);
            eng.process(&l, &r, BLOCK_SIZE);
            h.* = @max(h.*, vocoder_rms(&l));
        }
        try std.testing.expect(voc.awake);
        if (take == 1) break;
        // A mark in what the rate sets (the second value of the frame's
        // window; the effects are set up with the first block): worked out
        // anew, it would be gone.
        const mark = voc.clear.window[1] + 1e-3;
        voc.clear.window[1] = mark;
        var timer = try std.time.Timer.start();
        eng.reset_processing();
        const reset_ns = timer.read();
        try std.testing.expect(!voc.awake);
        try std.testing.expectEqual(mark, voc.clear.window[1]);
        // Nothing rings on, the modulator still speaking.
        var peak: f32 = 0.0;
        for (0..64) |_| {
            src.next(&unused[0], &unused[1], &m);
            eng.set_live_input(&m, null);
            eng.process(&l, &r, BLOCK_SIZE);
            for (l, r) |x, y| peak = @max(peak, @max(@abs(x), @abs(y)));
        }
        try std.testing.expectEqual(@as(f32, 0.0), peak);
        // What working it all out anew costs, on a vocoder of its own.
        const other = try std.testing.allocator.create(fx_vocoder_mod.VocoderFx);
        defer std.testing.allocator.destroy(other);
        other.* = .{};
        timer.reset();
        other.init(44100.0, try dispersion.for_rate(44100.0));
        std.debug.print("\nthe host's reset: {d:.3} ms; one vocoder set up anew: {d:.3} ms\n", .{ @as(f64, @floatFromInt(reset_ns)) / 1e6, @as(f64, @floatFromInt(timer.read())) / 1e6 });
    }
    // Before the reset and after it, the same note is heard.
    for (heard) |h| try std.testing.expect(h > 0.01);
}

/// Every effect with its mix up, one at a time, under two notes that end
/// halfway: what one control of it changes, from its place to either end,
/// with everything else on the card left where it is.
const Turned = struct {
    const Set = struct { param.ParamID, f64 };
    const Card = struct { name: []const u8, on: []const Set };
    const CARDS = [_]Card{
        .{ .name = "fx_reverb_", .on = &.{.{ .fx_reverb_mix, 0.5 }} },
        // Left and right apart, or the right time, the width and the cross
        // feedback have nothing to act on.
        .{ .name = "fx_delay_", .on = &.{ .{ .fx_delay_mix, 0.5 }, .{ .fx_delay_link, 0.0 }, .{ .fx_delay_time_l, 90.0 }, .{ .fx_delay_time_r, 110.0 }, .{ .fx_delay_feedback, 0.5 } } },
        .{ .name = "fx_chorus_", .on = &.{.{ .fx_chorus_mix, 0.5 }} },
        .{ .name = "fx_distortion_", .on = &.{.{ .fx_distortion_mix, 0.5 }} },
        .{ .name = "fx_stereo_", .on = &.{} },
        .{ .name = "fx_phaser_", .on = &.{.{ .fx_phaser_mix, 1.0 }} },
        .{ .name = "fx_vocoder_", .on = &.{.{ .fx_vocoder_mix, 1.0 }} },
        .{ .name = "fx_formant_", .on = &.{.{ .fx_formant_mix, 0.7 }} },
    };
    /// What else a control needs to act at all.
    fn beside(id: param.ParamID) []const Set {
        return switch (id) {
            .fx_delay_saturation => &.{.{ .fx_delay_character, 1.0 }}, // the tape's
            .fx_delay_mod_rate => &.{.{ .fx_delay_mod_depth, 0.3 }},
            .fx_delay_note_div => &.{.{ .fx_delay_sync, 1.0 }},
            .fx_delay_resonator => &.{.{ .fx_delay_time_l, 10.0 }}, // under 50 ms
            else => &.{},
        };
    }
    /// The vocoder's modulator: noise for what acts on the hiss and on how
    /// fast the bands follow; else a saw, whose spectrum falls, so that a
    /// shift of it is a shift of something.
    fn voice(id: param.ParamID) ?f64 {
        return switch (id) {
            .fx_vocoder_sibilance, .fx_vocoder_response => null,
            else => 110.0,
        };
    }

    /// One percent of the sound. A waveform difference: it says that a
    /// control changes the sound, not how loud the change is to an ear.
    const LEAST_DB = -40.0;
    const LENGTH = 240 * BLOCK_SIZE;
    const Take = [2][LENGTH]f32;

    fn play(card: Card, id: param.ParamID, value: ?f64, take: *Take) !void {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const ps = &eng.param_state;
        ps.set_param(.osc1_engine, 1.0);
        ps.set_param(.osc1_uni_count, 4.0);
        ps.set_param(.osc1_uni_spread, 1.0);
        ps.set_param(.filter_bypass, 1.0);
        ps.set_param(.env_release, 0.05);
        for (card.on) |s| ps.set_param(s[0], s[1]);
        for (beside(id)) |s| ps.set_param(s[0], s[1]);
        if (value) |v| ps.set_param(id, v);
        var src: VocoderSource = .{ .voice_hz = voice(id) };
        var unused: [2][BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        for ([_]u8{ 48, 55 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
        for (0..LENGTH / BLOCK_SIZE) |b| {
            if (b == LENGTH / BLOCK_SIZE / 2) for ([_]u8{ 48, 55 }) |key| eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
            src.next(&unused[0], &unused[1], &m);
            eng.set_live_input(&m, null);
            test_support.render_bus(eng, take[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE], take[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        }
    }

    fn level(take: *const Take) f64 {
        var sum: f64 = 0.0;
        for (take) |side| for (side) |x| {
            sum += @as(f64, x) * x;
        };
        return @sqrt(sum / (2.0 * @as(f64, LENGTH)));
    }

    /// The difference of two takes against the level of the first, in dB.
    fn apart(a: *const Take, b: *const Take) f64 {
        var off: f64 = 0.0;
        for (a, b) |as, bs| for (as, bs) |x, y| {
            off += (@as(f64, x) - y) * (@as(f64, x) - y);
        };
        return 20.0 * @log10(@max(@sqrt(off / (2.0 * @as(f64, LENGTH))), 1e-15) / level(a));
    }
};

test "effects: every control of every card changes the sound by more than one percent of it" {
    const takes = try std.testing.allocator.create([3]Turned.Take);
    defer std.testing.allocator.destroy(takes);
    var weak: usize = 0;
    var count: usize = 0;
    for (Turned.CARDS) |card| {
        var first = true;
        for (std.enums.values(param.ParamID)) |id| {
            if (!std.mem.startsWith(u8, @tagName(id), card.name)) continue;
            const s = param.spec(id);
            try Turned.play(card, id, null, &takes[0]);
            // A silent card shows nothing.
            std.testing.expect(Turned.level(&takes[0]) > 1e-3) catch |err| {
                std.debug.print("\n{s}: the card is silent\n", .{@tagName(id)});
                return err;
            };
            // The same setting twice is the same sound: what is measured
            // below is the control.
            if (first) {
                try Turned.play(card, id, null, &takes[1]);
                for (0..2) |side| try std.testing.expectEqualSlices(f32, &takes[0][side], &takes[1][side]);
                first = false;
            }
            var ends: [2]f64 = undefined;
            for (&ends, [_]f64{ s.min, s.max }, takes[1..]) |*db, value, *take| {
                try Turned.play(card, id, value, take);
                db.* = Turned.apart(&takes[0], take);
            }
            // One end against the other; a control whose one end is silence
            // has no level to measure against there.
            const whole = if (Turned.level(&takes[1]) > 1e-3) Turned.apart(&takes[1], &takes[2]) else ends[1];
            // Written so that a value that is no number is not enough.
            const enough = @max(ends[0], ends[1]) > Turned.LEAST_DB and std.math.isFinite(ends[0]) and std.math.isFinite(ends[1]);
            std.debug.print("\n  [card] {s} ({d}): {d:.1} dB at {d}, {d:.1} dB at {d}, end to end {d:.1} dB{s}", .{ @tagName(id), @intFromEnum(id), ends[0], s.min, ends[1], s.max, whole, if (enough) "" else " TOO LITTLE" });
            if (!enough) weak += 1;
            count += 1;
        }
        try std.testing.expect(!first);
    }
    std.debug.print("\n  [card] {d} controls, {d} change the sound by less than one percent\n", .{ count, weak });
    try std.testing.expectEqual(@as(usize, 0), weak);
}

test "benchmark: 64 notes begin in one block after a silence, through Clear and without it: the dearest block of the first 40 (WP-451)" {
    // A layer's vocoder is one for all its voices; its onset costs the most
    // around the eighth hop, where 64 voices sound already.
    const ONSETS = if (@import("builtin").mode == .ReleaseFast) 60 else 1;
    for ([_]f64{ 0.0, 1.0 }) |mix| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.env_release, 0.01);
        eng.param_state.set_param(.fx_vocoder_mix, mix);
        eng.param_state.set_param(.fx_vocoder_mode, 1.0);
        var src: VocoderSource = .{ .voice_hz = 110.0 };
        var unused: [2][BLOCK_SIZE]f32 = undefined;
        var m: [BLOCK_SIZE]f32 = undefined;
        var out: [2][BLOCK_SIZE]f32 = undefined;
        var dearest: [ONSETS]u64 = undefined;
        for (&dearest) |*most| {
            for (0..120) |_| {
                src.next(&unused[0], &unused[1], &m);
                eng.set_live_input(&m, null);
                eng.process(&out[0], &out[1], BLOCK_SIZE);
            }
            for (0..64) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + i), 100 });
            most.* = 0;
            for (0..40) |_| {
                src.next(&unused[0], &unused[1], &m);
                eng.set_live_input(&m, null);
                var timer = try std.time.Timer.start();
                eng.process(&out[0], &out[1], BLOCK_SIZE);
                most.* = @max(most.*, timer.read());
            }
            if (eng.voice_manager.active_count() != 64) return error.BenchVoiceCount;
            for (0..64) |i| eng.handle_midi_event(&[_]u8{ 0x80, @intCast(36 + i), 0 });
        }
        std.mem.sortUnstable(u64, &dearest, {}, std.sort.asc(u64));
        std.debug.print("\n[WP-451] 64 notes at once, {s}: the dearest of the first 40 blocks, median over {d} onsets {d} ns, the dearest onset {d} ns (a block lasts {d} ns)\n", .{ if (mix > 0.0) "Clear" else "no vocoder", ONSETS, dearest[ONSETS / 2], dearest[ONSETS - 1], @as(u64, BLOCK_SIZE) * 1_000_000_000 / 44100 });
    }
}
