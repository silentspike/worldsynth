const std = @import("std");
const builtin = @import("builtin");
const glide_mod = @import("../utilities/glide.zig");
const halfband = @import("../utilities/halfband.zig");
const halfband_eq = @import("../utilities/halfband_eq.zig");

// ── Parametric master EQ (WP-046, #483) ─────────────────────────────
// Eight bands in series, each with a gain of -12 to +12 dB, a frequency of
// 20 Hz to 20 kHz and a Q of 0.3 to 10; the first band can be a low shelf
// and the last a high shelf instead of a bell. Every control glides, and a
// band at 0 dB is out of the signal.
//
// What a band is meant to be (the UI draws exactly these, ui/src/lib/utils/eq.ts):
//
//   bell        H(s) = (s² + (A/Q) s + 1) / (s² + s/(A Q) + 1)
//   low shelf   H(s) = A (s² + (√A/qs) s + A) / (A s² + (√A/qs) s + 1)
//   high shelf  H(s) = A (A s² + (√A/qs) s + 1) / (s² + (√A/qs) s + A)
//
// with s in units of the band's frequency, A = √G for the bell (the gain at
// the peak is G) and for the shelves (the gain is G on the far side of the
// corner and √G at the corner), and qs = Q · 0.71/√2: the Q every band
// starts at, 1/0.71, is a shelf without overshoot (qs = 1/√2).
// For all three a cut is the inverse of the same boost, and 0 dB is the
// identity.
//
// ## Twice the sample rate
//
// Below 80 kHz the bands run at twice the sample rate, through the
// linear-phase half-band FIR of utilities/halfband_eq.zig (95 taps, flat
// within 0.005 dB to 20 kHz at 44.1 kHz): up and down again is exactly
// LATENCY (47) samples late at every frequency, and that is reported to
// the host. Squeezed below half the
// sample rate, a bell or a shelf near the top cannot keep its shape: at
// 44.1 kHz a bell matched at the rate itself is up to 2 dB off at 20 kHz
// (Q 0.3) and a matched-z shelf up to 9.6 dB; at twice the rate the bell is
// within 0.03 dB and the shelf within 0.34 dB (model in #483, 2026-12-02).
// No second-order design at the rate itself gets there: Vicanek's matched
// magnitude misses by up to 14.6 dB above 15 kHz (the same model), a
// biquad's magnitude has no slope at Nyquist.
//
// The latency is constant: flat, the EQ is a line of LATENCY samples, the
// signal bit for bit; in use, the bands between the FIR filters, which come
// into use primed with the line's last PRIME samples (an FIR remembers only
// its taps, so primed it holds what one running all along would), and the
// path through the bands fades in over the line and out again. The host
// is told LATENCY (Engine.output_latency). Classic (eq_classic.zig, the
// graphic EQ of before) has none.
//
// ## The bell: matched, not transformed
//
// With x = sin²(w/2), the squared magnitudes of numerator and denominator
// of a second-order filter are quadratics in x. Asked for are
//
//     gain 1 at DC,
//     the value (G), the slope (none) and the curvature of the analog bell
//         at the peak,
//     the gain of the analog bell at one frequency fb above the peak.
//
// These are linear in the six coefficients, and the solution is of a
// closed form. With the analog numerator and denominator
//
//     P(u) = (1-u)² + (G/Q²) u,   S(u) = (1-u)² + u/(G Q²),   u = (f/f0)²
//
// the squared magnitudes of the digital numerator and denominator are the
// quadratics in x through
//
//     x = 0:   1                and  1
//     x = x0:  c0 P(1)          and  c0 S(1),   c0 = (w0/2)² / tan²(w0/2)
//     x = xb:  cb P(ub)         and  cb S(ub),  cb = ((1 - xb/x0) / (1 - ub))²
//
// Numerator and denominator are built by one rule from their analog parts,
// so a cut is still the exact inverse of the boost, the gain at the peak is
// exactly G, and 0 dB is the identity. fb is 18.5 kHz (or 0.42 of the rate
// the band runs at, if lower); for a peak closer to it than a factor 1.25,
// fb lies halfway (geometrically) between the peak and 0.49 of that rate.
// fb itself jumps where the rule changes over (at a peak of 14.8 kHz from
// 18.5 kHz to 25.3 kHz at 88.2 kHz, to 37.3 kHz at 192 kHz), the response
// hardly: by 0.024 dB at most there (Q 0.3, ±12 dB), and between frequency
// steps of 0.17 % it moves as the analog bell's does, to 0.0043 dB (on the
// flank of a Q of 10, which itself moves 0.26 dB a step). Should a design not be realizable (none
// found over 20 Hz to 20 kHz, Q 0.3 to 10, ±12 dB, 44.1 to 192 kHz), the
// band falls back to the bilinear transform of the same bell.
//
// ## The shelves: matched z
//
// The analog poles and zeros s go to z = e^(s T), and the gain is set at DC
// (G for the low shelf, 1 for the high one). Closed, its poles always inside
// the unit circle, and at twice the sample rate within 0.34 dB of the analog
// shelf up to 20 kHz over corners of 20 Hz to 20 kHz, Q 0.3 to 2, ±18 dB.
// (Fitted designs came within 0.02 dB at the rate itself, but jumped
// between solutions from one setting to the next: no glide.)
//
// ## The filter and its glide
//
// Every band is the state variable filter of WP-016 (f64, trapezoidal):
// g and k give the poles, and the input, the bandpass and the lowpass,
// mixed by m0, m1 and m2, the zeros. Any stable second-order filter is such
// a filter (the inverse bilinear map; against the biquad to 2.6e-15).
//
// Gain (linear), frequency (in octaves) and Q (in octaves) glide through
// two lowpasses of 4 ms each, stepped every CONTROL_PERIOD samples. At each
// step the band is designed anew, and its five numbers go there in a
// straight line over the period. Dragged under noise against a design for
// every sample: -79 dB for a frequency moved from 200 Hz to 8 kHz in 20 ms,
// -101 dB for Q from 0.5 to 10, -122 dB for the gain from -12 to +12 dB.
// Between g, k > 0 every point on the line is a stable filter.
//
// A band that turns from a bell into a shelf or back first glides to 0 dB,
// where both are the identity, changes there, and glides back.
//
// No heap allocation — all state is inline.

pub const V2 = halfband.V2;

inline fn splat(value: f64) V2 {
    return @splat(value);
}

pub const BLOCK_SIZE: usize = @import("../utilities/block.zig").SIZE;
pub const NUM_BANDS: usize = 8;

/// Where the bands are until they are moved (Hz), and the Q they have: the
/// graphic EQ this was.
pub const BAND_FREQS = [NUM_BANDS]f32{ 60, 170, 310, 600, 1000, 3000, 6000, 12000 };
pub const BAND_Q: f64 = 1.0 / 0.71;

pub const GAIN_MAX_DB: f32 = 12.0;
pub const FREQ_MIN_HZ: f32 = 20.0;
pub const FREQ_MAX_HZ: f32 = 20_000.0;
pub const Q_MIN: f32 = 0.3;
pub const Q_MAX: f32 = 10.0;

/// A shelf's qs against the band's Q: the default Q is a shelf without
/// overshoot.
pub const SHELF_Q_PER_Q: f64 = 0.71 * std.math.sqrt1_2;

/// Where above its peak a bell is matched to the analog one: here, or at
/// this share of the rate the band runs at if that is lower; for a peak
/// nearer to it than MATCH_ROOM, halfway between the peak and MOVING_SHARE
/// of that rate.
pub const MATCH_HZ: f64 = 18_500.0;
pub const MATCH_SHARE: f64 = 0.42;
const MATCH_ROOM: f64 = 1.25;
const MOVING_SHARE: f64 = 0.49;
/// The highest peak or corner, as a share of the rate the band runs at.
const TOP_SHARE: f64 = 0.45;

/// Below this sample rate the bands run at twice the rate.
pub const OVERSAMPLE_BELOW_HZ: f32 = 80_000.0;

/// Samples (at the sample rate) between two designs of a band.
pub const CONTROL_PERIOD: u32 = 16;

/// Time constant of each of the two lowpasses a control glides through:
/// nine tenths of the way after 16 ms.
const GLIDE_S: f64 = 0.004;

pub const Shape = enum(u2) { bell, low_shelf, high_shelf };

/// A band's state variable filter: g, k, m0, m1, m2.
pub const Svf = @Vector(5, f64);

/// The way up to twice the rate and down again, both channels: the EQ's
/// own 95-tap half-band FIR (utilities/halfband_eq.zig).
const Fir2 = halfband_eq.Pair;

/// Samples by which the EQ is late below OVERSAMPLE_BELOW_HZ, flat or not.
pub const LATENCY: u32 = halfband_eq.LATENCY;
/// Samples of the past the FIR filters are run through as they come into
/// use: up and down remember LENGTH samples between them.
pub const PRIME: u32 = halfband_eq.LENGTH + 1;
/// The line of the signal as it came: LATENCY for the flat EQ, PRIME before
/// the sample at hand for priming.
const LINE: u32 = 128;
comptime {
    if (PRIME + 1 > LINE or LATENCY >= LINE) @compileError("eq line too short");
}
const Moving = glide_mod.Line(f64, CONTROL_PERIOD);

