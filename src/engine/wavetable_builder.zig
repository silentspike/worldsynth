const std = @import("std");
const builtin = @import("builtin");
const rt = @import("../io/rt.zig");
const param = @import("param.zig");
const optimal_transport = @import("optimal_transport.zig");
const wavetable = @import("../dsp/engines/wavetable.zig");
const genome = @import("genome.zig");

// ── The user's own wavetable (WP-497) ───────────────────────────────
// The key frames of the user's wavetable are parameters (param.WT_USER_BASE:
// a sine series for each key frame). This builds the table from them: the
// key frames laid on one another and the frames of their transport between
// (optimal_transport.fill_wavetable), 45 ms of work that does not belong in
// the audio thread. The audio thread hands the key frames to a worker thread
// when they have changed (`ask`: a copy behind a sequence count, no lock);
// the worker builds, and the audio thread takes the finished table at the
// start of a block and blends from the one it was reading.
//
// Two tables take turns. The worker writes only into the one the audio
// thread does not read: the audio thread says which table it reads and
// which it still blends from.
//
// (The worker does not read the parameter snapshot itself: `read_snapshot`
// keeps one slot from being overwritten, and that slot belongs to the audio
// thread.)

pub const KEYS = param.WT_USER_KEYS;
pub const HARMONICS = param.WT_USER_HARMONICS;

/// What a table is built from: how many key frames, and their sine series.
pub const Source = struct {
    count: u8 = 0,
    harmonics: [KEYS][HARMONICS]f32 = [_][HARMONICS]f32{[_]f32{0.0} ** HARMONICS} ** KEYS,

    pub fn from(snap: *const param.ParamSnapshot) Source {
        var source: Source = .{};
        const count = snap.values[@intFromEnum(param.ParamID.wt_user_keys)];
        source.count = if (count == count) @intFromFloat(std.math.clamp(@round(count), 1.0, @as(f64, KEYS))) else 1;
        for (0..KEYS) |key| {
            for (0..HARMONICS) |n| {
                const value = snap.values[param.WT_USER_BASE + key * HARMONICS + n];
                source.harmonics[key][n] = if (value == value) @floatCast(std.math.clamp(value, -1.0, 1.0)) else 0.0;
            }
        }
        return source;
    }

    fn equals(self: *const Source, other: *const Source) bool {
        if (self.count != other.count) return false;
        // Key frames that are not in use do not make a new table.
        for (0..self.count) |key| {
            if (!std.mem.eql(f32, &self.harmonics[key], &other.harmonics[key])) return false;
        }
        return true;
    }
};

/// The peak of the factory wavetable's frames: a genome's key frames are
/// held at it. The user's wavetable keeps the levels its preset gave its
/// key frames.
pub const FRAME_PEAK: f32 = 1.0;

/// What the audio thread asks a table of: the user's key frames, or the
/// genes of a genome. The genes go over as they are, so that the key frames
/// (a logarithm, an exponential and a power for each of 128 partials) are
/// worked out by the worker and not in the audio thread.
pub const Request = union(enum) {
    keys: Source,
    genes: genome.Genes,

    fn equals(self: *const Request, other: *const Request) bool {
        if (std.meta.activeTag(self.*) != std.meta.activeTag(other.*)) return false;
        return switch (self.*) {
            .keys => |*keys| keys.equals(&other.keys),
            .genes => |*genes| std.meta.eql(genes.*, other.genes),
        };
    }

    /// A number for what the table is built from, never 0. The audio thread
    /// tells a finished table by it, where the request itself is the worker's.
    fn key(self: *const Request) u64 {
        var hash = std.hash.Wyhash.init(@intFromEnum(std.meta.activeTag(self.*)));
        switch (self.*) {
            // Key frames that are not in use make no other table.
            .keys => |*keys| hash.update(std.mem.sliceAsBytes(keys.harmonics[0..keys.count])),
            .genes => |*genes| hash.update(std.mem.asBytes(genes)),
        }
        return @max(1, hash.final());
    }
};

/// Each key frame scaled so that its wave peaks at `peak` (a silent frame
/// stays silent). Not for the audio thread: one inverse FFT a frame.
pub fn normalizePeaks(keys: []optimal_transport.Partials, peak: f32) void {
    var wave: [optimal_transport.FRAME_SIZE]f32 = undefined;
    for (keys) |*key| {
        key.frame(&wave);
        var highest: f32 = 0.0;
        for (wave) |x| highest = @max(highest, @abs(x));
        if (!(highest > 0.0)) continue;
        const scale = peak / highest;
        for (&key.re, &key.im) |*re, *im| {
            re.* *= scale;
            im.* *= scale;
        }
    }
}

