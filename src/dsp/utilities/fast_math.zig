const std = @import("std");

// ── Fast Math for Per-Sample Shaping ─────────────────────────────────
// Branch-free approximations of exp and sin for the waveshapers. The libm
// calls took 10 to 13 ns per sample (tube and diode distortion: 1700 ns per
// block against a budget of 300 ns); these are a handful of multiplications
// and vectorise. Errors are measured by the tests at the end of the file.

const LOG2_E: f32 = 1.4426950408889634;

// 2^(-f) on [0, 1), degree 5, fitted on Chebyshev nodes.
const P0: f32 = 9.999999452e-01;
const P1: f32 = -6.931432016e-01;
const P2: f32 = 2.401794895e-01;
const P3: f32 = -5.529960712e-02;
const P4: f32 = 9.210875561e-03;
const P5: f32 = -9.475536456e-04;

/// exp(-y) for y >= 0. Negative and NaN inputs are treated as 0, large ones
/// give a value below 1e-37. Absolute error below 3e-7.
pub inline fn exp_neg(y: f32) f32 {
    // @min/@max return the other operand for NaN, so `t` is always a number.
    const t = @max(0.0, @min(y * LOG2_E, 126.0));
    const k: i32 = @intFromFloat(t); // t >= 0: truncation is floor
    const f = t - @as(f32, @floatFromInt(k));
    const p = P0 + f * (P1 + f * (P2 + f * (P3 + f * (P4 + f * P5))));
    // 2^(-k) built from its exponent bits.
    const scale: f32 = @bitCast(@as(u32, @intCast(127 - k)) << 23);
    return p * scale;
}

// sin(pi * r) on [-0.5, 0.5] as r * (S1 + S3 r^2 + ... + S9 r^8).
const S1: f32 = 3.141592580e+00;
const S3: f32 = -5.167706866e+00;
const S5: f32 = 2.550031194e+00;
const S7: f32 = -5.980441939e-01;
const S9: f32 = 7.721838615e-02;

/// Arguments beyond this are limited: the result is meaningless there anyway
/// (a float has no fraction left) and the conversion to an integer must not
/// overflow.
pub const SIN_PI_LIMIT: f32 = 1.0e9;

/// sin(pi * u). Inputs are limited to +-SIN_PI_LIMIT, NaN counts as the
/// limit, so the result is always finite. Absolute error below 5e-7 for
/// |u| <= 8; beyond that the argument itself loses precision.
pub inline fn sin_pi(u: f32) f32 {
    const v = @max(-SIN_PI_LIMIT, @min(u, SIN_PI_LIMIT));
    // Nearest integer, halves away from zero.
    const k: i32 = @intFromFloat(v + std.math.copysign(@as(f32, 0.5), v));
    const r = v - @as(f32, @floatFromInt(k));
    const r2 = r * r;
    const s = r * (S1 + r2 * (S3 + r2 * (S5 + r2 * (S7 + r2 * S9))));
    // sin(pi (k + r)) = (-1)^k sin(pi r): flip the sign bit for odd k.
    const flip: u32 = @as(u32, @bitCast(k)) << 31;
    return @bitCast(@as(u32, @bitCast(s)) ^ flip);
}

/// sin(pi * u) for a vector of u in [0, 1], with the polynomial of sin_pi
/// and without its range reduction (the grains of the granular engine ask
/// for eight window positions at a time). Outside [0, 1] the result is
/// finite for finite u and means nothing.
pub inline fn sin_pi_unit(comptime lanes: comptime_int, u: @Vector(lanes, f32)) @Vector(lanes, f32) {
    const V = @Vector(lanes, f32);
    const upper = u >= @as(V, @splat(0.5));
    // sin(pi u) = -sin(pi (u - 1)): the upper half is folded onto [-0.5, 0].
    const r = u - @select(f32, upper, @as(V, @splat(1.0)), @as(V, @splat(0.0)));
    const r2 = r * r;
    const s = r * (@as(V, @splat(S1)) + r2 * (@as(V, @splat(S3)) + r2 * (@as(V, @splat(S5)) + r2 * (@as(V, @splat(S7)) + r2 * @as(V, @splat(S9))))));
    return @select(f32, upper, -s, s);
}

const INV_PI: f32 = 0.3183098861837907;

