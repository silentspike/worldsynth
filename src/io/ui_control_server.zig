const std = @import("std");
const ws = @import("websocket");
const gtk_window = @import("gtk_window.zig");
const ws_listener = @import("ws_listener.zig");
const ws_auth = @import("ws_auth.zig");
const WsHandler = @import("ws_server.zig").WsHandler;
const ServerMemory = @import("ws_memory.zig").ServerMemory;

// ── UI Control Server (WP-164 SOTA) ─────────────────────────────────
// Local WS server on port 9091 for the --ui-only binary.
// Handles local commands (screenshot) natively via WebKitGTK API.
// Forwards engine commands to the remote Engine WS (proxy mode).
//
// Architecture:
//   Python UITestClient → ws://localhost:9091 → UiControlServer
//     ├─ "gtk_screenshot" → webkit_web_view_get_snapshot() → PNG → response
//     └─ other commands → forward to Engine WS (HOST:9090) → response back

const log = std.log.scoped(.ui_ctl);

const MAX_CLIENTS: usize = 4;
const RESP_BUF_SIZE: usize = 4096;
const MAX_MESSAGE_SIZE: usize = 2 * 1024 * 1024;

/// The longest name a file is saved under.
const NAME_MAX = @import("ui_control_client.zig").NAME_MAX;

/// Whether `name` names a file in the directory it is saved to and nothing
/// outside it: letters, digits, '_' and '-'. It comes from the connection
/// into a path.
fn isFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

const BAD_NAME = "{\"error\":\"a name takes letters, digits, _ and -, at most 100\"}";

/// Creates `dir`/`file` under `base`. Never a file that is there already, and
/// no link is followed, neither in `dir` nor in `file`.
fn createNew(base: std.fs.Dir, dir: []const u8, file: []const u8) !std.fs.File {
    var at = base;
    defer if (at.fd != base.fd) at.close();
    var parts = std.mem.splitScalar(u8, dir, '/');
    while (parts.next()) |part| {
        at.makeDir(part) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try at.openDir(part, .{ .no_follow = true });
        if (at.fd != base.fd) at.close();
        at = next;
    }
    return at.createFile(file, .{ .exclusive = true });
}

const ClientSlot = struct {
    conn: ?*ws.server.Conn = null,
};

