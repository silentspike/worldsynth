const std = @import("std");
const builtin = @import("builtin");
const math = std.math;

// ── Timbral Analysis (WP-071) ──────────────────────────────────────
// Offline spectral feature extraction for preset browser.
// 5 perceptual dimensions: brightness, warmth, movement, richness, attack.
// All features normalised to [0, 1]. Deterministic. No heap allocation.

pub const FFT_SIZE: usize = 2048;
pub const HALF_SIZE: usize = FFT_SIZE / 2;
const HOP_SIZE: usize = 512;
const MAX_FRAMES: usize = 256;
const DEFAULT_SAMPLE_RATE: f32 = 44_100.0;

// Precomputed Hann window (comptime).
const hann_window: [FFT_SIZE]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var win: [FFT_SIZE]f32 = undefined;
    for (0..FFT_SIZE) |i| {
        const phase: f64 = (2.0 * math.pi * @as(f64, @floatFromInt(i))) /
            @as(f64, @floatFromInt(FFT_SIZE - 1));
        win[i] = @floatCast(0.5 - 0.5 * @cos(phase));
    }
    break :blk win;
};

// Precomputed bit-reversal table (comptime).
const bitrev_table: [FFT_SIZE]u16 = blk: {
    @setEvalBranchQuota(100_000);
    const bits: usize = @ctz(@as(usize, FFT_SIZE));
    var table: [FFT_SIZE]u16 = undefined;
    for (0..FFT_SIZE) |i| {
        var src = i;
        var reversed: usize = 0;
        for (0..bits) |_| {
            reversed = (reversed << 1) | (src & 1);
            src >>= 1;
        }
        table[i] = @intCast(reversed);
    }
    break :blk table;
};

// Precomputed twiddle factors (comptime).
const twiddle_re: [HALF_SIZE]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var re: [HALF_SIZE]f32 = undefined;
    for (0..HALF_SIZE) |k| {
        const angle: f64 = (2.0 * math.pi * @as(f64, @floatFromInt(k))) /
            @as(f64, @floatFromInt(FFT_SIZE));
        re[k] = @floatCast(@cos(angle));
    }
    break :blk re;
};

const twiddle_im: [HALF_SIZE]f32 = blk: {
    @setEvalBranchQuota(10_000);
    var im: [HALF_SIZE]f32 = undefined;
    for (0..HALF_SIZE) |k| {
        const angle: f64 = (2.0 * math.pi * @as(f64, @floatFromInt(k))) /
            @as(f64, @floatFromInt(FFT_SIZE));
        im[k] = @floatCast(-@sin(angle));
    }
    break :blk im;
};

// ── Public API ─────────────────────────────────────────────────────

pub const TimbralFeatures = struct {
    brightness: f32, // Spectral Centroid normalised [0, 1]
    warmth: f32, // Low-frequency energy ratio [0, 1]
    movement: f32, // Spectral Flux [0, 1]
    richness: f32, // Spectral Spread [0, 1]
    attack: f32, // Onset sharpness [0, 1]
};

