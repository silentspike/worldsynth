//! The plugin's window (#524): the whole UI of the standalone, as a program
//! of its own beside the host, hung into the host's window.
//!
//! A process of its own: so that a crash
//! of the UI takes neither the host nor the sound with it. The window is
//! `worldsynth --ui-only`, started with the host's window (X11) to hang
//! into; it reaches its instance over a WebSocket server of the instance,
//! on 127.0.0.1 only, with a token of the instance. Control lines on the
//! window's stdin set its size and show or hide it; when the plugin goes,
//! stdin closes and the window ends.
//!
//! Everything here runs on the host's main thread or on the server's
//! threads. What the audio thread touches is in window_io.zig, a part of
//! the instance.
const std = @import("std");
const spawn_clean = @import("spawn_clean.zig");
const clap_plugin = @import("clap_plugin.zig");
const ws_server = @import("ws_server.zig");
const preset_library = @import("preset_library.zig");
const clap_presets = @import("clap_presets.zig");
const ws_auth = @import("ws_auth.zig");
const ctl_socket = @import("ctl_socket.zig");
const midi_learn_mod = @import("midi_learn.zig");
const x11_embed = @import("x11_embed.zig");
const meter_feed = @import("meter_feed.zig");
const live_picture = @import("live_picture.zig");
const window_io = @import("window_io.zig");
const param = @import("../engine/param.zig");
const Engine = @import("../engine/engine.zig").Engine;

const log = std.log.scoped(.plugin_window);

/// The host's params extension (params.h): `request_flush` asks for a
/// flush while the plugin is not processing (#524 AC-3).
pub const clap_host_params_t = extern struct {
    rescan: ?*const fn (*const clap_plugin.clap_host_t, u32) callconv(.c) void,
    clear: ?*const fn (*const clap_plugin.clap_host_t, u32, u32) callconv(.c) void,
    request_flush: ?*const fn (*const clap_plugin.clap_host_t) callconv(.c) void,
};

pub const CLAP_EXT_PARAMS: [*:0]const u8 = "clap.params";

/// Parameters of each layer, a bit each.
const HostSet = [param.LAYER_COUNT][param.PARAM_WORDS]u64;
const NONE_SET: HostSet = @splat(@splat(0));

/// The parameters the host set, to every client of `app` (null: none, they
/// are let go): what each holds now, not what the host set. A window may
/// have set it since, and that value stays. And once more a period later:
/// where another thread held the parameters, the audio thread hands its
/// values over with its next block.
fn tellHostValues(app: ?*ws_server.WsApp, values: anytype, set: *HostSet) void {
    const before = set.*;
    set.* = NONE_SET;
    if (app) |a| for (before, 0..) |words, layer| for (words, 0..) |word, w| {
        var bits = word;
        while (bits != 0) : (bits &= bits - 1) a.tellHeld(layer, w * 64 + @ctz(bits));
    };
    while (values.take()) |hv| {
        const named = param.numbered(hv.number) orelse continue;
        const id: usize = @intFromEnum(named.id);
        if (app) |a| a.tellHeld(named.layer, id) else continue;
        set[named.layer][id / 64] |= @as(u64, 1) << @intCast(id % 64);
    }
}

