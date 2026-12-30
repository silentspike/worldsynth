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

/// The way the gain is on: BLOCK samples from one place to the next, on the
/// cubic that begins as steep as the way before ended and ends as steep as it
/// is on the whole. A filter answers late, so a corner in front of it and the
/// same corner behind it do not cancel, and straight lines have one wherever
/// two meet. Zeros: nothing has sounded yet.
pub const Way = struct {
    from: f32 = 0.0,
    goal: f32 = 0.0,
    /// How steep it begins, and any slope here: over BLOCK samples.
    leaves: f32 = 0.0,
    /// The samples it has gone.
    at: u32 = 0,

    fn gain(self: *const Way) f32 {
        const t = self.along();
        const arrives = self.goal - self.from;
        return self.from + t * (self.leaves + t * ((2.0 * arrives - 2.0 * self.leaves) + t * (self.leaves - arrives)));
    }

    fn slope(self: *const Way) f32 {
        const t = self.along();
        const arrives = self.goal - self.from;
        return self.leaves + t * ((4.0 * arrives - 4.0 * self.leaves) + t * 3.0 * (self.leaves - arrives));
    }

    /// From 0 to 1.
    fn along(self: *const Way) f32 {
        return @as(f32, @floatFromInt(self.at)) / BLOCK;
    }

    /// Another goal, from where it stands and as steep as it goes there.
    fn turn(self: *Way, goal: f32) void {
        const here = self.gain();
        const steep = self.slope();
        self.* = .{ .from = here, .goal = goal, .leaves = steep };
    }
};

/// The gain over a block, for all voices of a layer.
pub const Block = struct {
    /// Before the first sample, and where it goes.
    from: f32,
    now: f32,
    /// While it moves: into the filters, and out of them, at each sample.
    /// Else it is `now` all the block.
    moves: bool,
    in: [BLOCK]f32,
    out: [BLOCK]f32,

    /// On its way to `goal`, or there at once where nothing sounds. The way
    /// knows nothing of blocks: notes cut them, down to a single sample, and
    /// a gain that followed them would be there in one, a step behind the
    /// filter. It leaves its ends by 0.1 at most: it is never near zero.
    pub fn set(self: *Block, way: *Way, goal: f32, at_once: bool, frames: usize) void {
        if (at_once or way.goal == 0.0) way.* = .{ .from = goal, .goal = goal };
        if (goal != way.goal) way.turn(goal);
        self.from = way.gain();
        self.now = goal;
        self.moves = way.from != goal or way.leaves != 0.0;
        if (!self.moves) return;
        for (self.in[0..frames], self.out[0..frames]) |*in, *out| {
            way.at += 1;
            out.* = way.gain();
            in.* = 1.0 / out.*;
            // There; and one more way on which the slope runs out.
            if (way.at == BLOCK) {
                const arrives = goal - way.from;
                way.* = .{ .from = goal, .goal = goal, .leaves = arrives };
            }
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

test "sides gain: it moves without a step or a corner however the blocks are cut, and what goes in louder comes out softer by as much" {
    const goals = [_]f32{ 0.85, 1.0, MIDDLE, MIDDLE, 1.0, 1.0, 0.75, 0.75, 0.75 };
    var whole: [goals.len][BLOCK]f32 = undefined;
    // Whole blocks, and what notes make of them.
    for ([_][]const usize{ &.{128}, &.{ 1, 127 }, &.{ 1, 1, 8, 37, 81 } }, 0..) |cuts, k| {
        var way: Way = .{};
        var block: Block = undefined;
        block.set(&way, 0.8, false, BLOCK);
        try std.testing.expect(!block.moves and block.from == 0.8 and block.now == 0.8);
        var last: f32 = 0.8;
        var slope: f32 = 0.0;
        for (goals, &whole) |goal, *shape| {
            var done: usize = 0;
            for (cuts) |frames| {
                block.set(&way, goal, false, frames);
                try std.testing.expectApproxEqAbs(last, block.from, 1e-6);
                for (0..frames) |i| {
                    const out = if (block.moves) block.out[i] else block.now;
                    if (block.moves) try std.testing.expectApproxEqAbs(@as(f32, 1.0), block.in[i] * out, 1e-6);
                    // A straight line turns by up to 0.0046 from sample to sample.
                    try std.testing.expect(@abs((out - last) - slope) < 2.0e-4);
                    slope = out - last;
                    last = out;
                    if (k == 0) shape[done] = out else try std.testing.expectEqual(shape[done], out);
                    done += 1;
                }
            }
            // One block for the way.
            try std.testing.expectApproxEqAbs(goal, last, 1e-6);
        }
        try std.testing.expect(!block.moves);
        block.set(&way, 0.9, false, BLOCK);
        block.set(&way, MIDDLE, true, BLOCK);
        try std.testing.expect(!block.moves and block.from == MIDDLE and block.now == MIDDLE);
    }
}

test "sides gain: a goal that changes with every block, however short, never brings it near zero" {
    var random = std.Random.DefaultPrng.init(3);
    var way: Way = .{};
    var block: Block = undefined;
    block.set(&way, 1.0, false, BLOCK);
    for (0..20_000) |_| {
        const frames = 1 + random.random().uintLessThan(usize, if (random.random().boolean()) 8 else BLOCK);
        block.set(&way, if (random.random().boolean()) 1.0 else MIDDLE, false, frames);
        if (block.moves) for (block.out[0..frames]) |gain| try std.testing.expect(gain > MIDDLE - 0.1 and gain < 1.1);
    }
}
