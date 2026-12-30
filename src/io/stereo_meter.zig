//! The stereo image of the output, measured: how alike the two
//! channels are (correlation) and how wide (side against mid). The quality
//! meter shows them; a correlation below 0 means the mix loses itself in
//! mono, a width far above 0 dB means more side than centre.
//!
//! Fed sample by sample on the meter threads (the standalone's monitor and
//! the plugin's MeterFeed), never on the audio thread. One `Accum` an
//! interval; `Image` keeps the last few and turns them into the two figures
//! the frame carries.

const std = @import("std");

/// What an interval of near silence gives: no image to measure.
pub const SILENT: i32 = std.math.minInt(i32);
/// The figures are kept * 10000 in an i32 (as the other meters keep theirs).
pub const SCALE: f32 = 10000.0;
/// The width is held to +-60 dB: a mono signal has no side at all (-inf).
pub const WIDTH_LIMIT_DB: f32 = 60.0;
/// Below this energy per sample (about -100 dBFS) the interval is silent.
const SILENT_ENERGY: f64 = 1e-10;

pub const Reading = struct {
    /// -1 (opposite) to +1 (the same in both channels); null when silent.
    correlation: ?f32,
    /// Side against mid energy in dB, -60 (mono) to +60 (only side); null when silent.
    width_db: ?f32,
};

pub const Accum = struct {
    ll: f64 = 0.0,
    rr: f64 = 0.0,
    lr: f64 = 0.0,
    n: u32 = 0,

    pub fn add(self: *Accum, l: f32, r: f32) void {
        self.ll += @as(f64, l) * l;
        self.rr += @as(f64, r) * r;
        self.lr += @as(f64, l) * r;
        self.n += 1;
    }

    pub fn reading(self: *const Accum) Reading {
        const n: f64 = @floatFromInt(@max(self.n, 1));
        const energy = (self.ll + self.rr) / (2.0 * n);
        // A sample that is no number leaves nothing to measure either; the level meters show 0 then.
        if (self.n == 0 or !std.math.isFinite(energy) or energy < SILENT_ENERGY) return .{ .correlation = null, .width_db = null };
        // One silent channel against a sounding one: nothing in common.
        const denom = @sqrt(self.ll * self.rr);
        const corr: f64 = if (denom > 0.0) std.math.clamp(self.lr / denom, -1.0, 1.0) else 0.0;
        // mid = (l + r) / 2, side = (l - r) / 2: their energies from the sums.
        const mid = (self.ll + self.rr + 2.0 * self.lr) / 4.0;
        const side = (self.ll + self.rr - 2.0 * self.lr) / 4.0;
        const width: f32 = if (side <= 0.0)
            -WIDTH_LIMIT_DB
        else if (mid <= 0.0)
            WIDTH_LIMIT_DB
        else
            std.math.clamp(@as(f32, @floatCast(10.0 * std.math.log10(side / mid))), -WIDTH_LIMIT_DB, WIDTH_LIMIT_DB);
        return .{ .correlation = @floatCast(corr), .width_db = width };
    }
};

/// The intervals the figures are taken over: 0.5 s at 50 ms each. One alone holds two periods of a low note and a bit:
/// the correlation of an unchanging 43.7 Hz, its channels a quarter period apart, read anything within 0.13 depending on
/// where it was cut, twenty times a second. Over ten it stays within 0.02 from C1 (32.7 Hz) up; below, down to A0, within
/// 0.025.
pub const INTERVALS = 10;

