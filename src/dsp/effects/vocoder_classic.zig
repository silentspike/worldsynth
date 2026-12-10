const std = @import("std");

// ── Classic vocoder: a filter bank (WP-451) ──────────────────────────────
// The modulator (a voice, an input) is split into bands; the level each
// band has is put on the same band of the carrier (the synth). The design
// stands on a numerical model (numbers
// against a voice whose envelope is known):
//   - bands on the ERB scale from 80 Hz to 12 kHz, 8 to 40 of them, 20 by
//     default: the shape of a vowel 4.1 / 5.2 dB from the truth at 110 /
//     220 Hz (log spacing as good at 20, worse above; more bands let the
//     voice's pitch through: 40 bands 7.9 dB at 220 Hz);
//   - each band a Butterworth band-pass of the 4th order (8 poles), four
//     sections with the zeros [1, 0, -1] and one gain: the bands add up flat
//     (+0.2 to +3 dB); four poles, or a cascade of equal biquads, left
//     notches of 6 to 13 dB between them;
//   - each band's level corrected by the root of its noise gain;
//   - an RMS follower of 10 ms (ripple at most 2.7 dB at 110 Hz, a vowel
//     followed in 18 to 24 ms up and 44 to 48 down);
//   - the carrier's bands brought to one level (flatten, a share 0 to 1),
//     against the power mean of its bands and a floor 50 dB under it: the
//     level of a saw chord 1.3 to 1.9 dB from the voice's, against 13 to
//     17 dB without;
//   - the formants shifted by reading the modulator's band at the
//     frequency of the carrier's divided by the shift, between bands in dB;
//   - hiss: where the modulator's bands above 4 kHz stand above those under
//     1 kHz (vowels below -50 dB, /s/ +78, /f/ +15), noise high-passed at
//     3 kHz goes into the carrier 10 dB under its level.
// The gains of the bands are worked out every CONTROL samples and ramped.

pub const MAX_BANDS: usize = 40;
pub const MIN_BANDS: usize = 8;
pub const DEFAULT_BANDS: usize = 20;
const SECTIONS: usize = 4;
pub const LOW_HZ: f64 = 80.0;
pub const HIGH_HZ: f64 = 12_000.0;
/// The floor of a carrier's band when it is flattened, under the mean.
const FLOOR_DB: f32 = 50.0;
/// The floor in absolute terms: under it a band is silence.
const ABS_FLOOR: f32 = 1e-9;
/// How often the gains are worked out (samples).
pub const CONTROL: usize = 16;
/// The gains, worked out every CONTROL samples and ramped, pass two one-pole
/// low-passes at this corner: the ramp's corners mirror the follower's
/// ripple around 3 kHz, and a deep vowel (/u/) lost its valley above 1 kHz
/// to them (0.8 dB of the shape at 110 Hz in the model; per sample 3.93,
/// ramped 4.73, ramped and smoothed 3.93).
const GAIN_SMOOTH_HZ: f64 = 1500.0;
/// A note's onset from rest: the followers have not heard it yet, and the
/// flattening they give is no measure of the note. 4 ms into a C2 saw from
/// rest the bands above 5 kHz stood 20 dB under their share (the onset's
/// low bump filled the low bands first) and were raised by 31.7 dB where
/// the held note asks 17.4; the saw's edges came at once. The first period
/// stood -27 to +6.9 dB from the note, by where the onset fell in the saw's
/// period. Unflattened the output is the carrier times the modulator, with
/// no lagging level to divide by. So the flattening fades in over
/// SETTLE_RESPONSES follower times after the carrier sounds again, in dB,
/// from where it starts: the last note's flattening (averaged over
/// HELD_MS, as the bands' levels ripple at the period of a low note: 5 dB
/// above 5 kHz at C2), or none after reset. Sounding again: the carrier
/// rises from silence or from 3 dB under its recent peak.
const SETTLE_RESPONSES: f32 = 3.0;
const HELD_MS: f32 = 30.0;
const NEAR_PEAK: f32 = 0.70794578; // -3 dB
/// Whether the carrier sounds is read no quicker than this: followers of a
/// few ms go up and down with a low note's own period by more than 3 dB,
/// every period was an onset, and the flattening never came in (4 dB at
/// 110 Hz with a response of 1 ms).
const ONSET_MS: f32 = 10.0;
const PEAK_FALL_DB_PER_MS: f32 = 0.1;
const SILENT_REF: f32 = 1e-5;
/// How far the fade's level may be brought to the flattened one.
const FADE_LIMIT_DB: f32 = 12.0;
/// The noise for hiss: high-passed at this, 10 dB under the carrier.
const HISS_HZ: f64 = 3000.0;
const HISS_DB: f32 = -10.0;
/// Where its noise starts, at each reset: two takes after one are the same.
const NOISE_START: u32 = 0x9e3779b9;
/// The modulator's nominal level: -18 dBFS RMS, the alignment level of
/// EBU R68 (0 dBu). A modulator at it gives the carrier's level back; the
/// output is the carrier times the modulator against it, so the carrier's
/// own envelope (a note's attack and release) stays in the sound.
pub const MOD_REF: f32 = 0.12589254;

fn erb_number(hz: f64) f64 {
    return 21.4 * std.math.log10(1.0 + 0.00437 * hz);
}

fn erb_hz(e: f64) f64 {
    return (std.math.pow(f64, 10.0, e / 21.4) - 1.0) / 0.00437;
}

