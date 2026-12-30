const std = @import("std");

// ── Huovilainen Non-Linear Moog Ladder Filter (ZDF, f64) (WP-017) ───
// 4 cascaded 1-pole ZDF stages, 24dB/octave LP.
// f64 integrators for numerical stability, f32 signal I/O.
// Feedback path with tanh saturation for analog character and amplitude limiting.
// Reference: Huovilainen, "Non-Linear Digital Implementation of the
// Moog Ladder Filter" (DAFX 2004)

pub const BLOCK_SIZE: usize = @import("utilities/block.zig").SIZE;

pub const LadderCoeffs = struct {
    g: f64,
    k: f64, // feedback = K_MAX * resonance
    g_comp: f64, // g / (1 + g) — precomputed for ZDF 1-pole
};

/// The feedback at resonance 1. Four stages oscillate from k = 4 on, at
/// the cutoff (each turns the phase by 45° and passes 1/√2 there): above
/// it the filter rings by itself from a resonance of 4 / 4.2 = 0.95, at
/// every cutoff (#529).
pub const K_MAX: f64 = 4.2;

/// Compute ladder coefficients from cutoff frequency, resonance, and sample rate.
/// cutoff: Hz (20..20000), resonance: 0.0..1.0 (1.0 = self-oscillation).
pub fn make_coeffs(cutoff: f32, resonance: f32, sample_rate: f32) LadderCoeffs {
    const fc = @max(20.0, @min(@as(f32, @floatFromInt(@as(u32, @intFromFloat(sample_rate)))) * 0.499, cutoff));
    // Prewarp: bilinear transform frequency mapping
    return coeffs_for(@tan(std.math.pi * @as(f64, fc) / @as(f64, sample_rate)), resonance);
}

/// The coefficients for a prewarped frequency `g` (the SVF's `prewarp`).
pub fn coeffs_for(g: f64, resonance: f32) LadderCoeffs {
    const r = @max(0.0, @min(1.0, resonance));
    return .{
        .g = g,
        .k = K_MAX * @as(f64, r),
        .g_comp = g / (1.0 + g),
    };
}

/// Fast tanh via [3,2] Padé approximant.
/// Max error < 0.05 for |x| <= 3. Beyond 2.33 it goes over ±1, and far out it
/// is x / 6. It is smooth everywhere and is taken as it is: the feedback's
/// was cut off at 4, and that corner folded a sine of 3 (three oscillators
/// at full) at full resonance back at -83 dB.
pub inline fn fast_tanh(x: f64) f64 {
    @setFloatMode(.optimized);
    const x2 = x * x;
    // [3,2] Padé: tanh(x) ≈ x(15 + x²) / (15 + 6x²)
    return x * (15.0 + x2) / (15.0 + 6.0 * x2);
}

/// Process a single sample through the Moog Ladder.
/// tanh saturation in feedback path only (amplitude limiting + analog character).
/// Input/output are f32, internal state is f64 for numerical stability.
pub inline fn process_sample(input: f32, state: *[4]f64, coeffs: LadderCoeffs) f32 {
    @setFloatMode(.optimized);
    const v0: f64 = @floatCast(input);

    // The feedback of this sample, not of the one before (#529): the delay
    // of a sample in the loop detuned the resonance by -55 to -386 cents and
    // let it ring too early at a high cutoff. A stage gives y = G x + (1-G) s,
    // so the fourth gives y4 = G^4 u + S, S from the states; with the input
    // u = x - tanh(k y4) that is solved for y4: exactly where tanh is the
    // identity, and from there by one step of Newton's method.
    const big_g = coeffs.g_comp;
    const g2 = big_g * big_g;
    const g4 = g2 * g2;
    const keep = 1.0 - big_g;
    const from_states = keep * (big_g * g2 * state[0] + g2 * state[1] + big_g * state[2] + state[3]);
    const open_loop = g4 * v0 + from_states;
    var y4 = open_loop / (1.0 + coeffs.k * g4);
    const z = coeffs.k * y4;
    const z2 = z * z;
    const slope_den = 15.0 + 6.0 * z2;
    const slope = (225.0 - 45.0 * z2 + 6.0 * z2 * z2) / (slope_den * slope_den);
    y4 -= (y4 + g4 * fast_tanh(z) - open_loop) / (1.0 + g4 * coeffs.k * slope);
    const fb = fast_tanh(coeffs.k * y4);
    var x = v0 - fb;

    // 4 cascaded 1-pole ZDF lowpass stages (linear)
    inline for (0..4) |i| {
        const s = state[i];
        const v = coeffs.g_comp * (x - s);
        x = v + s;
        state[i] = x + v; // trapezoidal state update
    }

    // Dynamic bass compensation: depends on BOTH resonance AND cutoff.
    // At low cutoff + high reso, the 24dB slope removes more fundamental energy.
    // k=4*reso → reso_factor = k/4 (0..1)
    // g is frequency-dependent (tan of normalized cutoff) → low g = low cutoff
    // Compensation ramps up with resonance AND ramps up more at low cutoff.
    const reso_factor = coeffs.k * 0.25; // 0..1
    const cutoff_factor = 1.0 / (1.0 + coeffs.g * 0.5); // high at low fc, low at high fc
    // Bass compensation ramps down at extreme reso to prevent clipping at reso=1.0+high cutoff.
    const extreme_reso_atten = if (reso_factor > 0.8) 1.0 - (reso_factor - 0.8) * 2.5 else 1.0;
    const comp = 1.0 + reso_factor * (0.25 + 0.40 * cutoff_factor) * @max(0.3, extreme_reso_atten);
    // Nothing limits what leaves. The feedback's curve is x / 6, which keeps
    // the loop far from ringing, and at most 0.66 more: the output is bounded
    // by the input alone while the cutoff is held (the test below), and a voice has
    // room for it. A corner stood here, a slope of 0.1 from 0.95 on: one
    // sine at full level went into it and left with partials at -43 dB that
    // fell so slowly that the 57th folded back at -103 dBFS.
    return @floatCast(x * comp);
}

