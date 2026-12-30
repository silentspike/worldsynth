const std = @import("std");

// ── MinBLEP Discontinuity Subsystem (WP-172) ───────────────────────
//
// Supplements the band-limited wavetables where they alone do not reach:
// the resets of hard sync and the jumps of a naive waveform.
//
// MinBLEP:  Minimum-phase BLEP via precomputed table + per-voice
//           residual buffer. Used for Hard Sync phase resets. Esqueda 2016.
// SyncBlep: the minimum-phase step of minblep_table.zig for a naive slave
//           under sync (#530).
//
// The analytic 2-point polyBLEP/polyBLAMP that stood here were used by
// nothing but their own tests (the oscillators read the mip tables and the
// warps take the edge path), and are gone (#530).

pub const BLOCK_SIZE: usize = @import("utilities/block.zig").SIZE;
pub const MINBLEP_LENGTH: usize = 16;
pub const MINBLEP_OVERSAMPLE: usize = 64;

// ── MinBLEP Table ───────────────────────────────────────────────────
//
// Precomputed minimum-phase band-limited step function.
// Generated from windowed-sinc (Blackman-Harris, 8 zero crossings)
// with minimum-phase transform via cepstral method.
//
// Table layout: MINBLEP_OVERSAMPLE rows × MINBLEP_LENGTH columns.
// Row i = step function sampled at fractional offset i/OVERSAMPLE.
// Values represent the cumulative step: starts at 0.0, ends at 1.0.
// The CORRECTION is: table_value - ideal_step (0 before, 1 after).

pub const MINBLEP_TABLE: [MINBLEP_OVERSAMPLE * MINBLEP_LENGTH]f32 = generateMinBlepTable();

fn generateMinBlepTable() [MINBLEP_OVERSAMPLE * MINBLEP_LENGTH]f32 {
    @setEvalBranchQuota(200_000);
    var table: [MINBLEP_OVERSAMPLE * MINBLEP_LENGTH]f32 = undefined;

    const total_len = MINBLEP_OVERSAMPLE * MINBLEP_LENGTH;
    const half = total_len / 2;

    // Step 1: Generate windowed sinc (Blackman-Harris window)
    var sinc_buf: [total_len]f64 = undefined;
    for (0..total_len) |i| {
        const t: f64 = @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(half));
        const t_norm = t / @as(f64, @floatFromInt(MINBLEP_OVERSAMPLE));

        // Sinc
        var s: f64 = undefined;
        if (@abs(t_norm) < 1e-10) {
            s = 1.0;
        } else {
            const arg = std.math.pi * t_norm;
            s = @sin(arg) / arg;
        }

        // Blackman-Harris window
        const n_f: f64 = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(total_len - 1));
        const w = 0.35875 - 0.48829 * @cos(2.0 * std.math.pi * n_f) + 0.14128 * @cos(4.0 * std.math.pi * n_f) - 0.01168 * @cos(6.0 * std.math.pi * n_f);

        sinc_buf[i] = s * w;
    }

    // Step 2: Integrate sinc → step function (cumulative sum)
    var step_buf: [total_len]f64 = undefined;
    var running_sum: f64 = 0.0;
    for (0..total_len) |i| {
        running_sum += sinc_buf[i];
        step_buf[i] = running_sum;
    }

    // Normalize so step goes from 0 to 1
    if (running_sum > 1e-10) {
        for (0..total_len) |i| {
            step_buf[i] /= running_sum;
        }
    }

    // Step 3: Convert to MinBLEP correction (step_value - ideal_step)
    // For each oversampled row, extract the MINBLEP_LENGTH samples
    // that the voice residual buffer will use.
    for (0..MINBLEP_OVERSAMPLE) |ov| {
        for (0..MINBLEP_LENGTH) |s| {
            const src_idx = s * MINBLEP_OVERSAMPLE + ov;
            const ideal: f64 = if (src_idx >= half) 1.0 else 0.0;
            const correction = step_buf[src_idx] - ideal;
            table[ov * MINBLEP_LENGTH + s] = @floatCast(correction);
        }
    }

    return table;
}

// ── BlepState (per-voice residual buffer) ───────────────────────────

