//! What a window's scopes show between two metering frames.
//!
//! The metering frame comes twenty times a second, and a scope can show no
//! more different pictures than it is sent. A window that asks for them gets
//! two more in between: levels, peaks, spectrum and waveform alone, the first
//! `SIZE` bytes of a metering frame, sixty of them a second. Everything else a
//! frame carries stays at its pace.
//!
//! They are read from the ring the audio thread fills for the meters anyway,
//! by the thread that sends them, and only while a window asks: the audio
//! thread does nothing for it.
const std = @import("std");
const displaySpectrum = @import("meter_feed.zig").displaySpectrum;

/// Levels and peaks (4), spectrum (512), waveform (512), f32 each: the head of
/// a metering frame. Shorter than any frame there has been, so a reader that
/// does not know it passes it over.
pub const SIZE: usize = (4 + 512 + 512) * 4;
/// The pictures for one metering frame: with 50 ms a frame, sixty a second.
pub const PER_FRAME: u32 = 3;
/// Levels and peaks are taken over the last 1/20 s, as long as a metering
/// interval: a picture of 1/60 s alone would hold less than a period of a low
/// note, and the meters would tremble with it.
const LEVELS_PER_S: u32 = 20;
/// The ring has not moved for so many pictures (0.25 s; a block of 8192 frames
/// at 44.1 kHz lasts 0.19 s): nothing plays any more, the levels are 0.
const STILL: u32 = 15;

/// The last samples of the output, as the audio thread leaves them: both
/// channels, a power of two long, and how many were written.
pub const Ring = struct {
    left: []const f32,
    right: []const f32,
    head: *const anyopaque,
    read_head: *const fn (*const anyopaque) usize,

    /// `head`: a pointer to the atomic counter of written samples (it may wrap).
    pub fn of(left: []const f32, right: []const f32, head: anytype) Ring {
        const Counter = @typeInfo(@TypeOf(head)).pointer.child;
        std.debug.assert(left.len == right.len and std.math.isPowerOfTwo(left.len));
        return .{ .left = left, .right = right, .head = head, .read_head = struct {
            fn read(at: *const anyopaque) usize {
                const counter: *const Counter = @ptrCast(@alignCast(at));
                return counter.load(.acquire);
            }
        }.read };
    }
};

pub const LivePicture = struct {
    ring: Ring,
    /// Samples the levels are taken over.
    window: usize,
    last_head: usize = 0,
    still: u32 = 0,
    /// The picture drawn last.
    shown: [SIZE]u8 align(4) = [_]u8{0} ** SIZE,

    pub fn init(ring: Ring, sample_rate: u32) LivePicture {
        // What is read is a part of the ring: the audio thread writes on meanwhile.
        const most = ring.left.len * 3 / 4;
        return .{ .ring = ring, .window = @min(@max(sample_rate / LEVELS_PER_S, 1024), most) };
    }

    /// Draws the picture of now into `shown`; whether it is another than the last.
    pub fn draw(self: *LivePicture) bool {
        const mask = self.ring.left.len - 1;
        const head = self.ring.read_head(self.ring.head);
        self.still = if (head == self.last_head) @min(self.still + 1, STILL) else 0;
        self.last_head = head;

        var values: [SIZE / 4]f32 = [_]f32{0.0} ** (SIZE / 4);
        if (self.still < STILL) {
            var peak = [2]f32{ 0.0, 0.0 };
            var square = [2]f64{ 0.0, 0.0 };
            for (0..self.window) |i| {
                const at = (head -% self.window +% i) & mask;
                for ([2]f32{ self.ring.left[at], self.ring.right[at] }, &peak, &square) |x, *p, *s| {
                    p.* = @max(p.*, @abs(x));
                    s.* += @as(f64, x) * x;
                }
            }
            for (0..2) |c| {
                values[c] = finite(@floatCast(@sqrt(square[c] / @as(f64, @floatFromInt(self.window)))));
                values[2 + c] = finite(peak[c]);
            }
        }
        var last: [1024]f32 = undefined;
        var silent = true;
        for (&last, 0..) |*x, i| {
            x.* = self.ring.left[(head -% 1024 +% i) & mask];
            if (x.* != 0.0) silent = false;
        }
        if (!silent) {
            displaySpectrum(&last, values[4..][0..512]);
            @memcpy(values[4 + 512 ..], last[512..]);
        }
        const bytes = std.mem.sliceAsBytes(&values);
        if (std.mem.eql(u8, &self.shown, bytes)) return false;
        @memcpy(&self.shown, bytes);
        return true;
    }
};

fn finite(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0.0;
}

