const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");
const clap_process = @import("clap_process.zig");
const param = @import("../engine/param.zig");
const Engine = @import("../engine/engine.zig").Engine;

// ── CLAP Parameter Export (WP-081) ──────────────────────────────
// Exports all 15 synth parameters to the DAW via clap.params extension.
// Stable IDs from param.ParamID. Thread-safe get_value via MVCC snapshot.
// flush() is a stub — full event processing in WP-082.

// ── Extension ID ────────────────────────────────────────────────

pub const CLAP_EXT_PARAMS: [*:0]const u8 = "clap.params";

// ── Flags ───────────────────────────────────────────────────────

pub const CLAP_PARAM_IS_STEPPED: u32 = 1 << 0;
pub const CLAP_PARAM_IS_AUTOMATABLE: u32 = 1 << 5;

// ── C-Types ─────────────────────────────────────────────────────

pub const clap_param_info_t = extern struct {
    id: u32,
    flags: u32,
    cookie: ?*anyopaque,
    name: [clap_plugin.CLAP_NAME_SIZE]u8,
    module: [clap_plugin.CLAP_PATH_SIZE]u8,
    min_value: f64,
    max_value: f64,
    default_value: f64,
};

pub const clap_plugin_params_t = extern struct {
    count: ?*const fn (*const clap_plugin.clap_plugin_t) callconv(.c) u32,
    get_info: ?*const fn (*const clap_plugin.clap_plugin_t, u32, *clap_param_info_t) callconv(.c) bool,
    get_value: ?*const fn (*const clap_plugin.clap_plugin_t, u32, *f64) callconv(.c) bool,
    value_to_text: ?*const fn (*const clap_plugin.clap_plugin_t, u32, f64, [*]u8, u32) callconv(.c) bool,
    text_to_value: ?*const fn (*const clap_plugin.clap_plugin_t, u32, [*:0]const u8, *f64) callconv(.c) bool,
    flush: ?*const fn (*const clap_plugin.clap_plugin_t, *const anyopaque, *const anyopaque) callconv(.c) void,
};

// ── Parameter Metadata Table (SSOT from param.zig) ──────────────

const ParamMeta = struct {
    id: param.ParamID,
    name: [*:0]const u8,
    module: [*:0]const u8,
    min: f64,
    max: f64,
    default: f64,
    flags: u32,
    unit: [*:0]const u8,
};

/// A parameter as the host sees it: range, default and unit from the
/// engine's spec (param.spec, #539 A20); this table keeps its name, its
/// path and its flags. It had its own numbers, and the oscillator engines
/// went to the host as 0..5 of the engine's 0..15.
fn fromSpec(comptime id: param.ParamID, comptime name: [*:0]const u8, comptime module: [*:0]const u8, comptime flags: u32) ParamMeta {
    const s = param.spec(id);
    return .{ .id = id, .name = name, .module = module, .min = s.min, .max = s.max, .default = s.default, .flags = flags, .unit = s.unit };
}

/// The parameters of layer A the host has seen since the first build.
const LAYER_A_TABLE_COUNT: usize = 20;

