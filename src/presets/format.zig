//! The preset file, version 3 (WP-513): a sound as readable JSON.
//!
//! Version 1 was the bytes of a CLAP state (`clap_state.encode_state`)
//! in a `.wsp` file, and before it the bare FlatBuffers part (`.fb`, the
//! eleven init presets). Neither said what a sound is called, what it is
//! for or who made it, and neither can be read, compared or written
//! without the engine. Version 2 holds every parameter by its name:
//!
//!   {
//!     "worldsynth_preset": 3,
//!     "meta": {"name": "Glass Choir", "category": "pad", "tags": ["airy", …],
//!              "author": …, "description": …, "created": s, "modified": s,
//!              "engines": ["wavetable", …]},
//!     "layers": [
//!       {"params": {"master_volume": 1, "filter_cutoff": 1234.5, …},
//!        "mod_matrix": [24 numbers], "lfo_steps": […], "lfo_draw": […],
//!        "wt_user": […], "mod_rec": […],
//!        "scenes": [null, {"filter_cutoff": …, …}, null, null]},
//!       … layers B to D …
//!     ],
//!     "tail": "<base64>"
//!   }
//!
//! `meta` comes first, so a library lists a folder by reading the start of
//! each file (`readMeta`). Layer A and every layer that is on hold all of
//! their parameters: a later build that changes a default does not change
//! the sound. A layer that is off holds what is not its default. The
//! parameters of the engine as a whole (param.SHARED_IDS) are layer A's.
//! `tail` is what follows the scenes in a CLAP state (the MSEG shapes, the
//! sequencer patterns and what comes after them), in the binary sections
//! that carry their own versions.
//!
//! Reading checks every value against its spec: a name this build does not
//! know is left out, a value outside its range is clamped, a whole one
//! rounded, one that is no finite number gets the default; each is told in
//! the `Report`. A file of a newer version loads what this build knows.
//! Renamed parameters of a later version go into `RENAMES`; `migrateName`
//! takes an older file's names to the current ones.
//!
//! Not for the audio thread: it allocates.

const std = @import("std");
const param = @import("../engine/param.zig");
const genome = @import("../engine/genome.zig");
const scenes_mod = @import("../engine/scenes.zig");
const preset_migration = @import("../engine/preset_migration.zig");
const sample_names = @import("sample_names.zig");
const taxonomy = @import("taxonomy.zig");

/// One more with each change of what a file says, in the order the changes
/// reach main: a file must never carry a higher number than a step it has
/// not had. 3 is the formant filter's values (WP-513).
pub const VERSION: u32 = 3;
/// The first version whose values are those of the formant filter of now.
/// The plugin's state counts by itself (preset_migration.FORMANT_SCHEMA).
const FORMANT_FORMAT: u32 = 3;
pub const KEY = "worldsynth_preset";
pub const EXTENSION = ".wsp";
pub const LAYERS = param.LAYER_COUNT;
pub const SCENES = 4;
pub const SCENE_VALUES = scenes_mod.BATCH_COUNT;

pub const Error = error{
    /// Not JSON, or JSON that is not a WorldSynth preset.
    NotAPreset,
    OutOfMemory,
};

// ── Names ────────────────────────────────────────────────────────────

const NamedId = struct { []const u8, u16 };

/// Every named parameter by its name.
const by_name = blk: {
    @setEvalBranchQuota(200_000);
    const fields = std.meta.fields(param.ParamID);
    var kvs: [fields.len]NamedId = undefined;
    for (fields, 0..) |f, i| kvs[i] = .{ f.name, f.value };
    break :blk std.StaticStringMap(u16).initComptime(kvs);
};

pub fn idOfName(name: []const u8) ?param.ParamID {
    const id = by_name.get(name) orelse return null;
    return @enumFromInt(id);
}

/// The blocks of numbers without a name (param.RAW_STATE_RANGES), each by
/// the name it has in a preset.
pub const RawBlock = struct { name: []const u8, base: u16, count: u16 };
pub const RAW_BLOCKS = [_]RawBlock{
    .{ .name = "mod_matrix", .base = param.MOD_MATRIX_BASE, .count = param.MOD_MATRIX_SLOT_COUNT * param.MOD_MATRIX_SLOT_STRIDE },
    .{ .name = "lfo_steps", .base = param.LFO_STEP_BASE, .count = param.LFO_STEP_COUNT },
    .{ .name = "lfo_draw", .base = param.LFO_DRAW_BASE, .count = param.LFO_DRAW_COUNT },
    .{ .name = "wt_user", .base = param.WT_USER_BASE, .count = param.WT_USER_KEYS * param.WT_USER_HARMONICS },
    .{ .name = "mod_rec", .base = param.MOD_REC_BASE, .count = 3 * param.MOD_REC_KNOTS },
    .{ .name = "genome", .base = param.GENOME_BASE, .count = param.GENOME_COUNT },
};
comptime {
    // A raw block the engine adds without a name here would be lost in a preset.
    if (RAW_BLOCKS.len != param.RAW_STATE_RANGES.len) @compileError("a raw block of param.RAW_STATE_RANGES has no name in the preset format");
    for (param.RAW_STATE_RANGES) |range| {
        var found = false;
        for (RAW_BLOCKS) |b| {
            if (b.base == range[0] and b.count == range[1]) found = true;
        }
        if (!found) @compileError("a raw block of param.RAW_STATE_RANGES has no name in the preset format");
    }
}

/// Whether a number is a parameter of the engine as a whole (param.SHARED_IDS).
const SHARED = blk: {
    var mask = [_]bool{false} ** param.PARAM_COUNT;
    for (param.SHARED_IDS) |id| mask[@intFromEnum(id)] = true;
    break :blk mask;
};

/// Whether a layer of the file names `name` among its parameters.
fn namesParam(root: std.json.Value, name: []const u8) bool {
    const layers = root.object.get("layers") orelse return false;
    if (layers != .array) return false;
    for (layers.array.items) |layer| {
        if (layer != .object) continue;
        const params = layer.object.get("params") orelse continue;
        if (params == .object and params.object.contains(name)) return true;
    }
    return false;
}

/// The parameters of a scene, in the order of its values.
pub const SCENE_IDS = scenes_mod.CONTINUOUS_IDS ++ scenes_mod.DISCRETE_IDS;
comptime {
    if (SCENE_IDS.len != SCENE_VALUES) @compileError("scene values and their parameters differ");
}

/// A parameter renamed in a later version of the format: files older than
/// `since` name it `from`.
pub const Rename = struct { since: u32, from: []const u8, to: []const u8 };
/// None yet: version 2 is the first that names parameters.
pub const RENAMES = [_]Rename{};

/// The name of today for a name a file of `version` uses.
pub fn migrateName(table: []const Rename, version: u32, name: []const u8) []const u8 {
    var current = name;
    for (table) |r| {
        if (version < r.since and std.mem.eql(u8, current, r.from)) current = r.to;
    }
    return current;
}

/// A parameter whose meaning changed in a later version of the format:
/// files older than `since` hold values that `apply` turns into today's.
/// `apply` gets every value of a layer, or of a scene laid over its layer
/// (the numbers the scene does not hold are the layer's), and changes
/// them in place.
pub const ValueStep = struct { since: u32, apply: *const fn (*[param.PARAM_COUNT]f64) void };
pub const VALUE_STEPS = [_]ValueStep{
    // Version 3 (WP-513, WP-444): the voice's formant filter takes its vowel
    // from the morph, its place from the cutoff and its sharpness from the
    // resonance; one formula with the plugin's state (preset_migration).
    .{ .since = FORMANT_FORMAT, .apply = &formantValues },
};

fn formantValues(values: *[param.PARAM_COUNT]f64) void {
    preset_migration.migrate_formant_values(f64, values);
}

/// The values of `doc` as today's, by the steps of `table` its version is
/// older than: each layer, then each saved scene over its layer. A scene
/// keeps holding only what it held. Returns whether a value changed: a file
/// the steps leave as it is (no formant filter) has nothing to tell.
pub fn migrateValues(table: []const ValueStep, doc: *Document) bool {
    var changed = false;
    for (table) |step| {
        if (doc.version >= step.since) continue;
        for (&doc.layers) |*layer| {
            const before = layer.values;
            step.apply(&layer.values);
            for (before, layer.values) |was, is| changed = changed or !bitsEqual(was, is);
            for (&layer.scenes) |*slot| {
                const scene = if (slot.*) |*sc| sc else continue;
                var whole = before;
                for (SCENE_IDS, scene) |id, v| whole[@intFromEnum(id)] = v;
                step.apply(&whole);
                for (SCENE_IDS, scene) |id, *v| {
                    changed = changed or !bitsEqual(v.*, whole[@intFromEnum(id)]);
                    v.* = whole[@intFromEnum(id)];
                }
            }
        }
    }
    return changed;
}

// ── Meta ─────────────────────────────────────────────────────────────

pub const NAME_MAX: usize = 64;
pub const AUTHOR_MAX: usize = 64;
pub const BUILD_MAX: usize = 64;
pub const DESCRIPTION_MAX: usize = 1024;

