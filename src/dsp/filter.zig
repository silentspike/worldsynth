const std = @import("std");

// ── Cytomic SVF Zero-Delay-Feedback Filter (WP-016) ─────────────────
// Andrew Simper's State Variable Filter with zero-delay feedback.
// f64 integrators for numerical stability at low cutoff frequencies.
// 7 modes: LP, HP, BP, Notch, Peak, Shelf, Allpass.
// Block-processing: f32 → f64 → f32 per sample.
// Reference: Cytomic Technical Paper, "Solving the continuous SVF
// equations using trapezoidal integration and equivalent currents"

pub const BLOCK_SIZE: usize = 128;

pub const Mode = enum { lp, hp, bp, notch, peak, shelf, allpass };

pub const SvfCoeffs = struct {
    a1: f64,
    a2: f64,
    a3: f64,
    k: f64,
    g: f64,
    /// Damping that grows with the square of the band-pass state (#529):
    /// k + nl·bp² is solved each sample. 0 keeps the filter linear.
    nl: f64 = 0.0,
};

// ── Self-oscillation of the voice filter (#529) ──────────────────────
// With k = 2 - 2r the filter at r = 1 is a lossless resonator: nothing
// holds its level, each excitation at its frequency adds to it. As in an
// analog filter, the damping grows with the level instead: k + β·bp²
// (the damping of a van der Pol oscillator). At the top of the range k goes
// slightly below zero, so the filter starts by itself, and the level
// settles where the mean damping is zero: for a sine of amplitude A,
// k·A²/2 + β·3A⁴/8 = 0, A = sqrt(4·K_TOP / (3·β)).
/// How far k goes below zero at r = 1.
const K_TOP: f64 = 0.05;
/// Where k starts going below its linear course.
const K_TOP_FROM: f64 = 0.95;
/// Below this resonance the filter stays linear (its distortion unchanged).
const NL_FROM: f64 = 0.8;
/// The amplitude of the band-pass (and low-pass) the self-oscillation settles at.
pub const SELF_OSC_AMPLITUDE: f64 = 0.5;
const NL_BETA: f64 = 4.0 * K_TOP / (3.0 * SELF_OSC_AMPLITUDE * SELF_OSC_AMPLITUDE);

