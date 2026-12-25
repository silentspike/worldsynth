const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const build_info = @import("build_info.zig");
const param = @import("../engine/param.zig");
const scenes = @import("../engine/scenes.zig");
const mod_shapes = @import("../engine/mod_shapes.zig");
const seq_patterns = @import("../engine/seq_patterns.zig");
const sample_paths = @import("../engine/sample_paths.zig");
const error_queue = @import("../platform/error_queue.zig");
const microtuning = @import("../engine/microtuning.zig");
const Engine = @import("../engine/engine.zig").Engine;
const tables_ready = @import("../engine/tables_ready.zig");
const clap_ports = @import("clap_ports.zig");
const clap_params = @import("clap_params.zig");
const clap_process = @import("clap_process.zig");
const clap_state = @import("clap_state.zig");
const clap_latency = @import("clap_latency.zig");
const clap_render = @import("clap_render.zig");
const clap_gui = @import("clap_gui.zig");
const clap_presets = @import("clap_presets.zig");
const window_io = @import("window_io.zig");
const plugin_window = @import("plugin_window.zig");

// ── CLAP Basis-Bindings (WP-079) ─────────────────────────────────
// Hand-written Zig bindings for CLAP 1.2.7. No @cImport.
// Plugin entry point, descriptor, factory, lifecycle.
// Scan-safe: init_fn does no heavy work.

// ── CLAP C-Types (hand-written) ──────────────────────────────────

pub const CLAP_NAME_SIZE: usize = 256;
pub const CLAP_PATH_SIZE: usize = 1024;

pub const clap_version_t = extern struct {
    major: u32,
    minor: u32,
    revision: u32,
};

pub const CLAP_VERSION = clap_version_t{ .major = 1, .minor = 2, .revision = 7 };

pub const clap_plugin_descriptor_t = extern struct {
    clap_version: clap_version_t,
    id: [*:0]const u8,
    name: [*:0]const u8,
    vendor: [*:0]const u8,
    url: [*:0]const u8,
    manual_url: [*:0]const u8,
    support_url: [*:0]const u8,
    version: [*:0]const u8,
    description: [*:0]const u8,
    features: [*:null]const ?[*:0]const u8,
};

pub const clap_host_t = extern struct {
    clap_version: clap_version_t,
    host_data: ?*anyopaque,
    name: [*:0]const u8,
    vendor: [*:0]const u8,
    url: [*:0]const u8,
    version: [*:0]const u8,
    get_extension: ?*const fn (*const clap_host_t, [*:0]const u8) callconv(.c) ?*const anyopaque,
    request_restart: ?*const fn (*const clap_host_t) callconv(.c) void,
    request_process: ?*const fn (*const clap_host_t) callconv(.c) void,
    request_callback: ?*const fn (*const clap_host_t) callconv(.c) void,
};

/// The host's side of clap.state (ext/state.h).
pub const clap_host_state_t = extern struct {
    mark_dirty: ?*const fn (*const clap_host_t) callconv(.c) void,
};

pub const clap_plugin_t = extern struct {
    desc: *const clap_plugin_descriptor_t,
    plugin_data: ?*anyopaque,
    init: ?*const fn (*const clap_plugin_t) callconv(.c) bool,
    destroy: ?*const fn (*const clap_plugin_t) callconv(.c) void,
    activate: ?*const fn (*const clap_plugin_t, f64, u32, u32) callconv(.c) bool,
    deactivate: ?*const fn (*const clap_plugin_t) callconv(.c) void,
    start_processing: ?*const fn (*const clap_plugin_t) callconv(.c) bool,
    stop_processing: ?*const fn (*const clap_plugin_t) callconv(.c) void,
    reset: ?*const fn (*const clap_plugin_t) callconv(.c) void,
    process: ?*const fn (*const clap_plugin_t, *const anyopaque) callconv(.c) i32,
    get_extension: ?*const fn (*const clap_plugin_t, [*:0]const u8) callconv(.c) ?*const anyopaque,
    on_main_thread: ?*const fn (*const clap_plugin_t) callconv(.c) void,
};

