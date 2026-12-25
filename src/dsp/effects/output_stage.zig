const std = @import("std");
const builtin = @import("builtin");
const denormals = @import("../denormals.zig");
const halfband = @import("../utilities/halfband.zig");
const band_edge = @import("../utilities/band_edge.zig");
const spectrum_mod = @import("../utilities/spectrum.zig");

// ── Output stage ─────────────────────────────────────────────────
// What stands between the engine and a converter: whatever is played, the
// samples that leave are within [-1, 1].
//
// What stood there was a curve applied sample by sample at the sample rate,
// linear below 0.95 and flat from 1.0125 on. A curve makes harmonics, and
// those above half the sample rate fold back: a sine at 4186 Hz 6 dB over
// full scale came out with 30 dB of it between its harmonics.
//
// No curve can do this for a high tone. A tone whose third harmonic lies
// above 20 kHz is, saturated and limited to 20 kHz, a sine again, 1.2 times
// as high as the level it was saturated at. Cut that off and it folds back;
// leave it and it is over full scale. Its level has to come down instead.
// So the stage is two things in a row:
//
//  1. A soft knee eight times above the sample rate: linear up to 0.90,
//     then a tanh towards 0.97. It runs as the mean of the curve over the
//     line between three samples, weighted as a triangle, from its first
//     and second integral (Parker, Zavalishin, Le Bivic 2016): what folds at
//     eight times the rate is down twice as far in dB as under the plain
//     mean between two. (At four times the rate a tone of 8372 Hz 18 dB
//     over had a folded line 68 dB under it at 44.1 kHz; at eight, over 375
//     tones, none is closer than 95.) A low tone is saturated by it and that is all that
//     happens to it.
//  2. A limiter for what is still above 0.985 after that: it follows the
//     peaks (of the wave, between the samples as well: see PEAK_AHEAD),
//     holds what it found for 20 ms and lets go slowly, and turns
//     the level down by what is over. Held that long, its gain stands still
//     under any tone from 50 Hz up; a gain that moved with every period
//     would be a shaper again.
//
// Behind both there is still a hard bound at 1, for the first milliseconds
// of something that comes on faster than the stage does. Once the stage is
// in, it is not reached (`clamped` counts the samples it touched).
//
// The stage takes 15.8 samples (5.8 the curve with its filters, 2 the
// limiter's look at the wave, 8 the glide of its gain), and nothing may be
// changed while nothing is over. So the signal always leaves 32 samples after it came, through a
// line; while no sample passes the knee that is all that happens to it,
// bit for bit. When one does, the stage has those 32 samples to wake: its
// filters settle on what it has kept of the signal, it is fed what is 16
// samples old, and after 12 samples it comes in over the next 20 over the
// signal from the line, which is at the same place in time. Half a second
// after the wave was last over the knee, at a sample or between two, it goes
// out again, over 50 ms, and rests.
//
// It used to fade in over the signal as it came, which is 5.4 samples
// ahead of what the stage gives: half way through the fade the two cancel
// at 4.4 kHz. Going out, a tone of 4435 Hz dipped by 38 dB for some
// milliseconds, one of 2093 Hz by 2.7 dB; the sound jumped in time by those 5.4
// samples whenever the stage came or went; and a sound that rose faster
// than the fade met the hard bound at 1 for the first milliseconds.
//
// With all of it, the same tone 6 dB over: 90 dB instead of 30, and no
// sample above 0.985.

pub const BLOCK_SIZE: u32 = 128;

/// Tests only: how often the stage ran on this thread, and how often with
/// denormals not flushed. The stage is called after the engine's
/// block has put the floating point mode back, so each call sets it itself.
pub const TestSeen = struct { calls: u32 = 0, unflushed: u32 = 0 };
pub threadlocal var test_seen: TestSeen = .{};

inline fn note_mode() void {
    if (!builtin.is_test) return;
    test_seen.calls += 1;
    if (!denormals.enabled()) test_seen.unflushed += 1;
}

/// Up to here the curve is a straight line, and below it the stage is not
/// in the signal at all.
pub const KNEE: f64 = 0.90;
/// What the curve tends to.
pub const CEILING: f64 = 0.97;
/// What the limiter lets through.
pub const LIMIT: f64 = 0.985;
/// The limiter holds a peak this long before it lets go, lets go with this
/// time constant, and comes back up with that one.
const HOLD_S: f64 = 0.020;
const RELEASE_S: f64 = 0.100;
const RISE_S: f64 = 0.010;
/// A crest this little under the held one is the same tone's. The points
/// the limiter looks at go over a tone's crests at the beat of the tone and
/// the rate, and find each a little more or less closely (by 0.005 dB for
/// 740 Hz at 44.1 kHz). Slower than the hold, that moved the gain, and
/// lines stood beside every partial, 70 dB down. 0.01 dB, half of what the
/// level may be off.
const STANDS: f64 = 1.0 - 0.00115;
/// How long the stage stays in after the wave was last above the knee.
const STAY_S: f64 = 0.5;
/// A wave whose top is higher than its bottom is deep is clipped on one side
/// more than on the other, and what comes out has a mean the sound did not
/// have. The converter behind is coupled without it: the wave moves by the
/// mean, and its other side goes over full scale. So what goes into the curve
/// is moved by what keeps the mean of what comes out where it came in: the
/// difference of the two, summed up with this time. Shorter, and the bias
/// moves within a period of a low tone (50 ms: its partials 0.25 dB off at 30
/// Hz; 200 ms: 0.016 dB).
const BIAS_S: f64 = 0.200;
/// A signal that is a mean over full scale and little else has no bias that
/// helps: the sum would grow as long as it lasts.
const BIAS_MOST: f64 = 1.0;
/// The bias is out of the signal, and the stage may go out of it too: the
/// last place of 16 bits.
const BIAS_GONE: f64 = 1.0 / 32768.0;
/// Inputs beyond this are bounded before anything else: 60 dB over full
/// scale, and the filters keep numbers they can hold.
const INPUT_LIMIT: f64 = 1.0e3;

/// How far behind its input the output is, always (samples).
pub const LATENCY: u32 = 32;
/// A peak is the highest point of the wave a converter makes of the
/// samples, and that can lie between two of them. A limiter that holds the
/// highest sample for 20 ms finds the crest of a steady tone all the same,
/// because its samples come by every part of the wave in that time. It does
/// not for a wave with many partials (a saw at 262 Hz 6 dB over, its
/// samples at the limit, peaked 0.13 dB over it: at full scale), for the first
/// crests of a sound, or for a tone locked to the sample rate (at a
/// quarter of it, 45 degrees off, the wave is 3 dB over its samples); and
/// what is over full scale between the samples a converter clips. So the
/// limiter looks at the wave at the three quarters between two samples as
/// well. The filter down to the sample rate runs at twice the rate and lets
/// nothing through from half the rate up (band_edge.zig), so what it gives
/// half way between two samples is the wave there. The quarters lie between
/// those, at twice the rate and so far under its half that 8 taps are
/// enough: least squares to a quarter of that rate (24 kHz at 48 kHz),
/// within 0.014 dB up to there. Over 705 tones the peak is read at most
/// 0.003 dB too high. Taps on the samples alone (there were 16) read a
/// partial near half the rate some 7 dB too low half way between, and where
/// it flattens the crest of a tone the limiter took up to 0.35 dB too much.
///
/// What it does not see: the stage wakes on a sample over the knee. A
/// tone locked to the sample rate so that every sample misses its crests
/// (a quarter of the rate, 45 degrees off) can peak over full scale and
/// never wake it.
const PEAK_AHEAD: u32 = 2;
/// The points kept, at twice the sample rate: from 7 before the newest
/// sample to the half behind it.
const PEAK_POINTS: u32 = 10;
const PEAK_DUE: u32 = PEAK_POINTS - 2 - 2 * PEAK_AHEAD;
const QuarterTaps = @Vector(8, f32);
const QUARTER_TAPS: QuarterTaps = .{
    -0.006310240, 0.038408991,  -0.141404227, 0.609305476,
    0.609305476,  -0.141404227, 0.038408991,  -0.006310240,
};

/// The sum of `n` values, in pairs: the same in every build, and no chain
/// of additions one after the other.
fn sum_of(comptime n: comptime_int, values: @Vector(n, f32)) f32 {
    if (n == 1) return values[0];
    const half = n / 2;
    return sum_of(half, std.simd.extract(values, 0, half) + std.simd.extract(values, half, half));
}

/// The highest of four, lane by lane: `@reduce(.Max)` over a vector that is
/// read again is wrong in the Debug backend of Zig 0.15.2 for eight lanes.
fn highest_of_four(values: @Vector(4, f32)) f32 {
    return @max(@max(values[0], values[1]), @max(values[2], values[3]));
}

/// Over how many samples the limiter's gain comes down before a peak. Taken
/// down from one sample to the next, it bent the wave between the two:
/// five tones growing to 12 dB over full scale peaked 0.02 dB over the limit
/// there.
const GLIDE: u32 = 8;
/// The whole samples the curve (5.8 with its filters), the limiter's look
/// ahead and its glide take of LATENCY: they are fed what is LATENCY minus
/// this old.
const STAGE_SAMPLES: u32 = 6 + PEAK_AHEAD + GLIDE;
/// After waking, nothing of the stage is let out for this many samples,
/// then it comes in over RAMP samples. Together they are LATENCY: a sample
/// over the knee finds the stage in.
const WARM: u32 = 12;
const RAMP: u32 = LATENCY - WARM;
/// How long it takes to go out. The curve and its filters are 5.8 samples
/// late and the line can only be a whole number, so a tone lies a fraction of
/// a sample apart in the two: 0.17 up to a few kHz, more towards the top of
/// the band. Crossed within the 20 samples it has to come in in, that bends
/// the tone: under 4435 Hz it left 49 dB down what is no steady tone. No peak
/// waits for the stage to leave, so it takes its time, and 90 dB down is left.
/// A peak that comes while it leaves finds it in: from wherever it is, it is
/// back within RAMP samples, and the peak goes out after LATENCY.
const OUT_S: f64 = 0.050;
/// How much of what came in the stage keeps: LATENCY to give out, and the
/// rest for its filters to settle on when it wakes. Started empty, they
/// ring for some hundred samples near half the sample rate (the slowest of
/// their sections loses a tenth a step), and with only WARM samples behind
/// them the stage came in with that ringing: under a tone of 220 Hz a bend
/// 26 times the tone's own.
const PAST: u32 = 160;
/// How what is kept comes up for the filters to settle on.
const FADE_IN = blk: {
    const count = PAST - (LATENCY - STAGE_SAMPLES);
    const up = count - 24;
    var values = [_]f64{1.0} ** count;
    @setEvalBranchQuota(100_000);
    for (values[0..up], 0..) |*v, i| v.* = 0.5 - 0.5 * @cos(std.math.pi * (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, up));
    break :blk values;
};
/// The mean takes from the top twice, and each is put back where it is
/// taken, with three taps at eight times the sample rate: -a, 1 + 2a, -a.
/// Before the curve: the lines between the samples cut a crest off, and a
/// curve just over its knee hears that. Behind it: the weight of the mean
/// falls on the partials the curve made. One lift behind the curve for both
/// left the third partial of a C8 0.11 dB off what the curve makes of a sine.
/// To 20 kHz at 44.1 kHz the mean and its lift are 0.0003 dB from flat.
const LIFT_BEFORE: f64 = 0.08451;
const LIFT_BEHIND: f64 = 0.08451;
/// Below this difference between two samples, as a share of the larger one
/// but of 1 at least, the curve is taken at one point of the line between
/// them: the second integrals are too close for their difference (with this
/// bound the rounding stays 133 dB down, up to 54 dB over full scale).
const SAME: f64 = 1.0e-3;

const V2 = halfband.V2;
/// Two samples one after the other, each left and right.
const V4 = @Vector(4, f64);

inline fn splat(value: f64) V2 {
    return @splat(value);
}

inline fn wide(value: f64) V4 {
    return @splat(value);
}

/// Two samples as they follow one another, and each of them again.
inline fn both(earlier: V2, later: V2) V4 {
    return std.simd.join(earlier, later);
}
inline fn first_of(pair: V4) V2 {
    return std.simd.extract(pair, 0, 2);
}
inline fn last_of(pair: V4) V2 {
    return std.simd.extract(pair, 2, 2);
}

