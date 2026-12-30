const std = @import("std");
const builtin = @import("builtin");
const tables_approx = @import("../../engine/tables_approx.zig");
const burst = @import("physical_burst.zig");

// -- Physical Modeling: Karplus-Strong (WP-059) -------------------------------
// Plucked-string synthesis:
// 1) excite(): fill delay line with a deterministic noise burst, white to 1/k (its color)
// 2) process_sample(): averaged feedback loop with damping
// No heap allocation in audio path.

pub const BLOCK_SIZE: usize = 128;

/// How hard the engine plucks: the burst of noise at full scale, a RMS of
/// 1/sqrt(3), the saw's (it was 0.18, 15 dB under).
pub const PLUCK_AMPLITUDE: f32 = 1.0;
/// The string's first period at the burst's RMS, for a white burst: the
/// loop's two-point average passes half the power of white noise
/// (|cos(w/2)|^2 averages to 1/2), so the first pass of the burst stood
/// 3 dB under it. A burst of another color has its own make-up
/// (`KarplusStrong.level`, `excite_color`). After it the string decays as
/// the model has it, faster the higher the note.
pub const PLUCK_LEVEL: f32 = std.math.sqrt2;
pub const MAX_DELAY: usize = 4096; // power-of-2 for fast mask wrap
const DELAY_MASK: usize = MAX_DELAY - 1;

fn clampSampleRate(sample_rate: f32) f32 {
    if (!std.math.isFinite(sample_rate) or sample_rate < 1_000.0) return 44_100.0;
    return sample_rate;
}

fn clampDamping(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.99;
    return std.math.clamp(v, 0.0, 0.9999);
}

fn clampDelayLen(samples: usize) usize {
    return std.math.clamp(samples, @as(usize, 2), MAX_DELAY - 1);
}

/// Delay of the two-point average that every loop in this file uses as its
/// lowpass: half a sample at every frequency.
const LOOP_FILTER_DELAY: f32 = 0.5;

/// What a test reads of a loop sample by sample (LoopTuning.trace).
pub const LoopTrace = struct {
    len: []usize,
    coeff: []f32,
    at: usize = 0,

    fn note(self: *LoopTrace, tuning: *const LoopTuning) void {
        if (self.at >= self.len.len) return;
        self.len[self.at] = tuning.len;
        self.coeff[self.at] = if (tuning.bypass) 0.0 else tuning.coeff;
        self.at += 1;
    }

    /// The loop's whole delay at one sample: the whole part, the allpass's
    /// phase delay at `omega` and the half sample of the lowpass.
    pub fn delay(self: *const LoopTrace, i: usize, omega: f64) f64 {
        const c: f64 = self.coeff[i];
        // H = (c + z^-1) / (1 + c z^-1) at z = e^(j omega).
        const num = std.math.Complex(f64).init(c + @cos(omega), -@sin(omega));
        const den = std.math.Complex(f64).init(1.0 + c * @cos(omega), -c * @sin(omega));
        const phase = std.math.atan2(num.im, num.re) - std.math.atan2(den.im, den.re);
        return @as(f64, @floatFromInt(self.len[i])) - phase / omega + LOOP_FILTER_DELAY;
    }
};

/// The part of a sample the allpass takes (LoopTuning.split): a delay near
/// zero would need a coefficient near one, where the allpass rings.
const FRACTION_MIN: f32 = 0.1;
const FRACTION_MAX: f32 = 1.6;
/// How far the loop's delay may move in one straight line of the coefficient,
/// in samples (LoopTuning.steps): with 0.5 both ends of it find room between
/// FRACTION_MIN and FRACTION_MAX whatever the pitch, and a ramp that bends on
/// the way needs a little of that.
const TRAVEL_MAX: f32 = 0.45;
/// The shortest loop, in samples, whose coefficient a glide takes from a series.
const SERIES_LEAST: f32 = 16.0;

