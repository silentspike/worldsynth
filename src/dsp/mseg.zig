const std = @import("std");
const mod_envelope = @import("mod_envelope.zig");

// ── MSEG: a shape drawn of points, played as an envelope or an LFO (#540) ──
// A shape is up to 64 points over its length (x from 0 to 1, y from 0 to 1).
// The segment that ends at a point has the point's kind and bend: a curve of
// the family the envelopes use, S(x) = (1 - e^(-c x)) / (1 - e^(-c)) with
// c = CURVE_C k (k from -1 to 1, 0 a straight line); an S of two such
// halves, point-symmetric about its middle; or a hold, which keeps the value
// it starts from and steps at its end. Each point may carry a random range:
// its y is drawn anew within it each time the shape heads for it, so a loop
// is never quite the same twice.
//
// A loop runs from one point to another; a loop of one point is a sustain:
// the shape stops there while the key is held. Letting go leaves the loop
// at once, from the value it has, into the segment after the loop's end: the
// part after the loop is the release, and it starts without a step, wherever
// in the loop or before it the key was let go. A voice struck again starts
// its first segment from the value it has as well.
//
// The player renders a segment in closed form (mod_envelope.fill_segment):
// no sum of steps that drifts, the same values whatever the block size, and
// a position kept to a fraction of a sample. A shape that is not one (fewer
// than two points, a zeroed one) plays DEFAULT: memory the engine never
// wrote is a triangle, not silence or garbage.

pub const MAX_POINTS: usize = 64;
/// The MSEGs of a layer (matrix sources MSEG 1 to 4).
pub const COUNT: usize = 4;
/// c of a segment at a bend of 1: e^-10, the curve leaves 0.005 % of its span
/// for the second half.
pub const CURVE_C: f32 = 10.0;
/// A held value moved by an edit of the shape is approached in this time.
pub const APPROACH_S: f32 = 0.005;

/// The lengths of a shape in the tempo, in beats (quarter notes), for the
/// parameter `beats`: 1/32, 1/16T, 1/16, 1/8T, 1/16D, 1/8, 1/4T, 1/8D, 1/4,
/// 1/2T, 1/4D, 1/2, 1/1T, 1/2D, 1 bar, 1/1D, 2, 4, 8, 16 and 32 bars.
pub const BEATS = [_]f32{ 0.125, 1.0 / 6.0, 0.25, 1.0 / 3.0, 0.375, 0.5, 2.0 / 3.0, 0.75, 1.0, 4.0 / 3.0, 1.5, 2.0, 8.0 / 3.0, 3.0, 4.0, 6.0, 8.0, 16.0, 32.0, 64.0, 128.0 };
pub const BEATS_DEFAULT: usize = 14;

/// The length of a shape in samples: `seconds`, or in the tempo `BEATS[index]` at `bpm`.
pub fn length_samples(sync: bool, seconds: f32, index: f32, bpm: f32, sample_rate: f32) f32 {
    if (sync) {
        const i: usize = if (index == index) @intFromFloat(std.math.clamp(@round(index), 0.0, @as(f32, BEATS.len - 1))) else BEATS_DEFAULT;
        const tempo = if (bpm > 1.0) bpm else 120.0;
        return @max(BEATS[i] * 60.0 / tempo * sample_rate, 1.0);
    }
    const t = if (seconds == seconds) std.math.clamp(seconds, 0.001, 60.0) else 1.0;
    return @max(t * sample_rate, 1.0);
}

pub const Kind = enum(u8) { curve = 0, s_curve = 1, hold = 2 };

/// How a key let go leaves the loop: at once from the value it has into the
/// segment after the loop (no step); after the pass of the loop it is in;
/// or at once from the loop's end point, as most synths do (a step, if the
/// value is elsewhere).
pub const Release = enum(u8) { adaptive = 0, finish = 1, jump = 2 };

pub const Point = extern struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
    /// The bend of the segment that ends here, -1 to 1.
    curve: f32 = 0.0,
    /// The random range of y, 0 to 1: y is drawn in y ± jitter.
    jitter: f32 = 0.0,
    /// The kind of the segment that ends here (Kind).
    kind: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const Shape = extern struct {
    points: [MAX_POINTS]Point = [_]Point{.{}} ** MAX_POINTS,
    /// Points in use; below 2 the shape is DEFAULT.
    count: u8 = 0,
    /// 1: the loop from loop_start to loop_end is on (a zeroed shape has none).
    has_loop: u8 = 0,
    loop_start: u8 = 0,
    loop_end: u8 = 0,
    /// How a key let go leaves the loop (Release).
    release: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },

    pub fn sustain(self: *const Shape) ?u8 {
        return if (self.has_loop == 1 and self.loop_start == self.loop_end) self.loop_end else null;
    }

    pub fn loops(self: *const Shape) bool {
        return self.has_loop == 1 and self.loop_start < self.loop_end;
    }

    pub fn eql(a: *const Shape, b: *const Shape) bool {
        return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
    }
};

/// A triangle from 0 to 1 and back: what a shape the engine never wrote plays.
pub const DEFAULT: Shape = blk: {
    var s = Shape{};
    s.count = 3;
    s.points[0] = .{ .x = 0.0, .y = 0.0 };
    s.points[1] = .{ .x = 0.5, .y = 1.0 };
    s.points[2] = .{ .x = 1.0, .y = 0.0 };
    break :blk s;
};

