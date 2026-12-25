const std = @import("std");
const mip = @import("mip_tables.zig");
const osc_sine_noise = @import("osc_sine_noise.zig");
const blep_mod = @import("blep.zig");

// ── Band-Limited Wavetable Oscillator (WP-013, WP-014, WP-015, #530) ──
// Saw, square and triangle from the band-limited tables of mip_tables.zig:
// a level every quarter octave with every harmonic below half the sample
// rate at the top of its range, each read by a cubic Hermite between two
// samples with their exact slopes. Phase in [0, 1). The sine is a
// polynomial (sine_block_n), the noise a PRNG.

pub const BLOCK_SIZE: usize = 128;

pub const WaveType = enum { sine, saw, square, triangle, noise, supersaw };

/// The levels of the tables, for tests that read them directly.
pub const MIP_LEVELS: usize = mip.LEVELS;

/// Works the tables out once in the process (mip_tables.init); the engine
/// does it when it is made. Every way of reading them goes through
/// select_mip_level, which does it too, so no read finds them empty.
pub fn init_tables() void {
    mip.init();
}

/// The level of the tables for a phase increment: the richest whose
/// harmonics all stay below half the sample rate (mip_tables.level_of).
/// The levels are worked out on the first call in the process.
pub inline fn select_mip_level(phase_inc: f32) usize {
    mip.init();
    return mip.level_of(phase_inc);
}

inline fn saw_sample(level: usize, phase: f32) f32 {
    return mip.read(.saw, level, phase);
}

inline fn square_sample(level: usize, phase: f32) f32 {
    return mip.read(.square, level, phase);
}

inline fn triangle_sample(level: usize, phase: f32) f32 {
    return mip.read(.triangle, level, phase);
}

/// Whether `read_sample_v` reads this wave: the band-limited tables.
pub inline fn reads_tables(wave_type: WaveType) bool {
    return switch (wave_type) {
        .saw, .supersaw, .square, .triangle => true,
        .sine, .noise => false,
    };
}

/// read_sample for a vector of phases, each lane at its own mip level, for
/// the waves of the tables (reads_tables): unison voices eight at a time
/// (#544). Lane by lane what read_sample gives.
pub inline fn read_sample_v(comptime N: comptime_int, wave_type: WaveType, levels: *const [N]usize, phase: @Vector(N, f32)) @Vector(N, f32) {
    return mip.read_v(N, table_of(wave_type), levels, phase);
}

/// The table of a wave that reads one (reads_tables).
pub inline fn table_of(wave_type: WaveType) mip.Wave {
    return switch (wave_type) {
        .square => .square,
        .triangle => .triangle,
        else => .saw,
    };
}

/// A pitched waveform needs a phase in [0, 1). The phase slot of a voice is
/// reused as PRNG state by the noise waveform, so after switching from noise
/// to a pitched waveform it holds arbitrary bits: possibly NaN, infinite or
/// huge. Indexing a wavetable with that is undefined behaviour in release
/// builds. Anything that is not a valid phase restarts at 0.
pub inline fn sanitize_phase(phase: f32) f32 {
    return if (phase >= 0.0 and phase < 1.0) phase else 0.0;
}

/// `phase` after a step, back in its cycle: whole turns come off, as many as
/// it went. Above the sampling rate a step is more than one. Every sample
/// waits for the phase of the one before, so what stands here is paid in
/// full: rounding in each step made a block of a plain saw a sixth longer.
/// Below the sampling rate one turn is all there can be, and the jump to the
/// rest is never taken. For phases from 0 up: one below stays where it is.
pub inline fn in_cycle(phase: anytype) @TypeOf(phase) {
    const once = if (phase >= 1.0) phase - 1.0 else phase;
    if (once >= 1.0) {
        @branchHint(.unlikely);
        return once - @floor(once);
    }
    return once;
}

/// `in_cycle` for the voices of a unison side by side.
pub inline fn in_cycle_v(comptime N: comptime_int, phase: @Vector(N, f32)) @Vector(N, f32) {
    const one: @Vector(N, f32) = @splat(1.0);
    const once = @select(f32, phase >= one, phase - one, phase);
    if (@reduce(.Or, once >= one)) {
        @branchHint(.unlikely);
        return once - @floor(once);
    }
    return once;
}

// ── Sine (#538, B14) ─────────────────────────────────────────────────
// sin(2*pi*phase) as an odd polynomial in f64, the phase folded onto a
// quarter period: the Taylor series to the 13th power leaves 6.6e-10 at
// pi/2, under the rounding of the f32 that leaves. It was @sin per sample
// on a phase summed in f32, which no compiler vectorizes (the wrap is a
// branch carried from sample to sample): 600 ns a block for a budget of
// 500 on the appliance. A block takes the phase of sample i as
// frac(phase + i * inc) in f64, four samples at a time.

const SINE_C3: f64 = -1.0 / 6.0;
const SINE_C5: f64 = 1.0 / 120.0;
const SINE_C7: f64 = -1.0 / 5040.0;
const SINE_C9: f64 = 1.0 / 362880.0;
const SINE_C11: f64 = -1.0 / 39916800.0;
const SINE_C13: f64 = 1.0 / 6227020800.0;

/// sin(2*pi*x) for x within a quarter period of 0, [-0.25, 0.25].
inline fn sine_quarter(x: anytype) @TypeOf(x) {
    const T = @TypeOf(x);
    const two_pi: T = @splat(2.0 * std.math.pi);
    const t = x * two_pi;
    const t2 = t * t;
    var poly: T = @splat(SINE_C13);
    poly = @mulAdd(T, poly, t2, @splat(SINE_C11));
    poly = @mulAdd(T, poly, t2, @splat(SINE_C9));
    poly = @mulAdd(T, poly, t2, @splat(SINE_C7));
    poly = @mulAdd(T, poly, t2, @splat(SINE_C5));
    poly = @mulAdd(T, poly, t2, @splat(SINE_C3));
    poly = @mulAdd(T, poly, t2, @splat(1.0));
    return t * poly;
}

/// A phase in cycles onto [-0.25, 0.25] with the same sine: the nearest
/// whole cycle off, then the half period folded over (sin(pi - a) = sin a).
inline fn fold_quarter(p: anytype) @TypeOf(p) {
    const T = @TypeOf(p);
    const x = p - @round(p);
    const quarter: T = @splat(0.25);
    const half: T = @splat(0.5);
    return @select(f64, x > quarter, half - x, @select(f64, x < -quarter, -half - x, x));
}

/// sin(2*pi*phase) of one sample, for the paths that move the phase sample
/// by sample (a pitch ramp, sync).
pub inline fn sine_of_phase(phase: f32) f32 {
    const V1 = @Vector(1, f64);
    const p: V1 = @splat(@as(f64, phase));
    return @floatCast(sine_quarter(fold_quarter(p))[0]);
}

/// A block of sine from `phase_ptr` on, `phase_inc` a sample; the phase
/// after it back in [0, 1).
fn sine_block_n(phase_ptr: *f32, phase_inc: f32, out: []f32) void {
    const V = @Vector(4, f64);
    const start: f64 = phase_ptr.*;
    const inc: f64 = phase_inc;
    const lanes: V = .{ 0.0, 1.0, 2.0, 3.0 };
    var i: usize = 0;
    while (i + 4 <= out.len) : (i += 4) {
        const n = lanes + @as(V, @splat(@floatFromInt(i)));
        const p = @as(V, @splat(start)) + n * @as(V, @splat(inc));
        const y: @Vector(4, f32) = @floatCast(sine_quarter(fold_quarter(p)));
        out[i..][0..4].* = y;
    }
    while (i < out.len) : (i += 1) {
        const p: @Vector(1, f64) = @splat(start + @as(f64, @floatFromInt(i)) * inc);
        out[i] = @floatCast(sine_quarter(fold_quarter(p))[0]);
    }
    const end = start + @as(f64, @floatFromInt(out.len)) * inc;
    const next: f32 = @floatCast(end - @floor(end));
    phase_ptr.* = if (next >= 1.0 or !(next >= 0.0)) 0.0 else next;
}

/// Read a single sample from any wave type at a given mip level and phase.
/// Used by sync/ring processing where per-sample access is required.
pub inline fn read_sample(wave_type: WaveType, mip_level: usize, phase: f32) f32 {
    return switch (wave_type) {
        .saw, .supersaw => saw_sample(mip_level, phase),
        .square => square_sample(mip_level, phase),
        .triangle => triangle_sample(mip_level, phase),
        .sine => sine_of_phase(phase),
        .noise => 0.0, // Noise is aperiodic — sync has no meaningful effect
    };
}

