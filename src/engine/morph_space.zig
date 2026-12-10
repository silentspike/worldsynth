const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");
const optimal_transport = @import("optimal_transport.zig");

// ── N-Preset Morph Space (WP-077) ──────────────────────────────────
// 2-8 presets placed in 2D space. Cursor position determines weighted
// blend using Inverse-Distance Weighting (Shepard's method). Optional
// OT morphing via optimal_transport for wavetable frames.
// Zero heap allocation. All preallocated.

pub const MorphPoint = struct {
    params: [param.PARAM_COUNT]f32 = .{0.0} ** param.PARAM_COUNT,
    x: f32 = 0.0,
    y: f32 = 0.0,
    active: bool = false,
};

pub const MorphSpace = struct {
    const Self = @This();

    points: [8]MorphPoint = .{MorphPoint{}} ** 8,
    point_count: u8 = 0,
    cursor_x: f32 = 0.5,
    cursor_y: f32 = 0.5,

    /// Add a preset point at position (x, y). Returns false if full.
    pub fn add_point(self: *Self, x: f32, y: f32, params: []const f32) bool {
        if (self.point_count >= 8) return false;
        const pt = &self.points[self.point_count];
        pt.x = x;
        pt.y = y;
        const len = @min(params.len, param.PARAM_COUNT);
        @memcpy(pt.params[0..len], params[0..len]);
        pt.active = true;
        self.point_count += 1;
        return true;
    }

    /// Remove a point by index.
    pub fn remove_point(self: *Self, idx: u3) void {
        if (self.points[idx].active) {
            self.points[idx].active = false;
        }
    }

    /// Set cursor position in 2D space.
    pub fn set_cursor(self: *Self, x: f32, y: f32) void {
        self.cursor_x = x;
        self.cursor_y = y;
    }

    /// IDW-weighted blend of all active points into output.
    pub fn get_blend(self: *const Self, output: []f32) void {
        const len = @min(output.len, param.PARAM_COUNT);

        // Count active points
        var active_count: u8 = 0;
        for (&self.points) |*p| {
            if (p.active) active_count += 1;
        }

        // No active points → silence
        if (active_count == 0) {
            @memset(output[0..len], 0.0);
            return;
        }

        // Compute IDW weights
        var weights: [8]f32 = .{0.0} ** 8;
        var total_weight: f32 = 0.0;
        var exact_match: ?usize = null;

        for (&self.points, 0..) |*p, i| {
            if (!p.active) continue;
            const dx = self.cursor_x - p.x;
            const dy = self.cursor_y - p.y;
            const dist_sq = dx * dx + dy * dy;
            if (dist_sq < 1e-6) {
                exact_match = i;
                break;
            }
            weights[i] = 1.0 / dist_sq;
            total_weight += weights[i];
        }

        // Exact match: 100% that point
        if (exact_match) |idx| {
            @memcpy(output[0..len], self.points[idx].params[0..len]);
            return;
        }

        // Normalize and blend
        @memset(output[0..len], 0.0);
        for (&self.points, 0..) |*p, i| {
            if (!p.active) continue;
            const w = weights[i] / total_weight;
            for (0..len) |j| {
                output[j] += p.params[j] * w;
            }
        }
    }

    /// The frame at `t` of the transport between the wavetable frames of two points
    /// (optimal_transport.optimal_morph). Not for the audio thread.
    pub fn morph_pair_ot(
        self: *const Self,
        a_idx: u3,
        b_idx: u3,
        t: f32,
        frame_a: *const [optimal_transport.FRAME_SIZE]f32,
        frame_b: *const [optimal_transport.FRAME_SIZE]f32,
        frame_out: *[optimal_transport.FRAME_SIZE]f32,
    ) void {
        if (!self.points[a_idx].active or !self.points[b_idx].active) return;
        optimal_transport.optimal_morph(frame_a, frame_b, t, frame_out);
    }
};

// ── Tests ──────────────────────────────────────────────────────────

