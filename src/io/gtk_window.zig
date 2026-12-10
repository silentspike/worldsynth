const std = @import("std");
const page_uri = @import("page_uri.zig");
const build_options = @import("build_options");
const scenes_mod = @import("../engine/scenes.zig");
const param_mod = @import("../engine/param.zig");
const x11_embed = @import("x11_embed.zig");

// ── GTK3 + WebKitGTK Standalone Window (WP-030 Standalone) ──────────
// Native GTK3 window with WebKitGTK WebView for displaying the Svelte UI.
// Communication: WebSocket only (localhost:9090, zero additional IPC code).
//
// Thread model:
//   Main thread: gtk_main() — blocks until window close or SIGINT
//   Audio thread: backend.start() — spawned separately by main.zig
//
// Safety:
//   - gtk_init_check() instead of gtk_init() — no exit() on missing DISPLAY
//   - g_timeout_add() for shutdown poll — gtk_main_quit() NOT signal-safe
//   - file:// protocol: allow_file_access_from_file_urls enabled

// ── Opaque Types ─────────────────────────────────────────────────────

const GtkWidget = opaque {};
const WebKitSettings = opaque {};
const GtkWindow_T = opaque {};
const GdkGeometry = extern struct {
    min_width: c_int = 0,
    min_height: c_int = 0,
    max_width: c_int = 0,
    max_height: c_int = 0,
    base_width: c_int = 0,
    base_height: c_int = 0,
    width_inc: c_int = 0,
    height_inc: c_int = 0,
    min_aspect: f64 = 0.0,
    max_aspect: f64 = 0.0,
    win_gravity: c_int = 0,
};

// ── GTK3 Extern Declarations ─────────────────────────────────────────
// Transitively linked via webkit2gtk-4.1 (no extra linker flags needed).

extern "gtk-3" fn gtk_init_check(argc: ?*c_int, argv: ?*?[*]?[*:0]u8) c_int;
extern "gtk-3" fn gtk_window_new(window_type: c_int) ?*GtkWidget;
extern "gtk-3" fn gtk_window_set_title(w: *GtkWidget, t: [*:0]const u8) void;
extern "gtk-3" fn gtk_window_set_default_size(w: *GtkWidget, width: c_int, height: c_int) void;
extern "gtk-3" fn gtk_window_set_resizable(w: *GtkWidget, resizable: c_int) void;
extern "gtk-3" fn gtk_window_set_geometry_hints(
    w: *GtkWidget,
    geometry_widget: ?*GtkWidget,
    geometry: *const GdkGeometry,
    geom_mask: c_uint,
) void;
extern "gtk-3" fn gtk_container_add(container: *GtkWidget, child: *GtkWidget) void;
extern "gtk-3" fn gtk_widget_show_all(w: *GtkWidget) void;
extern "gtk-3" fn gtk_main() void;
extern "gtk-3" fn gtk_main_quit() void;

// ── WebKitGTK Extern Declarations ────────────────────────────────────

extern "webkit2gtk-4.1" fn webkit_web_view_new() ?*GtkWidget;
extern "webkit2gtk-4.1" fn webkit_web_view_load_uri(v: *GtkWidget, uri: [*:0]const u8) void;
extern "webkit2gtk-4.1" fn webkit_web_view_get_settings(v: *GtkWidget) ?*WebKitSettings;
extern "webkit2gtk-4.1" fn webkit_settings_set_enable_developer_extras(s: *WebKitSettings, v: c_int) void;
extern "webkit2gtk-4.1" fn webkit_settings_set_allow_file_access_from_file_urls(s: *WebKitSettings, v: c_int) void;
extern "webkit2gtk-4.1" fn webkit_settings_set_hardware_acceleration_policy(s: *WebKitSettings, policy: c_int) void;
extern "webkit2gtk-4.1" fn webkit_settings_set_enable_webgl(s: *WebKitSettings, v: c_int) void;
extern "webkit2gtk-4.1" fn webkit_settings_set_enable_smooth_scrolling(s: *WebKitSettings, v: c_int) void;
extern "webkit2gtk-4.1" fn webkit_web_view_reload(v: *GtkWidget) void;

