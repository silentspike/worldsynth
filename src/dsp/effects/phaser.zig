const std = @import("std");
const builtin = @import("builtin");
const glide_mod = @import("../utilities/glide.zig");

// ── Stereo Phaser (WP-044) ───────────────────────────────────────
// A chain of first-order allpass filters per channel, mixed with the dry
// signal. Where the chain has turned the phase by half a turn the two
// cancel: N stages give N/2 notches, and an LFO moves them.
//
// How it is built, and why:
//
//  - Each stage is a rotation:  y = a x + c s,  s' = c x - a s,  a² + c² = 1.
//    For a fixed coefficient that is the usual allpass (a + z⁻¹)/(1 + a z⁻¹).
//    For a moving one it is the form that keeps the energy: x² + s² is
//    y² + s'² in every sample, whatever the coefficient does. The usual
//    forms only do that while nothing moves.
//
//  - The feedback loop has no delay in it. The chain is, within one sample,
//    v = G u + S (G from the coefficients, S from what the stages hold), so
//    u = x + k v is solved outright: u = (x + k S)/(1 - k G). A sample of
//    delay in the loop would detune the resonances, and by a different
//    amount at every sample rate.
//
//  - Dry and wet are weighted so that the response at full mix is
//
//        H = (1 - k)(1 + A) / (2 (1 - k A))        A: the chain, |A| = 1
//
//    The notches (A = -1) are complete at every feedback k; in an analogue
//    phaser they fill up as the feedback rises. And |H| <= 1 everywhere: at
//    k = 0 this is the classic (dry + wet)/2, and H is analytic in A on the
//    unit disc with |H| = 1 as its largest value on the rim. No frequency
//    is ever louder than without the phaser, at any setting.
//
//  - With the loop closed by k and every stage lossless, the energy held in
//    the filters can only fall once the input stops: after u = k v,
//    sum(s'²) = sum(s²) - (1 - k²) v². The phaser is stable under any
//    movement of its controls, by construction.
//
//  - Stereo in, stereo out, one chain per channel: a sound on one side
//    stays there. The right channel sweeps a quarter of a cycle behind the
//    left. Nothing is added on one side and subtracted on the other, so the
//    effect is still there in a mono sum.
//
//  - The sweep is exponential, around a centre of 800 Hz: equal steps of
//    the LFO are equal musical intervals. The coefficient is exact (tan),
//    so the notches sit where the arithmetic says at any sample rate.
//
//  - Every control is smoothed, by two lowpasses in a row: a move has no
//    kink where it begins and none where it ends, and a knob that arrives
//    in small steps (as every knob does) becomes a curve. Limiting the
//    speed of a control does not do that: a small step is over in a few
//    samples and stays a step. The number of stages is continuous: a stage
//    fades in between plain wire and allpass, so that knob has no steps
//    either.
//
//  - At a mix of zero it is out of the signal, bit for bit, and rests.
//    When it wakes, its filters are empty; what they are fed fades in, so
//    that they never see the sound set in at full level. (Fading the mix
//    in instead leaves the ringing of that onset in the output: 55 dB below
//    a tone with twelve stages and strong feedback.)
//
// No heap, no locks. One control step every CONTROL_PERIOD samples works
// out where coefficients and gains are heading. In between the gains move
// in straight lines and the coefficient on the parabola through its last
// three control points, which follows the bend of the sweep; c is taken
// from a in every sample, so each stage stays a rotation.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;
pub const MIN_STAGES: f32 = 2.0;
pub const MAX_STAGES: u32 = 12;
pub const MIN_RATE_HZ: f32 = 0.01;
pub const MAX_RATE_HZ: f32 = 10.0;
/// Geometric centre of the sweep.
pub const CENTRE_HZ: f32 = 800.0;
/// How far the sweep goes either way from the centre at full depth.
pub const MAX_SWEEP_OCTAVES: f32 = 2.5;
/// Feedback at the end of the control. Short of 1, where the peaks would
/// ring for ever.
pub const MAX_FEEDBACK: f32 = 0.9;

const CONTROL_PERIOD: u32 = 16;
/// Time constant of each of the two lowpasses a control goes through. A
/// move is nine tenths done after 16 ms and within a millionth after 67.
const SMOOTH_S: f64 = 0.004;
/// The same for the depth, which moves the notches themselves.
const DEPTH_SMOOTH_S: f64 = 0.010;
/// The sweep stays below this part of the sample rate.
const HIGHEST: f32 = 0.45;
/// A glide this close to its end is put on it.
const ARRIVED: f64 = glide_mod.ARRIVED;
/// The coefficient never leaves this, whatever is done to the controls: a
/// stage is a rotation only for |a| < 1.
const COEFF_LIMIT: f64 = 0.9999;

/// Left and right, in double precision. Everything between the input and
/// the output of the phaser is: with the sweep low, a stage holds twenty
/// times the level of the signal and gives it back over hundreds of
/// samples, and what single precision rounds off on the way stays in the
/// loop. (The rule of the engine: double precision for filter states,
/// single for everything else.)
const V2 = @Vector(2, f64);

inline fn splat(value: f64) V2 {
    return @splat(value);
}

/// Multiply and add in one step where the processor has that: one rounding
/// instead of two, and half the wait in the chains from stage to stage.
const fused = switch (builtin.cpu.arch) {
    .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .fma),
    .aarch64 => true,
    else => false,
};

inline fn mul_add(a: V2, b: V2, c: V2) V2 {
    return if (fused) @mulAdd(V2, a, b, c) else a * b + c;
}

/// Frequency of the sweep for an LFO value from -1 to 1.
pub fn sweep_hz(lfo: f64, depth: f64) f64 {
    return @as(f64, CENTRE_HZ) * @exp2(depth * MAX_SWEEP_OCTAVES * lfo);
}

/// Coefficient of a first-order allpass that turns the phase by a quarter
/// turn at `hz`: (t - 1)/(t + 1) with t = tan(pi hz / sr), which is the
/// tangent of that angle less an eighth of a turn.
pub fn allpass_coefficient(hz: f64, sample_rate: f64) f64 {
    return @tan(std.math.pi * @min(hz, HIGHEST * sample_rate) / sample_rate - std.math.pi / 4.0);
}

/// How much of stage `stage` is in the chain for a stage count of `stages`.
/// A stage comes in on an S-curve: where one stage has arrived and the next
/// sets off, neither is moving, so a turn of the knob has no kink there.
pub fn stage_share(stages: f64, stage: usize) f64 {
    const part = std.math.clamp(stages - @as(f64, @floatFromInt(stage)), 0.0, 1.0);
    return part * part * (3.0 - 2.0 * part);
}

/// A control behind two lowpasses in a row (see utilities/glide.zig for
/// why two).
const Smoothed = glide_mod.TwoPole(f64);

