const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");
const plugin_window = @import("plugin_window.zig");

// ── CLAP GUI Extension (WP-086) ────────────────────────────────────
// GUI lifecycle callbacks for CLAP 1.2.7. Linux-First (X11).
// Manages GuiState (created/visible/size/scale/parent).
// WebKitGTK subprocess scaffolding — actual WebView creation is
// runtime-dependent and tested manually in DAW environment.

// ── Extension ID ───────────────────────────────────────────────────

pub const CLAP_EXT_GUI: [*:0]const u8 = "clap.gui";

// ── Window API Constants ───────────────────────────────────────────

const CLAP_WINDOW_API_X11: [*:0]const u8 = "x11";
const CLAP_WINDOW_API_WAYLAND: [*:0]const u8 = "wayland";

// ── Size Constraints ───────────────────────────────────────────────

const MIN_WIDTH: u32 = 400;
const MIN_HEIGHT: u32 = 300;
const MAX_WIDTH: u32 = 3840;
const MAX_HEIGHT: u32 = 2160;
const DEFAULT_WIDTH: u32 = 1600;
const DEFAULT_HEIGHT: u32 = 1000;

// ── CLAP C-Types ───────────────────────────────────────────────────

pub const clap_window_t = extern struct {
    api: [*:0]const u8,
    handle: u64,
};

pub const clap_gui_resize_hints_t = extern struct {
    can_resize_horizontally: bool,
    can_resize_vertically: bool,
    preserve_aspect_ratio: bool,
    aspect_ratio_width: u32,
    aspect_ratio_height: u32,
};

pub const clap_plugin_gui_t = extern struct {
    is_api_supported: *const fn (*const clap_plugin.clap_plugin_t, [*:0]const u8, bool) callconv(.c) bool,
    get_preferred_api: *const fn (*const clap_plugin.clap_plugin_t, *?[*:0]const u8, *bool) callconv(.c) bool,
    create: *const fn (*const clap_plugin.clap_plugin_t, [*:0]const u8, bool) callconv(.c) bool,
    destroy: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) void,
    set_scale: *const fn (*const clap_plugin.clap_plugin_t, f64) callconv(.c) bool,
    get_size: *const fn (*const clap_plugin.clap_plugin_t, *u32, *u32) callconv(.c) bool,
    can_resize: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) bool,
    get_resize_hints: *const fn (*const clap_plugin.clap_plugin_t, *clap_gui_resize_hints_t) callconv(.c) bool,
    adjust_size: *const fn (*const clap_plugin.clap_plugin_t, *u32, *u32) callconv(.c) bool,
    set_size: *const fn (*const clap_plugin.clap_plugin_t, u32, u32) callconv(.c) bool,
    set_parent: *const fn (*const clap_plugin.clap_plugin_t, *const clap_window_t) callconv(.c) bool,
    set_transient: *const fn (*const clap_plugin.clap_plugin_t, *const clap_window_t) callconv(.c) bool,
    suggest_title: *const fn (*const clap_plugin.clap_plugin_t, [*:0]const u8) callconv(.c) void,
    show: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) bool,
    hide: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) bool,
};

// ── GuiState ───────────────────────────────────────────────────────

pub const GuiState = struct {
    created: bool = false,
    visible: bool = false,
    width: u32 = DEFAULT_WIDTH,
    height: u32 = DEFAULT_HEIGHT,
    scale: f64 = 1.0,
    parent_window: u64 = 0,
    /// The window (#524): its server from create on, its program from set_parent on.
    window: ?*plugin_window.PluginWindow = null,
};

/// The instance's window, if its GUI is created.
pub fn window_of(synth: *clap_plugin.SynthPlugin) ?*plugin_window.PluginWindow {
    const gui_ptr = synth.gui orelse return null;
    const gui: *GuiState = @ptrCast(@alignCast(gui_ptr));
    return gui.window;
}