/// The image over the last `INTERVALS` intervals that held samples. Older ones are gone, not faded: a sound that moves from the centre to
/// one side reads as that after 0.5 s, or after 0.9 s in a host with blocks of 4096 frames, where an interval that holds samples holds
/// a block of 85 to 93 ms.
pub const Image = struct {
    kept: [INTERVALS]Accum = [_]Accum{.{}} ** INTERVALS,
    next: usize = 0,
    /// What was last read, and how many intervals since then brought no sample at all.
    held: Reading = .{ .correlation = null, .width_db = null },
    empty: usize = 0,

    /// Takes the newest interval in. One without an image is silence at once, and what came before it is forgotten.
    /// One without a sample is no silence: a block of 4096 frames comes every 85 ms, so some intervals hold none. The
    /// reading stands then, until as many in a row as it is taken over say that nothing plays any more.
    pub fn take(self: *Image, interval: Accum) Reading {
        if (interval.n == 0) {
            self.empty += 1;
            if (self.empty >= INTERVALS) self.* = .{};
            return self.held;
        }
        self.empty = 0;
        const alone = interval.reading();
        if (alone.correlation == null) {
            self.* = .{};
            return alone;
        }
        self.kept[self.next] = interval;
        self.next = (self.next + 1) % INTERVALS;
        var sum: Accum = .{};
        for (self.kept) |one| {
            sum.ll += one.ll;
            sum.rr += one.rr;
            sum.lr += one.lr;
            sum.n += one.n;
        }
        self.held = sum.reading();
        return self.held;
    }

    /// The newest interval in, and the reading into the two atomics the frame is made from.
    pub fn publish(self: *Image, interval: Accum, correlation: *std.atomic.Value(i32), width: *std.atomic.Value(i32)) void {
        const got = self.take(interval);
        correlation.store(if (got.correlation) |c| @intFromFloat(@round(c * SCALE)) else SILENT, .release);
        width.store(if (got.width_db) |w| @intFromFloat(@round(w * SCALE)) else SILENT, .release);
    }
};

/// A stored figure as the frame sends it: NaN when the interval was silent.
pub fn unscaled(value: i32) f32 {
    return if (value == SILENT) std.math.nan(f32) else @as(f32, @floatFromInt(value)) / SCALE;
}

// -- Tests ------------------------------------------------------------------

fn feed(acc: *Accum, l_gain: f32, r_gain: f32, r_shift: usize) void {
    var i: usize = 0;
    while (i < 4800) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / 48000.0;
        const tr = @as(f32, @floatFromInt(i + r_shift)) / 48000.0;
        acc.add(l_gain * @sin(2.0 * std.math.pi * 440.0 * t), r_gain * @sin(2.0 * std.math.pi * 440.0 * tr));
    }
}

test "a mono signal: correlation 1, no side" {
    var acc: Accum = .{};
    feed(&acc, 0.5, 0.5, 0);
    const got = acc.reading();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), got.correlation.?, 1e-4);
    try std.testing.expectEqual(-WIDTH_LIMIT_DB, got.width_db.?);
}

test "a channel inverted: correlation -1, only side" {
    var acc: Accum = .{};
    feed(&acc, 0.5, -0.5, 0);
    const got = acc.reading();
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), got.correlation.?, 1e-4);
    try std.testing.expectEqual(WIDTH_LIMIT_DB, got.width_db.?);
}

test "a quarter period apart: correlation 0, side as loud as mid" {
    var acc: Accum = .{};
    // 440 Hz at 48 kHz: a quarter period is 27.27 samples; 4800 samples are 44 periods.
    var i: usize = 0;
    while (i < 4800) : (i += 1) {
        const ph = 2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / 48000.0;
        acc.add(@sin(ph), @cos(ph));
    }
    const got = acc.reading();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), got.correlation.?, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), got.width_db.?, 0.01);
}

test "one channel alone: nothing in common, as wide as it is centred" {
    var acc: Accum = .{};
    feed(&acc, 0.5, 0.0, 0);
    const got = acc.reading();
    try std.testing.expectEqual(@as(f32, 0.0), got.correlation.?);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), got.width_db.?, 1e-4);
}

test "silence has no image, and the frame says so with NaN" {
    var acc: Accum = .{};
    var i: usize = 0;
    while (i < 480) : (i += 1) acc.add(1e-7, -1e-7);
    const got = acc.reading();
    try std.testing.expect(got.correlation == null and got.width_db == null);
    var c = std.atomic.Value(i32).init(0);
    var w = std.atomic.Value(i32).init(0);
    var image: Image = .{};
    image.publish(acc, &c, &w);
    try std.testing.expect(std.math.isNan(unscaled(c.load(.acquire))));
    try std.testing.expect(std.math.isNan(unscaled(w.load(.acquire))));
    const empty: Accum = .{};
    try std.testing.expect(empty.reading().correlation == null);
}

test "a wider pan reads wider: side 6 dB under mid at 3:1" {
    var acc: Accum = .{};
    feed(&acc, 0.75, 0.25, 0);
    const got = acc.reading();
    // mid 0.5, side 0.25: 20 log10(0.5) = -6.02 dB.
    try std.testing.expectApproxEqAbs(@as(f32, -6.0206), got.width_db.?, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), got.correlation.?, 1e-4);
}

