const std = @import("std");
const voice = @import("voice.zig");
const filter = @import("filter.zig");
const ladder = @import("ladder.zig");
const fast_math = @import("utilities/fast_math.zig");

// ── The filter of one voice, sample by sample (#541) ─────────────────
// A filter envelope moves the cutoff of every voice on its own, sample by
// sample. Exactly that is a tan() a sample and voice: a stream of them for
// the part's cutoff cost 17 % of a block of 8 voices (engine.zig), and
// stepping it every 8 to 32 samples is far off under a fast envelope (a
// decay of 1 ms is 10 samples a time constant: thousands of cents between
// the steps, the output 6 to 13 dB under the signal; the model
// in WP-541).
//
// So the cutoff stays exact for every sample, and what costs is made cheap:
// 2^x as a polynomial (fast_math, 3e-7) and tan from its half angle, a
// rational function of degree 7/6 (Lambert's continued fraction) on
// [0, pi/4] and tan x = 2t / (1 - t^2), in f32, eight samples at a time.
// The cutoff that g stands for is off by less than 0.001 cent from 20 Hz
// to 0.499 fs at 44.1 to 192 kHz (model m3); a SVF on these coefficients
// is 113 to 129 dB from one on exact ones under an 8-octave pluck (m4).

pub const BLOCK: usize = 128;
pub const CUTOFF_MIN: f32 = 20.0;
pub const CUTOFF_MAX: f32 = 20000.0;

const LANES = 8;

fn splat(comptime N: comptime_int, x: f32) @Vector(N, f32) {
    return @splat(x);
}

/// tan(x) for x in [0, pi/2): the half angle on [0, pi/4], then doubled.
pub inline fn tan_n(comptime N: comptime_int, x: @Vector(N, f32)) @Vector(N, f32) {
    const y = x * splat(N, 0.5);
    const y2 = y * y;
    const num = y * (splat(N, 135135.0) + y2 * (splat(N, -17325.0) + y2 * (splat(N, 378.0) - y2)));
    const den = splat(N, 135135.0) + y2 * (splat(N, -62370.0) + y2 * (splat(N, 3150.0) - splat(N, 28.0) * y2));
    const t = num / den;
    return splat(N, 2.0) * t / (splat(N, 1.0) - t * t);
}

/// The highest cutoff a prewarp takes at this rate (filter.prewarp).
pub fn nyquist_limit(sample_rate: f32) f32 {
    return @as(f32, @floatFromInt(@as(u32, @intFromFloat(sample_rate)))) * 0.499;
}

/// The cutoff of a voice for each sample: `base` (the part's, Hz) times
/// 2^oct (the voice's own move, octaves) times `ratio` (key tracking that
/// follows the voice's pitch; null: none), held to 20 Hz .. 20 kHz as
/// every cutoff of the engine is.
pub fn cutoff_hz(base: []const f32, oct: []const f32, ratio: ?[]const f32, out: []f32) void {
    const n = out.len;
    var i: usize = 0;
    while (i + LANES <= n) : (i += LANES) {
        const o: @Vector(LANES, f32) = @max(splat(LANES, -24.0), @min(splat(LANES, 24.0), @as(@Vector(LANES, f32), oct[i..][0..LANES].*)));
        var f = @as(@Vector(LANES, f32), base[i..][0..LANES].*) * fast_math.exp2_v(LANES, o);
        if (ratio) |r| f *= @as(@Vector(LANES, f32), r[i..][0..LANES].*);
        out[i..][0..LANES].* = @max(splat(LANES, CUTOFF_MIN), @min(splat(LANES, CUTOFF_MAX), f));
    }
    while (i < n) : (i += 1) {
        const o: @Vector(1, f32) = @splat(std.math.clamp(oct[i], -24.0, 24.0));
        var f = base[i] * fast_math.exp2_v(1, o)[0];
        if (ratio) |r| f *= r[i];
        out[i] = std.math.clamp(f, CUTOFF_MIN, CUTOFF_MAX);
    }
}

