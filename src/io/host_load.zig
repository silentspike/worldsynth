//! A sound the host loads into the plugin: a preset from the host's own
//! browser, a project, a step of the host's undo. None of them comes through
//! the plugin's window; this is how the window and the host's log hear of it.
//!
//! The load runs on the host's main thread and sends nothing to the window
//! itself: one that does not read would hold the host up. It leaves here what
//! there is to tell, and the window's own thread sends it, as a load from the
//! window's browser is told (`WsApp.tellLoaded`). A window that opens later
//! is told as it connects. Never from the audio thread.
const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");
const preset_library = @import("preset_library.zig");
const format = @import("../presets/format.zig");
const WsApp = @import("ws_server.zig").WsApp;

const ROOM = WsApp.CURRENT_ROOM;

pub const Told = struct {
    lock: std.Thread.Mutex = .{},
    /// The `preset_current` of what was loaded last, by the host or in the
    /// window; a project has no name. Empty for the init patch.
    current: [ROOM]u8 = undefined,
    len: usize = 0,
    /// The windows that are open are still to be told.
    fresh: std.atomic.Value(bool) = .init(false),

    fn put(self: *Told, current: []const u8) void {
        self.keep(current);
        self.fresh.store(true, .release);
    }

    /// Chosen in a window, and told by it: only for one that opens later.
    pub fn keep(self: *Told, current: []const u8) void {
        self.lock.lock();
        defer self.lock.unlock();
        @memcpy(self.current[0..current.len], current);
        self.len = current.len;
    }

    pub fn copy(self: *Told, buf: *[ROOM]u8) []const u8 {
        self.lock.lock();
        defer self.lock.unlock();
        @memcpy(buf[0..self.len], self.current[0..self.len]);
        return buf[0..self.len];
    }
};

/// The host loaded a project or a step of its undo (its main thread). It has
/// no name here: the window shows that no preset is the one that sounds.
pub fn project(synth: *clap_plugin.SynthPlugin) void {
    var buf: [ROOM]u8 = undefined;
    synth.last_mix.forget();
    synth.host_load.put(WsApp.currentMessage("", .user, &.{}, &buf));
}

/// The host loaded a preset of its browser (its main thread). `name` is what
/// the window's browser calls it.
pub fn preset(synth: *clap_plugin.SynthPlugin, bank: preset_library.Bank, name: []const u8, report: *const format.Report) void {
    var buf: [ROOM]u8 = undefined;
    synth.last_mix.forget();
    synth.host_load.put(WsApp.currentMessage(name, bank, report, &buf));
    const log = hostLog(synth) orelse return;
    for (report.list()) |*issue| {
        if (issue.kind != .missing_sample) continue;
        var line: [512]u8 = undefined;
        log(synth.host, CLAP_LOG_WARNING, std.fmt.bufPrintZ(&line, "WorldSynth: sound file missing: {s} (layer {c}, oscillator {d}); without it that oscillator is silent", .{
            issue.name(), 'A' + issue.layer, @as(u32, @intFromFloat(issue.value)) + 1,
        }) catch continue);
    }
}

// ── The host's log (ext/log.h) ───────────────────────────────────────

pub const CLAP_EXT_LOG: [*:0]const u8 = "clap.log";
pub const CLAP_LOG_WARNING: i32 = 2;

const LogFn = fn (*const clap_plugin.clap_host_t, i32, [*:0]const u8) callconv(.c) void;
pub const clap_host_log_t = extern struct { log: ?*const LogFn };

