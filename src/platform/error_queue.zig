const std = @import("std");
const builtin = @import("builtin");

// ── SPSC Lock-free Error Queue (WP-091) ──────────────────────────────
// Audio-Thread pushes error entries, IO-Thread pops and logs.
// ZERO allocation, ZERO blocking. Full queue → drop (audio must never block).
// Same SPSC semantics as ring_buffer.zig but specialized for AudioError.

// ── Audio-Thread Error Codes ─────────────────────────────────────────

pub const AudioError = enum(u8) {
    nan_detected,
    inf_detected,
    buffer_underrun,
    gpu_timeout,
    worker_timeout,
    rt_setup_degraded,
};

pub const ErrorEntry = struct {
    code: AudioError,
    timestamp: u64 = 0,
    detail: u16 = 0,
};

// ── Error Queue ──────────────────────────────────────────────────────

pub const CAPACITY: u32 = 256;

pub const ErrorQueue = struct {
    buffer: [CAPACITY]ErrorEntry = undefined,
    write_pos: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    read_pos: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Push an error entry from the audio thread.
    /// If the queue is full, the entry is silently dropped — audio must NEVER block.
    pub fn push(self: *ErrorQueue, entry: ErrorEntry) void {
        const w = self.write_pos.load(.acquire);
        const next: u32 = (w +% 1) % CAPACITY;
        // Full → drop (never block in audio thread)
        if (next == self.read_pos.load(.acquire)) return;
        self.buffer[w] = entry;
        self.write_pos.store(next, .release);
    }

    /// Pop one error entry from the IO thread side.
    /// Returns null if empty.
    pub fn pop(self: *ErrorQueue) ?ErrorEntry {
        const r = self.read_pos.load(.acquire);
        if (r == self.write_pos.load(.acquire)) return null;
        const entry = self.buffer[r];
        const next: u32 = (r +% 1) % CAPACITY;
        self.read_pos.store(next, .release);
        return entry;
    }

    /// Drain up to `out.len` entries into the provided buffer.
    /// Returns number of entries drained.
    pub fn drain(self: *ErrorQueue, out: []ErrorEntry) u32 {
        var count: u32 = 0;
        for (out) |*slot| {
            if (self.pop()) |entry| {
                slot.* = entry;
                count += 1;
            } else break;
        }
        return count;
    }

    /// Return number of entries currently in the queue.
    pub fn len(self: *const ErrorQueue) u32 {
        const w = self.write_pos.load(.acquire);
        const r = self.read_pos.load(.acquire);
        if (w >= r) return w - r;
        return CAPACITY -% r +% w;
    }
};