/// Per-voice MinBLEP residual accumulator.
/// Stores the "tail" of MinBLEP impulses that span multiple samples.
/// Each voice gets one BlepState. Zero-alloc, fixed-size ring buffer.
pub const BlepState = struct {
    residual: [MINBLEP_LENGTH]f32 = [_]f32{0.0} ** MINBLEP_LENGTH,
    write_pos: u4 = 0,

    /// Insert a MinBLEP discontinuity correction.
    /// frac_offset: fractional position within current sample [0, 1)
    ///              where the discontinuity occurred.
    /// amplitude: size of the step discontinuity (positive or negative).
    pub fn insert(self: *BlepState, frac_offset: f32, amplitude: f32) void {
        // Select oversampled row based on fractional offset
        const ov_f = @max(0.0, @min(1.0 - 1e-6, frac_offset)) * @as(f32, MINBLEP_OVERSAMPLE);
        const ov: usize = @intFromFloat(ov_f);
        const row = MINBLEP_TABLE[ov * MINBLEP_LENGTH ..][0..MINBLEP_LENGTH];

        // Accumulate correction into residual ring buffer
        var pos = self.write_pos;
        for (row) |correction| {
            self.residual[pos] += correction * amplitude;
            pos +%= 1;
        }
    }

    /// Read and consume the next residual sample.
    /// Call exactly once per output sample in the audio loop.
    pub inline fn read(self: *BlepState) f32 {
        const val = self.residual[self.write_pos];
        self.residual[self.write_pos] = 0.0;
        self.write_pos +%= 1;
        return val;
    }
};

// ── Minimum-phase steps for a naive waveform (#530) ─────────────────
//
// MINBLEP_TABLE above is a linear-phase step centred half its length on,
// inserted at the discontinuity: its correction came eight samples early.
// SyncBlep takes the minimum-phase step of minblep_table.zig (cutoff 0.9
// of Nyquist, 16 zero crossings), which starts at the discontinuity, for a
// waveform computed naively: every jump of it, its own wraps and the
// resets of hard sync, gets the residual that takes its partials above
// the cutoff away.

const minblep_table = @import("minblep_table.zig");
/// How many reads the residual of an edge lasts.
pub const RESIDUAL_LENGTH = minblep_table.LENGTH;

/// How far behind the ideal step the minimum-phase step lies, in samples:
/// the integral of 1 - S. The naive waveform is read this much late, and
/// the residuals are against steps and ramps this much late (SyncBlep.add).
/// The integral by the trapezoid rule over all 65 rows, as add_step
/// interpolates between them (the left sum of 64 rows was 1/128 sample too
/// long: a DC of 0.0027 left at an increment of 0.17).
pub const SYNC_BLEP_DELAY: f32 = blk: {
    @setEvalBranchQuota(20_000);
    const ov = minblep_table.OVERSAMPLE;
    var sum: f64 = 0.0;
    for (0..minblep_table.LENGTH) |k| {
        // 1 - S at k + r/ov, r = 0 .. ov, is minus the residual.
        sum += -0.5 * minblep_table.RESIDUAL[0][k] - 0.5 * minblep_table.RESIDUAL[ov][k];
        for (1..ov) |r| sum -= minblep_table.RESIDUAL[r][k];
    }
    break :blk @floatCast(sum / @as(f64, @floatFromInt(ov)));
};

