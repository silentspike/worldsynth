const std = @import("std");
const builtin = @import("builtin");

// ── SPSC Ring Buffer (WP-022) ─────────────────────────────────────────
// Single-Producer Single-Consumer lock-free ring buffer.
// Generic comptime type with atomic head/tail for thread-safe,
// zero-allocation data passing between audio and worker threads.
//
// Usage:
//   var ring: RingBuffer(u64, 1024) = .{};
//   _ = ring.write(42);       // producer
//   const val = ring.read();  // consumer → 42

/// Lock-free SPSC ring buffer. SIZE must be a power of 2.
/// Usable capacity is SIZE - 1 (one slot reserved for full detection).
pub fn RingBuffer(comptime T: type, comptime SIZE: usize) type {
    comptime {
        if (SIZE == 0 or (SIZE & (SIZE - 1)) != 0)
            @compileError("SIZE must be a power of 2");
        if (SIZE < 2)
            @compileError("SIZE must be at least 2");
    }
    return struct {
        const Self = @This();
        const MASK: usize = SIZE - 1;

        buffer: [SIZE]T = undefined,
        head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        /// Write an item to the ring buffer (producer side).
        /// Returns true on success, false if the buffer is full.
        pub inline fn write(self: *Self, item: T) bool {
            const t = self.tail.load(.monotonic);
            const next = (t + 1) & MASK;
            if (next == self.head.load(.acquire)) return false; // full
            self.buffer[t] = item;
            self.tail.store(next, .release);
            return true;
        }

        /// Read an item from the ring buffer (consumer side).
        /// Returns the item, or null if the buffer is empty.
        pub inline fn read(self: *Self) ?T {
            const h = self.head.load(.monotonic);
            if (h == self.tail.load(.acquire)) return null; // empty
            const item = self.buffer[h];
            self.head.store((h + 1) & MASK, .release);
            return item;
        }

        /// Number of items currently in the buffer.
        pub inline fn len(self: *const Self) usize {
            const t = self.tail.load(.monotonic);
            const h = self.head.load(.monotonic);
            return (t -% h) & MASK;
        }

        /// Usable capacity (SIZE - 1, one slot reserved for full detection).
        pub inline fn capacity(_: *const Self) usize {
            return SIZE - 1;
        }
    };
}

// ── Tests ─────────────────────────────────────────────────────────────

test "AC-1: write then read returns same value" {
    var ring: RingBuffer(u64, 16) = .{};
    try std.testing.expect(ring.write(42));
    try std.testing.expectEqual(@as(?u64, 42), ring.read());
}

test "AC-1: write then read multiple values in order" {
    var ring: RingBuffer(u32, 8) = .{};
    for (0..5) |i| {
        try std.testing.expect(ring.write(@intCast(i * 10)));
    }
    for (0..5) |i| {
        try std.testing.expectEqual(@as(?u32, @intCast(i * 10)), ring.read());
    }
}

test "AC-2: full buffer rejects write" {
    var ring: RingBuffer(u64, 4) = .{}; // capacity = 3
    try std.testing.expect(ring.write(1));
    try std.testing.expect(ring.write(2));
    try std.testing.expect(ring.write(3));
    // Buffer full (3 items = SIZE - 1)
    try std.testing.expect(!ring.write(4));
    try std.testing.expectEqual(@as(usize, 3), ring.len());
}

test "AC-3: read on empty buffer returns null" {
    var ring: RingBuffer(u64, 16) = .{};
    try std.testing.expectEqual(@as(?u64, null), ring.read());
}

test "wraparound: indices wrap correctly" {
    var ring: RingBuffer(u64, 4) = .{}; // capacity = 3
    // Fill and drain multiple times to force wraparound
    for (0..20) |cycle| {
        for (0..3) |i| {
            try std.testing.expect(ring.write(cycle * 100 + i));
        }
        for (0..3) |i| {
            try std.testing.expectEqual(@as(?u64, cycle * 100 + i), ring.read());
        }
    }
}

test "len and capacity" {
    var ring: RingBuffer(u64, 8) = .{};
    try std.testing.expectEqual(@as(usize, 7), ring.capacity());
    try std.testing.expectEqual(@as(usize, 0), ring.len());
    _ = ring.write(1);
    _ = ring.write(2);
    try std.testing.expectEqual(@as(usize, 2), ring.len());
    _ = ring.read();
    try std.testing.expectEqual(@as(usize, 1), ring.len());
}

