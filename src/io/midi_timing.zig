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
    /// A message of a plan (the WebSocket's notes_plan), or 0: its number
    /// and its distance in samples from the plan's first message.
    plan: u32 = 0,
    plan_at: u32 = 0,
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
///
/// One plan plays at a time: what still waits of an older one ends when a
/// newer one comes, and on a panic (`retire`).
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
            if (place(m, held, anchor, n, rate)) |at| {
                insert(out, &count, .{ .bytes = m.bytes, .at = at });
                continue;
            }
        }
        held.items[keep] = m;
        keep += 1;
    }
    held.len = keep;
    // A plan that comes when another ended begins in the next block, after
    // the last note-off of the one that ended.
    var ended = false;
    var next_block: u32 = 0;
    while (count < out.len) {
        const m = queue.pop() orelse break;
        if (m.plan != 0) {
            if (newerPlan(m.plan, held.newest)) {
                ended = retire(held, out, &count, n, null) or ended;
                if (ended) next_block = m.plan;
                held.newest = m.plan;
            }
            // Of a plan that has ended: two clients at once, or a panic while its last messages were still to come.
            const over = m.plan != held.newest or (m.plan == held.stopped and held.stopped_channels & bit(m.bytes[0] & 0x0F) != 0);
            if (over and isNoteOn(m.bytes)) continue;
        } else if (panicOn(m.bytes)) |channel| {
            ended = retire(held, out, &count, n, channel) or ended;
            // A panic comes as one message for each channel.
            if (held.stopped != held.newest) held.stopped_channels = 0;
            held.stopped = held.newest;
            held.stopped_channels |= bit(channel);
        }
        // `retire` may have filled the block; it made as much room in `held`.
        const waits = count == out.len or (m.plan != 0 and m.plan == next_block);
        if (if (waits) null else place(m, held, anchor, n, rate)) |at| {
            insert(out, &count, .{ .bytes = m.bytes, .at = at });
        } else if (held.len < held.items.len) {
            held.items[held.len] = m;
            held.len += 1;
        } else if (count < out.len) {
            // No room to hold it back: at the end of this block rather than lost.
            insert(out, &count, .{ .bytes = m.bytes, .at = n - 1 });
        }
    }
    held.block_abs += n;
    return count;
}

fn bit(channel: u8) u16 {
    return @as(u16, 1) << @as(u4, @intCast(channel & 0x0F));
}

fn isNoteOn(bytes: [3]u8) bool {
    return bytes[0] & 0xF0 == 0x90 and bytes[2] > 0;
}

/// The channel of an All Sound Off (CC 120) or All Notes Off (CC 123).
fn panicOn(bytes: [3]u8) ?u8 {
    return if (bytes[0] & 0xF0 == 0xB0 and (bytes[1] == 120 or bytes[1] == 123)) bytes[0] & 0x0F else null;
}

/// Ends the plans that wait in `held`; `channel`: those on it, null all.
/// Their note-ons are dropped. Two broken-off takes of 128 messages filled
/// the list, whatever came then was played at once, and after a panic the
/// rest of a plan went on sounding. A note-off may belong to a note that
/// sounds, or that began earlier in this block: it goes to the end of it,
/// or to the start of the next when this one is full. Whether anything
/// waited.
fn retire(held: anytype, out: []Placed, count: *usize, n: u32, channel: ?u8) bool {
    var keep: usize = 0;
    var ended = false;
    for (held.items[0..held.len]) |m| {
        if (m.plan != 0 and (channel == null or m.bytes[0] & 0x0F == channel.?)) {
            ended = true;
            if (isNoteOn(m.bytes)) continue;
            if (count.* < out.len) {
                insert(out, count, .{ .bytes = m.bytes, .at = n - 1 });
            } else {
                held.items[keep] = .{ .bytes = m.bytes, .at = 0 };
                keep += 1;
            }
            continue;
        }
        held.items[keep] = m;
        keep += 1;
    }
    held.len = keep;
    return ended;
}

/// Messages held back for the next block.
pub fn HeldOf(comptime size: usize) type {
    return struct {
        items: [size]Timed = undefined,
        len: usize = 0,
        /// The samples rendered before this block (collect counts them).
        block_abs: u64 = 0,
        /// The plan whose first message has been placed, and the sample
        /// (counted as block_abs) it was placed at.
        plan: u32 = 0,
        plan_base: u64 = 0,
        /// The newest plan anything has come of.
        newest: u32 = 0,
        /// The plan a panic ended, and on which channels, a bit for each.
        stopped: u32 = 0,
        stopped_channels: u16 = 0,
    };
}
pub const Held = HeldOf(256);