/// The GUI and its window gone (gui.destroy, or the plugin destroyed with it open).
pub fn destroy_gui(synth: *clap_plugin.SynthPlugin) void {
    const gui_ptr = synth.gui orelse return;
    const gui: *GuiState = @ptrCast(@alignCast(gui_ptr));
    if (gui.window) |w| w.destroy(std.heap.page_allocator);
    std.heap.page_allocator.destroy(gui);
    synth.gui = null;
}

fn get_gui_state(plugin: *const clap_plugin.clap_plugin_t) ?*GuiState {
    const synth = clap_plugin.get_synth(plugin) orelse return null;
    const gui_ptr = synth.gui orelse return null;
    return @ptrCast(@alignCast(gui_ptr));
}

// ── Extension Instance ─────────────────────────────────────────────

pub const ext_gui = clap_plugin_gui_t{
    .is_api_supported = gui_is_api_supported,
    .get_preferred_api = gui_get_preferred_api,
    .create = gui_create,
    .destroy = gui_destroy,
    .set_scale = gui_set_scale,
    .get_size = gui_get_size,
    .can_resize = gui_can_resize,
    .get_resize_hints = gui_get_resize_hints,
    .adjust_size = gui_adjust_size,
    .set_size = gui_set_size,
    .set_parent = gui_set_parent,
    .set_transient = gui_set_transient,
    .suggest_title = gui_suggest_title,
    .show = gui_show,
    .hide = gui_hide,
};

// ── Callbacks ──────────────────────────────────────────────────────

fn gui_is_api_supported(_: *const clap_plugin.clap_plugin_t, api: [*:0]const u8, is_floating: bool) callconv(.c) bool {
    _ = is_floating;
    const api_span = std.mem.span(api);
    return std.mem.eql(u8, api_span, std.mem.span(CLAP_WINDOW_API_X11));
}

fn gui_get_preferred_api(_: *const clap_plugin.clap_plugin_t, api: *?[*:0]const u8, is_floating: *bool) callconv(.c) bool {
    api.* = CLAP_WINDOW_API_X11;
    is_floating.* = false;
    return true;
}

fn gui_create(plugin: *const clap_plugin.clap_plugin_t, api: [*:0]const u8, is_floating: bool) callconv(.c) bool {
    _ = is_floating;
    const api_span = std.mem.span(api);
    if (!std.mem.eql(u8, api_span, std.mem.span(CLAP_WINDOW_API_X11))) return false;

    const synth = clap_plugin.get_synth(plugin) orelse return false;
    if (synth.gui != null) return false; // Already created

    const gui = std.heap.page_allocator.create(GuiState) catch return false;
    gui.* = .{ .created = true };
    // The window's server and meters; the window itself comes with the
    // host's window to hang into (set_parent).
    const window = plugin_window.PluginWindow.create(std.heap.page_allocator, synth) catch {
        std.heap.page_allocator.destroy(gui);
        return false;
    };
    window.start() catch {
        window.destroy(std.heap.page_allocator);
        std.heap.page_allocator.destroy(gui);
        return false;
    };
    gui.window = window;
    synth.gui = @ptrCast(gui);
    return true;
}

fn gui_destroy(plugin: *const clap_plugin.clap_plugin_t) callconv(.c) void {
    const synth = clap_plugin.get_synth(plugin) orelse return;
    destroy_gui(synth);
}

fn gui_set_scale(plugin: *const clap_plugin.clap_plugin_t, scale: f64) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    if (scale <= 0.0) return false;
    gui.scale = scale;
    return true;
}

fn gui_get_size(plugin: *const clap_plugin.clap_plugin_t, width: *u32, height: *u32) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    width.* = gui.width;
    height.* = gui.height;
    return true;
}

fn gui_can_resize(_: *const clap_plugin.clap_plugin_t) callconv(.c) bool {
    return true;
}

fn gui_get_resize_hints(_: *const clap_plugin.clap_plugin_t, hints: *clap_gui_resize_hints_t) callconv(.c) bool {
    hints.* = .{
        .can_resize_horizontally = true,
        .can_resize_vertically = true,
        .preserve_aspect_ratio = false,
        .aspect_ratio_width = 0,
        .aspect_ratio_height = 0,
    };
    return true;
}

