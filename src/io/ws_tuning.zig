const std = @import("std");
const microtuning = @import("../engine/microtuning.zig");
const param = @import("../engine/param.zig");

// ── The tuning over the WebSocket (#535) ────────────────────────────
// Commands:
//   {"cmd":"tuning_load","factory":"19-EDO"}
//   {"cmd":"tuning_load","path":"/abs/x.scl","kbm_path":"/abs/x.kbm"}   (files of the engine's machine)
//   {"cmd":"tuning_load","scl":"<text>","name":"x.scl","kbm":"<text>","kbm_name":"x.kbm"}   (a file the UI read)
//   {"cmd":"tuning_off"}       standard tuning
//   {"cmd":"tuning_get"}       the state, to the asker
// A .kbm sets the parameters tuning_root, tuning_ref_note and tuning_ref_hz
// to what it says. Every client is sent `tuning_state` when the tuning or
// one of the three parameters changes (Pusher, the metering thread), and
// the asker after `sync_params` and `tuning_get`:
//   {"type":"tuning_state","on":true,"source":"factory","name":"19-EDO",
//    "description":"…","notes":19,"period_cents":1200.0,"degrees":[63.157,…],
//    "kbm":null | {"name":"x.kbm","size":12,"first":0,"last":127,"middle":60,
//                  "octave_degree":12,"map":[0,null,1,…]},
//    "root":60,"ref_note":69,"ref_hz":440.0,
//    "keys":[-0.000,…, null for a key that does not play],
//    "factory":["Just 5-limit",…]}

/// The room of a tuning_state message: every degree, the mapping, the keys
/// and the factory names at their longest.
pub const STATE_ROOM: usize = 1024 + microtuning.NAME_MAX * 12 + microtuning.DESC_MAX * 6 + microtuning.MAX_DEGREES * 24 + 128 * 8 + 128 * 24 + microtuning.FACTORY.len * 40;
/// The largest .scl or .kbm read from a file.
pub const FILE_MAX: usize = 256 * 1024;

const ReferenceIds = [_]param.ParamID{ .tuning_root, .tuning_ref_note, .tuning_ref_hz };

const LoadCommand = struct {
    cmd: []const u8,
    factory: ?[]const u8 = null,
    path: ?[]const u8 = null,
    scl: ?[]const u8 = null,
    name: ?[]const u8 = null,
    kbm_path: ?[]const u8 = null,
    kbm: ?[]const u8 = null,
    kbm_name: ?[]const u8 = null,
};

/// What a command did: the reply in `buf`, and the parameter values a
/// .kbm set (the caller tells the clients; null when it set none).
pub const Outcome = struct {
    reply_len: usize,
    set_reference: ?[3]f64 = null,
};

/// tuning_load / tuning_off. Not for the audio thread (it reads files and
/// allocates for the parse).
pub fn command(store: *microtuning.TuningStore, state: *param.ParamState, data: []const u8, buf: []u8) Outcome {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parsed = std.json.parseFromSliceLeaky(LoadCommand, alloc, data, .{ .ignore_unknown_fields = true }) catch
        return .{ .reply_len = write_error(buf, "tuning: invalid JSON") };
    if (std.mem.eql(u8, parsed.cmd, "tuning_off")) {
        store.set(null);
        return .{ .reply_len = write_ok(buf, "tuning_off", "12-TET") };
    }
    var def: microtuning.Definition = undefined;
    if (parsed.factory) |name| {
        def = microtuning.factory(name) orelse return .{ .reply_len = write_error(buf, "tuning_load: no factory tuning of that name") };
    } else {
        var scl_text: []const u8 = undefined;
        var scl_name: []const u8 = undefined;
        var source: microtuning.Source = undefined;
        if (parsed.scl) |text| {
            scl_text = text;
            scl_name = parsed.name orelse "scale.scl";
            source = .text;
        } else if (parsed.path) |path| {
            scl_text = read_file(alloc, path, ".scl") catch |err| return .{ .reply_len = write_error(buf, file_error(err, ".scl")) };
            scl_name = std.fs.path.basename(path);
            source = .file;
        } else {
            return .{ .reply_len = write_error(buf, "tuning_load: needs 'factory', 'path' or 'scl'") };
        }
        var kbm_text: ?[]const u8 = null;
        var kbm_name: []const u8 = "";
        if (parsed.kbm) |text| {
            kbm_text = text;
            kbm_name = parsed.kbm_name orelse "mapping.kbm";
        } else if (parsed.kbm_path) |path| {
            kbm_text = read_file(alloc, path, ".kbm") catch |err| return .{ .reply_len = write_error(buf, file_error(err, ".kbm")) };
            kbm_name = std.fs.path.basename(path);
        }
        def = microtuning.definition_of(scl_text, kbm_text, scl_name, kbm_name, source) catch |err| {
            var msg: [256]u8 = undefined;
            const text = std.fmt.bufPrint(&msg, "tuning_load: {s}", .{microtuning.error_text(err)}) catch "tuning_load: the file is not valid";
            return .{ .reply_len = write_error(buf, text) };
        };
    }
    store.set(&def);
    var out = Outcome{ .reply_len = write_ok(buf, "tuning_load", def.name_str()) };
    if (def.has_map) {
        // The engine plays from the parameters: the file's middle key and reference become theirs.
        const values = [3]f64{ @floatFromInt(def.map.middle), @floatFromInt(def.map.ref_note), def.map.ref_hz };
        state.set_param_batch(&ReferenceIds, &values);
        out.set_reference = values;
    }
    return out;
}

