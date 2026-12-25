const std = @import("std");
const builtin = @import("builtin");
const filter = @import("filter.zig");
const filter_track = @import("filter_track.zig");
const fast_math = @import("utilities/fast_math.zig");

// ── Formant Filter (WP-033) ─────────────────────────────────────────
// 5 parallel ZDF-SVF bandpass filters for vowel resonances (A/E/I/O/U).
// Each vowel has 5 characteristic formant frequencies (F1-F5).
// Based on the Cytomic SVF from WP-016 (f64 integrators).
// No heap allocation — all state is inline.

pub const BLOCK_SIZE: usize = filter.BLOCK_SIZE;
pub const NUM_BANDS: usize = 5;

pub const Vowel = enum(u3) { a = 0, e = 1, i = 2, o = 3, u = 4 };

/// Formant frequencies (Hz) and resonance values per vowel.
/// Source: Petersen & Barney (1952), standard acoustic phonetics data.
/// Each row: [F1, F2, F3, F4, F5]
pub const VOWEL_FORMANTS = [5][NUM_BANDS]f32{
    //        F1     F2      F3      F4      F5
    .{ 730, 1090, 2440, 3400, 4500 }, // A (open front)
    .{ 530, 1840, 2480, 3400, 4500 }, // E (mid front)
    .{ 270, 2290, 3010, 3400, 4500 }, // I (close front)
    .{ 570, 840, 2410, 3400, 4500 }, // O (mid back)
    .{ 300, 870, 2240, 3400, 4500 }, // U (close back)
};

/// The bandwidth of a formant in Hz grows with its frequency, as in speech
/// (about 50 Hz near 300 Hz, 100 Hz near 1 kHz, 175 Hz near 2.5 kHz) (#529).
/// The bands had a fixed Q of up to 33 instead: 22 Hz wide at 730 Hz,
/// narrower than the spacing of the overtones of a voice, so whether one fell
/// on the peak depended on the note, and neighbouring notes differed by up to
/// 11 dB. A fixed width in Hz in turn made the low F1 of U and I too wide to
/// stand out.
pub fn bandwidth_hz(freq: f32) f32 {
    return std.math.clamp(50.0 + 0.05 * freq, 50.0, 300.0);
}

/// The damping (k = 2 - 2r) the bands had before #529. VOWEL_GAINS were set
/// by ear against it; a band keeps the power it had with it (the power of a
/// band-pass goes with 1/k), so the vowels keep their balance and level.
const REFERENCE_K = [NUM_BANDS]f64{ 0.03, 0.04, 0.06, 0.14, 0.2 };

/// The SVF of a formant at `freq`, as wide as `bandwidth_hz` says.
pub fn band_coeffs(freq: f32, sample_rate: f32) filter.SvfCoeffs {
    return band_coeffs_wide(freq, 1.0, sample_rate);
}

/// The SVF of a formant at `freq`, `width` times as wide as `bandwidth_hz`
/// says (1 as sung).
pub fn band_coeffs_wide(freq: f32, width: f32, sample_rate: f32) filter.SvfCoeffs {
    return band_coeffs_hz(freq, bandwidth_hz(freq) * width, sample_rate);
}

/// The SVF of a formant at `freq`, `bandwidth` Hz wide.
pub fn band_coeffs_hz(freq: f32, bandwidth: f32, sample_rate: f32) filter.SvfCoeffs {
    const r = std.math.clamp(1.0 - bandwidth / (2.0 * freq), 0.0, 0.995);
    return filter.make_coeffs(freq, r, sample_rate);
}

// -- The formant filter of the voice (filter type 3) ----------------------
//
// Its three controls are the usual ones of a formant filter: the morph
// is the vowel, the cutoff where the formants stand, the resonance how
// sharp they are. Before, up to version 2 of the preset file and schema 3
// of the plugin's state, the resonance was the vowel (plus 0.15 of the
// morph) and the cutoff did nothing: a "resonance" that changes the
// vowel surprises, and nothing moved the formants (WP-513, the Vocal Stab).

/// The cutoff at which the formants stand as sung (VOWEL_FORMANTS).
pub const PLACE_REF_HZ: f32 = 1000.0;

/// How far the formants move for a cutoff: by a third of its octaves, so
/// the cutoff's 20 Hz to 20 kHz moves them from 1.9 octaves down to 1.4 up
/// (a man's tract to a child's is about half an octave), and an envelope or
/// an LFO on the cutoff moves them by a third of what it moves a cutoff.
pub fn place_ratio(cutoff: f32) f32 {
    return std.math.cbrt(std.math.clamp(cutoff, 20.0, 20000.0) / PLACE_REF_HZ);
}

/// The formants' width for a resonance: as sung at 0, a quarter of it at 1
/// (two octaves narrower: from about 90 Hz at 730 Hz to 22, where the old
/// fixed Q stood, WP-529).
pub fn width_ratio(reso: f32) f32 {
    return std.math.exp2(-2.0 * std.math.clamp(reso, 0.0, 1.0));
}

/// A sound from before the morph was the vowel, with this filter, its values
/// (indexed by parameter id) brought to the controls of now so it sounds
/// as it did: the vowel was the resonance plus 0.15 of the morph, and
/// becomes the morph; the resonance is as sung (0, the width the bands had
/// then); and the cutoff, its key tracking and its envelope, which moved
/// nothing then, leave the formants where they stood (1000 Hz in Hz, the
/// parameter's own unit, not normalised; tracking 0; envelope 0 octaves).
/// The matrix's slots are values too (source, target, amount each): one
/// onto the resonance moved the vowel by half its amount and goes to the
/// morph with that half; one onto the cutoff moved nothing and gets the
/// amount 0. Other filter types are left as they are. One function for
/// the plugin's state (preset_migration) and the preset files
/// (presets/format.zig); `ids` names the places.
pub const LegacyIds = struct {
    filter_type: usize,
    cutoff: usize,
    resonance: usize,
    morph: usize,
    keytrack: usize,
    fenv_amount: usize,
    matrix_base: usize,
    matrix_stride: usize,
    matrix_slots: usize,
};

