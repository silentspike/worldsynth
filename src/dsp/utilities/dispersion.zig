const std = @import("std");

// ── Dispersion: an all-pass that spreads a pulse over a few milliseconds ──
// A periodic signal with a flat spectrum and its partials in phase is a
// train of pulses: all of its energy at one instant a period. A carrier
// whitened by linear prediction is such a train (a saw is the integral of
// one), and so is its sound once the modulator's envelope is put on it. At
// C2 its crest factor is 28 dB (a saw's is 4.8): under a modulator at its
// nominal level, a carrier at -20 dBFS came out with peaks at +10 dBFS, the
// output stage held the note 3.4 dB down, and a note's first hops, not yet
// whitened and without peaks, stood 5.9 dB over the rest of it (WP-451).
//
// The spectrum is what is heard of a steady sound; the phases of its
// partials decide its peaks. Delayed by a time that rises with frequency,
// tau(f) = SPREAD_S f / TOP_HZ, the partials of a pulse train get phases
// that grow with the square of their number, as the low-crest phases of
// Schroeder do, and its energy is spread over the period (the pulse
// dispersion of speech coders, MELP). Measured on a pulse train limited to
// 20 kHz:
//
//     spread       C1     C2     C4   (crest factor, dB)
//     none       31.0   27.8   21.8
//     4 ms       13.3   10.2    5.3
//
// The filter is the impulse response of that phase, designed once for the
// sample rate: from the phase over 4096 bins, its first `len` samples, LEAD_S
// ahead of the spread (where the response begins) faded in over half of
// it, and faded out over FADE_S. Its magnitude stays within 0.1 dB of 1 (a
// tenth of what is heard as a change of level; 0.050 at most as built)
// from 20 Hz to 20 kHz at 44.1, 48 and 96 kHz (the test below), its energy is
// 1, and it delays a sound by LEAD_S + SPREAD_S / 2 on average (3.3 ms).
// First-order all-pass chains were measured too: their delay gathers at
// half the sample rate, and they left 21 to 25 dB at C2.

pub const SPREAD_S: f64 = 0.004;
pub const TOP_HZ: f64 = 20_000.0;
pub const LEAD_S: f64 = 64.0 / 48_000.0;
pub const FADE_S: f64 = 0.002;
const BINS: usize = 4096;
const LANES: usize = 8;
const V = @Vector(LANES, f32);
/// At 192 kHz: 7.33 ms of taps.
pub const MAX_TAPS: usize = 1536;

pub const Taps = struct {
    /// The impulse response backwards (the last tap first), padded at the
    /// front with zeros to a whole number of lanes.
    rev: [MAX_TAPS]f32 align(32) = .{0.0} ** MAX_TAPS,
    len: usize = LANES,

    /// The taps for `rate`; off the audio thread (a few million products):
    /// what plays takes them from `for_rate`.
    pub fn design(self: *Taps, rate: f32) void {
        const sr: f64 = rate;
        const top = @min(TOP_HZ, 0.45 * sr);
        const lead: usize = @intFromFloat(@round(LEAD_S * sr));
        const fade: usize = @intFromFloat(@round(FADE_S * sr));
        const spread: usize = @intFromFloat(@round(SPREAD_S * sr));
        const used = @min(spread + lead + fade, MAX_TAPS);
        const len = std.mem.alignForward(usize, used, LANES);
        var h: [MAX_TAPS]f64 = .{0.0} ** MAX_TAPS;
        // The phase of bin k, from the delay integrated by the trapezoid.
        const df = sr / @as(f64, BINS);
        var phi: f64 = 0.0;
        var tau_before: f64 = LEAD_S;
        for (0..BINS / 2 + 1) |k| {
            const f = @as(f64, @floatFromInt(k)) * df;
            const tau = SPREAD_S * @min(f, top) / top + LEAD_S;
            if (k > 0) phi -= 2.0 * std.math.pi * df * 0.5 * (tau + tau_before);
            tau_before = tau;
            // Bins 0 and BINS/2 once, the others twice (the real inverse).
            const weight: f64 = if (k == 0 or k == BINS / 2) 1.0 else 2.0;
            const step = 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, BINS);
            var c = @cos(phi);
            var s = @sin(phi);
            const cs = @cos(step);
            const ss = @sin(step);
            for (h[0..used]) |*v| {
                v.* += weight * c;
                const c2 = c * cs - s * ss;
                s = s * cs + c * ss;
                c = c2;
            }
        }
        // Faded in over the first half of the lead, out over the last FADE_S.
        const rise = @max(lead / 2, 1);
        for (0..rise) |n| h[n] *= 0.5 - 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rise)));
        for (0..@min(fade, used)) |j| {
            const n = used - 1 - j;
            h[n] *= 0.5 - 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(j + 1)) / @as(f64, @floatFromInt(fade + 1)));
        }
        var energy: f64 = 0.0;
        for (h[0..used]) |v| energy += v * v;
        const norm = 1.0 / @sqrt(energy);
        self.* = .{ .len = len };
        for (0..used) |n| self.rev[len - 1 - n] = @floatCast(h[n] * norm);
    }
};

