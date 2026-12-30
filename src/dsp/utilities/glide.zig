const std = @import("std");

// ── Glide ────────────────────────────────────────────────────────
// A control on its way to where it was set, behind two lowpasses in a row.
//
// Why two. A control arrives as a step: a switch, or a knob in the small
// steps a knob has. What is done to the step decides what is heard.
//
//  - Limiting its speed does not smooth it: a small step is over in a few
//    samples and stays a step. A knob ride through the phaser left 67 dB of
//    it far from a tone.
//  - One lowpass rounds the end of the move and leaves a kink where it
//    begins: the value sets off at full speed from one sample to the next.
//  - Two in a row set off at rest and arrive at rest. The move is an
//    S-curve, and a staircase of small steps becomes a curve. The same ride
//    measures 102 dB.
//
// The second lowpass never quite arrives, so a value that is as good as
// there is put there: an effect at a mix of zero has to be at zero, not
// near it, to be taken out of the signal.
//
// The lowpasses are stepped at a control rate (every 16 samples, say); in
// between the caller moves in a straight line to the next value.

/// A value this close to its target is put on it.
pub const ARRIVED = 1.0e-6;

/// `from` after `a` of the way to `to`. The closer it comes, the smaller the
/// step, until it is less than half the distance between two numbers and is
/// rounded away: in f32, at 8 ms and 192 kHz, 2.9e-6 before 1. It stood there
/// for ever, and what waits for the arrival went on waiting. From there on it
/// moves by the smallest step there is, so it arrives and nothing jumps.
inline fn towards(comptime T: type, from: T, to: T, a: T) T {
    const next = from + a * (to - from);
    return if (next != from) next else std.math.nextAfter(T, from, to);
}

/// The share of the way one lowpass goes in a step of `period_samples`
/// samples, for a time constant of `tau_s` seconds.
pub fn alpha(comptime T: type, period_samples: T, tau_s: T, sample_rate: T) T {
    return 1.0 - @exp(-period_samples / (tau_s * sample_rate));
}

pub fn TwoPole(comptime T: type) type {
    return struct {
        const Self = @This();

        first: T = 0.0,
        now: T = 0.0,

        /// Be at `value` at once, with no move under way.
        pub fn put(self: *Self, value: T) void {
            self.* = .{ .first = value, .now = value };
        }

        /// One control step towards `target`; `a` is `alpha` for the step.
        /// Returns where the value is now.
        pub fn step(self: *Self, target: T, a: T) T {
            if (@abs(target - self.now) <= ARRIVED and @abs(target - self.first) <= ARRIVED) {
                self.put(target);
            } else {
                self.first = towards(T, self.first, target, a);
                self.now = towards(T, self.now, self.first, a);
            }
            return self.now;
        }

        /// True once the value is on `target` exactly.
        pub fn is_at(self: *const Self, target: T) bool {
            return self.now == target and self.first == target;
        }
    };
}

/// A control behind `TwoPole`, stepped every `period` samples and moved in
/// a straight line in between: what an effect asks once a sample.
pub fn Line(comptime T: type, comptime period: u32) type {
    return struct {
        const Self = @This();

        goal: TwoPole(T) = .{},
        now: T = 0.0,
        step: T = 0.0,

        /// Be at `value` at once.
        pub fn put(self: *Self, value: T) void {
            self.goal.put(value);
            self.now = value;
            self.step = 0.0;
        }

        /// One control step towards `target`; `a` is `alpha` for the period.
        pub fn aim(self: *Self, target: T, a: T) void {
            const next = self.goal.step(target, a);
            self.step = (next - self.now) / @as(T, @floatFromInt(period));
            // Arrived: on the value itself, so that zero is zero and one is one.
            // So too when the step is too small to count: above 2 the numbers
            // of f32 lie so far apart that this is more than ARRIVED away.
            if (self.goal.is_at(target) and (@abs(target - self.now) <= ARRIVED or self.now + self.step == self.now)) {
                self.now = target;
                self.step = 0.0;
            }
        }

        /// The value for the next sample.
        pub inline fn advance(self: *Self) T {
            self.now += self.step;
            return self.now;
        }

        pub fn is_at(self: *const Self, value: T) bool {
            return self.now == value and self.goal.is_at(value);
        }
    };
}

// ── Tests ────────────────────────────────────────────────────────────

