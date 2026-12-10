const std = @import("std");
const builtin = @import("builtin");
const filter = @import("filter.zig");

// ── Sallen-Key Filter (Oberheim SEM Style) ───────────────────────────
// 2-pole (12dB/oct) filter with Sallen-Key topology.
// Warmer, more musical character than the Cytomic SVF due to
// subtle diode-pair nonlinearity in the feedback path.
// Supports LP, HP, BP modes.
// f64 integrators for numerical stability, f32 signal I/O.
// State: 2 f64 — fits in flt_state[0..1].
// No heap allocation.
//
// The diode-pair nonlinearity: f(x) = x / sqrt(1 + x²/3) (#529). For small
// signals x - x³/6, the warmth it had; it rises without end towards ±sqrt(3)
// and never folds back. It was x - x³/6 + x⁵/120, the Taylor series of the
// sine: it fell again from x = 1.6 on (folding the wave, adding overtones
// and aliasing) and jumped from 1.87 to 1 at |x| = 4.

pub const BLOCK_SIZE: usize = 128;

pub const SallenKeyMode = enum(u2) { lp, hp, bp };

/// Diode-pair soft clipping, gentler than tanh at the top: monotonic and
/// smooth everywhere, x - x³/6 for small signals.
inline fn diode_nl(x: f64) f64 {
    @setFloatMode(.optimized);
    return x / @sqrt(1.0 + x * x * (1.0 / 3.0));
}

/// The coefficients of the Sallen-Key for one cutoff and resonance: a tan()
/// each, so once a block while they rest (#529), not once a sample.
pub const SkCoeffs = struct {
    a1: f64,
    a2: f64,
    a3: f64,
    k: f64,
    r: f64,
};

pub fn make_coeffs(cutoff: f32, resonance: f32, sample_rate: f32) SkCoeffs {
    // The cutoff is the cutoff. It was raised by 30 % (454 cents) to move a
    // chord's energy out of the band a test of the measurement rig looked
    // at; the control showed 1000 Hz and the filter sat at 1300 (measured
    // +445 cents with the filter-core suite, 2026-11-25).
    const fc = @max(20.0, @min(sample_rate * 0.499, cutoff));
    const r = @max(0.0, @min(1.0, resonance));

    // Bilinear prewarp
    const g: f64 = @tan(std.math.pi * @as(f64, fc) / @as(f64, sample_rate));
    // Sallen-Key damping: 1.7 for characteristic wide resonance peak
    const k: f64 = 2.0 - 1.7 * @as(f64, r);
    const a1 = 1.0 / (1.0 + g * (g + k));
    const a2 = g * a1;
    return .{ .a1 = a1, .a2 = a2, .a3 = g * a2, .k = k, .r = r };
}

/// Process a single sample through the Sallen-Key filter.
/// state[0] = z1 (integrator 1), state[1] = z2 (integrator 2).
/// cutoff: Hz, resonance: 0..1, sample_rate: Hz.
pub inline fn process_sample(
    input: f32,
    state: *[2]f64,
    cutoff: f32,
    resonance: f32,
    sample_rate: f32,
    mode: SallenKeyMode,
) f32 {
    return process_sample_with(input, state, make_coeffs(cutoff, resonance, sample_rate), mode);
}

/// One sample with coefficients made before.
pub inline fn process_sample_with(input: f32, state: *[2]f64, c: SkCoeffs, mode: SallenKeyMode) f32 {
    @setFloatMode(.optimized);
    const r = c.r;
    const k = c.k;
    const v0: f64 = @floatCast(input);

    // Sallen-Key topology with diode-pair nonlinearity in feedback
    const v3 = v0 - state[1];
    // The diode pair bends sooner the higher the resonance: not at all
    // without resonance (chords stay clean, and the corner sits on the
    // cutoff at any level), strongly at the top (leads get warm). It is
    // divided by the same factor it is driven with, so its slope at zero
    // stays 1. Without that the loop's gain rose with the resonance, and
    // the cutoff with it, by the root of the factor (at full resonance by
    // the root of 3, 951 cents); and at a resonance of 0.1, where the
    // diodes were switched in, the sound jumped.
    const bend = 3.0 * @as(f64, r);
    const v3_nl = if (bend > 1e-6) diode_nl(v3 * bend) / bend else v3;

    const v1 = c.a1 * state[0] + c.a2 * v3_nl;
    const v2 = state[1] + c.a2 * state[0] + c.a3 * v3_nl;

    // Trapezoidal state update
    state[0] = 2.0 * v1 - state[0];
    state[1] = 2.0 * v2 - state[1];

    const raw_output: f64 = switch (mode) {
        .lp => v2,
        .hp => v0 - k * v1 - v2,
        .bp => v1,
    };

    // Bass compensation (gentle, Sallen-Key is already warm)
    const comp = switch (mode) {
        .lp, .bp => 1.0 + (2.0 - k) * 0.1,
        .hp => 1.0,
    };

    const output = raw_output * comp;

    // Soft clip at ±0.95 (prevents hard clipping at extreme reso + high cutoff)
    if (@abs(output) > 0.95) {
        const sign: f64 = if (output > 0) 1.0 else -1.0;
        return @floatCast(sign * (0.95 + (@abs(output) - 0.95) * 0.1));
    }
    return @floatCast(output);
}

