const std = @import("std");
const fast_math = @import("utilities/fast_math.zig");
const blep_mod = @import("blep.zig");

// ── Warp Module (WP-174) ────────────────────────────────────────────
// 10 Warp-Modi in 2 strikt getrennten Domänen:
//   Phase-Domain (VOR Wavetable-Lookup): modifiziert Phase [0,1)
//   Wave-Domain  (NACH Wavetable-Lookup): modifiziert Sample [-1,1]
//
// NUR für VA + WT Engines (E1). Hard Sync ist KEIN Warp (→ WP-175).
// Standalone: keine Engine-Integration (→ WP-176), keine UI (→ WP-177).

// ── Phase-Domain Warps ──────────────────────────────────────────────

pub const PhaseWarpMode = enum(u4) {
    none, // 0 — Bypass
    bend_pos, // 1 — phase^(1+amt*3), Harmonik-Anreicherung
    bend_neg, // 2 — 1-(1-p)^(1+amt*3), komplementär
    mirror, // 3 — Spiegelung bei Midpoint, Puls-artig
    pwm, // 4 — Symmetrie-Shift, ALLE Waveforms
    quantize, // 5 — floor(p*N)/N, Lo-Fi/Chiptune
    phase_dist, // 6 — CZ-Stil Zwei-Segment
};

/// Apply phase-domain warp. Input/output: phase in [0, 1).
/// amount: 0.0 = bypass, 1.0 = maximum effect.
pub inline fn apply_phase_warp(mode: PhaseWarpMode, phase: f32, amount: f32) f32 {
    @setFloatMode(.optimized);
    const amt = std.math.clamp(amount, 0.0, 1.0);
    const p = std.math.clamp(phase, 0.0, 1.0 - 1e-7);
    return switch (mode) {
        .none => p,
        .bend_pos => bend_pos(p, amt),
        .bend_neg => bend_neg(p, amt),
        .mirror => mirror(p, amt),
        .pwm => pwm(p, amt),
        .quantize => quantize(p, amt),
        .phase_dist => phase_dist(p, amt),
    };
}

/// Positive bend: phase^(1+amt*3). Compresses early phase, stretches late.
/// Enriches upper harmonics — brighter, more nasal tone.
inline fn bend_pos(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const exp = 1.0 + amt * 3.0;
    // A power without a library call (#544): std.math.pow per sample and
    // unison voice was most of what a warped patch cost.
    return fast_math.pow01(p, exp);
}

/// Negative bend: 1-(1-p)^(1+amt*3). Stretches early phase, compresses late.
/// Complementary to bend_pos — darker, warmer tone.
inline fn bend_neg(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const exp = 1.0 + amt * 3.0;
    return 1.0 - fast_math.pow01(1.0 - p, exp);
}

/// Mirror: reflects phase at a variable midpoint creating pulse-like shapes.
/// At amount=0: linear (no change). At amount=1: midpoint at 0.1.
inline fn mirror(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const mid = 0.5 - amt * 0.4; // 0.5 → 0.1
    if (p < mid) {
        return p / mid * 0.5;
    } else {
        return 0.5 + (p - mid) / (1.0 - mid) * 0.5;
    }
}

/// PWM: Symmetry shift. Works with ANY waveform (not just square).
/// Remaps [0, width) → [0, 0.5) and [width, 1) → [0.5, 1).
/// Width ranges from 0.5 (no change) to 0.9 (extreme asymmetry).
inline fn pwm(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const width = 0.5 + amt * 0.4; // 0.5 → 0.9
    if (p < width) {
        return p / width * 0.5;
    } else {
        return 0.5 + (p - width) / (1.0 - width) * 0.5;
    }
}

/// Quantize: floor(p*N)/N for Lo-Fi/Chiptune staircase effect.
/// N ranges from 4 (extreme) to 256 (subtle) based on amount.
inline fn quantize(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const n_f = 256.0 - amt * 252.0; // amt=0 → 256 steps (subtle), amt=1 → 4 steps (extreme)
    const n = @max(2.0, n_f);
    return @floor(p * n) / n;
}