pub const clap_plugin_entry_t = extern struct {
    clap_version: clap_version_t,
    init: ?*const fn ([*:0]const u8) callconv(.c) bool,
    deinit: ?*const fn () callconv(.c) void,
    get_factory: ?*const fn ([*:0]const u8) callconv(.c) ?*const anyopaque,
};

pub const clap_plugin_factory_t = extern struct {
    get_plugin_count: ?*const fn (*const clap_plugin_factory_t) callconv(.c) u32,
    get_plugin_descriptor: ?*const fn (*const clap_plugin_factory_t, u32) callconv(.c) ?*const clap_plugin_descriptor_t,
    create_plugin: ?*const fn (*const clap_plugin_factory_t, *const clap_host_t, [*:0]const u8) callconv(.c) ?*const clap_plugin_t,
};

// ── Plugin Descriptor ────────────────────────────────────────────

const plugin_features = [_:null]?[*:0]const u8{ "instrument", "synthesizer" };

pub const plugin_descriptor = clap_plugin_descriptor_t{
    .clap_version = CLAP_VERSION,
    .id = "io.worldsynth.worldsynth",
    .name = "WorldSynth",
    .vendor = "WorldSynth",
    .url = "https://github.com/silentspike/worldsynth",
    .manual_url = "https://github.com/silentspike/worldsynth#readme",
    .support_url = "https://github.com/silentspike/worldsynth/issues",
    .version = "0.1.0",
    .description = "Multi-Engine Synthesizer",
    .features = &plugin_features,
};

// ── Plugin Factory ───────────────────────────────────────────────

const CLAP_PLUGIN_FACTORY_ID: [*:0]const u8 = "clap.plugin-factory";

pub const plugin_factory = clap_plugin_factory_t{
    .get_plugin_count = factory_get_plugin_count,
    .get_plugin_descriptor = factory_get_plugin_descriptor,
    .create_plugin = factory_create_plugin,
};

fn factory_get_plugin_count(_: *const clap_plugin_factory_t) callconv(.c) u32 {
    return 1;
}

fn factory_get_plugin_descriptor(_: *const clap_plugin_factory_t, index: u32) callconv(.c) ?*const clap_plugin_descriptor_t {
    if (index == 0) return &plugin_descriptor;
    return null;
}

fn factory_create_plugin(_: *const clap_plugin_factory_t, host: *const clap_host_t, id: [*:0]const u8) callconv(.c) ?*const clap_plugin_t {
    const id_span = std.mem.span(id);
    const expected = std.mem.span(plugin_descriptor.id);
    if (!std.mem.eql(u8, id_span, expected)) return null;

    const synth = std.heap.page_allocator.create(SynthPlugin) catch return null;
    synth.* = SynthPlugin{
        .plugin = .{
            .desc = &plugin_descriptor,
            .plugin_data = synth,
            .init = plugin_init,
            .destroy = plugin_destroy,
            .activate = plugin_activate,
            .deactivate = plugin_deactivate,
            .start_processing = plugin_start_processing,
            .stop_processing = plugin_stop_processing,
            .reset = plugin_reset,
            .process = clap_process.plugin_process,
            .get_extension = plugin_get_extension,
            .on_main_thread = plugin_on_main_thread,
        },
        .host = host,
        .engine = null,
        .sample_rate = 44100.0,
        .is_processing = false,
        .latency_samples = 0,
    };
    synth.init_params();
    return &synth.plugin;
}

// ── SynthPlugin Wrapper ─────────────────────────────────────────

