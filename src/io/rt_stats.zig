//! Timing statistics of the audio thread.
//!
//! The engine used to keep the last and the largest block time only. That
//! does not show whether a setting is safe: at 32 frames per period one run
//! in five had 20 blocks over the period, the others none. This keeps
//!
//! - a histogram of how long a period took, from the wake to its last write
//!   (quarter-octave buckets; a wake that catches up several periods counts
//!   once, with the time of one), and
//! - how much audio was still queued in the device when the thread came
//!   back to refill it. That is the margin against an underrun; zero means
//!   the device ran dry.
//!
//! The audio thread only does atomic adds here.

const std = @import("std");

pub const BUCKETS_PER_OCTAVE: usize = 4;
pub const OCTAVES: usize = 15; // 1 us up to 32.8 ms
/// Bucket 0 holds everything below 1 us, the last one everything above the range.
pub const DURATION_BUCKETS: usize = OCTAVES * BUCKETS_PER_OCTAVE + 1;

/// Queued audio when the thread refills, in eighths of a period:
/// [0,1) [1,2) [2,4) [4,6) [6,8) [8,16) and 16 or more.
pub const QUEUE_BUCKETS: usize = 7;

pub var duration_hist: [DURATION_BUCKETS]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** DURATION_BUCKETS;
pub var queue_hist: [QUEUE_BUCKETS]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** QUEUE_BUCKETS;
/// The times in `duration_hist`: one a wake, so fewer than the periods when
/// the thread had to catch up.
pub var callbacks = std.atomic.Value(u64).init(0);
/// How late the audio thread woke after a period became free (#543): the
/// time from the device's pointer update to the thread running, in the
/// buckets of the durations. Before this nothing measured it; the block
/// times start when the thread already runs.
pub var wake_hist: [DURATION_BUCKETS]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** DURATION_BUCKETS;
pub var wakes_timed = std.atomic.Value(u64).init(0);
/// Wakes whose stamp was older than the whole buffer: not of this wake, so
/// not counted in the lateness (#543). Non-zero means the stamps are off.
pub var wakes_stale = std.atomic.Value(u64).init(0);
/// How far past the period the driver moved the pointer at once, at most
/// (frames): USB moves it a URB at a time.
pub var max_beyond_frames = std.atomic.Value(u32).init(0);
/// What the measurement of the wake costs the audio thread (#543 AC-B1).
pub var wake_probes = std.atomic.Value(u64).init(0);
pub var wake_probe_total_ns = std.atomic.Value(u64).init(0);
pub var wake_probe_max_ns = std.atomic.Value(u64).init(0);
pub var max_wake_ns = std.atomic.Value(u64).init(0);
pub var max_ns = std.atomic.Value(u64).init(0);
pub var wakeups = std.atomic.Value(u64).init(0);
pub var min_queue_frames = std.atomic.Value(u32).init(std.math.maxInt(u32));
pub var period_frames = std.atomic.Value(u32).init(0);

// ── The whole period ───────────────────────────────────────────
// What the audio thread works for one period, from its wake (or the start of
// the server's callback) to the end of the period's writes, without the wait
// for the device: the device's loop measures it and books it here. The
// standalone sets the sink to its bookkeeping (CPU figure, longest period,
// late periods) before the audio starts.

/// `frames` is all that was written since the wake, `period` the frames of one
/// period: a wake that catches up writes several.
pub var period_sink: ?*const fn (ns: u64, frames: u64, period: u64, rate: u64) void = null;

pub inline fn periodDone(ns: u64, frames: u64, period: u64, rate: u64) void {
    if (period_sink) |sink| sink(ns, frames, period, rate);
}

/// The monotonic clock in ns (0: it failed). `std.posix.clock_gettime`
/// goes through the vDSO; `std.os.linux.clock_gettime` is a system call
/// when linked with libc.
pub fn nowNs() u64 {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch return 0;
    if (ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

// ── Outliers ─────────────────────────────────────────────────────────
// A block that takes several times as long as usual either computed slowly
// (clock throttled, caches cold) or did not run (preempted, blocked). The
// thread's own CPU time tells the two apart. Reading it costs two system
// calls per callback, so it is off unless a measurement asks for it.

pub var detail = std.atomic.Value(bool).init(false);
/// Callbacks at least this long are kept as outliers.
pub var outlier_threshold_ns = std.atomic.Value(u64).init(500_000);
pub const OUTLIER_SLOTS: usize = 8;
pub var outlier_count = std.atomic.Value(u32).init(0);
pub var outlier_wall_ns: [OUTLIER_SLOTS]std.atomic.Value(u64) = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)} ** OUTLIER_SLOTS;
pub var outlier_cpu_ns: [OUTLIER_SLOTS]std.atomic.Value(u64) = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)} ** OUTLIER_SLOTS;

