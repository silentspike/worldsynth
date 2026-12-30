//! The MIDI clock that comes into the standalone (midi_clock.zig), to the
//! clients: what it says, whether the synth follows it, whether it sends
//! one, and the file the two switches are kept in.
//!
//! - `{"cmd":"clock_set","follow":true,"send":false,"save":true}`: each field optional;
//!   `save` false keeps the file as it is (tests, tools).
//! - `{"cmd":"clock_get"}`.
//! - Reply, and push to every client when it changes:
//!   `{"type":"clock_state","available":true,"follow":true,"send":false,
//!   "port":false,"heard":true,
//!   "leading":true,"running":false,"bpm":120.0,"dropped":0}`
//!   (`available` false in a plugin: the host's transport is the clock
//!   there; `heard` a clock comes in; `leading` it leads the tempo;
//!   `send` one is sent, `port` there is a MIDI output for it;
//!   `running` it was started and not stopped; `dropped` messages that came
//!   while no audio ran and had no place, midi_clock.Inbox).

const std = @import("std");
const midi_clock = @import("midi_clock.zig");
const instance = @import("instance.zig");

pub const ROOM: usize = 240;

/// What is told about: the clock, the inboxes its messages go through, the
/// switches, whether the last block followed it, and whether the output of
/// the clock sent is open (null: nothing sends).
pub const Source = struct {
    clock: *const midi_clock.ClockIn = &midi_clock.input,
    device: *midi_clock.Inbox = &midi_clock.device,
    clients: *midi_clock.Inbox = &midi_clock.clients,
    follow: *std.atomic.Value(bool) = &midi_clock.follow,
    leading: *const std.atomic.Value(bool) = &midi_clock.leading,
    send: *std.atomic.Value(bool) = &midi_clock.send,
    port_open: ?*const std.atomic.Value(bool) = null,
};

/// A `clock_set` command's fields.
pub const Change = struct { follow: ?bool = null, send: ?bool = null, save: bool = true };

/// What the file says; null where it does not.
pub const Settings = struct { follow: ?bool = null, send: ?bool = null };

/// Null when it is no JSON object with fields of these kinds.
pub fn parse_set(data: []const u8) ?Change {
    var arena_buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    return std.json.parseFromSliceLeaky(Change, fba.allocator(), data, .{ .ignore_unknown_fields = true }) catch null;
}

/// Apply `change`, and keep it in `path` unless it says not to. False when
/// it applies but could not be kept: the next start has the switch as it
/// was, and whoever set it is told.
pub fn set(source: Source, change: Change, path: ?[]const u8) bool {
    if (change.follow) |on| source.follow.store(on, .release);
    if (change.send) |on| source.send.store(on, .release);
    if (!change.save) return true;
    const p = path orelse return true;
    save(p, source.follow.load(.acquire), source.send.load(.acquire)) catch |err| {
        std.log.warn("clock: could not save {s}: {s}", .{ p, @errorName(err) });
        return false;
    };
    return true;
}

/// `~/.config/worldsynth/clock` (`clock-NAME` for a named instance).
pub fn default_path(buf: []u8) ?[]const u8 {
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = blk: {
        if (std.posix.getenv("XDG_CONFIG_HOME")) |config| {
            if (config.len > 0) break :blk std.fmt.bufPrint(&base_buf, "{s}/worldsynth/clock", .{config}) catch return null;
        }
        const home = std.posix.getenv("HOME") orelse return null;
        break :blk std.fmt.bufPrint(&base_buf, "{s}/.config/worldsynth/clock", .{home}) catch return null;
    };
    return instance.current.path(buf, base, "") catch null;
}

/// The switches as the file has them; lines it does not know are passed over.
pub fn load(path: []const u8) Settings {
    var said = Settings{};
    var buf: [256]u8 = undefined;
    const text = std.fs.cwd().readFile(path, &buf) catch return said;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "follow 1")) said.follow = true;
        if (std.mem.eql(u8, line, "follow 0")) said.follow = false;
        if (std.mem.eql(u8, line, "send 1")) said.send = true;
        if (std.mem.eql(u8, line, "send 0")) said.send = false;
    }
    return said;
}

/// The switches as they were left, at the start.
pub fn restore(source: Source, path: []const u8) void {
    const said = load(path);
    if (said.follow) |on| source.follow.store(on, .release);
    if (said.send) |on| source.send.store(on, .release);
}

