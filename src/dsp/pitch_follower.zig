const std = @import("std");
const builtin = @import("builtin");
const halfband = @import("utilities/halfband.zig");

// ── Pitch Follower (WP-128, rebuilt in #535) ────────────────────────
// The pitch of a monophonic input (a voice, a guitar, a sound file), as
// YIN finds it (de Cheveigné and Kawahara 2002): the difference of the
// signal against itself shifted by a lag, normalised by its running mean
// (the cumulative mean normalised difference), whose first dip below a
// threshold is the period; octave errors are what that normalisation and
// the threshold take away.
//
// Two stages, so that the low notes are in reach and the cost is small:
//   1. coarse, on the input decimated to 9-18 kHz (up to five half-band
//      stages, utilities/halfband.zig: 8 to 576 kHz): a window of 512
//      samples there (28-57 ms) reaches down to 40 Hz (E1 is 41.2 Hz);
//   2. fine, at the full rate, the difference function only at the lags
//      within a sample and a half of the decimated estimate, refined
//      between samples by a parabola.
// It runs every HOP_DEC decimated samples (256 samples at 48 kHz, two
// blocks), and the estimate is the median of the last three.
//
// The first version correlated 512 samples at the full rate at every
// lag, every block (~250 000 multiplications a block): it reached 86 Hz at
// the lowest, and its tests allowed 5 Hz (20 cents at 440 Hz).
//
// No heap: every buffer is part of the struct.

pub const PitchResult = struct {
    /// Hz; 0 where nothing is voiced.
    freq: f32 = 0.0,
    /// 1 minus the dip of the normalised difference at the period (1: a perfect period).
    confidence: f32 = 0.0,
    /// A pitch is there (with hysteresis between on and off).
    voiced: bool = false,
    /// RMS of the window, linear.
    level: f32 = 0.0,
};

