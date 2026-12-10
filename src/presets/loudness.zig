//! Loudness and peaks of a rendered preset (#189): ITU-R BS.1770-4.
//!
//! The K-weighting is the two filters of the recommendation (a shelf of
//! +4 dB above about 1.7 kHz, a high-pass at 38 Hz), their coefficients
//! made for any sample rate from the analogue prototypes (the 48 kHz values
//! of the recommendation come out to their published digits, tested). The
//! mean square of each channel over 400 ms blocks overlapping by 75 %,
//! summed over the channels (left and right weigh 1), gives the loudness
//! of a block: -0.691 + 10 log10(sum). Integrated loudness gates first at
//! -70 LUFS, then at 10 LU below the loudness of what passed. Momentary is
//! the loudest 400 ms block, short-term the loudest 3 s window (EBU Tech
//! 3341).
//!
//! True peak: the signal four times oversampled through a windowed-sinc
//! interpolator (Annex 2 of the recommendation asks for at least four
//! times), the largest magnitude of that and of the samples themselves.
//!
//! Not for the audio thread: it allocates (offline analysis).

const std = @import("std");

pub const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
};

/// Stage 1 of the K-weighting: the shelf that models the head.
pub fn shelf(sample_rate: f64) Biquad {
    const f0 = 1681.974450955533;
    const gain_db = 3.999843853973347;
    const q = 0.7071752369554196;
    const k = @tan(std.math.pi * f0 / sample_rate);
    const vh = std.math.pow(f64, 10.0, gain_db / 20.0);
    const vb = std.math.pow(f64, vh, 0.4996667741545416);
    const a0 = 1.0 + k / q + k * k;
    return .{
        .b0 = (vh + vb * k / q + k * k) / a0,
        .b1 = 2.0 * (k * k - vh) / a0,
        .b2 = (vh - vb * k / q + k * k) / a0,
        .a1 = 2.0 * (k * k - 1.0) / a0,
        .a2 = (1.0 - k / q + k * k) / a0,
    };
}

/// Stage 2 of the K-weighting: the high-pass (RLB).
pub fn highpass(sample_rate: f64) Biquad {
    const f0 = 38.13547087602444;
    const q = 0.5003270373238773;
    const k = @tan(std.math.pi * f0 / sample_rate);
    const a0 = 1.0 + k / q + k * k;
    return .{
        .b0 = 1.0,
        .b1 = -2.0,
        .b2 = 1.0,
        .a1 = 2.0 * (k * k - 1.0) / a0,
        .a2 = (1.0 - k / q + k * k) / a0,
    };
}

const State = struct {
    x1: f64 = 0,
    x2: f64 = 0,
    y1: f64 = 0,
    y2: f64 = 0,

    fn run(self: *State, f: *const Biquad, x: f64) f64 {
        const y = f.b0 * x + f.b1 * self.x1 + f.b2 * self.x2 - f.a1 * self.y1 - f.a2 * self.y2;
        self.x2 = self.x1;
        self.x1 = x;
        self.y2 = self.y1;
        self.y1 = y;
        return y;
    }
};

pub const Measurement = struct {
    /// LUFS; -inf when no block passes the gates (silence).
    integrated: f64,
    /// The loudest 400 ms block, LUFS (-inf: shorter than one block).
    momentary_max: f64,
    /// The loudest 3 s window, LUFS (-inf: shorter than 3 s).
    short_term_max: f64,
    /// dBTP.
    true_peak: f64,
    /// dBFS of the largest sample magnitude.
    sample_peak: f64,
    /// Blocks of 400 ms that passed both gates, of all.
    gated_blocks: usize,
    blocks: usize,
};

pub const ABSOLUTE_GATE: f64 = -70.0;
pub const RELATIVE_GATE: f64 = -10.0;

fn lufsOf(energy: f64) f64 {
    if (!(energy > 0)) return -std.math.inf(f64);
    return -0.691 + 10.0 * std.math.log10(energy);
}

pub fn dbOf(amplitude: f64) f64 {
    if (!(amplitude > 0)) return -std.math.inf(f64);
    return 20.0 * std.math.log10(amplitude);
}