/// The highest sample of a block, either channel. This is all the stage
/// costs while it is at rest, and every block pays it: eight samples at a
/// time (a loop over single samples is not vectorised, because of what
/// `@max` has to do with a NaN).
fn highest_of(left: []const f32, right: []const f32) f32 {
    const Wide = @Vector(8, f32);
    var peaks: Wide = @splat(0.0);
    var i: usize = 0;
    while (i + 8 <= left.len) : (i += 8) {
        const l: Wide = left[i..][0..8].*;
        const r: Wide = right[i..][0..8].*;
        peaks = @max(peaks, @max(@abs(l), @abs(r)));
    }
    var highest = @reduce(.Max, peaks);
    while (i < left.len) : (i += 1) highest = @max(highest, @max(@abs(left[i]), @abs(right[i])));
    return highest;
}

/// The soft knee.
pub fn curve(v: f64) f64 {
    const a = @abs(v);
    if (a <= KNEE) return v;
    const width = CEILING - KNEE;
    return std.math.copysign(KNEE + width * std.math.tanh((a - KNEE) / width), v);
}

/// The last LATENCY samples of a stereo signal: what goes in comes out that
/// much later, bit for bit. The stage has one, and a host that takes more
/// buses than the main one gets theirs through one each, so they stay in
/// step with it.
pub const Line = DelayLine(LATENCY);

/// The last `length` samples of a stereo signal (the master EQ's line, #483,
/// is another length).
pub fn DelayLine(comptime length: u32) type {
    return struct {
        const This = @This();
        samples: [length][2]f32 = [_][2]f32{.{ 0.0, 0.0 }} ** length,
        at: u32 = 0,

        pub fn pass(self: *This, left: []f32, right: []f32) void {
            var at = self.at;
            for (left, right) |*l, *r| {
                const out = self.samples[at];
                self.samples[at] = .{ l.*, r.* };
                l.* = out[0];
                r.* = out[1];
                at = if (at + 1 == length) 0 else at + 1;
            }
            self.at = at;
        }

        pub fn silent(self: *const This) bool {
            for (self.samples) |pair| {
                if (pair[0] != 0.0 or pair[1] != 0.0) return false;
            }
            return true;
        }
    };
}

/// Li2(-q) / q, 0 to 1: a polynomial of the twelfth degree, 1.3e-12 off.
const DILOGARITHM = [_]f64{
    -0.999999999998271,     0.24999999939120837,    -0.11111107576267423,
    0.06249918893036386,    -0.03999024204122561,   0.027706988436727968,
    -0.020072193299728116,  0.014525576795902412,   -0.009770674032031522,
    0.005544944127333744,   -0.0023648644566601432, 0.0006496961420804741,
    -8.437765844253424e-05,
};

/// The logarithm of 1 + q over 2 s, in powers of s squared, with
/// s = q / (2 + q): 1.5e-15 off for q from 0 to 1.
const LOGARITHM = [_]f64{
    1.0000000000000009,     0.3333333333332574,  0.2000000000204539,
    0.14285714047019574,    0.11111125796946507, 0.09090384380903391,
    0.07703761272644197,    0.06511355962559764, 0.0716618521196046,
    -0.0074914448673295666, 0.17730588668384734,
};

inline fn polynomial(comptime coefficients: []const f64, x: V4) V4 {
    var sum = wide(coefficients[coefficients.len - 1]);
    comptime var i = coefficients.len - 1;
    inline while (i > 0) {
        i -= 1;
        sum = sum * x + wide(coefficients[i]);
    }
    return sum;
}

/// e to the minus x, for x from 0 up, all four at once: the library's takes
/// them one by one. 2^-n e^r with r within half of ln 2, the series of e^r
/// to the twelfth power (1.7e-16 of it left out).
inline fn decay(x: V4) V4 {
    const SERIES = comptime blk: {
        @setEvalBranchQuota(10_000);
        var values: [13]f64 = undefined;
        var value: f64 = 1.0;
        for (&values, 0..) |*v, k| {
            if (k > 0) value /= @as(f64, k);
            v.* = value;
        }
        break :blk values;
    };
    const LOG2_E: f64 = 1.4426950408889634;
    // ln 2 in two parts, the first of so few digits that n times it is exact.
    const LN2_HIGH: f64 = 6.93147180369123816490e-01;
    const LN2_LOW: f64 = 1.90821492927058770002e-10;
    // Past this the curve is at its ceiling to the last digit.
    const held = @min(x, wide(700.0));
    const n = @floor(held * wide(LOG2_E) + wide(0.5));
    const r = (n * wide(LN2_HIGH) - held) + n * wide(LN2_LOW);
    // 2^-n: its exponent as the last digits of a number of 2^52 and more,
    // moved to where an exponent stands.
    const LAST_DIGITS: f64 = 6755399441055744.0;
    const digits: @Vector(4, u64) = @bitCast(wide(1023.0 + LAST_DIGITS) - n);
    const power: V4 = @bitCast(digits << @as(@Vector(4, u6), @splat(52)));
    return polynomial(&SERIES, r) * power;
}

const WIDTH: f64 = CEILING - KNEE;

/// `curve` of four values.
inline fn curve_of(v: V4) V4 {
    const a = @abs(v);
    const q = decay(wide(2.0 / WIDTH) * @max(a - wide(KNEE), wide(0.0)));
    const bent = wide(KNEE) + wide(WIDTH) * (wide(1.0) - q) / (wide(1.0) + q);
    return @select(f64, a <= wide(KNEE), v, @select(f64, v < wide(0.0), -bent, bent));
}

/// The integral of `curve` from 0 to each value, and the integral of that.
const Integrals = struct { first: V4, second: V4 };

inline fn integrals(v: V4) Integrals {
    const a = @abs(v);
    const straight = Integrals{ .first = wide(0.5) * a * a, .second = v * a * a * wide(1.0 / 6.0) };
    const under = a <= wide(KNEE);
    if (@reduce(.And, under)) return straight;
    const over = @max(a - wide(KNEE), wide(0.0));
    const u = over * wide(1.0 / WIDTH);
    const q = decay(u + u);
    // ln cosh u, written so that a large u does not overflow.
    const s = q / (wide(2.0) + q);
    const log_cosh = u + wide(2.0) * s * polynomial(&LOGARITHM, s * s) - wide(std.math.ln2);
    const twice = u * (wide(0.5) * u - wide(std.math.ln2)) + wide(0.5) * (polynomial(&DILOGARITHM, q) * q + wide(std.math.pi * std.math.pi / 12.0));
    const first = wide(0.5 * KNEE * KNEE) + wide(KNEE) * over + wide(WIDTH * WIDTH) * log_cosh;
    const second = wide(KNEE * KNEE) * (wide(KNEE / 6.0) + wide(0.5) * over) + wide(0.5 * KNEE) * over * over + wide(WIDTH * WIDTH * WIDTH) * twice;
    return .{
        .first = @select(f64, under, straight.first, first),
        .second = @select(f64, under, straight.second, @select(f64, v < wide(0.0), -second, second)),
    };
}

/// The curve over the line from one sample to the next, its weight growing
/// from 0 to 1 towards the new one, and the same towards the old one.
const Halves = struct { to_new: V4, to_old: V4 };

inline fn halves_between(old: V4, f_old: Integrals, new: V4, f_new: Integrals) Halves {
    const moved = new - old;
    const top = @max(@abs(old), @abs(new));
    // A straight stretch, or one too short for the integrals: the middle of
    // the weight is two thirds of the way.
    var towards_new = old + wide(2.0 / 3.0) * moved;
    var towards_old = old + wide(1.0 / 3.0) * moved;
    const under = top <= wide(KNEE);
    if (@reduce(.And, under)) return .{ .to_new = wide(0.5) * towards_new, .to_old = wide(0.5) * towards_old };
    const short = @abs(moved) < wide(SAME) * @max(wide(1.0), top);
    if (@reduce(.Or, short)) {
        towards_new = curve_of(towards_new);
        towards_old = curve_of(towards_old);
    }
    const at_points = @select(bool, under, under, short);
    const per = wide(1.0) / @select(f64, at_points, wide(1.0), moved);
    const second = (f_new.second - f_old.second) * per * per;
    return .{
        .to_new = @select(f64, at_points, wide(0.5) * towards_new, f_new.first * per - second),
        .to_old = @select(f64, at_points, wide(0.5) * towards_old, second - f_old.first * per),
    };
}