/// CPU time the calling thread has used, in nanoseconds (0 if unavailable).
pub inline fn threadCpuNs() u64 {
    const ts = std.posix.clock_gettime(.THREAD_CPUTIME_ID) catch return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Audio thread, detail mode: a callback took `wall_ns` and used `cpu_ns` of CPU time.
pub inline fn recordOutlier(wall_ns: u64, cpu_ns: u64) void {
    if (wall_ns < outlier_threshold_ns.load(.monotonic)) return;
    const slot = outlier_count.fetchAdd(1, .monotonic) % OUTLIER_SLOTS;
    outlier_wall_ns[slot].store(wall_ns, .monotonic);
    outlier_cpu_ns[slot].store(cpu_ns, .monotonic);
}

/// Bucket of a duration: quarter octaves of its length in microseconds.
pub fn durationBucket(ns: u64) usize {
    const us = ns / 1000;
    if (us == 0) return 0;
    const octave: usize = 63 - @as(usize, @clz(us));
    if (octave >= OCTAVES) return DURATION_BUCKETS - 1;
    // The quarter comes from the nanoseconds: taken from whole
    // microseconds, 1 us had one bucket and 2 to 3 us had two, and their
    // durations lay above the upper edge of the bucket they were counted in.
    const base_ns: u64 = @as(u64, 1000) << @intCast(octave);
    const quarter: usize = @intCast(((ns - base_ns) * BUCKETS_PER_OCTAVE) / base_ns);
    return 1 + octave * BUCKETS_PER_OCTAVE + quarter;
}

/// Upper edge of a duration bucket in nanoseconds (exclusive).
pub fn durationBucketUpperNs(bucket: usize) u64 {
    if (bucket == 0) return 1000;
    const octave = (bucket - 1) / BUCKETS_PER_OCTAVE;
    const quarter = (bucket - 1) % BUCKETS_PER_OCTAVE;
    const base_us: u64 = @as(u64, 1) << @intCast(octave);
    return (base_us * 1000 * (BUCKETS_PER_OCTAVE + quarter + 1)) / BUCKETS_PER_OCTAVE;
}

pub fn queueBucket(queued_frames: u32, period: u32) usize {
    if (period == 0) return QUEUE_BUCKETS - 1;
    const eighths = @as(u64, queued_frames) * 8 / period;
    return if (eighths < 1) 0 else if (eighths < 2) 1 else if (eighths < 4) 2 else if (eighths < 6) 3 else if (eighths < 8) 4 else if (eighths < 16) 5 else 6;
}

/// Audio thread: one callback took `ns`.
pub inline fn recordDuration(ns: u64) void {
    _ = duration_hist[durationBucket(ns)].fetchAdd(1, .monotonic);
    _ = callbacks.fetchAdd(1, .monotonic);
    if (ns > max_ns.load(.monotonic)) max_ns.store(ns, .monotonic);
}

/// Audio thread: it is about to refill the device and `queued_frames` are
/// still waiting to be played.
pub inline fn recordQueue(queued_frames: u32, period: u32) void {
    _ = queue_hist[queueBucket(queued_frames, period)].fetchAdd(1, .monotonic);
    _ = wakeups.fetchAdd(1, .monotonic);
    if (queued_frames < min_queue_frames.load(.monotonic)) min_queue_frames.store(queued_frames, .monotonic);
    period_frames.store(period, .monotonic);
}

/// Audio thread: it woke `ns` after the device made a period free.
pub inline fn recordWake(ns: u64) void {
    _ = wake_hist[durationBucket(ns)].fetchAdd(1, .monotonic);
    _ = wakes_timed.fetchAdd(1, .monotonic);
    if (ns > max_wake_ns.load(.monotonic)) max_wake_ns.store(ns, .monotonic);
}

/// Audio thread: the stamp of the device pointer was not of this wake.
pub inline fn recordStaleWake() void {
    _ = wakes_stale.fetchAdd(1, .monotonic);
}

/// Audio thread: the driver had moved the pointer `frames` past the period.
pub inline fn recordPointerBeyond(frames: u32) void {
    if (frames > max_beyond_frames.load(.monotonic)) max_beyond_frames.store(frames, .monotonic);
}

/// Audio thread: the measurement of a wake took `ns`.
pub inline fn recordWakeProbe(ns: u64) void {
    _ = wake_probes.fetchAdd(1, .monotonic);
    _ = wake_probe_total_ns.fetchAdd(ns, .monotonic);
    if (ns > wake_probe_max_ns.load(.monotonic)) wake_probe_max_ns.store(ns, .monotonic);
}

/// Start a new measurement (control thread).
pub fn reset() void {
    for (&wake_hist) |*b| b.store(0, .release);
    wakes_timed.store(0, .release);
    wakes_stale.store(0, .release);
    max_beyond_frames.store(0, .release);
    wake_probes.store(0, .release);
    wake_probe_total_ns.store(0, .release);
    wake_probe_max_ns.store(0, .release);
    max_wake_ns.store(0, .release);
    for (&duration_hist) |*b| b.store(0, .release);
    for (&queue_hist) |*b| b.store(0, .release);
    callbacks.store(0, .release);
    max_ns.store(0, .release);
    wakeups.store(0, .release);
    min_queue_frames.store(std.math.maxInt(u32), .release);
    outlier_count.store(0, .release);
    for (&outlier_wall_ns) |*v| v.store(0, .release);
    for (&outlier_cpu_ns) |*v| v.store(0, .release);
}

/// `{"type":"rt_stats",...}` with the bucket counts. The edges follow from
/// `durationBucketUpperNs` and the list at `QUEUE_BUCKETS`.
pub fn formatJson(buf: []u8) usize {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();
    const min_queue = min_queue_frames.load(.acquire);
    w.print("{{\"type\":\"rt_stats\",\"callbacks\":{d},\"max_us\":{d},\"wakeups\":{d},\"period_frames\":{d},\"min_queue_frames\":{d},\"duration_counts\":[", .{
        callbacks.load(.acquire),
        max_ns.load(.acquire) / 1000,
        wakeups.load(.acquire),
        period_frames.load(.acquire),
        if (min_queue == std.math.maxInt(u32)) @as(i64, -1) else @as(i64, min_queue),
    }) catch return 0;
    for (&duration_hist, 0..) |*b, i| {
        w.print("{s}{d}", .{ if (i == 0) "" else ",", b.load(.acquire) }) catch return 0;
    }
    w.writeAll("],\"queue_counts\":[") catch return 0;
    for (&queue_hist, 0..) |*b, i| {
        w.print("{s}{d}", .{ if (i == 0) "" else ",", b.load(.acquire) }) catch return 0;
    }
    w.print("],\"wakes_timed\":{d},\"wake_max_us\":{d},\"wake_counts\":[", .{ wakes_timed.load(.acquire), max_wake_ns.load(.acquire) / 1000 }) catch return 0;
    for (&wake_hist, 0..) |*b, i| {
        w.print("{s}{d}", .{ if (i == 0) "" else ",", b.load(.acquire) }) catch return 0;
    }
    // The most recent outliers as [wall_us, cpu_us] pairs (detail mode only).
    const outliers = outlier_count.load(.acquire);
    const probes = wake_probes.load(.acquire);
    w.print("],\"wakes_stale\":{d},\"wake_beyond_max_frames\":{d},\"wake_probe_mean_ns\":{d},\"wake_probe_max_ns\":{d}", .{
        wakes_stale.load(.acquire),
        max_beyond_frames.load(.acquire),
        if (probes == 0) 0 else wake_probe_total_ns.load(.acquire) / probes,
        wake_probe_max_ns.load(.acquire),
    }) catch return 0;
    w.print(",\"detail\":{},\"outliers\":{d},\"outlier_wall_cpu_us\":[", .{ detail.load(.acquire), outliers }) catch return 0;
    const shown = @min(outliers, OUTLIER_SLOTS);
    for (0..shown) |i| {
        w.print("{s}[{d},{d}]", .{
            if (i == 0) "" else ",",
            outlier_wall_ns[i].load(.acquire) / 1000,
            outlier_cpu_ns[i].load(.acquire) / 1000,
        }) catch return 0;
    }
    w.writeAll("]}") catch return 0;
    return stream.pos;
}

// ── Tests ────────────────────────────────────────────────────────────

test "rt_stats: duration buckets are quarter octaves of microseconds [serial]" {
    try std.testing.expectEqual(@as(usize, 0), durationBucket(999));
    try std.testing.expectEqual(@as(usize, 1), durationBucket(1_000));
    try std.testing.expectEqual(@as(usize, 1), durationBucket(1_249));
    try std.testing.expectEqual(@as(usize, 2), durationBucket(1_250));
    try std.testing.expectEqual(@as(usize, 4), durationBucket(1_999));
    try std.testing.expectEqual(@as(usize, 5), durationBucket(2_000));
    // 512..1023 us is octave 9: 512, 640, 768, 896.
    const base = 1 + 9 * BUCKETS_PER_OCTAVE;
    try std.testing.expectEqual(base, durationBucket(512_000));
    try std.testing.expectEqual(base, durationBucket(639_000));
    try std.testing.expectEqual(base + 1, durationBucket(667_000)); // one period at 32 frames
    try std.testing.expectEqual(base + 3, durationBucket(1_023_000));
    try std.testing.expectEqual(base + 4, durationBucket(1_024_000));
    try std.testing.expectEqual(DURATION_BUCKETS - 1, durationBucket(5_000_000_000));

    try std.testing.expectEqual(@as(u64, 1_000), durationBucketUpperNs(0));
    try std.testing.expectEqual(@as(u64, 640_000), durationBucketUpperNs(base));
    try std.testing.expectEqual(@as(u64, 768_000), durationBucketUpperNs(base + 1));
    // Every duration lies below the upper edge of its bucket and not below the edge before.
    var ns: u64 = 1_000;
    while (ns < 30_000_000) : (ns += ns / 7 + 13) {
        const b = durationBucket(ns);
        try std.testing.expect(ns < durationBucketUpperNs(b));
        if (b > 1) try std.testing.expect(ns >= durationBucketUpperNs(b - 1));
    }
}

test "rt_stats: queue buckets and the minimum [serial]" {
    try std.testing.expectEqual(@as(usize, 0), queueBucket(0, 32));
    try std.testing.expectEqual(@as(usize, 0), queueBucket(3, 32));
    try std.testing.expectEqual(@as(usize, 1), queueBucket(4, 32));
    try std.testing.expectEqual(@as(usize, 2), queueBucket(8, 32));
    try std.testing.expectEqual(@as(usize, 4), queueBucket(31, 32));
    try std.testing.expectEqual(@as(usize, 5), queueBucket(32, 32));
    try std.testing.expectEqual(@as(usize, 6), queueBucket(64, 32));

    reset();
    recordQueue(64, 32);
    recordQueue(20, 32);
    recordQueue(48, 32);
    recordDuration(150_000);
    recordDuration(700_000);
    try std.testing.expectEqual(@as(u32, 20), min_queue_frames.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), wakeups.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), callbacks.load(.acquire));
    try std.testing.expectEqual(@as(u64, 700_000), max_ns.load(.acquire));

    var buf: [1024]u8 = undefined;
    const len = formatJson(&buf);
    const json = buf[0..len];
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"type\":\"rt_stats\",\"callbacks\":2,\"max_us\":700,\"wakeups\":3,\"period_frames\":32,\"min_queue_frames\":20,"));
    // The wake histogram (#543) stands between the queue and the details.
    try std.testing.expect(std.mem.indexOf(u8, json, "\"queue_counts\":[0,0,0,1,0,1,1],\"wakes_timed\":") != null);
    try std.testing.expect(std.mem.endsWith(u8, json, "\"detail\":false,\"outliers\":0,\"outlier_wall_cpu_us\":[]}"));

    // Outliers: only callbacks over the threshold are kept, with their CPU time.
    recordOutlier(200_000, 190_000);
    recordOutlier(1_300_000, 150_000);
    try std.testing.expectEqual(@as(u32, 1), outlier_count.load(.acquire));
    const with_outlier = buf[0..formatJson(&buf)];
    try std.testing.expect(std.mem.endsWith(u8, with_outlier, "\"outliers\":1,\"outlier_wall_cpu_us\":[[1300,150]]}"));
    try std.testing.expect(threadCpuNs() > 0);

    reset();
    const empty = buf[0..formatJson(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"min_queue_frames\":-1") != null);
}

test "rt_stats: the lateness of the wake is counted in the buckets of the durations and shown (#543) [serial]" {
    reset();
    recordWake(30_000);
    recordWake(30_000);
    recordWake(230_000);
    recordStaleWake();
    recordPointerBeyond(48);
    recordPointerBeyond(20);
    recordWakeProbe(300);
    recordWakeProbe(500);
    try std.testing.expectEqual(@as(u64, 3), wakes_timed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 230_000), max_wake_ns.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), wake_hist[durationBucket(30_000)].load(.acquire));
    var buf: [4096]u8 = undefined;
    const json = buf[0..formatJson(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, json, "\"wakes_timed\":3,\"wake_max_us\":230,\"wake_counts\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "],\"wakes_stale\":1,\"wake_beyond_max_frames\":48,\"wake_probe_mean_ns\":400,\"wake_probe_max_ns\":500,\"detail\":") != null);
    reset();
    try std.testing.expectEqual(@as(u64, 0), wakes_timed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), wakes_stale.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), max_beyond_frames.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), wake_probes.load(.acquire));
}