/// When the next picture is due. Counted from the last one that was, not from
/// when it was done, so that the work in between does not add up; a thread held
/// up goes on from now instead of sending all it missed at once.
pub const Pace = struct {
    due_ns: i64,

    /// How long to wait for the picture `interval_ns` after the last.
    pub fn next(self: *Pace, now_ns: i64, interval_ns: i64) u64 {
        self.due_ns = @max(self.due_ns + interval_ns, now_ns);
        return @intCast(self.due_ns - now_ns);
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const TestRing = struct {
    left: [8192]f32 = [_]f32{0.0} ** 8192,
    right: [8192]f32 = [_]f32{0.0} ** 8192,
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// `n` more samples of a sine of `period` samples, the right channel at half its level.
    fn play(self: *TestRing, n: usize, amplitude: f32, period: f32) void {
        const from = self.head.load(.monotonic);
        for (0..n) |i| {
            const at = from +% @as(u32, @intCast(i));
            const x = amplitude * @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(at % 8192)) / period);
            self.left[at % 8192] = x;
            self.right[at % 8192] = 0.5 * x;
        }
        self.head.store(from +% @as(u32, @intCast(n)), .release);
    }

    fn picture(self: *TestRing) LivePicture {
        return LivePicture.init(Ring.of(&self.left, &self.right, &self.head), 48000);
    }
};

fn valuesOf(p: *const LivePicture) *const [SIZE / 4]f32 {
    return @ptrCast(&p.shown);
}

test "a picture reads what the metering frame reads from the same samples" {
    const meter_feed = @import("meter_feed.zig");
    var ring = TestRing{};
    var feed = meter_feed.MeterFeed{};
    ring.play(2400, 0.5, 64.0); // one interval at 48 kHz
    feed.push(ring.left[0..2400], ring.right[0..2400], 0, 1);
    feed.publish();
    var p = ring.picture();
    try std.testing.expect(p.draw());
    const v = valuesOf(&p);
    for ([4]*std.atomic.Value(u32){ &feed.level_l, &feed.level_r, &feed.peak_l, &feed.peak_r }, v[0..4]) |frame, got|
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(frame.load(.acquire))) / 10000.0, got, 1.01e-4);
    try std.testing.expectEqualSlices(f32, &feed.fft, v[4..516]);
    try std.testing.expectEqualSlices(f32, &feed.waveform, v[516..]);
}

test "sound is another picture every sixtieth of a second, silence is one" {
    var ring = TestRing{};
    var p = ring.picture();
    try std.testing.expect(!p.draw()); // nothing played yet: what an empty scope shows
    for (0..60) |_| {
        ring.play(800, 0.5, 64.3);
        try std.testing.expect(p.draw());
    }
    ring.play(2400, 0.0, 64.0);
    try std.testing.expect(p.draw()); // the silence itself is drawn, once
    for (valuesOf(&p)) |x| try std.testing.expectEqual(@as(f32, 0.0), x);
    for (0..60) |_| {
        ring.play(800, 0.0, 64.0);
        try std.testing.expect(!p.draw());
    }
}

test "the levels hold through blocks longer than a picture, and fall to 0 when no block comes any more" {
    var ring = TestRing{};
    var p = ring.picture();
    ring.play(4096, 0.5, 64.0);
    for (0..STILL) |_| {
        _ = p.draw();
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), valuesOf(&p)[2], 1e-3);
    }
    try std.testing.expect(p.draw());
    for (valuesOf(&p)[0..4]) |x| try std.testing.expectEqual(@as(f32, 0.0), x);
    ring.play(128, 0.5, 64.0);
    try std.testing.expect(p.draw());
    try std.testing.expect(valuesOf(&p)[2] > 0.4);
}

test "a counter that wraps leaves the picture whole" {
    var ring = TestRing{};
    ring.head.store(std.math.maxInt(u32) - 1199, .release); // wraps in the middle of the interval
    ring.play(2400, 0.5, 64.0);
    var p = ring.picture();
    try std.testing.expect(p.draw());
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), valuesOf(&p)[4 + 16], 0.02); // 1024 / 64: bin 16
    try std.testing.expectEqual(ring.left[1199], valuesOf(&p)[SIZE / 4 - 1]);
}

test "the pictures keep their pace whatever the work between them takes, and a held thread does not catch up in a burst" {
    var pace = Pace{ .due_ns = 0 };
    var now: i64 = 0;
    for (0..60) |_| {
        now += @intCast(pace.next(now, 1000));
        now += 300; // the work
    }
    try std.testing.expectEqual(@as(i64, 60 * 1000 + 300), now);
    now += 50_000;
    try std.testing.expectEqual(@as(u64, 0), pace.next(now, 1000));
    try std.testing.expectEqual(@as(u64, 1000), pace.next(now, 1000));
}

test "benchmark: one picture (AC-B1)" {
    if (@import("builtin").mode == .Debug) return error.SkipZigTest;
    var ring = TestRing{};
    var p = ring.picture();
    var took: [2000]u64 = undefined;
    for (&took) |*t| {
        ring.play(800, 0.5, 64.3);
        var timer = try std.time.Timer.start();
        std.mem.doNotOptimizeAway(p.draw());
        t.* = timer.read();
    }
    std.mem.sort(u64, &took, {}, std.sort.asc(u64));
    std.debug.print("\nlive picture: median {d:.1} us, p99 {d:.1} us, sixty a second: {d:.3} % of a core\n", .{
        @as(f64, @floatFromInt(took[1000])) / 1e3, @as(f64, @floatFromInt(took[1980])) / 1e3, @as(f64, @floatFromInt(took[1000])) * 60.0 / 1e7,
    });
    try std.testing.expect(took[1000] < 500_000); // 3 % of a core for all sixty
}