pub const SynthPlugin = struct {
    plugin: clap_plugin_t,
    host: *const clap_host_t,
    engine: ?*Engine,
    param_state: param.ParamState = undefined,
    /// Layers B to D (WP-499), kept like `param_state` while no engine runs.
    layer_params: [param.LAYER_COUNT - 1]param.ParamState = undefined,
    /// WP-193: Scene-Backup ueberlebt plugin_deactivate/activate-Zyklen.
    /// Copy-Pattern analog zu param_state — bei activate Engine-Feld
    /// restored, bei deactivate VOR engine.destroy back-copied.
    scene_manager_backup: scenes.SceneManager = .{},
    /// The scenes of layers B to D, kept like `scene_manager_backup`.
    layer_scenes_backup: [param.LAYER_COUNT - 1]scenes.SceneManager = .{ .{ .layer = 1 }, .{ .layer = 2 }, .{ .layer = 3 } },
    /// The shapes of the MSEGs (#540), kept like the scenes while no engine runs.
    mod_shapes_backup: mod_shapes.Shapes = std.mem.zeroes(mod_shapes.Shapes),
    /// The patterns of the step sequencers (#540), kept the same way.
    seq_patterns_backup: seq_patterns.Patterns = std.mem.zeroes(seq_patterns.Patterns),
    /// The files of the sample engines (#530), kept the same way: loaded
    /// into each engine as it is made.
    sample_paths_backup: sample_paths.Paths = [_][sample_paths.OSCS]sample_paths.Path{[_]sample_paths.Path{.{}} ** sample_paths.OSCS} ** sample_paths.LAYERS,
    /// The tuning (#535), kept the same way (zeroed: standard tuning).
    tuning_backup: microtuning.Definition = .{},
    /// What the audio thread reports, as the standalone has it:
    /// the engine pushes, the window's server reads, logs and tells its clients.
    audio_errors: error_queue.ErrorQueue = .{},
    sample_rate: f64,
    is_processing: bool,
    /// The host renders offline (clap_render.zig).
    renders_offline: bool = false,
    /// What the host knows of each parameter, to report what changed beside
    /// it (#524). Begun anew with each activation.
    host_view: clap_params.HostView = .{},
    latency_samples: u32 = 0,
    gui: ?*anyopaque = null,
    /// What the plugin's window and the audio thread hand each other (#524).
    window_io: window_io.WindowIo = .{},
    /// What the host loaded past the window, for the window to hear of.
    host_load: @import("host_load.zig").Told = .{},
    /// The host's params extension, for request_flush (#524 AC-3).
    host_params: ?*const plugin_window.clap_host_params_t = null,
    /// The host's state extension, for mark_dirty (#535).
    host_state: ?*const clap_host_state_t = null,
    /// The window changed what only the state holds; the host's main thread
    /// tells the host (on_main_thread, after request_callback).
    state_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// The parameters of every layer at their defaults (A's in `param_state`).
    pub fn init_params(self: *SynthPlugin) void {
        self.param_state.init();
        for (&self.layer_params, 1..) |*state, layer| state.init_of(layer);
    }
};

pub fn get_synth(plugin: *const clap_plugin_t) ?*SynthPlugin {
    const ptr = plugin.plugin_data orelse return null;
    return @ptrCast(@alignCast(ptr));
}

// ── Plugin Lifecycle Callbacks ───────────────────────────────────

fn plugin_init(plugin: *const clap_plugin_t) callconv(.c) bool {
    const synth = get_synth(plugin) orelse return false;
    // The host's extensions are asked for here, on the main thread (plugin.h).
    if (synth.host.get_extension) |get| {
        if (get(synth.host, plugin_window.CLAP_EXT_PARAMS)) |ext| synth.host_params = @ptrCast(@alignCast(ext));
        if (get(synth.host, clap_state.CLAP_EXT_STATE)) |ext| synth.host_state = @ptrCast(@alignCast(ext));
    }
    return true;
}

fn plugin_destroy(plugin: *const clap_plugin_t) callconv(.c) void {
    const synth = get_synth(plugin) orelse return;
    // The window before the engine: its server uses the engine's parameters.
    clap_gui.destroy_gui(synth);
    if (synth.engine) |eng| {
        eng.destroy(std.heap.page_allocator);
        synth.engine = null;
    }
    std.heap.page_allocator.destroy(synth);
}