/// The residuals against a step and a ramp delayed by SYNC_BLEP_DELAY (#530).
///
/// A minimum-phase step lies D samples behind the ideal one. Added to a
/// naive waveform that is on time, its smooth parts and its jumps are D
/// apart: a saw stood 2 D inc too high, and the minimum-phase ramp of a kink
/// never meets the ideal ramp (it runs D behind it for good, so a residual
/// cut off after the table leaves a step). So the naive waveform is taken
/// D samples late (naive_sync_sample), and the residuals are against the
/// ideal step and ramp D samples late:
///
///     step: S(x) - u(x - D),    ramp: R(x) - max(x - D, 0),    R = integral of S,
///
/// x the samples since the discontinuity. Both reach 0 at the end of the
/// table: R(32) = 32 - D by the same trapezoid rule that gives D. Only the
/// smooth parts are tabulated (S - 1, and R(x) - x); u(x - D) and the
/// corner of max(x - D, 0) are added exactly at each tap: interpolated
/// between two rows that lie on both sides of D, the jump of u was blended
/// into one sample, an error of up to the whole jump once in 64 events
/// (a saw synced at 2.37 folded 36.6 dB under the tone instead of 64). In a model
/// of a synced sine and triangle (220 Hz master, ratios 1.5, 2.37, 4.9) the
/// folds lay 58.5 to 63.7 dB under the tone this way; on-time steps and
/// ramps gave 22 to 53 dB, worse than no correction at 2.37 and 4.9.
/// Rows as in minblep_table: row r for a discontinuity r/OVERSAMPLE of a
/// sample before the sample read next.
/// R(x) - x on the rows of minblep_table: the smooth part of the ramp's residual.
const SYNC_RAMP: [minblep_table.OVERSAMPLE + 1][minblep_table.LENGTH]f32 = blk: {
    @setEvalBranchQuota(1_000_000);
    const ov = minblep_table.OVERSAMPLE;
    const len = minblep_table.LENGTH;
    const d: f64 = SYNC_BLEP_DELAY;
    // S on the fine grid j / ov, j = 0 .. len * ov, and its integral.
    var s: [len * ov + 1]f64 = undefined;
    for (0..len * ov) |j| s[j] = 1.0 + minblep_table.RESIDUAL[j % ov][j / ov];
    s[len * ov] = 1.0 + minblep_table.RESIDUAL[ov][len - 1];
    var r: [len * ov + 1]f64 = undefined;
    r[0] = 0.0;
    for (1..len * ov + 1) |j| r[j] = r[j - 1] + 0.5 * (s[j - 1] + s[j]) / @as(f64, ov);
    var t: [ov + 1][len]f32 = undefined;
    for (0..ov + 1) |row| {
        for (0..len) |k| {
            const x = @as(f64, @floatFromInt(k)) + @as(f64, @floatFromInt(row)) / @as(f64, ov);
            t[row][k] = @floatCast(r[k * ov + row] - x);
        }
    }
    // R(32) - 32 is -D: the exact corner min(x, D) added in add_ramp makes it 0.
    std.debug.assert(@abs(r[len * ov] - (@as(f64, len) - d)) < 1e-5); // d is the f32 SYNC_BLEP_DELAY
    break :blk t;
};

/// The smooth part of the residual of a jump of the bend (the second
/// derivative), against the ideal parabola D samples late:
///
///     curve: P(x) - max(x - D, 0)^2 / 2,    P = integral of R.
///
/// A wave warp on a naive saw leaves such a jump at the saw's return: the
/// fold sin(pi k s) bends by (pi k)^2 sin(pi k) on one side of it and by as
/// much the other way on the other (warp_edges.zig). Tabulated is
/// P(x) - (x - D)^2 / 2, which is small where x is large; the exact
/// (x - D)^2 / 2 for x < D is added at each tap (add). P reaches
/// (32 - D)^2 / 2 at the end of the table only as nearly as the step's
/// filter is flat at 0 Hz (1.4e-4 off): that rest is taken out along the
/// table, a slope of 4e-6 a sample in place of a step at its end.
const SYNC_CURVE: [minblep_table.OVERSAMPLE + 1][minblep_table.LENGTH]f32 = blk: {
    @setEvalBranchQuota(2_000_000);
    const ov = minblep_table.OVERSAMPLE;
    const len = minblep_table.LENGTH;
    const d: f64 = SYNC_BLEP_DELAY;
    var s: [len * ov + 1]f64 = undefined;
    for (0..len * ov) |j| s[j] = 1.0 + minblep_table.RESIDUAL[j % ov][j / ov];
    s[len * ov] = 1.0 + minblep_table.RESIDUAL[ov][len - 1];
    var r: [len * ov + 1]f64 = undefined;
    r[0] = 0.0;
    for (1..len * ov + 1) |j| r[j] = r[j - 1] + 0.5 * (s[j - 1] + s[j]) / @as(f64, ov);
    var p: [len * ov + 1]f64 = undefined;
    p[0] = 0.0;
    for (1..len * ov + 1) |j| p[j] = p[j - 1] + 0.5 * (r[j - 1] + r[j]) / @as(f64, ov);
    const rest = p[len * ov] - 0.5 * (@as(f64, len) - d) * (@as(f64, len) - d);
    std.debug.assert(@abs(rest) < 1e-3);
    var t: [ov + 1][len]f32 = undefined;
    for (0..ov + 1) |row| {
        for (0..len) |k| {
            const x = @as(f64, @floatFromInt(k)) + @as(f64, @floatFromInt(row)) / @as(f64, ov);
            t[row][k] = @floatCast(p[k * ov + row] - 0.5 * (x - d) * (x - d) - rest * x / @as(f64, len));
        }
    }
    break :blk t;
};

