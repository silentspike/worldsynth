//! The sound files a preset names (its layers' `samples`): names below the
//! folder `samples` of a bank, so that a bank plays on any machine and no
//! preset carries a path of the machine it was made on.
//!
//! In the engine and in a host's project a file is its path (the section
//! WSSM of the tail, engine/sample_paths.zig). Here the two are turned into
//! each other: a preset that is read gets its names as paths into its tail,
//! one that is written gives the paths below a bank as names and keeps the
//! others in the tail, as before.
//!
//! A name is parts joined by slashes, none of them `.`, `..` or hidden, and
//! ends in `.wav`. It is looked for part by part from the bank's folder
//! without following a link: what a bank names lies in it.
//!
//! Not for the audio thread.

const std = @import("std");
const builtin = @import("builtin");
const sample_paths = @import("../engine/sample_paths.zig");
const mod_shapes = @import("../engine/mod_shapes.zig");
const seq_patterns = @import("../engine/seq_patterns.zig");
const taxonomy = @import("taxonomy.zig");

pub const LAYERS = sample_paths.LAYERS;
pub const OSCS = sample_paths.OSCS;
pub const Paths = sample_paths.Paths;
/// The folder of a bank that holds its sound files.
pub const FOLDER = "samples";
const ENDING = ".wav";
pub const NAME_MAX: usize = 255;

/// The names of a preset, by layer and oscillator.
pub const Names = [LAYERS][OSCS]?[]const u8;
pub const NONE: Names = .{.{null} ** OSCS} ** LAYERS;

pub fn valid(name: []const u8) bool {
    if (name.len <= ENDING.len or name.len > NAME_MAX or !std.unicode.utf8ValidateSlice(name)) return false;
    if (!std.ascii.eqlIgnoreCase(name[name.len - ENDING.len ..], ENDING)) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        // `.` and `..` begin with a dot, an absolute path with an empty part.
        if (part.len == 0 or part[0] == '.') return false;
        for (part) |c| {
            if (c < 0x20 or c == 0x7f or c == '\\') return false;
        }
    }
    return true;
}

/// What lies where a bank would have the file `name`.
const There = enum {
    /// A file of the bank.
    file,
    nothing,
    /// A link, a folder or a device, or a folder behind a link on the way:
    /// no file of the bank, and nothing to open in its place.
    refused,
};

fn look(bank: []const u8, name: []const u8) There {
    if (!valid(name)) return .refused;
    // The bank's own folder may be a link: it is where the user put it.
    var dir = std.fs.cwd().openDir(bank, .{}) catch |err| return notThere(err);
    defer dir.close();
    const folder = dir.openDir(FOLDER, .{ .no_follow = true }) catch |err| return notThere(err);
    dir.close();
    dir = folder;
    var rest = name;
    while (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const next = dir.openDir(rest[0..slash], .{ .no_follow = true }) catch |err| return notThere(err);
        dir.close();
        dir = next;
        rest = rest[slash + 1 ..];
    }
    if (comptime builtin.os.tag == .windows) {
        const stat = dir.statFile(rest) catch |err| return notThere(err);
        return if (stat.kind == .file) .file else .refused;
    }
    const stat = std.posix.fstatat(dir.fd, rest, std.posix.AT.SYMLINK_NOFOLLOW) catch |err| return notThere(err);
    return if (std.posix.S.ISREG(stat.mode)) .file else .refused;
}

fn notThere(err: anyerror) There {
    return if (err == error.FileNotFound) .nothing else .refused;
}

fn pathIn(bank: []const u8, name: []const u8, buf: *[sample_paths.PATH_MAX]u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/" ++ FOLDER ++ "/{s}", .{ std.mem.trimRight(u8, bank, "/"), name }) catch null;
}

/// The path of the file `name` of the bank in the folder `bank`, in `buf`;
/// null when the bank has no such file, or only behind a link.
pub fn pathOf(bank: []const u8, name: []const u8, buf: *[sample_paths.PATH_MAX]u8) ?[]const u8 {
    return if (look(bank, name) == .file) pathIn(bank, name, buf) else null;
}

