const std = @import("std");
const builtin = @import("builtin");

// -- Half-Band FIR Oversampling (WP-088) --------------------------------------
// 2x/4x oversampling for non-linear processing (waveshaper, distortion).
// Half-Band FIR: every 2nd coefficient is 0, center tap = 0.5.
// Ring buffer delay line — O(1) per sample (no history shift).
// Cascadable: 2x 2x = 4x oversampling.
// No heap allocation — all state is inline.

pub const BLOCK_SIZE: usize = @import("block.zig").SIZE;

/// Samples (at the rate of the input) by which a roundtrip up and down comes
/// out late: the two half-band filters of a stage, 23 each at twice the rate.
pub const LATENCY_2X: usize = 23;
/// The roundtrip at four times the rate: 23 + 11.5 is no whole number, so the
/// last decimation keeps the odd samples and the roundtrip is 34 late.
pub const LATENCY_4X: usize = 34;
/// Samples at the high rate by which the upsampled signal is late: the
/// sample at this index of the first block stands for input sample 0. A
/// change to what is done at the high rate (a warp) belongs there, or it
/// comes this much before its time (#545).
pub const UP_LATENCY_2X: usize = 23;
/// 23 at twice the rate, then 23 at four times: (23 * 2) + 23.
pub const UP_LATENCY_4X: usize = 69;
/// Input samples that fill every filter of a roundtrip (the 4x one is the
/// longer: 23.5 + 11.75 + 11.75 + 23.5). Run through so many samples of the
/// past, a fresh oversampler holds what one running all along would.
pub const PRIME_LEN: usize = 72;

// -- Comptime FIR coefficient design ------------------------------------------

const FILTER_ORDER = 47;
const HALF_ORDER = FILTER_ORDER / 2; // 23 (center tap index)

// Ring buffer: next power of 2 >= FILTER_ORDER for fast masking.
const RING_SIZE = 64;
const RING_MASK = RING_SIZE - 1;

/// Comptime modified Bessel function I₀(x) via power series.
fn bessel_i0(x: f64) f64 {
    var sum: f64 = 1.0;
    var term: f64 = 1.0;
    for (1..30) |k| {
        const kf: f64 = @floatFromInt(k);
        term *= (x / (2.0 * kf)) * (x / (2.0 * kf));
        sum += term;
    }
    return sum;
}

/// Comptime Half-Band FIR coefficients via Kaiser-windowed sinc.
/// Kaiser β=8 for ~80dB stopband attenuation.
/// Center tap = 0.5, even-distance taps from center = 0 (half-band property).
/// Normalized so all coefficients sum to 1.0.
/// The half-band filter: 0.5 at the center, 0 at every other tap from it.
pub const COEFFS = blk: {
    const beta: f64 = 8.0;
    const bessel_denom = bessel_i0(beta);
    const center: i32 = HALF_ORDER;
    const m: f64 = @floatFromInt(FILTER_ORDER - 1); // 22

    var coeffs: [FILTER_ORDER]f32 = .{0.0} ** FILTER_ORDER;
    coeffs[HALF_ORDER] = 0.5; // center tap

    for (0..FILTER_ORDER) |k| {
        const ki: i32 = @intCast(k);
        const dist = if (ki > center) ki - center else center - ki;
        if (dist == 0) continue; // center — already set
        if (@rem(dist, 2) == 0) continue; // half-band zero

        // Windowed sinc: h[n] = sinc(n/2) * kaiser(n)
        const n: f64 = @floatFromInt(ki - center);
        const sinc_val = @sin(std.math.pi * n / 2.0) / (std.math.pi * n);

        // Kaiser window: w[k] = I₀(β * sqrt(1 - (2k/M - 1)²)) / I₀(β)
        const kf: f64 = @floatFromInt(k);
        const arg = 2.0 * kf / m - 1.0;
        const inner = 1.0 - arg * arg;
        const w = if (inner > 0.0) bessel_i0(beta * @sqrt(inner)) / bessel_denom else 0.0;

        coeffs[k] = @floatCast(sinc_val * w);
    }

    // Normalize: non-center taps should sum to 0.5 (center is already 0.5).
    var non_center_sum: f64 = 0.0;
    for (0..FILTER_ORDER) |k| {
        if (k != HALF_ORDER) non_center_sum += @as(f64, coeffs[k]);
    }
    if (non_center_sum != 0.0) {
        const scale: f64 = 0.5 / non_center_sum;
        for (0..FILTER_ORDER) |k| {
            if (k != HALF_ORDER) coeffs[k] = @floatCast(@as(f64, coeffs[k]) * scale);
        }
    }

    break :blk coeffs;
};

