const std = @import("std");

// ── Fractional Delay ─────────────────────────────────────────────────
// Reading a delay line between two samples, for delays that are tuned
// (comb filter) or that move (chorus, flanger).
//
// Linear interpolation is a lowpass whose strength depends on the position
// between the two samples: nothing on a sample, -2 dB at 10 kHz and -5 dB at
// 15 kHz half-way. A moving delay then makes the highs breathe, and a tuned
// loop is brighter or duller depending on where its pitch happens to fall.
// The fifth-order Lagrange interpolator used here loses 0.16 dB at 10 kHz
// and 1.4 dB at 15 kHz in the worst position.
//
// The position is split into whole samples and fraction before anything is
// subtracted from the write counter. Forming `write_pos - delay` in a 32-bit
// float loses the fraction as the counter grows: a quarter of a sample after
// ninety seconds at 48 kHz, a whole sample after six minutes.

/// Value at position `d` (0 <= d < 1) between `x_0` and `x_1`, from six
/// samples at the positions -2 .. 3.
pub inline fn lagrange6(x_m2: f32, x_m1: f32, x_0: f32, x_1: f32, x_2: f32, x_3: f32, d: f32) f32 {
    return lagrange6_of(f32, x_m2, x_m1, x_0, x_1, x_2, x_3, d);
}

/// lagrange6 for `T` = f32 or a vector of f32 (several reads at once).
pub inline fn lagrange6_of(comptime T: type, x_m2: T, x_m1: T, x_0: T, x_1: T, x_2: T, x_3: T, d: T) T {
    // Finite inputs, and the order of the additions does not matter at the
    // accuracy needed here: let the compiler fuse and vectorise.
    @setFloatMode(.optimized);
    const c = struct {
        inline fn of(value: f32) T {
            return if (T == f32) value else @splat(value);
        }
    }.of;
    // Weight of the sample at node k: product of (d - j) over the other
    // nodes j, divided by the product of (k - j). The shared factors are
    // multiplied once.
    const a = d + c(2.0);
    const b = d + c(1.0);
    const e = d - c(1.0);
    const f = d - c(2.0);
    const g = d - c(3.0);
    const ab = a * b;
    const de = d * e;
    const fg = f * g;
    const de_fg = de * fg;
    const ab_fg = ab * fg;
    const ab_de = ab * de;
    const near = (x_0 * (e * c(-1.0 / 12.0)) + x_1 * (d * c(1.0 / 12.0))) * ab_fg;
    const left = (x_m2 * (b * c(-1.0 / 120.0)) + x_m1 * (a * c(1.0 / 24.0))) * de_fg;
    const right = (x_2 * (g * c(-1.0 / 24.0)) + x_3 * (f * c(1.0 / 120.0))) * ab_de;
    return near + (left + right);
}

/// Smallest delay `read` accepts: two samples on the near side.
pub const MIN_DELAY: f32 = 2.0;

/// Largest delay `read` accepts in a line of `size` samples.
pub fn maxDelay(comptime size: u32) f32 {
    return @as(f32, @floatFromInt(size)) - 4.0;
}

/// The line `delay` samples behind `write_pos`: a delay of k is the sample at
/// index write_pos - k. `size` is a power of two, `delay` lies in
/// [MIN_DELAY, maxDelay(size)].
pub inline fn read(comptime size: u32, line: *const [size]f32, write_pos: u32, delay: f32) f32 {
    comptime std.debug.assert(std.math.isPowerOfTwo(size));
    const mask: u32 = size - 1;
    const whole_f = @floor(delay);
    const base = write_pos -% @as(u32, @intFromFloat(whole_f));
    return lagrange6(
        line[(base +% 2) & mask],
        line[(base +% 1) & mask],
        line[base & mask],
        line[(base -% 1) & mask],
        line[(base -% 2) & mask],
        line[(base -% 3) & mask],
        delay - whole_f,
    );
}

