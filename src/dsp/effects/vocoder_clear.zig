const std = @import("std");
const dispersion = @import("../utilities/dispersion.zig");

// ── Clear vocoder: linear prediction on a warped scale (WP-451) ──────────
// The envelope of the modulator is found by linear prediction on a
// frequency scale warped as hearing is (an all-pass chain in place of the
// delays), and put on the carrier, whose own envelope is taken out first
// (whitening). The design stands on a numerical model (a voice
// whose envelope is known):
//   - order 20 for the modulator, 12 for the carrier, the warp lambda 0.5 at
//     44.1 kHz and (3r - 1) / (3r + 1) at r = rate / 44100 (the same stretch
//     low in the spectrum at every rate): the shape of a vowel 2.1 to 3.0 dB
//     from the truth from 90 to 220 Hz;
//   - a Hann frame of 1024 samples (at 44.1 kHz) ending at each block, the
//     warped autocorrelation (its sums and Levinson in double precision:
//     in single the coefficients were 0.15 off, and Levinson failed in 354
//     of 450 frames), a Gaussian window over the lags whose width follows
//     the voice's pitch (0.2 of the distance of its first two harmonics on
//     the warped scale), so that a low voice is smoothed less and a high one
//     does not show its harmonics;
//   - the coefficients ramped sample by sample from block to block, the
//     synthesis a warped lattice whose loop without delay is solved exactly;
//   - the formants shifted by the warp of the synthesis: lambda_s =
//     (lambda - mu) / (1 - lambda mu), mu = (2^(s/12) - 1) / (2^(s/12) + 1)
//     (the peaks where they are expected to 1 Hz);
//   - hiss: the first reflection coefficient tells a sibilant (vowels
//     -0.83 to -1.0, /s/ +0.37 to +0.44, /f/ +0.06 to +0.33), on above -0.55,
//     off under -0.70, then noise in place of the carrier;
//   - the level of the output brought to the modulator's (+-12 dB, 30 ms).

/// From how much on a note repeats (`note_period`).
const REPEATS: f64 = 0.8;

pub const ORDER: usize = 20;
pub const CAR_ORDER: usize = 12;
pub const BLOCK: usize = 128;
pub const FRAME_MAX: usize = 4096;
const DEC: usize = 8;
const PITCH_MAX: usize = FRAME_MAX / DEC;
const PITCH_EVERY: usize = 4;
const NOISE_CORRECTION: f64 = 1e-6;
const SILENCE: f64 = 1e-12;
const SIB_ON: f32 = -0.55;
const SIB_OFF: f32 = -0.70;
const SIB_GATE: f64 = 1e-6; // -60 dBFS
/// Where its noise starts, at each reset: two takes after one are the same.
const NOISE_START: u32 = 0x2545F491;
const AGC_MAX_DB: f32 = 12.0;
/// And down: a modulator of one partial rings 20 to 25 dB up where the
/// carrier has one. At 12 dB a sine under its own pitch stood 8 dB over.
const AGC_DOWN_DB: f32 = 40.0;
/// A voice whose match moves by less than this in a hop (1 dB) stands still,
/// if the two halves of its frame are within 3 dB of one another as well.
const STILL: f32 = 1.122;
/// And one whose match is this much elsewhere has changed: matched at once.
const CHANGE_DB: f32 = 3.0;
/// How far a voice moves in a frame (`voice_moved`): noise that stands by up
/// to the first, from a hiss to a vowel by far more than the second.
const VOICE_STANDS: f32 = 0.3;
const VOICE_MOVES: f32 = 1.0;
/// How fast the whitened carrier's gain may rise, per hop of BLOCK samples
/// (it falls at once): 20 dB in 58 ms at 44.1 kHz. A low note's first
/// impulse comes a period after its onset (15 ms at C2), so the gain may
/// rise little before it.
const RISE_DB: f32 = 1.0;
/// How fast the peak of the carrier's level falls, per hop: 6 dB in 61 ms
/// at 44.1 kHz (a 5 ms release is out of the frame long before).
const CAR_PEAK_FALL: f32 = 0.97;
/// The gain held over silence is taken from frames whose carrier level is
/// within 3 dB of its peak (a low note's frames swing by 2.2 dB).
const HOLD_NEAR: f32 = 0.7;
/// The gain stands where it was measured while within 3 dB of it: a low
/// note's frame holds one impulse or two, and its measured gain swings by
/// 2.6 dB from hop to hop at C2 (at 0.97 the level match never counted a
/// frame of such a note after a reset, and stood at 1 for good).
const GAIN_NEAR: f32 = 0.70794578;
/// The modulator's nominal level (vocoder_classic.MOD_REF, EBU R68).
const MOD_REF: f32 = 0.12589254;
/// The handover at a note's onset from the unwhitened carrier to the
/// whitened one, in the carrier's periods (a frame without a pitch). A hard
/// switch moved the energy from the saw's ramp into one pulse a period at
/// once, and the first whitened gain, measured over 1.5 periods holding one
/// pulse, stood 1.4 dB over (up to 2.03 dB in one placing). Two periods held
/// a low sine back: its unwhitened branch rings up more slowly than the
/// whitened one takes over, and a C2 stood 2.2 dB under between 25 and 50 ms,
/// 1.2 over one period. A C2 saw's first six periods stay within 0.32 dB of
/// the held note on average over 24 onsets.
const FADE_PERIODS: f64 = 1.0;
/// A whitened carrier this far foretold by its last two samples (-36 dB) is
/// a tone, or a few: a sine -56 dB at worst in a hop, a chord of sines -40, a
/// saw through a low-pass at 400 Hz -33, a triangle -6, a saw 0 (model).
const TONE: f64 = 2.5e-4;
/// Under this much of Flatten the whitening leaves of a sine what it leaves
/// of a saw, and there is nothing to keep it from.
const TONE_FLATTEN: f32 = 0.98;
/// What is left of the last note where the first frame of the next begins,
/// against what whitening leaves of that frame: more than this and the frame
/// is not the note's own (`rest_of_last`). In a note that is nearly a tone
/// less than that hides whether it is one, for the whitening raises what is
/// bright beside it: the second, against what may be new in a tone. Whitening
/// leaves less than the third of what is near a tone, and more than the fourth
/// of what is not.
const REST_SHARE: f64 = 0.1;
const REST_HIDES: f64 = 0.02;
const REST_NEAR_TONE: f64 = 1e-4;
const REST_FAR_FROM_TONE: f64 = 1e-3;
/// What does not fall by so much in about so long, a release of 8 s, sounds on
/// as it was. By the period a C6 of 1 s did.
const REST_FALLS: f64 = 0.99;
const REST_SPAN_S: f64 = 0.010;
/// It is waited out for two frames at most, and not at all where it falls by
/// less than this in them: under a long release both sound, and a dark C2 after
/// a C6 of 400 ms and more was 17 to 24 dB under for three pieces of 25 ms.
const REST_FRAMES = 2;
const REST_STAYS: f64 = 0.25;
/// How long a rise may take to be a new note's, and how far back what is left
/// of the last one is looked for, in seconds: a dark C2 with 100 ms of attack
/// was 6 dB over a C5 of 50 ms release only 6 ms after it had begun.
const RISE_S: f64 = 0.012;
/// After its key and its attack a note may still be on its way here: through
/// the oversampling of its filter and the effects in front.
const AWAITED_S: f32 = 0.020;
/// How rough a new note is: the power of its second difference against its
/// own. Under the first it goes through as it came, as a first note does; over
/// the second through the last one's whitening, and between them it goes over.
/// A saw at C1 has 0.008 at 96 kHz, one at C2 0.03 at 48; through 250 Hz under
/// 1e-6. What the last whitening leaves of them does not tell them apart: -4
/// to -14 dB of the open ones, -6 to -26 of the dark one.
const EARLY_SMOOTH: f64 = 1e-4;
const EARLY_ROUGH: f64 = 1e-3;
/// How long the whitening takes from whole to none, and back, by where the
/// carrier is when it stops or starts being a tone. Still near TONE, it got
/// there slowly (a filter that opens), and the two sound apart (a dull saw
/// under a hiss by 25 dB); TONE_CLEAR dB away, it is another sound at once.
const TONE_GLIDE_S: f64 = 1.5;
const TONE_GLIDE_CLEAR_S: f64 = 0.1;
const TONE_CLEAR: f64 = 24.0;
/// The noise its analysis assumes there, in decades over NOISE_CORRECTION:
/// at a hundred times the carrier nothing is left to whiten.
const TONE_DECADES: f64 = 8.0;
/// The most the sum of two opposed branches is raised there (6 dB).
const HAND_OVER_UP: f64 = 2.0;

/// The warp at a sample rate.
pub fn lambda_for(rate: f32) f32 {
    const r = rate / 44100.0;
    return (3.0 * r - 1.0) / (3.0 * r + 1.0);
}

/// The synthesis warp that shifts the formants by `semitones`.
pub fn lambda_for_shift(lambda: f32, semitones: f32) f32 {
    const r = std.math.exp2(semitones / 12.0);
    const mu = (r - 1.0) / (r + 1.0);
    return (lambda - mu) / (1.0 - lambda * mu);
}

/// The warped frequency (rad) of `w` (rad).
fn theta(w: f64, lambda: f64) f64 {
    return w + 2.0 * std.math.atan2(lambda * @sin(w), 1.0 - lambda * @cos(w));
}

/// One frame's analysis: reflection coefficients and gain.
const Analysis = struct {
    k: [ORDER]f32 = .{0.0} ** ORDER,
    g: f32 = 0.0,
    power: f64 = 0.0,
    silent: bool = true,
    /// What the coefficients were made from, the lag window in it.
    r: [ORDER + 1]f64 = @splat(0.0),
};

/// The warped autocorrelation of `xw` (windowed, zero outside), lags 0..p,
/// the chain in single precision and the sums in double; then the lag
/// window, the noise correction and Levinson-Durbin.
/// The sum of x[n] x[n - tau] over n from tau, in 32 sums side by side
/// (one sum after another, the pitch's 100 to 240 lags were a chain each).
/// In single precision: 16 terms a sum at most, a millionth of the peak.
/// Before `from` all x are zero: no product there.
fn lag_product(x: []const f32, tau: usize, from: usize) f64 {
    const L = 32;
    var acc: @Vector(L, f32) = @splat(0.0);
    // Whole vectors are left out, so that each sum keeps its terms.
    var n = tau + from / L * L;
    while (n + L <= x.len) : (n += L) {
        const a: @Vector(L, f32) = x[n..][0..L].*;
        const b: @Vector(L, f32) = x[n - tau ..][0..L].*;
        acc += a * b;
    }
    var sum: f64 = @reduce(.Add, @as(@Vector(L, f64), @floatCast(acc)));
    while (n < x.len) : (n += 1) sum += @as(f64, x[n]) * x[n - tau];
    return sum;
}

/// The power of `x`: sixteen sums side by side.
fn power_of(x: []const f32) f64 {
    const L = 16;
    var acc: @Vector(L, f64) = @splat(0.0);
    var n: usize = 0;
    while (n + L <= x.len) : (n += L) {
        const a: @Vector(L, f64) = @floatCast(@as(@Vector(L, f32), x[n..][0..L].*));
        acc += a * a;
    }
    var sum = @reduce(.Add, acc);
    for (x[n..]) |v| sum += @as(f64, v) * v;
    return sum;
}

/// The last `len` samples of a history that ends before `end`: the older
/// piece and the one after the ring's seam.
fn last_of(ring: *const [FRAME_MAX]f32, end: usize, len: usize) [2][]const f32 {
    const older = len -| end;
    return .{ ring[FRAME_MAX - older ..], ring[end - (len - older) .. end] };
}

fn power_of_last(ring: *const [FRAME_MAX]f32, end: usize, len: usize) f64 {
    const pieces = last_of(ring, end, len);
    return power_of(pieces[0]) + power_of(pieces[1]);
}

/// How much of a sound its last two samples do not foretell, against its
/// power (0: a sine, 1: noise); samples `apart` from one another.
fn unforetold(x: []const f32, apart: usize) f64 {
    const V = @Vector(8, f64);
    const F = @Vector(8, f32);
    const n = x.len - 2 * apart;
    var sums: [6]V = @splat(@splat(0.0));
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        const b: V = @floatCast(@as(F, x[i..][0..8].*));
        const a: V = @floatCast(@as(F, x[i + apart ..][0..8].*));
        const y: V = @floatCast(@as(F, x[i + 2 * apart ..][0..8].*));
        for (&sums, [_]V{ y * y, y * a, y * b, a * a, a * b, b * b }) |*sum, v| sum.* += v;
    }
    var t: [6]f64 = undefined;
    for (&t, sums) |*v, sum| {
        v.* = 0.0;
        for (0..8) |k| v.* += sum[k];
    }
    // The least squares of two, a hair of its own power beside.
    const aa = t[3] * (1.0 + 1e-9);
    const bb = t[5] * (1.0 + 1e-9);
    const det = aa * bb - t[4] * t[4];
    if (t[0] <= 0.0 or det <= 0.0) return if (t[0] <= 0.0) 0.0 else 1.0;
    const p = (t[1] * bb - t[2] * t[4]) / det;
    const q = (t[2] * aa - t[1] * t[4]) / det;
    return @max(0.0, t[0] - p * t[1] - q * t[2]) / t[0];
}

fn copy_last(out: []f32, ring: *const [FRAME_MAX]f32, end: usize) void {
    const pieces = last_of(ring, end, out.len);
    @memcpy(out[0..pieces[0].len], pieces[0]);
    @memcpy(out[pieces[0].len..], pieces[1]);
}

/// The warped autocorrelation r[0..p] of `xw`: lag k is the sum of x[n]
/// times s_k[n], s_0 = x and s_k = D(s_(k-1)), D the all-pass
/// (z^-1 - l) / (1 - l z^-1): s_k[n] = l (s_k[n-1] - s_(k-1)[n]) + s_(k-1)[n-1].
/// All lags at once, as a wavefront: at step t lag k is at sample t - k,
/// where lag k - 1 was a step before, so each step is one vector of lags and
/// the chain from step to step is one deep. Lag by lag, each pass over the
/// frame was a chain from sample to sample, p of them one after the other
/// (most of Clear's 131 us a block, ReleaseFast). The same
/// products, in the same order, in the same precision: the same numbers.
/// As many lanes as the order needs (the carrier's 12 in 16, the
/// modulator's 20 in 32): a lane more is a lane of work every step.
fn warped_autocorrelation(xw: []const f32, lambda: f32, p: usize, r: *[ORDER + 1]f64) void {
    if (p < 16) wavefront(16, xw, lambda, p, r) else wavefront(32, xw, lambda, p, r);
}

fn wavefront(comptime L: usize, xw: []const f32, lambda: f32, p: usize, r: *[ORDER + 1]f64) void {
    const V = @Vector(L, f32);
    const W = @Vector(L, f64);
    comptime std.debug.assert(32 > ORDER);
    // Lane k from lane k - 1, lane 0 a zero.
    const shift = comptime blk: {
        var m: [L]i32 = undefined;
        m[0] = -1;
        for (1..L) |k| m[k] = k - 1;
        break :blk m;
    };
    const lam: V = @splat(lambda);
    const n = xw.len;
    // The samples from the last to the first, between zeros: those the lags
    // are at in a step, x at t - k, lie side by side there.
    var back: [FRAME_MAX + 3 * 32]f64 = undefined;
    const last = n + p;
    @memset(back[0 .. p + 1], 0.0);
    for (xw, 0..) |x, i| back[last - i] = x;
    @memset(back[last + 1 ..][0..L], 0.0);
    var cur: V = @splat(0.0); // s_k at sample t - 1 - k
    var below: V = @splat(0.0); // s_(k-1) at sample t - k
    var acc: W = @splat(0.0);
    var lane0: V = @splat(0.0);
    for (0..n + p) |t| {
        const x: f32 = if (t < n) xw[t] else 0.0;
        lane0[0] = x;
        // At t - k - 1 it is what it was a step before (in lane 0 the
        // sample, and that lane is set below).
        const below_old = below;
        below = @shuffle(f32, cur, lane0, shift);
        var next = lam * (cur - below) + below_old;
        next[0] = x;
        const xs: W = back[last - t ..][0..L].*;
        acc += xs * @as(W, @floatCast(next));
        cur = next;
    }
    for (0..p + 1) |k| r[k] = acc[k];
}

fn analyse(xw: []f32, scratch: []f32, lambda: f32, p: usize, sigma: f64, window_power: f64) Analysis {
    _ = scratch;
    var r: [ORDER + 1]f64 = undefined;
    warped_autocorrelation(xw, lambda, p, &r);
    for (1..p + 1) |i| {
        const s = sigma * @as(f64, @floatFromInt(i));
        r[i] *= @exp(-0.5 * s * s);
    }
    var out = Analysis{ .r = r };
    r[0] *= 1.0 + NOISE_CORRECTION;
    out.power = r[0] / window_power;
    if (out.power < SILENCE) return out;
    const e = levinson(&r, p, &out.k);
    out.g = @floatCast(@sqrt(@max(e, 0.0) / window_power));
    out.silent = false;
    return out;
}

/// Levinson-Durbin in double precision: the reflection coefficients, and the
/// power left.
fn levinson(r: *const [ORDER + 1]f64, p: usize, k: []f32) f64 {
    var a: [ORDER + 1]f64 = .{0.0} ** (ORDER + 1);
    var tmp: [ORDER + 1]f64 = undefined;
    a[0] = 1.0;
    var e = r[0];
    for (1..p + 1) |m| {
        if (e <= 0.0) break;
        var sum = r[m];
        for (1..m) |i| sum += a[i] * r[m - i];
        const km = -sum / e;
        if (km >= 1.0 or km <= -1.0) break;
        k[m - 1] = @floatCast(km);
        for (1..m) |i| tmp[i] = a[i] + km * a[m - i];
        for (1..m) |i| a[i] = tmp[i];
        a[m] = km;
        e *= 1.0 - km * km;
    }
    return e;
}

/// The warped FIR lattice A(D(z)) (whitening), coefficients ramped.
fn lattice_fir(x: []const f32, y: []f32, k0: []const f32, k1: []const f32, lambda: f32, state: []f32) void {
    const p = k0.len;
    const n_f: f32 = @floatFromInt(x.len);
    for (x, y, 0..) |xn, *yn, n| {
        const t = @as(f32, @floatFromInt(n + 1)) / n_f;
        var f = xn;
        var b = xn;
        for (0..p) |m| {
            const kk = k0[m] + t * (k1[m] - k0[m]);
            const u = state[m] - lambda * b;
            const fnew = f + kk * u;
            const bnew = kk * f + u;
            state[m] = b + lambda * u;
            f = fnew;
            b = bnew;
        }
        yn.* = f;
    }
}

/// The warped all-pole lattice g / A(D(z)), its loop without delay solved
/// exactly: every value in it is affine in y[n].
fn lattice_iir(e: []const f32, y: []f32, k0: []const f32, k1: []const f32, g0: f32, g1: f32, lambda: f32, state: []f32) void {
    const p = k0.len;
    var ab: [ORDER]f32 = undefined;
    var bb: [ORDER]f32 = undefined;
    var au: [ORDER]f32 = undefined;
    var bu: [ORDER]f32 = undefined;
    const n_f: f32 = @floatFromInt(e.len);
    for (e, y, 0..) |en, *yn, n| {
        const t = @as(f32, @floatFromInt(n + 1)) / n_f;
        const g = g0 + t * (g1 - g0);
        var af: f32 = 1.0;
        var bf: f32 = 0.0;
        var abm: f32 = 1.0;
        var bbm: f32 = 0.0;
        for (0..p) |m| {
            const kk = k0[m] + t * (k1[m] - k0[m]);
            ab[m] = abm;
            bb[m] = bbm;
            const aum = -lambda * abm;
            const bum = state[m] - lambda * bbm;
            au[m] = aum;
            bu[m] = bum;
            const afn = af + kk * aum;
            const bfn = bf + kk * bum;
            abm = kk * af + aum;
            bbm = kk * bf + bum;
            af = afn;
            bf = bfn;
        }
        const yv = (g * en - bf) / af;
        for (0..p) |m| state[m] = (ab[m] * yv + bb[m]) + lambda * (au[m] * yv + bu[m]);
        yn.* = yv;
    }
}

/// Both channels through `lattice_fir` at once, as the two lanes of one
/// vector: the same coefficients, the same operations in the same order, so
/// the same numbers; one chain from stage to stage instead of two after
/// each other (the lattices were most of the work per sample).
fn lattice_fir2(xl: []const f32, xr: []const f32, yl: []f32, yr: []f32, k0: []const f32, k1: []const f32, lambda: f32, state: *[2][CAR_ORDER]f32) void {
    const V = @Vector(2, f32);
    const p = k0.len;
    var st: [CAR_ORDER]V = undefined;
    for (0..p) |m| st[m] = .{ state[0][m], state[1][m] };
    const lam: V = @splat(lambda);
    const n_f: f32 = @floatFromInt(xl.len);
    for (0..xl.len) |n| {
        const t = @as(f32, @floatFromInt(n + 1)) / n_f;
        var f: V = .{ xl[n], xr[n] };
        var b = f;
        for (0..p) |m| {
            const kk: V = @splat(k0[m] + t * (k1[m] - k0[m]));
            const u = st[m] - lam * b;
            const fnew = f + kk * u;
            const bnew = kk * f + u;
            st[m] = b + lam * u;
            f = fnew;
            b = bnew;
        }
        yl[n] = f[0];
        yr[n] = f[1];
    }
    for (0..p) |m| {
        state[0][m] = st[m][0];
        state[1][m] = st[m][1];
    }
}

/// N sounds through `lattice_iir` at once, as the lanes of one vector (see
/// `lattice_fir2`): each lane the numbers it has alone.
fn lattice_iir_lanes(comptime N: usize, e: [N][]const f32, y: [N][]f32, k0: []const f32, k1: []const f32, g0: f32, g1: f32, lambda: f32, state: [N]*[ORDER]f32) void {
    const V = @Vector(N, f32);
    const p = k0.len;
    var st: [ORDER]V = undefined;
    for (0..p) |m| {
        inline for (0..N) |c| st[m][c] = state[c][m];
    }
    var ab: [ORDER]V = undefined;
    var bb: [ORDER]V = undefined;
    var au: [ORDER]V = undefined;
    var bu: [ORDER]V = undefined;
    const lam: V = @splat(lambda);
    const n_f: f32 = @floatFromInt(e[0].len);
    for (0..e[0].len) |n| {
        const t = @as(f32, @floatFromInt(n + 1)) / n_f;
        const g: V = @splat(g0 + t * (g1 - g0));
        var af: V = @splat(1.0);
        var bf: V = @splat(0.0);
        var abm: V = @splat(1.0);
        var bbm: V = @splat(0.0);
        for (0..p) |m| {
            const kk: V = @splat(k0[m] + t * (k1[m] - k0[m]));
            ab[m] = abm;
            bb[m] = bbm;
            const aum = -lam * abm;
            const bum = st[m] - lam * bbm;
            au[m] = aum;
            bu[m] = bum;
            const afn = af + kk * aum;
            const bfn = bf + kk * bum;
            abm = kk * af + aum;
            bbm = kk * bf + bum;
            af = afn;
            bf = bfn;
        }
        var ev: V = undefined;
        inline for (0..N) |c| ev[c] = e[c][n];
        const yv = (g * ev - bf) / af;
        for (0..p) |m| st[m] = (ab[m] * yv + bb[m]) + lam * (au[m] * yv + bu[m]);
        inline for (0..N) |c| y[c][n] = yv[c];
    }
    for (0..p) |m| {
        inline for (0..N) |c| state[c][m] = st[m][c];
    }
}

/// Both channels through `lattice_iir` at once, as `lattice_fir2`.
fn lattice_iir2(el: []const f32, er: []const f32, yl: []f32, yr: []f32, k0: []const f32, k1: []const f32, g0: f32, g1: f32, lambda: f32, state: *[2][ORDER]f32) void {
    lattice_iir_lanes(2, .{ el, er }, .{ yl, yr }, k0, k1, g0, g1, lambda, .{ &state[0], &state[1] });
}

