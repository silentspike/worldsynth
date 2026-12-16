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
//!
//! Where the amount, the note or the colour moves, the corner and the level
//! go there over the block in equal steps of the logarithm; in and out the
//! filter goes by a cross-fade with the noise as it is.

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

/// The grid kept_power sums on: equal steps of the logarithm of the warped
/// frequency tan(pi * share), the bilinear transform's, where the filter's
/// curve is one shape for every corner and half the rate lies at infinity:
/// the sum closes on the integral exponentially with the points. As shares
/// of the rate, so that one table does for every rate.
const GRID = 64;
const LANES = 4;
const Grid = struct {
    share: [GRID]f64,
    warped: [GRID]f64,
    /// d(log f) at the point, in steps of the grid.
    weight: [GRID]f64,
};
const grid: Grid = blk: {
    @setEvalBranchQuota(200_000);
    var g: Grid = undefined;
    // From a seventh of a hertz at 192 kHz to where white noise has 1/10000 of its power left.
    const lo = -13.0;
    const step = (9.0 - lo) / @as(f64, GRID);
    for (0..GRID) |i| {
        const t = @exp(lo + (@as(f64, i) + 0.5) * step);
        g.warped[i] = t;
        g.share[i] = std.math.atan(t) / std.math.pi;
        g.weight[i] = t / ((1.0 + t * t) * std.math.pi * g.share[i]);
    }
    break :blk g;
};

/// The power the noise of `color` keeps through the low-pass at `fc`, as a
/// share of what it has without it: its spectrum (flat, 1/f, 1/f², each
/// above the second-order highpass at 10 Hz of the coloured ones) times the
/// filter's curve, summed on `grid`. A moving amount asks for it once a
/// block and voice.
pub fn kept_power(color: Color, fc: f64, sample_rate: f64) f64 {
    const V = @Vector(LANES, f64);
    const one: V = @splat(1.0);
    const wc: V = @splat(1.0 / @tan(std.math.pi * fc / sample_rate));
    const per_corner: V = @splat(sample_rate / INFRASONIC_HZ);
    var all: V = @splat(0.0);
    var kept: V = @splat(0.0);
    var i: usize = 0;
    while (i < GRID) : (i += LANES) {
        const f: V = grid.share[i..][0..LANES].*;
        const warped: V = grid.warped[i..][0..LANES].*;
        // The highpass of the coloured noises.
        const r = f * per_corner;
        const r4 = r * r * r * r;
        // d(log f): the density a hertz times f.
        const density: V = switch (color) {
            .white => f,
            .pink => r4 / (one + r4),
            .brown => r4 / ((one + r4) * f),
        };
        // The Butterworth low-pass, bilinear: the analog curve at the warped frequency.
        const w = warped * wc;
        const w2 = w * w;
        const part = density * @as(V, grid.weight[i..][0..LANES].*);
        all += part;
        kept += part / (one + w2 * w2);
    }
    return @reduce(.Add, kept) / @reduce(.Add, all);
}

pub const Coeffs = struct {
    g: f64,
    gk: f64,
    a1: f64,
    gain: f64,

    pub fn of(fc: f64, color: Color, sample_rate: f64) Coeffs {
        const g = @tan(std.math.pi * fc / sample_rate);
        return .{ .g = g, .gk = g + K, .a1 = 1.0 / (1.0 + g * (g + K)), .gain = 1.0 / @sqrt(kept_power(color, fc, sample_rate)) };
    }
};

/// 1 / Q, Q = 1 / sqrt(2).
const K: f64 = std.math.sqrt2;

/// What a voice's noise filters do over one block: stand at `at`, or go from
/// there by a factor a sample.
pub const Block = struct {
    at: Coeffs,
    moves: bool = false,
    g_ratio: f64 = 1.0,
    gain_ratio: f64 = 1.0,
    /// How much of the filtered noise there is, the rest is the noise as it is.
    wet: f64 = 1.0,
    wet_step: f64 = 0.0,
};

