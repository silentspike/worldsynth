const std = @import("std");
const spectrum = @import("../utilities/spectrum.zig");
const builtin = @import("builtin");

// ── Delay BPM-Sync with Hermite Interpolation (WP-043) ───────────
// BPM-synchronized delay with 4-point cubic Hermite interpolation
// for artifact-free delay time changes. Computes delay from host BPM
// and note division. Circular buffer with power-of-2 masking.
// Zero heap allocation — delay line preallocated inline.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;
pub const MAX_DELAY: u32 = 262144; // ~5.9s @ 44.1kHz, must be power of 2
const MASK: u32 = MAX_DELAY - 1;
/// The pitch shifter's buffer and grain: PS_LEN samples, read between
/// PS_MARGIN and PS_MARGIN + PS_SPAN behind the write position.
const PS_LEN: u32 = 2048;
const PS_MASK: u32 = PS_LEN - 1;
const PS_MARGIN: f32 = 2.0;
const PS_SPAN: f32 = @as(f32, @floatFromInt(PS_LEN)) - 4.0;
/// Where the grains of the two intervals stand at power-up.
const PS_PHASE_0: f32 = 0.0;
const PS_PHASE_2: f32 = 0.25;
const DENORMAL_FLUSH_THRESHOLD: f32 = 1.0e-20;

inline fn sanitize_audio_sample(x: f32) f32 {
    if (!std.math.isFinite(x)) return 0.0;
    if (@abs(x) < DENORMAL_FLUSH_THRESHOLD) return 0.0;
    return x;
}

pub const NoteDivision = enum(u3) {
    whole, // 4 beats
    half, // 2 beats
    quarter, // 1 beat
    eighth, // 1/2 beat
    sixteenth, // 1/4 beat
    dotted_eighth, // 3/4 beat
    triplet_quarter, // 2/3 beat

    pub fn factor(self: NoteDivision) f32 {
        return switch (self) {
            .whole => 4.0,
            .half => 2.0,
            .quarter => 1.0,
            .eighth => 0.5,
            .sixteenth => 0.25,
            .dotted_eighth => 0.75,
            .triplet_quarter => 2.0 / 3.0,
        };
    }
};

/// A line read `back` samples behind the write position `wp`, Hermite
/// interpolated. The position is taken apart into whole samples, counted
/// as integers that wrap with the line, and the fraction between them. Read
/// as a float of the write position, it lost its fraction and then its
/// samples once the position passed 2^24 (5.8 min at 48 kHz): every other
/// sample came twice (#531).
inline fn read_back(line: *const [MAX_DELAY]f32, wp: u32, back: f32) f32 {
    const b = @max(back, 0.0);
    const whole = @ceil(b);
    // The position lies `frac` past sample idx: wp - back = idx + frac.
    const frac = whole - b;
    const idx = wp -% @as(u32, @intFromFloat(whole));
    // `line[i]`, not `line.*[i]`: the latter loads the whole line (1 MB)
    // to take one sample from it in a debug build.
    return hermite(line[(idx -% 1) & MASK], line[idx & MASK], line[(idx +% 1) & MASK], line[(idx +% 2) & MASK], frac);
}

/// As read_back, for a line that holds old sound from the write position up
/// to `stale` (StereoDelay.clear_later): that is read as the nothing it
/// counts as. (Cleared before the read instead, the first sample of an echo
/// of 1.9 s wrote 730 KB, in one block.)
noinline fn read_past_stale(line: *const [MAX_DELAY]f32, wp: u32, back: f32, stale: u32) f32 {
    const b = @max(back, 0.0);
    const whole = @ceil(b);
    const idx = wp -% @as(u32, @intFromFloat(whole));
    var y: [4]f32 = undefined;
    for (&y, 0..) |*v, k| {
        const at = (idx -% 1 +% @as(u32, @intCast(k))) & MASK;
        v.* = if (at >= wp and at < stale) 0.0 else line[at];
    }
    return hermite(y[0], y[1], y[2], y[3], whole - b);
}

inline fn hermite(y0: f32, y1: f32, y2: f32, y3: f32, frac: f32) f32 {
    const c1 = 0.5 * (y2 - y0);
    const c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3;
    const c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2);
    return ((c3 * frac + c2) * frac + c1) * frac + y1;
}