fn gui_adjust_size(_: *const clap_plugin.clap_plugin_t, width: *u32, height: *u32) callconv(.c) bool {
    width.* = std.math.clamp(width.*, MIN_WIDTH, MAX_WIDTH);
    height.* = std.math.clamp(height.*, MIN_HEIGHT, MAX_HEIGHT);
    return true;
}

fn gui_set_size(plugin: *const clap_plugin.clap_plugin_t, width: u32, height: u32) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    gui.width = std.math.clamp(width, MIN_WIDTH, MAX_WIDTH);
    gui.height = std.math.clamp(height, MIN_HEIGHT, MAX_HEIGHT);
    if (gui.window) |w| w.setSize(gui.width, gui.height);
    return true;
}

fn gui_set_parent(plugin: *const clap_plugin.clap_plugin_t, window: *const clap_window_t) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    gui.parent_window = window.handle;
    if (gui.window) |w| {
        w.width = gui.width;
        w.height = gui.height;
        w.openWindow(window.handle) catch return false;
    }
    return true;
}

fn gui_set_transient(_: *const clap_plugin.clap_plugin_t, _: *const clap_window_t) callconv(.c) bool {
    return true;
}

fn gui_suggest_title(_: *const clap_plugin.clap_plugin_t, _: [*:0]const u8) callconv(.c) void {}

fn gui_show(plugin: *const clap_plugin.clap_plugin_t) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    gui.visible = true;
    if (gui.window) |w| w.show();
    return true;
}

fn gui_hide(plugin: *const clap_plugin.clap_plugin_t) callconv(.c) bool {
    const gui = get_gui_state(plugin) orelse return false;
    gui.visible = false;
    if (gui.window) |w| w.hide();
    return true;
}

// ── Tests ───────────────────────────────────────────────────────────

const test_host = clap_plugin.clap_host_t{
    .clap_version = clap_plugin.CLAP_VERSION,
    .host_data = null,
    .name = "TestHost",
    .vendor = "Test",
    .url = "",
    .version = "1.0",
    .get_extension = null,
    .request_restart = null,
    .request_process = null,
    .request_callback = null,
};

fn create_test_synth_with_gui() !*clap_plugin.SynthPlugin {
    const synth = try std.testing.allocator.create(clap_plugin.SynthPlugin);
    synth.* = .{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = synth,
            .init = null,
            .destroy = null,
            .activate = null,
            .deactivate = null,
            .start_processing = null,
            .stop_processing = null,
            .reset = null,
            .process = null,
            .get_extension = null,
            .on_main_thread = null,
        },
        .host = &test_host,
        .engine = null,
        .sample_rate = 44100.0,
        .is_processing = false,
    };
    return synth;
}

fn destroy_test_synth_with_gui(synth: *clap_plugin.SynthPlugin) void {
    if (synth.gui) |gui_ptr| {
        const gui: *GuiState = @ptrCast(@alignCast(gui_ptr));
        std.heap.page_allocator.destroy(gui);
        synth.gui = null;
    }
    std.testing.allocator.destroy(synth);
}

test "AC-3: is_api_supported X11=true, wayland=false" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.is_api_supported(&synth.plugin, CLAP_WINDOW_API_X11, false));
    try std.testing.expect(!ext_gui.is_api_supported(&synth.plugin, CLAP_WINDOW_API_WAYLAND, false));
    try std.testing.expect(!ext_gui.is_api_supported(&synth.plugin, "win32", false));
}

test "create and destroy lifecycle" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    // Create GUI
    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));
    try std.testing.expect(synth.gui != null);

    const gui = get_gui_state(&synth.plugin).?;
    try std.testing.expect(gui.created);
    try std.testing.expectEqual(@as(u32, DEFAULT_WIDTH), gui.width);
    try std.testing.expectEqual(@as(u32, DEFAULT_HEIGHT), gui.height);

    // Destroy GUI
    ext_gui.destroy(&synth.plugin);
    try std.testing.expect(synth.gui == null);
}