/// The path a file that no bank has would have, in the first of `banks`
/// where nothing lies in its place: the engine opens a path as it stands,
/// and a link there would take it out of the bank.
fn wantedPath(banks: []const []const u8, name: []const u8, buf: *[sample_paths.PATH_MAX]u8) ?[]const u8 {
    for (banks) |bank| {
        if (look(bank, name) == .nothing) return pathIn(bank, name, buf);
    }
    return null;
}

/// Where the bank of the preset file at `path` can be: its folder, and where
/// that is the folder of a family in a bank (`fm`, `init`), the one above. Not
/// above any other: a folder `samples` is common in a home folder, and its
/// file of the same name would play in place of the preset's.
fn bankFolders(path: []const u8) [2]?[]const u8 {
    const own = std.fs.path.dirname(path) orelse return .{ ".", null };
    const last = std.fs.path.basename(own);
    if (taxonomy.familyById(last) == null and !std.mem.eql(u8, last, "init")) return .{ own, null };
    return .{ own, std.fs.path.dirname(own) orelse "." };
}

/// The folder of the bank the preset file at `path` lies in: the first of
/// `bankFolders` with a folder of sound files.
pub fn bankOf(path: []const u8) ?[]const u8 {
    for (bankFolders(path)) |at| {
        const bank = at orelse continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const folder = std.fmt.bufPrint(&buf, "{s}/" ++ FOLDER, .{bank}) catch return null;
        var dir = std.fs.cwd().openDir(folder, .{ .no_follow = true }) catch continue;
        dir.close();
        return bank;
    }
    return null;
}

/// The name of the file at `path` when it lies below the folder of `bank`.
fn nameIn(bank: []const u8, path: []const u8) ?[]const u8 {
    const root = std.mem.trimRight(u8, bank, "/");
    if (!std.mem.startsWith(u8, path, root)) return null;
    const below = path[root.len..];
    if (!std.mem.startsWith(u8, below, "/" ++ FOLDER ++ "/")) return null;
    const name = below[FOLDER.len + 2 ..];
    return if (valid(name)) name else null;
}

/// The name under which the file at `path` is found again in `banks`, asked
/// in their order; null: it lies outside, or another file of that name
/// comes before it. A file that is gone keeps its name, so that a preset
/// saved without its bank's files still asks for them.
pub fn nameOf(banks: []const []const u8, path: []const u8) ?[]const u8 {
    for (banks) |bank| {
        const name = nameIn(bank, path) orelse continue;
        var buf: [sample_paths.PATH_MAX]u8 = undefined;
        const found = firstPath(banks, name, &buf) orelse return if (look(bank, name) == .nothing) name else null;
        return if (std.mem.eql(u8, found, path)) name else null;
    }
    return null;
}

/// The file `name` of the first of `banks` that has it.
pub fn firstPath(banks: []const []const u8, name: []const u8, buf: *[sample_paths.PATH_MAX]u8) ?[]const u8 {
    for (banks) |bank| {
        if (pathOf(bank, name, buf)) |path| return path;
    }
    return null;
}

/// Where the section of the files stands in `tail`. Without one, both ends
/// are the place it belongs to: behind the shapes and the patterns. The
/// sections of a tail begin alike, with a name, a version (u16) and the
/// length of what follows (u32).
const Section = struct { start: usize, end: usize };

fn sectionIn(tail: []const u8) Section {
    var at: usize = 0;
    var place: usize = 0;
    while (at + 10 <= tail.len) {
        const length: usize = std.mem.readInt(u32, tail[at + 6 ..][0..4], .little);
        if (length > tail.len - at - 10) break;
        const end = at + 10 + length;
        const name = tail[at..][0..4];
        if (std.mem.eql(u8, name, &sample_paths.MAGIC)) return .{ .start = at, .end = end };
        at = end;
        if (std.mem.eql(u8, name, &mod_shapes.MAGIC) or std.mem.eql(u8, name, &seq_patterns.MAGIC)) place = end;
    }
    return .{ .start = place, .end = place };
}

fn pathsIn(tail: []const u8, at: Section) sample_paths.Paths {
    var paths: sample_paths.Paths = undefined;
    _ = sample_paths.read_paths(tail[at.start..at.end], &paths);
    return paths;
}