// -- Half-Band FIR filter (ring buffer) ---------------------------------------

pub const HalfBandFilter = struct {
    const Self = @This();

    ring: [RING_SIZE]f32,
    pos: usize,

    pub fn init() Self {
        return .{ .ring = .{0.0} ** RING_SIZE, .pos = 0 };
    }

    /// Push a sample into the delay line and compute FIR output.
    /// Half-band optimization: comptime skips zero coefficients.
    pub inline fn tick(self: *Self, input: f32) f32 {
        self.ring[self.pos] = input;

        var sum: f32 = 0.0;
        inline for (0..FILTER_ORDER) |j| {
            if (comptime COEFFS[j] != 0.0) {
                const idx = (self.pos +% (RING_SIZE - j)) & RING_MASK;
                sum += COEFFS[j] * self.ring[idx];
            }
        }

        self.pos = (self.pos + 1) & RING_MASK;
        return sum;
    }

    /// Push a sample into the delay line without computing output.
    /// Used by downsampler to skip unnecessary FIR computation.
    pub inline fn push(self: *Self, input: f32) void {
        self.ring[self.pos] = input;
        self.pos = (self.pos + 1) & RING_MASK;
    }

    pub fn reset(self: *Self) void {
        self.ring = .{0.0} ** RING_SIZE;
        self.pos = 0;
    }
};

// -- 2x Oversampler -----------------------------------------------------------

pub const Oversampler2x = struct {
    const Self = @This();

    up_filter: HalfBandFilter,
    down_filter: HalfBandFilter,

    pub fn init() Self {
        return .{
            .up_filter = HalfBandFilter.init(),
            .down_filter = HalfBandFilter.init(),
        };
    }

    /// Upsample by 2x: zero-stuff + FIR anti-image filter.
    /// Gain compensation: input × 2.0 to restore unity DC gain after zero-stuffing.
    pub fn upsample_2x(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(out_buf.len >= in_buf.len * 2);
        for (in_buf, 0..) |sample, i| {
            out_buf[i * 2] = self.up_filter.tick(sample * 2.0);
            out_buf[i * 2 + 1] = self.up_filter.tick(0.0);
        }
    }

    /// Downsample by 2x: FIR anti-alias filter + decimation.
    /// Emit the even polyphase output so the full up->down roundtrip
    /// has an integer low-rate delay instead of an extra half-sample offset.
    pub fn downsample_2x(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(in_buf.len >= out_buf.len * 2);
        for (out_buf, 0..) |*out, i| {
            out.* = self.down_filter.tick(in_buf[i * 2]);
            self.down_filter.push(in_buf[i * 2 + 1]);
        }
    }

    pub fn reset(self: *Self) void {
        self.up_filter.reset();
        self.down_filter.reset();
    }
};

// -- 4x Oversampler (cascaded 2x) --------------------------------------------