/// g = tan(pi f / fs) for each cutoff in `hz`, as filter.prewarp does it.
pub fn prewarp(hz: []const f32, sample_rate: f32, out: []f32) void {
    const top = nyquist_limit(sample_rate);
    const w: f32 = @floatCast(std.math.pi / @as(f64, sample_rate));
    const n = out.len;
    var i: usize = 0;
    while (i + LANES <= n) : (i += LANES) {
        const f = @max(splat(LANES, CUTOFF_MIN), @min(splat(LANES, top), @as(@Vector(LANES, f32), hz[i..][0..LANES].*)));
        out[i..][0..LANES].* = tan_n(LANES, f * splat(LANES, w));
    }
    while (i < n) : (i += 1) {
        const f: @Vector(1, f32) = @splat(std.math.clamp(hz[i], CUTOFF_MIN, top));
        out[i] = tan_n(1, f * splat(1, w))[0];
    }
}

/// The coefficients of the voice's SVF for each sample (filter.voice_coeffs_for).
pub fn svf(g: []const f32, reso: []const f32, out: []filter.SvfCoeffs) void {
    for (out, g, reso) |*c, gi, r| c.* = filter.voice_coeffs_for(@as(f64, gi), r);
}

/// The coefficients of the voice's ladder for each sample (ladder.coeffs_for).
pub fn ladder_coeffs(g: []const f32, reso: []const f32, out: []ladder.LadderCoeffs) void {
    for (out, g, reso) |*c, gi, r| c.* = ladder.coeffs_for(@as(f64, gi), r);
}

/// The gain that brings each type of filter to one level (the GainMatch and
/// TopoMorph tests), for its resonance and how low its cutoff is (`low`,
/// low_cutoff_weight).
/// Base gains tuned at reso=0 (GainMatch test).
/// Reso compensation PER TOPOLOGY to match at reso=0.4 (TopoMorph test).
/// Measured: SVF=-10.6dB, Ladder=-15.3dB, Diode=-20.4dB at reso=0.4
/// → Diode needs ~3x more reso compensation than SVF.
pub fn output_gain(algo: voice.FilterAlgorithm, reso: f32, low: f32) f32 {
    return switch (algo) {
        .svf => 1.0 / (1.0 + reso * 0.3), // SVF gains volume with reso → attenuate
        // WP-192: the previous resonance makeup on Ladder/Diode was
        // hot enough to trip limiter-engagement and stability gates
        // in filter QA while not buying additional useful loudness.
        // Keep topology matching, but back off the reso compensation
        // so low-cutoff bass and high-cutoff full-resonance cases
        // stay below the health threshold again.
        // The diode starts from the ladder's makeup; what its own
        // ladder takes besides is LEVEL_TRIM_DB.diode.
        .ladder, .diode => blk: {
            const ladder_gain = 1.12 +
                reso * (0.85 + 1.0 * low) +
                0.5 * low * reso * (1.0 - reso) * (1.0 - reso);
            break :blk ladder_gain;
        },
        .comb => 1.0,
        .formant => 0.85,
        .phaser => 1.0,
        .k35 => (1.1 + reso * (0.3 + 0.4 * low)) * level_trim(algo, reso),
        .sallen_key => (1.0 + reso * (0.15 + 0.2 * low)) * level_trim(algo, reso),
    } * (if (algo == .diode) level_trim(algo, reso) else 1.0);
}