pub const Delay = struct {
    const Self = @This();

    delay_line: [MAX_DELAY]f32,
    write_pos: u32,
    delay_samples: f32,
    feedback: f32,
    mix: f32,

    pub fn init() Self {
        return .{
            .delay_line = [_]f32{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .delay_samples = 22050.0, // default: 120 BPM, 1/4 @ 44.1kHz
            .feedback = 0.5,
            .mix = 0.5,
        };
    }

    /// Compute delay time from BPM and note division.
    pub fn set_bpm(self: *Self, bpm: f32, div: NoteDivision, sample_rate: f32) void {
        const clamped_bpm = std.math.clamp(bpm, 20.0, 300.0);
        self.delay_samples = (60.0 / clamped_bpm) * div.factor() * sample_rate;
    }

    /// Set delay time directly in samples.
    pub fn set_delay_samples(self: *Self, samples: f32) void {
        self.delay_samples = std.math.clamp(samples, 1.0, @as(f32, MAX_DELAY - 4));
    }

    /// Set feedback amount (clamped to 0.0-0.95 for stability).
    pub fn set_feedback(self: *Self, fb: f32) void {
        self.feedback = std.math.clamp(fb, 0.0, 0.95);
    }

    /// Set dry/wet mix (0.0 = dry, 1.0 = fully wet).
    pub fn set_mix(self: *Self, m: f32) void {
        self.mix = std.math.clamp(m, 0.0, 1.0);
    }

    /// Process one sample through the delay.
    pub inline fn process_sample(self: *Self, input: f32) f32 {
        const delayed = sanitize_audio_sample(read_back(&self.delay_line, self.write_pos, self.delay_samples));

        // Write input + feedback to delay line
        self.delay_line[self.write_pos & MASK] = sanitize_audio_sample(input + delayed * self.feedback);
        self.write_pos +%= 1;

        return sanitize_audio_sample(input * (1.0 - self.mix) + delayed * self.mix);
    }

    /// Process a block of samples.
    pub fn process_block(self: *Self, out: *[BLOCK_SIZE]f32, in_buf: *const [BLOCK_SIZE]f32) void {
        for (out, in_buf) |*o, *i| {
            o.* = self.process_sample(i.*);
        }
    }

    /// Clear delay line state.
    pub fn clear(self: *Self) void {
        @memset(&self.delay_line, 0.0);
        self.write_pos = 0;
    }
};

// ── Stereo Delay (SOTA 2026) ─────────────────────────────────────────
// Stereo delay with 4 modes, feedback filtering, character modes,
// progressive degradation, diffusion, ducking, shimmer, freeze,
// Karplus-Strong resonator, and cross-feedback matrix.
// Phase 1: Core stereo delay (time L/R, feedback, mix, Hermite).
// Further features added in Phases 2-6.

pub const DelayMode = enum(u2) {
    stereo, // Independent L/R delay lines
    ping_pong, // Echoes alternate L/R
    dual, // Independent L/R with separate times
    mono, // Both channels through same delay
};

pub const CharacterMode = enum(u2) {
    clean, // No coloring
    tape, // Soft-clip (tanh), LP rolloff, wow/flutter
    bbd, // Bit-depth reduction (~13 bit), noise, LP 3kHz
    lofi, // Sample-rate reduction, bitcrush, heavy LP
};

pub const StereoDelay = struct {
    const Self = @This();

    // Stereo delay lines
    delay_l: [MAX_DELAY]f32,
    delay_r: [MAX_DELAY]f32,
    write_pos: u32,
    /// The lines were written to their end since the last clear.
    went_round: bool = false,
    /// Cleared, but not yet overwritten: from the write position up to here
    /// the lines still hold what was before (clear_later).
    stale: u32 = 0,

    // Core parameters
    time_l: f32, // delay time L in samples
    time_r: f32, // delay time R in samples
    feedback: f32, // 0.0-0.95
    mix: f32, // 0=dry, 1=wet

    // Mode + Link
    mode: DelayMode,
    link: bool, // when true, time_r follows time_l

    // Feedback filter (1-pole LP + HP in feedback path)
    lp_alpha: f32, // LP coefficient (derived from cutoff + sr)
    hp_alpha: f32, // HP coefficient
    lp_state_l: f32,
    lp_state_r: f32,
    hp_state_l: f32,
    hp_state_r: f32,

    // Character + Progressive Degradation
    character: CharacterMode,
    saturation: f32, // Drive amount 0-1
    // The low-passes of the characters, as one-pole coefficients (see
    // character_lowpasses).
    tape_lp_alpha: f32,
    bbd_lp_alpha: f32,
    lofi_lp_alpha: f32,
    tape_wow_phase: f32, // Wow LFO phase (tape mode)
    lofi_hold_l: f32, // Sample-and-hold state (lo-fi mode)
    lofi_hold_r: f32,
    lofi_counter: u32, // Downsample counter
    // Separate LP states for character processing (must not share with main LP)
    char_lp_state_l: f32,
    char_lp_state_r: f32,

    // Phase 4: Spatial — Cross-Feedback, Width, Diffusion
    cross_fb: f32, // Cross-feedback amount 0-0.95 (L→R, R→L routing)
    width: f32, // Stereo width 0=mono, 1=stereo (M/S processing)
    diffusion: f32, // Diffusion amount 0-1 (allpass cascade)
    // 4× Allpass cascade for diffusion (prime-length delays)
    // Four all-passes a side. The right ones are a little longer (all
    // lengths are primes), so the two sides are smeared differently and
    // stay apart. Both sides went through one set, one after the other,
    // with one position between them: each side read what the other had
    // written, and a repeat on the left came out diffused on the right.
    ap_buf_0: [311]f32, // ~7ms @ 44.1kHz
    ap_buf_1: [577]f32, // ~13ms
    ap_buf_2: [839]f32, // ~19ms
    ap_buf_3: [1373]f32, // ~31ms
    ap_pos_0: u32,
    ap_pos_1: u32,
    ap_pos_2: u32,
    ap_pos_3: u32,
    ap_buf_r_0: [331]f32,
    ap_buf_r_1: [601]f32,
    ap_buf_r_2: [859]f32,
    ap_buf_r_3: [1399]f32,
    ap_pos_r_0: u32,
    ap_pos_r_1: u32,
    ap_pos_r_2: u32,
    ap_pos_r_3: u32,

    // Phase 5: Creative — Pitch Shift, Freeze, Resonator
    pitch_semitones: f32, // -12 to +12 semitones
    pitch_semitones_2: f32, // Second shimmer interval
    freeze: bool, // Buffer freeze (endless loop)
    resonator: bool, // Karplus-Strong mode (short delay = pitched)
    // Pitch shifter: two grains an interval, read behind the write position
    // (see shifted). The last PS_LEN samples of the feedback.
    ps_grain_buf: [PS_LEN]f32,
    ps_phase_0: f32, // where the grains of the first interval stand, 0..1
    ps_phase_2: f32, // where the grains of the second interval stand, 0..1
    // Karplus-Strong damping LP state
    ks_lp_state_l: f32,
    ks_lp_state_r: f32,

    // Phase 6: Dynamics — Ducking, Modulation, Tempo Sync
    ducking: f32, // 0-1: how much wet signal ducks when dry input present
    duck_env: f32, // envelope follower state
    mod_rate: f32, // LFO rate in Hz (0.01-10)
    mod_depth: f32, // LFO depth 0-1 (max ±20 samples wobble)
    mod_phase: f32, // LFO phase 0-1
    sync: bool, // tempo sync mode
    bpm: f32, // current BPM (from host or fixed)
    note_div: u3, // NoteDivision index for sync

    // What the controls ask for is approached, not jumped to.
    // Read distance in samples, as it is at this sample, and its change
    // per sample. In f64: near its target the distance moves by less than
    // an f32 of its size can hold (at one second, 48000 samples, an f32
    // steps by 0.004), the sum then left it where it was, and a time that
    // had been turned stopped up to four samples short of where it was
    // set: 12000.38 samples for 250 ms (found with the delay suite of the
    // measurement rig, 2026-11-25).
    time_now_l: f64,
    time_now_r: f64,
    rate_l: f64,
    rate_r: f64,
    routing: Routing, // what goes where, as it is at this sample
    routing_target: Routing, // where it is going
    routing_moving: bool,
    // What the target was made from: it is made again only when one of these changes.
    routing_mode: DelayMode,
    routing_main_fb: f32,
    routing_plain_fb: f32,
    routing_cross_fb: f32,
    routing_frozen: bool,
    routing_stage: Routing, // half way between where it is going and where it is (see approach)
    character_now: CharacterMode, // changes while the feedback path is held (see Routing.hold)
    settled: bool, // false after a clear: the next sample starts where the controls stand
    time_pull: f32,
    time_rate_alpha: f32,
    routing_alpha: f32,

    sample_rate: f32,

    /// A change of the time is a change of the tape speed. The read distance
    /// is pulled towards where the control stands, its rate of change follows
    /// with a lag of its own and has a limit. With the distance moving at a
    /// rate r the echo sounds at 1 - r times its pitch: the limit keeps it
    /// between an octave down and a fifth up, the lag keeps the pitch from
    /// kinking. Four times the lag in the pull is the critical damping: the
    /// distance arrives without swinging past.
    ///
    /// Before, the distance jumped with the control. Under a held sine that
    /// bent the sound 150 times more sharply than the sine bends by itself:
    /// a click with every step of the knob.
    pub const TIME_PULL_S: f32 = 0.040;
    pub const TIME_RATE_S: f32 = 0.010;
    pub const TIME_RATE_LIMIT: f32 = 0.5;

    // What the characters do to a repeat on each round (the values the
    // counter of the degradation ended at, where it stayed).
    /// The tape's drive with the saturation control at 0; the control adds up to 3.
    const TAPE_DRIVE: f32 = 3.0;
    const TAPE_LOWPASS_HZ: f32 = 2000.0;
    const BBD_LEVELS: f32 = 2048.0; // 11 bit
    const BBD_LOWPASS_HZ: f32 = 3000.0;
    const LOFI_LEVELS: f32 = 256.0; // 8 bit
    const LOFI_LOWPASS_HZ: f32 = 1500.0;

    fn one_pole_alpha(corner_hz: f32, sr: f32) f32 {
        return 1.0 - @exp(-2.0 * std.math.pi * corner_hz / sr);
    }
    /// Feedback, cross feedback, mode and the plain knobs glide in two
    /// stages of this time each.
    pub const ROUTING_S: f32 = 0.005;
    /// A gliding value this close to where it is going is put there: 80 dB
    /// under the signal it scales. Closer than about 1e-5 a value near 1
    /// cannot come in single precision (the step it would have to take is
    /// smaller than the distance between two numbers there): it stood at
    /// 0.9999857 for ever, and a frozen loop lost a little with every round.
    const ARRIVED: f32 = 1e-4;

    /// What the delay does with its two lines, as numbers. A mode is a set
    /// of them, the feedback is in them, and going from one setting to
    /// another is going from one set to the other without a step.
    /// Each four: (left from left, left from right, right from left, right from right).
    pub const Routing = struct {
        /// Into the lines from the input.
        in: [4]f32,
        /// Back into the lines from what comes out of them (before the feedback filters).
        back: [4]f32,
        /// To the output from the lines.
        out: [4]f32,
        /// How much of what comes back goes into the lines as it is, past
        /// filters, character and pitch shift: 1 while frozen (what is in the
        /// lines stays as it is, for as long as one likes), and for a moment
        /// while the character changes (the change happens behind it).
        hold: f32 = 0.0,
        /// The plain knobs glide with the rest: a jump of the width or of
        /// the ducking is a step in the level, a jump of the modulation
        /// depth moves the read distance by up to 20 samples at once.
        width: f32 = 1.0,
        saturation: f32 = 0.0,
        diffusion: f32 = 0.0,
        /// How much of the output goes through the diffusion at all: with
        /// the knob at zero it is passed by, and the way through it is 65 ms
        /// longer than the way past it. Switching between the two is a
        /// fade, not a cut.
        diffuse: f32 = 0.0,
        ducking: f32 = 0.0,
        mod_depth: f32 = 0.0,
        /// The two filters of the feedback path as their coefficients: 1 is
        /// a low-pass that lets everything through, 0 a high-pass that does.
        lp: f32 = 1.0,
        hp: f32 = 0.0,

        /// One step towards `wanted`; false once it is there.
        ///
        /// Two stages, each pulled towards the one before: the first follows
        /// the target, this one follows the first. A single stage sets off
        /// at full speed, which is a kink in every signal the value scales
        /// (measured: the bend of a sine went up by half at the start of a
        /// glide). With two the value sets off at rest.
        fn approach(self: *Routing, stage: *Routing, wanted: *const Routing, alpha: f32) bool {
            var moving = false;
            inline for (std.meta.fields(Routing)) |field| {
                const now_all = &@field(self, field.name);
                const stage_all = &@field(stage, field.name);
                const to_all = &@field(wanted, field.name);
                const many = @typeInfo(field.type) == .array;
                const count = if (many) @typeInfo(field.type).array.len else 1;
                inline for (0..count) |i| {
                    const now: *f32 = if (many) &now_all[i] else now_all;
                    const half: *f32 = if (many) &stage_all[i] else stage_all;
                    const to: f32 = if (many) to_all[i] else to_all.*;
                    half.* += (to - half.*) * alpha;
                    now.* += (half.* - now.*) * alpha;
                    if (@abs(to - half.*) < ARRIVED and @abs(to - now.*) < ARRIVED) {
                        half.* = to;
                        now.* = to;
                    } else moving = true;
                }
            }
            return moving;
        }
    };

    fn routing_for(self: *const Self, main_fb: f32, plain_fb: f32) Routing {
        const half = 0.5 * plain_fb;
        var way: Routing = switch (self.mode) {
            .stereo, .dual => .{ .in = .{ 1, 0, 0, 1 }, .back = .{ main_fb, self.cross_fb, self.cross_fb, main_fb }, .out = .{ 1, 0, 0, 1 } },
            // The input goes into the left line, each line feeds the other.
            .ping_pong => .{ .in = .{ 0.5, 0.5, 0, 0 }, .back = .{ 0, plain_fb, plain_fb, 0 }, .out = .{ 1, 0, 0, 1 } },
            // Both lines carry the same: the mean of the input and of what comes back.
            .mono => .{ .in = .{ 0.5, 0.5, 0.5, 0.5 }, .back = .{ half, half, half, half }, .out = .{ 0.5, 0.5, 0.5, 0.5 } },
        };
        // Frozen: nothing new goes in, everything that comes out goes back
        // in (the feedback is 1 then). The input fades out and the feedback
        // up over the same milliseconds, so the loop that remains has no
        // seam: what is written at its end is what was read at its start.
        if (self.freeze) way.in = .{ 0, 0, 0, 0 };
        way.hold = if (self.freeze or self.character != self.character_now) 1.0 else 0.0;
        way.width = self.width;
        way.saturation = self.saturation;
        way.diffusion = self.diffusion;
        way.diffuse = if (self.diffusion > 0.001) 1.0 else 0.0;
        way.ducking = self.ducking;
        way.mod_depth = self.mod_depth;
        way.lp = self.lp_wanted();
        way.hp = self.hp_wanted();
        return way;
    }

    /// Wide open (above 16 kHz) the low-pass is not there at all: it would
    /// take a little treble with every round. Below 80 Hz the high-pass is
    /// not there. Both used to be switched at these marks; now their
    /// coefficients glide to "not there" and back.
    inline fn lp_wanted(self: *const Self) f32 {
        return if (self.lp_alpha < 0.85) self.lp_alpha else 1.0;
    }

    inline fn hp_wanted(self: *const Self) f32 {
        return if (self.hp_alpha > 0.01) self.hp_alpha else 0.0;
    }

    fn aim_routing(self: *Self, main_fb: f32, plain_fb: f32) void {
        self.routing_mode = self.mode;
        self.routing_main_fb = main_fb;
        self.routing_plain_fb = plain_fb;
        self.routing_cross_fb = self.cross_fb;
        self.routing_frozen = self.freeze;
        self.routing_target = self.routing_for(main_fb, plain_fb);
        self.routing_moving = true;
    }

    fn glide_time(self: *const Self, now: *f64, rate: *f64, target_f32: f32) void {
        const target: f64 = target_f32;
        if (now.* == target and rate.* == 0.0) return;
        const wanted = std.math.clamp((target - now.*) * self.time_pull, -TIME_RATE_LIMIT, TIME_RATE_LIMIT);
        rate.* += (wanted - rate.*) * self.time_rate_alpha;
        now.* += rate.*;
        if (@abs(target - now.*) < 1e-3 and @abs(rate.*) < 1e-5) {
            now.* = target;
            rate.* = 0.0;
        }
    }

    pub fn init(sr: f32) Self {
        return .{
            .delay_l = [_]f32{0.0} ** MAX_DELAY,
            .delay_r = [_]f32{0.0} ** MAX_DELAY,
            .write_pos = 0,
            .time_l = sr * 0.375,
            .time_r = sr * 0.375,
            .feedback = 0.4,
            .mix = 0.0,
            .mode = .stereo,
            .link = true,
            .lp_alpha = 1.0, // fully open (20kHz)
            .hp_alpha = 0.0, // fully open (0Hz)
            .lp_state_l = 0,
            .lp_state_r = 0,
            .hp_state_l = 0,
            .hp_state_r = 0,
            .character = .clean,
            .saturation = 0,
            .tape_lp_alpha = one_pole_alpha(TAPE_LOWPASS_HZ, sr),
            .bbd_lp_alpha = one_pole_alpha(BBD_LOWPASS_HZ, sr),
            .lofi_lp_alpha = one_pole_alpha(LOFI_LOWPASS_HZ, sr),
            .tape_wow_phase = 0,
            .lofi_hold_l = 0,
            .lofi_hold_r = 0,
            .lofi_counter = 0,
            .char_lp_state_l = 0,
            .char_lp_state_r = 0,
            .cross_fb = 0,
            .width = 1.0,
            .diffusion = 0,
            .ap_buf_0 = [_]f32{0.0} ** 311,
            .ap_buf_1 = [_]f32{0.0} ** 577,
            .ap_buf_2 = [_]f32{0.0} ** 839,
            .ap_buf_3 = [_]f32{0.0} ** 1373,
            .ap_pos_0 = 0,
            .ap_pos_1 = 0,
            .ap_pos_2 = 0,
            .ap_pos_3 = 0,
            .ap_buf_r_0 = [_]f32{0.0} ** 331,
            .ap_buf_r_1 = [_]f32{0.0} ** 601,
            .ap_buf_r_2 = [_]f32{0.0} ** 859,
            .ap_buf_r_3 = [_]f32{0.0} ** 1399,
            .ap_pos_r_0 = 0,
            .ap_pos_r_1 = 0,
            .ap_pos_r_2 = 0,
            .ap_pos_r_3 = 0,
            .pitch_semitones = 0,
            .pitch_semitones_2 = 0,
            .freeze = false,
            .resonator = false,
            .ps_grain_buf = [_]f32{0.0} ** PS_LEN,
            .ps_phase_0 = PS_PHASE_0,
            .ps_phase_2 = PS_PHASE_2,
            .ks_lp_state_l = 0,
            .ks_lp_state_r = 0,
            .ducking = 0,
            .duck_env = 0,
            .mod_rate = 0.5,
            .mod_depth = 0,
            .mod_phase = 0,
            .sync = false,
            .bpm = 120.0,
            .note_div = 2,
            .time_now_l = sr * 0.375,
            .time_now_r = sr * 0.375,
            .rate_l = 0,
            .rate_r = 0,
            .routing = .{ .in = .{ 1, 0, 0, 1 }, .back = .{ 0.4, 0, 0, 0.4 }, .out = .{ 1, 0, 0, 1 } },
            .routing_target = .{ .in = .{ 1, 0, 0, 1 }, .back = .{ 0.4, 0, 0, 0.4 }, .out = .{ 1, 0, 0, 1 } },
            .routing_moving = false,
            .routing_mode = .stereo,
            .routing_main_fb = 0.4,
            .routing_plain_fb = 0.4,
            .routing_cross_fb = 0,
            .routing_frozen = false,
            .routing_stage = .{ .in = .{ 1, 0, 0, 1 }, .back = .{ 0.4, 0, 0, 0.4 }, .out = .{ 1, 0, 0, 1 } },
            .character_now = .clean,
            .settled = false,
            .time_pull = 1.0 / (TIME_PULL_S * sr),
            .time_rate_alpha = 1.0 - @exp(-1.0 / (TIME_RATE_S * sr)),
            .routing_alpha = 1.0 - @exp(-1.0 / (ROUTING_S * sr)),
            .sample_rate = sr,
        };
    }

    /// Set delay time from milliseconds.
    pub fn set_time_l_ms(self: *Self, ms: f32) void {
        const samples = ms / 1000.0 * self.sample_rate;
        self.time_l = std.math.clamp(samples, 1.0, @as(f32, MAX_DELAY - 4));
    }

    pub fn set_time_r_ms(self: *Self, ms: f32) void {
        const samples = ms / 1000.0 * self.sample_rate;
        self.time_r = std.math.clamp(samples, 1.0, @as(f32, MAX_DELAY - 4));
    }

    pub fn set_feedback(self: *Self, fb: f32) void {
        self.feedback = std.math.clamp(fb, 0.0, 0.95);
    }

    pub fn set_mix(self: *Self, m: f32) void {
        self.mix = std.math.clamp(m, 0.0, 1.0);
    }

    /// 4-point cubic Hermite interpolation on a delay line.
    pub fn set_mode(self: *Self, m: DelayMode) void {
        self.mode = m;
    }

    pub fn set_link(self: *Self, linked: bool) void {
        self.link = linked;
        if (linked) self.time_r = self.time_l;
    }

    /// Set LP filter cutoff in feedback path. 200-20000 Hz.
    pub fn set_filter_lp(self: *Self, cutoff_hz: f32) void {
        const fc = std.math.clamp(cutoff_hz, 200.0, 20000.0);
        self.lp_alpha = 1.0 - @exp(-2.0 * std.math.pi * fc / self.sample_rate);
    }

    /// Set HP filter cutoff in feedback path. 20-5000 Hz.
    pub fn set_filter_hp(self: *Self, cutoff_hz: f32) void {
        const fc = std.math.clamp(cutoff_hz, 20.0, 5000.0);
        self.hp_alpha = 1.0 - @exp(-2.0 * std.math.pi * fc / self.sample_rate);
    }

    pub fn set_character(self: *Self, c: CharacterMode) void {
        self.character = c;
    }

    pub fn set_saturation(self: *Self, s: f32) void {
        self.saturation = std.math.clamp(s, 0.0, 1.0);
    }

    pub fn set_cross_fb(self: *Self, xfb: f32) void {
        self.cross_fb = std.math.clamp(xfb, 0.0, 0.95);
    }

    pub fn set_width(self: *Self, w: f32) void {
        self.width = std.math.clamp(w, 0.0, 1.0);
    }

    pub fn set_diffusion(self: *Self, d: f32) void {
        self.diffusion = std.math.clamp(d, 0.0, 1.0);
    }

    pub fn set_pitch(self: *Self, semitones: f32) void {
        self.pitch_semitones = std.math.clamp(semitones, -12.0, 12.0);
    }

    pub fn set_pitch_2(self: *Self, semitones: f32) void {
        self.pitch_semitones_2 = std.math.clamp(semitones, -12.0, 12.0);
    }

    pub fn set_freeze(self: *Self, f: bool) void {
        self.freeze = f;
    }

    pub fn set_resonator(self: *Self, r: bool) void {
        self.resonator = r;
    }

    pub fn set_ducking(self: *Self, d: f32) void {
        self.ducking = std.math.clamp(d, 0.0, 1.0);
    }

    pub fn set_mod_rate(self: *Self, rate: f32) void {
        self.mod_rate = std.math.clamp(rate, 0.01, 10.0);
    }

    pub fn set_mod_depth(self: *Self, depth: f32) void {
        self.mod_depth = std.math.clamp(depth, 0.0, 1.0);
    }

    pub fn set_sync(self: *Self, s: bool) void {
        self.sync = s;
    }

    pub fn set_bpm(self: *Self, b: f32) void {
        self.bpm = std.math.clamp(b, 20.0, 300.0);
    }

    pub fn set_note_div(self: *Self, d: u3) void {
        self.note_div = d;
    }

    /// Pitch shift via dual-grain overlap-add.
    /// Two grains of 2048 samples, offset by 50%, with Hanning windows.
    /// Returns pitch-shifted version of input sample.
    /// Two grains of an interval at `phase`: each reads behind the write
    /// position by a delay that sweeps over the grain and jumps back where the
    /// grain's window is zero; the windows of the two, half a grain apart, add
    /// up to one. The grains read at fixed places of the buffer before, and
    /// where a read crossed the write the output jumped: a click (#531).
    inline fn shifted(self: *const Self, phase: f32, wr: u32) f32 {
        var out: f32 = 0;
        inline for ([_]f32{ 0.0, 0.5 }) |offset| {
            var p = phase + offset;
            if (p >= 1.0) p -= 1.0;
            const back = PS_MARGIN + p * PS_SPAN;
            const whole = @ceil(back);
            const frac = whole - back;
            const idx = wr -% @as(u32, @intFromFloat(whole));
            const a = self.ps_grain_buf[idx & PS_MASK];
            const b = self.ps_grain_buf[(idx +% 1) & PS_MASK];
            const w = @sin(std.math.pi * p);
            out += (a + (b - a) * frac) * w * w;
        }
        return out;
    }

    /// A phase advanced for one sample at the pitch ratio `ratio`: the delay
    /// shrinks by ratio - 1 samples a sample, so the read runs `ratio` times
    /// as fast as the write.
    inline fn advance(phase: *f32, ratio: f32) void {
        var p = phase.* + (1.0 - ratio) / PS_SPAN;
        if (p >= 1.0) p -= 1.0;
        if (p < 0.0) p += 1.0;
        phase.* = p;
    }

    inline fn pitch_shift(self: *Self, input: f32) f32 {
        const one = @abs(self.pitch_semitones) >= 0.01;
        const two = @abs(self.pitch_semitones_2) >= 0.01;
        if (!one and !two) return input;
        const wr = self.write_pos & PS_MASK;
        self.ps_grain_buf[wr] = input;
        var result = input;
        if (one) {
            result = self.shifted(self.ps_phase_0, wr);
            advance(&self.ps_phase_0, @exp2(self.pitch_semitones / 12.0));
        }
        if (two) {
            // The second interval (a shimmer chord): its own grains, mixed
            // in half and half. It read at a place computed from the write
            // position as a float, which lost its samples after minutes.
            result = result * 0.5 + self.shifted(self.ps_phase_2, wr) * 0.5;
            advance(&self.ps_phase_2, @exp2(self.pitch_semitones_2 / 12.0));
        }
        return result;
    }

    /// Single allpass filter: out = -g*input + buf[read] + g*out_written
    inline fn allpass_process(buf: anytype, pos: *u32, input: f32, g: f32) f32 {
        const len: u32 = @intCast(buf.len);
        const read = buf.*[pos.* % len];
        const out = -g * input + read;
        buf.*[pos.* % len] = input + g * out;
        pos.* = (pos.* + 1) % len;
        return out;
    }

    fn clear_diffusion(self: *Self) void {
        @memset(&self.ap_buf_0, 0.0);
        @memset(&self.ap_buf_1, 0.0);
        @memset(&self.ap_buf_2, 0.0);
        @memset(&self.ap_buf_3, 0.0);
        @memset(&self.ap_buf_r_0, 0.0);
        @memset(&self.ap_buf_r_1, 0.0);
        @memset(&self.ap_buf_r_2, 0.0);
        @memset(&self.ap_buf_r_3, 0.0);
    }

    /// 4-stage allpass cascade for diffusion, each side through its own.
    inline fn apply_diffusion(self: *Self, in_l: f32, in_r: f32) [2]f32 {
        const way = &self.routing;
        // The all-passes always run, also while the diffusion is at 0
        // (they are four plain delays then, and nothing of them is heard):
        // so they hold what went before when the control is turned up.
        // They used to start empty at that moment, and 6.5 ms later, at
        // the end of the first of them, the sound arrived in the middle of
        // a wave: a step.
        const g = way.diffusion * 0.7; // max coeff 0.7 for stability
        var l = allpass_process(&self.ap_buf_0, &self.ap_pos_0, in_l, g);
        l = allpass_process(&self.ap_buf_1, &self.ap_pos_1, l, g);
        l = allpass_process(&self.ap_buf_2, &self.ap_pos_2, l, g);
        l = allpass_process(&self.ap_buf_3, &self.ap_pos_3, l, g);
        var r = allpass_process(&self.ap_buf_r_0, &self.ap_pos_r_0, in_r, g);
        r = allpass_process(&self.ap_buf_r_1, &self.ap_pos_r_1, r, g);
        r = allpass_process(&self.ap_buf_r_2, &self.ap_pos_r_2, r, g);
        r = allpass_process(&self.ap_buf_r_3, &self.ap_pos_r_3, r, g);
        return .{ in_l + way.diffuse * (l - in_l), in_r + way.diffuse * (r - in_r) };
    }

    /// Apply feedback filters + character processing to a sample in the feedback path.
    inline fn process_feedback(self: *Self, sample: f32, lp_state: *f32, hp_state: *f32, char_lp_state: *f32) f32 {
        var s = sanitize_audio_sample(sample);

        // HP filter (remove rumble) — complementary HP via LP subtraction
        const hp = self.routing.hp;
        if (hp > 0.0) {
            hp_state.* += hp * (s - hp_state.*);
            s = s - hp_state.*;
        } else {
            hp_state.* = 0;
        }

        // LP filter (dampen highs) — 1-pole lowpass
        const lp = self.routing.lp;
        if (lp < 1.0) {
            lp_state.* += lp * (s - lp_state.*);
            s = lp_state.*;
        } else {
            // Not there; it keeps following the signal, so that closing it
            // starts from where the signal is.
            lp_state.* = s;
        }

        // The character of the loop. A repeat goes through it once a
        // round, so each repeat is more of it than the one before: the
        // degradation that grows with the repeats is the loop itself. (A
        // counter was meant to do that. It rose from 0 to 1 within the
        // first delay time after a clear and stayed there: a constant.)
        // Character LP uses its own state to avoid interfering with main LP
        switch (self.character_now) {
            .clean => {},
            .tape => {
                // Tape compresses what is loud and leaves what is quiet as
                // it is: tanh(s d) / d has a slope of 1 at zero. It was
                // divided by tanh(d), which keeps a full-scale peak where
                // it is and raises everything below: a quiet repeat by
                // 3 / tanh 3, 9.6 dB. At the default feedback of 0.4 a
                // round then gained 1.6 dB, and the repeats grew to the
                // level where the tanh held them instead of dying away.
                const drive = TAPE_DRIVE + self.routing.saturation * 3.0;
                s = std.math.tanh(s * drive) / drive;
                char_lp_state.* += self.tape_lp_alpha * (s - char_lp_state.*);
                s = char_lp_state.*;
            },
            .bbd => {
                // BBD: smooth bit reduction emulating MN3xxx analog bucket-brigade
                // Blend quantized with original for smoother transitions
                const quantized = @round(s * BBD_LEVELS) / BBD_LEVELS;
                s = s * 0.3 + quantized * 0.7;
                // LP at 3kHz — 2 cascaded passes (smooth but preserves character)
                char_lp_state.* += self.bbd_lp_alpha * (s - char_lp_state.*);
                s = char_lp_state.*;
                char_lp_state.* += self.bbd_lp_alpha * (s - char_lp_state.*);
                s = char_lp_state.*;
            },
            .lofi => {
                // Lo-Fi: bitcrush with LP smoothing
                const quantized = @round(s * LOFI_LEVELS) / LOFI_LEVELS;
                s = s * 0.2 + quantized * 0.8;
                // 2 cascaded passes
                char_lp_state.* += self.lofi_lp_alpha * (s - char_lp_state.*);
                s = char_lp_state.*;
                char_lp_state.* += self.lofi_lp_alpha * (s - char_lp_state.*);
                s = char_lp_state.*;
            },
        }

        return sanitize_audio_sample(s);
    }

    /// Process one stereo sample pair. Returns [L, R].
    pub fn process_stereo(self: *Self, in_l: f32, in_r: f32) [2]f32 {
        // Tempo sync: override time from BPM + note division
        var eff_time_l = self.time_l;
        var eff_time_r = if (self.link) self.time_l else self.time_r;
        if (self.sync) {
            const div = @as(NoteDivision, @enumFromInt(self.note_div));
            const sync_samples = (60.0 / self.bpm) * div.factor() * self.sample_rate;
            eff_time_l = std.math.clamp(sync_samples, 1.0, @as(f32, MAX_DELAY - 4));
            eff_time_r = eff_time_l;
        }

        // Karplus-Strong: when resonator=true and time<50ms, use KS damping
        const ks_active = self.resonator and eff_time_l < self.sample_rate * 0.05;
        const eff_feedback = if (ks_active) 0.999 else if (self.freeze) 1.0 else self.feedback;

        // Cross-feedback matrix: clamp total feedback for stability
        const fb_limit: f32 = if (self.freeze) 1.0 else 0.95;
        const total_fb = @min(eff_feedback + self.cross_fb, fb_limit);
        const main_fb = if (self.cross_fb > 0.001) total_fb - self.cross_fb else eff_feedback;

        // What goes where and how much is a set of numbers (see Routing),
        // and the set glides: no control is jumped to. It is made again
        // only when a control has moved.
        const aimed = &self.routing_target;
        const hold_wanted: f32 = if (self.freeze or self.character != self.character_now) 1.0 else 0.0;
        if (!self.settled or self.mode != self.routing_mode or main_fb != self.routing_main_fb or eff_feedback != self.routing_plain_fb or
            self.cross_fb != self.routing_cross_fb or self.freeze != self.routing_frozen or hold_wanted != aimed.hold or
            self.width != aimed.width or self.saturation != aimed.saturation or self.diffusion != aimed.diffusion or
            self.ducking != aimed.ducking or self.mod_depth != aimed.mod_depth or self.lp_wanted() != aimed.lp or self.hp_wanted() != aimed.hp)
        {
            self.aim_routing(main_fb, eff_feedback);
        }
        // After a clear there is nothing to glide from: everything starts
        // where the controls stand.
        if (!self.settled) {
            self.time_now_l = eff_time_l;
            self.time_now_r = eff_time_r;
            self.rate_l = 0.0;
            self.rate_r = 0.0;
            self.character_now = self.character;
            self.aim_routing(main_fb, eff_feedback);
            self.routing = self.routing_target;
            self.routing_stage = self.routing_target;
            self.routing_moving = false;
            self.settled = true;
        }
        if (self.routing_moving) self.routing_moving = self.routing.approach(&self.routing_stage, &self.routing_target, self.routing_alpha);
        // A new character takes over while nothing passes through the old one.
        if (self.character != self.character_now and self.routing.hold == 1.0) {
            self.character_now = self.character;
            self.char_lp_state_l = 0;
            self.char_lp_state_r = 0;
            self.lofi_counter = 0;
        }
        const way = &self.routing;

        // Modulation: sine LFO → time wobble (chorus-like effect on echoes)
        var mod_offset: f32 = 0;
        if (way.mod_depth > 0.0) {
            mod_offset = @sin(self.mod_phase * std.math.pi * 2.0) * way.mod_depth * 20.0;
            self.mod_phase += self.mod_rate / self.sample_rate;
            if (self.mod_phase >= 1.0) self.mod_phase -= 1.0;
        }

        // Ducking: envelope follower on dry input
        if (way.ducking > 0.0) {
            const dry_abs = @max(@abs(in_l), @abs(in_r));
            // Attack fast (1ms), release slow (100ms)
            const atk = 1.0 - @exp(-2.0 * std.math.pi * 1000.0 / self.sample_rate);
            const rel = 1.0 - @exp(-2.0 * std.math.pi * 10.0 / self.sample_rate);
            if (dry_abs > self.duck_env) {
                self.duck_env += atk * (dry_abs - self.duck_env);
            } else {
                self.duck_env += rel * (dry_abs - self.duck_env);
            }
        }

        // Frozen, the lines are read a whole number of samples back: between
        // samples every round through the interpolation would cost treble.
        self.glide_time(&self.time_now_l, &self.rate_l, if (self.freeze) @round(eff_time_l) else eff_time_l);
        self.glide_time(&self.time_now_r, &self.rate_r, if (self.freeze) @round(eff_time_r) else eff_time_r);

        // The modulation moves the right the opposite way (stereo width).
        const far_l: f32 = @floatCast(self.time_now_l + mod_offset);
        const far_r: f32 = @floatCast(self.time_now_r - mod_offset);
        if (self.stale <= self.write_pos) self.stale = 0;
        const old = self.stale != 0;
        const delayed_l = sanitize_audio_sample(if (old) read_past_stale(&self.delay_l, self.write_pos, far_l, self.stale) else read_back(&self.delay_l, self.write_pos, far_l));
        const delayed_r = sanitize_audio_sample(if (old) read_past_stale(&self.delay_r, self.write_pos, far_r, self.stale) else read_back(&self.delay_r, self.write_pos, far_r));

        // Feedback path: delayed → filter → character → pitch shift → write back
        const wp = self.write_pos & MASK;

        // Karplus-Strong damping: simple 1-pole LP in feedback (replaces normal filters)
        if (ks_active) {
            // KS: avg of current and previous (1-pole LP with alpha=0.5)
            const ks_l = delayed_l * main_fb;
            const ks_r = delayed_r * main_fb;
            self.ks_lp_state_l = (ks_l + self.ks_lp_state_l) * 0.5;
            self.ks_lp_state_r = (ks_r + self.ks_lp_state_r) * 0.5;
            // Freeze: don't write new input
            if (self.freeze) {
                self.delay_l[wp] = sanitize_audio_sample(self.ks_lp_state_l);
                self.delay_r[wp] = sanitize_audio_sample(self.ks_lp_state_r);
            } else {
                self.delay_l[wp] = sanitize_audio_sample(in_l + self.ks_lp_state_l);
                self.delay_r[wp] = sanitize_audio_sample(in_r + self.ks_lp_state_r);
            }
        } else {
            const back_l = delayed_l * way.back[0] + delayed_r * way.back[1];
            const back_r = delayed_l * way.back[2] + delayed_r * way.back[3];
            var fb_l = back_l;
            var fb_r = back_r;
            if (way.hold < 1.0) {
                fb_l = self.process_feedback(back_l, &self.lp_state_l, &self.hp_state_l, &self.char_lp_state_l);
                fb_r = self.process_feedback(back_r, &self.lp_state_r, &self.hp_state_r, &self.char_lp_state_r);
                // Pitch shift in feedback path (shimmer)
                fb_l = self.pitch_shift(fb_l);
                fb_r = self.pitch_shift(fb_r);
                if (way.hold > 0.0) {
                    fb_l += way.hold * (back_l - fb_l);
                    fb_r += way.hold * (back_r - fb_r);
                }
            }
            self.delay_l[wp] = sanitize_audio_sample(in_l * way.in[0] + in_r * way.in[1] + fb_l);
            self.delay_r[wp] = sanitize_audio_sample(in_l * way.in[2] + in_r * way.in[3] + fb_r);
        }
        // Advance tape wow phase
        if (self.character_now == .tape) {
            self.tape_wow_phase += 0.3 / self.sample_rate; // ~0.3Hz wow
            if (self.tape_wow_phase > 1.0) self.tape_wow_phase -= 1.0;
        }
        // The lines always run, frozen or not. (They used to stand still
        // while frozen: the read distance then pointed at one and the same
        // sample, and "freeze" gave that one sample for ever, a constant.)
        self.write_pos +%= 1;
        if (self.write_pos & MASK == 0) self.went_round = true;

        // Output: mono mode outputs same signal to both channels
        var out_l = delayed_l * way.out[0] + delayed_r * way.out[1];
        var out_r = delayed_l * way.out[2] + delayed_r * way.out[3];

        // Diffusion: 4-stage allpass cascade smears transients, each side
        // through its own (of different lengths, so the sides differ).
        const diffused = self.apply_diffusion(out_l, out_r);
        out_l = diffused[0];
        out_r = diffused[1];

        // Width: M/S processing (0=mono, 1=original stereo)
        if (way.width < 1.0) {
            const mid = (out_l + out_r) * 0.5;
            const side = (out_l - out_r) * 0.5;
            out_l = mid + side * way.width;
            out_r = mid - side * way.width;
        }

        // Ducking: reduce wet signal when dry input is present
        const duck_gain = if (way.ducking > 0.0) 1.0 - way.ducking * self.duck_env else 1.0;

        // Dry/wet mix with ducking
        return .{
            sanitize_audio_sample(in_l * (1.0 - self.mix) + out_l * self.mix * duck_gain),
            sanitize_audio_sample(in_r * (1.0 - self.mix) + out_r * self.mix * duck_gain),
        };
    }

    /// The modulation, the tape's wow and the grains of the pitch shifter
    /// from their start, as at power-up: two takes after a System Reset move
    /// alike (#513; the grains went on, and an echo an octave up came out
    /// another one for every wait before the note).
    pub fn reset_motion(self: *Self) void {
        self.mod_phase = 0;
        self.tape_wow_phase = 0;
        self.ps_phase_0 = PS_PHASE_0;
        self.ps_phase_2 = PS_PHASE_2;
    }

    /// Clear all delay state.
    pub fn clear(self: *Self) void {
        self.clear_later();
        _ = self.clear_step(std.math.maxInt(usize));
    }

    /// Up to `bytes` of what a clear left in the lines, from the end down to
    /// where they have been written again. Returns how many it cleared.
    pub fn clear_step(self: *Self, bytes: usize) usize {
        const to = @max(self.stale -| @min(bytes / (2 * @sizeOf(f32)), MAX_DELAY), self.write_pos);
        if (self.stale <= to) {
            if (self.stale <= self.write_pos) self.stale = 0;
            return 0;
        }
        const count = self.stale - to;
        @memset(self.delay_l[to..self.stale], 0.0);
        @memset(self.delay_r[to..self.stale], 0.0);
        self.stale = if (to == self.write_pos) 0 else @intCast(to);
        return 2 * @sizeOf(f32) * count;
    }

    /// As `clear`, but for the lines, two megabytes: what they hold is
    /// marked as old, for `clear_step` to clear piece by piece. A sound
    /// that comes before that is done never meets it (read_past_stale).
    pub fn clear_later(self: *Self) void {
        self.stale = if (self.went_round) MAX_DELAY else @max(self.stale, @min(self.write_pos, MAX_DELAY));
        self.went_round = false;
        self.write_pos = 0;
        self.settled = false;
        self.lp_state_l = 0;
        self.lp_state_r = 0;
        self.hp_state_l = 0;
        self.hp_state_r = 0;
        self.tape_wow_phase = 0;
        self.lofi_hold_l = 0;
        self.lofi_hold_r = 0;
        // Diffusion allpass buffers
        self.clear_diffusion();
        self.ap_pos_0 = 0;
        self.ap_pos_1 = 0;
        self.ap_pos_2 = 0;
        self.ap_pos_3 = 0;
        self.ap_pos_r_0 = 0;
        self.ap_pos_r_1 = 0;
        self.ap_pos_r_2 = 0;
        self.ap_pos_r_3 = 0;
        self.lofi_counter = 0;
        self.char_lp_state_l = 0;
        self.char_lp_state_r = 0;
        // Pitch shift
        @memset(&self.ps_grain_buf, 0.0);
        self.ps_phase_0 = PS_PHASE_0;
        self.ps_phase_2 = PS_PHASE_2;
        self.ks_lp_state_l = 0;
        self.ks_lp_state_r = 0;
    }
};

// ── StereoDelay Tests ────────────────────────────────────────────────

/// A stereo delay for a test, on the heap: it is two megabytes, and with the
/// temporaries of a debug build it does not fit the stack of a test thread.
fn heap_stereo_delay(sample_rate: f32) !*StereoDelay {
    const dly = try std.testing.allocator.create(StereoDelay);
    dly.* = StereoDelay.init(sample_rate);
    return dly;
}

test "stereo delay: cleared piece by piece or not at all before the next sound, it plays as a new one" {
    // The lines full of old sound, written a little way or past their end.
    for ([_]u32{ 6_000, MAX_DELAY + 5 }) |before| {
        // The time in samples, and how much is cleared between two samples.
        for ([_]f32{ 1.0, 3.4, 480.0, 18_000.0, 0.7 * @as(f32, MAX_DELAY), MAX_DELAY - 4 }) |time| for ([_]usize{ 0, 1024, std.math.maxInt(usize) }) |bytes| {
            var both: [2]*StereoDelay = undefined;
            both[0] = try heap_stereo_delay(48_000.0);
            defer std.testing.allocator.destroy(both[0]);
            both[1] = try heap_stereo_delay(48_000.0);
            defer std.testing.allocator.destroy(both[1]);
            for (both) |d| {
                d.set_mix(1.0);
                d.set_feedback(0.8);
                d.set_link(true);
                d.time_l = time;
                // It reads up to 20 samples nearer and further.
                d.set_mod_depth(1.0);
                d.set_mod_rate(7.0);
            }
            var prng = std.Random.DefaultPrng.init(before);
            const random = prng.random();
            for (both[0].delay_l[0..@min(before, MAX_DELAY)], both[0].delay_r[0..@min(before, MAX_DELAY)]) |*l, *r| {
                l.* = random.float(f32) - 0.5;
                r.* = -l.*;
            }
            both[0].write_pos = before - 10;
            for (0..10) |_| _ = both[0].process_stereo(0.5, 0.5);
            // Twice: the second finds the first not done.
            both[0].clear_later();
            for (0..10) |_| _ = both[0].process_stereo(0.5, -0.5);
            both[0].clear_later();
            for (both) |d| {
                d.reset_motion();
                d.duck_env = 0.0;
            }
            // Reading has cleared nothing, however long the echo.
            try std.testing.expectEqual(@min(before, MAX_DELAY), both[0].stale);
            // Once longer than the lines, where nothing but the sound clears them.
            const long = bytes == 0 and time == 480.0;
            for (0..if (long) MAX_DELAY + 9_000 else 9_000) |i| {
                const l = if (i % 5_000 < 300) random.float(f32) - 0.5 else 0.0;
                const a = both[0].process_stereo(l, -l);
                const b = both[1].process_stereo(l, -l);
                if (a[0] != b[0] or a[1] != b[1]) {
                    std.debug.print("\n  after {d}, time {d}, {d} bytes a sample: sample {d} is {d} and {d}, of a new one {d} and {d}\n", .{ before, time, bytes, i, a[0], a[1], b[0], b[1] });
                    return error.TestUnexpectedResult;
                }
                if (bytes > 0) _ = both[0].clear_step(bytes);
            }
            if (long or bytes > 0) try std.testing.expectEqual(@as(u32, 0), both[0].stale);
        };
    }
}

test "stereo delay: echo at correct time" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(10.0); // ~441 samples
    dly.set_time_r_ms(10.0);
    dly.set_feedback(0.0);
    dly.set_mix(1.0);

    // Feed impulse
    _ = dly.process_stereo(1.0, 1.0);

    // Silence until echo
    var echo_sample: u32 = 0;
    for (1..500) |i| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.01 and echo_sample == 0) {
            echo_sample = @intCast(i);
        }
    }

    // Echo should appear near sample 441 (10ms @ 44.1kHz), Hermite spreads ±2
    try std.testing.expect(echo_sample >= 438);
    try std.testing.expect(echo_sample <= 444);
}