const FileError = error{ NotFound, NotAFile, TooLarge, WrongExtension, Unreadable };

fn read_file(alloc: std.mem.Allocator, path: []const u8, extension: []const u8) FileError![]const u8 {
    if (!std.ascii.endsWithIgnoreCase(path, extension)) return error.WrongExtension;
    const file = std.fs.cwd().openFile(path, .{}) catch |err| return switch (err) {
        error.FileNotFound => error.NotFound,
        error.IsDir => error.NotAFile,
        else => error.Unreadable,
    };
    defer file.close();
    const stat = file.stat() catch return error.Unreadable;
    if (stat.kind != .file) return error.NotAFile;
    if (stat.size > FILE_MAX) return error.TooLarge;
    return file.readToEndAlloc(alloc, FILE_MAX) catch |err| switch (err) {
        error.FileTooBig => error.TooLarge,
        else => error.Unreadable,
    };
}

fn file_error(err: FileError, extension: []const u8) []const u8 {
    const scl = std.mem.eql(u8, extension, ".scl");
    return switch (err) {
        error.NotFound => if (scl) "tuning_load: the .scl does not exist" else "tuning_load: the .kbm does not exist",
        error.NotAFile => if (scl) "tuning_load: the .scl path is no file" else "tuning_load: the .kbm path is no file",
        error.TooLarge => "tuning_load: the file is larger than 256 KiB",
        error.WrongExtension => if (scl) "tuning_load: 'path' must name a .scl file" else "tuning_load: 'kbm_path' must name a .kbm file",
        error.Unreadable => "tuning_load: the file cannot be read",
    };
}

fn write_error(buf: []u8, msg: []const u8) usize {
    const out = std.fmt.bufPrint(buf, "{{\"ok\":false,\"error\":{f}}}", .{std.json.fmt(msg, .{})}) catch return 0;
    return out.len;
}

fn write_ok(buf: []u8, action: []const u8, name: []const u8) usize {
    const out = std.fmt.bufPrint(buf, "{{\"ok\":true,\"action\":\"{s}\",\"name\":{f}}}", .{ action, std.json.fmt(name, .{}) }) catch return 0;
    return out.len;
}

/// The three values a .kbm set, as a param_values message (the UIs apply it).
pub fn format_reference_values(values: [3]f64, buf: []u8) usize {
    const out = std.fmt.bufPrint(buf, "{{\"type\":\"param_values\",\"ids\":[{d},{d},{d}],\"values\":[{d},{d},{d}]}}", .{
        @intFromEnum(param.ParamID.tuning_root), @intFromEnum(param.ParamID.tuning_ref_note), @intFromEnum(param.ParamID.tuning_ref_hz),
        values[0],                               values[1],                                   values[2],
    }) catch return 0;
    return out.len;
}

/// The tuning as it stands, with the keys at the reference of `values`
/// (tuning_root, tuning_ref_note, tuning_ref_hz). 0 where `buf` is too short.
pub fn format_state(def: *const microtuning.Definition, values: [3]f64, buf: []u8) usize {
    var w = std.Io.Writer.fixed(buf);
    write_state(&w, def, values) catch return 0;
    return w.buffered().len;
}