pub const Oversampler4x = struct {
    const Self = @This();

    // Stage 1: 1x <-> 2x
    stage1_up: HalfBandFilter,
    stage1_down: HalfBandFilter,
    // Stage 2: 2x <-> 4x
    stage2_up: HalfBandFilter,
    stage2_down: HalfBandFilter,

    pub fn init() Self {
        return .{
            .stage1_up = HalfBandFilter.init(),
            .stage1_down = HalfBandFilter.init(),
            .stage2_up = HalfBandFilter.init(),
            .stage2_down = HalfBandFilter.init(),
        };
    }

    /// Upsample by 4x: cascaded 1x→2x→4x. At most BLOCK_SIZE samples in,
    /// four times as many out; only as many as come in are filtered, so a
    /// short block leaves the filters where the signal stands.
    pub fn upsample_4x(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(in_buf.len <= BLOCK_SIZE and out_buf.len >= in_buf.len * 4);
        // Stage 1: 1x → 2x
        var intermediate: [BLOCK_SIZE * 2]f32 = undefined;
        for (in_buf, 0..) |sample, i| {
            intermediate[i * 2] = self.stage1_up.tick(sample * 2.0);
            intermediate[i * 2 + 1] = self.stage1_up.tick(0.0);
        }

        // Stage 2: 2x → 4x
        for (intermediate[0 .. in_buf.len * 2], 0..) |sample, i| {
            out_buf[i * 2] = self.stage2_up.tick(sample * 2.0);
            out_buf[i * 2 + 1] = self.stage2_up.tick(0.0);
        }
    }

    /// Downsample by 4x: cascaded 4x→2x→1x, four times as many samples in
    /// as come out. The last decimation keeps the odd samples of the twice
    /// rate: the even ones would put the roundtrip 34.5 samples late, half
    /// a sample off the rest of a voice (LATENCY_4X).
    pub fn downsample_4x(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(out_buf.len <= BLOCK_SIZE and in_buf.len >= out_buf.len * 4);
        // Stage 2: 4x → 2x
        var intermediate: [BLOCK_SIZE * 2]f32 = undefined;
        for (intermediate[0 .. out_buf.len * 2], 0..) |*out, i| {
            out.* = self.stage2_down.tick(in_buf[i * 2]);
            self.stage2_down.push(in_buf[i * 2 + 1]);
        }

        // Stage 1: 2x → 1x, the odd phase
        for (out_buf, 0..) |*out, i| {
            self.stage1_down.push(intermediate[i * 2]);
            out.* = self.stage1_down.tick(intermediate[i * 2 + 1]);
        }
    }

    /// Upsample by 2x only using stage1 (for High tier).
    /// Reuses the same Oversampler4x instance — no separate 2x pool needed.
    pub fn upsample_2x_only(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(out_buf.len >= in_buf.len * 2);
        for (in_buf, 0..) |sample, i| {
            out_buf[i * 2] = self.stage1_up.tick(sample * 2.0);
            out_buf[i * 2 + 1] = self.stage1_up.tick(0.0);
        }
    }

    /// Downsample by 2x only using stage1 (for High tier).
    pub fn downsample_2x_only(self: *Self, in_buf: []const f32, out_buf: []f32) void {
        std.debug.assert(in_buf.len >= out_buf.len * 2);
        for (out_buf, 0..) |*out, i| {
            out.* = self.stage1_down.tick(in_buf[i * 2]);
            self.stage1_down.push(in_buf[i * 2 + 1]);
        }
    }

    pub fn reset(self: *Self) void {
        self.stage1_up.reset();
        self.stage1_down.reset();
        self.stage2_up.reset();
        self.stage2_down.reset();
    }
};

// -- Delay of a block ---------------------------------------------------------

/// The longest tail `delay_block` takes.
pub const MAX_TAIL: usize = 128;

/// Delays `buf` by `d` samples, `d` at most `tail.len`: `tail` holds the
/// last `tail.len` samples that went in before, oldest first, and holds the
/// last of `buf` after. Any block length, also one shorter than the tail.
pub fn delay_block(tail: []f32, buf: []f32, d: usize) void {
    std.debug.assert(d <= tail.len and tail.len <= MAX_TAIL and buf.len <= BLOCK_SIZE);
    var joined: [MAX_TAIL + BLOCK_SIZE]f32 = undefined;
    const t = tail.len;
    @memcpy(joined[0..t], tail);
    @memcpy(joined[t..][0..buf.len], buf);
    for (buf, 0..) |*s, i| s.* = joined[t + i - d];
    @memcpy(tail, joined[buf.len..][0..t]);
}

// -- Tests --------------------------------------------------------------------

/// Goertzel: magnitude of a specific frequency bin.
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

/// Amplitude of the tone at `freq` in `buf`, Hann-windowed.
fn tone_amplitude(buf: []const f32, freq: f64, sample_rate: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    var weights: f64 = 0.0;
    const last: f64 = @floatFromInt(buf.len - 1);
    for (buf, 0..) |x, i| {
        const n: f64 = @floatFromInt(i);
        const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * n / last);
        const phase = 2.0 * std.math.pi * freq * n / sample_rate;
        re += w * @as(f64, x) * @cos(phase);
        im -= w * @as(f64, x) * @sin(phase);
        weights += w;
    }
    return 2.0 * @sqrt(re * re + im * im) / weights;
}

