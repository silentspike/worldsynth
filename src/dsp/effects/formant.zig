const std = @import("std");
const builtin = @import("builtin");
const glide_mod = @import("../utilities/glide.zig");

// ── Formant effect (WP-049) ─────────────────────────────────────────
// A vowel laid over the sound: the five formants of a sung vowel as five
// resonances, the vowel moving from A over E, I and O to U.
//
// What a vowel is, is where the poles of the vocal tract lie: for each
// formant a frequency and a bandwidth. The usual formant filter is five
// bandpasses side by side with the levels of a table. Added up they cancel
// each other between the formants (with the same sign 18 to 37 dB under
// the lower of two neighbours; with the signs in turn still 22 to 57 dB
// between the second and the third, where the skirt of the first comes in
// against them), and below the first formant and above the last nothing is
// left of the sound.
//
// Here each formant is a bell in series,
//
//     H(s) = (s² + (G/Q) s + 1) / (s² + s/Q + 1),    Q = frequency / bandwidth
//
// (s in units of the formant frequency). Its poles are the formant: the
// frequency and the bandwidth of the table. Its zeros only take the gain
// back to 1 away from the formant.
//
//   - Every bell is 1 or more at every frequency, and so is their product:
//     nothing is taken out of the sound, and there is nothing between two
//     formants that could cancel. What the effect does to the level as a
//     whole is one factor behind the bells.
//   - With every gain at 1 the bells are the identity. The depth of the
//     effect scales the gains in dB: at depth 0 the signal itself, without
//     a second path that could go out of phase with it.
//
// The gains are solved, when this is compiled, so that at full depth the
// level AT each formant is the level of the table, FLOOR_DB over the
// untouched sound for the strongest one (the bells of neighbouring
// formants lift each other; taking the levels of the table as the gains
// leaves close formants up to 5 dB too high). Where a weak formant lies on
// the skirt of a strong neighbour that is already above its level, its
// gain is 0 dB and it stays there (at most 3.3 dB over the table, for
// formants 20 dB down and more). A formant further down than FLOOR_DB
// would have to lie under the untouched sound; it is not there.
//
// Tables: the formant values in the Csound manual (appendix "Formant
// Values"; frequency in Hz, level in dB, bandwidth in Hz) for a bass, a
// tenor, a countertenor, an alto and a soprano. The voice is a place
// between them, as the vowel is a place between A, E, I, O and U. The
// sharpness makes every formant narrower or wider than the table has it;
// the gains stay those solved for the table.
//
// The bells are mapped to the sample rate by the bilinear transform with
// the bandwidth of the poles kept in Hz. The formants lie below 5 kHz, far
// from half the sample rate: the vowel is within 0.05 dB of the analog one
// from 20 Hz to 20 kHz at 44.1 kHz and above (0.12 dB with the formants
// twice as wide as the table has them).
//
// Every control glides (two lowpasses in a row, worked out every 16
// samples; the filters move in a straight line in between). Depth and
// sharpness take 4 ms each lowpass. Vowel and voice move the formants and
// take 30 ms: a formant swept across an octave within a few milliseconds
// strikes its resonator, which rings on by itself (a vowel set from A to U
// at once left a ping between 1 and 2 kHz, 44 dB under the tone it was
// laid over; with 30 ms it is 71 dB under). A mouth does not move faster
// either.
// No heap allocation — all state is inline.

pub const NUM_FORMANTS: usize = 5;
pub const NUM_VOWELS: usize = 5;
pub const NUM_VOICES: usize = 5;
/// The voice the effect has when nothing is set: the tenor.
pub const HOME_VOICE: usize = 1;

/// How far the strongest formant stands over the untouched sound at full
/// depth, in dB.
pub const FLOOR_DB: f64 = 24.0;
/// The share of FLOOR_DB the whole is turned down by at full depth, so that
/// a sawtooth is about as loud with the effect as without (averaged over
/// the vowels and over notes from 55 to 880 Hz it would be 9.7 dB louder).
pub const TURN_DOWN: f64 = 0.4;

const CONTROL_PERIOD: u32 = 16;
/// Time constant of each of the two lowpasses depth and sharpness glide
/// through, and of those of vowel and voice.
const SMOOTH_S: f64 = 0.004;
const MOVE_S: f64 = 0.030;
/// No formant, with half its bandwidth, above this share of the sample rate.
const TOP_SHARE: f64 = 0.45;

const LN10_OVER_20: f64 = 0.11512925464970229;

pub const Vowel = struct {
    hz: [NUM_FORMANTS]f64,
    level_db: [NUM_FORMANTS]f64,
    width_hz: [NUM_FORMANTS]f64,
};

