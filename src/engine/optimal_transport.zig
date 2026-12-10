const std = @import("std");
const builtin = @import("builtin");
const wavetable = @import("../dsp/engines/wavetable.zig");

// ── Optimal Transport Morphing (WP-051) ─────────────────────────────
// A morph between two single-cycle frames that moves their sound instead of
// fading one out and the other in.
//
// What is moved is the power of the partials, along the logarithm of the
// partial number (the axis on which pitch and brightness are heard). The
// monotone coupling of the two distributions is the optimal one for every
// convex cost on a line; it is found in one pass. Each piece of power then
// travels from its partial in the first frame to its partial in the second,
// and its phase turns the short way from the phase it has there to the phase
// it has here. Where a piece lies between two partials it is shared between
// them so that both its power and its place on the axis are kept. The level
// goes in a straight line from that of the first frame to that of the second.
//
// What follows from this and is tested below:
//   - the ends are the two frames,
//   - the level never dips (a crossfade of a sine and a saw loses 9.6 dB on
//     the way, and the fundamental with it),
//   - the centre of the spectrum on the log axis moves in a straight line,
//   - no partial sounds above the higher of the two it travels between,
//   - the frame at t is exactly t of the distance from the first frame and
//     1 - t from the second (Wasserstein distance of the spectra on the log
//     axis): the way is a shortest path at an even pace,
//   - a to b at t is b to a at 1 - t,
//   - a frame and a louder copy of it give the plain crossfade.
//
// None of this runs in the audio thread: a wavetable is filled with the
// frames of the way once (`fill_wavetable`), and the oscillator reads it as
// it reads any table.

pub const FRAME_SIZE: usize = wavetable.FRAME_SIZE;
/// Partials 1 .. HALF - 1 carry sound. The mean of a frame and the partial at
/// half its length are not carried.
pub const HALF: usize = FRAME_SIZE / 2;
/// A coupling of two frames has at most this many pieces.
pub const MAX_PIECES: usize = 2 * (HALF - 1);
/// Frames of the way between two key frames of a wavetable. Read half-way
/// between two of them, the level of the factory frames is off by 0.05 dB at
/// most, a single partial travelling two octaves by 0.4 dB.
pub const STEPS: u32 = 64;

pub const MorphCurve = enum(u3) {
    linear,
    exponential,
    s_curve,
    random_jump,
    pingpong,
    spiral,
};

/// Apply a morph curve to parameter t ∈ [0, 1].
pub fn apply_curve(t: f32, curve: MorphCurve) f32 {
    const tc = std.math.clamp(t, 0.0, 1.0);
    return switch (curve) {
        .linear => tc,
        .exponential => tc * tc,
        .s_curve => tc * tc * (3.0 - 2.0 * tc), // smoothstep
        .random_jump => blk: {
            // Quantize to 8 steps
            break :blk @floor(tc * 8.0) / 8.0;
        },
        .pingpong => 1.0 - @abs(2.0 * tc - 1.0),
        .spiral => tc * 4.0 - @floor(tc * 4.0), // frac(t*4)
    };
}

/// ln k for the partials.
const LOG_K: [HALF]f64 = blk: {
    @setEvalBranchQuota(200_000);
    var table: [HALF]f64 = undefined;
    table[0] = 0.0;
    for (1..HALF) |k| table[k] = @log(@as(f64, @floatFromInt(k)));
    break :blk table;
};

/// A frame as its partials: x[n] = sum over k of re[k] cos(2 pi k n / N) - im[k] sin(2 pi k n / N).
pub const Partials = struct {
    re: [HALF]f32,
    im: [HALF]f32,

    pub const silent: Partials = .{ .re = [_]f32{0.0} ** HALF, .im = [_]f32{0.0} ** HALF };

    /// The partials of a frame.
    pub fn of(frame_in: *const [FRAME_SIZE]f32) Partials {
        var re: [FRAME_SIZE]f32 = frame_in.*;
        var im = [_]f32{0.0} ** FRAME_SIZE;
        // The forward transform of wavetable.zig is sum x[n] e^(+j 2 pi k n / N):
        // a partial c lands as N/2 times its conjugate.
        wavetable.fft(&re, &im, false);
        var out: Partials = silent;
        const scale: f32 = 2.0 / @as(f32, @floatFromInt(FRAME_SIZE));
        for (1..HALF) |k| {
            out.re[k] = scale * re[k];
            out.im[k] = -scale * im[k];
        }
        return out;
    }

    /// A sine series: x[n] = sum over k of amplitudes[k] sin(2 pi k n / N).
    pub fn of_sine_series(amplitudes: *const [HALF]f32) Partials {
        var out: Partials = silent;
        for (1..HALF) |k| out.im[k] = -amplitudes[k];
        return out;
    }

    /// The frame of these partials.
    pub fn frame(self: *const Partials, out: *[FRAME_SIZE]f32) void {
        var im = [_]f32{0.0} ** FRAME_SIZE;
        @memset(out, 0.0);
        const half: f32 = @as(f32, @floatFromInt(FRAME_SIZE)) * 0.5;
        for (1..HALF) |k| {
            out[k] = half * self.re[k];
            im[k] = -half * self.im[k];
            out[FRAME_SIZE - k] = half * self.re[k];
            im[FRAME_SIZE - k] = half * self.im[k];
        }
        wavetable.fft(out, &im, true);
    }

    /// The root of the summed power of the partials: the RMS of the frame times the root of two.
    pub fn level(self: *const Partials) f64 {
        var sum: f64 = 0.0;
        for (1..HALF) |k| sum += power_of(self, k);
        return @sqrt(sum);
    }
};