pub const PluginWindow = struct {
    synth: *clap_plugin.SynthPlugin,
    token: ws_auth.Token,
    port: u16,
    app: ws_server.WsApp = undefined,
    server: ?ws_server.WsServer = null,
    meter_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    meter_thread: ?std.Thread = null,
    child: ?spawn_clean.Spawned = null,
    /// The plugin's own window in the host's, which the window's program
    /// hangs into (x11_embed.Container): there before set_parent returns.
    container: ?x11_embed.Container = null,
    /// False only in tests without an X server: no window of its own.
    own_window: bool = true,
    /// The window's program and UI, when not found by windowProgram and
    /// uiDist (a test's stand-in).
    program: ?[]const u8 = null,
    dist: ?[]const u8 = null,
    width: u32 = 1600,
    height: u32 = 1000,
    /// The X11 window the window's program hangs into, and whether the
    /// host shows it: a program started anew (a new port) goes there too.
    into: u64 = 0,
    visible: bool = false,
    /// Held while the server is begun or ended and while the meter thread
    /// hands it the host's values.
    app_lock: std.Thread.Mutex = .{},
    /// What the host set in the last period (`tellHostValues`).
    host_set: HostSet = NONE_SET,
    /// The presets of the window (#202): the user's and the factory bank;
    /// made when the window first serves, kept while it lives.
    presets: ?*preset_library.PresetLibrary = null,

    // What the server's frame reads besides the feed: nothing of these is
    // known to a plugin (the host owns the notes and MIDI controllers).
    active_notes: [16]u8 = [_]u8{0} ** 16,
    period_us: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cc_num: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cc_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cc_channel: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cc_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// MIDI learn of an instance without an engine (the engine has its own).
    idle_learn: midi_learn_mod.MidiLearn = .{},

    /// A window for `synth`: its token and port, the server not started yet.
    pub fn create(allocator: std.mem.Allocator, synth: *clap_plugin.SynthPlugin) !*PluginWindow {
        const self = try allocator.create(PluginWindow);
        errdefer allocator.destroy(self);
        self.* = .{ .synth = synth, .token = newToken(), .port = try freePort() };
        return self;
    }

    /// Server and meters up, for the state the instance is in now.
    pub fn start(self: *PluginWindow) !void {
        try serveOnFreePort(self);
        self.synth.window_io.open.store(true, .release);
        self.meter_running.store(true, .release);
        self.meter_thread = try std.Thread.spawn(.{}, meterLoop, .{self});
    }

    /// The instance is activated or deactivated: its parameters move (into
    /// the engine, or back into the instance). The server stops before and
    /// begins anew after; the window's bridge connects again by itself.
    pub fn pause(self: *PluginWindow) void {
        self.unserve();
    }

    pub fn unpause(self: *PluginWindow) void {
        if (self.server != null) return;
        // Its port may have been taken while it was down: another (#650).
        const moved = serveAgain(self) catch |err| {
            log.err("server after (de)activation: {}", .{err});
            return;
        };
        // The window's program connects to the port it was started with:
        // on another port it is started anew, in the same window.
        if (moved and self.child != null) self.reopenProgram() catch |err| log.err("window after a new port: {}", .{err});
    }

    pub fn destroy(self: *PluginWindow, allocator: std.mem.Allocator) void {
        self.closeWindow();
        self.synth.window_io.open.store(false, .release);
        self.meter_running.store(false, .release);
        if (self.meter_thread) |t| t.join();
        self.meter_thread = null;
        self.unserve();
        if (self.presets) |library| library.deinit();
        allocator.destroy(self);
    }

    fn serve(self: *PluginWindow) !void {
        self.app_lock.lock();
        defer self.app_lock.unlock();
        const synth = self.synth;
        const feed = &synth.window_io.feed;
        const engine = synth.engine;
        const state = if (engine) |e| &e.param_state else &synth.param_state;
        const learn = if (engine) |e| &e.midi_learn else &self.idle_learn;
        self.app = ws_server.WsApp.init(state, learn, feed.source(), &ignoreMidi, &feed.waveform, &feed.fft, &feed.seq, &self.active_notes, &self.period_us, &self.cc_num, &self.cc_val, &self.cc_channel, &self.cc_seq);
        self.app.token = &self.token;
        self.app.sample_rate = @intFromFloat(@max(0.0, synth.sample_rate));
        self.app.live = live_picture.LivePicture.init(live_picture.Ring.of(&feed.ring_l, &feed.ring_r, &feed.head), self.app.sample_rate);
        self.app.plugin = .{ .ctx = self, .midi = hookMidi, .gesture = hookGesture, .changed = hookChanged, .state_changed = hookStateChanged };
        self.app.host_load = &synth.host_load;
        if (self.presets == null) self.presets = clap_presets.openLibrary(synth);
        self.app.presets = self.presets;
        // The load: the block's frames and the longest block, as the
        // standalone gives them (the CPU figure read "unknown"). A
        // host's block is all the plugin sees of the period, so its own
        // time is both the load and the rendering.
        self.app.block_frames = &feed.frames;
        self.app.block_max_ns = &feed.max_ns;
        self.app.render_ns = &feed.cb_last_ns;
        if (engine) |e| {
            wire_engine(&self.app, e);
        } else {
            self.app.set_layer_states(.{ &synth.param_state, &synth.layer_params[0], &synth.layer_params[1], &synth.layer_params[2] });
        }
        // Started where it stays: the library's threads keep a pointer to
        // the server, and one started in a local and copied here pointed
        // at the stack (the host crashed in stop's join).
        self.server = try ws_server.WsServer.initAt(std.heap.page_allocator, &self.app, "127.0.0.1", self.port);
        errdefer {
            self.server.?.deinit();
            self.server = null;
        }
        try self.server.?.start();
    }

    fn unserve(self: *PluginWindow) void {
        self.app_lock.lock();
        defer self.app_lock.unlock();
        // deinit stops it first.
        if (self.server) |*s| s.deinit();
        self.server = null;
    }

    fn meterLoop(self: *PluginWindow) void {
        while (self.meter_running.load(.acquire)) {
            self.synth.window_io.feed.publish();
            self.showHostValues();
            self.showHostLoad();
            std.Thread.sleep(meter_feed.INTERVAL_MS * std.time.ns_per_ms);
        }
    }

    /// What the host automated, to every client of the window, as the
    /// echo of a client's change goes to the others (#537, #442 AC-3).
    fn showHostValues(self: *PluginWindow) void {
        self.app_lock.lock();
        defer self.app_lock.unlock();
        tellHostValues(if (self.server == null) null else &self.app, &self.synth.window_io.host_values, &self.host_set);
    }

    /// The sound the host loaded, to every client of the window. The
    /// window's own steps were steps of the sound before.
    fn showHostLoad(self: *PluginWindow) void {
        self.app_lock.lock();
        defer self.app_lock.unlock();
        const told = &self.synth.host_load;
        // Without a server (between two activations) it waits for the next.
        if (self.server == null or !told.fresh.swap(false, .acq_rel)) return;
        self.app.history.clear();
        var buf: [ws_server.WsApp.CURRENT_ROOM]u8 = undefined;
        self.app.tellLoaded(told.copy(&buf));
    }

    // ── The window ────────────────────────────────────────────────

    /// The window, hung into the host's `parent` (an X11 window id). The
    /// plugin's own window is made in it at once; the window's program,
    /// which takes seconds on a cold start, hangs into that one. A host
    /// that looks for the plugin's window when set_parent or show returns
    /// finds it (Bitwig threw the plugin's window away otherwise).
    pub fn openWindow(self: *PluginWindow, parent: u64) !void {
        var into: u64 = parent;
        if (self.own_window) {
            if (self.container) |*c| {
                c.reparent(parent);
            } else {
                self.container = x11_embed.Container.create(parent, self.width, self.height) orelse return error.NoX11Window;
            }
            into = self.container.?.window;
        }
        if (self.child != null) {
            // Its program hangs in the plugin's window, which moved with it.
            if (self.own_window) return;
            self.into = parent;
            return self.control("parent {d}\n", .{parent});
        }
        errdefer self.dropContainer();
        try self.spawnProgram(into);
    }

    /// The window's program, into the X11 window `into`, on the server's port.
    fn spawnProgram(self: *PluginWindow, into: u64) !void {
        var bin_buf: [std.fs.max_path_bytes]u8 = undefined;
        const bin = self.program orelse windowProgram(&bin_buf) orelse return error.NoWindowProgram;
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}", .{self.port});
        var parent_buf: [24]u8 = undefined;
        const parent_arg = try std.fmt.bufPrint(&parent_buf, "{d}", .{into});
        var size_buf: [24]u8 = undefined;
        const size_arg = try std.fmt.bufPrint(&size_buf, "{d}x{d}", .{ self.width, self.height });
        var dist_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dist = self.dist orelse uiDist(&dist_buf) orelse return error.NoUi;
        const argv = [_][]const u8{ bin, "--ui-only", "--ui-path", dist, "--ws-url", url, "--x11-parent", parent_arg, "--window-size", size_arg };

        var env = try std.process.getEnvMap(std.heap.page_allocator);
        defer env.deinit();
        // The token goes by the environment, which only its user can read,
        // not by the command line, which every user can.
        try env.put("WORLDSYNTH_WS_TOKEN", &self.token);
        // A window in the host's window is an X11 window, under Wayland too (XWayland).
        try env.put("GDK_BACKEND", "x11");

        // Started with nothing of the host's but stdin, stdout to /dev/null
        // and stderr: no descriptor from 3 up, whether it is kept from
        // programs or not (the WebSocket library's stop pipes were not, and
        // the host hung in deactivate, #650).
        self.child = try spawn_clean.spawn(std.heap.page_allocator, &argv, &env, null);
        self.into = into;
    }

    /// The window's program ended and started again, on the server's port
    /// now, in the window it was in; shown if the host shows it.
    fn reopenProgram(self: *PluginWindow) !void {
        self.endProgram();
        try self.spawnProgram(self.into);
        if (self.visible) self.control("show\n", .{}) catch {};
    }

    /// A control line to the window ("size W H", "show", "hide", "parent X").
    pub fn control(self: *PluginWindow, comptime fmt: []const u8, args: anytype) !void {
        const child = &(self.child orelse return);
        const stdin = child.stdin;
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, fmt, args);
        try stdin.writeAll(line);
    }

    pub fn setSize(self: *PluginWindow, width: u32, height: u32) void {
        self.width = width;
        self.height = height;
        if (self.container) |*c| c.resize(width, height);
        self.control("size {d} {d}\n", .{ width, height }) catch {};
    }

    pub fn show(self: *PluginWindow) void {
        self.visible = true;
        if (self.container) |*c| c.show();
        self.control("show\n", .{}) catch {};
    }

    pub fn hide(self: *PluginWindow) void {
        self.visible = false;
        if (self.container) |*c| c.hide();
        self.control("hide\n", .{}) catch {};
    }

    fn dropContainer(self: *PluginWindow) void {
        if (self.container) |*c| c.destroy();
        self.container = null;
    }

    /// The window ends with its stdin; one that does not within a second is
    /// ended. Then the plugin's own window goes.
    pub fn closeWindow(self: *PluginWindow) void {
        defer self.dropContainer();
        self.endProgram();
    }

    /// The window's program ends with its stdin; one that does not within a
    /// second is ended.
    fn endProgram(self: *PluginWindow) void {
        const child = self.child orelse return;
        self.child = null;
        child.stdin.close();
        var waited: u32 = 0;
        while (waited < 100) : (waited += 1) {
            if (spawn_clean.ended(child.pid)) return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        std.posix.kill(child.pid, std.posix.SIG.KILL) catch {};
        _ = std.posix.waitpid(child.pid, 0);
    }

    // ── Hooks of the server ───────────────────────────────────────

    fn hookMidi(ctx: *anyopaque, bytes: *const [3]u8) void {
        const self: *PluginWindow = @ptrCast(@alignCast(ctx));
        _ = self.synth.window_io.midi.put(bytes.*);
        // The engine may have told the host it sleeps (CLAP_PROCESS_SLEEP).
        if (self.synth.host.request_process) |f| f(self.synth.host);
    }

    fn hookGesture(ctx: *anyopaque, layer: u8, id: u16, begin: bool) void {
        const self: *PluginWindow = @ptrCast(@alignCast(ctx));
        _ = self.synth.window_io.gesture(layer, id, begin);
        if (self.synth.host.request_process) |f| f(self.synth.host);
    }

    fn hookChanged(ctx: *anyopaque) void {
        const self: *PluginWindow = @ptrCast(@alignCast(ctx));
        requestFlush(self.synth);
    }

    fn hookStateChanged(ctx: *anyopaque) void {
        const self: *PluginWindow = @ptrCast(@alignCast(ctx));
        clap_plugin.mark_state_dirty(self.synth);
    }
};