pub const Meta = struct {
    name: []const u8 = "",
    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    author: []const u8 = "",
    description: []const u8 = "",
    /// Seconds since 1970.
    created: i64 = 0,
    modified: i64 = 0,
    /// What the sound plays (taxonomy.FAMILIES ids); written from the
    /// parameters, read for the list.
    engines: []const []const u8 = &.{},
    /// What it sounds like (#201, presets/character.zig), each 0 to 1 in
    /// the order of CHARACTER_AXES; null: not analysed. Measured on a take
    /// by the preset tool; a save from the engine drops it (the sound changed).
    character: ?[CHARACTER_AXES.len]f64 = null,
    /// Stereo width 0 (mono) to 1 (independent channels) and the rate of
    /// its periodic modulation in Hz (0: none), measured with `character`
    /// (presets/character.zig) and written in its object; null: not
    /// analysed. Not radar axes: the browser shows them as numbers. A
    /// build that does not know them passes them by, so no new version.
    width: ?f64 = null,
    mod_rate_hz: ?f64 = null,
    /// The numbers behind the axes, of the same take and in the same object:
    /// the centroid of the spectrum in Hz, its flatness (0 tonal, 1 noise)
    /// and the frequency below which 85 % of its power lies.
    centroid_hz: ?f64 = null,
    flatness: ?f64 = null,
    rolloff_hz: ?f64 = null,
    /// The build whose held note of it was silent, so that this build does
    /// not measure it at every start; empty: none was. Written in the object
    /// of `character`, alone or beside the one its sound had before.
    silent_in: []const u8 = "",

    /// What was measured of it, together; null: not analysed.
    pub fn analysis(self: *const Meta) ?Analysis {
        return .{
            .axes = self.character orelse return null,
            .width = self.width,
            .mod_rate_hz = self.mod_rate_hz,
            .centroid_hz = self.centroid_hz,
            .flatness = self.flatness,
            .rolloff_hz = self.rolloff_hz,
        };
    }

    pub fn setAnalysis(self: *Meta, found: ?Analysis) void {
        self.character = if (found) |a| a.axes else null;
        self.width = if (found) |a| a.width else null;
        self.mod_rate_hz = if (found) |a| a.mod_rate_hz else null;
        self.centroid_hz = if (found) |a| a.centroid_hz else null;
        self.flatness = if (found) |a| a.flatness else null;
        self.rolloff_hz = if (found) |a| a.rolloff_hz else null;
        self.silent_in = "";
    }
};

/// The `character` object of a file: the axes, and the other numbers where
/// the analysis knew them.
pub const Analysis = struct {
    axes: [CHARACTER_AXES.len]f64,
    width: ?f64 = null,
    mod_rate_hz: ?f64 = null,
    centroid_hz: ?f64 = null,
    flatness: ?f64 = null,
    rolloff_hz: ?f64 = null,

    /// An older analysis did not know all of them.
    pub fn isComplete(self: Analysis) bool {
        return self.width != null and self.mod_rate_hz != null and
            self.centroid_hz != null and self.flatness != null and self.rolloff_hz != null;
    }
};

/// The axes of `Meta.character`, as the file names them.
pub const CHARACTER_AXES = [_][]const u8{ "brightness", "warmth", "movement", "richness", "attack" };

// ── Report ───────────────────────────────────────────────────────────

pub const IssueKind = enum {
    /// A parameter this build does not know (left out).
    unknown_param,
    /// Outside its range (clamped).
    out_of_range,
    /// A whole parameter with a fraction (rounded).
    not_whole,
    /// No finite number (the default).
    not_a_number,
    /// A parameter of the engine as a whole under another layer than A (left out).
    shared_on_layer,
    /// A block of numbers of another length (what fits is taken).
    raw_length,
    /// A member the format does not have (left out).
    unknown_field,
    /// A meta member of the wrong kind (left out).
    bad_meta,
    /// A scene that is no object of numbers (left empty).
    bad_scene,
    /// A tail that is no base64 (the defaults).
    bad_tail,
    /// More layers than the engine has (left out).
    extra_layer,
    /// Written by a newer version of the format.
    newer_format,
    /// A sound file whose name leaves the bank's folder or is none (left
    /// out). `value` is the oscillator, 0 to 2.
    bad_sample,
    /// A sound file the bank does not have: the oscillator plays none.
    /// `value` is the oscillator, 0 to 2.
    missing_sample,
};

pub const Issue = struct {
    kind: IssueKind,
    layer: u8 = 0,
    name_buf: [48]u8 = undefined,
    name_len: u8 = 0,
    /// The value as read (out_of_range, not_whole).
    value: f64 = 0,

    pub fn name(self: *const Issue) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const Report = struct {
    pub const MAX = 64;
    issues: [MAX]Issue = undefined,
    /// How many are kept (at most MAX).
    kept: usize = 0,
    /// How many there were.
    count: usize = 0,
    /// The file's version when its values were turned into today's
    /// (VALUE_STEPS), 0 otherwise. No issue: it plays as it did.
    migrated_from: u32 = 0,

    pub fn add(self: *Report, kind: IssueKind, layer: usize, name: []const u8, value: f64) void {
        self.count += 1;
        if (self.kept == MAX) return;
        var issue = Issue{ .kind = kind, .layer = @intCast(@min(layer, 255)), .value = value };
        // A longer name is cut between two characters.
        var n = @min(name.len, issue.name_buf.len);
        while (n > 0 and n < name.len and name[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(issue.name_buf[0..n], name[0..n]);
        issue.name_len = @intCast(n);
        self.issues[self.kept] = issue;
        self.kept += 1;
    }

    pub fn list(self: *const Report) []const Issue {
        return self.issues[0..self.kept];
    }

    pub fn countOf(self: *const Report, kind: IssueKind) usize {
        var n: usize = 0;
        for (self.list()) |issue| {
            if (issue.kind == kind) n += 1;
        }
        return n;
    }
};

// ── The document ─────────────────────────────────────────────────────

pub const Layer = struct {
    /// Every value of the layer: what the file says, the default for the rest.
    values: [param.PARAM_COUNT]f64,
    /// The scenes the file holds (null: not saved).
    scenes: [SCENES]?[SCENE_VALUES]f64,
};

/// A preset as read: owns its memory (`deinit`).
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    version: u32,
    meta: Meta,
    layers: [LAYERS]Layer,
    /// The sections behind the scenes, as the file has them.
    tail: []const u8,
    /// The sound files it names, below the `samples` folder of its bank.
    samples: sample_names.Names = sample_names.NONE,
    /// What the engine reads: `tail`, and after `placeSamples` the paths of
    /// the sound files in it. Those belong to this machine and are not
    /// written back.
    engine_tail: []const u8 = &.{},

    pub fn deinit(self: *Document) void {
        var arena = self.arena;
        arena.deinit();
    }

    /// Looks for the named sound files in `banks`, in their order, before
    /// the engine is given `engine_tail`. `report` is told those that are
    /// in none.
    pub fn placeSamples(self: *Document, banks: []const []const u8, report: *Report) Error!void {
        var named = false;
        for (self.samples) |row| for (row) |name| {
            named = named or name != null;
        };
        if (!named) return;
        var missing: [LAYERS][sample_names.OSCS]bool = undefined;
        self.engine_tail = try sample_names.intoTail(self.arena.allocator(), self.tail, &self.samples, banks, &missing);
        for (missing, self.samples, 0..) |row, names, layer| for (row, names, 0..) |gone, name, osc| {
            if (gone) report.add(.missing_sample, layer, name.?, @floatFromInt(osc));
        };
    }
};

/// A preset from its JSON text. `report` is told what was not taken as it
/// stands. Errors only for text that is no preset at all.
pub fn parse(allocator: std.mem.Allocator, text: []const u8, report: *Report) Error!*Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const doc = try a.create(Document);
    doc.* = .{ .arena = undefined, .version = 0, .meta = .{}, .layers = undefined, .tail = &.{} };
    for (&doc.layers, 0..) |*layer, i| {
        layer.values = param.ParamSnapshot.init_defaults_of(i).values;
        layer.scenes = .{null} ** SCENES;
    }

    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotAPreset,
    };
    if (root != .object) return error.NotAPreset;
    const version_value = root.object.get(KEY) orelse return error.NotAPreset;
    doc.version = switch (version_value) {
        .integer => |v| if (v >= 2 and v <= std.math.maxInt(u32)) @intCast(v) else return error.NotAPreset,
        else => return error.NotAPreset,
    };
    if (doc.version > VERSION) report.add(.newer_format, 0, "", @floatFromInt(doc.version));
    // A parameter added later whose default is not the sound of then: a
    // file that names it in none of its layers (layer A holds every
    // parameter, so a file of now names it there) was written before it.
    for (param.ADDED_LATER) |added| {
        if (namesParam(root, @tagName(added.id))) continue;
        for (&doc.layers) |*layer| layer.values[@intFromEnum(added.id)] = added.value;
    }

    var it = root.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, KEY)) continue;
        if (std.mem.eql(u8, key, "meta")) {
            doc.meta = try readMetaValue(a, value, report);
        } else if (std.mem.eql(u8, key, "layers")) {
            if (value != .array) {
                report.add(.unknown_field, 0, "layers", 0);
                continue;
            }
            for (value.array.items, 0..) |layer_value, i| {
                if (i >= LAYERS) {
                    report.add(.extra_layer, i, "", 0);
                    continue;
                }
                readLayer(doc, i, layer_value, report);
            }
        } else if (std.mem.eql(u8, key, "tail")) {
            doc.tail = try readTail(a, value, report);
            doc.engine_tail = doc.tail;
        } else {
            report.add(.unknown_field, 0, key, 0);
        }
    }
    if (migrateValues(&VALUE_STEPS, doc)) report.migrated_from = doc.version;
    doc.arena = arena;
    return doc;
}

