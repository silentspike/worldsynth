//! The mod recorder: a gesture of the XY pad, played back into Macro 1 and
//! Macro 2.
//!
//! The UI records where the pad was and keeps the corners of the move: up to
//! KNOTS points (when, x, y), placed where a straight line between its
//! neighbours would miss the hand the most. Points spread evenly lose a
//! quick wiggle (at three points a cycle they are off by half its swing and
//! beat against it); corners keep every turn of the hand, a hold is two
//! points and a jump is two points at one time.
//!
//! A loop whose end is not where it began would jump. Over the last SEAM_S
//! of the loop the difference between the first and the last point is faded
//! in, so the loop arrives on its first value exactly at its end. A gesture
//! that ends where it began is left as it is.
//!
//! Every other jump is led over in the SEAM_S that follow it: the start of
//! the gesture (from where the knobs stand), a key that starts it again, a
//! gesture held at its end that is put into a loop, and the stop (back to
//! the knobs). Only a jump the hand itself made stays a jump.

const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");

pub const KNOTS: usize = param.MOD_REC_KNOTS;
/// How long the way back to the first value of a loop takes.
pub const SEAM_S: f32 = 0.030;
/// The seam is never more than this part of the loop.
pub const SEAM_PART: f32 = 0.25;
pub const MIN_LENGTH_S: f32 = 0.05;
pub const MAX_LENGTH_S: f32 = 120.0;

/// The corners of a gesture as they stand in the parameters: KNOTS times
/// (when, x, y).
pub const Gesture = struct {
    raw: []const f64,

    pub fn of(values: []const f64) Gesture {
        std.debug.assert(values.len >= param.MOD_REC_BASE + 3 * KNOTS);
        return .{ .raw = values[param.MOD_REC_BASE..][0 .. 3 * KNOTS] };
    }

    /// A value of the state as a position: not a number is nothing, the rest is held within 0 to 1.
    inline fn clean(value: f64) f32 {
        return if (value == value) @floatCast(std.math.clamp(value, 0.0, 1.0)) else 0.0;
    }

    inline fn when(self: Gesture, knot: usize) f32 {
        return clean(self.raw[3 * knot]);
    }

    inline fn where(self: Gesture, knot: usize) [2]f32 {
        return .{ clean(self.raw[3 * knot + 1]), clean(self.raw[3 * knot + 2]) };
    }

    /// Where the two macros are at `phase` (0 to 1) of the gesture: on the
    /// straight line between the corner before and the corner after. A
    /// corner that stands earlier than the one before it counts as at the
    /// same time.
    pub fn at(self: Gesture, phase: f32) [2]f32 {
        var time = self.when(0);
        if (!(phase > time)) return self.where(0);
        var knot: usize = 0;
        while (knot + 1 < KNOTS) : (knot += 1) {
            const next = @max(time, self.when(knot + 1));
            if (phase < next) {
                const along = (phase - time) / (next - time);
                const from = self.where(knot);
                const to = self.where(knot + 1);
                return .{ from[0] + (to[0] - from[0]) * along, from[1] + (to[1] - from[1]) * along };
            }
            time = next;
        }
        return self.where(KNOTS - 1);
    }

    /// The gesture as it is played: once as it is, in a loop with its end
    /// led back to its beginning.
    pub fn playing_at(self: Gesture, phase: f32, length_s: f32, loop: bool) [2]f32 {
        var out = self.at(phase);
        if (!loop) return out;
        const seam = @min(SEAM_S / length_s, SEAM_PART);
        const into = phase - (1.0 - seam);
        if (!(into > 0.0)) return out;
        const weight = 0.5 - 0.5 * @cos(std.math.pi * @min(into / seam, 1.0));
        const first = self.at(0.0);
        const last = self.at(1.0);
        inline for (0..2) |axis| {
            out[axis] = std.math.clamp(out[axis] + weight * (first[axis] - last[axis]), 0.0, 1.0);
        }
        return out;
    }
};

