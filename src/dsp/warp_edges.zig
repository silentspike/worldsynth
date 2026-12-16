const std = @import("std");
const blep_mod = @import("blep.zig");
const warp = @import("warp.zig");
const oscillator = @import("oscillator.zig");
const voice = @import("voice.zig");
const oversampling = @import("utilities/oversampling.zig");

// ── The warps on a naive wave, its edges band-limited (#530) ──
//
// A fold or a clip on a saw from the band-limited table folds back: the
// table's saw comes down from 1 to -1 over a few samples, the warp runs that
// way down through all its turns, and what it makes of it has partials far
// over half the sample rate. Oversampling helps little, the step of the
// warped saw falls by 1/n only: a saw at C7 through sin(3.5 pi s) left its
// largest folded line 7 dB under its strongest partial at the sample rate,
// 25 dB at twice and 30 dB at four times the rate (model), and the rig read
// 17 dB at Eco and 33 dB at High (quality suite, 1-AliasPerTier, 2026-11-25).
//
// Here the warp runs on the naive wave instead, whose only edges are at the
// saw's return and the square's two flanks, and they are known exactly: the
// value jumps from F(1) to F(-1), the slope by 2 d (F'(-1) - F'(1)), the bend
// by 4 d^2 (F''(-1) - F''(1)), d the phase a sample. Each gets its
// minimum-phase residual (blep.SyncBlep: step, ramp, curve). Between the
// edges the warped saw is smooth. With the engine's step table the largest
// folded line of that saw lies 71 dB under the strongest partial at the
// sample rate; what is left there is the jump of the fourth derivative,
// which goes with (2 pi k d)^4 and is why High and Ultra run the generator
// at twice and four times the rate.
//
// At the higher rates the residuals stay those of the sample rate: an edge
// is band-limited to the audible band where it is made, one residual for
// each of the two or four samples of the high rate that fall into a sample
// (`residual`, each read once a sample). So the half-band filters on the
// way down have only that rest of the fourth derivative to take out, not
// the partials of the warped wave between the two rates: those reach down
// to 17 kHz through the filters' transition band at 44.1 kHz.
//
// The path has no latency. The residuals lie D samples behind their edges,
// and the half-band filters of the higher rates put the signal back
// further: the generator runs that much ahead of the oscillator's phase
// (`offset`), so what leaves it is the wave at the oscillator's phase now.
// Its positions are worked out from the oscillator's phase at every sample;
// where the pitch moves the offset follows within a block (CATCH_UP).
//
// It renders a block at a time, before the engine's loop over the samples
// (WarpEdges.render): with its state through memory at every sample and the
// generator's phase in a chain from sample to sample, a sample took 19 ns
// at the sample rate and an edge 137 ns, three times the table's way at Eco
// (ReleaseFast on the appliance, 2026-11-26).
//
// The same holds for the phase warps (a bend, the PWM, the mirror and the
// phase distortion) and for the triangle and the sine: read from the table
// at a warped phase, the table's partials are compressed in time where the
// phase runs fast and fold back. On the naive wave the edges of a cycle are
// known: the return, the corner of each phase warp, the wave's own steps
// and corners where the warped phase reaches them (Shape). The jumps at
// each come from the warped wave's value and first two derivatives just
// before and just after it (one-sided, by the chain rule through the phase
// warps, the wave and the wave warps).
//
// At High and Ultra the generator runs ahead of the samples by what the
// half-band filters put them back; it reads the warps of the sample at
// which what it makes is heard (slots_heard, from the engine's look ahead
// past the block), so a gliding amount comes when it comes at Eco.

pub const SLOTS = voice.WARP_SLOT_COUNT;

pub const D: f32 = blep_mod.SYNC_BLEP_DELAY;
pub const D_WHOLE: usize = @intFromFloat(@floor(D));

/// A value and its first two derivatives, carried through the warps.
const Jet = struct { v: f64, d1: f64, d2: f64 };

/// What the wave of the oscillator jumps by at an edge: its value, and its
/// slope and bend per unit of phase.
pub const Jumps = struct { value: f32, slope: f32, curve: f32 };

/// The wave warps of an oscillator that this path takes, in their order.
pub const Chain = struct {
    modes: [SLOTS]warp.WaveWarpMode = .{.none} ** SLOTS,
    coeffs: [SLOTS]warp.WaveCoeffs = .{warp.WaveCoeffs{}} ** SLOTS,

    /// The folds and clips among the slots; any other warp is left out (see
    /// `wave_of`, which keeps such oscillators off this path).
    pub fn of(slots: [SLOTS]voice.WarpSlotState) Chain {
        var chain = Chain{};
        inline for (0..SLOTS) |i| {
            const mode: warp.WaveWarpMode = @enumFromInt(slots[i].wave_mode);
            if ((mode == .fold or mode == .clip) and slots[i].amount > 1e-6) {
                chain.modes[i] = mode;
                chain.coeffs[i] = .{ .gain = slots[i].wave_gain, .norm = slots[i].wave_norm };
            }
        }
        return chain;
    }

    /// What the warps make of a sample: as the engine's apply_wave_warp_slots.
    pub inline fn apply(self: *const Chain, sample: f32) f32 {
        var out = sample;
        inline for (0..SLOTS) |i| {
            if (self.modes[i] != .none) out = warp.apply_wave_warp_with(self.modes[i], out, self.coeffs[i]);
        }
        return out;
    }

    /// apply with the exact functions (tests, Probe.exact).
    pub inline fn apply_exact(self: *const Chain, sample: f32) f32 {
        var out = sample;
        inline for (0..SLOTS) |i| {
            if (self.modes[i] != .none) out = warp.apply_wave_warp_with_exact(self.modes[i], out, self.coeffs[i]);
        }
        return out;
    }

    /// The warps at `at`, with their first two derivatives.
    fn jet(self: *const Chain, at: f64) Jet {
        return self.jet_of(.{ .v = at, .d1 = 1.0, .d2 = 0.0 });
    }

    /// The warps of a value that comes with its derivatives: by the chain rule.
    fn jet_of(self: *const Chain, start: Jet) Jet {
        var j = start;
        inline for (0..SLOTS) |i| {
            const c = self.coeffs[i];
            if (self.modes[i] != .none and c.gain >= 1e-6) {
                const g: f64 = c.gain;
                const n: f64 = c.norm;
                var f: f64 = undefined;
                var f1: f64 = undefined;
                var f2: f64 = undefined;
                if (self.modes[i] == .fold) {
                    const a = std.math.pi * g;
                    f = n * @sin(a * j.v);
                    f1 = n * a * @cos(a * j.v);
                    f2 = -a * a * f;
                } else {
                    const t = std.math.tanh(g * j.v);
                    f = n * t;
                    f1 = n * g * (1.0 - t * t);
                    f2 = -2.0 * g * t * f1;
                }
                // Each into its own constant first: a struct assigned to
                // itself has its fields overwritten while they are read.
                const d1 = f1 * j.d1;
                const d2 = f2 * j.d1 * j.d1 + f1 * j.d2;
                j = .{ .v = f, .d1 = d1, .d2 = d2 };
            }
        }
        return j;
    }
};

/// The phase warps of an oscillator that this path takes, in their order:
/// the oscillator's phase goes through them before the wave is read, as in
/// the engine (apply_phase_warp_slots). Read from the table, a warped phase
/// compresses the table's partials in time, far over half the sample rate
/// where the phase runs fast (a PD at full amount runs 50 times as fast for
/// a fiftieth of a cycle): the analysis of 2026-11-22 put what folded back
/// at -25 to -45 dB. On the naive wave the warps' corners and the wave's
/// edges are known exactly, each with its jumps from the two sides.
pub const PhaseChain = struct {
    modes: [SLOTS]warp.PhaseWarpMode = .{.none} ** SLOTS,
    amounts: [SLOTS]f32 = .{0.0} ** SLOTS,

    /// The bends, the PWM, the mirror and the phase distortion among the
    /// slots; a quantize keeps an oscillator on its table (wave_of).
    pub fn of(slots: [SLOTS]voice.WarpSlotState) PhaseChain {
        var chain = PhaseChain{};
        inline for (0..SLOTS) |i| {
            const mode: warp.PhaseWarpMode = @enumFromInt(slots[i].phase_mode);
            if (mode != .none and mode != .quantize and slots[i].amount > 1e-6) {
                chain.modes[i] = mode;
                chain.amounts[i] = slots[i].amount;
            }
        }
        return chain;
    }

    /// What the warps make of a phase: as the engine's apply_phase_warp_slots.
    pub inline fn apply(self: *const PhaseChain, phase: f32) f32 {
        var out = phase;
        inline for (0..SLOTS) |i| {
            if (self.modes[i] != .none) out = warp.apply_phase_warp(self.modes[i], out, self.amounts[i]);
        }
        return out;
    }

    /// apply with the exact functions (tests, Probe.exact).
    pub inline fn apply_exact(self: *const PhaseChain, phase: f32) f32 {
        var out = phase;
        inline for (0..SLOTS) |i| {
            if (self.modes[i] != .none) out = warp.apply_phase_warp_exact(self.modes[i], out, self.amounts[i]);
        }
        return out;
    }

    /// Where the warp of a slot has its corner, the phase its two straight
    /// pieces meet at and that it takes to a half (warp.zig: pwm, mirror,
    /// phase_dist, in the arithmetic of the samples); null for a bend.
    fn knee(mode: warp.PhaseWarpMode, amount: f32) ?f64 {
        const amt = std.math.clamp(amount, 0.0, 1.0);
        return switch (mode) {
            .mirror => @as(f64, 0.5 - amt * 0.4),
            .pwm => @as(f64, 0.5 + amt * 0.4),
            .phase_dist => @as(f64, @max(0.5 - amt * 0.45, 0.01)),
            else => null,
        };
    }

    /// The power of a bend (warp.zig).
    fn exponent(amount: f32) f64 {
        return 1.0 + std.math.clamp(amount, 0.0, 1.0) * 3.0;
    }

    /// One warp at `u`, with its first two derivatives; at a corner the
    /// piece to the right of it or to the left.
    fn stage(mode: warp.PhaseWarpMode, amount: f32, u: f64, right: bool) Jet {
        switch (mode) {
            .bend_pos => return power(u, exponent(amount)),
            .bend_neg => {
                const r = power(1.0 - u, exponent(amount));
                return .{ .v = 1.0 - r.v, .d1 = r.d1, .d2 = -r.d2 };
            },
            .mirror, .pwm, .phase_dist => {
                const bp = knee(mode, amount).?;
                const first = if (@abs(u - bp) <= 1e-9) !right else u < bp;
                if (first) {
                    const slope = 0.5 / bp;
                    return .{ .v = u * slope, .d1 = slope, .d2 = 0.0 };
                }
                const slope = 0.5 / (1.0 - bp);
                return .{ .v = 0.5 + (u - bp) * slope, .d1 = slope, .d2 = 0.0 };
            },
            else => return .{ .v = u, .d1 = 1.0, .d2 = 0.0 },
        }
    }

    /// u^e and its derivatives. At 0 the bend of a power below 2 is
    /// infinite (an edge no residual here takes); it is left at 0 there.
    fn power(u: f64, e: f64) Jet {
        if (u <= 1e-12) return .{ .v = 0.0, .d1 = if (e <= 1.0 + 1e-9) 1.0 else 0.0, .d2 = if (@abs(e - 2.0) < 1e-9) 2.0 else 0.0 };
        const p = std.math.pow(f64, u, e);
        return .{ .v = p, .d1 = e * p / u, .d2 = e * (e - 1.0) * p / (u * u) };
    }

    /// The phase that warp `mode` takes to `x`.
    fn back(mode: warp.PhaseWarpMode, amount: f32, x: f64) f64 {
        switch (mode) {
            .bend_pos => return std.math.pow(f64, x, 1.0 / exponent(amount)),
            .bend_neg => return 1.0 - std.math.pow(f64, 1.0 - x, 1.0 / exponent(amount)),
            .mirror, .pwm, .phase_dist => {
                const bp = knee(mode, amount).?;
                return if (x <= 0.5) x * 2.0 * bp else bp + (x - 0.5) * 2.0 * (1.0 - bp);
            },
            else => return x,
        }
    }

    /// The oscillator's phase that the warps of the slots before `slot` take
    /// to `x` (all of them for slot SLOTS).
    fn preimage(self: *const PhaseChain, slot: usize, x: f64) f64 {
        var u = x;
        var i = slot;
        while (i > 0) {
            i -= 1;
            if (self.modes[i] != .none) u = back(self.modes[i], self.amounts[i], u);
        }
        return u;
    }

    /// The warps at the oscillator's phase `phase`, with the derivatives
    /// per unit of it, from the side given at a corner.
    fn jet(self: *const PhaseChain, phase: f64, right: bool) Jet {
        var j = Jet{ .v = phase, .d1 = 1.0, .d2 = 0.0 };
        inline for (0..SLOTS) |i| {
            if (self.modes[i] != .none) {
                const s = stage(self.modes[i], self.amounts[i], j.v, right);
                const d1 = s.d1 * j.d1;
                const d2 = s.d2 * j.d1 * j.d1 + s.d1 * j.d2;
                j = .{ .v = s.v, .d1 = d1, .d2 = d2 };
            }
        }
        return j;
    }
};

