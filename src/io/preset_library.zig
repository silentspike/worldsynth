//! The presets of the standalone (#540, #184, #202): the user's own sounds
//! and the factory bank, as files.
//!
//! A preset is a file of `presets/format.zig`: every parameter
//! of layers A to D by name, their scenes, the MSEG shapes and sequencer
//! patterns, and what the sound is (name, category, tags, author,
//! description). The files of #540 held the bytes of a CLAP state
//! (`clap_state.encode_state`) and still load; `upgrade` rewrites them as
//! the current version and keeps each original in `.v1-backup/`.
//!
//! The user's presets live in `$XDG_DATA_HOME/worldsynth/presets` (else
//! `~/.local/share/worldsynth/presets`), one `<name>.wsp` each. Factory
//! folders are only read: a preset in one is named by its path below the
//! folder (`wavetable/wt-pad-glass-choir-001.wsp`). The library knows the
//! engine only through `Host` (its layer states, scene managers and two
//! calls that stop and restart the scene workers), so it is tested on
//! plain states. Not for the audio thread: it reads and writes files.

const std = @import("std");
const param = @import("../engine/param.zig");
const scenes_mod = @import("../engine/scenes.zig");
const clap_state = @import("clap_state.zig");
const format = @import("../presets/format.zig");
const convert = @import("../presets/convert.zig");
const taxonomy = @import("../presets/taxonomy.zig");
const sample_names = @import("../presets/sample_names.zig");
const sample_paths = @import("../engine/sample_paths.zig");
const sound_meta = @import("../presets/sound_meta.zig");
const build_options = @import("build_options");
const preset_measure = @import("preset_measure.zig");
const Cancel = @import("../presets/render.zig").Cancel;

const log = std.log.scoped(.preset_library);

pub const EXTENSION = format.EXTENSION;
/// Longest name of a preset, in bytes.
pub const NAME_MAX: usize = 64;
/// Most presets a list names, of each bank.
pub const LIST_MAX: usize = 1024;
/// Most factory folders.
pub const FACTORY_DIRS_MAX: usize = 4;
/// Longest path of a factory preset below its folder.
pub const REF_MAX: usize = 160;
/// The part of a description the list carries (the search reads it).
pub const LIST_DESCRIPTION_MAX: usize = 200;
/// Most bytes a preset file may have.
pub const FILE_MAX: usize = 1 << 20;
/// Where `upgrade` keeps the originals, inside the user's folder.
pub const BACKUP_DIR = ".v1-backup";

/// The longest entry of a list. Every text of a factory file may hold
/// characters JSON writes as \u00XX (six bytes each); the names of the
/// engines are tags.
const ESCAPED: usize = 6;
const ENTRY_MAX: usize = 256 + 64 + ESCAPED * (NAME_MAX + REF_MAX + taxonomy.TAG_MAX + format.AUTHOR_MAX + LIST_DESCRIPTION_MAX) +
    2 * taxonomy.TAGS_PER_PRESET_MAX * (ESCAPED * taxonomy.TAG_MAX + 3);
/// The room of a `preset_list` message: the taxonomy, both banks and every folder at their longest.
pub const LIST_ROOM: usize = 512 + TAXONOMY_ROOM + ESCAPED * std.fs.max_path_bytes * (1 + FACTORY_DIRS_MAX) + 2 * LIST_MAX * ENTRY_MAX;
/// The categories, facets and families the list carries (taxonomy.writeJson).
const TAXONOMY_ROOM: usize = 8192;

pub const Error = error{
    /// Empty, too long, or with a character a file name or the JSON of the
    /// list should not carry (see `validName`); for a factory preset a path
    /// that leaves its folder.
    InvalidName,
    /// A category or tag the taxonomy does not have, or meta too long.
    InvalidMeta,
    NotFound,
    /// The file is larger than any preset.
    TooLarge,
    /// The file holds no preset or state this build can read.
    NotAState,
    /// The preset folder cannot be made, read or written.
    Io,
};

pub const Bank = enum {
    user,
    factory,

    pub fn of(text: []const u8) ?Bank {
        return std.meta.stringToEnum(Bank, text);
    }
};

/// What the library needs of the engine.
pub const Host = struct {
    states: [param.LAYER_COUNT]*param.ParamState,
    managers: [param.LAYER_COUNT]*scenes_mod.SceneManager,
    ctx: ?*anyopaque = null,
    /// Stops the scene workers while the scenes are rewritten; returns whether they ran.
    pause_scenes: ?*const fn (?*anyopaque) bool = null,
    /// Starts them again as they ran.
    resume_scenes: ?*const fn (?*anyopaque, bool) void = null,
    /// The MSEG shapes and sequencer patterns, after the scenes (clap_state.Tail).
    tail: ?clap_state.Tail = null,
    /// The plugin: its layers are the engine's while one runs and its own
    /// otherwise, so a save asks where they are each time (null: the fields
    /// above stand).
    resolve: ?*const fn (?*anyopaque) Host = null,
    /// The plugin: a preset goes in as a state the host loads does
    /// (clap_state.load_into_plugin), into its own layers and then the
    /// engine's; its sound files are looked for in the folders given. The
    /// report is told what of the file was not taken as it stands. False
    /// when the bytes hold no preset.
    load_bytes: ?*const fn (?*anyopaque, []const u8, []const []const u8, *format.Report) bool = null,
};

/// `$XDG_DATA_HOME`, else `~/.local/share`, in `buf`; null without a home.
pub fn dataHome(buf: []u8) ?[]const u8 {
    if (std.posix.getenv("XDG_DATA_HOME")) |data| {
        if (data.len > 0) return std.fmt.bufPrint(buf, "{s}", .{data}) catch null;
    }
    const home = std.posix.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/share", .{home}) catch null;
}

/// Where the user's presets are kept, in `buf`; null without a home.
pub fn defaultDir(buf: []u8) ?[]const u8 {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = dataHome(&home_buf) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/worldsynth/presets", .{home}) catch null;
}

/// A name a preset may have: 1 to 64 bytes; no slash or backslash, no
/// control character, no quote (the list is JSON), not starting with a dot
/// or a space and not ending with a space. Other characters, also UTF-8
/// letters, are taken as they are.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    if (name[0] == '.' or name[0] == ' ' or name[name.len - 1] == ' ') return false;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '/' or c == '\\' or c == '"') return false;
    }
    return std.unicode.utf8ValidateSlice(name);
}

/// A path of a factory preset below its folder: parts that are valid
/// names, joined by slashes, ending in `.wsp`; nothing that leaves the folder.
pub fn validRef(ref: []const u8) bool {
    if (ref.len == 0 or ref.len > REF_MAX or !std.mem.endsWith(u8, ref, EXTENSION)) return false;
    var parts = std.mem.splitScalar(u8, ref, '/');
    while (parts.next()) |part| {
        if (!validName(part)) return false;
    }
    return true;
}

/// What a save says about the sound; null fields keep what the preset
/// said before (nothing for a new one).
pub const MetaInput = struct {
    category: ?[]const u8 = null,
    tags: ?[]const []const u8 = null,
    author: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

fn validText(text: []const u8, max: usize) bool {
    if (text.len > max or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |c| {
        if (c < 0x20 and c != '\n' and c != '\t') return false;
    }
    return true;
}

pub fn validMeta(m: MetaInput) bool {
    if (m.category) |c| {
        if (c.len > 0 and taxonomy.categoryOf(c) == null) return false;
    }
    if (m.tags) |tags| {
        if (tags.len > taxonomy.TAGS_PER_PRESET_MAX) return false;
        for (tags, 0..) |t, i| {
            if (!taxonomy.validTag(t)) return false;
            for (tags[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier, t)) return false;
            }
        }
    }
    if (m.author) |a| {
        if (!validText(a, format.AUTHOR_MAX)) return false;
    }
    if (m.description) |d| {
        if (!validText(d, format.DESCRIPTION_MAX)) return false;
    }
    return true;
}

pub const UpgradeResult = struct {
    converted: usize = 0,
    /// Already of the current version.
    current: usize = 0,
    /// Holding no state, or not to be read (left as they are).
    unreadable: usize = 0,
    /// Whether the presets without a character are being measured:
    /// those converted, and any others the folder holds.
    measuring: bool = false,
    /// Of an older version, with something this build does not know: left
    /// as they are, writing them anew would lose it. They load all the same.
    kept: usize = 0,
};

/// The folders of the factory bank, read only (the library's, and the
/// plugin's preset discovery, clap_presets.zig).
pub const FactoryDirs = struct {
    bufs: [FACTORY_DIRS_MAX][std.fs.max_path_bytes]u8 = undefined,
    lens: [FACTORY_DIRS_MAX]usize = .{0} ** FACTORY_DIRS_MAX,
    count: usize = 0,

    /// A folder that exists, once. Returns whether it was taken.
    pub fn add(self: *FactoryDirs, given: []const u8) bool {
        if (self.count == FACTORY_DIRS_MAX or given.len == 0 or given.len >= std.fs.max_path_bytes) return false;
        // Kept resolved: a host names a file by its real path, and
        // "lib/../share" is not a prefix of it (found probing the .clap).
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fs.cwd().realpath(given, &real_buf) catch return false;
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.path(i), dir)) return false;
        }
        @memcpy(self.bufs[self.count][0..dir.len], dir);
        self.lens[self.count] = dir.len;
        self.count += 1;
        return true;
    }

    /// The folders this build looks for: `$WORLDSYNTH_FACTORY_PRESETS`
    /// (folders separated by colons), `factory` beside the program,
    /// `share/worldsynth/presets/factory` beside the program's `bin`,
    /// `worldsynth/factory` in the data home (a user's own install), and
    /// `worldsynth/presets/factory` in `$XDG_DATA_DIRS` (else /usr/local/share and /usr/share). Returns how
    /// many exist. In the plugin the program is the host: the folder beside
    /// the `.clap` comes from `addBeside`.
    pub fn findDefaults(self: *FactoryDirs) usize {
        if (std.posix.getenv("WORLDSYNTH_FACTORY_PRESETS")) |list| {
            var dirs = std.mem.tokenizeScalar(u8, list, ':');
            while (dirs.next()) |d| _ = self.add(d);
        }
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fs.selfExeDirPath(&exe_buf)) |exe_dir| self.addBeside(exe_dir) else |_| {}
        // A user's own install (the plugin in ~/.clap): the data home.
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (dataHome(&home_buf)) |home| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}/worldsynth/factory", .{home})) |d| _ = self.add(d) else |_| {}
        }
        const data_dirs = std.posix.getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
        var dirs = std.mem.tokenizeScalar(u8, data_dirs, ':');
        while (dirs.next()) |d| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}/worldsynth/presets/factory", .{d})) |path_text| _ = self.add(path_text) else |_| {}
        }
        return self.count;
    }

    /// The bank of a folder of programs: `factory` in it (an unpacked
    /// release: the program, the `.clap` and `factory/` side by side), or
    /// the one of its prefix. `factory` is a common name, and in a plugin
    /// the program is the host: the folder counts only with the `init/`
    /// that every bank of this project holds, else a stranger's folder
    /// would be listed as factory presets and take one of the places.
    pub fn addBeside(self: *FactoryDirs, bin_dir: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{s}/factory/init", .{bin_dir})) |init_dir| {
            if (std.fs.cwd().openDir(init_dir, .{})) |found| {
                var dir = found;
                dir.close();
                _ = self.add(std.fs.path.dirname(init_dir).?);
            } else |_| {}
        } else |_| {}
        self.addPrefix(bin_dir);
    }

    /// `../share/worldsynth/presets/factory` of a folder of programs (an
    /// install under a prefix).
    pub fn addPrefix(self: *FactoryDirs, bin_dir: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{s}/../share/worldsynth/presets/factory", .{bin_dir})) |d| _ = self.add(d) else |_| {}
    }

    pub fn path(self: *const FactoryDirs, i: usize) []const u8 {
        return self.bufs[i][0..self.lens[i]];
    }
};

/// Whoever holds the folder's lock does so for a rename and the sync of the
/// folder: milliseconds, on a busy disk some hundred. One that holds it for
/// a second stands still.
pub const FOLDER_WAIT_MS: u32 = 1000;

/// The build a preset silent in it is marked with: the commit, and whether
/// the neural oscillator sounds in it. Empty, and then nothing is marked,
/// when another build may have the same name: one of changes not committed,
/// or of a commit not known.
const THIS_BUILD: []const u8 = if (std.mem.endsWith(u8, build_options.commit, "-dirty") or std.mem.eql(u8, build_options.commit, "unknown"))
    ""
else
    build_options.commit ++ (if (build_options.enable_neural) "+neural" else "");