/// What brings the diode, the K35 and the Sallen-Key to the level of the SVF
/// and the ladder (their mean) at each resonance, in dB at 0, 0.1 .. 1.
/// Measured 2026-11-26 with the cores' room at the drive's rest (the
/// headroom of FilterDrive): a saw at C4 and A4 through cutoffs of 1, 1.5
/// and 2 kHz, the mean of those six (within 0.2 to 1.4 dB of one another for
/// the diode, to 2.9 dB for the K35 at full resonance, where its peak is
/// narrower than the SVF's). Without the room their saturation had taken
/// about that much from them at no resonance, and the makeup above had been
/// set with it.
const LEVEL_TRIM_DB = struct {
    // The diode ladder (TB-303, rebuilt 2026-11-26) the mean of the six: it
    // loses more with the resonance (1 / (1 + k), k up to 17.85) and, at
    // none, as much as its early, soft slope takes of the saw, 1.5 to 8.5 dB
    // by note and cutoff (its -3 dB lie at 0.105 of the cutoff it rings on).
    const diode = [11]f32{ 7.78, 8.42, 9.88, 11.28, 12.53, 13.56, 14.28, 14.69, 15.00, 15.22, 15.58 };
    const k35 = [11]f32{ -0.72, -1.14, -1.54, -1.80, -1.79, -1.41, -0.92, -0.50, -0.17, -0.47, -0.58 };
    // Measured again without the corner its output had, which took up to
    // 1.3 dB from 0.7 on.
    const sallen_key = [11]f32{ 0.02, -0.34, -0.68, -0.94, -1.08, -1.08, -1.00, -0.89, -0.86, -1.56, -2.33 };
};

/// The gain of LEVEL_TRIM_DB for a type at a resonance, linear between the
/// tenths; 1 for the other types.
pub fn level_trim(algo: voice.FilterAlgorithm, reso: f32) f32 {
    const table: *const [11]f32 = switch (algo) {
        .diode => &LEVEL_TRIM_DB.diode,
        .k35 => &LEVEL_TRIM_DB.k35,
        .sallen_key => &LEVEL_TRIM_DB.sallen_key,
        else => return 1.0,
    };
    const at = std.math.clamp(reso, 0.0, 1.0) * 10.0;
    const i: usize = @min(9, @as(usize, @intFromFloat(at)));
    const frac = at - @as(f32, @floatFromInt(i));
    const db = table[i] + (table[i + 1] - table[i]) * frac;
    return std.math.exp2(db * (std.math.log2(10.0) / 20.0));
}

/// How low a cutoff is for output_gain: 0 at 12 kHz and above, 1 at 40 Hz and below.
pub fn low_cutoff_weight(cutoff: f32) f32 {
    const span = @log2(12_000.0 / 40.0);
    return 1.0 - std.math.clamp((@log2(@max(40.0, cutoff) / 40.0)) / span, 0.0, 1.0);
}

/// output_gain for each sample of a voice whose cutoff and resonance move:
/// worked out once a block it stepped at every block under a sweep (the
/// ladder's from 1.5 to 2.0 at a resonance of 0.5 over its range).
pub fn output_gains(algo: voice.FilterAlgorithm, hz: []const f32, reso: []const f32, out: []f32) void {
    const span: f32 = @log2(12_000.0 / 40.0);
    const n = out.len;
    var i: usize = 0;
    var pos: [LANES]f32 = undefined;
    while (i < n) : (i += LANES) {
        const m = @min(LANES, n - i);
        var f: @Vector(LANES, f32) = @splat(40.0);
        for (0..m) |j| f[j] = @max(40.0, hz[i + j]);
        const above = fast_math.log2_v(LANES, f * splat(LANES, 1.0 / 40.0));
        pos = @max(splat(LANES, 0.0), @min(splat(LANES, 1.0), above / splat(LANES, span)));
        for (0..m) |j| out[i + j] = output_gain(algo, reso[i + j], 1.0 - pos[j]);
    }
}