inline fn power_of(p: *const Partials, k: usize) f64 {
    const re: f64 = p.re[k];
    const im: f64 = p.im[k];
    return re * re + im * im;
}

/// The short way from the phase `alpha` to the phase `beta`.
fn short_arc(alpha: f64, beta: f64) f64 {
    const two_pi = 2.0 * std.math.pi;
    var d = beta - alpha;
    d -= two_pi * @round(d / two_pi);
    if (@abs(@abs(d) - std.math.pi) < 1e-3) {
        // Opposite phases have two ways of the same length. The one through
        // the half-way phase with the positive cosine (on the axis: the
        // positive sine) is taken: a rule that does not know which of the
        // two frames is the first, so a to b stays b to a backwards.
        const mid = alpha + 0.5 * std.math.pi;
        const c = @cos(mid);
        const positive = c > 1e-9 or (@abs(c) <= 1e-9 and @sin(mid) > 0.0);
        d = if (positive) std.math.pi else -std.math.pi;
    }
    return d;
}

/// What `lay_on` did to the second frame.
pub const Alignment = struct { shift: u32, turned_over: bool };

/// Shift `b` along its cycle and, if that lies better, turn it over, so
/// that it lies on `a` as well as it can (the largest correlation of the
/// two). Neither changes how a frame sounds; both decide what happens on the
/// way between two frames: the factory saw stood upside down against the
/// sine, and half-way between them the fundamental was gone.
pub fn lay_on(a: *const Partials, b: *Partials) Alignment {
    // The correlation of a with b delayed by n samples is the frame of the
    // partials a[k] conj(b[k]).
    var product: Partials = Partials.silent;
    for (1..HALF) |k| {
        product.re[k] = a.re[k] * b.re[k] + a.im[k] * b.im[k];
        product.im[k] = a.im[k] * b.re[k] - a.re[k] * b.im[k];
    }
    var correlation: [FRAME_SIZE]f32 = undefined;
    product.frame(&correlation);
    var best: usize = 0;
    var best_size: f32 = @abs(correlation[0]);
    for (correlation, 0..) |value, n| {
        // A later place has to be better by more than rounding: of two that
        // are as good, the smaller shift is taken on every machine.
        if (@abs(value) > best_size * 1.0001) {
            best = n;
            best_size = @abs(value);
        }
    }
    const turned_over = correlation[best] < 0.0;
    if (best == 0 and !turned_over) return .{ .shift = 0, .turned_over = false };
    const sign: f64 = if (turned_over) -1.0 else 1.0;
    for (1..HALF) |k| {
        // Delayed by n samples: every partial turned back by 2 pi k n / N.
        const turns = @as(f64, @floatFromInt((k * best) % FRAME_SIZE)) / @as(f64, @floatFromInt(FRAME_SIZE));
        const c = @cos(2.0 * std.math.pi * turns);
        const s = @sin(2.0 * std.math.pi * turns);
        const re: f64 = b.re[k];
        const im: f64 = b.im[k];
        b.re[k] = @floatCast(sign * (re * c + im * s));
        b.im[k] = @floatCast(sign * (im * c - re * s));
    }
    return .{ .shift = @intCast(best), .turned_over = turned_over };
}