fn readMetaValue(a: std.mem.Allocator, value: std.json.Value, report: *Report) Error!Meta {
    var meta = Meta{};
    if (value != .object) {
        report.add(.bad_meta, 0, "meta", 0);
        return meta;
    }
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "name")) {
            meta.name = stringOr(v, report, key, NAME_MAX);
        } else if (std.mem.eql(u8, key, "category")) {
            meta.category = stringOr(v, report, key, taxonomy.TAG_MAX);
        } else if (std.mem.eql(u8, key, "author")) {
            meta.author = stringOr(v, report, key, AUTHOR_MAX);
        } else if (std.mem.eql(u8, key, "description")) {
            meta.description = stringOr(v, report, key, DESCRIPTION_MAX);
        } else if (std.mem.eql(u8, key, "created")) {
            meta.created = secondsOr(v, report, key);
        } else if (std.mem.eql(u8, key, "modified")) {
            meta.modified = secondsOr(v, report, key);
        } else if (std.mem.eql(u8, key, "tags")) {
            meta.tags = try stringsOr(a, v, report, key);
        } else if (std.mem.eql(u8, key, "engines")) {
            meta.engines = try stringsOr(a, v, report, key);
        } else if (std.mem.eql(u8, key, "character")) {
            const silent_in = if (v == .object) v.object.get("silent_in") else null;
            if (silent_in) |build| meta.silent_in = stringOr(build, report, "silent_in", BUILD_MAX);
            if (silent_in == null or v.object.count() > 1) meta.character = characterOr(v, report);
            if (meta.character != null) {
                meta.width = rangedOr(v.object.get("width"), 0, 1, report, "width");
                meta.mod_rate_hz = rangedOr(v.object.get("mod_rate_hz"), 0, MOD_RATE_MAX_HZ, report, "mod_rate_hz");
                meta.centroid_hz = rangedOr(v.object.get("centroid_hz"), 0, SPECTRUM_MAX_HZ, report, "centroid_hz");
                meta.flatness = rangedOr(v.object.get("flatness"), 0, 1, report, "flatness");
                meta.rolloff_hz = rangedOr(v.object.get("rolloff_hz"), 0, SPECTRUM_MAX_HZ, report, "rolloff_hz");
            }
        } else {
            report.add(.unknown_field, 0, key, 0);
        }
    }
    return meta;
}

/// Five numbers 0 to 1 by the names of CHARACTER_AXES; null when any is missing or none.
fn characterOr(v: std.json.Value, report: *Report) ?[CHARACTER_AXES.len]f64 {
    if (v == .null) return null;
    if (v != .object) {
        report.add(.bad_meta, 0, "character", 0);
        return null;
    }
    var out: [CHARACTER_AXES.len]f64 = undefined;
    for (CHARACTER_AXES, &out) |axis, *value| {
        const number = numberOf(v.object.get(axis) orelse .null) orelse {
            report.add(.bad_meta, 0, "character", 0);
            return null;
        };
        if (!(number >= 0 and number <= 1)) {
            report.add(.bad_meta, 0, "character", number);
            return null;
        }
        value.* = number;
    }
    return out;
}

/// The highest modulation rate the measurement reports (character.MOD_HI_HZ).
pub const MOD_RATE_MAX_HZ: f64 = 20;

/// The spectrum of the measurement ends here (character.Spectrum).
pub const SPECTRUM_MAX_HZ: f64 = 16000;

/// A number from `lo` to `hi`; null when absent (an older analysis) or not one.
fn rangedOr(v: ?std.json.Value, lo: f64, hi: f64, report: *Report, key: []const u8) ?f64 {
    const value = v orelse return null;
    if (value == .null) return null;
    const number = numberOf(value) orelse {
        report.add(.bad_meta, 0, key, 0);
        return null;
    };
    if (!(number >= lo and number <= hi)) {
        report.add(.bad_meta, 0, key, number);
        return null;
    }
    return number;
}

fn stringOr(v: std.json.Value, report: *Report, key: []const u8, max: usize) []const u8 {
    if (v == .string and v.string.len <= max and std.unicode.utf8ValidateSlice(v.string)) return v.string;
    report.add(.bad_meta, 0, key, 0);
    return "";
}

fn secondsOr(v: std.json.Value, report: *Report, key: []const u8) i64 {
    if (v == .integer) return v.integer;
    report.add(.bad_meta, 0, key, 0);
    return 0;
}

fn stringsOr(a: std.mem.Allocator, v: std.json.Value, report: *Report, key: []const u8) Error![]const []const u8 {
    if (v != .array) {
        report.add(.bad_meta, 0, key, 0);
        return &.{};
    }
    var out = try a.alloc([]const u8, @min(v.array.items.len, taxonomy.TAGS_PER_PRESET_MAX));
    var n: usize = 0;
    for (v.array.items) |item| {
        if (item != .string or !taxonomy.validTag(item.string)) {
            report.add(.bad_meta, 0, key, 0);
            continue;
        }
        if (n == out.len) {
            report.add(.bad_meta, 0, key, 0);
            break;
        }
        out[n] = item.string;
        n += 1;
    }
    out = out[0..n];
    return out;
}

/// A number of the file as f64; null for anything else.
fn numberOf(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

/// The range of a gene in the block `genome`: the partials, then the controls.
fn geneRange(k: usize) genome.GeneRange {
    return if (k < genome.PARTIALS) genome.PARTIAL_RANGE else genome.CONTROL_RANGES[k - genome.PARTIALS];
}

/// A named parameter's value as the engine may take it: clamped into its
/// range, whole ones rounded; null (keep the default) for no finite number.
fn checkedValue(id: param.ParamID, layer: usize, name: []const u8, raw: ?f64, report: *Report) ?f64 {
    const v = raw orelse {
        report.add(.not_a_number, layer, name, 0);
        return null;
    };
    if (!std.math.isFinite(v)) {
        report.add(.not_a_number, layer, name, 0);
        return null;
    }
    const s = param.spec(id);
    var out = v;
    if (out < s.min or out > s.max) {
        report.add(.out_of_range, layer, name, v);
        out = std.math.clamp(out, s.min, s.max);
    }
    if (s.whole and out != @round(out)) {
        report.add(.not_whole, layer, name, v);
        out = @round(out);
    }
    return out;
}

fn readLayer(doc: *Document, layer: usize, value: std.json.Value, report: *Report) void {
    if (value != .object) {
        report.add(.unknown_field, layer, "layer", 0);
        return;
    }
    const values = &doc.layers[layer].values;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "params")) {
            if (v != .object) {
                report.add(.unknown_field, layer, key, 0);
                continue;
            }
            var params = v.object.iterator();
            while (params.next()) |p| {
                const name = migrateName(&RENAMES, doc.version, p.key_ptr.*);
                const id = idOfName(name) orelse {
                    report.add(.unknown_param, layer, name, 0);
                    continue;
                };
                if (layer > 0 and SHARED[@intFromEnum(id)]) {
                    report.add(.shared_on_layer, layer, name, 0);
                    continue;
                }
                if (checkedValue(id, layer, name, numberOf(p.value_ptr.*), report)) |checked| values[@intFromEnum(id)] = checked;
            }
        } else if (std.mem.eql(u8, key, "samples")) {
            readSamples(&doc.samples[layer], layer, v, report);
        } else if (std.mem.eql(u8, key, "scenes")) {
            // After the layer's own values, wherever it stands (below).
        } else if (rawBlockOf(key)) |block| {
            if (v != .array) {
                report.add(.raw_length, layer, key, 0);
                continue;
            }
            if (v.array.items.len != block.count) report.add(.raw_length, layer, key, @floatFromInt(v.array.items.len));
            for (v.array.items[0..@min(v.array.items.len, block.count)], 0..) |item, k| {
                const number = numberOf(item) orelse std.math.nan(f64);
                if (!std.math.isFinite(number)) {
                    report.add(.not_a_number, layer, key, @floatFromInt(k));
                    // A route whose amount is not known moves nothing: the
                    // default amount belongs to the default route.
                    if (param.is_route_amount(block.base + k)) values[block.base + k] = 0.0;
                    continue;
                }
                // The amount of a route has a range as a named parameter has,
                // and so has a gene.
                const held = if (block.base == param.GENOME_BASE) std.math.clamp(number, geneRange(k).min, geneRange(k).max) else param.within_range(block.base + k, number) orelse continue;
                if (held != number) report.add(.out_of_range, layer, key, number);
                values[block.base + k] = held;
            }
        } else {
            report.add(.unknown_field, layer, key, 0);
        }
    }
    // A scene names what it changes; the rest is the layer's own value,
    // so the scenes are read after the values whatever the order of the file.
    if (value.object.get("scenes")) |scenes| readScenes(doc, layer, scenes, report);
}