/// While the host does not process, it is asked for a flush: a change
/// from the window reaches it through params.flush (#524 AC-3).
pub fn requestFlush(synth: *clap_plugin.SynthPlugin) void {
    if (synth.is_processing) return;
    const params = synth.host_params orelse return;
    if (params.request_flush) |f| f(synth.host);
}

/// What the server of the plugin's window is given of a running engine:
/// what the standalone's server is given (main.zig), but what only the
/// standalone needs (STANDALONE_ONLY). The MSEG shapes, patterns and the
/// tuning were missing until #535: the window's editors answered "no MSEG
/// shapes here" in a host.
pub fn wire_engine(app: *ws_server.WsApp, e: *Engine) void {
    app.set_layer_states(e.layer_states());
    app.set_scene_managers(e.layer_scene_managers());
    app.set_recorder_phase(&e.rec_phase_shown);
    app.set_layer_recorder_phases(.{ e.rec_phase_of(1), e.rec_phase_of(2), e.rec_phase_of(3) });
    app.set_tempo_shown(&e.tempo_shown);
    app.set_osc_scope(e.osc_scope);
    app.set_mod_shapes(&e.mod_shapes, &e.mseg_shown);
    app.set_seq_patterns(&e.seq_patterns, &e.seq_shown);
    app.set_tuning(&e.tuning.store);
    // The pitch of the audio input (#535), pushed while something uses it.
    app.input_pitch = &e.input_pitch;
    // The grain cloud: the plugin's engine captures it as the standalone's does.
    app.grain_scope = &e.grain_scope;
    // The files of the sample engines (#530): loaded into the plugin's
    // engine, saved with its state (state_tail.zig).
    app.sample_loader = @import("ws_samples.zig").Loader.of(e);
    // What its audio thread reports, as the standalone's server has it.
    app.audio_errors = e.error_queue;
}