/// The way between two frames: which piece of power goes from which partial
/// to which, and how far its phase turns. Found once for a pair of frames;
/// `at` gives the frame at any place of the way.
pub const Plan = struct {
    count: usize,
    from: [MAX_PIECES]u16,
    to: [MAX_PIECES]u16,
    /// Share of the whole power, the shares sum to one.
    mass: [MAX_PIECES]f64,
    /// Phase at the start and how far it turns until the end.
    phase: [MAX_PIECES]f32,
    turn: [MAX_PIECES]f32,
    level_a: f64,
    level_b: f64,

    fn push(self: *Plan, from: usize, to: usize, mass: f64, phase: f64, turn: f64) void {
        self.from[self.count] = @intCast(from);
        self.to[self.count] = @intCast(to);
        self.mass[self.count] = mass;
        self.phase[self.count] = @floatCast(phase);
        self.turn[self.count] = @floatCast(turn);
        self.count += 1;
    }

    pub fn between(self: *Plan, a: *const Partials, b: *const Partials) void {
        var energy_a: f64 = 0.0;
        var energy_b: f64 = 0.0;
        for (1..HALF) |k| {
            energy_a += power_of(a, k);
            energy_b += power_of(b, k);
        }
        self.count = 0;
        self.level_a = @sqrt(energy_a);
        self.level_b = @sqrt(energy_b);
        if (energy_a <= 0.0 and energy_b <= 0.0) return;
        if (energy_a <= 0.0 or energy_b <= 0.0) {
            // Silence has no spectrum to move: the other frame keeps its
            // shape and its level goes to nothing.
            const sounding = if (energy_a <= 0.0) b else a;
            const energy = @max(energy_a, energy_b);
            for (1..HALF) |k| {
                const power = power_of(sounding, k);
                if (power > 0.0) self.push(k, k, power / energy, std.math.atan2(@as(f64, sounding.im[k]), @as(f64, sounding.re[k])), 0.0);
            }
            return;
        }
        // The monotone coupling: the lowest power of a that is not yet
        // placed goes to the lowest place of b that is not yet filled.
        var i: usize = 1;
        var j: usize = 1;
        var left_a = power_of(a, 1) / energy_a;
        var left_b = power_of(b, 1) / energy_b;
        while (true) {
            while (left_a <= 0.0 and i < HALF - 1) {
                i += 1;
                left_a = power_of(a, i) / energy_a;
            }
            while (left_b <= 0.0 and j < HALF - 1) {
                j += 1;
                left_b = power_of(b, j) / energy_b;
            }
            if (left_a <= 0.0 or left_b <= 0.0) break;
            const mass = @min(left_a, left_b);
            const alpha = std.math.atan2(@as(f64, a.im[i]), @as(f64, a.re[i]));
            const beta = std.math.atan2(@as(f64, b.im[j]), @as(f64, b.re[j]));
            self.push(i, j, mass, alpha, short_arc(alpha, beta));
            left_a -= mass;
            left_b -= mass;
        }
    }

    /// The frame at `t` of the way, 0 the first frame and 1 the second.
    pub fn at(self: *const Plan, t: f32, out: *Partials) void {
        const tc: f64 = std.math.clamp(t, 0.0, 1.0);
        var power = [_]f64{0.0} ** HALF;
        var turn_re = [_]f64{0.0} ** HALF;
        var turn_im = [_]f64{0.0} ** HALF;
        for (0..self.count) |n| {
            const from: usize = self.from[n];
            const to: usize = self.to[n];
            const low = @min(from, to);
            const high = @max(from, to);
            // The place on the log axis; written so that both ends are exact.
            const x = (1.0 - tc) * LOG_K[from] + tc * LOG_K[to];
            var k: usize = std.math.clamp(@as(usize, @intFromFloat(@floor(@exp(x)))), low, high);
            while (k > low and LOG_K[k] > x) k -= 1;
            while (k < high and LOG_K[k + 1] <= x) k += 1;
            // Shared between the partial below and the one above, in
            // proportion on the log axis: the power of the piece and its
            // place on the axis are both kept.
            const upper: f64 = if (k >= high) 0.0 else std.math.clamp((x - LOG_K[k]) / (LOG_K[k + 1] - LOG_K[k]), 0.0, 1.0);
            const angle = @as(f64, self.phase[n]) + tc * @as(f64, self.turn[n]);
            const c = @cos(angle);
            const s = @sin(angle);
            const below = self.mass[n] * (1.0 - upper);
            power[k] += below;
            turn_re[k] += below * c;
            turn_im[k] += below * s;
            if (upper > 0.0) {
                const above = self.mass[n] * upper;
                power[k + 1] += above;
                turn_re[k + 1] += above * c;
                turn_im[k + 1] += above * s;
            }
        }
        const level = (1.0 - tc) * self.level_a + tc * self.level_b;
        out.re[0] = 0.0;
        out.im[0] = 0.0;
        for (1..HALF) |k| {
            const size = level * @sqrt(power[k]);
            const length = @sqrt(turn_re[k] * turn_re[k] + turn_im[k] * turn_im[k]);
            if (length > 0.0) {
                out.re[k] = @floatCast(size * turn_re[k] / length);
                out.im[k] = @floatCast(size * turn_im[k] / length);
            } else {
                // Pieces of opposite phase that cancel to the last bit: any phase will do.
                out.re[k] = @floatCast(size);
                out.im[k] = 0.0;
            }
        }
    }

    /// How far the power travels in all, in octaves: the Wasserstein
    /// distance of the two spectra on the log axis.
    pub fn distance(self: *const Plan) f64 {
        var sum: f64 = 0.0;
        for (0..self.count) |n| sum += self.mass[n] * @abs(LOG_K[self.to[n]] - LOG_K[self.from[n]]);
        return sum / @log(2.0);
    }
};

