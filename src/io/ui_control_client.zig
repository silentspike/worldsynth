//! Asks a window's control server (ui_control_server.zig) for a picture, for
//! synth-ctl: the window is a process of its own, the engine's socket does
//! not reach it.

const std = @import("std");
const ws = @import("websocket");

/// Where a window's control server listens when it was told nothing (main.zig).
pub const DEFAULT_PORT: u16 = 9099;

/// The longest name the window saves a picture under (`isFileName`, ui_control_server.zig).
pub const NAME_MAX: usize = 100;

/// A picture may take the window five seconds.
const ANSWER_TIMEOUT_MS: u32 = 8000;

/// The port to ask: `given` with the command, else `env`
/// (WORLDSYNTH_UI_CTL_PORT, read as the window reads it), else the window's
/// default. Which window belongs to a named instance nobody knows but who
/// started it, and the one at the default port would answer for it.
pub fn port_of(given: ?[]const u8, env: ?[]const u8, named: bool) error{ BadPort, PortNeeded }!u16 {
    if (given) |text| {
        const port = std.fmt.parseInt(u16, text, 10) catch return error.BadPort;
        return if (port == 0) error.BadPort else port;
    }
    if (env) |text| {
        if (std.fmt.parseInt(u16, text, 10)) |port| return port else |_| {}
    }
    return if (named) error.PortNeeded else DEFAULT_PORT;
}

test "synth-ctl: a picture of a named instance is asked for at no other window's port" {
    try std.testing.expectEqual(@as(u16, 9099), try port_of(null, null, false));
    try std.testing.expectError(error.PortNeeded, port_of(null, null, true));
    try std.testing.expectEqual(@as(u16, 9300), try port_of(null, "9300", true));
    try std.testing.expectEqual(@as(u16, 9301), try port_of("9301", "9300", true));
    for ([_][]const u8{ "", "0", "x", "-1", "65536" }) |text| try std.testing.expectError(error.BadPort, port_of(text, "9300", false));
    try std.testing.expectError(error.PortNeeded, port_of(null, "x", true));
}

/// The window's answer to `gtk_screenshot` in `out`: a JSON object with the
/// path of the picture or an error. `name` is of letters, digits, '_' and '-'.
pub fn screenshot(allocator: std.mem.Allocator, port: u16, token: []const u8, name: []const u8, out: []u8) ![]const u8 {
    if (name.len > NAME_MAX) return error.NameTooLong;
    var client = try ws.Client.init(allocator, .{ .host = "127.0.0.1", .port = port });
    defer client.deinit();
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/?token={s}", .{token});
    var host_buf: [64]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_buf, "Host: 127.0.0.1:{d}", .{port});
    try client.handshake(path, .{ .timeout_ms = 2000, .headers = host });
    try client.readTimeout(ANSWER_TIMEOUT_MS);
    // The client masks the text in place.
    var request: [NAME_MAX * 6 + 64]u8 = undefined; // a character is at most six in JSON
    try client.writeText(try std.fmt.bufPrint(&request, "{{\"cmd\":\"gtk_screenshot\",\"id_str\":{f}}}", .{std.json.fmt(name, .{})}));
    while (try client.read()) |message| {
        defer client.done(message);
        if (message.type != .text) continue;
        if (message.data.len > out.len) return error.AnswerTooLong;
        @memcpy(out[0..message.data.len], message.data);
        return out[0..message.data.len];
    }
    return error.NoAnswer;
}
