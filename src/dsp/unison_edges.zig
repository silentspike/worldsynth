const std = @import("std");
const builtin = @import("builtin");
const blep_mod = @import("blep.zig");
const oscillator = @import("oscillator.zig");
const voice = @import("voice.zig");
const warp = @import("warp.zig");
const oversampling = @import("utilities/oversampling.zig");
const we = @import("warp_edges.zig");

// ── The side voices of a unison on the naive wave, eight at a time (#530) ──
//
// The side voices of a unison read the table and warped it, as a single
// voice did before its path (warp_edges.zig): a fold on a saw from the table
// folded back 17 dB under its strongest partial at Eco. A path of its own
// for each side voice was clean (unison 8, a folded saw at C7: -65 / -93 /
// -93 dB at Eco, High, Ultra), but it cost 2.85 times the warped unison of
// #544 (4.3 ms a block, 2026-11-26): fifteen scalar paths for every
// oscillator of every voice.
//
// Here the side voices of an oscillator share one path, their lanes eight
// to a vector. They share what does not differ between them: the warps and
// so the edges of a cycle (Shape), the rate, the fade in and out. What
// differs, their phases, the generator's positions, the warps, the wave and
// the half-band filters, goes eight voices at a time. An edge, the side of
// a step a read takes and the residuals stay a voice's own, worked out for
// the voices that cross an edge in a sample (they are few: a saw at C7 has
// an edge every 22 samples).
//
// A lane does what the path of a single voice does at its phase and its
// increment (WarpEdges.render), to the rounding of the vector arithmetic of
// the warps.

/// Lanes of a vector: eight voices in one AVX2 register.
pub const LANES = 8;
/// Side voices at the most (MAX_UNISON less the center voice), in whole vectors.
pub const ROOM = 16;
const GROUPS = ROOM / LANES;
const V = @Vector(LANES, f32);
const MAX_FACTOR = we.MAX_FACTOR;
const BLOCK = oversampling.BLOCK_SIZE;
const SLOTS = we.SLOTS;
const D = we.D;
const WE = we.WarpEdges;

comptime {
    std.debug.assert(voice.MAX_UNISON - 1 <= ROOM);
}

inline fn splat(x: f32) V {
    return @splat(x);
}

inline fn wrapped_v(x: V) V {
    const w = x - @floor(x);
    return @select(f32, w >= splat(1.0), splat(0.0), @select(f32, w >= splat(0.0), w, splat(0.0)));
}

inline fn step_of_v(per_sample: V, comptime f: u8) V {
    return @max(splat(1.0e-9), @min(per_sample * splat(1.0 / @as(f32, @floatFromInt(f))), splat(0.49)));
}

inline fn all(x: bool) @Vector(LANES, bool) {
    return @splat(x);
}

inline fn both(a: @Vector(LANES, bool), b: @Vector(LANES, bool)) @Vector(LANES, bool) {
    return @select(bool, a, b, all(false));
}

inline fn either(a: @Vector(LANES, bool), b: @Vector(LANES, bool)) @Vector(LANES, bool) {
    return @select(bool, a, all(true), b);
}

/// HalfBand of warp_edges.zig for a vector of voices: the same taps and
/// the same sums in the same order, lane by lane.
const HalfBandV = struct {
    const H = we.HalfBand;
    odd: [H.ODD_TAIL]V = .{splat(0.0)} ** H.ODD_TAIL,
    even: [H.EVEN_TAIL]V = .{splat(0.0)} ** H.EVEN_TAIL,

    fn step(self: *HalfBandV, even: V, odd: V) V {
        var sum = splat(0.0);
        inline for (0..H.TAPS) |m| {
            if (m == H.BEFORE_CENTER) sum += splat(H.C[H.CENTER]) * self.even[0];
            sum += splat(H.ODD[m]) * (if (m == 0) odd else self.odd[H.ODD_TAIL - m]);
        }
        std.mem.copyForwards(V, self.even[0 .. H.EVEN_TAIL - 1], self.even[1..]);
        self.even[H.EVEN_TAIL - 1] = even;
        std.mem.copyForwards(V, self.odd[0 .. H.ODD_TAIL - 1], self.odd[1..]);
        self.odd[H.ODD_TAIL - 1] = odd;
        return sum;
    }

    /// The samples of a block behind those the filter still reaches, oldest
    /// first: nothing moves from output to output.
    const Line = struct {
        even: [H.EVEN_TAIL + 2 * BLOCK]V,
        odd: [H.ODD_TAIL + 2 * BLOCK]V,

        inline fn put(line: *Line, k: usize, even: V, odd: V) void {
            line.even[H.EVEN_TAIL + k] = even;
            line.odd[H.ODD_TAIL + k] = odd;
        }

        /// Output `k`: the sums of `step`, in its order.
        inline fn at(line: *const Line, k: usize) V {
            var sum = splat(0.0);
            inline for (0..H.TAPS) |m| {
                if (m == H.BEFORE_CENTER) sum += splat(H.C[H.CENTER]) * line.even[k];
                sum += splat(H.ODD[m]) * line.odd[H.ODD_TAIL + k - m];
            }
            return sum;
        }
    };

    fn lay_out(self: *const HalfBandV, line: *Line) void {
        line.even[0..H.EVEN_TAIL].* = self.even;
        line.odd[0..H.ODD_TAIL].* = self.odd;
    }

    /// After `n` outputs from `line`.
    fn take_back(self: *HalfBandV, line: *const Line, n: usize) void {
        self.even = line.even[n..][0..H.EVEN_TAIL].*;
        self.odd = line.odd[n..][0..H.ODD_TAIL].*;
    }
};

