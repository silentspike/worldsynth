const std = @import("std");
const builtin = @import("builtin");
const fast_math = @import("../utilities/fast_math.zig");

// ── Granular Engine (WP-053) ────────────────────────────────────────
// Grain-based synthesis with up to 64 simultaneous overlapping grains.
// Each grain has position, duration, pitch, pan and window type.
// grain_rate controls spawn frequency. Produces textures, clouds,
// time-stretching and pitch-shifting from a source buffer.
// Source is a pointer (not embedded) — engine struct stays small.

pub const BLOCK_SIZE: usize = @import("../utilities/block.zig").SIZE;
pub const MAX_GRAINS: u32 = 64;
pub const SOURCE_SIZE: u32 = 262144; // ~6s @ 44.1kHz

pub const WindowType = enum(u2) {
    hann,
    gaussian,
    triangle,
};

/// A grain as it is described when it is placed. The engine keeps its
/// grains as arrays per slot (see GranularEngine).
pub const Grain = struct {
    start_pos: f32 = 0.0,
    phase: f32 = 0.0,
    duration: f32 = 0.05, // seconds
    pitch: f32 = 1.0,
    pan: f32 = 0.0, // [-1, 1]
    window: WindowType = .hann,
};

/// 1 / sqrt(n) for every possible number of sounding grains.
const GRAIN_NORM: [MAX_GRAINS + 1]f32 = blk: {
    var table: [MAX_GRAINS + 1]f32 = undefined;
    table[0] = 1.0;
    for (1..MAX_GRAINS + 1) |n| table[n] = 1.0 / @sqrt(@as(f32, @floatFromInt(n)));
    break :blk table;
};

/// Grains are computed eight at a time.
const LANES = 8;
const FloatLanes = @Vector(LANES, f32);
const IndexLanes = @Vector(LANES, u32);
const ByteLanes = @Vector(LANES, u8);
const LANE_BITS: ByteLanes = .{ 1, 2, 4, 8, 16, 32, 64, 128 };

comptime {
    std.debug.assert(MAX_GRAINS <= 64); // one bit of `active_mask` per grain
    std.debug.assert(MAX_GRAINS % LANES == 0);
}

