const std = @import("std");

// ── K-weighting (ITU-R BS.1770-4) ──────────────────────────────────────
// The weighting a loudness in LUFS is measured with: a high shelf of about
// +4 dB above 1.5 kHz (the head) and a high-pass at 38 Hz (RLB), designed
// for any rate from the analog prototypes as in BS.1770 (the coefficients
// of its tables are those at 48 kHz). Used where an engine is brought to a
// loudness, not to a level: a formant voice and a saw of one RMS differ in
// loudness by where their power lies.

pub const Biquad = struct {
    b: [3]f64,
    a: [2]f64,

    /// |H(e^{jw})|^2 at `hz`.
    pub fn power_at(self: Biquad, hz: f64, rate: f64) f64 {
        const w = 2.0 * std.math.pi * hz / rate;
        const c1 = @cos(w);
        const s1 = @sin(w);
        const c2 = @cos(2.0 * w);
        const s2 = @sin(2.0 * w);
        const nr = self.b[0] + self.b[1] * c1 + self.b[2] * c2;
        const ni = -(self.b[1] * s1 + self.b[2] * s2);
        const dr = 1.0 + self.a[0] * c1 + self.a[1] * c2;
        const di = -(self.a[0] * s1 + self.a[1] * s2);
        return (nr * nr + ni * ni) / (dr * dr + di * di);
    }
};

const SHELF_HZ = 1681.974450955533;
const SHELF_Q = 0.7071752369554196;
const SHELF_VH = std.math.pow(f64, 10.0, 3.999843853973347 / 20.0);
const SHELF_VB = std.math.pow(f64, SHELF_VH, 0.4996667741545416);
const HIGHPASS_HZ = 38.13547087602444;
const HIGHPASS_Q = 0.5003270373238773;

/// The shelf of BS.1770 at `rate`.
pub fn shelf(rate: f64) Biquad {
    const q = SHELF_Q;
    const k = @tan(std.math.pi * SHELF_HZ / rate);
    const vh = SHELF_VH;
    const vb = SHELF_VB;
    const a0 = 1.0 + k / q + k * k;
    return .{
        .b = .{ (vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0 },
        .a = .{ 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0 },
    };
}

/// The high-pass (RLB) of BS.1770 at `rate`.
pub fn highpass(rate: f64) Biquad {
    const q = HIGHPASS_Q;
    const k = @tan(std.math.pi * HIGHPASS_HZ / rate);
    const a0 = 1.0 + k / q + k * k;
    return .{ .b = .{ 1.0, -2.0, 1.0 }, .a = .{ 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0 } };
}

/// The two stages together: the power weight of a component at `hz`.
pub const Weighting = struct {
    shelf: Biquad,
    highpass: Biquad,
    rate: f64,
    /// tan(pi f0 / rate) of the two stages.
    shelf_k: f64,
    highpass_k: f64,

    pub fn init(rate: f64) Weighting {
        return .{
            .shelf = shelf(rate),
            .highpass = highpass(rate),
            .rate = rate,
            .shelf_k = @tan(std.math.pi * SHELF_HZ / rate),
            .highpass_k = @tan(std.math.pi * HIGHPASS_HZ / rate),
        };
    }

    pub fn power_at(self: Weighting, hz: f64) f64 {
        return self.shelf.power_at(hz, self.rate) * self.highpass.power_at(hz, self.rate);
    }

    /// The same for a vector of `t` = tan(pi hz / rate), the variable of the
    /// bilinear transform: there each stage is its analog prototype, a
    /// fraction without a sine. For sums over many components.
    pub inline fn power_of_tan(self: Weighting, comptime V: type, t: V) V {
        const one: V = @splat(1.0);
        const t2 = t * t;
        const s = t2 * @as(V, @splat(@floatCast(1.0 / (self.shelf_k * self.shelf_k))));
        const high = one - @as(V, @splat(@floatCast(SHELF_VH))) * s;
        const shelf_under = one - s;
        const shelf_power = (high * high + @as(V, @splat(@floatCast(SHELF_VB * SHELF_VB / (SHELF_Q * SHELF_Q)))) * s) /
            (shelf_under * shelf_under + @as(V, @splat(@floatCast(1.0 / (SHELF_Q * SHELF_Q)))) * s);
        const h = t2 * @as(V, @splat(@floatCast(1.0 / (self.highpass_k * self.highpass_k))));
        const under = one - h;
        // BS.1770 leaves the high-pass its gain (its b are 1, -2, 1).
        const gain = 1.0 + self.highpass_k / HIGHPASS_Q + self.highpass_k * self.highpass_k;
        const highpass_power = @as(V, @splat(@floatCast(gain * gain))) * h * h /
            (under * under + @as(V, @splat(@floatCast(1.0 / (HIGHPASS_Q * HIGHPASS_Q)))) * h);
        return shelf_power * highpass_power;
    }
};

test "k-weighting: the shelf's gain and the high-pass, as BS.1770 gives them" {
    const w48 = Weighting.init(48000.0);
    // BS.1770's coefficients at 48 kHz (table 1 and 2) give these.
    const s = shelf(48000.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1.53512485958697), s.b[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -1.69065929318241), s.a[0], 1e-9);
    const h = highpass(48000.0);
    try std.testing.expectApproxEqAbs(@as(f64, -1.99004745483398), h.a[0], 1e-9);
    // About 0 dB at 1 kHz, +4 dB high up, falling under 38 Hz.
    const db = struct {
        fn f(x: f64) f64 {
            return 10.0 * std.math.log10(x);
        }
    }.f;
    try std.testing.expectApproxEqAbs(@as(f64, 0.69), db(w48.power_at(1000.0)), 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), db(w48.power_at(10000.0)), 0.2);
    try std.testing.expect(db(w48.power_at(20.0)) < -6.0);
    // The same curve at 44.1 kHz.
    const w44 = Weighting.init(44100.0);
    try std.testing.expectApproxEqAbs(db(w48.power_at(3000.0)), db(w44.power_at(3000.0)), 0.05);
}

test "k-weighting: in the tangent of half the angle it is the same weight, at every rate up to 20 kHz" {
    const V = @Vector(4, f64);
    var worst: f64 = 0.0;
    for ([_]f64{ 22050.0, 44100.0, 48000.0, 96000.0, 192000.0 }) |rate| {
        const w = Weighting.init(rate);
        var hz: f64 = 10.0;
        while (hz * 1.06 * 1.06 * 1.06 < @min(20000.0, 0.45 * rate)) : (hz *= 1.06 * 1.06 * 1.06 * 1.06) {
            const at = [4]f64{ hz, hz * 1.06, hz * 1.06 * 1.06, hz * 1.06 * 1.06 * 1.06 };
            var t: [4]f64 = undefined;
            for (at, &t) |f, *x| x.* = @tan(std.math.pi * f / rate);
            const got: [4]f64 = w.power_of_tan(V, t);
            for (at, got) |f, p| worst = @max(worst, @abs(p / w.power_at(f) - 1.0));
        }
    }
    std.debug.print("\n[k-weighting] the two ways apart by at most {d:.12} of the weight\n", .{worst});
    // At 10 Hz the sines of the other way leave 1 - cos(w) of 1e-9 at the
    // highest rate, squared: its own rounding is 1e-7 of the weight there.
    try std.testing.expect(worst < 1e-6);
}