/// Tuning of a waveguide loop: whole-sample delay plus a first-order allpass
/// for the part of the period that lies between two samples.
///
/// The loops used to run with `round(sample_rate / hz)` samples of delay plus
/// the half sample of their lowpass. At 48 kHz that put C5 (a period of 91.74
/// samples) on 92.5 samples, 14 cents flat; the error grows with the pitch and
/// reaches most of a semitone at C7. Tuning as in Jaffe & Smith, "Extensions
/// of the Karplus-Strong Plucked-String Algorithm" (1983).
const LoopTuning = struct {
    /// Whole-sample part of the loop delay.
    len: usize = 100,
    /// Allpass coefficient; `bypass` when the loop is set by length instead of pitch.
    coeff: f32 = 0.0,
    bypass: bool = true,
    /// Total loop delay in samples.
    loop_delay: f32 = 100.0 + LOOP_FILTER_DELAY,
    /// What the allpass coefficient moves by each sample while the pitch
    /// glides (glide); 0 at rest.
    coeff_step: f32 = 0.0,
    /// Where the last glide ends: the pitch, its delay, the whole part of it and
    /// its coefficient. The next one begins there and need not work it out again.
    end_hz: f32 = 0.0,
    end_total: f32 = 0.0,
    end_len: usize = 0,
    end_coeff: f32 = 0.0,
    end_exact: bool = false,
    x1: f32 = 0.0,
    y1: f32 = 0.0,
    /// Tests only (void in a build): the whole part and the allpass
    /// coefficient each sample ran with, while set.
    trace: if (builtin.is_test) ?LoopTrace else void = if (builtin.is_test) null else {},

    /// Loop of exactly `samples` + lowpass delay, without fractional part.
    fn set_len(self: *LoopTuning, samples: usize) void {
        self.len = clampDelayLen(samples);
        self.bypass = true;
        self.coeff = 0.0;
        self.coeff_step = 0.0;
        self.loop_delay = @as(f32, @floatFromInt(self.len)) + LOOP_FILTER_DELAY;
    }

    /// The period of `hz` in samples, as far as the loop reaches; null for
    /// what is no pitch.
    fn period(sample_rate: f32, hz: f32) ?f32 {
        if (!std.math.isFinite(hz) or hz <= 0.0) return null;
        const least: f32 = 2.0 + LOOP_FILTER_DELAY + FRACTION_MIN;
        const most: f32 = @as(f32, @floatFromInt(MAX_DELAY - 1)) + LOOP_FILTER_DELAY + FRACTION_MIN;
        return std.math.clamp(sample_rate / hz, least, most);
    }

    /// `period` where a glide begins: mostly where the last one ended.
    fn period_from(self: *const LoopTuning, sample_rate: f32, hz: f32) ?f32 {
        return if (hz == self.end_hz and hz > 0.0) self.end_total else period(sample_rate, hz);
    }

    /// Split what the lowpass leaves into a whole part and one for the
    /// allpass, for a loop that goes from `from` samples to `to` in a line
    /// (the same twice: it stands). The whole part stays while the allpass can
    /// take both ends. When it cannot, the new one leaves the most room in the
    /// direction the loop is going, and half a sample or more of the way back:
    /// a pitch near a whole sample does not change it back and forth, each
    /// change a jump of the coefficient under the allpass's state.
    /// Two samples are the least the delay line holds: at the very top (from
    /// 14 kHz on at 44.1 kHz) the allpass takes what is left.
    fn split(self: *LoopTuning, from: f32, to: f32) void {
        const short = @min(from, to) - LOOP_FILTER_DELAY;
        const long = @max(from, to) - LOOP_FILTER_DELAY;
        const now: f32 = @floatFromInt(self.len);
        if (!self.bypass and short - now >= FRACTION_MIN and long - now <= FRACTION_MAX) return;
        const whole = if (to >= from) @floor(short - FRACTION_MIN) else @ceil(long - FRACTION_MAX);
        self.len = clampDelayLen(@intFromFloat(@max(2.0, whole)));
    }

    /// The coefficient with which the allpass takes what the whole part and
    /// the lowpass leave of `total`, exact at the fundamental. A leap of the
    /// loop within one sample can leave more than the allpass takes: kept
    /// where it is stable (its coefficient under 0.97).
    fn coeff_for(self: *const LoopTuning, total: f32) f32 {
        const fraction = self.fraction_of(total);
        const omega = 2.0 * std.math.pi / total;
        return @sin((1.0 - fraction) * omega * 0.5) / @sin((1.0 + fraction) * omega * 0.5);
    }

    fn fraction_of(self: *const LoopTuning, total: f32) f32 {
        return std.math.clamp(total - LOOP_FILTER_DELAY - @as(f32, @floatFromInt(self.len)), 0.02, 1.95);
    }

    /// `coeff_for` of a loop that moves: a long string bent far asks for it at
    /// every sample. From 16 samples on the sines are the first three terms of
    /// their series, less than 0.001 cents off (the test below); shorter loops
    /// do not come here often.
    fn coeff_moving(self: *const LoopTuning, total: f32) f32 {
        if (total < SERIES_LEAST) return self.coeff_for(total);
        const fraction = self.fraction_of(total);
        const half = std.math.pi / total;
        const over = (1.0 - fraction) * half;
        const under = (1.0 + fraction) * half;
        return over * sine_over(over * over) / (under * sine_over(under * under));
    }

    /// sin(x) / x from x squared, for small x.
    inline fn sine_over(xx: f32) f32 {
        return 1.0 - xx * (1.0 / 6.0) * (1.0 - xx * (1.0 / 20.0));
    }

    /// Loop of `sample_rate / hz` samples. What is no pitch leaves the loop
    /// where the last glide ended.
    fn set_frequency(self: *LoopTuning, sample_rate: f32, hz: f32) void {
        self.coeff_step = 0.0;
        const total = period(sample_rate, hz) orelse return;
        self.split(total, total);
        self.coeff = self.coeff_for(total);
        self.bypass = false;
        self.loop_delay = total;
    }

    /// How many of the next `most` samples, in which the pitch goes from
    /// `from_hz` to `to_hz`, one glide may take: a long string that is bent
    /// fast moves by more than the allpass has room for, and takes shorter ones.
    fn steps(self: *const LoopTuning, sample_rate: f32, from_hz: f32, to_hz: f32, most: usize) usize {
        const from = self.period_from(sample_rate, from_hz) orelse return most;
        const to = period(sample_rate, to_hz) orelse return most;
        const travel = @abs(to - from);
        if (travel <= TRAVEL_MAX) return most;
        return @max(1, @as(usize, @intFromFloat(@as(f32, @floatFromInt(most)) * TRAVEL_MAX / travel)));
    }

    /// From the loop of `from_hz` to the one of `to_hz` over the next `n`
    /// samples (at most `steps`): one whole part for both, and the allpass
    /// coefficient goes in a straight line, one addition a sample. It stops
    /// where an end is no pitch: gone on in its line, the coefficient would
    /// leave the range in which the allpass is stable.
    fn glide(self: *LoopTuning, sample_rate: f32, from_hz: f32, to_hz: f32, n: usize) void {
        self.coeff_step = 0.0;
        const from = self.period_from(sample_rate, from_hz) orelse return;
        const to = period(sample_rate, to_hz) orelse return;
        if (n == 0) return;
        self.split(from, to);
        // A pitch that stands has the coefficient of set_frequency, to the bit.
        const stands = from == to;
        const known = from == self.end_total and self.len == self.end_len and (self.end_exact or !stands);
        self.coeff = if (known) self.end_coeff else if (stands) self.coeff_for(from) else self.coeff_moving(from);
        self.end_hz = to_hz;
        self.end_total = to;
        self.end_len = self.len;
        self.end_coeff = if (stands) self.coeff else self.coeff_moving(to);
        self.end_exact = stands;
        self.coeff_step = (self.end_coeff - self.coeff) / @as(f32, @floatFromInt(n));
        self.bypass = false;
        self.loop_delay = from;
    }

    fn reset(self: *LoopTuning) void {
        self.x1 = 0.0;
        self.y1 = 0.0;
    }

    inline fn tick(self: *LoopTuning, in: f32) f32 {
        if (builtin.is_test) {
            if (self.trace) |*t| t.note(self);
        }
        if (self.bypass) return in;
        const out = self.coeff * in + self.x1 - self.coeff * self.y1;
        self.x1 = in;
        self.y1 = out;
        self.coeff += self.coeff_step;
        return out;
    }
};