/// sin(x), see sin_pi.
pub inline fn sin(x: f32) f32 {
    return sin_pi(x * INV_PI);
}

// ── Powers and tanh for the warps (#544) ────────────────────────────
// The warps called std.math.pow and std.math.tanh in f64 for every sample of
// every unison voice. Coefficients: least squares on 20001 points with
// reweighting towards the largest error (a fit in numpy, not in the repository, of
// 2026-11-22): 2^f on [0, 1), degree 6, largest relative error 7.8e-9;
// log2((1+s)/(1-s)) odd in s, |s| <= 0.1716, largest error 6.0e-12.

const exp2_c = [_]f32{
    1.0000000077814144e+00, 6.9314681973360626e-01, 2.4023097126486592e-01,
    5.5480397753605165e-02, 9.6818266979240009e-03, 1.2432864364530088e-03,
    2.1667502987364473e-04,
};

const log2_c = [_]f32{ 2.885390081798479, 0.9617966717708595, 0.5770834721065782, 0.4116919419203222, 0.34022721451931853 };

/// 2^x for x from -126 up (below, 2^-126). Relative error below 3e-7.
pub inline fn exp2(x: f32) f32 {
    const xc = @max(x, -126.0);
    const n = @floor(xc);
    const f = xc - n;
    const p = exp2_c[0] + f * (exp2_c[1] + f * (exp2_c[2] + f * (exp2_c[3] + f * (exp2_c[4] + f * (exp2_c[5] + f * exp2_c[6])))));
    const e: u32 = @intCast(@as(i32, @intFromFloat(n)) + 127);
    const scale: f32 = @bitCast(e << 23);
    return p * scale;
}

/// log2(x) for a normal positive x (not zero, not denormal).
pub inline fn log2(x: f32) f32 {
    const bits: u32 = @bitCast(x);
    var e: f32 = @floatFromInt(@as(i32, @intCast(bits >> 23)) - 127);
    var m: f32 = @bitCast((bits & 0x007F_FFFF) | 0x3F80_0000); // [1, 2)
    // To [sqrt(1/2), sqrt(2)), where the series in s is shortest.
    const high = m > std.math.sqrt2;
    m = if (high) m * 0.5 else m;
    e = if (high) e + 1.0 else e;
    const s = (m - 1.0) / (m + 1.0);
    const s2 = s * s;
    return e + s * (log2_c[0] + s2 * (log2_c[1] + s2 * (log2_c[2] + s2 * (log2_c[3] + s2 * log2_c[4]))));
}

/// p^e for p in [0, 1] and e of 1 or more (the bend of the phase).
pub inline fn pow01(p: f32, e: f32) f32 {
    // Below 2^-126 the result is below 2^-126 as well: nothing.
    if (!(p >= std.math.floatMin(f32))) return 0.0;
    return exp2(e * log2(p));
}

/// tanh(x), held to [-1, 1].
pub inline fn tanh(x: f32) f32 {
    // Near zero 1 - 2/(e + 1) loses the digits that matter: the series,
    // to x^7, is right there to a few parts in 10^7 of x (a clip scaled by
    // 1/tanh(g) for a small g divides by such a value, #545).
    if (@abs(x) < 0.25) {
        const x2 = x * x;
        return x * (1.0 - x2 * (1.0 / 3.0 - x2 * (2.0 / 15.0 - x2 * (17.0 / 315.0))));
    }
    const a = @min(@abs(x), 9.0); // tanh(9) = 1 - 3e-8
    const e2 = exp2(a * (2.0 * std.math.log2e));
    const t = @min(1.0 - 2.0 / (e2 + 1.0), 1.0);
    return std.math.copysign(t, x);
}

// ── The same for vectors (#544) ─────────────────────────────────────
// Unison voices eight at a time. Lane by lane the operations of the scalar
// functions above, in the same order: a lane gives what the scalar gives
// (the tests hold them to it).

fn splat(comptime N: comptime_int, x: f32) @Vector(N, f32) {
    return @splat(x);
}