const param_table: [LAYER_A_TABLE_COUNT]ParamMeta = .{
    // OSC 1 (IDs 10-14)
    fromSpec(.osc1_engine, "Engine", "Osc 1", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    fromSpec(.osc1_detune, "Detune", "Osc 1", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.osc1_octave, "Octave", "Osc 1", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    fromSpec(.osc1_level, "Level", "Osc 1", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.osc1_pan, "Pan", "Osc 1", CLAP_PARAM_IS_AUTOMATABLE),
    // OSC 2 (IDs 15-19)
    fromSpec(.osc2_engine, "Engine", "Osc 2", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    fromSpec(.osc2_detune, "Detune", "Osc 2", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.osc2_octave, "Octave", "Osc 2", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    fromSpec(.osc2_level, "Level", "Osc 2", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.osc2_pan, "Pan", "Osc 2", CLAP_PARAM_IS_AUTOMATABLE),
    // Filter (IDs 30-32)
    fromSpec(.filter_cutoff, "Cutoff", "Filter", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.filter_resonance, "Resonance", "Filter", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.filter_type, "Type", "Filter", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    // Envelope (IDs 40-43)
    fromSpec(.env_attack, "Attack", "Envelope", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.env_decay, "Decay", "Envelope", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.env_sustain, "Sustain", "Envelope", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.env_release, "Release", "Envelope", CLAP_PARAM_IS_AUTOMATABLE),
    // Master (ID 5, and the quality under 100: param.host_number_of)
    fromSpec(.master_volume, "Volume", "Master", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.quality_tier, "Quality", "Master", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    // Appended, so that the entries before it keep their index.
    fromSpec(.filter_bypass, "Bypass", "Filter", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
};

// ── The layers (WP-499) ─────────────────────────────────────────
// What a layer has besides its sound: on or off, its level, its place, its output.
const layer_table = [_]ParamMeta{
    fromSpec(.layer_on, "On", "Layer", CLAP_PARAM_IS_AUTOMATABLE | CLAP_PARAM_IS_STEPPED),
    fromSpec(.layer_level, "Level", "Layer", CLAP_PARAM_IS_AUTOMATABLE),
    fromSpec(.master_pan, "Pan", "Layer", CLAP_PARAM_IS_AUTOMATABLE),
    // 0 the main output, 1 to 8 the auxiliary ones (#537). Not automatable:
    // a layer that changes its output in the middle of a sound steps.
    fromSpec(.layer_output, "Output", "Layer", CLAP_PARAM_IS_STEPPED),
};

/// A parameter as the host sees it: which layer, which parameter, under
/// which path ("Layer B/Filter/"). Layer A keeps the twenty it had, at
/// their index and with their numbers, and its own four follow; then
/// layers B to D, each with the twenty but the master volume (the
/// engine's) and its four, under layer * 1000 + the number.
const Exported = struct {
    layer: u8,
    meta: ParamMeta,
    module: []const u8,
};

// ── What the engine has once (#526) ─────────────────────────────
// After the layers, so that every entry before keeps its index.
const engine_table = [_]ParamMeta{
    fromSpec(.output_stage, "Output Stage", "Master", CLAP_PARAM_IS_STEPPED),
};

const EXPORTED_COUNT = LAYER_A_TABLE_COUNT + layer_table.len + (param.LAYER_COUNT - 1) * (LAYER_A_TABLE_COUNT - 1 + layer_table.len) + engine_table.len;

const exported: [EXPORTED_COUNT]Exported = blk: {
    @setEvalBranchQuota(10_000);
    var list: [EXPORTED_COUNT]Exported = undefined;
    var n: usize = 0;
    for (param_table ++ layer_table) |meta| {
        list[n] = .{ .layer = 0, .meta = meta, .module = std.mem.span(meta.module) };
        n += 1;
    }
    for (1..param.LAYER_COUNT) |layer| {
        for (param_table ++ layer_table) |meta| {
            if (param.is_shared(@intFromEnum(meta.id))) continue;
            var copy = meta;
            // A layer B to D is off until it is switched on.
            if (meta.id == .layer_on) copy.default = 0;
            list[n] = .{ .layer = layer, .meta = copy, .module = "Layer " ++ .{"ABCD"[layer]} ++ "/" ++ std.mem.span(meta.module) };
            n += 1;
        }
    }
    for (engine_table) |meta| {
        list[n] = .{ .layer = 0, .meta = meta, .module = std.mem.span(meta.module) };
        n += 1;
    }
    if (n != list.len) @compileError("the count of exported parameters is off");
    break :blk list;
};

pub const EXPORTED_PARAM_COUNT: u32 = exported.len;

/// The number the host knows a parameter by.
fn number_of(entry: Exported) u32 {
    return param.host_number_of(entry.layer, entry.meta.id);
}

// ── What the host knows (#524) ──────────────────────────────────
// The plugin told the host of no change it did not get from the host: a
// parameter set in the plugin's window, by a scene, by MIDI learn or the
// randomizer kept the host's view (shown, recorded, saved with the
// project) where the host last set it. Now the audio thread compares,
// once a callback, every exported parameter with the value the host knows
// and reports a difference as CLAP_EVENT_PARAM_VALUE in out_events. No
// queue of changes: what is compared is what the block was rendered from,
// whoever set it.

const NO_INDEX: u16 = std.math.maxInt(u16);
const MAX_NUMBER: usize = blk: {
    var most: usize = 0;
    for (exported) |entry| most = @max(most, number_of(entry));
    break :blk most;
};
const index_by_number: [MAX_NUMBER + 1]u16 = blk: {
    @setEvalBranchQuota(200_000);
    var map = [_]u16{NO_INDEX} ** (MAX_NUMBER + 1);
    for (exported, 0..) |entry, i| map[number_of(entry)] = i;
    break :blk map;
};

/// The index of an exported parameter by the number the host knows it by.
pub fn index_of(number: u32) ?usize {
    if (number > MAX_NUMBER) return null;
    const i = index_by_number[number];
    return if (i == NO_INDEX) null else i;
}

pub const HostView = struct {
    /// The value of each exported parameter as the host knows it: what it
    /// set, or what the plugin reported.
    known: [EXPORTED_PARAM_COUNT]f64 = undefined,
    /// False until the first report after an activation, which takes the
    /// state as the host's (it read it with get_value, or set it).
    primed: bool = false,

    /// The host set a parameter itself: nothing to report back.
    pub fn host_set(self: *HostView, number: u32, value: f64) void {
        if (!self.primed) return;
        if (index_of(number)) |i| self.known[i] = value;
    }

    /// Whether no value differs from what the host knows: most callbacks.
    /// All of them compared without a branch between, where `source` can
    /// give a layer's values as they lie (the audio thread's, #442 AC-B1).
    inline fn knows_all(self: *const HostView, source: anytype) bool {
        if (comptime !@hasDecl(@TypeOf(source), "values_of")) return false;
        var layers: [param.LAYER_COUNT]*const [param.PARAM_COUNT]f64 = undefined;
        for (&layers, 0..) |*values, layer| values.* = source.values_of(layer);
        var differs: u8 = 0;
        inline for (exported, 0..) |entry, i| {
            // A value that is no number differs from itself, as below.
            differs |= @intFromBool(layers[entry.layer][@intFromEnum(entry.meta.id)] != self.known[i]);
        }
        return differs == 0;
    }

    /// Report every parameter whose value in `source` differs from what the
    /// host knows. `source.value(layer, id)` gives the value. Returns the
    /// events pushed; what the host's queue does not take is reported the
    /// next time.
    pub fn report(self: *HostView, source: anytype, out: ?*const clap_process.clap_output_events_t) usize {
        if (!self.primed) {
            for (exported, 0..) |entry, i| self.known[i] = source.value(entry.layer, entry.meta.id);
            self.primed = true;
            return 0;
        }
        const events = out orelse return 0;
        if (self.knows_all(source)) return 0;
        var pushed: usize = 0;
        for (exported, 0..) |entry, i| {
            const value = source.value(entry.layer, entry.meta.id);
            if (value == self.known[i]) continue;
            const event = clap_process.clap_event_param_value_t{
                .header = .{
                    .size = @sizeOf(clap_process.clap_event_param_value_t),
                    .time = 0,
                    .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
                    .type = clap_process.CLAP_EVENT_PARAM_VALUE,
                    .flags = 0,
                },
                .param_id = number_of(entry),
                .cookie = null,
                .note_id = -1,
                .port_index = -1,
                .channel = -1,
                .key = -1,
                .value = value,
            };
            if (!events.try_push(events, &event.header)) break;
            self.known[i] = value;
            pushed += 1;
        }
        return pushed;
    }
};

/// The values the audio thread rendered the block from (#524).
pub const EngineValues = struct {
    engine: *Engine,
    pub inline fn value(self: EngineValues, layer: u8, id: param.ParamID) f64 {
        return self.engine.part_at(layer).params_local.values[@intFromEnum(id)];
    }
    pub inline fn values_of(self: EngineValues, layer: usize) *const [param.PARAM_COUNT]f64 {
        return &self.engine.part_at(layer).params_local.values;
    }
};

/// The values the plugin keeps while no engine runs.
const PluginValues = struct {
    synth: *clap_plugin.SynthPlugin,
    fn value(self: PluginValues, layer: u8, id: param.ParamID) f64 {
        return plugin_state(self.synth, layer).latest_value(@intFromEnum(id));
    }
};

// ── Extension Instance ──────────────────────────────────────────

pub const ext_params = clap_plugin_params_t{
    .count = params_count,
    .get_info = params_get_info,
    .get_value = params_get_value,
    .value_to_text = params_value_to_text,
    .text_to_value = params_text_to_value,
    .flush = params_flush,
};

// ── Implementation ──────────────────────────────────────────────

fn params_count(_: *const clap_plugin.clap_plugin_t) callconv(.c) u32 {
    return EXPORTED_PARAM_COUNT;
}

fn params_get_info(_: *const clap_plugin.clap_plugin_t, index: u32, info: *clap_param_info_t) callconv(.c) bool {
    if (index >= EXPORTED_PARAM_COUNT) return false;
    const entry = &exported[index];
    const meta = &entry.meta;
    info.* = std.mem.zeroes(clap_param_info_t);
    info.id = number_of(entry.*);
    info.flags = meta.flags;
    info.min_value = meta.min;
    info.max_value = meta.max;
    info.default_value = meta.default;
    clap_plugin.copy_name(&info.name, std.mem.span(meta.name));
    clap_plugin.copy_path(&info.module, entry.module);
    return true;
}

fn params_get_value(plugin: *const clap_plugin.clap_plugin_t, param_id: u32, value: *f64) callconv(.c) bool {
    const synth = clap_plugin.get_synth(plugin) orelse return false;
    const named = param.numbered(param_id) orelse return false;
    const state = if (synth.engine) |engine| engine.layer_state(named.layer) else plugin_state(synth, named.layer);
    // The host's main thread: not the audio thread's way of reading (#533).
    value.* = state.latest_value(@intFromEnum(named.id));
    return true;
}

/// The parameters of a layer the plugin keeps while no engine runs.
fn plugin_state(synth: *clap_plugin.SynthPlugin, layer: usize) *param.ParamState {
    return if (layer == 0) &synth.param_state else &synth.layer_params[layer - 1];
}

fn params_value_to_text(_: *const clap_plugin.clap_plugin_t, param_id: u32, value: f64, buf: [*]u8, capacity: u32) callconv(.c) bool {
    if (capacity == 0) return false;

    // Find param in table by ID
    const meta = find_meta_by_id(param_id) orelse return false;
    const unit = std.mem.span(meta.unit);

    // Format value with unit
    const cap: usize = @intCast(capacity);
    if (unit.len > 0) {
        const result = std.fmt.bufPrint(buf[0..cap], "{d:.2} {s}", .{ value, unit }) catch return false;
        // Null-terminate
        if (result.len < cap) {
            buf[result.len] = 0;
        }
    } else {
        // Stepped params: show integer
        if (meta.flags & CLAP_PARAM_IS_STEPPED != 0) {
            const int_val: i32 = @intFromFloat(@round(value));
            const result = std.fmt.bufPrint(buf[0..cap], "{d}", .{int_val}) catch return false;
            if (result.len < cap) {
                buf[result.len] = 0;
            }
        } else {
            const result = std.fmt.bufPrint(buf[0..cap], "{d:.2}", .{value}) catch return false;
            if (result.len < cap) {
                buf[result.len] = 0;
            }
        }
    }
    return true;
}

fn params_text_to_value(_: *const clap_plugin.clap_plugin_t, param_id: u32, text: [*:0]const u8, value: *f64) callconv(.c) bool {
    _ = find_meta_by_id(param_id) orelse return false;
    const text_span = std.mem.span(text);

    // Strip trailing unit suffix if present (e.g. "440 Hz" → "440")
    var num_end: usize = text_span.len;
    // Find end of numeric part (digits, '.', '-', '+')
    for (text_span, 0..) |c, i| {
        if (c != '-' and c != '+' and c != '.' and !std.ascii.isDigit(c)) {
            num_end = i;
            break;
        }
    }

    // Trim trailing whitespace from number part
    while (num_end > 0 and text_span[num_end - 1] == ' ') num_end -= 1;

    if (num_end == 0) return false;
    value.* = std.fmt.parseFloat(f64, text_span[0..num_end]) catch return false;
    return true;
}

fn params_flush(plugin: *const clap_plugin.clap_plugin_t, in_events_opaque: *const anyopaque, out_events_opaque: *const anyopaque) callconv(.c) void {
    const synth = clap_plugin.get_synth(plugin) orelse return;
    const in_events: *const clap_process.clap_input_events_t = @ptrCast(@alignCast(in_events_opaque));
    const out_events: *const clap_process.clap_output_events_t = @ptrCast(@alignCast(out_events_opaque));
    const n = in_events.size(in_events);
    for (0..n) |i| {
        if (in_events.get(in_events, @intCast(i))) |hdr| {
            if (hdr.space_id != clap_process.CLAP_CORE_EVENT_SPACE_ID) continue;
            if (hdr.type != clap_process.CLAP_EVENT_PARAM_VALUE) continue;

            const pv: *const clap_process.clap_event_param_value_t = @ptrCast(@alignCast(hdr));
            const named = param.numbered(pv.param_id) orelse continue;
            synth.host_view.host_set(pv.param_id, pv.value);
            synth.window_io.host_set(pv.param_id, pv.value);
            if (synth.engine) |engine| {
                // Active: this is the audio thread (CLAP: flush runs there
                // while the plugin is active). The audio thread's way, which
                // never waits; it took the lock of the UI and copied the whole
                // state for each event (#537).
                engine.set_param_rt_of(engine.part_at(named.layer), @intFromEnum(named.id), pv.value);
            } else {
                plugin_state(synth, named.layer).set_param(named.id, pv.value);
            }
        }
    }
    // What changed beside the host goes out (#524). While the plugin is
    // active this is the audio thread: it takes what other threads
    // published, as a block would, and compares.
    // The gestures of the window around them, as in process (#524 AC-2).
    // (Flush and process are never called at once: one thread at a time.)
    synth.window_io.push_gesture_begins(out_events);
    if (synth.engine) |engine| {
        engine.publish_params();
        engine.take_published_params();
        _ = synth.host_view.report(EngineValues{ .engine = engine }, out_events);
    } else {
        _ = synth.host_view.report(PluginValues{ .synth = synth }, out_events);
    }
    synth.window_io.push_gesture_ends(out_events);
}

// ── Helpers ─────────────────────────────────────────────────────

fn find_meta_by_id(param_id: u32) ?*const ParamMeta {
    for (&exported) |*entry| {
        if (number_of(entry.*) == param_id) return &entry.meta;
    }
    return null;
}

// ── Tests ───────────────────────────────────────────────────────

fn make_dummy_plugin() clap_plugin.clap_plugin_t {
    return .{
        .desc = &clap_plugin.plugin_descriptor,
        .plugin_data = null,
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
    };
}

test "every parameter the host sees is part of the saved state" {
    const clap_state = @import("clap_state.zig");
    for (exported) |entry| {
        // Layer A's twenty are in the preset as well; every parameter of
        // every layer is in the whole state of its layer.
        if (entry.layer == 0 and entry.meta.id != .layer_on and entry.meta.id != .layer_level and entry.meta.id != .master_pan and entry.meta.id != .layer_output) {
            std.testing.expect(clap_state.saves_param(entry.meta.id)) catch |err| {
                std.debug.print("exported parameter {s} is not saved with the preset\n", .{@tagName(entry.meta.id)});
                return err;
            };
        }
        try std.testing.expect(clap_state.whole_state_holds(entry.meta.id));
    }
}

test "AC-1: count is the twenty of layer A, and each layer's own, and the engine's (WP-499, #526, #537)" {
    const p = make_dummy_plugin();
    // 20 + 4 for layer A, 19 + 4 for each of B to D (no master volume),
    // the output stage last.
    try std.testing.expectEqual(@as(u32, 94), ext_params.count.?(&p));
    var info: clap_param_info_t = undefined;
    try std.testing.expect(ext_params.get_info.?(&p, 93, &info));
    try std.testing.expectEqual(@as(u32, @intFromEnum(param.ParamID.output_stage)), info.id);
    try std.testing.expectEqualStrings("Output Stage", std.mem.sliceTo(&info.name, 0));
    try std.testing.expectEqual(@as(f64, 0.0), info.default_value);
}

test "the host sees every layer under its numbers and paths, layer A as it was (WP-499)" {
    const p = make_dummy_plugin();
    var info: clap_param_info_t = undefined;
    var seen = std.AutoHashMap(u32, void).init(std.testing.allocator);
    defer seen.deinit();
    for (0..EXPORTED_PARAM_COUNT) |i| {
        try std.testing.expect(ext_params.get_info.?(&p, @intCast(i), &info));
        // Every number is one the engine takes, and no number twice.
        const named = param.numbered(info.id) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!seen.contains(info.id));
        try seen.put(info.id, {});
        const defaults = param.ParamSnapshot.init_defaults_of(named.layer);
        try std.testing.expectEqual(defaults.values[@intFromEnum(named.id)], info.default_value);
        if (i < LAYER_A_TABLE_COUNT) {
            const id = param_table[i].id;
            // As they were when the first projects were made: the quality, and it alone, under another number than the engine's.
            try std.testing.expectEqual(if (id == .quality_tier) 100 else @as(u32, @intFromEnum(id)), info.id);
            try std.testing.expectEqual(param.host_number_of(0, id), info.id);
        }
    }
    // The cutoff of layer C.
    var found = false;
    for (0..EXPORTED_PARAM_COUNT) |i| {
        _ = ext_params.get_info.?(&p, @intCast(i), &info);
        if (info.id == param.number_of(2, .filter_cutoff)) {
            try std.testing.expectEqualStrings("Layer C/Filter", std.mem.sliceTo(&info.module, 0));
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "AC-2: get_info for Filter Cutoff" {
    const p = make_dummy_plugin();
    var info: clap_param_info_t = undefined;
    // Cutoff is index 10 in param_table (after 5 osc1 + 5 osc2)
    try std.testing.expect(ext_params.get_info.?(&p, 10, &info));
    try std.testing.expectEqual(@as(u32, @intFromEnum(param.ParamID.filter_cutoff)), info.id);
    try std.testing.expectEqual(@as(f64, 20.0), info.min_value);
    try std.testing.expectEqual(@as(f64, 20000.0), info.max_value);
    try std.testing.expectEqual(@as(f64, 1000.0), info.default_value);
    try std.testing.expectEqual(CLAP_PARAM_IS_AUTOMATABLE, info.flags);
    try std.testing.expectEqualStrings("Cutoff", std.mem.sliceTo(&info.name, 0));
    try std.testing.expectEqualStrings("Filter", std.mem.sliceTo(&info.module, 0));
}

test "AC-2: get_info for Filter Resonance" {
    const p = make_dummy_plugin();
    var info: clap_param_info_t = undefined;
    // Resonance is index 11 in param_table
    try std.testing.expect(ext_params.get_info.?(&p, 11, &info));
    try std.testing.expectEqual(@as(u32, @intFromEnum(param.ParamID.filter_resonance)), info.id);
    try std.testing.expectEqual(@as(f64, 0.0), info.min_value);
    try std.testing.expectEqual(@as(f64, 1.0), info.max_value);
}

test "AC-2: get_info for Master Volume" {
    const p = make_dummy_plugin();
    var info: clap_param_info_t = undefined;
    // Volume is index 17 in param_table
    try std.testing.expect(ext_params.get_info.?(&p, 17, &info));
    try std.testing.expectEqual(@as(u32, @intFromEnum(param.ParamID.master_volume)), info.id);
    try std.testing.expectEqual(@as(f64, 0.0), info.min_value);
    // Up to 12 dB above unity: a voice leaves that much room (engine.MASTER_VOLUME_MAX).
    try std.testing.expectEqual(@as(f64, 4.0), info.max_value);
    try std.testing.expectEqual(@as(f64, 1.0), info.default_value);
    try std.testing.expectEqualStrings("Volume", std.mem.sliceTo(&info.name, 0));
    try std.testing.expectEqualStrings("Master", std.mem.sliceTo(&info.module, 0));
}

test "AC-3: all 20 params have correct defaults matching param.zig" {
    const p = make_dummy_plugin();
    const defaults = param.ParamSnapshot.init_defaults();
    var info: clap_param_info_t = undefined;

    for (0..LAYER_A_TABLE_COUNT) |i| {
        const idx: u32 = @intCast(i);
        try std.testing.expect(ext_params.get_info.?(&p, idx, &info));
        const param_idx = @intFromEnum(param_table[i].id);
        try std.testing.expectEqual(defaults.values[param_idx], info.default_value);
    }
}

test "the host sees each parameter as the engine's spec says: stepped where it is whole (#539 A20)" {
    for (exported) |e| {
        const s = param.spec(e.meta.id);
        errdefer std.debug.print("{s}{s}\n", .{ e.module, std.mem.span(e.meta.name) });
        try std.testing.expectEqual(s.min, e.meta.min);
        try std.testing.expectEqual(s.max, e.meta.max);
        try std.testing.expectEqual(s.whole, e.meta.flags & CLAP_PARAM_IS_STEPPED != 0);
    }
    // The oscillator engines reach all sixteen, not the six waveforms only.
    try std.testing.expectEqual(@as(f64, 15.0), param.spec(.osc1_engine).max);
}

test "AC-3: value_to_text formats with units" {
    const p = make_dummy_plugin();
    var buf: [64]u8 = undefined;

    // Cutoff (Hz)
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    try std.testing.expect(ext_params.value_to_text.?(&p, cutoff_id, 440.0, &buf, 64));
    try std.testing.expectEqualStrings("440.00 Hz", std.mem.sliceTo(&buf, 0));

    // Attack (s)
    const attack_id = @intFromEnum(param.ParamID.env_attack);
    try std.testing.expect(ext_params.value_to_text.?(&p, attack_id, 0.01, &buf, 64));
    try std.testing.expectEqualStrings("0.01 s", std.mem.sliceTo(&buf, 0));

    // Detune (ct)
    const detune_id = @intFromEnum(param.ParamID.osc1_detune);
    try std.testing.expect(ext_params.value_to_text.?(&p, detune_id, -12.5, &buf, 64));
    try std.testing.expectEqualStrings("-12.50 ct", std.mem.sliceTo(&buf, 0));
}

test "AC-3: value_to_text stepped shows integer" {
    const p = make_dummy_plugin();
    var buf: [64]u8 = undefined;

    // Engine (stepped, no unit)
    const wf_id = @intFromEnum(param.ParamID.osc1_engine);
    try std.testing.expect(ext_params.value_to_text.?(&p, wf_id, 3.0, &buf, 64));
    try std.testing.expectEqualStrings("3", std.mem.sliceTo(&buf, 0));
}

test "AC-3: value_to_text continuous without unit" {
    const p = make_dummy_plugin();
    var buf: [64]u8 = undefined;

    // Level (continuous, no unit)
    const level_id = @intFromEnum(param.ParamID.osc1_level);
    try std.testing.expect(ext_params.value_to_text.?(&p, level_id, 0.75, &buf, 64));
    try std.testing.expectEqualStrings("0.75", std.mem.sliceTo(&buf, 0));
}

test "AC-N1: get_info with invalid index returns false" {
    const p = make_dummy_plugin();
    var info: clap_param_info_t = undefined;
    // The first index past the parameters of every layer (WP-499: 20 was
    // the first before, it is layer A's on/off now).
    try std.testing.expect(ext_params.get_info.?(&p, EXPORTED_PARAM_COUNT - 1, &info));
    try std.testing.expect(!ext_params.get_info.?(&p, EXPORTED_PARAM_COUNT, &info));
    try std.testing.expect(!ext_params.get_info.?(&p, 0xFFFFFFFF, &info));
}

test "AC-N2: get_value without engine returns false" {
    const p = make_dummy_plugin(); // plugin_data = null
    var value: f64 = undefined;
    try std.testing.expect(!ext_params.get_value.?(&p, 0, &value));
}

test "get_value without active engine uses plugin fallback state" {
    var synth = clap_plugin.SynthPlugin{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = undefined,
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
        .host = undefined,
        .engine = null,
        .sample_rate = 44100.0,
        .is_processing = false,
    };
    synth.plugin.plugin_data = @ptrCast(&synth);
    synth.init_params();

    var value: f64 = undefined;
    const volume_id = @intFromEnum(param.ParamID.master_volume);
    try std.testing.expect(ext_params.get_value.?(&synth.plugin, volume_id, &value));
    try std.testing.expectEqual(@as(f64, 1.0), value);
}

test "text_to_value parses numeric strings" {
    const p = make_dummy_plugin();
    var value: f64 = undefined;

    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    try std.testing.expect(ext_params.text_to_value.?(&p, cutoff_id, "440", &value));
    try std.testing.expectApproxEqAbs(@as(f64, 440.0), value, 0.001);

    try std.testing.expect(ext_params.text_to_value.?(&p, cutoff_id, "440 Hz", &value));
    try std.testing.expectApproxEqAbs(@as(f64, 440.0), value, 0.001);

    try std.testing.expect(ext_params.text_to_value.?(&p, cutoff_id, "440.5", &value));
    try std.testing.expectApproxEqAbs(@as(f64, 440.5), value, 0.001);
}

test "text_to_value rejects non-numeric" {
    const p = make_dummy_plugin();
    var value: f64 = undefined;
    const cutoff_id = @intFromEnum(param.ParamID.filter_cutoff);
    try std.testing.expect(!ext_params.text_to_value.?(&p, cutoff_id, "abc", &value));
}

/// Output events that take every event and keep none: a host's queue, for
/// the tests that look at what the plugin took in (flush reports to it, #524).
fn discard_event(_: *const clap_process.clap_output_events_t, _: *const clap_process.clap_event_header_t) callconv(.c) bool {
    return true;
}
const discarding_out_events = clap_process.clap_output_events_t{ .ctx = null, .try_push = discard_event };

test "params: every exported parameter is found by its number, and nothing else (#524)" {
    for (exported, 0..) |entry, i| try std.testing.expectEqual(@as(?usize, i), index_of(number_of(entry)));
    try std.testing.expectEqual(@as(?usize, null), index_of(@intCast(MAX_NUMBER + 1)));
    try std.testing.expectEqual(@as(?usize, null), index_of(999_999));
}

test "text_to_value rejects unknown param_id" {
    const p = make_dummy_plugin();
    var value: f64 = undefined;
    try std.testing.expect(!ext_params.text_to_value.?(&p, 9999, "440", &value));
}

test "value_to_text rejects unknown param_id" {
    const p = make_dummy_plugin();
    var buf: [64]u8 = undefined;
    try std.testing.expect(!ext_params.value_to_text.?(&p, 9999, 1.0, &buf, 64));
}

test "value_to_text rejects zero capacity" {
    const p = make_dummy_plugin();
    var buf: [1]u8 = undefined;
    try std.testing.expect(!ext_params.value_to_text.?(&p, 0, 1.0, &buf, 0));
}

test "flush updates fallback state without active engine" {
    var synth = clap_plugin.SynthPlugin{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = undefined,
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
        .host = undefined,
        .engine = null,
        .sample_rate = 44100.0,
        .is_processing = false,
    };
    synth.plugin.plugin_data = @ptrCast(&synth);
    synth.init_params();

    var event = clap_process.clap_event_param_value_t{
        .header = .{
            .size = @sizeOf(clap_process.clap_event_param_value_t),
            .time = 0,
            .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
            .type = clap_process.CLAP_EVENT_PARAM_VALUE,
            .flags = 0,
        },
        .param_id = @intFromEnum(param.ParamID.filter_cutoff),
        .cookie = null,
        .note_id = -1,
        .port_index = -1,
        .channel = -1,
        .key = -1,
        .value = 4321.0,
    };
    const headers = [_]*const clap_process.clap_event_header_t{&event.header};
    const MockEvents = struct {
        headers: []const *const clap_process.clap_event_header_t,

        fn size_fn(evts: *const clap_process.clap_input_events_t) callconv(.c) u32 {
            const self: *const @This() = @ptrCast(@alignCast(evts.ctx.?));
            return @intCast(self.headers.len);
        }

        fn get_fn(evts: *const clap_process.clap_input_events_t, idx: u32) callconv(.c) ?*const clap_process.clap_event_header_t {
            const self: *const @This() = @ptrCast(@alignCast(evts.ctx.?));
            if (idx >= self.headers.len) return null;
            return self.headers[idx];
        }
    };
    var mock = MockEvents{ .headers = &headers };
    const in_events = clap_process.clap_input_events_t{
        .ctx = @ptrCast(&mock),
        .size = MockEvents.size_fn,
        .get = MockEvents.get_fn,
    };

    ext_params.flush.?(&synth.plugin, @ptrCast(&in_events), @ptrCast(&discarding_out_events));

    var value: f64 = undefined;
    try std.testing.expect(ext_params.get_value.?(&synth.plugin, @intFromEnum(param.ParamID.filter_cutoff), &value));
    try std.testing.expectEqual(@as(f64, 4321.0), value);
}

test "flush updates active engine state too" {
    var synth = clap_plugin.SynthPlugin{
        .plugin = .{
            .desc = &clap_plugin.plugin_descriptor,
            .plugin_data = undefined,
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
        .host = undefined,
        .engine = try @import("../engine/engine.zig").Engine.create(std.testing.allocator, 44100.0),
        .sample_rate = 44100.0,
        .is_processing = false,
    };
    defer synth.engine.?.destroy(std.testing.allocator);
    synth.plugin.plugin_data = @ptrCast(&synth);
    synth.init_params();

    var event = clap_process.clap_event_param_value_t{
        .header = .{
            .size = @sizeOf(clap_process.clap_event_param_value_t),
            .time = 0,
            .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
            .type = clap_process.CLAP_EVENT_PARAM_VALUE,
            .flags = 0,
        },
        .param_id = @intFromEnum(param.ParamID.master_volume),
        .cookie = null,
        .note_id = -1,
        .port_index = -1,
        .channel = -1,
        .key = -1,
        .value = 0.75,
    };
    const headers = [_]*const clap_process.clap_event_header_t{&event.header};
    const MockEvents = struct {
        headers: []const *const clap_process.clap_event_header_t,

        fn size_fn(evts: *const clap_process.clap_input_events_t) callconv(.c) u32 {
            const self: *const @This() = @ptrCast(@alignCast(evts.ctx.?));
            return @intCast(self.headers.len);
        }

        fn get_fn(evts: *const clap_process.clap_input_events_t, idx: u32) callconv(.c) ?*const clap_process.clap_event_header_t {
            const self: *const @This() = @ptrCast(@alignCast(evts.ctx.?));
            if (idx >= self.headers.len) return null;
            return self.headers[idx];
        }
    };
    var mock = MockEvents{ .headers = &headers };
    const in_events = clap_process.clap_input_events_t{
        .ctx = @ptrCast(&mock),
        .size = MockEvents.size_fn,
        .get = MockEvents.get_fn,
    };

    ext_params.flush.?(&synth.plugin, @ptrCast(&in_events), @ptrCast(&discarding_out_events));

    var value: f64 = undefined;
    try std.testing.expect(ext_params.get_value.?(&synth.plugin, @intFromEnum(param.ParamID.master_volume), &value));
    try std.testing.expectEqual(@as(f64, 0.75), value);
    const snap = synth.engine.?.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 0.75), snap.values[@intFromEnum(param.ParamID.master_volume)]);
}

test "no module path of a parameter ends or begins with a slash (clap-validator 0.4.1, #524)" {
    // CLAP: the module is a path like "Layer B/Filter", '/' between its
    // parts. Every module ended in one ("Osc 1/"), and clap-validator
    // refused the parameters: twelve of its tests failed on it, among them
    // every one of state and params.
    for (exported) |e| {
        errdefer std.debug.print("module '{s}' of {s}\n", .{ e.module, std.mem.span(e.meta.name) });
        try std.testing.expect(e.module.len > 0);
        try std.testing.expect(e.module[e.module.len - 1] != '/');
        try std.testing.expect(e.module[0] != '/');
        try std.testing.expect(std.mem.indexOf(u8, e.module, "//") == null);
    }
}
