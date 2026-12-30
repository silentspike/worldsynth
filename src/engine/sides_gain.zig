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
    return std.math.clamp(@sqrt(@max(sides[0], sides[1]) / all), MIDDLE, 1.0);
}

/// The gain over a block, for all voices of a layer.
pub const Block = struct {
    /// At the first sample and at the last.
    from: f32,
    now: f32,
    /// While it moves: into the filters, and out of them, at each sample.
    moves: bool,
    in: [BLOCK]f32,
    out: [BLOCK]f32,

    /// On a straight line from where the block before ended, `before` (0:
    /// nothing has sounded), or at once where nothing sounds.
    pub fn set(self: *Block, before: *f32, now: f32, at_once: bool, frames: usize) void {
        self.now = now;
        self.from = if (at_once or before.* == 0.0) now else before.*;
        before.* = now;
        self.moves = self.from != now;
        if (!self.moves) return;
        const step = (now - self.from) / @as(f32, @floatFromInt(frames));
        for (self.in[0..frames], self.out[0..frames], 1..) |*in, *out, i| {
            out.* = self.from + step * @as(f32, @floatFromInt(i));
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
    try std.testing.expectApproxEqAbs(@sqrt(@as(f32, 0.75)), louder(.{ 1.0, 0.0, 0.0, 1.0 }, .{ 1.0, 0.0, 0.0 }, .{ 0.0, 0.0, 0.0 }), 1e-6);
    // Nothing sounds, or it is no number: the middle.
    try std.testing.expectEqual(MIDDLE, louder(.{ 0.0, std.math.nan(f32), 0.0, 0.0 }, middle, middle));
}

test "sides gain: it moves in a line, and what goes in louder comes out softer by as much" {
    var before: f32 = 0.0;
    var block: Block = undefined;
    block.set(&before, 0.8, false, BLOCK);
    try std.testing.expect(!block.moves and block.from == 0.8);
    block.set(&before, 1.0, false, 100);
    try std.testing.expect(block.moves);
    var last: f32 = 0.8;
    for (block.in[0..100], block.out[0..100]) |in, out| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), in * out, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.002), out - last, 1e-6);
        last = out;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), last, 1e-6);
    block.set(&before, MIDDLE, true, BLOCK);
    try std.testing.expect(!block.moves and before == MIDDLE);
}