/// One of the two polynomials of a matched bell, from its squared
/// magnitude: p(z) = first + middle z⁻¹ + last z⁻², scaled to p(1) = 1.
const Half = struct {
    /// p(-1): its value at half the rate.
    high: f64,
    first: f64,
    last: f64,

    fn sound(self: Half) bool {
        if (!std.math.isFinite(self.high) or !std.math.isFinite(self.first) or !std.math.isFinite(self.last)) return false;
        return self.high > 0.0 and @abs(self.last) < @abs(self.first) and self.first > self.last;
    }
};

/// What a matched bell needs of its peak and matching point.
const Place = struct {
    x0: f64,
    inv_x0: f64,
    inv_xb: f64,
    inv_span: f64,
    /// c0 and cb of the header.
    peak_warp: f64,
    point_warp: f64,
    /// (1 - ub)² and ub.
    point_gap: f64,
    point_u: f64,

    /// Numerator or denominator: `damp` is G/Q² for the one and 1/(G Q²)
    /// for the other.
    fn half(place: *const Place, damp: f64) Half {
        // The squared magnitude at the peak and at the matching point (at
        // the peak the analog one is `damp` alone).
        const at_peak = place.peak_warp * damp;
        const at_point = place.point_warp * (place.point_gap + damp * place.point_u);
        // 1 + c1 x + c2 x² through both.
        const c2 = ((at_point - 1.0) * place.inv_xb - (at_peak - 1.0) * place.inv_x0) * place.inv_span;
        const c1 = (at_peak - 1.0) * place.inv_x0 - c2 * place.x0;
        // The polynomial with that squared magnitude and both roots inside
        // the unit circle: p(1) = 1, p(-1) = high, first · last = c2 / 16.
        const high = @sqrt(1.0 + c1 + c2);
        const sum = 1.0 + high;
        const first = 0.25 * (sum + @sqrt(sum * sum - c2));
        return .{ .high = high, .first = first, .last = c2 / (16.0 * first) };
    }
};

/// The highest frequency a band can be put at when it runs at `rate`.
pub fn top_hz(rate: f64) f64 {
    return TOP_SHARE * rate;
}

/// The bell at `f0_hz` with `q` and the linear gain `gain`, for a band
/// running at `rate`.
pub fn bell(f0_hz: f64, q: f64, gain: f64, rate: f64) Svf {
    const f0 = @min(f0_hz, top_hz(rate));
    const base = @min(MATCH_HZ, MATCH_SHARE * rate);
    const fb = if (base >= MATCH_ROOM * f0) base else @sqrt(f0 * MOVING_SHARE * rate);
    const w0 = 2.0 * std.math.pi * f0 / rate;
    const tan_half = @tan(0.5 * w0);
    const sin_peak = @sin(0.5 * w0);
    const sin_point = @sin(std.math.pi * fb / rate);
    const x0 = sin_peak * sin_peak;
    const xb = sin_point * sin_point;
    const ub = (fb / f0) * (fb / f0);
    const point = (1.0 - xb / x0) / (1.0 - ub);
    const place = Place{
        .x0 = x0,
        .inv_x0 = 1.0 / x0,
        .inv_xb = 1.0 / xb,
        .inv_span = 1.0 / (xb - x0),
        .peak_warp = (0.5 * w0 / tan_half) * (0.5 * w0 / tan_half),
        .point_warp = point * point,
        .point_gap = (1.0 - ub) * (1.0 - ub),
        .point_u = ub,
    };
    const q2 = q * q;
    const zeros = place.half(gain / q2);
    const poles = place.half(1.0 / (gain * q2));
    if (zeros.sound() and poles.sound()) {
        // The state variable filter with these poles, and the mix of its
        // outputs with these zeros: the gain at half the rate on the
        // highpass, 1 on the lowpass.
        const g = 1.0 / @sqrt(poles.high);
        const k = 2.0 * g * (poles.first - poles.last);
        const high = zeros.high / poles.high;
        return .{ g, k, high, 2.0 * g * (zeros.first - zeros.last) - k * high, 1.0 - high };
    }
    // The bilinear transform of the same bell.
    const k = 1.0 / (q * @sqrt(gain));
    return .{ tan_half, k, 1.0, k * (gain - 1.0), 0.0 };
}

/// s² + b s + c with s in units of w (radians a sample), matched to z:
/// 1 + p1 z⁻¹ + p2 z⁻² with the roots e^(s_i).
fn matched(b: f64, c: f64, w: f64) [3]f64 {
    const disc = b * b - 4.0 * c;
    if (disc < 0.0) {
        const radius = @exp(-0.5 * b * w);
        return .{ 1.0, -2.0 * radius * @cos(0.5 * @sqrt(-disc) * w), radius * radius };
    }
    const root = @sqrt(disc);
    const e1 = @exp(0.5 * (-b + root) * w);
    const e2 = @exp(0.5 * (-b - root) * w);
    return .{ 1.0, -(e1 + e2), e1 * e2 };
}

/// The state variable filter of the stable biquad b(z)/a(z) (the inverse
/// bilinear map z = (1 + s)/(1 - s)).
fn svf_of(b: [3]f64, a: [3]f64) Svf {
    const below = a[0] - a[1] + a[2];
    const g = @sqrt((a[0] + a[1] + a[2]) / below);
    const k = 2.0 * (a[0] - a[2]) / below / g;
    const m0 = (b[0] - b[1] + b[2]) / below;
    const m1 = (2.0 * (b[0] - b[2]) / below - m0 * k * g) / g;
    const m2 = ((b[0] + b[1] + b[2]) / below - m0 * g * g) / (g * g);
    return .{ g, k, m0, m1, m2 };
}

/// The shelf with its corner at `f0_hz`, the band's `q` and the linear gain
/// `gain`, for a band running at `rate`.
pub fn shelf(high: bool, f0_hz: f64, q: f64, gain: f64, rate: f64) Svf {
    const f0 = @min(f0_hz, top_hz(rate));
    const a = @sqrt(gain);
    const qs = q * SHELF_Q_PER_Q;
    const w = 2.0 * std.math.pi * f0 / rate;
    // The two quadratics of the header: s² + (√A/qs) s + A and
    // s² + (√A/(qs A)) s + 1/A.
    const wide = matched(@sqrt(a) / qs, a, w);
    const narrow = matched(@sqrt(a) / (qs * a), 1.0 / a, w);
    const zeros = if (high) narrow else wide;
    const poles = if (high) wide else narrow;
    const at_dc = if (high) 1.0 else gain;
    const scale = at_dc * (poles[0] + poles[1] + poles[2]) / (zeros[0] + zeros[1] + zeros[2]);
    return svf_of(.{ scale * zeros[0], scale * zeros[1], scale * zeros[2] }, poles);
}

/// A band of `shape` at `f0_hz` with `q` and the linear gain `gain`, for a
/// band running at `rate`.
pub fn design(shape: Shape, f0_hz: f64, q: f64, gain: f64, rate: f64) Svf {
    return switch (shape) {
        .bell => bell(f0_hz, q, gain, rate),
        .low_shelf => shelf(false, f0_hz, q, gain, rate),
        .high_shelf => shelf(true, f0_hz, q, gain, rate),
    };
}

/// The gain in dB of the filter `svf` at `freq`, running at `rate`:
/// out = m0 in + m1 bandpass + m2 lowpass, with s = j tan(w/2) / g.
pub fn svf_db(svf: Svf, freq: f64, rate: f64) f64 {
    const g = svf[0];
    const k = svf[1];
    const s = @tan(std.math.pi * freq / rate) / g;
    const real = svf[2] * (1.0 - s * s) + svf[4];
    const imag = s * (svf[2] * k + svf[3]);
    const below_real = 1.0 - s * s;
    const below_imag = s * k;
    return 10.0 * @log10((real * real + imag * imag) / (below_real * below_real + below_imag * below_imag));
}

/// The analog band in dB at `freq` (the formulas of the header).
pub fn analog_db(shape: Shape, freq: f64, f0: f64, q: f64, gain_db: f64) f64 {
    const gain = std.math.pow(f64, 10.0, gain_db / 20.0);
    const u = (freq / f0) * (freq / f0);
    switch (shape) {
        .bell => {
            const q2 = q * q;
            const gap = (1.0 - u) * (1.0 - u);
            return 10.0 * @log10((gap + gain / q2 * u) / (gap + u / (gain * q2)));
        },
        .low_shelf, .high_shelf => {
            const a = @sqrt(gain);
            const qs = q * SHELF_Q_PER_Q;
            const mid = a / (qs * qs) * u;
            const wide = (a - u) * (a - u) + mid;
            const narrow = (1.0 - a * u) * (1.0 - a * u) + mid;
            const ratio = if (shape == .low_shelf) wide / narrow else narrow / wide;
            return 10.0 * @log10(a * a * ratio);
        },
    }
}

