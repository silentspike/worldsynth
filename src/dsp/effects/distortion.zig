const std = @import("std");
const dc_block = @import("../utilities/dc_block.zig");
const fast_math = @import("../utilities/fast_math.zig");
const halfband = @import("../utilities/halfband.zig");
const band_edge = @import("../utilities/band_edge.zig");
const glide_mod = @import("../utilities/glide.zig");
const quality = @import("../quality.zig");
const spectrum_mod = @import("../utilities/spectrum.zig");
const builtin = @import("builtin");

// ── High-End Distortion (WP-045) ────────────────────────────────
// 8 waveshaper modes, no heap. The shapers as such are stateless pure
// functions in single precision (`process_sample`, `process_block`). The
// effect on the master bus (`Distortion`, further down) runs them above
// the sample rate, with every control gliding.
// All shapers bounded to [-1, 1] for safety.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;

pub const DistortionMode = enum(u4) {
    tube = 0, // Asymmetric tube saturation (warm, even+odd harmonics)
    tape = 1, // Tape saturation (smooth symmetric S-curve)
    fuzz = 2, // Hard-clip + wavefold (aggressive, buzzy)
    fold = 3, // Sine wavefolder (Buchla-style, metallic harmonics)
    bitcrush = 4, // Bit-depth reduction (lo-fi, digital crunch)
    rectify = 5, // Full-wave rectifier (octave doubling)
    diode = 6, // Asymmetric diode clipper (analog warmth)
    clip = 7, // Hard clip (digital, harsh)
};

/// Inputs beyond this are limited before the drive is applied: 120 dB above
/// full scale, far from anything audible. Without the limit a huge input
/// times the drive overflowed to infinity and the shapers returned NaN
/// (inf / inf in tape and tube, sin(inf) in fold and fuzz), which no stage
/// after the distortion recovers from.
pub const INPUT_LIMIT: f32 = 1.0e6;

/// Process a single sample. Drive semantics vary per mode.
pub inline fn process_sample(input: f32, drive: f32, mode: DistortionMode) f32 {
    @setFloatMode(.optimized);
    // Only the shapers that divide need the limit; the others clamp their
    // result or their argument and are left as cheap as they were (the limit
    // cost clip 29 % in the benchmark job).
    return switch (mode) {
        .tube => tube_shape(limit_input(input) * drive),
        .tape => tape_shape(limit_input(input) * drive),
        // The fast sine limits its argument itself.
        .fuzz => fuzz_shape(input * drive),
        .fold => fold_shape(input * drive),
        .bitcrush => bitcrush_shape(input, drive),
        .rectify => rectify_shape(input * drive),
        .diode => diode_shape(input * drive),
        .clip => std.math.clamp(input * drive, -1.0, 1.0),
    };
}

inline fn limit_input(input: f32) f32 {
    return std.math.clamp(input, -INPUT_LIMIT, INPUT_LIMIT);
}

/// Process a block of samples.
pub fn process_block(
    out: *[BLOCK_SIZE]f32,
    in_buf: *const [BLOCK_SIZE]f32,
    drive: f32,
    mode: DistortionMode,
) void {
    // One loop per mode, chosen once: with the mode decided inside the loop
    // every sample went through a jump table and nothing was vectorised.
    switch (mode) {
        inline else => |m| {
            for (out, in_buf) |*o, i| {
                o.* = process_sample(i, drive, m);
            }
        },
    }
}

// ── Shaping Algorithms ──────────────────────────────────────────────

/// Tube: asymmetric saturation (even + odd harmonics).
/// Positive: exponential saturation 1-exp(-x), f'(0)=1 (unity gain).
/// Negative: Padé[1,1] tanh approximation, clamped at -1.
/// The asymmetry creates characteristic tube-amp even harmonics.
inline fn tube_shape(x: f32) f32 {
    // Both halves are computed and one is selected: no branch per sample, and
    // the block loop vectorises.
    const pos = @min(1.0, 1.0 - fast_math.exp_neg(x));
    const x2 = x * x;
    const neg = @max(-1.0, x * (27.0 + x2) / (27.0 + 9.0 * x2));
    return if (x >= 0) pos else neg;
}

/// Tape: smooth symmetric saturation modeling magnetic tape hysteresis.
/// f(x) = x / (1 + |x|) — natural S-curve with f'(0)=1 (unity gain),
/// smoothly approaches ±1 without hard clamp (C∞ continuous).
/// Warmer than tube, no even harmonics (symmetric).
inline fn tape_shape(x: f32) f32 {
    return x / (1.0 + @abs(x));
}

/// Fuzz: hard-clip + wavefold mix. The sin(x*π) term uses the UN-clipped
/// signal, creating Buchla-like wavefold artifacts on top of the clipping.
/// Very aggressive — aggressive buzzy character at high drive.
inline fn fuzz_shape(x: f32) f32 {
    const clipped = std.math.clamp(x, -1.0, 1.0);
    return std.math.clamp(clipped + 0.3 * fast_math.sin_pi(x), -1.0, 1.0);
}

/// Sine wavefolder: sin(x) creates progressively more folds as drive
/// increases. At low drive: gentle sine shaping (odd harmonics only).
/// At high drive: rich, metallic harmonic series from multiple wrapping.
/// Output naturally bounded to [-1, 1] (range of sin).
inline fn fold_shape(x: f32) f32 {
    return fast_math.sin(x);
}

/// Bitcrusher: reduces effective bit depth for lo-fi digital character.
/// Unlike other modes, drive does NOT multiply input — it controls
/// quantization levels. Low drive ≈ 7-bit, high drive ≈ 2-bit.
inline fn bitcrush_shape(input: f32, drive: f32) f32 {
    const clamped = std.math.clamp(input, -1.0, 1.0);
    // drive 1 → 128 levels (7-bit), drive 20 → 4 levels (2-bit)
    const levels = @max(2.0, 256.0 / @max(1.0, drive));
    return @round(clamped * levels) / levels;
}

/// Full-wave rectifier: folds negative half-cycles to positive.
/// Creates octave doubling (fundamental → 2× frequency).
/// The abs() removes the fundamental, leaving only even harmonics.
/// Clamped at 1.0 for hot signals.
inline fn rectify_shape(x: f32) f32 {
    return @min(1.0, @abs(x));
}

/// Diode clipper: models asymmetric silicon diode pair.
/// Forward (positive): fast exponential saturation reaching ~0.85.
/// Reverse (negative): slower compression reaching ~-0.7.
/// The asymmetry and different saturation rates create warm even harmonics
/// characteristic of germanium/silicon clipping circuits (Tube Screamer, Klon).
inline fn diode_shape(x: f32) f32 {
    const pos = @min(1.0, 0.85 * (1.0 - fast_math.exp_neg(x * 2.5)));
    const neg = @max(-1.0, -0.7 * (1.0 - fast_math.exp_neg(x * -1.8)));
    return if (x >= 0) pos else neg;
}

// ── The stage: the shapers above the sample rate ───────────────────
// A shaper makes harmonics without end, and those above half the sample
// rate fold back to where no harmonic belongs. What the engine did about it
// was one point between two samples (a straight line), two values of the
// shaper and their mean: 5 dB less of it, and 5 dB less of everything at
// 20 kHz, shaped or not. Of a tone of 4186 Hz driven hard, what folded back
// to below 20 kHz was 6 to 29 dB below what was heard of the tone.
//
// The stage here:
//
//  - goes up to twice or four times the sample rate through half-band
//    filters of allpasses (utilities/halfband.zig): 112 dB of stop band, a
//    delay of 4 to 5 samples there and back instead of 23. The first way up
//    closes at half the sample rate instead (utilities/band_edge.zig): a
//    half-band filter lets what lies between 24 and 28 kHz through in part,
//    the mirror images of a bright sound's partials from 20 to 24 kHz. They
//    are no harmonics of it, and shaped with them they came down to where it
//    is heard: a saw at 2093 Hz through the rectifier 22 dB under the sound,
//    at any rate of the shaper;
//  - runs the shaper there as a mean of the shaper around each sample, from
//    the sample before to the one behind, the nearer the more it counts (a
//    triangle). The signal is taken for a straight line from sample to
//    sample, and under that the mean is exact: it comes out of the first and
//    the second integral of the shaper. The mean has the harmonics of the
//    shaper rolled off, where a value of it has them in full, and twice as
//    steeply as a mean between two samples, which the stage had before: what
//    folds back from eight times the rate loses 51 dB instead of 26. Known
//    as antiderivative antialiasing, here of the second order;
//  - gives back the dry signal as it comes through the same filters, so
//    that dry and wet are the same number of samples late at every
//    frequency and can be mixed at any ratio. Mixed with the dry signal as
//    it went in, the wet one would be a comb filter on it.
//
// Taking a mean rolls off the top of whatever goes through, shaped or not
// (2.5 dB at 20 kHz at twice the sample rate). Three taps at that rate put it
// back: within 0.06 dB up to 16 kHz at twice the sample rate, 0.01 dB up to
// 20 kHz at four times.
//
// The same tone of 4186 Hz then: 37 to 90 dB at twice the sample rate, 61 to
// 101 dB at four times, 77 to 106 dB at eight. A saw of that pitch with every
// partial below half the sample rate asks for more: 22 to 51 dB, 38 to 91 dB
// and 62 to 103 dB, and 75 to 107 dB at sixteen times, where the rectifier
// just keeps the highest promise. The shapers differ that much, so each runs
// at the rate it needs for what the quality tier promises (`rate_for`).

const V2 = halfband.V2;

inline fn splat(value: f64) V2 {
    return @splat(value);
}

/// How far above the sample rate the shaper runs.
pub const Oversampling = enum(u8) { twice = 2, four_times = 4, eight_times = 8, sixteen_times = 16 };

/// How many half-band filters lie between the sample rate and the shaper.
fn doublings(comptime factor: Oversampling) comptime_int {
    return switch (factor) {
        .twice => 1,
        .four_times => 2,
        .eight_times => 3,
        .sixteen_times => 4,
    };
}

/// Where the shapers saturate on the master bus: 3.7 dB below full scale.
///
/// A shaper bounds its output, but only what it puts out at its own rate.
/// Brought down to the sample rate, the harmonics above 20 kHz are gone,
/// and a flat top without them is not flat: a square of 4 kHz is little
/// more than its first three harmonics and peaks at 1.5 times its level.
/// (Before, the samples of a clipped wave stayed at 1, and what was missing
/// from the picture was folded into it.) Saturating at full scale, every
/// hard-driven sound went over full scale and into the clipper at the
/// output of the engine, which works at the sample rate and folded back
/// what the stage had just kept out: a tube at 4186 Hz came out with 25 dB,
/// as before.
///
/// So the shaper is the same curve at 0.65 of its size, in and out:
/// 0.65 f(v / 0.65). A quiet sound still comes through at its level; a
/// loud one saturates 3.7 dB lower. With 0.65 a tone up to 4186 Hz driven
/// 15 times stays under the knee of that clipper (0.95) for every shaper;
/// at 0.7 the hard clip touched it. Lower would only drive the shapers
/// harder for the same sound. (The fold, and tones far above that, can
/// still go over: that is the clipper's to mend, not the shaper's.)
pub const CEILING: f64 = 0.65;

/// Below this difference between two samples, as a share of the sample but of
/// 1 at least, the mean is summed from points of the line between them: the
/// second integrals are too close for their difference. What is quiet is
/// always below it.
const SAME: f64 = 1.0e-3;

/// What a quality tier promises: of a tone of 4186 Hz at -8 dBFS with the
/// drive at 15, and of a saw up there with all its partials, no more than
/// this folds back to below 20 kHz, in dB against what is heard of it. High
/// keeps it for a saw at -6 dBFS as well. 50 dB down is hard to find under
/// such a tone, 60 dB is not found, and 75 dB is what the highest rates here
/// give for every shaper.
pub fn promise_db(tier: quality.QualityTier) f64 {
    return switch (tier) {
        .eco => -50.0,
        .high => -60.0,
        .ultra => -75.0,
    };
}

/// The rate at which a shaper keeps the promise of a tier: the lowest that
/// does. The shapers differ widely in what they need: the fold makes few
/// harmonics and keeps any promise at four times the sample rate; the
/// rectifier has a corner at every level, down to the quietest, and needs
/// eight times for the least promise and sixteen for the others: at eight a
/// saw on C8 at -8 dBFS folds back 62 dB down, and 2 dB louder 56. A saw asks
/// for more than a tone: for the fold and for the tube in Eco twice the rate
/// would do for a tone. (The test "every shaper keeps the promise of every
/// tier" measures all of it, and that no rate is higher than it has to be.)
pub fn rate_for(mode: DistortionMode, tier: quality.QualityTier) Oversampling {
    return switch (mode) {
        .tube, .fold => .four_times,
        .tape => switch (tier) {
            .eco => .twice,
            .high, .ultra => .four_times,
        },
        .diode, .clip => switch (tier) {
            .eco, .high => .four_times,
            .ultra => .eight_times,
        },
        .fuzz => switch (tier) {
            .eco => .four_times,
            .high => .eight_times,
            .ultra => .sixteen_times,
        },
        .rectify => switch (tier) {
            .eco => .eight_times,
            .high, .ultra => .sixteen_times,
        },
        // A staircase, and meant to be one: nothing to keep out.
        .bitcrush => .twice,
    };
}

/// The three taps that put back what the mean takes from the top:
/// -a, 1 + 2a, -a.
fn lift(comptime factor: Oversampling) f64 {
    return switch (factor) {
        .twice => 0.195,
        .four_times => 0.1785,
        .eight_times => 0.1697,
        .sixteen_times => 0.1675,
    };
}