/// Process a block of up to BLOCK_SIZE samples for the given wave type.
/// .saw/.square/.triangle read the band-limited tables (mip_tables.zig),
/// .sine is a polynomial, .noise a xorshift32 PRNG. .supersaw is .saw
/// (unison detuning is handled by the voice).
pub fn process_block_n(phase_ptr: *f32, phase_inc: f32, wave: WaveType, out: []f32) void {
    if (wave != .noise) phase_ptr.* = sanitize_phase(phase_ptr.*);
    switch (wave) {
        .saw, .supersaw => {
            var phase = phase_ptr.*;
            const level = select_mip_level(phase_inc);
            for (out) |*sample| {
                sample.* = saw_sample(level, phase);
                phase += phase_inc;
                phase = in_cycle(phase);
            }
            phase_ptr.* = phase;
        },
        .square => {
            var phase = phase_ptr.*;
            const level = select_mip_level(phase_inc);
            for (out) |*sample| {
                sample.* = square_sample(level, phase);
                phase += phase_inc;
                phase = in_cycle(phase);
            }
            phase_ptr.* = phase;
        },
        .triangle => {
            var phase = phase_ptr.*;
            const level = select_mip_level(phase_inc);
            for (out) |*sample| {
                sample.* = triangle_sample(level, phase);
                phase += phase_inc;
                phase = in_cycle(phase);
            }
            phase_ptr.* = phase;
        },
        // A polynomial in f64, four samples at a time (sine_block_n): pure
        // to the rounding of f32, where a table read linearly had -53 dB THD.
        .sine => sine_block_n(phase_ptr, phase_inc, out),
        .noise => {
            osc_sine_noise.noise_block_n(phase_ptr, out);
        },
    }
}

/// As process_block_n, with the increment of every sample scaled by `ramp`:
/// a pitch that moves inside the block (vibrato, pitch wheel). With a ramp
/// of ones it gives what process_block_n gives.
pub fn process_block_ramp_n(phase_ptr: *f32, phase_inc: f32, ramp: []const f32, wave: WaveType, out: []f32) void {
    switch (wave) {
        .noise => osc_sine_noise.noise_block_n(phase_ptr, out),
        inline else => |shape| {
            var phase = sanitize_phase(phase_ptr.*);
            // The level of the highest pitch in the block: nothing folds back
            // on the way. It took the first sample's: a pitch rising in the
            // block (vibrato, the wheel going up) read the rest of it from a
            // table with partials above Nyquist (#538, B15).
            const level = select_mip_level(phase_inc * @max(1.0, std.mem.max(f32, ramp)));
            for (out, ramp) |*sample, scale| {
                sample.* = read_sample(shape, level, phase);
                phase += phase_inc * scale;
                phase = in_cycle(phase);
            }
            phase_ptr.* = phase;
        },
    }
}

/// Legacy: Process exactly BLOCK_SIZE samples (for tests/benchmarks).
pub fn process_block(phase_ptr: *f32, phase_inc: f32, wave: WaveType, out_buf: *[BLOCK_SIZE]f32) void {
    process_block_n(phase_ptr, phase_inc, wave, out_buf);
}

/// Process block with hard sync: master phase drives slave phase resets.
/// Uses MinBLEP for click-free discontinuity correction at sync points.
/// WP-175: Hard Sync with MinBLEP anti-aliasing.
pub fn process_block_sync(
    master_phase_ptr: *f32,
    master_phase_inc: f32,
    slave_phase_ptr: *f32,
    slave_phase_inc: f32,
    wave: WaveType,
    out_buf: *[BLOCK_SIZE]f32,
    blep_state: *blep_mod.BlepState,
) void {
    var master_phase = master_phase_ptr.*;
    var slave_phase = slave_phase_ptr.*;
    const level = select_mip_level(slave_phase_inc);

    for (out_buf) |*sample| {
        master_phase += master_phase_inc;

        if (master_phase >= 1.0) {
            master_phase = in_cycle(master_phase);

            const frac = if (master_phase_inc > 0)
                1.0 - master_phase / master_phase_inc
            else
                0.0;

            const pre_reset_val = read_sample(wave, level, slave_phase);

            slave_phase = master_phase * (slave_phase_inc / @max(master_phase_inc, 1e-10));
            slave_phase = in_cycle(slave_phase);

            const post_reset_val = read_sample(wave, level, slave_phase);

            const step = post_reset_val - pre_reset_val;
            if (@abs(step) > 1e-6) {
                blep_state.insert(@max(0.0, @min(1.0 - 1e-6, frac)), step);
            }
        }

        sample.* = read_sample(wave, level, slave_phase);
        sample.* += blep_state.read();

        slave_phase += slave_phase_inc;
        slave_phase = in_cycle(slave_phase);
    }

    master_phase_ptr.* = master_phase;
    slave_phase_ptr.* = slave_phase;
}

// ── Hard sync of a naive saw or square (#530) ─────────────────────────
//
// Synced, the slave was read from its band-limited table and reset into
// it: the table's edge is a smooth band-limited one and the reset a jump
// in the middle of it, so the step the BLEP was given (post - pre of the
// band-limited values) was not the jump the reset made, and the slave's
// own edges near a reset kept their table shape. The folds lay 33.7 dB
// under the tone (#538 B4). Here the slave is computed naively, and every
// jump of it, its own edges and the resets, gets a minimum-phase step
// (blep.SyncBlep): 57.8 dB in the model, 220 Hz master at 1.5. The
// triangle and the sine the same way, their kinks (the reset's change of
// slope, the triangle's corners) with a minimum-phase ramp; all four read
// SYNC_BLEP_DELAY late, against residuals that late (blep.SyncBlep).

/// The waves the slave is computed naively for under hard sync.
pub const SyncWave = enum { saw, square, triangle, sine };

/// The naive sync wave of an oscillator wave, or null if it has none.
pub fn sync_wave_of(wave: WaveType) ?SyncWave {
    return switch (wave) {
        .saw => .saw,
        .square => .square,
        .triangle => .triangle,
        .sine => .sine,
        else => null,
    };
}

/// The naive slave at phase `p` in [0, 1): a saw from -1 to 1, a square +1
/// on the first half, the triangle and the sine of the tables (0 at 0, 1 at
/// a quarter, -1 at three quarters).
pub inline fn sync_value(w: SyncWave, p: f32) f32 {
    return switch (w) {
        .saw => 2.0 * p - 1.0,
        .square => if (p < 0.5) 1.0 else -1.0,
        .triangle => if (p < 0.25) 4.0 * p else if (p < 0.75) 2.0 - 4.0 * p else 4.0 * p - 4.0,
        .sine => sine_of_phase(p),
    };
}

/// Its slope, per unit of phase.
inline fn sync_slope(w: SyncWave, p: f32) f32 {
    return switch (w) {
        .saw => 2.0,
        .square => 0.0,
        .triangle => if (p < 0.25 or p >= 0.75) 4.0 else -4.0,
        .sine => blk: {
            // 2 pi cos(2 pi p), the sine a quarter on.
            var q = p + 0.25;
            q -= @floor(q);
            break :blk 2.0 * std.math.pi * sine_of_phase(q);
        },
    };
}

/// One sample of the synced slave: the naive wave SYNC_BLEP_DELAY samples
/// late, plus the residuals of its jumps and kinks (blep.SyncBlep, whose
/// residuals are against steps and ramps that late). Read late, the saw
/// needs no correction of its DC (it stood 2 D inc too high when it was
/// read on time), and the kinks of a triangle or sine meet their ramps.
/// Until the delay has passed a reset, the wave is the slave before it.
pub inline fn naive_sync_sample(w: SyncWave, p: f32, inc: f32, b: *blep_mod.SyncBlep) f32 {
    const d = blep_mod.SYNC_BLEP_DELAY;
    // Before the reset for as many reads as its residual has the ideal step
    // ahead, and on that side of each of the slave's own steps
    // (blep.StepSides): asked of the phase a second time, a read came out
    // on the other side now and then, off by the whole step.
    const before_reset = b.reset_reads > 0;
    if (before_reset) b.reset_reads -= 1;
    var late = if (before_reset) b.pre_phase - (d - b.since_reset) * inc else p - d * inc;
    late -= @floor(late);
    if (late >= 1.0) late = 0.0;
    late = b.sides.place(late, if (before_reset) b.wave -% 1 else b.wave);
    return sync_value(w, late) + b.read();
}