pub const UserWavetable = struct {
    const Self = @This();

    tables: [2]?*wavetable.WavetableEngine = .{ null, null },
    /// Which of the two was built last.
    latest: u8 = 1,
    built: bool = false,
    built_from: Request = .{ .keys = .{} },
    /// The count of the request the published table answers.
    built_for: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The table to read, for the audio thread. Null until one is built.
    published: std.atomic.Value(?*const wavetable.WavetableEngine) = std.atomic.Value(?*const wavetable.WavetableEngine).init(null),
    /// Written by the audio thread: the table it reads, the one it still
    /// blends away from (or null), and a count of its blocks.
    reading: std.atomic.Value(?*const wavetable.WavetableEngine) = std.atomic.Value(?*const wavetable.WavetableEngine).init(null),
    reading_before: std.atomic.Value(?*const wavetable.WavetableEngine) = std.atomic.Value(?*const wavetable.WavetableEngine).init(null),
    blocks: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Written by the audio thread: the table it is about to read, from the
    /// moment it finds it published until `reads` has said so (or null).
    claimed: std.atomic.Value(?*const wavetable.WavetableEngine) = std.atomic.Value(?*const wavetable.WavetableEngine).init(null),
    /// What the audio thread last asked for; odd while it is being written.
    request: Request = .{ .keys = .{} },
    request_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Its key, for the audio thread alone (0: nothing asked for).
    asked_key: u64 = 0,
    /// The key of what the published table was built from; 0 while the next
    /// one is built.
    published_key: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// What the thread that loads a sound wants built before the audio
    /// thread asks (`prepare`), as `request`; and the count of the last
    /// one there is a table of.
    early: Request = .{ .keys = .{} },
    early_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    early_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    worker_thread: ?std.Thread = null,
    /// Set: the worker ends, out of its sleep too.
    worker_stop: std.Thread.ResetEvent = .{},

    /// The audio thread hands over the key frames it wants a table of. No
    /// lock and no system call: a copy between two steps of a count.
    pub fn ask(self: *Self, source: *const Source) void {
        _ = self.request_seq.fetchAdd(1, .acq_rel);
        self.request = .{ .keys = source.* };
        _ = self.request_seq.fetchAdd(1, .release);
        self.asked_key = self.request.key();
    }

    /// As `ask`, for a table of a genome. Returns the count of the request.
    pub fn askGenes(self: *Self, genes: *const genome.Genes) u32 {
        _ = self.request_seq.fetchAdd(1, .acq_rel);
        self.request = .{ .genes = genes.* };
        self.asked_key = self.request.key();
        return self.request_seq.fetchAdd(1, .release) +% 1;
    }

    /// The audio thread, each block: the table it reads and the one it still
    /// blends away from. That one is written first: the builder looks at
    /// `reading` first, so once it sees the new table there it sees the old
    /// one here. The other way round the old table stood in neither for a
    /// moment, passed for free and was written while it was still heard.
    pub fn reads(self: *Self, now: *const wavetable.WavetableEngine, before: ?*const wavetable.WavetableEngine) void {
        self.reading_before.store(before, .release);
        self.reading.store(now, .release);
        // Last: a builder that finds no claim finds the two above.
        self.claimed.store(null, .release);
        _ = self.blocks.fetchAdd(1, .monotonic);
    }

    /// The published table, if it answers the request of count `since` or a
    /// later one. The count is read first: the table published before it was
    /// stored is then at least as new.
    pub fn publishedSince(self: *Self, since: u32) ?*const wavetable.WavetableEngine {
        const age: i32 = @bitCast(self.built_for.load(.acquire) -% since);
        if (age < 0) return null;
        return self.take();
    }

    /// The audio thread takes the published table (null: none yet); `reads`
    /// follows in the same block. Between the two the table stands in
    /// neither of the fields `reads` writes, and sounds loaded one after the
    /// other would find it spare. So it is claimed first, and then looked at
    /// again: if it is still the published one, a builder that has published
    /// another since sees the claim.
    pub fn take(self: *Self) ?*const wavetable.WavetableEngine {
        var table = self.published.load(.acquire);
        while (true) {
            self.claimed.store(table, .seq_cst);
            const still = self.published.load(.seq_cst);
            if (still == table) return table;
            // Another came in between: once for each build of some 45 ms.
            table = still;
        }
    }

    /// The audio thread: whether the published table is the one it asked for
    /// last. It is at once where the thread that loaded the sound had it
    /// built (`prepare`), also before the worker has seen the request.
    pub fn answered(self: *const Self) bool {
        return self.asked_key != 0 and self.published_key.load(.acquire) == self.asked_key;
    }

    /// The audio thread: its last request was answered, and another table
    /// has been prepared since: for a sound that was changed at once, back
    /// to what it had asked for. Or for a sound loaded just before it asked:
    /// the builder came to both at once. While a table is built (0) nothing
    /// is displaced yet.
    fn displaced(self: *const Self) bool {
        const stands = self.published_key.load(.acquire);
        return self.asked_key != 0 and stands != 0 and stands != self.asked_key and
            self.built_for.load(.acquire) == self.request_seq.load(.monotonic);
    }

    /// The audio thread, each block and while it waits: a request that was
    /// displaced is made again as it stands. The parameters need not move
    /// any more, so nothing else would.
    pub fn keepAsking(self: *Self) void {
        if (!self.displaced()) return;
        _ = self.request_seq.fetchAdd(1, .acq_rel);
        _ = self.request_seq.fetchAdd(1, .release);
    }

    /// Off the audio thread, on the one that loads a sound: have the table of
    /// this request built, without waiting for the audio thread to ask. Then
    /// `prepared` with the count this returns.
    pub fn prepare(self: *Self, wanted: *const Request) u32 {
        _ = self.early_seq.fetchAdd(1, .acq_rel);
        self.early = wanted.*;
        const count = self.early_seq.fetchAdd(1, .release) +% 1;
        // Without a worker (it could not start, the tests) the table is built here.
        if (self.worker_thread == null) self.serve_early();
        return count;
    }

    /// Whether the table of this `prepare` is there.
    pub fn prepared(self: *const Self, count: u32) bool {
        return self.early_done.load(.acquire) == count;
    }

    /// What was asked for last, if it could be read whole.
    fn asked(self: *Self) ?struct { Request, u32 } {
        return copy_whole(&self.request, &self.request_seq);
    }

    /// The request beside this count, if none is being written and nothing
    /// was written while it was copied.
    fn copy_whole(request: *const Request, seq: *std.atomic.Value(u32)) ?struct { Request, u32 } {
        const before = seq.load(.acquire);
        if (before == 0 or before % 2 == 1) return null;
        const copy = request.*;
        if (!unwritten(seq, before)) return null;
        return .{ copy, before };
    }

    /// Whether nothing was written since the count stood at `before`. A read
    /// that writes, with release: the copy before it cannot move past it, as
    /// it could past a plain acquire load, and a torn copy would pass for
    /// whole.
    inline fn unwritten(seq: *std.atomic.Value(u32), before: u32) bool {
        return seq.fetchAdd(0, .acq_rel) == before;
    }

    inline fn copied_whole(self: *Self, before: u32) bool {
        return unwritten(&self.request_seq, before);
    }

    /// Build a table if the key frames are not the ones the last was built
    /// from, and publish it. Not for the audio thread. Returns whether it built.
    pub fn build_if_changed(self: *Self, snap: *const param.ParamSnapshot) bool {
        return self.build(&.{ .keys = Source.from(snap) });
    }

    /// Build the table of this request if the last was not built from the
    /// same, and publish it. Not for the audio thread.
    pub fn build(self: *Self, wanted: *const Request) bool {
        if (self.built and wanted.equals(&self.built_from)) return false;
        const source = switch (wanted.*) {
            .keys => |keys| keys,
            .genes => |*genes| genome.keyFrames(genes),
        };
        const index: u8 = 1 - self.latest;
        if (self.tables[index] == null) {
            // Pages from the system: zero, and resident only where frames are written.
            const table = std.heap.page_allocator.create(wavetable.WavetableEngine) catch return false;
            table.init();
            self.tables[index] = table;
        }
        const table = self.tables[index].?;
        self.published_key.store(0, .release);
        var keys: [KEYS]optimal_transport.Partials = undefined;
        for (0..source.count) |key| {
            var series = [_]f32{0.0} ** optimal_transport.HALF;
            @memcpy(series[1 .. HARMONICS + 1], &source.harmonics[key]);
            keys[key] = optimal_transport.Partials.of_sine_series(&series);
        }
        // Partials that all stand loud make a wave twenty times higher than
        // a saw, clipped at the output.
        if (wanted.* == .genes) normalizePeaks(keys[0..source.count], FRAME_PEAK);
        optimal_transport.fill_wavetable(table, keys[0..source.count]);
        self.latest = index;
        self.built_from = wanted.*;
        self.built = true;
        // In one order with the claim of the audio thread (`take`).
        self.published.store(table, .seq_cst);
        self.published_key.store(wanted.key(), .release);
        return true;
    }

    /// Have the table of this request published; false while the one that
    /// would be written is still read, or there is no memory for it.
    fn have(self: *Self, wanted: *const Request) bool {
        if (self.built and wanted.equals(&self.built_from)) {
            // Equal, but not always to the bit: -0 and 0.
            self.published_key.store(wanted.key(), .release);
            return true;
        }
        return self.spare_is_free() and self.build(wanted);
    }

    fn serve_early(self: *Self) void {
        const request, const count = copy_whole(&self.early, &self.early_seq) orelse return;
        if (count == self.early_done.load(.monotonic)) return;
        if (self.have(&request)) self.early_done.store(count, .release);
    }

    /// Whether the table that would be written next is free: the audio
    /// thread neither reads it nor blends away from it, nor has it claimed
    /// it. (It can only claim the table published last, which is the other
    /// one.) With no audio thread running nothing reads either.
    fn spare_is_free(self: *Self) bool {
        const spare: *const wavetable.WavetableEngine = self.tables[1 - self.latest] orelse return true;
        if (self.claimed.load(.seq_cst) != spare and self.reading.load(.acquire) != spare and self.reading_before.load(.acquire) != spare) return true;
        const before = self.blocks.load(.acquire);
        // The worker's end is not waited out: then no table is built any more.
        if (self.worker_stop.timedWait(60 * std.time.ns_per_ms)) return false else |_| {}
        return self.blocks.load(.acquire) == before;
    }

    pub fn start_worker(self: *Self) !void {
        if (self.worker_thread != null) return error.AlreadyRunning;
        self.worker_stop.reset();
        self.worker_thread = try std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, worker_loop, .{self});
    }

    /// Stop the worker and give the tables back. The audio thread must not run any more.
    pub fn stop_worker(self: *Self) void {
        if (self.worker_thread) |thread| {
            self.worker_stop.set();
            thread.join();
            self.worker_thread = null;
        }
        self.published.store(null, .release);
        self.published_key.store(0, .release);
        for (&self.tables) |*slot| {
            if (slot.*) |table| std.heap.page_allocator.destroy(table);
            slot.* = null;
        }
        self.built = false;
    }

    fn worker_loop(self: *Self) void {
        while (true) {
            if (self.worker_stop.timedWait(10 * std.time.ns_per_ms)) return else |_| {}
            // Each request once: one the sound has left since must not take
            // the place of the table that was prepared for the next.
            if (self.asked()) |work| {
                const request, const count = work;
                if (count != self.built_for.load(.monotonic) and self.have(&request)) self.built_for.store(count, .release);
            }
            self.serve_early();
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────

fn level_of_partial(table: *const wavetable.WavetableEngine, position: f32, partial: usize) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    const n = wavetable.FRAME_SIZE;
    for (0..n) |i| {
        const phase = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        const value: f64 = table.lookup_sample(phase, 1e-5, position, 1.0);
        const angle = 2.0 * std.math.pi * @as(f64, @floatFromInt(partial * i)) / @as(f64, @floatFromInt(n));
        re += value * @cos(angle);
        im += value * @sin(angle);
    }
    return 2.0 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(n));
}