/// output_gain over a block for a voice on its layer's own cutoff and
/// resonance: what it is at the first sample and at the last, between them on
/// a straight line. Worked out once a block it stepped at every block while
/// one of them moved: 0.03 dB each in the SVF for a resonance from 0.3 to 0.
/// At rest both are the same value, and the block is multiplied by that.
pub const GainLine = struct {
    from: f32,
    to: f32,

    /// `hz` and `reso`: at the block's first sample and at its last.
    pub fn over(algo: voice.FilterAlgorithm, hz: [2]f32, reso: [2]f32) GainLine {
        const to = output_gain(algo, reso[1], low_cutoff_weight(hz[1]));
        if (hz[0] == hz[1] and reso[0] == reso[1]) return .{ .from = to, .to = to };
        return .{ .from = output_gain(algo, reso[0], low_cutoff_weight(hz[0])), .to = to };
    }

    pub fn apply(line: GainLine, buf: []f32) void {
        if (line.from == line.to) {
            if (line.to != 1.0) {
                for (buf) |*s| s.* *= line.to;
            }
            return;
        }
        const step = (line.to - line.from) / @as(f32, @floatFromInt(@max(buf.len, 2) - 1));
        for (buf, 0..) |*s, i| s.* *= line.from + step * @as(f32, @floatFromInt(i));
    }
};

/// The weight of the new type in a change of type `pos + i` samples into a
/// fade of `len`: smoothstep, 0 before and 1 at its end.
inline fn fade_weight(pos: u32, i: usize, len: u32) f32 {
    return smoothstep(@min(1.0, @as(f32, @floatFromInt(pos + @as(u32, @intCast(i)) + 1)) / @as(f32, @floatFromInt(len))));
}

/// 0 to 1 for 0 to 1, level at both ends.
pub inline fn smoothstep(t: f32) f32 {
    return t * t * (3.0 - 2.0 * t);
}

/// The input of the new type while a change of type fades: `in` times the
/// fade's weight, into `out` (returned). The new type starts at rest; given
/// the whole input at once it would answer with its own impulse response,
/// which a fade of its output only turns down (a crossfade of the outputs
/// stood out 3.2 times above the roughest of the types held, #539, once the
/// cores no longer distort at the drive's rest).
pub fn fade_in(in: []const f32, out: []f32, pos: u32, len: u32) []f32 {
    for (in, out, 0..) |x, *y, i| y.* = x * fade_weight(pos, i, len);
    return out;
}

/// What is left of `x` while it fades out, the other half of `fade_in`.
pub fn fade_out(x: []f32, pos: u32, len: u32) void {
    for (x, 0..) |*y, i| y.* *= 1.0 - fade_weight(pos, i, len);
}

/// The fade of a change of type into `new`: the new type, given its input
/// faded in (fade_in), at its gain, and the type that was faded out.
pub fn crossfade_faded_in(new: []f32, old: []const f32, pos: u32, len: u32) void {
    for (new, old, 0..) |*y, o, i| {
        const w = fade_weight(pos, i, len);
        y.* = y.* + (1.0 - w) * o;
    }
}

/// What the SVF plays in a block: its mode, and while a change of mode fades
/// the one that was, the samples of the fade behind the block, and the whole
/// of it (0: no fade).
pub const Mode = struct {
    to: filter.Mode = .lp,
    from: filter.Mode = .lp,
    pos: u32 = 0,
    len: u32 = 0,

    /// How far the sample `i` of the block is from `from` to `to`.
    pub inline fn by(self: Mode, i: usize) f32 {
        return fade_weight(self.pos, i, self.len);
    }
};