pub const UiControlApp = struct {
    running: *std.atomic.Value(bool),
    /// The engine this window is connected to (--ws-url), told with every
    /// picture: a client can see that it is not its own window's (#538).
    ws_url: []const u8 = "",
    /// The token the window brings to its engine (ws_auth.zig). Who asks here
    /// brings it too; a window without one takes no commands.
    token: ?*const ws_auth.Token = null,
    /// Where the directories it saves to are.
    base: std.fs.Dir = std.fs.cwd(),
    clients: [MAX_CLIENTS]ClientSlot = [_]ClientSlot{.{}} ** MAX_CLIENTS,
    client_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    mutex: std.Thread.Mutex = .{},
    /// The connections past their handshake, for the server's stop.
    handlers: ws_listener.Handlers = .{},

    pub fn addClient(self: *UiControlApp, conn: *ws.server.Conn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            if (slot.conn == null) {
                slot.conn = conn;
                _ = self.client_count.fetchAdd(1, .monotonic);
                return;
            }
        }
        log.warn("max clients reached ({d})", .{MAX_CLIENTS});
    }

    pub fn removeClient(self: *UiControlApp, conn: *ws.server.Conn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.clients) |*slot| {
            if (slot.conn == conn) {
                slot.conn = null;
                _ = self.client_count.fetchSub(1, .monotonic);
                return;
            }
        }
    }

    fn processCommand(self: *UiControlApp, data: []const u8, buf: []u8) usize {
        // Parse JSON command
        const Command = struct {
            cmd: []const u8,
            id_str: ?[]const u8 = null,
            data: ?[]const u8 = null,
        };
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(
            Command,
            arena.allocator(),
            data,
            .{ .ignore_unknown_fields = true },
        ) catch {
            return writeResp(buf, "{\"error\":\"invalid JSON\"}");
        };
        const cmd = parsed.value;

        if (std.mem.eql(u8, cmd.cmd, "gtk_screenshot")) {
            return self.handleScreenshot(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "save_screenshot")) {
            return self.handleSaveScreenshot(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "save_test_recording")) {
            return self.handleSaveTestRecording(cmd, buf);
        } else if (std.mem.eql(u8, cmd.cmd, "ping")) {
            return self.pong(buf);
        }

        // Unknown command — not forwarded (proxy mode TODO)
        return writeResp(buf, "{\"error\":\"unknown local command\"}");
    }

    fn pong(self: *UiControlApp, buf: []u8) usize {
        var resp_buf: [512]u8 = undefined;
        const resp = std.fmt.bufPrint(&resp_buf, "{{\"cmd\":\"pong\",\"ws_url\":{f}}}", .{std.json.fmt(self.ws_url, .{})}) catch
            return writeResp(buf, "{\"cmd\":\"pong\"}");
        return writeResp(buf, resp);
    }

    fn handleScreenshot(self: *UiControlApp, cmd: anytype, buf: []u8) usize {
        const name = if (cmd.id_str) |s| s else "screenshot";
        if (!isFileName(name)) return writeResp(buf, BAD_NAME);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        // The file is made here, so that the GTK thread writes no other one.
        const new = self.newFile("docs/screenshots", name, "png", &path_buf) catch
            return writeResp(buf, "{\"error\":\"create file failed\"}");
        new.file.close();

        // Request screenshot from GTK thread
        if (!gtk_window.requestScreenshot(new.path)) {
            std.fs.deleteFileAbsolute(new.path) catch {};
            return writeResp(buf, "{\"error\":\"screenshot busy or path too long\"}");
        }

        // Not deleted here: the GTK thread may still write it.
        if (!self.pictureTaken()) return writeResp(buf, "{\"error\":\"screenshot timeout\"}");
        const size = if (std.fs.cwd().statFile(new.path)) |stat| stat.size else |_| 0;
        if (size == 0) {
            std.fs.deleteFileAbsolute(new.path) catch {};
            return writeResp(buf, "{\"error\":\"no picture was taken\"}");
        }
        return okPathFrom(buf, new.path, self.ws_url);
    }

    /// Waits up to 5 seconds for the picture asked of the GTK thread. Not once
    /// the window closes: that thread takes no picture any more, and the close
    /// waited for this.
    fn pictureTaken(self: *UiControlApp) bool {
        var waited: u32 = 0;
        while (gtk_window.screenshot_pending.load(.acquire)) : (waited += 1) {
            if (waited >= 50 or !self.running.load(.acquire)) return false;
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
        return true;
    }

    fn handleSaveScreenshot(self: *UiControlApp, cmd: anytype, buf: []u8) usize {
        const name = cmd.id_str orelse return writeResp(buf, "{\"error\":\"name required\"}");
        if (!isFileName(name)) return writeResp(buf, BAD_NAME);
        const data_b64 = cmd.data orelse return writeResp(buf, "{\"error\":\"data required\"}");
        const ext = if (data_b64.len > 100 and std.mem.startsWith(u8, data_b64, "/9j/")) "jpg" else "png";

        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_b64) catch
            return writeResp(buf, "{\"error\":\"invalid base64 size\"}");
        const decoded = std.heap.page_allocator.alloc(u8, decoded_len) catch
            return writeResp(buf, "{\"error\":\"alloc failed\"}");
        defer std.heap.page_allocator.free(decoded);
        std.base64.standard.Decoder.decode(decoded, data_b64) catch
            return writeResp(buf, "{\"error\":\"base64 decode failed\"}");
        return self.save("docs/screenshots", name, ext, decoded, buf);
    }

    fn handleSaveTestRecording(self: *UiControlApp, cmd: anytype, buf: []u8) usize {
        const name = cmd.id_str orelse return writeResp(buf, "{\"error\":\"name required\"}");
        if (!isFileName(name)) return writeResp(buf, BAD_NAME);
        const json_data = cmd.data orelse return writeResp(buf, "{\"error\":\"data required\"}");
        return self.save("tests", name, "json", json_data, buf);
    }

    fn save(self: *UiControlApp, comptime dir: []const u8, name: []const u8, ext: []const u8, data: []const u8, buf: []u8) usize {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const new = self.newFile(dir, name, ext, &path_buf) catch
            return writeResp(buf, "{\"error\":\"create file failed\"}");
        defer new.file.close();
        new.file.writeAll(data) catch {
            // Half of it is none (the disk is full).
            std.fs.deleteFileAbsolute(new.path) catch {};
            return writeResp(buf, "{\"error\":\"write file failed\"}");
        };
        return okPath(buf, new.path);
    }

    /// A new file `dir`/`name`_TIME.`ext` and its absolute path in `out`. The
    /// test client runs from any directory: a path relative to the window's
    /// was looked up relative to the client's and not found
    /// (ui_test.py --unit from another directory: 19 of 22, #539).
    fn newFile(self: *UiControlApp, comptime dir: []const u8, name: []const u8, ext: []const u8, out: []u8) !struct { file: std.fs.File, path: []const u8 } {
        var base_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = try self.base.realpath(".", &base_buf);
        const now: u64 = @intCast(@max(0, std.time.milliTimestamp()));
        // Two of one name within a millisecond: the next one's number.
        for (0..100) |k| {
            const path = try std.fmt.bufPrint(out, "{s}/" ++ dir ++ "/{s}_{d}.{s}", .{ base, name, now + k, ext });
            const file = createNew(self.base, dir, std.fs.path.basename(path)) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            return .{ .file = file, .path = path };
        }
        return error.PathAlreadyExists;
    }

    /// `{"ok":true,"path":…}` with the path as a JSON string (escaped).
    /// A picture's path and the engine of the window that took it.
    fn okPathFrom(buf: []u8, path: []const u8, ws_url: []const u8) usize {
        var resp_buf: [std.fs.max_path_bytes * 2 + 600]u8 = undefined;
        const resp = std.fmt.bufPrint(&resp_buf, "{{\"ok\":true,\"path\":{f},\"ws_url\":{f}}}", .{ std.json.fmt(path, .{}), std.json.fmt(ws_url, .{}) }) catch
            return writeResp(buf, "{\"error\":\"response format error\"}");
        return writeResp(buf, resp);
    }

    fn okPath(buf: []u8, path: []const u8) usize {
        var resp_buf: [std.fs.max_path_bytes * 2 + 32]u8 = undefined;
        const resp = std.fmt.bufPrint(&resp_buf, "{{\"ok\":true,\"path\":{f}}}", .{std.json.fmt(path, .{})}) catch
            return writeResp(buf, "{\"error\":\"response format error\"}");
        return writeResp(buf, resp);
    }

    fn writeResp(buf: []u8, msg: []const u8) usize {
        const len = @min(msg.len, buf.len);
        @memcpy(buf[0..len], msg[0..len]);
        return len;
    }
};