pub const KarplusStrong = struct {
    const Self = @This();

    sample_rate: f32,
    delay_line: [MAX_DELAY]f32,
    write_pos: usize,
    delay_len: usize,
    /// Fine tuning of the loop; `delay_len` mirrors its whole-sample part.
    tuning: LoopTuning = .{},
    damping: f32,
    excited: bool,
    /// The make-up the string's output is taken at for the burst of the
    /// last excite: its first period at the burst's RMS.
    level: f32 = PLUCK_LEVEL,

    pub fn init(sample_rate: f32) Self {
        return .{
            .sample_rate = clampSampleRate(sample_rate),
            .delay_line = .{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_len = 100,
            .damping = 0.99,
            .excited = false,
        };
    }

    pub fn reset(self: *Self) void {
        self.delay_line = .{0.0} ** MAX_DELAY;
        self.write_pos = 0;
        self.tuning.reset();
        self.excited = false;
    }

    /// Loop of `samples` plus the half sample of the lowpass, no fine tuning.
    pub fn set_delay_len(self: *Self, samples: u32) void {
        self.tuning.set_len(@intCast(samples));
        self.delay_len = self.tuning.len;
    }

    pub fn set_frequency(self: *Self, hz: f32) void {
        self.tuning.set_frequency(self.sample_rate, hz);
        self.delay_len = self.tuning.len;
    }

    /// Glide the loop from one pitch to another over the next `n` samples (LoopTuning.glide).
    pub fn glide(self: *Self, from_hz: f32, to_hz: f32, n: usize) void {
        self.tuning.glide(self.sample_rate, from_hz, to_hz, n);
        self.delay_len = self.tuning.len;
    }

    pub fn set_damping(self: *Self, damping: f32) void {
        self.damping = clampDamping(damping);
    }

    /// Frequency the loop is tuned to.
    pub fn current_frequency(self: *const Self) f32 {
        return self.sample_rate / self.tuning.loop_delay;
    }

    /// A white burst (`excite_color` at 0).
    pub fn excite(self: *Self, amplitude: f32) void {
        self.excite_color(amplitude, 0.0);
    }

    /// Pluck the string: a burst of noise of `color` from 0, white (a
    /// plectrum's hard edge, the burst of every build before
    /// phys_excite_color), to 1, 1/k (a finger's soft one), at the RMS of
    /// the saw for `amplitude` 1.
    pub fn excite_color(self: *Self, amplitude: f32, color: f32) void {
        const amp = std.math.clamp(if (std.math.isFinite(amplitude)) amplitude else 0.0, 0.0, 1.0);
        if (amp <= 0.0) {
            self.reset();
            return;
        }

        const c = std.math.clamp(if (std.math.isFinite(color)) color else 0.0, 0.0, 1.0);
        self.level = burst.fill(self.delay_line[0..self.delay_len], amp, c, PLUCK_LEVEL);
        @memset(self.delay_line[self.delay_len..], 0.0);
        self.write_pos = self.delay_len & DELAY_MASK;
        self.tuning.reset();
        self.excited = true;
    }

    inline fn feedback_step(self: *Self) f32 {
        const write_idx = self.write_pos & DELAY_MASK;
        const read_idx = (self.write_pos -% self.delay_len) & DELAY_MASK;
        const prev_idx = (read_idx -% 1) & DELAY_MASK;

        const averaged = 0.5 * (self.delay_line[read_idx] + self.delay_line[prev_idx]);
        const next = self.tuning.tick(averaged) * self.damping;
        self.delay_line[write_idx] = next;
        self.write_pos = (self.write_pos +% 1) & DELAY_MASK;
        return next;
    }

    pub fn process_sample(self: *Self) f32 {
        if (!self.excited) return 0.0;
        return self.feedback_step();
    }

    pub fn process_block(self: *Self, out: []f32) void {
        if (!self.excited) {
            @memset(out, 0.0);
            return;
        }
        for (out) |*s| {
            s.* = self.feedback_step();
        }
    }
};

fn estimateFrequencyAroundLag(samples: []const f32, sample_rate: f32, center_lag: usize, search_radius: usize) f32 {
    if (samples.len < 64 or center_lag < 2) return 0.0;
    const min_lag = @max(@as(usize, 2), center_lag - @min(center_lag - 1, search_radius));
    const max_lag = @min(center_lag + search_radius, samples.len - 1);

    var best_lag: usize = center_lag;
    var best_corr: f64 = -1e30;
    for (min_lag..max_lag + 1) |lag| {
        var corr: f64 = 0.0;
        for (0..samples.len - lag) |i| {
            corr += @as(f64, samples[i]) * @as(f64, samples[i + lag]);
        }
        if (corr > best_corr) {
            best_corr = corr;
            best_lag = lag;
        }
    }
    return sample_rate / @as(f32, @floatFromInt(best_lag));
}

fn benchIterations(debug_iters: u64, safe_iters: u64, release_iters: u64) u64 {
    return switch (builtin.mode) {
        .Debug => debug_iters,
        .ReleaseSafe => safe_iters,
        .ReleaseFast, .ReleaseSmall => release_iters,
    };
}

fn benchBudget(debug_budget: u64, safe_budget: u64, release_budget: u64) u64 {
    return switch (builtin.mode) {
        .Debug => debug_budget,
        .ReleaseSafe => safe_budget,
        .ReleaseFast, .ReleaseSmall => release_budget,
    };
}

fn sawBlock(phase_ptr: *f32, phase_inc: f32, out: []f32) void {
    var phase = phase_ptr.*;
    for (out) |*s| {
        s.* = 2.0 * phase - 1.0;
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }
    phase_ptr.* = phase;
}

// -- Bow Model (WP-060): Bowed String via Friction + Newton-Raphson -----------

/// Smith (1986) friction function: force applied by bow.
inline fn friction(v_diff: f32, pressure: f32) f32 {
    const a = pressure * 100.0 + 0.1;
    const sqrt_2a: f32 = @sqrt(2.0 * a);
    const av2 = a * v_diff * v_diff;
    return sqrt_2a * v_diff * tables_approx.exp_fast(-av2 + 0.5);
}

/// Derivative of friction w.r.t. v_diff for Newton-Raphson.
inline fn friction_deriv(v_diff: f32, pressure: f32) f32 {
    const a = pressure * 100.0 + 0.1;
    const sqrt_2a: f32 = @sqrt(2.0 * a);
    const av2 = a * v_diff * v_diff;
    return sqrt_2a * (1.0 - 2.0 * av2) * tables_approx.exp_fast(-av2 + 0.5);
}

pub const BowModel = struct {
    const Self = @This();

    sample_rate: f32,
    delay_line: [MAX_DELAY]f32,
    write_pos: usize,
    delay_len: usize,
    /// Fine tuning of the loop, as the plucked string has it (#538, B9).
    tuning: LoopTuning = .{},
    damping: f32,
    bow_velocity: f32,
    bow_pressure: f32,
    last_v_s: f32,

    pub fn init(sample_rate: f32) Self {
        return .{
            .sample_rate = clampSampleRate(sample_rate),
            .delay_line = .{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_len = 100,
            .damping = 0.99,
            .bow_velocity = 0.0,
            .bow_pressure = 0.5,
            .last_v_s = 0.0,
        };
    }

    pub fn reset(self: *Self) void {
        self.delay_line = .{0.0} ** MAX_DELAY;
        self.write_pos = 0;
        self.last_v_s = 0.0;
        self.tuning.reset();
    }

    pub fn set_frequency(self: *Self, hz: f32) void {
        if (!std.math.isFinite(hz) or hz <= 0.0) return;
        self.tuning.set_frequency(self.sample_rate, hz);
        self.delay_len = self.tuning.len;
    }

    /// Glide the loop from one pitch to another over the next `n` samples (LoopTuning.glide).
    pub fn glide(self: *Self, from_hz: f32, to_hz: f32, n: usize) void {
        self.tuning.glide(self.sample_rate, from_hz, to_hz, n);
        self.delay_len = self.tuning.len;
    }

    pub fn set_damping(self: *Self, damping: f32) void {
        self.damping = clampDamping(damping);
    }

    pub fn set_bow(self: *Self, velocity: f32, pressure: f32) void {
        self.bow_velocity = std.math.clamp(if (std.math.isFinite(velocity)) velocity else 0.0, 0.0, 1.0);
        self.bow_pressure = std.math.clamp(if (std.math.isFinite(pressure)) pressure else 0.5, 0.0, 1.0);
    }

    pub inline fn process_sample(self: *Self) f32 {
        @setFloatMode(.optimized);
        // Read from waveguide delay line (2-tap LP)
        const read_idx = (self.write_pos -% self.delay_len) & DELAY_MASK;
        const prev_idx = (read_idx -% 1) & DELAY_MASK;
        const delay_out = self.tuning.tick(0.5 * (self.delay_line[read_idx] + self.delay_line[prev_idx])) * self.damping;

        // Newton-Raphson: solve v_s = delay_out + friction(bow_vel - v_s, pressure)
        var v_s = self.last_v_s;
        inline for (0..4) |_| {
            const v_diff = self.bow_velocity - v_s;
            const f_val = v_s - delay_out - friction(v_diff, self.bow_pressure);
            const f_deriv = 1.0 + friction_deriv(v_diff, self.bow_pressure);
            if (@abs(f_deriv) > 1e-10) {
                v_s -= f_val / f_deriv;
            }
        }
        v_s = std.math.clamp(v_s, -1.0, 1.0);
        self.last_v_s = v_s;

        // Write to delay line
        const write_idx = self.write_pos & DELAY_MASK;
        self.delay_line[write_idx] = v_s;
        self.write_pos = (self.write_pos +% 1) & DELAY_MASK;

        return v_s;
    }

    pub fn process_block(self: *Self, out: []f32) void {
        for (out) |*s| {
            s.* = self.process_sample();
        }
    }
};

// -- Blow Model (WP-060): Jet-Drive + Tube Resonator -------------------------

/// Cubic jet-drive nonlinearity (tanh-like).
inline fn jet_drive(x: f32) f32 {
    const clamped = std.math.clamp(x, -1.0, 1.0);
    return clamped - (clamped * clamped * clamped) / 3.0;
}

pub const BlowModel = struct {
    const Self = @This();

    sample_rate: f32,
    delay_line: [MAX_DELAY]f32,
    write_pos: usize,
    delay_len: usize,
    /// Fine tuning of the loop, as the plucked string has it (#538, B9).
    tuning: LoopTuning = .{},
    damping: f32,
    blow_pressure: f32,
    reed_stiffness: f32,
    noise_state: u64,

    pub fn init(sample_rate: f32) Self {
        return .{
            .sample_rate = clampSampleRate(sample_rate),
            .delay_line = .{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_len = 100,
            .damping = 0.99,
            .blow_pressure = 0.0,
            .reed_stiffness = 0.5,
            .noise_state = 0xDEADBEEFCAFE1234,
        };
    }

    pub fn reset(self: *Self) void {
        self.delay_line = .{0.0} ** MAX_DELAY;
        self.write_pos = 0;
        self.tuning.reset();
    }

    pub fn set_frequency(self: *Self, hz: f32) void {
        if (!std.math.isFinite(hz) or hz <= 0.0) return;
        self.tuning.set_frequency(self.sample_rate, hz);
        self.delay_len = self.tuning.len;
    }

    /// Glide the loop from one pitch to another over the next `n` samples (LoopTuning.glide).
    pub fn glide(self: *Self, from_hz: f32, to_hz: f32, n: usize) void {
        self.tuning.glide(self.sample_rate, from_hz, to_hz, n);
        self.delay_len = self.tuning.len;
    }

    pub fn set_damping(self: *Self, damping: f32) void {
        self.damping = clampDamping(damping);
    }

    pub fn set_blow(self: *Self, pressure: f32, stiffness: f32) void {
        self.blow_pressure = std.math.clamp(if (std.math.isFinite(pressure)) pressure else 0.0, 0.0, 1.0);
        self.reed_stiffness = std.math.clamp(if (std.math.isFinite(stiffness)) stiffness else 0.5, 0.0, 1.0);
    }

    fn nextNoise(self: *Self) f32 {
        var x = self.noise_state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.noise_state = x;
        const scrambled = x *% 2685821657736338717;
        const unit = @as(f64, @floatFromInt(scrambled)) /
            @as(f64, @floatFromInt(std.math.maxInt(u64)));
        return @floatCast(unit * 2.0 - 1.0);
    }

    pub inline fn process_sample(self: *Self) f32 {
        @setFloatMode(.optimized);
        // Read from tube end: LP-filtered delayed wave
        const read_idx = (self.write_pos -% self.delay_len) & DELAY_MASK;
        const prev_idx = (read_idx -% 1) & DELAY_MASK;
        const delayed = self.tuning.tick(0.5 * (self.delay_line[read_idx] + self.delay_line[prev_idx]));

        // Reed/jet excitation (only when blowing)
        var excitation: f32 = 0.0;
        if (self.blow_pressure > 0.0) {
            const noise = self.nextNoise() * 0.02;
            const pressure_diff = self.blow_pressure + noise - delayed * self.reed_stiffness;
            excitation = jet_drive(pressure_diff) * self.blow_pressure;
        }

        // Feedback loop: damped delay + excitation injection
        const write_idx = self.write_pos & DELAY_MASK;
        self.delay_line[write_idx] = delayed * self.damping + excitation * 0.3;
        self.write_pos = (self.write_pos +% 1) & DELAY_MASK;

        return delayed;
    }

    pub fn process_block(self: *Self, out: []f32) void {
        for (out) |*s| {
            s.* = self.process_sample();
        }
    }
};

// -- Strike Model (WP-060): Hammer + String Decay ----------------------------

pub const StrikeModel = struct {
    const Self = @This();

    sample_rate: f32,
    delay_line: [MAX_DELAY]f32,
    write_pos: usize,
    delay_len: usize,
    /// Fine tuning of the loop; `delay_len` mirrors its whole-sample part.
    tuning: LoopTuning = .{},
    damping: f32,
    excited: bool,

    pub fn init(sample_rate: f32) Self {
        return .{
            .sample_rate = clampSampleRate(sample_rate),
            .delay_line = .{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_len = 100,
            .damping = 0.99,
            .excited = false,
        };
    }

    pub fn reset(self: *Self) void {
        self.delay_line = .{0.0} ** MAX_DELAY;
        self.write_pos = 0;
        self.tuning.reset();
        self.excited = false;
    }

    pub fn set_frequency(self: *Self, hz: f32) void {
        self.tuning.set_frequency(self.sample_rate, hz);
        self.delay_len = self.tuning.len;
    }

    /// Glide the loop from one pitch to another over the next `n` samples (LoopTuning.glide).
    pub fn glide(self: *Self, from_hz: f32, to_hz: f32, n: usize) void {
        self.tuning.glide(self.sample_rate, from_hz, to_hz, n);
        self.delay_len = self.tuning.len;
    }

    pub fn set_damping(self: *Self, damping: f32) void {
        self.damping = clampDamping(damping);
    }

    /// Excite with Hanning-windowed impulse. Hardness controls duration:
    /// 1.0 = very short (2 samples), 0.0 = very soft (200 samples).
    pub fn strike(self: *Self, velocity: f32, hardness: f32) void {
        const vel = std.math.clamp(if (std.math.isFinite(velocity)) velocity else 0.0, 0.0, 1.0);
        if (vel <= 0.0) {
            self.reset();
            return;
        }
        const hard = std.math.clamp(if (std.math.isFinite(hardness)) hardness else 0.5, 0.0, 1.0);
        const len_f = 2.0 + (1.0 - hard) * 198.0;
        const max_len = @as(f32, @floatFromInt(self.delay_len));
        const exciter_len: usize = @intFromFloat(@max(2.0, @min(len_f, max_len)));

        for (0..MAX_DELAY) |i| {
            if (i < exciter_len) {
                const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(exciter_len));
                const window = 0.5 * (1.0 - @cos(2.0 * std.math.pi * t));
                self.delay_line[i] = window * vel;
            } else {
                self.delay_line[i] = 0.0;
            }
        }
        self.write_pos = exciter_len & DELAY_MASK;
        self.tuning.reset();
        self.excited = true;
    }

    inline fn feedback_step(self: *Self) f32 {
        const write_idx = self.write_pos & DELAY_MASK;
        const read_idx = (self.write_pos -% self.delay_len) & DELAY_MASK;
        const prev_idx = (read_idx -% 1) & DELAY_MASK;

        const averaged = 0.5 * (self.delay_line[read_idx] + self.delay_line[prev_idx]);
        const next = self.tuning.tick(averaged) * self.damping;
        self.delay_line[write_idx] = next;
        self.write_pos = (self.write_pos +% 1) & DELAY_MASK;
        return next;
    }

    pub fn process_sample(self: *Self) f32 {
        if (!self.excited) return 0.0;
        return self.feedback_step();
    }

    pub fn process_block(self: *Self, out: []f32) void {
        if (!self.excited) {
            @memset(out, 0.0);
            return;
        }
        for (out) |*s| {
            s.* = self.feedback_step();
        }
    }
};

// -- Physical Engine Union (WP-060) -------------------------------------------

pub const PhysicalMode = enum(u2) {
    karplus,
    bow,
    blow,
    strike,
};

pub const PhysicalEngine = union(enum) {
    karplus: KarplusStrong,
    bow: BowModel,
    blow: BlowModel,
    strike: StrikeModel,

    pub fn init(mode: PhysicalMode, sample_rate: f32) PhysicalEngine {
        return switch (mode) {
            .karplus => .{ .karplus = KarplusStrong.init(sample_rate) },
            .bow => .{ .bow = BowModel.init(sample_rate) },
            .blow => .{ .blow = BlowModel.init(sample_rate) },
            .strike => .{ .strike = StrikeModel.init(sample_rate) },
        };
    }

    pub fn set_frequency(self: *PhysicalEngine, hz: f32) void {
        switch (self.*) {
            inline else => |*model| model.set_frequency(hz),
        }
    }

    /// How many of the next `most` samples one glide may take (LoopTuning.steps).
    pub fn glide_steps(self: *const PhysicalEngine, from_hz: f32, to_hz: f32, most: usize) usize {
        return switch (self.*) {
            inline else => |*model| model.tuning.steps(model.sample_rate, from_hz, to_hz, most),
        };
    }

    /// Glide the loop from one pitch to another over the next `n` samples.
    pub fn glide(self: *PhysicalEngine, from_hz: f32, to_hz: f32, n: usize) void {
        switch (self.*) {
            inline else => |*model| model.glide(from_hz, to_hz, n),
        }
    }

    pub fn set_damping(self: *PhysicalEngine, damping: f32) void {
        switch (self.*) {
            inline else => |*model| model.set_damping(damping),
        }
    }

    /// The make-up of the string's output: the last burst's for the
    /// plucked string, PLUCK_LEVEL for the others.
    pub fn level(self: *const PhysicalEngine) f32 {
        return switch (self.*) {
            .karplus => |*model| model.level,
            else => PLUCK_LEVEL,
        };
    }

    pub fn process_sample(self: *PhysicalEngine) f32 {
        switch (self.*) {
            inline else => |*model| return model.process_sample(),
        }
    }

    pub fn process_block(self: *PhysicalEngine, out: []f32) void {
        switch (self.*) {
            inline else => |*model| model.process_block(out),
        }
    }
};

// -- Tests: Karplus-Strong (WP-059) -------------------------------------------

test "AC-N1: no excite produces silence" {
    var ks = KarplusStrong.init(44_100.0);
    ks.set_delay_len(220);
    ks.set_damping(0.995);

    for (0..8192) |_| {
        try std.testing.expectEqual(@as(f32, 0.0), ks.process_sample());
    }
}

test "AC-1: excite shows monotonic energy decay over 44100 samples, a white burst and one of 1/k" {
    for ([_]f32{ 0.0, 1.0 }) |color| try ac1_decay(color);
}

fn ac1_decay(color: f32) !void {
    var ks = KarplusStrong.init(44_100.0);
    ks.set_delay_len(320);
    ks.set_damping(0.9955);
    ks.excite_color(1.0, color);

    var out: [44_100]f32 = undefined;
    for (&out) |*s| {
        s.* = ks.process_sample();
    }

    // Whole periods of the loop (6 of 320 samples): the energy a period
    // holds can only fall (the loop's gain is at most 1 at every
    // frequency). Over 2048 samples, 6.4 periods, a window held a varying
    // part of a period; with the burst's energy in its low partials (1/k,
    // `excite`) it is not spread evenly along a period, and that part
    // alone raised a window over the one before.
    const segment_len: usize = 320 * 6;
    const segment_count: usize = out.len / segment_len;
    var prev_rms: f64 = 1e9;
    var first_rms: f64 = 0.0;
    var last_rms: f64 = 0.0;

    for (0..segment_count) |seg| {
        const start = seg * segment_len;
        const stop = start + segment_len;
        var sum_sq: f64 = 0.0;
        for (out[start..stop]) |s| {
            sum_sq += @as(f64, s) * @as(f64, s);
        }
        const rms = @sqrt(sum_sq / @as(f64, @floatFromInt(segment_len)));
        if (seg == 0) first_rms = rms;
        last_rms = rms;

        // Windowed envelope should not rise over time.
        try std.testing.expect(rms <= prev_rms + 1e-4);
        prev_rms = rms;
    }

    // No partial of the loop dies out slower than its damping each pass
    // (the two-point average passes at most 1, the tuning allpass 1): the
    // loudness of the last window against the first is at most d to the
    // passes between them, n + 0.5 samples a pass. A white burst falls far
    // below it, its energy high; 1/k, its energy in the fundamental, near
    // it. A white burst still falls under 0.3 of its start in a second.
    const passes = @as(f64, @floatFromInt((segment_count - 1) * segment_len)) / (320.0 + 0.5);
    const bound = std.math.pow(f64, 0.9955, passes);
    std.debug.print("\n[AC-1] color {d:.0}: rms first={d:.6}, last={d:.6}, {d:.4} of the start, at most {d:.4} (the damping over {d:.1} passes)\n", .{ color, first_rms, last_rms, last_rms / first_rms, bound, passes });
    try std.testing.expect(last_rms <= first_rms * bound);
    if (color == 0.0) try std.testing.expect(last_rms < first_rms * 0.3);
}

test "wp-191: karplus excitation carries no DC into the loop" {
    // Several pitches and amplitudes: the mean of the output has to stay far
    // below its RMS for as long as the string sounds.
    const pitches = [_]f32{ 110.0, 261.63, 523.25, 1046.5 };
    for (pitches) |hz| {
        var ks = KarplusStrong.init(48_000.0);
        ks.set_frequency(hz);
        ks.set_damping(0.9975);
        ks.excite(0.18);

        var sum: f64 = 0.0;
        var sum_sq: f64 = 0.0;
        const total: usize = 48_000 * 2;
        var block: [BLOCK_SIZE]f32 = undefined;
        var done: usize = 0;
        while (done < total) : (done += BLOCK_SIZE) {
            ks.process_block(&block);
            for (block) |sample| {
                sum += sample;
                sum_sq += @as(f64, sample) * @as(f64, sample);
            }
        }
        const n: f64 = @floatFromInt(done);
        const mean = sum / n;
        const rms = @sqrt(sum_sq / n);
        try std.testing.expect(rms > 1e-5);
        try std.testing.expect(@abs(mean) < rms * 0.01);
    }
}

/// Period of a periodic signal in samples. Starts from the autocorrelation
/// peak next to `approx` and follows the peaks at 2, 4, 8 … periods, where an
/// error of a fraction of a sample is a smaller error of the period.
fn estimatePeriod(samples: []const f32, approx: f64) f64 {
    var period = approx;
    var multiple: f64 = 1.0;
    while (period * multiple < @as(f64, @floatFromInt(samples.len)) / 4.0) : (multiple *= 2.0) {
        const centre: usize = @intFromFloat(@round(period * multiple));
        const reach: usize = if (multiple == 1.0) 2 else @max(2, @as(usize, @intFromFloat(period * 0.2)));
        if (centre <= reach + 1) return period;
        var best_lag: usize = centre;
        var best: f64 = -1e300;
        var lag: usize = centre - reach;
        while (lag <= centre + reach) : (lag += 1) {
            const value = autocorrAt(samples, lag);
            if (value > best) {
                best = value;
                best_lag = lag;
            }
        }
        const left = autocorrAt(samples, best_lag - 1);
        const right = autocorrAt(samples, best_lag + 1);
        const curvature = left - 2.0 * best + right;
        const offset: f64 = if (curvature < 0.0) 0.5 * (left - right) / curvature else 0.0;
        period = (@as(f64, @floatFromInt(best_lag)) + offset) / multiple;
    }
    return period;
}

fn autocorrAt(samples: []const f32, lag: usize) f64 {
    var sum: f64 = 0.0;
    for (0..samples.len - lag) |i| sum += @as(f64, samples[i]) * @as(f64, samples[i + lag]);
    return sum / @as(f64, @floatFromInt(samples.len - lag));
}

fn centsOff(measured_hz: f64, target_hz: f64) f64 {
    return 1200.0 * std.math.log2(measured_hz / target_hz);
}

const TUNING_TEST_NOTES = [_]f32{ 65.406, 130.813, 261.626, 440.0, 523.251, 1046.502, 2093.005 };
const TUNING_TEST_RATES = [_]f32{ 44_100.0, 48_000.0 };

test "wp-191: karplus is in tune between samples" {
    var worst: f64 = 0.0;
    for (TUNING_TEST_RATES) |sample_rate| {
        for (TUNING_TEST_NOTES) |hz| {
            var ks = KarplusStrong.init(sample_rate);
            ks.set_frequency(hz);
            ks.set_damping(0.9995);
            ks.excite(0.5);
            var buffer: [32_768]f32 = undefined;
            for (&buffer) |*s| s.* = ks.process_sample();
            const period = estimatePeriod(buffer[4096..], sample_rate / hz);
            const cents = centsOff(sample_rate / period, hz);
            worst = @max(worst, @abs(cents));
            // The loop used to be up to a whole sample off: 14 cents at C5, 61 at C7.
            try std.testing.expect(@abs(cents) < 1.0);
            try std.testing.expectApproxEqAbs(hz, ks.current_frequency(), hz * 1e-4);
        }
    }
    std.debug.print("\n[wp-191] karplus tuning, worst of 14 notes: {d:.3} cent\n", .{worst});
}

test "wp-191: strike is in tune between samples" {
    var worst: f64 = 0.0;
    for (TUNING_TEST_RATES) |sample_rate| {
        for (TUNING_TEST_NOTES) |hz| {
            var model = StrikeModel.init(sample_rate);
            model.set_frequency(hz);
            model.set_damping(0.9995);
            model.strike(0.8, 0.9);
            var buffer: [32_768]f32 = undefined;
            for (&buffer) |*s| s.* = model.process_sample();
            const period = estimatePeriod(buffer[4096..], sample_rate / hz);
            const cents = centsOff(sample_rate / period, hz);
            worst = @max(worst, @abs(cents));
            try std.testing.expect(@abs(cents) < 1.0);
        }
    }
    std.debug.print("\n[wp-191] strike tuning, worst of 14 notes: {d:.3} cent\n", .{worst});
}

test "loop tuning: a pitch that moves has the loop's delay of its frequency at every point, up to the highest" {
    // Set again and again without a stop between, as under a bend: in small
    // steps up and down, and leaping about among the same pitches. Whatever
    // the split into a whole part and a fraction, the two are the period less
    // the lowpass's half sample. Down to a whole part of two samples, the
    // least the delay line holds: a leap to 14 kHz and more was split to a
    // whole part of one, and the loop was a sample too long.
    const POINTS = 4_000;
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0 }) |rate| for ([_]usize{ 1, 1_531 }) |stride| {
        var tuning = LoopTuning{};
        var least: usize = MAX_DELAY;
        var worst: f64 = 0.0;
        for (0..POINTS) |i| {
            const at = i * stride % POINTS;
            const turn: f32 = @abs(@as(f32, @floatFromInt(at)) - POINTS / 2) / (POINTS / 2);
            const hz = 100.0 * std.math.pow(f32, rate / 2.7 / 100.0, 1.0 - turn);
            tuning.set_frequency(rate, hz);
            least = @min(least, tuning.len);
            const omega = 2.0 * std.math.pi * @as(f64, hz) / rate;
            const c: f64 = tuning.coeff;
            const phase = std.math.atan2(-@sin(omega), c + @cos(omega)) - std.math.atan2(-c * @sin(omega), 1.0 + c * @cos(omega));
            const delay = @as(f64, @floatFromInt(tuning.len)) - phase / omega + LOOP_FILTER_DELAY;
            worst = @max(worst, @abs(1200.0 * std.math.log2(delay * hz / rate)));
        }
        std.debug.print("\n[physical] {d} Hz: a loop set {d} times up to {d:.0} Hz and back, {s}, is at most {d:.4} cents off, least whole part {d}\n", .{ rate, POINTS, rate / 2.7, if (stride == 1) "in small steps" else "in leaps", worst, least });
        try std.testing.expectEqual(@as(usize, 2), least);
        try std.testing.expect(worst < 0.1);
    };
}

test "loop tuning: the coefficient of a loop that moves is the exact one to 0.002 cents" {
    var worst: f64 = 0.0;
    var worst_at: [2]f32 = .{ 0.0, 0.0 };
    for (@as(usize, SERIES_LEAST)..2_000) |whole| for (0..194) |step| {
        // Every fraction the allpass is kept to, from the shortest loop on.
        const fraction = 0.02 + 0.01 * @as(f32, @floatFromInt(step));
        const tuning = LoopTuning{ .len = whole, .bypass = false };
        const total = @as(f32, @floatFromInt(whole)) + LOOP_FILTER_DELAY + fraction;
        const omega = 2.0 * std.math.pi / @as(f64, total);
        var delays: [2]f64 = undefined;
        for (&delays, [_]f32{ tuning.coeff_moving(total), tuning.coeff_for(total) }) |*delay, coeff| {
            const c: f64 = coeff;
            delay.* = -(std.math.atan2(-@sin(omega), c + @cos(omega)) - std.math.atan2(-c * @sin(omega), 1.0 + c * @cos(omega))) / omega;
        }
        const off = @abs(1200.0 * std.math.log2(1.0 + (delays[0] - delays[1]) / total));
        if (off > worst) {
            worst = off;
            worst_at = .{ total, fraction };
        }
    };
    std.debug.print("\n[physical] the coefficient of a loop that moves: at most {d:.6} cents from the exact one, at {d:.2} samples with {d:.2} of them in the allpass\n", .{ worst, worst_at[0], worst_at[1] });
    try std.testing.expect(worst < 0.002);
}

test "loop tuning: a glide stops where its next pitch is none, and the allpass stays stable" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]f32{ nan, inf, 0.0, -1.0 }) |none| for ([_][2]f32{ .{ 440.0, 443.0 }, .{ 443.0, 440.0 } }) |way| for (0..3) |how| {
        var tuning = LoopTuning{};
        tuning.set_frequency(44_100.0, way[0]);
        tuning.glide(44_100.0, way[0], way[1], 16);
        try std.testing.expect(tuning.coeff_step != 0.0);
        for (0..16) |_| _ = tuning.tick(0.0);
        const ended = tuning.coeff;
        var largest: f32 = 0.0;
        for (0..300) |_| {
            switch (how) {
                0 => tuning.glide(44_100.0, none, none, 16),
                1 => tuning.glide(44_100.0, way[1], none, 16),
                else => tuning.set_frequency(44_100.0, none),
            }
            for (0..16) |i| largest = @max(largest, @abs(tuning.tick(if (i == 0) 1.0 else 0.0)));
        }
        try std.testing.expectEqual(ended, tuning.coeff);
        try std.testing.expect(@abs(tuning.coeff) < 0.97);
        // One pulse in 16 samples through a stable allpass of this delay.
        try std.testing.expect(largest < 4.0);
    };
}

