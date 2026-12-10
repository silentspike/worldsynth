const std = @import("std");
const builtin = @import("builtin");

// ── Half-band filters from allpass branches ──────────────────────
// Twice the sample rate and back, for what has to run above the sample
// rate (a shaper makes harmonics above half of it, and they fold back).
//
// oversampling.zig does this with a linear-phase FIR of 47 taps: 23 samples
// of delay there and back. That is right for a voice, where everything goes
// through it. Here the filter is
//
//     H(z) = (A0(z²) + z⁻¹ A1(z²)) / 2
//
// with A0 and A1 chains of first-order allpasses: an elliptic lowpass whose
// pass band and stop band mirror each other around a quarter of the sample
// rate. Its delay at low frequencies is under four samples of the higher
// rate, so a stage that goes up and comes down again is 4 samples late at
// the lower rate, not 23; the price is that the delay grows towards the top
// of the pass band (to 10 samples at its edge), which no ear resolves and
// which dry and wet share when they are mixed above.
//
// Each branch runs at the lower rate: going up, one input sample gives the
// two output samples (one from each branch); coming down, two input samples
// give one. Seven and four multiplications per sample of the lower rate.
//
// The coefficients are the squared radii of the poles of that elliptic
// lowpass (they lie on the imaginary axis), dealt out alternately to the two
// branches. They were computed, not copied: scipy.signal.ellip with the two
// ripples tied together (pass² + stop² = 1) and the stop-band depth moved
// until the poles sat on the axis to 1e-7. The tests below measure what
// they do.

/// Left and right, in double precision: the states of an allpass near the
/// top of its range hold many times the level of the signal.
pub const V2 = @Vector(2, f64);

inline fn splat(value: f64) V2 {
    return @splat(value);
}

pub const Coefficients = struct {
    /// The branch without the extra sample of delay, and the one with it.
    even: []const f64,
    odd: []const f64,
};

/// 48 kHz to 96 kHz and back (any rate and its double): passes to 20/48 of
/// the lower Nyquist rate, stops from 28/48 of it by 112 dB. Order 15.
/// What lies between the two on the way down (24 to 28 kHz at 48 kHz) is
/// only part of the way out and folds to 20 to 24 kHz: above what is
/// heard, and the price of a filter this short. A measurement that counts
/// up to half the sample rate finds it there.
pub const FIRST = Coefficients{
    .even = &.{ 0.0333975097963099, 0.2605829610761231, 0.5773502854960716, 0.9084031589410139 },
    .odd = &.{ 0.1262929460688556, 0.4158859017902571, 0.7397073909904142 },
};

/// 96 kHz to 192 kHz and back. What comes in is already band-limited to a
/// quarter of this stage's lower rate, so it can be wider: passes to a
/// quarter, stops from three quarters by 116 dB. Order 9.
pub const SECOND = Coefficients{
    .even = &.{ 0.0424547041212117, 0.3933198650201083 },
    .odd = &.{ 0.1707398317107691, 0.7457135702044262 },
};

/// 192 kHz to 384 kHz and back: passes to an eighth, stops from seven
/// eighths by 94 dB. Order 5: one allpass in each branch.
pub const THIRD = Coefficients{
    .even = &.{0.1124846683806254},
    .odd = &.{0.5408055370852168},
};

/// 384 kHz to 768 kHz and back: passes to a sixteenth, stops from fifteen
/// sixteenths by 124 dB. Order 5 again; the wider gap makes it deeper.
pub const FOURTH = Coefficients{
    .even = &.{0.1072389145719840},
    .odd = &.{0.5310306224338929},
};

