//! The pitch of the audio input, to the clients (#535, engine/input_pitch.zig):
//! `{"type":"input_pitch","running":true,"hz":220.00,"note":57.000,"conf":0.98,"level_db":-13.2}`
//! each metering period while it runs, once `{"type":"input_pitch","running":false}`
//! when it stops. Nothing is sent while nothing uses it.

const std = @import("std");
const input_pitch = @import("../engine/input_pitch.zig");

pub const ROOM: usize = 160;

/// The message of what is shown; its length in `buf`, 0 if it does not fit.
pub fn format(shown: input_pitch.Shown, buf: []u8) usize {
    var w = std.Io.Writer.fixed(buf);
    if (!shown.running) {
        w.writeAll("{\"type\":\"input_pitch\",\"running\":false}") catch return 0;
        return w.buffered().len;
    }
    const hz: f32 = if (std.math.isFinite(shown.hz) and shown.hz > 0.0) shown.hz else 0.0;
    const note: f32 = if (hz > 0.0) 69.0 + 12.0 * std.math.log2(hz / 440.0) else 0.0;
    const conf: f32 = if (std.math.isFinite(shown.confidence)) std.math.clamp(shown.confidence, 0.0, 1.0) else 0.0;
    const level_db: f32 = 20.0 * std.math.log10(@max(if (std.math.isFinite(shown.level)) shown.level else 0.0, 1e-6));
    w.print("{{\"type\":\"input_pitch\",\"running\":true,\"hz\":{d:.2},\"note\":{d:.3},\"conf\":{d:.3},\"level_db\":{d:.1}}}", .{ hz, note, conf, level_db }) catch return 0;
    return w.buffered().len;
}

pub const Pusher = struct {
    was_running: bool = false,

    /// Once a metering period.
    pub fn tick(self: *Pusher, ip: *const input_pitch.InputPitch, ctx: anytype, comptime send: fn (@TypeOf(ctx), []const u8) void) void {
        const shown = input_pitch.shown(ip);
        if (!shown.running and !self.was_running) return;
        self.was_running = shown.running;
        var buf: [ROOM]u8 = undefined;
        const len = format(shown, &buf);
        if (len > 0) send(ctx, buf[0..len]);
    }
};

test "ws input pitch: what runs is sent each period, its end once, nothing else" {
    var ip = input_pitch.InputPitch{};
    var pusher = Pusher{};
    const Sink = struct {
        count: usize = 0,
        last: [ROOM]u8 = undefined,
        len: usize = 0,
        fn send(self: *@This(), msg: []const u8) void {
            self.count += 1;
            @memcpy(self.last[0..msg.len], msg);
            self.len = msg.len;
        }
    };
    var sink = Sink{};
    pusher.tick(&ip, &sink, Sink.send);
    try std.testing.expectEqual(@as(usize, 0), sink.count);
    ip.shown_running.store(true, .release);
    ip.shown_hz.store(@bitCast(@as(f32, 220.0)), .release);
    ip.shown_confidence.store(@bitCast(@as(f32, 0.97)), .release);
    ip.shown_level.store(@bitCast(@as(f32, 0.1)), .release);
    pusher.tick(&ip, &sink, Sink.send);
    pusher.tick(&ip, &sink, Sink.send);
    try std.testing.expectEqual(@as(usize, 2), sink.count);
    try std.testing.expectEqualStrings("{\"type\":\"input_pitch\",\"running\":true,\"hz\":220.00,\"note\":57.000,\"conf\":0.970,\"level_db\":-20.0}", sink.last[0..sink.len]);
    ip.shown_running.store(false, .release);
    pusher.tick(&ip, &sink, Sink.send);
    pusher.tick(&ip, &sink, Sink.send);
    try std.testing.expectEqual(@as(usize, 3), sink.count);
    try std.testing.expectEqualStrings("{\"type\":\"input_pitch\",\"running\":false}", sink.last[0..sink.len]);
}