/// How far apart two frames are: the power of their partials times the
/// octaves it has to travel from the one to the other.
pub fn wasserstein_distance(a: *const [FRAME_SIZE]f32, b: *const [FRAME_SIZE]f32) f32 {
    const pa = Partials.of(a);
    const pb = Partials.of(b);
    var plan: Plan = undefined;
    plan.between(&pa, &pb);
    return @floatCast(plan.distance());
}

/// The frame at `t` of the way from `a` to `b`. The frames are taken as they
/// are (see `lay_on`).
pub fn optimal_morph(
    a: *const [FRAME_SIZE]f32,
    b: *const [FRAME_SIZE]f32,
    t: f32,
    out: *[FRAME_SIZE]f32,
) void {
    const tc = std.math.clamp(t, 0.0, 1.0);
    if (tc <= 0.0) {
        @memcpy(out, a);
        return;
    }
    if (tc >= 1.0) {
        @memcpy(out, b);
        return;
    }
    const pa = Partials.of(a);
    const pb = Partials.of(b);
    var plan: Plan = undefined;
    plan.between(&pa, &pb);
    var between: Partials = undefined;
    plan.at(tc, &between);
    between.frame(out);
}

/// Fill a wavetable with the way through `keys`: each key frame is laid on
/// the one before it (`lay_on`), and STEPS frames lead from one to the next.
/// The key frames stand at every STEPS-th frame, so the table can be read
/// along the way or from key frame to key frame.
pub fn fill_wavetable(wt: *wavetable.WavetableEngine, keys: []const Partials) void {
    std.debug.assert(keys.len >= 1 and (keys.len - 1) * STEPS + 1 <= wavetable.MAX_FRAMES);
    var from: Partials = keys[0];
    var to: Partials = undefined;
    var between: Partials = undefined;
    var plan: Plan = undefined;
    // A table that held more frames before holds these alone.
    wt.frame_count = 0;
    wt.load_frame_partials(0, &from.re, &from.im);
    for (1..keys.len) |n| {
        to = keys[n];
        _ = lay_on(&from, &to);
        plan.between(&from, &to);
        const first: u32 = @intCast((n - 1) * STEPS);
        for (1..STEPS) |step| {
            plan.at(@as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(STEPS)), &between);
            wt.load_frame_partials(first + @as(u32, @intCast(step)), &between.re, &between.im);
        }
        wt.load_frame_partials(first + STEPS, &to.re, &to.im);
        from = to;
    }
    wt.set_key_stride(if (keys.len > 1) STEPS else 1);
}

// ── Tests ────────────────────────────────────────────────────────────

fn generate_test_sine(buf: *[FRAME_SIZE]f32) void {
    for (buf, 0..) |*s, i| {
        s.* = @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(FRAME_SIZE)));
    }
}

fn generate_test_saw(buf: *[FRAME_SIZE]f32) void {
    for (buf, 0..) |*s, i| {
        s.* = 2.0 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(FRAME_SIZE)) - 1.0;
    }
}

test "AC-1: Morph at t=0 == frame_a, t=1 == frame_b" {
    var frame_a: [FRAME_SIZE]f32 = undefined;
    var frame_b: [FRAME_SIZE]f32 = undefined;
    generate_test_sine(&frame_a);
    generate_test_saw(&frame_b);

    var out: [FRAME_SIZE]f32 = undefined;

    // t=0 should be exactly frame_a
    optimal_morph(&frame_a, &frame_b, 0.0, &out);
    for (out, frame_a) |o, a| {
        try std.testing.expectEqual(o, a);
    }

    // t=1 should be exactly frame_b
    optimal_morph(&frame_a, &frame_b, 1.0, &out);
    for (out, frame_b) |o, b| {
        try std.testing.expectEqual(o, b);
    }
}

test "AC-2: Morph at t=0.5 is neither frame_a nor frame_b" {
    var frame_a: [FRAME_SIZE]f32 = undefined;
    var frame_b: [FRAME_SIZE]f32 = undefined;
    generate_test_sine(&frame_a);
    generate_test_saw(&frame_b);

    var out: [FRAME_SIZE]f32 = undefined;
    optimal_morph(&frame_a, &frame_b, 0.5, &out);

    // Must differ from both inputs
    var diff_a: f32 = 0.0;
    var diff_b: f32 = 0.0;
    for (out, frame_a, frame_b) |o, a, b| {
        diff_a += @abs(o - a);
        diff_b += @abs(o - b);
    }
    std.debug.print("\n[WP-051] OT Morph t=0.5: diff vs A={d:.4}, vs B={d:.4}\n", .{ diff_a, diff_b });
    try std.testing.expect(diff_a > 0.01);
    try std.testing.expect(diff_b > 0.01);
}