/// A lattice with coefficients that stand, STEP samples at a time.
///
/// Sample by sample a lattice is one chain through all its stages and, the
/// synthesis, into the next sample (a note's hop waited 50 us for it). With
/// coefficients that stand it is a linear system with P states, and what it
/// does in STEP samples is a matrix: from the states and the STEP inputs to
/// the STEP outputs and the states after them. The lattice itself gives the
/// matrix, run once for STEP samples from each state alone and from an
/// impulse. Then STEP samples are P + STEP products with a column, none of
/// which waits for another.
fn Standing(comptime P: usize, comptime step_len: usize) type {
    return struct {
        const This = @This();
        const STEP = step_len;
        /// The outputs, then the states, filled up to whole vectors.
        const ROWS = std.mem.alignForward(usize, STEP + P, 8);
        /// A lane a run: one from each state, and one from an impulse.
        const LANES = std.mem.alignForward(usize, P + 1, 8);
        const IMPULSE = P;
        const Column = @Vector(ROWS, f32);
        /// Eight runs at a time: all in one vector do not fit the registers.
        const W = @Vector(8, f32);
        const States = [ROWS - STEP]f32;

        from_state: [P]Column,
        from_input: [STEP]Column,

        /// `lattice.next(x, &states)` is the lattice's one sample, lane by lane.
        fn of(lattice: anytype) This {
            // Row by row as the lattice gives them, turned into columns once.
            var rows: [ROWS][LANES]f32 align(32) = undefined;
            for (rows[STEP + P ..]) |*row| row.* = @splat(0.0);
            // What the impulse gives at each sample, and the states after it.
            var hit: [STEP]f32 = undefined;
            var after: [STEP][ROWS - STEP]f32 = @splat(@splat(0.0));
            inline for (0..LANES / 8) |part| {
                const impulse = part == IMPULSE / 8;
                var st: [P]W = undefined;
                for (&st, 0..) |*x, m| {
                    var one = [_]f32{0.0} ** 8;
                    if (m / 8 == part) one[m % 8] = 1.0;
                    x.* = one;
                }
                for (0..STEP) |n| {
                    var in = [_]f32{0.0} ** 8;
                    if (impulse and n == 0) in[IMPULSE % 8] = 1.0;
                    const y = lattice.next(@as(W, in), &st);
                    rows[n][8 * part ..][0..8].* = y;
                    if (impulse) {
                        hit[n] = y[IMPULSE % 8];
                        for (st, after[n][0..P]) |x, *a| a.* = x[IMPULSE % 8];
                    }
                }
                for (st, rows[STEP..][0..P]) |x, *row| row[8 * part ..][0..8].* = x;
            }
            var out: This = undefined;
            for (&out.from_state, 0..) |*c, lane| {
                var column: [ROWS]f32 = undefined;
                for (&column, &rows) |*v, *row| v.* = row[lane];
                c.* = column;
            }
            // An input `i` samples into the step gives now what one at its
            // start gave `i` samples ago, and leaves the states that one had
            // left `i` samples before the end.
            for (&out.from_input, 0..) |*c, i| {
                var column = [_]f32{0.0} ** ROWS;
                for (column[i..STEP], hit[0 .. STEP - i]) |*v, h| v.* = h;
                column[STEP..].* = after[STEP - 1 - i];
                c.* = column;
            }
            return out;
        }

        /// Three sums side by side: in one, each of the P + STEP columns waits
        /// for the one before it, and the lattice took twice as long. The
        /// inputs first, they wait for nothing.
        inline fn step(self: *const This, x: *const [STEP]f32, states: *States) @Vector(STEP, f32) {
            var sums = [_]Column{@splat(0.0)} ** 3;
            inline for (0..STEP) |i| sums[i % 3] = @mulAdd(Column, self.from_input[i], @splat(x[i]), sums[i % 3]);
            inline for (0..P) |m| sums[m % 3] = @mulAdd(Column, self.from_state[m], @splat(states[m]), sums[m % 3]);
            const all: [ROWS]f32 = sums[0] + sums[1] + sums[2];
            states.* = all[STEP..].*;
            return all[0..STEP].*;
        }
    };
}

/// The synthesis (`lattice_iir_lanes`) with coefficients that stand.
const Synthesis = struct {
    /// 12 outputs and 20 states fill four vectors with nothing over: a sample
    /// costs a quarter less than in steps of 8.
    const S = Standing(ORDER, 12);
    k: *const [ORDER]f32,
    /// What of each stage hangs on the coefficients alone: the line's slope
    /// through the loop without a delay.
    slope: [ORDER]f32,
    inv: f32,
    g: f32,
    lambda: f32,

    fn with(k: *const [ORDER]f32, g: f32, lambda: f32) S {
        var slope: [ORDER]f32 = undefined;
        var af: f32 = 1.0;
        var abm: f32 = 1.0;
        for (k, &slope) |kk, *c| {
            const aum = -lambda * abm;
            c.* = abm + lambda * aum;
            const afn = af + kk * aum;
            abm = kk * af + aum;
            af = afn;
        }
        return S.of(Synthesis{ .k = k, .slope = slope, .inv = 1.0 / af, .g = g, .lambda = lambda });
    }

    fn next(self: Synthesis, x: S.W, st: *[ORDER]S.W) S.W {
        const lam: S.W = @splat(self.lambda);
        var bf: S.W = @splat(0.0);
        var bbm: S.W = @splat(0.0);
        var rest: [ORDER]S.W = undefined;
        for (0..ORDER) |m| {
            const kk: S.W = @splat(self.k[m]);
            const bum = @mulAdd(S.W, -lam, bbm, st[m]);
            rest[m] = @mulAdd(S.W, lam, bum, bbm);
            const bfn = @mulAdd(S.W, kk, bum, bf);
            bbm = @mulAdd(S.W, kk, bf, bum);
            bf = bfn;
        }
        const y = (@as(S.W, @splat(self.g)) * x - bf) * @as(S.W, @splat(self.inv));
        for (st, self.slope, rest) |*s, c, r| s.* = @mulAdd(S.W, @splat(c), y, r);
        return y;
    }
};

/// The whitening (`lattice_fir2`) with coefficients that stand.
const Whitening = struct {
    const S = Standing(CAR_ORDER, 8);
    k: *const [CAR_ORDER]f32,
    lambda: f32,

    fn with(k: *const [CAR_ORDER]f32, lambda: f32) S {
        return S.of(Whitening{ .k = k, .lambda = lambda });
    }

    fn next(self: Whitening, x: S.W, st: *[CAR_ORDER]S.W) S.W {
        const lam: S.W = @splat(self.lambda);
        var f = x;
        var b = x;
        for (st, self.k) |*s, k| {
            const kk: S.W = @splat(k);
            const u = s.* - lam * b;
            const fnew = f + kk * u;
            const bnew = kk * f + u;
            s.* = b + lam * u;
            f = fnew;
            b = bnew;
        }
        return f;
    }
};

/// The match of a note's first 21 ms, sample by sample: the gain that brings
/// what has come out since the onset to the modulator's power times the
/// carrier's. Twice over: while a resonance rings up, its power grows with the
/// square of the time, and a gain from the sum so far leaves it three times
/// (4.8 dB) over at each instant. The same again over what the first gain
/// leaves, which is level by then, takes that away. A modulator of one partial
/// under a saw came 4 to 6 dB over between 10 and 20 ms with the first alone.
/// Both sums of the second forget over FORGET: the first gain's error while
/// the resonance rang up stayed in them, and held the note 2 dB under for as
/// long as they ran.
/// The power asked for is the voice's mean times the carrier's, as a held
/// note's is (`held_match`). In the note's first milliseconds it is the
/// least of that and of the two sample by sample: over a part of a period
/// either can be 3 to 7 dB too much, the first where both stand at their
/// crest, the second where a saw begins halfway up. Sample by sample alone
/// tells of the phase between the two: a sine a quarter turn from the voice
/// on its own pitch came 3 dB under.
/// Where the voice stood still before the note, its mean is that of a frame
/// then (`level`): a voice at 110 Hz has one period in the note's first
/// 10 ms, and 5 ms around its crest are 2.2 dB over its mean. The voice since
/// the onset takes over by the end of the note's first frame.
/// Nothing is made up for in the first 10 ms: what the note is short of
/// while its synthesis rings up stays missing there. Asked back at once, it
/// brought a note in 2 dB over the held one. And each side against its own demand, one gain for
/// both, the lower: a note begins on another place of its wave on each side,
/// and matched by their mean the side that begins at the crest came up to
/// 1.5 dB over. A side without a carrier has no say. From 10 ms on the mean
/// of both takes over: the lower alone left a C2 under a sine of its own
/// pitch 3 to 4 dB short all through the handover.
const OnsetMatch = struct {
    const Sides = @Vector(2, f64);
    level: f64 = 0.0,
    product: Sides = @splat(0.0),
    mod: f64 = 0.0,
    exc: Sides = @splat(0.0),
    len: f64 = 0.0,
    out: Sides = @splat(0.0),
    want: Sides = @splat(0.0),
    wanted: Sides = @splat(0.0),
    again: Sides = @splat(0.0),
    /// The excitation comes in pulses: what one is short of before it is its own.
    pulses: bool = false,
    /// A sample in ms, and what is left of a sum after one.
    ms: f64,
    keep: f64,

    const FORGET: f64 = 0.015;
    /// Samples summed at a time over a stretch that has sounded.
    const SUM = 4;
    comptime {
        // From a hop's end back in whole sums none wraps in the ring
        // (`shadow_match`).
        std.debug.assert(BLOCK % SUM == 0 and FRAME_MAX % SUM == 0);
    }
    /// 0.2 dB: a noise's match goes up as often as down, and held to the
    /// powers alone it stood under its mean.
    const SHORT: Sides = @splat(1.05);
    const UP: f64 = std.math.pow(f64, 10.0, AGC_MAX_DB / 10.0);
    const DOWN: f64 = std.math.pow(f64, 10.0, -AGC_DOWN_DB / 10.0);

    /// This sample's powers: modulator, and of each side the excitation and
    /// what came out for it. Null while there is nothing to match.
    inline fn gain(self: *OnsetMatch, mod: f64, exc: Sides, out: Sides) ?f32 {
        return self.gain_of(1, mod, exc, out, @as(Sides, @splat(mod)) * exc);
    }

    /// The same for the powers of N samples summed, `product` the sum of
    /// modulator times excitation. For a match worked out over a stretch
    /// that has sounded: its sums only, a gain for every sample of it would
    /// be thrown away.
    inline fn gain_of(self: *OnsetMatch, comptime N: usize, mod: f64, exc: Sides, out: Sides, product: Sides) ?f32 {
        const quiet: Sides = @splat(1e-12 * @as(f64, BLOCK));
        const keep: Sides = @splat(switch (N) {
            1 => self.keep,
            SUM => (self.keep * self.keep) * (self.keep * self.keep),
            else => comptime unreachable,
        });
        self.product += product;
        self.mod += mod;
        self.exc += exc;
        self.len += N;
        self.out += out;
        const at = self.len * self.ms;
        const mean = self.mod / self.len;
        var voice = mean;
        var least = mean;
        if (self.level > 0.0) {
            least = @min(least, self.level);
            voice = self.level + (mean - self.level) * std.math.clamp((at - 10.0) / 11.0, 0.0, 1.0);
        }
        var want = @min(self.product, @as(Sides, @splat(least)) * self.exc);
        want += (@as(Sides, @splat(voice)) * self.exc - want) * @as(Sides, @splat(@min(at / 10.0, 1.0)));
        want = @min(want, self.want + @as(Sides, @splat(@max(voice, self.level))) * exc);
        self.wanted = @max(self.wanted * keep + want - self.want, @as(Sides, @splat(0.0)));
        self.want = want;
        const heard = [2]bool{ want[0] > quiet[0] and self.out[0] > quiet[0], want[1] > quiet[1] and self.out[1] > quiet[1] };
        if (!heard[0] and !heard[1]) {
            self.again = self.again * keep + out;
            return null;
        }
        const both = std.math.clamp((at - 10.0) / 11.0, 0.0, 1.0);
        const first = std.math.clamp(ratio(want, self.out, heard, both), DOWN, UP);
        self.again = self.again * keep + @as(Sides, @splat(first)) * out;
        const matched = std.math.clamp(first * ratio(self.wanted, self.again, heard, both), DOWN, UP);
        if (at < 10.0 and !self.pulses) self.wanted = @min(self.wanted, SHORT * self.again);
        return @floatCast(@sqrt(matched));
    }

    /// The lower of the two sides' ratios, and with `both` going to 1 that
    /// of their sums.
    inline fn ratio(want: Sides, out: Sides, heard: [2]bool, both: f64) f64 {
        const mean = if (both > 0.0) (want[0] + want[1]) / (out[0] + out[1]) else 0.0;
        if (both == 1.0) return mean;
        const sides = @select(f64, @as(@Vector(2, bool), heard), want / out, @as(Sides, @splat(std.math.inf(f64))));
        const lower = @min(sides[0], sides[1]);
        return lower + (mean - lower) * both;
    }
};

/// The share of a sound's power that whitening with these coefficients leaves.
fn left_by(k: *const [CAR_ORDER]f32) f64 {
    var left: f64 = 1.0;
    for (k) |v| left *= 1.0 - @as(f64, v) * v;
    return left;
}

/// A sample's power on each side.
inline fn squares(l: f32, right: f32) OnsetMatch.Sides {
    const x = OnsetMatch.Sides{ l, right };
    return x * x;
}

/// The power of what `lattice_iir2` gives from rest with coefficients that
/// stand, each side's, sample by sample.
fn lattice_powers(lattice: *const Synthesis.S, el: []const f32, er: []const f32, powers: *const [2][]f32) void {
    const S = Synthesis.S;
    var states = [_]S.States{.{0.0} ** (S.ROWS - S.STEP)} ** 2;
    // Silence before the first sample changes nothing: whole steps.
    const lead = (S.STEP - el.len % S.STEP) % S.STEP;
    inline for (.{ el, er }, 0..) |e, ch| {
        if (lead > 0) {
            var x = [_]f32{0.0} ** S.STEP;
            @memcpy(x[lead..], e[0 .. S.STEP - lead]);
            const y: [S.STEP]f32 = lattice.step(&x, &states[ch]);
            for (powers[ch][0 .. S.STEP - lead], y[lead..]) |*p, v| p.* = v * v;
        }
        var at = (S.STEP - lead) % S.STEP;
        while (at < e.len) : (at += S.STEP) {
            const y: [S.STEP]f32 = lattice.step(e[at..][0..S.STEP], &states[ch]);
            for (powers[ch][at..][0..S.STEP], y) |*p, v| p.* = v * v;
        }
    }
}

/// A note's last period under this share of all its whitened power: its onset
/// outweighs it, and is not measured with it.
const ONSET_SHARE = 0.1;

/// The power out of the synthesis for an excitation that repeats, once it
/// rings as it will: `e` goes round from `from`, for `ring` steps and then
/// for `steps` more, measured for the length of `e` and not a sample longer:
/// a saw's pulse in what the last step has over counted twice (a period of
/// a C2 came 1.5 dB under, 0.6 without). `states` is what rings before and after.
fn lattice_power_held(lattice: *const Synthesis.S, e: []const f32, from: usize, ring: usize, steps: usize, states: *Synthesis.S.States) f64 {
    const S = Synthesis.S;
    var at = from;
    var sum: f64 = 0.0;
    std.debug.assert(steps * S.STEP >= e.len and (steps - 1) * S.STEP < e.len);
    for (0..ring + steps) |step| {
        var x: [S.STEP]f32 = undefined;
        if (at + S.STEP <= e.len) {
            x = e[at..][0..S.STEP].*;
            at = if (at + S.STEP == e.len) 0 else at + S.STEP;
        } else for (&x) |*v| {
            v.* = e[at];
            at = if (at + 1 == e.len) 0 else at + 1;
        }
        const y = lattice.step(&x, states);
        if (step + 1 == ring + steps) {
            const last: [S.STEP]f32 = y * y;
            for (last[0 .. e.len - (steps - 1) * S.STEP]) |v| sum += v;
        } else if (step >= ring) sum += @reduce(.Add, y * y);
    }
    return sum;
}

pub const Settings = struct {
    formant: f32 = 0.0,
    sibilance: f32 = 0.5,
    /// How far the carrier is whitened (0: as it is, 1: flat).
    flatten: f32 = 1.0,
};

