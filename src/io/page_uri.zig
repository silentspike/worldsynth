//! The address a UI window loads its page at, with what the page needs to
//! know (#623): the transport, the engine, its token and the window's own
//! control port. Apart from gtk_window.zig so its test runs without GTK.
const std = @import("std");

/// The page's address with what it needs to know:
/// ?transport=<ws|webkit>[&ws=<url>][&token=<token>][&ctl=<port>].
pub fn pageUri(buf: []u8, base: []const u8, transport: []const u8, ws_url: ?[]const u8, token: ?[]const u8, ctl_port: u16) ![]u8 {
    var token_buf: [64]u8 = undefined;
    const token_param: []const u8 = if (token) |t| std.fmt.bufPrint(&token_buf, "&token={s}", .{t}) catch "" else "";
    var ctl_buf: [16]u8 = undefined;
    const ctl_param: []const u8 = if (ctl_port != 0) std.fmt.bufPrint(&ctl_buf, "&ctl={d}", .{ctl_port}) catch "" else "";
    return if (ws_url) |wsu|
        std.fmt.bufPrint(buf, "{s}?transport={s}&ws={s}{s}{s}", .{ base, transport, wsu, token_param, ctl_param })
    else
        std.fmt.bufPrint(buf, "{s}?transport={s}{s}{s}", .{ base, transport, token_param, ctl_param });
}

test "the page learns its window's control port, a plugin's window none (#623)" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "file:///ui/index.html?transport=ws&ws=ws://127.0.0.1:9190&token=abc&ctl=9199",
        try pageUri(&buf, "file:///ui/index.html", "ws", "ws://127.0.0.1:9190", "abc", 9199),
    );
    try std.testing.expectEqualStrings(
        "file:///ui/index.html?transport=webkit",
        try pageUri(&buf, "file:///ui/index.html", "webkit", null, null, 0),
    );
}