pub const GranularEngine = struct {
    const Self = @This();

    // The grains, one array per property and one entry per slot. A sample
    // takes eight slots at a time through the same arithmetic: one grain
    // after the other cost 6 ns per grain and sample, which left 16 grains
    // at 13 us of their 16 us and over them as soon as another guest of the
    // host used the neighbouring hardware thread.
    phase: [MAX_GRAINS]f32,
    /// 1 / (duration in samples); infinite for a grain without duration,
    /// which ends with its first sample.
    inv_dur: [MAX_GRAINS]f32,
    start_pos: [MAX_GRAINS]f32,
    pitch: [MAX_GRAINS]f32,
    gain_l: [MAX_GRAINS]f32,
    gain_r: [MAX_GRAINS]f32,
    window: [MAX_GRAINS]WindowType,
    /// Bit per slot that sounds.
    active_mask: u64,
    /// Bit per slot whose window is not the Hann window; a group of eight
    /// with one of these is computed grain by grain.
    other_window_mask: u64,
    /// Tests: compute every grain by itself, the reference for the groups of eight.
    one_by_one: bool,
    source: *const [SOURCE_SIZE]f32,
    source_len: u32,
    grain_rate: f32, // grains per second
    position: f32, // playback position in source [0, source_len)
    scatter: f32, // random position scatter amount
    grain_duration: f32, // duration for new grains (seconds)
    grain_pitch: f32, // pitch for new grains
    pitch_random: f32, // random pitch spread for new grains [0, 1]
    spawn_timer: f32,
    sample_rate: f32,
    // Simple PRNG state for scatter (xorshift32)
    rng_state: u32,

    pub fn init(sample_rate: f32, source: *const [SOURCE_SIZE]f32) Self {
        return .{
            .phase = [_]f32{0.0} ** MAX_GRAINS,
            .inv_dur = [_]f32{0.0} ** MAX_GRAINS,
            .start_pos = [_]f32{0.0} ** MAX_GRAINS,
            .pitch = [_]f32{1.0} ** MAX_GRAINS,
            .gain_l = [_]f32{0.5} ** MAX_GRAINS,
            .gain_r = [_]f32{0.5} ** MAX_GRAINS,
            .window = [_]WindowType{.hann} ** MAX_GRAINS,
            .active_mask = 0,
            .other_window_mask = 0,
            .one_by_one = false,
            .source = source,
            .source_len = SOURCE_SIZE,
            .grain_rate = 20.0,
            .position = 0.0,
            .scatter = 0.0,
            .grain_duration = 0.05,
            .grain_pitch = 1.0,
            .pitch_random = 0.0,
            .spawn_timer = 0.0,
            .sample_rate = sample_rate,
            .rng_state = 0x12345678,
        };
    }

    pub fn set_source(self: *Self, src: *const [SOURCE_SIZE]f32, len: u32) void {
        self.source = src;
        self.source_len = @min(len, SOURCE_SIZE);
    }

    /// Compute window envelope value for position t in [0, 1].
    /// The level of a window at `t` (0 to 1 through the grain); also the UI's grain cloud (#540).
    pub fn window_value(t: f32, wtype: WindowType) f32 {
        return switch (wtype) {
            // 0.5 * (1 - cos(2 pi t)) = sin(pi t)^2, as a polynomial: the
            // library cosine was most of the cost of a grain.
            .hann => blk: {
                const s = fast_math.sin_pi(t);
                break :blk s * s;
            },
            .gaussian => blk: {
                const x = (t - 0.5) / 0.15;
                break :blk fast_math.exp_neg(0.5 * x * x);
            },
            .triangle => 1.0 - 2.0 * @abs(t - 0.5),
        };
    }

    /// Simple xorshift32 PRNG, returns float in [0, 1).
    fn next_random(self: *Self) f32 {
        var x = self.rng_state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.rng_state = x;
        return @as(f32, @floatFromInt(x >> 1)) / @as(f32, @floatFromInt(@as(u32, 0x7FFFFFFF)));
    }

    fn spawn_grain(self: *Self) void {
        // The first free slot; with all of them sounding the spawn is skipped.
        const free = ~self.active_mask;
        if (free == 0) return;
        const slot: usize = @ctz(free);
        var pos = self.position;
        if (self.scatter > 0.0) {
            const offset = (self.next_random() - 0.5) * 2.0 * self.scatter;
            pos += offset;
        }
        // Wrap position into source range
        const len_f: f32 = @floatFromInt(self.source_len);
        if (len_f > 0.0) {
            pos = @mod(pos, len_f);
        }
        const pitch_rand = if (self.pitch_random > 0.0)
            (self.next_random() - 0.5) * 2.0 * self.pitch_random
        else
            0.0;
        self.place_grain(slot, .{
            .start_pos = pos,
            .phase = 0.0,
            .duration = self.grain_duration,
            .pitch = std.math.clamp(self.grain_pitch + pitch_rand, 0.125, 4.0),
            .pan = (self.next_random() - 0.5) * 0.5, // slight random pan
            .window = .hann,
        });
    }

    /// Put a grain into a slot and let it sound. `spawn_grain` does it for
    /// the grains of the engine's rate; tests and benchmarks place their own.
    pub fn place_grain(self: *Self, slot: usize, grain: Grain) void {
        const dur_samples = grain.duration * self.sample_rate;
        const bit = @as(u64, 1) << @intCast(slot);
        self.phase[slot] = grain.phase;
        self.inv_dur[slot] = if (dur_samples > 0.0) 1.0 / dur_samples else std.math.inf(f32);
        self.start_pos[slot] = grain.start_pos;
        self.pitch[slot] = grain.pitch;
        self.gain_l[slot] = 0.5 - grain.pan * 0.5;
        self.gain_r[slot] = 0.5 + grain.pan * 0.5;
        self.window[slot] = grain.window;
        self.active_mask |= bit;
        if (grain.window == .hann) self.other_window_mask &= ~bit else self.other_window_mask |= bit;
    }

    /// Process a single sample. Returns [L, R].
    /// Output is normalized by 1/sqrt(active_grains) to keep amplitude
    /// bounded regardless of grain count (standard for uncorrelated signals).
    pub inline fn process_sample(self: *Self) [2]f32 {
        @setFloatMode(.optimized);
        var out_l: f32 = 0.0;
        var out_r: f32 = 0.0;
        var active: u32 = 0;
        // A source whose length is a power of two (the engine's always is)
        // wraps with a mask instead of a division per grain and sample.
        const source_len = self.source_len;
        const wrap_mask: u32 = if (source_len != 0 and (source_len & (source_len - 1)) == 0) source_len - 1 else 0;
        const in_groups = wrap_mask != 0 and !self.one_by_one;

        // In slot order, group by group.
        var remaining = self.active_mask;
        var base: usize = 0;
        while (remaining != 0) : ({
            remaining >>= LANES;
            base += LANES;
        }) {
            const group: u8 = @truncate(remaining);
            if (group == 0) continue;
            const others: u8 = @truncate(self.other_window_mask >> @intCast(base));
            var sounding: u8 = undefined;
            if (in_groups and group & others == 0) {
                const zero: FloatLanes = @splat(0.0);
                const one: FloatLanes = @splat(1.0);
                const in_use = (@as(ByteLanes, @splat(group)) & LANE_BITS) != @as(ByteLanes, @splat(0));
                const phase: FloatLanes = self.phase[base..][0..LANES].*;
                const t = phase * @as(FloatLanes, self.inv_dur[base..][0..LANES].*);
                // A grain sounds while it is inside its window; NaN (no duration) is outside.
                const inside = @select(bool, in_use, t < one, @as(@Vector(LANES, bool), @splat(false)));
                sounding = @bitCast(inside);

                // Hann: 0.5 * (1 - cos(2 pi t)) = sin(pi t)^2.
                const sine = fast_math.sin_pi_unit(LANES, t);
                const win = sine * sine;

                // Read from the source with pitch shift. Slots that do not
                // sound read position 0: what they hold must not reach the
                // conversion to an index.
                const read_pos = @select(f32, inside, @as(FloatLanes, self.start_pos[base..][0..LANES].*) + phase * @as(FloatLanes, self.pitch[base..][0..LANES].*), zero);
                const floor_pos = @floor(read_pos);
                const frac = read_pos - floor_pos;
                const mask: IndexLanes = @splat(wrap_mask);
                const idx0: [LANES]u32 = @as(IndexLanes, @intFromFloat(floor_pos)) & mask;
                var s0: [LANES]f32 = undefined;
                var s1: [LANES]f32 = undefined;
                inline for (0..LANES) |lane| {
                    s0[lane] = self.source[idx0[lane]];
                    s1[lane] = self.source[(idx0[lane] + 1) & wrap_mask];
                }
                // Linear interpolation
                const sample = (@as(FloatLanes, s0) * (one - frac) + @as(FloatLanes, s1) * frac) * win;
                const heard = @select(f32, inside, sample, zero);

                // Pan distribution
                out_l += @reduce(.Add, heard * @as(FloatLanes, self.gain_l[base..][0..LANES].*));
                out_r += @reduce(.Add, heard * @as(FloatLanes, self.gain_r[base..][0..LANES].*));
                self.phase[base..][0..LANES].* = @select(f32, inside, phase + one, phase);
            } else {
                sounding = 0;
                var pending = group;
                while (pending != 0) {
                    const lane: u3 = @intCast(@ctz(pending));
                    pending &= pending - 1;
                    const slot = base + lane;
                    const t = self.phase[slot] * self.inv_dur[slot];
                    if (!(t < 1.0)) continue;
                    const win = window_value(t, self.window[slot]);

                    // Read from source with pitch shift (integer wrap — faster than float @mod)
                    const read_pos = self.start_pos[slot] + self.phase[slot] * self.pitch[slot];
                    const floor_pos = @floor(read_pos);
                    const frac = read_pos - floor_pos;
                    const whole: u32 = @intFromFloat(floor_pos);
                    const idx0 = if (wrap_mask != 0) whole & wrap_mask else whole % source_len;
                    const idx1 = if (idx0 + 1 >= source_len) 0 else idx0 + 1;

                    // Linear interpolation
                    const sample = (self.source[idx0] * (1.0 - frac) + self.source[idx1] * frac) * win;

                    // Pan distribution
                    out_l += sample * self.gain_l[slot];
                    out_r += sample * self.gain_r[slot];

                    self.phase[slot] += 1.0;
                    sounding |= @as(u8, 1) << lane;
                }
            }
            active += @popCount(sounding);
            // What was in use and no longer sounds has reached the end of its window.
            const ended = group & ~sounding;
            if (ended != 0) self.active_mask &= ~(@as(u64, ended) << @intCast(base));
        }

        // Normalize by 1/sqrt(N) — standard for uncorrelated grain signals
        if (active > 1) {
            const norm = GRAIN_NORM[active];
            out_l *= norm;
            out_r *= norm;
        }

        // Spawn new grains based on grain_rate
        if (self.grain_rate > 0.0) {
            self.spawn_timer += 1.0;
            const interval = self.sample_rate / self.grain_rate;
            if (self.spawn_timer >= interval) {
                self.spawn_timer -= interval;
                self.spawn_grain();
            }
        }

        return .{ out_l, out_r };
    }

    /// Process a block of 128 stereo samples.
    pub fn process_block(self: *Self, out_l: *[BLOCK_SIZE]f32, out_r: *[BLOCK_SIZE]f32) void {
        for (0..BLOCK_SIZE) |i| {
            const s = self.process_sample();
            out_l[i] = s[0];
            out_r[i] = s[1];
        }
    }

    pub fn reset(self: *Self) void {
        self.active_mask = 0;
        self.other_window_mask = 0;
        self.phase = [_]f32{0.0} ** MAX_GRAINS;
        self.spawn_timer = 0.0;
        self.position = 0.0;
    }

    /// Count currently active grains.
    pub fn active_grain_count(self: *const Self) u32 {
        return @popCount(self.active_mask);
    }
};

