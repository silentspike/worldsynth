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
    /// engine's. Returns how many values of the file were not taken as they
    /// stand; null when the bytes hold no preset.
    load_bytes: ?*const fn (?*anyopaque, []const u8) ?usize = null,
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
        // A name of this process and call: the standalone and a plugin may
        // save the same preset at once.
        var tmp_buf: [NAME_MAX + EXTENSION.len + 48]u8 = undefined;
        const tmp_name = std.fmt.bufPrint(&tmp_buf, ".{s}.{d}-{x}.tmp", .{ name, std.os.linux.getpid(), std.crypto.random.int(u32) }) catch return error.InvalidName;
        {
            const file = dir.createFile(tmp_name, .{ .exclusive = true }) catch return error.Io;
            defer file.close();
            file.writeAll(text) catch {
                dir.deleteFile(tmp_name) catch {};
                return error.Io;
            };
            file.sync() catch {
                dir.deleteFile(tmp_name) catch {};
                return error.Io;
            };
        }
        dir.rename(tmp_name, name) catch {
            dir.deleteFile(tmp_name) catch {};
            return error.Io;
        };
        // The rename itself on the disk.
        syncDir(dir);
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
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!validMeta(input)) return error.InvalidMeta;
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = try fileName(name, &file_buf);
        var dir = try self.openDir();
        defer dir.close();

        // What the preset of that name said before.
        var before: ?format.MetaOnly = null;
        defer if (before) |*b| b.deinit();
        if (self.readFile(dir, file_name)) |bytes| {
            defer self.allocator.free(bytes);
            before = format.readMeta(self.allocator, bytes) catch null;
        } else |_| {}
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
        const src = convert.sourceOf(self.snaps, managers, self.tail_buf[0..tail_len], meta);
        const text = format.writeAlloc(self.allocator, &src) catch return error.Io;
        defer self.allocator.free(text);
        try writeFileAtomic(dir, file_name, text);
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
        try self.applyLocked(bytes);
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
        return self.applyLocked(bytes);
    }

    fn applyLocked(self: *PresetLibrary, bytes: []const u8) Error!void {
        self.last_report = .{};
        if (self.host.load_bytes) |load_into| {
            self.last_report.count = load_into(self.host.ctx, bytes) orelse return error.NotAState;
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
        // The scene workers stand still until every layer has its new state:
        // started before, a tick would morph the new scenes into the old
        // values (and keep that it wrote them).
        const ran = if (self.host.pause_scenes) |pause| pause(self.host.ctx) else false;
        defer if (self.host.resume_scenes) |start| start(self.host.ctx, ran);
        if (doc) |d| {
            format.apply(d, targets, self.host.managers);
            if (self.host.tail) |t| t.read(t.ctx, d.tail);
        } else if (!clap_state.decode_state(targets, self.host.managers, self.host.tail, bytes)) return error.NotAState;
        for (targets, self.host.states) |from, to| to.replace_with(from);
    }

    pub fn delete(self: *PresetLibrary, name: []const u8) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var file_buf: [NAME_MAX + EXTENSION.len + 8]u8 = undefined;
        const file_name = try fileName(name, &file_buf);
        var dir = try self.openDir();
        defer dir.close();
        dir.deleteFile(file_name) catch |err| return switch (err) {
            error.FileNotFound => error.NotFound,
            else => error.Io,
        };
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
                try self.keepOriginal(dir, file_name, bytes);
                try writeFileAtomic(dir, file_name, older.text);
                result.converted += 1;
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
            try self.keepOriginal(dir, file_name, bytes);
            try writeFileAtomic(dir, file_name, text);
            result.converted += 1;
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
    try library.load("Dark Pad");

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

        fn load(ctx: ?*anyopaque, bytes: []const u8) ?usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!format.looksLikeJson(bytes)) return null;
            self.loaded += 1;
            return 7;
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
    try testing.expectEqual(@as(usize, 1), result.converted);
    try testing.expectEqual(@as(usize, 1), result.unreadable);
    const text = try tmp.dir.readFileAlloc(testing.allocator, "Old.wsp", FILE_MAX);
    defer testing.allocator.free(text);
    try testing.expect(format.looksLikeJson(text));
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
    try testing.expectEqual(UpgradeResult{ .converted = 1, .kept = 1 }, result);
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
