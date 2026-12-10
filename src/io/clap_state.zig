const std = @import("std");
const builtin = @import("builtin");
const clap_plugin = @import("clap_plugin.zig");
const param = @import("../engine/param.zig");
const Engine = @import("../engine/engine.zig").Engine;
const flatbuf = @import("flatbuf.zig");
const preset_migration = @import("../engine/preset_migration.zig");
const preset_format = @import("../presets/format.zig");
const scenes_mod = @import("../engine/scenes.zig");
const mod_shapes = @import("../engine/mod_shapes.zig");
const seq_patterns = @import("../engine/seq_patterns.zig");
const sample_paths = @import("../engine/sample_paths.zig");
const state_tail = @import("../engine/state_tail.zig");
const microtuning = @import("../engine/microtuning.zig");

// ── CLAP State Save/Load (WP-083) ───────────────────────────────
// Preset serialization via CLAP streams using FlatBuffers (WP-069).
// Save: ParamState → PresetSchema → serialize → stream.write
// Load: stream.read → deserialize → migrate → set_param
// ZERO heap — uses stack-allocated buffers.

// ── Extension ID ────────────────────────────────────────────────

pub const CLAP_EXT_STATE: [*:0]const u8 = "clap.state";

// ── Stream C-Types ──────────────────────────────────────────────

pub const clap_ostream_t = extern struct {
    ctx: ?*anyopaque,
    write: *const fn (*const clap_ostream_t, *const anyopaque, u64) callconv(.c) i64,
};

pub const clap_istream_t = extern struct {
    ctx: ?*anyopaque,
    read: *const fn (*const clap_istream_t, *anyopaque, u64) callconv(.c) i64,
};

// ── State Extension ─────────────────────────────────────────────

pub const clap_plugin_state_t = extern struct {
    save: *const fn (*const clap_plugin.clap_plugin_t, *const clap_ostream_t) callconv(.c) bool,
    load: *const fn (*const clap_plugin.clap_plugin_t, *const clap_istream_t) callconv(.c) bool,
};

pub const ext_state = clap_plugin_state_t{
    .save = state_save,
    .load = state_load,
};

const exact_param_ids = [_]param.ParamID{
    .osc1_engine,
    .osc1_detune,
    .osc1_octave,
    .osc1_level,
    .osc1_pan,
    .osc2_engine,
    .osc2_detune,
    .osc2_octave,
    .osc2_level,
    .osc2_pan,
    .filter_cutoff,
    .filter_resonance,
    .filter_type,
    .env_attack,
    .env_decay,
    .env_sustain,
    .env_release,
    .master_volume,
    .quality_tier, // a build before wrote the host's number 100 here, 0 to 3 (param.quality_kept)
    // Appended later. New entries go to the end: a state holds the values in
    // this order and says how many it holds.
    .filter_bypass,
    // The plugin's output stage (#526): the host user's choice, kept with
    // the project. A state without it loads it off.
    .output_stage,
};
const exact_param_store_layer: usize = 3;
const exact_param_magic: u8 = 0xEE;
const exact_param_word_count: u8 = exact_param_ids.len * 2;
/// The number of parameters the first states of this format hold. A state
/// with fewer is not one of this format; one with fewer than there are today
/// was written by an older build and loads what it lacks at the default.
const first_exact_param_count: usize = 19;

/// Whether the saved state holds this parameter. Every parameter the plugin
/// exports to the host has to be one of them, or a project loses it when it
/// is saved and opened again.
/// Whether the whole state of a layer holds the parameter (WP-499).
pub fn whole_state_holds(id: param.ParamID) bool {
    for (whole_state_ids) |stored| {
        if (stored == @intFromEnum(id)) return true;
    }
    return false;
}

pub fn saves_param(id: param.ParamID) bool {
    for (exact_param_ids) |stored| {
        if (stored == id) return true;
    }
    return false;
}

// ── The whole state ─────────────────────────────────────────────
// The preset above holds twenty parameters. A project saved in a host lost
// everything else when it was opened again: the FX chain, the LFOs, the
// modulation matrix, the arpeggiator, the wavetable position, the user's
// wavetable. After the preset the state now holds every parameter the engine
// reports to its UI, each with its number, so that a state written by an
// older or a newer build loads what the two have in common.
//
//   "WSF1"  u32 count  count x { u16 id, f64 value }   (little endian)
//
// A build that does not know this reads the preset and stops there.

const whole_magic = [4]u8{ 'W', 'S', 'F', '1' };
const whole_entry_size: usize = 10;

/// Numbers of all parameters of the state: the named ones, then the raw
/// blocks (param.RAW_STATE_RANGES), as the engine reports them to the UI.
const whole_state_ids = blk: {
    @setEvalBranchQuota(100_000);
    const fields = std.meta.fields(param.ParamID);
    var count: usize = fields.len;
    for (param.RAW_STATE_RANGES) |range| count += range[1];
    var ids: [count]u16 = undefined;
    var n: usize = 0;
    for (fields) |field| {
        ids[n] = field.value;
        n += 1;
    }
    for (param.RAW_STATE_RANGES) |range| {
        for (0..range[1]) |k| {
            ids[n] = range[0] + k;
            n += 1;
        }
    }
    break :blk ids;
};
const whole_state_size: usize = whole_magic.len + 4 + whole_state_ids.len * whole_entry_size;
/// Room for a state from a build with more parameters than this one.
const whole_state_room: usize = 8 + param.PARAM_COUNT * whole_entry_size;

// Layers B to D follow the whole state of layer A (WP-499), each as
//
//   "WSL1"  u8 layer  <a whole state as above, of what is not the default>
//
// A layer that is not used is 13 bytes. A build without layers reads layer
// A's and stops there; loading defines all of a layer, so what its block
// does not hold is the default.
const layer_magic = [4]u8{ 'W', 'S', 'L', '1' };
const layer_block_size: usize = layer_magic.len + 1 + whole_state_size;
const layers_size: usize = (param.LAYER_COUNT - 1) * layer_block_size;
const layers_room: usize = (param.LAYER_COUNT - 1) * (layer_magic.len + 1 + whole_state_room);

/// How long the whole state at the start of `bytes` is, if it is one.
fn whole_state_length(bytes: []const u8) ?usize {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], &whole_magic)) return null;
    const count: usize = std.mem.readInt(u32, bytes[4..8], .little);
    if (count > param.PARAM_COUNT or bytes.len < 8 + count * whole_entry_size) return null;
    return 8 + count * whole_entry_size;
}

/// Returns how many bytes the layers took.
fn write_layers(states: [param.LAYER_COUNT]*param.ParamState, out: *[layers_size]u8) usize {
    var at: usize = 0;
    for (1..param.LAYER_COUNT) |layer| {
        var copy: param.ParamSnapshot = undefined;
        states[layer].copy_latest(&copy);
        const snap = &copy;
        const defaults = param.ParamSnapshot.init_defaults_of(layer);
        @memcpy(out[at..][0..4], &layer_magic);
        out[at + 4] = @intCast(layer);
        const whole = at + 5;
        @memcpy(out[whole..][0..4], &whole_magic);
        var count: usize = 0;
        for (whole_state_ids) |id| {
            const value = snap.values[id];
            if (@as(u64, @bitCast(value)) == @as(u64, @bitCast(defaults.values[id]))) continue;
            const entry = out[whole + 8 + count * whole_entry_size ..][0..whole_entry_size];
            std.mem.writeInt(u16, entry[0..2], id, .little);
            std.mem.writeInt(u64, entry[2..10], @bitCast(value), .little);
            count += 1;
        }
        std.mem.writeInt(u32, out[whole + 4 ..][0..4], @intCast(count), .little);
        at = whole + 8 + count * whole_entry_size;
    }
    return at;
}

/// The layers B to D behind layer A's whole state, into each list of
/// states (the plugin's and its engine's). A layer the bytes do not hold
/// (a build wrote them that had no layers) gets its defaults. Returns how
/// many bytes the layers took.
fn read_layers(targets: []const [param.LAYER_COUNT]*param.ParamState, bytes: []const u8, known: *const [param.ADDED_LATER.len]bool) usize {
    var found = [_]bool{false} ** param.LAYER_COUNT;
    var at: usize = 0;
    while (bytes.len - at >= layer_magic.len + 1 and std.mem.eql(u8, bytes[at..][0..4], &layer_magic)) {
        const layer: usize = bytes[at + 4];
        const block = bytes[at + 5 ..];
        const length = whole_state_length(block) orelse break;
        if (layer >= 1 and layer < param.LAYER_COUNT) {
            for (targets) |states| _ = read_whole_state(states[layer], block, known);
            found[layer] = true;
        }
        at += 5 + length;
    }
    for (1..param.LAYER_COUNT) |layer| {
        if (found[layer]) continue;
        for (targets) |states| all_to_defaults(states[layer], known);
    }
    return at;
}

// The scenes of layers B to D follow their parameters (WP-499; layer A's
// are in the preset), each layer that has a scene saved as
//
//   "WSS1"  u8 layer  4 x { u8 saved, 56 x f64 value }
//
// A layer without one is not written; loading defines all of it, so its
// scenes are cleared.
const scene_magic = [4]u8{ 'W', 'S', 'S', '1' };
const scene_entry_size: usize = 1 + scenes_mod.BATCH_COUNT * 8;
const scene_block_size: usize = scene_magic.len + 1 + 4 * scene_entry_size;
const scenes_size: usize = (param.LAYER_COUNT - 1) * scene_block_size;

/// Returns how many bytes the scenes took.
fn write_layer_scenes(managers: [param.LAYER_COUNT]*scenes_mod.SceneManager, out: *[scenes_size]u8) usize {
    var at: usize = 0;
    for (1..param.LAYER_COUNT) |layer| {
        const sm = managers[layer];
        if (std.mem.indexOfScalar(bool, &sm.saved, true) == null) continue;
        const block = out[at..][0..scene_block_size];
        @memcpy(block[0..4], &scene_magic);
        block[4] = @intCast(layer);
        for (0..4) |idx| {
            const entry = block[5 + idx * scene_entry_size ..][0..scene_entry_size];
            entry[0] = @intFromBool(sm.saved[idx]);
            for (sm.scenes[idx].values, 0..) |value, k| {
                std.mem.writeInt(u64, entry[1 + k * 8 ..][0..8], @bitCast(value), .little);
            }
        }
        at += scene_block_size;
    }
    return at;
}

/// Returns how many bytes the scenes took.
fn read_layer_scenes(managers: [param.LAYER_COUNT]*scenes_mod.SceneManager, bytes: []const u8) usize {
    var found = [_]bool{false} ** param.LAYER_COUNT;
    var at: usize = 0;
    while (bytes.len - at >= scene_block_size and std.mem.eql(u8, bytes[at..][0..4], &scene_magic)) : (at += scene_block_size) {
        const layer: usize = bytes[at + 4];
        if (layer < 1 or layer >= param.LAYER_COUNT) continue;
        const sm = managers[layer];
        for (0..4) |idx| {
            const entry = bytes[at + 5 + idx * scene_entry_size ..][0..scene_entry_size];
            sm.saved[idx] = entry[0] != 0;
            sm.scenes[idx].active = sm.saved[idx];
            for (&sm.scenes[idx].values, 0..) |*value, k| {
                value.* = @bitCast(std.mem.readInt(u64, entry[1 + k * 8 ..][0..8], .little));
            }
        }
        found[layer] = true;
    }
    for (1..param.LAYER_COUNT) |layer| {
        if (found[layer]) continue;
        managers[layer].scenes = .{scenes_mod.Scene{}} ** 4;
        managers[layer].saved = .{false} ** 4;
    }
    return at;
}

/// The shapes of the MSEGs follow the scenes (#540, mod_shapes.write_shapes):
/// the engine's while it runs, the plugin's otherwise.
fn write_mod_shapes(synth: *clap_plugin.SynthPlugin, out: []u8) usize {
    // With an engine the tail is the engine's, written where every state
    // writes it (state_tail.zig); without one, the plugin's copies in the
    // same order.
    if (synth.engine) |engine| return state_tail.write(engine, out);
    const shapes = mod_shapes.write_shapes(&synth.mod_shapes_backup, out);
    const rest = out[shapes..];
    const patterns = seq_patterns.write_patterns(&synth.seq_patterns_backup, rest);
    // The files of the sample engines (#530), then the tuning (#535).
    const paths = sample_paths.write_paths(&synth.sample_paths_backup, rest[patterns..]);
    return shapes + patterns + paths + microtuning.write_definition(&synth.tuning_backup, rest[patterns + paths ..]);
}

