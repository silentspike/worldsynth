//! Writes engine captures to disk without blocking the audio thread.
//!
//! The audio thread used to create the capture file, write every period to it
//! and create the `.ready` marker itself. On a loaded host one of those calls
//! blocked for about 75 ms, the device buffer ran empty and the output had a
//! 54 ms gap that the capture itself did not show.
//!
//! Now the audio thread only copies samples into a preallocated ring. A writer
//! thread creates the file, drains the ring, stamps the file with the time of
//! the last captured sample and creates the `.ready` marker.
//!
//! Beside the recording lies `{run_id}.events.json`: every note-on and
//! note-off that took effect in it, each at its frame counted from the first
//! one recorded. A test that plays notes into a recording asks there whether
//! they came where it meant them. The file is whole before `.ready` is
//! there, and a recording that lost a note event is a failed one. Notes that
//! a panic ends (CC 120, 123) have no note-off there: none was sent. The
//! notes are those that came in: what the arpeggiator and the step sequencer
//! play from them begins in the engine and is not in the file.
//!
//! The same file says where the output stood still while it was recorded
//! (`stood`, capture_pace.zig): the recording has no gap there, but what
//! follows lies earlier in it than a clock outside the engine says.

const std = @import("std");
const midi_timing = @import("midi_timing.zig");
const Pace = @import("capture_pace.zig").Pace;
const rt = @import("rt.zig");

/// A note as it took effect in a recording.
const NoteEvent = struct { frame: u32, channel: u8, note: u8, velocity: u8, on: bool };

