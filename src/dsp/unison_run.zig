//! The voices of a unison over a block, one after the other.
//!
//! Sample by sample through the voice loop, a unison of 16 on three
//! oscillators spent more time on the way round the loop than on its voices.
//! A unison with nothing done to it (no warp, no modulation by another
//! oscillator, no sync) needs none of that: each voice is a table read along
//! a straight or a bent line. Here one voice reads its whole block, eight
//! samples at a time out of one level of one table, then the next.
//!
//! At rest the phase of a voice is a whole number (turns.zig) and its steps
//! add up without rounding. Where the pitch or the detune moves, how far the
//! pitch has gone at each sample is worked out once for all voices (`Along`),
//! and a voice's phase is where it began plus that times its own step,
//! rounded once there instead of once a sample. The phase at the end of the
//! block is the one every other path goes on from.

const std = @import("std");
const mip = @import("mip_tables.zig");
const oscillator = @import("oscillator.zig");
const turns = @import("turns.zig");
const unison = @import("unison.zig");

pub const BLOCK = 128;
const LANES = 8;
const V = @Vector(LANES, f32);

/// How far the pitch has gone at each sample of a block, in steps of a voice
/// at rest, and at the end of it.
pub const Along = struct {
    /// The sum of the pitch before each sample.
    at: [BLOCK]f32 align(32),
    end: f64,
    /// The same with each step weighted by how much of the block is over: what
    /// a detune adds that goes in a straight line from one value to another.
    bent: [BLOCK]f32 align(32),
    bent_end: f64,
    /// Some detune moves: `bent` and `bent_end` are filled, else they are anything.
    bends: bool,
    /// The highest pitch in the block, at least 1.
    top: f32,
    /// The pitch stands at 1 over the whole block.
    still: bool,

    const REST: [BLOCK]f32 = blk: {
        var at: [BLOCK]f32 = undefined;
        for (&at, 0..) |*x, i| x.* = @floatFromInt(i);
        break :blk at;
    };

    /// `pitch`: the factor of each sample, null where it stands at 1.
    /// `bends`: some detune moves, `bent` is needed.
    pub fn of(self: *Along, pitch: ?[]const f32, frames: usize, bends: bool) void {
        self.top = 1.0;
        self.still = pitch == null;
        if (pitch) |ramp| {
            var sum: f64 = 0.0;
            for (self.at[0..frames], ramp[0..frames]) |*x, p| {
                x.* = @floatCast(sum);
                sum += p;
                self.top = @max(self.top, p);
            }
            self.end = sum;
            // The lanes beyond the last sample are read and thrown away.
            @memset(self.at[frames..], @floatCast(sum));
        } else {
            self.at = REST;
            self.end = @floatFromInt(frames);
        }
        self.bends = bends;
        if (!bends) return;
        const step = 1.0 / @as(f64, @floatFromInt(frames));
        var sum: f64 = 0.0;
        for (self.bent[0..frames], 0..) |*x, i| {
            x.* = @floatCast(sum);
            sum += @as(f64, if (pitch) |ramp| ramp[i] else 1.0) * step * @as(f64, @floatFromInt(i + 1));
        }
        self.bent_end = sum;
        @memset(self.bent[frames..], @floatCast(sum));
    }
};

/// What a voice takes from a block: its detune as a ratio of the oscillator's
/// step and in levels of the tables, its level left and right, and (for who
/// wants the sum before the mix) its gain. The same for every note of a part.
pub const Take = struct {
    ratio: f32 = 1.0,
    up: f32 = 0.0,
    left: f32,
    right: f32,
    gain: f32,

    pub fn of(semitones: f32, left: f32, right: f32, gain: f32) Take {
        const octaves = semitones / 12.0;
        return .{ .ratio = std.math.exp2(octaves), .up = octaves * mip.PER_OCTAVE, .left = left, .right = right, .gain = gain };
    }
};

const OSCS = 3;

/// Where the unisons of a part stand at the end of a block.
pub const Stand = struct {
    count: [OSCS]usize = .{0} ** OSCS,
    wave: [OSCS]mip.Wave = .{.saw} ** OSCS,
    /// The level of the oscillator: one at rest is not worked out.
    level: [OSCS]f32 = .{0.0} ** OSCS,
    detune: [OSCS]f32 = .{0.0} ** OSCS,
    takes: [OSCS][unison.MAX_UNISON]Take = undefined,
};

