// The graphic master EQ of main 03d34c0, word for word (#483): eq_design 0,
// "Classic", the default and what every state and preset from before the
// parametric EQ loads. Its eight bands have their fixed frequencies and Q;
// only their gains act. Kept as it was so that those sound bit for bit as
// they did.
const std = @import("std");
const builtin = @import("builtin");
const filter = @import("../filter.zig");
const glide_mod = @import("../utilities/glide.zig");

// ── 8-Band Graphic EQ (WP-046) ─────────────────────────────────────
// Eight bells in series at fixed frequencies (60 Hz to 12 kHz), each with a
// gain of -12 to +12 dB.
//
// A band with the linear gain G is meant to be the analog bell
//
//     H(s) = (s² + (A/Q) s + 1) / (s² + s/(A Q) + 1),    A = sqrt(G)
//
//   - In the middle of the band (s = j) the gain is (A/Q) / (1/(A Q)) = G.
//   - The cut by a gain is the inverse of the boost by it: with 1/A for A,
//     numerator and denominator change places.
//   - At 0 dB numerator and denominator are the same: the identity.
//
// Mapped to the sample rate with the bilinear transform, the bell keeps
// these three properties but not its shape: all of the frequency axis up
// to infinity is squeezed below half the sample rate, and the 12 kHz band
// at 48 kHz ends up 3.6 dB off the analog bell on its upper side (4.2 dB at
// 44.1 kHz). The same setting then sounds different at every sample rate.
//
// So the bell is not transformed but matched. With x = sin²(w/2), the
// squared magnitudes of numerator and denominator of a second-order filter
// are quadratics in x. Asked for are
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
// still exactly G, and 0 dB is still the identity. With fb at 18.5 kHz the
// band is within 0.24 dB of the analog bell from 20 Hz to 20 kHz at
// 44.1 kHz, within 0.15 dB at 48 kHz and within 0.01 dB at 96 kHz. (The
// design of Orfanidis, which matches the gain at half the sample rate and
// the bandwidth, is 0.73 and 0.59 dB off, on the lower side of the band.)
//
// The filter is the state variable filter of WP-016 (same core, f64
// integrators): its two parameters give the poles, and input, bandpass and
// lowpass mixed give the numerator.
//
// Until 2026-11-20 a band was  in + (G - 1) bandpass  with the bandpass of
// the voice filter, which is 1.68 in the middle of the band at this Q and
// not 1: +12 dB set were +15.6 dB, -6 dB were -15.9 dB, -7.9 dB was a
// complete notch and -12 dB were -11.8 dB with the polarity turned.
//
// A gain that is set glides there (two lowpasses of 4 ms in a row on G):
// set at once, a change between two values in use was a step of that size
// times the bandpass from one sample to the next.
// No heap allocation — all state is inline.

pub const BLOCK_SIZE: usize = filter.BLOCK_SIZE;
pub const NUM_BANDS: usize = 8;

/// Fixed band center frequencies (Hz).
pub const BAND_FREQS = [NUM_BANDS]f32{ 60, 170, 310, 600, 1000, 3000, 6000, 12000 };

/// Q of a band (1/0.71, as before: the damping the bands had at 0 dB).
pub const BAND_Q: f64 = 1.0 / 0.71;

/// Where above its peak a band is matched to the analog bell: here, or at
/// this share of the sample rate if that is lower. Chosen for the smallest
/// largest distance from the analog bell between 20 Hz and 20 kHz.
pub const MATCH_HZ: f64 = 18_500.0;
pub const MATCH_SHARE: f64 = 0.42;
/// A band whose peak is nearer to that frequency than this is transformed
/// instead (none of the eight at 44.1 kHz and above).
const MATCH_ROOM: f64 = 1.25;

/// Time constant of each of the two lowpasses a gain glides through: nine
/// tenths of the way after 16 ms.
const GLIDE_S: f64 = 0.004;

/// What is fixed for a band once the sample rate is known.
const Place = struct {
    /// True: matched to the analog bell. False: the bilinear transform.
    matched: bool,
    /// tan(w0/2), for the transformed bell.
    tan_half: f64,
    /// x = sin²(w/2) at the peak and at the matching point, as divisors.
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
};

/// One of the two polynomials of a band, from its squared magnitude:
/// p(z) = first + middle z⁻¹ + last z⁻², scaled to p(1) = 1.
const Half = struct {
    /// p(-1): its value at half the sample rate.
    high: f64,
    first: f64,
    last: f64,
};