/// A, E, I, O, U of a bass, a tenor, a countertenor, an alto and a soprano.
pub const VOICES = [NUM_VOICES][NUM_VOWELS]Vowel{
    .{
        .{ .hz = .{ 600, 1040, 2250, 2450, 2750 }, .level_db = .{ 0, -7, -9, -9, -20 }, .width_hz = .{ 60, 70, 110, 120, 130 } },
        .{ .hz = .{ 400, 1620, 2400, 2800, 3100 }, .level_db = .{ 0, -12, -9, -12, -18 }, .width_hz = .{ 40, 80, 100, 120, 120 } },
        .{ .hz = .{ 250, 1750, 2600, 3050, 3340 }, .level_db = .{ 0, -30, -16, -22, -28 }, .width_hz = .{ 60, 90, 100, 120, 120 } },
        .{ .hz = .{ 400, 750, 2400, 2600, 2900 }, .level_db = .{ 0, -11, -21, -20, -40 }, .width_hz = .{ 40, 80, 100, 120, 120 } },
        .{ .hz = .{ 350, 600, 2400, 2675, 2950 }, .level_db = .{ 0, -20, -32, -28, -36 }, .width_hz = .{ 40, 80, 100, 120, 120 } },
    },
    .{
        .{ .hz = .{ 650, 1080, 2650, 2900, 3250 }, .level_db = .{ 0, -6, -7, -8, -22 }, .width_hz = .{ 80, 90, 120, 130, 140 } },
        .{ .hz = .{ 400, 1700, 2600, 3200, 3580 }, .level_db = .{ 0, -14, -12, -14, -20 }, .width_hz = .{ 70, 80, 100, 120, 120 } },
        .{ .hz = .{ 290, 1870, 2800, 3250, 3540 }, .level_db = .{ 0, -15, -18, -20, -30 }, .width_hz = .{ 40, 90, 100, 120, 120 } },
        .{ .hz = .{ 400, 800, 2600, 2800, 3000 }, .level_db = .{ 0, -10, -12, -12, -26 }, .width_hz = .{ 40, 80, 100, 120, 120 } },
        .{ .hz = .{ 350, 600, 2700, 2900, 3300 }, .level_db = .{ 0, -20, -17, -14, -26 }, .width_hz = .{ 40, 60, 100, 120, 120 } },
    },
    .{
        .{ .hz = .{ 660, 1120, 2750, 3000, 3350 }, .level_db = .{ 0, -6, -23, -24, -38 }, .width_hz = .{ 80, 90, 120, 130, 140 } },
        .{ .hz = .{ 440, 1800, 2700, 3000, 3300 }, .level_db = .{ 0, -14, -18, -20, -20 }, .width_hz = .{ 70, 80, 100, 120, 120 } },
        .{ .hz = .{ 270, 1850, 2900, 3350, 3590 }, .level_db = .{ 0, -24, -24, -36, -36 }, .width_hz = .{ 40, 90, 100, 120, 120 } },
        .{ .hz = .{ 430, 820, 2700, 3000, 3300 }, .level_db = .{ 0, -10, -26, -22, -34 }, .width_hz = .{ 40, 80, 100, 120, 120 } },
        .{ .hz = .{ 370, 630, 2750, 3000, 3400 }, .level_db = .{ 0, -20, -23, -30, -34 }, .width_hz = .{ 40, 60, 100, 120, 120 } },
    },
    .{
        .{ .hz = .{ 800, 1150, 2800, 3500, 4950 }, .level_db = .{ 0, -4, -20, -36, -60 }, .width_hz = .{ 80, 90, 120, 130, 140 } },
        .{ .hz = .{ 400, 1600, 2700, 3300, 4950 }, .level_db = .{ 0, -24, -30, -35, -60 }, .width_hz = .{ 60, 80, 120, 150, 200 } },
        .{ .hz = .{ 350, 1700, 2700, 3700, 4950 }, .level_db = .{ 0, -20, -30, -36, -60 }, .width_hz = .{ 50, 100, 120, 150, 200 } },
        .{ .hz = .{ 450, 800, 2830, 3500, 4950 }, .level_db = .{ 0, -9, -16, -28, -55 }, .width_hz = .{ 70, 80, 100, 130, 135 } },
        .{ .hz = .{ 325, 700, 2530, 3500, 4950 }, .level_db = .{ 0, -12, -30, -40, -64 }, .width_hz = .{ 50, 60, 170, 180, 200 } },
    },
    .{
        .{ .hz = .{ 800, 1150, 2900, 3900, 4950 }, .level_db = .{ 0, -6, -32, -20, -50 }, .width_hz = .{ 80, 90, 120, 130, 140 } },
        .{ .hz = .{ 350, 2000, 2800, 3600, 4950 }, .level_db = .{ 0, -20, -15, -40, -56 }, .width_hz = .{ 60, 100, 120, 150, 200 } },
        .{ .hz = .{ 270, 2140, 2950, 3900, 4950 }, .level_db = .{ 0, -12, -26, -26, -44 }, .width_hz = .{ 60, 90, 100, 120, 120 } },
        .{ .hz = .{ 450, 800, 2830, 3800, 4950 }, .level_db = .{ 0, -11, -22, -22, -50 }, .width_hz = .{ 70, 80, 100, 130, 135 } },
        .{ .hz = .{ 325, 700, 2700, 3800, 4950 }, .level_db = .{ 0, -16, -35, -40, -60 }, .width_hz = .{ 50, 60, 170, 180, 200 } },
    },
};

inline fn gain_of(db: f64) f64 {
    return @exp(db * LN10_OVER_20);
}

/// The squared gain at `freq` of the analog bell of a formant at `peak`
/// with the bandwidth `width` and the linear gain `gain`.
fn bell_power(freq: f64, peak: f64, width: f64, gain: f64) f64 {
    const u = (freq / peak) * (freq / peak);
    const damp = (width / peak) * (width / peak);
    const gap = (1.0 - u) * (1.0 - u);
    return (gap + gain * gain * damp * u) / (gap + damp * u);
}

