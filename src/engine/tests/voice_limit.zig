//! The engine's tests: the most notes a layer sounds at a time
//! (voice_limit; VoiceManager.make_room), by the engine's own paths: keys,
//! the pedal, a release that rings, unison, MPE, the output.

const std = @import("std");
const param = @import("../param.zig");
const voice = @import("../../dsp/voice.zig");
const envelope = @import("../../dsp/envelope.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

/// A sine in layer A and B, the filter open, the amp envelope quick and full.
fn limited_engine(limit: f64) !*Engine {
    const eng = try create_test_engine();
    for (0..2) |layer| {
        const state = eng.layer_state(layer);
        state.set_param(.osc1_engine, 0.0);
        state.set_param(.osc1_level, 1.0);
        state.set_param(.filter_cutoff, 20000.0);
        state.set_param(.env_attack, 0.001);
        state.set_param(.env_sustain, 1.0);
        state.set_param(.env_release, 0.01);
    }
    set(eng, .voice_limit, limit);
    run(eng, 1);
    return eng;
}

fn run(eng: *Engine, blocks: usize) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..blocks) |_| render_bus(eng, &l, &r);
}

fn strike(eng: *Engine, channel: u8, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x90 | channel, key, 100 });
}

fn let_go(eng: *Engine, channel: u8, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x80 | channel, key, 0 });
}

/// The keys of a layer's notes that sound and are not fading, lowest first.
fn keys_of(eng: *const Engine, layer: u8, out: *[128]u8) []const u8 {
    var n: usize = 0;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |s| {
        if (!hot.active[s] or hot.env_stage[s] == .choke or cold.layer[s] != layer) continue;
        out[n] = cold.note[s];
        n += 1;
    };
    std.mem.sortUnstable(u8, out[0..n], {}, std.sort.asc(u8));
    return out[0..n];
}

test "voice limit: held keys, one voice or a unison of eight; the other layer sounds what it likes" {
    var out: [128]u8 = undefined;
    for ([_]f64{ 1.0, 8.0 }) |unison| for ([_]usize{ 1, 2, 8 }) |limit| {
        const eng = try limited_engine(@floatFromInt(limit));
        defer destroy_test_engine(eng);
        set(eng, .osc1_uni_count, unison);
        run(eng, 1);
        for (0..limit + 3) |i| {
            strike(eng, 0, @intCast(48 + i));
            eng.part_note(eng.part_at(1), true, @intCast(48 + i), 100, -1);
            run(eng, 4);
            try std.testing.expectEqual(@min(i + 1, limit), keys_of(eng, 0, &out).len);
        }
        try std.testing.expectEqual(limit + 3, keys_of(eng, 1, &out).len);
        // The bass, with the newest above it.
        const keys = keys_of(eng, 0, &out);
        try std.testing.expectEqual(@as(u8, @intCast(48 + limit + 2)), keys[keys.len - 1]);
        if (limit > 1) try std.testing.expectEqual(@as(u8, 48), keys[0]);
        // What gave way has faded and its voice is free.
        run(eng, 4);
        try std.testing.expectEqual(2 * limit + 3, eng.voice_manager.active_count());
    };
}

test "voice limit: a release that rings counts, and the note the pedal holds is held" {
    var out: [128]u8 = undefined;
    const eng = try limited_engine(2.0);
    defer destroy_test_engine(eng);
    set(eng, .env_release, 8.0);
    run(eng, 1);
    // Four short notes: with their releases never more than two.
    for ([_]u8{ 60, 64, 67, 71 }) |key| {
        strike(eng, 0, key);
        run(eng, 8);
        let_go(eng, 0, key);
        run(eng, 8);
        try std.testing.expect(keys_of(eng, 0, &out).len <= 2);
    }
    try std.testing.expectEqualSlices(u8, &.{ 67, 71 }, keys_of(eng, 0, &out));

    // The pedal down, the key of the youngest note let go: the pedal holds
    // it, so 79 takes the place of 72, the oldest but the bass.
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    set(eng, .voice_limit, 3.0);
    run(eng, 1);
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
    for ([_]u8{ 50, 72, 76 }) |key| {
        strike(eng, 0, key);
        run(eng, 8);
    }
    let_go(eng, 0, 76);
    run(eng, 8);
    try std.testing.expectEqualSlices(u8, &.{ 50, 72, 76 }, keys_of(eng, 0, &out));
    strike(eng, 0, 79);
    run(eng, 8);
    // 76 hangs on the pedal: were it taken as let go, it would be gone and 72 here.
    try std.testing.expectEqualSlices(u8, &.{ 50, 76, 79 }, keys_of(eng, 0, &out));
    // The pedal up: 76 rings out, and is the first to give way.
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
    run(eng, 8);
    strike(eng, 0, 81);
    run(eng, 8);
    try std.testing.expectEqualSlices(u8, &.{ 50, 79, 81 }, keys_of(eng, 0, &out));
}

