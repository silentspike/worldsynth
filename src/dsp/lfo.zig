const std = @import("std");
const fast_math = @import("utilities/fast_math.zig");
const builtin = @import("builtin");

// ── LFO Audio-Rate (WP-037) ─────────────────────────────────────────
// Preallocated pool of 32 LFOs with audio-rate capability (up to 20kHz).
// Supports sine, saw, square, triangle, and sample-and-hold waveforms.
// Phase accumulator uses f64 for sub-Hz precision. Zero heap allocation.

pub const BLOCK_SIZE: u32 = 128;

pub const Waveform = enum(u3) {
    sine,
    saw,
    square,
    triangle,
    sample_and_hold,
    step_seq, // 16-step sequencer mode
    custom, // user-drawn wavetable (256 points)
};

pub const SyncMode = enum(u1) { free, tempo_sync };
pub const RetriggerMode = enum(u2) { free, sync, random };
pub const Polarity = enum(u1) { bipolar, unipolar };

/// Polyrhythmic rate multipliers: 3/4, 5/4, 7/8, 11/8.
pub const poly_ratios = [_]f32{ 0.75, 1.25, 0.875, 1.375 };

pub fn apply_ratio(base_rate: f32, ratio_idx: usize) f32 {
    if (ratio_idx >= poly_ratios.len) return base_rate;
    return base_rate * poly_ratios[ratio_idx];
}

// ── xorshift32 PRNG (reused from osc_sine_noise.zig pattern) ────────

inline fn xorshift32(state: u32) u32 {
    var s = state;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}

inline fn u32_to_f32(val: u32) f32 {
    return @as(f32, @floatFromInt(@as(i32, @bitCast(val)))) * (1.0 / 2147483648.0);
}

// ── LFO ─────────────────────────────────────────────────────────────

pub const MAX_STEPS: usize = 16;
pub const CUSTOM_TABLE_SIZE: usize = 64;

