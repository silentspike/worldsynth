//! The files of the sample engines in a saved state (#530): a preset or a
//! host's project with a sample sounds with it when it is loaded again.
//!
//! The engine keeps the path of each file it loaded, by layer and
//! oscillator. A state carries them after the MSEG shapes and the sequencer
//! patterns; loading a state loads them again (and empties the oscillators
//! the state names none for). A state from before has no such section: the
//! sample engines are then emptied too, as the preset holds no file.
//!
//! In a saved state: "WSSM", u16 version, u32 length of what follows; u16
//! the number of files, then each: u8 layer, u8 oscillator, u16 the length
//! of the path, the path's bytes. Little endian.

const std = @import("std");
const param = @import("param.zig");

pub const LAYERS = param.LAYER_COUNT;
pub const OSCS: usize = 3;
/// The longest path kept; a longer one is not saved (and said so on load).
pub const PATH_MAX: usize = 1024;
pub const MAGIC = [4]u8{ 'W', 'S', 'S', 'M' };
const VERSION: u16 = 1;
pub const SECTION_MAX: usize = 4 + 2 + 4 + 2 + LAYERS * OSCS * (4 + PATH_MAX);

pub const Path = struct {
    bytes: [PATH_MAX]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Path) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Paths = [LAYERS][OSCS]Path;

/// What is known of a file: its length in samples and its rate, or that it
/// could not be read (the drive unplugged, the file moved). A file missing
/// keeps its path: the state saved next still names it, and it sounds again
/// when it is back.
pub const Info = struct { frames: usize = 0, rate: u32 = 0, missing: bool = false };
pub const Infos = [LAYERS][OSCS]Info;

/// The paths of the files loaded, kept beside the engine (off the audio
/// thread: set when a file is loaded, read when a state is written). The
/// one record of what the sample engines hold: the clients are shown it
/// (io/ws_samples.zig), so a preset, a host's state, INIT and undo show as
/// a file loaded by hand does (#644).
pub const PathStore = struct {
    /// Held while an engine's file and its path change together: a command,
    /// a preset, an undo and the host load on threads of their own, and the
    /// hand-over to the audio thread is made for one writer. Before `mutex`.
    loading: std.Thread.Mutex = .{},
    mutex: std.Thread.Mutex = .{},
    paths: Paths = [_][OSCS]Path{[_]Path{.{}} ** OSCS} ** LAYERS,
    infos: Infos = [_][OSCS]Info{[_]Info{.{}} ** OSCS} ** LAYERS,
    /// One more with each change.
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// `path` for the oscillator from now on, and what is known of it;
    /// null: none.
    pub fn set(self: *PathStore, layer: usize, osc: usize, path: ?[]const u8, info: Info) void {
        if (layer >= LAYERS or osc >= OSCS) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const p = &self.paths[layer][osc];
        const new = if (path) |t| (if (t.len > PATH_MAX) "" else t) else "";
        const known: Info = if (new.len == 0) .{} else info;
        if (std.mem.eql(u8, p.text(), new) and std.meta.eql(self.infos[layer][osc], known)) return;
        @memcpy(p.bytes[0..new.len], new);
        p.len = new.len;
        self.infos[layer][osc] = known;
        _ = self.version.fetchAdd(1, .release);
    }

    /// The file at `path` could not be read: named as missing, unless
    /// another was loaded meanwhile.
    pub fn miss(self: *PathStore, layer: usize, osc: usize, path: []const u8) void {
        self.loading.lock();
        defer self.loading.unlock();
        if (self.path_of(layer, osc).len == 0) self.set(layer, osc, path, .{ .missing = true });
    }

    pub fn write_section(self: *PathStore, out: []u8) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return write_paths(&self.paths, out);
    }

    /// A copy of the paths, for a loader that must not hold the lock while
    /// it reads files.
    pub fn snapshot(self: *PathStore) Paths {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.paths;
    }

    /// The paths and what is known of them, of one moment.
    pub fn snapshot_with(self: *PathStore, infos: *Infos) Paths {
        self.mutex.lock();
        defer self.mutex.unlock();
        infos.* = self.infos;
        return self.paths;
    }

    /// The path of one oscillator (empty: none).
    pub fn path_of(self: *PathStore, layer: usize, osc: usize) Path {
        if (layer >= LAYERS or osc >= OSCS) return .{};
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.paths[layer][osc];
    }
};

