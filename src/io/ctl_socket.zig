const std = @import("std");
const rt = @import("rt.zig");
const posix = std.posix;
const AlsaClient = @import("alsa.zig").AlsaClient;
const param_mod = @import("../engine/param.zig");
const ParamID = param_mod.ParamID;
const ParamState = param_mod.ParamState;
const builtin = @import("builtin");

// -- CTL Socket Server (WP-135) ------------------------------------------------
// Unix Domain Socket server for programmatic control of WorldSynth.
// JSON Lines protocol over AF.UNIX SOCK.STREAM on /tmp/synth.sock.
//
// Design:
//   - IO-Thread: CtlServer runs in a dedicated thread (NOT audio thread)
//   - poll()-based: 100ms timeout on listen FD for clean shutdown
//   - Zero heap per connection: all buffers on stack
//   - Single-client sequential: CLI opens, sends request, gets response, closes
//
// Protocol:
//   Request:  {"cmd":"param","id":"filter_cutoff","value":1000}\n
//   Response: {"ok":true,"data":{...}}\n  or  {"ok":false,"error":"..."}\n

// -- ParamID name lookup (comptime) -------------------------------------------

const param_fields = @typeInfo(ParamID).@"enum".fields;

/// Comptime-generated lookup: string name -> ParamID enum value.
/// Only includes named fields (excludes non-exhaustive `_` sentinel).
fn lookupParamId(name: []const u8) ?ParamID {
    inline for (param_fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return @enumFromInt(field.value);
        }
    }
    return null;
}

/// Comptime-generated reverse lookup: ParamID enum value -> string name.
fn paramIdName(id: ParamID) ?[]const u8 {
    inline for (param_fields) |field| {
        if (field.value == @intFromEnum(id)) {
            return field.name;
        }
    }
    return null;
}

// -- Metering source (pointer struct to main.zig atomics) ---------------------

pub const MeteringSource = struct {
    peak_l: *std.atomic.Value(u32),
    peak_r: *std.atomic.Value(u32),
    rms: *std.atomic.Value(u32),
    /// RMS of the last monitor interval per channel (* 10000). `rms` is the
    /// mean since the start (for the health report); a meter shows these.
    level_l: ?*std.atomic.Value(u32) = null,
    level_r: ?*std.atomic.Value(u32) = null,
    dc_offset: *std.atomic.Value(i32),
    voices: *std.atomic.Value(u32),
    cb_last_ns: *std.atomic.Value(u64),
    xrun_count: *std.atomic.Value(u32),
    true_peak: *std.atomic.Value(u32),
    clip_count: *std.atomic.Value(u32),
    /// The stereo image of the last half second (stereo_meter.zig): the
    /// channels' correlation and the side against mid in dB, * 10000;
    /// stereo_meter.SILENT when there is none (silence).
    stereo_correlation: ?*std.atomic.Value(i32) = null,
    stereo_width: ?*std.atomic.Value(i32) = null,
};

// -- Request parsing ----------------------------------------------------------

const Command = enum {
    param,
    metering,
    state,
    capture,
};

const CtlRequest = struct {
    cmd: []const u8,
    id: ?[]const u8 = null,
    value: ?f64 = null,
    duration_ms: ?u32 = null,
};

// -- Buffer sizes -------------------------------------------------------------

const REQ_BUF_SIZE: usize = 4096;
const RESP_BUF_SIZE: usize = 8192; // state query can be large
const POLL_TIMEOUT_MS: i32 = 100;
const SOCK_PATH_MAX: usize = 108;

// -- CtlServer ----------------------------------------------------------------

