const std = @import("std");

// ── MPE and high-resolution velocity on the MIDI input (#541) ─────────
// MIDI Polyphonic Expression, M1-100-UM v1.1 (2022): a zone is a manager
// channel and the member channels next to it, lower zone manager 1 and
// members from 2 up, upper zone manager 16 and members from 15 down. Every
// note is played on a member channel of its own, so the pitch bend, the
// channel pressure and controller 74 of that channel belong to that note.
// What comes on the manager channel belongs to every note of the zone.
//
// - The MPE Configuration Message (RPN 6 on a manager channel, the number
//   of members) sets a zone; zero switches it off. The notes that sound are
//   let go then (the specification asks for it), member bend ranges go to
//   48 semitones.
// - RPN 0 on a member channel sets the bend range of the zone's members.
// - Controller 88 (CA-031) gives the seven low bits of the velocity of the
//   next note on its channel: 14 bits, 16256 steps instead of 127. This
//   holds without MPE as well.
//
// This file turns MIDI into what it means; the engine does it.

/// The engine's own message, the second byte behind a System Reset (which has
/// none in MIDI): the slide of the channel in the third rests, where that is
/// a member's. A device that is gone left it, and a controller that never
/// sends one began off the middle.
pub const SLIDE_RESTS: u8 = 2;

pub const Zone = enum(u1) { lower = 0, upper = 1 };

pub const Role = union(enum) {
    /// No zone has this channel: an ordinary channel.
    outside,
    manager: Zone,
    member: Zone,
};

pub const ChannelState = struct {
    /// Pitch bend, -1 to 1.
    bend: f32 = 0.0,
    /// Channel pressure, 0 to 1.
    pressure: f32 = 0.0,
    /// Controller 74, 0 to 1; until the first one the middle, where it
    /// stands for a controller that sends it relative to its start.
    slide: f32 = 0.5,
    /// The registered parameter selected (CC 101, 100); 0x7F7F: none.
    rpn: u16 = 0x3FFF,
    /// The low bits of the next note's velocity (CC 88).
    velocity_low: ?u7 = null,
};

pub const Event = union(enum) {
    /// Nothing more to do.
    none,
    /// Not MPE's: the engine takes it as it always did.
    pass,
    /// A note. `member`: on a member channel of a zone (its own pitch,
    /// pressure and slide come from that channel). `fine`: the velocity to
    /// its full resolution (0 to 1), or below zero when only seven bits came.
    note: struct { on: bool, channel: u4, key: u7, velocity: u7, fine: f32, member: bool },
    bend: struct { channel: u4, semitones: f32 },
    pressure: struct { channel: u4, value: f32 },
    slide: struct { channel: u4, value: f32 },
    /// Reset All Controllers: these channels have neither bend nor pressure
    /// any more. The engine's own controllers go to their rest as well.
    controllers_reset: u16,
    /// A zone was set: the notes that sound are let go.
    zones_changed,
    /// RPN 0 on a member channel: the members' bend range, in semitones.
    bend_range: f32,
};

/// Controller 74 as a slide of 0 to 1 whose middle, 0.5, is 64 exactly
/// (a controller that sends it relative to its start sends 64 there): below
/// it in 64 steps, above in 63, as the pitch wheel has it. 64 / 127 was
/// 0.0079 off the middle.
pub fn slide_of(value: u8) f32 {
    const v: f32 = @floatFromInt(@min(value, 127));
    return if (v <= 64.0) v / 128.0 else 0.5 + (v - 64.0) / 126.0;
}

