//! Whether an audio server's graph went on without us.
//!
//! PipeWire calls a stream once a cycle. When the machine wakes the audio
//! thread too late, the cycle is over: the server plays nothing of ours in it
//! and calls again for a later one. No error comes back, so the engine
//! counted no xrun where the output had a gap (measured on a busy desktop:
//! 63 in 24 s, none told).
//!
//! The graph says where it stands with every call: `ticks`, its position, and
//! `now`, when the cycle began. From one call to the next both go on by the
//! frames the first one was asked for, whatever the thread's own lateness. By
//! more than half of that again, and cycles were missed between them.

const std = @import("std");

pub const Cycles = struct {
    known: bool = false,
    now_ns: i64 = 0,
    ticks: u64 = 0,
    /// How long the last call's frames play.
    asked_ns: f64 = 0,

    /// What the graph says at a call, and what it is called for.
    pub const Call = struct {
        now_ns: i64,
        ticks: u64,
        /// Ticks a second; not the stream's rate where the server converts.
        ticks_rate: f64,
        frames: u32,
        rate: u32,
    };

    /// The audio thread, at every call: whether the graph went through a cycle
    /// or more since the last one.
    ///
    /// Both have to say so. `ticks` alone jumps when another device leads the
    /// graph, `now` alone jitters.
    pub fn missed(self: *Cycles, call: Call) bool {
        const before = self.*;
        self.* = .{
            .known = call.ticks_rate > 0 and call.rate > 0,
            .now_ns = call.now_ns,
            .ticks = call.ticks,
            .asked_ns = @as(f64, @floatFromInt(call.frames)) * std.time.ns_per_s / @as(f64, @floatFromInt(@max(call.rate, 1))),
        };
        if (!before.known or !self.known) return false;
        const ticks_ns = @as(f64, @floatFromInt(call.ticks -| before.ticks)) * std.time.ns_per_s / call.ticks_rate;
        const now_ns: f64 = @floatFromInt(call.now_ns -| before.now_ns);
        return @min(ticks_ns, now_ns) > 1.5 * before.asked_ns;
    }

    /// The stream paused or began: what lies between is no missed cycle.
    pub fn forget(self: *Cycles) void {
        self.known = false;
    }
};

const testing = std.testing;

/// Calls for `frames` each, at the cycles `at` (in periods of 128 at 48 kHz) of a graph at `ticks_rate`: how many missed one before them.
fn count(at: []const f64, frames: u32, ticks_rate: f64) u32 {
    var cycles: Cycles = .{};
    var n: u32 = 0;
    for (at) |k| {
        const seconds = k * 128.0 / 48_000.0;
        const call = Cycles.Call{ .now_ns = @intFromFloat(5e9 + seconds * 1e9), .ticks = @intFromFloat(@round(1e6 + seconds * ticks_rate)), .ticks_rate = ticks_rate, .frames = frames, .rate = 48_000 };
        n += @intFromBool(cycles.missed(call));
    }
    return n;
}

test "graph cycles: each gap counts once, however many cycles it takes" {
    try testing.expectEqual(@as(u32, 0), count(&.{ 0, 1, 2, 3, 4, 5 }, 128, 48_000));
    try testing.expectEqual(@as(u32, 1), count(&.{ 0, 1, 3, 4, 5 }, 128, 48_000));
    try testing.expectEqual(@as(u32, 2), count(&.{ 0, 1, 8, 9, 11, 12 }, 128, 48_000));
    // Behind a gap the server calls twice in one cycle to fill its queue.
    try testing.expectEqual(@as(u32, 1), count(&.{ 0, 1, 3, 3, 4, 5 }, 128, 48_000));
}

test "graph cycles: a graph at another rate is measured in its own ticks" {
    try testing.expectEqual(@as(u32, 0), count(&.{ 0, 1, 2, 3, 4, 5 }, 128, 44_100));
    try testing.expectEqual(@as(u32, 1), count(&.{ 0, 1, 2, 4, 5, 6 }, 128, 44_100));
}

test "graph cycles: a new period, a pause and another device in the lead are no missed cycle" {
    var cycles: Cycles = .{};
    const call = struct {
        fn at(now_ms: f64, ticks: u64, frames: u32) Cycles.Call {
            return .{ .now_ns = @intFromFloat(now_ms * 1e6), .ticks = ticks, .ticks_rate = 48_000, .frames = frames, .rate = 48_000 };
        }
    }.at;
    // 128 to 1024 and back: the time to the next call is that of the last one's frames.
    try testing.expect(!cycles.missed(call(100.0, 4800, 128)));
    try testing.expect(!cycles.missed(call(102.667, 4928, 1024)));
    try testing.expect(!cycles.missed(call(124.0, 5952, 128)));
    try testing.expect(!cycles.missed(call(126.667, 6080, 128)));
    // Another device leads: its position is another, forwards or back.
    try testing.expect(!cycles.missed(call(129.333, 9_000_000, 128)));
    try testing.expect(!cycles.missed(call(132.0, 77, 128)));
    // The device's clock jitters: the cycle began late, none is missing.
    try testing.expect(!cycles.missed(call(137.0, 205, 128)));
    // A pause of a second, said so, and the same one not said.
    cycles.forget();
    try testing.expect(!cycles.missed(call(1137.0, 48_205, 128)));
    try testing.expect(cycles.missed(call(2137.0, 96_205, 128)));
    // The server says nothing yet (the stream has just begun).
    try testing.expect(!cycles.missed(.{ .now_ns = 0, .ticks = 0, .ticks_rate = 0, .frames = 128, .rate = 48_000 }));
    try testing.expect(!cycles.missed(call(9000.0, 500_000, 128)));
}
