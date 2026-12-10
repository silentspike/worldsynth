//! The engine's tests of the input's pitch (#535): sources 23 and 24 and a
//! layer that plays the input. Each fails on main as it was: there the
//! matrix had no source 23 or 24 and the follower was in no engine.

const std = @import("std");
const param = @import("../param.zig");
const voice = @import("../../dsp/voice.zig");
const input_pitch = @import("../input_pitch.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;

const FS: f64 = 44100.0;
const SRC_IN_PITCH: f64 = 23.0;
const SRC_IN_CONF: f64 = 24.0;
const TGT_CUTOFF: f64 = 0.0;
const TGT_PITCH: f64 = 2.0;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

fn route(eng: *Engine, slot: usize, source: f64, target: f64, amount: f64) void {
    const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
    set(eng, @enumFromInt(base), source);
    set(eng, @enumFromInt(base + 1), target);
    set(eng, @enumFromInt(base + 2), amount);
}

/// What comes in: a tone at `hz` (0: silence), its phase carried on.
const Input = struct {
    phase: f64 = 0.0,
    block: [BLOCK_SIZE]f32 = undefined,

    fn next(self: *Input, hz: f64, amplitude: f64) []const f32 {
        for (&self.block) |*s| {
            self.phase += 2.0 * std.math.pi * hz / FS;
            // A little of the second and third harmonic: a voice, not a test tone.
            s.* = @floatCast(amplitude * (@sin(self.phase) + 0.3 * @sin(2.0 * self.phase) + 0.15 * @sin(3.0 * self.phase)));
        }
        return &self.block;
    }
};

/// `blocks` blocks with `hz` coming in; the left output into `out` from its start (as far as it reaches).
fn run(eng: *Engine, input: *Input, hz: f64, amplitude: f64, blocks: usize, out: ?[]f32) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..blocks) |b| {
        eng.set_live_input(input.next(hz, amplitude), null);
        eng.process(&l, &r, BLOCK_SIZE);
        if (out) |o| {
            const at = b * BLOCK_SIZE;
            if (at + BLOCK_SIZE <= o.len) @memcpy(o[at..][0..BLOCK_SIZE], &l);
        }
    }
}

/// The frequency of a sine, from its rising zero crossings (interpolated), first to last.
fn frequency_of(x: []const f32) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var count: usize = 0;
    for (1..x.len) |i| {
        if (x[i - 1] < 0.0 and x[i] >= 0.0) {
            const t = @as(f64, @floatFromInt(i - 1)) + x[i - 1] / (x[i - 1] - x[i]);
            if (first == null) first = t else count += 1;
            last = t;
        }
    }
    if (first == null or count == 0) return 0.0;
    return FS * @as(f64, @floatFromInt(count)) / (last - first.?);
}

fn cents(a: f64, b: f64) f64 {
    return 1200.0 * std.math.log2(a / b);
}

/// A sine layer, open, without its envelopes getting in the way.
fn sine_engine() !*Engine {
    const eng = try create_test_engine();
    set(eng, .osc1_engine, 0.0);
    set(eng, .filter_cutoff, 20000.0);
    set(eng, .env_attack, 0.001);
    set(eng, .env_sustain, 1.0);
    set(eng, .env_release, 0.05);
    return eng;
}

fn active_voices(eng: *const Engine, layer: usize) usize {
    var n: usize = 0;
    for (0..eng.voice_pool.hot.len) |c| for (0..voice.CHUNK_SIZE) |s| {
        const hot = &eng.voice_pool.hot[c];
        if (hot.active[s] and eng.voice_pool.cold[c].layer[s] == layer and hot.env_stage[s] != .release and hot.env_stage[s] != .choke) n += 1;
    };
    return n;
}

test "input pitch: nothing runs while no slot reads it and no layer plays it" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    var input = Input{};
    // A route of another source, and the input coming in: the follower hears nothing.
    route(eng, 0, 0.0, TGT_CUTOFF, 0.5);
    run(eng, &input, 220.0, 0.3, 200, null);
    try std.testing.expectEqual(@as(u64, 0), eng.input_pitch.blocks_heard);
    try std.testing.expectEqual(@as(f32, 0.0), eng.input_pitch.pitch);
    try std.testing.expect(!eng.input_pitch.running);
    // A slot reading it: it runs; taken away again: it stops and forgets.
    route(eng, 1, SRC_IN_CONF, TGT_CUTOFF, 0.5);
    run(eng, &input, 220.0, 0.3, 50, null);
    try std.testing.expect(eng.input_pitch.blocks_heard > 40);
    route(eng, 1, SRC_IN_CONF, TGT_CUTOFF, 0.0);
    run(eng, &input, 220.0, 0.3, 50, null);
    try std.testing.expect(!eng.input_pitch.running);
    try std.testing.expectEqual(@as(u64, 0), eng.input_pitch.blocks_heard);
}

