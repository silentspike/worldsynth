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

/// The shelf of BS.1770 at `rate`.
pub fn shelf(rate: f64) Biquad {
    const f0 = 1681.974450955533;
    const gain_db = 3.999843853973347;
    const q = 0.7071752369554196;
    const k = @tan(std.math.pi * f0 / rate);
    const vh = std.math.pow(f64, 10.0, gain_db / 20.0);
    const vb = std.math.pow(f64, vh, 0.4996667741545416);
    const a0 = 1.0 + k / q + k * k;
    return .{
        .b = .{ (vh + vb * k / q + k * k) / a0, 2.0 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0 },
        .a = .{ 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0 },
    };
}

/// The high-pass (RLB) of BS.1770 at `rate`.
pub fn highpass(rate: f64) Biquad {
    const f0 = 38.13547087602444;
    const q = 0.5003270373238773;
    const k = @tan(std.math.pi * f0 / rate);
    const a0 = 1.0 + k / q + k * k;
    return .{ .b = .{ 1.0, -2.0, 1.0 }, .a = .{ 2.0 * (k * k - 1.0) / a0, (1.0 - k / q + k * k) / a0 } };
}

/// The two stages together: the power weight of a component at `hz`.
pub const Weighting = struct {
    shelf: Biquad,
    highpass: Biquad,
    rate: f64,

    pub fn init(rate: f64) Weighting {
        return .{ .shelf = shelf(rate), .highpass = highpass(rate), .rate = rate };
    }

    pub fn power_at(self: Weighting, hz: f64) f64 {
        return self.shelf.power_at(hz, self.rate) * self.highpass.power_at(hz, self.rate);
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