pub const EQ = struct {
    const Self = @This();

    // What each band is set to.
    gains_db: [NUM_BANDS]f32 = .{0.0} ** NUM_BANDS,
    freqs_hz: [NUM_BANDS]f32 = BAND_FREQS,
    qs: [NUM_BANDS]f32 = .{@as(f32, @floatCast(BAND_Q))} ** NUM_BANDS,
    shapes: [NUM_BANDS]Shape = .{.bell} ** NUM_BANDS,

    // Where each band is: its shape, and its gain (linear), frequency and Q
    // (both in octaves) on their glide. In double precision: next to 1.0 a
    // single-precision lowpass stops ten millionths short of where it is
    // going, and the band would never be out of the signal again.
    shape: [NUM_BANDS]Shape = .{.bell} ** NUM_BANDS,
    gain: [NUM_BANDS]glide_mod.TwoPole(f64) = .{glide_mod.TwoPole(f64){ .first = 1.0, .now = 1.0 }} ** NUM_BANDS,
    pitch: [NUM_BANDS]glide_mod.TwoPole(f64) = undefined,
    width: [NUM_BANDS]glide_mod.TwoPole(f64) = undefined,

    // Each band's filter now, where it goes over the period and by how much
    // a sample, and its a1, a2, a3 for g and k now.
    svf: [NUM_BANDS]Svf = undefined,
    svf_to: [NUM_BANDS]Svf = undefined,
    svf_step: [NUM_BANDS]Svf = .{@as(Svf, @splat(0.0))} ** NUM_BANDS,
    a: [NUM_BANDS][3]f64 = undefined,
    moving: [NUM_BANDS]bool = .{false} ** NUM_BANDS,
    /// The band is in the signal over this period.
    used: [NUM_BANDS]bool = .{false} ** NUM_BANDS,
    z1: [NUM_BANDS]V2 = .{splat(0.0)} ** NUM_BANDS,
    z2: [NUM_BANDS]V2 = .{splat(0.0)} ** NUM_BANDS,

    fir: Fir2 = .{},
    /// The signal as it came, the last LINE samples (at the sample rate).
    line: [LINE]V2 = .{splat(0.0)} ** LINE,
    line_at: u32 = 0,
    /// Samples in a row that came in silent (up to LINE): the line is empty
    /// once they fill it.
    line_quiet: u32 = LINE,
    /// The FIR filters are to be primed from the line before the next sample.
    prime_due: bool = false,
    /// 2 below OVERSAMPLE_BELOW_HZ, else 1.
    factor: u32 = 2,
    /// The rate the bands run at.
    rate: f64 = 96_000.0,
    /// The path through the bands over the line (only at twice the rate).
    through: Moving = .{},
    /// Samples left in the current control period.
    countdown: u32 = 0,
    /// The share of the way each glide lowpass goes in a control period.
    glide: f64 = 0.0,
    sample_rate: f32 = 48_000.0,

    pub fn init(sample_rate: f32) Self {
        var self: Self = .{};
        self.sample_rate = sample_rate;
        self.factor = if (sample_rate < OVERSAMPLE_BELOW_HZ) 2 else 1;
        self.rate = @as(f64, sample_rate) * @as(f64, @floatFromInt(self.factor));
        self.glide = glide_mod.alpha(f64, @floatFromInt(CONTROL_PERIOD), GLIDE_S, sample_rate);
        for (0..NUM_BANDS) |b| {
            self.pitch[b].put(@log2(@as(f64, BAND_FREQS[b])));
            self.width[b].put(@log2(BAND_Q));
            self.svf[b] = self.design_now(b);
            self.svf_to[b] = self.svf[b];
            self.set_poles(b);
        }
        return self;
    }

    /// Gain of a band in dB, clamped to ±12 dB. The band glides there.
    pub fn set_band(self: *Self, idx: usize, gain_db: f32) void {
        if (idx >= NUM_BANDS) return;
        const sane: f32 = if (gain_db == gain_db) gain_db else 0.0;
        self.gains_db[idx] = std.math.clamp(sane, -GAIN_MAX_DB, GAIN_MAX_DB);
    }

    /// Frequency of a band in Hz, 20 Hz to 20 kHz.
    pub fn set_freq(self: *Self, idx: usize, hz: f32) void {
        if (idx >= NUM_BANDS) return;
        const sane: f32 = if (hz == hz) hz else BAND_FREQS[idx];
        self.freqs_hz[idx] = std.math.clamp(sane, FREQ_MIN_HZ, FREQ_MAX_HZ);
    }

    /// Q of a band, 0.3 to 10.
    pub fn set_q(self: *Self, idx: usize, q: f32) void {
        if (idx >= NUM_BANDS) return;
        const sane: f32 = if (q == q) q else @floatCast(BAND_Q);
        self.qs[idx] = std.math.clamp(sane, Q_MIN, Q_MAX);
    }

    /// The first band as a low shelf or a bell.
    pub fn set_low_shelf(self: *Self, on: bool) void {
        self.shapes[0] = if (on) .low_shelf else .bell;
    }

    /// The last band as a high shelf or a bell.
    pub fn set_high_shelf(self: *Self, on: bool) void {
        self.shapes[NUM_BANDS - 1] = if (on) .high_shelf else .bell;
    }

    /// Where a band's gain is heading: 1 while its shape is to change.
    inline fn gain_target(self: *const Self, band: usize) f64 {
        if (self.shape[band] != self.shapes[band]) return 1.0;
        const db = self.gains_db[band];
        return if (db == 0.0) 1.0 else std.math.pow(f64, 10.0, @as(f64, db) / 20.0);
    }

    inline fn pitch_target(self: *const Self, band: usize) f64 {
        return @log2(@as(f64, self.freqs_hz[band]));
    }

    inline fn width_target(self: *const Self, band: usize) f64 {
        return @log2(@as(f64, self.qs[band]));
    }

    /// The band's filter for where it is now.
    fn design_now(self: *const Self, band: usize) Svf {
        return design(self.shape[band], std.math.exp2(self.pitch[band].now), std.math.exp2(self.width[band].now), self.gain[band].now, self.rate);
    }

    inline fn set_poles(self: *Self, band: usize) void {
        const g = self.svf[band][0];
        const k = self.svf[band][1];
        const a1 = 1.0 / (1.0 + g * (g + k));
        self.a[band] = .{ a1, g * a1, g * g * a1 };
    }

    /// True while a band changes the signal or is on its way in or out.
    inline fn in_use(self: *const Self, band: usize) bool {
        return self.gain[band].now != 1.0 or self.gain_target(band) != 1.0;
    }

    /// True if every band is at 0 dB and has arrived there, and the late
    /// path is faded out: the EQ is the identity and can be skipped.
    pub fn is_flat(self: *const Self) bool {
        inline for (0..NUM_BANDS) |b| {
            if (self.in_use(b)) return false;
        }
        return self.factor == 1 or (self.through.is_at(0.0) and self.line_quiet >= LINE);
    }

    /// Be where every band is set to at once: for a signal that is not
    /// sounding, and for tests of the response.
    pub fn arrive(self: *Self) void {
        var any = false;
        for (0..NUM_BANDS) |b| {
            if (!self.used[b]) {
                // From rest, as `control` brings a band into use: a band out
                // of the signal keeps the state it left with, and a band
                // brought back here from it rang (a ping of 0.35 at 310 Hz
                // out of silence, 2 ms long).
                self.z1[b] = splat(0.0);
                self.z2[b] = splat(0.0);
            }
            self.shape[b] = self.shapes[b];
            self.gain[b].put(self.gain_target(b));
            self.pitch[b].put(self.pitch_target(b));
            self.width[b].put(self.width_target(b));
            self.svf[b] = self.design_now(b);
            self.svf_to[b] = self.svf[b];
            self.svf_step[b] = @splat(0.0);
            self.moving[b] = false;
            self.used[b] = self.in_use(b);
            self.set_poles(b);
            any = any or self.used[b];
        }
        if (self.factor == 2 and any and self.through.is_at(0.0)) self.prime_due = true;
        self.through.put(if (any) 1.0 else 0.0);
        self.countdown = 0;
    }

    /// One control step: every glide a step on, every band in use designed
    /// anew, and the line to it over the next period.
    fn control(self: *Self) void {
        var any = false;
        const per_sample = 1.0 / @as(f64, @floatFromInt(CONTROL_PERIOD * self.factor));
        for (0..NUM_BANDS) |b| {
            const was_used = self.used[b];
            if (!self.in_use(b)) {
                // Out of the signal: frequency, Q and shape are where they
                // are set at once.
                self.shape[b] = self.shapes[b];
                self.pitch[b].put(self.pitch_target(b));
                self.width[b].put(self.width_target(b));
            }
            // A shape changes at 0 dB, where both are the identity.
            if (self.shape[b] != self.shapes[b] and self.gain[b].is_at(1.0)) self.shape[b] = self.shapes[b];
            if (!self.in_use(b)) {
                self.used[b] = false;
                self.moving[b] = false;
                continue;
            }
            self.used[b] = true;
            any = true;
            if (!was_used) {
                // Coming into use: from rest, and from its filter at 0 dB.
                self.z1[b] = splat(0.0);
                self.z2[b] = splat(0.0);
                self.svf_to[b] = self.design_now(b);
            }
            self.svf[b] = self.svf_to[b];
            self.set_poles(b);
            const target_gain = self.gain_target(b);
            const target_pitch = self.pitch_target(b);
            const target_width = self.width_target(b);
            const still = self.gain[b].is_at(target_gain) and self.pitch[b].is_at(target_pitch) and self.width[b].is_at(target_width);
            if (still) {
                self.moving[b] = false;
                self.svf_step[b] = @splat(0.0);
                continue;
            }
            _ = self.gain[b].step(target_gain, self.glide);
            _ = self.pitch[b].step(target_pitch, self.glide);
            _ = self.width[b].step(target_width, self.glide);
            self.svf_to[b] = self.design_now(b);
            self.svf_step[b] = (self.svf_to[b] - self.svf[b]) * @as(Svf, @splat(per_sample));
            self.moving[b] = true;
        }
        if (self.factor == 2) {
            if (any and self.through.is_at(0.0)) self.prime_due = true;
            self.through.aim(if (any) 1.0 else 0.0, self.glide);
        }
    }

    /// One sample through the bands, at the rate they run at.
    inline fn bands(self: *Self, input: V2) V2 {
        var signal = input;
        inline for (0..NUM_BANDS) |b| {
            if (self.used[b]) {
                if (self.moving[b]) {
                    self.svf[b] += self.svf_step[b];
                    self.set_poles(b);
                }
                const a = self.a[b];
                const s = self.svf[b];
                const v3 = signal - self.z2[b];
                const v1 = splat(a[0]) * self.z1[b] + splat(a[1]) * v3;
                const v2 = self.z2[b] + splat(a[1]) * self.z1[b] + splat(a[2]) * v3;
                self.z1[b] = splat(2.0) * v1 - self.z1[b];
                self.z2[b] = splat(2.0) * v2 - self.z2[b];
                signal = splat(s[2]) * signal + splat(s[3]) * v1 + splat(s[4]) * v2;
            }
        }
        return signal;
    }

    /// Left and right in place.
    pub fn process(self: *Self, left: []f32, right: []f32) void {
        @setFloatMode(.optimized);
        const frames = @min(left.len, right.len);
        var i: usize = 0;
        while (i < frames) {
            if (self.countdown == 0) {
                self.control();
                self.countdown = CONTROL_PERIOD;
            }
            const run = @min(self.countdown, frames - i);
            self.countdown -= @intCast(run);
            if (self.factor == 1) {
                if (!self.is_flat()) {
                    for (i..i + run) |n| {
                        const y = self.bands(.{ left[n], right[n] });
                        left[n] = @floatCast(y[0]);
                        right[n] = @floatCast(y[1]);
                    }
                }
                i += run;
                continue;
            }
            // At twice the rate: always LATENCY late. Flat, the line alone.
            const bands_out = self.through.is_at(0.0);
            for (i..i + run) |n| {
                const x: V2 = .{ left[n], right[n] };
                const late = self.line[(self.line_at + LINE - LATENCY) % LINE];
                self.line[self.line_at] = x;
                self.line_at = (self.line_at + 1) % LINE;
                self.line_quiet = if (x[0] == 0.0 and x[1] == 0.0) @min(self.line_quiet + 1, LINE) else 0;
                var y = late;
                if (!bands_out) {
                    if (self.prime_due) self.prime_fir();
                    const pair = self.fir.up(x);
                    const early = self.bands(pair[0]);
                    const later = self.bands(pair[1]);
                    const wet = self.fir.down(early, later);
                    y = late + splat(self.through.advance()) * (wet - late);
                }
                left[n] = @floatCast(y[0]);
                right[n] = @floatCast(y[1]);
            }
            i += run;
        }
    }

    /// The FIR filters as if they had run all along over the signal: from
    /// rest through the PRIME samples before the one at hand. The bands are out of the signal
    /// there (they come into use with this), so the way there and back is
    /// all that is primed.
    fn prime_fir(self: *Self) void {
        self.fir.reset();
        // `process` has put the sample at hand into the line already: the
        // PRIME before it end one place back.
        var k: u32 = PRIME;
        while (k >= 1) : (k -= 1) {
            const x = self.line[(self.line_at + LINE - 1 - k) % LINE];
            const pair = self.fir.up(x);
            _ = self.fir.down(pair[0], pair[1]);
        }
        self.prime_due = false;
    }

    /// Samples by which the output is behind the input: LATENCY at twice
    /// the rate, flat or not; none from 80 kHz on.
    pub fn latency(self: *const Self) u32 {
        return if (self.factor == 2) LATENCY else 0;
    }

    /// One channel, a block: both channels of the EQ get the same signal.
    pub fn process_block(self: *Self, in_buf: *const [BLOCK_SIZE]f32, out_buf: *[BLOCK_SIZE]f32) void {
        var other: [BLOCK_SIZE]f32 = in_buf.*;
        out_buf.* = in_buf.*;
        self.process(out_buf, &other);
    }

    /// The filter state back to zero.
    pub fn reset(self: *Self) void {
        self.z1 = .{splat(0.0)} ** NUM_BANDS;
        self.z2 = .{splat(0.0)} ** NUM_BANDS;
        self.fir.reset();
        self.line = .{splat(0.0)} ** LINE;
        self.line_at = 0;
        self.line_quiet = LINE;
        self.prime_due = self.factor == 2 and !self.through.is_at(0.0);
    }

    /// The gain in dB of band `band`'s filter at `freq`, as it stands.
    pub fn band_db(self: *const Self, band: usize, freq: f64) f64 {
        if (!self.used[band]) return 0.0;
        return svf_db(self.svf[band], freq, self.rate);
    }
};