pub const LFO = struct {
    const Self = @This();

    phase: f64 = 0.0,
    rate: f32 = 1.0,
    depth: f32 = 1.0,
    waveform: Waveform = .sine,
    sync_mode: SyncMode = .free,
    retrigger: RetriggerMode = .free,
    polarity: Polarity = .bipolar,
    phase_offset: f32 = 0.0, // 0-1, added to phase for start offset
    morph: f32 = 0.0, // 0-1, blend between current waveform and next
    fade_in_samples: u32 = 0, // 0 = no fade, >0 = fade-in duration
    fade_counter: u32 = 0, // current position in fade-in
    value: f32 = 0.0,
    sh_value: f32 = 0.0,
    sh_state: u32 = 0x12345678,
    prev_phase: f64 = 0.0,
    active: bool = false,

    // Step sequencer data
    steps: [MAX_STEPS]f32 = [_]f32{0.0} ** MAX_STEPS,
    step_count: u8 = 8, // active steps (1-16)
    step_smooth: f32 = 0.0, // 0=hard steps, 1=smooth interpolation
    step_prev_val: f32 = 0.0, // for smoothing between steps

    // Custom drawable wavetable (64 points, -1..+1)
    custom_table: [64]f32 = [_]f32{0.0} ** 64,

    /// Where it stands at power-up: phase, fade-in, sample-and-hold and
    /// steps from their start; its settings stay.
    pub fn restart(self: *Self) void {
        const start: Self = .{};
        self.phase = start.phase;
        self.prev_phase = start.prev_phase;
        self.fade_counter = start.fade_counter;
        self.value = start.value;
        self.sh_value = start.sh_value;
        self.sh_state = start.sh_state;
        self.step_prev_val = start.step_prev_val;
    }

    /// Reset phase on note-on (for sync/random retrigger modes).
    pub inline fn retrigger_note_on(self: *Self) void {
        switch (self.retrigger) {
            .sync => {
                self.phase = @as(f64, self.phase_offset);
                self.fade_counter = 0;
            },
            .random => {
                self.sh_state = xorshift32(self.sh_state);
                self.phase = @as(f64, @as(f32, @floatFromInt(self.sh_state & 0xFFFF)) / 65536.0);
                self.fade_counter = 0;
            },
            .free => {},
        }
    }

    /// Set fade-in time in seconds (converted to samples internally).
    pub inline fn set_fade_in(self: *Self, seconds: f32, sample_rate: f32) void {
        self.fade_in_samples = if (seconds > 0.001)
            @intFromFloat(@max(1.0, seconds * sample_rate))
        else
            0;
    }

    /// Compute raw waveform value at given phase.
    inline fn waveform_at(wf: Waveform, ph: f64) f32 {
        return switch (wf) {
            // Polynomial sine (error 2e-7): the library call in double
            // precision was a quarter of the cost of an idle engine block.
            .sine => fast_math.sin_pi(@floatCast(2.0 * ph)),
            .saw => @as(f32, @floatCast(2.0 * ph - 1.0)),
            .square => if (ph < 0.5) @as(f32, 1.0) else @as(f32, -1.0),
            .triangle => @as(f32, @floatCast(4.0 * @abs(ph - 0.5) - 1.0)),
            .sample_and_hold, .step_seq, .custom => 0.0, // handled separately (stateful)
        };
    }

    pub inline fn process_sample(self: *Self, sample_rate: f32) f32 {
        self.prev_phase = self.phase;
        self.phase += @as(f64, @floatCast(self.rate)) / @as(f64, @floatCast(sample_rate));
        if (self.phase >= 1.0) self.phase -= 1.0;

        // Effective phase with offset
        var eff_phase = self.phase + @as(f64, self.phase_offset);
        if (eff_phase >= 1.0) eff_phase -= 1.0;

        // Raw waveform value
        var raw: f32 = undefined;
        if (self.waveform == .sample_and_hold) {
            if (self.phase < self.prev_phase) {
                self.sh_state = xorshift32(self.sh_state);
                self.sh_value = u32_to_f32(self.sh_state);
            }
            raw = self.sh_value;
        } else if (self.waveform == .step_seq) {
            // Step sequencer: phase 0-1 maps to steps 0..step_count-1
            const count_f: f32 = @floatFromInt(@max(1, self.step_count));
            const step_pos = @as(f32, @floatCast(eff_phase)) * count_f;
            const step_idx: usize = @min(@as(usize, @intFromFloat(step_pos)), @as(usize, self.step_count) - 1);
            const target_val = self.steps[step_idx] * 2.0 - 1.0; // 0..1 → -1..+1 bipolar
            // Smoothing between steps
            if (self.step_smooth > 0.001) {
                const alpha = 1.0 - @exp(-6.0 * self.step_smooth / count_f);
                self.step_prev_val += (target_val - self.step_prev_val) * alpha;
                raw = self.step_prev_val;
            } else {
                raw = target_val;
                self.step_prev_val = target_val;
            }
        } else if (self.waveform == .custom) {
            // Custom drawable wavetable: linear interpolation over 64 points
            const tbl_size: f32 = @floatFromInt(CUSTOM_TABLE_SIZE);
            const idx_f = @as(f32, @floatCast(eff_phase)) * tbl_size;
            const idx: usize = @min(@as(usize, @intFromFloat(idx_f)), CUSTOM_TABLE_SIZE - 1);
            const frac = idx_f - @as(f32, @floatFromInt(idx));
            const next_idx = (idx + 1) % CUSTOM_TABLE_SIZE;
            raw = self.custom_table[idx] * (1.0 - frac) + self.custom_table[next_idx] * frac;
        } else {
            raw = waveform_at(self.waveform, eff_phase);
        }

        // Morph: blend with next waveform
        if (self.morph > 0.001) {
            const next_wf: Waveform = switch (self.waveform) {
                .sine => .triangle,
                .triangle => .saw,
                .saw => .square,
                .square => .sample_and_hold,
                .sample_and_hold => .sine,
                .step_seq => .sine,
                .custom => .sine,
            };
            const next_val = waveform_at(next_wf, eff_phase);
            raw = raw * (1.0 - self.morph) + next_val * self.morph;
        }

        // Polarity first, then depth and fade: unipolar runs 0..depth. With
        // the depth applied before, (depth x + 1) / 2 gave 0.5 at depth 0,
        // a modulation where none was set (#532).
        var shaped = switch (self.polarity) {
            .bipolar => raw, // [-1, 1]
            .unipolar => (raw + 1.0) * 0.5, // [0, 1]
        };
        shaped *= self.depth;

        // Fade-in envelope
        if (self.fade_in_samples > 0 and self.fade_counter < self.fade_in_samples) {
            const fade: f32 = @as(f32, @floatFromInt(self.fade_counter)) /
                @as(f32, @floatFromInt(self.fade_in_samples));
            shaped *= fade;
            self.fade_counter += 1;
        }
        self.value = shaped;

        return self.value;
    }

    /// True while every sample the LFO produces is zero: no depth.
    pub inline fn is_silent(self: *const Self) bool {
        return self.depth == 0.0;
    }

    /// Advance by `frames` samples without computing them, for a silent LFO.
    /// Phase, fade-in position and the random sequence of sample-and-hold end
    /// where process_n would leave them, so the LFO is in step when its depth
    /// is turned up.
    pub fn advance_silent(self: *Self, frames: usize, sample_rate: f32) void {
        const inc = @as(f64, @floatCast(self.rate)) / @as(f64, @floatCast(sample_rate));
        const total = self.phase + inc * @as(f64, @floatFromInt(frames));
        const wraps = @floor(total);
        self.prev_phase = self.phase;
        self.phase = total - wraps;
        if (self.waveform == .sample_and_hold) {
            var w: usize = @intFromFloat(@min(wraps, 1.0e6));
            while (w > 0) : (w -= 1) {
                self.sh_state = xorshift32(self.sh_state);
                self.sh_value = u32_to_f32(self.sh_state);
            }
        }
        if (self.fade_in_samples > 0 and self.fade_counter < self.fade_in_samples) {
            const left = self.fade_in_samples - self.fade_counter;
            self.fade_counter += @intCast(@min(@as(usize, left), frames));
        }
        self.value = 0.0;
    }

    /// Process a full block of samples.
    pub fn process_block(self: *Self, buf: *[BLOCK_SIZE]f32, sample_rate: f32) void {
        for (buf) |*sample| {
            sample.* = self.process_sample(sample_rate);
        }
    }

    /// Render as many samples as the caller plays. The engine is called with
    /// the period of the audio device, which can be shorter than a block.
    pub fn process_n(self: *Self, out: []f32, sample_rate: f32) void {
        for (out) |*sample| {
            sample.* = self.process_sample(sample_rate);
        }
    }
};

