const std = @import("std");
const oscillator = @import("oscillator.zig");
const builtin = @import("builtin");

// ── Sub-Harmonics Generator (WP-126) ────────────────────────────────
// A sub oscillator one, two or three octaves below the voice: sine, or square
// and triangle from the oscillators' band-limited tables.
// Mixed into output buffer via level (0..1).
// No heap allocation, stateful phase accumulator.

pub const SubHarmonics = struct {
    phase: f32 = 0.0,
    sub_octave: SubOctave = .one,
    level: f32 = 0.5,
    waveform: Waveform = .sine,

    pub const SubOctave = enum { one, two, three }; // -1, -2, -3 octaves (WP-186)
    pub const Waveform = enum { sine, square, triangle }; // +triangle (WP-186)

    /// Returns tracked sub-frequency based on octave mode.
    pub inline fn get_sub_frequency(self: *const SubHarmonics, input_freq: f32) f32 {
        if (!(input_freq > 0.0) or !std.math.isFinite(input_freq)) return 0.0;
        const div: f32 = switch (self.sub_octave) {
            .one => 2.0,
            .two => 4.0,
            .three => 8.0,
        };
        return input_freq / div;
    }

    pub inline fn process_block(
        self: *SubHarmonics,
        input_freq: f32,
        sample_rate: f32,
        out: []f32,
    ) void {
        self.process_block_ramp(input_freq, sample_rate, null, out);
    }

    /// `process_block` with the pitch times `pitch` sample by sample where
    /// it moves (bend, glide; null: it stands). The sub stepped once a block
    /// against the oscillator it lies under (#530).
    pub inline fn process_block_ramp(
        self: *SubHarmonics,
        input_freq: f32,
        sample_rate: f32,
        pitch: ?[]const f32,
        out: []f32,
    ) void {
        if (out.len == 0) return;
        if (!(sample_rate > 0.0) or !std.math.isFinite(sample_rate)) return;

        const gain = std.math.clamp(self.level, 0.0, 1.0);
        if (gain == 0.0) return;

        const sub_freq = self.get_sub_frequency(input_freq);
        if (sub_freq == 0.0) return;

        const phase_inc = sub_freq / sample_rate;
        if (!(phase_inc > 0.0) or !std.math.isFinite(phase_inc)) return;

        // Square and triangle come from the oscillators' band-limited
        // tables, at the level of detail the sub's pitch allows. They were
        // drawn straight from the phase: a square whose edges fall between
        // samples folds back, and the largest of its aliases lay 42 dB
        // under its fundamental (the triangle's 85 dB; measured with the
        // noise suite of the rig, 2026-11-25).
        var top: f32 = 1.0;
        if (pitch) |p| {
            for (p[0..out.len]) |v| top = @max(top, v);
        }
        const mip = oscillator.select_mip_level(phase_inc * top);
        for (out, 0..) |*sample_out, i| {
            const wave: f32 = switch (self.waveform) {
                .sine => @sin(self.phase * std.math.tau),
                .square => oscillator.read_sample(.square, mip, self.phase),
                .triangle => oscillator.read_sample(.triangle, mip, self.phase),
            };

            sample_out.* += wave * gain;

            self.phase += if (pitch) |p| phase_inc * p[i] else phase_inc;
            if (self.phase >= 1.0) {
                self.phase -= @floor(self.phase);
            }
        }
    }
};

fn estimate_freq_zero_crossings(samples: []const f32, sample_rate: f32) f32 {
    if (samples.len < 2 or sample_rate <= 0.0) return 0.0;

    var crossings: usize = 0;
    var i: usize = 1;
    while (i < samples.len) : (i += 1) {
        if (samples[i - 1] <= 0.0 and samples[i] > 0.0) {
            crossings += 1;
        }
    }

    const duration_s = @as(f32, @floatFromInt(samples.len)) / sample_rate;
    if (!(duration_s > 0.0)) return 0.0;
    return @as(f32, @floatFromInt(crossings)) / duration_s;
}

fn cents_error(actual: f32, expected: f32) f32 {
    if (!(actual > 0.0) or !(expected > 0.0)) return 0.0;
    return @floatCast(1200.0 * std.math.log2(@as(f64, actual) / @as(f64, expected)));
}

