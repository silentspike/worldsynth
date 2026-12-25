//! What the plugin's window and the host's audio thread hand each other (#524).
//!
//! The window's server runs on threads of its own and can be gone (the host
//! closed the window) while the host still calls process(). So nothing the
//! audio thread touches lives in the window: the queues and the meter feed
//! are part of the plugin instance, which lives as long as the host keeps
//! it. The audio thread neither waits nor allocates here: it takes from
//! the queues without a lock (one consumer), and the window's threads,
//! which may be several, take a lock among themselves to put in.
const std = @import("std");
const clap_process = @import("clap_process.zig");
const clap_params = @import("clap_params.zig");
const param = @import("../engine/param.zig");
const meter_feed = @import("meter_feed.zig");

/// A queue of one consumer (the audio thread) and producers that take
/// `put_lock` among themselves. Full, a put is dropped and counted.
pub fn Queue(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        items: [capacity]T = undefined,
        head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        put_lock: std.Thread.Mutex = .{},
        dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        /// [any thread but the audio thread]
        pub fn put(self: *Self, item: T) bool {
            self.put_lock.lock();
            defer self.put_lock.unlock();
            const head = self.head.load(.monotonic);
            if (head -% self.tail.load(.acquire) >= capacity) {
                _ = self.dropped.fetchAdd(1, .monotonic);
                return false;
            }
            self.items[head % capacity] = item;
            self.head.store(head +% 1, .release);
            return true;
        }

        /// [audio thread] The oldest item, if any.
        pub fn take(self: *Self) ?T {
            const tail = self.tail.load(.monotonic);
            if (tail == self.head.load(.acquire)) return null;
            const item = self.items[tail % capacity];
            self.tail.store(tail +% 1, .release);
            return item;
        }
    };
}

/// A queue of one producer and one consumer, neither of which waits: the
/// audio thread puts, the window's meter thread takes. Full, a put is
/// dropped and counted.
pub fn Spsc(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        items: [capacity]T = undefined,
        head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        pub fn put(self: *Self, item: T) bool {
            const head = self.head.load(.monotonic);
            if (head -% self.tail.load(.acquire) >= capacity) {
                _ = self.dropped.fetchAdd(1, .monotonic);
                return false;
            }
            self.items[head % capacity] = item;
            self.head.store(head +% 1, .release);
            return true;
        }

        pub fn take(self: *Self) ?T {
            const tail = self.tail.load(.monotonic);
            if (tail == self.head.load(.acquire)) return null;
            const item = self.items[tail % capacity];
            self.tail.store(tail +% 1, .release);
            return item;
        }
    };
}

/// A value the host set (automation), as it knows the parameter.
pub const HostValue = struct { number: u32, value: f64 };

/// A control of the window taken or let go, as the host knows its parameter.
pub const Gesture = struct { number: u32, begin: bool };

