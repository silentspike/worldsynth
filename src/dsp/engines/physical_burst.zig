//! The burst a string is plucked with, up to 4096 samples of it, worked out
//! in the block the note begins in (KarplusStrong.excite_color).
//!
//! Sample by sample, each waiting for the one before, it took 27 us on the
//! lowest notes: 5 ms for 64 of them on three oscillators, in a block of 2.9.
//! Here eight samples go at once.

const std = @import("std");

pub const ROOM = 4096;
const N = 8;
const V = @Vector(N, f32);
const V64 = @Vector(N, f64);

/// The white noise every note is plucked with: a string begins with the same
/// generator, so its first ROOM numbers are the same for every note.
pub const WHITE: [ROOM]f32 align(64) = blk: {
    @setEvalBranchQuota(20 * ROOM);
    var x: u64 = 0x9E3779B97F4A7C15;
    var out: [ROOM]f32 = undefined;
    for (&out) |*v| {
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        const unit = @as(f64, @floatFromInt(x *% 2685821657736338717)) / @as(f64, @floatFromInt(std.math.maxInt(u64)));
        v.* = @floatCast(unit * 2.0 - 1.0);
    }
    break :blk out;
};

/// The sum of the first n of them.
const WHITE_SUM: [ROOM + 1]f32 = blk: {
    @setEvalBranchQuota(4 * ROOM);
    var out: [ROOM + 1]f32 = undefined;
    var sum: f64 = 0.0;
    out[0] = 0.0;
    for (WHITE, out[1..]) |v, *o| {
        sum += v;
        o.* = @floatCast(sum);
    }
    break :blk out;
};

/// The powers p^1 to p^N.
fn powers(p: f64) [N]f64 {
    var out: [N]f64 = undefined;
    var v = p;
    for (&out) |*o| {
        o.* = v;
        v *= p;
    }
    return out;
}

/// y = (white - less) + pole y into `line`, from rest: where it ends, and the
/// sum of what it gave. Eight at a time: each takes in what lies 1, 2 and 4
/// before it, times the pole to that power, and all of them the last of the
/// eight before.
fn from_rest(line: []f32, less: f32, pole: f64) struct { end: f64, sum: f64 } {
    const p = powers(pole);
    const carry: V = @floatCast(@as(V64, p));
    const p1: V = @splat(@floatCast(p[0]));
    const p2: V = @splat(@floatCast(p[1]));
    const p4: V = @splat(@floatCast(p[3]));
    const none: V = @splat(0.0);
    const by1 = @Vector(N, i32){ -1, 0, 1, 2, 3, 4, 5, 6 };
    const by2 = @Vector(N, i32){ -1, -2, 0, 1, 2, 3, 4, 5 };
    const by4 = @Vector(N, i32){ -1, -2, -3, -4, 0, 1, 2, 3 };
    const mean: V = @splat(less);
    var y: f64 = 0.0;
    var sum: V = none;
    var i: usize = 0;
    while (i + N <= line.len) : (i += N) {
        var x = @as(V, WHITE[i..][0..N].*) - mean;
        x += p1 * @shuffle(f32, x, none, by1);
        x += p2 * @shuffle(f32, x, none, by2);
        x += p4 * @shuffle(f32, x, none, by4);
        const out = x + carry * @as(V, @splat(@floatCast(y)));
        y = x[N - 1] + p[N - 1] * y;
        sum += out;
        line[i..][0..N].* = out;
    }
    var rest: f64 = 0.0;
    while (i < line.len) : (i += 1) {
        y = WHITE[i] - less + pole * y;
        rest += y;
        line[i] = @floatCast(y);
    }
    return .{ .end = y, .sum = @reduce(.Add, sum) + rest };
}

