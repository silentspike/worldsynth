//! Reads a raw MIDI port until it is told to stop or the device is gone.
//!
//! A device that is pulled out answers at once from then on, with an error
//! or with nothing and a wait that does not wait: the reader went round
//! without a pause, at real-time priority, and the keys that were down at
//! that moment sounded on for good. It ends now, and lets go of them.
//!
//! The port is what has `read`, `lost` and `wait` (`alsa.zig` has the one
//! of a device), so the tests need none.

const std = @import("std");
const alsa = @import("alsa.zig");
const jack_mod = @import("jack.zig");
const midi_clock = @import("midi_clock.zig");
const midi_timing = @import("midi_timing.zig");

/// How often MIDI came faster than it was read since the engine started, for
/// the meters beside the xruns.
pub var losses = std.atomic.Value(u32).init(0);

const Answer = enum { bytes, nothing_yet, lost, gone };

/// What an answer of `snd_rawmidi_read` means.
fn meaning(answer: c_long) Answer {
    if (answer > 0) return .bytes;
    return switch (-answer) {
        0, @intFromEnum(std.posix.E.AGAIN), @intFromEnum(std.posix.E.INTR) => .nothing_yet,
        // The queue of a port ran over: the sequencer throws away what was
        // in it and says so once.
        @intFromEnum(std.posix.E.NOSPC), @intFromEnum(std.posix.E.PIPE) => .lost,
        else => .gone,
    };
}

/// What a device holds: its keys, its sustain pedals and its bent pitch
/// wheels, by channel. Nobody else lets go of them once it is gone.
const Held = struct {
    keys: [16]u128 = @splat(0),
    pedals: u16 = 0,
    bent: u16 = 0,

    const PEDAL = 64;

    fn take(self: *Held, event: jack_mod.MidiEvent) void {
        const key = @as(u128, 1) << event.data1;
        const channel = @as(u16, 1) << event.channel;
        switch (event.status) {
            .note_on => if (event.data2 > 0) {
                self.keys[event.channel] |= key;
            } else {
                self.keys[event.channel] &= ~key;
            },
            .note_off => self.keys[event.channel] &= ~key,
            .control_change => if (event.data1 == PEDAL) {
                if (event.data2 >= 64) self.pedals |= channel else self.pedals &= ~channel;
            },
            .pitch_bend => if (event.data1 != 0 or event.data2 != 64) {
                self.bent |= channel;
            } else {
                self.bent &= ~channel;
            },
            else => {},
        }
    }

    fn let_go(self: *Held, handler: jack_mod.MidiEventFn) void {
        for (&self.keys, 0..) |*keys, c| {
            const channel: u4 = @intCast(c);
            while (keys.* != 0) : (keys.* &= keys.* - 1) {
                handler(.{ .time = 0, .status = .note_off, .channel = channel, .data1 = @intCast(@ctz(keys.*)), .data2 = 0 });
            }
            const bit = @as(u16, 1) << channel;
            if (self.pedals & bit != 0) handler(.{ .time = 0, .status = .control_change, .channel = channel, .data1 = PEDAL, .data2 = 0 });
            if (self.bent & bit != 0) handler(.{ .time = 0, .status = .pitch_bend, .channel = channel, .data1 = 0, .data2 = 64 });
        }
        self.* = .{};
    }
};

/// Read MIDI from `port` until `running` falls or the device is gone, each
/// message handed on as it comes. `who` names the backend in the log.
pub fn read(port: anytype, handler: jack_mod.MidiEventFn, running: *const std.atomic.Value(bool), who: []const u8) void {
    var buf: [256]u8 = undefined;
    var parser: alsa.RawMidiParser = .{};
    var held: Held = .{};
    // The wait said that the device is gone. What it had sent comes first.
    var failed = false;

    while (running.load(.acquire)) {
        const answer = port.read(&buf);
        const is = meaning(answer);
        if (is == .bytes) {
            // The clock's bytes take their time here, as they come: the parser
            // drops them, and the Song Position Pointer's data with them.
            const now = midi_timing.nowNs();
            for (buf[0..@intCast(answer)]) |byte| {
                midi_clock.device.offer(byte, now);
                const message = parser.feed(byte) orelse continue;
                const event = jack_mod.MidiEvent.parse(0, message.bytes[0..message.len]) orelse continue;
                held.take(event);
                handler(event);
            }
            continue;
        }
        // A device that ran over does not say so in its answer. All that was
        // kept is read by then: what is missing was behind it.
        if (is == .lost or (is == .nothing_yet and port.lost())) {
            // The status of a message or the end of an exclusive one may be
            // among what is missing: what comes now has to begin with a status
            // again, or the data of an exclusive message comes out as notes.
            // And a key let go: the note would sound on for good.
            parser = .{};
            held.let_go(handler);
            _ = losses.fetchAdd(1, .release);
            std.debug.print("{s}: MIDI came faster than it was read, some of it is lost\n", .{who});
            continue;
        }
        if (is == .gone or failed) {
            std.debug.print("{s}: the MIDI device is gone ({d}), its keys are let go\n", .{ who, answer });
            held.let_go(handler);
            return;
        }
        failed = port.wait();
    }
}

/// Wait until one of `fds` has something, at most 100 ms, to look whether to
/// stop. True when the device behind them is gone: from then on no wait waits.
pub fn wait_for(fds: []std.posix.pollfd) bool {
    if (fds.len > 0) {
        if (std.posix.poll(fds, 100)) |_| {
            for (fds) |fd| if (fd.revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0) return true;
            return false;
        } else |_| {}
    }
    std.Thread.sleep(std.time.ns_per_ms);
    return false;
}

const testing = std.testing;