/// How long a bank of `bands` from rest needs until it sounds at its level.
/// Its narrowest band is the lowest; the envelope of a Butterworth band of
/// four poles a side steps like their low-pass at half the width, and stays
/// within 0.1 dB from 10.3 radians of it on, 3.29 over the width. After it
/// three responses of the followers. (A fixed 30 ms for 40 bands, whose
/// lowest is 30 Hz wide, left a hole of 4.3 dB under a voice on one note;
/// 0.5 dB, at 2.14 over the width, one of 2.8 dB where slow followers took
/// over: they hold what is missing for as long as they are slow.)
pub fn settled_s(bands: usize, response_ms: f32, rate: f32) f32 {
    const e0 = erb_number(LOW_HZ);
    const e1 = erb_number(@min(HIGH_HZ, 0.45 * @as(f64, rate)));
    const n: f64 = @floatFromInt(std.math.clamp(bands, MIN_BANDS, MAX_BANDS));
    const width = erb_hz(e0 + (e1 - e0) / n) - LOW_HZ;
    return @floatCast(3.29 / width + 0.003 * @as(f64, response_ms));
}

const C = std.math.Complex(f64);

/// One band: four sections (b = [g, 0, -g] for the first, [1, 0, -1] for
/// the others; a = [1, a1, a2]).
pub const Band = struct {
    gain: f32 = 0.0,
    a1: [SECTIONS]f32 = .{0.0} ** SECTIONS,
    a2: [SECTIONS]f32 = .{0.0} ** SECTIONS,
    /// The root of the band's noise gain: what its level is divided by.
    noise_root: f32 = 1.0,
    centre_hz: f64 = 0.0,

    /// The 4th-order Butterworth band-pass from `lo` to `hi` (Hz), its four
    /// pairs of poles from the low-pass prototype through the band-pass
    /// transform (prewarped edges) and the bilinear transform; unity gain
    /// at the geometric middle.
    pub fn design(lo: f64, hi: f64, rate: f64) Band {
        var band = Band{};
        const t2 = 2.0 * rate;
        const wl = t2 * @tan(std.math.pi * lo / rate);
        const wh = t2 * @tan(std.math.pi * hi / rate);
        const w0 = @sqrt(wl * wh);
        const bw = wh - wl;
        var poles: [2 * SECTIONS]C = undefined;
        var count: usize = 0;
        // The prototype's poles in the upper half plane, mirrored below by
        // the conjugates the sections carry.
        for (0..SECTIONS) |k| {
            const angle = std.math.pi * (2.0 * @as(f64, @floatFromInt(k)) + 1.0 + 4.0) / 8.0;
            const p = C.init(@cos(angle), @sin(angle));
            // s^2 - p bw s + w0^2 = 0
            const pb = p.mul(C.init(bw, 0.0));
            const disc = pb.mul(pb).sub(C.init(4.0 * w0 * w0, 0.0));
            const root = std.math.complex.sqrt(disc);
            for ([_]C{ pb.add(root), pb.sub(root) }) |two_s| {
                const s = two_s.mul(C.init(0.5, 0.0));
                if (s.im >= 0.0) {
                    poles[count] = s;
                    count += 1;
                }
            }
        }
        // Each upper pole with its conjugate: one section.
        var at_middle = C.init(1.0, 0.0);
        const omega = 2.0 * std.math.atan(w0 / t2);
        const z_mid = C.init(@cos(omega), @sin(omega));
        for (poles[0..SECTIONS], 0..) |s, i| {
            const z = C.init(t2, 0.0).add(s).div(C.init(t2, 0.0).sub(s));
            const a1 = -2.0 * z.re;
            const a2 = z.re * z.re + z.im * z.im;
            band.a1[i] = @floatCast(a1);
            band.a2[i] = @floatCast(a2);
            // |(1 - z^-2) / (1 + a1 z^-1 + a2 z^-2)| at the middle.
            const zi = C.init(1.0, 0.0).div(z_mid);
            const zi2 = zi.mul(zi);
            const num = C.init(1.0, 0.0).sub(zi2);
            const den = C.init(1.0, 0.0).add(zi.mul(C.init(a1, 0.0))).add(zi2.mul(C.init(a2, 0.0)));
            at_middle = at_middle.mul(num.div(den));
        }
        band.gain = @floatCast(1.0 / at_middle.magnitude());
        band.centre_hz = @sqrt(lo * hi);
        band.noise_root = @floatCast(@sqrt(noise_gain_of(lo, hi, rate)));
        return band;
    }

    /// The mean of |H|^2 over the whole band of frequencies (white noise in,
    /// power out) in closed form: the noise bandwidth of the 4th-order
    /// Butterworth prototype, (pi/8) / sin(pi/8) of its bandwidth, which the
    /// prewarped edges keep at hi - lo. (Integrated on 4096 points it took
    /// milliseconds for 40 bands, on the audio thread when the count is
    /// turned; the test holds the two together.)
    pub fn noise_gain_of(lo: f64, hi: f64, rate: f64) f64 {
        const enb = (std.math.pi / 8.0) / @sin(std.math.pi / 8.0);
        return 2.0 * enb * (hi - lo) / rate;
    }

    /// The same, integrated numerically on 4096 points (for the test).
    fn noise_gain(self: *const Band) f64 {
        const points = 4096;
        var sum: f64 = 0.0;
        for (0..points) |n| {
            const omega = std.math.pi * (@as(f64, @floatFromInt(n)) + 0.5) / points;
            const zi = C.init(@cos(omega), -@sin(omega));
            const zi2 = zi.mul(zi);
            var h = C.init(self.gain, 0.0);
            for (0..SECTIONS) |i| {
                const num = C.init(1.0, 0.0).sub(zi2);
                const den = C.init(1.0, 0.0).add(zi.mul(C.init(self.a1[i], 0.0))).add(zi2.mul(C.init(self.a2[i], 0.0)));
                h = h.mul(num.div(den));
            }
            sum += h.re * h.re + h.im * h.im;
        }
        return sum / points;
    }
};