/// The setters of the standalone's server the plugin's window does without:
/// the host plays the notes (they are not stamped by the window's time).
const STANDALONE_ONLY = [_][]const u8{ "set_inject_midi_at_ns", "set_inject_midi_plan", "set_presets" };

/// The fields of the standalone's server the plugin's window does without:
/// the origins of the standalone's own sockets, the period of its card and
/// what sets it (the host's buffer is the host's), the input through the host's ports (audio_in), no device to fail
/// (device_xruns), the MIDI map in the state (midi_map_path), its own build
/// (binary_written), and the MIDI clock: the host's transport is it (clock).
const STANDALONE_ONLY_FIELDS = [_][]const u8{
    "allowed_origins", "audio_period_frames", "period_control", "midi_map_path", "audio_in", "binary_written", "device_xruns", "clock",
};

/// The fields `serve` sets, not `wire_engine`: this window's token, rate and
/// presets, and the block's frames and times and the pictures between the
/// metering frames out of the plugin's own feed.
const SERVE_FIELDS = [_][]const u8{
    "token", "sample_rate", "presets", "block_frames", "block_max_ns", "render_ns", "live",
};

fn ignoreMidi(_: *const [3]u8) void {}

fn newToken() ws_auth.Token {
    var bytes: [ws_auth.TOKEN_LEN / 2]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    var token: ws_auth.Token = undefined;
    _ = std.fmt.bufPrint(&token, "{x}", .{bytes}) catch unreachable;
    return token;
}