test "voice limit: a held note that has decayed to nothing gives way before one that is heard, held or let go" {
    var out: [128]u8 = undefined;
    for ([_]bool{ false, true }) |rings| {
        const eng = try limited_engine(2.0);
        defer destroy_test_engine(eng);
        set(eng, .env_decay, 0.05);
        set(eng, .env_sustain, 0.0);
        set(eng, .env_release, 8.0);
        run(eng, 1);
        // A pluck under a key that stays down, the bass: silent after twice its decay, its voice still there.
        strike(eng, 0, 48);
        run(eng, 100);
        strike(eng, 0, 60);
        run(eng, 8);
        if (rings) let_go(eng, 0, 60);
        run(eng, 2);
        try std.testing.expectEqualSlices(u8, &.{ 48, 60 }, keys_of(eng, 0, &out));
        strike(eng, 0, 64);
        run(eng, 8);
        try std.testing.expectEqualSlices(u8, &.{ 60, 64 }, keys_of(eng, 0, &out));
    }
}

test "voice limit: MPE, each note a channel of its own, one key on two channels two notes" {
    var out: [128]u8 = undefined;
    const eng = try limited_engine(2.0);
    defer destroy_test_engine(eng);
    set(eng, .mpe_on, 1.0);
    run(eng, 1);
    strike(eng, 1, 60);
    run(eng, 4);
    strike(eng, 2, 60);
    run(eng, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 60 }, keys_of(eng, 0, &out));
    strike(eng, 3, 64);
    run(eng, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 64 }, keys_of(eng, 0, &out));
    strike(eng, 4, 67);
    run(eng, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 67 }, keys_of(eng, 0, &out));
}

test "voice limit: a note struck and let go between two blocks is heard before it gives way" {
    var out: [128]u8 = undefined;
    const eng = try limited_engine(3.0);
    defer destroy_test_engine(eng);
    set(eng, .env_release, 8.0);
    run(eng, 1);
    for ([_]u8{ 60, 64 }) |key| strike(eng, 0, key);
    run(eng, 8);
    for ([_]u8{ 60, 64 }) |key| let_go(eng, 0, key);
    run(eng, 8);
    // Two ring; 67 comes and goes before the block, and 71 after it.
    strike(eng, 0, 67);
    let_go(eng, 0, 67);
    strike(eng, 0, 71);
    const keys = keys_of(eng, 0, &out);
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualSlices(u8, &.{ 67, 71 }, keys[1..]);
}

