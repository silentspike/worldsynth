const std = @import("std");
const fast_math = @import("../utilities/fast_math.zig");
const halfband = @import("../utilities/halfband.zig");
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

pub const BLOCK_SIZE: u32 = 128;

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
//    delay of 4 to 5 samples there and back instead of 23;
//  - runs the shaper there as the mean of the shaper between two samples,
//    which is exact: (F(u) - F(u_before)) / (u - u_before) with F the
//    integral of the shaper. (A straight line between two samples is what
//    the signal is taken for anyway; its mean under the shaper has the
//    harmonics of the shaper rolled off, where a value of the shaper has
//    them in full.) Known as antiderivative antialiasing;
//  - gives back the dry signal as it comes through the same filters, so
//    that dry and wet are the same number of samples late at every
//    frequency and can be mixed at any ratio. Mixed with the dry signal as
//    it went in, the wet one would be a comb filter on it.
//
// Taking a mean between two samples rolls off the top of whatever goes
// through, shaped or not (the cosine of a quarter turn at the sample rate
// it runs at). Three taps at that rate put it back: within 0.05 dB up to
// 16 kHz at twice the sample rate, 0.01 dB up to 20 kHz at four times.
//
// The same tone of 4186 Hz then: 22 to 52 dB at twice the sample rate (the
// fold 104 dB), 44 to 85 dB at four times, 56 to 108 dB at eight; sixteen
// times is there for the rectifier, which needs it. The
// shapers differ that much, so each runs at the rate it needs for what the
// quality tier promises (`rate_for`).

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

/// Below this difference between two samples the mean of the shaper is
/// taken at the point between them: the quotient would be nothing over
/// nothing.
const SAME: f64 = 1.0e-7;

/// What a quality tier promises: of a tone of 4186 Hz at -8 dBFS with the
/// drive at 15, no more than this folds back to below 20 kHz, in dB against
/// what is heard of it. 50 dB down is hard to find under such a tone, 60 dB
/// is not found, and 75 dB is what the highest rates here give for every
/// shaper.
pub fn promise_db(tier: quality.QualityTier) f64 {
    return switch (tier) {
        .eco => -50.0,
        .high => -60.0,
        .ultra => -75.0,
    };
}

/// The rate at which a shaper keeps the promise of a tier: the lowest that
/// does. The shapers differ widely in what they need: the fold makes few
/// harmonics and keeps any promise at twice the sample rate; the rectifier
/// has a corner at every level, down to the quietest, and needs eight times
/// for the least promise and sixteen for the others. (The test "every
/// shaper keeps the promise of every tier" measures all of it, and that no
/// rate is higher than it has to be.)
pub fn rate_for(mode: DistortionMode, tier: quality.QualityTier) Oversampling {
    return switch (mode) {
        .tube, .tape => switch (tier) {
            .eco => .twice,
            .high, .ultra => .four_times,
        },
        .diode, .clip => switch (tier) {
            .eco, .high => .four_times,
            .ultra => .eight_times,
        },
        .fuzz => switch (tier) {
            .eco => .four_times,
            .high, .ultra => .eight_times,
        },
        .fold => .twice,
        .rectify => switch (tier) {
            .eco => .eight_times,
            .high, .ultra => .sixteen_times,
        },
        // A staircase, and meant to be one: nothing to keep out.
        .bitcrush => .twice,
    };
}

/// The three taps that put back what the mean between two samples takes
/// from the top: -a, 1 + 2a, -a.
fn lift(comptime factor: Oversampling) f64 {
    return switch (factor) {
        .twice => 0.14878,
        .four_times => 0.13367,
        .eight_times => 0.12710,
        .sixteen_times => 0.12552,
    };
}

/// Whether the mode has its integral here. The bitcrusher is a staircase
/// and is meant to sound like one.
fn has_integral(comptime mode: DistortionMode) bool {
    return mode != .bitcrush;
}