// ── WS Handler ──────────────────────────────────────────────────────

pub const UiControlHandler = struct {
    conn: *ws.server.Conn,
    app: *UiControlApp,

    /// Only who brings the window's token, and from a browser only its own
    /// page and those of this machine, as at the engine's socket.
    pub fn init(h: *const ws.Handshake, conn: *ws.server.Conn, app: *UiControlApp) !UiControlHandler {
        switch (ws_auth.admit(h.url, h.headers.get("origin"), app.token, &.{})) {
            .admitted => {},
            .no_token => {
                log.warn("refused a client: no token or a wrong one", .{});
                return WsHandler.refuse(conn, "HTTP/1.1 401 Unauthorized\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n");
            },
            .foreign_origin => {
                log.warn("refused a page from elsewhere", .{});
                return WsHandler.refuse(conn, "HTTP/1.1 403 Forbidden\r\nConnection: Close\r\nContent-Length: 0\r\n\r\n");
            },
        }
        app.addClient(conn);
        log.info("UI control client connected", .{});
        app.handlers.came();
        return .{ .conn = conn, .app = app };
    }

    pub fn clientMessage(self: *UiControlHandler, data: []const u8) !void {
        var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
        const resp_len = self.app.processCommand(data, &resp_buf);
        if (resp_len > 0) {
            try self.conn.write(resp_buf[0..resp_len]);
        }
    }

    pub fn close(self: *UiControlHandler) void {
        const app = self.app;
        defer app.handlers.went();
        app.removeClient(self.conn);
        log.info("UI control client disconnected", .{});
    }
};

// ── Server lifecycle ────────────────────────────────────────────────