pub fn Halfband(comptime coeffs: Coefficients) type {
    return struct {
        const Self = @This();

        even: [coeffs.even.len]V2 = [_]V2{splat(0.0)} ** coeffs.even.len,
        odd: [coeffs.odd.len]V2 = [_]V2{splat(0.0)} ** coeffs.odd.len,
        /// Coming down: the later sample of the pair before.
        late: V2 = splat(0.0),

        /// A chain of allpasses (c + z⁻¹)/(1 + c z⁻¹), one state each.
        inline fn chain(comptime cs: []const f64, state: *[cs.len]V2, input: V2) V2 {
            var x = input;
            inline for (cs, 0..) |c, i| {
                const y = splat(c) * x + state[i];
                state[i] = x - splat(c) * y;
                x = y;
            }
            return x;
        }

        /// One sample in, two out at twice the rate, the earlier first.
        pub inline fn up(self: *Self, x: V2) [2]V2 {
            return .{ chain(coeffs.even, &self.even, x), chain(coeffs.odd, &self.odd, x) };
        }

        /// Two samples in (the earlier first), one out at half the rate.
        pub inline fn down(self: *Self, earlier: V2, later: V2) V2 {
            const a = chain(coeffs.even, &self.even, earlier);
            const b = chain(coeffs.odd, &self.odd, self.late);
            self.late = later;
            return (a + b) * splat(0.5);
        }

        pub fn reset(self: *Self) void {
            self.* = .{};
        }
    };
}

// ── Tests ────────────────────────────────────────────────────────────

/// Level in dB of the filter of `coeffs` at `part` of the sample rate it
/// runs at (0 to 0.5), from the response of going up to one sample of 1.
fn level_db(comptime coeffs: Coefficients, part: f64) f64 {
    var filter = Halfband(coeffs){};
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    // The slowest pole of the first stage is at a radius of 0.953: after
    // 2000 samples nothing is left of it.
    for (0..2000) |n| {
        const pair = filter.up(.{ if (n == 0) 1.0 else 0.0, 0.0 });
        inline for (0..2) |k| {
            const angle = -2.0 * std.math.pi * part * @as(f64, @floatFromInt(2 * n + k));
            re += pair[k][0] * @cos(angle);
            im += pair[k][0] * @sin(angle);
        }
    }
    // Going up doubles the rate and with it the number of samples: half the
    // sum is the gain.
    return 10.0 * @log10((re * re + im * im) / 4.0 + 1e-300);
}

test "pass band flat and stop band as deep as it says, all four stages" {
    const Stage = struct { coeffs: Coefficients, pass: f64, stop: f64, depth_db: f64 };
    inline for ([_]Stage{
        .{ .coeffs = FIRST, .pass = 20.0 / 96.0, .stop = 28.0 / 96.0, .depth_db = -110.0 },
        .{ .coeffs = SECOND, .pass = 24.0 / 192.0, .stop = 72.0 / 192.0, .depth_db = -110.0 },
        .{ .coeffs = THIRD, .pass = 24.0 / 384.0, .stop = 168.0 / 384.0, .depth_db = -94.0 },
        .{ .coeffs = FOURTH, .pass = 24.0 / 768.0, .stop = 360.0 / 768.0, .depth_db = -120.0 },
    }) |stage| {
        var worst_pass: f64 = 0.0;
        var worst_stop: f64 = -400.0;
        for (0..200) |i| {
            const t = @as(f64, @floatFromInt(i)) / 199.0;
            worst_pass = @max(worst_pass, @abs(level_db(stage.coeffs, t * stage.pass)));
            worst_stop = @max(worst_stop, level_db(stage.coeffs, stage.stop + t * (0.5 - stage.stop)));
        }
        std.debug.print("\n[halfband] pass band within {e:.1} dB, stop band at most {d:.1} dB\n", .{ worst_pass, worst_stop });
        try std.testing.expect(worst_pass < 1.0e-6);
        try std.testing.expect(worst_stop < stage.depth_db);
    }
    // In the middle, at a quarter of the rate, a half-band filter is at
    // half power.
    try std.testing.expectApproxEqAbs(@as(f64, -3.0103), level_db(FIRST, 0.25), 1.0e-3);
}