/// A state without them (an older one) loads the default shapes.
fn read_mod_shapes(synth: *clap_plugin.SynthPlugin, bytes: []const u8) void {
    if (synth.engine) |engine| return state_tail.read(engine, bytes);
    const shapes = mod_shapes.read_shapes(bytes, &synth.mod_shapes_backup);
    // The patterns of the sequencers follow the shapes (an older state has neither).
    const rest = bytes[@min(shapes, bytes.len)..];
    const patterns = seq_patterns.read_patterns(rest, &synth.seq_patterns_backup);
    // The files of the sample engines follow (#530), loaded when the
    // engine comes (plugin_activate); then the tuning (#535), standard
    // tuning where an older state has none.
    const after = rest[@min(patterns, rest.len)..];
    const paths = sample_paths.read_paths(after, &synth.sample_paths_backup);
    _ = microtuning.read_definition(after[@min(paths, after.len)..], &synth.tuning_backup);
}

/// The scenes of every layer: the engine's while it runs.
fn scene_managers_of(synth: *clap_plugin.SynthPlugin) [param.LAYER_COUNT]*scenes_mod.SceneManager {
    if (synth.engine) |engine| return engine.layer_scene_managers();
    var managers: [param.LAYER_COUNT]*scenes_mod.SceneManager = undefined;
    managers[0] = &synth.scene_manager_backup;
    for (1..param.LAYER_COUNT) |layer| managers[layer] = &synth.layer_scenes_backup[layer - 1];
    return managers;
}

fn write_whole_state(snap: *const param.ParamSnapshot, out: *[whole_state_size]u8) void {
    @memcpy(out[0..4], &whole_magic);
    std.mem.writeInt(u32, out[4..8], @intCast(whole_state_ids.len), .little);
    for (whole_state_ids, 0..) |id, i| {
        const entry = out[8 + i * whole_entry_size ..][0..whole_entry_size];
        std.mem.writeInt(u16, entry[0..2], id, .little);
        std.mem.writeInt(u64, entry[2..10], @bitCast(snap.values[id]), .little);
    }
}

/// Which of the parameters added later (param.ADDED_LATER) the build that
/// wrote a state knew: layer A's whole state holds every parameter of its
/// build, so one it holds there was known. A layer block holds only what is
/// not its default, and a parameter missing there is its default if the
/// build knew it, the value of then if not.
fn added_known(layer_a: []const u8) [param.ADDED_LATER.len]bool {
    var known = [_]bool{false} ** param.ADDED_LATER.len;
    const length = whole_state_length(layer_a) orelse return known;
    const count = (length - 8) / whole_entry_size;
    for (0..count) |i| {
        const id = std.mem.readInt(u16, layer_a[8 + i * whole_entry_size ..][0..2], .little);
        for (param.ADDED_LATER, 0..) |added, k| {
            if (id == @intFromEnum(added.id)) known[k] = true;
        }
    }
    return known;
}

/// Set every parameter of the state from a whole state. Returns whether
/// `bytes` is one. `known`: for a layer block, which parameters added later
/// the state's build knew (added_known of its layer A); null for layer A. Loading a state defines all of it: a parameter the state
/// does not hold (a build wrote it that did not have the parameter yet), or
/// holds as something that is no number or no choice of this build (an
/// engine of a later one), gets its default and not what the plugin happens
/// to hold: the same state is the same sound, whatever played before. Numbers this build does not have are left out.
fn read_whole_state(state: *param.ParamState, bytes: []const u8, known: ?*const [param.ADDED_LATER.len]bool) bool {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], &whole_magic)) return false;
    const count: usize = std.mem.readInt(u32, bytes[4..8], .little);
    if (count > param.PARAM_COUNT or bytes.len < 8 + count * whole_entry_size) return false;
    const defaults = param.ParamSnapshot.init_defaults_of(state.layer);
    var value_of: [param.PARAM_COUNT]f64 = undefined;
    var named = [_]bool{false} ** param.PARAM_COUNT;
    for (whole_state_ids) |id| {
        value_of[id] = defaults.values[id];
        named[id] = true;
    }
    var held = [_]bool{false} ** param.PARAM_COUNT;
    for (0..count) |i| {
        const entry = bytes[8 + i * whole_entry_size ..][0..whole_entry_size];
        const id = std.mem.readInt(u16, entry[0..2], .little);
        if (id < param.PARAM_COUNT) held[id] = true;
        const written: f64 = @bitCast(std.mem.readInt(u64, entry[2..10], .little));
        if (id >= param.PARAM_COUNT or !std.math.isFinite(written)) continue;
        const value = param.within_range(id, written) orelse continue;
        value_of[id] = value;
        named[id] = true;
    }
    for (param.ADDED_LATER, 0..) |added, k| {
        const id = @intFromEnum(added.id);
        if (held[id]) continue;
        if (known) |kn| if (kn[k]) continue;
        value_of[id] = added.value;
        named[id] = true;
    }
    const tier, const mode = .{ @intFromEnum(param.ParamID.quality_tier), @intFromEnum(param.ParamID.quality_mode) };
    value_of[tier] = param.quality_kept(value_of[tier], value_of[mode]);
    value_of[mode] = defaults.values[mode];
    var ids: [param.PARAM_COUNT]param.ParamID = undefined;
    var values: [param.PARAM_COUNT]f64 = undefined;
    var taken: usize = 0;
    for (named, 0..) |is_named, id| {
        if (!is_named) continue;
        ids[taken] = @enumFromInt(id);
        values[taken] = value_of[id];
        taken += 1;
    }
    state.set_param_batch(ids[0..taken], values[0..taken]);
    return true;
}

/// Every parameter of the state to its default, for a state that holds
/// none of them (a build before the whole state or before the layers):
/// those added later at the value of then (param.ADDED_LATER), unless the
/// state's build knew them (`known`, from its layer A).
fn all_to_defaults(state: *param.ParamState, known: *const [param.ADDED_LATER.len]bool) void {
    var defaults = param.ParamSnapshot.init_defaults_of(state.layer);
    for (param.ADDED_LATER, known) |added, k| {
        if (!k) defaults.values[@intFromEnum(added.id)] = added.value;
    }
    var ids: [whole_state_ids.len]param.ParamID = undefined;
    var values: [whole_state_ids.len]f64 = undefined;
    for (whole_state_ids, 0..) |id, i| {
        ids[i] = @enumFromInt(id);
        values[i] = defaults.values[id];
    }
    state.set_param_batch(&ids, &values);
}

// ── The whole state as bytes ────────────────────────────────────
//
// One format for the CLAP state and the standalone's preset files (#540):
// the preset part (flatbuf), the whole state of layer A (WSF1), layers B to
// D (WSL1), their scenes (WSS1), then the shapes of the MSEGs and the
// patterns of the sequencers (`Tail`, written by whoever holds them).

/// The most bytes `encode_state` writes.
pub const STATE_SIZE = flatbuf.SERIALIZED_SIZE + whole_state_size + layers_size + scenes_size + mod_shapes.SECTION_MAX + seq_patterns.SECTION_MAX + sample_paths.SECTION_MAX + microtuning.SECTION_MAX;
/// The most bytes `decode_state` reads (another build may hold more parameters).
pub const STATE_ROOM = flatbuf.SERIALIZED_SIZE + whole_state_room + layers_room + scenes_size + mod_shapes.SECTION_MAX + seq_patterns.SECTION_MAX + sample_paths.SECTION_MAX + microtuning.SECTION_MAX;

/// What follows the scenes: the MSEG shapes and the sequencer patterns,
/// from the engine or from the plugin's backup. `write` returns the bytes
/// written; `read` is given what follows the scenes (empty for an older state).
pub const Tail = struct {
    ctx: *anyopaque,
    write: *const fn (*anyopaque, []u8) usize,
    read: *const fn (*anyopaque, []const u8) void,
};

/// The state of the layers (A first), their scenes and `tail` as bytes, in
/// `out`. Null when the preset part cannot be written. Reads the latest
/// values under each state's lock (a copy), so it may run beside the audio thread.
pub fn encode_state(
    states: [param.LAYER_COUNT]*param.ParamState,
    managers: [param.LAYER_COUNT]*scenes_mod.SceneManager,
    tail: ?Tail,
    out: *[STATE_SIZE]u8,
) ?[]const u8 {
    // ParamState → PresetSchema
    var preset = flatbuf.PresetSchema.init();
    var copy: param.ParamSnapshot = undefined;
    states[0].copy_latest(&copy);
    const snap = &copy;
    preset_from_params(&preset, snap);

    // WP-193: the scenes of layer A and the morph position go into the preset part.
    save_scenes_to_preset(&preset, managers[0]);
    preset.morph_x = @floatCast(snap.values[@intFromEnum(param.ParamID.scene_morph_x)]);
    preset.morph_y = @floatCast(snap.values[@intFromEnum(param.ParamID.scene_morph_y)]);
    preset.morph_enable = @floatCast(snap.values[@intFromEnum(param.ParamID.scene_morph_enable)]);

    // The preset, then the whole state, then the layers B to D, their
    // scenes, the shapes and patterns.
    const preset_bytes = flatbuf.serialize(&preset, out[0..flatbuf.SERIALIZED_SIZE]) catch return null;
    if (preset_bytes.len != flatbuf.SERIALIZED_SIZE) return null;
    write_whole_state(snap, out[flatbuf.SERIALIZED_SIZE..][0..whole_state_size]);
    const layers_length = write_layers(states, out[flatbuf.SERIALIZED_SIZE + whole_state_size ..][0..layers_size]);
    const scenes_at = flatbuf.SERIALIZED_SIZE + whole_state_size + layers_length;
    const scenes_length = write_layer_scenes(managers, out[scenes_at..][0..scenes_size]);
    const tail_at = scenes_at + scenes_length;
    const tail_length = if (tail) |t| t.write(t.ctx, out[tail_at..]) else 0;
    return out[0 .. tail_at + tail_length];
}

/// Set `states` (A first), `managers` and `tail` from the bytes of a whole
/// state. False when the bytes are none (then nothing was written). The
/// states should be ones nothing renders from; the caller hands each to
/// its layer whole (`ParamState.replace_with`), and keeps the scene workers
/// still while the managers are written (they read the scenes as they morph).
pub fn decode_state(
    states: [param.LAYER_COUNT]*param.ParamState,
    managers: [param.LAYER_COUNT]*scenes_mod.SceneManager,
    tail: ?Tail,
    bytes: []const u8,
) bool {
    if (bytes.len == 0) return false;
    // The preset part (flatbuf) and what follows it: the whole state, the
    // layers, their scenes. Another build may write a preset part this one
    // cannot read (another size, a newer version); the whole state is read
    // by name and loads what the two have in common, so only a state
    // without one fails then (it failed always, #537). A preset part of
    // another size moved what follows: it starts where the part's own
    // header says.
    const preset_length = @min(flatbuf.part_length(bytes) orelse return false, bytes.len);
    const rest = bytes[preset_length..];
    const preset = read_preset(bytes);
    if (preset == null and whole_state_length(rest) == null) return false;
    // The version the state was written with (before its migration): one
    // from before FORMANT_SCHEMA has the voice's formant filter of then.
    const written: ?u16 = if (flatbuf.deserialize(bytes)) |p| p.version else |_| null;

    const targets = [_][param.LAYER_COUNT]*param.ParamState{states};

    // A state from before the whole state (WSF1) holds the preset alone.
    // Loading a state defines all of it: what such a state does not say is
    // the default, not what the plugin happens to hold.
    const none = [_]bool{false} ** param.ADDED_LATER.len;
    if (rest.len == 0) all_to_defaults(states[0], &none);

    if (preset) |*p| {
        params_from_preset_state(states[0], p);
        load_scenes_from_preset(managers[0], p);
        const morph_ids = [_]param.ParamID{
            .scene_morph_x, .scene_morph_y, .scene_morph_enable,
        };
        const morph_vals = [_]f64{
            @floatCast(p.morph_x),
            @floatCast(p.morph_y),
            @floatCast(p.morph_enable),
        };
        states[0].set_param_batch(&morph_ids, &morph_vals);
    }
    // Last the whole state, where the bytes have one: it holds every
    // parameter, those of the preset among them, at full precision (the
    // preset keeps the morph position in single precision).
    if (rest.len > 0) {
        _ = read_whole_state(states[0], rest, null);
        const known = added_known(rest);
        const after = if (whole_state_length(rest)) |length| rest[length..] else rest[rest.len..];
        const layers_length = read_layers(&targets, after, &known);
        const scenes_length = read_layer_scenes(managers, after[layers_length..]);
        if (tail) |t| t.read(t.ctx, after[layers_length + scenes_length ..]);
    } else {
        _ = read_layers(&targets, bytes[0..0], &none);
        _ = read_layer_scenes(managers, bytes[0..0]);
        if (tail) |t| t.read(t.ctx, bytes[0..0]);
    }
    // A state of an earlier build sounds as it did there: its formant
    // filter keeps its vowel (WP-513). Without a readable preset part the
    // version is unknown and the values are taken as they are.
    if (written) |v| {
        if (v < preset_migration.FORMANT_SCHEMA) for (states) |state| preset_migration.migrate_formant_state(state);
    }
    return true;
}