/// fast_tanh on every lane.
inline fn fast_tanh_v(comptime n: usize, x: @Vector(n, f64)) @Vector(n, f64) {
    @setFloatMode(.optimized);
    const x2 = x * x;
    return x * (@as(@Vector(n, f64), @splat(15.0)) + x2) / (@as(@Vector(n, f64), @splat(15.0)) + @as(@Vector(n, f64), @splat(6.0)) * x2);
}

/// The coefficients of `n` ladders, one a lane.
pub fn LaneCoeffs(comptime n: usize) type {
    return struct {
        const Self = @This();

        g: @Vector(n, f64),
        k: @Vector(n, f64),
        g_comp: @Vector(n, f64),

        /// The same for every lane.
        pub inline fn splat(c: LadderCoeffs) Self {
            return .{ .g = @splat(c.g), .k = @splat(c.k), .g_comp = @splat(c.g_comp) };
        }

        pub inline fn of(each: [n]LadderCoeffs) Self {
            var g: [n]f64 = undefined;
            var k: [n]f64 = undefined;
            var g_comp: [n]f64 = undefined;
            inline for (0..n) |l| {
                g[l] = each[l].g;
                k[l] = each[l].k;
                g_comp[l] = each[l].g_comp;
            }
            return .{ .g = g, .k = k, .g_comp = g_comp };
        }
    };
}

/// `n` independent ladders in the lanes of a vector: the left and the right
/// of a voice, the ladders of several voices. A ladder is
/// bound to its chain from sample to sample (a division, the Pade tanh and
/// four stages one after another); two chains side by side fill the time
/// one waits. Each lane is process_sample's expressions in its order. The
/// compiler may fuse a product and a sum differently than there: the lanes
/// agree with it within a few ulp of f64 in the state, not bit for bit (test
/// below).
pub inline fn process_lanes(comptime n: usize, input: @Vector(n, f32), state: *[4]@Vector(n, f64), c: LaneCoeffs(n)) @Vector(n, f32) {
    @setFloatMode(.optimized);
    const V = @Vector(n, f64);
    const one: V = @splat(1.0);
    const v0: V = @floatCast(input);
    const big_g = c.g_comp;
    const g2 = big_g * big_g;
    const g4 = g2 * g2;
    const keep = one - big_g;
    const from_states = keep * (big_g * g2 * state[0] + g2 * state[1] + big_g * state[2] + state[3]);
    const open_loop = g4 * v0 + from_states;
    var y4 = open_loop / (one + c.k * g4);
    const z = c.k * y4;
    const z2 = z * z;
    const slope_den = @as(V, @splat(15.0)) + @as(V, @splat(6.0)) * z2;
    const slope = (@as(V, @splat(225.0)) - @as(V, @splat(45.0)) * z2 + @as(V, @splat(6.0)) * z2 * z2) / (slope_den * slope_den);
    y4 -= (y4 + g4 * fast_tanh_v(n, z) - open_loop) / (one + g4 * c.k * slope);
    const fb = fast_tanh_v(n, c.k * y4);
    var x = v0 - fb;
    inline for (0..4) |i| {
        const s = state[i];
        const v = c.g_comp * (x - s);
        x = v + s;
        state[i] = x + v;
    }
    // The bass compensation of process_sample.
    const reso_factor = c.k * @as(V, @splat(0.25));
    const cutoff_factor = one / (one + c.g * @as(V, @splat(0.5)));
    const atten = @select(f64, reso_factor > @as(V, @splat(0.8)), one - (reso_factor - @as(V, @splat(0.8))) * @as(V, @splat(2.5)), one);
    const comp = one + reso_factor * (@as(V, @splat(0.25)) + @as(V, @splat(0.40)) * cutoff_factor) * @max(@as(V, @splat(0.3)), atten);
    return @floatCast(x * comp);
}

/// The chains of `n` ladders while a block runs, in the lanes of a vector:
/// taken from the channels' filter states and given back after. What a step
/// keeps from sample to sample lives here alone, so that a step at twice
/// the rate (two steps a sample) or one with more state in each lane
/// (antiderivative antialiasing) changes this type and not the voice loop.
pub fn Lanes(comptime n: usize) type {
    return struct {
        const Self = @This();

        z: [4]@Vector(n, f64),

        pub inline fn load(states: [n]*const [16]f64) Self {
            var self: Self = undefined;
            inline for (0..4) |k| {
                var lane: [n]f64 = undefined;
                inline for (0..n) |l| lane[l] = states[l][k];
                self.z[k] = lane;
            }
            return self;
        }

        pub inline fn step(self: *Self, input: @Vector(n, f32), coeffs: LaneCoeffs(n)) @Vector(n, f32) {
            return process_lanes(n, input, &self.z, coeffs);
        }

        pub inline fn store(self: *const Self, states: [n]*[16]f64) void {
            inline for (0..4) |k| {
                const lane: [n]f64 = self.z[k];
                inline for (0..n) |l| states[l][k] = lane[l];
            }
        }
    };
}