/// Phase distortion: CZ-style two-segment phase mapping.
/// Before breakpoint: steep slope (fast phase advance).
/// After breakpoint: shallow slope (slow phase advance).
/// Creates rich harmonics like Casio CZ synthesizers.
inline fn phase_dist(p: f32, amt: f32) f32 {
    if (amt < 1e-6) return p;
    const bp = 0.5 - amt * 0.45; // breakpoint: 0.5 → 0.05
    const bp_safe = @max(bp, 0.01);
    if (p < bp_safe) {
        // First segment: map [0, bp) → [0, 0.5)
        return p / bp_safe * 0.5;
    } else {
        // Second segment: map [bp, 1) → [0.5, 1)
        return 0.5 + (p - bp_safe) / (1.0 - bp_safe) * 0.5;
    }
}

// ── Wave-Domain Warps ───────────────────────────────────────────────

pub const WaveWarpMode = enum(u4) {
    none, // 0 — Bypass
    fold, // 1 — Wavefold via sin
    clip, // 2 — Soft-clip tanh saturation
    bitcrush, // 3 — Amplitude quantization
};

/// What a wave warp needs per sample, worked out once per block: the gain in
/// front of its curve and the factor behind it.
pub const WaveCoeffs = struct {
    gain: f32 = 0.0,
    norm: f32 = 1.0,
};

/// Fold and clip are the identity at amount 0 and leave it steadily; at
/// amount 1 they are what they were, sin(5 pi s) and tanh(5 s). They used to
/// start at sin(pi s) and tanh(s) for the least amount above zero: the
/// peaks of a full-scale wave folded to nothing and the level fell by 2.4 dB
/// the moment the knob left zero, a jump at every quality (#545).
pub fn wave_coeffs(mode: WaveWarpMode, amount: f32) WaveCoeffs {
    const amt: f64 = std.math.clamp(amount, 0.0, 1.0);
    return switch (mode) {
        .none => .{},
        .bitcrush => .{ .gain = @floatCast(amt) },
        // sin(pi k s), k half turns at full scale. Below half a turn the
        // curve does not reach 1 at s = 1: it is scaled up to it there.
        .fold => blk: {
            const k = 5.0 * amt;
            const norm: f64 = if (k > 0.0 and k < 0.5) 1.0 / @sin(std.math.pi * k) else 1.0;
            break :blk .{ .gain = @floatCast(k), .norm = @floatCast(norm) };
        },
        // tanh(g s) / tanh(g): 1 at s = 1, s itself as g goes to 0.
        .clip => blk: {
            const g = 5.0 * amt;
            const norm: f64 = if (g > 0.0) 1.0 / std.math.tanh(g) else 1.0;
            break :blk .{ .gain = @floatCast(g), .norm = @floatCast(norm) };
        },
    };
}

/// Apply wave-domain warp. Input/output: sample in [-1, 1].
/// amount: 0.0 = bypass, 1.0 = maximum effect.
pub inline fn apply_wave_warp(mode: WaveWarpMode, sample: f32, amount: f32) f32 {
    return apply_wave_warp_with(mode, sample, wave_coeffs(mode, amount));
}

/// The wave warp with its coefficients worked out (wave_coeffs).
pub inline fn apply_wave_warp_with(mode: WaveWarpMode, sample: f32, c: WaveCoeffs) f32 {
    @setFloatMode(.optimized);
    if (c.gain < 1e-6) return sample;
    return switch (mode) {
        .none => sample,
        .fold => wave_fold(sample, c),
        .clip => wave_clip(sample, c),
        .bitcrush => wave_bitcrush(sample, c.gain),
    };
}

/// Wavefolding: sin(pi k s), scaled to reach 1 while k is below a half.
/// At amount 1, k = 5: heavy folding.
inline fn wave_fold(s: f32, c: WaveCoeffs) f32 {
    // sin(pi x) as a polynomial (#544): @sin is a call of sinf.
    return fast_math.sin_pi(s * c.gain) * c.norm;
}

/// Soft-clip: tanh saturation. Smooth progressive saturation.
/// Output bounded to [-1, 1]: fast_math.tanh holds itself there (a Padé
/// approximant went past ±1). It was std.math.tanh in f64 per sample and
/// unison voice (#544).
inline fn wave_clip(s: f32, c: WaveCoeffs) f32 {
    @setFloatMode(.strict);
    return fast_math.tanh(s * c.gain) * c.norm;
}