// ── LFO Pool ────────────────────────────────────────────────────────

pub const MAX_LFOS: u32 = 32;

pub const LFOPool = struct {
    const Self = @This();

    lfos: [MAX_LFOS]LFO,
    active_count: u32,

    pub fn init() Self {
        return .{
            .lfos = [_]LFO{.{}} ** MAX_LFOS,
            .active_count = 0,
        };
    }

    /// Add an LFO to the pool. Returns slot index or null if full.
    pub fn add(self: *Self, rate: f32, waveform: Waveform, sync_mode: SyncMode) ?usize {
        for (&self.lfos, 0..) |*lfo, idx| {
            if (!lfo.active) {
                lfo.* = .{
                    .rate = rate,
                    .waveform = waveform,
                    .sync_mode = sync_mode,
                    .active = true,
                    .sh_state = 0x12345678 +% @as(u32, @intCast(idx)),
                };
                self.active_count += 1;
                return idx;
            }
        }
        return null;
    }

    /// Configure an existing LFO slot with all parameters.
    pub fn configure(self: *Self, idx: usize, rate: f32, depth: f32, waveform: Waveform, retrigger: RetriggerMode, polarity: Polarity, phase_offset: f32, morph: f32, fade_in_s: f32, sample_rate: f32) void {
        if (idx >= MAX_LFOS) return;
        var lfo = &self.lfos[idx];
        lfo.rate = rate;
        lfo.depth = depth;
        lfo.waveform = waveform;
        lfo.retrigger = retrigger;
        lfo.polarity = polarity;
        lfo.phase_offset = phase_offset;
        lfo.morph = morph;
        lfo.set_fade_in(fade_in_s, sample_rate);
        if (!lfo.active) {
            lfo.active = true;
            self.active_count += 1;
        }
    }

    /// Every LFO where it stands at power-up, whatever its mode: its phase,
    /// its fade-in and its sample-and-hold from their start (a System Reset
    /// holds them there until the first note, #513).
    pub fn restart_all(self: *Self) void {
        for (&self.lfos) |*lfo| lfo.restart();
    }

    /// Retrigger all active LFOs that have sync/random mode (called on note_on).
    pub fn retrigger_all(self: *Self) void {
        for (&self.lfos) |*lfo| {
            if (lfo.active) lfo.retrigger_note_on();
        }
    }

    /// Get current output value of an LFO slot (last computed sample).
    pub inline fn get_value(self: *const Self, idx: usize) f32 {
        if (idx >= MAX_LFOS) return 0;
        return self.lfos[idx].value;
    }

    /// Remove an LFO from the pool.
    pub fn remove(self: *Self, idx: usize) void {
        if (idx < MAX_LFOS and self.lfos[idx].active) {
            self.lfos[idx].active = false;
            self.active_count -= 1;
        }
    }

    /// Process all active LFOs for one block.
    pub fn process_all_block(self: *Self, bufs: *[MAX_LFOS][BLOCK_SIZE]f32, sample_rate: f32) void {
        if (self.active_count == 0) return;
        for (&self.lfos, 0..) |*lfo, idx| {
            if (lfo.active) {
                lfo.process_block(&bufs[idx], sample_rate);
            }
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AC-1: Sine 1Hz correct waveform over 44100 samples" {
    var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true };
    const sr: f32 = 44100.0;

    // Advance to ~25% of the cycle (peak)
    for (0..11025) |_| {
        _ = lfo.process_sample(sr);
    }
    // At 25% (phase ~0.25): sin(2*pi*0.25) = 1.0
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), lfo.value, 0.001);

    // Advance to ~50% (zero crossing)
    for (0..11025) |_| {
        _ = lfo.process_sample(sr);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), lfo.value, 0.001);

    // Advance to ~75% (trough)
    for (0..11025) |_| {
        _ = lfo.process_sample(sr);
    }
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), lfo.value, 0.001);

    // Advance to ~100% (back to zero)
    for (0..11025) |_| {
        _ = lfo.process_sample(sr);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), lfo.value, 0.01);
}