/// Written whole: to a file beside it, then renamed over it.
fn save(path: []const u8, follow: bool, send: bool) !void {
    if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.new", .{path});
    var text_buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buf, "follow {d}\nsend {d}\n", .{ @intFromBool(follow), @intFromBool(send) });
    try std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = text });
    try std.fs.cwd().rename(tmp, path);
}

/// The message; its length in `buf`. `source` null: no clock here (a plugin).
pub fn format_state(source: ?Source, now_ns: i64, buf: []u8) usize {
    var follow = false;
    var send = false;
    var port = false;
    var heard = false;
    var leading = false;
    var running = false;
    var bpm: f64 = 0.0;
    var dropped: u32 = 0;
    if (source) |s| {
        const clock = s.clock.read() orelse return 0;
        follow = s.follow.load(.acquire);
        send = s.send.load(.acquire);
        port = if (s.port_open) |open| open.load(.acquire) else false;
        heard = clock.heard_at(now_ns);
        leading = s.leading.load(.monotonic);
        running = heard and clock.running;
        if (heard) bpm = clock.bpm();
        dropped = s.device.dropped.load(.monotonic) +| s.clients.dropped.load(.monotonic);
    }
    const out = std.fmt.bufPrint(buf, "{{\"type\":\"clock_state\",\"available\":{},\"follow\":{},\"send\":{},\"port\":{},\"heard\":{},\"leading\":{},\"running\":{},\"bpm\":{d:.1},\"dropped\":{d}}}", .{ source != null, follow, send, port, heard, leading, running, bpm, dropped }) catch return 0;
    return out.len;
}