test "struct type: works with non-trivial payloads" {
    const Event = struct { note: u8, velocity: u8 };
    var ring: RingBuffer(Event, 16) = .{};
    try std.testing.expect(ring.write(.{ .note = 60, .velocity = 127 }));
    const item = ring.read().?;
    try std.testing.expectEqual(@as(u8, 60), item.note);
    try std.testing.expectEqual(@as(u8, 127), item.velocity);
}

test "AC-N2: no heap — sizeOf is compile-time known" {
    const Ring = RingBuffer(u64, 1024);
    // sizeOf must be comptime-known (no hidden pointers/allocators)
    const size = @sizeOf(Ring);
    // buffer: 1024 * 8 = 8192, head: 8, tail: 8 → ~8208 bytes
    try std.testing.expect(size > 0);
    try std.testing.expect(size <= 1024 * @sizeOf(u64) + 128); // buffer + atomics + padding
    // Verify no allocator field exists — struct has exactly 3 fields
    const fields = @typeInfo(Ring).@"struct".fields;
    try std.testing.expectEqual(@as(usize, 3), fields.len);
}

test "AC-N1: multi-thread producer/consumer — no data loss" {
    const ITEMS: usize = if (benchmark_enforced) 1_000_000 else 250_000;
    var ring: RingBuffer(u64, 4096) = .{};

    // Producer thread
    const producer = try std.Thread.spawn(.{}, struct {
        fn run(r: *RingBuffer(u64, 4096)) void {
            for (0..ITEMS) |i| {
                while (!r.write(i)) {
                    std.atomic.spinLoopHint();
                }
            }
        }
    }.run, .{&ring});

    // Consumer: read all items, verify order
    var received: u64 = 0;
    while (received < ITEMS) {
        if (ring.read()) |val| {
            if (val != received) {
                std.debug.print("\n  [SPSC] Data race detected: expected {d}, got {d}\n", .{ received, val });
                @panic("AC-N1 FAIL: data race");
            }
            received += 1;
        } else {
            std.atomic.spinLoopHint();
        }
    }

    producer.join();
    try std.testing.expectEqual(@as(u64, ITEMS), received);
}

// ── Benchmarks ────────────────────────────────────────────────────────

const benchmark_enforced = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

test "benchmark: write/read uncontended u64" {
    var ring: RingBuffer(u64, 4096) = .{};

    // Warmup
    for (0..10000) |i| {
        _ = ring.write(i);
        _ = ring.read();
    }

    const runs = 5;
    var write_times: [runs]u64 = undefined;
    var read_times: [runs]u64 = undefined;

    for (&write_times, &read_times) |*wt, *rt| {
        const ops: usize = if (benchmark_enforced) 100_000 else 30_000;
        // Write benchmark
        var tw = try std.time.Timer.start();
        for (0..ops) |i| {
            _ = ring.write(i);
        }
        wt.* = tw.read();

        // Read benchmark
        var tr = try std.time.Timer.start();
        for (0..ops) |_| {
            _ = ring.read();
        }
        rt.* = tr.read();
        std.mem.doNotOptimizeAway(&ring);
    }

    std.mem.sortUnstable(u64, &write_times, {}, std.sort.asc(u64));
    std.mem.sortUnstable(u64, &read_times, {}, std.sort.asc(u64));
    const w_median_ns: f64 = @as(f64, @floatFromInt(write_times[runs / 2])) / 100000.0;
    const r_median_ns: f64 = @as(f64, @floatFromInt(read_times[runs / 2])) / 100000.0;

    const threshold: f64 = if (@import("builtin").mode == .Debug) 200.0 else 20.0;

    std.debug.print("\n  [WP-022] write uncontended u64 — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns/op\n", .{w_median_ns});
    std.debug.print("  [WP-022] read uncontended u64 — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns/op\n", .{r_median_ns});
    std.debug.print("    Threshold: < {d:.0}ns/op\n", .{threshold});

    try std.testing.expect(w_median_ns < threshold);
    try std.testing.expect(r_median_ns < threshold);
}