fn write_state(w: *std.Io.Writer, def: *const microtuning.Definition, values: [3]f64) !void {
    const ref = microtuning.Reference.of_values(values[0], values[1], values[2]);
    try w.print("{{\"type\":\"tuning_state\",\"on\":{},\"source\":\"{s}\",\"name\":{f},\"description\":{f}", .{
        def.active,
        @tagName(def.source),
        std.json.fmt(if (def.active) def.name_str() else "12-TET", .{}),
        std.json.fmt(if (def.active) def.description_str() else "12 equal steps of the octave (standard tuning)", .{}),
    });
    const scale: *const microtuning.Scale = if (def.active) &def.scale else &microtuning.TWELVE;
    try w.print(",\"notes\":{d},\"period_cents\":{d:.4},\"degrees\":[", .{ scale.count, scale.period() });
    for (scale.cents[0..scale.count], 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{d:.4}", .{c});
    }
    try w.writeAll("],\"kbm\":");
    if (def.active and def.has_map) {
        const m = &def.map;
        try w.print("{{\"name\":{f},\"size\":{d},\"first\":{d},\"last\":{d},\"middle\":{d},\"octave_degree\":{d},\"map\":[", .{
            std.json.fmt(def.map_name_str(), .{}), m.size, m.first, m.last, m.middle, if (m.octave_degree == 0) scale.count else m.octave_degree,
        });
        for (m.map[0..m.size], 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            if (e < 0) try w.writeAll("null") else try w.print("{d}", .{e});
        }
        try w.writeAll("]}");
    } else {
        try w.writeAll("null");
    }
    try w.print(",\"root\":{d},\"ref_note\":{d},\"ref_hz\":{d:.4},\"keys\":[", .{ ref.root, ref.ref_note, ref.ref_hz });
    const keys = microtuning.KeyTable.build(def, ref);
    for (0..128) |k| {
        if (k > 0) try w.writeByte(',');
        if (!keys.mapped[k]) try w.writeAll("null") else try w.print("{d:.3}", .{keys.deviation_cents(@intCast(k))});
    }
    try w.writeAll("],\"factory\":[");
    for (microtuning.FACTORY, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{f}", .{std.json.fmt(f.name, .{})});
    }
    try w.writeAll("]}");
}

/// The state of the store at the parameters of `state`.
pub fn format_current(store: *microtuning.TuningStore, state: *param.ParamState, buf: []u8) usize {
    var values: [3]f64 = undefined;
    state.latest_values(&ReferenceIds, &values);
    const def = std.heap.page_allocator.create(microtuning.Definition) catch return 0;
    defer std.heap.page_allocator.destroy(def);
    store.get(def);
    return format_state(def, values, buf);
}