/// The filter of one noise stream.
pub const Filter = struct {
    ic1: f64 = 0.0,
    ic2: f64 = 0.0,

    /// The low-pass on `out` in place, its level given back by the gain.
    pub fn process(self: *Filter, b: *const Block, out: []f32) void {
        if (b.moves) return self.process_moving(b, out);
        const c = b.at;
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

    fn process_moving(self: *Filter, b: *const Block, out: []f32) void {
        var s1 = self.ic1;
        var s2 = self.ic2;
        var g = b.at.g;
        var gain = b.at.gain;
        var wet = b.wet;
        for (out) |*y| {
            g *= b.g_ratio;
            gain *= b.gain_ratio;
            wet += b.wet_step;
            const x: f64 = y.*;
            const hp = (x - (g + K) * s1 - s2) / (1.0 + g * (g + K));
            const v1 = g * hp;
            const bp = v1 + s1;
            s1 = bp + v1;
            const v2 = g * bp;
            const lp = v2 + s2;
            s2 = lp + v2;
            y.* = @floatCast(x + (lp * gain - x) * wet);
        }
        self.ic1 = s1;
        self.ic2 = s2;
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
        /// Nothing sounded yet: the first block stands where it is asked to.
        fresh: bool = true,

        /// At a note's start: the filters empty, nothing to come from.
        pub fn note_start(self: *Self) void {
            self.filters = .{Filter{}} ** streams;
            self.fresh = true;
        }

        /// What the filters do over this block of `frames`; null: no filter.
        /// Once a block, at no amount too: the block that takes the filter
        /// out still has it.
        pub fn block(self: *Self, note_hz: f64, amount: f64, color: Color, sample_rate: f64, frames: usize) ?Block {
            const fresh = self.fresh;
            self.fresh = false;
            if (note_hz == self.note_hz and amount == self.amount and color == self.color and sample_rate == self.rate) {
                return if (self.coeffs) |c| .{ .at = c } else null;
            }
            self.note_hz = note_hz;
            self.amount = amount;
            self.color = color;
            self.rate = sample_rate;
            const before = self.coeffs;
            self.coeffs = if (corner_of(note_hz, amount, sample_rate)) |fc| Coeffs.of(fc, color, sample_rate) else null;
            const per_frame = 1.0 / @as(f64, @floatFromInt(frames));
            const to = self.coeffs orelse {
                const from = before orelse return null;
                return if (fresh) null else .{ .at = from, .moves = true, .wet = 1.0, .wet_step = -per_frame };
            };
            if (fresh) return .{ .at = to };
            const from = before orelse {
                self.filters = .{Filter{}} ** streams;
                return .{ .at = to, .moves = true, .wet = 0.0, .wet_step = per_frame };
            };
            return .{
                .at = from,
                .moves = true,
                .g_ratio = @exp(@log(to.g / from.g) * per_frame),
                .gain_ratio = @exp(@log(to.gain / from.gain) * per_frame),
            };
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
        const c = v.block(note, 1.0, .white, rate, buf.len).?;
        // Settle, then measure.
        var settle: [4096]f32 = undefined;
        for (&settle) |*x| x.* = r.float(f32) * 2.0 - 1.0;
        v.filters[0].process(&c, &settle);
        v.filters[0].process(&c, &buf);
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

test "noise keytrack: the power kept is the integral's, at every rate, corner and colour" {
    var worst: f64 = 0.0;
    for ([_]f64{ 44_100.0, 48_000.0, 96_000.0, 192_000.0 }) |rate| {
        for ([_]Color{ .white, .pink, .brown }) |color| {
            for ([_]f64{ 130.0, 523.0, 1046.5, 4186.0, 9000.0, 19_800.0 }) |fc| {
                // The same sum on a grid far finer, down to a tenth of a hertz.
                const points = 20_000;
                const step = @log(0.5 * rate / 0.1) / @as(f64, points);
                const wc = @tan(std.math.pi * fc / rate);
                var all: f64 = 0.0;
                var kept: f64 = 0.0;
                for (0..points) |i| {
                    const f = 0.1 * @exp((@as(f64, @floatFromInt(i)) + 0.5) * step);
                    const r4 = std.math.pow(f64, f / INFRASONIC_HZ, 4.0);
                    const psd = switch (color) {
                        .white => f,
                        .pink => r4 / (1.0 + r4),
                        .brown => r4 / (1.0 + r4) / f,
                    };
                    all += psd;
                    kept += psd / (1.0 + std.math.pow(f64, @tan(std.math.pi * f / rate) / wc, 4.0));
                }
                worst = @max(worst, @abs(10.0 * @log10(kept_power(color, fc, rate) / (kept / all))));
            }
        }
    }
    std.debug.print("\n    [noise keytrack] power kept, against a grid of 20000: at most {d:.4} dB off\n", .{worst});
    try testing.expect(worst < 0.02);
}

test "noise keytrack: a change of the amount goes over its block, into the filter and out of it as well" {
    const frames = 128;
    const rate: f64 = 48_000.0;
    // A constant through the filter comes out at its gain: what the gain
    // does from sample to sample is all there is to see.
    for ([_][2]f64{ .{ 0.4, 0.6 }, .{ 0.6, 0.4 }, .{ 0.0, 0.5 }, .{ 0.5, 0.0 } }) |ride| {
        var v = Voice(1){};
        var last: f32 = 1.0;
        for (0..40) |_| {
            var buf = [_]f32{1.0} ** frames;
            if (v.block(65.406, ride[0], .white, rate, frames)) |b| v.filters[0].process(&b, &buf);
            last = buf[frames - 1];
        }
        const before = last;
        var most: f32 = 0.0;
        for (0..40) |_| {
            var buf = [_]f32{1.0} ** frames;
            if (v.block(65.406, ride[1], .white, rate, frames)) |b| v.filters[0].process(&b, &buf);
            for (buf) |y| {
                most = @max(most, @abs(y - last));
                last = y;
            }
        }
        const way = @abs(last - before);
        std.debug.print("\n    [noise keytrack] {d:.1} to {d:.1}: level {d:.3} to {d:.3}, the highest step {d:.1} % of the way\n", .{ ride[0], ride[1], before, last, 100.0 * most / way });
        try testing.expect(way > 0.1);
        try testing.expect(most < 0.05 * way);
    }
}

test "noise keytrack: a new note begins where it is, not on its way from the note before" {
    var v = Voice(1){};
    _ = v.block(65.406, 1.0, .white, 48_000.0, 128);
    v.note_start();
    const b = v.block(130.81, 1.0, .white, 48_000.0, 128).?;
    try testing.expect(!b.moves);
    try testing.expectEqual(Coeffs.of(corner_of(130.81, 1.0, 48_000.0).?, .white, 48_000.0), b.at);
}