pub const Phaser = struct {
    const Self = @This();

    // What the controls say.
    rate_hz: f32,
    depth: f32,
    stages: f32,
    mix: f32,
    /// -MAX_FEEDBACK to MAX_FEEDBACK.
    feedback: f32,

    // Where the signal is.
    /// What each stage holds, left and right.
    held: [MAX_STAGES]V2,
    coeff: V2,
    /// Change of the coefficient from this sample to the next, and the
    /// change of that change: the coefficient moves on a parabola.
    coeff_step: V2,
    coeff_bend: V2,
    /// The coefficient one control step ago.
    coeff_before: V2,
    /// 0 is plain wire, 1 the allpass.
    share: [MAX_STAGES]f64,
    share_step: [MAX_STAGES]f64,
    /// The first `full` stages are entirely in and stay there.
    full: u32,
    /// Stages from here on are plain wire and are not computed.
    top: u32,
    /// Some stage is on its way in or out.
    stages_moving: bool,
    /// The stage count, smoothed, at the last control step.
    count: Smoothed,
    /// Mix in the signal right now, its change per sample, and where the
    /// smoothed control was at the last control step.
    amount: f64,
    amount_step: f64,
    amount_goal: Smoothed,
    /// The same for the feedback.
    loop: f64,
    loop_step: f64,
    loop_goal: Smoothed,
    /// How much of the input the filters are fed: 0 when the phaser wakes,
    /// 1 soon after.
    onset: f64,
    onset_step: f64,
    onset_goal: Smoothed,
    depth_now: Smoothed,
    /// The share of the way a lowpass goes in one control step, for the
    /// controls and for the depth.
    alpha: f64,
    alpha_depth: f64,
    /// The LFO of the left channel as a point on the unit circle (sine,
    /// cosine), and what turns it on by one control step. Turning a point
    /// costs four multiplications; a sine and a cosine cost a hundred.
    lfo: [2]f64,
    turn: [2]f64,
    /// Rate and sample rate the turn was worked out for.
    turn_rate: f32,
    turn_sample_rate: f32,
    countdown: u32,

    pub fn init() Self {
        return .{
            .rate_hz = 0.4,
            .depth = 0.5,
            .stages = 4.0,
            .mix = 0.0,
            .feedback = 0.0,
            .held = [_]V2{splat(0.0)} ** MAX_STAGES,
            .coeff = splat(0.0),
            .coeff_step = splat(0.0),
            .coeff_bend = splat(0.0),
            .coeff_before = splat(0.0),
            .share = [_]f64{0.0} ** MAX_STAGES,
            .share_step = [_]f64{0.0} ** MAX_STAGES,
            .full = 0,
            .top = 0,
            .stages_moving = false,
            .count = .{},
            .amount = 0.0,
            .amount_step = 0.0,
            .amount_goal = .{},
            .loop = 0.0,
            .loop_step = 0.0,
            .loop_goal = .{},
            .onset = 0.0,
            .onset_step = 0.0,
            .onset_goal = .{},
            .depth_now = .{ .first = 0.5, .now = 0.5 },
            .alpha = 1.0,
            .alpha_depth = 1.0,
            .lfo = .{ 0.0, 1.0 },
            .turn = .{ 0.0, 1.0 },
            .turn_rate = 0.0,
            .turn_sample_rate = 0.0,
            .countdown = 0,
        };
    }

    pub fn set_rate(self: *Self, hz: f32) void {
        self.rate_hz = if (hz == hz) std.math.clamp(hz, MIN_RATE_HZ, MAX_RATE_HZ) else MIN_RATE_HZ;
    }

    pub fn set_depth(self: *Self, depth: f32) void {
        self.depth = if (depth == depth) std.math.clamp(depth, 0.0, 1.0) else 0.0;
    }

    /// Any number from 2 to 12. Between two whole numbers the next stage is
    /// part of the way in.
    pub fn set_stages(self: *Self, stages: f32) void {
        self.stages = if (stages == stages) std.math.clamp(stages, MIN_STAGES, @as(f32, MAX_STAGES)) else MIN_STAGES;
    }

    pub fn set_mix(self: *Self, mix: f32) void {
        self.mix = if (mix == mix) std.math.clamp(mix, 0.0, 1.0) else 0.0;
    }

    /// -1 to 1; the ends are a feedback of -MAX_FEEDBACK and MAX_FEEDBACK.
    /// Above zero the peaks between the notches sharpen, below zero the
    /// notches themselves narrow.
    pub fn set_feedback(self: *Self, amount: f32) void {
        self.feedback = if (amount == amount) std.math.clamp(amount, -1.0, 1.0) * MAX_FEEDBACK else 0.0;
    }

    /// True when the phaser is out of the signal: the mix is at zero and has
    /// arrived there. `process_stereo` leaves its input alone then.
    pub fn is_idle(self: *const Self) bool {
        return self.mix == 0.0 and self.amount == 0.0;
    }

    /// Start from rest: nothing held in the filters, the sweep at its
    /// start, every control where it is set. What the filters are fed
    /// fades in from nothing.
    pub fn wake(self: *Self, sample_rate: f32) void {
        self.held = [_]V2{splat(0.0)} ** MAX_STAGES;
        self.depth_now.put(self.depth);
        self.count.put(self.stages);
        for (&self.share, &self.share_step, 0..) |*share, *step, stage| {
            share.* = stage_share(self.stages, stage);
            step.* = 0.0;
        }
        self.sort_stages();
        self.amount = self.mix;
        self.amount_step = 0.0;
        self.amount_goal.put(self.mix);
        self.onset = 0.0;
        self.onset_step = 0.0;
        self.onset_goal.put(0.0);
        self.loop = self.feedback;
        self.loop_step = 0.0;
        self.loop_goal.put(self.feedback);
        self.restart_sweep(sample_rate);
    }

    /// After `wake`, when nothing sounds: the filters are fed everything
    /// from the first sample. With no sound there is no onset they could
    /// ring with, and the next sound has the phaser from its start.
    pub fn feed_at_once(self: *Self) void {
        self.onset = 1.0;
        self.onset_step = 0.0;
        self.onset_goal.put(1.0);
    }

    /// The sweep from its start, as at power-up: two takes after a System
    /// Reset sweep alike (#513).
    pub fn reset_motion(self: *Self, sample_rate: f32) void {
        self.restart_sweep(sample_rate);
    }

    /// Put the sweep at its start, as if it had been running all along: the
    /// control step before this one is where the sweep was then. (With
    /// nothing behind it the first parabola would set off at half the speed
    /// of the sweep, and the filters would ring with the difference.)
    fn restart_sweep(self: *Self, sample_rate: f32) void {
        self.set_turn(sample_rate);
        self.lfo = .{ 0.0, 1.0 };
        // One step back: the turn the other way round.
        self.coeff_before = self.coefficients_at(.{ -self.turn[0], self.turn[1] }, sample_rate);
        self.coeff = self.coefficients_at(self.lfo, sample_rate);
        self.coeff_step = splat(0.0);
        self.coeff_bend = splat(0.0);
        self.countdown = 0;
    }

    /// Work out what turns the LFO on by one control step and how far the
    /// lowpasses go in one, if rate or sample rate are not what they were
    /// worked out for.
    fn set_turn(self: *Self, sample_rate: f32) void {
        if (self.rate_hz == self.turn_rate and sample_rate == self.turn_sample_rate) return;
        const period: f64 = @floatFromInt(CONTROL_PERIOD);
        self.alpha = glide_mod.alpha(f64, period, SMOOTH_S, sample_rate);
        self.alpha_depth = glide_mod.alpha(f64, period, DEPTH_SMOOTH_S, sample_rate);
        // The rate widened first: worked out in single precision, the
        // sweep would run a ten-millionth off its rate.
        const angle = 2.0 * std.math.pi * @as(f64, self.rate_hz) * period / sample_rate;
        self.turn = .{ @sin(angle), @cos(angle) };
        self.turn_rate = self.rate_hz;
        self.turn_sample_rate = sample_rate;
    }

    /// Which stages are entirely in, which are in at all, and whether any
    /// is moving.
    fn sort_stages(self: *Self) void {
        var full: u32 = 0;
        var top: u32 = 0;
        var moving = false;
        var leading = true;
        for (self.share, self.share_step, 0..) |share, step, stage| {
            if (step != 0.0) moving = true;
            if (leading and share == 1.0 and step == 0.0) {
                full = @intCast(stage + 1);
            } else {
                leading = false;
            }
            if (share != 0.0 or step != 0.0) top = @intCast(stage + 1);
        }
        self.full = full;
        self.top = top;
        self.stages_moving = moving;
    }

    /// Left and right coefficient with the LFO of the left channel at
    /// `lfo` (sine, cosine).
    fn coefficients_at(self: *const Self, lfo: [2]f64, sample_rate: f32) V2 {
        // The right channel is a quarter of a cycle behind:
        // sin(x - pi/2) = -cos(x).
        return .{
            allpass_coefficient(sweep_hz(lfo[0], self.depth_now.now), sample_rate),
            allpass_coefficient(sweep_hz(-lfo[1], self.depth_now.now), sample_rate),
        };
    }

    /// The change per sample that takes `now` to where the smoothed control
    /// is one control step from here. A control that has arrived is put on
    /// its value exactly.
    inline fn glide(now: *f64, goal: *Smoothed, target: f64, alpha: f64, period: f64) f64 {
        const next = goal.step(target, alpha);
        if (next == target and @abs(target - now.*) <= ARRIVED) now.* = target;
        return (next - now.*) / period;
    }

    /// Work out where everything is heading over the next CONTROL_PERIOD
    /// samples.
    fn control(self: *Self, sample_rate: f32) void {
        const period: f64 = @floatFromInt(CONTROL_PERIOD);
        self.set_turn(sample_rate);

        self.amount_step = glide(&self.amount, &self.amount_goal, self.mix, self.alpha, period);
        self.loop_step = glide(&self.loop, &self.loop_goal, self.feedback, self.alpha, period);
        self.onset_step = glide(&self.onset, &self.onset_goal, 1.0, self.alpha, period);

        // The stages only need looking at while the count is on its way or
        // one of them still moves.
        if (self.stages_moving or self.count.now != self.stages) {
            const count = self.count.step(self.stages, self.alpha);
            for (&self.share, &self.share_step, &self.held, 0..) |*share, *step, *held, stage| {
                const next = stage_share(count, stage);
                if (@abs(next - share.*) <= ARRIVED) share.* = next;
                step.* = (next - share.*) / period;
                // A stage that has left the chain forgets what it held.
                if (share.* == 0.0 and next == 0.0) held.* = splat(0.0);
            }
            self.sort_stages();
        }

        _ = self.depth_now.step(self.depth, self.alpha_depth);

        // Turn the LFO on by one step and pull it back onto the circle
        // (the turn is exact, the rounding of it is not).
        const sine = self.lfo[0] * self.turn[1] + self.lfo[1] * self.turn[0];
        const cosine = self.lfo[1] * self.turn[1] - self.lfo[0] * self.turn[0];
        const onto = 1.5 - 0.5 * (sine * sine + cosine * cosine);
        self.lfo = .{ sine * onto, cosine * onto };

        // The parabola through where the coefficient was a step ago, where
        // it is, and where it has to be a step from now:
        //   a(s) = now + (next - before)/2 s + (next - 2 now + before)/2 s²
        // taken in steps of s = 1/period. A straight line would cut the
        // bend of the sweep short by an eighth of that last term.
        const next = self.coefficients_at(self.lfo, sample_rate);
        const h = splat(1.0 / period);
        const slope = (next - self.coeff_before) * splat(0.5);
        const curve = (next - splat(2.0) * self.coeff + self.coeff_before) * splat(0.5);
        self.coeff_step = (slope + curve * h) * h;
        self.coeff_bend = splat(2.0) * curve * h * h;
        self.coeff_before = self.coeff;

        self.countdown = CONTROL_PERIOD;
    }

    /// A stereo block in place, of any length.
    pub fn process_stereo(self: *Self, left: []f32, right: []f32, sample_rate: f32) void {
        std.debug.assert(left.len == right.len);
        if (self.is_idle()) return;
        var position: usize = 0;
        while (position < left.len) {
            if (self.countdown == 0) self.control(sample_rate);
            const count: usize = @min(self.countdown, left.len - position);
            const l = left[position..][0..count];
            const r = right[position..][0..count];
            // One loop for every number of whole stages, with and without
            // the feedback loop: the stages are then straight-line code
            // with what they hold in registers.
            const looped = self.loop != 0.0 or self.loop_step != 0.0;
            switch (self.full) {
                inline 0...MAX_STAGES => |whole| if (looped) self.run(whole, true, l, r) else self.run(whole, false, l, r),
                else => unreachable,
            }
            self.countdown -= @intCast(count);
            position += count;
        }
    }

    /// Samples between two control steps: `whole` stages entirely in, the
    /// ones from there to `top` part of the way.
    fn run(self: *Self, comptime whole: u32, comptime looped: bool, left: []f32, right: []f32) void {
        const one = splat(1.0);
        // What moves from sample to sample, out of the object: the output
        // is written through pointers, and for all the compiler knows they
        // point here.
        var coeff = self.coeff;
        var coeff_step = self.coeff_step;
        const coeff_bend = self.coeff_bend;
        var amount = self.amount;
        const amount_step = self.amount_step;
        var k = self.loop;
        const k_step = self.loop_step;
        var onset = self.onset;
        const onset_step = self.onset_step;
        var held: [whole]V2 = self.held[0..whole].*;
        const top = self.top;
        const moving = self.stages_moving;

        for (left, right) |*l, *r| {
            coeff += coeff_step;
            coeff_step += coeff_bend;
            amount += amount_step;
            k += k_step;
            onset += onset_step;
            if (moving) {
                for (self.share[whole..top], self.share_step[whole..top]) |*share, step| share.* += step;
            }

            const a = @min(@max(coeff, splat(-COEFF_LIMIT)), splat(COEFF_LIMIT));
            // From a in every sample, so that the stage is a rotation
            // exactly, not only at the control steps.
            const c = @sqrt((one - a) * (one + a));
            const dry = V2{ l.*, r.* };
            // What the filters are fed, and what the output gives up of the
            // dry signal in exchange.
            const fed = dry * splat(onset);

            // What each whole stage gives back of what it holds.
            var back: [whole]V2 = undefined;
            inline for (0..whole) |stage| back[stage] = c * held[stage];

            // What goes into the chain. Without feedback that is what is
            // fed; with it, the loop is solved for this sample: the chain
            // is v = gain u + carried, and u = fed + k v. The gain comes
            // from the coefficients alone, so the division does not wait
            // for the signal.
            var x = fed;
            if (looped) {
                var gain = one;
                var carried = splat(0.0);
                inline for (0..whole) |stage| {
                    carried = mul_add(a, carried, back[stage]);
                    gain *= a;
                }
                for (whole..top) |stage| {
                    const share = splat(self.share[stage]);
                    const through = one - share * (one - a);
                    carried = mul_add(through, carried, share * c * self.held[stage]);
                    gain *= through;
                }
                const kv = splat(k);
                x = mul_add(kv, carried, fed) * (one / (one - kv * gain));
            }

            inline for (0..whole) |stage| {
                const y = mul_add(a, x, back[stage]);
                held[stage] = mul_add(c, x, -(a * held[stage]));
                x = y;
            }
            for (whole..top) |stage| {
                const was = self.held[stage];
                const y = mul_add(a, x, c * was);
                self.held[stage] = mul_add(c, x, -(a * was));
                x += splat(self.share[stage]) * (y - x);
            }

            // dry (1 - m (1 + k)/2) + v m (1 - k²)/2 once the filters are fed
            // everything; until then the dry signal is only given up as far
            // as they are fed.
            const half_mix = 0.5 * amount;
            const effect = mul_add(x, splat(1.0 - k * k), fed * splat(-(1.0 + k)));
            const out = mul_add(effect, splat(half_mix), dry);
            l.* = @floatCast(out[0]);
            r.* = @floatCast(out[1]);
        }

        self.coeff = coeff;
        self.coeff_step = coeff_step;
        self.amount = amount;
        self.loop = k;
        self.onset = onset;
        self.held[0..whole].* = held;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

const TEST_RATE: f32 = 48_000.0;
const Complex = std.math.Complex(f64);

/// A phaser that has been on long enough for everything to have arrived,
/// with nothing held in its filters.
fn settled(stages: f32, depth: f32, rate: f32, mix: f32, feedback: f32, sample_rate: f32) Phaser {
    var phaser = Phaser.init();
    phaser.set_stages(stages);
    phaser.set_depth(depth);
    phaser.set_rate(rate);
    phaser.set_mix(mix);
    phaser.set_feedback(feedback);
    phaser.wake(sample_rate);
    var silence_l = [_]f32{0.0} ** BLOCK_SIZE;
    var silence_r = [_]f32{0.0} ** BLOCK_SIZE;
    const blocks: usize = @intFromFloat(0.1 * sample_rate / @as(f32, BLOCK_SIZE));
    for (0..blocks) |_| phaser.process_stereo(&silence_l, &silence_r, sample_rate);
    // Back to the start of the sweep, so that a run after this is the same
    // whatever the rate was.
    phaser.restart_sweep(sample_rate);
    return phaser;
}

/// The response of the left channel to one sample of 1, `out.len` samples.
fn impulse_response(phaser: *Phaser, sample_rate: f32, out: []f32) void {
    const allocator = std.testing.allocator;
    const right = allocator.alloc(f32, out.len) catch unreachable;
    defer allocator.free(right);
    @memset(out, 0.0);
    @memset(right, 0.0);
    out[0] = 1.0;
    var position: usize = 0;
    while (position < out.len) : (position += BLOCK_SIZE) {
        const len = @min(BLOCK_SIZE, out.len - position);
        phaser.process_stereo(out[position..][0..len], right[position..][0..len], sample_rate);
    }
}

/// What a response does to a sine of `hz`.
fn response_at(response: []const f32, hz: f64, sample_rate: f64) Complex {
    const step = -2.0 * std.math.pi * hz / sample_rate;
    var sum = Complex.init(0.0, 0.0);
    for (response, 0..) |value, n| {
        const angle = step * @as(f64, @floatFromInt(n));
        sum.re += value * @cos(angle);
        sum.im += value * @sin(angle);
    }
    return sum;
}

/// The chain alone at `hz`: the product of its stages, each as far in as
/// the stage count says.
fn chain_at(a: f64, stages: f32, hz: f64, sample_rate: f64) Complex {
    const angle = -2.0 * std.math.pi * hz / sample_rate;
    const z1 = Complex.init(@cos(angle), @sin(angle));
    const allpass = Complex.init(a, 0.0).add(z1).div(Complex.init(1.0, 0.0).add(z1.mul(Complex.init(a, 0.0))));
    var chain = Complex.init(1.0, 0.0);
    for (0..MAX_STAGES) |stage| {
        const share: f64 = stage_share(stages, stage);
        chain = chain.mul(Complex.init(1.0 - share, 0.0).add(allpass.mul(Complex.init(share, 0.0))));
    }
    return chain;
}

/// What the phaser should do to a sine of `hz` with the sweep at rest on
/// the centre: dry and wet weighted, the loop closed without delay.
fn predicted_at(stages: f32, mix: f64, k: f64, hz: f64, sample_rate: f32) Complex {
    const a: f64 = allpass_coefficient(CENTRE_HZ, sample_rate);
    const chain = chain_at(a, stages, hz, sample_rate);
    const looped = chain.div(Complex.init(1.0, 0.0).sub(chain.mul(Complex.init(k, 0.0))));
    return Complex.init(1.0 - 0.5 * mix * (1.0 + k), 0.0).add(looped.mul(Complex.init(0.5 * mix * (1.0 - k * k), 0.0)));
}

/// Frequency of notch `index` of a chain of `stages` whole stages at rest
/// on the centre: tan(pi f / sr) = tan(pi centre / sr) * tan(pi (2 index + 1) / (2 stages)).
fn notch_hz(stages: u32, index: u32, sample_rate: f32) f64 {
    const a = allpass_coefficient(CENTRE_HZ, sample_rate);
    const centre = (1.0 + a) / (1.0 - a);
    const turn = std.math.pi * @as(f64, @floatFromInt(2 * index + 1)) / @as(f64, @floatFromInt(2 * stages));
    return std.math.atan(centre * @tan(turn)) * sample_rate / std.math.pi;
}

test "phaser at a mix of zero is the input, bit for bit" {
    var phaser = Phaser.init();
    phaser.set_depth(1.0);
    phaser.set_stages(12.0);
    phaser.set_feedback(1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (&l, &r, 0..) |*left, *right, i| {
        left.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
        right.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
    }
    const want_l = l;
    const want_r = r;
    phaser.process_stereo(&l, &r, TEST_RATE);
    try std.testing.expectEqualSlices(f32, &want_l, &l);
    try std.testing.expectEqualSlices(f32, &want_r, &r);
    try std.testing.expect(phaser.is_idle());
}

test "the sweep is exponential around its centre" {
    const centre: f64 = CENTRE_HZ;
    try std.testing.expectApproxEqRel(centre, sweep_hz(0.0, 1.0), 1e-12);
    try std.testing.expectApproxEqRel(centre, sweep_hz(1.0, 0.0), 1e-12);
    const low = sweep_hz(-1.0, 1.0);
    const high = sweep_hz(1.0, 1.0);
    try std.testing.expectApproxEqRel(@as(f64, 141.42), low, 1e-4);
    try std.testing.expectApproxEqRel(@as(f64, 4525.5), high, 1e-4);
    // Equal steps of the LFO are equal intervals: the centre is the
    // geometric mean of any two points opposite each other.
    try std.testing.expectApproxEqRel(centre * centre, low * high, 1e-12);
    try std.testing.expectApproxEqRel(centre * centre, sweep_hz(-0.3, 0.7) * sweep_hz(0.3, 0.7), 1e-12);
}

test "the response is what the arithmetic says, in level and in phase" {
    // Whole and part stages, feedback of either sign up to its limit, part
    // and full mix, three sample rates: the impulse response, taken apart
    // at 40 frequencies from 20 Hz to 18 kHz, against the closed form.
    const allocator = std.testing.allocator;
    const Setting = struct { stages: f32, feedback: f32, mix: f32 };
    const settings = [_]Setting{
        .{ .stages = 2.0, .feedback = 0.0, .mix = 1.0 },
        .{ .stages = 4.0, .feedback = 0.0, .mix = 1.0 },
        .{ .stages = 4.0, .feedback = 0.78, .mix = 1.0 },
        .{ .stages = 4.0, .feedback = -0.78, .mix = 1.0 },
        .{ .stages = 4.0, .feedback = 1.0, .mix = 0.4 },
        .{ .stages = 3.0, .feedback = 0.5, .mix = 1.0 },
        .{ .stages = 4.5, .feedback = -1.0, .mix = 1.0 },
        .{ .stages = 7.5, .feedback = 0.6, .mix = 0.7 },
        .{ .stages = 12.0, .feedback = 0.0, .mix = 1.0 },
        .{ .stages = 12.0, .feedback = 0.78, .mix = 1.0 },
        .{ .stages = 12.0, .feedback = -1.0, .mix = 1.0 },
    };
    var worst: f64 = 0.0;
    var loudest: f64 = 0.0;
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0 }) |sample_rate| {
        // Half a second, for the slowest peak to ring out (twelve stages at
        // the limit of the feedback); cut short, the closed form would not
        // be met.
        const length: usize = @intFromFloat(sample_rate * 0.5);
        const response = try allocator.alloc(f32, length);
        defer allocator.free(response);
        for (settings) |setting| {
            // The long responses of every setting at every rate would take
            // minutes without optimization; the other two rates get three.
            if (sample_rate != TEST_RATE and setting.stages != 4.0) continue;
            var phaser = settled(setting.stages, 0.0, 1.0, setting.mix, setting.feedback, sample_rate);
            impulse_response(&phaser, sample_rate, response);
            const k: f64 = setting.feedback * MAX_FEEDBACK;
            for (0..40) |index| {
                const hz = 20.0 * std.math.pow(f64, 900.0, @as(f64, @floatFromInt(index)) / 39.0);
                const measured = response_at(response, hz, sample_rate);
                const predicted = predicted_at(setting.stages, setting.mix, k, hz, sample_rate);
                const off = measured.sub(predicted).magnitude();
                worst = @max(worst, off);
                loudest = @max(loudest, measured.magnitude());
                std.testing.expect(off < 2.0e-3) catch |err| {
                    std.debug.print("\n{d} stages, feedback {d}, mix {d} at {d} Hz, {d:.1} Hz: ({d:.5}, {d:.5}i), should be ({d:.5}, {d:.5}i)\n", .{
                        setting.stages, setting.feedback, setting.mix,  sample_rate,  hz,
                        measured.re,    measured.im,      predicted.re, predicted.im,
                    });
                    return err;
                };
            }
        }
    }
    std.debug.print("\n[WP-044] phaser response against the closed form: worst difference {e:.1}, largest gain {d:.5}\n", .{ worst, loudest });
    // No frequency is louder than without the phaser.
    try std.testing.expect(loudest <= 1.0005);
}

test "the notches are complete at any feedback, a constant passes at its level" {
    for ([_]f32{ -0.78, 0.0, 0.78 }) |feedback| {
        for ([_]u32{ 2, 4, 6, 12 }) |stages| {
            const k: f64 = feedback * MAX_FEEDBACK;
            var index: u32 = 0;
            while (index < stages / 2) : (index += 1) {
                const hz = notch_hz(stages, index, TEST_RATE);
                const gain = predicted_at(@floatFromInt(stages), 1.0, k, hz, TEST_RATE).magnitude();
                try std.testing.expect(gain < 1.0e-6);
            }
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), predicted_at(@floatFromInt(stages), 1.0, k, 0.0, TEST_RATE).magnitude(), 1.0e-9);
        }
    }
    // And measured, on a sine held for half a second at each notch of four
    // stages: what is left is 60 dB down.
    for ([_]f32{ -0.78, 0.0, 0.78 }) |feedback| {
        for (0..2) |index| {
            const hz = notch_hz(4, @intCast(index), TEST_RATE);
            var phaser = settled(4.0, 0.0, 1.0, 1.0, feedback, TEST_RATE);
            var in_sum: f64 = 0.0;
            var out_sum: f64 = 0.0;
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..188) |block| {
                for (&l, &r, 0..) |*left, *right, i| {
                    const t: f64 = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / TEST_RATE;
                    left.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * hz * t));
                    right.* = left.*;
                }
                const dry = l;
                phaser.process_stereo(&l, &r, TEST_RATE);
                // The first half is the filters filling up.
                if (block >= 94) {
                    for (dry, l) |d, o| {
                        in_sum += @as(f64, d) * d;
                        out_sum += @as(f64, o) * o;
                    }
                }
            }
            const left_over = 10.0 * @log10(out_sum / in_sum + 1e-30);
            std.testing.expect(left_over < -60.0) catch |err| {
                std.debug.print("\nfeedback {d}: the notch at {d:.1} Hz leaves {d:.1} dB\n", .{ feedback, hz, left_over });
                return err;
            };
        }
    }
}