/// The state of one band on one signal: two values per section
/// (transposed direct form II).
const BandState = struct {
    z1: [SECTIONS]f32 = .{0.0} ** SECTIONS,
    z2: [SECTIONS]f32 = .{0.0} ** SECTIONS,

    inline fn tick(self: *BandState, band: *const Band, x: f32) f32 {
        var v = x * band.gain;
        inline for (0..SECTIONS) |s| {
            // b = [1, 0, -1]
            const y = v + self.z1[s];
            self.z1[s] = -band.a1[s] * y + self.z2[s];
            self.z2[s] = -v - band.a2[s] * y;
            v = y;
        }
        return v;
    }
};

pub const Settings = struct {
    bands: usize = DEFAULT_BANDS,
    /// The shift of the formants in semitones.
    formant: f32 = 0.0,
    /// The follower's time (ms).
    response_ms: f32 = 10.0,
    /// How much hiss the modulator's sibilants bring (0 to 1).
    sibilance: f32 = 0.5,
    /// How far the carrier's bands are brought to one level (0 to 1).
    flatten: f32 = 1.0,
};

pub const ClassicVocoder = struct {
    const Self = @This();

    rate: f32 = 44100.0,
    count: usize = 0,
    bands: [MAX_BANDS]Band = [_]Band{.{}} ** MAX_BANDS,
    /// Where each band of the carrier reads the modulator (fraction of a band).
    reads: [MAX_BANDS]f32 = .{0.0} ** MAX_BANDS,
    noise_gain_sum: f32 = 1.0,
    /// sqrt(noise_gain_sum) / MOD_REF (see control).
    level_scale: f32 = 1.0 / MOD_REF,
    hi_from: usize = 0,
    lo_to: usize = 0,
    follow: f32 = 0.0,
    settings: Settings = .{},

    mod_state: [MAX_BANDS]BandState = [_]BandState{.{}} ** MAX_BANDS,
    car_state: [2][MAX_BANDS]BandState = [_][MAX_BANDS]BandState{[_]BandState{.{}} ** MAX_BANDS} ** 2,
    mod_power: [MAX_BANDS]f32 = .{0.0} ** MAX_BANDS,
    car_power: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    /// The gains of the carrier's bands now and where they ramp to.
    gain_now: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    gain_step: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    /// The ramped gains through the two low-passes (GAIN_SMOOTH_HZ).
    gain_lp1: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    gain_lp2: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    gain_smooth: f32 = 0.0,
    /// The flattening a note's onset starts from (natural log, see
    /// SETTLE_RESPONSES), whether it is known since reset, the carrier's
    /// recent peak and how long the carrier has sounded (samples).
    held_log: [2][MAX_BANDS]f32 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2,
    held_known: [2]bool = .{ false, false },
    /// Whether a flattening was held when the carrier began to sound
    /// (decided once an onset: it becomes known along the first note).
    onset_held: [2]bool = .{ false, false },
    ref_peak: [2]f32 = .{ 0.0, 0.0 },
    sounding: [2]f32 = .{ 0.0, 0.0 },
    settle: f32 = 1.0,
    /// The carrier's power as an onset is read from it (ONSET_MS).
    heard_power: [2]f32 = .{ 0.0, 0.0 },
    onset_coef: f32 = 1.0,
    peak_fall: f32 = 1.0,
    held_coef: f32 = 1.0,
    hiss_now: f32 = 0.0,
    hiss_step: f32 = 0.0,
    phase: usize = 0,
    /// The hiss's noise and its high-pass (two sections).
    noise_seed: u32 = NOISE_START,
    hiss_hp: [2][2]f32 = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } },
    hiss_b: [2][3]f32 = undefined,
    hiss_a: [2][2]f32 = undefined,

    pub fn init(rate: f32) Self {
        var self = Self{ .rate = rate };
        self.gain_smooth = @floatCast(1.0 - @exp(-2.0 * std.math.pi * GAIN_SMOOTH_HZ / @as(f64, rate)));
        self.configure(.{});
        return self;
    }

    /// New settings: the bank is designed again when its count changes, in
    /// closed form (on the audio thread, once per change).
    pub fn configure(self: *Self, settings: Settings) void {
        const n = std.math.clamp(settings.bands, MIN_BANDS, MAX_BANDS);
        const rate: f64 = self.rate;
        if (n != self.count) {
            const e0 = erb_number(LOW_HZ);
            const e1 = erb_number(@min(HIGH_HZ, 0.45 * rate));
            var gsum: f64 = 0.0;
            self.hi_from = n;
            self.lo_to = 0;
            for (0..n) |i| {
                const lo = erb_hz(e0 + (e1 - e0) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
                const hi = erb_hz(e0 + (e1 - e0) * @as(f64, @floatFromInt(i + 1)) / @as(f64, @floatFromInt(n)));
                self.bands[i] = Band.design(lo, hi, rate);
                const g = self.bands[i].noise_root;
                gsum += @as(f64, g) * g;
                if (self.bands[i].centre_hz < 1000.0) self.lo_to = i + 1;
                if (self.bands[i].centre_hz >= 4000.0 and self.hi_from == n) self.hi_from = i;
            }
            self.noise_gain_sum = @floatCast(gsum);
            self.level_scale = @sqrt(self.noise_gain_sum) / MOD_REF;
            self.count = n;
            self.reset();
        }
        const response = @max(0.5, settings.response_ms);
        self.follow = @exp(-1.0 / (response * 0.001 * self.rate));
        const control_ms = @as(f32, CONTROL) * 1000.0 / self.rate;
        // How long it has sounded counts in the followers' times: with slower
        // ones from here on it is no less settled than it was.
        const settle = SETTLE_RESPONSES * response * 0.001 * self.rate;
        if (self.settle > 0.0) for (&self.sounding) |*sounding| {
            sounding.* *= settle / self.settle;
        };
        self.settle = settle;
        self.onset_coef = if (response >= ONSET_MS) 1.0 else 1.0 - @exp(-control_ms / ONSET_MS);
        self.peak_fall = std.math.pow(f32, 10.0, -PEAK_FALL_DB_PER_MS * control_ms / 20.0);
        self.held_coef = 1.0 - @exp(-control_ms / HELD_MS);
        // The carrier's band i reads the modulator at its frequency / 2^(s/12).
        const ratio = std.math.exp2(@as(f64, settings.formant) / 12.0);
        const e0 = erb_number(LOW_HZ);
        const e1 = erb_number(@min(HIGH_HZ, 0.45 * rate));
        for (0..n) |i| {
            const at = erb_number(self.bands[i].centre_hz / ratio);
            self.reads[i] = @floatCast((at - e0) / (e1 - e0) * @as(f64, @floatFromInt(n)) - 0.5);
        }
        self.design_hiss();
        self.settings = settings;
        self.settings.bands = n;
    }

    fn design_hiss(self: *Self) void {
        // Two second-order Butterworth high-passes (Q 0.541, 1.307): 4 poles.
        const w = @tan(std.math.pi * HISS_HZ / @as(f64, self.rate));
        for ([_]f64{ 0.5411961, 1.3065630 }, 0..) |q, s| {
            const norm = 1.0 / (1.0 + w / q + w * w);
            self.hiss_b[s] = .{ @floatCast(norm), @floatCast(-2.0 * norm), @floatCast(norm) };
            self.hiss_a[s] = .{ @floatCast(2.0 * (w * w - 1.0) * norm), @floatCast((1.0 - w / q + w * w) * norm) };
        }
    }

    pub fn reset(self: *Self) void {
        self.mod_state = [_]BandState{.{}} ** MAX_BANDS;
        self.car_state = [_][MAX_BANDS]BandState{[_]BandState{.{}} ** MAX_BANDS} ** 2;
        self.mod_power = .{0.0} ** MAX_BANDS;
        self.car_power = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.gain_now = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.gain_step = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.gain_lp1 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.gain_lp2 = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.held_log = [_][MAX_BANDS]f32{.{0.0} ** MAX_BANDS} ** 2;
        self.held_known = .{ false, false };
        self.onset_held = .{ false, false };
        self.ref_peak = .{ 0.0, 0.0 };
        self.heard_power = .{ 0.0, 0.0 };
        self.sounding = .{ 0.0, 0.0 };
        self.hiss_now = 0.0;
        self.hiss_step = 0.0;
        self.hiss_hp = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } };
        self.noise_seed = NOISE_START;
        self.phase = 0;
    }

    inline fn white(self: *Self) f32 {
        // xorshift32, uniform in (-1, 1) at a variance of 1/3: scaled to 1.
        var x = self.noise_seed;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.noise_seed = x;
        const u = @as(f32, @floatFromInt(x)) * (1.0 / 4294967296.0) * 2.0 - 1.0;
        return u * 1.7320508;
    }

    inline fn hiss_sample(self: *Self) f32 {
        var v = self.white();
        inline for (0..2) |s| {
            const y = self.hiss_b[s][0] * v + self.hiss_hp[s][0];
            self.hiss_hp[s][0] = self.hiss_b[s][1] * v - self.hiss_a[s][0] * y + self.hiss_hp[s][1];
            self.hiss_hp[s][1] = self.hiss_b[s][2] * v - self.hiss_a[s][1] * y;
            v = y;
        }
        return v;
    }

    /// The gains of the carrier's bands for the next CONTROL samples.
    fn control(self: *Self) void {
        const n = self.count;
        // The modulator's bands, their level corrected by the band's width.
        var level: [MAX_BANDS]f32 = undefined;
        for (0..n) |i| level[i] = @sqrt(self.mod_power[i]) / self.bands[i].noise_root;
        // Hiss: the bands above 4 kHz against those under 1 kHz.
        var hi: f32 = 1e-30;
        var lo: f32 = 1e-30;
        for (self.mod_power[self.hi_from..n]) |p| hi += p;
        for (self.mod_power[0..self.lo_to]) |p| lo += p;
        const ratio_db = 10.0 * std.math.log10(hi / lo);
        const open = std.math.clamp((ratio_db + 30.0) / 20.0, 0.0, 1.0) * self.settings.sibilance;
        self.hiss_step = (open - self.hiss_now) / @as(f32, CONTROL);
        const share = self.settings.flatten;
        // The modulator at the place each band reads, between bands in dB.
        var from_mod: [MAX_BANDS]f32 = undefined;
        for (0..n) |i| {
            const at = std.math.clamp(self.reads[i], 0.0, @as(f32, @floatFromInt(n - 1)));
            const j: usize = @intFromFloat(@floor(at));
            const w = at - @as(f32, @floatFromInt(j));
            const m = if (j + 1 < n and w > 0.0)
                @exp((1.0 - w) * @log(level[j] + 1e-30) + w * @log(level[j + 1] + 1e-30))
            else
                level[j];
            const inside = self.reads[i] >= -0.5 and self.reads[i] <= @as(f32, @floatFromInt(n)) - 0.5;
            from_mod[i] = if (inside) m else 0.0;
        }
        for (0..2) |ch| {
            var sum: f32 = 0.0;
            for (self.car_power[ch][0..n]) |p| sum += p;
            const ref = @sqrt(sum / self.noise_gain_sum);
            const floor = @max(ref * comptime std.math.pow(f32, 10.0, -FLOOR_DB / 20.0), ABS_FLOOR);
            // The power, as the followers' own.
            self.heard_power[ch] += self.onset_coef * (ref * ref - self.heard_power[ch]);
            const heard_ref = if (self.onset_coef == 1.0) ref else @sqrt(self.heard_power[ch]);
            self.ref_peak[ch] = @max(heard_ref, self.ref_peak[ch] * self.peak_fall);
            const resting = heard_ref < SILENT_REF or heard_ref < NEAR_PEAK * self.ref_peak[ch];
            if (resting) self.onset_held[ch] = self.held_known[ch];
            self.sounding[ch] = if (resting) 0.0 else self.sounding[ch] + @as(f32, CONTROL);
            // How far the measured flattening counts (0 at an onset, 1 settled).
            // With the last note's flattening held, the followers are not
            // asked until they have heard the note for `settle`: at 1/8 of
            // a C2 period into it (a pause of 400 ms) their measure, still
            // 20 dB short above 5 kHz, let the first period out 5.2 dB over
            // the note at a weight of a few percent. Without one (after a
            // reset) nothing better is known: the fade starts at once.
            const heard = if (self.onset_held[ch]) self.sounding[ch] - self.settle else self.sounding[ch];
            const weight = std.math.clamp(heard / self.settle, 0.0, 1.0);
            const learn = weight >= 1.0;
            const first = learn and !self.held_known[ch];
            if (learn) self.held_known[ch] = true;
            // The flattening of each band: settled as measured; resting where
            // the last note left it (none after a reset); between the two
            // along the fade, in dB.
            var flats: [MAX_BANDS]f32 = .{1.0} ** MAX_BANDS;
            if (share > 0.0) {
                for (0..n) |i| {
                    const band_level = @max(@sqrt(self.car_power[ch][i]) / self.bands[i].noise_root, floor);
                    const measured = share * @log(ref / band_level);
                    if (learn) {
                        const h = &self.held_log[ch][i];
                        h.* = if (first) measured else h.* + self.held_coef * (measured - h.*);
                    }
                    // Resting: weight 0, ref possibly 0 and its log -inf.
                    flats[i] = if (learn) @exp(measured) else if (weight <= 0.0) @exp(self.held_log[ch][i]) else @exp((1.0 - weight) * self.held_log[ch][i] + weight * measured);
                }
                // Along the fade the bands together at a power between where
                // the fade starts and the flattened bands', in dB. A band
                // gives its carrier's power times its flattening squared
                // and the modulator's level squared (noise_root squared:
                // its gain for white noise). In dB between gains 17 dB
                // apart (a saw's highs, raised), the sum fell by up to 4 dB
                // midway (the mean of logs is under the log of the mean).
                // After a reset the fade starts at the flattened bands'
                // power: unflattened, a saw at C2 under noise came 10 dB
                // under. The sums are of the same followers, so one does not
                // run ahead of the other (each band's own measure did at an
                // onset, by 14 dB at 5 kHz). Settled the factor is 1.
                if (!learn and weight > 0.0) {
                    var p_start: f32 = 0.0;
                    var p_flat: f32 = 0.0;
                    var have: f32 = 0.0;
                    for (0..n) |i| {
                        const g = self.bands[i].noise_root * self.bands[i].noise_root;
                        const band_level = @max(@sqrt(self.car_power[ch][i]) / self.bands[i].noise_root, floor);
                        const mm = from_mod[i] * from_mod[i] * g * band_level * band_level;
                        const flat_measured = ref / band_level;
                        p_flat += mm * std.math.pow(f32, flat_measured, 2.0 * share);
                        p_start += mm * @exp(2.0 * self.held_log[ch][i]);
                        have += mm * flats[i] * flats[i];
                    }
                    if (!self.held_known[ch]) p_start = p_flat;
                    if (p_start > 0.0 and p_flat > 0.0 and have > 0.0) {
                        const want = @exp((1.0 - weight) * @log(p_start) + weight * @log(p_flat));
                        const lim = comptime std.math.pow(f32, 10.0, FADE_LIMIT_DB / 20.0);
                        const c = std.math.clamp(@sqrt(want / have), 1.0 / lim, lim);
                        for (flats[0..n]) |*f| f.* *= c;
                    }
                }
            }
            for (0..n) |i| {
                const flat = flats[i];
                // The output is the carrier's power in the bank times the
                // modulator's, over MOD_REF: ref is the carrier's level per
                // white-equivalent band (its power over noise_gain_sum), so
                // its square root brings the sum of the bands back to the
                // carrier's own (it stood 3 to 4 dB over it for a sound under
                // 5 kHz, as good as all of a synth's or a voice's).
                const target = from_mod[i] * flat * self.level_scale;
                self.gain_step[ch][i] = (target - self.gain_now[ch][i]) / @as(f32, CONTROL);
            }
        }
    }

    /// One block: `left` and `right` are the carrier and become the
    /// vocoded sound; `modulator` is mono. `wet` in place of the dry.
    pub fn process(self: *Self, left: []f32, right: []f32, modulator: []const f32) void {
        const n = self.count;
        const a = self.follow;
        const hiss_level = std.math.pow(f32, 10.0, HISS_DB / 20.0);
        for (left, right, modulator) |*l, *r, m| {
            if (self.phase == 0) self.control();
            self.phase = (self.phase + 1) % CONTROL;
            for (0..n) |i| {
                const b = self.mod_state[i].tick(&self.bands[i], m);
                self.mod_power[i] = a * self.mod_power[i] + (1.0 - a) * b * b;
            }
            self.hiss_now += self.hiss_step;
            const noise = self.hiss_sample();
            const io = [2]*f32{ l, r };
            inline for (0..2) |ch| {
                const x = io[ch].*;
                // The hiss 10 dB under the carrier's level (its power mean).
                var sum: f32 = 0.0;
                for (self.car_power[ch][0..n]) |p| sum += p;
                const car = x + self.hiss_now * hiss_level * @sqrt(sum / self.noise_gain_sum) * noise;
                var y: f32 = 0.0;
                for (0..n) |i| {
                    const cb = self.car_state[ch][i].tick(&self.bands[i], car);
                    self.car_power[ch][i] = a * self.car_power[ch][i] + (1.0 - a) * cb * cb;
                    self.gain_now[ch][i] += self.gain_step[ch][i];
                    self.gain_lp1[ch][i] += self.gain_smooth * (self.gain_now[ch][i] - self.gain_lp1[ch][i]);
                    self.gain_lp2[ch][i] += self.gain_smooth * (self.gain_lp1[ch][i] - self.gain_lp2[ch][i]);
                    y += cb * self.gain_lp2[ch][i];
                }
                io[ch].* = y;
            }
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn sine_level(x: []const f32, hz: f64, rate: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    for (x, 0..) |v, n| {
        const ph = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(n)) / rate;
        re += v * @cos(ph);
        im -= v * @sin(ph);
    }
    return 2.0 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(x.len));
}

