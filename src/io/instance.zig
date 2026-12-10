//! Engines side by side on one machine (#536).
//!
//! An engine held one lock (/tmp/worldsynth.lock), one control socket
//! (/tmp/synth.sock) and recorded into /srv/ears: a second engine on the
//! same machine killed the first (the lock names its holder and a new
//! engine stops it) or took its socket and its recordings. With
//! `--instance NAME` an engine has its own lock, socket and capture files
//! (NAME after the usual name) and records into /srv/ears/NAME. Without it
//! everything stays where it was.
//!
//! What it records stays under /srv/ears (the decision of #536): the name
//! takes letters, digits, '_' and '-' only, so it is one directory below
//! /srv/ears and never "..", and that directory is taken only as itself,
//! not through a symbolic link (ears_dir_ready).

const std = @import("std");

/// The longest name of an instance.
pub const NAME_MAX: usize = 32;

/// Where every engine records (#536).
pub const EARS_ROOT = "/srv/ears";

/// Whether `name` names an instance: letters, digits, '_' and '-', 1 to
/// NAME_MAX of them. It goes into paths.
pub fn is_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

pub const Instance = struct {
    name_buf: [NAME_MAX]u8 = undefined,
    name_len: usize = 0,

    /// The engine without a name: the paths it always had.
    pub const default: Instance = .{};

    pub fn of(given: []const u8) error{BadName}!Instance {
        if (!is_name(given)) return error.BadName;
        var self: Instance = .{};
        @memcpy(self.name_buf[0..given.len], given);
        self.name_len = given.len;
        return self;
    }

    pub fn name(self: *const Instance) ?[]const u8 {
        return if (self.name_len == 0) null else self.name_buf[0..self.name_len];
    }

    /// `base ++ suffix`, or `base ++ "-" ++ name ++ suffix` for a named
    /// instance: "/tmp/worldsynth" and ".lock" give /tmp/worldsynth-NAME.lock.
    pub fn path(self: *const Instance, buf: []u8, base: []const u8, suffix: []const u8) error{NoSpaceLeft}![]const u8 {
        return if (self.name()) |n|
            std.fmt.bufPrint(buf, "{s}-{s}{s}", .{ base, n, suffix })
        else
            std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix });
    }

    /// The directory the engine records into below `root` (EARS_ROOT):
    /// root itself, or root/NAME.
    pub fn ears_dir(self: *const Instance, buf: []u8, root: []const u8) error{NoSpaceLeft}![]const u8 {
        return if (self.name()) |n|
            std.fmt.bufPrint(buf, "{s}/{s}", .{ root, n })
        else
            std.fmt.bufPrint(buf, "{s}", .{root});
    }

    /// Makes the directory of a named instance below `root` if it is not
    /// there and says whether the engine may record into it: a directory
    /// of its own, not a symbolic link to somewhere else. The root is the
    /// administrator's and is taken as it is.
    pub fn ears_dir_ready(self: *const Instance, root: []const u8) bool {
        const n = self.name() orelse return true;
        var dir = std.fs.openDirAbsolute(root, .{}) catch return false;
        defer dir.close();
        dir.makeDir(n) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return false,
        };
        return is_own_dir(dir, n);
    }
};

/// Whether `name` in `dir` is a directory itself (lstat: a symbolic link
/// to one is not).
fn is_own_dir(dir: std.fs.Dir, name: []const u8) bool {
    var sub = dir.openDir(name, .{ .no_follow = true }) catch return false;
    sub.close();
    return true;
}

/// The instance of this process, set once from the command line before any
/// thread starts; read by the engine's paths (lock, control socket,
/// recordings).
pub var current: Instance = .default;

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "instance: a name is letters, digits, _ and -, up to 32; nothing that leaves its directory (#536)" {
    try testing.expect(is_name("ears"));
    try testing.expect(is_name("desk-1_b"));
    try testing.expect(is_name("a" ** NAME_MAX));
    try testing.expect(!is_name("a" ** (NAME_MAX + 1)));
    try testing.expect(!is_name(""));
    try testing.expect(!is_name(".."));
    try testing.expect(!is_name("."));
    try testing.expect(!is_name("../tmp"));
    try testing.expect(!is_name("a/b"));
    try testing.expect(!is_name("a b"));
    try testing.expect(!is_name("a\x00"));
    try testing.expectError(error.BadName, Instance.of("../home"));
}

test "instance: without a name every path is what it was; with one, its own (#536)" {
    var buf: [128]u8 = undefined;
    const plain = Instance.default;
    try testing.expectEqualStrings("/tmp/worldsynth.lock", try plain.path(&buf, "/tmp/worldsynth", ".lock"));
    try testing.expectEqualStrings("/tmp/synth.sock", try plain.path(&buf, "/tmp/synth", ".sock"));
    try testing.expectEqualStrings("/srv/ears", try plain.ears_dir(&buf, EARS_ROOT));
    const named = try Instance.of("ears");
    try testing.expectEqualStrings("/tmp/worldsynth-ears.lock", try named.path(&buf, "/tmp/worldsynth", ".lock"));
    try testing.expectEqualStrings("/tmp/synth-ears.sock", try named.path(&buf, "/tmp/synth", ".sock"));
    try testing.expectEqualStrings("/srv/ears/ears", try named.ears_dir(&buf, EARS_ROOT));
    var small: [8]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, named.path(&small, "/tmp/worldsynth", ".lock"));
}

test "instance: its directory is made below the root and taken only as itself, never through a link out of it (#536)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("root");
    try tmp.dir.makeDir("outside");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath("root", &root_buf);
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside = try tmp.dir.realpath("outside", &outside_buf);

    // Made where it belongs.
    const a = try Instance.of("a");
    try testing.expect(a.ears_dir_ready(root));
    var root_dir = try tmp.dir.openDir("root", .{});
    defer root_dir.close();
    try root_dir.access("a", .{});
    // Again: it is there, still its own.
    try testing.expect(a.ears_dir_ready(root));

    // A link in its place to a directory outside: refused.
    try root_dir.symLink(outside, "b", .{ .is_directory = true });
    const b = try Instance.of("b");
    try testing.expect(!b.ears_dir_ready(root));

    // A file in its place: refused.
    (try root_dir.createFile("c", .{})).close();
    const c = try Instance.of("c");
    try testing.expect(!c.ears_dir_ready(root));

    // No root: refused, nothing made.
    var gone_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const gone = try std.fmt.bufPrint(&gone_buf, "{s}/none", .{root});
    try testing.expect(!a.ears_dir_ready(gone));

    // The engine without a name records into the root as it is.
    try testing.expect(Instance.default.ears_dir_ready(root));
}
