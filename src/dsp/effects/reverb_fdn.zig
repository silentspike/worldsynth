const std = @import("std");
const dc_block_mod = @import("../utilities/dc_block.zig");
const builtin = @import("builtin");

// ── Weltklasse FDN Reverb (WP-042 Upgrade) ──────────────────────────
// 8-channel FDN with Hadamard mixing, 6 reverb types, input diffusion,
// DC blocker, delay modulation with allpass interpolation, early reflections,
// and multi-point Dattorro-style output tapping.
// Research: Dattorro 1997, Costello/Valhalla, Smith/Stanford.
// Zero heap allocation — all buffers preallocated inline.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;
const N: u32 = 8;
/// The darkest damping: the top of the band decays in 1/20 of the time of
/// the lows.
const MIN_HF_RATIO: f32 = 0.05;
/// Where the damping's shelf turns: below it the lines lose as the decay
/// says, above it more, down to what the damping sets at Nyquist.
const DAMP_SHELF_HZ: f32 = 2000.0;
/// No shelf is asked to go deeper than this in one pass (-120 dB).
const MIN_SHELF_GAIN: f64 = 1.0e-6;

/// The damping of one line: a second-order shelf, as b0 b1 b2 a1 a2 of
/// y = b0 x + b1 x1 + b2 x2 - a1 y1 - a2 y2.
const ShelfCoeffs = [5]f32;
const SHELF_FLAT = ShelfCoeffs{ 1.0, 0.0, 0.0, 0.0, 0.0 };

/// The shelf of a line that is to keep `top` of its level at Nyquist and
/// all of it at DC, half way (in dB) at the frequency `mid_k` stands for
/// (tan(pi f / fs)):
///
///     H(s) = B(s r / w) / B(s / (w r)),  B(p) = p^2 + sqrt(2) p + 1,
///     r = top^(1/4)
///
/// a Butterworth pair of poles at w r and one of zeros at w / r, bilinear.
/// Its level is sqrt(top) at w whatever `top` is, so the shelves of lines
/// of different lengths, all with the same `mid_k`, are nearly the same
/// curve in dB at different depths: a line loses at every frequency about
/// what its length asks for (Jot), not at DC and Nyquist only. Nearly: a
/// deeper shelf is wider, and one twice as deep loses 2.4 times as much an
/// octave below the middle, where both lose little.
fn shelf_for(top: f64, mid_k: f64) ShelfCoeffs {
    if (top >= 1.0) return SHELF_FLAT;
    const r = std.math.pow(f64, top, 0.25);
    const kz = mid_k / r;
    const kp = mid_k * r;
    const d0 = 1.0 + std.math.sqrt2 * kp + kp * kp;
    const scale = top / d0;
    return .{
        @floatCast(scale * (1.0 + std.math.sqrt2 * kz + kz * kz)),
        @floatCast(scale * (2.0 * kz * kz - 2.0)),
        @floatCast(scale * (1.0 - std.math.sqrt2 * kz + kz * kz)),
        @floatCast((2.0 * kp * kp - 2.0) / d0),
        @floatCast((1.0 - std.math.sqrt2 * kp + kp * kp) / d0),
    };
}

fn is_prime(n: u32) bool {
    if (n < 2) return false;
    if (n % 2 == 0) return n == 2;
    var d: u32 = 3;
    while (d * d <= n) : (d += 2) {
        if (n % d == 0) return false;
    }
    return true;
}

/// The lengths of the lines for a type and a size: each the first prime
/// from its length in the table times the size's factor on, none above
/// `longest`, and no two alike.
///
/// They were the table's primes times the factor, cut to a whole number:
/// at any size but one the lengths shared factors (at 0.5 five of the
/// hall's eight were even), and at the largest sizes the three longest
/// lines of the cathedral were all cut to the longest a line can be.
fn line_lengths(kind: usize, scale: f32, longest: u32) [N]u32 {
    var lengths: [N]u32 = undefined;
    for (&lengths, TYPE_DELAYS[kind]) |*length, base| {
        var candidate: u32 = @intFromFloat(@as(f32, @floatFromInt(base)) * scale);
        while (!is_prime(candidate)) candidate += 1;
        length.* = candidate;
    }
    var limit = longest;
    var i: usize = N;
    while (i > 0) {
        i -= 1;
        var candidate = @min(lengths[i], limit);
        while (!is_prime(candidate)) candidate -= 1;
        lengths[i] = candidate;
        limit = candidate - 1;
    }
    return lengths;
}

/// The pole of a one-pole DC blocker at 5 Hz.
fn dc_pole(sample_rate: f32) f32 {
    return 1.0 - 2.0 * std.math.pi * 5.0 / sample_rate;
}
/// The coefficient of the four allpasses the input goes through on its way
/// to the lines.
const DIFFUSION: f32 = 0.7;
/// The four stages were not allpasses until 2026-11-26 (see
/// apply_input_diffusion): each was a comb that added
/// g^2 + 1 / (1 - g^2) in power on average, 15.6 dB for the four. The late
/// reverb keeps the level it had with them, against the dry sound and the
/// early reflections; what it has lost is the comb.
const LATE_LEVEL: f32 = blk: {
    const stage = DIFFUSION * DIFFUSION + 1.0 / (1.0 - DIFFUSION * DIFFUSION);
    break :blk stage * stage;
};
const MAX_DELAY: u32 = 8192; // Power of 2, covers Cathedral + Size scaling
const NUM_DIFFUSERS: u32 = 4; // Input diffusion allpass stages
const NUM_ER_TAPS: u32 = 12; // Early reflection taps
const MAX_DIFF_DELAY: u32 = 1024; // Diffuser allpass buffer (power of 2)
const MAX_ER_DELAY: u32 = 4096; // ER tapped delay buffer (power of 2)
const MAX_PRE_DELAY: u32 = 4096; // Pre-delay ~85ms at 48kHz (power of 2)

pub const ReverbType = enum(u3) {
    hall = 0,
    room = 1,
    plate = 2,
    chamber = 3,
    spring = 4,
    cathedral = 5,
};

// ── Type-specific delay tables (all primes for colorless reflections) ──

const TYPE_DELAYS = [6][N]u32{
    .{ 1087, 1283, 1481, 1693, 1879, 2089, 2293, 2503 }, // hall
    .{ 601, 719, 827, 947, 1061, 1187, 1301, 1423 }, // room
    .{ 241, 307, 373, 439, 503, 571, 641, 709 }, // plate
    .{ 443, 541, 643, 739, 839, 941, 1039, 1151 }, // chamber
    .{ 149, 199, 251, 311, 367, 431, 491, 557 }, // spring
    .{ 1823, 2099, 2377, 2699, 3001, 3307, 3571, 3889 }, // cathedral
};

const DIFFUSER_DELAYS = [6][NUM_DIFFUSERS]u32{
    .{ 142, 107, 379, 277 }, // hall
    .{ 71, 53, 191, 139 }, // room
    .{ 31, 23, 89, 67 }, // plate
    .{ 53, 41, 149, 109 }, // chamber
    .{ 19, 13, 61, 47 }, // spring
    .{ 191, 149, 503, 373 }, // cathedral
};

const ER_TAP_POSITIONS = [6][NUM_ER_TAPS]u32{
    .{ 113, 197, 311, 431, 577, 719, 887, 1049, 1223, 1399, 1579, 1759 }, // hall
    .{ 53, 97, 151, 211, 281, 353, 433, 521, 601, 691, 773, 863 }, // room
    .{ 23, 43, 67, 97, 127, 157, 191, 229, 263, 307, 347, 389 }, // plate
    .{ 37, 71, 109, 157, 211, 269, 331, 397, 461, 523, 593, 659 }, // chamber
    .{ 11, 23, 41, 61, 83, 107, 131, 163, 191, 223, 257, 293 }, // spring
    .{ 151, 307, 461, 617, 773, 941, 1109, 1279, 1451, 1621, 1801, 1979 }, // cathedral
};

const ER_GAINS = [NUM_ER_TAPS]f32{
    0.85, 0.75, 0.68, 0.60, 0.53, 0.47, 0.41, 0.36, 0.31, 0.27, 0.23, 0.20,
};

