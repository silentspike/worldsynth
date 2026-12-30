//! The band-limited tables of the basic oscillator's saw, square and
//! triangle (#530).
//!
//! The tables they replace (wavetables.bin, one level an octave, 2048
//! samples each, every harmonic tapered by a Lanczos sigma) lost the highs:
//! the level for a pitch was the first whose harmonics all lay below half
//! the sample rate at the top of its octave, so at the bottom of an octave
//! the highest harmonic stood at a quarter of the sample rate (11 kHz at
//! 44.1 kHz); the sigma took 4 dB off the harmonic halfway up a level and
//! all of the last, so the one level of the top octave was silent (from a
//! quarter of the sample rate on, a saw played nothing); and the highs
//! jumped by some 5 dB at every octave. Read by a four-point Catmull-Rom
//! interpolation, a table with its harmonics up to its own half rate left
//! lines of its interpolation 50 to 76 dB under the tone (a model in
//! numpy over the keyboard, 2026-11-26, a model not in the repository).
//!
//! Here a level every quarter of an octave, each with every harmonic below
//! half the sample rate at the top of its range and no taper: at the bottom
//! of a range the highest harmonic lies at 0.42 of the sample rate (18.5 kHz
//! at 44.1 kHz, 20.2 kHz at 48 kHz), a step to the next level takes off
//! harmonics above that only. Each table is at least four times longer than
//! twice its harmonics and holds its slope beside its value: a cubic Hermite
//! between two samples with their exact slopes leaves its lines 91 dB under
//! the tone at the most (the floor of the model's window), with one read of
//! four neighbouring floats.
//!
//! The richest level has 1023 harmonics: the full band to 20 kHz from 19.6 Hz
//! up. The tables are worked out once, by an inverse FFT in f64, by the first
//! engine (init); before that they read silence.

const std = @import("std");
const turns = @import("turns.zig");

pub const Wave = enum(u2) { saw, square, triangle };
const WAVES = 3;

/// Levels a octave.
pub const PER_OCTAVE = 4;
/// The harmonics of the richest level, and one: the 1024th lies at half the
/// sample rate at the top of its range and is left out.
pub const MOST_HARMONICS = 1024;
/// Octaves from the richest level down to one harmonic.
const OCTAVES = std.math.log2_int(usize, MOST_HARMONICS);
/// Levels with harmonics, the richest first; one more, silent, above half
/// the sample rate.
pub const SOUNDING = OCTAVES * PER_OCTAVE + 1;
pub const LEVELS = SOUNDING + 1;
/// A table at least this many times as long as twice its harmonics.
const OVERSAMPLE = 4;
const SHORTEST = 64;

/// The increment up to which level 0 plays: its highest harmonic at half
/// the sample rate.
const INC_RICHEST: f64 = 0.5 / @as(f64, MOST_HARMONICS);

pub const Level = struct {
    harmonics: u32,
    /// Samples of the table; pairs of value and slope, one more at the end
    /// that is the first again.
    len: u32,
    len_f: f32,
    /// Where its pairs start, in floats.
    offset: u32,
};

pub const LEVEL_OF: [LEVELS]Level = blk: {
    var levels: [LEVELS]Level = undefined;
    var offset: u32 = 0;
    for (0..LEVELS) |n| {
        const harmonics: u32 = if (n >= SOUNDING) 0 else harmonics_at(n);
        const wanted = 2 * OVERSAMPLE * @as(u32, @max(harmonics, 1));
        // Typed: @max with a constant narrows the type to what fits the values.
        const len: u32 = @max(SHORTEST, std.math.ceilPowerOfTwoAssert(u32, wanted));
        levels[n] = .{ .harmonics = harmonics, .len = len, .len_f = @floatFromInt(len), .offset = offset };
        offset += 2 * (len + 1);
    }
    break :blk levels;
};

/// The harmonics of level n: every one below half the sample rate at the
/// top of its range, INC_RICHEST 2^(n / PER_OCTAVE), the largest H with
/// H top < 1/2 (at a whole octave the one exactly at half the rate is left
/// out). The last level keeps its fundamental, which reaches half the rate
/// at the top of its range.
fn harmonics_at(comptime n: usize) u32 {
    @setEvalBranchQuota(10_000);
    const top: f64 = INC_RICHEST * std.math.pow(f64, 2.0, @as(f64, @floatFromInt(n)) / PER_OCTAVE);
    return @max(1, @as(u32, @intFromFloat(@ceil(0.5 / top))) - 1);
}