/// Loudness and peaks of a stereo signal (equal lengths; for mono pass the
/// same slice twice and subtract 3.01 dB, or measure the channel alone with
/// `measureChannels`).
pub fn measure(allocator: std.mem.Allocator, left: []const f32, right: []const f32, sample_rate: f64) !Measurement {
    return measureChannels(allocator, &.{ left, right }, sample_rate);
}

/// As `measure`, for any number of channels each weighing 1.
pub fn measureChannels(allocator: std.mem.Allocator, channels: []const []const f32, sample_rate: f64) !Measurement {
    std.debug.assert(channels.len > 0);
    const n = channels[0].len;
    for (channels) |c| std.debug.assert(c.len == n);

    // Running sum of the weighted squares of all channels.
    const sums = try allocator.alloc(f64, n + 1);
    defer allocator.free(sums);
    @memset(sums, 0);
    const stage1 = shelf(sample_rate);
    const stage2 = highpass(sample_rate);
    for (channels) |c| {
        var s1 = State{};
        var s2 = State{};
        var acc: f64 = 0;
        for (c, 0..) |x, i| {
            const y = s2.run(&stage2, s1.run(&stage1, x));
            acc += y * y;
            sums[i + 1] += acc;
        }
    }

    const block: usize = @intFromFloat(@round(0.4 * sample_rate));
    const hop: usize = @intFromFloat(@round(0.1 * sample_rate));
    const long: usize = @intFromFloat(@round(3.0 * sample_rate));
    var result = Measurement{
        .integrated = -std.math.inf(f64),
        .momentary_max = -std.math.inf(f64),
        .short_term_max = -std.math.inf(f64),
        .true_peak = -std.math.inf(f64),
        .sample_peak = -std.math.inf(f64),
        .gated_blocks = 0,
        .blocks = 0,
    };

    // Mean squares of the 400 ms blocks.
    const count = if (n >= block) (n - block) / hop + 1 else 0;
    const energies = try allocator.alloc(f64, count);
    defer allocator.free(energies);
    for (energies, 0..) |*e, j| {
        const at = j * hop;
        e.* = (sums[at + block] - sums[at]) / @as(f64, @floatFromInt(block));
        result.momentary_max = @max(result.momentary_max, lufsOf(e.*));
    }
    result.blocks = count;
    if (n >= long) {
        var at: usize = 0;
        while (at + long <= n) : (at += hop) {
            const e = (sums[at + long] - sums[at]) / @as(f64, @floatFromInt(long));
            result.short_term_max = @max(result.short_term_max, lufsOf(e));
        }
    }

    // The two gates.
    var sum: f64 = 0;
    var passed: usize = 0;
    for (energies) |e| {
        if (lufsOf(e) > ABSOLUTE_GATE) {
            sum += e;
            passed += 1;
        }
    }
    if (passed > 0) {
        const relative = lufsOf(sum / @as(f64, @floatFromInt(passed))) + RELATIVE_GATE;
        sum = 0;
        passed = 0;
        for (energies) |e| {
            const l = lufsOf(e);
            if (l > ABSOLUTE_GATE and l > relative) {
                sum += e;
                passed += 1;
            }
        }
        if (passed > 0) result.integrated = lufsOf(sum / @as(f64, @floatFromInt(passed)));
    }
    result.gated_blocks = passed;

    var sample_peak: f64 = 0;
    var true_peak: f64 = 0;
    for (channels) |c| {
        for (c) |x| sample_peak = @max(sample_peak, @abs(@as(f64, x)));
        true_peak = @max(true_peak, oversampledPeak(c));
    }
    result.sample_peak = dbOf(sample_peak);
    result.true_peak = dbOf(@max(true_peak, sample_peak));
    return result;
}

// ── True peak ────────────────────────────────────────────────────────

pub const OVERSAMPLE = 4;
/// 48 taps a phase (192 in all), Kaiser beta 7.5: every phase flat within
/// 0.01 dB to 0.45 of the sample rate (19.8 kHz at 44.1 kHz). 16 taps a
/// phase, beta 8, lost 0.5 dB at 0.40 and 3.3 dB at 0.45 of the rate (both
/// computed; review of #184): the peaks of bright sounds were read low.
pub const TAPS_PER_PHASE = 48;
const TAPS = OVERSAMPLE * TAPS_PER_PHASE;

