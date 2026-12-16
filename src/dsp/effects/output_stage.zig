const std = @import("std");
const builtin = @import("builtin");
const denormals = @import("../denormals.zig");
const halfband = @import("../utilities/halfband.zig");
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
//  1. A soft knee four times above the sample rate: linear up to 0.90,
//     then a tanh towards 0.97. It runs as the mean of the curve between two
//     samples, from its integral, as the distortion does (effects/
//     distortion.zig has the reasons). A low tone is saturated by it and
//     that is all that happens to it.
//  2. A limiter for what is still above 0.985 after that: it follows the
//     peaks (of the wave, between the samples as well: see PEAK_TAPS),
//     holds what it found for 20 ms and lets go slowly, and turns
//     the level down by what is over. Held that long, its gain stands still
//     under any tone from 50 Hz up; a gain that moved with every period
//     would be a shaper again.
//
// Behind both there is still a hard bound at 1, for the first milliseconds
// of something that comes on faster than the stage does. Once the stage is
// in, it is not reached (`clamped` counts the samples it touched).
//
// The stage takes 13.4 samples (5.4 the curve with its filters, 8 the
// limiter's look at the wave), and nothing may be changed while nothing is
// over. So the signal always leaves 32 samples after it came, through a
// line; while no sample passes the knee that is all that happens to it,
// bit for bit. When one does, the stage has those 32 samples to wake: its
// filters settle on what it has kept of the signal, it is fed what is 19
// samples old, and after 12 samples it comes in over the next 20 over the
// signal from the line, which is at the same place in time. Half a second
// after the last such sample it goes out the same way and rests.
//
// It used to fade in over the signal as it came, which is 5.4 samples
// ahead of what the stage gives: half way through the fade the two cancel
// at 4.4 kHz. Going out, a tone of 4435 Hz dipped by 38 dB for some
// milliseconds, one of 2093 Hz by 2.7 dB (measured with the output-stage
// suite of the rig, 2026-11-25); the sound jumped in time by those 5.4
// samples whenever the stage came or went; and a sound that rose faster
// than the fade met the hard bound at 1 for the first milliseconds.
//
// With all of it, the same tone 6 dB over: 90 dB instead of 30, and no
// sample above 0.985.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;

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
/// How long the stage stays in after the last sample above the knee.
const STAY_S: f64 = 0.5;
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
/// samples at the limit, peaked 0.13 dB over it: at full scale, measured
/// with the output-stage suite of the rig, 2026-11-26), for the first
/// crests of a sound, or for a tone locked to the sample rate (at a
/// quarter of it, 45 degrees off, the wave is 3 dB over its samples); and
/// what is over full scale between the samples a converter clips. So the
/// limiter looks at the wave at the three quarters between two samples as
/// well: a sinc under a
/// Kaiser window, this many samples for each point, flat up to 19.5 kHz at
/// 48 kHz with what it lets through of the images 50 dB down (0.03 dB of a
/// peak). It needs half of them ahead of the sample it bounds, and the
/// stage's own output waits that long for it.
///
/// What it does not see: the stage wakes on a sample over the knee. A
/// tone locked to the sample rate so that every sample misses its crests
/// (a quarter of the rate, 45 degrees off) can peak over full scale and
/// never wake it.
const PEAK_TAPS: u32 = 16;
const PEAK_AHEAD: u32 = PEAK_TAPS / 2;
const PEAK_KAISER_BETA: f64 = 4.5;
const PeakTaps = @Vector(PEAK_TAPS, f32);

/// The modified Bessel function of the first kind, order 0 (for the window).
fn bessel_i0(x: f64) f64 {
    var term: f64 = 1.0;
    var sum: f64 = 1.0;
    var k: f64 = 1.0;
    while (k < 40.0) : (k += 1.0) {
        term *= (0.5 * x / k) * (0.5 * x / k);
        sum += term;
    }
    return sum;
}

