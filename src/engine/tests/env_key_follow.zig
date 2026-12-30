//! The engine's tests: the decay and release of a voice's envelopes follow
//! its key (env_key_follow.zig), measured on the sound.

const std = @import("std");
const param = @import("../param.zig");
const voice_mod = @import("../voice_mod.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const sine_level = test_support.sine_level;

const FS: f64 = 44100.0;
/// What the amp envelope falls in its time: e^-5.
const FALL_DB: f64 = 43.4294;
/// How far the measured fall may be from the law, for times up to 8 s (the
/// multiplier of the envelope is an f32: 0.2 % there, and as much again for
/// the rounding of each step).
const WITHIN: f64 = 0.01;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

/// A sine, its filter open, at once at full level.
fn sine_engine(follow: f64) !*Engine {
    const eng = try create_test_engine();
    set(eng, .osc1_engine, 0.0);
    set(eng, .filter_cutoff, 20000.0);
    set(eng, .env_attack, 0.001);
    set(eng, .env_sustain, 0.0);
    set(eng, .env_key_follow, follow);
    return eng;
}

fn strike(eng: *Engine, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x90, key, 127 });
}

fn let_go(eng: *Engine, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
}

fn skip(eng: *Engine, blocks: usize) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..blocks) |_| render_bus(eng, &l, &r);
}

fn hz_of(key: u8) f64 {
    return 440.0 * std.math.exp2((@as(f64, @floatFromInt(key)) - 69.0) / 12.0);
}

/// How fast the note on `key` falls from here on (dB a second), over 0.35 of
/// the time it is meant to take. Two windows of a tenth of it each: a fall by
/// a constant factor weighs on both alike.
fn fall(eng: *Engine, key: u8, meant_s: f64) !f64 {
    const tenth = @max(4, @as(usize, @intFromFloat(0.1 * meant_s * FS / BLOCK_SIZE))) * BLOCK_SIZE;
    const apart = @max(8, @as(usize, @intFromFloat(0.25 * meant_s * FS / BLOCK_SIZE))) * BLOCK_SIZE;
    const left = try std.testing.allocator.alloc(f32, apart + tenth);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, apart + tenth);
    defer std.testing.allocator.free(right);
    render_bus(eng, left, right);
    const first = sine_level(left[0..tenth], hz_of(key));
    const second = sine_level(left[apart..][0..tenth], hz_of(key));
    return 20.0 * std.math.log10(first / second) * FS / @as(f64, @floatFromInt(apart));
}

fn expect_fall(want_s: f64, got: f64, key: u8, follow: f64, what: []const u8) !void {
    const want = FALL_DB / want_s;
    errdefer std.debug.print("{s}, key {d}, follow {d:.2}: {d:.3} dB/s, meant {d:.3} ({d:.3} %)\n", .{ what, key, follow, got, want, 100.0 * (got / want - 1.0) });
    try std.testing.expectApproxEqRel(want, got, WITHIN);
}

test "env key follow: decay and release fall by the law on every octave from key 24 to 96" {
    for ([_]f64{ 0.0, 0.5, 1.0 }) |follow| {
        var key: u8 = 24;
        while (key <= 96) : (key += 12) {
            // Without it every key is alike: two are enough.
            if (follow == 0.0 and key != 24 and key != 96) continue;
            const meant = std.math.exp2(-follow * (@as(f64, @floatFromInt(key)) - 60.0) / 12.0);
            {
                const eng = try sine_engine(follow);
                defer destroy_test_engine(eng);
                set(eng, .env_decay, 1.0);
                skip(eng, 1);
                strike(eng, key);
                skip(eng, 4);
                try expect_fall(meant, try fall(eng, key, meant), key, follow, "decay");
            }
            {
                const eng = try sine_engine(follow);
                defer destroy_test_engine(eng);
                set(eng, .env_sustain, 1.0);
                set(eng, .env_release, 1.0);
                skip(eng, 1);
                strike(eng, key);
                skip(eng, 8);
                let_go(eng, key);
                skip(eng, 1);
                try expect_fall(meant, try fall(eng, key, meant), key, follow, "release");
            }
        }
    }
}

test "env key follow: a decay or release turned under the note goes on with the note's factor, the follow itself is for the next" {
    const key: u8 = 84; // two octaves up: a quarter at 1
    const eng = try sine_engine(1.0);
    defer destroy_test_engine(eng);
    set(eng, .env_decay, 8.0);
    set(eng, .env_release, 8.0);
    skip(eng, 1);
    strike(eng, key);
    skip(eng, 4);
    try expect_fall(2.0, try fall(eng, key, 0.4), key, 1.0, "decay as struck");
    set(eng, .env_decay, 4.0);
    skip(eng, 1);
    try expect_fall(1.0, try fall(eng, key, 0.4), key, 1.0, "decay turned");
    // Turned off, and the decay moved so that the note takes its times again.
    set(eng, .env_key_follow, 0.0);
    set(eng, .env_decay, 6.0);
    skip(eng, 1);
    try expect_fall(1.5, try fall(eng, key, 0.4), key, 1.0, "decay turned, the follow off");
    let_go(eng, key);
    skip(eng, 1);
    try expect_fall(2.0, try fall(eng, key, 0.4), key, 1.0, "release");
    set(eng, .env_release, 2.0);
    skip(eng, 1);
    try expect_fall(0.5, try fall(eng, key, 0.2), key, 1.0, "release turned");
    // The next note has none of it.
    skip(eng, 800);
    strike(eng, key);
    skip(eng, 4);
    try expect_fall(6.0, try fall(eng, key, 0.8), key, 0.0, "the next note");
}

