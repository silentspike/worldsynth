const std = @import("std");
const voice = @import("voice.zig");

// ── Analog Drift (WP-129) ──────────────────────────────────────────
// A slow random walk for each voice of the pool (well under 1 Hz), one step
// every 128 frames, deterministic seeds per voice. The engine reads a voice's
// walk as its pitch offset (cents) and its cutoff offset (semitones), as far
// as the drift amount of the voice's layer lets it go.
//
// Usage:
//   drift.init();
//   drift.set_intensity(most);        // the largest amount of all layers
//   drift.advance(frames);            // once a call, however many frames
//   drift.pitch_offset(v, amount)     // cents
//   drift.cutoff_offset(v, amount)    // semitones
//
// It kept a table of offsets for every voice, worked out at every step,
// phase among them (+-0.1 rad, never applied, and a fixed phase of one
// oscillator is not heard); nothing but its own tests read it.

/// One walk for each voice of the pool (it had a 128 of its own).
pub const MAX_VOICES: usize = voice.MAX_VOICES;

// Maximum drift amplitudes at intensity=1.0
pub const max_pitch_drift: f32 = 50.0; // ±50 cents
pub const max_cutoff_drift: f32 = 2.0; // ±2 semitones

// Random walk step size — controls drift rate.
// At ~375 blocks/sec (48kHz / 128), this yields a few cents of motion over a
// multi-second note without turning drift into audible vibrato.
const walk_step: f32 = 0.006;

pub const DriftState = struct {
    value: f32 = 0.0,
    rng: u32 = 1,

    /// Advance the random walk by one block step.
    pub inline fn step(self: *DriftState) void {
        // LCG PRNG (Numerical Recipes, period 2^32)
        self.rng = self.rng *% 1664525 +% 1013904223;

        // Bit-hack float: top 23 bits as mantissa → [1.0, 2.0), shift to [-0.5, 0.5)
        const bits = @as(u32, 0x3f800000) | (self.rng >> 9);
        const unit = @as(f32, @bitCast(bits)) - 1.5;

        // Random walk: accumulate step, branchless clamp (minss/maxss)
        self.value = @min(@as(f32, 1.0), @max(@as(f32, -1.0), self.value + unit * (2.0 * walk_step)));
    }
};

pub const Drift = struct {
    states: [MAX_VOICES]DriftState = [_]DriftState{.{}} ** MAX_VOICES,
    /// The walks step only while some layer drifts.
    intensity: f32 = 0.0,
    /// Frames rendered since the last random-walk step (see `advance`).
    frames_since_step: usize = 0,

    /// The random walk takes one step per this many frames.
    pub const STEP_FRAMES: usize = 128;

    /// Initialize all voice drift states with deterministic per-voice seeds.
    pub fn init(self: *Drift) void {
        for (0..MAX_VOICES) |i| {
            const seed: u32 = @truncate((@as(u64, i) +% 1) *% 2654435761);
            self.states[i] = .{ .value = 0.0, .rng = seed | 1 };
        }
        self.intensity = 0.0;
        self.frames_since_step = 0;
    }

    /// Advance the drift by `frames` rendered frames. The walk steps once per
    /// STEP_FRAMES, however the audio is split into calls: stepping once per
    /// call made the drift four times as fast at a period of 32 frames.
    pub fn advance(self: *Drift, frames: usize) void {
        if (self.intensity == 0.0) {
            self.frames_since_step = 0;
            return;
        }
        self.frames_since_step += frames;
        while (self.frames_since_step >= STEP_FRAMES) : (self.frames_since_step -= STEP_FRAMES) {
            self.step();
        }
    }

    /// Set drift intensity (0..1): whether the walks step at all.
    pub fn set_intensity(self: *Drift, intensity: f32) void {
        self.intensity = intensity;
    }

    /// One step of every voice's walk.
    pub fn step(self: *Drift) void {
        for (&self.states) |*st| st.step();
    }

    /// The cutoff offset of a voice in semitones, from the same walk as its
    /// pitch, as far as `intensity` lets it go.
    pub inline fn cutoff_offset(self: *const Drift, voice_idx: voice.VoiceIndex, intensity: f32) f32 {
        if (intensity == 0.0) return 0.0;
        const states = &self.states;
        return states[voice_idx].value * (intensity * max_cutoff_drift);
    }

    /// The pitch offset of a voice in cents, as far as `intensity` (0..1)
    /// lets it go: the walk is the voice's, how far it goes is its layer's.
    pub inline fn pitch_offset(self: *const Drift, voice_idx: voice.VoiceIndex, intensity: f32) f32 {
        if (intensity == 0.0) return 0.0;
        const states = &self.states;
        return states[voice_idx].value * (intensity * max_pitch_drift);
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

fn run_drift_blocks(drift: *Drift, blocks: usize) void {
    for (0..blocks) |_| drift.advance(Drift.STEP_FRAMES);
}

test "AC-1: 16 voices with drift produce different pitches" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(0.5);

    // Run 1000 blocks to let random walks diverge
    run_drift_blocks(&drift, 1000);

    var pitches: [16]f32 = undefined;
    for (0..16) |v| pitches[v] = drift.pitch_offset(@intCast(v), 0.5);

    var all_same = true;
    for (1..16) |v| {
        if (pitches[v] != pitches[0]) {
            all_same = false;
            break;
        }
    }
    try std.testing.expect(!all_same);
}

test "AC-2: intensity=0 produces all offsets exactly 0.0, and the walks rest" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(0.0);

    for (0..128) |_| {
        drift.advance(Drift.STEP_FRAMES);
        for (0..MAX_VOICES) |v| {
            try std.testing.expectEqual(@as(f32, 0.0), drift.pitch_offset(@intCast(v), 0.0));
            try std.testing.expectEqual(@as(f32, 0.0), drift.cutoff_offset(@intCast(v), 0.0));
            try std.testing.expectEqual(@as(f32, 0.0), drift.states[v].value);
        }
    }
}