pub fn resolve(shape: *const Shape) *const Shape {
    return if (shape.count < 2 or shape.count > MAX_POINTS) &DEFAULT else shape;
}

fn finite_or(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

/// A shape as the engine plays it, from one as anyone may send it: values
/// in range, x rising from 0 to 1 (the last point ends the shape), a loop
/// within the points. A loop of no length is a sustain at its end. Not for
/// the audio thread's sake only: what is sent back to the UI is this.
pub fn sanitize(in: Shape) Shape {
    var s = in;
    if (s.count < 2 or s.count > MAX_POINTS) return .{};
    const n: usize = s.count;
    for (s.points[0..n], 0..) |*p, i| {
        p.x = std.math.clamp(finite_or(p.x, 0.0), 0.0, 1.0);
        if (i == 0) p.x = 0.0;
        if (i > 0) p.x = @max(p.x, s.points[i - 1].x);
        p.y = std.math.clamp(finite_or(p.y, 0.0), 0.0, 1.0);
        p.curve = std.math.clamp(finite_or(p.curve, 0.0), -1.0, 1.0);
        p.jitter = std.math.clamp(finite_or(p.jitter, 0.0), 0.0, 1.0);
        if (p.kind > @intFromEnum(Kind.hold)) p.kind = 0;
        p._pad = .{ 0, 0, 0 };
    }
    if (s.release > @intFromEnum(Release.jump)) s.release = 0;
    s._pad = .{ 0, 0, 0 };
    s.points[n - 1].x = 1.0;
    for (s.points[n..]) |*p| p.* = .{};
    if (s.has_loop != 1 or s.loop_start >= n or s.loop_end >= n or s.loop_start > s.loop_end) {
        s.has_loop = 0;
        s.loop_start = 0;
        s.loop_end = 0;
    } else if (s.loop_start < s.loop_end and s.points[s.loop_end].x - s.points[s.loop_start].x <= 0.0) {
        s.loop_start = s.loop_end;
    }
    // A sustain on the first point would never be reached: no loop.
    if (s.has_loop == 1 and s.loop_end == 0) {
        s.has_loop = 0;
        s.loop_start = 0;
    }
    return s;
}

/// The nominal value of a shape at a phase (no random ranges): what the
/// UI draws, and what the tests hold the player to.
pub fn value_at(shape_in: *const Shape, phase: f32) f32 {
    const s = resolve(shape_in);
    const n: usize = s.count;
    const x = std.math.clamp(phase, 0.0, 1.0);
    var i: usize = 1;
    while (i < n - 1 and s.points[i].x <= x) i += 1;
    const a = s.points[i - 1];
    const b = s.points[i];
    const span = b.x - a.x;
    if (span <= 0.0) return b.y;
    const t = std.math.clamp((x - a.x) / span, 0.0, 1.0);
    return a.y + (b.y - a.y) * unit_curve(kind_of(b.kind), b.curve, t);
}

pub fn kind_of(k: u8) Kind {
    return if (k <= @intFromEnum(Kind.hold)) @enumFromInt(k) else .curve;
}

/// A segment from 0 to 1 at t in [0, 1].
pub fn unit_curve(kind: Kind, curve: f32, t: f32) f32 {
    const c = curve * CURVE_C;
    return switch (kind) {
        .curve => mod_envelope.shape(t, c),
        .s_curve => if (t < 0.5) 0.5 * mod_envelope.shape(2.0 * t, c) else 0.5 + 0.5 * mod_envelope.shape(2.0 * t - 1.0, -c),
        .hold => if (t < 1.0) 0.0 else 1.0,
    };
}

fn xorshift(state: *u32) u32 {
    var s = state.*;
    if (s == 0) s = 0x9E3779B9;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    state.* = s;
    return s;
}

pub const Player = struct {
    /// The point the segment in play ends at, 1 to count - 1; 0 before the
    /// first start (the player gives `value`).
    seg: u8 = 0,
    /// Past the last point of a shape played once: it holds `value`.
    done: bool = false,
    /// At the sustain point, until the key is let go.
    holding: bool = false,
    released: bool = false,
    /// Samples into the segment, of the last sample given (below 0 right
    /// after a boundary within a sample: the next falls that far in).
    pos: f32 = 0.0,
    /// Where in the shape the segment in play ends (its x when it was
    /// entered: an edit that moves the point does not move the phase).
    end_x: f32 = 0.0,
    seg_len: f32 = 1.0,
    from: f32 = 0.0,
    to: f32 = 0.0,
    /// The last value given, before the smoothing.
    value: f32 = 0.0,
    smooth: f32 = 0.0,
    /// The length of the whole shape, in samples, the positions are counted in.
    total: f32 = 0.0,
    rng: u32 = 0,

    pub fn active(self: *const Player) bool {
        return self.seg != 0;
    }

    fn draw(self: *Player, p: *const Point) f32 {
        if (p.jitter <= 0.0) return p.y;
        const r = @as(f32, @floatFromInt(xorshift(&self.rng) >> 8)) * (2.0 / 16777216.0) - 1.0;
        return std.math.clamp(p.y + p.jitter * r, 0.0, 1.0);
    }

    fn enter(self: *Player, s: *const Shape, seg: usize, from: f32, total: f32) void {
        self.seg = @intCast(seg);
        self.from = from;
        self.to = self.draw(&s.points[seg]);
        self.seg_len = (s.points[seg].x - s.points[seg - 1].x) * total;
        self.end_x = s.points[seg].x;
        self.holding = false;
    }

    /// Where in the shape it is, 0 to 1.
    pub fn phase(self: *const Player, shape_in: *const Shape) f32 {
        _ = shape_in;
        if (self.seg == 0) return 0.0;
        if (self.done) return 1.0;
        if (self.holding or self.total <= 0.0) return self.end_x;
        return std.math.clamp(self.end_x - (self.seg_len - self.pos) / self.total, 0.0, 1.0);
    }

    /// Start at `at` (0 to 1) of the shape, `total` samples long. With
    /// `from` (a voice that sounds, struck again) the segment begins at that
    /// value and runs what is left of it; otherwise at the shape's value.
    pub fn start(self: *Player, shape_in: *const Shape, at: f32, total_in: f32, seed: u32, from: ?f32) void {
        const s = resolve(shape_in);
        const total = @max(total_in, 1.0);
        const x = std.math.clamp(if (std.math.isFinite(at)) at else 0.0, 0.0, 1.0);
        if (seed != 0) self.rng = seed;
        self.done = false;
        self.holding = false;
        self.released = false;
        self.total = total;
        var i: usize = 1;
        while (i < s.count - 1 and s.points[i].x <= x) i += 1;
        if (from) |v| {
            self.enter(s, i, v, total);
            self.seg_len = @max(s.points[i].x - x, 0.0) * total;
            self.pos = 0.0;
            self.value = v;
        } else {
            self.enter(s, i, self.draw(&s.points[i - 1]), total);
            self.pos = (x - s.points[i - 1].x) * total;
            const t = if (self.seg_len > 0.0) std.math.clamp(self.pos / self.seg_len, 0.0, 1.0) else 1.0;
            const p = &s.points[i];
            self.value = self.from + (self.to - self.from) * unit_curve(kind_of(p.kind), p.curve, t);
            self.smooth = self.value;
        }
    }

    /// Put a shape that runs at `at` (0 to 1), `total` samples long: a
    /// timeline it follows says so. Within the segment it plays the ends
    /// drawn for it stay, and across one point the end they share; drawn
    /// anew each time, a clock that jitters by a sample had a shape with
    /// random points jump many times a second.
    pub fn put(self: *Player, shape_in: *const Shape, at: f32, total_in: f32) void {
        const smooth = self.smooth;
        defer self.smooth = smooth;
        const s = resolve(shape_in);
        const was: usize = self.seg;
        if (was == 0 or was >= s.count or self.done or self.holding) return self.start(shape_in, at, total_in, 0, null);
        const total = @max(total_in, 1.0);
        const x = std.math.clamp(if (std.math.isFinite(at)) at else 0.0, 0.0, 1.0);
        var i: usize = 1;
        while (i < s.count - 1 and s.points[i].x <= x) i += 1;
        if (i == was) {
            self.seg_len = (s.points[i].x - s.points[i - 1].x) * total;
        } else if (i == was + 1) {
            self.enter(s, i, self.to, total);
        } else if (i + 1 == was) {
            const shared = self.from;
            self.enter(s, i, self.draw(&s.points[i - 1]), total);
            self.to = shared;
        } else return self.start(shape_in, at, total_in, 0, null);
        self.total = total;
        self.pos = (x - s.points[i - 1].x) * total;
        const t = if (self.seg_len > 0.0) std.math.clamp(self.pos / self.seg_len, 0.0, 1.0) else 1.0;
        const p = &s.points[i];
        self.value = self.from + (self.to - self.from) * unit_curve(kind_of(p.kind), p.curve, t);
    }

    /// The key is let go: the shape leaves its loop (or the way to it) into
    /// the segment after the loop, from where it is. Without a loop the shape
    /// plays on as it is.
    pub fn release(self: *Player, shape_in: *const Shape) void {
        if (self.seg == 0 or self.released) return;
        self.released = true;
        const s = resolve(shape_in);
        if (s.has_loop != 1 or self.done) return;
        const last: usize = s.count - 1;
        if (self.seg > s.loop_end and !self.holding) return;
        const how: Release = if (s.release <= @intFromEnum(Release.jump)) @enumFromInt(s.release) else .adaptive;
        // After the pass: the loop does not come round again (next), a
        // sustain goes on as below.
        if (how == .finish and !self.holding) return;
        if (s.loop_end >= last) {
            // No release part: a sustain ends where it is, a loop runs out.
            if (self.holding) {
                self.holding = false;
                self.done = true;
            }
            return;
        }
        const from = if (how == .jump) s.points[s.loop_end].y else self.value;
        self.enter(s, s.loop_end + 1, from, self.total);
        self.pos = 0.0;
    }

    /// The shape was edited while it plays: on from the same phase and the
    /// value it has. A value held at the sustain moves to the new one within
    /// APPROACH_S.
    pub fn reshape(self: *Player, shape_in: *const Shape, sample_rate: f32) void {
        if (self.seg == 0) return;
        const s = resolve(shape_in);
        const was_released = self.released;
        if (self.done) {
            self.seg = s.count - 1;
            self.from = self.value;
            self.to = s.points[s.count - 1].y;
            self.seg_len = APPROACH_S * sample_rate;
            self.end_x = 1.0;
            self.pos = 0.0;
            self.done = false;
            self.released = was_released;
            return;
        }
        if (self.holding and !was_released) {
            if (s.sustain()) |k| {
                if (k > 0) {
                    self.seg = k;
                    self.from = self.value;
                    self.to = s.points[k].y;
                    self.seg_len = APPROACH_S * sample_rate;
                    self.end_x = s.points[k].x;
                    self.pos = 0.0;
                    self.holding = false;
                    return;
                }
            }
        }
        self.reseek(s);
    }

    /// On from the phase it is at and the value it has, in a shape that
    /// changed (it keeps its random draws going and whether it was let go).
    fn reseek(self: *Player, s: *const Shape) void {
        const was_released = self.released;
        const at = self.phase(s);
        const rng = self.rng;
        self.start(s, at, self.total, 0, self.value);
        self.rng = rng;
        self.released = was_released;
    }

    fn next(self: *Player, s: *const Shape, free: bool) void {
        const at: usize = self.seg;
        const last: usize = s.count - 1;
        const keyed = !free and !self.released;
        if (s.has_loop == 1 and (keyed or (free and s.loop_start < s.loop_end))) {
            if (s.loop_start == s.loop_end and at == s.loop_end) {
                self.holding = true;
                return;
            }
            if (s.loop_start < s.loop_end and at == s.loop_end) {
                self.enter(s, s.loop_start + 1, self.draw(&s.points[s.loop_start]), self.total);
                return;
            }
        }
        if (at >= last) {
            if (free) {
                self.enter(s, 1, self.draw(&s.points[0]), self.total);
                return;
            }
            self.done = true;
            return;
        }
        self.enter(s, at + 1, self.value, self.total);
    }

    /// The samples after the last one given, into `out`. `total`: the
    /// shape's length in samples now (a tempo or a time that moves stretches
    /// what is left of the segment in play). `free`: an LFO, which wraps at
    /// its end and knows no key. `smooth_a`: the step of the smoothing's
    /// one pole, 1 for none.
    pub fn render(self: *Player, shape_in: *const Shape, total_in: f32, free: bool, smooth_a: f32, out: []f32) void {
        if (out.len == 0) return;
        if (self.seg == 0) {
            @memset(out, self.smooth);
            return;
        }
        const s = resolve(shape_in);
        if (self.seg >= s.count) self.reseek(s);
        const total = @max(total_in, 1.0);
        if (self.total > 0.0 and total != self.total) {
            const f = total / self.total;
            self.pos *= f;
            self.seg_len *= f;
        }
        self.total = total;
        var done: usize = 0;
        // Each pass ends a segment or the block; a shape of segments of no
        // length ends each pass with a segment, so the passes are bounded.
        var passes: usize = 0;
        while (done < out.len) : (passes += 1) {
            if (self.holding or self.done or passes > 4 * MAX_POINTS + out.len) {
                @memset(out[done..], self.value);
                break;
            }
            const p = &s.points[self.seg];
            const rest = out[done..];
            const r = self.fill(kind_of(p.kind), p.curve * CURVE_C, rest);
            done += r.n;
            if (r.n > 0) self.value = rest[r.n - 1];
            if (r.ended) {
                // At its end the segment is at its point; the next starts
                // there, the part of a sample past the end carried into it.
                self.value = self.to;
                if (r.n > 0) rest[r.n - 1] = self.to;
                self.pos -= self.seg_len;
                self.next(s, free);
            }
        }
        if (smooth_a < 1.0) {
            var y = self.smooth;
            for (out) |*o| {
                y += smooth_a * (o.* - y);
                o.* = y;
            }
            self.smooth = y;
        } else {
            self.smooth = out[out.len - 1];
        }
    }

    /// As render without the values: `frames` samples on (a voice whose
    /// MSEG nobody listened to catches up when it is asked for). Whole
    /// passes of a loop are taken at once.
    pub fn skip(self: *Player, shape_in: *const Shape, total_in: f32, free: bool, frames: u64) void {
        if (self.seg == 0 or frames == 0) return;
        const s = resolve(shape_in);
        if (self.seg >= s.count) self.reseek(s);
        const total = @max(total_in, 1.0);
        if (self.total > 0.0 and total != self.total) {
            const f = total / self.total;
            self.pos *= f;
            self.seg_len *= f;
        }
        self.total = total;
        var n: f64 = @floatFromInt(frames);
        var passes: usize = 0;
        while (n > 0.0 and !self.holding and !self.done) : (passes += 1) {
            if (passes > 8 * MAX_POINTS) {
                // In a loop: whole passes of it change nothing but the draws.
                if (s.has_loop == 1 and s.loop_start < s.loop_end and (free or !self.released)) {
                    const period: f64 = @as(f64, s.points[s.loop_end].x - s.points[s.loop_start].x) * total;
                    if (period > 0.0 and n > period) n -= @floor(n / period) * period;
                } else if (free) {
                    if (n > total) n -= @floor(n / total) * total;
                }
                passes = 0;
            }
            const room: f64 = self.seg_len - self.pos;
            if (n < room - 1e-3) {
                self.pos += @floatCast(n);
                const p = &s.points[self.seg];
                const t = if (self.seg_len > 0.0) std.math.clamp(self.pos / self.seg_len, 0.0, 1.0) else 1.0;
                self.value = self.from + (self.to - self.from) * unit_curve(kind_of(p.kind), p.curve, t);
                break;
            }
            n -= @max(room, 0.0);
            self.value = self.to;
            self.pos = 0.0;
            self.next(s, free);
        }
        self.smooth = self.value;
    }

    /// The values of the segment in play, from pos + 1 on, as many as lie in
    /// it and in `out`; advances pos.
    fn fill(self: *Player, kind: Kind, c: f32, out: []f32) struct { n: usize, ended: bool } {
        const len = self.seg_len;
        const room = len - self.pos;
        // No sample falls in what is left: the segment ends, and the next
        // sample falls 1 - room into the next one.
        if (len <= 0.0 or room < 1.0 - 1e-3) return .{ .n = 0, .ended = true };
        // Lengths come from x times the shape's length: 0.4 of 1000 is
        // 399.99997 samples. A sample within 1e-3 of the end is the end.
        if (room < 1.0 + 1e-3) {
            out[0] = self.to;
            self.pos += 1.0;
            return .{ .n = 1, .ended = true };
        }
        var n: usize = 0;
        switch (kind) {
            .curve => n = mod_envelope.fill_segment(self.from, self.to, len, c, self.pos, out),
            .hold => {
                n = @min(out.len, @as(usize, @intFromFloat(@floor(room))));
                @memset(out[0..n], self.from);
            },
            .s_curve => {
                const half = 0.5 * len;
                const mid = 0.5 * (self.from + self.to);
                if (self.pos < half - 1e-3) {
                    n = mod_envelope.fill_segment(self.from, mid, half, c, self.pos, out);
                    if (n < out.len or self.pos + @as(f32, @floatFromInt(n)) >= half - 1e-3) {
                        const p2 = @min(self.pos + @as(f32, @floatFromInt(n)) - half, 0.0);
                        n += mod_envelope.fill_segment(mid, self.to, half, -c, p2, out[n..]);
                    }
                } else {
                    n = mod_envelope.fill_segment(mid, self.to, half, -c, self.pos - half, out);
                }
            },
        }
        self.pos += @floatFromInt(n);
        return .{ .n = n, .ended = self.pos >= len - 1e-3 };
    }
};

/// The step of a one-pole smoothing of `seconds` at `sample_rate`; 1 for none.
pub fn smooth_step(seconds: f32, sample_rate: f32) f32 {
    if (!(seconds > 0.0001)) return 1.0;
    return 1.0 - @exp(-1.0 / (seconds * sample_rate));
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

fn make(points: []const Point) Shape {
    var s = Shape{};
    s.count = @intCast(points.len);
    for (points, 0..) |p, i| s.points[i] = p;
    return sanitize(s);
}

test "mseg: a zeroed shape plays the default triangle; sanitize keeps x rising to 1 and loops within" {
    const zero = std.mem.zeroes(Shape);
    try testing.expectEqual(@as(f32, 1.0), value_at(&zero, 0.5));
    try testing.expectApproxEqAbs(@as(f32, 0.5), value_at(&zero, 0.25), 1e-6);
    var raw = Shape{};
    raw.count = 4;
    raw.points[0] = .{ .x = 0.3, .y = 2.0 };
    raw.points[1] = .{ .x = 0.6, .y = std.math.nan(f32), .kind = 9 };
    raw.points[2] = .{ .x = 0.2, .y = 0.5, .curve = 4.0 };
    raw.points[3] = .{ .x = 0.7, .y = 0.1 };
    raw.has_loop = 1;
    raw.loop_start = 2;
    raw.loop_end = 9;
    const s = sanitize(raw);
    try testing.expectEqual(@as(f32, 0.0), s.points[0].x);
    try testing.expectEqual(@as(f32, 1.0), s.points[0].y);
    try testing.expectEqual(@as(f32, 0.0), s.points[1].y);
    try testing.expectEqual(@as(u8, 0), s.points[1].kind);
    try testing.expectEqual(@as(f32, 0.6), s.points[2].x);
    try testing.expectEqual(@as(f32, 1.0), s.points[2].curve);
    try testing.expectEqual(@as(f32, 1.0), s.points[3].x);
    try testing.expectEqual(@as(u8, 0), s.has_loop);
}

test "mseg: the player gives the shape's closed form, whatever the block size" {
    const s = make(&.{
        .{ .x = 0.0, .y = 0.0 },
        .{ .x = 0.25, .y = 1.0, .curve = 0.6 },
        .{ .x = 0.5, .y = 0.2, .curve = -0.4, .kind = @intFromEnum(Kind.s_curve) },
        .{ .x = 0.75, .y = 0.7, .kind = @intFromEnum(Kind.hold) },
        .{ .x = 1.0, .y = 0.0 },
    });
    const total: f32 = 4000.0;
    var whole: [4000]f32 = undefined;
    var a = Player{};
    a.start(&s, 0.0, total, 1, null);
    a.render(&s, total, false, 1.0, &whole);
    var worst: f32 = 0.0;
    for (whole, 0..) |v, i| {
        const x = @as(f32, @floatFromInt(i + 1)) / total;
        worst = @max(worst, @abs(v - value_at(&s, x)));
    }
    try testing.expect(worst < 2e-4);
    // Blocks of 7, 64 and 1: the same values.
    for ([_]usize{ 7, 64, 1 }) |block| {
        var b = Player{};
        b.start(&s, 0.0, total, 1, null);
        var got: [4000]f32 = undefined;
        var at: usize = 0;
        while (at < got.len) : (at += block) b.render(&s, total, false, 1.0, got[at..@min(at + block, got.len)]);
        for (whole, got) |x, y| try testing.expectApproxEqAbs(x, y, 1e-5);
    }
    // Played once, it holds its last value.
    var after: [16]f32 = undefined;
    a.render(&s, total, false, 1.0, &after);
    for (after) |v| try testing.expectEqual(@as(f32, 0.0), v);
    try testing.expect(a.done);
}

test "mseg: a loop repeats, a free shape wraps, a sustain holds and its release starts without a step" {
    const s = blk: {
        var t = make(&.{
            .{ .x = 0.0, .y = 0.0 },
            .{ .x = 0.2, .y = 1.0 },
            .{ .x = 0.4, .y = 0.6 },
            .{ .x = 0.6, .y = 0.9 },
            .{ .x = 1.0, .y = 0.0, .curve = 0.5 },
        });
        t.has_loop = 1;
        t.loop_start = 1;
        t.loop_end = 3;
        break :blk sanitize(t);
    };
    const total: f32 = 1000.0;
    var p = Player{};
    p.start(&s, 0.0, total, 1, null);
    var buf: [2000]f32 = undefined;
    p.render(&s, total, false, 1.0, &buf);
    // Point 3 (0.9) at 600, then back to point 1 (1.0) and on: at 800 the loop is at 0.6 + 0.4 → point 2 again.
    try testing.expectApproxEqAbs(@as(f32, 0.9), buf[599], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.6), buf[799], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.6), buf[1199], 1e-4);
    // Let go in the middle of a loop segment: the release segment from there, no step.
    const before = p.value;
    p.release(&s);
    var rel: [400]f32 = undefined;
    p.render(&s, total, false, 1.0, &rel);
    try testing.expect(@abs(rel[0] - before) < 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), rel[399], 1e-5);
    try testing.expect(p.done);

    // A sustain at point 2: held there until the key is let go.
    var sus = s;
    sus.loop_start = 2;
    sus.loop_end = 2;
    var q = Player{};
    q.start(&sus, 0.0, total, 1, null);
    var hold: [3000]f32 = undefined;
    q.render(&sus, total, false, 1.0, &hold);
    try testing.expect(q.holding);
    try testing.expectApproxEqAbs(@as(f32, 0.6), hold[2999], 1e-6);
    q.release(&sus);
    q.render(&sus, total, false, 1.0, hold[0..600]);
    try testing.expect(@abs(hold[0] - 0.6) < 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), hold[599], 1e-5);

    // Free: no key, the loop runs on; without a loop the whole shape wraps.
    var f = Player{};
    var plain = s;
    plain.has_loop = 0;
    f.start(&plain, 0.0, total, 1, null);
    var lfo: [2500]f32 = undefined;
    f.render(&plain, total, true, 1.0, &lfo);
    try testing.expectApproxEqAbs(lfo[199], lfo[1199], 1e-4);
    try testing.expectApproxEqAbs(lfo[699], lfo[1699], 1e-4);
}