/// How long a round lasts: so many quarter notes at the tempo, or the
/// seconds it was recorded in. In double precision: a length that is off by
/// a part in 2^24 is off the beat by a fifth of a millisecond after an hour.
pub fn round_length(seconds: f64, beats: f64, bpm: f64) f64 {
    const length = if (beats >= 0.5 and bpm > 0.0) beats * 60.0 / bpm else seconds;
    return if (length == length) std.math.clamp(length, 0.0, MAX_LENGTH_S) else 0.0;
}

pub const Playback = struct {
    /// Where the round stands, 0 to 1. In double precision: block after
    /// block is added for hours, and a loop that runs with the tempo has to
    /// keep its period.
    phase: f64 = 0.0,
    playing: bool = false,
    /// A key was struck since the last block.
    key_struck: bool = false,
    /// The loop setting of the last block.
    looped: bool = false,
    /// Whether the last block put the macros somewhere (a gesture, or the
    /// way back to the knobs), and where.
    sounding: bool = false,
    last: [2]f32 = .{ 0.0, 0.0 },
    /// A jump that is being led over: how far the macros were from where
    /// they belong when it happened, and how far the way has come (0 to 1).
    offset: [2]f32 = .{ 0.0, 0.0 },
    blend: f32 = 1.0,

    pub const Settings = struct {
        play: bool,
        loop: bool,
        key_start: bool,
        length_s: f64,
    };

    /// One block: where the two macros stand at its beginning, or null when
    /// the macros are their knobs. `knobs` is where the knobs stand. Then
    /// the time moves on by `dt` seconds.
    pub fn advance(self: *Playback, gesture: Gesture, settings: Settings, knobs: [2]f32, dt: f64) ?[2]f32 {
        const struck = self.key_struck;
        self.key_struck = false;
        const wanted = settings.play and settings.length_s >= MIN_LENGTH_S;
        const before: [2]f32 = if (self.sounding) self.last else knobs;
        var jumped = false;
        if (wanted) {
            if (!self.playing) {
                self.playing = true;
                self.phase = 0.0;
                jumped = true;
            } else if (settings.key_start and struck) {
                self.phase = 0.0;
                jumped = true;
            } else if (settings.loop and !self.looped and self.phase >= 1.0) {
                // Held at its end and now put into a loop: it begins again.
                self.phase = 0.0;
                jumped = true;
            }
        } else if (self.playing) {
            self.playing = false;
            jumped = true;
        }
        self.looped = settings.loop;
        if (!wanted and !jumped and self.blend >= 1.0) {
            self.sounding = false;
            return null;
        }
        const length: f32 = @floatCast(settings.length_s);
        const target: [2]f32 = if (wanted) gesture.playing_at(@floatCast(self.phase), length, settings.loop) else knobs;
        if (jumped) {
            self.offset = .{ before[0] - target[0], before[1] - target[1] };
            self.blend = if (self.offset[0] == 0.0 and self.offset[1] == 0.0) 1.0 else 0.0;
        }
        var out = target;
        if (self.blend < 1.0) {
            const left = 0.5 + 0.5 * @cos(std.math.pi * self.blend);
            inline for (0..2) |axis| out[axis] = std.math.clamp(target[axis] + self.offset[axis] * left, 0.0, 1.0);
            self.blend = @min(1.0, self.blend + @as(f32, @floatCast(dt)) / SEAM_S);
        }
        if (wanted) {
            const step = dt / settings.length_s;
            self.phase = if (settings.loop) @mod(self.phase + step, 1.0) else @min(self.phase + step, 1.0);
        }
        self.last = out;
        self.sounding = true;
        return out;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

const State = [param.PARAM_COUNT]f64;

/// A state with the given corners (when, x, y); the corners left over stand at the end on the last values.
fn state_of(corners: []const [3]f64) State {
    var values: State = [_]f64{0.0} ** param.PARAM_COUNT;
    for (0..KNOTS) |knot| {
        const corner = if (knot < corners.len) corners[knot] else [3]f64{ 1.0, corners[corners.len - 1][1], corners[corners.len - 1][2] };
        inline for (0..3) |field| values[param.MOD_REC_BASE + 3 * knot + field] = corner[field];
    }
    return values;
}

test "mod recorder: a gesture goes through its corners and is a straight line between them" {
    const values = state_of(&.{ .{ 0.0, 0.2, 0.9 }, .{ 0.25, 0.8, 0.9 }, .{ 0.5, 0.4, 0.1 }, .{ 1.0, 0.6, 0.5 } });
    const gesture = Gesture.of(&values);
    const through = [_][3]f32{ .{ 0.0, 0.2, 0.9 }, .{ 0.25, 0.8, 0.9 }, .{ 0.5, 0.4, 0.1 }, .{ 1.0, 0.6, 0.5 } };
    for (through) |corner| {
        const got = gesture.at(corner[0]);
        try std.testing.expectApproxEqAbs(corner[1], got[0], 1e-6);
        try std.testing.expectApproxEqAbs(corner[2], got[1], 1e-6);
    }
    // Half way between two corners: half way between their values.
    const mid = gesture.at(0.125);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mid[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), mid[1], 1e-6);
    // Between two corners the gesture never leaves what lies between them.
    var phase: f32 = 0.0;
    while (phase <= 1.0) : (phase += 0.001) {
        const got = gesture.at(phase);
        try std.testing.expect(got[0] >= 0.2 - 1e-6 and got[0] <= 0.8 + 1e-6);
        try std.testing.expect(got[1] >= 0.1 - 1e-6 and got[1] <= 0.9 + 1e-6);
    }
}

test "mod recorder: a hold stays put, and a jump is a jump" {
    // Rest at 0.3, then (two corners at one time) at once to 0.9, rest there.
    const values = state_of(&.{ .{ 0.0, 0.3, 0.0 }, .{ 0.5, 0.3, 0.0 }, .{ 0.5, 0.9, 1.0 }, .{ 1.0, 0.9, 1.0 } });
    const gesture = Gesture.of(&values);
    var phase: f32 = 0.0;
    while (phase < 0.5) : (phase += 0.01) {
        try std.testing.expectEqual(@as(f32, 0.3), gesture.at(phase)[0]);
    }
    try std.testing.expectEqual(@as(f32, 0.3), gesture.at(0.4999)[0]);
    try std.testing.expectEqual(@as(f32, 0.9), gesture.at(0.5)[0]);
    try std.testing.expectEqual(@as(f32, 1.0), gesture.at(0.5)[1]);
    try std.testing.expectEqual(@as(f32, 0.9), gesture.at(0.75)[0]);
}

test "mod recorder: corners that run backwards, are out of range or are not numbers do no harm" {
    var values: State = [_]f64{0.0} ** param.PARAM_COUNT;
    var random = std.Random.DefaultPrng.init(7);
    const junk = [_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -3.0, 7.5, 1e300 };
    for (0..200) |_| {
        for (0..3 * KNOTS) |i| {
            const pick = random.random().uintLessThan(usize, 12);
            values[param.MOD_REC_BASE + i] = if (pick < junk.len) junk[pick] else random.random().float(f64) * 3.0 - 1.0;
        }
        const gesture = Gesture.of(&values);
        var phase: f32 = -0.2;
        while (phase <= 1.2) : (phase += 0.013) {
            for ([_]bool{ false, true }) |loop| {
                const got = gesture.playing_at(phase, 0.4, loop);
                inline for (0..2) |axis| try std.testing.expect(got[axis] >= 0.0 and got[axis] <= 1.0);
            }
        }
        const not_a_phase = gesture.playing_at(std.math.nan(f32), 1.0, true);
        try std.testing.expect(not_a_phase[0] >= 0.0 and not_a_phase[0] <= 1.0);
    }
}

test "mod recorder: a loop arrives on its first value at its end, without a jump" {
    // Macro 1 from 0 to 1 in a straight line: looped as it is, it would jump by 1.
    const values = state_of(&.{ .{ 0.0, 0.0, 1.0 }, .{ 1.0, 1.0, 0.25 } });
    const gesture = Gesture.of(&values);
    const length: f32 = 1.0;
    const dt: f32 = 128.0 / 44100.0;
    var playback = Playback{};
    const settings = Playback.Settings{ .play = true, .loop = true, .key_start = false, .length_s = length };
    // The knobs stand where the gesture begins: nothing but the loop to lead over.
    const knobs = [2]f32{ 0.0, 1.0 };
    var before = playback.advance(gesture, settings, knobs, dt).?;
    var largest = [2]f32{ 0.0, 0.0 };
    for (0..3 * 345) |_| {
        const now = playback.advance(gesture, settings, knobs, dt).?;
        inline for (0..2) |axis| largest[axis] = @max(largest[axis], @abs(now[axis] - before[axis]));
        before = now;
    }
    // The steepest part of the way back: pi/2 * jump * dt / SEAM_S, plus the gesture's own slope.
    const bound = 0.5 * std.math.pi * dt / SEAM_S + dt / length;
    try std.testing.expect(largest[0] <= bound * 1.01);
    try std.testing.expect(largest[1] <= 0.75 * bound * 1.01);
    try std.testing.expect(largest[0] > 0.1);
    // At the very end the loop is where it begins.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), gesture.playing_at(1.0, length, true)[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), gesture.playing_at(1.0, length, true)[1], 1e-6);
    // Before the seam the loop is the gesture, to the bit; played once it is the gesture to its end.
    var phase: f32 = 0.0;
    while (phase < 1.0 - SEAM_S / length) : (phase += 0.001) {
        try std.testing.expectEqual(gesture.at(phase), gesture.playing_at(phase, length, true));
    }
    try std.testing.expectEqual(@as(f32, 1.0), gesture.playing_at(1.0, length, false)[0]);
    // A short loop: the seam takes a quarter of it at most.
    const short: f32 = 0.06;
    try std.testing.expectEqual(gesture.at(0.74), gesture.playing_at(0.74, short, true));
    try std.testing.expect(gesture.playing_at(0.9, short, true)[0] < gesture.at(0.9)[0]);
}

test "mod recorder: a gesture that ends where it began is played in a loop as it is" {
    var corners: [KNOTS][3]f64 = undefined;
    for (0..KNOTS) |knot| {
        const when = @as(f64, @floatFromInt(knot)) / @as(f64, KNOTS - 1);
        corners[knot] = .{ when, 0.5 + 0.4 * @sin(2.0 * std.math.pi * when), 0.5 + 0.4 * @cos(2.0 * std.math.pi * when) };
    }
    corners[KNOTS - 1][1] = corners[0][1];
    corners[KNOTS - 1][2] = corners[0][2];
    const values = state_of(&corners);
    const gesture = Gesture.of(&values);
    var phase: f32 = 0.0;
    while (phase <= 1.0) : (phase += 0.0005) {
        try std.testing.expectEqual(gesture.at(phase), gesture.playing_at(phase, 2.0, true));
    }
}

test "mod recorder: played once it holds its end; stopped it gives the macros back; a key starts it again when asked" {
    const values = state_of(&.{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 1.0, 0.5 } });
    const gesture = Gesture.of(&values);
    const dt: f64 = 0.01;
    const knobs = [2]f32{ 0.0, 0.0 };
    var playback = Playback{};
    var settings = Playback.Settings{ .play = true, .loop = false, .key_start = false, .length_s = 0.5 };
    var last: [2]f32 = undefined;
    for (0..40) |_| last = playback.advance(gesture, settings, knobs, dt).?;
    try std.testing.expect(last[0] > 0.7 and last[0] < 0.85);
    for (0..40) |_| last = playback.advance(gesture, settings, knobs, dt).?;
    try std.testing.expectEqual([2]f32{ 1.0, 0.5 }, last);
    // A key without "key start": it stays at its end.
    playback.key_struck = true;
    try std.testing.expectEqual([2]f32{ 1.0, 0.5 }, playback.advance(gesture, settings, knobs, dt).?);
    // With it: from the beginning, led there within the seam, then the gesture again.
    settings.key_start = true;
    playback.key_struck = true;
    for (0..5) |_| last = playback.advance(gesture, settings, knobs, dt).?;
    try std.testing.expect(!playback.key_struck);
    try std.testing.expectApproxEqAbs(@as(f32, 0.08), last[0], 1e-5); // 40 ms into half a second
    try std.testing.expectApproxEqAbs(@as(f32, 0.04), last[1], 1e-5);
    // Stopped: back to the knobs within the seam, then nothing; the next start is from the beginning.
    settings.play = false;
    for (0..4) |_| _ = playback.advance(gesture, settings, knobs, dt);
    try std.testing.expectEqual(@as(?[2]f32, null), playback.advance(gesture, settings, knobs, dt));
    settings.play = true;
    try std.testing.expectEqual([2]f32{ 0.0, 0.0 }, playback.advance(gesture, settings, knobs, dt).?);
    // A gesture without a length does not play.
    settings.length_s = 0.0;
    for (0..4) |_| _ = playback.advance(gesture, settings, knobs, dt);
    try std.testing.expectEqual(@as(?[2]f32, null), playback.advance(gesture, settings, knobs, dt));
    settings.length_s = std.math.nan(f64);
    try std.testing.expectEqual(@as(?[2]f32, null), playback.advance(gesture, settings, knobs, dt));
}