/// The taps for the wave a quarter, a half and three quarters of the way
/// from one sample to the next. Tap i lies on the sample i + 1 - PEAK_AHEAD
/// after the first of the two. Each row sums to 1: a level that stands
/// still is read as it is.
const PEAK_PHASES: [3]PeakTaps = blk: {
    @setEvalBranchQuota(100_000);
    var phases: [3]PeakTaps = undefined;
    for (0..3) |phase| {
        const between = @as(f64, @floatFromInt(phase + 1)) / 4.0;
        var taps: [PEAK_TAPS]f64 = undefined;
        var sum: f64 = 0.0;
        for (0..PEAK_TAPS) |i| {
            const t = between - (@as(f64, @floatFromInt(i)) + 1.0 - @as(f64, PEAK_AHEAD));
            const along = t / @as(f64, PEAK_AHEAD);
            const window = bessel_i0(PEAK_KAISER_BETA * @sqrt(1.0 - along * along)) / bessel_i0(PEAK_KAISER_BETA);
            taps[i] = @sin(std.math.pi * t) / (std.math.pi * t) * window;
            sum += taps[i];
        }
        var row: [PEAK_TAPS]f32 = undefined;
        for (0..PEAK_TAPS) |i| row[i] = @floatCast(taps[i] / sum);
        phases[phase] = row;
    }
    break :blk phases;
};

/// The sum of `n` values, in pairs: the same in every build, and no chain
/// of additions one after the other.
fn sum_of(comptime n: comptime_int, values: @Vector(n, f32)) f32 {
    if (n == 1) return values[0];
    const half = n / 2;
    return sum_of(half, std.simd.extract(values, 0, half) + std.simd.extract(values, half, half));
}

/// The whole samples the curve (5.4 with its filters) and the limiter's
/// look ahead take of LATENCY: they are fed what is LATENCY minus this old.
const STAGE_SAMPLES: u32 = 5 + PEAK_AHEAD;
/// After waking, nothing of the stage is let out for this many samples,
/// then it comes in over RAMP samples. Together they are LATENCY: a sample
/// over the knee finds the stage in.
const WARM: u32 = 12;
const RAMP: u32 = LATENCY - WARM;
/// How much of what came in the stage keeps: LATENCY to give out, and the
/// rest for its filters to settle on when it wakes. Started empty, they
/// ring for some hundred samples near half the sample rate (the slowest of
/// their sections loses a tenth a step), and with only WARM samples behind
/// them the stage came in with that ringing: under a tone of 220 Hz a bend
/// 26 times the tone's own.
const PAST: u32 = 160;
/// The three taps that put back what the mean between two samples takes
/// from the top at four times the sample rate: -a, 1 + 2a, -a.
const LIFT: f64 = 0.13367;
/// Below this difference between two samples the mean of the curve is
/// taken at the point between them.
const SAME: f64 = 1.0e-7;

const V2 = halfband.V2;