pub const UiControlServer = struct {
    server: ws.server.Server(UiControlHandler),
    app: *UiControlApp,
    listener: ws_listener.Listener,

    pub fn init(allocator: std.mem.Allocator, app: *UiControlApp, port: u16) !UiControlServer {
        const memory = try ServerMemory.create(allocator);
        errdefer memory.destroy();
        const server = try ws.server.Server(UiControlHandler).init(memory.allocator(), .{
            .port = port,
            .address = "127.0.0.1", // local only
            .max_conn = MAX_CLIENTS,
            .max_message_size = MAX_MESSAGE_SIZE,
            .buffers = .{
                .small_size = 2048,
                .large_pool = 4,
                .large_size = MAX_MESSAGE_SIZE,
            },
        });
        return .{ .server = server, .app = app, .listener = .{ .memory = memory } };
    }

    /// Returns once it listens. An error when it does not (another window or
    /// another program has the port): nothing runs then.
    pub fn startInThread(self: *UiControlServer) !void {
        try self.listener.start(&self.server, self.app);
        log.info("UI control server on {s}:{d}", .{ self.server.config.address, self.server.config.port });
    }

    /// Stops first. The server was freed under its running listener, which
    /// was then waited for and never told to end: a closed window's process
    /// stood until it was killed.
    pub fn deinit(self: *UiControlServer) void {
        self.listener.deinit(&self.server);
    }
};

// ── Tests ───────────────────────────────────────────────────────────

const test_token: ws_auth.Token = ("5a" ** 16).*;

/// A socket listening on a port of its own: its port is free once it is closed.
fn listener() !struct { fd: std.posix.fd_t, port: u16 } {
    const fd = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    errdefer std.posix.close(fd);
    // As the library's listener: a second one with it binds the same port without an error.
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEPORT, &std.mem.toBytes(@as(c_int, 1)));
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(fd, &addr.any, addr.getOsSockLen());
    try std.posix.listen(fd, 1);
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(fd, &addr.any, &len);
    return .{ .fd = fd, .port = addr.getPort() };
}

test "the window's control server ends when it is told to, with a client connected and without, and gives back all it took" {
    var running = std.atomic.Value(bool).init(true);
    for ([_]bool{ false, true }) |with_client| {
        var app = UiControlApp{ .running = &running, .token = &test_token };
        const free = try listener();
        std.posix.close(free.fd);
        // The testing allocator finds what is freed under the listener, and what is not freed at all.
        var server = try UiControlServer.init(std.testing.allocator, &app, free.port);
        try server.startInThread();
        const client = if (with_client) try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, free.port)) else null;
        defer if (client) |c| c.close();
        if (client) |c| {
            try c.writeAll("GET /?token=" ++ test_token ++ " HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
                "Sec-WebSocket-Version: 13\r\n\r\n");
            var answer: [256]u8 = undefined;
            const n = try c.read(&answer);
            try std.testing.expect(std.mem.startsWith(u8, answer[0..n], "HTTP/1.1 101"));
        }
        const end = struct {
            fn run(s: *UiControlServer, done: *std.Thread.ResetEvent) void {
                s.deinit();
                done.set();
            }
        };
        var done: std.Thread.ResetEvent = .{};
        const thread = try std.Thread.spawn(.{}, end.run, .{ &server, &done });
        // It stood for ever: a failure says more than a run that hangs.
        done.timedWait(5 * std.time.ns_per_s) catch @panic("the control server does not end");
        thread.join();
    }
}

test "a control server whose port another program or another window has says so, leaves nothing running, and the other keeps the port alone" {
    var running = std.atomic.Value(bool).init(true);
    var app = UiControlApp{ .running = &running };
    const other = try listener();
    var server = try UiControlServer.init(std.testing.allocator, &app, other.port);
    defer server.deinit();
    try std.testing.expectError(error.ListenFailed, server.startInThread());
    try std.testing.expectEqual(@as(?usize, 1), ws_listener.listenersOn("127.0.0.1", other.port));
    std.posix.close(other.fd);

    var first = try UiControlServer.init(std.testing.allocator, &app, other.port);
    defer first.deinit();
    try first.startInThread();
    try std.testing.expectError(error.ListenFailed, server.startInThread());
    try std.testing.expectEqual(@as(?usize, 1), ws_listener.listenersOn("127.0.0.1", other.port));
}

// [serial]: with the test of synth-ctl below it shares the one picture gtk_window takes at a time. In parallel the
// picture asked for here was taken for the one asked for there, which then waited its 5 seconds in vain.
test "a picture still asked for when the window closes does not hold it up [serial]" {
    var running = std.atomic.Value(bool).init(false);
    var app = UiControlApp{ .running = &running };
    gtk_window.screenshot_pending.store(true, .release);
    defer gtk_window.screenshot_pending.store(false, .release);
    var timer = try std.time.Timer.start();
    try std.testing.expect(!app.pictureTaken());
    try std.testing.expect(timer.read() < std.time.ns_per_s);
}