const FLOATS = LEVEL_OF[LEVELS - 1].offset + 2 * (LEVEL_OF[LEVELS - 1].len + 1);

/// The pairs of every level of every wave. Zero until init.
var storage: [WAVES][FLOATS]f32 align(64) = .{.{0.0} ** FLOATS} ** WAVES;
var once = std.once(fill);

/// Works the tables out, once in the process; any thread, any number of
/// times (std.once).
pub fn init() void {
    once.call();
}

/// The level for an increment of the phase a sample: the richest whose
/// harmonics all stay below half the sample rate, the silent one above it.
pub inline fn level_of(inc: f32) usize {
    const x = inc * @as(f32, @floatCast(1.0 / INC_RICHEST));
    if (!(x > 1.0)) return 0;
    const n: usize = @intFromFloat(@ceil(@as(f32, PER_OCTAVE) * @log2(x)));
    return @min(n, LEVELS - 1);
}

/// level_of in two steps, for many voices around one pitch: how far `inc`
/// lies over the richest level, in levels, and the level a distance is in.
pub inline fn levels_up(inc: f32) f32 {
    return @as(f32, PER_OCTAVE) * @log2(@max(inc * @as(f32, @floatCast(1.0 / INC_RICHEST)), 1.0e-6));
}

pub inline fn level_at(up: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(up), 0.0, @as(f32, LEVELS - 1)));
}

inline fn hermite(q: @Vector(4, f32), t: f32) f32 {
    // y1, its slope, y2, its slope; the slopes per sample of the table.
    const t2 = t * t;
    const t3 = t2 * t;
    const h01 = 3.0 * t2 - 2.0 * t3;
    const h10 = t3 - 2.0 * t2 + t;
    const h11 = t3 - t2;
    return q[0] + h01 * (q[2] - q[0]) + h10 * q[1] + h11 * q[3];
}

/// The wave at `phase` in [0, 1), read from `level`.
pub inline fn read(wave: Wave, level: usize, phase: f32) f32 {
    const lv = LEVEL_OF[level];
    const x = phase * lv.len_f;
    const i: u32 = @min(@as(u32, @intFromFloat(x)), lv.len - 1);
    const t = x - @as(f32, @floatFromInt(i));
    const at = lv.offset + 2 * i;
    const q: @Vector(4, f32) = storage[@intFromEnum(wave)][at..][0..4].*;
    return hermite(q, t);
}

/// `read` at a place in f64. In f32 the place in a table of 8192 is a
/// multiple of 2^-11 of a sample, which on the edge of a square of 1023
/// harmonics is 2.5e-4 off its series. For one reader a part (the LFO), not
/// for the voices.
pub inline fn read_fine(wave: Wave, level: usize, phase: f64) f32 {
    const lv = LEVEL_OF[level];
    const x = phase * @as(f64, @floatFromInt(lv.len));
    const i: u32 = @min(@as(u32, @intFromFloat(x)), lv.len - 1);
    const t: f32 = @floatCast(x - @as(f64, @floatFromInt(i)));
    const at = lv.offset + 2 * i;
    const q: @Vector(4, f32) = storage[@intFromEnum(wave)][at..][0..4].*;
    return hermite(q, t);
}

/// read for a vector of phases, each lane at its own level: lane by lane
/// what read gives.
pub inline fn read_v(comptime N: comptime_int, wave: Wave, levels: *const [N]usize, phase: @Vector(N, f32)) @Vector(N, f32) {
    if (N == 8) return read_v8(wave, levels, phase);
    return read_v_lanes(N, wave, levels, phase);
}