fn smoothstep(from: f64, to: f64, x: f64) f64 {
    const t = std.math.clamp((x - from) / (to - from), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

/// The coefficients of the SVF as the voice filter (filter 1 and 2): as
/// make_coeffs, and at high resonance the damping that holds the level of
/// the self-oscillation. Other users of the SVF (phaser, formant, EQ,
/// vocoder, K35) stay linear with make_coeffs.
pub fn make_voice_coeffs(cutoff: f32, resonance: f32, sample_rate: f32) SvfCoeffs {
    return voice_coeffs_for(prewarp(cutoff, sample_rate), resonance);
}

/// `make_voice_coeffs` for a prewarped frequency `g` (see `prewarp`): a ramp
/// of the cutoff steps `g` by a factor a sample instead of a tan() each.
pub fn voice_coeffs_for(g: f64, resonance: f32) SvfCoeffs {
    var c = coeffs_for(g, resonance);
    const r: f64 = @max(0.0, @min(1.0, resonance));
    if (r <= NL_FROM) return c;
    c.k -= K_TOP * smoothstep(K_TOP_FROM, 1.0, r);
    c.nl = NL_BETA * smoothstep(NL_FROM, 1.0, r);
    c.a1 = 1.0 / (1.0 + c.g * (c.g + c.k));
    c.a2 = c.g * c.a1;
    c.a3 = c.g * c.a2;
    return c;
}

/// The band-pass and the low-pass of one sample, and what the damping takes
/// of the first: k·v1, with `nl` (k + nl·v1²)·v1.
const Solution = struct { v1: f64, v2: f64, damped: f64 };

/// The filter's two equations solved for this sample. With `nl` the damping
/// hangs on the band-pass it is solved for: D·v1 + g·nl·v1³ = D·v, v the
/// band-pass without it. One step of Newton's from v is within 0.01 cents
/// and 0.2 % of the level of the solution where the filter sounds by itself
/// (further off the louder it is driven: 3.3 % at v = 2, 7040 Hz and
/// 44.1 kHz), and grows with v wherever it begins. Read from the state
/// instead, the damping is half a sample late and turns the pitch by
/// nl·A²/8·sin(w): a filter sounding by itself at 7040 Hz was 12 cents
/// sharp at 44.1 kHz (docs/models/svf_pitch.py).
inline fn solve(c: SvfCoeffs, v3: f64, z1: f64, z2: f64) Solution {
    @setFloatMode(.optimized);
    const v = c.a1 * z1 + c.a2 * v3;
    if (c.nl == 0.0) return .{ .v1 = v, .v2 = z2 + c.a2 * z1 + c.a3 * v3, .damped = c.k * v };
    const grown = c.nl * v * v;
    const q = c.a2 * grown;
    const part = 1.0 / (1.0 + 3.0 * q);
    const v1 = v * (1.0 + 2.0 * q) * part;
    return .{ .v1 = v1, .v2 = z2 + c.g * v1, .damped = c.k * v1 + grown * v * part };
}

/// Compute SVF coefficients from cutoff frequency, resonance, and sample rate.
/// cutoff: Hz (20..20000), resonance: 0.0..1.0 (0=no reso, 1=self-oscillation).
pub fn make_coeffs(cutoff: f32, resonance: f32, sample_rate: f32) SvfCoeffs {
    return coeffs_for(prewarp(cutoff, sample_rate), resonance);
}

/// The highest cutoff of the filters, as a share of the sample rate: just
/// under Nyquist. One limit for every path that computes their coefficients
/// (the phaser filter clamped at 0.45 at rest and here while it moved: at
/// 44.1 kHz, between 19 845 and 20 000 Hz, g stepped from 6.80 to 6.31 when
/// a sweep came to rest).
pub const HIGHEST: f32 = 0.499;

/// The prewarped frequency (bilinear transform) of `cutoff`, clamped to 20 Hz
/// and just under Nyquist: what the SVF and the ladder are computed from.
pub fn prewarp(cutoff: f32, sample_rate: f32) f64 {
    const fc = @max(20.0, @min(@as(f32, @floatFromInt(@as(u32, @intFromFloat(sample_rate)))) * HIGHEST, cutoff));
    return @tan(std.math.pi * @as(f64, fc) / @as(f64, sample_rate));
}

/// The coefficients for a prewarped frequency `g`.
pub fn coeffs_for(g: f64, resonance: f32) SvfCoeffs {
    const r = @max(0.0, @min(1.0, resonance));

    // Damping: resonance 0→k=2 (no resonance), resonance 1→k≈0 (self-oscillation)
    const k: f64 = 2.0 - 2.0 * @as(f64, r);

    // Cytomic SVF coefficients
    const a1 = 1.0 / (1.0 + g * (g + k));
    const a2 = g * a1;
    const a3 = g * a2;

    return .{ .a1 = a1, .a2 = a2, .a3 = a3, .k = k, .g = g };
}

/// Process a single sample through the SVF.
/// Input/output are f32, internal state is f64 for numerical stability.
pub inline fn process_sample(input: f32, z1: *f64, z2: *f64, given: SvfCoeffs, mode: Mode) f32 {
    @setFloatMode(.optimized);
    // Self-oscillation dither: f64 has no thermal noise, so at high resonance
    // the filter needs a tiny DC kick to start oscillating. 1e-18 is inaudible
    // but sufficient to break the numerical zero-state deadlock.
    const dither: f64 = if (given.k < 0.1) 1e-18 else 0.0;
    const v0: f64 = @as(f64, @floatCast(input)) + dither;
    // The level at high resonance is held by the damping in `solve` (#529).
    const v3 = v0 - z2.*;
    const now = solve(given, v3, z1.*, z2.*);
    const v1 = now.v1;
    const v2 = now.v2;

    // State update: clean trapezoidal integration (no saturation on integrators)
    z1.* = 2.0 * v1 - z1.*;
    z2.* = 2.0 * v2 - z2.*;

    const raw_output: f64 = switch (mode) {
        .lp => v2,
        .hp => v0 - now.damped - v2,
        .bp => v1,
        .notch => v0 - now.damped,
        .peak => 2.0 * v2 - v0 + now.damped,
        .shelf => v0 + now.damped,
        .allpass => v0 - 2.0 * now.damped,
    };

    // Resonance bass compensation: high resonance steals energy from the fundamental,
    // making the sound thin. Compensate by boosting output proportional to resonance.
    // Only for LP/BP where bass preservation matters. HP intentionally removes bass.
    // k=2 at reso=0, k≈0 at reso=1 → (2-k)/2 = reso → comp = 1 + 0.3*reso
    const output = switch (mode) {
        .lp, .bp => raw_output * (1.0 + (2.0 - given.k) * 0.15),
        else => raw_output,
    };

    return @floatCast(output);
}

/// Process a single sample with continuous LP↔BP↔HP morphing.
/// morph=0.0: pure LP, morph=0.5: pure BP, morph=1.0: pure HP.
/// Zero CPU overhead beyond process_sample (just 2 extra multiplies for output blending).
pub inline fn process_sample_morph(input: f32, z1: *f64, z2: *f64, given: SvfCoeffs, morph: f64) f32 {
    @setFloatMode(.optimized);
    const v0: f64 = @floatCast(input);
    const v3 = v0 - z2.*;
    const now = solve(given, v3, z1.*, z2.*);
    const v1 = now.v1;
    const v2 = now.v2;

    z1.* = 2.0 * v1 - z1.*;
    z2.* = 2.0 * v2 - z2.*;

    // All three outputs available from same computation:
    const lp = v2;
    const bp = v1;
    const hp = v0 - now.damped - v2;

    // Equal-power crossfade: 0→LP, 0.5→BP, 1.0→HP
    // Uses cos/sin for constant-power blending (no loudness dips at transitions)
    const raw_output = if (morph <= 0.5) blk: {
        const t = morph * 2.0; // 0→1 over LP→BP range
        const angle = t * (std.math.pi * 0.5);
        break :blk lp * @cos(angle) + bp * @sin(angle);
    } else blk: {
        const t = (morph - 0.5) * 2.0; // 0→1 over BP→HP range
        const angle = t * (std.math.pi * 0.5);
        break :blk bp * @cos(angle) + hp * @sin(angle);
    };

    // Bass compensation (only effective in LP-ish range, fades as morph→HP)
    const comp = 1.0 + (2.0 - given.k) * 0.15 * @max(0.0, 1.0 - morph);
    return @floatCast(raw_output * comp);
}

/// The first hundredth of the morph: over it the filter goes from its mode to
/// the morph's low pass.
pub const START: f32 = 0.01;

/// Below this the morph is at rest (a smoother on its way to nothing comes by
/// here; of what it changes, 140 dB down).
pub const START_REST: f32 = 1e-9;

/// One sample while the morph is in its first hundredth. It plays the low
/// pass at its start, whatever the mode: taken at once where it began, the
/// first move of the knob was a step, with the high pass from the one filter
/// to the other. The two ways start from the same state, and what they leave
/// there is blended as their sound is, so the filter stays one filter.
pub inline fn process_sample_start(input: f32, z1: *f64, z2: *f64, given: SvfCoeffs, mode: Mode, morph: f32) f32 {
    const by = @min(1.0, morph / START);
    var at = [2]f64{ z1.*, z2.* };
    var to = at;
    const out = process_sample(input, &at[0], &at[1], given, mode);
    const morphed = process_sample_morph(input, &to[0], &to[1], given, morph);
    z1.* = at[0] + (to[0] - at[0]) * by;
    z2.* = at[1] + (to[1] - at[1]) * by;
    return out + (morphed - out) * by;
}

/// One sample of the filter with its morph where it stands. The morph has
/// the say over the mode.
pub inline fn process_sample_at(input: f32, z1: *f64, z2: *f64, given: SvfCoeffs, mode: Mode, morph: f32) f32 {
    if (morph <= START_REST) return process_sample(input, z1, z2, given, mode);
    if (morph > START) return process_sample_morph(input, z1, z2, given, morph);
    return process_sample_start(input, z1, z2, given, mode, morph);
}

/// Process a block of 128 samples through the SVF.
pub fn process_block(
    in: *const [BLOCK_SIZE]f32,
    out: *[BLOCK_SIZE]f32,
    z1: *f64,
    z2: *f64,
    coeffs: SvfCoeffs,
    mode: Mode,
) void {
    process_block_n(in, out, z1, z2, coeffs, mode);
}

/// Variable-length filter block (for dynamic buffer sizes).
pub fn process_block_n(
    in: []const f32,
    out: []f32,
    z1: *f64,
    z2: *f64,
    coeffs: SvfCoeffs,
    mode: Mode,
) void {
    @setFloatMode(.optimized);
    for (in, out) |sample_in, *sample_out| {
        sample_out.* = process_sample(sample_in, z1, z2, coeffs, mode);
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "svf lp 20Hz stable" {
    var z1: f64 = 0;
    var z2: f64 = 0;
    const coeffs = make_coeffs(20.0, 0.5, 44100.0);

    // Feed 44100 samples (1 second) of white-ish signal
    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0; // naive saw
        const output = process_sample(input, &z1, &z2, coeffs, .lp);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(z1))));
        try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(z2))));
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "svf hp passes high freq" {
    var z1: f64 = 0;
    var z2: f64 = 0;
    const coeffs = make_coeffs(10000.0, 0.5, 44100.0);

    // Feed 15kHz sine through HP @ 10kHz — should pass
    var phase: f32 = 0.0;
    const phase_inc: f32 = 15000.0 / 44100.0;
    var max_output: f32 = 0.0;

    // Warmup: let filter settle
    for (0..4410) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        _ = process_sample(input, &z1, &z2, coeffs, .hp);
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }

    // Measure
    for (0..4410) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        const output = process_sample(input, &z1, &z2, coeffs, .hp);
        if (@abs(output) > max_output) max_output = @abs(output);
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }
    try std.testing.expect(max_output > 0.5);
}