test "AC-1: what lies above the input's Nyquist at twice the rate does not fold back, the upsampler leaves no image (#538, B10)" {
    // AC-1 sent a 440 Hz sine through and looked for 20 kHz: nothing there
    // can fold, and a roundtrip without any filter passed.
    const sr: f64 = 48000.0;
    const hi: f64 = 2.0 * sr;
    // Down: tones at the high rate above 24 kHz fold to 48 kHz minus them.
    for ([_]f64{ 30000.0, 36000.0 }) |freq| {
        var os = Oversampler2x.init();
        var high: [BLOCK_SIZE * 2]f32 = undefined;
        var out: [BLOCK_SIZE]f32 = undefined;
        var kept: [BLOCK_SIZE * 8]f32 = undefined;
        var n: usize = 0;
        for (0..16) |block| {
            for (&high) |*x| {
                x.* = @floatCast(@sin(2.0 * std.math.pi * freq * @as(f64, @floatFromInt(n)) / hi));
                n += 1;
            }
            os.downsample_2x(&high, &out);
            if (block >= 8) @memcpy(kept[(block - 8) * BLOCK_SIZE ..][0..BLOCK_SIZE], &out);
        }
        const folded_db = 20.0 * std.math.log10(tone_amplitude(&kept, sr - freq, sr) + 1e-30);
        std.debug.print("\n[#538 B10] down: {d:.0} Hz folds to {d:.0} Hz at {d:.1} dB", .{ freq, sr - freq, folded_db });
        try std.testing.expect(folded_db < -70.0);
    }
    // Up: a tone at 15 kHz leaves its image at 48 - 15 = 33 kHz.
    {
        var os = Oversampler2x.init();
        var in: [BLOCK_SIZE]f32 = undefined;
        var up: [BLOCK_SIZE * 2]f32 = undefined;
        var kept: [BLOCK_SIZE * 16]f32 = undefined;
        var n: usize = 0;
        for (0..16) |block| {
            for (&in) |*x| {
                x.* = @floatCast(@sin(2.0 * std.math.pi * 15000.0 * @as(f64, @floatFromInt(n)) / sr));
                n += 1;
            }
            os.upsample_2x(&in, &up);
            if (block >= 8) @memcpy(kept[(block - 8) * BLOCK_SIZE * 2 ..][0 .. BLOCK_SIZE * 2], &up);
        }
        const wanted = tone_amplitude(&kept, 15000.0, hi);
        const image_db = 20.0 * std.math.log10(tone_amplitude(&kept, 33000.0, hi) / wanted + 1e-30);
        std.debug.print("\n[#538 B10] up: 15 kHz at {d:.2}, its image at 33 kHz {d:.1} dB under it", .{ wanted, image_db });
        try std.testing.expect(@abs(wanted - 1.0) < 0.02);
        try std.testing.expect(image_db < -70.0);
    }
}

test "AC-2: upsample -> downsample roundtrip preserves signal" {
    const sr: f32 = 44100.0;
    const num_blocks = 32;
    const total_samples = BLOCK_SIZE * num_blocks;

    // First measure the effective integer sample delay of the roundtrip
    // using an impulse response. This lets us compare the reconstructed
    // signal sample-accurately instead of only via RMS.
    var os_delay = Oversampler2x.init();
    var impulse_input: [BLOCK_SIZE]f32 = .{0.0} ** BLOCK_SIZE;
    var upsampled: [BLOCK_SIZE * 2]f32 = undefined;
    var output: [BLOCK_SIZE]f32 = undefined;
    var impulse_response: [total_samples]f32 = .{0.0} ** total_samples;

    impulse_input[0] = 1.0;
    for (0..num_blocks) |block_idx| {
        const input_block = if (block_idx == 0) impulse_input else [_]f32{0.0} ** BLOCK_SIZE;
        os_delay.upsample_2x(&input_block, &upsampled);
        os_delay.downsample_2x(&upsampled, &output);
        @memcpy(impulse_response[block_idx * BLOCK_SIZE ..][0..BLOCK_SIZE], output[0..]);
    }

    var delay: usize = 0;
    var peak: f32 = 0.0;
    for (impulse_response, 0..) |sample, i| {
        if (@abs(sample) > peak) {
            peak = @abs(sample);
            delay = i;
        }
    }
    try std.testing.expect(peak > 0.1);

    // Now verify the aligned roundtrip error on a deterministic passband signal.
    var os = Oversampler2x.init();
    var original: [total_samples]f32 = undefined;
    var reconstructed: [total_samples]f32 = undefined;
    var phase: f32 = 0.0;

    for (0..num_blocks) |block_idx| {
        var input: [BLOCK_SIZE]f32 = undefined;
        for (&input) |*s| {
            s.* = @sin(2.0 * std.math.pi * phase);
            phase += 440.0 / sr;
            if (phase >= 1.0) phase -= 1.0;
        }

        @memcpy(original[block_idx * BLOCK_SIZE ..][0..BLOCK_SIZE], input[0..]);
        os.upsample_2x(&input, &upsampled);
        os.downsample_2x(&upsampled, &output);
        @memcpy(reconstructed[block_idx * BLOCK_SIZE ..][0..BLOCK_SIZE], output[0..]);
    }

    var max_err: f32 = 0.0;
    var err_sq_sum: f64 = 0.0;
    for (0..total_samples - delay) |i| {
        const err = @abs(reconstructed[i + delay] - original[i]);
        if (err > max_err) max_err = err;
        err_sq_sum += @as(f64, err) * @as(f64, err);
    }
    const rms_err = @sqrt(err_sq_sum / @as(f64, @floatFromInt(total_samples - delay)));

    std.debug.print("\n[WP-088] roundtrip delay={} samples, max_err={d:.6}, rms_err={d:.6}\n", .{
        delay, max_err, rms_err,
    });

    try std.testing.expect(rms_err < 0.03);
}