test "AC-1: cursor on preset 1 gives 100% preset 1" {
    var t = try std.time.Timer.start();

    var ms = MorphSpace{};
    var params: [100]f32 = undefined;
    for (0..100) |i| params[i] = @as(f32, @floatFromInt(i)) + 1.0;

    _ = ms.add_point(0.5, 0.5, &params);
    ms.set_cursor(0.5, 0.5);

    var output: [100]f32 = .{0.0} ** 100;
    ms.get_blend(&output);

    for (0..100) |i| {
        try std.testing.expectEqual(params[i], output[i]);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] AC-1: cursor on preset = 100% PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-2: cursor in center of 4 equidistant presets gives equal blend" {
    var t = try std.time.Timer.start();

    var ms = MorphSpace{};
    // 4 presets at corners
    var p0: [10]f32 = .{100.0} ** 10;
    var p1: [10]f32 = .{200.0} ** 10;
    var p2: [10]f32 = .{300.0} ** 10;
    var p3: [10]f32 = .{400.0} ** 10;

    _ = ms.add_point(0.0, 0.0, &p0);
    _ = ms.add_point(1.0, 0.0, &p1);
    _ = ms.add_point(0.0, 1.0, &p2);
    _ = ms.add_point(1.0, 1.0, &p3);

    ms.set_cursor(0.5, 0.5); // equidistant from all 4

    var output: [10]f32 = .{0.0} ** 10;
    ms.get_blend(&output);

    // Equal blend: (100+200+300+400)/4 = 250
    for (0..10) |i| {
        try std.testing.expectApproxEqAbs(@as(f32, 250.0), output[i], 0.01);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] AC-2: center = equal blend PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-3: IDW weights sum to 1.0" {
    var t = try std.time.Timer.start();

    var ms = MorphSpace{};
    // 3 presets with single-value params = 1.0
    var one: [1]f32 = .{1.0};
    _ = ms.add_point(0.0, 0.0, &one);
    _ = ms.add_point(1.0, 0.0, &one);
    _ = ms.add_point(0.5, 1.0, &one);

    ms.set_cursor(0.3, 0.4);
    var output: [1]f32 = .{0.0};
    ms.get_blend(&output);

    // If all params=1.0 and weights sum to 1.0, output must be 1.0
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), output[0], 1e-5);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] AC-3: weights sum to 1.0 PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: 0 active presets gives silence" {
    var t = try std.time.Timer.start();

    const ms = MorphSpace{};
    var output: [50]f32 = .{99.0} ** 50;
    ms.get_blend(&output);

    for (0..50) |i| {
        try std.testing.expectEqual(@as(f32, 0.0), output[i]);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] AC-N1: 0 presets = silence PASS [{d:.2}ms]\n", .{elapsed});
}

test "remove_point: deactivates correctly" {
    var t = try std.time.Timer.start();

    var ms = MorphSpace{};
    var p: [10]f32 = .{1.0} ** 10;
    _ = ms.add_point(0.0, 0.0, &p);
    try std.testing.expectEqual(@as(u8, 1), ms.point_count);
    try std.testing.expect(ms.points[0].active);

    ms.remove_point(0);
    try std.testing.expect(!ms.points[0].active);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] remove_point PASS [{d:.2}ms]\n", .{elapsed});
}