fn hostLog(synth: *clap_plugin.SynthPlugin) ?*const LogFn {
    const get = synth.host.get_extension orelse return null;
    const ext: *const clap_host_log_t = @ptrCast(@alignCast(get(synth.host, CLAP_EXT_LOG) orelse return null));
    return ext.log;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;
const param = @import("../engine/param.zig");
const clap_state = @import("clap_state.zig");
const clap_presets = @import("clap_presets.zig");
const PluginWindow = @import("plugin_window.zig").PluginWindow;

/// A host with a log, its browser and its streams.
const Host = struct {
    var logged: [1024]u8 = undefined;
    var logged_len: usize = 0;
    var rescans: usize = 0;
    var state: [512 * 1024]u8 = undefined;
    var state_len: usize = 0;
    var read_at: usize = 0;

    fn log(_: *const clap_plugin.clap_host_t, severity: i32, msg: [*:0]const u8) callconv(.c) void {
        const text = std.mem.span(msg);
        std.debug.assert(severity == CLAP_LOG_WARNING and logged_len + text.len < logged.len);
        @memcpy(logged[logged_len..][0..text.len], text);
        logged[logged_len + text.len] = '\n';
        logged_len += text.len + 1;
    }
    fn rescan(_: *const clap_plugin.clap_host_t, _: u32) callconv(.c) void {
        rescans += 1;
    }
    const log_ext = clap_host_log_t{ .log = log };
    const params_ext = @import("plugin_window.zig").clap_host_params_t{ .rescan = rescan, .clear = null, .request_flush = null };
    fn extension(_: *const clap_plugin.clap_host_t, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
        if (std.mem.eql(u8, std.mem.span(id), std.mem.span(CLAP_EXT_LOG))) return &log_ext;
        if (std.mem.eql(u8, std.mem.span(id), "clap.params")) return &params_ext;
        return null;
    }
    const host = clap_plugin.clap_host_t{
        .clap_version = clap_plugin.CLAP_VERSION,
        .host_data = null,
        .name = "test",
        .vendor = "",
        .url = "",
        .version = "",
        .get_extension = extension,
        .request_restart = null,
        .request_process = null,
        .request_callback = null,
    };
    fn write(_: *const clap_state.clap_ostream_t, bytes: *const anyopaque, n: u64) callconv(.c) i64 {
        @memcpy(state[state_len..][0..n], @as([*]const u8, @ptrCast(bytes))[0..n]);
        state_len += n;
        return @intCast(n);
    }
    fn read(_: *const clap_state.clap_istream_t, into: *anyopaque, n: u64) callconv(.c) i64 {
        const take = @min(n, state_len - read_at);
        @memcpy(@as([*]u8, @ptrCast(into))[0..take], state[read_at..][0..take]);
        read_at += take;
        return @intCast(take);
    }
};

/// A window's program, as far as it listens: what the server sent so far.
const Listener = struct {
    stream: std.net.Stream,
    got: []u8,
    len: usize = 0,

    fn open(w: *const PluginWindow, room: []u8) !Listener {
        const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, w.port));
        errdefer stream.close();
        const patience = std.posix.timeval{ .sec = 5, .usec = 0 };
        try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&patience));
        var ask: [512]u8 = undefined;
        try stream.writeAll(try std.fmt.bufPrint(&ask, "GET /?token={s} HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++ // gitleaks:allow (the sample nonce of RFC 6455, no secret)
            "Sec-WebSocket-Version: 13\r\n\r\n", .{&w.token}));
        var self = Listener{ .stream = stream, .got = room };
        _ = try self.hears("HTTP/1.1 101 ");
        return self;
    }

    /// Reads until `what` has come: frames of a server carry their text as it is.
    fn hears(self: *Listener, what: []const u8) !usize {
        while (true) {
            if (std.mem.indexOf(u8, self.got[0..self.len], what)) |at| return at;
            if (self.len == self.got.len) return error.NotHeard;
            const n = self.stream.read(self.got[self.len..]) catch return error.NotHeard;
            if (n == 0) return error.ConnectionClosed;
            self.len += n;
        }
    }
};