/// The plugin's shapes and patterns: the engine's while it runs, the backup otherwise.
fn plugin_tail(synth: *clap_plugin.SynthPlugin) Tail {
    return .{ .ctx = synth, .write = struct {
        fn write(ctx: *anyopaque, out: []u8) usize {
            return write_mod_shapes(@ptrCast(@alignCast(ctx)), out);
        }
    }.write, .read = struct {
        fn read(ctx: *anyopaque, bytes: []const u8) void {
            read_mod_shapes(@ptrCast(@alignCast(ctx)), bytes);
        }
    }.read };
}

// ── Save ────────────────────────────────────────────────────────

fn state_save(plugin: *const clap_plugin.clap_plugin_t, stream: *const clap_ostream_t) callconv(.c) bool {
    const synth = clap_plugin.get_synth(plugin) orelse return false;
    // The host's main thread: copies under the locks (#533).
    var buffer: [STATE_SIZE]u8 = undefined;
    const data = encode_state(states_of(synth), scene_managers_of(synth), plugin_tail(synth), &buffer) orelse return false;

    // Write to stream
    var total: usize = 0;
    while (total < data.len) {
        const written = stream.write(stream, @ptrCast(data[total..].ptr), data.len - total);
        if (written <= 0) return false;
        total += @intCast(written);
    }
    return true;
}

// ── Load ────────────────────────────────────────────────────────

fn state_load(plugin: *const clap_plugin.clap_plugin_t, stream: *const clap_istream_t) callconv(.c) bool {
    const synth = clap_plugin.get_synth(plugin) orelse return false;

    // Read from stream
    var buffer: [STATE_ROOM]u8 = undefined;
    var total: usize = 0;
    while (total < buffer.len) {
        const n = stream.read(stream, @ptrCast(buffer[total..].ptr), buffer.len - total);
        if (n < 0) return false;
        if (n == 0) break;
        total += @intCast(n);
    }
    if (total == 0) return false;
    // Nothing is written from bytes that hold no state.
    const preset_length = @min(flatbuf.part_length(buffer[0..total]) orelse return false, total);
    if (read_preset(buffer[0..total]) == null and whole_state_length(buffer[preset_length..total]) == null) return false;

    // The scenes of a running engine are rewritten: their workers stand
    // still meanwhile (they read the scenes as they morph).
    const workers_ran = if (synth.engine) |engine| engine.pause_scene_workers() else false;
    defer if (synth.engine) |engine| engine.resume_scene_workers(workers_ran);

    // Everything goes into the plugin's own states first, which nothing
    // renders from, and each layer of a running engine takes its new state
    // whole, in one version, at the end. Written into the engine's states
    // a value or a few at a time (some forty versions) a block could play
    // the new engine with the old envelope (#537).
    const states = plugin_states(synth);
    if (!decode_state(states, scene_managers_of(synth), plugin_tail(synth), buffer[0..total])) return false;
    if (synth.engine) |engine| {
        for (states, engine.layer_states()) |from, to| to.replace_with(from);
    }
    tellHostValuesChanged(synth);
    return true;
}

// The values after a load are others: the host is told so, on the main
// thread where a load happens (params.h, rescan with VALUES and TEXT), or
// it goes on showing and automating from the old ones. clap-validator 0.4.1
// failed every state-reproducibility test on it: the values changed
// "without a rescan request".
const CLAP_PARAM_RESCAN_VALUES: u32 = 1 << 0;
const CLAP_PARAM_RESCAN_TEXT: u32 = 1 << 1;

fn tellHostValuesChanged(synth: *clap_plugin.SynthPlugin) void {
    const params = synth.host_params orelse return;
    if (params.rescan) |rescan| rescan(synth.host, CLAP_PARAM_RESCAN_VALUES | CLAP_PARAM_RESCAN_TEXT);
}

/// The preset part of a state, migrated to this build, or null where this
/// build cannot read it (another size, a newer version, damaged).
fn read_preset(bytes: []const u8) ?flatbuf.PresetSchema {
    var preset = flatbuf.deserialize(bytes) catch return null;
    preset_migration.migrate(&preset) catch return null;
    return preset;
}

/// The parameters of the plugin's layers while no engine holds them.
fn plugin_states(synth: *clap_plugin.SynthPlugin) [param.LAYER_COUNT]*param.ParamState {
    var states: [param.LAYER_COUNT]*param.ParamState = undefined;
    states[0] = &synth.param_state;
    for (1..param.LAYER_COUNT) |layer| states[layer] = &synth.layer_params[layer - 1];
    return states;
}

/// The layers a state is saved from: the engine's while it runs.
fn states_of(synth: *clap_plugin.SynthPlugin) [param.LAYER_COUNT]*param.ParamState {
    if (synth.engine) |engine| return engine.layer_states();
    return plugin_states(synth);
}

// ── Presets in the plugin (#202) ─────────────────────────────────

/// Whether bytes hold a state this build reads: a CLAP state, or the bare
/// preset part of an `.fb` file.
pub fn holds_state(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const preset_length = @min(flatbuf.part_length(bytes) orelse return false, bytes.len);
    return read_preset(bytes) != null or whole_state_length(bytes[preset_length..]) != null;
}

/// A preset file (version 2 text, or the bytes of an older one) into the
/// plugin, as a state the host loads: into the plugin's own states first,
/// which nothing renders from, then each layer of a running engine takes
/// its new state whole (#537). Returns the values of the file that were not
/// taken as they stand, or null when the bytes hold no preset (then
/// nothing was written).
pub fn load_into_plugin(synth: *clap_plugin.SynthPlugin, bytes: []const u8) ?usize {
    var report = preset_format.Report{};
    const doc: ?*preset_format.Document = if (preset_format.looksLikeJson(bytes))
        preset_format.parse(std.heap.page_allocator, bytes, &report) catch return null
    else if (holds_state(bytes)) null else return null;
    defer if (doc) |d| d.deinit();

    const workers_ran = if (synth.engine) |engine| engine.pause_scene_workers() else false;
    defer if (synth.engine) |engine| engine.resume_scene_workers(workers_ran);
    const states = plugin_states(synth);
    const managers = scene_managers_of(synth);
    const tail = plugin_tail(synth);
    if (doc) |d| {
        preset_format.apply(d, states, managers);
        tail.read(tail.ctx, d.tail);
    } else if (!decode_state(states, managers, tail, bytes)) return null;
    if (synth.engine) |engine| {
        for (states, engine.layer_states()) |from, to| to.replace_with(from);
    }
    return report.count;
}

/// The layers a preset is saved from (the engine's while it runs), their
/// scene managers and the tail: for the plugin's preset library (clap_presets).
pub fn layers_of_plugin(synth: *clap_plugin.SynthPlugin) [param.LAYER_COUNT]*param.ParamState {
    return states_of(synth);
}

pub fn scene_managers_of_plugin(synth: *clap_plugin.SynthPlugin) [param.LAYER_COUNT]*scenes_mod.SceneManager {
    return scene_managers_of(synth);
}

pub fn tail_of_plugin(synth: *clap_plugin.SynthPlugin) Tail {
    return plugin_tail(synth);
}

// ── WP-193: Scene-Daten Roundtrip ──────────────────────────────

fn save_scenes_to_preset(preset: *flatbuf.PresetSchema, scene_mgr: *const scenes_mod.SceneManager) void {
    for (scene_mgr.scenes, 0..) |scene, i| {
        preset.scenes[i].active = if (scene_mgr.saved[i]) 1 else 0;
        // f64 → f32 Konversion (verlustarm weil Morph-Werte in normierten Ranges).
        for (scene.values, 0..) |v, k| {
            preset.scenes[i].values[k] = @floatCast(v);
        }
    }
}

fn load_scenes_from_preset(scene_mgr: *scenes_mod.SceneManager, preset: *const flatbuf.PresetSchema) void {
    for (preset.scenes, 0..) |scene_in, i| {
        const is_active = scene_in.active != 0;
        scene_mgr.saved[i] = is_active;
        scene_mgr.scenes[i].active = is_active;
        // f32 → f64 Konversion (invers zum Save).
        for (scene_in.values, 0..) |v, k| {
            scene_mgr.scenes[i].values[k] = @floatCast(v);
        }
    }
}

// ── Bidirectional Mapping: ParamState ↔ PresetSchema ────────────

fn preset_from_params(preset: *flatbuf.PresetSchema, snap: *const param.ParamSnapshot) void {
    // Master
    preset.master_volume = @floatCast(snap.values[@intFromEnum(param.ParamID.master_volume)]);
    preset.quality_mode = @intFromFloat(std.math.clamp(snap.values[@intFromEnum(param.ParamID.quality_tier)], 0.0, 2.0));

    // Osc 1 → Layer 0
    preset.layers[0].engine_type = @intFromFloat(std.math.clamp(snap.values[@intFromEnum(param.ParamID.osc1_engine)], 0.0, 255.0));
    preset.layers[0].engine_params[0] = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
    preset.layers[0].engine_params[1] = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_octave)]);
    preset.layers[0].engine_param_count = 2;
    preset.layers[0].volume = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_level)]);
    preset.layers[0].pan = @floatCast(snap.values[@intFromEnum(param.ParamID.osc1_pan)]);

    // Osc 2 → Layer 1
    preset.layers[1].engine_type = @intFromFloat(std.math.clamp(snap.values[@intFromEnum(param.ParamID.osc2_engine)], 0.0, 255.0));
    preset.layers[1].engine_params[0] = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_detune)]);
    preset.layers[1].engine_params[1] = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_octave)]);
    preset.layers[1].engine_param_count = 2;
    preset.layers[1].volume = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_level)]);
    preset.layers[1].pan = @floatCast(snap.values[@intFromEnum(param.ParamID.osc2_pan)]);

    // Filter → Layer 0
    preset.layers[0].filter_params[0] = @floatCast(snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    preset.layers[0].filter_params[1] = @floatCast(snap.values[@intFromEnum(param.ParamID.filter_resonance)]);
    preset.layers[0].filter_type = @intFromFloat(std.math.clamp(snap.values[@intFromEnum(param.ParamID.filter_type)], 0.0, 7.0));

    // Envelope → Layer 0
    preset.layers[0].amp_envelope.attack_s = @floatCast(snap.values[@intFromEnum(param.ParamID.env_attack)]);
    preset.layers[0].amp_envelope.decay_s = @floatCast(snap.values[@intFromEnum(param.ParamID.env_decay)]);
    preset.layers[0].amp_envelope.sustain = @floatCast(snap.values[@intFromEnum(param.ParamID.env_sustain)]);
    preset.layers[0].amp_envelope.release_s = @floatCast(snap.values[@intFromEnum(param.ParamID.env_release)]);

    // Store the exported CLAP parameter subset losslessly in a reserved metadata layer.
    // The legacy f32 fields above remain for human-readable preset compatibility.
    encode_exact_params(preset, snap);
}

