const std = @import("std");

// ── Unison Engine (WP-181) ──────────────────────────────────────────
// Per-voice unison spreading with JP-8000 polynomial detune.
// Computes detune offsets, stereo pan, phase offsets, gain, and table
// spread for up to 16 unison sub-voices. Standalone module — no engine
// integration (that's WP-182).
//
// Usage:
//   var cfg = UnisonConfig.init();
//   cfg.count = 7;
//   cfg.detune = 0.5;          // semitones
//   cfg.curve = .exponential;  // JP-8000
//   cfg.stereo_spread = 1.0;
//   cfg.recalculate();
//   for (0..cfg.voice_count()) |i| {
//       const v = cfg.get_voice(i);
//       // v.detune_offset, v.pan, v.phase_offset, v.gain, v.table_offset
//   }

pub const MAX_UNISON: usize = 16;

pub const DetuneCurve = enum(u3) {
    linear = 0,
    exponential = 1, // JP-8000: sign(n) * |n|^1.5
    parabolic = 2, // Vital: n * |n| (= sign(n) * n^2)
    random = 3, // deterministic PRNG per voice
    harmonic = 4, // Serum 2: log2-based harmonic ratios
};

pub const UnisonVoice = struct {
    detune_offset: f32 = 0.0, // semitones from base pitch
    pan: f32 = 0.0, // stereo [-1, +1] (L to R)
    phase_offset: f32 = 0.0, // where FIX starts the voice after the center one, [0, 1) (start_phases)
    gain: f32 = 1.0, // per-voice (blend + compensation)
    table_offset: f32 = 0.0, // wavetable frame offset [0, 1)
};

pub const UnisonConfig = struct {
    // Parameters (set by user/engine)
    count: u5 = 1, // 1..16 unison voices
    detune: f32 = 0.0, // semitones [0, 4]
    curve: DetuneCurve = .exponential,
    stereo_spread: f32 = 1.0, // 0=mono, 1=full
    phase_spread: f32 = 0.0, // 0=same, 1=fully spread
    blend: f32 = 1.0, // 0=center only, 1=all equal
    table_spread: f32 = 0.0, // 0=same frame, 1=spread

    // Computed voice parameters
    voices: [MAX_UNISON]UnisonVoice = [_]UnisonVoice{.{}} ** MAX_UNISON,

    // Internal state
    rng_state: u32 = 0xDEADBEEF,

    pub fn init() UnisonConfig {
        return .{};
    }

    pub inline fn voice_count(self: *const UnisonConfig) usize {
        const c: usize = @intCast(self.count);
        return @min(MAX_UNISON, @max(1, c));
    }

    pub inline fn get_voice(self: *const UnisonConfig, idx: usize) UnisonVoice {
        return self.voices[idx];
    }

    pub fn recalculate(self: *UnisonConfig) void {
        const n = self.voice_count();
        if (n == 1) {
            self.voices[0] = .{ .detune_offset = 0, .pan = 0, .phase_offset = 0, .gain = 1.0, .table_offset = 0 };
            return;
        }

        const blend = std.math.clamp(self.blend, 0.0, 1.0);
        const n_minus_1: f32 = @floatFromInt(n - 1);
        const compensation = 1.0 / @sqrt(1.0 + n_minus_1 * blend * blend);

        for (0..n) |i| {
            // Detune
            if (i == 0) {
                self.voices[i].detune_offset = 0.0;
            } else {
                const signed_pos = compute_signed_position(i, n);
                self.voices[i].detune_offset = compute_detune(self.curve, self.detune, signed_pos, i, n);
            }

            // Pan
            self.voices[i].pan = compute_pan(i, n, self.stereo_spread, blend);

            // Phase spread
            self.voices[i].phase_offset = fixed_offset(i, n, self.phase_spread);

            // Gain (blend + compensation)
            const raw: f32 = if (i == 0) 1.0 else blend;
            self.voices[i].gain = raw * compensation;

            // Table spread
            self.voices[i].table_offset = if (i == 0) 0.0 else @as(f32, @floatFromInt(i)) / n_minus_1 * self.table_spread;
        }
    }
};