/// Bitcrush: amplitude quantization for retro/lo-fi effect.
/// Reduces amplitude resolution from 256 levels (subtle) to 4 (extreme).
inline fn wave_bitcrush(s: f32, amt: f32) f32 {
    const n_f = 256.0 - amt * 252.0; // amt=0 → 256 levels, amt=1 → 4 levels
    const n = @max(2.0, n_f);
    return @round(s * n) / n;
}

// ── The exact warps, what the fast ones are held to ─────────────────
// Bend, fold and clip with the functions in f64 (std.math.pow, @sin,
// std.math.tanh) at the coefficients the warps work with, the other modes
// as they are. Tests only: warp_edges renders its path with them where a
// test asks for it (Probe.exact), the reference of the fast functions.

/// apply_phase_warp with the bends in f64.
pub fn apply_phase_warp_exact(mode: PhaseWarpMode, phase: f32, amount: f32) f32 {
    const amt = std.math.clamp(amount, 0.0, 1.0);
    const p = std.math.clamp(phase, 0.0, 1.0 - 1e-7);
    if (amt < 1e-6) return apply_phase_warp(mode, phase, amount);
    // The exponent as the bends have it, an f32.
    const e32: f32 = 1.0 + amt * 3.0;
    const e: f64 = e32;
    return switch (mode) {
        .bend_pos => @floatCast(std.math.pow(f64, @as(f64, p), e)),
        .bend_neg => @floatCast(1.0 - std.math.pow(f64, 1.0 - @as(f64, p), e)),
        else => apply_phase_warp(mode, phase, amount),
    };
}

/// apply_wave_warp_with with the fold and the clip in f64.
pub fn apply_wave_warp_with_exact(mode: WaveWarpMode, sample: f32, c: WaveCoeffs) f32 {
    if (c.gain < 1e-6) return sample;
    const s: f64 = sample;
    return switch (mode) {
        .fold => @floatCast(@sin(std.math.pi * s * @as(f64, c.gain)) * @as(f64, c.norm)),
        .clip => @floatCast(std.math.tanh(s * @as(f64, c.gain)) * @as(f64, c.norm)),
        else => apply_wave_warp_with(mode, sample, c),
    };
}

// ── The warps for vectors (#544) ────────────────────────────────────
// Unison voices eight at a time, lane by lane what the functions above do.

fn vsplat(comptime N: comptime_int, x: f32) @Vector(N, f32) {
    return @splat(x);
}

/// [0, mid) onto [0, 0.5), [mid, 1) onto [0.5, 1): mirror, pwm, phase_dist.
inline fn two_segments_v(comptime N: comptime_int, p: @Vector(N, f32), mid: f32) @Vector(N, f32) {
    const below = p / vsplat(N, mid) * vsplat(N, 0.5);
    const above = vsplat(N, 0.5) + (p - vsplat(N, mid)) / vsplat(N, 1.0 - mid) * vsplat(N, 0.5);
    return @select(f32, p < vsplat(N, mid), below, above);
}

/// apply_phase_warp for a vector of phases.
pub inline fn apply_phase_warp_v(comptime N: comptime_int, mode: PhaseWarpMode, phase: @Vector(N, f32), amount: f32) @Vector(N, f32) {
    @setFloatMode(.optimized);
    const amt = std.math.clamp(amount, 0.0, 1.0);
    const p = @max(vsplat(N, 0.0), @min(phase, vsplat(N, 1.0 - 1e-7)));
    if (amt < 1e-6) return p;
    return switch (mode) {
        .none => p,
        .bend_pos => fast_math.pow01_v(N, p, 1.0 + amt * 3.0),
        .bend_neg => vsplat(N, 1.0) - fast_math.pow01_v(N, vsplat(N, 1.0) - p, 1.0 + amt * 3.0),
        .mirror => two_segments_v(N, p, 0.5 - amt * 0.4),
        .pwm => two_segments_v(N, p, 0.5 + amt * 0.4),
        .quantize => blk: {
            const n = @max(2.0, 256.0 - amt * 252.0);
            break :blk @floor(p * vsplat(N, n)) / vsplat(N, n);
        },
        .phase_dist => two_segments_v(N, p, @max(0.5 - amt * 0.45, 0.01)),
    };
}

inline fn wave_clip_v(comptime N: comptime_int, x: @Vector(N, f32), c: WaveCoeffs) @Vector(N, f32) {
    @setFloatMode(.strict);
    return fast_math.tanh_v(N, x * vsplat(N, c.gain)) * vsplat(N, c.norm);
}

