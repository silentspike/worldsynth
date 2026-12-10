const std = @import("std");

// ── Who may speak to the engine over the WebSocket (#536) ─────────────
// The server listens on every interface: the UI on the laptop reaches the
// engine on the appliance over the LAN. Before, anything that reached the
// port could play, change every parameter and record, and any web page
// open in a browser on the LAN could do it through the browser.
//
// Two checks, both at the handshake:
//  - the token: 128 random bits the engine keeps in a file only its user
//    can read (~/.config/worldsynth/ws-token). A client sends it as the
//    query parameter `token` of the URL; a browser cannot set headers on a
//    WebSocket, it can set the URL.
//  - the origin: a browser names the page that opens the socket. Only the
//    UI's own pages are taken: one loaded from a file, from this machine
//    (localhost, 127.0.0.1, [::1], the dev server and nginx), or an origin
//    named with --ws-allow-origin. A client that is no browser sends none.

/// Hex digits of a token (128 bits).
pub const TOKEN_LEN: usize = 32;
pub const Token = [TOKEN_LEN]u8;

/// What the handshake decides.
pub const Verdict = enum { admitted, no_token, foreign_origin };

/// Whether a connection asking for `url` from `origin` is let in.
/// `token` null: the engine has none, and nobody is let in.
pub fn admit(url: []const u8, origin: ?[]const u8, token: ?*const Token, extra_origins: []const []const u8) Verdict {
    if (!origin_allowed(origin, extra_origins)) return .foreign_origin;
    const expected = token orelse return .no_token;
    const given = query_value(url, "token") orelse return .no_token;
    if (given.len != TOKEN_LEN) return .no_token;
    // In constant time: how long the comparison takes says nothing about
    // how much of a guess was right.
    if (!std.crypto.timing_safe.eql(Token, given[0..TOKEN_LEN].*, expected.*)) return .no_token;
    return .admitted;
}

/// The value of query parameter `name` in `url` ("/?token=…&x=1"), as it
/// stands (a token is hex and needs no decoding).
pub fn query_value(url: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return null;
    var pairs = std.mem.splitScalar(u8, url[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

/// Whether a page from `origin` may open the socket.
pub fn origin_allowed(origin: ?[]const u8, extra_origins: []const []const u8) bool {
    // No origin: not a browser (the suites, the MIDI forwarder).
    const o = origin orelse return true;
    // A page loaded from a file (WebKit names it "null" or "file://").
    if (std.mem.eql(u8, o, "null") or std.mem.eql(u8, o, "file://")) return true;
    for (extra_origins) |extra| {
        if (std.ascii.eqlIgnoreCase(o, extra)) return true;
    }
    const rest = if (std.ascii.startsWithIgnoreCase(o, "http://"))
        o["http://".len..]
    else if (std.ascii.startsWithIgnoreCase(o, "https://"))
        o["https://".len..]
    else
        return false;
    // Host, then at most ":port"; an origin has no path and no user.
    const host_end = if (std.mem.startsWith(u8, rest, "["))
        (std.mem.indexOfScalar(u8, rest, ']') orelse return false) + 1
    else
        std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    const host = rest[0..host_end];
    const port = rest[host_end..];
    if (port.len > 0) {
        if (port[0] != ':' or port.len == 1 or port.len > 6) return false;
        for (port[1..]) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
    }
    return std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]");
}

/// Where the token is kept when no path is given:
/// $XDG_CONFIG_HOME/worldsynth/ws-token, else $HOME/.config/worldsynth/ws-token.
pub fn default_path(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_CONFIG_HOME")) |config| {
        if (config.len > 0) return std.fmt.bufPrint(buf, "{s}/worldsynth/ws-token", .{config}) catch null;
    }
    const home = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/worldsynth/ws-token", .{home}) catch null;
}

pub const LoadError = error{ NoToken, BadToken, CannotWrite };

/// The token in `path`. A file that is there and holds no token is an error,
/// not something to write over: it may be someone's.
pub fn load(path: []const u8) LoadError!Token {
    var buf: [TOKEN_LEN + 16]u8 = undefined;
    const content = std.fs.cwd().readFile(path, &buf) catch |err| switch (err) {
        error.FileNotFound => return error.NoToken,
        else => return error.BadToken,
    };
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len != TOKEN_LEN) return error.BadToken;
    for (trimmed) |c| {
        if (!std.ascii.isHex(c)) return error.BadToken;
    }
    return trimmed[0..TOKEN_LEN].*;
}