/// No taps at all: what has none yet is silent.
pub const NONE = Taps{};

const Designed = struct { rate: f32, taps: Taps, next: ?*const Designed };
var designed: ?*const Designed = null;
var designed_lock: std.Thread.Mutex = .{};

/// Off the audio thread: the taps for `rate`, designed at the first call for
/// it and the same for all who ask, for the life of the process (6 kB for
/// each rate there was).
pub fn for_rate(rate: f32) std.mem.Allocator.Error!*const Taps {
    designed_lock.lock();
    defer designed_lock.unlock();
    var at = designed;
    while (at) |d| : (at = d.next) if (d.rate == rate) return &d.taps;
    const new = try std.heap.page_allocator.create(Designed);
    new.rate = rate;
    new.taps.design(rate);
    new.next = designed;
    designed = new;
    return &new.taps;
}

/// The history of one channel through the taps.
pub const Line = struct {
    /// Each sample twice, `len` apart: the last `len` samples always lie in
    /// one piece, oldest first, from `at` on.
    buf: [2 * MAX_TAPS]f32 align(32) = .{0.0} ** (2 * MAX_TAPS),
    at: usize = 0,

    pub fn reset(self: *Line) void {
        @memset(&self.buf, 0.0);
        self.at = 0;
    }

    /// `x` through the taps, in place.
    pub fn process(self: *Line, taps: *const Taps, x: []f32) void {
        const len = taps.len;
        for (x) |*v| {
            self.buf[self.at] = v.*;
            self.buf[self.at + len] = v.*;
            self.at += 1;
            if (self.at == len) self.at = 0;
            const window = self.buf[self.at..][0..len];
            var acc: V = @splat(0.0);
            var i: usize = 0;
            while (i < len) : (i += LANES) {
                const a: V = window[i..][0..LANES].*;
                const b: V = taps.rev[i..][0..LANES].*;
                acc += a * b;
            }
            v.* = @reduce(.Add, acc);
        }
    }
};

fn magnitude_db(taps: *const Taps, f: f64, rate: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    for (0..taps.len) |n| {
        const h: f64 = taps.rev[taps.len - 1 - n];
        const w = 2.0 * std.math.pi * f / rate * @as(f64, @floatFromInt(n));
        re += h * @cos(w);
        im -= h * @sin(w);
    }
    return 10.0 * std.math.log10(re * re + im * im);
}

/// A train of pulses at `f0`: its partials to 20 kHz, in phase (a whitened
/// saw), at unit RMS.
fn pulse_train(out: []f32, f0: f64, rate: f64) void {
    var k: f64 = 1.0;
    @memset(out, 0.0);
    var count: f64 = 0.0;
    while (k * f0 < 20_000.0 and k * f0 < 0.5 * rate) : (k += 1.0) {
        for (out, 0..) |*v, n| v.* += @floatCast(@cos(2.0 * std.math.pi * k * f0 * @as(f64, @floatFromInt(n)) / rate));
        count += 1.0;
    }
    const scale: f32 = @floatCast(@sqrt(2.0 / count));
    for (out) |*v| v.* *= scale;
}

