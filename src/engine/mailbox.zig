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
