const std = @import("std");

// The half-band FIR of the master EQ's way to twice the sample rate and
// back (#483): 95 taps, equiripple, its passband to 20 kHz at 44.1 kHz.
// Up and down again it is within 0.005 dB of flat to 20 kHz at 44.1 and
// 48 kHz, its stop band (from 24.1 kHz at 44.1) 71 dB down, so an image
// through both is some 140 dB down; and it is exactly LATENCY (47)
// samples late at every frequency (linear phase). The voice's 47-tap FIR
// (utilities/oversampling.zig) loses 2.1 dB at 20 kHz there (0.58 at 19),
// which a filter that is in the signal whenever a band is in use cannot.
//
// The taps come from a model of its own (#483): lengths compared first, then
// this table of 95 taps made with scipy's remez over 0..20 kHz
// and 24.1..44.1 kHz at 88.2 kHz, the taps at an even distance from the
// middle set to 0, the middle to 0.5, the rest scaled to sum to 0.5.
//
// Polyphase, both channels in one vector: up, a sample x gives an early
// sample 2 sum h[2j] x[m-j] and a late one x[m-23] exactly (the only odd
// tap of the zero-stuffed signal is the middle); down, an early and a late
// sample give sum h[2j] e[m-j] + 0.5 l[m-24]. The even taps are symmetric
// (h[2j] = h[94-2j]): 24 products a direction.

pub const V2 = @Vector(2, f64);

/// h[0], h[2], .., h[46]: the first half of the even taps (the second
/// mirrors it), from fir-table.py 95.
pub const TAPS = [_]f64{
    -0.00014229997842171547,
    0.0001900121073104215,
    -0.0003108114774072053,
    0.0004799103034537853,
    -0.0007056540014973349,
    0.0010033872939767667,
    -0.001384891397790442,
    0.001868778040638798,
    -0.0024710077524837584,
    0.0032151409697413575,
    -0.00412378542223311,
    0.005229600923088051,
    -0.006568079755885901,
    0.00819129088046671,
    -0.010164738141470803,
    0.012588642594628222,
    -0.015608924851751369,
    0.019467124638480847,
    -0.024574779408755718,
    0.03171930852121152,
    -0.042586563932723885,
    0.061580262825373336,
    -0.10485990234551933,
    0.31796797936757065,
};

/// Taps of the full filter, and its middle.
pub const LENGTH: usize = 95;
const MIDDLE: usize = (LENGTH - 1) / 2;
/// Samples (at the base rate) the way up and down is late.
pub const LATENCY: u32 = MIDDLE;
/// Even taps: x[m] .. x[m-47].
const EVEN: usize = MIDDLE + 1;
/// The rings hold each sample twice, RING apart, so that the last EVEN lie
/// in a row wherever the newest is.
const RING: usize = 64;

comptime {
    if (TAPS.len * 2 != EVEN) @compileError("half-band taps and length disagree");
    if (MIDDLE % 2 != 1) @compileError("the middle tap must be at an odd place");
    if (RING < EVEN) @compileError("half-band ring too short");
}

fn splat(v: f64) V2 {
    return @splat(v);
}

/// The way up and down for two channels.
pub const Pair = struct {
    const Self = @This();

    /// The input at the base rate (for the early sample and the late one).
    in: [2 * RING]V2 = [_]V2{splat(0.0)} ** (2 * RING),
    in_at: usize = 0,
    /// The early samples coming down.
    early: [2 * RING]V2 = [_]V2{splat(0.0)} ** (2 * RING),
    early_at: usize = 0,
    /// The late samples coming down (0.5 of the one MIDDLE/2 + 1 back).
    late: [2 * RING]V2 = [_]V2{splat(0.0)} ** (2 * RING),
    late_at: usize = 0,

    inline fn put(ring: *[2 * RING]V2, at: *usize, v: V2) []const V2 {
        const i = at.*;
        ring[i] = v;
        ring[i + RING] = v;
        at.* = if (i + 1 == RING) 0 else i + 1;
        // The newest is at i + RING, the oldest of the EVEN EVEN-1 before.
        return ring[i + RING + 1 - EVEN .. i + RING + 1];
    }

    /// The even taps over the last EVEN samples (oldest first).
    inline fn even(row: []const V2) V2 {
        var sum = splat(0.0);
        inline for (0..TAPS.len) |j| {
            // h[2j] pairs the sample j back with the one MIDDLE - j back.
            sum += splat(TAPS[j]) * (row[EVEN - 1 - j] + row[j]);
        }
        return sum;
    }

    /// A sample up to twice the rate: the early and the late one.
    pub inline fn up(self: *Self, x: V2) [2]V2 {
        const row = put(&self.in, &self.in_at, x);
        // x[m - (MIDDLE - 1)/2]: the row's oldest is x[m - MIDDLE].
        return .{ splat(2.0) * even(row), row[EVEN - 1 - (MIDDLE - 1) / 2] };
    }

    /// An early and a late sample down to the base rate.
    pub inline fn down(self: *Self, early: V2, late: V2) V2 {
        const row = put(&self.early, &self.early_at, early);
        const lates = put(&self.late, &self.late_at, late);
        return even(row) + splat(0.5) * lates[EVEN - 1 - (MIDDLE + 1) / 2];
    }

    pub fn reset(self: *Self) void {
        self.* = .{};
    }
};

test "the polyphase pair is the zero-stuffed filter up and down, and an impulse comes out LATENCY late" {
    // The full 95 taps written out from TAPS, the signal zero-stuffed,
    // filtered, filtered again and decimated, against Pair.
    var h = [_]f64{0.0} ** LENGTH;
    for (TAPS, 0..) |t, j| {
        h[2 * j] = t;
        h[LENGTH - 1 - 2 * j] = t;
    }
    h[MIDDLE] = 0.5;
    var sum: f64 = 0.0;
    for (h) |t| sum += t;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), sum, 1e-12);
    const n = 300;
    var x: [n]f64 = undefined;
    var rng = std.Random.DefaultPrng.init(483);
    for (&x) |*v| v.* = rng.random().float(f64) - 0.5;
    x[0] = 1.0;
    var u = [_]f64{0.0} ** (2 * n);
    for (x, 0..) |v, m| u[2 * m] = 2.0 * v;
    var w = [_]f64{0.0} ** (2 * n);
    for (&w, 0..) |*o, i| {
        for (h, 0..) |t, k| if (k <= i) {
            o.* += t * u[i - k];
        };
    }
    var pair: Pair = .{};
    var worst: f64 = 0.0;
    for (0..n) |m| {
        var direct: f64 = 0.0;
        for (h, 0..) |t, k| if (k <= 2 * m) {
            direct += t * w[2 * m - k];
        };
        const ud = pair.up(.{ x[m], -x[m] });
        const y = pair.down(ud[0], ud[1]);
        worst = @max(worst, @max(@abs(y[0] - direct), @abs(y[1] + direct)));
    }
    std.debug.print("\n[#483] EQ half-band: polyphase off the zero-stuffed filter by {e}\n", .{worst});
    try std.testing.expect(worst < 1e-12);
    // An impulse alone: its loudest sample LATENCY after it.
    var lone: Pair = .{};
    var loudest: usize = 0;
    var top: f64 = 0.0;
    for (0..200) |m| {
        const ud = lone.up(splat(if (m == 0) 1.0 else 0.0));
        const y = lone.down(ud[0], ud[1])[0];
        if (@abs(y) > top) {
            top = @abs(y);
            loudest = m;
        }
    }
    try std.testing.expectEqual(@as(usize, LATENCY), loudest);
}