pub const CaptureWriter = struct {
    /// Ring size in frames. Covers 2.7 s at 48 kHz (1.3 s at 96 kHz) of a
    /// stalled disk before frames are dropped.
    pub const RING_FRAMES: usize = 1 << 17;
    const RING_MASK: usize = RING_FRAMES - 1;
    /// Poll interval of the writer thread while a capture is running.
    const DRAIN_INTERVAL_NS: u64 = 2 * std.time.ns_per_ms;
    /// Upper bound for the idle wait, so that `stop()` never hangs.
    const IDLE_WAIT_NS: u64 = 500 * std.time.ns_per_ms;
    const PATH_MAX: usize = 192;
    /// Frames converted per write call.
    const CHUNK_FRAMES: usize = 4096;
    /// Note events one capture holds. One more makes it a failed one.
    pub const MAX_EVENTS: usize = 16384;

    pub const State = enum(u32) {
        /// Nothing to do; `request()` is allowed.
        idle,
        /// A request has the place and writes down what it asks for.
        claimed,
        /// Requested; the audio thread starts with its next period.
        armed,
        /// The audio thread is pushing frames.
        recording,
        /// The last frame is in the ring; the writer thread finishes the file.
        finishing,
    };

    pub const Result = enum(u32) { none, complete, incomplete };

    ring: [RING_FRAMES * 2]f32 = undefined, // interleaved stereo
    write_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0), // frames, audio thread
    read_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0), // frames, writer thread
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(@intFromEnum(State.idle)),
    /// Requested duration; read by the audio thread when it leaves `armed`.
    requested_ms: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Frames still to capture (audio thread only).
    remaining: u32 = 0,
    /// Frames of the running capture (set by the audio thread before the first push).
    total_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Frames that did not fit into the ring.
    dropped_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Wall-clock time of the last captured frame, nanoseconds since the epoch.
    end_realtime_ns: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Outcome of the most recent capture.
    last_result: std.atomic.Value(u32) = std.atomic.Value(u32).init(@intFromEnum(Result.none)),

    /// The note events of the running capture: written by the audio thread
    /// while it records, read by the writer thread once it is `finishing`.
    events: [MAX_EVENTS]NoteEvent = undefined,
    event_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Note events that found no room.
    dropped_events: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The rate the capture is made at, for the reader of the events.
    capture_rate: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The audio thread's own: whether `startBlock` is called at all (without
    /// it a capture begins with the next push, as it did), and whether the
    /// block being rendered is the first one of a capture.
    marks_blocks: bool = false,
    first_block: bool = false,
    /// Where the output stood still during the running capture; written and
    /// read as `events` is.
    pace: Pace = .{},

    path_buf: [PATH_MAX]u8 = undefined,
    path_len: usize = 0,

    wake: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    /// Number of frames for a capture of `duration_ms` at `sample_rate`.
    pub fn framesFor(duration_ms: u32, sample_rate: u32) u32 {
        return @intCast(@as(u64, duration_ms) * @as(u64, sample_rate) / 1000);
    }

    /// Start the writer thread.
    pub fn start(self: *CaptureWriter) !void {
        if (self.thread != null) return;
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, writerThreadFn, .{self}) catch |err| {
            self.running.store(false, .release);
            return err;
        };
    }

    /// Stop the writer thread. A running capture is closed without a marker.
    pub fn stop(self: *CaptureWriter) void {
        self.running.store(false, .release);
        self.wakeWriter();
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn currentState(self: *const CaptureWriter) State {
        return @enumFromInt(self.state.load(.acquire));
    }

    pub fn lastResult(self: *const CaptureWriter) Result {
        return @enumFromInt(self.last_result.load(.acquire));
    }

    /// Request a capture of `duration_ms` into `path` (any thread but the
    /// audio thread; of two at once one gets it). Returns false while another
    /// capture is running, if the writer thread is not running or if the
    /// arguments are unusable.
    pub fn request(self: *CaptureWriter, path: []const u8, duration_ms: u32) bool {
        if (!self.running.load(.acquire)) return false;
        if (duration_ms == 0 or path.len == 0 or path.len > PATH_MAX) return false;
        if (self.state.cmpxchgStrong(@intFromEnum(State.idle), @intFromEnum(State.claimed), .acquire, .monotonic) != null) return false;
        @memcpy(self.path_buf[0..path.len], path);
        self.path_len = path.len;
        self.dropped_frames.store(0, .release);
        self.total_frames.store(0, .release);
        self.event_count.store(0, .release);
        self.dropped_events.store(0, .release);
        self.pace = .{};
        self.requested_ms.store(duration_ms, .release);
        self.state.store(@intFromEnum(State.armed), .release);
        self.wakeWriter();
        return true;
    }

    /// The audio thread begins to render a block. A capture requested before
    /// now starts with it; one requested while it renders starts with the next,
    /// so that the notes of the first block are known.
    pub fn startBlock(self: *CaptureWriter) void {
        self.marks_blocks = true;
        self.first_block = self.currentState() == .armed;
    }

    /// The messages of the block `startBlock` began, each at its sample (audio
    /// thread): its note-ons and note-offs are noted while a capture records.
    pub fn notesPlaced(self: *CaptureWriter, placed: []const midi_timing.Placed) void {
        if (placed.len == 0) return;
        if (!self.first_block and self.currentState() != .recording) return;
        // Counted in recorded frames: the block begins where the last push ended.
        const from: u32 = if (self.first_block) 0 else self.total_frames.load(.monotonic) - self.remaining;
        for (placed) |m| {
            const kind = m.bytes[0] & 0xF0;
            if (kind != 0x90 and kind != 0x80) continue;
            const n = self.event_count.load(.monotonic);
            if (n == MAX_EVENTS) {
                _ = self.dropped_events.fetchAdd(1, .monotonic);
                continue;
            }
            const events: []NoteEvent = &self.events;
            events[n] = .{ .frame = from + m.at, .channel = m.bytes[0] & 0x0F, .note = m.bytes[1], .velocity = m.bytes[2], .on = kind == 0x90 and m.bytes[2] != 0 };
            self.event_count.store(n + 1, .release);
        }
    }

    /// The time of the block `startBlock` began (audio thread): the one its
    /// messages are placed by (midi_timing.takeAnchor).
    pub fn blockAt(self: *CaptureWriter, at_ns: i64, sample_rate: f32) void {
        if (!self.first_block and self.currentState() != .recording) return;
        const frame: u32 = if (self.first_block) 0 else self.total_frames.load(.monotonic) - self.remaining;
        self.pace.block(at_ns, frame, sample_rate);
    }

    /// Hand one period to the capture (audio thread). Never blocks: no
    /// system call except reading the clock for the last frame.
    pub fn push(self: *CaptureWriter, left: []const f32, right: []const f32, sample_rate: u32) void {
        var state = self.state.load(.acquire);
        if (state == @intFromEnum(State.armed)) {
            if (self.marks_blocks and !self.first_block) return;
            const frames = framesFor(self.requested_ms.load(.acquire), sample_rate);
            if (frames == 0) return;
            self.first_block = false;
            self.capture_rate.store(sample_rate, .release);
            self.remaining = frames;
            self.total_frames.store(frames, .release);
            state = @intFromEnum(State.recording);
            self.state.store(state, .release);
        }
        if (state != @intFromEnum(State.recording)) return;

        const n: usize = @min(@min(left.len, right.len), self.remaining);
        const w = self.write_pos.load(.monotonic);
        const r = self.read_pos.load(.acquire);
        if (RING_FRAMES - (w -% r) >= n) {
            const ring: []f32 = &self.ring;
            for (0..n) |i| {
                const slot = ((w +% i) & RING_MASK) * 2;
                ring[slot] = left[i];
                ring[slot + 1] = right[i];
            }
            self.write_pos.store(w +% n, .release);
        } else {
            _ = self.dropped_frames.fetchAdd(@intCast(n), .monotonic);
        }
        self.remaining -= @intCast(n);
        if (self.remaining == 0) {
            self.end_realtime_ns.store(@intCast(std.time.nanoTimestamp()), .release);
            self.state.store(@intFromEnum(State.finishing), .release);
        }
    }

    fn wakeWriter(self: *CaptureWriter) void {
        _ = self.wake.fetchAdd(1, .release);
        std.Thread.Futex.wake(&self.wake, 1);
    }

    fn writerThreadFn(self: *CaptureWriter) void {
        while (self.running.load(.acquire)) {
            const seen = self.wake.load(.acquire);
            const state = self.currentState();
            if (state == .idle or state == .claimed) {
                std.Thread.Futex.timedWait(&self.wake, seen, IDLE_WAIT_NS) catch {};
                continue;
            }
            self.writeCapture();
        }
    }

    /// Move everything that is in the ring into `file`. Returns the number
    /// of frames taken out of the ring; `write_failed` is set if the file
    /// did not accept them.
    fn drain(self: *CaptureWriter, file: ?std.fs.File, write_failed: *bool) usize {
        var scratch: [CHUNK_FRAMES * 2]f32 = undefined;
        // Index through a slice: in Debug builds `self.ring[i]` loaded the
        // whole 1 MB array for every sample (18 s to drain the ring).
        const ring: []const f32 = &self.ring;
        var taken: usize = 0;
        while (true) {
            const r = self.read_pos.load(.monotonic);
            const w = self.write_pos.load(.acquire);
            const available = w -% r;
            if (available == 0) return taken;
            // Typed explicitly: @min with a comptime bound yields a narrow integer.
            const n: usize = @min(available, CHUNK_FRAMES);
            for (0..n) |i| {
                const slot = ((r +% i) & RING_MASK) * 2;
                scratch[i * 2] = ring[slot];
                scratch[i * 2 + 1] = ring[slot + 1];
            }
            if (file) |f| {
                f.writeAll(std.mem.sliceAsBytes(scratch[0 .. n * 2])) catch {
                    write_failed.* = true;
                };
            }
            self.read_pos.store(r +% n, .release);
            taken += n;
        }
    }

    fn writeCapture(self: *CaptureWriter) void {
        const path = self.path_buf[0..self.path_len];
        var write_failed = false;
        const file: ?std.fs.File = createOwn(path) catch |err| blk: {
            std.debug.print("capture: cannot create {s}: {s}\n", .{ path, @errorName(err) });
            write_failed = true;
            break :blk null;
        };
        if (file != null) {
            std.debug.print("capture: started ({d}ms) → {s}\n", .{ self.requested_ms.load(.acquire), path });
        }

        var written: usize = 0;
        var aborted = false;
        while (true) {
            // Read the state before draining: once it is `finishing` the
            // audio thread pushes nothing more, so the ring is final.
            const finishing = self.currentState() == .finishing;
            const taken = self.drain(file, &write_failed);
            written += taken;
            if (finishing) break;
            if (!self.running.load(.acquire)) {
                aborted = true;
                break;
            }
            if (taken == 0) std.Thread.sleep(DRAIN_INTERVAL_NS);
        }

        const total = self.total_frames.load(.acquire);
        const dropped = self.dropped_frames.load(.acquire);
        const lost_events = self.dropped_events.load(.acquire);
        const events_written = !aborted and (self.writeEvents(path, total) catch |err| blk: {
            std.debug.print("capture: no note events for {s}: {s}\n", .{ path, @errorName(err) });
            break :blk false;
        });
        const complete = !aborted and !write_failed and dropped == 0 and written == total and lost_events == 0 and events_written;

        if (file) |f| {
            if (!aborted) {
                // The capture ends where the audio thread produced its last
                // frame, not where this thread got round to writing it.
                const end_ns = self.end_realtime_ns.load(.acquire);
                const stamp = std.posix.timespec{
                    .sec = @intCast(@divFloor(end_ns, std.time.ns_per_s)),
                    .nsec = @intCast(@mod(end_ns, std.time.ns_per_s)),
                };
                const times = [2]std.posix.timespec{ stamp, stamp };
                std.posix.futimens(f.handle, &times) catch {};
            }
            f.close();
        }

        if (complete) {
            std.debug.print("capture: finished ({d} frames) → {s}\n", .{ written, path });
            createMarker(path, ".ready");
        } else {
            std.debug.print(
                "capture: INCOMPLETE → {s} (frames {d}/{d}, dropped {d}, note events lost {d}, write error {}, aborted {})\n",
                .{ path, written, total, dropped, lost_events, write_failed or !events_written, aborted },
            );
            createMarker(path, ".failed");
        }
        self.last_result.store(@intFromEnum(if (complete) Result.complete else Result.incomplete), .release);

        // After an abort the audio thread may still be pushing; it stops on
        // its own when the state is no longer `recording`.
        self.state.store(@intFromEnum(State.idle), .release);
        if (aborted) self.read_pos.store(self.write_pos.load(.acquire), .release);
    }

    /// `<path without .raw>.events.json`, read by audio_ears/core/take_events.py.
    /// True when it is there and whole, or when no run id asks for one.
    fn writeEvents(self: *CaptureWriter, path: []const u8, total: u32) !bool {
        if (!std.mem.endsWith(u8, path, ".raw")) return true;
        var name: [PATH_MAX + 16]u8 = undefined;
        const f = try createOwn(try std.fmt.bufPrint(&name, "{s}.events.json", .{path[0 .. path.len - 4]}));
        defer f.close();
        var buf: [4096]u8 = undefined;
        var out = f.writerStreaming(&buf);
        const w = &out.interface;
        try w.print("{{\"sample_rate\":{d},\"dropped\":{d},\"events\":[", .{ self.capture_rate.load(.acquire), self.dropped_events.load(.acquire) });
        const events: []const NoteEvent = &self.events;
        var comma: []const u8 = "";
        for (events[0..self.event_count.load(.acquire)]) |e| {
            if (e.frame >= total) continue; // behind the last frame recorded
            try w.print("{s}{{\"kind\":\"{s}\",\"channel\":{d},\"note\":{d},\"velocity\":{d},\"frame\":{d}}}", .{ comma, if (e.on) "note_on" else "note_off", e.channel, e.note, e.velocity, e.frame });
            comma = ",";
        }
        try w.print("],\"stood\":{{\"count\":{d},\"total_ms\":{d:.3},\"longest_ms\":{d:.3},\"longest_frame\":{d}}}}}\n", .{
            self.pace.count,
            @as(f64, @floatFromInt(self.pace.total_ns)) / std.time.ns_per_ms,
            @as(f64, @floatFromInt(self.pace.longest_ns)) / std.time.ns_per_ms,
            self.pace.longest_frame,
        });
        try w.flush();
        return true;
    }

    /// Create `<path without .raw><suffix>` as an empty file.
    fn createMarker(path: []const u8, suffix: []const u8) void {
        if (!std.mem.endsWith(u8, path, ".raw")) return;
        var buf: [PATH_MAX + 8]u8 = undefined;
        const base = path[0 .. path.len - 4];
        const marker = std.fmt.bufPrint(&buf, "{s}{s}", .{ base, suffix }) catch return;
        const f = createOwn(marker) catch return;
        f.close();
    }

    /// Creates or empties the file at `path`, never through a symbolic link
    /// in its place (#536): a link laid where a recording goes would take it
    /// wherever the engine's user may write.
    fn createOwn(path: []const u8) !std.fs.File {
        const fd = try std.posix.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        return .{ .handle = fd };
    }
};

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