pub const FILTER_TYPE_FORMANT: f32 = 3.0;
pub const MATRIX_CUTOFF: f32 = 0.0;
pub const MATRIX_RESONANCE: f32 = 1.0;
/// The matrix's target for the filter's morph (engine.zig MOD_TARGET_MORPH).
pub const MATRIX_MORPH: f32 = 6.0;

pub fn migrate_legacy(comptime T: type, values: []T, ids: LegacyIds) void {
    if (@round(values[ids.filter_type]) != FILTER_TYPE_FORMANT) return;
    const reso: f32 = @floatCast(values[ids.resonance]);
    const morph: f32 = @floatCast(values[ids.morph]);
    values[ids.morph] = @floatCast(legacy_vowel(reso, morph));
    values[ids.resonance] = 0.0;
    values[ids.cutoff] = PLACE_REF_HZ;
    values[ids.keytrack] = 0.0;
    values[ids.fenv_amount] = 0.0;
    for (0..ids.matrix_slots) |slot| {
        const at = ids.matrix_base + slot * ids.matrix_stride;
        const target = @round(values[at + 1]);
        if (target == MATRIX_RESONANCE) {
            values[at + 1] = MATRIX_MORPH;
            values[at + 2] *= 0.5;
        } else if (target == MATRIX_CUTOFF) {
            values[at + 2] = 0.0;
        }
    }
}

/// The vowel such a sound played: its resonance plus 0.15
/// of its morph (engine.zig of then).
pub fn legacy_vowel(reso: f32, morph: f32) f32 {
    return std.math.clamp(reso + morph * 0.15, 0.0, 1.0);
}

/// The factor that keeps the power of band `b` with these coefficients.
pub fn band_level(b: usize, coeffs: filter.SvfCoeffs) f32 {
    return @floatCast(@sqrt(coeffs.k / REFERENCE_K[b]));
}

/// Per-vowel gain weights for formant bands [F1, F2, F3, F4, F5].
/// Goal: F1 dominates, F2 clear secondary, F3-F5 minimal.
/// Gains scaled to avoid clipping with any input waveform (noise, saw, square).
/// Previous 10x was too hot — caused audible clipping/crackling.
pub const VOWEL_GAINS = [5][NUM_BANDS]f32{
    .{ 4.0, 2.0, 0.5, 0.03, 0.01 }, // A: F1@730 dominant, F2@1090 clear
    .{ 1.5, 2.0, 0.5, 0.03, 0.01 }, // E: F2@1840 dominant — reduced to prevent clip
    .{ 1.2, 1.8, 0.6, 0.03, 0.01 }, // I: F2@2290 dominant — reduced to prevent clip
    .{ 3.5, 1.5, 0.4, 0.03, 0.01 }, // O: F1@570 dominant, F2@840
    .{ 3.0, 1.0, 0.3, 0.03, 0.01 }, // U: F1@300 dominant, F2@870 subtle
};

/// The controls of the voice's formant filter at one sample: the morph (the
/// vowel), the cutoff in Hz with its tracking (the place), the resonance (the
/// width).
const Controls = struct { morph: f32, hz: f32, reso: f32 };

/// The controls over a stretch, a value a sample; `ratio` is the cutoff's
/// tracking.
pub const Path = struct { morph: []const f32, cutoff: []const f32, ratio: f32, reso: []const f32 };

const LANES = 8;
/// A value for each band; the lanes past the last band carry nothing.
const Row = @Vector(LANES, f32);

fn row(x: f32) Row {
    return @splat(x);
}

fn table(comptime of: [5][NUM_BANDS]f32, comptime logs: bool, comptime rest: f32) [5]Row {
    var rows: [5]Row = undefined;
    for (of, &rows) |values, *out| {
        var lanes = [_]f32{rest} ** LANES;
        for (values, lanes[0..NUM_BANDS]) |x, *l| l.* = if (logs) @log2(x) else x;
        out.* = lanes;
    }
    return rows;
}

const LOG2_FORMANTS = table(VOWEL_FORMANTS, true, 10.0);
const GAIN_ROWS = table(VOWEL_GAINS, false, 0.0);
const REFERENCE_ROW: Row = blk: {
    var lanes = [_]f32{1.0} ** LANES;
    for (REFERENCE_K, lanes[0..NUM_BANDS]) |k, *l| l.* = @floatCast(1.0 / k);
    break :blk lanes;
};