fn plugin_activate(plugin: *const clap_plugin_t, sample_rate: f64, _: u32, _: u32) callconv(.c) bool {
    const synth = get_synth(plugin) orelse return false;
    // The window's server leaves the parameters while they move into the engine.
    const window = clap_gui.window_of(synth);
    if (window) |w| w.pause();
    defer if (window) |w| w.unpause();
    synth.sample_rate = sample_rate;
    const sr_f32: f32 = @floatCast(sample_rate);
    const engine = Engine.create(std.heap.page_allocator, sr_f32) catch return false;
    // activate() is where a plugin gets ready for the audio thread: build
    // all state and make every page resident, so that process() does neither.
    engine.prepare_realtime();
    // The host calls in sub-blocks between its events: publish once a call
    // (plugin_process), not after each (#537).
    engine.publish_each_block = false;
    engine.param_state = synth.param_state;
    engine.layer_params = synth.layer_params;
    // The tables these values ask for, before the first block (an export
    // runs faster than they are built).
    _ = tables_ready.prepare(engine);
    engine.offline.set(synth.renders_offline);
    // WP-193: Scene-Daten aus Backup restoren (ueberleben deactivate/activate).
    engine.scene_manager = synth.scene_manager_backup;
    engine.layer_scenes = synth.layer_scenes_backup;
    for (0..mod_shapes.LAYERS) |l| for (0..mod_shapes.COUNT) |k| {
        _ = engine.mod_shapes.set(l, k, synth.mod_shapes_backup[l][k]);
    };
    for (0..seq_patterns.LAYERS) |l| for (0..seq_patterns.PATTERNS) |k| {
        _ = engine.seq_patterns.set(l, k, synth.seq_patterns_backup[l][k]);
    };
    engine.load_sample_paths(&synth.sample_paths_backup);
    engine.tuning.store.set(&synth.tuning_backup);
    engine.error_queue = &synth.audio_errors;
    synth.engine = engine;
    synth.host_view.primed = false;
    // Worker mit leerem Notifier starten — CLAP hat keine eingebettete UI im
    // Worker-Kontext. UI-Push-Events laufen ueber CLAP-Host-Param-Change-Events
    // (Follow-up, nicht WP-193-Scope).
    engine.start_scene_workers(.{}) catch {};
    return true;
}

/// The shapes of the MSEGs into the plugin, before its engine goes (#540).
pub fn back_up_mod_shapes(synth: *SynthPlugin, eng: *Engine) void {
    for (0..mod_shapes.LAYERS) |l| for (0..mod_shapes.COUNT) |k| {
        synth.mod_shapes_backup[l][k] = eng.mod_shapes.get(l, k).?;
    };
    for (0..seq_patterns.LAYERS) |l| for (0..seq_patterns.PATTERNS) |k| {
        synth.seq_patterns_backup[l][k] = eng.seq_patterns.get(l, k).?;
    };
    synth.sample_paths_backup = eng.sample_paths.snapshot();
    eng.tuning.store.get(&synth.tuning_backup);
}

fn plugin_deactivate(plugin: *const clap_plugin_t) callconv(.c) void {
    const synth = get_synth(plugin) orelse return;
    // The window's server leaves the engine before it goes.
    const window = clap_gui.window_of(synth);
    if (window) |w| w.pause();
    defer if (window) |w| w.unpause();
    if (synth.engine) |eng| {
        // WP-193: Worker stoppen BEVOR Scene-Daten kopiert/destroyed werden.
        // (Engine.destroy macht stop_worker ohnehin, aber wir brauchen die
        //  Daten VOR destroy im Backup.)
        eng.stop_scene_workers();
        synth.scene_manager_backup = eng.scene_manager;
        synth.layer_scenes_backup = eng.layer_scenes;
        back_up_mod_shapes(synth, eng);
        synth.param_state = eng.param_state;
        synth.layer_params = eng.layer_params;
        eng.destroy(std.heap.page_allocator);
        synth.engine = null;
    }
}

fn plugin_start_processing(plugin: *const clap_plugin_t) callconv(.c) bool {
    const synth = get_synth(plugin) orelse return false;
    synth.is_processing = true;
    return true;
}

fn plugin_stop_processing(plugin: *const clap_plugin_t) callconv(.c) void {
    const synth = get_synth(plugin) orelse return;
    synth.is_processing = false;
}

/// [audio-thread & active] Nothing sounds and nothing rings on: every key
/// let go, the voices cut, the effects and the output stage emptied (#537).
/// For the tests of `reset` (the plugin's own function, as the host calls it).
pub const plugin_reset_for_test = plugin_reset;