test "mseg: let go, a loop is left from its value, after its pass, or from its end point" {
    var s = make(&.{
        .{ .x = 0.0, .y = 0.0 },
        .{ .x = 0.25, .y = 1.0 },
        .{ .x = 0.5, .y = 0.2 },
        .{ .x = 1.0, .y = 0.0 },
    });
    s.has_loop = 1;
    s.loop_start = 0;
    s.loop_end = 2;
    const total: f32 = 1000.0;
    var buf: [700]f32 = undefined;
    // 700: in the second pass, on the way up to 1 (at 0.8 of it).
    for ([_]Release{ .adaptive, .finish, .jump }) |how| {
        s.release = @intFromEnum(how);
        var p = Player{};
        p.start(&s, 0.0, total, 1, null);
        p.render(&s, total, false, 1.0, &buf);
        const at = p.value;
        p.release(&s);
        var rel: [800]f32 = undefined;
        p.render(&s, total, false, 1.0, &rel);
        switch (how) {
            .adaptive => {
                try testing.expect(@abs(rel[0] - at) < 0.01);
                try testing.expectApproxEqAbs(@as(f32, 0.0), rel[499], 1e-5);
            },
            // On up to 1, down to 0.2 at 500 of the pass, then the release.
            .finish => {
                try testing.expectApproxEqAbs(@as(f32, 1.0), rel[49], 1e-4);
                try testing.expectApproxEqAbs(@as(f32, 0.2), rel[299], 1e-4);
                try testing.expectApproxEqAbs(@as(f32, 0.0), rel[799], 1e-5);
            },
            .jump => {
                try testing.expect(@abs(rel[0] - 0.2) < 0.01);
                try testing.expectApproxEqAbs(@as(f32, 0.0), rel[499], 1e-5);
            },
        }
    }
}

