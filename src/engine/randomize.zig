const std = @import("std");
const builtin = @import("builtin");
const param = @import("param.zig");

// ── Randomize + Constraints (WP-078) ────────────────────────────────
// Selective parameter randomization with locks and constrained ranges.
// Locked parameters stay unchanged. Each parameter has configurable
// min/max range. Deterministic via xorshift32 PRNG.
// NOT real-time — runs outside audio thread.

// ── xorshift32 PRNG (reused from arpeggiator.zig pattern) ──────────

inline fn xorshift32(state: u32) u32 {
    var s = state;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}

/// Convert xorshift32 state to f32 in [0, 1).
inline fn xorshift_f32(state: u32) f32 {
    return @as(f32, @floatFromInt(state >> 1)) * (1.0 / 2147483648.0);
}

pub const RandomizeConfig = struct {
    const Self = @This();

    locked: [param.PARAM_COUNT]bool = .{false} ** param.PARAM_COUNT,
    min_values: [param.PARAM_COUNT]f32 = .{0.0} ** param.PARAM_COUNT,
    max_values: [param.PARAM_COUNT]f32 = .{1.0} ** param.PARAM_COUNT,
    param_count: u16 = 0,

    /// Create a default config with `count` unlocked params in [0, 1].
    pub fn default(count: u16) RandomizeConfig {
        var cfg = RandomizeConfig{};
        cfg.param_count = count;
        return cfg;
    }

    /// Lock a parameter (excluded from randomization).
    pub fn lock(self: *Self, idx: u16) void {
        if (idx < param.PARAM_COUNT) self.locked[idx] = true;
    }

    /// Unlock a parameter (included in randomization).
    pub fn unlock(self: *Self, idx: u16) void {
        if (idx < param.PARAM_COUNT) self.locked[idx] = false;
    }

    /// Set the constrained range for a parameter.
    pub fn set_range(self: *Self, idx: u16, min_val: f32, max_val: f32) void {
        if (idx < param.PARAM_COUNT) {
            self.min_values[idx] = min_val;
            self.max_values[idx] = max_val;
        }
    }
};

/// Randomize parameters according to config. Locked params stay unchanged.
/// Seed is mutated in-place for deterministic replay.
pub fn randomize(params: []f32, config: *const RandomizeConfig, seed: *u32) void {
    const count = @min(params.len, config.param_count);
    for (0..count) |i| {
        if (config.locked[i]) continue;
        seed.* = xorshift32(seed.*);
        const rand_01 = xorshift_f32(seed.*);
        params[i] = config.min_values[i] + rand_01 * (config.max_values[i] - config.min_values[i]);
    }
}

// ── Tests ──────────────────────────────────────────────────────────

test "AC-1: locked parameter stays unchanged" {
    var t = try std.time.Timer.start();

    var config = RandomizeConfig.default(10);
    config.lock(5);

    var params: [10]f32 = .{0.0} ** 10;
    params[5] = 42.0;
    const original = params[5];

    var seed: u32 = 0xDEADBEEF;
    randomize(&params, &config, &seed);

    try std.testing.expectEqual(original, params[5]);
    // Other params should have changed (with overwhelming probability)
    var changed: u32 = 0;
    for (0..10) |i| {
        if (i != 5 and params[i] != 0.0) changed += 1;
    }
    try std.testing.expect(changed > 0);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-078] AC-1: locked param unchanged PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-2: randomized value in [min, max]" {
    var t = try std.time.Timer.start();

    var config = RandomizeConfig.default(50);
    for (0..50) |i| {
        const idx: u16 = @intCast(i);
        config.set_range(idx, 0.25, 0.75);
    }

    var params: [50]f32 = .{0.0} ** 50;
    var seed: u32 = 0x12345678;
    randomize(&params, &config, &seed);

    for (0..50) |i| {
        try std.testing.expect(params[i] >= 0.25);
        try std.testing.expect(params[i] <= 0.75);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-078] AC-2: values in [min, max] PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-3: same seed gives same result" {
    var t = try std.time.Timer.start();

    const config = RandomizeConfig.default(100);

    var params_a: [100]f32 = .{0.0} ** 100;
    var params_b: [100]f32 = .{0.0} ** 100;

    var seed_a: u32 = 0xCAFEBABE;
    var seed_b: u32 = 0xCAFEBABE;

    randomize(&params_a, &config, &seed_a);
    randomize(&params_b, &config, &seed_b);

    for (0..100) |i| {
        try std.testing.expectEqual(params_a[i], params_b[i]);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-078] AC-3: deterministic PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: all locked gives unchanged preset" {
    var t = try std.time.Timer.start();

    var config = RandomizeConfig.default(20);
    for (0..20) |i| config.lock(@intCast(i));

    var params: [20]f32 = undefined;
    for (0..20) |i| params[i] = @as(f32, @floatFromInt(i)) * 0.1;
    const original = params;

    var seed: u32 = 0xBEEF;
    randomize(&params, &config, &seed);

    for (0..20) |i| {
        try std.testing.expectEqual(original[i], params[i]);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-078] AC-N1: all locked unchanged PASS [{d:.2}ms]\n", .{elapsed});
}