test "svf high reso stable" {
    var z1: f64 = 0;
    var z2: f64 = 0;
    const coeffs = make_coeffs(1000.0, 0.99, 44100.0);

    // Feed 44100 samples at high resonance
    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0;
        const output = process_sample(input, &z1, &z2, coeffs, .lp);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(z1))));
        try std.testing.expect(!std.math.isInf(@as(f32, @floatCast(z1))));
        try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(z2))));
        try std.testing.expect(!std.math.isInf(@as(f32, @floatCast(z2))));
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "block equals sample loop" {
    const coeffs = make_coeffs(1000.0, 0.5, 44100.0);

    // Generate input
    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = 2.0 * phase - 1.0;
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    // Process via sample loop
    var z1_s: f64 = 0;
    var z2_s: f64 = 0;
    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = process_sample(s, &z1_s, &z2_s, coeffs, .lp);
    }

    // Process via block
    var z1_b: f64 = 0;
    var z2_b: f64 = 0;
    var out_block: [BLOCK_SIZE]f32 = undefined;
    process_block(&input, &out_block, &z1_b, &z2_b, coeffs, .lp);

    // Must be identical
    for (out_sample, out_block) |s, b| {
        try std.testing.expectEqual(s, b);
    }
    try std.testing.expectEqual(z1_s, z1_b);
    try std.testing.expectEqual(z2_s, z2_b);
}