test "AC-2: 32 LFOs pool, no malloc" {
    var pool = LFOPool.init();
    const waveforms = [_]Waveform{ .sine, .saw, .square, .triangle, .sample_and_hold };

    for (0..MAX_LFOS) |i| {
        const idx = pool.add(
            @as(f32, @floatFromInt(i + 1)),
            waveforms[i % waveforms.len],
            .free,
        );
        try std.testing.expect(idx != null);
    }
    try std.testing.expectEqual(@as(u32, MAX_LFOS), pool.active_count);

    // 33rd must fail
    const overflow = pool.add(1.0, .sine, .free);
    try std.testing.expect(overflow == null);

    // Process all
    var bufs: [MAX_LFOS][BLOCK_SIZE]f32 = undefined;
    pool.process_all_block(&bufs, 44100.0);

    // Verify output is non-zero for active LFOs
    for (0..MAX_LFOS) |i| {
        var has_nonzero = false;
        for (bufs[i]) |v| {
            if (v != 0.0) {
                has_nonzero = true;
                break;
            }
        }
        // S&H starts at 0 before first wrap, so skip that check for S&H at low rate
        if (waveforms[i % waveforms.len] != .sample_and_hold) {
            try std.testing.expect(has_nonzero);
        }
    }
}

test "AC-N1: Phase stays in [0.0, 1.0) after 1M samples" {
    var lfo = LFO{ .rate = 440.0, .waveform = .sine, .active = true };
    const sr: f32 = 44100.0;

    for (0..1_000_000) |_| {
        _ = lfo.process_sample(sr);
    }
    try std.testing.expect(lfo.phase >= 0.0);
    try std.testing.expect(lfo.phase < 1.0);
}

test "AC-N2: All 5 waveforms produce values in [-1.0, 1.0]" {
    const waveforms = [_]Waveform{ .sine, .saw, .square, .triangle, .sample_and_hold };

    for (waveforms) |wf| {
        var lfo = LFO{ .rate = 100.0, .waveform = wf, .active = true };
        const sr: f32 = 44100.0;

        for (0..10_000) |_| {
            const v = lfo.process_sample(sr);
            try std.testing.expect(v >= -1.0);
            try std.testing.expect(v <= 1.0);
        }
    }
}

test "S&H: value changes only on phase wrap" {
    // It checked that the phase wrapped, not that a new value came (#538, B11).
    var lfo = LFO{ .rate = 1.0, .waveform = .sample_and_hold, .active = true };
    const sr: f32 = 100.0; // 100 samples per cycle
    _ = lfo.process_sample(sr);
    var held = lfo.value;
    var last_phase = lfo.phase;
    var changes: usize = 0;
    for (1..1000) |_| {
        _ = lfo.process_sample(sr);
        if (lfo.phase < last_phase) {
            // A new cycle, a new value.
            try std.testing.expect(lfo.value != held);
            changes += 1;
            held = lfo.value;
        } else {
            try std.testing.expectEqual(held, lfo.value);
        }
        last_phase = lfo.phase;
    }
    try std.testing.expect(changes == 9 or changes == 10);
}

