const std = @import("std");
const mseg = @import("../dsp/mseg.zig");
const mod_shapes = @import("../engine/mod_shapes.zig");
const sequencer = @import("../dsp/sequencer.zig");
const seq_patterns = @import("../engine/seq_patterns.zig");

// ── The shapes of the MSEGs on the WebSocket (#540) ──────────────────
// UI → engine: {"cmd":"mseg_set","layer":L,"idx":K,"points":[[x,y,curve,
// jitter,kind],…],"loop":[a,b] or null,"release":0|1|2} and
// {"cmd":"mseg_get","layer":L,"idx":K}; both are answered with the shape as
// it plays: {"type":"mseg_state","layer":L,"idx":K,"points":…,"loop":…,
// "release":…}. Every UI is sent a shape that changed (by a client or by a
// state the host loads), and, 20 times a second while one moves, where the
// MSEGs stand: {"type":"mod_positions","layer":L,"mseg":[p0,p1,p2,p3]}
// (the phase 0 to 1 of the note struck last, or of the layer's own; -1:
// none plays), "seq_pattern":p,"seq_step":s (-1 -1: the sequencer stands).
//
// The step sequencer the same way: {"cmd":"seq_set","layer":L,"pattern":P,
// "length":16,"next":-1,"steps":[[trig,note,velocity,length,chance,cond,a,
// b,micro,ratchet,ratchet_velocity,slide],…],"locks":[[step,parameter,
// value],…]} and {"cmd":"seq_get","layer":L,"pattern":P}, answered and sent
// on as {"type":"seq_state",…} (chance 0 to 100, next -1 for none).

pub const PHASE_NONE: f32 = -1.0;

const SetMsg = struct {
    layer: u32 = 0,
    idx: u32 = 0,
    points: []const [5]f64 = &.{},
    loop: ?[2]u32 = null,
    release: u32 = 0,
};

pub const ParseError = error{ InvalidJson, TooManyPoints };