pub const OutputStage = struct {
    const Self = @This();
    const Second = halfband.Halfband(halfband.SECOND);
    const Third = halfband.Halfband(halfband.THIRD);

    /// Not a half-band filter: that lets the mirror images of partials from
    /// 20 to 24 kHz through, and the curve made tones of them that are no
    /// partials (a saw at 2093 Hz 8 dB over: 53 dB under the sound).
    up_first: band_edge.BandEdge(band_edge.FLAT) = .{},
    up_second: Second = .{},
    up_third: Third = .{},
    down_third: Third = .{},
    down_second: Second = .{},
    down_first: band_edge.BandEdge(band_edge.FLAT) = .{},
    /// At eight times the sample rate: the two samples before, for the taps
    /// before the curve; what they gave last, its integrals, and the half of
    /// the mean towards it; the two means before, for the taps behind.
    came: [2]V2 = .{ splat(0.0), splat(0.0) },
    before: V2 = splat(0.0),
    unmoved_before: V2 = splat(0.0),
    first_before: V2 = splat(0.0),
    second_before: V2 = splat(0.0),
    half_before: V2 = splat(0.0),
    means: [2]V2 = .{ splat(0.0), splat(0.0) },
    /// What the curve gave last at twice the sample rate, left and right,
    /// the oldest first.
    recent: [2][PEAK_POINTS]f32 = .{[_]f32{0.0} ** PEAK_POINTS} ** 2,
    /// The last two quarter points of the wave the limiter looked at.
    points: [2][3]f32 = .{.{ 0.0, 0.0, 0.0 }} ** 2,
    /// The limiter: the peak it holds, for how many samples it has held it,
    /// and its gain. One for both channels: the picture between them stays.
    peak: f64 = 0.0,
    held: u32 = 0,
    gain: f64 = 1.0,
    /// The last GLIDE gains, and the samples that wait for them.
    gains: [GLIDE]f64 = [_]f64{1.0} ** GLIDE,
    waiting: [GLIDE]V2 = [_]V2{splat(0.0)} ** GLIDE,
    glide_at: u32 = 0,
    /// The highest point of the wave it looked at last.
    level: f32 = 0.0,
    /// What the curve's input is moved by, for each channel (BIAS_S), and
    /// by how much of the curve's error a sample at eight times the rate; not
    /// while the stage wakes (`settle`).
    bias: V2 = splat(0.0),
    pull: f64 = 0.0,
    /// What the curve has been off since the bias last moved.
    off: V2 = splat(0.0),
    /// How much of the stage is in the signal, and for how many samples it
    /// has been awake.
    through: f64 = 0.0,
    awake: u32 = 0,
    /// Samples since the wave was last above the knee, at them or between them.
    quiet: u32 = 0,
    /// The last PAST samples that came in, left and right, and where the
    /// oldest lies.
    past: [2][PAST]f32 = .{ [_]f32{0.0} ** PAST, [_]f32{0.0} ** PAST },
    at: u32 = 0,
    /// Out of the signal: nothing is computed and nothing is held.
    resting: bool = true,
    /// Samples the hard bound behind the stage had to touch.
    clamped: u64 = 0,
    /// Whether anything went in since the last `clear`. A plugin at rest
    /// clears the stage and asks whether it is silent in every block; both
    /// went over the whole line each time (#442 AC-B1).
    touched: bool = true,

    /// Go to rest at once. What is in the line stays: it has yet to come out.
    pub fn rest(self: *Self) void {
        const clamped = self.clamped;
        const past = self.past;
        const at = self.at;
        self.* = .{ .clamped = clamped, .past = past, .at = at };
    }

    /// At rest: what comes out is what went in LATENCY samples ago. In
    /// whole pieces, not sample by sample: every block of the engine goes
    /// through here.
    fn pass(self: *Self, left: []f32, right: []f32) void {
        const count = left.len;
        std.debug.assert(count <= PAST - LATENCY);
        const at: usize = self.at;
        inline for (.{ left, right }, 0..) |samples, channel| {
            const ring = &self.past[channel];
            // What came in goes into the ring, over its oldest.
            const first = @min(count, PAST - at);
            @memcpy(ring[at..][0..first], samples[0..first]);
            @memcpy(ring[0 .. count - first], samples[first..]);
            // What comes out: the LATENCY samples before those, and after
            // them the block's own beginning.
            const from_ring = @min(count, LATENCY);
            if (count > LATENCY) std.mem.copyBackwards(f32, samples[LATENCY..], samples[0 .. count - LATENCY]);
            const start = (at + PAST - LATENCY) % PAST;
            const head = @min(from_ring, PAST - start);
            @memcpy(samples[0..head], ring[start..][0..head]);
            @memcpy(samples[head..from_ring], ring[0 .. from_ring - head]);
        }
        self.at = @intCast((at + count) % PAST);
    }

    /// Whether nothing is left to come out.
    pub fn silent(self: *const Self) bool {
        if (!self.touched) return true;
        const lanes = 8;
        const V = @Vector(lanes, f32);
        for (&self.past) |*channel| {
            var sounds: @Vector(lanes, bool) = @splat(false);
            var i: usize = 0;
            while (i + lanes <= PAST) : (i += lanes) {
                const v: V = channel[i..][0..lanes].*;
                sounds = sounds | (v != @as(V, @splat(0.0)));
            }
            if (@reduce(.Or, sounds)) return false;
            for (channel[i..]) |sample| if (sample != 0.0) return false;
        }
        return true;
    }

    /// Up to eight times the sample rate, the curve, and down again.
    /// The sample, and the wave half way to the next one.
    inline fn saturate(self: *Self, x: V2) [2]V2 {
        const twice = [2]V2{ self.up_first.run(splat(2.0) * x), self.up_first.run(splat(0.0)) };
        var halves: [2]V2 = undefined;
        inline for (0..2) |half| {
            const four = self.up_second.up(twice[half]);
            var quarters: [2]V2 = undefined;
            inline for (0..2) |quarter| {
                const eight = self.up_third.up(four[quarter]);
                const shaped = self.shape(eight);
                quarters[quarter] = self.down_third.down(shaped[0], shaped[1]);
            }
            halves[half] = self.down_second.down(quarters[0], quarters[1]);
        }
        // Once a sample, so what is shaped within one does not wait for
        // what came before it.
        self.bias = @min(splat(BIAS_MOST), @max(splat(-BIAS_MOST), self.bias - splat(self.pull) * self.off));
        self.off = splat(0.0);
        const now = self.down_first.run(halves[0]);
        return .{ now, self.down_first.run(halves[1]) };
    }

    /// What the limiter runs with at a sample rate.
    const Limiter = struct {
        hold: u32,
        release: f64,
        rise: f64,

        fn at(rate: f64) Limiter {
            return .{
                // The limiter knows a peak PEAK_AHEAD samples before it
                // leaves and GLIDE more, and holds it that much longer.
                .hold = @as(u32, @intFromFloat(HOLD_S * rate)) + PEAK_AHEAD + GLIDE,
                .release = @exp(-1.0 / (RELEASE_S * rate)),
                .rise = 1.0 - @exp(-1.0 / (RISE_S * rate)),
            };
        }
    };

    /// What the limiter is given a sample by.
    const Seen = struct {
        /// What the curve gave PEAK_AHEAD samples ago.
        due: V2,
        /// The highest point of the wave at that sample and up to the next.
        level: f32,
    };

    /// The top of the curve of fourth degree through a point no lower than
    /// its neighbours, them and the next two, the highest of the four in the
    /// middle. By the points alone the crest of a steady tone was found more
    /// or less closely as the points went over it, the limiter's gain went
    /// with that, and a C8 12 dB over had a line 14 Hz beside it, 87 dB
    /// down. A parabola through three points reads the crest up to 0.012 dB
    /// too high over 705 tones, this one 0.003.
    inline fn crest_of(points: *const [8]f32) f32 {
        const V = @Vector(4, f32);
        const before2: V = points[0..4].*;
        const before: V = points[1..5].*;
        const here: V = points[2..6].*;
        const after: V = points[3..7].*;
        const after2: V = points[4..8].*;
        const none: V = @splat(0.0);
        const no: @Vector(4, bool) = @splat(false);
        const is_top = @select(bool, @abs(here) >= @abs(before), @abs(here) > @abs(after), no);
        if (!@reduce(.Or, is_top)) return 0.0;
        const of = struct {
            inline fn f(x: f32) V {
                return @splat(x);
            }
        }.f;
        // here + x (c1 + x (c2 + x (c3 + x c4))), x in steps of the points.
        const near = after - before;
        const far = after2 - before2;
        const near_sum = before + after;
        const far_sum = before2 + after2;
        const c1 = (of(8.0) * near - far) * of(1.0 / 12.0);
        const c2 = (of(16.0) * near_sum - far_sum - of(30.0) * here) * of(1.0 / 24.0);
        const c3 = (far - of(2.0) * near) * of(1.0 / 12.0);
        const c4 = (far_sum - of(4.0) * near_sum + of(6.0) * here) * of(1.0 / 24.0);
        // The parabola's top, then one step of Newton's from there; each only
        // where the curve bends down towards the crest, and never further
        // than a little over half way to the next point.
        const reach = of(0.6);
        const up = @select(f32, here < none, of(-1.0), of(1.0));
        const bends = c2 * up < none;
        var x = @select(f32, bends, -c1 / (of(2.0) * @select(f32, bends, c2, of(1.0))), none);
        x = @min(reach, @max(-reach, x));
        const slope = c1 + x * (of(2.0) * c2 + x * (of(3.0) * c3 + x * of(4.0) * c4));
        const bend = of(2.0) * c2 + x * (of(6.0) * c3 + x * of(12.0) * c4);
        const still_bends = bend * up < none;
        const step = @select(f32, still_bends, slope / @select(f32, still_bends, bend, of(1.0)), none);
        x = @min(reach, @max(-reach, x - step));
        const top = @abs(here + x * (c1 + x * (c2 + x * (c3 + x * c4))));
        return highest_of_four(@select(f32, is_top, top, none));
    }

    /// Takes what the curve gave now, and looks at the wave around the
    /// sample that is due.
    inline fn look(self: *Self, saturated: [2]V2) Seen {
        var seen = Seen{ .due = undefined, .level = 0.0 };
        inline for (0..2) |channel| {
            const recent = &self.recent[channel];
            const moved: [PEAK_POINTS - 2]f32 = recent[2..].*;
            recent.* = moved ++ [2]f32{ @floatCast(saturated[0][channel]), @floatCast(saturated[1][channel]) };
            // Four points from the sample that is due: it, the first
            // quarter, the half, the last quarter. Before them the three
            // quarters up to it, behind them the next sample.
            const points: [8]f32 = .{
                self.points[channel][0],
                self.points[channel][1],
                self.points[channel][2],
                recent[PEAK_DUE],
                quarter_after(recent[PEAK_DUE - 3 ..][0..8].*),
                recent[PEAK_DUE + 1],
                quarter_after(recent[PEAK_DUE - 2 ..][0..8].*),
                recent[PEAK_DUE + 2],
            };
            self.points[channel] = points[4..7].*;
            for (points[3..7]) |point| seen.level = @max(seen.level, @abs(point));
            seen.level = @max(seen.level, crest_of(&points));
            seen.due[channel] = recent[PEAK_DUE];
        }
        return seen;
    }

    /// The wave between the middle two of eight points.
    inline fn quarter_after(around: QuarterTaps) f32 {
        return sum_of(8, around * QUARTER_TAPS);
    }

    /// The limiter: takes what the curve gave now and gives what it gave
    /// PEAK_AHEAD and GLIDE samples ago, at the gain that bounds the wave
    /// around it.
    inline fn limit(self: *Self, saturated: [2]V2, limiter: Limiter) V2 {
        const seen = self.look(saturated);
        self.level = seen.level;
        if (seen.level >= self.peak * STANDS) {
            self.peak = @max(self.peak, seen.level);
            self.held = 0;
        } else if (self.held < limiter.hold) {
            self.held += 1;
        } else {
            self.peak *= limiter.release;
        }
        const wanted = if (self.peak > LIMIT) LIMIT / self.peak else 1.0;
        self.gain = if (wanted < self.gain) wanted else self.gain + limiter.rise * (wanted - self.gain);
        self.gains[self.glide_at] = self.gain;
        // The mean of the gains from the next sample on: none of them is
        // higher than the one the sample itself asks for, as a peak is held.
        // In two halves: a sum over eight is wrong in the Debug backend.
        const first: V4 = self.gains[0..4].*;
        const last: V4 = self.gains[4..8].*;
        return self.wait(seen.due) * splat(@reduce(.Add, first + last) / GLIDE);
    }

    /// Takes a sample and gives the one from GLIDE samples ago.
    inline fn wait(self: *Self, sample: V2) V2 {
        const out = self.waiting[self.glide_at];
        self.waiting[self.glide_at] = sample;
        self.glide_at = if (self.glide_at + 1 == GLIDE) 0 else self.glide_at + 1;
        return out;
    }

    /// Waking: the curve and its filters run over what the stage has kept,
    /// up to the sample before the one they are fed next, and nothing of it
    /// is heard. The limiter does not run: the filters start on that signal
    /// out of silence and overshoot, and a limiter that took that for a peak
    /// held it for 20 ms: the stage came in 0.3 % too low, with a bend
    /// where it began to (2.2 times the tone's own under 220 Hz). What they
    /// run over comes up from nothing over a raised cosine: cut on, it sets
    /// the last filter ringing at its edge, and that rings for 300 samples.
    fn settle(self: *Self) void {
        const count = PAST - (LATENCY - STAGE_SAMPLES);
        for (0..count) |k| {
            const i = (self.at + k) % PAST;
            const in = splat(FADE_IN[k]);
            _ = self.wait(self.look(self.saturate(in * V2{ self.past[0][i], self.past[1][i] })).due);
        }
    }

    /// Rest, and the line empty: for when the stage is taken out of the
    /// signal, so that nothing old comes out when it is put back.
    pub fn clear(self: *Self) void {
        if (!self.touched) return;
        const clamped = self.clamped;
        self.* = .{ .clamped = clamped, .touched = false };
    }

    /// A block of silence while nothing sounds. What is still in the line,
    /// and in the stage if it is in, comes out; after that this costs a
    /// look at the line.
    pub fn idle(self: *Self, left: []f32, right: []f32, sample_rate: f32) void {
        note_mode();
        if (self.resting and self.silent()) return;
        self.process(left, right, sample_rate);
    }

    /// Bound `left` and `right` in place, LATENCY samples late. While no
    /// sample is above the knee and the stage is at rest, they are otherwise
    /// not touched. They have to be numbers: the stage has a memory and
    /// would keep what is not one.
    pub fn process(self: *Self, left: []f32, right: []f32, sample_rate: f32) void {
        note_mode();
        std.debug.assert(left.len == right.len);
        self.touched = true;
        const rate: f64 = sample_rate;
        if (self.resting) {
            if (highest_of(left, right) <= KNEE) return self.pass(left, right);
            const clamped = self.clamped;
            const past = self.past;
            const at = self.at;
            self.* = .{ .resting = false, .clamped = clamped, .past = past, .at = at };
            self.settle();
        }
        const stay: u32 = @intFromFloat(STAY_S * rate);
        const limiter = Limiter.at(rate);
        const step: f64 = 1.0 / @as(f64, RAMP);
        const step_out: f64 = 1.0 / (OUT_S * rate);
        self.pull = 1.0 / (BIAS_S * 8.0 * rate);
        for (left, right) |*l, *r| {
            // The line: what came LATENCY samples ago goes on, what came
            // STAGE_SAMPLES later than that goes into the stage.
            const now = [2]f32{ l.*, r.* };
            const old_at = (self.at + PAST - LATENCY) % PAST;
            const fed_at = (self.at + PAST - LATENCY + STAGE_SAMPLES) % PAST;
            const old = [2]f32{ self.past[0][old_at], self.past[1][old_at] };
            const fed = [2]f32{ self.past[0][fed_at], self.past[1][fed_at] };
            self.past[0][self.at] = now[0];
            self.past[1][self.at] = now[1];
            self.at = if (self.at + 1 == PAST) 0 else self.at + 1;

            const loudest = @max(@abs(now[0]), @abs(now[1]));
            self.quiet = if (loudest > KNEE) 0 else self.quiet +| 1;
            const direct = V2{ old[0], old[1] };
            const x = @min(splat(INPUT_LIMIT), @max(splat(-INPUT_LIMIT), V2{ fed[0], fed[1] }));

            const limited = self.limit(self.saturate(x), limiter);
            // Over the knee between the samples is over it: a tone whose
            // samples all miss its crests would leave the stage at its full
            // height, and a bias the curve still asks for would never go.
            if (self.level > KNEE) self.quiet = 0;

            // In over the signal from the line, and out again, once nothing
            // is over the knee and the bias has gone (some two seconds more at most).
            if (self.quiet < stay or @reduce(.Max, @abs(self.bias)) > BIAS_GONE) {
                self.awake +|= 1;
                if (self.awake > WARM) self.through = @min(1.0, self.through + step);
            } else {
                self.through = @max(0.0, self.through - step_out);
            }
            const y = direct + splat(self.through) * (limited - direct);
            inline for (.{ l, r }, 0..) |out, channel| {
                const value = y[channel];
                if (@abs(value) > 1.0) self.clamped += 1;
                out.* = @floatCast(std.math.clamp(value, -1.0, 1.0));
            }
        }
        if (self.quiet >= stay and self.through == 0.0) self.rest();
    }

    /// Two samples at eight times the sample rate: the taps before the
    /// curve, its mean around the sample before each, the taps behind.
    inline fn shape(self: *Self, pair: [2]V2) [2]V2 {
        const unmoved = wide(1.0 + 2.0 * LIFT_BEFORE) * both(self.came[0], pair[0]) - wide(LIFT_BEFORE) * (both(pair[0], pair[1]) + both(self.came[1], self.came[0]));
        self.came = .{ pair[1], pair[0] };
        const samples = unmoved + both(self.bias, self.bias);
        const found = integrals(samples);
        const found_before = Integrals{
            .first = both(self.first_before, first_of(found.first)),
            .second = both(self.second_before, first_of(found.second)),
        };
        const halves = halves_between(both(self.before, first_of(samples)), found_before, samples, found);
        const means = both(self.half_before, first_of(halves.to_new)) + halves.to_old;
        self.half_before = last_of(halves.to_new);
        self.first_before = last_of(found.first);
        self.second_before = last_of(found.second);
        self.before = last_of(samples);
        // What the curve did, at the curve itself: what comes out of the
        // stage is six samples later, and a bias that follows a tone that
        // late is no longer a quarter of a period behind it: it drives the
        // curve harder or less (a partial 51 dB down was 0.05 dB off).
        const errors = means - both(self.unmoved_before, first_of(unmoved));
        self.unmoved_before = last_of(unmoved);
        self.off += first_of(errors) + last_of(errors);
        const out = wide(1.0 + 2.0 * LIFT_BEHIND) * both(self.means[0], first_of(means)) - wide(LIFT_BEHIND) * (means + both(self.means[1], self.means[0]));
        self.means = .{ last_of(means), first_of(means) };
        return .{ first_of(out), last_of(out) };
    }
};