pub const ClearVocoder = struct {
    const Self = @This();

    rate: f32 = 44100.0,
    lambda: f32 = 0.5,
    lambda_s: f32 = 0.5,
    frame: usize = 1024,
    window: [FRAME_MAX]f32 = undefined,
    window_power: f64 = 1.0,
    pre_c: f32 = 0.0,
    settings: Settings = .{},

    // The modulator's and the carrier's history, pre-filtered for the warp.
    mod_hist: [FRAME_MAX]f32 = .{0.0} ** FRAME_MAX,
    car_hist: [FRAME_MAX]f32 = .{0.0} ** FRAME_MAX,
    /// The carrier as it came, each channel (the whitening's first
    /// coefficients are put to it to know the power they will give).
    raw_hist: [2][FRAME_MAX]f32 = [_][FRAME_MAX]f32{.{0.0} ** FRAME_MAX} ** 2,
    hist_at: usize = 0,
    mod_pre: f32 = 0.0,
    car_pre: f32 = 0.0,
    work: [FRAME_MAX]f32 = undefined,
    scratch: [FRAME_MAX]f32 = undefined,

    // The pitch: low-passed at 1 kHz, every DEC-th sample.
    pitch_lp: [2][2]f32 = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } },
    pitch_b: [2][3]f32 = undefined,
    pitch_a: [2][2]f32 = undefined,
    pitch_hist: [PITCH_MAX]f32 = .{0.0} ** PITCH_MAX,
    /// The carrier's pitch path (both channels' mean), the same low-pass
    /// and the same samples kept.
    car_pitch_lp: [2][2]f32 = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } },
    car_pitch_hist: [PITCH_MAX]f32 = .{0.0} ** PITCH_MAX,
    /// The carrier's period in samples (0: none found), for the gain.
    car_period: f64 = 0.0,
    /// How much a period of it is like the one before, 1 where it repeats.
    car_repeats: f64 = 0.0,
    /// The period of a note that fills its frame and repeats, kept through its
    /// release, where none can be read; 0 without one. A new note in the
    /// release is told against it. A chord does not repeat within the
    /// history (0.3 to 0.6 at 96 kHz, one note 0.8 and more with a vibrato of
    /// a semitone), and its beats are not taken for one.
    note_period: f64 = 0.0,
    /// Whether every note of the layer is let go (`keys`).
    let_go: bool = false,
    /// The power a hop's carrier has to go over to be a new note, summed from
    /// the hop's start: worked out at the end of the last one.
    strike_over: f64 = std.math.inf(f64),
    /// Hops for which a louder one may be a new note: its keys tell.
    awaited: u32 = 0,
    /// Whether the last one had a period when its key came.
    after_period: bool = false,
    /// What it was where the carrier began to rise, for as many hops yet, and
    /// what the whitening left of the note until then.
    rise_over: f64 = std.math.inf(f64),
    rise_hops: u32 = 0,
    rise_left: f64 = 0.0,
    /// The period the note has had, over its release and the silence after.
    last_period: f64 = 0.0,
    /// What still rings of the note before the last strike, at its level, and
    /// for how many samples more.
    ring_state: [2][ORDER]f32 = [_][ORDER]f32{.{0.0} ** ORDER} ** 2,
    ring_left: usize = 0,
    /// What still goes into it: the gain of each side, and for how long it did.
    ring_feed: [2]f32 = .{ 0.0, 0.0 },
    ring_fed: usize = 0,
    /// A struck note goes through the last one's whitening until it has its
    /// own (`early`): these coefficients, at `bare_gain`, and what that made
    /// of the carrier. The very first one goes through as it is.
    early: bool = false,
    early_k: [CAR_ORDER]f32 = @splat(0.0),
    /// The new note's power so far, and that of its second difference.
    early_sides: [2]f64 = @splat(0.0),
    early_rough: f64 = 0.0,
    /// What sounds on of the last note where the next begins: the power
    /// whitening would leave of it, and what is left of that a sample later.
    rest_power: f64 = 0.0,
    rest_keep: f64 = 0.0,
    early_fir: [2][CAR_ORDER]f32 = [_][CAR_ORDER]f32{.{0.0} ** CAR_ORDER} ** 2,
    early_hist: [2][FRAME_MAX]f32 = [_][FRAME_MAX]f32{.{0.0} ** FRAME_MAX} ** 2,
    /// The voice's mean power over the frame where it stands, or 0.
    steady_level: f64 = 0.0,
    /// Whether the gain's last span was whole periods inside the sound.
    span_whole: bool = false,
    pitch_at: usize = 0,
    pitch_phase: usize = 0,
    blocks: usize = 0,
    sigma: f64 = 0.0,
    sigma_unvoiced: f64 = 0.0,

    // The coefficients: from where they were to where they go.
    km_from: [ORDER]f32 = .{0.0} ** ORDER,
    km_to: [ORDER]f32 = .{0.0} ** ORDER,
    gm_from: f32 = 0.0,
    gm_to: f32 = 0.0,
    kc_from: [CAR_ORDER]f32 = .{0.0} ** CAR_ORDER,
    kc_to: [CAR_ORDER]f32 = .{0.0} ** CAR_ORDER,

    fir_state: [2][CAR_ORDER]f32 = [_][CAR_ORDER]f32{.{0.0} ** CAR_ORDER} ** 2,
    /// The whitened carrier spread over 4 ms (utilities/dispersion.zig):
    /// whitened, a low note is a train of pulses, 28 dB over its RMS at C2.
    disp_taps: *const dispersion.Taps = &dispersion.NONE,
    disp: [2]dispersion.Line = .{ .{}, .{} },
    iir_state: [2][ORDER]f32 = [_][ORDER]f32{.{0.0} ** ORDER} ** 2,
    /// What rings in the synthesis of a held note, as `held_match` sees it.
    held_state: [2]Synthesis.S.States = undefined,
    /// Whether it is the last hop's, and how many samples past that one's
    /// end it stands.
    held_on: bool = false,
    held_past: usize = 0,
    /// Hops since `held_match` was worked out last.
    held_age: usize = 0,
    /// The match to the modulator that comes of it, at the end of the hop
    /// and of the one before; 1 where none is worked out, 0 until it is.
    model: f32 = 0.0,
    model_from: f32 = 1.0,
    /// What the output asks on top of it, as measured.
    trim: f32 = 1.0,
    /// Each channel's whitened carrier, sample by sample (along
    /// `raw_hist`).
    res_hist: [2][FRAME_MAX]f32 = [_][FRAME_MAX]f32{.{0.0} ** FRAME_MAX} ** 2,
    norm_from: [2]f32 = .{ 0.0, 0.0 },
    /// The level match: modulator and output power over the last frame.
    mod_ring: [FRAME_MAX / BLOCK]f64 = .{0.0} ** (FRAME_MAX / BLOCK),
    exc_ring: [FRAME_MAX / BLOCK]f64 = .{0.0} ** (FRAME_MAX / BLOCK),
    /// The voice's log areas, hop by hop.
    voice_past: [FRAME_MAX / BLOCK][ORDER]f32 = @splat(@splat(0.0)),
    /// The match as `held_match` last worked it out.
    held_model: f32 = 0.0,
    /// How far it goes along with the voice, and for how many hops yet.
    moving: f32 = 0.0,
    moving_left: u32 = 0,
    /// The match in use over that one, hop by hop, and before the voice moved.
    offs: [FRAME_MAX / BLOCK]f32 = @splat(0.0),
    stood_off: f32 = 0.0,
    out_ring: [FRAME_MAX / BLOCK]f64 = .{0.0} ** (FRAME_MAX / BLOCK),
    /// The modulator's power, hop by hop.
    voice_ring: [FRAME_MAX / BLOCK]f64 = .{0.0} ** (FRAME_MAX / BLOCK),
    /// And its mean over the last frame before the note, 0 where it did not
    /// stand still then (or was silent).
    voice_level: f64 = 0.0,
    agc: f32 = 1.0,
    agc_from: f32 = 1.0,
    /// The carrier's level against MOD_REF over the last frame, from where
    /// it was to where it goes over this hop.
    car_level_from: f32 = 0.0,
    car_level_to: f32 = 0.0,
    /// The carrier's power per hop over the last frame (its level, taken
    /// over the frame the whitening is: the two scale the onset alike).
    car_ring: [FRAME_MAX / BLOCK]f64 = .{0.0} ** (FRAME_MAX / BLOCK),
    norm_to: [2]f32 = .{ 0.0, 0.0 },
    /// The whitened carrier's gain to the carrier's level: norm times the
    /// carrier's level over the frame, from where it was to where it goes.
    gain_from: [2]f32 = .{ 0.0, 0.0 },
    gain_to: [2]f32 = .{ 0.0, 0.0 },
    /// The gain of the last steady frames, where it stands over silence.
    gain_hold: [2]f32 = .{ 0.0, 0.0 },
    /// Each side's gain before the first whitening. The unwhitened branch
    /// goes on with it through the handover: at one gain for both there, the
    /// quieter side of a carrier fell by 2 to 3 dB.
    bare_gain: [2]f32 = @splat(1.0 / MOD_REF),
    /// The carrier's level over the frame, its recent peak (CAR_PEAK_FALL).
    car_peak: f32 = 0.0,
    /// Hops in a row whose carrier sounded.
    sounding_hops: u32 = 0,
    /// The level match was measured over a full frame since the reset.
    agc_settled: bool = false,
    /// The carrier is a tone (a sine, a chord of them), and goes by the
    /// whitening. There is nothing in it to make flat: whitening leaves a
    /// thousandth of it, and the gain made up for that. But the bend of a
    /// note let go, or of the next one's attack, is no part of what the
    /// coefficients describe and came through whole, at that gain: up to
    /// 57 dB over the held note, and in the measurement of the gain it held the
    /// next note down by as much for a frame.
    tone: bool = false,
    /// How far the whitening is taken back (0: whole, 1: none), at the end of
    /// the hop and of the one before. It glides: at once, a saw whose filter
    /// opens under a hiss jumped by 17 dB.
    back: f32 = 0.0,
    back_from: f32 = 0.0,
    /// What the tone's coefficients are made from, while it is one: the
    /// frames in which it bends tell nothing of it.
    tone_r: [ORDER + 1]f64 = @splat(0.0),
    /// What is left of the carrier, brought to what the whole whitening
    /// leaves of it: the gain measured from it stays where it is.
    scale_from: f32 = 1.0,
    scale_to: f32 = 1.0,
    /// The step in that where the tone ended, taken out along the way back.
    scale_step: f64 = 1.0,
    /// The whole whitening beside it, which tells when it is a tone; its last
    /// hop; hops in a row in which that is one, and since a frame of them.
    whole_from: [CAR_ORDER]f32 = @splat(0.0),
    whole_to: [CAR_ORDER]f32 = @splat(0.0),
    whole_state: [2][CAR_ORDER]f32 = @splat(@splat(0.0)),
    whole_out: [2][BLOCK]f32 = @splat(@splat(0.0)),
    tone_hops: u32 = 0,
    tone_ago: u32 = 0,
    /// How little its samples foretell it (`unforetold`), over a frame; and
    /// how far the whitening goes a hop.
    unforetold: f64 = TONE,
    tone_step: f32 = 0.0,
    /// Hops whose whitening came from a full frame (since the reset).
    whitened_hops: u32 = 0,
    /// The next hop runs as the voice runs (gain where measured, whitened).
    hop_settled: bool = false,
    /// Hops in a row that counted for the level match.
    valid_hops: u32 = 0,
    /// Hops in a row whose carrier was silent (see `restart_carrier`).
    silent_hops: u32 = 0,
    sib_to: f32 = 0.0,
    /// Where in the hop of BLOCK samples the next sample falls: the analysis
    /// runs every BLOCK samples whatever the calls are (a block split at
    /// MIDI events ran it on every piece).
    hop_pos: usize = 0,
    acc_mod: f64 = 0.0,
    acc_car: f64 = 0.0,
    acc_res: [2]f64 = .{ 0.0, 0.0 },
    acc_out: f64 = 0.0,
    /// The output against what it is to be, summed from a note's first hop
    /// until it is whitened (the match before the whitening).
    onset: OnsetMatch = .{ .ms = 0.0, .keep = 0.0 },
    /// The modulator as it came, for the unwhitened branch's match over the
    /// note so far (shadow_match).
    mod_raw: [FRAME_MAX]f32 = .{0.0} ** FRAME_MAX,
    /// Samples since the carrier's onset, up to FRAME_MAX.
    since: usize = 0,
    /// How far back the carrier's history holds anything but zeros: samples
    /// since its first after it was emptied, up to FRAME_MAX. A note's first
    /// whitening and its period read no more than that.
    heard: usize = 0,
    /// The handover (FADE_PERIODS): the unwhitened branch's own synthesis
    /// and match go on beside the whitened one, the output goes from the
    /// one to the other. `fade_len` 0: no handover.
    u_iir: [2][ORDER]f32 = [_][ORDER]f32{.{0.0} ** ORDER} ** 2,
    u_agc: f32 = 1.0,
    fade_at: f64 = 0.0,
    fade_len: f64 = 0.0,
    /// The two branches' powers over the handover so far, and their cross
    /// power (see hand_over).
    fade_powers: [3]f64 = .{ 0.0, 0.0, 0.0 },
    /// The excitation as it went into the synthesis, over the hop.
    acc_exc: f64 = 0.0,
    agc_follow: f32 = 0.0,

    sib_on: bool = false,
    sib_level: f32 = 0.0,
    sib_from: f32 = 0.0,
    sib_attack: f32 = 0.0,
    sib_release: f32 = 0.0,
    noise_seed: u32 = NOISE_START,

    pub fn init(rate: f32, taps: *const dispersion.Taps) Self {
        var self = Self{};
        self.init_in(rate, taps);
        return self;
    }

    /// Set up in place (the struct is 80 kB: not to be built on the audio
    /// thread's stack). `taps`: dispersion.for_rate(rate).
    pub fn init_in(self: *Self, rate: f32, taps: *const dispersion.Taps) void {
        self.* = .{ .rate = rate, .disp_taps = taps };
        self.lambda = lambda_for(rate);
        self.frame = @min(FRAME_MAX, @as(usize, @intFromFloat(@round(1024.0 * rate / 44100.0))));
        var wp: f64 = 0.0;
        for (0..self.frame) |n| {
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(self.frame)));
            self.window[n] = @floatCast(w);
            wp += w * w;
        }
        self.window_power = wp;
        self.pre_c = @sqrt(1.0 - self.lambda * self.lambda);
        self.sigma_unvoiced = 2.0 * std.math.pi * 200.0 / @as(f64, rate);
        self.sigma = self.sigma_unvoiced;
        // The pitch's low-pass: Butterworth 4th order at 1 kHz.
        const w = @tan(std.math.pi * 1000.0 / @as(f64, rate));
        for ([_]f64{ 0.5411961, 1.3065630 }, 0..) |q, s| {
            const norm = 1.0 / (1.0 + w / q + w * w);
            self.pitch_b[s] = .{ @floatCast(w * w * norm), @floatCast(2.0 * w * w * norm), @floatCast(w * w * norm) };
            self.pitch_a[s] = .{ @floatCast(2.0 * (w * w - 1.0) * norm), @floatCast((1.0 - w / q + w * w) * norm) };
        }
        const block_s = @as(f32, BLOCK) / rate;
        self.sib_attack = 1.0 - @exp(-block_s / 0.003);
        self.sib_release = 1.0 - @exp(-block_s / 0.015);
        self.agc_follow = 1.0 - @exp(-block_s / 0.030);
        self.configure(.{});
        self.onset = self.no_onset();
    }

    /// What `reset` leaves as it is: what `init_in` worked out for the rate,
    /// the settings, and what is written before it is read.
    const KEPT = [_][]const u8{
        "rate",        "lambda",     "lambda_s", "frame", "window",    "window_power", "pre_c", "settings",       "work",
        "scratch",     "pitch_b",    "pitch_a",  "disp",  "disp_taps", "held_state",   "sigma", "sigma_unvoiced", "sib_attack",
        "sib_release", "agc_follow",
    };

    fn kept(comptime name: []const u8) bool {
        @setEvalBranchQuota(20_000);
        for (KEPT) |k| if (std.mem.eql(u8, k, name)) return true;
        return false;
    }

    /// Back to rest, as `init_in` left it: every field but those. One by one,
    /// the rest of the last note was left out, and the next one waited for it.
    pub fn reset(self: *Self) void {
        inline for (@typeInfo(Self).@"struct".fields) |field| {
            if (comptime !kept(field.name)) @field(self, field.name) = comptime field.defaultValue().?;
        }
        for (&self.disp) |*line| line.reset();
        self.sigma = self.sigma_unvoiced;
        self.onset = self.no_onset();
    }

    pub fn configure(self: *Self, settings: Settings) void {
        self.settings = settings;
        self.lambda_s = lambda_for_shift(self.lambda, settings.formant);
    }

    inline fn gauss(self: *Self) f32 {
        // Two uniforms summed (triangular), scaled to unit variance: noise
        // for the hiss, cheap and bounded.
        var x = self.noise_seed;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.noise_seed = x;
        const a = @as(f32, @floatFromInt(x & 0xffff)) * (1.0 / 65536.0);
        const b = @as(f32, @floatFromInt(x >> 16)) * (1.0 / 65536.0);
        return (a + b - 1.0) * 2.4494897;
    }

    fn pitch(self: *Self) void {
        const nd = self.frame / DEC;
        // The frame of the decimated modulator, in order.
        var xd: [PITCH_MAX]f32 = undefined;
        for (0..nd) |i| xd[i] = self.pitch_hist[(self.pitch_at + PITCH_MAX - nd + i) % PITCH_MAX];
        const fs_d = self.rate / @as(f32, DEC);
        const lo: usize = @max(2, @as(usize, @intFromFloat(fs_d / 1000.0)));
        const hi: usize = @min(nd - 8, @as(usize, @intFromFloat(@ceil(fs_d / 60.0))));
        var cs: [PITCH_MAX + 1]f64 = undefined;
        cs[0] = 0.0;
        for (0..nd) |n| cs[n + 1] = cs[n] + @as(f64, xd[n]) * xd[n];
        var nacf: [PITCH_MAX]f64 = .{0.0} ** PITCH_MAX;
        for (lo..hi + 1) |tau| {
            const acc = lag_product(xd[0..nd], tau, 0);
            nacf[tau] = acc / @sqrt((cs[nd] - cs[tau]) * cs[nd - tau] + 1e-30);
        }
        var top: f64 = 0.0;
        for (lo + 1..hi) |t| {
            if (nacf[t] > nacf[t - 1] and nacf[t] >= nacf[t + 1]) top = @max(top, nacf[t]);
        }
        if (top < 0.5) {
            self.sigma = self.sigma_unvoiced;
            return;
        }
        for (lo + 1..hi) |t| {
            if (!(nacf[t] > nacf[t - 1] and nacf[t] >= nacf[t + 1] and nacf[t] >= 0.9 * top)) continue;
            const den = nacf[t - 1] - 2.0 * nacf[t] + nacf[t + 1];
            const d = if (den != 0.0) 0.5 * (nacf[t - 1] - nacf[t + 1]) / den else 0.0;
            const f0 = @as(f64, fs_d) / (@as(f64, @floatFromInt(t)) + d);
            const w1 = 2.0 * std.math.pi * f0 / @as(f64, self.rate);
            self.sigma = 0.2 * (theta(2.0 * w1, self.lambda) - theta(w1, self.lambda));
            return;
        }
    }

    /// Any number of samples (a block of BLOCK or a piece of one): `left`,
    /// `right` the carrier, become the vocoded sound; `modulator` mono. The
    /// analysis runs at the end of every hop of BLOCK samples; between two
    /// every value goes on a straight line over the hop.
    pub fn process(self: *Self, left: []f32, right: []f32, modulator: []const f32) void {
        const n = left.len;
        var at: usize = 0;
        while (at < n) {
            const most = @min(n - at, BLOCK - self.hop_pos);
            const before = self.until_strike(left[at..][0..most], right[at..][0..most]);
            const len = before orelse most;
            if (len > 0) self.segment(left[at..][0..len], right[at..][0..len], modulator[at..][0..len]);
            self.hop_pos += len;
            at += len;
            if (self.hop_pos == BLOCK) {
                self.end_hop();
                self.hop_pos = 0;
            }
            if (before != null) self.strike();
        }
    }

    /// What the keys of the layer say of the samples that come: a note starts
    /// with them while every other is let go, one that has is in its attack,
    /// one is held. By the level alone a chord that beats and a tremolo were
    /// one note after another.
    pub fn keys(self: *Self, starts: bool, rises: bool, held: bool) void {
        if (starts) self.after_period = self.note_period > 0.0;
        if (starts or (rises and self.awaited > 0)) self.awaited = @intFromFloat(@ceil(AWAITED_S * self.rate / BLOCK));
        self.let_go = !(starts or rises or held);
    }

    /// How many samples of these are before a new note, null without one: the
    /// first sample with which the hop's power goes over `strike_over`.
    fn until_strike(self: *const Self, left: []const f32, right: []const f32) ?usize {
        if (self.awaited == 0 or self.strike_over == std.math.inf(f64)) return null;
        var sum = self.acc_car;
        for (left, right, 0..) |l, r, i| {
            sum += 0.5 * (@as(f64, l) * l + @as(f64, r) * r);
            if (sum > self.strike_over) return i;
        }
        return null;
    }

    /// A new note begins while the last one is let go, or right after it: it
    /// begins as the first one does, matched sample by sample and handed over
    /// to its own whitening. Taken for more of the same, it had the gain of
    /// the last note for 21 ms and came down or up from there by 1 dB a hop:
    /// C2 after C5 stood 18 dB over, a dark note after a bright one 35 dB
    /// under for 100 ms. Under a hiss it keeps the last one's whitening until
    /// it has its own: a saw has little where the hiss is and came in 10 to
    /// 24 dB short. What the last one left in the synthesis
    /// rings on beside it, at the level it had.
    fn strike(self: *Self) void {
        self.awaited = 0;
        const t = @as(f32, @floatFromInt(self.hop_pos)) / @as(f32, @floatFromInt(BLOCK));
        var old: f32 = 0.0;
        var now = self.agc_from + t * (self.agc - self.agc_from);
        if (self.fade_len > 0.0) {
            const turn = 0.5 * std.math.pi * @min(1.0, self.fade_at / self.fade_len);
            old = @as(f32, @floatCast(@cos(turn))) * self.u_agc;
            now *= @floatCast(@sin(turn));
        }
        for (&self.ring_state, &self.iir_state, &self.u_iir) |*ring, *side, *u| for (ring, side, u) |*z, *v, w| {
            z.* = now * v.* + old * w;
            v.* = 0.0;
        };
        // A tone's end is no cut: under a hiss that is a click 30 dB and more
        // over it. What comes goes on into it for a millisecond, less and less.
        self.ring_feed = if (self.back >= 1.0 and self.back_from >= 1.0) .{ now * self.scale_to * self.gain_to[0], now * self.scale_to * self.gain_to[1] } else .{ 0.0, 0.0 };
        self.ring_fed = 0;
        // Until its own whitening begins, not before a frame of it is there.
        self.ring_left = (self.frame + BLOCK - 1) / BLOCK * BLOCK;
        self.voice_level = self.steady_level;
        const early = self.sib_on and self.back == 0.0 and self.back_from == 0.0;
        const rest = self.rest_here();
        const k = self.kc_to;
        const fir = self.fir_state;
        // A copy, written as one: from `if (...) self.gain_hold else
        // self.gain_to` an optimised build kept the place and not what stood
        // there, and after `restart_carrier` that is 0. The note's first
        // 25 ms were 50 dB down in it, and right in a debug build.
        var gain = self.gain_to;
        if (self.gain_hold[0] > 0.0 and self.gain_hold[1] > 0.0) gain = self.gain_hold;
        self.restart_carrier();
        self.rest_power = rest.power;
        self.rest_keep = rest.keep;
        if (early) {
            self.early = true;
            self.early_k = k;
            self.kc_from = k;
            self.kc_to = k;
            self.fir_state = fir;
            self.bare_gain = gain;
            self.gain_from = gain;
            self.gain_to = gain;
            self.onset = self.no_onset();
        }
        self.sounding_hops = 0;
        self.silent_hops = 0;
        self.acc_car = 0.0;
        self.acc_res = .{ 0.0, 0.0 };
        self.acc_out = 0.0;
        self.acc_exc = 0.0;
    }

    /// What sounds on of a note: its power behind the whitening at the end of
    /// the hop, and what is left of it a sample later.
    const Rest = struct { power: f64 = 0.0, keep: f64 = 0.0 };

    /// What sounds on of the note so far. Without a period, over half a frame.
    fn rest_here(self: *const Self) Rest {
        const known = if (self.note_period > 0.0 and self.rise_hops == 0) self.note_period else self.last_period;
        if (known <= 0.0) return self.rest_over(self.frame / 2);
        const period: usize = @intFromFloat(@round(known));
        const long: usize = @intFromFloat(@round(known * @max(1.0, @round(REST_SPAN_S * self.rate / known))));
        const fast = self.rest_over(period);
        // What falls by 6 dB and more in that time is measured by the period:
        // over the longer one 10 ms of release began in the middle of it, and
        // a dark C2 after it lost its first 75 ms.
        if (long == period or (fast.keep > 0.0 and std.math.pow(f64, fast.keep, @floatFromInt(long)) < 0.25)) return fast;
        return self.rest_over(long);
    }

    /// `span` samples of it (or as many as the history holds twice) against
    /// those before, as long ago as a rise may have begun, and on from there
    /// as it fell. Where it is quietest the next note is in it already, and
    /// takes from it: a C5 of 50 ms release seemed to fall four times as fast.
    fn rest_over(self: *const Self, span: usize) Rest {
        if (span == 0 or span >= FRAME_MAX) return .{};
        const len = @min(span, FRAME_MAX - span);
        const most: usize = @min(FRAME_MAX - span - len, @as(usize, @intFromFloat(RISE_S * self.rate)));
        const left = if (self.rise_hops > 0) self.rise_left else left_by(if (self.back > 0.0) &self.whole_to else &self.kc_to);
        // As the analysis has them: behind its filter.
        var now = self.power_ago(most, len);
        var before = self.power_ago(most + span, len);
        // Let go only after that, it falls from a later place on. From one
        // place to the next only the ends change.
        const step = BLOCK / 2;
        var back = most;
        while (true) : (back -= step) {
            if (now > 0.0 and now <= REST_FALLS * before) {
                const keep = std.math.pow(f64, now / before, 1.0 / @as(f64, @floatFromInt(span)));
                const since: f64 = @floatFromInt(len / 2 + back);
                return .{ .power = now / @as(f64, @floatFromInt(len)) * std.math.pow(f64, keep, since) * left, .keep = keep };
            }
            if (back < step) return .{};
            now += self.power_ago(back - step, step) - self.power_ago(back - step + len, step);
            before += self.power_ago(back - step + span, step) - self.power_ago(back - step + span + len, step);
        }
    }

    /// The power of `len` samples of the carrier, the last of them `ago`.
    fn power_ago(self: *const Self, ago: usize, len: usize) f64 {
        return power_of_last(&self.car_hist, (self.hist_at + 2 * FRAME_MAX - ago) % FRAME_MAX, len);
    }

    /// Whether the last note still has a say in the frame that ends here.
    fn rest_of_last(self: *const Self, ac: *const Analysis, frame: usize) bool {
        const heard = self.sounding_hops * BLOCK;
        if (self.rest_power == 0.0 or heard > (1 + REST_FRAMES) * frame) return false;
        if (std.math.pow(f64, self.rest_keep, @floatFromInt(REST_FRAMES * frame)) > REST_STAYS) return false;
        const left = left_by(ac.k[0..CAR_ORDER]);
        const first = self.rest_power * std.math.pow(f64, self.rest_keep, @as(f64, @floatFromInt(heard -| frame)));
        // The coefficients have it as the window weighs it: it falls while
        // that rises. By its level where the frame begins, a note under a hiss
        // waited two frames for its whitening and was too weak meanwhile.
        const step = 8;
        const each = std.math.pow(f64, self.rest_keep, step);
        var rest = first;
        var seen: f64 = 0.0;
        var i: usize = 0;
        while (i < frame) : (i += step) {
            seen += rest * self.window[i] * self.window[i];
            rest *= each;
        }
        seen *= step / self.window_power;
        // But every hop of the frame tells of a tone, the first one too. From
        // the one to the other as the note comes near one, without a step.
        const near = std.math.clamp(@log10(REST_FAR_FROM_TONE / left) / @log10(REST_FAR_FROM_TONE / REST_NEAR_TONE), 0.0, 1.0);
        const over = std.math.pow(f64, seen / REST_SHARE, 1.0 - near) * std.math.pow(f64, first / (REST_HIDES * TONE), near);
        return over > left * ac.power;
    }

    /// `strike_over` for the hop that comes. A new note is 6 dB over the 4 ms
    /// before the last hop, in which it may have begun, and over the same
    /// place a period ago: a low saw's own pulses are not, nor is what is held
    /// on of a chord (over two hops, 2.7 ms at 96 kHz, a sine at 131 Hz that
    /// had gone through zero was one). In a release that place is brought down by what the carrier
    /// fell in the last period (`falls`): held against the note as it stood
    /// before, 10 ms of release and as much of rest hid the first third of
    /// the next note's attack. After a silence it is whatever sounds. A
    /// carrier without a pitch has none, but after one without.
    fn next_strike(self: *const Self, falls: f64) f64 {
        const none = std.math.inf(f64);
        if (self.whitened_hops == 0) return none;
        if (self.sounding_hops == 0) return if (self.last_period > 0.0) 1e-14 * @as(f64, BLOCK) else none;
        const paced = self.note_period > 0.0;
        // What takes the period of the last one away is seen in `end_hop`.
        if (!paced and self.after_period) return none;
        if (self.sounding_hops <= (if (paced) self.hop_ago() / BLOCK else 0) + 2) return none;
        const rings = @max(1, self.frame / BLOCK);
        // `blocks` counts the hop that has just ended.
        var before: f64 = 0.0;
        const hops: usize = if (self.rate > 72000.0) 3 else 2;
        for (2..2 + hops) |ago| before = @max(before, self.car_ring[(self.blocks + rings - ago) % rings]);
        return 4.0 * @max(before, if (paced) falls * self.power_a_period_ago(BLOCK).most else 0.0);
    }

    /// The share of the hop at the start of the next sample and after `len`.
    fn shares(self: *const Self, len: usize) [2]f32 {
        const b: f32 = @floatFromInt(BLOCK);
        return .{ @as(f32, @floatFromInt(self.hop_pos)) / b, @as(f32, @floatFromInt(self.hop_pos + len)) / b };
    }

    fn segment(self: *Self, left: []f32, right: []f32, modulator: []const f32) void {
        const n = left.len;
        const seg_start = self.hist_at;
        // The history, pre-filtered: sqrt(1 - l^2) / (1 - l z^-1).
        for (modulator, left, right) |m, l, r| {
            self.mod_pre = self.pre_c * m + self.lambda * self.mod_pre;
            self.car_pre = self.pre_c * 0.5 * (l + r) + self.lambda * self.car_pre;
            self.mod_hist[self.hist_at] = self.mod_pre;
            self.car_hist[self.hist_at] = self.car_pre;
            self.raw_hist[0][self.hist_at] = l;
            self.raw_hist[1][self.hist_at] = r;
            self.mod_raw[self.hist_at] = m;
            self.hist_at = (self.hist_at + 1) % FRAME_MAX;
            self.acc_mod += @as(f64, m) * m;
            self.acc_car += 0.5 * (@as(f64, l) * l + @as(f64, r) * r);
            // The pitch's path.
            var v = m;
            inline for (0..2) |s| {
                const y = self.pitch_b[s][0] * v + self.pitch_lp[s][0];
                self.pitch_lp[s][0] = self.pitch_b[s][1] * v - self.pitch_a[s][0] * y + self.pitch_lp[s][1];
                self.pitch_lp[s][1] = self.pitch_b[s][2] * v - self.pitch_a[s][1] * y;
                v = y;
            }
            var c = 0.5 * (l + r);
            inline for (0..2) |s| {
                const y = self.pitch_b[s][0] * c + self.car_pitch_lp[s][0];
                self.car_pitch_lp[s][0] = self.pitch_b[s][1] * c - self.pitch_a[s][0] * y + self.car_pitch_lp[s][1];
                self.car_pitch_lp[s][1] = self.pitch_b[s][2] * c - self.pitch_a[s][1] * y;
                c = y;
            }
            self.pitch_phase += 1;
            if (self.pitch_phase == DEC) {
                self.pitch_phase = 0;
                self.pitch_hist[self.pitch_at] = v;
                self.car_pitch_hist[self.pitch_at] = c;
                self.pitch_at = (self.pitch_at + 1) % PITCH_MAX;
            }
        }
        const sh = self.shares(n);
        const lerp = struct {
            fn f(a: f32, b: f32, t: f32) f32 {
                return a + t * (b - a);
            }
        }.f;
        // The coefficients at the ends of this piece of the hop.
        var kc0: [CAR_ORDER]f32 = undefined;
        var kc1: [CAR_ORDER]f32 = undefined;
        for (0..CAR_ORDER) |i| {
            kc0[i] = lerp(self.kc_from[i], self.kc_to[i], sh[0]);
            kc1[i] = lerp(self.kc_from[i], self.kc_to[i], sh[1]);
        }
        var km0: [ORDER]f32 = undefined;
        var km1: [ORDER]f32 = undefined;
        for (0..ORDER) |i| {
            km0[i] = lerp(self.km_from[i], self.km_to[i], sh[0]);
            km1[i] = lerp(self.km_from[i], self.km_to[i], sh[1]);
        }
        const gm0 = lerp(self.gm_from, self.gm_to, sh[0]);
        const gm1 = lerp(self.gm_from, self.gm_to, sh[1]);
        if (self.since > 0 or self.acc_car > 0.0) self.since = @min(self.since + n, FRAME_MAX);
        if (self.heard > 0 or self.acc_car > 0.0) self.heard = @min(self.heard + n, FRAME_MAX);
        // The handover's unwhitened branch: the carrier as it came at
        // bare_gain through its own synthesis, matched sample by sample
        // on the base shadow_match set at the hop's start.
        const fading = self.fade_len > 0.0;
        var yu: [2][BLOCK]f32 = undefined;
        var xu: [2][BLOCK]f32 = undefined;
        if (fading) {
            const as_it_came = [2][]const f32{ left, right };
            if (self.early) lattice_fir2(left, right, xu[0][0..n], xu[1][0..n], &self.early_k, &self.early_k, self.lambda, &self.early_fir) else for (as_it_came, &xu) |side, *x| @memcpy(x[0..n], side);
            for (&xu, self.bare_gain) |*x, gain| for (x[0..n]) |*v| {
                v.* *= gain;
            };
        }
        // What the unwhitened branch is asked for: the carrier's own power,
        // at its level against MOD_REF. For a carrier that goes through as it
        // is that is its excitation's; through the last note's whitening that
        // is a pulse in each period, and the powers of both sides are one.
        var asked: [BLOCK]OnsetMatch.Sides = undefined;
        const unwhitened = fading or (!self.agc_settled and self.whitened_hops == 0);
        if (self.early and unwhitened) for (left, right, asked[0..n]) |l, r, *a| {
            a.* = @splat(0.5 / (MOD_REF * MOD_REF) * (@as(f64, l) * l + @as(f64, r) * r));
        };
        const io = [2][]f32{ left, right };
        const b: f32 = @floatFromInt(BLOCK);
        var e2: [2][BLOCK]f32 = undefined;
        var seg_exc: f64 = 0.0;
        var seg_out: f64 = 0.0;
        lattice_fir2(left, right, e2[0][0..n], e2[1][0..n], &kc0, &kc1, self.lambda, &self.fir_state);
        if (self.back > 0.0 or self.back_from > 0.0) {
            for (0..CAR_ORDER) |i| {
                kc0[i] = lerp(self.whole_from[i], self.whole_to[i], sh[0]);
                kc1[i] = lerp(self.whole_from[i], self.whole_to[i], sh[1]);
            }
            const out = &self.whole_out;
            lattice_fir2(left, right, out[0][self.hop_pos..][0..n], out[1][self.hop_pos..][0..n], &kc0, &kc1, self.lambda, &self.whole_state);
            for (&e2) |*e| for (e[0..n], 0..) |*v, i| {
                v.* *= lerp(self.scale_from, self.scale_to, @as(f32, @floatFromInt(self.hop_pos + i + 1)) / b);
            };
        } else for (0..2) |ch| @memcpy(self.whole_out[ch][self.hop_pos..][0..n], e2[ch][0..n]);
        for (0..2) |ch| {
            const e = &e2[ch];
            var p: f64 = 0.0;
            for (e[0..n], 0..) |v, i| {
                const sq = v * v;
                p += sq;
                self.res_hist[ch][(seg_start + i) % FRAME_MAX] = v;
            }
            self.acc_res[ch] += p;
            // The whitened carrier brought to the carrier's level over the
            // last frame (its norm times that level, one gain on one line:
            // the two apart, each on its own line, multiplied to 28 dB over
            // in a note's attack, where they move a thousandfold in opposite
            // ways), and the hiss at the same level.
            for (e[0..n], 0..) |*v, i| {
                const t = @as(f32, @floatFromInt(self.hop_pos + i + 1)) / b;
                const a = lerp(self.sib_from, self.sib_to, t);
                const gain = lerp(self.gain_from[ch], self.gain_to[ch], t);
                const level = lerp(self.car_level_from, self.car_level_to, t);
                v.* = @sqrt(1.0 - a) * v.* * gain + @sqrt(a) * self.gauss() * level;
                seg_exc += 0.5 * @as(f64, v.*) * v.*;
            }
        }
        if (self.early and unwhitened) {
            const made = if (fading) &xu else &e2;
            // A bright note's whitening takes the most from a dark one:
            // that goes through as a first note does, each side at the level
            // of both.
            for (0..n) |i| {
                // The history begins with the note: in its first two samples
                // the step from nothing is in the second difference.
                if ((self.heard -| n) + i < 2) continue;
                const l: f64 = left[i];
                const other: f64 = right[i];
                self.early_sides[0] += l * l;
                self.early_sides[1] += other * other;
                for (&self.raw_hist) |*side| {
                    const at = seg_start + i + FRAME_MAX;
                    const bent = @as(f64, side[at % FRAME_MAX]) - 2.0 * @as(f64, side[(at - 1) % FRAME_MAX]) + side[(at - 2) % FRAME_MAX];
                    self.early_rough += 0.5 * bent * bent;
                }
                const both = 0.5 * (self.early_sides[0] + self.early_sides[1]);
                if (both <= 0.0) continue;
                const over: f32 = @floatCast(std.math.clamp((EARLY_ROUGH - self.early_rough / both) / (EARLY_ROUGH - EARLY_SMOOTH), 0.0, 1.0));
                if (over == 0.0) continue;
                for (made, [2]f32{ left[i], right[i] }, self.early_sides) |*side, x, own| {
                    const level: f32 = @floatCast(@sqrt(@min(2.0, both / @max(own, 1e-30))) / MOD_REF);
                    side[i] += over * (level * x - side[i]);
                }
            }
            for (&self.early_hist, made) |*hist, *x| for (x[0..n], seg_start..) |v, i| {
                hist[i % FRAME_MAX] = v;
            };
        } else for (0..n) |i| {
            const x = if (fading) &xu else &e2;
            asked[i] = squares(x[0][i], x[1][i]);
        }
        if (fading) {
            // Both branches through the same synthesis, as four lanes.
            lattice_iir_lanes(4, .{ e2[0][0..n], e2[1][0..n], xu[0][0..n], xu[1][0..n] }, .{ left, right, yu[0][0..n], yu[1][0..n] }, &km0, &km1, gm0, gm1, self.lambda_s, .{ &self.iir_state[0], &self.iir_state[1], &self.u_iir[0], &self.u_iir[1] });
            for (0..n) |i| {
                const m: f64 = modulator[i];
                if (self.onset.gain(m * m, asked[i], squares(yu[0][i], yu[1][i]))) |gain| self.u_agc = gain;
                yu[0][i] *= self.u_agc;
                yu[1][i] *= self.u_agc;
            }
        } else if (self.ring_left > 0) {
            // What the note before left ringing.
            const over = 0.001 * self.rate;
            for (0..n) |i| {
                const t = @min(1.0, @as(f32, @floatFromInt(self.ring_fed + i)) / over);
                const w = (1.0 - t * t) * (1.0 - t * t);
                xu[0][i] = left[i] * self.ring_feed[0] * w;
                xu[1][i] = right[i] * self.ring_feed[1] * w;
            }
            self.ring_fed += n;
            lattice_iir_lanes(4, .{ e2[0][0..n], e2[1][0..n], xu[0][0..n], xu[1][0..n] }, .{ left, right, yu[0][0..n], yu[1][0..n] }, &km0, &km1, gm0, gm1, self.lambda_s, .{ &self.iir_state[0], &self.iir_state[1], &self.ring_state[0], &self.ring_state[1] });
        } else lattice_iir2(e2[0][0..n], e2[1][0..n], left, right, &km0, &km1, gm0, gm1, self.lambda_s, &self.iir_state);
        for (0..2) |ch| {
            for (io[ch]) |v| seg_out += 0.5 * @as(f64, v) * v;
        }
        self.acc_exc += seg_exc;
        self.acc_out += seg_out;
        // The level brought to the modulator's (AGC).
        // The first note after a reset, before it is whitened: matched
        // sample by sample over all of it so far, this sample included (it
        // is measured before it is brought to level), whatever the pieces
        // the block comes in. Matched a hop late, against the hops before,
        // the match chased the carrier's power from hop to hop (a saw's
        // moves by 13 dB along a period at C2, its output against its
        // demand by +-2 dB): a C2's first period came 1.1 dB over.
        if (!self.agc_settled and self.whitened_hops == 0) {
            for (0..n) |i| {
                if (self.onset.gain(@as(f64, modulator[i]) * modulator[i], asked[i], squares(left[i], right[i]))) |gain| self.agc = gain;
                left[i] *= self.agc;
                right[i] *= self.agc;
            }
            self.agc_from = self.agc;
        } else {
            for (0..2) |ch| {
                for (io[ch], 0..) |*v, i| {
                    const t = @as(f32, @floatFromInt(self.hop_pos + i + 1)) / b;
                    v.* *= lerp(self.agc_from, self.agc, t);
                }
            }
        }
        if (fading) self.hand_over(io, yu[0][0..n], yu[1][0..n]) else if (self.ring_left > 0) {
            // It goes out over its last two hops, some 25 dB down by then.
            for (0..n) |i| {
                const w = @min(1.0, @as(f32, @floatFromInt(self.ring_left -| i)) / (2.0 * b));
                left[i] += w * yu[0][i];
                right[i] += w * yu[1][i];
            }
            self.ring_left -|= n;
        }
        for (0..2) |ch| {
            // Spread: the energy of each pulse over 4 ms, the spectrum as it
            // is, after all that is measured here. Inside, ahead of the
            // gain, it set the gain from a power 145 samples (3.3 ms, more
            // than a hop) late against the carrier's: a note's first period
            // after init came 22.8 dB over the rest of it.
            self.disp[ch].process(self.disp_taps, io[ch]);
        }
    }

    /// The end of a hop: its powers into the rings, and the analysis of the
    /// frame up to here, for the hop that follows.
    fn end_hop(self: *Self) void {
        const frame = self.frame;
        const rings = @max(1, frame / BLOCK);
        const slot = self.blocks % rings;
        // A hop whose carrier was silent leaves the level match alone: the
        // match over a frame of silence and a note's first hop asked +12 dB.
        // A hop counts only once its carrier was brought to unit power: the
        // first after silence ran on a norm of 0 and gave nothing to match.
        const normed = self.norm_from[0] > 0.0 or self.norm_from[1] > 0.0;
        const sounding = normed and self.acc_res[0] + self.acc_res[1] > 1e-14 * @as(f64, BLOCK);
        // Hops in a row whose carrier sounds: the frame is full of the note
        // once they reach its length.
        self.sounding_hops = if (self.acc_car > 1e-14 * @as(f64, BLOCK)) self.sounding_hops +| 1 else 0;
        // And a note that begins in the release of the last one: the frame is
        // as little full of it as after a silence. Matched over both, the
        // level went up by 2.5 dB in its first hop.
        const earlier = self.power_a_period_ago(0);
        const had_period = self.note_period;
        self.rise_hops -|= 1;
        self.awaited -|= 1;
        // Out of silence it is there with its first hop.
        if (self.sounding_hops == 1) self.awaited = 0;
        if (self.note_period > 0.0 and self.acc_car > 4.0 * earlier.most) {
            // A rise that takes more than a hop: what the carrier was before
            // it still says whether a new note begins, though the frame has
            // two in it by then, and no period.
            if (self.awaited > 0 and self.rise_hops == 0 and self.strike_over < std.math.inf(f64)) {
                self.rise_over = self.strike_over;
                self.rise_hops = @intFromFloat(@ceil(RISE_S * self.rate / BLOCK));
                self.rise_left = left_by(if (self.back > 0.0) &self.whole_to else &self.kc_to);
            }
        }
        self.silent_hops = if (self.sounding_hops == 0) self.silent_hops +| 1 else 0;
        if (self.sounding_hops == 0) {
            self.onset = self.no_onset();
            // A note that ends within its handover: the handover goes on
            // over the silence, both branches ringing out. Ended here, the
            // unwhitened one's ring was cut off and the whitened one's
            // jumped to its full weight.
            if (self.fade_len == 0.0) self.end_handover();
        }
        if (self.fade_len > 0.0 and self.fade_at >= self.fade_len) self.fade_len = 0.0;
        const full = self.sounding_hops >= rings;
        self.car_ring[slot] = self.acc_car;
        // The output's power against what it is to be: the modulator's
        // power at the level of this hop's excitation (below). Against the
        // frame's carrier level, a release's hops, silent while the frame
        // still held the note, drove the match 6.5 dB up; the excitation
        // falls with the hop's carrier.
        // A hop counts only if it ran as the voice runs: its gain where it
        // was measured, its whitening there for a frame (after a reset the
        // first frame is not whitened, and the gain then rises by RISE_DB a
        // hop: a match over those hops made up for both, 1.36 for 1.0, and
        // stood 2.7 dB over once they were done).
        // And only while the voice stands still: while it changes, what rings
        // is still of the sound before, and the match made up for that too
        // (a vowel out of a pause came 9 dB over).
        self.voice_ring[slot] = self.acc_mod;
        var halves = [2]f64{ 0.0, 0.0 };
        for (0..2 * (rings / 2)) |ago| halves[ago / @max(1, rings / 2)] += self.voice_ring[(slot + rings - ago) % rings];
        const level_still = halves[0] < 2.0 * halves[1] and halves[1] < 2.0 * halves[0];
        self.steady_level = if (level_still) (halves[0] + halves[1]) / @as(f64, @floatFromInt(2 * (rings / 2) * BLOCK)) else 0.0;
        if (self.sounding_hops == 0) {
            self.voice_level = self.steady_level;
            self.onset.level = self.voice_level;
        }
        const still = level_still and (self.model == 0.0 or (self.model < STILL * self.model_from and self.model_from < STILL * self.model));
        // Nor in a release: what comes out rings on from what the carrier
        // was, and is no answer to what is left of it. A note 10 ms after a
        // release of as much came 2 dB under for it.
        // And only with every key let go: noise in the rhythm of a low note was
        // taken for a release once a period, and never matched.
        const fades = self.let_go and 4.0 * self.acc_car < earlier.least;
        const falls = if (fades) self.acc_car / earlier.least else 1.0;
        // Nor in the first frame of a note: the voice's resonances ring up in
        // it, and made up for that a saw at C2 stood 1.3 dB over after it.
        const valid = sounding and self.hop_settled and self.fade_len == 0.0 and still and !fades and self.sounding_hops > rings;
        // What the match asks of a hop: the modulator times the excitation
        // as it went into the synthesis (its power over the hop, against
        // MOD_REF), not the carrier's own power over the hop. Over a frame
        // the two are the same (the gain brings the excitation to the
        // carrier's level), but
        //   - at an onset the gain follows the frame's level, which lags
        //     the hop's by up to 2.5 dB: asked against the hop's, the match
        //     made up for that lag, and once the frame had caught up it
        //     stood 1.2 dB over and took 80 ms to come down (the note 3.1 dB
        //     over in its third period, 48 kHz);
        //   - a low note's output is a train of pulses, and a frame of 8
        //     hops holds 1.4 periods at C2: against a smooth demand its
        //     match swung by the pulses in it (1.085 where 0.97 was right);
        //     the excitation has its pulses where the output has them.
        // (The excitation is at the carrier's level against MOD_REF: the
        // gain is the norm times that level.)
        const hop_exc = self.acc_exc / @as(f64, BLOCK);
        // And against what the match worked out for the hop asked already
        // (`held_match`): the ring tells what is left over, so a voice that
        // changes does not leave its old match in there.
        const model: f64 = if (self.model > 0.0) self.model else 1.0;
        const model_from: f64 = if (self.model_from > 0.0) self.model_from else 1.0;
        self.mod_ring[slot] = if (valid) self.acc_mod else 0.0;
        self.exc_ring[slot] = if (valid) hop_exc / (model * model_from) else 0.0;
        self.model_from = self.model;
        self.out_ring[slot] = if (valid) self.acc_out else 0.0;
        self.valid_hops = if (valid) self.valid_hops +| 1 else 0;
        self.acc_mod = 0.0;
        self.acc_car = 0.0;
        self.acc_res = .{ 0.0, 0.0 };
        self.acc_out = 0.0;
        self.acc_exc = 0.0;
        // Where this hop ended is where the next one starts.
        self.km_from = self.km_to;
        self.gm_from = self.gm_to;
        self.kc_from = self.kc_to;
        self.whole_from = self.whole_to;
        self.scale_from = self.scale_to;
        self.back_from = self.back;
        self.norm_from = self.norm_to;
        self.gain_from = self.gain_to;
        self.sib_from = self.sib_to;
        self.agc_from = self.agc;
        self.car_level_from = self.car_level_to;

        if (self.blocks % PITCH_EVERY == 0) self.pitch();
        // The carrier's period every PITCH_EVERY hops, and at every hop
        // while a note's whitening is to begin and begins: its first gains
        // are measured then.
        const starting = self.sounding_hops > 0 and self.whitened_hops <= 2 * rings;
        if (self.blocks % PITCH_EVERY == 0 or starting) self.car_period = self.find_car_period();
        if (self.sounding_hops <= 2) self.note_period = 0.0 else if (full and !fades) self.note_period = if (self.car_repeats >= REPEATS) self.car_period else 0.0;
        self.blocks += 1;
        // The modulator's frame.
        copy_last(self.work[0..frame], &self.mod_hist, self.hist_at);
        for (self.work[0..frame], self.window[0..frame]) |*x, w| x.* *= w;
        const am = analyse(self.work[0..frame], self.scratch[0..frame], self.lambda, ORDER, self.sigma, self.window_power);
        if (!am.silent) self.km_to = am.k;
        self.gm_to = am.g;
        for (&self.voice_past[self.blocks % rings], self.km_to) |*area, k| {
            const c = std.math.clamp(k, -0.99999, 0.99999);
            area.* = 0.5 * @log((1.0 + c) / (1.0 - c));
        }
        // The carrier's frame (its mid), for the whitening.
        copy_last(self.work[0..frame], &self.car_hist, self.hist_at);
        for (self.work[0..frame], self.window[0..frame]) |*x, w| x.* *= w;
        const ac = analyse(self.work[0..frame], self.scratch[0..frame], self.lambda, CAR_ORDER, self.sigma_unvoiced, self.window_power);
        // Only from a frame full of the note (the first note after init: once
        // its frame is full): a release's frames are mostly silence, and
        // their whitening, kept over the silence, gave the next note's first
        // impulse 4 dB more.
        // The first whitening after a reset: the frame's whitened power as
        // these coefficients give it, taken from the carrier as it came
        // (the ring held the power of the carrier unwhitened, a fourth of
        // it at C2: the gain stood at a fourth, rose by RISE_DB a hop, and
        // the note fell by up to 30 dB for 12 hops after its first frame).
        // It begins with the first frame that holds nothing but the note.
        // `full` counts whole hops of a frame that is not one (1115 samples
        // at 48 kHz, 8 hops and 91), and the note began somewhere in its
        // first: for one or two hops more the coefficients see its onset.
        // For a sine they are 5 to 16 dB beside there, and turned by 40
        // degrees. Begun with those and put right after, what rang in the
        // synthesis of the first took from the next: the note fell by 5 dB
        // between 25 and 50 ms and swung 1.9 dB over after it, and only
        // where it began at sample 101 of its hop, not at 0 or 37.
        // Nor what is left of the note before: of a bright one 50 ms ago, 52 dB
        // down, that is more than whitening leaves of a dark one, which was
        // no tone for it and up to 8 dB too loud for 0.2 s.
        const its_own = self.sounding_hops > (frame + BLOCK - 1) / BLOCK and
            !(self.whitened_hops == 0 and !ac.silent and self.rest_of_last(&ac, frame));
        const bare = self.whitened_hops == 0 and (ac.silent or !its_own);
        // A release as fast as that is mostly silence in its frame too: the
        // whitening stays that of the note. Going along, it left the next
        // note's first pulses with half their level where the voice is, and
        // the match over them came out 5 dB over.
        // And one hop too early at the next note, it saw that one's onset.
        const whiten = !ac.silent and its_own and !(fades and self.whitened_hops > 0);
        const fresh = whiten and self.whitened_hops == 0;
        if (whiten) {
            for (0..CAR_ORDER) |i| self.kc_to[i] = ac.k[i] * self.settings.flatten;
            self.whitened_hops +|= 1;
        }
        if (fresh) {
            self.early_fir = self.fir_state;
            self.whitened_from_history();
        }
        self.follow_tone(&ac, whiten, fresh, fades, @intCast(rings));
        // Hiss from the first coefficient, with hysteresis and a gate.
        const k1 = if (am.silent) -1.0 else am.k[0];
        const loud = am.power > SIB_GATE;
        if (!self.sib_on and loud and k1 > SIB_ON) self.sib_on = true else if (self.sib_on and (k1 < SIB_OFF or !loud)) self.sib_on = false;
        const target: f32 = if (self.sib_on) 1.0 else 0.0;
        self.sib_level += (if (target > self.sib_level) self.sib_attack else self.sib_release) * (target - self.sib_level);
        self.sib_to = self.settings.sibilance * self.sib_level;
        // The whitened carrier and the carrier for the gain: over a whole
        // number of the carrier's periods (the fewest that span a frame),
        // sample by sample, one count for both (so that a stretch half
        // silent scales them alike). A low note's whitened carrier is a
        // pulse each period: over a frame of whole hops (1.4 periods at C2,
        // 0.7 at C1) a pulse was in or out, and the gain swung between 28
        // and 38 from hop to hop; it made up for itself over a held note,
        // but the first whitened period after a reset stood 1.1 to 1.3 dB
        // over. Over whole periods every stretch holds the same pulses.
        // Without a pitch (noise, a chord) the frame.
        const count: f64 = @floatFromInt(rings * BLOCK);
        const parted = !self.span_whole;
        const span = self.gain_span();
        const entire = parted and self.span_whole and self.whitened_hops <= 2 * rings;
        const car_g = 0.5 * (power_of_last(&self.raw_hist[0], self.hist_at, span) + power_of_last(&self.raw_hist[1], self.hist_at, span));
        const res_g = [2]f64{ power_of_last(&self.res_hist[0], self.hist_at, span), power_of_last(&self.res_hist[1], self.hist_at, span) };
        const span_f: f64 = @floatFromInt(span);
        // Before its first whitening no side is raised by more than 3 dB over
        // the carrier as it is, and by that only as the frame fills. The norm
        // of each side brings it to the level of both: a sine that began 27
        // samples before the end of a hop stood near 0 on one side, which was
        // raised by 10 dB (8.8 dB over in the note's first 10 ms).
        const raised = 1.0 + @min(1.0, @as(f64, @floatFromInt(self.heard)) / @as(f64, @floatFromInt(frame)));
        const least = if (bare) 0.5 * (res_g[0] + res_g[1]) / raised else 0.0;
        for (0..2) |ch| {
            const pc = @max(res_g[ch], least) / span_f;
            self.norm_to[ch] = if (pc < 1e-14) 0.0 else @floatCast(1.0 / @sqrt(pc));
        }
        const car_level_gain: f32 = @floatCast(@sqrt(car_g / span_f) / MOD_REF);
        var car_sum: f64 = 0.0;
        for (self.car_ring[0..rings]) |q| car_sum += q;
        self.car_level_to = @floatCast(@sqrt(car_sum / count) / MOD_REF);
        // The whitened carrier's gain to the carrier's level, measured over
        // the frame. A low note's whitened carrier is an impulse each period:
        // a frame that has not seen one yet (a note's attack) measures a gain
        // far over, 152 to 255 where 30 is right, and the first impulse came
        // out 24 dB loud. So once it is whitened the gain only falls until
        // the frame is full of the note (before that it has no such impulses
        // and follows its measurement); then it rises by at most RISE_DB a hop. Over silence
        // it stands at the gain of the last frames within 3 dB of the note's
        // peak level (a release's frames asked 1.5 to 8 dB more), and the
        // next note starts from there. Only the very first note starts from
        // its measurement, and where whole periods of it are first in the
        // span: a C2's gain measured over 1.4 of them stood at 18 for 47,
        // and took 11 hops.
        const rise = comptime std.math.pow(f32, 10.0, RISE_DB / 20.0);
        const near_peak = self.car_level_to > HOLD_NEAR * self.car_peak;
        // Whether the gain stands where it was measured (not held down).
        var gain_settled = true;
        for (0..2) |ch| {
            const measured = self.norm_to[ch] * car_level_gain;
            const from = self.gain_to[ch];
            // The last note's whitening keeps its gain: measured before a
            // low note's first pulse it is far over, and the match holds the
            // level.
            if (bare and self.early) continue;
            self.gain_to[ch] = if (measured <= 0.0) self.gain_hold[ch] else if (from <= 0.0 or bare or fresh or entire) measured else if (!full) @min(measured, from) else @min(measured, from * rise);
            if (full and !bare and near_peak and measured > 0.0) self.gain_hold[ch] = self.gain_to[ch];
            if (bare and measured > 0.0) self.bare_gain[ch] = measured;
            if (self.gain_to[ch] < GAIN_NEAR * measured) gain_settled = false;
        }
        self.hop_settled = gain_settled and self.whitened_hops > rings;
        // The first whitened hop starts whitened, at its gain: the
        // coefficients, the norm and the gain go there at the hop's start
        // together. Gliding along the hop from none (the carrier as it is,
        // at its own gain, 7.9 for a C2) to these (38.4), the whitened
        // carrier's power fell long before the gain rose, and the hop came
        // out under: a hole of 2.7 dB in a C2's second period at 44.1 kHz,
        // where the whitening begins (in the chain, PolyBLEP saw). Both
        // sides of the hop's start are at the carrier's level.
        if (fresh) {
            self.kc_from = self.kc_to;
            self.norm_from = self.norm_to;
            self.gain_from = self.gain_to;
            // The handover: the unwhitened branch goes on from where it is
            // (its synthesis, its match), the output goes over to the
            // whitened one over FADE_PERIODS of the carrier's periods.
            self.u_iir = self.iir_state;
            self.u_agc = self.agc;
            self.fade_at = 0.0;
            self.fade_powers = .{ 0.0, 0.0, 0.0 };
            self.fade_len = FADE_PERIODS * (if (self.car_period > 0.0) self.car_period else @as(f64, @floatFromInt(frame)));
        }
        self.car_peak = @max(self.car_level_to, self.car_peak * CAR_PEAK_FALL);
        // The level match over the frame's sounding hops.
        // Asked for is the voice's mean power times the excitation's, as
        // `held_match` asks. The mean of their products hop by hop is up to
        // 1.8 dB over that and 3 dB under for a carrier at the voice's own
        // pitch, by their phases: a held C2 at 96 kHz went down by 1.2 dB
        // in its first 200 ms for it.
        var voice: f64 = 0.0;
        var exc: f64 = 0.0;
        var py: f64 = 0.0;
        var hops: f64 = 0.0;
        for (self.mod_ring[0..rings], self.exc_ring[0..rings], self.out_ring[0..rings]) |a, e, o| {
            voice += a;
            exc += e;
            py += o;
            if (e > 0.0) hops += 1.0;
        }
        const pm = voice * exc / @max(1.0, hops);
        const quiet = 1e-12 * count;
        const lim = std.math.pow(f32, 10.0, AGC_MAX_DB / 20.0);
        const matched = !(pm < quiet or py < quiet);
        const want: f32 = if (!matched) self.trim else std.math.clamp(@as(f32, @floatCast(@sqrt(pm / py))), 1.0 / lim, lim);
        // Over silence the match keeps its value: the next note starts at
        // the level the voice had (a jump to the match of the note's first
        // hop put it 5.7 dB over).
        // It follows only while the frame is full of the note: after a
        // release its ring holds the last hops between a low note's
        // impulses (carrier, no output), and asked 5 dB more.
        // It follows only while the gain stands where it was measured: while
        // the gain rose by RISE_DB a hop after a reset, the match made up
        // for it (1.36 for 1.0) and the output stood 2.7 dB over once the
        // gain was there. The first such full frame after a reset sets it,
        // and it follows only over such a frame: after a silence the ring
        // held a note's first hops only, without its impulse, and the match
        // ran to its limit of 12 dB (+1.3 dB at the onset).
        //
        // The first note after a reset, before its frame is full, is not
        // whitened: the carrier as it is, its partials where the
        // modulator's envelope has them; it is matched sample by sample
        // (in `segment`: a saw at C2 came 3 to 4 dB over, its power lies in
        // a few low partials). With the whitening the level starts again
        // from 1.
        // The matches of both branches go through the synthesis of the next
        // hop. At 96 kHz a hop is half as long as at 48, and one of the two
        // is worked out in it, the other in the next: the voice is followed
        // as closely in time, and no hop holds both.
        const in_turn = self.rate > 72000.0;
        const standing = Synthesis.with(&self.km_to, self.gm_to, self.lambda_s);
        var held_now = false;
        if (self.whitened_hops > 0) {
            // A low note before its second period has no whole span, and
            // keeps the match it has; a carrier without a pitch goes round
            // frame by frame, once the frame is its own. In a release the
            // match stands: what falls by 6 dB in a period is no held note,
            // and gone round as one it took the match of a saw at C2 up by
            // 1.6 dB, at which the next note came in.
            const whole = (self.span_whole or (self.car_period == 0.0 and its_own)) and !fades;
            const before = self.model;
            const first = fresh or !self.held_on;
            held_now = whole and (!in_turn or first or before == 0.0 or self.held_age > 0);
            if (held_now and self.held_match(&standing, span, first)) {
                // Once the note is heard it goes along only as the voice
                // moves. A carrier that beats or whose filter moves is not
                // what went round, and what comes out tells better: worked
                // out for it hop by hop, two saws 31 Hz apart held under a
                // vowel moved by 8.4 dB where they moved by 4.5 without.
                // As far from what is worked out as it was a frame before the
                // voice was seen to move, and until a frame after.
                if (self.agc_settled and before > 0.0) {
                    const moved = if (!level_still) 1.0 else std.math.clamp((self.voice_moved() - VOICE_STANDS) / (VOICE_MOVES - VOICE_STANDS), 0.0, 1.0);
                    const follow = if (in_turn) self.agc_follow * (2.0 - self.agc_follow) else self.agc_follow;
                    const ago = self.offs[(self.blocks + 1) % rings];
                    if (self.moving == 0.0 and ago > 0.0) self.stood_off = if (self.stood_off > 0.0) self.stood_off * std.math.pow(f32, ago / self.stood_off, follow) else ago;
                    if (moved >= self.moving) {
                        self.moving = moved;
                        self.moving_left = @intCast(rings);
                    } else if (self.moving_left > 0) {
                        self.moving_left -= 1;
                    } else {
                        // Let go of slowly: it stood where one frame of a
                        // noise had left it.
                        self.moving *= 1.0 - follow;
                        if (self.moving < 0.05) self.moving = moved;
                    }
                    if (self.moving > 0.0 and self.stood_off > 0.0) {
                        // At once what is much, in 30 ms what is little: one
                        // frame of a noise says too much.
                        const ratio = self.stood_off * self.held_model / before;
                        const off = 20.0 * @log10(ratio) / CHANGE_DB;
                        self.model = before * std.math.pow(f32, ratio, self.moving * std.math.clamp(off * off, follow, 1.0));
                    }
                } else self.model = self.held_model;
            }
            self.offs[self.blocks % rings] = if (self.held_model > 0.0) self.model / self.held_model else 0.0;
            self.held_age = if (held_now) 0 else self.held_age +| 1;
            self.held_on = whole;
            if (fresh) {
                // From its own match, not the unwhitened branch's (which
                // goes on in the handover). Gliding from that one hid the
                // first whitened gain in one placing and not in others:
                // the second period +2.25 dB on average over 24 noise
                // sequences in the model, -0.5 to +4.2 dB. From 1, which is
                // right for a saw, a sine came 9 to 13 dB over until the
                // first full frame was measured.
                // What rings in the synthesis then is what would ring had the
                // whitened carrier sounded all along. Left as the carrier
                // as it is had it, a saw through a modulator of one partial
                // came 8 to 11 dB over until it had rung out.
                if (self.model > 0.0) {
                    for (&self.iir_state, self.gain_to, self.held_state) |*side, gain, state| for (side, state[0..ORDER]) |*z, v| {
                        z.* = v * gain;
                    };
                } else {
                    const heard = self.u_agc;
                    for (&self.iir_state) |*side| for (side) |*z| {
                        z.* *= heard;
                    };
                }
                self.trim = 1.0;
                self.model_from = self.model;
            } else if (!self.agc_settled) {
                // Until a frame of it is heard there is nothing to correct
                // the match by: between two pulses of a low saw there is
                // only what rings on, and a correction read from that took
                // a C2 down by 2.7 dB between 75 and 100 ms.
                if (matched and self.valid_hops >= rings) {
                    if (self.model == 0.0) self.trim = want;
                    self.agc_settled = true;
                }
            } else {
                // What the output asks stays where a match begins.
                if (before == 0.0 and self.model > 0.0) self.trim = std.math.clamp(self.agc / self.model, 1.0 / lim, lim);
                if (full and gain_settled and self.valid_hops >= rings) self.trim += self.agc_follow * (want - self.trim);
            }
            // A voice that changes is matched in the hop it changes in: by
            // what came out alone, a vowel after a hiss came up to 19 dB over
            // and took 150 ms to come down.
            if (full) self.agc = std.math.clamp((if (self.model > 0.0) self.model else 1.0) * self.trim, comptime std.math.pow(f32, 10.0, -AGC_DOWN_DB / 20.0), lim);
            if (fresh) self.agc_from = self.agc;
        }
        // The unwhitened branch's match for the next hop.
        if (((!self.agc_settled and self.whitened_hops == 0) or self.fade_len > 0.0) and !(in_turn and held_now)) self.shadow_match(&standing);
        // A whole frame of silence: the next note starts as the first after a reset.
        if (self.silent_hops == rings) self.restart_carrier();
        if (self.note_period > 0.0) self.last_period = self.note_period;
        if (had_period > 0.0 and self.note_period == 0.0 and self.awaited > 0 and self.rise_hops == 0 and self.sounding_hops > 0 and self.strike_over < std.math.inf(f64)) {
            // Or what is new took the period away before it was that loud:
            // over the loudest hop of the last period, where that was going
            // down (the quiet half of a tremolo stands).
            var loudest = [2]f64{ 0.0, 0.0 };
            const span_hops = @as(usize, @intFromFloat(@ceil(had_period / BLOCK))) + 1;
            if (2 * span_hops < rings) for (0..2 * span_hops) |ago| {
                const which = &loudest[ago / span_hops];
                which.* = @max(which.*, self.car_ring[(slot + rings - 1 - ago) % rings]);
            };
            if (loudest[1] > 1.1 * loudest[0]) {
                self.rise_over = 4.0 * loudest[0];
                self.rise_hops = @intFromFloat(@ceil(RISE_S * self.rate / BLOCK));
                self.rise_left = left_by(if (self.back > 0.0) &self.whole_from else &self.kc_from);
            }
        }
        self.strike_over = self.next_strike(falls);
        if (self.rise_hops > 0) self.strike_over = @min(self.strike_over, self.rise_over);
    }

    /// The output from the unwhitened branch `yu` to the whitened one `io`
    /// along the handover: weights cos and sin, and the gain that keeps the
    /// power of their sum at the sum of their powers. What the two have in
    /// common (X, their cross power; U and W their own, all since the
    /// handover began) adds 2abX, so that gain is known at each point of
    /// the handover, and is 1 where it ends. A saw's branches share little,
    /// those of a carrier that is white already nearly all: without it the
    /// onset of noise came 2.7 dB over in the middle. (A gain led by the
    /// power that had left, instead, took half of that away only.)
    ///
    /// A saw's whitened carrier is what a prediction from its past leaves,
    /// and shares little with that past. A sine's is the same sine, turned:
    /// both branches are one partial, up to half a turn apart by where in its
    /// hop the note began and by the voice's phase, and cos and sin alone
    /// take 4 to 6 dB of it in the middle. There the gain raises, by
    /// HAND_OVER_UP at most: two branches of opposite sign leave nothing that
    /// could be raised.
    fn hand_over(self: *Self, io: [2][]f32, yul: []const f32, yur: []const f32) void {
        const yu = [2][]const f32{ yul, yur };
        var u_power, var w_power, var cross = self.fade_powers;
        // cos and sin of a quarter turn along the handover: taken anew every
        // AGAIN samples of it and turned on by a sample's share between. The
        // places stand in the handover, not in the piece: the weights hang on
        // no cut of a block.
        const AGAIN = 16;
        const turn = 0.5 * std.math.pi / self.fade_len;
        const by = [2]f64{ @cos(turn), @sin(turn) };
        const gone: usize = @intFromFloat(self.fade_at);
        const place = turn * @as(f64, @floatFromInt(gone - gone % AGAIN));
        var a = @cos(place);
        var b = @sin(place);
        for (0..gone % AGAIN) |_| {
            const turned = a * by[0] - b * by[1];
            b = a * by[1] + b * by[0];
            a = turned;
        }
        for (0..yul.len) |i| {
            const t = (self.fade_at + @as(f64, @floatFromInt(i + 1))) / self.fade_len;
            if (t >= 1.0) break;
            const u: @Vector(2, f64) = .{ yu[0][i], yu[1][i] };
            const w: @Vector(2, f64) = .{ io[0][i], io[1][i] };
            u_power += @reduce(.Add, u * u);
            w_power += @reduce(.Add, w * w);
            cross += @reduce(.Add, u * w);
            const now = gone + i + 1;
            if (now % AGAIN == 0) {
                a = @cos(turn * @as(f64, @floatFromInt(now)));
                b = @sin(turn * @as(f64, @floatFromInt(now)));
            } else {
                const turned = a * by[0] - b * by[1];
                b = a * by[1] + b * by[0];
                a = turned;
            }
            const want = a * a * u_power + b * b * w_power;
            const gain = if (want > 1e-20) @sqrt(want / @max(want + 2.0 * a * b * cross, want / (HAND_OVER_UP * HAND_OVER_UP))) else 1.0;
            const sum = u * @as(@Vector(2, f64), @splat(a * gain)) + w * @as(@Vector(2, f64), @splat(b * gain));
            io[0][i] = @floatCast(sum[0]);
            io[1][i] = @floatCast(sum[1]);
        }
        self.fade_powers = .{ u_power, w_power, cross };
        self.fade_at += @floatFromInt(yul.len);
    }

    /// The carrier's analysis back to rest, once its frame has been silent
    /// for a whole frame; the modulator's side, the synthesis and the hop
    /// clock go on. The note after a silence then starts as the first note
    /// after a reset does: unwhitened and matched sample by sample until its
    /// frame is full, its gain measured from its own frame.
    ///
    /// Without it the note after 0.4 s of silence came 2.45 dB over in its
    /// first period and 2.8 dB under in its second (the chain at 44.1 kHz,
    /// a release of 5 ms; Clear alone on the chain's carrier the same, so
    /// it is Clear's): its first hops ran on the gain held from the note
    /// before (34.7) and on that note's whitening; from its third hop the
    /// gain was measured over a frame that held 3 of 8 hops of the note,
    /// whose onset the old whitening left as residual, 19.1, and only rose
    /// by RISE_DB a hop from there (29.7 after 14 hops). The carrier was
    /// exactly 0 in the silence: no release tail was involved.
    fn restart_carrier(self: *Self) void {
        self.early = false;
        self.early_sides = @splat(0.0);
        self.early_rough = 0.0;
        self.rest_power = 0.0;
        self.rest_keep = 0.0;
        @memset(&self.car_hist, 0.0);
        self.raw_hist = [_][FRAME_MAX]f32{.{0.0} ** FRAME_MAX} ** 2;
        @memset(&self.car_pitch_hist, 0.0);
        self.heard = 0;
        self.car_pitch_lp = .{ .{ 0.0, 0.0 }, .{ 0.0, 0.0 } };
        self.car_period = 0.0;
        self.note_period = 0.0;
        self.strike_over = std.math.inf(f64);
        self.rise_over = std.math.inf(f64);
        self.rise_hops = 0;
        self.last_period = 0.0;
        self.span_whole = false;
        self.car_pre = 0.0;
        self.kc_from = .{0.0} ** CAR_ORDER;
        self.kc_to = .{0.0} ** CAR_ORDER;
        self.fir_state = [_][CAR_ORDER]f32{.{0.0} ** CAR_ORDER} ** 2;
        self.res_hist = [_][FRAME_MAX]f32{.{0.0} ** FRAME_MAX} ** 2;
        self.norm_from = .{ 0.0, 0.0 };
        self.norm_to = .{ 0.0, 0.0 };
        self.mod_ring = .{0.0} ** (FRAME_MAX / BLOCK);
        self.exc_ring = .{0.0} ** (FRAME_MAX / BLOCK);
        self.out_ring = .{0.0} ** (FRAME_MAX / BLOCK);
        self.agc = 1.0;
        self.agc_from = 1.0;
        self.model = 0.0;
        self.held_model = 0.0;
        self.offs = @splat(0.0);
        self.stood_off = 0.0;
        self.moving = 0.0;
        self.moving_left = 0;
        self.held_on = false;
        self.held_age = 0;
        self.model_from = 1.0;
        self.trim = 1.0;
        self.agc_settled = false;
        self.car_level_from = 0.0;
        self.car_level_to = 0.0;
        self.car_ring = .{0.0} ** (FRAME_MAX / BLOCK);
        self.gain_from = .{ 0.0, 0.0 };
        self.gain_to = .{ 0.0, 0.0 };
        self.gain_hold = .{ 0.0, 0.0 };
        self.bare_gain = @splat(1.0 / MOD_REF);
        self.no_tone();
        self.car_peak = 0.0;
        self.whitened_hops = 0;
        self.hop_settled = false;
        self.valid_hops = 0;
        self.onset = self.no_onset();
        self.end_handover();
    }

    /// The match of an onset, before its first sample.
    fn no_onset(self: *const Self) OnsetMatch {
        return .{ .level = self.voice_level, .pulses = self.early, .ms = 1000.0 / @as(f64, self.rate), .keep = @exp(-1.0 / (OnsetMatch.FORGET * @as(f64, self.rate))) };
    }

    /// No handover, and the note's samples count from 0 again.
    fn end_handover(self: *Self) void {
        self.since = 0;
        self.fade_len = 0.0;
        self.fade_at = 0.0;
        self.fade_powers = .{ 0.0, 0.0, 0.0 };
        self.u_agc = 1.0;
        self.u_iir = [_][ORDER]f32{.{0.0} ** ORDER} ** 2;
    }

    /// The unwhitened branch's match, at a hop's end before the whitening
    /// and through the handover: the synthesis of the next hop (km_to,
    /// gm_to, from rest) over the carrier as it came since the onset (a
    /// frame and two hops at most), against the modulator times that carrier. The hop
    /// then adds sample by sample. Summed since the onset through the
    /// synthesis of each hop as it ran, the match lagged the synthesis'
    /// gain on the low partials, which with noise as the modulator moves by
    /// +-3 dB from hop to hop: a C2's first period came 1.2 to 2 dB over.
    /// The ratio does not depend on the excitation's gain (both sums go
    /// with its square), so the carrier at each side's last gain unwhitened.
    fn shadow_match(self: *Self, lattice: *const Synthesis.S) void {
        const len = @min(self.since, self.frame + 2 * BLOCK, FRAME_MAX);
        if (len == 0) return;
        const from = if (self.early) &self.early_hist else &self.raw_hist;
        copy_last(self.work[0..len], &from[0], self.hist_at);
        copy_last(self.scratch[0..len], &from[1], self.hist_at);
        if (!self.early) for (self.work[0..len], self.scratch[0..len]) |*l, *right| {
            l.* *= self.bare_gain[0];
            right.* *= self.bare_gain[1];
        };
        var powers: [2][FRAME_MAX]f32 = undefined;
        lattice_powers(lattice, self.work[0..len], self.scratch[0..len], &.{ powers[0][0..len], powers[1][0..len] });
        var onset = self.no_onset();
        const start = self.hist_at + FRAME_MAX - len;
        const lead = len % OnsetMatch.SUM;
        for (self.work[0..lead], self.scratch[0..lead], powers[0][0..lead], powers[1][0..lead], start..) |l, right, yl, yr, at| {
            const m: f64 = self.mod_raw[at % FRAME_MAX];
            const own = self.raw_hist[0][at % FRAME_MAX];
            const other = self.raw_hist[1][at % FRAME_MAX];
            const both: OnsetMatch.Sides = @splat(0.5 / (MOD_REF * MOD_REF) * (@as(f64, own) * own + @as(f64, other) * other));
            _ = onset.gain(m * m, if (self.early) both else squares(l, right), .{ yl, yr });
        }
        var i = lead;
        while (i < len) : (i += OnsetMatch.SUM) {
            // From here to the hop's end whole sums: none wraps in the ring.
            const V = @Vector(OnsetMatch.SUM, f32);
            const m: V = self.mod_raw[(start + i) % FRAME_MAX ..][0..OnsetMatch.SUM].*;
            const l: V = self.work[i..][0..OnsetMatch.SUM].*;
            const right: V = self.scratch[i..][0..OnsetMatch.SUM].*;
            const yl: V = powers[0][i..][0..OnsetMatch.SUM].*;
            const yr: V = powers[1][i..][0..OnsetMatch.SUM].*;
            const mm = m * m;
            if (self.early) {
                const own: V = self.raw_hist[0][(start + i) % FRAME_MAX ..][0..OnsetMatch.SUM].*;
                const other: V = self.raw_hist[1][(start + i) % FRAME_MAX ..][0..OnsetMatch.SUM].*;
                const asked = @as(V, @splat(0.5 / (MOD_REF * MOD_REF))) * (own * own + other * other);
                const out = OnsetMatch.Sides{ @reduce(.Add, yl), @reduce(.Add, yr) };
                _ = onset.gain_of(OnsetMatch.SUM, @reduce(.Add, mm), @splat(@reduce(.Add, asked)), out, @splat(@reduce(.Add, mm * asked)));
                continue;
            }
            _ = onset.gain_of(
                OnsetMatch.SUM,
                @reduce(.Add, mm),
                .{ @reduce(.Add, l * l), @reduce(.Add, right * right) },
                .{ @reduce(.Add, yl), @reduce(.Add, yr) },
                .{ @reduce(.Add, mm * l * l), @reduce(.Add, mm * right * right) },
            );
        }
        self.onset = onset;
    }

    /// How far the voice's lattice is from where it stood a frame ago: the
    /// squares of the steps of its log areas.
    fn voice_moved(self: *const Self) f32 {
        const rings = @max(1, self.frame / BLOCK);
        const at = self.blocks % rings;
        var sum: f32 = 0.0;
        for (self.voice_past[at], self.voice_past[(at + 1) % rings]) |now, then| sum += (now - then) * (now - then);
        return sum;
    }

    /// The whitened branch as a held note's would be: the whitened carrier of
    /// the last whole periods goes round and round through the synthesis it
    /// goes into, until that rings as it will. From there come its match to
    /// the modulator and, where it begins, what it rings on with. Over the
    /// note since its onset instead, the first samples outweighed the rest
    /// (what a sine leaves there is a hundred times what it leaves later)
    /// and the resonances were not up yet: 5 to 12 dB over. `first`: from
    /// rest, and ending where the hop ends; else it goes on from the last
    /// time. False where there is nothing to match.
    fn held_match(self: *Self, lattice: *const Synthesis.S, span: usize, first: bool) bool {
        const S = Synthesis.S;
        const steps = (span + S.STEP - 1) / S.STEP;
        // As long as the hops since the last time: as much sound as at 48 kHz.
        const passed = (self.held_age + 1) * BLOCK;
        const ring = ((if (first) self.frame else passed) + S.STEP - 1) / S.STEP;
        const goes = (ring + steps) * S.STEP;
        if (first) self.held_state = [_]S.States{.{0.0} ** (S.ROWS - S.STEP)} ** 2;
        const from = if (first) (span - goes % span) % span else (self.held_past % span + span - passed % span) % span;
        self.held_past = (from + goes) % span;
        const mod = power_of_last(&self.mod_raw, self.hist_at, span);
        copy_last(self.work[0..span], &self.res_hist[0], self.hist_at);
        copy_last(self.scratch[0..span], &self.res_hist[1], self.hist_at);
        var want: f64 = 0.0;
        var out: f64 = 0.0;
        for ([2][]const f32{ self.work[0..span], self.scratch[0..span] }, self.gain_to, &self.held_state) |side, gain, *state| {
            const power = @as(f64, gain) * gain;
            want += power * power_of(side);
            out += power * lattice_power_held(lattice, side, from, ring, steps, state);
        }
        want *= mod / @as(f64, @floatFromInt(span));
        const quiet = 1e-12 * @as(f64, @floatFromInt(span));
        if (want < quiet or out < quiet) return false;
        self.held_model = @floatCast(@sqrt(want / out));
        return true;
    }

    /// The samples the gain is measured over: the fewest whole periods of
    /// the carrier that span a frame, or the frame without a pitch.
    /// And, once two whole periods have sounded, the periods all inside the
    /// sound: at a note's start the frame reached back before it, and the
    /// whole periods counted from now held 1.3 periods of the note and one
    /// pulse (the gain of a C2 at 36.4 where 31.3 was right, its second
    /// period 2.4 dB over). Silence in the span weighs nothing; a part of a
    /// period does. The sound counted from its first whole hop.
    fn gain_span(self: *Self) usize {
        const frame_f: f64 = @floatFromInt(self.frame);
        const most: f64 = @floatFromInt(FRAME_MAX - 2 * BLOCK);
        self.span_whole = false;
        if (self.car_period <= 0.0) return self.frame;
        const periods = @max(1.0, @ceil(frame_f / self.car_period - 0.05));
        var span = @round(periods * self.car_period);
        if (span > most) span = @max(frame_f, @round(@floor(most / self.car_period) * self.car_period));
        const sound: f64 = @floatFromInt(@as(u64, self.sounding_hops -| 1) * BLOCK);
        const inside = @floor(sound / self.car_period);
        // From two: one period of the note is its attack, whose first pulse
        // is weak, and the period read from it is short (714 and 651 where
        // 734 and 674 were right): over it the gain of a C2 was 36.4 where
        // 31.3 was right, over a period that missed the pulse 171.
        self.span_whole = inside >= 2.0;
        if (self.span_whole) span = @min(span, @round(inside * self.car_period));
        if (!self.span_whole and sound - BLOCK >= self.car_period) {
            // A low note's onset where it outweighs all that came after it:
            // a sine leaves a hundred times as much in its first samples as
            // later, and a gain over both was 19 dB short for 50 ms (C2).
            // A saw's later pulses are as strong as its first: it keeps the
            // span it has.
            const period: usize = @intFromFloat(@round(self.car_period));
            var late: f64 = 0.0;
            var whole: f64 = 0.0;
            for (0..@intFromFloat(span)) |ago| {
                const i = (self.hist_at + FRAME_MAX - 1 - ago) % FRAME_MAX;
                const p = @as(f64, self.res_hist[0][i] * self.res_hist[0][i]) + self.res_hist[1][i] * self.res_hist[1][i];
                whole += p;
                // And a little more, for a period read short: a saw's pulse
                // is in there either way.
                if (ago < period + BLOCK / 2) late += p;
            }
            if (self.tone or late < ONSET_SHARE * whole) {
                self.span_whole = true;
                return period;
            }
        }
        return @intFromFloat(span);
    }

    /// The carrier's period in samples, from its normalised autocorrelation
    /// over the history (low-passed at 1 kHz, every DEC-th sample), 25 Hz
    /// to 1 kHz (from 47 Hz at 96 kHz, where the history is half as long);
    /// 0 where it has none (a peak under 0.5).
    fn find_car_period(self: *Self) f64 {
        self.car_repeats = 0.0;
        const nd = PITCH_MAX;
        var xd: [PITCH_MAX]f32 = undefined;
        for (0..nd) |i| xd[i] = self.car_pitch_hist[(self.pitch_at + i) % PITCH_MAX];
        const fs_d: f64 = @as(f64, self.rate) / @as(f64, DEC);
        const lo: usize = @max(2, @as(usize, @intFromFloat(fs_d / 1000.0)));
        const hi: usize = @min(nd / 2, @as(usize, @intFromFloat(@ceil(fs_d / 25.0))));
        var cs: [PITCH_MAX + 1]f64 = undefined;
        cs[0] = 0.0;
        for (0..nd) |n| cs[n + 1] = cs[n] + @as(f64, xd[n]) * xd[n];
        if (cs[nd] < 1e-12) return 0.0;
        var nacf: [PITCH_MAX]f64 = .{0.0} ** PITCH_MAX;
        // A sample kept every DEC, and the one the hop's start may fall in.
        const from = nd -| (self.heard / DEC + 1);
        for (lo..hi + 1) |tau| {
            const acc = lag_product(xd[0..nd], tau, from);
            nacf[tau] = acc / @sqrt((cs[nd] - cs[tau]) * cs[nd - tau] + 1e-30);
        }
        var top: f64 = 0.0;
        for (lo + 1..hi) |t| {
            if (nacf[t] > nacf[t - 1] and nacf[t] >= nacf[t + 1]) top = @max(top, nacf[t]);
        }
        if (top < 0.5) return 0.0;
        self.car_repeats = top;
        for (lo + 1..hi) |t| {
            if (!(nacf[t] > nacf[t - 1] and nacf[t] >= nacf[t + 1] and nacf[t] >= 0.9 * top)) continue;
            const den = nacf[t - 1] - 2.0 * nacf[t] + nacf[t + 1];
            const d = if (den != 0.0) 0.5 * (nacf[t - 1] - nacf[t + 1]) / den else 0.0;
            return (@as(f64, @floatFromInt(t)) + d) * @as(f64, DEC);
        }
        return 0.0;
    }

    /// How far back a hop of the held note is looked for: a period, or as
    /// many whole ones as lead out of the last two hops. Within them a new
    /// note was held against itself.
    fn hop_ago(self: *const Self) usize {
        const near: f64 = 2 * BLOCK + BLOCK / 4;
        return @intFromFloat(@round(self.note_period * @max(1.0, @ceil(near / self.note_period))));
    }

    /// The carrier's power over a hop, whole periods before the one that ends
    /// (`hop_ago`): the most and the least of it, up to a quarter of a hop to
    /// either side for a pitch that glides. Nothing without a period.
    fn power_a_period_ago(self: *const Self, ahead: usize) struct { most: f64, least: f64 } {
        if (self.note_period == 0.0) return .{ .most = 0.0, .least = 0.0 };
        const period = self.hop_ago();
        const spare: usize = BLOCK / 4;
        // Its parts: what comes in, what all three places share, and what goes out.
        const start = @min(period + BLOCK + spare - ahead, FRAME_MAX);
        const parts = [_]usize{ spare, spare, BLOCK - 2 * spare, spare, spare };
        var p = [_]f64{0.0} ** parts.len;
        var ago = start;
        for (parts, &p) |len, *sum| {
            const n = @min(len, ago);
            for (0..n) |i| {
                const at = (self.hist_at + FRAME_MAX - ago + i) % FRAME_MAX;
                for (&self.raw_hist) |*side| sum.* += 0.5 * @as(f64, side[at]) * side[at];
            }
            ago -= n;
        }
        const early = p[0] + p[1] + p[2];
        const middle = p[1] + p[2] + p[3];
        const later = p[2] + p[3] + p[4];
        return .{ .most = p[0] + p[1] + p[2] + p[3] + p[4], .least = @min(early, middle, later) };
    }

    fn no_tone(self: *Self) void {
        self.tone = false;
        self.back = 0.0;
        self.back_from = 0.0;
        self.scale_from = 1.0;
        self.scale_to = 1.0;
        self.scale_step = 1.0;
        self.whole_from = @splat(0.0);
        self.whole_to = @splat(0.0);
        self.whole_state = @splat(@splat(0.0));
        self.whole_out = @splat(@splat(0.0));
        self.tone_hops = 0;
        self.tone_ago = 0;
        self.unforetold = TONE;
    }

    /// `unforetold` of a hop of both sides, the greater.
    fn new_in(self: *const Self, left: *const [BLOCK]f32, right: *const [BLOCK]f32) f64 {
        const apart: usize = if (self.rate > 72000.0) 2 else 1;
        return @max(unforetold(left, apart), unforetold(right, apart));
    }

    /// At a hop's end, its coefficients in `kc_to`: whether the carrier is a
    /// tone, and how far the whitening is taken back for one. `bends`: where a
    /// note is let go or begins, which is no tone and tells of none.
    fn follow_tone(self: *Self, ac: *const Analysis, whiten: bool, fresh: bool, bends: bool, frame: u32) void {
        if (self.sounding_hops > 0) {
            const new = self.new_in(&self.whole_out[0], &self.whole_out[1]);
            self.unforetold += (new - self.unforetold) / @as(f64, @floatFromInt(frame));
            self.tone_hops = if (new < TONE) self.tone_hops +| 1 else 0;
            self.tone_ago = if (self.tone_hops >= frame or bends) 0 else self.tone_ago +| 1;
        }
        if (!whiten) return;
        const flat = self.settings.flatten >= TONE_FLATTEN;
        const was = self.tone;
        const before = self.back;
        if (fresh) {
            // The note's first whitened frame tells.
            self.tone = flat;
            for (0..frame) |ago| {
                const at = (self.hist_at + FRAME_MAX - (ago + 1) * BLOCK) % FRAME_MAX;
                self.tone = self.tone and self.new_in(self.res_hist[0][at..][0..BLOCK], self.res_hist[1][at..][0..BLOCK]) < TONE;
            }
            self.tone_ago = 0;
            self.back = if (self.tone) 1.0 else 0.0;
        } else {
            // One no longer after two frames without one of tone: a bend is
            // out of the lattice within a hop or two. To become one takes
            // two as well: between two pulses of a saw at A0 there is one.
            self.tone = flat and (if (was) self.tone_ago < 2 * frame else self.tone_hops >= 2 * frame);
            if (self.tone != was) {
                const away = @min(1.0, @abs(10.0 * @log10(self.unforetold / TONE + 1e-12)) / TONE_CLEAR);
                const glide = TONE_GLIDE_S * std.math.pow(f64, TONE_GLIDE_CLEAR_S / TONE_GLIDE_S, away);
                self.tone_step = @floatCast(BLOCK / (glide * self.rate));
            }
            self.back = std.math.clamp(self.back + (if (self.tone) self.tone_step else -self.tone_step), 0.0, 1.0);
        }
        if (self.tone and !was) self.tone_r = ac.r;
        if (self.back == 0.0 and before == 0.0) return;
        const r = if (self.tone) &self.tone_r else &ac.r;
        const whole = self.taken_back(r, 0.0);
        const now = self.taken_back(r, self.back);
        const left_of = @sqrt(whole.left / now.left);
        if (before == 0.0) {
            self.whole_from = self.kc_from;
            self.whole_state = self.fir_state;
        }
        if (was and !self.tone) self.scale_step = self.scale_to / left_of;
        if (!self.tone) self.scale_step = std.math.pow(f64, self.scale_step, self.back / before);
        self.whole_to = whole.k;
        self.kc_to = now.k;
        self.scale_to = @floatCast(left_of * self.scale_step);
        if (fresh) {
            self.whole_from = self.whole_to;
            self.kc_from = self.kc_to;
            self.scale_from = self.scale_to;
            self.back_from = self.back;
            for (&self.res_hist, &self.raw_hist) |*res, *raw| for (res, raw) |*v, x| {
                v.* = x * self.scale_to;
            };
        }
    }

    /// The whitening's coefficients, taken back by `back`, and the share of
    /// the carrier's power they leave.
    fn taken_back(self: *const Self, r: *const [ORDER + 1]f64, back: f32) struct { k: [CAR_ORDER]f32, left: f64 } {
        var k: [CAR_ORDER]f32 = @splat(0.0);
        if (back >= 1.0) return .{ .k = k, .left = 1.0 };
        var noisy = r.*;
        noisy[0] *= 1.0 + NOISE_CORRECTION * std.math.pow(f64, 10.0, TONE_DECADES * back);
        _ = levinson(&noisy, CAR_ORDER, &k);
        var left: f64 = 1.0;
        for (&k) |*v| {
            v.* *= self.settings.flatten;
            left *= 1.0 - @as(f64, v.*) * v.*;
        }
        return .{ .k = k, .left = left };
    }

    /// The whitened carrier over the history as the coefficients
    /// `kc_to` give it: the carrier as it came, through the lattice from
    /// rest, from its first sample (zeros before it leave the lattice at
    /// rest and give zeros), or, where the history is full, over
    /// all of it (two hops ahead, for its all-pass chain to fill).
    fn whitened_from_history(self: *Self) void {
        const S = Whitening.S;
        const lead = 2 * BLOCK;
        const lattice = Whitening.with(&self.kc_to, self.lambda);
        const back = (self.heard + BLOCK - 1) / BLOCK * BLOCK;
        for (0..2) |ch| {
            var states: S.States = .{0.0} ** (S.ROWS - S.STEP);
            var piece: usize = FRAME_MAX - back;
            while (piece < FRAME_MAX) : (piece += S.STEP) {
                // A hop ends at a whole one, so a step never wraps.
                const at = (self.hist_at + piece) % FRAME_MAX;
                const y = lattice.step(self.raw_hist[ch][at..][0..S.STEP], &states);
                if (piece >= lead) self.res_hist[ch][at..][0..S.STEP].* = y;
            }
            self.fir_state[ch] = states[0..CAR_ORDER].*;
        }
        // The first whitening goes on from where this pass ends, with
        // these coefficients from its first sample: the lattice had run
        // with none, its state was of the carrier as it came, and its
        // coefficients went from none to these along the next hop; the
        // whitened carrier of the note's second period held 1.65 times
        // the power of a held period (+2.3 dB, at its right gain).
        self.kc_from = self.kc_to;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "vocoder clear: the warp at 44.1, 48 and 96 kHz and the warps of a shift of an octave, as the model" {
    try testing.expectApproxEqAbs(@as(f32, 0.5), lambda_for(44100.0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5311), lambda_for(48000.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.7344), lambda_for(96000.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5), lambda_for_shift(0.5, 0.0), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), lambda_for_shift(0.5, 12.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.7143), lambda_for_shift(0.5, -12.0), 1e-4);
}

