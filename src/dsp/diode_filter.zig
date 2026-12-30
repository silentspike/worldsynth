const std = @import("std");
const builtin = @import("builtin");
const ladder = @import("ladder.zig");

// ── Diode Ladder Filter (WP-035, rebuilt 2026-11-26) ──────────────────
// The TB-303's diode ladder as it is: four nodes coupled through diode
// pairs, each pulling on both of its neighbours, the capacitor of the top
// node half the others' (Stinchcombe, "Diode ladder filters"). Its
// denominator, normalised, is s^4 + 6.727 s^3 + 14.142 s^2 + 9.514 s + 1:
// poles at -3.24, -2.33, -1.04 and -0.13, a slope that begins early and
// softly, and a loop that rings at k = 17 (a ladder of four equal and
// uncoupled stages rings at 4). Until 2026-11-26 this was the ladder with a
// tanh in each stage: at the drive's rest it stood 1.5 dB from the ladder
// (1-Dispatch), and what set it apart was its distortion.
//
// With unit resistors and the integrators' rate 1 (in units of RC):
//   v1' = T(u) - v1 - (v1 - v2)
//   v2' = (v1 - v2) - (v2 - v3)
//   v3' = (v2 - v3) - (v3 - v4)
//   v4' = 2 (v3 - v4)                     (the half capacitor)
//   u   = x - k v4,  out = v4,  DC gain 1 / (1 + k)
// T is the input's differential pair, tanh(s u) / s: the ladder's own
// nonlinearity. It is taken as its slope tanh(s u) / (s u), so the solve
// stays linear: from the input of the sample before, solved, and solved
// once again from the input that gives. A gain without memory, it scales
// the loop and leaves its phase, and the filter rings on its cutoff at any
// level (to 0.12 cents up to 8 kHz; with the slope of the sample before
// alone it rang up to 15 cents sharp). (With the diode pairs of the coupling saturated instead, the
// voltages across them at the resonance, up to 17 times the output, pulled
// the ringing 33 to 85 cents down: diode_ladder.py.) Trapezoidal
// integrators, solved exactly each sample: the coupled nodes are a
// tridiagonal system, the loop a term in its first row, both taken by
// two Thomas sweeps and one division whose denominator stays above 1. The
// conductances come from the voltages of the sample before (they move
// slowly against the sample rate); the system stays dissipative with any
// of them in (1/6, 1], so it is stable at every setting.
// Model and proofs: tests below and docs/models/diode_ladder.py.

pub const BLOCK_SIZE: usize = @import("utilities/block.zig").SIZE;

/// Where the loop starts to ring: |G| = 1/17 at the phase of -180 degrees.
pub const K_OSC: f64 = 17.0;
/// The feedback at resonance 1: it rings from a resonance of 1 / 1.05,
/// about 0.95, as the ladder (#529).
pub const K_MAX: f64 = K_OSC * 1.05;
/// The frequency (in units of 1/RC) at which the phase of the four nodes
/// is -180 degrees: sqrt(2). The cutoff is put there, so that the filter
/// rings on the cutoff it is set to as the other types do.
const W180: f64 = std.math.sqrt2;
/// The scale s of the input pair's curve: full scale at the input is s
/// times its thermal voltage. The self-oscillation settles where the pair's
/// slope is 17 / 17.85 (Pade: s u = 0.391).
pub const INPUT_SCALE: f64 = 0.5;