fn bench_one_voice(mode: SubHarmonics.SubOctave, waveform: SubHarmonics.Waveform, blocks: usize) !u64 {
    var sub = SubHarmonics{
        .sub_octave = mode,
        .waveform = waveform,
        .level = 0.75,
    };
    var out = [_]f32{0.0} ** 128;
    const sample_rate: f32 = 44_100.0;
    const input_freq: f32 = 440.0;

    var timer = try std.time.Timer.start();
    for (0..blocks) |_| {
        sub.process_block(input_freq, sample_rate, out[0..]);
    }
    std.mem.doNotOptimizeAway(out[0]);
    const ns = timer.read() / blocks;
    return if (ns == 0) 1 else ns;
}

fn bench_64_voices(blocks: usize) !u64 {
    var subs: [64]SubHarmonics = undefined;
    for (&subs, 0..) |*s, i| {
        s.* = .{
            .sub_octave = if ((i & 1) == 0) .one else .two,
            .waveform = if ((i & 3) == 0) .square else .sine,
            .level = 0.6,
        };
    }

    var out = [_]f32{0.0} ** 128;
    const sample_rate: f32 = 44_100.0;
    var timer = try std.time.Timer.start();

    for (0..blocks) |_| {
        for (&subs, 0..) |*sub, v| {
            const f = 110.0 + @as(f32, @floatFromInt(v)) * 5.0;
            sub.process_block(f, sample_rate, out[0..]);
        }
    }

    std.mem.doNotOptimizeAway(out[0]);
    const ns = timer.read() / blocks;
    return if (ns == 0) 1 else ns;
}

// ── Tests ─────────────────────────────────────────────────────────────

test "AC-1: 440Hz input tracks to 220Hz sub (one octave down)" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 44_100; // 1 second
    var sub = SubHarmonics{
        .sub_octave = .one,
        .waveform = .sine,
        .level = 1.0,
    };

    sub.process_block(440.0, sample_rate, out[0..]);
    const measured = estimate_freq_zero_crossings(out[0..], sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), measured, 1.0);
}

test "AC-2: 440Hz input tracks to 110Hz sub (two octaves down)" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 44_100; // 1 second
    var sub = SubHarmonics{
        .sub_octave = .two,
        .waveform = .sine,
        .level = 1.0,
    };

    sub.process_block(440.0, sample_rate, out[0..]);
    const measured = estimate_freq_zero_crossings(out[0..], sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), measured, 1.0);
}

test "AC-3: level=0 produces no sub signal in output" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.25} ** 512;
    const before = out;
    var sub = SubHarmonics{
        .sub_octave = .one,
        .waveform = .sine,
        .level = 0.0,
    };

    sub.process_block(440.0, sample_rate, out[0..]);
    for (out, before) |a, b| {
        try std.testing.expectEqual(a, b);
    }
}

test "AC-4: square waveform outputs rectangle at sub frequency" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 44_100;
    const level: f32 = 0.7;
    var sub = SubHarmonics{
        .sub_octave = .one,
        .waveform = .square,
        .level = level,
    };

    sub.process_block(440.0, sample_rate, out[0..]);
    // Band-limited: away from its edges the square stands at its level
    // (within the ripple a band limit leaves), and as a whole it has the
    // level of a square.
    const inc: f32 = 220.0 / sample_rate;
    var sum: f64 = 0.0;
    for (out, 0..) |s, i| {
        sum += @as(f64, s) * s;
        const phase = @mod(@as(f32, @floatFromInt(i)) * inc, 0.5);
        if (phase > 0.15 and phase < 0.35) try std.testing.expectApproxEqAbs(level, @abs(s), 0.1 * level);
    }
    // The partials above the band limit carry about 2 % of a square's power: 1 % of its level.
    try std.testing.expectApproxEqRel(@as(f64, level), @sqrt(sum / @as(f64, @floatFromInt(out.len))), 0.02);

    const measured = estimate_freq_zero_crossings(out[0..], sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), measured, 1.0);
}