test "user wavetable: the builder sees the table blended away from as soon as it sees the one that follows it" {
    // Each table follows the one before it, so that a look which finds table n read must find n - 1
    // (or a later one) beside it. No table is touched: their addresses are numbers here.
    const at = struct {
        fn table(n: usize) *const wavetable.WavetableEngine {
            return @ptrFromInt(@alignOf(wavetable.WavetableEngine) * (n + 1));
        }
        fn number(t: *const wavetable.WavetableEngine) usize {
            return @intFromPtr(t) / @alignOf(wavetable.WavetableEngine) - 1;
        }
        fn audio(user: *UserWavetable, stop: *std.atomic.Value(bool)) void {
            var n: usize = 1;
            while (!stop.load(.acquire)) : (n += 1) user.reads(table(n), table(n - 1));
        }
    };
    var user: UserWavetable = .{};
    var stop = std.atomic.Value(bool).init(false);
    user.reads(at.table(0), null);
    const thread = try std.Thread.spawn(.{}, at.audio, .{ &user, &stop });
    var looks: usize = 0;
    var late: usize = 0;
    var moves: usize = 0;
    var last: usize = 0;
    // Until it has seen the table change that often: both threads ran side by side, however loaded the machine.
    while (moves < 100_000) : (looks += 1) {
        const now = at.number(user.reading.load(.acquire).?);
        const before = user.reading_before.load(.acquire);
        if (now > 0 and (before == null or at.number(before.?) + 1 < now)) late += 1;
        if (now != last) moves += 1;
        last = now;
    }
    stop.store(true, .release);
    thread.join();
    std.debug.print("\nbuilder's look: {d} looks, {d} of them at another table than the last, {d} without the table blended away from\n", .{ looks, moves, late });
    try std.testing.expectEqual(@as(usize, 0), late);
}