// ── Tests ────────────────────────────────────────────────────────────

/// A sine at `freq` through a copy of `eq` (both channels), after it has
/// settled: its level out against in, in dB. It waits ten time constants
/// of a bell with a Q of 10 at `freq` (32/freq seconds, at least 8192
/// samples; a Q of 6 at 40 Hz still held 2 % of its start after 8192 at
/// 44.1 kHz), then fits 8192 samples with a sine and a cosine by least
/// squares: exact for any length (correlating with them alone leaked the
/// mirror term into the level, up to 1/(N sin w), 2 % at 40 Hz).
fn response_db(eq: *const EQ, freq: f64) f64 {
    var probe = eq.*;
    probe.reset();
    const rate: f64 = eq.sample_rate;
    const settle: usize = @max(8192, @as(usize, @intFromFloat(32.0 / freq * rate)));
    const measure: usize = 8192;
    const turn = 2.0 * std.math.pi * freq / rate;
    var ss: f64 = 0.0;
    var sc: f64 = 0.0;
    var cc: f64 = 0.0;
    var ys: f64 = 0.0;
    var yc: f64 = 0.0;
    var left: [4096]f32 = undefined;
    var right: [4096]f32 = undefined;
    var at: usize = 0;
    while (at < settle + measure) {
        const len = @min(left.len, settle + measure - at);
        for (left[0..len], right[0..len], at..) |*l, *r, n| {
            l.* = @floatCast(0.25 * @sin(turn * @as(f64, @floatFromInt(n))));
            r.* = l.*;
        }
        probe.process(left[0..len], right[0..len]);
        for (left[0..len], at..) |v, n| {
            if (n < settle) continue;
            const sn = @sin(turn * @as(f64, @floatFromInt(n)));
            const cs = @cos(turn * @as(f64, @floatFromInt(n)));
            ss += sn * sn;
            sc += sn * cs;
            cc += cs * cs;
            ys += v * sn;
            yc += v * cs;
        }
        at += len;
    }
    const det = ss * cc - sc * sc;
    const a = (ys * cc - yc * sc) / det;
    const b = (yc * ss - ys * sc) / det;
    return 20.0 * @log10(@sqrt(a * a + b * b) / 0.25);
}

/// For the tests of steps under a tone: each window of 32 samples of `x`
/// fitted by least squares with a sine at the angle `turn` a sample whose
/// amplitude and phase move along a parabola (sin, cos, t sin, t cos,
/// t^2 sin, t^2 cos), and the largest remainder against the window's
/// loudest sample. A glide moves amplitude and phase smoothly and leaves
/// next to nothing; a step leaves its height. (The bend alone read the
/// glide's phase as one: a frequency moving under a tone turns its phase,
/// and the bend grows with the square of the momentary frequency, 5 %
/// over 4 ms. A line alone left 1.2 % of a bell's gain sweeping 12 dB
/// across the tone in 4 ms.)
pub fn step_residual(x: []const f32, first: usize, turn: f64) f64 {
    const W = 32;
    const P = 6;
    var worst: f64 = 0.0;
    var at: usize = 0;
    while (at + W <= x.len) : (at += W) {
        var a: [P][P + 1]f64 = .{.{0.0} ** (P + 1)} ** P;
        var loudest: f64 = 0.0;
        for (0..W) |i| {
            const b = basis(first + at + i, i, turn);
            const y: f64 = x[at + i];
            loudest = @max(loudest, @abs(y));
            for (0..P) |r| {
                for (0..P) |c| a[r][c] += b[r] * b[c];
                a[r][P] += b[r] * y;
            }
        }
        if (loudest == 0.0) continue;
        // Gauss-Jordan on the normal equations.
        for (0..P) |p| {
            var best = p;
            for (p + 1..P) |r| {
                if (@abs(a[r][p]) > @abs(a[best][p])) best = r;
            }
            const tmp = a[p];
            a[p] = a[best];
            a[best] = tmp;
            for (0..P) |r| {
                if (r == p) continue;
                const f = a[r][p] / a[p][p];
                for (p..P + 1) |c| a[r][c] -= f * a[p][c];
            }
        }
        for (0..W) |i| {
            const b = basis(first + at + i, i, turn);
            var fit: f64 = 0.0;
            for (0..P) |r| fit += a[r][P] / a[r][r] * b[r];
            worst = @max(worst, @abs(@as(f64, x[at + i]) - fit) / loudest);
        }
    }
    return worst;
}