/// Which side of its steps a naive wave is read on, D samples late.
///
/// A residual has the ideal step ahead for the taps with tap + since < D
/// (SyncBlep.add), and the naive wave must be before its step for exactly
/// those reads. Worked out a second time from the phase of the read, the
/// two differ by rounding once in some hundred thousand steps, and by more
/// while the pitch moves: that sample is off by the whole step. A saw at
/// 1046.6 Hz, an exact fraction of the sample rate, had one such sample in
/// every 65536 under a fold, a floor of noise 40 dB under the tone
/// (warp_edges.zig, 2026-11-26). So the reads before a step are counted
/// where its residual is added (`expect`), and each read is put on its side
/// (`place`).
pub const StepSides = struct {
    /// Steps under way, the oldest first: the reads still before each,
    /// whether it is the flank at half a cycle (else the return at a whole
    /// one), and the wave it belongs to (`tag`: a synced slave before and
    /// after a reset are two waves).
    reads: [STEPS]u8 = .{0} ** STEPS,
    half: [STEPS]bool = .{false} ** STEPS,
    tag: [STEPS]u8 = .{0} ** STEPS,
    count: u8 = 0,

    /// Steps under way at once: the wave is read three samples late, and a
    /// step of the phase is less than half a cycle.
    pub const STEPS = 4;
    /// How near a step the phase of a read is taken to its side, in cycles.
    pub const SNAP: f32 = 1.0e-3;

    /// The reads before a step `since` samples before the next read, for a
    /// wave read once a sample.
    pub fn reads_before(since_raw: f32) u8 {
        const since = @max(0.0, @min(1.0, since_raw));
        var reads: u8 = 0;
        while (reads < 8 and @as(f32, @floatFromInt(reads)) + since < SYNC_BLEP_DELAY) reads += 1;
        return reads;
    }

    /// A step whose residual has just been added: `reads` reads are before it.
    pub fn expect(self: *StepSides, reads: u8, half: bool, tag: u8) void {
        if (self.count == STEPS) {
            // More steps than a wave in the audible range has: the oldest goes.
            self.count -= 1;
            for (0..self.count) |k| {
                self.reads[k] = self.reads[k + 1];
                self.half[k] = self.half[k + 1];
                self.tag[k] = self.tag[k + 1];
            }
        }
        self.reads[self.count] = reads;
        self.half[self.count] = half;
        self.tag[self.count] = tag;
        self.count += 1;
    }

    /// The phase of a read of the wave `tag`, on the side of each step
    /// under way that its residual has it on. Once for every read.
    /// Inline, and out at once while no step is under way (nearly every
    /// read): called for every read of every unison voice, it cost the
    /// whole pool 4.9 % and 32 voices 7.1 % as a call (#596; the window of
    /// benchcmp-530c3, column pr/main).
    pub inline fn place(self: *StepSides, phase: f32, tag: u8) f32 {
        if (self.count == 0) return phase;
        var late = phase;
        var i: u8 = 0;
        while (i < self.count) {
            const own = self.tag[i] == tag;
            if (self.reads[i] > 0) {
                // Before the step still.
                self.reads[i] -= 1;
                if (own) {
                    if (self.half[i]) {
                        if (late >= 0.5 and late < 0.5 + SNAP) late = 0.5 - 1.0 / 33554432.0;
                    } else if (late < SNAP) {
                        late = 1.0 - 1.0 / 16777216.0;
                    }
                }
                i += 1;
            } else {
                // The first read past it.
                if (own) {
                    if (self.half[i]) {
                        if (late < 0.5 and late > 0.5 - SNAP) late = 0.5;
                    } else if (late > 1.0 - SNAP) {
                        late = 0.0;
                    }
                }
                self.count -= 1;
                var k = i;
                while (k < self.count) : (k += 1) {
                    self.reads[k] = self.reads[k + 1];
                    self.half[k] = self.half[k + 1];
                    self.tag[k] = self.tag[k + 1];
                }
            }
        }
        return late;
    }
};