test "Audio-rate: 20kHz phase correct" {
    var lfo = LFO{ .rate = 20000.0, .waveform = .sine, .active = true };
    const sr: f32 = 44100.0;

    // At 20kHz and 44100 SR, we get ~2.2 cycles per block
    var buf: [BLOCK_SIZE]f32 = undefined;
    lfo.process_block(&buf, sr);

    // Phase should have advanced by 128 * 20000/44100 = ~58.05 cycles
    // Phase should be valid
    try std.testing.expect(lfo.phase >= 0.0);
    try std.testing.expect(lfo.phase < 1.0);

    // Output should be valid sine values
    for (buf) |v| {
        try std.testing.expect(v >= -1.0);
        try std.testing.expect(v <= 1.0);
    }
}

test "Polyrhythmic ratios" {
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), apply_ratio(10.0, 0), 1e-6); // 10 * 3/4
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), apply_ratio(10.0, 1), 1e-6); // 10 * 5/4
    try std.testing.expectApproxEqAbs(@as(f32, 8.75), apply_ratio(10.0, 2), 1e-6); // 10 * 7/8
    try std.testing.expectApproxEqAbs(@as(f32, 13.75), apply_ratio(10.0, 3), 1e-6); // 10 * 11/8

    // Out of bounds returns base rate
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), apply_ratio(10.0, 99), 1e-6);
}

test "Pool remove and reuse" {
    var pool = LFOPool.init();
    const idx = pool.add(1.0, .sine, .free).?;
    try std.testing.expectEqual(@as(u32, 1), pool.active_count);

    pool.remove(idx);
    try std.testing.expectEqual(@as(u32, 0), pool.active_count);

    const idx2 = pool.add(2.0, .saw, .free).?;
    try std.testing.expectEqual(idx, idx2);
    try std.testing.expectEqual(@as(u32, 1), pool.active_count);
}

test "Pool remove bounds check" {
    var pool = LFOPool.init();
    pool.remove(0); // no crash on empty
    pool.remove(MAX_LFOS); // out of bounds
    pool.remove(MAX_LFOS + 100);
    try std.testing.expectEqual(@as(u32, 0), pool.active_count);
}

test "Pool early out when no active LFOs" {
    var pool = LFOPool.init();
    var bufs: [MAX_LFOS][BLOCK_SIZE]f32 = [_][BLOCK_SIZE]f32{[_]f32{0.0} ** BLOCK_SIZE} ** MAX_LFOS;
    pool.process_all_block(&bufs, 44100.0);
    // All buffers remain zero
    for (bufs) |buf| {
        for (buf) |v| {
            try std.testing.expectEqual(@as(f32, 0.0), v);
        }
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

test "benchmark: LFO sine 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true };
    var buf: [BLOCK_SIZE]f32 = undefined;

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 10_000 else 500_000;
    std.debug.print("\n[WP-037] LFO sine 1Hz: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    try std.testing.expect(ns < budget);
}

test "benchmark: LFO S&H 128 samples" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var lfo = LFO{ .rate = 1.0, .waveform = .sample_and_hold, .active = true };
    var buf: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 10_000 else 500_000;
    std.debug.print("\n[WP-037] LFO S&H 1Hz: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    try std.testing.expect(ns < budget);
}

test "benchmark: LFO audio-rate 20kHz" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var lfo = LFO{ .rate = 20000.0, .waveform = .sine, .active = true };
    var buf: [BLOCK_SIZE]f32 = undefined;

    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }

    const iterations: u64 = if (strict) 500_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        lfo.process_block(&buf, 44100.0);
        std.mem.doNotOptimizeAway(&buf);
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (strict) 10_000 else 500_000;
    std.debug.print("\n[WP-037] LFO sine 20kHz: {}ns/block (budget: {}ns)\n", .{ ns, budget });
    try std.testing.expect(ns < budget);
}