/// What a read of the naive wave has to be told about an edge: whether a
/// step of its value lies there, the return at a whole cycle or the flank
/// at a half (blep.StepSides), or none.
pub const Step = enum(u2) { none, whole, half };

/// Edges a cycle at the most: the return, a corner of each phase warp and
/// the two corners of the triangle (a square's flank is a phase warp's
/// corner or one of its own).
pub const MAX_EDGES = 1 + SLOTS + 2;

/// A wave on this path, what warps it, and where in a cycle of the
/// oscillator's phase its edges lie, the earliest first: the return at 0,
/// the corners of the phase warps, and the wave's own steps and corners
/// where the warped phase reaches them. The jumps at an edge are worked out
/// the first time it is crossed.
pub const Shape = struct {
    naive: oscillator.SyncWave,
    phase: PhaseChain,
    chain: Chain,
    count: u8 = 0,
    /// In the arithmetic of the generator's positions.
    pos: [MAX_EDGES]f32 = undefined,
    at: [MAX_EDGES]f64 = undefined,
    step: [MAX_EDGES]Step = undefined,
    jumps: [MAX_EDGES]?Jumps = .{null} ** MAX_EDGES,

    pub fn of(naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState) Shape {
        var shape = Shape{ .naive = naive, .phase = PhaseChain.of(slots), .chain = Chain.of(slots) };
        shape.put(0.0, if (naive == .saw or naive == .square) .whole else .none);
        inline for (0..SLOTS) |i| {
            const mode = shape.phase.modes[i];
            if (mode != .none) if (PhaseChain.knee(mode, shape.phase.amounts[i])) |k| shape.put(shape.phase.preimage(i, k), .none);
        }
        switch (naive) {
            .square => shape.put(shape.phase.preimage(SLOTS, 0.5), .half),
            .triangle => {
                shape.put(shape.phase.preimage(SLOTS, 0.25), .none);
                shape.put(shape.phase.preimage(SLOTS, 0.75), .none);
            },
            .saw, .sine => {},
        }
        return shape;
    }

    /// An edge at `at` in [0, 1), in order; one that lies on another is that
    /// one (a step and a corner at the same place are one edge).
    fn put(self: *Shape, at_raw: f64, step: Step) void {
        const at = if (at_raw >= 1.0 or !(at_raw >= 0.0)) 0.0 else at_raw;
        var k: usize = 0;
        while (k < self.count and self.at[k] < at - 1e-9) k += 1;
        if (k < self.count and @abs(self.at[k] - at) <= 1e-9) {
            if (step != .none) self.step[k] = step;
            return;
        }
        std.debug.assert(self.count < MAX_EDGES);
        var i: usize = self.count;
        while (i > k) : (i -= 1) {
            self.at[i] = self.at[i - 1];
            self.pos[i] = self.pos[i - 1];
            self.step[i] = self.step[i - 1];
        }
        self.at[k] = at;
        self.pos[k] = @floatCast(at);
        self.step[k] = step;
        self.count += 1;
    }

    /// The naive wave at `x` with its derivatives, from the side given at
    /// a step or a corner.
    fn wave_jet(naive: oscillator.SyncWave, x: f64, right: bool) Jet {
        switch (naive) {
            .saw => return .{ .v = 2.0 * x - 1.0, .d1 = 2.0, .d2 = 0.0 },
            .square => {
                const first = if (@abs(x - 0.5) <= 1e-9) !right else if (x <= 1e-9) right else if (x >= 1.0 - 1e-9) false else x < 0.5;
                return .{ .v = if (first) 1.0 else -1.0, .d1 = 0.0, .d2 = 0.0 };
            },
            .triangle => {
                const seg: u2 = if (@abs(x - 0.25) <= 1e-9)
                    (if (right) 1 else 0)
                else if (@abs(x - 0.75) <= 1e-9)
                    (if (right) 2 else 1)
                else if (x < 0.25) 0 else if (x < 0.75) 1 else 2;
                return switch (seg) {
                    0 => .{ .v = 4.0 * x, .d1 = 4.0, .d2 = 0.0 },
                    1 => .{ .v = 2.0 - 4.0 * x, .d1 = -4.0, .d2 = 0.0 },
                    else => .{ .v = 4.0 * x - 4.0, .d1 = 4.0, .d2 = 0.0 },
                };
            },
            .sine => {
                const w = 2.0 * std.math.pi;
                const sn = @sin(w * x);
                return .{ .v = sn, .d1 = w * @cos(w * x), .d2 = -w * w * sn };
            },
        }
    }

    /// The wave before the wave warps and after them at the oscillator's
    /// phase `phase`, with the derivatives per unit of that phase.
    fn jets(self: *const Shape, phase: f64, right: bool) struct { wave: Jet, out: Jet } {
        const x = self.phase.jet(phase, right);
        const f = wave_jet(self.naive, x.v, right);
        const wave = Jet{ .v = f.v, .d1 = f.d1 * x.d1, .d2 = f.d2 * x.d1 * x.d1 + f.d1 * x.d2 };
        return .{ .wave = wave, .out = self.chain.jet_of(wave) };
    }

    /// The mean of the warped wave over a cycle of the oscillator's phase:
    /// between two edges it is smooth but for the corners a wave warp makes
    /// (a fold folds where the wave crosses its limit), so each stretch is
    /// taken in four parts, each with eight points of Gauss-Legendre. The
    /// basic waves have none: unwarped, 0.
    pub fn mean(self: *const Shape) f64 {
        const nodes = [8]f64{ -0.9602898564975363, -0.7966664774136267, -0.5255324099163290, -0.1834346424956498, 0.1834346424956498, 0.5255324099163290, 0.7966664774136267, 0.9602898564975363 };
        const weights = [8]f64{ 0.1012285362903763, 0.2223810344533745, 0.3137066458778873, 0.3626837833783620, 0.3626837833783620, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763 };
        const parts = 4;
        var sum: f64 = 0.0;
        const n = @max(@as(usize, self.count), 1);
        for (0..n) |k| {
            const from = if (self.count == 0) 0.0 else self.at[k];
            const to = if (self.count == 0 or k + 1 == self.count) 1.0 + (if (self.count == 0) 0.0 else self.at[0]) else self.at[k + 1];
            const width = (to - from) / parts;
            if (!(width > 0.0)) continue;
            for (0..parts) |part| {
                const mid = from + (@as(f64, @floatFromInt(part)) + 0.5) * width;
                for (nodes, weights) |x, w| {
                    var at = mid + 0.5 * width * x;
                    if (at >= 1.0) at -= 1.0;
                    sum += 0.5 * width * w * self.jets(at, true).out.v;
                }
            }
        }
        return sum;
    }

    /// The jumps at edge `k`, from just before it to just after it.
    pub fn jumps_at(self: *Shape, k: usize) Jumps {
        if (self.jumps[k]) |known| return known;
        const at = self.at[k];
        const before = self.jets(if (at <= 0.0) 1.0 else at, false);
        const after = self.jets(at, true);
        const fresh = Jumps{
            // A step as the samples have it: the warps' own arithmetic on
            // the wave's two values; a corner leaves the value where it is.
            .value = if (self.step[k] == .none) 0.0 else self.chain.apply(@floatCast(after.wave.v)) - self.chain.apply(@floatCast(before.wave.v)),
            .slope = @floatCast(after.out.d1 - before.out.d1),
            .curve = @floatCast(after.out.d2 - before.out.d2),
        };
        self.jumps[k] = fresh;
        return fresh;
    }
};

/// The mean of an oscillator's warped wave (Shape.mean), once for as long as
/// its wave and its warps stay as they are: a layer's oscillator has the
/// same warps in all of its voices, and worked out it is some 200 points.
pub const MeanCache = struct {
    wave: ?oscillator.WaveType = null,
    slots: [SLOTS]voice.WarpSlotState = .{ .{}, .{} },
    mean: f32 = 0.0,
    /// How often the mean was worked out.
    computed: u32 = 0,

    pub fn of(self: *MeanCache, wave: oscillator.WaveType, slots: [SLOTS]voice.WarpSlotState) f32 {
        if (self.wave == wave and std.mem.eql(u8, std.mem.asBytes(&self.slots), std.mem.asBytes(&slots))) return self.mean;
        self.wave = wave;
        self.slots = slots;
        self.computed +%= 1;
        self.mean = if (wave_of(wave, slots)) |naive| @floatCast(Shape.of(naive, slots).mean()) else 0.0;
        return self.mean;
    }
};

/// The naive wave this path plays an oscillator with: a saw, square,
/// triangle or sine of the basic oscillator with a fold, a clip, a bend, a
/// PWM, a mirror or a phase distortion at work. A quantize of the phase or
/// a bitcrush keeps the oscillator on its table: their steps are what they
/// are for.
pub fn wave_of(wave: oscillator.WaveType, slots: [SLOTS]voice.WarpSlotState) ?oscillator.SyncWave {
    const naive = oscillator.sync_wave_of(wave) orelse return null;
    var any = false;
    inline for (0..SLOTS) |i| {
        if (slots[i].amount > 1e-6) {
            const phase_mode: warp.PhaseWarpMode = @enumFromInt(slots[i].phase_mode);
            switch (phase_mode) {
                .none => {},
                .quantize => return null,
                .bend_pos, .bend_neg, .mirror, .pwm, .phase_dist => any = true,
            }
            const mode: warp.WaveWarpMode = @enumFromInt(slots[i].wave_mode);
            switch (mode) {
                .none => {},
                .fold, .clip => any = true,
                .bitcrush => return null,
            }
        }
    }
    return if (any) naive else null;
}

/// The rate of the generator for a note with the oversampler's latency
/// `os_latency` (0 at Eco, the latencies of two and four times the rate at
/// High and Ultra).
pub fn factor_of(os_latency: usize) u8 {
    return if (os_latency == 0) 1 else if (os_latency == oversampling.LATENCY_4X) 4 else 2;
}

/// The highest rate of the generator, in sample rates.
pub const MAX_FACTOR = 4;

/// How far ahead of the oscillator's phase the generator runs, in samples:
/// the residuals' delay, and what the half-band filters put the signal back
/// (a filter's delay is LATENCY_2X of its input samples; the decimators
/// take the second of each two).
pub fn lead_of(comptime factor: u8) f32 {
    const f: f32 = @floatFromInt(factor);
    const half_band: f32 = @floatFromInt(oversampling.LATENCY_2X);
    return (f - 1.0) * (half_band - 1.0) / f + D;
}

/// How many samples of the sample rate the half-band filters put the
/// generator's samples back (lead_of less the residuals' delay), rounded:
/// a sample made now is heard that much later, so it is made with the
/// warps of then. Read with the warps of its own time, a gliding amount
/// came a quarter of a millisecond late at High and Ultra (a sine through a
/// fold coming and going: 4 % of its peak off Eco a latency later, #545).
pub fn lag_of(comptime factor: u8) usize {
    return @intFromFloat(@round(lead_of(factor) - D));
}

/// Samples after a block whose warps the path may read (lag_of at four times).
pub const LOOKAHEAD = 17;

comptime {
    std.debug.assert(lag_of(4) <= LOOKAHEAD);
}

/// The slots of the samples after a block while the warps glide (for
/// Block.ahead): the smoothers of the amounts run on for LOOKAHEAD samples,
/// on copies (`smoothers` is taken by value: the glide itself goes on in the
/// next block). `decode(mode, amount)` makes a slot as the engine does; an
/// oscillator in `bypass` is not warped.
pub fn look_ahead(
    out: *[LOOKAHEAD][voice.OSC_COUNT][SLOTS]voice.WarpSlotState,
    smoothers: anytype,
    modes: [voice.OSC_COUNT][SLOTS]f32,
    bypass: [voice.OSC_COUNT]bool,
    comptime decode: anytype,
) void {
    var ahead = smoothers;
    for (0..LOOKAHEAD) |k| {
        inline for (0..voice.OSC_COUNT) |osc| {
            inline for (0..SLOTS) |slot| {
                const next = decode(modes[osc][slot], ahead[osc][slot].next());
                out[k][osc][slot] = if (bypass[osc]) voice.WarpSlotState{} else next;
            }
        }
    }
}

/// Parts of the path that a benchmark may leave out, to see what each
/// costs, and the exact warps for a test's reference (all on, and the fast
/// warps, in the engine; a comptime switch, it costs nothing).
pub const Probe = struct {
    stage: bool = true,
    edges: bool = true,
    wave: bool = true,
    residual: bool = true,
    /// Bend, fold and clip with the functions in f64 instead of the fast
    /// ones (warp.apply_phase_warp_exact, apply_wave_warp_with_exact): what
    /// the fast ones are held to.
    exact: bool = false,
};

