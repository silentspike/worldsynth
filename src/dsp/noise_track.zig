//! The noise follows the key (noise_keytrack, #540).
//!
//! Noise has no pitch: "keytrack" here is its brightness. A low-pass of the
//! second order (Butterworth, the state-variable filter of Zavalishin with
//! f64 integrators) whose corner follows the note: at 0 there is no filter,
//! at 1 the corner lies at 16 times the note's frequency (C2 1.0 kHz, C4
//! 4.2 kHz, A4 7.0 kHz; from C7 on it is open), between the two from 20 kHz
//! in equal steps of the logarithm. A low key gives a darker noise, a high
//! one a brighter, as a recorded noise played slower or faster does.
//!
//! What the filter takes is given back as level, by the colour of the noise:
//! white noise loses power in proportion to its band, pink by the logarithm
//! of it, brown hardly any. The gain is worked out from the filter's own
//! curve and the noise's spectrum, so that every key and every colour comes
//! out at the level the noise has without the filter.

const std = @import("std");

/// Where the corner lies at the full amount: this many times the note.
pub const NOTE_MULTIPLE: f64 = 16.0;
/// The corner at no amount, and the highest the filter is in at all.
pub const OPEN_HZ: f64 = 20_000.0;
/// The highest corner, as a share of the sample rate (the filter's curve is
/// the analog one warped; above this it would be nearly open anyway).
const HIGHEST_SHARE: f64 = 0.45;
/// The highpass of the coloured noises (osc_sine_noise.INFRASONIC_CUTOFF_HZ).
const INFRASONIC_HZ: f64 = 10.0;

pub const Color = enum(u8) { white = 0, pink = 1, brown = 2 };

/// The corner for a note of `note_hz` at `amount` in [0, 1]; null where no
/// filter is in (no amount, or a corner at or above OPEN_HZ).
pub fn corner_of(note_hz: f64, amount: f64, sample_rate: f64) ?f64 {
    if (!(amount > 0.0)) return null;
    const a = @min(amount, 1.0);
    const fc = std.math.pow(f64, OPEN_HZ, 1.0 - a) * std.math.pow(f64, NOTE_MULTIPLE * note_hz, a);
    if (!(fc < OPEN_HZ)) return null;
    return @min(fc, HIGHEST_SHARE * sample_rate);
}

/// The power the noise of `color` keeps through the low-pass at `fc`, as a
/// share of what it has without it: its spectrum (flat, 1/f, 1/f², each
/// above the second-order highpass at 10 Hz of the coloured ones) times the
/// filter's curve, summed on a logarithmic grid from 1 Hz to half the rate.
pub fn kept_power(color: Color, fc: f64, sample_rate: f64) f64 {
    const points = 512;
    const lo: f64 = 1.0;
    const hi = 0.5 * sample_rate;
    const step = @log(hi / lo) / @as(f64, points);
    const wc = @tan(std.math.pi * fc / sample_rate);
    var all: f64 = 0.0;
    var kept: f64 = 0.0;
    for (0..points) |i| {
        const f = lo * @exp((@as(f64, @floatFromInt(i)) + 0.5) * step);
        // d(log f): the density a hertz times f.
        const psd: f64 = switch (color) {
            .white => f,
            .pink => 1.0,
            .brown => 1.0 / f,
        };
        const hp: f64 = if (color == .white) 1.0 else blk: {
            const r = f / INFRASONIC_HZ;
            break :blk (r * r * r * r) / (1.0 + r * r * r * r);
        };
        // The Butterworth low-pass, bilinear: the analog curve at the warped frequency.
        const w = @tan(std.math.pi * f / sample_rate) / wc;
        const lp = 1.0 / (1.0 + w * w * w * w);
        all += psd * hp;
        kept += psd * hp * lp;
    }
    return kept / all;
}

/// The filter of one noise stream.
pub const Filter = struct {
    ic1: f64 = 0.0,
    ic2: f64 = 0.0,

    /// The low-pass on `out` in place, its level given back by `gain`.
    pub fn process(self: *Filter, c: Coeffs, out: []f32) void {
        var s1 = self.ic1;
        var s2 = self.ic2;
        for (out) |*y| {
            const x: f64 = y.*;
            const hp = (x - c.gk * s1 - s2) * c.a1;
            const v1 = c.g * hp;
            const bp = v1 + s1;
            s1 = bp + v1;
            const v2 = c.g * bp;
            const lp = v2 + s2;
            s2 = lp + v2;
            y.* = @floatCast(lp * c.gain);
        }
        self.ic1 = s1;
        self.ic2 = s2;
    }
};

pub const Coeffs = struct {
    g: f64,
    gk: f64,
    a1: f64,
    gain: f64,

    pub fn of(fc: f64, color: Color, sample_rate: f64) Coeffs {
        const g = @tan(std.math.pi * fc / sample_rate);
        const k = std.math.sqrt2; // 1 / Q, Q = 1 / sqrt(2)
        return .{ .g = g, .gk = g + k, .a1 = 1.0 / (1.0 + g * (g + k)), .gain = 1.0 / @sqrt(kept_power(color, fc, sample_rate)) };
    }
};