// ── The buffer as the log uses it (#525) ──────────────────────────────
// The writer (the audio thread) writes a burst of entries a period and
// never waits: what does not fit is dropped and counted. The reader (the
// IO thread) drains what is there now and then (logging.zig, `drain`).
// The benchmarks used to let both sides spin on each other: on cores the
// host shares with other guests the two threads ran by turns, and the
// measurement was one buffer filling per time slice of the scheduler
// (~6 ms, whatever the size of the buffer: 23 us an entry at 256, 365 ns at
// 16384), not the buffer. The full debug run failed on it every time.

/// Entries a period, and the work of the period that does not touch the
/// buffer: 400 entries a millisecond, a tenth of 4096 between two drains,
/// so that a reader woken a few milliseconds late on a busy host drops
/// nothing (at 32 a period the build server dropped 42 %: more than any
/// log of the audio thread writes, by far).
const LOG_BURST: usize = 8;
const LOG_PERIOD_WORK_NS: u64 = 20 * std.time.ns_per_us;
/// How often the reader drains.
const LOG_DRAIN_EVERY_NS: u64 = std.time.ns_per_ms;

const LoggedLoad = struct {
    /// The writer's time for its writes only, per entry written.
    write_ns: f64,
    written: usize,
    dropped: usize,
    received: usize,
    in_order: bool,

    /// Writes a second, as the audio thread sees them.
    fn m_ops(self: LoggedLoad) f64 {
        return 1_000.0 / self.write_ns;
    }
};

/// `items` entries through a buffer of SIZE as the log uses it. `fill` puts
/// the number of an entry into it, `number` reads it back.
fn runLogged(
    comptime T: type,
    comptime SIZE: usize,
    items: usize,
    comptime fill: fn (*T, usize) void,
    comptime number: fn (*const T) usize,
) !LoggedLoad {
    const Ring = RingBuffer(T, SIZE);
    const ring = try std.testing.allocator.create(Ring);
    defer std.testing.allocator.destroy(ring);
    ring.* = .{};
    var done = std.atomic.Value(bool).init(false);
    const Reading = struct { received: usize = 0, in_order: bool = true };
    var reading: Reading = .{};

    const reader = try std.Thread.spawn(.{}, struct {
        fn run(r: *Ring, finished: *std.atomic.Value(bool), out: *Reading) void {
            var last: ?usize = null;
            while (true) {
                // Seen before the drain: whatever was written before it is there.
                const stop = finished.load(.acquire);
                while (r.read()) |entry| {
                    const n = number(&entry);
                    if (last) |l| {
                        if (n <= l) out.in_order = false;
                    }
                    last = n;
                    out.received += 1;
                }
                if (stop) break;
                std.Thread.sleep(LOG_DRAIN_EVERY_NS);
            }
        }
    }.run, .{ ring, &done, &reading });

    var dropped: usize = 0;
    var write_ns: u64 = 0;
    var i: usize = 0;
    var entry: T = undefined;
    while (i < items) {
        var timer = try std.time.Timer.start();
        const end = @min(items, i + LOG_BURST);
        while (i < end) : (i += 1) {
            fill(&entry, i);
            if (!ring.write(entry)) dropped += 1;
        }
        write_ns += timer.read();
        // The rest of the period: work that does not touch the buffer.
        var work = try std.time.Timer.start();
        while (work.read() < LOG_PERIOD_WORK_NS) std.atomic.spinLoopHint();
    }
    done.store(true, .release);
    reader.join();
    return .{
        .write_ns = @as(f64, @floatFromInt(write_ns)) / @as(f64, @floatFromInt(items)),
        .written = items,
        .dropped = dropped,
        .received = reading.received,
        .in_order = reading.in_order,
    };
}

fn fillU64(entry: *u64, n: usize) void {
    entry.* = n;
}
fn numberU64(entry: *const u64) usize {
    return @intCast(entry.*);
}
fn fillFloats(comptime N: usize) fn (*[N]f32, usize) void {
    return struct {
        fn f(entry: *[N]f32, n: usize) void {
            entry[0] = @floatFromInt(n);
        }
    }.f;
}
fn numberFloats(comptime N: usize) fn (*const [N]f32) usize {
    return struct {
        fn f(entry: *const [N]f32) usize {
            return @intFromFloat(entry[0]);
        }
    }.f;
}