/// read_v of eight lanes: each lane's four values (y, d, y next, d next)
/// in one load of 16 bytes, laid into the four vectors by shuffles in the
/// registers (an 8 by 4 transpose), not lane by lane through the stack.
/// The same arithmetic as read_v_lanes, the same numbers.
inline fn read_v8(wave: Wave, levels: *const [8]usize, phase: @Vector(8, f32)) @Vector(8, f32) {
    const V = @Vector(8, f32);
    const Q = @Vector(4, f32);
    const table = &storage[@intFromEnum(wave)];
    var q: [8]Q = undefined;
    var frac: V = undefined;
    inline for (0..8) |l| {
        const lv = LEVEL_OF[levels[l]];
        const x = phase[l] * lv.len_f;
        const i: u32 = @min(@as(u32, @intFromFloat(x)), lv.len - 1);
        frac[l] = x - @as(f32, @floatFromInt(i));
        q[l] = table[lv.offset + 2 * i ..][0..4].*;
    }
    // Two lanes side by side: [y d y' d'] of lane a, then of lane b.
    const pair = [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) };
    const a01: V = @shuffle(f32, q[0], q[1], pair);
    const a23: V = @shuffle(f32, q[2], q[3], pair);
    const a45: V = @shuffle(f32, q[4], q[5], pair);
    const a67: V = @shuffle(f32, q[6], q[7], pair);
    // Four lanes: field 0 then field 1 (and 2 then 3) of each.
    const lo = [8]i32{ 0, 4, ~@as(i32, 0), ~@as(i32, 4), 1, 5, ~@as(i32, 1), ~@as(i32, 5) };
    const hi = [8]i32{ 2, 6, ~@as(i32, 2), ~@as(i32, 6), 3, 7, ~@as(i32, 3), ~@as(i32, 7) };
    const b0: V = @shuffle(f32, a01, a23, lo);
    const b1: V = @shuffle(f32, a01, a23, hi);
    const c0: V = @shuffle(f32, a45, a67, lo);
    const c1: V = @shuffle(f32, a45, a67, hi);
    // Eight lanes of one field.
    const first = [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) };
    const second = [8]i32{ 4, 5, 6, 7, ~@as(i32, 4), ~@as(i32, 5), ~@as(i32, 6), ~@as(i32, 7) };
    const a: V = @shuffle(f32, b0, c0, first);
    const d1: V = @shuffle(f32, b0, c0, second);
    const y2: V = @shuffle(f32, b1, c1, first);
    const d2: V = @shuffle(f32, b1, c1, second);
    const t = frac;
    const t2 = t * t;
    const t3 = t2 * t;
    const h01 = @as(V, @splat(3.0)) * t2 - @as(V, @splat(2.0)) * t3;
    const h10 = t3 - @as(V, @splat(2.0)) * t2 + t;
    const h11 = t3 - t2;
    return a + h01 * (y2 - a) + h10 * d1 + h11 * d2;
}

/// read_v lane by lane: every N.
pub inline fn read_v_lanes(comptime N: comptime_int, wave: Wave, levels: *const [N]usize, phase: @Vector(N, f32)) @Vector(N, f32) {
    const V = @Vector(N, f32);
    const table = &storage[@intFromEnum(wave)];
    var y1: [N]f32 = undefined;
    var d1: [N]f32 = undefined;
    var y2: [N]f32 = undefined;
    var d2: [N]f32 = undefined;
    var frac: [N]f32 = undefined;
    inline for (0..N) |l| {
        const lv = LEVEL_OF[levels[l]];
        const x = phase[l] * lv.len_f;
        const i: u32 = @min(@as(u32, @intFromFloat(x)), lv.len - 1);
        frac[l] = x - @as(f32, @floatFromInt(i));
        const q: @Vector(4, f32) = table[lv.offset + 2 * i ..][0..4].*;
        y1[l] = q[0];
        d1[l] = q[1];
        y2[l] = q[2];
        d2[l] = q[3];
    }
    const t: V = frac;
    const t2 = t * t;
    const t3 = t2 * t;
    const a: V = y1;
    const h01 = @as(V, @splat(3.0)) * t2 - @as(V, @splat(2.0)) * t3;
    const h10 = t3 - @as(V, @splat(2.0)) * t2 + t;
    const h11 = t3 - t2;
    return a + h01 * (@as(V, y2) - a) + h10 * @as(V, d1) + h11 * @as(V, d2);
}