/// The level in dB at `freq` of the five bells of `vowel` with these gains.
fn level_at(vowel: *const Vowel, gains_db: *const [NUM_FORMANTS]f64, freq: f64) f64 {
    var total: f64 = 0.0;
    for (0..NUM_FORMANTS) |b| {
        total += 10.0 * @log10(bell_power(freq, vowel.hz[b], vowel.width_hz[b], gain_of(gains_db[b])));
    }
    return total;
}

/// What the level at formant `b` should be at full depth, over the
/// untouched sound: never under it.
fn wanted_db(vowel: *const Vowel, b: usize) f64 {
    return @max(0.0, FLOOR_DB + vowel.level_db[b]);
}

/// The gains in dB for which the level at every formant is what is wanted
/// there, as far as gains of 0 dB and more allow.
fn solve(vowel: Vowel) [NUM_FORMANTS]f64 {
    var gains: [NUM_FORMANTS]f64 = undefined;
    for (0..NUM_FORMANTS) |b| gains[b] = wanted_db(&vowel, b);
    for (0..60) |_| {
        var next = gains;
        for (0..NUM_FORMANTS) |b| {
            next[b] = @max(0.0, gains[b] + 0.7 * (wanted_db(&vowel, b) - level_at(&vowel, &gains, vowel.hz[b])));
        }
        gains = next;
    }
    return gains;
}

/// The gains of the bells at full depth, in dB, for each vowel of each voice.
pub const GAINS_DB: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = blk: {
    @setEvalBranchQuota(20_000_000);
    var out: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = undefined;
    for (VOICES, 0..) |voice, v| {
        for (voice, 0..) |vowel, index| out[v][index] = solve(vowel);
    }
    break :blk out;
};

const LOG_HZ: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = blk: {
    var out: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = undefined;
    for (VOICES, 0..) |voice, v| {
        for (voice, 0..) |vowel, index| {
            for (0..NUM_FORMANTS) |b| out[v][index][b] = @log(vowel.hz[b]);
        }
    }
    break :blk out;
};