test "WP-186: triangle waveform at correct sub frequency" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 44_100;
    var sub = SubHarmonics{
        .sub_octave = .one,
        .waveform = .triangle,
        .level = 1.0,
    };
    sub.process_block(440.0, sample_rate, out[0..]);
    // Frequency should be 220Hz (-1 octave)
    const measured = estimate_freq_zero_crossings(out[0..], sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), measured, 1.0);
    // Triangle should be bounded [-1, 1]
    for (out) |s| {
        try std.testing.expect(s >= -1.01 and s <= 1.01);
    }
}

test "WP-186: octave -3 tracks to 55Hz from 440Hz" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 44_100;
    var sub = SubHarmonics{
        .sub_octave = .three,
        .waveform = .sine,
        .level = 1.0,
    };
    sub.process_block(440.0, sample_rate, out[0..]);
    const measured = estimate_freq_zero_crossings(out[0..], sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 55.0), measured, 1.0);
}

test "WP-186: octave -3 frequency tracking accuracy" {
    const s3 = SubHarmonics{ .sub_octave = .three };
    const sub_f = s3.get_sub_frequency(440.0);
    try std.testing.expectApproxEqAbs(@as(f32, 55.0), sub_f, 0.001);
    const err = @abs(cents_error(sub_f, 55.0));
    try std.testing.expect(err < 0.1);
}

test "AC-N1: input_freq=0 is silent and stable" {
    const sample_rate: f32 = 44_100.0;
    var out = [_]f32{0.0} ** 1024;
    var sub = SubHarmonics{
        .phase = 0.37,
        .sub_octave = .one,
        .waveform = .sine,
        .level = 0.9,
    };

    sub.process_block(0.0, sample_rate, out[0..]);

    for (out) |s| try std.testing.expectEqual(@as(f32, 0.0), s);
    try std.testing.expectApproxEqAbs(@as(f32, 0.37), sub.phase, 0.000001);
}

test "AC-B1: sub-harmonics benchmark thresholds" {
    const blocks: usize = 20_000;

    const ns_oct1 = try bench_one_voice(.one, .sine, blocks);
    const ns_oct2 = try bench_one_voice(.two, .sine, blocks);
    const ns_square = try bench_one_voice(.one, .square, blocks);
    const ns_64 = try bench_64_voices(2_000);
    const ns_per_voice = @as(f64, @floatFromInt(ns_64)) / 64.0;

    // Pitch-tracking accuracy check in cents.
    const s1 = SubHarmonics{ .sub_octave = .one };
    const s2 = SubHarmonics{ .sub_octave = .two };
    const s3 = SubHarmonics{ .sub_octave = .three };
    const e1 = @abs(cents_error(s1.get_sub_frequency(440.0), 220.0));
    const e2 = @abs(cents_error(s2.get_sub_frequency(440.0), 110.0));
    const e3 = @abs(cents_error(s3.get_sub_frequency(440.0), 55.0));
    const track_err = @max(@max(e1, e2), e3);

    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    // Release thresholds: max(remote, local) × 2x headroom
    const t_oct: u64 = if (strict) 6_000 else 100_000;
    const t_square: u64 = if (strict) 3_000 else 100_000;
    const t_64: u64 = if (strict) 300_000 else 6_000_000;

    std.debug.print(
        \\
        \\  [WP-126] Sub-Harmonics Benchmark
        \\    -1 octave sine:   {} ns/block (threshold < {})
        \\    -2 octave sine:   {} ns/block (threshold < {})
        \\    -1 octave square: {} ns/block (threshold < {})
        \\    64 voices total:  {} ns/block, {d:.1} ns/voice (threshold < {} total)
        \\    Tracking error:   {d:.5} cents (threshold < 0.1)
        \\
    , .{ ns_oct1, t_oct, ns_oct2, t_oct, ns_square, t_square, ns_64, ns_per_voice, t_64, track_err });

    try std.testing.expect(ns_oct1 < t_oct);
    try std.testing.expect(ns_oct2 < t_oct);
    try std.testing.expect(ns_square < t_square);
    try std.testing.expect(ns_64 < t_64);
    try std.testing.expect(track_err < 0.1);
}