/// Where voice `i` of `n` starts with the phase mode FIX, after the center
/// voice: `i / n` of a cycle times `spread` (0: all in phase, 1: evenly
/// over a cycle).
pub fn fixed_offset(i: usize, n: usize, spread: f32) f32 {
    if (i == 0 or n <= 1) return 0.0;
    return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * spread;
}

/// The phases of the side voices of a unison at the start of a note, by
/// the oscillator's phase mode (#470; the center voice's phase is `center`).
/// FIX (0): the same at every note, voice i `fixed_offset` after the center.
/// RND (1): each at a random place within `spread` of a cycle after the
/// center (0: all in phase, 1: anywhere). FREE (2): where they were.
///
/// Every side voice started at a random phase at every note, whatever the
/// mode, and the spread was added to that: the knob moved nothing that could
/// be heard, and the width of a supersaw differed from note to note (#470).
pub fn start_phases(mode: u2, spread: f32, n: usize, center: f32, phases: *[MAX_UNISON]f32, rng: anytype) void {
    switch (mode) {
        2 => return,
        1 => for (phases[1..]) |*p| {
            p.* = wrap_phase(center + spread * rng.random_phase());
        },
        else => for (phases[1..], 1..) |*p, i| {
            p.* = wrap_phase(center + fixed_offset(i, n, spread));
        },
    }
    phases[0] = center;
}

inline fn wrap_phase(x: f32) f32 {
    const w = x - @floor(x);
    return if (w >= 1.0 or !(w >= 0.0)) 0.0 else w;
}

/// Combine unison detune with drift pitch offset.
/// drift_pitch_cents: from drift.zig get_offsets().pitch_offset (in cents)
/// Returns: total detune in semitones.
pub inline fn apply_drift(v: UnisonVoice, drift_pitch_cents: f32) f32 {
    return v.detune_offset + drift_pitch_cents / 100.0;
}

// ── Private Helpers ──────────────────────────────────────────────────

/// Compute signed position for voice i in N voices.
/// Voice 0 = center (0.0). Remaining voices alternate +/-.
/// Returns normalized value in [-1, +1].
fn compute_signed_position(i: usize, n: usize) f32 {
    if (i == 0) return 0.0;
    const half_n: f32 = @floatFromInt(n / 2);
    if (half_n == 0.0) return 0.0;
    // pair index: 1-based
    const pair: usize = (i + 1) / 2;
    const pair_f: f32 = @floatFromInt(pair);
    const side: f32 = if (i % 2 == 1) 1.0 else -1.0;
    return side * pair_f / half_n;
}

/// LCG PRNG: advance state, return float in [-1, +1].
/// Same algorithm as drift.zig for consistency.
fn lcg_next(rng: *u32) f32 {
    rng.* = rng.* *% 1664525 +% 1013904223;
    const bits = @as(u32, 0x3f800000) | (rng.* >> 9);
    return (@as(f32, @bitCast(bits)) - 1.5) * 2.0; // [-1, +1]
}

/// Compute detune offset in semitones for one voice.
fn compute_detune(curve: DetuneCurve, detune: f32, signed_pos: f32, voice_idx: usize, n: usize) f32 {
    if (detune == 0.0) return 0.0;

    return switch (curve) {
        .linear => detune * signed_pos,

        .exponential => blk: {
            // JP-8000: sign(n) * |n|^1.5
            const abs_pos = @abs(signed_pos);
            const sign: f32 = if (signed_pos >= 0.0) 1.0 else -1.0;
            break :blk detune * sign * std.math.pow(f32, abs_pos, 1.5);
        },

        .parabolic => detune * signed_pos * @abs(signed_pos),

        .random => blk: {
            // Deterministic per-voice seed, then LCG
            var voice_rng: u32 = @truncate((@as(u64, voice_idx) +% 1) *% 2654435761);
            const val = lcg_next(&voice_rng);
            break :blk detune * val;
        },

        .harmonic => blk: {
            // Serum 2: harmonic series ratios scaled to detune range
            const pair: usize = (voice_idx + 1) / 2;
            const max_pairs: usize = (n - 1 + 1) / 2;
            const side: f32 = if (voice_idx % 2 == 1) 1.0 else -1.0;

            // Harmonic ratio: log2(pair + 1) normalized by log2(max_pairs + 1)
            const pair_f: f32 = @floatFromInt(pair + 1);
            const max_f: f32 = @floatFromInt(max_pairs + 1);
            const ratio = @log2(pair_f) / @log2(max_f);
            break :blk detune * side * ratio;
        },
    };
}