const LOG_WIDTH: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = blk: {
    var out: [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64 = undefined;
    for (VOICES, 0..) |voice, v| {
        for (voice, 0..) |vowel, index| {
            for (0..NUM_FORMANTS) |b| out[v][index][b] = @log(vowel.width_hz[b]);
        }
    }
    break :blk out;
};

/// Where the effect is set: a place between the vowels, a place between
/// the voices, how sharp the formants are and how far they stand out.
pub const Setting = struct {
    /// 0 to 1: A at 0, E at 0.25, I at 0.5, O at 0.75, U at 1.
    vowel: f64 = 0.0,
    /// -1 to 1: the bass at -1, the tenor at 0, the countertenor at 1/3,
    /// the alto at 2/3, the soprano at 1.
    voice: f64 = 0.0,
    /// -1 to 1: every formant twice as wide as the table has it at -1,
    /// half as wide at 1.
    sharp: f64 = 0.0,
    /// 0 to 1: the gains of the bells in dB times this.
    depth: f64 = 0.0,
};

/// Where a voice of -1 to 1 lies among the tables: 0 to 4.
fn voice_place(voice: f64) f64 {
    const v = std.math.clamp(voice, -1.0, 1.0);
    const home: f64 = @floatFromInt(HOME_VOICE);
    return if (v < 0.0) home * (1.0 + v) else home + (@as(f64, NUM_VOICES - 1) - home) * v;
}

/// The five formants at a place between the vowels and a depth.
pub const Shape = struct {
    hz: [NUM_FORMANTS]f64,
    width_hz: [NUM_FORMANTS]f64,
    gain_db: [NUM_FORMANTS]f64,
    /// What the whole is turned down by, in dB (zero or less).
    level_db: f64,
};

/// Between two vowels and between two voices the frequencies and the
/// bandwidths move on a logarithmic scale and the gains in dB.
pub fn shape_at(setting: Setting) Shape {
    const place = std.math.clamp(setting.vowel, 0.0, 1.0) * @as(f64, NUM_VOWELS - 1);
    const lower: usize = @intFromFloat(@min(@as(f64, NUM_VOWELS - 2), @floor(place)));
    const way = place - @as(f64, @floatFromInt(lower));
    const among = voice_place(setting.voice);
    const under: usize = @intFromFloat(@min(@as(f64, NUM_VOICES - 2), @floor(among)));
    const up = among - @as(f64, @floatFromInt(under));
    const deep = std.math.clamp(setting.depth, 0.0, 1.0);
    // Half as wide for each step of sharpness: ln 2 on the logarithm.
    const narrower = std.math.clamp(setting.sharp, -1.0, 1.0) * std.math.ln2;
    var shape: Shape = undefined;
    for (0..NUM_FORMANTS) |b| {
        shape.hz[b] = @exp(between(&LOG_HZ, under, up, lower, way, b));
        shape.width_hz[b] = @exp(between(&LOG_WIDTH, under, up, lower, way, b) - narrower);
        shape.gain_db[b] = deep * between(&GAINS_DB, under, up, lower, way, b);
    }
    shape.level_db = -TURN_DOWN * FLOOR_DB * deep;
    return shape;
}

/// A value of formant `b` between four entries of a table: two vowels of
/// two voices.
inline fn between(table: *const [NUM_VOICES][NUM_VOWELS][NUM_FORMANTS]f64, under: usize, up: f64, lower: usize, way: f64, b: usize) f64 {
    const low = table[under][lower][b] + way * (table[under][lower + 1][b] - table[under][lower][b]);
    const high = table[under + 1][lower][b] + way * (table[under + 1][lower + 1][b] - table[under + 1][lower][b]);
    return low + up * (high - low);
}

const V2 = @Vector(2, f64);

/// The filters for a shape: for each formant the two parameters of the
/// state variable filter and the gain of the bell less one, and the factor
/// behind them.
///
/// A bell is  in + (G - 1) k bandpass(in).  The filter runs on  k in:  its
/// bandpass then holds the level of the input, whatever the bandwidth. Run
/// on the input itself and taken times k afterwards (the same filter while
/// nothing moves), it holds 1/k times the level, and a formant that is
/// made wider puts out what it stored while it was narrow: the level
/// swings over by a fifth for a few milliseconds.
const Tuned = struct {
    g: [NUM_FORMANTS]f64,
    k: [NUM_FORMANTS]f64,
    lift: [NUM_FORMANTS]f64,
    level: f64,
};

fn tuned(setting: Setting, sample_rate: f64) Tuned {
    const shape = shape_at(setting);
    var out: Tuned = undefined;
    for (0..NUM_FORMANTS) |b| {
        const half_width = 0.5 * shape.width_hz[b];
        const peak = @min(shape.hz[b], TOP_SHARE * sample_rate - half_width);
        const g = @tan(std.math.pi * peak / sample_rate);
        // The bandwidth of the poles in Hz, not in the warped frequency:
        // both edges mapped, their distance against the middle.
        const k = (@tan(std.math.pi * (peak + half_width) / sample_rate) - @tan(std.math.pi * (peak - half_width) / sample_rate)) / g;
        out.g[b] = g;
        out.k[b] = k;
        out.lift[b] = gain_of(shape.gain_db[b]) - 1.0;
    }
    out.level = gain_of(shape.level_db);
    return out;
}

pub const Formant = struct {
    const Self = @This();

    z1: [NUM_FORMANTS]V2,
    z2: [NUM_FORMANTS]V2,
    /// The filters as they are now, where they are heading in this control
    /// period, and their step a sample.
    now: Tuned,
    aim: Tuned,
    step: Tuned,
    a1: [NUM_FORMANTS]f64,
    a2: [NUM_FORMANTS]f64,
    a3: [NUM_FORMANTS]f64,
    countdown: u32,
    /// True while the filters are on their way.
    moving: bool,
    /// True once the way they are on ends where the controls are set.
    last_leg: bool,
    /// Where the controls are set, and where they are.
    target: Setting,
    vowel: glide_mod.TwoPole(f64),
    voice: glide_mod.TwoPole(f64),
    sharp: glide_mod.TwoPole(f64),
    depth: glide_mod.TwoPole(f64),
    alpha: f64,
    alpha_move: f64,
    sample_rate: f64,

    pub fn init() Self {
        var self: Self = undefined;
        self.target = .{};
        self.vowel = .{};
        self.voice = .{};
        self.sharp = .{};
        self.depth = .{};
        self.wake(48_000.0);
        return self;
    }

    /// `position` 0 to 1 from A over E, I and O to U.
    pub fn set_vowel(self: *Self, position: f32) void {
        self.target.vowel = std.math.clamp(@as(f64, position), 0.0, 1.0);
    }

    /// -1 to 1: bass, tenor at 0, countertenor, alto, soprano.
    pub fn set_voice(self: *Self, voice: f32) void {
        self.target.voice = std.math.clamp(@as(f64, voice), -1.0, 1.0);
    }

    /// -1 to 1: the formants twice as wide as the table has them, as the
    /// table has them at 0, half as wide.
    pub fn set_sharp(self: *Self, sharp: f32) void {
        self.target.sharp = std.math.clamp(@as(f64, sharp), -1.0, 1.0);
    }

    /// 0: the signal itself. 1: the vowel in full.
    pub fn set_depth(self: *Self, depth: f32) void {
        self.target.depth = std.math.clamp(@as(f64, depth), 0.0, 1.0);
    }

    /// Start from rest: empty filters, vowel, voice and sharpness where
    /// they are set, and the depth at 0, from where it glides to where it
    /// is set.
    pub fn wake(self: *Self, sample_rate: f32) void {
        self.sample_rate = sample_rate;
        self.alpha = glide_mod.alpha(f64, @as(f64, CONTROL_PERIOD), SMOOTH_S, self.sample_rate);
        self.alpha_move = glide_mod.alpha(f64, @as(f64, CONTROL_PERIOD), MOVE_S, self.sample_rate);
        self.z1 = [_]V2{@splat(0.0)} ** NUM_FORMANTS;
        self.z2 = [_]V2{@splat(0.0)} ** NUM_FORMANTS;
        var from = self.target;
        from.depth = 0.0;
        self.place(from);
    }

    /// Be at the depth that is set at once: for a sound that is not yet
    /// sounding.
    pub fn arrive(self: *Self) void {
        self.place(self.target);
    }

    /// Every control and every filter at `setting`, with no move under way.
    fn place(self: *Self, setting: Setting) void {
        self.vowel.put(setting.vowel);
        self.voice.put(setting.voice);
        self.sharp.put(setting.sharp);
        self.depth.put(setting.depth);
        self.put(tuned(setting, self.sample_rate));
    }

    /// True once every control is where it is set.
    fn there(self: *const Self) bool {
        return self.vowel.is_at(self.target.vowel) and self.voice.is_at(self.target.voice) and
            self.sharp.is_at(self.target.sharp) and self.depth.is_at(self.target.depth);
    }

    /// True once the depth is 0 and has arrived there: the effect is the
    /// identity and does not have to run.
    pub fn is_idle(self: *const Self) bool {
        return self.target.depth == 0.0 and self.depth.is_at(0.0) and !self.moving;
    }

    fn put(self: *Self, to: Tuned) void {
        self.now = to;
        self.aim = to;
        self.moving = false;
        self.last_leg = true;
        self.countdown = 0;
        for (0..NUM_FORMANTS) |b| self.filter_of(b);
    }

    inline fn filter_of(self: *Self, b: usize) void {
        const g = self.now.g[b];
        const a1 = 1.0 / (1.0 + g * (g + self.now.k[b]));
        self.a1[b] = a1;
        self.a2[b] = g * a1;
        self.a3[b] = g * g * a1;
    }

    /// Once a control period: where the controls are now, and the way of
    /// the filters to there.
    fn retune(self: *Self) void {
        self.countdown = CONTROL_PERIOD;
        if (self.there() and self.last_leg) {
            // The way that ended here was the last: on the values
            // themselves, and at rest until a control is set again.
            if (self.moving) {
                self.now = self.aim;
                self.moving = false;
                for (0..NUM_FORMANTS) |b| self.filter_of(b);
            }
            return;
        }
        const at = Setting{
            .vowel = self.vowel.step(self.target.vowel, self.alpha_move),
            .voice = self.voice.step(self.target.voice, self.alpha_move),
            .sharp = self.sharp.step(self.target.sharp, self.alpha),
            .depth = self.depth.step(self.target.depth, self.alpha),
        };
        self.last_leg = self.there();
        self.aim = tuned(at, self.sample_rate);
        const share = 1.0 / @as(f64, CONTROL_PERIOD);
        for (0..NUM_FORMANTS) |b| {
            self.step.g[b] = (self.aim.g[b] - self.now.g[b]) * share;
            self.step.k[b] = (self.aim.k[b] - self.now.k[b]) * share;
            self.step.lift[b] = (self.aim.lift[b] - self.now.lift[b]) * share;
        }
        self.step.level = (self.aim.level - self.now.level) * share;
        self.moving = true;
    }

    /// Both channels through the five bells, in place.
    pub fn process(self: *Self, left: []f32, right: []f32) void {
        @setFloatMode(.optimized);
        const two: V2 = @splat(2.0);
        for (left, right) |*l, *r| {
            if (self.countdown == 0) self.retune();
            self.countdown -= 1;
            if (self.moving) {
                inline for (0..NUM_FORMANTS) |b| {
                    self.now.g[b] += self.step.g[b];
                    self.now.k[b] += self.step.k[b];
                    self.now.lift[b] += self.step.lift[b];
                    self.filter_of(b);
                }
                self.now.level += self.step.level;
            }
            var signal: V2 = .{ l.*, r.* };
            inline for (0..NUM_FORMANTS) |b| {
                const a1: V2 = @splat(self.a1[b]);
                const a2: V2 = @splat(self.a2[b]);
                const a3: V2 = @splat(self.a3[b]);
                const v3 = @as(V2, @splat(self.now.k[b])) * signal - self.z2[b];
                const v1 = a1 * self.z1[b] + a2 * v3;
                const v2 = self.z2[b] + a2 * self.z1[b] + a3 * v3;
                self.z1[b] = two * v1 - self.z1[b];
                self.z2[b] = two * v2 - self.z2[b];
                signal += @as(V2, @splat(self.now.lift[b])) * v1;
            }
            signal *= @as(V2, @splat(self.now.level));
            l.* = @floatCast(signal[0]);
            r.* = @floatCast(signal[1]);
        }
    }

    /// The gain in dB at `freq` of the filters as they are now.
    pub fn response_db(self: *const Self, freq: f64) f64 {
        var total: f64 = 20.0 * @log10(self.now.level);
        for (0..NUM_FORMANTS) |b| {
            // (1 - s²) + j s k G over (1 - s²) + j s k, s = tan(w/2) / g
            const s = @tan(std.math.pi * freq / self.sample_rate) / self.now.g[b];
            const gap = (1.0 - s * s) * (1.0 - s * s);
            const above = s * self.now.k[b] * (1.0 + self.now.lift[b]);
            const below = s * self.now.k[b];
            total += 10.0 * @log10((gap + above * above) / (gap + below * below));
        }
        return total;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

/// The level in dB of the analog bells of a shape at `freq`.
fn analog_db(shape: *const Shape, freq: f64) f64 {
    var total: f64 = shape.level_db;
    for (0..NUM_FORMANTS) |b| {
        total += 10.0 * @log10(bell_power(freq, shape.hz[b], shape.width_hz[b], gain_of(shape.gain_db[b])));
    }
    return total;
}

fn at_once(setting: Setting, sample_rate: f32) Formant {
    var formant = Formant.init();
    formant.set_vowel(@floatCast(setting.vowel));
    formant.set_voice(@floatCast(setting.voice));
    formant.set_sharp(@floatCast(setting.sharp));
    formant.set_depth(@floatCast(setting.depth));
    formant.wake(sample_rate);
    formant.arrive();
    return formant;
}

/// The voice setting at which table `index` is the voice.
fn voice_of(index: usize) f64 {
    return switch (index) {
        0 => -1.0,
        1 => 0.0,
        2 => 1.0 / 3.0,
        3 => 2.0 / 3.0,
        else => 1.0,
    };
}

/// The level in dB a sine at `freq` leaves the effect with, against the level it went in with.
fn measured_db(formant: *const Formant, freq: f32) f32 {
    var probe = formant.*;
    const count = 48000;
    const turn = 2.0 * std.math.pi * @as(f64, freq) / probe.sample_rate;
    var in_power: f64 = 0.0;
    var out_power: f64 = 0.0;
    var done: usize = 0;
    while (done < count) : (done += 128) {
        var left: [128]f32 = undefined;
        var right: [128]f32 = undefined;
        for (&left, &right, 0..) |*l, *r, n| {
            l.* = @floatCast(0.01 * @sin(turn * @as(f64, @floatFromInt(done + n))));
            r.* = l.*;
        }
        const before = left;
        probe.process(&left, &right);
        if (done >= count / 2) {
            for (before, left) |i, o| {
                in_power += @as(f64, i) * i;
                out_power += @as(f64, o) * o;
            }
        }
    }
    return @floatCast(10.0 * @log10(out_power / in_power));
}

test "at full depth the level at every formant is the level of the table, for every voice" {
    // The gains are solved for it. Where a formant lies on the skirt of a
    // stronger neighbour that is already above its level, its bell is at
    // 0 dB and the level stays what the neighbour makes it.
    var over: f64 = 0.0;
    for (VOICES, 0..) |voice, v| {
        for (voice, 0..) |vowel, index| {
            const shape = shape_at(.{ .vowel = @as(f64, @floatFromInt(index)) / 4.0, .voice = voice_of(v), .depth = 1.0 });
            for (0..NUM_FORMANTS) |b| {
                try std.testing.expectApproxEqAbs(vowel.hz[b], shape.hz[b], 1e-6);
                try std.testing.expectApproxEqAbs(vowel.width_hz[b], shape.width_hz[b], 1e-6);
                // Over the untouched sound: the floor plus the level of the
                // table, and never under the sound itself (a formant further
                // down than the floor is not there).
                const level = analog_db(&shape, vowel.hz[b]) - shape.level_db;
                const wanted = wanted_db(&vowel, b);
                if (GAINS_DB[v][index][b] > 0.0) {
                    try std.testing.expectApproxEqAbs(wanted, level, 0.001);
                } else {
                    try std.testing.expect(level >= wanted);
                    over = @max(over, level - wanted);
                }
            }
        }
    }
    std.debug.print("\n[WP-049] formant: levels at the formants are the table (5 voices, 5 vowels); a formant on a neighbour's skirt is {d:.2} dB over at most\n", .{over});
    try std.testing.expect(over < 3.5);
}

test "the filters that run are the analog vowel, at every sample rate" {
    // With the formants as wide as the table has them or narrower, and
    // with them twice as wide (where a formant of 400 Hz at 4950 Hz is the
    // furthest the bilinear transform is from the bell).
    var worst: f64 = 0.0;
    var worst_soft: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |sample_rate| {
        var place_index: usize = 0;
        while (place_index <= 8) : (place_index += 1) {
            for ([_]f64{ -1.0, -0.4, 0.0, 0.5, 1.0 }) |voice| {
                for ([_]f64{ -1.0, 0.0, 1.0 }) |sharp| {
                    const setting = Setting{ .vowel = @as(f64, @floatFromInt(place_index)) / 8.0, .voice = voice, .sharp = sharp, .depth = if (place_index % 2 == 0) 1.0 else 0.4 };
                    const formant = at_once(setting, sample_rate);
                    const shape = shape_at(setting);
                    var point: usize = 0;
                    while (point <= 300) : (point += 1) {
                        const freq = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / 300.0);
                        const off = @abs(formant.response_db(freq) - analog_db(&shape, freq));
                        if (sharp >= 0.0) worst = @max(worst, off) else worst_soft = @max(worst_soft, off);
                    }
                }
            }
        }
    }
    std.debug.print("\n[WP-049] formant: the filters are off the analog vowel by {d:.4} dB at most, 20 Hz to 20 kHz (44.1, 48, 96 kHz; every voice), {d:.4} dB with the formants twice as wide\n", .{ worst, worst_soft });
    try std.testing.expect(worst < 0.05);
    try std.testing.expect(worst_soft < 0.15);
}

test "voice and sharpness: the tenor in the middle, each formant half or twice as wide" {
    const tenor = shape_at(.{ .vowel = 0.0, .depth = 1.0 });
    const bass = shape_at(.{ .vowel = 0.0, .voice = -1.0, .depth = 1.0 });
    const soprano = shape_at(.{ .vowel = 0.0, .voice = 1.0, .depth = 1.0 });
    const halfway = shape_at(.{ .vowel = 0.0, .voice = -0.5, .depth = 1.0 });
    for (0..NUM_FORMANTS) |b| {
        try std.testing.expectApproxEqAbs(VOICES[1][0].hz[b], tenor.hz[b], 1e-6);
        try std.testing.expectApproxEqAbs(VOICES[0][0].hz[b], bass.hz[b], 1e-6);
        try std.testing.expectApproxEqAbs(VOICES[4][0].hz[b], soprano.hz[b], 1e-6);
        // Half way to the bass: the geometric mean of the two.
        try std.testing.expectApproxEqRel(@sqrt(VOICES[0][0].hz[b] * VOICES[1][0].hz[b]), halfway.hz[b], 1e-9);
    }
    const sharp = shape_at(.{ .vowel = 0.5, .sharp = 1.0, .depth = 1.0 });
    const soft = shape_at(.{ .vowel = 0.5, .sharp = -1.0, .depth = 1.0 });
    const plain = shape_at(.{ .vowel = 0.5, .depth = 1.0 });
    for (0..NUM_FORMANTS) |b| {
        try std.testing.expectApproxEqRel(0.5 * plain.width_hz[b], sharp.width_hz[b], 1e-9);
        try std.testing.expectApproxEqRel(2.0 * plain.width_hz[b], soft.width_hz[b], 1e-9);
        try std.testing.expectEqual(plain.hz[b], sharp.hz[b]);
        try std.testing.expectEqual(plain.gain_db[b], soft.gain_db[b]);
    }
}

test "the gain read off the filters is the gain a sine comes out with" {
    const formant = at_once(.{ .depth = 1.0 }, 48000.0);
    for ([_]f32{ 100.0, 650.0, 800.0, 1080.0, 2650.0, 6000.0 }) |freq| {
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(formant.response_db(freq))), measured_db(&formant, freq), 0.01);
    }
}