pub const PitchFollower = struct {
    pub const min_freq_hz: f32 = 40.0;
    pub const max_freq_hz: f32 = 2000.0;
    /// The decimated rate the coarse stage aims at: halved while above
    /// one and a half of it, so it runs at 9 to 18 kHz.
    const COARSE_RATE: f32 = 12000.0;
    /// Half-band stages at most: 576 kHz to 18 kHz. Every rate a host or
    /// device may run at is taken (the engine sets no upper limit), up to
    /// MAX_RATE; above it the follower finds nothing rather than a wrong
    /// pitch (#638, review).
    const MAX_STAGES: u8 = 5;
    pub const MAX_RATE: f32 = COARSE_RATE * 1.5 * @as(f32, @floatFromInt(@as(u32, 1) << MAX_STAGES));
    /// Samples of the decimated history.
    const DEC: usize = 1024;
    /// The coarse window, in decimated samples.
    const W: usize = 512;
    /// The longest coarse lag: 40 Hz at the highest coarse rate, 18 kHz.
    /// 320 (12 kHz / 40 Hz) left a coarse rate above 12.8 kHz short of
    /// E1: at 16, 32 and 64 kHz down to 50 Hz only.
    const TAU_MAX: usize = 450;
    /// Decimated samples between two analyses.
    const HOP_DEC: usize = 64;
    /// The fine window, in full-rate samples.
    const W_FINE: usize = 2048;
    /// Samples of the full-rate history: the fine window and the longest
    /// lag at the most stages (450 coarse samples of 32, 14400 at 576 kHz)
    /// with the fine stage's reach around it.
    const FULL: usize = W_FINE + TAU_MAX * (@as(usize, 1) << MAX_STAGES) + 2 * (@as(usize, 1) << MAX_STAGES) + 16;
    /// The dip of the normalised difference that is a period.
    const THRESHOLD: f32 = 0.12;
    /// Voiced from below this dip, unvoiced from above that one.
    const VOICED_ON: f32 = 0.2;
    const VOICED_OFF: f32 = 0.35;
    /// Below this level (RMS) nothing is voiced.
    const LEVEL_ON: f32 = 0.001; // -60 dB
    const LEVEL_OFF: f32 = 0.0005; // -66 dB

    const Stage = halfband.Halfband(halfband.FIRST);

    full: [FULL]f32 = [_]f32{0.0} ** FULL,
    /// The latest of the full-rate history in order, for the fine stage
    /// (here, not on the audio thread's stack: 66 KB).
    fine: [FULL]f32 = [_]f32{0.0} ** FULL,
    /// Above MAX_RATE: nothing is found.
    beyond: bool = false,
    full_pos: usize = 0,
    full_filled: usize = 0,
    dec: [DEC]f32 = [_]f32{0.0} ** DEC,
    dec_pos: usize = 0,
    dec_filled: usize = 0,
    /// Half-band stages down to the coarse rate, and the earlier sample of each one's pair.
    stages: [MAX_STAGES]Stage = [_]Stage{.{}} ** MAX_STAGES,
    held: [MAX_STAGES]?f64 = [_]?f64{null} ** MAX_STAGES,
    stage_count: u8 = 0,
    rate: f32 = 0.0,
    since_hop: usize = 0,
    result: PitchResult = .{},
    last_freqs: [3]f32 = .{ 0.0, 0.0, 0.0 },
    freq_count: usize = 0,

    pub fn reset(self: *PitchFollower) void {
        self.* = .{};
    }

    /// The pitch as it stands after this block (updated once a hop).
    pub fn process_block(self: *PitchFollower, input: []const f32, sample_rate: f32) PitchResult {
        if (!std.math.isFinite(sample_rate) or sample_rate < 8000.0) return .{};
        if (sample_rate != self.rate) self.configure(sample_rate);
        if (self.beyond) return .{};
        for (input) |raw| {
            const x = sanitize_sample(raw);
            self.full[self.full_pos] = x;
            self.full_pos = (self.full_pos + 1) % FULL;
            self.full_filled = @min(FULL, self.full_filled + 1);
            if (self.decimate(x)) |d| {
                self.dec[self.dec_pos] = d;
                self.dec_pos = (self.dec_pos + 1) % DEC;
                self.dec_filled = @min(DEC, self.dec_filled + 1);
                self.since_hop += 1;
                if (self.since_hop >= HOP_DEC) {
                    self.since_hop = 0;
                    self.analyse();
                }
            }
        }
        return self.result;
    }

    fn configure(self: *PitchFollower, sample_rate: f32) void {
        self.* = .{};
        self.rate = sample_rate;
        var count: u8 = 0;
        var r = sample_rate;
        // Down to 9-18 kHz at every rate a host may run at: 192 kHz takes
        // four halvings, 384 kHz five. With three, 176.4 and 192 kHz
        // stayed at 22 and 24 kHz, where the longest coarse lag reached
        // only 69 and 75 Hz: E1 and A1 were not found (#638).
        while (r > COARSE_RATE * 1.5 and count < MAX_STAGES) : (count += 1) r /= 2.0;
        self.stage_count = count;
        self.beyond = r > COARSE_RATE * 1.5;
    }

    /// The rate the coarse stage runs at.
    fn coarse_rate(self: *const PitchFollower) f32 {
        return self.rate / @as(f32, @floatFromInt(@as(u32, 1) << @intCast(self.stage_count)));
    }

    fn factor(self: *const PitchFollower) usize {
        return @as(usize, 1) << @intCast(self.stage_count);
    }

    /// One full-rate sample through the half-band stages; a sample of the coarse rate when one is done.
    fn decimate(self: *PitchFollower, x: f32) ?f32 {
        var v: f64 = x;
        for (0..self.stage_count) |s| {
            if (self.held[s]) |earlier| {
                self.held[s] = null;
                v = self.stages[s].down(.{ earlier, 0.0 }, .{ v, 0.0 })[0];
            } else {
                self.held[s] = v;
                return null;
            }
        }
        return @floatCast(v);
    }

    /// The last `n` samples of a ring, oldest first, into `out`.
    fn latest(ring: []const f32, pos: usize, n: usize, out: []f32) void {
        const len = ring.len;
        const start = (pos + len - n) % len;
        for (0..n) |i| out[i] = ring[(start + i) % len];
    }

    const Coarse = struct { chosen: usize, dip: f32, offset: f64 };

    /// YIN on the last `w + tau_hi + 1` decimated samples with a window of `w`.
    fn coarse_yin(self: *const PitchFollower, w: usize, tau_lo: usize, tau_hi: usize) Coarse {
        var x: [W + TAU_MAX + 1]f32 = undefined;
        const need = w + tau_hi + 1;
        latest(&self.dec, self.dec_pos, need, x[0..need]);
        const base = tau_hi + 1;
        var dn: [TAU_MAX + 2]f32 = undefined;
        dn[0] = 1.0;
        var running: f64 = 0.0;
        const V = @Vector(8, f32);
        for (1..tau_hi + 1) |tau| {
            var acc: V = @splat(0.0);
            var j: usize = 0;
            // The window is the newest `w` samples, each against the one `tau` before it.
            while (j + 8 <= w) : (j += 8) {
                const e = @as(V, x[base + j ..][0..8].*) - @as(V, x[base + j - tau ..][0..8].*);
                acc += e * e;
            }
            const d: f64 = @reduce(.Add, acc);
            running += d;
            dn[tau] = if (running > 0.0) @floatCast(d * @as(f64, @floatFromInt(tau)) / running) else 1.0;
        }
        dn[tau_hi + 1] = 1.0;
        // The first dip below the threshold, down to its bottom; else the deepest.
        var pick: ?usize = null;
        var tau = tau_lo;
        while (tau <= tau_hi) : (tau += 1) {
            if (dn[tau] < THRESHOLD) {
                while (tau + 1 <= tau_hi and dn[tau + 1] < dn[tau]) tau += 1;
                pick = tau;
                break;
            }
        }
        const chosen = pick orelse blk: {
            var best = tau_lo;
            for (tau_lo..tau_hi + 1) |t| if (dn[t] < dn[best]) {
                best = t;
            };
            break :blk best;
        };
        const offset = if (chosen > tau_lo and chosen < tau_hi) parabola(dn[chosen - 1], dn[chosen], dn[chosen + 1]) else 0.0;
        return .{ .chosen = chosen, .dip = dn[chosen], .offset = offset };
    }

    fn analyse(self: *PitchFollower) void {
        const crate = self.coarse_rate();
        const fac = self.factor();
        const tau_lo: usize = @max(2, @as(usize, @intFromFloat(@floor(crate / max_freq_hz))));
        const tau_hi: usize = @min(TAU_MAX, @as(usize, @intFromFloat(@ceil(crate / min_freq_hz))));
        if (self.dec_filled < W + tau_hi + 1 or self.full_filled < W_FINE + 16) return;

        // While a pitch is held the windows are four of its periods (a
        // short latency for high notes); a change it cannot find there is
        // looked for again with the long window.
        const held = if (self.result.voiced and self.result.freq > 0.0) @as(f64, crate) / @as(f64, self.result.freq) else 0.0;
        var w: usize = W;
        if (held > 0.0) w = std.math.clamp(round8(4.0 * held + 16.0), 128, W);
        var c = self.coarse_yin(w, tau_lo, tau_hi);
        if (w < W and (c.dip >= THRESHOLD or c.chosen <= tau_lo or c.chosen >= tau_hi)) {
            w = W;
            c = self.coarse_yin(W, tau_lo, tau_hi);
        }
        const coarse = @as(f64, @floatFromInt(c.chosen)) + c.offset;
        const centre = coarse * @as(f64, @floatFromInt(fac));
        // The fine window: four periods at the full rate (at least 256 samples).
        const wf: usize = std.math.clamp(round8(4.0 * centre + 16.0), 256, W_FINE);

        // The level of the fine window.
        var fx: [W_FINE]f32 = undefined;
        latest(&self.full, self.full_pos, wf, fx[0..wf]);
        var energy: f64 = 0.0;
        for (fx[0..wf]) |v| energy += @as(f64, v) * v;
        const level: f32 = @floatCast(@sqrt(energy / @as(f64, @floatFromInt(wf))));

        // Voiced, with hysteresis.
        const was = self.result.voiced;
        const voiced = if (was) (c.dip < VOICED_OFF and level > LEVEL_OFF) else (c.dip < VOICED_ON and level > LEVEL_ON);
        if (!voiced or c.chosen <= tau_lo or c.chosen >= tau_hi) {
            self.result = .{ .voiced = false, .confidence = std.math.clamp(1.0 - c.dip, 0.0, 1.0), .level = level };
            self.freq_count = 0;
            return;
        }

        // Fine: the plain difference at the full rate, within a sample and a half (coarse) of it.
        const V = @Vector(8, f32);
        const reach: f64 = 1.5 * @as(f64, @floatFromInt(fac)) + 1.0;
        const lo: usize = @intFromFloat(@max(2.0, @floor(centre - reach)));
        const hi: usize = @intFromFloat(@ceil(centre + reach));
        const fine_need = wf + hi + 1;
        var period = centre;
        const y = &self.fine;
        // The phase refinement wants eight periods (each half of its
        // window four, so that the harmonics stay out of the fundamental's
        // bin): above 190 Hz at 48 kHz, 42 ms at the most.
        const wr = round8(8.0 * centre + 16.0);
        const refine = wr <= W_FINE;
        const total = if (refine) @max(fine_need, wr) else fine_need;
        if (total <= self.full_filled and hi - lo + 1 <= MAX_FINE and total <= FULL) {
            latest(&self.full, self.full_pos, total, y[0..total]);
            // A tone that begins or ends within the window tilts the
            // difference function across the lags and moves its minimum
            // (an ending tone moved the pitch by 6 cents): until the window
            // holds it evenly, what was found stands.
            if (!steady(y[0..total])) {
                if (self.result.voiced) {
                    self.result.level = level;
                } else {
                    self.result = .{ .voiced = false, .confidence = std.math.clamp(1.0 - c.dip, 0.0, 1.0), .level = level };
                }
                return;
            }
            const fbase = total - wf;
            var df: [MAX_FINE]f64 = undefined;
            var best: usize = 0;
            for (0..hi - lo + 1) |i| {
                const lag = lo + i;
                var acc: V = @splat(0.0);
                var j: usize = 0;
                while (j + 8 <= wf) : (j += 8) {
                    const e = @as(V, y[fbase + j ..][0..8].*) - @as(V, y[fbase + j - lag ..][0..8].*);
                    acc += e * e;
                }
                df[i] = @reduce(.Add, acc);
                if (df[i] < df[best]) best = i;
            }
            if (best > 0 and best < hi - lo) {
                period = @as(f64, @floatFromInt(lo + best)) + parabola64(df[best - 1], df[best], df[best + 1]);
            }
            // Finest: the fundamental's advance of phase between the two
            // halves of the window (a phase vocoder's estimate; the
            // difference function's parabola is off by a part of a sample
            // when the period is short and the harmonics many).
            // Below, the period is long enough for the parabola (an error
            // of a fiftieth of a sample is a tenth of a cent there).
            if (refine) period = refine_by_phase(y[total - wr .. total], period);
        }
        const freq: f32 = @floatCast(@as(f64, self.rate) / period);
        if (!(freq >= min_freq_hz * 0.97 and freq <= max_freq_hz * 1.03)) {
            self.result = .{ .voiced = false, .confidence = 0.0, .level = level };
            return;
        }
        self.result = .{ .freq = self.smooth(freq), .confidence = std.math.clamp(1.0 - c.dip, 0.0, 1.0), .voiced = true, .level = level };
    }

    /// The median of the last three voiced estimates (one outlier does not move it).
    fn smooth(self: *PitchFollower, freq: f32) f32 {
        self.last_freqs[self.freq_count % 3] = freq;
        self.freq_count += 1;
        if (self.freq_count < 3) return freq;
        return median3(self.last_freqs);
    }
};