test "user wavetable: the key frames are what the parameters say, and the way between them is their transport" {
    var state: param.ParamState = undefined;
    state.init();
    var user: UserWavetable = .{};
    defer user.stop_worker();
    // Key frame 1: the fundamental alone. Key frame 2: the fourth partial alone.
    state.set_param(.wt_user_keys, 2.0);
    for (0..KEYS * HARMONICS) |i| state.set_param(@enumFromInt(param.WT_USER_BASE + i), 0.0);
    state.set_param(@enumFromInt(param.WT_USER_BASE), 0.8);
    state.set_param(@enumFromInt(param.WT_USER_BASE + HARMONICS + 3), 0.4);

    try std.testing.expect(user.build_if_changed(state.read_snapshot()));
    const table = user.published.load(.acquire).?;
    try std.testing.expectEqual(@as(u32, optimal_transport.STEPS + 1), table.frame_count);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), level_of_partial(table, 0.0, 1), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), level_of_partial(table, 0.0, 4), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), level_of_partial(table, 1.0, 4), 1e-3);
    // Half-way between the first and the fourth partial is the second, at the level between.
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), level_of_partial(table, 0.5, 2), 2e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), level_of_partial(table, 0.5, 1), 2e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), level_of_partial(table, 0.5, 4), 2e-3);

    // Nothing changed: nothing is built. A key frame that is not in use changes nothing either.
    try std.testing.expect(!user.build_if_changed(state.read_snapshot()));
    state.set_param(@enumFromInt(param.WT_USER_BASE + 2 * HARMONICS + 5), 0.3);
    try std.testing.expect(!user.build_if_changed(state.read_snapshot()));

    // A change builds into the other table and leaves the first as it was.
    state.set_param(@enumFromInt(param.WT_USER_BASE + HARMONICS + 3), 0.2);
    try std.testing.expect(user.build_if_changed(state.read_snapshot()));
    const second = user.published.load(.acquire).?;
    try std.testing.expect(second != table);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), level_of_partial(second, 1.0, 4), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), level_of_partial(table, 1.0, 4), 1e-3);

    // One key frame alone is a table of one frame.
    state.set_param(.wt_user_keys, 1.0);
    try std.testing.expect(user.build_if_changed(state.read_snapshot()));
    try std.testing.expectEqual(@as(u32, 1), user.published.load(.acquire).?.frame_count);
}

