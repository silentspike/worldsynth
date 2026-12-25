//! clap.render: the host says whether it plays live or renders offline
//! (ext/render.h). Offline a block may take as long as it needs, and one that
//! needs a table waits for it (engine/tables_ready.zig); live it never does.

const std = @import("std");
const clap_plugin = @import("clap_plugin.zig");

pub const CLAP_EXT_RENDER: [*:0]const u8 = "clap.render";
pub const CLAP_RENDER_REALTIME: i32 = 0;
pub const CLAP_RENDER_OFFLINE: i32 = 1;

pub const clap_plugin_render_t = extern struct {
    has_hard_realtime_requirement: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) bool,
    set: *const fn (*const clap_plugin.clap_plugin_t, i32) callconv(.c) bool,
};

pub const ext_render = clap_plugin_render_t{
    .has_hard_realtime_requirement = has_hard_realtime_requirement,
    .set = set,
};

/// No hardware sits behind the plugin: it renders as fast as it is asked to.
fn has_hard_realtime_requirement(_: *const clap_plugin.clap_plugin_t) callconv(.c) bool {
    return false;
}

/// [main-thread] Kept in the plugin too: a host may say it before it
/// activates, and an engine is made anew with each activation.
fn set(plugin: *const clap_plugin.clap_plugin_t, mode: i32) callconv(.c) bool {
    const synth = clap_plugin.get_synth(plugin) orelse return false;
    if (mode != CLAP_RENDER_REALTIME and mode != CLAP_RENDER_OFFLINE) return false;
    synth.renders_offline = mode == CLAP_RENDER_OFFLINE;
    if (synth.engine) |engine| engine.offline.set(synth.renders_offline);
    return true;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;
const param = @import("../engine/param.zig");
const clap_process = @import("clap_process.zig");
const clap_state = @import("clap_state.zig");
const format = @import("../presets/format.zig");
const render = @import("../presets/render.zig");
const Engine = @import("../engine/engine.zig").Engine;
const BLOCK_SIZE = @import("../engine/engine.zig").BLOCK_SIZE;
const host = clap_process.for_test;

const Sound = enum { genome, user_wavetable };
const KEY = 48;

/// A preset whose oscillator 1 reads a table of its own; `brightness` makes
/// one table differ from the next.
fn presetOf(sound: Sound, brightness: f64) ![]u8 {
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    const a = &layers[0];
    switch (sound) {
        .genome => {
            a[@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_GENETIC);
            for (0..param.GENOME_PARTIALS) |n| a[param.GENOME_BASE + n] = if (n % 3 == 0) brightness else 0.1;
        },
        .user_wavetable => {
            a[@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_WAVETABLE);
            a[@intFromEnum(param.ParamID.wt_table)] = 1;
            for (0..param.WT_USER_HARMONICS) |n| a[param.WT_USER_BASE + n] = if (n % 4 == 1) brightness else 0.05;
        },
    }
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "x" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    return format.writeAlloc(testing.allocator, &src);
}

fn newPlugin() !*const clap_plugin.clap_plugin_t {
    const plugin = clap_plugin.plugin_factory.create_plugin.?(&clap_plugin.plugin_factory, host.host, "io.worldsynth.worldsynth") orelse return error.NoPlugin;
    errdefer plugin.destroy.?(plugin);
    try testing.expect(plugin.init.?(plugin));
    return plugin;
}

/// Activated, with the builders beside the audio thread as the shipped
/// plugin has them (the engines of the tests start none).
fn start(plugin: *const clap_plugin.clap_plugin_t) !*Engine {
    try testing.expect(plugin.activate.?(plugin, render.RATE, 1, BLOCK_SIZE));
    const engine = clap_plugin.get_synth(plugin).?.engine.?;
    for (&engine.parts) |*part| {
        try part.user_wavetable.start_worker();
        try part.genome.wavetable.start_worker();
    }
    return engine;
}

fn end(plugin: *const clap_plugin.clap_plugin_t) void {
    plugin.deactivate.?(plugin);
    plugin.destroy.?(plugin);
}

/// `blocks` of one held note from the first block on, as fast as they come;
/// `event` with the block of its number.
const At = struct { block: usize, id: u32, value: f64 };
fn play(plugin: *const clap_plugin.clap_plugin_t, blocks: usize, event: ?At, before: ?*const fn (*Engine, At) void) ![]f32 {
    const out = try testing.allocator.alloc(f32, 2 * blocks * BLOCK_SIZE);
    errdefer testing.allocator.free(out);
    const on = host.note(0, clap_process.CLAP_EVENT_NOTE_ON, KEY, @as(f64, render.VELOCITY) / 127.0);
    for (0..blocks) |b| {
        var ctx: host.Ctx = .{};
        var headers: [2]*const clap_process.clap_event_header_t = undefined;
        var n: usize = 0;
        if (b == 0) {
            headers[n] = &on.header;
            n += 1;
        }
        const moved = if (event) |e| host.value(0, e.id, e.value) else undefined;
        if (event) |e| if (e.block == b) {
            headers[n] = &moved.header;
            n += 1;
        };
        if (event) |e| if (e.block + 1 == b) {
            if (before) |first| first(clap_plugin.get_synth(plugin).?.engine.?, e);
        };
        var list = host.Events{ .headers = headers[0..n] };
        ctx.init(&list);
        _ = plugin.process.?(plugin, @ptrCast(&ctx.process));
        @memcpy(out[2 * b * BLOCK_SIZE ..][0..BLOCK_SIZE], &ctx.out_l);
        @memcpy(out[(2 * b + 1) * BLOCK_SIZE ..][0..BLOCK_SIZE], &ctx.out_r);
    }
    return out;
}

fn largest(x: []const f32) f32 {
    var m: f32 = 0.0;
    for (x) |v| m = @max(m, @abs(v));
    return m;
}

fn largestDifference(a: []const f32, b: []const f32) f32 {
    var m: f32 = 0.0;
    for (a, b) |x, y| m = @max(m, @abs(x - y));
    return m;
}

test "clap render: a preset loaded and played at once is the renderer's, bit for bit, with a genome and with the user's wavetable" {
    const blocks = 40;
    const notes = [_]render.Note{.{ .key = KEY, .on_s = 0.0, .off_s = 10.0 }};
    const score = render.Score{ .notes = &notes, .length_s = @as(f64, blocks * BLOCK_SIZE) / render.RATE, .output_stage = false };
    for ([_]Sound{ .genome, .user_wavetable }) |sound| {
        const text = try presetOf(sound, 0.8);
        defer testing.allocator.free(text);
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, text, &report);
        defer doc.deinit();
        var take = try render.render(testing.allocator, doc, score);
        defer take.deinit(testing.allocator);
        try testing.expect(largest(take.left) > 0.01);

        // Into a running plugin, and into one that is activated afterwards.
        for ([_]bool{ true, false }) |running| {
            const plugin = try newPlugin();
            defer end(plugin);
            const synth = clap_plugin.get_synth(plugin).?;
            if (running) _ = try start(plugin);
            try testing.expect(clap_state.load_into_plugin(synth, text, &.{}, &report));
            if (!running) _ = try start(plugin);
            const out = try play(plugin, blocks, null, null);
            defer testing.allocator.free(out);
            var off: f32 = 0.0;
            for (0..blocks) |b| {
                off = @max(off, largestDifference(out[2 * b * BLOCK_SIZE ..][0..BLOCK_SIZE], take.left[b * BLOCK_SIZE ..][0..BLOCK_SIZE]));
                off = @max(off, largestDifference(out[(2 * b + 1) * BLOCK_SIZE ..][0..BLOCK_SIZE], take.right[b * BLOCK_SIZE ..][0..BLOCK_SIZE]));
            }
            std.debug.print("\n  {s}, loaded {s}: largest difference to the renderer {d:.6}\n", .{ @tagName(sound), if (running) "while active" else "before activate", off });
            try testing.expectEqual(@as(f32, 0.0), off);
        }
    }
}