test "stereo delay: feedback creates repeating echoes" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(1.0); // ~44 samples, short for fast test
    dly.set_time_r_ms(1.0);
    dly.set_feedback(0.7);
    dly.set_mix(1.0);

    _ = dly.process_stereo(1.0, 1.0);

    var peaks: u32 = 0;
    var was_quiet = true;
    for (0..500) |_| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.01 and was_quiet) {
            peaks += 1;
            was_quiet = false;
        } else if (@abs(out[0]) < 0.001) {
            was_quiet = true;
        }
    }

    try std.testing.expect(peaks >= 3);
}

test "stereo delay: mix=0 passes dry unchanged" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_mix(0.0);
    dly.set_feedback(0.0);

    const out = dly.process_stereo(0.42, 0.73);
    try std.testing.expectApproxEqAbs(@as(f32, 0.42), out[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.73), out[1], 0.0001);
}

test "stereo delay: mix=1 returns only delayed signal" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_mix(1.0);
    dly.set_feedback(0.0);
    dly.time_l = 5.0;
    dly.time_r = 5.0;

    // First sample: no delayed content yet → output should be ~0
    const out = dly.process_stereo(1.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), out[0], 0.05);
}

test "stereo delay: independent L/R times" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_link(false); // Must unlink for independent times
    dly.set_time_l_ms(5.0); // ~220 samples
    dly.set_time_r_ms(10.0); // ~441 samples
    dly.set_feedback(0.0);
    dly.set_mix(1.0);

    _ = dly.process_stereo(1.0, 1.0);

    var echo_l: u32 = 0;
    var echo_r: u32 = 0;
    for (1..500) |i| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.01 and echo_l == 0) echo_l = @intCast(i);
        if (@abs(out[1]) > 0.01 and echo_r == 0) echo_r = @intCast(i);
    }

    // L echo should come first (~220), R echo later (~441)
    try std.testing.expect(echo_l < echo_r);
    try std.testing.expect(echo_l >= 218 and echo_l <= 224);
    try std.testing.expect(echo_r >= 438 and echo_r <= 444);
}