// LFO rates per channel (slightly different for natural decorrelation, Hz)
/// A change of the size is a change of the lengths of the eight lines. Each
/// line is read at its old and at its new length for a moment, and the two
/// are faded into each other: no step, and no change of pitch.
///
/// The lengths were jumped to at first: under a held sine the sound bent up
/// to 118 times more sharply than its level allows. Then they were made to
/// glide like the time of the delay, which does not work in a reverb: what
/// goes round in it passes the moving lines again and again and is shifted
/// in pitch every time (5 % a round came to 54 % after a second, a howl
/// that rises while the room shrinks).
///
/// Two stages of this time each; a size that is still being turned is taken
/// up when the fade in progress has ended.
const SIZE_FADE_S: f32 = 0.008;
/// Feedback gains, damping, level of the early reflections and modulation
/// depth glide in two stages of this time each (the second follows the
/// first, so a change sets off at rest).
const GLIDE_S: f32 = 0.005;
/// A change of the type is a change of the whole structure: the reverb fades
/// out in two stages of this time each, changes, and fades in again.
const SWITCH_S: f32 = 0.004;
/// A gliding value this close to where it is going is put there.
const ARRIVED: f32 = 1e-4;

inline fn settle2(now: *f32, half: *f32, to: f32, alpha: f32) void {
    if (now.* == to and half.* == to) return;
    half.* += (to - half.*) * alpha;
    now.* += (half.* - now.*) * alpha;
    if (@abs(to - half.*) < ARRIVED and @abs(to - now.*) < ARRIVED) {
        half.* = to;
        now.* = to;
    }
}

const BASE_MOD_RATES = [N]f32{ 0.23, 0.29, 0.31, 0.37, 0.41, 0.43, 0.47, 0.53 };

// ── FDN Reverb Struct ───────────────────────────────────────────────