test "the sweep moves the notch between its ends" {
    // Two stages have one notch, at the frequency of the sweep itself. A
    // sweep at full depth passes 300 Hz and 2 kHz; with the sweep at rest
    // neither is touched by more than the skirt of the notch at 800 Hz.
    for ([_]f64{ 300.0, 2000.0 }) |hz| {
        var moving = settled(2.0, 1.0, 2.0, 1.0, 0.0, TEST_RATE);
        var lowest: f64 = 0.0;
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        // One second, in blocks; the quietest block is the notch passing.
        for (0..375) |block| {
            var sum: f64 = 0.0;
            for (&l, &r, 0..) |*left, *right, i| {
                const t: f64 = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / TEST_RATE;
                left.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * hz * t));
                right.* = left.*;
            }
            moving.process_stereo(&l, &r, TEST_RATE);
            for (l) |out| sum += @as(f64, out) * out;
            lowest = @min(lowest, 10.0 * @log10(sum / @as(f64, BLOCK_SIZE) / 0.125 + 1e-30));
        }
        const at_rest = 20.0 * @log10(predicted_at(2.0, 1.0, 0.0, hz, TEST_RATE).magnitude());
        std.testing.expect(lowest < -20.0 and at_rest > -6.0) catch |err| {
            std.debug.print("\n{d} Hz: quietest block {d:.1} dB while sweeping, {d:.1} dB at rest\n", .{ hz, lowest, at_rest });
            return err;
        };
    }
}