pub const EQ = struct {
    const Self = @This();

    z1: [NUM_BANDS]f64,
    z2: [NUM_BANDS]f64,
    place: [NUM_BANDS]Place,
    /// The filter of each band at the gain it has now.
    a1: [NUM_BANDS]f64,
    a2: [NUM_BANDS]f64,
    a3: [NUM_BANDS]f64,
    /// How much of the input, the bandpass and the lowpass a band puts out.
    m0: [NUM_BANDS]f64,
    m1: [NUM_BANDS]f64,
    m2: [NUM_BANDS]f64,
    /// What each band is set to.
    gains_db: [NUM_BANDS]f32,
    /// The linear gain of each band: as it is applied now, the lowpass
    /// before it, and where it is heading. In double precision: next to
    /// 1.0 a single-precision lowpass stops ten millionths short of where
    /// it is going, and the band would never be out of the signal again.
    gain: [NUM_BANDS]f64,
    gain_first: [NUM_BANDS]f64,
    gain_target: [NUM_BANDS]f64,
    /// The share of the way each lowpass goes in one sample.
    glide: f64,
    sample_rate: f32,

    pub fn init(sample_rate: f32) Self {
        var self: Self = .{
            .z1 = .{0.0} ** NUM_BANDS,
            .z2 = .{0.0} ** NUM_BANDS,
            .place = undefined,
            .a1 = undefined,
            .a2 = undefined,
            .a3 = undefined,
            .m0 = undefined,
            .m1 = undefined,
            .m2 = undefined,
            .gains_db = .{0.0} ** NUM_BANDS,
            .gain = .{1.0} ** NUM_BANDS,
            .gain_first = .{1.0} ** NUM_BANDS,
            .gain_target = .{1.0} ** NUM_BANDS,
            .glide = glide_mod.alpha(f64, 1.0, GLIDE_S, sample_rate),
            .sample_rate = sample_rate,
        };
        const rate: f64 = sample_rate;
        const match_hz = @min(MATCH_HZ, MATCH_SHARE * rate);
        for (0..NUM_BANDS) |b| {
            const peak_hz: f64 = @min(BAND_FREQS[b], 0.499 * sample_rate);
            const w0 = 2.0 * std.math.pi * peak_hz / rate;
            const sin_peak = @sin(0.5 * w0);
            const sin_point = @sin(std.math.pi * match_hz / rate);
            const tan_half = @tan(0.5 * w0);
            const x0 = sin_peak * sin_peak;
            const xb = sin_point * sin_point;
            const ub = (match_hz / peak_hz) * (match_hz / peak_hz);
            const point = (1.0 - xb / x0) / (1.0 - ub);
            self.place[b] = .{
                .matched = false,
                .tan_half = tan_half,
                .x0 = x0,
                .inv_x0 = 1.0 / x0,
                .inv_xb = 1.0 / xb,
                .inv_span = 1.0 / (xb - x0),
                .peak_warp = (0.5 * w0 / tan_half) * (0.5 * w0 / tan_half),
                .point_warp = point * point,
                .point_gap = (1.0 - ub) * (1.0 - ub),
                .point_u = ub,
            };
            self.place[b].matched = match_hz >= MATCH_ROOM * peak_hz and sound(&self.place[b]);
            self.tune(b);
        }
        return self;
    }

    /// True if the band can be matched at every gain it can have: both
    /// polynomials exist and have their roots inside the unit circle. (At
    /// 44.1 kHz and above this holds for all eight bands; a sample rate so
    /// low that a band lies next to its matching point gets the transformed
    /// bell.)
    fn sound(place: *const Place) bool {
        const q2 = BAND_Q * BAND_Q;
        var step: i32 = -48;
        while (step <= 48) : (step += 1) {
            const gain = std.math.pow(f64, 10.0, 0.25 * @as(f64, @floatFromInt(step)) / 20.0);
            for ([_]f64{ gain / q2, 1.0 / (gain * q2) }) |damp| {
                const part = half(place, damp);
                if (!std.math.isFinite(part.high) or !std.math.isFinite(part.first) or !std.math.isFinite(part.last)) return false;
                if (part.high <= 0.0 or @abs(part.last) >= @abs(part.first) or part.first <= part.last) return false;
            }
        }
        return true;
    }

    /// Numerator or denominator of a matched band: `damp` is G/Q² for the
    /// one and 1/(G Q²) for the other.
    inline fn half(place: *const Place, damp: f64) Half {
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

    /// The filter of a band for the gain it has now.
    inline fn tune(self: *Self, band: usize) void {
        const gain = self.gain[band];
        const place = &self.place[band];
        var g: f64 = undefined;
        var k: f64 = undefined;
        if (place.matched) {
            const q2 = BAND_Q * BAND_Q;
            const zeros = half(place, gain / q2);
            const poles = half(place, 1.0 / (gain * q2));
            // The state variable filter with these poles, and the mix of
            // its outputs with these zeros: the gain at half the sample
            // rate on the highpass, 1 on the lowpass.
            g = 1.0 / @sqrt(poles.high);
            k = 2.0 * g * (poles.first - poles.last);
            const high = zeros.high / poles.high;
            self.m0[band] = high;
            self.m1[band] = 2.0 * g * (zeros.first - zeros.last) - k * high;
            self.m2[band] = 1.0 - high;
        } else {
            g = place.tan_half;
            k = 1.0 / (BAND_Q * @sqrt(gain));
            self.m0[band] = 1.0;
            self.m1[band] = k * (gain - 1.0);
            self.m2[band] = 0.0;
        }
        const a1 = 1.0 / (1.0 + g * (g + k));
        self.a1[band] = a1;
        self.a2[band] = g * a1;
        self.a3[band] = g * g * a1;
    }

    /// Set gain for a single band. gain_db clamped to [-12, +12]. The band
    /// glides there.
    pub fn set_band(self: *Self, idx: usize, gain_db: f32) void {
        if (idx >= NUM_BANDS) return;
        const clamped = @max(-12.0, @min(12.0, gain_db));
        if (clamped == self.gains_db[idx]) return;
        // A band that is out of the signal is skipped, so its filter state
        // is stale. Start it from rest when it comes into use.
        if (!self.in_use(idx)) {
            self.z1[idx] = 0.0;
            self.z2[idx] = 0.0;
        }
        self.gains_db[idx] = clamped;
        self.gain_target[idx] = if (clamped == 0.0) 1.0 else std.math.pow(f64, 10.0, @as(f64, clamped) / 20.0);
    }

    /// Be where every band is set to at once: for a signal that is not
    /// sounding, and for tests of the response.
    pub fn arrive(self: *Self) void {
        self.gain = self.gain_target;
        self.gain_first = self.gain_target;
        for (0..NUM_BANDS) |b| self.tune(b);
    }

    /// True while a band changes the signal or is on its way in or out.
    inline fn in_use(self: *const Self, band: usize) bool {
        return self.gain[band] != 1.0 or self.gain_target[band] != 1.0;
    }

    /// True if every band is at 0 dB and has arrived there: the EQ is the
    /// identity and can be skipped.
    pub inline fn is_flat(self: *const Self) bool {
        inline for (0..NUM_BANDS) |b| {
            if (self.in_use(b)) return false;
        }
        return true;
    }

    /// One sample on the way of a band to where it is set.
    inline fn move(self: *Self, band: usize) void {
        const target = self.gain_target[band];
        self.gain_first[band] += self.glide * (target - self.gain_first[band]);
        self.gain[band] += self.glide * (self.gain_first[band] - self.gain[band]);
        // Arrived: on the value itself, so that 0 dB is the identity and
        // the band leaves the signal.
        if (@abs(target - self.gain[band]) <= glide_mod.ARRIVED and @abs(target - self.gain_first[band]) <= glide_mod.ARRIVED) {
            self.gain[band] = target;
            self.gain_first[band] = target;
        }
        self.tune(band);
    }

    /// Process a single sample through all 8 serial EQ bands.
    pub fn process_sample(self: *Self, input: f32) f32 {
        @setFloatMode(.optimized);
        var signal: f64 = input;
        inline for (0..NUM_BANDS) |b| {
            // At 0 dB the band is the identity, so its filter does not have to run.
            if (self.in_use(b)) {
                if (self.gain[b] != self.gain_target[b]) self.move(b);
                const v3 = signal - self.z2[b];
                const v1 = self.a1[b] * self.z1[b] + self.a2[b] * v3;
                const v2 = self.z2[b] + self.a2[b] * self.z1[b] + self.a3[b] * v3;
                self.z1[b] = 2.0 * v1 - self.z1[b];
                self.z2[b] = 2.0 * v2 - self.z2[b];
                signal = self.m0[b] * signal + self.m1[b] * v1 + self.m2[b] * v2;
            }
        }
        return @floatCast(signal);
    }

    /// Process a block of BLOCK_SIZE samples.
    pub fn process_block(self: *Self, in_buf: *const [BLOCK_SIZE]f32, out_buf: *[BLOCK_SIZE]f32) void {
        for (in_buf, out_buf) |s, *o| {
            o.* = self.process_sample(s);
        }
    }

    /// Reset all filter state to zero.
    pub fn reset(self: *Self) void {
        self.z1 = .{0.0} ** NUM_BANDS;
        self.z2 = .{0.0} ** NUM_BANDS;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

/// Goertzel algorithm: magnitude of a specific frequency.
fn goertzel_magnitude(buf: []const f32, target_freq: f32, sample_rate: f32) f32 {
    const n: f32 = @floatFromInt(buf.len);
    const k = target_freq * n / sample_rate;
    const w = 2.0 * std.math.pi * k / n;
    const coeff = 2.0 * @cos(w);

    var s0: f64 = 0.0;
    var s1: f64 = 0.0;
    var s2: f64 = 0.0;

    for (buf) |sample| {
        s0 = @as(f64, sample) + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }

    const power = s1 * s1 + s2 * s2 - coeff * s1 * s2;
    return @floatCast(@sqrt(@max(0.0, power)) / n);
}

test "AC-1: band at 1kHz +6dB boosts 1kHz signal" {
    const sr: f32 = 44100.0;
    var eq = EQ.init(sr);
    eq.set_band(4, 6.0); // Band 4 = 1000Hz, +6dB

    // Generate 1kHz sine
    const num_samples = 8192;
    var input: [num_samples]f32 = undefined;
    var output: [num_samples]f32 = undefined;
    for (&input, 0..) |*s, i| {
        const phase = @as(f32, @floatFromInt(i)) * 1000.0 / sr;
        s.* = @sin(2.0 * std.math.pi * phase);
    }

    // Process
    for (input, &output) |s, *o| {
        o.* = eq.process_sample(s);
    }

    // Measure magnitude at 1kHz (skip first 2048 for settling)
    const mag_in = goertzel_magnitude(input[2048..], 1000.0, sr);
    const mag_out = goertzel_magnitude(output[2048..], 1000.0, sr);

    // Output should be louder than input at 1kHz
    try std.testing.expect(mag_out > mag_in);
}

test "AC-N1: all bands at 0dB = unity gain" {
    const sr: f32 = 44100.0;
    var eq = EQ.init(sr);
    // All gains default to 0dB

    // Process a signal through
    const num_samples = 4096;
    var max_diff: f32 = 0.0;

    var phase: f32 = 0.0;
    // Warmup: let filter settle
    for (0..2048) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        _ = eq.process_sample(input);
        phase += 440.0 / sr;
        if (phase >= 1.0) phase -= 1.0;
    }

    // Measure difference
    for (0..num_samples) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        const output = eq.process_sample(input);
        const diff = @abs(output - input);
        if (diff > max_diff) max_diff = diff;
        phase += 440.0 / sr;
        if (phase >= 1.0) phase -= 1.0;
    }

    // At 0dB, output should be very close to input
    try std.testing.expect(max_diff < 0.01);
}

test "AC-N2: a band is the state variable filter of WP-016" {
    // The same filter with the same two parameters, sample for sample: what
    // a band puts out is its mix of the input, the bandpass and the lowpass
    // of filter.zig (taken back by the level compensation that one has for
    // voices). For a matched band and for a transformed one.
    for ([_]f32{ 48000.0, 20000.0 }) |sample_rate| {
        var eq = EQ.init(sample_rate);
        const band: usize = 7;
        try std.testing.expectEqual(sample_rate == 48000.0, eq.place[band].matched);
        eq.set_band(band, 9.0);
        eq.arrive();
        const g = eq.a2[band] / eq.a1[band];
        const k = (1.0 / eq.a1[band] - 1.0) / g - g;
        const coeffs = filter.SvfCoeffs{ .a1 = eq.a1[band], .a2 = eq.a2[band], .a3 = eq.a3[band], .k = k, .g = g };
        const voice_comp = 1.0 + (2.0 - k) * 0.15;
        var band_z = [2]f64{ 0, 0 };
        var low_z = [2]f64{ 0, 0 };
        var rng = std.Random.DefaultPrng.init(7);
        for (0..2000) |_| {
            const input = rng.random().float(f32) * 2.0 - 1.0;
            const bandpass = filter.process_sample(input, &band_z[0], &band_z[1], coeffs, .bp) / voice_comp;
            const lowpass = filter.process_sample(input, &low_z[0], &low_z[1], coeffs, .lp) / voice_comp;
            const expected = eq.m0[band] * input + eq.m1[band] * bandpass + eq.m2[band] * lowpass;
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(expected)), eq.process_sample(input), 2e-5);
        }
    }
}