/// What a voice's formant filter is over a block, for both its channels.
/// Where its controls move, a set of coefficients for every sample, as the
/// SVF has them (`set_shape` in single precision, the bands side by side):
/// set once a block they stepped, and an LFO on the cutoff left 39.5 dB
/// under a sine beside it at the block rate.
pub const Track = struct {
    /// The controls at the end, and whether they stood there all along.
    end: Controls = .{ .morph = 0.0, .hz = 0.0, .reso = 0.0 },
    still: bool = true,
    g: [BLOCK_SIZE]Row = undefined,
    a1: [BLOCK_SIZE]Row = undefined,
    level: [BLOCK_SIZE]Row = undefined,

    pub fn set(self: *Track, path: Path, sample_rate: f32) void {
        const n = path.morph.len;
        self.end = .{ .morph = path.morph[n - 1], .hz = path.cutoff[n - 1] * path.ratio, .reso = path.reso[n - 1] };
        self.still = std.mem.allEqual(f32, path.morph, path.morph[n - 1]) and
            std.mem.allEqual(f32, path.cutoff, path.cutoff[n - 1]) and
            std.mem.allEqual(f32, path.reso, path.reso[n - 1]);
        if (self.still) return;
        const top = 0.45 * sample_rate;
        const w: f32 = @floatCast(std.math.pi / @as(f64, sample_rate));
        for (path.morph, path.cutoff, path.reso, self.g[0..n], self.a1[0..n], self.level[0..n]) |morph, cutoff, reso, *g, *a1, *level| {
            const at = std.math.clamp(morph, 0.0, 1.0) * 4.0;
            const lo: usize = @min(3, @as(usize, @intFromFloat(at)));
            const frac = row(at - @as(f32, @floatFromInt(lo)));
            const sung = fast_math.exp2_v(LANES, LOG2_FORMANTS[lo] + frac * (LOG2_FORMANTS[lo + 1] - LOG2_FORMANTS[lo]));
            const place = fast_math.exp2(fast_math.log2(std.math.clamp(cutoff * path.ratio, 20.0, 20000.0) / PLACE_REF_HZ) / 3.0);
            const width = fast_math.exp2(-2.0 * std.math.clamp(reso, 0.0, 1.0));
            const freq = @min(row(top), sung * row(place));
            const bandwidth = @min(row(300.0), @max(row(50.0), row(50.0) + row(0.05) * sung)) * row(place * width);
            const k = @min(row(2.0), @max(row(0.01), bandwidth / freq));
            g.* = filter_track.tan_n(LANES, @max(row(20.0), freq) * row(w));
            a1.* = row(1.0) / (row(1.0) + g.* * (g.* + k));
            const gains = GAIN_ROWS[lo] + frac * (GAIN_ROWS[lo + 1] - GAIN_ROWS[lo]);
            // Not @reduce(.Max): Zig 0.15.2's own x86 backend (debug builds)
            // gives a wrong lane of eight f32 when the vector is read again.
            const g_of: [LANES]f32 = gains;
            const output_gain = 0.7 / @sqrt(@max(g_of[0], g_of[1], g_of[2], g_of[3], g_of[4], 1.0));
            // The last factor is what filter.process_sample lifts a band-pass by.
            level.* = gains * row(output_gain) * @sqrt(k * REFERENCE_ROW) * (row(1.0) + (row(2.0) - k) * row(0.15));
        }
    }
};