fn crest_db(x: []const f32) f64 {
    var p: f64 = 0.0;
    var peak: f64 = 0.0;
    for (x) |v| {
        p += @as(f64, v) * v;
        peak = @max(peak, @abs(@as(f64, v)));
    }
    return 20.0 * std.math.log10(peak / @sqrt(p / @as(f64, @floatFromInt(x.len))));
}

test "dispersion: flat within 0.1 dB from 20 Hz to 20 kHz, energy 1, at 44.1, 48 and 96 kHz" {
    const taps = try std.testing.allocator.create(Taps);
    defer std.testing.allocator.destroy(taps);
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0 }) |rate| {
        taps.design(rate);
        var lo: f64 = 0.0;
        var hi: f64 = 0.0;
        var f: f64 = 20.0;
        while (f <= 20_000.0) : (f *= 1.01) {
            const m = magnitude_db(taps, f, rate);
            lo = @min(lo, m);
            hi = @max(hi, m);
        }
        var energy: f64 = 0.0;
        for (taps.rev[0..taps.len]) |v| energy += @as(f64, v) * v;
        std.debug.print("\n[WP-451] dispersion at {d} Hz: {d} taps, magnitude {d:.3} to {d:.3} dB, energy {d:.4}", .{ rate, taps.len, lo, hi, energy });
        // A tenth of what is heard as a change of level (1 dB), for all of
        // it: a sound passes it once, it is the only stage of its kind in
        // the chain. Measured: -0.039 to 0.036, -0.050 to 0.026, -0.048 to
        // 0.025 dB.
        try std.testing.expect(lo > -0.1 and hi < 0.1);
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), energy, 1e-4);
    }
}

test "dispersion: the shared taps are those designed for the rate, one set for each rate" {
    const own = try std.testing.allocator.create(Taps);
    defer std.testing.allocator.destroy(own);
    var before: ?*const Taps = null;
    for ([_]f32{ 44_100.0, 48_000.0, 192_000.0 }) |rate| {
        const shared = try for_rate(rate);
        own.design(rate);
        try std.testing.expectEqual(own.len, shared.len);
        try std.testing.expectEqualSlices(f32, &own.rev, &shared.rev);
        try std.testing.expect(shared != before);
        try std.testing.expectEqual(shared, try for_rate(rate));
        before = shared;
    }
}

test "dispersion: a pulse train at C1 and C2 loses 17 dB of its crest factor, any block size the same" {
    const alloc = std.testing.allocator;
    const rate: f64 = 48_000.0;
    const n: usize = 48_000;
    const taps = try alloc.create(Taps);
    defer alloc.destroy(taps);
    taps.design(@floatCast(rate));
    const x = try alloc.alloc(f32, n);
    defer alloc.free(x);
    const y = try alloc.alloc(f32, n);
    defer alloc.free(y);
    const line = try alloc.create(Line);
    defer alloc.destroy(line);
    for ([_]f64{ 32.703, 65.406 }) |f0| {
        pulse_train(x, f0, rate);
        @memcpy(y, x);
        line.* = .{};
        line.process(taps, y);
        const before = crest_db(x[n / 2 ..]);
        const after = crest_db(y[n / 2 ..]);
        std.debug.print("\n[WP-451] dispersion, pulses at {d:.1} Hz: crest factor {d:.1} -> {d:.1} dB", .{ f0, before, after });
        try std.testing.expect(before - after > 17.0);
        // In pieces of 1 to 300 samples: the same, sample for sample.
        const z = try alloc.alloc(f32, n);
        defer alloc.free(z);
        @memcpy(z, x);
        line.* = .{};
        var at: usize = 0;
        var piece: usize = 1;
        while (at < n) : (piece = piece % 300 + 7) {
            const len = @min(piece, n - at);
            line.process(taps, z[at..][0..len]);
            at += len;
        }
        for (y, z) |a, b| try std.testing.expectEqual(a, b);
    }
}
