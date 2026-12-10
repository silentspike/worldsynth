const std = @import("std");
const builtin = @import("builtin");
const fractional_delay = @import("../utilities/fractional_delay.zig");

// ── Chorus/Phaser/Flanger (WP-044) ───────────────────────────────
// Modulated delay effects in one module. Flanger: short feedback delay for
// a metallic comb. Phaser: N-stage allpass chain for swept notches. Chorus:
// see below. Stereo output, internal LFO, zero heap.
//
// The chorus is a stereo effect: the left input is delayed into the left
// output and the right into the right, so a sound keeps its place. Four
// voices, two on either side, read the lines through an LFO.
//
//   - The LFOs of the four voices are a quarter of a cycle apart, the two of
//     one side half a cycle. While one voice of a side sounds flat the other
//     sounds sharp by the same amount: the side as a whole does not waver in
//     pitch, however deep the modulation is.
//   - Each voice rests at its own delay (VOICE_DELAY_S). With equal delays the
//     two voices of a side would meet twice per cycle and add up to a pulse
//     in loudness.
//   - The lows stay out of it. Only what a highpass at BASS_KEEP_HZ lets
//     through is delayed, and only that part of the dry signal is turned
//     down as the mix goes up. A bass note under a chorus otherwise swells
//     and fades as the delayed copies drift against it.
//   - Dry and wet are mixed at equal power, the two voices of a side added
//     at equal power: turning the mix up changes the sound, not its level.
//   - Depth and mix glide to their targets, so a knob can be turned or
//     automated without steps. At a mix of zero the output is the input, bit
//     for bit.
//
// All delays are read with fractional_delay.zig (sixth-order interpolation,
// position kept exact). The LFO phase is a 32-bit fraction of a cycle that
// wraps by itself.

pub const BLOCK_SIZE: u32 = 128;
const MAX_DELAY: u32 = 4096; // 85 ms at 48 kHz, 21 ms at 192 kHz; power of 2
const MASK: u32 = MAX_DELAY - 1;
const LONGEST_DELAY: f32 = @as(f32, @floatFromInt(MAX_DELAY)) - 4.0; // fractional_delay.maxDelay
const MAX_VOICES: u32 = 4;
const MAX_STAGES: u32 = 8;

/// Delay of each chorus voice with its LFO at rest, in seconds. Voices 0 and
/// 2 are heard on the left, 1 and 3 on the right. No two are a simple ratio
/// apart, so their combs do not line up.
const VOICE_DELAY_S = [MAX_VOICES]f32{ 0.0071, 0.0089, 0.0113, 0.0131 };

/// Largest modulation of the chorus delays, in seconds either way. Leaves
/// the shortest voice a millisecond and fits the lines up to 192 kHz.
pub const MAX_DEPTH_S: f32 = 0.006;

/// Below this the chorus leaves the signal alone (12 dB per octave).
const BASS_KEEP_HZ: f64 = 200.0;

/// Time constants of the glide of the mix and of the depth (the latter for
/// each of its two lags). The depth moves the delays, and a delay that moves
/// fast is a pitch bend: it takes longer.
const GAIN_GLIDE_S: f32 = 0.02;
const DEPTH_GLIDE_S: f32 = 0.05;

/// Below this (-100 dB) the chorus adds nothing and may be skipped.
const IDLE_LEVEL: f32 = 1.0e-5;

const INV_SQRT2: f32 = 0.70710678;

pub const ChorusMode = enum(u2) {
    chorus,
    phaser,
    flanger,
};

/// sin(2 pi x) for a phase given as a signed 32-bit fraction of a cycle,
/// as floats in [-1, 1) (`T` is f32 or a vector of f32). A parabola with one
/// correction: within 0.1 % of the sine, which is ample for an LFO, and
/// exactly odd, so two LFOs half a cycle apart cancel exactly.
inline fn lfo_shape(comptime T: type, p: T) T {
    const c = struct {
        inline fn of(value: f32) T {
            return if (T == f32) value else @splat(value);
        }
    }.of;
    const y = c(4.0) * p * (c(1.0) - @abs(p));
    return c(0.225) * (y * @abs(y) - y) + y;
}

const PHASE_TO_FLOAT: f32 = 1.0 / 2147483648.0;

/// LFO values of `lanes` voices a quarter of a cycle apart.
inline fn lfo_voices(comptime lanes: u32, phase: u32) @Vector(lanes, f32) {
    const V = @Vector(lanes, f32);
    comptime var quarter_steps: [lanes]u32 = undefined;
    comptime for (0..lanes) |lane| {
        quarter_steps[lane] = @as(u32, lane) << 30;
    };
    const offsets: @Vector(lanes, u32) = quarter_steps;
    const phases: @Vector(lanes, i32) = @bitCast(@as(@Vector(lanes, u32), @splat(phase)) +% offsets);
    return lfo_shape(V, @as(V, @floatFromInt(phases)) * @as(V, @splat(PHASE_TO_FLOAT)));
}

inline fn lfo_single(phase: u32) f32 {
    return lfo_shape(f32, @as(f32, @floatFromInt(@as(i32, @bitCast(phase)))) * PHASE_TO_FLOAT);
}

/// What the chorus carries from sample to sample besides its delay lines.
const ChorusState = struct {
    /// Integrators of the two highpass filters (trapezoidal, hence f64).
    ic1: [2]f64 = .{ 0.0, 0.0 },
    ic2: [2]f64 = .{ 0.0, 0.0 },
    /// Depth in samples and the two gains, on their way to the targets. The
    /// depth passes two lags: its slope then has no corners either, and the
    /// slope of a delay is a pitch.
    depth_lag: f32 = 0.0,
    depth: f32 = 0.0,
    /// Dry gain minus one. Kept as the distance from "untouched" because a
    /// 32-bit float near 1 moves in steps of 6e-8: a glide towards 1 would
    /// stop three hundred-thousandths short of it.
    less_dry: f32 = 0.0,
    wet: f32 = 0.0,
    /// Samples for which the chorus stays silent after `wake`: until every
    /// voice reads what was written since. A voice that reaches the first
    /// written sample starts in mid-wave, which is a click unless its gain is
    /// still zero.
    hold: u32 = 0,
};

/// Values that follow from the settings and the sample rate. Recomputed when
/// one of those changes, not per sample.
const Derived = struct {
    sample_rate: f32 = 0.0,
    rate: f32 = -1.0,
    mix: f32 = -1.0,
    depth: f32 = -1.0,
    phase_step: u32 = 0,
    voice_delay: [MAX_VOICES]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    hp_a1: f64 = 0.0,
    hp_a2: f64 = 0.0,
    hp_a3: f64 = 0.0,
    gain_glide: f32 = 1.0,
    depth_glide: f32 = 1.0,
    less_dry_target: f32 = 0.0,
    wet_target: f32 = 0.0,
    depth_target: f32 = 0.0,
};