/// The files of a layer's oscillators: a name or null each.
fn readSamples(out: *[sample_names.OSCS]?[]const u8, layer: usize, v: std.json.Value, report: *Report) void {
    if (v != .array) {
        report.add(.bad_sample, layer, "samples", 0);
        return;
    }
    for (v.array.items, 0..) |item, osc| {
        if (item == .null) continue;
        const name = if (item == .string) item.string else "samples";
        if (osc >= out.len or item != .string or !sample_names.valid(name)) {
            report.add(.bad_sample, layer, name, @floatFromInt(osc));
            continue;
        }
        out[osc] = name;
    }
}

fn rawBlockOf(name: []const u8) ?RawBlock {
    for (RAW_BLOCKS) |b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

fn readScenes(doc: *Document, layer: usize, v: std.json.Value, report: *Report) void {
    if (v != .array) {
        report.add(.bad_scene, layer, "scenes", 0);
        return;
    }
    for (v.array.items, 0..) |scene_value, idx| {
        if (idx >= SCENES) {
            report.add(.bad_scene, layer, "scenes", @floatFromInt(idx));
            break;
        }
        if (scene_value == .null) continue;
        if (scene_value != .object) {
            report.add(.bad_scene, layer, "scenes", @floatFromInt(idx));
            continue;
        }
        // What a scene does not name is the layer's own value.
        var scene: [SCENE_VALUES]f64 = undefined;
        inline for (SCENE_IDS, 0..) |id, k| scene[k] = doc.layers[layer].values[@intFromEnum(id)];
        var it = scene_value.object.iterator();
        while (it.next()) |entry| {
            const name = migrateName(&RENAMES, doc.version, entry.key_ptr.*);
            const k = sceneIndexOf(name) orelse {
                report.add(.unknown_param, layer, name, 0);
                continue;
            };
            if (checkedValue(SCENE_IDS[k], layer, name, numberOf(entry.value_ptr.*), report)) |checked| scene[k] = checked;
        }
        doc.layers[layer].scenes[idx] = scene;
    }
}

fn sceneIndexOf(name: []const u8) ?usize {
    const id = idOfName(name) orelse return null;
    for (SCENE_IDS, 0..) |scene_id, k| {
        if (scene_id == id) return k;
    }
    return null;
}

fn readTail(a: std.mem.Allocator, v: std.json.Value, report: *Report) Error![]const u8 {
    if (v != .string) {
        report.add(.bad_tail, 0, "tail", 0);
        return &.{};
    }
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(v.string) catch {
        report.add(.bad_tail, 0, "tail", 0);
        return &.{};
    };
    const out = try a.alloc(u8, size);
    decoder.decode(out, v.string) catch {
        report.add(.bad_tail, 0, "tail", 0);
        return &.{};
    };
    return out;
}

// ── Meta alone ───────────────────────────────────────────────────────

pub const MetaOnly = struct {
    arena: std.heap.ArenaAllocator,
    version: u32,
    meta: Meta,

    pub fn deinit(self: *MetaOnly) void {
        self.arena.deinit();
    }
};

/// The version and meta of a preset, read from the start of the text: the
/// parameters after them are not parsed. Error for text that is no
/// version-2 preset (an older file has no meta).
pub fn readMeta(allocator: std.mem.Allocator, text: []const u8) Error!MetaOnly {
    var out = MetaOnly{ .arena = std.heap.ArenaAllocator.init(allocator), .version = 0, .meta = .{} };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var scanner = std.json.Scanner.initCompleteInput(a, text);
    if ((scanner.next() catch return error.NotAPreset) != .object_begin) return error.NotAPreset;
    var have_meta = false;
    while (true) {
        const token = scanner.nextAlloc(a, .alloc_if_needed) catch return error.NotAPreset;
        const key = switch (token) {
            .string, .allocated_string => |s| s,
            .object_end => break,
            else => return error.NotAPreset,
        };
        if (std.mem.eql(u8, key, KEY)) {
            const v = std.json.innerParse(u32, a, &scanner, .{ .max_value_len = 64 }) catch return error.NotAPreset;
            if (v < 2) return error.NotAPreset;
            out.version = v;
        } else if (std.mem.eql(u8, key, "meta")) {
            const value = std.json.innerParse(std.json.Value, a, &scanner, .{ .max_value_len = std.json.default_max_value_len }) catch return error.NotAPreset;
            var report = Report{};
            out.meta = try readMetaValue(a, value, &report);
            have_meta = true;
        } else {
            scanner.skipValue() catch return error.NotAPreset;
        }
        if (out.version != 0 and have_meta) break;
    }
    if (out.version == 0) return error.NotAPreset;
    return out;
}

/// Whether bytes are (likely) a version-2 preset: JSON, not the binary state.
pub fn looksLikeJson(bytes: []const u8) bool {
    for (bytes) |c| {
        switch (c) {
            ' ', '\t', '\r', '\n' => continue,
            '{' => return true,
            else => return false,
        }
    }
    return false;
}

// ── Writing ──────────────────────────────────────────────────────────

pub const Source = struct {
    /// The values of each layer, A first.
    layers: [LAYERS]*const [param.PARAM_COUNT]f64,
    /// The saved scenes of each layer (null: none saved there).
    scenes: [LAYERS][SCENES]?*const [SCENE_VALUES]f64,
    /// The binary sections after the scenes (clap_state.Tail.write).
    tail: []const u8,
    /// The sound files of each layer's oscillators that a bank has.
    samples: sample_names.Names = sample_names.NONE,
    meta: Meta,
};

/// The scenes of a scene manager as `Source.scenes` takes them.
pub fn scenesOf(manager: *const scenes_mod.SceneManager) [SCENES]?*const [SCENE_VALUES]f64 {
    var out: [SCENES]?*const [SCENE_VALUES]f64 = .{null} ** SCENES;
    for (0..SCENES) |idx| {
        if (manager.saved[idx]) out[idx] = &manager.scenes[idx].values;
    }
    return out;
}

/// The family ids of what the layers play (Meta.engines), in `out`.
pub fn enginesOf(layers: [LAYERS]*const [param.PARAM_COUNT]f64, out: *[taxonomy.FAMILIES.len][]const u8) []const []const u8 {
    const bits = taxonomy.enginesPlayed(&layers);
    var n: usize = 0;
    for (taxonomy.FAMILIES, 0..) |f, i| {
        if (bits & (@as(u32, 1) << @intCast(i)) == 0) continue;
        out[n] = f.id;
        n += 1;
    }
    return out[0..n];
}

fn writeNumber(w: *std.Io.Writer, v: f64) !void {
    // Shortest text that reads back to the same bits; a value that is no
    // number cannot be in JSON and never in a state (the engine sanitises).
    if (!std.math.isFinite(v)) return w.writeAll("0");
    if (v == @trunc(v) and @abs(v) < 1e15) {
        // Whole values without a point: "3", "-1", "0" (and -0 as 0).
        return w.print("{d}", .{@as(i64, @intFromFloat(v))});
    }
    try w.print("{d}", .{v});
}

fn writeStrings(w: *std.Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{f}", .{std.json.fmt(item, .{})});
    }
    try w.writeByte(']');
}