pub const CtlServer = struct {
    socket_fd: posix.socket_t,
    thread: ?std.Thread,
    running: std.atomic.Value(bool),
    param_state: *ParamState,
    metering: MeteringSource,
    path_buf: [SOCK_PATH_MAX]u8,
    path_len: usize,

    pub fn init(
        param_state: *ParamState,
        metering: MeteringSource,
        socket_path: []const u8,
    ) !CtlServer {
        if (socket_path.len >= SOCK_PATH_MAX) return error.PathTooLong;

        // Remove stale socket file from previous crash
        std.fs.deleteFileAbsolute(socket_path) catch {};

        // Create Unix Domain Socket
        const sock = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        errdefer posix.close(sock);

        // Bind to socket path
        var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
        addr.family = posix.AF.UNIX;
        @memcpy(addr.path[0..socket_path.len], socket_path);

        try posix.bind(sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));

        // For its user alone, whatever the umask: nothing else asks who it is.
        try posix.fchmodat(posix.AT.FDCWD, socket_path, 0o600, 0);

        // Listen with backlog of 1 (sequential single-client)
        try posix.listen(sock, 1);

        var path_buf: [SOCK_PATH_MAX]u8 = std.mem.zeroes([SOCK_PATH_MAX]u8);
        @memcpy(path_buf[0..socket_path.len], socket_path);

        return .{
            .socket_fd = sock,
            .thread = null,
            .running = std.atomic.Value(bool).init(false),
            .param_state = param_state,
            .metering = metering,
            .path_buf = path_buf,
            .path_len = socket_path.len,
        };
    }

    pub fn deinit(self: *CtlServer) void {
        self.stop();
        posix.close(self.socket_fd);
        // Clean up socket file
        std.fs.deleteFileAbsolute(self.path_buf[0..self.path_len]) catch {};
    }

    pub fn start(self: *CtlServer) !void {
        self.running.store(true, .release);
        self.thread = try std.Thread.spawn(.{ .stack_size = rt.WORKER_STACK_SIZE }, acceptLoop, .{self});
    }

    pub fn stop(self: *CtlServer) void {
        if (self.thread) |t| {
            self.running.store(false, .release);
            t.join();
            self.thread = null;
        }
    }

    fn acceptLoop(self: *CtlServer) void {
        var poll_fds = [1]posix.pollfd{.{
            .fd = self.socket_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};

        while (self.running.load(.acquire)) {
            const n = posix.poll(&poll_fds, POLL_TIMEOUT_MS) catch continue;
            if (n == 0) continue; // timeout, check running flag

            if (poll_fds[0].revents & posix.POLL.IN != 0) {
                const conn = posix.accept(self.socket_fd, null, null, posix.SOCK.CLOEXEC) catch continue;
                defer posix.close(conn);
                self.handleConnection(conn);
            }
        }
    }

    fn handleConnection(self: *CtlServer, conn: posix.socket_t) void {
        // Read request line (stack-allocated buffer)
        var req_buf: [REQ_BUF_SIZE]u8 = undefined;
        var total: usize = 0;

        // Read until newline or buffer full
        while (total < req_buf.len) {
            const n = posix.read(conn, req_buf[total..]) catch break;
            if (n == 0) break; // connection closed
            total += n;
            // Check for newline delimiter
            if (std.mem.indexOfScalar(u8, req_buf[0..total], '\n') != null) break;
        }

        if (total == 0) return;

        // Trim trailing newline
        const line_end = std.mem.indexOfScalar(u8, req_buf[0..total], '\n') orelse total;
        const line = req_buf[0..line_end];

        // Parse + dispatch + respond
        var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
        const resp_len = self.processRequest(line, &resp_buf);
        if (resp_len > 0) {
            // Write response + newline
            _ = posix.write(conn, resp_buf[0..resp_len]) catch {};
            _ = posix.write(conn, "\n") catch {};
        }
    }

    fn processRequest(self: *CtlServer, line: []const u8, resp_buf: []u8) usize {
        // Parse JSON request using FixedBufferAllocator (zero heap)
        var fba_buf: [REQ_BUF_SIZE]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);

        const parsed = std.json.parseFromSlice(
            CtlRequest,
            fba.allocator(),
            line,
            .{ .ignore_unknown_fields = true },
        ) catch {
            return writeError(resp_buf, "invalid JSON request");
        };
        const req = parsed.value;

        // Dispatch command
        const cmd = std.meta.stringToEnum(Command, req.cmd) orelse {
            return writeError(resp_buf, "unknown command");
        };

        return switch (cmd) {
            .param => self.handleParam(req, resp_buf),
            .metering => self.handleMetering(resp_buf),
            .state => self.handleState(resp_buf),
            .capture => handleCapture(req, resp_buf),
        };
    }

    fn handleParam(self: *CtlServer, req: CtlRequest, buf: []u8) usize {
        const id_str = req.id orelse return writeError(buf, "param requires 'id' field");
        const param_id = lookupParamId(id_str) orelse return writeError(buf, "unknown param id");

        if (req.value) |val| {
            // SET: write parameter
            self.param_state.set_param(param_id, val);
            return writeParamResponse(buf, id_str, val);
        } else {
            // GET: read current value
            const current = self.param_state.latest_value(@intFromEnum(param_id));
            return writeParamResponse(buf, id_str, current);
        }
    }

    fn handleMetering(self: *CtlServer, buf: []u8) usize {
        // Read all metering atomics with .acquire ordering
        const peak_l_raw = self.metering.peak_l.load(.acquire);
        const peak_r_raw = self.metering.peak_r.load(.acquire);
        const rms_raw = self.metering.rms.load(.acquire);
        const dc_raw = self.metering.dc_offset.load(.acquire);
        const voices_val = self.metering.voices.load(.acquire);
        const cb_ns = self.metering.cb_last_ns.load(.acquire);
        const xruns = self.metering.xrun_count.load(.acquire);
        const true_peak_raw = self.metering.true_peak.load(.acquire);
        const clips = self.metering.clip_count.load(.acquire);

        // Convert scaled integer atomics to float
        const scale: f64 = 10000.0;
        const scale_dc: f64 = 1000000.0;

        const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"data\":{{" ++
            "\"peak_l\":{d:.4},\"peak_r\":{d:.4}," ++
            "\"rms\":{d:.4},\"dc_offset\":{d:.6}," ++
            "\"true_peak\":{d:.4}," ++
            "\"voices\":{d},\"cb_last_ns\":{d}," ++
            "\"xruns\":{d},\"clips\":{d}" ++
            "}}}}", .{
            @as(f64, @floatFromInt(peak_l_raw)) / scale,
            @as(f64, @floatFromInt(peak_r_raw)) / scale,
            @as(f64, @floatFromInt(rms_raw)) / scale,
            @as(f64, @floatFromInt(dc_raw)) / scale_dc,
            @as(f64, @floatFromInt(true_peak_raw)) / scale,
            voices_val,
            cb_ns,
            xruns,
            clips,
        }) catch return 0;
        return result.len;
    }

    fn handleState(self: *CtlServer, buf: []u8) usize {
        @setEvalBranchQuota(5000);
        var stream = std.io.fixedBufferStream(buf);
        const w = stream.writer();

        w.writeAll("{\"ok\":true,\"data\":{") catch return 0;

        var first = true;
        var copy: param_mod.ParamSnapshot = undefined;
        self.param_state.copy_latest(&copy);
        inline for (param_fields) |field| {
            const val = copy.values[field.value];
            if (!first) {
                w.writeAll(",") catch return 0;
            }
            first = false;
            w.print("\"{s}\":{d}", .{ field.name, val }) catch return 0;
        }

        w.print(",\"version\":{d}}}}}", .{copy.version}) catch return 0;

        return stream.pos;
    }

    /// Records what the engine plays, as the WebSocket's `record` does: into
    /// the recordings' directory under `id`, or without one into the one file
    /// for that. The answer names the file; `.ready` beside it says it is complete.
    fn handleCapture(req: CtlRequest, buf: []u8) usize {
        const ms = AlsaClient.recordMs(req.duration_ms orelse 1000);
        switch (AlsaClient.requestRecording(ms, req.id)) {
            .accepted => {},
            .busy => return writeError(buf, "a recording is running, or no audio is"),
            .bad_id => return writeError(buf, "an id takes letters, digits, _ and -, at most 64"),
            .no_own_dir => return writeError(buf, "the recordings' directory is not there"),
        }
        var path_buf: [AlsaClient.RECORD_PATH_MAX]u8 = undefined;
        const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"data\":{{\"path\":\"{s}\",\"duration_ms\":{d}}}}}", .{ AlsaClient.recordingPath(&path_buf, req.id), ms }) catch return 0;
        return result.len;
    }
};

