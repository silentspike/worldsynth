//! The engine's tests: what a reset empties, and when (clear_ahead.zig).

const std = @import("std");
const sequencer = @import("../../dsp/sequencer.zig");
const clear_ahead = @import("../clear_ahead.zig");
const param = @import("../param.zig");

const engine_zig = @import("../engine.zig");
const shared_wavetables = engine_zig.shared_wavetables;
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const PART_COUNT = engine_zig.PART_COUNT;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;

const Way = enum {
    /// INIT, and the `reset` of the suites: MIDI System Reset.
    system,
    /// The plugin's host (CLAP `reset`).
    host,

    fn reset(way: Way, eng: *Engine) void {
        switch (way) {
            .system => {
                eng.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
                eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, 0, 0 });
            },
            .host => eng.reset_processing(),
        }
    }
};

/// Every layer has played for longer than its buffers hold: old sound to
/// their last sample.
fn fill(eng: *Engine) void {
    if (!eng.granular_seeded) eng.seed_granular();
    for (&eng.parts, 0..) |*part, p| {
        const old: f32 = 0.5 + 0.1 * @as(f32, @floatFromInt(p));
        const delay = &part.delay_stereo;
        @memset(&delay.delay_l, old);
        @memset(&delay.delay_r, -old);
        delay.went_round = true;
        delay.write_pos = 777;
        const reverb = &part.reverb;
        for (&reverb.delay_lines) |*line| @memset(line, old);
        for (&reverb.diff_buffers) |*line| @memset(line, old);
        @memset(&reverb.er_buffer, old);
        @memset(&reverb.predelay_buffer, old);
        reverb.used = true;
        @memset(&part.live_source, old);
        part.live_write_pos = 777;
        part.live_wrapped = true;
    }
}

fn is_clear(eng: *Engine, source_too: bool) bool {
    for (&eng.parts) |*part| {
        for (part.delay_stereo.delay_l, part.delay_stereo.delay_r) |l, r| if (l != 0.0 or r != 0.0) return false;
        for (&part.reverb.delay_lines) |*line| for (line) |x| if (x != 0.0) return false;
        for (&part.reverb.diff_buffers) |*line| for (line) |x| if (x != 0.0) return false;
        for (part.reverb.er_buffer, part.reverb.predelay_buffer) |x, y| if (x != 0.0 or y != 0.0) return false;
        if (source_too and !std.mem.eql(f32, &part.live_source, &eng.granular_seed)) return false;
    }
    return true;
}

test "reset: no block after it clears more than its share, whatever was full, and in 0.4 s all of it is clear" {
    for ([_]Way{ .system, .host }) |way| for ([_]u32{ 32, 128 }) |frames| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..4) |_| eng.process(l[0..frames], r[0..frames], frames);
        fill(eng);
        way.reset(eng);
        var most: usize = 0;
        var all: usize = 0;
        for (0..17_640 / frames) |_| {
            eng.test_cleared = 0;
            eng.process(l[0..frames], r[0..frames], frames);
            for (l[0..frames], r[0..frames]) |x, y| try std.testing.expect(x == 0.0 and y == 0.0);
            most = @max(most, eng.test_cleared);
            all += eng.test_cleared;
        }
        std.debug.print("\n  {s} reset, blocks of {d}: {d} KiB in all, at most {d} in a block\n", .{ @tagName(way), frames, all / 1024, most / 1024 });
        // Its share, 1 KiB a frame, and the reverb's piece begun with the last of it.
        try std.testing.expect(most <= (frames + 48) * 1024);
        try std.testing.expect(is_clear(eng, way == .system));
        // The delays and the reverbs of four layers, 9.3 MiB.
        try std.testing.expect(all > 9 * 1024 * 1024);
        for (&eng.parts) |*part| try std.testing.expect(!part.clearing);
    };
}

test "reset: a layer whose effects and source nothing went into has nothing to clear" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    if (!eng.granular_seeded) eng.seed_granular();
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
    for ([_]Way{ .system, .host }) |way| {
        way.reset(eng);
        eng.test_cleared = 0;
        eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(usize, 0), eng.test_cleared);
    }
}