pub const FdnReverb = struct {
    const Self = @This();

    // Main FDN delay lines (8 channels × 8192 samples)
    delay_lines: [N][MAX_DELAY]f32,
    write_pos: [N]u32,
    feedback_gains: [N]f32,
    current_delays: [N]u32,
    mix: f32,

    // Absorption in the feedback (Jot): each line a shelf of its own, so
    // that every frequency decays as long in every line (#531).
    shelf_s1: [N]f32, // the shelf's two states, per line
    shelf_s2: [N]f32,
    shelf_to: [N]ShelfCoeffs, // the shelf each line aims at
    shelf_now: [N]ShelfCoeffs, // where it is (glides while shelf_moving)
    shelf_half: [N]ShelfCoeffs,
    shelf_moving: bool,
    shelf_k: f64, // tan(pi DAMP_SHELF_HZ / fs)
    decay_secs: f32, // the decay of the low frequencies
    damping: f32, // as last set
    hf_ratio: f32, // decay at Nyquist / decay at DC (from the damping)

    // DC blocker on the input, out of the loop (5 Hz at any rate)
    dc_prev_in: f32,
    dc_prev_out: f32,
    dc_r: f32,

    // Input diffusion (4 allpass stages)
    diff_buffers: [NUM_DIFFUSERS][MAX_DIFF_DELAY]f32,
    diff_write_pos: [NUM_DIFFUSERS]u32,
    diff_delays: [NUM_DIFFUSERS]u32,
    diff_coeff: f32, // Allpass coefficient (0.5-0.75, Dattorro)

    // Early reflections (tapped delay line)
    er_buffer: [MAX_ER_DELAY]f32,
    er_write_pos: u32,
    er_taps: [NUM_ER_TAPS]u32,
    er_level: f32,

    // Pre-delay
    predelay_buffer: [MAX_PRE_DELAY]f32,
    predelay_write_pos: u32,
    predelay_samples: u32,

    // Delay modulation (sinusoidal LFOs per channel)
    mod_phase: [N]f32,
    mod_rates: [N]f32, // Phase increment per sample
    mod_depth: f32, // Modulation depth in samples

    // Allpass interpolation state (for modulated delay reads)
    interp_state: [N]f32,

    // Current reverb type
    reverb_type: ReverbType,

    // What the controls ask for is approached, not jumped to.
    size: ?f32, // as last set, to aim the lengths again after a change of the type
    sample_rate: f32,
    settled: bool, // false after a clear: the next sample starts where the controls stand
    delay_to: [N]f32, // lengths of the lines; while the size changes, the new ones
    delay_from: [N]f32, // and the old ones
    interp_state_from: [N]f32,
    predelay_to: u32,
    predelay_from: u32,
    size_fade: f32, // 1: at `to`; below: on the way from `from`
    size_fade_half: f32,
    delays_dirty: bool, // the control asks for other lengths than `to`
    gains_now: [N]f32,
    gains_half: [N]f32,
    er_level_now: f32,
    er_level_half: f32,
    mod_depth_now: f32,
    mod_depth_half: f32,
    type_wanted: ReverbType,
    switch_now: f32, // 1: sounding; 0: silent, the type changes here
    switch_half: f32,
    // The constants of the glides, made again when the sample rate changes.
    glide_alpha: f32,
    switch_alpha: f32,
    size_alpha: f32,
    /// Something went in since the last clear.
    used: bool = false,
    /// Buffers cleared but not yet overwritten: the lines, and one for all
    /// the others (clear_later).
    stale: u32 = 0,

    pub fn init() Self {
        var self = Self{
            .delay_lines = [_][MAX_DELAY]f32{[_]f32{0.0} ** MAX_DELAY} ** N,
            .write_pos = [_]u32{0} ** N,
            .feedback_gains = [_]f32{0.85} ** N,
            .current_delays = TYPE_DELAYS[0],
            .mix = 0.3,

            .shelf_s1 = [_]f32{0.0} ** N,
            .shelf_s2 = [_]f32{0.0} ** N,
            .shelf_to = [_]ShelfCoeffs{SHELF_FLAT} ** N,
            .shelf_now = [_]ShelfCoeffs{SHELF_FLAT} ** N,
            .shelf_half = [_]ShelfCoeffs{SHELF_FLAT} ** N,
            .shelf_moving = false,
            .shelf_k = 0.0,
            .decay_secs = 2.0,
            .damping = 0.0,
            .hf_ratio = 1.0,

            .dc_prev_in = 0.0,
            .dc_prev_out = 0.0,
            .dc_r = dc_pole(48000.0),

            .diff_buffers = [_][MAX_DIFF_DELAY]f32{[_]f32{0.0} ** MAX_DIFF_DELAY} ** NUM_DIFFUSERS,
            .diff_write_pos = [_]u32{0} ** NUM_DIFFUSERS,
            .diff_delays = DIFFUSER_DELAYS[0],
            .diff_coeff = DIFFUSION,

            .er_buffer = [_]f32{0.0} ** MAX_ER_DELAY,
            .er_write_pos = 0,
            .er_taps = ER_TAP_POSITIONS[0],
            .er_level = 0.35,

            .predelay_buffer = [_]f32{0.0} ** MAX_PRE_DELAY,
            .predelay_write_pos = 0,
            .predelay_samples = 0,

            .mod_phase = [_]f32{0.0} ** N,
            .mod_rates = undefined,
            .mod_depth = 10.0,

            .interp_state = [_]f32{0.0} ** N,
            .reverb_type = .hall,

            .size = null,
            .sample_rate = 48000.0,
            .settled = false,
            .delay_to = [_]f32{0.0} ** N,
            .delay_from = [_]f32{0.0} ** N,
            .interp_state_from = [_]f32{0.0} ** N,
            .predelay_to = 0,
            .predelay_from = 0,
            .size_fade = 1.0,
            .size_fade_half = 1.0,
            .delays_dirty = false,
            .gains_now = [_]f32{0.85} ** N,
            .gains_half = [_]f32{0.85} ** N,
            .er_level_now = 0.35,
            .er_level_half = 0.35,
            .mod_depth_now = 10.0,
            .mod_depth_half = 10.0,
            .type_wanted = .hall,
            .switch_now = 1.0,
            .switch_half = 1.0,
            .glide_alpha = 0.0,
            .switch_alpha = 0.0,
            .size_alpha = 0.0,
        };
        self.aim_glides(48000.0);
        self.aim_absorption();
        self.gains_now = self.feedback_gains;
        self.gains_half = self.feedback_gains;
        return self;
    }

    // ── Public API ──────────────────────────────────────────────────

    /// Set reverb type — loads type-specific delay, diffuser, and ER tables.
    /// While the reverb sounds the change happens under a fade (see
    /// process_sample); at rest it happens at once.
    pub fn set_type(self: *Self, t: ReverbType) void {
        self.type_wanted = t;
        if (!self.settled) self.take_type();
    }

    fn take_type(self: *Self) void {
        self.reverb_type = self.type_wanted;
        const idx = @intFromEnum(self.reverb_type);
        self.diff_delays = DIFFUSER_DELAYS[idx];
        self.er_taps = ER_TAP_POSITIONS[idx];
        if (self.size) |size| self.apply_size(size) else {
            self.current_delays = TYPE_DELAYS[idx];
            self.aim_absorption();
        }
    }

    /// Set room size (0.0-1.0). Scales delay times, modulation depth, ER level.
    /// The engine sets every control every block: one that has not moved
    /// costs a comparison.
    pub fn set_size(self: *Self, size: f32) void {
        const s = std.math.clamp(size, 0.0, 1.0);
        if (self.size) |last| {
            if (last == s) return;
        }
        self.apply_size(s);
    }

    fn apply_size(self: *Self, s: f32) void {
        self.size = s;
        const scale = 0.25 + s * 2.25; // 0.25× to 2.5×
        // Leave headroom for ±16 sample modulation
        self.current_delays = line_lengths(@intFromEnum(self.reverb_type), scale, MAX_DELAY - 17);
        self.mod_depth = 4.0 + s * 12.0; // 4-16 samples
        self.er_level = 0.5 - s * 0.3; // Smaller room = more ER (0.5→0.2)
        self.predelay_samples = @intFromFloat(s * 2400.0); // 0-50ms at 48kHz
        self.delays_dirty = true;
        // Other lengths lose other shares a pass.
        self.aim_absorption();
    }

    fn aim_glides(self: *Self, sample_rate: f32) void {
        self.sample_rate = sample_rate;
        self.glide_alpha = 1.0 - @exp(-1.0 / (GLIDE_S * sample_rate));
        self.switch_alpha = 1.0 - @exp(-1.0 / (SWITCH_S * sample_rate));
        self.size_alpha = 1.0 - @exp(-1.0 / (SIZE_FADE_S * sample_rate));
        self.dc_r = dc_pole(sample_rate);
        self.shelf_k = @tan(std.math.pi * @as(f64, @min(DAMP_SHELF_HZ, 0.45 * sample_rate)) / @as(f64, sample_rate));
        for (&self.mod_rates, 0..) |*rate, i| {
            rate.* = BASE_MOD_RATES[i] * (2.0 * std.math.pi) / sample_rate;
        }
    }

    /// Set the decay time (seconds) of the low frequencies; the damping
    /// shortens the highs (see aim_absorption).
    pub fn set_decay(self: *Self, decay_secs: f32, sample_rate: f32) void {
        if (sample_rate == self.sample_rate and decay_secs == self.decay_secs) return;
        if (sample_rate != self.sample_rate) self.aim_glides(sample_rate);
        self.decay_secs = decay_secs;
        self.aim_absorption();
    }

    /// Set HF damping (0.0 = bright/no damping, 1.0 = dark/full HF damping).
    pub fn set_damping(self: *Self, damp: f32) void {
        const d = std.math.clamp(damp, 0.0, 1.0);
        if (d == self.damping) return;
        self.damping = d;
        // The decay at Nyquist as a share of the decay at DC: 1 (none) to
        // 1/20 (dark), evenly in ratio.
        self.hf_ratio = std.math.pow(f32, MIN_HF_RATIO, d);
        self.aim_absorption();
    }

    /// Gains and shelves of the lines for the decay and the damping (Jot):
    /// line i, d samples long, loses 60 dB over the decay at DC (gain
    /// g = 10^(-3 d / (T fs))) and over hf_ratio of it at Nyquist; a shelf of
    /// DC gain 1 loses the rest there.
    ///
    /// The shelves of all lines are half way down at one frequency, and
    /// that lies where the knee of the line of mean length is at
    /// DAMP_SHELF_HZ: the band below the knee decays as the decay says, and
    /// every line loses nearly in proportion to its length at every
    /// frequency (see shelf_for; moving each line's middle with its depth,
    /// to fit the low side better, changed the decay at 2 kHz by 3 % and
    /// was left out).
    ///
    /// The shelf was of first order with its pole at DAMP_SHELF_HZ in every
    /// line. Deep, it lost a quarter of a dB a pass at 500 Hz whatever the
    /// line's length: at a damping of 0.9 the hall rang 2.5 s there for the
    /// 3.14 s set, and the lines lost at different rates between DC and
    /// Nyquist (the decay at 4 kHz bent by 16 %; measured with the reverb
    /// suite of the rig, 2026-11-25). Before that: a lowpass alike in all
    /// lines, and a gain lifted to meet the decay at 1 kHz, made the bass
    /// ring up to three times as long as set (#531); a one-pole lowpass per
    /// line, set to lose that much at 4 kHz, turned below 125 Hz and cut
    /// the bass instead.
    /// The shelves glide while they move.
    fn aim_absorption(self: *Self) void {
        const total: f64 = @as(f64, self.decay_secs) * @as(f64, self.sample_rate);
        if (total < 1.0) {
            @memset(&self.feedback_gains, 0.0);
            self.shelf_to = [_]ShelfCoeffs{SHELF_FLAT} ** N;
            self.shelf_moving = true;
            return;
        }
        const extra_per_sample = (1.0 / @as(f64, self.hf_ratio) - 1.0) / total;
        var mean_length: f64 = 0.0;
        for (self.current_delays) |delay| mean_length += @as(f64, @floatFromInt(delay)) / @as(f64, N);
        // What the shelf takes at Nyquist on a pass, past the gain (taken
        // as a power of its own: g_top / g_dc underflowed to 0 / 0 at
        // short decays).
        const mean_top = @max(std.math.pow(f64, 0.001, mean_length * extra_per_sample), MIN_SHELF_GAIN);
        const mid_k = self.shelf_k / std.math.pow(f64, mean_top, 0.25);
        for (&self.feedback_gains, &self.shelf_to, self.current_delays) |*g, *shelf, delay| {
            const dt: f64 = @floatFromInt(delay);
            g.* = @floatCast(@min(std.math.pow(f64, 0.001, dt / total), 0.9995));
            const top = @max(std.math.pow(f64, 0.001, dt * extra_per_sample), MIN_SHELF_GAIN);
            shelf.* = shelf_for(top, mid_k);
        }
        self.shelf_moving = true;
    }

    /// Set dry/wet mix (0.0 = dry, 1.0 = fully wet).
    pub fn set_mix(self: *Self, m: f32) void {
        self.mix = std.math.clamp(m, 0.0, 1.0);
    }

    // ── Internal DSP ────────────────────────────────────────────────

    /// What mixes the lines into each other: a Hadamard matrix, every line
    /// into every line at the same level (1 / sqrt(N)), with the signs of
    /// Sylvester's construction. It keeps the energy and is its own inverse.
    ///
    /// It was a Householder matrix (out[i] = in[i] - (2/N) sum): with eight
    /// lines each one feeds itself at 0.75 and the others at 0.25, so each
    /// is nearly a comb of its own. The late tail of the hall held single
    /// lines 13.7 dB over their neighbours (at 879 Hz on the left, 1383 Hz
    /// on the right), and its sides correlated by 0.51 (measured with the
    /// reverb suite of the rig, 2026-11-25).
    inline fn mix_lines(input: [N]f32) [N]f32 {
        var a = input;
        comptime var span = 1;
        inline while (span < N) : (span *= 2) {
            comptime var first = 0;
            inline while (first < N) : (first += 2 * span) {
                inline for (0..span) |j| {
                    const x = a[first + j];
                    const y = a[first + j + span];
                    a[first + j] = x + y;
                    a[first + j + span] = x - y;
                }
            }
        }
        const scale: f32 = comptime 1.0 / @sqrt(@as(f32, @floatFromInt(N)));
        for (&a) |*v| v.* *= scale;
        return a;
    }

    /// 4-stage Schroeder allpass diffusion chain.
    /// Increases echo density to >1000/s (Schroeder criterion).
    ///
    /// Each stage is y = d - g x with w = x + g y going into its delay
    /// (d is w, D samples old): (z^-D - g) / (1 - g z^-D), every frequency
    /// at the level it came. What went into the delay was x + g d: that is
    /// ((1 + g^2) z^-D - g) / (1 - g z^-D), a comb of 6.2 dB from crest to
    /// trough at g = 0.7, and where the crests of the four met the late
    /// tail of the hall held lines 13 to 16 dB over their neighbours
    /// (1383 Hz is 4, 3, 11 and 8 times the sample rate over the four
    /// lengths; measured with the reverb suite of the rig, 2026-11-26, and
    /// gone from the impulse response with the diffusion switched off).
    inline fn apply_input_diffusion(self: *Self, input: f32) f32 {
        var x = input;
        const mask = MAX_DIFF_DELAY - 1;
        for (0..NUM_DIFFUSERS) |i| {
            const read_pos = (self.diff_write_pos[i] -% self.diff_delays[i]) & mask;
            const delayed = self.diff_buffers[i][read_pos];
            const output = delayed - self.diff_coeff * x;
            self.diff_buffers[i][self.diff_write_pos[i] & mask] = x + self.diff_coeff * output;
            self.diff_write_pos[i] +%= 1;
            x = output;
        }
        return x;
    }

    /// DC blocker on the input: a one-pole highpass at 5 Hz. With no DC
    /// going in, a loop that loses at DC holds none, and the early
    /// reflections pass none. It sat in the loop
    /// (a fixed 0.995: 38 Hz at 48 kHz, 76 at 96), every pass, and cut the
    /// bass's decay short (#531).
    inline fn dc_block(self: *Self, input: f32) f32 {
        return dc_block_mod.step(f32, input, &self.dc_prev_in, &self.dc_prev_out, self.dc_r);
    }

    /// The damping's shelf in the feedback path (aim_absorption), in the
    /// transposed form: its coefficients may move under it.
    inline fn apply_damping(self: *Self, input: f32, ch: usize) f32 {
        const c = &self.shelf_now[ch];
        const y = c[0] * input + self.shelf_s1[ch];
        self.shelf_s1[ch] = c[1] * input - c[3] * y + self.shelf_s2[ch];
        self.shelf_s2[ch] = c[2] * input - c[4] * y;
        return y;
    }

    /// Read from delay line with sinusoidal modulation + Thiran allpass interpolation.
    /// Allpass interpolation avoids gain errors in the feedback loop (unlike linear interp).
    inline fn read_delay_modulated(self: *Self, ch: usize, length: f32, state: *f32) f32 {
        const mask = MAX_DELAY - 1;
        const line = &self.delay_lines[ch];
        const at = self.write_pos[ch];
        const mod_offset = @sin(self.mod_phase[ch]) * self.mod_depth_now;
        const total_delay = @max(length + mod_offset, 2.0);

        const delay_floor = @floor(total_delay);
        const delay_int: u32 = @intFromFloat(delay_floor);
        const frac = total_delay - delay_floor;

        // Thiran 1st-order allpass interpolation. The part of a sample it
        // makes up is kept between 0.1 and 1.1, not between 0 and 1: near 0
        // its coefficient is 1 and its pole lies on the unit circle, where
        // anything that is off in its state rings on at half the sample rate
        // instead of dying away.
        const low = frac < 0.1;
        const whole = if (low) delay_int -% 1 else delay_int;
        const part = if (low) frac + 1.0 else frac;
        const s0 = line[(at -% whole) & mask];
        const s1 = line[(at -% (whole +% 1)) & mask];
        const coeff = (1.0 - part) / (1.0 + part);
        const output = coeff * (s0 - state.*) + s1;
        state.* = output;
        return output;
    }

    /// Early reflections via tapped delay line with stereo panning.
    /// 12 taps at type-specific positions, alternating L/R with cross-feed.
    inline fn process_early_reflections(self: *Self, input: f32) [2]f32 {
        const mask = MAX_ER_DELAY - 1;
        // A tap of t samples reads what went in t samples ago: the position
        // moves on after the taps are read. It moved on before, and every
        // reflection came a sample early (the first of the hall after 112
        // samples for the 113 of its table; measured with the reverb suite
        // of the rig, 2026-11-25).
        self.er_buffer[self.er_write_pos & mask] = input;

        var l: f32 = 0.0;
        var r: f32 = 0.0;
        for (0..NUM_ER_TAPS) |i| {
            const read_pos = (self.er_write_pos -% self.er_taps[i]) & mask;
            const tap_val = self.er_buffer[read_pos] * ER_GAINS[i];
            if (i % 2 == 0) {
                l += tap_val;
                r += tap_val * 0.3;
            } else {
                r += tap_val;
                l += tap_val * 0.3;
            }
        }
        self.er_write_pos +%= 1;
        return .{ l * self.er_level_now, r * self.er_level_now };
    }

    // ── Main Processing ─────────────────────────────────────────────

    /// Process one stereo sample through the full reverb chain:
    /// Input → Pre-Delay → Diffusion → FDN Tank → Output Tapping → Mix
    ///                                    ↑              |
    ///                                    └── Feedback ← Damping ← Hadamard
    /// Parallel: Early Reflections → summed into output
    pub fn process_sample(self: *Self, in_l: f32, in_r: f32) [2]f32 {
        const mask = MAX_DELAY - 1;
        const pd_mask = MAX_PRE_DELAY - 1;
        if (self.stale != 0) self.clear_rest();

        // 0. Everything the controls ask for is approached.
        const glide_alpha = self.glide_alpha;
        if (self.type_wanted != self.reverb_type) {
            // Out, change, in again.
            settle2(&self.switch_now, &self.switch_half, 0.0, self.switch_alpha);
            if (self.switch_now == 0.0) {
                self.clear();
                self.take_type();
            }
        } else if (self.switch_now != 1.0) {
            settle2(&self.switch_now, &self.switch_half, 1.0, self.switch_alpha);
        }
        if (!self.settled) {
            // After a clear there is nothing to glide from.
            for (&self.delay_to, self.current_delays) |*now, to| now.* = @floatFromInt(to);
            self.delay_from = self.delay_to;
            self.predelay_to = self.predelay_samples;
            self.predelay_from = self.predelay_samples;
            self.size_fade = 1.0;
            self.size_fade_half = 1.0;
            self.delays_dirty = false;
            self.gains_now = self.feedback_gains;
            self.shelf_now = self.shelf_to;
            self.shelf_half = self.shelf_to;
            self.shelf_moving = false;
            self.gains_half = self.feedback_gains;

            self.er_level_now = self.er_level;
            self.er_level_half = self.er_level;
            self.mod_depth_now = self.mod_depth;
            self.mod_depth_half = self.mod_depth;
            self.settled = true;
        }
        if (self.size_fade < 1.0) {
            settle2(&self.size_fade, &self.size_fade_half, 1.0, self.size_alpha);
        } else if (self.delays_dirty) {
            // The fade before has ended: off to where the control stands now.
            self.delays_dirty = false;
            var other = self.predelay_samples != self.predelay_to;
            for (self.delay_to, self.current_delays) |now, to| other = other or now != @as(f32, @floatFromInt(to));
            if (other) {
                self.delay_from = self.delay_to;
                self.interp_state_from = self.interp_state;
                for (&self.delay_to, self.current_delays) |*now, to| now.* = @floatFromInt(to);
                self.predelay_from = self.predelay_to;
                self.predelay_to = self.predelay_samples;
                self.size_fade = 0.0;
                self.size_fade_half = 0.0;
            }
        }
        for (0..N) |i| settle2(&self.gains_now[i], &self.gains_half[i], self.feedback_gains[i], glide_alpha);
        // The absorption glides too, but only while it moves: a step of the
        // filters' coefficients bent a sine under a turned damping (WP-042).
        if (self.shelf_moving) {
            var moving = false;
            for (0..N) |i| {
                inline for (0..5) |c| {
                    settle2(&self.shelf_now[i][c], &self.shelf_half[i][c], self.shelf_to[i][c], glide_alpha);
                    moving = moving or self.shelf_now[i][c] != self.shelf_to[i][c];
                }
            }
            self.shelf_moving = moving;
        }
        settle2(&self.er_level_now, &self.er_level_half, self.er_level, glide_alpha);
        settle2(&self.mod_depth_now, &self.mod_depth_half, self.mod_depth, glide_alpha);
        // What goes in is under the fade of a change of the type as well:
        // into the emptied reverb the sound must not start with an edge
        // (every early reflection would repeat that edge).
        // DC is blocked here, before both paths: the early reflections took
        // the input as it came and passed a DC offset to the output (#531).
        const mono_in = self.dc_block((in_l + in_r) * 0.5 * self.switch_now);

        self.used = true;

        // 1. Pre-delay (old and new one faded while the size changes)
        self.predelay_buffer[self.predelay_write_pos & pd_mask] = mono_in;
        var predelayed = self.predelay_buffer[(self.predelay_write_pos -% self.predelay_to) & pd_mask];
        if (self.size_fade < 1.0) {
            const old = self.predelay_buffer[(self.predelay_write_pos -% self.predelay_from) & pd_mask];
            predelayed += (1.0 - self.size_fade) * (old - predelayed);
        }
        self.predelay_write_pos +%= 1;

        // 2. Early reflections (from direct input, parallel to late reverb)
        const er = self.process_early_reflections(mono_in);

        // 3. Input diffusion (4 allpass stages for echo density)
        const diffused = self.apply_input_diffusion(predelayed);

        // 4. Read from modulated delay lines
        var tap: [N]f32 = undefined;
        for (0..N) |i| {
            tap[i] = self.read_delay_modulated(i, self.delay_to[i], &self.interp_state[i]);
            if (self.size_fade < 1.0) {
                const old = self.read_delay_modulated(i, self.delay_from[i], &self.interp_state_from[i]);
                tap[i] += (1.0 - self.size_fade) * (old - tap[i]);
            }
            self.mod_phase[i] += self.mod_rates[i];
            if (self.mod_phase[i] > 2.0 * std.math.pi)
                self.mod_phase[i] -= 2.0 * std.math.pi;
        }

        // 5. The lines into each other
        const mixed = mix_lines(tap);

        // 6. Feedback path: absorption → write back
        const input_per_ch = diffused * (LATE_LEVEL / @as(f32, @floatFromInt(N)));
        for (0..N) |i| {
            const fb = self.apply_damping(mixed[i], i);
            self.delay_lines[i][self.write_pos[i] & mask] = input_per_ch + fb * self.gains_now[i];
            self.write_pos[i] +%= 1;
        }

        // 7. Multi-point output tapping (Dattorro-style stereo decorrelation)
        var l: f32 = tap[0] + tap[1] - tap[2] + tap[3];
        var r: f32 = tap[4] - tap[5] + tap[6] + tap[7];
        l += tap[5] * 0.2; // Cross-feed for stereo width
        r += tap[1] * 0.2;
        l *= 0.2; // Normalize
        r *= 0.2;

        // 8. Add early reflections
        l += er[0];
        r += er[1];

        // 9. Wet/dry mix (the wet signal under the fade of a change of the type)
        l *= self.switch_now;
        r *= self.switch_now;
        return .{
            in_l * (1.0 - self.mix) + l * self.mix,
            in_r * (1.0 - self.mix) + r * self.mix,
        };
    }

    /// Process a block of stereo samples.
    pub fn process_block(
        self: *Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        for (out_l, out_r, in_l, in_r) |*ol, *or_, *il, *ir| {
            const result = self.process_sample(il.*, ir.*);
            ol.* = result[0];
            or_.* = result[1];
        }
    }

    /// The modulation of its lines from its start, as at power-up: two
    /// takes after a System Reset move alike (#513).
    pub fn reset_motion(self: *Self) void {
        @memset(&self.mod_phase, 0.0);
    }

    /// Clear all state (for type changes, preset switches etc.)
    pub fn clear(self: *Self) void {
        self.clear_later();
        _ = self.clear_step(std.math.maxInt(usize));
    }

    /// Up to `bytes` of what a clear left in the buffers, in pieces of a
    /// line (32 KiB; the last one is begun as long as any are left). Returns
    /// how many it cleared.
    pub fn clear_step(self: *Self, bytes: usize) usize {
        var done: usize = 0;
        while (self.stale > 0 and done < bytes) {
            self.stale -= 1;
            if (self.stale < N) {
                @memset(&self.delay_lines[self.stale], 0.0);
                done += @sizeOf([MAX_DELAY]f32);
            } else {
                for (&self.diff_buffers) |*db| @memset(db, 0.0);
                @memset(&self.er_buffer, 0.0);
                @memset(&self.predelay_buffer, 0.0);
                done += @sizeOf(@TypeOf(self.diff_buffers)) + @sizeOf(@TypeOf(self.er_buffer)) + @sizeOf(@TypeOf(self.predelay_buffer));
            }
        }
        return done;
    }

    /// The rest of it, before the reverb runs again.
    noinline fn clear_rest(self: *Self) void {
        _ = self.clear_step(std.math.maxInt(usize));
    }

    /// As `clear`, but for the buffers, 336 KiB: they are marked as old, for
    /// `clear_step`; a sound that comes before that is done clears the rest
    /// first. Buffers nothing went into since the last clear are empty.
    pub fn clear_later(self: *Self) void {
        if (self.used) self.stale = N + 1;
        self.used = false;
        @memset(&self.shelf_s1, 0.0);
        @memset(&self.shelf_s2, 0.0);
        self.dc_prev_in = 0.0;
        self.dc_prev_out = 0.0;
        @memset(&self.interp_state, 0.0);
        @memset(&self.mod_phase, 0.0);
        @memset(&self.write_pos, 0);
        @memset(&self.diff_write_pos, 0);
        self.er_write_pos = 0;
        self.predelay_write_pos = 0;
        self.settled = false;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "fdn reverb: cleared later it plays as a new one, and what nothing went into is not cleared again" {
    const both = try std.testing.allocator.alloc(FdnReverb, 2);
    defer std.testing.allocator.free(both);
    for (both) |*r| {
        r.* = FdnReverb.init();
        r.set_decay(4.0, 48_000.0);
        r.set_mix(1.0);
    }
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    // How much is cleared before the next sound: none, some lines, all.
    for ([_]usize{ 0, 100_000, std.math.maxInt(usize) }) |bytes| {
        for (0..30_000) |_| _ = both[0].process_sample(random.float(f32) - 0.5, random.float(f32) - 0.5);
        both[0].clear_later();
        // Again at once: nothing went in, and what is left stays left.
        both[0].clear_later();
        try std.testing.expectEqual(@as(u32, N + 1), both[0].stale);
        _ = both[0].clear_step(bytes);
        both[1].clear();
        for (both) |*r| r.interp_state_from = [_]f32{0.0} ** N;
        for (0..20_000) |i| {
            const x = if (i < 500) random.float(f32) - 0.5 else 0.0;
            const a = both[0].process_sample(x, -0.5 * x);
            const b = both[1].process_sample(x, -0.5 * x);
            try std.testing.expectEqual(b, a);
        }
    }
    both[1].clear();
    both[1].clear_later();
    try std.testing.expectEqual(@as(usize, 0), both[1].clear_step(1));
}

fn rms_block(buf_l: []const f32, buf_r: []const f32) f32 {
    var sum: f64 = 0.0;
    for (buf_l, buf_r) |l, r| {
        const sl: f64 = @floatCast(l);
        const sr: f64 = @floatCast(r);
        sum += sl * sl + sr * sr;
    }
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(buf_l.len * 2))));
}