/// `self.serve()` on `self.port`. The port was free when it was chosen;
/// between then and now another program (or a connection's own end) may
/// have taken it. No window waits on it yet: a new one is chosen (3 tries).
fn serveOnFreePort(self: anytype) !void {
    var tries: usize = 0;
    while (true) {
        self.serve() catch |err| {
            tries += 1;
            if (err != error.ListenFailed or tries >= 3) return err;
            self.port = try freePort();
            continue;
        };
        return;
    }
}

/// `serveOnFreePort` again after a pause: whether the port is another now
/// (the old one taken meanwhile, #650).
fn serveAgain(self: anytype) !bool {
    const before = self.port;
    try serveOnFreePort(self);
    return self.port != before;
}

/// A port of 127.0.0.1 nobody listens on now.
fn freePort() !u16 {
    const fd = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(fd);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(fd, &addr.any, addr.getOsSockLen());
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(fd, &addr.any, &len);
    return addr.getPort();
}

const Dl_info = extern struct {
    dli_fname: ?[*:0]const u8,
    dli_fbase: ?*anyopaque,
    dli_sname: ?[*:0]const u8,
    dli_saddr: ?*anyopaque,
};
extern "c" fn dladdr(addr: *const anyopaque, info: *Dl_info) c_int;

/// The window's program: WORLDSYNTH_UI_BIN, else `worldsynth` beside the
/// plugin file or in ../bin of it (zig-out/lib and zig-out/bin).
fn windowProgram(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (std.posix.getenv("WORLDSYNTH_UI_BIN")) |p| return p;
    return besidePlugin(buf, &.{ "worldsynth", "../bin/worldsynth" });
}