/// The jumps and kinks of the naive slave while its phase runs from `from`
/// to `to` (by `inc` a sample, `to` reached `extra` samples before the
/// sample read next), each into `b`.
inline fn naive_sync_edges(w: SyncWave, from: f32, to: f32, inc: f32, extra: f32, b: *blep_mod.SyncBlep) void {
    if (!(inc > 0.0) or !(to > from)) return;
    switch (w) {
        .sine => {},
        .saw, .square => {
            // Every half cycle crossed: a saw jumps at whole ones (1 -> -1),
            // a square at whole ones (-1 -> 1) and halves (1 -> -1).
            // The 1 is added to the whole number: added inside, the last
            // phase under a half was rounded up to it and its edge left out.
            var edge = (@floor(from * 2.0) + 1.0) * 0.5;
            while (edge <= to) : (edge += 0.5) {
                const whole = edge == @floor(edge);
                const jump: f32 = if (w == .square) (if (whole) 2.0 else -2.0) else if (whole) -2.0 else 0.0;
                if (jump != 0.0) {
                    const since = extra + (to - edge) / inc;
                    b.add_step(since, jump);
                    b.sides.expect(blep_mod.StepSides.reads_before(since), !whole, b.wave);
                }
            }
        },
        .triangle => {
            // Its corners at a quarter (slope +4 to -4) and three quarters.
            var corner = (@floor((from - 0.25) * 2.0) + 1.0) * 0.5 + 0.25;
            while (corner <= to) : (corner += 0.5) {
                const top = corner - @floor(corner) < 0.5;
                b.add_ramp(extra + (to - corner) / inc, @as(f32, if (top) -8.0 else 8.0) * inc);
            }
        },
    }
}

/// The phase of the next sample from the slave's phase `p` now, `inc` a
/// sample; `reset_since`, when the master wrapped before the next sample,
/// the samples from its wrap to that sample. Adds the residual of every
/// jump and kink on the way (the reset's own: from the wave at the phase
/// it reached to the wave at 0, value and slope) and returns the next
/// phase in [0, 1).
pub fn naive_sync_advance(w: SyncWave, p: f32, inc: f32, reset_since: ?f32, b: *blep_mod.SyncBlep) f32 {
    var next: f32 = undefined;
    if (reset_since) |since_raw| {
        const since = @max(0.0, @min(1.0, since_raw));
        // The slave runs until the reset, its own jumps on the way.
        const at = p + inc * (1.0 - since);
        naive_sync_edges(w, p, at, inc, since, b);
        const pre = at - @floor(at);
        b.add_step(since, sync_value(w, 0.0) - sync_value(w, pre));
        const kink = (sync_slope(w, 0.0) - sync_slope(w, pre)) * inc;
        if (kink != 0.0) b.add_ramp(since, kink);
        b.since_reset = since;
        b.pre_phase = pre;
        b.reset_reads = blep_mod.StepSides.reads_before(since);
        // What comes from here on is the slave after the reset.
        b.wave +%= 1;
        // And from 0 again until the next sample.
        next = inc * since;
        naive_sync_edges(w, 0.0, next, inc, 0.0, b);
    } else {
        next = p + inc;
        naive_sync_edges(w, p, next, inc, 0.0, b);
        b.since_reset = @min(b.since_reset + 1.0, 1.0e9);
    }
    next = in_cycle(next);
    return if (next >= 1.0 or !(next >= 0.0)) 0.0 else next;
}

/// Naive saw (no anti-aliasing) for benchmark overhead comparison.
pub fn naive_saw_block(phase_ptr: *f32, phase_inc: f32, out_buf: *[BLOCK_SIZE]f32) void {
    var phase = phase_ptr.*;
    for (out_buf) |*sample| {
        sample.* = 2.0 * phase - 1.0;
        phase += phase_inc;
        if (phase >= 1.0) phase -= 1.0;
    }
    phase_ptr.* = phase;
}

// ── Tests ────────────────────────────────────────────────────────────

test "a phase comes back into its cycle by whole turns, to the bit" {
    inline for (.{ f32, f64 }) |T| {
        var phase: T = 0.0;
        while (phase < 40.0) : (phase += 0.000_37) {
            try std.testing.expectEqual(phase - @floor(phase), in_cycle(phase));
        }
        // At the edges: the last number under a turn, the turn, the next.
        for ([_]T{ 1.0, 2.0, 3.0, 64.0 }) |turn| {
            for ([_]T{ std.math.nextAfter(T, turn, 0.0), turn, std.math.nextAfter(T, turn, 100.0) }) |at| {
                try std.testing.expectEqual(at - @floor(at), in_cycle(at));
            }
        }
    }
    // Side by side: none over a turn, some, and some by more than one.
    for (0..4000) |n| {
        var phases: [8]f32 = undefined;
        for (&phases, 0..) |*p, k| p.* = @as(f32, @floatFromInt(n)) * 0.000_83 * @as(f32, @floatFromInt(k + 1));
        const got: [8]f32 = in_cycle_v(8, phases);
        for (phases, got) |p, g| try std.testing.expectEqual(p - @floor(p), g);
    }
}

test "sync: an edge right behind the phase is rounded like any other" {
    // From the last number under an edge, and from one a millionth before it.
    for ([_]struct { SyncWave, f32 }{ .{ .square, 0.5 }, .{ .square, 1.0 }, .{ .saw, 1.0 }, .{ .triangle, 0.25 }, .{ .triangle, 0.75 } }) |case| {
        const wave, const edge = case;
        var sums: [2]f64 = @splat(0.0);
        for (&sums, [_]f32{ std.math.nextAfter(f32, edge, 0.0), edge - 1.0e-6 }) |*sum, from| {
            var b: blep_mod.SyncBlep = .{};
            _ = naive_sync_advance(wave, from, 0.05, null, &b);
            for (b.residual) |x| sum.* += @abs(x);
        }
        try std.testing.expect(sums[1] > 0.1);
        try std.testing.expectApproxEqRel(sums[1], sums[0], 1.0e-3);
    }
}

test "saw produces 128 finite samples" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase, phase_inc, .saw, &buf);
    for (buf) |sample| {
        try std.testing.expect(!std.math.isNan(sample));
        try std.testing.expect(!std.math.isInf(sample));
    }
}

/// The peak and the RMS of the band-limited series that level `level` of
/// the tables holds: what a read of it is to give (#530: no taper, so the
/// peak is the series' own Gibbs overshoot, 9 % of the jump of a saw or a
/// square over its end).
fn series_of(wave: mip.Wave, level: usize) struct { peak: f64, rms: f64 } {
    const h = mip.LEVEL_OF[level].harmonics;
    var power: f64 = 0.0;
    for (1..h + 1) |k| power += 0.5 * mip.amplitude(wave, k) * mip.amplitude(wave, k);
    var peak: f64 = 0.0;
    const points = 8192;
    for (0..points) |i| {
        const x = @as(f64, @floatFromInt(i)) / points;
        var y: f64 = 0.0;
        for (1..h + 1) |k| y += mip.amplitude(wave, k) * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(k)) * x);
        peak = @max(peak, @abs(y));
    }
    return .{ .peak = peak, .rms = @sqrt(power) };
}

test "saw output range: within the peak of its band-limited series (#530)" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    const ideal = series_of(.saw, select_mip_level(phase_inc));
    // The Gibbs overshoot of a jump of 2: the peak of the series lies near 1.18.
    try std.testing.expect(ideal.peak > 1.15 and ideal.peak < 1.19);
    var buf: [BLOCK_SIZE]f32 = undefined;
    var highest: f64 = 0.0;
    for (0..100) |_| {
        process_block(&phase, phase_inc, .saw, &buf);
        for (buf) |sample| highest = @max(highest, @abs(@as(f64, sample)));
    }
    try std.testing.expect(highest <= ideal.peak + 1e-4);
    try std.testing.expect(highest > 1.05);
}

test "phase wrapping stays in [0, 1)" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    // Run enough blocks to wrap phase many times
    for (0..200) |_| {
        process_block(&phase, phase_inc, .saw, &buf);
        try std.testing.expect(phase >= 0.0);
        try std.testing.expect(phase < 1.0);
    }
}

test "phase wrapping at high frequency" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 15000.0 / 44100.0; // ~0.34
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (0..100) |_| {
        process_block(&phase, phase_inc, .saw, &buf);
        try std.testing.expect(phase >= 0.0);
        try std.testing.expect(phase < 1.0);
    }
}

test "all wave types produce non-silence output" {
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    const all_types = [_]WaveType{ .sine, .saw, .square, .triangle, .noise, .supersaw };
    for (all_types) |wt| {
        var phase: f32 = 0.0;
        @memset(&buf, 0.0);
        process_block(&phase, phase_inc, wt, &buf);
        var has_nonzero = false;
        for (buf) |sample| {
            if (sample != 0.0) {
                has_nonzero = true;
                break;
            }
        }
        try std.testing.expect(has_nonzero);
    }
}