test "vocoder classic: the closed form of a band's noise gain is the integrated one within 3 %" {
    const v = ClassicVocoder.init(44100.0);
    for (v.bands[0..v.count]) |band| {
        const numeric = band.noise_gain();
        const closed = @as(f64, band.noise_root) * band.noise_root;
        try testing.expectApproxEqRel(numeric, closed, 0.03);
    }
}

test "vocoder classic: each band passes its middle at unity and a band away is down more than 20 dB" {
    const v = ClassicVocoder.init(44100.0);
    for (v.bands[0..v.count], 0..) |band, i| {
        var st = BandState{};
        var y: [8192]f32 = undefined;
        for (&y, 0..) |*o, n| o.* = st.tick(&band, @floatCast(@sin(2.0 * std.math.pi * band.centre_hz * @as(f64, @floatFromInt(n)) / 44100.0)));
        try testing.expectApproxEqAbs(@as(f64, 1.0), sine_level(y[4096..], band.centre_hz, 44100.0), 0.01);
        if (i + 2 < v.count) {
            var st2 = BandState{};
            const other = v.bands[i + 2].centre_hz;
            for (&y, 0..) |*o, n| o.* = st2.tick(&band, @floatCast(@sin(2.0 * std.math.pi * other * @as(f64, @floatFromInt(n)) / 44100.0)));
            try testing.expect(sine_level(y[4096..], other, 44100.0) < 0.1);
        }
    }
}