test "a sound on one side stays on its side" {
    var phaser = settled(6.0, 1.0, 3.0, 1.0, 0.8, TEST_RATE);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var energy: f64 = 0.0;
    for (0..200) |block| {
        for (&l, &r, 0..) |*left, *right, i| {
            left.* = @sin(@as(f32, @floatFromInt(block * BLOCK_SIZE + i)) * 0.07) * 0.5;
            right.* = 0.0;
        }
        phaser.process_stereo(&l, &r, TEST_RATE);
        for (l, r) |left, right| {
            energy += @as(f64, left) * left;
            try std.testing.expectEqual(@as(f32, 0.0), right);
        }
    }
    try std.testing.expect(energy > 1.0);
}

test "the effect is still there in a mono sum, and nothing gets louder" {
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const random = prng.random();
    var phaser = settled(4.0, 1.0, 0.7, 1.0, 0.0, TEST_RATE);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var in_sum: f64 = 0.0;
    var out_sum: f64 = 0.0;
    var mono_sum: f64 = 0.0;
    var changed_sum: f64 = 0.0;
    // Noise with its weight below 3 kHz, where the sweep is; four seconds,
    // several cycles of the sweep.
    var low: f32 = 0.0;
    for (0..1500) |_| {
        for (&l, &r) |*left, *right| {
            low += 0.33 * ((random.float(f32) - 0.5) - low);
            left.* = 1.5 * low;
            right.* = left.*;
        }
        const dry = l;
        phaser.process_stereo(&l, &r, TEST_RATE);
        for (dry, l, r) |d, left, right| {
            const mono = 0.5 * (left + right);
            in_sum += @as(f64, d) * d;
            out_sum += 0.5 * (@as(f64, left) * left + @as(f64, right) * right);
            mono_sum += @as(f64, mono) * mono;
            changed_sum += @as(f64, mono - d) * (mono - d);
        }
    }
    const level = 10.0 * @log10(out_sum / in_sum);
    const mono = 10.0 * @log10(mono_sum / in_sum);
    const changed = 10.0 * @log10(changed_sum / in_sum);
    std.debug.print("\n[WP-044] phaser on noise below 3 kHz: level {d:.2} dB, mono sum {d:.2} dB, the mono sum differs from dry by {d:.2} dB\n", .{ level, mono, changed });
    // Notches take something away and nothing is added.
    try std.testing.expect(level < 0.0 and level > -6.0);
    // The two sides sweep a quarter cycle apart; their sum must not fall
    // apart.
    try std.testing.expect(mono < 0.0 and mono > level - 3.0);
    // And the effect is in the mono sum: with +wet on one side and -wet on
    // the other it would be the dry signal again, and nothing would differ.
    try std.testing.expect(changed > -10.0);
}