test "no NaN/Inf with extreme gains" {
    var eq = EQ.init(44100.0);
    // Set extreme gains
    for (0..NUM_BANDS) |b| {
        eq.set_band(b, if (b % 2 == 0) 12.0 else -12.0);
    }

    var phase: f32 = 0.0;
    for (0..4096) |_| {
        const input = @sin(2.0 * std.math.pi * phase);
        const output = eq.process_sample(input);
        try std.testing.expect(!std.math.isNan(output));
        try std.testing.expect(!std.math.isInf(output));
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
}

test "process_block matches sample loop" {
    var eq_block = EQ.init(44100.0);
    var eq_sample = EQ.init(44100.0);
    eq_block.set_band(2, 6.0);
    eq_sample.set_band(2, 6.0);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    var out_block: [BLOCK_SIZE]f32 = undefined;
    eq_block.process_block(&input, &out_block);

    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = eq_sample.process_sample(s);
    }

    for (out_block, out_sample) |b, s| {
        try std.testing.expectEqual(b, s);
    }
}

test "reset clears filter state" {
    var eq = EQ.init(44100.0);
    eq.set_band(0, 12.0);

    // Feed signal
    for (0..100) |_| {
        _ = eq.process_sample(1.0);
    }

    // State should be non-zero
    var has_state = false;
    for (eq.z1) |z| {
        if (z != 0.0) has_state = true;
    }
    try std.testing.expect(has_state);

    // Reset
    eq.reset();

    for (eq.z1) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
    for (eq.z2) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
}

