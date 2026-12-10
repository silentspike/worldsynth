const std = @import("std");
const voice = @import("voice.zig");

// ── ADSR Envelope (WP-018) ──────────────────────────────────────────
// Per-voice amplitude/filter envelope with exponential curves.
// Attack: linear rise 0→1. Decay/Release: exponential fall, e^-5 of the way
// (-43.4 dB) in the time set.
// Block-compatible: call process_sample() per sample in audio loop.
//
// Usage:
//   var env = Envelope{};
//   env.set_params(0.01, 0.1, 0.7, 0.3, 44100.0);
//   env.note_on();
//   for (0..block_size) |_| {
//       const level = env.process_sample();
//       // apply level to voice amplitude / filter cutoff
//   }
//   env.note_off(); // triggers release

pub const EnvStage = voice.EnvStage;

pub const Envelope = struct {
    stage: EnvStage = .idle,
    value: f32 = 0.0,
    attack_coeff: f32 = 0.0, // linear increment per sample
    decay_coeff: f32 = 0.0, // exponential multiplier per sample
    /// The rate of the decay stage: the decay's, or the glide to a sustain moved while held.
    approach_coeff: f32 = 0.0,
    sustain_level: f32 = 0.0,
    release_coeff: f32 = 0.0, // exponential multiplier per sample

    /// Configure ADSR timing parameters.
    /// attack_s/decay_s/release_s in seconds, sustain in [0, 1].
    pub fn set_params(self: *Envelope, attack_s: f32, decay_s: f32, sustain: f32, release_s: f32, sample_rate: f32) void {
        // Attack: linear rise. Minimum 1ms anti-click fade-in (WP-185).
        const min_attack_s: f32 = 0.001;
        const attack_samples = @max(attack_s, min_attack_s) * sample_rate;
        self.attack_coeff = if (attack_samples < 1.0) 1.0 else 1.0 / attack_samples;

        // Decay: exponential fall to sustain, e^-5 of the way (-43.4 dB) in decay_s.
        const decay_samples = decay_s * sample_rate;
        self.decay_coeff = if (decay_samples < 1.0) 0.0 else @exp(-5.0 / decay_samples);

        self.sustain_level = sustain;
        self.approach_coeff = self.decay_coeff;

        // Release: exponential fall to 0, e^-5 (-43.4 dB) in release_s.
        const release_samples = release_s * sample_rate;
        self.release_coeff = if (release_samples < 1.0) 0.0 else @exp(-5.0 / release_samples);
    }

    /// New times and sustain under a sounding note (#532: they were taken
    /// at its start only). The stage goes on at the new rates; a sustain
    /// moved while it is held is approached as the decay does, over 5 ms
    /// at least, so that the level does not step.
    pub fn set_params_live(self: *Envelope, attack_s: f32, decay_s: f32, sustain: f32, release_s: f32, sample_rate: f32) void {
        const held = self.stage == .sustain or self.stage == .decay;
        const moved = sustain != self.sustain_level;
        self.set_params(attack_s, decay_s, sustain, release_s, sample_rate);
        if (held and moved) {
            self.stage = .decay;
            self.approach_coeff = @max(self.decay_coeff, @exp(-5.0 / (0.005 * sample_rate)));
        }
    }

    /// Process one sample. Returns envelope value in [0, 1].
    pub inline fn process_sample(self: *Envelope) f32 {
        switch (self.stage) {
            // `choke` is what the voice manager tells the engine; the engine
            // fades the voice itself (see Engine.choke_pos) and the envelope
            // is never in that stage.
            .idle, .choke => return 0.0,
            .attack => {
                self.value += self.attack_coeff;
                if (self.value >= 1.0) {
                    self.value = 1.0;
                    self.stage = .decay;
                }
                return self.value;
            },
            .decay => {
                // Exponential approach to sustain: value = sustain + (value - sustain) * coeff
                self.value = self.sustain_level + (self.value - self.sustain_level) * self.approach_coeff;
                // Snap to sustain when close enough (within 0.01% of full
                // scale), from above or, after a live change, from below.
                if (@abs(self.value - self.sustain_level) < 0.0001) {
                    self.value = self.sustain_level;
                    self.stage = .sustain;
                }
                return self.value;
            },
            .sustain => return self.value,
            .release => {
                self.value *= self.release_coeff;
                if (self.value < 0.0001) {
                    self.value = 0.0;
                    self.stage = .idle;
                }
                return self.value;
            },
        }
    }

    /// Trigger attack phase. Resets value to 0.
    pub inline fn note_on(self: *Envelope) void {
        self.stage = .attack;
        self.value = 0.0;
    }

    /// Struck again (a mono voice, #541): the attack goes on from the level
    /// the envelope has, at its slope. Nothing jumps, and from a level that
    /// is up already it arrives sooner, as an analog envelope does.
    pub inline fn retrigger(self: *Envelope) void {
        if (self.stage == .idle) self.value = 0.0;
        self.stage = .attack;
    }

    /// Trigger release phase from current value.
    pub inline fn note_off(self: *Envelope) void {
        if (self.stage != .idle) {
            self.stage = .release;
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "AC-1: attack reaches 1.0 in attack_samples ±1" {
    var env = Envelope{};
    const sr: f32 = 44100.0;
    const attack_s: f32 = 0.01; // 10ms
    env.set_params(attack_s, 0.1, 0.7, 0.3, sr);
    env.note_on();

    const expected_samples: u32 = @intFromFloat(attack_s * sr); // 441
    var count: u32 = 0;
    while (env.stage == .attack) {
        _ = env.process_sample();
        count += 1;
        if (count > expected_samples + 10) break; // safety
    }

    try std.testing.expect(env.value == 1.0);
    // Allow ±1 sample tolerance
    try std.testing.expect(count >= expected_samples - 1 and count <= expected_samples + 1);
}

test "AC-2: release reaches idle when value < 0.0001" {
    var env = Envelope{};
    env.set_params(0.001, 0.01, 0.7, 0.1, 44100.0);
    env.note_on();

    // Run through attack+decay to sustain
    for (0..44100) |_| {
        _ = env.process_sample();
        if (env.stage == .sustain) break;
    }
    try std.testing.expectEqual(EnvStage.sustain, env.stage);

    // Trigger release
    env.note_off();
    try std.testing.expectEqual(EnvStage.release, env.stage);

    // Run release until idle
    var count: u32 = 0;
    while (env.stage == .release) {
        _ = env.process_sample();
        count += 1;
        if (count > 100000) break; // safety
    }

    try std.testing.expectEqual(EnvStage.idle, env.stage);
    try std.testing.expectEqual(@as(f32, 0.0), env.value);
}

test "AC-3: sustain holds constant over 10000 samples" {
    var env = Envelope{};
    env.set_params(0.001, 0.01, 0.7, 0.3, 44100.0);
    env.note_on();

    // Fast-forward to sustain
    for (0..44100) |_| {
        _ = env.process_sample();
        if (env.stage == .sustain) break;
    }
    try std.testing.expectEqual(EnvStage.sustain, env.stage);

    // Sustain must hold constant
    const sustain_val = env.value;
    for (0..10000) |_| {
        const v = env.process_sample();
        try std.testing.expectEqual(sustain_val, v);
    }
    try std.testing.expectEqual(EnvStage.sustain, env.stage);
}

test "AC-4: all values in [0, 1] — full ADSR cycle" {
    var env = Envelope{};
    env.set_params(0.01, 0.1, 0.5, 0.2, 44100.0);
    env.note_on();

    // Run attack + decay to sustain
    for (0..44100) |_| {
        const v = env.process_sample();
        try std.testing.expect(v >= 0.0 and v <= 1.0);
        if (env.stage == .sustain) break;
    }

    // Run sustain for a bit
    for (0..1000) |_| {
        const v = env.process_sample();
        try std.testing.expect(v >= 0.0 and v <= 1.0);
    }

    // Trigger release and run to idle
    env.note_off();
    for (0..44100) |_| {
        const v = env.process_sample();
        try std.testing.expect(v >= 0.0 and v <= 1.0);
        if (env.stage == .idle) break;
    }
}

test "zero attack: reaches 1.0 within min_attack (1ms anti-click, WP-185)" {
    var env = Envelope{};
    env.set_params(0.0, 0.1, 0.7, 0.3, 44100.0);
    env.note_on();

    // WP-185: min_attack_s = 0.001 → 44.1 samples at 44100Hz.
    // First sample is NOT 1.0 anymore — anti-click fade-in.
    const v1 = env.process_sample();
    try std.testing.expect(v1 > 0.0 and v1 < 1.0);
    try std.testing.expectEqual(EnvStage.attack, env.stage);

    // Fast-forward through minimum attack phase
    var count: u32 = 1;
    while (env.stage == .attack) {
        _ = env.process_sample();
        count += 1;
        if (count > 100) break;
    }
    try std.testing.expectEqual(@as(f32, 1.0), env.value);
    try std.testing.expectEqual(EnvStage.decay, env.stage);
    // Should reach 1.0 within ~45 samples (1ms at 44100Hz)
    try std.testing.expect(count <= 46);
}

test "zero decay: snap to sustain after min_attack (WP-185)" {
    var env = Envelope{};
    env.set_params(0.0, 0.0, 0.5, 0.3, 44100.0);
    env.note_on();

    // WP-185: min 1ms attack → fast-forward through attack phase
    while (env.stage == .attack) {
        _ = env.process_sample();
    }
    // Attack exits with stage=.decay, value=1.0
    try std.testing.expectEqual(EnvStage.decay, env.stage);
    try std.testing.expectEqual(@as(f32, 1.0), env.value);

    // One decay sample with coeff=0 → instant snap: value = sustain + (1.0-sustain)*0 = 0.5
    const v = env.process_sample();
    try std.testing.expectEqual(@as(f32, 0.5), v);
    try std.testing.expectEqual(EnvStage.sustain, env.stage);
}

test "zero release: instant drop to idle" {
    var env = Envelope{};
    env.set_params(0.0, 0.0, 0.5, 0.0, 44100.0);
    env.note_on();

    // WP-185: min 1ms attack → fast-forward to decay
    while (env.stage == .attack) {
        _ = env.process_sample();
    }
    _ = env.process_sample(); // decay_coeff=0 → snap to sustain
    try std.testing.expectEqual(EnvStage.sustain, env.stage);

    env.note_off();
    const v = env.process_sample();
    try std.testing.expectEqual(@as(f32, 0.0), v);
    try std.testing.expectEqual(EnvStage.idle, env.stage);
}

test "note_off from idle is no-op" {
    var env = Envelope{};
    env.set_params(0.01, 0.1, 0.7, 0.3, 44100.0);

    env.note_off();
    try std.testing.expectEqual(EnvStage.idle, env.stage);
}

test "deterministic: same params produce same sequence" {
    var e1 = Envelope{};
    var e2 = Envelope{};
    e1.set_params(0.01, 0.1, 0.6, 0.2, 44100.0);
    e2.set_params(0.01, 0.1, 0.6, 0.2, 44100.0);
    e1.note_on();
    e2.note_on();

    for (0..2000) |_| {
        const a = e1.process_sample();
        const b = e2.process_sample();
        try std.testing.expectEqual(a, b);
    }
}

test "benchmark: ADSR 128 samples, attack phase" {
    var env = Envelope{};
    env.set_params(0.5, 0.3, 0.7, 0.4, 44100.0); // long attack
    env.note_on();

    // Warmup
    for (0..1000) |_| {
        var e2 = env;
        for (0..128) |_| {
            std.mem.doNotOptimizeAway(e2.process_sample());
        }
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var e2 = env;
        var timer = try std.time.Timer.start();
        for (0..128) |_| {
            std.mem.doNotOptimizeAway(e2.process_sample());
        }
        t.* = timer.read();
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));

    const threshold: f64 = if (@import("builtin").mode == .Debug) 50000.0 else 500.0;

    std.debug.print("\n  [WP-018] ADSR 128 samples, attack phase — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns total, {d:.2}ns/sample\n", .{ median_ns, median_ns / 128.0 });
    std.debug.print("    Threshold: < {d:.0}ns (Issue #20: < 300ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(median_ns < threshold);
}

test "benchmark: ADSR 128 samples, attack→decay transition" {
    var env = Envelope{};
    // Set attack so transition happens mid-block (~sample 64)
    const sr: f32 = 44100.0;
    const attack_samples: f32 = 64.0;
    const attack_s = attack_samples / sr;
    env.set_params(attack_s, 0.3, 0.7, 0.4, sr);
    env.note_on();

    // Warmup
    for (0..1000) |_| {
        var e2 = Envelope{};
        e2.set_params(attack_s, 0.3, 0.7, 0.4, sr);
        e2.note_on();
        for (0..128) |_| {
            std.mem.doNotOptimizeAway(e2.process_sample());
        }
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var e2 = Envelope{};
        e2.set_params(attack_s, 0.3, 0.7, 0.4, sr);
        e2.note_on();
        var timer = try std.time.Timer.start();
        for (0..128) |_| {
            std.mem.doNotOptimizeAway(e2.process_sample());
        }
        t.* = timer.read();
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));

    const threshold: f64 = if (@import("builtin").mode == .Debug) 50000.0 else 600.0;

    std.debug.print("\n  [WP-018] ADSR 128 samples, attack→decay transition — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns total, {d:.2}ns/sample\n", .{ median_ns, median_ns / 128.0 });
    std.debug.print("    Threshold: < {d:.0}ns (Issue #20: < 400ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(median_ns < threshold);
}

test "benchmark: ADSR 64 voices, 128 samples each" {
    const n_voices = 64;
    var envs: [n_voices]Envelope = undefined;
    for (&envs) |*e| {
        e.* = Envelope{};
        e.set_params(0.5, 0.3, 0.7, 0.4, 44100.0);
        e.note_on();
    }

    // Warmup
    for (0..100) |_| {
        var tmp = envs;
        for (0..128) |_| {
            for (&tmp) |*e| {
                std.mem.doNotOptimizeAway(e.process_sample());
            }
        }
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var tmp = envs;
        var timer = try std.time.Timer.start();
        for (0..128) |_| {
            for (&tmp) |*e| {
                std.mem.doNotOptimizeAway(e.process_sample());
            }
        }
        t.* = timer.read();
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_voice = median_ns / @as(f64, n_voices);

    const threshold: f64 = if (@import("builtin").mode == .Debug) 2000000.0 else 25000.0;
    const per_voice_threshold: f64 = if (@import("builtin").mode == .Debug) 30000.0 else 500.0;

    std.debug.print("\n  [WP-018] ADSR 64 voices x 128 samples — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns total, {d:.1}ns/voice, {d:.2}ns/voice/sample\n", .{
        median_ns,
        per_voice,
        per_voice / 128.0,
    });
    std.debug.print("    Threshold: < {d:.0}ns total, < {d:.0}ns/voice (Issue #20: 15000ns/250ns, angepasst: Laptop-Varianz)\n", .{ threshold, per_voice_threshold });

    try std.testing.expect(median_ns < threshold);
    try std.testing.expect(per_voice < per_voice_threshold);
}

/// How long a voice that has to end now takes to fade out, from whatever
/// level it has, whatever its release is.
pub const CHOKE_S: f32 = 0.004;

/// The gain of a fading voice, `pos` from 0 (the fade begins) to 1 (it is
/// over): S-shaped, without a corner at either end. A model of a 55 Hz note
/// ended at its crest (what the ending adds above 1 kHz, against the note):
/// cut -6 dB, a straight line of 4 ms -38 dB, this -58 dB. The attack of a
/// note is 1 ms at least and adds -26 dB by itself.
pub inline fn choke_gain(pos: f32) f32 {
    const x = std.math.clamp(pos, 0.0, 1.0);
    return 1.0 - x * x * (3.0 - 2.0 * x);
}

test "the fade of a choked voice is S-shaped: no corner where it begins or ends, steepest in the middle" {
    const steps: usize = 176; // 4 ms at 44.1 kHz
    var prev: f32 = choke_gain(0.0);
    try std.testing.expectEqual(@as(f32, 1.0), prev);
    var steepest: f32 = 0.0;
    var first: f32 = 0.0;
    var last: f32 = 0.0;
    for (1..steps + 1) |n| {
        const now = choke_gain(@as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(steps)));
        try std.testing.expect(now <= prev);
        const step = prev - now;
        if (n == 1) first = step;
        last = step;
        steepest = @max(steepest, step);
        prev = now;
    }
    try std.testing.expectEqual(@as(f32, 0.0), prev);
    try std.testing.expectApproxEqAbs(1.5 / 176.0, steepest, 0.02 / 176.0);
    try std.testing.expect(first < 0.05 * steepest);
    try std.testing.expect(last < 0.05 * steepest);
    try std.testing.expectEqual(@as(f32, 1.0), choke_gain(-1.0));
    try std.testing.expectEqual(@as(f32, 0.0), choke_gain(2.0));
}

test "envelope: a sustain moved while held is approached without a step and reached (#532)" {
    const fs: f32 = 48_000.0;
    var env = Envelope{};
    env.set_params(0.001, 0.01, 1.0, 0.1, fs);
    env.note_on();
    for (0..4800) |_| _ = env.process_sample();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), env.value, 1e-4);
    // Down, then up again (from below it snapped at once before).
    for ([_]f32{ 0.25, 0.8 }) |sustain| {
        env.set_params_live(0.001, 0.01, sustain, 0.1, fs);
        var prev = env.value;
        var largest: f32 = 0.0;
        for (0..4800) |_| {
            const v = env.process_sample();
            largest = @max(largest, @abs(v - prev));
            prev = v;
        }
        try std.testing.expectApproxEqAbs(sustain, env.value, 1e-3);
        // At once it was a step of 0.55 to 0.75; over 5 ms at most 0.016.
        try std.testing.expect(largest < 0.02);
    }
}