test "vocoder clear: the whitening lattice and the synthesis lattice with the same coefficients give the signal back" {
    var k: [ORDER]f32 = undefined;
    for (&k, 0..) |*v, i| v.* = 0.9 * @as(f32, if (i % 2 == 0) -1.0 else 1.0) / @as(f32, @floatFromInt(i + 1));
    var x: [BLOCK]f32 = undefined;
    var e: [BLOCK]f32 = undefined;
    var y: [BLOCK]f32 = undefined;
    var fir: [ORDER]f32 = .{0.0} ** ORDER;
    var iir: [ORDER]f32 = .{0.0} ** ORDER;
    var worst: f32 = 0.0;
    var seed: u32 = 3;
    for (0..20) |_| {
        for (&x) |*v| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            v.* = (@as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0) * 0.25;
        }
        lattice_fir(&x, &e, &k, &k, 0.5, &fir);
        lattice_iir(&e, &y, &k, &k, 1.0, 1.0, 0.5, &iir);
        for (x, y) |a, b| worst = @max(worst, @abs(a - b));
    }
    try testing.expect(worst < 2e-4);
}

test "vocoder clear: a sine as modulator lets the carrier through near it; silence gives silence" {
    var v = ClearVocoder.init(44100.0, try dispersion.for_rate(44100.0));
    v.configure(.{ .sibilance = 0.0 });
    var l: [BLOCK]f32 = undefined;
    var r: [BLOCK]f32 = undefined;
    var m: [BLOCK]f32 = undefined;
    var out: [BLOCK * 344]f32 = undefined;
    var seed: u32 = 11;
    var n: usize = 0;
    var at: usize = 0;
    while (at < out.len) : (at += BLOCK) {
        for (&l, &r, &m, 0..) |*a, *b, *c, i| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            const w = @as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0;
            a.* = w;
            b.* = w;
            // A vowel-like modulator: 1 kHz and a little 2 kHz.
            const t = @as(f64, @floatFromInt(n + i)) / 44100.0;
            c.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * 1000.0 * t) + 0.05 * @sin(2.0 * std.math.pi * 2000.0 * t));
        }
        n += BLOCK;
        v.process(&l, &r, &m);
        @memcpy(out[at..][0..BLOCK], &l);
    }
    const level = struct {
        fn level_at(x: []const f32, hz: f64) f64 {
            var re: f64 = 0.0;
            var im: f64 = 0.0;
            for (x, 0..) |s, i| {
                const ph = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 44100.0;
                re += s * @cos(ph);
                im -= s * @sin(ph);
            }
            return @sqrt(re * re + im * im);
        }
    }.level_at;
    var near: f64 = 0.0;
    var far: f64 = 0.0;
    var f: f64 = 900.0;
    while (f <= 1100.0) : (f += 20.0) near += level(out[22050..], f);
    f = 5900.0;
    while (f <= 6100.0) : (f += 20.0) far += level(out[22050..], f);
    try testing.expect(20.0 * std.math.log10(near / far) > 20.0);
    var quiet = ClearVocoder.init(44100.0, try dispersion.for_rate(44100.0));
    var peak: f32 = 0.0;
    for (0..100) |_| {
        for (&l, &r) |*a, *b| {
            a.* = 0.5;
            b.* = -0.5;
        }
        @memset(&m, 0.0);
        quiet.process(&l, &r, &m);
        for (l) |x| peak = @max(peak, @abs(x));
    }
    try testing.expect(peak < 1e-4);
}