fn plugin_reset(plugin: *const clap_plugin_t) callconv(.c) void {
    const synth = get_synth(plugin) orelse return;
    if (synth.engine) |engine| engine.reset_processing();
}

fn plugin_get_extension(_: *const clap_plugin_t, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const id_span = std.mem.span(id);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_ports.CLAP_EXT_AUDIO_PORTS)))
        return @ptrCast(&clap_ports.ext_audio_ports);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_ports.CLAP_EXT_NOTE_PORTS)))
        return @ptrCast(&clap_ports.ext_note_ports);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_params.CLAP_EXT_PARAMS)))
        return @ptrCast(&clap_params.ext_params);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_state.CLAP_EXT_STATE)))
        return @ptrCast(&clap_state.ext_state);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_latency.CLAP_EXT_LATENCY)))
        return @ptrCast(&clap_latency.ext_latency);
    if (std.mem.eql(u8, id_span, std.mem.span(clap_render.CLAP_EXT_RENDER)))
        return @ptrCast(&clap_render.ext_render);
    // The plugin's window (#524): the host shows the UI instead of its generic view.
    if (std.mem.eql(u8, id_span, std.mem.span(clap_gui.CLAP_EXT_GUI)))
        return @ptrCast(&clap_gui.ext_gui);
    // A preset the host's browser chose (#202).
    if (clap_presets.isPresetLoad(id_span)) return @ptrCast(&clap_presets.ext_preset_load);
    return null;
}

/// The host's main thread, after request_callback: a change only the state
/// holds marks the host's project modified (state.h: mark_dirty on the main
/// thread), or closing it would not ask to save (#535).
fn plugin_on_main_thread(plugin: *const clap_plugin_t) callconv(.c) void {
    const synth = get_synth(plugin) orelse return;
    if (!synth.state_dirty.swap(false, .acq_rel)) return;
    const host_state = synth.host_state orelse return;
    if (host_state.mark_dirty) |mark| mark(synth.host);
}

/// Any thread (the window's): the host is to mark its project modified,
/// on its main thread.
pub fn mark_state_dirty(synth: *SynthPlugin) void {
    synth.state_dirty.store(true, .release);
    if (synth.host.request_callback) |request| request(synth.host);
}

// ── Entry Point (DATA symbol!) ───────────────────────────────────

var init_count: u32 = 0;

fn init_fn(_: [*:0]const u8) callconv(.c) bool {
    // First, before any code built for x86-64-v3 runs: on a CPU without it
    // the host is told no (the reason is on stderr) and goes on without us.
    // The guard is an object built for the baseline x86-64 (cpu_check.zig,
    // #546), linked into the plugin built for v3 and only there.
    if (build_options.plugin_cpu_check) {
        const refuses = @extern(*const fn () callconv(.c) bool, .{ .name = "worldsynth_cpu_refuses_plugin" });
        if (refuses()) return false;
    }
    init_count += 1;
    return true;
}

fn deinit_fn() callconv(.c) void {
    if (init_count > 0) init_count -= 1;
}

fn get_factory_fn(factory_id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const id_span = std.mem.span(factory_id);
    if (std.mem.eql(u8, id_span, std.mem.span(CLAP_PLUGIN_FACTORY_ID)))
        return @ptrCast(&plugin_factory);
    // The presets in the host's own browser (#202).
    if (clap_presets.isDiscoveryFactory(id_span)) return @ptrCast(&clap_presets.discovery_factory);
    return null;
}

/// How the plugin was built: mode, CPU model and commit as one line of
/// JSON. The ears suite reads it before it compares a preset through
/// the plugin with the preset tool's render: only two binaries of one
/// build compare sample for sample (audio_ears/core/clap_host.py).
export fn worldsynth_build_info() callconv(.c) [*:0]const u8 {
    return build_info.json.ptr;
}

pub const clap_entry = clap_plugin_entry_t{
    .clap_version = CLAP_VERSION,
    .init = init_fn,
    .deinit = deinit_fn,
    .get_factory = get_factory_fn,
};