fn params_from_preset_state(state: *param.ParamState, preset: *const flatbuf.PresetSchema) void {
    state.set_param(.master_volume, preset.master_volume);
    state.set_param(.quality_tier, param.quality_kept(0.0, @floatFromInt(preset.quality_mode)));

    state.set_param(.osc1_engine, @floatFromInt(preset.layers[0].engine_type));
    state.set_param(.osc1_detune, preset.layers[0].engine_params[0]);
    state.set_param(.osc1_octave, preset.layers[0].engine_params[1]);
    state.set_param(.osc1_level, preset.layers[0].volume);
    state.set_param(.osc1_pan, preset.layers[0].pan);

    state.set_param(.osc2_engine, @floatFromInt(preset.layers[1].engine_type));
    state.set_param(.osc2_detune, preset.layers[1].engine_params[0]);
    state.set_param(.osc2_octave, preset.layers[1].engine_params[1]);
    state.set_param(.osc2_level, preset.layers[1].volume);
    state.set_param(.osc2_pan, preset.layers[1].pan);

    state.set_param(.filter_cutoff, preset.layers[0].filter_params[0]);
    state.set_param(.filter_resonance, preset.layers[0].filter_params[1]);
    state.set_param(.filter_type, @floatFromInt(preset.layers[0].filter_type));

    state.set_param(.env_attack, preset.layers[0].amp_envelope.attack_s);
    state.set_param(.env_decay, preset.layers[0].amp_envelope.decay_s);
    state.set_param(.env_sustain, preset.layers[0].amp_envelope.sustain);
    state.set_param(.env_release, preset.layers[0].amp_envelope.release_s);

    _ = decode_exact_params(state, preset);
}

fn encode_exact_params(preset: *flatbuf.PresetSchema, snap: *const param.ParamSnapshot) void {
    const layer = &preset.layers[exact_param_store_layer];
    layer.engine_type = exact_param_magic;
    layer.engine_param_count = exact_param_word_count;
    layer.enabled = 0;

    for (exact_param_ids, 0..) |param_id, i| {
        const bits: u64 = @bitCast(snap.values[@intFromEnum(param_id)]);
        const lo: u32 = @truncate(bits);
        const hi: u32 = @truncate(bits >> 32);
        layer.engine_params[i * 2] = @bitCast(lo);
        layer.engine_params[i * 2 + 1] = @bitCast(hi);
    }
}

fn decode_exact_params(state: *param.ParamState, preset: *const flatbuf.PresetSchema) bool {
    const layer = &preset.layers[exact_param_store_layer];
    if (layer.engine_type != exact_param_magic) return false;
    const stored: usize = layer.engine_param_count / 2;
    if (stored < first_exact_param_count) return false;

    const defaults = param.ParamSnapshot.init_defaults();
    for (exact_param_ids, 0..) |param_id, i| {
        if (i >= stored) {
            // Written before this parameter was stored. It gets its default
            // and not whatever the plugin happens to hold: loading a state
            // defines all of it.
            state.set_param(param_id, defaults.values[@intFromEnum(param_id)]);
            continue;
        }
        const lo: u32 = @bitCast(layer.engine_params[i * 2]);
        const hi: u32 = @bitCast(layer.engine_params[i * 2 + 1]);
        const bits = (@as(u64, hi) << 32) | lo;
        const value: f64 = @bitCast(bits);
        state.set_param(param_id, if (param_id == .quality_tier) param.quality_kept(0.0, value) else value);
    }
    return true;
}

// ── Test Infrastructure ─────────────────────────────────────────

/// The section of the MSEG shapes when every shape is the default (#540).
/// The tail of a state with nothing in it: the default shapes, no patterns
/// (12), no sample files (12, #530) and standard tuning.
const default_shapes_size: usize = 10 + mod_shapes.LAYERS * mod_shapes.COUNT * 5 + 12 + 12 + default_tuning_size;
/// ... the tuning's section when it is standard tuning (#535,
/// microtuning.write_definition): head, three flags, three empty texts, no
/// degrees, the mapping's fields and its 128 entries.
const default_tuning_size: usize = 10 + 3 + 3 + 2 + 5 + 8 + 2 + 128 * 2;

const MockOutputStream = struct {
    buffer: [65536]u8 = undefined,
    pos: usize = 0,

    fn write_fn(stream: *const clap_ostream_t, data: *const anyopaque, size: u64) callconv(.c) i64 {
        const self: *MockOutputStream = @ptrCast(@alignCast(stream.ctx.?));
        const n: usize = @intCast(size);
        if (self.pos + n > self.buffer.len) return -1;
        const src: [*]const u8 = @ptrCast(data);
        @memcpy(self.buffer[self.pos..][0..n], src[0..n]);
        self.pos += n;
        return @intCast(n);
    }
};

const MockInputStream = struct {
    data: []const u8,
    pos: usize = 0,

    fn read_fn(stream: *const clap_istream_t, buffer: *anyopaque, size: u64) callconv(.c) i64 {
        const self: *MockInputStream = @ptrCast(@alignCast(stream.ctx.?));
        const remaining = self.data.len - self.pos;
        const n: usize = @intCast(@min(size, remaining));
        if (n == 0) return 0;
        const dst: [*]u8 = @ptrCast(buffer);
        @memcpy(dst[0..n], self.data[self.pos..][0..n]);
        self.pos += n;
        return @intCast(n);
    }
};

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

fn create_test_synth() !*clap_plugin.SynthPlugin {
    const synth = try std.testing.allocator.create(clap_plugin.SynthPlugin);
    const engine = try Engine.create(std.testing.allocator, 44100.0);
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
        .engine = engine,
        .sample_rate = 44100.0,
        .is_processing = true,
    };
    synth.param_state = engine.param_state;
    synth.layer_params = engine.layer_params;
    return synth;
}

fn destroy_test_synth(synth: *clap_plugin.SynthPlugin) void {
    if (synth.engine) |eng| eng.destroy(std.testing.allocator);
    std.testing.allocator.destroy(synth);
}

// ── Tests ────────────────────────────────────────────────────────

test "AC-2: save/load roundtrip preserves all params" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    // Set non-default values for all exported params using the canonical raw engine values.
    const engine = synth.engine.?;
    engine.param_state.set_param(.osc1_engine, @floatFromInt(param.OSC_ENGINE_SPECTRAL));
    engine.param_state.set_param(.osc1_detune, 12.5);
    engine.param_state.set_param(.osc1_octave, -2.0);
    engine.param_state.set_param(.osc1_level, 0.8);
    engine.param_state.set_param(.osc1_pan, -0.4);
    engine.param_state.set_param(.osc2_engine, @floatFromInt(param.OSC_ENGINE_FM));
    engine.param_state.set_param(.osc2_detune, -7.0);
    engine.param_state.set_param(.osc2_octave, 1.0);
    engine.param_state.set_param(.osc2_level, 0.6);
    engine.param_state.set_param(.osc2_pan, 0.35);
    engine.param_state.set_param(.filter_cutoff, 5000.0);
    engine.param_state.set_param(.filter_resonance, 0.75);
    engine.param_state.set_param(.filter_type, 2.0);
    engine.param_state.set_param(.env_attack, 0.05);
    engine.param_state.set_param(.env_decay, 0.2);
    engine.param_state.set_param(.env_sustain, 0.5);
    engine.param_state.set_param(.env_release, 0.8);
    engine.param_state.set_param(.master_volume, 0.75);
    engine.param_state.set_param(.quality_tier, 2.0);

    // Save state
    var out_stream_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_stream_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    try std.testing.expect(out_stream_ctx.pos > 0);

    // Change all params to defaults
    engine.param_state.set_param(.osc1_engine, 0.0);
    engine.param_state.set_param(.filter_cutoff, 1000.0);
    engine.param_state.set_param(.master_volume, 1.0);

    // Load state from saved data
    var in_stream_ctx = MockInputStream{
        .data = out_stream_ctx.buffer[0..out_stream_ctx.pos],
    };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_stream_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    // Verify all params match saved values
    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(
        @as(f64, @floatFromInt(param.OSC_ENGINE_SPECTRAL)),
        snap.values[@intFromEnum(param.ParamID.osc1_engine)],
    );
    try std.testing.expectEqual(@as(f64, 12.5), snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
    try std.testing.expectEqual(@as(f64, -2.0), snap.values[@intFromEnum(param.ParamID.osc1_octave)]);
    try std.testing.expectEqual(@as(f64, 0.8), snap.values[@intFromEnum(param.ParamID.osc1_level)]);
    try std.testing.expectEqual(@as(f64, -0.4), snap.values[@intFromEnum(param.ParamID.osc1_pan)]);
    try std.testing.expectEqual(
        @as(f64, @floatFromInt(param.OSC_ENGINE_FM)),
        snap.values[@intFromEnum(param.ParamID.osc2_engine)],
    );
    try std.testing.expectEqual(@as(f64, -7.0), snap.values[@intFromEnum(param.ParamID.osc2_detune)]);
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(param.ParamID.osc2_octave)]);
    try std.testing.expectEqual(@as(f64, 0.6), snap.values[@intFromEnum(param.ParamID.osc2_level)]);
    try std.testing.expectEqual(@as(f64, 0.35), snap.values[@intFromEnum(param.ParamID.osc2_pan)]);
    try std.testing.expectEqual(@as(f64, 5000.0), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, 0.75), snap.values[@intFromEnum(param.ParamID.filter_resonance)]);
    try std.testing.expectEqual(@as(f64, 2.0), snap.values[@intFromEnum(param.ParamID.filter_type)]);
    try std.testing.expectEqual(@as(f64, 0.05), snap.values[@intFromEnum(param.ParamID.env_attack)]);
    try std.testing.expectEqual(@as(f64, 0.2), snap.values[@intFromEnum(param.ParamID.env_decay)]);
    try std.testing.expectEqual(@as(f64, 0.5), snap.values[@intFromEnum(param.ParamID.env_sustain)]);
    try std.testing.expectEqual(@as(f64, 0.8), snap.values[@intFromEnum(param.ParamID.env_release)]);
    try std.testing.expectEqual(@as(f64, 0.75), snap.values[@intFromEnum(param.ParamID.master_volume)]);
    try std.testing.expectEqual(@as(f64, 2.0), snap.values[@intFromEnum(param.ParamID.quality_tier)]);
}

test "the filter bypass is part of the saved state" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;

    engine.param_state.set_param(.filter_bypass, 1.0);
    var out_stream_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_stream_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    engine.param_state.set_param(.filter_bypass, 0.0);
    var in_stream_ctx = MockInputStream{
        .data = out_stream_ctx.buffer[0..out_stream_ctx.pos],
    };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_stream_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 1.0), snap.values[@intFromEnum(param.ParamID.filter_bypass)]);
}

test "a state written before the filter bypass was stored loads with the filters in" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;

    // What an older build wrote: the first 19 exact parameters and nothing
    // after them.
    engine.param_state.set_param(.filter_cutoff, 5000.0);
    engine.param_state.set_param(.master_volume, 0.75);
    var preset = flatbuf.PresetSchema.init();
    preset_from_params(&preset, engine.param_state.read_snapshot());
    const layer = &preset.layers[exact_param_store_layer];
    layer.engine_param_count = @intCast(first_exact_param_count * 2);
    for (layer.engine_params[first_exact_param_count * 2 ..]) |*word| word.* = 0;
    var buffer: [flatbuf.SERIALIZED_SIZE + 64]u8 = undefined;
    const data = try flatbuf.serialize(&preset, &buffer);

    // The plugin holds something else when the project is opened.
    engine.param_state.set_param(.filter_bypass, 1.0);
    engine.param_state.set_param(.filter_cutoff, 1000.0);
    engine.param_state.set_param(.master_volume, 1.0);

    var in_stream_ctx = MockInputStream{ .data = data };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_stream_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.filter_bypass)]);
    // The exact values, not the single-precision ones of the layer fields:
    // the older state was read as a state of this format.
    try std.testing.expectEqual(@as(f64, 5000.0), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, 0.75), snap.values[@intFromEnum(param.ParamID.master_volume)]);
}

test "a state with fewer exact parameters than the format ever had is not read as one" {
    var state: param.ParamState = undefined;
    state.init();
    var preset = flatbuf.PresetSchema.init();
    preset_from_params(&preset, state.read_snapshot());
    preset.layers[exact_param_store_layer].engine_param_count = @intCast(first_exact_param_count * 2 - 2);
    try std.testing.expect(!decode_exact_params(&state, &preset));
}