/// One level of one wave, for a voice that reads many samples one after the
/// other: what read_v looks up for every lane stands here once.
pub const Run = struct {
    table: [*]const f32,
    len: f32,
    last: f32,
    /// Of a phase in turns (turns.zig): how far down the point is, and the
    /// way from it to the next as a part of their distance.
    down: u5,
    way: f32,

    pub fn of(wave: Wave, level: usize) Run {
        const lv = LEVEL_OF[level];
        const bits = @ctz(lv.len);
        return .{
            .table = storage[@intFromEnum(wave)][lv.offset..].ptr,
            .len = lv.len_f,
            .last = @floatFromInt(lv.len - 1),
            .down = @intCast(32 - bits),
            .way = lv.len_f / turns.TURN,
        };
    }

    /// The wave at eight phases in turns. The point and the way to the next
    /// are bits of the number: nothing is rounded but a way of more than 24.
    pub inline fn turns8(self: Run, phase: @Vector(8, u32)) @Vector(8, f32) {
        const V = @Vector(8, f32);
        const below: @Vector(8, u32) = @splat((@as(u32, 1) << self.down) - 1);
        // Below 2^31, as a table has at least two points: signed is the
        // conversion there is an instruction for.
        const rest: @Vector(8, i32) = @bitCast(phase & below);
        const t = @as(V, @floatFromInt(rest)) * @as(V, @splat(self.way));
        return self.curve(phase >> @as(@Vector(8, u5), @splat(self.down)), t);
    }

    /// The wave at eight phases in [0, 1): read's curve with its terms
    /// gathered by powers, which takes fewer steps and rounds elsewhere.
    /// Any other phase, one that is no number too, reads an end of the table:
    /// bounded as a float, as there is no whole number of such a one.
    pub inline fn read8(self: Run, phase: @Vector(8, f32)) @Vector(8, f32) {
        const V = @Vector(8, f32);
        const I = @Vector(8, i32);
        const x = @min(@max(phase * @as(V, @splat(self.len)), @as(V, @splat(0.0))), @as(V, @splat(self.len)));
        const i: I = @intFromFloat(@min(x, @as(V, @splat(self.last))));
        const t = x - @as(V, @floatFromInt(i));
        return self.curve(@bitCast(i), t);
    }

    /// At eight points of the table, `t` of the way to the next.
    inline fn curve(self: Run, points: @Vector(8, u32), t: @Vector(8, f32)) @Vector(8, f32) {
        const V = @Vector(8, f32);
        const Q = @Vector(4, f32);
        const at: [8]u32 = points;
        var q: [8]Q = undefined;
        inline for (0..8) |l| q[l] = self.table[2 * @as(usize, at[l]) ..][0..4].*;
        // [y d y' d'] of lane l and of lane l + 4 side by side, then an
        // ordinary 4 by 4 transpose in each half: nothing crosses the halves.
        const pair = [8]i32{ 0, 1, 2, 3, ~@as(i32, 0), ~@as(i32, 1), ~@as(i32, 2), ~@as(i32, 3) };
        const r0: V = @shuffle(f32, q[0], q[4], pair);
        const r1: V = @shuffle(f32, q[1], q[5], pair);
        const r2: V = @shuffle(f32, q[2], q[6], pair);
        const r3: V = @shuffle(f32, q[3], q[7], pair);
        const lo = [8]i32{ 0, ~@as(i32, 0), 1, ~@as(i32, 1), 4, ~@as(i32, 4), 5, ~@as(i32, 5) };
        const hi = [8]i32{ 2, ~@as(i32, 2), 3, ~@as(i32, 3), 6, ~@as(i32, 6), 7, ~@as(i32, 7) };
        const a: V = @shuffle(f32, r0, r1, lo); // y0 y1 d0 d1
        const b: V = @shuffle(f32, r2, r3, lo); // y2 y3 d2 d3
        const c: V = @shuffle(f32, r0, r1, hi); // y'0 y'1 d'0 d'1
        const d: V = @shuffle(f32, r2, r3, hi);
        const first = [8]i32{ 0, 1, ~@as(i32, 0), ~@as(i32, 1), 4, 5, ~@as(i32, 4), ~@as(i32, 5) };
        const second = [8]i32{ 2, 3, ~@as(i32, 2), ~@as(i32, 3), 6, 7, ~@as(i32, 6), ~@as(i32, 7) };
        const y1: V = @shuffle(f32, a, b, first);
        const d1: V = @shuffle(f32, a, b, second);
        const y2: V = @shuffle(f32, c, d, first);
        const d2: V = @shuffle(f32, c, d, second);
        // y1 + d1 t + c2 t² + c3 t³
        const rise = y2 - y1;
        const c3 = d1 + d2 - rise - rise;
        const c2 = rise - d1 - c3;
        return @mulAdd(V, @mulAdd(V, @mulAdd(V, c3, t, c2), t, d1), t, y1);
    }
};