test "up and down again: the sound at its level, a few samples late, each channel for itself" {
    var up_filter = Halfband(FIRST){};
    var down_filter = Halfband(FIRST){};
    const rate = 48_000.0;
    for ([_]f64{ 100.0, 1_000.0, 10_000.0, 19_000.0 }) |hz| {
        up_filter.reset();
        down_filter.reset();
        var in_sum: f64 = 0.0;
        var out_sum: f64 = 0.0;
        var cross: f64 = 0.0;
        var cross_late: f64 = 0.0;
        var history = [_]f64{0.0} ** 16;
        for (0..9600) |n| {
            const phase = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(n)) / rate;
            const sample = @sin(phase);
            const pair = up_filter.up(.{ sample, 0.0 });
            const out = down_filter.down(pair[0], pair[1]);
            // The right channel was fed nothing and holds nothing.
            try std.testing.expectEqual(@as(f64, 0.0), out[1]);
            std.mem.copyBackwards(f64, history[1..], history[0 .. history.len - 1]);
            history[0] = sample;
            if (n >= 4800) {
                in_sum += sample * sample;
                out_sum += out[0] * out[0];
                // Against the input three and four samples back: the delay
                // lies between the two.
                cross += out[0] * history[3];
                cross_late += out[0] * history[4];
            }
        }
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), 10.0 * @log10(out_sum / in_sum), 1.0e-4);
        if (hz <= 1_000.0) {
            // 3.68 samples at low frequencies: nearer four than three.
            try std.testing.expect(cross_late > cross);
            try std.testing.expect(cross_late / in_sum > 0.99);
        }
    }
}

test "what lies above the pass band does not come down" {
    // A tone at 30 kHz put straight into the higher rate (it is what a
    // shaper would make there) and brought down: it would land at 18 kHz.
    var filter = Halfband(FIRST){};
    var in_sum: f64 = 0.0;
    var out_sum: f64 = 0.0;
    for (0..9600) |n| {
        const a = @sin(2.0 * std.math.pi * 30_000.0 * @as(f64, @floatFromInt(2 * n)) / 96_000.0);
        const b = @sin(2.0 * std.math.pi * 30_000.0 * @as(f64, @floatFromInt(2 * n + 1)) / 96_000.0);
        const out = filter.down(.{ a, a }, .{ b, b });
        if (n >= 4800) {
            in_sum += 0.5 * (a * a + b * b);
            out_sum += out[0] * out[0];
        }
    }
    try std.testing.expect(10.0 * @log10(out_sum / in_sum + 1e-300) < -110.0);
}

test "reset leaves nothing behind" {
    var filter = Halfband(FIRST){};
    for (0..100) |_| _ = filter.up(.{ 0.7, -0.3 });
    filter.reset();
    const pair = filter.up(.{ 0.0, 0.0 });
    try std.testing.expectEqual(V2{ 0.0, 0.0 }, pair[0]);
    try std.testing.expectEqual(V2{ 0.0, 0.0 }, pair[1]);
}

test "benchmark: half-band up and down, two channels, 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var up_filter = Halfband(FIRST){};
    var down_filter = Halfband(FIRST){};
    var source: [128]V2 = undefined;
    for (&source, 0..) |*s, i| s.* = .{ @sin(@as(f64, @floatFromInt(i)) * 0.1) * 0.4, @sin(@as(f64, @floatFromInt(i)) * 0.13) * 0.3 };
    var sink: V2 = splat(0.0);
    const rounds: u64 = if (strict) 200_000 else 500;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        for (source) |s| {
            const pair = up_filter.up(s);
            sink += down_filter.down(pair[0], pair[1]);
        }
        std.mem.doNotOptimizeAway(&sink);
    }
    const ns = timer.read() / rounds;
    // Twice what the appliance needs on a quiet host (1.1 to 1.3 us), and a
    // little for a host that is not: 2.3 us was seen there.
    const budget: u64 = if (strict) 3_000 else 400_000;
    const pass = ns < budget;
    std.debug.print("\n[halfband] up and down, two channels: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}