pub fn write_paths(paths: *const Paths, out: []u8) usize {
    if (out.len < 12) return 0;
    @memcpy(out[0..4], &MAGIC);
    std.mem.writeInt(u16, out[4..6], VERSION, .little);
    var at: usize = 12;
    var count: u16 = 0;
    for (paths, 0..) |row, layer| for (row, 0..) |p, osc| {
        if (p.len == 0) continue;
        if (at + 4 + p.len > out.len) continue;
        out[at] = @intCast(layer);
        out[at + 1] = @intCast(osc);
        std.mem.writeInt(u16, out[at + 2 ..][0..2], @intCast(p.len), .little);
        @memcpy(out[at + 4 ..][0..p.len], p.text());
        at += 4 + p.len;
        count += 1;
    };
    std.mem.writeInt(u32, out[6..10], @intCast(at - 10), .little);
    std.mem.writeInt(u16, out[10..12], count, .little);
    return at;
}

/// The paths in `bytes` (all empty where there is no section); the bytes
/// taken (0 without a section).
pub fn read_paths(bytes: []const u8, out: *Paths) usize {
    out.* = [_][OSCS]Path{[_]Path{.{}} ** OSCS} ** LAYERS;
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], &MAGIC)) return 0;
    const length = std.mem.readInt(u32, bytes[6..10], .little);
    if (10 + @as(usize, length) > bytes.len) return 0;
    const end = 10 + @as(usize, length);
    const count = std.mem.readInt(u16, bytes[10..12], .little);
    var at: usize = 12;
    for (0..count) |_| {
        if (at + 4 > end) break;
        const layer = bytes[at];
        const osc = bytes[at + 1];
        const len = std.mem.readInt(u16, bytes[at + 2 ..][0..2], .little);
        if (at + 4 + len > end) break;
        if (layer < LAYERS and osc < OSCS and len <= PATH_MAX) {
            const p = &out[layer][osc];
            @memcpy(p.bytes[0..len], bytes[at + 4 ..][0..len]);
            p.len = len;
        }
        at += 4 + len;
    }
    return end;
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "sample paths: what is written comes back, the empty ones stay empty, an older state has none (#530)" {
    var store = PathStore{};
    store.set(0, 0, "/a/piano.wav", .{ .frames = 10, .rate = 48_000 });
    store.set(3, 2, "/b/drum loop.wav", .{ .missing = true }); // a missing one is saved as the others
    store.set(1, 1, "/c/gone.wav", .{});
    store.set(1, 1, null, .{});
    // The same once more is no change; another length of the same file is one.
    const version = store.version.load(.acquire);
    store.set(0, 0, "/a/piano.wav", .{ .frames = 10, .rate = 48_000 });
    store.set(1, 1, null, .{ .frames = 3 });
    try testing.expectEqual(version, store.version.load(.acquire));
    store.set(0, 0, "/a/piano.wav", .{ .frames = 12, .rate = 48_000 });
    try testing.expectEqual(version + 1, store.version.load(.acquire));
    var buf: [SECTION_MAX]u8 = undefined;
    const n = store.write_section(&buf);
    var back: Paths = undefined;
    try testing.expectEqual(n, read_paths(buf[0..n], &back));
    try testing.expectEqualStrings("/a/piano.wav", back[0][0].text());
    try testing.expectEqualStrings("/b/drum loop.wav", back[3][2].text());
    try testing.expectEqual(@as(usize, 0), back[1][1].len);
    try testing.expectEqual(@as(usize, 0), back[2][0].len);
    // No section (a state from before): nothing taken, all empty.
    try testing.expectEqual(@as(usize, 0), read_paths("WSSQ....", &back));
    try testing.expectEqual(@as(usize, 0), back[0][0].len);
    // A path too long is not kept.
    const long = [_]u8{'x'} ** (PATH_MAX + 1);
    store.set(2, 0, &long, .{});
    try testing.expectEqual(@as(usize, 0), store.snapshot()[2][0].len);
}