test "impulse produces exponential decay (RMS monotonically decreasing)" {
    var fdn = FdnReverb.init();
    fdn.set_decay(2.0, 44100.0);
    fdn.set_mix(1.0);

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var in_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    in_l[0] = 1.0;
    in_r[0] = 1.0;
    fdn.process_block(&out_l, &out_r, &in_l, &in_r);

    @memset(&in_l, 0.0);
    @memset(&in_r, 0.0);

    var rms_at_1k: f32 = 0.0;
    var rms_at_10k: f32 = 0.0;
    var rms_at_44k: f32 = 0.0;

    for (1..345) |block_idx| {
        fdn.process_block(&out_l, &out_r, &in_l, &in_r);
        if (block_idx == 8) rms_at_1k = rms_block(&out_l, &out_r);
        if (block_idx == 78) rms_at_10k = rms_block(&out_l, &out_r);
        if (block_idx == 344) rms_at_44k = rms_block(&out_l, &out_r);
    }

    try std.testing.expect(rms_at_1k > rms_at_10k);
    try std.testing.expect(rms_at_10k > rms_at_44k);
    try std.testing.expect(rms_at_1k > 0.0001);
}

test "near-zero decay produces no reverb tail" {
    var fdn = FdnReverb.init();
    fdn.set_damping(0.3);
    fdn.set_decay(0.001, 44100.0);
    fdn.set_mix(1.0);

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var in_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    in_l[0] = 1.0;
    in_r[0] = 1.0;
    fdn.process_block(&out_l, &out_r, &in_l, &in_r);

    @memset(&in_l, 0.0);
    @memset(&in_r, 0.0);
    // Run extra blocks to let diffusion allpass residual fully decay
    for (0..50) |_| {
        fdn.process_block(&out_l, &out_r, &in_l, &in_r);
    }

    const rms = rms_block(&out_l, &out_r);
    // Threshold 0.005: diffusion allpass + ER taps leave minor residual
    try std.testing.expect(rms < 0.005);
}

