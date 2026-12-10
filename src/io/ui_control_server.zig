const std = @import("std");
const ws = @import("websocket");
const gtk_window = @import("gtk_window.zig");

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

        // Wait up to 5 seconds for screenshot to complete
        var waited: u32 = 0;
        while (gtk_window.screenshot_pending.load(.acquire) and waited < 50) : (waited += 1) {
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }

        if (waited >= 50) {
            return writeResp(buf, "{\"error\":\"screenshot timeout\"}");
        }

        return okPathFrom(buf, path, self.ws_url);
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
        self.app.removeClient(self.conn);
        log.info("UI control client disconnected", .{});
    }
};

// ── Server lifecycle ────────────────────────────────────────────────

pub const UiControlServer = struct {
    server: ws.server.Server(UiControlHandler),
    app: *UiControlApp,
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, app: *UiControlApp, port: u16) !UiControlServer {
        const server = try ws.server.Server(UiControlHandler).init(allocator, .{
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
        return .{ .server = server, .app = app };
    }

    pub fn startInThread(self: *UiControlServer) !void {
        log.info("UI control server starting on 127.0.0.1:9091", .{});
        self.thread = self.server.listenInNewThread(self.app) catch |err| {
            log.err("UI control server listen failed: {}", .{err});
            return err;
        };
    }

    pub fn deinit(self: *UiControlServer) void {
        self.server.deinit();
        if (self.thread) |t| t.join();
    }
};