/// exp2 for a vector, see exp2.
pub inline fn exp2_v(comptime N: comptime_int, x: @Vector(N, f32)) @Vector(N, f32) {
    const xc = @max(x, splat(N, -126.0));
    const n = @floor(xc);
    const f = xc - n;
    const c = exp2_c;
    const p = splat(N, c[0]) + f * (splat(N, c[1]) + f * (splat(N, c[2]) + f * (splat(N, c[3]) + f * (splat(N, c[4]) + f * (splat(N, c[5]) + f * splat(N, c[6]))))));
    const ni: @Vector(N, i32) = @intFromFloat(n);
    const e: @Vector(N, u32) = @bitCast(ni + @as(@Vector(N, i32), @splat(127)));
    const scale: @Vector(N, f32) = @bitCast(e << @as(@Vector(N, u5), @splat(23)));
    return p * scale;
}

/// log2 for a vector of normal positive values, see log2.
pub inline fn log2_v(comptime N: comptime_int, x: @Vector(N, f32)) @Vector(N, f32) {
    const U = @Vector(N, u32);
    const I = @Vector(N, i32);
    const bits: U = @bitCast(x);
    const biased: I = @bitCast(bits >> @as(@Vector(N, u5), @splat(23)));
    var e: @Vector(N, f32) = @floatFromInt(biased - @as(I, @splat(127)));
    var m: @Vector(N, f32) = @bitCast((bits & @as(U, @splat(0x007F_FFFF))) | @as(U, @splat(0x3F80_0000)));
    const high = m > splat(N, std.math.sqrt2);
    m = @select(f32, high, m * splat(N, 0.5), m);
    e = @select(f32, high, e + splat(N, 1.0), e);
    const s = (m - splat(N, 1.0)) / (m + splat(N, 1.0));
    const s2 = s * s;
    const c = log2_c;
    return e + s * (splat(N, c[0]) + s2 * (splat(N, c[1]) + s2 * (splat(N, c[2]) + s2 * (splat(N, c[3]) + s2 * splat(N, c[4])))));
}

/// p^e for a vector of p in [0, 1], see pow01.
pub inline fn pow01_v(comptime N: comptime_int, p: @Vector(N, f32), e: f32) @Vector(N, f32) {
    const valid = p >= splat(N, std.math.floatMin(f32));
    const safe = @select(f32, valid, p, splat(N, 1.0));
    const r = exp2_v(N, splat(N, e) * log2_v(N, safe));
    return @select(f32, valid, r, splat(N, 0.0));
}

/// The sign of `sign` on the magnitude of `x`.
inline fn copysign_v(comptime N: comptime_int, x: @Vector(N, f32), sign: @Vector(N, f32)) @Vector(N, f32) {
    const U = @Vector(N, u32);
    const mag: U = @as(U, @bitCast(x)) & @as(U, @splat(0x7FFF_FFFF));
    const sgn: U = @as(U, @bitCast(sign)) & @as(U, @splat(0x8000_0000));
    return @bitCast(mag | sgn);
}

/// tanh for a vector, see tanh.
pub inline fn tanh_v(comptime N: comptime_int, x: @Vector(N, f32)) @Vector(N, f32) {
    const x2 = x * x;
    const series = x * (splat(N, 1.0) - x2 * (splat(N, 1.0 / 3.0) - x2 * (splat(N, 2.0 / 15.0) - x2 * splat(N, 17.0 / 315.0))));
    const a = @min(@abs(x), splat(N, 9.0));
    const e2 = exp2_v(N, a * splat(N, 2.0 * std.math.log2e));
    const t = @min(splat(N, 1.0) - splat(N, 2.0) / (e2 + splat(N, 1.0)), splat(N, 1.0));
    return @select(f32, @abs(x) < splat(N, 0.25), series, copysign_v(N, t, x));
}

/// sin(pi u) for a vector, see sin_pi.
pub inline fn sin_pi_v(comptime N: comptime_int, u: @Vector(N, f32)) @Vector(N, f32) {
    const v = @max(splat(N, -SIN_PI_LIMIT), @min(u, splat(N, SIN_PI_LIMIT)));
    const k: @Vector(N, i32) = @intFromFloat(v + copysign_v(N, splat(N, 0.5), v));
    const r = v - @as(@Vector(N, f32), @floatFromInt(k));
    const r2 = r * r;
    const s = r * (splat(N, S1) + r2 * (splat(N, S3) + r2 * (splat(N, S5) + r2 * (splat(N, S7) + r2 * splat(N, S9)))));
    const flip: @Vector(N, u32) = @as(@Vector(N, u32), @bitCast(k)) << @as(@Vector(N, u5), @splat(31));
    return @bitCast(@as(@Vector(N, u32), @bitCast(s)) ^ flip);
}