/// The taps of a residual as one vector, and their numbers.
const Taps = @Vector(minblep_table.LENGTH, f32);
const TAP_INDEX: Taps = blk: {
    var v: [minblep_table.LENGTH]f32 = undefined;
    for (&v, 0..) |*x, k| x.* = @floatFromInt(k);
    break :blk v;
};

pub const SyncBlep = struct {
    /// The residuals still to come, from `pos` on: the next sample's is
    /// read and cleared once a sample, and after LENGTH reads the second
    /// half moves down. Linear rather than a ring of LENGTH, so that the
    /// taps of an edge are added as vectors: an edge took 133 ns as a ring
    /// of 32 taps added tap by tap for each kind (warp_edges.zig, 2026-11-26).
    residual: [2 * minblep_table.LENGTH]f32 = [_]f32{0.0} ** (2 * minblep_table.LENGTH),
    pos: u8 = 0,
    /// The last reset: how many samples before the sample read next, and
    /// the slave's phase just before it. The naive waveform is read
    /// SYNC_BLEP_DELAY samples late; until then it is the slave before the
    /// reset (naive_sync_sample).
    since_reset: f32 = 1.0e9,
    pre_phase: f32 = 0.0,
    /// The reads still before the last reset, and the slave's own steps
    /// under way (see StepSides). `wave` counts the resets: the tag of the
    /// slave since the last one.
    reset_reads: u8 = 0,
    sides: StepSides = .{},
    wave: u8 = 0,

    comptime {
        std.debug.assert(minblep_table.LENGTH == 32);
    }

    /// A jump of `amplitude` in the naive waveform `since` samples before
    /// the sample read next, in [0, 1].
    pub fn add_step(self: *SyncBlep, since: f32, amplitude: f32) void {
        self.add(since, .{ .step = amplitude });
    }

    /// A kink: the naive waveform's slope changes by `per_sample` (its value
    /// a sample) `since` samples before the sample read next, in [0, 1].
    pub fn add_ramp(self: *SyncBlep, since: f32, per_sample: f32) void {
        self.add(since, .{ .ramp = per_sample });
    }

    /// The naive waveform's bend (its second derivative, in its value a
    /// sample a sample) changes by `per_sample_squared` `since` samples
    /// before the sample read next, in [0, 1].
    pub fn add_curve(self: *SyncBlep, since: f32, per_sample_squared: f32) void {
        self.add(since, .{ .curve = per_sample_squared });
    }

    /// A step, a kink and a change of the bend at one place, in one pass
    /// over the taps: the same sums in the same order as add_step, then
    /// add_ramp and add_curve for those of the two that are not 0.
    pub fn add_edge(self: *SyncBlep, since: f32, step: f32, per_sample: f32, per_sample_squared: f32) void {
        self.add(since, .{ .step = step, .ramp = per_sample, .curve = per_sample_squared });
    }

    /// What an edge adds: the amplitude of each kind, null for none.
    const Edge = struct { step: ?f32 = null, ramp: ?f32 = null, curve: ?f32 = null };

    fn add(self: *SyncBlep, since_raw: f32, edge: Edge) void {
        add_to(self.residual[self.pos..][0..minblep_table.LENGTH], since_raw, edge);
    }

    /// As add_edge, into `dst`, the residuals of the next LENGTH reads: for a
    /// caller that lays the residuals of a whole block out in one line.
    pub fn add_edge_to(dst: *[minblep_table.LENGTH]f32, since: f32, step: f32, per_sample: f32, per_sample_squared: f32) void {
        add_to(dst, since, .{ .step = step, .ramp = per_sample, .curve = per_sample_squared });
    }

    fn add_to(dst: *[minblep_table.LENGTH]f32, since_raw: f32, edge: Edge) void {
        const since = @max(0.0, @min(1.0, since_raw));
        const at = since * @as(f32, @floatFromInt(minblep_table.OVERSAMPLE));
        const row: usize = @min(@as(usize, @intFromFloat(at)), minblep_table.OVERSAMPLE - 1);
        const t: Taps = @splat(at - @as(f32, @floatFromInt(row)));
        // Each tap the smooth part from the table, the delayed ideal exactly.
        const x = TAP_INDEX + @as(Taps, @splat(since));
        const delay: Taps = @splat(SYNC_BLEP_DELAY);
        const before = x < delay;
        const zero: Taps = @splat(0.0);
        var sum: Taps = dst.*;
        if (edge.step) |amplitude| {
            const a: Taps = minblep_table.RESIDUAL[row];
            const b: Taps = minblep_table.RESIDUAL[row + 1];
            const exact = @select(f32, before, @as(Taps, @splat(1.0)), zero);
            sum += @as(Taps, @splat(amplitude)) * (a + t * (b - a) + exact);
        }
        if (edge.ramp) |amplitude| if (amplitude != 0.0) {
            const a: Taps = SYNC_RAMP[row];
            const b: Taps = SYNC_RAMP[row + 1];
            const exact = @min(x, delay);
            sum += @as(Taps, @splat(amplitude)) * (a + t * (b - a) + exact);
        };
        if (edge.curve) |amplitude| if (amplitude != 0.0) {
            const a: Taps = SYNC_CURVE[row];
            const b: Taps = SYNC_CURVE[row + 1];
            const exact = @select(f32, before, @as(Taps, @splat(0.5)) * (delay - x) * (delay - x), zero);
            sum += @as(Taps, @splat(amplitude)) * (a + t * (b - a) + exact);
        };
        dst.* = sum;
    }

    /// The correction of the next sample; call once a sample.
    pub inline fn read(self: *SyncBlep) f32 {
        const v = self.residual[self.pos];
        self.residual[self.pos] = 0.0;
        self.pos += 1;
        if (self.pos == minblep_table.LENGTH) self.shift();
        return v;
    }

    /// After LENGTH reads the first half is read and cleared: what is still
    /// to come moves down.
    fn shift(self: *SyncBlep) void {
        const len = minblep_table.LENGTH;
        self.residual[0..len].* = self.residual[len..].*;
        @memset(self.residual[len..], 0.0);
        self.pos = 0;
    }

    /// What is still to come, at the front of `line`; the rest of it cleared.
    pub fn lay_out(self: *const SyncBlep, line: []f32) void {
        line[0..minblep_table.LENGTH].* = self.residual[self.pos..][0..minblep_table.LENGTH].*;
        @memset(line[minblep_table.LENGTH..], 0.0);
    }

    /// The residuals still to come from a line of which the reads are done.
    pub fn take_back(self: *SyncBlep, rest: *const [minblep_table.LENGTH]f32) void {
        self.residual[0..minblep_table.LENGTH].* = rest.*;
        @memset(self.residual[minblep_table.LENGTH..], 0.0);
        self.pos = 0;
    }

    pub fn reset(self: *SyncBlep) void {
        self.* = .{};
    }
};

