//! The engine's tests: the pitch of a filter that sounds by itself. It is
//! an instrument of its own then, so it has to stand on the cutoff that is
//! set, and follow it while it moves.

const std = @import("std");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const FilterAlgorithm = @import("../../dsp/voice.zig").FilterAlgorithm;
const test_support = @import("support.zig");

/// The difference of pitch that can be told between two tones of 200 ms at
/// 1 kHz is 1.8 Hz, 3.1 cents (Moore 1974, as quoted in Mathias, Micheyl and
/// Bailey, J. Acoust. Soc. Am. 127(5), 2010).
const HEARD_CT = 3.0;
const WINDOW_S = 0.2;
const STEP_S = 0.05;
/// A filter that fell silent has no pitch: -40 dBFS in every window.
const SOUNDS = 0.01;
/// The time the engine's smoothing of the cutoff takes, one pole, in octaves.
const CUTOFF_GLIDE_S = 0.048;

const RATES = [_]f32{ 44100.0, 48000.0, 96000.0, 192000.0 };
/// The types that sound by themselves at full resonance. The first test
/// asks every type there is, so that one that joins or leaves is seen.
const SINGING = [_]FilterAlgorithm{ .svf, .ladder, .diode, .k35 };

/// A voice held at full resonance, its oscillator's noise gone after 100 ms:
/// what sounds from then on is the filter.
fn struck(kind: FilterAlgorithm, cutoff: f64, sample_rate: f32) !*Engine {
    const eng = try test_support.create_test_engine_at(sample_rate);
    errdefer test_support.destroy_test_engine(eng);
    const state = &eng.param_state;
    state.set_param(.osc1_engine, 4.0); // noise
    state.set_param(.osc1_level, 1.0);
    state.set_param(.osc2_level, 0.0);
    state.set_param(.osc3_level, 0.0);
    state.set_param(.sub_level, 0.0);
    state.set_param(.env_sustain, 1.0);
    state.set_param(.filter_type, @floatFromInt(@intFromEnum(kind)));
    state.set_param(.filter_cutoff, cutoff);
    state.set_param(.filter_resonance, 1.0);
    state.set_param(.filter_drive, 0.0);
    state.set_param(.filter_keytrack, 0.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    pass(eng, 0.1);
    state.set_param(.osc1_level, 0.0);
    return eng;
}

fn blocks_of(sample_rate: f64, seconds: f64) usize {
    return @intFromFloat(@ceil(seconds * sample_rate / BLOCK_SIZE));
}

fn pass(eng: *Engine, seconds: f64) void {
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    for (0..blocks_of(eng.sample_rate, seconds)) |_| test_support.render_bus(eng, &left, &right);
}

const Pitch = struct {
    /// The window farthest from the cutoff that is asked for, in cents.
    worst: f64 = 0.0,
    /// The mean of all windows, and the window farthest from that mean.
    offset: f64 = 0.0,
    sway: f64 = 0.0,
    quietest: f64 = 99.0,
};

/// What `sound` plays against the cycles `due` (counted up to each sample),
/// in windows of 200 ms: whole cycles between the first and the last time
/// the wave rises through its mean, against those due in the same time.
/// Nothing is shifted or fitted.
fn pitch_of(sound: []const f32, due: []const f64, sample_rate: f64) !Pitch {
    const window: usize = @intFromFloat(WINDOW_S * sample_rate);
    const step: usize = @intFromFloat(STEP_S * sample_rate);
    var cents: [128]f64 = undefined;
    var count: usize = 0;
    var found = Pitch{};
    var at: usize = 0;
    while (at + window <= sound.len) : (at += step) {
        const part = sound[at..][0..window];
        var mean: f64 = 0.0;
        for (part) |x| mean += x;
        mean /= @floatFromInt(window);
        var power: f64 = 0.0;
        for (part) |x| power += (x - mean) * (x - mean);
        const level = @sqrt(power / @as(f64, @floatFromInt(window)));
        found.quietest = @min(found.quietest, level);
        if (level < SOUNDS) return error.FilterFellSilent;
        var first: f64 = -1.0;
        var last: f64 = -1.0;
        var rises: f64 = 0.0;
        for (part[0 .. window - 1], part[1..], at..) |a, b, n| {
            if (!(a < mean and b >= mean)) continue;
            last = due[n] + (due[n + 1] - due[n]) * (mean - a) / (@as(f64, b) - a);
            if (first < 0.0) first = last else rises += 1.0;
        }
        if (rises < 1.0) return error.FilterFellSilent;
        cents[count] = 1200.0 * @log2(rises / (last - first));
        count += 1;
    }
    for (cents[0..count]) |c| {
        found.offset += c / @as(f64, @floatFromInt(count));
        if (@abs(c) > @abs(found.worst)) found.worst = c;
    }
    for (cents[0..count]) |c| found.sway = @max(found.sway, @abs(c - found.offset));
    return found;
}

test "filter pitch: which types sound by themselves at full resonance, two seconds after what struck them" {
    for (std.enums.values(FilterAlgorithm)) |kind| {
        const eng = try struck(kind, 440.0, 48000.0);
        defer test_support.destroy_test_engine(eng);
        pass(eng, 2.0);
        var left: [75 * BLOCK_SIZE]f32 = undefined;
        var right: [75 * BLOCK_SIZE]f32 = undefined;
        test_support.render_bus(eng, &left, &right);
        const level = test_support.rms_of(&left);
        std.debug.print("\n[filter pitch] {s}: {d:.1} dBFS two seconds after\n", .{ @tagName(kind), 20.0 * @log10(@max(level, 1.0e-9)) });
        try std.testing.expectEqual(std.mem.indexOfScalar(FilterAlgorithm, &SINGING, kind) != null, level >= SOUNDS);
    }
}

test "filter pitch: a filter that sounds by itself stands on its cutoff within 3 cents, from 110 Hz to 7 kHz, at every rate" {
    const alloc = std.testing.allocator;
    var off: usize = 0;
    for (SINGING) |kind| for (RATES) |rate| for ([_]f64{ 110.0, 440.0, 1760.0, 7040.0 }) |hz| {
        const eng = try struck(kind, hz, rate);
        defer test_support.destroy_test_engine(eng);
        pass(eng, 0.4);
        const n = blocks_of(rate, 0.5) * BLOCK_SIZE;
        const sound = try alloc.alloc(f32, 2 * n);
        defer alloc.free(sound);
        const due = try alloc.alloc(f64, n);
        defer alloc.free(due);
        for (due, 0..) |*d, i| d.* = hz * @as(f64, @floatFromInt(i)) / rate;
        test_support.render_bus(eng, sound[0..n], sound[n..]);
        const found = try pitch_of(sound[0..n], due, rate);
        std.debug.print("\n[filter pitch] {s}, cutoff {d} Hz at {d}: off {d:.3} ct, sway {d:.3} ct, worst {d:.3} ct, {d:.1} dBFS\n", .{ @tagName(kind), hz, rate, found.offset, found.sway, found.worst, 20.0 * @log10(found.quietest) });
        if (@abs(found.worst) > HEARD_CT or @abs(found.offset) > HEARD_CT or found.sway > HEARD_CT) off += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), off);
}