/// The sharpest bend (second difference) in the left channel of a sine of
/// 1 kHz while `during(phaser, block)` moves controls, and the sharpest bend
/// of that sine itself. A step of any size is a bend of that size; a sweep
/// only shifts the pitch a little, and the bend with its square.
fn sharpest_bends(phaser: *Phaser, comptime during: fn (*Phaser, usize) void, blocks: usize) [2]f32 {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var last_dry = [2]f32{ 0.0, 0.0 };
    var sharpest: f32 = 0.0;
    var sharpest_dry: f32 = 0.0;
    for (0..blocks) |block| {
        during(phaser, block);
        for (&l, &r, 0..) |*left, *right, i| {
            const t: f64 = @as(f64, @floatFromInt(block * BLOCK_SIZE + i)) / TEST_RATE;
            left.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 1000.0 * t));
            right.* = left.*;
        }
        for (l) |dry| {
            if (block > 0) sharpest_dry = @max(sharpest_dry, @abs(dry - 2.0 * last_dry[0] + last_dry[1]));
            last_dry[1] = last_dry[0];
            last_dry[0] = dry;
        }
        phaser.process_stereo(&l, &r, TEST_RATE);
        for (l) |out| {
            if (block > 0) sharpest = @max(sharpest, @abs(out - 2.0 * last[0] + last[1]));
            last[1] = last[0];
            last[0] = out;
        }
    }
    return .{ sharpest, sharpest_dry };
}