test "vocoder clear: a modulator at its nominal level gives the carrier's level back, and a carrier 20 dB down gives 20 dB down" {
    // Carrier and modulator noise under 5 kHz (a one-pole low-pass, twice),
    // as a synth's sound and a voice have their power: white noise to 24 kHz
    // has half of it above the bank's 12 kHz. Each brought to its RMS.
    const alloc = testing.allocator;
    const total = 600 * BLOCK;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    var seed: u32 = 7;
    const lp: f32 = @exp(-2.0 * std.math.pi * 5000.0 / 48000.0);
    for ([2][]f32{ car, modl }) |buf| {
        var z = [2]f32{ 0.0, 0.0 };
        var p: f64 = 0.0;
        for (buf) |*x| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            z[0] = lp * z[0] + (1.0 - lp) * (@as(f32, @floatFromInt(seed)) / 4294967296.0 * 2.0 - 1.0);
            z[1] = lp * z[1] + (1.0 - lp) * z[0];
            x.* = z[1];
            p += @as(f64, x.*) * x.*;
        }
        const g: f32 = @floatCast(1.0 / @sqrt(p / @as(f64, @floatFromInt(buf.len))));
        for (buf) |*x| x.* *= g;
    }
    for (modl) |*x| x.* *= MOD_REF;
    var levels: [2]f64 = undefined;
    for ([_]f32{ 0.1, 0.01 }, 0..) |car_rms, which| {
        const v = try alloc.create(ClearVocoder);
        defer alloc.destroy(v);
        v.init_in(48000.0, try dispersion.for_rate(48000.0));
        v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
        var power: f64 = 0.0;
        var count: usize = 0;
        for (0..600) |b| {
            var l: [BLOCK]f32 = undefined;
            var r: [BLOCK]f32 = undefined;
            for (&l, &r, car[b * BLOCK ..][0..BLOCK]) |*a, *c, x| {
                a.* = x * car_rms;
                c.* = a.*;
            }
            v.process(&l, &r, modl[b * BLOCK ..][0..BLOCK]);
            if (b >= 200) {
                for (l) |x| power += @as(f64, x) * x;
                count += BLOCK;
            }
        }
        levels[which] = 20.0 * std.math.log10(@sqrt(power / @as(f64, @floatFromInt(count))) / car_rms);
    }
    std.debug.print("\n[WP-451] clear: output against the carrier {d:.2} dB, 20 dB down {d:.2} dB\n", .{ levels[0], levels[1] });
    try testing.expect(@abs(levels[0]) < 1.5);
    try testing.expect(@abs(levels[1] - levels[0]) < 0.5);
}