test "WaveType has 6 variants" {
    const fields = @typeInfo(WaveType).@"enum".fields;
    try std.testing.expectEqual(@as(usize, 6), fields.len);
}

test "mip level selection: the richest level whose harmonics stay below half the sample rate (#530)" {
    // Low frequency: level 0, all 1024 harmonics.
    try std.testing.expectEqual(@as(usize, 0), select_mip_level(20.0 / 44100.0));
    // A level every quarter octave: 4 ceil(log2(2048 inc)).
    try std.testing.expectEqual(@as(usize, 18), select_mip_level(440.0 / 44100.0));
    try std.testing.expectEqual(@as(usize, 23), select_mip_level(1000.0 / 44100.0));
    // Above half the sample rate the silent level.
    try std.testing.expectEqual(MIP_LEVELS - 1, select_mip_level(0.6));
    try std.testing.expectEqual(@as(usize, 0), mip.LEVEL_OF[MIP_LEVELS - 1].harmonics);
}

// ── Square Tests (WP-014) ────────────────────────────────────────────

test "square produces 128 finite samples" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase, phase_inc, .square, &buf);
    for (buf) |sample| {
        try std.testing.expect(!std.math.isNan(sample));
        try std.testing.expect(!std.math.isInf(sample));
    }
}

test "square oscillates between +1 and -1, within the peak of its band-limited series (#530)" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    const ideal = series_of(.square, select_mip_level(phase_inc));
    var buf: [BLOCK_SIZE]f32 = undefined;
    var has_positive = false;
    var has_negative = false;
    for (0..100) |_| {
        process_block(&phase, phase_inc, .square, &buf);
        for (buf) |sample| {
            try std.testing.expect(@abs(@as(f64, sample)) <= ideal.peak + 1e-4);
            if (sample > 0.5) has_positive = true;
            if (sample < -0.5) has_negative = true;
        }
    }
    try std.testing.expect(has_positive);
    try std.testing.expect(has_negative);
}

test "square at different frequencies produces finite output" {
    const freqs = [_]f32{ 20.0, 100.0, 440.0, 1000.0, 5000.0, 15000.0 };
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (freqs) |freq| {
        var phase: f32 = 0.0;
        const phase_inc = freq / 44100.0;
        for (0..10) |_| {
            process_block(&phase, phase_inc, .square, &buf);
            for (buf) |sample| {
                try std.testing.expect(!std.math.isNan(sample));
                try std.testing.expect(!std.math.isInf(sample));
                try std.testing.expect(sample >= -1.3 and sample <= 1.3);
            }
        }
    }
}

// ── Triangle Tests (WP-014) ──────────────────────────────────────────

test "triangle produces 128 finite samples" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase, phase_inc, .triangle, &buf);
    for (buf) |sample| {
        try std.testing.expect(!std.math.isNan(sample));
        try std.testing.expect(!std.math.isInf(sample));
    }
}

test "triangle smooth and bounded" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    var has_positive = false;
    var has_negative = false;
    for (0..100) |_| {
        process_block(&phase, phase_inc, .triangle, &buf);
        for (buf) |sample| {
            // Triangle is continuous — minimal Gibbs, tighter bounds
            try std.testing.expect(sample >= -1.1);
            try std.testing.expect(sample <= 1.1);
            if (sample > 0.5) has_positive = true;
            if (sample < -0.5) has_negative = true;
        }
    }
    try std.testing.expect(has_positive);
    try std.testing.expect(has_negative);
}

test "triangle at different frequencies produces finite output" {
    const freqs = [_]f32{ 20.0, 100.0, 440.0, 1000.0, 5000.0, 15000.0 };
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (freqs) |freq| {
        var phase: f32 = 0.0;
        const phase_inc = freq / 44100.0;
        for (0..10) |_| {
            process_block(&phase, phase_inc, .triangle, &buf);
            for (buf) |sample| {
                try std.testing.expect(!std.math.isNan(sample));
                try std.testing.expect(!std.math.isInf(sample));
                try std.testing.expect(sample >= -1.1 and sample <= 1.1);
            }
        }
    }
}

// ── Saw Frequency Tests ──────────────────────────────────────────────

test "saw at different frequencies produces finite output" {
    const freqs = [_]f32{ 20.0, 100.0, 440.0, 1000.0, 5000.0, 15000.0 };
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (freqs) |freq| {
        var phase: f32 = 0.0;
        const phase_inc = freq / 44100.0;
        for (0..10) |_| {
            process_block(&phase, phase_inc, .saw, &buf);
            for (buf) |sample| {
                try std.testing.expect(!std.math.isNan(sample));
                try std.testing.expect(!std.math.isInf(sample));
                try std.testing.expect(sample >= -1.2 and sample <= 1.2);
            }
        }
    }
}

// ── Sine Tests (WP-015) ─────────────────────────────────────────────

test "sine periodic 440Hz" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase, phase_inc, .sine, &buf);
    for (buf) |sample| {
        try std.testing.expect(!std.math.isNan(sample));
        try std.testing.expect(!std.math.isInf(sample));
        try std.testing.expect(sample >= -1.0 and sample <= 1.0);
    }
    // Sine must oscillate — check positive and negative values exist
    var has_pos = false;
    var has_neg = false;
    for (0..200) |_| {
        process_block(&phase, phase_inc, .sine, &buf);
        for (buf) |sample| {
            if (sample > 0.1) has_pos = true;
            if (sample < -0.1) has_neg = true;
        }
    }
    try std.testing.expect(has_pos);
    try std.testing.expect(has_neg);
}

test "sine at different frequencies" {
    const freqs = [_]f32{ 20.0, 100.0, 440.0, 1000.0, 5000.0, 15000.0 };
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (freqs) |freq| {
        var phase: f32 = 0.0;
        const phase_inc = freq / 44100.0;
        for (0..10) |_| {
            process_block(&phase, phase_inc, .sine, &buf);
            for (buf) |sample| {
                try std.testing.expect(!std.math.isNan(sample));
                try std.testing.expect(!std.math.isInf(sample));
                try std.testing.expect(sample >= -1.0 and sample <= 1.0);
            }
        }
    }
}

// ── Noise Tests (WP-015) ────────────────────────────────────────────

test "noise varies and bounded" {
    var phase: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase, phase_inc, .noise, &buf);

    // All values bounded
    for (buf) |sample| {
        try std.testing.expect(sample >= -1.0 and sample <= 1.0);
        try std.testing.expect(!std.math.isNan(sample));
    }
    // Not constant (min != max)
    var min_val: f32 = buf[0];
    var max_val: f32 = buf[0];
    for (buf) |sample| {
        if (sample < min_val) min_val = sample;
        if (sample > max_val) max_val = sample;
    }
    try std.testing.expect(min_val != max_val);
}

// ── SuperSaw Tests (WP-015) ─────────────────────────────────────────

test "supersaw equals saw" {
    var phase_saw: f32 = 0.0;
    var phase_ssaw: f32 = 0.0;
    const phase_inc: f32 = 440.0 / 44100.0;
    var buf_saw: [BLOCK_SIZE]f32 = undefined;
    var buf_ssaw: [BLOCK_SIZE]f32 = undefined;
    process_block(&phase_saw, phase_inc, .saw, &buf_saw);
    process_block(&phase_ssaw, phase_inc, .supersaw, &buf_ssaw);
    for (buf_saw, buf_ssaw) |saw, ssaw| {
        try std.testing.expectEqual(saw, ssaw);
    }
    try std.testing.expectEqual(phase_saw, phase_ssaw);
}

// ═══════════════════════════════════════════════════════════════════════
// DIGITAL QUALITY TESTS — FFT-basiert, kein Analog-Pfad
// Messen direkt auf den DSP-Buffern: THD, Aliasing, Harmonische
// ═══════════════════════════════════════════════════════════════════════

const FFT_SIZE: usize = 8192;

/// DFT magnitude at a specific frequency bin with Hanning window.
/// Windowing eliminates spectral leakage from non-integer period counts,
/// which otherwise creates phantom harmonics at -50dB (masking real THD).
fn dft_magnitude_at_bin(buf: []const f32, bin: usize) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    const n_f: f64 = @floatFromInt(buf.len);
    var win_sum: f64 = 0;
    for (buf, 0..) |sample, i| {
        const i_f: f64 = @floatFromInt(i);
        // Hanning window: 0.5 * (1 - cos(2*pi*i/N))
        const w = 0.5 * (1.0 - @cos(2.0 * std.math.pi * i_f / n_f));
        win_sum += w;
        const windowed = @as(f64, sample) * w;
        const angle = 2.0 * std.math.pi * @as(f64, @floatFromInt(bin * i)) / n_f;
        re += windowed * @cos(angle);
        im -= windowed * @sin(angle);
    }
    // Normalize by window sum (not N) for correct amplitude
    return @sqrt(re * re + im * im) * 2.0 / win_sum;
}