test "benchmark: 32 LFOs mixed waveforms" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const waveforms = [_]Waveform{ .sine, .saw, .square, .triangle, .sample_and_hold };

    var pool = LFOPool.init();
    for (0..MAX_LFOS) |i| {
        _ = pool.add(
            @as(f32, @floatFromInt(i + 1)) * 0.5,
            waveforms[i % waveforms.len],
            .free,
        );
    }

    var bufs: [MAX_LFOS][BLOCK_SIZE]f32 = undefined;

    // Warmup
    for (0..500) |_| {
        pool.process_all_block(&bufs, 44100.0);
        std.mem.doNotOptimizeAway(&bufs);
    }

    const iterations: u64 = if (strict) 200_000 else 5_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        pool.process_all_block(&bufs, 44100.0);
        std.mem.doNotOptimizeAway(&bufs);
    }
    const ns = timer.read() / iterations;
    const ns_per_lfo = ns / MAX_LFOS;

    const budget: u64 = if (strict) 100_000 else 5_000_000;
    std.debug.print("\n[WP-037] 32 LFOs mixed: {}ns total, {}ns/LFO (budget: {}ns)\n", .{ ns, ns_per_lfo, budget });
    try std.testing.expect(ns < budget);
}

// ═══════════════════════════════════════════════════════════════════════
// DIGITAL QUALITY TESTS — LFO accuracy, features, modulation
// ═══════════════════════════════════════════════════════════════════════

test "LFO-A1: sine rate accuracy at 2Hz" {
    var lfo = LFO{ .rate = 2.0, .waveform = .sine, .active = true, .depth = 1.0 };
    const sr: f32 = 48000.0;
    // Skip first cycle to avoid start-at-zero counting ambiguity
    for (0..48000) |_| _ = lfo.process_sample(sr);
    // Count over next 2 seconds = 96000 samples → expect 4 positive crossings
    var zero_crossings: u32 = 0;
    var prev: f32 = lfo.process_sample(sr);
    for (0..95999) |_| {
        const v = lfo.process_sample(sr);
        if (prev <= 0 and v > 0) zero_crossings += 1;
        prev = v;
    }
    // 2Hz × 2 seconds = 4 positive zero-crossings
    try std.testing.expectEqual(@as(u32, 4), zero_crossings);
}

test "LFO-A2: all waveforms bounded [-1, 1]" {
    const sr: f32 = 48000.0;
    const waveforms = [_]Waveform{ .sine, .saw, .square, .triangle, .sample_and_hold };
    for (waveforms) |wf| {
        var lfo = LFO{ .rate = 7.3, .waveform = wf, .active = true, .depth = 1.0 };
        for (0..48000) |_| {
            const v = lfo.process_sample(sr);
            try std.testing.expect(v >= -1.0 and v <= 1.0);
            try std.testing.expect(!std.math.isNan(v));
        }
    }
}

test "LFO-A3: depth scales output" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 0.5 };
    var max_val: f32 = 0;
    for (0..48000) |_| {
        const v = @abs(lfo.process_sample(sr));
        if (v > max_val) max_val = v;
    }
    // depth=0.5 → max output ~0.5
    try std.testing.expect(max_val > 0.45 and max_val < 0.55);
}

test "LFO-A4: unipolar output in [0, 1]" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 3.0, .waveform = .sine, .active = true, .depth = 1.0, .polarity = .unipolar };
    for (0..48000) |_| {
        const v = lfo.process_sample(sr);
        try std.testing.expect(v >= 0.0 and v <= 1.0);
    }
}

test "LFO-A5: phase offset shifts start" {
    const sr: f32 = 48000.0;
    // phase_offset=0.25 → sine starts at sin(2*pi*0.25) = 1.0
    var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 1.0, .phase_offset = 0.25 };
    const first = lfo.process_sample(sr);
    // First sample should be near peak (sin(2*pi*0.25) ≈ 1.0)
    try std.testing.expect(first > 0.95);
}

test "LFO-A6: fade-in ramps from 0" {
    // It asked for a first sample under 0.01, which a sine at 10 Hz is
    // anyway, and a peak under 0.7 in a window where a sine stays under
    // 0.588: it passed without any fade (#538, B11). Against the same LFO
    // without the fade, each sample is now the fade's share of it.
    const sr: f32 = 48000.0;
    var faded = LFO{ .rate = 10.0, .waveform = .sine, .active = true, .depth = 1.0 };
    var plain = LFO{ .rate = 10.0, .waveform = .sine, .active = true, .depth = 1.0 };
    faded.set_fade_in(0.1, sr); // 100 ms, 4800 samples
    var checked: usize = 0;
    for (0..9600) |n| {
        const f = faded.process_sample(sr);
        const p = plain.process_sample(sr);
        const share: f32 = @min(1.0, @as(f32, @floatFromInt(n)) / 4800.0);
        try std.testing.expectApproxEqAbs(share * p, f, 1e-4);
        if (@abs(p) > 0.5) checked += 1;
    }
    try std.testing.expect(checked > 3000);
}