pub const PresetLibrary = struct {
    host: Host,
    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    factory: FactoryDirs = .{},
    /// States a preset is read into before the layers take them whole;
    /// nothing renders from them.
    scratch: *[param.LAYER_COUNT]param.ParamState,
    /// The layers as they are saved.
    snaps: *[param.LAYER_COUNT]param.ParamSnapshot,
    tail_buf: *[convert.TAIL_MAX]u8,
    /// What the last preset loaded did not hold as it stands.
    last_report: format.Report = .{},
    /// How a preset's character is measured on save and import (tests
    /// replace it): one held note on an engine of its own, off the audio
    /// thread.
    measure: sound_meta.Measure = sound_meta.measureText,
    build: []const u8 = THIS_BUILD,
    /// Measures beside the saving: a save does not wait for it.
    measurer: preset_measure.Worker = .{},
    /// How long another engine or plugin may keep the folder (FolderLock).
    folder_wait_ms: u32 = FOLDER_WAIT_MS,
    /// Someone else still held the folder when it was last asked for.
    folder_stands: bool = false,
    /// How often the folder was asked for with a wait (read by the tests).
    folder_waits: u32 = 0,
    before_exchange: StepHook = no_steps,
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator, host: Host, dir: []const u8) !*PresetLibrary {
        if (dir.len == 0 or dir.len >= std.fs.max_path_bytes) return error.InvalidName;
        const self = try allocator.create(PresetLibrary);
        errdefer allocator.destroy(self);
        const scratch = try allocator.create([param.LAYER_COUNT]param.ParamState);
        errdefer allocator.destroy(scratch);
        const snaps = try allocator.create([param.LAYER_COUNT]param.ParamSnapshot);
        errdefer allocator.destroy(snaps);
        const tail_buf = try allocator.create([convert.TAIL_MAX]u8);
        self.* = .{ .host = host, .scratch = scratch, .snaps = snaps, .tail_buf = tail_buf, .allocator = allocator };
        @memcpy(self.dir_buf[0..dir.len], dir);
        self.dir_len = dir.len;
        return self;
    }

    pub fn deinit(self: *PresetLibrary) void {
        // Does not wait for a measurement: the next start makes up for it.
        self.measurer.stop();
        const allocator = self.allocator;
        allocator.destroy(self.tail_buf);
        allocator.destroy(self.snaps);
        allocator.destroy(self.scratch);
        allocator.destroy(self);
    }

    pub fn dirPath(self: *const PresetLibrary) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }

    /// A folder of factory presets, read only; one that does not exist is
    /// left out. Returns whether it was taken.
    pub fn addFactoryDir(self: *PresetLibrary, dir: []const u8) bool {
        return self.factory.add(dir);
    }

    /// The factory folders this build looks for (FactoryDirs.findDefaults).
    pub fn addDefaultFactoryDirs(self: *PresetLibrary) usize {
        return self.factory.findDefaults();
    }

    pub fn factoryPath(self: *const PresetLibrary, i: usize) []const u8 {
        return self.factory.path(i);
    }

    /// The folders a preset of `bank` has its sound files in, the first
    /// that has one counts: the factory its own; the user the user's own and
    /// then the factory's (a factory sound changed and saved).
    fn banksOf(self: *const PresetLibrary, bank: Bank, buf: *[1 + FACTORY_DIRS_MAX][]const u8) []const []const u8 {
        var n: usize = 0;
        if (bank == .user) {
            buf[0] = self.dirPath();
            n = 1;
        }
        for (0..self.factory.count) |i| {
            buf[n] = self.factoryPath(i);
            n += 1;
        }
        return buf[0..n];
    }

    fn openDir(self: *PresetLibrary) Error!std.fs.Dir {
        std.fs.cwd().makePath(self.dirPath()) catch return error.Io;
        return std.fs.cwd().openDir(self.dirPath(), .{ .iterate = true }) catch error.Io;
    }

    fn fileName(name: []const u8, buf: *[NAME_MAX + EXTENSION.len + 8]u8) Error![]const u8 {
        if (!validName(name)) return error.InvalidName;
        return std.fmt.bufPrint(buf, "{s}" ++ EXTENSION, .{name}) catch error.InvalidName;
    }

    /// The whole of a file, in memory of the library (the caller frees it).
    fn readFile(self: *PresetLibrary, dir: std.fs.Dir, path: []const u8) Error![]u8 {
        const file = dir.openFile(path, .{}) catch |err| return switch (err) {
            error.FileNotFound => error.NotFound,
            else => error.Io,
        };
        defer file.close();
        const stat = file.stat() catch return error.Io;
        if (stat.size > FILE_MAX) return error.TooLarge;
        const bytes = self.allocator.alloc(u8, @intCast(stat.size)) catch return error.Io;
        errdefer self.allocator.free(bytes);
        const n = file.readAll(bytes) catch return error.Io;
        if (n != bytes.len) return error.Io;
        return bytes;
    }

    /// Text into `name` of `dir`, through a file beside it and a rename:
    /// a preset is never half written.
    fn writeFileAtomic(dir: std.fs.Dir, name: []const u8, text: []const u8) Error!void {
        var beside: Beside = undefined;
        try beside.write(dir, name, text, null);
        try beside.put(dir, name);
    }

    /// What a test does right before the files change places; nothing and
    /// no room in the program.
    const StepHook = if (@import("builtin").is_test) ?*const fn () void else void;
    const no_steps: StepHook = if (StepHook == void) {} else null;

    fn step(hook: StepHook) void {
        if (StepHook != void) if (hook) |h| h();
    }

    /// The files `a` and `b` of `dir` change places, at once for whoever
    /// opens them. False when one of them is not there.
    fn exchange(dir: std.fs.Dir, a: []const u8, b: []const u8) Error!bool {
        const a_z = std.posix.toPosixPath(a) catch return error.InvalidName;
        const b_z = std.posix.toPosixPath(b) catch return error.InvalidName;
        const RENAME_EXCHANGE = 2;
        while (true) switch (std.os.linux.E.init(std.os.linux.renameat2(dir.fd, &a_z, dir.fd, &b_z, RENAME_EXCHANGE))) {
            .SUCCESS => return true,
            .INTR => continue,
            .NOENT => return false,
            // A file system that cannot (NFS): better without the character
            // than a save lost.
            .INVAL, .NOSYS, .OPNOTSUPP => {
                log.warn("this file system cannot exchange two files: the preset stays as it is", .{});
                return error.Io;
            },
            else => return error.Io,
        };
    }

    fn textHasDigest(allocator: std.mem.Allocator, dir: std.fs.Dir, name: []const u8, digest: preset_measure.Digest) bool {
        const bytes = dir.readFileAlloc(allocator, name, FILE_MAX) catch return false;
        defer allocator.free(bytes);
        return std.mem.eql(u8, &preset_measure.digestOf(bytes), &digest);
    }

    /// The file beside a preset that takes its place. Written and on the
    /// disk before any lock is taken (a sync takes as long as the disk
    /// does), so that the locks are held for the rename alone.
    const Beside = struct {
        buf: [NAME_MAX + EXTENSION.len + 48]u8,
        len: usize,

        fn path(self: *const Beside) []const u8 {
            return self.buf[0..self.len];
        }

        /// `times`: the file it replaces, whose times it keeps.
        fn write(self: *Beside, dir: std.fs.Dir, name: []const u8, text: []const u8, times: ?std.fs.File.Stat) Error!void {
            // A name of this process and call: the standalone and a plugin
            // may save the same preset at once.
            self.len = (std.fmt.bufPrint(&self.buf, ".{s}.{d}-{x}.tmp", .{ name, std.os.linux.getpid(), std.crypto.random.int(u32) }) catch return error.InvalidName).len;
            const file = dir.createFile(self.path(), .{ .exclusive = true }) catch return error.Io;
            defer file.close();
            errdefer self.drop(dir);
            file.writeAll(text) catch return error.Io;
            if (times) |t| file.updateTimes(t.atime, t.mtime) catch {};
            file.sync() catch return error.Io;
        }

        fn put(self: *const Beside, dir: std.fs.Dir, name: []const u8) Error!void {
            dir.rename(self.path(), name) catch {
                self.drop(dir);
                return error.Io;
            };
            // The rename itself on the disk.
            syncDir(dir);
        }

        /// Takes the place of the file `name` whose text has the digest
        /// `old`, and of no other: whether it did. The lock of the folder is
        /// not enough for that. One that stood still between its look at the
        /// file and the rename (a stopped process, a disk that hangs) was
        /// passed by a save after `folder_wait_ms`, and its rename would put
        /// the old sound over the saved one. So the two files change places,
        /// and what came out is looked at: is it not the one this was made
        /// from, it goes back. A save that came in between comes out then
        /// instead of the one put in before, and goes back in its turn: the
        /// one saved last is what stays.
        fn replace(self: *const Beside, allocator: std.mem.Allocator, dir: std.fs.Dir, name: []const u8, old: preset_measure.Digest, steps: StepHook) Error!bool {
            // What is beside goes at the end, but never a save that could not
            // be put back: that one stays there.
            var keep = false;
            defer if (keep) log.err("a preset saved meanwhile could not be put back, it is in {s}", .{self.path()}) else self.drop(dir);
            // Held open, the number of a file is given to no other one.
            var placed = dir.openFile(self.path(), .{}) catch return error.Io;
            defer placed.close();
            step(steps);
            // Deleted meanwhile: it stays deleted.
            if (!try exchange(dir, self.path(), name)) return false;
            if (textHasDigest(allocator, dir, self.path(), old)) {
                syncDir(dir);
                return true;
            }
            while (true) {
                keep = true;
                const out = dir.openFile(self.path(), .{}) catch return error.Io;
                const before = placed;
                placed = out;
                defer before.close();
                step(steps);
                if (!try exchange(dir, self.path(), name)) {
                    keep = false;
                    return false;
                }
                const came = dir.statFile(self.path()) catch return error.Io;
                const was = before.stat() catch return error.Io;
                if (came.inode == was.inode) {
                    keep = false;
                    syncDir(dir);
                    return false;
                }
            }
        }

        fn drop(self: *const Beside, dir: std.fs.Dir) void {
            dir.deleteFile(self.path()) catch {};
        }
    };

    /// The folder against another engine or plugin that writes into it: a
    /// character goes into a file only while no one else replaces it
    /// (measureJob). Where the file system has no locks, or the folder
    /// cannot be opened, without one. Not waited for without end: whoever
    /// holds it does so for a rename, so one that still has it after
    /// `folder_wait_ms` stands still (a stopped process), and neither a
    /// save nor the end of this engine stands still with it.
    const FolderLock = struct {
        fd: ?std.posix.fd_t,
        /// Someone else still holds it.
        busy: bool = false,

        /// `given_up`: set by another thread, it ends the wait.
        fn take(dir: std.fs.Dir, wait_ms: u32, given_up: ?*const Cancel) FolderLock {
            const fd = std.posix.openat(dir.fd, ".", .{ .DIRECTORY = true, .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return .{ .fd = null };
            var waited: u32 = 0;
            while (true) : (waited += 1) {
                if (std.posix.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)) |_| return .{ .fd = fd } else |err| {
                    if (err == error.WouldBlock and waited < wait_ms and !(given_up != null and given_up.?.load(.acquire))) {
                        std.Thread.sleep(std.time.ns_per_ms);
                        continue;
                    }
                    std.posix.close(fd);
                    return .{ .fd = null, .busy = err == error.WouldBlock };
                }
            }
        }

        fn release(self: FolderLock) void {
            if (self.fd) |fd| std.posix.close(fd);
        }
    };

    /// The folder's lock, waited for once: where someone stood still on it
    /// the last time, the next is a try without a wait until it is free
    /// again. An upgrade of a hundred files would else keep the library for
    /// a hundred waits. With the library's lock held.
    fn takeFolder(self: *PresetLibrary, dir: std.fs.Dir, given_up: ?*const Cancel) FolderLock {
        if (!self.folder_stands) self.folder_waits += 1;
        const folder = FolderLock.take(dir, if (self.folder_stands) 0 else self.folder_wait_ms, given_up);
        self.folder_stands = folder.busy;
        return folder;
    }

    /// The folder's entries on the disk. A folder opened without `iterate`
    /// is an O_PATH handle, which fsync refuses (std.posix.fsync takes that
    /// for unreachable): the folder is opened for reading here, and the
    /// system call's answer is not a reason to fail a save.
    fn syncDir(dir: std.fs.Dir) void {
        const fd = std.posix.openat(dir.fd, ".", .{ .DIRECTORY = true, .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return;
        defer std.posix.close(fd);
        _ = std.os.linux.fsync(fd);
    }

    /// The engine's state as the user's preset `name`; one of that name is
    /// replaced and keeps what it said about itself (its category, tags,
    /// author, description and when it was made).
    pub fn save(self: *PresetLibrary, name: []const u8) Error!void {
        return self.saveWith(name, .{});
    }

    /// `save`, saying what the sound is (null fields as in `save`).
    pub fn saveWith(self: *PresetLibrary, name: []const u8, input: MetaInput) Error!void {
        _ = try self.saveFound(name, input);
    }

    pub const Saved = struct {
        character: sound_meta.Decision,
        /// Sound files of the preset that lie in no bank: it has their
        /// paths and plays them on this machine alone.
        outside: usize,
        /// Sound files it names that no bank has: what loading it says.
        lacks: format.Report = .{},
    };

    /// `saveWith`, returning what there is to say about it:
    /// returned rather than kept, so that a save from another thread (the
    /// plugin's) cannot change what this caller reports.
    pub fn saveFound(self: *PresetLibrary, name: []const u8, input: MetaInput) Error!Saved {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!validMeta(input)) return error.InvalidMeta;
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = try fileName(name, &file_buf);
        var dir = try self.openDir();
        defer dir.close();

        // What the preset of that name said before, and how it sounded.
        var before: ?format.MetaOnly = null;
        defer if (before) |*b| b.deinit();
        const old_bytes: ?[]u8 = self.readFile(dir, file_name) catch null;
        defer if (old_bytes) |b| self.allocator.free(b);
        if (old_bytes) |bytes| before = format.readMeta(self.allocator, bytes) catch null;
        const old: format.Meta = if (before) |b| b.meta else .{};

        const now = std.time.timestamp();
        const host = if (self.host.resolve) |where| where(self.host.ctx) else self.host;
        for (host.states, self.snaps) |state, *snap| state.copy_latest(snap);
        var layers: [param.LAYER_COUNT]*const [param.PARAM_COUNT]f64 = undefined;
        for (&layers, self.snaps) |*l, *s| l.* = &s.values;
        var engines_buf: [taxonomy.FAMILIES.len][]const u8 = undefined;
        const meta = format.Meta{
            .name = name,
            .category = input.category orelse old.category,
            .tags = input.tags orelse old.tags,
            .author = input.author orelse old.author,
            .description = input.description orelse old.description,
            .created = if (old.created != 0) old.created else now,
            .modified = now,
            .engines = format.enginesOf(layers, &engines_buf),
        };
        const tail_len = if (host.tail) |t| t.write(t.ctx, self.tail_buf) else 0;
        var managers: [param.LAYER_COUNT]*const scenes_mod.SceneManager = undefined;
        for (&managers, host.managers) |*to, m| to.* = m;
        // Its sound files by their names where a bank has them.
        var bank_buf: [1 + FACTORY_DIRS_MAX][]const u8 = undefined;
        const banks = self.banksOf(.user, &bank_buf);
        var paths: sample_names.Paths = undefined;
        var samples: sample_names.Names = undefined;
        const tail = sample_names.outOfTail(self.allocator, self.tail_buf[0..tail_len], banks, &paths, &samples) catch return error.Io;
        defer self.allocator.free(tail);
        var lacks = format.Report{};
        for (samples, 0..) |row, layer| for (row, 0..) |maybe, osc| {
            var at: [sample_paths.PATH_MAX]u8 = undefined;
            const file = maybe orelse continue;
            if (sample_names.firstPath(banks, file, &at) == null) lacks.add(.missing_sample, layer, file, @floatFromInt(osc));
        };
        var plain_src = convert.sourceOf(self.snaps, managers, tail, meta);
        plain_src.samples = samples;
        const plain = format.writeAlloc(self.allocator, &plain_src) catch return error.Io;
        defer self.allocator.free(plain);
        // What it sounds like: kept when the sound is the same,
        // otherwise measured beside the save and written into the file
        // after it (preset_measure.zig). Without a thread for it, here.
        const old_text: ?[]const u8 = if (old_bytes) |b| (if (format.looksLikeJson(b)) b else null) else null;
        // One from before the width and the rate were measured is not whole,
        // and one beside a mark of silence is that of an earlier sound.
        const same = if (old.silent_in.len > 0) null else if (sound_meta.unchanged(self.allocator, plain, old_text, old.analysis())) |c| (if (c.isComplete()) c else null) else null;
        const beside = same == null and self.measurer.start(self);
        const found: sound_meta.Decision = if (same) |c|
            .{ .character = c, .outcome = .kept }
        else if (beside)
            .{ .outcome = .measuring }
        else
            sound_meta.measured(self.measure(self.allocator, plain, banks, &self.measurer.stopping), old.analysis());
        var with_character = meta;
        with_character.setAnalysis(found.character);
        with_character.silent_in = self.markOf(&found);
        var src = convert.sourceOf(self.snaps, managers, tail, with_character);
        src.samples = samples;
        const text = format.writeAlloc(self.allocator, &src) catch return error.Io;
        defer self.allocator.free(text);
        {
            var new: Beside = undefined;
            try new.write(dir, file_name, text, null);
            const folder = self.takeFolder(dir, null);
            defer folder.release();
            try new.put(dir, file_name);
        }
        // Under the library's lock: a later save of the name comes later.
        if (beside) self.measurer.add(.of(name, preset_measure.digestOf(text), old.analysis()));
        return .{ .character = found, .outside = sample_names.pathCount(tail), .lacks = lacks };
    }

    /// What a file says of a measurement that found it silent: in this
    /// build there is nothing to measure.
    fn markOf(self: *const PresetLibrary, found: *const sound_meta.Decision) []const u8 {
        return if (found.err) |err| (if (err == error.Silent) self.build else "") else "";
    }

    /// The file of `job` while it is still the one its save wrote, else null.
    fn readUnchanged(self: *PresetLibrary, dir: std.fs.Dir, job: *const preset_measure.Job) ?[]u8 {
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = fileName(job.name(), &file_buf) catch return null;
        const bytes = self.readFile(dir, file_name) catch return null;
        if (std.mem.eql(u8, &preset_measure.digestOf(bytes), &job.digest)) return bytes;
        self.allocator.free(bytes);
        return null;
    }

    /// Measures the preset of `job` and writes its character into the file.
    /// Null, and nothing written, when the file is no more the one the job
    /// is for and has no character of another engine's. On the thread of
    /// `measurer`; the library and the folder are locked only while the
    /// finished file takes the old one's place.
    pub fn measureJob(self: *PresetLibrary, job: *const preset_measure.Job) ?sound_meta.Decision {
        var dir = self.openDir() catch return .{ .outcome = .none_after_error, .err = error.Io };
        defer dir.close();
        const text = self.readUnchanged(dir, job) orelse return self.measuredElsewhere(dir, job);
        defer self.allocator.free(text);
        var bank_buf: [1 + FACTORY_DIRS_MAX][]const u8 = undefined;
        const result = self.measure(self.allocator, text, self.banksOf(.user, &bank_buf), &self.measurer.stopping);
        // Given up at the end: without a character the next start finds it.
        if (result) |_| {} else |err| if (err == error.Cancelled) return null;
        const found = sound_meta.measured(result, job.old);
        // Nothing new for the file: it keeps the character it has, or none.
        const silent_in = self.markOf(&found);
        const writes = silent_in.len > 0 or (found.character != null and !(found.outcome == .kept_after_error and job.in_file));

        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = fileName(job.name(), &file_buf) catch return null;
        var new: Beside = undefined;
        if (writes) self.writeBeside(dir, file_name, text, found.character, silent_in, &new) catch |err| return .{ .outcome = .none_after_error, .err = err };

        self.mutex.lock();
        defer self.mutex.unlock();
        const folder = self.takeFolder(dir, &self.measurer.stopping);
        defer folder.release();
        if (folder.busy) {
            if (writes) new.drop(dir);
            if (self.measurer.stopping.load(.acquire)) return null;
            log.warn("the preset folder is held by another program: \"{s}\" is measured again at the next start", .{job.name()});
            // Not null: the windows were told that it is being measured.
            return sound_meta.measured(error.Io, if (job.in_file) job.old else null);
        }
        const now = self.readUnchanged(dir, job) orelse {
            if (writes) new.drop(dir);
            return self.measuredElsewhere(dir, job);
        };
        self.allocator.free(now);
        if (writes) {
            const placed = new.replace(self.allocator, dir, file_name, job.digest, self.before_exchange) catch return .{ .outcome = .none_after_error, .err = error.Io };
            if (!placed) return self.measuredElsewhere(dir, job);
        }
        return found;
    }

    /// `text` with its character beside the preset, dated as it is: what it
    /// sounds like was found, the preset was not changed.
    fn writeBeside(self: *PresetLibrary, dir: std.fs.Dir, file_name: []const u8, text: []const u8, character: ?sound_meta.Analysis, silent_in: []const u8, new: *Beside) sound_meta.Error!void {
        const with = format.withCharacter(self.allocator, text, character, silent_in) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotAPreset,
        };
        defer self.allocator.free(with);
        new.write(dir, file_name, with, dir.statFile(file_name) catch null) catch return error.Io;
    }

    /// The file of `job` is another one now. One with a whole character, or
    /// found silent, was measured by another engine on the same folder: its
    /// windows were told, this one's wait for it. Else null: changed by hand or deleted, or
    /// saved again, and then that save's job reports.
    fn measuredElsewhere(self: *PresetLibrary, dir: std.fs.Dir, job: *const preset_measure.Job) ?sound_meta.Decision {
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = fileName(job.name(), &file_buf) catch return null;
        const bytes = self.readFile(dir, file_name) catch return null;
        defer self.allocator.free(bytes);
        if (!format.looksLikeJson(bytes)) return null;
        var meta = format.readMeta(self.allocator, bytes) catch return null;
        defer meta.deinit();
        if (meta.meta.silent_in.len > 0) return sound_meta.measured(error.Silent, meta.meta.analysis());
        const character = meta.meta.analysis() orelse return null;
        return if (character.isComplete()) .{ .character = character, .outcome = .measured } else null;
    }

    /// Measures the presets that have no character, beside everything else:
    /// one the last end of the engine left unmeasured, or one another
    /// program put into the folder. Called once the library is open.
    pub fn catchUp(self: *PresetLibrary) void {
        if (self.measurer.start(self)) self.measurer.addFolder(false);
    }

    /// A job for each preset of the user's folder that has no character,
    /// or one from before all of it was measured, or that was
    /// silent in another build than this
    /// (older ones stay until they are upgraded). Without the library's
    /// lock: a file is replaced whole, and each job checks its own again.
    pub fn unmeasuredJobs(self: *PresetLibrary, arena: std.mem.Allocator) ![]preset_measure.Job {
        var jobs: std.ArrayList(preset_measure.Job) = .empty;
        // Not made where there is none yet: a start writes nothing.
        var dir = std.fs.cwd().openDir(self.dirPath(), .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound => jobs.items,
            else => err,
        };
        defer dir.close();
        var it = dir.iterate();
        while (try it.next()) |entry| {
            if (self.measurer.stopping.load(.acquire)) break;
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, EXTENSION)) continue;
            const name = entry.name[0 .. entry.name.len - EXTENSION.len];
            if (!validName(name)) continue;
            const bytes = self.readFile(dir, entry.name) catch continue;
            defer self.allocator.free(bytes);
            if (!format.looksLikeJson(bytes)) continue;
            var meta = format.readMeta(self.allocator, bytes) catch continue;
            defer meta.deinit();
            // One of a later build may sound otherwise there than here.
            if (meta.version > format.VERSION) continue;
            const had = meta.meta.analysis();
            if (meta.meta.silent_in.len > 0) {
                if (std.mem.eql(u8, meta.meta.silent_in, self.build)) continue;
            } else if (had) |a| if (a.isComplete()) continue;
            var job = preset_measure.Job.of(name, preset_measure.digestOf(bytes), had);
            job.in_file = had != null;
            try jobs.append(arena, job);
        }
        return jobs.items;
    }

    /// The user's preset `name` into the engine: each layer takes its new
    /// state whole, the scenes are rewritten while their workers stand still.
    pub fn load(self: *PresetLibrary, name: []const u8) Error!void {
        return self.loadFrom(.user, name);
    }

    /// A preset of a bank into the engine: of the user's by name, of the
    /// factory by its path below a factory folder (the first that has it).
    pub fn loadFrom(self: *PresetLibrary, bank: Bank, ref: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const bytes = switch (bank) {
            .user => blk: {
                var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
                const file_name = try fileName(ref, &file_buf);
                var dir = try self.openDir();
                defer dir.close();
                break :blk try self.readFile(dir, file_name);
            },
            .factory => try self.readFactory(ref),
        };
        defer self.allocator.free(bytes);
        try self.applyLocked(bytes, bank);
    }

    fn readFactory(self: *PresetLibrary, ref: []const u8) Error![]u8 {
        if (!validRef(ref)) return error.InvalidName;
        for (0..self.factory.count) |i| {
            var dir = std.fs.cwd().openDir(self.factoryPath(i), .{}) catch continue;
            defer dir.close();
            return self.readFile(dir, ref) catch |err| switch (err) {
                error.NotFound => continue,
                else => return err,
            };
        }
        return error.NotFound;
    }

    /// A whole preset into the engine: the text of a version-2 file or the
    /// bytes of an older one.
    pub fn apply(self: *PresetLibrary, bytes: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.applyLocked(bytes, .user);
    }

    fn applyLocked(self: *PresetLibrary, bytes: []const u8, bank: Bank) Error!void {
        self.last_report = .{};
        var bank_buf: [1 + FACTORY_DIRS_MAX][]const u8 = undefined;
        const banks = self.banksOf(bank, &bank_buf);
        if (self.host.load_bytes) |load_into| {
            if (!load_into(self.host.ctx, bytes, banks, &self.last_report)) return error.NotAState;
            return;
        }
        var targets: [param.LAYER_COUNT]*param.ParamState = undefined;
        for (&targets, self.scratch, 0..) |*target, *state, layer| {
            state.init_of(layer);
            target.* = state;
        }
        const json = format.looksLikeJson(bytes);
        const doc: ?*format.Document = if (json) format.parse(self.allocator, bytes, &self.last_report) catch return error.NotAState else null;
        defer if (doc) |d| d.deinit();
        if (doc) |d| d.placeSamples(banks, &self.last_report) catch return error.Io;
        // The scene workers stand still until every layer has its new state:
        // started before, a tick would morph the new scenes into the old
        // values (and keep that it wrote them).
        const ran = if (self.host.pause_scenes) |pause| pause(self.host.ctx) else false;
        defer if (self.host.resume_scenes) |start| start(self.host.ctx, ran);
        if (doc) |d| {
            format.apply(d, targets, self.host.managers);
            if (self.host.tail) |t| t.read(t.ctx, d.engine_tail);
        } else if (!clap_state.decode_state(targets, self.host.managers, self.host.tail, bytes)) return error.NotAState;
        for (targets, self.host.states) |from, to| to.replace_sound(from);
    }

    pub fn delete(self: *PresetLibrary, name: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = try fileName(name, &file_buf);
        var dir = try self.openDir();
        defer dir.close();
        const folder = self.takeFolder(dir, null);
        defer folder.release();
        dir.deleteFile(file_name) catch |err| return switch (err) {
            error.FileNotFound => error.NotFound,
            else => error.Io,
        };
        self.measurer.forget(name);
    }

    /// `bytes` into the folder of the originals under the file's name. An
    /// original there already stays: another one goes beside it as
    /// `NAME.wsp.2` and so on, the same bytes are kept once.
    fn keepOriginal(self: *PresetLibrary, dir: std.fs.Dir, file_name: []const u8, bytes: []const u8) Error!void {
        dir.makePath(BACKUP_DIR) catch return error.Io;
        var backup = dir.openDir(BACKUP_DIR, .{}) catch return error.Io;
        defer backup.close();
        var buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        var name = file_name;
        for (2..1000) |n| {
            const there = backup.readFileAlloc(self.allocator, name, FILE_MAX) catch |err| switch (err) {
                error.FileNotFound => return writeFileAtomic(backup, name, bytes),
                else => return error.Io,
            };
            defer self.allocator.free(there);
            if (std.mem.eql(u8, there, bytes)) return;
            name = std.fmt.bufPrint(&buf, "{s}.{d}", .{ file_name, n }) catch return error.Io;
        }
        return error.Io;
    }

    /// `text` in the place of the older file `bytes`, which is kept. Saved by
    /// another program since it was read: that one is new and stays.
    fn replaceOlder(self: *PresetLibrary, dir: std.fs.Dir, file_name: []const u8, bytes: []const u8, text: []const u8, result: *UpgradeResult) Error!void {
        try self.keepOriginal(dir, file_name, bytes);
        var new: Beside = undefined;
        try new.write(dir, file_name, text, null);
        if (try new.replace(self.allocator, dir, file_name, preset_measure.digestOf(bytes), self.before_exchange))
            result.converted += 1
        else
            result.current += 1;
    }

    /// Every older preset of the user's folder rewritten as the current
    /// version, a state named and dated as its file; the original goes into
    /// `.v1-backup/`. A file that holds no state stays, and so does one
    /// with something this build does not know.
    pub fn upgrade(self: *PresetLibrary) Error!UpgradeResult {
        self.mutex.lock();
        defer self.mutex.unlock();
        var result = UpgradeResult{};
        var dir = try self.openDir();
        defer dir.close();
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        var it = dir.iterate();
        while (it.next() catch return error.Io) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, EXTENSION)) continue;
            if (!validName(entry.name[0 .. entry.name.len - EXTENSION.len])) continue;
            names.append(self.allocator, self.allocator.dupe(u8, entry.name) catch return error.Io) catch return error.Io;
        }
        for (names.items) |file_name| {
            const folder = self.takeFolder(dir, null);
            defer folder.release();
            // One file that cannot be read (gone, too large) does not stop the others.
            const bytes = self.readFile(dir, file_name) catch {
                result.unreadable += 1;
                continue;
            };
            defer self.allocator.free(bytes);
            if (format.looksLikeJson(bytes)) {
                var report = format.Report{};
                const older = convert.upgradeText(self.allocator, bytes, &report) catch {
                    result.unreadable += 1;
                    continue;
                } orelse {
                    result.current += 1;
                    continue;
                };
                defer self.allocator.free(older.text);
                if (report.count > 0) {
                    result.kept += 1;
                    continue;
                }
                try self.replaceOlder(dir, file_name, bytes, older.text, &result);
                continue;
            }
            const stat = dir.statFile(file_name) catch {
                result.unreadable += 1;
                continue;
            };
            const seconds: i64 = @intCast(@divFloor(stat.mtime, std.time.ns_per_s));
            const name = file_name[0 .. file_name.len - EXTENSION.len];
            const text = (convert.upgradeBytes(self.allocator, bytes, .{ .name = name, .created = seconds, .modified = seconds }) catch return error.Io) orelse {
                result.unreadable += 1;
                continue;
            };
            defer self.allocator.free(text);
            try self.replaceOlder(dir, file_name, bytes, text, &result);
        }
        // The imported presets are measured as saved ones are.
        if (result.converted > 0 and self.measurer.start(self)) {
            self.measurer.addFolder(true);
            result.measuring = true;
        }
        return result;
    }

    const Entry = struct {
        bank: Bank,
        /// The user's: the name; the factory's: the path below its folder.
        ref: [REF_MAX]u8 = undefined,
        ref_len: usize = 0,
        sort_key: []const u8 = "",
        modified_s: i64 = 0,
        version: u32 = 1,
        meta: format.Meta = .{},

        fn refText(self: *const Entry) []const u8 {
            return self.ref[0..self.ref_len];
        }

        fn shownName(self: *const Entry) []const u8 {
            if (self.meta.name.len > 0) return self.meta.name;
            // An older file is named by its file; a factory one by its file name.
            const ref = self.refText();
            const base = if (std.mem.lastIndexOfScalar(u8, ref, '/')) |at| ref[at + 1 ..] else ref;
            return if (self.bank == .factory and std.mem.endsWith(u8, base, EXTENSION)) base[0 .. base.len - EXTENSION.len] else base;
        }

        fn before(_: void, a: Entry, b: Entry) bool {
            if (a.bank != b.bank) return @intFromEnum(a.bank) < @intFromEnum(b.bank);
            const order = std.ascii.orderIgnoreCase(a.shownName(), b.shownName());
            if (order != .eq) return order == .lt;
            return std.mem.lessThan(u8, a.refText(), b.refText());
        }
    };

    /// Reads the meta of a preset file into `entry` (arena memory).
    fn readEntryMeta(self: *PresetLibrary, arena: std.mem.Allocator, dir: std.fs.Dir, path: []const u8, entry: *Entry) void {
        const bytes = self.readFile(dir, path) catch return;
        defer self.allocator.free(bytes);
        if (!format.looksLikeJson(bytes)) return;
        var meta = format.readMeta(self.allocator, bytes) catch return;
        defer meta.deinit();
        entry.version = meta.version;
        entry.meta = dupeMeta(arena, meta.meta) catch return;
    }

    fn collectUser(self: *PresetLibrary, arena: std.mem.Allocator, entries: *std.ArrayList(Entry)) bool {
        var dir = self.openDir() catch return false;
        defer dir.close();
        var count: usize = 0;
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, EXTENSION)) continue;
            const name = e.name[0 .. e.name.len - EXTENSION.len];
            if (!validName(name)) continue;
            if (count == LIST_MAX) return true;
            const stat = dir.statFile(e.name) catch continue;
            var entry = Entry{ .bank = .user, .ref_len = name.len, .modified_s = @intCast(@divFloor(stat.mtime, std.time.ns_per_s)) };
            @memcpy(entry.ref[0..name.len], name);
            self.readEntryMeta(arena, dir, e.name, &entry);
            // The list names a user's preset by its file, whatever its meta says.
            entry.meta.name = arena.dupe(u8, name) catch continue;
            entries.append(arena, entry) catch return true;
            count += 1;
        }
        return false;
    }

    fn collectFactory(self: *PresetLibrary, arena: std.mem.Allocator, entries: *std.ArrayList(Entry)) bool {
        var count: usize = 0;
        for (0..self.factory.count) |i| {
            var dir = std.fs.cwd().openDir(self.factoryPath(i), .{ .iterate = true }) catch continue;
            defer dir.close();
            var walker = dir.walk(self.allocator) catch continue;
            defer walker.deinit();
            while (walker.next() catch null) |e| {
                if (e.kind != .file or !validRef(e.path)) continue;
                // A path in an earlier folder hides the same in a later one.
                var seen = false;
                for (entries.items) |*known| {
                    if (known.bank == .factory and std.mem.eql(u8, known.refText(), e.path)) seen = true;
                }
                if (seen) continue;
                if (count == LIST_MAX) return true;
                var entry = Entry{ .bank = .factory, .ref_len = e.path.len };
                @memcpy(entry.ref[0..e.path.len], e.path);
                if (dir.statFile(e.path)) |stat| entry.modified_s = @intCast(@divFloor(stat.mtime, std.time.ns_per_s)) else |_| {}
                self.readEntryMeta(arena, dir, e.path, &entry);
                if (entry.meta.modified != 0) entry.modified_s = entry.meta.modified;
                entries.append(arena, entry) catch return true;
                count += 1;
            }
        }
        return false;
    }

    /// `{"type":"preset_list","format":…,"dir":…,"factory_dirs":[…],"taxonomy":{"categories":…,
    /// "facets":…,"families":…},"presets":[{"name":…,
    /// "bank":"user"|"factory","ref":…,"modified":…,"version":…,"category":…,
    /// "tags":[…],"author":…,"description":…,"engines":[…]},…],"more":…}`.
    /// `format` is the version a preset is written in today: one of a lower
    /// `version` is what `upgrade` rewrites.
    /// User presets first, each bank in alphabetical order; `modified` in
    /// seconds since 1970; `ref` names the preset for `loadFrom`; the
    /// description is cut to LIST_DESCRIPTION_MAX. `more` says that not
    /// every preset was named (more than `LIST_MAX` of a bank).
    pub fn writeList(self: *PresetLibrary, writer: anytype) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        var more = self.collectUser(arena, &entries);
        more = self.collectFactory(arena, &entries) or more;
        std.mem.sort(Entry, entries.items, {}, Entry.before);

        try writer.print("{{\"type\":\"preset_list\",\"format\":{d},\"dir\":{f},\"factory_dirs\":[", .{ format.VERSION, std.json.fmt(self.dirPath(), .{}) });
        for (0..self.factory.count) |i| {
            if (i > 0) try writer.writeByte(',');
            try writer.print("{f}", .{std.json.fmt(self.factoryPath(i), .{})});
        }
        try writer.writeAll("],\"taxonomy\":{");
        try taxonomy.writeJson(writer);
        try writer.writeAll("},\"presets\":[");
        for (entries.items, 0..) |*e, i| {
            if (i > 0) try writer.writeByte(',');
            const m = &e.meta;
            try writer.print("{{\"name\":{f},\"bank\":\"{s}\",\"ref\":{f},\"modified\":{d},\"version\":{d},\"category\":{f},\"tags\":[", .{
                std.json.fmt(e.shownName(), .{}), @tagName(e.bank), std.json.fmt(e.refText(), .{}), e.modified_s, e.version, std.json.fmt(m.category, .{}),
            });
            for (m.tags, 0..) |t, k| {
                if (k > 0) try writer.writeByte(',');
                try writer.print("{f}", .{std.json.fmt(t, .{})});
            }
            try writer.print("],\"author\":{f},\"description\":{f},\"engines\":[", .{ std.json.fmt(m.author, .{}), std.json.fmt(cutUtf8(m.description, LIST_DESCRIPTION_MAX), .{}) });
            for (m.engines, 0..) |t, k| {
                if (k > 0) try writer.writeByte(',');
                try writer.print("{f}", .{std.json.fmt(t, .{})});
            }
            // What it sounds like (#201), the axes of format.CHARACTER_AXES; null: not analysed.
            if (m.character) |c| {
                try writer.writeAll("],\"character\":[");
                for (c, 0..) |v, k| {
                    if (k > 0) try writer.writeByte(',');
                    try writer.print("{d:.4}", .{v});
                }
                try writer.writeByte(']');
            } else try writer.writeAll("],\"character\":null");
            // Width and modulation rate (Hz, 0: none) beside it; null: not analysed.
            try writeNumberOrNull(writer, "width", m.width);
            try writeNumberOrNull(writer, "mod_rate_hz", m.mod_rate_hz);
            try writer.writeByte('}');
        }
        try writer.print("],\"more\":{}}}", .{more});
    }
};