/// Noise of RMS `rms` (xorshift, uniform), and a saw on `hz` at `rms`.
fn test_noise(seed: *u32, rms: f32) f32 {
    seed.* ^= seed.* << 13;
    seed.* ^= seed.* >> 17;
    seed.* ^= seed.* << 5;
    return (@as(f32, @floatFromInt(seed.*)) / 4294967296.0 * 2.0 - 1.0) * rms * @sqrt(3.0);
}

fn test_run(v: *ClearVocoder, car: []const f32, modl: []const f32, out: []f32, pieces: ?*u32) void {
    var at: usize = 0;
    while (at < car.len) {
        var len: usize = BLOCK;
        if (pieces) |p| len = 1 + @as(usize, @intCast(p.* % BLOCK));
        if (pieces) |p| p.* = p.* *% 1103515245 +% 12345;
        len = @min(len, car.len - at);
        var l: [BLOCK]f32 = undefined;
        var r: [BLOCK]f32 = undefined;
        @memcpy(l[0..len], car[at..][0..len]);
        @memcpy(r[0..len], car[at..][0..len]);
        v.process(l[0..len], r[0..len], modl[at..][0..len]);
        @memcpy(out[at..][0..len], l[0..len]);
        at += len;
    }
}

test "vocoder clear: under a held saw at C1 and C2 the gain stands within 0.5 dB from hop to hop, whichever pulses the frame holds (WP-451)" {
    // Measured over a frame of whole hops, the gain swung between 28 and 38
    // (2.6 dB, 3.4 at 44.1 kHz): a frame holds 1.4 periods at C2, one pulse
    // or two, and 0.7 at C1.
    const alloc = testing.allocator;
    const total = 48000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    for ([_]f32{ 32.703, 65.406 }) |f0| {
        var seed: u32 = 17;
        for (car, modl, 0..) |*c, *m, i| {
            const t = @as(f32, @floatFromInt(i)) / 48000.0;
            var x: f32 = 0.0;
            var k: f32 = 1.0;
            while (k * f0 < 20000.0) : (k += 1.0) x -= @sin(2.0 * std.math.pi * k * f0 * t) / k;
            c.* = x * (2.0 / std.math.pi) * 0.1 * @sqrt(3.0);
            m.* = test_noise(&seed, MOD_REF);
        }
        v.init_in(48000.0, try dispersion.for_rate(48000.0));
        v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
        var lo: f32 = std.math.inf(f32);
        var hi: f32 = 0.0;
        var at: usize = 0;
        while (at < total) : (at += BLOCK) {
            var l: [BLOCK]f32 = undefined;
            var r: [BLOCK]f32 = undefined;
            @memcpy(&l, car[at..][0..BLOCK]);
            @memcpy(&r, car[at..][0..BLOCK]);
            v.process(&l, &r, modl[at..][0..BLOCK]);
            // From 0.25 s: the note held, its whitening settled.
            if (at >= 12000) {
                lo = @min(lo, v.gain_to[0]);
                hi = @max(hi, v.gain_to[0]);
            }
        }
        const swing = 20.0 * std.math.log10(hi / lo);
        std.debug.print("\n[WP-451] clear, saw at {d:.1} Hz held: gain from hop to hop {d:.2} to {d:.2} ({d:.2} dB)\n", .{ f0, lo, hi, swing });
        try testing.expect(swing < 0.5);
    }
}

