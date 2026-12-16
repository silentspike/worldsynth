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
