const std = @import("std");

// ── MIDI inbox (#533) ─────────────────────────────────────────────────
// Short messages for the audio thread from any number of threads (the MIDI
// reader, the WebSocket and control servers, tests), as a bounded queue
// after Dmitry Vyukov: every slot carries a sequence number; a writer
// claims a slot with a compare-and-swap of the write position and hands it
// over with a release store of its sequence; the one reader takes slots in
// order and never waits.
//
// The ring it replaces was for one writer: two threads that wrote at once
// took the same slot, and a full ring wrote over messages not yet read. A
// note-off lost either way left its note sounding. Full, this one drops
// the new message and counts it.

/// A queue of 3-byte MIDI messages. `size` is a power of two.
pub fn MidiInbox(comptime size: u32) type {
    return BoundedQueue([3]u8, size);
}

/// The same queue for any value: commands for the audio thread from any
/// number of threads (MIDI learn, scenes, #537). `size` is a power of two.
pub fn BoundedQueue(comptime T: type, comptime size: u32) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(size));
    return struct {
        const Self = @This();

        const Slot = struct {
            sequence: std.atomic.Value(u32),
            item: T,
        };

        slots: [size]Slot = blk: {
            var slots: [size]Slot = undefined;
            for (&slots, 0..) |*slot, i| slot.* = .{ .sequence = std.atomic.Value(u32).init(@intCast(i)), .item = undefined };
            break :blk slots;
        },
        write_pos: std.atomic.Value(u32) align(std.atomic.cache_line) = std.atomic.Value(u32).init(0),
        /// The reader's own (the audio thread's).
        read_pos: u32 align(std.atomic.cache_line) = 0,
        /// Messages dropped because the queue was full.
        dropped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        /// From any thread. False (and counted) when the queue is full.
        pub fn push(self: *Self, item: T) bool {
            const pos = self.claim(self.write_pos.load(.monotonic)) orelse return false;
            self.hand_over(pos, item);
            return true;
        }

        /// The position that is now this writer's alone, beginning from the
        /// one it last saw; null (and counted) when the queue is full.
        inline fn claim(self: *Self, seen_at: u32) ?u32 {
            var pos = seen_at;
            while (true) {
                const sequence = self.slots[pos & (size - 1)].sequence.load(.acquire);
                const ahead: i32 = @bitCast(sequence -% pos);
                if (ahead == 0) {
                    // Free for this position: claim it.
                    if (self.write_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |seen| {
                        pos = seen;
                        continue;
                    }
                    return pos;
                } else if (ahead < 0) {
                    // The slot still holds a message a lap behind: full.
                    _ = self.dropped.fetchAdd(1, .monotonic);
                    return null;
                } else {
                    // Another writer took it: on to where the position is now.
                    pos = self.write_pos.load(.monotonic);
                }
            }
        }

        /// The item into the slot claimed, and the slot to the reader.
        inline fn hand_over(self: *Self, pos: u32, item: T) void {
            const slot = &self.slots[pos & (size - 1)];
            slot.item = item;
            slot.sequence.store(pos +% 1, .release);
        }

        /// The one reader only: whether an item waits. A read that writes, in
        /// the one order of all such operations: a reader that clears a flag
        /// and then looks here does not miss a writer that set the item and
        /// then looked at the flag (the WebKit drainer, #537).
        pub fn ready(self: *Self) bool {
            const slot = &self.slots[self.read_pos & (size - 1)];
            return slot.sequence.fetchAdd(0, .seq_cst) == self.read_pos +% 1;
        }

        /// The one reader only: the next item, or null when there is none.
        pub fn pop(self: *Self) ?T {
            const slot = &self.slots[self.read_pos & (size - 1)];
            const sequence = slot.sequence.load(.acquire);
            if (sequence != self.read_pos +% 1) return null;
            const item = slot.item;
            // The slot is free again for the writer a lap ahead.
            slot.sequence.store(self.read_pos +% size, .release);
            self.read_pos +%= 1;
            return item;
        }
    };
}