test "nothing is taken out of the sound: no frequency under the level of the whole" {
    // Bells in series: each is 1 or more everywhere. So there is no dip
    // between two formants, and bass and treble stay. With the formants as
    // wide as the table has them, none stands further out than the floor.
    var lowest: f64 = 1000.0;
    var highest: f64 = -1000.0;
    var highest_soft: f64 = -1000.0;
    var place_index: usize = 0;
    while (place_index <= 16) : (place_index += 1) {
        for ([_]f64{ -1.0, -0.5, 0.0, 0.3, 0.7, 1.0 }) |voice| {
            for ([_]f64{ -1.0, 0.0, 1.0 }) |sharp| {
                for ([_]f64{ 0.1, 0.5, 1.0 }) |depth| {
                    const formant = at_once(.{ .vowel = @as(f64, @floatFromInt(place_index)) / 16.0, .voice = voice, .sharp = sharp, .depth = depth }, 48000.0);
                    const whole = -TURN_DOWN * FLOOR_DB * depth;
                    var point: usize = 0;
                    while (point <= 400) : (point += 1) {
                        const freq = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / 400.0);
                        const over = formant.response_db(freq) - whole;
                        lowest = @min(lowest, over);
                        if (sharp >= 0.0) highest = @max(highest, over / depth) else highest_soft = @max(highest_soft, over / depth);
                    }
                }
            }
        }
    }
    std.debug.print("\n[WP-049] formant: every frequency between {d:.4} dB and {d:.2} dB times the depth over the level of the whole ({d:.2} dB with the formants twice as wide)\n", .{ lowest, highest, highest_soft });
    try std.testing.expect(lowest >= -1e-9);
    try std.testing.expect(highest <= FLOOR_DB + 2.0);
    try std.testing.expect(highest_soft <= FLOOR_DB + 8.0);
}