/// Lags of the fine stage at most: 2 * (1.5 * 32 + 1) + 2 at five stages.
const MAX_FINE: usize = 128;
/// The two halves of `x` within 4.5 dB of each other in energy.
fn steady(x: []const f32) bool {
    const half = x.len / 2;
    var a: f64 = 0.0;
    var b: f64 = 0.0;
    for (x[0..half]) |v| a += @as(f64, v) * v;
    for (x[half .. 2 * half]) |v| b += @as(f64, v) * v;
    return a > 0.35 * b and b > 0.35 * a;
}

fn round8(x: f64) usize {
    const n: usize = @intFromFloat(@max(8.0, @ceil(x)));
    return (n + 7) / 8 * 8;
}

/// The phase of the fundamental (period `period`) of `x` under a Blackman
/// window, against a phasor that is 0 at sample `origin`.
fn fundamental_phase(x: []const f32, origin: f64, period: f64) Phase {
    const n: f64 = @floatFromInt(x.len);
    const omega = 2.0 * std.math.pi / period;
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    for (x, 0..) |v, i| {
        const u = @as(f64, @floatFromInt(i)) / n;
        const w = 0.42 - 0.5 * @cos(2.0 * std.math.pi * u) + 0.08 * @cos(4.0 * std.math.pi * u);
        const angle = omega * (@as(f64, @floatFromInt(i)) - origin);
        re += w * @as(f64, v) * @cos(angle);
        im -= w * @as(f64, v) * @sin(angle);
    }
    return .{ .angle = std.math.atan2(im, re), .power = re * re + im * im };
}

