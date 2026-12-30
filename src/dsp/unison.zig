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
    phase_offset: f32 = 0.0, // cycles FIX starts the voice after the center one (start_phases)
    gain: f32 = 1.0, // per-voice (blend + compensation)
    table_offset: f32 = 0.0, // wavetable frame offset [0, 1)
};

pub const UnisonConfig = struct {
    // Parameters (set by user/engine)
    count: u5 = 1, // 1..16 unison voices
    detune: f32 = 0.0, // semitones [0, 4]
    curve: DetuneCurve = .exponential,
    stereo_spread: f32 = 1.0, // 0=mono, 1=full
    phase_spread: f32 = 0.0, // 0=same, 0.5=the voices over a whole cycle (fixed_offset)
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
            self.voices[i].phase_offset = wrap_phase(fixed_offset(i, n, self.phase_spread));

            // Gain (blend + compensation)
            const raw: f32 = if (i == 0) 1.0 else blend;
            self.voices[i].gain = raw * compensation;

            // Table spread
            self.voices[i].table_offset = if (i == 0) 0.0 else @as(f32, @floatFromInt(i)) / n_minus_1 * self.table_spread;
        }
    }
};

/// Where the voices of a unison start in FIX, for each number of them: voice
/// i stands `4 * place / cycle` of a cycle after the center, times the knob.
///
/// They stood at i / n of a cycle. Voices at even distances cancel: at half
/// the knob sixteen of them had no even partial below the 32nd, and a sound
/// of even partials alone, a saw folded at 0.8, was 73 dB and more down.
///
/// With the knob at a quarter, half, three quarters and its end, partial k
/// hears the voices at k, 2k, 3k and 4k times `place / cycle`: there are only
/// as many sums as `cycle`, whatever the partial, and none of them is small.
/// The places are cyclic difference sets, in which every distance from 1 to
/// `cycle - 1` occurs equally often, m times: the square of the sum of n
/// voices is n - m at every partial but the multiples of `cycle`, so in the
/// middle no partial is weaker than another. (16 voices: n - m is half of n,
/// the set of 15 voices turned inside out.)
///
/// Where `k * place / cycle` is a whole number for every voice they are all
/// in phase: louder, as they are at every partial with the knob at 0.
///
/// A multiple and a shift of a set is as good a set, and which voice stands
/// at which place is free: those were searched whose partials are strongest
/// on the left and on the right, half and fully spread, and whose first four
/// partials hold between the quarters of the knob. Of a set and its mirror
/// image (the places below 0), alike without detune, the one was taken with which a detuned note
/// starts louder: its voices run together first, and apart after.
const StartPlaces = struct { cycle: u16, places: []const i16 };
const START_PLACES = [MAX_UNISON + 1]StartPlaces{
    .{ .cycle = 1, .places = &.{0} }, // none
    .{ .cycle = 1, .places = &.{0} }, // the center alone
    .{ .cycle = 3, .places = &.{ 0, 1 } }, // two: see fixed_offset
    .{ .cycle = 7, .places = &.{ 0, -2, -3 } },
    .{ .cycle = 7, .places = &.{ 0, -4, -1, -2 } },
    .{ .cycle = 21, .places = &.{ 0, 12, 18, 10, 17 } },
    .{ .cycle = 31, .places = &.{ 0, 6, 16, 5, 24, 2 } },
    .{ .cycle = 15, .places = &.{ 0, 1, 4, 3, 5, 12, 10 } },
    .{ .cycle = 57, .places = &.{ 0, 34, 25, 14, 33, 12, 30, 40 } },
    .{ .cycle = 73, .places = &.{ 0, -40, -27, -52, -38, -37, -18, -44, -68 } },
    .{ .cycle = 91, .places = &.{ 0, 84, 28, 72, 8, 34, 33, 24, 70, 11 } },
    .{ .cycle = 23, .places = &.{ 0, 19, 3, 22, 8, 11, 6, 17, 10, 4, 9 } },
    .{ .cycle = 133, .places = &.{ 0, 58, 110, 3, 80, 37, 12, 19, 48, 17, 86, 4 } },
    .{ .cycle = 40, .places = &.{ 0, -38, -17, -16, -9, -33, -13, -12, -15, -4, -31, -23, -3 } },
    .{ .cycle = 183, .places = &.{ 0, 107, 18, 20, 59, 132, 167, 26, 64, 50, 49, 104, 111, 37 } },
    .{ .cycle = 31, .places = &.{ 0, -13, -9, -19, -8, -15, -24, -17, -18, -3, -1, -6, -27, -4, -7 } },
    .{ .cycle = 31, .places = &.{ 0, -21, -23, -7, -28, -16, -6, -17, -20, -24, -5, -15, -9, -11, -18, -25 } },
};
/// How far under the power of the voices together, which is the level of one
/// voice, a partial of a unison without detune may lie at the quarters of the
/// knob: in the middle half the power, as two voices a quarter of a cycle
/// apart; on the left and on the right what one partial in eight falls below
/// where the phases are drawn at random.
pub const START_FLOOR_DB: f32 = -3.02;
pub const START_SIDE_FLOOR_DB: f32 = -9.0;
/// Four and five voices: fully spread, two of them make up nearly all of a
/// side. No places of four up to a cycle of 97 hold 9 dB there with half the
/// power in the middle (all of them were tried).
const START_SIDE_FLOOR_FEW_DB: f32 = -12.0;
/// Between the quarters a partial passes through places of its own. The
/// fundamental, which is all a sine has, keeps a quarter of its amplitude in
/// the middle wherever the knob stands.
const START_SINE_FLOOR_DB: f32 = -12.0;