test "AC-N1: no DC offset after oversampling roundtrip" {
    var os = Oversampler2x.init();

    var input: [BLOCK_SIZE]f32 = undefined;
    var upsampled: [BLOCK_SIZE * 2]f32 = undefined;
    var output: [BLOCK_SIZE]f32 = undefined;

    // Feed zero-mean sine for 50 blocks, average over last 40 blocks.
    // Single-block average can be non-zero due to non-integer cycles in 128 samples.
    // Long-term average cancels windowing artifacts and reveals true DC drift.
    var phase: f32 = 0.0;
    var total_sum: f64 = 0.0;
    var total_count: usize = 0;
    for (0..50) |blk| {
        for (&input) |*s| {
            s.* = @sin(2.0 * std.math.pi * phase);
            phase += 440.0 / 44100.0;
            if (phase >= 1.0) phase -= 1.0;
        }
        os.upsample_2x(&input, &upsampled);
        os.downsample_2x(&upsampled, &output);

        // Skip first 10 blocks (settling), average the rest
        if (blk >= 10) {
            for (output) |o| {
                total_sum += @as(f64, o);
                total_count += 1;
            }
        }
    }

    const avg = total_sum / @as(f64, @floatFromInt(total_count));
    try std.testing.expect(@abs(avg) < 0.01);
}

test "4x oversampling roundtrip preserves signal" {
    // It took the level of one block of 1.28 periods and let 0.3 to 0.85
    // pass for 0.707 (#538, B10). The roundtrip is LATENCY_4X samples late
    // (#545): it is held against the input that much before, sample by sample.
    const sr: f32 = 44100.0;
    var os = Oversampler4x.init();
    const blocks = 30;
    var input: [BLOCK_SIZE * blocks]f32 = undefined;
    var output: [BLOCK_SIZE * blocks]f32 = undefined;
    var upsampled: [BLOCK_SIZE * 4]f32 = undefined;
    for (&input, 0..) |*s, n| s.* = @sin(2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(n)) / sr);
    for (0..blocks) |b| {
        os.upsample_4x(input[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &upsampled);
        os.downsample_4x(&upsampled, output[b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
    }
    var worst: f32 = 0.0;
    for (BLOCK_SIZE * 4..BLOCK_SIZE * blocks) |n| worst = @max(worst, @abs(output[n] - input[n - LATENCY_4X]));
    std.debug.print("\n[#538 B10] 4x roundtrip of 440 Hz: off by {d:.6} at most", .{worst});
    try std.testing.expect(worst < 1e-3);
}

test "silence in -> silence out" {
    var os = Oversampler2x.init();
    var input = [_]f32{0.0} ** BLOCK_SIZE;
    var upsampled: [BLOCK_SIZE * 2]f32 = undefined;
    var output: [BLOCK_SIZE]f32 = undefined;

    os.upsample_2x(&input, &upsampled);
    os.downsample_2x(&upsampled, &output);

    for (output) |o| {
        try std.testing.expectEqual(@as(f32, 0.0), o);
    }
}

test "reset clears filter state" {
    var os = Oversampler2x.init();

    var input: [BLOCK_SIZE]f32 = undefined;
    var upsampled: [BLOCK_SIZE * 2]f32 = undefined;
    for (&input) |*s| s.* = 1.0;
    os.upsample_2x(&input, &upsampled);

    // State should be non-zero
    var has_state = false;
    for (os.up_filter.ring) |h| {
        if (h != 0.0) has_state = true;
    }
    try std.testing.expect(has_state);

    // Reset
    os.reset();

    for (os.up_filter.ring) |h| try std.testing.expectEqual(@as(f32, 0.0), h);
    for (os.down_filter.ring) |h| try std.testing.expectEqual(@as(f32, 0.0), h);
}

test "FIR coefficients sum to 1.0" {
    var sum: f64 = 0.0;
    for (COEFFS) |c| sum += @as(f64, c);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), sum, 1e-5);
}