/// Sends `tuning_state` to every client when the tuning or its reference changed.
pub const Pusher = struct {
    version: u32 = std.math.maxInt(u32),
    values: [3]f64 = .{ -1.0, -1.0, -1.0 },

    pub fn tick(self: *Pusher, store: *microtuning.TuningStore, state: *param.ParamState, ctx: anytype, comptime send: fn (@TypeOf(ctx), []const u8) void) void {
        const version = store.version.load(.acquire);
        var values: [3]f64 = undefined;
        state.latest_values(&ReferenceIds, &values);
        if (version == self.version and std.mem.eql(f64, &values, &self.values)) return;
        self.version = version;
        self.values = values;
        const buf = std.heap.page_allocator.alloc(u8, STATE_ROOM) catch return;
        defer std.heap.page_allocator.free(buf);
        const def = std.heap.page_allocator.create(microtuning.Definition) catch return;
        defer std.heap.page_allocator.destroy(def);
        store.get(def);
        const len = format_state(def, values, buf);
        if (len > 0) send(ctx, buf[0..len]);
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

const Fixture = struct {
    store: microtuning.TuningStore = .{},
    state: param.ParamState = undefined,

    fn create() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        f.* = .{};
        f.store.init();
        f.state.init();
        return f;
    }
    fn destroy(f: *Fixture) void {
        testing.allocator.destroy(f);
    }
};

fn reply_ok(buf: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(struct { ok: bool }, testing.allocator, buf, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value.ok;
}

test "ws tuning: a factory tuning loads, its state names it and every degree, off goes back to 12-TET" {
    const f = try Fixture.create();
    defer f.destroy();
    var buf: [512]u8 = undefined;
    const out = command(&f.store, &f.state, "{\"cmd\":\"tuning_load\",\"factory\":\"19-EDO\"}", &buf);
    try testing.expect(try reply_ok(buf[0..out.reply_len]));
    try testing.expectEqual(@as(?[3]f64, null), out.set_reference);
    const state = try testing.allocator.alloc(u8, STATE_ROOM);
    defer testing.allocator.free(state);
    const len = format_current(&f.store, &f.state, state);
    const State = struct { type: []const u8, on: bool, name: []const u8, notes: u32, degrees: []const f64, keys: []const ?f64, factory: []const []const u8, root: u32, ref_hz: f64 };
    const parsed = try std.json.parseFromSlice(State, testing.allocator, state[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqualStrings("tuning_state", parsed.value.type);
    try testing.expect(parsed.value.on);
    try testing.expectEqualStrings("19-EDO", parsed.value.name);
    try testing.expectEqual(@as(u32, 19), parsed.value.notes);
    try testing.expectEqual(@as(usize, 19), parsed.value.degrees.len);
    try testing.expectApproxEqAbs(@as(f64, 1200.0), parsed.value.degrees[18], 1e-3);
    try testing.expectEqual(@as(usize, 128), parsed.value.keys.len);
    // A4 sounds at 440 Hz: no deviation there.
    try testing.expectApproxEqAbs(@as(f64, 0.0), parsed.value.keys[69].?, 1e-3);
    try testing.expectEqual(microtuning.FACTORY.len, parsed.value.factory.len);
    try testing.expectEqual(@as(u32, 60), parsed.value.root);

    const off = command(&f.store, &f.state, "{\"cmd\":\"tuning_off\"}", &buf);
    try testing.expect(try reply_ok(buf[0..off.reply_len]));
    var def: microtuning.Definition = undefined;
    f.store.get(&def);
    try testing.expect(!def.active);
}

test "ws tuning: an .scl and .kbm sent as text load; the mapping sets root and reference" {
    const f = try Fixture.create();
    defer f.destroy();
    var buf: [512]u8 = undefined;
    const msg =
        \\{"cmd":"tuning_load","scl":"! x\nSeven\n7\n9/8\n5/4\n4/3\n3/2\n5/3\n15/8\n2/1\n","name":"seven.scl","kbm":"12\n0\n127\n62\n62\n293.33\n7\n0\nx\n1\nx\n2\n3\nx\n4\nx\n5\nx\n6\n","kbm_name":"white.kbm"}
    ;
    const out = command(&f.store, &f.state, msg, &buf);
    try testing.expect(try reply_ok(buf[0..out.reply_len]));
    const ref = out.set_reference orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(f64, 62.0), ref[0]);
    try testing.expectEqual(@as(f64, 293.33), ref[2]);
    var values: [3]f64 = undefined;
    f.state.latest_values(&ReferenceIds, &values);
    try testing.expectEqual(ref, values);
    var def: microtuning.Definition = undefined;
    f.store.get(&def);
    try testing.expect(def.active and def.has_map);
    try testing.expectEqualStrings("seven.scl", def.name_str());
    try testing.expectEqualStrings("white.kbm", def.map_name_str());
    try testing.expectEqual(microtuning.Source.text, def.source);
    // The param_values message for the UIs.
    var pv: [256]u8 = undefined;
    const n = format_reference_values(ref, &pv);
    try testing.expectEqualStrings("{\"type\":\"param_values\",\"ids\":[372,373,374],\"values\":[62,62,293.33]}", pv[0..n]);
}

test "ws tuning: a file of the engine's machine loads by path; a wrong one is an error that says why" {
    const f = try Fixture.create();
    defer f.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "pelog.scl", .data = "Seven\n7\n120.\n270.\n540.\n670.\n785.\n950.\n2/1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "broken.scl", .data = "Broken\n3\n100.0\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var msg_buf: [1024]u8 = undefined;
    var buf: [512]u8 = undefined;

    const good = try std.fmt.bufPrint(&msg_buf, "{{\"cmd\":\"tuning_load\",\"path\":\"{s}/pelog.scl\"}}", .{dir});
    const ok = command(&f.store, &f.state, good, &buf);
    try testing.expect(try reply_ok(buf[0..ok.reply_len]));
    var def: microtuning.Definition = undefined;
    f.store.get(&def);
    try testing.expectEqualStrings("pelog.scl", def.name_str());
    try testing.expectEqual(microtuning.Source.file, def.source);
    try testing.expectEqual(@as(u16, 7), def.scale.count);

    const broken = try std.fmt.bufPrint(&msg_buf, "{{\"cmd\":\"tuning_load\",\"path\":\"{s}/broken.scl\"}}", .{dir});
    const bad = command(&f.store, &f.state, broken, &buf);
    try testing.expect(!try reply_ok(buf[0..bad.reply_len]));
    try testing.expect(std.mem.indexOf(u8, buf[0..bad.reply_len], "fewer pitches") != null);
    // The tuning that was loaded stays.
    f.store.get(&def);
    try testing.expectEqualStrings("pelog.scl", def.name_str());

    const missing = try std.fmt.bufPrint(&msg_buf, "{{\"cmd\":\"tuning_load\",\"path\":\"{s}/none.scl\"}}", .{dir});
    const gone = command(&f.store, &f.state, missing, &buf);
    try testing.expect(std.mem.indexOf(u8, buf[0..gone.reply_len], "does not exist") != null);
    const wrong = command(&f.store, &f.state, "{\"cmd\":\"tuning_load\",\"path\":\"/etc/passwd\"}", &buf);
    try testing.expect(std.mem.indexOf(u8, buf[0..wrong.reply_len], "must name a .scl") != null);
    const nothing = command(&f.store, &f.state, "{\"cmd\":\"tuning_load\"}", &buf);
    try testing.expect(!try reply_ok(buf[0..nothing.reply_len]));
}

test "ws tuning: the pusher sends the state once per change of the tuning or its reference" {
    const f = try Fixture.create();
    defer f.destroy();
    const Sink = struct {
        count: usize = 0,
        last_has_415: bool = false,
        fn send(self: *@This(), data: []const u8) void {
            self.count += 1;
            self.last_has_415 = std.mem.indexOf(u8, data, "\"ref_hz\":415.0000") != null;
        }
    };
    var sink = Sink{};
    var pusher = Pusher{};
    pusher.tick(&f.store, &f.state, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 1), sink.count);
    pusher.tick(&f.store, &f.state, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 1), sink.count);
    const def = microtuning.factory("Werckmeister III").?;
    f.store.set(&def);
    pusher.tick(&f.store, &f.state, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 2), sink.count);
    f.state.set_param(.tuning_ref_hz, 415.0);
    pusher.tick(&f.store, &f.state, &sink, Sink.send);
    try testing.expectEqual(@as(usize, 3), sink.count);
    try testing.expect(sink.last_has_415);
}