test "a gain set under a tone glides there: no step, and the response it arrives at is the one set" {
    // A sine in the middle of the 1 kHz band. Between two values in use the
    // band used to jump, by the change of the gain times the tone from one
    // sample to the next. A step is a bend; the sharpest bend of
    // the loudest steady state is the measure.
    const sample_rate: f32 = 48000.0;
    var eq = EQ.init(sample_rate);
    const turn = 2.0 * std.math.pi * 1000.0 / sample_rate;
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    var moving: f32 = 0.0;
    var loudest: f32 = 0.0;
    var quietest: f32 = 0.0;
    eq.set_band(4, 12.0);
    for (0..5 * 4800) |n| {
        if (n == 2 * 4800) eq.set_band(4, -12.0);
        if (n == 3 * 4800) eq.set_band(4, 6.0);
        if (n == 4 * 4800) eq.set_band(4, 0.0);
        const out = eq.process_sample(0.2 * @sin(turn * @as(f32, @floatFromInt(n))));
        const bend = @abs(out - 2.0 * last[0] + last[1]);
        last[1] = last[0];
        last[0] = out;
        if (n >= 4800 and n < 2 * 4800) {
            steady = @max(steady, bend);
            loudest = @max(loudest, @abs(out));
        }
        if (n >= 2 * 4800) moving = @max(moving, bend);
        if (n >= 3 * 4800 - 480 and n < 3 * 4800) quietest = @max(quietest, @abs(out));
    }
    const up_db = 20.0 * @log10(loudest / 0.2);
    const down_db = 20.0 * @log10(quietest / 0.2);
    std.debug.print("\n[WP-046] EQ gain under a 1 kHz sine: sharpest bend {d:.5} moving, {d:.5} steady at +12 dB; arrived at {d:.2} dB and {d:.2} dB\n", .{ moving, steady, up_db, down_db });
    try std.testing.expect(moving <= steady * 1.05);
    // Where it arrives is the gain that was set.
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), up_db, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, -12.0), down_db, 0.1);
    // Back at 0 dB and arrived, the band is out of the signal.
    try std.testing.expect(eq.is_flat());
    try std.testing.expectEqual(@as(f32, 0.37), eq.process_sample(0.37));
}