pub const FormantFilter = struct {
    const Self = @This();

    z1: [NUM_BANDS]f64,
    z2: [NUM_BANDS]f64,
    coeffs: [NUM_BANDS]filter.SvfCoeffs,
    gains: [NUM_BANDS]f32,
    output_gain: f32,
    current_vowel: Vowel,
    sample_rate: f32,
    /// What the coefficients stand for (`run`), null when set otherwise.
    controls: ?Controls = null,

    /// What sounded in the middle goes on at two sides: this one is the left
    /// from here on, `right` the other, each as loud as its side is.
    pub fn part(self: *Self, right: *Self, to_left: f32, to_right: f32) void {
        right.* = self.*;
        inline for (.{ self, right }, .{ to_left, to_right }) |side, gain| {
            for (&side.z1, &side.z2) |*a, *b| {
                a.* *= gain;
                b.* *= gain;
            }
        }
    }

    /// Initialize with default vowel "A".
    pub fn init(sample_rate: f32) Self {
        var self: Self = .{
            .z1 = .{0.0} ** NUM_BANDS,
            .z2 = .{0.0} ** NUM_BANDS,
            .coeffs = undefined,
            .gains = .{1.0} ** NUM_BANDS,
            .output_gain = 1.0,
            .current_vowel = .a,
            .sample_rate = sample_rate,
        };
        self.set_vowel(.a);
        return self;
    }

    /// Set vowel and recalculate all band coefficients + gains.
    pub fn set_vowel(self: *Self, vowel: Vowel) void {
        self.controls = null;
        self.current_vowel = vowel;
        const vi = @intFromEnum(vowel);
        const freqs = VOWEL_FORMANTS[vi];
        for (0..NUM_BANDS) |b| {
            self.coeffs[b] = band_coeffs(freqs[b], self.sample_rate);
            self.gains[b] = VOWEL_GAINS[vi][b];
        }
        // Output gain: keep formant peaks prominent without clipping.
        // High-Q bandpasses already attenuate most signal → need gain boost.
        // Scale by 1/sqrt(max_gain) — gentler than 1/sqrt(sum), preserves peak ratios.
        var max_gain: f32 = 0.0;
        for (0..NUM_BANDS) |b| {
            if (self.gains[b] > max_gain) max_gain = self.gains[b];
        }
        self.output_gain = 0.7 / @sqrt(@max(max_gain, 1.0));
        for (0..NUM_BANDS) |b| self.gains[b] *= band_level(b, self.coeffs[b]);
    }

    /// Continuous vowel morphing: morph 0-1 maps to A(0)-E(0.25)-I(0.5)-O(0.75)-U(1.0).
    /// Interpolates formant frequencies between adjacent vowels for smooth transitions.
    /// Coefficients are recalculated per call — use once per block, not per sample.
    pub fn set_vowel_morph(self: *Self, morph: f32) void {
        self.set_shape(morph, 1.0, 1.0);
    }

    /// The vowel (`morph`, as set_vowel_morph), every formant `place` times
    /// its sung frequency (place_ratio of a cutoff), `width` times as wide
    /// (width_ratio of a resonance). A formant stays below 0.45 of the rate.
    pub fn set_shape(self: *Self, morph: f32, place: f32, width: f32) void {
        self.controls = null;
        const m = std.math.clamp(morph, 0.0, 1.0);
        const top: f64 = 0.45 * @as(f64, self.sample_rate);
        const idx = m * 4.0; // 0→0, 0.25→1, 0.5→2, 0.75→3, 1.0→4
        const lo: usize = @intFromFloat(@min(4.0, @floor(idx)));
        const hi: usize = @min(4, lo + 1);
        const frac = idx - @as(f32, @floatFromInt(lo));

        var max_gain: f32 = 0.0;
        for (0..NUM_BANDS) |b| {
            const freq_lo = VOWEL_FORMANTS[lo][b];
            const freq_hi = VOWEL_FORMANTS[hi][b];
            // Log-space interpolation: perceptually linear, avoids "schmierig" transitions
            const log_lo = @log(@as(f64, freq_lo));
            const log_hi = @log(@as(f64, freq_hi));
            const sung = @exp(log_lo * (1.0 - @as(f64, frac)) + log_hi * @as(f64, frac));
            const freq: f32 = @floatCast(if (place == 1.0) sung else @min(top, sung * place));
            // As wide as sung times the place: the whole vowel scaled in
            // frequency, as a shorter or longer tract scales its
            // resonances and their bandwidths alike. The width of speech's
            // law at the moved frequency (bandwidth_hz(freq)) changed each
            // formant's Q with the place: F1 of A at 1/Q 0.159 at a cutoff
            // of 250 Hz, 0.119 at 1 kHz, 0.093 at 4 kHz, so the
            // neighbours' pull on the sum's peaks changed with it and they
            // stood up to 7.6 ct off the ratio, each band alone within
            // 0.4 ct of it (WP-513).
            const sung_width = bandwidth_hz(@floatCast(sung)) * place;
            self.coeffs[b] = band_coeffs_hz(freq, sung_width * width, self.sample_rate);
            // Interpolate gains between vowels
            self.gains[b] = VOWEL_GAINS[lo][b] * (1.0 - frac) + VOWEL_GAINS[hi][b] * frac;
            if (self.gains[b] > max_gain) max_gain = self.gains[b];
        }
        self.output_gain = 0.7 / @sqrt(@max(max_gain, 1.0));
        for (0..NUM_BANDS) |b| self.gains[b] *= band_level(b, self.coeffs[b]);
    }

    /// Process a single sample through all 5 parallel bandpass filters.
    pub inline fn process_sample(self: *Self, input: f32) f32 {
        var sum: f32 = 0.0;
        inline for (0..NUM_BANDS) |b| {
            const bp = filter.process_sample(input, &self.z1[b], &self.z2[b], self.coeffs[b], .bp);
            sum += bp * self.gains[b];
        }
        sum *= self.output_gain;
        return if (@abs(sum) < 1e-15) 0.0 else sum;
    }

    /// `in` times `gain` through the filter as `track` has it. Where its
    /// controls stand still nothing is worked out but the samples.
    pub fn run(self: *Self, in: []const f32, out: []f32, gain: f32, track: *const Track) void {
        if (track.still) {
            if (self.controls == null or !std.meta.eql(self.controls.?, track.end)) {
                self.set_shape(track.end.morph, place_ratio(track.end.hz), width_ratio(track.end.reso));
                self.controls = track.end;
            }
            for (in, out) |x, *y| y.* = self.process_sample(x * gain);
            return;
        }
        self.controls = null;
        const Wide = @Vector(LANES, f64);
        var z: [2][LANES]f64 = .{[_]f64{0.0} ** LANES} ** 2;
        z[0][0..NUM_BANDS].* = self.z1;
        z[1][0..NUM_BANDS].* = self.z2;
        var z1: Wide = z[0];
        var z2: Wide = z[1];
        for (in, out, track.g[0..in.len], track.a1[0..in.len], track.level[0..in.len]) |x, *y, g_row, a1_row, level| {
            // filter.process_sample as a band-pass, the bands side by side.
            const g: Wide = @floatCast(g_row);
            const a1: Wide = @floatCast(a1_row);
            const a2 = g * a1;
            const v3 = @as(Wide, @splat(@as(f64, x * gain))) - z2;
            const v1 = a1 * z1 + a2 * v3;
            const v2 = z2 + a2 * z1 + g * a2 * v3;
            z1 = v1 + v1 - z1;
            z2 = v2 + v2 - z2;
            const sum: f32 = @floatCast(@reduce(.Add, v1 * @as(Wide, @floatCast(level))));
            y.* = if (@abs(sum) < 1e-15) 0.0 else sum;
        }
        z = .{ z1, z2 };
        self.z1 = z[0][0..NUM_BANDS].*;
        self.z2 = z[1][0..NUM_BANDS].*;
    }

    /// Process a block of BLOCK_SIZE samples.
    pub fn process_block(self: *Self, in_buf: *const [BLOCK_SIZE]f32, out_buf: *[BLOCK_SIZE]f32) void {
        for (in_buf, out_buf) |sample_in, *sample_out| {
            sample_out.* = self.process_sample(sample_in);
        }
    }

    /// Reset all filter state to zero.
    pub fn reset(self: *Self) void {
        self.z1 = .{0.0} ** NUM_BANDS;
        self.z2 = .{0.0} ** NUM_BANDS;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

/// Goertzel algorithm: compute magnitude of a specific frequency bin.
/// More efficient than FFT when only a few frequencies need checking.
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

test "AC-1: vowel A has formant peaks at F1≈730Hz and F2≈1090Hz" {
    const sr: f32 = 44100.0;
    var fmt = FormantFilter.init(sr);
    fmt.set_vowel(.a);

    // Generate white-ish noise (deterministic PRNG for reproducibility)
    const num_samples = 8192;
    var input: [num_samples]f32 = undefined;
    var output: [num_samples]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(42);
    const random = rng.random();
    for (&input) |*s| {
        s.* = random.float(f32) * 2.0 - 1.0;
    }

    // Process through formant filter
    for (input, &output) |s, *o| {
        o.* = fmt.process_sample(s);
    }

    // Measure magnitude at formant frequencies vs well-off-formant
    // Vowel A: F1=730, F2=1090, F3=2440, F4=3400, F5=4500
    // Off-freq at 150Hz (well below F1=730) where no formant exists
    const mag_f1 = goertzel_magnitude(&output, 730.0, sr);
    const mag_f2 = goertzel_magnitude(&output, 1090.0, sr);
    const mag_off = goertzel_magnitude(&output, 150.0, sr);

    // Formant peaks should be stronger than off-frequency
    try std.testing.expect(mag_f1 > mag_off);
    try std.testing.expect(mag_f2 > mag_off);
}

test "AC-2: no NaN for all 5 vowels" {
    const sr: f32 = 44100.0;

    const vowels = [_]Vowel{ .a, .e, .i, .o, .u };
    for (vowels) |vowel| {
        var fmt = FormantFilter.init(sr);
        fmt.set_vowel(vowel);

        var phase: f32 = 0.0;
        for (0..1000) |_| {
            const input = @sin(2.0 * std.math.pi * phase);
            const output = fmt.process_sample(input);
            try std.testing.expect(!std.math.isNan(output));
            try std.testing.expect(!std.math.isInf(output));
            phase += 440.0 / sr;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

test "AC-N1: silence in → silence out (no self-oscillation)" {
    var fmt = FormantFilter.init(44100.0);
    fmt.set_vowel(.a);

    for (0..512) |_| {
        const output = fmt.process_sample(0.0);
        try std.testing.expectEqual(@as(f32, 0.0), output);
    }
}

test "AC-N2: uses SVF from WP-016 (import verified at compile time)" {
    // This test verifies at compile time that filter.zig types are used.
    // If the import or types changed, this would fail to compile.
    const coeffs = filter.make_coeffs(1000.0, 0.5, 44100.0);
    var z1: f64 = 0;
    var z2: f64 = 0;
    const result = filter.process_sample(0.5, &z1, &z2, coeffs, .bp);
    try std.testing.expect(!std.math.isNan(result));
}

test "all vowels produce different spectral shapes" {
    const sr: f32 = 44100.0;
    const num_samples = 4096;

    // Generate deterministic noise
    var input: [num_samples]f32 = undefined;
    var rng = std.Random.DefaultPrng.init(42);
    const random = rng.random();
    for (&input) |*s| {
        s.* = random.float(f32) * 2.0 - 1.0;
    }

    // Measure F1 magnitude for each vowel
    var f1_mags: [5]f32 = undefined;
    const vowels = [_]Vowel{ .a, .e, .i, .o, .u };

    for (vowels, 0..) |vowel, vi| {
        var fmt = FormantFilter.init(sr);
        fmt.set_vowel(vowel);
        var output: [num_samples]f32 = undefined;
        for (input, &output) |s, *o| {
            o.* = fmt.process_sample(s);
        }
        f1_mags[vi] = goertzel_magnitude(&output, VOWEL_FORMANTS[@intFromEnum(vowel)][0], sr);
    }

    // Each vowel's F1 should produce measurable energy
    for (f1_mags) |mag| {
        try std.testing.expect(mag > 0.001);
    }
}

test "process_block matches sample loop" {
    var fmt_block = FormantFilter.init(44100.0);
    var fmt_sample = FormantFilter.init(44100.0);
    fmt_block.set_vowel(.e);
    fmt_sample.set_vowel(.e);

    // Generate input
    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }

    // Block processing
    var out_block: [BLOCK_SIZE]f32 = undefined;
    fmt_block.process_block(&input, &out_block);

    // Sample-by-sample processing
    var out_sample: [BLOCK_SIZE]f32 = undefined;
    for (input, &out_sample) |s, *o| {
        o.* = fmt_sample.process_sample(s);
    }

    // Must be identical
    for (out_block, out_sample) |b, s| {
        try std.testing.expectEqual(b, s);
    }
}

test "reset clears filter state" {
    var fmt = FormantFilter.init(44100.0);

    // Feed some signal
    for (0..100) |_| {
        _ = fmt.process_sample(1.0);
    }

    // State should be non-zero
    var has_state = false;
    for (fmt.z1) |z| {
        if (z != 0.0) has_state = true;
    }
    try std.testing.expect(has_state);

    // Reset
    fmt.reset();

    // All state should be zero
    for (fmt.z1) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
    for (fmt.z2) |z| try std.testing.expectEqual(@as(f64, 0.0), z);
}

test "benchmark: formant filter 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var fmt = FormantFilter.init(44100.0);
    fmt.set_vowel(.a);

    // Generate input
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
    for (0..warmup) |_| {
        fmt.process_block(&input, &output);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        fmt.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const elapsed_ns = timer.read();
    const ns_per_block = elapsed_ns / iterations;

    // Keep a strict release budget but allow realistic debug jitter on CI hosts.
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 120_000,
        .ReleaseSafe => 60_000,
        .ReleaseFast, .ReleaseSmall => 12_000,
    };
    std.debug.print("\n[WP-033] formant_filter 5xSVF: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "vowel morph=0.0 matches set_vowel(.a)" {
    const sr: f32 = 44100.0;
    var fmt_a = FormantFilter.init(sr);
    var fmt_m = FormantFilter.init(sr);
    fmt_a.set_vowel(.a);
    fmt_m.set_vowel_morph(0.0);
    // Coefficients should be identical
    for (0..NUM_BANDS) |b| {
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(fmt_a.coeffs[b].g)), @as(f32, @floatCast(fmt_m.coeffs[b].g)), 1e-6);
    }
}

test "vowel morph=1.0 matches set_vowel(.u)" {
    const sr: f32 = 44100.0;
    var fmt_u = FormantFilter.init(sr);
    var fmt_m = FormantFilter.init(sr);
    fmt_u.set_vowel(.u);
    fmt_m.set_vowel_morph(1.0);
    for (0..NUM_BANDS) |b| {
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(fmt_u.coeffs[b].g)), @as(f32, @floatCast(fmt_m.coeffs[b].g)), 1e-6);
    }
}

