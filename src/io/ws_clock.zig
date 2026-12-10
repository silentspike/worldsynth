//! What the MIDI clock that comes into the standalone says, to the clients
//! (midi_clock.zig).
//!
//! - `{"cmd":"clock_get"}`.
//! - Reply, and push to every client when it changes:
//!   `{"type":"clock_state","available":true,"heard":true,"running":false,
//!   "bpm":120.0,"dropped":0}`
//!   (`available` false in a plugin: the host's transport is the clock
//!   there; `heard` a clock comes in; `running` it was started and not
//!   stopped; `dropped` messages that came while no audio ran and had no
//!   place, midi_clock.Inbox).

const std = @import("std");
const midi_clock = @import("midi_clock.zig");

pub const ROOM: usize = 160;

/// What is told about: the clock and the inboxes its messages go through.
pub const Source = struct {
    clock: *const midi_clock.ClockIn = &midi_clock.input,
    device: *midi_clock.Inbox = &midi_clock.device,
    clients: *midi_clock.Inbox = &midi_clock.clients,
};

/// The message; its length in `buf`. `source` null: no clock here (a plugin).
pub fn format_state(source: ?Source, now_ns: i64, buf: []u8) usize {
    var heard = false;
    var running = false;
    var bpm: f64 = 0.0;
    var dropped: u32 = 0;
    if (source) |s| {
        const clock = s.clock.read() orelse return 0;
        heard = clock.heard_at(now_ns);
        running = heard and clock.running;
        if (heard) bpm = clock.bpm();
        dropped = s.device.dropped.load(.monotonic) +| s.clients.dropped.load(.monotonic);
    }
    const out = std.fmt.bufPrint(buf, "{{\"type\":\"clock_state\",\"available\":{},\"heard\":{},\"running\":{},\"bpm\":{d:.1},\"dropped\":{d}}}", .{ source != null, heard, running, bpm, dropped }) catch return 0;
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
        "{\"type\":\"clock_state\",\"available\":false,\"heard\":false,\"running\":false,\"bpm\":0.0,\"dropped\":0}",
        buf[0..format_state(null, 0, &buf)],
    );
    var clock = midi_clock.ClockIn{};
    var device = midi_clock.Inbox{};
    var clients = midi_clock.Inbox{};
    const source = Source{ .clock = &clock, .device = &device, .clients = &clients };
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
                try std.fmt.bufPrint(&want, "{{\"type\":\"clock_state\",\"available\":true,\"heard\":{},\"running\":{},\"bpm\":{s},\"dropped\":0}}", .{ heard, running, bpm }),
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
