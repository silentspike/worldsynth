const std = @import("std");
const queue_mod = @import("../platform/midi_inbox.zig");

// ── MIDI at its sample (#537) ──────────────────────────────────────────
// The standalone handed every MIDI message to the engine at the start of a
// block: a note sounded up to a period after the one it came in, and
// jittered by as much (2.7 ms at 128 frames, 0.7 ms at 32). Now every
// message is stamped when it comes, and the audio thread lays the messages
// of the period before into its block at the same distance from the start,
// one period later: the latency is a whole period and the same for every
// note. JACK says itself where in its cycle a message lies; that sample
// is taken as it is.

/// A message as it waits for the audio thread: when it came, or where in
/// the next block it lies when the driver says so (JACK).
pub const Timed = struct {
    bytes: [3]u8,
    /// CLOCK_MONOTONIC, ns.
    t_ns: i64 = 0,
    /// The sample of the next block, or NO_SAMPLE.
    at: u32 = NO_SAMPLE,
};

pub const NO_SAMPLE: u32 = std.math.maxInt(u32);

/// A message and the sample of the block it is to be handed over at.
pub const Placed = struct {
    bytes: [3]u8,
    at: u32,
};

/// CLOCK_MONOTONIC in ns: the clock of the stamps of ALSA too.
///
/// Through std.posix, which calls libc's clock_gettime and with it the
/// vDSO. std.os.linux.clock_gettime finds the vDSO through Zig's own
/// startup code; in a binary linked with libc that never runs, the lookup
/// comes back empty and every call was a system call (Zig 0.15:
/// std/os/linux.zig getauxval reads elf_aux_maybe, which only start.zig's
/// posixCallMainAndExit sets). The audio thread reads the clock every period.
pub fn nowNs() i64 {
    const ts = std.posix.clock_gettime(.MONOTONIC) catch return 0;
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

// The moment the period about to be rendered became free to write, as the
// driver measured it (ALSA: snd_pcm_htimestamp), for the next block only.
// Written and read by the audio thread.
var anchor_ns: i64 = 0;
var anchor_fresh: bool = false;

/// The driver: the period it is about to have rendered became free at
/// `ns` (CLOCK_MONOTONIC).
pub fn setAnchor(ns: i64) void {
    anchor_ns = ns;
    anchor_fresh = true;
}

/// The anchor of the block about to be rendered: the driver's, or now.
pub fn takeAnchor() i64 {
    if (anchor_fresh) {
        anchor_fresh = false;
        return anchor_ns;
    }
    return nowNs();
}

/// The sample of a block of `n` at `rate` at which a message that came at
/// `t_ns` is handed over, the block standing for the period that ended at
/// `anchor`: one period later than it came. Null when it came after the
/// anchor: it belongs to the next block. Earlier than the period before
/// (after an overrun), at the start.
pub fn offsetOf(t_ns: i64, anchor: i64, n: u32, rate: f64) ?u32 {
    if (t_ns >= anchor) return null;
    const period_ns: f64 = @as(f64, @floatFromInt(n)) * std.time.ns_per_s / rate;
    const since: f64 = @as(f64, @floatFromInt(t_ns - anchor)) + period_ns;
    if (since <= 0.0) return 0;
    const sample: f64 = @floor(since * rate / std.time.ns_per_s);
    return @intFromFloat(@min(sample, @as(f64, @floatFromInt(n - 1))));
}

/// The messages of a block: those held from the block before, then the
/// queue, each at its sample, in the order of their samples (messages of
/// the same sample in the order they came). What belongs to a later block
/// stays in `held`. Returns how many went into `out`.
pub fn collect(
    comptime Queue: type,
    queue: *Queue,
    held: *Held,
    anchor: i64,
    n: u32,
    rate: f64,
    out: []Placed,
) usize {
    var count: usize = 0;
    var keep: usize = 0;
    // Held first: they came before anything now in the queue. What does
    // not fit into this block stays held, in its order.
    for (held.items[0..held.len]) |m| {
        if (count < out.len) {
            if (place(m, anchor, n, rate)) |at| {
                insert(out, &count, .{ .bytes = m.bytes, .at = at });
                continue;
            }
        }
        held.items[keep] = m;
        keep += 1;
    }
    held.len = keep;
    while (count < out.len) {
        const m = queue.pop() orelse break;
        if (place(m, anchor, n, rate)) |at| {
            insert(out, &count, .{ .bytes = m.bytes, .at = at });
        } else if (held.len < held.items.len) {
            held.items[held.len] = m;
            held.len += 1;
        } else {
            // No room to hold it back: at the end of this block rather than lost.
            insert(out, &count, .{ .bytes = m.bytes, .at = n - 1 });
        }
    }
    return count;
}

/// Messages held back for the next block.
pub fn HeldOf(comptime size: usize) type {
    return struct {
        items: [size]Timed = undefined,
        len: usize = 0,
    };
}
pub const Held = HeldOf(256);

fn place(m: Timed, anchor: i64, n: u32, rate: f64) ?u32 {
    if (m.at != NO_SAMPLE) return @min(m.at, n - 1);
    return offsetOf(m.t_ns, anchor, n, rate);
}

/// Insertion into `out[0..count]` after every message of the same or an
/// earlier sample: stable, and the messages of a block are few.
fn insert(out: []Placed, count: *usize, p: Placed) void {
    var i = count.*;
    while (i > 0 and out[i - 1].at > p.at) : (i -= 1) out[i] = out[i - 1];
    out[i] = p;
    count.* += 1;
}

/// Renders `n` samples through `ctx.process(from, len)` in pieces of at
/// most `max_chunk`, handing each message to `ctx.handle(bytes)` before
/// the sample it lies at.
pub fn render(ctx: anytype, placed: []const Placed, n: u32, max_chunk: u32) void {
    var pos: u32 = 0;
    var next: usize = 0;
    while (pos < n) {
        while (next < placed.len and placed[next].at <= pos) : (next += 1) ctx.handle(placed[next].bytes);
        const until: u32 = if (next < placed.len) placed[next].at else n;
        const len = @min(max_chunk, until - pos);
        ctx.process(pos, len);
        pos += len;
    }
    // Nothing lies at n or beyond (offsetOf and place keep below n).
    while (next < placed.len) : (next += 1) ctx.handle(placed[next].bytes);
}

// ── Tests ─────────────────────────────────────────────────────────────

const RATE: f64 = 48000.0;
const N: u32 = 128;
const PERIOD_NS: i64 = 2_666_667; // 128 at 48 kHz, rounded up

/// The middle of sample k of the period that ended at `anchor` (ns).
fn in_sample(anchor: i64, k: u32) i64 {
    const period: f64 = @as(f64, @floatFromInt(N)) * 1e9 / RATE;
    const at: f64 = (@as(f64, @floatFromInt(k)) + 0.5) * 1e9 / RATE - period;
    return anchor + @as(i64, @intFromFloat(@round(at)));
}

test "midi timing: a message lies in the block where it came in the period before, one period later (#537)" {
    const anchor: i64 = 1_000_000_000;
    const start = anchor - PERIOD_NS;
    // A message in the middle of sample k of the period before lies at k.
    for ([_]u32{ 0, 1, 50, 127 }) |k| {
        try std.testing.expectEqual(@as(?u32, k), offsetOf(in_sample(anchor, k), anchor, N, RATE));
    }
    // Earlier than the period before (an overrun): at the start.
    try std.testing.expectEqual(@as(?u32, 0), offsetOf(start - 5_000_000, anchor, N, RATE));
    // At or after the anchor: the next block's.
    try std.testing.expectEqual(@as(?u32, null), offsetOf(anchor, anchor, N, RATE));
    try std.testing.expectEqual(@as(?u32, null), offsetOf(anchor + 10, anchor, N, RATE));
}

test "midi timing: collect orders by sample, holds what comes after the anchor, takes JACK's sample as it is (#537)" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    const anchor: i64 = 1_000_000_000;
    // Pushed out of order by two writers: 90, then 10, then 10 again.
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = in_sample(anchor, 90) }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 62, 100 }, .t_ns = in_sample(anchor, 10) }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 64, 100 }, .t_ns = in_sample(anchor, 10) }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x80, 60, 0 }, .t_ns = anchor + 1000 })); // after the anchor
    try std.testing.expect(q.push(.{ .bytes = .{ 0xB0, 64, 127 }, .at = 33 })); // JACK
    var out: [16]Placed = undefined;
    const count = collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqual(@as(u32, 10), out[0].at);
    try std.testing.expectEqual(@as(u8, 62), out[0].bytes[1]);
    try std.testing.expectEqual(@as(u32, 10), out[1].at);
    try std.testing.expectEqual(@as(u8, 64), out[1].bytes[1]);
    try std.testing.expectEqual(@as(u32, 33), out[2].at);
    try std.testing.expectEqual(@as(u32, 90), out[3].at);
    try std.testing.expectEqual(@as(usize, 1), held.len);
    // The next block: the held note-off lies where it came.
    const count2 = collect(@TypeOf(q), &q, &held, anchor + PERIOD_NS, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 1), count2);
    try std.testing.expectEqual(@as(u8, 0x80), out[0].bytes[0]);
    try std.testing.expect(out[0].at <= 1);
    try std.testing.expectEqual(@as(usize, 0), held.len);
}

