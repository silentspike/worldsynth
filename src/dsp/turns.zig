//! A phase as a whole number: 2^32 to the turn.
//!
//! Such a phase comes back into its turn by itself, and steps of it add up
//! without rounding: where a block ends, or how many blocks a note takes,
//! changes nothing. The place in a table is its upper bits and the way to
//! the next point the lower ones. A step is rounded once, to 2^-33 of a
//! turn: 5e-6 Hz at 44.1 kHz.
//!
//! The voices keep their phases as 32-bit floats, which every path reads. Of
//! the 32 bits such a number holds 24; the rest of them is kept beside it, a
//! byte a phase. A path that knows nothing of it leaves an old one behind,
//! which is off by less than 2^-24 of a turn.

const std = @import("std");

pub const TURN = 4_294_967_296.0;

/// The turns of a phase in [0, 1) and the rest kept beside it.
pub inline fn of(phase: f32, rest: u8) u32 {
    return @as(u32, @intFromFloat(phase * TURN)) +% rest;
}

pub const Kept = struct { phase: f32, rest: u8 };

/// What is kept of it: the highest float not above it, always below 1.
pub inline fn kept(turns: u32) Kept {
    const over: u5 = @intCast(8 - @min(8, @clz(turns)));
    const rest = turns & ((@as(u32, 1) << over) - 1);
    return .{ .phase = @as(f32, @floatFromInt(turns - rest)) * (1.0 / TURN), .rest = @intCast(rest) };
}

/// A step of a phase, which may be more than a turn. One that is infinite or
/// no number goes nowhere.
pub inline fn step(inc: f64) u32 {
    const in_turn = inc - @floor(inc);
    if (in_turn != in_turn) return 0;
    // A step just under a whole turn rounds to one, which is none.
    return @truncate(@as(u64, @intFromFloat(@round(in_turn * TURN))));
}

test "turns: a phase kept as a float and a byte comes back to the bit" {
    var random = std.Random.DefaultPrng.init(7);
    for (0..200_000) |i| {
        // Small ones too: every size of number is met.
        const t = random.random().int(u32) >> @intCast(i % 32);
        const k = kept(t);
        try std.testing.expect(k.phase >= 0.0 and k.phase < 1.0);
        try std.testing.expectEqual(t, of(k.phase, k.rest));
    }
    for ([_]u32{ 0, 1, 0xffffff, 0x1000000, 0xffffffff, 0x80000000 }) |t| {
        const k = kept(t);
        try std.testing.expectEqual(t, of(k.phase, k.rest));
    }
}

test "turns: a step is what it was to 2^-33 of a turn" {
    for ([_]f64{ 0.0, 1.0e-9, 0.000_19, 0.01, 0.4999, 0.5, 0.75, 1.0, 1.3, 7.999_999_999_9 }) |inc| {
        const got = @as(f64, @floatFromInt(step(inc))) / TURN;
        const apart = @abs(got - (inc - @floor(inc)));
        try std.testing.expect(@min(apart, 1.0 - apart) <= 0.5 / TURN + 1e-15);
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |inc| try std.testing.expectEqual(@as(u32, 0), step(inc));
}