/// What a reader tells of the reports: a fault that stays is one report a
/// block, hundreds a second, and each went to the log and to every client.
/// The first of a kind is told at once, those after it added up and told
/// once a second. One thread, the reader's.
pub const Digest = struct {
    pub const INTERVAL_MS: i64 = 1000;
    const KINDS = std.enums.values(AudioError).len;
    /// `reports` of one kind since the last time it was told; `detail`, their sum.
    pub const Sum = struct { code: AudioError, reports: u32 = 0, detail: u64 = 0 };

    reports: [KINDS]u32 = [_]u32{0} ** KINDS,
    detail: [KINDS]u64 = [_]u64{0} ** KINDS,
    told_ms: [KINDS]?i64 = [_]?i64{null} ** KINDS,

    pub fn add(self: *Digest, entry: ErrorEntry) void {
        const k = @intFromEnum(entry.code);
        self.reports[k] +|= 1;
        self.detail[k] +|= entry.detail;
    }

    /// The next sum to tell at `now_ms`, or null. Call until null.
    pub fn due(self: *Digest, now_ms: i64) ?Sum {
        for (&self.reports, &self.detail, &self.told_ms, 0..) |*reports, *detail, *told, k| {
            if (reports.* == 0) continue;
            if (told.*) |t| {
                if (now_ms -| t < INTERVAL_MS) continue;
            }
            const sum = Sum{ .code = @enumFromInt(k), .reports = reports.*, .detail = detail.* };
            reports.* = 0;
            detail.* = 0;
            told.* = now_ms;
            return sum;
        }
        return null;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "audio errors: a fault that stays is told at once and then once a second, nothing lost from the sum" {
    var digest = Digest{};
    var told: u32 = 0;
    var reports: u64 = 0;
    var detail: u64 = 0;
    // Three seconds and a tick of a NaN in each block: 16 reports every 50 ms.
    var now: i64 = 5_000;
    while (now <= 8_000) : (now += 50) {
        for (0..16) |_| digest.add(.{ .code = .nan_detected, .detail = 3 });
        while (digest.due(now)) |sum| {
            if (told == 0) try std.testing.expectEqual(@as(i64, 5_000), now);
            try std.testing.expectEqual(AudioError.nan_detected, sum.code);
            told += 1;
            reports += sum.reports;
            detail += sum.detail;
        }
    }
    try std.testing.expectEqual(@as(u32, 4), told);
    try std.testing.expectEqual(@as(u64, 61 * 16), reports);
    try std.testing.expectEqual(@as(u64, 61 * 16 * 3), detail);
    // Another kind does not wait for the first one's second.
    digest.add(.{ .code = .buffer_underrun });
    try std.testing.expectEqual(AudioError.buffer_underrun, digest.due(8_000).?.code);
    try std.testing.expect(digest.due(8_000) == null);
    // The fault ends within a second: what came since it was last told
    // waits for the second's end and is told then, with nothing new coming.
    for (0..5) |_| digest.add(.{ .code = .nan_detected, .detail = 3 });
    now = 8_050;
    while (now < 9_000) : (now += 50) try std.testing.expect(digest.due(now) == null);
    const rest = digest.due(now).?;
    try std.testing.expectEqual(AudioError.nan_detected, rest.code);
    try std.testing.expectEqual(@as(u32, 5), rest.reports);
    try std.testing.expectEqual(@as(u64, 15), rest.detail);
    try std.testing.expect(digest.due(now + 5_000) == null);
}

test "AC-3: push/pop FIFO order" {
    var q: ErrorQueue = .{};

    q.push(.{ .code = .nan_detected, .timestamp = 100, .detail = 1 });
    q.push(.{ .code = .gpu_timeout, .timestamp = 200, .detail = 2 });
    q.push(.{ .code = .buffer_underrun, .timestamp = 300, .detail = 3 });

    const e1 = q.pop().?;
    try std.testing.expectEqual(AudioError.nan_detected, e1.code);
    try std.testing.expectEqual(@as(u64, 100), e1.timestamp);
    try std.testing.expectEqual(@as(u16, 1), e1.detail);

    const e2 = q.pop().?;
    try std.testing.expectEqual(AudioError.gpu_timeout, e2.code);

    const e3 = q.pop().?;
    try std.testing.expectEqual(AudioError.buffer_underrun, e3.code);

    // Empty
    try std.testing.expectEqual(@as(?ErrorEntry, null), q.pop());
}

test "AC-3: full queue drops new entries" {
    var q: ErrorQueue = .{};

    // Fill to capacity (CAPACITY - 1 usable slots in ring buffer)
    for (0..CAPACITY - 1) |i| {
        q.push(.{ .code = .nan_detected, .detail = @intCast(i) });
    }

    try std.testing.expectEqual(@as(u32, CAPACITY - 1), q.len());

    // This should be silently dropped
    q.push(.{ .code = .gpu_timeout, .detail = 999 });
    try std.testing.expectEqual(@as(u32, CAPACITY - 1), q.len());

    // First entry should still be the original
    const first = q.pop().?;
    try std.testing.expectEqual(@as(u16, 0), first.detail);
}

test "drain returns correct count" {
    var q: ErrorQueue = .{};
    q.push(.{ .code = .nan_detected });
    q.push(.{ .code = .inf_detected });
    q.push(.{ .code = .gpu_timeout });

    var buf: [8]ErrorEntry = undefined;
    const count = q.drain(&buf);
    try std.testing.expectEqual(@as(u32, 3), count);
    try std.testing.expectEqual(AudioError.nan_detected, buf[0].code);
    try std.testing.expectEqual(AudioError.inf_detected, buf[1].code);
    try std.testing.expectEqual(AudioError.gpu_timeout, buf[2].code);

    // Queue should be empty now
    try std.testing.expectEqual(@as(u32, 0), q.len());
}

test "empty pop returns null" {
    var q: ErrorQueue = .{};
    try std.testing.expectEqual(@as(?ErrorEntry, null), q.pop());
}

test "AC-N2: no allocator in error_queue" {
    // Compile-time proof: ErrorQueue has no Allocator field
    try std.testing.expect(!@hasField(ErrorQueue, "allocator"));
    // ErrorEntry is trivially copyable (no pointers, no slices)
    // 16 bytes due to u64 alignment padding (code:u8 + pad + detail:u16 + pad + timestamp:u64)
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ErrorEntry));
}

test "wrap-around works correctly" {
    var q: ErrorQueue = .{};

    // Push and pop many times to force wrap-around
    for (0..CAPACITY * 3) |i| {
        q.push(.{ .code = .nan_detected, .detail = @intCast(i % 65536) });
        const e = q.pop().?;
        try std.testing.expectEqual(@as(u16, @intCast(i % 65536)), e.detail);
    }

    try std.testing.expectEqual(@as(u32, 0), q.len());
}

// ── Benchmarks ───────────────────────────────────────────────────────

test "benchmark: error queue push latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var q: ErrorQueue = .{};
    const entry: ErrorEntry = .{ .code = .nan_detected, .timestamp = 42, .detail = 1 };

    const warmup: usize = if (strict) 5000 else 500;
    for (0..warmup) |_| {
        q.push(entry);
        _ = q.pop();
    }

    const iterations: u64 = if (strict) 1_000_000 else 10_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        q.push(entry);
        _ = q.pop();
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 100_000 else 50;
    const pass = ns < budget;
    std.debug.print("\n[WP-091] error queue push+pop: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: error queue drain 64 entries" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var q: ErrorQueue = .{};

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| {
        for (0..64) |i| q.push(.{ .code = .nan_detected, .detail = @intCast(i) });
        var buf: [64]ErrorEntry = undefined;
        _ = q.drain(&buf);
    }

    const iterations: u64 = if (strict) 200_000 else 2_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        for (0..64) |i| q.push(.{ .code = .nan_detected, .detail = @intCast(i) });
        var buf: [64]ErrorEntry = undefined;
        std.mem.doNotOptimizeAway(q.drain(&buf));
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 500_000 else 2000;
    const pass = ns < budget;
    std.debug.print("\n[WP-091] drain 64 entries: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}
