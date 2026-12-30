const std = @import("std");
const builtin = @import("builtin");

// -- Spectral Engine FFT (WP-057) ---------------------------------------------
// Allocation-free spectral processor with in-place radix-2 FFT/IFFT.
// Includes Freeze / Blur / Shift operators on magnitude+phase bins.

pub const FFT_SIZE: usize = 2048;
pub const HALF_SIZE: usize = FFT_SIZE / 2;
pub const BLOCK_SIZE: usize = @import("../utilities/block.zig").SIZE;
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
        self.frozen = false;
        self.primed = false;
        self.ola = .{0.0} ** FFT_SIZE;
        self.ready = .{0.0} ** HOP;
        self.ready_at = HOP;
    }

    /// `out.len` samples, a frame analysed from `source` (the newest
    /// FFT_SIZE samples, asked for by `fill(ctx, frame)`) whenever the ready
    /// ones run out.
    pub fn render(
        self: *Self,
        ctx: anytype,
        comptime fill: fn (@TypeOf(ctx), *[FFT_SIZE]f32) void,
        freeze_on: bool,
        blur_amount: f32,
        shift_semitones: f32,
        out: []f32,
    ) void {
        var done: usize = 0;
        while (done < out.len) {
            if (self.ready_at == HOP) {
                var source: [FFT_SIZE]f32 = undefined;
                fill(ctx, &source);
                self.next_frame(&source, freeze_on, blur_amount, shift_semitones);
            }
            const n = @min(out.len - done, HOP - self.ready_at);
            @memcpy(out[done..][0..n], self.ready[self.ready_at..][0..n]);
            self.ready_at += n;
            done += n;
        }
    }

    fn next_frame(self: *Self, source: *const [FFT_SIZE]f32, freeze_on: bool, blur_amount: f32, shift_semitones: f32) void {
        const expected_step: f32 = std.math.tau * @as(f32, @floatFromInt(HOP)) / @as(f32, @floatFromInt(FFT_SIZE));
        // Analysis, unless frozen: the held frame stands.
        var mag: [HALF_SIZE]f32 = undefined;
        var freq: [HALF_SIZE]f32 = undefined;
        var phase: [HALF_SIZE]f32 = undefined;
        const first = !self.primed;
        var transform: SpectralEngine = undefined;
        if (!(freeze_on and self.frozen)) {
            var windowed: [FFT_SIZE]f32 = undefined;
            for (&windowed, source, &WINDOW) |*w, x, win| w.* = if (@abs(x) <= LOUDEST) x * win else 0.0;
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
                self.held_phase = phase;
                self.frozen = true;
            } else self.frozen = false;
        }
        if (self.frozen) {
            mag = self.held_mag;
            freq = self.held_freq;
            phase = self.held_phase;
        }
        // Blur smears the sound in frequency and in time: the magnitudes
        // are averaged over neighbouring bins and smoothed over the frames,
        // and the bins between the peaks lose their lock to them (below):
        // a wash, not the same partials with a wider window.
        const blur = clamp01(blur_amount);
        var energy_before: f32 = 0.0;
        if (blur > 0.0) {
            for (mag) |m| energy_before += m * m;
        }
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
        for (1..HALF_SIZE) |k| {
            const p = owner[k];
            if (p == 0 or peak_move[p] == std.math.maxInt(isize)) continue;
            // The first frame went by the bins' centres: nothing to keep to.
            if (!first) self.last_move[k] = @intCast(peak_move[p]);
            const dst_i = @as(isize, @intCast(k)) + peak_move[p];
            if (dst_i <= 0 or dst_i >= HALF_SIZE) continue;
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
        for (&self.ola, y, &WINDOW) |*o, v, win| o.* += v * win * OLA_GAIN;
        @memcpy(&self.ready, self.ola[0..HOP]);
        std.mem.copyForwards(f32, self.ola[0 .. FFT_SIZE - HOP], self.ola[HOP..]);
        @memset(self.ola[FFT_SIZE - HOP ..], 0.0);
        self.ready_at = 0;
    }
};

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
    fn fill(self: *PvTestSource, frame: *[FFT_SIZE]f32) void {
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
        fn fill(self: *@This(), frame: *[FFT_SIZE]f32) void {
            self.sine.fill(frame);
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
    for (levels[1..]) |level| try std.testing.expect(@abs(level - levels[0]) < 3.0);
    try std.testing.expect(residues[0] < -50.0);
    // More blur, more wash.
    try std.testing.expect(residues[1] > residues[0] + 20.0);
    try std.testing.expect(residues[2] > residues[1]);
    try std.testing.expect(residues[2] > -12.0);
}