fn bitsEqual(a: f64, b: f64) bool {
    return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

/// Whether a layer is written whole: layer A, and every layer that is on.
fn writtenWhole(layer: usize, values: *const [param.PARAM_COUNT]f64) bool {
    return layer == 0 or values[@intFromEnum(param.ParamID.layer_on)] >= 0.5;
}

/// The preset as JSON text, one parameter a line (it is read and compared
/// as text). -0 is written 0.
pub fn write(w: *std.Io.Writer, src: *const Source) !void {
    const m = &src.meta;
    try w.print("{{\n  \"{s}\": {d},\n  \"meta\": {{\n", .{ KEY, VERSION });
    try w.print("    \"name\": {f},\n", .{std.json.fmt(m.name, .{})});
    try w.print("    \"category\": {f},\n", .{std.json.fmt(m.category, .{})});
    try w.writeAll("    \"tags\": ");
    try writeStrings(w, m.tags);
    try w.print(",\n    \"author\": {f},\n", .{std.json.fmt(m.author, .{})});
    try w.print("    \"description\": {f},\n", .{std.json.fmt(m.description, .{})});
    try w.print("    \"created\": {d},\n    \"modified\": {d},\n", .{ m.created, m.modified });
    try w.writeAll("    \"engines\": ");
    try writeStrings(w, m.engines);
    if (m.analysis() != null or m.silent_in.len > 0) try writeCharacter(w, m.analysis(), m.silent_in);
    try w.writeAll("\n  },\n  \"layers\": [\n");

    const fields = comptime std.meta.fields(param.ParamID);
    for (src.layers, 0..) |values, layer| {
        const whole = writtenWhole(layer, values);
        const defaults = param.ParamSnapshot.init_defaults_of(layer).values;
        try w.writeAll("    {\n      \"params\": {");
        var first = true;
        inline for (fields) |f| {
            const id = f.value;
            const skip = (layer > 0 and SHARED[id]) or
                (!whole and bitsEqual(values[id], defaults[id]));
            if (!skip) {
                try w.writeAll(if (first) "\n" else ",\n");
                first = false;
                try w.print("        \"{s}\": ", .{f.name});
                try writeNumber(w, values[id]);
            }
        }
        try w.writeAll(if (first) "}" else "\n      }");
        for (RAW_BLOCKS) |block| {
            const slice = values[block.base..][0..block.count];
            if (!whole) {
                var differs = false;
                for (slice, defaults[block.base..][0..block.count]) |v, d| differs = differs or !bitsEqual(v, d);
                if (!differs) continue;
            }
            try w.print(",\n      \"{s}\": [", .{block.name});
            for (slice, 0..) |v, k| {
                if (k > 0) try w.writeAll(", ");
                try writeNumber(w, v);
            }
            try w.writeByte(']');
        }
        const samples = src.samples[layer];
        if (samples[0] != null or samples[1] != null or samples[2] != null) {
            try w.print(",\n      \"samples\": {f}", .{std.json.fmt(samples, .{})});
        }
        const scenes = src.scenes[layer];
        var any_scene = false;
        for (scenes) |s| any_scene = any_scene or s != null;
        if (any_scene) {
            try w.writeAll(",\n      \"scenes\": [");
            for (scenes, 0..) |maybe, idx| {
                if (idx > 0) try w.writeByte(',');
                const scene = maybe orelse {
                    try w.writeAll("\n        null");
                    continue;
                };
                try w.writeAll("\n        {");
                inline for (SCENE_IDS, 0..) |id, k| {
                    if (k > 0) try w.writeAll(", ");
                    try w.print("\"{s}\": ", .{@tagName(id)});
                    try writeNumber(w, scene[k]);
                }
                try w.writeByte('}');
            }
            try w.writeAll("\n      ]");
        }
        try w.writeAll(if (layer + 1 < LAYERS) "\n    },\n" else "\n    }\n");
    }
    try w.writeAll("  ],\n  \"tail\": \"");
    var chunk: [3 * 256]u8 = undefined;
    var encoded: [4 * 256]u8 = undefined;
    var at: usize = 0;
    while (at < src.tail.len) {
        const n = @min(chunk.len, src.tail.len - at);
        @memcpy(chunk[0..n], src.tail[at..][0..n]);
        try w.writeAll(std.base64.standard.Encoder.encode(&encoded, chunk[0..n]));
        at += n;
    }
    try w.writeAll("\"\n}\n");
}

/// A document as a Source, with `meta` (to write it back changed).
pub fn sourceOfDocument(doc: *const Document, meta: Meta) Source {
    var src = Source{ .layers = undefined, .scenes = undefined, .tail = doc.tail, .samples = doc.samples, .meta = meta };
    for (&src.layers, &src.scenes, &doc.layers) |*values, *scenes, *layer| {
        values.* = &layer.values;
        for (scenes, &layer.scenes) |*to, *scene| to.* = if (scene.*) |*s| s else null;
    }
    return src;
}

const CHARACTER_LINE = ",\n    \"character\": {";

fn writeCharacter(w: *std.Io.Writer, found: ?Analysis, silent_in: []const u8) !void {
    try w.writeAll(CHARACTER_LINE);
    if (found) |a| {
        for (CHARACTER_AXES, a.axes, 0..) |axis, value, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("\"{s}\": {d:.4}", .{ axis, value });
        }
        if (a.width) |v| try w.print(", \"width\": {d:.4}", .{v});
        if (a.mod_rate_hz) |v| try w.print(", \"mod_rate_hz\": {d:.4}", .{v});
        if (a.centroid_hz) |v| try w.print(", \"centroid_hz\": {d:.1}", .{v});
        if (a.flatness) |v| try w.print(", \"flatness\": {d:.5}", .{v});
        if (a.rolloff_hz) |v| try w.print(", \"rolloff_hz\": {d:.1}", .{v});
        if (silent_in.len > 0) try w.writeAll(", ");
    }
    if (silent_in.len > 0) try w.print("\"silent_in\": {f}", .{std.json.fmt(silent_in, .{})});
    try w.writeByte('}');
}

/// `text`, as `write` lays it out, with its character set to `a` and the
/// build it is silent in to `silent_in` (one of them is given), and every
/// other byte as it was: what this build does not know, or would clamp,
/// stays. NotAPreset when the text is laid out otherwise.
pub fn withCharacter(allocator: std.mem.Allocator, text: []const u8, a: ?Analysis, silent_in: []const u8) Error![]u8 {
    // A line break inside a string is escaped: only the meta has this line.
    const engines_line = "\n    \"engines\": [";
    const start = std.mem.indexOf(u8, text, engines_line) orelse return error.NotAPreset;
    const after = std.mem.indexOfPos(u8, text, start, "]") orelse return error.NotAPreset;
    const head = text[0 .. after + 1];
    var tail = text[after + 1 ..];
    if (std.mem.startsWith(u8, tail, CHARACTER_LINE)) {
        const end = std.mem.indexOfScalar(u8, tail, '}') orelse return error.NotAPreset;
        tail = tail[end + 1 ..];
    }
    if (!std.mem.startsWith(u8, tail, "\n  },\n")) return error.NotAPreset;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    out.writer.writeAll(head) catch return error.OutOfMemory;
    writeCharacter(&out.writer, a, silent_in) catch return error.OutOfMemory;
    out.writer.writeAll(tail) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `write` into memory of `allocator` (the caller frees it).
pub fn writeAlloc(allocator: std.mem.Allocator, src: *const Source) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, src) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

// ── Into the engine ──────────────────────────────────────────────────

/// Every number a whole state holds: the named parameters and the raw blocks.
pub const STATE_IDS = blk: {
    @setEvalBranchQuota(100_000);
    const fields = std.meta.fields(param.ParamID);
    var count: usize = fields.len;
    for (RAW_BLOCKS) |b| count += b.count;
    var ids: [count]param.ParamID = undefined;
    var n: usize = 0;
    for (fields) |f| {
        ids[n] = @enumFromInt(f.value);
        n += 1;
    }
    for (RAW_BLOCKS) |b| {
        for (0..b.count) |k| {
            ids[n] = @enumFromInt(b.base + k);
            n += 1;
        }
    }
    break :blk ids;
};