/// Eight lines of eight samples as eight vectors of the eight voices.
inline fn turned(rows: [LANES]V) [LANES]V {
    comptime std.debug.assert(LANES == 8);
    var a: [LANES]V = undefined;
    inline for (0..4) |k| {
        a[2 * k] = @shuffle(f32, rows[2 * k], rows[2 * k + 1], [8]i32{ 0, -1, 1, -2, 4, -5, 5, -6 });
        a[2 * k + 1] = @shuffle(f32, rows[2 * k], rows[2 * k + 1], [8]i32{ 2, -3, 3, -4, 6, -7, 7, -8 });
    }
    var b: [LANES]V = undefined;
    inline for ([_]usize{ 0, 4 }) |q| {
        b[q] = @shuffle(f32, a[q], a[q + 2], [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
        b[q + 1] = @shuffle(f32, a[q], a[q + 2], [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
        b[q + 2] = @shuffle(f32, a[q + 1], a[q + 3], [8]i32{ 0, 1, -1, -2, 4, 5, -5, -6 });
        b[q + 3] = @shuffle(f32, a[q + 1], a[q + 3], [8]i32{ 2, 3, -3, -4, 6, 7, -7, -8 });
    }
    var out: [LANES]V = undefined;
    inline for (0..4) |k| {
        out[k] = @shuffle(f32, b[k], b[k + 4], [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
        out[k + 4] = @shuffle(f32, b[k], b[k + 4], [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
    }
    return out;
}

/// An edge some voices of a group cross at a step of the generator: what
/// `edges` was called with in the one-pass loop, kept for pass 3.
const Event = struct {
    since: [LANES]f32,
    d: [LANES]f32,
    /// A bit for each lane that crosses the edge.
    crossed: u8,
    /// The sample of the block, the step of the generator in it, the edge.
    i: u16,
    j: u8,
    k: u8,
};

/// The residuals a voice reads in a block, and those it leaves for later.
const RESIDUAL_LINE = minblep_length + BLOCK;
const minblep_length = blep_mod.RESIDUAL_LENGTH;

/// Events a group can raise in a block, at the most. A step of the generator
/// is under half a cycle (step_of_v keeps it at 0.49 at the most), so a voice
/// crosses each of the MAX_EDGES edges of a cycle at most once a step, in the
/// old cycle (wrap) or in the new: an edge k of a step is one event of the
/// old cycle and one of the new for the lanes that cross it. So at most
/// BLOCK x MAX_FACTOR steps x 2 x MAX_EDGES events, and the buffer cannot
/// overflow: there is no fallback.
pub const MAX_EVENTS = BLOCK * MAX_FACTOR * 2 * we.MAX_EDGES;

/// The work space of the passes over a block: one for the
/// engine, not for each voice (64 KiB of buffers and the events, a voice's
/// share would be 12 MiB at 64 voices x 3 oscillators). It holds only while
/// the voices render one after another on one thread: `busy` is that
/// assumption, asserted; parallel voice groups need one each.
pub const Scratch = struct {
    busy: bool = false,
    /// Per step of the generator: the late phase, the phase warps on it,
    /// then the position of a step's side (pass 3).
    x: [BLOCK * MAX_FACTOR]V = undefined,
    /// Per voice of a group and step of a sample: the residuals of the block.
    resid: [LANES][MAX_FACTOR][RESIDUAL_LINE]f32 align(@alignOf(V)) = undefined,
    /// The samples before each of the two half-band filters.
    line_a: HalfBandV.Line = undefined,
    line_b: HalfBandV.Line = undefined,
    events: [MAX_EVENTS]Event = undefined,
    /// Tests: blocks the passes rendered (void in a build).
    steady_blocks: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
};

/// What the generator keeps from sample to sample, a vector of voices.
const Hot = struct {
    offset: V,
    last: V,
    past: [3]V,
};

pub const UnisonEdges = struct {
    /// The residuals of each voice, one for each sample of the generator's
    /// rate that falls into a sample (as WarpEdges.residual).
    residual: [MAX_FACTOR][ROOM]blep_mod.SyncBlep,
    sides: [ROOM]blep_mod.StepSides,
    down_a: [GROUPS]HalfBandV,
    down_b: [GROUPS]HalfBandV,
    hot: [GROUPS]Hot,
    share: f32,
    factor: u8,
    wave: oscillator.SyncWave,
    running: bool,
    fresh: bool,
    /// The side voices the path started with; another number starts it anew.
    voices: usize,

    /// The side voices of a block: the block of the oscillator (its warps,
    /// ramps, rate and pitch ramp; its phase and increment are the center
    /// voice's and are not read), and each side voice's read phase at the
    /// first sample and its increment.
    pub const Block = struct {
        center: WE.Block,
        phase: *const [ROOM]f32,
        inc: *const [ROOM]f32,
        voices: usize,
        /// The passes' work space; without it every block takes the one
        /// pass of before.
        scratch: ?*Scratch = null,
    };

    /// Before the first sample of a note.
    pub fn note_start(self: *UnisonEdges) void {
        self.running = false;
        self.share = 0.0;
        self.fresh = true;
        self.voices = 0;
    }

    /// A block without the path: a later start comes in with its fade.
    pub fn idle(self: *UnisonEdges) void {
        self.running = false;
        self.share = 0.0;
        self.fresh = false;
    }

    /// The path for a block: `out[i][k]` side voice k at sample i, and
    /// `weight[i]` how much of it every side voice takes there (as
    /// WarpEdges.render). Whether any weight is above 0.
    pub fn render(self: *UnisonEdges, b: Block, out: *[BLOCK][ROOM]f32, weight: []f32) bool {
        std.debug.assert(weight.len <= BLOCK and b.voices <= ROOM);
        const f = if (self.running) self.factor else b.center.factor;
        const any = switch (f) {
            1 => self.render_at(1, b, out, weight),
            4 => self.render_at(4, b, out, weight),
            else => self.render_at(2, b, out, weight),
        };
        // The mean of the warped wave off every side voice, as off the center (WarpEdges.Block.dc).
        if (any and b.center.dc != 0.0) {
            const dc: @Vector(LANES, f32) = @splat(b.center.dc);
            for (out[0..weight.len]) |*row| {
                inline for (0..GROUPS) |g| row[g * LANES ..][0..LANES].* = @as(@Vector(LANES, f32), row[g * LANES ..][0..LANES].*) - dc;
            }
        }
        return any;
    }

    fn render_at(self: *UnisonEdges, comptime f: u8, b: Block, out: *[BLOCK][ROOM]f32, weight: []f32) bool {
        const len = weight.len;
        if (len == 0) return false;
        const c = b.center;
        var wanted = we.wave_of(c.wave, c.slots);
        if (!self.running and wanted == null and c.ramp == null) {
            @memset(weight, 0.0);
            self.fresh = false;
            return false;
        }
        // Another number of voices: the path starts anew, over the table.
        if (self.running and b.voices != self.voices) {
            self.running = false;
            self.share = 0.0;
        }
        const groups = (b.voices + LANES - 1) / LANES;
        var phase: [GROUPS]V = .{splat(0.0)} ** GROUPS;
        var inc: [GROUPS]V = .{splat(0.01)} ** GROUPS;
        for (0..groups) |g| {
            inline for (0..LANES) |l| {
                const k = g * LANES + l;
                if (k < b.voices) {
                    phase[g][l] = b.phase[k];
                    inc[g][l] = b.inc[k];
                }
            }
        }
        var shape = we.Shape.of(if (self.running) self.wave else (wanted orelse .saw), c.slots);
        var slope: [GROUPS]V = .{splat(0.0)} ** GROUPS;
        if (self.running) {
            const pitch0: f32 = if (c.pitch) |p| p[0] else 1.0;
            for (0..groups) |g| {
                // In the order of WarpEdges.render: the lead of the increment
                // of the first sample. Taken the other way round it rounded
                // apart, and the edges of a voice moved by 1e-4 (#530).
                var delta = splat(we.lead_of(f)) * (inc[g] * splat(pitch0)) - self.hot[g].offset;
                delta -= @round(delta);
                slope[g] = delta / splat(@max(@as(f32, @floatFromInt(len)), WE.CATCH_UP));
            }
        }
        // A steady block (running from its first sample to its last at the
        // full share, the same wave and rate, no glide of the warps): the
        // passes over the block. Every other block (a start,
        // a fade, a ramp of the warps) takes the one pass below.
        if (b.scratch) |scratch| {
            if (self.running and c.ramp == null and self.share >= 1.0 and c.factor == self.factor and wanted != null and wanted.? == self.wave)
                return self.render_steady(f, b, out, weight, scratch, &shape, phase, inc, slope, groups);
        }
        var hot = self.hot;
        var share = self.share;
        var running = self.running;
        var fresh = self.fresh;
        var naive_now: oscillator.SyncWave = if (self.running) self.wave else .saw;
        var any = false;
        for (0..len) |i| {
            const pitch: f32 = if (c.pitch) |p| p[i] else 1.0;
            if (c.ramp) |r| {
                wanted = we.wave_of(c.wave, r[i][c.osc]);
                if (running) shape = we.Shape.of(naive_now, WE.slots_heard(f, c, len, i));
            }
            const first = fresh;
            fresh = false;
            if (!running) {
                if (wanted) |naive| if (c.factor == f) {
                    shape = we.Shape.of(naive, WE.slots_heard(f, c, len, i));
                    var now_inc: [GROUPS]V = inc;
                    for (0..groups) |g| now_inc[g] *= splat(pitch);
                    self.start(f, &shape, phase, now_inc, groups, b.voices);
                    hot = self.hot;
                    naive_now = naive;
                    running = true;
                    share = if (first) 1.0 else 0.0;
                    slope = .{splat(0.0)} ** GROUPS;
                };
            }
            if (running) {
                const stays = wanted != null and wanted.? == naive_now and c.factor == self.factor;
                share = std.math.clamp(share + (if (stays) @as(f32, 1.0) else -1.0) / WE.FADE, 0.0, 1.0);
                if (share <= 0.0 and !stays) running = false;
            }
            if (running) {
                for (0..groups) |g| {
                    const d = step_of_v(inc[g] * splat(pitch) + slope[g], f);
                    const y = self.decimate_one(f, g, self.generate(f, g, &hot[g], &shape, phase[g] + hot[g].offset, d));
                    hot[g].offset += slope[g];
                    out[i][g * LANES ..][0..LANES].* = y;
                }
                weight[i] = share * share * (3.0 - 2.0 * share);
                any = any or weight[i] > 0.0;
            } else {
                weight[i] = 0.0;
            }
            for (0..groups) |g| {
                const next = phase[g] + inc[g] * splat(pitch);
                phase[g] = @select(f32, next >= splat(1.0), next - splat(1.0), next);
            }
        }
        for (0..groups) |g| hot[g].offset = wrapped_v(hot[g].offset);
        self.hot = hot;
        self.share = share;
        self.running = running;
        self.fresh = fresh;
        return any;
    }

    /// A steady block in four passes over it, group by group:
    /// (1) the phases, the wraps and the late phase of every step, the edges
    /// kept as events; (2) the phase warps over all steps; (3) voice by voice
    /// in order, the edges of its events, the place of a step's side and the
    /// residual it reads; (4) the wave, the wave warps, the sum and the
    /// half-band filters. Each voice does what the one pass does, in the
    /// same order: the passes only keep each loop's constants in the
    /// registers (pow in 2, tanh in 4) instead of all of them at once.
    fn render_steady(self: *UnisonEdges, comptime f: u8, b: Block, out: *[BLOCK][ROOM]f32, weight: []f32, scratch: *Scratch, shape: *we.Shape, phase0: [GROUPS]V, inc: [GROUPS]V, slope: [GROUPS]V, groups: usize) bool {
        std.debug.assert(!scratch.busy); // one thread renders the voices
        scratch.busy = true;
        if (builtin.is_test) scratch.steady_blocks += 1;
        defer scratch.busy = false;
        // Through pointers: read as `scratch.x[i]`, a Debug build copies the
        // whole array onto the stack at every such place.
        const xs = &scratch.x;
        const lines = &scratch.resid;
        const evs = &scratch.events;
        const len = weight.len;
        const c = b.center;
        const ff: f32 = @floatFromInt(f);
        for (0..groups) |g| {
            // Pass 1.
            var events: usize = 0;
            var ph = phase0[g];
            var hot = self.hot[g];
            var next_edge = shape_next(shape, hot.last);
            for (0..len) |i| {
                const pitch: f32 = if (c.pitch) |p| p[i] else 1.0;
                const d = step_of_v(inc[g] * splat(pitch) + slope[g], f);
                const base = ph + hot.offset;
                const p0 = hot.past[0];
                const p1 = hot.past[1];
                const p2 = hot.past[2];
                var last = hot.last;
                inline for (0..f) |j| {
                    const jf: f32 = @floatFromInt(j);
                    const at = wrapped_v(base + splat(jf) * d);
                    // Nothing to cross unless the phase went back (over the
                    // end of its cycle, or against the pitch) or reached the
                    // next edge: one test for nearly every step.
                    if (@reduce(.Or, either(at < last, at >= next_edge))) {
                        events = crossings(shape, evs, events, at, last, d, i, j);
                        next_edge = shape_next(shape, at);
                    }
                    last = at;
                    const rest: f32 = comptime D * ff - jf - ff - ff;
                    var late = at - splat(jf) * d - splat(ff) * p0 - splat(ff) * p1 - splat(rest) * p2;
                    late -= @floor(late);
                    xs[i * f + j] = @select(f32, late >= splat(1.0), splat(0.0), late);
                }
                hot.last = last;
                hot.past = .{ d, p0, p1 };
                hot.offset += slope[g];
                const next = ph + inc[g] * splat(pitch);
                ph = @select(f32, next >= splat(1.0), next - splat(1.0), next);
            }
            hot.offset = wrapped_v(hot.offset);
            self.hot[g] = hot;
            // Pass 2.
            for (xs[0 .. len * f]) |*x| x.* = phase_v(&shape.phase, x.*);
            // Pass 3: the residuals of each voice for the whole block in a
            // line, its edges added where they fall, in the order of the one
            // pass; the sides of a step only while one is under way.
            for (0..LANES) |l| {
                inline for (0..f) |r| self.residual[r][g * LANES + l].lay_out(lines[l][r][0 .. minblep_length + len]);
            }
            var placed: [LANES]usize = .{0} ** LANES;
            for (evs[0..events]) |*ev| {
                const jump = shape.jumps_at(ev.k);
                const now = @as(usize, ev.i) * f + ev.j;
                var left = ev.crossed;
                while (left != 0) : (left &= left - 1) {
                    const l: usize = @ctz(left);
                    const lane = g * LANES + l;
                    if (lane >= self.voices) break;
                    self.place_until(xs, lane, l, &placed[l], now);
                    const base_d = ev.d[l] * ff;
                    self.expect_step(f, lane, ev.since[l], shape.step[ev.k]);
                    inline for (0..f) |r| {
                        const steps_on = (r + f - ev.j) % f;
                        // A step of the sample already read waits for the next.
                        const read: usize = @as(usize, ev.i) + @intFromBool(r < ev.j);
                        blep_mod.SyncBlep.add_edge_to(lines[l][r][read..][0..minblep_length], (@as(f32, @floatFromInt(steps_on)) + ev.since[l]) / ff, jump.value, base_d * jump.slope, base_d * base_d * jump.curve);
                    }
                }
            }
            for (0..LANES) |l| {
                const lane = g * LANES + l;
                self.place_until(xs, lane, l, &placed[l], len * f);
                inline for (0..f) |r| self.residual[r][lane].take_back(lines[l][r][len..][0..minblep_length]);
            }
            // Pass 4.
            const line_a = &scratch.line_a;
            const line_b = &scratch.line_b;
            if (f == 4) self.down_a[g].lay_out(line_a);
            if (f >= 2) self.down_b[g].lay_out(line_b);
            var i: usize = 0;
            while (i < len) : (i += LANES) {
                var resid: [f][LANES]V = undefined;
                inline for (0..f) |j| {
                    var rows: [LANES]V = undefined;
                    inline for (0..LANES) |l| rows[l] = lines[l][j][i..][0..LANES].*;
                    resid[j] = turned(rows);
                }
                for (0..@min(LANES, len - i)) |t| {
                    var steps: [f]V = undefined;
                    inline for (0..f) |j| steps[j] = chain_v(&shape.chain, wave_v(shape.naive, xs[(i + t) * f + j])) + resid[j][t];
                    switch (f) {
                        1 => out[i + t][g * LANES ..][0..LANES].* = steps[0],
                        2 => line_b.put(i + t, steps[0], steps[1]),
                        else => {
                            line_a.put(2 * (i + t), steps[0], steps[1]);
                            line_a.put(2 * (i + t) + 1, steps[2], steps[3]);
                        },
                    }
                }
            }
            if (f == 4) {
                for (0..len) |k| line_b.put(k, line_a.at(2 * k), line_a.at(2 * k + 1));
                self.down_a[g].take_back(line_a, 2 * len);
            }
            if (f >= 2) {
                for (0..len) |k| out[k][g * LANES ..][0..LANES].* = line_b.at(k);
                self.down_b[g].take_back(line_b, len);
            }
        }
        @memset(weight, 1.0);
        self.fresh = false;
        return true;
    }

    /// The next edge of a cycle behind each phase, 2 where none is left in it.
    inline fn shape_next(shape: *const we.Shape, phase: V) V {
        var next = splat(2.0);
        for (shape.pos[0..shape.count]) |pos| next = @select(f32, splat(pos) > phase, @min(next, splat(pos)), next);
        return next;
    }

    /// The edges the voices cross from `last` to `at`, behind the `count`
    /// events of `evs`: what is left of the old cycle, the earliest first,
    /// then the new. How many events there are then.
    noinline fn crossings(shape: *const we.Shape, evs: *[MAX_EVENTS]Event, count: usize, at: V, last: V, d: V, i: usize, j: u8) usize {
        var events = count;
        const wrap = at < last - splat(0.5);
        const way = @select(f32, wrap, at + splat(1.0) - last, at - last);
        for ([_]bool{ true, false }) |old| {
            for (0..shape.count) |k| {
                const pos = splat(shape.pos[k]);
                const crossed = if (old) both(wrap, pos > last) else either(both(wrap, pos <= at), both(both(!wrap, pos > last), pos <= at));
                const mask: u8 = @bitCast(crossed);
                if (mask == 0) continue;
                evs[events] = .{ .since = (if (old) at + splat(1.0) - pos else at - pos) / way, .d = d, .crossed = mask, .i = @intCast(i), .j = j, .k = @intCast(k) };
                events += 1;
            }
        }
        return events;
    }

    /// The reads of voice `lane` from `from` up to `to`, each on the side of
    /// the steps under way; none is, nearly always.
    inline fn place_until(self: *UnisonEdges, xs: *[BLOCK * MAX_FACTOR]V, lane: usize, l: usize, from: *usize, to: usize) void {
        const s = &self.sides[lane];
        while (s.count > 0 and from.* < to) : (from.* += 1) {
            const x = &@as(*[LANES]f32, @ptrCast(&xs[from.*]))[l];
            x.* = s.place(x.*, 0);
        }
        from.* = to;
    }

    /// As WarpEdges.start, for every voice at once.
    fn start(self: *UnisonEdges, comptime f: u8, shape: *we.Shape, phase: [GROUPS]V, inc: [GROUPS]V, groups: usize, voices: usize) void {
        self.residual = .{.{blep_mod.SyncBlep{}} ** ROOM} ** MAX_FACTOR;
        self.sides = .{blep_mod.StepSides{}} ** ROOM;
        self.down_a = .{HalfBandV{}} ** GROUPS;
        self.down_b = .{HalfBandV{}} ** GROUPS;
        self.wave = shape.naive;
        self.factor = f;
        self.running = true;
        self.voices = voices;
        const prime: f32 = @floatFromInt(WE.PRIME);
        for (0..groups) |g| {
            const offset = wrapped_v(splat(we.lead_of(f)) * inc[g]);
            const d = step_of_v(inc[g], f);
            var hot = Hot{
                .offset = offset,
                .past = .{d} ** 3,
                .last = wrapped_v(phase[g] - splat(prime) * inc[g] - d + offset),
            };
            for (0..WE.PRIME) |k| {
                const before = wrapped_v(phase[g] - splat(@floatFromInt(WE.PRIME - k)) * inc[g]);
                _ = self.decimate_one(f, g, self.generate(f, g, &hot, shape, before + hot.offset, d));
            }
            self.hot[g] = hot;
        }
    }

    inline fn decimate_one(self: *UnisonEdges, comptime f: u8, g: usize, v: [f]V) V {
        switch (f) {
            1 => return v[0],
            2 => return self.down_b[g].step(v[0], v[1]),
            else => {
                const first = self.down_a[g].step(v[0], v[1]);
                return self.down_b[g].step(first, self.down_a[g].step(v[2], v[3]));
            },
        }
    }

    /// One sample of a vector of voices: as WarpEdges.generate, lane by lane.
    inline fn generate(self: *UnisonEdges, comptime f: u8, g: usize, hot: *Hot, shape: *we.Shape, base: V, d: V) [f]V {
        const ff: f32 = @floatFromInt(f);
        const p0 = hot.past[0];
        const p1 = hot.past[1];
        const p2 = hot.past[2];
        var last = hot.last;
        var out: [f]V = undefined;
        inline for (0..f) |j| {
            const jf: f32 = @floatFromInt(j);
            const at = wrapped_v(base + splat(jf) * d);
            const wrap = at < last - splat(0.5);
            const way = @select(f32, wrap, at + splat(1.0) - last, at - last);
            // What is left of the old cycle, the earliest first, then the new.
            for (0..shape.count) |k| {
                const pos = splat(shape.pos[k]);
                const crossed = both(wrap, pos > last);
                if (@reduce(.Or, crossed)) {
                    const since = (at + splat(1.0) - pos) / way;
                    self.edges(f, j, g, shape, k, crossed, since, d);
                }
            }
            for (0..shape.count) |k| {
                const pos = splat(shape.pos[k]);
                const crossed = either(both(wrap, pos <= at), both(both(!wrap, pos > last), pos <= at));
                if (@reduce(.Or, crossed)) {
                    const since = (at - pos) / way;
                    self.edges(f, j, g, shape, k, crossed, since, d);
                }
            }
            last = at;

            const rest: f32 = comptime D * ff - jf - ff - ff;
            var late = at - splat(jf) * d - splat(ff) * p0 - splat(ff) * p1 - splat(rest) * p2;
            late -= @floor(late);
            late = @select(f32, late >= splat(1.0), splat(0.0), late);
            var x = phase_v(&shape.phase, late);
            inline for (0..LANES) |l| {
                const s = &self.sides[g * LANES + l];
                if (s.count > 0) x[l] = s.place(x[l], 0);
            }
            var wave = wave_v(shape.naive, x);
            wave = chain_v(&shape.chain, wave);
            var residual: V = undefined;
            inline for (0..LANES) |l| residual[l] = self.residual[j][g * LANES + l].read();
            out[j] = wave + residual;
        }
        hot.last = last;
        hot.past = .{ d, p0, p1 };
        return out;
    }

    /// Edge `k` for the voices of group `g` in `crossed`.
    noinline fn edges(self: *UnisonEdges, comptime f: u8, comptime j: usize, g: usize, shape: *we.Shape, k: usize, crossed: @Vector(LANES, bool), since: V, d: V) void {
        const jump = shape.jumps_at(k);
        inline for (0..LANES) |l| {
            const lane = g * LANES + l;
            if (crossed[l] and lane < self.voices) {
                const base = d[l] * @as(f32, @floatFromInt(f));
                self.add(f, j, lane, since[l], shape.step[k], jump.value, base * jump.slope, base * base * jump.curve);
            }
        }
    }

    /// As WarpEdges.add, for voice `lane`.
    fn add(self: *UnisonEdges, comptime f: u8, comptime next_read: usize, lane: usize, since: f32, step: we.Step, value: f32, slope: f32, curve: f32) void {
        const ff: f32 = @floatFromInt(f);
        self.expect_step(f, lane, since, step);
        inline for (0..f) |r| {
            const steps_on = (r + f - next_read) % f;
            self.residual[r][lane].add_edge((@as(f32, @floatFromInt(steps_on)) + since) / ff, value, slope, curve);
        }
    }

    /// A step `since` steps of the generator ago, for the side its reads take.
    fn expect_step(self: *UnisonEdges, comptime f: u8, lane: usize, since: f32, step: we.Step) void {
        if (step == .none) return;
        const ff: f32 = @floatFromInt(f);
        // The reads before it, D samples less what the step is past. Counted
        // from the first number `since` (a step at the most) can give.
        const least: u8 = comptime @as(u8, @intFromFloat(D)) * f - 2;
        var reads: u8 = if (since < 1.5) least else 0;
        while (reads < 4 * MAX_FACTOR) : (reads += 1) {
            const before = std.math.clamp((@as(f32, @floatFromInt(reads % f)) + since) / ff, 0.0, 1.0);
            if (!(@as(f32, @floatFromInt(reads / f)) + before < D)) break;
        }
        self.sides[lane].expect(reads, step == .half, 0);
    }
};

/// The phase warps of a chain for a vector of phases.
inline fn phase_v(chain: *const we.PhaseChain, phase: V) V {
    var out = phase;
    inline for (0..SLOTS) |i| {
        if (chain.modes[i] != .none) out = warp.apply_phase_warp_v(LANES, chain.modes[i], out, chain.amounts[i]);
    }
    return out;
}

/// The wave warps of a chain for a vector of samples.
inline fn chain_v(chain: *const we.Chain, x: V) V {
    var out = x;
    inline for (0..SLOTS) |i| {
        if (chain.modes[i] != .none) out = warp.apply_wave_warp_with_v(LANES, chain.modes[i], out, chain.coeffs[i]);
    }
    return out;
}

/// oscillator.sync_value for a vector of phases.
inline fn wave_v(w: oscillator.SyncWave, p: V) V {
    switch (w) {
        .saw => return splat(2.0) * p - splat(1.0),
        .square => return @select(f32, p < splat(0.5), splat(1.0), splat(-1.0)),
        .triangle => return @select(f32, p < splat(0.25), splat(4.0) * p, @select(f32, p < splat(0.75), splat(2.0) - splat(4.0) * p, splat(4.0) * p - splat(4.0))),
        .sine => {
            var out: V = undefined;
            inline for (0..LANES) |l| out[l] = oscillator.sine_of_phase(p[l]);
            return out;
        },
    }
}

/// The read phase (the voice's phase and its offset, as the unison kernel
/// reads it) and the increment of side voices 1 to n - 1 of a unison, for
/// UnisonEdges.Block.
pub fn lanes_of(config: anytype, n: usize, phases: *const [voice.MAX_UNISON]f32, ratio: *const [voice.MAX_UNISON]f32, inc: f32, phase_out: *[ROOM]f32, inc_out: *[ROOM]f32) void {
    _ = config;
    for (1..@max(n, 1)) |u| {
        phase_out[u - 1] = phases[u];
        inc_out[u - 1] = inc * ratio[u];
    }
}

/// The voices of the pool whose side voices take this path: it hands out
/// the lowest free voice, so these are the voices of up to 64 notes at once,
/// each with three oscillators. A voice past them keeps its tables for its
/// side voices (its center voice takes its own path).
pub const POOL_VOICES = 64;

/// The side voices of a unison of `n` voices for a block, with the path
/// `path` (null past the pool): their read phases and increments from the
/// unison's (`phases`, `ratio`, the oscillator's increment in `center`),
/// rendered into `out` and `weight`. With `live` false the path rests.
/// Whether any side voice takes part.
pub fn side_voices(
    path: ?*UnisonEdges,
    live: bool,
    center: WE.Block,
    config: anytype,
    n: usize,
    ratio: *const [voice.MAX_UNISON]f32,
    phases: *const [voice.MAX_UNISON]f32,
    out: *[BLOCK][ROOM]f32,
    weight: []f32,
    scratch: ?*Scratch,
) bool {
    const p = path orelse return false;
    if (!live or n <= 1) {
        p.idle();
        return false;
    }
    var phase: [ROOM]f32 = .{0.0} ** ROOM;
    var inc: [ROOM]f32 = .{0.0} ** ROOM;
    lanes_of(config, n, phases, ratio, center.inc, &phase, &inc);
    return p.render(.{ .center = center, .phase = &phase, .inc = &inc, .voices = n - 1, .scratch = scratch }, out, weight);
}

// ══════════════════════════════════════════════════════════════════════
// TESTS
// ══════════════════════════════════════════════════════════════════════

fn slot_of(mode: warp.WaveWarpMode, amount: f32) voice.WarpSlotState {
    const coeffs = warp.wave_coeffs(mode, amount);
    return .{ .wave_mode = @intFromEnum(mode), .amount = amount, .wave_gain = coeffs.gain, .wave_norm = coeffs.norm };
}

fn phase_slot(mode: warp.PhaseWarpMode, amount: f32) voice.WarpSlotState {
    return .{ .phase_mode = @intFromEnum(mode), .amount = amount };
}

test "unison edges: the passes over a steady block are bit for bit the one pass, every voice, every rate, with edges, warps, a pitch ramp and a glide, before and after a ramp of the warps" {
    // Two paths on the same blocks: one without the work space (every block
    // the one pass), one with it (steady blocks in passes). Their output and
    // weight must be the same bits; the passes must have been taken.
    const Case = struct { wave: oscillator.WaveType, slots: [SLOTS]voice.WarpSlotState };
    const cases = [_]Case{
        .{ .wave = .saw, .slots = .{ phase_slot(.bend_pos, 0.5), slot_of(.clip, 0.5) } },
        .{ .wave = .saw, .slots = .{ slot_of(.fold, 0.7), .{} } },
        .{ .wave = .square, .slots = .{ phase_slot(.pwm, 0.6), slot_of(.clip, 0.4) } },
        .{ .wave = .triangle, .slots = .{ phase_slot(.mirror, 0.4), .{} } },
        .{ .wave = .sine, .slots = .{ phase_slot(.phase_dist, 0.8), .{} } },
    };
    // Two groups of eight and a block of the engine; one group and a block
    // that is no multiple of eight.
    const Shape = struct { voices: usize, len: usize };
    const scratch = try std.testing.allocator.create(Scratch);
    defer std.testing.allocator.destroy(scratch);
    scratch.* = .{};
    var compared: usize = 0;
    var peak: f32 = 0.0;
    for ([_]Shape{ .{ .voices = 15, .len = BLOCK }, .{ .voices = 3, .len = 37 } }) |shape| {
        const voices = shape.voices;
        const len = shape.len;
        const steady_before = scratch.steady_blocks;
        const compared_before = compared;
        for (cases) |case| for ([_]u8{ 1, 2, 4 }) |factor| {
            var one = UnisonEdges{ .residual = undefined, .sides = undefined, .down_a = undefined, .down_b = undefined, .hot = undefined, .share = 0, .factor = 1, .wave = .saw, .running = false, .fresh = false, .voices = 0 };
            one.note_start();
            var passes = one;
            var phase: [ROOM]f32 = .{0.0} ** ROOM;
            var inc: [ROOM]f32 = .{0.0} ** ROOM;
            for (0..voices) |k| {
                phase[k] = @as(f32, @floatFromInt(k)) * 0.0731;
                // Up to C7 and beyond: edges every few samples.
                inc[k] = (440.0 * @as(f32, @floatFromInt(1 + k % 5)) + 13.0 * @as(f32, @floatFromInt(k))) / 48_000.0;
            }
            var out_one: [BLOCK][ROOM]f32 = undefined;
            var out_passes: [BLOCK][ROOM]f32 = undefined;
            var w_one: [BLOCK]f32 = undefined;
            var w_passes: [BLOCK]f32 = undefined;
            var pitch: [BLOCK]f32 = undefined;
            var ramp: [BLOCK][voice.OSC_COUNT][SLOTS]voice.WarpSlotState = undefined;
            for (0..32) |blk| {
                // Over blocks 10 and 11 the warps come from half of their
                // amount: those take the one pass, and what the passes left of
                // the edges and in the filters has to go on in it and back.
                const ramps = blk == 10 or blk == 11;
                for (ramp[0..len], 0..) |*at, i| {
                    const part = 0.5 + 0.5 * @as(f32, @floatFromInt((blk -% 10) % 2 * len + i + 1)) / @as(f32, @floatFromInt(2 * len));
                    at[0] = case.slots;
                    for (&at[0]) |*slot| {
                        if (slot.amount == 0.0) continue;
                        const amount = slot.amount * part;
                        slot.* = if (slot.wave_mode != 0) slot_of(@enumFromInt(slot.wave_mode), amount) else phase_slot(@enumFromInt(slot.phase_mode), amount);
                    }
                }
                // From block 18 on the voices glide, each block at a pitch of
                // its own: the passes come after by a slope.
                if (blk >= 18) for (inc[0..voices]) |*d| {
                    d.* *= 1.004;
                };
                for (0..len) |i| pitch[i] = 1.0 + 0.03 * @sin(@as(f32, @floatFromInt(blk * len + i)) * 0.013);
                const center = WE.Block{
                    .wave = case.wave,
                    .slots = case.slots,
                    .ramp = if (ramps) &ramp else null,
                    .osc = 0,
                    .factor = factor,
                    .phase = 0.0,
                    .inc = 0.0,
                    .pitch = if (blk >= 6) pitch[0..len] else null,
                };
                const a = one.render(.{ .center = center, .phase = &phase, .inc = &inc, .voices = voices }, &out_one, w_one[0..len]);
                const b = passes.render(.{ .center = center, .phase = &phase, .inc = &inc, .voices = voices, .scratch = scratch }, &out_passes, w_passes[0..len]);
                try std.testing.expectEqual(a, b);
                for (0..len) |i| {
                    try std.testing.expectEqual(@as(u32, @bitCast(w_one[i])), @as(u32, @bitCast(w_passes[i])));
                    for (0..voices) |k| {
                        try std.testing.expectEqual(@as(u32, @bitCast(out_one[i][k])), @as(u32, @bitCast(out_passes[i][k])));
                        peak = @max(peak, @abs(out_one[i][k]));
                    }
                }
                compared += 1;
                for (0..voices) |k| {
                    for (0..len) |i| {
                        phase[k] += inc[k] * (if (blk >= 6) pitch[i] else 1.0);
                        if (phase[k] >= 1.0) phase[k] -= 1.0;
                    }
                }
            }
        };
        const steady = scratch.steady_blocks - steady_before;
        const taken = compared - compared_before;
        std.debug.print("\n  [unison edges] {d} side voices, blocks of {d}: {d} compared bit for bit, {d} of them in passes, peak {d:.4}\n", .{ voices, len, taken, steady, peak });
        // The passes were taken (all but the first blocks of a start and its
        // fade, and the two of the ramp).
        try std.testing.expect(steady >= taken / 2);
    }
    // Audible.
    try std.testing.expect(peak > 0.1);
}

test "unison edges: every side voice is what the path of a single voice makes at its phase and increment, at every rate, through a start, a pitch ramp and a glide of the warps (#530)" {
    const Case = struct { wave: oscillator.WaveType, slots: [SLOTS]voice.WarpSlotState };
    const cases = [_]Case{
        .{ .wave = .saw, .slots = .{ slot_of(.fold, 0.7), .{} } },
        .{ .wave = .square, .slots = .{ phase_slot(.pwm, 0.6), slot_of(.clip, 0.4) } },
        .{ .wave = .saw, .slots = .{ phase_slot(.bend_pos, 0.5), slot_of(.clip, 0.5) } },
        .{ .wave = .triangle, .slots = .{ phase_slot(.mirror, 0.4), .{} } },
        .{ .wave = .sine, .slots = .{ phase_slot(.phase_dist, 0.8), .{} } },
    };
    // Fifteen: every side voice of the largest unison, both vectors full but one lane.
    const voices = 15;
    var worst: f32 = 0.0;
    for (cases) |case| {
        for ([_]u8{ 1, 2, 4 }) |factor| {
            var lanes = UnisonEdges{ .residual = undefined, .sides = undefined, .down_a = undefined, .down_b = undefined, .hot = undefined, .share = 0, .factor = 1, .wave = .saw, .running = false, .fresh = false, .voices = 0 };
            lanes.note_start();
            var single: [voices]WE = undefined;
            for (&single) |*s| s.note_start();
            var phase: [ROOM]f32 = .{0.0} ** ROOM;
            var inc: [ROOM]f32 = .{0.0} ** ROOM;
            for (0..voices) |k| {
                phase[k] = @as(f32, @floatFromInt(k)) * 0.0731;
                inc[k] = (440.0 + 13.0 * @as(f32, @floatFromInt(k))) / 48_000.0;
            }
            var out: [BLOCK][ROOM]f32 = undefined;
            var weight: [BLOCK]f32 = undefined;
            var one: [BLOCK]f32 = undefined;
            var one_weight: [BLOCK]f32 = undefined;
            var ramp: [BLOCK][voice.OSC_COUNT][SLOTS]voice.WarpSlotState = undefined;
            var pitch: [BLOCK]f32 = undefined;
            for (0..24) |blk| {
                // Blocks 0-3 without the warps, 4-5 the warps gliding in, from 10
                // a pitch ramp; from 4 on the warps.
                const gliding = blk == 4 or blk == 5;
                for (0..BLOCK) |i| {
                    const t = @as(f32, @floatFromInt((blk - @min(blk, 4)) * BLOCK + i)) / @as(f32, 2 * BLOCK);
                    var slots = case.slots;
                    inline for (0..SLOTS) |s| {
                        if (slots[s].amount > 0.0 and gliding) {
                            const a = slots[s].amount * @min(1.0, t);
                            slots[s] = if (slots[s].wave_mode != 0) slot_of(@enumFromInt(slots[s].wave_mode), a) else phase_slot(@enumFromInt(slots[s].phase_mode), a);
                        }
                    }
                    ramp[i][0] = slots;
                    pitch[i] = 1.0 + 0.02 * @sin(@as(f32, @floatFromInt(blk * BLOCK + i)) * 0.01);
                }
                const on = blk >= 4;
                const center = WE.Block{
                    .wave = case.wave,
                    .slots = if (on) ramp[BLOCK - 1][0] else .{ .{}, .{} },
                    .ramp = if (gliding) &ramp else null,
                    .osc = 0,
                    .factor = factor,
                    .phase = 0.0,
                    .inc = 0.0,
                    .pitch = if (blk >= 10) &pitch else null,
                };
                _ = lanes.render(.{ .center = center, .phase = &phase, .inc = &inc, .voices = voices }, &out, &weight);
                for (0..voices) |k| {
                    var b = center;
                    b.phase = phase[k];
                    b.inc = inc[k];
                    _ = single[k].render(b, &one, &one_weight);
                    for (0..BLOCK) |i| {
                        try std.testing.expectEqual(one_weight[i], weight[i]);
                        if (weight[i] > 0.0) worst = @max(worst, @abs(out[i][k] - one[i]));
                    }
                }
                for (0..voices) |k| {
                    for (0..BLOCK) |i| {
                        phase[k] += inc[k] * (if (blk >= 10) pitch[i] else 1.0);
                        if (phase[k] >= 1.0) phase[k] -= 1.0;
                    }
                }
            }
        }
    }
    std.debug.print("\n    [#530] unison edges against the single path, every lane, case and rate: largest difference {e:.2}\n", .{worst});
    try std.testing.expect(worst < 2e-5);
}
