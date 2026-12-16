const std = @import("std");
const ws = @import("websocket");
const gtk_window = @import("gtk_window.zig");
const ws_listener = @import("ws_listener.zig");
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

const ClientSlot = struct {
    conn: ?*ws.server.Conn = null,
};

pub const UiControlApp = struct {
    running: *std.atomic.Value(bool),
    /// The engine this window is connected to (--ws-url), told with every
    /// picture: a client can see that it is not its own window's (#538).
    ws_url: []const u8 = "",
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
        const ts = @as(u64, @intCast(std.time.milliTimestamp()));
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = absolutePath(&path_buf, "docs/screenshots/{s}_{d}.png", .{ name, ts }) orelse
            return writeResp(buf, "{\"error\":\"path format error\"}");

        // Ensure directory exists
        std.fs.cwd().makePath("docs/screenshots") catch {};

        // Request screenshot from GTK thread
        if (!gtk_window.requestScreenshot(path))
            return writeResp(buf, "{\"error\":\"screenshot busy or path too long\"}");

        if (!self.pictureTaken()) return writeResp(buf, "{\"error\":\"screenshot timeout\"}");
        return okPathFrom(buf, path, self.ws_url);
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

    fn handleSaveScreenshot(_: *UiControlApp, cmd: anytype, buf: []u8) usize {
        const name = cmd.id_str orelse return writeResp(buf, "{\"error\":\"name required\"}");
        const data_b64 = cmd.data orelse return writeResp(buf, "{\"error\":\"data required\"}");
        const ts = @as(u64, @intCast(std.time.milliTimestamp()));
        const ext = if (data_b64.len > 100 and std.mem.startsWith(u8, data_b64, "/9j/")) "jpg" else "png";

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = absolutePath(&path_buf, "docs/screenshots/{s}_{d}.{s}", .{ name, ts, ext }) orelse
            return writeResp(buf, "{\"error\":\"path format error\"}");
        std.fs.cwd().makePath("docs/screenshots") catch {};

        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_b64) catch
            return writeResp(buf, "{\"error\":\"invalid base64 size\"}");
        const decoded = std.heap.page_allocator.alloc(u8, decoded_len) catch
            return writeResp(buf, "{\"error\":\"alloc failed\"}");
        defer std.heap.page_allocator.free(decoded);
        std.base64.standard.Decoder.decode(decoded, data_b64) catch
            return writeResp(buf, "{\"error\":\"base64 decode failed\"}");

        const file = std.fs.cwd().createFile(path, .{}) catch
            return writeResp(buf, "{\"error\":\"create file failed\"}");
        defer file.close();
        file.writeAll(decoded[0..decoded_len]) catch
            return writeResp(buf, "{\"error\":\"write file failed\"}");
        return okPath(buf, path);
    }

    fn handleSaveTestRecording(_: *UiControlApp, cmd: anytype, buf: []u8) usize {
        const name = cmd.id_str orelse return writeResp(buf, "{\"error\":\"name required\"}");
        const json_data = cmd.data orelse return writeResp(buf, "{\"error\":\"data required\"}");

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = absolutePath(&path_buf, "tests/{s}.json", .{name}) orelse
            return writeResp(buf, "{\"error\":\"path format error\"}");
        std.fs.cwd().makePath("tests") catch {};

        const file = std.fs.cwd().createFile(path, .{}) catch
            return writeResp(buf, "{\"error\":\"create file failed\"}");
        defer file.close();
        file.writeAll(json_data) catch
            return writeResp(buf, "{\"error\":\"write file failed\"}");
        return okPath(buf, path);
    }

    /// `fmt` under the window's working directory, as an absolute path in
    /// `out`. The test client runs from any directory: a path relative to
    /// the window's was looked up relative to the client's and not found
    /// (ui_test.py --unit from another directory: 19 of 22, #539).
    fn absolutePath(out: []u8, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.process.getCwd(&cwd_buf) catch return null;
        var rel_buf: [512]u8 = undefined;
        const rel = std.fmt.bufPrint(&rel_buf, fmt, args) catch return null;
        return std.fmt.bufPrint(out, "{s}/{s}", .{ cwd, rel }) catch null;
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

    pub fn init(_: *const ws.Handshake, conn: *ws.server.Conn, app: *UiControlApp) !UiControlHandler {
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
        var app = UiControlApp{ .running = &running };
        const free = try listener();
        std.posix.close(free.fd);
        // The testing allocator finds what is freed under the listener, and what is not freed at all.
        var server = try UiControlServer.init(std.testing.allocator, &app, free.port);
        try server.startInThread();
        const client = if (with_client) try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, free.port)) else null;
        defer if (client) |c| c.close();
        if (client) |c| {
            try c.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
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

test "a picture still asked for when the window closes does not hold it up" {
    var running = std.atomic.Value(bool).init(false);
    var app = UiControlApp{ .running = &running };
    gtk_window.screenshot_pending.store(true, .release);
    defer gtk_window.screenshot_pending.store(false, .release);
    var timer = try std.time.Timer.start();
    try std.testing.expect(!app.pictureTaken());
    try std.testing.expect(timer.read() < std.time.ns_per_s);
}