// ── Tests ────────────────────────────────────────────────────────────

test "exp_neg matches exp(-y)" {
    var max_err: f64 = 0.0;
    var i: usize = 0;
    while (i <= 400_000) : (i += 1) {
        const y: f32 = @as(f32, @floatFromInt(i)) * 0.0001; // 0 .. 40
        const exact = @exp(-@as(f64, y));
        max_err = @max(max_err, @abs(@as(f64, exp_neg(y)) - exact));
    }
    std.debug.print("\n[fast_math] exp_neg: max abs error {e:.2} on 0..40\n", .{max_err});
    try std.testing.expect(max_err < 3e-7);
}

test "exp_neg is defined for every input" {
    try std.testing.expectEqual(@as(f32, 1.0), @round(exp_neg(-5.0))); // treated as 0
    try std.testing.expect(exp_neg(1.0e30) < 1e-37);
    try std.testing.expect(exp_neg(std.math.inf(f32)) < 1e-37);
    try std.testing.expect(std.math.isFinite(exp_neg(std.math.nan(f32))));
}

test "sin_pi matches sin(pi u)" {
    var max_err: f64 = 0.0;
    var i: i64 = -800_000;
    while (i <= 800_000) : (i += 1) {
        const u: f32 = @as(f32, @floatFromInt(i)) * 0.00001; // -8 .. 8
        const exact = @sin(std.math.pi * @as(f64, u));
        max_err = @max(max_err, @abs(@as(f64, sin_pi(u)) - exact));
    }
    std.debug.print("\n[fast_math] sin_pi: max abs error {e:.2} on -8..8\n", .{max_err});
    try std.testing.expect(max_err < 5e-7);
}

test "sin matches the library sine and is finite everywhere" {
    var max_err: f64 = 0.0;
    var i: i64 = -200_000;
    while (i <= 200_000) : (i += 1) {
        const x: f32 = @as(f32, @floatFromInt(i)) * 0.0001; // -20 .. 20
        max_err = @max(max_err, @abs(@as(f64, sin(x)) - @sin(@as(f64, x))));
    }
    std.debug.print("\n[fast_math] sin: max abs error {e:.2} on -20..20\n", .{max_err});
    try std.testing.expect(max_err < 2e-6);
    for ([_]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), std.math.floatMax(f32), -3.0e20 }) |x| {
        const y = sin(x);
        try std.testing.expect(std.math.isFinite(y) and @abs(y) <= 1.0001);
    }
}

test "sin_pi_unit is sin_pi on [0, 1]" {
    var worst: f32 = 0.0;
    var i: usize = 0;
    while (i <= 8000) : (i += 8) {
        var u: [8]f32 = undefined;
        for (&u, 0..) |*value, lane| value.* = @as(f32, @floatFromInt(i + lane)) / 8000.0;
        const got: [8]f32 = sin_pi_unit(8, u);
        for (u, got) |value, result| {
            if (value > 1.0) continue;
            worst = @max(worst, @abs(result - sin_pi(value)));
        }
    }
    try std.testing.expect(worst < 1e-7);
}

fn grid(from: f64, to: f64, i: usize, n: usize) f64 {
    return from + (to - from) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
}

test "fast math: exp2 within 3e-7 relative from -30 to 26 (#544)" {
    var worst: f64 = 0;
    const n = 200_001;
    for (0..n) |i| {
        const x: f32 = @floatCast(grid(-30.0, 26.0, i, n));
        const exact = std.math.exp2(@as(f64, x));
        worst = @max(worst, @abs(@as(f64, exp2(x)) - exact) / exact);
    }
    try std.testing.expect(worst < 3e-7);
}