const Phase = struct { angle: f64, power: f64 };

/// The period refined by the fundamental's advance of phase from the first
/// half of `x` to the second: with the period right it is a whole number of
/// turns, the rest is the error of the frequency. Twice over.
fn refine_by_phase(x: []const f32, period: f64) f64 {
    if (x.len < 64) return period;
    const half = x.len / 2;
    var p = period;
    for (0..2) |_| {
        const mid: f64 = @floatFromInt(half);
        const a = fundamental_phase(x[0..half], mid, p);
        const b = fundamental_phase(x[half .. 2 * half], 0.0, p);
        // Where the tone begins or ends within the window, one half holds
        // little of it and its phase says nothing (a cut-off tone moved the
        // pitch by 6 cents): only where both hold it alike.
        if (!(a.power > 0.5 * b.power and b.power > 0.5 * a.power)) return period;
        var turn = b.angle - a.angle;
        while (turn > std.math.pi) turn -= 2.0 * std.math.pi;
        while (turn <= -std.math.pi) turn += 2.0 * std.math.pi;
        // The two halves' centres lie `half` samples apart.
        const omega = 2.0 * std.math.pi / p + turn / mid;
        if (!(omega > 0.0)) return p;
        const next = 2.0 * std.math.pi / omega;
        // A correction of more than 2 % is no refinement (a wrong turn).
        if (@abs(next - p) > 0.02 * p) return p;
        p = next;
    }
    return p;
}