/// Whether the mode has its integral here. The bitcrusher is a staircase
/// and is meant to sound like one.
fn has_integral(comptime mode: DistortionMode) bool {
    return mode != .bitcrush;
}

/// The shapers in double precision with exact exponentials and sines: the
/// integrals below have to be theirs. One value at a time, with branches:
/// only a line too short for its integrals asks for them.
fn shape(comptime mode: DistortionMode, v: f64) f64 {
    return switch (mode) {
        .tube => if (v >= 0.0) 1.0 - @exp(-v) else @max(-1.0, v * (27.0 + v * v) / (27.0 + 9.0 * v * v)),
        .tape => v / (1.0 + @abs(v)),
        .fuzz => std.math.clamp(std.math.clamp(v, -1.0, 1.0) + 0.3 * @sin(std.math.pi * v), -1.0, 1.0),
        .fold => @sin(v),
        .bitcrush => unreachable, // its drive is a number of levels: see `crush`
        .rectify => @min(1.0, @abs(v)),
        .diode => if (v >= 0.0) 0.85 * (1.0 - @exp(-2.5 * v)) else -0.7 * (1.0 - @exp(1.8 * v)),
        .clip => std.math.clamp(v, -1.0, 1.0),
    };
}

/// Both channels of one sample, or of two that follow each other.
fn Lanes(comptime N: comptime_int) type {
    return @Vector(N, f64);
}

inline fn wide(comptime N: comptime_int, value: f64) Lanes(N) {
    return @splat(value);
}

fn Turn(comptime N: comptime_int) type {
    return struct { sin: Lanes(N), cos: Lanes(N) };
}

/// Sine and cosine of `turns` times pi together, for 0 to 2: the nearest
/// quarter turn, and what is left of it, at most pi/4, through both series,
/// all lanes in one go. The fuzz in Ultra takes 4096 of them a block; by
/// the library, one after the other, they were two thirds of its time.
fn sin_cos_pi(comptime N: comptime_int, turns: Lanes(N)) Turn(N) {
    const quarter = @round(wide(N, 2.0) * turns);
    const x = wide(N, std.math.pi) * (turns - wide(N, 0.5) * quarter);
    const y = x * x;
    // To 5e-17 at pi/4: the sines in the first half, the cosines behind.
    const series = [_][2]f64{
        .{ 0.0, 1.0 / 20922789888000.0 },
        .{ -1.0 / 1307674368000.0, -1.0 / 87178291200.0 },
        .{ 1.0 / 6227020800.0, 1.0 / 479001600.0 },
        .{ -1.0 / 39916800.0, -1.0 / 3628800.0 },
        .{ 1.0 / 362880.0, 1.0 / 40320.0 },
        .{ -1.0 / 5040.0, -1.0 / 720.0 },
        .{ 1.0 / 120.0, 1.0 / 24.0 },
        .{ -1.0 / 6.0, -0.5 },
    };
    const twice = std.simd.join(y, y);
    var sum: Lanes(2 * N) = @splat(0.0);
    inline for (series) |term| sum = sum * twice + std.simd.join(wide(N, term[0]), wide(N, term[1]));
    const s = x + x * y * std.simd.extract(sum, 0, N);
    const c = wide(N, 1.0) + y * std.simd.extract(sum, N, N);
    // The quarters 0 to 4, the last one the first again.
    const half = @floor(wide(N, 0.5) * quarter);
    const odd = quarter - wide(N, 2.0) * half == wide(N, 1.0);
    const sine = @select(f64, odd, c, s);
    const cosine = @select(f64, odd, s, c);
    return .{
        .sin = @select(f64, half == wide(N, 1.0), -sine, sine),
        .cos = @select(f64, @floor(wide(N, 0.5) * (quarter + wide(N, 1.0))) == wide(N, 1.0), -cosine, cosine),
    };
}

/// The same of any angle that is a number: `taken` lets nothing else in.
fn sin_cos(comptime N: comptime_int, v: Lanes(N)) Turn(N) {
    const turns = @abs(v) * wide(N, 1.0 / std.math.pi);
    const turn = sin_cos_pi(N, turns - wide(N, 2.0) * @floor(wide(N, 0.5) * turns));
    return .{ .sin = @select(f64, v < wide(N, 0.0), -turn.sin, turn.sin), .cos = turn.cos };
}

/// ln 2 in two parts: the first times any exponent has no rest.
const LN2 = [2]f64{ 6.93147180369123816490e-01, 1.90821492927058770002e-10 };
/// Added to a whole number it leaves that number in the lowest bits.
const WHOLE: f64 = 1 << 52;

/// e to the power of -a, for a of 0 and up, all lanes in one go: the power
/// of two nearest to it, and the series of the rest, at most ln(2) / 2.
fn exp_down(comptime N: comptime_int, a: Lanes(N)) Lanes(N) {
    const Bits = @Vector(N, u64);
    const to = @min(a, wide(N, 700.0));
    const k = @round(to * wide(N, std.math.log2e));
    const x = (k * wide(N, LN2[0]) - to) + k * wide(N, LN2[1]);
    var sum = wide(N, 1.0 / 6227020800.0);
    inline for (.{ 479001600.0, 39916800.0, 3628800.0, 362880.0, 40320.0, 5040.0, 720.0, 120.0, 24.0, 6.0, 2.0, 1.0, 1.0 }) |factorial| {
        sum = sum * x + wide(N, 1.0 / @as(f64, factorial));
    }
    const power: Bits = @bitCast(wide(N, WHOLE + 1023.0) - k);
    return sum * @as(Lanes(N), @bitCast(power << @splat(52)));
}

/// The natural logarithm, for 1 and up: its exponent, and the series of what
/// is left, between the square roots of 1/2 and of 2.
fn log_up(comptime N: comptime_int, v: Lanes(N)) Lanes(N) {
    const Bits = @Vector(N, u64);
    const bits: Bits = @bitCast(v);
    const exponent: Bits = (bits >> @splat(52)) | @as(Bits, @splat(@as(u64, @bitCast(WHOLE))));
    const share: Lanes(N) = @bitCast((bits & @as(Bits, @splat((1 << 52) - 1))) | @as(Bits, @splat(@as(u64, @bitCast(@as(f64, 1.0))))));
    const over = share > wide(N, std.math.sqrt2);
    const m = @select(f64, over, wide(N, 0.5) * share, share);
    const e = @as(Lanes(N), @bitCast(exponent)) - wide(N, WHOLE + 1023.0) + @select(f64, over, wide(N, 1.0), wide(N, 0.0));
    const x = (m - wide(N, 1.0)) / (m + wide(N, 1.0));
    const y = x * x;
    var sum = wide(N, 1.0 / 21.0);
    inline for (.{ 19.0, 17.0, 15.0, 13.0, 11.0, 9.0, 7.0, 5.0, 3.0, 1.0 }) |odd| sum = sum * y + wide(N, 1.0 / @as(f64, odd));
    return e * wide(N, LN2[0]) + (wide(N, 2.0) * x * sum + e * wide(N, LN2[1]));
}

/// The angle whose tangent is `v`, for 0 to the square root of 3: from 15 or
/// from 45 degrees on, at most 15 away.
fn atan_third(comptime N: comptime_int, v: Lanes(N)) Lanes(N) {
    const high = v > wide(N, 1.0 / @sqrt(3.0));
    const from = @select(f64, high, wide(N, 1.0), wide(N, 2.0 - @sqrt(3.0)));
    const x = (v - from) / (wide(N, 1.0) + from * v);
    const y = x * x;
    var sum = wide(N, 1.0 / 29.0);
    inline for (.{ 27.0, 25.0, 23.0, 21.0, 19.0, 17.0, 15.0, 13.0, 11.0, 9.0, 7.0, 5.0, 3.0, 1.0 }) |odd| sum = wide(N, 1.0 / @as(f64, odd)) - sum * y;
    return @select(f64, high, wide(N, std.math.pi / 4.0), wide(N, std.math.pi / 12.0)) + x * sum;
}

/// The first integral of `shape` from 0 to `v`, and the integral of that.
/// (Only differences are taken; that both are nothing at 0 lets a stage that
/// held nothing start from nothing.)
fn Integrals(comptime N: comptime_int) type {
    return struct { first: Lanes(N), second: Lanes(N) };
}

fn integrals(comptime mode: DistortionMode, comptime N: comptime_int, v: Lanes(N)) Integrals(N) {
    const pi = std.math.pi;
    const a = @abs(v);
    const side = @select(f64, v < wide(N, 0.0), wide(N, -1.0), wide(N, 1.0));
    const inside = a <= wide(N, 1.0);
    switch (mode) {
        .tube => {
            const above = v >= wide(N, 0.0);
            // v >= 0: 1 - e^-v.
            const fall = exp_down(N, a);
            const up = Integrals(N){
                .first = a + fall - wide(N, 1.0),
                .second = wide(N, 0.5) * a * a - fall + wide(N, 1.0) - a,
            };
            if (@reduce(.And, above)) return up;
            // -3 <= v < 0: v (27 + v²)/(27 + 9 v²), which is v times
            // 1/9 + 24/(27 + 9 v²).
            const root = @sqrt(3.0);
            const in = @min(a, wide(N, 3.0));
            const log = log_up(N, wide(N, 1.0) + in * in * wide(N, 1.0 / 3.0));
            const first = in * in * wide(N, 1.0 / 18.0) + wide(N, 4.0 / 3.0) * log;
            const second = -(in * in * in * wide(N, 1.0 / 54.0) + wide(N, 4.0 / 3.0) * (in * log - wide(N, 2.0) * in + wide(N, 2.0 * root) * atan_third(N, in * wide(N, 1.0 / root))));
            // Below -3 the shaper is -1.
            const under = a - in;
            return .{
                .first = @select(f64, above, up.first, first + under),
                .second = @select(f64, above, up.second, second - first * under - wide(N, 0.5) * under * under),
            };
        },
        .tape => {
            const log = log_up(N, wide(N, 1.0) + a);
            return .{ .first = a - log, .second = side * (wide(N, 0.5) * a * a - (wide(N, 1.0) + a) * log + a) };
        },
        .diode => {
            const below = v < wide(N, 0.0);
            const most = @select(f64, below, wide(N, 0.7), wide(N, 0.85));
            const speed = @select(f64, below, wide(N, 1.8), wide(N, 2.5));
            const slow = @select(f64, below, wide(N, 1.0 / 1.8), wide(N, 1.0 / 2.5));
            const gone = wide(N, 1.0) - exp_down(N, speed * a);
            return .{
                .first = most * (a - gone * slow),
                .second = side * most * (wide(N, 0.5) * a * a - (a - gone * slow) * slow),
            };
        },
        .fuzz => {
            // Within ±1: v + 0.3 sin(pi v). Beyond: 1 + 0.3 sin(pi v) where
            // the sine is below zero, 1 where it is above (and the same
            // mirrored): the sine counts in every second unit only.
            const turns = @floor(a * wide(N, 0.5));
            const rest = a - wide(N, 2.0) * turns;
            const in_sine = rest > wide(N, 1.0);
            const turn = sin_cos_pi(N, rest);
            const zero = wide(N, 0.0);
            const below = @select(f64, in_sine, -(wide(N, 1.0) + turn.cos) / wide(N, pi), zero);
            const below_sum = @select(f64, in_sine, -((rest - wide(N, 1.0)) + turn.sin / wide(N, pi)) / wide(N, pi), zero);
            const at_one = wide(N, 0.5 + 0.6 / pi);
            const over = a - wide(N, 1.0);
            const near = Integrals(N){
                .first = wide(N, 0.5) * a * a + wide(N, 0.3 / pi) * (wide(N, 1.0) - turn.cos),
                .second = side * (a * a * a / wide(N, 6.0) + wide(N, 0.3 / pi) * (a - turn.sin / wide(N, pi))),
            };
            const beyond = Integrals(N){
                .first = at_one + over + wide(N, 0.3) * (below - wide(N, 2.0 / pi) * turns),
                .second = side * (wide(N, 1.0 / 6.0 + 0.3 / pi) + at_one * over + wide(N, 0.5) * over * over +
                    wide(N, 0.3) * (below_sum - turns / wide(N, pi)) - wide(N, 0.6 / pi) * turns * (turns - wide(N, 1.0) + rest)),
            };
            return .{ .first = @select(f64, inside, near.first, beyond.first), .second = @select(f64, inside, near.second, beyond.second) };
        },
        .fold => {
            const turn = sin_cos(N, v);
            return .{ .first = wide(N, 1.0) - turn.cos, .second = v - turn.sin };
        },
        .bitcrush => unreachable,
        .rectify => return .{
            .first = @select(f64, inside, wide(N, 0.5) * v * a, side * (a - wide(N, 0.5))),
            .second = @select(f64, inside, a * a * a / wide(N, 6.0), wide(N, 0.5) * a * (a - wide(N, 1.0)) + wide(N, 1.0 / 6.0)),
        },
        .clip => return .{
            .first = @select(f64, inside, wide(N, 0.5) * a * a, a - wide(N, 0.5)),
            .second = side * @select(f64, inside, a * a * a / wide(N, 6.0), wide(N, 0.5) * a * (a - wide(N, 1.0)) + wide(N, 1.0 / 6.0)),
        },
    }
}

/// Along the line from one sample to the next: the mean of the shaper
/// weighted towards the one it goes to, and towards the one it comes from.
/// Both together are the mean between the two.
fn Halves(comptime N: comptime_int) type {
    return struct { to: Lanes(N), from: Lanes(N) };
}