test "benchmark: throughput 2 threads, written without waiting and drained as the log does (#525)" {
    const ITEMS: usize = if (benchmark_enforced) 1_000_000 else 200_000;
    const load = try runLogged(u64, 4096, ITEMS, fillU64, numberU64);
    // Nothing lost but what was dropped, nothing out of order.
    try std.testing.expectEqual(load.written, load.received + load.dropped);
    try std.testing.expect(load.in_order);

    const threshold_m: f64 = if (@import("builtin").mode == .Debug) 0.35 else 0.5;
    std.debug.print("\n  [WP-022] throughput 2 threads, {d} u64 entries, buffer=4096, {d} a burst, drained every {d} us\n", .{ ITEMS, LOG_BURST, LOG_DRAIN_EVERY_NS / 1000 });
    std.debug.print("    writer {d:.1}M writes/s ({d:.1}ns a write), dropped {d} ({d:.2} %)\n", .{
        load.m_ops(),
        load.write_ns,
        load.dropped,
        100.0 * @as(f64, @floatFromInt(load.dropped)) / @as(f64, @floatFromInt(ITEMS)),
    });
    std.debug.print("    Threshold: > {d:.2}M writes/s\n", .{threshold_m});
    try std.testing.expect(load.m_ops() > threshold_m);
}

test "benchmark: buffer size scaling, written without waiting and drained as the log does (#525)" {
    const ITEMS: usize = if (benchmark_enforced) 500_000 else 100_000;
    std.debug.print("\n  [WP-022] Buffer size scaling (2 threads, {d} u64 entries, {d} a burst, drained every {d} us)\n", .{ ITEMS, LOG_BURST, LOG_DRAIN_EVERY_NS / 1000 });
    std.debug.print("    | Buffer | M writes/s | ns/write | dropped |\n", .{});
    std.debug.print("    |--------|------------|----------|---------|\n", .{});
    inline for (.{ 256, 1024, 4096, 16384 }) |buf_size| {
        const load = try runLogged(u64, buf_size, ITEMS, fillU64, numberU64);
        try std.testing.expectEqual(load.written, load.received + load.dropped);
        try std.testing.expect(load.in_order);
        std.debug.print("    | {d:6} | {d:10.1} | {d:8.1} | {d:6.2}% |\n", .{
            buf_size,
            load.m_ops(),
            load.write_ns,
            100.0 * @as(f64, @floatFromInt(load.dropped)) / @as(f64, @floatFromInt(ITEMS)),
        });
    }
}

test "benchmark: payload size scaling, written without waiting and drained as the log does (#525)" {
    std.debug.print("\n  [WP-022] Payload size scaling (2 threads, {d} a burst, drained every {d} us)\n", .{ LOG_BURST, LOG_DRAIN_EVERY_NS / 1000 });
    std.debug.print("    | Payload  | Bytes | M writes/s | dropped |\n", .{});
    std.debug.print("    |----------|-------|------------|---------|\n", .{});
    {
        const ITEMS: usize = if (benchmark_enforced) 500_000 else 100_000;
        const load = try runLogged(u64, 4096, ITEMS, fillU64, numberU64);
        try std.testing.expectEqual(load.written, load.received + load.dropped);
        std.debug.print("    | u64      |     8 | {d:10.1} | {d:6.2}% |\n", .{ load.m_ops(), 100.0 * @as(f64, @floatFromInt(load.dropped)) / @as(f64, @floatFromInt(ITEMS)) });
    }
    {
        const ITEMS: usize = if (benchmark_enforced) 100_000 else 20_000;
        const load = try runLogged([128]f32, 256, ITEMS, fillFloats(128), numberFloats(128));
        try std.testing.expectEqual(load.written, load.received + load.dropped);
        std.debug.print("    | [128]f32 |   512 | {d:10.1} | {d:6.2}% |\n", .{ load.m_ops(), 100.0 * @as(f64, @floatFromInt(load.dropped)) / @as(f64, @floatFromInt(ITEMS)) });
    }
    {
        const ITEMS: usize = if (benchmark_enforced) 50_000 else 10_000;
        const load = try runLogged([512]f32, 64, ITEMS, fillFloats(512), numberFloats(512));
        try std.testing.expectEqual(load.written, load.received + load.dropped);
        std.debug.print("    | [512]f32 |  2048 | {d:10.1} | {d:6.2}% |\n", .{ load.m_ops(), 100.0 * @as(f64, @floatFromInt(load.dropped)) / @as(f64, @floatFromInt(ITEMS)) });
    }
}