test "stereo delay: no NaN/Inf after 100k samples" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(375.0);
    dly.set_time_r_ms(375.0);
    dly.set_feedback(0.9);
    dly.set_mix(0.5);

    for (0..100_000) |i| {
        const input: f32 = if (i % 1000 == 0) 0.5 else 0.0;
        const out = dly.process_stereo(input, input);
        try std.testing.expect(!std.math.isNan(out[0]));
        try std.testing.expect(!std.math.isNan(out[1]));
        try std.testing.expect(!std.math.isInf(out[0]));
        try std.testing.expect(!std.math.isInf(out[1]));
    }
}

test "stereo delay: subnormal feedback values are flushed" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(1.0);
    dly.set_time_r_ms(1.0);
    dly.set_feedback(0.9);
    dly.set_mix(1.0);

    _ = dly.process_stereo(1.0e-30, -1.0e-30);
    try std.testing.expectEqual(@as(f32, 0.0), dly.delay_l[0]);
    try std.testing.expectEqual(@as(f32, 0.0), dly.delay_r[0]);
}

test "stereo delay: clear resets state" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_feedback(0.8);
    dly.set_mix(1.0);
    dly.time_l = 10.0;
    dly.time_r = 10.0;

    _ = dly.process_stereo(1.0, 1.0);
    for (0..100) |_| _ = dly.process_stereo(0.0, 0.0);

    dly.clear();
    const out = dly.process_stereo(0.0, 0.0);
    try std.testing.expectEqual(@as(f32, 0.0), out[0]);
    try std.testing.expectEqual(@as(f32, 0.0), out[1]);
}

