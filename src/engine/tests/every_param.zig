//! The engine's tests: what must hold for every parameter, whatever it is
//! set to: nothing that is not a number arises inside the engine, and the
//! sound is back when the value is. The engine's output replaces such a
//! sample by silence and reports it (error_queue, nan_detected); the report
//! is what is asked for here, so a fault cannot hide behind the silence.
//! A debug build ends at an index or a conversion out of range besides.

const std = @import("std");
const param = @import("../param.zig");
const error_queue = @import("../../platform/error_queue.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const rms_of = test_support.rms_of;
const reset_like_ws = @import("voices.zig").reset_like_ws;

/// Every named parameter. A table, not an `inline for`: the bodies below
/// would be compiled once for each of them.
const IDS = std.enums.values(param.ParamID);

/// Renders `blocks` and returns the level; true in `broken` when a sample
/// that is not a number arose on the way or came out.
fn play(eng: *Engine, errors: *error_queue.ErrorQueue, blocks: usize, broken: *bool) f64 {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var sum: f64 = 0.0;
    for (0..blocks) |_| {
        render_bus(eng, &l, &r);
        const level = rms_of(&l) + rms_of(&r);
        if (!std.math.isFinite(level)) broken.* = true else sum += level;
    }
    while (errors.pop()) |e| {
        if (e.code == .nan_detected) broken.* = true;
    }
    return sum / @as(f64, @floatFromInt(blocks));
}

fn chord(eng: *Engine, velocity: u8) void {
    for ([_]u8{ 36, 60, 67, 96 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, velocity });
}

fn within(s: param.Spec, at: f64) f64 {
    const value = s.min + (s.max - s.min) * at;
    return if (s.whole) @round(value) else value;
}

test "every parameter: at either end of its range, alone, nothing that is not a number arises" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var errors = error_queue.ErrorQueue{};
    eng.error_queue = &errors;
    var wrong: usize = 0;
    for (IDS) |id| {
        const s = param.spec(id);
        for ([_]f64{ s.min, s.max }) |value| {
            reset_like_ws(eng, false);
            eng.param_state.set_param(.osc1_engine, 1.0);
            eng.param_state.set_param(id, value);
            chord(eng, 100);
            var broken = false;
            _ = play(eng, &errors, 6, &broken);
            if (broken) {
                wrong += 1;
                std.debug.print("{s} = {d:.3}: not a number\n", .{ @tagName(id), value });
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "every parameter: sounds drawn from the whole range of all of them hold no sample that is not a number" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var errors = error_queue.ErrorQueue{};
    eng.error_queue = &errors;
    var wrong: usize = 0;
    var silent: usize = 0;
    const SOUNDS = 96;
    for (0..SOUNDS) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        reset_like_ws(eng, false);
        // Every parameter anywhere in its range, one in four at an end. The
        // sound stays on: volume, level, the engine of the oscillator, every
        // key and velocity in the layer, and no slow start.
        for (IDS) |id| {
            const at = random.float(f64);
            const end = random.uintLessThan(u8, 8);
            eng.param_state.set_param(id, within(param.spec(id), if (end == 0) 0.0 else if (end == 1) 1.0 else at));
        }
        eng.param_state.set_param(.master_volume, 1.0);
        eng.param_state.set_param(.osc1_level, 1.0);
        eng.param_state.set_param(.osc1_engine, @floatFromInt(seed % 16));
        for ([_]param.ParamID{ .layer_on, .layer_level, .layer_key_low, .layer_key_high, .layer_vel_low, .layer_vel_high, .env_attack, .env_sustain }) |id| {
            eng.param_state.set_param(id, param.spec(id).default);
        }
        chord(eng, 100);
        var broken = false;
        const level = play(eng, &errors, 24, &broken);
        if (level < 1e-6) silent += 1;
        if (broken) {
            wrong += 1;
            std.debug.print("seed {d} (engine {d}): not a number\n", .{ seed, seed % 16 });
        }
    }
    std.debug.print("every parameter: {d} sounds, {d} silent, {d} with a sample that is not a number\n", .{ SOUNDS, silent, wrong });
    try std.testing.expectEqual(@as(usize, 0), wrong);
    // Two thirds have to sound, or the test says little.
    try std.testing.expect(silent <= SOUNDS / 3);
}

test "every parameter: an engine told only what is no number plays sample for sample what it plays untouched" {
    // Told by the window, and by a host while the notes sound.
    var out: [2][16 * BLOCK_SIZE]f32 = undefined;
    for (&out, 0..) |*sound, told| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        var r: [BLOCK_SIZE]f32 = undefined;
        if (told == 1) {
            for (0..param.PARAM_COUNT) |id| eng.param_state.set_param(@enumFromInt(id), std.math.nan(f64));
        }
        chord(eng, 100);
        for (0..16) |block| {
            if (told == 1 and block == 4) {
                for (0..param.PARAM_COUNT) |id| eng.set_param_rt(@intCast(id), std.math.nan(f64));
            }
            render_bus(eng, sound[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
        }
    }
    try std.testing.expect(rms_of(&out[0]) > 0.01);
    try std.testing.expectEqualSlices(f32, &out[0], &out[1]);
}