/// Stereo position of voice i in N voices, by its place in the detune:
/// the two voices of a pair on opposite sides, as wide as the pair is
/// detuned (sqrt pushes towards the edges), the side of the upper voice
/// alternating from pair to pair, so each side has voices above and below
/// the pitch. Voice 0 (undetuned, the loudest) sits in the middle.
///
/// An even N leaves its last voice without a partner: it pairs with voice 0,
/// on the other side, and voice 0 goes out by blend^2 of the width only.
/// Their powers then balance at any blend (1 * blend^2 w against blend^2 * w):
/// at blend 1 two voices sit at the edges, at blend 0, where voice 0 sounds
/// alone, it stays in the middle.
///
/// It went by index from left to right: voice 0 sat at the far left, 2.7 dB
/// more power on the left at 7 voices and blend 0.5, everything there at
/// blend 0 (#538, B5).
fn compute_pan(i: usize, n: usize, stereo_spread: f32, blend: f32) f32 {
    if (n <= 1) return 0.0;
    const unpaired = n % 2 == 0;
    const last = n - 1;
    if (i == 0) {
        if (!unpaired) return 0.0;
        return -side_of(last) * @sqrt(@abs(compute_signed_position(last, n))) * blend * blend * stereo_spread;
    }
    return side_of(i) * @sqrt(@abs(compute_signed_position(i, n))) * stereo_spread;
}

/// The side of a detuned voice: the upper voice of pair 1 right, of pair 2
/// left, and so on; the lower voice of a pair opposite its upper one.
fn side_of(i: usize) f32 {
    const pair: usize = (i + 1) / 2;
    const upper = i % 2 == 1;
    const upper_right = pair % 2 == 1;
    return if (upper == upper_right) 1.0 else -1.0;
}

// ── Tests ─────────────────────────────────────────────────────────────

test "1: single voice is identity" {
    var cfg = UnisonConfig.init();
    cfg.count = 1;
    cfg.recalculate();
    const v = cfg.get_voice(0);
    try std.testing.expectEqual(@as(f32, 0.0), v.detune_offset);
    try std.testing.expectEqual(@as(f32, 0.0), v.pan);
    try std.testing.expectEqual(@as(f32, 0.0), v.phase_offset);
    try std.testing.expectEqual(@as(f32, 1.0), v.gain);
    try std.testing.expectEqual(@as(f32, 0.0), v.table_offset);
}

test "2: linear detune symmetry" {
    var cfg = UnisonConfig.init();
    cfg.count = 7;
    cfg.detune = 1.0;
    cfg.curve = .linear;
    cfg.blend = 1.0;
    cfg.recalculate();
    // Voice 0 = center
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.get_voice(0).detune_offset, 1e-6);
    // Voice pairs should be symmetric
    try std.testing.expectApproxEqAbs(cfg.get_voice(1).detune_offset, -cfg.get_voice(2).detune_offset, 1e-6);
    try std.testing.expectApproxEqAbs(cfg.get_voice(3).detune_offset, -cfg.get_voice(4).detune_offset, 1e-6);
    try std.testing.expectApproxEqAbs(cfg.get_voice(5).detune_offset, -cfg.get_voice(6).detune_offset, 1e-6);
}