/// The UI (its dist directory): WORLDSYNTH_UI_DIST, else `dist` beside the
/// plugin file, in ../bin, or the source tree's ui/dist (zig-out/lib).
fn uiDist(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (std.posix.getenv("WORLDSYNTH_UI_DIST")) |p| return p;
    return besidePlugin(buf, &.{ "dist/index.html", "../bin/dist/index.html", "../../ui/dist/index.html" });
}

/// The first of `rels` that exists, relative to the plugin file's directory;
/// for an index.html its directory.
fn besidePlugin(buf: *[std.fs.max_path_bytes]u8, rels: []const []const u8) ?[]const u8 {
    var info: Dl_info = undefined;
    if (dladdr(@ptrCast(&besidePlugin), &info) == 0) return null;
    const file = std.mem.span(info.dli_fname orelse return null);
    const dir = std.fs.path.dirname(file) orelse return null;
    for (rels) |rel| {
        const path = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, rel }) catch continue;
        // dladdr gives the path the file was loaded by, relative too.
        std.fs.cwd().access(path, .{}) catch continue;
        if (std.mem.endsWith(u8, path, "/index.html")) return path[0 .. path.len - "/index.html".len];
        return path;
    }
    return null;
}

// ── Tests ──────────────────────────────────────────────────────────

test "a token of an instance is 32 hex digits and another for each" {
    const a = newToken();
    const b = newToken();
    for (a) |c| try std.testing.expect(std.ascii.isHex(c));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "a free port is one of 127.0.0.1 that can be listened on" {
    const port = try freePort();
    try std.testing.expect(port > 0);
    const fd = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(fd);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
    try std.posix.bind(fd, &addr.any, addr.getOsSockLen());
}

test "the window's server, its port taken since it was chosen, listens on a new one; a host's port taken is no crash (#535)" {
    // Another socket listens on the chosen port (no SO_REUSEPORT).
    const held = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(held);
    var addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try std.posix.bind(held, &addr.any, addr.getOsSockLen());
    try std.posix.listen(held, 1);
    var len: std.posix.socklen_t = addr.getOsSockLen();
    try std.posix.getsockname(held, &addr.any, &len);

    const Window = struct {
        port: u16,
        app: ws_server.WsApp,
        server: ?ws_server.WsServer = null,
        serves: u32 = 0,
        fn serve(self: *@This()) !void {
            self.serves += 1;
            self.server = try ws_server.WsServer.initAt(std.testing.allocator, &self.app, "127.0.0.1", self.port);
            errdefer {
                self.server.?.deinit();
                self.server = null;
            }
            try self.server.?.start();
        }
    };
    var state: param.ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var window = Window{ .port = addr.getPort(), .app = ws_server.WsApp.init(&state, &learn, atoms.source(), &ignoreMidi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq) };
    try serveOnFreePort(&window);
    defer window.server.?.deinit();
    try std.testing.expectEqual(@as(u32, 2), window.serves);
    try std.testing.expect(window.port != addr.getPort());
    // It listens there: a client connects.
    const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, window.port));
    client.close();
}