/// Level in dB a sine at `freq` leaves the EQ with, against the level it went in with.
fn response_db(eq: *EQ, freq: f32, sample_rate: f32) f32 {
    var probe = eq.*;
    probe.reset();
    const count = 16384;
    var input: [count]f32 = undefined;
    var output: [count]f32 = undefined;
    const turn = 2.0 * std.math.pi * freq / sample_rate;
    for (&input, &output, 0..) |*in, *out, n| {
        in.* = 0.25 * @sin(turn * @as(f32, @floatFromInt(n)));
        out.* = probe.process_sample(in.*);
    }
    return 20.0 * @log10(goertzel_magnitude(output[8192..], freq, sample_rate) / goertzel_magnitude(input[8192..], freq, sample_rate));
}

test "in the middle of a band the gain is the gain that is set" {
    // Every band, boost and cut, at both common sample rates. (Before, a
    // band set to +12 dB did +15.6 dB, and one set to -6 dB did -15.9 dB.)
    var worst: f32 = 0.0;
    for ([_]f32{ 44100.0, 48000.0 }) |sample_rate| {
        for (0..NUM_BANDS) |band| {
            for ([_]f32{ -12.0, -6.0, -3.0, 3.0, 6.0, 12.0 }) |set_db| {
                var eq = EQ.init(sample_rate);
                eq.set_band(band, set_db);
                eq.arrive();
                const is_db = response_db(&eq, BAND_FREQS[band], sample_rate);
                worst = @max(worst, @abs(is_db - set_db));
                try std.testing.expectApproxEqAbs(set_db, is_db, 0.02);
            }
        }
    }
    std.debug.print("\n[WP-046] EQ: gain in the middle of a band off what is set by {d:.4} dB at most (8 bands, 6 gains, 2 sample rates)\n", .{worst});
}