// ── Tests ────────────────────────────────────────────────────────────

fn make_test_source() [SOURCE_SIZE]f32 {
    var src: [SOURCE_SIZE]f32 = undefined;
    for (0..SOURCE_SIZE) |i| {
        // Simple sine wave at ~440Hz / 44100 = 0.01 period
        const phase = @as(f32, @floatFromInt(i)) * 2.0 * std.math.pi * 440.0 / 44100.0;
        src[i] = @sin(phase);
    }
    return src;
}

test "AC-1: 10 simultaneous grains, output < 2.0 amplitude" {
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 0.0; // Manual spawn only
    eng.grain_duration = 0.1; // 100ms grains

    // Manually activate 10 grains at different positions
    for (0..10) |i| {
        eng.place_grain(i, .{
            .start_pos = @as(f32, @floatFromInt(i * 1000)),
            .phase = 0.0,
            .duration = 0.1,
            .pitch = 1.0,
            .pan = 0.0,
            .window = .hann,
        });
    }

    var max_amp: f32 = 0.0;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Process several blocks
    for (0..10) |_| {
        eng.process_block(&out_l, &out_r);
        for (out_l, out_r) |l, r| {
            max_amp = @max(max_amp, @abs(l));
            max_amp = @max(max_amp, @abs(r));
        }
    }

    std.debug.print("\n[WP-053] 10 grains max amplitude: {d:.4}\n", .{max_amp});
    try std.testing.expect(max_amp < 2.0);
    try std.testing.expect(max_amp > 0.0); // Should produce some output
}