/// Analyse an audio buffer and return 5 timbral features.
/// All features are normalised to [0, 1]. Deterministic.
pub fn analyze(audio: []const f32, sample_rate: f32) TimbralFeatures {
    const sr = sanitizeSampleRate(sample_rate);
    if (audio.len == 0) return zeroed();

    // Check if audio is silence (all zeros or near-zero).
    var max_abs: f32 = 0.0;
    for (audio) |s| {
        const a = @abs(s);
        if (a > max_abs) max_abs = a;
    }
    if (max_abs < 1e-10) return zeroed();

    // Multi-frame spectral analysis.
    var sum_brightness: f32 = 0.0;
    var sum_warmth: f32 = 0.0;
    var sum_richness: f32 = 0.0;
    var sum_flux: f32 = 0.0;
    var prev_mag: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;
    var frame_count: usize = 0;
    var flux_count: usize = 0;

    var re_buf: [FFT_SIZE]f32 = undefined;
    var im_buf: [FFT_SIZE]f32 = undefined;
    var mag_buf: [HALF_SIZE]f32 = undefined;

    var offset: usize = 0;
    while (offset + FFT_SIZE <= audio.len and frame_count < MAX_FRAMES) {
        // Apply Hann window and load into FFT buffer.
        for (0..FFT_SIZE) |i| {
            re_buf[i] = audio[offset + i] * hann_window[i];
            im_buf[i] = 0.0;
        }

        fftForward(&re_buf, &im_buf);

        // Compute magnitude spectrum.
        for (0..HALF_SIZE) |k| {
            mag_buf[k] = @sqrt(re_buf[k] * re_buf[k] + im_buf[k] * im_buf[k]);
        }

        // Per-frame features.
        const centroid = spectralCentroid(&mag_buf);
        sum_brightness += centroid;
        sum_warmth += lowFreqEnergyRatio(&mag_buf, sr);
        sum_richness += spectralSpread(&mag_buf, centroid);

        if (frame_count > 0) {
            sum_flux += spectralFlux(&mag_buf, &prev_mag);
            flux_count += 1;
        }

        @memcpy(&prev_mag, &mag_buf);
        frame_count += 1;
        offset += HOP_SIZE;
    }

    // Handle short audio (< FFT_SIZE): zero-pad single frame.
    if (frame_count == 0) {
        @memset(&re_buf, 0.0);
        @memset(&im_buf, 0.0);
        const copy_len = @min(audio.len, FFT_SIZE);
        for (0..copy_len) |i| {
            re_buf[i] = audio[i] * hann_window[i];
        }
        fftForward(&re_buf, &im_buf);
        for (0..HALF_SIZE) |k| {
            mag_buf[k] = @sqrt(re_buf[k] * re_buf[k] + im_buf[k] * im_buf[k]);
        }
        const centroid = spectralCentroid(&mag_buf);
        return .{
            .brightness = clamp01(centroid / @as(f32, HALF_SIZE)),
            .warmth = clamp01(lowFreqEnergyRatio(&mag_buf, sr)),
            .movement = 0.0, // single frame, no flux
            .richness = clamp01(spectralSpread(&mag_buf, centroid) / @as(f32, HALF_SIZE)),
            .attack = clamp01(onsetSharpness(audio, sr)),
        };
    }

    const inv_frames = 1.0 / @as(f32, @floatFromInt(frame_count));
    const avg_brightness = sum_brightness * inv_frames;
    const avg_warmth = sum_warmth * inv_frames;
    const avg_richness = sum_richness * inv_frames;
    const avg_flux = if (flux_count > 0)
        sum_flux / @as(f32, @floatFromInt(flux_count))
    else
        0.0;

    return .{
        .brightness = clamp01(avg_brightness / @as(f32, HALF_SIZE)),
        .warmth = clamp01(avg_warmth),
        .movement = clamp01(math.tanh(avg_flux * 5.0)), // scale factor for perceptual range
        .richness = clamp01(avg_richness / @as(f32, HALF_SIZE)),
        .attack = clamp01(onsetSharpness(audio, sr)),
    };
}

// ── Internals ──────────────────────────────────────────────────────

fn zeroed() TimbralFeatures {
    return .{ .brightness = 0.0, .warmth = 0.0, .movement = 0.0, .richness = 0.0, .attack = 0.0 };
}

fn sanitizeSampleRate(sr: f32) f32 {
    if (!math.isFinite(sr) or sr < 1_000.0) return DEFAULT_SAMPLE_RATE;
    return sr;
}

fn clamp01(v: f32) f32 {
    if (!math.isFinite(v)) return 0.0;
    return math.clamp(v, 0.0, 1.0);
}

/// Weighted mean frequency bin index.
fn spectralCentroid(mag: *const [HALF_SIZE]f32) f32 {
    var weighted_sum: f32 = 0.0;
    var total_mag: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        const m = mag[k];
        weighted_sum += @as(f32, @floatFromInt(k)) * m;
        total_mag += m;
    }
    if (total_mag < 1e-20) return 0.0;
    return weighted_sum / total_mag;
}

