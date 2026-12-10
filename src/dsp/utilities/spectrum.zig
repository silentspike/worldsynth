const std = @import("std");

// ── Spectrum ─────────────────────────────────────────────────────
// The one FFT in double precision for what measures sound: the tests, the
// benchmarks and the presets' checks (presets/check.zig, character.zig).
// Not in the synth itself: nothing it plays runs through here.
// A plain radix-2 FFT in double precision, for tests that have to say where
// the energy of a signal lies (what a shaper folds back, what a limiter
// adds). Not for the audio thread: it computes its sines as it goes.

/// The spectrum of `re` + i `im` in their place. The length is a power of
/// two.
pub fn transform(re: []f64, im: []f64) void {
    const n = re.len;
    std.debug.assert(std.math.isPowerOfTwo(n) and im.len == n);
    // The samples into the order the butterflies need them in.
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const angle = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        var start: usize = 0;
        while (start < n) : (start += len) {
            for (0..len / 2) |k| {
                const turn = angle * @as(f64, @floatFromInt(k));
                const c = @cos(turn);
                const d = @sin(turn);
                const a = start + k;
                const b = a + len / 2;
                const tr = re[b] * c - im[b] * d;
                const ti = re[b] * d + im[b] * c;
                re[b] = re[a] - tr;
                im[b] = im[a] - ti;
                re[a] += tr;
                im[a] += ti;
            }
        }
    }
}

test "a sine on a line of the spectrum is on that line and nowhere else" {
    var re: [1024]f64 = undefined;
    var im = [_]f64{0.0} ** 1024;
    for (&re, 0..) |*sample, n| sample.* = @sin(2.0 * std.math.pi * 37.0 * @as(f64, @floatFromInt(n)) / 1024.0);
    transform(&re, &im);
    for (0..512) |line| {
        const magnitude = @sqrt(re[line] * re[line] + im[line] * im[line]);
        if (line == 37) {
            try std.testing.expectApproxEqAbs(@as(f64, 512.0), magnitude, 1.0e-9);
        } else {
            try std.testing.expect(magnitude < 1.0e-9);
        }
    }
}