/// Where voice `i` of `n` starts with the phase mode FIX, after the center
/// voice, in cycles; `spread` 0: all in phase. In f64: the offset is several
/// cycles long, and partial 2400 hears an error of its last place 2400 times.
///
/// Two voices cancel a partial wherever they stand half a cycle of it apart.
/// They go to a third of a cycle at half the knob, where no partial cancels,
/// and stay there: half a cycle apart a sine was silent. The second voice
/// stands behind: it is the one tuned up, and comes up to the first.
pub fn fixed_offset(i: usize, n: usize, spread: f32) f64 {
    if (i == 0 or n <= 1) return 0.0;
    if (n == 2) return @as(f64, @min(spread, 0.5)) * -(2.0 / 3.0);
    const start = &START_PLACES[n];
    return 4.0 * @as(f64, @floatFromInt(start.places[i])) / @as(f64, @floatFromInt(start.cycle)) * spread;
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
            // A voice past the `n` of now, heard if the number grows while the
            // note sounds: where the last one of a unison with it stands.
            p.* = wrap_phase(center + fixed_offset(i, @max(n, i + 1), spread));
        },
    }
    phases[0] = center;
}

/// The place in its cycle of a phase in cycles; 0 for one that is no number.
pub inline fn wrap_phase(x: f64) f32 {
    const w: f32 = @floatCast(x - @floor(x));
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

test "10: at a quarter of the phase knob every voice starts somewhere else" {
    for (2..MAX_UNISON + 1) |n| {
        var cfg = UnisonConfig.init();
        cfg.count = @intCast(n);
        cfg.phase_spread = 0.25;
        cfg.recalculate();
        try std.testing.expectEqual(@as(f32, 0.0), cfg.get_voice(0).phase_offset);
        for (1..n) |i| {
            const at = cfg.get_voice(i).phase_offset;
            for (0..i) |other| {
                const apart = @mod(cfg.get_voice(other).phase_offset - at, 1.0);
                try std.testing.expect(@min(apart, 1.0 - apart) > 0.004);
            }
        }
    }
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

/// The weakest of the partials `from` to `to` of `n` voices started in FIX at
/// `spread`, in dB of the power of the voices together: in the middle, half
/// and fully spread, left and right.
fn weakest_partial(n: usize, spread: f32, widths: []const f32, from: usize, to: usize) struct { db: f64, partial: usize } {
    const Rng = struct {
        fn random_phase(_: @This()) f32 {
            return 0.0;
        }
    };
    var phases: [MAX_UNISON]f32 = undefined;
    start_phases(0, spread, n, 0.0, &phases, Rng{});
    var weakest: f64 = 1e9;
    var at: usize = 0;
    for (widths) |width| {
        var weights: [2][MAX_UNISON]f64 = undefined;
        var power = [2]f64{ 0.0, 0.0 };
        for (0..n) |i| {
            const theta = (@as(f64, compute_pan(i, n, width, 1.0)) + 1.0) * (std.math.pi / 4.0);
            weights[0][i] = @cos(theta);
            weights[1][i] = @sin(theta);
            for (&power, weights) |*p, w| p.* += w[i] * w[i];
        }
        for (from..to + 1) |k| {
            var re = [2]f64{ 0.0, 0.0 };
            var im = [2]f64{ 0.0, 0.0 };
            for (0..n) |i| {
                const cycles = @as(f64, @floatFromInt(k)) * phases[i];
                const turn = 2.0 * std.math.pi * (cycles - @floor(cycles));
                for (&re, &im, weights) |*a, *b, w| {
                    a.* += w[i] * @cos(turn);
                    b.* += w[i] * @sin(turn);
                }
            }
            for (re, im, power) |a, b, p| {
                const db = 10.0 * @log10((a * a + b * b) / p + 1e-30);
                if (db < weakest) {
                    weakest = db;
                    at = k;
                }
            }
        }
    }
    return .{ .db = weakest, .partial = at };
}

test "start phases: no partial of a unison in FIX cancels, up to 20 kHz on the lowest key, 2 to 16 voices, middle and sides" {
    std.debug.print("\n", .{});
    for (2..MAX_UNISON + 1) |n| {
        var middle: f64 = 0.0;
        var sides: f64 = 0.0;
        try std.testing.expectEqual(n, START_PLACES[n].places.len);
        try std.testing.expectEqual(@as(i16, 0), START_PLACES[n].places[0]);
        for ([_]f32{ 0.25, 0.5, 0.75, 1.0 }) |knob| {
            // Two voices on their way to a third of a cycle (fixed_offset).
            if (n == 2 and knob < 0.5) continue;
            const mono = weakest_partial(n, knob, &.{0.0}, 1, 2450); // C-1, 8.18 Hz
            const wide = weakest_partial(n, knob, &.{ 0.5, 1.0 }, 1, 2450);
            middle = @min(middle, mono.db);
            sides = @min(sides, wide.db);
            errdefer std.debug.print("{d} voices, knob {d:.2}: partial {d} at {d:.2} dB in the middle, {d} at {d:.2} dB on a side\n", .{ n, knob, mono.partial, mono.db, wide.partial, wide.db });
            try std.testing.expect(mono.db >= START_FLOOR_DB);
            try std.testing.expect(wide.db >= if (n == 4 or n == 5) START_SIDE_FLOOR_FEW_DB else START_SIDE_FLOOR_DB);
        }
        // The fundamental, at every place of the knob.
        var sine: f64 = 100.0;
        for (0..201) |step| sine = @min(sine, weakest_partial(n, @as(f32, @floatFromInt(step)) / 200.0, &.{0.0}, 1, 1).db);
        // With the knob at its end: the partials in which every voice is in phase.
        const cycle = START_PLACES[n].cycle;
        const turns: u16 = if (n == 2) 1 else 4;
        const together = cycle / std.math.gcd(cycle, turns);
        const loud = weakest_partial(n, 1.0, &.{0.0}, together, together).db;
        std.debug.print("    unison of {d}: weakest partial {d:.2} dB in the middle, {d:.2} dB on a side at the quarters of the knob; the fundamental {d:.2} dB anywhere in the middle; at the end of the knob every {d}th partial {d:.2} dB over\n", .{ n, middle, sides, sine, together, loud });
        try std.testing.expect(sine >= START_SINE_FLOOR_DB);
    }
}

test "start phases: a detuned unison is at no number of voices quieter than from the mirror image of its places" {
    for (2..MAX_UNISON + 1) |n| {
        // The power of the first 0.2 s, of one sign of the places and the other.
        var power = [2]f64{ 0.0, 0.0 };
        for ([_]DetuneCurve{ .linear, .exponential }) |curve| for ([_]f64{ 65.4, 130.8, 261.6, 523.3, 1046.5 }) |hz| for ([_]f32{ 0.02, 0.05, 0.1, 0.2 }) |semitones| for ([_]f32{ 0.25, 0.5, 1.0 }) |knob| {
            var cfg = UnisonConfig.init();
            cfg.count = @intCast(n);
            cfg.curve = curve;
            cfg.detune = semitones;
            cfg.phase_spread = knob;
            cfg.recalculate();
            // Each voice with itself, then each pair (twice: the sum is halved).
            for (1..9) |k| for (&power) |*sum| {
                sum.* += 0.5 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(k * k));
            };
            for (1..n) |i| for (0..i) |other| {
                const a = cfg.get_voice(i);
                const b = cfg.get_voice(other);
                const turns = 0.2 * hz * (std.math.exp2(@as(f64, a.detune_offset) / 12.0) - std.math.exp2(@as(f64, b.detune_offset) / 12.0));
                const apart: f64 = a.phase_offset - b.phase_offset;
                for (1..9) |k| {
                    const of: f64 = @floatFromInt(k);
                    // The mean of cos over the way the two voices go.
                    const half = std.math.pi * of * turns;
                    const mean = if (@abs(half) < 1e-9) 1.0 else @sin(half) / half;
                    for ([_]f64{ 1.0, -1.0 }, &power) |sign, *sum| sum.* += mean * @cos(2.0 * std.math.pi * of * sign * apart + half) / (of * of);
                }
            };
        };
        const louder = 10.0 * @log10(power[0] / power[1]);
        std.debug.print("    unison of {d}, detuned: {d:.2} dB over the mirror image\n", .{ n, louder });
        // Less than half of the 0.5 dB or so from which a level is heard as another.
        try std.testing.expect(louder > -0.2);
    }
}

test "start phases: FIX the same at every note, as far after the center as the knob says; RND within the knob; FREE as they were (#470)" {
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
    // FIX: two notes alike, voice i at center + its place * spread.
    start_phases(0, 0.5, 8, 0.3, &a, &rng);
    start_phases(0, 0.5, 8, 0.3, &b, &rng);
    try std.testing.expectEqualSlices(f32, &a, &b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), a[0], 1e-7);
    const whole = fixed_offset(4, 8, 1.0);
    try std.testing.expectApproxEqAbs(@mod(0.3 + 0.5 * whole, 1.0), a[4], 1e-6);
    // Past the end of the cycle it wraps.
    start_phases(0, 1.0, 8, 0.9, &a, &rng);
    for (a[0..8]) |p| try std.testing.expect(p >= 0.0 and p < 1.0);
    try std.testing.expectApproxEqAbs(@mod(0.9 + whole, 1.0), a[4], 1e-6);
    // FIX at 0: all in phase. Two voices: a third of a cycle from half the knob up.
    start_phases(0, 0.0, 8, 0.3, &a, &rng);
    for (a) |p| try std.testing.expectApproxEqAbs(@as(f32, 0.3), p, 1e-7);
    for ([_]f32{ 0.25, 0.5, 1.0 }, [_]f32{ 5.0 / 6.0, 2.0 / 3.0, 2.0 / 3.0 }) |knob, at| {
        start_phases(0, knob, 2, 0.0, &a, &rng);
        try std.testing.expectApproxEqAbs(at, a[1], 1e-7);
    }
    // Voices past the number of now have a place too: of a unison with them.
    start_phases(0, 1.0, 1, 0.0, &a, &rng);
    for (a[1..], 1..) |p, i| try std.testing.expectApproxEqAbs(@mod(fixed_offset(i, i + 1, 1.0), 1.0), p, 1e-6);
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