/// How many files a tail names by their path: those of no bank, which play
/// on this machine alone.
pub fn pathCount(tail: []const u8) usize {
    var count: usize = 0;
    for (pathsIn(tail, sectionIn(tail))) |row| for (row) |p| {
        if (p.len > 0) count += 1;
    };
    return count;
}

/// The tail of a preset for the engine: `tail` with the files of `names` as
/// the paths they have in the first of `banks` that holds them. A file that
/// no bank has is told in `missing` and gets the path it would have
/// (wantedPath): the engine finds nothing there, and a save names it again.
/// The names win over a path the tail has for the same oscillator. The
/// caller frees it.
pub fn intoTail(allocator: std.mem.Allocator, tail: []const u8, names: *const Names, banks: []const []const u8, missing: *[LAYERS][OSCS]bool) ![]u8 {
    missing.* = .{.{false} ** OSCS} ** LAYERS;
    const at = sectionIn(tail);
    var paths = pathsIn(tail, at);
    for (names, &paths, missing) |row, *to, *gone| for (row, to, gone) |maybe, *path, *is_gone| {
        const name = maybe orelse continue;
        if (firstPath(banks, name, &path.bytes)) |found| {
            path.len = found.len;
        } else {
            path.len = if (wantedPath(banks, name, &path.bytes)) |wanted| wanted.len else 0;
            is_gone.* = true;
        }
    };
    return withPaths(allocator, tail, at, &paths);
}

/// The tail of the engine for a preset: the files that a bank of `banks`
/// has as names (in `names`, their text in `held`), the others left in it
/// by their path. The caller frees it; `names` hold while `held` does.
pub fn outOfTail(allocator: std.mem.Allocator, tail: []const u8, banks: []const []const u8, held: *sample_paths.Paths, names: *Names) ![]u8 {
    names.* = NONE;
    const at = sectionIn(tail);
    held.* = pathsIn(tail, at);
    var left = held.*;
    for (held, names, &left) |*row, *to, *kept| for (row, to, kept) |*path, *name, *still| {
        if (path.len == 0) continue;
        name.* = nameOf(banks, path.text()) orelse continue;
        still.len = 0;
    };
    return withPaths(allocator, tail, at, &left);
}