test "switching the phaser in and out makes no step, and it rests at zero" {
    var phaser = Phaser.init();
    phaser.set_stages(6.0);
    phaser.set_depth(1.0);
    phaser.set_rate(1.0);
    phaser.set_feedback(0.7);
    const bends = sharpest_bends(&phaser, struct {
        fn during(p: *Phaser, block: usize) void {
            if (block == 20 or block == 220) {
                p.set_mix(1.0);
                p.wake(TEST_RATE);
            }
            if (block == 120) p.set_mix(0.0);
        }
    }.during, 300);
    std.debug.print("\n[WP-044] phaser switched on, off and on under a 1 kHz sine: sharpest bend {d:.5}, {d:.5} in the sine itself\n", .{ bends[0], bends[1] });
    // Nothing is louder than dry and the sweep shifts the pitch by a few
    // percent at most. A switch that stepped by a hundredth of the
    // amplitude would already double the bend.
    try std.testing.expect(bends[0] <= bends[1] * 1.5);

    var resting = Phaser.init();
    resting.set_mix(1.0);
    resting.wake(TEST_RATE);
    var l = [_]f32{0.25} ** BLOCK_SIZE;
    var r = [_]f32{0.25} ** BLOCK_SIZE;
    for (0..20) |_| resting.process_stereo(&l, &r, TEST_RATE);
    try std.testing.expect(!resting.is_idle());
    resting.set_mix(0.0);
    var blocks: usize = 0;
    while (!resting.is_idle() and blocks < 100) : (blocks += 1) resting.process_stereo(&l, &r, TEST_RATE);
    // Within a millionth of zero after 67 ms: 25 blocks at 48 kHz.
    try std.testing.expect(blocks >= 22 and blocks <= 30);
    l = [_]f32{0.25} ** BLOCK_SIZE;
    r = [_]f32{-0.125} ** BLOCK_SIZE;
    resting.process_stereo(&l, &r, TEST_RATE);
    try std.testing.expectEqual(@as(f32, 0.25), l[0]);
    try std.testing.expectEqual(@as(f32, -0.125), r[BLOCK_SIZE - 1]);
}

/// Energy further than 500 Hz from a tone of `tone_hz`, against the whole,
/// in dB, for one second of signal: the lines of its spectrum are 1 Hz
/// apart, and those within 500 Hz of the tone are summed up one by one
/// (Goertzel). What the whole has beyond them is far from the tone. A tone
/// of a whole number of hertz falls on a line and leaks into no other.
fn far_db(signal: []const f32, tone_hz: usize) f64 {
    std.debug.assert(signal.len == @as(usize, @intFromFloat(TEST_RATE)));
    const count: f64 = @floatFromInt(signal.len);
    var total: f64 = 0.0;
    for (signal) |sample| total += @as(f64, sample) * sample;
    var near: f64 = 0.0;
    var line = tone_hz - 500;
    while (line <= tone_hz + 500) : (line += 1) {
        const twice_cos = 2.0 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(line)) / count);
        var before: f64 = 0.0;
        var last: f64 = 0.0;
        for (signal) |sample| {
            const now = sample + twice_cos * last - before;
            before = last;
            last = now;
        }
        // A line and its mirror image at the negative frequency.
        near += 2.0 * (last * last + before * before - twice_cos * last * before) / count;
    }
    return 10.0 * @log10(@max(total - near, 0.0) / total + 1e-30);
}