test "stereo delay: ping-pong alternates L/R" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(2.0); // ~88 samples
    dly.set_time_r_ms(2.0);
    dly.set_feedback(0.7);
    dly.set_mix(1.0);
    dly.set_mode(.ping_pong);
    dly.set_link(true);

    // Feed impulse only to L channel
    _ = dly.process_stereo(1.0, 0.0);

    // Track which channel has energy first after each delay period
    var l_first = false;
    var r_first = false;
    var l_peak: f32 = 0;
    var r_peak: f32 = 0;
    for (0..300) |_| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.05 and !l_first and !r_first) {
            l_first = true;
            l_peak = @abs(out[0]);
        }
        if (@abs(out[1]) > 0.05 and l_first and !r_first) {
            r_first = true;
            r_peak = @abs(out[1]);
        }
    }

    // Ping-pong: Input L → first echo should appear in R (cross-feed)
    // then next echo in L, etc.
    try std.testing.expect(l_first); // L had energy (from original input echo)
    try std.testing.expect(r_first); // R got energy from cross-feed
}

test "stereo delay: mono mode outputs identical L/R" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(2.0);
    dly.set_feedback(0.5);
    dly.set_mix(1.0);
    dly.set_mode(.mono);

    // Asymmetric input
    _ = dly.process_stereo(1.0, 0.3);

    for (0..200) |_| {
        const out = dly.process_stereo(0.0, 0.0);
        // In mono mode, L and R should be identical
        try std.testing.expectApproxEqAbs(out[0], out[1], 0.0001);
    }
}

test "stereo delay: dual mode allows different L/R times" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(2.0); // ~88 samples
    dly.set_time_r_ms(4.0); // ~176 samples
    dly.set_feedback(0.0);
    dly.set_mix(1.0);
    dly.set_mode(.dual);
    dly.set_link(false); // MUST unlink for independent times

    _ = dly.process_stereo(1.0, 1.0);

    var echo_l: u32 = 0;
    var echo_r: u32 = 0;
    for (1..300) |i| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.01 and echo_l == 0) echo_l = @intCast(i);
        if (@abs(out[1]) > 0.01 and echo_r == 0) echo_r = @intCast(i);
    }

    // L echo at ~88 samples, R at ~176 — L must come first
    try std.testing.expect(echo_l > 0);
    try std.testing.expect(echo_r > 0);
    try std.testing.expect(echo_l < echo_r);
}

test "stereo delay: link forces time_r = time_l" {
    const dly = try heap_stereo_delay(44100.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(5.0);
    dly.set_time_r_ms(10.0);
    dly.set_link(true);

    // With link, effective time_r should equal time_l
    dly.set_mix(1.0);
    dly.set_feedback(0.0);

    _ = dly.process_stereo(1.0, 1.0);

    var echo_l: u32 = 0;
    var echo_r: u32 = 0;
    for (1..500) |i| {
        const out = dly.process_stereo(0.0, 0.0);
        if (@abs(out[0]) > 0.01 and echo_l == 0) echo_l = @intCast(i);
        if (@abs(out[1]) > 0.01 and echo_r == 0) echo_r = @intCast(i);
    }

    // Both should appear at the same time (within Hermite spread)
    const diff = if (echo_l > echo_r) echo_l - echo_r else echo_r - echo_l;
    try std.testing.expect(diff <= 2);
}

test "stereo delay: ping-pong steady-state L louder than R" {
    const dly = try heap_stereo_delay(48000.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(10.0); // short for fast convergence
    dly.set_time_r_ms(10.0);
    dly.set_feedback(0.6);
    dly.set_mix(1.0); // wet only
    dly.set_mode(.ping_pong);
    dly.set_link(true);

    // Sustained mono input (sine)
    const sr: usize = 48000;
    var sum_l: f64 = 0;
    var sum_r: f64 = 0;
    const total: usize = sr * 2;
    for (0..total) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr));
        const input: f32 = @sin(t * 261.63 * std.math.pi * 2.0) * 0.5;
        const out = dly.process_stereo(input, input);
        // Only measure after 0.5s (steady state)
        if (i > sr / 2) {
            sum_l += @as(f64, out[0]) * @as(f64, out[0]);
            sum_r += @as(f64, out[1]) * @as(f64, out[1]);
        }
    }
    const count: f64 = @floatFromInt(total - sr / 2);
    const rms_l = @sqrt(sum_l / count);
    const rms_r = @sqrt(sum_r / count);
    const diff_db = 20.0 * @log10(rms_l / (rms_r + 1e-20));
    std.debug.print("\nPing-Pong: L={d:.4} R={d:.4} diff={d:.1}dB\n", .{ rms_l, rms_r, diff_db });
    // L should be louder by ~4dB (1/feedback)
    try std.testing.expect(diff_db > 2.0);
}