pub const Mpe = struct {
    channels: [16]ChannelState = [_]ChannelState{.{}} ** 16,
    /// Member channels of the lower and the upper zone (0: no zone).
    members: [2]u4 = .{ 15, 0 },
    /// The bend range of the members in semitones (the engine sets it from
    /// the parameter; RPN 0 asks the engine to change the parameter).
    bend_range: f32 = 48.0,

    pub fn role(self: *const Mpe, channel: u4) Role {
        const lower = self.members[0];
        const upper = self.members[1];
        if (lower > 0) {
            if (channel == 0) return .{ .manager = .lower };
            if (channel <= lower) return .{ .member = .lower };
        }
        if (upper > 0) {
            if (channel == 15) return .{ .manager = .upper };
            if (channel >= 15 - @as(u5, upper)) return .{ .member = .upper };
        }
        return .outside;
    }

    /// A MIDI message. `enabled`: MPE is switched on; without it only the
    /// velocity's low bits are taken and every channel is an ordinary one.
    pub fn handle(self: *Mpe, data: []const u8, enabled: bool) Event {
        if (data.len < 2) return .pass;
        const status = data[0] & 0xF0;
        const channel: u4 = @intCast(data[0] & 0x0F);
        const ch = &self.channels[channel];
        const role_now: Role = if (enabled) self.role(channel) else .outside;
        const member = role_now == .member;
        switch (status) {
            0x90, 0x80 => {
                if (data.len < 3) return .pass;
                const key: u7 = @intCast(data[1] & 0x7F);
                const velocity: u7 = @intCast(data[2] & 0x7F);
                const on = status == 0x90 and velocity > 0;
                // The low bits are for the next note-on or note-off of the channel, then gone.
                const low = ch.velocity_low;
                ch.velocity_low = null;
                const fine: f32 = if (low) |l| @as(f32, @floatFromInt((@as(u32, velocity) << 7) | l)) / 16383.0 else -1.0;
                if (!member and fine < 0.0) return .pass;
                return .{ .note = .{ .on = on, .channel = channel, .key = key, .velocity = velocity, .fine = fine, .member = member } };
            },
            0xE0 => {
                if (data.len < 3) return .pass;
                const value: i32 = (@as(i32, data[2] & 0x7F) << 7) | @as(i32, data[1] & 0x7F);
                const from_middle: f32 = @floatFromInt(value - 8192);
                const bend = if (value >= 8192) from_middle / 8191.0 else from_middle / 8192.0;
                ch.bend = bend;
                if (!member) return .pass;
                return .{ .bend = .{ .channel = channel, .semitones = bend * self.bend_range } };
            },
            0xD0 => {
                const value = @as(f32, @floatFromInt(data[1] & 0x7F)) / 127.0;
                ch.pressure = value;
                if (!member) return .pass;
                return .{ .pressure = .{ .channel = channel, .value = value } };
            },
            0xB0 => {
                if (data.len < 3) return .pass;
                const cc = data[1] & 0x7F;
                const value = data[2] & 0x7F;
                switch (cc) {
                    88 => {
                        // Kept for the next note, and on for MIDI learn as any controller.
                        ch.velocity_low = @intCast(value);
                        return .pass;
                    },
                    74 => {
                        ch.slide = slide_of(value);
                        if (!member) return .pass;
                        return .{ .slide = .{ .channel = channel, .value = ch.slide } };
                    },
                    121 => {
                        // RP-015 leaves controller 74 as it is. The manager
                        // channel's is for its whole zone.
                        var reset: u16 = 0;
                        for (&self.channels, 0..) |*c, k| {
                            const of_zone = role_now == .manager and std.meta.eql(self.role(@intCast(k)), Role{ .member = role_now.manager });
                            if (k != channel and !of_zone) continue;
                            c.bend = 0.0;
                            c.pressure = 0.0;
                            c.rpn = 0x3FFF;
                            reset |= @as(u16, 1) << @intCast(k);
                        }
                        if (role_now == .outside) return .pass;
                        return .{ .controllers_reset = reset };
                    },
                    101 => {
                        ch.rpn = (@as(u16, value) << 7) | (ch.rpn & 0x7F);
                        return .pass;
                    },
                    100 => {
                        ch.rpn = (ch.rpn & 0x3F80) | value;
                        return .pass;
                    },
                    6 => {
                        if (!enabled) return .pass;
                        return self.data_entry(channel, value);
                    },
                    else => return .pass,
                }
            },
            else => return .pass,
        }
    }

    /// Data entry (CC 6) for the registered parameter selected on the channel.
    fn data_entry(self: *Mpe, channel: u4, value: u8) Event {
        const rpn = self.channels[channel].rpn;
        if (rpn == 6 and (channel == 0 or channel == 15)) {
            const zone: Zone = if (channel == 0) .lower else .upper;
            const count: u4 = @intCast(@min(value, 15));
            // The zone as it is (a controller that sends its configuration
            // again): nothing changes, no note is let go.
            if (self.members[@intFromEnum(zone)] == count) return .none;
            self.members[@intFromEnum(zone)] = count;
            // Two zones share the sixteen channels: the other gives way.
            const other = 1 - @intFromEnum(zone);
            if (count > 0 and self.members[other] > 0 and @as(u5, count) + self.members[other] > 14)
                self.members[other] = @intCast(14 - @as(u5, count));
            self.bend_range = 48.0;
            for (&self.channels) |*c| {
                c.bend = 0.0;
                c.pressure = 0.0;
                c.slide = 0.5;
            }
            return .zones_changed;
        }
        if (rpn == 0 and self.role(channel) == .member) return .{ .bend_range = @floatFromInt(value) };
        return .pass;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "mpe: the lower zone of 15 members: channel 1 manages, 2 to 16 are members" {
    var m = Mpe{};
    try testing.expectEqual(Role{ .manager = .lower }, m.role(0));
    for (1..16) |c| try testing.expectEqual(Role{ .member = .lower }, m.role(@intCast(c)));
}

test "mpe: a member's bend, pressure and controller 74 are that note's; the manager's pass" {
    var m = Mpe{};
    const bend = m.handle(&.{ 0xE3, 0x00, 0x60 }, true); // 0x3000 = 12288 on channel 4
    try testing.expect(bend == .bend and bend.bend.channel == 3);
    try testing.expectApproxEqAbs(@as(f32, 48.0 * (12288.0 - 8192.0) / 8191.0), bend.bend.semitones, 1e-4);
    const press = m.handle(&.{ 0xD3, 0x40 }, true);
    try testing.expect(press == .pressure and press.pressure.channel == 3);
    try testing.expectApproxEqAbs(@as(f32, 64.0 / 127.0), press.pressure.value, 1e-6);
    const slide = m.handle(&.{ 0xB3, 74, 127 }, true);
    try testing.expect(slide == .slide and slide.slide.value == 1.0);
    try testing.expectEqual(Event.pass, m.handle(&.{ 0xE0, 0x00, 0x60 }, true));
    try testing.expectEqual(Event.pass, m.handle(&.{ 0xD0, 0x40 }, true));
    // Without MPE every channel is an ordinary one.
    try testing.expectEqual(Event.pass, m.handle(&.{ 0xE3, 0x00, 0x60 }, false));
}

test "mpe: the configuration message sets the zones, lets the notes go and resets the ranges" {
    var m = Mpe{};
    m.bend_range = 24.0;
    // Upper zone of 4 members on channel 16: RPN 6, data 4.
    _ = m.handle(&.{ 0xBF, 101, 0 }, true);
    _ = m.handle(&.{ 0xBF, 100, 6 }, true);
    try testing.expectEqual(Event.zones_changed, m.handle(&.{ 0xBF, 6, 4 }, true));
    try testing.expectEqual(@as(u4, 4), m.members[1]);
    // The lower zone gives way: 14 channels between the two managers.
    try testing.expectEqual(@as(u4, 10), m.members[0]);
    try testing.expectEqual(@as(f32, 48.0), m.bend_range);
    try testing.expectEqual(Role{ .manager = .upper }, m.role(15));
    // Channels 12 to 15 the upper members, 2 to 11 the lower ones.
    try testing.expectEqual(Role{ .member = .upper }, m.role(11));
    try testing.expectEqual(Role{ .member = .lower }, m.role(10));
    // Without zones every channel is an ordinary one.
    _ = m.handle(&.{ 0xB0, 101, 0 }, true);
    _ = m.handle(&.{ 0xB0, 100, 6 }, true);
    _ = m.handle(&.{ 0xB0, 6, 0 }, true);
    _ = m.handle(&.{ 0xBF, 6, 0 }, true);
    try testing.expectEqual(Role.outside, m.role(5));
}

test "mpe: reset all controllers is for the member's channel, from the manager for its whole zone" {
    var m = Mpe{};
    for (0..16) |c| {
        _ = m.handle(&.{ 0xE0 | @as(u8, @intCast(c)), 0x00, 0x60 }, true);
        _ = m.handle(&.{ 0xD0 | @as(u8, @intCast(c)), 100 }, true);
        _ = m.handle(&.{ 0xB0 | @as(u8, @intCast(c)), 74, 100 }, true);
    }
    const one = m.handle(&.{ 0xB3, 121, 0 }, true);
    try testing.expect(one == .controllers_reset and one.controllers_reset == 1 << 3);
    for (m.channels, 0..) |ch, c| {
        try testing.expectEqual(c == 3, ch.bend == 0.0);
        try testing.expectEqual(c == 3, ch.pressure == 0.0);
        try testing.expectEqual(slide_of(100), ch.slide);
    }
    // The lower zone of 11 members: channels 13 to 16 are not its own.
    m.members[0] = 11;
    const zone = m.handle(&.{ 0xB0, 121, 0 }, true);
    try testing.expect(zone == .controllers_reset and zone.controllers_reset == 0x0FFF);
    for (m.channels, 0..) |ch, c| try testing.expectEqual(c < 12, ch.bend == 0.0 and ch.pressure == 0.0);
    // Without MPE every channel is an ordinary one.
    try testing.expectEqual(Event.pass, m.handle(&.{ 0xBF, 121, 0 }, false));
    try testing.expectEqual(@as(f32, 0.0), m.channels[15].bend);
}

test "mpe: controller 74 at 64 is the middle of the slide exactly, 0 and 127 its ends" {
    try testing.expectEqual(@as(f32, 0.5), slide_of(64));
    try testing.expectEqual(@as(f32, 0.0), slide_of(0));
    try testing.expectEqual(@as(f32, 1.0), slide_of(127));
    try testing.expect(slide_of(63) < 0.5 and slide_of(65) > 0.5);
}

test "mpe: the configuration message with the zone as it is changes nothing" {
    var m = Mpe{};
    _ = m.handle(&.{ 0xB0, 101, 0 }, true);
    _ = m.handle(&.{ 0xB0, 100, 6 }, true);
    try testing.expectEqual(Event.none, m.handle(&.{ 0xB0, 6, 15 }, true));
    try testing.expectEqual(@as(u4, 15), m.members[0]);
}

test "mpe: RPN 0 on a member channel asks for a new bend range" {
    var m = Mpe{};
    _ = m.handle(&.{ 0xB1, 101, 0 }, true);
    _ = m.handle(&.{ 0xB1, 100, 0 }, true);
    const range = m.handle(&.{ 0xB1, 6, 24 }, true);
    try testing.expect(range == .bend_range and range.bend_range == 24.0);
}

test "mpe: controller 88 gives the next note fourteen bits of velocity, once" {
    var m = Mpe{};
    try testing.expectEqual(Event.pass, m.handle(&.{ 0xB0, 88, 0x40 }, false));
    const first = m.handle(&.{ 0x90, 60, 100 }, false);
    try testing.expect(first == .note);
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt((100 << 7) | 0x40)) / 16383.0, first.note.fine, 1e-7);
    try testing.expect(!first.note.member);
    // The next note without its prefix: seven bits, the engine's own way.
    try testing.expectEqual(Event.pass, m.handle(&.{ 0x90, 62, 100 }, false));
    // A member's note always comes as one of MPE's.
    const member = m.handle(&.{ 0x95, 64, 90 }, true);
    try testing.expect(member == .note and member.note.member and member.note.fine < 0.0 and member.note.channel == 5);
}
