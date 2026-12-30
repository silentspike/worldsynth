//! How loud the two sides of a voice go into its filters.
//!
//! The place of an oscillator is a gain in front of the filters where a voice
//! has two sides (a unison, a second oscillator) and behind them where it has
//! one. A filter that saturates hears that gain: in the middle it is the root
//! of a half, and a voice sounded cleaner, driven 3 dB less, as soon as it
//! had two sides. Taken out as it stands at the louder of the two, and put
//! back behind the filters, that side drives them as the one side does,
//! wherever the voice is placed; the quieter lies under it as it did.

const std = @import("std");

const BLOCK: usize = 128;
/// The gain of either side in the middle.
pub const MIDDLE: f32 = @sqrt(0.5);
/// A place a third of the way to a side has as much more power there.
const ROUNDED: f32 = 0.5;

/// The gain the places give the louder side of a voice, all its oscillators
/// together by their power: from a half of the power (MIDDLE) up to all of it.
/// The sub, the last of the levels, stands in the middle.
pub fn louder(levels: [4]f32, left: [3]f32, right: [3]f32) f32 {
    var all: f32 = 0.0;
    var sides = [2]f32{ 0.0, 0.0 };
    for (levels, left ++ [1]f32{MIDDLE}, right ++ [1]f32{MIDDLE}) |level, l, r| {
        // As the mixer holds them (`mixer_gain`).
        const held = if (level == level) std.math.clamp(level, 0.0, 1.0) else 0.0;
        const power = held * held;
        all += power;
        sides[0] += power * l * l;
        sides[1] += power * r * r;
    }
    if (all < 1.0e-12) return MIDDLE;
    // How much more of the power one side has. Where the other becomes the
    // louder this has a corner, and a filter is late with what it is given:
    // under a place that swings about the middle the corner was heard behind
    // it. So it is rounded there, exact in the middle and from ROUNDED on,
    // and at most 0.3 dB under the louder side between.
    const apart = @min(1.0, @abs(sides[0] - sides[1]) / all);
    const u = apart / ROUNDED;
    const more = if (u < 1.0) apart * u * (2.0 - u) else apart;
    return @sqrt(0.5 + 0.5 * more);
}

/// Where the gain stood at the end of a block, and how steep it was there, a
/// sample. Zeros: nothing has sounded yet.
pub const Stand = struct { gain: f32 = 0.0, slope: f32 = 0.0 };

/// The gain over a block, for all voices of a layer.
pub const Block = struct {
    /// At the first sample and at the last.
    from: f32,
    now: f32,
    /// While it moves: into the filters, and out of them, at each sample.
    moves: bool,
    in: [BLOCK]f32,
    out: [BLOCK]f32,

    /// From where the block before ended to `now`, or there at once where
    /// nothing sounds. On a curve that goes on as steep as it came: a filter
    /// answers late, so a corner in front of it and the same corner behind
    /// it do not cancel, and straight lines have one at every block.
    pub fn set(self: *Block, stand: *Stand, now: f32, at_once: bool, frames: usize) void {
        if (at_once or stand.gain == 0.0) stand.* = .{ .gain = now };
        const n: f32 = @floatFromInt(frames);
        const from = stand.gain;
        const leaves = stand.slope * n;
        const arrives = now - from;
        self.now = now;
        self.from = from;
        self.moves = from != now or stand.slope != 0.0;
        stand.* = .{ .gain = now, .slope = arrives / n };
        if (!self.moves) return;
        // The cubic with these two ends and these two slopes.
        for (self.in[0..frames], self.out[0..frames], 1..) |*in, *out, i| {
            const t = @as(f32, @floatFromInt(i)) / n;
            out.* = from + t * (leaves + t * ((2.0 * arrives - 2.0 * leaves) + t * (leaves - arrives)));
            in.* = 1.0 / out.*;
        }
    }
};

test "sides gain: the louder side, by the power of the oscillators at their places" {
    const middle = [3]f32{ MIDDLE, MIDDLE, MIDDLE };
    try std.testing.expectApproxEqAbs(MIDDLE, louder(.{ 1.0, 0.0, 0.0, 0.0 }, middle, middle), 1e-6);
    try std.testing.expectApproxEqAbs(MIDDLE, louder(.{ 0.3, 1.0, 0.7, 1.0 }, middle, middle), 1e-6);
    // One oscillator, all of it on a side, at whatever level.
    for ([_]f32{ 1.0, 0.01 }) |level| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), louder(.{ level, 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, .{ 0.0, 1.0, 1.0 }), 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), louder(.{ level, 0.0, 0.0, 0.0 }, .{ 0.0, 1.0, 1.0 }, .{ 1.0, 0.0, 0.0 }), 1e-6);
    }
    // Two, one on each side: half of the power on either.
    try std.testing.expectApproxEqAbs(MIDDLE, louder(.{ 1.0, 1.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, .{ 0.0, 1.0, 0.0 }), 1e-6);
    // The sub stays in the middle beside an oscillator on a side.
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(0.75)), louder(.{ 1.0, 0.0, 0.0, 1.0 }, .{ 1.0, 0.0, 0.0 }, .{ 0.0, 0.0, 0.0 }), 1e-6);
    // Nothing sounds, or it is no number: the middle.
    try std.testing.expectEqual(MIDDLE, louder(.{ 0.0, std.math.nan(f32), 0.0, 0.0 }, middle, middle));
}

test "sides gain: a place that crosses the middle turns it round without a corner, and it stays by the louder side" {
    var last: f32 = 1.0;
    var slope: f32 = 0.0;
    for (0..1001) |i| {
        const theta = @as(f32, @floatFromInt(i)) / 1000.0 * (std.math.pi / 2.0);
        const l = @cos(theta);
        const r = @sin(theta);
        const now = louder(.{ 1.0, 0.0, 0.0, 0.0 }, .{ l, 0.0, 0.0 }, .{ r, 0.0, 0.0 });
        try std.testing.expect(now <= @max(l, r) + 1e-6 and 20.0 * @log10(@max(l, r) / now) < 0.33);
        // The louder side itself turns from one slope to the other, 0.0022
        // a step, in one step.
        if (i > 1) try std.testing.expect(@abs((now - last) - slope) < 1.0e-4);
        slope = now - last;
        last = now;
    }
}

test "sides gain: it moves without a step or a corner, and what goes in louder comes out softer by as much" {
    var stand: Stand = .{};
    var block: Block = undefined;
    block.set(&stand, 0.8, false, BLOCK);
    try std.testing.expect(!block.moves and block.from == 0.8);
    var last: f32 = 0.8;
    var slope: f32 = 0.0;
    for ([_]f32{ 0.85, 1.0, 0.75, 0.75, 0.75 }, [_]usize{ 100, 128, 128, 64, 64 }, 0..) |now, frames, b| {
        block.set(&stand, now, false, frames);
        try std.testing.expectEqual(b < 4, block.moves);
        if (!block.moves) continue;
        for (block.in[0..frames], block.out[0..frames]) |in, out| {
            try std.testing.expectApproxEqAbs(@as(f32, 1.0), in * out, 1e-6);
            // A straight line turns by up to 0.0032 from sample to sample.
            try std.testing.expect(@abs((out - last) - slope) < 2.0e-4);
            slope = out - last;
            last = out;
        }
        try std.testing.expectApproxEqAbs(now, last, 1e-6);
    }
    block.set(&stand, 0.9, false, BLOCK);
    block.set(&stand, MIDDLE, true, BLOCK);
    try std.testing.expect(!block.moves and stand.gain == MIDDLE and stand.slope == 0.0);
}