test "vocoder classic: the summed bands pass 200 Hz to 8 kHz within -1 to +3.5 dB (no notches between bands)" {
    const v = ClassicVocoder.init(44100.0);
    var st = [_]BandState{.{}} ** MAX_BANDS;
    // A sine sweep across 200 Hz .. 8 kHz, the summed bands against the input.
    var worst_lo: f64 = 100.0;
    var worst_hi: f64 = -100.0;
    var hz: f64 = 200.0;
    while (hz < 8000.0) : (hz *= 1.06) {
        st = [_]BandState{.{}} ** MAX_BANDS;
        var y: [6000]f32 = undefined;
        for (&y, 0..) |*o, n| {
            const x: f32 = @floatCast(@sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(n)) / 44100.0));
            var sum: f32 = 0.0;
            for (0..v.count) |i| sum += st[i].tick(&v.bands[i], x);
            o.* = sum;
        }
        const db = 20.0 * std.math.log10(sine_level(y[3000..], hz, 44100.0));
        worst_lo = @min(worst_lo, db);
        worst_hi = @max(worst_hi, db);
    }
    try testing.expect(worst_lo > -1.0 and worst_hi < 3.5);
}

test "vocoder classic: a sine as modulator lets the carrier through at its frequency only; silence gives silence" {
    var v = ClassicVocoder.init(44100.0);
    v.configure(.{ .sibilance = 0.0 });
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    var m: [128]f32 = undefined;
    var out: [44100]f32 = undefined;
    var seed: u32 = 7;
    var at: usize = 0;
    var n: usize = 0;
    while (at < out.len) : (at += 128) {
        for (&l, &r, &m, 0..) |*a, *b, *c, i| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            const w = @as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0;
            a.* = w;
            b.* = w;
            c.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(n + i)) / 44100.0));
        }
        n += 128;
        v.process(&l, &r, &m);
        const k = @min(128, out.len - at);
        @memcpy(out[at..][0..k], l[0..k]);
    }
    // Energy near 1 kHz against 4 kHz (the carrier is white): more than 30 dB.
    var near: f64 = 0.0;
    var far: f64 = 0.0;
    var f: f64 = 900.0;
    while (f <= 1100.0) : (f += 20.0) near += sine_level(out[22050..], f, 44100.0);
    f = 3900.0;
    while (f <= 4100.0) : (f += 20.0) far += sine_level(out[22050..], f, 44100.0);
    try testing.expect(20.0 * std.math.log10(near / far) > 30.0);
    // Silence.
    var quiet = ClassicVocoder.init(44100.0);
    var peak: f32 = 0.0;
    for (0..200) |_| {
        for (&l, &r) |*a, *b| {
            a.* = 0.5;
            b.* = -0.5;
        }
        @memset(&m, 0.0);
        quiet.process(&l, &r, &m);
        for (l) |x| peak = @max(peak, @abs(x));
    }
    try testing.expect(peak < 1e-4);
}