test "vowel morph=0.125 interpolates between A and E" {
    const sr: f32 = 44100.0;
    var fmt_a = FormantFilter.init(sr);
    var fmt_e = FormantFilter.init(sr);
    var fmt_m = FormantFilter.init(sr);
    fmt_a.set_vowel(.a);
    fmt_e.set_vowel(.e);
    fmt_m.set_vowel_morph(0.125); // midpoint between A(0) and E(0.25) = 0.5 interpolation
    // At morph=0.125: idx=0.5, lo=A, hi=E, frac=0.5
    // Expected: g should be between A and E for each band
    for (0..NUM_BANDS) |b| {
        const g_a: f64 = fmt_a.coeffs[b].g;
        const g_e: f64 = fmt_e.coeffs[b].g;
        const g_m: f64 = fmt_m.coeffs[b].g;
        const g_min = @min(g_a, g_e);
        const g_max = @max(g_a, g_e);
        // Morphed value should be between A and E (interpolated)
        try std.testing.expect(g_m >= g_min - 1e-6);
        try std.testing.expect(g_m <= g_max + 1e-6);
    }
}

/// The level in dB of a saw at `hz` through the bands as `fmt` has them,
/// measured after the bands have settled.
fn saw_level_db(fmt: *FormantFilter, hz: f32, sr: f32) f64 {
    fmt.reset();
    var phase: f32 = 0;
    var power: f64 = 0;
    const settle: usize = 12000;
    const measure: usize = 24000;
    for (0..settle + measure) |n| {
        const out = fmt.process_sample(2.0 * phase - 1.0);
        if (n >= settle) power += @as(f64, out) * out;
        phase += hz / sr;
        if (phase >= 1.0) phase -= 1.0;
    }
    return 10.0 * std.math.log10(power / @as(f64, measure));
}