test "AC-2: grain_rate=0 → silence after grain expiry" {
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 0.0;
    eng.grain_duration = 0.001; // Very short: ~44 samples

    // Manually spawn one grain
    eng.place_grain(0, .{
        .start_pos = 0.0,
        .phase = 0.0,
        .duration = 0.001,
        .pitch = 1.0,
        .pan = 0.0,
        .window = .hann,
    });

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // After enough processing, grain should expire
    eng.process_block(&out_l, &out_r);
    eng.process_block(&out_l, &out_r); // Grain definitely expired (128+128 > 44 samples)

    // No active grains, no spawning → silence
    try std.testing.expect(eng.active_grain_count() == 0);

    eng.process_block(&out_l, &out_r);
    var sum: f32 = 0.0;
    for (out_l, out_r) |l, r| {
        sum += @abs(l) + @abs(r);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), sum, 1e-6);
}

test "AC-N1: no NaN/Inf after 44100 samples" {
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 50.0; // Aggressive spawning
    eng.grain_duration = 0.05;
    eng.position = 10000.0;
    eng.scatter = 5000.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Process ~44100 samples (345 blocks)
    for (0..345) |_| {
        eng.process_block(&out_l, &out_r);
        for (out_l, out_r) |l, r| {
            try std.testing.expect(!std.math.isNan(l));
            try std.testing.expect(!std.math.isInf(l));
            try std.testing.expect(!std.math.isNan(r));
            try std.testing.expect(!std.math.isInf(r));
        }
    }
}

test "window functions produce expected shapes" {
    // Hann: 0 at edges, 1 at center
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), GranularEngine.window_value(0.0, .hann), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), GranularEngine.window_value(0.5, .hann), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), GranularEngine.window_value(1.0, .hann), 1e-6);

    // Triangle: 0 at edges, 1 at center
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), GranularEngine.window_value(0.0, .triangle), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), GranularEngine.window_value(0.5, .triangle), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), GranularEngine.window_value(1.0, .triangle), 1e-6);

    // Gaussian: peak at center, > 0 at edges
    const gauss_center = GranularEngine.window_value(0.5, .gaussian);
    const gauss_edge = GranularEngine.window_value(0.0, .gaussian);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), gauss_center, 1e-6);
    try std.testing.expect(gauss_edge > 0.0);
    try std.testing.expect(gauss_edge < 0.1); // Should be small
}

