//! What a wave has above half the sample rate folds back into what is heard. Here every bin of the spectrum is
//! asked, for each of the three tabled waves, at 1 kHz and at the top of the keyboard, also bent up through the
//! path the engine takes with vibrato and the wheel. These checks stood among the benchmarks, which no CI runs.

const std = @import("std");
const oscillator = @import("../../dsp/oscillator.zig");

const BLOCK = oscillator.BLOCK_SIZE;
const N = 8192;
const LIMIT_DB: f64 = -80.0;

/// The loudest bin that is no partial of the wave, in dB against its fundamental at bin `fund`. The tone lies on a
/// bin, so a Hann window spreads each partial over the bins beside it and no further; two on each side are left out.
/// A square and a triangle have the odd partials alone: an even one counts as what does not belong.
fn largest_stranger_db(signal: *const [N]f32, fund: usize, odd_only: bool) f64 {
    var re: [N]f64 = undefined;
    var im = [_]f64{0.0} ** N;
    for (signal, 0..) |x, i| {
        const window = 0.5 * (1.0 - @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / N));
        re[@bitReverse(@as(u13, @intCast(i)))] = @as(f64, x) * window;
    }
    fft(&re, &im);
    const tone = re[fund] * re[fund] + im[fund] * im[fund];
    var worst: f64 = 0.0;
    for (2..N / 2) |k| {
        const step = if (odd_only) 2 * fund else fund;
        // The distance to the nearest partial: they stand at fund, fund + step, fund + 2 step, ...
        const from = if (k > fund) (k - fund) % step else fund - k;
        if (@min(from, if (k > fund) step - from else from) <= 2) continue;
        worst = @max(worst, re[k] * re[k] + im[k] * im[k]);
    }
    return 10.0 * @log10(worst / tone + 1e-30);
}

/// In place, the input in bit-reversed order.
fn fft(re: *[N]f64, im: *[N]f64) void {
    var size: usize = 2;
    while (size <= N) : (size *= 2) {
        const half = size / 2;
        for (0..half) |j| {
            const angle = -2.0 * std.math.pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(size));
            const c = @cos(angle);
            const s = @sin(angle);
            var a = j;
            while (a < N) : (a += size) {
                const b = a + half;
                const tr = c * re[b] - s * im[b];
                const ti = c * im[b] + s * re[b];
                re[b] = re[a] - tr;
                im[b] = im[a] - ti;
                re[a] += tr;
                im[a] += ti;
            }
        }
    }
}

const Pitch = struct { bin: usize, bend: f32, name: []const u8 };
/// Bins of 44100 / 8192 = 5.383 Hz.
const PITCHES = [_]Pitch{
    .{ .bin = 186, .bend = 1.0, .name = "1 kHz" },
    .{ .bin = 389, .bend = 1.0, .name = "C7" },
    .{ .bin = 778, .bend = 1.0, .name = "C8" },
    // Bent up an octave: the table must be the one of C8.
    .{ .bin = 778, .bend = 2.0, .name = "C7 bent to C8" },
};

test "waves: saw, square and triangle hold nothing but their partials above -80 dB, at 1 kHz, C7, C8 and bent up to C8" {
    for ([_]oscillator.WaveType{ .saw, .square, .triangle }) |wave| {
        for (PITCHES) |p| {
            const inc: f32 = @as(f32, @floatFromInt(p.bin)) / N / p.bend;
            var signal: [N]f32 = undefined;
            var phase: f32 = 0.0;
            const ramp = [_]f32{p.bend} ** BLOCK;
            var at: usize = 0;
            while (at < N) : (at += BLOCK) {
                const out = signal[at..][0..BLOCK];
                if (p.bend == 1.0)
                    oscillator.process_block(&phase, inc, wave, out)
                else
                    oscillator.process_block_ramp_n(&phase, inc, &ramp, wave, out);
            }
            const stranger = largest_stranger_db(&signal, p.bin, wave != .saw);
            std.debug.print("\n[folds] {s} {s}: {d:.1} dB\n", .{ @tagName(wave), p.name, stranger });
            try std.testing.expect(stranger < LIMIT_DB);
        }
    }
}

test "waves: the measure of the folds hears them in waves that are not band-limited" {
    for (PITCHES[0..3]) |p| {
        const inc = @as(f64, @floatFromInt(p.bin)) / N;
        var saw: [N]f32 = undefined;
        var square: [N]f32 = undefined;
        for (&saw, &square, 0..) |*a, *b, i| {
            const turn = @mod(inc * @as(f64, @floatFromInt(i)), 1.0);
            a.* = @floatCast(2.0 * turn - 1.0);
            b.* = if (turn < 0.5) 1.0 else -1.0;
        }
        const of_saw = largest_stranger_db(&saw, p.bin, false);
        const of_square = largest_stranger_db(&square, p.bin, true);
        std.debug.print("\n[folds] not band-limited, {s}: saw {d:.1} dB, square {d:.1} dB\n", .{ p.name, of_saw, of_square });
        try std.testing.expect(of_saw > -45.0 and of_square > -45.0);
    }
}