test "AC-N1: no NaN in morphed output" {
    var frame_a: [FRAME_SIZE]f32 = undefined;
    var frame_b: [FRAME_SIZE]f32 = undefined;
    generate_test_sine(&frame_a);
    generate_test_saw(&frame_b);

    var out: [FRAME_SIZE]f32 = undefined;
    const positions = [_]f32{ 0.0, 0.1, 0.25, 0.5, 0.75, 0.9, 1.0 };
    for (positions) |t| {
        optimal_morph(&frame_a, &frame_b, t, &out);
        for (out) |v| {
            try std.testing.expect(!std.math.isNan(v));
            try std.testing.expect(!std.math.isInf(v));
        }
    }
}

test "apply_curve: linear identity" {
    const values = [_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 };
    for (values) |v| {
        try std.testing.expectApproxEqAbs(v, apply_curve(v, .linear), 1e-6);
    }
}

test "apply_curve: s_curve endpoints" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), apply_curve(0.0, .s_curve), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), apply_curve(1.0, .s_curve), 1e-6);
}

test "apply_curve: pingpong symmetry" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), apply_curve(0.0, .pingpong), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), apply_curve(0.5, .pingpong), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), apply_curve(1.0, .pingpong), 1e-6);
}

test "all curves produce values in [0, 1]" {
    const curves = [_]MorphCurve{ .linear, .exponential, .s_curve, .random_jump, .pingpong, .spiral };
    for (curves) |curve| {
        for (0..101) |i| {
            const t: f32 = @as(f32, @floatFromInt(i)) / 100.0;
            const result = apply_curve(t, curve);
            try std.testing.expect(result >= 0.0);
            try std.testing.expect(result <= 1.0);
        }
    }
}

test "wasserstein_distance: identical frames → 0" {
    var frame: [FRAME_SIZE]f32 = undefined;
    generate_test_sine(&frame);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), wasserstein_distance(&frame, &frame), 1e-5);
}

test "wasserstein_distance: a sine and its octave are one octave apart" {
    var a = Partials.silent;
    var b = Partials.silent;
    a.im[1] = -1.0;
    b.im[2] = -0.3;
    var plan: Plan = undefined;
    plan.between(&a, &b);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), plan.distance(), 1e-12);
    b = Partials.silent;
    b.im[8] = -1.0;
    plan.between(&a, &b);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), plan.distance(), 1e-12);
}

// ── What the transport is ───────────────────────────────────────────

/// Sine, saw, square and triangle as the factory table has them (engine.zig).
fn test_keys() [4]Partials {
    var sine = [_]f32{0.0} ** HALF;
    var saw = [_]f32{0.0} ** HALF;
    var square = [_]f32{0.0} ** HALF;
    var triangle = [_]f32{0.0} ** HALF;
    sine[1] = 1.0;
    for (1..HALF) |k| {
        const kf: f32 = @floatFromInt(k);
        saw[k] = -2.0 / (std.math.pi * kf);
        if (k % 2 == 1) {
            square[k] = 4.0 / (std.math.pi * kf);
            const sign: f32 = if ((k / 2) % 2 == 0) 1.0 else -1.0;
            triangle[k] = 8.0 / (std.math.pi * std.math.pi * kf * kf) * sign;
        }
    }
    return .{ Partials.of_sine_series(&sine), Partials.of_sine_series(&saw), Partials.of_sine_series(&square), Partials.of_sine_series(&triangle) };
}

fn largest_difference(a: *const Partials, b: *const Partials) f32 {
    var worst: f32 = 0.0;
    for (1..HALF) |k| worst = @max(worst, @max(@abs(a.re[k] - b.re[k]), @abs(a.im[k] - b.im[k])));
    return worst;
}

fn log_centre(p: *const Partials) f64 {
    var sum: f64 = 0.0;
    var weighted: f64 = 0.0;
    for (1..HALF) |k| {
        sum += power_of(p, k);
        weighted += power_of(p, k) * LOG_K[k];
    }
    return weighted / sum;
}