fn writeNumberOrNull(writer: anytype, key: []const u8, v: ?f64) !void {
    if (v) |x| try writer.print(",\"{s}\":{d:.4}", .{ key, x }) else try writer.print(",\"{s}\":null", .{key});
}

/// The start of a text, at most `max` bytes, not inside a UTF-8 character.
fn cutUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn dupeStrings(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (out, items) |*to, s| to.* = try a.dupe(u8, s);
    return out;
}

fn dupeMeta(a: std.mem.Allocator, m: format.Meta) !format.Meta {
    return .{
        .name = try a.dupe(u8, m.name),
        .category = try a.dupe(u8, m.category),
        .tags = try dupeStrings(a, m.tags),
        .author = try a.dupe(u8, m.author),
        .description = try a.dupe(u8, m.description),
        .created = m.created,
        .modified = m.modified,
        .engines = try dupeStrings(a, m.engines),
        .character = m.character,
        .width = m.width,
        .mod_rate_hz = m.mod_rate_hz,
        .centroid_hz = m.centroid_hz,
        .flatness = m.flatness,
        .rolloff_hz = m.rolloff_hz,
    };
}

// ── Tests ─────────────────────────────────────────────────────────

test {
    _ = format;
    _ = convert;
    _ = taxonomy;
    _ = @import("../presets/loudness.zig");
    _ = @import("../presets/check.zig");
    _ = @import("../presets/wav.zig");
    _ = @import("../presets/render.zig");
    _ = @import("../presets/character.zig");
    _ = @import("../presets/index.zig");
    _ = @import("../presets/sound_meta.zig");
    _ = @import("../presets/sample_names.zig");
    _ = preset_measure;
    _ = @import("../presets/tests.zig");
    _ = @import("../presets/genome_check.zig");
}