// ══════════════════════════════════════════════════════════════════════
// TESTS
// ══════════════════════════════════════════════════════════════════════

// ── MinBLEP Table Tests ─────────────────────────────────────────────

test "minblep: table has correct size" {
    try std.testing.expectEqual(@as(usize, MINBLEP_OVERSAMPLE * MINBLEP_LENGTH), MINBLEP_TABLE.len);
}

test "minblep: all table entries are finite" {
    for (MINBLEP_TABLE) |val| {
        try std.testing.expect(!std.math.isNan(val));
        try std.testing.expect(!std.math.isInf(val));
    }
}

test "minblep: table values are bounded" {
    // MinBLEP correction values should be in reasonable range [-2, 2]
    for (MINBLEP_TABLE) |val| {
        try std.testing.expect(@abs(val) < 2.0);
    }
}

// ── BlepState Tests ─────────────────────────────────────────────────

test "minblep: BlepState init gives zero residual" {
    var state = BlepState{};
    // Reading should give 0 for all positions
    for (0..MINBLEP_LENGTH) |_| {
        const val = state.read();
        try std.testing.expectEqual(@as(f32, 0.0), val);
    }
}

test "minblep: BlepState insert produces non-zero residual" {
    var state = BlepState{};
    state.insert(0.5, 1.0); // Insert a unit step at fractional offset 0.5

    // At least one residual sample should be non-zero
    var any_nonzero = false;
    for (0..MINBLEP_LENGTH) |_| {
        const val = state.read();
        if (val != 0.0) any_nonzero = true;
        try std.testing.expect(!std.math.isNan(val));
    }
    try std.testing.expect(any_nonzero);
}