test "mod recorder: no start, stop or restart moves a macro by more than the seam allows" {
    // A gesture that begins at the top and ends at the bottom, the knobs in
    // the middle: every change of what plays would be a jump.
    const values = state_of(&.{ .{ 0.0, 1.0, 0.0 }, .{ 1.0, 0.0, 1.0 } });
    const gesture = Gesture.of(&values);
    const dt: f64 = 128.0 / 44100.0;
    const knobs = [2]f32{ 0.5, 0.5 };
    // The steepest part of a lead-over of the whole range, plus the gesture's own slope.
    const length: f64 = 0.4;
    const bound: f32 = @floatCast(0.5 * std.math.pi * dt / SEAM_S + dt / length);
    var playback = Playback{};
    var settings = Playback.Settings{ .play = false, .loop = false, .key_start = true, .length_s = length };
    var before = knobs;
    var largest: f32 = 0.0;
    var jumps_led: usize = 0;
    const Step = struct {
        fn take(pb: *Playback, g: Gesture, s: Playback.Settings, k: [2]f32, d: f64, prev: *[2]f32, most: *f32) void {
            const now = pb.advance(g, s, k, d) orelse k;
            inline for (0..2) |axis| most.* = @max(most.*, @abs(now[axis] - prev.*[axis]));
            prev.* = now;
        }
    };
    // Start (from the knobs to the top).
    settings.play = true;
    for (0..40) |_| Step.take(&playback, gesture, settings, knobs, dt, &before, &largest);
    jumps_led += 1;
    // A key in the middle of the gesture.
    playback.key_struck = true;
    for (0..200) |_| Step.take(&playback, gesture, settings, knobs, dt, &before, &largest);
    jumps_led += 1;
    // It is held at its end now; put into a loop it begins again.
    try std.testing.expectEqual([2]f32{ 0.0, 1.0 }, before);
    settings.loop = true;
    for (0..60) |_| Step.take(&playback, gesture, settings, knobs, dt, &before, &largest);
    jumps_led += 1;
    // Stopped in the middle of a round: back to the knobs.
    settings.play = false;
    for (0..40) |_| Step.take(&playback, gesture, settings, knobs, dt, &before, &largest);
    jumps_led += 1;
    try std.testing.expectEqual(knobs, before);
    try std.testing.expectEqual(@as(?[2]f32, null), playback.advance(gesture, settings, knobs, dt));
    std.debug.print("\n[WP-497] mod recorder, {} changes of what plays: the largest step of a macro in a block is {d:.3} (the seam allows {d:.3}; a jump would be up to 1)\n", .{ jumps_led, largest, bound });
    try std.testing.expect(largest <= bound * 1.01);
    try std.testing.expect(largest > 0.05);
}