/// RMS of a buffer
fn buf_rms(buf: []const f32) f64 {
    var sum: f64 = 0;
    for (buf) |s| sum += @as(f64, s) * @as(f64, s);
    return @sqrt(sum / @as(f64, @floatFromInt(buf.len)));
}

/// Generate N samples at given frequency, return in caller-provided buffer
fn generate_samples(wave: WaveType, freq: f32, sr: f32, out: []f32) void {
    var phase: f32 = 0.0;
    const phase_inc = freq / sr;
    // Process in BLOCK_SIZE chunks
    var offset: usize = 0;
    while (offset < out.len) {
        const remaining = out.len - offset;
        const chunk = @min(remaining, BLOCK_SIZE);
        process_block_n(&phase, phase_inc, wave, out[offset..][0..chunk]);
        offset += chunk;
    }
}

test "DIGITAL Q1: saw aliasing rejection at multiple frequencies" {
    const sr: f32 = 48000.0;
    var buf: [FFT_SIZE]f32 = undefined;

    // Test frequencies: C4=262, C5=523, C6=1047, A6=1760, A7=3520
    const test_freqs = [_]f32{ 261.63, 523.25, 1046.5, 1760.0, 3520.0 };
    const freq_names = [_][]const u8{ "C4", "C5", "C6", "A6", "A7" };

    for (test_freqs, freq_names) |freq, name| {
        generate_samples(.saw, freq, sr, &buf);

        // Find fundamental magnitude
        const fund_bin: usize = @intFromFloat(@round(@as(f64, freq) * @as(f64, @floatFromInt(FFT_SIZE)) / @as(f64, sr)));
        const fund_mag = dft_magnitude_at_bin(&buf, fund_bin);

        // Check for aliased content: harmonics that fold back from above Nyquist
        const nyquist = sr / 2.0;
        const max_harmonic: usize = @intFromFloat(@floor(@as(f64, nyquist) / @as(f64, freq)));
        var worst_alias_dB: f64 = -200.0;

        for (max_harmonic + 1..max_harmonic + 15) |h| {
            const h_freq = @as(f64, freq) * @as(f64, @floatFromInt(h));
            const alias_freq = @as(f64, sr) - h_freq;
            if (alias_freq < 20.0 or alias_freq >= @as(f64, nyquist)) continue;
            const alias_bin: usize = @intFromFloat(@round(alias_freq * @as(f64, @floatFromInt(FFT_SIZE)) / @as(f64, sr)));
            if (alias_bin >= FFT_SIZE / 2) continue;
            const alias_mag = dft_magnitude_at_bin(&buf, alias_bin);
            const alias_dB = if (alias_mag > 1e-20 and fund_mag > 1e-20)
                20.0 * @log10(alias_mag / fund_mag)
            else
                -200.0;
            if (alias_dB > worst_alias_dB) worst_alias_dB = alias_dB;
        }

        // Print result for debugging (shows in test output on failure)
        if (worst_alias_dB > -60.0) {
            std.debug.print("DIGITAL SAW {s} ({d:.0}Hz): alias = {d:.1}dB (WANT < -60dB)\n", .{ name, freq, worst_alias_dB });
        }

        // REQUIREMENT: alias rejection must be better than -60dB digitally
        // (without UR22 in the path, BL-WT should achieve much better)
        try std.testing.expect(worst_alias_dB < -60.0);
    }
}

test "DIGITAL Q2: saw harmonic accuracy (1/k series)" {
    const sr: f32 = 48000.0;
    var buf: [FFT_SIZE]f32 = undefined;
    generate_samples(.saw, 261.63, sr, &buf); // C4

    const fund_bin: usize = @intFromFloat(@round(261.63 * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
    const fund_mag = dft_magnitude_at_bin(&buf, fund_bin);

    // Check first 10 harmonics match 1/k within 1.0 dB
    for (2..12) |k| {
        const h_freq = 261.63 * @as(f32, @floatFromInt(k));
        if (h_freq >= 24000.0) break;
        const h_bin: usize = @intFromFloat(@round(@as(f64, h_freq) * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
        const h_mag = dft_magnitude_at_bin(&buf, h_bin);
        const measured_dB = 20.0 * @log10(h_mag / fund_mag);
        const ideal_dB = -20.0 * @log10(@as(f64, @floatFromInt(k)));
        const delta = @abs(measured_dB - ideal_dB);

        if (delta > 1.0) {
            std.debug.print("SAW H{d}: measured={d:.1}dB ideal={d:.1}dB delta={d:.2}dB\n", .{ k, measured_dB, ideal_dB, delta });
        }
        // Hermite interpolation causes ~0.5dB roll-off at high harmonics
        // Allow 1.5dB tolerance (was 0.5dB measured through UR22)
        try std.testing.expect(delta < 1.5);
    }
}

test "DIGITAL Q3: square has only odd harmonics" {
    const sr: f32 = 48000.0;
    var buf: [FFT_SIZE]f32 = undefined;
    generate_samples(.square, 261.63, sr, &buf);

    const fund_bin: usize = @intFromFloat(@round(261.63 * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
    const fund_mag = dft_magnitude_at_bin(&buf, fund_bin);

    // Even harmonics should be > 80dB below fundamental
    for (1..10) |i| {
        const k = i * 2; // even: 2, 4, 6, 8, ...
        const h_freq = 261.63 * @as(f32, @floatFromInt(k));
        if (h_freq >= 24000.0) break;
        const h_bin: usize = @intFromFloat(@round(@as(f64, h_freq) * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
        const h_mag = dft_magnitude_at_bin(&buf, h_bin);
        const even_dB = 20.0 * @log10(@max(h_mag, 1e-20) / fund_mag);

        if (even_dB > -80.0) {
            std.debug.print("SQUARE even H{d}: {d:.1}dB (WANT < -80dB)\n", .{ k, even_dB });
        }
        try std.testing.expect(even_dB < -80.0);
    }
}

test "DIGITAL Q4: sine THD (purity)" {
    const sr: f32 = 48000.0;
    var buf: [FFT_SIZE]f32 = undefined;
    generate_samples(.sine, 440.0, sr, &buf);

    const fund_bin: usize = @intFromFloat(@round(440.0 * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
    const fund_mag = dft_magnitude_at_bin(&buf, fund_bin);

    // Sum of all harmonic power (H2-H20)
    var harmonic_power: f64 = 0;
    for (2..21) |k| {
        const h_freq = 440.0 * @as(f32, @floatFromInt(k));
        if (h_freq >= 24000.0) break;
        const h_bin: usize = @intFromFloat(@round(@as(f64, h_freq) * @as(f64, @floatFromInt(FFT_SIZE)) / 48000.0));
        const h_mag = dft_magnitude_at_bin(&buf, h_bin);
        harmonic_power += h_mag * h_mag;
    }
    const thd_dB = 10.0 * @log10(@max(harmonic_power, 1e-30) / (fund_mag * fund_mag));

    if (thd_dB > -80.0) {
        std.debug.print("SINE THD: {d:.1}dB (WANT < -80dB)\n", .{thd_dB});
    }
    // Digital sine should be extremely pure — LUT + interpolation
    try std.testing.expect(thd_dB < -80.0);
}

test "DIGITAL Q5: peak, RMS and crest factor are those of the band-limited series (#530)" {
    const sr: f32 = 48000.0;
    var buf: [FFT_SIZE]f32 = undefined;
    const waves = [_]struct { wave: WaveType, table: mip.Wave }{
        .{ .wave = .saw, .table = .saw },
        .{ .wave = .square, .table = .square },
        .{ .wave = .triangle, .table = .triangle },
    };
    for (waves) |w| {
        generate_samples(w.wave, 261.63, sr, &buf);
        var peak: f64 = 0;
        for (buf) |s| peak = @max(peak, @abs(@as(f64, s)));
        const rms = buf_rms(&buf);
        const ideal = series_of(w.table, select_mip_level(261.63 / sr));
        std.debug.print("CREST {s}: {d:.4} (series {d:.4}), peak {d:.4} ({d:.4}), RMS {d:.5} ({d:.5})\n", .{ @tagName(w.wave), peak / rms, ideal.peak / ideal.rms, peak, ideal.peak, rms, ideal.rms });
        // The samples stay within the series' peak and come within 2 % of it
        // (they fall between its maxima); the RMS is the series'.
        try std.testing.expect(peak <= ideal.peak + 1e-4);
        try std.testing.expect(peak > 0.98 * ideal.peak);
        try std.testing.expect(@abs(rms / ideal.rms - 1.0) < 0.002);
    }
}

// ── Hard Sync Tests (WP-175) ───────────────────────────────────────

test "sync: saw produces finite output at ratio 2:1" {
    const SR: f32 = 48000.0;
    const master_freq: f32 = 220.0;
    const slave_freq: f32 = 440.0; // 2:1 ratio
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..100) |_| {
        process_block_sync(&master_phase, master_freq / SR, &slave_phase, slave_freq / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s));
            try std.testing.expect(!std.math.isInf(s));
            try std.testing.expect(s >= -1.3 and s <= 1.3);
        }
    }
}

test "sync: square produces finite output" {
    const SR: f32 = 48000.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..100) |_| {
        process_block_sync(&master_phase, 220.0 / SR, &slave_phase, 660.0 / SR, .square, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s));
            try std.testing.expect(!std.math.isInf(s));
        }
    }
}

test "sync: triangle produces finite output" {
    const SR: f32 = 48000.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..100) |_| {
        process_block_sync(&master_phase, 220.0 / SR, &slave_phase, 660.0 / SR, .triangle, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s));
            try std.testing.expect(!std.math.isInf(s));
        }
    }
}

test "sync: sine produces finite output (AC-SYNC-4)" {
    // Sine-sync creates "discontinuities of infinite order" —
    // must be tested separately from saw/square.
    const SR: f32 = 48000.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..100) |_| {
        process_block_sync(&master_phase, 220.0 / SR, &slave_phase, 660.0 / SR, .sine, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s));
            try std.testing.expect(!std.math.isInf(s));
        }
    }
}

