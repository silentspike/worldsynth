const std = @import("std");
const denormals = @import("../dsp/denormals.zig");

// ── ParamSmoother (WP-008) ──────────────────────────────────────────
// Anti-Zipper Filter: Exponentielles Glaetten von Parameter-Aenderungen.
// One-Pole Lowpass auf Parameter-Werte. Verhindert hoerbare Klick-Artefakte
// bei sprunghaften Aenderungen (Cutoff, Volume, Automation).
// current += coeff * (target - current) — pro Sample, inline.

/// This close to its target a smoother is there: 0.02 cents of a cutoff (in
/// octaves), 96 dB under the whole way of a 0 to 1 control. A pole in exact
/// numbers never arrives, and on its way to 0 it ends just above the
/// denormals the audio thread flushes: the filter then worked out its
/// coefficients sample by sample for as long as a note sounded.
const THERE: f32 = 1.0 / 65536.0;

pub const ParamSmoother = struct {
    current: f32,
    target: f32,
    coeff: f32,
    /// What the last step lost to rounding: the next one takes it along.
    rest: f32 = 0.0,

    /// Initialize with value, smoothing time in ms, and sample rate.
    /// Coefficient: 1.0 - exp(-1 / (tau_samples)), where tau = ms * 0.001 * sr.
    pub fn init(initial: f32, smoothing_ms: f32, sample_rate: f32) ParamSmoother {
        const tau = smoothing_ms * 0.001 * sample_rate;
        const coeff = if (tau > 0.0) 1.0 - @exp(-1.0 / tau) else 1.0;
        return .{
            .current = initial,
            .target = initial,
            .coeff = coeff,
        };
    }

    /// Set a new target value. Smoothing happens in next().
    pub inline fn set_target(self: *ParamSmoother, new_target: f32) void {
        self.target = new_target;
    }

    /// Advance one sample. Returns the smoothed value.
    /// Audio-thread hot-path — must be inline, no allocation.
    pub inline fn next(self: *ParamSmoother) f32 {
        // Near the target, and all along a slow way, a step is a few last
        // places of the value or less than one. Rounded each by itself they
        // left the cutoff (in octaves) 5 cents behind at 192 kHz, and
        // standing 3 cents before its target. With the rest carried on it
        // is the pole in exact numbers to 0.05 cents.
        // (Strict: reordered, the rest cancels out.)
        @setFloatMode(.strict);
        const step = self.coeff * (self.target - self.current) + self.rest;
        const before = self.current;
        const now = before + step;
        // At the target nothing is left: every way there ends in one state.
        const there = @abs(self.target - now) <= THERE;
        self.current = if (there) self.target else now;
        self.rest = if (there) 0.0 else step - (now - before);
        return self.current;
    }

    /// At its target at once, as after a way there of any length.
    pub inline fn land(self: *ParamSmoother) void {
        self.current = self.target;
        self.rest = 0.0;
    }

    /// True once `next()` no longer changes the value: it has reached its
    /// target. A block that starts settled gets the same value for every sample.
    pub inline fn is_settled(self: *const ParamSmoother) bool {
        return self.current == self.target;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "is_settled turns true at the fixed point and false again on a new target" {
    var s = ParamSmoother.init(0.25, 5.0, 48000.0);
    try std.testing.expect(s.is_settled());
    s.set_target(0.75);
    try std.testing.expect(!s.is_settled());
    var n: usize = 0;
    while (!s.is_settled() and n < 1_000_000) : (n += 1) _ = s.next();
    try std.testing.expect(n < 100_000); // a 5 ms smoother settles within two seconds
    const settled = s.current;
    for (0..256) |_| try std.testing.expectEqual(settled, s.next());
    try std.testing.expectEqual(@as(f32, 0.75), settled);
    s.set_target(0.5);
    try std.testing.expect(!s.is_settled());
}

test "a smoother arrives at any target, 0 too, as the audio thread computes it, and is the exact pole on the way" {
    const before = denormals.enable();
    defer denormals.restore(before);
    const ways = [_][2]f32{ .{ 0.7, 0.0 }, .{ 1.0, 0.0 }, .{ 0.0, 0.7 }, .{ 0.7, 0.3 }, .{ 9.0, 12.0 }, .{ 14.0, 4.5 } };
    var longest_s: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0, 96000.0, 192000.0 }) |rate| for ([_]f32{ 20.0, 28.0, 48.0, 56.0 }) |ms| for (ways) |way| {
        var s = ParamSmoother.init(way[0], ms, rate);
        s.set_target(way[1]);
        // The pole reaches THERE after ln(way / THERE) time constants.
        const taus = @log(@as(f64, @abs(way[1] - way[0])) / THERE);
        const allowed: usize = @intFromFloat(1.01 * taus * 0.001 * @as(f64, ms) * rate);
        var exact: f64 = way[0];
        var off: f64 = 0.0;
        var n: usize = 0;
        while (!s.is_settled() and n < allowed) : (n += 1) {
            exact += (@as(f64, way[1]) - exact) * @as(f64, s.coeff);
            off = @max(off, @abs(@as(f64, s.next()) - exact));
        }
        try std.testing.expect(s.is_settled());
        try std.testing.expectEqual(way[1], s.next());
        try std.testing.expect(off <= 1.1 * @as(f64, THERE));
        longest_s = @max(longest_s, @as(f64, @floatFromInt(n)) / rate);
    };
    std.debug.print("  the longest way to rest: {d:.3} s\n", .{longest_s});
}