/// How long a test waits for the writer before it calls it hung. A guard
/// against a writer that never ends, not a requirement on its speed: 2 and
/// 3 s turned two tests red on a machine at a load of 120, where 45 polls
/// 1 ms apart took 5.9 s, though the writer had finished both captures as
/// the tests ask.
const HANG_GUARD_MS: u64 = 30_000;

fn waitForIdle(writer: *CaptureWriter) !void {
    return waitForIdleWithin(writer, HANG_GUARD_MS);
}

fn waitForIdleWithin(writer: *CaptureWriter, timeout_ms: u64) !void {
    var timer = try std.time.Timer.start();
    var polls: u64 = 0;
    while (writer.currentState() != .idle) {
        if (timer.read() >= timeout_ms * std.time.ns_per_ms) {
            std.debug.print("\n[capture-test] timeout after {d} ms, {d} polls: state={s} total={d} w={d} r={d}\n", .{
                timer.read() / std.time.ns_per_ms, polls,
                @tagName(writer.currentState()),   writer.total_frames.load(.acquire),
                writer.write_pos.load(.acquire),   writer.read_pos.load(.acquire),
            });
            return error.CaptureDidNotFinish;
        }
        std.Thread.sleep(std.time.ns_per_ms);
        polls += 1;
    }
}