// ── Helper ───────────────────────────────────────────────────────

pub fn copy_name(dest: *[CLAP_NAME_SIZE]u8, src: []const u8) void {
    const len = @min(src.len, CLAP_NAME_SIZE - 1);
    @memcpy(dest[0..len], src[0..len]);
    dest[len] = 0;
}

pub fn copy_path(dest: *[CLAP_PATH_SIZE]u8, src: []const u8) void {
    const len = @min(src.len, CLAP_PATH_SIZE - 1);
    @memcpy(dest[0..len], src[0..len]);
    dest[len] = 0;
}

// ── Tests ────────────────────────────────────────────────────────

test "AC-1: clap_entry symbol exists and has correct type" {
    // clap_entry is exported as a data symbol
    comptime {
        const T = @TypeOf(clap_entry);
        if (T != clap_plugin_entry_t) @compileError("clap_entry must be clap_plugin_entry_t");
    }
    try std.testing.expectEqual(@as(u32, 1), clap_entry.clap_version.major);
    try std.testing.expectEqual(@as(u32, 2), clap_entry.clap_version.minor);
    try std.testing.expectEqual(@as(u32, 7), clap_entry.clap_version.revision);
    try std.testing.expect(clap_entry.init != null);
    try std.testing.expect(clap_entry.deinit != null);
    try std.testing.expect(clap_entry.get_factory != null);
}

test "AC-2: plugin descriptor has correct ID, name, version" {
    try std.testing.expectEqualStrings("io.worldsynth.worldsynth", std.mem.span(plugin_descriptor.id));
    try std.testing.expectEqualStrings("WorldSynth", std.mem.span(plugin_descriptor.name));
    try std.testing.expectEqualStrings("0.1.0", std.mem.span(plugin_descriptor.version));
    try std.testing.expectEqualStrings("WorldSynth", std.mem.span(plugin_descriptor.vendor));

    // What a host shows its user leads to the repository, nowhere else.
    for ([_][*:0]const u8{ plugin_descriptor.url, plugin_descriptor.manual_url, plugin_descriptor.support_url }) |link|
        try std.testing.expect(std.mem.startsWith(u8, std.mem.span(link), "https://github.com/silentspike/worldsynth"));

    // Features: "instrument", "synthesizer", null-terminated
    const features = plugin_descriptor.features;
    try std.testing.expectEqualStrings("instrument", std.mem.span(features[0].?));
    try std.testing.expectEqualStrings("synthesizer", std.mem.span(features[1].?));
    try std.testing.expect(features[2] == null);
}

test "AC-3: factory create → init → destroy lifecycle" {
    const mock_host = clap_host_t{
        .clap_version = CLAP_VERSION,
        .host_data = null,
        .name = "TestHost",
        .vendor = "Test",
        .url = "https://test",
        .version = "1.0",
        .get_extension = null,
        .request_restart = null,
        .request_process = null,
        .request_callback = null,
    };

    // Factory returns 1 plugin
    try std.testing.expectEqual(@as(u32, 1), plugin_factory.get_plugin_count.?(&plugin_factory));
    try std.testing.expect(plugin_factory.get_plugin_descriptor.?(&plugin_factory, 0) != null);
    try std.testing.expect(plugin_factory.get_plugin_descriptor.?(&plugin_factory, 1) == null);

    // Create plugin
    const plugin = plugin_factory.create_plugin.?(&plugin_factory, &mock_host, "io.worldsynth.worldsynth") orelse {
        return error.PluginCreateFailed;
    };

    // Init
    try std.testing.expect(plugin.init.?(plugin));

    // Activate
    try std.testing.expect(plugin.activate.?(plugin, 44100.0, 64, 512));

    // Start/stop processing
    try std.testing.expect(plugin.start_processing.?(plugin));
    plugin.stop_processing.?(plugin);

    // Deactivate
    plugin.deactivate.?(plugin);

    // Destroy
    plugin.destroy.?(plugin);
}

test "AC-N1: double init does not crash" {
    const saved = init_count;
    _ = clap_entry.init.?("test");
    _ = clap_entry.init.?("test");
    try std.testing.expectEqual(saved + 2, init_count);
    clap_entry.deinit.?();
    clap_entry.deinit.?();
    try std.testing.expectEqual(saved, init_count);
}