test "init sets current and target to initial value" {
    const s = ParamSmoother.init(0.5, 5.0, 44100.0);
    try std.testing.expectEqual(@as(f32, 0.5), s.current);
    try std.testing.expectEqual(@as(f32, 0.5), s.target);
    try std.testing.expect(s.coeff > 0.0);
    try std.testing.expect(s.coeff <= 1.0);
}

test "converges within 441 samples (10ms @ 44.1kHz) to < 0.01 deviation (AC-1)" {
    // 2ms smoothing: tau = 88.2 samples, 441 samples = 5*tau → exp(-5) ≈ 0.0067
    var s = ParamSmoother.init(0.0, 2.0, 44100.0);
    s.set_target(1.0);
    var i: usize = 0;
    while (i < 441) : (i += 1) {
        _ = s.next();
    }
    // After 10ms (441 samples) with 2ms smoothing, must be within 0.01 of target
    try std.testing.expect(@abs(s.current - 1.0) < 0.01);
}

test "monotonic convergence toward target (AC-2)" {
    var s = ParamSmoother.init(0.5, 5.0, 44100.0);
    s.set_target(1.0);
    var prev = s.current;
    var monotonic = true;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const val = s.next();
        if (val < prev) {
            monotonic = false;
            break;
        }
        prev = val;
    }
    try std.testing.expect(monotonic);
}

test "monotonic convergence downward" {
    var s = ParamSmoother.init(1.0, 5.0, 44100.0);
    s.set_target(0.0);
    var prev = s.current;
    var monotonic = true;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const val = s.next();
        if (val > prev) {
            monotonic = false;
            break;
        }
        prev = val;
    }
    try std.testing.expect(monotonic);
}

test "zero smoothing time: instant convergence" {
    var s = ParamSmoother.init(0.0, 0.0, 44100.0);
    s.set_target(1.0);
    const val = s.next();
    try std.testing.expectEqual(@as(f32, 1.0), val);
}

test "set_target changes target without affecting current" {
    var s = ParamSmoother.init(0.0, 5.0, 44100.0);
    s.set_target(1.0);
    try std.testing.expectEqual(@as(f32, 0.0), s.current);
    try std.testing.expectEqual(@as(f32, 1.0), s.target);
}

test "multiple target changes: follows latest target" {
    // 2ms smoothing: 441 samples = 5*tau → converges within 0.01
    var s = ParamSmoother.init(0.0, 2.0, 44100.0);
    s.set_target(1.0);
    var i: usize = 0;
    while (i < 100) : (i += 1) _ = s.next();
    s.set_target(0.5);
    i = 0;
    while (i < 441) : (i += 1) _ = s.next();
    try std.testing.expect(@abs(s.current - 0.5) < 0.01);
}

test "no NaN/Inf for edge cases" {
    const cases = [_][3]f32{
        .{ 0.0, 0.0, 44100.0 },
        .{ 0.0, 0.001, 44100.0 },
        .{ 0.0, 1000.0, 44100.0 },
        .{ -1.0, 5.0, 44100.0 },
        .{ 1e6, 5.0, 44100.0 },
    };
    for (cases) |c| {
        var s = ParamSmoother.init(c[0], c[1], c[2]);
        s.set_target(1.0);
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            const val = s.next();
            try std.testing.expect(!std.math.isNan(val));
            try std.testing.expect(!std.math.isInf(val));
        }
    }
}