/// An oscillator at this level or under it is left out.
const HEARD: f32 = 0.001;

/// What the unisons of a part take from a block, the same for all its notes.
pub const Takes = struct {
    now: Stand,
    was: Stand,
    /// Level, pan, blend or detune goes from `was` to `now` over the block.
    moves: [OSCS]bool,
    /// Some detune moves: `Along` needs `bent`.
    bends: bool,

    /// For a block: the unisons as their controls have them now, coming from
    /// `before`, null where nothing sounded, and that is where they begin.
    /// Whether every unison reads tables, which is what a run reads.
    pub fn set(
        self: *Takes,
        before: ?*const Stand,
        configs: [OSCS]*const unison.UnisonConfig,
        waves: [OSCS]oscillator.WaveType,
        levels: [OSCS]f32,
        pans: [OSCS]f32,
    ) bool {
        self.bends = false;
        self.moves = .{false} ** OSCS;
        var all = true;
        for (0..OSCS) |k| {
            // Noise has no pitch to detune: one voice, whatever the count.
            const n = if (waves[k] == .noise) 1 else configs[k].voice_count();
            self.now.count[k] = n;
            self.now.level[k] = levels[k];
            self.now.detune[k] = configs[k].detune;
            if (n <= 1) continue;
            // One that is not heard does not keep the others from it. The
            // first is read by the scope and the recorder at any level.
            const heard = k == 0 or levels[k] > HEARD or (if (before) |b| b.count[k] == n and b.level[k] > HEARD else false);
            if (heard and !oscillator.reads_tables(waves[k])) all = false;
            self.now.wave[k] = oscillator.table_of(waves[k]);
            for (self.now.takes[k][0..n], configs[k].voices[0..n]) |*take, v| {
                const theta = (std.math.clamp(pans[k] + v.pan, -1.0, 1.0) + 1.0) * (std.math.pi / 4.0);
                take.* = Take.of(v.detune_offset, levels[k] * v.gain * @cos(theta), levels[k] * v.gain * @sin(theta), v.gain);
            }
            // Another number of voices is another sound: no way between them.
            const from = before orelse continue;
            if (from.count[k] != n) continue;
            self.was.level[k] = from.level[k];
            self.was.takes[k] = from.takes[k];
            for (self.now.takes[k][0..n], from.takes[k][0..n]) |a, b| {
                if (a.ratio != b.ratio) self.bends = true;
                if (!std.meta.eql(a, b)) self.moves[k] = true;
            }
        }
        return all;
    }

    /// Whether oscillator `k` is a unison heard in this block.
    pub inline fn sounds(self: *const Takes, k: usize) bool {
        return self.now.count[k] > 1 and (self.now.level[k] > HEARD or (self.moves[k] and self.was.level[k] > HEARD));
    }

    /// The voices of oscillator `k` for a note, added to `left`, `right` and
    /// `mono` (without the level): see `render`.
    pub fn play(
        self: *const Takes,
        k: usize,
        inc: f32,
        center: *f32,
        sides: *[unison.MAX_UNISON]f32,
        rests: *[unison.MAX_UNISON]u8,
        along: *const Along,
        frames: usize,
        left: *[BLOCK]f32,
        right: *[BLOCK]f32,
        mono: ?*[BLOCK]f32,
    ) void {
        const n = self.now.count[k];
        render(self.now.wave[k], inc, center, sides, rests, along, self.now.takes[k][0..n], if (self.moves[k]) self.was.takes[k][0..n] else null, frames, left, right, mono);
    }

    /// The same voices where nobody hears them: their phases go on to where
    /// `play` leaves them, and nothing is read. Turned up again the oscillator
    /// stands to the others as if it had sounded all along, whoever listened
    /// to it meanwhile.
    pub fn go_on(
        self: *const Takes,
        k: usize,
        inc: f32,
        center: *f32,
        sides: *[unison.MAX_UNISON]f32,
        rests: *[unison.MAX_UNISON]u8,
        along: *const Along,
        frames: usize,
    ) void {
        const n = self.now.count[k];
        for (self.now.takes[k][0..n], 0..) |take, u| {
            const was = if (self.moves[k]) self.was.takes[k][u] else take;
            const phase = if (u == 0) center else &sides[u];
            phase.* = oscillator.sanitize_phase(phase.*);
            const begin = turns.of(phase.*, rests[u]);
            const bends = self.moves[k] and along.bends;
            const end = turns.kept(if (along.still and !bends) end_at_rest(begin, inc, take, frames) else end_along(begin, inc, along, take, was, bends));
            phase.* = end.phase;
            rests[u] = end.rest;
        }
    }
};