test "AC-SCN-CLAP-1: scene data + morph survives save/load roundtrip (WP-193)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;

    // 2 Scenes mit unterschiedlichen Werten bestücken
    engine.scene_manager.scenes[0].values[0] = 0.42; // Whitelist-Pos 0 = osc1_detune
    engine.scene_manager.scenes[0].values[3] = 0.81; // Pos 3 = osc1_level
    engine.scene_manager.scenes[0].values[scenes_mod.CONTINUOUS_COUNT] = 5.0; // erstes Discrete = osc1_engine
    engine.scene_manager.scenes[0].active = true;
    engine.scene_manager.saved[0] = true;

    engine.scene_manager.scenes[2].values[0] = -0.123;
    engine.scene_manager.scenes[2].values[scenes_mod.CONTINUOUS_COUNT + 1] = 2.0; // osc2_engine
    engine.scene_manager.scenes[2].active = true;
    engine.scene_manager.saved[2] = true;

    // morph_x/y/enable setzen
    engine.param_state.set_param(.scene_morph_x, 0.33);
    engine.param_state.set_param(.scene_morph_y, 0.77);
    engine.param_state.set_param(.scene_morph_enable, 1.0);

    // Save
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    // Reset scene_manager + morph to defaults
    engine.scene_manager.scenes = .{scenes_mod.Scene{}} ** 4;
    engine.scene_manager.saved = .{false} ** 4;
    engine.param_state.set_param(.scene_morph_x, 0.0);
    engine.param_state.set_param(.scene_morph_y, 0.0);
    engine.param_state.set_param(.scene_morph_enable, 0.0);

    // Load
    var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..out_ctx.pos] };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    // Verify Scene-Daten wiederhergestellt (bit-identisch nach f64→f32→f64-Konversion)
    try std.testing.expect(engine.scene_manager.saved[0]);
    try std.testing.expect(engine.scene_manager.scenes[0].active);
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), engine.scene_manager.scenes[0].values[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.81), engine.scene_manager.scenes[0].values[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), engine.scene_manager.scenes[0].values[scenes_mod.CONTINUOUS_COUNT], 1e-6);

    // Slot 1 bleibt inactive (war nicht gespeichert)
    try std.testing.expect(!engine.scene_manager.saved[1]);

    try std.testing.expect(engine.scene_manager.saved[2]);
    try std.testing.expectApproxEqAbs(@as(f64, -0.123), engine.scene_manager.scenes[2].values[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), engine.scene_manager.scenes[2].values[scenes_mod.CONTINUOUS_COUNT + 1], 1e-6);

    // Slot 3 bleibt inactive
    try std.testing.expect(!engine.scene_manager.saved[3]);

    // morph_x/y/enable im Snapshot (via set_param_batch atomar geladen)
    const snap = engine.param_state.read_snapshot();
    try std.testing.expectApproxEqAbs(@as(f64, 0.33), snap.values[@intFromEnum(param.ParamID.scene_morph_x)], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.77), snap.values[@intFromEnum(param.ParamID.scene_morph_y)], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), snap.values[@intFromEnum(param.ParamID.scene_morph_enable)], 1e-6);
}

test "AC-N1: corrupt data returns false" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    // Garbage data
    const garbage = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04 };
    var in_stream_ctx = MockInputStream{ .data = &garbage };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_stream_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(!state_load(&synth.plugin, &istream));
}

test "save works without engine using plugin fallback state" {
    const synth = try std.testing.allocator.create(clap_plugin.SynthPlugin);
    defer std.testing.allocator.destroy(synth);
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
    synth.init_params();
    synth.param_state.set_param(.filter_cutoff, 4321.0);

    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    try std.testing.expect(out_ctx.pos > 0);
}

test "load returns false with empty stream" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    const empty: []const u8 = &.{};
    var in_ctx = MockInputStream{ .data = empty };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(!state_load(&synth.plugin, &istream));
}

test "load works with buffered short reads" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    const engine = synth.engine.?;
    engine.param_state.set_param(.osc1_pan, -0.75);
    engine.param_state.set_param(.osc2_octave, 2.0);
    engine.param_state.set_param(.master_volume, 0.625);

    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    const ChunkedInput = struct {
        data: []const u8,
        pos: usize = 0,
        chunk_size: usize,

        fn read_fn(stream: *const clap_istream_t, buffer: *anyopaque, size: u64) callconv(.c) i64 {
            const self: *@This() = @ptrCast(@alignCast(stream.ctx.?));
            const remaining = self.data.len - self.pos;
            const wanted: usize = @intCast(size);
            const n = @min(@min(remaining, self.chunk_size), wanted);
            if (n == 0) return 0;
            const dst: [*]u8 = @ptrCast(buffer);
            @memcpy(dst[0..n], self.data[self.pos..][0..n]);
            self.pos += n;
            return @intCast(n);
        }
    };

    // Reset to prove values came back from serialized state.
    engine.param_state.set_param(.osc1_pan, 0.0);
    engine.param_state.set_param(.osc2_octave, 0.0);
    engine.param_state.set_param(.master_volume, 1.0);

    var in_ctx = ChunkedInput{
        .data = out_ctx.buffer[0..out_ctx.pos],
        .chunk_size = 17,
    };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_ctx),
        .read = ChunkedInput.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, -0.75), snap.values[@intFromEnum(param.ParamID.osc1_pan)]);
    try std.testing.expectEqual(@as(f64, 2.0), snap.values[@intFromEnum(param.ParamID.osc2_octave)]);
    try std.testing.expectEqual(@as(f64, 0.625), snap.values[@intFromEnum(param.ParamID.master_volume)]);
}

test "save works with buffered short writes" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    const engine = synth.engine.?;
    engine.param_state.set_param(.osc1_detune, 33.25);
    engine.param_state.set_param(.osc2_pan, -0.5);

    const ChunkedOutput = struct {
        buffer: [16384]u8 = undefined,
        pos: usize = 0,
        chunk_size: usize,

        fn write_fn(stream: *const clap_ostream_t, data: *const anyopaque, size: u64) callconv(.c) i64 {
            const self: *@This() = @ptrCast(@alignCast(stream.ctx.?));
            const src: [*]const u8 = @ptrCast(data);
            const wanted: usize = @intCast(size);
            const n = @min(self.chunk_size, wanted);
            if (self.pos + n > self.buffer.len) return -1;
            @memcpy(self.buffer[self.pos..][0..n], src[0..n]);
            self.pos += n;
            return @intCast(n);
        }
    };

    var out_ctx = ChunkedOutput{ .chunk_size = 23 };
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = ChunkedOutput.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    try std.testing.expect(out_ctx.pos > 0);

    engine.param_state.set_param(.osc1_detune, 0.0);
    engine.param_state.set_param(.osc2_pan, 0.0);

    var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..out_ctx.pos] };
    const istream = clap_istream_t{
        .ctx = @ptrCast(&in_ctx),
        .read = MockInputStream.read_fn,
    };
    try std.testing.expect(state_load(&synth.plugin, &istream));

    const snap = engine.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 33.25), snap.values[@intFromEnum(param.ParamID.osc1_detune)]);
    try std.testing.expectEqual(@as(f64, -0.5), snap.values[@intFromEnum(param.ParamID.osc2_pan)]);
}

test "state size under 20KB" {
    const size = flatbuf.SERIALIZED_SIZE + whole_state_size;
    try std.testing.expect(size < 20480);
    std.debug.print("\n[WP-083] state size: {}B < 20480B ({} parameters)\n", .{ size, whole_state_ids.len });
}

test "the whole state survives save and load: every parameter the engine reports" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    // Every parameter of the state gets a value of its own.
    for (whole_state_ids, 0..) |id, i| {
        engine.param_state.set_param(@enumFromInt(id), 0.001 * @as(f64, @floatFromInt(i + 1)));
    }
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    // Layers B to D are not used: 13 bytes each (WP-499).
    try std.testing.expectEqual(flatbuf.SERIALIZED_SIZE + whole_state_size + 3 * 13 + default_shapes_size, out_ctx.pos);

    // Into a plugin that has never seen these values.
    const other = try create_test_synth();
    defer destroy_test_synth(other);
    var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..out_ctx.pos] };
    const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
    try std.testing.expect(state_load(&other.plugin, &istream));
    const saved = engine.param_state.read_snapshot();
    const loaded = other.engine.?.param_state.read_snapshot();
    var differing: usize = 0;
    for (whole_state_ids) |id| {
        if (loaded_value(&saved.values, id) != loaded.values[id]) differing += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), differing);
    // Among them what a project used to lose.
    try std.testing.expect(loaded.values[@intFromEnum(param.ParamID.fx_reverb_mix)] != 0.0);
    try std.testing.expect(loaded.values[param.MOD_MATRIX_BASE + 2] != 0.0);
    try std.testing.expect(loaded.values[param.WT_USER_BASE + 40] != 0.0);
}

/// A project as a build wrote it whose host had the quality under 100 and whose window had it under 195, neither
/// knowing of the other: made from a state of this build by writing the old values into its three places.
fn old_quality(bytes: []u8, mode: f64, tier: f64) !void {
    var preset = try flatbuf.deserialize(bytes);
    preset.quality_mode = @intFromFloat(mode);
    const at = std.mem.indexOfScalar(param.ParamID, &exact_param_ids, .quality_tier).?;
    const bits: u64 = @bitCast(mode);
    preset.layers[exact_param_store_layer].engine_params[at * 2] = @bitCast(@as(u32, @truncate(bits)));
    preset.layers[exact_param_store_layer].engine_params[at * 2 + 1] = @bitCast(@as(u32, @truncate(bits >> 32)));
    _ = try flatbuf.serialize(&preset, bytes[0..flatbuf.SERIALIZED_SIZE]);
    var changed: usize = 0;
    for (whole_state_ids, 0..) |id, i| {
        const value = if (id == @intFromEnum(param.ParamID.quality_mode)) mode else if (id == @intFromEnum(param.ParamID.quality_tier)) tier else continue;
        std.mem.writeInt(u64, bytes[flatbuf.SERIALIZED_SIZE + 8 + i * whole_entry_size + 2 ..][0..8], @bitCast(value), .little);
        changed += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), changed);
}

test "an old project keeps the quality it sounded with, or gets the one its host asked for and never got" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    const Case = struct { mode: f64, tier: f64, want: f64 };
    for ([_]Case{
        .{ .mode = 0, .tier = 0, .want = 0 }, .{ .mode = 0, .tier = 2, .want = 2 }, // the window's alone
        .{ .mode = 1, .tier = 0, .want = 1 }, .{ .mode = 3, .tier = 0, .want = 2 }, // the host's alone, its best among them
        .{ .mode = 2, .tier = 1, .want = 1 }, // both: what it was rendered with
    }) |case| {
        try old_quality(out_ctx.buffer[0..out_ctx.pos], case.mode, case.tier);
        // With the whole state, and the preset alone as the first builds wrote it (they had no tier).
        for ([_]usize{ out_ctx.pos, flatbuf.SERIALIZED_SIZE }) |length| {
            const other = try create_test_synth();
            defer destroy_test_synth(other);
            other.engine.?.param_state.set_param(.quality_tier, 1.0); // what the plugin happens to hold
            var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..length] };
            const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
            try std.testing.expect(state_load(&other.plugin, &istream));
            const want = if (length == out_ctx.pos) case.want else @min(case.mode, 2.0);
            errdefer std.debug.print("100 = {d}, 195 = {d}, {d} bytes\n", .{ case.mode, case.tier, length });
            try std.testing.expectEqual(want, other.engine.?.param_state.latest_value(@intFromEnum(param.ParamID.quality_tier)));

            // Set back to the first tier and saved, it comes back so: the old number asks for nothing again.
            other.engine.?.param_state.set_param(.quality_tier, 0.0);
            var again_ctx = MockOutputStream{};
            const again = clap_ostream_t{ .ctx = @ptrCast(&again_ctx), .write = MockOutputStream.write_fn };
            try std.testing.expect(state_save(&other.plugin, &again));
            other.engine.?.param_state.set_param(.quality_tier, 2.0);
            var back_ctx = MockInputStream{ .data = again_ctx.buffer[0..again_ctx.pos] };
            const back = clap_istream_t{ .ctx = @ptrCast(&back_ctx), .read = MockInputStream.read_fn };
            try std.testing.expect(state_load(&other.plugin, &back));
            try std.testing.expectEqual(@as(f64, 0.0), other.engine.?.param_state.latest_value(@intFromEnum(param.ParamID.quality_tier)));
        }
    }
}