test "mseg: struck again from the value it has, a voice starts without a step" {
    const s = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.1, .y = 1.0, .curve = 0.5 }, .{ .x = 1.0, .y = 0.0, .curve = 0.3 } });
    const total: f32 = 2000.0;
    var p = Player{};
    p.start(&s, 0.0, total, 1, null);
    var buf: [700]f32 = undefined;
    p.render(&s, total, false, 1.0, &buf);
    const was = p.value;
    p.start(&s, 0.0, total, 0, p.value);
    var again: [200]f32 = undefined;
    p.render(&s, total, false, 1.0, &again);
    try testing.expect(@abs(again[0] - was) < 0.02);
    try testing.expectApproxEqAbs(@as(f32, 1.0), again[199], 1e-4);
    // From 0 the steps from sample to sample stay those of the curve.
    var worst: f32 = 0.0;
    for (again[1..], again[0 .. again.len - 1]) |b, a| worst = @max(worst, @abs(b - a));
    try testing.expect(worst < 0.03);
}

test "mseg: a start at a phase gives what playing from 0 gives there (the host's position)" {
    const s = make(&.{ .{ .x = 0.0, .y = 0.2 }, .{ .x = 0.3, .y = 0.9, .curve = -0.7 }, .{ .x = 0.8, .y = 0.1, .kind = 1, .curve = 0.5 }, .{ .x = 1.0, .y = 0.2 } });
    const total: f32 = 3000.0;
    var a = Player{};
    a.start(&s, 0.0, total, 1, null);
    var whole: [3000]f32 = undefined;
    a.render(&s, total, true, 1.0, &whole);
    for ([_]usize{ 450, 1234, 2600 }) |at| {
        var b = Player{};
        b.start(&s, @as(f32, @floatFromInt(at)) / total, total, 1, null);
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(at)) / total, b.phase(&s), 1e-6);
        var rest: [200]f32 = undefined;
        b.render(&s, total, true, 1.0, &rest);
        for (rest, whole[at .. at + 200]) |x, y| try testing.expectApproxEqAbs(y, x, 2e-4);
    }
}