test "a move sets off at rest and arrives at rest" {
    // Steps of 16 samples at 48 kHz, 4 ms per lowpass.
    const a = alpha(f64, 16.0, 0.004, 48_000.0);
    var glide = TwoPole(f64){};
    var before: f64 = 0.0;
    var fastest: f64 = 0.0;
    var first_step: f64 = 0.0;
    var steps: usize = 0;
    while (!glide.is_at(1.0)) : (steps += 1) {
        const value = glide.step(1.0, a);
        const moved = value - before;
        try std.testing.expect(moved >= 0.0); // never back
        if (steps == 0) first_step = moved;
        fastest = @max(fastest, moved);
        before = value;
        try std.testing.expect(steps < 10_000);
    }
    // It sets off slowly: the first step is a fraction of the fastest one.
    // (One lowpass alone takes its largest step first.)
    try std.testing.expect(first_step < 0.3 * fastest);
    // Within a millionth after 16.7 time constants: 67 ms, 200 steps.
    try std.testing.expect(steps > 180 and steps < 220);
    try std.testing.expectEqual(@as(f64, 1.0), glide.now);
}

test "nine tenths of a move are done after four time constants" {
    const a = alpha(f64, 16.0, 0.004, 48_000.0);
    var glide = TwoPole(f64){};
    // 16 ms are 48 steps of 16 samples.
    for (0..48) |_| _ = glide.step(1.0, a);
    // 1 - (1 + t/tau) e^(-t/tau) at t = 4 tau is 0.908.
    try std.testing.expectApproxEqAbs(@as(f64, 0.908), glide.now, 0.01);
}

test "a staircase becomes a curve" {
    // A knob turned from 0 to 1 in 40 steps, one every 25 ms. The largest
    // change from one control step to the next is what is left of a stair:
    // with the two lowpasses a fiftieth of the stair itself.
    const a = alpha(f32, 16.0, 0.004, 48_000.0);
    var glide = TwoPole(f32){};
    var before: f32 = 0.0;
    var largest: f32 = 0.0;
    for (0..40) |stair| {
        const target = @as(f32, @floatFromInt(stair + 1)) / 40.0;
        for (0..75) |_| { // 25 ms in steps of 16 samples
            const value = glide.step(target, a);
            largest = @max(largest, @abs(value - before));
            before = value;
        }
    }
    try std.testing.expect(largest < 0.025 / 3.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), glide.now, 1.0e-3);
}

test "put is there at once, and a value at its target stays on it exactly" {
    var glide = TwoPole(f32){};
    glide.put(0.37);
    try std.testing.expect(glide.is_at(0.37));
    try std.testing.expectEqual(@as(f32, 0.37), glide.step(0.37, 0.5));
    // Down to zero: zero, not a number near it.
    var steps: usize = 0;
    while (!glide.is_at(0.0) and steps < 10_000) : (steps += 1) _ = glide.step(0.0, 0.08);
    try std.testing.expectEqual(@as(f32, 0.0), glide.now);
    try std.testing.expectEqual(@as(f32, 0.0), glide.first);
}

test "a line arrives on its target exactly and moves by no more than its step in between" {
    const a = alpha(f64, 16.0, 0.004, 48_000.0);
    var line = Line(f64, 16){};
    var before: f64 = 0.0;
    var largest: f64 = 0.0;
    var periods: usize = 0;
    while (!line.is_at(1.0)) : (periods += 1) {
        line.aim(1.0, a);
        for (0..16) |_| {
            const value = line.advance();
            largest = @max(largest, @abs(value - before));
            before = value;
        }
        try std.testing.expect(periods < 10_000);
    }
    try std.testing.expectEqual(@as(f64, 1.0), line.now);
    // The steepest part of the S-curve, spread over the samples of a period.
    try std.testing.expect(largest < 0.004);
    line.put(0.25);
    try std.testing.expect(line.is_at(0.25));
}

test "Line in f32 is bit for bit the mix glide the engine wrote out by hand" {
    // The same glide with its lowpasses and its line written out by hand.
    const Old = struct {
        target: f32 = 0.0,
        smooth: TwoPole(f32) = .{},
        now: f32 = 0.0,
        step: f32 = 0.0,
        countdown: u32 = 0,
        fn next(self: *@This(), a: f32) f32 {
            if (self.countdown == 0) {
                const goal = self.smooth.step(self.target, a);
                if (self.smooth.is_at(self.target) and @abs(self.target - self.now) <= ARRIVED) self.now = self.target;
                self.step = (goal - self.now) / @as(f32, 16);
                self.countdown = 16;
            }
            self.countdown -= 1;
            self.now += self.step;
            return self.now;
        }
    };
    var old = Old{};
    var line = Line(f32, 16){};
    var countdown: u32 = 0;
    var target: f32 = 0.0;
    const a = alpha(f32, 16.0, 0.004, 48_000.0);
    var moved: usize = 0;
    // Up, a jump down while on the way, a slow ramp, to zero and resting.
    for (0..48_000) |i| {
        if (i == 0) target = 1.0;
        if (i == 700) target = 0.25;
        if (i >= 5_000 and i < 20_000 and i % 97 == 0) target = @as(f32, @floatFromInt(i % 1000)) / 1000.0;
        if (i == 30_000) target = 0.0;
        old.target = target;
        const want = old.next(a);
        if (countdown == 0) {
            line.aim(target, a);
            countdown = 16;
        }
        countdown -= 1;
        const got = line.advance();
        try std.testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
        if (want != 0.0) moved += 1;
    }
    // It moved, and it came to rest on zero itself.
    try std.testing.expect(moved > 20_000);
    try std.testing.expect(line.is_at(0.0));
}

