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
const mpe = @import("../engine/mpe.zig");

/// How often MIDI was lost since the engine started, for the meters beside
/// the xruns: a device ran over before it was read, or a message found no
/// room on its way to the audio thread.
pub var losses = std.atomic.Value(u32).init(0);

/// How a reader hands its messages to the queue of the audio thread. That
/// has room for a few hundred, the device behind the reader for thousands:
/// the reader waits for room, and what comes waits in the device. One for
/// each reader's thread.
pub const Patience = struct {
    /// Nobody took anything out for `LIMIT_MS`: the audio stands still. No
    /// more waiting until there is room again, or the reader would not end.
    given_up: bool = false,

    /// Longer than the longest block (8192 frames at 44.1 kHz are 186 ms).
    const LIMIT_MS = 500;

    /// False when the message found no room.
    pub fn hand_over(self: *Patience, queue: anytype, item: anytype) bool {
        var waited: usize = 0;
        while (!queue.push(item)) : (waited += 1) {
            if (self.given_up or waited == LIMIT_MS) {
                self.given_up = true;
                return false;
            }
            std.Thread.sleep(std.time.ns_per_ms);
        }
        self.given_up = false;
        return true;
    }
};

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

/// What the engine has heard a device hold: its keys, and by channel its
/// sustain pedals, bent pitch wheels, the pressure on its keys, its
/// modulation wheels and its slides (controller 74). Nobody else lets go of
/// them once it is gone.
const Held = struct {
    keys: [16]u128 = @splat(0),
    pedals: u16 = 0,
    bent: u16 = 0,
    pressed: u16 = 0,
    modulated: u16 = 0,
    slid: u16 = 0,

    const MOD_WHEEL = 1;
    const MOD_WHEEL_FINE = 33;
    const PEDAL = 64;
    const SLIDE = 74;
    const RESET_ALL_CONTROLLERS = 121;

    fn mark(set: *u16, channel: u16, held: bool) void {
        if (held) set.* |= channel else set.* &= ~channel;
    }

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
            .control_change => switch (event.data1) {
                PEDAL => mark(&self.pedals, channel, event.data2 >= 64),
                MOD_WHEEL => mark(&self.modulated, channel, event.data2 > 0),
                SLIDE => mark(&self.slid, channel, event.data2 != 64),
                MOD_WHEEL_FINE => if (event.data2 > 0) mark(&self.modulated, channel, true),
                else => {},
            },
            .channel_aftertouch => mark(&self.pressed, channel, event.data1 > 0),
            .pitch_bend => mark(&self.bent, channel, event.data1 != 0 or event.data2 != 64),
            else => {},
        }
    }

    /// `all`: the modulation wheel goes back as well, when the device is gone
    /// and nobody will turn it, or when the audio stood still and where it was
    /// turned meanwhile is lost. After a loss in the device it stays, it is
    /// where the player has left it. A key that another source holds on the
    /// same channel ends too, as with any note-off. False when a
    /// message found no room: what it lets go of is held still, for the next
    /// try.
    fn let_go(self: *Held, handler: jack_mod.MidiEventFn, all: bool) bool {
        for (&self.keys, 0..) |*keys, c| {
            const channel: u4 = @intCast(c);
            while (keys.* != 0) : (keys.* &= keys.* - 1) {
                if (!handler(.{ .time = 0, .status = .note_off, .channel = channel, .data1 = @intCast(@ctz(keys.*)), .data2 = 0 })) return false;
            }
            const bit = @as(u16, 1) << channel;
            if (all) {
                if ((self.pedals | self.bent | self.pressed | self.modulated) & bit != 0) {
                    if (!handler(.{ .time = 0, .status = .control_change, .channel = channel, .data1 = RESET_ALL_CONTROLLERS, .data2 = 0 })) return false;
                    for ([_]*u16{ &self.pedals, &self.bent, &self.pressed, &self.modulated }) |set| mark(set, bit, false);
                }
                // Reset All Controllers leaves the slide as it is (RP-015).
                // A message of the engine's own: outside MPE controller 74
                // is any knob, and nobody has turned it.
                if (self.slid & bit != 0) {
                    if (!handler(.{ .time = 0, .status = .system, .channel = 15, .data1 = mpe.SLIDE_RESTS, .data2 = channel })) return false;
                    mark(&self.slid, bit, false);
                }
                continue;
            }
            if (self.pedals & bit != 0) {
                if (!handler(.{ .time = 0, .status = .control_change, .channel = channel, .data1 = PEDAL, .data2 = 0 })) return false;
                mark(&self.pedals, bit, false);
            }
            if (self.bent & bit != 0) {
                if (!handler(.{ .time = 0, .status = .pitch_bend, .channel = channel, .data1 = 0, .data2 = 64 })) return false;
                mark(&self.bent, bit, false);
            }
            if (self.pressed & bit != 0) {
                if (!handler(.{ .time = 0, .status = .channel_aftertouch, .channel = channel, .data1 = 0, .data2 = 0 })) return false;
                mark(&self.pressed, bit, false);
            }
        }
        return true;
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
    // A message found no room, the audio stood still. It may have been the
    // end of a note, or a wheel on its way back: what the engine holds is let
    // go as soon as there is room, or it would sound on for good.
    var behind = false;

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
                if (behind) behind = !held.let_go(handler, true);
                if (behind or !handler(event)) {
                    behind = true;
                    _ = losses.fetchAdd(1, .release);
                    continue;
                }
                held.take(event);
            }
            continue;
        }
        // A device that ran over does not say so in its answer. It is asked
        // when all it had kept is read. What is missing was behind that,
        // unless it took bytes again before: then the gap has gone by, and
        // until here what followed it was read as if nothing were missing.
        if (is == .lost or (is == .nothing_yet and port.lost())) {
            // The status of a message or the end of an exclusive one may be
            // among what is missing: what comes now has to begin with a status
            // again, or the data of an exclusive message comes out as notes.
            // And a key let go: the note would sound on for good.
            parser = .{};
            if (!held.let_go(handler, false)) behind = true;
            _ = losses.fetchAdd(1, .release);
            std.debug.print("{s}: MIDI came faster than it was read, some of it is lost\n", .{who});
            continue;
        }
        if (is == .gone or failed) {
            std.debug.print("{s}: the MIDI device is gone ({d}), its keys are let go\n", .{ who, answer });
            // Until there is room for it: nobody else will.
            while (!held.let_go(handler, true) and running.load(.acquire)) std.Thread.sleep(10 * std.time.ns_per_ms);
            return;
        }
        // Nothing more may come: the keys were let go while the audio stood.
        if (behind) behind = !held.let_go(handler, true);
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

