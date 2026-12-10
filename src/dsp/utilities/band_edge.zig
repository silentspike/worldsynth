const std = @import("std");
const V2 = @import("halfband.zig").V2;

// ── A low-pass that closes at half the sample rate ───────────────
// It runs at twice the sample rate. A half-band filter (halfband.zig) is
// symmetric about half the rate: it is 3 dB down there, and what lies just
// above comes through in part. For a signal that goes on that is above what
// is heard. Where the wave between the samples counts it is not: a partial
// that has folded lies, at the samples, where it has folded to, and half
// way between them as if it had not, so the points at twice the rate are
// not the wave a converter makes. And at 44.1 kHz the half-band filter
// passes 24.1 kHz 44 dB down, which folds to 20.
//
// This one passes to 20 kHz at 44.1 and stops below half the rate: its
// output at twice the rate is the wave, and every second point of it the
// signal at the rate. Elliptic, order 13, from docs/models/band_edge.py; an
// elliptic low-pass of odd order is half the sum of two all-passes, here of
// a first-order section and three of the second order, and of three.
//
// 99 dB down, not 89, for what stands behind it: a shaper driven 15 times
// lifts what is left of a mirror image by up to 23 dB before it bends it.

const V4 = @Vector(4, f64);

/// A row a pair of sections, one of each branch: c1 of both, c2 of both, of
/// (c2 + c1 z⁻¹ + z⁻²) / (1 + c1 z⁻¹ + c2 z⁻²).
const SECTIONS = [3][2][2]f64{
    .{ .{ -0.6689812393935913, -0.8461982210420862 }, .{ 0.4761896663383934, 0.2939548684000854 } },
    .{ .{ -0.3611319360429734, -0.4907176097868599 }, .{ 0.8040855224606275, 0.6623185315362444 } },
    .{ .{ -0.2534793055609614, -0.2850684653504931 }, .{ 0.9696086261595085, 0.9007712302160031 } },
};
const REAL_POLE: f64 = 0.4622973218388542;

/// Left and right.
pub const BandEdge = struct {
    first: [3]V4 = .{@as(V4, @splat(0.0))} ** 3,
    second: [3]V4 = .{@as(V4, @splat(0.0))} ** 3,
    alone: V2 = @splat(0.0),

    /// One sample at twice the rate.
    pub inline fn run(self: *BandEdge, x: V2) V2 {
        var both: V4 = std.simd.join(x, x);
        inline for (SECTIONS, 0..) |section, i| {
            const c1: V4 = comptime .{ section[0][0], section[0][0], section[0][1], section[0][1] };
            const c2: V4 = comptime .{ section[1][0], section[1][0], section[1][1], section[1][1] };
            const y = c2 * both + self.first[i];
            self.first[i] = c1 * (both - y) + self.second[i];
            self.second[i] = both - c2 * y;
            both = y;
        }
        const one = std.simd.extract(both, 0, 2);
        const pole: V2 = @splat(REAL_POLE);
        const last = self.alone - pole * one;
        self.alone = one + pole * last;
        return (last + std.simd.extract(both, 2, 2)) * @as(V2, @splat(0.5));
    }
};

// ── Tests ────────────────────────────────────────────────────────

test "band edge: 20 kHz at 44.1 kHz within 0.01 dB, half the rate and all above it 99 dB down" {
    // The answer to one sample, long enough to have died away.
    const N = 8192;
    var filter = BandEdge{};
    var answer: [N]f64 = undefined;
    for (&answer, 0..) |*a, n| a.* = filter.run(@splat(if (n == 0) 1.0 else 0.0))[1];
    var rest: f64 = 0.0;
    for (answer[N - 256 ..]) |a| rest = @max(rest, @abs(a));
    try std.testing.expect(rest < 1.0e-12);
    var off: f64 = 0.0;
    var through: f64 = -200.0;
    for (0..801) |k| {
        const share = @as(f64, @floatFromInt(k)) / 800.0; // of the sample rate
        if (share > 20_000.0 / 44_100.0 and share < 0.5) continue;
        const w = std.math.pi * share;
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (answer, 0..) |a, n| {
            re += a * @cos(w * @as(f64, @floatFromInt(n)));
            im -= a * @sin(w * @as(f64, @floatFromInt(n)));
        }
        const level = 10.0 * @log10(re * re + im * im + 1.0e-30);
        if (share < 0.5) off = @max(off, @abs(level)) else through = @max(through, level);
    }
    std.debug.print("\nband edge: within {d:.5} dB to 20 kHz at 44.1, {d:.2} dB from half the rate up\n", .{ off, through });
    try std.testing.expect(off < 0.01);
    try std.testing.expect(through < -99.0);
}