test "FIR is symmetric" {
    for (0..FILTER_ORDER) |k| {
        try std.testing.expectApproxEqAbs(COEFFS[k], COEFFS[FILTER_ORDER - 1 - k], 1e-7);
    }
}

test "benchmark: 2x oversampling 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var os = Oversampler2x.init();

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var upsampled: [BLOCK_SIZE * 2]f32 = undefined;
    var output: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        os.upsample_2x(&input, &upsampled);
        os.downsample_2x(&upsampled, &output);
    }

    const iterations: u64 = if (strict) 200_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        os.upsample_2x(&input, &upsampled);
        os.downsample_2x(&upsampled, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    // Issue target is ReleaseFast; Debug on shared runners can be much slower.
    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 1_000_000,
        .ReleaseSafe => 250_000,
        .ReleaseFast, .ReleaseSmall => 80_000,
    };
    std.debug.print("\n[WP-088] 2x oversampling: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

test "benchmark: 4x oversampling 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var os = Oversampler4x.init();

    var input: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    for (&input) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase);
        phase += 440.0 / 44100.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var upsampled: [BLOCK_SIZE * 4]f32 = undefined;
    var output: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        os.upsample_4x(&input, &upsampled);
        os.downsample_4x(&upsampled, &output);
    }

    const iterations: u64 = if (strict) 200_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        os.upsample_4x(&input, &upsampled);
        os.downsample_4x(&upsampled, &output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_per_block = timer.read() / iterations;

    const budget_ns: u64 = switch (builtin.mode) {
        .Debug => 3_000_000,
        .ReleaseSafe => 900_000,
        .ReleaseFast, .ReleaseSmall => 250_000,
    };
    std.debug.print("\n[WP-088] 4x oversampling: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns_per_block,
        budget_ns,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns_per_block < budget_ns);
}

// -- #545: whole-sample latency, any block length, priming -------------------

fn test_signal(i: usize) f32 {
    // Two partials well inside the pass band, not periodic in a block.
    const t: f32 = @floatFromInt(i);
    return 0.6 * @sin(t * 0.0627) + 0.3 * @sin(t * 0.1931 + 1.0);
}

fn roundtrip(os: *Oversampler4x, four: bool, in: []const f32, out: []f32) void {
    var up: [BLOCK_SIZE * 4]f32 = undefined;
    if (four) {
        os.upsample_4x(in, up[0 .. in.len * 4]);
        os.downsample_4x(up[0 .. in.len * 4], out);
    } else {
        os.upsample_2x_only(in, up[0 .. in.len * 2]);
        os.downsample_2x_only(up[0 .. in.len * 2], out);
    }
}

const ODD_BLOCKS = [_]usize{ 128, 32, 7, 1, 64, 128, 17, 31, 100, 3 };

test "oversampling: a roundtrip is a whole number of samples late, 23 at 2x and 34 at 4x, in blocks of any length (#545)" {
    for ([_]bool{ false, true }) |four| {
        const d: usize = if (four) LATENCY_4X else LATENCY_2X;
        var os = Oversampler4x.init();
        var in: [BLOCK_SIZE]f32 = undefined;
        var out: [BLOCK_SIZE]f32 = undefined;
        var pos: usize = 0;
        var worst: f32 = 0.0;
        var worst_half_off: f32 = 0.0;
        for (0..4) |_| {
            for (ODD_BLOCKS) |n| {
                for (in[0..n], 0..) |*s, k| s.* = test_signal(pos + k);
                roundtrip(&os, four, in[0..n], out[0..n]);
                for (out[0..n], 0..) |y, k| {
                    const at = pos + k;
                    if (at < 200) continue; // the filters fill
                    worst = @max(worst, @abs(y - test_signal(at - d)));
                    // Half a sample off, as the even phase put the 4x roundtrip.
                    const half = 0.5 * (test_signal(at - d) + test_signal(at - d - 1));
                    worst_half_off = @max(worst_half_off, @abs(y - half));
                }
                pos += n;
            }
        }
        std.debug.print("\n[#545] {s}: largest error against the input {d} late {d:.6}, against half a sample later {d:.6}\n", .{ if (four) "4x" else "2x", d, worst, worst_half_off });
        try std.testing.expect(worst < 1e-3);
        try std.testing.expect(worst_half_off > 1e-2);
    }
}