/// Process with tanh saturation per stage (heavier analog character, for benchmarking).
pub inline fn process_sample_saturated(input: f32, state: *[4]f64, coeffs: LadderCoeffs) f32 {
    @setFloatMode(.optimized);
    const v0: f64 = @floatCast(input);

    const fb_in = @min(4.0, @max(-4.0, state[3] * coeffs.k));
    const fb = fast_tanh(fb_in);
    var x = v0 - fb;

    inline for (0..4) |i| {
        const s = state[i];
        const v = coeffs.g_comp * (fast_tanh(x) - s);
        x = v + s;
        state[i] = x + v;
    }

    return @floatCast(x);
}

/// Process without any tanh (fully linear, for benchmarking).
pub inline fn process_sample_linear(input: f32, state: *[4]f64, coeffs: LadderCoeffs) f32 {
    @setFloatMode(.optimized);
    const v0: f64 = @floatCast(input);

    const fb = state[3] * coeffs.k;
    var x = v0 - fb;

    inline for (0..4) |i| {
        const s = state[i];
        const v = coeffs.g_comp * (x - s);
        x = v + s;
        state[i] = x + v;
    }

    return @floatCast(x);
}

/// Process a block of 128 samples through the Moog Ladder.
pub fn process_block(
    in: *const [BLOCK_SIZE]f32,
    out: *[BLOCK_SIZE]f32,
    state: *[4]f64,
    coeffs: LadderCoeffs,
) void {
    @setFloatMode(.optimized);
    for (in, out) |sample_in, *sample_out| {
        sample_out.* = process_sample(sample_in, state, coeffs);
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "ladder self-oscillation" {
    // AC-1: resonance=1.0 → output not 0 after 44100 samples
    const coeffs = make_coeffs(1000.0, 1.0, 44100.0);
    var state = [_]f64{0} ** 4;

    // Feed impulse to start oscillation
    _ = process_sample(1.0, &state, coeffs);

    // Let it ring with zero input
    for (0..44100) |_| {
        _ = process_sample(0.0, &state, coeffs);
    }

    // Must still be oscillating — measure peak over last 100 samples
    var max_amp: f32 = 0;
    for (0..100) |_| {
        const out = process_sample(0.0, &state, coeffs);
        if (@abs(out) > max_amp) max_amp = @abs(out);
    }
    try std.testing.expect(max_amp > 1e-6);
}

/// The frequency a ringing ladder rings at, from its zero crossings over
/// `seconds` after a second of settling, in cents from `fc`.
fn ringing_cents(fc: f32, resonance: f32, sr: f32) ?f64 {
    const coeffs = make_coeffs(fc, resonance, sr);
    var state = [_]f64{0} ** 4;
    _ = process_sample(1.0, &state, coeffs);
    const settle: usize = @intFromFloat(sr);
    for (0..settle) |_| _ = process_sample(0.0, &state, coeffs);
    const span: usize = @intFromFloat(sr / 2.0);
    var crossings: usize = 0;
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var prev = process_sample(0.0, &state, coeffs);
    var peak: f32 = 0.0;
    for (1..span) |n| {
        const now = process_sample(0.0, &state, coeffs);
        peak = @max(peak, @abs(now));
        if (prev < 0.0 and now >= 0.0) {
            // Where between the two samples it crossed.
            const at = @as(f64, @floatFromInt(n - 1)) + @as(f64, prev / (prev - now));
            if (first == null) first = at else crossings += 1;
            last = at;
        }
        prev = now;
    }
    if (peak < 1e-4 or crossings == 0) return null;
    const freq = @as(f64, @floatFromInt(crossings)) * sr / (last - first.?);
    return 1200.0 * std.math.log2(freq / fc);
}

test "ladder: it rings at its cutoff, to a few cents (#529)" {
    // With the feedback a sample late it rang 55 to 386 cents flat.
    for ([_]f32{ 500.0, 2000.0, 8000.0 }) |fc| {
        const cents = ringing_cents(fc, 1.0, 48000.0) orelse return error.NotRinging;
        std.debug.print("\n[#529] ladder at r = 1, cutoff {d} Hz: rings {d:.2} cents from it\n", .{ fc, cents });
        try std.testing.expect(@abs(cents) < 5.0);
    }
}

test "ladder: it begins to ring by itself at the same resonance at every cutoff (#529)" {
    for ([_]f32{ 200.0, 2000.0, 8000.0 }) |fc| {
        try std.testing.expect(ringing_cents(fc, 0.93, 48000.0) == null);
        try std.testing.expect(ringing_cents(fc, 0.97, 48000.0) != null);
    }
}

test "ladder no runaway" {
    // AC-2: output stays < 10.0 at resonance=1.0 after 44100 samples
    const coeffs = make_coeffs(1000.0, 1.0, 44100.0);
    var state = [_]f64{0} ** 4;

    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0; // saw
        const output = process_sample(input, &state, coeffs);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(@abs(output) < 10.0);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "ladder 24dB slope" {
    // AC-3: signal at 2x cutoff is >12dB quieter than at cutoff
    const fc: f32 = 1000.0;
    const sr: f32 = 44100.0;
    const coeffs = make_coeffs(fc, 0.0, sr); // no resonance for clean slope

    // Measure amplitude at cutoff frequency
    const amp_at_fc = blk: {
        var state = [_]f64{0} ** 4;
        var phase: f32 = 0.0;
        const inc: f32 = fc / sr;
        const amp: f32 = 0.001; // small signal for linear regime
        // Warmup
        for (0..4410) |_| {
            const input = amp * @sin(2.0 * std.math.pi * phase);
            _ = process_sample(input, &state, coeffs);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        // Measure
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const input = amp * @sin(2.0 * std.math.pi * phase);
            const output = process_sample(input, &state, coeffs);
            if (@abs(output) > max_out) max_out = @abs(output);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    // Measure amplitude at 2x cutoff frequency
    const amp_at_2fc = blk: {
        var state = [_]f64{0} ** 4;
        var phase: f32 = 0.0;
        const inc: f32 = (2.0 * fc) / sr;
        const amp: f32 = 0.001;
        for (0..4410) |_| {
            const input = amp * @sin(2.0 * std.math.pi * phase);
            _ = process_sample(input, &state, coeffs);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const input = amp * @sin(2.0 * std.math.pi * phase);
            const output = process_sample(input, &state, coeffs);
            if (@abs(output) > max_out) max_out = @abs(output);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    // Ratio in dB
    try std.testing.expect(amp_at_fc > 0);
    try std.testing.expect(amp_at_2fc > 0);
    const ratio_db: f32 = 20.0 * @log10(amp_at_fc / amp_at_2fc);
    try std.testing.expect(ratio_db > 12.0);
}

test "ladder block equals sample loop" {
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
    var state_s = [_]f64{0} ** 4;
    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = process_sample(s, &state_s, coeffs);
    }

    // Process via block
    var state_b = [_]f64{0} ** 4;
    var out_block: [BLOCK_SIZE]f32 = undefined;
    process_block(&input, &out_block, &state_b, coeffs);

    // The same (to rounding)
    for (out_sample, out_block) |s, b| {
        // The same arithmetic; with the optimized float mode the compiler may order
        // it differently in the two paths (the last bit differed in the CI).
        try std.testing.expectApproxEqAbs(s, b, 1e-6);
    }
    for (state_s, state_b) |s, b| {
        try std.testing.expectApproxEqAbs(s, b, 1e-12);
    }
}

test "ladder all outputs finite" {
    const test_cases = [_]struct { cutoff: f32, reso: f32 }{
        .{ .cutoff = 20.0, .reso = 0.0 },
        .{ .cutoff = 20.0, .reso = 0.99 },
        .{ .cutoff = 1000.0, .reso = 0.5 },
        .{ .cutoff = 10000.0, .reso = 0.0 },
        .{ .cutoff = 20000.0, .reso = 1.0 },
    };

    for (test_cases) |tc| {
        const coeffs = make_coeffs(tc.cutoff, tc.reso, 44100.0);
        var state = [_]f64{0} ** 4;
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            const input = 2.0 * phase - 1.0;
            const output = process_sample(input, &state, coeffs);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "coeffs are valid for extreme parameters" {
    const c1 = make_coeffs(20.0, 0.0, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c1.g))));
    try std.testing.expect(!std.math.isInf(@as(f32, @floatCast(c1.g))));

    const c2 = make_coeffs(20000.0, 1.0, 44100.0);
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c2.g))));

    const c3 = make_coeffs(30000.0, 0.5, 44100.0); // > Nyquist (clamped)
    try std.testing.expect(!std.math.isNan(@as(f32, @floatCast(c3.g))));
}

test "fast_tanh accuracy" {
    // Verify [3,2] Padé approximation accuracy
    // Max error ~1% — sufficient for audio saturation (analog character, not precision)
    const test_vals = [_]f64{ 0.0, 0.1, 0.5, 1.0, -1.0 };
    for (test_vals) |x| {
        const approx = fast_tanh(x);
        const exact = std.math.tanh(x);
        const err = @abs(approx - exact);
        try std.testing.expect(err < 0.005); // [3,2] Padé: < 0.5% error for |x| <= 1
    }
    // Larger values: error up to ~3% (Padé [3,2] diverges past |x|~2.5)
    const large_vals = [_]f64{ 2.0, -2.5 };
    for (large_vals) |x| {
        const approx = fast_tanh(x);
        const exact = std.math.tanh(x);
        const err = @abs(approx - exact);
        try std.testing.expect(err < 0.03); // ~1-3% error acceptable for audio
    }
    // [3,2] Padé exceeds ±1 for |x| > 2.33 — this is by design:
    // stronger feedback provides extra damping in the filter loop.
    // Key property: function is monotonically increasing and odd.
    try std.testing.expect(fast_tanh(0.5) < fast_tanh(1.0));
    try std.testing.expect(fast_tanh(1.0) < fast_tanh(2.0));
    try std.testing.expect(fast_tanh(-1.0) > fast_tanh(-2.0));
    // Odd symmetry
    try std.testing.expectApproxEqAbs(fast_tanh(1.0), -fast_tanh(-1.0), 1e-10);
    try std.testing.expectApproxEqAbs(fast_tanh(3.0), -fast_tanh(-3.0), 1e-10);
}

/// The step solved exactly: y + G^4 tanh(k y) = open_loop by bisection (the
/// left side rises everywhere: the slope of the Padé tanh has no zero),
/// then the stages from that feedback. Returns the fourth stage's output.
fn exact_stages(v0: f64, state: *[4]f64, coeffs: LadderCoeffs) f64 {
    const big_g = coeffs.g_comp;
    const g2 = big_g * big_g;
    const g4 = g2 * g2;
    const from_states = (1.0 - big_g) * (big_g * g2 * state[0] + g2 * state[1] + big_g * state[2] + state[3]);
    const open_loop = g4 * v0 + from_states;
    // The feedback takes from what the open loop gives, never all of it.
    var lo = @min(open_loop, 0.0);
    var hi = @max(open_loop, 0.0);
    for (0..200) |_| {
        const mid = 0.5 * (lo + hi);
        const fb = fast_tanh(coeffs.k * mid);
        if (mid + g4 * fb - open_loop < 0.0) lo = mid else hi = mid;
    }
    var x = v0 - fast_tanh(coeffs.k * 0.5 * (lo + hi));
    inline for (0..4) |i| {
        const s = state[i];
        const v = coeffs.g_comp * (x - s);
        x = v + s;
        state[i] = x + v;
    }
    return x;
}

test "ladder: one step of Newton's method and the tanh taken again lie within 1e-3 of the exact loop at any cutoff, resonance and level (#538 B14)" {
    // From the same states each sample (those of the exact solution), the
    // output of process_sample before its bass compensation against
    // the exact one. A variant that linearized the feedback where the step
    // solved for it lay up to 5.3e-3 off, and putting the step's three
    // divisions into one was no faster on the appliance (4410 -> 4460 ns a
    // block; the cost is the chain from sample to sample, 1312 ns linear).
    const sr: f32 = 48000.0;
    var worst: f64 = 0.0;
    var at: [3]f64 = .{ 0, 0, 0 };
    for ([_]f32{ 60.0, 500.0, 2000.0, 8000.0, 16000.0 }) |fc| {
        for ([_]f32{ 0.0, 0.5, 0.9, 1.0 }) |reso| {
            // Beyond the 4 where the feedback was cut off, too.
            for ([_]f64{ 0.05, 0.5, 2.0, 4.0, 8.0 }) |amp| {
                const coeffs = make_coeffs(fc, reso, sr);
                const reso_factor = coeffs.k * 0.25;
                const cutoff_factor = 1.0 / (1.0 + coeffs.g * 0.5);
                const extreme = if (reso_factor > 0.8) 1.0 - (reso_factor - 0.8) * 2.5 else 1.0;
                const comp = 1.0 + reso_factor * (0.25 + 0.40 * cutoff_factor) * @max(0.3, extreme);
                var state = [_]f64{0} ** 4;
                for (0..4800) |n| {
                    const t = @as(f64, @floatFromInt(n)) / sr;
                    const v0: f32 = @floatCast(amp * (@sin(2.0 * std.math.pi * 110.0 * t) + 0.5 * @sin(2.0 * std.math.pi * 1700.0 * t)));
                    var copy = state;
                    const out = process_sample(v0, &copy, coeffs);
                    const exact = exact_stages(v0, &state, coeffs);
                    const e = @abs(@as(f64, out) / comp - exact) / @max(1e-3, @abs(exact));
                    if (e > worst) {
                        worst = e;
                        at = .{ fc, reso, amp };
                    }
                }
            }
        }
    }
    std.debug.print("\n[#538 B14] ladder: largest error against the exact loop {e} (at {d} Hz, resonance {d}, level {d})\n", .{ worst, at[0], at[1], at[2] });
    try std.testing.expect(worst < 1e-3);
}

test "ladder: the left and the right in the lanes of a vector are the ladder of each, within 1 ulp of f32 out and 1e-12 of the f64 state, after a second at resonance 0.95" {
    // The criterion, set before the first run: the f32 output within 1 ulp, the
    // f64 state within 1e-12 relative after 48000 samples at a high
    // resonance, and not growing: in a stable loop the rounding error stays
    // bounded, so the worst of the last quarter is no more than the worst of
    // the first three plus 1e-15 absolute.
    // Why 1e-12: a fused multiply-add rounds once where the scalar rounds
    // twice, a difference of 2^-53 = 1.1e-16 a step; the ladder's loop is
    // stable below self-oscillation (k < 4, resonance 0.95 is k = 3.99), so
    // such differences decay instead of adding up. 1e-12 is 1e4 steps' worth
    // of them: a lane error (the other lane's state, a missed Newton step)
    // is of the order of the signal, not of 1e-12.
    const rate: f32 = 48_000.0;
    var state_a: [4]f64 = .{0.0} ** 4;
    var state_b: [4]f64 = .{0.0} ** 4;
    var lanes: [4]@Vector(2, f64) = .{@as(@Vector(2, f64), @splat(0.0))} ** 4;
    var worst_ulp: u32 = 0;
    var worst_state: [4]f64 = .{ 0.0, 0.0, 0.0, 0.0 };
    var peak: f32 = 0.0;
    var feedback: f64 = 0.0;
    var prng = std.Random.DefaultPrng.init(0x530_0B22);
    const rnd = prng.random();
    for (0..48_000) |i| {
        // A sweep of the cutoff (coefficients each sample), saws apart on
        // the two sides plus noise, as loud as three oscillators at full: the
        // feedback goes over 4, far into the part of its curve that is x / 6.
        const t: f32 = @as(f32, @floatFromInt(i)) / rate;
        const cutoff = 200.0 * std.math.pow(f32, 40.0, 0.5 + 0.5 * @sin(t * 3.0));
        const c = make_coeffs(cutoff, 0.95, rate);
        const saw_a = 2.0 * (@mod(t * 110.0, 1.0)) - 1.0;
        const saw_b = 2.0 * (@mod(t * 164.81, 1.0)) - 1.0;
        const in_a: f32 = 3.0 * saw_a + 0.2 * (rnd.float(f32) - 0.5);
        const in_b: f32 = 3.0 * saw_b + 0.2 * (rnd.float(f32) - 0.5);
        const a = process_sample(in_a, &state_a, c);
        const b = process_sample(in_b, &state_b, c);
        feedback = @max(feedback, @abs(c.k * state_a[3]));
        const v = process_lanes(2, .{ in_a, in_b }, &lanes, LaneCoeffs(2).splat(c));
        inline for (.{ a, b }, 0..) |want, l| {
            const got = v[l];
            const ua: i64 = @as(i32, @bitCast(want));
            const ug: i64 = @as(i32, @bitCast(got));
            worst_ulp = @max(worst_ulp, @as(u32, @intCast(@abs(ua - ug))));
            peak = @max(peak, @abs(want));
        }
        const quarter: usize = i / 12_000;
        for (0..4) |k| {
            inline for (.{ state_a[k], state_b[k] }, 0..) |want, l| {
                const d = @abs(lanes[k][l] - want) / @max(1e-3, @abs(want));
                worst_state[quarter] = @max(worst_state[quarter], d);
            }
        }
    }
    const first_three = @max(worst_state[0], @max(worst_state[1], worst_state[2]));
    const ratio = if (first_three > 0.0) worst_state[3] / first_three else 0.0;
    std.debug.print("\n  [ladder] lanes: out worst {d} ulp, state worst rel x1e12 per quarter {d:.6} {d:.6} {d:.6} {d:.6}, last/first three {d:.6}, peak {d:.4}, feedback up to {d:.2}\n", .{ worst_ulp, worst_state[0] * 1e12, worst_state[1] * 1e12, worst_state[2] * 1e12, worst_state[3] * 1e12, ratio, peak, feedback });
    try std.testing.expect(worst_ulp <= 1);
    for (worst_state) |w| try std.testing.expect(w <= 1e-12);
    // Not growing: the last quarter no worse than the first three, plus 1e-15.
    try std.testing.expect(worst_state[3] <= first_three + 1e-15);
    try std.testing.expect(peak > 0.95);
    try std.testing.expect(feedback > 4.5);
}

test "ladder: four ladders with coefficients of their own in the lanes of a vector are each the ladder of its channel" {
    // As the test of the left and the right, four channels, each at a cutoff
    // and a resonance of its own (under and above 0.8, where the bass
    // compensation bends): within 1 ulp of f32 out and 1e-12 of the state.
    const rate: f32 = 48_000.0;
    const resonances = [4]f32{ 0.0, 0.5, 0.85, 0.95 };
    var alone: [4][4]f64 = .{.{0.0} ** 4} ** 4;
    var lanes: [4]@Vector(4, f64) = .{@as(@Vector(4, f64), @splat(0.0))} ** 4;
    var worst_ulp: u32 = 0;
    var worst_state: f64 = 0.0;
    var peak: f32 = 0.0;
    for (0..48_000) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / rate;
        var each: [4]LadderCoeffs = undefined;
        var in: [4]f32 = undefined;
        var want: [4]f32 = undefined;
        for (0..4) |l| {
            const f: f32 = @floatFromInt(l);
            each[l] = make_coeffs(300.0 * std.math.pow(f32, 30.0, 0.5 + 0.5 * @sin(t * (2.0 + f) + f)), resonances[l], rate);
            in[l] = 3.0 * (2.0 * @mod(t * (97.0 + 61.0 * f), 1.0) - 1.0);
            want[l] = process_sample(in[l], &alone[l], each[l]);
        }
        const got: [4]f32 = process_lanes(4, in, &lanes, LaneCoeffs(4).of(each));
        for (0..4) |l| {
            const a: i64 = @as(i32, @bitCast(want[l]));
            const b: i64 = @as(i32, @bitCast(got[l]));
            worst_ulp = @max(worst_ulp, @as(u32, @intCast(@abs(a - b))));
            peak = @max(peak, @abs(want[l]));
            for (0..4) |k| worst_state = @max(worst_state, @abs(lanes[k][l] - alone[l][k]) / @max(1e-3, @abs(alone[l][k])));
        }
    }
    std.debug.print("\n  [ladder] four ladders of their own: out worst {d} ulp, state worst rel x1e12 {d:.6}, peak {d:.4}\n", .{ worst_ulp, worst_state * 1e12, peak });
    try std.testing.expect(worst_ulp <= 1);
    try std.testing.expect(worst_state <= 1e-12);
    try std.testing.expect(peak > 0.95);
}

