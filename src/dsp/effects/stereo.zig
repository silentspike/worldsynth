const std = @import("std");
const builtin = @import("builtin");

// ── Stereo Widener Mid/Side (WP-047) ────────────────────────────
// Mid/Side encoding/decoding for stereo width control. Width 0 = mono,
// 1 = unity (passthrough), 2 = extra wide. Stateless, zero heap.

pub const BLOCK_SIZE: u32 = @import("../utilities/block.zig").SIZE;

pub const StereoWidener = struct {
    const Self = @This();

    width: f32 = 1.0,

    pub fn init() Self {
        return .{};
    }

    pub fn set_width(self: *Self, w: f32) void {
        self.width = std.math.clamp(w, 0.0, 2.0);
    }

    /// Process one stereo sample pair. Returns [L, R].
    pub inline fn process_sample(self: *const Self, l: f32, r: f32) [2]f32 {
        const mid = (l + r) * 0.5;
        const side = (l - r) * 0.5 * self.width;
        return .{ mid + side, mid - side };
    }

    /// Process a block of stereo samples.
    pub fn process_block(
        self: *const Self,
        out_l: *[BLOCK_SIZE]f32,
        out_r: *[BLOCK_SIZE]f32,
        in_l: *const [BLOCK_SIZE]f32,
        in_r: *const [BLOCK_SIZE]f32,
    ) void {
        for (out_l, out_r, in_l, in_r) |*ol, *or_, *il, *ir| {
            const result = self.process_sample(il.*, ir.*);
            ol.* = result[0];
            or_.* = result[1];
        }
    }

    /// Process a stereo block in place while the width glides: it is
    /// `from + step` at the first sample and moves on by `step` with every
    /// sample. Returns the width at the last sample. The mid signal, and with
    /// it the mono sum, is the same before and after at any width.
    pub fn process_glide(l: []f32, r: []f32, from: f32, step: f32) f32 {
        std.debug.assert(l.len == r.len);
        const lanes = 8;
        const V = @Vector(lanes, f32);
        const count: V = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
        const half: V = @splat(0.5);
        var i: usize = 0;
        while (i + lanes <= l.len) : (i += lanes) {
            const done: V = @splat(@floatFromInt(i));
            const width = @as(V, @splat(from)) + @as(V, @splat(step)) * (done + count);
            const left: V = l[i..][0..lanes].*;
            const right: V = r[i..][0..lanes].*;
            const mid = (left + right) * half;
            const side = (left - right) * half * width;
            l[i..][0..lanes].* = mid + side;
            r[i..][0..lanes].* = mid - side;
        }
        while (i < l.len) : (i += 1) {
            const width = from + step * @as(f32, @floatFromInt(i + 1));
            const mid = (l[i] + r[i]) * 0.5;
            const side = (l[i] - r[i]) * 0.5 * width;
            l[i] = mid + side;
            r[i] = mid - side;
        }
        return from + step * @as(f32, @floatFromInt(l.len));
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: width=0 produces mono (L == R)" {
    var sw = StereoWidener.init();
    sw.width = 0.0;

    const result = sw.process_sample(0.8, 0.2);
    try std.testing.expectEqual(result[0], result[1]);

    // Also test with varying input
    for (0..100) |i| {
        const l: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.5;
        const r: f32 = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.5;
        const res = sw.process_sample(l, r);
        try std.testing.expectEqual(res[0], res[1]);
    }
}

test "AC-2: width=1 passes input unchanged" {
    const sw = StereoWidener.init();
    const l: f32 = 0.7;
    const r: f32 = 0.3;

    const result = sw.process_sample(l, r);
    try std.testing.expectApproxEqAbs(l, result[0], 0.0001);
    try std.testing.expectApproxEqAbs(r, result[1], 0.0001);
}

test "AC-N1: width=2 widens stereo (side amplitude doubled)" {
    var sw1 = StereoWidener.init();
    sw1.width = 1.0;
    var sw2 = StereoWidener.init();
    sw2.width = 2.0;

    const l: f32 = 0.8;
    const r: f32 = 0.2;

    const r1 = sw1.process_sample(l, r);
    const r2 = sw2.process_sample(l, r);

    const spread1 = @abs(r1[0] - r1[1]);
    const spread2 = @abs(r2[0] - r2[1]);

    try std.testing.expect(spread2 > spread1);
}

test "M/S roundtrip: encode then decode preserves signal" {
    // Width=1 is identity, so encode→decode should be lossless
    const sw = StereoWidener.init();
    const inputs = [_][2]f32{
        .{ 0.5, 0.3 },
        .{ -0.7, 0.4 },
        .{ 1.0, -1.0 },
        .{ 0.0, 0.0 },
    };
    for (inputs) |pair| {
        const result = sw.process_sample(pair[0], pair[1]);
        try std.testing.expectApproxEqAbs(pair[0], result[0], 0.0001);
        try std.testing.expectApproxEqAbs(pair[1], result[1], 0.0001);
    }
}

test "mono input stays mono at any width" {
    // Mono input (L == R) → side = 0 → output is always mono
    var sw = StereoWidener.init();
    const widths = [_]f32{ 0.0, 0.5, 1.0, 1.5, 2.0 };
    for (widths) |w| {
        sw.width = w;
        const result = sw.process_sample(0.5, 0.5);
        try std.testing.expectApproxEqAbs(result[0], result[1], 0.0001);
    }
}

test "process_block matches sequential process_sample" {
    const sw = StereoWidener{ .width = 1.5 };

    var in_l: [BLOCK_SIZE]f32 = undefined;
    var in_r: [BLOCK_SIZE]f32 = undefined;
    for (&in_l, &in_r, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
        r.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
    }

    var block_l: [BLOCK_SIZE]f32 = undefined;
    var block_r: [BLOCK_SIZE]f32 = undefined;
    sw.process_block(&block_l, &block_r, &in_l, &in_r);

    for (0..BLOCK_SIZE) |i| {
        const result = sw.process_sample(in_l[i], in_r[i]);
        try std.testing.expectApproxEqAbs(block_l[i], result[0], 0.0001);
        try std.testing.expectApproxEqAbs(block_r[i], result[1], 0.0001);
    }
}

test "process_glide with no step is process_sample at that width" {
    const sw = StereoWidener{ .width = 0.4 };
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var expected: [BLOCK_SIZE][2]f32 = undefined;
    for (&l, &r, &expected, 0..) |*left, *right, *want, i| {
        left.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
        right.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
        want.* = sw.process_sample(left.*, right.*);
    }
    const end = StereoWidener.process_glide(&l, &r, 0.4, 0.0);
    try std.testing.expectEqual(@as(f32, 0.4), end);
    for (l, r, expected) |left, right, want| {
        try std.testing.expectEqual(want[0], left);
        try std.testing.expectEqual(want[1], right);
    }
}

test "process_glide: any block length, the same as sample by sample" {
    // The engine hands over whatever the host asks for, not only 128.
    for ([_]usize{ 1, 7, 8, 9, 37, 64, 127, 128 }) |len| {
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        var want_l: [BLOCK_SIZE]f32 = undefined;
        var want_r: [BLOCK_SIZE]f32 = undefined;
        const from: f32 = 1.6;
        const step: f32 = -0.011;
        for (0..len) |i| {
            l[i] = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
            r[i] = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
            const sw = StereoWidener{ .width = from + step * @as(f32, @floatFromInt(i + 1)) };
            const want = sw.process_sample(l[i], r[i]);
            want_l[i] = want[0];
            want_r[i] = want[1];
        }
        const end = StereoWidener.process_glide(l[0..len], r[0..len], from, step);
        try std.testing.expectEqual(from + step * @as(f32, @floatFromInt(len)), end);
        try std.testing.expectEqualSlices(f32, want_l[0..len], l[0..len]);
        try std.testing.expectEqualSlices(f32, want_r[0..len], r[0..len]);
    }
}

test "process_glide moves the width sample by sample and keeps the mid" {
    // From unity to mono over one block: the side signal shrinks in equal
    // steps, the sum of the channels does not change, the last sample is mono.
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (&l, &r) |*left, *right| {
        left.* = 0.5;
        right.* = -0.25;
    }
    const step: f32 = -1.0 / @as(f32, @floatFromInt(BLOCK_SIZE));
    const end = StereoWidener.process_glide(&l, &r, 1.0, step);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), end, 1e-6);
    var previous_side: f32 = 0.75;
    for (l, r, 1..) |left, right, n| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), left + right, 1e-6);
        const side = left - right;
        const width = 1.0 + step * @as(f32, @floatFromInt(n));
        try std.testing.expectApproxEqAbs(0.75 * width, side, 1e-6);
        try std.testing.expect(side < previous_side);
        previous_side = side;
    }
    try std.testing.expectApproxEqAbs(l[BLOCK_SIZE - 1], r[BLOCK_SIZE - 1], 1e-6);
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: Stereo Widener process_glide" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var source_l: [BLOCK_SIZE]f32 = undefined;
    var source_r: [BLOCK_SIZE]f32 = undefined;
    for (&source_l, &source_r, 0..) |*left, *right, i| {
        left.* = @sin(@as(f32, @floatFromInt(i)) * 0.1) * 0.4;
        right.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.3;
    }
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;

    // Start and step are only known when this runs: with constants the
    // compiler works the glide out ahead of time. The block is copied in
    // fresh each time, because the stage works in place and its own output
    // fed back would run off to zero or to infinity; the two copies of 512
    // bytes are part of the time.
    var from: f32 = 0.25;
    var step: f32 = 1.5 / @as(f32, @floatFromInt(BLOCK_SIZE));
    std.mem.doNotOptimizeAway(&from);
    std.mem.doNotOptimizeAway(&step);

    const warmup: usize = if (strict) 1000 else 100;
    var end: f32 = 0.0;
    for (0..warmup) |_| {
        @memcpy(&l, &source_l);
        @memcpy(&r, &source_r);
        end = StereoWidener.process_glide(&l, &r, from, step);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.75), end, 1e-5);

    const iterations: u64 = if (strict) 2_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        @memcpy(&l, &source_l);
        @memcpy(&r, &source_r);
        end = StereoWidener.process_glide(&l, &r, from, step);
        std.mem.doNotOptimizeAway(&l);
        std.mem.doNotOptimizeAway(&r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 150 else 10_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-047] Stereo Widener glide: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Stereo Widener process_block" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    // The width and the signals are not known to the compiler: with a
    // constant width and constant blocks it worked the result out once and
    // the loop measured nothing (4 ns for 128 samples).
    var width: f32 = 1.5;
    std.mem.doNotOptimizeAway(&width);
    const sw = StereoWidener{ .width = width };

    var in_l: [BLOCK_SIZE]f32 = undefined;
    var in_r: [BLOCK_SIZE]f32 = undefined;
    for (&in_l, &in_r, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.21) * 0.3;
        r.* = @sin(@as(f32, @floatFromInt(i)) * 0.13) * 0.2;
    }
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| sw.process_block(&out_l, &out_r, &in_l, &in_r);

    const iterations: u64 = if (strict) 2_000_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(&in_l);
        std.mem.doNotOptimizeAway(&in_r);
        sw.process_block(&out_l, &out_r, &in_l, &in_r);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 150 else 10_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-047] Stereo Widener: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}