test "a change from the window asks the host for a flush only while it does not process (#524 AC-3)" {
    const Host = struct {
        var flushes: u32 = 0;
        fn request_flush(_: *const clap_plugin.clap_host_t) callconv(.c) void {
            flushes += 1;
        }
    };
    const params = clap_host_params_t{ .rescan = null, .clear = null, .request_flush = Host.request_flush };
    const host = std.mem.zeroes(clap_plugin.clap_host_t);
    var synth: clap_plugin.SynthPlugin = undefined;
    synth.host = &host;
    synth.host_params = &params;
    synth.is_processing = true;
    requestFlush(&synth);
    try std.testing.expectEqual(@as(u32, 0), Host.flushes);
    synth.is_processing = false;
    requestFlush(&synth);
    try std.testing.expectEqual(@as(u32, 1), Host.flushes);
    // A host without the params extension is not asked.
    synth.host_params = null;
    requestFlush(&synth);
    try std.testing.expectEqual(@as(u32, 1), Host.flushes);
}

test "what the host automates is told as the parameter holds it: a value the window set since stays" {
    var state: param.ParamState = .{ .snapshots = undefined, .latest = undefined, .reading = undefined, .mutex = .{} };
    state.init();
    var learn = midi_learn_mod.MidiLearn{};
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = ws_server.WsApp.init(&state, &learn, atoms.source(), &ignoreMidi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    var values: window_io.Spsc(window_io.HostValue, 512) = .{};
    var set = NONE_SET;
    var taken: ws_server.ParamEchoes.Taken = .{};
    const cutoff = param.host_number_of(0, .filter_cutoff);

    // The host sets 500, then the window 900, all before the values are told.
    state.set_param(.filter_cutoff, 500.0);
    try std.testing.expect(values.put(.{ .number = cutoff, .value = 500.0 }));
    state.set_param(.filter_cutoff, 900.0);
    tellHostValues(&app, &values, &set);
    app.echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 1), taken.count);
    try std.testing.expectEqual(@as(f64, 900.0), taken.value[0]);

    // The host's 700 reaches the parameters only after it was told: it is told a period later, and then no more.
    tellHostValues(&app, &values, &set);
    try std.testing.expect(values.put(.{ .number = cutoff, .value = 700.0 }));
    tellHostValues(&app, &values, &set);
    app.echoes.take(&taken);
    state.set_param(.filter_cutoff, 700.0);
    tellHostValues(&app, &values, &set);
    app.echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 1), taken.count);
    try std.testing.expectEqual(@as(f64, 700.0), taken.value[0]);
    tellHostValues(&app, &values, &set);
    app.echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 0), taken.count);

    // No server: nothing is told, and nothing is kept for the next one.
    try std.testing.expect(values.put(.{ .number = cutoff, .value = 100.0 }));
    tellHostValues(null, &values, &set);
    tellHostValues(&app, &values, &set);
    app.echoes.take(&taken);
    try std.testing.expectEqual(@as(usize, 0), taken.count);
}

test "the plugin window's server answers mseg_get, seq_get and tuning_get from the engine, not with 'no MSEG shapes here' (#535, #540)" {
    const support = @import("../engine/tests/support.zig");
    const eng = try support.create_test_engine();
    defer support.destroy_test_engine(eng);
    var atoms = ctl_socket.makeDummyMetering();
    var wave = [_]f32{0.0} ** 512;
    var fft = [_]f32{0.0} ** 512;
    var seq = std.atomic.Value(u64).init(0);
    var notes = [_]u8{0} ** 16;
    var period = std.atomic.Value(u32).init(0);
    var cc_num = std.atomic.Value(u8).init(0);
    var cc_val = std.atomic.Value(u8).init(0);
    var cc_channel = std.atomic.Value(u8).init(0);
    var cc_seq = std.atomic.Value(u32).init(0);
    var app = ws_server.WsApp.init(&eng.param_state, &eng.midi_learn, atoms.source(), &ignoreMidi, &wave, &fft, &seq, &notes, &period, &cc_num, &cc_val, &cc_channel, &cc_seq);
    wire_engine(&app, eng);
    // A shape the engine plays (as the host's state would have set it).
    var shape = @import("../dsp/mseg.zig").DEFAULT;
    shape.points[1].y = 0.25;
    _ = eng.mod_shapes.set(1, 2, shape);
    var buf: [16 * 1024]u8 = undefined;
    var len = app.processCommand("{\"cmd\":\"mseg_get\",\"layer\":1,\"idx\":2}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "no MSEG shapes here") == null);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"mseg_state\",\"layer\":1,\"idx\":2,"));
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "0.250000") != null);
    len = app.processCommand("{\"cmd\":\"seq_get\",\"layer\":0,\"pattern\":3}", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"type\":\"seq_state\",\"layer\":0,\"pattern\":3,"));
    len = app.processCommand("{\"cmd\":\"tuning_load\",\"factory\":\"19-EDO\"}", &buf);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "\"ok\":true") != null);
    var def: @import("../engine/microtuning.zig").Definition = undefined;
    eng.tuning.store.get(&def);
    try std.testing.expectEqualStrings("19-EDO", def.name_str());
}