/// A half-band decimator by two: oversampling.HalfBandFilter fed an even
/// and then an odd sample by push and tick (the same coefficients, the same
/// delay, the same sum in the same order for every output, so the same
/// samples), split into its two phases. Every other tap is 0: an output is
/// the center tap on the even samples and 24 taps on the odd ones, and a
/// block of them goes eight at a time. A tick summed its products one after
/// the other, and a block of 128 at twice the rate took a microsecond in
/// them (2026-11-26).
pub const HalfBand = struct {
    pub const C = oversampling.COEFFS;
    pub const CENTER = C.len / 2;
    /// The taps on the odd samples, by how many outputs back they reach.
    pub const TAPS = (C.len + 1) / 2;
    pub const ODD_TAIL = TAPS - 1;
    /// The center tap reaches CENTER inputs back: the even sample EVEN_TAIL outputs back.
    pub const EVEN_TAIL = CENTER / 2;
    pub const ODD: [TAPS]f32 = blk: {
        var t: [TAPS]f32 = undefined;
        for (&t, 0..) |*c, m| c.* = C[2 * m];
        break :blk t;
    };
    /// The odd taps before the center tap in the order HalfBandFilter sums.
    pub const BEFORE_CENTER = (CENTER + 1) / 2;

    comptime {
        std.debug.assert(C.len % 2 == 1 and CENTER % 2 == 1);
        std.debug.assert(C[CENTER] == 0.5);
        for (C, 0..) |c, j| {
            if (j != CENTER and j % 2 == 1) std.debug.assert(c == 0.0);
        }
    }

    /// The odd samples of the last ODD_TAIL outputs, the even ones of the last EVEN_TAIL, oldest first.
    odd: [ODD_TAIL]f32 = .{0.0} ** ODD_TAIL,
    even: [EVEN_TAIL]f32 = .{0.0} ** EVEN_TAIL,

    /// One output from an even and an odd sample.
    fn step(self: *HalfBand, even: f32, odd: f32) f32 {
        var sum: f32 = 0.0;
        inline for (0..TAPS) |m| {
            if (m == BEFORE_CENTER) sum += C[CENTER] * self.even[0];
            sum += ODD[m] * (if (m == 0) odd else self.odd[ODD_TAIL - m]);
        }
        std.mem.copyForwards(f32, self.even[0 .. EVEN_TAIL - 1], self.even[1..]);
        self.even[EVEN_TAIL - 1] = even;
        std.mem.copyForwards(f32, self.odd[0 .. ODD_TAIL - 1], self.odd[1..]);
        self.odd[ODD_TAIL - 1] = odd;
        return sum;
    }

    /// `out.len` outputs from twice as many samples, even and odd in turn.
    fn block(self: *HalfBand, high: []const f32, out: []f32) void {
        const n = out.len;
        std.debug.assert(high.len == 2 * n and n <= 2 * oversampling.BLOCK_SIZE);
        var even: [EVEN_TAIL + 2 * oversampling.BLOCK_SIZE]f32 = undefined;
        var odd: [ODD_TAIL + 2 * oversampling.BLOCK_SIZE]f32 = undefined;
        @memcpy(even[0..EVEN_TAIL], &self.even);
        @memcpy(odd[0..ODD_TAIL], &self.odd);
        for (0..n) |k| {
            even[EVEN_TAIL + k] = high[2 * k];
            odd[ODD_TAIL + k] = high[2 * k + 1];
        }
        const V = @Vector(8, f32);
        var k: usize = 0;
        while (k + 8 <= n) : (k += 8) {
            var sum: V = @splat(0.0);
            inline for (0..TAPS) |m| {
                if (m == BEFORE_CENTER) sum += @as(V, @splat(C[CENTER])) * @as(V, even[k..][0..8].*);
                sum += @as(V, @splat(ODD[m])) * @as(V, odd[ODD_TAIL + k - m ..][0..8].*);
            }
            out[k..][0..8].* = sum;
        }
        while (k < n) : (k += 1) {
            var sum: f32 = 0.0;
            inline for (0..TAPS) |m| {
                if (m == BEFORE_CENTER) sum += C[CENTER] * even[k];
                sum += ODD[m] * odd[ODD_TAIL + k - m];
            }
            out[k] = sum;
        }
        @memcpy(&self.even, even[n..][0..EVEN_TAIL]);
        @memcpy(&self.odd, odd[n..][0..ODD_TAIL]);
    }
};

/// What the generator carries from sample to sample, kept in locals for a
/// block: as fields behind the path's pointer they went through memory at
/// every sample, as the stores into the output might have been onto them,
/// and the wave and its fold took 17 ns a sample where the table's took 4.5
/// (ReleaseFast on the appliance, 2026-11-26).
const Hot = struct {
    offset: f32,
    last: f32,
    past: [3]f32,
};

