const std = @import("std");
const builtin = @import("builtin");
const filter = @import("filter.zig");

// ── K35 Filter (Korg MS-20 Style) ────────────────────────────────────
// The Korg35 low-pass of the MS-20 (Pirkle, "Designing Software Synthesizer
// Plug-Ins in C++", ch. 7, after Stilson/Smith and Välimäki): two one-pole
// low-passes in series, the second fed back through a one-pole high-pass,
// all zero-delay (TPT), with a soft saturation in the loop. K runs from 0.01
// to 2.1: at K = 2 the loop gain at the cutoff reaches 1 and the filter
// sings there by itself, held by the saturation, the scream of the MS-20.
// 12 dB/oct, DC gain 1.
//
// It was two cross-coupled SVFs that never rang by themselves (after 1 s
// without input below 1e-321 at every resonance), and its test asked only
// for no NaN (#538, B6).
//
// State: 3 f64 (the two low-passes, the high-pass) in flt_state[0..3].
// f64 integrators, f32 signal I/O. No heap allocation.

pub const BLOCK_SIZE: usize = @import("utilities/block.zig").SIZE;

/// K at resonance 0 and 1: the filter sings from K = 2, resonance 0.952 on,
/// as the ladder and the diode ring from 0.95 (#529).
pub const K_MIN: f64 = 0.01;
pub const K_MAX: f64 = 2.1;

/// Fast tanh via [3,2] Padé, held at |x| = 3 (1.04): bounded, so the
/// singing loop has a level.
inline fn soft_clip(x: f64) f64 {
    @setFloatMode(.optimized);
    const c = @min(3.0, @max(-3.0, x));
    const c2 = c * c;
    return c * (15.0 + c2) / (15.0 + 6.0 * c2);
}

/// The coefficients of the K35 for one cutoff and resonance: a tan() each,
/// so once a block while they rest (#529), not once a sample.
pub const K35Coeffs = struct {
    /// g / (1 + g), g = tan(pi fc / sr): the gain of each one-pole.
    big_g: f64,
    k: f64,
    /// 1 / (1 - K G + K G²): resolves the zero-delay loop.
    alpha0: f64,
    /// What the second low-pass and the high-pass feed back of their state.
    beta_lp2: f64,
    beta_hp1: f64,
};

pub fn make_coeffs(cutoff: f32, resonance: f32, sample_rate: f32) K35Coeffs {
    const fc: f64 = @max(20.0, @min(@as(f64, sample_rate) * 0.49, @as(f64, cutoff)));
    const g = @tan(std.math.pi * fc / @as(f64, sample_rate));
    const big_g = g / (1.0 + g);
    const r: f64 = std.math.clamp(@as(f64, resonance), 0.0, 1.0);
    const k = K_MIN + (K_MAX - K_MIN) * r;
    return .{
        .big_g = big_g,
        .k = k,
        .alpha0 = 1.0 / (1.0 - k * big_g + k * big_g * big_g),
        .beta_lp2 = (k - k * big_g) / (1.0 + g),
        .beta_hp1 = -1.0 / (1.0 + g),
    };
}

/// Process a single sample through the K35 filter.
/// state: the two low-passes and the high-pass (state[3] is unused).
/// cutoff: Hz (20..20000), resonance: 0..1, sample_rate: Hz.
pub inline fn process_sample(
    input: f32,
    state: *[4]f64,
    cutoff: f32,
    resonance: f32,
    sample_rate: f32,
) f32 {
    return process_sample_with(input, state, make_coeffs(cutoff, resonance, sample_rate));
}

/// One sample with coefficients made before.
pub inline fn process_sample_with(input: f32, state: *[4]f64, c: K35Coeffs) f32 {
    @setFloatMode(.optimized);
    const x: f64 = @floatCast(input);
    // First low-pass.
    const v1 = (x - state[0]) * c.big_g;
    const lp1 = v1 + state[0];
    state[0] = lp1 + v1;
    // The loop: what the second low-pass and the high-pass give back.
    const u = soft_clip(c.alpha0 * (lp1 + c.beta_hp1 * state[2] + c.beta_lp2 * state[1]));
    // Second low-pass.
    const v2 = (u - state[1]) * c.big_g;
    const lp2 = v2 + state[1];
    state[1] = lp2 + v2;
    const y = c.k * lp2;
    // The high-pass in the feedback runs on the output.
    const v3 = (y - state[2]) * c.big_g;
    state[2] = v3 + state[2] + v3;
    return @floatCast(y / c.k);
}

pub fn process_block(
    in_buf: []const f32,
    out_buf: []f32,
    state: *[4]f64,
    cutoff: f32,
    resonance: f32,
    sample_rate: f32,
) void {
    const coeffs = make_coeffs(cutoff, resonance, sample_rate);
    for (in_buf, out_buf) |s_in, *s_out| {
        s_out.* = process_sample_with(s_in, state, coeffs);
    }
}