test "sync: slave resets at master wrap (AC-SYNC-1)" {
    // With slave_freq = 3 × master_freq, slave completes 3 cycles per master cycle.
    // After one master cycle, slave should be near phase 0 (sync reset).
    const SR: f32 = 48000.0;
    const master_freq: f32 = 100.0;
    const slave_freq: f32 = 300.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    // Run enough blocks for master to complete several cycles
    var has_nonzero = false;
    for (0..50) |_| {
        process_block_sync(&master_phase, master_freq / SR, &slave_phase, slave_freq / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            if (@abs(s) > 0.01) has_nonzero = true;
        }
    }
    // Must produce actual output (not silence)
    try std.testing.expect(has_nonzero);
    // Phase should be valid
    try std.testing.expect(master_phase >= 0.0 and master_phase < 1.0);
    try std.testing.expect(slave_phase >= 0.0 and slave_phase < 1.0);
}

test "ramp: a pitch rising in the block is read from the table of its highest pitch (#538, B15)" {
    // From the pitch of the first sample up an octave within the block.
    const inc: f32 = 1500.0 / 48000.0;
    var ramp: [BLOCK_SIZE]f32 = undefined;
    for (&ramp, 0..) |*r, i| r.* = 1.0 + @as(f32, @floatFromInt(i)) / @as(f32, BLOCK_SIZE - 1);
    var phase: f32 = 0.0;
    var out: [BLOCK_SIZE]f32 = undefined;
    process_block_ramp_n(&phase, inc, &ramp, .saw, &out);
    // What the table of the top of the block gives, sample by sample.
    const level = select_mip_level(inc * 2.0);
    try std.testing.expect(level != select_mip_level(inc));
    var p: f32 = 0.0;
    for (out, ramp) |o, r| {
        try std.testing.expectEqual(read_sample(.saw, level, p), o);
        p += inc * r;
        if (p >= 1.0) p -= 1.0;
    }
}

test "sync: extreme ratio 7:1 stable (AC-SYNC-6)" {
    const SR: f32 = 48000.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..200) |_| {
        process_block_sync(&master_phase, 100.0 / SR, &slave_phase, 700.0 / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s) and !std.math.isInf(s));
        }
    }
}

test "sync: extreme ratio 11:1 stable (AC-SYNC-6)" {
    const SR: f32 = 48000.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..200) |_| {
        process_block_sync(&master_phase, 100.0 / SR, &slave_phase, 1100.0 / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s) and !std.math.isInf(s));
        }
    }
}

test "sync: sweep ratio stable (AC-SYNC-6)" {
    // Sweep slave frequency from 1:1 to 4:1 — must stay finite
    const SR: f32 = 48000.0;
    const master_freq: f32 = 220.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;

    for (0..200) |i| {
        const ratio: f32 = 1.0 + @as(f32, @floatFromInt(i)) / 200.0 * 3.0; // 1→4
        const slave_freq = master_freq * ratio;
        process_block_sync(&master_phase, master_freq / SR, &slave_phase, slave_freq / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            try std.testing.expect(!std.math.isNan(s) and !std.math.isInf(s));
        }
    }
}

test "sync: MinBLEP reduces HF energy vs naive sync (AC-SYNC-1, AC-SYNC-2)" {
    // Compare synced output WITH MinBLEP vs WITHOUT (naive phase reset).
    // MinBLEP should reduce HF energy (sum of squared first-differences).
    const SR: f32 = 48000.0;
    const master_freq: f32 = 220.0;
    const slave_freq: f32 = 550.0; // 2.5:1 — non-integer ratio for worst case
    const N = 4096;

    var synced_buf: [N]f32 = undefined;
    var naive_buf: [N]f32 = undefined;

    // With MinBLEP
    {
        var mp: f32 = 0.0;
        var sp: f32 = 0.0;
        var bs = blep_mod.BlepState{};
        var block: [BLOCK_SIZE]f32 = undefined;
        var idx: usize = 0;
        while (idx < N) {
            process_block_sync(&mp, master_freq / SR, &sp, slave_freq / SR, .saw, &block, &bs);
            const rem = @min(BLOCK_SIZE, N - idx);
            @memcpy(synced_buf[idx..][0..rem], block[0..rem]);
            idx += rem;
        }
    }

    // Naive: BL-WT saw with manual phase reset (no MinBLEP)
    {
        var mp: f32 = 0.0;
        var sp: f32 = 0.0;
        const level = select_mip_level(slave_freq / SR);
        for (0..N) |i| {
            mp += master_freq / SR;
            sp += slave_freq / SR;
            if (sp >= 1.0) sp -= 1.0;
            if (mp >= 1.0) {
                mp -= 1.0;
                sp = 0.0; // Naive reset — no MinBLEP
            }
            naive_buf[i] = saw_sample(level, sp);
        }
    }

    // Sum of squared first-differences (HF proxy)
    var synced_hf: f64 = 0.0;
    var naive_hf: f64 = 0.0;
    for (1..N) |i| {
        const sd = @as(f64, synced_buf[i]) - @as(f64, synced_buf[i - 1]);
        const nd = @as(f64, naive_buf[i]) - @as(f64, naive_buf[i - 1]);
        synced_hf += sd * sd;
        naive_hf += nd * nd;
    }

    // MinBLEP version should have less HF energy
    try std.testing.expect(synced_hf > 0.0);
    try std.testing.expect(naive_hf > 0.0);
    try std.testing.expect(synced_hf < naive_hf);
}

test "sync: formant shift with ratio (AC-SYNC-5)" {
    // Higher sync ratio → higher spectral centroid.
    // Use zero-crossing rate (ZCR) as FFT-free proxy for brightness.
    const SR: f32 = 48000.0;
    const master_freq: f32 = 220.0;
    const N = 4096;

    var zcr_low: usize = 0;
    var zcr_high: usize = 0;

    // Ratio 1.5:1 (low formant)
    {
        var mp: f32 = 0.0;
        var sp: f32 = 0.0;
        var bs = blep_mod.BlepState{};
        var block: [BLOCK_SIZE]f32 = undefined;
        var prev: f32 = 0.0;
        var count: usize = 0;
        var idx: usize = 0;
        while (idx < N) {
            process_block_sync(&mp, master_freq / SR, &sp, master_freq * 1.5 / SR, .saw, &block, &bs);
            for (block[0..@min(BLOCK_SIZE, N - idx)]) |s| {
                if ((prev >= 0.0 and s < 0.0) or (prev < 0.0 and s >= 0.0)) count += 1;
                prev = s;
            }
            idx += BLOCK_SIZE;
        }
        zcr_low = count;
    }

    // Ratio 4:1 (high formant)
    {
        var mp: f32 = 0.0;
        var sp: f32 = 0.0;
        var bs = blep_mod.BlepState{};
        var block: [BLOCK_SIZE]f32 = undefined;
        var prev: f32 = 0.0;
        var count: usize = 0;
        var idx: usize = 0;
        while (idx < N) {
            process_block_sync(&mp, master_freq / SR, &sp, master_freq * 4.0 / SR, .saw, &block, &bs);
            for (block[0..@min(BLOCK_SIZE, N - idx)]) |s| {
                if ((prev >= 0.0 and s < 0.0) or (prev < 0.0 and s >= 0.0)) count += 1;
                prev = s;
            }
            idx += BLOCK_SIZE;
        }
        zcr_high = count;
    }

    // Higher ratio should produce more zero crossings (brighter = higher formant)
    try std.testing.expect(zcr_high > zcr_low);
}