test "transport: the ends are the two frames, and the frames of partials are the partials of frames" {
    const keys = test_keys();
    var plan: Plan = undefined;
    var out: Partials = undefined;
    for (0..3) |n| {
        plan.between(&keys[n], &keys[n + 1]);
        plan.at(0.0, &out);
        try std.testing.expect(largest_difference(&out, &keys[n]) < 1e-6);
        plan.at(1.0, &out);
        try std.testing.expect(largest_difference(&out, &keys[n + 1]) < 1e-6);
    }
    var frame: [FRAME_SIZE]f32 = undefined;
    keys[1].frame(&frame);
    const back = Partials.of(&frame);
    try std.testing.expect(largest_difference(&back, &keys[1]) < 1e-5);
}

test "transport: one partial travels to the other, a crossfade leaves both where they are" {
    var a = Partials.silent;
    var b = Partials.silent;
    a.im[4] = -1.0;
    b.im[16] = -1.0;
    var plan: Plan = undefined;
    plan.between(&a, &b);
    var out: Partials = undefined;
    // Half-way on the log axis between 4 and 16 is 8: all of it is there.
    plan.at(0.5, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @abs(out.im[8]), 1e-6);
    try std.testing.expectEqual(@as(f32, 0.0), out.im[4]);
    try std.testing.expectEqual(@as(f32, 0.0), out.im[16]);
    // A quarter of the way it is at 4 * 2^0.5 = 5.66, shared by 5 and 6, with all its power.
    plan.at(0.25, &out);
    const shared = @as(f64, out.im[5]) * out.im[5] + @as(f64, out.im[6]) * out.im[6];
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), shared, 1e-6);
    try std.testing.expect(@abs(out.im[6]) > @abs(out.im[5]));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), out.level(), 1e-6);
}

test "transport: the level goes in a straight line where a crossfade of the factory frames loses 9 dB" {
    const keys = test_keys();
    var plan: Plan = undefined;
    var out: Partials = undefined;
    var crossfade_lowest: f64 = 0.0;
    var fundamental_lowest: f64 = 10.0;
    for (0..3) |n| {
        plan.between(&keys[n], &keys[n + 1]);
        const level_a = keys[n].level();
        const level_b = keys[n + 1].level();
        for (0..41) |step| {
            const t: f32 = @as(f32, @floatFromInt(step)) / 40.0;
            plan.at(t, &out);
            const line = (1.0 - @as(f64, t)) * level_a + @as(f64, t) * level_b;
            try std.testing.expectApproxEqAbs(line, out.level(), 1e-5);
            if (n == 0) {
                // The frames as the factory table had them, crossfaded.
                var faded = Partials.silent;
                for (1..HALF) |k| faded.im[k] = (1.0 - t) * keys[0].im[k] + t * keys[1].im[k];
                crossfade_lowest = @min(crossfade_lowest, 20.0 * @log10(faded.level() / line));
                fundamental_lowest = @min(fundamental_lowest, @abs(@as(f64, faded.im[1])));
            }
        }
    }
    std.debug.print("\n[WP-051] sine to saw, crossfade as it was: level {d:.2} dB below the straight line, fundamental down to {d:.3}\n", .{ crossfade_lowest, fundamental_lowest });
    try std.testing.expect(crossfade_lowest < -9.0);
    try std.testing.expect(fundamental_lowest < 0.05);
}

test "transport: the centre of the spectrum on the log axis moves in a straight line" {
    const keys = test_keys();
    var plan: Plan = undefined;
    var out: Partials = undefined;
    for (0..3) |n| {
        plan.between(&keys[n], &keys[n + 1]);
        const centre_a = log_centre(&keys[n]);
        const centre_b = log_centre(&keys[n + 1]);
        for (1..20) |step| {
            const t: f32 = @as(f32, @floatFromInt(step)) / 20.0;
            plan.at(t, &out);
            try std.testing.expectApproxEqAbs((1.0 - @as(f64, t)) * centre_a + @as(f64, t) * centre_b, log_centre(&out), 1e-5);
        }
    }
}

test "transport: the frame at t is t of the distance from the first frame and 1 - t from the second" {
    // The way is a shortest path at an even pace. Proof: sending each piece
    // from its partial in a to the two partials it is shared between at t
    // costs t times its whole way (both lie on its way, and the sharing
    // keeps its place on the log axis), so the distance from a to the frame
    // at t is at most t times the distance from a to b, and from there to b
    // at most 1 - t times it. The two cannot add up to less than the
    // distance from a to b. So both are exact.
    const keys = test_keys();
    var plan: Plan = undefined;
    var part: Plan = undefined;
    var out: Partials = undefined;
    for (0..3) |n| {
        plan.between(&keys[n], &keys[n + 1]);
        const whole = plan.distance();
        try std.testing.expect(whole > 0.1);
        for ([_]f32{ 0.125, 0.3, 0.5, 0.8 }) |t| {
            plan.at(t, &out);
            part.between(&keys[n], &out);
            try std.testing.expectApproxEqAbs(@as(f64, t) * whole, part.distance(), 2e-5);
            part.between(&out, &keys[n + 1]);
            try std.testing.expectApproxEqAbs((1.0 - @as(f64, t)) * whole, part.distance(), 2e-5);
        }
    }
}

