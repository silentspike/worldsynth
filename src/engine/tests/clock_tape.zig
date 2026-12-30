//! A MIDI clock played into an engine block by block: the bytes and the times
//! they come at, as a cable brings them, through the follower the standalone
//! runs.

const std = @import("std");
const midi_clock = @import("../../io/midi_clock.zig");
const engine_zig = @import("../engine.zig");
const Engine = engine_zig.Engine;
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;

pub const TICK: u8 = 0xF8;
pub const START: u8 = 0xFA;
pub const CONTINUE: u8 = 0xFB;
pub const STOP: u8 = 0xFC;

/// The time the first block begins at (ns).
pub const ORIGIN: f64 = 1e9;

pub const Tape = struct {
    at: [1024]f64 = undefined,
    bytes: [1024]u8 = undefined,
    count: usize = 0,
    /// The time the next tick comes at.
    now: f64 = ORIGIN,

    pub fn add(self: *Tape, byte: u8, at: f64) void {
        self.at[self.count] = at;
        self.bytes[self.count] = byte;
        self.count += 1;
    }

    /// `n` ticks at `bpm`, the first at `now`.
    pub fn ticks(self: *Tape, n: usize, bpm: f64) void {
        for (0..n) |_| {
            self.add(TICK, self.now);
            self.now += 60e9 / (24.0 * bpm);
        }
    }

    /// Play it to `rig` and `eng` in blocks of `frames` until `until`. The
    /// engine's log of notes begins with the block Start comes in (an
    /// arpeggiator plays on its own before), its frame 0 at ORIGIN.
    pub fn play(self: *const Tape, rig: *midi_clock.TestRig, eng: *Engine, frames: u32, until: f64) void {
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        const span = @as(f64, @floatFromInt(frames)) * 1e9 / @as(f64, eng.sample_rate);
        eng.test_notes.frame = 0;
        var next: usize = 0;
        var to = ORIGIN;
        while (to < until) {
            to += span;
            while (next < self.count and self.at[next] <= to) : (next += 1) {
                rig.device.offer(self.bytes[next], @intFromFloat(self.at[next]));
                if (self.bytes[next] == START) eng.test_notes.count = 0;
            }
            rig.follower.lead(eng, @intFromFloat(to), frames);
            for (0..frames / BLOCK_SIZE) |_| eng.process(&l, &r, BLOCK_SIZE);
        }
    }

    /// The time of a frame of the engine's log.
    pub fn time_of(eng: *const Engine, frame: u64) f64 {
        return ORIGIN + @as(f64, @floatFromInt(frame)) * 1e9 / @as(f64, eng.sample_rate);
    }

    /// The tick of the song that sounds at `t`, between two by their times;
    /// the first on the tape is tick 0.
    pub fn tick_at(self: *const Tape, t: f64) f64 {
        var n: f64 = -1;
        var before: f64 = 0;
        for (self.at[0..self.count], self.bytes[0..self.count]) |at, byte| {
            if (byte != TICK) continue;
            if (at > t) return if (n < 0) -1 else n + (t - before) / (at - before);
            n += 1;
            before = at;
        }
        return n;
    }
};

/// The song set anew while it plays, as the follower sets it from a quarter
/// of a beat on (midi_clock.steer): from beat 8 for `phase` 24ths more than
/// two beats, then `off` beats away, for two beats more. `eng` plays
/// sixteenths from the next block on. In both stretches every sixteenth it
/// comes by begins one note, on its own frame, and none of the stretch left
/// out or come by again begins another. A note ends before the next, the one
/// that sounds at the jump by the first sample behind it.
pub fn expect_steps_across_a_jump(eng: *Engine, off: f64, phase: usize, note_of: *const fn (step: i64) u7) !void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    const step = @as(f64, BLOCK_SIZE) * 2.0 / @as(f64, eng.sample_rate); // 120 bpm
    const before: usize = @intFromFloat(@round((2.0 + (@as(f64, @floatFromInt(phase)) + 0.3) / 24.0) / step));
    const after: usize = @intFromFloat(@round(2.0 / step));
    const starts = [2]f64{ 8.0, 8.0 + @as(f64, @floatFromInt(before)) * step + off };
    eng.set_host_tempo(120.0);
    eng.test_notes.count = 0;
    const origin = eng.test_notes.frame;
    for (starts, [2]usize{ before, after }) |start, n| for (0..n) |b| {
        eng.set_host_position(start + @as(f64, @floatFromInt(b)) * step);
        eng.process(&l, &r, BLOCK_SIZE);
    };
    errdefer std.debug.print("\n  {d:.2} beats away, {d} ticks after the beat\n", .{ off, phase });
    const jump = origin + before * BLOCK_SIZE;
    var sounding: ?u7 = null;
    var stretch: usize = 0;
    var k: i64 = 32; // beat 8
    for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
        if (stretch == 0 and e.frame >= jump) {
            // All of the first were played.
            try std.testing.expect(@as(f64, @floatFromInt(k)) * 0.25 > starts[1] - off - 1e-4);
            stretch = 1;
            k = @intFromFloat(@ceil(starts[1] * 4.0 - 1e-6));
        }
        if (!e.on) {
            if (sounding == e.note) sounding = null;
            continue;
        }
        if (sounding != null) return error.TwoNotesAtOnce;
        sounding = e.note;
        const from = if (stretch == 0) origin else jump;
        const at = @as(f64, @floatFromInt(from)) + (@as(f64, @floatFromInt(k)) * 0.25 - starts[stretch]) / step * BLOCK_SIZE;
        try std.testing.expectApproxEqAbs(at, @as(f64, @floatFromInt(e.frame)), 1.5);
        try std.testing.expectEqual(note_of(k), e.note);
        k += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), stretch);
    try std.testing.expect(@as(f64, @floatFromInt(k)) * 0.25 > starts[1] + @as(f64, @floatFromInt(after)) * step - 1e-4);
}

/// Every note begun in the engine's log has ended.
pub fn expect_none_left(eng: *const Engine) !void {
    var sounding = [_]bool{false} ** 128;
    for (eng.test_notes.entries[0..eng.test_notes.count]) |e| sounding[e.note] = e.on;
    for (sounding) |s| try std.testing.expect(!s);
}

/// Offsets the follower does not catch up with, and places between two steps.
pub const JUMPS = [_]f64{ 0.26, 0.5, 1.1, -0.26, -0.5, -1.1 };
