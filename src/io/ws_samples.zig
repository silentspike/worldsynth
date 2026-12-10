const std = @import("std");
const sample_paths = @import("../engine/sample_paths.zig");
const sample_slots = @import("../engine/sample_slots.zig");

// ── The files of the sample engines over the WebSocket ──
// Commands:
//   {"cmd":"sample_file","layer":0,"osc":0,"path":"/abs/piano.wav"}
//       the file for the sample engine of oscillator `osc` (0 to 2) of
//       `layer` (A when not given), WAV of 16 or 24-bit PCM or 32-bit
//       float at any rate; "path":"off" or none empties it. Answered with
//       {"ok":true,"action":"sample_file","layer":0,"osc":0,
//        "name":"piano.wav","path":"/abs/piano.wav","frames":N,"rate":R}
//       (emptied: "action":"sample_file off", without name to rate).
//       One step of the history.
//   {"cmd":"sample_state"}     what they hold, to the asker
// Every client is sent `sample_state` when a file changes, whatever
// changed it (a command, a preset, INIT, undo, the host's project):
//   {"type":"sample_state","files":[{"layer":0,"osc":0,"name":"piano.wav",
//    "path":"/abs/piano.wav","frames":N,"rate":R,"missing":false},…]}
// without the oscillators that hold none. "missing": the file could not be
// read; its oscillator is silent and the sound keeps naming it.

/// How the server reaches the sample engines without knowing the engine.
pub const Loader = struct {
    ctx: *anyopaque,
    /// `path` for the oscillator, null to empty it; what was loaded or why not.
    load: *const fn (ctx: *anyopaque, layer: usize, osc: usize, path: ?[]const u8) anyerror!Info,
    /// The same for a path a step of the history or INIT puts back (empty: none).
    restore: *const fn (ctx: *anyopaque, layer: usize, osc: usize, path: []const u8) void,
    /// What they hold.
    paths: *sample_paths.PathStore,

    /// The loader of `eng` (an `Engine`: `set_sample_file`, `sample_paths`).
    pub fn of(eng: anytype) Loader {
        const E = @TypeOf(eng);
        const way = struct {
            fn load(ctx: *anyopaque, layer: usize, osc: usize, path: ?[]const u8) anyerror!Info {
                const e: E = @ptrCast(@alignCast(ctx));
                const got = try e.set_sample_file(layer, osc, path);
                return .{ .frames = got.frames, .rate = got.rate };
            }
            fn restore(ctx: *anyopaque, layer: usize, osc: usize, path: []const u8) void {
                const e: E = @ptrCast(@alignCast(ctx));
                sample_slots.restore(e, layer, osc, path);
            }
        };
        return .{ .ctx = eng, .load = way.load, .restore = way.restore, .paths = &eng.sample_paths };
    }
};
pub const Info = struct { frames: usize, rate: u32 };

/// The room of a `sample_state`: every path at its longest, each byte
/// escaped, twice (the name is the end of the path).
pub const STATE_ROOM: usize = 64 + sample_paths.LAYERS * sample_paths.OSCS * (128 + 2 * 6 * sample_paths.PATH_MAX);

/// `sample_state` of what `store` holds; empty when `buf` is too small.
pub fn format_state(store: *sample_paths.PathStore, buf: []u8) []const u8 {
    var infos: sample_paths.Infos = undefined;
    const paths = store.snapshot_with(&infos);
    var w = std.Io.Writer.fixed(buf);
    write_state(&w, &paths, &infos) catch return "";
    return w.buffered();
}