pub const WarpEdges = struct {
    /// The residuals of the edges, at the sample rate: one for each sample
    /// of the generator's rate that falls into a sample.
    residual: [MAX_FACTOR]blep_mod.SyncBlep,
    down_a: HalfBand,
    down_b: HalfBand,
    /// How far the generator runs ahead of the oscillator's phase, in
    /// cycles, in [0, 1): lead_of(factor) samples of the increment.
    offset: f32,
    /// The generator's last position, in [0, 1): an edge is crossed where
    /// the next one lies behind it.
    last: f32,
    /// Its step at its own rate in each of the last three samples, the
    /// newest first: the naive wave is read D samples back.
    past: [3]f32,
    /// The edges the naive wave has yet to pass: which side of an edge a
    /// read of it is on is decided where the residuals decide it (`add`,
    /// blep.StepSides).
    sides: blep_mod.StepSides,
    /// How much of the output this path is while it comes in or goes out.
    share: f32,
    factor: u8,
    wave: oscillator.SyncWave,
    running: bool,
    /// No sample of the note yet: the path starts whole, with no fade.
    fresh: bool,

    /// Samples over which the path comes in over the table and goes out
    /// (2 ms at 48 kHz).
    pub const FADE: f32 = 96.0;
    /// Samples the generator has run when it starts: the residuals of the
    /// edges in that time and the decimators' filters are in place.
    pub const PRIME: usize = 48;
    /// Where the pitch moves, the offset of lead_of(factor) samples moves
    /// with it, over the next block and over no fewer samples than this: a
    /// short block bends the pitch no harder than a long one.
    ///
    /// The generator's positions are worked out from the oscillator's phase
    /// at every sample, not run on by themselves: run on, four additions a
    /// sample at four times the rate rounded away from the oscillator, and
    /// pulling the generator back once a block put a line 172 Hz beside a
    /// partial at 86 dB (two blocks at 44.1 kHz, engine test, 2026-11-26);
    /// pulled back a part every sample, as before, the generator's phase
    /// was a chain from sample to sample that took most of the path's time.
    pub const CATCH_UP: f32 = 32.0;

    comptime {
        // The read D samples back reaches into the third sample before (generate).
        std.debug.assert(D_WHOLE == 2);
    }

    /// Before the first sample of a note.
    pub fn note_start(self: *WarpEdges) void {
        self.running = false;
        self.share = 0.0;
        self.fresh = true;
    }

    /// A block of an oscillator, as the path sees it.
    pub const Block = struct {
        /// The oscillator's wave: a saw, square, triangle or sine (wave_of).
        wave: oscillator.WaveType,
        /// Its warps; while they glide, `ramp[i][osc]` for each sample, and
        /// `ahead[k][osc]` for the samples after the block, as far as the
        /// generator runs ahead of them (LOOKAHEAD).
        slots: [SLOTS]voice.WarpSlotState,
        ramp: ?*const [oversampling.BLOCK_SIZE][voice.OSC_COUNT][SLOTS]voice.WarpSlotState = null,
        ahead: ?*const [LOOKAHEAD][voice.OSC_COUNT][SLOTS]voice.WarpSlotState = null,
        osc: usize = 0,
        /// The rate of the generator (factor_of).
        factor: u8,
        /// The oscillator's phase at the first sample and its increment;
        /// `pitch[i]`, where given, multiplies the increment at sample i.
        /// The phase goes on as the oscillator's does: by the increment,
        /// less one when it reaches one.
        phase: f32,
        inc: f32,
        pitch: ?[]const f32 = null,
        /// The mean of the warped wave over a cycle (MeanCache), taken off
        /// what the path gives: a warp that bends the wave to one side
        /// moved it off zero (a saw bent by 0.5 sat at -0.43).
        dc: f32 = 0.0,
    };

    /// The path for a block: `out[i]` its wave at sample i, and `weight[i]`
    /// how much of it the oscillator takes there (0: its table alone, 1:
    /// this alone; between, while it comes in or goes out, the warped
    /// table blended to it by that much). Whether any weight is above 0.
    pub fn render(self: *WarpEdges, b: Block, out: []f32, weight: []f32) bool {
        std.debug.assert(out.len == weight.len and out.len <= oversampling.BLOCK_SIZE);
        const f = if (self.running) self.factor else b.factor;
        const any = switch (f) {
            1 => self.render_at(1, .{}, b, out, weight),
            4 => self.render_at(4, .{}, b, out, weight),
            else => self.render_at(2, .{}, b, out, weight),
        };
        if (any and b.dc != 0.0) {
            for (out) |*y| y.* -= b.dc;
        }
        return any;
    }

    /// render with parts left out (benchmarks only).
    pub fn render_probe(self: *WarpEdges, comptime f: u8, comptime probe: Probe, b: Block, out: []f32, weight: []f32) bool {
        return self.render_at(f, probe, b, out, weight);
    }

    fn render_at(self: *WarpEdges, comptime f: u8, comptime probe: Probe, b: Block, out: []f32, weight: []f32) bool {
        if (out.len == 0) return false;
        var wanted = wave_of(b.wave, b.slots);
        // Nothing for the path in this block.
        if (!self.running and wanted == null and b.ramp == null) {
            @memset(weight, 0.0);
            self.fresh = false;
            return false;
        }
        // The common block: the path on whole all through, at a pitch and
        // with warps that hold.
        if (self.running and self.share >= 1.0 and b.ramp == null and b.pitch == null and b.factor == self.factor) {
            if (wanted != null and wanted.? == self.wave) {
                self.render_steady(f, probe, b, out);
                @memset(weight, 1.0);
                return true;
            }
        }
        // The edges of the block; where the warps glide, of every sample.
        var shape = Shape.of(if (self.running) self.wave else (wanted orelse .saw), b.slots);
        var phase = b.phase;
        // How the offset moves a sample, to where the pitch of the block's
        // start puts it.
        var slope: f32 = 0.0;
        if (self.running) {
            const inc0 = if (b.pitch) |p| b.inc * p[0] else b.inc;
            var delta = lead_of(f) * inc0 - self.offset;
            delta -= @round(delta);
            slope = delta / @max(@as(f32, @floatFromInt(out.len)), CATCH_UP);
        }
        var any = false;
        var hot = Hot{ .offset = self.offset, .last = self.last, .past = self.past };
        var share = self.share;
        var running = self.running;
        var fresh = self.fresh;
        // Set by start: read only while the path runs.
        var naive_now: oscillator.SyncWave = if (self.running) self.wave else .saw;
        for (out, weight, 0..) |*y, *w, i| {
            const inc = if (b.pitch) |p| b.inc * p[i] else b.inc;
            if (b.ramp) |r| {
                wanted = wave_of(b.wave, r[i][b.osc]);
                if (running) shape = Shape.of(naive_now, slots_heard(f, b, out.len, i));
            }
            const first = fresh;
            fresh = false;
            if (probe.stage and !running) {
                // A note keeps its rate: a path of another rate starts in the next block.
                if (wanted) |naive| if (b.factor == f) {
                    shape = Shape.of(naive, slots_heard(f, b, out.len, i));
                    self.start(f, probe.exact, &shape, phase, inc);
                    hot = .{ .offset = self.offset, .last = self.last, .past = self.past };
                    naive_now = naive;
                    running = true;
                    share = if (first) 1.0 else 0.0;
                    slope = 0.0;
                };
            }
            if (probe.stage and running) {
                const stays = wanted != null and wanted.? == naive_now and b.factor == self.factor;
                share = std.math.clamp(share + (if (stays) @as(f32, 1.0) else -1.0) / FADE, 0.0, 1.0);
                if (share <= 0.0 and !stays) running = false;
            }
            if (running) {
                y.* = self.decimate_one(f, self.generate(f, probe, &hot, &shape, phase + hot.offset, step_of(inc + slope, f)));
                hot.offset += slope;
                w.* = share * share * (3.0 - 2.0 * share);
                any = any or w.* > 0.0;
            } else {
                y.* = 0.0;
                w.* = 0.0;
            }
            phase += inc;
            phase = oscillator.in_cycle(phase);
        }
        self.offset = wrapped(hot.offset);
        self.last = hot.last;
        self.past = hot.past;
        self.share = share;
        self.running = running;
        self.fresh = fresh;
        return any;
    }

    /// The warps of the sample at which what the generator makes at sample
    /// `i` of a block of `len` is heard (lag_of): from the ramp, and past its
    /// end from what lies ahead of it.
    pub inline fn slots_heard(comptime f: u8, b: Block, len: usize, i: usize) [SLOTS]voice.WarpSlotState {
        const r = b.ramp orelse return b.slots;
        const at = i + lag_of(f);
        if (at < len) return r[at][b.osc];
        if (b.ahead) |a| return a[@min(at - len, LOOKAHEAD - 1)][b.osc];
        return r[len - 1][b.osc];
    }

    /// A block with the path on whole, the pitch and the warps holding:
    /// the offset worked out from the sample's number, so that only the
    /// oscillator's phase runs on from sample to sample, as it does in the
    /// oscillator (an addition and a wrap). The offset wrapped at every
    /// sample was a chain through a floor. The phase is the oscillator's own,
    /// summed in f32 as it sums it: worked out exactly from the sample's
    /// number instead, the positions left the oscillator's by up to 5e-6 of
    /// a cycle within a block and came back at the next (a path that joined
    /// was 1.2e-3 off one running all along, 2026-11-26).
    fn render_steady(self: *WarpEdges, comptime f: u8, comptime probe: Probe, b: Block, out: []f32) void {
        var shape = Shape.of(self.wave, b.slots);
        var delta = lead_of(f) * b.inc - self.offset;
        delta -= @round(delta);
        const slope = delta / @max(@as(f32, @floatFromInt(out.len)), CATCH_UP);
        const d = step_of(b.inc + slope, f);
        var hot = Hot{ .offset = self.offset, .last = self.last, .past = self.past };
        var phase = b.phase;
        var high: [4 * oversampling.BLOCK_SIZE]f32 = undefined;
        for (0..out.len) |i| {
            const offset = self.offset + @as(f32, @floatFromInt(i)) * slope;
            high[f * i ..][0..f].* = self.generate(f, probe, &hot, &shape, phase + offset, d);
            phase += b.inc;
            phase = oscillator.in_cycle(phase);
        }
        self.decimate_block(f, high[0 .. f * out.len], out);
        self.offset = wrapped(self.offset + @as(f32, @floatFromInt(out.len)) * slope);
        self.last = hot.last;
        self.past = hot.past;
    }

    fn start(self: *WarpEdges, comptime f: u8, comptime exact: bool, shape: *Shape, phase: f32, inc: f32) void {
        self.residual = .{blep_mod.SyncBlep{}} ** MAX_FACTOR;
        self.down_a = .{};
        self.down_b = .{};
        self.wave = shape.naive;
        self.factor = f;
        self.running = true;
        self.offset = wrapped(lead_of(f) * inc);
        self.sides = .{};
        // As if it had run for PRIME samples at this pitch already, the
        // oscillator's phase going on as it does.
        const d = step_of(inc, f);
        self.past = .{d} ** 3;
        // Each position worked out back from the phase: summed on from
        // PRIME samples before, the positions were up to 3e-6 of a cycle
        // off the oscillator's own past, and the residuals of the edges in
        // that time put a path that joins a held tone 3.7e-4 off one that ran
        // all along, at every rate the same (2026-11-26).
        self.last = wrapped(phase - @as(f32, @floatFromInt(PRIME)) * inc - d + self.offset);
        var hot = Hot{ .offset = self.offset, .last = self.last, .past = self.past };
        for (0..PRIME) |k| {
            const before = wrapped(phase - @as(f32, @floatFromInt(PRIME - k)) * inc);
            _ = self.decimate_one(f, self.generate(f, .{ .exact = exact }, &hot, shape, before + hot.offset, d));
        }
        self.offset = hot.offset;
        self.last = hot.last;
        self.past = hot.past;
    }

    pub inline fn wrapped(x: f32) f32 {
        const w = x - @floor(x);
        return if (w >= 1.0 or !(w >= 0.0)) 0.0 else w;
    }

    pub inline fn step_of(per_sample: f32, comptime f: u8) f32 {
        // Forwards always, and no more than one edge of a kind in a step.
        return @max(1.0e-9, @min(per_sample * (1.0 / @as(f32, @floatFromInt(f))), 0.49));
    }

    /// One sample of the warped wave: the generator at `base` (the
    /// oscillator's phase and the offset), `d` a step at its own rate.
    inline fn generate(self: *WarpEdges, comptime f: u8, comptime probe: Probe, hot: *Hot, shape: *Shape, base: f32, d: f32) [f]f32 {
        const ff: f32 = @floatFromInt(f);
        const p0 = hot.past[0];
        const p1 = hot.past[1];
        const p2 = hot.past[2];
        var last = hot.last;
        var out: [f]f32 = undefined;
        inline for (0..f) |j| {
            const jf: f32 = @floatFromInt(j);
            const at = wrapped(base + jf * d);
            // The edges on the way from the last position, the earliest
            // first: the residuals of the reads from this one on.
            if (probe.edges) {
                if (at < last - 0.5) {
                    // Over the end of a cycle: what is left of the old one, then the new.
                    const way = at + 1.0 - last;
                    for (0..shape.count) |k| {
                        if (shape.pos[k] > last) self.edge(f, j, shape, k, (at + 1.0 - shape.pos[k]) / way, d);
                    }
                    for (0..shape.count) |k| {
                        if (shape.pos[k] <= at) self.edge(f, j, shape, k, (at - shape.pos[k]) / way, d);
                    }
                } else {
                    for (0..shape.count) |k| {
                        if (shape.pos[k] > last and shape.pos[k] <= at) self.edge(f, j, shape, k, (at - shape.pos[k]) / (at - last), d);
                    }
                }
            }
            last = at;

            // The naive wave D samples back, where the residuals have their
            // edges: j steps of this sample, all of the two before and the
            // rest of the third.
            const rest: f32 = comptime D * ff - jf - ff - ff;
            var late = at - jf * d - ff * p0 - ff * p1 - rest * p2;
            late -= @floor(late);
            if (late >= 1.0) late = 0.0;
            // Through the phase warps; a read next to a step on the side
            // that its residual has it on.
            var x = if (probe.exact) shape.phase.apply_exact(late) else shape.phase.apply(late);
            if (self.sides.count > 0) x = self.sides.place(x, 0);
            const wave_part = if (!probe.wave)
                late
            else if (probe.exact)
                shape.chain.apply_exact(oscillator.sync_value(shape.naive, x))
            else
                shape.chain.apply(oscillator.sync_value(shape.naive, x));
            out[j] = wave_part + (if (probe.residual) self.residual[j].read() else 0.0);
        }
        hot.last = last;
        hot.past = .{ d, p0, p1 };
        return out;
    }

    /// One sample at the sample rate from the `f` of the generator.
    inline fn decimate_one(self: *WarpEdges, comptime f: u8, v: [f]f32) f32 {
        switch (f) {
            1 => return v[0],
            2 => return self.down_b.step(v[0], v[1]),
            else => {
                const first = self.down_a.step(v[0], v[1]);
                return self.down_b.step(first, self.down_a.step(v[2], v[3]));
            },
        }
    }

    /// A block at the sample rate from the generator's samples at `f`
    /// times it: each half-band stage over the whole block in turn, the
    /// same calls on each filter in the same order as decimate_one. Mixed in
    /// with the generator a sample at a time, each tick (24 products summed
    /// one after the other) waited on the one before, and at four times the
    /// rate two of them in a row: 70 ns a sample (2026-11-26).
    fn decimate_block(self: *WarpEdges, comptime f: u8, high: []const f32, out: []f32) void {
        switch (f) {
            1 => @memcpy(out, high[0..out.len]),
            2 => self.down_b.block(high, out),
            else => {
                var mid: [2 * oversampling.BLOCK_SIZE]f32 = undefined;
                self.down_a.block(high, mid[0 .. 2 * out.len]);
                self.down_b.block(mid[0 .. 2 * out.len], out);
            },
        }
    }

    /// Edge `k` of the shape, `since` steps before read `j` of this
    /// sample, `d` a step at the generator's rate.
    noinline fn edge(self: *WarpEdges, comptime f: u8, comptime j: usize, shape: *Shape, k: usize, since: f32, d: f32) void {
        const jump = shape.jumps_at(k);
        // The phase a sample of the sample rate: the residuals are its.
        const base = d * @as(f32, @floatFromInt(f));
        self.add(f, j, since, shape.step[k], jump.value, base * jump.slope, base * base * jump.curve);
    }

    /// An edge `since` steps of the generator before its read `next_read`
    /// of this sample: into each of the residuals, as far before the read
    /// of that one comes next.
    fn add(self: *WarpEdges, comptime f: u8, comptime next_read: usize, since: f32, step: Step, value: f32, slope: f32, curve: f32) void {
        const ff: f32 = @floatFromInt(f);
        // The reads of the naive wave before the edge: those whose residual
        // still has the ideal step ahead, by the comparison made there
        // (SyncBlep.add: tap + since < D).
        var reads: u8 = 0;
        while (reads < 4 * MAX_FACTOR) : (reads += 1) {
            const before = std.math.clamp((@as(f32, @floatFromInt(reads % f)) + since) / ff, 0.0, 1.0);
            if (!(@as(f32, @floatFromInt(reads / f)) + before < D)) break;
        }
        // A step of the value: the reads of it take its side (place).
        if (step != .none) self.sides.expect(reads, step == .half, 0);
        inline for (0..f) |r| {
            const steps_on = (r + f - next_read) % f;
            self.residual[r].add_edge((@as(f32, @floatFromInt(steps_on)) + since) / ff, value, slope, curve);
        }
    }
};

// ══════════════════════════════════════════════════════════════════════
// TESTS
// ══════════════════════════════════════════════════════════════════════

const spectrum_mod = @import("utilities/spectrum.zig");

const RATE: f64 = 48_000.0;
const SPECTRUM: usize = 1 << 16;
/// A tone whose period and whose folded partials all lie on lines of the
/// spectrum: 2857 is prime, so no partial below the 65536th folds onto a
/// partial. 2092.5 Hz, the C7 the rig plays (2093.0 Hz).
const TONE_LINE: usize = 2857;

fn slot_of(mode: warp.WaveWarpMode, amount: f32) voice.WarpSlotState {
    const c = warp.wave_coeffs(mode, amount);
    return .{ .wave_mode = @intFromEnum(mode), .amount = amount, .wave_gain = c.gain, .wave_norm = c.norm };
}

const Folded = struct {
    /// The largest line that is no partial, below 20 kHz, under the strongest partial.
    line_db: f64,
    /// All that is no partial below 20 kHz, under all partials there.
    sum_db: f64,
};

/// A test oscillator: its phase goes on as the engine's does, and the path
/// renders it a block at a time.
const Held = struct {
    path: WarpEdges = undefined,
    phase: f32,
    out: [oversampling.BLOCK_SIZE]f32 = undefined,
    weight: [oversampling.BLOCK_SIZE]f32 = undefined,

    fn at(phase: f32) Held {
        var held = Held{ .phase = phase };
        held.path.note_start();
        return held;
    }

    /// A block of `n` samples (out[0..n], weight[0..n]); whether the path took part.
    fn block(self: *Held, wave: oscillator.WaveType, slots: [SLOTS]voice.WarpSlotState, factor: u8, inc: f32, pitch: ?[]const f32, n: usize) bool {
        const on = self.path.render(.{ .wave = wave, .slots = slots, .factor = factor, .phase = self.phase, .inc = inc, .pitch = pitch }, self.out[0..n], self.weight[0..n]);
        for (0..n) |i| {
            self.phase += if (pitch) |p| inc * p[i] else inc;
            if (self.phase >= 1.0) self.phase -= 1.0;
        }
        return on;
    }
};

/// A held tone at line `line` of the spectrum through the path, and what of
/// it is not a partial.
fn folded(naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState, factor: u8, line: usize) !Folded {
    const allocator = std.testing.allocator;
    const re = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(im);
    @memset(im, 0.0);
    const inc: f32 = @as(f32, @floatFromInt(line)) / @as(f32, @floatFromInt(SPECTRUM));
    const wave: oscillator.WaveType = switch (naive) {
        .saw => .saw,
        .square => .square,
        .triangle => .triangle,
        .sine => .sine,
    };
    var held = Held.at(0.0);
    // A period of the spectrum to settle, then the one measured.
    var n: usize = 0;
    while (n < 2 * SPECTRUM) : (n += oversampling.BLOCK_SIZE) {
        std.debug.assert(held.block(wave, slots, factor, inc, null, oversampling.BLOCK_SIZE));
        for (held.out, held.weight, 0..) |y, w, k| {
            std.debug.assert(w == 1.0);
            if (n + k >= SPECTRUM) re[n + k - SPECTRUM] = y;
        }
    }
    spectrum_mod.transform(re, im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(SPECTRUM)) / RATE);
    var strongest: f64 = 0.0;
    var partials: f64 = 0.0;
    var largest: f64 = 0.0;
    var rest: f64 = 0.0;
    for (1..top + 1) |k| {
        const power = re[k] * re[k] + im[k] * im[k];
        if (k % line == 0) {
            strongest = @max(strongest, power);
            partials += power;
        } else {
            largest = @max(largest, power);
            rest += power;
        }
    }
    return .{
        .line_db = 10.0 * @log10(largest / strongest + 1e-30),
        .sum_db = 10.0 * @log10(rest / partials + 1e-30),
    };
}