test "vocoder classic: a modulator at its nominal level gives the carrier's level back, and a carrier 20 dB down gives 20 dB down" {
    // Carrier and modulator noise under 5 kHz (a one-pole low-pass, twice),
    // as a synth's sound and a voice have their power: white noise to 24 kHz
    // has half of it above the bank's 12 kHz. Each brought to its RMS.
    const alloc = testing.allocator;
    const total = 600 * 128;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    var seed: u32 = 7;
    const lp: f32 = @exp(-2.0 * std.math.pi * 5000.0 / 48000.0);
    for ([2][]f32{ car, modl }) |buf| {
        var z = [2]f32{ 0.0, 0.0 };
        var p: f64 = 0.0;
        for (buf) |*x| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            z[0] = lp * z[0] + (1.0 - lp) * (@as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0);
            z[1] = lp * z[1] + (1.0 - lp) * z[0];
            x.* = z[1];
            p += @as(f64, x.*) * x.*;
        }
        const g: f32 = @floatCast(1.0 / @sqrt(p / @as(f64, @floatFromInt(buf.len))));
        for (buf) |*x| x.* *= g;
    }
    for (modl) |*x| x.* *= MOD_REF;
    var levels: [2]f64 = undefined;
    for ([_]f32{ 0.1, 0.01 }, 0..) |car_rms, which| {
        var v = ClassicVocoder.init(48000.0);
        v.configure(.{ .bands = 20, .formant = 0.0, .response_ms = 10.0, .sibilance = 0.0, .flatten = 1.0 });
        v.reset();
        var power: f64 = 0.0;
        var count: usize = 0;
        for (0..600) |b| {
            var l: [128]f32 = undefined;
            var r: [128]f32 = undefined;
            for (&l, &r, car[b * 128 ..][0..128]) |*a, *c, x| {
                a.* = x * car_rms;
                c.* = a.*;
            }
            v.process(&l, &r, modl[b * 128 ..][0..128]);
            if (b >= 200) {
                for (l) |x| power += @as(f64, x) * x;
                count += 128;
            }
        }
        levels[which] = 20.0 * std.math.log10(@sqrt(power / @as(f64, @floatFromInt(count))) / car_rms);
    }
    std.debug.print("\n[WP-451] classic: output against the carrier {d:.2} dB, 20 dB down {d:.2} dB\n", .{ levels[0], levels[1] });
    try testing.expect(@abs(levels[0]) < 1.5);
    try testing.expect(@abs(levels[1] - levels[0]) < 0.5);
}