/// The shapers in double precision with exact exponentials and sines: the
/// integrals below have to be theirs. One channel at a time, with branches:
/// an exponential is a call either way, and a branch saves the one that is
/// not needed.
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

/// The integral of `shape` from 0 to `v`. (Only differences are taken; that
/// it is nothing at 0 lets a stage that held nothing start from nothing.)
fn integral(comptime mode: DistortionMode, v: f64) f64 {
    const pi = std.math.pi;
    const a = @abs(v);
    return switch (mode) {
        .tube => blk: {
            // v >= 0: 1 - e^-v.
            if (v >= 0.0) break :blk v + @exp(-v) - 1.0;
            // -3 <= v < 0: v (27 + v²)/(27 + 9 v²), which is v times
            // 1/9 + 24/(27 + 9 v²).
            if (v >= -3.0) break :blk v * v / 18.0 + (4.0 / 3.0) * @log((27.0 + 9.0 * v * v) / 27.0);
            // Below -3 the shaper is -1.
            break :blk 0.5 + (4.0 / 3.0) * @log(4.0) - (v + 3.0);
        },
        .tape => a - @log(1.0 + a),
        .fuzz => blk: {
            // Within ±1: v + 0.3 sin(pi v).
            if (a <= 1.0) break :blk 0.5 * a * a + (0.3 / pi) * (1.0 - @cos(pi * a));
            // Beyond: 1 + 0.3 sin(pi v) where the sine is below zero, 1
            // where it is above (and the same mirrored): the sine counts in
            // every second unit only.
            const turns = @floor(a * 0.5);
            const rest = a - 2.0 * turns;
            const below = if (rest > 1.0) -(1.0 + @cos(pi * rest)) / pi else 0.0;
            break :blk 0.5 + 0.6 / pi + (a - 1.0) + 0.3 * (below - (2.0 / pi) * turns);
        },
        .fold => 1.0 - @cos(v),
        .bitcrush => unreachable,
        .rectify => if (a <= 1.0) 0.5 * v * a else if (v > 0.0) v - 0.5 else v + 0.5,
        .diode => if (v >= 0.0)
            0.85 * (v + (@exp(-2.5 * v) - 1.0) / 2.5)
        else
            -0.7 * (v - (@exp(1.8 * v) - 1.0) / 1.8),
        .clip => if (a <= 1.0) 0.5 * v * v else a - 0.5,
    };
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

    up_first: First = .{},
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
    /// At the rate the shaper runs at: the sample before, as it went in,
    /// with the drive on it, and its integral.
    before: V2 = splat(0.0),
    driven_before: V2 = splat(0.0),
    integral_before: V2 = splat(0.0),
    /// The two samples before of dry and wet, for the three taps.
    dry_taps: [2]V2 = .{ splat(0.0), splat(0.0) },
    wet_taps: [2]V2 = .{ splat(0.0), splat(0.0) },
    /// What the stage gave a sample ago, where it holds its output back by
    /// one (see `held_back`).
    kept: DryWet = .{ .dry = splat(0.0), .wet = splat(0.0) },

    pub fn reset(self: *Self) void {
        self.* = .{};
    }

    inline fn limit(v: V2) V2 {
        return @min(splat(INPUT_LIMIT), @max(splat(-INPUT_LIMIT), v));
    }

    /// One sample at the rate the shaper runs at.
    inline fn shaped(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, sample: V2, drive: f64) DryWet {
        if (!has_integral(mode)) return .{ .dry = sample, .wet = splat(CEILING) * crush(sample / splat(CEILING), drive) };

        const driven = limit(sample * splat(drive / CEILING));
        var found: V2 = undefined;
        var wet: V2 = undefined;
        inline for (0..2) |lane| {
            const moved = driven[lane] - self.driven_before[lane];
            found[lane] = integral(mode, driven[lane]);
            wet[lane] = CEILING * if (@abs(moved) > SAME)
                (found[lane] - self.integral_before[lane]) / moved
            else
                shape(mode, 0.5 * (driven[lane] + self.driven_before[lane]));
        }
        // What taking the mean does to a sound it leaves alone.
        const dry = (sample + self.before) * splat(0.5);
        self.before = sample;
        self.driven_before = driven;
        self.integral_before = found;

        // The three taps, on both alike.
        const a = splat(lift(factor));
        const centre = splat(1.0 + 2.0 * lift(factor));
        const out = DryWet{
            .dry = centre * self.dry_taps[0] - a * (dry + self.dry_taps[1]),
            .wet = centre * self.wet_taps[0] - a * (wet + self.wet_taps[1]),
        };
        // One after the other: written as one tuple, the second entry would
        // be read after the first was overwritten.
        self.dry_taps[1] = self.dry_taps[0];
        self.dry_taps[0] = dry;
        self.wet_taps[1] = self.wet_taps[0];
        self.wet_taps[0] = wet;
        return out;
    }

    /// One sample at the rate of `level` doublings: up once more, both
    /// halves on, and down again; at the top, the shaper.
    inline fn descend(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, comptime level: comptime_int, sample: V2, drive: f64) DryWet {
        if (level == doublings(factor)) return self.shaped(mode, factor, sample, drive);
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
        const pair = up.up(sample);
        const a = self.descend(mode, factor, level + 1, pair[0], drive);
        const b = self.descend(mode, factor, level + 1, pair[1], drive);
        return .{ .dry = dry_down.down(a.dry, b.dry), .wet = wet_down.down(a.wet, b.wet) };
    }

    /// Twice the sample rate is 4.4 samples late, the higher rates 5.4 to
    /// 5.7. It holds its output back by one sample: all rates are then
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
        // and 1.613 samples of its higher rate each way. At the top: half a
        // sample for the mean, one for the three taps.
        const each_way = [_]f64{ 3.676, 2.708, 1.596, 1.613 };
        var samples: f64 = if (has_integral(mode)) 1.5 / @as(f64, @floatFromInt(@intFromEnum(factor))) else 0.0;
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
const Moving = glide_mod.Line(CONTROL_PERIOD);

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

    fn run(self: *Self, comptime mode: DistortionMode, comptime factor: Oversampling, left: []f32, right: []f32, sample_rate: f64) void {
        const dc_turn = 2.0 * std.math.pi / sample_rate;
        const dc_fall = @exp(@log(DC_HZ / DC_START_HZ) / (DC_SETTLE_S * sample_rate));
        for (left, right) |*l, *r| {
            const x = V2{ l.*, r.* };
            const out = self.stage.process(mode, factor, x, self.gain.advance());
            // DC blocker: y = x - x_before + keep * y_before.
            if (self.dc_hz > DC_HZ) self.dc_hz = @max(DC_HZ, self.dc_hz * dc_fall);
            const blocked = out.wet - self.dc_in + splat(1.0 - dc_turn * self.dc_hz) * self.dc_out;
            self.dc_in = out.wet;
            self.dc_out = blocked;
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
        for (left, right, drives, out) |l, r, drive, *o| o.* = stage.process(mode, factor, V2{ l, r }, drive);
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
            const x = V2{ l.*, r.* };
            // Each stage through its own DC blocker, then the fade.
            if (self.dc_hz > DC_HZ) self.dc_hz = @max(DC_HZ, self.dc_hz * dc_fall);
            const old_blocked = was.wet - self.dc_in + splat(1.0 - dc_turn * self.dc_hz) * self.dc_out;
            self.dc_in = was.wet;
            self.dc_out = old_blocked;
            if (self.next_dc_hz > DC_HZ) self.next_dc_hz = @max(DC_HZ, self.next_dc_hz * dc_fall);
            const new_blocked = will.wet - self.next_dc_in + splat(1.0 - dc_turn * self.next_dc_hz) * self.next_dc_out;
            self.next_dc_in = will.wet;
            self.next_dc_out = new_blocked;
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

test "stage: each integral is the integral of its shaper" {
    // Every mode and factor is its own straight-line code.
    @setEvalBranchQuota(100_000);
    // The slope of the integral between two points close together is the
    // shaper between them, from far below to far above where the shapers
    // bend and clamp.
    const h = 1.0e-5;
    inline for (INTEGRATED) |mode| {
        var worst: f64 = 0.0;
        var v: f64 = -12.0;
        while (v <= 12.0) : (v += 0.00731) {
            const slope = (integral(mode, v + h) - integral(mode, v - h)) / (2.0 * h);
            worst = @max(worst, @abs(slope - shape(mode, v)));
        }
        // A stage that held nothing starts from nothing.
        try std.testing.expectEqual(@as(f64, 0.0), integral(mode, 0.0));
        // Where a shaper has a corner its mean over 2h is off by up to
        // h times the bend; nowhere more.
        std.testing.expect(worst < 5.0e-5) catch |err| {
            std.debug.print("\n{s}: the slope of the integral is {e:.1} off the shaper\n", .{ @tagName(mode), worst });
            return err;
        };
    }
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

/// Number of samples the folding is measured on, and the line the tone is
/// put on: 5715 * 48000 / 65536 is 4185.8 Hz, the highest C of a piano.
/// With the tone on a line every harmonic is on one too and leaks into no
/// other; what folded back lies on other lines.
const FOLD_SAMPLES: usize = 1 << 16;
const FOLD_LINE: usize = 5715;

/// Energy up to 20 kHz on no harmonic of the tone, against all energy up to
/// 20 kHz, in dB. The constant part is not counted (the effect takes it
/// out), nor what lies above 20 kHz: the first half-band filter lets what
/// is just above half the sample rate fold to just below it, by design,
/// and nobody hears it there.
fn folded_db(re: []f64, im: []f64) f64 {
    @memset(im, 0.0);
    spectrum_mod.transform(re, im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(FOLD_SAMPLES)) / STAGE_RATE);
    var all: f64 = 0.0;
    var off: f64 = 0.0;
    for (1..top + 1) |line| {
        const power = re[line] * re[line] + im[line] * im[line];
        all += power;
        if (line % FOLD_LINE != 0) off += power;
    }
    return 10.0 * @log10(off / all + 1e-30);
}

test "every shaper keeps the promise of every tier" {
    // The highest C of a piano at -8 dBFS with the drive at 15, through
    // each shaper at each rate. `before_db` is what the engine did before
    // (one point between two samples, two values of the shaper, their
    // mean), from a model of it that agrees with the engine to 0.3 dB.
    @setEvalBranchQuota(100_000);
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, FOLD_SAMPLES);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, FOLD_SAMPLES);
    defer allocator.free(im);
    const lead = 4800; // the filters have long settled
    const Collect = struct {
        into: []f64,
        fn each(self: *@This(), n: usize, _: f64, out: DryWet) void {
            if (n >= lead) self.into[n - lead] = out.wet[0];
        }
    };
    const before_db = [INTEGRATED.len]f64{ -27.2, -28.7, -18.4, -16.0, -6.4, -23.1, -23.4 };
    const hz = @as(f64, @floatFromInt(FOLD_LINE)) * STAGE_RATE / @as(f64, @floatFromInt(FOLD_SAMPLES));
    const drive = @exp(3.0 * 0.9);
    // All of it measured and printed first, then held against the promises.
    var found: [INTEGRATED.len][FACTORS.len]f64 = undefined;
    inline for (INTEGRATED, before_db, 0..) |mode, before, shaper| {
        inline for (FACTORS, 0..) |factor, index| {
            var collect = Collect{ .into = re };
            stage_run(mode, factor, hz, 0.39, drive, lead + FOLD_SAMPLES, &collect);
            found[shaper][index] = folded_db(re, im);
        }
        std.debug.print("\n[WP-045] {s} at 4186 Hz, drive x15, folded back below 20 kHz: {d:.1} dB at twice the rate, {d:.1} dB at four times, {d:.1} dB at eight, {d:.1} dB at sixteen ({d:.1} dB before)\n", .{ @tagName(mode), found[shaper][0], found[shaper][1], found[shaper][2], found[shaper][3], before });
    }
    var kept = true;
    inline for (INTEGRATED, before_db, 0..) |mode, before, shaper| {
        // Even the lowest rate is far better than what was.
        try std.testing.expect(found[shaper][0] < before - 10.0);
        inline for ([_]quality.QualityTier{ .eco, .high, .ultra }) |tier| {
            const level = comptime doublings(rate_for(mode, tier));
            const at = found[shaper][level - 1];
            const promised = promise_db(tier);
            if (at >= promised) {
                std.debug.print("{s} in {s}: {d:.1} dB, promised {d:.1} dB\n", .{ @tagName(mode), @tagName(tier), at, promised });
                kept = false;
            }
            // And not at a higher rate than it needs: the rate below would
            // break the promise.
            if (level > 1 and found[shaper][level - 2] < promised) {
                std.debug.print("{s} in {s}: the rate below would do ({d:.1} dB, promised {d:.1} dB)\n", .{ @tagName(mode), @tagName(tier), found[shaper][level - 2], promised });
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
    // 750 Hz through the tube, fully wet: 64 samples a period, so eight
    // blocks hold sixteen periods and their level does not depend on where
    // they begin. Eco shapes at twice the sample rate, High at four times.
    // The path went out and came back for another rate: for those
    // milliseconds the sound was the dry one, and the level of a held note
    // changed by 1.5 dB (quality suite of the rig, 4-TierUnderNote).
    var run = EffectRun{ .hz = 750.0 };
    run.fx.set_mode(.tube);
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
        try std.testing.expect(!run.fx.handing and run.fx.running == rate_for(.tube, tier));
        try std.testing.expect(largest_db <= 0.05);
        try std.testing.expect(changing_bend <= steady_bend * 1.1);
    }
    std.debug.print("\n", .{});
}

test "effect: a shaper that needs another rate comes in over the one before without an edge" {
    // Tube at four times the sample rate to the fold at twice, and back:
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
    for ([_]DistortionMode{ .fold, .tube }) |mode| {
        const before = run.bend(8);
        run.fx.set_mode(mode);
        const changing = run.bend(handover + 2);
        const after = run.bend(8);
        try std.testing.expect(!run.fx.handing and run.fx.shaping == mode and run.fx.running == rate_for(mode, .high));
        try std.testing.expect(changing <= @max(before, after) * 1.1);
    }
}

test "every rate is as late as the others to a third of a sample" {
    inline for (FACTORS) |factor| {
        const late = Stage.latency(.tube, factor);
        try std.testing.expect(late > 5.3 and late < 5.8);
    }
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
    const twice = run.bend(50);
    try std.testing.expectEqual(Oversampling.twice, run.fx.running);
    run.fx.set_quality(.ultra);
    const changing = run.bend(80);
    try std.testing.expectEqual(Oversampling.four_times, run.fx.running);
    try std.testing.expect(run.fx.through.is_at(1.0));
    const four = run.bend(50);
    try std.testing.expect(changing <= @max(twice, four) * 1.1);
    // The diode needs eight times in this tier: shaper and rate change at once.
    run.fx.set_mode(.diode);
    const both = run.bend(80);
    try std.testing.expectEqual(Oversampling.eight_times, run.fx.running);
    try std.testing.expectEqual(DistortionMode.diode, run.fx.shaping);
    const diode = run.bend(50);
    try std.testing.expect(both <= @max(four, diode) * 1.1);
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