const testing = std.testing;

const TestEngine = struct {
    states: [param.LAYER_COUNT]param.ParamState = undefined,
    managers: [param.LAYER_COUNT]scenes_mod.SceneManager = [_]scenes_mod.SceneManager{.{}} ** param.LAYER_COUNT,
    paused: u32 = 0,
    resumed: u32 = 0,

    fn init(self: *TestEngine) void {
        for (&self.states, 0..) |*state, layer| state.init_of(layer);
    }

    fn host(self: *TestEngine) Host {
        var h = Host{ .states = undefined, .managers = undefined, .ctx = self, .pause_scenes = pause, .resume_scenes = start };
        for (&h.states, &self.states) |*to, *state| to.* = state;
        for (&h.managers, &self.managers) |*to, *manager| to.* = manager;
        return h;
    }

    fn pause(ctx: ?*anyopaque) bool {
        const self: *TestEngine = @ptrCast(@alignCast(ctx.?));
        self.paused += 1;
        return true;
    }

    fn start(ctx: ?*anyopaque, ran: bool) void {
        const self: *TestEngine = @ptrCast(@alignCast(ctx.?));
        if (ran) self.resumed += 1;
    }

    fn value(self: *TestEngine, layer: usize, id: param.ParamID) f64 {
        var snap: param.ParamSnapshot = undefined;
        self.states[layer].copy_latest(&snap);
        return snap.values[@intFromEnum(id)];
    }

    fn set(self: *TestEngine, layer: usize, id: param.ParamID, v: f64) void {
        self.states[layer].set_param_batch(&.{id}, &.{v});
    }
};