/// The offset (-0.5 to 0.5) of the minimum of a parabola through three values.
fn parabola(a: f32, b: f32, c: f32) f64 {
    return parabola64(a, b, c);
}

fn parabola64(a: f64, b: f64, c: f64) f64 {
    const den = a - 2.0 * b + c;
    if (!(den > 0.0)) return 0.0;
    return std.math.clamp(0.5 * (a - c) / den, -0.5, 0.5);
}

fn sanitize_sample(x: f32) f32 {
    if (!std.math.isFinite(x)) return 0.0;
    return std.math.clamp(x, -1.0, 1.0);
}

fn median3(v: [3]f32) f32 {
    var a = v[0];
    var b = v[1];
    var c = v[2];
    if (a > b) std.mem.swap(f32, &a, &b);
    if (b > c) std.mem.swap(f32, &b, &c);
    if (a > b) std.mem.swap(f32, &a, &b);
    return b;
}

fn cents_error(actual: f32, reference: f32) f64 {
    if (!(actual > 0.0) or !(reference > 0.0)) return 1200.0;
    return 1200.0 * std.math.log2(@as(f64, actual) / @as(f64, reference));
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

const Shape = enum { sine, saw, square, noise, silence };

/// A tone of `shape` at `hz` (band-limited: its harmonics below a third of the rate), `blocks` blocks of 128.
fn follow(shape: Shape, hz: f64, rate: f32, blocks: usize, vibrato_cents: f64) PitchResult {
    var follower = PitchFollower{};
    var block: [128]f32 = undefined;
    var phase: f64 = 0.0;
    var rng = std.Random.DefaultPrng.init(7);
    var t: usize = 0;
    var result: PitchResult = .{};
    for (0..blocks) |_| {
        for (&block) |*s| {
            const time = @as(f64, @floatFromInt(t)) / rate;
            const f = hz * std.math.exp2(vibrato_cents / 1200.0 * @sin(2.0 * std.math.pi * 5.0 * time));
            phase += 2.0 * std.math.pi * f / rate;
            t += 1;
            s.* = switch (shape) {
                .sine => @floatCast(0.5 * @sin(phase)),
                .saw, .square => blk: {
                    var v: f64 = 0.0;
                    var k: f64 = 1.0;
                    while (k * hz < rate / 3.0) : (k += 1.0) {
                        if (shape == .square and @mod(k, 2.0) == 0.0) continue;
                        v += @sin(k * phase) / k;
                    }
                    break :blk @floatCast(0.3 * v);
                },
                .noise => rng.random().float(f32) * 0.6 - 0.3,
                .silence => 0.0,
            };
        }
        result = follower.process_block(&block, rate);
    }
    return result;
}

test "pitch follower: sines from E1 to A6 within 0.2 cent, at every rate from 16 to 576 kHz a host or device may run at" {
    // The engine takes any rate (#638, review). With at most
    // three half-band stages 176.4 and 192 kHz stayed at a coarse rate of
    // 22 and 24 kHz, and with a longest coarse lag of 320 a coarse rate
    // above 12.8 kHz (16, 32, 64, 72 kHz) reached only 50-56 Hz: E1 was
    // not found there. 576 kHz is the highest the follower takes.
    var worst: f64 = 0.0;
    for ([_]f32{ 16000.0, 32000.0, 44100.0, 48000.0, 64000.0, 72000.0, 88200.0, 96000.0, 176400.0, 192000.0, 352800.0, 384000.0, PitchFollower.MAX_RATE }) |rate| {
        for ([_]f64{ 41.2034, 82.4069, 110.0, 220.0, 440.0, 880.0, 1760.0 }) |hz| {
            const r = follow(.sine, hz, rate, @intFromFloat(@ceil(0.4 * rate / 128.0)), 0.0);
            try testing.expect(r.voiced);
            const off = @abs(cents_error(r.freq, @floatCast(hz)));
            worst = @max(worst, off);
            if (off >= 0.2) std.debug.print("\n  {d} Hz at {d} Hz: {d:.4} cent\n", .{ hz, rate, off });
            try testing.expect(off < 0.2);
            try testing.expect(r.confidence > 0.95);
        }
    }
    std.debug.print("\n  [#535] pitch follower: sines, worst {d:.4} cent\n", .{worst});
}

test "pitch follower: above the highest rate it takes it finds nothing, never a wrong pitch" {
    try testing.expectEqual(@as(f32, 576000.0), PitchFollower.MAX_RATE);
    for ([_]f64{ 41.2034, 440.0, 1760.0 }) |hz| {
        const r = follow(.sine, hz, 768000.0, @intFromFloat(@ceil(0.4 * 768000.0 / 128.0)), 0.0);
        try testing.expect(!r.voiced);
        try testing.expectEqual(@as(f32, 0.0), r.freq);
    }
    // ... and at the highest it takes, the lowest note is found.
    const r = follow(.sine, 41.2034, PitchFollower.MAX_RATE, @intFromFloat(@ceil(0.4 * PitchFollower.MAX_RATE / 128.0)), 0.0);
    try testing.expect(r.voiced);
    try testing.expect(@abs(cents_error(r.freq, 41.2034)) < 0.2);
}

test "pitch follower: saw and square, rich in harmonics, at their fundamental (no octave error), within 0.5 cent" {
    for ([_]Shape{ .saw, .square }) |shape| {
        for ([_]f64{ 55.0, 110.0, 196.0, 523.25, 1046.5 }) |hz| {
            const r = follow(shape, hz, 48000.0, 160, 0.0);
            try testing.expect(r.voiced);
            const off = cents_error(r.freq, @floatCast(hz));
            if (@abs(off) >= 0.5) std.debug.print("\n  {s} {d} Hz: {d:.3} cent\n", .{ @tagName(shape), hz, off });
            try testing.expect(@abs(off) < 0.5);
        }
    }
}

test "pitch follower: noise and silence are not voiced" {
    const n = follow(.noise, 0.0, 48000.0, 200, 0.0);
    try testing.expect(!n.voiced);
    try testing.expectEqual(@as(f32, 0.0), n.freq);
    const s = follow(.silence, 0.0, 48000.0, 200, 0.0);
    try testing.expect(!s.voiced);
    try testing.expectEqual(@as(f32, 0.0), s.level);
}

test "pitch follower: under vibrato of 50 cents it stays within the swing" {
    const r = follow(.sine, 330.0, 48000.0, 300, 50.0);
    try testing.expect(r.voiced);
    try testing.expect(@abs(cents_error(r.freq, 330.0)) < 55.0);
}

test "pitch follower: a jump of an octave is followed within 60 ms, not taken for the octave below" {
    var follower = PitchFollower{};
    var block: [128]f32 = undefined;
    var phase: f64 = 0.0;
    const rate: f32 = 48000.0;
    var r: PitchResult = .{};
    for (0..120) |b| {
        const hz: f64 = if (b < 80) 220.0 else 440.0;
        for (&block) |*s| {
            phase += 2.0 * std.math.pi * hz / rate;
            s.* = @floatCast(0.5 * @sin(phase));
        }
        r = follower.process_block(&block, rate);
        // 80 blocks of 220 Hz, then 440 Hz from 1.7 s; 60 ms are 22 blocks.
        if (b == 80 + 23) try testing.expect(@abs(cents_error(r.freq, 440.0)) < 1.0);
        if (b > 80 and r.voiced) try testing.expect(r.freq > 200.0);
    }
    try testing.expect(@abs(cents_error(r.freq, 440.0)) < 0.2);
}

test "pitch follower: a tone cut off is not moved on its way out" {
    var follower = PitchFollower{};
    var block: [128]f32 = undefined;
    var phase: f64 = 0.0;
    for (0..400) |b| {
        for (&block) |*s| {
            phase += 2.0 * std.math.pi * 196.0 / 48000.0;
            s.* = if (b < 200) @floatCast(0.4 * (@sin(phase) + 0.5 * @sin(2.0 * phase))) else 0.0;
        }
        const r = follower.process_block(&block, 48000.0);
        if (r.voiced) try testing.expect(@abs(cents_error(r.freq, 196.0)) < 0.5);
    }
}

test "pitch follower: NaN and Inf in the input do not reach its output" {
    var follower = PitchFollower{};
    var block = [_]f32{std.math.nan(f32)} ** 128;
    block[5] = std.math.inf(f32);
    for (0..100) |_| {
        const r = follower.process_block(&block, 48000.0);
        try testing.expect(std.math.isFinite(r.freq) and std.math.isFinite(r.level));
    }
}

test "benchmark: pitch follower per block of 128 at 48 kHz" {
    var follower = PitchFollower{};
    var block: [128]f32 = undefined;
    var phase: f64 = 0.0;
    var timer = try std.time.Timer.start();
    const blocks: usize = 2000;
    var sink: f32 = 0.0;
    for (0..blocks) |_| {
        for (&block) |*s| {
            phase += 2.0 * std.math.pi * 110.0 / 48000.0;
            s.* = @floatCast(0.5 * @sin(phase));
        }
        sink += follower.process_block(&block, 48000.0).freq;
    }
    std.mem.doNotOptimizeAway(sink);
    const ns = @as(f64, @floatFromInt(timer.read())) / @as(f64, @floatFromInt(blocks));
    // The tone is generated in the loop too (sin per sample), so this is an upper bound.
    std.debug.print("\n  [#535] pitch follower: {d:.0} ns per block of 128 (mode={s})\n", .{ ns, @tagName(builtin.mode) });
    const budget: f64 = switch (builtin.mode) {
        .Debug => 3_000_000.0,
        else => 40_000.0,
    };
    try testing.expect(ns < budget);
}