/// The status line the control server on `port` answers a request for `url` from `origin` with.
fn answerTo(port: u16, url: []const u8, origin: ?[]const u8, out: []u8) ![]const u8 {
    const c = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    defer c.close();
    var req: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&req, "GET {s} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
        "Sec-WebSocket-Version: 13\r\n{s}{s}{s}\r\n", .{ url, if (origin != null) "Origin: " else "", origin orelse "", if (origin != null) "\r\n" else "" });
    try c.writeAll(text);
    const n = try c.read(out);
    return out[0 .. std.mem.indexOfScalar(u8, out[0..n], '\r') orelse n];
}

test "the window's control server takes only who brings its token, and from a browser only its own page" {
    var running = std.atomic.Value(bool).init(true);
    const own = "/?token=" ++ test_token;
    const wrong = "/?token=" ++ "5b" ** 16;
    const Case = struct { token: ?*const ws_auth.Token = &test_token, url: []const u8, origin: ?[]const u8 = null, answer: []const u8 };
    for ([_]Case{
        // The test client names no origin; the window's page comes from its files or the dev server.
        .{ .url = own, .answer = "HTTP/1.1 101" },
        .{ .url = own, .origin = "file://", .answer = "HTTP/1.1 101" },
        .{ .url = own, .origin = "null", .answer = "HTTP/1.1 101" },
        .{ .url = own, .origin = "http://localhost:5173", .answer = "HTTP/1.1 101" },
        .{ .url = "/", .answer = "HTTP/1.1 401" },
        .{ .url = wrong, .answer = "HTTP/1.1 401" },
        .{ .url = "/", .origin = "null", .answer = "HTTP/1.1 401" },
        .{ .url = "/", .origin = "http://localhost:5173", .answer = "HTTP/1.1 401" },
        .{ .url = own, .origin = "https://example.com", .answer = "HTTP/1.1 403" },
        .{ .url = own, .origin = "http://localhost.example.com", .answer = "HTTP/1.1 403" },
        // A window that has no token takes nobody.
        .{ .token = null, .url = own, .answer = "HTTP/1.1 401" },
    }) |case| {
        var app = UiControlApp{ .running = &running, .token = case.token };
        const free = try listener();
        std.posix.close(free.fd);
        var server = try UiControlServer.init(std.testing.allocator, &app, free.port);
        defer server.deinit();
        try server.startInThread();
        var out: [256]u8 = undefined;
        errdefer std.debug.print("\n  {s} from {s}: {s} expected\n", .{ case.url, case.origin orelse "no origin", case.answer });
        try std.testing.expectStringStartsWith(try answerTo(free.port, case.url, case.origin, &out), case.answer);
    }
}

test "what the window's control server saves: new files in its own directories, whatever name comes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("window");
    var base = try tmp.dir.openDir("window", .{});
    defer base.close();
    var running = std.atomic.Value(bool).init(false);
    var app = UiControlApp{ .running = &running, .base = base };
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    var req: [512]u8 = undefined;

    for ([_][]const u8{ "gtk_screenshot", "save_screenshot", "save_test_recording" }) |cmd| {
        for ([_][]const u8{ "", "..", "../x", "a/b", "/etc/x", "x.sh", "a b", "a\\u0000b", "a" ** (NAME_MAX + 1) }) |name| {
            const text = try std.fmt.bufPrint(&req, "{{\"cmd\":\"{s}\",\"id_str\":\"{s}\",\"data\":\"e30=\"}}", .{ cmd, name });
            errdefer std.debug.print("\n  {s} '{s}'\n", .{ cmd, name });
            try std.testing.expectEqualStrings(BAD_NAME, buf[0..app.processCommand(text, &buf)]);
        }
    }
    try std.testing.expectError(error.FileNotFound, base.access("tests", .{}));
    try std.testing.expectError(error.FileNotFound, base.access("docs", .{}));

    // One name twice: two files, the first as it was.
    const Saved = struct { ok: bool, path: []const u8 };
    var paths: [2][]u8 = undefined;
    for (&paths, [_][]const u8{ "one", "two" }) |*path, data| {
        const text = try std.fmt.bufPrint(&req, "{{\"cmd\":\"save_test_recording\",\"id_str\":\"a-take_1\",\"data\":\"{s}\"}}", .{data});
        const answer = try std.json.parseFromSlice(Saved, std.testing.allocator, buf[0..app.processCommand(text, &buf)], .{});
        defer answer.deinit();
        path.* = try std.testing.allocator.dupe(u8, answer.value.path);
    }
    defer for (paths) |path| std.testing.allocator.free(path);
    for (paths, [_][]const u8{ "one", "two" }) |path, data| {
        var read: [16]u8 = undefined;
        try std.testing.expectEqualStrings(data, try std.fs.cwd().readFile(path, &read));
        try std.testing.expectStringEndsWith(path, ".json");
    }

    // A directory that is a link leads nowhere.
    try tmp.dir.makeDir("elsewhere");
    try base.symLink("../elsewhere", "docs", .{});
    const text = "{\"cmd\":\"save_screenshot\",\"id_str\":\"x\",\"data\":\"e30=\"}";
    try std.testing.expectEqualStrings("{\"error\":\"create file failed\"}", buf[0..app.processCommand(text, &buf)]);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("elsewhere/screenshots", .{}));
}

