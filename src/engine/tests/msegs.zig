//! The engine's tests of the MSEGs (#540): a voice's own, one for the
//! layer, one free at the song's position; a shape set from outside; a
//! sustain let go without a step. Each fails on main as it was: there the
//! matrix had no source 19, and the MSEG was not in the engine at all.

const std = @import("std");
const param = @import("../param.zig");
const mseg = @import("../../dsp/mseg.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const sine_level = test_support.sine_level;

const FS: f64 = 44100.0;
const SRC_MSEG1: f64 = 19.0;
const TGT_CUTOFF: f64 = 0.0;
const TGT_LEVEL: f64 = 3.0;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

fn route(eng: *Engine, slot: usize, source: f64, target: f64, amount: f64) void {
    const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
    set(eng, @enumFromInt(base), source);
    set(eng, @enumFromInt(base + 1), target);
    set(eng, @enumFromInt(base + 2), amount);
}

/// Sine voices with a long release; MSEG 1 takes the level away (1 - its value).
fn mseg_engine(seconds: f64) !*Engine {
    const eng = try create_test_engine();
    set(eng, .osc1_engine, 0.0);
    set(eng, .filter_cutoff, 20000.0);
    set(eng, .env_attack, 0.001);
    set(eng, .env_sustain, 1.0);
    set(eng, .env_release, 2.0);
    set(eng, .mseg1_time, seconds);
    route(eng, 0, SRC_MSEG1, TGT_LEVEL, -1.0);
    return eng;
}

fn blocks(eng: *Engine, out: []f32) void {
    const right = std.testing.allocator.alloc(f32, out.len) catch unreachable;
    defer std.testing.allocator.free(right);
    render_bus(eng, out, right);
}

fn note(eng: *Engine, key: u8, velocity: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x90, key, velocity });
}

fn off(eng: *Engine, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
}

fn level(rec: []const f32, at: usize, hz: f64) f64 {
    return sine_level(rec[at .. at + 1024], hz);
}

test "msegs: MSEG 1 of each voice plays from its own note; a second note starts its own" {
    // The default triangle over 0.4 s on the level: full, gone at 0.2 s, full again.
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    var warm: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &warm);
    note(eng, 69, 127);
    const half: usize = 69 * BLOCK_SIZE; // 8832, 0.2 s
    const first = try std.testing.allocator.alloc(f32, half);
    defer std.testing.allocator.free(first);
    blocks(eng, first);
    note(eng, 81, 127);
    const second = try std.testing.allocator.alloc(f32, 4096);
    defer std.testing.allocator.free(second);
    blocks(eng, second);
    const start = level(first, 0, 440.0);
    const a_at_half = level(second, 0, 440.0);
    const b_at_start = level(second, 0, 880.0);
    try std.testing.expect(start > 0.1);
    try std.testing.expect(a_at_half < 0.08 * start);
    try std.testing.expect(b_at_start > 0.85 * start);
}

test "msegs: a layer MSEG is one for its notes; a note struck while a key is held joins it where it is" {
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    set(eng, .mseg1_trigger, 1.0);
    var warm: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &warm);
    note(eng, 69, 127);
    const first = try std.testing.allocator.alloc(f32, 69 * BLOCK_SIZE);
    defer std.testing.allocator.free(first);
    blocks(eng, first);
    note(eng, 81, 127);
    const second = try std.testing.allocator.alloc(f32, 4096);
    defer std.testing.allocator.free(second);
    blocks(eng, second);
    const start = level(first, 0, 440.0);
    try std.testing.expect(start > 0.1);
    try std.testing.expect(level(second, 0, 880.0) < 0.08 * start);
    // All keys up, a new one: the layer's MSEG starts again.
    off(eng, 69);
    off(eng, 81);
    blocks(eng, second);
    note(eng, 76, 127);
    blocks(eng, second);
    try std.testing.expect(level(second, 0, 659.255) > 0.5 * start);
}

test "msegs: a free MSEG in the tempo stands where the song's position puts it" {
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    set(eng, .mseg1_trigger, 2.0);
    set(eng, .mseg1_sync, 1.0);
    set(eng, .mseg1_beats, 8.0); // 1/4: one beat
    route(eng, 0, SRC_MSEG1, TGT_CUTOFF, 0.01);
    eng.set_host_tempo(120.0);
    var buf: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &buf);
    note(eng, 69, 127);
    for ([_]f64{ 10.25, 10.8, 3.0 }) |beat| {
        eng.set_host_position(beat);
        blocks(eng, &buf);
        // The last sample of the block: 128 samples on, 22050 a beat.
        const x = beat + @as(f64, BLOCK_SIZE) / 22050.0;
        const want = mseg.value_at(&mseg.DEFAULT, @floatCast(x - @floor(x)));
        try std.testing.expectApproxEqAbs(want, (&eng.voice_mod.parts[0]).glast[0], 2e-3);
    }
    eng.set_host_position(null);
}

test "msegs: a shape set from outside is the one the next note plays" {
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    var s = mseg.Shape{};
    s.count = 2;
    s.points[0] = .{ .x = 0.0, .y = 1.0 };
    s.points[1] = .{ .x = 1.0, .y = 1.0 };
    const set_to = eng.set_mod_shape(0, 0, s).?;
    try std.testing.expectEqual(@as(f32, 1.0), set_to.points[1].y);
    var warm: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &warm);
    note(eng, 69, 127);
    var rec: [4096]f32 = undefined;
    blocks(eng, &rec);
    // MSEG 1 at 1 the whole time: no level left.
    try std.testing.expect(level(&rec, 1024, 440.0) < 1e-3);
}