test "a cut is the inverse of the boost: both in a row are the signal itself" {
    // Noise through an EQ with every band up and one with every band down
    // by the same. The two are inverse filters, also sample for sample.
    var up = EQ.init(48000.0);
    var down = EQ.init(48000.0);
    const gains = [NUM_BANDS]f32{ 12.0, 4.5, 9.0, 3.0, 12.0, 7.5, 6.0, 10.0 };
    for (gains, 0..) |gain_db, band| {
        up.set_band(band, gain_db);
        down.set_band(band, -gain_db);
    }
    up.arrive();
    down.arrive();
    var rng = std.Random.DefaultPrng.init(11);
    var worst: f32 = 0.0;
    var changed: f32 = 0.0;
    for (0..48000) |_| {
        const input = 0.1 * (rng.random().float(f32) * 2.0 - 1.0);
        const lifted = up.process_sample(input);
        changed = @max(changed, @abs(lifted - input));
        worst = @max(worst, @abs(down.process_sample(lifted) - input));
    }
    std.debug.print("\n[WP-046] EQ: boost then the same cut is off the signal by {e:.2} at most (the boost alone changes it by {d:.3})\n", .{ worst, changed });
    try std.testing.expect(changed > 0.1);
    try std.testing.expect(worst < 1e-5);
}

/// The analog bell a band is meant to be: its gain in dB at `freq`.
fn analog_db(freq: f64, peak_hz: f64, gain_db: f64) f64 {
    const gain = std.math.pow(f64, 10.0, gain_db / 20.0);
    const u = (freq / peak_hz) * (freq / peak_hz);
    const q2 = BAND_Q * BAND_Q;
    const gap = (1.0 - u) * (1.0 - u);
    return 10.0 * @log10((gap + gain / q2 * u) / (gap + u / (gain * q2)));
}

/// The gain in dB of one band of `eq` at `freq`, from the filter it runs:
/// out = m0 in + m1 bandpass + m2 lowpass, with s = j tan(w/2) / g.
fn band_db(eq: *const EQ, band: usize, freq: f64) f64 {
    const g = eq.a2[band] / eq.a1[band];
    const k = (1.0 / eq.a1[band] - 1.0) / g - g;
    const s = @tan(std.math.pi * freq / @as(f64, eq.sample_rate)) / g;
    // numerator (m0 (1 - s²) + m2) + j s (m0 k + m1), denominator (1 - s²) + j s k
    const real = eq.m0[band] * (1.0 - s * s) + eq.m2[band];
    const imag = s * (eq.m0[band] * k + eq.m1[band]);
    const below_real = 1.0 - s * s;
    const below_imag = s * k;
    return 10.0 * @log10((real * real + imag * imag) / (below_real * below_real + below_imag * below_imag));
}