fn tmpCapturePath(tmp: *std.testing.TmpDir, buf: []u8, name: []const u8) ![]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
}

test "capture writer: framesFor converts milliseconds exactly" {
    try testing.expectEqual(@as(u32, 86_400), CaptureWriter.framesFor(1800, 48_000));
    try testing.expectEqual(@as(u32, 4_410), CaptureWriter.framesFor(100, 44_100));
    try testing.expectEqual(@as(u32, 2_880_000), CaptureWriter.framesFor(30_000, 96_000));
}

test "capture writer: file holds exactly the pushed frames, in order, with a ready marker" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_a.raw");

    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();

    const sample_rate: u32 = 48_000;
    try testing.expect(writer.request(path, 500)); // 24000 frames
    var left: [256]f32 = undefined;
    var right: [256]f32 = undefined;
    var frame: u32 = 0;
    // Push more periods than the capture needs: the surplus must not be written.
    for (0..120) |_| {
        for (0..256) |i| {
            left[i] = @floatFromInt(frame);
            right[i] = -@as(f32, @floatFromInt(frame));
            frame += 1;
        }
        writer.push(&left, &right, sample_rate);
    }
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.complete, writer.lastResult());

    const data = try tmp.dir.readFileAlloc(testing.allocator, "run_a.raw", 1 << 20);
    defer testing.allocator.free(data);
    try testing.expectEqual(@as(usize, 24_000 * 8), data.len);
    for (0..24_000) |i| {
        const l: f32 = @bitCast(std.mem.readInt(u32, data[i * 8 ..][0..4], .little));
        const r: f32 = @bitCast(std.mem.readInt(u32, data[i * 8 + 4 ..][0..4], .little));
        try testing.expectEqual(@as(f32, @floatFromInt(i)), l);
        try testing.expectEqual(-@as(f32, @floatFromInt(i)), r);
    }
    try tmp.dir.access("run_a.ready", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access("run_a.failed", .{}));
}