test "mseg: a tempo that changes stretches what is left, without a step" {
    const s = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 1.0, .y = 1.0 } });
    var p = Player{};
    p.start(&s, 0.0, 1000.0, 1, null);
    var buf: [500]f32 = undefined;
    p.render(&s, 1000.0, false, 1.0, &buf);
    try testing.expectApproxEqAbs(@as(f32, 0.5), buf[499], 1e-5);
    p.render(&s, 2000.0, false, 1.0, &buf);
    try testing.expectApproxEqAbs(@as(f32, 0.5 + 1.0 / 2000.0), buf[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.75), buf[499], 1e-5);
}

test "mseg: random ranges draw within the range, anew on each pass, the same for the same seed" {
    const s = blk: {
        var t = make(&.{ .{ .x = 0.0, .y = 0.5 }, .{ .x = 0.5, .y = 0.5, .jitter = 0.3, .kind = 2 }, .{ .x = 1.0, .y = 0.5, .kind = 2 } });
        t.has_loop = 1;
        t.loop_start = 0;
        t.loop_end = 2;
        break :blk sanitize(t);
    };
    var p = Player{};
    p.start(&s, 0.0, 100.0, 7, null);
    var buf: [1000]f32 = undefined;
    p.render(&s, 100.0, false, 1.0, &buf);
    var lo: f32 = 1.0;
    var hi: f32 = 0.0;
    var distinct: usize = 0;
    // The hold towards point 1 ends at 50 of each pass of 100: its value
    // holds from there to 100.
    var i: usize = 50;
    while (i < 1000) : (i += 100) {
        lo = @min(lo, buf[i + 25]);
        hi = @max(hi, buf[i + 25]);
        if (i >= 150 and buf[i + 25] != buf[i - 75]) distinct += 1;
    }
    try testing.expect(lo >= 0.2 - 1e-6 and hi <= 0.8 + 1e-6);
    try testing.expect(distinct >= 7);
    var q = Player{};
    q.start(&s, 0.0, 100.0, 7, null);
    var again: [1000]f32 = undefined;
    q.render(&s, 100.0, false, 1.0, &again);
    try testing.expectEqualSlices(f32, &buf, &again);
}