fn besselI0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (k < 64) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
        if (term < 1e-17 * sum) break;
    }
    return sum;
}

/// The interpolator, phase by phase: phase p, tap k is h[p + 4k]. Each
/// phase sums to 1 (a constant passes at its level).
const PHASES: [OVERSAMPLE][TAPS_PER_PHASE]f64 = blk: {
    @setEvalBranchQuota(1_000_000);
    const beta = 7.5;
    var h: [TAPS]f64 = undefined;
    const centre = (@as(f64, TAPS) - 1.0) / 2.0;
    for (&h, 0..) |*v, i| {
        const t = (@as(f64, @floatFromInt(i)) - centre) / OVERSAMPLE;
        const sinc = if (t == 0) 1.0 else @sin(std.math.pi * t) / (std.math.pi * t);
        const r = (@as(f64, @floatFromInt(i)) - centre) / centre;
        const window = besselI0(beta * @sqrt(@max(0.0, 1.0 - r * r))) / besselI0(beta);
        v.* = sinc * window;
    }
    var phases: [OVERSAMPLE][TAPS_PER_PHASE]f64 = undefined;
    for (0..OVERSAMPLE) |p| {
        var s: f64 = 0;
        for (0..TAPS_PER_PHASE) |k| s += h[p + OVERSAMPLE * k];
        for (0..TAPS_PER_PHASE) |k| phases[p][k] = h[p + OVERSAMPLE * k] / s;
    }
    break :blk phases;
};

/// The largest magnitude of the signal between its samples (4x).
pub fn oversampledPeak(x: []const f32) f64 {
    var peak: f64 = 0;
    // Past the end, the signal is zero: a step at the end rings as it would.
    var m: usize = 0;
    while (m < x.len + TAPS_PER_PHASE) : (m += 1) {
        for (PHASES) |phase| {
            var y: f64 = 0;
            for (phase, 0..) |c, k| {
                if (k > m) break;
                const i = m - k;
                if (i < x.len) y += c * x[i];
            }
            peak = @max(peak, @abs(y));
        }
    }
    return peak;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "loudness: the K-weighting at 48 kHz has the coefficients of BS.1770-4" {
    const s = shelf(48000);
    try testing.expectApproxEqAbs(@as(f64, 1.53512485958697), s.b0, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, -2.69169618940638), s.b1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 1.19839281085285), s.b2, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, -1.69065929318241), s.a1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.73248077421585), s.a2, 1e-9);
    const h = highpass(48000);
    try testing.expectApproxEqAbs(@as(f64, -1.99004745483398), h.a1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.99007225036621), h.a2, 1e-9);
}

fn sine(out: []f32, freq: f64, amp_db: f64, rate: f64, phase: f64) void {
    const amp = std.math.pow(f64, 10.0, amp_db / 20.0);
    for (out, 0..) |*v, i| v.* = @floatCast(amp * @sin(2.0 * std.math.pi * freq * @as(f64, @floatFromInt(i)) / rate + phase));
}

test "loudness: a 1 kHz sine at -23 dBFS on both channels is -23 LUFS (EBU Tech 3341 case 1), at 48 and 44.1 kHz" {
    for ([_]f64{ 48000, 44100 }) |rate| {
        const n: usize = @intFromFloat(rate * 10);
        const x = try testing.allocator.alloc(f32, n);
        defer testing.allocator.free(x);
        sine(x, 1000, -23, rate, 0);
        const m = try measure(testing.allocator, x, x, rate);
        try testing.expectApproxEqAbs(@as(f64, -23.0), m.integrated, 0.1);
        try testing.expectApproxEqAbs(@as(f64, -23.0), m.momentary_max, 0.1);
        try testing.expectApproxEqAbs(@as(f64, -23.0), m.short_term_max, 0.1);
        try testing.expectApproxEqAbs(@as(f64, -23.0), m.sample_peak, 0.01);
    }
}