test "user wavetable: eight sleeping workers end one after the other in less than one of their sleeps" {
    // As the engine has them: two for each of four layers, 10 ms a sleep.
    // The quickest of five tries, as in the test of the scenes.
    var users: [8]UserWavetable = undefined;
    var quickest: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        for (&users) |*user| {
            user.* = .{};
            try user.start_worker();
        }
        std.Thread.sleep(2 * std.time.ns_per_ms);
        var timer = try std.time.Timer.start();
        for (&users) |*user| user.stop_worker();
        quickest = @min(quickest, timer.read());
    }
    std.debug.print("[wavetable builder] eight sleeping workers ended in {d:.3} ms\n", .{@as(f64, @floatFromInt(quickest)) / 1e6});
    try std.testing.expect(quickest < 10 * std.time.ns_per_ms);
}

test "user wavetable: the worker builds what the parameters say and stops when told" {
    var state: param.ParamState = undefined;
    state.init();
    var user: UserWavetable = .{};
    try user.start_worker();
    defer user.stop_worker();
    // Nothing is built before the audio thread asks.
    std.Thread.sleep(40 * std.time.ns_per_ms);
    try std.testing.expect(user.published.load(.acquire) == null);
    user.ask(&Source.from(state.read_snapshot()));
    var waited: usize = 0;
    while (user.published.load(.acquire) == null and waited < 2000) : (waited += 1) std.Thread.sleep(5 * std.time.ns_per_ms);
    const first = user.published.load(.acquire) orelse return error.TestUnexpectedResult;
    // As it comes: a sine and a saw of eight partials.
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), level_of_partial(first, 0.0, 1), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), level_of_partial(first, 1.0, 2), 1e-3);
    // No audio thread runs here: after a change the worker builds the other table.
    state.set_param(@enumFromInt(param.WT_USER_BASE), 0.5);
    user.ask(&Source.from(state.read_snapshot()));
    waited = 0;
    while (user.published.load(.acquire) == first and waited < 2000) : (waited += 1) std.Thread.sleep(5 * std.time.ns_per_ms);
    const second = user.published.load(.acquire).?;
    try std.testing.expect(second != first);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), level_of_partial(second, 0.0, 1), 1e-3);
}

