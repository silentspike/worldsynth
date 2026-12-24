const std = @import("std");
const mseg = @import("../dsp/mseg.zig");
const param = @import("param.zig");
const mailbox = @import("mailbox.zig");
const Mailbox = mailbox.Mailbox;

// ── The shapes of the MSEGs: from the UI and the host to the audio thread (#540) ──
// A shape is 64 points, more than the parameters of a layer have room for:
// it has a way of its own. A writer (a client of the WebSocket, the host's
// main thread loading a state) sets a shape under the store's mutex; the
// store keeps it, as it was made to play (sanitized), and publishes it
// through a mailbox of its own (a triple buffer, mailbox.zig). The audio thread takes a new one at
// the start of a block, without a lock; the players go on with it from
// where they are (mseg.Player.reshape).
//
// The store's memory may come zeroed: a zeroed shape is the default
// triangle (mseg.resolve), and only the indices of the buffers are set (init).

pub const LAYERS = param.LAYER_COUNT;
pub const COUNT = mseg.COUNT;

pub const ShapeStore = struct {
    mutex: std.Thread.Mutex = .{},
    /// The shapes as they are set: what the UI is sent, what a state saves.
    shapes: [LAYERS][COUNT]mseg.Shape = std.mem.zeroes([LAYERS][COUNT]mseg.Shape),
    boxes: [LAYERS][COUNT]Mailbox(mseg.Shape) = undefined,
    /// Counts every set: a reader of the UI side sees whether anything changed.
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// How often each shape became another one (`told_since`).
    changes: [LAYERS][COUNT]u32 = std.mem.zeroes([LAYERS][COUNT]u32),

    /// Which boxes hold something new (bit layer * COUNT + index).
    due: mailbox.Due = std.mem.zeroes(mailbox.Due),

    comptime {
        std.debug.assert(LAYERS * COUNT <= 32);
    }

    pub fn init(self: *ShapeStore) void {
        self.mutex = .{};
        self.due = std.mem.zeroes(mailbox.Due);
        self.version = std.atomic.Value(u32).init(0);
        self.changes = std.mem.zeroes([LAYERS][COUNT]u32);
        // The boxes are ready zeroed (mailbox.zig): nothing of them is written.
    }

    /// Set a shape; returns it as it plays. Not for the audio thread.
    pub fn set(self: *ShapeStore, layer: usize, idx: usize, shape: mseg.Shape) ?mseg.Shape {
        if (layer >= LAYERS or idx >= COUNT) return null;
        const clean = mseg.sanitize(shape);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!mseg.Shape.eql(&self.shapes[layer][idx], &clean)) self.changes[layer][idx] +%= 1;
        self.shapes[layer][idx] = clean;
        self.boxes[layer][idx].write(clean);
        self.due.mark(layer * COUNT + idx);
        _ = self.version.fetchAdd(1, .release);
        return clean;
    }

    /// A shape as it is set (a zeroed one: the default). Not for the audio thread.
    pub fn get(self: *ShapeStore, layer: usize, idx: usize) ?mseg.Shape {
        if (layer >= LAYERS or idx >= COUNT) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.shapes[layer][idx];
    }

    /// A shape that changed since `told`, which is brought up to date; null: it
    /// did not. One that was changed and set back changed twice: whoever showed
    /// it in between has to hear of it. Not for the audio thread.
    pub fn told_since(self: *ShapeStore, layer: usize, idx: usize, told: *u32) ?mseg.Shape {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.changes[layer][idx] == told.*) return null;
        told.* = self.changes[layer][idx];
        return self.shapes[layer][idx];
    }

    /// The audio thread, each block: the shapes set since it last asked, a bit
    /// each (layer * COUNT + index); `take` gives them.
    pub inline fn take_due(self: *ShapeStore) u32 {
        return self.due.take();
    }

    /// The audio thread: a shape set since it last looked, or null.
    pub fn take(self: *ShapeStore, layer: usize, idx: usize) ?*const mseg.Shape {
        return self.boxes[layer][idx].take();
    }

    /// The section of a state with the shapes as they are set (write_shapes).
    pub fn write_section(self: *ShapeStore, out: []u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return write_shapes(&self.shapes, out);
    }

    /// Load the shapes of a section (read_shapes), each set so the audio
    /// thread takes it. Returns the bytes taken.
    pub fn read_section(self: *ShapeStore, bytes: []const u8) usize {
        var shapes: Shapes = undefined;
        const taken = read_shapes(bytes, &shapes);
        for (0..LAYERS) |l| for (0..COUNT) |k| {
            _ = self.set(l, k, shapes[l][k]);
        };
        return taken;
    }
};

pub const Shapes = [LAYERS][COUNT]mseg.Shape;

// ── In a saved state ────────────────────────────────────────────────

pub const MAGIC = [4]u8{ 'W', 'S', 'M', 'S' };
pub const SECTION_VERSION: u16 = 1;
const POINT_BYTES: usize = 4 * 4 + 1;
const SHAPE_HEAD: usize = 5;
/// The most a section takes: magic, version, length, then every shape full.
pub const SECTION_MAX: usize = 4 + 2 + 4 + LAYERS * COUNT * (SHAPE_HEAD + mseg.MAX_POINTS * POINT_BYTES);