test "a state from before the whole state loads as it did, and one from a build with other parameters loads what both know and gives the rest their defaults" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.filter_cutoff, 4321.0);
    engine.param_state.set_param(.fx_reverb_mix, 0.37);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    // The preset alone, as an older build wrote it: its twenty parameters
    // load, and what it does not say is the default (the mix of the reverb
    // is not among the twenty).
    {
        const other = try create_test_synth();
        defer destroy_test_synth(other);
        other.engine.?.param_state.set_param(.fx_reverb_mix, 0.11);
        other.engine.?.param_state.set_param(.fx_order, 1234.0);
        var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..flatbuf.SERIALIZED_SIZE] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
        const snap = other.engine.?.param_state.read_snapshot();
        try std.testing.expectEqual(@as(f64, 4321.0), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
        try std.testing.expectEqual(param.ParamSnapshot.init_defaults().values[@intFromEnum(param.ParamID.fx_reverb_mix)], snap.values[@intFromEnum(param.ParamID.fx_reverb_mix)]);
        try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.fx_order)]);
    }
    // A whole state that names a parameter this build does not have, one
    // value that is no number, an engine and an output this build does not
    // have, more voices than it has, and not the order of the effects (a build
    // from before WP-497 wrote it): what it does not say is the default,
    // whatever the plugin held.
    {
        engine.param_state.set_param(.fx_order, 1234.0);
        engine.param_state.set_param(.fx_delay_mix, 0.9);
        engine.param_state.set_param(.osc1_engine, 6.0);
        engine.param_state.set_param(.layer_output, 3.0);
        var bytes: [8 + 6 * whole_entry_size]u8 = undefined;
        @memcpy(bytes[0..4], &whole_magic);
        std.mem.writeInt(u32, bytes[4..8], 6, .little);
        const entries = [_]struct { id: u16, value: f64 }{
            .{ .id = @intFromEnum(param.ParamID.fx_reverb_mix), .value = 0.62 },
            .{ .id = 5000, .value = 1.0 },
            .{ .id = @intFromEnum(param.ParamID.filter_cutoff), .value = std.math.nan(f64) },
            .{ .id = @intFromEnum(param.ParamID.osc1_engine), .value = 42.0 },
            .{ .id = @intFromEnum(param.ParamID.layer_output), .value = 99.0 },
            .{ .id = @intFromEnum(param.ParamID.osc1_uni_count), .value = 99.0 },
        };
        for (entries, 0..) |entry, i| {
            std.mem.writeInt(u16, bytes[8 + i * whole_entry_size ..][0..2], entry.id, .little);
            std.mem.writeInt(u64, bytes[8 + i * whole_entry_size + 2 ..][0..8], @bitCast(entry.value), .little);
        }
        try std.testing.expect(read_whole_state(&engine.param_state, &bytes, null));
        const snap = engine.param_state.read_snapshot();
        const defaults = param.ParamSnapshot.init_defaults();
        try std.testing.expectEqual(@as(f64, 0.62), snap.values[@intFromEnum(param.ParamID.fx_reverb_mix)]);
        try std.testing.expectEqual(defaults.values[@intFromEnum(param.ParamID.filter_cutoff)], snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
        try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.fx_order)]);
        try std.testing.expectEqual(defaults.values[@intFromEnum(param.ParamID.fx_delay_mix)], snap.values[@intFromEnum(param.ParamID.fx_delay_mix)]);
        try std.testing.expectEqual(defaults.values[@intFromEnum(param.ParamID.osc1_engine)], snap.values[@intFromEnum(param.ParamID.osc1_engine)]);
        try std.testing.expectEqual(@as(f64, 0.0), snap.values[@intFromEnum(param.ParamID.layer_output)]);
        try std.testing.expectEqual(@as(f64, 16.0), snap.values[@intFromEnum(param.ParamID.osc1_uni_count)]);
        // Cut short, it is not read at all.
        try std.testing.expect(!read_whole_state(&engine.param_state, bytes[0 .. bytes.len - 1], null));
    }
}

test "a state from before the parametric EQ loads as Classic, the graphic EQ it was; switched to Analog, each band is it to 0.24 dB (#483)" {
    // A whole state of an older build: the eight gains (88 to 95), no
    // design, frequencies, Qs or shelves. Loaded into an engine set to
    // Analog with its EQ moved and turned into shelves, it is Classic (the
    // graphic EQ of before, eq_classic.zig) with its gains. Switched to
    // Analog, the bands are where they were, bells with their old Q, and
    // each band is the old one's response to 0.24 dB.
    const eq_mod = @import("../dsp/effects/eq.zig");
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    engine.param_state.set_param(.eq_band_2_freq, 900.0);
    engine.param_state.set_param(.eq_band_5_q, 7.0);
    engine.param_state.set_param(.eq_low_shelf, 1.0);
    engine.param_state.set_param(.eq_high_shelf, 1.0);
    engine.param_state.set_param(.eq_design, 1.0);
    const gains = [eq_mod.NUM_BANDS]f64{ 4.0, -3.0, 6.0, -12.0, 2.5, 9.0, -6.0, 12.0 };
    var bytes: [8 + eq_mod.NUM_BANDS * whole_entry_size]u8 = undefined;
    @memcpy(bytes[0..4], &whole_magic);
    std.mem.writeInt(u32, bytes[4..8], eq_mod.NUM_BANDS, .little);
    for (gains, 0..) |gain, b| {
        std.mem.writeInt(u16, bytes[8 + b * whole_entry_size ..][0..2], @intCast(@intFromEnum(param.ParamID.eq_band_0_gain) + b), .little);
        std.mem.writeInt(u64, bytes[8 + b * whole_entry_size + 2 ..][0..8], @bitCast(gain), .little);
    }
    try std.testing.expect(read_whole_state(&engine.param_state, &bytes, null));
    var out_l: [128]f32 = undefined;
    var out_r: [128]f32 = undefined;
    // Nothing sounds: the EQ is where it is set at once.
    engine.process(&out_l, &out_r, 128);
    try std.testing.expectEqual(@as(f64, 0.0), engine.param_state.read_snapshot().values[@intFromEnum(param.ParamID.eq_design)]);
    try std.testing.expect(!engine.eq_analog);
    for (0..eq_mod.NUM_BANDS) |b| {
        try std.testing.expectEqual(@as(f32, @floatCast(gains[b])), engine.eq_l.gains_db[b]);
        try std.testing.expectEqual(@as(f32, @floatCast(gains[b])), engine.eq_r.gains_db[b]);
    }
    engine.param_state.set_param(.eq_design, 1.0);
    // Analog comes in from rest and glides to its settings (two lowpasses
    // of 4 ms): 40 blocks, 116 ms.
    for (0..40) |_| engine.process(&out_l, &out_r, 128);
    try std.testing.expect(engine.eq_analog);
    const eq = &engine.eq_far.eq;
    var worst: f64 = 0.0;
    for (0..eq_mod.NUM_BANDS) |b| {
        try std.testing.expectEqual(@as(f32, @floatCast(gains[b])), eq.gains_db[b]);
        try std.testing.expectEqual(eq_mod.BAND_FREQS[b], eq.freqs_hz[b]);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(eq_mod.BAND_Q)), eq.qs[b], 1e-6);
        try std.testing.expectEqual(eq_mod.Shape.bell, eq.shape[b]);
        // The old band: matched at the sample rate itself, fb at 18.5 kHz.
        const old = eq_mod.bell(eq_mod.BAND_FREQS[b], eq_mod.BAND_Q, std.math.pow(f64, 10.0, gains[b] / 20.0), eq.sample_rate);
        for (0..301) |point| {
            const freq = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(point)) / 300.0);
            worst = @max(worst, @abs(eq.band_db(b, freq) - eq_mod.svf_db(old, freq, eq.sample_rate)));
        }
    }
    std.debug.print("\n[#483] an old state in this build: each band off the graphic EQ before #483 by {d:.3} dB at most ({d:.0} Hz)\n", .{ worst, eq.sample_rate });
    try std.testing.expect(worst <= 0.24);
}

test "the layers B to D survive save and load, a layer not used is 13 bytes, and a state without layers gives them their defaults (WP-499)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    // Nothing changed in B to D: three blocks of 13 bytes behind layer A.
    var plain = MockOutputStream{};
    const plain_stream = clap_ostream_t{ .ctx = @ptrCast(&plain), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &plain_stream));
    try std.testing.expectEqual(flatbuf.SERIALIZED_SIZE + whole_state_size + 3 * 13 + default_shapes_size, plain.pos);

    engine.layer_state(1).set_param(.layer_on, 1.0);
    engine.layer_state(1).set_param(.filter_cutoff, 777.0);
    engine.layer_state(1).set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), 0.5);
    engine.layer_state(3).set_param(.master_pan, -0.5);
    engine.layer_state(3).set_param(.fx_order, 77.0);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    std.debug.print("\n[WP-499] state with layers B and D changed: {d} B\n", .{out_ctx.pos});

    // Into a plugin whose layer C holds something else: after loading it
    // holds the default again, B and D what was saved.
    const other = try create_test_synth();
    defer destroy_test_synth(other);
    other.engine.?.layer_state(2).set_param(.filter_resonance, 0.42);
    {
        var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..out_ctx.pos] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
    }
    for (1..param.LAYER_COUNT) |layer| {
        const saved = engine.layer_state(layer).read_snapshot();
        const loaded = other.engine.?.layer_state(layer).read_snapshot();
        const kept = other.layer_params[layer - 1].read_snapshot();
        for (whole_state_ids) |id| {
            try std.testing.expectEqual(saved.values[id], loaded.values[id]);
            try std.testing.expectEqual(saved.values[id], kept.values[id]);
        }
    }
    try std.testing.expectEqual(@as(f64, 777.0), other.engine.?.layer_state(1).read_snapshot().values[@intFromEnum(param.ParamID.filter_cutoff)]);
    // Layer A was not touched by B's cutoff.
    try std.testing.expect(other.engine.?.param_state.read_snapshot().values[@intFromEnum(param.ParamID.filter_cutoff)] != 777.0);

    // The same state as a build without layers wrote it (preset and layer
    // A): B to D are their defaults, switched off.
    {
        var in_ctx = MockInputStream{ .data = out_ctx.buffer[0 .. flatbuf.SERIALIZED_SIZE + whole_state_size] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
    }
    for (1..param.LAYER_COUNT) |layer| {
        const defaults = param.ParamSnapshot.init_defaults_of(layer);
        const loaded = other.engine.?.layer_state(layer).read_snapshot();
        for (whole_state_ids) |id| try std.testing.expectEqual(defaults.values[id], loaded.values[id]);
        try std.testing.expectEqual(@as(f64, 0.0), loaded.values[@intFromEnum(param.ParamID.layer_on)]);
    }
}

test "the scenes of layers B to D survive save and load, and a state without them clears them (WP-499)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    const b = engine.scenes_of(1);
    b.scenes[2].values[0] = 0.25;
    b.scenes[2].values[scenes_mod.CONTINUOUS_COUNT] = 7.0;
    b.scenes[2].active = true;
    b.saved[2] = true;
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    // One scene block, for layer B.
    try std.testing.expectEqual(flatbuf.SERIALIZED_SIZE + whole_state_size + 3 * 13 + scene_block_size + default_shapes_size, out_ctx.pos);

    const other = try create_test_synth();
    defer destroy_test_synth(other);
    // Layer D of the other plugin had a scene: the state says it has none.
    other.engine.?.scenes_of(3).saved[0] = true;
    {
        var in_ctx = MockInputStream{ .data = out_ctx.buffer[0..out_ctx.pos] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
    }
    const loaded = other.engine.?.scenes_of(1);
    try std.testing.expectEqual([4]bool{ false, false, true, false }, loaded.saved);
    try std.testing.expect(loaded.scenes[2].active);
    try std.testing.expectEqual(@as(f64, 0.25), loaded.scenes[2].values[0]);
    try std.testing.expectEqual(@as(f64, 7.0), loaded.scenes[2].values[scenes_mod.CONTINUOUS_COUNT]);
    try std.testing.expectEqual([4]bool{ false, false, false, false }, other.engine.?.scenes_of(3).saved);
    // Layer A's scenes are where they were: in the preset.
    try std.testing.expectEqual([4]bool{ false, false, false, false }, other.engine.?.scenes_of(0).saved);
}