// ── Tests ────────────────────────────────────────────────────────────

const RATE: f64 = 48_000.0;

/// A sine on both channels through `stage`, block after block; `each` is
/// handed every sample that came out on the left with the one that went in
/// LATENCY samples before it (silence, for the first of them).
fn play(stage: *OutputStage, position: *usize, hz: f64, amplitude: f64, blocks: usize, context: anytype) void {
    for (0..blocks) |_| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        var dry: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right, &dry) |*l, *r, *d| {
            const value: f32 = @floatCast(amplitude * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(position.*)) / RATE));
            l.* = value;
            r.* = value;
            d.* = if (position.* < LATENCY) 0.0 else @floatCast(amplitude * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(position.* - LATENCY)) / RATE));
            position.* += 1;
        }
        stage.process(&left, &right, RATE);
        for (left, dry) |out, in| context.each(in, out);
    }
}

test "cleared the stage is as new but for its count of clamped samples, and knows what is in its line wherever it lies (#442)" {
    var stage = OutputStage{};
    stage.clamped = 7;
    stage.clear();
    try std.testing.expect(stage.silent());
    // One sample in the line, at each place of it in turn.
    for (0..PAST) |k| {
        for (0..2) |channel| {
            var left = [_]f32{0.0} ** 1;
            var right = [_]f32{0.0} ** 1;
            for (0..k) |_| stage.process(&left, &right, RATE);
            left[0] = if (channel == 0) 0.25 else 0.0;
            right[0] = if (channel == 1) 0.25 else 0.0;
            stage.process(&left, &right, RATE);
            try std.testing.expect(!stage.silent());
            stage.clear();
            try std.testing.expect(stage.silent());
            const fresh = OutputStage{ .clamped = 7, .touched = false };
            try std.testing.expectEqual(fresh, stage);
            // A second clear writes nothing and changes nothing.
            stage.clear();
            try std.testing.expectEqual(fresh, stage);
        }
    }
}

/// The integrals at one value by the library's functions.
fn integrals_at(v: f64) struct { first: f64, second: f64 } {
    const a = @abs(v);
    if (a <= KNEE) return .{ .first = 0.5 * a * a, .second = v * a * a / 6.0 };
    const over = a - KNEE;
    const u = over / WIDTH;
    const q = @exp(-2.0 * u);
    var dilogarithm: f64 = 0.0;
    var i = DILOGARITHM.len;
    while (i > 0) {
        i -= 1;
        dilogarithm = dilogarithm * q + DILOGARITHM[i];
    }
    const twice = u * (0.5 * u - std.math.ln2) + 0.5 * (dilogarithm * q + std.math.pi * std.math.pi / 12.0);
    return .{
        .first = 0.5 * KNEE * KNEE + KNEE * over + WIDTH * WIDTH * (u + std.math.log1p(q) - std.math.ln2),
        .second = std.math.copysign(KNEE * KNEE * (KNEE / 6.0 + 0.5 * over) + 0.5 * KNEE * over * over + WIDTH * WIDTH * WIDTH * twice, v),
    };
}

test "the curve and its integrals four at a time are the library's, from silence to 60 dB over" {
    var worst = [_]f64{0.0} ** 3;
    var v: f64 = 1.0e-6;
    while (v < INPUT_LIMIT * 1.5) : (v *= 1.0007) {
        // One lane under the knee, whatever the others do.
        const at: [4]f64 = .{ v, -v, 0.3, v * 1.3 };
        const found = integrals(at);
        const bent = curve_of(at);
        for (at, 0..) |x, lane| {
            const want = integrals_at(x);
            worst[0] = @max(worst[0], @abs(bent[lane] - curve(x)));
            worst[1] = @max(worst[1], @abs(found.first[lane] - want.first) / @max(1.0, want.first));
            worst[2] = @max(worst[2], @abs(found.second[lane] - want.second) / @max(1.0, @abs(want.second)));
        }
    }
    std.debug.print("\nfour at a time: curve {d:.18}, integrals {d:.18} and {d:.18} off\n", .{ worst[0], worst[1], worst[2] });
    // Some units of the last place of a number around 1.
    for (worst) |w| try std.testing.expect(w < 2.0e-15);
}

test "the integrals are the integrals of the curve, and the curve is smooth at the knee" {
    const h = 1.0e-5;
    var worst: f64 = 0.0;
    var worst_second: f64 = 0.0;
    var v: f64 = -6.0;
    while (v <= 6.0) : (v += 0.00173) {
        const above = integrals_at(v + h);
        const below = integrals_at(v - h);
        worst = @max(worst, @abs((above.first - below.first) / (2.0 * h) - curve(v)));
        worst_second = @max(worst_second, @abs((above.second - below.second) / (2.0 * h) - integrals_at(v).first));
    }
    try std.testing.expect(worst < 1.0e-8);
    try std.testing.expect(worst_second < 1.0e-8);
    try std.testing.expectEqual(@as(f64, 0.0), integrals_at(0.0).first);
    try std.testing.expectEqual(@as(f64, 0.0), integrals_at(0.0).second);
    // Value and slope are continuous at the knee, and so is the bend: the
    // tanh sets off like a straight line.
    try std.testing.expectApproxEqAbs(KNEE, curve(KNEE + 1.0e-9), 1.0e-8);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), (curve(KNEE + 1.0e-4) - curve(KNEE)) / 1.0e-4, 1.0e-4);
    // And it never reaches the ceiling, however far it is driven.
    try std.testing.expect(curve(100.0) <= CEILING);
    try std.testing.expect(curve(-100.0) >= -CEILING);
}

/// The mean of the last `n` samples, and the highest of them without it.
fn mean_and_rest(out: []const f32) [2]f64 {
    var mean: f64 = 0.0;
    for (out) |v| mean += v;
    mean /= @floatFromInt(out.len);
    var top: f64 = 0.0;
    for (out) |v| top = @max(top, @abs(v - mean));
    return .{ mean, top };
}

test "a wave higher than it is deep comes out of the stage without a mean: half a second on, coupled, it is within full scale; the other channel's wave is its own" {
    // A saw of 69 partials whose partials are turned by 0.8, and a pulse a
    // twentieth of the period long, upside down on the right. Their mean is 0.
    const hz = 261.6;
    const count: usize = @intFromFloat(1.6 * RATE);
    const in = try std.testing.allocator.alloc([2]f32, count);
    defer std.testing.allocator.free(in);
    for (0..2) |wave| {
        var top: f64 = 0.0;
        for (in, 0..) |*pair, n| {
            const turn = hz * @as(f64, @floatFromInt(n)) / RATE;
            var v: f64 = 0.0;
            for (1..70) |h| {
                const k: f64 = @floatFromInt(h);
                const height = if (wave == 0) 1.0 / k else @sin(std.math.pi * k / 20.0) / k;
                v += height * @sin(2.0 * std.math.pi * @mod(k * turn, 1.0) + (if (wave == 0) @as(f64, 0.8) else 0.5 * std.math.pi));
            }
            pair.* = .{ @floatCast(v), @floatCast(-v) };
            top = @max(top, @abs(v));
        }
        const scale: f32 = @floatCast(2.0 / top);
        for (in) |*pair| pair.* = .{ pair[0] * scale, pair[1] * scale };
        var stage = OutputStage{};
        const out = try std.testing.allocator.alloc([2]f32, count);
        defer std.testing.allocator.free(out);
        var at: usize = 0;
        while (at + BLOCK_SIZE <= count) : (at += BLOCK_SIZE) {
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (in[at..][0..BLOCK_SIZE], &l, &r) |pair, *a, *b| {
                a.* = pair[0];
                b.* = pair[1];
            }
            stage.process(&l, &r, RATE);
            for (out[at..][0..BLOCK_SIZE], l, r) |*pair, a, b| pair.* = .{ a, b };
        }
        // 48 periods, from half a second on and again at the end.
        const span: usize = @intFromFloat(@round(48.0 * RATE / hz));
        for ([_]usize{ @intFromFloat(0.5 * RATE), at - span }) |from| {
            for (0..2) |channel| {
                var part: [16384]f32 = undefined;
                var plain: [16384]f32 = undefined;
                for (part[0..span], plain[0..span], 0..) |*p, *q, n| {
                    p.* = out[from + n][channel];
                    q.* = @floatCast(curve(in[from + n][channel]));
                }
                const got = mean_and_rest(part[0..span]);
                const was = mean_and_rest(plain[0..span]);
                std.debug.print("\n[output stage] {s}, channel {d}, at {d:.2} s: mean {d:.5}, highest without it {d:.4}; the curve alone {d:.5}, {d:.4}\n", .{ if (wave == 0) "turned saw" else "pulse", channel, @as(f64, @floatFromInt(from)) / RATE, got[0], got[1], was[0], was[1] });
                try std.testing.expect(got[1] > 0.5);
                // The limiter leaves 1 - LIMIT to full scale: a mean of less
                // than that does not take the other side over it. The curve
                // alone makes one of more.
                try std.testing.expect(@abs(got[0]) < 1.0 - LIMIT);
                try std.testing.expect(got[1] <= 1.0);
                try std.testing.expect(@abs(was[0]) > 1.0 - LIMIT);
            }
        }
    }
}

