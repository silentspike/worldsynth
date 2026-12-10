//! Memory straight from the kernel: page-aligned, filled with zeros, and not
//! resident until it is touched.
//!
//! A large object whose start state is mostly zeros is cheap to create this
//! way, because only the pages that are written cost anything. The price is
//! a page fault at the first touch of each page (0.9 us on the audio
//! appliance, 6 to 9 ms for the 42 MB of an engine), and a real-time thread
//! must not pay it: `populate` pays it up front, from a thread that may
//! block.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const page_align = std.heap.page_size_min;

fn mapped_len(comptime T: type) usize {
    return std.mem.alignForward(usize, @sizeOf(T), std.heap.pageSize());
}

fn bytes_of(comptime T: type, ptr: *T) []align(page_align) u8 {
    const start: [*]align(page_align) u8 = @ptrCast(@alignCast(ptr));
    return start[0..mapped_len(T)];
}

/// A `T` in which every byte is zero. Pair with `destroy`.
pub fn create(comptime T: type) error{OutOfMemory}!*T {
    comptime std.debug.assert(@alignOf(T) <= page_align);
    const bytes = posix.mmap(
        null,
        mapped_len(T),
        posix.PROT.READ | posix.PROT.WRITE,
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return error.OutOfMemory;
    return @ptrCast(bytes.ptr);
}

pub fn destroy(comptime T: type, ptr: *T) void {
    posix.munmap(bytes_of(T, ptr));
}

/// Make every page of `ptr.*` resident and writable now, without changing
/// what it holds. Blocks for as long as the kernel needs to hand out the
/// pages; safe while other threads use the object.
pub fn populate(comptime T: type, ptr: *T) void {
    const bytes = bytes_of(T, ptr);
    // Linux 5.14 and later: one call, no trap per page.
    const MADV_POPULATE_WRITE = 23;
    if (linux.E.init(linux.madvise(bytes.ptr, bytes.len, MADV_POPULATE_WRITE)) == .SUCCESS) return;
    // Older kernels: write to every page. Adding zero writes without
    // changing the value, and as an atomic it does not race with a thread
    // that writes the same byte.
    const step = std.heap.pageSize();
    var offset: usize = 0;
    while (offset < bytes.len) : (offset += step) {
        _ = @atomicRmw(u8, &bytes[offset], .Add, 0, .monotonic);
    }
}

/// Bytes of `ptr.*` that are resident (for tests and diagnostics).
pub fn resident_bytes(comptime T: type, ptr: *T) usize {
    const bytes = bytes_of(T, ptr);
    const step = std.heap.pageSize();
    var map: [512]u8 = undefined;
    var resident: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk = @min(bytes.len - offset, map.len * step);
        const pages = (chunk + step - 1) / step;
        if (linux.E.init(linux.mincore(bytes.ptr + offset, chunk, &map)) != .SUCCESS) return 0;
        for (map[0..pages]) |flags| resident += (flags & 1) * step;
        offset += chunk;
    }
    return resident;
}

// ── Tests ────────────────────────────────────────────────────────────

const Probe = struct {
    head: u64,
    body: [3 * 1024 * 1024]u8,
    tail: u64,
};

test "zero_pages: a new object is zero and holds what is written to it" {
    const probe = try create(Probe);
    defer destroy(Probe, probe);
    try std.testing.expectEqual(@as(u64, 0), probe.head);
    try std.testing.expectEqual(@as(u64, 0), probe.tail);
    try std.testing.expect(std.mem.allEqual(u8, &probe.body, 0));
    probe.head = 7;
    probe.body[1_000_000] = 9;
    probe.tail = 11;
    try std.testing.expectEqual(@as(u64, 7), probe.head);
    try std.testing.expectEqual(@as(u8, 9), probe.body[1_000_000]);
    try std.testing.expectEqual(@as(u64, 11), probe.tail);
}

test "zero_pages: only touched pages are resident until populate" {
    const probe = try create(Probe);
    defer destroy(Probe, probe);
    probe.head = 1;
    probe.body[2_000_000] = 2;
    const page = std.heap.pageSize();
    const before = resident_bytes(Probe, probe);
    // Two pages were written; the kernel may map a few around them.
    try std.testing.expect(before >= 2 * page);
    try std.testing.expect(before < @sizeOf(Probe) / 4);

    populate(Probe, probe);
    try std.testing.expect(resident_bytes(Probe, probe) >= @sizeOf(Probe));
    // Nothing changed.
    try std.testing.expectEqual(@as(u64, 1), probe.head);
    try std.testing.expectEqual(@as(u8, 2), probe.body[2_000_000]);
    try std.testing.expectEqual(probe.body.len - 1, std.mem.count(u8, &probe.body, &.{0}));
}