// -- JSON response helpers (fmt-based, zero-alloc) ----------------------------

fn writeError(buf: []u8, msg: []const u8) usize {
    const result = std.fmt.bufPrint(buf, "{{\"ok\":false,\"error\":\"{s}\"}}", .{msg}) catch return 0;
    return result.len;
}

fn writeParamResponse(buf: []u8, id: []const u8, value: f64) usize {
    const result = std.fmt.bufPrint(buf, "{{\"ok\":true,\"data\":{{\"id\":\"{s}\",\"value\":{d}}}}}", .{ id, value }) catch return 0;
    return result.len;
}

// -- Tests --------------------------------------------------------------------

test "param name lookup: known ids" {
    try std.testing.expectEqual(ParamID.filter_cutoff, lookupParamId("filter_cutoff").?);
    try std.testing.expectEqual(ParamID.master_volume, lookupParamId("master_volume").?);
    try std.testing.expectEqual(ParamID.osc1_engine, lookupParamId("osc1_engine").?);
    try std.testing.expectEqual(ParamID.env_attack, lookupParamId("env_attack").?);
}

test "param name lookup: unknown id returns null" {
    try std.testing.expect(lookupParamId("nonexistent_param") == null);
    try std.testing.expect(lookupParamId("") == null);
    try std.testing.expect(lookupParamId("FILTER_CUTOFF") == null); // case sensitive
}