pub const WindowIo = struct {
    /// MIDI from the window's keyboard.
    midi: Queue([3]u8, 256) = .{},
    /// Gestures of the window's controls (#524 AC-2).
    gestures: Queue(Gesture, 64) = .{},
    /// The ends of this block's gestures, sent after its values.
    ends: [64]u32 = undefined,
    ends_count: usize = 0,
    /// What the host set, for the window to show (#442 AC-3).
    host_values: Spsc(HostValue, 512) = .{},
    /// Whether a window shows the meters: only then is the output copied.
    open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    feed: meter_feed.MeterFeed = .{},

    /// [window thread] A gesture of the window for the parameter `id` of
    /// `layer`; one the host does not know (not exported) has no gesture.
    pub fn gesture(self: *WindowIo, layer: u8, id: u16, begin: bool) bool {
        const number = param.host_number_of(layer, @enumFromInt(id));
        if (clap_params.index_of(number) == null) return false;
        return self.gestures.put(.{ .number = number, .begin = begin });
    }

    /// [audio thread] Before the block: the window's MIDI to the engine.
    pub fn take_midi(self: *WindowIo, engine: anytype) void {
        while (self.midi.take()) |bytes| engine.handle_midi_event(&bytes);
    }

    /// [audio thread] Before the values of the block: the beginnings of the
    /// window's gestures; their ends are kept for `push_gesture_ends`.
    pub fn push_gesture_begins(self: *WindowIo, out: ?*const clap_process.clap_output_events_t) void {
        self.ends_count = 0;
        while (self.gestures.take()) |g| {
            if (g.begin) {
                if (out) |o| push_gesture(o, clap_process.CLAP_EVENT_PARAM_GESTURE_BEGIN, g.number);
            } else if (self.ends_count < self.ends.len) {
                self.ends[self.ends_count] = g.number;
                self.ends_count += 1;
            }
        }
    }

    /// [audio thread] After the values: the ends of the block's gestures.
    pub fn push_gesture_ends(self: *WindowIo, out: ?*const clap_process.clap_output_events_t) void {
        if (out) |o| {
            for (self.ends[0..self.ends_count]) |number| push_gesture(o, clap_process.CLAP_EVENT_PARAM_GESTURE_END, number);
        }
        self.ends_count = 0;
    }

    /// [audio thread] A value the host set: to the window, while one is open.
    pub fn host_set(self: *WindowIo, number: u32, value: f64) void {
        if (!self.open.load(.acquire)) return;
        _ = self.host_values.put(.{ .number = number, .value = value });
    }

    /// [audio thread] Every value the host set in this call, once the
    /// parameters hold them: the window is told what a parameter holds then,
    /// which is another value where the window set it since.
    pub fn host_set_in(self: *WindowIo, events: *const clap_process.clap_input_events_t) void {
        if (!self.open.load(.acquire)) return;
        for (0..events.size(events)) |i| {
            const hdr = events.get(events, @intCast(i)) orelse continue;
            if (hdr.space_id != clap_process.CLAP_CORE_EVENT_SPACE_ID or hdr.type != clap_process.CLAP_EVENT_PARAM_VALUE) continue;
            const pv: *const clap_process.clap_event_param_value_t = @ptrCast(@alignCast(hdr));
            self.host_set(pv.param_id, pv.value);
        }
    }

    /// [audio thread] The block as the window's meters see it.
    pub fn push_output(self: *WindowIo, left: []const f32, right: []const f32, block_ns: u64, voices: u32) void {
        if (!self.open.load(.acquire)) return;
        self.feed.push(left, right, block_ns, voices);
    }
};

fn push_gesture(out: *const clap_process.clap_output_events_t, kind: u16, number: u32) void {
    const event = clap_process.clap_event_param_gesture_t{
        .header = .{
            .size = @sizeOf(clap_process.clap_event_param_gesture_t),
            .time = 0,
            .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
            .type = kind,
            .flags = 0,
        },
        .param_id = number,
    };
    _ = out.try_push(out, &event.header);
}

// ── Tests ──────────────────────────────────────────────────────────

const Recorded = struct {
    kinds: [32]u16 = undefined,
    numbers: [32]u32 = undefined,
    count: usize = 0,
};

fn record_push(list: *const clap_process.clap_output_events_t, header: *const clap_process.clap_event_header_t) callconv(.c) bool {
    const rec: *Recorded = @ptrCast(@alignCast(list.ctx.?));
    rec.kinds[rec.count] = header.type;
    rec.numbers[rec.count] = if (header.type == clap_process.CLAP_EVENT_PARAM_VALUE)
        @as(*const clap_process.clap_event_param_value_t, @ptrCast(@alignCast(header))).param_id
    else
        @as(*const clap_process.clap_event_param_gesture_t, @ptrCast(@alignCast(header))).param_id;
    rec.count += 1;
    return true;
}