test "the bias leaves without a step: the stage goes out once it is gone, after a one-sided wave and after a mean of twice full scale" {
    for (0..2) |case| {
        var stage = OutputStage{};
        const loud: usize = 400 * BLOCK_SIZE;
        var line = [_]f32{0.0} ** LATENCY;
        var at: usize = 0;
        var most: f64 = 0.0;
        var after: usize = 0;
        var last: f64 = 0.0;
        var leap: f64 = 0.0;
        while (after < 4 * 375) : (at += BLOCK_SIZE) {
            var l: [BLOCK_SIZE]f32 = undefined;
            for (&l, 0..) |*v, i| {
                const n = at + i;
                const phase = 2.0 * std.math.pi * 100.0 * @as(f64, @floatFromInt(n)) / RATE;
                v.* = if (n >= loud) @floatCast(0.5 * @sin(phase)) else if (case == 1) 2.0 else @floatCast(1.2 * (@sin(phase) + 0.6 * @cos(2.0 * phase)));
            }
            var r = l;
            const before = l;
            stage.process(&l, &r, RATE);
            most = @max(most, @abs(stage.bias[0]));
            // What the stage does to the wave: its step from sample to sample.
            for (l, 0..) |v, i| {
                const dry = if (i < LATENCY) line[i] else before[i - LATENCY];
                const off = @as(f64, v) - dry;
                // From where the stage went out before there was a bias: the
                // limiter has let go by then.
                if (at + i > loud + @as(usize, @intFromFloat(STAY_S * RATE))) leap = @max(leap, @abs(off - last));
                last = off;
            }
            line = before[BLOCK_SIZE - LATENCY ..].*;
            if (at >= loud) after += 1;
            if (stage.resting) break;
        }
        std.debug.print("\n[output stage] {s}: bias up to {d:.3}; at rest {d:.2} s after it; largest step of what the stage adds {d:.7}\n", .{ if (case == 0) "one-sided wave" else "a mean of 2", most, @as(f64, @floatFromInt(after * BLOCK_SIZE)) / RATE, leap });
        try std.testing.expect(most > 0.05 and most <= BIAS_MOST);
        try std.testing.expect(stage.resting);
        // The bias falls by a 9600th of itself a sample and goes out from the
        // last place of 16 bits. Sent out at STAY_S, what was left of it left
        // over RAMP samples, some five hundred times as fast.
        try std.testing.expect(leap < BIAS_MOST / (BIAS_S * RATE));
    }
}

test "below the knee the signal comes out LATENCY samples later, bit for bit, and the stage rests" {
    var stage = OutputStage{};
    const Same = struct {
        differing: usize = 0,
        fn each(self: *@This(), in: f32, out: f32) void {
            if (in != out) self.differing += 1;
        }
    };
    var same = Same{};
    var position: usize = 0;
    play(&stage, &position, 440.0, 0.89, 200, &same);
    try std.testing.expectEqual(@as(usize, 0), same.differing);
    try std.testing.expect(stage.resting);
}

/// Lines of the spectrum the tone of the tests sits on: 5715 * 48000 / 65536
/// is 4185.8 Hz, the highest C of a piano.
const SPECTRUM_SAMPLES: usize = 1 << 16;
const TONE_LINE: usize = 5715;

const Measured = struct { folded_db: f64, highest: f64, clamped: u64 };

/// A tone on `line` of the spectrum at `amplitude`, through the stage until
/// it has settled, then measured over 65536 samples: the energy up to 20 kHz
/// on no harmonic of the tone against all of it up to 20 kHz, and the
/// highest sample.
/// The first half period of a tone has a mean, the bias answers it, and the
/// even partials that makes go with it: the bias acts only in the share of
/// the period that is not clipped, so slower than BIAS_S. For a sine 6 dB
/// over, 14 dB a second; from 88 dB down at 1 s to the 120 asked of the 440 Hz
/// tone, 2.3 s more, and as much again for a margin.
const SETTLE_S: f64 = 6.0;
const SETTLE_BLOCKS: usize = @intFromFloat(SETTLE_S * RATE / @as(f64, BLOCK_SIZE));

fn measure(line: usize, amplitude: f64) !Measured {
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(im);
    @memset(im, 0.0);
    const hz = @as(f64, @floatFromInt(line)) * RATE / @as(f64, @floatFromInt(SPECTRUM_SAMPLES));
    var stage = OutputStage{};
    // Time for the stage to settle (SETTLE_S), then 512 blocks of 128.
    const Collect = struct {
        into: []f64,
        skip: usize,
        seen: usize = 0,
        highest: f64 = 0.0,
        fn each(self: *@This(), _: f32, out: f32) void {
            if (self.seen >= self.skip) {
                self.into[self.seen - self.skip] = out;
                self.highest = @max(self.highest, @abs(@as(f64, out)));
            }
            self.seen += 1;
        }
    };
    var collect = Collect{ .into = re, .skip = SETTLE_BLOCKS * BLOCK_SIZE };
    var position: usize = 0;
    play(&stage, &position, hz, amplitude, SETTLE_BLOCKS, &collect);
    const clamped_while_settling = stage.clamped;
    play(&stage, &position, hz, amplitude, SPECTRUM_SAMPLES / BLOCK_SIZE, &collect);
    spectrum_mod.transform(re, im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(SPECTRUM_SAMPLES)) / RATE);
    var all: f64 = 0.0;
    var off: f64 = 0.0;
    for (1..top + 1) |k| {
        const power = re[k] * re[k] + im[k] * im[k];
        all += power;
        if (k % line != 0) off += power;
    }
    return .{
        .folded_db = 10.0 * @log10(off / all + 1e-30),
        .highest = collect.highest,
        .clamped = stage.clamped - clamped_while_settling,
    };
}

test "a tone over full scale: bounded, and nothing folded back that could be heard" {
    // What stood here before gave 30 dB for the first of these. The limits
    // are 10 dB above what a model of the stage gives.
    const Case = struct { name: []const u8, line: usize, amplitude: f64, limit_db: f64 };
    for ([_]Case{
        .{ .name = "4186 Hz, 6 dB over", .line = TONE_LINE, .amplitude = 2.0, .limit_db = -80.0 },
        .{ .name = "4186 Hz, 12 dB over", .line = TONE_LINE, .amplitude = 4.0, .limit_db = -75.0 },
        .{ .name = "2093 Hz, 6 dB over", .line = 2858, .amplitude = 2.0, .limit_db = -75.0 },
        .{ .name = "1047 Hz, 6 dB over", .line = 1429, .amplitude = 2.0, .limit_db = -85.0 },
        .{ .name = "7040 Hz, 6 dB over", .line = 9612, .amplitude = 2.0, .limit_db = -62.0 },
        .{ .name = "440 Hz, 6 dB over", .line = 601, .amplitude = 2.0, .limit_db = -120.0 },
        .{ .name = "4186 Hz, just over the knee", .line = TONE_LINE, .amplitude = 0.95, .limit_db = -75.0 },
    }) |case| {
        const found = try measure(case.line, case.amplitude);
        std.debug.print("\n[WP-091] output stage, {s}: {d:.1} dB folded back below 20 kHz, highest sample {d:.4}\n", .{ case.name, found.folded_db, found.highest });
        try std.testing.expect(found.folded_db < case.limit_db);
        try std.testing.expect(found.highest <= LIMIT + 1.0e-3);
        // Settled, the hard bound behind the stage has nothing to do.
        try std.testing.expectEqual(@as(u64, 0), found.clamped);
    }
}

test "a bright saw over full scale: the mirror images of its partials between 20 and 24 kHz make no tones" {
    // The tone above has no partial up there. Through a half-band filter on
    // the way up this saw left lines 53 dB under it that are none of its own.
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(SPECTRUM_SAMPLES)) / RATE);
    for ([_]usize{ 1429, 2858, TONE_LINE }) |line| {
        // One period of the spectrum, every partial under half the rate, 8 dB over.
        for (re, 0..) |*v, i| {
            v.* = 0.0;
            var k: usize = 1;
            while (k * line < SPECTRUM_SAMPLES / 2) : (k += 1) {
                const turn = @as(f64, @floatFromInt(i * line * k % SPECTRUM_SAMPLES)) / @as(f64, @floatFromInt(SPECTRUM_SAMPLES));
                v.* += 2.5 * 2.0 / std.math.pi * @sin(2.0 * std.math.pi * turn) / @as(f64, @floatFromInt(k));
            }
        }
        var stage = OutputStage{};
        // Round and round until it has settled; the last round is measured.
        const rounds = (SETTLE_BLOCKS * BLOCK_SIZE) / SPECTRUM_SAMPLES + 2;
        var left: [BLOCK_SIZE]f32 = undefined;
        for (0..rounds) |round| for (0..SPECTRUM_SAMPLES / BLOCK_SIZE) |b| {
            for (&left, re[b * BLOCK_SIZE ..][0..BLOCK_SIZE]) |*l, v| l.* = @floatCast(v);
            var right = left;
            stage.process(&left, &right, RATE);
            if (round + 1 == rounds) for (im[b * BLOCK_SIZE ..][0..BLOCK_SIZE], left) |*v, l| {
                v.* = l;
            };
        };
        @memcpy(re, im);
        @memset(im, 0.0);
        spectrum_mod.transform(re, im);
        var all: f64 = 0.0;
        var off: f64 = 0.0;
        for (1..top + 1) |k| {
            const power = re[k] * re[k] + im[k] * im[k];
            all += power;
            if (k % line != 0) off += power;
        }
        const folded_db = 10.0 * @log10(off / all + 1e-30);
        std.debug.print("\n[output stage] saw at {d:.0} Hz, 8 dB over: {d:.1} dB folded back below 20 kHz\n", .{ @as(f64, @floatFromInt(line)) * RATE / SPECTRUM_SAMPLES, folded_db });
        try std.testing.expect(all > 1.0);
        try std.testing.expect(folded_db < -80.0);
    }
}