test "k35: a block with its coefficients made once sounds as sample by sample (#529)" {
    var a = [_]f64{0} ** 4;
    var b = [_]f64{0} ** 4;
    var in: [128]f32 = undefined;
    for (&in, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)) * 0.3);
    var by_block: [128]f32 = undefined;
    process_block(&in, &by_block, &a, 1500.0, 0.6, 48000.0);
    for (in, by_block) |x, y| try std.testing.expectEqual(process_sample(x, &b, 1500.0, 0.6, 48000.0), y);
}

// ── Tests ────────────────────────────────────────────────────────────

test "k35 sings at its cutoff from resonance 0.95 and dies away below (#538, B6)" {
    // The old K35 never rang by itself: after 1 s without input its peak was
    // under 1e-321 at every resonance, and this test asked only for no NaN.
    const sr: f32 = 48000.0;
    for ([_]f32{ 0.5, 0.9, 0.97, 1.0 }) |reso| {
        var state = [_]f64{0} ** 4;
        _ = process_sample(1.0, &state, 1000.0, reso, sr);
        for (0..48000) |_| _ = process_sample(0.0, &state, 1000.0, reso, sr);
        var peak: f32 = 0.0;
        var crossings: usize = 0;
        var last: f32 = 0.0;
        for (0..4800) |_| {
            const out = process_sample(0.0, &state, 1000.0, reso, sr);
            peak = @max(peak, @abs(out));
            if ((out >= 0) != (last >= 0)) crossings += 1;
            last = out;
        }
        if (reso >= 0.97) {
            // 0.1 s of a sine at 1 kHz has 200 zero crossings.
            try std.testing.expect(peak > 0.1 and peak < 2.0);
            try std.testing.expect(crossings >= 195 and crossings <= 205);
        } else {
            try std.testing.expect(peak < 1e-6);
        }
    }
}

test "k35: 12 dB an octave, the peak at the cutoff, DC through (#538, B6)" {
    const gain = struct {
        fn of(freq: f32, reso: f32) f32 {
            var state = [_]f64{0} ** 4;
            var sum: f64 = 0.0;
            for (0..19200) |n| {
                const t = @as(f32, @floatFromInt(n)) / 48000.0;
                const out = process_sample(0.01 * @sin(2.0 * std.math.pi * freq * t), &state, 1000.0, reso, 48000.0);
                if (n >= 9600) sum += @as(f64, out) * out;
            }
            return @floatCast(20.0 * std.math.log10(@sqrt(sum / 9600.0) / (0.01 / std.math.sqrt2)));
        }
    }.of;
    try std.testing.expect(@abs(gain(50.0, 0.0)) < 0.2);
    const two_octaves_up = gain(4000.0, 0.0);
    try std.testing.expect(two_octaves_up < -22.0 and two_octaves_up > -27.0);
    try std.testing.expect(gain(1000.0, 0.9) > gain(700.0, 0.9) and gain(1000.0, 0.9) > gain(1400.0, 0.9));
    try std.testing.expect(gain(1000.0, 0.9) > 12.0);
}

test "k35 no runaway at resonance=0.99" {
    var state = [_]f64{0} ** 4;
    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0;
        const output = process_sample(input, &state, 1000.0, 0.99, 44100.0);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(@abs(output) < 20.0);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "k35 all outputs finite across parameter range" {
    const cases = [_]struct { cutoff: f32, reso: f32 }{
        .{ .cutoff = 20.0, .reso = 0.0 },
        .{ .cutoff = 20.0, .reso = 0.99 },
        .{ .cutoff = 1000.0, .reso = 0.5 },
        .{ .cutoff = 10000.0, .reso = 0.0 },
        .{ .cutoff = 20000.0, .reso = 1.0 },
    };
    for (cases) |tc| {
        var state = [_]f64{0} ** 4;
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            const input = 2.0 * phase - 1.0;
            const output = process_sample(input, &state, tc.cutoff, tc.reso, 44100.0);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "k35 block equals sample loop" {
    const sr: f32 = 44100.0;
    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = 2.0 * phase - 1.0;
        phase += 440.0 / sr;
        if (phase >= 1.0) phase -= 1.0;
    }

    var state_s = [_]f64{0} ** 4;
    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = process_sample(s, &state_s, 1000.0, 0.5, sr);
    }

    var state_b = [_]f64{0} ** 4;
    var out_block: [BLOCK_SIZE]f32 = undefined;
    process_block(&input, &out_block, &state_b, 1000.0, 0.5, sr);

    for (out_sample, out_block) |s, b| {
        try std.testing.expectEqual(s, b);
    }
}

test "benchmark: k35 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var state = [_]f64{0} ** 4;

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| process_block(&input, &output, &state, 1000.0, 0.7, 44100.0);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        process_block(&input, &output, &state, 1000.0, 0.7, 44100.0);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    const budget_ns: u64 = 50000; // generous budget
    std.debug.print("\n[K35] k35 filter: {}ns/block (budget: {}ns)\n", .{ ns_per_block, budget_ns });
    try std.testing.expect(ns_per_block < budget_ns);
}