test "in single precision too a glide arrives, at every time and rate, and nothing jumps at the end" {
    const taus = [_]f32{ 0.001, 0.0025, 0.004, 0.005, 0.008 };
    const rates = [_]f32{ 44_100.0, 48_000.0, 88_200.0, 96_000.0, 176_400.0, 192_000.0 };
    // From and to: a mix, a level, a master volume of 4, a bend of 4 octaves.
    const ways = [_][2]f32{ .{ 0, 1 }, .{ 1, 0 }, .{ 0, 0.5 }, .{ 1, 0.7 }, .{ 0.5, 1 }, .{ 2, 1 }, .{ 0, 2 }, .{ 1, 3.3 }, .{ 0, 4 }, .{ 4, 1 }, .{ 0, -4 } };
    for (taus) |tau| for (rates) |rate| for (ways) |way| {
        const a = alpha(f32, 16.0, tau, rate);
        const from, const to = way;
        var line = Line(f32, 16){};
        line.put(from);
        // Within a millionth after 17 time constants; the last steps are the smallest there are.
        const longest: usize = @intFromFloat(@ceil(30.0 * tau * rate / 16.0));
        var periods: usize = 0;
        var left = @abs(to - from);
        while (!line.is_at(to)) : (periods += 1) {
            if (periods == longest) {
                std.debug.print("{d} ms at {d} Hz, {d} to {d}: the lowpasses stand {e} before the target, the line {e}\n", .{ tau * 1000, rate, from, to, to - line.goal.now, to - line.now });
                return error.NeverArrives;
            }
            const before = line.goal;
            line.aim(to, a);
            // Never away from the target, never past it.
            try std.testing.expect(@abs(to - line.goal.now) <= left);
            try std.testing.expect((to - line.goal.now) * (to - from) >= 0.0);
            left = @abs(to - line.goal.now);
            // Put on its target from no further than ARRIVED away.
            if (line.goal.is_at(to)) try std.testing.expect(@abs(to - before.now) <= ARRIVED and @abs(to - before.first) <= ARRIVED);
            for (0..16) |_| _ = line.advance();
        }
        try std.testing.expectEqual(to, line.now);
    };
}

test "in single precision a glide turned round on its way arrives where it is sent last" {
    // A knob thrown up and taken back halfway while the value is still on its way, and thrown about four times.
    const taus = [_]f32{ 0.001, 0.0025, 0.004, 0.005, 0.008 };
    const rates = [_]f32{ 44_100.0, 48_000.0, 88_200.0, 96_000.0, 176_400.0, 192_000.0 };
    const rides = [_][]const f32{ &.{ 0, 1, 0.5 }, &.{ 1, 0, 1 }, &.{ 0, 4, 1 }, &.{ 0.5, 2, 0 }, &.{ 0, -4, 3.3 }, &.{ 1, 0, 0.7, 0.2, 2, 1 } };
    for (taus) |tau| for (rates) |rate| for (rides) |ride| {
        const a = alpha(f32, 16.0, tau, rate);
        const turn: usize = @intFromFloat(@round(3.0 * tau * rate / 16.0));
        const longest: usize = @intFromFloat(@ceil(30.0 * tau * rate / 16.0));
        const low, const high = std.mem.minMax(f32, ride);
        const last = ride[ride.len - 1];
        var line = Line(f32, 16){};
        line.put(ride[0]);
        for (ride[1 .. ride.len - 1]) |target| for (0..turn) |_| {
            line.aim(target, a);
            for (0..16) |_| _ = line.advance();
            // Still on its way when it is turned round.
            try std.testing.expect(!line.is_at(target));
        };
        var periods: usize = 0;
        while (!line.is_at(last)) : (periods += 1) {
            if (periods == longest) {
                std.debug.print("{d} ms at {d} Hz, turned round to {d}: the lowpasses stand {e} before the target, the line {e}\n", .{ tau * 1000, rate, last, last - line.goal.now, last - line.now });
                return error.NeverArrives;
            }
            line.aim(last, a);
            // Never beyond the places it was sent to.
            try std.testing.expect(line.goal.now >= low and line.goal.now <= high);
            for (0..16) |_| _ = line.advance();
        }
        try std.testing.expectEqual(last, line.now);
    };
}