/// The level of the sine with `cycles` in `x`.
fn line_of(x: []const f64, cycles: usize) f64 {
    const w = 2.0 * std.math.pi * @as(f64, @floatFromInt(cycles)) / @as(f64, @floatFromInt(x.len));
    const c = 2.0 * @cos(w);
    var s1: f64 = 0.0;
    var s2: f64 = 0.0;
    for (x) |sample| {
        const s0 = sample + c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return 2.0 * @sqrt(@max(0.0, s1 * s1 + s2 * s2 - c * s1 * s2)) / @as(f64, @floatFromInt(x.len));
}

/// The sine with `cycles` in `x` as its two parts: along sin and along cos.
fn parts_of(x: []const f64, cycles: usize) [2]f64 {
    var sums = [2]f64{ 0.0, 0.0 };
    for (x, 0..) |sample, i| {
        const turn = @as(f64, @floatFromInt(i * cycles % x.len)) / @as(f64, @floatFromInt(x.len));
        sums[0] += sample * @sin(2.0 * std.math.pi * turn);
        sums[1] += sample * @cos(2.0 * std.math.pi * turn);
    }
    const scale = 2.0 / @as(f64, @floatFromInt(x.len));
    return .{ scale * sums[0], scale * sums[1] };
}

/// Partial k of the curve over a sine of `amplitude`: what the stage has to
/// give, with nothing of its own filters, taps or means in it.
fn curve_partial(amplitude: f64, k: usize) f64 {
    const points = 1 << 14;
    var sum: f64 = 0.0;
    for (0..points) |i| {
        const turn = (@as(f64, @floatFromInt(i)) + 0.5) / points;
        sum += curve(amplitude * @sin(2.0 * std.math.pi * turn)) * @sin(2.0 * std.math.pi * turn * @as(f64, @floatFromInt(k)));
    }
    return 2.0 * sum / points;
}

test "the partials of a tone over full scale are the curve's own: the sum up to 20 kHz within 0.02 dB, each within 0.05, its level within 0.02" {
    const allocator = std.testing.allocator;
    const n = 1 << 15;
    const out = try allocator.alloc(f64, n);
    defer allocator.free(out);
    var worst_sum: f64 = 0.0;
    var worst_one: f64 = 0.0;
    var worst_level: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |rate| for ([_]f64{ 220.0, 987.77, 2093.0, 4186.0, 6271.9 }) |near_hz| for ([_]f64{ 1.0, 3.0, 6.0, 12.0 }) |over_db| {
        // An odd number of cycles: no partial folds onto another one.
        const cycles = 2 * @as(usize, @intFromFloat(near_hz * n / rate / 2.0)) + 1;
        const hz = @as(f64, @floatFromInt(cycles)) * rate / n;
        const amplitude = std.math.pow(f64, 10.0, over_db / 20.0);
        var stage = OutputStage{};
        const settle_blocks = @as(usize, @intFromFloat(1.5 * rate)) / BLOCK_SIZE;
        for (0..settle_blocks + n / BLOCK_SIZE) |b| {
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            for (&left, &right, 0..) |*l, *r, i| {
                const turn = @as(f64, @floatFromInt((b * BLOCK_SIZE + i) * cycles % n)) / n;
                l.* = @floatCast(amplitude * @sin(2.0 * std.math.pi * turn));
                r.* = l.*;
            }
            stage.process(&left, &right, rate);
            if (b >= settle_blocks) for (left, out[(b - settle_blocks) * BLOCK_SIZE ..][0..BLOCK_SIZE]) |v, *o| {
                o.* = v;
            };
        }
        const is = line_of(out, cycles);
        const want = curve_partial(amplitude, 1);
        try std.testing.expect(is > 0.5);
        var sums = [2]f64{ 0.0, 0.0 };
        var k: usize = 3;
        while (@as(f64, @floatFromInt(k)) * hz <= 20000.0) : (k += 2) {
            const one = [2]f64{ line_of(out, k * cycles) / is, @abs(curve_partial(amplitude, k)) / want };
            sums = .{ sums[0] + one[0] * one[0], sums[1] + one[1] * one[1] };
            if (one[1] <= 1e-3) continue;
            const off = @abs(20.0 * std.math.log10(one[0] / one[1]));
            if (off > worst_one) std.debug.print("\n[output stage] {d:.0} Hz at {d:.0}, {d:.0} dB over: partial {d} {d:.4} dB off\n", .{ hz, rate, over_db, k, off });
            worst_one = @max(worst_one, off);
        }
        if (sums[1] > 0.0) worst_sum = @max(worst_sum, @abs(10.0 * std.math.log10(sums[0] / sums[1])));
        // The limiter holds the wave's peak. How high the wave of the partials
        // under half the rate stands depends on how they lie to each other,
        // and the half-band filters turn them (a sine 6 dB over at 6.3 kHz
        // peaks 2.9 dB higher for it): their heights from the curve, where
        // they lie from what came out.
        var wave = [_]f64{0.0} ** 2048;
        k = 1;
        while (@as(f64, @floatFromInt(k)) * hz < 0.5 * rate) : (k += 2) {
            const one = parts_of(out, k * cycles);
            const as_made = @abs(curve_partial(amplitude, k)) / @max(1e-12, @sqrt(one[0] * one[0] + one[1] * one[1]));
            // What the filters leave of the partials over 20 kHz they say themselves.
            const height = if (@as(f64, @floatFromInt(k)) * hz <= 20000.0) as_made else want / is;
            for (&wave, 0..) |*w, i| {
                const at = 2.0 * std.math.pi * @as(f64, @floatFromInt(i * k % 2048)) / 2048.0;
                w.* += height * (one[0] * @sin(at) + one[1] * @cos(at));
            }
        }
        var peak: f64 = 0.0;
        for (wave) |w| peak = @max(peak, @abs(w));
        const level = 20.0 * std.math.log10(is / (want * @min(1.0, LIMIT / peak)));
        if (@abs(level) > worst_level) std.debug.print("\n[output stage] {d:.0} Hz at {d:.0}, {d:.0} dB over: level {d:.4} dB off\n", .{ hz, rate, over_db, level });
        worst_level = @max(worst_level, @abs(level));
    };
    std.debug.print("\n[output stage] off the curve alone: the partials together {d:.4} dB, one {d:.4} dB, the level {d:.4} dB\n", .{ worst_sum, worst_one, worst_level });
    try std.testing.expect(worst_sum <= 0.02);
    try std.testing.expect(worst_one <= 0.05);
    try std.testing.expect(worst_level <= 0.02);
}

test "no sample leaves above 1, whatever comes in and however fast" {
    var stage = OutputStage{};
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var highest: f32 = 0.0;
    for (0..400) |block| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        // Silence, then noise 30 dB over full scale from one sample to the
        // next, then silence, then a level no engine reaches.
        const level: f32 = if (block < 50) 0.0 else if (block < 150) 30.0 else if (block < 250) 0.0 else 1.0e20;
        for (&left, &right) |*l, *r| {
            l.* = level * (random.float(f32) * 2.0 - 1.0);
            r.* = level * (random.float(f32) * 2.0 - 1.0);
        }
        stage.process(&left, &right, RATE);
        for (left, right) |l, r| {
            try std.testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
            highest = @max(highest, @max(@abs(l), @abs(r)));
        }
    }
    try std.testing.expect(highest <= 1.0);
}

test "the stage comes in and goes out without an edge, and rests again" {
    // A tone of 880 Hz that swells from 0.5 to 1.5 within 50 ms and back.
    const swelling = struct {
        fn at(position: usize) f32 {
            const t = @as(f64, @floatFromInt(position)) / RATE;
            // Loud between 0.5 s and 1.5 s, with 50 ms to get there and back.
            const swell = std.math.clamp((t - 0.5) / 0.05, 0.0, 1.0) - std.math.clamp((t - 1.5) / 0.05, 0.0, 1.0);
            const smooth = swell * swell * (3.0 - 2.0 * swell);
            return @floatCast((0.5 + smooth) * @sin(2.0 * std.math.pi * 880.0 * t));
        }
    };
    var stage = OutputStage{};
    var last = [2]f32{ 0.0, 0.0 };
    var position: usize = 0;
    var sharpest_quiet: f32 = 0.0;
    var sharpest_moving: f32 = 0.0;
    var sharpest_loud: f32 = 0.0;
    var differing_after: usize = 0;
    for (0..1200) |block| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        var dry: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right, &dry) |*l, *r, *d| {
            const value = swelling.at(position);
            l.* = value;
            r.* = value;
            // What comes out now went in LATENCY samples ago.
            d.* = if (position < LATENCY) 0.0 else swelling.at(position - LATENCY);
            position += 1;
        }
        stage.process(&left, &right, RATE);
        for (left, dry) |out, in| {
            const bend = @abs(out - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = out;
            const t = @as(f64, @floatFromInt(block * BLOCK_SIZE)) / RATE;
            if (t > 0.1 and t < 0.45) sharpest_quiet = @max(sharpest_quiet, bend);
            if (t > 0.8 and t < 1.4) sharpest_loud = @max(sharpest_loud, bend);
            if ((t >= 0.45 and t <= 0.8) or (t >= 1.4 and t < 2.8)) sharpest_moving = @max(sharpest_moving, bend);
            if (t > 2.9 and in != out) differing_after += 1;
        }
    }
    std.debug.print("\n[WP-091] output stage coming in and going out under an 880 Hz tone: sharpest bend {d:.5} while it moves; {d:.5} quiet, {d:.5} loud\n", .{ sharpest_moving, sharpest_quiet, sharpest_loud });
    // The saturated tone has the sharpest bends of its own; coming and
    // going add nothing to them.
    try std.testing.expect(sharpest_moving <= @max(sharpest_quiet, sharpest_loud) * 1.1);
    // Half a second after the wave was last above the knee the stage has left
    // the signal: what comes out is what went in LATENCY samples before, to
    // the last bit.
    try std.testing.expect(stage.resting);
    try std.testing.expectEqual(@as(usize, 0), differing_after);
    try std.testing.expectEqual(@as(u64, 0), stage.clamped);
}

test "the stage stays in while the wave is over the knee between the samples, and leaves when it no longer is" {
    // A quarter of the sample rate and 45 degrees off: every sample lies
    // 3 dB under the crest. A crest of 1.25 has samples of 0.884, under the
    // knee; one louder sample wakes the stage. A pulse beside it, higher than
    // it is deep, so that the curve asks for a bias as long as it sounds.
    const Wave = struct {
        fn at(kind: usize, position: usize, height: f64) f32 {
            const t: f64 = @floatFromInt(position);
            if (kind == 0) return @floatCast(height * @sin(0.5 * std.math.pi * t + 0.25 * std.math.pi));
            var v: f64 = 0.0;
            for (1..4) |k| v += 1.0 / 3.0 * @cos(@as(f64, @floatFromInt(k)) * (0.25 * std.math.pi * (t + 0.5)));
            return @floatCast(height * v);
        }
    };
    for (0..2) |kind| {
        var stage = OutputStage{};
        const over: f64 = if (kind == 0) 1.25 else 1.2;
        var highest: f32 = 0.0;
        for (0..8) |i| highest = @max(highest, @abs(Wave.at(kind, i, over)));
        try std.testing.expect(highest < KNEE);
        var kept: [4096]f32 = undefined;
        const loud: usize = 3 * 48_000;
        var position: usize = 0;
        while (position < loud + 3 * 48_000) : (position += BLOCK_SIZE) {
            var left: [BLOCK_SIZE]f32 = undefined;
            for (&left, 0..) |*l, i| l.* = Wave.at(kind, position + i, if (position < loud) over else 0.6 * over);
            if (position == 0) left[40] = 0.95;
            var right = left;
            stage.process(&left, &right, RATE);
            const from = loud - kept.len;
            if (position >= from and position < loud) for (left, 0..) |y, i| if (position + i - from < kept.len) {
                kept[position + i - from] = y;
            };
            if (position >= loud - BLOCK_SIZE and position < loud) try std.testing.expect(!stage.resting);
        }
        const peak = wave_peak(&kept);
        std.debug.print("\n[output stage] wave {d}: samples to {d:.3}, the wave leaves at {d:.3}\n", .{ kind, highest, peak });
        try std.testing.expect(peak <= LIMIT * 1.0035 and peak > KNEE);
        try std.testing.expect(stage.resting);
        try std.testing.expectEqual(@as(u64, 0), stage.clamped);
    }
}

test "going out, the stage turns a tone so slowly that it stays the tone it was" {
    // 4435 Hz at 0.93 for half a second, then at 0.80, under the knee: half a second later the stage leaves.
    const hz = 4434.96;
    for ([_]f64{ 44_100.0, 48_000.0, 96_000.0 }) |rate| {
        const w = 2.0 * std.math.pi * hz / rate;
        const lower: usize = @intFromFloat(0.5 * rate);
        // What is watched: from a tenth of a second after the step down to the end.
        const from: usize = @intFromFloat(0.6 * rate);
        const total: usize = @intFromFloat(1.3 * rate);
        var stage = OutputStage{};
        var came: [2]f64 = .{ 0.0, 0.0 };
        var most: f64 = 0.0;
        var was_in = false;
        var position: usize = 0;
        while (position < total) : (position += BLOCK_SIZE) {
            var left: [BLOCK_SIZE]f32 = undefined;
            for (&left, position..) |*l, i| l.* = @floatCast((if (i < lower) @as(f64, 0.93) else 0.80) * @sin(w * @as(f64, @floatFromInt(i))));
            var right = left;
            stage.process(&left, &right, @floatCast(rate));
            if (position >= from and !stage.resting) was_in = true;
            for (left, position..) |y, i| {
                // Nothing of a steady tone of this pitch passes, whatever its phase and level.
                if (i >= from) most = @max(most, @abs(y - 2.0 * @cos(w) * came[0] + came[1]));
                came[1] = came[0];
                came[0] = y;
            }
        }
        const left_db = 20.0 * @log10(most / 0.80);
        std.debug.print("\n[output stage] going out under 4435 Hz, {d:.0} Hz: {d:.1} dB is no steady tone\n", .{ rate, left_db });
        try std.testing.expect(was_in and stage.resting);
        try std.testing.expect(left_db < -80.0);
    }
}