/// The mode of a part's SVF from block to block. Changed at the edge of a
/// block, a held note clicked: 41 of 42 changes were heard above 6 kHz, the
/// loudest 13.6 dB under the sound.
pub const ModeChange = struct {
    now: filter.Mode = .lp,
    from: filter.Mode = .lp,
    left: u32 = 0,
    len: u32 = 0,

    /// The block ahead. `at_rest`: nothing of the part sounds, there is
    /// nothing to fade. What is called for during a fade is followed once it
    /// has run out: turned round on its way it would be a step.
    pub fn next(self: *ModeChange, wanted: filter.Mode, at_rest: bool, len: u32, frames: usize) Mode {
        if (at_rest) self.* = .{ .now = wanted };
        if (self.left == 0 and wanted != self.now) {
            self.from = self.now; // before `now` is written
            self.now = wanted;
            self.left = len;
            self.len = len;
        }
        defer self.left -|= @intCast(frames);
        if (self.left == 0) return .{ .to = self.now };
        return .{ .to = self.now, .from = self.from, .pos = self.len - self.left, .len = self.len };
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "filter track: a mode called for during a fade is followed once the fade has run out" {
    var change = ModeChange{};
    // Nothing sounds: no fade.
    try testing.expectEqual(Mode{ .to = .hp }, change.next(.hp, true, 300, 128));
    for ([_]u32{ 0, 128, 256 }) |pos| {
        const got = change.next(if (pos == 0) .bp else .notch, false, 300, 128);
        try testing.expectEqual(Mode{ .to = .bp, .from = .hp, .pos = pos, .len = 300 }, got);
        try testing.expect(got.by(0) > 0.0 and got.by(0) < 1.0);
    }
    try testing.expectEqual(Mode{ .to = .notch, .from = .bp, .pos = 0, .len = 300 }, change.next(.notch, false, 300, 128));
    for (0..2) |_| _ = change.next(.notch, false, 300, 128);
    try testing.expectEqual(Mode{ .to = .notch }, change.next(.notch, false, 300, 128));
}

test "filter track: g stands for its cutoff to a thousandth of a cent, 20 Hz to 0.499 fs" {
    for ([_]f32{ 44_100.0, 48_000.0, 96_000.0, 192_000.0 }) |fs| {
        const top = nyquist_limit(fs);
        var hz: [BLOCK]f32 = undefined;
        var g: [BLOCK]f32 = undefined;
        var worst: f64 = 0.0;
        var round: usize = 0;
        while (round < 40) : (round += 1) {
            for (&hz, 0..) |*h, i| {
                const t: f64 = @as(f64, @floatFromInt(round * BLOCK + i)) / @as(f64, 40 * BLOCK - 1);
                h.* = @floatCast(20.0 * std.math.pow(f64, @as(f64, top) / 20.0, t));
            }
            prewarp(&hz, fs, &g);
            for (hz, g) |h, gi| {
                const back = @as(f64, fs) / std.math.pi * std.math.atan(@as(f64, gi));
                worst = @max(worst, @abs(1200.0 * std.math.log2(back / @as(f64, h))));
            }
        }
        try testing.expect(worst < 0.002);
    }
}

test "filter track: the cutoff is the base times 2^oct times the ratio, held to 20 Hz .. 20 kHz" {
    var base: [37]f32 = undefined;
    var oct: [37]f32 = undefined;
    var ratio: [37]f32 = undefined;
    var out: [37]f32 = undefined;
    for (0..37) |i| {
        const k: f32 = @floatFromInt(i);
        base[i] = 100.0 + 37.0 * k;
        oct[i] = -9.0 + 0.5 * k;
        ratio[i] = 0.5 + 0.03 * k;
    }
    cutoff_hz(&base, &oct, &ratio, &out);
    for (0..37) |i| {
        const want = std.math.clamp(@as(f64, base[i]) * std.math.exp2(@as(f64, oct[i])) * @as(f64, ratio[i]), 20.0, 20000.0);
        try testing.expectApproxEqRel(want, @as(f64, out[i]), 1e-6);
    }
    cutoff_hz(&base, &oct, null, &out);
    for (0..37) |i| {
        const want = std.math.clamp(@as(f64, base[i]) * std.math.exp2(@as(f64, oct[i])), 20.0, 20000.0);
        try testing.expectApproxEqRel(want, @as(f64, out[i]), 1e-6);
    }
}

test "filter track: a SVF under an 8-octave pluck on these coefficients is the exact one within -100 dB" {
    const fs: f32 = 48_000.0;
    const n: usize = 4800;
    var exact_state = [2]f64{ 0.0, 0.0 };
    var fast_state = [2]f64{ 0.0, 0.0 };
    var peak_diff: f64 = 0.0;
    var energy: f64 = 0.0;
    var block: usize = 0;
    while (block * BLOCK < n) : (block += 1) {
        var oct: [BLOCK]f32 = undefined;
        var base: [BLOCK]f32 = undefined;
        var hz: [BLOCK]f32 = undefined;
        var g: [BLOCK]f32 = undefined;
        var reso: [BLOCK]f32 = undefined;
        var coeffs: [BLOCK]filter.SvfCoeffs = undefined;
        for (0..BLOCK) |i| {
            const t: f64 = @floatFromInt(block * BLOCK + i + 1);
            // Attack 0.5 ms (24 samples), decay 1 ms (48 samples), curve 1.
            const env: f64 = if (t <= 24.0)
                1.5 * (1.0 - std.math.pow(f64, 3.0, -t / 24.0))
            else
                1.0 - (1.0 - @exp(-5.0 * @min(1.0, (t - 24.0) / 48.0))) / (1.0 - @exp(-5.0));
            oct[i] = @floatCast(8.0 * env);
            base[i] = 100.0;
            reso[i] = 0.9;
        }
        cutoff_hz(&base, &oct, null, &hz);
        prewarp(&hz, fs, &g);
        svf(&g, &reso, &coeffs);
        for (0..BLOCK) |i| {
            const t: usize = block * BLOCK + i;
            const x: f32 = @floatCast(2.0 * @mod(110.0 * @as(f64, @floatFromInt(t)) / 48_000.0, 1.0) - 1.0);
            const f_exact = std.math.clamp(100.0 * std.math.exp2(@as(f64, oct[i])), 20.0, 20000.0);
            const exact_c = filter.voice_coeffs_for(@tan(std.math.pi * f_exact / 48_000.0), 0.9);
            const y0 = filter.process_sample(x, &exact_state[0], &exact_state[1], exact_c, .lp);
            const y1 = filter.process_sample(x, &fast_state[0], &fast_state[1], coeffs[i], .lp);
            peak_diff = @max(peak_diff, @abs(@as(f64, y1) - @as(f64, y0)));
            energy += @as(f64, y0) * @as(f64, y0);
        }
    }
    const rms = @sqrt(energy / @as(f64, @floatFromInt(n)));
    try testing.expect(20.0 * std.math.log10(peak_diff / rms) < -100.0);
}

test "filter track: the gains for each sample are output_gain of each sample's cutoff and resonance" {
    var hz: [21]f32 = undefined;
    var reso: [21]f32 = undefined;
    var gains: [21]f32 = undefined;
    for (0..21) |i| {
        const k: f32 = @floatFromInt(i);
        hz[i] = 30.0 * std.math.pow(f32, 2.0, 0.5 * k);
        reso[i] = 0.05 * k;
    }
    for ([_]voice.FilterAlgorithm{ .svf, .ladder, .diode, .k35, .sallen_key }) |algo| {
        output_gains(algo, &hz, &reso, &gains);
        for (0..21) |i| {
            try testing.expectApproxEqRel(output_gain(algo, reso[i], low_cutoff_weight(hz[i])), gains[i], 1e-5);
        }
    }
}

test "filter track: the gain over a block begins and ends on output_gain, and at rest is that one value" {
    const hz = [2]f32{ 900.0, 1100.0 };
    const reso = [2]f32{ 0.5, 0.45 };
    for ([_]voice.FilterAlgorithm{ .svf, .ladder, .diode, .k35, .sallen_key }) |algo| {
        var moving: [BLOCK]f32 = @splat(1.0);
        GainLine.over(algo, hz, reso).apply(&moving);
        try testing.expectApproxEqRel(output_gain(algo, reso[0], low_cutoff_weight(hz[0])), moving[0], 1e-6);
        try testing.expectApproxEqRel(output_gain(algo, reso[1], low_cutoff_weight(hz[1])), moving[BLOCK - 1], 1e-6);
        var resting: [BLOCK]f32 = @splat(1.0);
        GainLine.over(algo, .{ hz[1], hz[1] }, .{ reso[1], reso[1] }).apply(&resting);
        for (resting) |g| try testing.expectEqual(output_gain(algo, reso[1], low_cutoff_weight(hz[1])), g);
    }
}