test "warp edges: a saw at C7 folded hard folds back 65 dB under its partials at the sample rate, 90 dB at twice and four times (#530)" {
    // sin(3.5 pi s), what the rig plays (quality_tiers.py, ALIAS_FOLD 0.7).
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.7), .{} };
    std.debug.print("\n", .{});
    const floors = [_]f64{ -65.0, -90.0, -90.0 };
    for ([_]u8{ 1, 2, 4 }, floors) |factor, floor| {
        const got = try folded(.saw, slots, factor, TONE_LINE);
        std.debug.print("    [#530] saw at C7, fold 0.7, {d} times the rate: largest folded line {d:.1} dB, all folded {d:.1} dB\n", .{ factor, got.line_db, got.sum_db });
        try std.testing.expect(got.line_db < floor);
        try std.testing.expect(got.sum_db < floor + 3.0);
    }
}

test "warp edges: every fold and clip, alone and one behind the other, on a saw and a square, 60 dB under the partials at the sample rate (#530)" {
    const Case = struct { name: []const u8, naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState, line: usize };
    // 1429 and 719 are prime: 1046.6 Hz (C6) and 526.6 Hz.
    const cases = [_]Case{
        .{ .name = "saw, fold 0.5", .naive = .saw, .slots = .{ slot_of(.fold, 0.5), .{} }, .line = TONE_LINE },
        .{ .name = "saw, fold 0.07", .naive = .saw, .slots = .{ slot_of(.fold, 0.07), .{} }, .line = TONE_LINE },
        .{ .name = "saw, fold 0.98", .naive = .saw, .slots = .{ slot_of(.fold, 0.98), .{} }, .line = 1429 },
        // At this pitch one sample in 65536 was on the wrong side of its
        // edge: all that folded back lay 39.8 dB under the partials.
        .{ .name = "saw at C6, fold 0.7", .naive = .saw, .slots = .{ slot_of(.fold, 0.7), .{} }, .line = 1429 },
        .{ .name = "saw at 526.6 Hz, fold 0.9", .naive = .saw, .slots = .{ slot_of(.fold, 0.9), .{} }, .line = 719 },
        .{ .name = "saw, clip 0.7", .naive = .saw, .slots = .{ slot_of(.clip, 0.7), .{} }, .line = TONE_LINE },
        .{ .name = "saw, clip 0.3 then fold 0.4", .naive = .saw, .slots = .{ slot_of(.clip, 0.3), slot_of(.fold, 0.4) }, .line = 1429 },
        .{ .name = "saw, fold 0.4 then clip 0.6", .naive = .saw, .slots = .{ slot_of(.fold, 0.4), slot_of(.clip, 0.6) }, .line = 1429 },
        .{ .name = "square, fold 0.7", .naive = .square, .slots = .{ slot_of(.fold, 0.7), .{} }, .line = TONE_LINE },
        .{ .name = "square, clip 0.5", .naive = .square, .slots = .{ slot_of(.clip, 0.5), .{} }, .line = 719 },
    };
    std.debug.print("\n", .{});
    var worst: f64 = -400.0;
    for (cases) |case| {
        const got = try folded(case.naive, case.slots, 1, case.line);
        std.debug.print("    [#530] {s}: largest folded line {d:.1} dB, all folded {d:.1} dB\n", .{ case.name, got.line_db, got.sum_db });
        worst = @max(worst, @max(got.line_db, got.sum_db - 3.0));
    }
    try std.testing.expect(worst < -60.0);
}

test "warp edges: the derivatives the jumps are worked out from are those of the warps (#530)" {
    const chains = [_][SLOTS]voice.WarpSlotState{
        .{ slot_of(.fold, 0.7), .{} },
        .{ slot_of(.clip, 0.4), .{} },
        .{ slot_of(.clip, 0.3), slot_of(.fold, 0.4) },
        .{ slot_of(.fold, 0.06), slot_of(.clip, 0.9) },
    };
    for (chains) |slots| {
        const chain = Chain.of(slots);
        for ([_]f64{ -1.0, -0.3, 0.6, 1.0 }) |at| {
            const h = 1.0e-4;
            const lo = chain.jet(at - h);
            const mid = chain.jet(at);
            const hi = chain.jet(at + h);
            const d1 = (hi.v - lo.v) / (2.0 * h);
            const d2 = (hi.v - 2.0 * mid.v + lo.v) / (h * h);
            try std.testing.expect(@abs(mid.d1 - d1) < 1e-4 * (1.0 + @abs(d1)));
            try std.testing.expect(@abs(mid.d2 - d2) < 1e-3 * (1.0 + @abs(d2)));
            // And the value is what the samples get, to the warps' own error.
            const at32: f32 = @floatCast(at);
            try std.testing.expect(@abs(mid.v - @as(f64, chain.apply(at32))) < 1e-3);
        }
    }
}

/// The amplitude and the phase (in cycles) of line `line` in `samples`.
fn line_of(samples: []const f32, line: usize) struct { amplitude: f64, cycles: f64 } {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    const n: f64 = @floatFromInt(samples.len);
    for (samples, 0..) |x, i| {
        const w = 2.0 * std.math.pi * @as(f64, @floatFromInt(line)) * @as(f64, @floatFromInt(i)) / n;
        re += x * @cos(w);
        im -= x * @sin(w);
    }
    return .{ .amplitude = 2.0 * @sqrt(re * re + im * im) / n, .cycles = std.math.atan2(im, re) / (2.0 * std.math.pi) };
}

test "warp edges: at every rate the wave is at the oscillator's phase, to a hundredth of a sample (#530)" {
    // A fold so slight that the wave is the saw: the first partial of a saw
    // 2 p - 1 from phase 0 is -(2 / pi) sin(2 pi f t). What leaves the path
    // is compared with that, the path started in the middle of the tone.
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.0001), .{} };
    const line: usize = 61; // 357 Hz in 8192 samples
    const n: usize = 8192;
    const inc: f32 = @as(f32, @floatFromInt(line)) / @as(f32, @floatFromInt(n));
    std.debug.print("\n", .{});
    for ([_]u8{ 1, 2, 4 }) |factor| {
        var out: [n]f32 = undefined;
        // From a phase of 0.3 on, so that the first samples are off the saw's return.
        var held = Held.at(0.3);
        var k: usize = 0;
        while (k < n) : (k += oversampling.BLOCK_SIZE) {
            _ = held.block(.saw, slots, factor, inc, null, oversampling.BLOCK_SIZE);
            @memcpy(out[k..][0..oversampling.BLOCK_SIZE], &held.out);
        }
        const first = line_of(&out, line);
        // -(2 / pi) sin, 0.3 of a cycle on: a cosine a quarter of a cycle further.
        var off = first.cycles - 0.25 - 0.3;
        off -= @round(off);
        const samples_off = off / @as(f64, inc);
        std.debug.print("    [#530] {d} times the rate: first partial {d:.5} (a saw: {d:.5}), {d:.4} samples from the oscillator's phase\n", .{ factor, first.amplitude, 2.0 / std.math.pi, samples_off });
        try std.testing.expect(@abs(first.amplitude - 2.0 / std.math.pi) < 0.002);
        try std.testing.expect(@abs(samples_off) < 0.01);
        // From its first sample on: the path starts as if it had run before.
        try std.testing.expect(@abs(out[0] - (2.0 * 0.3 - 1.0)) < 0.05);
    }
}

test "warp edges: a path that starts under a held tone, or has followed a jump of the pitch, is where one running all along is (#530)" {
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.3), .{} };
    const no_warp = [SLOTS]voice.WarpSlotState{ .{}, .{} };
    const len = oversampling.BLOCK_SIZE;
    // An octave up at once, in the middle of block 23 (sample 3008): the
    // pitch ramp of that block is 1 and then 2.
    var octave: [len]f32 = undefined;
    for (&octave, 0..) |*x, i| x.* = if (i < len / 2) 1.0 else 2.0;
    const twice = [_]f32{2.0} ** len;
    const inc: f32 = 220.0 / 48_000.0;
    std.debug.print("\n", .{});
    for ([_]u8{ 1, 2, 4 }) |factor| {
        // `all_along` from the note's start; `joins` is wanted from block 8
        // to 39 (samples 1024 to 5119); `late_start` is a note that starts
        // at block 35, 1472 samples after the octave. All three are the same
        // oscillator, at the same phase.
        var all_along = Held.at(0.3);
        var joins = Held.at(0.3);
        var late_start = Held.at(0.3);
        var joins_off: f32 = 0.0;
        // Where it was largest: the sample, the weight there, and the two values.
        var joins_at: usize = 0;
        var joins_w: f32 = 0.0;
        var joins_pair = [2]f32{ 0.0, 0.0 };
        var late_off: f32 = 0.0;
        var loudest: f32 = 0.0;
        // Samples of the table alone, of the two blended, of the path alone.
        var table: usize = 0;
        var both: usize = 0;
        var edges: usize = 0;
        for (0..50) |blk| {
            const pitch: ?[]const f32 = if (blk < 23) null else if (blk == 23) &octave else &twice;
            if (blk == 35) late_start.phase = all_along.phase;
            try std.testing.expect(all_along.block(.saw, slots, factor, inc, pitch, len));
            _ = joins.block(.saw, if (blk >= 8 and blk < 40) slots else no_warp, factor, inc, pitch, len);
            const late = blk >= 35 and late_start.block(.saw, slots, factor, inc, pitch, len);
            if (blk >= 35) try std.testing.expect(late);
            for (0..len) |i| {
                const whole = all_along.out[i];
                try std.testing.expect(all_along.weight[i] == 1.0);
                loudest = @max(loudest, @abs(whole));
                const w = joins.weight[i];
                if (w == 0.0) table += 1 else if (w == 1.0) edges += 1 else both += 1;
                if (w > 0.0) {
                    // From its first sample on, while it is still faded in, and
                    // across the jump of the pitch (the two were drawn to it
                    // from the same place). Going out it renders the warps of its
                    // block, none: it is the plain saw then, not the one compared.
                    const own = joins.out[i];
                    if (blk >= 8 and blk < 40 and @abs(own - whole) > joins_off) {
                        joins_off = @abs(own - whole);
                        joins_at = blk * len + i;
                        joins_w = w;
                        joins_pair = .{ own, whole };
                    }
                    // What it is blended with has no say in where it is.
                    const blended = 0.25 + w * (own - 0.25);
                    try std.testing.expect(blended >= @min(0.25, own) - 1e-6 and blended <= @max(0.25, own) + 1e-6);
                }
                if (late) {
                    try std.testing.expect(late_start.weight[i] == 1.0);
                    late_off = @max(late_off, @abs(late_start.out[i] - whole));
                }
            }
        }
        std.debug.print("    [#530] {d} times the rate: a path that joins is {e:.1} off the one running all along (at sample {d}, block {d} sample {d}, weight {d:.3}: {d:.6} against {d:.6}), a note started 1472 samples after the octave {e:.1}; loudest sample {d:.3}; table {d}, both {d}, path {d} samples\n", .{ factor, joins_off, joins_at, joins_at / len, joins_at % len, joins_w, joins_pair[0], joins_pair[1], late_off, loudest, table, both, edges });
        // The filters and the residuals of a path that starts hold what
        // those of one running hold.
        try std.testing.expect(joins_off < 1e-3);
        // Drawn in after the octave, the path is where a fresh one is.
        try std.testing.expect(late_off < 1e-3);
        // And the octave made nothing louder than the wave is: a
        // minimum-phase step goes a fifth of its height over its end, here
        // a step from -1 to 1.
        try std.testing.expect(loudest < 1.5);
        // 96 samples in, 96 out; the table before (1024) and after (1280 less the fade).
        try std.testing.expect(table >= 1024 + 1280 - 100);
        try std.testing.expect(both >= 2 * 94 and both <= 2 * 97);
    }
}