/// Fraction of energy below cutoff frequency (default 500 Hz).
fn lowFreqEnergyRatio(mag: *const [HALF_SIZE]f32, sample_rate: f32) f32 {
    const cutoff_hz: f32 = 500.0;
    const cutoff_bin: usize = @intFromFloat(@min(
        cutoff_hz * @as(f32, FFT_SIZE) / sample_rate,
        @as(f32, HALF_SIZE),
    ));
    var low_energy: f32 = 0.0;
    var total_energy: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        const e = mag[k] * mag[k];
        total_energy += e;
        if (k < cutoff_bin) low_energy += e;
    }
    if (total_energy < 1e-30) return 0.0;
    return low_energy / total_energy;
}

/// Standard deviation of frequency distribution around centroid.
fn spectralSpread(mag: *const [HALF_SIZE]f32, centroid: f32) f32 {
    var weighted_var: f32 = 0.0;
    var total_mag: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        const m = mag[k];
        const diff = @as(f32, @floatFromInt(k)) - centroid;
        weighted_var += diff * diff * m;
        total_mag += m;
    }
    if (total_mag < 1e-20) return 0.0;
    return @sqrt(weighted_var / total_mag);
}

/// Mean absolute difference between consecutive magnitude frames.
fn spectralFlux(current: *const [HALF_SIZE]f32, previous: *const [HALF_SIZE]f32) f32 {
    var flux: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        flux += @abs(current[k] - previous[k]);
    }
    return flux / @as(f32, HALF_SIZE);
}

/// Maximum slope of amplitude envelope in the onset region.
fn onsetSharpness(audio: []const f32, sample_rate: f32) f32 {
    if (audio.len < 2) return 0.0;

    // 1-pole envelope follower, ~1ms attack.
    const attack_ms: f32 = 1.0;
    const coeff = @exp(-1.0 / (attack_ms * 0.001 * sample_rate));

    // Analyse first 100ms for onset.
    const onset_samples: usize = @min(
        @as(usize, @intFromFloat(0.1 * sample_rate)),
        audio.len,
    );

    var env: f32 = 0.0;
    var prev_env: f32 = 0.0;
    var max_slope: f32 = 0.0;

    for (0..onset_samples) |i| {
        const abs_val = @abs(audio[i]);
        if (abs_val > env) {
            env = abs_val + coeff * (env - abs_val); // fast attack
        } else {
            env = coeff * env; // slow release (same coeff for simplicity)
        }
        const slope = env - prev_env;
        if (slope > max_slope) max_slope = slope;
        prev_env = env;
    }

    // Normalise: tanh scaling for perceptual range.
    return math.tanh(max_slope * 20.0);
}

// ── Radix-2 FFT (forward only, in-place) ──────────────────────────

fn fftForward(re: *[FFT_SIZE]f32, im: *[FFT_SIZE]f32) void {
    // Bit-reversal permutation.
    for (0..FFT_SIZE) |i| {
        const j: usize = bitrev_table[i];
        if (j > i) {
            const tmp_re = re[i];
            const tmp_im = im[i];
            re[i] = re[j];
            im[i] = im[j];
            re[j] = tmp_re;
            im[j] = tmp_im;
        }
    }

    // Radix-2 decimation-in-time butterfly.
    var len: usize = 2;
    while (len <= FFT_SIZE) : (len <<= 1) {
        const half = len >> 1;
        const tw_stride = FFT_SIZE / len;
        var base: usize = 0;
        while (base < FFT_SIZE) : (base += len) {
            for (0..half) |j| {
                const tw_idx = j * tw_stride;
                const wr = twiddle_re[tw_idx];
                const wi = twiddle_im[tw_idx];

                const even = base + j;
                const odd = even + half;

                const odd_re = re[odd];
                const odd_im = im[odd];
                const tr = wr * odd_re - wi * odd_im;
                const ti = wr * odd_im + wi * odd_re;

                const even_re = re[even];
                const even_im = im[even];
                re[odd] = even_re - tr;
                im[odd] = even_im - ti;
                re[even] = even_re + tr;
                im[even] = even_im + ti;
            }
        }
    }
}

