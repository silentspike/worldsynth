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
// Two of them, as 13 poles give either more depth or a flatter way to 20 kHz.

const V4 = @Vector(4, f64);

pub const Design = struct {
    /// A row a pair of sections, one of each branch: c1 of both, c2 of both, of
    /// (c2 + c1 z⁻¹ + z⁻²) / (1 + c1 z⁻¹ + c2 z⁻²).
    sections: [3][2][2]f64,
    real_pole: f64,
};

/// 99 dB down, within 0.01 dB to 20 kHz. For a shaper driven 15 times: it
/// lifts what is left of a mirror image by up to 23 dB before it bends it.
pub const DEEP = Design{
    .sections = .{
        .{ .{ -0.6689812393935913, -0.8461982210420862 }, .{ 0.4761896663383934, 0.2939548684000854 } },
        .{ .{ -0.3611319360429734, -0.4907176097868599 }, .{ 0.8040855224606275, 0.6623185315362444 } },
        .{ .{ -0.2534793055609614, -0.2850684653504931 }, .{ 0.9696086261595085, 0.9007712302160031 } },
    },
    .real_pole = 0.4622973218388542,
};

/// 89 dB down, within 0.002 dB to 20 kHz. For the output stage, which the
/// whole sound goes through twice and which is measured against its curve.
pub const FLAT = Design{
    .sections = .{
        .{ .{ -0.5234776183764002, -0.6435134489120630 }, .{ 0.4024553852898198, 0.2057591274492640 } },
        .{ .{ -0.3069805940514721, -0.3993006126041627 }, .{ 0.7709514070178671, 0.6093105544893168 } },
        .{ .{ -0.2305240066717360, -0.2523597031835254 }, .{ 0.9640300381407884, 0.8831778225075975 } },
    },
    .real_pole = 0.3477700852752590,
};

/// Left and right.
pub fn BandEdge(comptime design: Design) type {
    return struct {
        const Self = @This();

        first: [3]V4 = .{@as(V4, @splat(0.0))} ** 3,
        second: [3]V4 = .{@as(V4, @splat(0.0))} ** 3,
        alone: V2 = @splat(0.0),

        /// One sample at twice the rate.
        pub inline fn run(self: *Self, x: V2) V2 {
            var both: V4 = std.simd.join(x, x);
            inline for (design.sections, 0..) |section, i| {
                const c1: V4 = comptime .{ section[0][0], section[0][0], section[0][1], section[0][1] };
                const c2: V4 = comptime .{ section[1][0], section[1][0], section[1][1], section[1][1] };
                const y = c2 * both + self.first[i];
                self.first[i] = c1 * (both - y) + self.second[i];
                self.second[i] = both - c2 * y;
                both = y;
            }
            const one = std.simd.extract(both, 0, 2);
            const pole: V2 = @splat(design.real_pole);
            const last = self.alone - pole * one;
            self.alone = one + pole * last;
            return (last + std.simd.extract(both, 2, 2)) * @as(V2, @splat(0.5));
        }
    };
}

// ── Tests ────────────────────────────────────────────────────────

test "band edge: 20 kHz at 44.1 kHz within 0.01 dB and 99 dB down from half the rate up, or within 0.002 and 89" {
    try hold_to(DEEP, 0.01, -99.0);
    try hold_to(FLAT, 0.002, -89.0);
}

fn hold_to(comptime design: Design, flat_db: f64, stop_db: f64) !void {
    // The answer to one sample, long enough to have died away.
    const N = 8192;
    var filter = BandEdge(design){};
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
    try std.testing.expect(off < flat_db);
    try std.testing.expect(through < stop_db);
}

test "band edge: a quiet signal leaves as loud as through the half-band filter, within 0.002 dB to 20 kHz at 44.1 and 48" {
    const halfband = @import("halfband.zig");
    const N = 4096;
    const quiet = 1.0e-3;
    // Both answers to one quiet sample at twice the rate. The half-band
    // filter gives every second point: the answer to the earlier sample of a
    // pair is its even half, the one to the later its odd half.
    var edge = BandEdge(FLAT){};
    var new: [N]f64 = undefined;
    for (&new, 0..) |*a, n| a.* = edge.run(@splat(if (n == 0) quiet else 0.0))[0];
    var old = [_]f64{0.0} ** N;
    var earlier = halfband.Halfband(halfband.FIRST){};
    var later = halfband.Halfband(halfband.FIRST){};
    for (0..N / 2) |k| {
        const one: V2 = @splat(if (k == 0) quiet else 0.0);
        const none: V2 = @splat(0.0);
        old[2 * k] = earlier.down(one, none)[0];
        const y = later.down(none, one)[0];
        if (k > 0) old[2 * k - 1] = y;
    }
    for ([_]f64{ 44_100.0, 48_000.0 }) |rate| {
        var off: f64 = 0.0;
        for (1..401) |k| {
            const w = std.math.pi * 20_000.0 * @as(f64, @floatFromInt(k)) / 400.0 / rate;
            var level: [2]f64 = undefined;
            for ([_]*const [N]f64{ &new, &old }, &level) |answer, *l| {
                var re: f64 = 0.0;
                var im: f64 = 0.0;
                for (answer, 0..) |a, n| {
                    re += a * @cos(w * @as(f64, @floatFromInt(n)));
                    im -= a * @sin(w * @as(f64, @floatFromInt(n)));
                }
                l.* = 10.0 * @log10((re * re + im * im) / (quiet * quiet));
            }
            // Both hold the signal: two silent ones are alike too.
            try std.testing.expect(level[0] > -0.1 and level[1] > -0.1);
            off = @max(off, @abs(level[0] - level[1]));
        }
        std.debug.print("\nband edge: at {d} Hz within {d:.5} dB of the half-band filter to 20 kHz\n", .{ rate, off });
        try std.testing.expect(off < 0.002);
    }
}