test "stereo delay: width=0 makes ping-pong mono" {
    const dly = try heap_stereo_delay(48000.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(10.0);
    dly.set_time_r_ms(10.0);
    dly.set_feedback(0.6);
    dly.set_mix(1.0);
    dly.set_mode(.ping_pong);
    dly.set_link(true);
    dly.set_width(0.0); // MONO

    const sr: usize = 48000;
    var max_diff: f64 = 0;
    const total: usize = sr; // 1s
    for (0..total) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr));
        const input: f32 = @sin(t * 261.63 * std.math.pi * 2.0) * 0.5;
        const out = dly.process_stereo(input, input);
        if (i > sr / 4) { // skip initial transient
            const diff: f64 = @abs(@as(f64, out[0]) - @as(f64, out[1]));
            if (diff > max_diff) max_diff = diff;
        }
    }
    std.debug.print("\nWidth=0 PP: max L/R diff = {d:.6}\n", .{max_diff});
    // With width=0, L and R should be identical
    try std.testing.expect(max_diff < 0.001);
}

test "stereo delay: cross-feedback increases L/R similarity" {
    const sr: f32 = 48000.0;
    // Unlinked, different times → L and R are different
    const dly_no = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly_no);
    dly_no.set_time_l_ms(5.0);
    dly_no.set_time_r_ms(10.0);
    dly_no.set_feedback(0.6);
    dly_no.set_mix(1.0);
    dly_no.set_link(false);
    dly_no.set_cross_fb(0.0);

    const dly_xfb = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly_xfb);
    dly_xfb.set_time_l_ms(5.0);
    dly_xfb.set_time_r_ms(10.0);
    dly_xfb.set_feedback(0.4);
    dly_xfb.set_mix(1.0);
    dly_xfb.set_link(false);
    dly_xfb.set_cross_fb(0.5);

    // Feed impulse + silence
    _ = dly_no.process_stereo(1.0, 1.0);
    _ = dly_xfb.process_stereo(1.0, 1.0);

    var sum_diff_no: f64 = 0;
    var sum_diff_xfb: f64 = 0;
    for (0..2000) |_| {
        const out_no = dly_no.process_stereo(0.0, 0.0);
        const out_xfb = dly_xfb.process_stereo(0.0, 0.0);
        sum_diff_no += @abs(@as(f64, out_no[0]) - @as(f64, out_no[1]));
        sum_diff_xfb += @abs(@as(f64, out_xfb[0]) - @as(f64, out_xfb[1]));
    }

    std.debug.print("\nCross-FB: no_xfb diff={d:.4}, xfb diff={d:.4}\n", .{ sum_diff_no, sum_diff_xfb });
    // With cross-feedback, L/R should be MORE similar (lower diff)
    try std.testing.expect(sum_diff_xfb < sum_diff_no);
}

test "stereo delay: LP filter darkens echoes in tail" {
    // Feed white noise impulse, then silence. Compare zero-crossing rate
    // of 1st echo vs 4th echo. With LP=2kHz, later echoes should have
    // dramatically fewer zero-crossings (less HF content).
    const sr: f32 = 48000.0;
    const delay_ms: f32 = 10.0; // 480 samples
    const delay_samples: u32 = @intFromFloat(delay_ms / 1000.0 * sr);

    // Test with LP filter at 2kHz.
    // Two delays of 2 MB each do not fit on the stack of a test-runner
    // thread next to their temporaries (the test crashed with a stack
    // overflow and took the whole run with it): they live on the heap.
    const dly_lp = try std.testing.allocator.create(StereoDelay);
    defer std.testing.allocator.destroy(dly_lp);
    dly_lp.* = StereoDelay.init(sr);
    dly_lp.set_time_l_ms(delay_ms);
    dly_lp.set_time_r_ms(delay_ms);
    dly_lp.set_feedback(0.85); // high feedback for many echoes
    dly_lp.set_mix(1.0); // wet only
    dly_lp.set_filter_lp(2000.0); // LP at 2kHz

    // Test without LP filter (20kHz = fully open)
    const dly_open = try std.testing.allocator.create(StereoDelay);
    defer std.testing.allocator.destroy(dly_open);
    dly_open.* = StereoDelay.init(sr);
    dly_open.set_time_l_ms(delay_ms);
    dly_open.set_time_r_ms(delay_ms);
    dly_open.set_feedback(0.85);
    dly_open.set_mix(1.0);
    dly_open.set_filter_lp(20000.0); // LP wide open

    // Feed white noise burst (200 samples ≈ 4ms)
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    for (0..200) |_| {
        const noise = rng.float(f32) * 2.0 - 1.0;
        _ = dly_lp.process_stereo(noise, noise);
        _ = dly_open.process_stereo(noise, noise);
    }

    // Now silence — measure zero-crossing rate per echo window
    // Echo 1 starts at sample ~480, echo 4 starts at ~1920
    const total_silence = delay_samples * 6;
    var lp_samples: [delay_samples * 6]f32 = undefined;
    var open_samples: [delay_samples * 6]f32 = undefined;

    for (0..total_silence) |i| {
        const out_lp = dly_lp.process_stereo(0.0, 0.0);
        const out_open = dly_open.process_stereo(0.0, 0.0);
        lp_samples[i] = out_lp[0];
        open_samples[i] = out_open[0];
    }

    // Count zero-crossings in echo 1 (samples 0..480) and echo 4 (1440..1920)
    const echo1_start = 0;
    const echo1_end = delay_samples;
    const echo4_start = delay_samples * 3;
    const echo4_end = delay_samples * 4;

    var zc_lp_echo1: u32 = 0;
    var zc_lp_echo4: u32 = 0;
    var zc_open_echo1: u32 = 0;
    var zc_open_echo4: u32 = 0;

    for (echo1_start + 1..echo1_end) |i| {
        if ((lp_samples[i] > 0) != (lp_samples[i - 1] > 0)) zc_lp_echo1 += 1;
        if ((open_samples[i] > 0) != (open_samples[i - 1] > 0)) zc_open_echo1 += 1;
    }
    for (echo4_start + 1..echo4_end) |i| {
        if ((lp_samples[i] > 0) != (lp_samples[i - 1] > 0)) zc_lp_echo4 += 1;
        if ((open_samples[i] > 0) != (open_samples[i - 1] > 0)) zc_open_echo4 += 1;
    }

    std.debug.print("\nLP filter test (zero-crossings per echo window):\n", .{});
    std.debug.print("  LP=2kHz:  echo1={}, echo4={} (ratio={d:.2})\n", .{ zc_lp_echo1, zc_lp_echo4, @as(f32, @floatFromInt(zc_lp_echo4)) / @as(f32, @floatFromInt(@max(zc_lp_echo1, 1))) });
    std.debug.print("  LP=20kHz: echo1={}, echo4={} (ratio={d:.2})\n", .{ zc_open_echo1, zc_open_echo4, @as(f32, @floatFromInt(zc_open_echo4)) / @as(f32, @floatFromInt(@max(zc_open_echo1, 1))) });

    // With LP=2kHz, echo 4 should have significantly fewer ZC than echo 1
    // (HF content filtered out over 4 feedback trips)
    const lp_ratio = @as(f32, @floatFromInt(zc_lp_echo4)) / @as(f32, @floatFromInt(@max(zc_lp_echo1, 1)));
    const open_ratio = @as(f32, @floatFromInt(zc_open_echo4)) / @as(f32, @floatFromInt(@max(zc_open_echo1, 1)));

    // LP=2kHz: echo4 ZC should be < 60% of echo1 (significant HF reduction)
    try std.testing.expect(lp_ratio < 0.6);
    // LP=20kHz: echo4 ZC should stay > 80% of echo1 (minimal HF reduction)
    try std.testing.expect(open_ratio > 0.7);
}

test "stereo delay: tape character reduces bandwidth" {
    const sr: f32 = 48000.0;
    const dly_clean = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly_clean);
    dly_clean.set_time_l_ms(10.0);
    dly_clean.set_time_r_ms(10.0);
    dly_clean.set_feedback(0.8);
    dly_clean.set_mix(1.0);
    dly_clean.set_character(.clean);

    const dly_tape = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly_tape);
    dly_tape.set_time_l_ms(10.0);
    dly_tape.set_time_r_ms(10.0);
    dly_tape.set_feedback(0.8);
    dly_tape.set_mix(1.0);
    dly_tape.set_character(.tape);
    dly_tape.set_saturation(0.5);

    // Feed impulse
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    for (0..200) |_| {
        const noise = rng.float(f32) * 2.0 - 1.0;
        _ = dly_clean.process_stereo(noise, noise);
        _ = dly_tape.process_stereo(noise, noise);
    }

    // Count zero-crossings in echo 4 window (1440..1920 samples after input stops)
    const delay_samp: u32 = 480;
    const echo4_start = delay_samp * 3;
    const echo4_end = delay_samp * 4;

    var zc_clean: u32 = 0;
    var zc_tape: u32 = 0;
    var prev_clean: f32 = 0;
    var prev_tape: f32 = 0;
    for (0..echo4_end) |i| {
        const out_clean = dly_clean.process_stereo(0.0, 0.0);
        const out_tape = dly_tape.process_stereo(0.0, 0.0);
        if (i >= echo4_start) {
            if ((out_clean[0] > 0) != (prev_clean > 0)) zc_clean += 1;
            if ((out_tape[0] > 0) != (prev_tape > 0)) zc_tape += 1;
        }
        prev_clean = out_clean[0];
        prev_tape = out_tape[0];
    }

    std.debug.print("\nTape character test (echo 4 zero-crossings):\n  clean={}, tape={}\n", .{ zc_clean, zc_tape });
    // Tape should have fewer ZC due to LP rolloff at 4kHz
    try std.testing.expect(zc_tape < zc_clean);
}

test "stereo delay: with every character a repeat is quieter than the one before, by the feedback at least" {
    // Found with the delay suite of the measurement rig (2026-11-25): the
    // tape character raised what was quiet, and at a feedback of 0.4 its
    // repeats grew. A character may take level away in the loop; what the
    // feedback control says is the most a round can keep.
    const sr: f32 = 48000.0;
    const feedback: f32 = 0.6;
    const round: usize = 4800;
    const characters = [_]CharacterMode{ .clean, .tape, .bbd, .lofi };
    for (characters) |character| {
        const dly = try heap_stereo_delay(sr);
        defer std.testing.allocator.destroy(dly);
        dly.set_time_l_ms(100.0);
        dly.set_time_r_ms(100.0);
        dly.set_feedback(feedback);
        dly.set_mix(1.0);
        dly.set_character(character);

        var energy = [_]f64{0.0} ** 6;
        for (0..round * energy.len) |i| {
            const t = @as(f32, @floatFromInt(i)) / sr;
            const in: f32 = if (i < 960) 0.3 * @sin(2.0 * std.math.pi * 250.0 * t) else 0.0;
            const out = dly.process_stereo(in, in);
            energy[i / round] += @as(f64, out[0]) * out[0];
        }
        // energy[1] holds the first repeat, which has not been through the
        // loop; from the second on every one has.
        const set_db = 20.0 * @log10(@as(f64, feedback));
        for (2..energy.len - 1) |n| {
            const round_db = 10.0 * @log10(energy[n + 1] / energy[n]);
            if (round_db > set_db + 0.2) {
                std.debug.print("\n{s}: repeat {d} to {d} is {d:.2} dB, the feedback is {d:.2} dB\n", .{ @tagName(character), n, n + 1, round_db, set_db });
                return error.RepeatsDoNotDecay;
            }
        }
    }
}