test "param id to name: reverse lookup" {
    try std.testing.expectEqualStrings("filter_cutoff", paramIdName(.filter_cutoff).?);
    try std.testing.expectEqualStrings("master_volume", paramIdName(.master_volume).?);
}

test "write error response: valid JSON" {
    var buf: [256]u8 = undefined;
    const len = writeError(&buf, "test error");
    try std.testing.expect(len > 0);
    const json_str = buf[0..len];

    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct {
        ok: bool,
        @"error": []const u8,
    }, fba.allocator(), json_str, .{});
    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("test error", parsed.value.@"error");
}

test "write param response: valid JSON" {
    var buf: [256]u8 = undefined;
    const len = writeParamResponse(&buf, "filter_cutoff", 2000.0);
    try std.testing.expect(len > 0);
    const json_str = buf[0..len];

    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const Response = struct {
        ok: bool,
        data: struct {
            id: []const u8,
            value: f64,
        },
    };
    const parsed = try std.json.parseFromSlice(Response, fba.allocator(), json_str, .{});
    try std.testing.expect(parsed.value.ok);
    try std.testing.expectEqualStrings("filter_cutoff", parsed.value.data.id);
    try std.testing.expectEqual(@as(f64, 2000.0), parsed.value.data.value);
}

test "processRequest: param set" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"param\",\"id\":\"filter_cutoff\",\"value\":5000}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    // Verify param was set
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 5000.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
}

test "processRequest: param get" {
    var state: ParamState = undefined;
    state.init();
    state.set_param(.filter_cutoff, 3333.0);

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"param\",\"id\":\"filter_cutoff\"}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    // Parse response to verify value
    var fba_buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const Response = struct {
        ok: bool,
        data: struct { id: []const u8, value: f64 },
    };
    const parsed = try std.json.parseFromSlice(Response, fba.allocator(), resp_buf[0..resp_len], .{});
    try std.testing.expect(parsed.value.ok);
    try std.testing.expectEqual(@as(f64, 3333.0), parsed.value.data.value);
}

test "processRequest: metering" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    metering_atoms.peak_l.store(5000, .release); // 0.5
    metering_atoms.rms.store(2500, .release); // 0.25
    metering_atoms.voices.store(4, .release);

    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"metering\"}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    // Verify it's valid JSON with ok=true
    var fba_buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct { ok: bool }, fba.allocator(), resp_buf[0..resp_len], .{ .ignore_unknown_fields = true });
    try std.testing.expect(parsed.value.ok);
}

test "processRequest: state query" {
    var state: ParamState = undefined;
    state.init();
    state.set_param(.filter_cutoff, 999.0);

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"state\"}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    // Verify valid JSON with ok=true
    var fba_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct { ok: bool }, fba.allocator(), resp_buf[0..resp_len], .{ .ignore_unknown_fields = true });
    try std.testing.expect(parsed.value.ok);
}

test "processRequest: unknown command (AC-N1)" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"invalid_command\"}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct {
        ok: bool,
        @"error": []const u8,
    }, fba.allocator(), resp_buf[0..resp_len], .{});
    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("unknown command", parsed.value.@"error");
}

test "processRequest: invalid JSON (AC-N1)" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "not valid json at all";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct {
        ok: bool,
        @"error": []const u8,
    }, fba.allocator(), resp_buf[0..resp_len], .{});
    try std.testing.expect(!parsed.value.ok);
}

test "processRequest: param with unknown id (AC-N1)" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"param\",\"id\":\"nonexistent\"}";
    var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
    const resp_len = server.processRequest(req_json, &resp_buf);
    try std.testing.expect(resp_len > 0);

    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = try std.json.parseFromSlice(struct {
        ok: bool,
        @"error": []const u8,
    }, fba.allocator(), resp_buf[0..resp_len], .{});
    try std.testing.expect(!parsed.value.ok);
    try std.testing.expectEqualStrings("unknown param id", parsed.value.@"error");
}