pub const Chorus = struct {
    const Self = @This();

    /// Left and right input. Flanger and phaser are mono in: they use the first.
    lines: [2][MAX_DELAY]f32,
    write_pos: u32,
    /// Fraction of a cycle in 32 bits.
    lfo_phase: u32,
    // 1st-order allpass state for phaser
    ap_z: [MAX_STAGES]f32,
    ap_stages: u32,
    rate: f32,
    /// Chorus and flanger: modulation in samples either way. Phaser: 0 to 1.
    depth: f32,
    feedback: f32,
    mix: f32,
    mode: ChorusMode,
    voices: u32,
    fb_state: f32,
    chorus_state: ChorusState,
    derived: Derived,
    /// False until the first sample after init or clear: depth and mix then
    /// start at their targets instead of gliding there from nowhere.
    settled: bool,

    /// What `init` gives, written onto zeroed memory: only what does not
    /// start at zero. The two delay lines (32 kB) stay the zero pages of a
    /// new engine; `part.chorus = init(...)` wrote them whole, eight pages a
    /// layer that a new engine never needs (WP-090).
    pub fn init_on_zero(self: *Self, mode: ChorusMode) void {
        const from = switch (mode) {
            inline else => |m| comptime init(m),
        };
        self.ap_stages = from.ap_stages;
        self.rate = from.rate;
        self.depth = from.depth;
        self.feedback = from.feedback;
        self.mix = from.mix;
        self.mode = from.mode;
        self.voices = from.voices;
        self.chorus_state = from.chorus_state;
        self.derived = from.derived;
    }

    pub fn init(mode: ChorusMode) Self {
        return .{
            .lines = .{ [_]f32{0.0} ** MAX_DELAY, [_]f32{0.0} ** MAX_DELAY },
            .write_pos = 0,
            .lfo_phase = 0,
            .ap_z = [_]f32{0.0} ** MAX_STAGES,
            .ap_stages = if (mode == .phaser) 4 else 0,
            .rate = 0.5,
            .depth = switch (mode) {
                .chorus => 20.0, // ~0.45ms @ 44.1kHz
                .flanger => 5.0, // ~0.11ms
                .phaser => 0.8,
            },
            .feedback = switch (mode) {
                .chorus => 0.0,
                .flanger => 0.7,
                .phaser => 0.5,
            },
            .mix = 0.5,
            .mode = mode,
            .voices = switch (mode) {
                .chorus => 4,
                .flanger => 2,
                .phaser => 2,
            },
            .fb_state = 0.0,
            .chorus_state = .{},
            .derived = .{},
            .settled = false,
        };
    }

    pub fn set_rate(self: *Self, hz: f32) void {
        self.rate = if (hz == hz) std.math.clamp(hz, 0.01, 20.0) else 0.01;
    }

    pub fn set_depth(self: *Self, d: f32) void {
        const depth = if (d == d) d else 0.0;
        self.depth = switch (self.mode) {
            .chorus => std.math.clamp(depth, 0.0, @as(f32, MAX_DELAY / 4)),
            .flanger => std.math.clamp(depth, 0.1, @as(f32, MAX_DELAY / 4)),
            .phaser => std.math.clamp(depth, 0.0, 1.0),
        };
    }

    /// Chorus: modulation as a time, the same at every sample rate.
    pub fn set_depth_seconds(self: *Self, seconds: f32, sample_rate: f32) void {
        const time = if (seconds == seconds) std.math.clamp(seconds, 0.0, MAX_DEPTH_S) else 0.0;
        self.depth = time * sample_rate;
    }

    pub fn set_feedback(self: *Self, fb: f32) void {
        self.feedback = if (fb == fb) std.math.clamp(fb, -0.95, 0.95) else 0.0;
    }

    pub fn set_mix(self: *Self, m: f32) void {
        self.mix = if (m == m) std.math.clamp(m, 0.0, 1.0) else 0.0;
    }

    pub fn set_voices(self: *Self, v: u32) void {
        self.voices = std.math.clamp(v, 2, MAX_VOICES);
    }

    pub fn set_phaser_stages(self: *Self, stages: u32) void {
        self.ap_stages = std.math.clamp(stages, 2, MAX_STAGES);
    }

    /// Bring the derived values up to date with the settings.
    inline fn prepare(self: *Self, sample_rate: f32) void {
        const d = &self.derived;
        if (d.sample_rate != sample_rate or d.rate != self.rate or d.mix != self.mix or d.depth != self.depth or !self.settled) {
            self.derive(sample_rate);
        }
    }

    fn derive(self: *Self, sample_rate: f32) void {
        const d = &self.derived;
        if (d.sample_rate != sample_rate) {
            d.sample_rate = sample_rate;
            for (&d.voice_delay, VOICE_DELAY_S) |*samples, seconds| samples.* = seconds * sample_rate;
            // Highpass of the chorus input: trapezoidal state variable
            // filter, Butterworth.
            const g = @tan(std.math.pi * @min(BASS_KEEP_HZ, 0.45 * @as(f64, sample_rate)) / @as(f64, sample_rate));
            d.hp_a1 = 1.0 / (1.0 + g * (g + std.math.sqrt2));
            d.hp_a2 = g * d.hp_a1;
            d.hp_a3 = g * d.hp_a2;
            d.gain_glide = 1.0 - @exp(-1.0 / (GAIN_GLIDE_S * sample_rate));
            d.depth_glide = 1.0 - @exp(-1.0 / (DEPTH_GLIDE_S * sample_rate));
            d.rate = -1.0;
            d.depth = -1.0;
        }
        if (d.rate != self.rate) {
            d.rate = self.rate;
            const rate: f64 = if (self.rate == self.rate) std.math.clamp(self.rate, 0.0, 0.25 * sample_rate) else 0.0;
            d.phase_step = @intFromFloat(rate / @as(f64, sample_rate) * 4294967296.0);
        }
        if (d.mix != self.mix) {
            d.mix = self.mix;
            const mix: f32 = if (self.mix == self.mix) std.math.clamp(self.mix, 0.0, 1.0) else 0.0;
            // Equal power; the two ends exact.
            d.less_dry_target = if (mix >= 1.0) -1.0 else @cos(mix * (0.5 * std.math.pi)) - 1.0;
            d.wet_target = if (mix >= 1.0) 1.0 else @sin(mix * (0.5 * std.math.pi));
        }
        if (d.depth != self.depth) {
            d.depth = self.depth;
            const depth: f32 = if (self.depth == self.depth) self.depth else 0.0;
            d.depth_target = std.math.clamp(depth, 0.0, MAX_DEPTH_S * sample_rate);
        }
        if (!self.settled) {
            self.settled = true;
            const cs = &self.chorus_state;
            cs.depth_lag = d.depth_target;
            cs.depth = d.depth_target;
            cs.less_dry = d.less_dry_target;
            cs.wet = d.wet_target;
        }
    }

    /// The lines `delays` samples behind `write_pos`, lane by lane from the
    /// line named in `line_of`.
    inline fn read_voices(
        self: *const Self,
        comptime lanes: u32,
        comptime line_of: [lanes]u1,
        write_pos: u32,
        delays: @Vector(lanes, f32),
    ) @Vector(lanes, f32) {
        const V = @Vector(lanes, f32);
        const clamped = @min(@max(delays, @as(V, @splat(fractional_delay.MIN_DELAY))), @as(V, @splat(LONGEST_DELAY)));
        var from: [lanes]*const [MAX_DELAY]f32 = undefined;
        inline for (0..lanes) |lane| from[lane] = &self.lines[line_of[lane]];
        return fractional_delay.read_lanes(MAX_DELAY, lanes, from, write_pos, clamped);
    }

    /// One stereo sample of the chorus with `lanes` voices (2: one a side,
    /// 4: two a side; `pair_right` false leaves the right side with one).
    /// `write_pos`, `phase` and `cs` are the running state.
    inline fn chorus_tick(
        self: *Self,
        comptime lanes: u32,
        pair_right: bool,
        d: *const Derived,
        write_pos: *u32,
        phase: *u32,
        cs: *ChorusState,
        in: [2]f32,
    ) [2]f32 {
        const V = @Vector(lanes, f32);

        // What is delayed, and what of the dry signal makes room for it.
        var high: [2]f32 = undefined;
        inline for (0..2) |ch| {
            const x: f64 = in[ch];
            const v3 = x - cs.ic2[ch];
            const v1 = d.hp_a1 * cs.ic1[ch] + d.hp_a2 * v3;
            const v2 = cs.ic2[ch] + d.hp_a2 * cs.ic1[ch] + d.hp_a3 * v3;
            cs.ic1[ch] = 2.0 * v1 - cs.ic1[ch];
            cs.ic2[ch] = 2.0 * v2 - cs.ic2[ch];
            high[ch] = @floatCast(x - std.math.sqrt2 * v1 - v2);
            self.lines[ch][write_pos.* & MASK] = high[ch];
        }

        cs.depth_lag += d.depth_glide * (d.depth_target - cs.depth_lag);
        cs.depth += d.depth_glide * (cs.depth_lag - cs.depth);
        // While the hold after `wake` lasts the gains stay where it put
        // them, sample by sample: counted per call, a hold that ended within
        // a call kept the rest of the call at zero, and where the fade began
        // depended on how the host cut its blocks (#513: a note at 37 or at
        // 91 in its block, 7.6e-3 apart from the 891st sample).
        const held = cs.hold > 0;
        if (held) cs.hold -= 1;
        const less_dry_target: f32 = if (held) 0.0 else d.less_dry_target;
        const wet_target: f32 = if (held) 0.0 else d.wet_target;
        cs.less_dry += d.gain_glide * (less_dry_target - cs.less_dry);
        cs.wet += d.gain_glide * (wet_target - cs.wet);
        // A glide ends on its target instead of creeping towards it forever,
        // at the sample it gets there, not at the start of the next call.
        if (@abs(cs.less_dry - less_dry_target) < 1.0e-7) cs.less_dry = less_dry_target;
        if (@abs(cs.wet - wet_target) < 1.0e-7) cs.wet = wet_target;

        const lfo = lfo_voices(lanes, phase.*);
        phase.* +%= d.phase_step;
        const rest: V = d.voice_delay[0..lanes].*;
        const line_of = comptime if (lanes == 2) [2]u1{ 0, 1 } else [4]u1{ 0, 1, 0, 1 };
        const wet = self.read_voices(lanes, line_of, write_pos.*, rest + @as(V, @splat(cs.depth)) * lfo);
        write_pos.* +%= 1;

        var wet_l = wet[0];
        var wet_r = wet[1];
        if (lanes == 4) {
            wet_l = (wet[0] + wet[2]) * INV_SQRT2;
            if (pair_right) wet_r = (wet[1] + wet[3]) * INV_SQRT2;
        }
        // in - high passes untouched; dry * high + wet * voices replaces high.
        return .{
            in[0] + cs.less_dry * high[0] + cs.wet * wet_l,
            in[1] + cs.less_dry * high[1] + cs.wet * wet_r,
        };
    }

    /// The chorus over a stereo block, in place.
    fn chorus_run(self: *Self, comptime lanes: u32, left: []f32, right: []f32) void {
        const d = self.derived;
        // The running state lives in registers for the length of the block.
        var write_pos = self.write_pos;
        var phase = self.lfo_phase;
        var cs = self.chorus_state;
        const pair_right = self.voices > 3;
        for (left, right) |*l, *r| {
            const out = self.chorus_tick(lanes, pair_right, &d, &write_pos, &phase, &cs, .{ l.*, r.* });
            l.* = out[0];
            r.* = out[1];
        }
        self.write_pos = write_pos;
        self.lfo_phase = phase;
        self.chorus_state = cs;
    }

    inline fn flanger_tick(self: *Self, input: f32) [2]f32 {
        const V = @Vector(2, f32);
        self.lines[0][self.write_pos & MASK] = input + self.fb_state * self.feedback;

        const lfo = lfo_voices(2, self.lfo_phase);
        self.lfo_phase +%= self.derived.phase_step;
        const depth: V = @splat(self.depth);
        const wet = self.read_voices(2, .{ 0, 0 }, self.write_pos, depth * @as(V, @splat(2.0)) + depth * lfo);

        self.fb_state = (wet[0] + wet[1]) * 0.5;
        self.write_pos +%= 1;

        const dry = 1.0 - self.mix;
        return .{ input * dry + wet[0] * self.mix, input * dry + wet[1] * self.mix };
    }

    inline fn phaser_tick(self: *Self, input: f32, sample_rate: f32) [2]f32 {
        const lfo = lfo_single(self.lfo_phase);
        self.lfo_phase +%= self.derived.phase_step;

        // Sweep allpass frequency between 200-4000 Hz via LFO
        const mod = 0.5 + 0.5 * lfo * self.depth;
        const freq = 200.0 + 3800.0 * mod;

        // 1st-order allpass coefficient (bilinear approximation: tan(w) ≈ w)
        const w = @as(f32, @floatCast(std.math.pi)) * freq / sample_rate;
        const a = (1.0 - w) / (1.0 + w);

        var x = input + self.fb_state * self.feedback;

        for (0..self.ap_stages) |s| {
            const y = a * x + self.ap_z[s];
            self.ap_z[s] = x - a * y;
            x = y;
        }

        self.fb_state = x;
        const dry = 1.0 - self.mix;
        // Stereo spread: L adds wet, R subtracts (opposite phase notches)
        return .{ input * dry + x * self.mix, input * dry - x * self.mix };
    }

    /// One sample of a mono input. Returns stereo [L, R].
    pub inline fn process_sample(self: *Self, input: f32, sample_rate: f32) [2]f32 {
        self.prepare(sample_rate);
        return switch (self.mode) {
            .chorus => blk: {
                const pair_right = self.voices > 3;
                const d = &self.derived;
                const in = [2]f32{ input, input };
                break :blk if (self.voices <= 2)
                    self.chorus_tick(2, pair_right, d, &self.write_pos, &self.lfo_phase, &self.chorus_state, in)
                else
                    self.chorus_tick(4, pair_right, d, &self.write_pos, &self.lfo_phase, &self.chorus_state, in);
            },
            .phaser => self.phaser_tick(input, sample_rate),
            .flanger => self.flanger_tick(input),
        };
    }

    /// A stereo block in place, of any length. Flanger and phaser take the
    /// sum of the two channels.
    pub fn process_stereo(self: *Self, left: []f32, right: []f32, sample_rate: f32) void {
        std.debug.assert(left.len == right.len);
        self.prepare(sample_rate);
        switch (self.mode) {
            .chorus => if (self.voices <= 2) self.chorus_run(2, left, right) else self.chorus_run(4, left, right),
            .phaser => for (left, right) |*l, *r| {
                const out = self.phaser_tick(0.5 * (l.* + r.*), sample_rate);
                l.* = out[0];
                r.* = out[1];
            },
            .flanger => for (left, right) |*l, *r| {
                const out = self.flanger_tick(0.5 * (l.* + r.*));
                l.* = out[0];
                r.* = out[1];
            },
        }
    }

    /// Process a block of a mono input with stereo output.
    pub fn process_block(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_buf: *const [BLOCK_SIZE]f32,
        sample_rate: f32,
    ) void {
        self.prepare(sample_rate);
        switch (self.mode) {
            .chorus => {
                out_l.* = in_buf.*;
                out_r.* = in_buf.*;
                if (self.voices <= 2) self.chorus_run(2, out_l, out_r) else self.chorus_run(4, out_l, out_r);
            },
            .phaser => for (out_l, out_r, in_buf) |*ol, *or_, x| {
                const out = self.phaser_tick(x, sample_rate);
                ol.* = out[0];
                or_.* = out[1];
            },
            .flanger => for (out_l, out_r, in_buf) |*ol, *or_, x| {
                const out = self.flanger_tick(x);
                ol.* = out[0];
                or_.* = out[1];
            },
        }
    }

    /// True when the chorus has faded out and adds nothing: with the mix at
    /// zero the caller may stop calling it (and `wake` it when it is wanted
    /// again).
    pub fn is_idle(self: *const Self) bool {
        const cs = &self.chorus_state;
        return self.settled and self.mix <= 0.0 and cs.wet < IDLE_LEVEL and @abs(cs.less_dry) < IDLE_LEVEL;
    }

    /// Start again after a time without calls: the lines hold nothing of what
    /// was played in between, and the chorus fades in from the dry signal
    /// instead of jumping to its mix.
    pub fn wake(self: *Self, sample_rate: f32) void {
        self.clear();
        self.prepare(sample_rate);
        self.chorus_state.less_dry = 0.0;
        self.chorus_state.wet = 0.0;
        self.chorus_state.hold = @intFromFloat((VOICE_DELAY_S[MAX_VOICES - 1] + MAX_DEPTH_S) * sample_rate + 16.0);
    }

    /// As at power-up: the voices' sweep from its start and the lines empty
    /// (2 x 4096 samples, cheap enough for the audio thread): two takes
    /// after a System Reset sound alike (#513; the sweep alone left the
    /// lines' content of the take before, 0.13 apart from sample 32).
    pub fn reset_motion(self: *Self) void {
        self.clear();
        self.restart_sweep();
    }

    /// The voices' sweep from its start; what the lines hold stays.
    pub fn restart_sweep(self: *Self) void {
        self.lfo_phase = 0;
    }

    /// Clear all internal state.
    pub fn clear(self: *Self) void {
        @memset(&self.lines[0], 0.0);
        @memset(&self.lines[1], 0.0);
        @memset(&self.ap_z, 0.0);
        self.fb_state = 0.0;
        self.write_pos = 0;
        self.chorus_state = .{};
        self.settled = false;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: Chorus stereo widening — L != R for mono input" {
    var ch = Chorus.init(.chorus);
    ch.mix = 1.0;
    const sr: f32 = 44100.0;

    // Fill the delay lines with sine first: the nearest voice is 7 ms away
    for (0..2000) |i| {
        const t: f32 = @floatFromInt(i);
        const input = @sin(t * 440.0 * std.math.pi * 2.0 / sr) * 0.5;
        _ = ch.process_sample(input, sr);
    }

    // Now check that L and R differ
    var diff_count: u32 = 0;
    for (0..BLOCK_SIZE) |i| {
        const t: f32 = @as(f32, @floatFromInt(i + 2000));
        const input = @sin(t * 440.0 * std.math.pi * 2.0 / sr) * 0.5;
        const result = ch.process_sample(input, sr);
        if (@abs(result[0] - result[1]) > 0.001) diff_count += 1;
    }
    // Majority of samples must have L != R
    try std.testing.expect(diff_count > BLOCK_SIZE / 2);
}

test "AC-2: Flanger comb filter — regular echoes from impulse" {
    // Comb filter = feedback delay: impulse produces echoes at regular intervals
    var ch = Chorus.init(.flanger);
    ch.rate = 0.001; // Freeze LFO
    ch.feedback = 0.8;
    ch.mix = 1.0;
    ch.depth = 5.0; // Base delay = 10 samples
    const sr: f32 = 44100.0;

    // Feed impulse
    _ = ch.process_sample(1.0, sr);

    // Count echo peaks: comb filter produces repeating echoes
    var peaks: u32 = 0;
    var was_quiet = true;
    for (0..200) |_| {
        const result = ch.process_sample(0.0, sr);
        const amp = @abs(result[0]);
        if (amp > 0.05 and was_quiet) {
            peaks += 1;
            was_quiet = false;
        } else if (amp < 0.01) {
            was_quiet = true;
        }
    }
    // Comb filter: at least 3 regularly-spaced echoes
    try std.testing.expect(peaks >= 3);
}

test "AC-N1: no NaN/Inf with extreme parameters" {
    const modes = [_]ChorusMode{ .chorus, .phaser, .flanger };
    for (modes) |mode| {
        var ch = Chorus.init(mode);
        ch.rate = 20.0;
        ch.feedback = 0.95;
        ch.mix = 1.0;
        if (mode == .chorus or mode == .flanger) ch.depth = 100.0;
        if (mode == .phaser) ch.ap_stages = MAX_STAGES;

        for (0..100_000) |i| {
            const input: f32 = if (i % 1000 == 0) 1.0 else 0.0;
            const result = ch.process_sample(input, 44100.0);
            try std.testing.expect(!std.math.isNan(result[0]));
            try std.testing.expect(!std.math.isNan(result[1]));
            try std.testing.expect(!std.math.isInf(result[0]));
            try std.testing.expect(!std.math.isInf(result[1]));
        }
    }
}

test "Chorus deterministic (same init = same output)" {
    var ch1 = Chorus.init(.chorus);
    var ch2 = Chorus.init(.chorus);

    for (0..500) |i| {
        const input: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
        const r1 = ch1.process_sample(input, 44100.0);
        const r2 = ch2.process_sample(input, 44100.0);
        try std.testing.expectEqual(r1[0], r2[0]);
        try std.testing.expectEqual(r1[1], r2[1]);
    }
}

test "Phaser deterministic" {
    var ch1 = Chorus.init(.phaser);
    var ch2 = Chorus.init(.phaser);

    for (0..500) |i| {
        const input: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
        const r1 = ch1.process_sample(input, 44100.0);
        const r2 = ch2.process_sample(input, 44100.0);
        try std.testing.expectEqual(r1[0], r2[0]);
        try std.testing.expectEqual(r1[1], r2[1]);
    }
}

test "Flanger deterministic" {
    var ch1 = Chorus.init(.flanger);
    var ch2 = Chorus.init(.flanger);

    for (0..500) |i| {
        const input: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
        const r1 = ch1.process_sample(input, 44100.0);
        const r2 = ch2.process_sample(input, 44100.0);
        try std.testing.expectEqual(r1[0], r2[0]);
        try std.testing.expectEqual(r1[1], r2[1]);
    }
}

test "mix=0 passes dry signal unchanged" {
    const modes = [_]ChorusMode{ .chorus, .phaser, .flanger };
    for (modes) |mode| {
        var ch = Chorus.init(mode);
        ch.mix = 0.0;
        const input: f32 = 0.42;
        const result = ch.process_sample(input, 44100.0);
        try std.testing.expectApproxEqAbs(input, result[0], 0.0001);
        try std.testing.expectApproxEqAbs(input, result[1], 0.0001);
    }
}

test "clear resets state" {
    var ch = Chorus.init(.flanger);
    ch.feedback = 0.8;
    ch.mix = 1.0;
    _ = ch.process_sample(1.0, 44100.0);
    for (0..100) |_| _ = ch.process_sample(0.0, 44100.0);

    ch.clear();
    const result = ch.process_sample(0.0, 44100.0);
    try std.testing.expectEqual(@as(f32, 0.0), result[0]);
    try std.testing.expectEqual(@as(f32, 0.0), result[1]);
}

test "Phaser stereo — L != R" {
    var ch = Chorus.init(.phaser);
    ch.mix = 0.8;
    const sr: f32 = 44100.0;

    var diff_count: u32 = 0;
    for (0..256) |i| {
        const input = @sin(@as(f32, @floatFromInt(i)) * 440.0 * std.math.pi * 2.0 / sr) * 0.5;
        const result = ch.process_sample(input, sr);
        if (@abs(result[0] - result[1]) > 0.001) diff_count += 1;
    }
    try std.testing.expect(diff_count > 128);
}

test "process_block matches sequential process_sample" {
    var ch1 = Chorus.init(.chorus);
    var ch2 = Chorus.init(.chorus);
    const sr: f32 = 44100.0;

    var in_buf: [BLOCK_SIZE]f32 = undefined;
    for (&in_buf, 0..) |*s, i| {
        s.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
    }

    var block_l: [BLOCK_SIZE]f32 = undefined;
    var block_r: [BLOCK_SIZE]f32 = undefined;
    ch1.process_block(&block_l, &block_r, &in_buf, sr);

    for (0..BLOCK_SIZE) |i| {
        const result = ch2.process_sample(in_buf[i], sr);
        try std.testing.expectApproxEqAbs(block_l[i], result[0], 0.0001);
        try std.testing.expectApproxEqAbs(block_r[i], result[1], 0.0001);
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: Chorus 2 Voices" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.chorus);
    ch.voices = 2;
    const sr: f32 = 44100.0;

    var in_buf = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 5_000 else 1_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Chorus 2V: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Chorus 4 Voices" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.chorus);
    ch.voices = 4;
    const sr: f32 = 44100.0;

    var in_buf = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 9_000 else 2_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Chorus 4V: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Phaser 4 Stages" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.phaser);
    ch.ap_stages = 4;
    const sr: f32 = 44100.0;

    var in_buf = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 3_500 else 100_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Phaser 4S: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Phaser 8 Stages" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.phaser);
    ch.ap_stages = 8;
    const sr: f32 = 44100.0;

    var in_buf = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 5_500 else 100_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Phaser 8S: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Flanger" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.flanger);
    const sr: f32 = 44100.0;

    var in_buf = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 4_000 else 1_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Flanger: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Chorus Stereo 4V block" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = Chorus.init(.chorus);
    ch.voices = 4;
    const sr: f32 = 44100.0;

    var in_buf: [BLOCK_SIZE]f32 = undefined;
    for (&in_buf, 0..) |*s, i| {
        s.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
    }
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| ch.process_block(&out_l, &out_r, &in_buf, sr);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        ch.process_block(&out_l, &out_r, &in_buf, sr);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 9_000 else 2_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Chorus Stereo 4V: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

// ── Quality of the moving delay ──────────────────────────────────

const ToneQuality = struct {
    /// Energy further than half the analysis bandwidth from the tone,
    /// relative to the whole output. A delay that moves smoothly only bends
    /// the pitch by a few hertz; steps throw energy everywhere.
    outside_db: f64,
    /// How much the level of the tone itself goes up and down.
    ripple_db: f64,
    /// RMS of how far the pitch of the tone strays, in Hz, where it is loud
    /// enough to have a pitch.
    wander_hz: f64,
};

/// How a sine of `tone` Hz came out of an effect. The tone is demodulated
/// and lowpassed with two moving averages of `width` samples: `sr / width`
/// must divide `2 * tone`, so that the image of the demodulation falls on a
/// zero of the averages (width 96 at 48 kHz for multiples of 250 Hz).
fn tone_quality(out: []const f64, tone: f64, sr: f64, width: usize) ToneQuality {
    const total = out.len;
    const allocator = std.testing.allocator;
    const stage = allocator.alloc([2]f64, total) catch unreachable;
    defer allocator.free(stage);
    const base = allocator.alloc([2]f64, total) catch unreachable;
    defer allocator.free(base);
    const window: f64 = @floatFromInt(width);

    var acc = [2]f64{ 0.0, 0.0 };
    for (0..total) |i| {
        const arg = 2.0 * std.math.pi * tone * @as(f64, @floatFromInt(i)) / sr;
        stage[i] = .{ out[i] * @cos(arg), -out[i] * @sin(arg) };
        acc[0] += stage[i][0];
        acc[1] += stage[i][1];
        if (i >= width) {
            acc[0] -= stage[i - width][0];
            acc[1] -= stage[i - width][1];
        }
        base[i] = .{ acc[0] / window, acc[1] / window };
    }
    acc = .{ 0.0, 0.0 };
    for (0..total) |i| {
        stage[i] = base[i];
        acc[0] += stage[i][0];
        acc[1] += stage[i][1];
        if (i >= width) {
            acc[0] -= stage[i - width][0];
            acc[1] -= stage[i - width][1];
        }
        base[i] = .{ acc[0] / window, acc[1] / window };
    }
    var residual: f64 = 0.0;
    var signal: f64 = 0.0;
    var level_min: f64 = std.math.inf(f64);
    var level_max: f64 = 0.0;
    for (8 * width..total) |i| {
        const j = i - (width - 1);
        const arg = 2.0 * std.math.pi * tone * @as(f64, @floatFromInt(j)) / sr;
        const in_band = 2.0 * (base[i][0] * @cos(arg) - base[i][1] * @sin(arg));
        const rest = out[j] - in_band;
        residual += rest * rest;
        signal += out[j] * out[j];
        const level = @sqrt(base[i][0] * base[i][0] + base[i][1] * base[i][1]);
        level_min = @min(level_min, level);
        level_max = @max(level_max, level);
    }
    var wander: f64 = 0.0;
    var counted: f64 = 0.0;
    for (8 * width + 1..total) |i| {
        const level = @sqrt(base[i][0] * base[i][0] + base[i][1] * base[i][1]);
        if (level < 0.25 * level_max) continue;
        // Phase step from the sample before: arg(z[i] * conj(z[i - 1])).
        const re = base[i][0] * base[i - 1][0] + base[i][1] * base[i - 1][1];
        const im = base[i][1] * base[i - 1][0] - base[i][0] * base[i - 1][1];
        const hz = std.math.atan2(im, re) * sr / (2.0 * std.math.pi);
        wander += hz * hz;
        counted += 1.0;
    }
    return .{
        .outside_db = 10.0 * std.math.log10(residual / signal + 1e-30),
        .ripple_db = 20.0 * std.math.log10(level_max / @max(level_min, 1e-30)),
        .wander_hz = @sqrt(wander / @max(counted, 1.0)),
    };
}

fn fft_in_place(re: []f64, im: []f64) void {
    const n = re.len;
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const angle = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        const step_re = @cos(angle);
        const step_im = @sin(angle);
        var start: usize = 0;
        while (start < n) : (start += len) {
            var turn_re: f64 = 1.0;
            var turn_im: f64 = 0.0;
            for (0..len / 2) |k| {
                const a = start + k;
                const b = a + len / 2;
                const t_re = re[b] * turn_re - im[b] * turn_im;
                const t_im = re[b] * turn_im + im[b] * turn_re;
                re[b] = re[a] - t_re;
                im[b] = im[a] - t_im;
                re[a] += t_re;
                im[a] += t_im;
                const next_re = turn_re * step_re - turn_im * step_im;
                turn_im = turn_re * step_im + turn_im * step_re;
                turn_re = next_re;
            }
        }
    }
}

/// Energy further than `guard_hz` from `tone`, relative to the whole, in dB.
/// A vibrato stays near its tone however deep it is; a step or a click is
/// everywhere. Spectrum of all of `out` (at most 131072 samples) under a
/// Nuttall window, whose skirts are far below anything measured here.
fn far_energy_db(out: []const f64, tone: f64, guard_hz: f64) f64 {
    const n: usize = 131072;
    std.debug.assert(out.len <= n);
    const allocator = std.testing.allocator;
    const re = allocator.alloc(f64, n) catch unreachable;
    defer allocator.free(re);
    const im = allocator.alloc(f64, n) catch unreachable;
    defer allocator.free(im);
    @memset(re, 0.0);
    @memset(im, 0.0);
    const span: f64 = @floatFromInt(out.len);
    for (out, 0..) |x, i| {
        const turn = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / span;
        const window = 0.355768 - 0.487396 * @cos(turn) + 0.144232 * @cos(2.0 * turn) - 0.012604 * @cos(3.0 * turn);
        re[i] = x * window;
    }
    fft_in_place(re, im);
    var far: f64 = 0.0;
    var whole: f64 = 0.0;
    for (1..n / 2) |k| {
        const hz = @as(f64, @floatFromInt(k)) * TEST_RATE / @as(f64, @floatFromInt(n));
        const power = re[k] * re[k] + im[k] * im[k];
        whole += power;
        if (@abs(hz - tone) > guard_hz) far += power;
    }
    return 10.0 * std.math.log10(far / whole + 1e-30);
}

const TEST_RATE: f32 = 48_000.0;

fn test_tone(tone: f64, index: usize) f32 {
    return @floatCast(0.5 * @sin(2.0 * std.math.pi * tone * @as(f64, @floatFromInt(index)) / TEST_RATE));
}

/// `out.len` samples of a sine through `ch` as the engine calls it: stereo
/// blocks in place, the same tone on both channels. The left output.
fn run_tone(ch: *Chorus, tone: f64, first_index: usize, out: []f64) void {
    var done: usize = 0;
    while (done < out.len) {
        const n = @min(BLOCK_SIZE, out.len - done);
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (0..n) |i| {
            left[i] = test_tone(tone, first_index + done + i);
            right[i] = left[i];
        }
        ch.process_stereo(left[0..n], right[0..n], TEST_RATE);
        for (0..n) |i| out[done + i] = left[i];
        done += n;
    }
}

/// A sine through the wet path of `mode` after the effect has run for
/// `start_write_pos` samples.
fn moving_delay_quality(mode: ChorusMode, tone: f64, start_write_pos: u32) ToneQuality {
    var ch = Chorus.init(mode);
    ch.set_rate(0.5);
    ch.set_voices(2); // one voice a side: two would beat with each other
    ch.mix = 1.0;
    ch.feedback = 0.0;
    ch.write_pos = start_write_pos;

    const allocator = std.testing.allocator;
    const out = allocator.alloc(f64, 48_000) catch unreachable;
    defer allocator.free(out);
    for (out, 0..) |*o, i| o.* = ch.process_sample(test_tone(tone, i), TEST_RATE)[0];
    return tone_quality(out, tone, TEST_RATE, 96);
}

test "chorus delay stays smooth however long the engine has run" {
    // The read position was formed from the running write counter as a
    // 32-bit float: a quarter of a sample of resolution after ninety seconds,
    // a whole sample after six minutes.
    std.debug.print("\n[WP-044] 1 kHz tone, energy outside the tone (dB) after the engine has run for:\n", .{});
    var worst: f64 = -300.0;
    for ([_]u32{ 0, 4_800_000, 20_000_000, 200_000_000 }) |start| {
        for ([_]ChorusMode{ .chorus, .flanger }) |mode| {
            const q = moving_delay_quality(mode, 1_000.0, start);
            std.debug.print("    {d:>6.0} s, {s:<7}: {d:>7.1}\n", .{ @as(f64, @floatFromInt(start)) / 48_000.0, @tagName(mode), q.outside_db });
            worst = @max(worst, q.outside_db);
        }
    }
    try std.testing.expect(worst < -80.0);
}

test "moving delay does not dull the highs between two samples" {
    // Flanger: the same reading as the chorus, without the dry lows that
    // the chorus keeps beside its voices.
    const q = moving_delay_quality(.flanger, 10_000.0, 0);
    std.debug.print("\n[WP-044] flanger, 10 kHz tone: level ripple {d:.2} dB, outside the tone {d:.1} dB\n", .{ q.ripple_db, q.outside_db });
    try std.testing.expect(q.ripple_db < 0.3);
}

// ── The chorus as the engine runs it ─────────────────────────────

fn engine_chorus(mix: f32, rate: f32, depth_s: f32) Chorus {
    var ch = Chorus.init(.chorus);
    ch.set_voices(4);
    ch.set_rate(rate);
    ch.set_depth_seconds(depth_s, TEST_RATE);
    ch.set_mix(mix);
    return ch;
}

test "chorus at a mix of zero is the input, bit for bit" {
    var ch = engine_chorus(0.0, 1.0, MAX_DEPTH_S);
    var seed: u32 = 7;
    for (0..40) |_| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (&left, &right) |*l, *r| {
            seed = seed *% 1664525 +% 1013904223;
            l.* = @as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0;
            seed = seed *% 1664525 +% 1013904223;
            r.* = @as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0;
        }
        const dry_l = left;
        const dry_r = right;
        ch.process_stereo(&left, &right, TEST_RATE);
        try std.testing.expectEqualSlices(f32, &dry_l, &left);
        try std.testing.expectEqualSlices(f32, &dry_r, &right);
    }
}

test "chorus keeps a sound on its side" {
    var ch = engine_chorus(0.5, 1.0, 0.003);
    var left_energy: f64 = 0.0;
    var changed: f64 = 0.0;
    for (0..80) |block| {
        var left: [BLOCK_SIZE]f32 = undefined;
        var right = [_]f32{0.0} ** BLOCK_SIZE;
        for (&left, 0..) |*l, i| l.* = test_tone(700.0, block * BLOCK_SIZE + i);
        const dry = left;
        ch.process_stereo(&left, &right, TEST_RATE);
        for (left, dry, right) |l, d, r| {
            try std.testing.expectEqual(@as(f32, 0.0), r);
            left_energy += @as(f64, l) * l;
            changed += @as(f64, l - d) * (l - d);
        }
    }
    try std.testing.expect(left_energy > 1.0);
    try std.testing.expect(changed > 0.01 * left_energy);
}

test "chorus leaves a bass note steady" {
    // The deepest setting. Without the split a 50 Hz note swells and fades
    // by several dB as the voices drift against it.
    const allocator = std.testing.allocator;
    const out = try allocator.alloc(f64, 3 * 48_000);
    defer allocator.free(out);

    var low = engine_chorus(0.5, 1.0, MAX_DEPTH_S);
    run_tone(&low, 50.0, 0, out);
    const bass = tone_quality(out, 50.0, TEST_RATE, 480);

    var mid = engine_chorus(0.5, 1.0, MAX_DEPTH_S);
    run_tone(&mid, 500.0, 0, out);
    const body = tone_quality(out, 500.0, TEST_RATE, 96);

    std.debug.print("\n[WP-044] chorus at full depth, level going up and down: 50 Hz {d:.2} dB, 500 Hz {d:.1} dB\n", .{ bass.ripple_db, body.ripple_db });
    // 50 Hz reaches the voices 24 dB down: they cannot move it by more.
    try std.testing.expect(bass.ripple_db < 1.1);
    try std.testing.expect(body.ripple_db > 3.0);
}

test "the two voices of a side keep its pitch" {
    // One voice alone is a vibrato. Two, half a cycle apart, bend against
    // each other: the level moves, the pitch does not.
    const allocator = std.testing.allocator;
    const out = try allocator.alloc(f64, 3 * 48_000);
    defer allocator.free(out);

    var single = engine_chorus(1.0, 1.0, 0.003);
    single.set_voices(2);
    run_tone(&single, 1_000.0, 0, out);
    const one = tone_quality(out, 1_000.0, TEST_RATE, 96);

    var pair = engine_chorus(1.0, 1.0, 0.003);
    run_tone(&pair, 1_000.0, 0, out);
    const two = tone_quality(out, 1_000.0, TEST_RATE, 96);

    std.debug.print("\n[WP-044] chorus, 1 kHz, +-3 ms at 1 Hz: pitch strays {d:.2} Hz rms with one voice a side, {d:.2} Hz with two\n", .{ one.wander_hz, two.wander_hz });
    try std.testing.expect(one.wander_hz > 5.0);
    try std.testing.expect(two.wander_hz < 0.35 * one.wander_hz);
}

test "chorus keeps the loudness and stays whole in mono" {
    // Noise with the tilt of music (lowpassed twice at 5 kHz). White noise
    // has a third of its energy above 16 kHz, where no interpolator of this
    // length is flat.
    var seed: u32 = 2026;
    for ([_]f32{ 0.5, 1.0 }) |mix| {
        var ch = engine_chorus(mix, 0.8, 0.0015);
        var tilt = [2]f32{ 0.0, 0.0 };
        var in_power: f64 = 0.0;
        var out_power: f64 = 0.0;
        var right_power: f64 = 0.0;
        var cross: f64 = 0.0;
        for (0..750) |block| {
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            for (&left, &right) |*l, *r| {
                seed = seed *% 1664525 +% 1013904223;
                const white = @as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0;
                tilt[0] += 0.48 * (white - tilt[0]);
                tilt[1] += 0.48 * (tilt[0] - tilt[1]);
                l.* = 0.5 * tilt[1];
                r.* = l.*;
            }
            const dry = left;
            ch.process_stereo(&left, &right, TEST_RATE);
            if (block < 20) continue; // the lines fill
            for (left, right, dry) |l, r, d| {
                in_power += @as(f64, d) * d;
                out_power += @as(f64, l) * l;
                right_power += @as(f64, r) * r;
                cross += @as(f64, l) * r;
            }
        }
        const level_db = 10.0 * std.math.log10(out_power / in_power);
        const correlation = cross / @sqrt(out_power * right_power);
        const mono_db = 10.0 * std.math.log10((1.0 + correlation) / 2.0);
        std.debug.print("\n[WP-044] chorus on noise, mix {d:.1}: level {d:.2} dB, left/right correlation {d:.2}, mono sum {d:.2} dB\n", .{ mix, level_db, correlation, mono_db });
        try std.testing.expect(@abs(level_db) < 0.5);
        try std.testing.expect(correlation < 0.8); // wide
        try std.testing.expect(correlation > -0.1); // and nothing cancels in mono
    }
}

/// Mix and depth across their whole range and back in two seconds, a new
/// value every block as the engine delivers them. `glide` false: every value
/// is taken at once.
fn knob_ride_far_db(glide: bool) f64 {
    const allocator = std.testing.allocator;
    const out = allocator.alloc(f64, 2 * 48_000) catch unreachable;
    defer allocator.free(out);

    var ch = engine_chorus(0.0, 1.0, 0.0);
    const blocks = out.len / BLOCK_SIZE;
    for (0..blocks) |block| {
        const t = @as(f32, @floatFromInt(block)) / @as(f32, @floatFromInt(blocks));
        const knob = 1.0 - @abs(2.0 * t - 1.0); // 0 -> 1 -> 0
        ch.set_mix(knob);
        ch.set_depth_seconds(knob * MAX_DEPTH_S, TEST_RATE);
        if (!glide) ch.settled = false;
        run_tone(&ch, 1_000.0, block * BLOCK_SIZE, out[block * BLOCK_SIZE ..][0..BLOCK_SIZE]);
    }
    return far_energy_db(out, 1_000.0, 500.0);
}

test "turning mix and depth adds no steps" {
    const stepped = knob_ride_far_db(false);
    const glided = knob_ride_far_db(true);
    std.debug.print("\n[WP-044] chorus, mix and depth turned 0 -> 1 -> 0 in 2 s, energy further than 500 Hz from a 1 kHz tone: {d:.1} dB taken per block, {d:.1} dB with the glide\n", .{ stepped, glided });
    try std.testing.expect(glided < -80.0);
    try std.testing.expect(glided < stepped - 20.0);
}

/// The chorus on for 0.6 s, off for 0.6 s, on again, driven as the engine
/// drives it. `fade` false: it comes back at its mix at once.
const OnOffOn = struct { far_db: f64, rest_after_ms: f64 };

fn on_off_on(fade: bool) OnOffOn {
    const allocator = std.testing.allocator;
    const out = allocator.alloc(f64, 2 * 48_000) catch unreachable;
    defer allocator.free(out);
    const blocks = out.len / BLOCK_SIZE;
    const off_from: usize = 225;
    const on_from: usize = 450;

    var ch = engine_chorus(0.5, 1.0, 0.002);
    var resting = false;
    var rested_at: usize = blocks;
    for (0..blocks) |block| {
        const first = block * BLOCK_SIZE;
        const here = out[first..][0..BLOCK_SIZE];
        const mix: f32 = if (block < off_from or block >= on_from) 0.5 else 0.0;
        if (mix > 0.0 or !resting) {
            ch.set_mix(mix);
            if (resting) {
                if (fade) ch.wake(TEST_RATE) else ch.clear();
                resting = false;
            }
            run_tone(&ch, 1_000.0, first, here);
            if (ch.is_idle()) {
                resting = true;
                rested_at = @min(rested_at, block);
            }
        } else {
            for (here, 0..) |*o, i| o.* = test_tone(1_000.0, first + i);
        }
    }
    return .{
        .far_db = far_energy_db(out, 1_000.0, 500.0),
        .rest_after_ms = (@as(f64, @floatFromInt(rested_at)) - @as(f64, @floatFromInt(off_from))) * BLOCK_SIZE / 48.0,
    };
}

test "chorus rests at a mix of zero and wakes without a click" {
    const abrupt = on_off_on(false);
    const faded = on_off_on(true);
    std.debug.print("\n[WP-044] chorus on, off, on: at rest {d:.0} ms after the mix went to zero; energy further than 500 Hz from the tone {d:.1} dB when it comes back at once, {d:.1} dB as built\n", .{ faded.rest_after_ms, abrupt.far_db, faded.far_db });
    try std.testing.expect(faded.rest_after_ms > 0.0 and faded.rest_after_ms < 400.0);
    try std.testing.expect(faded.far_db < -80.0);
    try std.testing.expect(faded.far_db < abrupt.far_db - 20.0);
}

test "chorus depth is a time, whatever the sample rate" {
    var slow = Chorus.init(.chorus);
    var fast = Chorus.init(.chorus);
    slow.set_depth_seconds(0.003, 44_100.0);
    fast.set_depth_seconds(0.003, 96_000.0);
    try std.testing.expectApproxEqAbs(@as(f32, 132.3), slow.depth, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 288.0), fast.depth, 0.01);
    // More than the lines leave room for is held back, also at 192 kHz.
    fast.set_depth_seconds(1.0, 192_000.0);
    try std.testing.expect(fast.depth + VOICE_DELAY_S[3] * 192_000.0 < LONGEST_DELAY);
    try std.testing.expect(VOICE_DELAY_S[0] - MAX_DEPTH_S >= 0.001);
}