/// What a voice keeps: the coefficients for its note, amount and colour
/// (worked out again only when one of them changes), and a filter for each
/// of its noise streams.
pub fn Voice(comptime streams: usize) type {
    return struct {
        const Self = @This();
        filters: [streams]Filter = .{Filter{}} ** streams,
        note_hz: f64 = 0.0,
        amount: f64 = 0.0,
        color: Color = .white,
        rate: f64 = 0.0,
        coeffs: ?Coeffs = null,

        /// At a note's start: the filters empty.
        pub fn note_start(self: *Self) void {
            self.filters = .{Filter{}} ** streams;
        }

        /// The coefficients for this block; null: no filter.
        pub fn coeffs_for(self: *Self, note_hz: f64, amount: f64, color: Color, sample_rate: f64) ?Coeffs {
            if (note_hz != self.note_hz or amount != self.amount or color != self.color or sample_rate != self.rate) {
                self.note_hz = note_hz;
                self.amount = amount;
                self.color = color;
                self.rate = sample_rate;
                self.coeffs = if (corner_of(note_hz, amount, sample_rate)) |fc| Coeffs.of(fc, color, sample_rate) else null;
            }
            return self.coeffs;
        }
    };
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "noise keytrack: the corner is 16 times the note at 1, none at 0, between from 20 kHz in equal steps of the logarithm" {
    try testing.expectEqual(@as(?f64, null), corner_of(261.63, 0.0, 48_000.0));
    try testing.expectApproxEqRel(@as(f64, 16.0 * 65.406), corner_of(65.406, 1.0, 48_000.0).?, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 16.0 * 440.0), corner_of(440.0, 1.0, 48_000.0).?, 1e-12);
    // Half way: the geometric mean of 20 kHz and 16 times the note.
    try testing.expectApproxEqRel(@sqrt(20_000.0 * 16.0 * 65.406), corner_of(65.406, 0.5, 48_000.0).?, 1e-12);
    // C7 and above: open.
    try testing.expectEqual(@as(?f64, null), corner_of(2093.0, 1.0, 48_000.0));
}

test "noise keytrack: white noise through the filter keeps its level, and its centre of power rises an octave an octave" {
    const rate: f64 = 48_000.0;
    const n = 1 << 16;
    const spectrum = @import("utilities/spectrum.zig");
    const re = try testing.allocator.alloc(f64, n);
    defer testing.allocator.free(re);
    const im = try testing.allocator.alloc(f64, n);
    defer testing.allocator.free(im);
    var buf: [n]f32 = undefined;
    var centres: [4]f64 = undefined;
    std.debug.print("\n", .{});
    // C1 to C4, corners 0.5 to 4.2 kHz. A second-order low-pass lets a
    // good part of its power through well above its corner, and half the
    // sample rate cuts that off: with a corner at 8.4 kHz (C5) the centre
    // rises 0.86 of an octave from C4, by the end of the band, not the filter.
    for ([_]f64{ 32.703, 65.406, 130.81, 261.63 }, 0..) |note, k| {
        var rng = std.Random.DefaultPrng.init(0x5EED + k);
        const r = rng.random();
        var plain: f64 = 0.0;
        for (&buf) |*x| {
            x.* = r.float(f32) * 2.0 - 1.0;
            plain += @as(f64, x.*) * x.*;
        }
        var v = Voice(1){};
        const c = v.coeffs_for(note, 1.0, .white, rate).?;
        // Settle, then measure.
        var settle: [4096]f32 = undefined;
        for (&settle) |*x| x.* = r.float(f32) * 2.0 - 1.0;
        v.filters[0].process(c, &settle);
        v.filters[0].process(c, &buf);
        var sq: f64 = 0.0;
        for (buf, 0..) |x, i| {
            sq += @as(f64, x) * x;
            re[i] = x;
            im[i] = 0.0;
        }
        spectrum.transform(re, im);
        var num: f64 = 0.0;
        var den: f64 = 0.0;
        for (1..n / 2) |b| {
            const p = re[b] * re[b] + im[b] * im[b];
            num += @as(f64, @floatFromInt(b)) * p;
            den += p;
        }
        centres[k] = num / den * rate / @as(f64, n);
        const level_db = 10.0 * @log10(sq / plain);
        std.debug.print("    [#540] white noise, note {d:.1} Hz: corner {d:.0} Hz, level {d:.3} dB, centre of power {d:.0} Hz\n", .{ note, 16.0 * note, level_db, centres[k] });
        try testing.expect(@abs(level_db) < 0.5);
    }
    for (1..4) |k| {
        const octaves = std.math.log2(centres[k] / centres[k - 1]);
        try testing.expect(@abs(octaves - 1.0) < 0.1);
    }
}

test "noise keytrack: the gain for pink and brown follows their spectra (brown keeps nearly all of its power)" {
    const rate: f64 = 48_000.0;
    const white = kept_power(.white, 1046.5, rate);
    const pink = kept_power(.pink, 1046.5, rate);
    const brown = kept_power(.brown, 1046.5, rate);
    try testing.expect(white < pink and pink < brown);
    try testing.expect(brown > 0.95);
    // White: about the filter's noise bandwidth (1.11 times the corner) over the band.
    try testing.expectApproxEqRel(@as(f64, 1.1107 * 1046.5 / 24_000.0), white, 0.03);
}