test "the tuning survives save and load, with and without a running engine; a state without one is standard tuning (#535)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const def = microtuning.factory("31-EDO").?;
    synth.engine.?.tuning.store.set(&def);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    const other = try create_test_synth();
    defer destroy_test_synth(other);
    try std.testing.expect(load_bytes(other, out_ctx.buffer[0..out_ctx.pos]));
    var got: microtuning.Definition = undefined;
    other.engine.?.tuning.store.get(&got);
    try std.testing.expect(microtuning.same(&got, &def));

    // Through a deactivation and back: the plugin keeps it, and a state it saves then has it.
    clap_plugin.back_up_mod_shapes(other, other.engine.?);
    other.engine.?.destroy(std.testing.allocator);
    other.engine = null;
    try std.testing.expect(microtuning.same(&other.tuning_backup, &def));
    var again = MockOutputStream{};
    const ostream2 = clap_ostream_t{ .ctx = @ptrCast(&again), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&other.plugin, &ostream2));
    try std.testing.expectEqualSlices(u8, out_ctx.buffer[0..out_ctx.pos], again.buffer[0..again.pos]);

    // A state without the section (one saved before #535): standard tuning.
    const third = try create_test_synth();
    defer destroy_test_synth(third);
    third.engine.?.tuning.store.set(&def);
    const at = std.mem.indexOf(u8, out_ctx.buffer[0..out_ctx.pos], &microtuning.MAGIC) orelse return error.TestUnexpectedResult;
    try std.testing.expect(load_bytes(third, out_ctx.buffer[0..at]));
    third.engine.?.tuning.store.get(&got);
    try std.testing.expect(!got.active);
}

test "the shapes of the MSEGs survive save and load, with and without a running engine; a state without them gives the defaults (#540)" {
    const mseg = @import("../dsp/mseg.zig");
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var s = mseg.Shape{};
    s.count = 4;
    s.points[0] = .{ .x = 0.0, .y = 0.2, .jitter = 0.3 };
    s.points[1] = .{ .x = 0.25, .y = 1.0, .curve = 0.5, .kind = 1 };
    s.points[2] = .{ .x = 0.6, .y = 0.4, .kind = 2 };
    s.points[3] = .{ .x = 1.0, .y = 0.0, .curve = -0.25 };
    s.has_loop = 1;
    s.loop_start = 1;
    s.loop_end = 2;
    s.release = 1;
    const set_to = synth.engine.?.mod_shapes.set(2, 3, s).?;
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    const other = try create_test_synth();
    defer destroy_test_synth(other);
    _ = other.engine.?.mod_shapes.set(0, 1, s);
    try std.testing.expect(load_bytes(other, out_ctx.buffer[0..out_ctx.pos]));
    try std.testing.expect(mseg.Shape.eql(&other.engine.?.mod_shapes.get(2, 3).?, &set_to));
    // Its MSEG 2 of layer A had a shape: the state says the default.
    try std.testing.expect(mseg.Shape.eql(&other.engine.?.mod_shapes.get(0, 1).?, &mseg.Shape{}));

    // Through a deactivation and back: the plugin keeps them.
    clap_plugin.back_up_mod_shapes(other, other.engine.?);
    other.engine.?.destroy(std.testing.allocator);
    other.engine = null;
    try std.testing.expect(mseg.Shape.eql(&other.mod_shapes_backup[2][3], &set_to));
    var again = MockOutputStream{};
    const ostream2 = clap_ostream_t{ .ctx = @ptrCast(&again), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&other.plugin, &ostream2));
    // The shapes (and the patterns after them) as the running engine wrote them.
    const first = out_ctx.buffer[0..out_ctx.pos];
    const second = again.buffer[0..again.pos];
    const a_at = std.mem.lastIndexOf(u8, first, &mod_shapes.MAGIC).?;
    const b_at = std.mem.lastIndexOf(u8, second, &mod_shapes.MAGIC).?;
    try std.testing.expectEqualSlices(u8, first[a_at..], second[b_at..]);

    // A state from before the shapes (cut where they start): the defaults.
    const shapes_at = std.mem.lastIndexOf(u8, out_ctx.buffer[0..out_ctx.pos], &mod_shapes.MAGIC).?;
    try std.testing.expect(load_bytes(synth, out_ctx.buffer[0..shapes_at]));
    try std.testing.expect(mseg.Shape.eql(&synth.engine.?.mod_shapes.get(2, 3).?, &mseg.Shape{}));
}

// ── Benchmarks ──────────────────────────────────────────────────

/// A state saved from `synth` with a value of its own in every parameter.
fn saved_state(synth: *clap_plugin.SynthPlugin, out_ctx: *MockOutputStream) ![]const u8 {
    const engine = synth.engine.?;
    for (whole_state_ids, 0..) |id, i| {
        engine.param_state.set_param(@enumFromInt(id), 0.002 * @as(f64, @floatFromInt(i + 1)));
    }
    const ostream = clap_ostream_t{ .ctx = @ptrCast(out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    return out_ctx.buffer[0..out_ctx.pos];
}

fn load_bytes(synth: *clap_plugin.SynthPlugin, bytes: []const u8) bool {
    var in_ctx = MockInputStream{ .data = bytes };
    const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
    return state_load(&synth.plugin, &istream);
}

fn expect_whole_state(from: *clap_plugin.SynthPlugin, into: *clap_plugin.SynthPlugin) !void {
    const saved = from.engine.?.param_state.read_snapshot();
    const loaded = into.engine.?.param_state.read_snapshot();
    var differing: usize = 0;
    for (whole_state_ids) |id| {
        if (loaded_value(&saved.values, id) != loaded.values[id]) differing += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), differing);
}

/// What a saved parameter holds once it is loaded: itself, but for the quality, whose old number goes into the tier
/// and is back at its default.
fn loaded_value(saved: []const f64, id: u16) f64 {
    const tier, const mode = .{ @intFromEnum(param.ParamID.quality_tier), @intFromEnum(param.ParamID.quality_mode) };
    if (id == mode) return param.ParamSnapshot.init_defaults_of(0).values[mode];
    return if (id == tier) param.quality_kept(saved[tier], saved[mode]) else saved[id];
}

test "loading a state hands each layer of a running engine over whole, in one version (#537)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var out_ctx = MockOutputStream{};
    const bytes = try saved_state(synth, &out_ctx);
    const other = try create_test_synth();
    defer destroy_test_synth(other);
    var before: [param.LAYER_COUNT]u64 = undefined;
    for (&before, 0..) |*version, layer| version.* = other.engine.?.layer_state(layer).latest_version();
    try std.testing.expect(load_bytes(other, bytes));
    // One version a layer: the audio thread reads the old state or the new.
    // It was some forty, value by value, on layer A.
    for (before, 0..) |version, layer| {
        try std.testing.expectEqual(version + 1, other.engine.?.layer_state(layer).latest_version());
    }
    try expect_whole_state(synth, other);
}

test "a state whose preset part this build cannot read loads its whole state: a longer part, a damaged one (#537)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var out_ctx = MockOutputStream{};
    const bytes = try saved_state(synth, &out_ctx);

    // A newer build's preset part, 16 bytes longer: what follows moved.
    var longer: [32768 + 16]u8 = undefined;
    const extra = 16;
    @memcpy(longer[0..flatbuf.HEADER_SIZE], bytes[0..flatbuf.HEADER_SIZE]);
    std.mem.writeInt(u32, longer[8..12], @intCast(flatbuf.PAYLOAD_SIZE + extra), .little);
    @memcpy(longer[flatbuf.HEADER_SIZE..][0..flatbuf.PAYLOAD_SIZE], bytes[flatbuf.HEADER_SIZE..flatbuf.SERIALIZED_SIZE]);
    @memset(longer[flatbuf.SERIALIZED_SIZE..][0..extra], 0);
    const tail = bytes[flatbuf.SERIALIZED_SIZE..];
    @memcpy(longer[flatbuf.SERIALIZED_SIZE + extra ..][0..tail.len], tail);
    const other = try create_test_synth();
    defer destroy_test_synth(other);
    try std.testing.expect(load_bytes(other, longer[0 .. bytes.len + extra]));
    try expect_whole_state(synth, other);

    // A preset part that does not check out (its checksum): the whole state stands.
    var damaged: [32768]u8 = undefined;
    @memcpy(damaged[0..bytes.len], bytes);
    damaged[12] +%= 1;
    const third = try create_test_synth();
    defer destroy_test_synth(third);
    try std.testing.expect(load_bytes(third, damaged[0..bytes.len]));
    try expect_whole_state(synth, third);

    // Without a whole state an unreadable preset part is the end.
    try std.testing.expect(!load_bytes(third, damaged[0..flatbuf.SERIALIZED_SIZE]));
}

test "loading a state stops the scene workers while it rewrites their scenes, and starts them again (#537)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var out_ctx = MockOutputStream{};
    const bytes = try saved_state(synth, &out_ctx);
    const engine = synth.engine.?;
    try engine.start_scene_workers(.{});
    try std.testing.expect(load_bytes(synth, bytes));
    for (0..param.LAYER_COUNT) |layer| try std.testing.expect(engine.scenes_of(layer).worker_thread != null);
    engine.stop_scene_workers();
    // Workers that did not run are not started by a load.
    try std.testing.expect(load_bytes(synth, bytes));
    for (0..param.LAYER_COUNT) |layer| try std.testing.expect(engine.scenes_of(layer).worker_thread == null);
}

test "benchmark: state save latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = MockOutputStream.write_fn,
    };

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        out_ctx.pos = 0;
        _ = state_save(&synth.plugin, &ostream);
    }

    const iterations: u64 = if (strict) 100_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        out_ctx.pos = 0;
        _ = state_save(&synth.plugin, &ostream);
        std.mem.doNotOptimizeAway(&out_ctx.buffer);
    }
    const ns = timer.read() / iterations;
    const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;

    const budget_ms: f64 = 2.0;
    const pass = ms < budget_ms;
    std.debug.print("\n[WP-083] state save: {d:.3}ms (budget: {d:.1}ms, size: {}B) {s}\n", .{
        ms, budget_ms, out_ctx.pos, if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: state load latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);

    // Save state first
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{
        .ctx = @ptrCast(&out_ctx),
        .write = MockOutputStream.write_fn,
    };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    const saved_data = out_ctx.buffer[0..out_ctx.pos];

    // Warmup
    const warmup: usize = if (strict) 1000 else 100;
    for (0..warmup) |_| {
        var in_ctx = MockInputStream{ .data = saved_data };
        const istream = clap_istream_t{
            .ctx = @ptrCast(&in_ctx),
            .read = MockInputStream.read_fn,
        };
        _ = state_load(&synth.plugin, &istream);
    }

    const iterations: u64 = if (strict) 100_000 else 1_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        var in_ctx = MockInputStream{ .data = saved_data };
        const istream = clap_istream_t{
            .ctx = @ptrCast(&in_ctx),
            .read = MockInputStream.read_fn,
        };
        _ = state_load(&synth.plugin, &istream);
    }
    const ns = timer.read() / iterations;
    const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;

    const budget_ms: f64 = 2.0;
    const pass = ms < budget_ms;
    std.debug.print("\n[WP-083] state load: {d:.3}ms (budget: {d:.1}ms) {s}\n", .{
        ms, budget_ms, if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "a preset file goes into the plugin as a state the host loads: version 2 and older, into a running engine whole; no preset writes nothing (#202)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    // A version-2 preset: layer A's cutoff, layer B on with a release.
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 1717;
    layers[1][@intFromEnum(param.ParamID.layer_on)] = 1;
    layers[1][@intFromEnum(param.ParamID.env_release)] = 1.25;
    var src = preset_format.Source{ .layers = undefined, .scenes = .{.{null} ** preset_format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "x" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    const text = try preset_format.writeAlloc(std.testing.allocator, &src);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqual(@as(?usize, 0), load_into_plugin(synth, text));
    var snap: param.ParamSnapshot = undefined;
    engine.layer_state(0).copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 1717), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    engine.layer_state(1).copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 1.25), snap.values[@intFromEnum(param.ParamID.env_release)]);
    // The plugin's own layers hold it too (they outlive the engine).
    synth.layer_params[0].copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 1), snap.values[@intFromEnum(param.ParamID.layer_on)]);

    // An older file: the bytes of a state.
    engine.layer_state(0).set_param(.filter_cutoff, 333);
    var state_buf: [STATE_SIZE]u8 = undefined;
    const state = encode_state(states_of(synth), scene_managers_of(synth), plugin_tail(synth), &state_buf).?;
    engine.layer_state(0).set_param(.filter_cutoff, 20000);
    try std.testing.expect(holds_state(state));
    try std.testing.expectEqual(@as(?usize, 0), load_into_plugin(synth, state));
    engine.layer_state(0).copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 333), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);

    // No preset: nothing changes.
    try std.testing.expect(load_into_plugin(synth, "no preset") == null);
    try std.testing.expect(!holds_state("no preset"));
    engine.layer_state(0).copy_latest(&snap);
    try std.testing.expectEqual(@as(f64, 333), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
}