test "ladder: from a whisper to far over full level the lanes of a vector are the ladder by itself" {
    // The formula has a part that only loud sound reaches (the feedback's
    // curve bends to x / 6) and one that only a high resonance does (the bass
    // compensation): each level by itself, at four resonances at once. Same
    // limits as above: 1 ulp of f32 out, 1e-12 of the state. The ladder at
    // resonance 1 is held to 1e-12 of its loudest state so far: a lane that
    // sings by itself does not forget a rounding, its phase stays off by it,
    // and near a zero any difference is large against the state.
    const rate: f32 = 44_100.0;
    const resonances = [4]f32{ 0.0, 0.5, 0.85, 1.0 };
    const levels = [_]f32{ 1.0e-4, 0.01, 0.1, 0.3, 1.0, 2.0, 4.0, 8.0 };
    var each: [4]LadderCoeffs = undefined;
    for (&each, resonances, [4]f32{ 250.0, 900.0, 2_500.0, 7_000.0 }) |*c, resonance, cutoff| c.* = make_coeffs(cutoff, resonance, rate);
    const coeffs = LaneCoeffs(4).of(each);
    var peaks: [levels.len]f32 = undefined;
    var feedbacks: [levels.len]f64 = undefined;
    for (levels, &peaks, &feedbacks) |level, *peak, *feedback| {
        var alone: [4][4]f64 = .{.{0.0} ** 4} ** 4;
        var lanes: [4]@Vector(4, f64) = .{@as(@Vector(4, f64), @splat(0.0))} ** 4;
        var worst_ulp: u32 = 0;
        var worst_state: f64 = 0.0;
        var loudest: f64 = level;
        peak.* = 0.0;
        feedback.* = 0.0;
        for (0..8_820) |i| {
            const t: f32 = @as(f32, @floatFromInt(i)) / rate;
            var in: [4]f32 = undefined;
            for (&in, 0..) |*x, l| x.* = level * (2.0 * @mod(t * (97.0 + 61.0 * @as(f32, @floatFromInt(l))), 1.0) - 1.0);
            const got: [4]f32 = process_lanes(4, in, &lanes, coeffs);
            for (0..4) |l| {
                const want = process_sample(in[l], &alone[l], each[l]);
                const a: i64 = @as(i32, @bitCast(want));
                const b: i64 = @as(i32, @bitCast(got[l]));
                worst_ulp = @max(worst_ulp, @as(u32, @intCast(@min(@abs(a - b), std.math.maxInt(u32)))));
                // The one at resonance 1 sings by itself, however quiet its input.
                if (resonances[l] < 1.0) {
                    peak.* = @max(peak.*, @abs(want));
                    feedback.* = @max(feedback.*, @abs(each[l].k * alone[l][3]));
                }
                const sings = resonances[l] == 1.0;
                if (sings) for (alone[l]) |s| {
                    loudest = @max(loudest, @abs(s));
                };
                for (0..4) |k| {
                    const against = if (sings) loudest else @max(1e-3 * level, @abs(alone[l][k]));
                    worst_state = @max(worst_state, @abs(lanes[k][l] - alone[l][k]) / against);
                }
            }
        }
        std.debug.print("\n  [ladder] lanes at level {d}: out worst {d} ulp, state worst rel x1e12 {d:.6}, peak {d:.4}, feedback up to {d:.2}\n", .{ level, worst_ulp, worst_state * 1e12, peak.*, feedback.* });
        try std.testing.expect(worst_ulp <= 1);
        try std.testing.expect(worst_state <= 1e-12);
    }
    // The levels reach what they are for: the curve from its straight part
    // to far into its x / 6.
    try std.testing.expect(feedbacks[0] < 0.01 and feedbacks[levels.len - 1] > 4.5);
    try std.testing.expect(peaks[0] < 0.01 and peaks[levels.len - 1] > 2.0);
}