test "a peak that comes while the stage goes out finds it in, before it leaves" {
    // 700 Hz over the knee, then under it; into the going out, early, half way and late, the tone comes back 12 dB over full scale.
    const w = 2.0 * std.math.pi * 700.0 / @as(f64, RATE);
    var case: usize = 0;
    for ([_]f64{ 0.9, 0.5, 0.05 }) |still_in| {
        for (0..7) |shift| {
            var stage = OutputStage{};
            var i: usize = 0;
            // One sample at a time, to stop where the stage is.
            const tone = struct {
                fn step(st: *OutputStage, omega: f64, n: usize, level: f64) f32 {
                    var l = [1]f32{@floatCast(level * @sin(omega * @as(f64, @floatFromInt(n))))};
                    var r_ = l;
                    st.process(&l, &r_, RATE);
                    return l[0];
                }
            };
            while (i < 4800) : (i += 1) _ = tone.step(&stage, w, i, 0.95);
            while (stage.through > still_in) : (i += 1) {
                try std.testing.expect(i < 2 * 48_000);
                _ = tone.step(&stage, w, i, 0.80);
            }
            for (0..shift * 10) |_| {
                _ = tone.step(&stage, w, i, 0.80);
                i += 1;
            }
            if (stage.resting) continue; // it left before the peak came
            try std.testing.expect(stage.through < still_in + 1.0e-9 and stage.through > 0.0);
            // Up to the first sample over the knee, then until that one is about to leave.
            while (@abs(4.0 * @sin(w * @as(f64, @floatFromInt(i)))) <= KNEE) : (i += 1) _ = tone.step(&stage, w, i, 4.0);
            for (0..LATENCY) |_| {
                _ = tone.step(&stage, w, i, 4.0);
                i += 1;
            }
            try std.testing.expectEqual(@as(f64, 1.0), stage.through);
            var highest: f32 = 0.0;
            for (0..4800) |_| {
                highest = @max(highest, @abs(tone.step(&stage, w, i, 4.0)));
                i += 1;
            }
            try std.testing.expectEqual(@as(u64, 0), stage.clamped);
            try std.testing.expect(highest <= LIMIT + 1.0e-6);
            case += 1;
        }
    }
    std.debug.print("\n[output stage] a peak into its going out: {d} moments, in every time before the peak leaves\n", .{case});
    try std.testing.expect(case >= 18);
}

test "a tone keeps its level while the stage comes in and goes out, where the old fade cancelled it" {
    // 4800 Hz, ten samples a period. The stage used to fade over the
    // signal 5.4 samples ahead of it: half way through, a tone of 4435 Hz
    // was down by 38 dB, this one by 18. A swell to 0.95 wakes the stage;
    // the tone is watched while it is at 0.5, before, through the coming
    // in, and through the going out half a second after.
    const tone = struct {
        fn at(position: usize) f32 {
            const t = @as(f64, @floatFromInt(position)) / RATE;
            const swell = std.math.clamp((t - 0.2) / 0.005, 0.0, 1.0) - std.math.clamp((t - 0.3) / 0.005, 0.0, 1.0);
            return @floatCast((0.5 + 0.45 * swell) * @sin(2.0 * std.math.pi * 4800.0 * t));
        }
    };
    const total: usize = 60_000; // 1.25 s
    const out = try std.testing.allocator.alloc(f32, total);
    defer std.testing.allocator.free(out);
    var stage = OutputStage{};
    var position: usize = 0;
    var was_in = false;
    while (position < total) {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        const count = @min(BLOCK_SIZE, total - position);
        for (left[0..count], right[0..count], 0..) |*l, *r, i| {
            l.* = tone.at(position + i);
            r.* = l.*;
        }
        stage.process(left[0..count], right[0..count], RATE);
        if (!stage.resting) was_in = true;
        @memcpy(out[position..][0..count], left[0..count]);
        position += count;
    }
    try std.testing.expect(was_in and stage.resting);

    // The level of four periods at a time, a period apart.
    var lowest: f64 = 0.0;
    var highest: f64 = 0.0;
    var start: usize = 2400; // from 50 ms
    while (start + 40 <= total) : (start += 10) {
        const t = @as(f64, @floatFromInt(start)) / RATE;
        // The swell itself, with what the line and the window add, is left out.
        if (t > 0.19 and t < 0.32) continue;
        var s_sum: f64 = 0.0;
        var c_sum: f64 = 0.0;
        for (out[start..][0..40], 0..) |y, i| {
            const phase = 2.0 * std.math.pi * 0.1 * @as(f64, @floatFromInt(i));
            s_sum += y * @sin(phase);
            c_sum += y * @cos(phase);
        }
        const level_db = 20.0 * @log10(@sqrt(s_sum * s_sum + c_sum * c_sum) / 20.0 / 0.5);
        lowest = @min(lowest, level_db);
        highest = @max(highest, level_db);
    }
    std.debug.print("\n[#538] output stage coming and going under 4800 Hz at 0.5: level between {d:.4} and {d:.4} dB\n", .{ lowest, highest });
    // Half way in, the stage and the line lie a fraction of a sample apart: with
    // 0.4 samples, as it used to be, that is 0.09 dB at this pitch.
    try std.testing.expect(lowest > -0.1 and highest < 0.05);
}

/// The highest point of the wave through `samples`, between them as well:
/// eight points a sample from a sinc under a Blackman window 64 samples
/// long (flat to 21 kHz at 48 kHz; not the limiter's own taps).
pub fn wave_peak(samples: []const f32) f64 {
    const reach = 32;
    var highest: f64 = 0.0;
    var m: usize = reach;
    while (m + reach < samples.len) : (m += 1) {
        highest = @max(highest, @abs(@as(f64, samples[m])));
        for (1..8) |part| {
            const between = @as(f64, @floatFromInt(part)) / 8.0;
            var value: f64 = 0.0;
            var weight: f64 = 0.0;
            var j: i32 = 1 - reach;
            while (j <= reach) : (j += 1) {
                const t = between - @as(f64, @floatFromInt(j));
                const along = std.math.pi * t / @as(f64, reach);
                const window = 0.42 + 0.5 * @cos(along) + 0.08 * @cos(2.0 * along);
                const tap = @sin(std.math.pi * t) / (std.math.pi * t) * window;
                value += tap * @as(f64, samples[@intCast(@as(i64, @intCast(m)) + j)]);
                weight += tap;
            }
            highest = @max(highest, @abs(value / weight));
        }
    }
    return highest;
}

test "the limit holds between the samples: the wave of a high tone peaks at it, not over it" {
    // A sine 6 dB over full scale. The last is locked to the sample rate,
    // a quarter of it and 45 degrees off: every sample misses the crests
    // by 3 dB, and a limiter that holds the highest sample lets the wave
    // peak 3 dB over the limit, which is 2.9 dB over full scale.
    const cases = [_]struct { hz: f64, phase: f64 = 0.0, over_db: f64 }{
        .{ .hz = 997.0, .over_db = 0.03 },
        .{ .hz = 6271.93, .over_db = 0.03 },
        .{ .hz = 12543.85, .over_db = 0.03 },
        .{ .hz = 15804.27, .over_db = 0.03 },
        // Over 19.5 kHz the taps begin to lose the wave.
        .{ .hz = 19000.0, .over_db = 0.1 },
        .{ .hz = 12000.0, .phase = 0.25 * std.math.pi, .over_db = 0.03 },
    };
    for (cases) |case| {
        var stage = OutputStage{};
        var kept: [4096]f32 = undefined;
        var position: usize = 0;
        // Half a second for the limiter to have seen every phase.
        while (position < 24_000 + kept.len) {
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            for (&left, &right, 0..) |*l, *r, i| {
                const t = @as(f64, @floatFromInt(position + i)) / RATE;
                l.* = @floatCast(2.0 * @sin(2.0 * std.math.pi * case.hz * t + case.phase));
                r.* = l.*;
            }
            stage.process(&left, &right, RATE);
            for (left, 0..) |y, i| {
                if (position + i >= 24_000 and position + i < 24_000 + kept.len) kept[position + i - 24_000] = y;
            }
            position += BLOCK_SIZE;
        }
        var highest_sample: f32 = 0.0;
        for (kept) |y| highest_sample = @max(highest_sample, @abs(y));
        const peak_db = 20.0 * @log10(wave_peak(&kept) / LIMIT);
        const sample_db = 20.0 * @log10(@as(f64, highest_sample) / LIMIT);
        std.debug.print("\n[#538] output stage, {d:.0} Hz 6 dB over: the wave peaks {d:.3} dB from the limit, the highest sample {d:.3} dB", .{ case.hz, peak_db, sample_db });
        // Not over it, and not turned down further than the taps are good to.
        try std.testing.expect(peak_db <= case.over_db);
        try std.testing.expect(peak_db >= -0.1);
        try std.testing.expect(@as(f64, highest_sample) <= LIMIT + 1.0e-6);
    }
    std.debug.print("\n", .{});
}

test "the limit holds between the samples while the sound grows, too" {
    // Five tones that grow from 6 dB under full scale to 12 dB over it: the
    // peak the limiter holds is passed again and again, and each time its
    // gain comes down.
    const N = 12_000;
    const out = try std.testing.allocator.alloc(f32, N);
    defer std.testing.allocator.free(out);
    var worst: f64 = -300.0;
    for ([_]f64{ 1.0, 3.1, 7.7 }) |higher| for ([_]f64{ 0.02, 0.2 }) |seconds| {
        var stage = OutputStage{};
        var at: usize = 0;
        while (at + BLOCK_SIZE <= N) : (at += BLOCK_SIZE) {
            var right: [BLOCK_SIZE]f32 = undefined;
            for (out[at..][0..BLOCK_SIZE], &right, at..) |*l, *r, i| {
                const t = @as(f64, @floatFromInt(i)) / RATE;
                var sum: f64 = 0.0;
                for ([_]f64{ 261.63, 329.63, 415.3, 1174.66, 2093.0 }) |hz| sum += @sin(2.0 * std.math.pi * @mod(hz * higher * t, 1.0));
                const db = -6.0 + 18.0 * @min(1.0, t / seconds);
                l.* = @floatCast(0.2 * std.math.pow(f64, 10.0, db / 20.0) * sum);
                r.* = l.*;
            }
            stage.process(out[at..][0..BLOCK_SIZE], &right, RATE);
        }
        const peak_db = 20.0 * @log10(wave_peak(out[0 .. N / BLOCK_SIZE * BLOCK_SIZE]) / LIMIT);
        std.debug.print("[stage] growing, times {d:.1}, over {d:.2} s: the wave peaks {d:.4} dB from the limit, {d} samples cut\n", .{ higher, seconds, peak_db, stage.clamped });
        worst = @max(worst, peak_db);
        try std.testing.expectEqual(@as(u64, 0), stage.clamped);
    };
    // 0.0004 dB, and 0.0195 when the gain comes down from one sample to
    // the next instead of over GLIDE of them.
    try std.testing.expect(worst <= 0.005);
}

test "the limit holds between the samples wherever the partials fold: tones 12 dB over, 48 to the octave" {
    // A partial the curve made that lies just above half the rate folds to
    // just below it. With a filter that is 3 dB down at half the rate, the
    // point half way between two samples was read as if it had not folded,
    // and these tones peaked up to 2 dB over the limit, over full scale.
    // The other test's tones all miss that: their partials lie elsewhere.
    const bands = [_][2]f64{ .{ 3300.0, 3700.0 }, .{ 4700.0, 5300.0 }, .{ 7300.0, 8600.0 } };
    var highest_db: f64 = -100.0;
    var highest_hz: f64 = 0.0;
    var count: usize = 0;
    for (bands) |band| {
        var hz = band[0];
        while (hz < band[1]) : (hz *= std.math.pow(f64, 2.0, 1.0 / 48.0)) {
            var stage = OutputStage{};
            var kept: [2048]f32 = undefined;
            var position: usize = 0;
            while (position < 24_000 + kept.len) : (position += BLOCK_SIZE) {
                var left: [BLOCK_SIZE]f32 = undefined;
                for (&left, 0..) |*l, i| {
                    l.* = @floatCast(4.0 * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(position + i)) / RATE));
                }
                var right = left;
                stage.process(&left, &right, RATE);
                for (left, 0..) |y, i| {
                    if (position + i >= 24_000 and position + i < 24_000 + kept.len) kept[position + i - 24_000] = y;
                }
            }
            const peak_db = 20.0 * @log10(wave_peak(&kept) / LIMIT);
            try std.testing.expect(peak_db > -1.0);
            if (peak_db > highest_db) {
                highest_db = peak_db;
                highest_hz = hz;
            }
            count += 1;
        }
    }
    std.debug.print("\n[output stage] {d} tones 12 dB over: the wave peaks at most {d:.3} dB from the limit, at {d:.0} Hz\n", .{ count, highest_db, highest_hz });
    try std.testing.expect(highest_db < 0.03);
}