fn tmpPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return tmp.dir.realpath(".", buf);
}

fn testLibrary(tmp: *testing.TmpDir, engine: *TestEngine) !*PresetLibrary {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(tmp, &path_buf);
    engine.* = .{};
    engine.init();
    return PresetLibrary.init(testing.allocator, engine.host(), dir);
}

test "presets: the factory bank beside the program (an unpacked release) and under its prefix is found, once each" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("pkg/factory/init");
    try tmp.dir.makePath("prefix/bin");
    try tmp.dir.makePath("prefix/share/worldsynth/presets/factory");
    try tmp.dir.makePath("other/factory/presets");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &root_buf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var dirs = FactoryDirs{};
    dirs.addBeside(try std.fmt.bufPrint(&buf, "{s}/pkg", .{root}));
    try testing.expectEqual(@as(usize, 1), dirs.count);
    try testing.expect(std.mem.endsWith(u8, dirs.path(0), "/pkg/factory"));
    dirs.addBeside(try std.fmt.bufPrint(&buf, "{s}/prefix/bin", .{root}));
    try testing.expectEqual(@as(usize, 2), dirs.count);
    try testing.expect(std.mem.endsWith(u8, dirs.path(1), "/prefix/share/worldsynth/presets/factory"));
    // Named twice, taken once; a folder without a bank adds nothing.
    dirs.addBeside(try std.fmt.bufPrint(&buf, "{s}/pkg", .{root}));
    dirs.addBeside(root);
    // A folder of that name that is not ours, and ours seen from the folder
    // above the plugin's, where only a prefix is looked for.
    dirs.addBeside(try std.fmt.bufPrint(&buf, "{s}/other", .{root}));
    dirs.addPrefix(try std.fmt.bufPrint(&buf, "{s}/pkg", .{root}));
    try testing.expectEqual(@as(usize, 2), dirs.count);
}

test "presets: a saved sound comes back whole on every layer, with its scenes (#540)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();

    engine.set(0, .filter_cutoff, 1234.5);
    engine.set(1, .filter_cutoff, 321.0);
    engine.set(3, .env_attack, 0.25);
    // A scene of layer C as the UI saves one: the layer's values then.
    engine.set(2, .filter_cutoff, 4321.0);
    engine.managers[2].save_scene(1, &engine.states[2]);
    const scene = engine.managers[2].scenes[1].values;
    try library.save("Dark Pad");

    // The file is a preset of today's version, readable as text.
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Dark Pad.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, std.fmt.comptimePrint("\"worldsynth_preset\": {d}", .{format.VERSION})) != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"filter_cutoff\": 1234.5") != null);

    // Everything else, then the preset again.
    engine.set(0, .filter_cutoff, 20000);
    engine.set(1, .filter_cutoff, 20000);
    engine.set(3, .env_attack, 0.01);
    engine.managers[2].saved[1] = false;
    engine.set(0, .output_stage, 1); // the player's, not the preset's, which says off
    try library.load("Dark Pad");

    try testing.expectEqual(@as(f64, 1), engine.value(0, .output_stage));
    try testing.expectEqual(@as(f64, 0), engine.value(1, .output_stage));
    try testing.expectEqual(@as(f64, 1234.5), engine.value(0, .filter_cutoff));
    try testing.expectEqual(@as(f64, 321.0), engine.value(1, .filter_cutoff));
    try testing.expectEqual(@as(f64, 0.25), engine.value(3, .env_attack));
    try testing.expect(engine.managers[2].saved[1]);
    try testing.expectEqualSlices(f64, &scene, &engine.managers[2].scenes[1].values);
    try testing.expect(!engine.managers[2].saved[0]);
    try testing.expectEqual(@as(usize, 0), library.last_report.count);
    // The scene workers stood still while the scenes were written.
    try testing.expectEqual(@as(u32, 1), engine.paused);
    try testing.expectEqual(@as(u32, 1), engine.resumed);
}

test "presets: a save says what the sound is; saving again keeps it and when it was made (#184)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();

    try library.saveWith("Glass", .{ .category = "pad", .tags = &.{ "airy", "evolving" }, .author = "Ada", .description = "Glas, das atmet" });
    const first = try tmp.dir.readFileAlloc(testing.allocator, "Glass.wsp", FILE_MAX);
    defer testing.allocator.free(first);
    var meta = try format.readMeta(testing.allocator, first);
    defer meta.deinit();
    try testing.expectEqualStrings("pad", meta.meta.category);
    try testing.expectEqualStrings("Glas, das atmet", meta.meta.description);
    try testing.expect(meta.meta.created > 0);
    // The engine plays the saw of the defaults: subtractive.
    try testing.expectEqualStrings("subtractive", meta.meta.engines[0]);

    // Saved again without meta: the meta stays.
    try library.save("Glass");
    const second = try tmp.dir.readFileAlloc(testing.allocator, "Glass.wsp", FILE_MAX);
    defer testing.allocator.free(second);
    var again = try format.readMeta(testing.allocator, second);
    defer again.deinit();
    try testing.expectEqualStrings("evolving", again.meta.tags[1]);
    try testing.expectEqualStrings("Ada", again.meta.author);
    try testing.expectEqual(meta.meta.created, again.meta.created);

    try testing.expectError(error.InvalidMeta, library.saveWith("x", .{ .category = "drone" }));
    try testing.expectError(error.InvalidMeta, library.saveWith("x", .{ .tags = &.{"Not Valid"} }));
    try testing.expectError(error.InvalidMeta, library.saveWith("x", .{ .tags = &.{ "warm", "warm" } }));
    try testing.expectError(error.InvalidMeta, library.saveWith("x", .{ .author = "a\x01b" }));
}

test "presets: a host that says where its layers are and loads presets itself (the plugin) is asked each time (#202)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engines = try testing.allocator.create([2]TestEngine);
    defer testing.allocator.destroy(engines);
    for (engines) |*e| {
        e.* = .{};
        e.init();
    }
    const Plugin = struct {
        engines: *[2]TestEngine,
        /// Which of the two holds the layers now (an engine that came and went).
        now: usize = 0,
        loaded: usize = 0,

        fn where(ctx: ?*anyopaque) Host {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.engines[self.now].host();
        }

        fn load(ctx: ?*anyopaque, bytes: []const u8, _: []const []const u8, report: *format.Report) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!format.looksLikeJson(bytes)) return false;
            self.loaded += 1;
            report.count = 7;
            return true;
        }
    };
    var plugin = Plugin{ .engines = engines };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpPath(&tmp, &path_buf);
    var host = engines[0].host();
    host.ctx = &plugin;
    host.pause_scenes = null;
    host.resume_scenes = null;
    host.resolve = Plugin.where;
    host.load_bytes = Plugin.load;
    const library = try PresetLibrary.init(testing.allocator, host, dir);
    defer library.deinit();

    engines[0].set(0, .filter_cutoff, 111);
    engines[1].set(0, .filter_cutoff, 222);
    plugin.now = 1;
    try library.save("Where");
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Where.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    // Saved from the layers that are there now.
    try testing.expect(std.mem.indexOf(u8, text, "\"filter_cutoff\": 222") != null);
    try library.load("Where");
    try testing.expectEqual(@as(usize, 1), plugin.loaded);
    try testing.expectEqual(@as(usize, 7), library.last_report.count);
}

test "presets: names that are no file name, or would break the list, are refused (#540)" {
    try testing.expect(validName("Bass 01"));
    try testing.expect(validName("Glöckchen (warm)"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("../etc/passwd"));
    try testing.expect(!validName("a/b"));
    try testing.expect(!validName(".hidden"));
    try testing.expect(!validName(" lead"));
    try testing.expect(!validName("lead "));
    try testing.expect(!validName("say \"hi\""));
    try testing.expect(!validName("tab\there"));
    try testing.expect(!validName("x" ** (NAME_MAX + 1)));
    try testing.expect(!validName("\xff\xfe"));
    try testing.expect(validRef("wavetable/wt-pad-glass-001.wsp"));
    try testing.expect(validRef("init/init-fm.wsp"));
    try testing.expect(!validRef("../user/x.wsp"));
    try testing.expect(!validRef("/etc/x.wsp"));
    try testing.expect(!validRef("a//b.wsp"));
    try testing.expect(!validRef("wavetable/x.fb"));
}

test "presets: the list names both banks with what each preset is; deleted is gone; missing is NotFound (#540, #202)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("user");
    try tmp.dir.makePath("factory/wavetable");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpPath(&tmp, &path_buf);
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    var factory_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user_dir = try std.fmt.bufPrint(&user_buf, "{s}/user", .{root});
    const factory_dir = try std.fmt.bufPrint(&factory_buf, "{s}/factory", .{root});

    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    engine.* = .{};
    engine.init();
    const library = try PresetLibrary.init(testing.allocator, engine.host(), user_dir);
    defer library.deinit();
    try testing.expect(library.addFactoryDir(factory_dir));
    try testing.expect(!library.addFactoryDir(factory_dir)); // once
    try testing.expect(!library.addFactoryDir("/no/such/folder"));

    try library.save("pluck");
    try library.saveWith("Bass", .{ .category = "bass", .tags = &.{"sub"} });
    try library.save("arp");
    try tmp.dir.writeFile(.{ .sub_path = "user/notes.txt", .data = "not a preset" });
    // A factory preset, made like one.
    engine.set(0, .filter_cutoff, 555);
    try library.saveWith("Glass Choir", .{ .category = "pad", .tags = &.{"airy"}, .author = "WorldSynth" });
    try tmp.dir.rename("user/Glass Choir.wsp", "factory/wavetable/wt-pad-glass-choir-001.wsp");

    var out: [16 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    try library.writeList(&w);
    const text = w.buffered();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const presets = parsed.value.object.get("presets").?.array.items;
    try testing.expectEqual(@as(usize, 4), presets.len);
    // Saved now they are of the format the list names: none is older.
    try testing.expectEqual(@as(i64, format.VERSION), parsed.value.object.get("format").?.integer);
    for (presets) |p| try testing.expectEqual(@as(i64, format.VERSION), p.object.get("version").?.integer);
    // The user's first, alphabetical; then the factory's.
    try testing.expectEqualStrings("arp", presets[0].object.get("name").?.string);
    try testing.expectEqualStrings("Bass", presets[1].object.get("name").?.string);
    try testing.expectEqualStrings("bass", presets[1].object.get("category").?.string);
    try testing.expectEqualStrings("pluck", presets[2].object.get("name").?.string);
    const factory = presets[3].object;
    try testing.expectEqualStrings("factory", factory.get("bank").?.string);
    try testing.expectEqualStrings("Glass Choir", factory.get("name").?.string);
    try testing.expectEqualStrings("wavetable/wt-pad-glass-choir-001.wsp", factory.get("ref").?.string);
    try testing.expectEqualStrings("WorldSynth", factory.get("author").?.string);
    // Not analysed: the character, width and modulation rate say so (null).
    try testing.expect(factory.get("width").? == .null);
    try testing.expect(factory.get("mod_rate_hz").? == .null);
    try testing.expect(!parsed.value.object.get("more").?.bool);
    try testing.expect(std.mem.indexOf(u8, text, "notes") == null);

    // The factory preset loads by its path.
    engine.set(0, .filter_cutoff, 20000);
    try library.loadFrom(.factory, "wavetable/wt-pad-glass-choir-001.wsp");
    try testing.expectEqual(@as(f64, 555), engine.value(0, .filter_cutoff));
    try testing.expectError(error.NotFound, library.loadFrom(.factory, "wavetable/none-001.wsp"));
    try testing.expectError(error.InvalidName, library.loadFrom(.factory, "../user/Bass.wsp"));

    try library.delete("Bass");
    w = std.Io.Writer.fixed(&out);
    try library.writeList(&w);
    const after = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer after.deinit();
    // The list carries the taxonomy too ("Bass" is a category): the names of the presets are meant.
    for (after.value.object.get("presets").?.array.items) |p| try testing.expect(!std.mem.eql(u8, p.object.get("name").?.string, "Bass"));
    try testing.expectEqual(@as(usize, 3), after.value.object.get("presets").?.array.items.len);
    try testing.expect(after.value.object.get("taxonomy").?.object.get("categories").?.array.items.len > 10);
    try testing.expectError(error.NotFound, library.load("Bass"));
    try testing.expectError(error.NotFound, library.delete("Bass"));
    try testing.expectError(error.InvalidName, library.save("../x"));
}

test "presets: a file that holds no state is refused and the engine keeps its sound (#540)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();

    try tmp.dir.writeFile(.{ .sub_path = "broken" ++ EXTENSION, .data = "WorldSynth? no." });
    try tmp.dir.writeFile(.{ .sub_path = "json" ++ EXTENSION, .data = "{\"some\": \"json\"}" });
    engine.set(0, .filter_cutoff, 777);
    try testing.expectError(error.NotAState, library.load("broken"));
    try testing.expectError(error.NotAState, library.load("json"));
    try testing.expectEqual(@as(f64, 777), engine.value(0, .filter_cutoff));
}