inline fn splat(value: f64) V2 {
    return @splat(value);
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

/// The integral of `curve` from 0 to `v`.
fn integral(v: f64) f64 {
    const a = @abs(v);
    if (a <= KNEE) return 0.5 * a * a;
    const width = CEILING - KNEE;
    const over = a - KNEE;
    const u = over / width;
    // ln cosh u, written so that a large u does not overflow.
    const log_cosh = u + std.math.log1p(@exp(-2.0 * u)) - std.math.ln2;
    return 0.5 * KNEE * KNEE + KNEE * over + width * width * log_cosh;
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

pub const OutputStage = struct {
    const Self = @This();
    const First = halfband.Halfband(halfband.FIRST);
    const Second = halfband.Halfband(halfband.SECOND);

    up_first: First = .{},
    up_second: Second = .{},
    down_second: Second = .{},
    down_first: First = .{},
    /// At four times the sample rate: the sample before and its integral,
    /// and the two means before, for the three taps.
    before: V2 = splat(0.0),
    integral_before: V2 = splat(0.0),
    taps: [2]V2 = .{ splat(0.0), splat(0.0) },
    /// What the curve gave last, PEAK_TAPS samples of it, left and right:
    /// twice over, so that they lie in a row wherever the newest is.
    recent: [2][2 * PEAK_TAPS]f32 = .{ [_]f32{0.0} ** (2 * PEAK_TAPS), [_]f32{0.0} ** (2 * PEAK_TAPS) },
    recent_at: u32 = 0,
    /// The limiter: the peak it holds, for how many samples it has held it,
    /// and its gain. One for both channels: the picture between them stays.
    peak: f64 = 0.0,
    held: u32 = 0,
    gain: f64 = 1.0,
    /// How much of the stage is in the signal, and for how many samples it
    /// has been awake.
    through: f64 = 0.0,
    awake: u32 = 0,
    /// Samples since the last one above the knee.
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

    /// Up to four times the sample rate, the curve, and down again.
    inline fn saturate(self: *Self, x: V2) V2 {
        const twice = self.up_first.up(x);
        var halves: [2]V2 = undefined;
        inline for (0..2) |half| {
            const four = self.up_second.up(twice[half]);
            halves[half] = self.down_second.down(self.shaped(four[0]), self.shaped(four[1]));
        }
        return self.down_first.down(halves[0], halves[1]);
    }

    /// What the limiter runs with at a sample rate.
    const Limiter = struct {
        hold: u32,
        release: f64,
        rise: f64,

        fn at(rate: f64) Limiter {
            return .{
                // The limiter knows a peak PEAK_AHEAD samples before it
                // leaves, and holds it that much longer.
                .hold = @as(u32, @intFromFloat(HOLD_S * rate)) + PEAK_AHEAD,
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

    /// Takes what the curve gave now, and looks at the wave around the
    /// sample that is due.
    inline fn look(self: *Self, saturated: V2) Seen {
        const newest = self.recent_at;
        var seen = Seen{ .due = undefined, .level = 0.0 };
        inline for (0..2) |channel| {
            const ring = &self.recent[channel];
            const sample: f32 = @floatCast(saturated[channel]);
            ring[newest] = sample;
            ring[newest + PEAK_TAPS] = sample;
            // Oldest first; the sample that is due lies at PEAK_AHEAD - 1,
            // and the rows of PEAK_PHASES give the wave between it and the
            // next.
            const row: PeakTaps = ring[newest + 1 ..][0..PEAK_TAPS].*;
            seen.level = @max(seen.level, @abs(row[PEAK_AHEAD - 1]));
            inline for (PEAK_PHASES) |phase| seen.level = @max(seen.level, @abs(sum_of(PEAK_TAPS, row * phase)));
            seen.due[channel] = row[PEAK_AHEAD - 1];
        }
        self.recent_at = if (newest + 1 == PEAK_TAPS) 0 else newest + 1;
        return seen;
    }

    /// The limiter: takes what the curve gave now and gives what it gave
    /// PEAK_AHEAD samples ago, at the gain that bounds the wave around it.
    inline fn limit(self: *Self, saturated: V2, limiter: Limiter) V2 {
        const seen = self.look(saturated);
        if (seen.level >= self.peak) {
            self.peak = seen.level;
            self.held = 0;
        } else if (self.held < limiter.hold) {
            self.held += 1;
        } else {
            self.peak *= limiter.release;
        }
        const wanted = if (self.peak > LIMIT) LIMIT / self.peak else 1.0;
        self.gain = if (wanted < self.gain) wanted else self.gain + limiter.rise * (wanted - self.gain);
        return seen.due * splat(self.gain);
    }

    /// Waking: the curve and its filters run over what the stage has kept,
    /// up to the sample before the one they are fed next, and nothing of it
    /// is heard. The limiter does not run: the filters start on that signal
    /// out of silence and overshoot, and a limiter that took that for a peak
    /// held it for 20 ms: the stage came in 0.3 % too low, with a bend
    /// where it began to (2.2 times the tone's own under 220 Hz).
    fn settle(self: *Self) void {
        for (0..PAST - (LATENCY - STAGE_SAMPLES)) |k| {
            const i = (self.at + k) % PAST;
            _ = self.look(self.saturate(V2{ self.past[0][i], self.past[1][i] }));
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

            // In over the signal from the line, and out again.
            if (self.quiet < stay) {
                self.awake +|= 1;
                if (self.awake > WARM) self.through = @min(1.0, self.through + step);
            } else {
                self.through = @max(0.0, self.through - step);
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

    /// One sample at four times the sample rate: the mean of the curve
    /// between it and the one before, and the three taps.
    inline fn shaped(self: *Self, sample: V2) V2 {
        var found: V2 = undefined;
        var mean: V2 = undefined;
        inline for (0..2) |lane| {
            const moved = sample[lane] - self.before[lane];
            found[lane] = integral(sample[lane]);
            mean[lane] = if (@abs(moved) > SAME)
                (found[lane] - self.integral_before[lane]) / moved
            else
                curve(0.5 * (sample[lane] + self.before[lane]));
        }
        self.before = sample;
        self.integral_before = found;
        const out = splat(1.0 + 2.0 * LIFT) * self.taps[0] - splat(LIFT) * (mean + self.taps[1]);
        self.taps[1] = self.taps[0];
        self.taps[0] = mean;
        return out;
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

test "the integral is the integral of the curve, and the curve is smooth at the knee" {
    const h = 1.0e-5;
    var worst: f64 = 0.0;
    var v: f64 = -6.0;
    while (v <= 6.0) : (v += 0.00173) {
        const slope = (integral(v + h) - integral(v - h)) / (2.0 * h);
        worst = @max(worst, @abs(slope - curve(v)));
    }
    try std.testing.expect(worst < 1.0e-8);
    try std.testing.expectEqual(@as(f64, 0.0), integral(0.0));
    // Value and slope are continuous at the knee, and so is the bend: the
    // tanh sets off like a straight line.
    try std.testing.expectApproxEqAbs(KNEE, curve(KNEE + 1.0e-9), 1.0e-8);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), (curve(KNEE + 1.0e-4) - curve(KNEE)) / 1.0e-4, 1.0e-4);
    // And it never reaches the ceiling, however far it is driven.
    try std.testing.expect(curve(100.0) <= CEILING);
    try std.testing.expect(curve(-100.0) >= -CEILING);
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
fn measure(line: usize, amplitude: f64) !Measured {
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM_SAMPLES);
    defer allocator.free(im);
    @memset(im, 0.0);
    const hz = @as(f64, @floatFromInt(line)) * RATE / @as(f64, @floatFromInt(SPECTRUM_SAMPLES));
    var stage = OutputStage{};
    // A second for the fade and the limiter to settle (375 blocks), then
    // 512 blocks of 128.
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
    var collect = Collect{ .into = re, .skip = 375 * BLOCK_SIZE };
    var position: usize = 0;
    play(&stage, &position, hz, amplitude, 375, &collect);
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
    // Half a second after the last sample above the knee the stage has left
    // the signal: what comes out is what went in LATENCY samples before, to
    // the last bit.
    try std.testing.expect(stage.resting);
    try std.testing.expectEqual(@as(usize, 0), differing_after);
    try std.testing.expectEqual(@as(u64, 0), stage.clamped);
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
    // The stage is 0.4 samples behind the line (5.4 for its 5): half way
    // through the 20 samples of the ramp that is 0.09 dB at this pitch.
    try std.testing.expect(lowest > -0.1 and highest < 0.05);
}

/// The highest point of the wave through `samples`, between them as well:
/// eight points a sample from a sinc under a Blackman window 64 samples
/// long (flat to 21 kHz at 48 kHz; not the limiter's own taps).
fn wave_peak(samples: []const f32) f64 {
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

test "the taps that look between the samples read a standing level as it is and a sine at its crest" {
    for (PEAK_PHASES) |phase| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), @reduce(.Add, phase), 1.0e-6);
    }
    // A sine at a quarter of the rate, sampled 45 degrees off its crests:
    // every sample is at 0.7071, and half way between the two in the
    // middle of the row the wave is at 1. What the taps let through of the
    // images is 50 dB down: 0.3 %.
    var row: [PEAK_TAPS]f32 = undefined;
    for (&row, 0..) |*x, i| {
        const from_crest = @as(f64, @floatFromInt(i)) + 0.5 - @as(f64, PEAK_AHEAD);
        x.* = @floatCast(@cos(0.5 * std.math.pi * from_crest));
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.70710678), @abs(row[PEAK_AHEAD - 1]), 1.0e-6);
    const half_way = @abs(@reduce(.Add, @as(PeakTaps, row) * PEAK_PHASES[1]));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), half_way, 0.005);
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

fn bench_stage(name: []const u8, level: f32, budget_ns: u64) !void {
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
        stage.process(&left, &right, RATE);
        sink += left[17] + right[101];
    }
    const ns = (timer.read() / rounds) -| copies;
    std.mem.doNotOptimizeAway(&sink);
    const budget: u64 = if (strict) budget_ns else 5_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-091] output stage {s}: {}ns/block (budget: {}ns) {s}\n", .{ name, ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// Budgets: twice what the appliance needs (one core, three runs: 79 to
// 106 ns at rest, 40.4 to 42.4 us at work). At rest is what every block
// pays; at work is 1.5 % of a block of 128 samples at 48 kHz, and only
// while something is over full scale.
test "benchmark: output stage at rest, 128 samples stereo" {
    try bench_stage("at rest", 0.5, 250);
}

test "benchmark: output stage at work, 128 samples stereo" {
    try bench_stage("at work", 1.6, 85_000);
}