test "formant: neighbouring notes differ little in level, the vowel keeps its loudness (#529)" {
    const sr: f32 = 48000.0;
    var now = FormantFilter.init(sr);
    now.set_vowel(.a);
    // The bands as they were: a fixed resonance each, the gains of the vowel.
    var before = FormantFilter.init(sr);
    before.set_vowel(.a);
    for (0..NUM_BANDS) |b| {
        before.coeffs[b] = filter.make_coeffs(VOWEL_FORMANTS[0][b], @floatCast(1.0 - REFERENCE_K[b] / 2.0), sr);
        before.gains[b] = VOWEL_GAINS[0][b];
    }
    var worst_now: f64 = 0;
    var worst_before: f64 = 0;
    var sum_now: f64 = 0;
    var sum_before: f64 = 0;
    var last_now: f64 = 0;
    var last_before: f64 = 0;
    // A2 to A3, semitone by semitone: the overtones walk across the formants.
    for (45..58) |note| {
        const hz: f32 = @floatCast(440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(note)) - 69.0) / 12.0));
        const l_now = saw_level_db(&now, hz, sr);
        const l_before = saw_level_db(&before, hz, sr);
        if (note > 45) {
            worst_now = @max(worst_now, @abs(l_now - last_now));
            worst_before = @max(worst_before, @abs(l_before - last_before));
        }
        last_now = l_now;
        last_before = l_before;
        sum_now += l_now;
        sum_before += l_before;
    }
    const mean_shift = (sum_now - sum_before) / 13.0;
    std.debug.print("\n    [#529] formant A, A2..A3: largest step between neighbouring notes {d:.1} dB (before {d:.1} dB), mean level {d:.1} dB against before\n", .{ worst_now, worst_before, mean_shift });
    try std.testing.expect(worst_now < 3.0);
    try std.testing.expect(@abs(mean_shift) < 2.0);
}

// -- The voice's formant filter: vowel, place and sharpness (WP-513) --------

/// The filter's response at `freq` in dB, from its impulse response.
fn response_db(h: []const f32, freq: f64, sample_rate: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    const w = 2.0 * std.math.pi * freq / sample_rate;
    for (h, 0..) |x, n| {
        const ph = w * @as(f64, @floatFromInt(n));
        re += @as(f64, x) * @cos(ph);
        im -= @as(f64, x) * @sin(ph);
    }
    return 10.0 * std.math.log10(re * re + im * im + 1e-30);
}

fn impulse_response(f: *FormantFilter, h: []f32) void {
    f.reset();
    for (h, 0..) |*x, n| x.* = f.process_sample(if (n == 0) 1.0 else 0.0);
}

/// The frequency of the highest response from `lo` to `hi`, to a cent.
fn peak_between(h: []const f32, lo: f64, hi: f64, sample_rate: f64) f64 {
    var best: f64 = -1e9;
    var at: f64 = lo;
    var f = lo;
    while (f <= hi) : (f *= std.math.pow(f64, 2.0, 1.0 / 1200.0)) {
        const r = response_db(h, f, sample_rate);
        if (r > best) {
            best = r;
            at = f;
        }
    }
    return at;
}

/// The width of the peak at `peak` where it falls 3 dB.
fn width_3db(h: []const f32, peak: f64, sample_rate: f64) f64 {
    const top = response_db(h, peak, sample_rate);
    const step = std.math.pow(f64, 2.0, 1.0 / 2400.0);
    var lo = peak;
    while (response_db(h, lo, sample_rate) > top - 3.0) lo /= step;
    var hi = peak;
    while (response_db(h, hi, sample_rate) > top - 3.0) hi *= step;
    return hi - lo;
}

