const std = @import("std");
const sequencer = @import("../dsp/sequencer.zig");
const param = @import("param.zig");
const mailbox = @import("mailbox.zig");
const Mailbox = mailbox.Mailbox;

// ── The patterns of the step sequencers: from the UI and the host to the audio thread (#540) ──
// As the shapes of the MSEGs (mod_shapes.zig): a writer sets a pattern
// under the store's mutex; the store keeps it sanitized and publishes it
// through a triple buffer of its own; the audio thread takes a new one at
// the start of a stretch, without a lock. A zeroed pattern is an empty one
// of 16 steps; only the indices of the buffers are written at init.

pub const LAYERS = param.LAYER_COUNT;
pub const PATTERNS = sequencer.PATTERNS;
pub const Patterns = [LAYERS][PATTERNS]sequencer.Pattern;

pub const PatternStore = struct {
    mutex: std.Thread.Mutex = .{},
    patterns: Patterns = std.mem.zeroes(Patterns),
    boxes: [LAYERS][PATTERNS]Mailbox(sequencer.Pattern) = undefined,
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// How often each pattern became another one (`told_since`).
    changes: [LAYERS][PATTERNS]u32 = std.mem.zeroes([LAYERS][PATTERNS]u32),

    /// Which boxes hold something new (bit layer * PATTERNS + index).
    due: mailbox.Due = std.mem.zeroes(mailbox.Due),

    comptime {
        std.debug.assert(LAYERS * PATTERNS <= 32);
    }

    pub fn init(self: *PatternStore) void {
        self.mutex = .{};
        self.due = std.mem.zeroes(mailbox.Due);
        self.version = std.atomic.Value(u32).init(0);
        self.changes = std.mem.zeroes([LAYERS][PATTERNS]u32);
        // The boxes are ready zeroed (mailbox.zig): nothing of them is written.
    }

    /// Set a pattern; returns it as it plays. Not for the audio thread.
    pub fn set(self: *PatternStore, layer: usize, idx: usize, pattern: sequencer.Pattern) ?sequencer.Pattern {
        if (layer >= LAYERS or idx >= PATTERNS) return null;
        const clean = sequencer.sanitize(pattern, param.LAYER_STRIDE);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!std.mem.eql(u8, std.mem.asBytes(&self.patterns[layer][idx]), std.mem.asBytes(&clean))) self.changes[layer][idx] +%= 1;
        self.patterns[layer][idx] = clean;
        self.boxes[layer][idx].write(clean);
        self.due.mark(layer * PATTERNS + idx);
        _ = self.version.fetchAdd(1, .release);
        return clean;
    }

    pub fn get(self: *PatternStore, layer: usize, idx: usize) ?sequencer.Pattern {
        if (layer >= LAYERS or idx >= PATTERNS) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.patterns[layer][idx];
    }

    /// As mod_shapes.ShapeStore.told_since: a pattern that changed since `told`.
    pub fn told_since(self: *PatternStore, layer: usize, idx: usize, told: *u32) ?sequencer.Pattern {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.changes[layer][idx] == told.*) return null;
        told.* = self.changes[layer][idx];
        return self.patterns[layer][idx];
    }

    /// The audio thread, each block: the patterns set since it last asked, a bit
    /// each (layer * PATTERNS + index); `take` gives them.
    pub inline fn take_due(self: *PatternStore) u32 {
        return self.due.take();
    }

    /// The audio thread: a pattern set since it last looked, or null.
    pub fn take(self: *PatternStore, layer: usize, idx: usize) ?*const sequencer.Pattern {
        return self.boxes[layer][idx].take();
    }

    pub fn write_section(self: *PatternStore, out: []u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return write_patterns(&self.patterns, out);
    }

    pub fn read_section(self: *PatternStore, bytes: []const u8) usize {
        var all: Patterns = undefined;
        const taken = read_patterns(bytes, &all);
        for (0..LAYERS) |l| for (0..PATTERNS) |k| {
            _ = self.set(l, k, all[l][k]);
        };
        return taken;
    }
};

// ── In a saved state ────────────────────────────────────────────────
// "WSSQ", u16 version, u32 length of what follows; u16 the number of
// patterns written (an empty one is not), then each: u8 layer, u8 pattern,
// u8 length, u8 next, u16 locks; 64 steps of 16 bytes (12 bytes as they are,
// the length as f32); the locks, 8 bytes each (step, 0, u16 parameter, f32
// value). Little endian.

pub const MAGIC = [4]u8{ 'W', 'S', 'S', 'Q' };
pub const SECTION_VERSION: u16 = 1;
const STEP_BYTES: usize = 16;
const LOCK_BYTES: usize = 8;
const HEAD: usize = 6;
pub const SECTION_MAX: usize = 4 + 2 + 4 + 2 + LAYERS * PATTERNS * (HEAD + sequencer.MAX_STEPS * STEP_BYTES + sequencer.MAX_LOCKS * LOCK_BYTES);

fn empty(p: *const sequencer.Pattern) bool {
    return std.mem.allEqual(u8, std.mem.asBytes(p), 0);
}