/// Process a block of samples.
pub fn process_block(
    in_buf: []const f32,
    out_buf: []f32,
    state: *[2]f64,
    cutoff: f32,
    resonance: f32,
    sample_rate: f32,
    mode: SallenKeyMode,
) void {
    const coeffs = make_coeffs(cutoff, resonance, sample_rate);
    for (in_buf, out_buf) |s_in, *s_out| {
        s_out.* = process_sample_with(s_in, state, coeffs, mode);
    }
}

test "Sallen-Key: a quiet tone at the cutoff comes out at 1/k, at any resonance: the filter sits where it is set" {
    // A two-pole low-pass has the gain 1/k exactly at its corner and
    // nowhere else. The cutoff was raised by 30 %, and above a resonance of
    // 0.1 by the root of the diodes' gain on top (measured 445 cents off
    // at rest with the filter-core suite, 2026-11-25).
    const sr: f32 = 48000.0;
    const cutoff: f32 = 1000.0;
    const resonances = [_]f32{ 0.0, 0.09, 0.11, 0.5, 0.9 };
    for (resonances) |r| {
        var state = [_]f64{ 0.0, 0.0 };
        const c = make_coeffs(cutoff, r, sr);
        var peak: f64 = 0.0;
        const n: usize = 48000;
        for (0..n) |i| {
            const x: f32 = 1e-3 * @sin(2.0 * std.math.pi * cutoff * @as(f32, @floatFromInt(i)) / sr);
            const y = process_sample_with(x, &state, c, .lp);
            if (i > n / 2) peak = @max(peak, @abs(@as(f64, y)));
        }
        const comp = 1.0 + (2.0 - c.k) * 0.1;
        const wanted_db = 20.0 * @log10(comp / c.k);
        const got_db = 20.0 * @log10(peak / 1e-3);
        try std.testing.expectApproxEqAbs(wanted_db, got_db, 0.05);
    }
}

test "sallen-key: a block with its coefficients made once sounds as sample by sample (#529)" {
    var a = [_]f64{0} ** 2;
    var b = [_]f64{0} ** 2;
    var in: [128]f32 = undefined;
    for (&in, 0..) |*x, i| x.* = 1.5 * @sin(@as(f32, @floatFromInt(i)) * 0.3);
    var by_block: [128]f32 = undefined;
    process_block(&in, &by_block, &a, 1500.0, 0.8, 48000.0, .lp);
    for (in, by_block) |x, y| try std.testing.expectEqual(process_sample(x, &b, 1500.0, 0.8, 48000.0, .lp), y);
}

// ── Tests ────────────────────────────────────────────────────────────