test "a load tells the host its values changed, a refused one does not (clap-validator state-reproducibility, #524)" {
    const plugin_window = @import("plugin_window.zig");
    const Host = struct {
        var rescans: u32 = 0;
        var flags: u32 = 0;
        fn rescan(_: *const clap_plugin.clap_host_t, f: u32) callconv(.c) void {
            rescans += 1;
            flags = f;
        }
    };
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const host_params = plugin_window.clap_host_params_t{ .rescan = Host.rescan, .clear = null, .request_flush = null };
    synth.host_params = &host_params;

    synth.engine.?.param_state.set_param(.filter_cutoff, 5000.0);
    var out_stream_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_stream_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    try std.testing.expectEqual(@as(u32, 0), Host.rescans); // saving changes nothing

    var in_stream_ctx = MockInputStream{ .data = out_stream_ctx.buffer[0..out_stream_ctx.pos] };
    const istream = clap_istream_t{ .ctx = @ptrCast(&in_stream_ctx), .read = MockInputStream.read_fn };
    try std.testing.expect(state_load(&synth.plugin, &istream));
    try std.testing.expectEqual(@as(u32, 1), Host.rescans);
    try std.testing.expectEqual(CLAP_PARAM_RESCAN_VALUES | CLAP_PARAM_RESCAN_TEXT, Host.flags);

    // Bytes that hold no state load nothing, and the host hears nothing.
    var junk = [_]u8{0xAB} ** 64;
    var bad_ctx = MockInputStream{ .data = &junk };
    const bad = clap_istream_t{ .ctx = @ptrCast(&bad_ctx), .read = MockInputStream.read_fn };
    try std.testing.expect(!state_load(&synth.plugin, &bad));
    try std.testing.expectEqual(@as(u32, 1), Host.rescans);
    synth.host_params = null;
}

/// `bytes` as a build before `version` would have written them: the
/// preset part's version in its header and payload, its checksum anew.
fn as_written_by(bytes: []u8, version: u16) void {
    std.mem.writeInt(u16, bytes[4..6], version, .little);
    std.mem.writeInt(u16, bytes[flatbuf.HEADER_SIZE..][0..2], version, .little);
    const payload = bytes[flatbuf.HEADER_SIZE..][0..flatbuf.PAYLOAD_SIZE];
    std.mem.writeInt(u32, bytes[12..16], std.hash.Crc32.hash(payload), .little);
}

test "a state from before the formant filter's vowel moved to the morph keeps its vowel; a state of now loads as it is (WP-513)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const ps = &synth.engine.?.param_state;
    // A formant patch of then: resonance 0.5 and morph 0.4 played the vowel
    // 0.56; a cutoff of 4.2 kHz, key tracking and an envelope that moved
    // nothing; LFO 1 onto the resonance (it moved the vowel) and onto the
    // cutoff.
    ps.set_param(.filter_type, 3.0);
    ps.set_param(.filter_resonance, 0.5);
    ps.set_param(.filter_morph, 0.4);
    ps.set_param(.filter_cutoff, 4200.0);
    ps.set_param(.filter_keytrack, 0.7);
    ps.set_param(.fenv_amount, 2.5);
    const slot0 = param.MOD_MATRIX_BASE;
    const slot1 = param.MOD_MATRIX_BASE + param.MOD_MATRIX_SLOT_STRIDE;
    ps.set_param(@enumFromInt(slot0 + 1), 1.0);
    ps.set_param(@enumFromInt(slot0 + 2), 0.8);
    ps.set_param(@enumFromInt(slot1 + 1), 0.0);
    ps.set_param(@enumFromInt(slot1 + 2), 2.0);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));

    for ([_]u16{ 3, flatbuf.SCHEMA_VERSION }) |version| {
        var bytes = out_ctx.buffer;
        as_written_by(bytes[0..out_ctx.pos], version);
        const other = try create_test_synth();
        defer destroy_test_synth(other);
        var in_ctx = MockInputStream{ .data = bytes[0..out_ctx.pos] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
        const v = other.engine.?.param_state.read_snapshot().values;
        const morph = v[@intFromEnum(param.ParamID.filter_morph)];
        std.debug.print("\n[WP-513] a state of version {d}: morph {d:.3}, resonance {d:.3}, cutoff {d:.0} Hz, slots {d}->{d} x{d:.2}, {d}->{d} x{d:.2}", .{ version, morph, v[@intFromEnum(param.ParamID.filter_resonance)], v[@intFromEnum(param.ParamID.filter_cutoff)], v[slot0], v[slot0 + 1], v[slot0 + 2], v[slot1], v[slot1 + 1], v[slot1 + 2] });
        // 3 as a number, not as FORMANT_SCHEMA: states of schema 3 exist.
        if (version == 3) {
            // The vowel of then is the morph of now, its formants as sung
            // and where they stood (formant_filter.zig shows the filter is
            // the same, coefficient for coefficient).
            try std.testing.expectApproxEqAbs(@as(f64, 0.56), morph, 1e-6);
            try std.testing.expectEqual(@as(f64, 0.0), v[@intFromEnum(param.ParamID.filter_resonance)]);
            try std.testing.expectEqual(@as(f64, 1000.0), v[@intFromEnum(param.ParamID.filter_cutoff)]);
            try std.testing.expectEqual(@as(f64, 0.0), v[@intFromEnum(param.ParamID.filter_keytrack)]);
            try std.testing.expectEqual(@as(f64, 0.0), v[@intFromEnum(param.ParamID.fenv_amount)]);
            try std.testing.expectEqual(@as(f64, 6.0), v[slot0 + 1]);
            try std.testing.expectApproxEqAbs(@as(f64, 0.4), v[slot0 + 2], 1e-6);
            try std.testing.expectEqual(@as(f64, 0.0), v[slot1 + 2]);
        } else {
            // Written now: nothing is brought over a second time.
            try std.testing.expectApproxEqAbs(@as(f64, 0.4), morph, 1e-6);
            try std.testing.expectApproxEqAbs(@as(f64, 0.5), v[@intFromEnum(param.ParamID.filter_resonance)], 1e-6);
            try std.testing.expectEqual(@as(f64, 4200.0), v[@intFromEnum(param.ParamID.filter_cutoff)]);
            try std.testing.expectEqual(@as(f64, 1.0), v[slot0 + 1]);
            try std.testing.expectEqual(@as(f64, 2.0), v[slot1 + 2]);
        }
    }
    std.debug.print("\n", .{});
}

test "a state from before the physical string's pluck color loads it at 0, the white burst it played; one of now keeps its color (WP-530)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    const engine = synth.engine.?;
    const color = @intFromEnum(param.ParamID.phys_excite_color);
    // New sounds pluck at 1/k.
    try std.testing.expectEqual(@as(f64, 1.0), param.ParamSnapshot.init_defaults().values[color]);
    engine.param_state.set_param(.phys_excite_color, 0.6);
    for (1..param.LAYER_COUNT) |layer| engine.layer_state(layer).set_param(.phys_excite_color, 0.3);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    const saved = out_ctx.buffer[0..out_ctx.pos];

    // A state of now: every layer keeps its color.
    {
        const other = try create_test_synth();
        defer destroy_test_synth(other);
        var in_ctx = MockInputStream{ .data = saved };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
        try std.testing.expectEqual(@as(f64, 0.6), other.engine.?.param_state.read_snapshot().values[color]);
        for (1..param.LAYER_COUNT) |layer| try std.testing.expectEqual(@as(f64, 0.3), other.engine.?.layer_state(layer).read_snapshot().values[color]);
    }
    // The same state as a build before the color wrote it: its entry left
    // out of the whole state of every layer. Each loads the white burst.
    {
        var old: [65536]u8 = undefined;
        var len: usize = 0;
        var at: usize = 0;
        var removed: usize = 0;
        while (at < saved.len) {
            // A whole state (layer A's or behind a layer's magic): copy
            // its header with one entry less and its entries without the
            // color's.
            if (saved.len - at >= 8 and std.mem.eql(u8, saved[at..][0..4], &whole_magic)) {
                const count: usize = std.mem.readInt(u32, saved[at + 4 ..][0..4], .little);
                @memcpy(old[len..][0..4], &whole_magic);
                std.mem.writeInt(u32, old[len + 4 ..][0..4], @intCast(count - 1), .little);
                len += 8;
                for (0..count) |i| {
                    const entry = saved[at + 8 + i * whole_entry_size ..][0..whole_entry_size];
                    if (std.mem.readInt(u16, entry[0..2], .little) == color) {
                        removed += 1;
                        continue;
                    }
                    @memcpy(old[len..][0..whole_entry_size], entry);
                    len += whole_entry_size;
                }
                at += 8 + count * whole_entry_size;
            } else {
                old[len] = saved[at];
                len += 1;
                at += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, param.LAYER_COUNT), removed);
        const other = try create_test_synth();
        defer destroy_test_synth(other);
        other.engine.?.param_state.set_param(.phys_excite_color, 0.9);
        var in_ctx = MockInputStream{ .data = old[0..len] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
        try std.testing.expectEqual(@as(f64, 0.0), other.engine.?.param_state.read_snapshot().values[color]);
        for (1..param.LAYER_COUNT) |layer| try std.testing.expectEqual(@as(f64, 0.0), other.engine.?.layer_state(layer).read_snapshot().values[color]);
        // What else it holds loads as before.
        try std.testing.expectEqual(engine.param_state.read_snapshot().values[@intFromEnum(param.ParamID.filter_cutoff)], other.engine.?.param_state.read_snapshot().values[@intFromEnum(param.ParamID.filter_cutoff)]);
    }
    // A state from before the whole state (the preset part alone) and so
    // without layers: white on every layer.
    {
        const other = try create_test_synth();
        defer destroy_test_synth(other);
        var in_ctx = MockInputStream{ .data = saved[0..flatbuf.SERIALIZED_SIZE] };
        const istream = clap_istream_t{ .ctx = @ptrCast(&in_ctx), .read = MockInputStream.read_fn };
        try std.testing.expect(state_load(&other.plugin, &istream));
        for (0..param.LAYER_COUNT) |layer| try std.testing.expectEqual(@as(f64, 0.0), other.engine.?.layer_state(layer).read_snapshot().values[color]);
    }
}

test "a parameter added later: a state of now gives a layer not used its default, a state from before gives every layer the value of then (WP-530)" {
    const synth = try create_test_synth();
    defer destroy_test_synth(synth);
    var out_ctx = MockOutputStream{};
    const ostream = clap_ostream_t{ .ctx = @ptrCast(&out_ctx), .write = MockOutputStream.write_fn };
    try std.testing.expect(state_save(&synth.plugin, &ostream));
    const color = @intFromEnum(param.ParamID.phys_excite_color);
    const default_color = param.ParamSnapshot.init_defaults_of(1).values[color];
    try std.testing.expect(default_color != 0.0);

    // A state of now: layers B to D are 13 bytes each, the color not among
    // them; it is their default, as layer A's.
    const now = try create_test_synth();
    defer destroy_test_synth(now);
    try std.testing.expect(load_bytes(now, out_ctx.buffer[0..out_ctx.pos]));
    for (0..param.LAYER_COUNT) |layer| {
        try std.testing.expectEqual(default_color, now.engine.?.layer_state(layer).read_snapshot().values[color]);
    }

    // The same state as a build wrote it that had no color: its entry in
    // layer A's whole state renamed to a number this build does not have.
    var old: [STATE_SIZE]u8 = undefined;
    @memcpy(old[0..out_ctx.pos], out_ctx.buffer[0..out_ctx.pos]);
    const whole = old[flatbuf.SERIALIZED_SIZE..out_ctx.pos];
    const count: usize = std.mem.readInt(u32, whole[4..8], .little);
    var renamed: usize = 0;
    for (0..count) |i| {
        const entry = whole[8 + i * whole_entry_size ..][0..2];
        if (std.mem.readInt(u16, entry, .little) == color) {
            std.mem.writeInt(u16, entry, @intCast(param.PARAM_COUNT + 1), .little);
            renamed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), renamed);
    const before = try create_test_synth();
    defer destroy_test_synth(before);
    try std.testing.expect(load_bytes(before, old[0..out_ctx.pos]));
    for (0..param.LAYER_COUNT) |layer| {
        try std.testing.expectEqual(@as(f64, 0.0), before.engine.?.layer_state(layer).read_snapshot().values[color]);
    }
}
