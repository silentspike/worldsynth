//! An LFO at audio rate on the cutoff and the pitch.
//!
//! The matrix sums its slots once a block, and the engine ramps the cutoff
//! and the pitch from one block's sum to the next. For a source that moves
//! within a block that is a polyline with its corners at the block rate: an
//! LFO of 500 Hz left no sideband at 500 Hz, but a staircase. Here the slots
//! that lead a fast LFO to the cutoff or the pitch leave the block's sum, and
//! each sample gets the ramp of the other slots plus the LFO's own value
//! there times the slot's amount. Every other target of a fast LFO has the
//! mean of the block, as before.
//!
//! It is asked for once a block. A sound without a fast LFO runs none of it.

const std = @import("std");
const mod_matrix = @import("../dsp/mod_matrix.zig");
const filter = @import("../dsp/filter.zig");
const filter_track = @import("../dsp/filter_track.zig");
const ladder = @import("../dsp/ladder.zig");
const fast_math = @import("../dsp/utilities/fast_math.zig");
const ParamSmoother = @import("param_smooth.zig").ParamSmoother;
const param = @import("param.zig");

pub const BLOCK_SIZE = filter_track.BLOCK;
const SLOTS = mod_matrix.MAX_SLOTS;

/// The LFOs of a part that the matrix has as sources 0 and 1.
pub const LFOS = 2;

const TARGET_CUTOFF: u16 = 0;
const TARGET_PITCH: u16 = 2;
/// What an amount of 1 is on the pitch.
const CENTS: f32 = 200.0;

/// Above this an LFO is read at every sample also without the switch: by its
/// key a free LFO of 20 Hz reaches 800.
pub const FAST_FROM_HZ: f32 = 20.0;
/// The highest rate, as a part of the sample rate. The key takes 5 kHz past
/// the sample rate itself, where a phase would turn more than once a sample.
const HIGHEST: f32 = 0.45;

/// The rate of an LFO that runs free: the knob's, times AUDIO_RATE_FACTOR with
/// the audio switch on, following the key by `keytrack` (an octave an octave at 1, C4
/// the pivot).
pub fn free_rate(knob_hz: f32, audio: bool, keytrack: f64, key_semis: f32, sample_rate: f32) f32 {
    const by_switch: f32 = if (audio) param.AUDIO_RATE_FACTOR else 1.0;
    const follows: f32 = @floatCast(@max(0.0, @min(1.0, keytrack)));
    const by_key: f32 = if (follows == 0.0) 1.0 else std.math.exp2(follows * (key_semis - 60.0) / 12.0);
    return @min(knob_hz * by_switch * by_key, HIGHEST * sample_rate);
}

/// What a part keeps from block to block. All zero is a part without a fast LFO.
pub const State = struct {
    /// Which LFOs are fast (set with their rates).
    fast: [LFOS]bool = .{ false, false },
    /// A slot ran per sample in the last block.
    ran: bool = false,
    /// For each slot what it led where, 0: not per sample; and its amount.
    led: [SLOTS]u8 = [_]u8{0} ** SLOTS,
    amount: [SLOTS]f32 = [_]f32{0.0} ** SLOTS,
    /// The cents of all but the fast LFOs at the end of the last block.
    cents: f32 = 0.0,
    /// The cents of the last sample without the fast LFOs, as what cannot
    /// follow them had them (`slow_ramp`); null after a block without one.
    slow_end: ?f32 = null,
    /// What the last sample had on the cutoff, all slots together, if it was
    /// made here.
    cutoff_end: ?f32 = null,

    pub fn wanted(self: *const State) bool {
        return self.fast[0] or self.fast[1] or self.ran;
    }
};

const Route = struct {
    values: []const f32,
    target: u16,
    from: f32,
    to: f32,
    bipolar: bool,
    /// The most it adds: its larger amount at the LFO's full depth.
    reach: f32,
};

pub const Pitch = struct {
    /// The highest pitch the block can have. A voice that goes sample by
    /// sample chooses its tables by it, once a block: by the pitch at the end
    /// of a block they would change with every turn of the LFO.
    top: f32,
    /// The pitch of the last sample.
    end: f32,
};