/// apply_wave_warp_with for a vector of samples.
pub inline fn apply_wave_warp_with_v(comptime N: comptime_int, mode: WaveWarpMode, x: @Vector(N, f32), c: WaveCoeffs) @Vector(N, f32) {
    @setFloatMode(.optimized);
    if (c.gain < 1e-6) return x;
    return switch (mode) {
        .none => x,
        .fold => fast_math.sin_pi_v(N, x * vsplat(N, c.gain)) * vsplat(N, c.norm),
        .clip => wave_clip_v(N, x, c),
        .bitcrush => blk: {
            const n = @max(2.0, 256.0 - c.gain * 252.0);
            break :blk @round(x * vsplat(N, n)) / vsplat(N, n);
        },
    };
}

// ── Tests ───────────────────────────────────────────────────────────

test "warp: bend, fold and clip are the exact functions to within 1e-6 at every amount (#544)" {
    // The functions in f64, at the coefficients the warp works with (the
    // gain of fold and clip is an f32, so is what multiplies the curve): the
    // polynomials move the spectrum of a warped wave by less than -120 dB.
    var worst: f64 = 0;
    var worst_of = [_]f64{0} ** 4; // bend_pos, bend_neg, fold, clip
    var amt_of = [_]f32{0} ** 4;
    for (0..21) |k| {
        const amt: f32 = @as(f32, @floatFromInt(k)) / 20.0;
        const e: f64 = 1.0 + @as(f64, amt) * 3.0;
        const fc = wave_coeffs(.fold, amt);
        const cc = wave_coeffs(.clip, amt);
        for (0..4001) |i| {
            const p: f32 = @min(@as(f32, @floatFromInt(i)) / 4000.0, 1.0 - 1e-7);
            const x: f32 = @as(f32, @floatFromInt(i)) / 2000.0 - 1.0;
            if (amt >= 1e-6) {
                const errs = [_]f64{
                    @abs(@as(f64, apply_phase_warp(.bend_pos, p, amt)) - std.math.pow(f64, p, e)),
                    @abs(@as(f64, apply_phase_warp(.bend_neg, p, amt)) - (1.0 - std.math.pow(f64, 1.0 - @as(f64, p), e))),
                    @abs(@as(f64, apply_wave_warp(.fold, x, amt)) - @sin(std.math.pi * @as(f64, x) * @as(f64, fc.gain)) * @as(f64, fc.norm)),
                    @abs(@as(f64, apply_wave_warp(.clip, x, amt)) - std.math.tanh(@as(f64, x) * @as(f64, cc.gain)) * @as(f64, cc.norm)),
                };
                for (errs, 0..) |err, c| {
                    if (err > worst_of[c]) {
                        worst_of[c] = err;
                        amt_of[c] = amt;
                    }
                    worst = @max(worst, err);
                }
            }
        }
    }
    std.debug.print("\n[#544] largest difference to the exact functions: bend_pos {e} (amount {d}), bend_neg {e} ({d}), fold {e} ({d}), clip {e} ({d})\n", .{ worst_of[0], amt_of[0], worst_of[1], amt_of[1], worst_of[2], amt_of[2], worst_of[3], amt_of[3] });
    try std.testing.expect(worst < 1e-6);
}

// ── Enum Structure Tests ────────────────────────────────────────────

test "warp: fold and clip are the identity at amount 0 and leave it steadily, at 1 they are what they were (#545)" {
    // The largest change of a wave in [-1, 1] by a small amount a: of the
    // order of (5 pi a)^2 / 16 for the fold and (5 a)^2 / 8 for the clip, so
    // under a for every a up to 0.01. It was a whole fold at once.
    for ([_]WaveWarpMode{ .fold, .clip }) |mode| {
        for ([_]f32{ 1e-6, 1e-5, 1e-4, 1e-3, 1e-2 }) |a| {
            var worst: f32 = 0.0;
            for (0..2001) |i| {
                const x: f32 = @as(f32, @floatFromInt(i)) / 1000.0 - 1.0;
                worst = @max(worst, @abs(apply_wave_warp(mode, x, a) - x));
            }
            try std.testing.expect(worst < a);
        }
    }
    // At amount 1 they are sin(5 pi s) and tanh(5 s) (to 1e-4: tanh(5) is
    // 0.99991, the factor the clip is scaled by now).
    for (0..2001) |i| {
        const x: f32 = @as(f32, @floatFromInt(i)) / 1000.0 - 1.0;
        try std.testing.expect(@abs(@as(f64, apply_wave_warp(.fold, x, 1.0)) - @sin(5.0 * std.math.pi * @as(f64, x))) < 1e-5);
        try std.testing.expect(@abs(@as(f64, apply_wave_warp(.clip, x, 1.0)) - std.math.tanh(5.0 * @as(f64, x))) < 1e-4);
    }
}