test "mseg: an edit while it plays goes on from the value it has; a moved sustain is approached" {
    const s = blk: {
        var t = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.5, .y = 0.8 }, .{ .x = 1.0, .y = 0.0 } });
        t.has_loop = 1;
        t.loop_start = 1;
        t.loop_end = 1;
        break :blk sanitize(t);
    };
    var p = Player{};
    p.start(&s, 0.0, 1000.0, 1, null);
    var buf: [800]f32 = undefined;
    p.render(&s, 1000.0, false, 1.0, &buf);
    try testing.expect(p.holding);
    var moved = s;
    moved.points[1].y = 0.4;
    p.reshape(&moved, 48000.0);
    var after: [480]f32 = undefined;
    p.render(&moved, 1000.0, false, 1.0, &after);
    try testing.expect(@abs(after[0] - 0.8) < 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.4), after[479], 1e-5);
    try testing.expect(p.holding);
}

test "mseg: skipping gives where rendering would be, through loops too" {
    const s = blk: {
        var t = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.3, .y = 1.0, .curve = 0.4 }, .{ .x = 0.5, .y = 0.3, .kind = 1 }, .{ .x = 1.0, .y = 0.0 } });
        t.has_loop = 1;
        t.loop_start = 1;
        t.loop_end = 2;
        break :blk sanitize(t);
    };
    for ([_]u64{ 50, 299, 777, 12345, 400_000 }) |frames| {
        var a = Player{};
        a.start(&s, 0.0, 1000.0, 1, null);
        var scratch: [1000]f32 = undefined;
        var left = frames;
        while (left > 0) {
            const m: usize = @intCast(@min(left, scratch.len));
            a.render(&s, 1000.0, false, 1.0, scratch[0..m]);
            left -= m;
        }
        var b = Player{};
        b.start(&s, 0.0, 1000.0, 1, null);
        b.skip(&s, 1000.0, false, frames);
        try testing.expectApproxEqAbs(a.value, b.value, 1e-3);
        var x: [64]f32 = undefined;
        var y: [64]f32 = undefined;
        a.render(&s, 1000.0, false, 1.0, &x);
        b.render(&s, 1000.0, false, 1.0, &y);
        for (x, y) |p, q| try testing.expectApproxEqAbs(p, q, 2e-3);
    }
}