test "morph_pair_ot: delegates to optimal_transport" {
    var t = try std.time.Timer.start();

    var ms = MorphSpace{};
    var p: [10]f32 = .{1.0} ** 10;
    _ = ms.add_point(0.0, 0.0, &p);
    _ = ms.add_point(1.0, 1.0, &p);

    // Create two simple frames
    var frame_a: [optimal_transport.FRAME_SIZE]f32 = .{0.0} ** optimal_transport.FRAME_SIZE;
    var frame_b: [optimal_transport.FRAME_SIZE]f32 = .{1.0} ** optimal_transport.FRAME_SIZE;
    var frame_out: [optimal_transport.FRAME_SIZE]f32 = .{0.0} ** optimal_transport.FRAME_SIZE;

    // Morph at t=0 should give frame_a
    ms.morph_pair_ot(0, 1, 0.0, &frame_a, &frame_b, &frame_out);
    try std.testing.expectEqual(frame_a[0], frame_out[0]);

    // Morph at t=1 should give frame_b
    ms.morph_pair_ot(0, 1, 1.0, &frame_a, &frame_b, &frame_out);
    try std.testing.expectEqual(frame_b[0], frame_out[0]);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-077] morph_pair_ot PASS [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: morph space IDW + OT latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const iters: usize = if (strict) 10_000 else 1_000;

    // Setup: N presets with 200 params each
    var output: [200]f32 = .{0.0} ** 200;

    // 2 presets IDW
    var ms2 = MorphSpace{};
    var p: [200]f32 = undefined;
    for (0..200) |i| p[i] = @floatFromInt(i);
    _ = ms2.add_point(0.0, 0.0, &p);
    for (0..200) |i| p[i] = @as(f32, @floatFromInt(i)) + 100.0;
    _ = ms2.add_point(1.0, 1.0, &p);
    ms2.set_cursor(0.3, 0.7);

    var timer = try std.time.Timer.start();
    for (0..iters) |_| {
        ms2.get_blend(&output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_2p = timer.read() / iters;
    const budget_2p: u64 = if (strict) 2000 else 200_000;
    const pass_2p = ns_2p < budget_2p;

    // 4 presets IDW
    var ms4 = MorphSpace{};
    for (0..4) |i| {
        for (0..200) |j| p[j] = @as(f32, @floatFromInt(i * 200 + j));
        const fx: f32 = @floatFromInt(i % 2);
        const fy: f32 = @floatFromInt(i / 2);
        _ = ms4.add_point(fx, fy, &p);
    }
    ms4.set_cursor(0.5, 0.5);

    timer = try std.time.Timer.start();
    for (0..iters) |_| {
        ms4.get_blend(&output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_4p = timer.read() / iters;
    const budget_4p: u64 = if (strict) 4000 else 400_000;
    const pass_4p = ns_4p < budget_4p;

    // 8 presets IDW
    var ms8 = MorphSpace{};
    for (0..8) |i| {
        for (0..200) |j| p[j] = @as(f32, @floatFromInt(i * 200 + j));
        const fi: f32 = @floatFromInt(i);
        _ = ms8.add_point(fi * 0.14, fi * 0.12, &p);
    }
    ms8.set_cursor(0.5, 0.5);

    timer = try std.time.Timer.start();
    for (0..iters) |_| {
        ms8.get_blend(&output);
        std.mem.doNotOptimizeAway(&output);
    }
    const ns_8p = timer.read() / iters;
    const budget_8p: u64 = if (strict) 8000 else 800_000;
    const pass_8p = ns_8p < budget_8p;

    // OT morph (2 presets, wavetable frames)
    var frame_a: [optimal_transport.FRAME_SIZE]f32 = undefined;
    var frame_b: [optimal_transport.FRAME_SIZE]f32 = undefined;
    var frame_out: [optimal_transport.FRAME_SIZE]f32 = undefined;
    for (0..optimal_transport.FRAME_SIZE) |i| {
        const phase = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(optimal_transport.FRAME_SIZE));
        frame_a[i] = @sin(phase * std.math.pi * 2.0);
        frame_b[i] = @sin(phase * std.math.pi * 4.0);
    }

    timer = try std.time.Timer.start();
    for (0..iters) |_| {
        ms2.morph_pair_ot(0, 1, 0.5, &frame_a, &frame_b, &frame_out);
        std.mem.doNotOptimizeAway(&frame_out);
    }
    const ns_ot = timer.read() / iters;
    // The transport of two frames given as samples: their partials are
    // found, the way between them, one frame of it, and its samples
    // (0.2 ms on the appliance). The 10 us that stood here were the budget of
    // the crossfade this function used to be. Nothing in the audio thread
    // calls it; a wavetable is filled once (optimal_transport.fill_wavetable).
    const budget_ot: u64 = if (strict) 600_000 else 60_000_000;
    const pass_ot = ns_ot < budget_ot;

    std.debug.print("\n[WP-077] benchmark: 2P={}ns (budget: {}ns) {s}, 4P={}ns (budget: {}ns) {s}, 8P={}ns (budget: {}ns) {s}, OT={}ns (budget: {}ns) {s}\n", .{
        ns_2p, budget_2p, if (pass_2p) "PASS" else "<<< FAIL >>>",
        ns_4p, budget_4p, if (pass_4p) "PASS" else "<<< FAIL >>>",
        ns_8p, budget_8p, if (pass_8p) "PASS" else "<<< FAIL >>>",
        ns_ot, budget_ot, if (pass_ot) "PASS" else "<<< FAIL >>>",
    });

    if (strict) {
        try std.testing.expect(pass_2p);
        try std.testing.expect(pass_4p);
        try std.testing.expect(pass_8p);
        try std.testing.expect(pass_ot);
    }
}