test "host load: a preset of the host's browser and a project reach the plugin's window, the one that is open and the one opened later, a missing sound file is named there and in the host's log, and the window has nothing left to undo" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The cutoff is one no default has: the window is found to hold it.
    try tmp.dir.writeFile(.{ .sub_path = "No File Here.wsp", .data = std.fmt.comptimePrint(
        \\{{"worldsynth_preset": {d}, "layers": [{{"params": {{"osc1_engine": {d}, "filter_cutoff": 1234.5}}, "samples": [null, "host-load-test/none.wav", null]}}]}}
    , .{ format.VERSION, param.OSC_ENGINE_SAMPLE }) });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = try tmp.dir.realpath("No File Here.wsp", &path_buf);
    path_buf[real.len] = 0;
    const path: [*:0]const u8 = path_buf[0..real.len :0];
    const CURRENT = "{\"type\":\"preset_current\",\"name\":\"No File Here\",\"bank\":\"user\",\"issues\":1," ++
        "\"missing_samples\":[{\"layer\":0,\"osc\":1,\"name\":\"host-load-test/none.wav\"}]}";

    const plugin = clap_plugin.plugin_factory.create_plugin.?(&clap_plugin.plugin_factory, &Host.host, clap_plugin.plugin_descriptor.id).?;
    defer plugin.destroy.?(plugin);
    const synth = clap_plugin.get_synth(plugin).?;
    try testing.expect(plugin.init.?(plugin));
    try testing.expect(plugin.activate.?(plugin, 44100.0, 1, 128));
    defer plugin.deactivate.?(plugin);
    // A project of another cutoff, saved before.
    synth.engine.?.param_state.set_param(.filter_cutoff, 2345.5);
    try testing.expect(clap_state.ext_state.save(plugin, &.{ .ctx = null, .write = Host.write }));
    synth.engine.?.param_state.set_param(.filter_cutoff, 500.0);

    const rooms = try testing.allocator.create([3][512 * 1024]u8);
    defer testing.allocator.destroy(rooms);
    const window = try PluginWindow.create(testing.allocator, synth);
    defer window.destroy(testing.allocator);
    try window.start();
    var open = try Listener.open(window, &rooms[0]);
    defer open.stream.close();

    // The preset: its values, then which it is and what it lacks.
    try testing.expect(clap_presets.ext_preset_load.from_location.?(plugin, clap_presets.LOCATION_FILE, path, null));
    const at = try open.hears(CURRENT);
    try testing.expect(std.mem.indexOf(u8, open.got[0..at], "1234.5") != null);
    try testing.expectEqualStrings("WorldSynth: sound file missing: host-load-test/none.wav (layer A, oscillator 2); without it that oscillator is silent\n", Host.logged[0..Host.logged_len]);
    try testing.expectEqual(@as(usize, 1), Host.rescans);
    var later = try Listener.open(window, &rooms[1]);
    _ = try later.hears(CURRENT);
    later.stream.close();

    // A control turned in the window is a step of the window's history.
    const reply = rooms[2][0 .. 64 * 1024];
    const turn = comptime std.fmt.comptimePrint("{{\"cmd\":\"set_param\",\"id\":{d},\"val\":777.5}}", .{@intFromEnum(param.ParamID.filter_cutoff)});
    _ = window.app.processCommand(turn, reply);
    window.app.history.tick(std.math.maxInt(i64));
    try testing.expectEqual(@as(usize, 1), window.app.history.status().undo);

    // An effect switched off in the window: gone with the sound it belonged to.
    try testing.expect(synth.last_mix.note(@intFromEnum(param.ParamID.fx_reverb_mix), 0.35));
    // The project: its values, and that no preset is the one that sounds.
    const PROJECT = "{\"type\":\"preset_current\",\"name\":\"\",\"bank\":\"user\",\"issues\":0}";
    open.len = 0;
    try testing.expect(clap_state.ext_state.load(plugin, &.{ .ctx = null, .read = Host.read }));
    const then = try open.hears(PROJECT);
    try testing.expectEqual(@as(u64, 0), synth.last_mix.held[0][0].load(.acquire));
    try testing.expect(std.mem.indexOf(u8, open.got[0..then], "2345.5") != null);
    try testing.expectEqual(@as(usize, 2), Host.rescans);
    // Put back into the project, the window's step would make a sound that
    // never was.
    const undone = window.app.processCommand("{\"cmd\":\"undo\"}", reply);
    try testing.expect(std.mem.indexOf(u8, reply[0..undone], "nothing to undo") != null);
    try testing.expectEqual(@as(f64, 2345.5), synth.engine.?.param_state.latest_value(@intFromEnum(param.ParamID.filter_cutoff)));
    var last = try Listener.open(window, &rooms[2]);
    defer last.stream.close();
    _ = try last.hears(PROJECT);

    // The window goes back to the init patch: one that opens now has nothing to be told.
    _ = window.app.processCommand("{\"cmd\":\"preset_load\",\"id\":0}", rooms[1][0 .. 64 * 1024]);
    var buf: [ROOM]u8 = undefined;
    try testing.expectEqualStrings("", synth.host_load.copy(&buf));
}