/// Pushes `clock_state` when what it says changed (a clock came or went,
/// started or stopped, its tempo moved by a tenth); the metering thread
/// calls it each period.
pub const Pusher = struct {
    last: [ROOM]u8 = undefined,
    last_len: usize = 0,

    pub fn tick(self: *Pusher, source: Source, now_ns: i64, ctx: anytype, comptime send_all: anytype) void {
        var buf: [ROOM]u8 = undefined;
        const len = format_state(source, now_ns, &buf);
        if (len == 0 or std.mem.eql(u8, buf[0..len], self.last[0..self.last_len])) return;
        @memcpy(self.last[0..len], buf[0..len]);
        self.last_len = len;
        send_all(ctx, buf[0..len]);
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "clock state: none in a plugin; a clock that comes is told with its tempo, each change once, and its end" {
    var buf: [ROOM]u8 = undefined;
    try testing.expectEqualStrings(
        "{\"type\":\"clock_state\",\"available\":false,\"follow\":false,\"send\":false,\"port\":false,\"heard\":false,\"leading\":false,\"running\":false,\"bpm\":0.0,\"dropped\":0}",
        buf[0..format_state(null, 0, &buf)],
    );
    var clock = midi_clock.ClockIn{};
    var device = midi_clock.Inbox{};
    var clients = midi_clock.Inbox{};
    var follow = std.atomic.Value(bool).init(true);
    var leading = std.atomic.Value(bool).init(false);
    var sending = std.atomic.Value(bool).init(false);
    const source = Source{ .clock = &clock, .device = &device, .clients = &clients, .follow = &follow, .leading = &leading, .send = &sending };
    const Sink = struct {
        count: usize = 0,
        last: [ROOM]u8 = undefined,
        len: usize = 0,
        fn send(self: *@This(), msg: []const u8) void {
            self.count += 1;
            @memcpy(self.last[0..msg.len], msg);
            self.len = msg.len;
        }
        fn says(self: *const @This(), heard: bool, running: bool, bpm: []const u8) !void {
            var want: [ROOM]u8 = undefined;
            try testing.expectEqualStrings(
                try std.fmt.bufPrint(&want, "{{\"type\":\"clock_state\",\"available\":true,\"follow\":true,\"send\":false,\"port\":false,\"heard\":{},\"leading\":false,\"running\":{},\"bpm\":{s},\"dropped\":0}}", .{ heard, running, bpm }),
                self.last[0..self.len],
            );
        }
    };
    var sink = Sink{};
    var pusher = Pusher{};
    pusher.tick(source, 0, &sink, Sink.send);
    try sink.says(false, false, "0.0");
    // A beat and a half at 125 bpm (20 ms a tick), not started.
    var t: i64 = std.time.ns_per_s;
    for (0..36) |_| {
        _ = clock.feed(0xF8, t);
        pusher.tick(source, t, &sink, Sink.send);
        t += 20 * std.time.ns_per_ms;
    }
    try sink.says(true, false, "125.0");
    const told = sink.count;
    // Steady: nothing to say.
    for (0..48) |_| {
        _ = clock.feed(0xF8, t);
        pusher.tick(source, t, &sink, Sink.send);
        t += 20 * std.time.ns_per_ms;
    }
    try testing.expectEqual(told, sink.count);
    _ = clock.feed(0xFA, t);
    pusher.tick(source, t, &sink, Sink.send);
    try sink.says(true, true, "125.0");
    // It stops coming: said once.
    pusher.tick(source, t + std.time.ns_per_s, &sink, Sink.send);
    pusher.tick(source, t + 2 * std.time.ns_per_s, &sink, Sink.send);
    try sink.says(false, false, "0.0");
    try testing.expectEqual(told + 2, sink.count);
}

test "clock state: the switch is set, told and kept; save false leaves the file as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/cfg/clock", .{dir});
    var clock = midi_clock.ClockIn{};
    var device = midi_clock.Inbox{};
    var clients = midi_clock.Inbox{};
    var follow = std.atomic.Value(bool).init(true);
    var leading = std.atomic.Value(bool).init(true);
    var sending = std.atomic.Value(bool).init(false);
    const source = Source{ .clock = &clock, .device = &device, .clients = &clients, .follow = &follow, .leading = &leading, .send = &sending };
    try testing.expectEqual(Settings{}, load(path));

    try testing.expect(set(source, parse_set("{\"cmd\":\"clock_set\",\"follow\":false,\"save\":false}").?, path));
    try testing.expect(!follow.load(.acquire));
    try testing.expectEqual(Settings{}, load(path));
    var buf: [ROOM]u8 = undefined;
    const said = buf[0..format_state(source, 0, &buf)];
    try testing.expect(std.mem.indexOf(u8, said, "\"follow\":false") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\"leading\":true") != null);

    for ([_]bool{ true, false, true }) |on| {
        try testing.expect(set(source, .{ .follow = on }, path));
        try testing.expectEqual(Settings{ .follow = on, .send = false }, load(path));
    }
    try testing.expect(parse_set("not json") == null);
    try testing.expect(parse_set("{\"follow\":7}") == null);
    // One switch set leaves the other as it is.
    try testing.expect(set(source, parse_set("{\"cmd\":\"clock_set\",\"send\":true}").?, path));
    try testing.expectEqual(Settings{ .follow = true, .send = true }, load(path));
    try testing.expect(std.mem.indexOf(u8, buf[0..format_state(source, 0, &buf)], "\"send\":true,\"port\":false") != null);
    var open = std.atomic.Value(bool).init(true);
    var with_port = source;
    with_port.port_open = &open;
    try testing.expect(std.mem.indexOf(u8, buf[0..format_state(with_port, 0, &buf)], "\"send\":true,\"port\":true") != null);
    // A file of a build that knows more, and one that says nothing of it.
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = "relay 1\r\nsend 1\r\nfollow 0\r\n" });
    try testing.expectEqual(Settings{ .follow = false, .send = true }, load(path));
    restore(source, path);
    try testing.expect(!follow.load(.acquire) and sending.load(.acquire));
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = "follow maybe\n" });
    try testing.expectEqual(Settings{}, load(path));
    // A folder of the path is a file: it applies, and that it is not kept is said.
    var bad_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bad = try std.fmt.bufPrint(&bad_buf, "{s}/clock", .{path});
    try testing.expect(!set(source, .{ .follow = false }, bad));
    try testing.expect(!follow.load(.acquire));
}

test "clock state: the longest message fits its room" {
    var clock = midi_clock.ClockIn{};
    var device = midi_clock.Inbox{ .dropped = std.atomic.Value(u32).init(std.math.maxInt(u32)) };
    var clients = midi_clock.Inbox{};
    var off = std.atomic.Value(bool).init(false);
    // The fastest clock there is (midi_clock.MAX_BPM), every flag but `heard` at its longer word.
    var t: i64 = std.time.ns_per_s;
    for (0..48) |_| {
        _ = clock.feed(0xF8, t);
        t += 500 * std.time.ns_per_us;
    }
    var buf: [ROOM]u8 = undefined;
    const len = format_state(.{ .clock = &clock, .device = &device, .clients = &clients, .follow = &off, .leading = &off, .send = &off }, t, &buf);
    try testing.expect(len > 0 and buf[len - 1] == '}');
    try testing.expect(std.mem.indexOf(u8, buf[0..len], "\"dropped\":4294967295") != null);
}
