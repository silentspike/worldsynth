//! The MIDI controller mappings, kept across engine starts (#540).
//!
//! Learned mappings lived only in the UI (and were lost with it), then only
//! in the engine's memory. A mapping belongs to the player's controller, not
//! to a sound, so it is kept beside the engine's other settings in
//! `$XDG_CONFIG_HOME/worldsynth/midi-map` (else `~/.config/...`), one line a
//! controller: `cc param min max`. Written by the server's metering thread
//! when the mappings change, read once before the audio thread starts.

const std = @import("std");
const midi_learn = @import("midi_learn.zig");

pub const HEADER = "# WorldSynth MIDI map: cc parameter min max (written by the engine)\n";

/// Where the mappings are kept, in `buf`; null without a home.
pub fn defaultPath(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_CONFIG_HOME")) |config| {
        if (config.len > 0) return std.fmt.bufPrint(buf, "{s}/worldsynth/midi-map", .{config}) catch null;
    }
    const home = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/worldsynth/midi-map", .{home}) catch null;
}

/// The mappings as the file holds them, in `out`.
pub fn format(map: *const [128]?midi_learn.CcMapping, out: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(out);
    try w.writeAll(HEADER);
    for (map, 0..) |entry, cc| {
        const m = entry orelse continue;
        try w.print("{d} {d} {d} {d}\n", .{ cc, m.param_id, m.min, m.max });
    }
    return w.buffered();
}

/// The longest file `format` writes.
pub const FILE_ROOM: usize = HEADER.len + 128 * 80;

/// Write the mappings to `path` (its folder made when missing), whole: to
/// a file beside it first, then renamed.
pub fn save(path: []const u8, map: *const [128]?midi_learn.CcMapping) !void {
    var bytes: [FILE_ROOM]u8 = undefined;
    const text = try format(map, &bytes);
    if (std.fs.path.dirname(path)) |dir| try std.fs.cwd().makePath(dir);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    {
        const file = try std.fs.cwd().createFile(tmp, .{ .truncate = true });
        defer file.close();
        try file.writeAll(text);
    }
    try std.fs.cwd().rename(tmp, path);
}

/// The mappings of the file's text into `ml` (before the audio thread runs):
/// returns how many. Lines that are no mapping are left out.
pub fn apply(text: []const u8, ml: *midi_learn.MidiLearn) usize {
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const cc = std.fmt.parseInt(u7, fields.next() orelse continue, 10) catch continue;
        const id = std.fmt.parseInt(midi_learn.ParamId, fields.next() orelse continue, 10) catch continue;
        const min = std.fmt.parseFloat(f32, fields.next() orelse continue) catch continue;
        const max = std.fmt.parseFloat(f32, fields.next() orelse continue) catch continue;
        if (!std.math.isFinite(min) or !std.math.isFinite(max)) continue;
        ml.map_cc(cc, id, min, max);
        count += 1;
    }
    return count;
}

/// Read `path` into `ml`; 0 when there is no file yet.
pub fn load(path: []const u8, ml: *midi_learn.MidiLearn) usize {
    var bytes: [FILE_ROOM]u8 = undefined;
    const file = std.fs.cwd().openFile(path, .{}) catch return 0;
    defer file.close();
    const length = file.readAll(&bytes) catch return 0;
    return apply(bytes[0..length], ml);
}

test "midi map file: the mappings come back as they were written, other lines are left out (#540)" {
    var map = [_]?midi_learn.CcMapping{null} ** 128;
    map[1] = .{ .param_id = 31, .min = 20, .max = 20000 };
    map[74] = .{ .param_id = 1032, .min = 0, .max = 1 };
    map[127] = .{ .param_id = 5, .min = 0, .max = 4 };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/config/worldsynth/midi-map", .{dir});
    try save(path, &map);

    var ml = midi_learn.MidiLearn{};
    try std.testing.expectEqual(@as(usize, 3), load(path, &ml));
    var read: [128]?midi_learn.CcMapping = undefined;
    try std.testing.expect(ml.mappings(&read));
    for (map, read) |want, got| try std.testing.expectEqual(want, got);

    var other = midi_learn.MidiLearn{};
    try std.testing.expectEqual(@as(usize, 1), apply("# note\n200 1 0 1\nabc\n5 9 0 nan\n7 31 20 20000\n", &other));
    try std.testing.expectEqual(@as(usize, 0), load("/nonexistent/worldsynth/midi-map", &other));
}