/// Where a phase is after a block in which its pitch rests.
inline fn end_at_rest(begin: u32, inc: f32, now: Take, frames: usize) u32 {
    return begin +% turns.step(@as(f64, inc) * now.ratio) *% @as(u32, @intCast(frames));
}

/// Where a phase is after a block along which its pitch moves, or (`bends`)
/// its detune. It is rounded once, not at every sample: a held note stays
/// where its pitch puts it.
inline fn end_along(begin: u32, inc: f32, along: *const Along, now: Take, from: Take, bends: bool) u32 {
    var end = @as(f64, @floatFromInt(begin)) / turns.TURN + @as(f64, inc) * from.ratio * along.end;
    if (bends) end += @as(f64, inc) * (@as(f64, now.ratio) - from.ratio) * along.bent_end;
    return turns.step(end);
}

/// The voices of one oscillator over a block, added to `left` and `right`
/// (and to `mono`): the one in the middle from `center`, the others from
/// `sides`, each moved on to where it ends, `rests` what a phase has no room
/// for (turns.zig). `inc`: the oscillator's step.
/// `from`: what they took at the end of the block before, where any of it
/// moves; it goes to `now` in a straight line. Where a detune is among that,
/// `along` has to have `bent`.
pub fn render(
    wave: mip.Wave,
    inc: f32,
    center: *f32,
    sides: []f32,
    rests: []u8,
    along: *const Along,
    now: []const Take,
    from: ?[]const Take,
    frames: usize,
    left: *[BLOCK]f32,
    right: *[BLOCK]f32,
    mono: ?*[BLOCK]f32,
) void {
    // The level of the highest pitch in the block: nothing folds on the way.
    const up = mip.levels_up(inc * along.top);
    for (now, 0..) |take, u| {
        const phase = if (u == 0) center else &sides[u];
        const was = if (from) |f| f[u] else take;
        const run = mip.Run.of(wave, mip.level_at(up + @max(take.up, was.up)));
        // A slot that held noise before holds any bits.
        phase.* = oscillator.sanitize_phase(phase.*);
        const begin = turns.of(phase.*, rests[u]);
        const moves = from != null;
        const bends = moves and along.bends;
        const end = turns.kept(switch (moves) {
            inline else => |m| switch (mono != null) {
                inline else => |with_mono| if (bends)
                    voice(true, true, with_mono, run, begin, inc, along, take, was, frames, left, right, mono orelse left)
                else if (along.still)
                    straight(m, with_mono, run, begin, inc, take, was, frames, left, right, mono orelse left)
                else
                    voice(m, false, with_mono, run, begin, inc, along, take, was, frames, left, right, mono orelse left),
            },
        });
        phase.* = end.phase;
        rests[u] = end.rest;
    }
}

/// What a voice takes of its level on the way from `from` to `now` over the block.
const Levels = struct {
    l: V,
    r: V,
    g: V,
    l_by: V,
    r_by: V,
    g_by: V,

    inline fn of(now: Take, from: Take, frames: usize) Levels {
        const part = 1.0 / @as(f32, @floatFromInt(frames));
        return .{
            .l = @splat(from.left),
            .r = @splat(from.right),
            .g = @splat(from.gain),
            .l_by = @splat((now.left - from.left) * part),
            .r_by = @splat((now.right - from.right) * part),
            .g_by = @splat((now.gain - from.gain) * part),
        };
    }

    /// The eight samples from `k` of the voice, added.
    inline fn add(v: *const Levels, comptime moves: bool, comptime with_mono: bool, wave: V, k: usize, left: *[BLOCK]f32, right: *[BLOCK]f32, mono: *[BLOCK]f32) void {
        const t = V{ 1, 2, 3, 4, 5, 6, 7, 8 } + @as(V, @splat(@floatFromInt(k)));
        left[k..][0..LANES].* = @mulAdd(V, wave, if (moves) @mulAdd(V, v.l_by, t, v.l) else v.l, left[k..][0..LANES].*);
        right[k..][0..LANES].* = @mulAdd(V, wave, if (moves) @mulAdd(V, v.r_by, t, v.r) else v.r, right[k..][0..LANES].*);
        if (with_mono) mono[k..][0..LANES].* = @mulAdd(V, wave, if (moves) @mulAdd(V, v.g_by, t, v.g) else v.g, mono[k..][0..LANES].*);
    }
};