test "presets: a user's preset from before version 3 with the formant filter loads with the vowel it played, every time, and saved it is stepped no more (WP-513)" {
    const P = param.ParamID;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    const old =
        \\{"worldsynth_preset": 2, "meta": {"name": "Ah", "category": "pad"},
        \\ "layers": [{"params": {"filter_type": 3, "filter_resonance": 0.4, "filter_morph": 0.2, "filter_cutoff": 3000}}]}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "Ah.wsp", .data = old });
    // Loaded twice from the same file: the same sound, the file untouched.
    for (0..2) |_| {
        for (&engine.states, 0..) |*s, layer| s.init_of(layer);
        try library.load("Ah");
        try testing.expectApproxEqAbs(@as(f64, 0.43), engine.value(0, .filter_morph), 1e-6);
        try testing.expectEqual(@as(f64, 0), engine.value(0, .filter_resonance));
        try testing.expectEqual(@as(f64, 1000), engine.value(0, .filter_cutoff));
        // Nothing for the UI to warn of: every value was taken.
        try testing.expectEqual(@as(usize, 0), library.last_report.count);
    }
    const kept = try tmp.dir.readFileAlloc(testing.allocator, "Ah.wsp", FILE_MAX);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(old, kept);
    // A sharpness set now, saved over it and loaded: as it was set. A second
    // step would take the resonance for a vowel again.
    const morph = engine.value(0, P.filter_morph);
    engine.set(0, .filter_resonance, 0.75);
    engine.set(0, .filter_cutoff, 1400);
    try library.save("Ah");
    for (&engine.states, 0..) |*s, layer| s.init_of(layer);
    try library.load("Ah");
    try testing.expectEqual(morph, engine.value(0, .filter_morph));
    try testing.expectEqual(@as(f64, 0.75), engine.value(0, .filter_resonance));
    try testing.expectEqual(@as(f64, 1400), engine.value(0, .filter_cutoff));
}

test "presets: an older file (a CLAP state) loads, and the upgrade rewrites it as the current version with the same sound, keeping the original" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();

    // A file as #540 wrote it: the bytes of a state.
    engine.set(0, .filter_cutoff, 987.25);
    engine.set(0, .osc1_engine, param.OSC_ENGINE_FM);
    engine.set(2, .layer_on, 1);
    engine.set(2, .env_release, 2.5);
    engine.managers[0].saved[2] = true;
    engine.managers[0].scenes[2].values[1] = 0.5;
    var bytes: [clap_state.STATE_SIZE]u8 = undefined;
    const state = clap_state.encode_state(library.host.states, library.host.managers, null, &bytes).?;
    try tmp.dir.writeFile(.{ .sub_path = "Old.wsp", .data = state });
    try tmp.dir.writeFile(.{ .sub_path = "junk.wsp", .data = "junk" });
    var before: [param.LAYER_COUNT]param.ParamSnapshot = undefined;
    for (&engine.states, &before) |*s, *b| s.copy_latest(b);

    for (&engine.states, 0..) |*s, layer| s.init_of(layer);
    engine.managers[0].saved[2] = false;
    try library.load("Old");
    try testing.expectEqual(@as(f64, 987.25), engine.value(0, .filter_cutoff));

    const result = try library.upgrade();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), result.converted);
    try testing.expectEqual(@as(usize, 1), result.unreadable);
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Old.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    try testing.expect(format.looksLikeJson(text));
    // Imported, it is measured as a saved preset is.
    try testing.expect(result.measuring);
    try testing.expect((try characterOfFile(tmp.dir, "Old.wsp")) != null);
    // Layer A plays FM, layer C (on) the defaults' oscillator: both are named.
    try testing.expect(std.mem.indexOf(u8, text, "\"engines\": [\"subtractive\", \"fm\"]") != null);
    const kept = try tmp.dir.readFileAlloc(testing.allocator, BACKUP_DIR ++ "/Old.wsp", FILE_MAX);
    defer testing.allocator.free(kept);
    try testing.expectEqualSlices(u8, state, kept);
    // Upgraded twice: nothing more to do.
    try testing.expectEqual(@as(usize, 1), (try library.upgrade()).current);

    // The version-2 file loads to every value the old state held.
    for (&engine.states, 0..) |*s, layer| s.init_of(layer);
    try library.load("Old");
    for (&engine.states, &before, 0..) |*s, *b, layer| {
        var now: param.ParamSnapshot = undefined;
        s.copy_latest(&now);
        for (format.STATE_IDS) |id| {
            const i = @intFromEnum(id);
            if (layer > 0 and param.is_shared(i)) continue;
            try testing.expectEqual(b.values[i], now.values[i]);
        }
    }
    try testing.expect(engine.managers[0].saved[2]);
    // Layer A's scenes were kept in single precision by the old state.
    try testing.expectEqual(@as(f64, 0.5), engine.managers[0].scenes[2].values[1]);
}

test "presets: the morph of a loaded sound moves its parameters, also one set by hand before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();

    // Four scenes on two layers, saved as the file of today and as the bytes of a state.
    const detune = @intFromEnum(param.ParamID.osc1_detune);
    const layers = [_]usize{ 0, 2 };
    for (layers) |layer| {
        for (0..4) |k| {
            engine.set(layer, .osc1_detune, 8.0 * @as(f64, @floatFromInt(k)));
            engine.managers[layer].save_scene(@intCast(k), &engine.states[layer]);
        }
        engine.set(layer, .scene_morph_enable, 1.0);
    }
    try library.save("Now");
    library.measurer.waitIdle();
    var bytes: [clap_state.STATE_SIZE]u8 = undefined;
    const state = clap_state.encode_state(library.host.states, library.host.managers, null, &bytes).?;
    try tmp.dir.writeFile(.{ .sub_path = "Old.wsp", .data = state });

    for ([_][]const u8{ "Now", "Old" }) |name| {
        // Turned by hand, the morph leaves it.
        for (layers) |layer| {
            const sm = &engine.managers[layer];
            const own = &engine.states[layer];
            for (0..50) |_| _ = sm.tick_once(own, 2.0);
            own.set_param(.osc1_detune, 77.0);
            own.set_param(.scene_morph_x, 1.0);
            for (0..50) |_| _ = sm.tick_once(own, 2.0);
            try testing.expectEqual(@as(f64, 77.0), own.latest_value(detune));
        }
        try library.load(name);
        for (layers) |layer| {
            const sm = &engine.managers[layer];
            const own = &engine.states[layer];
            for (0..50) |_| _ = sm.tick_once(own, 2.0);
            try testing.expectEqual(@as(f64, 0.0), own.latest_value(detune));
            own.set_param(.scene_morph_x, 1.0);
            for (0..50) |_| _ = sm.tick_once(own, 2.0);
            try testing.expectApproxEqAbs(@as(f64, 8.0), own.latest_value(detune), 1e-9);
        }
    }
}

// ── The character on save and import ─────────────────────

/// A measurement the test holds at its start and lets go, on the thread of
/// the library it is given to; each test makes a type of its own.
fn HeldMeasure(comptime tag: []const u8) type {
    return struct {
        const which = tag;
        var entered = std.atomic.Value(usize).init(0);
        var allowed = std.atomic.Value(usize).init(0);
        var fails = std.atomic.Value(bool).init(false);
        /// A test whose measurement never ends is red, not stuck.
        var held_ms = std.atomic.Value(u32).init(0);
        const PATIENCE_MS = 60_000;

        /// The cutoff of layer A over 20 kHz as the brightness: what was
        /// measured shows in the file.
        fn measure(allocator: std.mem.Allocator, text: []const u8, _: []const []const u8, cancel: *const std.atomic.Value(bool)) sound_meta.Error!sound_meta.Analysis {
            const mine = entered.fetchAdd(1, .acq_rel);
            while (allowed.load(.acquire) <= mine) {
                if (cancel.load(.acquire)) return error.Cancelled;
                if (held_ms.fetchAdd(1, .monotonic) > PATIENCE_MS) return error.Io;
                std.Thread.sleep(std.time.ns_per_ms);
            }
            if (fails.load(.acquire)) return error.Silent;
            var report = format.Report{};
            const doc = format.parse(allocator, text, &report) catch return error.NotAPreset;
            defer doc.deinit();
            return .{ .axes = .{ doc.layers[0].values[@intFromEnum(param.ParamID.filter_cutoff)] / 20000.0, 0.5, 0.5, 0.5, 0.5 }, .width = 0.25, .mod_rate_hz = 5, .centroid_hz = 1000, .flatness = 0.5, .rolloff_hz = 4000 };
        }

        /// Until the measurement number `n` (from 1) has begun.
        fn waitEntered(n: usize) !void {
            for (0..PATIENCE_MS) |_| {
                if (entered.load(.acquire) >= n) return;
                std.Thread.sleep(std.time.ns_per_ms);
            }
            return error.TheMeasurementDidNotBegin;
        }

        fn letAll() void {
            allowed.store(std.math.maxInt(usize), .release);
        }
    };
}

/// What the library told after its saves.
const Heard = struct {
    presets: usize = 0,
    folders: usize = 0,
    last: ?sound_meta.Decision = null,
    folder: preset_measure.FolderResult = .{},

    fn hear(ctx: *anyopaque, event: preset_measure.Event) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        switch (event) {
            .preset => |p| {
                self.presets += 1;
                self.last = p.found;
            },
            .folder => |f| {
                self.folders += 1;
                self.folder = f;
            },
        }
    }

    fn listener(self: *Heard) preset_measure.Listener {
        return .{ .ctx = self, .hear = hear };
    }
};

fn characterOfFile(dir: std.fs.Dir, file_name: []const u8) !?sound_meta.Analysis {
    const text = try dir.readFileAlloc(testing.allocator, file_name, FILE_MAX);
    defer testing.allocator.free(text);
    var meta = try format.readMeta(testing.allocator, text);
    defer meta.deinit();
    return meta.meta.analysis();
}

/// The file names of `dir` that are no preset: a write left half done.
fn strayFiles(dir: std.fs.Dir) !usize {
    var open = try dir.openDir(".", .{ .iterate = true });
    defer open.close();
    var it = open.iterate();
    var count: usize = 0;
    while (try it.next()) |e| count += @intFromBool(e.kind == .file and !std.mem.endsWith(u8, e.name, EXTENSION));
    return count;
}

test "presets: a save measures what the sound is beside it, one held note on an engine of its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    const found = try library.saveFound("Warm", .{ .category = "pad" });
    try testing.expectEqual(sound_meta.Outcome.measuring, found.character.outcome);
    library.measurer.waitIdle();
    const c = (try characterOfFile(tmp.dir, "Warm.wsp")).?;
    for (c.axes) |v| try testing.expect(std.math.isFinite(v) and v >= 0 and v <= 1);
    // As `analyse` measures the same text, to the four decimals the file
    // keeps (format.zig writes the character with {d:.4}).
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Warm.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    const again = try sound_meta.measureText(testing.allocator, text, &.{}, &library.measurer.stopping);
    for (again.axes, c.axes) |a, b| try testing.expectApproxEqAbs(a, b, 0.5e-4);
    try testing.expectApproxEqAbs(again.width.?, c.width.?, 0.5e-4);
    try testing.expectApproxEqAbs(again.mod_rate_hz.?, c.mod_rate_hz.?, 0.5e-4);
}

test "presets: a save does not wait for its measurement, and only the character is added to its file" {
    const held = HeldMeasure("beside");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 5000);
    // Back while the measurement is held: the file is there, without one.
    try testing.expectEqual(sound_meta.Outcome.measuring, (try library.saveFound("Warm", .{})).character.outcome);
    try held.waitEntered(1);
    const saved = try tmp.dir.readFileAlloc(testing.allocator, "Warm.wsp", FILE_MAX);
    defer testing.allocator.free(saved);
    try testing.expect((try characterOfFile(tmp.dir, "Warm.wsp")) == null);
    try testing.expectEqual(@as(usize, 0), heard.presets);

    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), heard.presets);
    try testing.expectEqual(sound_meta.Outcome.measured, heard.last.?.outcome);
    const after = try tmp.dir.readFileAlloc(testing.allocator, "Warm.wsp", FILE_MAX);
    defer testing.allocator.free(after);
    const line = ",\n    \"character\": {\"brightness\": 0.2500, \"warmth\": 0.5000, \"movement\": 0.5000, \"richness\": 0.5000, \"attack\": 0.5000, \"width\": 0.2500, \"mod_rate_hz\": 5.0000, \"centroid_hz\": 1000.0, \"flatness\": 0.50000, \"rolloff_hz\": 4000.0}";
    const at = std.mem.indexOf(u8, after, line) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(saved[0..at], after[0..at]);
    try testing.expectEqualStrings(saved[at..], after[at + line.len ..]);
    try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
}

test "presets: a file changed or deleted while it is measured is left as it is, and nothing is told" {
    const held = HeldMeasure("changed");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    try library.save("Hand");
    try held.waitEntered(1);
    // Another program writes a whole preset of its own over it.
    const saved = try tmp.dir.readFileAlloc(testing.allocator, "Hand.wsp", FILE_MAX);
    defer testing.allocator.free(saved);
    const by_hand = try std.mem.replaceOwned(u8, testing.allocator, saved, "\"author\": \"\"", "\"author\": \"Hand\"");
    defer testing.allocator.free(by_hand);
    try testing.expect(!std.mem.eql(u8, saved, by_hand));
    try tmp.dir.writeFile(.{ .sub_path = "Hand.wsp", .data = by_hand });
    held.allowed.store(1, .release);
    library.measurer.waitIdle();
    const after = try tmp.dir.readFileAlloc(testing.allocator, "Hand.wsp", FILE_MAX);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(by_hand, after);

    // Deleted meanwhile: it does not come back.
    try library.save("Gone");
    try held.waitEntered(2);
    try library.delete("Gone");
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectError(error.FileNotFound, tmp.dir.access("Gone.wsp", .{}));
    try testing.expectEqual(@as(usize, 2), held.entered.load(.acquire));
    try testing.expectEqual(@as(usize, 0), heard.presets);
    try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
}