test "loudness: the relative gate leaves out what is 10 LU below (EBU Tech 3341 case 3: -36, -23, -36 dBFS for 10, 60, 10 s)" {
    const rate = 48000.0;
    const sec: usize = 48000;
    const x = try testing.allocator.alloc(f32, 80 * sec);
    defer testing.allocator.free(x);
    sine(x[0 .. 10 * sec], 1000, -36, rate, 0);
    sine(x[10 * sec .. 70 * sec], 1000, -23, rate, 0);
    sine(x[70 * sec ..], 1000, -36, rate, 0);
    const m = try measure(testing.allocator, x, x, rate);
    try testing.expectApproxEqAbs(@as(f64, -23.0), m.integrated, 0.1);
    try testing.expect(m.gated_blocks < m.blocks);
}

test "loudness: the absolute gate leaves out what is below -70 LUFS (EBU Tech 3341 case 4); silence has no loudness" {
    const rate = 48000.0;
    const sec: usize = 48000;
    const x = try testing.allocator.alloc(f32, 100 * sec);
    defer testing.allocator.free(x);
    sine(x[0 .. 10 * sec], 1000, -72, rate, 0);
    sine(x[10 * sec .. 20 * sec], 1000, -36, rate, 0);
    sine(x[20 * sec .. 80 * sec], 1000, -23, rate, 0);
    sine(x[80 * sec .. 90 * sec], 1000, -36, rate, 0);
    sine(x[90 * sec ..], 1000, -72, rate, 0);
    const m = try measure(testing.allocator, x, x, rate);
    try testing.expectApproxEqAbs(@as(f64, -23.0), m.integrated, 0.1);
    // A quiet part alone, all of it below the absolute gate: no loudness.
    const quiet = try measure(testing.allocator, x[0 .. 10 * sec], x[0 .. 10 * sec], rate);
    try testing.expect(std.math.isNegativeInf(quiet.integrated));
    @memset(x, 0);
    const silent = try measure(testing.allocator, x[0..sec], x[0..sec], rate);
    try testing.expect(std.math.isNegativeInf(silent.integrated));
    try testing.expect(std.math.isNegativeInf(silent.true_peak));
}

test "loudness: the true peak finds the crest between the samples" {
    // A sine at a quarter of the rate, sampled 45 degrees off its crest:
    // every sample is at 0.707 of the amplitude, the true peak 3 dB above.
    const rate = 48000.0;
    const x = try testing.allocator.alloc(f32, 4800);
    defer testing.allocator.free(x);
    sine(x, rate / 4.0, -6.0, rate, std.math.pi / 4.0);
    const m = try measure(testing.allocator, x, x, rate);
    try testing.expectApproxEqAbs(@as(f64, -6.0 - 3.0103), m.sample_peak, 0.01);
    try testing.expectApproxEqAbs(@as(f64, -6.0), m.true_peak, 0.15);
    // Lower down the interpolator is all but exact. Faded in and out: a
    // sine cut off hard overshoots between its last samples (Gibbs), as a
    // converter would play it, and that is not what is measured here.
    sine(x, 997.0, -1.0, rate, 0.3);
    const fade = 480;
    for (0..fade) |i| {
        const g: f32 = @floatCast(0.5 - 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(i)) / fade));
        x[i] *= g;
        x[x.len - 1 - i] *= g;
    }
    const low = try measure(testing.allocator, x, x, rate);
    try testing.expectApproxEqAbs(@as(f64, -1.0), low.true_peak, 0.02);
    try testing.expect(low.true_peak >= low.sample_peak);
    // High up, at 18 kHz of 44.1 kHz, faded the same way: within 0.25 dB.
    const rate44 = 44100.0;
    sine(x, 18000.0, -3.0, rate44, 0.7);
    for (0..fade) |i| {
        const g: f32 = @floatCast(0.5 - 0.5 * @cos(std.math.pi * @as(f64, @floatFromInt(i)) / fade));
        x[i] *= g;
        x[x.len - 1 - i] *= g;
    }
    const high = try measure(testing.allocator, x, x, rate44);
    try testing.expectApproxEqAbs(@as(f64, -3.0), high.true_peak, 0.25);
}