// A plan's messages lie at whole samples from its first one. By
// their times alone each lay against the anchor of its own block, and the
// anchor is when the block is rendered: under load a callback comes late
// by up to a period, and a later note of the plan moved by as much in one
// take and not in the next (two takes of a comb pluck parted 102 samples
// before its second note). The first message is placed by its time, as
// any; the others at its sample plus their distance.
fn place(m: Timed, held: anytype, anchor: i64, n: u32, rate: f64) ?u32 {
    if (m.at != NO_SAMPLE) return @min(m.at, n - 1);
    if (m.plan != 0) {
        if (m.plan == held.plan) {
            const abs = held.plan_base + m.plan_at;
            // Behind this block only when it could not be handed over in
            // its own (the block was full): at the start, not lost.
            if (abs < held.block_abs) return 0;
            const in_block = abs - held.block_abs;
            return if (in_block < n) @intCast(in_block) else null;
        }
        if (newerPlan(m.plan, held.plan)) {
            const at = offsetOf(m.t_ns, anchor, n, rate) orelse return null;
            held.plan = m.plan;
            // Its first message has plan_at 0 (the plan comes sorted).
            held.plan_base = (held.block_abs + at) -| m.plan_at;
            return at;
        }
        // A message of an older plan, still held: by its time.
    }
    return offsetOf(m.t_ns, anchor, n, rate);
}

/// Plans are numbered upward from 1 (wrapping): `a` came after `b`.
fn newerPlan(a: u32, b: u32) bool {
    if (b == 0) return true;
    return a != b and (a -% b) < 0x8000_0000;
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

test "midi timing: a plan's messages keep their distance in samples, whenever the blocks come" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    var out: [16]Placed = undefined;
    const anchor0: i64 = 1_000_000_000;
    const first_ns = in_sample(anchor0, 10);
    // The second message 300 samples after the first: block 2, sample 54.
    const second_ns = first_ns + @as(i64, @intFromFloat(@round(300.0 * 1e9 / RATE)));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = first_ns, .plan = 1, .plan_at = 0 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 64, 100 }, .t_ns = second_ns, .plan = 1, .plan_at = 300 }));
    // Block 0 on time: the first message at its sample.
    var count = collect(@TypeOf(q), &q, &held, anchor0, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 10), out[0].at);
    // Block 1 on time: nothing.
    count = collect(@TypeOf(q), &q, &held, anchor0 + PERIOD_NS, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 0), count);
    // Block 2 rendered 0.9 ms late: by its time the second message would lie
    // 43 samples early (at 11); in the plan it lies at 54.
    const late = anchor0 + 2 * PERIOD_NS + 900_000;
    try std.testing.expectEqual(@as(?u32, 11), offsetOf(second_ns, late, N, RATE));
    count = collect(@TypeOf(q), &q, &held, late, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 54), out[0].at);
    try std.testing.expectEqual(@as(usize, 0), held.len);
}

test "midi timing: a newer plan ends the older one, which leaves no note sounding and cuts none of the new" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    var out: [16]Placed = undefined;
    const anchor: i64 = 1_000_000_000;
    // Plan 1: 60 sounds from this block on, its end and another note wait.
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = in_sample(anchor, 5), .plan = 1 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x80, 60, 0 }, .t_ns = anchor + 50_000_000, .plan = 1, .plan_at = 2400 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 64, 100 }, .t_ns = anchor + 60_000_000, .plan = 1, .plan_at = 2880 }));
    _ = collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 2), held.len);
    // Plan 2 plays 60 too. The old one's note-off goes out first, its note-on never.
    const anchor1 = anchor + PERIOD_NS;
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 90 }, .t_ns = in_sample(anchor1, 20), .plan = 2 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x80, 60, 0 }, .t_ns = in_sample(anchor1, 120), .plan = 2, .plan_at = 100 }));
    var count = collect(@TypeOf(q), &q, &held, anchor1, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(Placed{ .bytes = .{ 0x80, 60, 0 }, .at = N - 1 }, out[0]);
    count = collect(@TypeOf(q), &q, &held, anchor1 + PERIOD_NS, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual([3]u8{ 0x90, 60, 90 }, out[0].bytes);
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, out[1].bytes);
    try std.testing.expectEqual(@as(u32, 100), out[1].at - out[0].at);
    try std.testing.expectEqual(@as(usize, 0), held.len);
    // What another client still sends of plan 1 begins no note.
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 65, 100 }, .t_ns = in_sample(anchor1 + 2 * PERIOD_NS, 7), .plan = 1, .plan_at = 3000 }));
    try std.testing.expectEqual(@as(usize, 0), collect(@TypeOf(q), &q, &held, anchor1 + 2 * PERIOD_NS, N, RATE, &out));
}