pub fn write_patterns(all: *const Patterns, out: []u8) usize {
    if (out.len < SECTION_MAX) return 0;
    @memcpy(out[0..4], &MAGIC);
    std.mem.writeInt(u16, out[4..6], SECTION_VERSION, .little);
    var at: usize = 12;
    var count: u16 = 0;
    for (all, 0..) |row, l| for (row, 0..) |p, k| {
        if (empty(&p)) continue;
        count += 1;
        const locks: usize = @min(p.lock_count, sequencer.MAX_LOCKS);
        out[at] = @intCast(l);
        out[at + 1] = @intCast(k);
        out[at + 2] = p.length;
        out[at + 3] = p.next;
        std.mem.writeInt(u16, out[at + 4 ..][0..2], @intCast(locks), .little);
        at += HEAD;
        for (p.steps) |s| {
            const b = std.mem.asBytes(&s);
            @memcpy(out[at .. at + 12], b[0..12]);
            std.mem.writeInt(u32, out[at + 12 ..][0..4], @bitCast(s.length), .little);
            at += STEP_BYTES;
        }
        for (p.locks[0..locks]) |lk| {
            out[at] = lk.step;
            out[at + 1] = 0;
            std.mem.writeInt(u16, out[at + 2 ..][0..2], lk.param, .little);
            std.mem.writeInt(u32, out[at + 4 ..][0..4], @bitCast(lk.value), .little);
            at += LOCK_BYTES;
        }
    };
    std.mem.writeInt(u16, out[10..12], count, .little);
    std.mem.writeInt(u32, out[6..10], @intCast(at - 10), .little);
    return at;
}

pub fn section_length(bytes: []const u8) ?usize {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], &MAGIC)) return null;
    const len = std.mem.readInt(u32, bytes[6..10], .little);
    if (bytes.len < 10 + @as(usize, len)) return null;
    return 10 + @as(usize, len);
}

/// The patterns of a section, sanitized; without one every pattern is empty.
pub fn read_patterns(bytes: []const u8, out: *Patterns) usize {
    out.* = std.mem.zeroes(Patterns);
    const total = section_length(bytes) orelse return 0;
    const count = std.mem.readInt(u16, bytes[10..12], .little);
    var at: usize = 12;
    for (0..count) |_| {
        if (at + HEAD > total) break;
        const l: usize = bytes[at];
        const k: usize = bytes[at + 1];
        var p = sequencer.Pattern{};
        p.length = bytes[at + 2];
        p.next = bytes[at + 3];
        const locks: usize = @min(std.mem.readInt(u16, bytes[at + 4 ..][0..2], .little), sequencer.MAX_LOCKS);
        at += HEAD;
        if (at + sequencer.MAX_STEPS * STEP_BYTES + locks * LOCK_BYTES > total) break;
        for (&p.steps) |*s| {
            const b = std.mem.asBytes(s);
            @memcpy(b[0..12], bytes[at .. at + 12]);
            s.length = @bitCast(std.mem.readInt(u32, bytes[at + 12 ..][0..4], .little));
            at += STEP_BYTES;
        }
        for (p.locks[0..locks]) |*lk| {
            lk.* = .{
                .step = bytes[at],
                .param = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .little),
                .value = @bitCast(std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little)),
            };
            at += LOCK_BYTES;
        }
        p.lock_count = @intCast(locks);
        if (l < LAYERS and k < PATTERNS) out[l][k] = sequencer.sanitize(p, param.LAYER_STRIDE);
    }
    return total;
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "seq patterns: a set pattern reaches the audio thread once; a state's section gives it back, a state without one empty patterns" {
    const a = try testing.allocator.create(PatternStore);
    defer testing.allocator.destroy(a);
    a.* = std.mem.zeroes(PatternStore);
    a.init();
    var p = sequencer.Pattern{};
    p.length = 12;
    p.next = 3;
    p.steps[4] = .{ .trig = 1, .note = -5, .velocity = 90, .prob = sequencer.prob_stored(60), .cond = 1, .cond_a = 2, .cond_b = 4, .ratchet = 3, .micro = -20, .ratchet_vel = -30, .slide = 1, .length = 1.75 };
    p.locks[0] = .{ .step = 4, .param = @intFromEnum(param.ParamID.filter_cutoff), .value = 800.0 };
    p.lock_count = 1;
    const clean = a.set(2, 5, p).?;
    try testing.expect(std.mem.eql(u8, std.mem.asBytes(a.take(2, 5).?), std.mem.asBytes(&clean)));
    try testing.expectEqual(@as(?*const sequencer.Pattern, null), a.take(2, 5));
    const buf = try testing.allocator.alloc(u8, SECTION_MAX);
    defer testing.allocator.free(buf);
    const len = a.write_section(buf);
    try testing.expectEqual(len, section_length(buf[0..len]).?);
    // One pattern written: the head, 64 steps, one lock.
    try testing.expectEqual(@as(usize, 12 + HEAD + 64 * STEP_BYTES + LOCK_BYTES), len);
    const b = try testing.allocator.create(PatternStore);
    defer testing.allocator.destroy(b);
    b.* = std.mem.zeroes(PatternStore);
    b.init();
    try testing.expectEqual(len, b.read_section(buf[0..len]));
    try testing.expect(std.mem.eql(u8, std.mem.asBytes(&b.get(2, 5).?), std.mem.asBytes(&clean)));
    try testing.expect(empty(&b.get(0, 0).?));
    try testing.expectEqual(@as(usize, 0), b.read_section(buf[0..2]));
    try testing.expect(empty(&b.get(2, 5).?));
}