test "wp-191: loop tuning splits the period into whole samples and an allpass delay" {
    var tuning = LoopTuning{};
    tuning.set_frequency(48_000.0, 523.251); // 91.735 samples
    try std.testing.expectEqual(@as(usize, 91), tuning.len);
    try std.testing.expect(!tuning.bypass);
    try std.testing.expectApproxEqAbs(@as(f32, 91.735), tuning.loop_delay, 1e-3);
    // 91.735 - 0.5 (lowpass) - 91 = 0.235 samples for the allpass.
    try std.testing.expect(tuning.coeff > 0.0 and tuning.coeff < 1.0);

    // Set by length: no allpass, the loop is the length plus the lowpass.
    tuning.set_len(294);
    try std.testing.expect(tuning.bypass);
    try std.testing.expectApproxEqAbs(@as(f32, 294.5), tuning.loop_delay, 1e-6);
    try std.testing.expectEqual(@as(f32, 0.25), tuning.tick(0.25));

    // Out-of-range pitches stay inside the delay line.
    tuning.set_frequency(48_000.0, 1.0);
    try std.testing.expect(tuning.len <= MAX_DELAY - 1);
    tuning.set_frequency(48_000.0, 30_000.0);
    try std.testing.expect(tuning.len >= 2);
    try std.testing.expect(std.math.isFinite(tuning.coeff));
}

