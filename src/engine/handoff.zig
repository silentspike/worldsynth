//! Handing something built off the audio thread to it (#451, #530): a sound
//! file decoded for the modulator, a sample for the sample engine.
//!
//! The loader publishes the new one with one atomic swap; the audio thread
//! takes it at the start of a block and names it as the one it reads (a
//! hazard pointer) before it reads it. The one it replaces is retired and
//! freed by a later load, once the audio thread no longer names it.
//!
//! The order in `claim` matters: the audio thread names what it saw and only
//! then looks again whether it is still the current one. Read and named the
//! other way round, two loads while the audio thread was pre-empted between
//! the two could free what it then read.

const std = @import("std");

/// `T` freed with `free(allocator, t)`.
pub fn Handoff(comptime T: type, comptime free: fn (std.mem.Allocator, *T) void) type {
    return struct {
        const Self = @This();

        /// What to play from now on, set off the audio thread.
        current: std.atomic.Value(?*T) = .init(null),
        /// What the audio thread may be reading; the loader frees nothing
        /// named here.
        reading: std.atomic.Value(?*T) = .init(null),
        /// Off the audio thread: replaced ones, each freed once the audio
        /// thread names another.
        retired: [4]?*T = .{ null, null, null, null },

        /// The audio thread, at the start of a block: the current one,
        /// alive until its next `take`.
        pub fn take(self: *Self) ?*T {
            var seen = self.current.load(.seq_cst);
            while (self.claim(seen)) |newer| seen = newer;
            return seen;
        }

        /// The audio thread: whether another than the one it names waits to
        /// be taken.
        pub fn waiting(self: *const Self) bool {
            return self.current.load(.seq_cst) != self.reading.load(.monotonic);
        }

        /// The audio thread: the one it took last. Named, so alive, also
        /// when another has come since.
        pub fn held(self: *const Self) ?*T {
            return self.reading.load(.monotonic);
        }

        /// The audio thread: names `seen` as read, then looks whether it is
        /// still the current one. Null: it is, and it stays alive while
        /// named. Else the one that replaced it, to claim instead.
        pub fn claim(self: *Self, seen: ?*T) ??*T {
            self.reading.store(seen, .seq_cst);
            const now = self.current.load(.seq_cst);
            return if (now == seen) null else now;
        }

        /// Off the audio thread: `next` from now on (null: none). It is
        /// owned by `allocator` from here on.
        pub fn set(self: *Self, allocator: std.mem.Allocator, next: ?*T) void {
            self.free_retired(allocator);
            const before = self.current.swap(next, .seq_cst) orelse return;
            // The audio thread may be reading it this moment: it waits until
            // it is seen to read another. With every place taken (the audio
            // thread has not run for four loads), it waits for that.
            var waited: usize = 0;
            while (true) {
                for (&self.retired) |*slot| {
                    if (slot.* == null) {
                        slot.* = before;
                        return;
                    }
                }
                if (waited > 1000) {
                    // A second without a block: the audio thread does not run.
                    free(allocator, before);
                    return;
                }
                std.Thread.sleep(std.time.ns_per_ms);
                waited += 1;
                self.free_retired(allocator);
            }
        }

        fn free_retired(self: *Self, allocator: std.mem.Allocator) void {
            const reading = self.reading.load(.seq_cst);
            for (&self.retired) |*slot| {
                if (slot.*) |old| {
                    if (old != reading) {
                        free(allocator, old);
                        slot.* = null;
                    }
                }
            }
        }

        /// Off the audio thread, when the engine goes: everything it holds.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            if (self.current.swap(null, .seq_cst)) |c| free(allocator, c);
            for (&self.retired) |*slot| {
                if (slot.*) |r| free(allocator, r);
                slot.* = null;
            }
        }
    };
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

const Box = struct { value: u32 };

fn free_box(allocator: std.mem.Allocator, box: *Box) void {
    allocator.destroy(box);
}

test "handoff: one read while the audio thread was pre-empted is never read once freed (hazard pointer)" {
    // The audio thread reads X. A is set; the audio thread reads `current`
    // (A) and is pre-empted before it names it. Two sets replace A by B and
    // B by C; the second frees A, named nowhere (the audio thread still
    // names X). The audio thread then claims A: it has to find that A is no
    // longer current and take C, never touching A.
    const a = testing.allocator;
    var h = Handoff(Box, free_box){};
    defer h.deinit(a);
    var boxes: [4]*Box = undefined; // X, A, B, C
    for (&boxes, 0..) |*b, n| {
        b.* = try a.create(Box);
        b.*.value = @intCast(n);
    }
    h.set(a, boxes[0]);
    try testing.expectEqual(@as(u32, 0), h.take().?.value);
    h.set(a, boxes[1]);
    const seen = h.current.load(.seq_cst);
    try testing.expectEqual(boxes[1], seen.?);
    h.set(a, boxes[2]);
    h.set(a, boxes[3]);
    for (h.retired) |slot| try testing.expect(slot != boxes[1]);
    const newer = h.claim(seen);
    try testing.expect(newer != null);
    try testing.expectEqual(boxes[3], newer.?.?);
    try testing.expect(h.claim(newer.?) == null);
    try testing.expectEqual(@as(u32, 3), h.take().?.value);
}
