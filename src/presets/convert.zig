//! A sound between its forms (#184): the states of the layers and their
//! scenes as a version-2 preset (`sourceOf`), and the older files read
//! without an engine (`Decoded`): the bytes of a CLAP state, which the
//! `.wsp` files of #540 hold, and the bare FlatBuffers part of the `.fb`
//! init presets. The upgrade of the user's folder, the library's save and
//! the preset tool share them. Not for the audio thread.

const std = @import("std");
const param = @import("../engine/param.zig");
const scenes_mod = @import("../engine/scenes.zig");
const clap_state = @import("../io/clap_state.zig");
const format = @import("format.zig");
const taxonomy = @import("taxonomy.zig");

pub const LAYERS = param.LAYER_COUNT;
/// The most bytes the tail of a state takes.
pub const TAIL_MAX = clap_state.STATE_ROOM;

/// A Source over snapshots of the layers and their scene managers.
pub fn sourceOf(
    snaps: *const [LAYERS]param.ParamSnapshot,
    managers: [LAYERS]*const scenes_mod.SceneManager,
    tail: []const u8,
    meta: format.Meta,
) format.Source {
    var src = format.Source{ .layers = undefined, .scenes = undefined, .tail = tail, .meta = meta };
    for (&src.layers, &src.scenes, snaps, managers) |*values, *scenes, *snap, manager| {
        values.* = &snap.values;
        scenes.* = format.scenesOf(manager);
    }
    return src;
}

/// An older file read into states of its own: nothing renders from them.
/// Large (four layer states); allocate it.
pub const Decoded = struct {
    states: [LAYERS]param.ParamState,
    managers: [LAYERS]scenes_mod.SceneManager,
    snaps: [LAYERS]param.ParamSnapshot,
    tail: [TAIL_MAX]u8,
    tail_len: usize,

    /// The bytes of a CLAP state or of an `.fb` preset into this. False
    /// when they hold neither (then this holds the defaults).
    pub fn decode(self: *Decoded, bytes: []const u8) bool {
        var states: [LAYERS]*param.ParamState = undefined;
        var managers: [LAYERS]*scenes_mod.SceneManager = undefined;
        for (&self.states, &self.managers, &states, &managers, 0..) |*s, *m, *sp, *mp, layer| {
            s.init_of(layer);
            m.* = .{ .layer = @intCast(layer) };
            sp.* = s;
            mp.* = m;
        }
        self.tail_len = 0;
        const tail = clap_state.Tail{ .ctx = self, .write = writeNothing, .read = keepTail };
        const ok = clap_state.decode_state(states, managers, tail, bytes);
        for (&self.states, &self.snaps) |*s, *snap| s.copy_latest(snap);
        return ok;
    }

    fn writeNothing(_: *anyopaque, _: []u8) usize {
        return 0;
    }

    /// What follows the scenes, kept as it is: the preset carries it on.
    fn keepTail(ctx: *anyopaque, bytes: []const u8) void {
        const self: *Decoded = @ptrCast(@alignCast(ctx));
        const n = @min(bytes.len, self.tail.len);
        @memcpy(self.tail[0..n], bytes[0..n]);
        self.tail_len = n;
    }

    pub fn source(self: *const Decoded, meta: format.Meta) format.Source {
        var managers: [LAYERS]*const scenes_mod.SceneManager = undefined;
        for (&managers, &self.managers) |*to, *m| to.* = m;
        return sourceOf(&self.snaps, managers, self.tail[0..self.tail_len], meta);
    }
};

/// The text of a preset of an older version as one of today's: its names
/// renamed (RENAMES) and its values turned (VALUE_STEPS) as loading does,
/// written anew. Null when it is today's already. `report` holds what the
/// reading did not take as it stood; a caller rewrites only a file whose
/// report counts nothing, or it would lose what this build does not know.
pub fn upgradeText(allocator: std.mem.Allocator, text: []const u8, report: *format.Report) format.Error!?Upgraded {
    const doc = try format.parse(allocator, text, report);
    defer doc.deinit();
    if (doc.version >= format.VERSION) return null;
    const src = format.sourceOfDocument(doc, doc.meta);
    return .{ .text = try format.writeAlloc(allocator, &src), .version = doc.version };
}

/// A preset written anew (the caller frees `text`) and the version it had.
pub const Upgraded = struct { text: []u8, version: u32 };

/// The bytes of an older file as a preset of today with `meta` (the
/// engines it plays are filled in). Null when the bytes hold no state.
/// The caller frees the text.
pub fn upgradeBytes(allocator: std.mem.Allocator, bytes: []const u8, meta: format.Meta) error{OutOfMemory}!?[]u8 {
    const decoded = try allocator.create(Decoded);
    defer allocator.destroy(decoded);
    if (!decoded.decode(bytes)) return null;
    var with_engines = meta;
    var engines_buf: [taxonomy.FAMILIES.len][]const u8 = undefined;
    var layers: [LAYERS]*const [param.PARAM_COUNT]f64 = undefined;
    for (&layers, &decoded.snaps) |*l, *s| l.* = &s.values;
    with_engines.engines = format.enginesOf(layers, &engines_buf);
    const src = decoded.source(with_engines);
    return format.writeAlloc(allocator, &src) catch error.OutOfMemory;
}

test "presets: upgrade writes a JSON preset of an older version anew as today's and leaves a current one" {
    const P = param.ParamID;
    const old =
        \\{"worldsynth_preset": 2, "meta": {"name": "Old Pad", "category": "pad"},
        \\ "layers": [{"params": {"filter_cutoff": 900, "osc1_detune": 7}, "scenes": [{"osc1_detune": -4}, null, null, null]}]}
    ;
    var report = format.Report{};
    const up = (try upgradeText(std.testing.allocator, old, &report)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(up.text);
    try std.testing.expectEqual(@as(u32, 2), up.version);
    try std.testing.expectEqual(@as(usize, 0), report.count);
    // Today's version, the same values and the same scene.
    var again = format.Report{};
    const doc = try format.parse(std.testing.allocator, up.text, &again);
    defer doc.deinit();
    try std.testing.expectEqual(format.VERSION, doc.version);
    try std.testing.expectEqual(@as(usize, 0), again.count);
    try std.testing.expectEqualStrings("Old Pad", doc.meta.name);
    try std.testing.expectEqual(@as(f64, 900), doc.layers[0].values[@intFromEnum(P.filter_cutoff)]);
    try std.testing.expectEqual(@as(f64, -4), doc.layers[0].scenes[0].?[std.mem.indexOfScalar(param.ParamID, &format.SCENE_IDS, .osc1_detune).?]);
    // Written anew it is current: nothing more to do.
    var current = format.Report{};
    try std.testing.expect((try upgradeText(std.testing.allocator, up.text, &current)) == null);
    // A parameter this build does not know would be lost: the caller is told.
    var unknown = format.Report{};
    const lossy = (try upgradeText(std.testing.allocator, "{\"worldsynth_preset\": 2, \"layers\": [{\"params\": {\"no_such_param\": 1}}]}", &unknown)).?;
    defer std.testing.allocator.free(lossy.text);
    try std.testing.expectEqual(@as(usize, 1), unknown.count);
}