test "mod recorder: with the tempo a round lasts its beats, and a loop keeps its period for an hour" {
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), round_length(3.3, 4.0, 120.0), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), round_length(3.3, 4.0, 60.0), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 3.3), round_length(3.3, 0.0, 120.0), 1e-12);
    try std.testing.expectEqual(@as(f64, 0.0), round_length(std.math.nan(f64), 0.0, 120.0));
    try std.testing.expectEqual(@as(f64, MAX_LENGTH_S), round_length(1.0, 4000.0, 20.0));

    // Four beats at 133 beats a minute: a length that is no round number in
    // any precision. An hour of blocks of 128 samples at 44.1 kHz. (This is
    // the period only: where the loop stands against the bar of a host is
    // where PLAY was pressed.)
    const values = state_of(&.{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 1.0, 1.0 } });
    const gesture = Gesture.of(&values);
    const dt: f64 = 128.0 / 44100.0;
    const length = round_length(0.0, 4.0, 133.0);
    const settings = Playback.Settings{ .play = true, .loop = true, .key_start = false, .length_s = length };
    var playback = Playback{};
    const blocks: usize = 1_240_312;
    for (0..blocks) |_| _ = playback.advance(gesture, settings, .{ 0.0, 0.0 }, dt);
    const expected = @mod(@as(f64, @floatFromInt(blocks)) * dt / (4.0 * 60.0 / 133.0), 1.0);
    var off = @abs(playback.phase - expected);
    off = @min(off, 1.0 - off);
    // Within a hundredth of a millisecond after an hour.
    std.debug.print("\n[WP-497] mod recorder, loop of four beats at 133: off its period by {d:.6} ms after an hour\n", .{off * length * 1000.0});
    try std.testing.expect(off * length < 1e-5);
}