test "formant (voice): the morph is the vowel; the resonance leaves the formants where they are and only narrows them (WP-513)" {
    var t = try std.time.Timer.start();
    const fs = 48000.0;
    var f = FormantFilter.init(fs);
    var h: [16384]f32 = undefined;
    // F2 of I (2290 Hz) and F1 of U (300 Hz), each as wide as sung and a
    // quarter of it.
    var at: [2][2]f64 = undefined;
    var wide: [2]f64 = undefined;
    for ([_]f32{ 0.0, 1.0 }, 0..) |reso, k| {
        f.set_shape(0.5, 1.0, width_ratio(reso));
        impulse_response(&f, &h);
        at[k][0] = peak_between(&h, 1900.0, 2700.0, fs);
        f.set_shape(1.0, 1.0, width_ratio(reso));
        impulse_response(&f, &h);
        at[k][1] = peak_between(&h, 220.0, 420.0, fs);
        wide[k] = width_3db(&h, at[k][1], fs);
    }
    const moved_i = @abs(1200.0 * std.math.log2(at[1][0] / at[0][0]));
    const moved_u = @abs(1200.0 * std.math.log2(at[1][1] / at[0][1]));
    std.debug.print("\n[WP-513] formant: F2 of I {d:.0} -> {d:.0} Hz, F1 of U {d:.0} -> {d:.0} Hz from resonance 0 to 1; F1 of U {d:.1} -> {d:.1} Hz wide ({d:.3} of it) [{d:.2}ms]\n", .{ at[0][0], at[1][0], at[0][1], at[1][1], wide[0], wide[1], wide[1] / wide[0], @as(f64, @floatFromInt(t.read())) / 1e6 });
    // As sung the peaks lie on their formants; the resonance moves them by
    // less than 10 cents and narrows F1 of U to a quarter (within 20 %).
    try std.testing.expect(@abs(1200.0 * std.math.log2(at[0][0] / 2290.0)) < 30.0);
    try std.testing.expect(@abs(1200.0 * std.math.log2(at[0][1] / 300.0)) < 30.0);
    try std.testing.expect(moved_i < 10.0 and moved_u < 10.0);
    try std.testing.expect(wide[1] / wide[0] > 0.2 and wide[1] / wide[0] < 0.3);
}

test "formant (voice): the cutoff moves every formant by the same ratio, a third of its octaves, and 1 kHz leaves them as sung (WP-513)" {
    var t = try std.time.Timer.start();
    const fs = 48000.0;
    var f = FormantFilter.init(fs);
    var h: [16384]f32 = undefined;
    // A: F1 730, F2 1090, F3 2440.
    // Each peak at a cutoff against the same peak at 1 kHz times the
    // cutoff's cube root: the pull of a neighbouring formant on a peak of
    // the sum (F1 and F2 of A lie 690 ct apart) moves with it and cancels.
    // Against the sung frequencies themselves that pull read 31.6 ct.
    const sung = [_]f64{ 730.0, 1090.0, 2440.0 };
    // At 1 kHz the bands are designed on the sung frequencies themselves
    // (their g, the prewarped frequency).
    var at_1k: [3]f64 = undefined;
    f.set_shape(0.0, place_ratio(1000.0), 1.0);
    impulse_response(&f, &h);
    var off_sung: f64 = 0.0;
    var pull: f64 = 0.0;
    for (sung, &at_1k, 0..) |s, *a, b| {
        a.* = peak_between(&h, s * 0.85, s * 1.15, fs);
        pull = @max(pull, @abs(1200.0 * std.math.log2(a.* / s)));
        const designed = std.math.atan(f.coeffs[b].g) * fs / std.math.pi;
        off_sung = @max(off_sung, @abs(1200.0 * std.math.log2(designed / s)));
    }
    // Each band alone, measured: its peak where it is sung (to the 1 ct
    // steps of the search). The sum's peaks above stand off them by the
    // neighbours' pull.
    var alone: f64 = 0.0;
    for (sung, 0..) |s, b| {
        f.set_shape(0.0, place_ratio(1000.0), 1.0);
        for (0..NUM_BANDS) |o| {
            if (o != b) f.gains[o] = 0.0;
        }
        impulse_response(&f, &h);
        alone = @max(alone, @abs(1200.0 * std.math.log2(peak_between(&h, s * 0.85, s * 1.15, fs) / s)));
    }
    var worst: f64 = 0.0;
    // At the other places too: each band's design and each band alone
    // against the sung frequency times the place; the sum's pull there.
    var moved_design: f64 = 0.0;
    var moved_alone: f64 = 0.0;
    for ([_]f32{ 250.0, 4000.0 }) |cutoff| {
        const place = place_ratio(cutoff);
        f.set_shape(0.0, place, 1.0);
        impulse_response(&f, &h);
        for (at_1k, sung, 0..) |a, s, b| {
            const want = a * place;
            const got = peak_between(&h, want * 0.85, want * 1.15, fs);
            worst = @max(worst, @abs(1200.0 * std.math.log2(got / want)));
            const designed = std.math.atan(f.coeffs[b].g) * fs / std.math.pi;
            moved_design = @max(moved_design, @abs(1200.0 * std.math.log2(designed / (s * place))));
        }
        for (sung, 0..) |s, b| {
            f.set_shape(0.0, place, 1.0);
            for (0..NUM_BANDS) |o| {
                if (o != b) f.gains[o] = 0.0;
            }
            impulse_response(&f, &h);
            const want = s * place;
            moved_alone = @max(moved_alone, @abs(1200.0 * std.math.log2(peak_between(&h, want * 0.85, want * 1.15, fs) / want)));
        }
    }
    std.debug.print("\n[WP-513] at 250 and 4000 Hz each band designed within {d:.4} ct of sung times the place, alone measured within {d:.2} ct of it\n", .{ moved_design, moved_alone });
    std.debug.print("\n[WP-513] formant: F1 to F3 of A at cutoffs 250 and 4000 Hz within {d:.2} ct of those at 1 kHz times the cutoff's cube root; at 1 kHz designed within {d:.4} ct of the sung ones, each band alone measured within {d:.2} ct of them, the sum's peaks pulled off them by up to {d:.1} ct [{d:.2}ms]\n", .{ worst, off_sung, alone, pull, @as(f64, @floatFromInt(t.read())) / 1e6 });
    // As before: each peak of the sum within 30 ct of the sung frequency
    // times the place, at 250, 1000 and 4000 Hz (unchanged).
    var worst_sung: f64 = 0.0;
    for ([_]f32{ 250.0, 1000.0, 4000.0 }) |cutoff| {
        const place = place_ratio(cutoff);
        f.set_shape(0.0, place, 1.0);
        impulse_response(&f, &h);
        for (sung) |s| {
            const want = s * place;
            const got = peak_between(&h, want * 0.85, want * 1.15, fs);
            worst_sung = @max(worst_sung, @abs(1200.0 * std.math.log2(got / want)));
        }
    }
    std.debug.print("\n[WP-513] formant: F1 to F3 of A at cutoffs 250, 1000 and 4000 Hz within {d:.1} ct of the sung ones times the cutoff's cube root\n", .{worst_sung});
    try std.testing.expectEqual(@as(f32, 1.0), place_ratio(1000.0));
    try std.testing.expect(worst_sung < 30.0);
    try std.testing.expect(off_sung < 0.01);
    try std.testing.expect(alone < 1.0);
    try std.testing.expect(worst < 5.0);
    // set_vowel_morph is set_shape as sung, bit for bit.
    var a = FormantFilter.init(fs);
    var b = FormantFilter.init(fs);
    for ([_]f32{ 0.0, 0.3, 0.77, 1.0 }) |m| {
        a.set_vowel_morph(m);
        b.set_shape(m, place_ratio(1000.0), width_ratio(0.0));
        for (0..NUM_BANDS) |k| {
            try std.testing.expectEqual(a.coeffs[k].g, b.coeffs[k].g);
            try std.testing.expectEqual(a.coeffs[k].k, b.coeffs[k].k);
            try std.testing.expectEqual(a.gains[k], b.gains[k]);
        }
    }
}