test "all 7 modes produce finite output" {
    const modes = [_]Mode{ .lp, .hp, .bp, .notch, .peak, .shelf, .allpass };
    const coeffs = make_coeffs(1000.0, 0.5, 44100.0);

    for (modes) |mode| {
        var z1: f64 = 0;
        var z2: f64 = 0;
        var phase: f32 = 0.0;
        for (0..1000) |_| {
            const input = 2.0 * phase - 1.0;
            const output = process_sample(input, &z1, &z2, coeffs, mode);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "lp attenuates high frequencies" {
    var z1: f64 = 0;
    var z2: f64 = 0;
    const coeffs = make_coeffs(500.0, 0.5, 44100.0);

    // Feed 10kHz sine through LP @ 500Hz — should attenuate significantly
    var phase: f32 = 0.0;
    const phase_inc: f32 = 10000.0 / 44100.0;

    // Warmup
    for (0..4410) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        _ = process_sample(input, &z1, &z2, coeffs, .lp);
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }

    // Measure
    var max_output: f32 = 0.0;
    for (0..4410) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        const output = process_sample(input, &z1, &z2, coeffs, .lp);
        if (@abs(output) > max_output) max_output = @abs(output);
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }
    // 10kHz through 500Hz LP should be heavily attenuated (< 0.05)
    try std.testing.expect(max_output < 0.05);
}

test "coeffs are valid for extreme parameters" {
    // Very low cutoff
    const c1 = make_coeffs(20.0, 0.0, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c1.a1))));
    try std.testing.expect(!std.math.isInf(@as(f32, @floatCast(c1.a1))));

    // Very high cutoff
    const c2 = make_coeffs(20000.0, 0.0, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c2.a1))));

    // Max resonance
    const c3 = make_coeffs(1000.0, 1.0, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c3.a1))));

    // Edge: cutoff > Nyquist (clamped)
    const c4 = make_coeffs(30000.0, 0.5, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c4.a1))));
}