test "fast math: log2 within 3e-7 from 1e-30 to 1e6 (#544)" {
    var worst: f64 = 0;
    const n = 200_001;
    for (0..n) |i| {
        // Spread over the decades.
        const x: f32 = @floatCast(std.math.pow(f64, 10.0, grid(-30.0, 6.0, i, n)));
        // Relative to the result where it is beyond 1: an f32 near -100 is
        // itself 7.6e-6 apart from the next one, and no 3e-7 absolute can
        // be met there by any log2 that returns an f32.
        const exact = std.math.log2(@as(f64, x));
        worst = @max(worst, @abs(@as(f64, log2(x)) - exact) / @max(1.0, @abs(exact)));
    }
    std.debug.print("\n[#544] log2: largest error {e} (relative beyond 1)\n", .{worst});
    try std.testing.expect(worst < 3e-7);
}

test "fast math: p^e within 5e-7 of the exact power for the bend (p in [0,1], e in [1,4]) (#544)" {
    var worst: f64 = 0;
    for (0..401) |j| {
        const e: f32 = @floatCast(grid(1.0, 4.0, j, 401));
        for (0..2001) |i| {
            const p: f32 = @floatCast(grid(0.0, 1.0, i, 2001));
            const exact = std.math.pow(f64, p, e);
            worst = @max(worst, @abs(@as(f64, pow01(p, e)) - exact));
        }
    }
    try std.testing.expect(worst < 5e-7);
    try std.testing.expectEqual(@as(f32, 0.0), pow01(0.0, 2.5));
    try std.testing.expectEqual(@as(f32, 0.0), pow01(-0.0, 2.5));
}

test "fast math: tanh within 3e-7 and never past 1 (#544)" {
    var worst: f64 = 0;
    const n = 400_001;
    for (0..n) |i| {
        const x: f32 = @floatCast(grid(-20.0, 20.0, i, n));
        const t = tanh(x);
        try std.testing.expect(@abs(t) <= 1.0);
        worst = @max(worst, @abs(@as(f64, t) - std.math.tanh(@as(f64, x))));
    }
    try std.testing.expect(worst < 3e-7);
    try std.testing.expectEqual(@as(f32, 0.0), tanh(0.0));
    try std.testing.expect(std.math.signbit(tanh(-1e-3)));
}

test "fast math: the vector functions give lane by lane what the scalar ones give (#544)" {
    const N = 8;
    var worst = [_]f32{0} ** 5; // exp2, log2, pow01, tanh, sin_pi
    var i: usize = 0;
    while (i < 20000) : (i += N) {
        var a: [N]f32 = undefined;
        var b: [N]f32 = undefined;
        for (0..N) |l| {
            const t: f32 = @as(f32, @floatFromInt(i + l)) / 20000.0;
            a[l] = t * 40.0 - 20.0; // -20 .. 20
            b[l] = t; // 0 .. 1
        }
        const va: @Vector(N, f32) = a;
        const vb: @Vector(N, f32) = b;
        const e2: [N]f32 = exp2_v(N, va);
        const l2: [N]f32 = log2_v(N, vb + @as(@Vector(N, f32), @splat(1e-3)));
        const pw: [N]f32 = pow01_v(N, vb, 2.5);
        const th: [N]f32 = tanh_v(N, va * @as(@Vector(N, f32), @splat(0.3)));
        const sp: [N]f32 = sin_pi_v(N, va * @as(@Vector(N, f32), @splat(0.4)));
        for (0..N) |l| {
            worst[0] = @max(worst[0], @abs(e2[l] - exp2(a[l])) / exp2(a[l]));
            worst[1] = @max(worst[1], @abs(l2[l] - log2(b[l] + 1e-3)));
            worst[2] = @max(worst[2], @abs(pw[l] - pow01(b[l], 2.5)));
            worst[3] = @max(worst[3], @abs(th[l] - tanh(a[l] * 0.3)));
            worst[4] = @max(worst[4], @abs(sp[l] - sin_pi(a[l] * 0.4)));
        }
    }
    std.debug.print("\n[#544] vector against scalar: exp2 {e}, log2 {e}, pow01 {e}, tanh {e}, sin_pi {e}\n", .{ worst[0], worst[1], worst[2], worst[3], worst[4] });
    for (worst) |w| try std.testing.expect(w < 1e-6);
    // pow01 of 0 and of values below the smallest normal is 0, as the scalar.
    const zeros: [N]f32 = pow01_v(N, @splat(0.0), 2.0);
    for (zeros) |z| try std.testing.expectEqual(@as(f32, 0.0), z);
}