test "stereo delay: a time that was turned arrives where it was set" {
    // The read distance was summed in f32; near its target its step was
    // less than an f32 of that size holds, and it stayed where it was.
    const sr: f32 = 48000.0;
    const dly = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly);
    dly.set_mix(1.0);
    dly.set_feedback(0.0);
    const times_ms = [_]f32{ 250.0, 1000.0, 328.4672, 2.0 };
    for (times_ms) |ms| {
        dly.set_time_l_ms(ms);
        dly.set_time_r_ms(ms);
        // Half a sample a sample at most: two seconds of travel and one to settle.
        for (0..@as(usize, @intFromFloat(sr * 3.0))) |_| _ = dly.process_stereo(0.0, 0.0);
        const wanted: f64 = @as(f32, ms / 1000.0 * sr);
        try std.testing.expectApproxEqAbs(wanted, dly.time_now_l, 1e-3);
        try std.testing.expectEqual(@as(f64, 0.0), dly.rate_l);
    }
}

test "stereo delay: the diffusion of one side stays on that side" {
    // Both sides went through one set of all-passes with one position
    // between them; a repeat on the left came out diffused on the right.
    const sr: f32 = 48000.0;
    const dly = try heap_stereo_delay(sr);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(10.0);
    dly.set_time_r_ms(10.0);
    dly.set_feedback(0.0);
    dly.set_mix(1.0);
    dly.set_diffusion(1.0);

    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    var left: f64 = 0.0;
    var right: f64 = 0.0;
    var left_late: f64 = 0.0;
    for (0..9600) |i| {
        const in: f32 = if (i < 200) rng.float(f32) * 2.0 - 1.0 else 0.0;
        const out = dly.process_stereo(in, 0.0);
        left += @abs(out[0]);
        right += @abs(out[1]);
        // The burst leaves the line after 680 samples; what comes later
        // is what the all-passes still hold.
        if (i > 2000) left_late += @abs(out[0]);
    }
    try std.testing.expect(left > 1.0);
    try std.testing.expect(left_late > 0.0);
    try std.testing.expectEqual(@as(f64, 0.0), right);
}

// ── Mono Delay Tests (existing) ──────────────────────────────────────

test "AC-1: 120 BPM quarter note = 22050 samples at 44100 Hz" {
    var dly = Delay.init();
    dly.set_bpm(120.0, .quarter, 44100.0);
    try std.testing.expectApproxEqAbs(@as(f32, 22050.0), dly.delay_samples, 0.01);
}

test "AC-1: BPM sync all divisions" {
    var dly = Delay.init();
    const sr: f32 = 44100.0;
    const bpm: f32 = 120.0;
    const beat_sec = 60.0 / bpm; // 0.5s

    dly.set_bpm(bpm, .whole, sr);
    try std.testing.expectApproxEqAbs(beat_sec * 4.0 * sr, dly.delay_samples, 0.01);

    dly.set_bpm(bpm, .half, sr);
    try std.testing.expectApproxEqAbs(beat_sec * 2.0 * sr, dly.delay_samples, 0.01);

    dly.set_bpm(bpm, .eighth, sr);
    try std.testing.expectApproxEqAbs(beat_sec * 0.5 * sr, dly.delay_samples, 0.01);

    dly.set_bpm(bpm, .sixteenth, sr);
    try std.testing.expectApproxEqAbs(beat_sec * 0.25 * sr, dly.delay_samples, 0.01);

    dly.set_bpm(bpm, .dotted_eighth, sr);
    try std.testing.expectApproxEqAbs(beat_sec * 0.75 * sr, dly.delay_samples, 0.01);

    dly.set_bpm(bpm, .triplet_quarter, sr);
    try std.testing.expectApproxEqAbs(beat_sec * (2.0 / 3.0) * sr, dly.delay_samples, 1.0);
}

test "AC-2: Hermite interpolation smooth for fractional delay" {
    // Test that Hermite produces smooth output by comparing integer vs fractional delay.
    // Feed a sine wave, then read back: fractional delay should produce smooth output
    // (no clicks/pops that would appear with truncation).
    var dly = Delay.init();
    dly.delay_samples = 500.3; // fractional
    dly.feedback = 0.0;
    dly.mix = 1.0;

    // Feed a sine wave into the delay
    const freq: f32 = 440.0;
    const sr: f32 = 44100.0;
    for (0..1000) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / sr;
        const input = @sin(t * freq * std.math.pi * 2.0) * 0.5;
        _ = dly.process_sample(input);
    }

    // Now read back silence — output should be smooth delayed sine
    var prev: f32 = dly.process_sample(0.0);
    var max_diff: f32 = 0.0;
    for (0..BLOCK_SIZE) |_| {
        const cur = dly.process_sample(0.0);
        const diff = @abs(cur - prev);
        if (diff > max_diff) max_diff = diff;
        prev = cur;
    }

    // 440Hz sine at 44100Hz: max inter-sample diff ~= 2*pi*440/44100 * 0.5 ≈ 0.031
    // Hermite should keep it smooth — no clicks (which would cause diffs > 0.5)
    try std.testing.expect(max_diff < 0.2);
}

test "AC-N1: feedback=0 produces single echo" {
    var dly = Delay.init();
    dly.delay_samples = 10.0;
    dly.feedback = 0.0;
    dly.mix = 1.0;

    // Feed impulse
    _ = dly.process_sample(1.0);

    // Process until echo appears
    var echo_count: u32 = 0;
    for (0..100) |_| {
        const out = dly.process_sample(0.0);
        if (@abs(out) > 0.01) echo_count += 1;
    }

    // With feedback=0, only the initial echo should appear (within ~4 samples due to Hermite)
    try std.testing.expect(echo_count <= 4);
}

test "feedback creates repeating echoes" {
    var dly = Delay.init();
    dly.delay_samples = 50.0;
    dly.feedback = 0.7;
    dly.mix = 1.0;

    _ = dly.process_sample(1.0);

    // Count echo peaks
    var peaks: u32 = 0;
    var was_quiet = true;
    for (0..500) |_| {
        const out = dly.process_sample(0.0);
        if (@abs(out) > 0.01 and was_quiet) {
            peaks += 1;
            was_quiet = false;
        } else if (@abs(out) < 0.001) {
            was_quiet = true;
        }
    }

    // Multiple echoes with feedback
    try std.testing.expect(peaks >= 3);
}

test "mix=0 passes dry signal unchanged" {
    var dly = Delay.init();
    dly.mix = 0.0;
    dly.feedback = 0.0;

    const input: f32 = 0.42;
    const out = dly.process_sample(input);
    try std.testing.expectApproxEqAbs(input, out, 0.0001);
}

test "clear resets all state" {
    var dly = Delay.init();
    dly.feedback = 0.8;
    dly.mix = 1.0;

    _ = dly.process_sample(1.0);
    for (0..100) |_| _ = dly.process_sample(0.0);

    dly.clear();
    const out = dly.process_sample(0.0);
    try std.testing.expectEqual(@as(f32, 0.0), out);
}

test "no NaN/Inf after 100000 samples" {
    var dly = Delay.init();
    dly.set_bpm(120.0, .quarter, 44100.0);
    dly.feedback = 0.9;
    dly.mix = 0.5;

    for (0..100_000) |i| {
        const input: f32 = if (i % 1000 == 0) 0.5 else 0.0;
        const out = dly.process_sample(input);
        try std.testing.expect(!std.math.isNan(out));
        try std.testing.expect(!std.math.isInf(out));
    }
}