fn withPaths(allocator: std.mem.Allocator, tail: []const u8, at: Section, paths: *const sample_paths.Paths) ![]u8 {
    var section: [sample_paths.SECTION_MAX]u8 = undefined;
    const n = sample_paths.write_paths(paths, &section);
    return std.mem.concat(allocator, u8, &.{ tail[0..at.start], section[0..n], tail[at.end..] });
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "sample names: a name stays below the folder of its bank" {
    for ([_][]const u8{ "kick.wav", "drums/909 kick.WAV", "Flöte/c4.wav" }) |name| try testing.expect(valid(name));
    for ([_][]const u8{
        "",         ".wav",           "kick.aif", "/kick.wav", "../kick.wav", "drums/../../kick.wav", "./kick.wav",
        "a//b.wav", "drums/.hid.wav", "a\\b.wav", "a\nb.wav",  "kick.wav/",   "x" ** 252 ++ ".wav",   "a\x00b.wav",
        "\xff.wav",
    }) |name| testing.expect(!valid(name)) catch |err| {
        std.debug.print("taken as a name: {s}\n", .{name});
        return err;
    };
}

/// Two banks in `tmp`, a file outside both and links that lead out.
const TestBanks = struct {
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    user_buf: [std.fs.max_path_bytes]u8 = undefined,
    factory_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    banks: [2][]const u8 = undefined,

    fn make(self: *TestBanks, tmp: *std.testing.TmpDir) !void {
        for ([_][]const u8{ "user/samples", "factory/samples/drums", "elsewhere" }) |dir| try tmp.dir.makePath(dir);
        for ([_][]const u8{ "user/samples/own.wav", "factory/samples/drums/kick.wav", "factory/samples/own.wav", "factory/samples/far.wav", "elsewhere/out.wav" }) |file|
            try tmp.dir.writeFile(.{ .sub_path = file, .data = "RIFF" });
        try tmp.dir.symLink("../../elsewhere/out.wav", "factory/samples/link.wav", .{});
        try tmp.dir.symLink("../../elsewhere", "factory/samples/way", .{ .is_directory = true });
        self.root = try tmp.dir.realpath(".", &self.root_buf);
        self.banks = .{
            try std.fmt.bufPrint(&self.user_buf, "{s}/user", .{self.root}),
            try std.fmt.bufPrint(&self.factory_buf, "{s}/factory/", .{self.root}),
        };
    }
};

test "sample names: a file is found in the first bank that has it, and not behind a link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var at = TestBanks{};
    try at.make(&tmp);
    var buf: [sample_paths.PATH_MAX]u8 = undefined;
    var want: [sample_paths.PATH_MAX]u8 = undefined;
    for ([_][2][]const u8{
        .{ "own.wav", "user/samples/own.wav" },
        .{ "drums/kick.wav", "factory/samples/drums/kick.wav" },
        .{ "far.wav", "factory/samples/far.wav" },
    }) |case| {
        const path = try std.fmt.bufPrint(&want, "{s}/{s}", .{ at.root, case[1] });
        try testing.expectEqualStrings(path, firstPath(&at.banks, case[0], &buf) orelse return error.TestUnexpectedResult);
        // And back.
        try testing.expectEqualStrings(case[0], nameOf(&at.banks, path) orelse return error.TestUnexpectedResult);
    }
    for ([_][]const u8{ "link.wav", "way/out.wav", "gone.wav", "drums", "../../elsewhere/out.wav" }) |name|
        try testing.expectEqual(@as(?[]const u8, null), firstPath(&at.banks, name, &buf));
    for ([_][]const u8{
        "elsewhere/out.wav",
        "factory/samples/link.wav",
        // The name would find the user's file of that name.
        "factory/samples/own.wav",
        "user/samples/../../elsewhere/out.wav",
        "user/samplesbeside/own.wav",
    }) |file| try testing.expectEqual(@as(?[]const u8, null), nameOf(&at.banks, try std.fmt.bufPrint(&want, "{s}/{s}", .{ at.root, file })));
}

test "sample names: the bank of a preset is its folder, or the one above its family; not a home folder with sounds in it" {
    const Case = struct { []const u8, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "/b/fm/x.wsp", "/b/fm", "/b" },
        .{ "/b/init/x.wsp", "/b/init", "/b" },
        .{ "/b/bass/x.wsp", "/b/bass", null },
        .{ "/x.wsp", "/", null },
        .{ "fm/x.wsp", "fm", "." },
        .{ "x.wsp", ".", null },
        .{ "../x.wsp", "..", null },
        .{ "b/../x.wsp", "b/..", null },
    }) |case| {
        const at = bankFolders(case[0]);
        try testing.expectEqualStrings(case[1], at[0].?);
        try testing.expectEqualStrings(case[2] orelse "none", at[1] orelse "none");
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("home/samples");
    try tmp.dir.makePath("home/downloads/fm");
    try tmp.dir.makePath("home/fm");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath("home", &root_buf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "x.wsp", "fm/x.wsp" }) |name|
        try testing.expectEqualStrings(root, bankOf(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name })).?);
    for ([_][]const u8{ "downloads/x.wsp", "downloads/fm/x.wsp" }) |name|
        try testing.expectEqual(@as(?[]const u8, null), bankOf(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name })));
}

