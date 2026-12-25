//! The master index of a bank: one JSON file that names every preset
//! of a folder with what a list needs of it (engine, category, tags, what it
//! sounds like), so that nobody has to open the presets to find one. It is
//! made with the build from the presets themselves and lies beside them where
//! they are installed; `verifyFile` holds an index against its folder.
//! Reads files alone: no engine is built for it.

const std = @import("std");
const format = @import("format.zig");
const taxonomy = @import("taxonomy.zig");

pub const Error = error{Failed};

/// The largest preset and index read.
const PRESET_MAX = 1 << 20;
const INDEX_MAX = 16 << 20;

pub fn isPresetFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".wsp") or std.mem.endsWith(u8, name, ".fb");
}

/// The preset files below `root`, in order, each with `root` before it;
/// hidden ones left out. The caller owns them (an arena).
pub fn presetFiles(allocator: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    var dir = try std.fs.cwd().openDir(root, .{ .iterate = true });
    defer dir.close();
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    while (try walker.next()) |e| {
        if (e.kind != .file or !isPresetFile(e.basename)) continue;
        if (std.mem.indexOf(u8, e.path, "/.") != null or e.path[0] == '.') continue;
        try found.append(allocator, try std.fs.path.join(allocator, &.{ root, e.path }));
    }
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.toOwnedSlice(allocator);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Writes the index of the bank `root` to `target` and says so on `out`;
/// Failed, and nothing written, when a preset cannot be named in it.
pub fn writeFile(allocator: std.mem.Allocator, root: []const u8, target: []const u8, out: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // "presets/factory/" as "presets/factory": the paths below it are cut off after it.
    const bank = std.mem.trimRight(u8, root, "/");
    const files = try presetFiles(arena, bank);

    var categories = [_]bool{false} ** taxonomy.CATEGORIES.len;
    var families = [_]bool{false} ** taxonomy.FAMILIES.len;
    var ids = std.StringHashMap([]const u8).init(arena);
    var count: usize = 0;
    var failed: usize = 0;
    var entries: std.Io.Writer.Allocating = .init(arena);
    for (files) |path| {
        // A folder has one file of a name, a bank may have two.
        const id = std.fs.path.stem(path);
        const before = try ids.getOrPut(id);
        if (before.found_existing) {
            try out.print("{s}: the same id as {s}\n", .{ path, before.value_ptr.* });
            failed += 1;
            continue;
        }
        before.value_ptr.* = path;
        const bytes = try std.fs.cwd().readFileAlloc(arena, path, PRESET_MAX);
        if (!format.looksLikeJson(bytes)) {
            try out.print("{s}: an older file, upgrade it first\n", .{path});
            failed += 1;
            continue;
        }
        var report = format.Report{};
        const doc = format.parse(allocator, bytes, &report) catch |err| {
            try out.print("{s}: {s}\n", .{ path, @errorName(err) });
            failed += 1;
            continue;
        };
        defer doc.deinit();
        const family = taxonomy.primaryFamily(&doc.layers[0].values);
        families[family] = true;
        for (taxonomy.CATEGORIES, &categories) |c, *used| {
            if (std.mem.eql(u8, c.id, doc.meta.category)) used.* = true;
        }
        if (count > 0) try entries.writer.writeAll(",\n");
        try writeEntry(&entries.writer, id, path[bank.len + 1 ..], family, &doc.meta);
        count += 1;
    }
    try out.print("{s}: {d} presets, {d} not indexed\n", .{ target, count, failed });
    if (failed > 0) return error.Failed;

    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    try w.print("{{\n  \"version\": 1,\n  \"format_version\": {d},\n  \"preset_count\": {d},\n  \"banks\": [\"Factory\", \"Init\"],\n  \"categories\": [", .{ format.VERSION, count });
    try writeUsed(w, taxonomy.CATEGORIES, &categories);
    try w.writeAll("],\n  \"engines\": [");
    try writeUsed(w, taxonomy.FAMILIES, &families);
    try w.print("],\n  \"presets\": [\n{s}\n  ]\n}}\n", .{entries.written()});
    try std.fs.cwd().writeFile(.{ .sub_path = target, .data = text.written() });
}

fn writeUsed(w: *std.Io.Writer, list: anytype, used: []const bool) !void {
    var first = true;
    for (list, used) |x, is_used| {
        if (!is_used) continue;
        try w.print("{s}\"{s}\"", .{ if (first) "" else ", ", x.id });
        first = false;
    }
}

fn writeEntry(w: *std.Io.Writer, id: []const u8, path: []const u8, family: usize, meta: *const format.Meta) !void {
    try w.print("    {{\"id\":{f},\"name\":{f},\"engine\":\"{s}\",\"category\":{f},\"bank\":\"{s}\",\"path\":{f},\"tags\":[", .{
        std.json.fmt(id, .{}),                                             std.json.fmt(meta.name, .{}),
        taxonomy.FAMILIES[family].id,                                      std.json.fmt(meta.category, .{}),
        if (std.mem.eql(u8, meta.category, "init")) "Init" else "Factory", std.json.fmt(path, .{}),
    });
    for (meta.tags, 0..) |t, k| {
        if (k > 0) try w.writeByte(',');
        try w.print("{f}", .{std.json.fmt(t, .{})});
    }
    try w.print("],\"author\":{f},\"modified\":{d},\"character\":", .{ std.json.fmt(meta.author, .{}), meta.modified });
    // What it sounds like, by the names of its axes; null: not analysed.
    if (meta.character) |c| {
        for (format.CHARACTER_AXES, c, 0..) |axis, v, k| {
            try w.print("{s}\"{s}\":{d:.4}", .{ if (k == 0) "{" else ",", axis, v });
        }
        try w.writeByte('}');
    } else try w.writeAll("null");
    try writeNumber(w, "width", meta.width, "{d:.4}");
    try writeNumber(w, "mod_rate_hz", meta.mod_rate_hz, "{d:.4}");
    try writeNumber(w, "centroid_hz", meta.centroid_hz, "{d:.1}");
    try writeNumber(w, "flatness", meta.flatness, "{d:.5}");
    try writeNumber(w, "rolloff_hz", meta.rolloff_hz, "{d:.1}");
    try w.writeByte('}');
}

fn writeNumber(w: *std.Io.Writer, key: []const u8, value: ?f64, comptime digits: []const u8) !void {
    try w.print(",\"{s}\":", .{key});
    if (value) |v| try w.print(digits, .{v}) else try w.writeAll("null");
}

/// Holds the index at `index_path` against the bank `root`: every path in
/// it names a file and no id stands in it twice (else broken), every preset
/// stands in it (else an orphan), and it counts what it holds. What is wrong is told on `out`.
pub fn verifyFile(allocator: std.mem.Allocator, root: []const u8, index_path: []const u8, out: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bank = std.mem.trimRight(u8, root, "/");
    const text = try std.fs.cwd().readFileAlloc(arena, index_path, INDEX_MAX);
    const top = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch {
        try out.print("{s}: no JSON\n", .{index_path});
        return error.Failed;
    };
    const presets = if (top == .object) top.object.get("presets") orelse .null else .null;
    const said = if (top == .object) top.object.get("preset_count") orelse .null else .null;
    if (presets != .array or said != .integer) {
        try out.print("{s}: no index (no presets list or preset_count)\n", .{index_path});
        return error.Failed;
    }
    var broken: usize = 0;
    var named = std.StringHashMap(void).init(arena);
    var ids = std.StringHashMap(void).init(arena);
    for (presets.array.items, 0..) |p, i| {
        const path = if (p == .object) p.object.get("path") orelse .null else .null;
        if (path != .string) {
            try out.print("broken: entry {d} has no path\n", .{i});
            broken += 1;
            continue;
        }
        const full = try std.fs.path.join(arena, &.{ bank, path.string });
        try named.put(full, {});
        // Counted along with the rest, a preset named twice would pass for two.
        if ((try ids.getOrPut(std.fs.path.stem(path.string))).found_existing) {
            try out.print("broken: {s}: the same id twice\n", .{path.string});
            broken += 1;
            continue;
        }
        std.fs.cwd().access(full, .{}) catch {
            try out.print("broken: {s}\n", .{path.string});
            broken += 1;
        };
    }
    var orphans: usize = 0;
    for (try presetFiles(arena, bank)) |file| {
        if (named.contains(file)) continue;
        try out.print("orphan: {s}\n", .{file});
        orphans += 1;
    }
    // An installation keeps a file the bank no longer has: nothing is deleted by a build.
    if (orphans > 0) try out.writeAll("an orphan the bank no longer has stayed behind from an older build: delete it there\n");
    const count = presets.array.items.len;
    try out.print("{s}: {d} presets named ({d} said), {d} broken, {d} orphans\n", .{ index_path, count, said.integer, broken, orphans });
    if (broken > 0 or orphans > 0 or said.integer != @as(i64, @intCast(count))) return error.Failed;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

/// A bank of its own with two presets, one analysed and one not.
const TestBank = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    index: []const u8,

    const ANALYSED =
        \\{"worldsynth_preset": 2, "meta": {"name": "Tall \"Pad\"", "category": "pad", "tags": ["airy", "wide"], "author": "A", "modified": 7, "character": {"brightness": 0.25, "warmth": 0.5, "movement": 0.125, "richness": 1, "attack": 0, "width": 0.375, "mod_rate_hz": 3.5, "centroid_hz": 1234.5, "flatness": 0.0625, "rolloff_hz": 4321.5}}}
    ;
    const PLAIN =
        \\{"worldsynth_preset": 2, "meta": {"name": "Init", "category": "init"}}
    ;

    fn make(arena: std.mem.Allocator) !TestBank {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.makePath("bank/fm");
        try tmp.dir.makePath("bank/init");
        try tmp.dir.writeFile(.{ .sub_path = "bank/fm/fm-pad-tall-001.wsp", .data = ANALYSED });
        try tmp.dir.writeFile(.{ .sub_path = "bank/init/init-subtractive.wsp", .data = PLAIN });
        const at = try tmp.dir.realpathAlloc(arena, ".");
        return .{ .tmp = tmp, .root = try std.fs.path.join(arena, &.{ at, "bank" }), .index = try std.fs.path.join(arena, &.{ at, "index.json" }) };
    }
};

test "index: a bank's index names every preset with what was measured of it, and holds against its folder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bank = try TestBank.make(arena);
    defer bank.tmp.cleanup();
    var said: std.Io.Writer.Allocating = .init(arena);
    // A slash at the end of the folder names the same bank.
    try writeFile(testing.allocator, try std.fmt.allocPrint(arena, "{s}/", .{bank.root}), bank.index, &said.writer);
    try verifyFile(testing.allocator, bank.root, bank.index, &said.writer);

    const text = try bank.tmp.dir.readFileAlloc(arena, "index.json", INDEX_MAX);
    const top = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
    try testing.expectEqual(@as(i64, 2), top.get("preset_count").?.integer);
    const presets = top.get("presets").?.array.items;
    const tall = presets[0].object;
    try testing.expectEqualStrings("fm-pad-tall-001", tall.get("id").?.string);
    try testing.expectEqualStrings("Tall \"Pad\"", tall.get("name").?.string);
    try testing.expectEqualStrings("fm/fm-pad-tall-001.wsp", tall.get("path").?.string);
    try testing.expectEqualStrings("Factory", tall.get("bank").?.string);
    try testing.expectEqual(@as(usize, 2), tall.get("tags").?.array.items.len);
    try testing.expectEqual(@as(f64, 0.125), tall.get("character").?.object.get("movement").?.float);
    for ([_][]const u8{ "width", "mod_rate_hz", "centroid_hz", "flatness", "rolloff_hz" }, [_]f64{ 0.375, 3.5, 1234.5, 0.0625, 4321.5 }) |key, value| {
        try testing.expectEqual(value, tall.get(key).?.float);
    }
    const plain = presets[1].object;
    try testing.expectEqualStrings("Init", plain.get("bank").?.string);
    for ([_][]const u8{ "character", "width", "mod_rate_hz", "centroid_hz", "flatness", "rolloff_hz" }) |key| {
        try testing.expect(plain.get(key).? == .null);
    }
}