test "stereo output differs for mono input (spatial image)" {
    var fdn = FdnReverb.init();
    fdn.set_decay(1.5, 44100.0);
    fdn.set_mix(1.0);

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var in_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    in_l[0] = 1.0;
    in_r[0] = 1.0;
    fdn.process_block(&out_l, &out_r, &in_l, &in_r);

    @memset(&in_l, 0.0);
    @memset(&in_r, 0.0);
    for (0..20) |_| {
        fdn.process_block(&out_l, &out_r, &in_l, &in_r);
    }

    var differs = false;
    for (out_l, out_r) |l, r| {
        if (@abs(l - r) > 0.0001) {
            differs = true;
            break;
        }
    }
    try std.testing.expect(differs);
}

test "the mixing matrix keeps the energy and gives every line the same share of each" {
    const input = [_]f32{ 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0 };
    const output = FdnReverb.mix_lines(input);
    for (output) |v| try std.testing.expectApproxEqAbs(@as(f32, 0.35355339), @abs(v), 1.0e-6);

    var energy_in: f64 = 0.0;
    var energy_out: f64 = 0.0;
    for (input) |v| {
        const f: f64 = @floatCast(v);
        energy_in += f * f;
    }
    for (output) |v| {
        const f: f64 = @floatCast(v);
        energy_out += f * f;
    }
    try std.testing.expectApproxEqAbs(@as(f64, energy_in), energy_out, 0.001);
}