test "sallen_key lp attenuates high frequencies (12dB/oct)" {
    const sr: f32 = 44100.0;
    const fc: f32 = 1000.0;

    // Amplitude at cutoff
    const amp_fc = blk: {
        var state = [_]f64{0} ** 2;
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            _ = process_sample(0.001 * @sin(2.0 * std.math.pi * phase), &state, fc, 0.0, sr, .lp);
            phase += fc / sr;
            if (phase >= 1.0) phase -= 1.0;
        }
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const out = process_sample(0.001 * @sin(2.0 * std.math.pi * phase), &state, fc, 0.0, sr, .lp);
            if (@abs(out) > max_out) max_out = @abs(out);
            phase += fc / sr;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    // Amplitude at 2x cutoff
    const amp_2fc = blk: {
        var state = [_]f64{0} ** 2;
        var phase: f32 = 0.0;
        const inc = 2.0 * fc / sr;
        for (0..4410) |_| {
            _ = process_sample(0.001 * @sin(2.0 * std.math.pi * phase), &state, fc, 0.0, sr, .lp);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const out = process_sample(0.001 * @sin(2.0 * std.math.pi * phase), &state, fc, 0.0, sr, .lp);
            if (@abs(out) > max_out) max_out = @abs(out);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    // 12dB/oct → at 1 octave above cutoff, expect >6dB attenuation
    try std.testing.expect(amp_fc > 0);
    try std.testing.expect(amp_2fc > 0);
    const ratio_db: f32 = 20.0 * @log10(amp_fc / amp_2fc);
    try std.testing.expect(ratio_db > 6.0);
}

test "sallen_key no runaway at resonance=0.99" {
    var state = [_]f64{0} ** 2;
    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0;
        const output = process_sample(input, &state, 1000.0, 0.99, 44100.0, .lp);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(@abs(output) < 20.0);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "sallen_key all modes produce finite output" {
    const modes = [_]SallenKeyMode{ .lp, .hp, .bp };
    for (modes) |mode| {
        var state = [_]f64{0} ** 2;
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            const input = 2.0 * phase - 1.0;
            const output = process_sample(input, &state, 1000.0, 0.5, 44100.0, mode);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "sallen_key all parameter combos stable" {
    const cases = [_]struct { cutoff: f32, reso: f32 }{
        .{ .cutoff = 20.0, .reso = 0.0 },
        .{ .cutoff = 20.0, .reso = 0.99 },
        .{ .cutoff = 1000.0, .reso = 0.5 },
        .{ .cutoff = 10000.0, .reso = 0.0 },
        .{ .cutoff = 20000.0, .reso = 1.0 },
    };
    for (cases) |tc| {
        var state = [_]f64{0} ** 2;
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            const output = process_sample(2.0 * phase - 1.0, &state, tc.cutoff, tc.reso, 44100.0, .lp);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "sallen_key block equals sample loop" {
    const sr: f32 = 44100.0;
    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = 2.0 * phase - 1.0;
        phase += 440.0 / sr;
        if (phase >= 1.0) phase -= 1.0;
    }

    var state_s = [_]f64{0} ** 2;
    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = process_sample(s, &state_s, 1000.0, 0.5, sr, .lp);
    }

    var state_b = [_]f64{0} ** 2;
    var out_block: [BLOCK_SIZE]f32 = undefined;
    process_block(&input, &out_block, &state_b, 1000.0, 0.5, sr, .lp);

    for (out_sample, out_block) |s, b| {
        try std.testing.expectEqual(s, b);
    }
}

test "diode_nl accuracy" {
    // At small values, should approximate tanh closely
    const small_vals = [_]f64{ 0.0, 0.1, 0.5 };
    for (small_vals) |x| {
        const approx = diode_nl(x);
        const exact = std.math.tanh(x);
        try std.testing.expect(@abs(approx - exact) < 0.05);
    }
    // Odd symmetry
    try std.testing.expectApproxEqAbs(diode_nl(1.0), -diode_nl(-1.0), 1e-10);
    // Bounded output: towards sqrt(3), never beyond (#529)
    try std.testing.expect(@abs(diode_nl(5.0)) < @sqrt(3.0));
    try std.testing.expect(@abs(diode_nl(-5.0)) < @sqrt(3.0));
}

test "benchmark: sallen_key 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var state = [_]f64{0} ** 2;
    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| process_block(&input, &output, &state, 1000.0, 0.5, 44100.0, .lp);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        process_block(&input, &output, &state, 1000.0, 0.5, 44100.0, .lp);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;
    const budget_ns: u64 = 20000;
    std.debug.print("\n[SK] sallen_key filter: {}ns/block (budget: {}ns)\n", .{ ns_per_block, budget_ns });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "sallen-key: the diode pair saturates and never folds back or jumps (#529)" {
    // Small signals as before (x - x^3/6), and from there on rising, without
    // the fall after 1.6 and the jump at 4 of the sine's Taylor series.
    var x: f64 = 0.0;
    while (x < 0.3) : (x += 0.01) {
        try std.testing.expectApproxEqAbs(x - x * x * x / 6.0, diode_nl(x), 1e-3);
    }
    var previous = diode_nl(-20.0);
    x = -20.0 + 0.001;
    while (x < 20.0) : (x += 0.001) {
        const y = diode_nl(x);
        try std.testing.expect(y > previous);
        try std.testing.expect(y - previous < 0.002);
        try std.testing.expect(@abs(y) < @sqrt(3.0));
        previous = y;
    }
}