test "the SVF's loop is stable at every cutoff and rate, up to the resonance from which it sings by itself" {
    // The state's matrix of process_sample with the damping its resonance
    // rests at (what `solve` adds at a level only damps more): its largest
    // eigenvalue is at most 1. The drive works in front of it and has no
    // part in the loop; a tanh with a gain inside had, and whistled.
    var largest: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |rate| for (0..61) |i| for (0..51) |j| {
        const cutoff = 20.0 * std.math.pow(f32, 1000.0, @as(f32, @floatFromInt(i)) / 60.0);
        // Below the point from which the voice's filter sings by itself.
        const reso: f32 = @floatCast(NL_FROM * @as(f64, @floatFromInt(j)) / 50.0);
        const c = make_voice_coeffs(cutoff, reso, rate);
        const m = [2][2]f64{ .{ 2.0 * c.a1 - 1.0, -2.0 * c.a2 }, .{ 2.0 * c.a2, 1.0 - 2.0 * c.a3 } };
        const half_trace = 0.5 * (m[0][0] + m[1][1]);
        const det = m[0][0] * m[1][1] - m[0][1] * m[1][0];
        const disc = half_trace * half_trace - det;
        const radius = if (disc >= 0.0) @abs(half_trace) + @sqrt(disc) else @sqrt(det);
        largest = @max(largest, radius);
    };
    std.debug.print("\n[SVF] the loop's largest eigenvalue {d:.9}\n", .{largest});
    try std.testing.expect(largest <= 1.0);
}

test "svf: the morph starts without a step, in every mode" {
    // The knob a hair to either side of where a way of its own takes over:
    // the same sound, sample for sample. At once, the morph's first
    // hundredth was the whole way from the high pass to the low pass. 90 dB
    // is what two ways of one calculation are held to.
    const rate = 48_000.0;
    const coeffs = make_coeffs(800.0, 0.3, rate);
    const pairs = [_][2]f32{ .{ 0.0, START_REST * 2.0 }, .{ START, START * 1.0001 } };
    for (std.enums.values(Mode)) |mode| {
        for (pairs, 0..) |pair, which| {
            var state = [2][2]f64{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } };
            var apart: f64 = 0.0;
            var loudest: f64 = 0.0;
            for (0..4800) |i| {
                const x: f32 = @floatCast(@sin(2.0 * std.math.pi * 261.6 * @as(f64, @floatFromInt(i)) / rate));
                var out: [2]f32 = undefined;
                for (&out, &state, pair) |*o, *z, morph| o.* = process_sample_at(x, &z[0], &z[1], coeffs, mode, morph);
                apart = @max(apart, @abs(@as(f64, out[0]) - out[1]));
                loudest = @max(loudest, @abs(@as(f64, out[0])));
            }
            const db = 20.0 * std.math.log10(apart / loudest + 1e-20);
            if (db > -90.0) std.debug.print("  {s}, pair {d}: {d:.1} dB apart\n", .{ @tagName(mode), which, db });
            try std.testing.expect(loudest > 0.01);
            try std.testing.expect(db < -90.0);
        }
    }
}