/// Nanoseconds a block of 128 samples of `run` takes, the median of 15
/// measurements of `rounds` blocks each.
fn block_ns(comptime Run: type, run: *Run, rounds: usize) u64 {
    var times: [15]u64 = undefined;
    for (0..rounds) |_| run.block();
    for (&times) |*t| {
        var timer = std.time.Timer.start() catch unreachable;
        for (0..rounds) |_| run.block();
        t.* = timer.read() / rounds;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    return times[times.len / 2];
}

/// Two runs measured in turn, 15 rounds of `rounds` blocks each, the one
/// first that went second before: the host slows down and speeds up while a
/// benchmark runs, and measured one after the other two ways of the same
/// work were up to 1.4 times apart in one run and not in the next
/// (2026-11-26). The medians of each, and the median of the rounds' ratios.
fn paired_ns(comptime A: type, a: *A, comptime B: type, b: *B, rounds: usize) struct { a: u64, b: u64, ratio: f64 } {
    var a_times: [15]u64 = undefined;
    var b_times: [15]u64 = undefined;
    var ratios: [15]f64 = undefined;
    for (0..rounds) |_| {
        a.block();
        b.block();
    }
    for (0..15) |r| {
        var timer = std.time.Timer.start() catch unreachable;
        if (r % 2 == 0) {
            for (0..rounds) |_| a.block();
            a_times[r] = timer.read() / rounds;
            timer.reset();
            for (0..rounds) |_| b.block();
            b_times[r] = timer.read() / rounds;
        } else {
            for (0..rounds) |_| b.block();
            b_times[r] = timer.read() / rounds;
            timer.reset();
            for (0..rounds) |_| a.block();
            a_times[r] = timer.read() / rounds;
        }
        ratios[r] = @as(f64, @floatFromInt(b_times[r])) / @as(f64, @floatFromInt(@max(a_times[r], 1)));
    }
    std.mem.sort(u64, &a_times, {}, std.sort.asc(u64));
    std.mem.sort(u64, &b_times, {}, std.sort.asc(u64));
    std.mem.sort(f64, &ratios, {}, std.sort.asc(f64));
    return .{ .a = a_times[7], .b = b_times[7], .ratio = ratios[7] };
}

test "benchmark: warp edges, a folded saw at C7, against the table and the oversampler at each tier (#530)" {
    const builtin = @import("builtin");
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const rounds: usize = if (strict) 2000 else 20;
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.7), .{} };
    const inc: f32 = 2093.0045 / 48_000.0;
    const n = oversampling.BLOCK_SIZE;

    // The way before at Eco: the saw of the mip table, the warp on it.
    const Table = struct {
        chain: Chain,
        phase: f32 = 0.0,
        out: [n]f32 = undefined,
        warp: bool,
        fn block(self: *@This()) void {
            const mip = oscillator.select_mip_level(inc);
            for (&self.out) |*y| {
                const raw = oscillator.read_sample(.saw, mip, self.phase);
                y.* = if (self.warp) self.chain.apply(raw) else raw;
                self.phase += inc;
                if (self.phase >= 1.0) self.phase -= 1.0;
            }
            std.mem.doNotOptimizeAway(&self.out);
        }
    };
    // The way before at High and Ultra: the table's saw up, warped, down
    // (Engine.oversample_warp).
    const Oversampled = struct {
        chain: Chain,
        four: bool,
        os: oversampling.Oversampler4x = oversampling.Oversampler4x.init(),
        phase: f32 = 0.0,
        dry: [n]f32 = undefined,
        up: [n * 4]f32 = undefined,
        out: [n]f32 = undefined,
        fn block(self: *@This()) void {
            const mip = oscillator.select_mip_level(inc);
            for (&self.dry) |*y| {
                y.* = oscillator.read_sample(.saw, mip, self.phase);
                self.phase += inc;
                if (self.phase >= 1.0) self.phase -= 1.0;
            }
            const up = if (self.four) self.up[0 .. n * 4] else self.up[0 .. n * 2];
            if (self.four) self.os.upsample_4x(&self.dry, up) else self.os.upsample_2x_only(&self.dry, up);
            for (up) |*x| x.* = self.chain.apply(x.*);
            if (self.four) self.os.downsample_4x(up, &self.out) else self.os.downsample_2x_only(up, &self.out);
            std.mem.doNotOptimizeAway(&self.out);
        }
    };
    // This path, at the rate of a tier.
    const Edges = struct {
        slots: [SLOTS]voice.WarpSlotState,
        factor: u8,
        path: WarpEdges = undefined,
        phase: f32 = 0.0,
        out: [n]f32 = undefined,
        weight: [n]f32 = undefined,
        fn block(self: *@This()) void {
            _ = self.path.render(.{ .wave = .saw, .slots = self.slots, .factor = self.factor, .phase = self.phase, .inc = inc }, &self.out, &self.weight);
            for (0..n) |_| {
                self.phase += inc;
                if (self.phase >= 1.0) self.phase -= 1.0;
            }
            std.mem.doNotOptimizeAway(&self.out);
            std.mem.doNotOptimizeAway(&self.weight);
        }
    };

    const chain = Chain.of(slots);
    var plain = Table{ .chain = chain, .warp = false };
    var table = Table{ .chain = chain, .warp = true };
    var os2 = Oversampled{ .chain = chain, .four = false };
    var os4 = Oversampled{ .chain = chain, .four = true };
    var edges: [3]Edges = undefined;
    for (&edges, [_]u8{ 1, 2, 4 }) |*e, factor| {
        e.* = .{ .slots = slots, .factor = factor };
        e.path.note_start();
    }
    // Each way of a tier measured in turn with the way it replaces.
    const eco_old = paired_ns(Table, &plain, Table, &table, rounds);
    const eco = paired_ns(Oversampled, &os2, Edges, &edges[0], rounds);
    const high = paired_ns(Oversampled, &os2, Edges, &edges[1], rounds);
    const ultra = paired_ns(Oversampled, &os4, Edges, &edges[2], rounds);

    std.debug.print("\n  [#530] a saw at C7 through fold 0.7, ns per block of 128 (mode={s}), each pair measured in turn:\n", .{@tagName(builtin.mode)});
    std.debug.print("    the table's saw, no warp {d}; with the warp (Eco before) {d}\n", .{ eco_old.a, eco_old.b });
    std.debug.print("    Eco   now (edges at 1x) {d} against High before (table, 2x oversampled) {d}: {d:.3} of it\n", .{ eco.b, eco.a, eco.ratio });
    std.debug.print("    High  now (edges at 2x) {d} against High before (table, 2x oversampled) {d}: {d:.3} of it\n", .{ high.b, high.a, high.ratio });
    std.debug.print("    Ultra now (edges at 4x) {d} against Ultra before (table, 4x oversampled) {d}: {d:.3} of it\n", .{ ultra.b, ultra.a, ultra.ratio });
    if (!strict) return;
    // High and Ultra no dearer than the oversampler they replace; Eco, now
    // far better than High was (64 against 33 dB), no dearer than it.
    try std.testing.expect(eco.ratio <= 1.0);
    try std.testing.expect(high.ratio <= 1.0);
    try std.testing.expect(ultra.ratio <= 1.0);
}

test "benchmark: warp edges, where the time of the path goes: per sample and per edge (#530)" {
    // No budget here; it splits the cost the benchmark above measures. At
    // C7 an edge comes every 23 samples, at C4 every 183: the difference of
    // the two is the edges' part. The two parts of an edge are measured on
    // their own: the jumps of the warps (f64 sin and cos) and the residuals
    // added into the taps of each rate.
    const builtin = @import("builtin");
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const rounds: usize = if (strict) 2000 else 20;
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.7), .{} };
    const n = oversampling.BLOCK_SIZE;

    const Edges = struct {
        slots: [SLOTS]voice.WarpSlotState,
        factor: u8,
        inc: f32,
        path: WarpEdges = undefined,
        phase: f32 = 0.0,
        out: [n]f32 = undefined,
        weight: [n]f32 = undefined,
        fn block(self: *@This()) void {
            _ = self.path.render(.{ .wave = .saw, .slots = self.slots, .factor = self.factor, .phase = self.phase, .inc = self.inc }, &self.out, &self.weight);
            for (0..n) |_| {
                self.phase += self.inc;
                if (self.phase >= 1.0) self.phase -= 1.0;
            }
            std.mem.doNotOptimizeAway(&self.out);
            std.mem.doNotOptimizeAway(&self.weight);
        }
    };
    const JumpCalls = struct {
        slots: [SLOTS]voice.WarpSlotState,
        sink: f32 = 0.0,
        fn block(self: *@This()) void {
            // 128 calls, so that the median is per call / 128.
            for (0..n) |k| {
                var nudged = self.slots;
                nudged[0].wave_gain += @as(f32, @floatFromInt(k & 1)) * 1e-6;
                var shape = Shape.of(.saw, nudged);
                const j = shape.jumps_at(0);
                self.sink += j.value + j.slope + j.curve;
            }
            std.mem.doNotOptimizeAway(&self.sink);
        }
    };
    // One residual of one edge: a step, a kink and a bend (at a rate of
    // f an edge goes into f of them).
    const Add = struct {
        blep: blep_mod.SyncBlep = .{},
        k: usize = 0,
        fn block(self: *@This()) void {
            for (0..n) |_| {
                self.k +%= 1;
                self.blep.add_edge(@as(f32, @floatFromInt(self.k % 97)) / 97.0, -2.0, 0.3, 0.01);
                _ = self.blep.read();
            }
            std.mem.doNotOptimizeAway(&self.blep.residual);
        }
    };

    // Each part left out in turn, at the sample rate and at four times it.
    const Probed = struct {
        fn ns(comptime f: u8, comptime probe: Probe, slots_of: [SLOTS]voice.WarpSlotState, inc: f32, rounds_of: usize) u64 {
            const Run = struct {
                slots: [SLOTS]voice.WarpSlotState,
                inc: f32,
                path: WarpEdges = undefined,
                phase: f32 = 0.0,
                out: [n]f32 = undefined,
                weight: [n]f32 = undefined,
                fn block(self: *@This()) void {
                    if (!self.path.running) {
                        // Left out, the stage does not start it: start it once here.
                        self.path.note_start();
                        _ = self.path.render_probe(f, .{}, .{ .wave = .saw, .slots = self.slots, .factor = f, .phase = self.phase, .inc = self.inc }, &self.out, &self.weight);
                    }
                    _ = self.path.render_probe(f, probe, .{ .wave = .saw, .slots = self.slots, .factor = f, .phase = self.phase, .inc = self.inc }, &self.out, &self.weight);
                    for (0..n) |_| {
                        self.phase += self.inc;
                        if (self.phase >= 1.0) self.phase -= 1.0;
                    }
                    std.mem.doNotOptimizeAway(&self.out);
                }
            };
            var run = Run{ .slots = slots_of, .inc = inc };
            run.path.note_start();
            return block_ns(Run, &run, rounds_of);
        }
    };
    inline for (.{ 1, 4 }) |f| {
        inline for (.{ 261.6256, 2093.0045 }) |hz| {
            const inc: f32 = hz / 48_000.0;
            const full = Probed.ns(f, .{}, slots, inc, rounds);
            std.debug.print("    [#530] probe {d}x at {d:.0} Hz: all {d}; without stage {d}, edges {d}, wave {d}, residual {d}; none of these {d}\n", .{
                f,                                                        hz,                                                                                                      full,
                Probed.ns(f, .{ .stage = false }, slots, inc, rounds),    Probed.ns(f, .{ .edges = false }, slots, inc, rounds),                                                   Probed.ns(f, .{ .wave = false }, slots, inc, rounds),
                Probed.ns(f, .{ .residual = false }, slots, inc, rounds), Probed.ns(f, .{ .stage = false, .edges = false, .wave = false, .residual = false }, slots, inc, rounds),
            });
        }
    }

    std.debug.print("\n  [#530] the path of a saw through fold 0.7, ns per block of 128 (mode={s}):\n", .{@tagName(builtin.mode)});
    for ([_]u8{ 1, 2, 4 }) |factor| {
        var at_c7 = Edges{ .slots = slots, .factor = factor, .inc = 2093.0045 / 48_000.0 };
        var at_c4 = Edges{ .slots = slots, .factor = factor, .inc = 261.6256 / 48_000.0 };
        at_c7.path.note_start();
        at_c4.path.note_start();
        const c7 = block_ns(Edges, &at_c7, rounds);
        const c4 = block_ns(Edges, &at_c4, rounds);
        var add = Add{};
        const add_ns = block_ns(Add, &add, rounds) * factor;
        // Edges per block: 128 inc, C7 5.58, C4 0.70.
        const per_edge = @as(f64, @floatFromInt(c7 -| c4)) / (128.0 * (2093.0045 - 261.6256) / 48_000.0);
        std.debug.print("    {d}x: C7 {d}, C4 {d}; so {d:.0} a sample and {d:.0} an edge; the residuals of one edge alone {d:.1}\n", .{
            factor,                                                        c7,       c4,
            @as(f64, @floatFromInt(c4)) / 128.0 - 0.70 * per_edge / 128.0, per_edge, @as(f64, @floatFromInt(add_ns)) / 128.0,
        });
    }
    var jumps = JumpCalls{ .slots = slots };
    std.debug.print("    the jumps of the warps alone: {d:.1} a call\n", .{@as(f64, @floatFromInt(block_ns(JumpCalls, &jumps, rounds))) / 128.0});
}

test "warp edges: the half-band decimator a block at a time is the one a sample at a time, bit for bit, across blocks of every length (#530)" {
    var prng = std.Random.DefaultPrng.init(530);
    const random = prng.random();
    var by_block = HalfBand{};
    var by_sample = HalfBand{};
    const lengths = [_]usize{ 128, 1, 7, 64, 9, 128, 33, 256 };
    var worst: f32 = 0.0;
    for (lengths) |n| {
        var high: [4 * oversampling.BLOCK_SIZE]f32 = undefined;
        for (high[0 .. 2 * n]) |*x| x.* = random.float(f32) * 2.0 - 1.0;
        var out: [2 * oversampling.BLOCK_SIZE]f32 = undefined;
        by_block.block(high[0 .. 2 * n], out[0..n]);
        for (0..n) |k| {
            const one = by_sample.step(high[2 * k], high[2 * k + 1]);
            worst = @max(worst, @abs(one - out[k]));
        }
    }
    std.debug.print("\n    [#530] half-band a block at a time against a sample at a time: largest difference {e}\n", .{worst});
    try std.testing.expect(worst == 0.0);
    // And both are oversampling.HalfBandFilter fed by push and tick.
    var reference = oversampling.HalfBandFilter.init();
    var fresh = HalfBand{};
    var largest: f32 = 0.0;
    for (0..500) |_| {
        const even = random.float(f32) * 2.0 - 1.0;
        const odd = random.float(f32) * 2.0 - 1.0;
        reference.push(even);
        largest = @max(largest, @abs(reference.tick(odd) - fresh.step(even, odd)));
    }
    std.debug.print("    [#530] against HalfBandFilter: largest difference {e}\n", .{largest});
    try std.testing.expect(largest == 0.0);
}

