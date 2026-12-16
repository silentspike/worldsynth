const std = @import("std");
const builtin = @import("builtin");

// -- Spectral Engine FFT (WP-057) ---------------------------------------------
// Allocation-free spectral processor with in-place radix-2 FFT/IFFT.
// Includes Freeze / Blur / Shift operators on magnitude+phase bins.

pub const FFT_SIZE: usize = 2048;
pub const HALF_SIZE: usize = FFT_SIZE / 2;
pub const BLOCK_SIZE: usize = 128;
pub const DEFAULT_SAMPLE_RATE: f32 = 44_100.0;

const FFT_1024: usize = 1024;
const FFT_4096: usize = 4096;

fn isPowerOfTwo(comptime n: usize) bool {
    return n != 0 and (n & (n - 1)) == 0;
}

fn bitReverseIndex(value: usize, bits: usize) usize {
    var src = value;
    var reversed: usize = 0;
    for (0..bits) |_| {
        reversed = (reversed << 1) | (src & 1);
        src >>= 1;
    }
    return reversed;
}

fn fillBitReverseTable(comptime N: usize, table: *[N]u16) void {
    comptime {
        if (!isPowerOfTwo(N)) {
            @compileError("FFT size must be a power of 2");
        }
        if (N > std.math.maxInt(u16)) {
            @compileError("bit-reverse table type too small");
        }
    }

    const bits: usize = @ctz(@as(usize, N));
    for (0..N) |i| {
        table[i] = @intCast(bitReverseIndex(i, bits));
    }
}

fn fillTwiddleTables(comptime N: usize, re: *[N / 2]f32, im: *[N / 2]f32) void {
    comptime {
        if (!isPowerOfTwo(N)) {
            @compileError("FFT size must be a power of 2");
        }
    }

    for (0..N / 2) |k| {
        const angle = (2.0 * std.math.pi * @as(f64, @floatFromInt(k))) / @as(f64, @floatFromInt(N));
        re[k] = @floatCast(@cos(angle));
        im[k] = @floatCast(-@sin(angle)); // Forward FFT twiddle: e^(-j*angle)
    }
}

fn fillHannWindow(comptime N: usize, win: *[N]f32) void {
    for (0..N) |i| {
        const phase = (2.0 * std.math.pi * @as(f64, @floatFromInt(i))) / @as(f64, @floatFromInt(N - 1));
        win[i] = @floatCast(0.5 - 0.5 * @cos(phase));
    }
}