/// A voice whose pitch rests: its phases are whole numbers, and where the
/// blocks end changes nothing. Its level may move. Not inlined, as `voice` below.
noinline fn straight(
    comptime moves: bool,
    comptime with_mono: bool,
    run: mip.Run,
    begin: u32,
    inc: f32,
    now: Take,
    from: Take,
    frames: usize,
    left: *[BLOCK]f32,
    right: *[BLOCK]f32,
    mono: *[BLOCK]f32,
) u32 {
    const U = @Vector(LANES, u32);
    const step = turns.step(@as(f64, inc) * now.ratio);
    const on: U = @splat(step *% LANES);
    const levels = Levels.of(now, from, frames);
    var x = @as(U, @splat(begin)) +% @as(U, @splat(step)) *% U{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var k: usize = 0;
    while (k < frames) : (k += LANES) {
        const wave = run.turns8(x);
        x +%= on;
        levels.add(moves, with_mono, wave, k, left, right, mono);
    }
    return end_at_rest(begin, inc, now, frames);
}

/// A voice whose pitch moves, or its detune (`bends`, with its level or not).
/// Not inlined: in the voice loop's function its values went through the stack.
noinline fn voice(
    comptime moves: bool,
    comptime bends: bool,
    comptime with_mono: bool,
    run: mip.Run,
    begin: u32,
    inc: f32,
    along: *const Along,
    now: Take,
    from: Take,
    frames: usize,
    left: *[BLOCK]f32,
    right: *[BLOCK]f32,
    mono: *[BLOCK]f32,
) u32 {
    const phase = @as(f64, @floatFromInt(begin)) / turns.TURN;
    const start: V = @splat(@floatCast(phase));
    const step: V = @splat(inc * from.ratio);
    const bend: V = @splat(inc * (now.ratio - from.ratio));
    const levels = Levels.of(now, from, frames);
    var k: usize = 0;
    while (k < frames) : (k += LANES) {
        var x = @mulAdd(V, step, along.at[k..][0..LANES].*, start);
        if (bends) x = @mulAdd(V, bend, along.bent[k..][0..LANES].*, x);
        x -= @floor(x);
        levels.add(moves, with_mono, run.read8(x), k, left, right, mono);
    }
    return end_along(begin, inc, along, now, from, bends);
}

const testing = std.testing;

/// The wave added up sample by sample in double precision.
fn slowly(wave: mip.Wave, phase: f64, inc: f64, pitch: ?[]const f32, now: Take, from: Take, out: [3][]f32, level: usize) f64 {
    var p = phase;
    const n: f64 = @floatFromInt(out[0].len);
    for (out[0], out[1], out[2], 0..) |*l, *r, *m, i| {
        const t = @as(f64, @floatFromInt(i + 1)) / n;
        const on: f32 = @floatCast(t);
        const x = mip.read(wave, level, @min(@as(f32, @floatCast(p)), std.math.nextAfter(f32, 1.0, 0.0)));
        l.* += x * (from.left + (now.left - from.left) * on);
        r.* += x * (from.right + (now.right - from.right) * on);
        m.* += x * (from.gain + (now.gain - from.gain) * on);
        const ratio = @as(f64, from.ratio) + (@as(f64, now.ratio) - from.ratio) * t;
        p += inc * ratio * (if (pitch) |ramp| ramp[i] else 1.0);
        p -= @floor(p);
    }
    return p;
}

test "unison run: a voice is what it is sample by sample, at rest, bent, detuned on the way and in blocks of any length" {
    mip.init();
    // Two semitones up in a block, and down: there the highest pitch is the first.
    var up: [BLOCK]f32 = undefined;
    var down: [BLOCK]f32 = undefined;
    for (&up, &down, 0..) |*u, *d, i| {
        u.* = std.math.exp2(@as(f32, @floatFromInt(i)) / 128.0 / 6.0);
        d.* = std.math.exp2(@as(f32, @floatFromInt(BLOCK - 1 - i)) / 128.0 / 6.0);
    }
    var worst: f64 = 0.0;
    var worst_phase: f64 = 0.0;
    for ([_]f32{ 0.000_19, 0.0031, 0.047, 0.21 }) |inc| for ([_]usize{ 128, 64, 37, 1 }) |frames| for ([_]?*const [BLOCK]f32{ null, &up, &down }) |ramp| for ([_]enum { rests, level, detune }{ .rests, .level, .detune }) |moving| {
        const moves = moving != .rests;
        const now = Take.of(0.22, 0.3, 0.7, 0.5);
        const from = switch (moving) {
            .rests => now,
            .level => Take.of(0.22, 0.6, 0.1, 0.2),
            .detune => Take.of(-0.16, 0.6, 0.1, 0.2),
        };
        // What is not filled is no number: nobody may read it.
        var along: Along = undefined;
        @memset(std.mem.asBytes(&along), 0xFF);
        along.of(if (ramp) |p| p else null, frames, moving == .detune);
        var left: [BLOCK]f32 = @splat(0.0);
        var right: [BLOCK]f32 = @splat(0.0);
        var mono: [BLOCK]f32 = @splat(0.0);
        var end: f32 = 0.37;
        var none = [1]f32{0.0};
        var rests = [1]u8{0};
        render(.saw, inc, &end, &none, &rests, &along, &.{now}, if (moves) &.{from} else null, frames, &left, &right, &mono);
        var want: [3][BLOCK]f32 = @splat(@splat(0.0));
        // The highest pitch on the way, from the ramp itself and not from `along`.
        var top: f32 = 1.0;
        if (ramp) |p| for (p[0..frames]) |x| {
            top = @max(top, x);
        };
        const level = mip.level_of(inc * top * @max(now.ratio, from.ratio));
        const want_end = slowly(.saw, @as(f32, 0.37), inc, if (ramp) |p| p else null, now, from, .{ want[0][0..frames], want[1][0..frames], want[2][0..frames] }, level);
        for ([_]*const [BLOCK]f32{ &left, &right, &mono }, &want) |got, *sum| {
            for (got[0..frames], sum[0..frames]) |a, b| worst = @max(worst, @abs(@as(f64, a) - b));
        }
        const apart = @abs(@as(f64, end) - want_end);
        worst_phase = @max(worst_phase, @min(apart, 1.0 - apart));
    };
    std.debug.print("\n  a voice run against one added up: {e} apart at most, its phase {e} cycles\n", .{ worst, worst_phase });
    // Rounded once, to a 32-bit number below 1.
    try testing.expect(worst_phase < 2e-7);
    // The phase of a sample is off by 2^-24 of the cycles gone by (27 at
    // most, at the highest pitch, whose table is a sine) and of the cycle.
    try testing.expect(worst < 2e-5);
}

test "unison run: a step or a pitch that is no number or without end reads nothing beside the table" {
    mip.init();
    const bad = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), std.math.floatMax(f32), -0.3 };
    for ([_]mip.Wave{ .saw, .square, .triangle }) |wave| for (bad ++ [_]f32{0.0031}) |inc| for (bad ++ [_]f32{1.0}) |pitch| for ([_]bool{ false, true }) |moves| {
        // From the middle of the block on.
        var ramp: [BLOCK]f32 = @splat(1.0);
        @memset(ramp[BLOCK / 2 ..], pitch);
        const now = [_]Take{ Take.of(0.0, 0.3, 0.7, 0.5), Take.of(0.2, 0.3, 0.7, 0.5) };
        const from = [_]Take{ Take.of(0.1, 0.6, 0.1, 0.2), Take.of(-0.2, 0.6, 0.1, 0.2) };
        for ([_]?[]const f32{ null, &ramp }) |bent| {
            var along: Along = undefined;
            along.of(bent, BLOCK, moves);
            var left: [BLOCK]f32 = @splat(0.0);
            var right: [BLOCK]f32 = @splat(0.0);
            var mono: [BLOCK]f32 = @splat(0.0);
            var center: f32 = 0.37;
            var sides = [_]f32{ 0.0, 0.81 };
            var rests = [_]u8{ 0, 0 };
            render(wave, inc, &center, &sides, &rests, &along, &now, if (moves) &from else null, BLOCK, &left, &right, &mono);
            for (left, right, mono) |l, r, m| try testing.expect(@abs(l) < 8.0 and @abs(r) < 8.0 and @abs(m) < 8.0);
            for ([_]f32{ center, sides[1] }) |p| try testing.expect(p >= 0.0 and p < 1.0);
        }
    };
}