test "sync: sweep click detection (AC-SYNC-3)" {
    // Sweep ratio from 1:1 to 4:1 and check max sample-to-sample jump.
    // With MinBLEP, there should be no extreme discontinuities.
    const SR: f32 = 48000.0;
    const master_freq: f32 = 220.0;
    var master_phase: f32 = 0.0;
    var slave_phase: f32 = 0.0;
    var blep_state = blep_mod.BlepState{};
    var buf: [BLOCK_SIZE]f32 = undefined;
    var prev_sample: f32 = 0.0;
    var max_jump: f32 = 0.0;

    for (0..200) |i| {
        const ratio: f32 = 1.0 + @as(f32, @floatFromInt(i)) / 200.0 * 3.0;
        const slave_freq = master_freq * ratio;
        process_block_sync(&master_phase, master_freq / SR, &slave_phase, slave_freq / SR, .saw, &buf, &blep_state);
        for (buf) |s| {
            const jump = @abs(s - prev_sample);
            if (jump > max_jump) max_jump = jump;
            prev_sample = s;
        }
    }

    // Verify max_jump is finite and bounded. With MinBLEP, the
    // discontinuity is distributed over 16 samples but at extreme
    // ratios the step can still be large (saw range is 2.0). The key
    // verification is that the output remains finite and bounded.
    try std.testing.expect(!std.math.isNan(max_jump));
    try std.testing.expect(max_jump < 2.5); // bounded (saw + Gibbs)
}

test "sanitize_phase keeps valid phases and resets everything else" {
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(0.0));
    try std.testing.expectEqual(@as(f32, 0.75), sanitize_phase(0.75));
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(1.0));
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(-0.25));
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(std.math.nan(f32)));
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 0.0), sanitize_phase(3.0e30));
}

test "sanitize_phase: pitched block after noise state in the phase slot stays finite" {
    // The noise waveform stores its xorshift state in the phase slot.
    const prng_states = [_]u32{ 0x7FC00001, 0xFF800000, 0x7F800000, 0x12345678, 0xDEADBEEF, 0xC2000000 };
    for (prng_states) |state| {
        inline for (.{ WaveType.saw, WaveType.square, WaveType.triangle, WaveType.sine }) |wave| {
            var phase: f32 = @bitCast(state);
            var out: [BLOCK_SIZE]f32 = undefined;
            process_block_n(&phase, 440.0 / 44100.0, wave, &out);
            for (out) |sample| try std.testing.expect(std.math.isFinite(sample));
            try std.testing.expect(phase >= 0.0 and phase < 1.0);
        }
    }
}

test "oscillator: read_sample_v gives lane by lane what read_sample gives (#544)" {
    init_tables();
    const N = 8;
    var worst: f32 = 0.0;
    for ([_]WaveType{ .saw, .square, .triangle }) |wave| {
        var i: usize = 0;
        while (i < 8000) : (i += N) {
            var ph: [N]f32 = undefined;
            var lv: [N]usize = undefined;
            for (0..N) |l| {
                ph[l] = @as(f32, @floatFromInt(i + l)) / 8000.0;
                lv[l] = (i / N + l) % MIP_LEVELS;
            }
            const got: [N]f32 = read_sample_v(N, wave, &lv, ph);
            for (0..N) |l| worst = @max(worst, @abs(got[l] - read_sample(wave, lv[l], ph[l])));
        }
    }
    try std.testing.expect(worst < 1e-6);
}

test "sine: within the rounding of f32 of the true sine at any phase and step, and a block split in two goes on where it was (#538 B14)" {
    var worst: f64 = 0.0;
    var prng = std.Random.DefaultPrng.init(0x538);
    const rnd = prng.random();
    var buf: [BLOCK_SIZE]f32 = undefined;
    for (0..400) |round| {
        var phase: f32 = rnd.float(f32);
        const start = phase;
        // Slow and fast, past half a period a sample, backwards (through-zero FM).
        const inc: f32 = switch (round % 4) {
            0 => rnd.float(f32) * 0.001,
            1 => rnd.float(f32) * 0.5,
            2 => 0.5 + rnd.float(f32) * 2.0,
            else => -rnd.float(f32) * 0.3,
        };
        process_block_n(&phase, inc, .sine, &buf);
        for (buf, 0..) |y, i| {
            const p = @as(f64, start) + @as(f64, @floatFromInt(i)) * @as(f64, inc);
            worst = @max(worst, @abs(@as(f64, y) - @sin(2.0 * std.math.pi * p)));
        }
        try std.testing.expect(phase >= 0.0 and phase < 1.0);
    }
    std.debug.print("\n[#538 B14] sine: largest error {e} against sin in f64\n", .{worst});
    try std.testing.expect(worst < 1.2e-7);

    // Two parts of a block in a row are the whole block, to the phase kept in f32.
    var whole: [BLOCK_SIZE]f32 = undefined;
    var parts: [BLOCK_SIZE]f32 = undefined;
    var a: f32 = 0.123;
    var b: f32 = 0.123;
    process_block_n(&a, 0.0137, .sine, &whole);
    process_block_n(&b, 0.0137, .sine, parts[0..37]);
    process_block_n(&b, 0.0137, .sine, parts[37..]);
    for (whole, parts) |w, q| try std.testing.expectApproxEqAbs(w, q, 1e-6);
    try std.testing.expectApproxEqAbs(a, b, 1e-6);
    // The sample at a time of sync and ramps is the same sine.
    for ([_]f32{ 0.0, 0.1, 0.25, 0.49, 0.5, 0.75, 0.999 }) |p| {
        try std.testing.expectApproxEqAbs(@sin(2.0 * std.math.pi * @as(f64, p)), @as(f64, sine_of_phase(p)), 1.2e-7);
    }
}

/// In place, radix 2; `re.len` a power of two. For the tests.
fn test_fft(re: []f64, im: []f64) void {
    const n = re.len;
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const ang = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        var i: usize = 0;
        while (i < n) : (i += len) {
            for (0..len / 2) |k| {
                const a = ang * @as(f64, @floatFromInt(k));
                const wr = @cos(a);
                const wi = @sin(a);
                const xr = re[i + k + len / 2] * wr - im[i + k + len / 2] * wi;
                const xi = re[i + k + len / 2] * wi + im[i + k + len / 2] * wr;
                re[i + k + len / 2] = re[i + k] - xr;
                im[i + k + len / 2] = im[i + k] - xi;
                re[i + k] += xr;
                im[i + k] += xi;
            }
        }
    }
}

/// The power off the harmonics of `f0` (more than 4 bins away) against
/// all, in dB, under a Blackman-Harris window (#538 B4's measure).
fn folds_db(sig: []const f32, f0: f64, sr: f64) !f64 {
    const alloc = std.testing.allocator;
    const n = sig.len;
    const re = try alloc.alloc(f64, n);
    defer alloc.free(re);
    const im = try alloc.alloc(f64, n);
    defer alloc.free(im);
    for (sig, re, im, 0..) |v, *r, *q, i| {
        const x = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n - 1));
        const w = 0.35875 - 0.48829 * @cos(2.0 * std.math.pi * x) + 0.14128 * @cos(4.0 * std.math.pi * x) - 0.01168 * @cos(6.0 * std.math.pi * x);
        r.* = v * w;
        q.* = 0.0;
    }
    test_fft(re, im);
    const per_harmonic = f0 * @as(f64, @floatFromInt(n)) / sr;
    var off: f64 = 0.0;
    var all: f64 = 0.0;
    for (1..n / 2 + 1) |k| {
        const power = re[k] * re[k] + im[k] * im[k];
        all += power;
        const kf: f64 = @floatFromInt(k);
        if (@abs(kf - @round(kf / per_harmonic) * per_harmonic) > 4.0) off += power;
    }
    return 10.0 * @log10(off / all);
}

/// The table wave of a sync wave, for comparisons.
fn table_wave(w: SyncWave) WaveType {
    return switch (w) {
        .saw => .saw,
        .square => .square,
        .triangle => .triangle,
        .sine => .sine,
    };
}