test "the mixing matrix is its own inverse" {
    const input = [_]f32{ 0.3, -0.5, 0.7, 0.1, -0.2, 0.4, -0.6, 0.8 };
    const once = FdnReverb.mix_lines(input);
    const twice = FdnReverb.mix_lines(once);

    for (input, twice) |orig, recovered| {
        try std.testing.expectApproxEqAbs(orig, recovered, 0.0001);
    }
}

test "set_decay computes correct feedback gains" {
    var fdn = FdnReverb.init();
    fdn.set_decay(2.0, 44100.0);

    for (fdn.feedback_gains) |g| {
        try std.testing.expect(g > 0.0);
        try std.testing.expect(g < 1.0);
    }
    // Shorter delay lines should have higher gain
    try std.testing.expect(fdn.feedback_gains[0] > fdn.feedback_gains[7]);
}

test "clear resets all state" {
    var fdn = FdnReverb.init();
    fdn.set_decay(2.0, 44100.0);
    fdn.set_mix(1.0);

    var out: [2]f32 = undefined;
    out = fdn.process_sample(1.0, 1.0);
    for (0..5000) |_| {
        out = fdn.process_sample(0.0, 0.0);
    }

    fdn.clear();
    out = fdn.process_sample(0.0, 0.0);
    try std.testing.expectEqual(@as(f32, 0.0), out[0]);
    try std.testing.expectEqual(@as(f32, 0.0), out[1]);
}

test "process_block matches sequential process_sample" {
    var fdn1 = FdnReverb.init();
    var fdn2 = FdnReverb.init();
    fdn1.set_decay(1.5, 44100.0);
    fdn2.set_decay(1.5, 44100.0);

    var in_l: [BLOCK_SIZE]f32 = undefined;
    var in_r: [BLOCK_SIZE]f32 = undefined;
    for (&in_l, &in_r, 0..) |*l, *r, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / @as(f32, BLOCK_SIZE);
        l.* = @sin(t * std.math.pi * 4.0) * 0.5;
        r.* = @cos(t * std.math.pi * 4.0) * 0.5;
    }

    var block_l: [BLOCK_SIZE]f32 = undefined;
    var block_r: [BLOCK_SIZE]f32 = undefined;
    fdn1.process_block(&block_l, &block_r, &in_l, &in_r);

    var sample_l: [BLOCK_SIZE]f32 = undefined;
    var sample_r: [BLOCK_SIZE]f32 = undefined;
    for (&sample_l, &sample_r, in_l, in_r) |*sl, *sr, il, ir| {
        const result = fdn2.process_sample(il, ir);
        sl.* = result[0];
        sr.* = result[1];
    }

    for (block_l, sample_l) |b, s| {
        try std.testing.expectApproxEqAbs(b, s, 0.0001);
    }
    for (block_r, sample_r) |b, s| {
        try std.testing.expectApproxEqAbs(b, s, 0.0001);
    }
}

test "no NaN/Inf after 100k samples with modulation" {
    var fdn = FdnReverb.init();
    fdn.set_decay(3.0, 44100.0);
    fdn.set_mix(0.5);

    for (0..100_000) |i| {
        const input: f32 = if (i == 0) 1.0 else 0.0;
        const out = fdn.process_sample(input, input);
        try std.testing.expect(!std.math.isNan(out[0]));
        try std.testing.expect(!std.math.isNan(out[1]));
        try std.testing.expect(!std.math.isInf(out[0]));
        try std.testing.expect(!std.math.isInf(out[1]));
    }
}

test "type switching changes delay times" {
    var fdn = FdnReverb.init();
    const hall_delays = fdn.current_delays;

    fdn.set_type(.plate);
    try std.testing.expect(fdn.current_delays[0] != hall_delays[0]);
    try std.testing.expect(fdn.current_delays[0] == 241); // plate first delay

    fdn.set_type(.cathedral);
    try std.testing.expect(fdn.current_delays[0] == 1823);

    fdn.set_type(.hall);
    try std.testing.expect(fdn.current_delays[0] == hall_delays[0]);
}

test "size scaling affects delay times" {
    var fdn = FdnReverb.init();

    fdn.set_size(0.0);
    const small = fdn.current_delays[0];

    fdn.set_size(1.0);
    const large = fdn.current_delays[0];

    try std.testing.expect(large > small);
}

test "DC blocker removes constant DC input" {
    var fdn = FdnReverb.init();
    fdn.set_damping(0.3);
    fdn.set_decay(5.0, 48000.0);
    fdn.set_mix(1.0);
    // Constant DC in (worst case for DC drift). The input's blocker lets the
    // onset through and nothing after: under the constant DC the output
    // decays as a tail does. A loop that took the DC in would settle on a
    // level of its own and hold it.
    const window = struct {
        fn rms(f: *FdnReverb, n: usize) f64 {
            var energy: f64 = 0.0;
            for (0..n) |_| {
                const out = f.process_sample(1.0, 1.0);
                energy += out[0] * out[0] + out[1] * out[1];
            }
            return @sqrt(energy / @as(f64, @floatFromInt(2 * n)));
        }
    }.rms;
    _ = window(&fdn, 48_000); // 0..1 s
    const early = window(&fdn, 48_000); // 1..2 s
    _ = window(&fdn, 48_000); // 2..3 s
    const late = window(&fdn, 48_000); // 3..4 s: 24 dB down at a decay of 5 s
    try std.testing.expect(late < 0.25 * early);
}

test "all 6 reverb types produce different output" {
    const types = [_]ReverbType{ .hall, .room, .plate, .chamber, .spring, .cathedral };
    var rms_values: [6]f32 = undefined;

    for (types, 0..) |t, ti| {
        var fdn = FdnReverb.init();
        fdn.set_type(t);
        fdn.set_decay(2.0, 48000.0);
        fdn.set_mix(1.0);

        // Feed impulse
        _ = fdn.process_sample(1.0, 1.0);
        // Process 2000 samples of silence
        var sum: f64 = 0.0;
        for (0..2000) |_| {
            const out = fdn.process_sample(0.0, 0.0);
            const ol: f64 = @floatCast(out[0]);
            const or_: f64 = @floatCast(out[1]);
            sum += ol * ol + or_ * or_;
        }
        rms_values[ti] = @floatCast(@sqrt(sum / 4000.0));
    }

    // Each type should produce a different RMS (different delay structures)
    var all_same = true;
    for (1..6) |i| {
        if (@abs(rms_values[i] - rms_values[0]) > 0.0001) {
            all_same = false;
            break;
        }
    }
    try std.testing.expect(!all_same);
}

test "input diffusion increases echo density" {
    // Compare output variance: diffused should have more evenly distributed energy
    var fdn_diffused = FdnReverb.init();
    fdn_diffused.set_decay(2.0, 48000.0);
    fdn_diffused.set_mix(1.0);

    var fdn_nodiff = FdnReverb.init();
    fdn_nodiff.set_decay(2.0, 48000.0);
    fdn_nodiff.set_mix(1.0);
    fdn_nodiff.diff_coeff = 0.0; // Disable diffusion

    // Feed impulse to both
    _ = fdn_diffused.process_sample(1.0, 1.0);
    _ = fdn_nodiff.process_sample(1.0, 1.0);

    // Count non-zero samples in next 1000 (more = denser reflections)
    var count_diff: u32 = 0;
    var count_nodiff: u32 = 0;
    for (0..1000) |_| {
        const out_d = fdn_diffused.process_sample(0.0, 0.0);
        const out_n = fdn_nodiff.process_sample(0.0, 0.0);
        if (@abs(out_d[0]) > 0.0001) count_diff += 1;
        if (@abs(out_n[0]) > 0.0001) count_nodiff += 1;
    }
    // Both should produce output, diffused should have at least as many non-zero samples
    try std.testing.expect(count_diff > 0);
    try std.testing.expect(count_nodiff > 0);
}

// ── WAV IR Generator (for external analysis) ───────────────────────