test "waking under a tone: the filters are fed gently, nothing rings" {
    // Twelve stages at rest on the centre with strong feedback, a tone of
    // 1 kHz running all the while, the phaser switched on after a quarter
    // of a second and off again at 0.6 s (the second ends as it began: the
    // spectrum treats it as a loop). When it wakes its filters are empty;
    // fed the tone at full level they ring, and the ringing comes through
    // the mix: 57 dB below the tone if the mix is what fades in.
    var phaser = Phaser.init();
    phaser.set_stages(12.0);
    phaser.set_depth(0.0);
    phaser.set_feedback(0.8);
    const allocator = std.testing.allocator;
    const length = 48_000;
    const left = try allocator.alloc(f32, length);
    defer allocator.free(left);
    const right = try allocator.alloc(f32, length);
    defer allocator.free(right);
    for (left, right, 0..) |*l, *r, n| {
        l.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(n)) / TEST_RATE));
        r.* = l.*;
    }
    const plain = far_db(left, 1000);
    var position: usize = 0;
    while (position < length) : (position += BLOCK_SIZE) {
        if (position == 12_032) {
            phaser.set_mix(1.0);
            phaser.wake(TEST_RATE);
        }
        if (position == 28_800) phaser.set_mix(0.0);
        const len = @min(BLOCK_SIZE, length - position);
        phaser.process_stereo(left[position..][0..len], right[position..][0..len], TEST_RATE);
    }
    const woken = far_db(left, 1000);
    std.debug.print("\n[WP-044] phaser switched on and off under a 1 kHz tone: {d:.1} dB of the energy far from the tone ({d:.1} dB in the tone itself)\n", .{ woken, plain });
    try std.testing.expect(phaser.is_idle());
    try std.testing.expect(woken < -75.0);
}

test "turning stages, depth, rate and feedback makes no step" {
    var phaser = settled(4.0, 0.5, 0.2, 1.0, 0.0, TEST_RATE);
    const bends = sharpest_bends(&phaser, struct {
        fn during(p: *Phaser, block: usize) void {
            switch (block) {
                30 => p.set_stages(12.0),
                60 => p.set_feedback(1.0),
                90 => p.set_stages(2.0),
                120 => p.set_depth(1.0),
                150 => p.set_feedback(-1.0),
                180 => p.set_depth(0.0),
                210 => p.set_rate(MAX_RATE_HZ),
                240 => p.set_stages(7.5),
                270 => p.set_feedback(0.0),
                else => {},
            }
        }
    }.during, 320);
    std.debug.print("\n[WP-044] phaser controls jumping under a 1 kHz sine: sharpest bend {d:.5}, {d:.5} in the sine itself\n", .{ bends[0], bends[1] });
    try std.testing.expect(bends[0] <= bends[1] * 1.5);
}

test "the same output whatever the block length" {
    var whole = settled(5.5, 0.8, 3.0, 0.7, 0.6, TEST_RATE);
    var pieces = settled(5.5, 0.8, 3.0, 0.7, 0.6, TEST_RATE);
    var l: [1024]f32 = undefined;
    var r: [1024]f32 = undefined;
    for (&l, &r, 0..) |*left, *right, i| {
        left.* = @sin(@as(f32, @floatFromInt(i)) * 0.05) * 0.4;
        right.* = @sin(@as(f32, @floatFromInt(i)) * 0.031) * 0.3;
    }
    var piece_l = l;
    var piece_r = r;
    var position: usize = 0;
    while (position < l.len) : (position += BLOCK_SIZE) {
        if (position == 512) {
            whole.set_stages(9.0);
            whole.set_feedback(-0.4);
        }
        whole.process_stereo(l[position..][0..BLOCK_SIZE], r[position..][0..BLOCK_SIZE], TEST_RATE);
    }
    position = 0;
    const lengths = [_]usize{ 1, 7, 64, 33, 128, 5, 250, 24 };
    var turn: usize = 0;
    while (position < piece_l.len) : (turn += 1) {
        if (position == 512) {
            pieces.set_stages(9.0);
            pieces.set_feedback(-0.4);
        }
        // Up to the sample where the controls move, so both see the move
        // at the same place.
        const limit = if (position < 512) 512 - position else piece_l.len - position;
        const len = @min(lengths[turn % lengths.len], limit);
        pieces.process_stereo(piece_l[position..][0..len], piece_r[position..][0..len], TEST_RATE);
        position += len;
    }
    try std.testing.expectEqualSlices(f32, &l, &piece_l);
    try std.testing.expectEqualSlices(f32, &r, &piece_r);
}

test "no NaN or Inf at the ends of every control" {
    const nan = std.math.nan(f32);
    const ends = [_][5]f32{
        .{ MIN_RATE_HZ, 0.0, 2.0, 1.0, -1.0 },
        .{ MAX_RATE_HZ, 1.0, 12.0, 1.0, 1.0 },
        .{ 1.0e9, 1.0e9, 1.0e9, 1.0e9, 1.0e9 },
        .{ -1.0e9, -1.0e9, -1.0e9, 0.5, -1.0e9 },
        .{ nan, nan, nan, 1.0, nan },
    };
    for ([_]f32{ 8_000.0, 44_100.0, 192_000.0 }) |sample_rate| {
        for (ends) |end| {
            var phaser = Phaser.init();
            phaser.set_mix(1.0);
            phaser.wake(sample_rate);
            phaser.set_rate(end[0]);
            phaser.set_depth(end[1]);
            phaser.set_stages(end[2]);
            phaser.set_mix(end[3]);
            phaser.set_feedback(end[4]);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..200) |block| {
                for (&l, &r, 0..) |*left, *right, i| {
                    left.* = if ((block + i) % 37 == 0) 1.0 else -0.3;
                    right.* = if ((block + i) % 11 == 0) -1.0 else 0.2;
                }
                phaser.process_stereo(&l, &r, sample_rate);
                for (l, r) |left, right| {
                    try std.testing.expect(std.math.isFinite(left) and std.math.isFinite(right));
                    try std.testing.expect(@abs(left) < 4.0 and @abs(right) < 4.0);
                }
            }
        }
    }
}