test "capture writer: file time is the time of the last captured frame" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_t.raw");

    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();

    try testing.expect(writer.request(path, 100));
    const silence = [_]f32{0.0} ** 480;
    for (0..10) |_| writer.push(&silence, &silence, 48_000);
    const end_ns: i128 = writer.end_realtime_ns.load(.acquire);
    try waitForIdle(writer);

    const stat = try tmp.dir.statFile("run_t.raw");
    try testing.expectEqual(end_ns, stat.mtime);
}

test "capture writer: a second request is refused until the first capture is written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_b.raw");

    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try testing.expect(!writer.request(path, 100)); // writer thread not running
    try writer.start();
    defer writer.stop();

    try testing.expect(writer.request(path, 100));
    try testing.expect(!writer.request(path, 100));
    const silence = [_]f32{0.0} ** 480;
    for (0..10) |_| writer.push(&silence, &silence, 48_000);
    try waitForIdle(writer);
    try testing.expect(writer.request(path, 100));
    for (0..10) |_| writer.push(&silence, &silence, 48_000);
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.complete, writer.lastResult());
}

/// Until `value` is `wanted`: the threads meet within a microsecond where each
/// has a core, and where they share one the other gets it.
fn awaitValue(value: *const std.atomic.Value(u32), wanted: u32) void {
    var turns: u32 = 0;
    while (value.load(.acquire) != wanted) : (turns +%= 1) {
        if (turns < 1000) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
}

/// One of two that ask at the same moment, round after round.
const Asker = struct {
    writer: *CaptureWriter,
    path: []const u8,
    /// Counts up to begin a round; `done` counts those that have asked in it.
    round: *std.atomic.Value(u32),
    done: *std.atomic.Value(u32),
    got: bool = false,

    fn run(self: *Asker, rounds: u32) void {
        for (1..rounds + 1) |n| {
            awaitValue(self.round, @intCast(n));
            self.got = self.writer.request(self.path, 100);
            _ = self.done.fetchAdd(1, .release);
        }
    }
};

test "capture writer: of two requests at once one is taken, with its own path" {
    const ROUNDS = 20_000;
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    // No writer thread: each round is ended here.
    writer.running.store(true, .release);
    var round = std.atomic.Value(u32).init(0);
    var done = std.atomic.Value(u32).init(0);
    var askers = [2]Asker{
        .{ .writer = writer, .path = "/a/" ++ "a" ** 150, .round = &round, .done = &done },
        .{ .writer = writer, .path = "/b/" ++ "b" ** 90, .round = &round, .done = &done },
    };
    var threads: [2]std.Thread = undefined;
    for (&threads, &askers) |*thread, *asker| thread.* = try std.Thread.spawn(.{}, Asker.run, .{ asker, ROUNDS });

    var both: u32 = 0;
    var none: u32 = 0;
    var mixed: u32 = 0;
    for (1..ROUNDS + 1) |n| {
        done.store(0, .release);
        round.store(@intCast(n), .release);
        awaitValue(&done, 2);
        if (askers[0].got and askers[1].got) both += 1;
        if (!askers[0].got and !askers[1].got) none += 1;
        const taken = askers[if (askers[0].got) 0 else 1].path;
        if (!std.mem.eql(u8, taken, writer.path_buf[0..writer.path_len])) mixed += 1;
        writer.state.store(@intFromEnum(CaptureWriter.State.idle), .release);
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual([3]u32{ 0, 0, 0 }, [3]u32{ both, none, mixed });
}

test "capture writer: the tests' wait calls a writer that never ends hung" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_h.raw");
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    // Asked for a capture, but no thread ever works on it.
    writer.running.store(true, .release);
    try testing.expect(writer.request(path, 100));
    try testing.expectError(error.CaptureDidNotFinish, waitForIdleWithin(writer, 20));
}

test "capture writer: a full ring drops frames and marks the capture as failed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_c.raw");

    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    // No writer thread yet: nothing drains the ring, like a stalled disk.
    writer.running.store(true, .release);
    try testing.expect(writer.request(path, 4000)); // 192000 frames > ring
    const silence = [_]f32{0.25} ** 1024;
    for (0..188) |_| writer.push(&silence, &silence, 48_000);
    try testing.expectEqual(CaptureWriter.State.finishing, writer.currentState());
    try testing.expect(writer.dropped_frames.load(.acquire) > 0);

    writer.running.store(false, .release);
    try writer.start();
    defer writer.stop();
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.incomplete, writer.lastResult());
    try tmp.dir.access("run_c.failed", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access("run_c.ready", .{}));
}