test "LFO-A7: retrigger sync resets phase" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 1.0, .waveform = .saw, .active = true, .depth = 1.0, .retrigger = .sync };
    // Advance phase
    for (0..24000) |_| _ = lfo.process_sample(sr);
    // Phase should be ~0.5
    try std.testing.expect(lfo.phase > 0.4 and lfo.phase < 0.6);
    // Retrigger → phase resets to 0
    lfo.retrigger_note_on();
    try std.testing.expect(lfo.phase < 0.01);
}

test "LFO-A8: retrigger random varies phase" {
    var phases: [10]f64 = undefined;
    for (0..10) |i| {
        var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 1.0, .retrigger = .random, .sh_state = 0x12345678 +% @as(u32, @intCast(i)) };
        lfo.retrigger_note_on();
        phases[i] = lfo.phase;
    }
    // At least 5 different phases
    var unique: u32 = 1;
    for (1..10) |i| {
        var is_new = true;
        for (0..i) |j| {
            if (@abs(phases[i] - phases[j]) < 0.01) {
                is_new = false;
                break;
            }
        }
        if (is_new) unique += 1;
    }
    try std.testing.expect(unique >= 5);
}

test "LFO-A9: morph blends waveforms" {
    const sr: f32 = 48000.0;
    // morph=0 → pure sine, morph=1 → pure triangle
    var lfo_pure = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 1.0, .morph = 0.0 };
    var lfo_morph = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 1.0, .morph = 0.5 };
    // Advance both past initial zero region
    _ = lfo_pure.process_sample(sr);
    _ = lfo_morph.process_sample(sr);
    for (0..12000) |_| {
        _ = lfo_pure.process_sample(sr);
        _ = lfo_morph.process_sample(sr);
    }
    const vp = lfo_pure.process_sample(sr);
    const vm = lfo_morph.process_sample(sr);
    // They should be different (morph blends triangle into sine)
    try std.testing.expect(@abs(vp - vm) > 0.01);
}

test "LFO-A10: audio-rate 20kHz bounded" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 20000.0, .waveform = .sine, .active = true, .depth = 1.0 };
    for (0..480000) |_| {
        const v = lfo.process_sample(sr);
        try std.testing.expect(v >= -1.0 and v <= 1.0);
        try std.testing.expect(!std.math.isNan(v));
        try std.testing.expect(!std.math.isInf(v));
    }
    // Phase should still be valid
    try std.testing.expect(lfo.phase >= 0.0 and lfo.phase < 1.0);
}

test "LFO-A11: step sequencer produces stepped output" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 2.0, .waveform = .step_seq, .active = true, .depth = 1.0, .step_count = 4 };
    // Set 4 steps: 0.0, 0.5, 1.0, 0.25
    lfo.steps[0] = 0.0;
    lfo.steps[1] = 0.5;
    lfo.steps[2] = 1.0;
    lfo.steps[3] = 0.25;
    // Process enough samples for 1 full cycle (48000/2 = 24000 samples)
    var vals: [4]f32 = undefined;
    for (0..4) |step| {
        // Advance to middle of each step (6000 samples per step at 4 steps/cycle)
        for (0..3000) |_| _ = lfo.process_sample(sr);
        vals[step] = lfo.process_sample(sr);
        for (0..2999) |_| _ = lfo.process_sample(sr);
    }
    // Step values should be distinct (mapped 0..1 → -1..+1)
    try std.testing.expect(vals[0] != vals[1]);
    try std.testing.expect(vals[1] != vals[2]);
}

test "LFO-A12: custom wavetable lookup" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 1.0, .waveform = .custom, .active = true, .depth = 1.0 };
    // Fill custom table with a simple ramp
    for (0..CUSTOM_TABLE_SIZE) |i| {
        lfo.custom_table[i] = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(CUSTOM_TABLE_SIZE - 1)) * 2.0 - 1.0;
    }
    // Process and verify output follows ramp shape
    var max_val: f32 = -2.0;
    var min_val: f32 = 2.0;
    for (0..48000) |_| {
        const v = lfo.process_sample(sr);
        if (v > max_val) max_val = v;
        if (v < min_val) min_val = v;
        try std.testing.expect(v >= -1.1 and v <= 1.1);
    }
    // Ramp should reach near +1 and -1
    try std.testing.expect(max_val > 0.9);
    try std.testing.expect(min_val < -0.9);
}