test "morph=0.0 equals LP output" {
    const coeffs = make_coeffs(1000.0, 0.5, 44100.0);
    var z1_lp: f64 = 0;
    var z2_lp: f64 = 0;
    var z1_m: f64 = 0;
    var z2_m: f64 = 0;
    var phase: f32 = 0.0;
    for (0..256) |_| {
        const input = 2.0 * phase - 1.0;
        const lp = process_sample(input, &z1_lp, &z2_lp, coeffs, .lp);
        const morphed = process_sample_morph(input, &z1_m, &z2_m, coeffs, 0.0);
        try std.testing.expectApproxEqAbs(lp, morphed, 1e-6);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "morph=1.0 equals HP output" {
    const coeffs = make_coeffs(1000.0, 0.5, 44100.0);
    var z1_hp: f64 = 0;
    var z2_hp: f64 = 0;
    var z1_m: f64 = 0;
    var z2_m: f64 = 0;
    var phase: f32 = 0.0;
    for (0..256) |_| {
        const input = 2.0 * phase - 1.0;
        const hp = process_sample(input, &z1_hp, &z2_hp, coeffs, .hp);
        const morphed = process_sample_morph(input, &z1_m, &z2_m, coeffs, 1.0);
        // HP has no bass compensation, morph at 1.0 has comp=1.0 (no boost) → should match
        try std.testing.expectApproxEqAbs(hp, morphed, 1e-6);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "morph=0.5 equals BP output" {
    const coeffs = make_coeffs(1000.0, 0.5, 44100.0);
    var z1_bp: f64 = 0;
    var z2_bp: f64 = 0;
    var z1_m: f64 = 0;
    var z2_m: f64 = 0;
    var phase: f32 = 0.0;
    for (0..256) |_| {
        const input = 2.0 * phase - 1.0;
        const bp_raw = process_sample(input, &z1_bp, &z2_bp, coeffs, .bp);
        const morphed = process_sample_morph(input, &z1_m, &z2_m, coeffs, 0.5);
        // BP has bass compensation (full), morph at 0.5 has comp*(1-0.5) factor
        // Output magnitudes differ by the comp ratio — verify they're proportional
        if (@abs(bp_raw) > 0.001) {
            const ratio = morphed / bp_raw;
            // Ratio should be close to 1 but not exact due to different comp paths
            try std.testing.expect(@abs(ratio - 1.0) < 0.3);
        }
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "svf: at resonance 1 the voice filter oscillates by itself at its cutoff and holds its level (#529)" {
    const rate: f32 = 48000.0;
    const cutoff: f32 = 1000.0;
    const coeffs = make_voice_coeffs(cutoff, 1.0, rate);
    var z1: f64 = 0;
    var z2: f64 = 0;
    const second: usize = 48000;
    // One click, then nothing: what sounds after is the filter's own.
    var peak_5s: f32 = 0;
    var peak_10s: f32 = 0;
    var crossings: usize = 0;
    var first_crossing: usize = 0;
    var last_crossing: usize = 0;
    var previous: f32 = 0;
    for (0..10 * second) |n| {
        const out = process_sample(if (n == 0) 1.0 else 0.0, &z1, &z2, coeffs, .lp);
        if (n >= 4 * second and n < 5 * second) peak_5s = @max(peak_5s, @abs(out));
        if (n >= 9 * second) {
            peak_10s = @max(peak_10s, @abs(out));
            if (previous < 0 and out >= 0) {
                if (crossings == 0) first_crossing = n;
                last_crossing = n;
                crossings += 1;
            }
        }
        previous = out;
    }
    const hz = @as(f64, @floatFromInt(crossings - 1)) * rate / @as(f64, @floatFromInt(last_crossing - first_crossing));
    const cents = 1200.0 * std.math.log2(hz / cutoff);
    std.debug.print("\n    [#529] SVF at resonance 1, 1 kHz: peak {d:.3} after 5 s, {d:.3} after 10 s, oscillating at {d:.2} Hz ({d:.1} cents)\n", .{ peak_5s, peak_10s, hz, cents });
    // It sounds, at the level it was made for (low-pass with its bass
    // compensation, 1.3), and the level holds.
    try std.testing.expect(peak_10s > 0.4 and peak_10s < 1.0);
    try std.testing.expect(@abs(peak_10s - peak_5s) < 0.01 * peak_5s);
    try std.testing.expect(@abs(cents) < 3.0);
}

test "svf: at resonance 1 a loud saw does not drive the level up (#529)" {
    const rate: f32 = 48000.0;
    var z1: f64 = 0;
    var z2: f64 = 0;
    var peak: f32 = 0;
    var phase: f32 = 0;
    // A saw at full level whose fifth harmonic sits on the cutoff: the old
    // filter added to its resonance with every period.
    const coeffs = make_voice_coeffs(550.0, 1.0, rate);
    for (0..10 * 48000) |_| {
        const out = process_sample(2.0 * phase - 1.0, &z1, &z2, coeffs, .lp);
        try std.testing.expect(std.math.isFinite(out));
        peak = @max(peak, @abs(out));
        phase += 110.0 / rate;
        if (phase >= 1.0) phase -= 1.0;
    }
    std.debug.print("\n    [#529] SVF at resonance 1 under a saw at full level: peak {d:.2} over 10 s\n", .{peak});
    try std.testing.expect(peak < 3.0);
}

test "svf: below resonance 0.8 the voice filter is the linear filter it was (#529)" {
    for ([_]f32{ 0.0, 0.3, 0.5, 0.7, 0.79 }) |r| {
        const voice = make_voice_coeffs(1234.0, r, 48000.0);
        const linear = make_coeffs(1234.0, r, 48000.0);
        try std.testing.expectEqual(linear.a1, voice.a1);
        try std.testing.expectEqual(linear.k, voice.k);
        try std.testing.expectEqual(@as(f64, 0.0), voice.nl);
    }
}