test "clap render: offline a block waits for the table of a gene that moves, live it does not" {
    const blocks = 40;
    const gene = At{ .block = 10, .id = @intCast(param.GENOME_BASE + 5), .value = 1.0 };
    const text = try presetOf(.genome, 0.8);
    defer testing.allocator.free(text);
    // What it has to be: the table there when the block begins that asks for
    // it, the one after the event (the parameters are published once a call).
    const ready = struct {
        fn before(engine: *Engine, e: At) void {
            const part = engine.part_at(0);
            var genes = part.genome.genes;
            genes.partials[e.id - param.GENOME_BASE] = @floatCast(e.value);
            const count = part.genome.wavetable.prepare(&.{ .genes = genes });
            while (!part.genome.wavetable.prepared(count)) std.Thread.sleep(std.time.ns_per_ms);
        }
    };
    var takes: [3][]f32 = undefined;
    var made: usize = 0;
    defer for (takes[0..made]) |t| testing.allocator.free(t);
    for (&takes, 0..) |*take, i| {
        const plugin = try newPlugin();
        defer end(plugin);
        // Said before the engine is there: it holds for the one made afterwards.
        if (i == 1) try testing.expect(ext_render.set(plugin, CLAP_RENDER_OFFLINE));
        _ = try start(plugin);
        var report = format.Report{};
        try testing.expect(clap_state.load_into_plugin(clap_plugin.get_synth(plugin).?, text, &.{}, &report));
        take.* = try play(plugin, blocks, gene, if (i == 0) ready.before else null);
        made += 1;
    }
    const from = 2 * gene.block * BLOCK_SIZE;
    std.debug.print("\n  a gene moved in block {d}: offline {d:.6} from what it has to be, live {d:.6}\n", .{ gene.block, largestDifference(takes[0], takes[1]), largestDifference(takes[0], takes[2]) });
    try testing.expectEqual(@as(f32, 0.0), largestDifference(takes[0], takes[1]));
    try testing.expectEqual(@as(f32, 0.0), largestDifference(takes[0][0..from], takes[2][0..from]));
    try testing.expect(largestDifference(takes[0][from..], takes[2][from..]) > 0.001);
}