test "a new file of the window's control server is never one that is there, nor the one a link names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("tests");
    try tmp.dir.writeFile(.{ .sub_path = "tests/there.json", .data = "kept" });
    try tmp.dir.symLink("../outside.json", "tests/link.json", .{});
    try tmp.dir.symLink("there.json", "tests/inside.json", .{});
    for ([_][]const u8{ "there.json", "link.json", "inside.json" }) |name| {
        try std.testing.expectError(error.PathAlreadyExists, createNew(tmp.dir, "tests", name));
    }
    var read: [16]u8 = undefined;
    try std.testing.expectEqualStrings("kept", try tmp.dir.readFile("tests/there.json", &read));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("outside.json", .{}));
    const new = try createNew(tmp.dir, "tests", "new.json");
    new.close();
}

/// In the place of the GTK thread: takes the one picture asked for.
fn takePicture(dir: std.fs.Dir) void {
    for (0..500) |_| {
        if (gtk_window.screenshot_pending.load(.acquire)) break;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    } else return;
    defer gtk_window.screenshot_pending.store(false, .release);
    var pictures = dir.openDir("docs/screenshots", .{ .iterate = true }) catch return;
    defer pictures.close();
    var it = pictures.iterate();
    const entry = (it.next() catch return) orelse return;
    pictures.writeFile(.{ .sub_path = entry.name, .data = "picture" }) catch {};
}

test "synth-ctl gets a picture from the window, its refusal of a name, and nothing without the token [serial]" {
    const client = @import("ui_control_client.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var running = std.atomic.Value(bool).init(true);
    var app = UiControlApp{ .running = &running, .token = &test_token, .base = tmp.dir };
    const free = try listener();
    std.posix.close(free.fd);
    var server = try UiControlServer.init(std.testing.allocator, &app, free.port);
    defer server.deinit();
    try server.startInThread();
    var out: [1024]u8 = undefined;

    const gtk = try std.Thread.spawn(.{}, takePicture, .{tmp.dir});
    const answer = client.screenshot(std.testing.allocator, free.port, &test_token, "the-window", &out);
    gtk.join();
    const Taken = struct { ok: bool, path: []const u8 };
    const taken = try std.json.parseFromSlice(Taken, std.testing.allocator, try answer, .{ .ignore_unknown_fields = true });
    defer taken.deinit();
    var read: [16]u8 = undefined;
    try std.testing.expectEqualStrings("picture", try std.fs.cwd().readFile(taken.value.path, &read));
    try std.testing.expect(std.mem.indexOf(u8, taken.value.path, "/docs/screenshots/the-window") != null);

    try std.testing.expectEqualStrings(BAD_NAME, try client.screenshot(std.testing.allocator, free.port, &test_token, "../x\"", &out));
    // As long as a name may be, every character six in JSON; one more is not asked for.
    try std.testing.expectEqualStrings(BAD_NAME, try client.screenshot(std.testing.allocator, free.port, &test_token, "\x01" ** NAME_MAX, &out));
    try std.testing.expectError(error.NameTooLong, client.screenshot(std.testing.allocator, free.port, &test_token, "a" ** (NAME_MAX + 1), &out));
    const wrong: ws_auth.Token = ("5b" ** 16).*;
    try std.testing.expect(std.meta.isError(client.screenshot(std.testing.allocator, free.port, &wrong, "x", &out)));
}