test "voice limit: what gives way leaves by the fade, no step in the output" {
    const N = 4096;
    const AT = 2048; // when the third note comes
    const S = struct {
        fn take(limit: f64, keys: []const u8, third: ?u8, rec: *[N]f32) !void {
            const eng = try limited_engine(limit);
            defer destroy_test_engine(eng);
            var right: [N]f32 = undefined;
            for (keys) |key| strike(eng, 0, key);
            render_bus(eng, rec[0..AT], right[0..AT]);
            if (third) |key| strike(eng, 0, key);
            render_bus(eng, rec[AT..], right[AT..]);
        }
    };
    var open: [N]f32 = undefined;
    var limited: [N]f32 = undefined;
    var alone: [N]f32 = undefined;
    try S.take(0.0, &.{ 45, 57 }, 64, &open);
    try S.take(2.0, &.{ 45, 57 }, 64, &limited);
    try S.take(0.0, &.{57}, null, &alone); // the one that gives way
    const peak = blk: {
        var most: f32 = 0.0;
        for (alone[AT..]) |x| most = @max(most, @abs(x));
        break :blk most;
    };
    try std.testing.expect(peak > 0.05); // it is heard
    // The fade's steepest step, from its own curve.
    const fade: usize = @intFromFloat(@ceil(envelope.CHOKE_S * 44100.0));
    var steepest: f32 = 0.0;
    for (0..fade) |n| {
        const a = envelope.choke_gain(@as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(fade)));
        const b = envelope.choke_gain(@as(f32, @floatFromInt(n + 1)) / @as(f32, @floatFromInt(fade)));
        steepest = @max(steepest, @abs(a - b));
    }
    const allowed = test_support.steepest_step(alone[AT - 1 ..]) + peak * steepest;
    // What the limit took away: nothing before the third note, then the
    // note that gave way, growing to the whole of it within the fade. A
    // part in 1e-4 of its level for what f32 rounds in the two sums.
    const rounding = 1e-4 * peak;
    var worst: f32 = 0.0;
    for (1..N) |i| {
        const was = open[i - 1] - limited[i - 1];
        const is = open[i] - limited[i];
        if (i < AT) try std.testing.expectEqual(@as(f32, 0.0), is);
        worst = @max(worst, @abs(is - was));
        if (i > AT + fade + BLOCK_SIZE) try std.testing.expectApproxEqAbs(alone[i], is, rounding);
    }
    std.debug.print("  [WP-359] a note that gives way: steepest step {d:.6} of {d:.6} allowed, its peak {d:.6}\n", .{ worst, allowed, peak });
    try std.testing.expect(worst <= allowed + rounding);
}

test "voice limit: set at rest it is there for the first note" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    run(eng, 64);
    eng.set_param_rt(@intFromEnum(param.ParamID.voice_limit), 5.0);
    run(eng, 1);
    try std.testing.expectEqual(@as(u8, 5), eng.voice_manager.note_limit[0]);
}

test "voice limit: a value beyond its range is held at 128, and a lowered limit clears what is too many at the next note" {
    var out: [128]u8 = undefined;
    const eng = try limited_engine(300.0);
    defer destroy_test_engine(eng);
    try std.testing.expectEqual(@as(u8, 128), eng.voice_manager.note_limit[0]);
    for (0..100) |i| strike(eng, 0, @intCast(20 + i));
    run(eng, 4);
    try std.testing.expectEqual(@as(usize, 100), keys_of(eng, 0, &out).len);
    set(eng, .voice_limit, 3.0);
    run(eng, 4);
    // Nothing is cut under the hands: the next note makes the room.
    try std.testing.expectEqual(@as(usize, 100), keys_of(eng, 0, &out).len);
    strike(eng, 0, 125);
    try std.testing.expectEqualSlices(u8, &.{ 20, 119, 125 }, keys_of(eng, 0, &out));
}

test "voice limit: what rang in POLY rings out under a mono layer's note, whatever the limit" {
    var out: [128]u8 = undefined;
    const eng = try limited_engine(1.0);
    defer destroy_test_engine(eng);
    set(eng, .env_release, 8.0);
    run(eng, 1);
    strike(eng, 0, 60);
    run(eng, 8);
    let_go(eng, 0, 60);
    run(eng, 8);
    set(eng, .voice_mode, 1.0);
    run(eng, 1);
    strike(eng, 0, 67);
    run(eng, 8);
    try std.testing.expectEqualSlices(u8, &.{ 60, 67 }, keys_of(eng, 0, &out));
    // And the mono voice goes on with the next key: one note more is none.
    strike(eng, 0, 71);
    run(eng, 8);
    try std.testing.expectEqualSlices(u8, &.{ 60, 71 }, keys_of(eng, 0, &out));
}