/// A socket of this test run's own: two runs on one machine at a time shared
/// one path, and a test that could not listen there passed without testing.
fn test_path(buf: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/worldsynth-{s}-{d}.sock", .{ name, std.os.linux.getpid() });
}

test "socket server: start and stop" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var path_buf: [64]u8 = undefined;
    const path = try test_path(&path_buf, "test-ctl");

    var server = try CtlServer.init(
        &state,
        metering_atoms.source(),
        path,
    );
    defer server.deinit();

    try server.start();
    std.Thread.sleep(10_000_000); // 10ms for thread to start
    server.stop();
}

test "socket server: only its user may connect, whatever the umask" {
    var state: ParamState = undefined;
    state.init();
    var metering_atoms = makeDummyMetering();
    var path_buf: [64]u8 = undefined;
    const path = try test_path(&path_buf, "test-ctl-mode");
    const before = std.os.linux.syscall1(.umask, 0);
    defer _ = std.os.linux.syscall1(.umask, before);
    var server = try CtlServer.init(&state, metering_atoms.source(), path);
    defer server.deinit();
    const stat = try posix.fstatat(posix.AT.FDCWD, path, 0);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, stat.mode) & 0o777);
}

test "processRequest: capture says why it records nothing, and names the file of an id" {
    var state: ParamState = undefined;
    state.init();
    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);
    var buf: [RESP_BUF_SIZE]u8 = undefined;
    // No audio runs in this test.
    for ([_][]const u8{ "{\"cmd\":\"capture\",\"id\":null,\"duration_ms\":500}", "{\"cmd\":\"capture\"}" }) |request| {
        const n = server.processRequest(request, &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "no audio is") != null);
    }
    for ([_][]const u8{ "../x", "a b", "" }) |id| {
        var req: [64]u8 = undefined;
        const n = server.processRequest(try std.fmt.bufPrint(&req, "{{\"cmd\":\"capture\",\"id\":\"{s}\"}}", .{id}), &buf);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "an id takes") != null);
    }
    var path_buf: [AlsaClient.RECORD_PATH_MAX]u8 = undefined;
    try std.testing.expectStringEndsWith(AlsaClient.recordingPath(&path_buf, "take-1"), "/take-1.raw");
    try std.testing.expectEqual(@as(u32, 100), AlsaClient.recordMs(1));
    try std.testing.expectEqual(@as(u32, 30_000), AlsaClient.recordMs(std.math.maxInt(u32)));
}

test "socket server: roundtrip param set (AC-1, AC-4)" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var path_buf: [64]u8 = undefined;
    const path = try test_path(&path_buf, "test-ctl-rt");

    var server = try CtlServer.init(
        &state,
        metering_atoms.source(),
        path,
    );
    defer server.deinit();
    try server.start();
    defer server.stop();
    std.Thread.sleep(10_000_000); // 10ms

    // Connect as client
    const client = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(client);

    var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
    addr.family = posix.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    try posix.connect(client, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));

    // Send param set request
    const req = "{\"cmd\":\"param\",\"id\":\"filter_cutoff\",\"value\":4200}\n";
    _ = try posix.write(client, req);

    // Read response
    var resp_buf: [1024]u8 = undefined;
    const n = try posix.read(client, &resp_buf);
    try std.testing.expect(n > 0);

    // Verify param was actually set
    const snap = state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 4200.0), snap.values[@intFromEnum(ParamID.filter_cutoff)]);
}