test "3: JP-8000 exponential detune" {
    var cfg = UnisonConfig.init();
    cfg.count = 7;
    cfg.detune = 1.0;
    cfg.curve = .exponential;
    cfg.recalculate();
    // Voice 1: pair=1, half_n=3, signed_pos = +1/3 = 0.333
    // JP-8000: 1.0 * 1.0 * (0.333)^1.5
    const expected = std.math.pow(f32, 1.0 / 3.0, 1.5);
    try std.testing.expectApproxEqAbs(expected, cfg.get_voice(1).detune_offset, 1e-4);
    // Voice 2: symmetric negative
    try std.testing.expectApproxEqAbs(-expected, cfg.get_voice(2).detune_offset, 1e-4);
}

test "4: parabolic detune" {
    var cfg = UnisonConfig.init();
    cfg.count = 7;
    cfg.detune = 1.0;
    cfg.curve = .parabolic;
    cfg.recalculate();
    // Voice 1: signed_pos = +1/3, parabolic = (1/3) * |1/3| = 1/9
    const expected: f32 = (1.0 / 3.0) * (1.0 / 3.0);
    try std.testing.expectApproxEqAbs(expected, cfg.get_voice(1).detune_offset, 1e-4);
}

test "5: random detune deterministic" {
    var cfg1 = UnisonConfig.init();
    cfg1.count = 8;
    cfg1.detune = 2.0;
    cfg1.curve = .random;
    cfg1.recalculate();

    var cfg2 = UnisonConfig.init();
    cfg2.count = 8;
    cfg2.detune = 2.0;
    cfg2.curve = .random;
    cfg2.recalculate();

    for (0..8) |i| {
        try std.testing.expectEqual(cfg1.get_voice(i).detune_offset, cfg2.get_voice(i).detune_offset);
    }
}

test "6: random center voice always zero" {
    var cfg = UnisonConfig.init();
    cfg.count = 8;
    cfg.detune = 3.0;
    cfg.curve = .random;
    cfg.recalculate();
    try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(0).detune_offset);
}

test "7: harmonic detune ratios" {
    var cfg = UnisonConfig.init();
    cfg.count = 5;
    cfg.detune = 1.0;
    cfg.curve = .harmonic;
    cfg.recalculate();
    // Voice 0 = 0
    try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(0).detune_offset);
    // Voice 1 (+side, pair=1): log2(2)/log2(3) * 1.0
    const expected_1 = @log2(@as(f32, 2.0)) / @log2(@as(f32, 3.0));
    try std.testing.expectApproxEqAbs(expected_1, cfg.get_voice(1).detune_offset, 1e-4);
    // Voice 2 (-side, pair=1): -log2(2)/log2(3)
    try std.testing.expectApproxEqAbs(-expected_1, cfg.get_voice(2).detune_offset, 1e-4);
    // Voice 3 (+side, pair=2): log2(3)/log2(3) = 1.0
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.get_voice(3).detune_offset, 1e-4);
}

test "unison: two voices at full blend sit at both edges (#538, B5)" {
    // Both in the middle had no width at all (osc_uni_2_default).
    var cfg = UnisonConfig.init();
    cfg.count = 2;
    cfg.blend = 1.0;
    cfg.stereo_spread = 1.0;
    cfg.recalculate();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @abs(cfg.get_voice(0).pan - cfg.get_voice(1).pan) / 2.0, 1e-6);
    try std.testing.expect(cfg.get_voice(0).pan * cfg.get_voice(1).pan < 0.0);
}

test "8: stereo spread distributed" {
    var cfg = UnisonConfig.init();
    cfg.count = 5;
    cfg.stereo_spread = 1.0;
    cfg.recalculate();
    // The undetuned voice in the middle; each pair on both sides.
    try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(0).pan);
    try std.testing.expectApproxEqAbs(cfg.get_voice(1).pan, -cfg.get_voice(2).pan, 1e-6);
    try std.testing.expectApproxEqAbs(cfg.get_voice(3).pan, -cfg.get_voice(4).pan, 1e-6);
    // The wider detuned pair sits wider, at the edges.
    try std.testing.expect(@abs(cfg.get_voice(3).pan) > @abs(cfg.get_voice(1).pan));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @abs(cfg.get_voice(3).pan), 1e-6);
}