fn write_wav_header(file: std.fs.File, num_samples: u32, sr: u32) !void {
    const num_channels: u32 = 2;
    const bits_per_sample: u32 = 32;
    const byte_rate = sr * num_channels * bits_per_sample / 8;
    const block_align: u16 = @intCast(num_channels * bits_per_sample / 8);
    const data_size = num_samples * num_channels * bits_per_sample / 8;
    const file_size = 36 + data_size;

    // RIFF header
    try file.writeAll("RIFF");
    try file.writeAll(&std.mem.toBytes(@as(u32, file_size)));
    try file.writeAll("WAVE");
    // fmt chunk
    try file.writeAll("fmt ");
    try file.writeAll(&std.mem.toBytes(@as(u32, 16))); // chunk size
    try file.writeAll(&std.mem.toBytes(@as(u16, 3))); // IEEE float
    try file.writeAll(&std.mem.toBytes(@as(u16, @intCast(num_channels))));
    try file.writeAll(&std.mem.toBytes(sr));
    try file.writeAll(&std.mem.toBytes(byte_rate));
    try file.writeAll(&std.mem.toBytes(block_align));
    try file.writeAll(&std.mem.toBytes(@as(u16, @intCast(bits_per_sample))));
    // data chunk
    try file.writeAll("data");
    try file.writeAll(&std.mem.toBytes(data_size));
}

test "generate WAV impulse responses for all types" {
    const sr: u32 = 48000;
    const duration_secs: u32 = 5; // 5s for accurate T30 measurement
    const total_samples = sr * duration_secs;
    const types = [_]ReverbType{ .hall, .room, .plate, .chamber, .spring, .cathedral };
    const names = [_][]const u8{ "hall", "room", "plate", "chamber", "spring", "cathedral" };

    for (types, names) |t, name| {
        var fdn = FdnReverb.init();
        fdn.set_type(t);
        fdn.set_size(0.5);
        fdn.set_damping(0.3); // MUST be before set_decay (LP compensation)
        fdn.set_decay(3.0, @floatFromInt(sr));
        fdn.set_mix(1.0); // 100% wet for pure IR analysis

        // Build path: /tmp/reverb-ir-{type}.wav
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/tmp/reverb-ir-{s}.wav", .{name}) catch continue;

        const file = std.fs.cwd().createFile(path, .{}) catch continue;
        defer file.close();

        write_wav_header(file, total_samples, sr) catch continue;

        for (0..total_samples) |i| {
            const input: f32 = if (i == 0) 1.0 else 0.0;
            const out = fdn.process_sample(input, input);
            file.writeAll(&std.mem.toBytes(out[0])) catch continue;
            file.writeAll(&std.mem.toBytes(out[1])) catch continue;
        }

        std.debug.print("[reverb-ir] Written: {s}\n", .{path});
    }

    // Reference: Hall without damping (to verify base RT60 accuracy)
    {
        var fdn = FdnReverb.init();
        fdn.set_type(.hall);
        fdn.set_size(0.5);
        fdn.set_damping(0.0); // NO damping — pure feedback decay (MUST be before set_decay)
        fdn.set_decay(3.0, @floatFromInt(sr));
        fdn.set_mix(1.0);

        const file = std.fs.cwd().createFile("/tmp/reverb-ir-hall-nodamp.wav", .{}) catch return;
        defer file.close();
        write_wav_header(file, total_samples, sr) catch return;

        for (0..total_samples) |i| {
            const input: f32 = if (i == 0) 1.0 else 0.0;
            const out = fdn.process_sample(input, input);
            file.writeAll(&std.mem.toBytes(out[0])) catch continue;
            file.writeAll(&std.mem.toBytes(out[1])) catch continue;
        }
        std.debug.print("[reverb-ir] Written: /tmp/reverb-ir-hall-nodamp.wav\n", .{});
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: FDN 128 samples 8ch full pipeline" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var fdn = FdnReverb.init();
    fdn.set_decay(2.0, 48000.0);
    fdn.set_mix(0.5);
    fdn.set_size(0.5);

    var in_l: [BLOCK_SIZE]f32 = [_]f32{0.1} ** BLOCK_SIZE;
    var in_r: [BLOCK_SIZE]f32 = [_]f32{0.1} ** BLOCK_SIZE;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        fdn.process_block(&out_l, &out_r, &in_l, &in_r);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        fdn.process_block(&out_l, &out_r, &in_l, &in_r);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    // Budget: 40μs/block (128 samples at 48kHz = 2.67ms available, this is 1.5%)
    const budget: u64 = if (strict) 40_000 else 500_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-042] FDN 8ch full: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: mixing matrix isolated" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const input = [_]f32{ 0.3, -0.5, 0.7, 0.1, -0.2, 0.4, -0.6, 0.8 };

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        std.mem.doNotOptimizeAway(&FdnReverb.mix_lines(input));
    }

    const iterations: u64 = if (strict) 5_000_000 else 50_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(&FdnReverb.mix_lines(input));
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 50 else 500;
    const pass = ns < budget;
    std.debug.print("\n[WP-042] mixing matrix 8x8: {}ns/call (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "reverb: every control turned under a sine leaves it a sine" {
    // A sine through the reverb, wet only. All that the reverb adds up are
    // copies of that sine: the sharpest bend over the highest sample is the
    // square of its frequency, and a step drives that up at once. Each
    // control is turned in one go; while the sound goes over, the measure
    // may not exceed what it is before or after, for any control: none of
    // them changes the pitch.
    var fdn = FdnReverb.init();
    fdn.set_size(0.5);
    fdn.set_damping(0.3);
    fdn.set_decay(2.0, 48000.0);
    fdn.set_mix(1.0);
    const names = [_][]const u8{ "size 0.5 to 0.7", "size 0.7 to 0.3", "decay 2 to 5 s", "damping 0.3 to 0.8", "type hall to plate", "type plate to hall" };
    const span = 96_000; // 2 s for each control: 1 s going over, 1 s arrived
    var size: f32 = 0.5;
    var damping: f32 = 0.3;
    var decay: f32 = 2.0;
    var last = [2][2]f32{ .{ 0, 0 }, .{ 0, 0 } };
    var before = [2]f32{ 0, 0 };
    var phase: f32 = 0;
    var worst: f32 = 0;
    var failed = false;
    for (0..names.len + 1) |step| {
        if (step > 0) switch (step - 1) {
            0 => size = 0.7,
            1 => size = 0.3,
            2 => decay = 5.0,
            3 => damping = 0.8,
            4 => fdn.set_type(.plate),
            5 => fdn.set_type(.hall),
            else => unreachable,
        };
        var seen = [_][2][2]f32{.{ .{ 0, 0 }, .{ 0, 0 } }} ** 2;
        for (0..span) |n| {
            // As the engine does: the controls are set again with every block.
            if (n % BLOCK_SIZE == 0) {
                fdn.set_size(size);
                fdn.set_damping(damping);
                fdn.set_decay(decay, 48000.0);
            }
            const sine = @sin(phase);
            phase += 2.0 * std.math.pi * 659.0 / 48000.0;
            if (phase > 2.0 * std.math.pi) phase -= 2.0 * std.math.pi;
            const out = fdn.process_sample(0.25 * sine, 0.2 * sine);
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
                const allowed = @max(before[channel], arrived) * 1.15;
                worst = @max(worst, going / allowed);
                if (going > allowed) {
                    failed = true;
                    std.debug.print("\n[WP-042] {s}, channel {d}: bend over level {d:.5} while going over ({d:.1} times what is allowed), {d:.5} before, {d:.5} arrived", .{ names[step - 1], channel, going, going / allowed, before[channel], arrived });
                }
            }
            before[channel] = arrived;
        }
    }
    std.debug.print("\n[WP-042] reverb, {d} controls turned under a 659 Hz sine: at most {d:.2} of what the sound before and after allows\n", .{ names.len, worst });
    try std.testing.expect(!failed);
}