test "vocoder clear: a block split anywhere (at MIDI events) gives the sound of whole blocks, over a note's onset too" {
    const alloc = testing.allocator;
    const total = 48000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const outs = [2][]f32{ try alloc.alloc(f32, total), try alloc.alloc(f32, total) };
    defer for (outs) |o| alloc.free(o);
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    // Noise throughout; and a C2 saw out of silence, its first periods
    // through the handover: a pulse a period, which a window counted in
    // pieces instead of samples lost (the third period 0.8 dB under).
    for ([_][]const u8{ "noise", "a C2 saw out of silence" }, 0..) |what, case| {
        var seed: u32 = 11;
        for (car, modl, 0..) |*c, *m, i| {
            const since: f32 = @as(f32, @floatFromInt(i)) - (9600.0 + 35.0);
            c.* = if (case == 0) test_noise(&seed, 0.1) else if (since < 0.0) 0.0 else 0.3 * (2.0 * @mod(since * 65.406 / 48000.0, 1.0) - 1.0);
            // A modulator with a pitch and an envelope: a saw at 140 Hz, swelling.
            const ph = @mod(@as(f32, @floatFromInt(i)) * 140.0 / 48000.0, 1.0);
            m.* = (2.0 * ph - 1.0) * MOD_REF * (0.5 + 0.5 * @sin(@as(f32, @floatFromInt(i)) * 6.0 / 48000.0));
        }
        for (outs, 0..) |o, which| {
            v.init_in(48000.0, try dispersion.for_rate(48000.0));
            v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
            v.reset();
            var pieces: u32 = 5;
            test_run(v, car, modl, o, if (which == 1) &pieces else null);
        }
        var worst: f32 = 0.0;
        var peak: f32 = 0.0;
        for (outs[0], outs[1]) |a, b| {
            worst = @max(worst, @abs(a - b));
            peak = @max(peak, @abs(a));
        }
        std.debug.print("\n[WP-451] clear: split blocks against whole, {s}: largest difference {d:.7} of a peak {d:.3}\n", .{ what, worst, peak });
        try testing.expect(peak > 0.01);
        try testing.expect(worst < 1e-4 * peak);
    }
}

test "vocoder clear: a saw at C2 as carrier keeps one level from period to period, and a note's onset after silence does not overshoot" {
    const alloc = testing.allocator;
    const total = 72000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    var seed: u32 = 13;
    // The carrier: a saw at C2 (65.41 Hz, a period of 734 samples, longer
    // than a block) from 0.1 to 0.6 s, silence, and again from 0.85 s: the
    // second note is the one played, after the vocoder has heard the voice.
    const onset = 40800;
    for (car, modl, 0..) |*c, *m, i| {
        const ph = @mod(@as(f32, @floatFromInt(i)) * 65.406 / 48000.0, 1.0);
        // Each note with an attack of 5 ms and a release of 5 ms, as the
        // amplifier's envelope gives it at its shortest (a hard step, which
        // no note has, whitened is a click of its own).
        const ramp = 240.0;
        const fi: f32 = @floatFromInt(i);
        const gate: f32 = if (i < 4800) 0.0 else if (i < 28800) @min(1.0, (fi - 4800.0) / ramp) else if (i < 28800 + 240) 1.0 - (fi - 28800.0) / ramp else if (i < onset) 0.0 else @min(1.0, (fi - @as(f32, onset)) / ramp);
        c.* = gate * (2.0 * ph - 1.0) * 0.1 * @sqrt(3.0);
        m.* = test_noise(&seed, MOD_REF);
    }
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
    test_run(v, car, modl, out, null);
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |s| p += @as(f64, s) * s;
            return @sqrt(p / @as(f64, @floatFromInt(x.len)));
        }
    }.f;
    // Steady: the level over each period from 0.15 s into the second note.
    const period = 734;
    const settled = onset + 7200;
    var lo: f64 = 1e9;
    var hi: f64 = 0.0;
    var at: usize = settled;
    while (at + period <= total) : (at += period) {
        const l = rms(out[at..][0..period]);
        lo = @min(lo, l);
        hi = @max(hi, l);
    }
    const steady = rms(out[settled..]);
    // The onset: the loudest period of the first 50 ms against the steady level.
    var first: f64 = 0.0;
    at = onset;
    while (at + period <= onset + 2400) : (at += period) first = @max(first, rms(out[at..][0..period]));
    // The first note after init, and after a reset (as a change of kind in
    // silence makes it): the loudest period of its first 50 ms and the
    // quietest from its second period to 150 ms, against the steady level.
    // It is not whitened until its frame is full, then it is.
    const settled_init = v.agc_settled;
    const again = try alloc.alloc(f32, total);
    defer alloc.free(again);
    v.reset();
    test_run(v, car, modl, again, null);
    var ok = steady > 0.01 and swing_ok(hi, lo) and 20.0 * std.math.log10(first / steady) < 1.0 and settled_init;
    for ([_][]const f32{ out, again }, [_][]const u8{ "after init", "after a reset" }) |o, when| {
        var loud: f64 = 0.0;
        var quiet: f64 = 1e9;
        at = 4800;
        while (at + period <= 4800 + 7200) : (at += period) {
            const l = rms(o[at..][0..period]);
            if (at + period <= 4800 + 2400) loud = @max(loud, l);
            if (at >= 4800 + period) quiet = @min(quiet, l);
        }
        const up = 20.0 * std.math.log10(loud / steady);
        const down = 20.0 * std.math.log10(quiet / steady);
        std.debug.print("\n[WP-451] clear, saw at C2, the first note {s}: loudest period of 50 ms {d:.2} dB, quietest to 150 ms {d:.2} dB", .{ when, up, down });
        ok = ok and up < 1.0 and down > -1.0;
    }
    std.debug.print("\n[WP-451] clear, saw at C2: level from period to period within {d:.2} dB; a note's onset after silence {d:.2} dB against the steady level; the level match set after init: {}\n", .{ 20.0 * std.math.log10(hi / lo), 20.0 * std.math.log10(first / steady), settled_init });
    try testing.expect(ok);
}

test "vocoder clear: the suite's onset take, a note, 0.4 s of silence and the note again, does not overshoot wherever it falls in the hop, the modulator's hops and the saw's phase (WP-451, 6-Onset live)" {
    // The suite heard 1.31 dB live where the engine's test, its note at one
    // place in the hop, read 0.73: live a note falls anywhere. Its take, as
    // it plays and judges it: from rest, a note at 0.2 s, off at 1.2 s (a
    // release of 5 ms), on again at 1.6 s, an attack of 5 ms; the modulator
    // noise at MOD_REF in each hop of 128 samples of its own. From the first
    // sample over a thousandth of the peak (after 1.3 s for the second note),
    // the loudest period of 50 ms against the level from 150 ms on.
    const alloc = testing.allocator;
    const total = 144000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |q| p += @as(f64, q) * q;
            return @sqrt(p / @as(f64, @floatFromInt(x.len))) + 1e-30;
        }
    }.f;
    const period = 734;
    var worst = [2]f64{ -100.0, -100.0 };
    var worst_at: [2][4]usize = .{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } };
    // Every 16th place, and each of the last 15 of the hop: live a note
    // after a silence fell at 127, one sample before a hop's end, which the
    // places every 16 leave out.
    // Nine minutes of sound: in a Debug build, where that takes over ten,
    // the hop's start, the place the first note was worst at and the one the
    // suite found, with all the rest; the 23 places in a Release build.
    const all = comptime blk: {
        var p: [8 + 15]usize = undefined;
        for (0..8) |k| p[k] = k * 16;
        for (0..15) |k| p[8 + k] = 113 + k;
        break :blk p;
    };
    const places: []const usize = if (@import("builtin").mode == .Debug) &.{ 0, 112, 127 } else &all;
    // The release as a line to zero, and as the amplifier's envelope plays
    // it: a factor of exp(-5/240) a sample, to 0 under 1e-4 (envelope.zig),
    // a tail of 80 dB where the carrier is quiet but not silent.
    for (places) |off| for ([_]bool{ false, true }) |expo| {
        for ([_]usize{ 0, 53 }) |mod_phase| {
            for ([_]f32{ 0.0, 0.5 }) |saw_phase| {
                var seed: u32 = 451;
                for (modl[0..mod_phase]) |*m| m.* = test_noise(&seed, MOD_REF);
                var h: usize = mod_phase;
                while (h < total) : (h += 128) {
                    const hop = modl[h..@min(h + 128, total)];
                    var p: f64 = 0.0;
                    for (hop) |*m| {
                        m.* = test_noise(&seed, MOD_REF);
                        p += @as(f64, m.*) * m.*;
                    }
                    const g: f32 = @floatCast(MOD_REF / @sqrt(p / @as(f64, @floatFromInt(hop.len))));
                    for (hop) |*m| m.* *= g;
                }
                const on1 = 9600 + off;
                const off1 = 57600 + off;
                const on2 = 76800 + off;
                const on1_f: f32 = @floatFromInt(on1);
                const off1_f: f32 = @floatFromInt(off1);
                const on2_f: f32 = @floatFromInt(on2);
                for (car, 0..) |*c, i| {
                    const fi: f32 = @floatFromInt(i);
                    const tail: f32 = if (expo) blk: {
                        const e = @exp(-5.0 * (fi - off1_f) / 240.0);
                        break :blk if (e < 1e-4) 0.0 else e;
                    } else if (i < off1 + 240) 1.0 - (fi - off1_f) / 240.0 else 0.0;
                    const gate: f32 = if (i < on1) 0.0 else if (i < off1) @min(1.0, (fi - on1_f) / 240.0) else if (i < on2) tail else @min(1.0, (fi - on2_f) / 240.0);
                    const ph = @mod(saw_phase + fi * 65.406 / 48000.0, 1.0);
                    c.* = gate * (2.0 * ph - 1.0) * 0.1 * @sqrt(3.0);
                }
                v.reset();
                test_run(v, car, modl, out, null);
                var peak: f32 = 0.0;
                for (out) |x| peak = @max(peak, @abs(x));
                const steady = rms(out[on2 + 7200 .. total - period]);
                for ([_]usize{ 0, 62400 }, 0..) |from, k| {
                    var onset: usize = from;
                    while (onset < total and @abs(out[onset]) <= 1e-3 * peak) onset += 1;
                    var loud: f64 = 0.0;
                    var at = onset;
                    while (at + period <= onset + 2400) : (at += period) loud = @max(loud, rms(out[at..][0..period]));
                    const up = 20.0 * std.math.log10(loud / steady);
                    if (up > worst[k]) {
                        worst[k] = up;
                        worst_at[k] = .{ off, mod_phase, @intFromFloat(saw_phase * 100.0), @intFromBool(expo) };
                    }
                }
            }
        }
    };
    std.debug.print("\n[WP-451] clear, the suite's onset take: {d} of {d} places in the hop, {s}", .{ places.len, all.len, @tagName(@import("builtin").mode) });
    for ([_][]const u8{ "the first note from rest", "the note after 0.4 s of silence" }, 0..) |what, k|
        std.debug.print("\n[WP-451] clear, the suite's onset take, {d} places in the hop x 2 of the modulator's hops x 2 phases of the saw, {s}, a release linear or exponential: loudest period of 50 ms {d:.2} dB at worst (at {d} into the hop, modulator hops at {d}, saw phase {d} %, exponential {d})", .{ places.len, what, worst[k], worst_at[k][0], worst_at[k][1], worst_at[k][2], worst_at[k][3] });
    std.debug.print("\n", .{});
    try testing.expect(worst[0] < 1.0 and worst[1] < 1.0);
}

fn swing_ok(hi: f64, lo: f64) bool {
    return 20.0 * std.math.log10(hi / lo) < 1.5;
}

test "vocoder clear: reset under a release's tail (a change of kind as a note fades), then a note: no overshoot (WP-451)" {
    const alloc = testing.allocator;
    const total = 48000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    var seed: u32 = 17;
    // A note that ends at 0.1 s with a release of 50 ms (the amplifier's
    // envelope), the kind changed 10 ms into that release, silence, and the
    // next note at 0.4 s with an attack of 5 ms; the modulator is noise
    // throughout, as in the suite (6-Onset).
    const off_at = 4800;
    const reset_at = off_at + 480;
    const onset = 19200;
    for (car, modl, 0..) |*c, *m, i| {
        const ph = @mod(@as(f32, @floatFromInt(i)) * 65.406 / 48000.0, 1.0);
        const fi: f32 = @floatFromInt(i);
        const gate: f32 = if (i < off_at) 1.0 else if (i < onset) @exp(-(fi - off_at) / (0.05 * 48000.0 / 6.9)) else @min(1.0, (fi - @as(f32, onset)) / 240.0);
        c.* = gate * (2.0 * ph - 1.0) * 0.1 * @sqrt(3.0);
        m.* = test_noise(&seed, MOD_REF);
    }
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
    test_run(v, car[0..reset_at], modl[0..reset_at], out[0..reset_at], null);
    v.reset();
    test_run(v, car[reset_at..], modl[reset_at..], out[reset_at..], null);
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |s| p += @as(f64, s) * s;
            return @sqrt(p / @as(f64, @floatFromInt(x.len)));
        }
    }.f;
    // Each period from what is heard on (the first sample over a thousandth
    // of the peak) against the periods 10 to 18, less the same of the
    // carrier: its attack is not Clear's, and the dispersion brings the
    // sound 2 ms after the note. Cut from the note-on, as this test did,
    // the windows fell between the pulses of the handover: the same onset
    // read 0.9 dB lower.
    const period = 734;
    const Periods = struct {
        fn of(x: []const f32) struct { at: usize, steady: f64, db: [9]f64 } {
            var peak: f32 = 0.0;
            for (x[onset..]) |s| peak = @max(peak, @abs(s));
            var at: usize = onset;
            while (@abs(x[at]) <= 1e-3 * peak) at += 1;
            const steady = rms(x[at + 10 * period ..][0 .. 8 * period]);
            var db: [9]f64 = undefined;
            for (&db, 0..) |*d, k| d.* = 20.0 * std.math.log10(rms(x[at + k * period ..][0..period]) / steady);
            return .{ .at = at, .steady = steady, .db = db };
        }
    };
    const wet = Periods.of(out);
    const dry = Periods.of(car);
    var up: f64 = -1e9;
    var down: f64 = 1e9;
    std.debug.print("\n[WP-451] clear, reset under a release, then a note: heard {d} samples after it, periods less the carrier's", .{wet.at - onset});
    for (wet.db, dry.db, 0..) |w, d, k| {
        std.debug.print(" {d:.2}", .{w - d});
        // 50 ms, and from the second period to 150 ms.
        if ((k + 1) * period <= 2400) up = @max(up, w - d);
        if (k >= 1) down = @min(down, w - d);
    }
    const steady = wet.steady;
    std.debug.print("; loudest of 50 ms {d:.2} dB, quietest to 150 ms {d:.2} dB\n", .{ up, down });
    try testing.expect(steady > 0.01 and up < 1.0 and down > -1.0);
}

test "vocoder clear: the handover hangs on no cut of a block; branches of opposite sign, alike and silent ones stay bounded (WP-451)" {
    // Opposite: the second branch is the first turned round. Alike: the
    // same signal twice, whose power is to stay. Silent: nothing sounds.
    const alloc = testing.allocator;
    const len = 1536;
    const fade = 1468.0;
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    const u = try alloc.alloc(f32, 2 * len);
    defer alloc.free(u);
    const w = try alloc.alloc(f32, 2 * len);
    defer alloc.free(w);
    const whole = try alloc.alloc(f32, 2 * len);
    defer alloc.free(whole);
    const cut = try alloc.alloc(f32, 2 * len);
    defer alloc.free(cut);
    var seed: u32 = 97;
    for ([_]f32{ -1.0, 1.0, 0.0 }, [_][]const u8{ "opposite", "alike", "silent" }) |sign, name| {
        for (u, w) |*a, *b| {
            a.* = if (sign == 0.0) 0.0 else test_noise(&seed, 0.1);
            b.* = sign * a.*;
        }
        var power_in: f64 = 0.0;
        var power_out: f64 = 0.0;
        for ([_]usize{ len, 1, 64, 128, 1024 }) |piece| {
            const out = if (piece == len) whole else cut;
            @memcpy(out, w);
            v.end_handover();
            v.fade_len = fade;
            var at: usize = 0;
            while (at < len) {
                const n = @min(piece, len - at);
                v.hand_over(.{ out[at..][0..n], out[len + at ..][0..n] }, u[at..][0..n], u[len + at ..][0..n]);
                at += n;
            }
            if (piece == len) {
                for (whole, u) |y, x| {
                    power_out += @as(f64, y) * y;
                    power_in += @as(f64, x) * x;
                    // What cos and sin make of two equal signals at most.
                    try testing.expect(@abs(y) <= @sqrt(2.0) * @abs(x) + 1e-9);
                }
            } else try testing.expectEqualSlices(f32, whole, cut);
        }
        const kept = 10.0 * std.math.log10((power_out + 1e-30) / (power_in + 1e-30));
        std.debug.print("\n[WP-451] clear's handover, branches {s}: power out against in {d:.3} dB\n", .{ name, kept });
        if (sign == 1.0) try testing.expectApproxEqAbs(0.0, kept, 0.01);
        if (sign == -1.0) try testing.expect(power_in > 1.0 and kept < 0.0);
        if (sign == 0.0) try testing.expect(power_out == 0.0);
    }
    v.end_handover();
}

test "vocoder clear: the onset of a C2, and of noise, over 24 modulators, places in the hop and phases: each of its first six periods within 0.5 dB of the held note on average (WP-451)" {
    // One noise decides nothing: with another one a period of the onset
    // stands half a decibel elsewhere, and a version that was good in one
    // case was 0.5 dB quiet over all. So the mean over 24 fixed ones, half the bound of a single one
    // (1 dB) and under what is heard as a change of level.
    // The modulator is brought to its level in each hop, as
    // in the suite; each period is cut from what is heard on, against the
    // periods 10 to 16, less the same of the carrier. Noise as the carrier
    // is the other end from the saw: white already, so that both branches
    // of the handover are nearly the same signal.
    const alloc = testing.allocator;
    const period = 734;
    const lead = 1536;
    const total = lead + 128 + 17 * period;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    const periods = struct {
        fn of(x: []const f32, from: usize) [6]f64 {
            const rms = struct {
                fn f(y: []const f32) f64 {
                    var p: f64 = 0.0;
                    for (y) |s| p += @as(f64, s) * s;
                    return @sqrt(p / @as(f64, @floatFromInt(y.len)));
                }
            }.f;
            var peak: f32 = 0.0;
            for (x[from..]) |s| peak = @max(peak, @abs(s));
            var at = from;
            while (@abs(x[at]) <= 1e-3 * peak) at += 1;
            const held = rms(x[at + 10 * period ..][0 .. 6 * period]);
            var db: [6]f64 = undefined;
            for (&db, 0..) |*d, k| d.* = 20.0 * std.math.log10(rms(x[at + k * period ..][0..period]) / held);
            return db;
        }
    }.of;
    var all_ok = true;
    for ([_][]const u8{ "a C2", "noise" }, 0..) |name, kind| {
        var mean: [6]f64 = .{0.0} ** 6;
        var worst: f64 = 0.0;
        var seed: u32 = 2451;
        for (0..24) |case| {
            const onset = lead + (case * 37) % BLOCK;
            const phase = @as(f32, @floatFromInt((case * 7) % 24)) / 24.0;
            for (car, 0..) |*c, i| {
                if (i < onset) {
                    c.* = 0.0;
                    continue;
                }
                const since: f32 = @floatFromInt(i - onset);
                const wave = if (kind == 0) (2.0 * @mod(since * 65.406 / 48000.0 + phase, 1.0) - 1.0) * 0.1 * @sqrt(3.0) else test_noise(&seed, 0.1);
                c.* = @min(1.0, since / 240.0) * wave;
            }
            var h: usize = 0;
            while (h < total) : (h += BLOCK) {
                const hop = modl[h..@min(total, h + BLOCK)];
                var p: f32 = 0.0;
                for (hop) |*m| {
                    m.* = test_noise(&seed, MOD_REF);
                    p += m.* * m.*;
                }
                const g = MOD_REF / @sqrt(p / @as(f32, @floatFromInt(hop.len)));
                for (hop) |*m| m.* *= g;
            }
            v.init_in(48000.0, try dispersion.for_rate(48000.0));
            v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
            v.reset();
            test_run(v, car, modl, out, null);
            const wet = periods(out, onset);
            const dry = periods(car, onset);
            for (&mean, wet, dry) |*m, w, d| {
                m.* += (w - d) / 24.0;
                worst = @max(worst, @abs(w - d));
            }
        }
        std.debug.print("\n[WP-451] clear, 24 onsets of {s}: mean of each period against the held note", .{name});
        for (mean) |m| std.debug.print(" {d:.2}", .{m});
        std.debug.print(" dB; the furthest of one {d:.2} dB\n", .{worst});
        for (mean) |m| all_ok = all_ok and @abs(m) < 0.5;
    }
    try testing.expect(all_ok);
}

test "vocoder clear: a saw at C2 keeps its level, and at the nominal level its peaks stay under the output stage's knee (WP-451)" {
    // Whitened, a low saw is a train of pulses: a carrier at -20 dBFS came
    // out peaking at +8.3 dBFS (crest factor 28 dB), and the output stage
    // held the note down by 3.4 dB. Spread, the pulses alone have 10.3 dB
    // (dispersion.zig); the gains moving from hop to hop with the noise
    // add the rest (measured 13.5 to 13.7 dB). The bound: a sound at the
    // nominal level (-18 dBFS RMS, EBU R68) peaks under the output
    // stage's knee at 0.90, so its crest factor is under 18 + 20 lg 0.9
    // = 17.1 dB, wherever the carrier stands.
    const alloc = testing.allocator;
    const total = 72000;
    const car = try alloc.alloc(f32, total);
    defer alloc.free(car);
    const modl = try alloc.alloc(f32, total);
    defer alloc.free(modl);
    const out = try alloc.alloc(f32, total);
    defer alloc.free(out);
    const rms = struct {
        fn f(x: []const f32) f64 {
            var p: f64 = 0.0;
            for (x) |s| p += @as(f64, s) * s;
            return @sqrt(p / @as(f64, @floatFromInt(x.len))) + 1e-30;
        }
    }.f;
    var seed: u32 = 13;
    const onset = 4800;
    for (car, modl, 0..) |*c, *m, i| {
        const fi: f32 = @floatFromInt(i);
        const gate: f32 = if (i < onset) 0.0 else @min(1.0, (fi - @as(f32, onset)) / 240.0);
        // Partials to 20 kHz, as an oscillator without aliasing gives them.
        const t = (fi - @as(f32, onset)) / 48000.0;
        var s: f32 = 0.0;
        var k: f32 = 1.0;
        while (k * 65.406 < 20000.0) : (k += 1.0) s -= @sin(2.0 * std.math.pi * k * 65.406 * t) / k;
        c.* = gate * s * (2.0 / std.math.pi) * 0.1 * @sqrt(3.0);
        m.* = test_noise(&seed, MOD_REF);
    }
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    v.configure(.{ .formant = 0.0, .sibilance = 0.0, .flatten = 1.0 });
    test_run(v, car, modl, out, null);
    const from = onset + 7200;
    const carrier = rms(car[from..]);
    const level = 20.0 * std.math.log10(rms(out[from..]) / carrier);
    var peak: f32 = 0.0;
    for (out[from..]) |x| peak = @max(peak, @abs(x));
    const peak_db = 20.0 * std.math.log10(@as(f64, peak));
    const crest = peak_db - 20.0 * std.math.log10(rms(out[from..]));
    std.debug.print("\n[WP-451] clear, saw at C2 at -20 dBFS: level against the carrier {d:.2} dB, peak {d:.1} dBFS (crest factor {d:.1} dB)\n", .{ level, peak_db, crest });
    const knee_crest = 18.0 + 20.0 * std.math.log10(@import("output_stage.zig").KNEE);
    try testing.expect(@abs(level) < 1.0 and crest < knee_crest);
}