test "unison: the power sits in the middle and each side has voices above and below (#538, B5)" {
    // The voices went from left to right by index: the undetuned one, the
    // loudest, at the far left (7 voices, blend 0.5: 2.7 dB more on the left).
    for (2..MAX_UNISON + 1) |n| {
        for ([_]f32{ 0.0, 0.5, 1.0 }) |blend| {
            var cfg = UnisonConfig.init();
            cfg.count = @intCast(n);
            cfg.blend = blend;
            cfg.stereo_spread = 1.0;
            cfg.detune = 0.5;
            cfg.recalculate();
            var balance: f32 = 0.0;
            var above_left = false;
            var above_right = false;
            var below_left = false;
            var below_right = false;
            for (0..n) |i| {
                const v = cfg.get_voice(i);
                balance += v.gain * v.gain * v.pan;
                if (v.detune_offset > 0 and v.pan < 0) above_left = true;
                if (v.detune_offset > 0 and v.pan > 0) above_right = true;
                if (v.detune_offset < 0 and v.pan < 0) below_left = true;
                if (v.detune_offset < 0 and v.pan > 0) below_right = true;
            }
            try std.testing.expectApproxEqAbs(@as(f32, 0.0), balance, 1e-5);
            // Voice 0 in the middle; with an even N out by blend^2 only.
            if (n % 2 == 1 or blend == 0.0) try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(0).pan);
            if (n >= 5) try std.testing.expect(above_left and above_right and below_left and below_right);
        }
    }
}

test "9: stereo spread zero is mono" {
    var cfg = UnisonConfig.init();
    cfg.count = 8;
    cfg.stereo_spread = 0.0;
    cfg.recalculate();
    for (0..8) |i| {
        try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(i).pan);
    }
}

test "10: phase spread fully distributed" {
    var cfg = UnisonConfig.init();
    cfg.count = 4;
    cfg.phase_spread = 1.0;
    cfg.recalculate();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.get_voice(0).phase_offset, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), cfg.get_voice(1).phase_offset, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cfg.get_voice(2).phase_offset, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), cfg.get_voice(3).phase_offset, 1e-6);
}

test "11: phase spread zero all same" {
    var cfg = UnisonConfig.init();
    cfg.count = 8;
    cfg.phase_spread = 0.0;
    cfg.recalculate();
    for (0..8) |i| {
        try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(i).phase_offset);
    }
}

test "12: blend 0 silences side voices" {
    var cfg = UnisonConfig.init();
    cfg.count = 4;
    cfg.blend = 0.0;
    cfg.recalculate();
    // Center: gain = 1.0 * compensation(1.0) = 1.0
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.get_voice(0).gain, 1e-6);
    // Sides: gain = 0.0
    for (1..4) |i| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.get_voice(i).gain, 1e-6);
    }
}

test "13: blend 1 equal gain" {
    var cfg = UnisonConfig.init();
    cfg.count = 4;
    cfg.blend = 1.0;
    cfg.recalculate();
    // All voices: 1/sqrt(4) = 0.5
    const expected: f32 = 1.0 / @sqrt(@as(f32, 4.0));
    for (0..4) |i| {
        try std.testing.expectApproxEqAbs(expected, cfg.get_voice(i).gain, 1e-4);
    }
}

test "14: gain compensation preserves energy" {
    var cfg = UnisonConfig.init();
    cfg.count = 16;
    cfg.blend = 1.0;
    cfg.recalculate();
    // Sum of gain^2 should approximate 1.0 (energy preserving)
    var energy: f32 = 0.0;
    for (0..16) |i| {
        const g = cfg.get_voice(i).gain;
        energy += g * g;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), energy, 1e-4);
}

test "15: table spread linear distribution" {
    var cfg = UnisonConfig.init();
    cfg.count = 4;
    cfg.table_spread = 1.0;
    cfg.recalculate();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.get_voice(0).table_offset, 1e-6);
    // Voice 1: 1/3, Voice 2: 2/3, Voice 3: 3/3
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), cfg.get_voice(1).table_offset, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), cfg.get_voice(2).table_offset, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.get_voice(3).table_offset, 1e-4);
}