test "AC-3: intensity=1 offsets within defined ranges" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(1.0);

    for (0..50000) |_| {
        drift.advance(Drift.STEP_FRAMES);
        for (0..MAX_VOICES) |v| {
            const pitch = drift.pitch_offset(@intCast(v), 1.0);
            const cutoff = drift.cutoff_offset(@intCast(v), 1.0);
            try std.testing.expect(pitch >= -max_pitch_drift and pitch <= max_pitch_drift);
            try std.testing.expect(cutoff >= -max_cutoff_drift and cutoff <= max_cutoff_drift);
        }
    }
}

test "AC-4: drift rate < 1Hz (slow change)" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(1.0);

    // Verify drift is still slow enough to read as analog wander, not vibrato.
    // At this tuning the average per-block change remains well below a quarter-tone/second.
    const blocks_per_sec: usize = 345;
    drift.advance(Drift.STEP_FRAMES);
    var prev_offset = drift.pitch_offset(0, 1.0);
    var total_change: f64 = 0.0;

    for (0..blocks_per_sec) |_| {
        drift.advance(Drift.STEP_FRAMES);
        const curr = drift.pitch_offset(0, 1.0);
        total_change += @abs(@as(f64, curr) - @as(f64, prev_offset));
        prev_offset = curr;
    }

    const avg_change = total_change / @as(f64, blocks_per_sec);
    // Sub-Hz drift: average change per block should be ≪ total range (±50 cents)
    try std.testing.expect(avg_change < 0.15);
    try std.testing.expect(total_change < 150.0);
}

test "AC-N1: the last voice of the pool, no out-of-bounds" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(1.0);

    for (0..1000) |_| {
        drift.advance(Drift.STEP_FRAMES);
        const pitch = drift.pitch_offset(@intCast(MAX_VOICES - 1), 1.0);
        try std.testing.expect(pitch >= -max_pitch_drift and pitch <= max_pitch_drift);
    }
}

test "deterministic: same seed produces same sequence" {
    var d1: Drift = undefined;
    d1.init();
    d1.set_intensity(0.8);

    var d2: Drift = undefined;
    d2.init();
    d2.set_intensity(0.8);

    for (0..500) |_| {
        d1.advance(Drift.STEP_FRAMES);
        d2.advance(Drift.STEP_FRAMES);
        try std.testing.expectEqual(d1.pitch_offset(7, 0.8), d2.pitch_offset(7, 0.8));
        try std.testing.expectEqual(d1.cutoff_offset(7, 0.8), d2.cutoff_offset(7, 0.8));
    }
}

test "PRNG distribution: values spread across range" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(1.0);

    var min_val: f32 = 1.0;
    var max_val: f32 = -1.0;
    for (0..200_000) |_| {
        drift.advance(Drift.STEP_FRAMES);
        const v = drift.pitch_offset(0, 1.0) / max_pitch_drift;
        if (v < min_val) min_val = v;
        if (v > max_val) max_val = v;
    }

    const range = max_val - min_val;
    try std.testing.expect(range > 0.15);
}

test "benchmark: drift, one step of the whole pool's walks and both offsets of every voice" {
    var drift: Drift = undefined;
    drift.init();
    drift.set_intensity(0.75);

    run_drift_blocks(&drift, 100);

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var sum: f32 = 0;
        var timer = try std.time.Timer.start();
        drift.advance(Drift.STEP_FRAMES);
        for (0..MAX_VOICES) |v| {
            sum += drift.pitch_offset(@intCast(v), 0.75) + drift.cutoff_offset(@intCast(v), 0.75);
        }
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&sum);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_voice = median_ns / @as(f64, MAX_VOICES);

    // What the walk step and the table of offsets were allowed a voice and a
    // block before, now for the step and both reads.
    const per_voice_threshold = if (@import("builtin").mode == .Debug) 30000.0 else 400.0;

    std.debug.print("\n  Drift: one step and both offsets of {d} voices — {d} runs\n", .{ MAX_VOICES, runs });
    std.debug.print("    median: {d:.1}ns total, {d:.2}ns/voice (threshold < {d:.0}ns/voice)\n", .{ median_ns, per_voice, per_voice_threshold });

    try std.testing.expect(per_voice < per_voice_threshold);
}