test "benchmark: mod recorder, one block" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var corners: [KNOTS][3]f64 = undefined;
    for (0..KNOTS) |knot| {
        const when = @as(f64, @floatFromInt(knot)) / @as(f64, KNOTS - 1);
        corners[knot] = .{ when, 0.5 + 0.4 * @sin(9.0 * when), 0.5 + 0.4 * @cos(5.0 * when) };
    }
    const values = state_of(&corners);
    const gesture = Gesture.of(&values);
    const settings = Playback.Settings{ .play = true, .loop = true, .key_start = false, .length_s = 0.5 };
    var playback = Playback{};
    const iters: usize = if (strict) 2_000_000 else 100_000;
    var sum: f32 = 0.0;
    var timer = try std.time.Timer.start();
    for (0..iters) |_| {
        const got = playback.advance(gesture, settings, .{ 0.5, 0.5 }, 128.0 / 44100.0).?;
        sum += got[0] + got[1];
    }
    const ns = timer.read() / iters;
    std.mem.doNotOptimizeAway(&sum);
    // Every block, sounding or at rest. A block has 2.9 ms.
    const budget: u64 = if (strict) 1_000 else 50_000;
    std.debug.print("\n[WP-497] mod recorder: {} ns a block (budget {} ns)\n", .{ ns, budget });
    try std.testing.expect(ns < budget);
}