test "a queue gives what was put in its order, and drops what it has no room for" {
    var q: Queue(u32, 4) = .{};
    for (0..4) |i| try std.testing.expect(q.put(@intCast(i)));
    try std.testing.expect(!q.put(9));
    try std.testing.expectEqual(@as(u32, 1), q.dropped.load(.monotonic));
    for (0..4) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), q.take());
    try std.testing.expectEqual(@as(?u32, null), q.take());
    try std.testing.expect(q.put(7));
    try std.testing.expectEqual(@as(?u32, 7), q.take());
}

test "a gesture of the window reaches the host around the values: begin before, end after (#524 AC-2)" {
    var io = WindowIo{};
    const cutoff: u16 = @intFromEnum(param.ParamID.filter_cutoff);
    try std.testing.expect(io.gesture(0, cutoff, true));
    try std.testing.expect(io.gesture(0, cutoff, false));
    var rec = Recorded{};
    const out = clap_process.clap_output_events_t{ .ctx = &rec, .try_push = record_push };
    io.push_gesture_begins(&out);
    // The values of the block come here (HostView.report).
    const value = clap_process.clap_event_param_value_t{
        .header = .{ .size = @sizeOf(clap_process.clap_event_param_value_t), .time = 0, .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID, .type = clap_process.CLAP_EVENT_PARAM_VALUE, .flags = 0 },
        .param_id = param.number_of(0, .filter_cutoff),
        .cookie = null,
        .note_id = -1,
        .port_index = -1,
        .channel = -1,
        .key = -1,
        .value = 1234.0,
    };
    _ = out.try_push(&out, &value.header);
    io.push_gesture_ends(&out);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqualSlices(u16, &.{ clap_process.CLAP_EVENT_PARAM_GESTURE_BEGIN, clap_process.CLAP_EVENT_PARAM_VALUE, clap_process.CLAP_EVENT_PARAM_GESTURE_END }, rec.kinds[0..3]);
    for (rec.numbers[0..3]) |n| try std.testing.expectEqual(param.number_of(0, .filter_cutoff), n);
    // The next block has none.
    rec.count = 0;
    io.push_gesture_begins(&out);
    io.push_gesture_ends(&out);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
}

test "a gesture of layer B goes by layer B's number, and one the host does not know is none" {
    var io = WindowIo{};
    try std.testing.expect(io.gesture(1, @intFromEnum(param.ParamID.filter_cutoff), true));
    var rec = Recorded{};
    const out = clap_process.clap_output_events_t{ .ctx = &rec, .try_push = record_push };
    io.push_gesture_begins(&out);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(param.number_of(1, .filter_cutoff), rec.numbers[0]);
    try std.testing.expect(param.number_of(1, .filter_cutoff) != param.number_of(0, .filter_cutoff));
    // A parameter not exported to the host.
    var unknown: ?u16 = null;
    for (0..param.PARAM_COUNT) |i| {
        if (clap_params.index_of(param.number_of(0, @enumFromInt(@as(u16, @intCast(i))))) == null) {
            unknown = @intCast(i);
            break;
        }
    }
    try std.testing.expect(unknown != null);
    try std.testing.expect(!io.gesture(0, unknown.?, true));
}

test "the window's MIDI reaches the engine in its order at the next block" {
    const Sink = struct {
        got: [4][3]u8 = undefined,
        n: usize = 0,
        pub fn handle_midi_event(self: *@This(), bytes: []const u8) void {
            self.got[self.n] = bytes[0..3].*;
            self.n += 1;
        }
    };
    var io = WindowIo{};
    try std.testing.expect(io.midi.put(.{ 0x90, 60, 100 }));
    try std.testing.expect(io.midi.put(.{ 0x80, 60, 0 }));
    var sink = Sink{};
    io.take_midi(&sink);
    try std.testing.expectEqual(@as(usize, 2), sink.n);
    try std.testing.expectEqual([3]u8{ 0x90, 60, 100 }, sink.got[0]);
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, sink.got[1]);
}