/// What the filter with a linear feedback of `k` can make of an input of at
/// most 1: the sum of its impulse response's magnitudes.
fn linear_peak(coeffs: LadderCoeffs, k: f64) f64 {
    const big_g = coeffs.g_comp;
    const g2 = big_g * big_g;
    var state = [_]f64{0} ** 4;
    var sum: f64 = 0.0;
    for (0..60_000) |n| {
        const v0: f64 = if (n == 0) 1.0 else 0.0;
        const from_states = (1.0 - big_g) * (big_g * g2 * state[0] + g2 * state[1] + big_g * state[2] + state[3]);
        var x = v0 - k * (g2 * g2 * v0 + from_states) / (1.0 + k * g2 * g2);
        for (&state) |*s| {
            const v = big_g * (x - s.*);
            x = v + s.*;
            s.* = x + v;
        }
        sum += @abs(x);
    }
    return sum;
}

test "ladder: what leaves is bounded by the input, at any cutoff that is held, any resonance and rate" {
    // The feedback's curve, z (15 + z²) / (15 + 6 z²), is z / 6 and a rest,
    // 12.5 z / (15 + 6 z²), that is nowhere more than at z² = 2.5: 0.6588. So
    // the loop is the linear one with a sixth of the feedback (at most 0.7,
    // where 4 would ring), and the rest goes in with the input.
    const REST = 12.5 * @sqrt(2.5) / 30.0;
    {
        var z: f64 = -50.0;
        while (z < 50.0) : (z += 0.01) try std.testing.expect(@abs(fast_tanh(z) - z / 6.0) <= REST + 1.0e-12);
    }
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    for ([_]f32{ 0.5, 0.9, 1.0 }) |reso| {
        for ([_]f64{ 1.0, 4.0 }) |level| {
            var loudest: f64 = 0.0;
            var alone: f64 = 0.0;
            var nearest: f64 = 0.0;
            var at: [2]f32 = .{ 0, 0 };
            for ([_]f32{ 44_100.0, 48_000.0, 96_000.0, 192_000.0 }) |sr| {
                var fc: f32 = 30.0;
                while (fc < 20_000.0) : (fc *= 1.6) {
                    const coeffs = make_coeffs(fc, reso, sr);
                    // The bass is lifted the most at a reso_factor of 0.8: 1 + 0.8 * 0.65.
                    const bound = 1.52 * linear_peak(coeffs, coeffs.k / 6.0) * (level + REST);
                    var state = [_]f64{0} ** 4;
                    // A square on the cutoff, where the resonance takes it up the most, then noise
                    // that is all edges, then nothing: what it sings by itself.
                    const part: usize = @intFromFloat(0.25 * sr);
                    var phase: f64 = 0.0;
                    for (0..3 * part) |n| {
                        phase += fc / sr;
                        phase -= @floor(phase);
                        const x: f64 = switch (n / part) {
                            0 => if (phase < 0.5) level else -level,
                            1 => if (rng.boolean()) level else -level,
                            else => 0.0,
                        };
                        const y = @abs(@as(f64, process_sample(@floatCast(x), &state, coeffs)));
                        try std.testing.expect(y <= bound);
                        if (y > loudest) {
                            loudest = y;
                            at = .{ fc, sr };
                        }
                        nearest = @max(nearest, y / bound);
                        if (n >= 2 * part + part / 2) alone = @max(alone, y);
                    }
                }
            }
            const corner = if (loudest > 0.95) 0.95 + (loudest - 0.95) * 0.1 else loudest;
            std.debug.print("\n[ladder] resonance {d}, input {d}: at most {d:.3} ({d:.0} Hz at {d:.0}; {d:.3} with the corner that was), {d:.2} of its bound; by itself {d:.3}\n", .{ reso, level, loudest, at[0], at[1], corner, nearest, alone });
        }
    }
}