test "process_block matches sequential process_sample" {
    var dly1 = Delay.init();
    var dly2 = Delay.init();
    dly1.set_bpm(140.0, .eighth, 44100.0);
    dly2.set_bpm(140.0, .eighth, 44100.0);

    var in_buf: [BLOCK_SIZE]f32 = undefined;
    for (&in_buf, 0..) |*s, i| {
        s.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.3;
    }

    var block_out: [BLOCK_SIZE]f32 = undefined;
    dly1.process_block(&block_out, &in_buf);

    var sample_out: [BLOCK_SIZE]f32 = undefined;
    for (&sample_out, in_buf) |*o, inp| {
        o.* = dly2.process_sample(inp);
    }

    for (block_out, sample_out) |b, s| {
        try std.testing.expectApproxEqAbs(b, s, 0.0001);
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: delay 128 samples fixed Hermite" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var dly = Delay.init();
    dly.set_bpm(120.0, .quarter, 44100.0);
    dly.feedback = 0.7;
    dly.mix = 0.5;

    var in_buf: [BLOCK_SIZE]f32 = [_]f32{0.1} ** BLOCK_SIZE;
    var out_buf: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        dly.process_block(&out_buf, &in_buf);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        dly.process_block(&out_buf, &in_buf);
        std.mem.doNotOptimizeAway(&out_buf);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 6_000 else 500_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-043] delay fixed Hermite: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: BPM sync calculation" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var dly = Delay.init();

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        dly.set_bpm(120.0, .quarter, 44100.0);
    }

    const iterations: u64 = if (strict) 5_000_000 else 100_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        dly.set_bpm(120.0, .quarter, 44100.0);
        std.mem.doNotOptimizeAway(&dly.delay_samples);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 50 else 5_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-043] BPM sync calc: {}ns/call (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: stereo delay 128 samples, at rest and with the time moving" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const dly = try heap_stereo_delay(48000.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_feedback(0.5);
    dly.set_mix(1.0);
    const iterations: u64 = if (strict) 100_000 else 300;
    var spent: [2]u64 = undefined;
    for (&spent, 0..) |*ns, moving| {
        for (0..2000) |_| std.mem.doNotOptimizeAway(dly.process_stereo(0.1, -0.1));
        var timer = std.time.Timer.start() catch unreachable;
        for (0..iterations) |block| {
            // A knob that is turned: a new time with every block.
            if (moving == 1) dly.set_time_l_ms(if (block % 2 == 0) 300.0 else 380.0);
            for (0..BLOCK_SIZE) |_| std.mem.doNotOptimizeAway(dly.process_stereo(0.1, -0.1));
        }
        ns.* = timer.read() / iterations;
    }
    // Measured on the appliance, five runs each: 4810 to 5769 ns at rest and
    // 6387 to 7653 ns with the time moving. Before any control glided (and
    // the time clicked): 2641 to 3461 ns. The 2 us a block that the glides
    // cost at rest are the comparison of the controls with what was aimed
    // at, once a sample; a flag set by the setters would save most of it.
    // Budgets: twice the slowest run, as single measurements on that host
    // differ by up to a factor of two.
    const budget = [2]u64{ if (strict) 12_000 else 2_000_000, if (strict) 15_000 else 2_000_000 };
    const pass = spent[0] < budget[0] and spent[1] < budget[1];
    std.debug.print("\n[WP-047] stereo delay at rest: {}ns/block (budget: {}ns), with the time moving: {}ns/block (budget: {}ns) {s}\n", .{ spent[0], budget[0], spent[1], budget[1], if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "stereo delay: every control turned under a sine leaves it a sine" {
    // A sine through the delay, wet only, 40 ms and some feedback. A sine of
    // a level A bends by A times the square of its frequency: the sharpest
    // bend over the highest sample is a measure of the sound that a step
    // drives up at once. Each control is turned in one go; while the sound
    // goes over to the new setting that measure may not exceed what it is
    // before or after. Only the time may: its glide is a glide of the pitch.
    const dly = try heap_stereo_delay(48000.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(40.0);
    dly.set_feedback(0.4);
    dly.set_mix(1.0);
    const names = [_][]const u8{
        "time 40 to 30 ms",      "feedback 0.4 to 0.8",   "mode to ping-pong",     "mode to mono",      "mode to stereo",
        "cross feedback to 0.3", "width to 0.3",          "character to tape",     "saturation to 0.8", "character to clean",
        "diffusion to 0.8",      "modulation depth to 1", "modulation depth to 0", "ducking to 0.8",    "freeze on",
        "freeze off",            "low-pass to 2 kHz",
    };
    const span = 28_800; // 0.6 s for each control: 0.3 s going over, 0.3 s arrived
    const pitch = 1.0 + StereoDelay.TIME_RATE_LIMIT;
    var last = [2][2]f32{ .{ 0, 0 }, .{ 0, 0 } };
    var before = [2]f32{ 0, 0 };
    var phase: f32 = 0;
    var worst: f32 = 0;
    for (0..names.len + 1) |step| {
        if (step > 0) switch (step - 1) {
            0 => dly.set_time_l_ms(30.0),
            1 => dly.set_feedback(0.8),
            2 => dly.set_mode(.ping_pong),
            3 => dly.set_mode(.mono),
            4 => dly.set_mode(.stereo),
            5 => dly.set_cross_fb(0.3),
            6 => dly.set_width(0.3),
            7 => dly.set_character(.tape),
            8 => dly.set_saturation(0.8),
            9 => dly.set_character(.clean),
            10 => dly.set_diffusion(0.8),
            11 => dly.set_mod_depth(1.0),
            12 => dly.set_mod_depth(0.0),
            13 => dly.set_ducking(0.8),
            14 => dly.set_freeze(true),
            15 => dly.set_freeze(false),
            16 => dly.set_filter_lp(2000.0),
            else => unreachable,
        };
        // [channel][going over, arrived][sharpest bend, highest sample]
        var seen = [_][2][2]f32{.{ .{ 0, 0 }, .{ 0, 0 } }} ** 2;
        for (0..span) |n| {
            const sine = @sin(phase);
            phase += 2.0 * std.math.pi * 659.0 / 48000.0;
            if (phase > 2.0 * std.math.pi) phase -= 2.0 * std.math.pi;
            const out = dly.process_stereo(0.25 * sine, 0.2 * sine);
            for (out, 0..) |value, channel| {
                const bend = @abs(value - 2.0 * last[channel][0] + last[channel][1]);
                last[channel][1] = last[channel][0];
                last[channel][0] = value;
                const part = &seen[channel][if (n < span / 2) 0 else 1];
                part[0] = @max(part[0], bend);
                part[1] = @max(part[1], @abs(value));
            }
        }
        for (0..2) |channel| {
            const arrived = seen[channel][1][0] / seen[channel][1][1];
            if (step > 0) {
                const going = seen[channel][0][0] / seen[channel][0][1];
                const allowed = @max(before[channel], arrived) * (if (step == 1) pitch * pitch else 1.0) * 1.15;
                worst = @max(worst, going / allowed);
                if (going > allowed) std.debug.print("\n[WP-047] {s}, channel {d}: bend over level {d:.5} while going over, {d:.5} before, {d:.5} arrived\n", .{ names[step - 1], channel, going, before[channel], arrived });
                try std.testing.expect(going <= allowed);
            }
            before[channel] = arrived;
        }
    }
    std.debug.print("\n[WP-047] stereo delay, {d} controls turned under a 659 Hz sine: at most {d:.2} of what the sound before and after allows\n", .{ names.len, worst });
}

test "stereo delay: freeze keeps what is in the lines, as a loop without a seam" {
    const dly = try heap_stereo_delay(48000.0);
    defer std.testing.allocator.destroy(dly);
    dly.set_time_l_ms(40.0); // 1920 samples
    dly.set_feedback(0.3);
    dly.set_mix(1.0);
    var phase: f32 = 0;
    for (0..48_000) |_| {
        phase += 2.0 * std.math.pi * 659.0 / 48000.0;
        _ = dly.process_stereo(0.25 * @sin(phase), 0.25 * @sin(phase));
    }
    dly.set_freeze(true);
    // The input goes on for a moment and then stops: frozen, it must not matter.
    for (0..4_800) |_| {
        phase += 2.0 * std.math.pi * 659.0 / 48000.0;
        _ = dly.process_stereo(0.25 * @sin(phase), 0.25 * @sin(phase));
    }
    var loop: [1920]f32 = undefined;
    var off_the_loop: f32 = 0;
    var highest: f32 = 0;
    var sharpest: f32 = 0;
    var last = [2]f32{ 0, 0 };
    // Ten seconds of silence in: 250 rounds through the lines.
    for (0..480_000) |n| {
        const value = dly.process_stereo(0.0, 0.0)[0];
        if (n < 1920) loop[n] = value else off_the_loop = @max(off_the_loop, @abs(value - loop[n % 1920]));
        highest = @max(highest, @abs(value));
        if (n >= 2) sharpest = @max(sharpest, @abs(value - 2.0 * last[0] + last[1]));
        last[1] = last[0];
        last[0] = value;
    }
    const curve = 2.0 * std.math.pi * 659.0 / 48000.0;
    std.debug.print("\n[WP-047] stereo delay frozen for 10 s: level {d:.4}, off its first round by {e:.2} at most, sharpest bend {d:.2} times that of a sine of this level\n", .{ highest, off_the_loop, sharpest / (highest * curve * curve) });
    try std.testing.expect(highest > 0.1); // it sounds on
    try std.testing.expect(off_the_loop < 1e-5); // and every round is the first one again
    try std.testing.expect(sharpest <= highest * curve * curve * 1.15); // without a seam
}

test "delay: the read position keeps its fraction however long the delay has run (#531)" {
    const line = try std.testing.allocator.create([MAX_DELAY]f32);
    defer std.testing.allocator.destroy(line);
    // A ramp: Hermite gives a straight line back exactly.
    for (line, 0..) |*x, i| x.* = @floatFromInt(i);
    // A write position past 2^25: as a float it is off by up to 2 samples.
    const wp: u32 = (1 << 25) + 70_007;
    for ([_]f32{ 100.25, 100.5, 1000.75, 37.0 }) |back| {
        const want = @as(f32, @floatFromInt(wp & MASK)) - back;
        try std.testing.expectApproxEqAbs(want, read_back(line, wp, back), 1e-3);
    }
}

/// The Hann-windowed spectrum of a test's output (a power of two long).
const TestSpectrum = struct {
    re: []f64,
    im: []f64,
    bin_hz: f64,

    const Peak = struct { hz: f64, mag: f64 };

    fn of(samples: []const f32, rate: f32) !TestSpectrum {
        const n = samples.len;
        const re = try std.testing.allocator.alloc(f64, n);
        errdefer std.testing.allocator.free(re);
        const im = try std.testing.allocator.alloc(f64, n);
        for (re, im, samples, 0..) |*r, *m, x, k| {
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n)));
            r.* = x * w;
            m.* = 0.0;
        }
        spectrum.transform(re, im);
        return .{ .re = re, .im = im, .bin_hz = @as(f64, rate) / @as(f64, @floatFromInt(n)) };
    }

    fn deinit(self: TestSpectrum) void {
        std.testing.allocator.free(self.re);
        std.testing.allocator.free(self.im);
    }

    fn mag(self: TestSpectrum, k: usize) f64 {
        return @sqrt(self.re[k] * self.re[k] + self.im[k] * self.im[k]);
    }

    /// The strongest bin between `lo` and `hi` Hz.
    fn peak(self: TestSpectrum, lo: f64, hi: f64) Peak {
        var best = Peak{ .hz = 0.0, .mag = 0.0 };
        const first: usize = @intFromFloat(@ceil(lo / self.bin_hz));
        const last: usize = @min(self.re.len / 2, @as(usize, @intFromFloat(hi / self.bin_hz)));
        for (first..last) |k| {
            if (self.mag(k) > best.mag) best = .{ .hz = @as(f64, @floatFromInt(k)) * self.bin_hz, .mag = self.mag(k) };
        }
        return best;
    }

    fn at(self: TestSpectrum, hz: f64) f64 {
        return self.mag(@intFromFloat(@round(hz / self.bin_hz)));
    }
};

/// Runs the pitch shifter over a 440 Hz sine of 0.5, its write position
/// starting at `from`; fills `out` once it has settled and returns the
/// largest step between two samples there.
fn run_shifter(d: *StereoDelay, from: u32, out: []f32) f32 {
    const fs: f32 = 48_000.0;
    const settle: usize = 4096;
    d.write_pos = from;
    var prev: f32 = 0.0;
    var largest: f32 = 0.0;
    for (0..settle + out.len) |i| {
        const x = 0.5 * @sin(2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / fs);
        const y = d.pitch_shift(x);
        d.write_pos +%= 1;
        if (i >= settle) {
            largest = @max(largest, @abs(y - prev));
            out[i - settle] = y;
        }
        prev = y;
    }
    return largest;
}

test "delay: the pitch shifter shifts without a click where read and write cross (#531)" {
    const d = try std.testing.allocator.create(StereoDelay);
    defer std.testing.allocator.destroy(d);
    d.* = StereoDelay.init(48_000.0);
    d.pitch_semitones = 12.0;
    var out: [32_768]f32 = undefined;
    const largest_step = run_shifter(d, 0, &out);
    const spec = try TestSpectrum.of(&out, 48_000.0);
    defer spec.deinit();
    // An octave up. Two grains crossfaded slip the phase of a pure tone at
    // each wrap by the fraction of f * span / fs: the strongest line of a
    // 440 Hz input lies at 863 Hz, and any tone within +-23 Hz of its
    // octave at this grain (a limit of the method; pitch-synchronous grains
    // would lift it). The input's own line is far below. Main at 2db4be5:
    // 931.6 Hz, largest step 0.69.
    const top = spec.peak(20.0, 20_000.0);
    std.debug.print("\n[#531] pitch +12: strongest line {d:.1} Hz, 440 Hz {d:.3} of it, largest step {d:.4}", .{ top.hz, spec.at(440.0) / top.mag, largest_step });
    try std.testing.expect(top.hz > 855.0 and top.hz < 905.0);
    try std.testing.expect(spec.at(440.0) < 0.1 * top.mag);
    // The steepest a 880 Hz sine of 0.5 can step is 2 pi 880 0.5 / fs = 0.058;
    // a jump of the read is many times that.
    try std.testing.expect(largest_step < 0.07);
}

test "delay: the second interval shifts as the first, across the wrap of the write position (#531)" {
    const d = try std.testing.allocator.create(StereoDelay);
    defer std.testing.allocator.destroy(d);
    d.* = StereoDelay.init(48_000.0);
    d.pitch_semitones = 12.0;
    d.pitch_semitones_2 = 7.0;
    // From 32768 samples before the write position wraps: the second
    // interval read at a place computed from it as a float, which lost its
    // samples after minutes.
    var out: [32_768]f32 = undefined;
    const largest_step = run_shifter(d, 0xFFFF_8000, &out);
    const spec = try TestSpectrum.of(&out, 48_000.0);
    defer spec.deinit();
    const octave = spec.peak(820.0, 920.0);
    const fifth = spec.peak(600.0, 700.0);
    std.debug.print("\n[#531] pitch +12 and +7: {d:.1} Hz and {d:.1} Hz ({d:.2} of each other), 440 Hz {d:.3}, largest step {d:.4}", .{ octave.hz, fifth.hz, fifth.mag / octave.mag, spec.at(440.0) / octave.mag, largest_step });
    try std.testing.expect(octave.hz > 855.0 and octave.hz < 905.0);
    // 659.3 Hz less the slip of the grains.
    try std.testing.expect(fifth.hz > 640.0 and fifth.hz < 675.0);
    try std.testing.expect(fifth.mag > 0.5 * octave.mag and octave.mag > 0.5 * fifth.mag);
    try std.testing.expect(spec.at(440.0) < 0.1 * octave.mag);
    try std.testing.expect(largest_step < 0.07);
}