fn basis(n_abs: usize, i: usize, turn: f64) [6]f64 {
    const n: f64 = @floatFromInt(n_abs);
    const t: f64 = (@as(f64, @floatFromInt(i)) - 15.5) / 16.0;
    const sn = @sin(turn * n);
    const cs = @cos(turn * n);
    return .{ sn, cs, t * sn, t * cs, t * t * sn, t * t * cs };
}

/// 20 Hz to 20 kHz, `points` + 1 steps.
fn sweep(point: usize, points: usize) f64 {
    return 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / @as(f64, @floatFromInt(points)));
}

test "all bands at 0 dB: below 80 kHz the signal LATENCY samples late, bit for bit; from 80 kHz the signal itself" {
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |sample_rate| {
        var eq = EQ.init(sample_rate);
        try std.testing.expect(eq.is_flat());
        const late: usize = eq.latency();
        try std.testing.expectEqual(@as(u32, if (sample_rate < OVERSAMPLE_BELOW_HZ) LATENCY else 0), eq.latency());
        var input: [3 * BLOCK_SIZE]f32 = undefined;
        for (&input, 0..) |*x, n| x.* = @sin(0.1 * @as(f32, @floatFromInt(n)));
        var left = input;
        var right: [3 * BLOCK_SIZE]f32 = undefined;
        for (&right, input) |*r, x| r.* = -x;
        for (0..3) |b| eq.process(left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        for (0..3 * BLOCK_SIZE) |n| {
            const want: f32 = if (n < late) 0.0 else input[n - late];
            try std.testing.expectEqual(want, left[n]);
            try std.testing.expectEqual(-want, right[n]);
        }
    }
}

test "an impulse comes out LATENCY samples late, flat, with bands in use and while a band comes in and goes (#483)" {
    // The way up and down is the 47-tap half-band FIR of the voice: linear
    // phase, its middle tap LATENCY samples in. A bell's impulse response
    // is its direct part at once and its ring after, so the loudest sample
    // of an impulse through the EQ is LATENCY samples after it, whatever
    // the bands do; and what is reported (latency()) is that.
    const sample_rate: f32 = 48000.0;
    var eq = EQ.init(sample_rate);
    try std.testing.expectEqual(LATENCY, eq.latency());
    const gap = 1024;
    var left: [gap]f32 = undefined;
    var right: [gap]f32 = undefined;
    var found: [12]usize = undefined;
    for (0..found.len) |k| {
        switch (k) {
            2 => eq.set_band(3, 6.0), // comes in while the impulse goes through
            4 => eq.set_band(6, -9.0),
            6 => eq.set_q(3, 4.0),
            8 => {
                eq.set_band(3, 0.0); // goes
                eq.set_band(6, 0.0);
            },
            else => {},
        }
        @memset(&left, 0.0);
        @memset(&right, 0.0);
        left[0] = 1.0;
        right[0] = 1.0;
        var b: usize = 0;
        while (b < gap) : (b += BLOCK_SIZE) eq.process(left[b..][0..BLOCK_SIZE], right[b..][0..BLOCK_SIZE]);
        var loudest: usize = 0;
        for (left, 0..) |v, n| {
            if (@abs(v) > @abs(left[loudest])) loudest = n;
        }
        found[k] = loudest;
        try std.testing.expectEqualSlices(f32, &left, &right);
    }
    std.debug.print("\n[#483] EQ: an impulse's loudest sample after it, flat / bands coming in / in use / going: {any}\n", .{found});
    for (found) |n| try std.testing.expectEqual(@as(usize, LATENCY), n);
}

test "in the middle of a bell the gain is the gain that is set, wherever it is put and whatever its Q" {
    var worst: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |sample_rate| {
        for ([_]f32{ 40.0, 250.0, 1000.0, 5000.0, 12000.0, 18000.0 }) |freq| {
            for ([_]f32{ 0.3, 1.41, 6.0 }) |q| {
                for ([_]f32{ -12.0, -3.0, 6.0, 12.0 }) |set_db| {
                    var eq = EQ.init(sample_rate);
                    eq.set_freq(3, freq);
                    eq.set_q(3, q);
                    eq.set_band(3, set_db);
                    eq.arrive();
                    const is_db = response_db(&eq, freq);
                    worst = @max(worst, @abs(is_db - set_db));
                    try std.testing.expectApproxEqAbs(@as(f64, set_db), is_db, 0.02);
                }
            }
        }
    }
    std.debug.print("\n[#483] EQ: gain in the middle of a bell off what is set by {d:.4} dB at most (6 frequencies, 3 Q, 4 gains, 3 rates, sines through both channels)\n", .{worst});
}

test "the gain read off the filter is the gain a sine comes out with" {
    // The tests after this one read the response off the coefficients.
    // That this is the response of what runs, half-band filters included:
    // sines through it, at 44.1 and 48 kHz (the way up and down through the
    // EQ's own half-band FIR: within 0.005 dB to 20 kHz, model in
    // utilities/halfband_eq.zig; the voice's 47-tap FIR lost 2.14 dB).
    var worst: f64 = 0.0;
    for ([_]f32{ 44100.0, 48000.0 }) |sample_rate| {
        var eq = EQ.init(sample_rate);
        eq.set_freq(7, 14000.0);
        eq.set_q(7, 0.5);
        eq.set_band(7, 12.0);
        eq.set_low_shelf(true);
        eq.set_freq(0, 120.0);
        eq.set_band(0, -9.0);
        eq.arrive();
        for ([_]f64{ 30.0, 120.0, 1000.0, 7000.0, 12000.0, 16000.0, 18000.0, 19000.0, 20000.0 }) |freq| {
            const read = eq.band_db(0, freq) + eq.band_db(7, freq);
            worst = @max(worst, @abs(read - response_db(&eq, freq)));
        }
    }
    std.debug.print("\n[#483] EQ: response read off the filters against sines through the EQ, 44.1 and 48 kHz, to 20 kHz: {d:.4} dB at most\n", .{worst});
    try std.testing.expect(worst < 0.01);
}

test "every bell and every shelf is the analog one up to 20 kHz: frequency, Q, gain and sample rate" {
    // AC-2: the largest distance in dB between a band and its analog form,
    // 20 Hz to 20 kHz, over the grid. Before #483 the eight fixed bells
    // were within 0.24 dB (44.1 kHz) and 0.15 dB (48 kHz).
    const rates = [_]f32{ 44100.0, 48000.0, 88200.0, 96000.0, 192000.0 };
    const freqs = [_]f64{ 20.0, 60.0, 200.0, 700.0, 2000.0, 5000.0, 9000.0, 12000.0, 15000.0, 18000.0, 20000.0 };
    const gains = [_]f64{ -12.0, -6.0, -1.0, 1.0, 6.0, 12.0 };
    for (rates) |sample_rate| {
        var worst = [3]f64{ 0.0, 0.0, 0.0 };
        var worst_low = [3]f64{ 0.0, 0.0, 0.0 };
        for ([_]Shape{ .bell, .low_shelf, .high_shelf }, 0..) |shape, which| {
            const qs: []const f64 = if (shape == .bell) &.{ 0.3, 0.7, 1.41, 3.0, 10.0 } else &.{ 0.43, 0.7, 1.41, 2.8 };
            for (freqs) |f0| {
                for (qs) |q| {
                    for (gains) |gain_db| {
                        var eq = EQ.init(sample_rate);
                        const band: usize = if (shape == .low_shelf) 0 else 7;
                        eq.set_low_shelf(shape == .low_shelf);
                        eq.set_high_shelf(shape == .high_shelf);
                        eq.set_freq(band, @floatCast(f0));
                        eq.set_q(band, @floatCast(q));
                        eq.set_band(band, @floatCast(gain_db));
                        eq.arrive();
                        for (0..301) |point| {
                            const freq = sweep(point, 300);
                            const off = @abs(eq.band_db(band, freq) - analog_db(shape, freq, f0, q, gain_db));
                            worst[which] = @max(worst[which], off);
                            if (freq <= 10_000.0) worst_low[which] = @max(worst_low[which], off);
                        }
                    }
                }
            }
        }
        std.debug.print("\n[#483] EQ at {d:.0} Hz, off the analog form to 20 kHz (to 10 kHz): bell {d:.3} ({d:.3}) dB, low shelf {d:.3} ({d:.3}) dB, high shelf {d:.3} ({d:.3}) dB\n", .{ sample_rate, worst[0], worst_low[0], worst[1], worst_low[1], worst[2], worst_low[2] });
        // Bells: the old fixed bells' 0.24 dB anywhere on the grid; shelves 0.34 dB.
        try std.testing.expect(worst[0] <= 0.24);
        try std.testing.expect(worst[1] <= 0.34 and worst[2] <= 0.34);
    }
}

test "a cut is the inverse of the boost, for every shape" {
    var worst: f64 = 0.0;
    for ([_]Shape{ .bell, .low_shelf, .high_shelf }) |shape| {
        for ([_]f64{ 50.0, 900.0, 11000.0, 19000.0 }) |f0| {
            for ([_]f64{ 0.5, 1.41, 4.0 }) |q| {
                for ([_]f64{ 3.0, 12.0 }) |gain_db| {
                    const gain = std.math.pow(f64, 10.0, gain_db / 20.0);
                    const boost = design(shape, f0, q, gain, 88200.0);
                    const cut = design(shape, f0, q, 1.0 / gain, 88200.0);
                    for (0..101) |point| {
                        const freq = sweep(point, 100);
                        worst = @max(worst, @abs(svf_db(boost, freq, 88200.0) + svf_db(cut, freq, 88200.0)));
                    }
                }
            }
        }
    }
    std.debug.print("\n[#483] EQ: a boost and the same cut add up to {e:.2} dB at most\n", .{worst});
    try std.testing.expect(worst < 1e-9);
}

test "the bell is continuous in its frequency, also where its matching point changes rule" {
    // Steps of 0.17 % from 200 Hz to 20 kHz with a Q of 10 at -12 dB, the
    // steepest flank: the response moves as the analog bell's moves, to
    // 0.01 dB. Its own steps are up to 0.26 dB on that flank, the analog
    // bell's as much; the rest is the design's (0.004 dB where the
    // matching point changes rule, at 14.8 kHz, in the model).
    for ([_]f64{ 44100.0, 48000.0 }) |sample_rate| {
        const rate = 2.0 * sample_rate;
        var worst: f64 = 0.0;
        var steepest: f64 = 0.0;
        var before: [121]f64 = undefined;
        var before_analog: [121]f64 = undefined;
        var f0: f64 = 200.0;
        var first = true;
        while (f0 <= 20_000.0) : (f0 *= 1.0017) {
            const svf = bell(f0, 10.0, std.math.pow(f64, 10.0, -12.0 / 20.0), rate);
            for (&before, &before_analog, 0..) |*b, *ba, point| {
                const now = svf_db(svf, sweep(point, 120), rate);
                const now_analog = analog_db(.bell, sweep(point, 120), f0, 10.0, -12.0);
                if (!first) {
                    steepest = @max(steepest, @abs(now - b.*));
                    worst = @max(worst, @abs((now - b.*) - (now_analog - ba.*)));
                }
                b.* = now;
                ba.* = now_analog;
            }
            first = false;
        }
        std.debug.print("\n[#483] EQ at {d:.0} Hz: a bell moved by 0.17 % changes by {d:.3} dB at most, {d:.4} dB beyond the analog bell's change\n", .{ sample_rate, steepest, worst });
        try std.testing.expect(worst < 0.01);
    }
}

test "a band moved under noise is the band designed every sample, to -60 dB" {
    // Frequency 200 Hz to 8 kHz, Q 0.5 to 10, gain -12 to +12 dB and a
    // shelf's corner 100 Hz to 5 kHz (set at once: the glide takes them
    // there). Against the same glides, linear between their control steps,
    // with the band designed for every sample. The band alone on both
    // sides, at the rate it runs at.
    const sample_rate: f32 = 48000.0;
    const names = [_][]const u8{ "frequency 200 Hz to 8 kHz", "Q 0.5 to 10", "gain -12 to +12 dB", "low shelf corner 100 Hz to 5 kHz" };
    for (names, 0..) |name, what| {
        var eq = EQ.init(sample_rate);
        eq.set_low_shelf(what == 3);
        eq.set_band(0, if (what == 2) -12.0 else 9.0);
        eq.set_freq(0, if (what == 3) 100.0 else 200.0);
        eq.set_q(0, 0.5);
        eq.arrive();
        switch (what) {
            0 => eq.set_freq(0, 8000.0),
            1 => eq.set_q(0, 10.0),
            2 => eq.set_band(0, 12.0),
            else => eq.set_freq(0, 5000.0),
        }
        var rng = std.Random.DefaultPrng.init(483);
        var err: f64 = 0.0;
        var sig: f64 = 0.0;
        var z = [2]f64{ 0.0, 0.0 };
        const span: f64 = @floatFromInt(CONTROL_PERIOD * eq.factor);
        var from = [3]f64{ eq.gain[0].now, eq.pitch[0].now, eq.width[0].now };
        for (0..4800 / CONTROL_PERIOD) |period| {
            from = .{ eq.gain[0].now, eq.pitch[0].now, eq.width[0].now };
            eq.control();
            const to = [3]f64{ eq.gain[0].now, eq.pitch[0].now, eq.width[0].now };
            for (0..CONTROL_PERIOD * eq.factor) |n| {
                const x: f64 = rng.random().float(f64) * 0.2 - 0.1;
                const got = eq.bands(splat(x))[0];
                const t = @as(f64, @floatFromInt(n + 1)) / span;
                const exact = design(eq.shape[0], std.math.exp2(from[1] + t * (to[1] - from[1])), std.math.exp2(from[2] + t * (to[2] - from[2])), from[0] + t * (to[0] - from[0]), eq.rate);
                const g = exact[0];
                const a1 = 1.0 / (1.0 + g * (g + exact[1]));
                const v3 = x - z[1];
                const v1 = a1 * z[0] + g * a1 * v3;
                const v2 = z[1] + g * a1 * z[0] + g * g * a1 * v3;
                z[0] = 2.0 * v1 - z[0];
                z[1] = 2.0 * v2 - z[1];
                const want = exact[2] * x + exact[3] * v1 + exact[4] * v2;
                if (period >= 2) {
                    err += (got - want) * (got - want);
                    sig += want * want;
                }
            }
        }
        const db = 10.0 * @log10(err / sig);
        std.debug.print("\n[#483] EQ: band moved under noise ({s}), off a design for every sample by {d:.1} dB\n", .{ name, db });
        try std.testing.expect(db < -60.0);
    }
}

test "a frequency, a Q or a gain moved under a tone leaves no step" {
    // AC-3: a sine at 1 kHz through a bell at 1 kHz; the band is moved by
    // its gain, then its frequency (away and back), then its Q. Against two
    // references, the same half-band filters around each:
    //
    // - The coefficients' path: the designs at two control steps and the
    //   line between them, as the EQ goes. What the EQ does beyond it is a
    //   step or a fault of its own: under 1e-6 of the level.
    // - The parameters' path: the band designed anew at every sample, its
    //   gain, frequency and Q on the line between two control steps. The
    //   coefficients' line between designs every 16 samples is another
    //   smooth path: it stood up to 0.0048 of the level off it (-46 dB),
    //   only while the Q ran fast from 8 to 0.3, each step's coefficients
    //   on the design to six places. A second-order difference of the
    //   step: with the control every 4 samples (a counter-check in the
    //   test's tree alone) 0.00022, a twenty-second.
    //   Measured
    //   0.0048 with the IIR half-bands of before, 0.0056 with the EQ's
    //   95-tap FIR. This part measures the nearness to the ideal
    //   path, not steps (those the coefficients' path catches at 1e-6): its
    //   bound is the project's tolerance for a bell's curve, 0.1 dB (agreed
    //   between UI and engine), 10^(0.1/20) - 1 = 0.0116 of the level.
    //   CONTROL_PERIOD stays 16 (four times the designs while a band
    //   moves).
    // (A smoothly moving sine as the measure read the band's own ring as a
    // step: from Q 8 to 0.3 the poles turn real and the transient is no
    // sine; 0.0063 of the level. That is the filter, not its control.)
    const sample_rate: f32 = 48000.0;
    var eq = EQ.init(sample_rate);
    eq.set_band(4, 12.0);
    eq.arrive();
    const b = 4;
    const turn = 2.0 * std.math.pi * 1000.0 / @as(f64, sample_rate);
    var rup: Fir2 = .{};
    var rdown: Fir2 = .{};
    var cdown: Fir2 = .{};
    var z1: V2 = splat(0.0);
    var z2: V2 = splat(0.0);
    var c1: V2 = splat(0.0);
    var c2: V2 = splat(0.0);
    const per_period: f64 = @floatFromInt(CONTROL_PERIOD * eq.factor);
    var path_worst: f64 = 0.0;
    var from: [3]f64 = .{ eq.gain[b].now, eq.pitch[b].now, eq.width[b].now };
    var to = from;
    var j: usize = 0;
    var steady: f64 = 0.0;
    var moving: f64 = 0.0;
    var worst_block: usize = 0;
    var n: usize = 0;
    for (0..1200) |block| {
        switch (block) {
            150 => eq.set_band(b, -12.0),
            300 => eq.set_freq(b, 4000.0),
            450 => eq.set_freq(b, 300.0),
            600 => eq.set_freq(b, 1000.0),
            750 => eq.set_q(b, 8.0),
            900 => eq.set_q(b, 0.3),
            1050 => eq.set_band(b, 6.0),
            else => {},
        }
        var off: f64 = 0.0;
        var path_off: f64 = 0.0;
        var loudest: f64 = 0.0;
        for (0..BLOCK_SIZE) |_| {
            const x: f32 = @floatCast(0.2 * @sin(turn * @as(f64, @floatFromInt(n))));
            n += 1;
            const steps = eq.countdown == 0;
            if (steps) from = .{ eq.gain[b].now, eq.pitch[b].now, eq.width[b].now };
            var l = [1]f32{x};
            var r = [1]f32{x};
            eq.process(&l, &r);
            if (steps) {
                to = .{ eq.gain[b].now, eq.pitch[b].now, eq.width[b].now };
                j = 0;
            }
            const pair = rup.up(.{ x, x });
            var out: [2]V2 = undefined;
            var path_out: [2]V2 = undefined;
            const c_from: [5]f64 = design(.bell, std.math.exp2(from[1]), std.math.exp2(from[2]), from[0], eq.rate);
            const c_to: [5]f64 = design(.bell, std.math.exp2(to[1]), std.math.exp2(to[2]), to[0], eq.rate);
            for (0..2) |h| {
                j += 1;
                const t = @as(f64, @floatFromInt(j)) / per_period;
                {
                    // The coefficients' path.
                    var c: [5]f64 = undefined;
                    for (&c, 0..) |*v, q| v.* = c_from[q] + (c_to[q] - c_from[q]) * t;
                    const p1 = 1.0 / (1.0 + c[0] * (c[0] + c[1]));
                    const p2 = c[0] * p1;
                    const p3 = c[0] * p2;
                    const w3 = pair[h] - c2;
                    const w1 = splat(p1) * c1 + splat(p2) * w3;
                    const w2 = c2 + splat(p2) * c1 + splat(p3) * w3;
                    c1 = splat(2.0) * w1 - c1;
                    c2 = splat(2.0) * w2 - c2;
                    path_out[h] = splat(c[2]) * pair[h] + splat(c[3]) * w1 + splat(c[4]) * w2;
                }
                const g = from[0] + (to[0] - from[0]) * t;
                const svf = design(.bell, std.math.exp2(from[1] + (to[1] - from[1]) * t), std.math.exp2(from[2] + (to[2] - from[2]) * t), g, eq.rate);
                const a1 = 1.0 / (1.0 + svf[0] * (svf[0] + svf[1]));
                const a2 = svf[0] * a1;
                const a3 = svf[0] * a2;
                const v3 = pair[h] - z2;
                const v1 = splat(a1) * z1 + splat(a2) * v3;
                const v2 = z2 + splat(a2) * z1 + splat(a3) * v3;
                z1 = splat(2.0) * v1 - z1;
                z2 = splat(2.0) * v2 - z2;
                out[h] = splat(svf[2]) * pair[h] + splat(svf[3]) * v1 + splat(svf[4]) * v2;
            }
            const want = rdown.down(out[0], out[1])[0];
            const along = cdown.down(path_out[0], path_out[1])[0];
            off = @max(off, @abs(@as(f64, l[0]) - want));
            path_off = @max(path_off, @abs(@as(f64, l[0]) - along));
            loudest = @max(loudest, @abs(want));
        }
        const rest = off / loudest;
        path_worst = @max(path_worst, path_off / loudest);
        if (block >= 40 and block < 150) steady = @max(steady, rest);
        if (block >= 150 and rest > moving) {
            moving = rest;
            worst_block = block;
        }
    }
    std.debug.print("\n[#483] EQ moved under a 1 kHz sine: off its coefficients' path {d:.9} of the level; off the band designed at every sample {d:.7} moving (block {d}), {d:.7} steady\n", .{ path_worst, moving, worst_block, steady });
    try std.testing.expect(path_worst < 1e-6);
    try std.testing.expect(steady < 1e-5);
    try std.testing.expect(moving < 0.0116);
    try std.testing.expectApproxEqAbs(@as(f64, 6.0), response_db(&eq, 1000.0), 0.02);
}

test "a band brought back at once, after it left the signal under a tone, starts from rest (no ping out of silence)" {
    // The engine calls `arrive` only from rest: the band left the signal
    // under a tone (its state frozen there), the tone ended, and the band
    // is set again.
    var eq = EQ.init(48000.0);
    eq.set_band(2, 6.0);
    eq.arrive();
    const turn = 2.0 * std.math.pi * 300.0 / 48000.0;
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    var n: usize = 0;
    for (0..400) |block| {
        if (block == 100) eq.set_band(2, 0.0);
        for (&left, &right) |*l, *r| {
            l.* = @floatCast(0.5 * @sin(turn * @as(f64, @floatFromInt(n))));
            r.* = l.*;
            n += 1;
        }
        eq.process(&left, &right);
    }
    // The tone has ended: a block of silence takes its last LATENCY
    // samples out of the line (at rest, as the engine would be).
    @memset(&left, 0.0);
    @memset(&right, 0.0);
    eq.process(&left, &right);
    eq.set_band(2, 6.0);
    eq.arrive();
    var loudest: f32 = 0.0;
    for (0..20) |_| {
        @memset(&left, 0.0);
        @memset(&right, 0.0);
        eq.process(&left, &right);
        for (left, right) |l, r| loudest = @max(loudest, @max(@abs(l), @abs(r)));
    }
    std.debug.print("\n[#483] EQ: a band set again from rest after a tone, silence through it: {d:.9}\n", .{loudest});
    try std.testing.expect(loudest == 0.0);
}

test "a band turned into a shelf under a tone: through 0 dB, no step" {
    const sample_rate: f32 = 44100.0;
    var eq = EQ.init(sample_rate);
    eq.set_band(0, 12.0);
    eq.set_freq(0, 300.0);
    eq.arrive();
    const turn = 2.0 * std.math.pi * 150.0 / @as(f64, sample_rate);
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    var moving: f32 = 0.0;
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    var n: usize = 0;
    var passed_unity = false;
    for (0..400) |block| {
        if (block == 100) eq.set_low_shelf(true);
        for (&left, &right) |*l, *r| {
            l.* = @floatCast(0.2 * @sin(turn * @as(f64, @floatFromInt(n))));
            r.* = l.*;
            n += 1;
        }
        eq.process(&left, &right);
        if (eq.shape[0] == .low_shelf and !passed_unity) passed_unity = true;
        for (left) |out| {
            const bend = @abs(out - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = out;
            // The bend of a sine is its amplitude times w²: the shelf, 9 dB
            // louder at 150 Hz than the bell, bends more when it has
            // arrived. Steady: the louder of before and after.
            if ((block >= 40 and block < 100) or block >= 300) steady = @max(steady, bend);
            if (block >= 100 and block < 300) moving = @max(moving, bend);
        }
    }
    std.debug.print("\n[#483] EQ bell to low shelf under 150 Hz: sharpest bend {d:.5} moving, {d:.5} steady (the louder of bell and shelf)\n", .{ moving, steady });
    try std.testing.expect(passed_unity);
    try std.testing.expectEqual(Shape.low_shelf, eq.shape[0]);
    try std.testing.expect(moving <= steady * 1.05);
    // Arrived: the shelf's gain below its corner.
    try std.testing.expectApproxEqAbs(@as(f64, 12.0), response_db(&eq, 40.0), 0.3);
}

test "coming into use and back to rest: the path through the bands fades in and out over the line, without a bend" {
    const sample_rate: f32 = 48000.0;
    var eq = EQ.init(sample_rate);
    const turn = 2.0 * std.math.pi * 440.0 / @as(f64, sample_rate);
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var bend_max: f32 = 0.0;
    var n: usize = 0;
    for (0..300) |block| {
        if (block == 20) eq.set_band(2, 3.0);
        if (block == 150) eq.set_band(2, 0.0);
        for (&left, &right) |*l, *r| {
            l.* = @floatCast(0.5 * @sin(turn * @as(f64, @floatFromInt(n))));
            r.* = l.*;
            n += 1;
        }
        eq.process(&left, &right);
        for (left) |out| {
            bend_max = @max(bend_max, @abs(out - 2.0 * last[0] + last[1]));
            last[1] = last[0];
            last[0] = out;
        }
    }
    // A 440 Hz sine of 0.5 bends by 0.5 (2π 440/48000)² = 0.0166 a sample;
    // +3 dB at 310 Hz lifts it a little. The path fades in from 0 over the
    // glide, so the priming of the FIR filters does not show here
    // (counter-checked: 0.0288 with and without); the test of a band
    // brought back from rest holds it.
    std.debug.print("\n[#483] EQ in and out of use under 440 Hz: sharpest bend {d:.4}\n", .{bend_max});
    try std.testing.expect(bend_max < 0.03);
    // The bands are out of the signal; the line still holds the tone.
    try std.testing.expect(eq.through.is_at(0.0));
    try std.testing.expect(!eq.is_flat());
    for (&left, &right, 0..) |*l, *r, i| {
        l.* = @floatFromInt(i);
        r.* = 0.5;
    }
    eq.process(&left, &right);
    // At rest: the signal itself, LATENCY samples late.
    try std.testing.expectEqual(@as(f32, @floatFromInt(77 - LATENCY)), left[77]);
    try std.testing.expectEqual(@as(f32, 0.5), right[LATENCY + 3]);
}

test "left and right are filtered alike and apart" {
    var eq = EQ.init(44100.0);
    eq.set_band(5, 9.0);
    eq.arrive();
    var left: [4096]f32 = undefined;
    var right: [4096]f32 = undefined;
    var mono_l: [4096]f32 = undefined;
    var mono_r: [4096]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(5);
    for (&left, &right) |*l, *r| {
        l.* = rng.random().float(f32) - 0.5;
        r.* = 0.0;
    }
    mono_l = left;
    mono_r = left;
    var other = eq;
    eq.process(&left, &right);
    other.process(&mono_l, &mono_r);
    try std.testing.expectEqualSlices(f32, &left, &mono_l);
    try std.testing.expectEqualSlices(f32, &mono_l, &mono_r);
    for (right) |v| try std.testing.expectEqual(@as(f32, 0.0), v);
}

test "every sample rate gives a filter that holds: everything thrown about under noise" {
    for ([_]f32{ 8000.0, 22050.0, 32000.0, 44100.0, 48000.0, 88200.0, 96000.0, 192000.0 }) |sample_rate| {
        var eq = EQ.init(sample_rate);
        var rng = std.Random.DefaultPrng.init(@intFromFloat(sample_rate));
        var loudest: f32 = 0.0;
        var left: [7]f32 = undefined;
        var right: [7]f32 = undefined;
        for (0..6000) |_| {
            const band = rng.random().uintLessThan(usize, NUM_BANDS);
            switch (rng.random().uintLessThan(u32, 5)) {
                0 => eq.set_band(band, rng.random().float(f32) * 24.0 - 12.0),
                1 => eq.set_freq(band, 20.0 * std.math.pow(f32, 1000.0, rng.random().float(f32))),
                2 => eq.set_q(band, 0.3 * std.math.pow(f32, 33.4, rng.random().float(f32))),
                3 => eq.set_low_shelf(rng.random().boolean()),
                else => eq.set_high_shelf(rng.random().boolean()),
            }
            for (&left, &right) |*l, *r| {
                l.* = rng.random().float(f32) * 2.0 - 1.0;
                r.* = rng.random().float(f32) * 2.0 - 1.0;
            }
            eq.process(&left, &right);
            for (left, right) |l, r| {
                try std.testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
                loudest = @max(loudest, @max(@abs(l), @abs(r)));
            }
            inline for (0..NUM_BANDS) |b| {
                // Poles inside the unit circle: both parameters positive.
                try std.testing.expect(eq.svf[b][0] > 0.0 and eq.svf[b][1] > 0.0);
            }
        }
        // Eight bands at +12 dB at most: no more than their gains
        // multiplied, with room for a high Q's ring.
        try std.testing.expect(loudest < 4096.0);
    }
}

test "arrive: everything where it is set at once" {
    var eq = EQ.init(48000.0);
    eq.set_band(2, 6.0);
    eq.set_freq(2, 450.0);
    try std.testing.expect(!eq.is_flat());
    try std.testing.expectEqual(@as(f64, 1.0), eq.gain[2].now);
    eq.arrive();
    try std.testing.expectApproxEqAbs(@as(f64, 1.99526), eq.gain[2].now, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 450.0), std.math.exp2(eq.pitch[2].now), 1e-9);
    eq.set_band(2, 0.0);
    try std.testing.expect(!eq.is_flat());
    eq.arrive();
    try std.testing.expect(eq.is_flat());
}

test "settings are clamped to their ranges" {
    var eq = EQ.init(44100.0);
    eq.set_band(0, 20.0);
    try std.testing.expectEqual(@as(f32, 12.0), eq.gains_db[0]);
    eq.set_band(0, -20.0);
    try std.testing.expectEqual(@as(f32, -12.0), eq.gains_db[0]);
    eq.set_freq(1, 5.0);
    try std.testing.expectEqual(FREQ_MIN_HZ, eq.freqs_hz[1]);
    eq.set_freq(1, 30000.0);
    try std.testing.expectEqual(FREQ_MAX_HZ, eq.freqs_hz[1]);
    eq.set_q(1, 0.01);
    try std.testing.expectEqual(Q_MIN, eq.qs[1]);
    eq.set_q(1, std.math.nan(f32));
    try std.testing.expectEqual(@as(f32, @floatCast(BAND_Q)), eq.qs[1]);
    // Out of range index: no crash
    eq.set_band(8, 6.0);
    eq.set_freq(100, 6.0);
    eq.set_q(100, 6.0);
}

test "the bands where they start are the graphic EQ this was, to 0.24 dB (#483)" {
    // An old state has only the gains: every band at its old frequency and
    // Q, a bell. The old bands were matched at the rate itself with fb at
    // 18.5 kHz (`bell` at the sample rate is that design); the new ones run
    // at twice the rate. The two differ by what the old ones were off the
    // analog bell, at most 0.24 dB.
    for ([_]f32{ 44100.0, 48000.0 }) |sample_rate| {
        var worst: f64 = 0.0;
        for (0..NUM_BANDS) |band| {
            for ([_]f32{ -12.0, -6.0, 3.0, 12.0 }) |gain_db| {
                var eq = EQ.init(sample_rate);
                eq.set_band(band, gain_db);
                eq.arrive();
                const old = bell(BAND_FREQS[band], BAND_Q, std.math.pow(f64, 10.0, gain_db / 20.0), sample_rate);
                for (0..301) |point| {
                    const freq = sweep(point, 300);
                    worst = @max(worst, @abs(eq.band_db(band, freq) - svf_db(old, freq, sample_rate)));
                }
            }
        }
        std.debug.print("\n[#483] EQ at {d:.0} Hz: the default bands against the graphic EQ before #483: {d:.3} dB at most\n", .{ sample_rate, worst });
        try std.testing.expect(worst <= 0.24);
    }
}

test "benchmark: EQ 4 bands in use, 128 samples stereo" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eq = EQ.init(44100.0);
    eq.set_band(0, 3.0);
    eq.set_band(2, -2.0);
    eq.set_band(4, 6.0);
    eq.set_band(7, -3.0);
    eq.arrive();
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    const warmup: usize = if (strict) 1000 else 100;
    const iterations: u64 = if (strict) 200_000 else 1_000;
    var timer: std.time.Timer = undefined;
    for (0..warmup + iterations) |round| {
        if (round == warmup) timer = std.time.Timer.start() catch unreachable;
        for (&left, &right, 0..) |*l, *r, i| {
            l.* = @sin(0.06 * @as(f32, @floatFromInt(i)));
            r.* = l.*;
        }
        eq.process(&left, &right);
        std.mem.doNotOptimizeAway(&left);
    }
    const ns_per_block = timer.read() / iterations;
    // Before #483: 1021 to 1340 ns per block on the appliance for ONE
    // channel at the rate itself (two channels 2 to 2.7 us). The budget is
    // the whole block's 2.9 ms; measured on the appliance at the block's end.
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 1_500_000,
        .ReleaseSafe => 300_000,
        .ReleaseFast, .ReleaseSmall => 12_000,
    };
    std.debug.print("\n[#483] EQ 4 bands in use, stereo, twice the rate: {}ns/block (budget: {}ns, mode={s})\n", .{ ns_per_block, budget_ns, @tagName(builtin.mode) });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: EQ with every band on its way, 128 samples stereo" {
    // The dearest block there is: all eight bands in use and each of them
    // gliding in gain, frequency and Q, designed every 16 samples.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eq = EQ.init(48000.0);
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    const iterations: u64 = if (strict) 50_000 else 300;
    var moving: u64 = 0;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |round| {
        const up = round % 2 == 0;
        inline for (0..NUM_BANDS) |b| {
            eq.set_band(b, if (up == (b % 2 == 0)) 12.0 else -12.0);
            eq.set_freq(b, if (up) BAND_FREQS[b] * 1.5 else BAND_FREQS[b]);
            eq.set_q(b, if (up) 3.0 else 0.7);
        }
        for (&left, &right, 0..) |*l, *r, i| {
            l.* = @sin(0.06 * @as(f32, @floatFromInt(i)));
            r.* = l.*;
        }
        eq.process(&left, &right);
        std.mem.doNotOptimizeAway(&left);
        inline for (0..NUM_BANDS) |b| moving += @intFromBool(eq.moving[b]);
    }
    const ns_per_block = timer.read() / iterations;
    try std.testing.expect(moving > iterations * NUM_BANDS / 2);
    // Before #483: 15.1 to 29.5 us for ONE channel with every gain gliding
    // (a design for every sample). Measured on the appliance at the block's end.
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 4_000_000,
        .ReleaseSafe => 600_000,
        .ReleaseFast, .ReleaseSmall => 40_000,
    };
    std.debug.print("\n[#483] EQ, 8 bands gliding, stereo, twice the rate: {}ns/block (budget: {}ns, mode={s})\n", .{ ns_per_block, budget_ns, @tagName(builtin.mode) });
    try std.testing.expect(ns_per_block < budget_ns);
}