pub const Block = struct {
    const Self = @This();

    routes: [SLOTS]Route,
    count: usize,
    cutoff: bool,
    pitch: bool,
    /// Other slots run per sample than in the block before: the sum of the
    /// others is another one, and its ramp starts from the last sample
    /// (`goes_on_from`).
    changed: bool,

    /// The matrix's sums without the slots that run per sample.
    pub noinline fn begin(self: *Self, state: *State, matrix: *const mod_matrix.ModMatrix, sources: []const f32, lfos: [LFOS][]const f32, depths: [LFOS]f32, targets: []f32) void {
        self.count = 0;
        self.cutoff = false;
        self.pitch = false;
        self.changed = false;
        for (matrix.slots, &state.led, &state.amount) |slot, *led, *amount| {
            const per_sample = slot.active and slot.source_id < LFOS and state.fast[slot.source_id] and
                (slot.target_id == TARGET_CUTOFF or slot.target_id == TARGET_PITCH);
            const leads: u8 = if (per_sample) @intCast(1 + slot.source_id * 4 + slot.target_id) else 0;
            const as_before = leads == led.*;
            if (!as_before) self.changed = true;
            led.* = leads;
            if (per_sample) {
                const from = if (as_before) amount.* else slot.amount;
                amount.* = slot.amount;
                const most = @max(@abs(from), @abs(slot.amount)) * depths[slot.source_id];
                self.routes[self.count] = .{
                    .values = lfos[slot.source_id],
                    .target = slot.target_id,
                    .from = from,
                    .to = slot.amount,
                    .bipolar = slot.bipolar,
                    .reach = if (slot.bipolar) most else (most + 1.0) * 0.5,
                };
                self.count += 1;
                if (slot.target_id == TARGET_CUTOFF) self.cutoff = true else self.pitch = true;
            } else if (slot.active) {
                const value = sources[slot.source_id] * slot.amount;
                targets[slot.target_id] += if (slot.bipolar) value else (value + 1.0) * 0.5;
            }
        }
        state.ran = self.count > 0;
    }

    /// `target` at each sample: the ramp of the other slots from `from` (a
    /// block ago) to `to` (now), and each LFO's value times its amount.
    fn fill(self: *const Self, target: u16, from: f32, to: f32, out: []f32) void {
        const per_frame = 1.0 / @as(f32, @floatFromInt(out.len));
        for (out, 0..) |*o, i| o.* = from + (to - from) * per_frame * @as(f32, @floatFromInt(i + 1));
        for (self.routes[0..self.count]) |route| {
            if (route.target != target) continue;
            const step = (route.to - route.from) * per_frame;
            const scale: f32 = if (route.bipolar) 1.0 else 0.5;
            const offset: f32 = if (route.bipolar) 0.0 else 0.5;
            for (out, route.values[0..out.len], 0..) |*o, value, i| {
                const amount = route.from + step * @as(f32, @floatFromInt(i + 1));
                o.* += value * amount * scale + offset;
            }
        }
    }

    /// Where the ramp of the other slots starts so that the first sample
    /// goes on from `last`, what the last one had of all slots.
    fn goes_on_from(self: *const Self, target: u16, last: f32) f32 {
        var others = last;
        for (self.routes[0..self.count]) |route| {
            if (route.target != target) continue;
            const value = route.values[0] * route.from;
            others -= if (route.bipolar) value else (value + 1.0) * 0.5;
        }
        return others;
    }

    /// The octaves the ramp of the cutoff starts from: `before` is the sum
    /// a block ago, `now` the sum of this one.
    pub fn cutoff_from(self: *const Self, state: *State, before: f32, now: f32, at_rest: bool) f32 {
        const last = state.cutoff_end orelse before;
        state.cutoff_end = null;
        if (at_rest) return now;
        return if (self.changed) self.goes_on_from(TARGET_CUTOFF, last) else before;
    }

    /// The controls of the filter for each sample, before the modulation, and
    /// where their values and the coefficients go.
    pub const Filter = struct {
        cutoff_oct: *ParamSmoother,
        reso: *ParamSmoother,
        drive: *ParamSmoother,
        morph: *ParamSmoother,
        cutoff_out: []f32,
        reso_out: []f32,
        drive_out: []f32,
        morph_out: []f32,
        svf: ?[]filter.SvfCoeffs,
        ladder: ?[]ladder.LadderCoeffs,
        phaser: ?[]filter.SvfCoeffs,
    };

    /// The filter of the part for each sample. The three pairs are what the
    /// matrix without the fast LFOs gives, a block ago and now.
    pub noinline fn filter_params(self: *const Self, state: *State, sample_rate: f32, f: Filter, cutoff: [2]f32, reso: [2]f32, morph: [2]f32) void {
        const n = f.cutoff_out.len;
        const per_frame = 1.0 / @as(f32, @floatFromInt(n));
        var octaves: [BLOCK_SIZE]f32 = undefined;
        self.fill(TARGET_CUTOFF, cutoff[0], cutoff[1], octaves[0..n]);
        state.cutoff_end = octaves[n - 1];
        var base: [BLOCK_SIZE]f32 = undefined;
        for (base[0..n], f.reso_out, f.drive_out, f.morph_out, 0..) |*b, *r, *d, *m, i| {
            const along = per_frame * @as(f32, @floatFromInt(i + 1));
            b.* = std.math.exp2(f.cutoff_oct.next());
            r.* = std.math.clamp(f.reso.next() + (reso[0] + (reso[1] - reso[0]) * along) * 0.5, 0.0, 1.0);
            d.* = std.math.clamp(f.drive.next(), 0.0, 1.0);
            m.* = std.math.clamp(f.morph.next() + morph[0] + (morph[1] - morph[0]) * along, 0.0, 1.0);
        }
        filter_track.cutoff_hz(base[0..n], octaves[0..n], null, f.cutoff_out);
        var g: [BLOCK_SIZE]f32 = undefined;
        filter_track.prewarp(f.cutoff_out, sample_rate, g[0..n]);
        if (f.svf) |out| filter_track.svf(g[0..n], f.reso_out, out);
        if (f.ladder) |out| filter_track.ladder_coeffs(g[0..n], f.reso_out, out);
        if (f.phaser) |out| {
            for (out, g[0..n], f.reso_out) |*c, gi, r| c.* = filter.coeffs_for(@as(f64, gi), r);
        }
    }

    /// The pitch of the part: `now` is what the other slots of the matrix and
    /// the wheel give, in cents, `last` the factor of the last sample.
    /// `ramp` gets the factor of each sample against `top`, `slow` the same
    /// without the fast LFOs.
    pub noinline fn pitch_ramp(self: *const Self, state: *State, now: f32, last: f32, at_rest: bool, ramp: []f32, slow: []f32) Pitch {
        const from = if (at_rest) now else if (self.changed) CENTS * self.goes_on_from(TARGET_PITCH, 1200.0 / CENTS * @log2(last)) else state.cents;
        state.cents = now;
        var reach: f32 = 0.0;
        var middle: f32 = 0.0;
        for (self.routes[0..self.count]) |route| {
            if (route.target != TARGET_PITCH) continue;
            reach += route.reach * CENTS;
            if (!route.bipolar) middle += 0.5 * CENTS;
        }
        self.fill(TARGET_PITCH, from / CENTS, now / CENTS, ramp);
        const top = @max(from, now) + reach;
        const LANES = 8;
        const V = @Vector(LANES, f32);
        const by: V = @splat(CENTS / 1200.0);
        const down: V = @splat(top / 1200.0);
        var i: usize = 0;
        while (i + LANES <= ramp.len) : (i += LANES) {
            ramp[i..][0..LANES].* = fast_math.exp2_v(LANES, @as(V, ramp[i..][0..LANES].*) * by - down);
        }
        while (i < ramp.len) : (i += 1) {
            ramp[i] = fast_math.exp2_v(1, @as(@Vector(1, f32), @splat(ramp[i] * CENTS / 1200.0 - top / 1200.0)))[0];
        }
        slow_ramp(state, now + middle, top, last, at_rest, slow);
        state.slow_end = now + middle;
        const highest = std.math.exp2(top / 1200.0);
        return .{ .top = highest, .end = highest * ramp[ramp.len - 1] };
    }
};