/// The document into states nothing renders from (the caller hands each
/// to its layer whole) and scene managers whose workers stand still.
/// Every value of a layer is set: loading defines all of it.
pub fn apply(doc: *const Document, states: [LAYERS]*param.ParamState, managers: [LAYERS]*scenes_mod.SceneManager) void {
    for (states, managers, &doc.layers) |state, manager, *layer| {
        var values: [STATE_IDS.len]f64 = undefined;
        for (STATE_IDS, 0..) |id, i| values[i] = layer.values[@intFromEnum(id)];
        state.set_param_batch(&STATE_IDS, &values);
        for (0..SCENES) |idx| {
            if (layer.scenes[idx]) |scene| {
                manager.scenes[idx].values = scene;
                manager.saved[idx] = true;
                manager.scenes[idx].active = true;
            } else {
                manager.scenes[idx] = .{};
                manager.saved[idx] = false;
            }
        }
        // The morph takes all its parameters in the new state.
        manager.take_all = true;
    }
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn testSource(layers: *[LAYERS][param.PARAM_COUNT]f64, meta: Meta) Source {
    var src = Source{ .layers = undefined, .scenes = .{.{null} ** SCENES} ** LAYERS, .tail = &.{}, .meta = meta };
    for (&src.layers, layers) |*to, *values| to.* = values;
    return src;
}

fn defaultLayers() [LAYERS][param.PARAM_COUNT]f64 {
    var layers: [LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    return layers;
}

test "format: every value written comes back to the same bits, on every layer, with scenes and tail (#184)" {
    var layers = defaultLayers();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    // Layers A and C on and changed everywhere; B off with two changes; D off at its defaults.
    layers[2][@intFromEnum(param.ParamID.layer_on)] = 1;
    for ([_]usize{ 0, 2 }) |layer| {
        inline for (std.meta.fields(param.ParamID)) |f| {
            const id: param.ParamID = @enumFromInt(f.value);
            if (layer > 0 and SHARED[f.value]) {} else if (id != .layer_on) {
                const s = param.spec(id);
                var v = s.min + (s.max - s.min) * random.float(f64);
                // A whole value is never -0 (rounding -0.3 gave it, and the
                // file writes a whole number without the sign of a zero).
                if (s.whole) v = @round(v) + 0.0;
                layers[layer][f.value] = v;
            }
        }
        for (RAW_BLOCKS) |b| {
            for (0..b.count) |k| {
                // Two of the genes go from 0 to 1.
                const low: f64 = if (b.base == param.GENOME_BASE) geneRange(k).min else -1;
                layers[layer][b.base + k] = low + random.float(f64) * (1 - low);
            }
        }
    }
    layers[1][@intFromEnum(param.ParamID.filter_cutoff)] = 321.25;
    layers[1][param.LFO_DRAW_BASE + 5] = 0.125;
    var scene: [SCENE_VALUES]f64 = undefined;
    for (&scene, 0..) |*v, k| {
        const s = param.spec(SCENE_IDS[k]);
        v.* = if (s.whole) s.max else s.min + (s.max - s.min) * 0.37;
    }
    const tail = [_]u8{ 'W', 'S', 'M', 'S', 1, 0, 0xff, 0x00, 7 };

    var src = testSource(&layers, .{ .name = "Glass \"Choir\"", .category = "pad", .tags = &.{ "airy", "wide" }, .author = "Factory", .description = "Zwei Zeilen\nmit Umlaut: äöü", .created = 1764500000, .modified = 1764500100, .engines = &.{"wavetable"}, .character = .{ 0.25, 0.5, 0.125, 1, 0 }, .width = 0.375, .mod_rate_hz = 3.5, .centroid_hz = 1234.5, .flatness = 0.0625, .rolloff_hz = 4321.5 });
    src.scenes[2][1] = &scene;
    src.tail = &tail;
    const text = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);

    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    try testing.expectEqual(VERSION, doc.version);
    for (0..LAYERS) |layer| {
        for (STATE_IDS) |id| {
            const i = @intFromEnum(id);
            if (layer > 0 and param.is_shared(i)) continue;
            if (!bitsEqual(layers[layer][i], doc.layers[layer].values[i])) {
                std.debug.print("layer {d} param {d}: wrote {d} read {d}\n", .{ layer, i, layers[layer][i], doc.layers[layer].values[i] });
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqualSlices(f64, &scene, &doc.layers[2].scenes[1].?);
    try testing.expect(doc.layers[2].scenes[0] == null);
    try testing.expect(doc.layers[0].scenes[1] == null);
    try testing.expectEqualSlices(u8, &tail, doc.tail);
    try testing.expectEqualStrings("Glass \"Choir\"", doc.meta.name);
    try testing.expectEqualStrings("Zwei Zeilen\nmit Umlaut: äöü", doc.meta.description);
    try testing.expectEqual(@as(usize, 2), doc.meta.tags.len);
    try testing.expectEqualStrings("wide", doc.meta.tags[1]);
    try testing.expectEqual(@as(i64, 1764500100), doc.meta.modified);
    try testing.expectEqualSlices(f64, &.{ 0.25, 0.5, 0.125, 1, 0 }, &doc.meta.character.?);
    try testing.expectEqual(@as(?f64, 0.375), doc.meta.width);
    try testing.expectEqual(@as(?f64, 3.5), doc.meta.mod_rate_hz);
    try testing.expectEqual(@as(?f64, 1234.5), doc.meta.centroid_hz);
    try testing.expectEqual(@as(?f64, 0.0625), doc.meta.flatness);
    try testing.expectEqual(@as(?f64, 4321.5), doc.meta.rolloff_hz);

    // The meta alone, from the start of the text.
    var meta = try readMeta(testing.allocator, text);
    defer meta.deinit();
    try testing.expectEqualStrings("pad", meta.meta.category);
    try testing.expectEqualStrings("wavetable", meta.meta.engines[0]);
}

test "format: a layer that is off holds only what is not its default; one at its defaults is nearly empty" {
    var layers = defaultLayers();
    layers[1][@intFromEnum(param.ParamID.filter_cutoff)] = 500;
    var src = testSource(&layers, .{});
    const text = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    // Layer A whole (every named parameter), B one parameter, C and D none.
    const count_a = std.meta.fields(param.ParamID).len;
    try testing.expectEqual(count_a + 1, std.mem.count(u8, text, "\n        \""));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\"params\": {}"));
    // No shared parameter under B to D.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"master_volume\""));
}

test "format: a route taken out stays out when the sound is saved and loaded, on a layer that is off, too" {
    const amount = param.MOD_MATRIX_BASE + 2;
    var values: [LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&values, 0..) |*v, i| v.* = param.ParamSnapshot.init_defaults_of(i).values;
    for ([_]usize{ 0, 2 }) |i| {
        // Every layer begins with it: the first LFO to the cutoff.
        try testing.expect(values[i][amount] != 0);
        values[i][amount] = 0;
    }
    const text = try writeAlloc(testing.allocator, &.{
        .layers = .{ &values[0], &values[1], &values[2], &values[3] },
        .scenes = .{.{null} ** SCENES} ** LAYERS,
        .tail = &.{},
        .meta = .{},
    });
    defer testing.allocator.free(text);
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    for (values, doc.layers) |was, layer| try testing.expectEqual(was[amount], layer.values[amount]);
}

test "format: a route whose amount is no number moves nothing, also in the slot a new sound has a route in" {
    const text =
        \\{"worldsynth_preset": 2, "meta": {"name": "x"}, "layers": [{"params": {}, "mod_matrix":
        \\ [1, 2, "much", 4, 3, null, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]}]}
    ;
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    const matrix = doc.layers[0].values[param.MOD_MATRIX_BASE..][0..6];
    try testing.expectEqualSlices(f64, &.{ 1, 2, 0, 4, 3, 0 }, matrix);
    try testing.expectEqual(@as(usize, 2), report.countOf(.not_a_number));
}

test "format: the amount of a route beyond its range is held at its end and reported, the others stay" {
    const text =
        \\{"worldsynth_preset": 2, "meta": {"name": "x"}, "layers": [{"params": {}, "mod_matrix":
        \\ [0, 2, 20, 1, 2, -20, 2, 0, 12, 4, 3, -0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]}]}
    ;
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    const matrix = doc.layers[0].values[param.MOD_MATRIX_BASE..][0..12];
    try testing.expectEqualSlices(f64, &.{ 0, 2, 12, 1, 2, -12, 2, 0, 12, 4, 3, -0.5 }, matrix);
    try testing.expectEqual(@as(usize, 2), report.countOf(.out_of_range));
    try testing.expectEqual(@as(usize, 2), report.count);
}

test "format: a gene beyond its range is held at its end and reported, the others stay" {
    // The fourth partial, the second (a sine series has signs) and, of the
    // controls, formant (0 to 1) and motion (-1 to 1).
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"worldsynth_preset\": 2, \"meta\": {\"name\": \"x\"}, \"layers\": [{\"params\": {}, \"genome\": [1, -3, -1, 1.5");
    for (4..genome.PARTIALS) |_| try text.appendSlice(testing.allocator, ", 0");
    try text.appendSlice(testing.allocator, ", -1, 1, -0.25, 1, -1.01]}]}");
    var report = Report{};
    const doc = try parse(testing.allocator, text.items, &report);
    defer doc.deinit();
    const genes = doc.layers[0].values[param.GENOME_BASE..][0..param.GENOME_COUNT];
    try testing.expectEqualSlices(f64, &.{ 1, -1, -1, 1, 0 }, genes[0..5]);
    try testing.expectEqualSlices(f64, &.{ -1, 1, 0, 1, -1 }, genes[genome.PARTIALS..]);
    try testing.expectEqual(@as(usize, 4), report.countOf(.out_of_range));
    try testing.expectEqual(@as(usize, 4), report.count);
}

test "format: values outside their range are clamped, whole ones rounded, unknown names left out, each reported" {
    const text =
        \\{"worldsynth_preset": 2, "meta": {"name": "x", "tags": ["warm", "Not A Tag"], "created": "yesterday", "colour": "red"},
        \\ "layers": [{"params": {"filter_cutoff": 1e9, "osc1_octave": 1.4, "osc1_level": "loud", "osc1_detune": -12.5, "no_such_param": 3},
        \\             "lfo_steps": [0.5, 0.25], "sparkle": 1},
        \\            {"params": {"master_volume": 3, "filter_cutoff": 900}},
        \\            {}, {}, {"params": {}}],
        \\ "tail": "!!not base64!!", "extra": true}
    ;
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    const a = &doc.layers[0].values;
    try testing.expectEqual(param.spec(.filter_cutoff).max, a[@intFromEnum(param.ParamID.filter_cutoff)]);
    try testing.expectEqual(@as(f64, 1), a[@intFromEnum(param.ParamID.osc1_octave)]);
    try testing.expectEqual(param.spec(.osc1_level).default, a[@intFromEnum(param.ParamID.osc1_level)]);
    try testing.expectEqual(@as(f64, -12.5), a[@intFromEnum(param.ParamID.osc1_detune)]);
    try testing.expectEqual(@as(f64, 0.5), a[param.LFO_STEP_BASE]);
    try testing.expectEqual(@as(f64, 900), doc.layers[1].values[@intFromEnum(param.ParamID.filter_cutoff)]);
    // Layer B's master volume is not layer B's: layer A keeps its own.
    try testing.expectEqual(param.spec(.master_volume).default, a[@intFromEnum(param.ParamID.master_volume)]);
    try testing.expectEqual(@as(usize, 1), report.countOf(.out_of_range));
    try testing.expectEqual(@as(usize, 1), report.countOf(.not_whole));
    try testing.expectEqual(@as(usize, 1), report.countOf(.not_a_number));
    try testing.expectEqual(@as(usize, 1), report.countOf(.unknown_param));
    try testing.expectEqual(@as(usize, 1), report.countOf(.raw_length));
    try testing.expectEqual(@as(usize, 1), report.countOf(.shared_on_layer));
    try testing.expectEqual(@as(usize, 1), report.countOf(.extra_layer));
    try testing.expectEqual(@as(usize, 1), report.countOf(.bad_tail));
    try testing.expectEqual(@as(usize, 2), report.countOf(.bad_meta)); // the tag, the date
    try testing.expectEqual(@as(usize, 3), report.countOf(.unknown_field)); // colour, sparkle, extra
    try testing.expectEqual(@as(usize, 1), doc.meta.tags.len);
}

test "format: a scene before the layer's values in the file takes them for what it does not name" {
    const text =
        \\{"worldsynth_preset": 2, "layers": [{"scenes": [{"osc1_level": 0.5}], "params": {"osc1_detune": 12.5}}]}
    ;
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    const scene = doc.layers[0].scenes[0].?;
    inline for (SCENE_IDS, 0..) |id, k| {
        if (id == .osc1_detune) try testing.expectEqual(@as(f64, 12.5), scene[k]);
        if (id == .osc1_level) try testing.expectEqual(@as(f64, 0.5), scene[k]);
    }
}

test "format: the numbers beside the axes in the character are read when there, null in an older analysis" {
    const older =
        \\{"worldsynth_preset": 2, "meta": {"name": "Old", "character": {"brightness": 0.5, "warmth": 0.5, "movement": 0.5, "richness": 0.5, "attack": 0.5}}}
    ;
    var report = Report{};
    const a = try parse(testing.allocator, older, &report);
    defer a.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    try testing.expect(a.meta.character != null);
    try testing.expect(a.meta.width == null and a.meta.mod_rate_hz == null);
    try testing.expect(a.meta.centroid_hz == null and a.meta.flatness == null and a.meta.rolloff_hz == null);
    try testing.expect(!a.meta.analysis().?.isComplete());
    // Outside its range: told, and not taken; the five axes stand.
    const wrong =
        \\{"worldsynth_preset": 2, "meta": {"name": "W", "character": {"brightness": 0.5, "warmth": 0.5, "movement": 0.5, "richness": 0.5, "attack": 0.5, "width": 1.5, "mod_rate_hz": 0, "centroid_hz": 440, "flatness": 0.25, "rolloff_hz": 16000.1}}}
    ;
    var told = Report{};
    const b = try parse(testing.allocator, wrong, &told);
    defer b.deinit();
    try testing.expectEqual(@as(usize, 2), told.countOf(.bad_meta));
    try testing.expect(b.meta.character != null);
    try testing.expect(b.meta.width == null and b.meta.rolloff_hz == null);
    try testing.expectEqual(@as(?f64, 0), b.meta.mod_rate_hz);
    try testing.expectEqual(@as(?f64, 440), b.meta.centroid_hz);
    try testing.expectEqual(@as(?f64, 0.25), b.meta.flatness);
}

test "format: what is no preset is refused; a newer version loads what this build knows" {
    var report = Report{};
    try testing.expectError(error.NotAPreset, parse(testing.allocator, "not json", &report));
    try testing.expectError(error.NotAPreset, parse(testing.allocator, "[1,2]", &report));
    try testing.expectError(error.NotAPreset, parse(testing.allocator, "{\"name\": \"x\"}", &report));
    try testing.expectError(error.NotAPreset, parse(testing.allocator, "{\"worldsynth_preset\": 1}", &report));
    try testing.expectError(error.NotAPreset, readMeta(testing.allocator, "{\"meta\": {}}"));
    const newer = try parse(testing.allocator, "{\"worldsynth_preset\": 7, \"layers\": [{\"params\": {\"filter_cutoff\": 440}}]}", &report);
    defer newer.deinit();
    try testing.expectEqual(@as(usize, 1), report.countOf(.newer_format));
    try testing.expectEqual(@as(f64, 440), newer.layers[0].values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try testing.expect(looksLikeJson(" \n{\"a\":1}"));
    try testing.expect(!looksLikeJson("WSPR\x03\x00"));
}

test "format: a renamed parameter of a later version is read under its new name from an older file" {
    const table = [_]Rename{
        .{ .since = 3, .from = "cutoff", .to = "filter_cutoff" },
        .{ .since = 4, .from = "filter_cutoff", .to = "filter_freq" },
    };
    // A version-2 file: cutoff → filter_cutoff (3) → filter_freq (4).
    try testing.expectEqualStrings("filter_freq", migrateName(&table, 2, "cutoff"));
    // A version-3 file already says filter_cutoff.
    try testing.expectEqualStrings("filter_freq", migrateName(&table, 3, "filter_cutoff"));
    try testing.expectEqualStrings("filter_freq", migrateName(&table, 4, "filter_freq"));
    try testing.expectEqualStrings("osc1_level", migrateName(&table, 2, "osc1_level"));
    // The table of this build: every name it maps to exists.
    for (RENAMES) |r| try testing.expect(idOfName(r.to) != null);
}

/// A step that reads one value and writes another: the detune takes 100
/// times the level, the level a half.
fn testStep(v: *[param.PARAM_COUNT]f64) void {
    const P = param.ParamID;
    v[@intFromEnum(P.osc1_detune)] = 100 * v[@intFromEnum(P.osc1_level)];
    v[@intFromEnum(P.osc1_level)] = 0.5;
}

test "format: a value step turns the values of an older file, each scene from what it held over its layer, once, and leaves a newer one" {
    const P = param.ParamID;
    const table = [_]ValueStep{.{ .since = VERSION + 1, .apply = &testStep }};
    const text = std.fmt.comptimePrint(
        \\{{"worldsynth_preset": {d}, "layers": [{{"params": {{"osc1_level": 0.25, "osc1_detune": 3}},
        \\ "scenes": [{{"osc1_level": 0.75}}, {{"osc1_detune": -4}}, null, null]}}]}}
    , .{VERSION});
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    try testing.expect(migrateValues(&table, doc));
    const detune = std.mem.indexOfScalar(param.ParamID, &SCENE_IDS, .osc1_detune).?;
    const level = std.mem.indexOfScalar(param.ParamID, &SCENE_IDS, .osc1_level).?;
    const a = &doc.layers[0];
    try testing.expectEqual(@as(f64, 25), a.values[@intFromEnum(P.osc1_detune)]);
    try testing.expectEqual(@as(f64, 0.5), a.values[@intFromEnum(P.osc1_level)]);
    // Scene A from its own level, scene B from the layer's as the file had it.
    try testing.expectEqual(@as(f64, 75), a.scenes[0].?[detune]);
    try testing.expectEqual(@as(f64, 25), a.scenes[1].?[detune]);
    try testing.expectEqual(@as(f64, 0.5), a.scenes[1].?[level]);
    try testing.expect(a.scenes[2] == null);
    // A file of the step's version already says what it plays.
    doc.version = VERSION + 1;
    try testing.expect(!migrateValues(&table, doc));
    try testing.expectEqual(@as(f64, 25), a.values[@intFromEnum(P.osc1_detune)]);
}

const FORMANT_BEFORE =
    \\{"worldsynth_preset": 2, "layers": [
    \\ {"params": {"filter_type": 3, "filter_resonance": 0.4, "filter_morph": 0.2, "filter_cutoff": 3000, "phys_excite_color": 0},
    \\  "mod_matrix": [1, 1, 0.8, 2, 0, 0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    \\  "scenes": [{"osc1_detune": -4}, null, null, null]},
    \\ {"params": {"filter_type": 0, "filter_resonance": 0.4, "filter_morph": 0.2, "filter_cutoff": 3000}}]}
;

test "format: a preset from before version 3 with the formant filter holds the vowel it played, and keeps it when saved and loaded again" {
    const P = param.ParamID;
    var report = Report{};
    const doc = try parse(testing.allocator, FORMANT_BEFORE, &report);
    defer doc.deinit();
    // Told, and no issue: every value was taken.
    try testing.expectEqual(@as(u32, 2), report.migrated_from);
    try testing.expectEqual(@as(usize, 0), report.count);
    const a = &doc.layers[0].values;
    // Its resonance plus 0.15 of its morph (the voice filter of then).
    try testing.expectApproxEqAbs(@as(f64, 0.43), a[@intFromEnum(P.filter_morph)], 1e-6);
    try testing.expectEqual(@as(f64, 0), a[@intFromEnum(P.filter_resonance)]);
    try testing.expectEqual(@as(f64, 1000), a[@intFromEnum(P.filter_cutoff)]);
    // A slot onto the resonance goes to the morph with half its amount, one
    // onto the cutoff moved nothing and moves nothing.
    const m = param.MOD_MATRIX_BASE;
    try testing.expectEqual(@as(f64, 6), a[m + 1]);
    try testing.expectApproxEqAbs(@as(f64, 0.4), a[m + 2], 1e-6);
    try testing.expectEqual(@as(f64, 0), a[m + 4]);
    try testing.expectEqual(@as(f64, 0), a[m + 5]);
    // The other filter types are as they were.
    const b = &doc.layers[1].values;
    try testing.expectEqual(@as(f64, 0.4), b[@intFromEnum(P.filter_resonance)]);
    try testing.expectEqual(@as(f64, 3000), b[@intFromEnum(P.filter_cutoff)]);

    // Written as a file of now and read: the same bits, and no second step.
    const src = sourceOfDocument(doc, doc.meta);
    const text = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var again = Report{};
    const back = try parse(testing.allocator, text, &again);
    defer back.deinit();
    try testing.expectEqual(VERSION, back.version);
    try testing.expectEqual(@as(u32, 0), again.migrated_from);
    try testing.expectEqual(@as(usize, 0), again.count);
    for (&doc.layers, &back.layers) |*x, *y| {
        for (STATE_IDS) |id| try testing.expect(bitsEqual(x.values[@intFromEnum(id)], y.values[@intFromEnum(id)]));
    }
}

test "format: the formant filter on layer C alone, its matrix with it, is stepped there and nowhere else" {
    const P = param.ParamID;
    const matrix = "[1, 1, 0.8, 2, 0, 0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]";
    const text =
        \\{"worldsynth_preset": 2, "layers": [
        \\ {"params": {"filter_type": 0, "filter_resonance": 0.4, "filter_morph": 0.2, "filter_cutoff": 3000}, "mod_matrix":
    ++ matrix ++
        \\}, {"params": {}},
        \\ {"params": {"layer_on": 1, "filter_type": 3, "filter_resonance": 0.4, "filter_morph": 0.2, "filter_cutoff": 3000}, "mod_matrix":
    ++ matrix ++ "}]}";
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    try testing.expectEqual(@as(u32, 2), report.migrated_from);
    const m = param.MOD_MATRIX_BASE;
    const c = &doc.layers[2].values;
    try testing.expectApproxEqAbs(@as(f64, 0.43), c[@intFromEnum(P.filter_morph)], 1e-6);
    try testing.expectEqual(@as(f64, 0), c[@intFromEnum(P.filter_resonance)]);
    try testing.expectEqual(@as(f64, 1000), c[@intFromEnum(P.filter_cutoff)]);
    try testing.expectEqual(@as(f64, 6), c[m + 1]);
    try testing.expectApproxEqAbs(@as(f64, 0.4), c[m + 2], 1e-6);
    try testing.expectEqual(@as(f64, 0), c[m + 5]);
    // Layer A, the same values on another filter: as the file says.
    const l = &doc.layers[0].values;
    try testing.expectEqual(@as(f64, 0.2), l[@intFromEnum(P.filter_morph)]);
    try testing.expectEqual(@as(f64, 0.4), l[@intFromEnum(P.filter_resonance)]);
    try testing.expectEqual(@as(f64, 3000), l[@intFromEnum(P.filter_cutoff)]);
    try testing.expectEqual(@as(f64, 1), l[m + 1]);
    try testing.expectEqual(@as(f64, 0.8), l[m + 2]);
    try testing.expectEqual(@as(f64, 0.5), l[m + 5]);
}

test "format: an older file without the formant filter is as it was and tells nothing" {
    var report = Report{};
    const doc = try parse(testing.allocator,
        \\{"worldsynth_preset": 2, "layers": [{"params": {"filter_type": 1, "filter_resonance": 0.7, "filter_morph": 0.3}}]}
    , &report);
    defer doc.deinit();
    try testing.expectEqual(@as(u32, 0), report.migrated_from);
    try testing.expectEqual(@as(usize, 0), report.count);
    try testing.expectEqual(@as(f64, 0.7), doc.layers[0].values[@intFromEnum(param.ParamID.filter_resonance)]);
    try testing.expectEqual(@as(f64, 0.3), doc.layers[0].values[@intFromEnum(param.ParamID.filter_morph)]);
}

test "format: apply sets every value of each layer and the scenes, clearing the ones not saved" {
    var layers = defaultLayers();
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 1234;
    layers[3][@intFromEnum(param.ParamID.layer_on)] = 1;
    layers[3][@intFromEnum(param.ParamID.env_attack)] = 0.5;
    var scene: [SCENE_VALUES]f64 = undefined;
    inline for (SCENE_IDS, 0..) |id, k| scene[k] = layers[0][@intFromEnum(id)];
    var src = testSource(&layers, .{});
    src.scenes[0][3] = &scene;
    const text = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = Report{};
    const doc = try parse(testing.allocator, text, &report);
    defer doc.deinit();

    const states = try testing.allocator.create([LAYERS]param.ParamState);
    defer testing.allocator.destroy(states);
    var managers = [_]scenes_mod.SceneManager{.{}} ** LAYERS;
    var state_ptrs: [LAYERS]*param.ParamState = undefined;
    var manager_ptrs: [LAYERS]*scenes_mod.SceneManager = undefined;
    for (states, &state_ptrs, &managers, &manager_ptrs, 0..) |*s, *sp, *m, *mp, i| {
        s.init_of(i);
        // Something to overwrite.
        s.set_param(.filter_cutoff, 50);
        sp.* = s;
        m.saved[0] = true;
        mp.* = m;
    }
    apply(doc, state_ptrs, manager_ptrs);
    var snap: param.ParamSnapshot = undefined;
    states[0].copy_latest(&snap);
    try testing.expectEqual(@as(f64, 1234), snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    states[3].copy_latest(&snap);
    try testing.expectEqual(@as(f64, 0.5), snap.values[@intFromEnum(param.ParamID.env_attack)]);
    try testing.expectEqual(param.spec(.filter_cutoff).default, snap.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try testing.expect(!managers[0].saved[0]);
    try testing.expect(managers[0].saved[3]);
    try testing.expect(!managers[1].saved[0]);
}

test "format: a character set into a file leaves every other byte as it was, names and values this build does not know too" {
    var layers: [LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 900;
    const src = testSource(&layers, .{ .name = "a ] } \"engines\": [", .category = "pad", .description = "line\n    \"engines\": [", .engines = &.{ "fm", "sample" } });
    const plain = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(plain);
    const later = try std.mem.replaceOwned(u8, testing.allocator, plain, "\"params\": {", "\"params\": {\n        \"of_a_later_build\": 1e30,");
    defer testing.allocator.free(later);
    const found = Analysis{ .axes = .{ 0.25, 0.5, 0.125, 1, 0 }, .width = 0.375, .mod_rate_hz = 3.5, .centroid_hz = 1234.5, .flatness = 0.0625, .rolloff_hz = 4321.5 };
    const with = try withCharacter(testing.allocator, later, found, "");
    defer testing.allocator.free(with);
    var meta = try readMeta(testing.allocator, with);
    defer meta.deinit();
    try testing.expectEqual(found, meta.meta.analysis().?);
    // As `write` writes it, and the rest untouched.
    var measured_src = src;
    measured_src.meta.setAnalysis(found);
    const written = try writeAlloc(testing.allocator, &measured_src);
    defer testing.allocator.free(written);
    const plain_with = try withCharacter(testing.allocator, plain, found, "");
    defer testing.allocator.free(plain_with);
    try testing.expectEqualStrings(written, plain_with);
    try testing.expectEqual(later.len + (written.len - plain.len), with.len);
    try testing.expect(std.mem.indexOf(u8, with, "\"of_a_later_build\": 1e30,") != null);
    // A second one takes the place of the first.
    const second = try withCharacter(testing.allocator, with, found, "");
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(with, second);
    try testing.expectError(error.NotAPreset, withCharacter(testing.allocator, "{}", found, ""));
}

test "format: the build a preset was silent in stands alone or beside the character before, and a new character takes its place" {
    var layers: [LAYERS][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    const src = testSource(&layers, .{ .name = "Still", .category = "pad" });
    const plain = try writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(plain);
    const found = Analysis{ .axes = .{ 0.25, 0.5, 0.125, 1, 0 }, .width = 0.375, .mod_rate_hz = 3.5, .centroid_hz = 1234.5, .flatness = 0.0625, .rolloff_hz = 4321.5 };
    const heard = try withCharacter(testing.allocator, plain, found, "");
    defer testing.allocator.free(heard);
    for ([_]?Analysis{ null, found }) |had| {
        const still = try withCharacter(testing.allocator, plain, had, "0123456789ab");
        defer testing.allocator.free(still);
        var report = Report{};
        const doc = try parse(testing.allocator, still, &report);
        defer doc.deinit();
        try testing.expectEqual(@as(usize, 0), report.count);
        try testing.expectEqualStrings("0123456789ab", doc.meta.silent_in);
        try testing.expectEqual(had, doc.meta.analysis());
        // As `write` writes what was read, and gone with a new character.
        const again = try writeAlloc(testing.allocator, &sourceOfDocument(doc, doc.meta));
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(still, again);
        const sounds = try withCharacter(testing.allocator, still, found, "");
        defer testing.allocator.free(sounds);
        try testing.expectEqualStrings(heard, sounds);
    }
}

test "format: a file from before the physical string's pluck color plays the white burst on every layer; one of now keeps its color, an off layer's default among it (WP-530)" {
    const color = @intFromEnum(param.ParamID.phys_excite_color);
    // As a build before it wrote a file: the color in none of its layers.
    {
        const text =
            \\{"worldsynth_preset": 2, "meta": {"name": "Old"},
            \\ "layers": [{"params": {"osc1_engine": 10}}, {"params": {"filter_cutoff": 500}}]}
        ;
        var report = Report{};
        const doc = try parse(testing.allocator, text, &report);
        defer doc.deinit();
        for (&doc.layers) |*layer| try testing.expectEqual(@as(f64, 0.0), layer.values[color]);
    }
    // Written now: layer A names it, layer B (off) leaves out its default
    // 1 and names 0.25 of layer C.
    {
        var layers = defaultLayers();
        layers[0][color] = 0.5;
        layers[2][color] = 0.25;
        var src = testSource(&layers, .{});
        const text = try writeAlloc(testing.allocator, &src);
        defer testing.allocator.free(text);
        var report = Report{};
        const doc = try parse(testing.allocator, text, &report);
        defer doc.deinit();
        try testing.expectEqual(@as(f64, 0.5), doc.layers[0].values[color]);
        try testing.expectEqual(@as(f64, 1.0), doc.layers[1].values[color]);
        try testing.expectEqual(@as(f64, 0.25), doc.layers[2].values[color]);
        try testing.expectEqual(@as(f64, 1.0), doc.layers[3].values[color]);
    }
}