test "hard sync: saw, square, triangle and sine, naive with minimum-phase steps and ramps read a delay late, fold 55 dB under the tone (#530)" {
    const sr: f64 = 48000.0;
    const master_inc: f32 = @floatCast(220.0 / sr);
    const n: usize = 32768;
    const alloc = std.testing.allocator;
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for ([_]SyncWave{ .saw, .square, .triangle, .sine }) |w| {
        for ([_]f32{ 1.5, 2.37, 4.9 }) |ratio| {
            const inc = master_inc * ratio;
            var mp: f32 = 0.0;
            var sp: f32 = 0.0;
            var b: blep_mod.SyncBlep = .{};
            for (0..2048 + n) |j| {
                const v = naive_sync_sample(w, sp, inc, &b);
                if (j >= 2048) out[j - 2048] = v;
                mp += master_inc;
                var since: ?f32 = null;
                if (mp >= 1.0) {
                    mp -= 1.0;
                    since = mp / master_inc;
                }
                sp = naive_sync_advance(w, sp, inc, since, &b);
            }
            const now = try folds_db(out, 220.0, sr);
            // The way of the engine before: the table read and reset into.
            var mp2: f32 = 0.0;
            var sp2: f32 = 0.0;
            var bs: blep_mod.BlepState = .{};
            const wave = table_wave(w);
            const level = select_mip_level(inc);
            for (0..2048 + n) |j| {
                mp2 += master_inc;
                if (mp2 >= 1.0) {
                    mp2 -= 1.0;
                    const frac = 1.0 - mp2 / master_inc;
                    const pre = read_sample(wave, level, sp2);
                    sp2 = mp2 * ratio;
                    if (sp2 >= 1.0) sp2 -= 1.0;
                    bs.insert(@max(0.0, @min(1.0 - 1e-6, frac)), read_sample(wave, level, sp2) - pre);
                }
                const v = read_sample(wave, level, sp2) + bs.read();
                if (j >= 2048) out[j - 2048] = v;
                sp2 += inc;
                if (sp2 >= 1.0) sp2 -= 1.0;
            }
            const before = try folds_db(out, 220.0, sr);
            std.debug.print("\n[#530] hard sync {s} at {d}: folds {d:.1} dB, the table read and reset {d:.1} dB", .{ @tagName(w), ratio, now, before });
            try std.testing.expect(now < -55.0);
            // Better by far, unless the table was already under the mark
            // (a sine reset at its zero crossing jumps by nothing).
            try std.testing.expect(now < before - 15.0 or before < -55.0);
        }
    }
    std.debug.print("\n", .{});
}

test "hard sync: the naive slave free running is the table's wave a step's delay later, and a reset at the slave's own wrap makes no jump (#530)" {
    // Without a reset the naive waves plus their residuals follow the
    // band-limited tables away from their jumps and corners,
    // SYNC_BLEP_DELAY samples late (a minimum-phase step is causal).
    for ([_]SyncWave{ .saw, .square, .triangle, .sine }) |w| {
        const wave = table_wave(w);
        const inc: f32 = 0.0031;
        var p: f32 = 0.37;
        var b: blep_mod.SyncBlep = .{};
        var worst: f32 = 0.0;
        for (0..4000) |_| {
            const v = naive_sync_sample(w, p, inc, &b);
            var late = p - blep_mod.SYNC_BLEP_DELAY * inc;
            late -= @floor(late);
            const away = switch (w) {
                .saw => @min(late, 1.0 - late) > 0.05,
                .square => @min(@min(late, 1.0 - late), @abs(late - 0.5)) > 0.05,
                .triangle => @min(@abs(late - 0.25), @abs(late - 0.75)) > 0.05,
                .sine => true,
            };
            if (away) worst = @max(worst, @abs(v - read_sample(wave, select_mip_level(inc), late)));
            p = naive_sync_advance(w, p, inc, null, &b);
        }
        std.debug.print("\n[#530] free running {s}: largest distance to the table {d:.4}", .{ @tagName(w), worst });
        try std.testing.expect(worst < 0.03);
    }
    std.debug.print("\n", .{});
    // A master wrap just as the saw wraps by itself: one jump, not two.
    var b: blep_mod.SyncBlep = .{};
    const next = naive_sync_advance(.saw, 0.999, 0.002, 0.5, &b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.001), next, 1e-6);
    var one: blep_mod.SyncBlep = .{};
    one.add_step(0.5, -2.0);
    for (0..32) |_| try std.testing.expectApproxEqAbs(one.read(), b.read(), 1e-4);
}

test "hard sync: the slave's DC is that of its naive wave, all four waves read a delay late (#530)" {
    // Filtering keeps a signal's DC: the band-limited synced slave has the
    // DC of the continuous one. Read on time the saw stood 2 D inc too high,
    // +0.16 at an increment of 0.17 (the UR22 loop, AC-coupled, read the
    // right channel of osc_sync_5to3 5.8 dB low).
    try std.testing.expect(blep_mod.SYNC_BLEP_DELAY > 0.5 and blep_mod.SYNC_BLEP_DELAY < 8.0);
    const master_inc: f32 = 261.63 / 48000.0;
    for ([_]SyncWave{ .saw, .square, .triangle, .sine }) |w| {
        for ([_]f32{ 4.0, 8.0, 32.0, 1.5, 2.37 }) |ratio| {
            const inc = master_inc * ratio;
            var mp: f32 = 0.0;
            var sp: f32 = 0.0;
            var b: blep_mod.SyncBlep = .{};
            var sum: f64 = 0.0;
            const n: usize = 96_000;
            for (0..n + 4800) |j| {
                const v = naive_sync_sample(w, sp, inc, &b);
                if (j >= 4800) sum += v;
                mp += master_inc;
                var since: ?f32 = null;
                if (mp >= 1.0) {
                    mp -= 1.0;
                    since = mp / master_inc;
                }
                sp = naive_sync_advance(w, sp, inc, since, &b);
            }
            const dc = sum / @as(f64, @floatFromInt(n));
            // The continuous wave's DC: a master period holds `ratio` cycles
            // of the slave, the whole ones none, the part f left over the
            // integral of the wave over [0, f), over the period (sampled, a
            // commensurate wave folds its aliases onto DC and is no reference).
            const r: f64 = ratio;
            const f = r - @floor(r);
            const integral: f64 = switch (w) {
                .saw => f * f - f,
                .square => if (f <= 0.5) f else 1.0 - f,
                .triangle => if (f <= 0.25) 2.0 * f * f else if (f <= 0.75) 2.0 * f - 2.0 * f * f - 0.25 else 2.0 * (1.0 - f) * (1.0 - f),
                .sine => (1.0 - @cos(2.0 * std.math.pi * f)) / (2.0 * std.math.pi),
            };
            try std.testing.expectApproxEqAbs(integral / r, dc, 2e-3);
        }
    }
}

test "hard sync: while the pitch glides no sample of the slave is on the wrong side of a step (#530)" {
    // A saw and a square synced at 2.37 times a master that glides from
    // 220 Hz up two octaves in 0.2 s and back, twice. A sample read on the
    // wrong side of a step is off by the step's height, 2: the second
    // difference there is near 4, where a band-limited step of that height
    // bends by 1.2 at most. The read of the naive wave asked its own phase
    // which side it is on, the residual the time since the step: while the
    // pitch moves the two differ (the phase is taken back by the increment
    // of now), and by rounding at any time.
    std.debug.print("\n", .{});
    for ([_]SyncWave{ .saw, .square }) |w| {
        var mp: f32 = 0.0;
        var sp: f32 = 0.0;
        var b: blep_mod.SyncBlep = .{};
        var one_back: f32 = 0.0;
        var two_back: f32 = 0.0;
        var largest: f32 = 0.0;
        var over: usize = 0;
        for (0..4 * 9600) |j| {
            const leg = j % 19200;
            const along: f32 = @floatFromInt(if (leg < 9600) leg else 19200 - leg);
            const master_inc: f32 = (220.0 / 48000.0) * std.math.exp2(2.0 * along / 9600.0);
            const inc = master_inc * 2.37;
            const v = naive_sync_sample(w, sp, inc, &b);
            // Not the note's first samples: the slave is read a delay late
            // from its first sample on, and shows the end of a cycle that
            // was never played before it steps to its start.
            if (j >= 64) {
                const bend = @abs(v - 2.0 * one_back + two_back);
                largest = @max(largest, bend);
                if (bend > 2.6) over += 1;
            }
            two_back = one_back;
            one_back = v;
            mp += master_inc;
            var since: ?f32 = null;
            if (mp >= 1.0) {
                mp -= 1.0;
                since = mp / master_inc;
            }
            sp = naive_sync_advance(w, sp, inc, since, &b);
        }
        std.debug.print("    [#530] {s} synced under a glide: largest second difference {d:.3}, {d} samples over 2.6\n", .{ @tagName(w), largest, over });
        try std.testing.expect(over == 0);
    }
}