test "ws tuning: the keys are cents from 12-TET at A4 = 440 Hz whatever the reference: A4 = 432 Hz reads -31.77 at key 69" {
    const def = microtuning.Definition{};
    const buf = try testing.allocator.alloc(u8, STATE_ROOM);
    defer testing.allocator.free(buf);
    const len = format_state(&def, .{ 60, 69, 432 }, buf);
    const State = struct { keys: []const ?f64, ref_hz: f64 };
    const parsed = try std.json.parseFromSlice(State, testing.allocator, buf[0..len], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // What the UI does with it (TuningPanel keyHz): 440 * 2^((key - 69) / 12 + cents / 1200).
    const cents = parsed.value.keys[69].?;
    try testing.expectApproxEqAbs(@as(f64, 1200.0 * std.math.log2(432.0 / 440.0)), cents, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 432.0), 440.0 * std.math.exp2(cents / 1200.0), 0.001);
    const c4 = parsed.value.keys[60].?;
    try testing.expectApproxEqAbs(@as(f64, 432.0 * std.math.exp2(-9.0 / 12.0)), 440.0 * std.math.exp2(-9.0 / 12.0 + c4 / 1200.0), 0.001);
}

test "ws tuning: the state of the largest tuning fits its room" {
    var def = microtuning.Definition{ .active = true, .has_map = true };
    def.scale.count = microtuning.MAX_DEGREES;
    for (0..microtuning.MAX_DEGREES) |i| def.scale.cents[i] = -123456.7891 + @as(f64, @floatFromInt(i)) * 1000.0;
    def.scale.cents[microtuning.MAX_DEGREES - 1] = 1234567.0;
    def.map.size = 128;
    for (&def.map.map) |*e| e.* = 2047;
    def.set_name("n" ** microtuning.NAME_MAX);
    def.set_map_name("\"" ** microtuning.NAME_MAX);
    def.set_description("\\" ** microtuning.DESC_MAX);
    const buf = try testing.allocator.alloc(u8, STATE_ROOM);
    defer testing.allocator.free(buf);
    const len = format_state(&def, .{ 60, 69, 440 }, buf);
    try testing.expect(len > 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, buf[0..len], .{});
    defer parsed.deinit();
}