test "capture writer: an unwritable path fails without blocking the audio side" {
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();

    try testing.expect(writer.request("/nonexistent-dir-for-capture-test/run_d.raw", 100));
    const silence = [_]f32{0.0} ** 480;
    for (0..10) |_| writer.push(&silence, &silence, 48_000);
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.incomplete, writer.lastResult());
}

test "benchmark: capture writer push of one 128-frame period" {
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    writer.running.store(true, .release);

    const left = [_]f32{0.1} ** 128;
    const right = [_]f32{-0.1} ** 128;
    const periods: usize = 1000; // 128000 frames, fits the ring without a consumer
    try testing.expect(writer.request("/dev/null", 10_000));
    var timer = try std.time.Timer.start();
    for (0..periods) |_| writer.push(&left, &right, 48_000);
    const ns_per_period = timer.read() / periods;
    std.debug.print("\n[capture] push: {d} ns per 128-frame period\n", .{ns_per_period});
    try testing.expectEqual(@as(u32, 0), writer.dropped_frames.load(.acquire));

    const optimized = @import("builtin").mode == .ReleaseFast or @import("builtin").mode == .ReleaseSmall;
    // A period of 128 frames at 48 kHz lasts 2.67 ms; the copy may take a
    // negligible part of it.
    if (optimized) try testing.expect(ns_per_period < 2_000);
}