test "mseg: a boundary within a sample keeps its part of the sample: a loop of 21 samples repeats every 21 (review R1)" {
    // A triangle of 10.5 + 10.5 samples, looped whole.
    const s = blk: {
        var t = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.5, .y = 1.0 }, .{ .x = 1.0, .y = 0.0 } });
        t.has_loop = 1;
        t.loop_start = 0;
        t.loop_end = 2;
        break :blk sanitize(t);
    };
    var a = Player{};
    a.start(&s, 0.0, 21.0, 1, null);
    var buf: [2100]f32 = undefined;
    a.render(&s, 21.0, false, 1.0, &buf);
    for (0..2079) |i| try testing.expectApproxEqAbs(buf[i], buf[i + 21], 1e-4);
    var b = Player{};
    b.start(&s, 0.0, 21.0, 1, null);
    b.skip(&s, 21.0, false, 2100);
    try testing.expectApproxEqAbs(a.phase(&s), b.phase(&s), 1e-4);
    try testing.expectApproxEqAbs(a.value, b.value, 1e-4);
}

test "mseg: a loop shorter than a sample is skipped at once (review R3)" {
    var t = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.5, .y = 1.0 }, .{ .x = 0.5001, .y = 0.5 }, .{ .x = 1.0, .y = 0.0 } });
    t.has_loop = 1;
    t.loop_start = 1;
    t.loop_end = 2;
    const s = sanitize(t);
    var p = Player{};
    p.start(&s, 0.0, 48.0, 1, null);
    var timer = try std.time.Timer.start();
    p.skip(&s, 48.0, false, 48000 * 60);
    try testing.expect(timer.read() < 50 * std.time.ns_per_ms);
    var out: [64]f32 = undefined;
    p.render(&s, 48.0, false, 1.0, &out);
}