test "LFO-A13: step sequencer bounded with smooth" {
    const sr: f32 = 48000.0;
    var lfo = LFO{ .rate = 4.0, .waveform = .step_seq, .active = true, .depth = 1.0, .step_count = 8, .step_smooth = 0.5 };
    // Random-ish step values
    for (0..8) |i| lfo.steps[i] = @as(f32, @floatFromInt(i)) / 7.0;
    for (0..96000) |_| {
        const v = lfo.process_sample(sr);
        try std.testing.expect(v >= -1.1 and v <= 1.1);
        try std.testing.expect(!std.math.isNan(v));
    }
}

test "LFO-A14: morph accuracy sine→triangle at 0.5" {
    const sr: f32 = 48000.0;
    // morph=0.5 → output should be 0.5*sine + 0.5*triangle
    var lfo = LFO{ .rate = 1.0, .waveform = .sine, .active = true, .depth = 1.0, .morph = 0.5 };
    // Advance to peak region (phase ~0.25 where sine=1, triangle=1)
    for (0..12000) |_| _ = lfo.process_sample(sr);
    const v = lfo.process_sample(sr);
    // At phase 0.25: sine(2*pi*0.25)=1.0, triangle(0.25)=4*|0.25-0.5|-1 = 0.0
    // morph=0.5: 0.5*1.0 + 0.5*0.0 = 0.5
    // Allow tolerance for phase accumulation drift
    try std.testing.expect(v > 0.3 and v < 0.9);
}

test "LFO-A15: LFO pool configure and retrigger" {
    var pool = LFOPool.init();
    // Configure slot 0 with all features
    pool.configure(0, 2.0, 0.8, .sine, .sync, .bipolar, 0.25, 0.0, 0.1, 48000.0);
    try std.testing.expect(pool.lfos[0].active);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), pool.lfos[0].rate, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), pool.lfos[0].depth, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), pool.lfos[0].phase_offset, 0.001);
    // Process some samples
    var buf: [BLOCK_SIZE]f32 = undefined;
    pool.lfos[0].process_block(&buf, 48000.0);
    // Retrigger should reset phase
    pool.lfos[0].phase = 0.5;
    pool.retrigger_all();
    // Sync mode → phase should be reset to phase_offset (0.25)
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), pool.lfos[0].phase, 0.01);
}

test "advance_silent leaves the LFO where process_n would" {
    inline for (.{ Waveform.sine, Waveform.sample_and_hold, Waveform.saw }) |wf| {
        var rendered = LFO{};
        var skipped = LFO{};
        for ([_]*LFO{ &rendered, &skipped }) |l| {
            l.waveform = wf;
            l.rate = 7.3;
            l.depth = 0.0;
            l.set_fade_in(0.01, 48_000.0);
        }
        try std.testing.expect(skipped.is_silent());
        var buf: [96]f32 = undefined;
        // 100 calls of 96 frames: 1.46 cycles of the LFO, across a wrap.
        for (0..100) |_| {
            rendered.process_n(&buf, 48_000.0);
            for (buf) |v| try std.testing.expectEqual(@as(f32, 0.0), v);
            skipped.advance_silent(buf.len, 48_000.0);
        }
        try std.testing.expectApproxEqAbs(rendered.phase, skipped.phase, 1e-9);
        try std.testing.expectEqual(rendered.sh_state, skipped.sh_state);
        try std.testing.expectEqual(rendered.fade_counter, skipped.fade_counter);
        // Depth turned up: both continue with the same values.
        rendered.depth = 1.0;
        skipped.depth = 1.0;
        try std.testing.expect(!skipped.is_silent());
        try std.testing.expectApproxEqAbs(rendered.process_sample(48_000.0), skipped.process_sample(48_000.0), 1e-6);
    }
}

test "LFO: unipolar runs from 0 to its depth, and is silent at depth 0 (#532)" {
    const sr: f32 = 48000.0;
    for ([_]f32{ 0.0, 0.5 }) |depth| {
        var lfo = LFO{ .rate = 3.0, .waveform = .sine, .active = true, .depth = depth, .polarity = .unipolar };
        var top: f32 = 0.0;
        for (0..48000) |_| {
            const v = lfo.process_sample(sr);
            try std.testing.expect(v >= 0.0 and v <= depth + 1e-6);
            top = @max(top, v);
        }
        try std.testing.expectApproxEqAbs(depth, top, 1e-3);
        try std.testing.expectEqual(depth == 0.0, lfo.is_silent());
    }
}