test "index: a file gone, a file more, a preset named twice and a wrong count are each found; two presets of one id make no index" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bank = try TestBank.make(arena);
    defer bank.tmp.cleanup();
    var said: std.Io.Writer.Allocating = .init(arena);
    try writeFile(testing.allocator, bank.root, bank.index, &said.writer);
    const whole = try bank.tmp.dir.readFileAlloc(arena, "index.json", INDEX_MAX);

    try bank.tmp.dir.rename("bank/fm/fm-pad-tall-001.wsp", "bank/fm/fm-pad-tall-002.wsp");
    try testing.expectError(error.Failed, verifyFile(testing.allocator, bank.root, bank.index, &said.writer));
    try testing.expect(std.mem.indexOf(u8, said.written(), "broken: fm/fm-pad-tall-001.wsp\n") != null);
    try testing.expect(std.mem.indexOf(u8, said.written(), "2 presets named (2 said), 1 broken, 1 orphans\n") != null);
    try bank.tmp.dir.rename("bank/fm/fm-pad-tall-002.wsp", "bank/fm/fm-pad-tall-001.wsp");
    try verifyFile(testing.allocator, bank.root, bank.index, &said.writer);

    const miscounted = try std.mem.replaceOwned(u8, arena, whole, "\"preset_count\": 2", "\"preset_count\": 3");
    try bank.tmp.dir.writeFile(.{ .sub_path = "index.json", .data = miscounted });
    try testing.expectError(error.Failed, verifyFile(testing.allocator, bank.root, bank.index, &said.writer));

    // One preset twice, and counted twice: every path has its file, and the number is right.
    const start = std.mem.indexOf(u8, whole, "    {\"id\"").?;
    const end = std.mem.indexOfPos(u8, whole, start, ",\n").? + 2;
    const doubled = try std.mem.concat(arena, u8, &.{ whole[0..end], whole[start..] });
    try bank.tmp.dir.writeFile(.{ .sub_path = "index.json", .data = try std.mem.replaceOwned(u8, arena, doubled, "\"preset_count\": 2", "\"preset_count\": 3") });
    try testing.expectError(error.Failed, verifyFile(testing.allocator, bank.root, bank.index, &said.writer));
    try testing.expect(std.mem.indexOf(u8, said.written(), "3 presets named (3 said), 1 broken, 0 orphans\n") != null);

    try bank.tmp.dir.deleteFile("index.json");
    try bank.tmp.dir.writeFile(.{ .sub_path = "bank/init/fm-pad-tall-001.wsp", .data = TestBank.PLAIN });
    try testing.expectError(error.Failed, writeFile(testing.allocator, bank.root, bank.index, &said.writer));
    try testing.expectError(error.FileNotFound, bank.tmp.dir.access("index.json", .{}));
}