test "presets: saved again while it is measured, only the last sound's character counts" {
    const held = HeldMeasure("again");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 2000);
    try library.save("Twice");
    try held.waitEntered(1);
    // The second waits, the third takes its place.
    engine.set(0, .filter_cutoff, 4000);
    try library.save("Twice");
    engine.set(0, .filter_cutoff, 8000);
    try library.save("Twice");
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 2), held.entered.load(.acquire));
    try testing.expectEqual(@as(usize, 1), heard.presets);
    try testing.expectEqual(@as(f64, 0.4), (try characterOfFile(tmp.dir, "Twice.wsp")).?.axes[0]);
}

test "presets: saving the same sound again keeps its character; a changed sound is measured again" {
    const held = HeldMeasure("same");
    held.letAll();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 5000);
    try library.saveWith("Keep", .{ .category = "pad" });
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), held.entered.load(.acquire));
    // Only the meta changes: no measurement, the character stays.
    const kept = try library.saveFound("Keep", .{ .tags = &.{"warm"} });
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), held.entered.load(.acquire));
    try testing.expectEqual(sound_meta.Outcome.kept, kept.character.outcome);
    try testing.expectEqual(@as(f64, 0.25), (try characterOfFile(tmp.dir, "Keep.wsp")).?.axes[0]);
    // The sound changes: measured again.
    engine.set(0, .filter_cutoff, 10000);
    try testing.expectEqual(sound_meta.Outcome.measuring, (try library.saveFound("Keep", .{})).character.outcome);
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 2), held.entered.load(.acquire));
    try testing.expectEqual(@as(f64, 0.5), (try characterOfFile(tmp.dir, "Keep.wsp")).?.axes[0]);
}

test "presets: a failed measurement keeps the character the preset had and says so, also when it was saved twice" {
    const held = HeldMeasure("fail");
    held.allowed.store(1, .release);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 5000);
    try library.save("Fail");
    library.measurer.waitIdle();
    held.fails.store(true, .release);
    // Saved twice before the first is measured: the second file replaced
    // has no character, the one before both is still kept.
    engine.set(0, .filter_cutoff, 900);
    try library.save("Fail");
    try held.waitEntered(2);
    engine.set(0, .filter_cutoff, 800);
    try library.save("Fail");
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(sound_meta.Outcome.kept_after_error, heard.last.?.outcome);
    try testing.expectEqual(@as(?sound_meta.Error, error.Silent), heard.last.?.err);
    try testing.expectEqual(@as(f64, 0.25), (try characterOfFile(tmp.dir, "Fail.wsp")).?.axes[0]);
    // A new preset whose measurement fails stays without one.
    try library.save("New");
    library.measurer.waitIdle();
    try testing.expectEqual(sound_meta.Outcome.none_after_error, heard.last.?.outcome);
    try testing.expect((try characterOfFile(tmp.dir, "New.wsp")) == null);
}

test "presets: more saves than the queue holds are all measured" {
    const held = HeldMeasure("many");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    const total = preset_measure.QUEUE_MAX + 5;
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    var name_buf: [16]u8 = undefined;
    for (0..total) |i| {
        engine.set(0, .filter_cutoff, 1000 + 500 * @as(f64, @floatFromInt(i)));
        try library.save(try std.fmt.bufPrint(&name_buf, "P{d}", .{i}));
    }
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), heard.folders);
    try testing.expectEqual(total, heard.presets + heard.folder.measured);
    for (0..total) |i| {
        const c = (try characterOfFile(tmp.dir, try std.fmt.bufPrint(&name_buf, "P{d}.wsp", .{i}))).?;
        try testing.expectApproxEqAbs((1000 + 500 * @as(f64, @floatFromInt(i))) / 20000.0, c.axes[0], 0.5e-4);
    }
}

test "presets: one preset saved over and over while another is measured waits once, and keeps what it sounded like when its measurement fails" {
    const held = HeldMeasure("over");
    held.allowed.store(1, .release);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 5000);
    try library.save("Same");
    library.measurer.waitIdle();
    const before = (try characterOfFile(tmp.dir, "Same.wsp")).?;
    try library.save("Other");
    // The same sound as "Same" is measured for "Other" all the same.
    try held.waitEntered(2);
    for (0..preset_measure.QUEUE_MAX + 5) |i| {
        engine.set(0, .filter_cutoff, 1000 + @as(f64, @floatFromInt(i)));
        try library.save("Same");
    }
    held.fails.store(true, .release);
    held.letAll();
    library.measurer.waitIdle();
    // The queue never ran over, so nobody went through the folder.
    try testing.expectEqual(@as(usize, 0), heard.folders);
    try testing.expectEqual(@as(usize, 3), held.entered.load(.acquire));
    try testing.expectEqual(sound_meta.Outcome.kept_after_error, heard.last.?.outcome);
    try testing.expectEqual(before, (try characterOfFile(tmp.dir, "Same.wsp")).?);
}

test "presets: the end gives up the measurements, and the next start makes up for them" {
    const held = HeldMeasure("end");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    {
        const library = try testLibrary(&tmp, engine);
        library.measure = held.measure;
        engine.set(0, .filter_cutoff, 4000);
        try library.save("Running");
        try held.waitEntered(1);
        engine.set(0, .filter_cutoff, 6000);
        try library.save("Waiting");
        // Never let go: back from here only because it is given up.
        library.deinit();
    }
    try testing.expectEqual(@as(usize, 1), held.entered.load(.acquire));
    try testing.expect(held.held_ms.load(.monotonic) < held.PATIENCE_MS);
    try testing.expect((try characterOfFile(tmp.dir, "Running.wsp")) == null);
    try testing.expect((try characterOfFile(tmp.dir, "Waiting.wsp")) == null);
    try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));

    held.letAll();
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    library.catchUp();
    library.measurer.waitIdle();
    try testing.expectEqual(preset_measure.FolderResult{ .measured = 2, .failed = 0 }, heard.folder);
    try testing.expectEqual(@as(f64, 0.2), (try characterOfFile(tmp.dir, "Running.wsp")).?.axes[0]);
    try testing.expectEqual(@as(f64, 0.3), (try characterOfFile(tmp.dir, "Waiting.wsp")).?.axes[0]);
    // One analysed before the numbers of its spectrum were kept gets them.
    const whole = try tmp.dir.readFileAlloc(testing.allocator, "Waiting.wsp", FILE_MAX);
    defer testing.allocator.free(whole);
    const older = try std.mem.replaceOwned(u8, testing.allocator, whole, ", \"centroid_hz\": 1000.0, \"flatness\": 0.50000, \"rolloff_hz\": 4000.0", "");
    defer testing.allocator.free(older);
    try testing.expect(older.len < whole.len);
    try tmp.dir.writeFile(.{ .sub_path = "Waiting.wsp", .data = older });
    library.catchUp();
    library.measurer.waitIdle();
    const filled = try tmp.dir.readFileAlloc(testing.allocator, "Waiting.wsp", FILE_MAX);
    defer testing.allocator.free(filled);
    try testing.expectEqualStrings(whole, filled);
    // Nothing left: nothing measured, nothing told.
    library.catchUp();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 4), held.entered.load(.acquire));
    try testing.expectEqual(@as(usize, 2), heard.folders);
}

test "presets: a silent preset is measured once in a build, and again in the next" {
    const held = HeldMeasure("silent");
    held.letAll();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    var heard = Heard{};
    {
        const library = try testLibrary(&tmp, engine);
        defer library.deinit();
        library.measurer.setListener(heard.listener());
        library.measure = held.measure;
        library.build = "first";
        engine.set(0, .filter_cutoff, 5000);
        try library.save("Changed");
        library.measurer.waitIdle();
        held.fails.store(true, .release);
        engine.set(0, .filter_cutoff, 4000);
        try library.save("Changed");
        try library.save("Never");
        library.measurer.waitIdle();
        try testing.expectEqual(sound_meta.Decision{ .outcome = .none_after_error, .err = error.Silent }, heard.last.?);
        try testing.expectEqual(@as(usize, 3), held.entered.load(.acquire));
        // The character its sound had before stays beside the mark.
        try testing.expectEqual(@as(f64, 0.25), (try characterOfFile(tmp.dir, "Changed.wsp")).?.axes[0]);
        // Nor does it pass for the silent sound's when that is saved again.
        engine.set(0, .filter_cutoff, 4000);
        try testing.expectEqual(sound_meta.Outcome.measuring, (try library.saveFound("Changed", .{})).character.outcome);
        library.measurer.waitIdle();
        library.catchUp();
        library.measurer.waitIdle();
        try testing.expectEqual(@as(usize, 4), held.entered.load(.acquire));
    }
    const Start = struct { build: []const u8, silent: bool, measured: usize };
    // The same build asks no more; another does, as often as it finds them
    // silent without a name of its own, and once when they sound.
    for ([_]Start{
        .{ .build = "first", .silent = true, .measured = 0 },
        .{ .build = "second", .silent = true, .measured = 2 },
        .{ .build = "second", .silent = true, .measured = 0 },
        .{ .build = "", .silent = true, .measured = 2 },
        .{ .build = "", .silent = false, .measured = 2 },
        .{ .build = "third", .silent = false, .measured = 0 },
    }) |start| {
        held.fails.store(start.silent, .release);
        const before = held.entered.load(.acquire);
        const library = try testLibrary(&tmp, engine);
        defer library.deinit();
        library.measure = held.measure;
        library.build = start.build;
        library.catchUp();
        library.measurer.waitIdle();
        try testing.expectEqual(start.measured, held.entered.load(.acquire) - before);
    }
    for ([_][]const u8{ "Changed.wsp", "Never.wsp" }) |file| {
        try testing.expectEqual(@as(f64, 0.2), (try characterOfFile(tmp.dir, file)).?.axes[0]);
        const text = try tmp.dir.readFileAlloc(testing.allocator, file, FILE_MAX);
        defer testing.allocator.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "silent_in") == null);
    }
    try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
}

test "presets: the end does not wait for another program that holds the folder" {
    const held = HeldMeasure("held end");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    library.measure = held.measure;
    // Longer than any end may take.
    library.folder_wait_ms = 60_000;
    try library.save("Beside");
    try held.waitEntered(1);
    const other = try std.posix.openat(tmp.dir.fd, ".", .{ .DIRECTORY = true, .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer std.posix.close(other);
    try std.posix.flock(other, std.posix.LOCK.EX);
    held.letAll();
    // The measurement waits for the folder: the save asked once, it is the second.
    while (@atomicLoad(u32, &library.folder_waits, .acquire) < 2) std.Thread.sleep(std.time.ns_per_ms);
    var timer = try std.time.Timer.start();
    library.measurer.stop();
    try testing.expect(timer.read() < 10 * std.time.ns_per_s);
    try testing.expect((try characterOfFile(tmp.dir, "Beside.wsp")) == null);
}

test "presets: an import whose measurement fails is written without a character, and the folder says how many" {
    const held = HeldMeasure("import");
    held.letAll();
    held.fails.store(true, .release);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    var bytes: [clap_state.STATE_SIZE]u8 = undefined;
    const state = clap_state.encode_state(library.host.states, library.host.managers, null, &bytes).?;
    try tmp.dir.writeFile(.{ .sub_path = "Old.wsp", .data = state });
    library.measure = held.measure;
    const result = try library.upgrade();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), result.converted);
    try testing.expect(result.measuring);
    try testing.expectEqual(preset_measure.FolderResult{ .measured = 0, .failed = 1 }, heard.folder);
    try testing.expect((try characterOfFile(tmp.dir, "Old.wsp")) == null);
}

test "presets: measured after its save, a preset is as old as it was" {
    const held = HeldMeasure("date");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    library.measure = held.measure;
    try library.save("Dated");
    try held.waitEntered(1);
    const then: i128 = 1_700_000_000 * std.time.ns_per_s;
    {
        const file = try tmp.dir.openFile("Dated.wsp", .{ .mode = .read_write });
        defer file.close();
        try file.updateTimes(then, then);
    }
    held.letAll();
    library.measurer.waitIdle();
    try testing.expect((try characterOfFile(tmp.dir, "Dated.wsp")) != null);
    try testing.expectEqual(then, (try tmp.dir.statFile("Dated.wsp")).mtime);
    const buf = try testing.allocator.alloc(u8, LIST_ROOM);
    defer testing.allocator.free(buf);
    var w = std.Io.Writer.fixed(buf);
    try library.writeList(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"modified\":1700000000,") != null);
}