test "warp: PhaseWarpMode has 7 variants" {
    const fields = @typeInfo(PhaseWarpMode).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 7), fields.len);
}

test "warp: WaveWarpMode has 4 variants" {
    const fields = @typeInfo(WaveWarpMode).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 4), fields.len);
}

// ── Phase-Domain: Signal Change Tests (AC-WARP-5) ──────────────────

test "warp: bend_pos changes signal" {
    const phase = 0.3;
    const warped = apply_phase_warp(.bend_pos, phase, 0.5);
    try std.testing.expect(warped != phase);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

test "warp: bend_neg changes signal" {
    const phase = 0.3;
    const warped = apply_phase_warp(.bend_neg, phase, 0.5);
    try std.testing.expect(warped != phase);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

test "warp: mirror changes signal" {
    const phase = 0.3;
    const warped = apply_phase_warp(.mirror, phase, 0.5);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

test "warp: pwm changes signal" {
    const phase = 0.3;
    const warped = apply_phase_warp(.pwm, phase, 0.5);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

test "warp: quantize changes signal" {
    const phase = 0.37;
    const warped = apply_phase_warp(.quantize, phase, 0.8);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

test "warp: phase_dist changes signal" {
    const phase = 0.3;
    const warped = apply_phase_warp(.phase_dist, phase, 0.5);
    try std.testing.expect(@abs(warped - phase) > 0.001);
}

// ── Wave-Domain: Signal Change Tests (AC-WARP-5) ───────────────────

test "warp: fold changes signal" {
    const sample: f32 = 0.5;
    const warped = apply_wave_warp(.fold, sample, 0.5);
    try std.testing.expect(@abs(warped - sample) > 0.001);
}

test "warp: clip changes signal" {
    const sample: f32 = 0.5;
    const warped = apply_wave_warp(.clip, sample, 0.5);
    try std.testing.expect(@abs(warped - sample) > 0.001);
}

test "warp: bitcrush changes signal" {
    const sample: f32 = 0.37;
    const warped = apply_wave_warp(.bitcrush, sample, 0.8);
    try std.testing.expect(@abs(warped - sample) > 0.001);
}

// ── Bypass Tests (AC-WARP-6) ────────────────────────────────────────

test "warp: all phase warps bypass at amount=0" {
    const phases = [_]f32{ 0.0, 0.1, 0.25, 0.5, 0.75, 0.99 };
    const modes = [_]PhaseWarpMode{ .none, .bend_pos, .bend_neg, .mirror, .pwm, .quantize, .phase_dist };
    for (modes) |mode| {
        for (phases) |p| {
            const result = apply_phase_warp(mode, p, 0.0);
            try std.testing.expect(@abs(result - p) < 0.001);
        }
    }
}

test "warp: all wave warps bypass at amount=0" {
    const samples = [_]f32{ -1.0, -0.5, 0.0, 0.5, 1.0 };
    const modes = [_]WaveWarpMode{ .none, .fold, .clip, .bitcrush };
    for (modes) |mode| {
        for (samples) |s| {
            const result = apply_wave_warp(mode, s, 0.0);
            try std.testing.expect(@abs(result - s) < 0.001);
        }
    }
}

// ── Stability Tests (AC-WARP-7) ────────────────────────────────────

test "warp: phase warps stable at extreme values" {
    const modes = [_]PhaseWarpMode{ .bend_pos, .bend_neg, .mirror, .pwm, .quantize, .phase_dist };
    const extreme_phases = [_]f32{ 0.0, 1e-7, 0.5, 1.0 - 1e-7 };
    const extreme_amounts = [_]f32{ 0.0, 0.5, 1.0 };
    for (modes) |mode| {
        for (extreme_phases) |p| {
            for (extreme_amounts) |a| {
                const result = apply_phase_warp(mode, p, a);
                try std.testing.expect(!std.math.isNan(result));
                try std.testing.expect(!std.math.isInf(result));
                try std.testing.expect(result >= 0.0 and result <= 1.0);
            }
        }
    }
}

test "warp: wave warps stable at extreme values" {
    const modes = [_]WaveWarpMode{ .fold, .clip, .bitcrush };
    const extreme_samples = [_]f32{ -1.0, -0.001, 0.0, 0.001, 1.0 };
    const extreme_amounts = [_]f32{ 0.0, 0.5, 1.0 };
    for (modes) |mode| {
        for (extreme_samples) |s| {
            for (extreme_amounts) |a| {
                const result = apply_wave_warp(mode, s, a);
                try std.testing.expect(!std.math.isNan(result));
                try std.testing.expect(!std.math.isInf(result));
            }
        }
    }
}

// ── PWM Multi-Waveform Test (AC-WARP-8) ────────────────────────────

test "warp: pwm works with saw, square, triangle phase patterns" {
    // PWM remaps phase — test that it produces distinct warp for different
    // phases representing different waveform positions
    const amount: f32 = 0.5;

    // Saw: linearly increasing phase
    const saw_phase: f32 = 0.7;
    const saw_warped = apply_phase_warp(.pwm, saw_phase, amount);
    try std.testing.expect(saw_warped != saw_phase);

    // Square: test both halves
    const sq_phase_low: f32 = 0.2;
    const sq_phase_high: f32 = 0.8;
    const sq_low = apply_phase_warp(.pwm, sq_phase_low, amount);
    const sq_high = apply_phase_warp(.pwm, sq_phase_high, amount);
    try std.testing.expect(sq_low < 0.5); // Still in first half
    try std.testing.expect(sq_high >= 0.5); // Still in second half

    // Triangle: test midpoint
    const tri_phase: f32 = 0.25;
    const tri_warped = apply_phase_warp(.pwm, tri_phase, amount);
    try std.testing.expect(tri_warped != tri_phase);
    try std.testing.expect(!std.math.isNan(tri_warped));
}

// ── Quantize / Phase-Dist Functional Tests (AC-WARP-9) ─────────────

test "warp: quantize produces staircase output" {
    // With amount=1.0, N=4 → only 4 phase levels
    const amt: f32 = 1.0;
    var unique_values: usize = 0;
    var last_val: f32 = -1.0;
    for (0..100) |i| {
        const p: f32 = @as(f32, @floatFromInt(i)) / 100.0;
        const result = apply_phase_warp(.quantize, p, amt);
        if (@abs(result - last_val) > 0.001) {
            unique_values += 1;
            last_val = result;
        }
    }
    // With N=4, should have exactly 4 unique values
    try std.testing.expect(unique_values <= 5);
    try std.testing.expect(unique_values >= 3);
}

test "warp: every stair of quantize lies at its height and begins at its place" {
    // Counted alone, stairs may all lie wrong. At 0.8 there are 54.4 of them:
    // the last is 0.4 of one wide, and it is as high above the one before as
    // any other.
    for ([_]f32{ 0.1, 0.33, 0.5, 0.8, 0.95, 1.0 }) |amt| {
        const n = 256.0 - 252.0 * @as(f64, amt);
        const count: usize = @intFromFloat(@ceil(n - 1.0e-4));
        for (0..count) |k| {
            const height = @as(f64, @floatFromInt(k)) / n;
            const end = @min(1.0, @as(f64, @floatFromInt(k + 1)) / n);
            // Close to both edges and between them: a hundredth of a stair is
            // far more than the phase is rounded by.
            for ([_]f64{ 0.01, 0.5, 0.99 }) |along| {
                const p: f32 = @floatCast(height + along * (end - height));
                try std.testing.expectApproxEqAbs(height, @as(f64, apply_phase_warp(.quantize, p, amt)), 1.0e-6);
            }
        }
    }
}

test "warp: phase_dist creates two-segment mapping" {
    const amt: f32 = 0.8;
    // Before breakpoint: steep slope (phase advances faster)
    const p1 = apply_phase_warp(.phase_dist, 0.02, amt);
    // After breakpoint: shallow slope
    const p2 = apply_phase_warp(.phase_dist, 0.5, amt);
    // The first segment should map small input to larger output (steep)
    try std.testing.expect(p1 > 0.02); // Steeper than linear
    // Output at 0.5 should be past midpoint
    try std.testing.expect(p2 >= 0.5);
}

// ── Monotonicity Test ──────────────────────────────────────────────

test "warp: all phase warps produce monotonically increasing output" {
    const modes = [_]PhaseWarpMode{ .bend_pos, .bend_neg, .mirror, .pwm, .quantize, .phase_dist };
    for (modes) |mode| {
        var prev: f32 = -1.0;
        for (0..100) |i| {
            const p: f32 = @as(f32, @floatFromInt(i)) / 100.0;
            const result = apply_phase_warp(mode, p, 0.5);
            try std.testing.expect(result >= prev - 1e-6); // Allow tiny float error
            prev = result;
        }
    }
}

// ── Range Tests ────────────────────────────────────────────────────

test "warp: phase warps output in [0, 1)" {
    const modes = [_]PhaseWarpMode{ .bend_pos, .bend_neg, .mirror, .pwm, .quantize, .phase_dist };
    for (modes) |mode| {
        for (0..100) |i| {
            const p: f32 = @as(f32, @floatFromInt(i)) / 100.0;
            for ([_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 }) |amt| {
                const result = apply_phase_warp(mode, p, amt);
                try std.testing.expect(result >= 0.0);
                try std.testing.expect(result <= 1.0);
            }
        }
    }
}

test "warp: wave clip output bounded [-1, 1]" {
    // Wave warps receive samples from wavetable lookup (bounded [-1.2, 1.2] due to Gibbs).
    // Test with realistic input range.
    const samples = [_]f32{ -1.0, -0.7, -0.3, 0.0, 0.3, 0.7, 1.0 };
    for (samples) |s| {
        for ([_]f32{ 0.1, 0.5, 1.0 }) |amt| {
            const result = apply_wave_warp(.clip, s, amt);
            try std.testing.expect(result >= -1.0 and result <= 1.0);
        }
    }
}

// ── Complementary Bend Test ────────────────────────────────────────

test "warp: bend_pos and bend_neg are complementary" {
    // bend_neg(p) ≈ 1 - bend_pos(1-p) — complementary relationship
    const amt: f32 = 0.7;
    const phases = [_]f32{ 0.1, 0.3, 0.5, 0.7, 0.9 };
    for (phases) |p| {
        const pos = apply_phase_warp(.bend_pos, 1.0 - p, amt);
        const neg = apply_phase_warp(.bend_neg, p, amt);
        try std.testing.expect(@abs((1.0 - pos) - neg) < 0.01);
    }
}

test "warp: the vector warps give lane by lane what the scalar ones give, every mode and amount (#544)" {
    const N = 8;
    var worst: f32 = 0.0;
    for (0..21) |k| {
        const amt: f32 = @as(f32, @floatFromInt(k)) / 20.0;
        var i: usize = 0;
        while (i < 4000) : (i += N) {
            var ph: [N]f32 = undefined;
            var x: [N]f32 = undefined;
            for (0..N) |l| {
                ph[l] = @as(f32, @floatFromInt(i + l)) / 4000.0;
                x[l] = @as(f32, @floatFromInt(i + l)) / 2000.0 - 1.0;
            }
            inline for (@typeInfo(PhaseWarpMode).@"enum".fields) |f| {
                const mode: PhaseWarpMode = @enumFromInt(f.value);
                const got: [N]f32 = apply_phase_warp_v(N, mode, ph, amt);
                for (0..N) |l| worst = @max(worst, @abs(got[l] - apply_phase_warp(mode, ph[l], amt)));
            }
            inline for (@typeInfo(WaveWarpMode).@"enum".fields) |f| {
                const mode: WaveWarpMode = @enumFromInt(f.value);
                const c = wave_coeffs(mode, amt);
                const got: [N]f32 = apply_wave_warp_with_v(N, mode, x, c);
                for (0..N) |l| worst = @max(worst, @abs(got[l] - apply_wave_warp_with(mode, x[l], c)));
            }
        }
    }
    std.debug.print("\n[#544] vector warps against scalar: largest difference {e}\n", .{worst});
    try std.testing.expect(worst < 1e-6);
}