// WP-193: UserContentManager fuer JS→Host script-message-handlers (sceneCommand)
pub const WebKitUserContentManager = opaque {};
pub const WebKitJavascriptResult = opaque {};
pub const JSCValue = opaque {};
extern "webkit2gtk-4.1" fn webkit_web_view_get_user_content_manager(v: *GtkWidget) ?*WebKitUserContentManager;
extern "webkit2gtk-4.1" fn webkit_user_content_manager_register_script_message_handler(
    manager: *WebKitUserContentManager,
    name: [*:0]const u8,
) c_int;
extern "webkit2gtk-4.1" fn webkit_javascript_result_get_js_value(result: *WebKitJavascriptResult) ?*JSCValue;
extern "javascriptcoregtk-4.1" fn jsc_value_to_string(value: *JSCValue) ?[*:0]u8;
extern "glib-2.0" fn g_free(ptr: ?*anyopaque) void;

extern "webkit2gtk-4.1" fn webkit_web_view_evaluate_javascript(
    v: *GtkWidget,
    script: [*]const u8,
    length: isize,
    world_name: ?[*:0]const u8,
    source_uri: ?[*:0]const u8,
    cancellable: ?*anyopaque,
    callback: ?*anyopaque,
    user_data: ?*anyopaque,
) void;

// WebKit snapshot API — renders exactly what the WebView displays
extern "webkit2gtk-4.1" fn webkit_web_view_get_snapshot(
    v: *GtkWidget,
    region: c_int, // WEBKIT_SNAPSHOT_REGION_VISIBLE = 0, FULL_DOCUMENT = 1
    options: c_int, // WEBKIT_SNAPSHOT_OPTIONS_NONE = 0
    cancellable: ?*anyopaque,
    callback: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void,
    user_data: ?*anyopaque,
) void;
extern "webkit2gtk-4.1" fn webkit_web_view_get_snapshot_finish(
    v: *GtkWidget,
    result: *anyopaque,
    err: ?*?*anyopaque,
) ?*anyopaque; // returns cairo_surface_t*

// Cairo — for saving snapshot as PNG
extern "cairo" fn cairo_surface_write_to_png(surface: *anyopaque, filename: [*:0]const u8) c_int;
extern "cairo" fn cairo_surface_destroy(surface: *anyopaque) void;
extern "cairo" fn cairo_image_surface_get_width(surface: *anyopaque) c_int;
extern "cairo" fn cairo_image_surface_get_height(surface: *anyopaque) c_int;

// WebKitLoadEvent: WEBKIT_LOAD_FINISHED = 3
const WEBKIT_LOAD_FINISHED: c_uint = 3;

// ── GLib / GObject ───────────────────────────────────────────────────

const GSourceFunc = *const fn (?*anyopaque) callconv(.c) c_int;
const GCallback = *const fn () callconv(.c) void;

extern "gobject-2.0" fn g_signal_connect_data(
    instance: *anyopaque,
    detailed_signal: [*:0]const u8,
    c_handler: GCallback,
    data: ?*anyopaque,
    destroy_data: ?*anyopaque,
    connect_flags: c_uint,
) c_ulong;

extern "glib-2.0" fn g_timeout_add(interval: c_uint, func: GSourceFunc, data: ?*anyopaque) c_uint;

// GDK_HINT_MIN_SIZE = 1 << 1 = 2
const GDK_HINT_MIN_SIZE: c_uint = 2;

// ── GtkWindow Struct ─────────────────────────────────────────────────

// ── WS URL injection context (passed via "load-changed" signal) ──────

const WsUrlContext = struct {
    webview: *GtkWidget,
    js_buf: [256]u8,
    js_len: usize,
};

// Static storage for WS URL injection (lives for entire program lifetime)
var ws_url_ctx: WsUrlContext = undefined;