test "vocoder classic: a saw at C2 as carrier keeps one level from period to period, and a note's onset after silence does not overshoot" {
    // As Clear's test: a saw at C2 (a period of 734 samples) from 0.1 to
    // 0.6 s and again after a pause, each with the amplifier's shortest
    // attack and release (5 ms), under white noise at the modulator's
    // nominal level. Pauses of 250 ms, 400 ms (the suite's) and 1 s.
    const alloc = testing.allocator;
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |s| p += @as(f64, s) * s;
            return @sqrt(p / @as(f64, @floatFromInt(x.len)));
        }
    }.f;
    const period = 734;
    var ok = true;
    for ([_]usize{ 12000, 19200, 48000 }) |pause| {
        const onset = 28800 + 240 + pause;
        const total = onset + 31200;
        const car = try alloc.alloc(f32, total);
        defer alloc.free(car);
        const modl = try alloc.alloc(f32, total);
        defer alloc.free(modl);
        const out = try alloc.alloc(f32, total);
        defer alloc.free(out);
        var seed: u32 = 13;
        for (car, modl, 0..) |*c, *m, i| {
            const ph = @mod(@as(f32, @floatFromInt(i)) * 65.406 / 48000.0, 1.0);
            const ramp = 240.0;
            const fi: f32 = @floatFromInt(i);
            const gate: f32 = if (i < 4800) 0.0 else if (i < 28800) @min(1.0, (fi - 4800.0) / ramp) else if (i < 28800 + 240) 1.0 - (fi - 28800.0) / ramp else if (i < onset) 0.0 else @min(1.0, (fi - @as(f32, @floatFromInt(onset))) / ramp);
            c.* = gate * (2.0 * ph - 1.0) * 0.1 * @sqrt(3.0);
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            m.* = (@as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0) * MOD_REF * @sqrt(3.0);
        }
        var v = ClassicVocoder.init(48000.0);
        v.configure(.{ .bands = 20, .formant = 0.0, .response_ms = 10.0, .sibilance = 0.0, .flatten = 1.0 });
        v.reset();
        var at: usize = 0;
        while (at < total) : (at += 128) {
            const len = @min(128, total - at);
            var l: [128]f32 = undefined;
            var r: [128]f32 = undefined;
            @memcpy(l[0..len], car[at..][0..len]);
            @memcpy(r[0..len], car[at..][0..len]);
            v.process(l[0..len], r[0..len], modl[at..][0..len]);
            @memcpy(out[at..][0..len], l[0..len]);
        }
        const settled = onset + 7200;
        var lo: f64 = 1e9;
        var hi: f64 = 0.0;
        at = settled;
        while (at + period <= total) : (at += period) {
            const l = rms(out[at..][0..period]);
            lo = @min(lo, l);
            hi = @max(hi, l);
        }
        const steady = rms(out[settled..]);
        std.debug.print("\n[WP-451] classic, a pause of {d} ms: periods after the onset:", .{pause / 48});
        for (0..9) |k| std.debug.print(" {d:.1}", .{20.0 * std.math.log10(rms(out[onset + k * period ..][0..period]) / steady)});
        std.debug.print(" | the first note after reset:", .{});
        for (0..9) |k| std.debug.print(" {d:.1}", .{20.0 * std.math.log10(rms(out[4800 + k * period ..][0..period]) / steady)});
        var first: f64 = 0.0;
        at = onset;
        while (at + period <= onset + 2400) : (at += period) first = @max(first, rms(out[at..][0..period]));
        var first_reset: f64 = 0.0;
        at = 4800;
        while (at + period <= 4800 + 2400) : (at += period) first_reset = @max(first_reset, rms(out[at..][0..period]));
        // The quietest period from the second to 150 ms (the first holds
        // the attack of 5 ms; where the saw's edge falls in it, it holds
        // little of the flattened sound, whose highs are at the edge).
        var hole: f64 = 1e9;
        var hole_reset: f64 = 1e9;
        at = period;
        while (at + period <= 7200) : (at += period) {
            hole = @min(hole, rms(out[onset + at ..][0..period]));
            hole_reset = @min(hole_reset, rms(out[4800 + at ..][0..period]));
        }
        const swing = 20.0 * std.math.log10(hi / lo);
        const over = 20.0 * std.math.log10(first / steady);
        const over_reset = 20.0 * std.math.log10(first_reset / steady);
        const down = 20.0 * std.math.log10(hole / steady);
        const down_reset = 20.0 * std.math.log10(hole_reset / steady);
        std.debug.print("; swing {d:.2} dB, onset {d:.2} dB (quietest {d:.2} dB), after reset {d:.2} dB (quietest {d:.2} dB)\n", .{ swing, over, down, over_reset, down_reset });
        // Judged: no overshoot and no hole at either onset (measured -0.49
        // and -0.46 dB after the pauses, -0.94 and -0.99 after the reset;
        // the held note's own swing is 1.05 dB). The onset at every eighth
        // of a period is the next test's.
        ok = ok and steady > 0.01 and swing < 1.5 and over < 1.0 and over_reset < 1.0 and down > -1.0 and down_reset > -1.0;
    }
    try testing.expect(ok);
}