// ── Working the tables out ──────────────────────────────────────────────

const LONGEST = LEVEL_OF[0].len;
var spectrum: [LONGEST]Complex = undefined;
const Complex = std.math.Complex(f64);

/// The amplitude of the sine of harmonic k: saw 2p - 1, square +1 on the
/// first half, triangle 0 at 0 and 1 at a quarter (as the naive waves,
/// oscillator.sync_value).
pub fn amplitude(wave: Wave, k: usize) f64 {
    const kf: f64 = @floatFromInt(k);
    return switch (wave) {
        .saw => -2.0 / (std.math.pi * kf),
        .square => if (k % 2 == 1) 4.0 / (std.math.pi * kf) else 0.0,
        .triangle => if (k % 2 == 1)
            (if ((k / 2) % 2 == 0) @as(f64, 1.0) else -1.0) * 8.0 / (std.math.pi * std.math.pi * kf * kf)
        else
            0.0,
    };
}

fn fill() void {
    for (0..WAVES) |w| {
        const wave: Wave = @enumFromInt(w);
        for (LEVEL_OF) |lv| {
            const pairs = storage[w][lv.offset..][0 .. 2 * (lv.len + 1)];
            if (lv.harmonics == 0) {
                @memset(pairs, 0.0);
                continue;
            }
            const n = lv.len;
            // sum_k a_k sin(2 pi k i / n): the imaginary part of sum_k a_k
            // e^(2 pi i k i / n); its slope per sample, sum_k a_k (2 pi k / n)
            // cos(...): the real part of the same with a_k (2 pi k / n).
            for (0..2) |part| {
                const s = spectrum[0..n];
                @memset(s, Complex.init(0.0, 0.0));
                for (1..lv.harmonics + 1) |k| {
                    const a = amplitude(wave, k);
                    s[k] = Complex.init(if (part == 0) a else a * 2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n)), 0.0);
                }
                inverse_fft(s);
                for (0..n) |i| pairs[2 * i + part] = @floatCast(if (part == 0) s[i].im else s[i].re);
            }
            pairs[2 * n] = pairs[0];
            pairs[2 * n + 1] = pairs[1];
        }
    }
}

/// x[i] = sum_k X[k] e^(2 pi i k i / n), in place, n a power of two.
/// Its own FFT in f64, not utilities/fft.zig (f32, a size fixed at compile
/// time): it runs once at start for every level's length and keeps the
/// tables exact to about 1e-16; in f32 they would be off by about 1e-7.
fn inverse_fft(x: []Complex) void {
    const n = x.len;
    // Bit reversal.
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j |= bit;
        if (i < j) std.mem.swap(Complex, &x[i], &x[j]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const angle = 2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        var start: usize = 0;
        while (start < n) : (start += len) {
            for (0..len / 2) |k| {
                const a = angle * @as(f64, @floatFromInt(k));
                const w = Complex.init(@cos(a), @sin(a));
                const u = x[start + k];
                const v = x[start + k + len / 2].mul(w);
                x[start + k] = u.add(v);
                x[start + k + len / 2] = u.sub(v);
            }
        }
    }
}

// ══════════════════════════════════════════════════════════════════════
// TESTS
// ══════════════════════════════════════════════════════════════════════

const spectrum_mod = @import("utilities/spectrum.zig");

/// A tone of `line` periods in SPECTRUM samples, its phase exact at every
/// sample: every partial and every line of the reading lies on a line of
/// the spectrum, no window needed.
const SPECTRUM: usize = 1 << 14;

const Reading = struct {
    /// The largest line that is no partial, below 20 kHz, under the strongest partial.
    other_db: f64,
    /// The largest deviation of a partial below `highest_hz` from the Fourier series.
    partial_db: f64,
    /// The highest partial present.
    top_hz: f64,
};