test "the output reaches the meters only while a window shows them" {
    var io = WindowIo{};
    const block = [_]f32{0.5} ** 128;
    io.push_output(&block, &block, 1000, 1);
    try std.testing.expectEqual(@as(usize, 0), io.feed.head.load(.acquire));
    io.open.store(true, .release);
    io.push_output(&block, &block, 1000, 1);
    try std.testing.expectEqual(@as(usize, 128), io.feed.head.load(.acquire));
}

test "what the host automates reaches the window's thread in its order, only while a window is open (#442 AC-3)" {
    var io = WindowIo{};
    io.host_set(31, 100.0);
    try std.testing.expectEqual(@as(?HostValue, null), io.host_values.take());
    io.open.store(true, .release);
    io.host_set(31, 200.0);
    io.host_set(1031, 300.0);
    try std.testing.expectEqual(HostValue{ .number = 31, .value = 200.0 }, io.host_values.take().?);
    try std.testing.expectEqual(HostValue{ .number = 1031, .value = 300.0 }, io.host_values.take().?);
    try std.testing.expectEqual(@as(?HostValue, null), io.host_values.take());
}

fn count_push(list: *const clap_process.clap_output_events_t, header: *const clap_process.clap_event_header_t) callconv(.c) bool {
    const n: *usize = @ptrCast(@alignCast(list.ctx.?));
    std.mem.doNotOptimizeAway(header.type);
    n.* += 1;
    return true;
}

test "benchmark: the window's part of a callback, a gesture, eight host values and the meters of 128 frames (#524 AC-B1)" {
    const Sink = struct {
        notes: usize = 0,
        pub fn handle_midi_event(self: *@This(), bytes: []const u8) void {
            self.notes += bytes.len;
        }
    };
    var io = try std.testing.allocator.create(WindowIo);
    defer std.testing.allocator.destroy(io);
    io.* = .{};
    io.open.store(true, .release);
    var pushed: usize = 0;
    const out = clap_process.clap_output_events_t{ .ctx = &pushed, .try_push = count_push };
    var sink = Sink{};
    const left = [_]f32{0.25} ** 128;
    const right = [_]f32{-0.25} ** 128;
    const cutoff: u16 = @intFromEnum(param.ParamID.filter_cutoff);
    const rounds: usize = 20_000;

    // A quiet callback: nothing came from the window, the meters are copied.
    var timer = try std.time.Timer.start();
    for (0..rounds) |k| {
        io.take_midi(&sink);
        io.push_gesture_begins(&out);
        io.push_gesture_ends(&out);
        io.push_output(&left, &right, k, 1);
    }
    const quiet_ns = timer.read() / rounds;

    // A busy one: a note from the window, a gesture begun and ended, eight
    // values the host set. What the window's threads put is not counted;
    // the meter thread's take of the host values neither.
    var busy_total: u64 = 0;
    for (0..rounds) |k| {
        _ = io.midi.put(.{ 0x90, 60, 100 });
        _ = io.gesture(0, cutoff, true);
        _ = io.gesture(0, cutoff, false);
        timer.reset();
        io.take_midi(&sink);
        io.push_gesture_begins(&out);
        for (0..8) |v| io.host_set(@intCast(v), @floatFromInt(k));
        io.push_gesture_ends(&out);
        io.push_output(&left, &right, k, 1);
        busy_total += timer.read();
        while (io.host_values.take()) |hv| std.mem.doNotOptimizeAway(hv.value);
    }
    const busy_ns = busy_total / rounds;
    std.debug.print("\n[#524 AC-B1] window per callback: {d} ns quiet, {d} ns with a note, a gesture and 8 host values ({d} events)\n", .{ quiet_ns, busy_ns, pushed });
    try std.testing.expectEqual(@as(u32, 0), io.host_values.dropped.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2 * rounds), pushed);
    const mode = @import("builtin").mode;
    if (mode == .ReleaseFast or mode == .ReleaseSmall) {
        // A callback of 128 samples lasts 2.67 ms; the window's part may
        // take under a tenth of a percent of it.
        try std.testing.expect(quiet_ns < 2_500);
        try std.testing.expect(busy_ns < 2_500);
    }
}
