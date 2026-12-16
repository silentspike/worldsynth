const std = @import("std");

/// A triple buffer for one writer and one reader that needs no init: in
/// memory that came zeroed it is empty and ready (the engine is not written
/// whole when it is made; a page it touches costs, voices.zig). The indices
/// are stored as the index XOR a constant of their own, so that zero is
/// back 0, latest 1, front 2. The writer fills `back` and publishes it; the
/// reader takes what was published since it last looked.
pub fn Mailbox(comptime T: type) type {
    return struct {
        const Self = @This();
        const FRESH: u8 = 0x80;
        const INDEX: u8 = 0x03;
        const LATEST_KEY: u8 = 1;
        const FRONT_KEY: u8 = 2;

        buffers: [3]T,
        back_raw: u8,
        latest_raw: std.atomic.Value(u8),
        front_raw: u8,

        pub fn back(self: *Self) *T {
            return &self.buffers[self.back_raw];
        }

        /// The writer: publish what it put into `back`.
        pub fn publish(self: *Self) void {
            const old = self.latest_raw.swap((self.back_raw ^ LATEST_KEY) | FRESH, .acq_rel);
            self.back_raw = (old & INDEX) ^ LATEST_KEY;
        }

        pub fn write(self: *Self, value: T) void {
            self.back().* = value;
            self.publish();
        }

        /// The reader: what was published since it last took, or null.
        pub fn take(self: *Self) ?*const T {
            if (self.latest_raw.load(.acquire) & FRESH == 0) return null;
            const front = self.front_raw ^ FRONT_KEY;
            const old = self.latest_raw.swap(front ^ LATEST_KEY, .acq_rel);
            const got = (old & INDEX) ^ LATEST_KEY;
            self.front_raw = got ^ FRONT_KEY;
            return &self.buffers[got];
        }
    };
}

/// Which of up to 32 mailboxes have something new: one word the reader looks
/// at each block instead of every box. The boxes of a store lie kilobytes
/// apart, so that a look at each cost a cache line and a page of its own,
/// 48 in every block of an engine at rest (#442 AC-B1). Zeroed: none.
pub const Due = struct {
    bits: std.atomic.Value(u32),

    /// The writer, after it has published box `i`.
    pub fn mark(self: *Due, i: usize) void {
        _ = self.bits.fetchOr(@as(u32, 1) << @intCast(i), .release);
    }

    /// The reader: a bit for each box marked since it last took them. What
    /// is published meanwhile is marked after, and found the next time.
    pub inline fn take(self: *Due) u32 {
        if (self.bits.load(.monotonic) == 0) return 0;
        return self.bits.swap(0, .acquire);
    }
};

test "due: a writer marks boxes on one thread, the reader on another finds the last value of each" {
    // Round after round the writer fills the boxes while the reader takes,
    // and then says so. From its next look on the reader must hold every
    // value of the round: a mark lost beside a take is seen in its round,
    // not only if it was the very last.
    const COUNT = 8;
    const ROUNDS = 10_000;
    const Shared = struct {
        boxes: [COUNT]Mailbox(u64),
        due: Due,
        written: std.atomic.Value(u64),
        checked: std.atomic.Value(u64),
    };
    const shared = try std.testing.allocator.create(Shared);
    defer std.testing.allocator.destroy(shared);
    shared.* = std.mem.zeroes(Shared);
    try std.testing.expectEqual(@as(u32, 0), shared.due.take());
    var missed: usize = 0;
    const reader = try std.Thread.spawn(.{}, struct {
        fn run(s: *Shared, lost: *usize) void {
            var last = [_]u64{0} ** COUNT;
            var checked: u64 = 0;
            var looks: u32 = 0;
            while (checked < ROUNDS) {
                const written = s.written.load(.acquire);
                var due = s.due.take();
                while (due != 0) : (due &= due - 1) {
                    const i: usize = @ctz(due);
                    if (s.boxes[i].take()) |v| last[i] = v.*;
                }
                if (written == checked) {
                    // Looking on and on, so that it looks between two marks;
                    // now and then the core to others (the writer, where
                    // there is only one).
                    looks +%= 1;
                    if (looks % 256 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
                    continue;
                }
                for (last) |v| {
                    if (v != written) lost.* += 1;
                }
                checked = written;
                s.checked.store(checked, .release);
            }
        }
    }.run, .{ shared, &missed });
    for (1..ROUNDS + 1) |round| {
        for (0..COUNT) |i| {
            shared.boxes[i].write(round);
            shared.due.mark(i);
            // The marks of a round fall ever differently between the looks.
            for (0..(round * 7 + i * 3) % 32) |_| std.atomic.spinLoopHint();
        }
        shared.written.store(round, .release);
        while (shared.checked.load(.acquire) < round) std.Thread.yield() catch {};
    }
    reader.join();
    try std.testing.expectEqual(@as(usize, 0), missed);
}

test "mailbox: zeroed it is empty; what is published is taken once, the latest of several" {
    var box: Mailbox(u64) = std.mem.zeroes(Mailbox(u64));
    try std.testing.expectEqual(@as(?*const u64, null), box.take());
    box.write(7);
    try std.testing.expectEqual(@as(u64, 7), box.take().?.*);
    try std.testing.expectEqual(@as(?*const u64, null), box.take());
    box.write(8);
    box.write(9);
    try std.testing.expectEqual(@as(u64, 9), box.take().?.*);
    for (10..40) |i| {
        box.write(i);
        try std.testing.expectEqual(@as(u64, i), box.take().?.*);
    }
}

test "mailbox: a writer and a reader on two threads, no torn value" {
    const Pair = struct { a: u64, b: u64 };
    var box: Mailbox(Pair) = std.mem.zeroes(Mailbox(Pair));
    var done = std.atomic.Value(bool).init(false);
    var torn = std.atomic.Value(u32).init(0);
    const reader = try std.Thread.spawn(.{}, struct {
        fn run(b: *Mailbox(Pair), d: *std.atomic.Value(bool), t: *std.atomic.Value(u32)) void {
            while (!d.load(.acquire)) {
                if (b.take()) |p| {
                    if (p.a != p.b) _ = t.fetchAdd(1, .monotonic);
                }
            }
        }
    }.run, .{ &box, &done, &torn });
    for (0..200_000) |i| box.write(.{ .a = i, .b = i });
    done.store(true, .release);
    reader.join();
    try std.testing.expectEqual(@as(u32, 0), torn.load(.acquire));
}