test "presets: another program that stands still on the folder stops neither a save nor the end; its preset is measured at the next start" {
    const held = HeldMeasure("folder");
    held.letAll();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    library.measure = held.measure;
    library.folder_wait_ms = 20;
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    const other = try std.posix.openat(tmp.dir.fd, ".", .{ .DIRECTORY = true, .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    {
        defer std.posix.close(other);
        try std.posix.flock(other, std.posix.LOCK.EX);
        try library.save("Beside");
        library.measurer.waitIdle();
        // Measured, but not written past the one that holds the folder.
        try testing.expectEqual(@as(usize, 1), held.entered.load(.acquire));
        try testing.expect((try characterOfFile(tmp.dir, "Beside.wsp")) == null);
        // The windows were told that it is being measured: they hear how that ended.
        try testing.expectEqual(@as(usize, 1), heard.presets);
        try testing.expectEqual(sound_meta.Decision{ .outcome = .none_after_error, .err = error.Io }, heard.last.?);
        // One wait for all that is asked of the folder while it is held.
        for ([_][]const u8{ "Old 1.wsp", "Old 2.wsp", "Old 3.wsp" }) |older|
            try tmp.dir.writeFile(.{ .sub_path = older, .data = "{\"worldsynth_preset\": 2, \"layers\": [{\"params\": {\"filter_cutoff\": 321}}]}" });
        try testing.expectEqual(@as(u32, 3), (try library.upgrade()).converted);
        library.measurer.waitIdle();
        try testing.expectEqual(@as(u32, 1), library.folder_waits);
        try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
    }
    library.catchUp();
    library.measurer.waitIdle();
    for ([_][]const u8{ "Beside.wsp", "Old 1.wsp", "Old 2.wsp", "Old 3.wsp" }) |name|
        try testing.expect((try characterOfFile(tmp.dir, name)) != null);
    // It is free again: whoever holds it next is waited for.
    try testing.expect(!library.folder_stands);
}

test "presets: measured first by another engine on the same folder, the windows of this one are told as well" {
    const held = HeldMeasure("elsewhere");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    try library.save("Both");
    try held.waitEntered(1);
    const saved = try tmp.dir.readFileAlloc(testing.allocator, "Both.wsp", FILE_MAX);
    defer testing.allocator.free(saved);
    const theirs = sound_meta.Analysis{ .axes = .{ 0.125, 0.25, 0.375, 0.5, 0.625 }, .width = 0.5, .mod_rate_hz = 2, .centroid_hz = 500, .flatness = 0.25, .rolloff_hz = 2000 };
    const measured = try format.withCharacter(testing.allocator, saved, theirs, "");
    defer testing.allocator.free(measured);
    try tmp.dir.writeFile(.{ .sub_path = "Both.wsp", .data = measured });
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(@as(usize, 1), heard.presets);
    try testing.expectEqual(sound_meta.Outcome.measured, heard.last.?.outcome);
    try testing.expectEqual(theirs, heard.last.?.character.?);
    const after = try tmp.dir.readFileAlloc(testing.allocator, "Both.wsp", FILE_MAX);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(measured, after);
}

test "presets: a new preset under the name of a deleted one does not take its character" {
    const held = HeldMeasure("name");
    held.allowed.store(1, .release);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    defer held.letAll();
    var heard = Heard{};
    library.measurer.setListener(heard.listener());
    library.measure = held.measure;
    engine.set(0, .filter_cutoff, 5000);
    try library.save("Name");
    library.measurer.waitIdle();
    try testing.expect((try characterOfFile(tmp.dir, "Name.wsp")) != null);
    held.fails.store(true, .release);
    // One measured, one waiting, both with what the first sounded like.
    engine.set(0, .filter_cutoff, 900);
    try library.save("Name");
    try held.waitEntered(2);
    engine.set(0, .filter_cutoff, 800);
    try library.save("Name");
    try library.delete("Name");
    engine.set(0, .filter_cutoff, 700);
    try library.save("Name");
    held.letAll();
    library.measurer.waitIdle();
    try testing.expectEqual(sound_meta.Outcome.none_after_error, heard.last.?.outcome);
    try testing.expect((try characterOfFile(tmp.dir, "Name.wsp")) == null);
}

test "presets: the same sound saved again over an analysis without the width and the rate is measured" {
    const held = HeldMeasure("older");
    held.letAll();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    library.measure = held.measure;
    try library.save("Older");
    library.measurer.waitIdle();
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Older.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    const older = try std.mem.replaceOwned(u8, testing.allocator, text, ", \"width\": 0.2500, \"mod_rate_hz\": 5.0000", "");
    defer testing.allocator.free(older);
    try testing.expect(older.len < text.len);
    try tmp.dir.writeFile(.{ .sub_path = "Older.wsp", .data = older });
    try testing.expectEqual(sound_meta.Outcome.measuring, (try library.saveFound("Older", .{})).character.outcome);
    library.measurer.waitIdle();
    try testing.expectEqual(@as(?f64, 0.25), (try characterOfFile(tmp.dir, "Older.wsp")).?.width);
}

test "presets: whoever has a preset open reads the old one to its end while the new one takes its place" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    const held = HeldMeasure("open");
    held.letAll();
    library.measure = held.measure;
    try library.save("Open");
    library.measurer.waitIdle();
    const before = try tmp.dir.readFileAlloc(testing.allocator, "Open.wsp", FILE_MAX);
    defer testing.allocator.free(before);
    const file = try tmp.dir.openFile("Open.wsp", .{});
    defer file.close();
    engine.set(0, .filter_cutoff, 700);
    try library.save("Open");
    library.measurer.waitIdle();
    const read = try file.readToEndAlloc(testing.allocator, FILE_MAX);
    defer testing.allocator.free(read);
    try testing.expectEqualStrings(before, read);
    const now = try tmp.dir.readFileAlloc(testing.allocator, "Open.wsp", FILE_MAX);
    defer testing.allocator.free(now);
    try testing.expect(!std.mem.eql(u8, before, now));
}

/// Saves of another engine on the same folder, each right before the files
/// change places: the one that replaces stands still there, with the folder
/// and its library locked, and the save goes past it after its wait.
/// Each test makes a type of its own: the tests run side by side.
fn SavesBetween(comptime tag: []const u8) type {
    return struct {
        const which = tag;
        var other: *PresetLibrary = undefined;
        var engine: *TestEngine = undefined;
        var name: []const u8 = undefined;
        var saves: usize = 0;
        var steps: usize = 0;
        var failed: ?anyerror = null;
        /// The file as the last save left it.
        var last: []u8 = &.{};

        fn save() void {
            steps += 1;
            if (steps > saves) return;
            engine.set(0, .filter_cutoff, 1000 * @as(f64, @floatFromInt(steps)));
            saveOne() catch |err| {
                failed = err;
            };
        }

        fn saveOne() !void {
            try other.save(name);
            var dir = try other.openDir();
            defer dir.close();
            var buf: [64]u8 = undefined;
            testing.allocator.free(last);
            last = &.{};
            last = try dir.readFileAlloc(testing.allocator, try std.fmt.bufPrint(&buf, "{s}.wsp", .{name}), FILE_MAX);
        }
    };
}

test "presets: a save past an engine that stands still before it replaces the file is not lost, nor is the one after it" {
    const own = HeldMeasure("stands");
    const others = HeldMeasure("passes");
    own.letAll();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engines = try testing.allocator.alloc(TestEngine, 2);
    defer testing.allocator.free(engines);
    const library = try testLibrary(&tmp, &engines[0]);
    defer library.deinit();
    const other = try testLibrary(&tmp, &engines[1]);
    defer other.deinit();
    library.measure = own.measure;
    other.measure = others.measure; // held: only its saves change the file
    other.folder_wait_ms = 20;
    const between = SavesBetween("stands");
    between.other = other;
    between.engine = &engines[1];
    defer {
        testing.allocator.free(between.last);
        between.last = &.{};
    }

    // One save while it stands still before it replaces the file, then a
    // second one right before the first goes back.
    for ([_]usize{ 1, 2 }, [_][]const u8{ "Once", "Twice" }) |saves, name| {
        between.name = name;
        between.saves = saves;
        between.steps = 0;
        library.before_exchange = between.save;
        engines[0].set(0, .filter_cutoff, 9000);
        try library.save(name);
        library.measurer.waitIdle();
        library.before_exchange = null;
        if (between.failed) |err| return err;
        try testing.expectEqual(saves + 1, between.steps);
        var file_buf: [64]u8 = undefined;
        const after = try tmp.dir.readFileAlloc(testing.allocator, try std.fmt.bufPrint(&file_buf, "{s}.wsp", .{name}), FILE_MAX);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(between.last, after);
        try testing.expect((try characterOfFile(tmp.dir, try std.fmt.bufPrint(&file_buf, "{s}.wsp", .{name}))) == null);
        try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
    }
}

test "presets: an older file saved anew by another engine while it is upgraded keeps that save, a state and an older JSON file alike" {
    var bytes: [clap_state.STATE_SIZE]u8 = undefined;
    for ([_][]const u8{ "State", "Json" }) |name| {
        const others = HeldMeasure("upgraded");
        others.entered.store(0, .release);
        others.allowed.store(0, .release);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const engines = try testing.allocator.alloc(TestEngine, 2);
        defer testing.allocator.free(engines);
        const library = try testLibrary(&tmp, &engines[0]);
        defer library.deinit();
        const other = try testLibrary(&tmp, &engines[1]);
        defer other.deinit();
        defer others.letAll();
        other.measure = others.measure; // held: only its save changes the file
        other.folder_wait_ms = 20;
        const between = SavesBetween("upgraded");
        between.other = other;
        between.engine = &engines[1];
        between.name = name;
        between.saves = 1;
        between.steps = 0;
        defer {
            testing.allocator.free(between.last);
            between.last = &.{};
        }
        const older: []const u8 = if (std.mem.eql(u8, name, "State"))
            clap_state.encode_state(library.host.states, library.host.managers, null, &bytes).?
        else
            "{\"worldsynth_preset\": 2, \"layers\": [{\"params\": {\"filter_cutoff\": 321}}]}";
        var file_buf: [64]u8 = undefined;
        const file_name = try std.fmt.bufPrint(&file_buf, "{s}.wsp", .{name});
        try tmp.dir.writeFile(.{ .sub_path = file_name, .data = older });
        library.before_exchange = between.save;
        const result = try library.upgrade();
        library.before_exchange = null;
        if (between.failed) |err| return err;
        // It came in between, and went back.
        try testing.expectEqual(@as(usize, 2), between.steps);
        try testing.expectEqual(UpgradeResult{ .current = 1 }, result);
        const after = try tmp.dir.readFileAlloc(testing.allocator, file_name, FILE_MAX);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(between.last, after);
        var kept_buf: [64]u8 = undefined;
        const kept = try tmp.dir.readFileAlloc(testing.allocator, try std.fmt.bufPrint(&kept_buf, BACKUP_DIR ++ "/{s}", .{file_name}), FILE_MAX);
        defer testing.allocator.free(kept);
        try testing.expectEqualSlices(u8, older, kept);
        try testing.expectEqual(@as(usize, 0), try strayFiles(tmp.dir));
    }
}

test "presets: a file of format version 2 in the user's folder is written anew as today's, once, and the original is kept" {
    // The bytes as the build before wrote them, the sound of
    // formant-filter-v3.fb: not made by this build, which writes version 3.
    const old = std.fs.cwd().readFileAlloc(testing.allocator, "presets/legacy/formant-filter-v2.wsp", FILE_MAX) catch |err| {
        // Skipped only when run from elsewhere than the root of the
        // repository: where its folder is, the file has to be in it.
        std.fs.cwd().access("presets/legacy", .{}) catch return error.SkipZigTest;
        return err;
    };
    defer testing.allocator.free(old);
    try testing.expect(std.mem.indexOf(u8, old, "\"worldsynth_preset\": 2") != null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const engine = try testing.allocator.create(TestEngine);
    defer testing.allocator.destroy(engine);
    const library = try testLibrary(&tmp, engine);
    defer library.deinit();
    try tmp.dir.writeFile(.{ .sub_path = "Vowel.wsp", .data = old });
    // An original of another file of this name is there already.
    try tmp.dir.makePath(BACKUP_DIR);
    try tmp.dir.writeFile(.{ .sub_path = BACKUP_DIR ++ "/Vowel.wsp", .data = "an earlier one" });
    // One with a parameter this build does not know: writing it anew would
    // lose it.
    const unknown = "{\"worldsynth_preset\": 2, \"layers\": [{\"params\": {\"no_such_param\": 1}}]}";
    try tmp.dir.writeFile(.{ .sub_path = "Unknown.wsp", .data = unknown });

    // What it plays before it is written anew.
    for (&engine.states, 0..) |*s, layer| s.init_of(layer);
    try library.load("Vowel");
    var before: [param.LAYER_COUNT]param.ParamSnapshot = undefined;
    for (&engine.states, &before) |*s, *b| s.copy_latest(b);
    try testing.expectApproxEqAbs(@as(f64, 0.6), engine.value(0, .filter_morph), 1e-6);
    try testing.expectEqual(@as(f64, 0), engine.value(0, .filter_resonance));

    // The list tells its age: a window offers the upgrade by it.
    const list = try testing.allocator.alloc(u8, LIST_ROOM);
    defer testing.allocator.free(list);
    var w = std.Io.Writer.fixed(list);
    try library.writeList(&w);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    for (parsed.value.object.get("presets").?.array.items) |p| {
        try testing.expectEqual(@as(i64, 2), p.object.get("version").?.integer);
        try testing.expect(p.object.get("version").?.integer < parsed.value.object.get("format").?.integer);
    }

    const result = try library.upgrade();
    // Measured beside it: the file is looked at when that is done.
    library.measurer.waitIdle();
    try testing.expectEqual(UpgradeResult{ .converted = 1, .measuring = true, .kept = 1 }, result);
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Vowel.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(format.VERSION, doc.version);
    try testing.expectEqual(@as(usize, 0), report.count);
    inline for (.{
        .{ "/Vowel.wsp", "an earlier one" },
        .{ "/Vowel.wsp.2", old },
    }) |pair| {
        const kept = try tmp.dir.readFileAlloc(testing.allocator, BACKUP_DIR ++ pair[0], FILE_MAX);
        defer testing.allocator.free(kept);
        try testing.expectEqualSlices(u8, pair[1], kept);
    }
    const left = try tmp.dir.readFileAlloc(testing.allocator, "Unknown.wsp", FILE_MAX);
    defer testing.allocator.free(left);
    try testing.expectEqualSlices(u8, unknown, left);

    // Once: the second time it is current.
    try testing.expectEqual(UpgradeResult{ .current = 1, .kept = 1 }, try library.upgrade());

    // Written anew it loads to every value it had.
    for (&engine.states, 0..) |*s, layer| s.init_of(layer);
    try library.load("Vowel");
    for (&engine.states, &before) |*s, *b| {
        var now: param.ParamSnapshot = undefined;
        s.copy_latest(&now);
        try testing.expectEqualSlices(f64, &b.values, &now.values);
    }
}
