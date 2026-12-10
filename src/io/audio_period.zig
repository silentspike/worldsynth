//! The period the audio runs at and the latency it makes, as the window and
//! `engine_info` show them, for the servers that call the engine (PipeWire,
//! JACK): there the period is the server's, and it may change at any time.
//! The ALSA loop, which owns its device, reports its own.
//!
//! And the way back: what the window asks for, to whatever plays.

const std = @import("std");

/// The periods that can be asked for.
pub const SIZES = [_]u32{ 32, 64, 128, 256, 512, 1024 };

pub const ShownPeriod = struct {
    frames: *std.atomic.Value(u32),
    latency_us: *std.atomic.Value(u32),

    /// The audio thread: it was called for `frames`. What the server adds
    /// behind the one period is not known here.
    pub fn set(self: ShownPeriod, frames: u32, rate: u32) void {
        self.frames.store(frames, .release);
        self.latency_us.store(@intCast(@as(u64, frames) * std.time.us_per_s / @max(rate, 1)), .release);
    }
};

/// What an audio server was last called for, and who is shown it.
pub const Period = struct {
    frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    shown: ?ShownPeriod = null,

    /// The audio thread, once a call: two stores when the period changed.
    pub inline fn called(self: *Period, frames: u32, rate: u32) void {
        if (self.frames.load(.monotonic) == frames) return;
        self.frames.store(frames, .monotonic);
        if (self.shown) |shown| shown.set(frames, rate);
    }
};

/// Sets the period of what plays, from any thread but the audio's. The
/// WebSocket server is in the plugin too and knows no audio backend: the
/// standalone gives it this one (AudioBackend.period_control).
pub const PeriodControl = struct {
    pub const Periods = enum { asked, out_of_range, not_ours };

    ctx: *anyopaque,
    /// Ask for a period of so many frames; false: it was refused. True is no
    /// promise: the device or the graph may give another one, and the one
    /// shown is what came.
    ask: *const fn (ctx: *anyopaque, frames: u32) bool,
    /// Ask for so many periods in the device's buffer (0: the default). Only
    /// where the device is the engine's own.
    ask_periods: *const fn (ctx: *anyopaque, periods: u32) Periods,
};

test "shown period: what the server calls for is shown when it changes, with its latency" {
    var frames = std.atomic.Value(u32).init(128);
    var latency_us = std.atomic.Value(u32).init(2666);
    var period = Period{ .shown = .{ .frames = &frames, .latency_us = &latency_us } };
    period.called(1024, 48_000);
    try std.testing.expectEqual(@as(u32, 1024), frames.load(.acquire));
    try std.testing.expectEqual(@as(u32, 21_333), latency_us.load(.acquire));
    // The same period again writes nothing over what stands there.
    frames.store(7, .release);
    period.called(1024, 48_000);
    try std.testing.expectEqual(@as(u32, 7), frames.load(.acquire));
    period.called(64, 44_100);
    try std.testing.expectEqual(@as(u32, 64), frames.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1451), latency_us.load(.acquire));
}
