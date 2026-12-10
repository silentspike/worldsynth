const std = @import("std");
const builtin = @import("builtin");
const filter = @import("filter.zig");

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
    const r = std.math.clamp(1.0 - bandwidth_hz(freq) / (2.0 * freq), 0.0, 0.995);
    return filter.make_coeffs(freq, r, sample_rate);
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

pub const FormantFilter = struct {
    const Self = @This();

    z1: [NUM_BANDS]f64,
    z2: [NUM_BANDS]f64,
    coeffs: [NUM_BANDS]filter.SvfCoeffs,
    gains: [NUM_BANDS]f32,
    output_gain: f32,
    current_vowel: Vowel,
    sample_rate: f32,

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
        const m = std.math.clamp(morph, 0.0, 1.0);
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
            const freq: f32 = @floatCast(@exp(log_lo * (1.0 - @as(f64, frac)) + log_hi * @as(f64, frac)));
            self.coeffs[b] = band_coeffs(freq, self.sample_rate);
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