test "the gain read off the filter is the gain a sine comes out with" {
    // The two tests after this one read the response off the coefficients.
    // That this is the response of the filter that runs: sines through it.
    var eq = EQ.init(48000.0);
    eq.set_band(7, 12.0);
    eq.arrive();
    for ([_]f32{ 1000.0, 7000.0, 12000.0, 16000.0, 19000.0 }) |freq| {
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(band_db(&eq, 7, freq))), response_db(&eq, freq, 48000.0), 0.002);
    }
}

test "a band is the analog bell up to 20 kHz, at every sample rate" {
    // The largest distance in dB between a band and the analog bell, 20 Hz
    // to 20 kHz, over all bands and gains from -12 to +12 dB. Next to it
    // what the bilinear transform of the same bell is off by.
    const rates = [_]f32{ 44100.0, 48000.0, 96000.0 };
    const allowed = [_]f64{ 0.25, 0.16, 0.01 };
    for (rates, allowed) |sample_rate, limit| {
        var worst: f64 = 0.0;
        var worst_transformed: f64 = 0.0;
        for (0..NUM_BANDS) |band| {
            var eq = EQ.init(sample_rate);
            try std.testing.expect(eq.place[band].matched);
            const peak_hz: f64 = BAND_FREQS[band];
            var step: i32 = -24;
            while (step <= 24) : (step += 1) {
                if (step == 0) continue;
                const gain_db: f32 = 0.5 * @as(f32, @floatFromInt(step));
                eq.set_band(band, gain_db);
                eq.arrive();
                var point: usize = 0;
                while (point <= 300) : (point += 1) {
                    const freq = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / 300.0);
                    const should = analog_db(freq, peak_hz, gain_db);
                    worst = @max(worst, @abs(band_db(&eq, band, freq) - should));
                    // The same bell through the bilinear transform: the analog
                    // one, read at the warped frequency.
                    const warped = peak_hz * @tan(std.math.pi * freq / @as(f64, sample_rate)) / @tan(std.math.pi * peak_hz / @as(f64, sample_rate));
                    worst_transformed = @max(worst_transformed, @abs(analog_db(warped, peak_hz, gain_db) - should));
                }
                // At DC the gain is 1, whatever the band does elsewhere.
                try std.testing.expectApproxEqAbs(@as(f64, 0.0), band_db(&eq, band, 1.0e-3), 1e-6);
            }
        }
        std.debug.print("\n[WP-046] EQ at {d:.0} Hz: a band is off the analog bell by {d:.4} dB at most (the bilinear transform: {d:.2} dB)\n", .{ sample_rate, worst, worst_transformed });
        try std.testing.expect(worst <= limit);
    }
}

test "a setting is the same EQ at 44.1, 48 and 96 kHz" {
    var worst: f64 = 0.0;
    for (0..NUM_BANDS) |band| {
        for ([_]f32{ -12.0, -6.0, 6.0, 12.0 }) |gain_db| {
            var low = EQ.init(44100.0);
            var mid = EQ.init(48000.0);
            var high = EQ.init(96000.0);
            for ([_]*EQ{ &low, &mid, &high }) |eq| {
                eq.set_band(band, gain_db);
                eq.arrive();
            }
            var point: usize = 0;
            while (point <= 300) : (point += 1) {
                const freq = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / 300.0);
                const a = band_db(&low, band, freq);
                const b = band_db(&mid, band, freq);
                const c = band_db(&high, band, freq);
                worst = @max(worst, @max(@max(a, b), c) - @min(@min(a, b), c));
            }
        }
    }
    std.debug.print("\n[WP-046] EQ: the same setting at 44.1, 48 and 96 kHz differs by {d:.4} dB at most, 20 Hz to 20 kHz\n", .{worst});
    try std.testing.expect(worst <= 0.25);
}