test "midi timing: an older plan's note-offs that fill the block leave the rest for the next, before the new plan" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    // One place more than collect is given: nothing may be written there.
    var room: [4]Placed = undefined;
    const untouched: Placed = .{ .bytes = .{ 1, 2, 3 }, .at = 77 };
    const anchor: i64 = 1_000_000_000;
    for ([_]usize{ 2, 3, 5 }) |waiting| {
        held = .{};
        room[3] = untouched;
        for (0..waiting) |k| try std.testing.expect(q.push(.{ .bytes = .{ 0x80, @intCast(60 + k), 0 }, .t_ns = anchor + std.time.ns_per_s, .plan = 1, .plan_at = 48_000 }));
        try std.testing.expectEqual(@as(usize, 0), collect(@TypeOf(q), &q, &held, anchor, N, RATE, room[0..3]));
        try std.testing.expectEqual(waiting, held.len);
        try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = anchor - 1000, .plan = 2 }));
        var sent: [8][3]u8 = undefined;
        var count: usize = 0;
        for (0..4) |_| {
            const got = collect(@TypeOf(q), &q, &held, anchor, N, RATE, room[0..3]);
            try std.testing.expect(got <= 3);
            for (room[0..got]) |one| {
                sent[count] = one.bytes;
                count += 1;
            }
        }
        try std.testing.expectEqual(untouched, room[3]);
        // Every note-off once, then the new plan's note.
        try std.testing.expectEqual(waiting + 1, count);
        for (sent[0..waiting], 0..) |bytes, k| try std.testing.expectEqual([3]u8{ 0x80, @intCast(60 + k), 0 }, bytes);
        try std.testing.expectEqual([3]u8{ 0x90, 60, 100 }, sent[waiting]);
        try std.testing.expectEqual(@as(usize, 0), held.len);
    }
}

test "midi timing: what comes of a plan after the panic that ended it begins no note" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    var out: [16]Placed = undefined;
    const anchor: i64 = 1_000_000_000;
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = in_sample(anchor, 5), .plan = 1 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0xB0, 120, 0 }, .t_ns = in_sample(anchor, 6) }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 64, 100 }, .t_ns = in_sample(anchor, 9), .plan = 1, .plan_at = 4 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x80, 60, 0 }, .t_ns = in_sample(anchor, 12), .plan = 1, .plan_at = 7 }));
    try std.testing.expectEqual(@as(usize, 3), collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out));
    try std.testing.expectEqual([3]u8{ 0x90, 60, 100 }, out[0].bytes);
    try std.testing.expectEqual([3]u8{ 0xB0, 120, 0 }, out[1].bytes);
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, out[2].bytes);
}

test "midi timing: a panic on every channel stops a plan on each of them, and not the next plan" {
    var q: queue_mod.BoundedQueue(Timed, 64) = .{};
    var held: Held = .{};
    var out: [64]Placed = undefined;
    const anchor: i64 = 1_000_000_000;
    try std.testing.expect(q.push(.{ .bytes = .{ 0x93, 60, 100 }, .t_ns = in_sample(anchor, 1), .plan = 1 }));
    for (0..16) |channel| try std.testing.expect(q.push(.{ .bytes = .{ 0xB0 | @as(u8, @intCast(channel)), 120, 0 }, .t_ns = in_sample(anchor, 6) }));
    // The rest of the plan, on a channel in the middle and on the last one.
    try std.testing.expect(q.push(.{ .bytes = .{ 0x93, 64, 100 }, .t_ns = in_sample(anchor, 9), .plan = 1, .plan_at = 8 }));
    try std.testing.expect(q.push(.{ .bytes = .{ 0x9F, 65, 100 }, .t_ns = in_sample(anchor, 9), .plan = 1, .plan_at = 8 }));
    try std.testing.expectEqual(@as(usize, 17), collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out));
    for (out[1..17]) |one| try std.testing.expectEqual(@as(u8, 0xB0), one.bytes[0] & 0xF0);
    // A plan begun after the panic plays on the same channels.
    const next: i64 = anchor + 2_666_667; // one block of 128 at 48 kHz later
    try std.testing.expect(q.push(.{ .bytes = .{ 0x93, 67, 100 }, .t_ns = in_sample(next, 12), .plan = 2 }));
    try std.testing.expectEqual(@as(usize, 1), collect(@TypeOf(q), &q, &held, next, N, RATE, &out));
    try std.testing.expectEqual([3]u8{ 0x93, 67, 100 }, out[0].bytes);
}