test "benchmark: WP-135 param set roundtrip" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var path_buf: [64]u8 = undefined;
    const path = try test_path(&path_buf, "bench-ctl");

    var server = try CtlServer.init(
        &state,
        metering_atoms.source(),
        path,
    );
    defer server.deinit();
    try server.start();
    defer server.stop();
    std.Thread.sleep(20_000_000); // 20ms

    const runs = 5;
    const iters = 100;
    var times: [runs]u64 = undefined;

    for (&times) |*t| {
        var timer = try std.time.Timer.start();
        for (0..iters) |i| {
            const client = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
            defer posix.close(client);

            var caddr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
            caddr.family = posix.AF.UNIX;
            @memcpy(caddr.path[0..path.len], path);
            try posix.connect(client, @ptrCast(&caddr), @sizeOf(posix.sockaddr.un));

            var val_buf: [128]u8 = undefined;
            const req = try std.fmt.bufPrint(&val_buf, "{{\"cmd\":\"param\",\"id\":\"filter_cutoff\",\"value\":{d}}}\n", .{@as(f64, @floatFromInt(i))});
            _ = try posix.write(client, req);

            var resp_buf: [1024]u8 = undefined;
            _ = try posix.read(client, &resp_buf);
        }
        t.* = timer.read();
    }

    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op_ms = median_ns / @as(f64, iters) / 1_000_000.0;

    const is_debug = builtin.mode == .Debug;
    const threshold: f64 = if (is_debug) 20.0 else 5.0;

    std.debug.print("\n  [WP-135] Param set roundtrip — {d} iters, {d} runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.3}ms/op\n", .{per_op_ms});
    std.debug.print("    Threshold: < {d:.0}ms (mode: {s})\n", .{ threshold, @tagName(builtin.mode) });

    try std.testing.expect(per_op_ms < threshold);
}

test "benchmark: WP-135 state query" {
    var state: ParamState = undefined;
    state.init();

    var metering_atoms = makeDummyMetering();
    var server = makeTestServer(&state, &metering_atoms);

    const req_json = "{\"cmd\":\"state\"}";
    const runs = 5;
    const iters = 1000;
    var times: [runs]u64 = undefined;

    // Warmup
    for (0..100) |_| {
        var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
        std.mem.doNotOptimizeAway(server.processRequest(req_json, &resp_buf));
    }

    for (&times) |*t| {
        var timer = try std.time.Timer.start();
        for (0..iters) |_| {
            var resp_buf: [RESP_BUF_SIZE]u8 = undefined;
            std.mem.doNotOptimizeAway(server.processRequest(req_json, &resp_buf));
        }
        t.* = timer.read();
    }

    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op_us = median_ns / @as(f64, iters) / 1000.0;

    const is_debug = builtin.mode == .Debug;
    const threshold: f64 = if (is_debug) 5000.0 else 1000.0;

    std.debug.print("\n  [WP-135] State query — {d} iters, {d} runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.1}us/query\n", .{per_op_us});
    std.debug.print("    Threshold: < {d:.0}us (mode: {s})\n", .{ threshold, @tagName(builtin.mode) });

    try std.testing.expect(per_op_us < threshold);
}

// -- Test helpers -------------------------------------------------------------

pub const DummyMeteringAtoms = struct {
    peak_l: std.atomic.Value(u32),
    peak_r: std.atomic.Value(u32),
    rms: std.atomic.Value(u32),
    dc_offset: std.atomic.Value(i32),
    voices: std.atomic.Value(u32),
    cb_last_ns: std.atomic.Value(u64),
    xrun_count: std.atomic.Value(u32),
    true_peak: std.atomic.Value(u32),
    clip_count: std.atomic.Value(u32),

    pub fn source(self: *DummyMeteringAtoms) MeteringSource {
        return .{
            .peak_l = &self.peak_l,
            .peak_r = &self.peak_r,
            .rms = &self.rms,
            .dc_offset = &self.dc_offset,
            .voices = &self.voices,
            .cb_last_ns = &self.cb_last_ns,
            .xrun_count = &self.xrun_count,
            .true_peak = &self.true_peak,
            .clip_count = &self.clip_count,
        };
    }
};

pub fn makeDummyMetering() DummyMeteringAtoms {
    return .{
        .peak_l = std.atomic.Value(u32).init(0),
        .peak_r = std.atomic.Value(u32).init(0),
        .rms = std.atomic.Value(u32).init(0),
        .dc_offset = std.atomic.Value(i32).init(0),
        .voices = std.atomic.Value(u32).init(0),
        .cb_last_ns = std.atomic.Value(u64).init(0),
        .xrun_count = std.atomic.Value(u32).init(0),
        .true_peak = std.atomic.Value(u32).init(0),
        .clip_count = std.atomic.Value(u32).init(0),
    };
}

fn makeTestServer(state: *ParamState, metering_atoms: *DummyMeteringAtoms) CtlServer {
    return .{
        .socket_fd = -1,
        .thread = null,
        .running = std.atomic.Value(bool).init(false),
        .param_state = state,
        .metering = metering_atoms.source(),
        .path_buf = std.mem.zeroes([SOCK_PATH_MAX]u8),
        .path_len = 0,
    };
}