fn reading(wave: Wave, line: usize, rate: f64, highest_hz: f64, re: []f64, im: []f64) Reading {
    const inc: f32 = @as(f32, @floatFromInt(line)) / @as(f32, @floatFromInt(SPECTRUM));
    const level = level_of(inc);
    for (0..SPECTRUM) |n| {
        const phase: f32 = @as(f32, @floatFromInt((n * line) % SPECTRUM)) / @as(f32, @floatFromInt(SPECTRUM));
        re[n] = read(wave, level, phase);
        im[n] = 0.0;
    }
    spectrum_mod.transform(re, im);
    const bin_hz = rate / @as(f64, @floatFromInt(SPECTRUM));
    const band: usize = @intFromFloat(@min(20_000.0, rate / 2.0) / bin_hz);
    var strongest: f64 = 0.0;
    var other: f64 = 0.0;
    var partial_db: f64 = 0.0;
    var top_hz: f64 = 0.0;
    const half: f64 = @floatFromInt(SPECTRUM / 2);
    for (1..band + 1) |b| {
        const power = re[b] * re[b] + im[b] * im[b];
        if (b % line == 0) {
            strongest = @max(strongest, power);
            const k = b / line;
            const ideal = @abs(amplitude(wave, k));
            const got = @sqrt(power) / half;
            const hz = @as(f64, @floatFromInt(b)) * bin_hz;
            if (ideal > 0.0 and got > 0.5 * ideal) top_hz = hz;
            if (ideal > 0.0 and hz <= highest_hz) partial_db = @max(partial_db, @abs(20.0 * @log10(got / ideal)));
        } else {
            other = @max(other, power);
        }
    }
    return .{ .other_db = 10.0 * @log10(other / strongest + 1e-30), .partial_db = partial_db, .top_hz = top_hz };
}

test "mip tables: the level in two steps is the level in one" {
    var inc: f32 = 1.0e-5;
    while (inc < 2.0) : (inc *= 1.003) try std.testing.expectEqual(level_of(inc), level_at(levels_up(inc)));
    try std.testing.expectEqual(level_of(0.0), level_at(levels_up(0.0)));
}

test "mip tables: a run of one level gives what read gives, eight phases at a time" {
    init();
    var worst: f32 = 0.0;
    for ([_]Wave{ .saw, .square, .triangle }) |wave| {
        for (0..LEVELS) |level| {
            const run = Run.of(wave, level);
            for (0..500) |n| {
                var phases: [8]f32 = undefined;
                // All over the cycle, its two ends among them.
                for (&phases, 0..) |*p, l| p.* = @as(f32, @floatFromInt((n * 8 + l) % 4000)) / 4000.0;
                if (n == 0) phases[7] = std.math.nextAfter(f32, 1.0, 0.0);
                const got: [8]f32 = run.read8(phases);
                for (phases, got) |p, g| worst = @max(worst, @abs(g - read(wave, level, p)));
            }
        }
    }
    std.debug.print("\n  a run of one level against read: {e} apart at most\n", .{worst});
    // Waves of 1.2 at most, a handful of roundings of 6e-8.
    try std.testing.expect(worst < 1e-6);
}

test "mip tables: a saw, a square and a triangle over the keyboard at 44.1 and 48 kHz have every partial to 20 kHz, or 0.42 of the rate, within 0.05 dB of their series, and no other line 90 dB under the strongest (#530)" {
    init();
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(im);
    var worst_other: f64 = -400.0;
    var worst_partial: f64 = 0.0;
    var lowest_top: f64 = 1e9;
    for ([_]f64{ 44_100.0, 48_000.0 }) |rate| {
        // Every partial to 20 kHz where the levels reach; at the bottom of a
        // level's range the highest lies at 0.5 2^(-1/4) of the rate.
        const highest_hz = @min(20_000.0, 0.5 * std.math.pow(f64, 2.0, -0.25) * rate);
        var key: usize = 21;
        while (key <= 120) : (key += 2) {
            const hz = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(key)) - 69.0) / 12.0);
            // An odd line next to the key.
            const line = @as(usize, @intFromFloat(@round(hz * @as(f64, @floatFromInt(SPECTRUM)) / rate / 2.0))) * 2 + 1;
            for ([_]Wave{ .saw, .square, .triangle }) |wave| {
                const r = reading(wave, line, rate, highest_hz, re, im);
                worst_other = @max(worst_other, r.other_db);
                worst_partial = @max(worst_partial, r.partial_db);
                // A tone whose second partial is below the band's top has the partials to it.
                const f = @as(f64, @floatFromInt(line)) * rate / @as(f64, @floatFromInt(SPECTRUM));
                const step: f64 = if (wave == .saw) 1.0 else 2.0;
                if ((1.0 + step) * f < highest_hz) lowest_top = @min(lowest_top, r.top_hz + step * f - highest_hz);
            }
        }
    }
    std.debug.print("\n[#530] mip tables over the keyboard: other lines at most {d:.1} dB, partials within {d:.4} dB, highest partial short of the band by at most {d:.0} Hz\n", .{ worst_other, worst_partial, -@min(lowest_top, 0.0) });
    try std.testing.expect(worst_other < -90.0);
    try std.testing.expect(worst_partial < 0.05);
    // The next partial after the highest one present lies beyond the band.
    try std.testing.expect(lowest_top > 0.0);
}