test "double create returns false" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));
    try std.testing.expect(!ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));

    ext_gui.destroy(&synth.plugin);
}

test "create with wrong API returns false" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(!ext_gui.create(&synth.plugin, CLAP_WINDOW_API_WAYLAND, false));
    try std.testing.expect(synth.gui == null);
}

test "get_size returns default dimensions" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));

    var w: u32 = 0;
    var h: u32 = 0;
    try std.testing.expect(ext_gui.get_size(&synth.plugin, &w, &h));
    try std.testing.expectEqual(@as(u32, DEFAULT_WIDTH), w);
    try std.testing.expectEqual(@as(u32, DEFAULT_HEIGHT), h);

    ext_gui.destroy(&synth.plugin);
}

test "set_size clamps to valid range" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));

    // Set valid size
    try std.testing.expect(ext_gui.set_size(&synth.plugin, 800, 600));
    const gui = get_gui_state(&synth.plugin).?;
    try std.testing.expectEqual(@as(u32, 800), gui.width);
    try std.testing.expectEqual(@as(u32, 600), gui.height);

    // Set too small — clamps
    try std.testing.expect(ext_gui.set_size(&synth.plugin, 100, 50));
    try std.testing.expectEqual(@as(u32, MIN_WIDTH), gui.width);
    try std.testing.expectEqual(@as(u32, MIN_HEIGHT), gui.height);

    // Set too large — clamps
    try std.testing.expect(ext_gui.set_size(&synth.plugin, 10000, 10000));
    try std.testing.expectEqual(@as(u32, MAX_WIDTH), gui.width);
    try std.testing.expectEqual(@as(u32, MAX_HEIGHT), gui.height);

    ext_gui.destroy(&synth.plugin);
}

test "adjust_size clamps to valid range" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    var w: u32 = 100;
    var h: u32 = 50;
    try std.testing.expect(ext_gui.adjust_size(&synth.plugin, &w, &h));
    try std.testing.expectEqual(@as(u32, MIN_WIDTH), w);
    try std.testing.expectEqual(@as(u32, MIN_HEIGHT), h);

    w = 5000;
    h = 5000;
    try std.testing.expect(ext_gui.adjust_size(&synth.plugin, &w, &h));
    try std.testing.expectEqual(@as(u32, MAX_WIDTH), w);
    try std.testing.expectEqual(@as(u32, MAX_HEIGHT), h);
}

test "show and hide toggle visibility" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));
    const gui = get_gui_state(&synth.plugin).?;

    try std.testing.expect(!gui.visible);
    try std.testing.expect(ext_gui.show(&synth.plugin));
    try std.testing.expect(gui.visible);
    try std.testing.expect(ext_gui.hide(&synth.plugin));
    try std.testing.expect(!gui.visible);

    ext_gui.destroy(&synth.plugin);
}

test "set_parent stores window handle" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));

    // A stand-in for the window's program: it is started with the
    // window's arguments and ends at once, and destroy ends it cleanly.
    const gui = get_gui_state(&synth.plugin).?;
    gui.window.?.program = "/usr/bin/true";
    gui.window.?.dist = "/";
    // No X server in the tests: the plugin's own window is the probe's to check.
    gui.window.?.own_window = false;
    var window = clap_window_t{ .api = CLAP_WINDOW_API_X11, .handle = 0x12345678 };
    try std.testing.expect(ext_gui.set_parent(&synth.plugin, &window));
    try std.testing.expectEqual(@as(u64, 0x12345678), gui.parent_window);
    try std.testing.expect(gui.window.?.child != null);

    ext_gui.destroy(&synth.plugin);
}

test "get_preferred_api returns X11" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    var api: ?[*:0]const u8 = null;
    var is_floating: bool = true;
    try std.testing.expect(ext_gui.get_preferred_api(&synth.plugin, &api, &is_floating));
    try std.testing.expectEqualStrings("x11", std.mem.span(api.?));
    try std.testing.expect(!is_floating);
}