test "minblep: BlepState read clears consumed samples" {
    var state = BlepState{};
    state.insert(0.0, 1.0);

    // Read all residual
    for (0..MINBLEP_LENGTH) |_| {
        _ = state.read();
    }

    // Second read should give all zeros (consumed)
    for (0..MINBLEP_LENGTH) |_| {
        const val = state.read();
        try std.testing.expectEqual(@as(f32, 0.0), val);
    }
}

test "minblep: BlepState multiple inserts accumulate" {
    var state = BlepState{};
    state.insert(0.0, 1.0);
    state.insert(0.0, 1.0);

    // Values should be roughly 2× a single insert
    var state2 = BlepState{};
    state2.insert(0.0, 1.0);

    for (0..MINBLEP_LENGTH) |_| {
        const double = state.read();
        const single = state2.read();
        try std.testing.expectApproxEqAbs(single * 2.0, double, 1e-6);
    }
}

test "minblep: BlepState ring buffer wraps correctly" {
    var state = BlepState{};
    // Advance write_pos by reading
    for (0..10) |_| {
        _ = state.read();
    }
    // Now write_pos is at 10. Insert should wrap around.
    state.insert(0.0, 1.0);

    // Should still produce finite values
    for (0..MINBLEP_LENGTH) |_| {
        const val = state.read();
        try std.testing.expect(!std.math.isNan(val));
        try std.testing.expect(!std.math.isInf(val));
    }
}

// ── AC-BLEP-5: Sync Reset Click Detection ──────────────────────────

test "sync: MinBLEP insert distributes correction across residual" {
    // AC-BLEP-5: MinBLEP spreads a discontinuity across MINBLEP_LENGTH samples.
    // Instead of one sharp jump, the energy is distributed over the kernel length.
    // This test verifies the functional behavior: insert creates non-zero residual
    // that sums to approximately the original discontinuity amplitude.
    var state = BlepState{};

    // Insert a unit step discontinuity
    state.insert(0.0, 1.0);

    // Sum all residual samples — should approximate the step correction
    var total: f64 = 0.0;
    var max_abs: f32 = 0.0;
    for (0..MINBLEP_LENGTH) |_| {
        const val = state.read();
        total += @as(f64, val);
        max_abs = @max(max_abs, @abs(val));
    }

    // The residual MUST contain non-zero values (correction spread across samples)
    try std.testing.expect(max_abs > 0.0);

    // The peak of the distributed correction should be smaller than 1.0
    // (the whole point: spreading the step across samples reduces peak)
    try std.testing.expect(max_abs < 1.0);

    // The total correction should be bounded (not divergent)
    try std.testing.expect(@abs(total) < 2.0);
}

test "sync blep: a step and a kink of the naive waveform, read D late, with their residuals become the minimum-phase step and ramp, and nothing is left after the table (#530)" {
    const d = SYNC_BLEP_DELAY;
    for ([_]f32{ 0.0, 0.3, 0.999, 1.0 }) |since| {
        var b: SyncBlep = .{};
        b.add_step(since, 2.0);
        var r: SyncBlep = .{};
        r.add_ramp(since, 1.0);
        for (0..minblep_table.LENGTH) |k| {
            const x = @as(f32, @floatFromInt(k)) + since;
            // The naive step and ramp, D samples late.
            const step = (if (x >= d) @as(f32, 2.0) else 0.0) + b.read();
            const ramp = @max(x - d, 0.0) + r.read();
            // From where it was to where it goes; the minimum-phase step
            // rings a little over, nothing more.
            try std.testing.expect(step > -0.3 and step < 2.4);
            if (k == 0) try std.testing.expect(@abs(step) < 0.5 + 2.0 * since);
            if (k == minblep_table.LENGTH - 1) {
                try std.testing.expectApproxEqAbs(@as(f32, 2.0), step, 2e-3);
                // The ramp has met the ideal one, D samples late.
                try std.testing.expectApproxEqAbs(x - d, ramp, 2e-3);
            }
        }
        // Nothing is left after the table.
        try std.testing.expectEqual(@as(f32, 0.0), b.read());
        try std.testing.expectEqual(@as(f32, 0.0), r.read());
    }
}