// ── Tests ──────────────────────────────────────────────────────────

fn generateSaw(buf: []f32, freq: f32, sample_rate: f32) void {
    const inc = freq / sample_rate;
    var phase: f32 = 0.0;
    for (buf) |*s| {
        s.* = 2.0 * phase - 1.0; // naive saw
        phase += inc;
        if (phase >= 1.0) phase -= 1.0;
    }
}

fn generateSine(buf: []f32, freq: f32, sample_rate: f32) void {
    for (buf, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate;
        s.* = @sin(2.0 * math.pi * freq * t);
    }
}

test "AC-1: Saw-Preset = hohe Brightness, Sine = niedrige" {
    var t = try std.time.Timer.start();

    const sr: f32 = 44_100.0;
    const n: usize = 44_100;
    var saw_buf: [n]f32 = undefined;
    var sine_buf: [n]f32 = undefined;

    generateSaw(&saw_buf, 440.0, sr);
    generateSine(&sine_buf, 440.0, sr);

    const saw_feat = analyze(&saw_buf, sr);
    const sine_feat = analyze(&sine_buf, sr);

    try std.testing.expect(saw_feat.brightness > sine_feat.brightness);
    try std.testing.expect(saw_feat.richness > sine_feat.richness);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] AC-1: saw.b={d:.3} > sine.b={d:.3} PASS [{d:.2}ms]\n", .{ saw_feat.brightness, sine_feat.brightness, elapsed });
}

test "AC-2: Alle Features in [0, 1]" {
    var t = try std.time.Timer.start();

    const sr: f32 = 44_100.0;
    const n: usize = 44_100;
    var saw: [n]f32 = undefined;
    var sine: [n]f32 = undefined;
    var noise: [n]f32 = undefined;

    generateSaw(&saw, 440.0, sr);
    generateSine(&sine, 100.0, sr);

    var rng = std.Random.DefaultPrng.init(42);
    for (&noise) |*s| {
        s.* = rng.random().float(f32) * 2.0 - 1.0;
    }

    const signals = [_][]const f32{ &saw, &sine, &noise };
    for (signals) |sig| {
        const f = analyze(sig, sr);
        try std.testing.expect(f.brightness >= 0.0 and f.brightness <= 1.0);
        try std.testing.expect(f.warmth >= 0.0 and f.warmth <= 1.0);
        try std.testing.expect(f.movement >= 0.0 and f.movement <= 1.0);
        try std.testing.expect(f.richness >= 0.0 and f.richness <= 1.0);
        try std.testing.expect(f.attack >= 0.0 and f.attack <= 1.0);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] AC-2: all features [0,1] PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-3: Deterministic — gleicher Input identische Features" {
    var t = try std.time.Timer.start();

    const sr: f32 = 44_100.0;
    const n: usize = 22_050;
    var buf: [n]f32 = undefined;
    generateSaw(&buf, 220.0, sr);

    const a = analyze(&buf, sr);
    const b = analyze(&buf, sr);

    try std.testing.expectEqual(a.brightness, b.brightness);
    try std.testing.expectEqual(a.warmth, b.warmth);
    try std.testing.expectEqual(a.movement, b.movement);
    try std.testing.expectEqual(a.richness, b.richness);
    try std.testing.expectEqual(a.attack, b.attack);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] AC-3: deterministic PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: Silence Input — alle Features 0, kein NaN/Inf" {
    var t = try std.time.Timer.start();

    const empty: [0]f32 = .{};
    const f0 = analyze(&empty, 44_100.0);
    try std.testing.expectEqual(@as(f32, 0.0), f0.brightness);
    try std.testing.expectEqual(@as(f32, 0.0), f0.warmth);

    const silence: [44_100]f32 = .{0.0} ** 44_100;
    const f1 = analyze(&silence, 44_100.0);
    try std.testing.expectEqual(@as(f32, 0.0), f1.brightness);
    try std.testing.expectEqual(@as(f32, 0.0), f1.warmth);
    try std.testing.expectEqual(@as(f32, 0.0), f1.movement);
    try std.testing.expectEqual(@as(f32, 0.0), f1.richness);
    try std.testing.expectEqual(@as(f32, 0.0), f1.attack);

    try std.testing.expect(math.isFinite(f1.brightness));
    try std.testing.expect(math.isFinite(f1.warmth));
    try std.testing.expect(math.isFinite(f1.movement));
    try std.testing.expect(math.isFinite(f1.richness));
    try std.testing.expect(math.isFinite(f1.attack));

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] AC-N1: silence=0, no NaN PASS [{d:.2}ms]\n", .{elapsed});
}