test "grain spawn and auto-deactivation" {
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 100.0; // Spawn frequently
    eng.grain_duration = 0.01; // 10ms = 441 samples

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Process a few blocks — grains should spawn and expire
    for (0..10) |_| {
        eng.process_block(&out_l, &out_r);
    }

    // Some grains should have been spawned
    try std.testing.expect(eng.active_grain_count() > 0);

    // Stop spawning and let all grains expire
    eng.grain_rate = 0.0;
    for (0..50) |_| {
        eng.process_block(&out_l, &out_r);
    }
    try std.testing.expect(eng.active_grain_count() == 0);
}

test "reset clears all grains" {
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 100.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..5) |_| eng.process_block(&out_l, &out_r);

    try std.testing.expect(eng.active_grain_count() > 0);
    eng.reset();
    try std.testing.expect(eng.active_grain_count() == 0);
    try std.testing.expect(eng.spawn_timer == 0.0);
}

// ── Benchmarks ──────────────────────────────────────────────────────

fn setup_active_grains(eng: *GranularEngine, count: u32) void {
    for (0..count) |i| {
        eng.place_grain(i, .{
            .start_pos = @as(f32, @floatFromInt(i * 1000)),
            .phase = 0.0,
            .duration = 1000.0, // Very long — must not expire during benchmark
            .pitch = 1.0,
            .pan = @as(f32, @floatFromInt(i % 3)) * 0.5 - 0.5,
            .window = .hann,
        });
    }
}

test "benchmark: 16 grains" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 0.0; // No auto-spawn during benchmark

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        setup_active_grains(&eng, 16);
        eng.process_block(&out_l, &out_r);
    }

    setup_active_grains(&eng, 16);
    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |iter| {
        if (iter % 256 == 0) setup_active_grains(&eng, 16); // prevent phase drift
        eng.process_block(&out_l, &out_r);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 16000 else 400_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-053] 16 grains: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: 32 grains" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 0.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        setup_active_grains(&eng, 32);
        eng.process_block(&out_l, &out_r);
    }

    setup_active_grains(&eng, 32);
    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |iter| {
        if (iter % 256 == 0) setup_active_grains(&eng, 32);
        eng.process_block(&out_l, &out_r);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 32000 else 800_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-053] 32 grains: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: 64 grains" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var src = make_test_source();
    var eng = GranularEngine.init(44100.0, &src);
    eng.grain_rate = 0.0;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        setup_active_grains(&eng, 64);
        eng.process_block(&out_l, &out_r);
    }

    setup_active_grains(&eng, 64);
    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |iter| {
        if (iter % 256 == 0) setup_active_grains(&eng, 64);
        eng.process_block(&out_l, &out_r);
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 64000 else 1_600_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-053] 64 grains: {}ns/block (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "grains in groups of eight sound like grains one by one" {
    // Two engines with the same grains: one computes them in groups of
    // eight, the other each by itself. A dense cloud with scatter and random
    // pitch, so that grains start and end all the time and the slots fill
    // in every pattern.
    var src = make_test_source();
    var grouped = GranularEngine.init(48000.0, &src);
    var single = GranularEngine.init(48000.0, &src);
    single.one_by_one = true;
    for ([_]*GranularEngine{ &grouped, &single }) |eng| {
        eng.grain_rate = 640.0;
        eng.grain_duration = 0.03;
        eng.scatter = 20000.0;
        eng.pitch_random = 0.8;
        eng.position = 1000.0;
    }
    var worst: f32 = 0.0;
    var most: u32 = 0;
    var loudest: f32 = 0.0;
    for (0..40_000) |n| {
        if (n == 20_000) {
            // A grain with another window in the middle of a group, one
            // without duration, one that starts late in its window.
            for ([_]*GranularEngine{ &grouped, &single }) |eng| {
                eng.place_grain(21, .{ .start_pos = 300.0, .duration = 0.02, .window = .triangle, .pan = -0.4 });
                eng.place_grain(22, .{ .start_pos = 500.0, .duration = 0.0 });
                eng.place_grain(23, .{ .start_pos = 700.0, .duration = 0.01, .phase = 400.0, .pitch = 2.5 });
            }
        }
        const a = grouped.process_sample();
        const b = single.process_sample();
        worst = @max(worst, @max(@abs(a[0] - b[0]), @abs(a[1] - b[1])));
        loudest = @max(loudest, @abs(b[0]));
        try std.testing.expectEqual(single.active_mask, grouped.active_mask);
        most = @max(most, single.active_grain_count());
    }
    std.debug.print("\n[WP-053] groups of eight against one by one: largest difference {e:.2}, up to {d} grains, peak {d:.3}\n", .{ worst, most, loudest });
    try std.testing.expect(most >= 17); // more than two groups in use
    try std.testing.expect(loudest > 0.1);
    try std.testing.expect(worst < 2e-6);
}