fn write_state(w: *std.Io.Writer, paths: *const sample_paths.Paths, infos: *const sample_paths.Infos) !void {
    try w.writeAll("{\"type\":\"sample_state\",\"files\":[");
    var first = true;
    for (paths, infos, 0..) |*row, *known, layer| for (row, known, 0..) |*p, info, osc| {
        if (p.len == 0) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{{\"layer\":{d},\"osc\":{d},\"name\":{f},\"path\":{f},\"frames\":{d},\"rate\":{d},\"missing\":{}}}", .{
            layer, osc, std.json.fmt(std.fs.path.basename(p.text()), .{}), std.json.fmt(p.text(), .{}), info.frames, info.rate, info.missing,
        });
    };
    try w.writeAll("]}");
}

/// Tells the clients when what the sample engines hold changed (the
/// metering thread's, as the tuning's pusher is).
pub const Pusher = struct {
    sent: u32 = std.math.maxInt(u32),

    pub fn tick(self: *Pusher, store: *sample_paths.PathStore, ctx: anytype, send: *const fn (@TypeOf(ctx), []const u8) void) void {
        const version = store.version.load(.acquire);
        if (version == self.sent) return;
        const buf = std.heap.page_allocator.alloc(u8, STATE_ROOM) catch return;
        defer std.heap.page_allocator.free(buf);
        const text = format_state(store, buf);
        if (text.len == 0) return;
        self.sent = version;
        send(ctx, text);
    }
};

/// The file a `sample_file` names; null empties the oscillator.
pub fn wanted(path: ?[]const u8) ?[]const u8 {
    const p = path orelse return null;
    return if (std.mem.eql(u8, p, "off")) null else p;
}

/// `sample_file`: the reply in `buf`.
pub fn command(loader: ?Loader, layer_asked: ?u32, osc_asked: ?u32, path_asked: ?[]const u8, buf: []u8) usize {
    const l = loader orelse return write_error(buf, "sample_file: this engine has no sample engine");
    const layer: usize = layer_asked orelse 0;
    const osc: usize = osc_asked orelse return write_error(buf, "sample_file requires 'osc' (0 to 2)");
    const path = wanted(path_asked);
    // Longer than a state keeps: it would sound now and be gone after a save.
    if (path) |p| if (p.len > sample_paths.PATH_MAX) return write_error(buf, "sample_file: the path is longer than 1024 bytes");
    const info = l.load(l.ctx, layer, osc, path) catch |err| return write_error(buf, switch (err) {
        error.OutOfRange => "sample_file: 'layer' is 0 to 3 and 'osc' 0 to 2",
        error.FileNotFound => "sample_file: no such file",
        error.UnsupportedFormat => "sample_file: only 16 or 24-bit PCM or 32-bit float WAV",
        error.NotWave => "sample_file: not a WAV file",
        error.Empty => "sample_file: the file holds no samples",
        error.OutOfMemory => "sample_file: out of memory",
        else => "sample_file: the file could not be read",
    });
    const text = if (path) |p|
        std.fmt.bufPrint(buf, "{{\"ok\":true,\"action\":\"sample_file\",\"layer\":{d},\"osc\":{d},\"name\":{f},\"path\":{f},\"frames\":{d},\"rate\":{d}}}", .{ layer, osc, std.json.fmt(std.fs.path.basename(p), .{}), std.json.fmt(p, .{}), info.frames, info.rate }) catch return 0
    else
        std.fmt.bufPrint(buf, "{{\"ok\":true,\"action\":\"sample_file off\",\"layer\":{d},\"osc\":{d}}}", .{ layer, osc }) catch return 0;
    return text.len;
}

fn write_error(buf: []u8, text: []const u8) usize {
    const out = std.fmt.bufPrint(buf, "{{\"ok\":false,\"error\":\"{s}\"}}", .{text}) catch return 0;
    return out.len;
}

// ── Tests ─────────────────────────────────────────────────────────────

test "sample state: what the sample engines hold, for every client, without the empty ones" {
    var store = sample_paths.PathStore{};
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("{\"type\":\"sample_state\",\"files\":[]}", format_state(&store, &buf));
    store.set(1, 2, "/x/y/piano \"a\".wav", .{ .frames = 96_000, .rate = 48_000 });
    store.set(3, 0, "/gone.wav", .{ .missing = true });
    try std.testing.expectEqualStrings("{\"type\":\"sample_state\",\"files\":[" ++
        "{\"layer\":1,\"osc\":2,\"name\":\"piano \\\"a\\\".wav\",\"path\":\"/x/y/piano \\\"a\\\".wav\",\"frames\":96000,\"rate\":48000,\"missing\":false}," ++
        "{\"layer\":3,\"osc\":0,\"name\":\"gone.wav\",\"path\":\"/gone.wav\",\"frames\":0,\"rate\":0,\"missing\":true}]}", format_state(&store, &buf));
    store.set(1, 2, null, .{});
    store.set(3, 0, null, .{});
    try std.testing.expectEqualStrings("{\"type\":\"sample_state\",\"files\":[]}", format_state(&store, &buf));
    // The room holds every path at its longest, each byte one that is escaped.
    const worst = [_]u8{1} ** sample_paths.PATH_MAX;
    for (0..sample_paths.LAYERS) |l| for (0..sample_paths.OSCS) |o| store.set(l, o, &worst, .{ .frames = std.math.maxInt(usize), .rate = std.math.maxInt(u32), .missing = false });
    const room = try std.testing.allocator.alloc(u8, STATE_ROOM);
    defer std.testing.allocator.free(room);
    const text = format_state(&store, room);
    try std.testing.expect(text.len > 12 * 12 * sample_paths.PATH_MAX and std.mem.endsWith(u8, text, "]}"));
}

test "sample_file: refused without an engine, without 'osc' and with a path no state keeps" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"sample_file: this engine has no sample engine\"}", buf[0..command(null, 0, 0, "x", &buf)]);
    const none = struct {
        fn load(_: *anyopaque, _: usize, _: usize, _: ?[]const u8) anyerror!Info {
            return .{ .frames = 1, .rate = 1 };
        }
        fn restore(_: *anyopaque, _: usize, _: usize, _: []const u8) void {}
    };
    var store = sample_paths.PathStore{};
    const l = Loader{ .ctx = &store, .load = none.load, .restore = none.restore, .paths = &store };
    try std.testing.expect(std.mem.indexOf(u8, buf[0..command(l, 0, null, "x", &buf)], "requires 'osc'") != null);
    const long = "/" ++ [_]u8{'x'} ** sample_paths.PATH_MAX;
    try std.testing.expect(std.mem.indexOf(u8, buf[0..command(l, 0, 0, long, &buf)], "longer than 1024 bytes") != null);
}
