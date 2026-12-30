//! The sample engine's loop turned under a held note: its two points and its
//! crossfade, on every oscillator, at three rates. The file is a tone so low
//! that it hardly bends from one sample to the next, and the loop is never a
//! whole number of its periods: a mix or a place that is another from one
//! sample to the next stands out of it wherever it comes, in a block or
//! between two.

const std = @import("std");
const param = @import("../param.zig");
const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const test_support = @import("support.zig");
const write_float_wav = @import("oscillators.zig").write_float_wav;

/// The file: two seconds of a sine. Back and forth the tone turns round at
/// each end, a bend of up to twice its slope that belongs to it: there the
/// file is so low that this too is under the limit.
const FILE_RATE = 48_000;
const FORWARD_HZ = 48.0;
const PINGPONG_HZ = 2.0;
/// The sharpest bend that is no step: -60 dB of the sound, as every parameter
/// is held to.
const LIMIT_DB = -60.0;
const SETTLE = 200;
/// There and back once a second or so: every place of the loop is met.
const TURN = 1500;
const HALF_TURN = 190;

const Knob = struct { id: param.ParamID, from: f64, to: f64 };

fn knobs_of(osc: usize) [3]Knob {
    const P = param.ParamID;
    return .{
        .{ .id = ([_]P{ .osc1_smp_loop_start, .osc2_smp_loop_start, .osc3_smp_loop_start })[osc], .from = 0.05, .to = 0.5 },
        .{ .id = ([_]P{ .osc1_smp_loop_end, .osc2_smp_loop_end, .osc3_smp_loop_end })[osc], .from = 0.9, .to = 0.35 },
        .{ .id = ([_]P{ .osc1_smp_xfade, .osc2_smp_xfade, .osc3_smp_xfade })[osc], .from = 0.03, .to = 0.5 },
    };
}

/// The sharpest bend from sample to sample against the sound's level, in dB, and where.
fn sharpest(x: []const f32) struct { db: f64, at: usize } {
    var worst: f64 = 0.0;
    var at: usize = 0;
    for (x[2..], x[1 .. x.len - 1], x[0 .. x.len - 2], 2..) |c, b, a, i| {
        const bend = @abs(@as(f64, c) - 2.0 * @as(f64, b) + a);
        if (bend > worst) {
            worst = bend;
            at = i;
        }
    }
    return .{ .db = 20.0 * std.math.log10(@max(worst, 1e-12) / @max(test_support.rms_of(x), 1e-12)), .at = at };
}

/// The level of the quietest 0.1 s or so against all of it, in dB.
fn quietest_db(x: []const f32) f64 {
    const W = 40 * BLOCK_SIZE;
    var least = std.math.inf(f64);
    for (0..x.len / W) |k| least = @min(least, test_support.rms_of(x[k * W ..][0..W]));
    return 20.0 * std.math.log10(@max(least, 1e-12) / @max(test_support.rms_of(x), 1e-12));
}

/// One held note on oscillator `osc`, `knob` turned (null: at rest).
fn take(rate: f32, osc: usize, mode: f64, knob: ?Knob, path: []const u8, out: []f32) !void {
    const P = param.ParamID;
    const eng = try test_support.create_test_engine_at(rate);
    defer test_support.destroy_test_engine(eng);
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.osc1_level, 0.0);
    eng.param_state.set_param(([_]P{ .osc1_level, .osc2_level, .osc3_level })[osc], 0.5);
    eng.param_state.set_param(([_]P{ .osc1_engine, .osc2_engine, .osc3_engine })[osc], @floatFromInt(param.OSC_ENGINE_SAMPLE));
    eng.param_state.set_param(([_]P{ .osc1_smp_loop, .osc2_smp_loop, .osc3_smp_loop })[osc], mode);
    const bed = knobs_of(osc);
    for ([_]f64{ 0.21, 0.63, 0.25 }, bed) |value, k| eng.param_state.set_param(k.id, value);
    _ = try eng.set_sample_file(0, osc, path);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..20) |_| test_support.render_bus(eng, &l, &r);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..SETTLE) |_| test_support.render_bus(eng, &l, &r);
    for (0..TURN) |b| {
        if (knob) |k| {
            const phase: f64 = @as(f64, @floatFromInt(b % (2 * HALF_TURN))) / HALF_TURN;
            const way = if (phase <= 1.0) phase else 2.0 - phase;
            eng.param_state.set_param(k.id, k.from + (k.to - k.from) * way);
        }
        test_support.render_bus(eng, &l, &r);
        @memcpy(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
    }
}

test "sample engine: a loop point or the crossfade turned under a held note makes no step and does not end it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const wave = try a.alloc(f32, 2 * FILE_RATE);
    defer a.free(wave);
    var paths: [2][]u8 = undefined;
    for ([_]f64{ FORWARD_HZ, PINGPONG_HZ }, [_][]const u8{ "forward.wav", "pingpong.wav" }, &paths) |hz, name, *path| {
        for (wave, 0..) |*v, i| v.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / FILE_RATE));
        path.* = try write_float_wav(tmp.dir, name, wave, FILE_RATE);
    }
    defer for (paths) |path| a.free(path);
    const out = try a.alloc(f32, TURN * BLOCK_SIZE);
    defer a.free(out);

    // At rest the sound itself is under the limit, and a step of 1 % far over it.
    for ([_]f64{ 1.0, 2.0 }, paths) |mode, path| {
        try take(48_000.0, 0, mode, null, path, out);
        const rest = sharpest(out);
        const step: f32 = @floatCast(0.01 * test_support.rms_of(out));
        for (out[700 * BLOCK_SIZE ..]) |*v| v.* += step;
        const found = sharpest(out);
        std.debug.print("\n  at rest: {d:.1} dB; a step of 1 % put in at {d}: {d:.1} dB at {d}\n", .{ rest.db, 700 * BLOCK_SIZE, found.db, found.at });
        try std.testing.expect(rest.db < LIMIT_DB);
        try std.testing.expect(found.db > LIMIT_DB + 10.0 and found.at / 2 == 350 * BLOCK_SIZE); // it bends there and back
    }

    var stepped: usize = 0;
    var ended: usize = 0;
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0 }) |rate| {
        for ([_]f64{ 1.0, 2.0 }, paths) |mode, path| {
            for (0..3) |osc| {
                // One rate has every oscillator, the others the first.
                if (osc > 0 and rate != 48_000.0) continue;
                for (knobs_of(osc)) |k| {
                    try take(rate, osc, mode, k, path, out);
                    const bend = sharpest(out);
                    const quiet = quietest_db(out);
                    std.debug.print("  {d} Hz, {s}, {s}: {d:.1} dB at {d}, quietest {d:.1} dB\n", .{ rate, if (mode == 1.0) "forward" else "ping-pong", @tagName(k.id), bend.db, bend.at, quiet });
                    stepped += @intFromBool(!(bend.db < LIMIT_DB));
                    // (2 Hz has quiet tenths of a second of its own.)
                    ended += @intFromBool(mode == 1.0 and !(quiet > -20.0));
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), stepped);
    try std.testing.expectEqual(@as(usize, 0), ended);
}