test "the points the limiter looks at lie on the wave: a standing level as it is, a tone at its height wherever its samples fall" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @reduce(.Add, QUARTER_TAPS), 1.0e-6);
    // Tones under the knee go through the curve as they are. The last is a
    // quarter of the rate, 45 degrees off: its samples miss every crest by
    // 3 dB, and the point half way between two of them is on it.
    for ([_][2]f64{ .{ 997.0, 0.0 }, .{ 6271.93, 0.0 }, .{ 15804.27, 0.0 }, .{ 19000.0, 0.0 }, .{ 12000.0, 0.25 * std.math.pi } }) |case| {
        var stage = OutputStage{};
        var highest: f32 = 0.0;
        for (0..4800) |n| {
            const x: f64 = 0.8 * @sin(2.0 * std.math.pi * case[0] * @as(f64, @floatFromInt(n)) / RATE + case[1]);
            const seen = stage.look(stage.saturate(splat(x)));
            if (n >= 2400) highest = @max(highest, seen.level);
        }
        const off_db = 20.0 * @log10(@as(f64, highest) / 0.8);
        std.debug.print("[output stage] a tone of {d} Hz is seen {d:.4} dB off its height\n", .{ case[0], off_db });
        try std.testing.expect(@abs(off_db) <= 0.02);
    }
}

test "the stage comes in and goes out under a low tone without the ringing of filters that start empty" {
    // 220 Hz, from 0.80 just over the knee to 0.92 and back, as the suite
    // of the rig plays it. The sharpest bend of the whole run against the
    // tone's own at its loudest: a filter that starts empty rings near
    // half the sample rate, where a bend is measured four times as large.
    const tone = struct {
        fn at(position: usize) f32 {
            const t = @as(f64, @floatFromInt(position)) / RATE;
            const swell = std.math.clamp((t - 0.2) / 0.02, 0.0, 1.0) - std.math.clamp((t - 0.4) / 0.02, 0.0, 1.0);
            return @floatCast((0.80 + 0.12 * swell) * @sin(2.0 * std.math.pi * 220.0 * t));
        }
    };
    var stage = OutputStage{};
    var last = [2]f32{ 0.0, 0.0 };
    var sharpest: f64 = 0.0;
    var sharpest_at: usize = 0;
    var woke_at: usize = 0;
    var lowest_gain: f64 = 1.0;
    var position: usize = 0;
    var was_in = false;
    while (position < 60_000) {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right, 0..) |*l, *r, i| {
            l.* = tone.at(position + i);
            r.* = l.*;
        }
        stage.process(&left, &right, RATE);
        if (!stage.resting and !was_in) woke_at = position;
        lowest_gain = @min(lowest_gain, stage.gain);
        if (!stage.resting) was_in = true;
        for (left, 0..) |y, i| {
            // The first samples out of the line follow silence.
            const bend = @abs(@as(f64, y) - 2.0 * last[0] + last[1]);
            if (position + i > 200 and bend > sharpest) {
                sharpest = bend;
                sharpest_at = position + i;
            }
            last[1] = last[0];
            last[0] = y;
        }
        position += BLOCK_SIZE;
    }
    try std.testing.expect(was_in and stage.resting);
    const w = 2.0 * std.math.pi * 220.0 / RATE;
    const own = 0.92 * w * w;
    std.debug.print("\n[#538] output stage coming and going under 220 Hz: sharpest bend {d:.2} times the tone's own, at sample {} (it woke in the block from {})\n", .{ sharpest / own, sharpest_at, woke_at });
    try std.testing.expect(sharpest <= 1.5 * own);
    // Nothing here is over the limit: the limiter has nothing to do, not
    // either with what the filters do while they settle.
    try std.testing.expectEqual(@as(f64, 1.0), lowest_gain);
}

test "a sound that starts above the knee finds the stage in: the hard bound has nothing to do" {
    // Silence, then 880 Hz at 1.5 from one sample to the next. The fade
    // used to take milliseconds, and until it was through the hard bound
    // at 1 clipped the tone.
    var stage = OutputStage{};
    var highest: f32 = 0.0;
    for (0..200) |block| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right, 0..) |*l, *r, i| {
            const t = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / RATE;
            l.* = if (block < 50) 0.0 else @floatCast(1.5 * @sin(2.0 * std.math.pi * 880.0 * t));
            r.* = l.*;
        }
        stage.process(&left, &right, RATE);
        for (left) |y| highest = @max(highest, @abs(y));
    }
    try std.testing.expectEqual(@as(u64, 0), stage.clamped);
    try std.testing.expect(highest <= LIMIT + 1.0e-3);
}

test "at rest the stage is its line for blocks of any length, across the wrap of what it keeps" {
    var stage = OutputStage{};
    var position: usize = 0;
    const lengths = [_]usize{ 128, 7, 31, 32, 33, 1, 128, 100, 64, 127, 5, 128, 128, 19 };
    for (0..40) |round| {
        const count = lengths[round % lengths.len];
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (left[0..count], right[0..count], 0..) |*l, *r, i| {
            // Every sample its own number, far below the knee.
            l.* = 1.0e-4 * @as(f32, @floatFromInt(position + i + 1));
            r.* = -l.*;
        }
        stage.process(left[0..count], right[0..count], RATE);
        for (left[0..count], right[0..count], 0..) |l, r, i| {
            const n = position + i;
            const wanted: f32 = if (n < LATENCY) 0.0 else 1.0e-4 * @as(f32, @floatFromInt(n + 1 - LATENCY));
            try std.testing.expectEqual(wanted, l);
            try std.testing.expectEqual(-wanted, r);
        }
        position += count;
    }
    try std.testing.expect(stage.resting and position > 3 * PAST);
}

test "the line gives back what went in, LATENCY samples later, and knows when it is empty" {
    var line = Line{};
    try std.testing.expect(line.silent());
    var left: [100]f32 = undefined;
    var right: [100]f32 = undefined;
    for (&left, &right, 0..) |*l, *r, i| {
        l.* = @floatFromInt(i + 1);
        r.* = -@as(f32, @floatFromInt(i + 1));
    }
    line.pass(&left, &right);
    for (left, right, 0..) |l, r, i| {
        const wanted: f32 = if (i < LATENCY) 0.0 else @floatFromInt(i + 1 - LATENCY);
        try std.testing.expectEqual(wanted, l);
        try std.testing.expectEqual(-wanted, r);
    }
    try std.testing.expect(!line.silent());
    var quiet_l = [_]f32{0.0} ** LATENCY;
    var quiet_r = [_]f32{0.0} ** LATENCY;
    line.pass(&quiet_l, &quiet_r);
    try std.testing.expectEqual(@as(f32, 100.0), quiet_l[LATENCY - 1]);
    try std.testing.expect(line.silent());
}

test "both channels get the same gain" {
    // A loud tone on the left and a quiet one on the right: the right keeps
    // its level against the left.
    var stage = OutputStage{};
    var left_sum: f64 = 0.0;
    var right_sum: f64 = 0.0;
    for (0..800) |block| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right, 0..) |*l, *r, i| {
            const t = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / RATE;
            // 7031.25 Hz has 3 periods to 128/6 samples: whole periods in a block.
            l.* = @floatCast(2.0 * @sin(2.0 * std.math.pi * 7031.25 * t));
            r.* = @floatCast(0.2 * @sin(2.0 * std.math.pi * 7031.25 * t));
        }
        stage.process(&left, &right, RATE);
        if (block >= 600) {
            for (left, right) |l, r| {
                left_sum += @as(f64, l) * l;
                right_sum += @as(f64, r) * r;
            }
        }
    }
    // The left is saturated and limited; the right is a tenth of what the
    // left would be without the knee: the gain of the limiter alone
    // (LIMIT over 1.2 times the ceiling, about 0.8) is on it.
    const ratio_db = 10.0 * @log10(right_sum / left_sum);
    try std.testing.expect(ratio_db < -12.0 and ratio_db > -20.0);
    try std.testing.expect(stage.gain < 0.95);
}

test "the highest sample of a block is found wherever it is" {
    var left = [_]f32{0.1} ** 131;
    var right = [_]f32{-0.2} ** 131;
    try std.testing.expectEqual(@as(f32, 0.2), highest_of(&left, &right));
    for ([_]usize{ 0, 7, 8, 64, 127, 128, 130 }) |at| {
        left[at] = -0.95;
        try std.testing.expectEqual(@as(f32, 0.95), highest_of(&left, &right));
        left[at] = 0.1;
        right[at] = 0.97;
        try std.testing.expectEqual(@as(f32, 0.97), highest_of(&left, &right));
        right[at] = -0.2;
    }
    try std.testing.expectEqual(@as(f32, 0.3), highest_of(left[0..3], &[_]f32{ 0.0, -0.3, 0.1 }));
}

/// `woken`: each block is the one the stage comes in with, which also takes the
/// wave of before through the curve.
fn bench_stage(name: []const u8, level: f32, budget_ns: u64, rate: f32, woken: bool) !void {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var source_l: [BLOCK_SIZE]f32 = undefined;
    var source_r: [BLOCK_SIZE]f32 = undefined;
    for (&source_l, &source_r, 0..) |*l, *r, i| {
        l.* = level * @sin(@as(f32, @floatFromInt(i)) * 0.31);
        r.* = level * @sin(@as(f32, @floatFromInt(i)) * 0.23);
    }
    var stage = OutputStage{};
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    const rounds: u64 = if (strict) 20_000 else 20;
    var sink: f32 = 0.0;
    // The copies into the buffers are not the stage's: timed alone and
    // taken off.
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        left = source_l;
        right = source_r;
        std.mem.doNotOptimizeAway(&left);
        std.mem.doNotOptimizeAway(&right);
        sink += left[17] + right[101];
    }
    const copies = timer.read() / rounds;
    timer.reset();
    for (0..rounds) |_| {
        left = source_l;
        right = source_r;
        std.mem.doNotOptimizeAway(&left);
        std.mem.doNotOptimizeAway(&right);
        if (woken) stage.rest();
        stage.process(&left, &right, rate);
        sink += left[17] + right[101];
    }
    const ns = (timer.read() / rounds) -| copies;
    std.mem.doNotOptimizeAway(&sink);
    const budget: u64 = if (strict) budget_ns else 5_000_000;
    const pass = ns < budget;
    std.debug.print("\n[output stage] {s}, {d} Hz: {}ns/block (budget: {}ns) {s}\n", .{ name, rate, ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// Budgets: twice what the appliance needs (one core, three runs: 79 to
// 106 ns at rest, 40.4 to 42.4 us at work). At rest is what every block
// pays; at work is 1.5 % of a block of 128 samples at 48 kHz, and only
// while something is over full scale.
test "benchmark: output stage at rest, 128 samples stereo" {
    for ([_]f32{ 44_100.0, 48_000.0 }) |rate| try bench_stage("at rest", 0.5, 250, rate, false);
}

test "benchmark: output stage at work, 128 samples stereo" {
    for ([_]f32{ 44_100.0, 48_000.0 }) |rate| try bench_stage("at work", 1.6, 85_000, rate, false);
}

// The block that brings the stage in: the loud one of a strike. It works as
// the ones after it and takes the wave of before through the curve as well,
// 136 values beside its 128.
test "benchmark: output stage coming in, 128 samples stereo" {
    for ([_]f32{ 44_100.0, 48_000.0 }) |rate| try bench_stage("coming in", 1.6, 85_000, rate, true);
}