test "warp edges: a held block and a block with a pitch ramp of ones are the same samples (#530)" {
    // The steady block works out its offset from the sample's number and
    // decimates the block at once; the general one goes a sample at a time.
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.3), .{} };
    const ones = [_]f32{1.0} ** oversampling.BLOCK_SIZE;
    const inc: f32 = 220.0 / 48_000.0;
    std.debug.print("\n", .{});
    for ([_]u8{ 1, 2, 4 }) |factor| {
        var steady = Held.at(0.3);
        var general = Held.at(0.3);
        var largest: f32 = 0.0;
        var at: usize = 0;
        for (0..12) |blk| {
            _ = steady.block(.saw, slots, factor, inc, null, oversampling.BLOCK_SIZE);
            _ = general.block(.saw, slots, factor, inc, &ones, oversampling.BLOCK_SIZE);
            for (steady.out, general.out, 0..) |a, b, i| {
                if (@abs(a - b) > largest) {
                    largest = @abs(a - b);
                    at = blk * oversampling.BLOCK_SIZE + i;
                }
            }
        }
        std.debug.print("    [#530] {d} times the rate: held against a ramp of ones, largest difference {e} at sample {d}\n", .{ factor, largest, at });
        try std.testing.expect(largest < 1e-5);
    }
}

test "warp edges: a path that joins away from an edge is where one running all along is, to the rounding of the phase (#530)" {
    // Joined right after the saw's return (start phase 0.3: at block 8 the
    // output is 1.5 samples past it), the joining path places that edge
    // from the phase worked out back from now and the running one from the
    // phase the oscillator summed in f32: a few parts in 10^8 of a cycle
    // apart, and 1e-5 to 1.5e-4 apart in the steep middle of the
    // band-limited step (1x to 4x; the generator runs 1.5, 12.5 and 18
    // samples ahead there, so more of the summing goes in). Half a period
    // on (start phase 0.8) no edge is near, and the two are the same but for
    // the rounding.
    const slots = [SLOTS]voice.WarpSlotState{ slot_of(.fold, 0.3), .{} };
    const no_warp = [SLOTS]voice.WarpSlotState{ .{}, .{} };
    const inc: f32 = 220.0 / 48_000.0;
    const len = oversampling.BLOCK_SIZE;
    std.debug.print("\n", .{});
    for ([_]u8{ 1, 2, 4 }) |factor| {
        var off_at = [2]f32{ 0.0, 0.0 };
        for ([_]f32{ 0.3, 0.8 }, 0..) |phase, which| {
            var all_along = Held.at(phase);
            var joins = Held.at(phase);
            for (0..10) |blk| {
                _ = all_along.block(.saw, slots, factor, inc, null, len);
                _ = joins.block(.saw, if (blk >= 8) slots else no_warp, factor, inc, null, len);
                if (blk >= 8) {
                    for (joins.out, all_along.out) |a, b| off_at[which] = @max(off_at[which], @abs(a - b));
                }
            }
        }
        std.debug.print("    [#530] {d} times the rate: joined 1.5 samples after the saw's return {e:.1} off, half a period on {e:.1}\n", .{ factor, off_at[0], off_at[1] });
        try std.testing.expect(off_at[1] < 1e-6);
    }
}

fn phase_slot(mode: warp.PhaseWarpMode, amount: f32) voice.WarpSlotState {
    return .{ .phase_mode = @intFromEnum(mode), .amount = amount };
}

test "warp edges: every phase warp on a saw, a square, a triangle and a sine folds back under the promise of each tier: 50 dB at the sample rate, 60 and 75 dB at two and four times (#530)" {
    const Case = struct { name: []const u8, naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState, line: usize };
    // C7 (2857) and C6 (1429), both prime.
    const cases = [_]Case{
        .{ .name = "saw, pwm 0.6", .naive = .saw, .slots = .{ phase_slot(.pwm, 0.6), .{} }, .line = TONE_LINE },
        .{ .name = "square, pwm 0.8", .naive = .square, .slots = .{ phase_slot(.pwm, 0.8), .{} }, .line = TONE_LINE },
        .{ .name = "square, mirror 0.5", .naive = .square, .slots = .{ phase_slot(.mirror, 0.5), .{} }, .line = 1429 },
        .{ .name = "triangle, pwm 0.9", .naive = .triangle, .slots = .{ phase_slot(.pwm, 0.9), .{} }, .line = TONE_LINE },
        .{ .name = "sine, phase distortion 0.8", .naive = .sine, .slots = .{ phase_slot(.phase_dist, 0.8), .{} }, .line = TONE_LINE },
        .{ .name = "sine, phase distortion 1.0", .naive = .sine, .slots = .{ phase_slot(.phase_dist, 1.0), .{} }, .line = 1429 },
        .{ .name = "saw, phase distortion 0.5", .naive = .saw, .slots = .{ phase_slot(.phase_dist, 0.5), .{} }, .line = 1429 },
        .{ .name = "saw, bend + 0.5", .naive = .saw, .slots = .{ phase_slot(.bend_pos, 0.5), .{} }, .line = TONE_LINE },
        .{ .name = "saw, bend - 0.2", .naive = .saw, .slots = .{ phase_slot(.bend_neg, 0.2), .{} }, .line = 1429 },
        .{ .name = "square, bend + 0.7", .naive = .square, .slots = .{ phase_slot(.bend_pos, 0.7), .{} }, .line = 1429 },
        .{ .name = "sine, bend + 0.4", .naive = .sine, .slots = .{ phase_slot(.bend_pos, 0.4), .{} }, .line = TONE_LINE },
        .{ .name = "triangle, mirror 0.7 then pwm 0.4", .naive = .triangle, .slots = .{ phase_slot(.mirror, 0.7), phase_slot(.pwm, 0.4) }, .line = 1429 },
        .{ .name = "saw, pwm 0.5 then fold 0.6", .naive = .saw, .slots = .{ phase_slot(.pwm, 0.5), slot_of(.fold, 0.6) }, .line = 1429 },
        .{ .name = "sine, phase distortion 0.6 then clip 0.5", .naive = .sine, .slots = .{ phase_slot(.phase_dist, 0.6), slot_of(.clip, 0.5) }, .line = 1429 },
        .{ .name = "triangle, fold 0.7", .naive = .triangle, .slots = .{ slot_of(.fold, 0.7), .{} }, .line = TONE_LINE },
    };
    const promises = [_]f64{ -50.0, -60.0, -75.0 };
    std.debug.print("\n", .{});
    var worst = [_]f64{ -400.0, -400.0, -400.0 };
    for (cases) |case| {
        for ([_]u8{ 1, 2, 4 }, 0..) |factor, tier| {
            const got = try folded(case.naive, case.slots, factor, case.line);
            std.debug.print("    [#530] {s}, {d}x: largest folded line {d:.1} dB, all folded {d:.1} dB\n", .{ case.name, factor, got.line_db, got.sum_db });
            worst[tier] = @max(worst[tier], got.line_db - promises[tier]);
        }
    }
    for (worst) |w| try std.testing.expect(w < 0.0);
}

/// The warped wave as the samples have it, at the oscillator's phase `p`.
fn sampled(shape: *const Shape, p: f64) f64 {
    var q = p - @floor(p);
    if (q >= 1.0) q = 0.0;
    const x = shape.phase.apply(@floatCast(q));
    return shape.chain.apply(oscillator.sync_value(shape.naive, x));
}

/// The value and the slope of the samples' wave at `at`, from one side
/// (`dir` 1: after, -1: before): the parabola through three points h, 2h
/// and 3h off, taken to `at`.
fn one_side(shape: *const Shape, at: f64, h: f64, dir: f64) struct { v: f64, d: f64 } {
    const f1 = sampled(shape, at + dir * h);
    const f2 = sampled(shape, at + dir * 2.0 * h);
    const f3 = sampled(shape, at + dir * 3.0 * h);
    return .{ .v = 3.0 * f1 - 3.0 * f2 + f3, .d = dir * (-5.0 * f1 + 8.0 * f2 - 3.0 * f3) / (2.0 * h) };
}

test "warp edges: the jumps at an edge are those of the warped wave from its two sides (#530)" {
    const Case = struct { naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState };
    const cases = [_]Case{
        .{ .naive = .saw, .slots = .{ phase_slot(.pwm, 0.6), slot_of(.fold, 0.5) } },
        .{ .naive = .square, .slots = .{ phase_slot(.mirror, 0.3), .{} } },
        .{ .naive = .triangle, .slots = .{ phase_slot(.phase_dist, 0.7), slot_of(.clip, 0.4) } },
        .{ .naive = .sine, .slots = .{ phase_slot(.bend_pos, 0.8), .{} } },
        .{ .naive = .sine, .slots = .{ phase_slot(.pwm, 0.2), phase_slot(.phase_dist, 0.5) } },
        .{ .naive = .saw, .slots = .{ phase_slot(.bend_neg, 0.6), slot_of(.clip, 0.7) } },
    };
    for (cases) |case| {
        var shape = Shape.of(case.naive, case.slots);
        try std.testing.expect(shape.count >= 1 and shape.at[0] == 0.0);
        for (0..shape.count) |k| {
            const at = shape.at[k];
            const h = 2.0e-4;
            const before = one_side(&shape, at, h, -1.0);
            const after = one_side(&shape, at, h, 1.0);
            const jump = shape.jumps_at(k);
            const scale = 1.0 + @abs(before.d) + @abs(after.d);
            const value_off = @abs((after.v - before.v) - jump.value);
            const slope_off = @abs((after.d - before.d) - jump.slope);
            if (!(value_off < 1e-3 * scale) or !(slope_off < 0.01 * scale)) {
                std.debug.print("\n    [#530] {s} {any}: edge {d} at {d:.6} ({s}): value jump {d:.5} from the samples, {d:.5} worked out; slope jump {d:.5}, {d:.5}\n", .{ @tagName(case.naive), case.slots, k, at, @tagName(shape.step[k]), after.v - before.v, jump.value, after.d - before.d, jump.slope });
            }
            try std.testing.expect(value_off < 1e-3 * scale);
            try std.testing.expect(slope_off < 0.01 * scale);
            // A step lies at a whole or a half of the warped phase.
            if (shape.step[k] == .half) try std.testing.expect(@abs(shape.phase.apply(shape.pos[k]) - 0.5) < 1e-4);
        }
    }
}

test "warp edges: a phase warp on the path has the partials of the warped wave, in level and in phase, where the table's way is off (#530)" {
    // 220 Hz in 16384 samples. The reference is the Fourier series of the
    // warped naive wave itself (its partials summed over 65536 points of a
    // cycle). The table's way, the band-limited wave read at the warped
    // phase, is not that wave: its band was cut before the warp (a saw
    // through PWM 0.7: partial 5 off by 0.0027 of a cycle, 2026-11-26).
    const n: usize = 16384;
    const line: usize = 75;
    const inc: f32 = @as(f32, @floatFromInt(line)) / @as(f32, @floatFromInt(n));
    const Case = struct { wave: oscillator.WaveType, naive: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState };
    const cases = [_]Case{
        .{ .wave = .saw, .naive = .saw, .slots = .{ phase_slot(.pwm, 0.7), .{} } },
        .{ .wave = .square, .naive = .square, .slots = .{ phase_slot(.mirror, 0.6), .{} } },
        .{ .wave = .triangle, .naive = .triangle, .slots = .{ phase_slot(.bend_neg, 0.5), .{} } },
        .{ .wave = .sine, .naive = .sine, .slots = .{ phase_slot(.phase_dist, 0.9), slot_of(.fold, 0.3) } },
    };
    oscillator.init_tables();
    std.debug.print("\n", .{});
    for (cases) |case| {
        var path: [n]f32 = undefined;
        var table: [n]f32 = undefined;
        var held = Held.at(0.0);
        var k: usize = 0;
        while (k < n) : (k += oversampling.BLOCK_SIZE) {
            _ = held.block(case.wave, case.slots, 1, inc, null, oversampling.BLOCK_SIZE);
            @memcpy(path[k..][0..oversampling.BLOCK_SIZE], &held.out);
        }
        const level = oscillator.select_mip_level(inc);
        const shape = Shape.of(case.naive, case.slots);
        var p: f32 = 0.0;
        for (&table) |*y| {
            y.* = shape.chain.apply(oscillator.read_sample(case.wave, level, shape.phase.apply(p)));
            p += inc;
            if (p >= 1.0) p -= 1.0;
        }
        var worst_db: f64 = 0.0;
        var worst_cycles: f64 = 0.0;
        var table_cycles: f64 = 0.0;
        for (1..9) |h| {
            // The series: sum over a cycle of the wave by e^(-2 pi i h x).
            var re: f64 = 0.0;
            var im: f64 = 0.0;
            const points = 1 << 16;
            for (0..points) |i| {
                const x = (@as(f64, @floatFromInt(i)) + 0.5) / points;
                const y = sampled(&shape, x);
                re += y * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(h)) * x);
                im -= y * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(h)) * x);
            }
            const amplitude = 2.0 * @sqrt(re * re + im * im) / points;
            const cycles = std.math.atan2(im, re) / (2.0 * std.math.pi);
            // The partials that carry the wave.
            if (amplitude < 0.02) continue;
            const a = line_of(&path, h * line);
            const b = line_of(&table, h * line);
            var off = a.cycles - cycles;
            off -= @round(off);
            var table_off = b.cycles - cycles;
            table_off -= @round(table_off);
            worst_db = @max(worst_db, @abs(20.0 * @log10(a.amplitude / amplitude)));
            worst_cycles = @max(worst_cycles, @abs(off));
            table_cycles = @max(table_cycles, @abs(table_off));
        }
        std.debug.print("    [#530] {s} {s}: the path's partials within {d:.4} dB and {d:.5} of a cycle of the series; the table's way {d:.5} of a cycle\n", .{ @tagName(case.wave), @tagName(@as(warp.PhaseWarpMode, @enumFromInt(case.slots[0].phase_mode))), worst_db, worst_cycles, table_cycles });
        try std.testing.expect(worst_db < 0.05);
        try std.testing.expect(worst_cycles < 5e-4);
    }
}

