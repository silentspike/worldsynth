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
const FX_FORMANT_FIRST = [FX_COUNT]FxKind{ .formant, .distortion, .phaser, .chorus, .delay, .reverb, .width };
const FX_FORMANT_LAST = [FX_COUNT]FxKind{ .distortion, .phaser, .chorus, .delay, .reverb, .width, .formant };
const FX_DELAY_FIRST = [FX_COUNT]FxKind{ .delay, .formant, .phaser, .chorus, .distortion, .reverb, .width };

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
    try std.testing.expectEqual([FX_COUNT]FxKind{ .distortion, .formant, .phaser, .chorus, .delay, .width, .reverb }, fx_order_of(1));
    try std.testing.expectEqual([FX_COUNT]FxKind{ .width, .reverb, .delay, .chorus, .phaser, .formant, .distortion }, fx_order_of(FX_ORDERS - 1));
    for (0..FX_ORDERS) |index| {
        const order = fx_order_of(index);
        var seen = [_]bool{false} ** FX_COUNT;
        for (order) |kind| {
            try std.testing.expect(!seen[@intFromEnum(kind)]);
            seen[@intFromEnum(kind)] = true;
        }
        try std.testing.expectEqual(index, fx_order_index(order));
    }
    const no_order = [_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -1.0, -0.5, 5039.5, 5040.0, 1e30 };
    for (no_order) |number| try std.testing.expectEqual(FX_ORDER_DEFAULT, Engine.fx_order_asked(number));
    // A number between two orders is the nearer one.
    try std.testing.expectEqual(FX_ORDER_DEFAULT, Engine.fx_order_asked(-0.4));
    try std.testing.expectEqual(fx_order_of(1), Engine.fx_order_asked(1.4));
    try std.testing.expectEqual(fx_order_of(FX_ORDERS - 1), Engine.fx_order_asked(5039.4));
}

test "fx_order: the effects stand where the parameter puts them" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    // The reverb first, from the first block on, in an engine nobody
    // prepared: delay and reverb are made before the chain runs, not by the
    // delay when its turn comes.
    const turned = [FX_COUNT]FxKind{ .reverb, .delay, .width, .distortion, .chorus, .phaser, .formant };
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

    // What is no number of an order is the order that was fixed, and so is
    // the 0 of a preset from before the order could be set.
    eng.param_state.set_param(.fx_order, 7000.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(FX_ORDER_DEFAULT, eng.part_at(0).fx_order);
    set_fx_order(eng, turned);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(turned, eng.part_at(0).fx_order);
    eng.param_state.set_param(.fx_order, std.math.nan(f64));
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(FX_ORDER_DEFAULT, eng.part_at(0).fx_order);
    set_fx_order(eng, turned);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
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
        .{ .reverb, .formant, .phaser, .chorus, .delay, .distortion, .width },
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
    set_fx_order(room, .{ .distortion, .formant, .chorus, .phaser, .delay, .reverb, .width });
    var bus: OutputBuses = .{};
    room.process_multi(&bus, BLOCK_SIZE);
    try std.testing.expectEqual(FxKind.chorus, room.part_at(0).fx_order[2]);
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
    set_fx_order(eng, .{ .reverb, .formant, .phaser, .chorus, .delay, .distortion, .width });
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