test "clap render: a table that never comes is waited for once, up to a limit, reported, and the sound goes on" {
    const plugin = try newPlugin();
    defer end(plugin);
    try testing.expect(plugin.activate.?(plugin, render.RATE, 1, BLOCK_SIZE)); // no builder runs
    const synth = clap_plugin.get_synth(plugin).?;
    const engine = synth.engine.?;
    const text = try presetOf(.genome, 0.8);
    defer testing.allocator.free(text);
    var report = format.Report{};
    try testing.expect(clap_state.load_into_plugin(synth, text, &.{}, &report));
    try testing.expect(!ext_render.set(plugin, 7));
    try testing.expect(ext_render.set(plugin, CLAP_RENDER_OFFLINE));
    try testing.expect(engine.offline.waits());
    const limit = 500 * std.time.ns_per_ms;
    engine.offline.test_limit_ns = limit;
    var timer = try std.time.Timer.start();
    const out = try play(plugin, 30, .{ .block = 10, .id = @intCast(param.GENOME_BASE + 5), .value = 1.0 }, null);
    const first = timer.lap();
    defer testing.allocator.free(out);
    // The next blocks ask for yet another table, and do not wait for it.
    const later = try play(plugin, 30, .{ .block = 2, .id = @intCast(param.GENOME_BASE + 6), .value = 1.0 }, null);
    const after = timer.read();
    defer testing.allocator.free(later);
    std.debug.print("\n  a table that never comes, limit {d} ms: 30 blocks {d} ms, the next 30 {d} ms\n", .{ limit / std.time.ns_per_ms, first / std.time.ns_per_ms, after / std.time.ns_per_ms });
    try testing.expect(first >= limit);
    // Twenty blocks that each waited would take twenty limits. A single
    // second wait would be reported a second time (below).
    try testing.expect(first < 10 * limit);
    try testing.expect(after < 10 * limit);
    try testing.expect(engine.part_at(0).genome.waits());
    try testing.expect(!engine.offline.waits());
    const said = synth.audio_errors.pop() orelse return error.NothingReported;
    try testing.expectEqual(.worker_timeout, said.code);
    try testing.expect(synth.audio_errors.pop() == null);
    try testing.expect(largest(out[2 * 25 * BLOCK_SIZE ..]) > 0.01);
    try testing.expect(largest(later) > 0.01);
    // The host sets its mode anew: blocks wait again.
    try testing.expect(ext_render.set(plugin, CLAP_RENDER_OFFLINE));
    try testing.expect(engine.offline.waits());
    try testing.expect(ext_render.set(plugin, CLAP_RENDER_REALTIME));
    try testing.expect(!engine.offline.waits());
}