pub const DiodeFilter = struct {
    const Self = @This();

    /// The integrators' states.
    z: [4]f64,
    /// The ladder's input of the sample before: the input pair's slope is
    /// taken from it.
    u: f64 = 0.0,
    cutoff: f32,
    resonance: f32,
    sample_rate: f32,
    /// The integrators' gain (the prewarped rate times T/2).
    g: f64,
    k: f64,

    /// Initialize with default settings (1kHz cutoff, no resonance).
    pub fn init(sample_rate: f32) Self {
        var self: Self = .{
            .z = .{0.0} ** 4,
            .cutoff = 1000.0,
            .resonance = 0.0,
            .sample_rate = sample_rate,
            .g = 0.0,
            .k = 0.0,
        };
        self.set_params(1000.0, 0.0);
        return self;
    }

    /// Set cutoff frequency and resonance, recalculate coefficients.
    /// cutoff: Hz (20..Nyquist), resonance: 0.0..1.0 (1.0 = self-oscillation).
    pub fn set_params(self: *Self, cutoff: f32, resonance: f32) void {
        const fc = @max(20.0, @min(self.sample_rate * 0.499, cutoff));
        const r = std.math.clamp(resonance, 0.0, 1.0);
        self.cutoff = fc;
        self.resonance = r;
        // The bilinear transform prewarped at the cutoff: the phase of -180
        // degrees (W180 in the analog's units) falls on the cutoff exactly.
        self.g = @tan(std.math.pi * @as(f64, fc) / @as(f64, self.sample_rate)) / W180;
        self.k = @as(f64, r) * K_MAX;
    }

    /// tanh(x) / x by the [3,2] Pade of tanh: in (1/6, 1], no division by x.
    inline fn pade_ratio(x: f64) f64 {
        const x2 = x * x;
        return (15.0 + x2) / (15.0 + 6.0 * x2);
    }

    /// The nodes after one sample through the ladder, the input pair at the
    /// slope `slope` (the states are not moved).
    inline fn solve(self: *const Self, x: f64, slope: f64) [4]f64 {
        const g = self.g;
        const g4 = 2.0 * g;
        // The rows v_i - g_i n_i(v) = z_i (first row: + g slope x): sub-
        // diagonal a, diagonal b, superdiagonal e.
        const b0 = 1.0 + 2.0 * g;
        const e0 = -g;
        const a1 = -g;
        const b1 = 1.0 + 2.0 * g;
        const e1 = -g;
        const a2 = -g;
        const b2 = 1.0 + 2.0 * g;
        const e2 = -g;
        const a3 = -g4;
        const b3 = 1.0 + g4;
        // Thomas, forward, for the right side (the states and the input)
        // and for the unit in the first row (where the loop enters).
        const m0 = 1.0 / b0;
        const cp0 = e0 * m0;
        const dy0 = (self.z[0] + g * slope * x) * m0;
        const dw0 = m0;
        const m1 = 1.0 / (b1 - a1 * cp0);
        const cp1 = e1 * m1;
        const dy1 = (self.z[1] - a1 * dy0) * m1;
        const dw1 = -a1 * dw0 * m1;
        const m2 = 1.0 / (b2 - a2 * cp1);
        const cp2 = e2 * m2;
        const dy2 = (self.z[2] - a2 * dy1) * m2;
        const dw2 = -a2 * dw1 * m2;
        const m3 = 1.0 / (b3 - a3 * cp2);
        const y3 = (self.z[3] - a3 * dy2) * m3;
        const w3 = -a3 * dw2 * m3;
        // The loop: the first row has + g slope k v4, v = y - w g slope k v4.
        const loop = g * slope * self.k;
        const v3 = y3 / (1.0 + loop * w3);
        const lv = loop * v3;
        // Back: the nodes below the top.
        const v2 = (dy2 - dw2 * lv) - cp2 * v3;
        const v1 = (dy1 - dw1 * lv) - cp1 * v2;
        const v0 = (dy0 - dw0 * lv) - cp0 * v1;
        return .{ v0, v1, v2, v3 };
    }

    /// The step: the states moved to the nodes `v` of input `x`.
    inline fn commit(self: *Self, x: f64, v: [4]f64) f64 {
        inline for (0..4) |i| self.z[i] = 2.0 * v[i] - self.z[i];
        self.u = x - self.k * v[3];
        return v[3];
    }

    /// Process one sample through the diode ladder.
    pub inline fn process_sample(self: *Self, input: f32) f32 {
        @setFloatMode(.optimized);
        // The level lost to the resonance (1 / (1 + k) at DC) is made up in
        // the engine (filter_track.output_gain).
        // The input pair's slope at this sample: from the input the sample
        // before gives, solved, then once again from the input that gives
        // (a slope a sample late pulled the ringing 15 cents sharp at 8 kHz).
        const x: f64 = @floatCast(input);
        const first = self.solve(x, pade_ratio(INPUT_SCALE * self.u));
        const v = self.solve(x, pade_ratio(INPUT_SCALE * (x - self.k * first[3])));
        return @floatCast(self.commit(x, v));
    }

    /// Process one sample with every diode pair at its small-signal
    /// conductance (fully linear: the transfer function above).
    pub inline fn process_sample_linear(self: *Self, input: f32) f32 {
        @setFloatMode(.optimized);
        const x: f64 = @floatCast(input);
        return @floatCast(self.commit(x, self.solve(x, 1.0)));
    }

    /// Process a block of BLOCK_SIZE samples.
    pub fn process_block(self: *Self, in_buf: *const [BLOCK_SIZE]f32, out_buf: *[BLOCK_SIZE]f32) void {
        for (in_buf, out_buf) |sample_in, *sample_out| {
            sample_out.* = self.process_sample(sample_in);
        }
    }

    /// Reset all filter state to zero.
    pub fn reset(self: *Self) void {
        self.z = .{0.0} ** 4;
        self.u = 0.0;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: self-oscillation at high resonance" {
    var diode = DiodeFilter.init(44100.0);
    // At the top of the range (#529: k = 4.2 there, it rings from k = 4).
    diode.set_params(1000.0, 1.0);

    // Feed impulse to start oscillation
    _ = diode.process_sample(1.0);

    // Let it ring with zero input
    for (0..44100) |_| {
        _ = diode.process_sample(0.0);
    }

    // Measure peak over last 200 samples — must still be oscillating
    var max_amp: f32 = 0;
    for (0..200) |_| {
        const out = diode.process_sample(0.0);
        if (@abs(out) > max_amp) max_amp = @abs(out);
    }
    // Self-oscillation: output must have measurable amplitude
    try std.testing.expect(max_amp > 1e-6);
}

test "AC-2: no runaway at resonance=0.99" {
    var diode = DiodeFilter.init(44100.0);
    diode.set_params(1000.0, 0.99);

    var phase: f32 = 0.0;
    for (0..44100) |_| {
        const input = 2.0 * phase - 1.0; // saw wave
        const output = diode.process_sample(input);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        try std.testing.expect(@abs(output) < 10.0);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "AC-N1: f64 integrators" {
    // Compile-time verification: z field must be [4]f64.
    // If this compiles, the type is correct.
    const diode = DiodeFilter.init(44100.0);
    const z_val: f64 = diode.z[0]; // would fail to compile if z were f32
    try std.testing.expectEqual(@as(f64, 0.0), z_val);
}

test "AC-N2: no heap allocation in API" {
    // DiodeFilter.init takes only sample_rate.
    // If this compiles, the filter API does not require heap setup.
    const diode = DiodeFilter.init(44100.0);
    try std.testing.expect(diode.sample_rate == 44100.0);
}

test "24dB/oct LP slope" {
    const fc: f32 = 1000.0;
    const sr: f32 = 44100.0;

    // Measure amplitude at cutoff vs 2x cutoff (low resonance for clean slope)
    const amp_at_fc = blk: {
        var diode = DiodeFilter.init(sr);
        diode.set_params(fc, 0.0);
        var phase: f32 = 0.0;
        const inc: f32 = fc / sr;
        const amp: f32 = 0.001; // small signal for linear regime
        for (0..4410) |_| {
            _ = diode.process_sample(amp * @sin(2.0 * std.math.pi * phase));
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const output = diode.process_sample(amp * @sin(2.0 * std.math.pi * phase));
            if (@abs(output) > max_out) max_out = @abs(output);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    const amp_at_2fc = blk: {
        var diode = DiodeFilter.init(sr);
        diode.set_params(fc, 0.0);
        var phase: f32 = 0.0;
        const inc: f32 = (2.0 * fc) / sr;
        const amp: f32 = 0.001;
        for (0..4410) |_| {
            _ = diode.process_sample(amp * @sin(2.0 * std.math.pi * phase));
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        var max_out: f32 = 0;
        for (0..4410) |_| {
            const output = diode.process_sample(amp * @sin(2.0 * std.math.pi * phase));
            if (@abs(output) > max_out) max_out = @abs(output);
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
        break :blk max_out;
    };

    // 4-pole = 24dB/oct → at 1 octave above cutoff, expect >12dB attenuation
    try std.testing.expect(amp_at_fc > 0);
    try std.testing.expect(amp_at_2fc > 0);
    const ratio_db: f32 = 20.0 * @log10(amp_at_fc / amp_at_2fc);
    try std.testing.expect(ratio_db > 12.0);
}

test "process_block matches sample loop" {
    var diode_block = DiodeFilter.init(44100.0);
    var diode_sample = DiodeFilter.init(44100.0);
    diode_block.set_params(1000.0, 0.5);
    diode_sample.set_params(1000.0, 0.5);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    var out_block: [BLOCK_SIZE]f32 = undefined;
    diode_block.process_block(&input, &out_block);

    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = diode_sample.process_sample(s);
    }

    for (out_block, out_sample) |b, s| {
        try std.testing.expectEqual(b, s);
    }
}

test "all outputs finite across parameter range" {
    const test_cases = [_]struct { cutoff: f32, reso: f32 }{
        .{ .cutoff = 20.0, .reso = 0.0 },
        .{ .cutoff = 20.0, .reso = 0.99 },
        .{ .cutoff = 1000.0, .reso = 0.5 },
        .{ .cutoff = 10000.0, .reso = 0.0 },
        .{ .cutoff = 20000.0, .reso = 1.0 },
    };

    for (test_cases) |tc| {
        var diode = DiodeFilter.init(44100.0);
        diode.set_params(tc.cutoff, tc.reso);
        var phase: f32 = 0.0;
        for (0..4410) |_| {
            const input = 2.0 * phase - 1.0;
            const output = diode.process_sample(input);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "reset clears state" {
    var diode = DiodeFilter.init(44100.0);
    diode.set_params(1000.0, 0.5);

    for (0..100) |_| _ = diode.process_sample(1.0);

    var has_state = false;
    for (diode.z) |z| if (z != 0.0) {
        has_state = true;
    };
    try std.testing.expect(has_state);

    diode.reset();
    for (diode.z) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
}

test "diode: the input pair's slope is tanh(x)/x by the Pade, in (1/6, 1]" {
    try std.testing.expectEqual(@as(f64, 1.0), DiodeFilter.pade_ratio(0.0));
    var last: f64 = 1.0;
    var d: f64 = 0.01;
    while (d < 100.0) : (d *= 1.5) {
        const c = DiodeFilter.pade_ratio(d);
        try std.testing.expect(c > 1.0 / 6.0 and c <= last);
        try std.testing.expectEqual(c, DiodeFilter.pade_ratio(-d));
        last = c;
    }
    // Where tanh is near its slope the Pade is tanh(x)/x to 0.5 %.
    const x: f64 = 0.5;
    try std.testing.expectApproxEqRel(std.math.tanh(x) / x, DiodeFilter.pade_ratio(x), 5e-3);
}

/// |H| of the linear diode ladder at `hz`: Stinchcombe's denominator (the
/// nodes' characteristic polynomial s^4 + 8 s^3 + 20 s^2 + 16 s + 2 in units
/// of 1/RC, normalised: s^4 + 6.727 s^3 + 14.142 s^2 + 9.514 s + 1), the
/// loop around it, through the bilinear transform prewarped at the cutoff.
fn analytic_db(hz: f64, cutoff: f64, k: f64, rate: f64) f64 {
    const w = std.math.sqrt2 * @tan(std.math.pi * hz / rate) / @tan(std.math.pi * cutoff / rate);
    const C = std.math.Complex(f64);
    const s = C.init(0.0, w);
    var p = C.init(1.0, 0.0);
    for ([_]f64{ 8.0, 20.0, 16.0, 2.0 }) |a| p = p.mul(s).add(C.init(a, 0.0));
    const g = C.init(2.0, 0.0).div(p);
    const h = g.div(C.init(1.0, 0.0).add(g.mul(C.init(k, 0.0))));
    return 20.0 * std.math.log10(h.magnitude());
}

test "diode: linear, it is Stinchcombe's TB-303 ladder to 1e-4 dB, and rings at k = 17 on its cutoff" {
    const rate: f64 = 44100.0;
    const n = 16384;
    for ([_]f64{ 0.0, 8.0, 15.0 }) |k| {
        var diode = DiodeFilter.init(@floatCast(rate));
        diode.set_params(1000.0, 0.0);
        diode.k = k;
        var h: [n]f64 = undefined;
        for (&h, 0..) |*v, i| v.* = diode.process_sample_linear(if (i == 0) 1.0 else 0.0);
        // (Above about -80 dB: below, the f32 output's rounding shows.)
        for ([_]f64{ 50.0, 300.0, 1000.0, 3000.0, 5000.0 }) |hz| {
            var re: f64 = 0.0;
            var im: f64 = 0.0;
            for (h, 0..) |v, i| {
                const ph = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate;
                re += v * @cos(ph);
                im -= v * @sin(ph);
            }
            const got = 20.0 * std.math.log10(@sqrt(re * re + im * im));
            try std.testing.expectApproxEqAbs(analytic_db(hz, 1000.0, k, rate), got, 1e-4);
        }
    }
    // Just under 17 it rings out, just over it rings on (linear, from a tiny impulse).
    for ([_]f64{ 16.9, 17.1 }) |k| {
        var diode = DiodeFilter.init(@floatCast(rate));
        diode.set_params(1000.0, 0.0);
        diode.k = k;
        var early: f64 = 0.0;
        var late: f64 = 0.0;
        for (0..44100) |i| {
            const y = @abs(@as(f64, diode.process_sample_linear(if (i == 0) 1e-3 else 0.0)));
            if (i > 2000 and i < 6000) early = @max(early, y);
            if (i > 40000) late = @max(late, y);
        }
        if (k < 17.0) try std.testing.expect(late < early) else try std.testing.expect(late > early);
    }
}

test "benchmark: diode ladder 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var diode = DiodeFilter.init(44100.0);
    diode.set_params(1000.0, 0.7);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| diode.process_block(&input, &output);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        diode.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    // Debug: ~10000-15000ns, ReleaseFast: ~2000-4000ns
    // Build server variability: seen up to 40000ns under load
    const budget_ns: u64 = 50000;
    std.debug.print("\n[WP-035] diode ladder 4-pole: {}ns/block (budget: {}ns)\n", .{ ns_per_block, budget_ns });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: diode vs moog ladder comparison" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const sr: f32 = 44100.0;

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    // Moog Ladder benchmark
    const moog_coeffs = ladder.make_coeffs(1000.0, 0.7, sr);
    var moog_state = [_]f64{0} ** 4;
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ladder.process_block(&input, &output, &moog_state, moog_coeffs);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var moog_timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ladder.process_block(&input, &output, &moog_state, moog_coeffs);
        std.mem.doNotOptimizeAway(&output);
    }
    const moog_ns = moog_timer.read() / iterations;

    // Diode Ladder benchmark
    var diode = DiodeFilter.init(sr);
    diode.set_params(1000.0, 0.7);
    for (0..warmup) |_| diode.process_block(&input, &output);

    var diode_timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        diode.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const diode_ns = diode_timer.read() / iterations;

    const ratio = @as(f64, @floatFromInt(diode_ns)) / @as(f64, @floatFromInt(moog_ns));
    std.debug.print("[WP-035] diode: {}ns vs moog: {}ns (ratio: {d:.2}x)\n", .{ diode_ns, moog_ns, ratio });
}

test "benchmark: diode tanh overhead" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var diode_tanh = DiodeFilter.init(44100.0);
    var diode_linear = DiodeFilter.init(44100.0);
    diode_tanh.set_params(1000.0, 0.7);
    diode_linear.set_params(1000.0, 0.7);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        diode_tanh.process_block(&input, &output);
        diode_linear.reset();
    }
    for (0..warmup) |_| {
        for (input, &output) |s, *o| o.* = diode_linear.process_sample_linear(s);
        diode_linear.reset();
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;

    // With tanh
    diode_tanh.reset();
    var tanh_timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        diode_tanh.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const tanh_ns = tanh_timer.read() / iterations;

    // Without tanh (linear)
    diode_linear.reset();
    var linear_timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        for (input, &output) |s, *o| o.* = diode_linear.process_sample_linear(s);
        std.mem.doNotOptimizeAway(&output);
    }
    const linear_ns = linear_timer.read() / iterations;

    const overhead_pct = if (linear_ns > 0)
        (@as(f64, @floatFromInt(tanh_ns)) - @as(f64, @floatFromInt(linear_ns))) / @as(f64, @floatFromInt(linear_ns)) * 100.0
    else
        0.0;
    std.debug.print("[WP-035] diode tanh: {}ns, linear: {}ns, overhead: {d:.1}%\n", .{ tanh_ns, linear_ns, overhead_pct });
}

test "diode: rings out below r 0.9 and rings on at r 1, at its cutoff (#529)" {
    const rate: f32 = 48000.0;
    for ([_]f32{ 0.85, 1.0 }) |r| {
        var diode = DiodeFilter.init(rate);
        diode.set_params(1000.0, r);
        _ = diode.process_sample(1.0);
        var peak: f32 = 0;
        var crossings: usize = 0;
        var first: usize = 0;
        var last: usize = 0;
        var previous: f32 = 0;
        for (0..3 * 48000) |n| {
            const out = diode.process_sample(0.0);
            if (n >= 2 * 48000) {
                peak = @max(peak, @abs(out));
                if (previous < 0 and out >= 0) {
                    if (crossings == 0) first = n;
                    last = n;
                    crossings += 1;
                }
            }
            previous = out;
        }
        if (r < 0.9) {
            std.debug.print("\n    [#529] diode at r {d:.2}: peak {e:.2} after 2 s\n", .{ r, peak });
            try std.testing.expect(peak < 1e-4);
        } else {
            const hz = @as(f64, @floatFromInt(crossings - 1)) * rate / @as(f64, @floatFromInt(last - first));
            const cents = 1200.0 * std.math.log2(hz / 1000.0);
            std.debug.print("\n    [#529] diode at r 1: peak {d:.3} after 2 s, ringing at {d:.2} Hz ({d:.1} cents)\n", .{ peak, hz, cents });
            // Its level is set by the input pair (INPUT_SCALE): 0.391 / s of
            // the ladder's input, about 1/17 of that at the output, made up
            // in the engine (filter_track.output_gain).
            try std.testing.expect(peak > 0.03);
            try std.testing.expect(@abs(cents) < 10.0);
        }
    }
}

test "diode: self-oscillating, it rings on its cutoff to a cent from 250 Hz to 8 kHz, at one level" {
    const rate: f32 = 44100.0;
    for ([_]f32{ 250.0, 1000.0, 2000.0, 4000.0, 8000.0 }) |hz| {
        var diode = DiodeFilter.init(rate);
        diode.set_params(hz, 1.0);
        _ = diode.process_sample(0.01);
        var crossings: usize = 0;
        var first: usize = 0;
        var last: usize = 0;
        var previous: f32 = 0;
        var peak: f32 = 0;
        for (0..3 * 44100) |n| {
            const out = diode.process_sample(0.0);
            if (n >= 2 * 44100) {
                peak = @max(peak, @abs(out));
                if (previous < 0 and out >= 0) {
                    if (crossings == 0) first = n;
                    last = n;
                    crossings += 1;
                }
            }
            previous = out;
        }
        const f = @as(f64, @floatFromInt(crossings - 1)) * rate / @as(f64, @floatFromInt(last - first));
        try std.testing.expect(@abs(1200.0 * std.math.log2(f / hz)) < 1.0);
        try std.testing.expect(peak > 0.04 and peak < 0.06);
    }
}