test "msegs: a sustain let go leaves it from its value, without a step in the level" {
    const eng = try mseg_engine(1.0);
    defer destroy_test_engine(eng);
    var s = mseg.Shape{};
    s.count = 4;
    s.points[0] = .{ .x = 0.0, .y = 0.0 };
    s.points[1] = .{ .x = 0.25, .y = 1.0 };
    s.points[2] = .{ .x = 0.5, .y = 0.5 };
    s.points[3] = .{ .x = 1.0, .y = 0.0 };
    s.has_loop = 1;
    s.loop_start = 2;
    s.loop_end = 2;
    _ = eng.set_mod_shape(0, 0, s);
    var warm: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &warm);
    note(eng, 69, 127);
    const held = try std.testing.allocator.alloc(f32, 200 * BLOCK_SIZE); // 0.58 s: at the sustain
    defer std.testing.allocator.free(held);
    blocks(eng, held);
    off(eng, 69);
    const after = try std.testing.allocator.alloc(f32, 120 * BLOCK_SIZE);
    defer std.testing.allocator.free(after);
    blocks(eng, after);
    const before_off = level(held, held.len - 1024, 440.0);
    const after_off = level(after, 0, 440.0);
    // At the sustain, half the level; just after, the same (the release
    // runs from 0.5 down over 0.5 s, the amp's over 2 s).
    try std.testing.expect(before_off > 0.05);
    try std.testing.expectApproxEqRel(before_off, after_off, 0.06);
    // The MSEG itself in its release: 0.348 s of the 0.5 s from 0.5 down
    // to 0, a straight line: 0.152. (The level falls with the amp's release.)
    const st = &eng.voice_mod.voices[(&eng.voice_mod.parts[0]).last_voice.?];
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * (1.0 - 120.0 * 128.0 / 22050.0)), st.last_mseg[0], 0.01);
}

test "msegs: a free MSEG held to the song's position over ten seconds steps no more than its smoothing lets it (review R2)" {
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    var s = mseg.Shape{};
    s.count = 3;
    s.points[0] = .{ .x = 0.0, .y = 0.0 };
    s.points[1] = .{ .x = 0.5, .y = 1.0, .kind = 2 };
    s.points[2] = .{ .x = 1.0, .y = 0.0, .kind = 2 };
    _ = eng.set_mod_shape(0, 0, s);
    set(eng, .mseg1_trigger, 2.0);
    set(eng, .mseg1_sync, 1.0);
    set(eng, .mseg1_beats, 8.0);
    set(eng, .mseg1_smooth, 0.2);
    route(eng, 0, SRC_MSEG1, TGT_CUTOFF, 0.01);
    eng.set_host_tempo(128.0);
    var buf: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &buf);
    note(eng, 69, 127);
    const per_block: f64 = @as(f64, BLOCK_SIZE) * 128.0 / 60.0 / 44100.0;
    var beat: f64 = 1.0;
    var last: f32 = (&eng.voice_mod.parts[0]).glast[0];
    var worst: f32 = 0.0;
    for (0..3445) |_| {
        eng.set_host_position(beat);
        blocks(eng, &buf);
        beat += per_block;
        const now = (&eng.voice_mod.parts[0]).glast[0];
        worst = @max(worst, @abs(now - last));
        last = now;
    }
    eng.set_host_position(null);
    // A step of 1 through a 0.2 s smoothing: at most 1 - e^(-128/8820) a sample, 128 a block.
    try std.testing.expect(worst < 0.02);
}

test "msegs: a free MSEG with random points on a clock that jitters keeps what it drew: no jumps within a segment" {
    const eng = try mseg_engine(0.4);
    defer destroy_test_engine(eng);
    var s = mseg.Shape{};
    s.count = 3;
    s.points[0] = .{ .x = 0.0, .y = 0.5, .jitter = 0.5 };
    s.points[1] = .{ .x = 0.5, .y = 0.5, .jitter = 0.5 };
    s.points[2] = .{ .x = 1.0, .y = 0.5, .jitter = 0.5 };
    _ = eng.set_mod_shape(0, 0, s);
    set(eng, .mseg1_trigger, 2.0);
    set(eng, .mseg1_sync, 1.0);
    set(eng, .mseg1_beats, 8.0);
    route(eng, 0, SRC_MSEG1, TGT_CUTOFF, 0.01);
    eng.set_host_tempo(120.0);
    var buf: [BLOCK_SIZE]f32 = undefined;
    blocks(eng, &buf);
    note(eng, 69, 127);
    const per_block: f64 = @as(f64, BLOCK_SIZE) * 2.0 / 44100.0;
    var rng = std.Random.DefaultPrng.init(3);
    const length = mseg.BEATS[8];
    var last: ?f32 = null;
    var inner: usize = 0;
    var worst: f32 = 0.0;
    for (0..2000) |k| {
        const beat = 1.0 + per_block * @as(f64, @floatFromInt(k));
        // Half a millisecond either way, as a clock over a cable.
        eng.set_host_position(beat + (rng.random().float(f64) - 0.5) * 0.002);
        blocks(eng, &buf);
        const now = (&eng.voice_mod.parts[0]).glast[0];
        // Well inside a segment a block moves it little: two ends at most 1 apart.
        const at = @mod(beat / length, 0.5);
        if (at > 0.03 and at < 0.47) {
            if (last) |l| {
                worst = @max(worst, @abs(now - l));
                inner += 1;
            }
            last = now;
        } else last = null;
    }
    eng.set_host_position(null);
    try std.testing.expect(inner > 500);
    const per = (per_block + 0.002) / (0.5 * length);
    errdefer std.debug.print("\n  a block moved it by {d:.4}, its segment allows {d:.4}\n", .{ worst, per });
    try std.testing.expect(worst <= per + 1e-3);
}