test "once the input stops, what the filters hold only falls, whatever the controls do" {
    // The property the rotation form is there for. Twelve stages at the
    // limit of the feedback, either sign; noise for a while, then silence,
    // while rate and depth are thrown from end to end every few samples.
    // In no sample does the energy held go up.
    var prng = std.Random.DefaultPrng.init(0xA11);
    const random = prng.random();
    for ([_]f32{ 1.0, -1.0 }) |feedback| {
        var phaser = settled(12.0, 1.0, MAX_RATE_HZ, 1.0, feedback, TEST_RATE);
        var l: [1]f32 = undefined;
        var r: [1]f32 = undefined;
        var before: f64 = 0.0;
        var at_stop: f64 = 0.0;
        var rises: usize = 0;
        for (0..12_000) |n| {
            if (n % 5 == 0) {
                phaser.set_depth(random.float(f32));
                phaser.set_rate(MIN_RATE_HZ + random.float(f32) * MAX_RATE_HZ);
                // Throw the sweep itself as well: a coefficient anywhere
                // between -1 and 1, from one sample to the next, with
                // whatever movement it had still on it.
                phaser.coeff = .{ 2.0 * random.float(f64) - 1.0, 2.0 * random.float(f64) - 1.0 };
            }
            const sounding = n < 4_000;
            l[0] = if (sounding) random.float(f32) - 0.5 else 0.0;
            r[0] = if (sounding) random.float(f32) - 0.5 else 0.0;
            phaser.process_stereo(&l, &r, TEST_RATE);
            var energy: f64 = 0.0;
            for (phaser.held) |held| energy += held[0] * held[0] + held[1] * held[1];
            if (n == 4_000) at_stop = energy;
            // Rounding is the only way up.
            if (n > 4_000 and energy > before * (1.0 + 1.0e-12) + 1.0e-200) rises += 1;
            before = energy;
        }
        std.debug.print("\n[WP-044] phaser, feedback {d}: energy held rises in {} of 8000 samples after the input stops, falls to {e:.1} of what it was\n", .{ feedback * MAX_FEEDBACK, rises, before / at_stop });
        try std.testing.expectEqual(@as(usize, 0), rises);
        try std.testing.expect(before < at_stop * 1.0e-3);
    }
}

/// The phaser in double precision with the coefficient worked out afresh in
/// every sample, for whole stages and controls at rest. Left channel.
fn exact_left(input: []const f32, out: []f64, stages: usize, depth: f64, rate: f64, k: f64, sample_rate: f64) void {
    var held = [_]f64{0.0} ** MAX_STAGES;
    for (input, out, 0..) |sample, *o, n| {
        const phase = rate * @as(f64, @floatFromInt(n + 1)) / sample_rate;
        const lfo = @sin(2.0 * std.math.pi * phase);
        const hz = @min(@as(f64, CENTRE_HZ) * std.math.pow(f64, 2.0, depth * MAX_SWEEP_OCTAVES * lfo), HIGHEST * sample_rate);
        const t = @tan(std.math.pi * hz / sample_rate);
        const a = (t - 1.0) / (t + 1.0);
        const c = @sqrt((1.0 - a) * (1.0 + a));
        var gain: f64 = 1.0;
        var carried: f64 = 0.0;
        for (held[0..stages]) |h| {
            carried = a * carried + c * h;
            gain *= a;
        }
        var x = (@as(f64, sample) + k * carried) / (1.0 - k * gain);
        for (held[0..stages]) |*h| {
            const y = a * x + c * h.*;
            h.* = c * x - a * h.*;
            x = y;
        }
        o.* = sample * (1.0 - 0.5 * (1.0 + k)) + x * 0.5 * (1.0 - k * k);
    }
}

test "the straight lines between control steps cost nothing that can be heard" {
    // Against the same phaser with an exact coefficient in every sample.
    // Two ordinary settings have to come out where a single-precision
    // output can show no difference any more (its own rounding is 150 dB
    // below this signal; the limit leaves 10 dB). The fastest sweep over
    // the whole range through twelve stages with strong feedback is the
    // most the parabola is ever asked to follow.
    const allocator = std.testing.allocator;
    const length = 48_000;
    const input = try allocator.alloc(f32, length);
    defer allocator.free(input);
    const right = try allocator.alloc(f32, length);
    defer allocator.free(right);
    const exact = try allocator.alloc(f64, length);
    defer allocator.free(exact);
    const left = try allocator.alloc(f32, length);
    defer allocator.free(left);
    var prng = std.Random.DefaultPrng.init(0xBEE);
    const random = prng.random();
    for (input) |*sample| sample.* = random.float(f32) - 0.5;

    const Case = struct { stages: usize, depth: f32, rate: f32, feedback: f32, limit_db: f64 };
    const cases = [_]Case{
        .{ .stages = 4, .depth = 0.5, .rate = 0.5, .feedback = 0.0, .limit_db = -140.0 },
        .{ .stages = 6, .depth = 0.7, .rate = 2.0, .feedback = 0.6, .limit_db = -140.0 },
        .{ .stages = 12, .depth = 1.0, .rate = MAX_RATE_HZ, .feedback = 0.78, .limit_db = -95.0 },
    };
    for (cases) |case| {
        var phaser = settled(@floatFromInt(case.stages), case.depth, case.rate, 1.0, case.feedback, TEST_RATE);
        @memcpy(left, input);
        @memset(right, 0.0);
        var position: usize = 0;
        while (position < length) : (position += BLOCK_SIZE) {
            const len = @min(BLOCK_SIZE, length - position);
            phaser.process_stereo(left[position..][0..len], right[position..][0..len], TEST_RATE);
        }
        exact_left(input, exact, case.stages, case.depth, case.rate, case.feedback * MAX_FEEDBACK, TEST_RATE);
        var signal: f64 = 0.0;
        var off: f64 = 0.0;
        for (left, exact) |got, want| {
            signal += want * want;
            off += (got - want) * (got - want);
        }
        const off_db = 10.0 * @log10(off / signal + 1e-30);
        std.debug.print("\n[WP-044] phaser, {} stages, {d} Hz, depth {d}, feedback {d}: {d:.1} dB off the exact computation\n", .{ case.stages, case.rate, case.depth, case.feedback, off_db });
        try std.testing.expect(off_db < case.limit_db);
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

fn bench(comptime name: []const u8, stages: f32, feedback: f32, budget_ns: u64) !void {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var phaser = settled(stages, 1.0, 1.0, 1.0, feedback, TEST_RATE);
    var source_l: [BLOCK_SIZE]f32 = undefined;
    var source_r: [BLOCK_SIZE]f32 = undefined;
    for (&source_l, &source_r, 0..) |*left, *right, i| {
        left.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
        right.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
    }
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;

    // The block is copied in fresh each time: the phaser works in place,
    // and its own output fed back would die away in the notches.
    const warmup: usize = if (strict) 1000 else 20;
    for (0..warmup) |_| {
        @memcpy(&l, &source_l);
        @memcpy(&r, &source_r);
        phaser.process_stereo(&l, &r, TEST_RATE);
    }
    const iterations: u64 = if (strict) 100_000 else 100;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        @memcpy(&l, &source_l);
        @memcpy(&r, &source_r);
        phaser.process_stereo(&l, &r, TEST_RATE);
        std.mem.doNotOptimizeAway(&l);
        std.mem.doNotOptimizeAway(&r);
    }
    const ns = timer.read() / iterations;
    const budget: u64 = if (strict) budget_ns else 2_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Stereo phaser, {s}: {}ns/block (budget: {}ns) {s}\n", .{ name, ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// Budgets: twice what the audio appliance measured (pinned to one core,
// runs on a quiet host: 1163 to 1170 ns, 1618 to 1646 ns, 2915 to 2953 ns;
// with other guests of the host busy, up to 2049, 2771 and 5115 ns).

test "benchmark: Stereo Phaser 4 stages" {
    try bench("4 stages", 4.0, 0.0, 2_300);
}

test "benchmark: Stereo Phaser 4 stages with feedback" {
    try bench("4 stages with feedback", 4.0, 0.7, 3_300);
}

test "benchmark: Stereo Phaser 12 stages with feedback" {
    try bench("12 stages with feedback", 12.0, 0.7, 6_000);
}