test "depth 0 is the signal itself, and the effect is idle" {
    var formant = Formant.init();
    formant.set_vowel(0.37);
    formant.set_depth(0.0);
    formant.wake(48000.0);
    try std.testing.expect(formant.is_idle());
    var rng = std.Random.DefaultPrng.init(5);
    var left: [128]f32 = undefined;
    var right: [128]f32 = undefined;
    for (&left, &right) |*l, *r| {
        l.* = rng.random().float(f32) * 2.0 - 1.0;
        r.* = rng.random().float(f32) * 2.0 - 1.0;
    }
    const before_l = left;
    const before_r = right;
    formant.process(&left, &right);
    try std.testing.expectEqualSlices(f32, &before_l, &left);
    try std.testing.expectEqualSlices(f32, &before_r, &right);
}

test "every control set under a tone glides there: no step, and back at depth 0 the effect leaves" {
    // A sine on the first formant of A, where the effect does most. A step
    // in a control would be a bend from one sample to the next, many times
    // the sharpest bend of the tone itself (a gain taken over at once was
    // 52 times that in the EQ). While the depth moves, the bells beside the
    // tone turn its phase a little, and the tone is a shade higher or lower
    // for those milliseconds: a few hundredths on the bend. Vowel and voice
    // move the formants slowly enough that nothing rings (with 4 ms a
    // formant swept onto the tone rang on it, an eighth over).
    var formant = Formant.init();
    formant.set_vowel(0.0);
    formant.set_depth(1.0);
    formant.wake(48000.0);
    const turn = 2.0 * std.math.pi * 650.0 / 48000.0;
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    // depth, vowel, voice, sharpness
    var moving = [_]f32{0.0} ** 4;
    for (0..800) |block| {
        if (block == 100) formant.set_depth(0.2);
        if (block == 135) formant.set_depth(1.0);
        if (block == 170) formant.set_vowel(1.0);
        if (block == 270) formant.set_vowel(0.0);
        if (block == 370) formant.set_voice(1.0);
        if (block == 470) formant.set_voice(0.0);
        if (block == 570) formant.set_sharp(1.0);
        if (block == 600) formant.set_sharp(0.0);
        if (block == 630) formant.set_depth(0.0);
        var left: [128]f32 = undefined;
        var right: [128]f32 = undefined;
        for (&left, &right, 0..) |*l, *r, n| {
            l.* = 0.02 * @sin(turn * @as(f32, @floatFromInt(block * 128 + n)));
            r.* = l.*;
        }
        formant.process(&left, &right);
        const phase: usize = if (block < 170 or block >= 630) 0 else if (block < 370) 1 else if (block < 570) 2 else 3;
        for (left) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            if (block >= 60 and block < 100) steady = @max(steady, bend);
            if (block >= 100) moving[phase] = @max(moving[phase], bend);
        }
    }
    std.debug.print("\n[WP-049] formant under a 650 Hz sine: sharpest bend {d:.6} with the depth moving, {d:.6} the vowel, {d:.6} the voice, {d:.6} the sharpness; {d:.6} steady at full depth\n", .{ moving[0], moving[1], moving[2], moving[3], steady });
    try std.testing.expect(steady > 0.0);
    try std.testing.expect(moving[0] <= steady * 1.1);
    for (moving[1..]) |bend| try std.testing.expect(bend <= steady * 1.02);
    try std.testing.expect(formant.is_idle());
}