test "resize hints: can resize, no aspect ratio" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    var hints: clap_gui_resize_hints_t = undefined;
    try std.testing.expect(ext_gui.get_resize_hints(&synth.plugin, &hints));
    try std.testing.expect(hints.can_resize_horizontally);
    try std.testing.expect(hints.can_resize_vertically);
    try std.testing.expect(!hints.preserve_aspect_ratio);
}

test "set_scale stores scale factor" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);

    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));

    try std.testing.expect(ext_gui.set_scale(&synth.plugin, 2.0));
    const gui = get_gui_state(&synth.plugin).?;
    try std.testing.expectEqual(@as(f64, 2.0), gui.scale);

    // Invalid scale
    try std.testing.expect(!ext_gui.set_scale(&synth.plugin, 0.0));
    try std.testing.expect(!ext_gui.set_scale(&synth.plugin, -1.0));

    ext_gui.destroy(&synth.plugin);
}

test "a window whose port was taken while the instance was (de)activated serves on another, and its program is started anew on it and shown (#650)" {
    const synth = try create_test_synth_with_gui();
    defer destroy_test_synth_with_gui(synth);
    try std.testing.expect(ext_gui.create(&synth.plugin, CLAP_WINDOW_API_X11, false));
    defer ext_gui.destroy(&synth.plugin);
    const w = get_gui_state(&synth.plugin).?.window.?;

    // A stand-in for the window's program: it writes its arguments beside
    // itself and runs until its stdin ends, as the window's program does.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "win.sh", .data = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$0.args\"\ncat > /dev/null\n" });
    {
        const f = try tmp.dir.openFile("win.sh", .{});
        defer f.close();
        try f.chmod(0o755);
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const program = try tmp.dir.realpath("win.sh", &path_buf);
    w.program = program;
    w.dist = "/";
    w.own_window = false;
    var window = clap_window_t{ .api = CLAP_WINDOW_API_X11, .handle = 0x12345678 };
    try std.testing.expect(ext_gui.set_parent(&synth.plugin, &window));
    try std.testing.expect(ext_gui.show(&synth.plugin));
    const first = w.child.?.pid;
    const old_port = w.port;

    // (De)activation: the server stops, and another socket is on its port.
    // It is there before the server leaves (which lets others of the same user
    // listen beside it, SO_REUSEPORT): a port that is free the kernel may give
    // to any program that asks for one, and the bind here failed (AddressInUse).
    const held = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer std.posix.close(held);
    try std.posix.setsockopt(held, std.posix.SOL.SOCKET, std.posix.SO.REUSEPORT, &std.mem.toBytes(@as(c_int, 1)));
    const addr = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, old_port);
    try std.posix.bind(held, &addr.any, addr.getOsSockLen());
    try std.posix.listen(held, 1);
    w.pause();
    tmp.dir.deleteFile("win.sh.args") catch {};
    w.unpause();

    // Another port, and a server on it: a client connects.
    try std.testing.expect(w.server != null);
    try std.testing.expect(w.port != old_port);
    const client = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, w.port));
    client.close();
    // The program anew, into the same window, with the new port.
    try std.testing.expect(w.child != null);
    try std.testing.expect(w.child.?.pid != first);
    try std.testing.expectEqual(@as(u64, 0x12345678), w.into);
    // Waited for by its port: a first program that is slow to start writes its
    // own arguments, with the old one, after they were deleted above.
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}\n", .{w.port});
    var args_buf: [1024]u8 = undefined;
    var args: []const u8 = "";
    for (0..200) |_| {
        args = tmp.dir.readFile("win.sh.args", &args_buf) catch "";
        if (std.mem.indexOf(u8, args, url) != null and std.mem.indexOf(u8, args, "--window-size") != null) break;
        std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(std.mem.indexOf(u8, args, url) != null);
    try std.testing.expect(std.mem.indexOf(u8, args, "305419896\n") != null);
    try std.testing.expect(w.visible);
}
