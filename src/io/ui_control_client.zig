//! Asks a window's control server (ui_control_server.zig) for a picture, for
//! synth-ctl: the window is a process of its own, the engine's socket does
//! not reach it.

const std = @import("std");
const ws = @import("websocket");

/// A picture may take the window five seconds.
const ANSWER_TIMEOUT_MS: u32 = 8000;

/// The window's answer to `gtk_screenshot` in `out`: a JSON object with the
/// path of the picture or an error. `name` is of letters, digits, '_' and '-'.
pub fn screenshot(allocator: std.mem.Allocator, port: u16, token: []const u8, name: []const u8, out: []u8) ![]const u8 {
    var client = try ws.Client.init(allocator, .{ .host = "127.0.0.1", .port = port });
    defer client.deinit();
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/?token={s}", .{token});
    var host_buf: [64]u8 = undefined;
    const host = try std.fmt.bufPrint(&host_buf, "Host: 127.0.0.1:{d}", .{port});
    try client.handshake(path, .{ .timeout_ms = 2000, .headers = host });
    try client.readTimeout(ANSWER_TIMEOUT_MS);
    // The client masks the text in place.
    var request: [256]u8 = undefined;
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