test "benchmark: clear's cost by part, per hop of 128 at 48 kHz (WP-451)" {
    const alloc = std.testing.allocator;
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    v.* = .{};
    v.init_in(48000.0, try dispersion.for_rate(48000.0));
    v.reset();
    var l: [BLOCK]f32 = undefined;
    var r: [BLOCK]f32 = undefined;
    var m: [BLOCK]f32 = undefined;
    var phase: f32 = 0.0;
    var seed: u32 = 451;
    const fill = struct {
        fn f(a: []f32, b: []f32, c: []f32, ph: *f32, s: *u32) void {
            for (a, b, c) |*x, *y, *z| {
                ph.* = @mod(ph.* + 65.406 / 48000.0, 1.0);
                x.* = 0.3 * (2.0 * ph.* - 1.0);
                y.* = x.*;
                s.* ^= s.* << 13;
                s.* ^= s.* >> 17;
                s.* ^= s.* << 5;
                z.* = 0.2 * (@as(f32, @floatFromInt(s.*)) / 4294967296.0 - 0.5);
            }
        }
    }.f;
    for (0..800) |_| {
        fill(&l, &r, &m, &phase, &seed);
        v.process(&l, &r, &m);
    }
    const rounds: usize = if (@import("builtin").mode == .ReleaseFast) 4000 else 20;
    var t_seg: u64 = 0;
    var t_end: u64 = 0;
    for (0..rounds) |_| {
        fill(&l, &r, &m, &phase, &seed);
        var timer = std.time.Timer.start() catch unreachable;
        v.process(l[0 .. BLOCK - 1], r[0 .. BLOCK - 1], m[0 .. BLOCK - 1]);
        t_seg += timer.lap();
        v.process(l[BLOCK - 1 ..], r[BLOCK - 1 ..], m[BLOCK - 1 ..]);
        t_end += timer.read();
    }
    const frame = v.frame;
    var t_am: u64 = 0;
    var t_ac: u64 = 0;
    var t_cp: u64 = 0;
    var t_pi: u64 = 0;
    var t_sp: u64 = 0;
    var sink: f64 = 0.0;
    for (0..rounds) |_| {
        for (0..frame) |i| v.work[i] = v.mod_hist[(v.hist_at + FRAME_MAX - frame + i) % FRAME_MAX] * v.window[i];
        var timer = std.time.Timer.start() catch unreachable;
        sink += analyse(v.work[0..frame], v.scratch[0..frame], v.lambda, ORDER, v.sigma, v.window_power).power;
        t_am += timer.lap();
        for (0..frame) |i| v.work[i] = v.car_hist[(v.hist_at + FRAME_MAX - frame + i) % FRAME_MAX] * v.window[i];
        _ = timer.lap();
        sink += analyse(v.work[0..frame], v.scratch[0..frame], v.lambda, CAR_ORDER, v.sigma_unvoiced, v.window_power).power;
        t_ac += timer.lap();
        sink += v.find_car_period();
        t_cp += timer.lap();
        v.pitch();
        t_pi += timer.lap();
        sink += @floatFromInt(v.gain_span());
        t_sp += timer.lap();
    }
    std.mem.doNotOptimizeAway(sink);
    const n: u64 = rounds;
    std.debug.print("\n[WP-451] clear by part, ns per hop: segment of 127 {d}, hop end {d}; analysis of the modulator {d}, of the carrier {d}, carrier period {d}, pitch {d}, gain span {d} (frame {d})\n", .{ t_seg / n, t_end / n, t_am / n, t_ac / n, t_cp / n, t_pi / n, t_sp / n, frame });
}

test "vocoder clear: the synthesis' power with standing coefficients is the gliding lattice's (WP-451)" {
    var seed: u32 = 4513;
    var el: [1024]f32 = undefined;
    var er: [1024]f32 = undefined;
    for (&el, &er, 0..) |*l, *r, i| {
        l.* = 2.0 * @mod(@as(f32, @floatFromInt(i)) * 65.406 / 48000.0, 1.0) - 1.0;
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        r.* = @as(f32, @floatFromInt(seed)) / 4294967296.0 - 0.5;
    }
    var k: [ORDER]f32 = undefined;
    for (&k, 0..) |*x, i| x.* = (if (i % 2 == 0) @as(f32, -0.9) else 0.7) / (1.0 + 0.5 * @as(f32, @floatFromInt(i)));
    var yl: [1024]f32 = undefined;
    var yr: [1024]f32 = undefined;
    var state = [_][ORDER]f32{.{0.0} ** ORDER} ** 2;
    lattice_iir2(&el, &er, &yl, &yr, &k, &k, 0.3, 0.3, 0.72, &state);
    var want: f64 = 0.0;
    for (yl, yr) |l, r| want += 0.5 * (@as(f64, l) * l + @as(f64, r) * r);
    var powers: [2][el.len]f32 = undefined;
    const total = struct {
        fn f(l: []const f32, r2: []const f32, kk: *const [ORDER]f32, into: *[2][1024]f32) f64 {
            lattice_powers(&Synthesis.with(kk, 0.3, 0.72), l, r2, &.{ into[0][0..l.len], into[1][0..l.len] });
            var sum: f64 = 0.0;
            for (into[0][0..l.len], into[1][0..l.len]) |a, b| sum += 0.5 * (@as(f64, a) + b);
            return sum;
        }
    }.f;
    const got = total(&el, &er, &k, &powers);
    std.debug.print("\n[WP-451] power of the standing lattice {d:.6}, of the gliding one {d:.6}\n", .{ got, want });
    // A level match to 0.001 dB: a thousandth of the tests' bound of 1 dB.
    try testing.expect(want > 1e-3);
    try testing.expect(@abs(10.0 * std.math.log10(got / want)) < 0.001);
    // Lengths that are no whole number of steps, and a single sample.
    for ([_]usize{ 1, 7, 8, 9, 1021 }) |len| {
        state = [_][ORDER]f32{.{0.0} ** ORDER} ** 2;
        lattice_iir2(el[0..len], er[0..len], yl[0..len], yr[0..len], &k, &k, 0.3, 0.3, 0.72, &state);
        want = 0.0;
        for (yl[0..len], yr[0..len]) |l, r| want += 0.5 * (@as(f64, l) * l + @as(f64, r) * r);
        try testing.expect(want > 1e-5);
        try testing.expect(@abs(10.0 * std.math.log10(total(el[0..len], er[0..len], &k, &powers) / want)) < 0.001);
    }
}

test "vocoder clear: a sine and a chord of sines are foretold by two samples, a pulse train and noise are not; as the sums taken one by one" {
    const W = 2.0 * std.math.pi / 48000.0;
    var seed: u32 = 3;
    const Case = enum { sine, chord, noise, pulses, nothing };
    for (std.enums.values(Case)) |case| for ([_]usize{ 1, 2 }) |apart| {
        var x: [BLOCK]f32 = undefined;
        for (&x, 0..) |*v, i| {
            const n: f64 = @floatFromInt(i);
            v.* = switch (case) {
                .sine => @floatCast(@sin(W * 131.0 * n + 0.3)),
                .chord => @floatCast(@sin(W * 262.0 * n) + @sin(W * 392.0 * n + 1.0)),
                .noise => test_noise(&seed, 0.1),
                .pulses => if (i % 50 == 20) 1.0 else 0.01,
                .nothing => 0.0,
            };
        }
        // Least squares over the pairs, in double precision and in order.
        var s: [6]f64 = @splat(0.0);
        const len = (BLOCK - 2 * apart) / 8 * 8;
        for (0..len) |i| {
            const b: f64 = x[i];
            const a: f64 = x[i + apart];
            const y: f64 = x[i + 2 * apart];
            for (&s, [_]f64{ y * y, y * a, y * b, a * a, a * b, b * b }) |*sum, v| sum.* += v;
        }
        const det = s[3] * s[5] - s[4] * s[4];
        const left = if (det > 0.0) (s[0] - (s[1] * (s[1] * s[5] - s[2] * s[4]) + s[2] * (s[2] * s[3] - s[1] * s[4])) / det) / s[0] else 0.0;
        const got = unforetold(&x, apart);
        std.debug.print("\n[tone] {s}, {d} apart: {e:.3} of its power is new, one by one {e:.3}\n", .{ @tagName(case), apart, got, left });
        try std.testing.expectApproxEqAbs(left, got, 1e-6);
        switch (case) {
            .sine, .chord, .nothing => try std.testing.expect(got < 0.1 * TONE),
            .noise, .pulses => try std.testing.expect(got > 1000.0 * TONE),
        }
    };
}

test "vocoder clear: a note's first whitening and its period read the history from the note's start, and give what all of it gives, bit for bit" {
    const alloc = testing.allocator;
    const both = try alloc.alloc(ClearVocoder, 2);
    defer alloc.free(both);
    for (both) |*v| {
        v.* = .{};
        v.init_in(48000.0, try dispersion.for_rate(48000.0));
        v.reset();
    }
    var seed: u32 = 77;
    var power: f64 = 0.0;
    var whitened = false;
    // Silence, a C2 that starts within a hop, silence for longer than a
    // frame, and the note again.
    for (0..120) |block| {
        var l: [BLOCK]f32 = undefined;
        var m: [BLOCK]f32 = undefined;
        for (&l, &m, 0..) |*x, *z, i| {
            const n = block * BLOCK + i;
            const on = (n >= 1000 and n < 7000) or n >= 10_000;
            x.* = if (on) 0.3 * (2.0 * @mod(@as(f32, @floatFromInt(n)) * 65.406 / 48000.0, 1.0) - 1.0) else 0.0;
            z.* = test_noise(&seed, 0.1);
        }
        var out: [2][2][BLOCK]f32 = undefined;
        for (both, &out) |*v, *o| {
            o.* = .{ l, l };
            v.process(&o[0], &o[1], &m);
        }
        both[1].heard = FRAME_MAX;
        try testing.expectEqualSlices(f32, &out[1][0], &out[0][0]);
        try testing.expectEqualSlices(f32, &out[1][1], &out[0][1]);
        try testing.expect(both[0].heard < FRAME_MAX or block > 30);
        whitened = whitened or both[0].whitened_hops > 0;
        for (out[0][0]) |y| power += @as(f64, y) * y;
    }
    try testing.expect(whitened);
    try testing.expect(power / (120.0 * @as(f64, BLOCK)) > 1e-5);
}

test "benchmark: clear's dearest hop of a note's onset after silence at 48 kHz, the handover's two syntheses and the ring of the whitened carrier included (WP-451)" {
    try dearest_hop_of_an_onset(48000.0, false);
}

test "benchmark: clear's dearest hop of a note's onset after silence at 96 kHz (WP-451)" {
    try dearest_hop_of_an_onset(96000.0, false);
}

test "benchmark: clear's dearest hop of a note struck in the release of the last one at 48 kHz, that one's ring beside it included (WP-451)" {
    try dearest_hop_of_an_onset(48000.0, true);
}

test "benchmark: clear's dearest hop of a note struck in the release of the last one at 96 kHz (WP-451)" {
    try dearest_hop_of_an_onset(96000.0, true);
}

/// Of a note after a silence, or `struck` 60 ms into the release of the last.
fn dearest_hop_of_an_onset(rate: f32, struck: bool) !void {
    const alloc = std.testing.allocator;
    const v = try alloc.create(ClearVocoder);
    defer alloc.destroy(v);
    // C2, whose second period comes after the first whitened hop, and A2,
    // whose two periods are the most that is put through the synthesis
    // again there.
    var over: usize = 0;
    for ([_]f32{ 65.406, 110.0 }) |hz| {
        v.* = .{};
        v.init_in(rate, try dispersion.for_rate(rate));
        v.reset();
        var l: [BLOCK]f32 = undefined;
        var r: [BLOCK]f32 = undefined;
        var m: [BLOCK]f32 = undefined;
        var phase: f32 = 0.0;
        var seed: u32 = 451;
        const fill = struct {
            /// `gate`: of the first sample, and by what it falls from one to
            /// the next; from sample `from` on it is open.
            fn f(a: []f32, b: []f32, c: []f32, ph: *f32, s: *u32, step: f32, gate: *f32, falls: f32, from: usize) void {
                for (a, b, c, 0..) |*x, *y, *z, i| {
                    ph.* = @mod(ph.* + step, 1.0);
                    gate.* = if (i >= from) 1.0 else gate.* * falls;
                    x.* = 0.3 * gate.* * (2.0 * ph.* - 1.0);
                    y.* = x.*;
                    s.* ^= s.* << 13;
                    s.* ^= s.* >> 17;
                    s.* ^= s.* << 5;
                    z.* = 0.2 * (@as(f32, @floatFromInt(s.*)) / 4294967296.0 - 0.5);
                }
            }
        }.f;
        var gate: f32 = 0.0;
        // A release of 50 ms: e^-5 in its time, and the note 10 ms after it.
        const falls: f32 = if (struck) @exp(-5.0 / (0.050 * rate)) else 0.0;
        const between = if (struck) @as(usize, @intFromFloat(0.060 * rate)) / BLOCK else v.frame / BLOCK + 2;
        // A note's onset: silence until the carrier's analysis is back at rest
        // (a frame of silent hops) or a release, then the note, from another
        // sample of its hop each time, through its unwhitened hops,
        // the first whitening and the handover. The dearest hop of each onset.
        const onsets: usize = if (@import("builtin").mode == .ReleaseFast) 200 else 3;
        var dearest: [200]u64 = undefined;
        var during_handover = false;
        var strikes: usize = 0;
        for (0..onsets) |k| {
            for (0..between) |_| {
                fill(&l, &r, &m, &phase, &seed, hz / rate, &gate, falls, BLOCK);
                v.keys(false, false, false);
                v.process(&l, &r, &m);
            }
            const rang = v.ring_left;
            var most: u64 = 0;
            for (0..80) |hop| {
                fill(&l, &r, &m, &phase, &seed, hz / rate, &gate, falls, if (hop == 0) k * 37 % BLOCK else 0);
                v.keys(hop == 0, false, hop > 0);
                var timer = std.time.Timer.start() catch unreachable;
                v.process(&l, &r, &m);
                most = @max(most, timer.read());
                if (v.fade_len > 0.0) during_handover = true;
                if (hop == 1 and v.ring_left > rang) strikes += 1;
            }
            dearest[k] = most;
        }
        // The handover ran: the measurement holds what it is to measure.
        try std.testing.expect(during_handover);
        // The first of all comes after nothing.
        if (struck) try std.testing.expect(strikes + 1 >= onsets);
        std.mem.sort(u64, dearest[0..onsets], {}, std.sort.asc(u64));
        const median = dearest[onsets / 2];
        // Clear's budget per block of 128 (as its steady cost's):
        // the dearest hop of an onset is a block like any other.
        const threshold: u64 = if (@import("builtin").mode == .Debug) 10_000_000 else 100_000;
        std.debug.print("\n[WP-451] clear's dearest hop of an onset {s}, median over {d} onsets at {d:.0} Hz, {d:.0} kHz: {d} ns (the dearest onset {d} ns)\n", .{ if (struck) "in a release" else "after silence", onsets, hz, rate / 1000.0, median, dearest[onsets - 1] });
        if (median >= threshold) over += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), over);
}

test "vocoder clear: after a reset it is what it was at its start, field by field, and the next note is the same one bit for bit" {
    // Put back one by one, what was left of the last note stayed (`rest_power`):
    // the first note after a reset waited up to two frames for it.
    @setEvalBranchQuota(20_000);
    const alloc = std.testing.allocator;
    const used = try alloc.create(ClearVocoder);
    defer alloc.destroy(used);
    const fresh = try alloc.create(ClearVocoder);
    defer alloc.destroy(fresh);
    const Play = struct {
        /// Saws under noise: one held from hop 0 to `off`, let go within 50 ms,
        /// and one struck at hop `again`.
        fn hop(v: *ClearVocoder, b: usize, off: usize, again: usize, out: *[2][BLOCK]f32) void {
            var m: [BLOCK]f32 = undefined;
            for (&out[0], &out[1], &m, b * BLOCK..) |*l, *r, *z, n| {
                const t = @as(f32, @floatFromInt(n)) / v.rate;
                const gone = @as(f32, @floatFromInt(n -| off * BLOCK)) / v.rate;
                var x = @exp(-100.0 * gone) * (2.0 * @mod(261.63 * t, 1.0) - 1.0);
                if (b >= again) x += 2.0 * @mod(65.41 * t, 1.0) - 1.0;
                l.* = 0.3 * x;
                r.* = 0.2 * x;
                z.* = 0.2 * (2.0 * @mod(@sin(@as(f32, @floatFromInt(n % 9973)) * 12.9898) * 437.585, 1.0) - 1.0);
            }
            v.keys(b == 0 or b == again, false, (b > 0 and b < off) or b > again);
            v.process(&out[0], &out[1], &m);
        }
    };
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |rate| {
        const taps = try dispersion.for_rate(rate);
        fresh.init_in(rate, taps);
        // Left in the middle of a held note, of a release, and of a note
        // struck in one, whose last one is still in its frame.
        const second: usize = @intFromFloat(rate / BLOCK);
        const off = second / 4;
        const again = off + second / 25;
        for ([_]usize{ off - 1, off + second / 50, again + 2, again + second / 50, again + second / 10 }) |until| {
            used.init_in(rate, taps);
            var out: [2][BLOCK]f32 = undefined;
            for (0..until) |b| Play.hop(used, b, off, again, &out);
            if (until == again + 2) try std.testing.expect(used.rest_power > 0.0);
            used.reset();
            inline for (@typeInfo(ClearVocoder).@"struct".fields) |field| {
                // Written before they are read, and `window` past the frame.
                const free = comptime for ([_][]const u8{ "work", "scratch", "held_state", "window" }) |name| {
                    if (std.mem.eql(u8, name, field.name)) break true;
                } else false;
                if (!free and !std.meta.eql(@field(used, field.name), @field(fresh, field.name))) {
                    std.debug.print("\n[reset] {d:.0} Hz, after {d} hops: {s} is not what it was\n", .{ rate, until, field.name });
                    return error.TestUnexpectedResult;
                }
            }
        }
        // And what they play then.
        for (0..second / 2) |b| {
            var x: [2][BLOCK]f32 = undefined;
            var y: [2][BLOCK]f32 = undefined;
            Play.hop(used, b, off, again, &x);
            Play.hop(fresh, b, off, again, &y);
            try std.testing.expectEqualSlices(u32, @as(*const [2 * BLOCK]u32, @ptrCast(&y)), @as(*const [2 * BLOCK]u32, @ptrCast(&x)));
        }
    }
}

test "vocoder clear: the warped autocorrelation as a wavefront gives the numbers of the lag-by-lag passes, bit for bit" {
    const reference = struct {
        fn f(xw: []const f32, scratch: []f32, lambda: f32, p: usize, r: *[ORDER + 1]f64) void {
            var acc: f64 = 0.0;
            for (xw) |v| acc += @as(f64, v) * v;
            r[0] = acc;
            @memcpy(scratch, xw);
            var lag: usize = 1;
            while (lag <= p) : (lag += 1) {
                var u_prev: f32 = 0.0;
                var v_prev: f32 = 0.0;
                acc = 0.0;
                for (scratch, xw) |*s, x| {
                    const v = s.*;
                    const u = lambda * (u_prev - v) + v_prev;
                    s.* = u;
                    acc += @as(f64, x) * u;
                    u_prev = u;
                    v_prev = v;
                }
                r[lag] = acc;
            }
        }
    }.f;
    var x: [1114]f32 = undefined;
    var scratch: [1114]f32 = undefined;
    var seed: u32 = 7;
    for (&x, 0..) |*v, i| v.* = test_noise(&seed, 0.3) + 0.2 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    for ([_]usize{ 1, CAR_ORDER, ORDER }) |p| {
        for ([_]f32{ 0.0, 0.5, 0.7564 }) |lambda| {
            var a: [ORDER + 1]f64 = undefined;
            var b: [ORDER + 1]f64 = undefined;
            reference(&x, &scratch, lambda, p, &a);
            warped_autocorrelation(&x, lambda, p, &b);
            for (0..p + 1) |k| try testing.expectEqual(a[k], b[k]);
        }
    }
}

test "vocoder clear: both channels through the lattices at once give each channel's numbers alone, bit for bit" {
    var seed: u32 = 99;
    var xl: [BLOCK]f32 = undefined;
    var xr: [BLOCK]f32 = undefined;
    for (&xl, &xr) |*a, *b| {
        a.* = test_noise(&seed, 0.3);
        b.* = test_noise(&seed, 0.1);
    }
    var kc0: [CAR_ORDER]f32 = undefined;
    var kc1: [CAR_ORDER]f32 = undefined;
    var km0: [ORDER]f32 = undefined;
    var km1: [ORDER]f32 = undefined;
    for (&kc0, &kc1) |*a, *b| {
        a.* = 0.8 * test_noise(&seed, 0.5);
        b.* = 0.8 * test_noise(&seed, 0.5);
    }
    for (&km0, &km1) |*a, *b| {
        a.* = 0.8 * test_noise(&seed, 0.5);
        b.* = 0.8 * test_noise(&seed, 0.5);
    }
    var fs2: [2][CAR_ORDER]f32 = .{ .{0.01} ** CAR_ORDER, .{-0.02} ** CAR_ORDER };
    var is2: [2][ORDER]f32 = .{ .{0.003} ** ORDER, .{-0.001} ** ORDER };
    var fs = fs2;
    var is = is2;
    for (0..3) |_| {
        for ([_]usize{ BLOCK, 37 }) |n| {
            var el: [BLOCK]f32 = undefined;
            var er: [BLOCK]f32 = undefined;
            var e1: [2][BLOCK]f32 = undefined;
            lattice_fir2(xl[0..n], xr[0..n], el[0..n], er[0..n], &kc0, &kc1, 0.5, &fs2);
            lattice_fir(xl[0..n], e1[0][0..n], &kc0, &kc1, 0.5, &fs[0]);
            lattice_fir(xr[0..n], e1[1][0..n], &kc0, &kc1, 0.5, &fs[1]);
            try testing.expectEqualSlices(f32, e1[0][0..n], el[0..n]);
            try testing.expectEqualSlices(f32, e1[1][0..n], er[0..n]);
            var yl: [BLOCK]f32 = undefined;
            var yr: [BLOCK]f32 = undefined;
            var y1: [2][BLOCK]f32 = undefined;
            lattice_iir2(el[0..n], er[0..n], yl[0..n], yr[0..n], &km0, &km1, 0.7, 0.9, 0.45, &is2);
            lattice_iir(e1[0][0..n], y1[0][0..n], &km0, &km1, 0.7, 0.9, 0.45, &is[0]);
            lattice_iir(e1[1][0..n], y1[1][0..n], &km0, &km1, 0.7, 0.9, 0.45, &is[1]);
            try testing.expectEqualSlices(f32, y1[0][0..n], yl[0..n]);
            try testing.expectEqualSlices(f32, y1[1][0..n], yr[0..n]);
        }
    }
    try testing.expectEqual(fs, fs2);
    try testing.expectEqual(is, is2);
}