test "midi timing: what does not fit into a block stays held, nothing is lost (#537)" {
    var q: queue_mod.BoundedQueue(Timed, 4) = .{};
    var held: Held = .{};
    const anchor: i64 = 1_000_000_000;
    for (0..5) |k| {
        held.items[k] = .{ .bytes = .{ 0x90, @intCast(60 + k), 100 }, .t_ns = anchor - 1000 };
    }
    held.len = 5;
    var out: [3]Placed = undefined;
    try std.testing.expectEqual(@as(usize, 3), collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out));
    try std.testing.expectEqual(@as(usize, 2), held.len);
    try std.testing.expectEqual(@as(u8, 63), held.items[0].bytes[1]);
    try std.testing.expectEqual(@as(u8, 64), held.items[1].bytes[1]);
}

test "midi timing: render hands every message over before its sample, in pieces of at most a block (#537)" {
    const Log = struct {
        calls: [32][3]u32 = undefined, // kind (0 process, 1 handle), from/note, len
        len: usize = 0,
        fn process(self: *@This(), from: u32, len: u32) void {
            self.calls[self.len] = .{ 0, from, len };
            self.len += 1;
        }
        fn handle(self: *@This(), bytes: [3]u8) void {
            self.calls[self.len] = .{ 1, bytes[1], 0 };
            self.len += 1;
        }
    };
    var log: Log = .{};
    const placed = [_]Placed{
        .{ .bytes = .{ 0x90, 1, 1 }, .at = 0 },
        .{ .bytes = .{ 0x90, 2, 1 }, .at = 50 },
        .{ .bytes = .{ 0x90, 3, 1 }, .at = 50 },
        .{ .bytes = .{ 0x90, 4, 1 }, .at = 255 },
    };
    render(&log, &placed, 256, 128);
    const want = [_][3]u32{
        .{ 1, 1, 0 },    .{ 0, 0, 50 },   .{ 1, 2, 0 }, .{ 1, 3, 0 },
        .{ 0, 50, 128 }, .{ 0, 178, 77 }, .{ 1, 4, 0 }, .{ 0, 255, 1 },
    };
    try std.testing.expectEqual(want.len, log.len);
    for (want, log.calls[0..log.len]) |w, c| try std.testing.expectEqual(w, c);
}