test "unison run: voices that go on unheard end where they do when they sound, to the bit" {
    mip.init();
    var ramp: [BLOCK]f32 = undefined;
    for (&ramp, 0..) |*p, i| p.* = 1.0 + 0.0003 * @as(f32, @floatFromInt(i));
    const bad = std.math.nan(f32);
    for ([_]?[]const f32{ null, &ramp }) |pitch| for ([_]bool{ false, true }) |moves| for ([_]bool{ false, true }) |bends| for ([_]f32{ 0.0021, 0.31, bad }) |inc| {
        var takes: Takes = undefined;
        takes.now = .{ .count = .{ 5, 0, 0 } };
        takes.was = .{ .count = .{ 5, 0, 0 } };
        takes.moves = .{ moves, false, false };
        takes.bends = moves and bends;
        for (0..5) |u| {
            const at = 0.07 * (@as(f32, @floatFromInt(u)) - 2.0);
            takes.now.takes[0][u] = Take.of(at, 0.0, 0.0, 0.4);
            takes.was.takes[0][u] = Take.of(if (bends) 2.0 * at else at, 0.0, 0.0, 0.3);
        }
        var center = [_]f32{0.37} ** 2;
        var sides: [2][unison.MAX_UNISON]f32 = undefined;
        for (&sides) |*side| for (side, 0..) |*s, u| {
            s.* = @as(f32, @floatFromInt(u)) / 17.0;
        };
        sides[0][3] = bad;
        sides[1][3] = bad;
        var rests = [_][unison.MAX_UNISON]u8{.{0} ** unison.MAX_UNISON} ** 2;
        for ([_]usize{ 128, 37, 1, 91, 128 }) |frames| {
            var along: Along = undefined;
            along.of(if (pitch) |r| r[0..frames] else null, frames, takes.bends);
            var left: [BLOCK]f32 = @splat(0.0);
            var right: [BLOCK]f32 = @splat(0.0);
            takes.play(0, inc, &center[0], &sides[0], &rests[0], &along, frames, &left, &right, null);
            takes.go_on(0, inc, &center[1], &sides[1], &rests[1], &along, frames);
            try testing.expectEqual(center[0], center[1]);
            try testing.expectEqualSlices(f32, sides[0][1..5], sides[1][1..5]);
            try testing.expectEqualSlices(u8, rests[0][0..5], rests[1][0..5]);
        }
        if (inc == 0.0021) try testing.expect(center[1] != 0.37);
    };
}