test "mseg: an edit that moves the point ahead does not move the phase (review R4); a sustain on the first point is no loop (R12)" {
    const s = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.5, .y = 1.0 }, .{ .x = 1.0, .y = 0.0 } });
    var p = Player{};
    p.start(&s, 0.0, 1000.0, 1, null);
    var buf: [250]f32 = undefined;
    p.render(&s, 1000.0, false, 1.0, &buf);
    var moved = s;
    moved.points[1].x = 0.9;
    try testing.expectApproxEqAbs(@as(f32, 0.25), p.phase(&moved), 1e-4);
    p.reshape(&moved, 48000.0);
    try testing.expectApproxEqAbs(@as(f32, 0.25), p.phase(&moved), 1e-4);
    var t = s;
    t.has_loop = 1;
    t.loop_start = 0;
    t.loop_end = 0;
    try testing.expectEqual(@as(u8, 0), sanitize(t).has_loop);
}

test "mseg: the length of a shape in seconds or in the tempo" {
    try testing.expectEqual(@as(f32, 48000.0), length_samples(false, 1.0, 0.0, 120.0, 48000.0));
    // One bar at 120 bpm: 2 s.
    try testing.expectEqual(@as(f32, 96000.0), length_samples(true, 1.0, @floatFromInt(BEATS_DEFAULT), 120.0, 48000.0));
    try testing.expectEqual(@as(f32, 3000.0), length_samples(true, 1.0, 0.0, 120.0, 48000.0));
    try testing.expectApproxEqAbs(@as(f32, 48.0), length_samples(false, 0.0, 0.0, 120.0, 48000.0), 1e-3);
}

test "mseg: the smoothing takes the step of a hold" {
    const s = make(&.{ .{ .x = 0.0, .y = 0.0 }, .{ .x = 0.5, .y = 1.0, .kind = 2 }, .{ .x = 1.0, .y = 1.0, .kind = 2 } });
    var p = Player{};
    p.start(&s, 0.0, 1000.0, 1, null);
    var buf: [1000]f32 = undefined;
    p.render(&s, 1000.0, false, smooth_step(0.001, 48000.0), &buf);
    try testing.expectEqual(@as(f32, 0.0), buf[400]);
    var worst: f32 = 0.0;
    for (buf[1..], buf[0 .. buf.len - 1]) |b, a| worst = @max(worst, @abs(b - a));
    try testing.expect(worst < 0.03);
    try testing.expect(buf[999] > 0.99);
}
