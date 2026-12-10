const std = @import("std");

// ── Envelope of a voice for the filter and the matrix (#541) ─────────
// Attack, decay, sustain and release, each segment a curve of its own with
// a closed form, so that a segment ends exactly where and when it should and
// an envelope that nobody listens to costs nothing (see `skip`).
//
// A segment goes from `from` to `to` in `len` samples along
//
//     S(x) = (1 - e^(-c x)) / (1 - e^(-c)),   x = pos / len in [0, 1],
//
// a straight line for c = 0. Two curves, each k in [-1, 1] and c = 5 k:
// one for the attack, one for decay and release (as the curves of Serum 2,
// Vital, Pigments, Phase Plant and Hydrasynth, which bend each segment). An
// attack curve of ln(3)/5 is exactly the charge of a capacitor towards 1.5
// that reaches 1 at the attack time, what an analog envelope does; a fall
// curve of 1 falls as the amp envelope does (e^-5, -43 dB, at its time),
// but arrives. Below zero the segments are bent the other way.
//
// Within a block the curve is v = A + B u with u multiplied by e^(-c/len)
// each sample: two operations a sample. u is set from its closed form at
// the start of every block, so no error builds up over a long segment (the
// rounding of 128 steps in f32 stays below 1e-5, a numpy model of #541).
//
// Struck again (a mono voice, a retrigger), the attack starts where the
// envelope is: at the point of its curve that has that value, so nothing
// jumps and an envelope that is up already arrives sooner, as a charged
// capacitor does. The release goes the rest of the way down the curve of a
// release from full: from a lower level it takes less time.

/// The stages. `idle` is zero, `sustain` the sustain level.
pub const Stage = enum(u3) { idle, attack, decay, sustain, release };

/// What the controls set.
pub const Params = struct {
    attack_s: f32 = 0.003,
    decay_s: f32 = 0.3,
    sustain: f32 = 0.0,
    release_s: f32 = 0.3,
    /// The bend of decay and release, -1 to 1 (c = 5 k); 0 straight lines.
    curve: f32 = 1.0,
    /// The bend of the attack, -1 to 1 (c = 5 k); ATTACK_ANALOG the analog charge.
    attack_curve: f32 = ATTACK_ANALOG,

    pub fn eql(a: Params, b: Params) bool {
        return a.attack_s == b.attack_s and a.decay_s == b.decay_s and a.sustain == b.sustain and
            a.release_s == b.release_s and a.curve == b.curve and a.attack_curve == b.attack_curve;
    }
};

/// c of a segment at a curve of 1.
pub const CURVE_C: f32 = 5.0;
/// The attack curve whose c is ln 3: the charge of a capacitor towards 1.5.
pub const ATTACK_ANALOG: f32 = 1.0986123 / CURVE_C;
/// Below this |c| a segment is a straight line.
const LINEAR_C: f32 = 1e-4;
/// A sustain moved while it is held is approached in this time.
pub const APPROACH_S: f32 = 0.005;
/// The steps of a segment between two values from its closed form.
const ANCHOR: usize = 128;

/// S(x) for x in [0, 1].
pub fn shape(x: f32, c: f32) f32 {
    if (@abs(c) < LINEAR_C) return x;
    return (1.0 - @exp(-c * x)) / (1.0 - @exp(-c));
}

/// The x in [0, 1] at which S(x) = y (y in [0, 1]).
pub fn shape_inverse(y: f32, c: f32) f32 {
    const v = std.math.clamp(y, 0.0, 1.0);
    if (@abs(c) < LINEAR_C) return v;
    const inner = 1.0 - v * (1.0 - @exp(-c));
    return std.math.clamp(-@log(@max(inner, 1e-30)) / c, 0.0, 1.0);
}