test "sample names: a missing file gets no path where a link or anything else lies in its place" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var at = TestBanks{};
    try at.make(&tmp);
    // In the first bank, where a missing file would get its path: a link to
    // a file, one that leads nowhere, a folder of links and a folder.
    try tmp.dir.symLink("../../elsewhere/out.wav", "user/samples/link.wav", .{});
    try tmp.dir.symLink("../../elsewhere/later.wav", "user/samples/later.wav", .{});
    try tmp.dir.symLink("../../elsewhere", "user/samples/way", .{ .is_directory = true });
    try tmp.dir.makePath("user/samples/folder.wav");
    var want: [sample_paths.PATH_MAX]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "link.wav", "" }, // a link in both banks
        .{ "way/new.wav", "" }, // behind a link in both
        .{ "later.wav", "factory/samples/later.wav" },
        .{ "folder.wav", "factory/samples/folder.wav" },
        .{ "gone.wav", "user/samples/gone.wav" },
    }) |case| {
        var names = NONE;
        names[0][0] = case[0];
        var missing: [LAYERS][OSCS]bool = undefined;
        const tail = try intoTail(a, "", &names, &at.banks, &missing);
        defer a.free(tail);
        try testing.expect(missing[0][0]);
        const paths = pathsIn(tail, sectionIn(tail));
        const path = if (case[1].len == 0) "" else try std.fmt.bufPrint(&want, "{s}/{s}", .{ at.root, case[1] });
        try testing.expectEqualStrings(path, paths[0][0].text());
        // And the name is there again in the next save, where there is a path.
        if (path.len > 0) try testing.expectEqualStrings(case[0], nameOf(&at.banks, path) orelse return error.TestUnexpectedResult);
    }
}

test "sample names: the tail of the engine gives a bank's files as names and takes them back, the rest of it untouched" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var at = TestBanks{};
    try at.make(&tmp);
    // What the engine writes: the shapes, the patterns, the files, the tuning.
    const before = mod_shapes.MAGIC ++ "\x01\x00\x03\x00\x00\x00abc" ++ seq_patterns.MAGIC ++ "\x01\x00\x02\x00\x00\x00de";
    const after = "WSTU\x01\x00\x01\x00\x00\x00f";
    var paths = [_][OSCS]sample_paths.Path{[_]sample_paths.Path{.{}} ** OSCS} ** LAYERS;
    for ([_]struct { usize, usize, []const u8 }{
        .{ 0, 0, "factory/samples/drums/kick.wav" },
        .{ 1, 2, "elsewhere/out.wav" },
        .{ 3, 1, "user/samples/own.wav" },
    }) |file| {
        const p = &paths[file[0]][file[1]];
        p.len = (try std.fmt.bufPrint(&p.bytes, "{s}/{s}", .{ at.root, file[2] })).len;
    }
    var section: [sample_paths.SECTION_MAX]u8 = undefined;
    const engine_tail = try std.mem.concat(a, u8, &.{ before, section[0..sample_paths.write_paths(&paths, &section)], after });
    defer a.free(engine_tail);

    var held: sample_paths.Paths = undefined;
    var names: Names = undefined;
    const written = try outOfTail(a, engine_tail, &at.banks, &held, &names);
    defer a.free(written);
    try testing.expectEqualStrings("drums/kick.wav", names[0][0].?);
    try testing.expectEqualStrings("own.wav", names[3][1].?);
    try testing.expectEqual(@as(?[]const u8, null), names[1][2]);
    try testing.expectEqual(@as(usize, 1), pathCount(written));
    try testing.expect(std.mem.indexOf(u8, written, "/samples/") == null);

    var missing: [LAYERS][OSCS]bool = undefined;
    const back = try intoTail(a, written, &names, &at.banks, &missing);
    defer a.free(back);
    try testing.expectEqualSlices(u8, engine_tail, back);
    for (missing) |row| for (row) |gone| try testing.expect(!gone);

    // A file that is gone: told, and named again by the next save. No section
    // in the tail: it comes where the engine looks for it, in front of the
    // tuning.
    try tmp.dir.deleteFile("user/samples/own.wav");
    try tmp.dir.deleteFile("factory/samples/own.wav");
    const bare = try std.mem.concat(a, u8, &.{ before, after });
    defer a.free(bare);
    const less = try intoTail(a, bare, &names, &at.banks, &missing);
    defer a.free(less);
    try testing.expect(missing[3][1] and !missing[0][0]);
    try testing.expectEqual(@as(usize, 2), pathCount(less));
    const named = try outOfTail(a, less, &at.banks, &held, &names);
    defer a.free(named);
    try testing.expectEqualStrings("own.wav", names[3][1].?);
    try testing.expectEqual(@as(usize, 0), pathCount(named));
    try testing.expect(std.mem.startsWith(u8, less, before ++ "WSSM") and std.mem.endsWith(u8, less, after));
}