test "mip tables: every level has every harmonic below half the sample rate at the top of its range, and the next above it (#530)" {
    for (0..SOUNDING) |n| {
        const lv = LEVEL_OF[n];
        const top = INC_RICHEST * std.math.pow(f64, 2.0, @as(f64, @floatFromInt(n)) / PER_OCTAVE);
        const h: f64 = @floatFromInt(lv.harmonics);
        // Below half the rate, but the last level's fundamental at the very top.
        try std.testing.expect(h * top < 0.5 or (n == SOUNDING - 1 and lv.harmonics == 1));
        try std.testing.expect((h + 1.0) * top >= 0.5);
        // At least four times as long as twice its harmonics.
        try std.testing.expect(lv.len >= 2 * OVERSAMPLE * lv.harmonics);
        // level_of puts the top of the range on this level, a hair above it on the next.
        try std.testing.expect(level_of(@floatCast(top * (1.0 - 1e-5))) <= n);
        try std.testing.expect(level_of(@floatCast(top * (1.0 + 1e-4))) == n + 1);
    }
    try std.testing.expectEqual(@as(u32, MOST_HARMONICS - 1), LEVEL_OF[0].harmonics);
    try std.testing.expectEqual(@as(u32, 1), LEVEL_OF[SOUNDING - 1].harmonics);
}

test "mip tables: read gives the series at a table's samples and its slope there (#530)" {
    init();
    var worst: f64 = 0.0;
    for ([_]Wave{ .saw, .square, .triangle }) |wave| {
        for ([_]usize{ 0, 7, 20, 33, SOUNDING - 1 }) |n| {
            const lv = LEVEL_OF[n];
            var i: u32 = 0;
            while (i < lv.len) : (i += lv.len / 16) {
                const phase = @as(f32, @floatFromInt(i)) / lv.len_f;
                var sum: f64 = 0.0;
                for (1..lv.harmonics + 1) |k| sum += amplitude(wave, k) * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(k)) * @as(f64, phase));
                worst = @max(worst, @abs(sum - read(wave, n, phase)));
            }
        }
    }
    try std.testing.expect(worst < 2e-6);
}

test "read_v of eight lanes, laid out in the registers, gives what it gave lane by lane, sample for sample, every wave and level" {
    init();
    const N = 8;
    const V = @Vector(N, f32);
    for ([_]Wave{ .saw, .square, .triangle }) |wave| {
        for (0..LEVELS - N + 1) |first| {
            var levels: [N]usize = undefined;
            for (&levels, 0..) |*l, k| l.* = first + (k * 5) % N;
            var p: V = undefined;
            inline for (0..N) |l| p[l] = @as(f32, @floatFromInt(l)) * 0.123 + 0.01;
            const inc: V = @splat(0.0137);
            var loudest = [_]f32{0.0} ** N;
            for (0..400) |_| {
                const a = read_v(N, wave, &levels, p);
                const b = read_v_lanes(N, wave, &levels, p);
                try std.testing.expect(@reduce(.And, a == b));
                inline for (0..N) |l| loudest[l] = @max(loudest[l], @abs(a[l]));
                p += inc;
                p = @select(f32, p >= @as(V, @splat(1.0)), p - @as(V, @splat(1.0)), p);
            }
            // Two silent tables would be equal as well: every level with
            // harmonics has its fundamental.
            for (levels, loudest) |level, x| try std.testing.expect((x > 0.3) == (level < SOUNDING));
            // The last phase before 1, and 1 itself: the last step of a table.
            for ([_]f32{ std.math.nextAfter(f32, 1.0, 0.0), 1.0 }) |edge| {
                p = @splat(edge);
                try std.testing.expect(@reduce(.And, read_v(N, wave, &levels, p) == read_v_lanes(N, wave, &levels, p)));
            }
        }
    }
}