test "vocoder classic: a note after a pause of 250 or 400 ms, its onset at any of 8 places in the period: no overshoot, no hole (WP-451)" {
    const alloc = testing.allocator;
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |s| p += @as(f64, s) * s;
            return @sqrt(p / @as(f64, @floatFromInt(x.len)));
        }
    }.f;
    // Where the onset falls in the saw's period decides what the followers
    // have heard of it when the flattening first asks them (the test above
    // plays one place only).
    const period = 734;
    var worst_up: f64 = -100.0;
    var worst_down: f64 = 100.0;
    for ([_]usize{ 12000, 19200 }) |pause_base| {
        std.debug.print("\n[WP-451] classic, a pause of {d} ms, the onset at k/8 of a period: loudest of 50 ms / quietest from the 2nd period to 150 ms:", .{pause_base / 48});
        for (0..8) |k| {
            const pause = pause_base + k * period / 8;
            const onset = 28800 + 240 + pause;
            const total = onset + 31200;
            const car = try alloc.alloc(f32, total);
            defer alloc.free(car);
            const modl = try alloc.alloc(f32, total);
            defer alloc.free(modl);
            const out = try alloc.alloc(f32, total);
            defer alloc.free(out);
            var seed: u32 = 13;
            for (car, modl, 0..) |*c, *m, i| {
                const ph = @mod(@as(f32, @floatFromInt(i)) * 65.406 / 48000.0, 1.0);
                const fi: f32 = @floatFromInt(i);
                const gate: f32 = if (i < 4800) 0.0 else if (i < 28800) @min(1.0, (fi - 4800.0) / 240.0) else if (i < 28800 + 240) 1.0 - (fi - 28800.0) / 240.0 else if (i < onset) 0.0 else @min(1.0, (fi - @as(f32, @floatFromInt(onset))) / 240.0);
                c.* = gate * (2.0 * ph - 1.0) * 0.1 * @sqrt(3.0);
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                m.* = (@as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0) * MOD_REF * @sqrt(3.0);
            }
            var v = ClassicVocoder.init(48000.0);
            v.configure(.{ .bands = 20, .formant = 0.0, .response_ms = 10.0, .sibilance = 0.0, .flatten = 1.0 });
            v.reset();
            var at: usize = 0;
            while (at < total) : (at += 128) {
                const len = @min(128, total - at);
                var l: [128]f32 = undefined;
                var r: [128]f32 = undefined;
                @memcpy(l[0..len], car[at..][0..len]);
                @memcpy(r[0..len], car[at..][0..len]);
                v.process(l[0..len], r[0..len], modl[at..][0..len]);
                @memcpy(out[at..][0..len], l[0..len]);
            }
            const steady = rms(out[onset + 7200 ..]);
            var hole: f64 = 1e9;
            var loud: f64 = 0.0;
            at = 0;
            while (at + period <= 7200) : (at += period) {
                const l = rms(out[onset + at ..][0..period]);
                if (at + period <= 2400) loud = @max(loud, l);
                if (at >= period) hole = @min(hole, l);
            }
            const up = 20.0 * std.math.log10(loud / steady);
            const down = 20.0 * std.math.log10(hole / steady);
            worst_up = @max(worst_up, up);
            worst_down = @min(worst_down, down);
            std.debug.print(" {d:.2}/{d:.2}", .{ up, down });
        }
    }
    std.debug.print("\n", .{});
    try testing.expect(worst_up < 1.0 and worst_down > -1.0);
}