/// The shape of an mseg_set message, with its layer and MSEG.
pub fn parse_set(data: []const u8, layer: *usize, idx: *usize) ParseError!mseg.Shape {
    var fba_buf: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(SetMsg, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    const m = parsed.value;
    if (m.points.len > mseg.MAX_POINTS) return error.TooManyPoints;
    layer.* = m.layer;
    idx.* = m.idx;
    var s = mseg.Shape{};
    s.count = @intCast(m.points.len);
    for (m.points, 0..) |p, i| {
        s.points[i] = .{
            .x = @floatCast(p[0]),
            .y = @floatCast(p[1]),
            .curve = @floatCast(p[2]),
            .jitter = @floatCast(p[3]),
            .kind = if (p[4] >= 0.0 and p[4] <= 255.0) @intFromFloat(p[4]) else 0,
        };
    }
    if (m.loop) |lp| {
        if (lp[0] <= 255 and lp[1] <= 255) {
            s.has_loop = 1;
            s.loop_start = @intCast(lp[0]);
            s.loop_end = @intCast(lp[1]);
        }
    }
    s.release = if (m.release <= 255) @intCast(m.release) else 0;
    return s;
}

/// The layer and MSEG an mseg_get names.
pub fn parse_get(data: []const u8, layer: *usize, idx: *usize) ParseError!void {
    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(struct { layer: u32 = 0, idx: u32 = 0 }, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    layer.* = parsed.value.layer;
    idx.* = parsed.value.idx;
}

/// {"type":"mseg_state",…} for a shape as it plays (a zeroed one: the default triangle).
pub fn format_state(buf: []u8, layer: usize, idx: usize, shape_in: *const mseg.Shape) usize {
    const s = mseg.resolve(shape_in);
    var fbs = std.io.fixedBufferStream(buf);
    const w = fbs.writer();
    std.fmt.format(w, "{{\"type\":\"mseg_state\",\"layer\":{d},\"idx\":{d},\"points\":[", .{ layer, idx }) catch return 0;
    for (s.points[0..s.count], 0..) |p, i| {
        if (i > 0) w.writeByte(',') catch return 0;
        std.fmt.format(w, "[{d:.6},{d:.6},{d:.6},{d:.6},{d}]", .{ p.x, p.y, p.curve, p.jitter, p.kind }) catch return 0;
    }
    w.writeAll("],\"loop\":") catch return 0;
    if (s.has_loop == 1) {
        std.fmt.format(w, "[{d},{d}]", .{ s.loop_start, s.loop_end }) catch return 0;
    } else {
        w.writeAll("null") catch return 0;
    }
    std.fmt.format(w, ",\"release\":{d}}}", .{s.release}) catch return 0;
    return fbs.getWritten().len;
}

const SeqMsg = struct {
    layer: u32 = 0,
    pattern: u32 = 0,
    length: u32 = sequencer.DEFAULT_LENGTH,
    next: i32 = -1,
    steps: []const [12]f64 = &.{},
    locks: []const [3]f64 = &.{},
};

fn byte(x: f64) u8 {
    return if (x == x) @intFromFloat(std.math.clamp(@round(x), 0.0, 255.0)) else 0;
}

fn signed(x: f64) i8 {
    return if (x == x) @intFromFloat(std.math.clamp(@round(x), -128.0, 127.0)) else 0;
}

/// The pattern of a seq_set message, with its layer and number.
pub fn parse_seq_set(data: []const u8, layer: *usize, idx: *usize) ParseError!sequencer.Pattern {
    var fba_buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(SeqMsg, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    const m = parsed.value;
    if (m.steps.len > sequencer.MAX_STEPS or m.locks.len > sequencer.MAX_LOCKS) return error.TooManyPoints;
    layer.* = m.layer;
    idx.* = m.pattern;
    var p = sequencer.Pattern{};
    p.length = @intCast(std.math.clamp(m.length, 1, sequencer.MAX_STEPS));
    p.next = if (m.next >= 0 and m.next < sequencer.PATTERNS) @intCast(m.next + 1) else 0;
    for (m.steps, 0..) |st, i| {
        p.steps[i] = .{
            .trig = byte(st[0]),
            .note = signed(st[1]),
            .velocity = byte(st[2]),
            .length = @floatCast(st[3]),
            .prob = sequencer.prob_stored(byte(st[4])),
            .cond = byte(st[5]),
            .cond_a = byte(st[6]),
            .cond_b = byte(st[7]),
            .micro = signed(st[8]),
            .ratchet = byte(st[9]),
            .ratchet_vel = signed(st[10]),
            .slide = byte(st[11]),
        };
    }
    for (m.locks, 0..) |lk, i| {
        p.locks[i] = .{ .step = byte(lk[0]), .param = if (lk[1] >= 0.0 and lk[1] < 65535.0) @intFromFloat(lk[1]) else 0xFFFF, .value = @floatCast(lk[2]) };
    }
    p.lock_count = @intCast(m.locks.len);
    return p;
}

/// The layer and pattern a seq_get names.
pub fn parse_seq_get(data: []const u8, layer: *usize, idx: *usize) ParseError!void {
    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(struct { layer: u32 = 0, pattern: u32 = 0 }, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch return error.InvalidJson;
    layer.* = parsed.value.layer;
    idx.* = parsed.value.pattern;
}

/// The most a seq_state takes: 64 steps, 256 locks.
pub const SEQ_STATE_MAX: usize = 16 * 1024;

/// {"type":"seq_state",…} for a pattern as it plays.
pub fn format_seq_state(buf: []u8, layer: usize, idx: usize, p: *const sequencer.Pattern) usize {
    var fbs = std.io.fixedBufferStream(buf);
    const w = fbs.writer();
    const next: i32 = if (p.next == 0) -1 else @as(i32, p.next) - 1;
    std.fmt.format(w, "{{\"type\":\"seq_state\",\"layer\":{d},\"pattern\":{d},\"length\":{d},\"next\":{d},\"steps\":[", .{ layer, idx, p.steps_in_use(), next }) catch return 0;
    for (p.steps[0..p.steps_in_use()], 0..) |st, i| {
        if (i > 0) w.writeByte(',') catch return 0;
        std.fmt.format(w, "[{d},{d},{d},{d:.4},{d},{d},{d},{d},{d},{d},{d},{d}]", .{ st.trig, st.note, st.vel(), st.steps_long(), st.chance(), st.cond, st.cond_a_of(), st.cond_b_of(), st.micro, st.ratchets(), st.ratchet_vel, st.slide }) catch return 0;
    }
    w.writeAll("],\"locks\":[") catch return 0;
    for (p.locks[0..@min(p.lock_count, sequencer.MAX_LOCKS)], 0..) |lk, i| {
        if (i > 0) w.writeByte(',') catch return 0;
        std.fmt.format(w, "[{d},{d},{d:.6}]", .{ lk.step, lk.param, lk.value }) catch return 0;
    }
    w.writeAll("]}") catch return 0;
    return fbs.getWritten().len;
}

/// What the WebSocket's metering thread sent last: shapes go out when they
/// changed since, positions when they moved. Counted, not compared: a window
/// that changed a shape shows its own; set back before the next tick, the
/// shape is the one sent last, and that window would go on showing (and at
/// the next touch write) what is no more.
pub const Pusher = struct {
    shapes_told: [mod_shapes.LAYERS][mod_shapes.COUNT]u32 = std.mem.zeroes([mod_shapes.LAYERS][mod_shapes.COUNT]u32),
    version: u32 = 0,
    phases: [mod_shapes.LAYERS][mod_shapes.COUNT]u32 = [_][mod_shapes.COUNT]u32{[_]u32{@bitCast(PHASE_NONE)} ** mod_shapes.COUNT} ** mod_shapes.LAYERS,
    steps: [mod_shapes.LAYERS]u32 = [_]u32{std.math.maxInt(u32)} ** mod_shapes.LAYERS,
    pattern_version: u32 = 0,
    patterns_told: [seq_patterns.LAYERS][seq_patterns.PATTERNS]u32 = std.mem.zeroes([seq_patterns.LAYERS][seq_patterns.PATTERNS]u32),

    /// The patterns that changed since the last tick, to every UI.
    pub fn tick_patterns(self: *Pusher, store: *seq_patterns.PatternStore, ctx: anytype, comptime send: fn (@TypeOf(ctx), []const u8) void) void {
        const version = store.version.load(.acquire);
        if (version == self.pattern_version) return;
        self.pattern_version = version;
        var buf: [SEQ_STATE_MAX]u8 = undefined;
        for (0..seq_patterns.LAYERS) |l| for (0..seq_patterns.PATTERNS) |k| {
            const now = store.told_since(l, k, &self.patterns_told[l][k]) orelse continue;
            const len = format_seq_state(&buf, l, k, &now);
            if (len > 0) send(ctx, buf[0..len]);
        };
    }

    /// One tick: `send` gets each message to go to every UI.
    pub fn tick(
        self: *Pusher,
        store: *mod_shapes.ShapeStore,
        shown: *const [mod_shapes.LAYERS][mod_shapes.COUNT]std.atomic.Value(u32),
        seq_shown: ?*const [mod_shapes.LAYERS]std.atomic.Value(u32),
        ctx: anytype,
        comptime send: fn (@TypeOf(ctx), []const u8) void,
    ) void {
        var buf: [4096]u8 = undefined;
        const version = store.version.load(.acquire);
        if (version != self.version) {
            self.version = version;
            for (0..mod_shapes.LAYERS) |l| for (0..mod_shapes.COUNT) |k| {
                const now = store.told_since(l, k, &self.shapes_told[l][k]) orelse continue;
                const len = format_state(&buf, l, k, &now);
                if (len > 0) send(ctx, buf[0..len]);
            };
        }
        for (0..mod_shapes.LAYERS) |l| {
            var moved = false;
            var now: [mod_shapes.COUNT]u32 = undefined;
            for (0..mod_shapes.COUNT) |k| {
                now[k] = shown[l][k].load(.acquire);
                if (now[k] != self.phases[l][k]) moved = true;
            }
            const step: u32 = if (seq_shown) |q| q[l].load(.acquire) else std.math.maxInt(u32);
            if (step != self.steps[l]) moved = true;
            if (!moved) continue;
            self.phases[l] = now;
            self.steps[l] = step;
            const f = [4]f32{ @bitCast(now[0]), @bitCast(now[1]), @bitCast(now[2]), @bitCast(now[3]) };
            const idle = step == std.math.maxInt(u32);
            const sp: i64 = if (idle) -1 else step / 256;
            const ss: i64 = if (idle) -1 else step % 256;
            const json = std.fmt.bufPrint(&buf, "{{\"type\":\"mod_positions\",\"layer\":{d},\"mseg\":[{d:.4},{d:.4},{d:.4},{d:.4}],\"seq_pattern\":{d},\"seq_step\":{d}}}", .{ l, f[0], f[1], f[2], f[3], sp, ss }) catch continue;
            send(ctx, json);
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "ws shapes: mseg_set parses to the shape; its state formats back to the same" {
    const msg =
        \\{"cmd":"mseg_set","layer":2,"idx":3,"points":[[0,0.25,0,0.1,0],[0.5,1,-0.5,0,1],[1,0,0.3,0,2]],"loop":[1,1],"release":2}
    ;
    var layer: usize = 0;
    var idx: usize = 0;
    const s = try parse_set(msg, &layer, &idx);
    try testing.expectEqual(@as(usize, 2), layer);
    try testing.expectEqual(@as(usize, 3), idx);
    try testing.expectEqual(@as(u8, 3), s.count);
    try testing.expectEqual(@as(f32, -0.5), s.points[1].curve);
    try testing.expectEqual(@as(u8, 2), s.points[2].kind);
    try testing.expectEqual(@as(u8, 1), s.has_loop);
    try testing.expectEqual(@as(u8, 2), s.release);
    var buf: [4096]u8 = undefined;
    const clean = mseg.sanitize(s);
    const out = buf[0..format_state(&buf, layer, idx, &clean)];
    try testing.expect(std.mem.startsWith(u8, out, "{\"type\":\"mseg_state\",\"layer\":2,\"idx\":3,\"points\":[[0.000000,0.250000,"));
    try testing.expect(std.mem.endsWith(u8, out, "\"loop\":[1,1],\"release\":2}"));
    var l2: usize = 0;
    var k2: usize = 0;
    const again = try parse_set(out, &l2, &k2);
    try testing.expect(mseg.Shape.eql(&mseg.sanitize(again), &clean));
}

test "ws shapes: 64 points fit a message and its answer; 65 are refused" {
    var msg: [8192]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&msg);
    const w = fbs.writer();
    try w.writeAll("{\"cmd\":\"mseg_set\",\"points\":[");
    for (0..65) |i| {
        if (i > 0) try w.writeByte(',');
        try std.fmt.format(w, "[{d:.6},0.5,0.25,0.125,1]", .{@as(f64, @floatFromInt(i)) / 64.0});
    }
    try w.writeAll("]}");
    var layer: usize = 0;
    var idx: usize = 0;
    try testing.expectError(error.TooManyPoints, parse_set(fbs.getWritten(), &layer, &idx));
    var s = mseg.Shape{};
    s.count = 64;
    for (0..64) |i| s.points[i] = .{ .x = @as(f32, @floatFromInt(i)) / 63.0, .y = 0.123456, .curve = -0.987654, .jitter = 0.5, .kind = 1 };
    var buf: [4096]u8 = undefined;
    try testing.expect(format_state(&buf, 3, 3, &s) > 0);
}

test "ws shapes: the pusher sends a changed shape once, and positions that moved" {
    var store: mod_shapes.ShapeStore = std.mem.zeroes(mod_shapes.ShapeStore);
    store.init();
    var shown: [mod_shapes.LAYERS][mod_shapes.COUNT]std.atomic.Value(u32) = undefined;
    for (&shown) |*row| for (row) |*a| {
        a.* = std.atomic.Value(u32).init(@bitCast(PHASE_NONE));
    };
    const Sink = struct {
        shapes: usize = 0,
        positions: usize = 0,
        fn send(self: *@This(), msg: []const u8) void {
            if (std.mem.indexOf(u8, msg, "mseg_state") != null) self.shapes += 1;
            if (std.mem.indexOf(u8, msg, "mod_positions") != null) self.positions += 1;
        }
    };
    var sink = Sink{};
    var pusher = Pusher{};
    pusher.tick(&store, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 0), sink.shapes + sink.positions);
    _ = store.set(1, 0, mseg.DEFAULT);
    var other = mseg.DEFAULT;
    other.points[1].y = 0.5;
    _ = store.set(2, 1, other);
    shown[3][2].store(@bitCast(@as(f32, 0.25)), .release);
    pusher.tick(&store, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.shapes);
    try testing.expectEqual(@as(usize, 1), sink.positions);
    pusher.tick(&store, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.shapes);
    try testing.expectEqual(@as(usize, 1), sink.positions);
}

test "ws shapes: a shape or a pattern changed and set back between two ticks is sent, one set to what it is is not" {
    const Sink = struct {
        shapes: usize = 0,
        patterns: usize = 0,
        fn send(self: *@This(), msg: []const u8) void {
            if (std.mem.indexOf(u8, msg, "mseg_state") != null) self.shapes += 1;
            if (std.mem.indexOf(u8, msg, "seq_state") != null) self.patterns += 1;
        }
    };
    var sink = Sink{};
    var pusher = Pusher{};

    const shapes = try testing.allocator.create(mod_shapes.ShapeStore);
    defer testing.allocator.destroy(shapes);
    shapes.* = std.mem.zeroes(mod_shapes.ShapeStore);
    shapes.init();
    var shown: [mod_shapes.LAYERS][mod_shapes.COUNT]std.atomic.Value(u32) = undefined;
    for (&shown) |*row| for (row) |*a| {
        a.* = std.atomic.Value(u32).init(@bitCast(PHASE_NONE));
    };
    var edited = mseg.DEFAULT;
    edited.points[1].y = 0.5;
    _ = shapes.set(0, 0, mseg.DEFAULT);
    pusher.tick(shapes, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 1), sink.shapes);
    _ = shapes.set(0, 0, edited); // one window's, which shows it from here on
    _ = shapes.set(0, 0, mseg.DEFAULT); // another's, or an undo
    pusher.tick(shapes, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.shapes);
    _ = shapes.set(0, 0, mseg.DEFAULT);
    pusher.tick(shapes, &shown, null, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.shapes);

    const patterns = try testing.allocator.create(seq_patterns.PatternStore);
    defer testing.allocator.destroy(patterns);
    patterns.* = std.mem.zeroes(seq_patterns.PatternStore);
    patterns.init();
    const first = patterns.set(1, 3, .{ .length = 5 }).?;
    pusher.tick_patterns(patterns, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 1), sink.patterns);
    _ = patterns.set(1, 3, .{ .length = 9 });
    _ = patterns.set(1, 3, first);
    pusher.tick_patterns(patterns, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.patterns);
    _ = patterns.set(1, 3, first);
    pusher.tick_patterns(patterns, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.patterns);
}

test "ws shapes: seq_set parses to the pattern; its state formats back to the same" {
    const msg =
        \\{"cmd":"seq_set","layer":1,"pattern":6,"length":3,"next":2,"steps":[[1,-5,90,1.5,60,1,2,4,-20,3,-30,1],[2,0,100,0.5,100,0,1,2,0,1,0,0],[0,0,100,0.5,100,0,1,2,0,1,0,0]],"locks":[[1,12,800.5],[0,3,0.25]]}
    ;
    var layer: usize = 0;
    var idx: usize = 0;
    const raw = try parse_seq_set(msg, &layer, &idx);
    try testing.expectEqual(@as(usize, 1), layer);
    try testing.expectEqual(@as(usize, 6), idx);
    const p = sequencer.sanitize(raw, 1000);
    try testing.expectEqual(@as(u8, 3), p.length);
    try testing.expectEqual(@as(u8, 3), p.next);
    try testing.expectEqual(@as(i8, -5), p.steps[0].note);
    try testing.expectEqual(@as(u8, 60), p.steps[0].chance());
    try testing.expectEqual(@as(u8, 100), p.steps[1].chance());
    try testing.expectEqual(@as(u16, 2), p.lock_count);
    try testing.expectEqual(@as(u8, 0), p.locks[0].step);
    var buf: [SEQ_STATE_MAX]u8 = undefined;
    const out = buf[0..format_seq_state(&buf, layer, idx, &p)];
    try testing.expect(std.mem.startsWith(u8, out, "{\"type\":\"seq_state\",\"layer\":1,\"pattern\":6,\"length\":3,\"next\":2,\"steps\":[[1,-5,90,1.5000,60,1,2,4,-20,3,-30,1]"));
    var l2: usize = 0;
    var k2: usize = 0;
    const again = sequencer.sanitize(try parse_seq_set(out, &l2, &k2), 1000);
    try testing.expect(std.mem.eql(u8, std.mem.asBytes(&again), std.mem.asBytes(&p)));
}

test "ws shapes: a full pattern (64 steps, 256 locks) fits its message" {
    var p = sequencer.Pattern{};
    p.length = 64;
    for (&p.steps) |*st| st.* = .{ .trig = 1, .note = -48, .velocity = 127, .prob = 101, .cond = 8, .cond_a = 8, .cond_b = 8, .ratchet = 8, .micro = -64, .ratchet_vel = -127, .slide = 1, .length = 15.75 };
    for (&p.locks, 0..) |*lk, i| lk.* = .{ .step = @intCast(i / 4), .param = @intCast(900 + i % 4), .value = -12345.678 };
    p.lock_count = 256;
    var buf: [SEQ_STATE_MAX]u8 = undefined;
    try testing.expect(format_seq_state(&buf, 3, 7, &p) > 0);
}