/// The strongest line of `x` that is no multiple of `bin` (a whole number of
/// cycles in it), against the one at `bin`, in dB; and the third harmonic.
fn beside_db(x: []const f64, bin: usize) [2]f64 {
    const turn = 2.0 * std.math.pi / @as(f64, @floatFromInt(x.len));
    const line = struct {
        fn of(v: []const f64, k: usize, step: f64) f64 {
            var re: f64 = 0.0;
            var im: f64 = 0.0;
            for (v, 0..) |s, n| {
                const w = step * @as(f64, @floatFromInt((k * n) % v.len));
                re += s * @cos(w);
                im += s * @sin(w);
            }
            return @sqrt(re * re + im * im);
        }
    }.of;
    const tone = line(x, bin, turn);
    var worst: f64 = 0.0;
    for (1..x.len / 2) |k| {
        if (k % bin != 0) worst = @max(worst, line(x, k, turn));
    }
    return .{ 20.0 * @log10(@max(worst, 1.0e-15) / tone), 20.0 * @log10(@max(line(x, 3 * bin, turn), 1.0e-15) / tone) };
}

test "ladder: nothing of a sine folds back, at the level of one oscillator and of three" {
    // 19 cycles in 2048 samples, 445 and 409 Hz: no partial folds onto another.
    const LEN = 2048;
    const CYCLES = 19;
    for ([_]f32{ 48_000.0, 44_100.0 }) |rate| {
        for ([_]f32{ 0.0, 0.5, 1.0 }) |reso| {
            for ([_]f64{ 1.0, 3.0 }) |level| {
                const coeffs = make_coeffs(20_000.0, reso, rate);
                var state = [_]f64{0} ** 4;
                var out: [LEN]f64 = undefined;
                for (0..8 * LEN) |n| {
                    const x = level * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt((n * CYCLES) % LEN)) / LEN);
                    out[n % LEN] = process_sample(@floatCast(x), &state, coeffs);
                }
                const found = beside_db(&out, CYCLES);
                std.debug.print("\n[ladder] a sine of {d} at resonance {d}, {d:.0} Hz: folded {d:.1} dB, third harmonic {d:.1} dB\n", .{ level, reso, rate, found[0], found[1] });
                // Without resonance the filter is linear and gives no overtone.
                if (reso == 0.0) try std.testing.expect(found[1] < -130.0);
                // One oscillator: 3 dB under what the filter suite allows beside
                // a tone (-127 dBFS, where it would lift the noise of a very good
                // converter by 0.4 dB). Three at full: under the floor of 16 bits.
                const most: f64 = if (level == 1.0) -130.0 else -100.0;
                try std.testing.expect(found[0] < most);
            }
        }
    }
}