test "a sample that is no number is no image, and the next interval reads as ever" {
    for ([_][2]f32{ .{ std.math.nan(f32), 0.5 }, .{ 0.5, std.math.inf(f32) }, .{ -std.math.inf(f32), std.math.inf(f32) } }) |bad| {
        var image: Image = .{};
        var acc: Accum = .{};
        feed(&acc, 0.5, 0.5, 0);
        _ = image.take(acc);
        acc.add(bad[0], bad[1]);
        const got = image.take(acc);
        try std.testing.expect(got.correlation == null and got.width_db == null);
        var sound: Accum = .{};
        feed(&sound, 0.5, -0.5, 0);
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), image.take(sound).correlation.?, 1e-4);
    }
}

/// How far apart the readings of one unchanging note lie, its right channel a quarter of a period behind (where the
/// cut of the interval shows most).
fn unrest(comptime Taker: type, hz: f64) !f32 {
    var image: Taker = .{};
    var low: f32 = 1.0;
    var high: f32 = -1.0;
    var t: usize = 0;
    for (0..60) |i| {
        var acc: Accum = .{};
        for (0..2400) |_| {
            const ph = 2.0 * std.math.pi * @mod(hz * @as(f64, @floatFromInt(t)) / 48000.0, 1.0);
            acc.add(@floatCast(@sin(ph)), @floatCast(-@cos(ph)));
            t += 1;
        }
        const now = image.take(acc).correlation.?;
        if (i + 1 < INTERVALS) continue;
        low = @min(low, now);
        high = @max(high, now);
    }
    return high - low;
}

test "a steady low note reads steadily" {
    const Alone = struct {
        fn take(_: *@This(), interval: Accum) Reading {
            return interval.reading();
        }
    };
    // The notes from C1 to A2. The meter shows two decimals: the last one may move by one either way.
    var alone: f32 = 0.0;
    for (24..46) |note| {
        const hz = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(note)) - 69.0) / 12.0);
        alone = @max(alone, try unrest(Alone, hz));
        try std.testing.expect(try unrest(Image, hz) < 0.02);
    }
    try std.testing.expect(alone > 0.1);
}

test "an interval without a sample keeps the reading; ten in a row are the end of it" {
    var image: Image = .{};
    var t: usize = 0;
    // Blocks of 4096 frames at 48 kHz, asked every 50 ms: five of twelve intervals are empty. Then blocks of 8192.
    for ([_]usize{ 4096, 8192 }) |block| {
        var came: usize = 0;
        var empties: usize = 0;
        var low: f32 = 1.0;
        var high: f32 = -1.0;
        for (1..121) |round| {
            var acc: Accum = .{};
            while (came + block <= round * 2400) : (came += block) {
                for (0..block) |_| {
                    const ph = 2.0 * std.math.pi * @mod(440.0 * @as(f64, @floatFromInt(t)) / 48000.0, 1.0);
                    acc.add(@floatCast(@sin(ph)), @floatCast(0.5 * @sin(ph) + 0.5 * @cos(ph)));
                    t += 1;
                }
            }
            if (acc.n == 0) empties += 1;
            const got = image.take(acc);
            if (came == 0) continue;
            low = @min(low, got.correlation.?);
            high = @max(high, got.correlation.?);
        }
        try std.testing.expect(empties > 30);
        try std.testing.expectApproxEqAbs(@sqrt(0.5), low, 0.01);
        try std.testing.expect(high - low < 0.01);
    }
    const nothing: Accum = .{};
    for (1..INTERVALS) |_| try std.testing.expect(image.take(nothing).correlation != null);
    try std.testing.expect(image.take(nothing).correlation == null);
    try std.testing.expect(image.take(nothing).correlation == null);
}

test "after the last interval of another sound nothing of it is left" {
    var image: Image = .{};
    var centre: Accum = .{};
    feed(&centre, 0.5, 0.5, 0);
    var left: Accum = .{};
    feed(&left, 0.5, 0.0, 0);
    var i: usize = 0;
    while (i < INTERVALS) : (i += 1) _ = image.take(centre);
    while (i < 2 * INTERVALS - 1) : (i += 1) _ = image.take(left);
    try std.testing.expect(image.take(left).correlation.? == 0.0);
}