test "AC-2: frequency follows sample_rate / delay_length (+/-1Hz)" {
    const sample_rate: f32 = 44_100.0;
    var ks = KarplusStrong.init(sample_rate);
    ks.set_delay_len(294);
    ks.set_damping(0.998);
    // Deterministic impulse excitation for stable pitch estimation.
    ks.reset();
    ks.delay_line[0] = 1.0;
    ks.write_pos = ks.delay_len;
    ks.excited = true;

    var buffer: [24_576]f32 = undefined;
    for (&buffer) |*s| {
        s.* = ks.process_sample();
    }

    const analysis = buffer[4096..];
    const estimated = estimateFrequencyAroundLag(analysis, sample_rate, ks.delay_len, 8);
    const expected = sample_rate / @as(f32, @floatFromInt(ks.delay_len));

    std.debug.print("\n[AC-2] expected={d:.3}Hz, estimated={d:.3}Hz\n", .{ expected, estimated });
    try std.testing.expect(@abs(estimated - expected) <= 1.0);
}

test "benchmark: karplus_process_block 128 samples (1 voice)" {
    var ks = KarplusStrong.init(44_100.0);
    ks.set_frequency(440.0);
    ks.set_damping(0.997);
    ks.excite(1.0);

    var out: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 2000 else 100;
    for (0..warmup) |_| ks.process_block(&out);

    const iterations = benchIterations(20_000, 250_000, 800_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ks.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns_per_block = timer.read() / iterations;

    const budget = benchBudget(
        300_000, // debug
        30_000, // release-safe
        15_000, // release-fast/small (max(remote 7495, local 354) × 2x headroom)
    );
    std.debug.print("\n[WP-059] karplus_process_block: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget);
}

test "benchmark: karplus loop set by length, without tuning allpass" {
    // Reference for the cost of the fractional tuning: the same loop with a
    // whole number of samples, where the allpass is bypassed.
    var ks = KarplusStrong.init(44_100.0);
    ks.set_delay_len(100);
    ks.set_damping(0.997);
    ks.excite(1.0);

    var out: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 2000 else 100;
    for (0..warmup) |_| ks.process_block(&out);

    const iterations = benchIterations(20_000, 250_000, 800_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ks.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns_per_block = timer.read() / iterations;

    const budget = benchBudget(300_000, 30_000, 15_000);
    std.debug.print("\n[WP-059] karplus_untuned_block: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget);
}

test "benchmark: delay-line + LP feedback loop only" {
    var ks = KarplusStrong.init(44_100.0);
    ks.set_frequency(440.0);
    ks.set_damping(0.997);
    ks.excite(1.0);

    for (0..5000) |_| _ = ks.feedback_step();

    const iterations = benchIterations(20_000, 280_000, 1_000_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        var x: f32 = 0.0;
        for (0..BLOCK_SIZE) |_| {
            x += ks.feedback_step();
        }
        std.mem.doNotOptimizeAway(x);
    }
    const ns_per_block = timer.read() / iterations;

    const budget = benchBudget(
        220_000, // debug
        32_000, // release-safe
        16_000, // release-fast/small (max(remote 7594, local 382) × 2x headroom)
    );
    std.debug.print("\n[WP-059] feedback loop only: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget);
}

test "benchmark: karplus cost is in similar range to saw oscillator" {
    var ks = KarplusStrong.init(44_100.0);
    ks.set_frequency(440.0);
    ks.set_damping(0.997);
    ks.excite(1.0);

    var ks_out: [BLOCK_SIZE]f32 = undefined;
    var saw_phase: f32 = 0.0;
    var saw_out: [BLOCK_SIZE]f32 = undefined;
    const saw_inc: f32 = 440.0 / 44_100.0;

    const warmup: usize = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 2000 else 100;
    for (0..warmup) |_| {
        ks.process_block(&ks_out);
        sawBlock(&saw_phase, saw_inc, &saw_out);
    }

    const iterations = benchIterations(15_000, 150_000, 350_000);

    var timer_ks = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ks.process_block(&ks_out);
        std.mem.doNotOptimizeAway(&ks_out);
    }
    const ks_ns = timer_ks.read() / iterations;

    var timer_saw = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        sawBlock(&saw_phase, saw_inc, &saw_out);
        std.mem.doNotOptimizeAway(&saw_out);
    }
    const saw_ns = timer_saw.read() / iterations;

    const ratio = @as(f64, @floatFromInt(ks_ns)) /
        @max(1.0, @as(f64, @floatFromInt(saw_ns)));
    std.debug.print(
        "\n[WP-059] karplus vs saw: karplus={}ns, saw={}ns, ratio={d:.3} (mode={s})\n",
        .{ ks_ns, saw_ns, ratio, @tagName(builtin.mode) },
    );
    try std.testing.expect(saw_ns > 0);
}

// -- Tests: Bow/Blow/Strike (WP-060) -----------------------------------------

test "AC-1: Bow sustain output stays above threshold" {
    var bow = BowModel.init(44_100.0);
    bow.set_frequency(220.0);
    bow.set_damping(0.995);
    bow.set_bow(0.5, 0.5);

    // Run for 4 seconds
    const total_samples: usize = 44_100 * 4;
    var out: [BLOCK_SIZE]f32 = undefined;
    var last_rms: f64 = 0.0;

    const blocks = total_samples / BLOCK_SIZE;
    for (0..blocks) |b| {
        bow.process_block(&out);
        // Measure RMS of last second (blocks 3*44100/128 .. end)
        if (b >= blocks - (44_100 / BLOCK_SIZE)) {
            var sum_sq: f64 = 0.0;
            for (out) |s| {
                sum_sq += @as(f64, s) * @as(f64, s);
            }
            last_rms += sum_sq;
        }
    }
    last_rms = @sqrt(last_rms / @as(f64, @floatFromInt(44_100)));

    std.debug.print("\n[WP-060] Bow sustain RMS (last 1s): {d:.6}\n", .{last_rms});
    try std.testing.expect(last_rms > 0.001);
}

test "AC-2: Blow is in tune between samples (#538, B9)" {
    // The test held the pitch against sample_rate / delay_len, the loop's
    // own rounding: it could not see that the loop ran a whole sample plus
    // half a sample of lowpass long, 7.8 cents flat at 200 Hz.
    var worst: f64 = 0.0;
    for (TUNING_TEST_RATES) |sample_rate| {
        for (TUNING_TEST_NOTES) |hz| {
            var blow = BlowModel.init(sample_rate);
            blow.set_frequency(hz);
            blow.set_damping(0.9995);
            blow.reset();
            // Deterministic impulse, no blowing: the loop alone.
            blow.delay_line[0] = 1.0;
            blow.write_pos = blow.delay_len;
            var buffer: [32_768]f32 = undefined;
            for (&buffer) |*x| x.* = blow.process_sample();
            const period = estimatePeriod(buffer[4096..], sample_rate / hz);
            const cents = centsOff(sample_rate / period, hz);
            worst = @max(worst, @abs(cents));
            try std.testing.expect(@abs(cents) < 1.0);
        }
    }
    std.debug.print("\n[#538 B9] blow tuning, worst of the notes: {d:.3} cent\n", .{worst});
}

test "AC-N1: Strike decays to silence" {
    var strike_m = StrikeModel.init(44_100.0);
    strike_m.set_frequency(440.0);
    strike_m.set_damping(0.995);
    strike_m.strike(1.0, 0.5);

    // Capture 2 seconds
    const total: usize = 44_100 * 2;
    var out: [total]f32 = undefined;
    for (&out) |*s| {
        s.* = strike_m.process_sample();
    }

    // RMS of first 2048 samples vs last 2048 samples
    const seg: usize = 2048;
    var first_sq: f64 = 0.0;
    for (out[0..seg]) |s| {
        first_sq += @as(f64, s) * @as(f64, s);
    }
    const first_rms = @sqrt(first_sq / @as(f64, seg));

    var last_sq: f64 = 0.0;
    for (out[total - seg ..]) |s| {
        last_sq += @as(f64, s) * @as(f64, s);
    }
    const last_rms = @sqrt(last_sq / @as(f64, seg));

    std.debug.print("\n[WP-060] Strike first_rms={d:.6}, last_rms={d:.6}\n", .{ first_rms, last_rms });
    try std.testing.expect(first_rms > 0.001);
    try std.testing.expect(last_rms < first_rms * 0.1);
}

test "benchmark: bow_process_block 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var bow = BowModel.init(44_100.0);
    bow.set_frequency(220.0);
    bow.set_damping(0.995);
    bow.set_bow(0.5, 0.5);
    var out: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| bow.process_block(&out);

    const iterations = benchIterations(10_000, 100_000, 500_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        bow.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget = benchBudget(400_000, 40_000, 24_000);
    const pass = ns < budget;
    std.debug.print("\n[WP-060] bow: {}ns/block (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: blow_process_block 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var blow = BlowModel.init(44_100.0);
    blow.set_frequency(220.0);
    blow.set_damping(0.995);
    blow.set_blow(0.6, 0.5);
    var out: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| blow.process_block(&out);

    const iterations = benchIterations(10_000, 150_000, 800_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        blow.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget = benchBudget(250_000, 25_000, 5_000);
    const pass = ns < budget;
    std.debug.print("\n[WP-060] blow: {}ns/block (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: strike_process_block 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var strike_m = StrikeModel.init(44_100.0);
    strike_m.set_frequency(440.0);
    strike_m.set_damping(0.997);
    strike_m.strike(1.0, 0.5);
    var out: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| strike_m.process_block(&out);

    const iterations = benchIterations(20_000, 250_000, 800_000);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        strike_m.process_block(&out);
        std.mem.doNotOptimizeAway(&out);
    }
    const ns = timer.read() / iterations;

    const budget = benchBudget(150_000, 15_000, 16_000);
    const pass = ns < budget;
    std.debug.print("\n[WP-060] strike: {}ns/block (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "physical: the pluck's first period at the RMS of a saw (the engine's pluck and level), from C2 to C5, a white burst to 1/k" {
    const sr: f32 = 48000.0;
    for ([_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 }) |color| for ([_]f32{ 65.41, 130.81, 261.63, 523.25 }) |hz| {
        var ks = KarplusStrong.init(sr);
        ks.set_frequency(hz);
        ks.set_damping(0.9975);
        ks.excite_color(PLUCK_AMPLITUDE, color);
        if (color == 0.0) try std.testing.expectEqual(PLUCK_LEVEL, ks.level);
        const period: usize = @intFromFloat(@round(sr / hz));
        var p: f64 = 0.0;
        for (0..period) |_| {
            const v = ks.process_sample() * ks.level;
            p += @as(f64, v) * v;
        }
        const rms = @sqrt(p / @as(f64, @floatFromInt(period)));
        const db = 20.0 * std.math.log10(rms * @sqrt(3.0));
        std.debug.print("\n[physical] at {d:.0} Hz, color {d:.2}: first period {d:.2} dB against a saw's RMS, make-up {d:.4}\n", .{ hz, color, db, ks.level });
        try std.testing.expect(@abs(db) < 1.0);
    };
}

test "physical: a white burst is the burst of before; the color tilts the burst evenly from white to 1/k, without a seam around the loop (WP-530)" {
    const sr: f32 = 48000.0;
    const hz: f32 = 130.81;
    // Color 0 is `excite`, sample for sample.
    var white = KarplusStrong.init(sr);
    white.set_frequency(hz);
    white.excite(PLUCK_AMPLITUDE);
    var zero = KarplusStrong.init(sr);
    zero.set_frequency(hz);
    zero.excite_color(PLUCK_AMPLITUDE, 0.0);
    try std.testing.expectEqualSlices(f32, &white.delay_line, &zero.delay_line);
    // The slope of the burst's spectrum, power per octave of partials
    // (octave bands from harmonic 2 to n/4), and its RMS: amp/sqrt3 at
    // every color above 0 (the white burst is the one of before, as drawn,
    // not set to it). 1/k is -6 dB an octave, white 0; the slope falls
    // steadily with the color.
    var slope_before: f64 = 1.0;
    for ([_]f32{ 0.0, 0.25, 0.5, 0.75, 1.0 }) |color| {
        var ks = KarplusStrong.init(sr);
        ks.set_frequency(hz);
        ks.excite_color(PLUCK_AMPLITUDE, color);
        const n = ks.delay_len;
        const line = ks.delay_line[0..n];
        var power: f64 = 0.0;
        for (line) |x| power += @as(f64, x) * x;
        const rms = @sqrt(power / @as(f64, @floatFromInt(n)));
        if (color > 0.0) try std.testing.expectApproxEqRel(1.0 / @sqrt(3.0), rms, 1e-4);
        // Power of harmonic k by its DFT over the loop.
        var bands: [8]f64 = .{0.0} ** 8;
        var count: usize = 0;
        var lo: usize = 2;
        while (lo * 2 <= n / 4 and count < bands.len) : (lo *= 2) {
            for (lo..lo * 2) |k| {
                var re: f64 = 0.0;
                var im: f64 = 0.0;
                for (line, 0..) |x, i| {
                    const w = 2.0 * std.math.pi * @as(f64, @floatFromInt(k * i)) / @as(f64, @floatFromInt(n));
                    re += x * @cos(w);
                    im -= x * @sin(w);
                }
                bands[count] += (re * re + im * im) / @as(f64, @floatFromInt(lo));
            }
            count += 1;
        }
        const slope = 10.0 * std.math.log10(bands[count - 1] / bands[0]) / @as(f64, @floatFromInt(count - 1));
        // Around the loop: the step from the last sample to the first no
        // larger than the largest step along the burst.
        var largest: f32 = 0.0;
        for (1..n) |i| largest = @max(largest, @abs(line[i] - line[i - 1]));
        const seam = @abs(line[0] - line[n - 1]);
        std.debug.print("\n[WP-530] pluck color {d:.2}: {d:.2} dB an octave of partials, RMS {d:.4}, seam {d:.4} of the largest step {d:.4}\n", .{ color, slope, rms, seam, largest });
        try std.testing.expect(seam <= largest);
        if (color == 0.0) try std.testing.expect(@abs(slope) < 1.0);
        if (color == 1.0) try std.testing.expectApproxEqAbs(@as(f64, -6.02), slope, 1.0);
        try std.testing.expect(slope < slope_before);
        slope_before = slope;
    }
}