/// One segment on its own (a glide): the values at positions pos + 1 to
/// pos + out.len, `to` from its end on. Returns how many lay before its end.
pub fn fill_segment(from: f32, to: f32, len: f32, c: f32, pos: f32, out: []f32) usize {
    const room = len - pos;
    const inside: usize = if (room <= 0.0) 0 else @min(out.len, @as(usize, @intFromFloat(@floor(room))));
    const span = to - from;
    if (@abs(c) < LINEAR_C) {
        const step = span / len;
        const base = from + span * (pos / len);
        var k: f32 = 0.0;
        for (out[0..inside]) |*o| {
            k += 1.0;
            o.* = base + step * k;
        }
    } else {
        const kk = 1.0 / (1.0 - @exp(-c));
        const a = from + span * kk;
        const b = -span * kk;
        const r = @exp(-c / len);
        var done: usize = 0;
        while (done < inside) {
            const m = @min(inside - done, ANCHOR);
            var u = @exp(-c * (pos + @as(f32, @floatFromInt(done))) / len);
            for (out[done .. done + m]) |*o| {
                u *= r;
                o.* = a + b * u;
            }
            done += m;
        }
    }
    if (inside > 0 and pos + @as(f32, @floatFromInt(inside)) >= len - 1e-3) out[inside - 1] = to;
    @memset(out[inside..], to);
    return inside;
}