test "benchmark: Chorus stereo in place" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var ch = engine_chorus(0.5, 0.8, 0.0015);
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |n| {
        // A fresh input every block: the output must not feed back.
        for (&left, &right, 0..) |*l, *r, i| {
            l.* = 0.3 * @sin(@as(f32, @floatFromInt((n * BLOCK_SIZE + i) & 4095)) * 0.1);
            r.* = -l.*;
        }
        ch.process_stereo(&left, &right, 48_000.0);
        std.mem.doNotOptimizeAway(&left);
        std.mem.doNotOptimizeAway(&right);
    }
    const with_input = timer.read() / iterations;
    timer.reset();
    for (0..iterations) |n| {
        for (&left, &right, 0..) |*l, *r, i| {
            l.* = 0.3 * @sin(@as(f32, @floatFromInt((n * BLOCK_SIZE + i) & 4095)) * 0.1);
            r.* = -l.*;
        }
        std.mem.doNotOptimizeAway(&left);
        std.mem.doNotOptimizeAway(&right);
    }
    const input_only = timer.read() / iterations;
    const ns = with_input -| input_only;

    // The same budget as the four voices of the mono block.
    const budget: u64 = if (strict) 9_000 else 2_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] Chorus stereo in place 4V: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "chorus: init_on_zero on zeroed memory is init (WP-090)" {
    for ([_]ChorusMode{ .chorus, .flanger, .phaser }) |mode| {
        const on_zero = try std.testing.allocator.create(Chorus);
        defer std.testing.allocator.destroy(on_zero);
        @memset(std.mem.asBytes(on_zero), 0);
        on_zero.init_on_zero(mode);
        const whole = Chorus.init(mode);
        try std.testing.expect(std.meta.eql(on_zero.*, whole));
    }
}