test "16: apply_drift combines detune and drift" {
    const v = UnisonVoice{ .detune_offset = 0.5, .pan = 0.0, .phase_offset = 0.0, .gain = 1.0, .table_offset = 0.0 };
    // drift = 25 cents = 0.25 semitones
    const result = apply_drift(v, 25.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), result, 1e-6);
}

test "17: max 16 voices no out-of-bounds" {
    var cfg = UnisonConfig.init();
    cfg.count = 16;
    cfg.detune = 2.0;
    cfg.stereo_spread = 1.0;
    cfg.phase_spread = 1.0;
    cfg.blend = 1.0;
    cfg.table_spread = 1.0;
    cfg.recalculate();
    for (0..16) |i| {
        const v = cfg.get_voice(i);
        try std.testing.expect(v.detune_offset >= -4.0 and v.detune_offset <= 4.0);
        try std.testing.expect(v.pan >= -1.0 and v.pan <= 1.0);
        try std.testing.expect(v.phase_offset >= 0.0 and v.phase_offset <= 1.0);
        try std.testing.expect(v.gain >= 0.0 and v.gain <= 1.0);
        try std.testing.expect(v.table_offset >= 0.0 and v.table_offset <= 1.0);
    }
}

test "18: detune 0 all same pitch" {
    var cfg = UnisonConfig.init();
    cfg.count = 8;
    cfg.detune = 0.0;
    cfg.curve = .exponential;
    cfg.recalculate();
    for (0..8) |i| {
        try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(i).detune_offset);
    }
}

test "start phases: FIX the same at every note, i/n of the knob after the center; RND within the knob; FREE as they were (#470)" {
    const Rng = struct {
        x: u32 = 0x2468ACE1,
        pub fn random_phase(self: *@This()) f32 {
            self.x ^= self.x << 13;
            self.x ^= self.x >> 17;
            self.x ^= self.x << 5;
            return @as(f32, @floatFromInt(self.x >> 8)) / @as(f32, 1 << 24);
        }
    };
    var rng = Rng{};
    var a: [MAX_UNISON]f32 = .{0.9} ** MAX_UNISON;
    var b: [MAX_UNISON]f32 = .{0.1} ** MAX_UNISON;
    // FIX: two notes alike, voice i at center + i/n * spread.
    start_phases(0, 0.5, 8, 0.3, &a, &rng);
    start_phases(0, 0.5, 8, 0.3, &b, &rng);
    try std.testing.expectEqualSlices(f32, &a, &b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), a[0], 1e-7);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3 + 0.5 * 4.0 / 8.0), a[4], 1e-6);
    // Past the end of the cycle it wraps: 0.9 + 0.5 * 7 / 8 = 1.3375.
    start_phases(0, 0.5, 8, 0.9, &a, &rng);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3375), a[7], 1e-6);
    // FIX at 0: all in phase; at 1 evenly over a cycle.
    start_phases(0, 0.0, 8, 0.3, &a, &rng);
    for (a) |p| try std.testing.expectApproxEqAbs(@as(f32, 0.3), p, 1e-7);
    start_phases(0, 1.0, 4, 0.0, &a, &rng);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), a[1], 1e-7);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), a[3], 1e-7);
    // RND: within spread of a cycle after the center, and not all alike.
    for ([_]f32{ 0.0, 0.2, 1.0 }) |spread| {
        start_phases(1, spread, 16, 0.6, &a, &rng);
        var lo: f32 = 1.0;
        var hi: f32 = 0.0;
        for (a[1..]) |p| {
            const after = @mod(p - 0.6 + 1.0, 1.0);
            try std.testing.expect(after <= spread + 1e-6 or spread >= 1.0);
            lo = @min(lo, after);
            hi = @max(hi, after);
        }
        if (spread > 0.0) try std.testing.expect(hi - lo > spread * 0.3);
        if (spread == 0.0) try std.testing.expect(hi < 1e-6);
    }
    // FREE: nothing moves.
    @memcpy(&b, &a);
    start_phases(2, 0.5, 8, 0.0, &a, &rng);
    try std.testing.expectEqualSlices(f32, &b, &a);
}