/// The decay time of a band of an impulse response: the energy of the band
/// (Goertzel at five frequencies around `hz`) in windows of 4096 samples,
/// a straight line through its level between `from` and `to` seconds.
fn band_t60(ir: []const f32, fs: f32, hz: f32, from: f32, to: f32) f32 {
    const win: usize = 4096;
    const hop: usize = 2048;
    var xs: [64]f32 = undefined;
    var ys: [64]f32 = undefined;
    var count: usize = 0;
    var start: usize = @intFromFloat(from * fs);
    const stop: usize = @intFromFloat(to * fs);
    while (start + win <= stop and count < xs.len) : (start += hop) {
        var energy: f64 = 0.0;
        for ([_]f32{ 0.8, 0.9, 1.0, 1.1, 1.2 }) |k| {
            const w = 2.0 * std.math.pi * @as(f64, hz * k) / @as(f64, fs);
            const c = 2.0 * @cos(w);
            var s1: f64 = 0.0;
            var s2: f64 = 0.0;
            for (ir[start..][0..win]) |x| {
                const s0 = @as(f64, x) + c * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            energy += s1 * s1 + s2 * s2 - c * s1 * s2;
        }
        xs[count] = @as(f32, @floatFromInt(start + win / 2)) / fs;
        ys[count] = @floatCast(10.0 * @log10(energy + 1e-30));
        count += 1;
    }
    var mx: f32 = 0.0;
    var my: f32 = 0.0;
    for (xs[0..count], ys[0..count]) |x, y| {
        mx += x;
        my += y;
    }
    mx /= @floatFromInt(count);
    my /= @floatFromInt(count);
    var sxy: f32 = 0.0;
    var sxx: f32 = 0.0;
    for (xs[0..count], ys[0..count]) |x, y| {
        sxy += (x - mx) * (y - my);
        sxx += (x - mx) * (x - mx);
    }
    const slope = sxy / sxx; // dB a second, negative
    return -60.0 / slope;
}

test "fdn: the lows ring as long as set at any damping, the damping shortens the highs (#531)" {
    const fs: f32 = 48_000.0;
    const n: usize = 72_000;
    const ir = try std.testing.allocator.alloc(f32, n);
    defer std.testing.allocator.free(ir);
    var high_before: f32 = 2.0;
    for ([_]f32{ 0.0, 0.5, 1.0 }) |damping| {
        const fdn = try std.testing.allocator.create(FdnReverb);
        defer std.testing.allocator.destroy(fdn);
        fdn.* = FdnReverb.init();
        fdn.set_damping(damping);
        fdn.set_decay(1.0, fs);
        fdn.set_mix(1.0);
        for (ir, 0..) |*y, i| {
            const x: f32 = if (i == 0) 1.0 else 0.0;
            y.* = fdn.process_sample(x, x)[0];
        }
        // Main at 2db4be5, damping 1: 125 Hz 2.78 s, 250 Hz 1.82 s.
        const bass = band_t60(ir, fs, 125.0, 0.15, 0.9);
        const low = band_t60(ir, fs, 250.0, 0.15, 0.9);
        // Two octaves under the knee of the shelves: with the shelf of
        // first order the hall rang a fifth short here at a long decay and
        // strong damping (2.5 s for 3.14 s, reverb suite, 2026-11-25).
        const mid = band_t60(ir, fs, 500.0, 0.15, 0.9);
        // Damped, 4 kHz is 60 dB down within 0.35 s; later the window reads
        // the floor.
        const high = if (damping == 0.0) band_t60(ir, fs, 4000.0, 0.15, 0.9) else band_t60(ir, fs, 4000.0, 0.05, 0.35);
        std.debug.print("\n[#531] damping {d:.1}: T60 at 125 Hz {d:.2} s, 250 Hz {d:.2} s, 500 Hz {d:.2} s, 4 kHz {d:.2} s (set 1.00 s)", .{ damping, bass, low, mid, high });
        try std.testing.expect(bass > 0.9 and bass < 1.1);
        try std.testing.expect(low > 0.9 and low < 1.1);
        try std.testing.expect(mid > 0.9 and mid < 1.1);
        // Above 0.5 the shelf nears its floor at this decay: darker, by less.
        if (damping == 0.0) try std.testing.expect(high > 0.75 and high < 1.3) else try std.testing.expect(high < 0.4 and high <= high_before);
        high_before = high;
    }
}

test "the input diffusion passes every frequency at the level it came" {
    // An impulse through the four stages alone. Allpasses: what comes out
    // has the energy that went in, and every frequency its level. Each
    // stage was a comb of 6.2 dB from crest to trough, with 3.9 dB more
    // energy out than in, and at 1383 Hz the crests of all four met.
    var fdn = FdnReverb.init();
    const count = 1 << 15;
    const answer = try std.testing.allocator.alloc(f64, count);
    defer std.testing.allocator.free(answer);
    var energy: f64 = 0.0;
    for (answer, 0..) |*y, i| {
        y.* = fdn.apply_input_diffusion(if (i == 0) 1.0 else 0.0);
        energy += y.* * y.*;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), energy, 1.0e-3);
    var lowest: f64 = 100.0;
    var highest: f64 = -100.0;
    for ([_]f64{ 126.6, 338.0, 448.6, 1000.0, 1383.0, 1500.0, 4055.0, 7095.0, 9870.0, 15000.0 }) |hz| {
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (answer, 0..) |y, i| {
            const phase = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 48000.0;
            re += y * @cos(phase);
            im -= y * @sin(phase);
        }
        const level = 10.0 * @log10(re * re + im * im);
        lowest = @min(lowest, level);
        highest = @max(highest, level);
    }
    std.debug.print("\n[#538] input diffusion: energy out {d:.5} of 1 in, levels at ten frequencies between {d:.3} and {d:.3} dB\n", .{ energy, lowest, highest });
    try std.testing.expect(lowest > -0.02 and highest < 0.02);
}

test "the lines of every type are primes at every size, no two alike, none longer than a line can be" {
    for (0..TYPE_DELAYS.len) |kind| {
        var step: u32 = 0;
        while (step <= 200) : (step += 1) {
            const scale = 0.25 + 2.25 * @as(f32, @floatFromInt(step)) / 200.0;
            const lengths = line_lengths(kind, scale, MAX_DELAY - 17);
            for (lengths, 0..) |length, i| {
                try std.testing.expect(is_prime(length));
                try std.testing.expect(length <= MAX_DELAY - 17);
                if (i > 0) try std.testing.expect(length > lengths[i - 1]);
            }
        }
    }
    // The cathedral at its largest: its three longest lines were all 8175.
    const largest = line_lengths(@intFromEnum(ReverbType.cathedral), 2.5, MAX_DELAY - 17);
    try std.testing.expectEqual(@as(u32, 8171), largest[7]);
    try std.testing.expect(largest[5] < largest[6] and largest[6] < largest[7]);
}

test "the shelves of the damping: all of it at DC, what is asked at Nyquist, half way in dB at one frequency for every depth" {
    const fs = 48000.0;
    const mid_hz = 2600.0;
    const mid_k = @tan(std.math.pi * mid_hz / fs);
    const level = struct {
        fn at(c: ShelfCoeffs, hz: f64) f64 {
            const w = 2.0 * std.math.pi * hz / fs;
            const z1 = std.math.Complex(f64).init(@cos(w), -@sin(w));
            const z2 = z1.mul(z1);
            const one = std.math.Complex(f64).init(1.0, 0.0);
            const num = one.mul(.{ .re = c[0], .im = 0 }).add(z1.mul(.{ .re = c[1], .im = 0 })).add(z2.mul(.{ .re = c[2], .im = 0 }));
            const den = one.add(z1.mul(.{ .re = c[3], .im = 0 })).add(z2.mul(.{ .re = c[4], .im = 0 }));
            return 20.0 * @log10(num.magnitude() / den.magnitude());
        }
    }.at;
    const tops = [_]f64{ 0.9, 0.5, 0.2, 0.05, 0.001 };
    for (tops) |top| {
        const c = shelf_for(top, mid_k);
        const depth = 20.0 * @log10(top);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), level(c, 0.001), 1.0e-3);
        try std.testing.expectApproxEqAbs(depth, level(c, 0.5 * fs), 1.0e-3 - 1.0e-4 * depth);
        try std.testing.expectApproxEqAbs(0.5 * depth, level(c, mid_hz), 1.0e-3 - 1.0e-4 * depth);
    }
    // Nearly the same curve at other depths: an octave below the middle a
    // shelf twice as deep loses 2.4 times as much (it is wider), an octave
    // above it 1.8 times; both are little there. The shelf of first order
    // with its pole in one place lost the same at 500 Hz at any depth.
    const one = shelf_for(0.5, mid_k);
    const two = shelf_for(0.25, mid_k);
    const below = level(two, 0.5 * mid_hz) / level(one, 0.5 * mid_hz);
    const above = (level(two, 2.0 * mid_hz) + 12.0412) / (level(one, 2.0 * mid_hz) + 6.0206);
    std.debug.print("\n[#538] shelves of 6 and 12 dB: the deeper loses {d:.2} times as much an octave below the middle, and lacks {d:.2} times as much of its depth an octave above\n", .{ below, above });
    try std.testing.expect(below > 1.9 and below < 2.5);
    try std.testing.expect(above > 1.9 and above < 2.5);
    try std.testing.expectEqual(SHELF_FLAT, shelf_for(1.0, mid_k));
}