test "formant (voice): a state from before keeps its vowel, as sung and in place; other filter types and slots stay as they are (WP-513)" {
    // Six values, then two slots of the matrix (source, target, amount).
    const ids = LegacyIds{ .filter_type = 0, .cutoff = 1, .resonance = 2, .morph = 3, .keytrack = 4, .fenv_amount = 5, .matrix_base = 6, .matrix_stride = 3, .matrix_slots = 3 };
    // reso 0.5 and morph 0.4 played vowel 0.56 (between I and O); an LFO
    // onto the resonance (0.8), one onto the cutoff (2 octaves), one onto
    // the pitch.
    var v = [_]f64{ 3.0, 4200.0, 0.5, 0.4, 0.7, 2.5, 0, 1, 0.8, 1, 0, 2.0, 0, 2, 0.3 };
    migrate_legacy(f64, &v, ids);
    try std.testing.expectApproxEqAbs(@as(f64, 0.56), v[3], 1e-6);
    try std.testing.expectEqual(@as(f64, 0.0), v[2]);
    try std.testing.expectEqual(@as(f64, 1000.0), v[1]);
    try std.testing.expectEqual(@as(f64, 0.0), v[4]);
    try std.testing.expectEqual(@as(f64, 0.0), v[5]);
    try std.testing.expectEqualSlices(f64, &[_]f64{ 0, 6, 0.4, 1, 0, 0.0, 0, 2, 0.3 }, v[6..]);
    // The same vowel then and now: the filter of then at legacy_vowel, the
    // one of now at the migrated values, coefficient for coefficient.
    var then = FormantFilter.init(48000.0);
    var now = FormantFilter.init(48000.0);
    then.set_vowel_morph(legacy_vowel(0.5, 0.4));
    now.set_shape(@floatCast(v[3]), place_ratio(@floatCast(v[1])), width_ratio(@floatCast(v[2])));
    for (0..NUM_BANDS) |k| {
        try std.testing.expectEqual(then.coeffs[k].g, now.coeffs[k].g);
        try std.testing.expectEqual(then.coeffs[k].k, now.coeffs[k].k);
        try std.testing.expectEqual(then.gains[k], now.gains[k]);
    }
    // An SVF patch is not touched, nor its slots.
    var svf = [_]f32{ 0.0, 4200.0, 0.5, 0.4, 0.7, 2.5, 0, 1, 0.8, 1, 0, 2.0, 0, 2, 0.3 };
    const before = svf;
    migrate_legacy(f32, &svf, ids);
    try std.testing.expectEqualSlices(f32, &before, &svf);
}

test "formant (voice): the width of every formant in Hz, the numbers the curve in the UI is tested against" {
    // Morph, cutoff, resonance, and the five widths at 48 kHz. The same
    // table stands in ui/tests/formant.test.ts: the curve has to draw these.
    const Case = struct { at: [3]f32, width: [NUM_BANDS]f64 };
    const cases = [_]Case{
        .{ .at = .{ 0.0, 20.0, 0.0 }, .width = .{ 23.48, 28.37, 46.69, 59.72, 74.65 } },
        .{ .at = .{ 0.0, 1000.0, 0.0 }, .width = .{ 86.50, 104.50, 172.00, 220.00, 275.00 } },
        .{ .at = .{ 0.0, 20000.0, 0.0 }, .width = .{ 234.80, 283.66, 466.88, 597.17, 746.47 } },
        .{ .at = .{ 0.25, 250.0, 0.5 }, .width = .{ 24.10, 44.73, 54.81, 69.30, 86.62 } },
        .{ .at = .{ 0.5, 4000.0, 0.0 }, .width = .{ 100.80, 261.13, 318.27, 349.23, 436.54 } },
        .{ .at = .{ 0.375, 8000.0, 1.0 }, .width = .{ 34.46, 76.32, 93.30, 110.00, 137.50 } },
    };
    var f = FormantFilter.init(48000.0);
    for (cases) |c| {
        f.set_shape(c.at[0], place_ratio(c.at[1]), width_ratio(c.at[2]));
        for (f.coeffs, c.width) |k, want| {
            const hz = std.math.atan(k.g) * 48000.0 / std.math.pi;
            try std.testing.expectApproxEqRel(want, k.k * hz, 1e-3);
        }
    }
}