test "short audio (< FFT_SIZE) does not crash" {
    var t = try std.time.Timer.start();

    var short: [256]f32 = undefined;
    generateSine(&short, 440.0, 44_100.0);
    const f = analyze(&short, 44_100.0);
    try std.testing.expect(f.brightness >= 0.0 and f.brightness <= 1.0);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] short-audio PASS [{d:.2}ms]\n", .{elapsed});
}

test "warmth: sub-bass > high noise" {
    var t = try std.time.Timer.start();

    const sr: f32 = 44_100.0;
    const n: usize = 44_100;
    var sub: [n]f32 = undefined;
    generateSine(&sub, 60.0, sr);
    var high: [n]f32 = undefined;
    generateSine(&high, 8_000.0, sr);

    const sub_feat = analyze(&sub, sr);
    const high_feat = analyze(&high, sr);
    try std.testing.expect(sub_feat.warmth > high_feat.warmth);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] warmth: sub={d:.3} > high={d:.3} PASS [{d:.2}ms]\n", .{ sub_feat.warmth, high_feat.warmth, elapsed });
}

test "DC input — features finite, no crash" {
    var t = try std.time.Timer.start();

    const dc: [44_100]f32 = .{0.5} ** 44_100;
    const f = analyze(&dc, 44_100.0);
    try std.testing.expect(math.isFinite(f.brightness));
    try std.testing.expect(math.isFinite(f.warmth));
    try std.testing.expect(math.isFinite(f.movement));
    try std.testing.expect(math.isFinite(f.richness));
    try std.testing.expect(math.isFinite(f.attack));

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-071] DC input finite PASS [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: 1 Preset (1s audio)" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const sr: f32 = 44_100.0;
    const n: usize = 44_100;
    var buf: [n]f32 = undefined;
    generateSaw(&buf, 440.0, sr);

    const iters: usize = 100;
    var timer = try std.time.Timer.start();

    for (0..iters) |_| {
        const f = analyze(&buf, sr);
        std.mem.doNotOptimizeAway(&f);
    }

    const elapsed_ns = timer.read();
    const ns_per_op = elapsed_ns / iters;
    const ms_per_op = @as(f64, @floatFromInt(ns_per_op)) / 1_000_000.0;

    const budget_ms: f64 = if (strict) 100.0 else 5000.0;
    const pass = ms_per_op < budget_ms;

    std.debug.print("\n[WP-071] 1-preset analyse: {d:.3}ms/op (budget: {d:.0}ms) {s}\n", .{
        ms_per_op,
        budget_ms,
        if (pass) "PASS" else "<<< FAIL >>>",
    });

    if (strict) try std.testing.expect(pass);
}

test "benchmark: batch 100 Presets" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const sr: f32 = 44_100.0;
    const n: usize = 44_100;
    var buf: [n]f32 = undefined;
    generateSaw(&buf, 440.0, sr);

    const batch_size: usize = 100;
    var timer = try std.time.Timer.start();

    for (0..batch_size) |_| {
        const f = analyze(&buf, sr);
        std.mem.doNotOptimizeAway(&f);
    }

    const elapsed_ns = timer.read();
    const total_ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;

    const budget_ms: f64 = if (strict) 5000.0 else 50000.0;
    const pass = total_ms < budget_ms;

    std.debug.print("\n[WP-071] batch 100 presets: {d:.1}ms total (budget: {d:.0}ms) {s}\n", .{
        total_ms,
        budget_ms,
        if (pass) "PASS" else "<<< FAIL >>>",
    });

    if (strict) try std.testing.expect(pass);
}