/// Held by the tests that lose something: `losses` is one for all of them,
/// and they run beside each other.
var counting: std.Thread.Mutex = .{};

/// A port that answers as it is told, and then as a device that is gone.
const Script = struct {
    steps: []const Step,
    /// What it answers behind its steps.
    last: c_long,
    fds: []std.posix.pollfd,
    running: *std.atomic.Value(bool),
    at: usize = 0,
    reads: usize = 0,
    looked: usize = 0,

    const Step = union(enum) {
        bytes: []const u8,
        answer: c_long,
        ran_over,
        /// Which of the messages to come find no room, the next one in the
        /// lowest bit. No answer of its own.
        refuse: u32,
        /// Nothing yet, and how much was heard by now.
        look,
    };
    const AGAIN: c_long = -@as(c_long, @intFromEnum(std.posix.E.AGAIN));
    /// A reader that goes round without a pause is stopped here.
    const ENOUGH = 1000;

    fn read(self: *Script, buf: []u8) c_long {
        self.reads += 1;
        if (self.reads >= ENOUGH) self.running.store(false, .release);
        while (self.at < self.steps.len and self.steps[self.at] == .refuse) : (self.at += 1) heard.refused = self.steps[self.at].refuse;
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
            .look => {
                self.looked = heard.count;
                self.at += 1;
                return AGAIN;
            },
            .refuse => unreachable,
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
        threadlocal var refused: u32 = 0;
        fn take(event: jack_mod.MidiEvent) bool {
            defer refused >>= 1;
            if (refused & 1 != 0) return false;
            events[count] = .{ @as(u8, @intFromEnum(event.status)) << 4 | event.channel, event.data1, event.data2 };
            count += 1;
            return true;
        }
    };

    /// Reads it to its end. Its wait is one on a pipe nobody holds the other
    /// end of, which the kernel answers as it does for a device pulled out.
    fn run(steps: []const Step, last: c_long) !struct { reads: usize, looked: usize, events: []const [3]u8 } {
        const pipe = try std.posix.pipe();
        defer std.posix.close(pipe[0]);
        std.posix.close(pipe[1]);
        var fds = [_]std.posix.pollfd{.{ .fd = pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
        var running = std.atomic.Value(bool).init(true);
        var port = Script{ .steps = steps, .last = last, .fds = &fds, .running = &running };
        heard.count = 0;
        heard.refused = 0;
        @import("raw_midi_in.zig").read(&port, heard.take, &running, "test");
        return .{ .reads = port.reads, .looked = port.looked, .events = heard.events[0..heard.count] };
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

test "raw MIDI: a device pulled out leaves no key down, no pedal, no bent pitch, no pressure, no modulation and no slide" {
    const got = try Script.run(&.{
        .{ .bytes = &.{ 0x90, 60, 100, 64, 100, 64, 0 } }, // 64 let go by a velocity of 0
        .{ .bytes = &.{ 0x93, 127, 1, 0x93, 0, 1, 0x83, 0, 0 } },
        .{ .bytes = &.{ 0xB0, 64, 127, 0xB1, 64, 127, 0xB1, 64, 0, 0xB1, 7, 90 } }, // 0 a pedal, 1 nothing
        .{ .bytes = &.{ 0xE3, 0, 96, 0xE2, 5, 64, 0xE2, 0, 64 } }, // 3 a bent pitch, 2 nothing
        .{ .bytes = &.{ 0xD4, 80, 0xD5, 80, 0xD5, 0 } }, // 4 pressure, 5 nothing
        .{ .bytes = &.{ 0xB6, 1, 30, 0xB7, 1, 30, 0xB7, 1, 0 } }, // 6 modulation, 7 nothing
        .{ .bytes = &.{ 0xB8, 74, 90, 0xB9, 74, 90, 0xB9, 74, 64 } }, // 8 a slide, 9 nothing
    }, -19);
    try testing.expectEqualSlices([3]u8, &.{
        .{ 0x80, 60, 0 },  .{ 0xB0, 121, 0 }, .{ 0x83, 127, 0 },
        .{ 0xB3, 121, 0 }, .{ 0xB4, 121, 0 }, .{ 0xB6, 121, 0 },
        .{ 0xFF, 2, 8 },
    }, got.events[22..]);
}

test "raw MIDI: a note whose end found no room, the audio standing still, is let go as soon as there is room" {
    counting.lock();
    defer counting.unlock();
    const down = [_]u8{ 0x90, 60, 100, 0x91, 64, 100, 0xE0, 0, 96 };
    const up = [_]u8{ 0x80, 60, 0, 0xE0, 0, 64 };
    const ends = [_][3]u8{ .{ 0x80, 60, 0 }, .{ 0xB0, 121, 0 }, .{ 0x81, 64, 0 } };
    // Another message comes: they go before it. With the third refused as
    // well, or room for one of them only: the rest goes when there is room
    // again, none of them twice.
    for ([_]u32{ 0b11, 0b111, 0b1011 }) |refused| {
        const before = losses.load(.acquire);
        const got = try Script.run(&.{ .{ .bytes = &down }, .{ .refuse = refused }, .{ .bytes = &up }, .{ .bytes = &.{ 0x92, 67, 100 } }, .{ .bytes = &.{ 0x92, 69, 100 } } }, -19);
        // The message that waits behind one that lets go is lost with it.
        try testing.expectEqual(before + @popCount(refused), losses.load(.acquire));
        try testing.expectEqualSlices([3]u8, &ends, got.events[3..6]);
        try testing.expectEqualSlices([3]u8, if (refused == 0b11)
            &.{ .{ 0x92, 67, 100 }, .{ 0x92, 69, 100 }, .{ 0x82, 67, 0 }, .{ 0x82, 69, 0 } }
        else
            &.{ .{ 0x92, 69, 100 }, .{ 0x82, 69, 0 } }, got.events[6..]);
    }
    // Nothing more comes: they go all the same.
    const still = try Script.run(&.{ .{ .bytes = &down }, .{ .refuse = 0b11 }, .{ .bytes = &up }, .{ .answer = Script.AGAIN }, .look }, -19);
    try testing.expectEqual(@as(usize, 6), still.looked);
    try testing.expectEqualSlices([3]u8, &ends, still.events[3..]);
    // The device is pulled out meanwhile: its reader stays for as long.
    const pulled = try Script.run(&.{ .{ .bytes = &down }, .{ .refuse = 0b111111 }, .{ .bytes = &up } }, -19);
    try testing.expectEqualSlices([3]u8, &ends, pulled.events[3..]);
}

test "raw MIDI: after a loss the pedal, the pitch wheel and the pressure go to their rest, the modulation wheel stays" {
    counting.lock();
    defer counting.unlock();
    const got = try Script.run(&.{
        .{ .bytes = &.{ 0xB0, 64, 127, 0xE0, 0, 96, 0xD0, 80, 0xB0, 1, 30 } },
        .ran_over,
        .{ .bytes = &.{ 0x90, 62, 100, 0x80, 62, 0 } },
    }, -19);
    try testing.expectEqualSlices([3]u8, &.{
        .{ 0xB0, 64, 0 },   .{ 0xE0, 0, 64 }, .{ 0xD0, 0, 0 },
        .{ 0x90, 62, 100 }, .{ 0x80, 62, 0 }, .{ 0xB0, 121, 0 },
    }, got.events[4..]);
}

test "raw MIDI: more messages at once than the audio thread's queue holds all arrive, in order, and without an audio thread the reader does not wait for good" {
    counting.lock();
    defer counting.unlock();
    const Queue = @import("../platform/midi_inbox.zig").BoundedQueue(u32, 256);
    const MESSAGES = 2000;
    const queue = try testing.allocator.create(Queue);
    defer testing.allocator.destroy(queue);
    queue.* = .{};
    const audio = struct {
        /// Empties the queue once a block of 3 ms, as the callback does.
        fn run(q: *Queue, in_order: *usize, end: *const std.atomic.Value(bool)) void {
            while (true) {
                const last = end.load(.acquire);
                while (q.pop()) |n| {
                    if (n == in_order.*) in_order.* += 1;
                }
                if (last) return;
                std.Thread.sleep(3 * std.time.ns_per_ms);
            }
        }
    };
    var in_order: usize = 0;
    var end = std.atomic.Value(bool).init(false);
    var patience: Patience = .{};
    {
        const thread = try std.Thread.spawn(.{}, audio.run, .{ queue, &in_order, &end });
        defer {
            end.store(true, .release);
            thread.join();
        }
        for (0..MESSAGES) |n| try testing.expect(patience.hand_over(queue, @as(u32, @intCast(n))));
    }
    try testing.expectEqual(@as(usize, MESSAGES), in_order);

    // Nobody empties it: it waits once, not for each message.
    for (0..256) |n| try testing.expect(patience.hand_over(queue, @as(u32, @intCast(n))));
    try testing.expect(!patience.hand_over(queue, 256));
    try testing.expect(patience.given_up);
    var timer = try std.time.Timer.start();
    for (0..20) |_| try testing.expect(!patience.hand_over(queue, 257));
    try testing.expect(timer.read() < 20 * Patience.LIMIT_MS * std.time.ns_per_ms / 2);
    // There is room again: it waits again.
    _ = queue.pop();
    try testing.expect(patience.hand_over(queue, 258));
    try testing.expect(!patience.given_up);
}

test "raw MIDI: after a loss the rest of a broken exclusive message is no note, and the keys that were down are let go" {
    counting.lock();
    defer counting.unlock();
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