fn fftInPlace(
    comptime N: usize,
    re: *[N]f32,
    im: *[N]f32,
    bitrev: *const [N]u16,
    tw_re: *const [N / 2]f32,
    tw_im: *const [N / 2]f32,
    inverse: bool,
) void {
    // Bit-reversal permutation.
    for (0..N) |i| {
        const j: usize = bitrev[i];
        if (j > i) {
            const tmp_re = re[i];
            const tmp_im = im[i];
            re[i] = re[j];
            im[i] = im[j];
            re[j] = tmp_re;
            im[j] = tmp_im;
        }
    }

    // Radix-2 decimation-in-time butterfly stages.
    var len: usize = 2;
    while (len <= N) : (len <<= 1) {
        const half = len >> 1;
        const tw_stride = N / len;
        var base: usize = 0;
        while (base < N) : (base += len) {
            for (0..half) |j| {
                const tw_idx = j * tw_stride;
                const wr = tw_re[tw_idx];
                const wi = if (inverse) -tw_im[tw_idx] else tw_im[tw_idx];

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

    if (inverse) {
        const inv_n = 1.0 / @as(f32, @floatFromInt(N));
        for (0..N) |i| {
            re[i] *= inv_n;
            im[i] *= inv_n;
        }
    }
}

fn sanitizeSampleRate(sample_rate: f32) f32 {
    if (!std.math.isFinite(sample_rate) or sample_rate < 1_000.0) {
        return DEFAULT_SAMPLE_RATE;
    }
    return sample_rate;
}

fn clamp01(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// What every transform of FFT_SIZE reads and none writes: one copy for all.
/// Each voice's own copies were 12 KB more to fetch for every frame.
const Tables = struct {
    bitrev: [FFT_SIZE]u16,
    twiddle_re: [HALF_SIZE]f32,
    twiddle_im: [HALF_SIZE]f32,
};
const TABLES: Tables = tables: {
    @setEvalBranchQuota(200_000);
    var t: Tables = undefined;
    fillBitReverseTable(FFT_SIZE, &t.bitrev);
    fillTwiddleTables(FFT_SIZE, &t.twiddle_re, &t.twiddle_im);
    break :tables t;
};

pub const SpectralEngine = struct {
    const Self = @This();

    sample_rate: f32,
    fft_buffer_re: [FFT_SIZE]f32,
    fft_buffer_im: [FFT_SIZE]f32,
    magnitude: [HALF_SIZE]f32,
    phase: [HALF_SIZE]f32,
    frozen_magnitude: [HALF_SIZE]f32,
    frozen_phase: [HALF_SIZE]f32,
    frozen: bool,

    pub fn init(sample_rate: f32) Self {
        return .{
            .sample_rate = sanitizeSampleRate(sample_rate),
            .fft_buffer_re = .{0.0} ** FFT_SIZE,
            .fft_buffer_im = .{0.0} ** FFT_SIZE,
            .magnitude = .{0.0} ** HALF_SIZE,
            .phase = .{0.0} ** HALF_SIZE,
            .frozen_magnitude = .{0.0} ** HALF_SIZE,
            .frozen_phase = .{0.0} ** HALF_SIZE,
            .frozen = false,
        };
    }

    pub fn reset(self: *Self) void {
        self.fft_buffer_re = .{0.0} ** FFT_SIZE;
        self.fft_buffer_im = .{0.0} ** FFT_SIZE;
        self.magnitude = .{0.0} ** HALF_SIZE;
        self.phase = .{0.0} ** HALF_SIZE;
        self.frozen_magnitude = .{0.0} ** HALF_SIZE;
        self.frozen_phase = .{0.0} ** HALF_SIZE;
        self.frozen = false;
    }

    pub fn fft(self: *Self, input: *const [FFT_SIZE]f32) void {
        for (0..FFT_SIZE) |i| {
            self.fft_buffer_re[i] = input[i];
            self.fft_buffer_im[i] = 0.0;
        }

        fftInPlace(
            FFT_SIZE,
            &self.fft_buffer_re,
            &self.fft_buffer_im,
            &TABLES.bitrev,
            &TABLES.twiddle_re,
            &TABLES.twiddle_im,
            false,
        );
        self.capturePolarFromComplex();
    }

    pub fn ifft(self: *Self, output: *[FFT_SIZE]f32) void {
        fftInPlace(
            FFT_SIZE,
            &self.fft_buffer_re,
            &self.fft_buffer_im,
            &TABLES.bitrev,
            &TABLES.twiddle_re,
            &TABLES.twiddle_im,
            true,
        );
        for (0..FFT_SIZE) |i| {
            output[i] = self.fft_buffer_re[i];
        }
    }

    fn capturePolarFromComplex(self: *Self) void {
        for (0..HALF_SIZE) |k| {
            const real = self.fft_buffer_re[k];
            const imag = self.fft_buffer_im[k];
            self.magnitude[k] = @sqrt(real * real + imag * imag);
            self.phase[k] = std.math.atan2(imag, real);
        }
    }

    fn rebuildComplexFromPolar(
        self: *Self,
        mag: *const [HALF_SIZE]f32,
        ph: *const [HALF_SIZE]f32,
    ) void {
        @memset(self.fft_buffer_re[0..], 0.0);
        @memset(self.fft_buffer_im[0..], 0.0);

        // DC bin (real-only).
        self.fft_buffer_re[0] = mag[0] * @cos(ph[0]);
        self.fft_buffer_im[0] = 0.0;

        // Positive frequencies and mirrored negative frequencies.
        for (1..HALF_SIZE) |k| {
            const real = mag[k] * @cos(ph[k]);
            const imag = mag[k] * @sin(ph[k]);
            self.fft_buffer_re[k] = real;
            self.fft_buffer_im[k] = imag;

            const mirror = FFT_SIZE - k;
            self.fft_buffer_re[mirror] = real;
            self.fft_buffer_im[mirror] = -imag;
        }

        // Nyquist (real-only) is not tracked in HALF_SIZE arrays.
        self.fft_buffer_re[HALF_SIZE] = 0.0;
        self.fft_buffer_im[HALF_SIZE] = 0.0;
    }

    pub fn freeze(self: *Self) void {
        self.frozen = true;
        self.frozen_magnitude = self.magnitude;
        self.frozen_phase = self.phase;
    }

    pub fn unfreeze(self: *Self) void {
        self.frozen = false;
    }

    pub fn blur(self: *Self, amount: f32) void {
        const clamped = clamp01(amount);
        const radius: usize = @intFromFloat(@round(clamped * 16.0));
        if (radius == 0) return;

        var blurred = self.magnitude;
        for (0..HALF_SIZE) |k| {
            const start = if (k > radius) k - radius else 0;
            const stop = @min(HALF_SIZE - 1, k + radius);
            var sum: f32 = 0.0;
            var count: usize = 0;
            var idx = start;
            while (idx <= stop) : (idx += 1) {
                sum += self.magnitude[idx];
                count += 1;
            }
            blurred[k] = sum / @as(f32, @floatFromInt(count));
        }

        self.magnitude = blurred;
        if (self.frozen) self.frozen_magnitude = self.magnitude;
    }

    pub fn shift(self: *Self, semitones: f32) void {
        if (!std.math.isFinite(semitones)) return;
        const ratio = std.math.pow(f32, 2.0, semitones / 12.0);
        if (!std.math.isFinite(ratio) or ratio <= 0.0) return;

        var shifted_mag: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;
        var shifted_phase: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;

        shifted_mag[0] = self.magnitude[0];
        shifted_phase[0] = self.phase[0];

        for (1..HALF_SIZE) |k| {
            const dst_f = @as(f32, @floatFromInt(k)) * ratio;
            const dst_i: i32 = @intFromFloat(@round(dst_f));
            if (dst_i <= 0 or dst_i >= HALF_SIZE) continue;

            const dst: usize = @intCast(dst_i);
            if (self.magnitude[k] > shifted_mag[dst]) {
                shifted_mag[dst] = self.magnitude[k];
                shifted_phase[dst] = self.phase[k];
            }
        }

        self.magnitude = shifted_mag;
        self.phase = shifted_phase;
        if (self.frozen) {
            self.frozen_magnitude = self.magnitude;
            self.frozen_phase = self.phase;
        }
    }

    pub fn process_block(self: *Self, input: *const [FFT_SIZE]f32, output: *[FFT_SIZE]f32) void {
        if (self.frozen) {
            self.rebuildComplexFromPolar(&self.frozen_magnitude, &self.frozen_phase);
        } else {
            self.fft(input);
            self.rebuildComplexFromPolar(&self.magnitude, &self.phase);
        }
        self.ifft(output);
    }

    /// Runtime helper for WP-190: render one FFT frame with explicit
    /// freeze/blur/shift control, while keeping the original frozen snapshot
    /// stable across successive blocks.
    pub fn render_frame(
        self: *Self,
        input: *const [FFT_SIZE]f32,
        output: *[FFT_SIZE]f32,
        freeze_enabled: bool,
        blur_amount: f32,
        shift_semitones: f32,
    ) void {
        if (freeze_enabled) {
            if (!self.frozen) {
                self.fft(input);
                self.freeze();
            }
            self.magnitude = self.frozen_magnitude;
            self.phase = self.frozen_phase;
        } else {
            if (self.frozen) self.unfreeze();
            self.fft(input);
        }

        const frozen_state = self.frozen;
        self.frozen = false;
        self.blur(blur_amount);
        self.shift(shift_semitones);
        self.frozen = frozen_state;

        self.rebuildComplexFromPolar(&self.magnitude, &self.phase);
        self.ifft(output);
    }
};

fn benchIterations(debug_iters: u64, safe_iters: u64, release_iters: u64) u64 {
    return switch (builtin.mode) {
        .Debug => debug_iters,
        .ReleaseSafe => safe_iters,
        .ReleaseFast, .ReleaseSmall => release_iters,
    };
}

fn benchBudgetNs(debug_budget: u64, safe_budget: u64, release_budget: u64) u64 {
    return switch (builtin.mode) {
        .Debug => debug_budget,
        .ReleaseSafe => safe_budget,
        .ReleaseFast, .ReleaseSmall => release_budget,
    };
}

fn genSine(comptime N: usize, freq: f32, sample_rate: f32) [N]f32 {
    var out: [N]f32 = undefined;
    var phase: f32 = 0.0;
    for (0..N) |i| {
        out[i] = @sin(2.0 * std.math.pi * phase);
        phase += freq / sample_rate;
        if (phase >= 1.0) phase -= 1.0;
    }
    return out;
}

fn benchForwardFftNs(comptime N: usize, iterations: u64) u64 {
    const input = genSine(N, 440.0, 44_100.0);
    var bitrev: [N]u16 = undefined;
    var tw_re: [N / 2]f32 = undefined;
    var tw_im: [N / 2]f32 = undefined;
    var re = input;
    var im: [N]f32 = .{0.0} ** N;

    fillBitReverseTable(N, &bitrev);
    fillTwiddleTables(N, &tw_re, &tw_im);

    for (0..128) |_| {
        fftInPlace(N, &re, &im, &bitrev, &tw_re, &tw_im, false);
    }

    const inv_n = 1.0 / @as(f32, @floatFromInt(N));
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |i| {
        fftInPlace(N, &re, &im, &bitrev, &tw_re, &tw_im, false);
        if ((i & 63) == 63) {
            for (0..N) |idx| {
                re[idx] *= inv_n;
                im[idx] *= inv_n;
            }
        }
        std.mem.doNotOptimizeAway(&re);
        std.mem.doNotOptimizeAway(&im);
    }

    return timer.read() / iterations;
}

fn overlapAdd1024Step(
    frame: *[FFT_1024]f32,
    overlap: *[FFT_1024]f32,
    phase: *f32,
    hann: *const [FFT_1024]f32,
    bitrev: *const [FFT_1024]u16,
    tw_re: *const [FFT_1024 / 2]f32,
    tw_im: *const [FFT_1024 / 2]f32,
) [BLOCK_SIZE]f32 {
    var block: [BLOCK_SIZE]f32 = undefined;
    for (&block) |*s| {
        s.* = @sin(2.0 * std.math.pi * phase.*) * 0.5;
        phase.* += 220.0 / 44_100.0;
        if (phase.* >= 1.0) phase.* -= 1.0;
    }

    std.mem.copyForwards(f32, frame[0 .. FFT_1024 - BLOCK_SIZE], frame[BLOCK_SIZE..FFT_1024]);
    @memcpy(frame[FFT_1024 - BLOCK_SIZE .. FFT_1024], block[0..]);

    var re: [FFT_1024]f32 = undefined;
    var im: [FFT_1024]f32 = .{0.0} ** FFT_1024;
    for (0..FFT_1024) |i| {
        re[i] = frame[i] * hann[i];
    }

    fftInPlace(FFT_1024, &re, &im, bitrev, tw_re, tw_im, false);

    // Minimal spectral operation (freeze-like pass-through: keep bins as-is).
    fftInPlace(FFT_1024, &re, &im, bitrev, tw_re, tw_im, true);

    for (0..FFT_1024) |i| {
        overlap[i] += re[i] * hann[i];
    }

    var out: [BLOCK_SIZE]f32 = undefined;
    @memcpy(out[0..], overlap[0..BLOCK_SIZE]);
    std.mem.copyForwards(f32, overlap[0 .. FFT_1024 - BLOCK_SIZE], overlap[BLOCK_SIZE..FFT_1024]);
    @memset(overlap[FFT_1024 - BLOCK_SIZE .. FFT_1024], 0.0);
    return out;
}

fn benchOverlapAddNs(iterations: u64) u64 {
    var frame: [FFT_1024]f32 = .{0.0} ** FFT_1024;
    var overlap: [FFT_1024]f32 = .{0.0} ** FFT_1024;
    var hann: [FFT_1024]f32 = undefined;
    var bitrev: [FFT_1024]u16 = undefined;
    var tw_re: [FFT_1024 / 2]f32 = undefined;
    var tw_im: [FFT_1024 / 2]f32 = undefined;
    var phase: f32 = 0.0;

    fillHannWindow(FFT_1024, &hann);
    fillBitReverseTable(FFT_1024, &bitrev);
    fillTwiddleTables(FFT_1024, &tw_re, &tw_im);

    for (0..64) |_| {
        _ = overlapAdd1024Step(&frame, &overlap, &phase, &hann, &bitrev, &tw_re, &tw_im);
    }

    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        var out = overlapAdd1024Step(&frame, &overlap, &phase, &hann, &bitrev, &tw_re, &tw_im);
        std.mem.doNotOptimizeAway(&out);
    }
    return timer.read() / iterations;
}

fn benchSpectralFreezeNs(iterations: u64) u64 {
    var engine = SpectralEngine.init(44_100.0);
    const base = genSine(FFT_SIZE, 440.0, 44_100.0);
    var output: [FFT_SIZE]f32 = undefined;

    engine.process_block(&base, &output);
    engine.freeze();

    var input = genSine(FFT_SIZE, 880.0, 44_100.0);
    for (0..64) |_| {
        engine.process_block(&input, &output);
    }

    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        engine.process_block(&input, &output);
        std.mem.doNotOptimizeAway(&output);
    }

    return timer.read() / iterations;
}

// -- Tests --------------------------------------------------------------------

test "AC-1: 440Hz sine peak appears near expected FFT bin" {
    var engine = SpectralEngine.init(44_100.0);
    const input = genSine(FFT_SIZE, 440.0, 44_100.0);
    engine.fft(&input);

    var max_bin: usize = 0;
    var max_mag: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        if (engine.magnitude[k] > max_mag) {
            max_mag = engine.magnitude[k];
            max_bin = k;
        }
    }

    const expected_bin = @as(f32, 440.0 * @as(f32, @floatFromInt(FFT_SIZE)) / 44_100.0);
    const expected_rounded: i32 = @intFromFloat(@round(expected_bin));
    const observed: i32 = @intCast(max_bin);
    const diff = @abs(observed - expected_rounded);

    std.debug.print("\n[AC-1] expected_bin~{d:.2}, observed_bin={}, diff={}\n", .{
        expected_bin,
        max_bin,
        diff,
    });

    try std.testing.expect(diff <= 1);
}

test "AC-2: freeze keeps spectral output constant across different inputs" {
    var engine = SpectralEngine.init(44_100.0);

    const input_a = genSine(FFT_SIZE, 330.0, 44_100.0);
    const input_b = genSine(FFT_SIZE, 987.0, 44_100.0);
    var input_c = genSine(FFT_SIZE, 1234.0, 44_100.0);
    for (0..FFT_SIZE) |i| {
        input_c[i] += 0.15 * @sin(0.07 * @as(f32, @floatFromInt(i)));
    }

    var out_a: [FFT_SIZE]f32 = undefined;
    var out_b: [FFT_SIZE]f32 = undefined;
    var out_c: [FFT_SIZE]f32 = undefined;

    engine.process_block(&input_a, &out_a);
    engine.freeze();
    engine.process_block(&input_b, &out_b);
    engine.process_block(&input_c, &out_c);

    var max_diff: f32 = 0.0;
    for (0..FFT_SIZE) |i| {
        const d = @abs(out_b[i] - out_c[i]);
        if (d > max_diff) max_diff = d;
    }

    std.debug.print("\n[AC-2] freeze max abs diff between frozen blocks: {d:.8}\n", .{max_diff});
    try std.testing.expect(max_diff < 1e-5);
}

test "AC-N1: FFT->IFFT roundtrip error is below 1e-5" {
    var engine = SpectralEngine.init(48_000.0);

    var input: [FFT_SIZE]f32 = undefined;
    for (0..FFT_SIZE) |i| {
        const t = @as(f32, @floatFromInt(i)) / 48_000.0;
        input[i] = 0.55 * @sin(std.math.tau * 220.0 * t) +
            0.27 * @sin(std.math.tau * 659.255 * t) +
            0.13 * @sin(std.math.tau * 1760.0 * t);
    }

    var output: [FFT_SIZE]f32 = undefined;
    engine.fft(&input);
    engine.ifft(&output);

    var max_err: f32 = 0.0;
    for (0..FFT_SIZE) |i| {
        const err = @abs(output[i] - input[i]);
        if (err > max_err) max_err = err;
    }

    std.debug.print("\n[AC-N1] roundtrip max_err={d:.8}\n", .{max_err});
    try std.testing.expect(max_err < 1e-5);
}

test "blur smooths neighboring magnitudes and shift moves peaks up" {
    var engine = SpectralEngine.init(44_100.0);
    const input = genSine(FFT_SIZE, 220.0, 44_100.0);
    engine.fft(&input);

    const before = engine.magnitude[10];
    engine.blur(0.5);
    const after = engine.magnitude[10];
    try std.testing.expect(after != before);

    var peak_before: usize = 0;
    var peak_mag_before: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        if (engine.magnitude[k] > peak_mag_before) {
            peak_mag_before = engine.magnitude[k];
            peak_before = k;
        }
    }

    engine.shift(12.0);

    var peak_after: usize = 0;
    var peak_mag_after: f32 = 0.0;
    for (0..HALF_SIZE) |k| {
        if (engine.magnitude[k] > peak_mag_after) {
            peak_mag_after = engine.magnitude[k];
            peak_after = k;
        }
    }

    try std.testing.expect(peak_after > peak_before);
}