pub const ModEnvelope = struct {
    stage: Stage = .idle,
    /// Samples into the segment, before the next sample. May be just below
    /// zero: a segment entered within a sample keeps the rest of it.
    pos: f32 = 0.0,
    from: f32 = 0.0,
    to: f32 = 0.0,
    len: f32 = 1.0,
    c: f32 = 0.0,
    /// The sustain level in effect.
    sustain: f32 = 0.0,
    /// The decay stage runs the approach to a moved sustain, not the decay
    /// from full (a flag: an approach may set off from exactly 1).
    approaching: bool = false,
    params: Params = .{},
    sample_rate: f32 = 48_000.0,

    fn samples(self: *const ModEnvelope, seconds: f32) f32 {
        // A time of 0.01 s is 479.99998 samples in f32: within a thousandth
        // of a whole number it is that number, so the segment ends on the
        // sample it names.
        const n = @max(1.0, seconds * self.sample_rate);
        const whole = @round(n);
        return if (@abs(n - whole) < 1e-3) whole else n;
    }

    fn c_attack(self: *const ModEnvelope) f32 {
        return std.math.clamp(self.params.attack_curve, -1.0, 1.0) * CURVE_C;
    }

    fn c_fall(self: *const ModEnvelope) f32 {
        return std.math.clamp(self.params.curve, -1.0, 1.0) * CURVE_C;
    }

    /// The value after the last sample given out (or skipped).
    pub fn value(self: *const ModEnvelope) f32 {
        return switch (self.stage) {
            .idle => 0.0,
            .sustain => self.sustain,
            else => self.from + (self.to - self.from) * shape(std.math.clamp(self.pos / self.len, 0.0, 1.0), self.c),
        };
    }

    fn enter_attack(self: *ModEnvelope, level: f32) void {
        self.stage = .attack;
        self.from = 0.0;
        self.to = 1.0;
        self.c = self.c_attack();
        self.len = self.samples(self.params.attack_s);
        self.pos = shape_inverse(level, self.c) * self.len;
    }

    /// The decay from full, entered `pos` samples in.
    fn enter_decay(self: *ModEnvelope, pos: f32) void {
        if (self.sustain >= 1.0) {
            self.stage = .sustain;
            return;
        }
        self.stage = .decay;
        self.approaching = false;
        self.from = 1.0;
        self.to = self.sustain;
        self.c = self.c_fall();
        self.len = self.samples(self.params.decay_s);
        self.pos = pos;
    }

    /// From `level` to the sustain in APPROACH_S, in a straight line.
    fn enter_approach(self: *ModEnvelope, level: f32) void {
        self.stage = .decay;
        self.approaching = true;
        self.from = level;
        self.to = self.sustain;
        self.c = 0.0;
        self.len = self.samples(APPROACH_S);
        self.pos = 0.0;
    }

    fn enter_release(self: *ModEnvelope, level: f32) void {
        self.stage = .release;
        self.from = 1.0;
        self.to = 0.0;
        self.c = self.c_fall();
        self.len = self.samples(self.params.release_s);
        self.pos = shape_inverse(1.0 - level, self.c) * self.len;
    }

    /// A new note: from zero.
    pub fn start(self: *ModEnvelope, params: Params, sample_rate: f32) void {
        self.params = params;
        self.sample_rate = sample_rate;
        self.sustain = std.math.clamp(params.sustain, 0.0, 1.0);
        self.enter_attack(0.0);
    }

    /// Struck again: the attack from where the envelope is.
    pub fn retrigger(self: *ModEnvelope) void {
        self.enter_attack(self.value());
    }

    /// The key is let go: the release from where the envelope is.
    pub fn release(self: *ModEnvelope) void {
        if (self.stage == .idle or self.stage == .release) return;
        self.enter_release(self.value());
    }

    /// New controls under a sounding note: the segment it is in goes on at
    /// its new rate and curve from the value it has (nothing jumps). A
    /// sustain moved while it is held is approached in APPROACH_S.
    pub fn set_params(self: *ModEnvelope, params: Params) void {
        if (Params.eql(params, self.params)) return;
        const level = self.value();
        const in_approach = self.stage == .decay and self.approaching;
        self.params = params;
        const sustain_new = std.math.clamp(params.sustain, 0.0, 1.0);
        const sustain_moved = sustain_new != self.sustain;
        self.sustain = sustain_new;
        switch (self.stage) {
            .idle => {},
            .attack => self.enter_attack(level),
            .decay => {
                if (in_approach or (sustain_moved and (level < sustain_new or sustain_new >= 1.0))) {
                    self.enter_approach(level);
                } else {
                    // On the curve from full to the sustain, where it has this level.
                    const along = (1.0 - level) / (1.0 - sustain_new);
                    self.enter_decay(0.0);
                    if (self.stage == .decay) self.pos = shape_inverse(along, self.c) * self.len;
                }
            },
            .sustain => if (sustain_moved) self.enter_approach(level),
            .release => self.enter_release(level),
        }
    }

    /// The end of the segment, `excess` samples beyond it (zero or less): on to the next stage.
    fn next_stage(self: *ModEnvelope, excess: f32) void {
        switch (self.stage) {
            .attack => self.enter_decay(excess),
            .decay => {
                self.stage = .sustain;
            },
            .release => {
                self.stage = .idle;
                self.pos = 0.0;
            },
            .idle, .sustain => {},
        }
    }

    /// The next `out.len` values.
    pub fn render(self: *ModEnvelope, out: []f32) void {
        var i: usize = 0;
        while (i < out.len) {
            switch (self.stage) {
                .idle => {
                    @memset(out[i..], 0.0);
                    return;
                },
                .sustain => {
                    @memset(out[i..], self.sustain);
                    return;
                },
                .attack, .decay, .release => {
                    // The samples of this segment in this block: those at
                    // positions up to its end, the last exactly at it.
                    const room: f32 = self.len - self.pos;
                    const whole: usize = if (room <= 0.0) 0 else @intFromFloat(@floor(room));
                    const n = @min(out.len - i, whole);
                    const span = self.to - self.from;
                    if (@abs(self.c) < LINEAR_C) {
                        // From the position itself, not summed up step by step.
                        const step = span / self.len;
                        const base = self.from + span * (self.pos / self.len);
                        var k: f32 = 0.0;
                        for (out[i .. i + n]) |*o| {
                            k += 1.0;
                            o.* = base + step * k;
                        }
                    } else {
                        const k = 1.0 / (1.0 - @exp(-self.c));
                        const a = self.from + span * k;
                        const b = -span * k;
                        const r = @exp(-self.c / self.len);
                        // u from its closed form every ANCHOR samples: the
                        // rounding of the steps never adds up over more.
                        var done: usize = 0;
                        while (done < n) {
                            const m = @min(n - done, ANCHOR);
                            const at = self.pos + @as(f32, @floatFromInt(done));
                            var u = @exp(-self.c * at / self.len);
                            for (out[i + done .. i + done + m]) |*o| {
                                u *= r;
                                o.* = a + b * u;
                            }
                            done += m;
                        }
                    }
                    i += n;
                    self.pos += @floatFromInt(n);
                    if (self.pos >= self.len - 1e-3) {
                        // Exactly on its end.
                        if (n > 0) out[i - 1] = self.to;
                        self.next_stage(self.pos - self.len);
                    } else if (i < out.len and n == whole) {
                        // The end lies within the next sample.
                        self.next_stage(self.pos - self.len);
                    }
                },
            }
        }
    }

    /// `n` samples on, without giving them out: a few comparisons, whatever n is.
    pub fn skip(self: *ModEnvelope, n: usize) void {
        var left: f32 = @floatFromInt(n);
        while (left > 0.0) {
            switch (self.stage) {
                .idle, .sustain => return,
                .attack, .decay, .release => {
                    const room = self.len - self.pos;
                    if (left < room) {
                        self.pos += left;
                        return;
                    }
                    left -= @max(0.0, room);
                    self.pos = self.len;
                    self.next_stage(0.0);
                },
            }
        }
    }

    pub fn active(self: *const ModEnvelope) bool {
        return self.stage != .idle;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;
const FS: f32 = 48_000.0;

fn exact(from: f32, to: f32, x: f64, c: f64) f64 {
    const s = if (@abs(c) < 1e-4) x else (1.0 - @exp(-c * x)) / (1.0 - @exp(-c));
    return @as(f64, from) + (@as(f64, to) - @as(f64, from)) * s;
}

test "mod envelope: every segment follows its closed form and ends on its target at its time" {
    for ([_]f32{ -1.0, 0.0, 0.5, 1.0 }) |curve| {
        var env = ModEnvelope{};
        const p = Params{ .attack_s = 0.01, .decay_s = 0.02, .sustain = 0.25, .release_s = 0.05, .curve = curve, .attack_curve = -0.5 * curve };
        env.start(p, FS);
        var buf: [2400]f32 = undefined;
        env.render(&buf);
        const a: usize = 480;
        const d: usize = 960;
        const c_a: f64 = -0.5 * @as(f64, curve) * CURVE_C;
        const c_d: f64 = @as(f64, curve) * CURVE_C;
        var worst: f64 = 0.0;
        for (buf, 0..) |v, i| {
            const n: f64 = @floatFromInt(i + 1);
            const want = if (i + 1 <= a)
                exact(0.0, 1.0, n / 480.0, c_a)
            else if (i + 1 <= a + d)
                exact(1.0, 0.25, (n - 480.0) / 960.0, c_d)
            else
                0.25;
            worst = @max(worst, @abs(@as(f64, v) - want));
        }
        try testing.expect(worst < 2e-5);
        // On its targets exactly, at its times.
        try testing.expectEqual(@as(f32, 1.0), buf[a - 1]);
        try testing.expectEqual(@as(f32, 0.25), buf[a + d - 1]);
        try testing.expectEqual(Stage.sustain, env.stage);
        env.release();
        var tail: [2401]f32 = undefined;
        env.render(&tail);
        // From 0.25 the release takes the rest of the curve from full.
        const rest = 1.0 - shape_inverse(0.75, @floatCast(c_d));
        const end: usize = @intFromFloat(@ceil(rest * 2400.0));
        try testing.expectEqual(Stage.idle, env.stage);
        try testing.expectEqual(@as(f32, 0.0), tail[end]);
        try testing.expect(tail[end - 2] > 0.0);
    }
}

test "mod envelope: at ATTACK_ANALOG the attack is the charge of a capacitor towards 1.5" {
    var env = ModEnvelope{};
    env.start(.{ .attack_s = 0.1, .attack_curve = ATTACK_ANALOG }, FS);
    var buf: [4800]f32 = undefined;
    env.render(&buf);
    const tau: f64 = 4800.0 / @log(3.0);
    for (buf, 0..) |v, i| {
        const t: f64 = @floatFromInt(i + 1);
        try testing.expectApproxEqAbs(1.5 * (1.0 - @exp(-t / tau)), @as(f64, v), 2e-5);
    }
}

test "mod envelope: struck again it starts its attack where it is, without a step" {
    var env = ModEnvelope{};
    env.start(.{ .attack_s = 0.01, .decay_s = 0.1, .sustain = 0.3, .release_s = 0.2 }, FS);
    var buf: [3000]f32 = undefined;
    env.render(&buf);
    env.release();
    env.render(buf[0..1000]);
    const before = buf[999];
    try testing.expect(before > 0.05 and before < 0.3);
    env.retrigger();
    var next: [1]f32 = undefined;
    env.render(&next);
    // One sample of the attack on from where it was: up by about one
    // sample's worth of an attack of 10 ms near that level.
    try testing.expect(next[0] > before);
    try testing.expect(next[0] - before < 0.01);
    try testing.expectEqual(Stage.attack, env.stage);
}

test "mod envelope: skipped it arrives where rendering arrives, in the same stage" {
    const p = Params{ .attack_s = 0.004, .decay_s = 0.03, .sustain = 0.4, .release_s = 0.02, .curve = 0.7 };
    var a = ModEnvelope{};
    var b = ModEnvelope{};
    a.start(p, FS);
    b.start(p, FS);
    var buf: [128]f32 = undefined;
    for (0..20) |block| {
        if (block == 12) {
            a.release();
            b.release();
        }
        a.render(&buf);
        b.skip(buf.len);
        try testing.expectEqual(a.stage, b.stage);
        try testing.expectApproxEqAbs(a.value(), b.value(), 1e-5);
        try testing.expectApproxEqAbs(buf[127], b.value(), 1e-5);
    }
}

test "mod envelope: controls moved under a note change no value, a moved sustain is approached" {
    var env = ModEnvelope{};
    var p = Params{ .attack_s = 0.02, .decay_s = 0.05, .sustain = 0.5, .release_s = 0.1 };
    env.start(p, FS);
    var buf: [600]f32 = undefined;
    env.render(&buf);
    for ([_]f32{ 0.005, 0.2 }) |attack| {
        const before = env.value();
        p.attack_s = attack;
        env.set_params(p);
        try testing.expectApproxEqAbs(before, env.value(), 1e-5);
    }
    var rest: [9600]f32 = undefined;
    env.render(&rest);
    try testing.expectEqual(Stage.sustain, env.stage);
    p.sustain = 0.9;
    env.set_params(p);
    var prev = env.value();
    env.render(&rest);
    var largest: f32 = 0.0;
    for (rest) |v| {
        largest = @max(largest, @abs(v - prev));
        prev = v;
    }
    try testing.expectApproxEqAbs(@as(f32, 0.9), env.value(), 1e-6);
    // 0.4 in 5 ms: 0.4 / 240 a sample.
    try testing.expect(largest < 0.4 / 239.0);
}

test "mod envelope: a sustain of 1 holds full after the attack, values stay in [0, 1]" {
    var env = ModEnvelope{};
    env.start(.{ .attack_s = 0.001, .decay_s = 0.01, .sustain = 1.0, .release_s = 0.001, .curve = -1.0 }, FS);
    var buf: [2000]f32 = undefined;
    env.render(&buf);
    for (buf) |v| try testing.expect(v >= 0.0 and v <= 1.0);
    try testing.expectEqual(@as(f32, 1.0), buf[1999]);
    env.release();
    env.render(&buf);
    for (buf) |v| try testing.expect(v >= 0.0 and v <= 1.0);
    try testing.expectEqual(Stage.idle, env.stage);
}

test "mod envelope (review K3): an approach that sets off from full stays an approach when the controls move" {
    var env = ModEnvelope{};
    var p = Params{ .attack_s = 0.001, .decay_s = 0.001, .sustain = 1.0, .release_s = 0.1 };
    env.start(p, FS);
    var buf: [480]f32 = undefined;
    env.render(&buf);
    try testing.expectEqual(Stage.sustain, env.stage);
    p.sustain = 0.5;
    env.set_params(p);
    p.decay_s = 9.0;
    env.set_params(p);
    // Still the 5 ms approach (240 samples), not a decay of 9 s.
    env.render(&buf);
    try testing.expectEqual(Stage.sustain, env.stage);
    try testing.expectEqual(@as(f32, 0.5), env.value());
}