test "input pitch: IN PITCH is the note sung as NOTE has it, IN CONF how sure, and the matrix gets them" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    var input = Input{};
    route(eng, 0, SRC_IN_PITCH, TGT_PITCH, 0.5);
    route(eng, 1, SRC_IN_CONF, TGT_CUTOFF, 1.0);
    // A layer works out its matrix while it sounds: a key held.
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    run(eng, &input, 220.0, 0.3, 200, null);
    // 220 Hz is A3, MIDI 57: (57 - 60) / 60.
    try std.testing.expectApproxEqAbs(@as(f32, -0.05), eng.input_pitch.pitch, 1e-4);
    try std.testing.expect(eng.input_pitch.confidence > 0.9);
    const part = eng.part_at(0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * -0.05), part.mod_targets[2], 1e-4);
    try std.testing.expectApproxEqAbs(eng.input_pitch.confidence, part.mod_targets[0], 1e-4);
    // Silence: the pitch is held, the confidence goes.
    run(eng, &input, 0.0, 0.0, 100, null);
    try std.testing.expectApproxEqAbs(@as(f32, -0.05), eng.input_pitch.pitch, 1e-4);
    try std.testing.expect(eng.input_pitch.confidence < 0.01);
}

test "input pitch: a layer plays the input, at its pitch between the keys, and lets go where it ends" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .input_play, 1.0);
    var input = Input{};
    // 17 cents above A3: the note is A3 (57), its voice bent up to the pitch.
    const sung = 220.0 * std.math.exp2(17.0 / 1200.0);
    var out: [44100]f32 = undefined;
    run(eng, &input, sung, 0.3, 344, &out);
    try std.testing.expectEqual(@as(usize, 1), active_voices(eng, 0));
    const f = frequency_of(out[22050..44032]);
    std.debug.print("\n  [#535] input played: {d:.4} Hz for {d:.4} Hz ({d:.4} cent)\n", .{ f, sung, cents(f, sung) });
    try std.testing.expect(@abs(cents(f, sung)) < 1.0);
    // A vibrato of 40 cents stays one note (no new strike).
    const id = eng.input_pitch.play[0].id;
    var t: f64 = 0.0;
    for (0..200) |_| {
        t += @as(f64, BLOCK_SIZE) / FS;
        run(eng, &input, sung * std.math.exp2(40.0 / 1200.0 * @sin(2.0 * std.math.pi * 5.5 * t)), 0.3, 1, null);
    }
    try std.testing.expectEqual(id, eng.input_pitch.play[0].id);
    try std.testing.expectEqual(@as(?u7, 57), eng.input_pitch.play[0].key);
    // Up a fourth: a new note on D4 (62), played at its pitch.
    run(eng, &input, 293.665, 0.3, 344, &out);
    try std.testing.expectEqual(@as(?u7, 62), eng.input_pitch.play[0].key);
    try std.testing.expect(@abs(cents(frequency_of(out[22050..44032]), 293.665)) < 1.0);
    try std.testing.expectEqual(@as(usize, 1), active_voices(eng, 0));
    // Below the gate: let go.
    run(eng, &input, 293.665, 0.001, 100, null);
    try std.testing.expectEqual(@as(?u7, null), eng.input_pitch.play[0].key);
    try std.testing.expectEqual(@as(usize, 0), active_voices(eng, 0));
    // Its switch off: nothing runs any more.
    set(eng, .input_play, 0.0);
    run(eng, &input, 293.665, 0.3, 20, null);
    try std.testing.expect(!eng.input_pitch.running);
    try std.testing.expectEqual(@as(usize, 0), active_voices(eng, 0));
}

test "input pitch: zero bytes are its defaults (the engine is made on zero pages)" {
    const zero = try std.testing.allocator.create(input_pitch.InputPitch);
    defer std.testing.allocator.destroy(zero);
    @memset(std.mem.asBytes(zero), 0);
    for (zero.play) |pl| try std.testing.expectEqual(@as(?u7, null), pl.key);
    try std.testing.expect(!zero.running);
    for (zero.follower.held) |h| try std.testing.expectEqual(@as(?f64, null), h);
}

/// The median time of `input_pitch.run` over `blocks` blocks with `hz` coming in.
fn median_run_ns(eng: *Engine, input: *Input, hz: f64, blocks: usize) !u64 {
    var times: [512]u64 = undefined;
    const n = @min(blocks, times.len);
    for (0..n) |b| {
        eng.set_live_input(input.next(hz, 0.25), null);
        var timer = try std.time.Timer.start();
        eng.input_pitch.run(eng, BLOCK_SIZE);
        times[b] = timer.read();
    }
    std.mem.sort(u64, times[0..n], {}, std.sort.asc(u64));
    return times[n / 2];
}

test "benchmark: input pitch per block, with a layer playing the input and with none" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    var input = Input{};
    // Nothing uses it: a look at the slots and the switches, nothing else.
    run(eng, &input, 220.0, 0.25, 8, null);
    const idle = try median_run_ns(eng, &input, 220.0, 512);
    // Layer A plays the input: the follower and the note it plays.
    set(eng, .input_play, 1.0);
    run(eng, &input, 220.0, 0.25, 64, null);
    const playing = try median_run_ns(eng, &input, 220.0, 512);
    std.debug.print("\n  [#535] input pitch per block of 128: none using it {d} ns, a layer playing it {d} ns (mode={s})\n", .{ idle, playing, @tagName(@import("builtin").mode) });
    const release = @import("builtin").mode != .Debug;
    // Budget of the whole: 40 us a block playing; unused it must cost next to nothing.
    try std.testing.expect(!release or playing < 40_000);
    try std.testing.expect(!release or idle < 500);
    try std.testing.expect(idle < playing);
}