test "default_config: initializes correctly" {
    var t = try std.time.Timer.start();

    const cfg = RandomizeConfig.default(200);
    try std.testing.expectEqual(@as(u16, 200), cfg.param_count);
    try std.testing.expectEqual(false, cfg.locked[0]);
    try std.testing.expectEqual(@as(f32, 0.0), cfg.min_values[0]);
    try std.testing.expectEqual(@as(f32, 1.0), cfg.max_values[0]);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-078] default_config PASS [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: randomize latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const iters: usize = if (strict) 10_000 else 1_000;

    // Full random 200 params
    const config_full = RandomizeConfig.default(200);
    var params: [200]f32 = .{0.0} ** 200;
    var seed: u32 = 0xABCD1234;

    var timer = try std.time.Timer.start();
    for (0..iters) |_| {
        randomize(&params, &config_full, &seed);
        std.mem.doNotOptimizeAway(&params);
    }
    const ns_full = timer.read() / iters;
    const budget_full: u64 = if (strict) 2_000_000 else 200_000_000;
    const pass_full = ns_full < budget_full;

    // Constrained random
    var config_constrained = RandomizeConfig.default(200);
    for (0..200) |i| config_constrained.set_range(@intCast(i), 0.1, 0.9);

    seed = 0xABCD1234;
    timer = try std.time.Timer.start();
    for (0..iters) |_| {
        randomize(&params, &config_constrained, &seed);
        std.mem.doNotOptimizeAway(&params);
    }
    const ns_constrained = timer.read() / iters;
    const budget_constrained: u64 = if (strict) 3_000_000 else 300_000_000;
    const pass_constrained = ns_constrained < budget_constrained;

    // Lock operation
    var config_lock = RandomizeConfig.default(200);
    timer = try std.time.Timer.start();
    for (0..iters) |_| {
        config_lock.lock(42);
        config_lock.unlock(42);
        std.mem.doNotOptimizeAway(&config_lock);
    }
    const ns_lock = timer.read() / iters;
    const budget_lock: u64 = if (strict) 100 else 10_000;
    const pass_lock = ns_lock < budget_lock;

    std.debug.print("\n[WP-078] benchmark: full={}ns (budget: {}ns) {s}, constrained={}ns (budget: {}ns) {s}, lock={}ns (budget: {}ns) {s}\n", .{
        ns_full,        budget_full,        if (pass_full) "PASS" else "<<< FAIL >>>",
        ns_constrained, budget_constrained, if (pass_constrained) "PASS" else "<<< FAIL >>>",
        ns_lock,        budget_lock,        if (pass_lock) "PASS" else "<<< FAIL >>>",
    });

    if (strict) {
        try std.testing.expect(pass_full);
        try std.testing.expect(pass_constrained);
        try std.testing.expect(pass_lock);
    }
}