test "midi timing: plans broken off one after the other do not fill the list, and a message after them waits its time" {
    var q: queue_mod.BoundedQueue(Timed, 256) = .{};
    var held: Held = .{};
    var out: [256]Placed = undefined;
    const anchor: i64 = 1_000_000_000;
    for (1..5) |plan| {
        for (0..128) |k| try std.testing.expect(q.push(.{
            .bytes = .{ 0x90, @intCast(k), 100 },
            .t_ns = anchor + std.time.ns_per_s,
            .plan = @intCast(plan),
            .plan_at = @intCast(k),
        }));
        try std.testing.expectEqual(@as(usize, 0), collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out));
    }
    try std.testing.expectEqual(@as(usize, 128), held.len);
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = anchor + 1000 }));
    try std.testing.expectEqual(@as(usize, 0), collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out));
}

test "midi timing: a panic ends what waits of a plan on its channel, and the plan after it plays" {
    for ([_]u8{ 120, 123 }) |controller| {
        var q: queue_mod.BoundedQueue(Timed, 16) = .{};
        var held: Held = .{};
        var out: [16]Placed = undefined;
        const anchor: i64 = 1_000_000_000;
        try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = in_sample(anchor, 5), .plan = 1 }));
        try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 64, 100 }, .t_ns = anchor + 60_000_000, .plan = 1, .plan_at = 2880 }));
        _ = collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out);
        // On another channel it is none of the plan's.
        const anchor1 = anchor + PERIOD_NS;
        try std.testing.expect(q.push(.{ .bytes = .{ 0xB3, controller, 0 }, .t_ns = in_sample(anchor1, 1) }));
        _ = collect(@TypeOf(q), &q, &held, anchor1, N, RATE, &out);
        try std.testing.expectEqual(@as(usize, 1), held.len);
        const anchor2 = anchor1 + PERIOD_NS;
        try std.testing.expect(q.push(.{ .bytes = .{ 0xB0, controller, 0 }, .t_ns = in_sample(anchor2, 1) }));
        try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 67, 100 }, .t_ns = in_sample(anchor2, 9), .plan = 2 }));
        try std.testing.expectEqual(@as(usize, 1), collect(@TypeOf(q), &q, &held, anchor2, N, RATE, &out));
        try std.testing.expectEqual(@as(usize, 1), collect(@TypeOf(q), &q, &held, anchor2 + PERIOD_NS, N, RATE, &out));
        try std.testing.expectEqual(@as(u8, 67), out[0].bytes[1]);
        try std.testing.expectEqual(@as(usize, 0), held.len);
    }
}

test "midi timing: a newer plan is placed by its own first message, an older one's message by its time" {
    var q: queue_mod.BoundedQueue(Timed, 16) = .{};
    var held: Held = .{};
    var out: [16]Placed = undefined;
    const anchor: i64 = 1_000_000_000;
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 60, 100 }, .t_ns = in_sample(anchor, 5), .plan = 7 }));
    _ = collect(@TypeOf(q), &q, &held, anchor, N, RATE, &out);
    try std.testing.expectEqual(@as(u32, 7), held.plan);
    try std.testing.expectEqual(@as(u64, 5), held.plan_base);
    // The next plan, 8, starts at sample 20 of block 1: a base of its own.
    const anchor1 = anchor + PERIOD_NS;
    try std.testing.expect(q.push(.{ .bytes = .{ 0x90, 62, 100 }, .t_ns = in_sample(anchor1, 20), .plan = 8 }));
    // A late message of plan 7 (older): by its time, sample 30; the base stays 8's.
    try std.testing.expect(q.push(.{ .bytes = .{ 0x80, 60, 0 }, .t_ns = in_sample(anchor1, 30), .plan = 7, .plan_at = 900 }));
    const count = collect(@TypeOf(q), &q, &held, anchor1, N, RATE, &out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, 20), out[0].at);
    try std.testing.expectEqual(@as(u32, 30), out[1].at);
    try std.testing.expectEqual(@as(u32, 8), held.plan);
    try std.testing.expectEqual(@as(u64, N + 20), held.plan_base);
    // Without a plan nothing changed: plan 0 by its time (the tests above).
    try std.testing.expect(newerPlan(1, 0));
    try std.testing.expect(newerPlan(1, 0xFFFF_FFFF));
    try std.testing.expect(!newerPlan(5, 6));
}