inline fn halves_between(comptime mode: DistortionMode, comptime N: comptime_int, v_from: Lanes(N), at_from: Integrals(N), v_to: Lanes(N), at_to: Integrals(N)) Halves(N) {
    const way = v_to - v_from;
    const far = @abs(way) > wide(N, SAME) * @max(wide(N, 1.0), @abs(v_to));
    const over = wide(N, 1.0) / way;
    const slope = (at_to.second - at_from.second) * over;
    var halves = Halves(N){ .to = (at_to.first - slope) * over, .from = (slope - at_from.first) * over };
    if (@reduce(.And, far)) return halves;
    inline for (0..N) |lane| {
        if (!far[lane]) {
            const close = halves_close(mode, v_from[lane], way[lane]);
            halves.to[lane] = close.to;
            halves.from[lane] = close.from;
        }
    }
    return halves;
}

const Close = struct { to: f64, from: f64 };

/// The same where the line is too short for a difference of the integrals:
/// two points to each piece of it, which is exact for a parabola. A piece
/// ends where the shaper has a corner: one at 0 is met by the quietest sound.
fn halves_close(comptime mode: DistortionMode, v_from: f64, way: f64) Close {
    const v_to = v_from + way;
    for (corners(mode)) |corner| {
        if ((v_from < corner) != (v_to < corner)) {
            const at = (corner - v_from) / way;
            const before = two_points(mode, v_from, way, 0.0, at);
            const behind = two_points(mode, v_from, way, at, 1.0);
            return .{ .to = before.to + behind.to, .from = before.from + behind.from };
        }
    }
    return two_points(mode, v_from, way, 0.0, 1.0);
}

/// Where the slope of a shaper jumps, or, in the tube and the tape at 0, how
/// fast it changes. (Beyond 1 the fuzz has more of them, at every whole
/// number; a sound that loud moves in longer steps.)
fn corners(mode: DistortionMode) []const f64 {
    return switch (mode) {
        .rectify => &.{ 0.0, -1.0, 1.0 },
        .tube, .tape, .diode => &.{0.0},
        .clip, .fuzz => &.{ -1.0, 1.0 },
        .fold, .bitcrush => &.{},
    };
}

/// The two weighted means over the part of the line from `start` to `end`
/// (0 is the sample it comes from, 1 the one it goes to).
inline fn two_points(comptime mode: DistortionMode, v_from: f64, way: f64, start: f64, end: f64) Close {
    const middle = 0.5 * (start + end);
    const half = 0.5 * (end - start);
    const aside = half / @sqrt(3.0);
    const low = shape(mode, v_from + way * (middle - aside));
    const high = shape(mode, v_from + way * (middle + aside));
    const to = half * ((middle - aside) * low + (middle + aside) * high);
    return .{ .to = to, .from = half * (low + high) - to };
}

/// The bitcrusher: `drive` sets the number of levels, as in `bitcrush_shape`.
fn crush(v: V2, drive: f64) V2 {
    const levels = splat(@max(2.0, 256.0 / @max(1.0, drive)));
    return @round(@min(splat(1.0), @max(splat(-1.0), v)) * levels) / levels;
}

/// Dry and wet, the same number of samples late.
pub const DryWet = struct { dry: V2, wet: V2 };

pub const Stage = struct {
    const Self = @This();
    const First = halfband.Halfband(halfband.FIRST);
    const Second = halfband.Halfband(halfband.SECOND);
    const Third = halfband.Halfband(halfband.THIRD);
    const Fourth = halfband.Halfband(halfband.FOURTH);

    up_first: band_edge.BandEdge = .{},
    up_second: Second = .{},
    up_third: Third = .{},
    up_fourth: Fourth = .{},
    dry_down_fourth: Fourth = .{},
    wet_down_fourth: Fourth = .{},
    dry_down_third: Third = .{},
    wet_down_third: Third = .{},
    dry_down_second: Second = .{},
    wet_down_second: Second = .{},
    dry_down_first: First = .{},
    wet_down_first: First = .{},
    /// At the rate the shaper runs at: the two samples before, as they went
    /// in; the one before with the drive on it, its integrals, and the half of
    /// the mean around it that lies in front of it.
    before: [2]V2 = .{ splat(0.0), splat(0.0) },
    driven_before: V2 = splat(0.0),
    first_before: V2 = splat(0.0),
    second_before: V2 = splat(0.0),
    half_before: V2 = splat(0.0),
    /// The two samples before of dry and wet, for the three taps.
    dry_taps: [2]V2 = .{ splat(0.0), splat(0.0) },
    wet_taps: [2]V2 = .{ splat(0.0), splat(0.0) },
    /// What the stage gave a sample ago, where it holds its output back by
    /// one (see `held_back`).
    kept: DryWet = .{ .dry = splat(0.0), .wet = splat(0.0) },

    pub fn reset(self: *Self) void {
        self.* = .{};
    }

    /// The sample before each of a pair: the last one of the pair before,
    /// and the first one of this.
    inline fn one_back(before: V2, pair: Lanes(4)) Lanes(4) {
        return std.simd.join(before, std.simd.extract(pair, 0, 2));
    }

    /// Two samples at the rate the shaper runs at, in one go: what either of
    /// them waits for is long, and little of it is the other.
    inline fn shaped(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, pair: [2]V2, drive: f64) [2]DryWet {
        if (!has_integral(mode)) return .{
            .{ .dry = pair[0], .wet = splat(CEILING) * crush(pair[0] / splat(CEILING), drive) },
            .{ .dry = pair[1], .wet = splat(CEILING) * crush(pair[1] / splat(CEILING), drive) },
        };

        const now = std.simd.join(pair[0], pair[1]);
        const driven = @min(wide(4, INPUT_LIMIT), @max(wide(4, -INPUT_LIMIT), now * wide(4, drive / CEILING)));
        const found = integrals(mode, 4, driven);
        const held = Integrals(4){ .first = one_back(self.first_before, found.first), .second = one_back(self.second_before, found.second) };
        const halves = halves_between(mode, 4, one_back(self.driven_before, driven), held, driven, found);
        const wet = wide(4, CEILING) * (one_back(self.half_before, halves.to) + halves.from);
        self.driven_before = std.simd.extract(driven, 2, 2);
        self.first_before = std.simd.extract(found.first, 2, 2);
        self.second_before = std.simd.extract(found.second, 2, 2);
        self.half_before = std.simd.extract(halves.to, 2, 2);
        // What taking the mean does to a sound it leaves alone.
        const dry = (std.simd.join(self.before[1], self.before[0]) + wide(4, 4.0) * one_back(self.before[0], now) + now) * wide(4, 1.0 / 6.0);
        self.before = .{ pair[1], pair[0] };

        // The three taps, on both alike.
        const a = wide(4, lift(factor));
        const centre = wide(4, 1.0 + 2.0 * lift(factor));
        const dry_out = centre * one_back(self.dry_taps[0], dry) - a * (dry + std.simd.join(self.dry_taps[1], self.dry_taps[0]));
        const wet_out = centre * one_back(self.wet_taps[0], wet) - a * (wet + std.simd.join(self.wet_taps[1], self.wet_taps[0]));
        self.dry_taps = .{ std.simd.extract(dry, 2, 2), std.simd.extract(dry, 0, 2) };
        self.wet_taps = .{ std.simd.extract(wet, 2, 2), std.simd.extract(wet, 0, 2) };
        return .{
            .{ .dry = std.simd.extract(dry_out, 0, 2), .wet = std.simd.extract(wet_out, 0, 2) },
            .{ .dry = std.simd.extract(dry_out, 2, 2), .wet = std.simd.extract(wet_out, 2, 2) },
        };
    }

    /// One sample at the rate of `level` doublings: up once more, both
    /// halves on, and down again; at the top, the shaper on both.
    inline fn descend(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, comptime level: comptime_int, sample: V2, drive: f64) DryWet {
        // Every level and the shaper are laid out in line, for each mode.
        @setEvalBranchQuota(50_000);
        const up = switch (level) {
            0 => &self.up_first,
            1 => &self.up_second,
            2 => &self.up_third,
            else => &self.up_fourth,
        };
        const dry_down = switch (level) {
            0 => &self.dry_down_first,
            1 => &self.dry_down_second,
            2 => &self.dry_down_third,
            else => &self.dry_down_fourth,
        };
        const wet_down = switch (level) {
            0 => &self.wet_down_first,
            1 => &self.wet_down_second,
            2 => &self.wet_down_third,
            else => &self.wet_down_fourth,
        };
        // The band edge runs at twice the rate: the sample, and nothing
        // between it and the next.
        const pair = if (level == 0) .{ up.run(splat(2.0) * sample), up.run(splat(0.0)) } else up.up(sample);
        const out: [2]DryWet = if (level + 1 == doublings(factor))
            self.shaped(mode, factor, .{ pair[0], pair[1] }, drive)
        else
            .{ self.descend(mode, factor, level + 1, pair[0], drive), self.descend(mode, factor, level + 1, pair[1], drive) };
        return .{ .dry = dry_down.down(out[0].dry, out[1].dry), .wet = wet_down.down(out[0].wet, out[1].wet) };
    }

    /// Twice the sample rate is 4.6 samples late, the higher rates 5.6 to
    /// 5.9. It holds its output back by one sample: all rates are then
    /// within a third of a sample of each other, and one can be faded into
    /// another under a sound (`Distortion.hand_over`).
    fn held_back(comptime factor: Oversampling) bool {
        return factor == .twice;
    }

    /// One sample in, the dry and the shaped signal out, both late by the
    /// same few samples (`latency`). The wet signal is the shaper alone:
    /// what follows it (DC blocker, tone, mix) is the caller's.
    pub inline fn process(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, sample: V2, drive: f64) DryWet {
        const out = self.descend(mode, factor, 0, sample, drive);
        if (!comptime held_back(factor)) return out;
        const before = self.kept;
        self.kept = out;
        return before;
    }

    /// How late dry and wet are, in samples, at low frequencies.
    pub fn latency(comptime mode: DistortionMode, comptime factor: Oversampling) f64 {
        // Through a half-band filter there and back: 3.676, 2.708, 1.596
        // and 1.613 samples of its higher rate each way. At the top: one
        // sample for the mean, one for the three taps.
        const up_first = 4.089; // band_edge.zig
        const each_way = [_]f64{ 0.5 * (up_first + 3.676), 2.708, 1.596, 1.613 };
        var samples: f64 = if (has_integral(mode)) 2.0 / @as(f64, @floatFromInt(@intFromEnum(factor))) else 0.0;
        inline for (0..doublings(factor)) |level| samples += each_way[level] / @as(f64, @floatFromInt(1 << level));
        if (held_back(factor)) samples += 1.0;
        return samples;
    }
};

// ── The effect: the stage, what follows it, and its controls ─────────
// What the engine runs on its master bus.
//
//     out = x + through * (mixed - x)
//     mixed = dry + mix * (wet - dry)
//
// `dry` and `wet` come out of the stage a few samples late, the same few.
// `wet` goes through a DC blocker (the uneven shapers give a sound a
// constant part) and the tone lowpass.
//
// Every control glides (utilities/glide.zig): read once a block and used
// as it came, a move of the drive was a step in the level that goes into
// the shaper, and a move of the mix a step in the signal.
//
// `through` is what makes the few samples of delay come and go without an
// edge. With the effect at rest the signal is not delayed and nothing is
// computed; from one sample to the next the same signal 4 samples late is
// a jump. So the delayed path fades in over the signal as it is.
//
// Another shaper or another rate (another quality tier, or a shaper that
// needs another) is another stage, which is faded in over the old one while
// both run (`hand_over`). Another shaper at the same rate was put in place
// with the wet signal taken out for the moment: under a held tone at drive
// 0.5 the sound went dry and back, and the DC blocker started again at
// 200 Hz on another constant part (an asymmetric shaper's): -42.6 dB
// between the harmonics where a held shaper has -133.7 (fx_distortion,
// Shaper-Switch).

/// The drive control at 1 is a drive of e^3, about 20.
pub const DRIVE_EXPONENT: f64 = 3.0;
/// Corner of the tone lowpass for the control at 0 and at 1.
pub const TONE_LOW_HZ: f64 = 200.0;
pub const TONE_HIGH_HZ: f64 = 20_000.0;
/// Corner of the DC blocker, and where it starts when a shaper comes in
/// under a sound: at 5 Hz the blocker takes 30 ms to find the constant
/// part, and until then that part is in the output and then swings back.
/// Starting high and coming down within DC_SETTLE_S the blocker has it in a
/// few milliseconds, while the shaper is still on its way in.
pub const DC_HZ: f64 = 5.0;
pub const DC_START_HZ: f64 = 200.0;
pub const DC_SETTLE_S: f64 = 0.040;

const CONTROL_PERIOD: u32 = 16;
/// Time constant of each of the two lowpasses a control goes through.
const SMOOTH_S: f64 = 0.004;

/// A control on its way: its glide at the last control step and the
/// straight line towards it.
const Moving = glide_mod.Line(f64, CONTROL_PERIOD);