/// Fill `line`, a pass of the loop, with the burst of `color` at `amp`; its
/// make-up (KarplusStrong.level), `white_level` for a white one.
///
/// Without its mean: the averaging loop passes DC with the highest gain of
/// all, and a burst's mean outlived every harmonic (about two thirds of the
/// output's energy lay below 20 Hz, at roughly -48 dBFS).
///
/// White, most of a burst's energy lies in partials the loop takes off within
/// a few periods and any filter above the string takes off at once: under the
/// init sound's lowpass at 1 kHz a note stood 14.5 dB under the saw (in
/// docs/models/physical_pluck.py 12.3 dB at C3 with the white burst, 0.6 dB
/// with 1/k). A one-pole integrator around the loop tilts it: flat up to its
/// corner, 1/k above. The corner is at harmonic (n/2)^(1-color) - 1 of the
/// loop of n samples: near half the sample rate as the color leaves 0 (the
/// white burst), at 0 at 1, where the pole is 1 and the burst is its running
/// sum, 1/k from the fundamental on; evenly in octaves between.
///
/// The pole's state at the burst's start is the one the burst leaves at its
/// end, so the loop holds one period of the tilted noise without a seam: with
/// S where a pass from rest ends, Y = pole^n Y + S. At a pole of 1 the burst
/// has no mean and Y is free: 0.
pub fn fill(line: []f32, amp: f32, color: f32, white_level: f32) f32 {
    const n = line.len;
    const len: f64 = @floatFromInt(n);
    const less: f32 = @floatCast(WHITE_SUM[n] / len);
    if (color <= 0.0) {
        for (line, WHITE[0..n]) |*y, x| y.* = amp * (x - less);
        return white_level;
    }
    const corner = std.math.pow(f64, len / 2.0, 1.0 - @as(f64, color)) - 1.0;
    const pole = @exp(-2.0 * std.math.pi * corner / len);
    const keep = 1.0 - @exp(-2.0 * std.math.pi * corner); // 1 - pole^n
    const pass = from_rest(line, less, pole);
    // What the state at the start adds to sample i: Y pole^(i+1).
    const start = if (keep > 1e-12) pass.end / keep else 0.0;
    const added = if (keep > 1e-12) start * pole * keep / (1.0 - pole) else 0.0;
    const mean = (pass.sum + added) / len;

    // The burst whole, its power, and the products of neighbours around the
    // loop. What is added is many times the burst where the pole is close to
    // 1, nearly all of it mean: the difference in f64.
    const p = powers(pole);
    const step: V64 = @splat(p[N - 1]);
    const next_to: V64 = @splat(pole);
    const m: V64 = @splat(mean);
    var adds = @as(V64, p) * @as(V64, @splat(start));
    var squares: V = @splat(0.0);
    var products: V = @splat(0.0);
    var i: usize = 0;
    while (i + N + 1 <= n) : (i += N) {
        const x = @as(V, line[i..][0..N].*) + @as(V, @floatCast(adds - m));
        const y = @as(V, line[i + 1 ..][0..N].*) + @as(V, @floatCast(adds * next_to - m));
        squares += x * x;
        products += x * y;
        line[i..][0..N].* = x;
        adds *= step;
    }
    // At most N samples are left.
    const tail: [N]f64 = adds - m;
    for (line[i..], tail[0 .. n - i]) |*x, a| x.* += @floatCast(a);
    var power: f64 = @reduce(.Add, squares);
    var along: f64 = @reduce(.Add, products);
    while (i < n) : (i += 1) {
        const x: f64 = line[i];
        power += x * x;
        along += x * line[if (i + 1 == n) 0 else i + 1];
    }
    if (power <= 0.0) return white_level;
    const g: f32 = @floatCast(@as(f64, amp) / @sqrt(3.0) / @sqrt(power / len));
    for (line) |*x| x.* *= g;
    // The first period is the burst through the loop's two-point average, and
    // the make-up is what that takes of its power: ((x + y) / 2)^2 summed is
    // half the squares and half the products. Half of a white one
    // (PLUCK_LEVEL), next to nothing of 1/k.
    const through = 0.5 * (power + along);
    return if (through > 0.0) @floatCast(@sqrt(power / through)) else white_level;
}

test "string's burst: eight samples at a time it is the one worked out sample by sample, at every length and color" {
    var white: [ROOM]f32 = undefined;
    var plain: [ROOM]f64 = undefined;
    var line: [ROOM]f32 = undefined;
    var state: u64 = 0x9E3779B97F4A7C15;
    for (&white) |*v| {
        // xorshift64*
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        v.* = @floatCast(@as(f64, @floatFromInt(state *% 2685821657736338717)) / @as(f64, @floatFromInt(std.math.maxInt(u64))) * 2.0 - 1.0);
    }
    var worst: f64 = 0.0;
    var worst_level: f64 = 0.0;
    for ([_]f32{ 0.0, 0.01, 0.1, 0.3, 0.5, 0.8, 0.95, 0.999, 1.0 }) |color| {
        var n: usize = 2;
        while (n <= ROOM) : (n = if (n < 40) n + 1 else n + n / 16 + 1) {
            const len: f64 = @floatFromInt(n);
            var mean: f64 = 0.0;
            for (white[0..n]) |v| mean += v / len;
            for (plain[0..n], white[0..n]) |*y, v| y.* = v - mean;
            var level: f64 = std.math.sqrt2;
            if (color > 0.0) {
                const corner = std.math.pow(f64, len / 2.0, 1.0 - @as(f64, color)) - 1.0;
                const pole = @exp(-2.0 * std.math.pi * corner / len);
                var end: f64 = 0.0;
                for (plain[0..n]) |v| end = v + pole * end;
                const keep = 1.0 - std.math.pow(f64, pole, len);
                var y = if (keep > 1e-12) end / keep else 0.0;
                mean = 0.0;
                for (plain[0..n]) |*v| {
                    y = v.* + pole * y;
                    v.* = y;
                    mean += y / len;
                }
                var power: f64 = 0.0;
                var through: f64 = 0.0;
                for (plain[0..n]) |*v| v.* -= mean;
                for (0..n) |i| {
                    power += plain[i] * plain[i];
                    const avg = 0.5 * (plain[i] + plain[(i + 1) % n]);
                    through += avg * avg;
                }
                for (plain[0..n]) |*v| v.* *= 1.0 / @sqrt(3.0 * power / len);
                if (through > 0.0) level = @sqrt(power / through);
            }
            const got = fill(line[0..n], 1.0, color, std.math.sqrt2);
            var off: f64 = 0.0;
            var whole: f64 = 0.0;
            for (plain[0..n], line[0..n]) |x, y| {
                off += (x - y) * (x - y);
                whole += x * x;
            }
            worst = @max(worst, off / whole);
            worst_level = @max(worst_level, @abs(got / level - 1.0));
        }
    }
    std.debug.print("\n[string's burst] {d:.1} dB under the plain way's at most, its make-up within {d:.7}\n", .{ 10.0 * std.math.log10(worst + 1e-30), worst_level });
    // 90 dB, as for every two ways of one calculation here.
    try std.testing.expect(worst < 1e-9);
    try std.testing.expect(worst_level < 1e-4);
}