test "between two vowels every formant lies between theirs" {
    for (VOICES, 0..) |voice, v| {
        for (0..NUM_VOWELS - 1) |index| {
            const from: f64 = @as(f64, @floatFromInt(index)) / 4.0;
            var part: usize = 1;
            while (part < 8) : (part += 1) {
                const shape = shape_at(.{ .vowel = from + 0.25 * @as(f64, @floatFromInt(part)) / 8.0, .voice = voice_of(v), .depth = 1.0 });
                for (0..NUM_FORMANTS) |b| {
                    const low = @min(voice[index].hz[b], voice[index + 1].hz[b]);
                    const high = @max(voice[index].hz[b], voice[index + 1].hz[b]);
                    try std.testing.expect(shape.hz[b] >= low - 1e-6 and shape.hz[b] <= high + 1e-6);
                }
            }
        }
    }
}

test "the channels do not reach each other, and controls thrown about under noise leave a filter that holds" {
    var formant = Formant.init();
    formant.wake(44100.0);
    var rng = std.Random.DefaultPrng.init(9);
    var loudest: f32 = 0.0;
    for (0..2000) |block| {
        if (block % 3 == 0) {
            formant.set_vowel(rng.random().float(f32));
            formant.set_voice(rng.random().float(f32) * 2.0 - 1.0);
            formant.set_sharp(rng.random().float(f32) * 2.0 - 1.0);
            formant.set_depth(rng.random().float(f32));
        }
        var left: [64]f32 = undefined;
        var right = [_]f32{0.0} ** 64;
        for (&left) |*l| l.* = rng.random().float(f32) * 2.0 - 1.0;
        formant.process(&left, &right);
        for (left) |value| {
            try std.testing.expect(std.math.isFinite(value));
            loudest = @max(loudest, @abs(value));
        }
        for (right) |value| try std.testing.expectEqual(@as(f32, 0.0), value);
    }
    // No more than the strongest formants stand over the input (24 dB and
    // a few more where wide ones lie on each other).
    try std.testing.expect(loudest < 64.0);
}