test "filter pitch: it follows the cutoff that is turned, the knob's smoothing taken in, within 3 cents at every rate" {
    // Up three octaves in two seconds, held, and down in three quarters of
    // one. The cutoff that is due is what is set block by block, through the
    // smoothing the engine says it has: a pole of 48 ms, in octaves. Any
    // delay or step more than that is an error.
    const alloc = std.testing.allocator;
    const way = [_][2]f64{ .{ 0.3, 220.0 }, .{ 2.3, 1760.0 }, .{ 2.8, 1760.0 }, .{ 3.55, 220.0 }, .{ 4.3, 220.0 } };
    var off: usize = 0;
    for (SINGING) |kind| for (RATES) |rate| {
        const eng = try struck(kind, way[0][1], rate);
        defer test_support.destroy_test_engine(eng);
        pass(eng, 0.4);
        const blocks = blocks_of(rate, way[way.len - 1][0]);
        const n = blocks * BLOCK_SIZE;
        const sound = try alloc.alloc(f32, n);
        defer alloc.free(sound);
        const due = try alloc.alloc(f64, n);
        defer alloc.free(due);
        const toward = 1.0 - @exp(-1.0 / (CUTOFF_GLIDE_S * rate));
        var octaves = @log2(way[0][1]);
        var cycles: f64 = 0.0;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (0..blocks) |b| {
            const now = @as(f64, @floatFromInt(b * BLOCK_SIZE)) / rate;
            var set = way[0][1];
            for (way[0 .. way.len - 1], way[1..]) |from, to| {
                if (now >= from[0]) set = from[1] * std.math.pow(f64, to[1] / from[1], (now - from[0]) / (to[0] - from[0]));
            }
            eng.param_state.set_param(.filter_cutoff, set);
            test_support.render_bus(eng, sound[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right);
            for (due[b * BLOCK_SIZE ..][0..BLOCK_SIZE]) |*d| {
                octaves += toward * (@log2(set) - octaves);
                cycles += @exp2(octaves) / rate;
                d.* = cycles;
            }
        }
        const found = try pitch_of(sound, due, rate);
        const rest = try pitch_of(sound[n - @as(usize, @intFromFloat(WINDOW_S * rate)) ..], due[n - @as(usize, @intFromFloat(WINDOW_S * rate)) ..], rate);
        std.debug.print("\n[filter pitch] {s}, cutoff turned at {d}: off {d:.3} ct, sway {d:.3} ct, worst {d:.3} ct; come to rest {d:.3} ct\n", .{ @tagName(kind), rate, found.offset, found.sway, found.worst, rest.worst });
        if (@abs(found.worst) > HEARD_CT) off += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), off);
}