/// A port that answers as it is told, and then as a device that is gone.
const Script = struct {
    steps: []const Step,
    /// What it answers behind its steps.
    last: c_long,
    fds: []std.posix.pollfd,
    running: *std.atomic.Value(bool),
    at: usize = 0,
    reads: usize = 0,

    const Step = union(enum) { bytes: []const u8, answer: c_long, ran_over };
    const AGAIN: c_long = -@as(c_long, @intFromEnum(std.posix.E.AGAIN));
    /// A reader that goes round without a pause is stopped here.
    const ENOUGH = 1000;

    fn read(self: *Script, buf: []u8) c_long {
        self.reads += 1;
        if (self.reads >= ENOUGH) self.running.store(false, .release);
        if (self.at >= self.steps.len) return self.last;
        switch (self.steps[self.at]) {
            .bytes => |b| {
                @memcpy(buf[0..b.len], b);
                self.at += 1;
                return @intCast(b.len);
            },
            .answer => |a| {
                self.at += 1;
                return a;
            },
            .ran_over => return AGAIN,
        }
    }

    fn lost(self: *Script) bool {
        if (self.at >= self.steps.len or self.steps[self.at] != .ran_over) return false;
        self.at += 1;
        return true;
    }

    fn wait(self: *Script) bool {
        return wait_for(self.fds);
    }

    /// Each test's own: they run beside each other.
    const heard = struct {
        threadlocal var events: [32][3]u8 = undefined;
        threadlocal var count: usize = 0;
        fn take(event: jack_mod.MidiEvent) void {
            events[count] = .{ @as(u8, @intFromEnum(event.status)) << 4 | event.channel, event.data1, event.data2 };
            count += 1;
        }
    };

    /// Reads it to its end. Its wait is one on a pipe nobody holds the other
    /// end of, which the kernel answers as it does for a device pulled out.
    fn run(steps: []const Step, last: c_long) !struct { reads: usize, events: []const [3]u8 } {
        const pipe = try std.posix.pipe();
        defer std.posix.close(pipe[0]);
        std.posix.close(pipe[1]);
        var fds = [_]std.posix.pollfd{.{ .fd = pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
        var running = std.atomic.Value(bool).init(true);
        var port = Script{ .steps = steps, .last = last, .fds = &fds, .running = &running };
        heard.count = 0;
        @import("raw_midi_in.zig").read(&port, heard.take, &running, "test");
        return .{ .reads = port.reads, .events = heard.events[0..heard.count] };
    }
};

test "raw MIDI: a queue that ran over is told from one with nothing in it and from a device that is gone" {
    try testing.expectEqual(Answer.bytes, meaning(3));
    try testing.expectEqual(Answer.nothing_yet, meaning(0));
    try testing.expectEqual(Answer.nothing_yet, meaning(-11)); // EAGAIN
    try testing.expectEqual(Answer.nothing_yet, meaning(-4)); // EINTR
    try testing.expectEqual(Answer.lost, meaning(-28)); // ENOSPC
    try testing.expectEqual(Answer.gone, meaning(-19)); // ENODEV
}

test "raw MIDI: the reader of a device pulled out ends, whether the read says so or only the wait" {
    // The read fails: there is nothing to look for twice.
    try testing.expectEqual(@as(usize, 1), (try Script.run(&.{}, -19)).reads);
    // The read has nothing and the wait comes back at once, every time.
    try testing.expectEqual(@as(usize, 2), (try Script.run(&.{}, Script.AGAIN)).reads);
    // What it sent before is heard first.
    const late = try Script.run(&.{ .{ .answer = Script.AGAIN }, .{ .bytes = &.{ 0xB0, 7, 90 } } }, Script.AGAIN);
    try testing.expectEqualSlices([3]u8, &.{.{ 0xB0, 7, 90 }}, late.events);
}

test "raw MIDI: a device pulled out leaves no key down, no pedal and no bent pitch, and touches nothing it did not hold" {
    const got = try Script.run(&.{
        .{ .bytes = &.{ 0x90, 60, 100, 64, 100, 64, 0 } }, // 64 let go by a velocity of 0
        .{ .bytes = &.{ 0x93, 127, 1, 0x93, 0, 1, 0x83, 0, 0 } },
        .{ .bytes = &.{ 0xB0, 64, 127, 0xB3, 64, 127, 0xB3, 64, 0, 0xB0, 1, 90 } },
        .{ .bytes = &.{ 0xE3, 0, 96, 0xE0, 5, 64, 0xE0, 0, 64 } },
    }, -19);
    try testing.expectEqualSlices([3]u8, &.{ .{ 0x80, 60, 0 }, .{ 0xB0, 64, 0 }, .{ 0x83, 127, 0 }, .{ 0xE3, 0, 64 } }, got.events[13..]);
}

test "raw MIDI: after a loss the rest of a broken exclusive message is no note, and the keys that were down are let go" {
    // As a port says it in its answer, and as a device counts it; with the
    // message's begin still there, and lost: its data then follow a note's
    // status, which holds for what comes without one.
    for ([_]Script.Step{ .{ .answer = -28 }, .ran_over }) |loss| for ([_][]const u8{ &.{ 0x90, 60, 100, 0xF0, 1, 2 }, &.{ 0x90, 60, 100 } }) |kept| {
        const before = losses.load(.acquire);
        const got = try Script.run(&.{
            .{ .bytes = kept },
            loss,
            .{ .bytes = &.{ 0x3C, 0x64, 0xF7, 0x90, 62, 100, 0x80, 62, 0 } },
        }, -19);
        try testing.expectEqualSlices([3]u8, &.{ .{ 0x90, 60, 100 }, .{ 0x80, 60, 0 }, .{ 0x90, 62, 100 }, .{ 0x80, 62, 0 } }, got.events);
        try testing.expectEqual(before + 1, losses.load(.acquire));
    };
}