test "the plugin window's server is given every setter the standalone's is, but those only the standalone needs (#535)" {
    // What main.zig gives its server (ws_app.set_…) against wire_engine.
    const main_src = @embedFile("../main.zig");
    const here = @embedFile("plugin_window.zig");
    const body_start = std.mem.indexOf(u8, here, "pub fn wire_engine(") orelse return error.TestUnexpectedResult;
    const body = here[body_start..][0 .. std.mem.indexOf(u8, here[body_start..], "\n}\n") orelse return error.TestUnexpectedResult];
    var at: usize = 0;
    var checked: usize = 0;
    while (std.mem.indexOfPos(u8, main_src, at, "ws_app.set_")) |i| {
        const name_start = i + "ws_app.".len;
        const name_end = std.mem.indexOfScalarPos(u8, main_src, name_start, '(') orelse break;
        const name = main_src[name_start..name_end];
        at = name_end;
        var exempt = false;
        for (STANDALONE_ONLY) |only| exempt = exempt or std.mem.eql(u8, only, name);
        if (exempt) continue;
        var call_buf: [64]u8 = undefined;
        const call = try std.fmt.bufPrint(&call_buf, "app.{s}(", .{name});
        if (std.mem.indexOf(u8, body, call) == null) {
            std.debug.print("\n  the standalone's server gets {s}, the plugin's window does not (plugin_window.zig wire_engine)\n", .{name});
            return error.TestUnexpectedResult;
        }
        checked += 1;
    }
    try std.testing.expect(checked >= 9);
    // And the fields it is given (ws_app.field = …).
    at = 0;
    var fields: usize = 0;
    while (std.mem.indexOfPos(u8, main_src, at, "        ws_app.")) |i| {
        const name_start = i + "        ws_app.".len;
        at = name_start;
        var name_end = name_start;
        while (name_end < main_src.len and (std.ascii.isAlphanumeric(main_src[name_end]) or main_src[name_end] == '_')) name_end += 1;
        if (!std.mem.startsWith(u8, main_src[name_end..], " = ")) continue;
        const name = main_src[name_start..name_end];
        var exempt = false;
        for (STANDALONE_ONLY_FIELDS) |only| exempt = exempt or std.mem.eql(u8, only, name);
        if (exempt) continue;
        var in_serve = false;
        for (SERVE_FIELDS) |own| in_serve = in_serve or std.mem.eql(u8, own, name);
        var assign_buf: [64]u8 = undefined;
        const assign = try std.fmt.bufPrint(&assign_buf, "{s}app.{s} = ", .{ if (in_serve) "self." else "", name });
        if (std.mem.indexOf(u8, if (in_serve) here else body, assign) == null) {
            std.debug.print("\n  the standalone's server gets the field {s}, the plugin's window does not (plugin_window.zig {s})\n", .{ name, if (in_serve) "serve" else "wire_engine" });
            return error.TestUnexpectedResult;
        }
        fields += 1;
    }
    try std.testing.expect(fields >= 1);
}