test "reset: a note that comes at once, soon or late plays what it plays over buffers cleared at once, to the bit" {
    const ID = param.ParamID;
    const What = enum { effects, granular, spectral };
    const blocks = 120;
    for ([_]Way{ .system, .host }) |way| for ([_]What{ .effects, .granular, .spectral }) |what| for ([_]usize{ 0, 1, 20, 150 }) |wait| {
        // The host's reset leaves the source as it is.
        if (way == .host and what != .effects) continue;
        var takes: [2][2][BLOCK_SIZE * blocks]f32 = undefined;
        for (&takes, [_]bool{ false, true }) |*take, at_once| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for ([_]ID{ .osc1_engine, .env_sustain }, [_]f64{ switch (what) {
                .effects => 1.0,
                .granular => engine_zig.GRANULAR_ENGINE_PARAM_VALUE,
                .spectral => engine_zig.SPECTRAL_ENGINE_PARAM_VALUE,
            }, 1.0 }) |id, v| eng.param_state.set_param(id, v);
            // Echoes from 60 ms to beyond the end of the take, wobbling.
            if (what == .effects) for ([_]ID{ .fx_delay_mix, .fx_reverb_mix, .fx_delay_link, .fx_delay_time_l, .fx_delay_time_r, .fx_delay_mod_depth, .fx_delay_mod_rate, .fx_delay_feedback }, [_]f64{ 0.5, 0.4, 0.0, 60.0, 1900.0, 0.8, 3.0, 0.7 }) |id, v| eng.param_state.set_param(id, v);
            for (0..8) |_| eng.process(&l, &r, BLOCK_SIZE);
            fill(eng);
            way.reset(eng);
            if (at_once) clear_ahead.finish(eng);
            for (0..wait) |_| eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            for (0..blocks) |b| eng.process(take[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE], take[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        }
        var peak: f32 = 0.0;
        for (takes[0][0]) |x| peak = @max(peak, @abs(x));
        errdefer std.debug.print("\n  {s} reset, {s}, the note {d} blocks after it\n", .{ @tagName(way), @tagName(what), wait });
        try std.testing.expect(peak > 0.01);
        for (0..2) |side| for (takes[0][side], takes[1][side]) |a, b| try std.testing.expectEqual(b, a);
    };
}

/// Long enough for the fifth step of an arpeggio in thirty-seconds, the first
/// that falls on a sample again (4 x 2756.25 frames after the first).
const TAKE_BLOCKS = 96;
const TAKE = 2 * TAKE_BLOCKS * BLOCK_SIZE;
const CHORD = [_]u8{ 48, 60, 67 };

/// A chord held for the length of `out`, both sides of a block one after the
/// other, then let go and left ringing for a while. Its peak.
fn play_take(eng: *Engine, out: *[TAKE]f32) f32 {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..2) |_| eng.process(&l, &r, BLOCK_SIZE);
    for (CHORD) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    var peak: f32 = 0.0;
    for (0..TAKE_BLOCKS) |b| {
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[2 * b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        @memcpy(out[(2 * b + 1) * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
        for (l, r) |x, y| peak = @max(peak, @max(@abs(x), @abs(y)));
    }
    for (CHORD) |key| eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
    for (0..200) |_| eng.process(&l, &r, BLOCK_SIZE);
    return peak;
}

test "the host's reset: a take after it is the first one, sample for sample, whatever moves or draws by chance in it" {
    // clap/plugin.h: reset is a full reset of the processing state, the
    // oscillators and the LFOs among it. A song rendered twice is the same.
    const Patch = struct { name: []const u8, set: []const struct { param.ParamID, f64 } };
    const patches = [_]Patch{
        .{ .name = "FREE unison and sub", .set = &.{ .{ .osc1_phase_mode, 2.0 }, .{ .osc1_uni_count, 5.0 }, .{ .sub_level, 0.5 } } },
        .{ .name = "RND unison, sub and noise", .set = &.{ .{ .osc1_phase_mode, 1.0 }, .{ .osc1_uni_count, 4.0 }, .{ .osc1_uni_curve, 3.0 }, .{ .osc1_uni_phase, 1.0 }, .{ .sub_level, 0.5 }, .{ .osc2_engine, 4.0 }, .{ .osc2_level, 0.5 } } },
        .{ .name = "drift", .set = &.{.{ .drift_amount, 1.0 }} },
        .{ .name = "LFO on the cutoff", .set = &.{ .{ .filter_cutoff, 1200.0 }, .{ .lfo_rate, 3.7 }, .{ .lfo_depth, 1.0 } } },
        .{ .name = "chorus and phaser", .set = &.{ .{ .fx_chorus_mix, 0.6 }, .{ .fx_chorus_rate, 0.7 }, .{ .fx_phaser_mix, 0.6 }, .{ .fx_phaser_rate, 0.3 } } },
        .{ .name = "delay and reverb", .set = &.{ .{ .fx_delay_mix, 0.4 }, .{ .fx_reverb_mix, 0.4 } } },
        .{ .name = "an arpeggio in random order, some of its steps left out", .set = &.{ .{ .arp_on, 1.0 }, .{ .arp_mode, 1.0 }, .{ .arp_rate, 1.0 }, .{ .arp_octaves, 1.0 }, .{ .arp_probability, 0.6 } } },
        .{ .name = "a sequencer, all steps but the first by chance", .set = &.{ .{ .seq_on, 1.0 }, .{ .seq_rate, 0.0 } } },
        .{ .name = "granular", .set = &.{ .{ .osc1_engine, 8.0 }, .{ .osc2_engine, 8.0 }, .{ .osc2_level, 0.8 } } },
        .{ .name = "FM", .set = &.{.{ .osc1_engine, 6.0 }} },
        .{ .name = "wavetable", .set = &.{.{ .osc1_engine, 7.0 }} },
        .{ .name = "spectral", .set = &.{.{ .osc1_engine, 9.0 }} },
        .{ .name = "physical", .set = &.{.{ .osc1_engine, 10.0 }} },
        .{ .name = "phase distortion", .set = &.{.{ .osc1_engine, 11.0 }} },
        .{ .name = "formant", .set = &.{.{ .osc1_engine, 12.0 }} },
        .{ .name = "genetic", .set = &.{.{ .osc1_engine, 15.0 }} },
    };
    const takes = try std.testing.allocator.alloc([TAKE]f32, 2);
    defer std.testing.allocator.free(takes);
    var worst: f32 = 0.0;
    for (patches) |patch| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        for (&eng.parts) |*part| part.wt_engine = try shared_wavetables.factory();
        eng.param_state.set_param(.osc1_engine, 1.0);
        for (patch.set) |x| eng.param_state.set_param(x[0], x[1]);
        var pattern = sequencer.Pattern{};
        for (&pattern.steps, 0..) |*step, i| step.* = .{ .trig = 1, .note = @intCast(i % 12), .velocity = 100, .length = 0.5, .prob = sequencer.prob_stored(if (i == 0) 100 else 50) };
        _ = eng.set_seq_pattern(0, 0, pattern).?;
        for (takes, 0..) |*take, n| {
            if (n == 1) eng.reset_processing();
            try std.testing.expect(play_take(eng, take) > 0.002);
        }
        var apart: f32 = 0.0;
        for (takes[0], takes[1]) |a, b| apart = @max(apart, @abs(a - b));
        std.debug.print("  the host's reset, {s}: takes apart by {e:.2}\n", .{ patch.name, apart });
        worst = @max(worst, apart);
    }
    try std.testing.expectEqual(@as(f32, 0.0), worst);
}

test "benchmark: the block a reset comes in, 32 frames, every buffer of four layers full" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    // As the program and the plugin do before the first block. Without it the
    // first reset is the first to touch most of the engine, and pays for its
    // pages.
    eng.prepare_realtime();
    var l: [32]f32 = undefined;
    var r: [32]f32 = undefined;
    for ([_]Way{ .system, .host }) |way| {
        var first: [40]u64 = undefined;
        var later: [40]u64 = undefined;
        for (&first, &later) |*a, *b| {
            fill(eng);
            var timer = try std.time.Timer.start();
            way.reset(eng);
            eng.process(&l, &r, 32);
            a.* = timer.lap();
            b.* = 0;
            for (0..600) |_| {
                eng.process(&l, &r, 32);
                b.* = @max(b.*, timer.lap());
            }
        }
        std.mem.sort(u64, &first, {}, std.sort.asc(u64));
        std.mem.sort(u64, &later, {}, std.sort.asc(u64));
        std.debug.print("\n  {s} reset: its block {d:.1} us (median of 40), {d:.1} at most; the longest of the 600 blocks after it {d:.1} us (median)\n", .{ @tagName(way), @as(f64, @floatFromInt(first[20])) / 1e3, @as(f64, @floatFromInt(first[39])) / 1e3, @as(f64, @floatFromInt(later[20])) / 1e3 });
    }
    // What a note in the next block does at once: the rest of a reverb, and
    // of the live source of a layer when a granular or spectral oscillator plays.
    var reverb: [40]u64 = undefined;
    var source: [40]u64 = undefined;
    for (&reverb, &source) |*a, *b| {
        fill(eng);
        Way.system.reset(eng);
        eng.process(&l, &r, 32);
        const part = &eng.parts[1];
        var timer = try std.time.Timer.start();
        try std.testing.expect(part.reverb.clear_step(std.math.maxInt(usize)) > 0);
        a.* = timer.lap();
        clear_ahead.finish_source(part, &eng.granular_seed);
        b.* = timer.lap();
    }
    std.mem.sort(u64, &reverb, {}, std.sort.asc(u64));
    std.mem.sort(u64, &source, {}, std.sort.asc(u64));
    std.debug.print("\n  a note right behind it: {d:.1} us for the rest of a reverb, {d:.1} us for that of a live source (medians)\n", .{ @as(f64, @floatFromInt(reverb[20])) / 1e3, @as(f64, @floatFromInt(source[20])) / 1e3 });
}

test "granular: each voice and oscillator scatters its grains from a start of its own, the same after every reset" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 8.0);
    eng.param_state.set_param(.osc2_engine, 8.0);
    eng.param_state.set_param(.osc2_level, 0.8);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var rows: [2][2 * CHORD.len]u32 = undefined;
    for (&rows) |*starts| {
        eng.reset_processing();
        for (CHORD) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
        eng.process(&l, &r, BLOCK_SIZE);
        var n: usize = 0;
        for (&eng.voice_pool.hot, 0..) |*hot, chunk| for (hot.active, 0..) |active, si| {
            if (!active) continue;
            for (eng.granular_pool[chunk * hot.active.len + si][0..2]) |*gran| {
                if (n < starts.len) starts[n] = gran.rng_state;
                n += 1;
            }
        };
        try std.testing.expectEqual(starts.len, n);
        for (starts, 0..) |a, i| for (starts[0..i]) |b| try std.testing.expect(a != b);
    }
    try std.testing.expectEqual(rows[0], rows[1]);
}

test "arpeggio: a new engine plays the random order at random and leaves steps out, before any reset" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    for ([_]struct { param.ParamID, f64 }{ .{ .arp_on, 1.0 }, .{ .arp_mode, 1.0 }, .{ .arp_rate, 1.0 }, .{ .arp_probability, 0.6 } }) |x| eng.param_state.set_param(x[0], x[1]);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    for (CHORD) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    // Forty steps of 2756.25 frames.
    for (0..40 * 2756 / BLOCK_SIZE) |_| eng.process(&l, &r, BLOCK_SIZE);
    var heard = [_]usize{0} ** 128;
    var steps: usize = 0;
    for (eng.test_notes.entries[0..eng.test_notes.count]) |*e| if (e.on) {
        heard[e.note] += 1;
        steps += 1;
    };
    var keys: usize = 0;
    for (heard) |n| keys += @intFromBool(n > 0);
    std.debug.print("  an arpeggio in random order in a new engine: {d} of 40 steps played, {d} keys\n", .{ steps, keys });
    try std.testing.expect(keys >= 3);
    try std.testing.expect(steps > 12 and steps < 36);
}