/// The section of a state: "WSMS", version, the length of what follows,
/// then each shape: count, has_loop, loop_start, loop_end, release and its
/// points (x, y, curve, jitter as f32, kind), little endian. 0 where `out`
/// is too short.
pub fn write_shapes(shapes: *const Shapes, out: []u8) usize {
    if (out.len < SECTION_MAX) return 0;
    @memcpy(out[0..4], &MAGIC);
    std.mem.writeInt(u16, out[4..6], SECTION_VERSION, .little);
    var at: usize = 10;
    for (shapes) |row| for (row) |sh| {
        const n: usize = if (sh.count >= 2 and sh.count <= mseg.MAX_POINTS) sh.count else 0;
        out[at] = @intCast(n);
        out[at + 1] = sh.has_loop;
        out[at + 2] = sh.loop_start;
        out[at + 3] = sh.loop_end;
        out[at + 4] = sh.release;
        at += SHAPE_HEAD;
        for (sh.points[0..n]) |p| {
            inline for (.{ p.x, p.y, p.curve, p.jitter }, 0..) |v, i| {
                std.mem.writeInt(u32, out[at + 4 * i ..][0..4], @bitCast(v), .little);
            }
            out[at + 16] = p.kind;
            at += POINT_BYTES;
        }
    };
    std.mem.writeInt(u32, out[6..10], @intCast(at - 10), .little);
    return at;
}

/// The length of a section at the start of `bytes`, or null where none is.
pub fn section_length(bytes: []const u8) ?usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..4], &MAGIC)) return null;
    const len = std.mem.readInt(u32, bytes[6..10], .little);
    if (bytes.len < 10 + @as(usize, len)) return null;
    return 10 + @as(usize, len);
}

/// The shapes of a section, sanitized; without one (an older state) every
/// shape is the default. Returns the bytes taken.
pub fn read_shapes(bytes: []const u8, out: *Shapes) usize {
    out.* = std.mem.zeroes(Shapes);
    const total = section_length(bytes) orelse return 0;
    var at: usize = 10;
    for (0..LAYERS) |l| for (0..COUNT) |k| {
        var sh = mseg.Shape{};
        if (at + SHAPE_HEAD <= total) {
            const n: usize = @min(bytes[at], mseg.MAX_POINTS);
            sh.count = @intCast(n);
            sh.has_loop = bytes[at + 1];
            sh.loop_start = bytes[at + 2];
            sh.loop_end = bytes[at + 3];
            sh.release = bytes[at + 4];
            at += SHAPE_HEAD;
            for (0..n) |i| {
                if (at + POINT_BYTES > total) {
                    sh.count = 0;
                    break;
                }
                const f = struct {
                    fn at32(b: []const u8, o: usize) f32 {
                        return @bitCast(std.mem.readInt(u32, b[o..][0..4], .little));
                    }
                }.at32;
                sh.points[i] = .{ .x = f(bytes, at), .y = f(bytes, at + 4), .curve = f(bytes, at + 8), .jitter = f(bytes, at + 12), .kind = bytes[at + 16] };
                at += POINT_BYTES;
            }
        }
        out[l][k] = mseg.sanitize(sh);
    };
    return total;
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "mod shapes: a set shape reaches the audio thread once, sanitized; get gives it back" {
    var store: ShapeStore = std.mem.zeroes(ShapeStore);
    store.init();
    try testing.expectEqual(@as(?*const mseg.Shape, null), store.take(1, 2));
    var s = mseg.Shape{};
    s.count = 3;
    s.points[0] = .{ .x = 0.0, .y = 0.0 };
    s.points[1] = .{ .x = 0.4, .y = 3.0, .kind = 2 };
    s.points[2] = .{ .x = 0.8, .y = 0.5 };
    const clean = store.set(1, 2, s).?;
    try testing.expectEqual(@as(f32, 1.0), clean.points[1].y);
    try testing.expectEqual(@as(f32, 1.0), clean.points[2].x);
    const got = store.take(1, 2).?;
    try testing.expect(mseg.Shape.eql(got, &clean));
    try testing.expectEqual(@as(?*const mseg.Shape, null), store.take(1, 2));
    try testing.expect(mseg.Shape.eql(&store.get(1, 2).?, &clean));
    try testing.expectEqual(@as(?mseg.Shape, null), store.set(4, 0, s));
}

test "mod shapes: a state's section gives the shapes back; a state without one the defaults" {
    var a: ShapeStore = std.mem.zeroes(ShapeStore);
    a.init();
    var s = mseg.Shape{};
    s.count = 4;
    s.points[0] = .{ .x = 0.0, .y = 0.25, .jitter = 0.1 };
    s.points[1] = .{ .x = 0.3, .y = 0.9, .curve = -0.5, .kind = 1 };
    s.points[2] = .{ .x = 0.6, .y = 0.6 };
    s.points[3] = .{ .x = 1.0, .y = 0.0, .curve = 0.7 };
    s.has_loop = 1;
    s.loop_start = 1;
    s.loop_end = 2;
    s.release = 1;
    _ = a.set(3, 1, s);
    var buf: [SECTION_MAX + 16]u8 = undefined;
    const len = a.write_section(&buf);
    try testing.expectEqual(len, section_length(buf[0..len]).?);
    var b: ShapeStore = std.mem.zeroes(ShapeStore);
    b.init();
    try testing.expectEqual(len, b.read_section(buf[0 .. len + 16]));
    try testing.expect(mseg.Shape.eql(&b.get(3, 1).?, &a.get(3, 1).?));
    try testing.expect(mseg.Shape.eql(&b.get(0, 0).?, &mseg.Shape{}));
    try testing.expect(b.take(3, 1) != null);
    // No section: the defaults, nothing taken.
    _ = a.set(3, 1, s);
    try testing.expectEqual(@as(usize, 0), a.read_section(buf[0..3]));
    try testing.expect(mseg.Shape.eql(&a.get(3, 1).?, &mseg.Shape{}));
}