test "transport: nothing sounds above the higher of the two partials a piece travels between" {
    var keys = test_keys();
    // A saw and a square of forty partials.
    for (41..HALF) |k| {
        keys[1].im[k] = 0.0;
        keys[2].im[k] = 0.0;
    }
    var plan: Plan = undefined;
    var out: Partials = undefined;
    plan.between(&keys[1], &keys[2]);
    for (0..21) |step| {
        plan.at(@as(f32, @floatFromInt(step)) / 20.0, &out);
        for (41..HALF) |k| {
            try std.testing.expectEqual(@as(f32, 0.0), out.re[k]);
            try std.testing.expectEqual(@as(f32, 0.0), out.im[k]);
        }
    }
}

test "transport: a to b at t is b to a at 1 - t, also where the phases are opposite" {
    const keys = test_keys();
    var forth: Plan = undefined;
    var back: Plan = undefined;
    var out_forth: Partials = undefined;
    var out_back: Partials = undefined;
    // Saw and square as they stand have opposite phases on every odd partial.
    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 0, 3 } };
    for (pairs) |pair| {
        forth.between(&keys[pair[0]], &keys[pair[1]]);
        back.between(&keys[pair[1]], &keys[pair[0]]);
        for (0..9) |step| {
            const t: f32 = @as(f32, @floatFromInt(step)) / 8.0;
            forth.at(t, &out_forth);
            back.at(1.0 - t, &out_back);
            try std.testing.expect(largest_difference(&out_forth, &out_back) < 2e-6);
        }
    }
}

test "transport: a frame and a louder copy of it give the crossfade" {
    const keys = test_keys();
    var louder = keys[1];
    for (1..HALF) |k| louder.im[k] *= 3.0;
    var plan: Plan = undefined;
    plan.between(&keys[1], &louder);
    var out: Partials = undefined;
    plan.at(0.25, &out);
    for (1..HALF) |k| try std.testing.expectApproxEqAbs(1.5 * keys[1].im[k], out.im[k], 2e-6);
}

test "transport: silence fades the other frame in and keeps its shape" {
    const keys = test_keys();
    var plan: Plan = undefined;
    var out: Partials = undefined;
    plan.between(&Partials.silent, &keys[2]);
    plan.at(0.5, &out);
    for (1..HALF) |k| try std.testing.expectApproxEqAbs(0.5 * keys[2].im[k], out.im[k], 2e-6);
    plan.between(&Partials.silent, &Partials.silent);
    plan.at(0.5, &out);
    try std.testing.expectEqual(@as(f64, 0.0), out.level());
}

test "lay_on: a frame turned over and shifted along its cycle is laid back on the other" {
    const keys = test_keys();
    // The saw, upside down and 300 samples late.
    var moved = keys[1];
    for (1..HALF) |k| {
        const turns = @as(f64, @floatFromInt((k * 300) % FRAME_SIZE)) / @as(f64, @floatFromInt(FRAME_SIZE));
        const c = @cos(2.0 * std.math.pi * turns);
        const s = @sin(2.0 * std.math.pi * turns);
        const re: f64 = keys[1].re[k];
        const im: f64 = keys[1].im[k];
        moved.re[k] = @floatCast(-(re * c + im * s));
        moved.im[k] = @floatCast(-(im * c - re * s));
    }
    const done = lay_on(&keys[1], &moved);
    try std.testing.expect(largest_difference(&moved, &keys[1]) < 1e-5);
    try std.testing.expect(done.turned_over);
    try std.testing.expectEqual(@as(u32, FRAME_SIZE - 300), done.shift);
    // The factory saw stands upside down against the sine; the square and the triangle lie as they are.
    var saw = keys[1];
    try std.testing.expect(lay_on(&keys[0], &saw).turned_over);
    var square = keys[2];
    const on_saw = lay_on(&saw, &square);
    try std.testing.expect(!on_saw.turned_over and on_saw.shift == 0);
    var triangle = keys[3];
    const on_square = lay_on(&square, &triangle);
    try std.testing.expect(!on_square.turned_over and on_square.shift == 0);
}

test "morph of two frames: half-way between the first and the fourth partial is the second, at full level" {
    var frame_a: [FRAME_SIZE]f32 = undefined;
    var frame_b: [FRAME_SIZE]f32 = undefined;
    generate_test_sine(&frame_a);
    for (&frame_b, 0..) |*s, i| s.* = @sin(2.0 * std.math.pi * 4.0 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(FRAME_SIZE)));
    var out: [FRAME_SIZE]f32 = undefined;
    optimal_morph(&frame_a, &frame_b, 0.5, &out);
    for (out, 0..) |value, i| {
        const second = @sin(2.0 * std.math.pi * 2.0 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(FRAME_SIZE)));
        try std.testing.expectApproxEqAbs(second, value, 1e-3);
    }
}