test "mean: a warped wave's mean over a cycle, against a sum of a million points; the basic waves 0, a bend and a PWM off zero (#530)" {
    const Case = struct { wave: oscillator.SyncWave, slots: [SLOTS]voice.WarpSlotState };
    const bend: voice.WarpSlotState = .{ .phase_mode = @intFromEnum(warp.PhaseWarpMode.bend_pos), .amount = 0.5 };
    const pwm: voice.WarpSlotState = .{ .phase_mode = @intFromEnum(warp.PhaseWarpMode.pwm), .amount = 0.6 };
    const fold_c = warp.wave_coeffs(.fold, 0.7);
    const fold: voice.WarpSlotState = .{ .wave_mode = @intFromEnum(warp.WaveWarpMode.fold), .amount = 0.7, .wave_gain = fold_c.gain, .wave_norm = fold_c.norm };
    const clip_c = warp.wave_coeffs(.clip, 0.5);
    const clip: voice.WarpSlotState = .{ .wave_mode = @intFromEnum(warp.WaveWarpMode.clip), .amount = 0.5, .wave_gain = clip_c.gain, .wave_norm = clip_c.norm };
    const cases = [_]Case{
        .{ .wave = .saw, .slots = .{ .{}, .{} } },
        .{ .wave = .square, .slots = .{ .{}, .{} } },
        .{ .wave = .saw, .slots = .{ bend, .{} } },
        .{ .wave = .square, .slots = .{ pwm, .{} } },
        .{ .wave = .saw, .slots = .{ bend, fold } },
        .{ .wave = .triangle, .slots = .{ bend, clip } },
        .{ .wave = .sine, .slots = .{ .{ .phase_mode = @intFromEnum(warp.PhaseWarpMode.phase_dist), .amount = 0.8 }, .{} } },
    };
    std.debug.print("\n", .{});
    for (cases, 0..) |case, n| {
        const shape = Shape.of(case.wave, case.slots);
        const got = shape.mean();
        const points = 1_000_000;
        var sum: f64 = 0.0;
        for (0..points) |i| {
            const at = (@as(f64, @floatFromInt(i)) + 0.5) / points;
            sum += shape.jets(at, true).out.v;
        }
        const want = sum / points;
        std.debug.print("    [#530] warped wave {d}: mean {d:.6}, by a million points {d:.6}\n", .{ n, got, want });
        try std.testing.expectApproxEqAbs(want, got, 2e-5);
        if (n < 2) try std.testing.expectApproxEqAbs(@as(f64, 0.0), got, 1e-12);
    }
    // A saw bent by 0.5: 2 / (1 + e) - 1 with the bend's exponent.
    try std.testing.expect(Shape.of(.saw, .{ bend, .{} }).mean() < -0.3);
    // The cache gives the same and works it out once.
    var cache = MeanCache{};
    const a = cache.of(.saw, .{ bend, .{} });
    try std.testing.expectEqual(a, cache.of(.saw, .{ bend, .{} }));
    try std.testing.expectApproxEqAbs(@as(f32, @floatCast(Shape.of(.saw, .{ bend, .{} }).mean())), a, 1e-7);
    try std.testing.expectEqual(@as(f32, 0.0), cache.of(.saw, .{ .{}, .{} }));
}

// ── The fast warps against the exact ones ───────────────────────────

/// A saw held at line `line` of the spectrum through the path at `factor`
/// times the rate, with the fast warps or with the exact ones (Probe.exact):
/// 16 blocks to settle, then `out.len` samples into `out`.
fn warped_saw(comptime factor: u8, comptime exact: bool, slots: [SLOTS]voice.WarpSlotState, line: usize, out: []f64) !void {
    const n_block = oversampling.BLOCK_SIZE;
    const settle = 16 * n_block;
    try std.testing.expect(out.len % n_block == 0);
    const inc: f32 = @as(f32, @floatFromInt(line)) / @as(f32, @floatFromInt(SPECTRUM));
    var path: WarpEdges = undefined;
    path.note_start();
    var phase: f32 = 0.0;
    var y: [n_block]f32 = undefined;
    var w: [n_block]f32 = undefined;
    var n: usize = 0;
    while (n < settle + out.len) : (n += n_block) {
        const on = path.render_probe(factor, .{ .exact = exact }, .{ .wave = .saw, .slots = slots, .factor = factor, .phase = phase, .inc = inc }, &y, &w);
        try std.testing.expect(on);
        for (y, w, 0..) |sample, weight, k| {
            try std.testing.expectEqual(@as(f32, 1.0), weight);
            if (n + k >= settle) out[n + k - settle] = sample;
        }
        for (0..n_block) |_| {
            phase += inc;
            if (phase >= 1.0) phase -= 1.0;
        }
    }
}

/// The power of `x` under a Hann window: all of it, from 0 to half the
/// rate, and what of it lies below 20 kHz and more than two lines off every
/// partial of a tone at line `line` (m line for m = 0, 1, 2 ...); and below
/// 20 kHz the largest of those lines and the strongest line of a partial
/// (m of 1 or more).
fn off_partials(x: []const f64, line: usize, re: []f64, im: []f64) struct { total: f64, rest: f64, largest: f64, strongest: f64 } {
    const n = x.len;
    for (x, re, 0..) |v, *r, i| {
        const window = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
        r.* = v * window;
    }
    @memset(im, 0.0);
    spectrum_mod.transform(re, im);
    const top: usize = @intFromFloat(20_000.0 * @as(f64, @floatFromInt(n)) / RATE);
    var total: f64 = 0.0;
    var rest: f64 = 0.0;
    var largest: f64 = 0.0;
    var strongest: f64 = 0.0;
    for (0..n / 2 + 1) |k| {
        const power = re[k] * re[k] + im[k] * im[k];
        total += power;
        const nearest = (k + line / 2) / line * line;
        const off = if (k > nearest) k - nearest else nearest - k;
        if (k <= top and off > 2) {
            rest += power;
            largest = @max(largest, power);
        } else if (k <= top and nearest >= line) {
            strongest = @max(strongest, power);
        }
    }
    return .{ .total = total, .rest = rest, .largest = largest, .strongest = strongest };
}

test "warps: bend, fold and clip with the fast functions sound as the exact ones, -90 dB and no more aliasing up to 20 kHz" {
    // The path of a warped saw (WarpEdges, as the engine plays an
    // oscillator), once with the fast functions and once with std.math.pow,
    // @sin and std.math.tanh in f64; all else is the same samples, so the
    // difference is what the fast functions change.
    //
    // (a) The difference stays 90 dB under the exact wave, in whole power.
    // (b) So does the part of it that lies off the partials below 20 kHz,
    // which is what the fast functions fold back over the exact ones: more
    // than two lines off m f0 under a Hann window. The tones lie on prime
    // lines, so no partial folds onto a partial. Both are taken under the
    // wave's power, not the fundamental's: a fold at 0.9 puts the
    // fundamental 20 dB or more under the wave.
    //
    // The two signals' own fold-back is printed beside it, with what the
    // quality tier promises, and not asserted: their totals differ by a
    // cross term of several dB where the exact path's lies near the rounding
    // of f32. The engine's tests hold the signal to the promise.
    const distortion = @import("effects/distortion.zig");
    const allocator = std.testing.allocator;
    const fast = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(fast);
    const exact = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(exact);
    const diff = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(diff);
    const re = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(re);
    const im = try allocator.alloc(f64, SPECTRUM);
    defer allocator.free(im);

    const names = [_][]const u8{ "bend +", "bend -", "fold", "clip" };
    const depths = [_]f32{ 0.3, 0.9 };
    // C2, C4 and C6 on prime lines: 65.19, 262.94 and 1046.63 Hz.
    const lines = [_]usize{ 89, 359, 1429 };
    var worst_diff: f64 = -400.0;
    var worst_alias: f64 = -400.0;
    var quietest: f64 = 1.0e9;
    std.debug.print("\n", .{});
    // Eco (nothing filters what the warps fold back) and High.
    inline for ([_]u8{ 1, 2 }) |factor| {
        for (names, 0..) |name, which| {
            for (depths) |depth| {
                const slots: [SLOTS]voice.WarpSlotState = switch (which) {
                    0 => .{ phase_slot(.bend_pos, depth), .{} },
                    1 => .{ phase_slot(.bend_neg, depth), .{} },
                    2 => .{ slot_of(.fold, depth), .{} },
                    else => .{ slot_of(.clip, depth), .{} },
                };
                for (lines) |line| {
                    try warped_saw(factor, false, slots, line, fast);
                    try warped_saw(factor, true, slots, line, exact);
                    var power_exact: f64 = 0.0;
                    var power_fast: f64 = 0.0;
                    var power_diff: f64 = 0.0;
                    for (fast, exact, diff) |a, b, *d| {
                        d.* = a - b;
                        power_exact += b * b;
                        power_fast += a * a;
                        power_diff += d.* * d.*;
                    }
                    const count: f64 = @floatFromInt(SPECTRUM);
                    const rms_exact = @sqrt(power_exact / count);
                    const rms_fast = @sqrt(power_fast / count);
                    const diff_db = 10.0 * @log10(power_diff / power_exact + 1e-30);
                    const of_exact = off_partials(exact, line, re, im);
                    const of_fast = off_partials(fast, line, re, im);
                    const of_diff = off_partials(diff, line, re, im);
                    const alias_diff_db = 10.0 * @log10(of_diff.rest / of_exact.total + 1e-30);
                    const alias_fast_db = 10.0 * @log10(of_fast.rest / of_exact.total + 1e-30);
                    const alias_exact_db = 10.0 * @log10(of_exact.rest / of_exact.total + 1e-30);
                    const hz = @as(f64, @floatFromInt(line)) * RATE / count;
                    // The fast signal's largest folded line under its strongest
                    // partial, beside the tier's promise (printed only).
                    const line_db = 10.0 * @log10(of_fast.largest / of_fast.strongest + 1e-30);
                    const promise = distortion.promise_db(if (factor == 1) .eco else .high);
                    std.debug.print("    [warps] {d}x, {s} {d:.1}, {d:.2} Hz: difference {d:.2} dB; off the partials below 20 kHz: of the difference {d:.2} dB, fast {d:.2} dB, exact {d:.2} dB (fast - exact {d:.2} dB); fast signal's largest folded line {d:.2} dB under its strongest partial (tier promise {d:.2} dB); rms fast {d:.2}, exact {d:.2}\n", .{ factor, name, depth, hz, diff_db, alias_diff_db, alias_fast_db, alias_exact_db, alias_fast_db - alias_exact_db, line_db, promise, rms_fast, rms_exact });
                    worst_diff = @max(worst_diff, diff_db);
                    worst_alias = @max(worst_alias, alias_diff_db);
                    quietest = @min(quietest, @min(rms_fast, rms_exact));
                }
            }
        }
    }
    std.debug.print("    [warps] largest difference {d:.2} dB (at most -90.00), largest fold-back of the difference {d:.2} dB (at most -90.00), quietest rms {d:.2} (at least 0.10)\n", .{ worst_diff, worst_alias, quietest });
    // Both renders sound in every case: two silent ones would be equal.
    try std.testing.expect(quietest >= 0.1);
    try std.testing.expect(worst_diff <= -90.0);
    try std.testing.expect(worst_alias <= -90.0);
}