test "capture writer: a link where the recording goes is not followed, what it points to stays as it was (#536)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "outside.txt", .data = "untouched" });
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = try tmp.dir.realpath("outside.txt", &target_buf);
    try tmp.dir.symLink(target, "run_l.raw", .{});
    try tmp.dir.symLink(target, "run_l.failed", .{});
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_l.raw");

    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();
    try testing.expect(writer.request(path, 100));
    var left: [256]f32 = .{0.5} ** 256;
    var right: [256]f32 = .{0.5} ** 256;
    for (0..40) |_| writer.push(&left, &right, 48_000);
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.incomplete, writer.lastResult());
    const data = try tmp.dir.readFileAlloc(testing.allocator, "outside.txt", 1 << 10);
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("untouched", data);
    try testing.expectError(error.FileNotFound, tmp.dir.access("run_l.ready", .{}));
}

// ── The notes of a recording ─────────────────────────────────

/// A block of 128 as the audio callback renders it, with a key struck at each sample of `struck`.
fn renderBlock(writer: *CaptureWriter, struck: []const u32) void {
    writer.startBlock();
    var placed: [8]midi_timing.Placed = undefined;
    for (struck, placed[0..struck.len], 0..) |at, *m, i| m.* = .{ .bytes = .{ 0x90, @intCast(60 + i), 100 }, .at = at };
    writer.notesPlaced(placed[0..struck.len]);
    const silence = [_]f32{0.0} ** 128;
    writer.push(&silence, &silence, 48_000);
}

const Notes = struct {
    sample_rate: u32,
    dropped: u32,
    events: []const struct { kind: []const u8, channel: u8, note: u8, velocity: u8, frame: u32 },
    stood: struct { count: u32, total_ms: f64, longest_ms: f64, longest_frame: u32 },
};

fn notesOf(tmp: *std.testing.TmpDir, name: []const u8) !std.json.Parsed(Notes) {
    const text = try tmp.dir.readFileAlloc(testing.allocator, name, 1 << 21);
    defer testing.allocator.free(text);
    return std.json.parseFromSlice(Notes, testing.allocator, text, .{ .allocate = .alloc_always });
}

test "capture notes: each lies at its frame in the recording, from the first block to the last frame and no further" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_n.raw");
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();

    renderBlock(writer, &.{5}); // before the request: not in the recording
    try testing.expect(writer.request(path, 10)); // 480 frames: three blocks and 96 frames
    renderBlock(writer, &.{ 7, 100 });
    renderBlock(writer, &.{});
    writer.startBlock();
    writer.notesPlaced(&.{ .{ .bytes = .{ 0x90, 60, 0 }, .at = 3 }, .{ .bytes = .{ 0xB0, 1, 64 }, .at = 4 }, .{ .bytes = .{ 0x81, 61, 30 }, .at = 10 } });
    writer.push(&([_]f32{0.0} ** 128), &([_]f32{0.0} ** 128), 48_000);
    renderBlock(writer, &.{ 95, 96 }); // the last frame recorded, and the first that is not
    renderBlock(writer, &.{0});
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.complete, writer.lastResult());
    try tmp.dir.access("run_n.ready", .{});

    const notes = try notesOf(&tmp, "run_n.events.json");
    defer notes.deinit();
    try testing.expectEqual(@as(u32, 48_000), notes.value.sample_rate);
    const frames = [_]u32{ 7, 100, 256 + 3, 256 + 10, 384 + 95 };
    const kinds = [_][]const u8{ "note_on", "note_on", "note_off", "note_off", "note_on" }; // a strike at velocity 0 lets go
    try testing.expectEqual(frames.len, notes.value.events.len);
    for (notes.value.events, frames, kinds) |e, frame, kind| {
        try testing.expectEqual(frame, e.frame);
        try testing.expectEqualStrings(kind, e.kind);
        try testing.expectEqual(@as(u8, if (frame == 256 + 10) 1 else 0), e.channel); // the one sent on the second channel
    }
}