fn create_table() !*wavetable.WavetableEngine {
    const wt = try std.heap.page_allocator.create(wavetable.WavetableEngine);
    wt.init();
    return wt;
}

fn frame_level(wt: *const wavetable.WavetableEngine, position: f32, along: f32) f64 {
    var sum: f64 = 0.0;
    for (0..FRAME_SIZE) |i| {
        const phase = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(FRAME_SIZE));
        // An increment below one sample of the frame: the level with every partial.
        const value: f64 = wt.lookup_sample(phase, 1e-5, position, along);
        sum += value * value;
    }
    return @sqrt(sum / @as(f64, @floatFromInt(FRAME_SIZE)));
}

test "fill_wavetable: the key frames stand at every STEPS-th frame and the level holds on both ways through the table" {
    const wt = try create_table();
    defer std.heap.page_allocator.destroy(wt);
    const keys = test_keys();
    fill_wavetable(wt, &keys);
    try std.testing.expectEqual(@as(u32, 3 * STEPS + 1), wt.frame_count);
    try std.testing.expectEqual(STEPS, wt.key_stride);

    var key_level: [4]f64 = undefined;
    for (0..4) |n| {
        const position = @as(f32, @floatFromInt(n)) / 3.0;
        key_level[n] = frame_level(wt, position, 0.0);
        // On a key frame both ways read the same.
        try std.testing.expectApproxEqAbs(key_level[n], frame_level(wt, position, 1.0), 2e-3);
        try std.testing.expectApproxEqAbs(keys[n].level() / @sqrt(2.0), key_level[n], 2e-3);
    }
    var worst_along: f64 = 0.0;
    var worst_keyed: f64 = 0.0;
    for (0..3) |n| {
        // Twentieths of the way: between the frames of the table, not on them.
        for (1..20) |step| {
            const t = @as(f64, @floatFromInt(step)) / 20.0;
            const position: f32 = @floatCast((@as(f64, @floatFromInt(n)) + t) / 3.0);
            const line = (1.0 - t) * key_level[n] + t * key_level[n + 1];
            worst_along = @max(worst_along, @abs(20.0 * @log10(frame_level(wt, position, 1.0) / line)));
            worst_keyed = @max(worst_keyed, @abs(20.0 * @log10(frame_level(wt, position, 0.0) / line)));
        }
    }
    std.debug.print("\n[WP-051] level against the straight line between key frames: along the way {d:.3} dB, from key frame to key frame {d:.3} dB\n", .{ worst_along, worst_keyed });
    // Along the way the level is the straight line; the crossfade of the
    // aligned key frames stays within 0.6 dB of it (it lost 9.6 dB before).
    try std.testing.expect(worst_along < 0.1);
    try std.testing.expect(worst_keyed < 0.6);
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: the way between two frames and one frame of it" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const keys = test_keys();
    var plan: Plan = undefined;
    var out: Partials = undefined;
    const iterations: u64 = if (strict) 2000 else 20;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        plan.between(&keys[1], &keys[2]);
        std.mem.doNotOptimizeAway(&plan);
    }
    const ns_plan = timer.read() / iterations;
    timer.reset();
    for (0..iterations) |n| {
        plan.at(@as(f32, @floatFromInt(n % 64)) / 64.0, &out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns_frame = timer.read() / iterations;
    // Not in the audio thread: 190 frames are made once when the factory table is built.
    const budget_plan: u64 = if (strict) 500_000 else 50_000_000;
    const budget_frame: u64 = if (strict) 250_000 else 50_000_000;
    const pass = ns_plan < budget_plan and ns_frame < budget_frame;
    std.debug.print("\n[WP-051] transport: the way {}ns (budget: {}ns), one frame of it {}ns (budget: {}ns) {s}\n", .{ ns_plan, budget_plan, ns_frame, budget_frame, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: filling the factory wavetable" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const wt = try create_table();
    defer std.heap.page_allocator.destroy(wt);
    const keys = test_keys();
    var timer = std.time.Timer.start() catch unreachable;
    fill_wavetable(wt, &keys);
    const ns = timer.read();
    // Once per process, when the first engine is created.
    const budget: u64 = if (strict) 150_000_000 else 60_000_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-051] filling the factory wavetable (193 frames, 10 levels): {d:.1} ms (budget: {d:.0} ms) {s}\n", .{ @as(f64, @floatFromInt(ns)) / 1e6, @as(f64, @floatFromInt(budget)) / 1e6, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}