test "benchmark: FFT 1024 forward under threshold" {
    const iters = benchIterations(2_000, 8_000, 40_000);
    const ns = benchForwardFftNs(FFT_1024, iters);
    const budget = benchBudgetNs(
        180_000, // debug
        25_000, // release-safe
        75_000, // release-fast/small (max(remote 5931, local 37046) × 2x headroom)
    );

    std.debug.print("\n[WP-057] fft1024: {}ns (budget: {}ns, mode={s})\n", .{
        ns,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns < budget);
}

test "benchmark: FFT 2048 forward under threshold" {
    const iters = benchIterations(1_200, 5_000, 25_000);
    const ns = benchForwardFftNs(FFT_SIZE, iters);
    const budget = benchBudgetNs(
        320_000, // debug
        50_000, // release-safe
        170_000, // release-fast/small (max(remote 12640, local 84164) × 2x headroom)
    );

    std.debug.print("\n[WP-057] fft2048: {}ns (budget: {}ns, mode={s})\n", .{
        ns,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns < budget);
}

test "benchmark: FFT 4096 forward under threshold" {
    const iters = benchIterations(600, 2_500, 12_000);
    const ns = benchForwardFftNs(FFT_4096, iters);
    const budget = benchBudgetNs(
        650_000, // debug
        95_000, // release-safe
        350_000, // release-fast/small (max(remote 28943, local 173478) × 2x headroom)
    );

    std.debug.print("\n[WP-057] fft4096: {}ns (budget: {}ns, mode={s})\n", .{
        ns,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns < budget);
}

test "benchmark: overlap-add pipeline 128->1024 under threshold" {
    const iters = benchIterations(900, 4_000, 20_000);
    const ns = benchOverlapAddNs(iters);
    const budget = benchBudgetNs(
        500_000, // debug
        60_000, // release-safe
        180_000, // release-fast/small (max(remote 12785, local 87694) × 2x headroom)
    );

    std.debug.print("\n[WP-057] overlap-add 128->1024: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns < budget);
}

test "AC-B1 benchmark: spectral freeze under threshold" {
    const iters = benchIterations(700, 3_000, 14_000);
    const ns = benchSpectralFreezeNs(iters);
    const budget = benchBudgetNs(
        1_300_000, // debug
        140_000, // release-safe
        200_000, // release-fast/small (max(remote 16086, local 98107) × 2x headroom)
    );

    std.debug.print("\n[WP-057] spectral freeze: {}ns/block (budget: {}ns, mode={s})\n", .{
        ns,
        budget,
        @tagName(builtin.mode),
    });
    try std.testing.expect(ns < budget);
}

// -- Phase vocoder (#530) ---------------------------------------------------
//
// The spectral oscillator heard its frames one after the other: each 2048
// samples a new inverse FFT, unwindowed, played back to back, so every frame
// boundary was a jump (a click 21 times a second), and a frozen frame was
// the same 46 ms repeated, a buzz. Here the source is analysed every HOP
// samples through a Hann window, each bin's true frequency is taken from the
// advance of its phase over the hop, and the output is resynthesised with
// phases that run on at those frequencies, windowed again and overlapped
// four times. Frozen, the magnitudes and frequencies stand and the phases go
// on: a held sound, not a loop. Shifted, each bin moves to its frequency
// times the ratio and runs at that frequency.

pub const HOP: usize = FFT_SIZE / 4;
/// The periodic Hann window squared, overlapped at HOP, sums to 1.5.
const OLA_GAIN: f32 = 1.0 / 1.5;
/// Bins that run free add up incoherently over the four overlaps: their
/// power is the sum of the fourth powers of the window (4 · 35/128) against
/// the square of the sum of its squares (1.5²) for a coherent partial. Their
/// magnitudes are raised by the root of the ratio, and the wash keeps the
/// level of what it smears.
const FREE_GAIN: f32 = 1.0 / @sqrt((4.0 * 35.0 / 128.0) / (1.5 * 1.5));
/// What a frame adds to the overlap-add in each of its quarters: the mean of
/// the window squared there, over their sum of 1.5 (the two in the middle,
/// and the two at the ends).
const QUARTER_MIDDLE: f32 = (0.375 + 1.0 / std.math.pi) / 1.5;
const QUARTER_END: f32 = (0.375 - 1.0 / std.math.pi) / 1.5;
const QUARTERS = [4]f32{ QUARTER_END, QUARTER_MIDDLE, QUARTER_MIDDLE, QUARTER_END };
/// The mean square of a sound from the sum of the squares of its magnitudes
/// in a frame: a partial of amplitude A, analysed through the Hann window,
/// has 1.5 (A FFT_SIZE / 4)^2.
const POWER_OF_FRAME: f32 = 16.0 / (3.0 * @as(f32, FFT_SIZE) * @as(f32, FFT_SIZE));
/// The level under a blur follows over this many hops: 10 are 116 ms at
/// 44.1 kHz, seven periods of the lowest key of 65 Hz.
const LEVEL_HOPS: u8 = 10;
/// Octaves of shift from one hop to the next from which on the level is
/// measured anew.
const SHIFT_LEAPS: f32 = 1.0;
/// The power due against its mean from which a sound begins anew: 6 dB, over
/// anything a held sound does. Two that beat get there out of the rest
/// between two beats, where there was as little to measure.
const LEVEL_ANEW: f32 = 4.0;
/// The least gain, 60 dB down: where nothing was due, what came out is none
/// of the sound.
const LEVEL_LEAST: f32 = 1e-3;
/// A shift moves when it goes further than a tenth of a semitone in a hop.
const SHIFT_MOVES: f32 = 0.1 / 12.0;
/// The hops a frame at another shift than the one before lies in with it.
const SHIFT_MIXES: u8 = 3;

/// How far beyond the half bin a peak keeps the way it went the frame before.
/// On the half itself the last digit of its frequency decided anew in every
/// frame: frames half a bin to this side and to that do not add up to a sine,
/// and 12 dB under it lay a rattle at the rate of the frames.
const MOVE_STAYS: f32 = 0.125;
const NO_MOVE: i16 = std.math.maxInt(i16);
/// What is louder in the source, or no number, counts as silence. A phase that
/// is no number would stay one from frame to frame, and the voice with it; up
/// to here the squares in a frame stay far from the end of an f32.
const LOUDEST: f32 = 1.0e6;

/// What a partial loses whose frames stand `off` bins beside its pitch, made
/// up for: one over the transform of the two windows there (a Hann squared),
/// 0.863 dB half a bin off and 1.353 dB five eighths. The polynomial is
/// within 0.001 dB of it up to there.
inline fn lobe_gain(off: f32) f32 {
    const x = @min(off * off, (0.5 + MOVE_STAYS) * (0.5 + MOVE_STAYS));
    return 1.0 + x * (0.39306 + x * 0.09949);
}

fn wrap_pi(x: f32) f32 {
    return x - std.math.tau * @round(x / std.math.tau);
}

/// The periodic Hann window: overlapped, its squares add up to a constant.
const WINDOW: [FFT_SIZE]f32 = window: {
    @setEvalBranchQuota(20_000);
    var w: [FFT_SIZE]f32 = undefined;
    for (&w, 0..) |*v, i| {
        const x = std.math.tau * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(FFT_SIZE));
        v.* = @floatCast(0.5 - 0.5 * @cos(x));
    }
    break :window w;
};

/// The frequency of each peak as the mean of its own and its neighbours'
/// beside it, each by its power. A partial that swells while a frame is taken
/// has lines on both sides, the bin of the peak lies nearer to one of them,
/// and its phase goes on too fast or too slow: up to 8 cents at 96 kHz for
/// the built-in material, 0.6 with its neighbours, which err the other way.
/// While the sound goes on that evens out from frame to frame; a held frame
/// stays there. A neighbour that goes elsewhere belongs to another partial.
fn settle_peaks(mag: *const [HALF_SIZE]f32, freq: *[HALF_SIZE]f32) void {
    const same: f32 = 0.25 * std.math.tau * @as(f32, @floatFromInt(HOP)) / @as(f32, @floatFromInt(FFT_SIZE));
    var before = freq[0];
    for (1..HALF_SIZE - 1) |k| {
        const own = freq[k];
        defer before = own;
        if (mag[k] < mag[k - 1] or mag[k] < mag[k + 1]) continue;
        // Their distance to the peak's, so that a whole one stays as it is.
        var sum: f32 = 0.0;
        var power = mag[k] * mag[k];
        for ([_]f32{ before, freq[k + 1] }, [_]f32{ mag[k - 1], mag[k + 1] }) |f, m| {
            if (@abs(f - own) >= same) continue;
            sum += m * m * (f - own);
            power += m * m;
        }
        if (power > 0.0) freq[k] = own + sum / power;
    }
}

/// Holds only what one frame leaves for the next. With three oscillators and
/// 64 voices there are 192 of these in use: with the tables and the buffers of
/// the transform in each, they did not fit the cache, and a block that only
/// copies ready samples waited for memory.
pub const PhaseVocoder = struct {
    const Self = @This();

    /// The analysis phase of each bin in the frame before.
    last_phase: [HALF_SIZE]f32,
    /// The phase of each bin as it is played.
    play_phase: [HALF_SIZE]f32,
    /// The bins each bin was moved by in the frame before (NO_MOVE: none).
    last_move: [HALF_SIZE]i16,
    /// What a frozen frame holds: magnitudes and frequencies (radians a hop).
    held_mag: [HALF_SIZE]f32,
    held_freq: [HALF_SIZE]f32,
    held_phase: [HALF_SIZE]f32,
    /// The magnitudes as blur hears them: smoothed over the frames.
    blur_mag: [HALF_SIZE]f32,
    /// The phases of the bins the blur sets free, each at its own centre.
    free_phase: [HALF_SIZE]f32,
    /// The blur's level: the overlap-add of the levels the frames came with
    /// (`level_ola`, the hop that is ready first), the power there should be
    /// and there is, smoothed over the hops since the blur came on, and the
    /// gain.
    level_ola: [4]f32,
    power_due: f32,
    power_heard: f32,
    /// The highest power due since the sound began.
    power_top: f32,
    level_hops: u8,
    /// Under the blur nothing has begun to sound yet.
    level_waits: bool,
    level_gain: f32,
    /// Hops until no frame of the blur is left in the overlap-add.
    level_left: u8,
    /// The shift of the last frame as a ratio (0: none yet), and the hops in
    /// which frames of different shifts still lie over each other.
    shift_ratio: f32,
    shift_mixed: u8,
    /// The shift went so far with the last frame that the sound is another.
    shift_leaps: bool,
    frozen: bool,
    /// Has analysed a frame (the first knows no phase before it).
    primed: bool,
    /// The overlap-add of the frames, and the samples of it that are ready.
    ola: [FFT_SIZE]f32,
    ready: [HOP]f32,
    ready_at: usize,
    /// Moves the next voice's samples on by a block of them. A whole number of
    /// pages from voice to voice would put them all in the same few places of
    /// the cache.
    apart: [566]u8 = undefined,

    pub fn init() Self {
        var self: Self = undefined;
        self.reset();
        return self;
    }

    pub fn reset(self: *Self) void {
        self.last_phase = .{0.0} ** HALF_SIZE;
        self.play_phase = .{0.0} ** HALF_SIZE;
        self.last_move = .{NO_MOVE} ** HALF_SIZE;
        self.held_mag = .{0.0} ** HALF_SIZE;
        self.held_freq = .{0.0} ** HALF_SIZE;
        self.held_phase = .{0.0} ** HALF_SIZE;
        self.blur_mag = .{0.0} ** HALF_SIZE;
        self.free_phase = .{0.0} ** HALF_SIZE;
        self.level_ola = .{0.0} ** 4;
        self.power_due = 0.0;
        self.power_heard = 0.0;
        self.power_top = 0.0;
        self.level_hops = 0;
        self.level_waits = false;
        self.level_gain = 1.0;
        self.level_left = 0;
        self.shift_ratio = 0.0;
        self.shift_mixed = 0;
        self.shift_leaps = false;
        self.frozen = false;
        self.primed = false;
        self.ola = .{0.0} ** FFT_SIZE;
        self.ready = .{0.0} ** HOP;
        self.ready_at = HOP;
    }

    /// `out.len` samples, a frame analysed from the source whenever the ready
    /// ones run out: the newest FFT_SIZE samples where the frame begins,
    /// asked for by `fill(ctx, done, frame)` with the sample of `out` it
    /// begins at. Frames are to be a HOP apart in the source as they are in
    /// the sound, or their phases tell a wrong pitch.
    pub fn render(
        self: *Self,
        ctx: anytype,
        comptime fill: fn (@TypeOf(ctx), usize, *[FFT_SIZE]f32) void,
        freeze_on: bool,
        blur_amount: f32,
        shift_semitones: f32,
        out: []f32,
    ) void {
        var done: usize = 0;
        while (done < out.len) {
            if (self.ready_at == HOP) {
                var source: [FFT_SIZE]f32 = undefined;
                fill(ctx, done, &source);
                self.next_frame(&source, freeze_on, blur_amount, shift_semitones);
            }
            const n = @min(out.len - done, HOP - self.ready_at);
            @memcpy(out[done..][0..n], self.ready[self.ready_at..][0..n]);
            self.ready_at += n;
            done += n;
        }
    }

    fn next_frame(self: *Self, heard: *const [FFT_SIZE]f32, freeze_on: bool, blur_amount: f32, shift_semitones: f32) void {
        const expected_step: f32 = std.math.tau * @as(f32, @floatFromInt(HOP)) / @as(f32, @floatFromInt(FFT_SIZE));
        // Analysis, unless frozen: the held frame stands.
        var mag: [HALF_SIZE]f32 = undefined;
        var freq: [HALF_SIZE]f32 = undefined;
        var phase: [HALF_SIZE]f32 = undefined;
        const first = !self.primed;
        var transform: SpectralEngine = undefined;
        // The level in each quarter of the frame, where it lies: a sound that
        // begins late in a frame is not heard from its start.
        var levels: ?[4]f32 = null;
        var source: [FFT_SIZE]f32 = undefined;
        if (!(freeze_on and self.frozen)) {
            // Without its mean: bin 0 is not played, but a steady part of the
            // source leaks into the bins beside it, the blur spreads it
            // further, and it counts in the level that is due: a tone of 0.01
            // on an offset of 0.1 came out up to 25 dB too loud.
            // The window adds up to half its length.
            // What is no number, or beyond any sound, is silence, and that
            // before the mean: in it one such sample would be the whole frame.
            for (&source, heard) |*y, x| y.* = if (@abs(x) <= LOUDEST) x else 0.0;
            const mean = sum_of_products(&source, &WINDOW) / (FFT_SIZE / 2);
            for (&source) |*y| y.* -= mean;
            var windowed: [FFT_SIZE]f32 = undefined;
            for (&windowed, &source, &WINDOW) |*w, x, win| w.* = x * win;
            transform.fft(&windowed);
            for (0..HALF_SIZE) |k| {
                const expected = expected_step * @as(f32, @floatFromInt(k));
                const ph = transform.phase[k];
                freq[k] = if (self.primed) expected + wrap_pi(ph - self.last_phase[k] - expected) else expected;
                self.last_phase[k] = ph;
                mag[k] = transform.magnitude[k];
                phase[k] = ph;
            }
            self.primed = true;
            // A frame is held once its frequencies are known: the first
            // knows only its bins' centres.
            if (freeze_on and !first) {
                self.held_mag = mag;
                self.held_freq = freq;
                settle_peaks(&mag, &self.held_freq);
                self.held_phase = phase;
                self.frozen = true;
            } else self.frozen = false;
        }
        if (self.frozen) {
            mag = self.held_mag;
            freq = self.held_freq;
            phase = self.held_phase;
        } else {
            // Filled first, then set: `undefined` would leave open whether it
            // is null, and an optimized build took it for null every time.
            var quarters: [4]f32 = undefined;
            for (&quarters, 0..) |*level, q| {
                const quarter = source[q * HOP ..][0..HOP];
                level.* = @sqrt(sum_of_products(quarter, quarter) / @as(f32, HOP));
            }
            levels = quarters;
        }
        // Blur smears the sound in frequency and in time: the magnitudes
        // are averaged over neighbouring bins and smoothed over the frames,
        // and the bins between the peaks lose their lock to them (below):
        // a wash, not the same partials with a wider window.
        const blur = clamp01(blur_amount);
        // Asked for by the blur, and by a held frame for its level.
        const energy_before = if (blur > 0.0 or levels == null) sum_of_products(&mag, &mag) else 0.0;
        blur_bins(&mag, blur);
        if (blur > 0.0) {
            const keep = 0.9 * blur;
            var energy_after: f32 = 0.0;
            for (&self.blur_mag, &mag) |*held, *m| {
                held.* = keep * held.* + (1.0 - keep) * m.*;
                m.* = held.*;
                energy_after += m.* * m.*;
            }
            // The spread bins no longer add up coherently: the wash keeps
            // the frame's energy, not its sum of magnitudes (blur 0.9 fell
            // 20 dB and the voice went quiet).
            if (energy_after > 1e-20) {
                const gain = @sqrt(energy_before / energy_after);
                for (&mag) |*m| m.* *= gain;
            }
        } else self.blur_mag = mag;
        const ratio = std.math.pow(f32, 2.0, std.math.clamp(shift_semitones, -60.0, 60.0) / 12.0);
        self.shift_mixed -|= 1;
        const shift_way = if (self.shift_ratio > 0.0) @abs(@log2(ratio / self.shift_ratio)) else 0.0;
        if (shift_way > SHIFT_MOVES) self.shift_mixed = SHIFT_MIXES;
        self.shift_leaps = shift_way > SHIFT_LEAPS;
        self.shift_ratio = ratio;
        const top: f32 = @as(f32, @floatFromInt(HALF_SIZE)) - 0.5;

        // The peaks of the spectrum and, for every bin, the peak it belongs
        // to (the nearest local maximum, split at the lowest bin between).
        var owner: [HALF_SIZE]u16 = undefined;
        {
            var last_peak: usize = 0;
            var k: usize = 1;
            owner[0] = 0;
            while (k < HALF_SIZE) : (k += 1) {
                // Bin 1 is a peak when it is not under bin 2: the DC bin
                // below it is no peak to be over. A spectrum that only falls
                // from the bottom (a wash of blur 0.9 at 48 kHz) had no peak
                // above bin 0, every bin belonged to none, and the voice was
                // silent.
                const rises = k == 1 or mag[k] > mag[k - 1];
                const is_peak = rises and (k + 1 == HALF_SIZE or mag[k] >= mag[k + 1]);
                if (is_peak) {
                    if (last_peak == 0) {
                        // The bins under the first peak are its own.
                        var b: usize = 1;
                        while (b < k) : (b += 1) owner[b] = @intCast(k);
                    } else {
                        // Between the last peak and this one, the lowest bin splits.
                        var low = last_peak;
                        var b = last_peak;
                        while (b < k) : (b += 1) {
                            if (mag[b] < mag[low]) low = b;
                        }
                        // No bin between them is lower: two bins of the same
                        // height on the way up, and the last peak is none. Its
                        // bins below it kept it for their peak, and where it
                        // moves was never worked out.
                        if (low == last_peak) {
                            while (low > 1 and owner[low - 1] == last_peak) low -= 1;
                        }
                        b = low;
                        while (b < k) : (b += 1) owner[b] = @intCast(k);
                    }
                    last_peak = k;
                }
                owner[k] = @intCast(last_peak);
            }
        }

        // Synthesis. Each peak with the bins it owns moves as a whole by the
        // whole bins nearest the way its frequency goes (the lobe keeps its
        // shape: scaling every bin's index spread a lobe over every other
        // bin, Laroche and Dolson's peak shifting). Its frequency, and not
        // the bin it stands in: that is up to half a bin off, times the
        // ratio, and from two bins off a partial sounded a hop's rate
        // beside its pitch (1666 Hz for 1760, three octaves up at 48 kHz).
        // A peak's phase runs on
        // at its frequency times the ratio from the phase it had where it
        // lands; the bins around it keep their phase against it as analysed
        // (identity phase locking), so a partial stays one partial.
        var out_mag: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;
        var out_phase: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;
        var strongest: [HALF_SIZE]f32 = .{0.0} ** HALF_SIZE;
        var free_bins: [HALF_SIZE]bool = .{false} ** HALF_SIZE;
        var peak_phase: [HALF_SIZE]f32 = undefined;
        var peak_move: [HALF_SIZE]isize = undefined;
        var peak_gain: [HALF_SIZE]f32 = undefined;
        for (1..HALF_SIZE) |k| {
            if (owner[k] != k) continue;
            const at = freq[k] / expected_step;
            const way = at * (ratio - 1.0);
            var move: isize = @intFromFloat(@round(way));
            const before = self.last_move[k];
            if (before != NO_MOVE) {
                if (@abs(way - @as(f32, @floatFromInt(before))) < 0.5 + MOVE_STAYS) move = before;
            }
            const dst = @as(isize, @intCast(k)) + move;
            if (at * ratio >= top or dst >= HALF_SIZE) {
                peak_move[k] = std.math.maxInt(isize);
                continue;
            }
            peak_move[k] = move;
            peak_gain[k] = if (first) 1.0 else lobe_gain(way - @as(f32, @floatFromInt(move)));
            peak_phase[k] = if (first) phase[k] else wrap_pi(self.play_phase[@intCast(@max(dst, 0))] + freq[k] * ratio);
        }
        self.last_move = .{NO_MOVE} ** HALF_SIZE;
        // What the shift moves out of the band, at the top or at the bottom,
        // is gone; the level of the rest stays. Both are sums: as the
        // difference of two that are nearly the same, what was left of a
        // sound moved out whole was the rounding, and the gain 1005.
        var energy_played: f32 = 0.0;
        var energy_kept: f32 = 0.0;
        for (1..HALF_SIZE) |k| {
            const p = owner[k];
            if (p == 0) continue;
            energy_played += mag[k] * mag[k];
            if (peak_move[p] == std.math.maxInt(isize)) continue;
            // The first frame went by the bins' centres: nothing to keep to.
            if (!first) self.last_move[k] = @intCast(peak_move[p]);
            const dst_i = @as(isize, @intCast(k)) + peak_move[p];
            if (dst_i <= 0 or dst_i >= HALF_SIZE) continue;
            energy_kept += mag[k] * mag[k];
            const dst: usize = @intCast(dst_i);
            // The main lobe of a Hann window is two bins either side: it
            // stays locked, what the blur spread beyond it runs free, on the
            // middle of its bin: there its frames lose nothing to make up for.
            const free = blur > 0.0 and (k > p + 2 or k + 2 < p);
            out_mag[dst] += if (free) mag[k] else mag[k] * peak_gain[p];
            if (mag[k] > strongest[dst]) {
                strongest[dst] = mag[k];
                out_phase[dst] = wrap_pi(peak_phase[p] + (phase[k] - phase[p]));
            }
            if (free) free_bins[dst] = true;
        }
        // Under blur the bins between the peaks run free, each at its own
        // centre frequency: their phases no longer add up to the partial.
        for (0..HALF_SIZE) |k| {
            self.free_phase[k] = wrap_pi(self.free_phase[k] + expected_step * @as(f32, @floatFromInt(k)) + 0.5 * @as(f32, @floatFromInt(k * k % 7)));
            if (free_bins[k]) {
                out_phase[k] = self.free_phase[k];
                out_mag[k] *= FREE_GAIN;
            }
        }
        self.play_phase = out_phase;
        transform.rebuildComplexFromPolar(&out_mag, &out_phase);
        var y: [FFT_SIZE]f32 = undefined;
        transform.ifft(&y);
        for (&y, &WINDOW) |*v, win| v.* *= win * OLA_GAIN;
        // 60 dB down there is nothing left whose level could be kept.
        const left = if (energy_kept > 1e-6 * energy_played) @sqrt(energy_kept / energy_played) else 0.0;
        if (levels) |*quarters| {
            for (quarters) |*level| level.* *= left;
        } else levels = .{left * @sqrt(energy_before * POWER_OF_FRAME)} ** 4; // the held frame sounds evenly
        if (blur > 0.0) {
            // What the blur spreads to the ends of the frame the window cuts
            // away. That is known from the frame alone, at once.
            var due: f32 = 0.0;
            var got: f32 = 0.0;
            for (0..4) |q| {
                const level = levels.?[q];
                for (y[q * HOP ..][0..HOP], WINDOW[q * HOP ..][0..HOP]) |v, win| {
                    const whole = level * win * win * OLA_GAIN;
                    due += whole * whole;
                    got += v * v;
                }
            }
            if (got > 1e-20) {
                const whole = @sqrt(due / got);
                for (&y) |*v| v.* *= whole;
            }
        }
        for (&self.ola, y) |*o, v| o.* += v;
        @memcpy(&self.ready, self.ola[0..HOP]);
        std.mem.copyForwards(f32, self.ola[0 .. FFT_SIZE - HOP], self.ola[HOP..]);
        @memset(self.ola[FFT_SIZE - HOP ..], 0.0);
        self.ready_at = 0;
        self.keep_level(blur > 0.0, &levels.?);
    }

    /// The level of the ready samples under a blur. The blur keeps the
    /// energy of the bins, and that is not the level: the bins that stay
    /// locked to a peak add up or cancel as their phases stand, and two peaks
    /// may play one partial. By key, rate and blur the sound was 1 to 8 dB
    /// quieter than without. So what comes out is measured and brought to
    /// what went in, `levels` the newest frame's, quarter by quarter. Without
    /// a blur or a shift the two are the same, also where a sound begins.
    fn keep_level(self: *Self, blurred: bool, levels: *const [4]f32) void {
        var from_silence = true;
        for (self.level_ola) |level| from_silence = from_silence and level == 0.0;
        for (&self.level_ola, levels, QUARTERS) |*sum, level, q| sum.* += level * q;
        const amp = self.level_ola[0];
        std.mem.copyForwards(f32, self.level_ola[0..3], self.level_ola[1..]);
        self.level_ola[3] = 0.0;
        var from = self.level_gain;
        if (blurred) {
            if (from_silence) {
                self.level_waits = true;
                self.power_due = 0.0;
                self.power_heard = 0.0;
                self.power_top = 0.0;
                self.level_hops = 0;
                self.level_gain = 1.0;
                from = 1.0;
            }
            self.level_left = self.level_ola.len;
            // The blur smears a beginning to the front, into a hop where
            // nothing is due yet: that says nothing about the level.
            if (self.level_waits and amp == 0.0) return;
            // It comes on under a sound: the gain goes on from where it is.
            // A hop is shorter than a period of a low key, and its level
            // alone would be a step.
            if (!self.level_waits and self.level_hops == 0) {
                self.power_due = amp * amp;
                self.power_heard = self.power_due / (from * from);
                self.level_hops = LEVEL_HOPS;
            }
            // A sound that comes back out of near silence, shifted back into
            // the band or after a rest, begins anew: the gain of the little
            // that was left says nothing about it, and stood for ten hops.
            // Nor does the gain of a pitch octaves away: at the bottom of the
            // spectrum the blur takes 6 dB, which a note back from there had
            // on top (3.05 dB, 98 Hz from -48 semitones to 0).
            if (!self.level_waits and (self.shift_leaps or amp * amp > LEVEL_ANEW * self.power_due)) {
                self.power_due = 0.0;
                self.power_heard = 0.0;
                self.power_top = 0.0;
                self.level_hops = 0;
            }
            self.level_waits = false;
            var heard: f32 = 0.0;
            for (self.ready) |v| heard += v * v;
            heard /= @as(f32, HOP);
            if (self.level_hops < LEVEL_HOPS) self.level_hops += 1;
            // Frames of different shifts lie over each other at different
            // pitches and lose up to 3 dB, with a blur and without. That is
            // not the blur's: while the shift moves the gain may fall but not
            // rise, and what was lost then is not made up for afterwards. It
            // was, and where the frames met again the sound was 3 dB too loud.
            const moving = self.shift_mixed != 0;
            const most = if (self.level_hops <= 1) 1.0 else self.level_gain;
            if (moving) heard = @max(heard, amp * amp / (most * most));
            const share = 1.0 / @as(f32, @floatFromInt(self.level_hops));
            self.power_due += share * (amp * amp - self.power_due);
            self.power_heard += share * (heard - self.power_heard);
            self.power_top = @max(self.power_top, amp * amp);
            const known = @as(f32, @floatFromInt(self.level_hops)) / @as(f32, LEVEL_HOPS);
            const prior = @as(f32, LEVEL_HOPS) * (1.0 - known) * self.power_top;
            if (self.power_heard + prior > 1e-20) {
                // Never 0, the next hops divide by it.
                const wants = @max(LEVEL_LEAST, @sqrt((self.power_due + prior) / (self.power_heard + prior)));
                self.level_gain = if (moving) @min(wants, most) else wants;
            }
            if (from_silence) from = self.level_gain;
        } else if (self.level_left > 0) {
            // Back to 1 as the frames of the blur go out.
            self.level_hops = 0;
            self.level_gain += (1.0 - self.level_gain) / @as(f32, @floatFromInt(self.level_left));
            self.level_left -= 1;
            if (self.level_left == 0) self.level_gain = 1.0;
        }
        if (from == 1.0 and self.level_gain == 1.0) return;
        const step = (self.level_gain - from) / @as(f32, HOP);
        for (&self.ready, 1..) |*v, i| v.* *= from + step * @as(f32, @floatFromInt(i));
    }
};

/// The sum of the products of two lists, 32 of them at a time.
fn sum_of_products(a: []const f32, b: []const f32) f32 {
    const V = @Vector(8, f32);
    comptime std.debug.assert(HALF_SIZE % 32 == 0 and HOP % 32 == 0);
    var sums = [_]V{@splat(0.0)} ** 4;
    var i: usize = 0;
    while (i + 32 <= a.len) : (i += 32) {
        for (&sums, 0..) |*sum, k| sum.* += @as(V, a[i + 8 * k ..][0..8].*) * @as(V, b[i + 8 * k ..][0..8].*);
    }
    return @reduce(.Add, (sums[0] + sums[1]) + (sums[2] + sums[3]));
}

fn blur_bins(mag: *[HALF_SIZE]f32, amount: f32) void {
    const radius: usize = @intFromFloat(@round(clamp01(amount) * 16.0));
    if (radius == 0) return;
    // A running sum over 2·radius + 1 bins (fewer at the ends).
    var prefix: [HALF_SIZE + 1]f32 = undefined;
    prefix[0] = 0.0;
    for (mag, 0..) |m, k| prefix[k + 1] = prefix[k] + m;
    for (mag, 0..) |*m, k| {
        const lo = k -| radius;
        // usize: @min with the constant narrows to u10, and hi + 1 overflowed.
        const hi: usize = @min(HALF_SIZE - 1, k + radius);
        m.* = (prefix[hi + 1] - prefix[lo]) / @as(f32, @floatFromInt(hi + 1 - lo));
    }
}

const PvTestSource = struct {
    freq: f64,
    at: usize = 0,
    fn fill(self: *PvTestSource, _: usize, frame: *[FFT_SIZE]f32) void {
        // The newest FFT_SIZE samples of a sine that advances a hop each call.
        self.at += HOP;
        for (frame, 0..) |*v, i| {
            const t: f64 = @floatFromInt(self.at + i);
            v.* = @floatCast(0.5 * @sin(std.math.tau * self.freq * t));
        }
    }
};

/// Level (dB re the fit) of what in `x` is not a sine at `f` (cycles a sample).
fn pv_residue_db(x: []const f32, f: f64) f64 {
    var ss: f64 = 0;
    var sc: f64 = 0;
    var cc: f64 = 0;
    var xs: f64 = 0;
    var xc: f64 = 0;
    for (x, 0..) |v, i| {
        const t: f64 = @floatFromInt(i);
        const s = @sin(std.math.tau * f * t);
        const c = @cos(std.math.tau * f * t);
        ss += s * s;
        sc += s * c;
        cc += c * c;
        xs += v * s;
        xc += v * c;
    }
    const det = ss * cc - sc * sc;
    const a = (xs * cc - xc * sc) / det;
    const b = (xc * ss - xs * sc) / det;
    var rest: f64 = 0;
    var sig: f64 = 0;
    for (x, 0..) |v, i| {
        const t: f64 = @floatFromInt(i);
        const fit = a * @sin(std.math.tau * f * t) + b * @cos(std.math.tau * f * t);
        rest += (v - fit) * (v - fit);
        sig += fit * fit;
    }
    return 10.0 * std.math.log10(rest / sig);
}

test "phase vocoder: a sine comes through at its level, held without a click when frozen, an octave up when shifted (#530)" {
    // A sine between two bins, through the vocoder: as it is (after the
    // overlaps have filled), frozen (the held frame runs on as the sine,
    // not as a 46 ms loop with a jump), and twelve semitones up.
    const f: f64 = 440.3 / 48_000.0;
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [16 * FFT_SIZE]f32 = undefined;
    for ([_]struct { freeze: bool, shift: f32, want: f64 }{
        .{ .freeze = false, .shift = 0.0, .want = f },
        .{ .freeze = true, .shift = 0.0, .want = f },
        .{ .freeze = false, .shift = 12.0, .want = 2.0 * f },
    }) |case| {
        pv.reset();
        var src = PvTestSource{ .freq = f };
        pv.render(&src, PvTestSource.fill, case.freeze, 0.0, case.shift, &out);
        const tail = out[4 * FFT_SIZE ..];
        var peak: f32 = 0;
        for (tail) |v| peak = @max(peak, @abs(v));
        const db = pv_residue_db(tail, case.want);
        std.debug.print("\n  phase vocoder freeze {} shift {d}: peak {d:.4}, residue {d:.1} dB", .{ case.freeze, case.shift, peak, db });
        try std.testing.expect(db < -50.0);
        try std.testing.expect(@abs(peak - 0.5) < 0.05);
    }
}

test "phase vocoder: the next voice's samples lie a block of them further on in the cache" {
    const PAGE = 4096;
    const on = @sizeOf(PhaseVocoder) % PAGE;
    try std.testing.expect(on >= BLOCK_SIZE * @sizeOf(f32) and on <= PAGE - BLOCK_SIZE * @sizeOf(f32));
    // The tables of the transform and its buffers alone are 45 KB.
    try std.testing.expect(@sizeOf(PhaseVocoder) < 42 * 1024);
}

/// The frequency (cycles a sample) of a sine, from its first rising zero
/// crossing to its last.
fn pv_frequency(x: []const f32) f64 {
    var first: f64 = 0.0;
    var last: f64 = 0.0;
    var cycles: f64 = -1.0;
    for (x[0 .. x.len - 1], x[1..], 0..) |a, b, i| {
        if (!(a < 0.0 and b >= 0.0)) continue;
        last = @as(f64, @floatFromInt(i)) + @as(f64, a) / (@as(f64, a) - b);
        if (cycles < 0.0) first = last;
        cycles += 1.0;
    }
    return cycles / (last - first);
}

test "phase vocoder: a sine on a bin or between two is shifted to its pitch, at its level" {
    // By the bin it stands in, a partial landed up to half a bin times the
    // ratio beside its pitch. By its frequency, up to half a bin of the
    // shift is left to the phase alone: each frame's lobe stands e bins
    // beside the sine the frames add up to. Both windows make a Hann
    // squared, whose transform at e bins is
    //   G(e) = 3/8 D(e) + 1/4 (D(e-1) + D(e+1)) + 1/16 (D(e-2) + D(e+2)),
    //   D(x) = sin(pi x) / (pi x),
    // and frames a quarter of the window apart leave images of the sine 4
    // bins (a hop's rate) apart, at G(e + 4 n). At e = 1/2 that is
    //   the level lost:      G(1/2) / G(0) = -0.863 dB,
    //   the images together:                 -47.05 dB under the sine.
    // The level is made up for (lobe_gain), the images keep their distance.
    // What may be left of it: 0.0008 dB of the polynomial, 0.0001 of the
    // images' own power, and of the measure 0.0078: the power of a sine over
    // T that is no whole number of half cycles is off by 1 / (2 pi f T) at
    // most, and the lowest one here (523 Hz at 96 kHz) has 89 cycles in it.
    const MOST_LEVEL_DB = 0.01;
    // A real sine has a mirror at the negative frequency, and near the bottom
    // of the spectrum the window lets some of it into the phase measured,
    // times the ratio. This vocoder in double precision, of one sine at the
    // worst of the sixteen places, shifted by +48 semitones, has the images
    //   from bin 9 up 44.56 dB, 18: 46.96, 20: 46.99, 37: 47.04 dB
    // under the sine. The lower tones are held to those, rounded up.
    const Row = struct { rate: f32, tone: f64, most_beside_db: f64, shifts: []const f32 };
    const UP = [_]f32{ 7.0, 36.0, 48.0 };
    const rows = [_]Row{
        .{ .rate = 44_100.0, .tone = 880.0, .most_beside_db = -47.0, .shifts = &UP },
        .{ .rate = 48_000.0, .tone = 880.0, .most_beside_db = -47.0, .shifts = &UP },
        .{ .rate = 96_000.0, .tone = 1760.0, .most_beside_db = -47.0, .shifts = &UP },
        .{ .rate = 44_100.0, .tone = 440.0, .most_beside_db = -46.9, .shifts = &UP },
        .{ .rate = 48_000.0, .tone = 440.0, .most_beside_db = -46.9, .shifts = &UP },
        .{ .rate = 96_000.0, .tone = 440.0, .most_beside_db = -44.5, .shifts = &UP },
        .{ .rate = 44_100.0, .tone = 4186.0, .most_beside_db = -47.0, .shifts = &.{ -36.0, -24.0 } },
        .{ .rate = 48_000.0, .tone = 4186.0, .most_beside_db = -47.0, .shifts = &.{ -36.0, -24.0 } },
        .{ .rate = 96_000.0, .tone = 4186.0, .most_beside_db = -47.0, .shifts = &.{ -36.0, -24.0 } },
    };
    // The images move the crossings the pitch is read from: 0.0044 rad at
    // each end, 0.03 cents over the 89 cycles of the lowest sine here.
    const MOST_CENTS = 0.05;
    const out = try std.testing.allocator.alloc(f32, 12 * FFT_SIZE);
    defer std.testing.allocator.free(out);
    const pv = try std.testing.allocator.create(PhaseVocoder);
    defer std.testing.allocator.destroy(pv);
    var held = true;
    std.debug.print("\n", .{});
    for (rows) |row| {
        const rate = row.rate;
        pv.* = PhaseVocoder.init();
        for (row.shifts) |shift| {
            const ratio = std.math.exp2(@as(f64, shift) / 12.0);
            var worst_cents: f64 = 0.0;
            var worst_db: f64 = -300.0;
            var lowest_db: f64 = 300.0;
            var highest_db: f64 = -300.0;
            // From the bin under the tone, sixteen places to the next.
            const low_bin = @floor(row.tone * FFT_SIZE / rate);
            for (0..16) |place| {
                const f = (low_bin + @as(f64, @floatFromInt(place)) / 16.0) / FFT_SIZE;
                pv.reset();
                var src = PvTestSource{ .freq = f };
                pv.render(&src, PvTestSource.fill, false, 0.0, shift, out);
                const tail = out[4 * FFT_SIZE ..];
                var sum: f64 = 0.0;
                for (tail) |v| sum += @as(f64, v) * v;
                const level = 10.0 * std.math.log10(sum / @as(f64, @floatFromInt(tail.len)) / 0.125);
                const cents = 1200.0 * std.math.log2(pv_frequency(tail) / (f * ratio));
                if (@abs(cents) > @abs(worst_cents)) worst_cents = cents;
                worst_db = @max(worst_db, pv_residue_db(tail, f * ratio));
                lowest_db = @min(lowest_db, level);
                highest_db = @max(highest_db, level);
            }
            const good = @abs(worst_cents) < MOST_CENTS and worst_db < row.most_beside_db and lowest_db > -MOST_LEVEL_DB and highest_db < MOST_LEVEL_DB;
            std.debug.print("  rate {d:.0}, from bin {d:.0}, shift {d}: {d:.4} cents off at most, beside the sine {d:.2} dB at most, its level {d:.3} to {d:.3} dB: {s}\n", .{ rate, low_bin, shift, worst_cents, worst_db, lowest_db, highest_db, if (good) "held" else "FAILED" });
            held = held and good;
        }
    }
    try std.testing.expect(held);
}

test "phase vocoder: a source that is no number for a moment leaves nothing behind" {
    const Src = struct {
        sine: PvTestSource,
        bad: f32,
        calls: usize = 0,
        fn fill(self: *@This(), _: usize, frame: *[FFT_SIZE]f32) void {
            self.sine.fill(0, frame);
            // One sample, as it passes through the frames that hold it.
            if (self.calls >= 8 and self.calls < 8 + FFT_SIZE / HOP) frame[FFT_SIZE - 1 - (self.calls - 8) * HOP] = self.bad;
            self.calls += 1;
        }
    };
    const pv = try std.testing.allocator.create(PhaseVocoder);
    defer std.testing.allocator.destroy(pv);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1.0e38 }) |bad| for ([_]f32{ 0.0, 0.5 }) |blur| for ([_]f32{ 0.0, 12.0 }) |shift| {
        pv.* = PhaseVocoder.init();
        var src = Src{ .sine = .{ .freq = 440.0 / 48_000.0 }, .bad = bad };
        var clean = Src{ .sine = .{ .freq = 440.0 / 48_000.0 }, .bad = 0.0 };
        var out: [40 * HOP]f32 = undefined;
        var want: [40 * HOP]f32 = undefined;
        pv.render(&src, Src.fill, false, blur, shift, &out);
        pv.* = PhaseVocoder.init();
        pv.render(&clean, Src.fill, false, blur, shift, &want);
        // The same as with a sample of silence in its place, to the bit.
        try std.testing.expectEqualSlices(f32, &want, &out);
        try std.testing.expect(@abs(out[30 * HOP]) + @abs(out[30 * HOP + 20]) > 1e-3);
    };
}

test "phase vocoder: a shift that glides over the edge between two bins keeps the level and makes no click, also of a frame held by freeze" {
    // A partial keeps the way it went until it is MOVE_STAYS past the half
    // bin. Held there, 5/8 of a bin beside, G (above) gives 1.35 dB lost, which
    // lobe_gain makes up for, and the images 45.40 dB under the sine. Where it goes over, the frames of
    // both ways lie over each other for four hops: the level dips by 1.39 dB
    // at most, the phase swings by 24 degrees, and what a sine's own
    // recurrence leaves is 0.05 % of the peak. A step of 1 % is a click.
    // Frozen, no frame is analysed and the partial still keeps its way: the
    // same sound, from the middle of the first hold on.
    const MOST_LEVEL_DB = 0.01;
    const MOST_BESIDE_DB = -45.3;
    const MOST_STEP = 0.001;
    const HOLD = 40;
    const GLIDE = 4;
    const bin = 20.3;
    // In bins of the way: held 5/8 past the last whole one, over the edge,
    // and back the same way.
    const ways = [_]f64{ 63.40, 63.62, 63.70, 63.38, 63.30 };
    const out = try std.testing.allocator.alloc(f32, ways.len * (GLIDE + HOLD) * HOP);
    defer std.testing.allocator.free(out);
    const pv = try std.testing.allocator.create(PhaseVocoder);
    defer std.testing.allocator.destroy(pv);
    for ([_]bool{ false, true }) |freeze| {
        pv.* = PhaseVocoder.init();
        var src = PvTestSource{ .freq = bin / @as(f64, FFT_SIZE) };
        var at: usize = 0;
        var before: f64 = ways[0];
        var most_step: f64 = 0.0;
        std.debug.print("\n  {s}:\n", .{if (freeze) "frozen" else "as it comes"});
        for (ways, 0..) |to, part| {
            for (0..GLIDE + HOLD) |hop| {
                const way = before + (to - before) * @min(1.0, @as(f64, @floatFromInt(hop + 1)) / GLIDE);
                const shift = 12.0 * std.math.log2(1.0 + way / bin);
                pv.render(&src, PvTestSource.fill, freeze and (part > 0 or hop >= HOLD / 2), 0.0, @floatCast(shift), out[at..][0..HOP]);
                // The first frames of the sound are its beginning, not a glide.
                if (part > 0 or hop > 8) {
                    const turn = 2.0 * @cos(std.math.tau * (bin + way) / FFT_SIZE);
                    for (at..at + HOP) |i| {
                        const rest = @as(f64, out[i]) - turn * out[i - 1] + out[i - 2];
                        most_step = @max(most_step, @abs(rest) / 0.5);
                    }
                }
                at += HOP;
            }
            before = to;
            const held = out[at - 24 * HOP .. at];
            var sum: f64 = 0.0;
            for (held) |v| sum += @as(f64, v) * v;
            const level = 10.0 * std.math.log10(sum / @as(f64, @floatFromInt(held.len)) / 0.125);
            const beside = pv_residue_db(held, (bin + to) / FFT_SIZE);
            std.debug.print("  {d:.2} bins up: level {d:.3} dB, beside the sine {d:.2} dB\n", .{ to, level, beside });
            try std.testing.expect(@abs(level) < MOST_LEVEL_DB and beside < MOST_BESIDE_DB);
            // Both are past the half, on the way there and on the way back: the
            // images say so.
            if (part == 1 or part == 3) try std.testing.expect(beside > -46.0);
        }
        std.debug.print("  largest step against a sine {d:.4} % of the peak\n", .{100.0 * most_step});
        try std.testing.expect(most_step < MOST_STEP);
    }
}

test "phase vocoder: two bins of the same height on the way up to a peak go where the peak goes" {
    // The first of the two looks like a peak: it is over the bin before it
    // and not under the one behind it. The bins below it belonged to it, and
    // it to the peak above: they were moved by a number nobody had set. One
    // bit more in the second bin and there is no doubt: both must sound the
    // same. Bins 38 to 44 of a frame that is held, a partial at 42.2.
    const step: f32 = std.math.tau * @as(f32, @floatFromInt(HOP)) / @as(f32, @floatFromInt(FFT_SIZE));
    const pv = try std.testing.allocator.create(PhaseVocoder);
    defer std.testing.allocator.destroy(pv);
    var sounds: [2][4 * HOP]f32 = undefined;
    for (&sounds, [_]f32{ 0.5, std.math.nextAfter(f32, 0.5, 1.0) }) |*out, second| {
        pv.* = PhaseVocoder.init();
        pv.primed = true;
        pv.frozen = true;
        for ([_]f32{ 0.1, 0.3, 0.5, second, 1.0, 0.5, 0.2 }, 38..) |m, k| {
            pv.held_mag[k] = m;
            pv.held_freq[k] = 42.2 * step;
        }
        var src = PvTestSource{ .freq = 0.0 }; // asked for, not read
        pv.render(&src, PvTestSource.fill, true, 0.0, 12.0, out);
        // An octave up: 42.2 bins on, 42 of them whole.
        for (38..45) |k| try std.testing.expectEqual(@as(i16, 42), pv.last_move[k]);
    }
    var peak: f32 = 0.0;
    var apart: f32 = 0.0;
    for (sounds[0], sounds[1]) |a, b| {
        peak = @max(peak, @abs(b));
        apart = @max(apart, @abs(a - b));
    }
    std.debug.print("\n  two bins of the same height: peak {d:.6}, apart {d:.9}\n", .{ peak, apart });
    try std.testing.expect(peak > 1e-4 and apart < 1e-5 * peak);
}

test "phase vocoder: blur smears a sine into a wash around it, without blur it stays the sine (#530)" {
    // Blur averaged the magnitudes and the locked phases put the partial
    // back together: the sound barely changed (advanced_engines
    // ae_spectral_blur under 0.75 dB). Now the bins around the peak run
    // free: much of the power is no longer the sine.
    const f: f64 = 440.3 / 48_000.0;
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [16 * FFT_SIZE]f32 = undefined;
    var residues: [3]f64 = undefined;
    var levels: [3]f64 = undefined;
    for ([_]f32{ 0.0, 0.2, 0.9 }, &residues, &levels) |blur, *res, *level| {
        pv.reset();
        var src = PvTestSource{ .freq = f };
        pv.render(&src, PvTestSource.fill, false, blur, 0.0, &out);
        res.* = pv_residue_db(out[4 * FFT_SIZE ..], f);
        var e: f64 = 0;
        for (out[4 * FFT_SIZE ..]) |v| e += @as(f64, v) * v;
        level.* = 10.0 * @log10(e / @as(f64, @floatFromInt(out.len - 4 * FFT_SIZE)));
    }
    std.debug.print("\n  phase vocoder blur: residue {d:.1} dB without, {d:.1} dB at 0.2, {d:.1} dB at 0.9; level {d:.1} / {d:.1} / {d:.1} dB", .{ residues[0], residues[1], residues[2], levels[0], levels[1], levels[2] });
    // The wash keeps the level of what it smears (it fell 20 dB at 0.9
    // before the bins that run free were compensated).
    for (levels[1..]) |level| try std.testing.expect(@abs(level - levels[0]) < 1.0);
    try std.testing.expect(residues[0] < -50.0);
    // More blur, more wash.
    try std.testing.expect(residues[1] > residues[0] + 20.0);
    try std.testing.expect(residues[2] > residues[1]);
    try std.testing.expect(residues[2] > -12.0);
}

test "phase vocoder: a held frame keeps the pitch of a line between two bins, of one that swells and of two close to each other" {
    const Src = struct {
        /// In bins, the second line of the same level, its distance 0 for none.
        line: f64,
        apart: f64 = 0.0,
        swell: f64 = 0.0,
        phase: f64,
        at: f64 = 0.0,
        fn fill(self: *@This(), _: usize, frame: *[FFT_SIZE]f32) void {
            self.at += HOP;
            for (frame, 0..) |*v, i| {
                const t = std.math.tau * (self.at + @as(f64, @floatFromInt(i))) / FFT_SIZE;
                var x = @sin(self.line * t + 1.0);
                if (self.apart > 0.0) x += @sin((self.line + self.apart) * t + self.phase);
                // As the built-in material swells: once in two frames.
                v.* = @floatCast(0.4 * x * (1.0 + self.swell * @sin(0.5 * t + self.phase)));
            }
        }
    };
    // The bounds in bins, a little over what a model in f64 gives at most
    // (0, 0.0026, 0.0158 and 0). Bin 40 is 938 Hz at 48 kHz, 0.001 of one is
    // 0.04 cents there. The peak's bin alone gives 0.030 for the swell.
    const cases = [_]struct { name: []const u8, apart: f64, swell: f64, most: f64 }{
        .{ .name = "steady", .apart = 0.0, .swell = 0.0, .most = 0.001 },
        .{ .name = "swelling", .apart = 0.0, .swell = 0.15 / 0.85, .most = 0.004 },
        .{ .name = "two, 3 bins apart", .apart = 3.0, .swell = 0.0, .most = 0.02 },
        .{ .name = "two, 4 bins apart", .apart = 4.0, .swell = 0.0, .most = 0.001 },
    };
    const alloc = std.testing.allocator;
    const pv = try alloc.create(PhaseVocoder);
    defer alloc.destroy(pv);
    pv.* = PhaseVocoder.init();
    var held = true;
    for (cases) |c| {
        var worst: f64 = 0.0;
        for (0..17) |place| for (0..8) |turn| {
            const line = 40.0 + @as(f64, @floatFromInt(place)) / 16.0;
            var src = Src{ .line = line, .apart = c.apart, .swell = c.swell, .phase = std.math.tau * @as(f64, @floatFromInt(turn)) / 8.0 };
            pv.reset();
            var out: [2 * HOP]f32 = undefined;
            pv.render(&src, Src.fill, true, 0.0, 0.0, &out);
            try std.testing.expect(pv.frozen);
            var peak: usize = 39;
            for (39..43) |k| {
                if (pv.held_mag[k] > pv.held_mag[peak]) peak = k;
            }
            // The higher of two lines can be the stronger one in its bin.
            const bins = @as(f64, pv.held_freq[peak]) * FFT_SIZE / (std.math.tau * @as(f64, HOP));
            worst = @max(worst, @min(@abs(bins - line), if (c.apart > 0.0) @abs(bins - line - c.apart) else 1e9));
        };
        const good = worst <= c.most;
        std.debug.print("\n  held, {s}: at most {d:.5} bins beside its line, {d:.3} allowed: {s}\n", .{ c.name, worst, c.most, if (good) "held" else "FAILED" });
        held = held and good;
    }
    try std.testing.expect(held);
}

const PvTestChord = struct {
    /// Cycles a sample, and the amplitude of three harmonics.
    freq: f64,
    at: usize = 0,
    /// Silent before this sample.
    from: usize = 0,
    /// The fundamental alone.
    sine: bool = false,

    fn value(self: *const PvTestChord, t: usize) f32 {
        if (t < self.from) return 0.0;
        const turn = std.math.tau * self.freq * @as(f64, @floatFromInt(t));
        if (self.sine) return @floatCast(0.5 * @sin(turn));
        return @floatCast(0.55 * @sin(turn) + 0.30 * @sin(2.0 * turn + 0.37) + 0.15 * @sin(3.0 * turn + 1.11));
    }

    fn fill(self: *PvTestChord, _: usize, frame: *[FFT_SIZE]f32) void {
        self.at += HOP;
        for (frame, 0..) |*v, i| v.* = self.value(self.at + i);
    }
};

fn pv_level_db(x: []const f32) f64 {
    var e: f64 = 0.0;
    for (x) |v| e += @as(f64, v) * v;
    return 10.0 * @log10(e / @as(f64, @floatFromInt(x.len)));
}

test "phase vocoder: a blur leaves the sound as loud as it is, at every key and both rates" {
    // Within 1 dB, the least change of level one hears. The energy of the
    // bins alone left C3 at blur 0.3 8 dB down at 44.1 kHz and 5 at 48.
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [20 * FFT_SIZE]f32 = undefined;
    var held = true;
    for ([_]f64{ 44_100.0, 48_000.0 }) |rate| for ([_]f64{ 65.41, 130.81, 261.63, 440.0, 1046.5 }) |hz| {
        var level: [5]f64 = undefined;
        for ([_]f32{ 0.0, 0.1, 0.3, 0.5, 0.9 }, &level) |blur, *l| {
            pv.reset();
            var src = PvTestChord{ .freq = hz / rate };
            pv.render(&src, PvTestChord.fill, false, blur, 0.0, &out);
            l.* = pv_level_db(out[4 * FFT_SIZE ..]);
        }
        std.debug.print("\n  blur at {d} Hz, {d:.0} Hz:", .{ rate, hz });
        for (level[1..]) |l| {
            std.debug.print(" {d:.2}", .{l - level[0]});
            held = held and @abs(l - level[0]) < 1.0;
        }
        std.debug.print(" dB\n", .{});
    };
    try std.testing.expect(held);
}

test "phase vocoder: a sound that begins under a blur is never louder than without, by more than its beat" {
    // The level follows over some hops: where a sound begins out of silence,
    // and where the blur comes on and goes off under it, it must not jump
    // up. A wash of free bins beats; 3 dB is two of them in step.
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [12 * FFT_SIZE]f32 = undefined;
    var src = PvTestChord{ .freq = 261.63 / 48_000.0, .from = 4 * FFT_SIZE + 300 };
    pv.render(&src, PvTestChord.fill, false, 0.9, 0.0, &out);
    const steady = 10.0 * @log10(0.5 * (0.55 * 0.55 + 0.30 * 0.30 + 0.15 * 0.15));
    var loudest: f64 = -200.0;
    var at: usize = 0;
    while (at + FFT_SIZE <= out.len) : (at += HOP) loudest = @max(loudest, pv_level_db(out[at..][0..FFT_SIZE]));
    // The blur off and on again under the held sound.
    for ([_]f32{ 0.0, 0.9, 0.0, 0.9 }) |blur| {
        pv.render(&src, PvTestChord.fill, false, blur, 0.0, &out);
        at = 0;
        while (at + FFT_SIZE <= out.len) : (at += HOP) loudest = @max(loudest, pv_level_db(out[at..][0..FFT_SIZE]));
    }
    std.debug.print("\n  blur: the loudest 43 ms {d:.2} dB over the sound itself\n", .{loudest - steady});
    try std.testing.expect(loudest - steady < 3.0);
}

test "phase vocoder: a blur switched under a low note makes no step" {
    // A hop of 512 samples is less than a period of 65 Hz: its level swings
    // with the wave, and a gain taken from it at once would be a step. From
    // sample to sample the output moves by no more than 3 dB (two partials
    // in step) over what it does in the held sound, blurred or not.
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [4 * FFT_SIZE]f32 = undefined;
    var src = PvTestChord{ .freq = 65.41 / 48_000.0 };
    var last: f32 = 0.0;
    var held: f32 = 0.0;
    var switched: f32 = 0.0;
    for (0..16) |k| {
        // Each switch at another place of the wave.
        const blur: f32 = if (k % 2 == 0) 0.0 else 0.5;
        pv.render(&src, PvTestChord.fill, false, blur, 0.0, &out);
        for (out, 0..) |v, i| {
            const d = @abs(v - last);
            last = v;
            if (k < 2 and i < 2 * FFT_SIZE) continue;
            if (i < 2 * FFT_SIZE) switched = @max(switched, d) else held = @max(held, d);
        }
    }
    std.debug.print("\n  blur switched under 65 Hz: {d:.5} at most from sample to sample, {d:.5} in the held sound\n", .{ switched, held });
    try std.testing.expect(held > 0.001);
    try std.testing.expect(switched < held * std.math.sqrt2);
}

test "phase vocoder: a sound that begins anywhere in a frame begins under a blur as loud as the held one is" {
    // A sound that begins late in a frame has its energy there: counted as
    // if it filled the frame, the level was due before there was a sound,
    // and the beginning of 110 Hz under a blur of 0.01 peaked at 2.06, the
    // held sound at 0.93. For a beginning every 37 samples, against more
    // than a second of the held sound under the same blur: the peak within
    // 3 dB (two partials in step), and from two frames after the beginning
    // on no less than half of the level.
    var pv: PhaseVocoder = undefined;
    pv = PhaseVocoder.init();
    var out: [32 * FFT_SIZE]f32 = undefined;
    var loudest: f64 = -200.0;
    var quietest: f64 = 200.0;
    for ([_]f64{ 65.41, 110.0, 261.63, 1046.5 }) |hz| for ([_]f32{ 0.01, 0.1, 0.3, 0.9 }) |blur| {
        pv.reset();
        var held_src = PvTestChord{ .freq = hz / 48_000.0 };
        pv.render(&held_src, PvTestChord.fill, false, blur, 0.0, &out);
        const held = out[4 * FFT_SIZE ..];
        const held_peak = pv_peak_db(held);
        const held_level = pv_level_db(held);
        try std.testing.expect(held_level > -20.0);
        var over: f64 = -200.0;
        var under: f64 = 200.0;
        var off: usize = 0;
        while (off < FFT_SIZE) : (off += 37) {
            pv.reset();
            const from = 2 * FFT_SIZE + off;
            var src = PvTestChord{ .freq = hz / 48_000.0, .from = from };
            const begun = out[0 .. 8 * FFT_SIZE];
            pv.render(&src, PvTestChord.fill, false, blur, 0.0, begun);
            over = @max(over, pv_peak_db(begun) - held_peak);
            under = @min(under, pv_level_db(begun[from + 2 * FFT_SIZE ..][0 .. 2 * FFT_SIZE]) - held_level);
        }
        std.debug.print("\n  a beginning under a blur of {d:.2} at {d:.0} Hz: its peak {d:.2} dB over the held one at most, its level {d:.2} dB at least\n", .{ blur, hz, over, under });
        loudest = @max(loudest, over);
        quietest = @min(quietest, under);
    };
    try std.testing.expect(loudest < 3.0);
    try std.testing.expect(quietest > -6.0);
}

test "phase vocoder: a sound shifted out of the band and back under a blur comes back as loud as it is held" {
    // Out of the band nothing is left whose level the blur could keep. What
    // the rounding left of it was taken for the level due, the gain rose to
    // 1005, and the sound came back 33 dB over full scale. At once and over
    // 5, 19 and 40 hops, to the top and to the bottom: no more than 3 dB over
    // the peak it is held at, as where a sound begins. On the way frames of
    // different shifts lie over each other and lose 3 dB of their own: the
    // gain that made up for them was 1.43 where they met again.
    var pv = PhaseVocoder.init();
    var out: [20 * FFT_SIZE]f32 = undefined;
    var held = true;
    const Way = struct { hz: f64, out: f32, back: f32 };
    const way_peak = struct {
        fn f(p: *PhaseVocoder, o: []f32, freq: f64, blur: f32, way: Way, hops: usize) f64 {
            p.reset();
            var src = PvTestChord{ .freq = freq, .sine = true };
            p.render(&src, PvTestChord.fill, false, blur, way.out, o);
            var peak: f64 = -200.0;
            for (1..80) |hop| {
                const part = @min(1.0, @as(f32, @floatFromInt(hop)) / @as(f32, @floatFromInt(hops)));
                p.render(&src, PvTestChord.fill, false, blur, way.out + (way.back - way.out) * part, o[0..HOP]);
                peak = @max(peak, pv_peak_db(o[0..HOP]));
            }
            return peak;
        }
    }.f;
    for ([_]f64{ 44_100.0, 48_000.0 }) |rate| for ([_]Way{
        .{ .hz = 7_000.0, .out = 24.0, .back = 0.0 },
        .{ .hz = 7_000.0, .out = 24.0, .back = 12.0 },
        .{ .hz = 3_000.0, .out = 36.0, .back = 0.0 },
        .{ .hz = 1_046.5, .out = 60.0, .back = 0.0 },
        .{ .hz = 98.0, .out = -48.0, .back = 0.0 },
        .{ .hz = 65.41, .out = -36.0, .back = 0.0 },
    }) |way| {
        const freq = way.hz / rate;
        var over: f64 = -200.0;
        for ([_]usize{ 1, 5, 19, 40 }) |hops| {
            for ([_]f32{ 0.01, 0.1, 0.3, 0.9 }) |blur| {
                pv.reset();
                var steady = PvTestChord{ .freq = freq, .sine = true };
                pv.render(&steady, PvTestChord.fill, false, blur, way.back, &out);
                const peak = pv_peak_db(out[4 * FFT_SIZE ..]);
                try std.testing.expect(peak > -20.0);
                const got = way_peak(&pv, &out, freq, blur, way, hops);
                over = @max(over, got - peak);
            }
        }
        const good = over < 3.0;
        std.debug.print("\n  {d:.0} Hz at {d:.0} Hz, shifted by {d:.0} and back to {d:.0} under a blur: {d:.2} dB over the held sound: {s}\n", .{ way.hz, rate, way.out, way.back, over, if (good) "held" else "FAILED" });
        held = held and good;
    };
    try std.testing.expect(held);
}

test "phase vocoder: a blur leaves a tone on an offset as loud as it is" {
    // Bin 0 is not played, but the level that was due counted it: a tone of
    // 0.01 on an offset of 0.1 came out up to 25 dB too loud.
    var out: [24 * FFT_SIZE]f32 = undefined;
    var held = true;
    const Case = struct { level: f32, offset: f32 };
    for ([_]Case{ .{ .level = 0.3, .offset = 0.05 }, .{ .level = 0.05, .offset = 0.05 }, .{ .level = 0.01, .offset = 0.1 } }) |c| {
        for ([_]f32{ 0.0, 12.0, -12.0 }) |shift| {
            var plain: f64 = 0.0;
            for ([_]f32{ 0.0, 0.01, 0.1, 0.3, 0.9 }) |blur| {
                var pv = PhaseVocoder.init();
                pv.reset();
                var src = PvTestOffset{ .level = c.level, .offset = c.offset };
                pv.render(&src, PvTestOffset.fill, false, blur, shift, &out);
                // Without what is left of the offset itself.
                const x = out[out.len / 2 ..];
                var mean: f64 = 0.0;
                for (x) |v| mean += v;
                mean /= @floatFromInt(x.len);
                var power: f64 = 0.0;
                for (x) |v| power += (v - mean) * (v - mean);
                const db = 10.0 * @log10(power / @as(f64, @floatFromInt(x.len)) + 1e-20);
                if (blur == 0.0) {
                    plain = db;
                    try std.testing.expect(plain > -60.0);
                    continue;
                }
                const good = @abs(db - plain) < 1.0;
                std.debug.print("\n  a tone of {d:.2} on {d:.2}, shifted by {d:.0}, blur {d:.2}: {d:.2} dB from the one without: {s}\n", .{ c.level, c.offset, shift, blur, db - plain, if (good) "held" else "FAILED" });
                held = held and good;
            }
        }
    }
    try std.testing.expect(held);
}

const PvTestOffset = struct {
    level: f32,
    offset: f32,
    at: usize = 0,

    fn fill(self: *PvTestOffset, _: usize, frame: *[FFT_SIZE]f32) void {
        self.at += HOP;
        for (frame, 0..) |*v, i| {
            v.* = self.offset + self.level * @as(f32, @floatCast(@sin(std.math.tau * 440.0 / 48_000.0 * @as(f64, @floatFromInt(self.at + i)))));
        }
    }
};

fn pv_peak_db(x: []const f32) f64 {
    var peak: f64 = 0.0;
    for (x) |v| peak = @max(peak, @abs(v));
    return 20.0 * @log10(peak);
}