test "midi inbox: one writer, in order; full, the new message is dropped and counted (#533)" {
    var inbox: MidiInbox(4) = .{};
    for (0..4) |i| try std.testing.expect(inbox.push(.{ 0x90, @intCast(60 + i), 100 }));
    try std.testing.expect(!inbox.push(.{ 0x80, 60, 0 }));
    try std.testing.expectEqual(@as(u32, 1), inbox.dropped.load(.monotonic));
    for (0..4) |i| try std.testing.expectEqual([3]u8{ 0x90, @intCast(60 + i), 100 }, inbox.pop().?);
    try std.testing.expectEqual(@as(?[3]u8, null), inbox.pop());
    // Round after round, the positions wrap.
    for (0..1000) |i| {
        try std.testing.expect(inbox.push(.{ 0xB0, @intCast(i % 128), 1 }));
        try std.testing.expectEqual([3]u8{ 0xB0, @intCast(i % 128), 1 }, inbox.pop().?);
    }
}

test "midi inbox: a writer overtaken between looking and claiming gets a place of its own" {
    // The race of the old ring, laid out step by step: two writers see the
    // same position, the second claims before the first does and has not
    // written yet. With threads it takes both within a few nanoseconds; on a
    // loaded machine the test below passed a queue that had it.
    var inbox: MidiInbox(4) = .{};
    const seen = inbox.write_pos.load(.monotonic);
    const second = inbox.claim(seen).?;
    const first = inbox.claim(seen).?;
    try std.testing.expect(first != second);
    // The reader waits for the earlier place, then takes both in order.
    inbox.hand_over(first, .{ 0x80, 60, 0 });
    try std.testing.expectEqual(@as(?[3]u8, null), inbox.pop());
    inbox.hand_over(second, .{ 0x90, 64, 100 });
    try std.testing.expectEqual([3]u8{ 0x90, 64, 100 }, inbox.pop().?);
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, inbox.pop().?);
    try std.testing.expectEqual(@as(?[3]u8, null), inbox.pop());
    // So with a position a lap old, and in a queue that is full.
    for (0..4) |i| try std.testing.expect(inbox.push(.{ 0xB0, @intCast(i), 1 }));
    try std.testing.expectEqual(@as(?u32, null), inbox.claim(inbox.write_pos.load(.monotonic)));
    try std.testing.expectEqual(@as(u32, 1), inbox.dropped.load(.monotonic));
    for (0..4) |i| try std.testing.expectEqual([3]u8{ 0xB0, @intCast(i), 1 }, inbox.pop().?);
    const stale = inbox.claim(seen).?;
    try std.testing.expectEqual(@as(u32, 6), stale);
}

test "midi inbox: four writers at once lose nothing and keep each writer's order (#533)" {
    const Inbox = MidiInbox(256);
    const inbox = try std.testing.allocator.create(Inbox);
    defer std.testing.allocator.destroy(inbox);
    inbox.* = .{};
    const per_writer: u32 = 20_000;
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, w| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn run(box: *Inbox, writer: u8) void {
                var n: u32 = 0;
                while (n < per_writer) {
                    // Status byte names the writer, the data the count (14 bits).
                    if (box.push(.{ 0x90 | writer, @intCast(n & 0x7F), @intCast((n >> 7) & 0x7F) })) {
                        n += 1;
                    } else {
                        std.atomic.spinLoopHint();
                    }
                }
            }
        }.run, .{ inbox, @as(u8, @intCast(w)) });
    }
    var next = [_]u32{0} ** 4;
    var received: u32 = 0;
    var out_of_order: u32 = 0;
    while (received < 4 * per_writer) {
        const bytes = inbox.pop() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        const writer = bytes[0] & 0x0F;
        const n = @as(u32, bytes[1]) | (@as(u32, bytes[2]) << 7);
        if (n != next[writer] & 0x3FFF) out_of_order += 1;
        next[writer] += 1;
        received += 1;
    }
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(u32, 0), out_of_order);
    for (next) |count| try std.testing.expectEqual(per_writer, count);
    try std.testing.expectEqual(@as(?[3]u8, null), inbox.pop());
}
