//! Where the output stood still while a recording was made.
//!
//! A recording holds what the engine rendered, sample after sample. When the
//! machine wakes the audio thread late and the time is never made up for,
//! nothing is missing in the file, but everything after that place lies earlier
//! in it than a clock outside the engine says (measured: 186 ms in 20 s on a
//! busy desktop, a held sine without a break in its phase). Who compares a
//! recording with such a clock has to know.
//!
//! Each block's lateness is its time less the time of the frames before it. A
//! block that comes late and is made up for says nothing, so the least lateness
//! of `WINDOW` blocks counts: it rises only by time that is lost. From one
//! window to the next two clocks that differ by 100 ppm drift 2 us apart, so a
//! rise of `STOOD_NS` is a standstill and no drift.
const std = @import("std");

pub const Pace = struct {
    /// Blocks of which the one least late counts.
    pub const WINDOW: u32 = 8;
    /// Less than this is the unevenness of the wakes.
    pub const STOOD_NS: i64 = std.time.ns_per_ms;

    /// What the whole recording adds up to: how often the output stood, for
    /// how long in all, the longest of them and the frame it came before.
    count: u32 = 0,
    total_ns: i64 = 0,
    longest_ns: i64 = 0,
    longest_frame: u32 = 0,

    begun_ns: i64 = 0,
    blocks: u32 = 0,
    last_ns: i64 = 0,
    least_ns: i64 = 0,
    least_before_ns: i64 = 0,
    /// The block that came latest after the one before it, in this window and in the last.
    rise: Rise = .{},
    rise_before: Rise = .{},

    const Rise = struct { ns: i64 = 0, frame: u32 = 0 };

    /// A block whose first sample is frame `frame` of the recording, of the
    /// time `at_ns` (the audio thread; frame 0 begins a new recording). What
    /// happens in the last window, not yet full, is not told.
    pub fn block(self: *Pace, at_ns: i64, frame: u32, rate: f64) void {
        if (frame == 0) self.* = .{ .begun_ns = at_ns };
        const due: i64 = @intFromFloat(@as(f64, @floatFromInt(frame)) * std.time.ns_per_s / @max(rate, 1.0));
        const late = at_ns - self.begun_ns - due;
        const place = self.blocks % WINDOW;
        if (place == 0) {
            self.rise_before = self.rise;
            self.rise = .{};
            self.least_ns = late;
        }
        if (self.blocks > 0 and late - self.last_ns > self.rise.ns) self.rise = .{ .ns = late - self.last_ns, .frame = frame };
        self.last_ns = late;
        self.least_ns = @min(self.least_ns, late);
        self.blocks += 1;
        if (place != WINDOW - 1) return;
        if (self.blocks > WINDOW) self.compare();
        self.least_before_ns = self.least_ns;
    }

    fn compare(self: *Pace) void {
        const stood = self.least_ns - self.least_before_ns;
        if (stood < STOOD_NS) return;
        self.count += 1;
        self.total_ns += stood;
        if (stood <= self.longest_ns) return;
        self.longest_ns = stood;
        self.longest_frame = if (self.rise_before.ns > self.rise.ns) self.rise_before.frame else self.rise.frame;
    }
};

// ── Tests ────────────────────────────────────────────────────

const testing = std.testing;
const PERIOD_NS: f64 = 128.0 * 1e9 / 48_000.0;

/// `n` blocks of 128 at 48 kHz, block k `late(k)` ns behind its time.
fn run(n: u32, late: *const fn (u32) i64) Pace {
    var pace: Pace = undefined;
    for (0..n) |i| {
        const k: u32 = @intCast(i);
        pace.block(5 * std.time.ns_per_s + @as(i64, @intFromFloat(PERIOD_NS * @as(f64, @floatFromInt(k)))) + late(k), k * 128, 48_000.0);
    }
    return pace;
}

test "capture pace: a standstill is told with its length and its place, wherever in a window it falls" {
    inline for (100..108) |at| {
        const pace = run(400, struct {
            fn late(k: u32) i64 {
                return if (k < at) 0 else 38 * std.time.ns_per_ms;
            }
        }.late);
        try testing.expectEqual(@as(u32, 1), pace.count);
        try testing.expectApproxEqAbs(@as(f64, 38e6), @as(f64, @floatFromInt(pace.longest_ns)), 10.0);
        try testing.expectEqual(pace.longest_ns, pace.total_ns);
        try testing.expectEqual(@as(u32, at * 128), pace.longest_frame);
    }
}

test "capture pace: of several standstills the longest is placed and all are counted" {
    const pace = run(800, struct {
        fn late(k: u32) i64 {
            const ms: i64 = if (k < 100) 0 else if (k < 300) 3 else if (k < 500) 3 + 24 else 3 + 24 + 2;
            return ms * std.time.ns_per_ms;
        }
    }.late);
    try testing.expectEqual(@as(u32, 3), pace.count);
    try testing.expectApproxEqAbs(@as(f64, 29e6), @as(f64, @floatFromInt(pace.total_ns)), 30.0);
    try testing.expectApproxEqAbs(@as(f64, 24e6), @as(f64, @floatFromInt(pace.longest_ns)), 10.0);
    try testing.expectEqual(@as(u32, 300 * 128), pace.longest_frame);
}

test "capture pace: uneven wakes, a late block made up for and a clock 100 ppm off are no standstill" {
    const pace = run(60 * 375, struct {
        fn late(k: u32) i64 {
            const uneven: i64 = @intCast((k *% 7919) % 900_000);
            const drift: i64 = @intFromFloat(PERIOD_NS * 100e-6 * @as(f64, @floatFromInt(k)));
            // Every 500 blocks one comes 6 ms late, the next two make up for it.
            const made_up: i64 = switch (k % 500) {
                250 => 6 * std.time.ns_per_ms,
                251 => 3 * std.time.ns_per_ms,
                else => 0,
            };
            return uneven + drift + made_up;
        }
    }.late);
    try testing.expectEqual(@as(u32, 0), pace.count);
    try testing.expectEqual(@as(i64, 0), pace.longest_ns);
}

test "capture pace: a new recording knows nothing of the one before" {
    var pace = run(100, struct {
        fn late(k: u32) i64 {
            return if (k < 50) 0 else 20 * std.time.ns_per_ms;
        }
    }.late);
    try testing.expectEqual(@as(u32, 1), pace.count);
    pace.block(99, 0, 48_000.0);
    try testing.expectEqual(@as(u32, 0), pace.count);
    try testing.expectEqual(@as(i64, 0), pace.total_ns);
    try testing.expectEqual(@as(u32, 1), pace.blocks);
}