test "user wavetable: a table the audio thread has taken and not yet reported is left alone, whatever is loaded meanwhile" {
    const user = try std.testing.allocator.create(UserWavetable);
    defer std.testing.allocator.destroy(user);
    user.* = .{};
    defer user.stop_worker();
    var source: Source = .{ .count = 1 };
    source.harmonics[0][0] = 1.0;
    try std.testing.expect(user.prepared(user.prepare(&.{ .keys = source })));
    // The audio thread takes the first table and is held up before it says that it reads it.
    const first = user.take().?;
    source.harmonics[0][1] = 0.5;
    try std.testing.expect(user.prepared(user.prepare(&.{ .keys = source })));
    const second = user.published.load(.acquire).?;
    try std.testing.expect(second != first);
    // The next would go into the first: it is claimed, and blocks still come.
    const Audio = struct {
        fn run(u: *UserWavetable, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) : (std.Thread.sleep(std.time.ns_per_ms)) _ = u.blocks.fetchAdd(1, .monotonic);
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    const audio = try std.Thread.spawn(.{}, Audio.run, .{ user, &stop });
    source.harmonics[0][2] = 0.5;
    const third = user.prepare(&.{ .keys = source });
    try std.testing.expect(!user.prepared(third));
    try std.testing.expectEqual(second, user.published.load(.acquire).?);
    // It goes on: it reads the first for this block and the second in the next. Then the first is free.
    user.reads(first, null);
    user.reads(user.take().?, null);
    user.serve_early();
    stop.store(true, .release);
    audio.join();
    try std.testing.expect(user.prepared(third));
    try std.testing.expectEqual(first, user.published.load(.acquire).?);
}

test "user wavetable: a request the audio thread is still writing is not taken, nor one written over while it was copied" {
    const b = try std.testing.allocator.create(UserWavetable);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    try std.testing.expect(b.asked() == null); // nothing asked for yet
    const source: Source = .{};
    b.ask(&source);
    try std.testing.expect(b.asked() != null);
    // The audio thread between its two steps of the count: half written.
    _ = b.request_seq.fetchAdd(1, .acq_rel);
    try std.testing.expect(b.asked() == null);
    _ = b.request_seq.fetchAdd(1, .release);
    try std.testing.expect(b.asked() != null);
    // A whole request written while the worker copied the one before: the
    // count it finds after the copy is not the one it began with.
    const before = b.request_seq.load(.acquire);
    b.ask(&source);
    try std.testing.expect(b.copied_whole(before) == false);
    try std.testing.expect(b.copied_whole(b.request_seq.load(.acquire)));
}

test "user wavetable: the worker has the stack of a thread beside the audio thread, 2 MiB, not 16" {
    // With mlockall every page of a stack is locked: twenty threads of
    // 16 MiB held 320 MB.
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var user: UserWavetable = .{};
    try user.start_worker();
    defer user.stop_worker();
    var attr: std.c.pthread_attr_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pthread_getattr_np(user.worker_thread.?.getHandle(), &attr));
    defer _ = pthread_attr_destroy(&attr);
    var size: usize = 0;
    try std.testing.expectEqual(@as(c_int, 0), pthread_attr_getstacksize(&attr, &size));
    // glibc may hand on the stack of a thread that ended, if it has no more
    // than four times the size asked for. With or without the guard page,
    // which some versions count in and some do not.
    const page = std.heap.pageSize();
    try std.testing.expect(size >= rt.WORKER_STACK_SIZE - page and size <= 4 * rt.WORKER_STACK_SIZE + page);
}

extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_destroy(attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstacksize(attr: *const std.c.pthread_attr_t, size: *usize) c_int;