test "capture notes: a recording asked for while a block renders starts with the next one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_m.raw");
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();

    const half = [_]f32{0.5} ** 128;
    writer.startBlock();
    writer.notesPlaced(&.{.{ .bytes = .{ 0x90, 72, 100 }, .at = 0 }});
    try testing.expect(writer.request(path, 8)); // 384 frames
    writer.push(&half, &half, 48_000);
    for (0..3) |k| renderBlock(writer, if (k == 0) &.{9} else &.{});
    try waitForIdle(writer);

    const data = try tmp.dir.readFileAlloc(testing.allocator, "run_m.raw", 1 << 16);
    defer testing.allocator.free(data);
    try testing.expectEqual(@as(usize, 384 * 8), data.len);
    try testing.expect(std.mem.allEqual(u8, data, 0)); // nothing of the block that was under way
    const notes = try notesOf(&tmp, "run_m.events.json");
    defer notes.deinit();
    try testing.expectEqual(@as(usize, 1), notes.value.events.len);
    try testing.expectEqual(@as(u32, 9), notes.value.events[0].frame);
}

test "capture notes: where the output stood still lies beside the recording, and the next one begins anew" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();
    for ([_]i64{ 25, 0 }, [_][]const u8{ "run_s.raw", "run_t.raw" }, [_][]const u8{ "run_s.events.json", "run_t.events.json" }) |stood_ms, name, beside| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        writer.blockAt(1, 48_000.0); // no capture: nothing to note
        try testing.expect(writer.request(try tmpCapturePath(&tmp, &path_buf, name), 160)); // 60 blocks
        const silence = [_]f32{0.0} ** 128;
        for (0..60) |k| {
            writer.startBlock();
            writer.blockAt(@intCast(k * 2_666_667 + @as(u64, if (k < 30) 0 else @intCast(stood_ms * std.time.ns_per_ms))), 48_000.0);
            writer.push(&silence, &silence, 48_000);
        }
        try waitForIdle(writer);
        const notes = try notesOf(&tmp, beside);
        defer notes.deinit();
        try testing.expectEqual(@as(u32, if (stood_ms == 0) 0 else 1), notes.value.stood.count);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(stood_ms)), notes.value.stood.longest_ms, 0.01);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(stood_ms)), notes.value.stood.total_ms, 0.01);
        try testing.expectEqual(@as(u32, if (stood_ms == 0) 0 else 30 * 128), notes.value.stood.longest_frame);
    }
}

test "capture notes: one more than there is room for makes the recording a failed one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();
    for ([_]usize{ 0, 1 }, [_][]const u8{ "run_full.raw", "run_over.raw" }) |more, name| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        try testing.expect(writer.request(try tmpCapturePath(&tmp, &path_buf, name), 8));
        writer.startBlock();
        for (0..CaptureWriter.MAX_EVENTS + more) |_| writer.notesPlaced(&.{.{ .bytes = .{ 0x90, 60, 100 }, .at = 0 }});
        writer.push(&([_]f32{0.0} ** 128), &([_]f32{0.0} ** 128), 48_000);
        for (0..2) |_| renderBlock(writer, &.{});
        try waitForIdle(writer);
        try testing.expectEqual(if (more == 0) CaptureWriter.Result.complete else .incomplete, writer.lastResult());
    }
    try tmp.dir.access("run_full.ready", .{});
    try tmp.dir.access("run_over.failed", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access("run_over.ready", .{}));
    const notes = try notesOf(&tmp, "run_over.events.json");
    defer notes.deinit();
    try testing.expectEqual(@as(u32, 1), notes.value.dropped);
}

test "capture notes: a recording whose notes cannot be written is a failed one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpCapturePath(&tmp, &path_buf, "run_d.raw");
    try tmp.dir.makeDir("run_d.events.json"); // no file can be there
    const writer = try testing.allocator.create(CaptureWriter);
    defer testing.allocator.destroy(writer);
    writer.* = .{};
    try writer.start();
    defer writer.stop();
    try testing.expect(writer.request(path, 8));
    for (0..3) |_| renderBlock(writer, &.{});
    try waitForIdle(writer);
    try testing.expectEqual(CaptureWriter.Result.incomplete, writer.lastResult());
    try testing.expectError(error.FileNotFound, tmp.dir.access("run_d.ready", .{}));
}