test "clap render: sounds loaded one after the other while the host plays never write the table that is read" {
    const plugin = try newPlugin();
    defer end(plugin);
    const engine = try start(plugin);
    const synth = clap_plugin.get_synth(plugin).?;
    const Loader = struct {
        synth: *clap_plugin.SynthPlugin,
        texts: [6][]u8,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        loaded: usize = 0,

        fn run(self: *@This()) void {
            var report = format.Report{};
            for (self.texts) |t| {
                if (clap_state.load_into_plugin(self.synth, t, &.{}, &report)) self.loaded += 1;
            }
            self.done.store(true, .release);
        }
    };
    var loader = Loader{ .synth = synth, .texts = undefined };
    for (&loader.texts, 0..) |*t, i| t.* = try presetOf(.genome, 0.3 + 0.1 * @as(f64, @floatFromInt(i)));
    defer for (loader.texts) |t| testing.allocator.free(t);
    const part = engine.part_at(0);
    const sum = struct {
        fn of(table: anytype) f64 {
            var s: f64 = 0.0;
            for ([_]f32{ 0.0, 0.5, 1.0 }) |position| for (0..64) |i| {
                s += table.lookup_sample(@as(f32, @floatFromInt(i)) / 64.0, 1e-3, position, 1.0);
            };
            return s;
        }
    };
    const thread = try std.Thread.spawn(.{}, Loader.run, .{&loader});
    var written: usize = 0;
    var blocks: usize = 0;
    while (!loader.done.load(.acquire) or blocks < 20) : (blocks += 1) {
        const out = try play(plugin, 1, null, null);
        testing.allocator.free(out);
        const read = part.genome.now;
        const was = sum.of(read);
        // The block's time: the builder works meanwhile.
        std.Thread.sleep(std.time.ns_per_ms);
        if (sum.of(read) != was) written += 1;
    }
    thread.join();
    std.debug.print("\n  {d} sounds loaded in {d} blocks, a table written while it was read: {d}\n", .{ loader.loaded, blocks, written });
    try testing.expectEqual(loader.texts.len, loader.loaded);
    try testing.expectEqual(@as(usize, 0), written);
}

test "clap render: offline, a sound prepared while a block asks for another table: the block still gets its own" {
    const plugin = try newPlugin();
    defer end(plugin);
    try testing.expect(ext_render.set(plugin, CLAP_RENDER_OFFLINE));
    const engine = try start(plugin);
    const text = try presetOf(.genome, 0.8);
    defer testing.allocator.free(text);
    var report = format.Report{};
    try testing.expect(clap_state.load_into_plugin(clap_plugin.get_synth(plugin).?, text, &.{}, &report));
    const part = engine.part_at(0);
    testing.allocator.free(try play(plugin, 2, null, null));
    for (0..6) |i| {
        // A gene moves; the block after the next publish asks for it.
        testing.allocator.free(try play(plugin, 1, .{ .block = 0, .id = @intCast(param.GENOME_BASE + 5), .value = 0.1 + 0.1 * @as(f64, @floatFromInt(i)) }, null));
        // The builder finds both requests when it wakes, the block's and this one.
        var other = part.genome.genes;
        other.partials[9] = 0.05 * @as(f32, @floatFromInt(i + 1));
        _ = part.genome.wavetable.prepare(&.{ .genes = other });
        // Out of the blend first: while one runs no table is waited for.
        testing.allocator.free(try play(plugin, 12, null, null));
        try testing.expect(engine.offline.waits());
        try testing.expect(!part.genome.waits());
    }
    try testing.expect(clap_plugin.get_synth(plugin).?.audio_errors.pop() == null);
}