test "oversampling: short blocks give exactly what whole blocks give (#545)" {
    for ([_]bool{ false, true }) |four| {
        const total = 1280;
        var whole: [total]f32 = undefined;
        var pieces: [total]f32 = undefined;
        var in: [total]f32 = undefined;
        for (&in, 0..) |*s, i| s.* = test_signal(i);

        var a = Oversampler4x.init();
        var i: usize = 0;
        while (i < total) : (i += BLOCK_SIZE) roundtrip(&a, four, in[i..][0..BLOCK_SIZE], whole[i..][0..BLOCK_SIZE]);

        var b = Oversampler4x.init();
        i = 0;
        var k: usize = 0;
        while (i < total) : (k += 1) {
            const n = @min(ODD_BLOCKS[k % ODD_BLOCKS.len], total - i);
            roundtrip(&b, four, in[i..][0..n], pieces[i..][0..n]);
            i += n;
        }
        try std.testing.expectEqualSlices(f32, &whole, &pieces);
    }
}

test "oversampling: a fresh oversampler run through PRIME_LEN samples of the past is one that ran all along (#545)" {
    for ([_]bool{ false, true }) |four| {
        const start = 600;
        var in: [start + BLOCK_SIZE]f32 = undefined;
        for (&in, 0..) |*s, i| s.* = test_signal(i);
        var running = Oversampler4x.init();
        var scratch: [BLOCK_SIZE]f32 = undefined;
        var i: usize = 0;
        while (i < start) {
            const n = @min(BLOCK_SIZE, start - i);
            roundtrip(&running, four, in[i..][0..n], scratch[0..n]);
            i += n;
        }
        var expect: [BLOCK_SIZE]f32 = undefined;
        roundtrip(&running, four, in[start..][0..BLOCK_SIZE], &expect);

        var fresh = Oversampler4x.init();
        roundtrip(&fresh, four, in[start - PRIME_LEN .. start], scratch[0..PRIME_LEN]);
        var got: [BLOCK_SIZE]f32 = undefined;
        roundtrip(&fresh, four, in[start..][0..BLOCK_SIZE], &got);
        try std.testing.expectEqualSlices(f32, &expect, &got);
    }
}

test "oversampling: the upsampled signal stands for the input UP_LATENCY samples late at the high rate (#545)" {
    for ([_]bool{ false, true }) |four| {
        var os = Oversampler4x.init();
        var in = [_]f32{0.0} ** 64;
        in[0] = 1.0;
        var up: [64 * 4]f32 = undefined;
        const len: usize = if (four) 64 * 4 else 64 * 2;
        if (four) os.upsample_4x(&in, up[0..len]) else os.upsample_2x_only(&in, up[0..len]);
        var at: usize = 0;
        for (up[0..len], 0..) |x, j| {
            if (@abs(x) > @abs(up[at])) at = j;
        }
        try std.testing.expectEqual(if (four) UP_LATENCY_4X else UP_LATENCY_2X, at);
    }
}

test "oversampling: delay_block delays across blocks of any length (#545)" {
    var tail = [_]f32{0.0} ** 40;
    var pos: usize = 0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (0..3) |_| {
        for (ODD_BLOCKS) |n| {
            for (buf[0..n], 0..) |*s, k| s.* = @floatFromInt(pos + k + 1);
            delay_block(&tail, buf[0..n], 23);
            for (buf[0..n], 0..) |y, k| {
                const at = pos + k;
                const want: f32 = if (at < 23) 0.0 else @floatFromInt(at - 23 + 1);
                try std.testing.expectEqual(want, y);
            }
            pos += n;
        }
    }
}