fn bench(comptime name: []const u8, comptime keep_moving: bool, budget_fast_ns: u64) !void {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var formant = at_once(.{ .vowel = 0.3, .depth = 1.0 }, 48000.0);
    var left: [128]f32 = undefined;
    var right: [128]f32 = undefined;
    for (&left, &right, 0..) |*l, *r, n| {
        l.* = @sin(2.0 * std.math.pi * 220.0 / 48000.0 * @as(f32, @floatFromInt(n)));
        r.* = l.*;
    }
    const iterations: u64 = if (strict) 100_000 else 300;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |round| {
        if (keep_moving) formant.set_vowel(if (round % 2 == 0) 1.0 else 0.0);
        var l = left;
        var r = right;
        formant.process(&l, &r);
        std.mem.doNotOptimizeAway(&l);
        std.mem.doNotOptimizeAway(&r);
    }
    const ns_per_block = timer.read() / iterations;
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 1_500_000,
        .ReleaseSafe => 300_000,
        .ReleaseFast, .ReleaseSmall => budget_fast_ns,
    };
    std.debug.print("\n[WP-049] formant {s}: {}ns/block (budget: {}ns, mode={s})\n", .{ name, ns_per_block, budget_ns, @tagName(builtin.mode) });
    try std.testing.expect(ns_per_block < budget_ns);
}

// Budgets: twice what the appliance needs (one core, three runs: 949 to
// 1239 ns at rest, 3850 to 5068 ns with the vowel on its way). Both
// channels through five bells; while a control moves, the five formants
// are worked out anew every 16 samples and the filters every sample.
test "benchmark: formant at rest on a vowel, 128 samples stereo" {
    try bench("at rest on a vowel", false, 2_500);
}

test "benchmark: formant with the vowel on its way, 128 samples stereo" {
    try bench("with the vowel on its way", true, 10_000);
}