// ── File Watch for auto-reload ──────────────────────────────────────
// Polls mtime of dist/index.html every 2s. On change → webkit_web_view_reload().

const FileWatchCtx = struct {
    webview: *GtkWidget,
    path_buf: [4096]u8,
    path_len: usize,
    last_mtime: i128,
};

var file_watch_ctx: FileWatchCtx = undefined;

// ── Screenshot support ──────────────────────────────────────────────
// ── Plugin window: control lines on stdin (#524) ─────────────────
const GIOChannel = opaque {};
const G_IO_IN: c_uint = 1;
const G_IO_ERR: c_uint = 8;
const G_IO_HUP: c_uint = 16;
extern "glib-2.0" fn g_io_channel_unix_new(fd: c_int) ?*GIOChannel;
extern "glib-2.0" fn g_io_add_watch(channel: *GIOChannel, condition: c_uint, func: *const fn (?*GIOChannel, c_uint, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) c_uint;

const ControlCtx = struct {
    window: ?*GtkWidget = null,
    running: ?*std.atomic.Value(bool) = null,
    line: [256]u8 = undefined,
    len: usize = 0,
};
var control_ctx: ControlCtx = .{};

fn onControl(_: ?*GIOChannel, condition: c_uint, data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *ControlCtx = @ptrCast(@alignCast(data.?));
    var buf: [256]u8 = undefined;
    const n = if (condition & G_IO_IN != 0) std.posix.read(0, &buf) catch 0 else 0;
    if (n == 0) {
        // The plugin closed stdin: it is gone, and so is its window.
        if (ctx.running) |r| r.store(false, .release);
        return 0;
    }
    for (buf[0..n]) |c| {
        if (c == '\n') {
            if (x11_embed.parseControl(ctx.line[0..ctx.len])) |control| x11_embed.apply(ctx.window.?, control);
            ctx.len = 0;
        } else if (ctx.len < ctx.line.len) {
            ctx.line[ctx.len] = c;
            ctx.len += 1;
        }
    }
    return 1;
}

fn onPress(_: ?*anyopaque, _: ?*anyopaque, window: ?*anyopaque) callconv(.c) c_int {
    if (window) |w| x11_embed.takeFocus(w);
    return 0; // the click goes on to the page
}

// Triggered via WS command "screenshot" → g_idle_add → GTK thread → snapshot → PNG

var global_webview: ?*GtkWidget = null;
// WP-193: Scene-Context fuer script-message-Handler (sceneCommand).
// Wird von main.zig/clap_gui.zig nach Engine-Init via setSceneContext() gesetzt.
var global_scene_manager: ?*scenes_mod.SceneManager = null;
var global_param_state: ?*param_mod.ParamState = null;
pub var screenshot_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// Longest path a screenshot can be written to (the NUL needs the last byte).
pub const screenshot_path_max = std.fs.max_path_bytes - 1;
var screenshot_path: [std.fs.max_path_bytes]u8 = undefined;
var screenshot_path_len: usize = 0;

fn snapshotCallback(_source: ?*anyopaque, result: ?*anyopaque, _user_data: ?*anyopaque) callconv(.c) void {
    _ = _source;
    _ = _user_data;
    if (global_webview == null or result == null) {
        screenshot_pending.store(false, .release);
        return;
    }
    var err: ?*anyopaque = null;
    const surface = webkit_web_view_get_snapshot_finish(global_webview.?, result.?, &err);
    if (surface) |s| {
        const path = screenshot_path[0..screenshot_path_len :0];
        const status = cairo_surface_write_to_png(s, path);
        if (status == 0) { // CAIRO_STATUS_SUCCESS
            const w = cairo_image_surface_get_width(s);
            const h = cairo_image_surface_get_height(s);
            std.debug.print("GTK: Screenshot saved: {s} ({d}x{d})\n", .{ path, w, h });
        } else {
            std.debug.print("GTK: Screenshot save failed (cairo status {d})\n", .{status});
        }
        cairo_surface_destroy(s);
    } else {
        std.debug.print("GTK: Screenshot capture failed\n", .{});
    }
    screenshot_pending.store(false, .release);
}

fn takeScreenshotIdle(_: ?*anyopaque) callconv(.c) c_int {
    if (global_webview) |wv| {
        webkit_web_view_get_snapshot(wv, 0, 0, null, &snapshotCallback, null); // VISIBLE region, no options
    }
    return 0; // remove idle source (one-shot)
}

/// WP-193: WebView-Getter fuer main.zig (WebkitBridge-Init benoetigt *anyopaque des WebView).
pub fn getWebView() ?*anyopaque {
    if (global_webview) |wv| return @ptrCast(wv);
    return null;
}

/// WP-193: Scene-Kontext setzen (nach Engine-Init in main.zig oder clap_gui.zig).
pub fn setSceneContext(sm: *scenes_mod.SceneManager, state: *param_mod.ParamState) void {
    global_scene_manager = sm;
    global_param_state = state;
}

/// The scenes and the parameters of every layer, A first (WP-499).
var global_layer_scenes: ?[param_mod.LAYER_COUNT]*scenes_mod.SceneManager = null;
var global_layer_states: ?[param_mod.LAYER_COUNT]*param_mod.ParamState = null;

pub fn setLayerSceneContext(
    managers: [param_mod.LAYER_COUNT]*scenes_mod.SceneManager,
    states: [param_mod.LAYER_COUNT]*param_mod.ParamState,
) void {
    setSceneContext(managers[0], states[0]);
    global_layer_scenes = managers;
    global_layer_states = states;
}

// WP-193: JSON-Payload fuer scene-command WebKit-IPC.
// Schema identisch mit WsCommand — ein Dispatcher, zwei Eingangskanaele.
const SceneCommandJson = struct {
    cmd: []const u8,
    idx: u32 = 0,
    /// The layer whose scenes are meant (WP-499; A when not given).
    layer: u32 = 0,
};

/// WP-193: Signal-Handler fuer script-message-received::sceneCommand.
/// Laeuft auf GTK-Main-Thread. Decodiert JS-Payload ueber JSC → JSON-String →
/// parseFromSlice → scene_manager.save_scene / recall_scene.
fn sceneCommandCallback(
    _ucm: ?*anyopaque,
    result: ?*anyopaque,
    _user_data: ?*anyopaque,
) callconv(.c) void {
    _ = _ucm;
    _ = _user_data;
    const js_result: *WebKitJavascriptResult = @ptrCast(@alignCast(result orelse return));
    const js_value = webkit_javascript_result_get_js_value(js_result) orelse {
        std.debug.print("GTK: sceneCommand: jsc_value null\n", .{});
        return;
    };
    const c_str = jsc_value_to_string(js_value) orelse {
        std.debug.print("GTK: sceneCommand: value_to_string null\n", .{});
        return;
    };
    defer g_free(@ptrCast(c_str));

    const json_str = std.mem.span(c_str);

    // JSON parsen (FixedBufferAllocator, zero-heap)
    var fba_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(
        SceneCommandJson,
        fba.allocator(),
        json_str,
        .{ .ignore_unknown_fields = true },
    ) catch |err| {
        std.debug.print("GTK: sceneCommand JSON parse failed: {s} for '{s}'\n", .{ @errorName(err), json_str });
        return;
    };
    defer parsed.deinit();

    const cmd = parsed.value;
    if (cmd.idx >= 4) {
        std.debug.print("GTK: sceneCommand idx out of range: {d}\n", .{cmd.idx});
        return;
    }
    const slot: u2 = @intCast(cmd.idx);

    if (cmd.layer >= param_mod.LAYER_COUNT) {
        std.debug.print("GTK: sceneCommand layer out of range: {d}\n", .{cmd.layer});
        return;
    }
    const sm = if (cmd.layer == 0) global_scene_manager else if (global_layer_scenes) |managers| managers[cmd.layer] else null;
    const state = if (cmd.layer == 0) global_param_state else if (global_layer_states) |states| states[cmd.layer] else null;
    if (sm == null or state == null) {
        std.debug.print("GTK: sceneCommand: scenes of layer {d} not initialized\n", .{cmd.layer});
        return;
    }

    if (std.mem.eql(u8, cmd.cmd, "scene_save")) {
        sm.?.save_scene(slot, state.?);
        // WP-193 Finding-4 (Task 19): Worker-Tick emittiert nur bei Dominanz-Wechsel.
        // Save/Recall aendert saved[]/all_saved — UI wird sonst nie gepusht.
        sm.?.emit_state_event();
        std.debug.print("GTK: scene_save layer={d} idx={d}\n", .{ cmd.layer, slot });
    } else if (std.mem.eql(u8, cmd.cmd, "scene_recall")) {
        sm.?.recall_scene(slot, state.?);
        sm.?.emit_state_event();
        std.debug.print("GTK: scene_recall layer={d} idx={d}\n", .{ cmd.layer, slot });
    } else {
        std.debug.print("GTK: sceneCommand unknown cmd: {s}\n", .{cmd.cmd});
    }
}

/// Request a screenshot from outside the GTK thread. Path must be null-terminated.
/// False when one is already being taken or the path is longer than
/// `screenshot_path_max` (it used to be cut short and written elsewhere).
pub fn requestScreenshot(path: []const u8) bool {
    if (screenshot_pending.load(.acquire)) return false; // already in progress
    if (path.len > screenshot_path_max) return false;
    const len = path.len;
    @memcpy(screenshot_path[0..len], path[0..len]);
    screenshot_path[len] = 0;
    screenshot_path_len = len;
    screenshot_pending.store(true, .release);
    // Schedule on GTK main thread
    _ = g_idle_add(&takeScreenshotIdle, null);
    return true;
}

extern "glib-2.0" fn g_idle_add(func: *const fn (?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) c_uint;

fn fileWatchChecker(data: ?*anyopaque) callconv(.c) c_int {
    if (data) |d| {
        const ctx: *FileWatchCtx = @ptrCast(@alignCast(d));
        const path = ctx.path_buf[0..ctx.path_len];
        const stat = std.fs.cwd().statFile(path) catch return 1;
        const mtime = stat.mtime;
        if (mtime != ctx.last_mtime and ctx.last_mtime != 0) {
            ctx.last_mtime = mtime;
            webkit_web_view_reload(ctx.webview);
            std.debug.print("GTK: dist/ changed, reloading WebView\n", .{});
        } else {
            ctx.last_mtime = mtime;
        }
    }
    return 1; // continue polling
}

/// The port of this window's control server (native screenshots), or 0
/// when it has none (a plugin's window). main.zig sets it before the window
/// is made; the page learns it as ?ctl= and its test harness asks that port
/// for pictures. It asked 9099 always: a window on another port (#623, one
/// per instance) answered "Local UI control websocket error".
pub var ui_ctl_port: u16 = 0;

pub const GtkStandaloneWindow = struct {
    window: *GtkWidget,
    webview: *GtkWidget,
    running: *std.atomic.Value(bool),

    pub const InitError = error{
        GtkInitFailed,
        WindowCreateFailed,
        WebViewCreateFailed,
    };

    /// Initialize GTK3 + WebKitGTK window.
    /// `uri` must be a null-terminated file:// or http:// URI.
    /// `running_flag` is the shared atomic bool from main.zig.
    /// `ws_url` optionally sets window.__SYNTH_WS_URL in the WebView (for remote engine).
    /// `token` is the engine's WebSocket token (#536), handed to the page as
    /// ?token= for the bridge to bring along; without it the engine refuses the UI.
    pub fn init(uri: [*:0]const u8, running_flag: *std.atomic.Value(bool), ws_url: ?[]const u8, token: ?[]const u8) InitError!GtkStandaloneWindow {
        return initShown(uri, running_flag, ws_url, token, true);
    }

    /// `init`, the window shown or not yet: a plugin's window is shown once
    /// it hangs in the host's (`embed`). Shown before as a window of its own,
    /// the window manager took it and sized it (1213 x 768 for 1600 x 1000).
    pub fn initShown(uri: [*:0]const u8, running_flag: *std.atomic.Value(bool), ws_url: ?[]const u8, token: ?[]const u8, shown: bool) InitError!GtkStandaloneWindow {
        // gtk_init_check: returns 0 on failure (no DISPLAY), never calls exit()
        if (gtk_init_check(null, null) == 0) {
            std.debug.print("GTK: gtk_init_check failed (no display?)\n", .{});
            return error.GtkInitFailed;
        }

        // GTK_WINDOW_TOPLEVEL = 0
        const window = gtk_window_new(0) orelse return error.WindowCreateFailed;
        gtk_window_set_title(window, "WorldSynth");
        gtk_window_set_default_size(window, 1600, 1000);

        // Set minimum size to prevent UI breakage (layout assumes 1600x1000)
        const hints = GdkGeometry{ .min_width = 800, .min_height = 500 };
        gtk_window_set_geometry_hints(window, null, &hints, GDK_HINT_MIN_SIZE);

        const webview = webkit_web_view_new() orelse return error.WebViewCreateFailed;

        // WebView settings for embedded synth UI
        if (webkit_web_view_get_settings(webview)) |settings| {
            // Developer tools (F12 inspect)
            webkit_settings_set_enable_developer_extras(settings, 1);
            // Allow file:// URIs to load local assets (CSS, JS)
            webkit_settings_set_allow_file_access_from_file_urls(settings, 1);
            // Hardware acceleration for WebGL oscilloscope/spectrum
            webkit_settings_set_hardware_acceleration_policy(settings, 0); // ALWAYS = 0
            webkit_settings_set_enable_webgl(settings, 1);
            // Disable smooth scrolling (synth UI doesn't scroll)
            webkit_settings_set_enable_smooth_scrolling(settings, 0);
        }

        gtk_container_add(window, webview);

        // Store global reference for screenshot API
        global_webview = webview;

        // WP-193: Transport-Contract via Query-Param (race-free, in URL vor Bridge-Init).
        // Default: transport=ws. Override: Env-Var WORLDSYNTH_TRANSPORT=webkit (API-Verifikation).
        // Standalone-GTK-Default bleibt WS (AGENTS-Regel).
        var transport_buf: [16]u8 = undefined;
        const transport: []const u8 = blk: {
            const env = std.process.getEnvVarOwned(std.heap.page_allocator, "WORLDSYNTH_TRANSPORT") catch {
                break :blk "ws";
            };
            defer std.heap.page_allocator.free(env);
            const trimmed = std.mem.trim(u8, env, " \t\r\n");
            if (std.mem.eql(u8, trimmed, "webkit")) {
                @memcpy(transport_buf[0.."webkit".len], "webkit");
                break :blk transport_buf[0.."webkit".len];
            }
            @memcpy(transport_buf[0.."ws".len], "ws");
            break :blk transport_buf[0.."ws".len];
        };

        // URL-Builder: Query-Merge ?transport=<ws|webkit>[&ws=<url>][&token=<token>][&ctl=<port>]
        var load_uri: [*:0]const u8 = uri;
        var uri_with_params: [4096]u8 = undefined;
        const base = std.mem.span(uri);
        const build_result = page_uri.pageUri(&uri_with_params, base, transport, ws_url, token, ui_ctl_port);
        if (build_result) |written| {
            if (written.len < uri_with_params.len) {
                uri_with_params[written.len] = 0;
                load_uri = @ptrCast(uri_with_params[0..written.len :0]);
            }
        } else |_| {}
        std.debug.print("GTK: Loading URI with transport={s}\n", .{transport});
        webkit_web_view_load_uri(webview, load_uri);

        // WP-193: UserContentManager-Registrierung fuer JS→Host script-messages.
        // Handler "sceneCommand" wird in Schritt 4 (webkit_bridge.handleSceneCommand)
        // verdrahtet. Registrierung macht den Kanal grundsaetzlich verfuegbar —
        // JS-Seite kann window.webkit.messageHandlers.sceneCommand.postMessage(...) nutzen.
        if (webkit_web_view_get_user_content_manager(webview)) |ucm| {
            const registered = webkit_user_content_manager_register_script_message_handler(ucm, "sceneCommand");
            if (registered == 0) {
                std.debug.print("GTK: WARN: sceneCommand handler registration failed\n", .{});
            } else {
                std.debug.print("GTK: sceneCommand handler registered\n", .{});
                // Signal-Connection: script-message-received::sceneCommand → sceneCommandCallback
                _ = g_signal_connect_data(
                    ucm,
                    "script-message-received::sceneCommand",
                    @ptrCast(&sceneCommandCallback),
                    null,
                    null,
                    0,
                );
            }
        }

        // "destroy" signal → set running=false (window close button / Alt+F4)
        _ = g_signal_connect_data(
            window,
            "destroy",
            @ptrCast(&onWindowDestroy),
            running_flag,
            null,
            0,
        );

        // GLib timeout: poll running flag every 100ms, quit GTK main loop
        // when engine signals shutdown (SIGINT/SIGTERM). This is the ONLY
        // safe way — gtk_main_quit() is NOT async-signal-safe.
        _ = g_timeout_add(100, &shutdownChecker, running_flag);

        // Inject window.__SYNTH_WS_URL if remote engine URL was specified
        if (ws_url) |url| {
            if (std.fmt.bufPrint(&ws_url_ctx.js_buf, "window.__SYNTH_WS_URL='{s}';", .{url})) |js| {
                ws_url_ctx.webview = webview;
                ws_url_ctx.js_len = js.len;

                // Connect to "load-changed" signal to inject JS after page finishes loading
                _ = g_signal_connect_data(
                    webview,
                    "load-changed",
                    @ptrCast(&onLoadChanged),
                    &ws_url_ctx,
                    null,
                    0,
                );
                std.debug.print("GTK: Will inject WS URL: {s}\n", .{url});
            } else |_| {
                std.debug.print("GTK: WS URL too long, skipping injection\n", .{});
            }
        }

        // File watch: poll dist/index.html mtime every 2s for auto-reload
        const uri_slice = std.mem.span(uri);
        if (std.mem.startsWith(u8, uri_slice, "file://")) {
            const file_path = uri_slice["file://".len..];
            if (file_path.len < file_watch_ctx.path_buf.len) {
                @memcpy(file_watch_ctx.path_buf[0..file_path.len], file_path);
                file_watch_ctx.path_len = file_path.len;
                file_watch_ctx.webview = webview;
                file_watch_ctx.last_mtime = 0;
                _ = g_timeout_add(2000, &fileWatchChecker, &file_watch_ctx);
                std.debug.print("GTK: File watch enabled on {s}\n", .{file_path});
            }
        }

        if (shown) gtk_widget_show_all(window);

        std.debug.print("GTK: Window created (1600x1000), loading {s}\n", .{uri});

        return .{
            .window = window,
            .webview = webview,
            .running = running_flag,
        };
    }

    /// The window of a plugin (#524): hung into the host's X11 window
    /// `parent` at `width` x `height`, controlled by the lines on stdin
    /// (x11_embed.Control), and ended when stdin closes (the plugin is gone).
    pub fn embed(self: *GtkStandaloneWindow, parent: u64, width: u32, height: u32) void {
        x11_embed.apply(self.window, .{ .size = .{ .width = width, .height = height } });
        if (!x11_embed.hangInto(self.window, parent, width, height)) std.debug.print("GTK: could not hang into window {d}\n", .{parent});
        gtk_widget_show_all(self.window);
        control_ctx = .{ .window = self.window, .running = self.running };
        const channel = g_io_channel_unix_new(0) orelse return;
        _ = g_io_add_watch(channel, G_IO_IN | G_IO_HUP | G_IO_ERR, &onControl, &control_ctx);
        // A window hung into another gets the keyboard only when it asks:
        // a click in it does.
        _ = g_signal_connect_data(self.webview, "button-press-event", @ptrCast(&onPress), self.window, null, 0);
    }

    /// Run GTK main loop. Blocks until gtk_main_quit() is called
    /// (either by window close or shutdown checker timeout).
    pub fn run(_: *GtkStandaloneWindow) void {
        gtk_main();
    }

    // ── Signal Callbacks ─────────────────────────────────────────────

    fn onWindowDestroy(_: *GtkWidget, data: ?*anyopaque) callconv(.c) void {
        if (data) |d| {
            const r: *std.atomic.Value(bool) = @ptrCast(@alignCast(d));
            r.store(false, .release);
        }
    }

    fn shutdownChecker(data: ?*anyopaque) callconv(.c) c_int {
        if (data) |d| {
            const r: *std.atomic.Value(bool) = @ptrCast(@alignCast(d));
            if (!r.load(.acquire)) {
                gtk_main_quit();
                return 0; // remove timer
            }
        }
        return 1; // continue timer
    }

    /// "load-changed" signal handler: inject __SYNTH_WS_URL after page load
    fn onLoadChanged(_: *GtkWidget, load_event: c_uint, data: ?*anyopaque) callconv(.c) void {
        if (load_event != WEBKIT_LOAD_FINISHED) return;
        if (data) |d| {
            const ctx: *WsUrlContext = @ptrCast(@alignCast(d));
            webkit_web_view_evaluate_javascript(
                ctx.webview,
                @ptrCast(&ctx.js_buf),
                @intCast(ctx.js_len),
                null,
                null,
                null,
                null,
                null,
            );
            std.debug.print("GTK: Injected __SYNTH_WS_URL into WebView\n", .{});
        }
    }
};

// ── URI Resolution ───────────────────────────────────────────────────

/// Resolve the UI dist directory to a file:// URI.
/// Priority: 1) CLI --ui-path  2) {exe_dir}/dist/index.html
/// Returns null if no valid UI found.
pub fn resolveUiUri(cli_path: ?[]const u8, buf: *[4096]u8) ?[*:0]const u8 {
    if (cli_path) |p| {
        return formatFileUri(p, buf);
    }
    // Try exe-relative: {exe_dir}/dist/index.html
    var exe_buf: [1024]u8 = undefined;
    const exe_dir = std.fs.selfExeDirPath(&exe_buf) catch return null;
    const dist_rel = std.fmt.bufPrint(buf[0..3900], "{s}/dist/index.html", .{exe_dir}) catch return null;
    // Check existence
    const dist_z = @as([*:0]const u8, @ptrCast(dist_rel.ptr));
    _ = dist_z;
    std.fs.cwd().access(dist_rel, .{}) catch return null;
    // Format as file:// URI (use the directory, not index.html)
    const dir_end = std.mem.lastIndexOf(u8, dist_rel, "/") orelse return null;
    return formatFileUri(dist_rel[0..dir_end], buf);
}

fn formatFileUri(path: []const u8, buf: *[4096]u8) ?[*:0]const u8 {
    // Ensure path ends with /index.html for file:// protocol
    const has_index = std.mem.endsWith(u8, path, "/index.html") or std.mem.endsWith(u8, path, "\\index.html");
    const suffix: []const u8 = if (has_index) "" else "/index.html";

    const written = std.fmt.bufPrint(buf, "file://{s}{s}", .{ path, suffix }) catch return null;
    // Null-terminate
    if (written.len >= buf.len) return null;
    buf[written.len] = 0;
    return @ptrCast(buf[0..written.len :0]);
}