/// Several reads at once (the voices of a chorus): lane i is `delays[i]`
/// samples behind `write_pos` in `lines[i]`, each delay within
/// [MIN_DELAY, maxDelay(size)]. The lines share the write position.
pub inline fn read_lanes(
    comptime size: u32,
    comptime lanes: u32,
    lines: [lanes]*const [size]f32,
    write_pos: u32,
    delays: @Vector(lanes, f32),
) @Vector(lanes, f32) {
    comptime std.debug.assert(std.math.isPowerOfTwo(size));
    const V = @Vector(lanes, f32);
    const mask: u32 = size - 1;
    const whole_f = @floor(delays);
    const whole: @Vector(lanes, u32) = @intFromFloat(whole_f);
    var taps: [6]V = undefined;
    inline for (0..lanes) |lane| {
        const base = write_pos -% whole[lane];
        // taps[k] holds the sample at whole - 2 + k samples of delay.
        inline for (0..6) |k| {
            taps[k][lane] = lines[lane][(base +% 2 -% @as(u32, k)) & mask];
        }
    }
    return lagrange6_of(V, taps[0], taps[1], taps[2], taps[3], taps[4], taps[5], delays - whole_f);
}

// ── Tests ────────────────────────────────────────────────────────────

test "lagrange6 returns the samples at whole positions" {
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), lagrange6(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 0.0), 1e-6);
    // A straight line is reproduced anywhere.
    try std.testing.expectApproxEqAbs(@as(f32, 3.25), lagrange6(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 0.25), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.9), lagrange6(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 0.9), 1e-5);
}

test "read delays a sine by a fraction of a sample at any write position" {
    const size: u32 = 1024;
    var line: [size]f32 = undefined;
    // 3 kHz at 48 kHz: error of the interpolator itself is below 1e-4 here.
    const omega = 2.0 * std.math.pi * 3000.0 / 48000.0;
    var worst: f64 = 0.0;
    for ([_]u32{ 500, 16_000_000, 4_000_000_000 }) |start| {
        for (0..size) |k| {
            const index = (start -% @as(u32, @intCast(k))) & (size - 1);
            line[index] = @floatCast(@sin(omega * (1000.0 - @as(f64, @floatFromInt(k)))));
        }
        for ([_]f32{ 2.0, 7.25, 40.5, 333.75, 1019.999 }) |delay| {
            const exact = @sin(omega * (1000.0 - @as(f64, delay)));
            worst = @max(worst, @abs(@as(f64, read(size, &line, start, delay)) - exact));
        }
    }
    try std.testing.expect(worst < 2e-4);
}

test "interpolator keeps the highs half-way between two samples" {
    // Gain for a tone at the worst position, d = 0.5.
    const tones = [_]f64{ 5_000.0, 10_000.0, 15_000.0 };
    const floors_db = [_]f64{ -0.02, -0.2, -1.6 };
    for (tones, floors_db) |hz, floor_db| {
        const omega = 2.0 * std.math.pi * hz / 48000.0;
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        // Response of the six taps: sum of c_k e^{-j omega (k - 0.5)}.
        var taps: [6]f32 = undefined;
        for (0..6) |k| {
            var impulse = [_]f32{0.0} ** 6;
            impulse[k] = 1.0;
            taps[k] = lagrange6(impulse[0], impulse[1], impulse[2], impulse[3], impulse[4], impulse[5], 0.5);
        }
        for (taps, 0..) |c, k| {
            const position = @as(f64, @floatFromInt(k)) - 2.5;
            re += @as(f64, c) * @cos(omega * position);
            im += @as(f64, c) * @sin(omega * position);
        }
        const gain_db = 20.0 * std.math.log10(@sqrt(re * re + im * im));
        try std.testing.expect(gain_db > floor_db);
        try std.testing.expect(gain_db < 0.001);
    }
}

test "read_lanes equals single reads, each lane from its own line" {
    const size: u32 = 256;
    var first: [size]f32 = undefined;
    var second: [size]f32 = undefined;
    var seed: u32 = 99;
    for (&first, &second) |*a, *b| {
        seed = seed *% 1664525 +% 1013904223;
        a.* = @as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0;
        seed = seed *% 1664525 +% 1013904223;
        b.* = @as(f32, @floatFromInt(seed >> 8)) / 8388608.0 - 1.0;
    }
    const delays = @Vector(4, f32){ 2.0, 17.3, 100.75, 251.999 };
    const lines = [4]*const [size]f32{ &first, &second, &first, &second };
    const together = read_lanes(size, 4, lines, 4_000_000_123, delays);
    inline for (0..4) |lane| {
        try std.testing.expectApproxEqAbs(read(size, lines[lane], 4_000_000_123, delays[lane]), together[lane], 1e-5);
    }
}