test "unison run: a note held for a minute stays on its pitch" {
    mip.init();
    const take = Take.of(0.1, 0.1, 0.1, 0.1);
    var along: Along = undefined;
    along.of(null, BLOCK, false);
    var left: [BLOCK]f32 = @splat(0.0);
    var right: [BLOCK]f32 = @splat(0.0);
    var worst: f64 = 0.0;
    var worst_added: f64 = 0.0;
    // C2, A4, E7 and a pitch at 11 kHz, at 44.1 kHz.
    for ([_]f32{ 65.406 / 44_100.0, 440.0 / 44_100.0, 2637.0 / 44_100.0, 11_000.0 / 44_100.0 }) |inc| {
        var phase: f32 = 0.2;
        var added: f32 = 0.2;
        var none = [1]f32{0.0};
        var rests = [1]u8{0};
        const step = inc * take.ratio;
        const blocks = 60 * 44_100 / BLOCK;
        for (0..blocks) |_| {
            render(.saw, inc, &phase, &none, &rests, &along, &.{take}, null, BLOCK, &left, &right, null);
            for (0..BLOCK) |_| added = oscillator.in_cycle(added + step);
        }
        // The loop's step is a 32-bit number, the run's the product itself.
        for ([_]f32{ phase, added }, [_]f64{ @as(f64, inc) * take.ratio, step }, [_]*f64{ &worst, &worst_added }) |p, by, w| {
            const true_phase = @as(f64, @as(f32, 0.2)) + by * @as(f64, blocks * BLOCK);
            const apart = @abs(@as(f64, p) - (true_phase - @floor(true_phase)));
            w.* = @max(w.*, @min(apart, 1.0 - apart));
        }
    }
    std.debug.print("\n  after a minute: the phase of a run {e} cycles off, added up sample by sample {e}\n", .{ worst, worst_added });
    // 2.6 million samples, the step of each rounded by 2^-33 of a cycle.
    try testing.expect(worst < 3.2e-4);
    // 2.6 million samples rounded so: what the voice loop does.
    try testing.expect(worst_added < 0.08);
}