test "every sample rate gives a filter that holds: gains thrown about under noise" {
    // Whatever the sample rate, each band is matched or transformed, and
    // either way a filter with its poles inside the unit circle. Then the
    // hardest use: every band sent to a new gain every few samples.
    for ([_]f32{ 8000.0, 22050.0, 32000.0, 44100.0, 48000.0, 88200.0, 96000.0, 192000.0 }) |sample_rate| {
        var eq = EQ.init(sample_rate);
        var rng = std.Random.DefaultPrng.init(@intFromFloat(sample_rate));
        var loudest: f32 = 0.0;
        for (0..40000) |n| {
            if (n % 7 == 0) {
                const band = rng.random().uintLessThan(usize, NUM_BANDS);
                eq.set_band(band, rng.random().float(f32) * 24.0 - 12.0);
            }
            const out = eq.process_sample(rng.random().float(f32) * 2.0 - 1.0);
            try std.testing.expect(std.math.isFinite(out));
            loudest = @max(loudest, @abs(out));
            inline for (0..NUM_BANDS) |b| {
                // Poles inside the unit circle: both parameters positive.
                const g = eq.a2[b] / eq.a1[b];
                try std.testing.expect(g > 0.0 and (1.0 / eq.a1[b] - 1.0) / g - g > 0.0);
            }
        }
        // Eight bands at +12 dB at most: no more than their gains multiplied.
        try std.testing.expect(loudest < 4096.0);
    }
}

test "arrive: at the set gain at once" {
    var eq = EQ.init(48000.0);
    eq.set_band(2, 6.0);
    try std.testing.expect(!eq.is_flat());
    try std.testing.expectEqual(@as(f64, 1.0), eq.gain[2]);
    eq.arrive();
    try std.testing.expectApproxEqAbs(@as(f64, 1.99526), eq.gain[2], 1e-4);
    eq.set_band(2, 0.0);
    try std.testing.expect(!eq.is_flat());
    eq.arrive();
    try std.testing.expect(eq.is_flat());
}

test "set_band clamps gain to ±12dB" {
    var eq = EQ.init(44100.0);

    eq.set_band(0, 20.0);
    try std.testing.expectEqual(@as(f32, 12.0), eq.gains_db[0]);

    eq.set_band(0, -20.0);
    try std.testing.expectEqual(@as(f32, -12.0), eq.gains_db[0]);

    // Out of range index: no crash
    eq.set_band(8, 6.0);
    eq.set_band(100, 6.0);
}

test "benchmark: EQ 8 bands 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eq = EQ.init(44100.0);
    // Set some gains for realistic workload
    eq.set_band(0, 3.0);
    eq.set_band(2, -2.0);
    eq.set_band(4, 6.0);
    eq.set_band(7, -3.0);

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var output: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| eq.process_block(&input, &output);

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        eq.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    // Release: twice what the appliance needs with four bands in use
    // (one core: 1021 to 1340 ns in five of six runs, 2082 ns in one;
    // 1530 to 1594 ns before the bands had a filter of their own).
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 220_000,
        .ReleaseSafe => 120_000,
        .ReleaseFast, .ReleaseSmall => 3_000,
    };
    std.debug.print("\n[WP-046] EQ 8-band: {}ns/block, {}ns/band (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        ns_per_block / NUM_BANDS,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: EQ with every gain on its way, 128 samples" {
    // The dearest block there is: all eight bands in use and each of them
    // gliding, so every band works out its filter anew for every sample.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var eq = EQ.init(48000.0);
    var input: [BLOCK_SIZE]f32 = undefined;
    for (&input, 0..) |*s, n| s.* = @sin(2.0 * std.math.pi * 440.0 / 48000.0 * @as(f32, @floatFromInt(n)));
    var output: [BLOCK_SIZE]f32 = undefined;

    const iterations: u64 = if (strict) 100_000 else 500;
    var moving: u64 = 0;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |round| {
        // A new place to go to every block: no band ever arrives.
        const up = round % 2 == 0;
        inline for (0..NUM_BANDS) |b| eq.set_band(b, if (up == (b % 2 == 0)) 12.0 else -12.0);
        eq.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
        inline for (0..NUM_BANDS) |b| moving += @intFromBool(eq.gain[b] != eq.gain_target[b]);
    }
    const ns_per_block = timer.read() / iterations;
    try std.testing.expectEqual(iterations * NUM_BANDS, moving);

    // Release: twice what the appliance needs (one core, three runs: 15.1
    // to 29.5 us; five square roots and a few divisions for every band and
    // sample). A band costs this only while its gain is on the way, 70 ms
    // after it was set; at rest eight bands are 2 us.
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 2_000_000,
        .ReleaseSafe => 400_000,
        .ReleaseFast, .ReleaseSmall => 60_000,
    };
    std.debug.print("\n[WP-046] EQ, 8 bands gliding: {}ns/block (budget: {}ns, mode={s})\n", .{ ns_per_block, budget_ns, @tagName(builtin.mode) });
    try std.testing.expect(ns_per_block < budget_ns);
}