/// The token in `path`, made the first time: 128 random bits as hex, in a
/// file only its user can read or write.
pub fn load_or_create(path: []const u8) LoadError!Token {
    if (load(path)) |token| {
        return token;
    } else |err| switch (err) {
        error.NoToken => {},
        else => return err,
    }
    if (std.fs.path.dirname(path)) |dir| std.fs.cwd().makePath(dir) catch return error.CannotWrite;
    var bytes: [TOKEN_LEN / 2]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const token: Token = std.fmt.bytesToHex(bytes, .lower);
    const file = std.fs.cwd().createFile(path, .{ .exclusive = true, .mode = 0o600 }) catch |err| switch (err) {
        // Another engine made it in between: take its token.
        error.PathAlreadyExists => return load(path),
        else => return error.CannotWrite,
    };
    defer file.close();
    file.writeAll(&token) catch return error.CannotWrite;
    file.writeAll("\n") catch return error.CannotWrite;
    return token;
}

// ── Tests ─────────────────────────────────────────────────────────────

// Any 32 hex digits, put together so that no secret scanner takes them for a key.
const test_hex = "5a" ** 16;
const test_token: Token = test_hex.*;

test "ws auth: the token of the engine lets a client in, any other or none does not (#536)" {
    const t = &test_token;
    try std.testing.expectEqual(Verdict.admitted, admit("/?token=" ++ test_hex, null, t, &.{}));
    try std.testing.expectEqual(Verdict.admitted, admit("/?x=1&token=" ++ test_hex ++ "&y=2", null, t, &.{}));
    try std.testing.expectEqual(Verdict.no_token, admit("/", null, t, &.{}));
    try std.testing.expectEqual(Verdict.no_token, admit("/?token=", null, t, &.{}));
    try std.testing.expectEqual(Verdict.no_token, admit("/?token=" ++ "5a" ** 15 ++ "5b", null, t, &.{}));
    try std.testing.expectEqual(Verdict.no_token, admit("/?token=" ++ test_hex ++ "0", null, t, &.{}));
    try std.testing.expectEqual(Verdict.no_token, admit("/?tokens=" ++ test_hex, null, t, &.{}));
    // An engine without a token lets nobody in.
    try std.testing.expectEqual(Verdict.no_token, admit("/?token=" ++ test_hex, null, null, &.{}));
}

test "ws auth: only the UI's own pages may open the socket from a browser (#536)" {
    const t = &test_token;
    const url = "/?token=" ++ test_hex;
    for ([_][]const u8{ "null", "file://", "http://localhost:5173", "http://localhost", "https://LOCALHOST:8000", "http://127.0.0.1:8000", "http://[::1]:5173" }) |o| {
        try std.testing.expectEqual(Verdict.admitted, admit(url, o, t, &.{}));
    }
    for ([_][]const u8{ "https://evil.example", "http://localhost.evil.example", "http://localhost:80@evil.example", "http://127.0.0.1.evil.example", "http://localhost:", "http://localhost:8000/path", "http://192.0.2.5:8000", "ws://localhost", "" }) |o| {
        try std.testing.expectEqual(Verdict.foreign_origin, admit(url, o, t, &.{}));
    }
    // Named with --ws-allow-origin.
    try std.testing.expectEqual(Verdict.admitted, admit(url, "http://192.0.2.5:8000", t, &.{"http://192.0.2.5:8000"}));
    // A foreign page is refused even with the token.
    try std.testing.expectEqual(Verdict.foreign_origin, admit(url, "https://evil.example", t, &.{"http://192.0.2.5:8000"}));
}

test "ws auth: the token is made once, only its user can read it, and a file with something else is not written over (#536)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/worldsynth/ws-token", .{dir});

    try std.testing.expectError(error.NoToken, load(path));
    const made = try load_or_create(path);
    for (made) |c| try std.testing.expect(std.ascii.isHex(c));
    // The second engine start takes the same token.
    try std.testing.expectEqualSlices(u8, &made, &(try load_or_create(path)));
    try std.testing.expectEqualSlices(u8, &made, &(try load(path)));
    const stat = try std.fs.cwd().statFile(path);
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0o600), stat.mode & 0o777);

    // Something else in the file: an error, and the file stays as it is.
    try tmp.dir.writeFile(.{ .sub_path = "worldsynth/ws-token", .data = "not a token\n" });
    try std.testing.expectError(error.BadToken, load_or_create(path));
    var back: [32]u8 = undefined;
    try std.testing.expectEqualStrings("not a token\n", try tmp.dir.readFile("worldsynth/ws-token", &back));
}