test "env key follow: a legato step keeps the times of the strike, a mono voice struck again takes the new key's" {
    for ([_]f64{ 1.0, 2.0 }) |mode| {
        const eng = try sine_engine(1.0);
        defer destroy_test_engine(eng);
        set(eng, .voice_mode, mode);
        set(eng, .env_decay, 2.0);
        skip(eng, 1);
        strike(eng, 48); // 4 s
        skip(eng, 8);
        strike(eng, 84); // 0.5 s
        skip(eng, 8);
        const meant: f64 = if (mode == 1.0) 0.5 else 4.0;
        try expect_fall(meant, try fall(eng, 84, 0.4), 84, 1.0, if (mode == 1.0) "struck again" else "legato");
    }
}

/// Which envelope a run listens to.
const Heard = enum { amp, filter, mod };

/// A saw on `key` whose times are `by` times those of the sound: 0.3 s held, let go, 0.3 s more.
fn take(heard: Heard, key: u8, follow: f64, by: f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set(eng, .env_key_follow, follow);
    set(eng, .env_attack, 0.02);
    set(eng, .env_sustain, 0.5);
    set(eng, .env_decay, 0.5 * (if (heard == .amp) by else 1.0 / factor_of(key, follow)));
    set(eng, .env_release, 0.5 * (if (heard == .amp) by else 1.0 / factor_of(key, follow)));
    if (heard == .filter) {
        set(eng, .filter_cutoff, 800.0);
        set(eng, .fenv_amount, 3.0);
        set(eng, .fenv_attack, 0.02);
        set(eng, .fenv_sustain, 0.5);
        set(eng, .fenv_decay, 0.5 * by);
        set(eng, .fenv_release, 0.5 * by);
    }
    if (heard == .mod) {
        const base = param.MOD_MATRIX_BASE;
        set(eng, @enumFromInt(base), voice_mod.SRC_MOD_ENV);
        set(eng, @enumFromInt(base + 1), 2.0); // the pitch
        set(eng, @enumFromInt(base + 2), 1.0);
        set(eng, .menv_attack, 0.02);
        set(eng, .menv_sustain, 0.5);
        set(eng, .menv_decay, 0.5 * by);
        set(eng, .menv_release, 0.5 * by);
    }
    skip(eng, 1);
    const right = try std.testing.allocator.alloc(f32, out.len);
    defer std.testing.allocator.free(right);
    const half = out.len / 2;
    strike(eng, key);
    render_bus(eng, out[0..half], right[0..half]);
    let_go(eng, key);
    render_bus(eng, out[half..], right[half..]);
}

fn factor_of(key: u8, follow: f64) f64 {
    return std.math.exp2(-follow * (@as(f64, @floatFromInt(key)) - 60.0) / 12.0);
}

test "env key follow: each of the three envelopes plays, sample for sample, as with the times of its key set by hand" {
    const frames = 2 * 104 * BLOCK_SIZE;
    const followed = try std.testing.allocator.alloc(f32, frames);
    defer std.testing.allocator.free(followed);
    const by_hand = try std.testing.allocator.alloc(f32, frames);
    defer std.testing.allocator.free(by_hand);
    const unfollowed = try std.testing.allocator.alloc(f32, frames);
    defer std.testing.allocator.free(unfollowed);
    for ([_]Heard{ .amp, .filter, .mod }) |heard| {
        errdefer std.debug.print("the {s} envelope\n", .{@tagName(heard)});
        // Two octaves up a quarter, two down four times: exact in f32.
        for ([_]u8{ 36, 84 }) |key| {
            try take(heard, key, 1.0, 1.0, followed);
            try take(heard, key, 0.0, factor_of(key, 1.0), by_hand);
            try std.testing.expectEqualSlices(f32, by_hand, followed);
            try take(heard, key, 0.0, 1.0, unfollowed);
            try std.testing.expect(test_support.signal_diff_rms(unfollowed, followed) > 1e-3);
        }
        // C4 is what the controls say.
        try take(heard, 60, 1.0, 1.0, followed);
        try take(heard, 60, 0.0, 1.0, unfollowed);
        try std.testing.expectEqualSlices(f32, unfollowed, followed);
    }
}

test "env key follow: the longest release on a low key ends when the longest the controls give does" {
    for ([_]f64{ 0.0, 1.0 }) |follow| {
        const eng = try sine_engine(follow);
        defer destroy_test_engine(eng);
        set(eng, .env_decay, 0.001);
        // From 0.001 down to the 0.0001 at which a voice ends: 2.3 of the 5 time constants of a release.
        set(eng, .env_sustain, 0.001);
        set(eng, .env_release, 10.0);
        skip(eng, 1);
        strike(eng, 24);
        skip(eng, 20);
        let_go(eng, 24);
        var blocks: usize = 0;
        while (sounding(eng) and blocks < 2200) : (blocks += 1) skip(eng, 1);
        const took = @as(f64, @floatFromInt(blocks * BLOCK_SIZE)) / FS;
        try std.testing.expectApproxEqRel(10.0 * @log(10.0) / 5.0, took, WITHIN);
    }
}

fn sounding(eng: *Engine) bool {
    for (&eng.voice_pool.hot) |*chunk| {
        for (chunk.active) |a| if (a) return true;
    }
    return false;
}