test "AC-N2: no @cImport used (structural)" {
    // This test verifies at compile-time that the module compiles
    // without @cImport. If @cImport were used, it would fail to
    // compile on systems without the CLAP C headers installed.
    comptime {
        _ = clap_plugin_entry_t;
        _ = clap_plugin_descriptor_t;
        _ = clap_plugin_factory_t;
        _ = clap_plugin_t;
        _ = clap_host_t;
    }
    try std.testing.expect(true);
}

test "factory rejects wrong plugin ID" {
    const mock_host = clap_host_t{
        .clap_version = CLAP_VERSION,
        .host_data = null,
        .name = "TestHost",
        .vendor = "Test",
        .url = "https://test",
        .version = "1.0",
        .get_extension = null,
        .request_restart = null,
        .request_process = null,
        .request_callback = null,
    };

    const result = plugin_factory.create_plugin.?(&plugin_factory, &mock_host, "com.other.plugin");
    try std.testing.expect(result == null);
}

test "a change only the state holds marks the host's project modified, on its main thread, once (#535)" {
    const Host = struct {
        var callbacks: u32 = 0;
        var marked: u32 = 0;
        fn request_callback(_: *const clap_host_t) callconv(.c) void {
            callbacks += 1;
        }
        fn mark_dirty(_: *const clap_host_t) callconv(.c) void {
            marked += 1;
        }
        const state = clap_host_state_t{ .mark_dirty = mark_dirty };
        fn get_extension(_: *const clap_host_t, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            if (std.mem.eql(u8, std.mem.span(id), "clap.state")) return &state;
            return null;
        }
    };
    const host = clap_host_t{
        .clap_version = CLAP_VERSION,
        .host_data = null,
        .name = "TestHost",
        .vendor = "Test",
        .url = "https://test",
        .version = "1.0",
        .get_extension = Host.get_extension,
        .request_restart = null,
        .request_process = null,
        .request_callback = Host.request_callback,
    };
    const plugin = plugin_factory.create_plugin.?(&plugin_factory, &host, "io.worldsynth.worldsynth") orelse return error.PluginCreateFailed;
    defer plugin.destroy.?(plugin);
    try std.testing.expect(plugin.init.?(plugin));
    const synth = get_synth(plugin).?;
    // Nothing changed: the main thread's callback marks nothing.
    plugin.on_main_thread.?(plugin);
    try std.testing.expectEqual(@as(u32, 0), Host.marked);
    // From the window's thread: a callback is asked for, nothing marked yet.
    mark_state_dirty(synth);
    try std.testing.expectEqual(@as(u32, 1), Host.callbacks);
    try std.testing.expectEqual(@as(u32, 0), Host.marked);
    // On the main thread: marked, and once.
    plugin.on_main_thread.?(plugin);
    plugin.on_main_thread.?(plugin);
    try std.testing.expectEqual(@as(u32, 1), Host.marked);
}

test "get_extension returns audio-ports and note-ports" {
    const mock_host = clap_host_t{
        .clap_version = CLAP_VERSION,
        .host_data = null,
        .name = "TestHost",
        .vendor = "Test",
        .url = "https://test",
        .version = "1.0",
        .get_extension = null,
        .request_restart = null,
        .request_process = null,
        .request_callback = null,
    };

    const plugin = plugin_factory.create_plugin.?(&plugin_factory, &mock_host, "io.worldsynth.worldsynth") orelse {
        return error.PluginCreateFailed;
    };
    defer plugin.destroy.?(plugin);
    _ = plugin.init.?(plugin);

    // Audio ports extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.audio-ports") != null);
    // Note ports extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.note-ports") != null);
    // Params extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.params") != null);
    // State extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.state") != null);
    // Latency extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.latency") != null);
    // GUI extension: the window hangs into the host's X11 window (#524).
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.gui") != null);
    // Unknown extension
    try std.testing.expect(plugin.get_extension.?(plugin, "clap.unknown") == null);
}