pub const Distortion = struct {
    const Self = @This();

    // What the controls say.
    drive: f64 = 1.0,
    mix: f64 = 0.0,
    tone_hz: f64 = TONE_HIGH_HZ,
    mode: DistortionMode = .tube,
    tier: quality.QualityTier = .eco,

    // Where the signal is.
    stage: Stage = .{},
    /// The shaper and the rate in the signal right now.
    shaping: DistortionMode = .tube,
    running: Oversampling = .twice,
    amount: Moving = .{},
    gain: Moving = .{},
    /// The share of the way the tone lowpass goes in a sample.
    bright: Moving = .{},
    through: Moving = .{},
    dc_in: V2 = splat(0.0),
    dc_out: V2 = splat(0.0),
    dc_hz: f64 = DC_HZ,
    toned: V2 = splat(0.0),
    countdown: u32 = 0,
    /// Out of the signal: nothing is computed and nothing is held.
    resting: bool = true,
    /// Another rate under a sound: the stage that takes over, its shaper
    /// and rate, and how many samples it has run (see `hand_over`).
    next: Stage = .{},
    next_shaping: DistortionMode = .tube,
    next_running: Oversampling = .twice,
    handing: bool = false,
    handed: u32 = 0,
    /// How long the stage that takes over runs unheard, and is faded in.
    hand_warm: u32 = HAND_WARM,
    hand_fade: u32 = HAND_FADE,
    /// Its own DC blocker while it takes over (another shaper has another
    /// constant part: one blocker behind the fade let the step through).
    next_dc_in: V2 = splat(0.0),
    next_dc_out: V2 = splat(0.0),
    next_dc_hz: f64 = DC_HZ,

    /// A new distortion on zeroed memory: only what does not start at zero
    /// is written. The two stages are zeroes, and written whole they took a
    /// page a layer that a new engine never needs.
    pub fn init_on_zero(self: *Self) void {
        const new: Self = comptime .{};
        inline for (@typeInfo(Self).@"struct".fields) |field| {
            if (field.type != Stage) @field(self, field.name) = @field(new, field.name);
        }
    }

    /// 0 to 1: a drive of 1 to e^3.
    pub fn set_drive(self: *Self, amount: f32) void {
        const part: f64 = if (amount == amount) std.math.clamp(amount, 0.0, 1.0) else 0.0;
        self.drive = @exp(DRIVE_EXPONENT * part);
    }

    pub fn set_mix(self: *Self, mix: f32) void {
        self.mix = if (mix == mix) std.math.clamp(mix, 0.0, 1.0) else 0.0;
    }

    /// 0 to 1: the corner of the lowpass behind the shaper, 200 Hz to 20 kHz.
    pub fn set_tone(self: *Self, tone: f32) void {
        const part: f64 = if (tone == tone) std.math.clamp(tone, 0.0, 1.0) else 1.0;
        self.tone_hz = TONE_LOW_HZ + part * (TONE_HIGH_HZ - TONE_LOW_HZ);
    }

    pub fn set_mode(self: *Self, mode: DistortionMode) void {
        self.mode = mode;
    }

    /// The quality tier decides, with the shaper, how far above the sample
    /// rate the shaper runs (`rate_for`).
    pub fn set_quality(self: *Self, tier: quality.QualityTier) void {
        self.tier = tier;
    }

    /// True when the effect is out of the signal: the mix is at zero, has
    /// arrived there, and the signal is not delayed any more.
    pub fn is_idle(self: *const Self) bool {
        return self.mix == 0.0 and self.amount.is_at(0.0) and self.through.is_at(0.0);
    }

    fn tone_share(self: *const Self, sample_rate: f64) f64 {
        return 1.0 - @exp(-2.0 * std.math.pi * self.tone_hz / sample_rate);
    }

    /// Start from rest, with every control where it is set. Under a sound
    /// the delayed path and the shaper fade in over it; `quiet` says that
    /// nothing sounds, and then the effect is there at once: the next note
    /// has it from its first sample.
    fn wake(self: *Self, quiet: bool, sample_rate: f32) void {
        self.resting = false;
        self.stage.reset();
        self.shaping = self.mode;
        self.running = rate_for(self.mode, self.tier);
        self.gain.put(self.drive);
        self.bright.put(self.tone_share(sample_rate));
        self.amount.put(if (quiet) self.mix else 0.0);
        self.through.put(if (quiet) 1.0 else 0.0);
        self.dc_in = splat(0.0);
        self.dc_out = splat(0.0);
        self.dc_hz = if (quiet) DC_HZ else DC_START_HZ;
        self.toned = splat(0.0);
        self.countdown = 0;
        self.handing = false;
    }

    /// The stage that takes over runs this many samples on the signal before
    /// anything of it is heard (its filters start empty, and ring), and is
    /// then faded in over this many.
    const HAND_WARM: u32 = 128;
    const HAND_FADE: u32 = 192;
    /// Another shaper: the new stage runs unheard while its DC blocker comes
    /// down from DC_START_HZ (DC_SETTLE_S), then is faded in over 10 ms (a
    /// change of timbre; 4 ms spread the change over 250 Hz around each
    /// harmonic).
    const SHAPER_FADE_S: f64 = 0.010;

    /// One control step: where every control is heading, a change of the
    /// shaper once the wet signal is out, and a change of the rate.
    ///
    /// Another rate is another stage. It was put in the place of the old
    /// one with the whole path out of the signal: the path went out, was
    /// changed, and came back, and for those milliseconds the sound was
    /// the dry one. A held tone through the tube changed its level by 1.5
    /// dB when the quality tier was changed under it (quality suite of the
    /// rig, 4-TierUnderNote, 2026-11-25), and a tier can change by itself
    /// under load. Now the new stage runs beside the old one on the same
    /// signal, settles, and is faded in over it (`hand_over`); the rates
    /// are as late as each other to a third of a sample (`Stage.held_back`).
    fn control(self: *Self, sample_rate: f64) void {
        const alpha = glide_mod.alpha(f64, @as(f64, CONTROL_PERIOD), SMOOTH_S, sample_rate);
        const rate = rate_for(self.mode, self.tier);
        if (self.handing) {
            if (self.handed >= self.hand_warm + self.hand_fade) {
                self.stage = self.next;
                self.running = self.next_running;
                self.shaping = self.next_shaping;
                self.dc_in = self.next_dc_in;
                self.dc_out = self.next_dc_out;
                self.dc_hz = self.next_dc_hz;
                self.handing = false;
            }
        } else if (rate != self.running or self.mode != self.shaping) {
            self.next.reset();
            self.next_running = rate;
            self.next_shaping = self.mode;
            self.handing = true;
            self.handed = 0;
            if (self.mode != self.shaping) {
                self.hand_warm = @intFromFloat(@round(DC_SETTLE_S * sample_rate));
                self.hand_fade = @intFromFloat(@round(SHAPER_FADE_S * sample_rate));
                self.next_dc_in = splat(0.0);
                self.next_dc_out = splat(0.0);
                self.next_dc_hz = DC_START_HZ;
            } else {
                // The same shaper at another rate: the same constant part.
                self.hand_warm = HAND_WARM;
                self.hand_fade = HAND_FADE;
                self.next_dc_in = self.dc_in;
                self.next_dc_out = self.dc_out;
                self.next_dc_hz = self.dc_hz;
            }
        }
        self.through.aim(if (self.mix > 0.0) 1.0 else 0.0, alpha);
        self.amount.aim(self.mix, alpha);
        self.gain.aim(self.drive, alpha);
        self.bright.aim(self.tone_share(sample_rate), alpha);
    }

    /// What goes into the effect is another signal from now on (it was
    /// given another place in the chain). The DC blocker starts high again:
    /// another level at an asymmetric shaper is another constant part, and
    /// at 5 Hz the blocker would let it through for thirty milliseconds.
    pub fn input_changes(self: *Self) void {
        self.dc_hz = DC_START_HZ;
        self.next_dc_hz = DC_START_HZ;
    }

    /// Go to rest at once. For when nothing reaches the effect any more:
    /// what it holds would come back with the next sound.
    pub fn rest(self: *Self) void {
        self.resting = true;
        self.handing = false;
        self.amount.put(0.0);
        self.through.put(0.0);
    }

    /// Shape `left` and `right` in place. At a mix of zero, once the effect
    /// has left the signal, they are not touched. `quiet` says that nothing
    /// sounded before this block.
    pub fn process(self: *Self, left: []f32, right: []f32, sample_rate: f32, quiet: bool) void {
        std.debug.assert(left.len == right.len);
        if (self.resting) {
            if (self.mix == 0.0) return;
            self.wake(quiet, sample_rate);
        }
        self.render(left, right, sample_rate);
        if (self.is_idle()) self.resting = true;
    }

    fn render(self: *Self, left: []f32, right: []f32, sample_rate: f32) void {
        var done: usize = 0;
        while (done < left.len) {
            if (self.countdown == 0) {
                self.control(sample_rate);
                self.countdown = CONTROL_PERIOD;
            }
            const count = @min(left.len - done, self.countdown);
            if (self.handing) {
                self.hand_over(left[done..][0..count], right[done..][0..count], sample_rate);
            } else {
                // One loop for each shaper at each rate, chosen here.
                switch (self.shaping) {
                    inline else => |mode| switch (self.running) {
                        inline else => |factor| self.run(mode, factor, left[done..][0..count], right[done..][0..count], sample_rate),
                    },
                }
            }
            self.countdown -= @intCast(count);
            done += count;
        }
    }

    /// Left and right as they go in. What is no number goes in as silence: it
    /// would stay in the filters of both ways until the effect rests.
    inline fn taken(l: f32, r: f32) V2 {
        const x = V2{ l, r };
        return @select(f64, @abs(x) <= splat(std.math.floatMax(f32)), x, splat(0.0));
    }

    fn run(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, left: []f32, right: []f32, sample_rate: f64) void {
        const dc_turn = 2.0 * std.math.pi / sample_rate;
        const dc_fall = @exp(@log(DC_HZ / DC_START_HZ) / (DC_SETTLE_S * sample_rate));
        for (left, right) |*l, *r| {
            const x = taken(l.*, r.*);
            const out = self.stage.process(mode, factor, x, self.gain.advance());
            // DC blocker: y = x - x_before + keep * y_before.
            if (self.dc_hz > DC_HZ) self.dc_hz = @max(DC_HZ, self.dc_hz * dc_fall);
            const blocked = dc_block.step(V2, out.wet, &self.dc_in, &self.dc_out, splat(1.0 - dc_turn * self.dc_hz));
            self.toned += splat(self.bright.advance()) * (blocked - self.toned);
            const wet_share = self.amount.advance();
            const mixed = out.dry + splat(wet_share) * (self.toned - out.dry);
            const y = x + splat(self.through.advance()) * (mixed - x);
            l.* = @floatCast(y[0]);
            r.* = @floatCast(y[1]);
        }
    }

    /// A stretch of at most CONTROL_PERIOD samples through one stage.
    fn stage_stretch(comptime mode: DistortionMode, comptime factor: Oversampling, stage: *Stage, left: []const f32, right: []const f32, drives: []const f64, out: []DryWet) void {
        for (left, right, drives, out) |l, r, drive, *o| o.* = stage.process(mode, factor, taken(l, r), drive);
    }

    /// A stretch while another rate takes over: both stages on the same
    /// signal, the new one faded in over the old one once it has settled,
    /// and behind them what `run` does. Twice the work of `run`, for
    /// hand_warm + hand_fade samples (6.7 ms for another rate, 50 ms for
    /// another shaper).
    fn hand_over(self: *Self, left: []f32, right: []f32, sample_rate: f64) void {
        std.debug.assert(left.len <= CONTROL_PERIOD);
        var drives: [CONTROL_PERIOD]f64 = undefined;
        for (drives[0..left.len]) |*drive| drive.* = self.gain.advance();
        var old: [CONTROL_PERIOD]DryWet = undefined;
        var new: [CONTROL_PERIOD]DryWet = undefined;
        switch (self.shaping) {
            inline else => |mode| switch (self.running) {
                inline else => |factor| stage_stretch(mode, factor, &self.stage, left, right, drives[0..left.len], old[0..left.len]),
            },
        }
        switch (self.next_shaping) {
            inline else => |mode| switch (self.next_running) {
                inline else => |factor| stage_stretch(mode, factor, &self.next, left, right, drives[0..left.len], new[0..left.len]),
            },
        }
        const dc_turn = 2.0 * std.math.pi / sample_rate;
        const dc_fall = @exp(@log(DC_HZ / DC_START_HZ) / (DC_SETTLE_S * sample_rate));
        for (left, right, old[0..left.len], new[0..left.len], 0..) |*l, *r, was, will, i| {
            const at = self.handed + @as(u32, @intCast(i));
            const t = if (at <= self.hand_warm) 0.0 else @min(1.0, @as(f64, @floatFromInt(at - self.hand_warm)) / @as(f64, @floatFromInt(self.hand_fade)));
            const share = splat(t * t * (3.0 - 2.0 * t));
            const dry = was.dry + share * (will.dry - was.dry);
            const x = taken(l.*, r.*);
            // Each stage through its own DC blocker, then the fade.
            if (self.dc_hz > DC_HZ) self.dc_hz = @max(DC_HZ, self.dc_hz * dc_fall);
            const old_blocked = dc_block.step(V2, was.wet, &self.dc_in, &self.dc_out, splat(1.0 - dc_turn * self.dc_hz));
            if (self.next_dc_hz > DC_HZ) self.next_dc_hz = @max(DC_HZ, self.next_dc_hz * dc_fall);
            const new_blocked = dc_block.step(V2, will.wet, &self.next_dc_in, &self.next_dc_out, splat(1.0 - dc_turn * self.next_dc_hz));
            const blocked = old_blocked + share * (new_blocked - old_blocked);
            self.toned += splat(self.bright.advance()) * (blocked - self.toned);
            const wet_share = self.amount.advance();
            const mixed = dry + splat(wet_share) * (self.toned - dry);
            const y = x + splat(self.through.advance()) * (mixed - x);
            l.* = @floatCast(y[0]);
            r.* = @floatCast(y[1]);
        }
        self.handed += @intCast(left.len);
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "distortion: new on zeroed memory is the distortion of its defaults" {
    var on_zero: Distortion = undefined;
    @memset(std.mem.asBytes(&on_zero), 0);
    on_zero.init_on_zero();
    try std.testing.expectEqualDeep(Distortion{}, on_zero);
}

test "tube: asymmetric — positive and negative shapes differ" {
    const pos = process_sample(0.5, 2.0, .tube);
    const neg = process_sample(-0.5, 2.0, .tube);
    try std.testing.expect(@abs(pos) != @abs(neg));
}

test "all modes bounded to [-1, 1]" {
    const modes = [_]DistortionMode{ .tube, .tape, .fuzz, .fold, .bitcrush, .rectify, .diode, .clip };
    for (modes) |mode| {
        for (0..1000) |i| {
            const input = @as(f32, @floatFromInt(@as(i32, @intCast(i)) - 500)) * 0.01;
            const out = process_sample(input, 5.0, mode);
            try std.testing.expect(out >= -1.0 and out <= 1.0);
        }
    }
}

test "no NaN/Inf with extreme values" {
    const modes = [_]DistortionMode{ .tube, .tape, .fuzz, .fold, .bitcrush, .rectify, .diode, .clip };
    const extremes = [_]f32{ 0.0, 0.001, 1.0, 10.0, 1000.0, -1000.0, std.math.floatMax(f32), -std.math.floatMax(f32) };
    for (modes) |mode| {
        for (extremes) |input| {
            const out = process_sample(input, 100.0, mode);
            try std.testing.expect(!std.math.isNan(out));
            try std.testing.expect(!std.math.isInf(out));
        }
    }
}

test "tape: symmetric — |f(x)| == |f(-x)|" {
    const pos = process_sample(0.5, 3.0, .tape);
    const neg = process_sample(-0.5, 3.0, .tape);
    try std.testing.expectApproxEqAbs(@abs(pos), @abs(neg), 0.0001);
}

test "tape: unity gain at origin" {
    const out = process_sample(0.001, 1.0, .tape);
    try std.testing.expectApproxEqAbs(0.001, out, 0.0001);
}

test "fold: creates wavefolding at high drive" {
    // At drive=1, sin(0.5) ≈ 0.479 (gentle shaping)
    const low = process_sample(0.5, 1.0, .fold);
    try std.testing.expectApproxEqAbs(@sin(0.5), low, 0.001);
    // At drive=10, sin(5.0) ≈ -0.959 (folded — sign inverted!)
    const high = process_sample(0.5, 10.0, .fold);
    try std.testing.expect(high < 0); // sign inversion = wavefolding
}

test "bitcrush: quantization visible at high drive" {
    // High drive = few levels = large steps
    const a = process_sample(0.3, 15.0, .bitcrush);
    const b = process_sample(0.31, 15.0, .bitcrush);
    // With ~17 levels, nearby inputs often map to same output
    try std.testing.expect(@abs(a - b) < 0.1);
}

test "rectify: output always non-negative" {
    for (0..100) |i| {
        const input = @as(f32, @floatFromInt(@as(i32, @intCast(i)) - 50)) * 0.02;
        const out = process_sample(input, 2.0, .rectify);
        try std.testing.expect(out >= 0.0);
    }
}

test "diode: asymmetric — different positive/negative saturation" {
    const pos = process_sample(0.5, 3.0, .diode);
    const neg = process_sample(-0.5, 3.0, .diode);
    try std.testing.expect(@abs(pos) != @abs(neg));
    try std.testing.expect(pos > 0); // positive saturation
    try std.testing.expect(neg < 0); // negative saturation
}

test "process_block matches sequential process_sample" {
    var in_buf: [BLOCK_SIZE]f32 = undefined;
    for (&in_buf, 0..) |*s, i| {
        s.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.5;
    }

    const modes = [_]DistortionMode{ .tube, .tape, .fold, .diode };
    for (modes) |mode| {
        var block_out: [BLOCK_SIZE]f32 = undefined;
        process_block(&block_out, &in_buf, 3.0, mode);

        for (block_out, in_buf) |b, inp| {
            const s = process_sample(inp, 3.0, mode);
            try std.testing.expectApproxEqAbs(b, s, 0.0001);
        }
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

fn bench_mode(mode: DistortionMode) u64 {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var in_buf = [_]f32{0.3} ** BLOCK_SIZE;
    var out_buf: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| process_block(&out_buf, &in_buf, 3.0, mode);

    const iterations: u64 = if (strict) 1_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        process_block(&out_buf, &in_buf, 3.0, mode);
        std.mem.doNotOptimizeAway(&out_buf);
    }
    return timer.read() / iterations;
}

test "benchmark: Tube" {
    const ns = bench_mode(.tube);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 300 else 20_000;
    std.debug.print("\n[WP-045] Tube: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Tape" {
    const ns = bench_mode(.tape);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 300 else 20_000;
    std.debug.print("\n[WP-045] Tape: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Fuzz" {
    const ns = bench_mode(.fuzz);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 350 else 20_000;
    std.debug.print("\n[WP-045] Fuzz: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Fold" {
    const ns = bench_mode(.fold);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 300 else 20_000;
    std.debug.print("\n[WP-045] Fold: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Bitcrush" {
    const ns = bench_mode(.bitcrush);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 400 else 20_000;
    std.debug.print("\n[WP-045] Bitcrush: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Rectify" {
    const ns = bench_mode(.rectify);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 150 else 10_000;
    std.debug.print("\n[WP-045] Rectify: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Diode" {
    const ns = bench_mode(.diode);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 300 else 20_000;
    std.debug.print("\n[WP-045] Diode: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

test "benchmark: Clip" {
    const ns = bench_mode(.clip);
    const budget: u64 = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 150 else 10_000;
    std.debug.print("\n[WP-045] Clip: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(ns < budget);
}

// ── Tests of the stage ───────────────────────────────────────────────

const STAGE_RATE: f64 = 48_000.0;
const INTEGRATED = [_]DistortionMode{ .tube, .tape, .fuzz, .fold, .rectify, .diode, .clip };
const FACTORS = [_]Oversampling{ .twice, .four_times, .eight_times, .sixteen_times };

/// The integrals at `v`, the same in either channel whatever the other has.
fn integrals_at(comptime mode: DistortionMode, v: f64) !struct { first: f64, second: f64 } {
    const left = integrals(mode, 2, .{ v, 1.7 - v });
    const right = integrals(mode, 2, .{ -3.1 * v, v });
    try std.testing.expectEqual(left.first[0], right.first[1]);
    try std.testing.expectEqual(left.second[0], right.second[1]);
    return .{ .first = left.first[0], .second = left.second[0] };
}

test "stage: the integrals are the shaper's and the first one's" {
    // Every mode and factor is its own straight-line code.
    @setEvalBranchQuota(100_000);
    // The slope of an integral between two points close together is what it
    // is the integral of, from far below to far above where the shapers bend
    // and clamp.
    const h = 1.0e-5;
    inline for (INTEGRATED) |mode| {
        var worst = [2]f64{ 0.0, 0.0 };
        var v: f64 = -12.0;
        while (v <= 12.0) : (v += 0.00731) {
            const up = try integrals_at(mode, v + h);
            const down = try integrals_at(mode, v - h);
            worst[0] = @max(worst[0], @abs((up.first - down.first) / (2.0 * h) - shape(mode, v)));
            worst[1] = @max(worst[1], @abs((up.second - down.second) / (2.0 * h) - (try integrals_at(mode, v)).first));
        }
        // A stage that held nothing starts from nothing.
        const nothing = integrals(mode, 2, splat(0.0));
        try std.testing.expectEqual([4]f64{ 0.0, 0.0, 0.0, 0.0 }, [4]f64{ nothing.first[0], nothing.first[1], nothing.second[0], nothing.second[1] });
        // Where a shaper has a corner its mean over 2h is off by up to
        // h times the bend; nowhere more.
        std.testing.expect(worst[0] < 5.0e-5 and worst[1] < 5.0e-5) catch |err| {
            std.debug.print("\n{s}: the slope of the first integral is {d:.7} off the shaper, that of the second {d:.7} off the first\n", .{ @tagName(mode), worst[0], worst[1] });
            return err;
        };
    }
}

/// The halves from `from` to `to` in one channel, a long step in the other:
/// the same in the left as in the right, and the long step's its own.
fn beside_a_long_step(comptime mode: DistortionMode, from: f64, to: f64) !Close {
    const left_from = V2{ from, -0.4 };
    const left_to = V2{ to, 1.9 };
    const left = halves_between(mode, 2, left_from, integrals(mode, 2, left_from), left_to, integrals(mode, 2, left_to));
    const right_from = V2{ -0.4, from };
    const right_to = V2{ 1.9, to };
    const right = halves_between(mode, 2, right_from, integrals(mode, 2, right_from), right_to, integrals(mode, 2, right_to));
    const far = halves_between(mode, 2, splat(-0.4), integrals(mode, 2, splat(-0.4)), splat(1.9), integrals(mode, 2, splat(1.9)));
    try std.testing.expectEqual([4]f64{ left.to[0], left.from[0], left.to[1], left.from[1] }, [4]f64{ right.to[1], right.from[1], far.to[0], far.from[0] });
    return .{ .to = left.to[0], .from = left.from[0] };
}

test "stage: the mean stays exact where two samples are all but the same" {
    // Every mode is its own straight-line code.
    @setEvalBranchQuota(100_000);
    // Silence, a constant, the end of a fade: the mean is a quotient of
    // differences that go to nothing there. Held against a fine sum over the
    // line, at levels from -140 dBFS to 18 dB over full scale and for steps
    // from a billionth to a tenth. What it is off by adds to what folds back,
    // and may take 0.1 dB of the highest promise, 75 dB: 1.2 % of it, 113 dB
    // under the louder of the two samples.
    const limit = 2.0e-6;
    const PIECES = 2000;
    var prng = std.Random.DefaultPrng.init(0x5A);
    const random = prng.random();
    var exact = true;
    inline for (INTEGRATED) |mode| {
        var worst: f64 = 0.0;
        var at = [2]f64{ 0.0, 0.0 };
        for ([_]f64{ 1.0e-7, 1.0e-5, 1.0e-3, 0.1, 1.0, 8.0 }) |level| {
            for ([_]f64{ 1.0e-9, 1.0e-7, 1.0e-5, 1.0e-4, 5.0e-4, 1.0e-3, 2.0e-3, 1.0e-2, 0.1 }) |step| {
                for (0..12) |_| {
                    const from = level * (2.0 * random.float(f64) - 1.0);
                    const to = from + step * (2.0 * random.float(f64) - 1.0);
                    // In the other channel a long step: the two go separate
                    // ways, whichever of them it is.
                    const got = try beside_a_long_step(mode, from, to);
                    // The midpoint sum, a corner in it or not, is within
                    // half a piece squared of the mean.
                    var want = Close{ .to = 0.0, .from = 0.0 };
                    for (0..PIECES) |n| {
                        const t = (@as(f64, @floatFromInt(n)) + 0.5) / PIECES;
                        const v = shape(mode, from + (to - from) * t) / PIECES;
                        want.to += t * v;
                        want.from += (1.0 - t) * v;
                    }
                    const loudest = @max(@max(@abs(shape(mode, from)), @abs(shape(mode, to))), 1.0e-12);
                    const off = @max(@abs(got.to - want.to), @abs(got.from - want.from)) / loudest;
                    if (off > worst) {
                        worst = off;
                        at = .{ from, to };
                    }
                }
            }
        }
        // A constant comes out as the shaper's value of it, silence as nothing.
        for ([_]f64{ 0.0, 1.0e-6, 0.3, -0.3, 1.0, -4.0 }) |held| {
            const found = integrals(mode, 2, splat(held));
            const got = halves_between(mode, 2, splat(held), found, splat(held), found);
            for ([2]f64{ got.to[0] + got.from[0], got.to[1] + got.from[1] }) |sum| try std.testing.expectApproxEqAbs(shape(mode, held), sum, 1.0e-15);
            // And beside a channel that moves.
            const alone = try beside_a_long_step(mode, held, held);
            try std.testing.expectApproxEqAbs(shape(mode, held), alone.to + alone.from, 1.0e-15);
        }
        std.debug.print("\n[distortion] {s}: the mean is off by {d:.1} dB at most, from {d:.9} to {d:.9}\n", .{ @tagName(mode), 20.0 * @log10(worst + 1e-30), at[0], at[1] });
        if (worst >= limit) exact = false;
    }
    try std.testing.expect(exact);
}

/// Run `total` samples of a sine of `hz` and `amplitude` on the left
/// through the stage and hand every sample that went in and came out to
/// `each`.
fn stage_run(comptime mode: DistortionMode, comptime factor: Oversampling, hz: f64, amplitude: f64, drive: f64, total: usize, context: anytype) void {
    var stage = Stage{};
    for (0..total) |n| {
        const sample = amplitude * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(n)) / STAGE_RATE);
        const out = stage.process(mode, factor, .{ sample, 0.0 }, drive);
        context.each(n, sample, out);
    }
}

test "stage: a sound it leaves alone comes out at its level, dry and wet the same" {
    // Every mode and factor is its own straight-line code.
    @setEvalBranchQuota(100_000);
    // The clip with a drive of 1 does nothing to a sound below full scale.
    // Then the wet signal has to be the dry one to the last digit, at every
    // frequency: only so can the two be mixed at any ratio without the one
    // being a comb filter on the other.
    const Meter = struct {
        in: f64 = 0.0,
        dry: f64 = 0.0,
        apart: f64 = 0.0,
        fn each(self: *@This(), n: usize, sample: f64, out: DryWet) void {
            if (n < 4800) return;
            self.in += sample * sample;
            self.dry += out.dry[0] * out.dry[0];
            self.apart = @max(self.apart, @abs(out.wet[0] - out.dry[0]));
        }
    };
    const Case = struct { hz: f64, twice_db: f64, more_db: f64 };
    // What is allowed off the level it went in at: 0.06 dB up to 16 kHz
    // and 0.3 dB at 20 kHz at twice the sample rate, 0.01 dB above that.
    for ([_]Case{
        .{ .hz = 100.0, .twice_db = 0.06, .more_db = 0.01 },
        .{ .hz = 1_000.0, .twice_db = 0.06, .more_db = 0.01 },
        .{ .hz = 10_000.0, .twice_db = 0.06, .more_db = 0.01 },
        .{ .hz = 16_000.0, .twice_db = 0.06, .more_db = 0.01 },
        .{ .hz = 20_000.0, .twice_db = 0.30, .more_db = 0.01 },
    }) |case| {
        inline for (FACTORS) |factor| {
            var meter = Meter{};
            stage_run(.clip, factor, case.hz, 0.5, 1.0, 14_400, &meter);
            const level = 10.0 * @log10(meter.dry / meter.in);
            const allowed = if (factor == .twice) case.twice_db else case.more_db;
            // To ten digits, not to the last: the mean is a quotient of two
            // small differences, the smaller the higher the rate.
            std.testing.expect(@abs(level) <= allowed and meter.apart < 1.0e-10) catch |err| {
                std.debug.print("\n{s} at {d} Hz: {d:.4} dB, wet and dry {e:.1} apart\n", .{ @tagName(factor), case.hz, level, meter.apart });
                return err;
            };
        }
    }
}

test "stage: late by the few samples it says" {
    // The phase of a 200 Hz tone, taken against a sine and a cosine.
    const Phase = struct {
        sine: f64 = 0.0,
        cosine: f64 = 0.0,
        fn each(self: *@This(), n: usize, _: f64, out: DryWet) void {
            if (n < 4800) return;
            const angle = 2.0 * std.math.pi * 200.0 * @as(f64, @floatFromInt(n)) / STAGE_RATE;
            self.sine += out.dry[0] * @sin(angle);
            self.cosine += out.dry[0] * @cos(angle);
        }
    };
    inline for (FACTORS) |factor| {
        var phase = Phase{};
        // 11520 samples from sample 4800 on are 48 whole cycles of 200 Hz.
        stage_run(.clip, factor, 200.0, 0.5, 1.0, 16_320, &phase);
        const behind = std.math.atan2(-phase.cosine, phase.sine);
        const samples = behind * STAGE_RATE / (2.0 * std.math.pi * 200.0);
        std.debug.print("\n[WP-045] distortion stage {s}: {d:.3} samples late\n", .{ @tagName(factor), samples });
        try std.testing.expectApproxEqAbs(Stage.latency(.clip, factor), samples, 0.02);
        try std.testing.expect(samples < 6.0);
    }
}

test "stage: exponential, logarithm and angle in four lanes are those of the library" {
    var worst = [_]f64{0.0} ** 3;
    for (0..40_001) |i| {
        const part = @as(f64, @floatFromInt(i)) / 40_000.0;
        // Where the shapers need them, dense near where they begin.
        const fall = 80.0 * part * part;
        const grown = 1.0 + 1.0e6 * part * part * part * part;
        const tangent = @sqrt(3.0) * part;
        worst[0] = @max(worst[0], @abs(exp_down(4, @splat(fall))[i % 4] - @exp(-fall)));
        worst[1] = @max(worst[1], @abs(log_up(4, @splat(grown))[i % 4] - @log(grown)) / @max(1.0, @log(grown)));
        worst[2] = @max(worst[2], @abs(atan_third(4, @splat(tangent))[i % 4] - std.math.atan(tangent)));
    }
    std.debug.print("\n[distortion] off by at most: exponential {d:.18}, logarithm {d:.18}, angle {d:.18}\n", .{ worst[0], worst[1], worst[2] });
    for (worst) |off| try std.testing.expect(off < 2.0e-15);
    // Nothing at nothing, and nothing but numbers far out.
    try std.testing.expectEqual(1.0, exp_down(4, @splat(0.0))[0]);
    try std.testing.expectEqual(0.0, log_up(4, @splat(1.0))[0]);
    try std.testing.expect(exp_down(4, @splat(1.0e30))[0] < 1.0e-300);
}

test "stage: sine and cosine in one are those of the library" {
    var worst: f64 = 0.0;
    for (0..20_001) |i| {
        const turns = 2.0 * @as(f64, @floatFromInt(i)) / 20_000.0;
        const turn = sin_cos_pi(2, .{ turns, 2.0 - turns });
        for ([2]f64{ turns, 2.0 - turns }, [2]f64{ turn.sin[0], turn.sin[1] }, [2]f64{ turn.cos[0], turn.cos[1] }) |at, sine, cosine| {
            worst = @max(worst, @abs(sine - @sin(std.math.pi * at)));
            worst = @max(worst, @abs(cosine - @cos(std.math.pi * at)));
        }
        const v = 80.0 * (turns - 1.0);
        const any = sin_cos(2, .{ v, 0.5 * v });
        // An angle of 80 is itself known to 1.4e-14.
        try std.testing.expectApproxEqAbs(@sin(v), any.sin[0], 3.0e-14);
        try std.testing.expectApproxEqAbs(@cos(v), any.cos[0], 3.0e-14);
        try std.testing.expectApproxEqAbs(@sin(0.5 * v), any.sin[1], 3.0e-14);
        try std.testing.expectApproxEqAbs(@cos(0.5 * v), any.cos[1], 3.0e-14);
    }
    std.debug.print("\n[distortion] sine and cosine in one: off by at most {d:.18}\n", .{worst});
    try std.testing.expect(worst < 2.0e-15);
}

/// Number of samples the folding is measured on, and the line the tone is
/// put on: 5715 * 48000 / 65536 is 4185.8 Hz, the highest C of a piano.
/// With the tone on a line every harmonic is on one too and leaks into no
/// other; what folded back lies on other lines.
const FOLD_SAMPLES: usize = 1 << 16;
const FOLD_LINE: usize = 5715;

/// Energy up to 20 kHz on no harmonic of the tone on line `tone`, against all
/// energy up to 20 kHz, in dB. The constant part is not counted (the effect
/// takes it out), nor what lies above 20 kHz: the half-band filter on the way
/// down lets what is just above half the sample rate fold to just below it,
/// by design, and nobody hears it there.
fn folded_db(re: []f64, im: []f64, tone: usize) f64 {
    @memset(im, 0.0);
    spectrum_mod.transform(re, im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(FOLD_SAMPLES)) / STAGE_RATE);
    var all: f64 = 0.0;
    var off: f64 = 0.0;
    for (1..top + 1) |line| {
        const power = re[line] * re[line] + im[line] * im[line];
        all += power;
        if (line % tone != 0) off += power;
    }
    return 10.0 * @log10(off / all + 1e-30);
}

/// What the promises are held against: a tone, and saws with every partial
/// below half the sample rate, as the oscillator plays them, and with those
/// below 20 kHz only, as a filter leaves them. The partials between 20 kHz
/// and half the rate are not heard, and what a shaper makes of their mirror
/// images is; without them the corners of the wave lie elsewhere, and the
/// rectifier folds more of C8 back.
const Source = struct {
    name: []const u8,
    line: usize,
    saw: bool,
    top_hz: f64 = STAGE_RATE / 2.0,
    amplitude: f64 = 0.39,
    /// Held against the promise of High only.
    high_only: bool = false,

    fn hz(self: Source) f64 {
        return @as(f64, @floatFromInt(self.line)) * STAGE_RATE / @as(f64, @floatFromInt(FOLD_SAMPLES));
    }

    /// FOLD_SAMPLES of it, which it repeats after.
    fn write(self: Source, out: []f64) void {
        @memset(out, 0.0);
        var k: usize = 1;
        while (@as(f64, @floatFromInt(k)) * self.hz() < self.top_hz and (self.saw or k == 1)) : (k += 1) {
            const level = self.amplitude * if (self.saw) 2.0 / std.math.pi / @as(f64, @floatFromInt(k)) else 1.0;
            for (out, 0..) |*v, n| v.* += level * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(n * k * self.line % FOLD_SAMPLES)) / @as(f64, @floatFromInt(FOLD_SAMPLES)));
        }
    }
};
const SOURCES = [_]Source{
    .{ .name = "a tone at 4186 Hz", .line = FOLD_LINE, .saw = false },
    .{ .name = "a saw at 1047 Hz", .line = 1429, .saw = true },
    .{ .name = "a saw at 2093 Hz", .line = 2857, .saw = true },
    .{ .name = "a saw at 4186 Hz", .line = FOLD_LINE, .saw = true },
    .{ .name = "a saw at 4186 Hz up to 20 kHz", .line = FOLD_LINE, .saw = true, .top_hz = 20_000.0 },
    .{ .name = "a saw at 4186 Hz, 2 dB louder", .line = FOLD_LINE, .saw = true, .amplitude = 0.5, .high_only = true },
    .{ .name = "a saw at 4186 Hz up to 20 kHz, 2 dB louder", .line = FOLD_LINE, .saw = true, .top_hz = 20_000.0, .amplitude = 0.5, .high_only = true },
};

test "every shaper keeps the promise of every tier, for a tone and for a saw" {
    // At -8 dBFS with the drive at 15, through each shaper at each rate.
    // `before_db` is what the engine did of the tone before (one point
    // between two samples, two values of the shaper, their mean), from a
    // model of it that agrees with the engine to 0.3 dB.
    @setEvalBranchQuota(100_000);
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, FOLD_SAMPLES);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, FOLD_SAMPLES);
    defer allocator.free(im);
    const in = try allocator.alloc(f64, FOLD_SAMPLES);
    defer allocator.free(in);
    const lead = 4800; // the filters have long settled
    const before_db = [INTEGRATED.len]f64{ -27.2, -28.7, -18.4, -16.0, -6.4, -23.1, -23.4 };
    const drive = @exp(3.0 * 0.9);
    // All of it measured and printed first, then held against the promises:
    // the worst of the sources at each rate.
    var worst = [_][FACTORS.len]f64{.{-300.0} ** FACTORS.len} ** INTEGRATED.len;
    var worst_high = worst;
    for (SOURCES, 0..) |source, which| {
        source.write(in);
        inline for (INTEGRATED, before_db, 0..) |mode, before, shaper| {
            var found: [FACTORS.len]f64 = undefined;
            inline for (FACTORS, 0..) |factor, index| {
                var stage = Stage{};
                for (0..lead + FOLD_SAMPLES) |n| {
                    const out = stage.process(mode, factor, .{ in[n % FOLD_SAMPLES], 0.0 }, drive);
                    if (n >= lead) re[n - lead] = out.wet[0];
                }
                found[index] = folded_db(re, im, source.line);
                worst_high[shaper][index] = @max(worst_high[shaper][index], found[index]);
                if (!source.high_only) worst[shaper][index] = @max(worst[shaper][index], found[index]);
            }
            std.debug.print("\n[distortion] {s}, {s}, drive x15, folded back below 20 kHz: {d:.1} dB at twice the rate, {d:.1} dB at four times, {d:.1} dB at eight, {d:.1} dB at sixteen\n", .{ @tagName(mode), source.name, found[0], found[1], found[2], found[3] });
            // Even the lowest rate is far better than what was.
            if (which == 0) try std.testing.expect(found[0] < before - 10.0);
        }
    }
    var kept = true;
    inline for (INTEGRATED, 0..) |mode, shaper| {
        inline for ([_]quality.QualityTier{ .eco, .high, .ultra }) |tier| {
            const level = comptime doublings(rate_for(mode, tier));
            const all = if (tier == .high) &worst_high[shaper] else &worst[shaper];
            const at = all[level - 1];
            const promised = promise_db(tier);
            if (at >= promised) {
                std.debug.print("{s} in {s}: {d:.1} dB, promised {d:.1} dB\n", .{ @tagName(mode), @tagName(tier), at, promised });
                kept = false;
            }
            // And not at a higher rate than it needs: the rate below would
            // break the promise.
            if (level > 1 and all[level - 2] < promised) {
                std.debug.print("{s} in {s}: the rate below would do ({d:.1} dB, promised {d:.1} dB)\n", .{ @tagName(mode), @tagName(tier), all[level - 2], promised });
                kept = false;
            }
        }
    }
    try std.testing.expect(kept);
}

test "stage: nothing but numbers out, whatever goes in" {
    // Every mode and factor is its own straight-line code.
    @setEvalBranchQuota(100_000);
    const extremes = [_]f64{ 0.0, 1.0e-30, 1.0, -1.0, 1.0e6, -1.0e6, 1.0e30, -1.0e30, std.math.floatMax(f32), -std.math.floatMax(f32) };
    inline for ([_]DistortionMode{ .tube, .tape, .fuzz, .fold, .bitcrush, .rectify, .diode, .clip }) |mode| {
        inline for (FACTORS) |factor| {
            var stage = Stage{};
            for (extremes) |sample| {
                for (0..40) |n| {
                    const out = stage.process(mode, factor, .{ if (n % 3 == 0) sample else -0.5 * sample, sample }, 100.0);
                    inline for (0..2) |channel| {
                        try std.testing.expect(std.math.isFinite(out.dry[channel]));
                        try std.testing.expect(std.math.isFinite(out.wet[channel]));
                    }
                }
            }
        }
    }
}

test "stage: the bitcrusher still has its stairs" {
    // No mean between samples for it: at eight levels a slow ramp comes out
    // in steps an eighth apart.
    var stage = Stage{};
    var levels = [_]bool{false} ** 17;
    for (0..9600) |n| {
        const sample = -1.0 + 2.0 * @as(f64, @floatFromInt(n)) / 9600.0;
        const out = stage.process(.bitcrush, .twice, .{ sample, sample }, 32.0);
        // The filters ring a little around each stair; what is on a level
        // to a thousandth counts.
        const scaled = out.wet[0] / CEILING * 8.0;
        if (@abs(scaled - @round(scaled)) < 1.0e-3) levels[@intFromFloat(@round(scaled) + 8.0)] = true;
    }
    var seen: usize = 0;
    for (levels) |level| seen += @intFromBool(level);
    try std.testing.expect(seen >= 15);
}

fn bench_stage(comptime mode: DistortionMode, comptime factor: Oversampling, budget_ns: u64) !void {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var stage = Stage{};
    var source: [BLOCK_SIZE]V2 = undefined;
    for (&source, 0..) |*s, i| s.* = .{ @sin(@as(f64, @floatFromInt(i)) * 0.31) * 0.4, @sin(@as(f64, @floatFromInt(i)) * 0.23) * 0.3 };
    var sink = splat(0.0);
    const rounds: u64 = if (strict) 20_000 else 20;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        for (source) |s| {
            const out = stage.process(mode, factor, s, 8.0);
            sink += out.wet + out.dry;
        }
        std.mem.doNotOptimizeAway(&sink);
    }
    const ns = timer.read() / rounds;
    const budget: u64 = if (strict) budget_ns else 5_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-045] distortion stage, {s} {s}: {}ns/block (budget: {}ns) {s}\n", .{ @tagName(mode), @tagName(factor), ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// Budgets: twice what the appliance needs on a quiet host (one core, three
// runs: 2.8 to 4.1 us, 7.6 to 11.6 us, 15.4 to 19.0 us).
test "benchmark: distortion stage, clip, twice" {
    try bench_stage(.clip, .twice, 10_000);
}

test "benchmark: distortion stage, tube, twice" {
    try bench_stage(.tube, .twice, 24_000);
}

test "benchmark: distortion stage, tape, four times" {
    try bench_stage(.tape, .four_times, 40_000);
}

// ── Tests of the effect ──────────────────────────────────────────────

/// A sine on both channels, block after block, through `fx`. `each` is
/// handed every sample that came out on the left.
const EffectRun = struct {
    fx: Distortion = .{},
    position: usize = 0,
    hz: f64 = 880.0,
    amplitude: f64 = 0.4,
    last: [2]f32 = .{ 0.0, 0.0 },
    /// The level of the last run (RMS, left).
    level: f64 = 0.0,

    /// Run `blocks` blocks and return the sharpest bend in them: how far
    /// a sample is off the straight line through its two neighbours. An
    /// edge of any size is a bend of that size.
    fn bend(self: *EffectRun, blocks: usize) f32 {
        var sharpest: f32 = 0.0;
        var energy: f64 = 0.0;
        defer self.level = @sqrt(energy / @as(f64, @floatFromInt(blocks * BLOCK_SIZE)));
        for (0..blocks) |_| {
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            for (&left, &right) |*l, *r| {
                const value = self.amplitude * @sin(2.0 * std.math.pi * self.hz * @as(f64, @floatFromInt(self.position)) / STAGE_RATE);
                l.* = @floatCast(value);
                r.* = @floatCast(value);
                self.position += 1;
            }
            self.fx.process(&left, &right, STAGE_RATE, false);
            for (left) |value| {
                sharpest = @max(sharpest, @abs(value - 2.0 * self.last[0] + self.last[1]));
                energy += @as(f64, value) * @as(f64, value);
                self.last[1] = self.last[0];
                self.last[0] = value;
            }
        }
        return sharpest;
    }
};

test "effect: another quality tier under a held tone leaves its level, and brings no edge" {
    // 750 Hz through the tape, fully wet: 64 samples a period, so eight
    // blocks hold sixteen periods and their level does not depend on where
    // they begin. The tape shapes at twice the sample rate in Eco, at four
    // times in High and Ultra.
    // The path went out and came back for another rate: for those
    // milliseconds the sound was the dry one, and the level of a held note
    // changed by 1.5 dB (quality suite of the rig, 4-TierUnderNote).
    var run = EffectRun{ .hz = 750.0 };
    run.fx.set_mode(.tape);
    run.fx.set_drive(0.5);
    run.fx.set_mix(1.0);
    run.fx.set_quality(.eco);
    _ = run.bend(80);
    for ([_]quality.QualityTier{ .high, .eco, .ultra, .eco }) |tier| {
        const steady_bend = run.bend(8);
        const steady = run.level;
        run.fx.set_quality(tier);
        var largest_db: f64 = 0.0;
        var changing_bend: f32 = 0.0;
        // The change takes 320 samples and begins within 16.
        for (0..4) |_| {
            changing_bend = @max(changing_bend, run.bend(8));
            largest_db = @max(largest_db, @abs(20.0 * @log10(run.level / steady)));
        }
        std.debug.print("\n[#538] distortion to {s} under 750 Hz: level changes by {d:.4} dB at most, sharpest bend {d:.5} ({d:.5} before)", .{ @tagName(tier), largest_db, changing_bend, steady_bend });
        try std.testing.expect(!run.fx.handing and run.fx.running == rate_for(.tape, tier));
        try std.testing.expect(largest_db <= 0.05);
        try std.testing.expect(changing_bend <= steady_bend * 1.1);
    }
    std.debug.print("\n", .{});
}

test "effect: a shaper that needs another rate comes in over the one before without an edge" {
    // Tube at four times the sample rate to the fuzz at eight, and back:
    // another shaper and another stage at once.
    var run = EffectRun{ .hz = 750.0 };
    run.fx.set_mode(.tube);
    run.fx.set_drive(0.5);
    run.fx.set_mix(1.0);
    run.fx.set_quality(.high);
    _ = run.bend(80);
    // The new stage runs unheard until its DC blocker has settled, and is
    // then faded in: both lie in the window, and two blocks behind them.
    const handover: usize = @intFromFloat(@ceil((DC_SETTLE_S + Distortion.SHAPER_FADE_S) * STAGE_RATE / BLOCK_SIZE));
    for ([_]DistortionMode{ .fuzz, .tube }) |mode| {
        const before = run.bend(8);
        run.fx.set_mode(mode);
        const changing = run.bend(handover + 2);
        const after = run.bend(8);
        try std.testing.expect(!run.fx.handing and run.fx.shaping == mode and run.fx.running == rate_for(mode, .high));
        try std.testing.expect(changing <= @max(before, after) * 1.1);
    }
}

test "every rate is as late as the others to a third of a sample" {
    // One rate is faded into another under a sound in 4 ms. Half way there a
    // third of a sample takes 0.7 dB from 18 kHz, and 0.2 from 10. (Dry and
    // wet of one rate are not apart at all: see the test of the stage.)
    var least: f64 = 100.0;
    var most: f64 = 0.0;
    inline for (FACTORS) |factor| {
        const late = Stage.latency(.tube, factor);
        least = @min(least, late);
        most = @max(most, late);
    }
    std.debug.print("\n[distortion] {d:.3} to {d:.3} samples late\n", .{ least, most });
    try std.testing.expect(most - least < 1.0 / 3.0);
}

test "effect: at a mix of zero the signal is not touched" {
    var fx = Distortion{};
    fx.set_drive(1.0);
    fx.set_mode(.fuzz);
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    for (&left, &right, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.37) * 0.8;
        r.* = @sin(@as(f32, @floatFromInt(i)) * 0.11) * 0.6;
    }
    const before_l = left;
    const before_r = right;
    fx.process(&left, &right, STAGE_RATE, false);
    try std.testing.expectEqualSlices(f32, &before_l, &left);
    try std.testing.expectEqualSlices(f32, &before_r, &right);
    try std.testing.expect(fx.resting);
}

test "effect: half mixed in, a quiet sound is nowhere quieter than dry or wet alone: no comb" {
    // The dry signal goes through the filters of the wet one. Were the two
    // apart by a sample, 18 kHz would be 8 dB down at a mix of a half.
    for ([_]quality.QualityTier{ .eco, .high, .ultra }) |tier| for ([_]DistortionMode{ .tube, .fold, .rectify, .clip }) |mode| {
        for ([_]f64{ 30.0, 300.0, 3_000.0, 9_000.0, 12_000.0, 15_000.0, 18_000.0 }) |hz| {
            var db: [3]f64 = undefined;
            for ([_]f32{ 0.001, 0.5, 1.0 }, &db) |mix, *level| {
                var fx = Distortion{};
                fx.set_mode(mode);
                fx.set_quality(tier);
                fx.set_drive(0.05);
                fx.set_mix(mix);
                fx.set_tone(1.0);
                // The sine and cosine of the tone in what came out: the
                // rectifier makes harmonics of any sound.
                var sine: f64 = 0.0;
                var cosine: f64 = 0.0;
                for (0..300) |block| {
                    var left: [BLOCK_SIZE]f32 = undefined;
                    var right: [BLOCK_SIZE]f32 = undefined;
                    for (&left, &right, 0..) |*l, *r, i| {
                        l.* = @floatCast(0.01 * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / STAGE_RATE));
                        r.* = l.*;
                    }
                    fx.process(&left, &right, STAGE_RATE, false);
                    // 25600 samples hold whole cycles of every one of them.
                    if (block >= 100) for (left, 0..) |v, i| {
                        const angle = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / STAGE_RATE;
                        sine += v * @sin(angle);
                        cosine += v * @cos(angle);
                    };
                }
                level.* = 10.0 * @log10((sine * sine + cosine * cosine) / (0.005 * 25_600.0 * 0.005 * 25_600.0) + 1e-30);
            }
            // Of the rectifier a tone has nothing but the dry half left.
            const least = if (mode == .rectify) db[0] - 20.0 * @log10(2.0) else @min(db[0], db[2]);
            std.testing.expect(db[1] > least - 0.1) catch |err| {
                std.debug.print("\n{s} in {s}, {d} Hz: {d:.2} dB dry, {d:.2} dB half, {d:.2} dB wet\n", .{ @tagName(mode), @tagName(tier), hz, db[0], db[1], db[2] });
                return err;
            };
        }
    };
}

test "effect: on under a sound and off again without an edge, and then it rests" {
    // The effect is a few samples late. Put into the signal from one sample
    // to the next, a tone of 880 Hz at 0.4 would jump by 0.2, forty times
    // its sharpest bend.
    var run = EffectRun{};
    run.fx.set_mode(.tape);
    run.fx.set_drive(0.4);
    _ = run.bend(10); // the tone itself begins with an edge
    const plain = run.bend(50);
    run.fx.set_mix(0.6);
    const coming = run.bend(60);
    try std.testing.expect(!run.fx.resting);
    const with = run.bend(50);
    run.fx.set_mix(0.0);
    const going = run.bend(60);
    // 60 blocks are 160 ms: the glides arrive within 67.
    try std.testing.expect(run.fx.resting);
    const after = run.bend(50);
    std.debug.print("\n[WP-045] effect in and out under an 880 Hz tone: sharpest bend {d:.5} coming, {d:.5} going; {d:.5} plain, {d:.5} with the effect\n", .{ coming, going, plain, with });
    try std.testing.expect(coming <= @max(plain, with) * 1.1);
    try std.testing.expect(going <= @max(plain, with) * 1.1);
    try std.testing.expectApproxEqAbs(plain, after, 1.0e-6);
}

test "effect: drive and tone turned under a sound leave no steps" {
    // A low tone: shaped hard it still has no sharp bend of its own, so a
    // step shows. Read once a block and used as it came, the drive alone
    // made a step of up to 0.3 here.
    var run = EffectRun{ .hz = 110.0 };
    run.fx.set_mode(.tape);
    run.fx.set_drive(0.2);
    run.fx.set_tone(0.2);
    run.fx.set_mix(1.0);
    _ = run.bend(100);
    const low = run.bend(50);
    run.fx.set_drive(0.9);
    run.fx.set_tone(0.9);
    const moving = run.bend(60);
    const high = run.bend(50);
    run.fx.set_drive(0.1);
    run.fx.set_tone(0.4);
    const back = run.bend(60);
    std.debug.print("\n[WP-045] drive and tone jumping under a 110 Hz tone: sharpest bend {d:.5} and {d:.5} while they move; {d:.5} before, {d:.5} after\n", .{ moving, back, low, high });
    try std.testing.expect(moving <= @max(low, high) * 1.5);
    try std.testing.expect(back <= @max(low, high) * 1.5);
    try std.testing.expect(@max(low, high) < 0.02);
}

test "effect: another shaper under a sound comes without an edge" {
    var run = EffectRun{};
    run.fx.set_mode(.tape);
    run.fx.set_drive(0.5);
    run.fx.set_tone(0.3);
    run.fx.set_mix(1.0);
    _ = run.bend(100);
    const tape = run.bend(50);
    run.fx.set_mode(.tube);
    const swapping = run.bend(60);
    try std.testing.expectEqual(DistortionMode.tube, run.fx.shaping);
    const tube = run.bend(50);
    std.debug.print("\n[WP-045] tape to tube under an 880 Hz tone: sharpest bend {d:.5} while they change; {d:.5} tape, {d:.5} tube\n", .{ swapping, tape, tube });
    try std.testing.expect(swapping <= @max(tape, tube) * 1.1);
}

test "effect: another tier, and a shaper that needs another rate, come without an edge" {
    var run = EffectRun{};
    run.fx.set_mode(.tape);
    run.fx.set_drive(0.5);
    run.fx.set_mix(0.7);
    _ = run.bend(100);
    const eco = run.bend(50);
    try std.testing.expectEqual(Oversampling.twice, run.fx.running);
    run.fx.set_quality(.ultra);
    const changing = run.bend(80);
    try std.testing.expectEqual(Oversampling.four_times, run.fx.running);
    try std.testing.expect(run.fx.through.is_at(1.0));
    const ultra = run.bend(50);
    try std.testing.expect(changing <= @max(eco, ultra) * 1.1);
    // The fuzz needs sixteen times in this tier: shaper and rate change at once.
    run.fx.set_mode(.fuzz);
    const both = run.bend(80);
    try std.testing.expectEqual(Oversampling.sixteen_times, run.fx.running);
    try std.testing.expectEqual(DistortionMode.fuzz, run.fx.shaping);
    const fuzz = run.bend(50);
    try std.testing.expect(both <= @max(ultra, fuzz) * 1.1);
}

test "effect: set while nothing sounds, the first note has it from its first sample" {
    var early = Distortion{};
    var late = Distortion{};
    for ([_]*Distortion{ &early, &late }) |fx| {
        fx.set_mode(.diode);
        fx.set_drive(0.6);
        fx.set_mix(0.8);
    }
    var silence_l = [_]f32{0.0} ** BLOCK_SIZE;
    var silence_r = [_]f32{0.0} ** BLOCK_SIZE;
    // `early` has been on for a second of silence, `late` wakes with the
    // note. Both give the same note.
    for (0..375) |_| early.process(&silence_l, &silence_r, STAGE_RATE, true);
    for (0..8) |block| {
        var a_l: [BLOCK_SIZE]f32 = undefined;
        var a_r: [BLOCK_SIZE]f32 = undefined;
        for (&a_l, &a_r, 0..) |*l, *r, i| {
            const t: f32 = @floatFromInt(block * BLOCK_SIZE + i);
            l.* = @sin(t * 0.09) * 0.5;
            r.* = @sin(t * 0.05) * 0.3;
        }
        var b_l = a_l;
        var b_r = a_r;
        early.process(&a_l, &a_r, STAGE_RATE, block == 0);
        late.process(&b_l, &b_r, STAGE_RATE, block == 0);
        try std.testing.expectEqualSlices(f32, &a_l, &b_l);
        try std.testing.expectEqualSlices(f32, &a_r, &b_r);
    }
}

test "effect: the same sound whatever the length of the blocks" {
    var whole = Distortion{};
    var pieces = Distortion{};
    for ([_]*Distortion{ &whole, &pieces }) |fx| {
        fx.set_mode(.tube);
        fx.set_drive(0.7);
        fx.set_mix(0.5);
    }
    var a_l: [1024]f32 = undefined;
    var a_r: [1024]f32 = undefined;
    for (&a_l, &a_r, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.07) * 0.5;
        r.* = @sin(@as(f32, @floatFromInt(i)) * 0.03) * 0.4;
    }
    var b_l = a_l;
    var b_r = a_r;
    whole.process(&a_l, &a_r, STAGE_RATE, false);
    var done: usize = 0;
    for ([_]usize{ 1, 127, 64, 3, 500, 13, 316 }) |count| {
        pieces.process(b_l[done..][0..count], b_r[done..][0..count], STAGE_RATE, false);
        done += count;
    }
    try std.testing.expectEqual(a_l.len, done);
    try std.testing.expectEqualSlices(f32, &a_l, &b_l);
    try std.testing.expectEqualSlices(f32, &a_r, &b_r);
}

test "effect: the constant part an uneven shaper adds is taken out" {
    // The tube shapes the two halves of a wave differently. 600 samples
    // are eleven periods of 880 Hz: their mean is free of the tone and of
    // every harmonic.
    var run = EffectRun{};
    run.fx.set_mode(.tube);
    run.fx.set_drive(0.5);
    run.fx.set_mix(1.0);
    _ = run.bend(400);
    var sum: f64 = 0.0;
    var left: [600]f32 = undefined;
    var right: [600]f32 = undefined;
    for (&left, &right) |*l, *r| {
        const value = 0.4 * @sin(2.0 * std.math.pi * 880.0 * @as(f64, @floatFromInt(run.position)) / STAGE_RATE);
        l.* = @floatCast(value);
        r.* = @floatCast(value);
        run.position += 1;
    }
    run.fx.process(&left, &right, STAGE_RATE, false);
    for (left) |value| sum += value;
    try std.testing.expect(@abs(sum / 600.0) < 1.0e-4);
}

test "effect: nothing but numbers out, whatever goes in and whatever is set" {
    @setEvalBranchQuota(100_000);
    const extremes = [_]f32{ 0.0, 1.0e-30, 1.0, -1.0, 1.0e6, -1.0e30, std.math.floatMax(f32) };
    inline for ([_]DistortionMode{ .tube, .tape, .fuzz, .fold, .bitcrush, .rectify, .diode, .clip }) |mode| {
        var fx = Distortion{};
        fx.set_mode(mode);
        fx.set_drive(std.math.nan(f32));
        fx.set_tone(std.math.nan(f32));
        fx.set_mix(std.math.nan(f32));
        fx.set_drive(1.0);
        fx.set_mix(1.0);
        for (extremes) |sample| {
            var left = [_]f32{sample} ** BLOCK_SIZE;
            var right = [_]f32{-sample} ** BLOCK_SIZE;
            left[5] = -sample;
            fx.process(&left, &right, STAGE_RATE, false);
            for (left, right) |l, r| {
                try std.testing.expect(std.math.isFinite(l));
                try std.testing.expect(std.math.isFinite(r));
            }
        }
    }
}

test "effect: what is no number is gone with the sample it came in, also while one rate takes over from another" {
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        for ([_]bool{ false, true }) |handing| {
            var fx = [_]Distortion{ .{}, .{} };
            var level: f64 = 0.0;
            for (0..40) |block| {
                var left: [2][BLOCK_SIZE]f32 = undefined;
                for (&left[0], 0..) |*v, i| {
                    const t = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / STAGE_RATE;
                    v.* = @floatCast(0.5 * @sin(std.math.tau * @mod(440.0 * t, 1.0)));
                }
                // The other one gets silence for the same sample.
                if (block == 20) left[0][5] = 0.0;
                left[1] = left[0];
                if (block == 20) left[1][5] = bad;
                var right = left;
                for (&fx, &left, &right) |*one, *l, *r| {
                    one.set_mode(.tube);
                    one.set_drive(0.5);
                    one.set_mix(1.0);
                    one.set_quality(if (handing and block >= 19) .ultra else .eco);
                    if (handing) one.set_mode(if (block >= 19) .rectify else .tube);
                    one.process(l, r, STAGE_RATE, false);
                }
                for (left[0], left[1], right[0], right[1]) |a, b, c, d| {
                    try std.testing.expectEqual(a, b);
                    try std.testing.expectEqual(c, d);
                    if (block > 21) level = @max(level, @abs(a));
                }
            }
            try std.testing.expect(level > 0.1);
        }
    }
}

fn bench_effect(comptime mode: DistortionMode, comptime tier: quality.QualityTier, budget_ns: u64) !void {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const factor = comptime rate_for(mode, tier);
    var fx = Distortion{};
    fx.set_mode(mode);
    fx.set_quality(tier);
    fx.set_drive(0.7);
    fx.set_mix(0.8);
    var source_l: [BLOCK_SIZE]f32 = undefined;
    var source_r: [BLOCK_SIZE]f32 = undefined;
    for (&source_l, &source_r, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.31) * 0.4;
        r.* = @sin(@as(f32, @floatFromInt(i)) * 0.23) * 0.3;
    }
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    const rounds: u64 = if (strict) 20_000 else 20;
    var sink: f32 = 0.0;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        left = source_l;
        right = source_r;
        std.mem.doNotOptimizeAway(&left);
        fx.process(&left, &right, STAGE_RATE, false);
        sink += left[17] + right[101];
    }
    const ns = timer.read() / rounds;
    std.mem.doNotOptimizeAway(&sink);
    const budget: u64 = if (strict) budget_ns else 5_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-045] distortion effect, {s} in {s} ({s}): {}ns/block (budget: {}ns) {s}\n", .{ @tagName(mode), @tagName(tier), @tagName(factor), ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// The whole effect in the costliest cases of each tier: the tube and the
// diode call the exponential, the rectifier runs at eight and sixteen
// times. Budgets:
// twice what the appliance needs on a quiet host (one core, three runs:
// 21 to 27 us, 9 to 12 us, 17 to 22 us, 15 to 18 us, 44 to 52 us). The
// last is 2 % of a block of 128 samples at 48 kHz, and the most the effect
// costs.
test "benchmark: distortion effect, diode, eco" {
    try bench_effect(.diode, .eco, 54_000);
}

test "benchmark: distortion effect, tube, eco" {
    try bench_effect(.tube, .eco, 24_000);
}

test "benchmark: distortion effect, tape, high" {
    try bench_effect(.tape, .high, 45_000);
}

test "benchmark: distortion effect, rectify, eco" {
    try bench_effect(.rectify, .eco, 37_000);
}

test "benchmark: distortion effect, diode, ultra" {
    try bench_effect(.diode, .ultra, 104_000);
}

// The fuzz takes a sine and a cosine of every sample at sixteen times; no
// more than the diode.
test "benchmark: distortion effect, fuzz, ultra" {
    try bench_effect(.fuzz, .ultra, 104_000);
}

// The rectifier at sixteen times: 25 to 26 us on the appliance.
test "benchmark: distortion effect, rectify, high" {
    try bench_effect(.rectify, .high, 52_000);
}

/// The energy further than 400 Hz from `f0` and from each of its harmonics
/// (all of it under f0 / 2), from 20 Hz to 20 kHz, against all of it in that
/// range, in dB, under a Nuttall window: the measure of the suite
/// (`fx_mix.between_harmonics_db`). `x.len` is a power of two.
fn between_harmonics_db(alloc: std.mem.Allocator, x: []const f32, f0: f64, rate: f64) !f64 {
    const n = x.len;
    const re = try alloc.alloc(f64, n);
    defer alloc.free(re);
    const im = try alloc.alloc(f64, n);
    defer alloc.free(im);
    for (x, 0..) |v, i| {
        const turn = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        re[i] = v * (0.355768 - 0.487396 * @cos(turn) + 0.144232 * @cos(2.0 * turn) - 0.012604 * @cos(3.0 * turn));
        im[i] = 0.0;
    }
    spectrum_mod.transform(re, im);
    var away: f64 = 0.0;
    var all: f64 = 0.0;
    for (0..n / 2 + 1) |k| {
        const f = @as(f64, @floatFromInt(k)) * rate / @as(f64, @floatFromInt(n));
        if (f <= 20.0 or f > 20_000.0) continue;
        const p = re[k] * re[k] + im[k] * im[k];
        all += p;
        const nearest = @round(f / f0) * f0;
        if (@abs(f - nearest) > 400.0 or nearest < 0.5 * f0) away += p;
    }
    return 10.0 * std.math.log10(away / (all + 1e-30) + 1e-30);
}

test "effect: another shaper under a held tone at drive 0.5 brings no more between the harmonics than a held shaper (fx_distortion Shaper-Switch)" {
    // Put in place with the wet signal taken out for a moment, the sound
    // went dry and back, and the DC blocker started again on another
    // constant part: -42.6 dB between the harmonics where a held shaper
    // has -133.7 (the suite fx_distortion). As the suite plays it: B5, tape,
    // then tube, diode and tape again a second apart; judged over 2.7 s
    // that hold the three changes, against the worst of the three held.
    const rate: f64 = 48000.0;
    const f0: f64 = 987.77;
    const total: usize = 4 * 48000;
    const from: usize = 24000;
    const len: usize = 131072;
    const alloc = std.testing.allocator;
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    const Case = struct { first: DistortionMode, switching: bool };
    var steady: f64 = -400.0;
    var moved: f64 = 0.0;
    for ([_]Case{ .{ .first = .tape, .switching = false }, .{ .first = .tube, .switching = false }, .{ .first = .diode, .switching = false }, .{ .first = .tape, .switching = true } }) |c| {
        var d = Distortion{};
        d.set_drive(0.5);
        d.set_mix(1.0);
        d.set_tone(1.0);
        d.set_mode(c.first);
        var at: usize = 0;
        while (at < total) : (at += 128) {
            if (c.switching) {
                if (at == 48000) d.set_mode(.tube);
                if (at == 96000) d.set_mode(.diode);
                if (at == 144000) d.set_mode(.tape);
            }
            var l: [128]f32 = undefined;
            var r: [128]f32 = undefined;
            for (&l, &r, 0..) |*a, *b, i| {
                const t: f64 = @as(f64, @floatFromInt(at + i)) / rate;
                a.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * f0 * t));
                b.* = a.*;
            }
            d.process(&l, &r, @floatCast(rate), false);
            @memcpy(out[at..][0..128], &l);
        }
        const between = try between_harmonics_db(alloc, out[from..][0..len], f0, rate);
        if (c.switching) moved = between else steady = @max(steady, between);
    }
    std.debug.print("\n[fx_distortion] shaper switch under 987.77 Hz at drive 0.5: between the harmonics {d:.1} dB, held {d:.1} dB at worst\n", .{ moved, steady });
    // The suite's 10: no more than 3 dB over the held, or under -70 dB.
    try std.testing.expect(moved <= @max(steady + 3.0, -70.0));
}