/// The pitch without the fast LFOs, to `to` cents, against `top` cents: from
/// where it stood, which is not where the pitch with them stood. `last` is the
/// factor of the last sample, the same for both after a block without one.
fn slow_ramp(state: *const State, to: f32, top: f32, last: f32, at_rest: bool, slow: []f32) void {
    const from = if (at_rest) to else state.slow_end orelse 1200.0 * @log2(last);
    const first = std.math.exp2((from - top) / 1200.0);
    const step = (std.math.exp2((to - top) / 1200.0) - first) / @as(f32, @floatFromInt(slow.len));
    for (slow, 1..) |*factor, k| factor.* = first + step * @as(f32, @floatFromInt(k));
}

/// The first block without a fast LFO on the pitch, `now` cents: what could
/// not follow it goes there from where it stood. False where there was none.
pub noinline fn slow_goes_back(state: *State, now: f32, at_rest: bool, slow: []f32) bool {
    if (state.slow_end == null) return false;
    slow_ramp(state, now, now, 1.0, at_rest, slow);
    state.slow_end = null;
    return true;
}

/// The pitch of a voice for what cannot follow an LFO at audio rate: the
/// string, whose loop would change faster than it is played (a C4 under 100
/// cents at 2 kHz by three samples a sample), and what takes its pitch once a
/// block, which would get a slow movement that is none of the LFO's. `own` is
/// the voice's ramp where it glides or bends by itself, the part's in it.
pub fn slow_pitch(part_slow: []const f32, part_ramp: []const f32, own: ?[]const f32, out: []f32) []const f32 {
    const ramp = own orelse return part_slow[0..out.len];
    for (out, ramp[0..out.len], part_ramp[0..out.len], part_slow[0..out.len]) |*o, all, part, slow| o.* = all / part * slow;
    return out;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "audio rate: the switch makes a rate 250 times as high, the key an octave an octave, and it ends below half the sample rate" {
    try testing.expectEqual(@as(f32, 7.0), free_rate(7.0, false, 0.0, 84.0, 48000.0));
    try testing.expectEqual(@as(f32, 1750.0), free_rate(7.0, true, 0.0, 84.0, 48000.0));
    try testing.expectApproxEqRel(@as(f32, 28.0), free_rate(7.0, false, 1.0, 84.0, 48000.0), 1e-6);
    try testing.expectApproxEqRel(@as(f32, 14.0), free_rate(7.0, false, 0.5, 84.0, 48000.0), 1e-6);
    try testing.expectApproxEqRel(@as(f32, 3.5), free_rate(7.0, false, 1.0, 48.0, 48000.0), 1e-6);
    try testing.expectEqual(@as(f32, 0.45 * 44100.0), free_rate(20.0, true, 1.0, 127.0, 44100.0));
}

/// A matrix, two LFOs and a block, as the engine puts them together.
const Rig = struct {
    matrix: mod_matrix.ModMatrix = mod_matrix.ModMatrix.init(),
    state: State = .{ .fast = .{ true, false } },
    lfo: [LFOS][BLOCK_SIZE]f32 = .{ [_]f32{0.0} ** BLOCK_SIZE, [_]f32{0.0} ** BLOCK_SIZE },
    targets: [8]f32 = [_]f32{0.0} ** 8,
    block: Block = undefined,

    fn begin(self: *Rig, sources: []const f32) void {
        self.targets = [_]f32{0.0} ** 8;
        self.block.begin(&self.state, &self.matrix, sources, .{ &self.lfo[0], &self.lfo[1] }, .{ 1.0, 1.0 }, &self.targets);
    }
};

test "audio rate: only a fast LFO on the cutoff or the pitch leaves the matrix's sums, the rest is what the matrix gives" {
    var rig = Rig{};
    _ = rig.matrix.add_slot(0, TARGET_CUTOFF, 0.5, true); // fast: leaves
    _ = rig.matrix.add_slot(1, TARGET_CUTOFF, 0.25, true); // LFO 2 is slow
    _ = rig.matrix.add_slot(0, 3, 0.3, false); // the level has the mean
    _ = rig.matrix.add_slot(7, TARGET_PITCH, -0.4, false); // no LFO
    const sources = [_]f32{ 0.8, -0.6, 0, 0, 0, 0, 0, 0.9 };
    rig.begin(&sources);
    var whole = [_]f32{0.0} ** 8;
    var without = rig.matrix;
    without.remove_slot(0);
    without.process_block(&sources, &whole);
    try testing.expectEqualSlices(f32, &whole, &rig.targets);
    try testing.expect(rig.block.cutoff and !rig.block.pitch and rig.block.count == 1);

    // Both slow: every slot is the matrix's again.
    rig.state.fast = .{ false, false };
    try testing.expect(rig.state.wanted()); // the block after, to take the ramps over
    rig.begin(&sources);
    whole = [_]f32{0.0} ** 8;
    rig.matrix.process_block(&sources, &whole);
    try testing.expectEqualSlices(f32, &whole, &rig.targets);
    try testing.expect(rig.block.changed and !rig.state.wanted());
}

test "audio rate: each sample has the ramp of the others and the LFO's own value, and an amount that moves goes in a line" {
    var rig = Rig{};
    const slot = rig.matrix.add_slot(0, TARGET_CUTOFF, 0.5, true).?;
    _ = rig.matrix.add_slot(0, TARGET_CUTOFF, 0.2, false);
    for (&rig.lfo[0], 0..) |*v, i| v.* = @sin(0.7 * @as(f32, @floatFromInt(i)));
    const none = [_]f32{0.0} ** 8;
    rig.begin(&none);
    rig.matrix.slots[slot].amount = -0.3;
    rig.begin(&none);
    var out: [BLOCK_SIZE]f32 = undefined;
    rig.block.fill(TARGET_CUTOFF, 1.0, 2.0, &out);
    for (out, rig.lfo[0], 0..) |got, v, i| {
        const along = @as(f32, @floatFromInt(i + 1)) / BLOCK_SIZE;
        const want = 1.0 + along + v * (0.5 - 0.8 * along) + (v * 0.2 + 1.0) * 0.5;
        try testing.expectApproxEqAbs(want, got, 2e-6);
    }
}

test "audio rate: the pitch of a block hangs from the highest it can have, which stands still while the LFO turns" {
    var rig = Rig{};
    _ = rig.matrix.add_slot(0, TARGET_PITCH, 0.5, true); // 100 cents
    const none = [_]f32{0.0} ** 8;
    var ramp: [BLOCK_SIZE]f32 = undefined;
    var slow: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0.0;
    var tops: [6]f32 = undefined;
    for (&tops, 0..) |*top, block| {
        for (&rig.lfo[0]) |*v| {
            v.* = @sin(phase);
            phase += 0.31;
        }
        rig.begin(&none);
        const pitch = rig.block.pitch_ramp(&rig.state, 40.0, 1.0, block == 0, &ramp, &slow);
        top.* = pitch.top;
        for (ramp, rig.lfo[0]) |factor, v| {
            try testing.expect(factor <= 1.0 + 1e-6);
            // Within a hundredth of a cent of 40 cents and the LFO's 100.
            const cents = 1200.0 * @log2(@as(f64, pitch.top) * factor);
            try testing.expectApproxEqAbs(40.0 + 100.0 * @as(f64, v), cents, 0.01);
        }
        try testing.expectApproxEqRel(pitch.top * ramp[BLOCK_SIZE - 1], pitch.end, 1e-6);
        for (slow) |factor| try testing.expectApproxEqAbs(@as(f32, 40.0), 1200.0 * @log2(pitch.top * factor), 0.01);
    }
    for (tops) |top| try testing.expectEqual(tops[0], top);
    try testing.expectApproxEqAbs(@as(f32, 140.0), 1200.0 * @log2(tops[0]), 0.01);
}
