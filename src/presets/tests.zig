//! Presets through a real engine (#184): an older file, its version-2
//! form and a save of that sound play the same notes to the same samples,
//! and every one of those takes sounds (two silent takes are always equal).

const std = @import("std");
const param = @import("../engine/param.zig");
const engine_zig = @import("../engine/engine.zig");
const support = @import("../engine/tests/support.zig");
const flatbuf = @import("../io/flatbuf.zig");
const clap_state = @import("../io/clap_state.zig");
const preset_library = @import("../io/preset_library.zig");
const format = @import("format.zig");
const convert = @import("convert.zig");
const render = @import("render.zig");
const character = @import("character.zig");
const check = @import("check.zig");
const sample_names = @import("sample_names.zig");
const state_tail = @import("../engine/state_tail.zig");
const microtuning = @import("../engine/microtuning.zig");

const Engine = engine_zig.Engine;
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const testing = std.testing;

// The standalone's tail (main.zig): the whole of it, through state_tail.
fn writeTail(ctx: *anyopaque, out: []u8) usize {
    return state_tail.write(@ptrCast(@alignCast(ctx)), out);
}

fn readTail(ctx: *anyopaque, bytes: []const u8) void {
    state_tail.read(@ptrCast(@alignCast(ctx)), bytes);
}

fn hostOf(eng: *Engine) preset_library.Host {
    return .{
        .states = eng.layer_states(),
        .managers = eng.layer_scene_managers(),
        .ctx = eng,
        .tail = .{ .ctx = eng, .write = writeTail, .read = readTail },
    };
}

const FRAMES = 44100 / 2;

/// A chord struck, held for most of the take and let go: what a preset sounds like.
fn play(eng: *Engine, out: []f32) void {
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    // Two blocks for the parameters to be taken.
    for (0..2) |_| eng.process(&left, &right, BLOCK_SIZE);
    for ([_]u8{ 48, 55, 64 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    var at: usize = 0;
    var released = false;
    while (at < out.len) : (at += BLOCK_SIZE) {
        if (!released and at >= out.len * 3 / 4) {
            for ([_]u8{ 48, 55, 64 }) |key| eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
            released = true;
        }
        eng.process(&left, &right, BLOCK_SIZE);
        const n = @min(BLOCK_SIZE, out.len - at);
        for (0..n) |i| out[at + i] = 0.5 * (left[i] + right[i]);
    }
}

/// The bytes into a fresh engine through a library, then the take.
fn takeOf(tmp: *testing.TmpDir, bytes: []const u8, out: []f32) !void {
    const eng = try support.create_test_engine();
    defer support.destroy_test_engine(eng);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &path_buf);
    const library = try preset_library.PresetLibrary.init(testing.allocator, hostOf(eng), dir);
    defer library.deinit();
    try library.apply(bytes);
    try testing.expectEqual(@as(usize, 0), library.last_report.count);
    play(eng, out);
}

fn rmsDb(samples: []const f32) f64 {
    const rms = support.rms_of(samples);
    return 20.0 * std.math.log10(@max(rms, 1e-12));
}

/// A take is a sound: well above silence, no sample that is no number.
fn expectSound(samples: []const f32) !void {
    for (samples) |s| try testing.expect(std.math.isFinite(s));
    const db = rmsDb(samples);
    if (db < -40.0) {
        std.debug.print("take at {d:.1} dB RMS: silent\n", .{db});
        return error.TestUnexpectedResult;
    }
}

/// A sound of the engine as the bytes of a CLAP state, set up on `eng`.
fn stateOf(eng: *Engine, out: *[clap_state.STATE_SIZE]u8) []const u8 {
    const h = hostOf(eng);
    return clap_state.encode_state(h.states, h.managers, h.tail, out).?;
}

test "presets: an older .wsp (a state), its upgrade and a save of the upgrade play the same samples, and each sounds (#184)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The sound: FM on oscillator 1, a filter that moves, a second layer on.
    const maker = try support.create_test_engine();
    defer support.destroy_test_engine(maker);
    maker.param_state.set_param(.osc1_engine, param.OSC_ENGINE_FM);
    maker.param_state.set_param(.filter_cutoff, 2400);
    maker.param_state.set_param(.filter_resonance, 0.3);
    maker.param_state.set_param(.env_attack, 0.005);
    maker.param_state.set_param(.env_release, 0.2);
    const b = maker.layer_state(1);
    b.set_param(.layer_on, 1);
    b.set_param(.osc1_engine, 2); // square
    b.set_param(.osc1_octave, -1);
    var state_buf: [clap_state.STATE_SIZE]u8 = undefined;
    const old = stateOf(maker, &state_buf);

    const upgraded = (try convert.upgradeBytes(testing.allocator, old, .{ .name = "Old FM" })).?;
    defer testing.allocator.free(upgraded);
    try testing.expect(format.looksLikeJson(upgraded));

    const take_old = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_old);
    const take_new = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_new);
    try takeOf(&tmp, old, take_old);
    try takeOf(&tmp, upgraded, take_new);
    try expectSound(take_old);
    try expectSound(take_new);
    try testing.expectEqualSlices(f32, take_old, take_new);

    // Load the upgrade, save it through the library, load that: the same samples.
    const eng = try support.create_test_engine();
    defer support.destroy_test_engine(eng);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &path_buf);
    const library = try preset_library.PresetLibrary.init(testing.allocator, hostOf(eng), dir);
    defer library.deinit();
    try library.apply(upgraded);
    try library.saveWith("Resaved", .{ .category = "bass" });
    const resaved = try tmp.dir.readFileAlloc(testing.allocator, "Resaved.wsp", preset_library.FILE_MAX);
    defer testing.allocator.free(resaved);
    const take_resaved = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_resaved);
    try takeOf(&tmp, resaved, take_resaved);
    try expectSound(take_resaved);
    try testing.expectEqualSlices(f32, take_old, take_resaved);
    std.debug.print("\n[#184] old .wsp, upgrade, resave: same samples at {d:.1} dB RMS\n", .{rmsDb(take_old)});
}

test "presets: an older .fb (the FlatBuffers part alone) upgrades to the same sound, and it sounds (#184)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // An .fb as the init presets of WP-142 are: the preset part, nothing after it.
    var preset = flatbuf.PresetSchema.init();
    preset.layers[0].engine_type = 1; // saw
    preset.layers[0].volume = 0.8;
    preset.layers[0].filter_type = 0;
    preset.layers[0].filter_params[0] = 3000;
    preset.layers[0].filter_params[1] = 0.2;
    preset.layers[0].amp_envelope = .{ .attack_s = 0.01, .decay_s = 0.3, .sustain = 0.6, .release_s = 0.2 };
    var fb_buf: [flatbuf.SERIALIZED_SIZE]u8 = undefined;
    const fb = try flatbuf.serialize(&preset, &fb_buf);

    const upgraded = (try convert.upgradeBytes(testing.allocator, fb, .{ .name = "Init Saw", .category = "init" })).?;
    defer testing.allocator.free(upgraded);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, upgraded, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(f64, 3000), doc.layers[0].values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try testing.expectApproxEqAbs(@as(f64, 0.8), doc.layers[0].values[@intFromEnum(param.ParamID.osc1_level)], 1e-6);

    const take_old = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_old);
    const take_new = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_new);
    try takeOf(&tmp, fb, take_old);
    try takeOf(&tmp, upgraded, take_new);
    try expectSound(take_old);
    try expectSound(take_new);
    try testing.expectEqualSlices(f32, take_old, take_new);
    std.debug.print("\n[#184] old .fb and its upgrade: same samples at {d:.1} dB RMS\n", .{rmsDb(take_old)});
}

test "presets: two different presets play different samples (the comparison above can fail)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const maker = try support.create_test_engine();
    defer support.destroy_test_engine(maker);
    var buf_a: [clap_state.STATE_SIZE]u8 = undefined;
    const a = stateOf(maker, &buf_a);
    var a_copy: [clap_state.STATE_SIZE]u8 = undefined;
    @memcpy(a_copy[0..a.len], a);
    maker.param_state.set_param(.filter_cutoff, 600);
    var buf_b: [clap_state.STATE_SIZE]u8 = undefined;
    const b = stateOf(maker, &buf_b);
    const take_a = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_a);
    const take_b = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_b);
    try takeOf(&tmp, a_copy[0..a.len], take_a);
    try takeOf(&tmp, b, take_b);
    try expectSound(take_a);
    try expectSound(take_b);
    try testing.expect(!std.mem.eql(f32, take_a, take_b));
}

test "presets: the offline renderer plays a preset the same twice, it sounds, and its check passes the defaults' saw (#189)" {
    // The defaults as a version-2 preset.
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Init" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();

    var first = try render.render(testing.allocator, doc, render.scoreOf(.chord));
    defer first.deinit(testing.allocator);
    var second = try render.render(testing.allocator, doc, render.scoreOf(.chord));
    defer second.deinit(testing.allocator);
    try expectSound(first.left);
    try expectSound(second.left);
    try testing.expectEqualSlices(f32, first.left, second.left);
    try testing.expectEqualSlices(f32, first.right, second.right);
    try testing.expectEqual(@as(u64, 0), first.sanitized);

    const a = try check.analyse(testing.allocator, first.left, first.right, first.rate, first.sanitized);
    var verdict = check.Verdict{};
    check.judgeTake(&a, .{}, &verdict);
    std.debug.print("\n[#189] defaults, chord: {d:.1} LUFS, {d:.2} dBTP, tail {d:.1} dBFS, {d} findings\n", .{ a.loudness.integrated, a.loudness.true_peak, a.tail_db, verdict.count });
    for (verdict.list()) |f| std.debug.print("  {s} {s}: {s}\n", .{ @tagName(f.severity), f.code, f.text() });
    try testing.expect(std.math.isFinite(a.loudness.integrated));
}

test "presets: a take with samples that were no number has no character" {
    var take = render.Take{
        .left = try testing.allocator.alloc(f32, render.RATE),
        .right = try testing.allocator.alloc(f32, render.RATE),
        .release_frame = render.RATE,
    };
    defer take.deinit(testing.allocator);
    for (take.left, take.right, 0..) |*l, *r, i| {
        l.* = @sin(@as(f32, @floatFromInt(i)) * 0.03);
        r.* = l.*;
    }
    const whole = try take.character(testing.allocator);
    try testing.expectApproxEqAbs(@as(f64, 1.0), whole.correlation, 1e-6);
    // The engine set one sample to zero: what is left measures well, and is not the sound.
    take.left[1000] = 0;
    take.sanitized = 1;
    try testing.expectError(error.NotANumber, take.character(testing.allocator));
}

test "presets: a phrase moves to another key and not off the keyboard" {
    const moved = try render.scoreOf(.chord).from(62);
    for (moved.notes, [_]u8{ 62, 66, 69, 73 }) |n, key| try testing.expectEqual(key, moved.keyOf(n));
    try testing.expectEqual(@as(u8, 48), render.scoreOf(.note).keyOf(render.scoreOf(.note).notes[0]));
    try testing.expectError(error.OffTheKeyboard, render.scoreOf(.chord).from(120));
    try testing.expectError(error.OffTheKeyboard, render.scoreOf(.bass).from(4));
}

test "presets: a sound that stands still does not move on the long note, though its chord beats" {
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    // A saw (the default is a sine, one partial that beats with nothing), and
    // open, so that the high partials that beat fastest are heard.
    layers[0][@intFromEnum(param.ParamID.osc1_engine)] = 1;
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 20000;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Still" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();

    var moves: [2]f64 = undefined;
    for (&moves, [_]render.Phrase{ .sustain, .long }) |*m, phrase| {
        var take = try render.render(testing.allocator, doc, render.scoreOf(phrase));
        defer take.deinit(testing.allocator);
        try expectSound(take.left[0..take.release_frame]);
        const c = try character.measure(testing.allocator, take.left, take.right, take.rate, take.release_frame);
        try testing.expect(c.hold_s > 4.5);
        m.* = c.movement_hold.?;
    }
    std.debug.print("\na saw that stands still: movement {d:.4} on one note of five seconds, {d:.4} on the chord\n", .{ moves[0], moves[1] });
    // Two movements closer than 0.02 are one to the gate (bank_gate.py).
    try testing.expect(moves[0] < 0.02);
    try testing.expect(moves[1] > moves[0] + 0.02);
}

/// A preset of the defaults with the values `set` on layer A.
fn presetWith(set: []const struct { param.ParamID, f64 }) !*format.Document {
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    for (set) |s| layers[0][@intFromEnum(s[0])] = s[1];
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Set" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    errdefer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);
    return doc;
}

test "presets: a seed is one take of an engine that has played before, another seed another take" {
    // A saw whose phase is drawn at every strike (phase mode 1).
    const doc = try presetWith(&.{ .{ .osc1_engine, 1 }, .{ .osc1_phase_mode, 1 } });
    defer doc.deinit();
    var takes: [4]render.Take = undefined;
    var made: usize = 0;
    defer for (takes[0..made]) |*t| t.deinit(testing.allocator);
    for ([_]u32{ 1, 1, 2, 0 }, &takes) |seed, *take| {
        var score = render.scoreOf(.note);
        score.seed = seed;
        take.* = try render.render(testing.allocator, doc, score);
        made += 1;
        try expectSound(take.left[0..take.release_frame]);
    }
    try testing.expectEqualSlices(f32, takes[0].left, takes[1].left);
    try testing.expect(!std.mem.eql(f32, takes[0].left, takes[2].left));
    try testing.expect(!std.mem.eql(f32, takes[0].left, takes[3].left));
}

test "presets: without the output stage a take is what the plugin hands its host, above full scale too" {
    // Eight notes of a saw at the highest master volume: far above full
    // scale. The standalone's limiter holds it, the plugin's default does not.
    const doc = try presetWith(&.{ .{ .osc1_engine, 1 }, .{ .filter_cutoff, 20000 }, .{ .master_volume, param.spec(.master_volume).max } });
    defer doc.deinit();
    var peaks: [2]f32 = undefined;
    for (&peaks, [_]bool{ true, false }) |*peak, stage| {
        var score = render.scoreOf(.full);
        score.output_stage = stage;
        var take = try render.render(testing.allocator, doc, score);
        defer take.deinit(testing.allocator);
        try expectSound(take.left[0..take.release_frame]);
        peak.* = 0.0;
        for (take.left, take.right) |l, r| peak.* = @max(peak.*, @max(@abs(l), @abs(r)));
    }
    std.debug.print("\npeak of a loud chord: {d:.3} through the output stage, {d:.3} without\n", .{ peaks[0], peaks[1] });
    try testing.expect(peaks[0] <= 1.0);
    try testing.expect(peaks[1] > 1.0);
}

test "presets: in a roll one voice starts again from where it is, and every strike is heard" {
    // A drum of one voice: a strike comes while the last one still sounds.
    // Its envelope goes up from there, so no step in the wave is larger than
    // the wave's own; a voice begun anew would drop to zero first.
    const doc = try presetWith(&.{ .{ .osc1_engine, 0 }, .{ .voice_mode, 1 }, .{ .filter_cutoff, 20000 }, .{ .env_attack, 0.002 }, .{ .env_decay, 0.3 }, .{ .env_sustain, 0.0 }, .{ .env_release, 0.3 } });
    defer doc.deinit();
    const score = render.scoreOf(.roll);
    try testing.expectEqual(@as(usize, 9), score.notes.len);
    var take = try render.render(testing.allocator, doc, score);
    defer take.deinit(testing.allocator);
    const RATE: f64 = render.RATE;
    var peak: f32 = 0.0;
    var step: f32 = 0.0;
    for (take.left[1..], take.left[0 .. take.left.len - 1]) |b, a| {
        peak = @max(peak, @abs(b));
        step = @max(step, @abs(b - a));
    }
    // C3 is a sine of 130.8 Hz: from one sample to the next 2 pi f / rate of its peak.
    const own: f32 = @floatCast(2.0 * std.math.pi * 130.81 / RATE);
    try testing.expect(step < 1.5 * own * peak);
    for (score.notes) |n| {
        const from: usize = @intFromFloat(n.on_s * RATE);
        var before: f32 = 0.0;
        var after: f32 = 0.0;
        for (take.left[from - 350 .. from]) |x| before = @max(before, @abs(x));
        for (take.left[from .. from + 700]) |x| after = @max(after, @abs(x));
        try testing.expect(after > before and after > 0.8 * peak);
    }
}

test "presets: a genetic preset plays its genome from the first block of the take" {
    // The take ran faster than time, and the engine's workers built the
    // tables beside it: its first notes played the table that stood before
    // (in a test, with no worker, all of it). The renderer builds them first.
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    layers[0][@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_GENETIC);
    // The genome a lone third partial; the default one leads with the fundamental.
    for (0..param.GENOME_COUNT) |k| layers[0][param.GENOME_BASE + k] = 0.0;
    layers[0][param.GENOME_BASE + 2] = 0.5;
    layers[0][param.GENOME_BASE + param.GENOME_PARTIALS + 2] = 0.5;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Third" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"genome\": [") != null);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), report.count);

    var take = try render.render(testing.allocator, doc, render.scoreOf(.note));
    defer take.deinit(testing.allocator);
    // The first 100 ms of the note (C3, on at 0.1 s).
    const window = take.left[@intFromFloat(0.12 * 44100.0)..][0..4410];
    const f0 = 440.0 * std.math.pow(f64, 2.0, (48.0 - 69.0) / 12.0);
    const first = support.sine_level(window, f0);
    const third = support.sine_level(window, 3.0 * f0);
    std.debug.print("\ngenetic preset, first 100 ms: third partial {d:.4}, fundamental {d:.5}\n", .{ third, first });
    try testing.expect(third > 0.005);
    try testing.expect(first < 0.05 * third);
}

/// The frequency of a take from its rising zero crossings, each placed
/// between its two samples (as tests/tuning.zig measures).
fn measuredHz(samples: []const f32, rate: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var periods: usize = 0;
    var i: usize = 1;
    while (i < samples.len) : (i += 1) {
        const a = samples[i - 1];
        const b = samples[i];
        if (a < 0.0 and b >= 0.0) {
            const at = @as(f64, @floatFromInt(i - 1)) + @as(f64, a) / (@as(f64, a) - @as(f64, b));
            if (first == null) first = at else periods += 1;
            last = at;
        }
    }
    const start = first orelse return 0.0;
    if (periods == 0) return 0.0;
    return @as(f64, @floatFromInt(periods)) * rate / (last - start);
}

test "presets: the offline renderer plays a preset's whole tail: a tuned preset plays tuned" {
    // A sine on layer A, open filter: its pitch is the key's.
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    layers[0][@intFromEnum(param.ParamID.osc1_engine)] = 0.0;
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 20000.0;

    // The tail of an engine with a tuning, as the standalone saves it.
    const tuned = try support.create_test_engine();
    defer support.destroy_test_engine(tuned);
    const def = microtuning.factory("Just 5-limit") orelse return error.TestUnexpectedResult;
    tuned.tuning.store.set(&def);
    const tail = try testing.allocator.alloc(u8, convert.TAIL_MAX);
    defer testing.allocator.free(tail);
    const tail_len = state_tail.write(tuned, tail);
    // The key's pitch in that tuning, as the engine plays it.
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    support.render_bus(tuned, &l, &r);
    const key = render.scoreOf(.held).notes[0].key;
    const want: f64 = tuned.tuning.keys.hz[key];
    const equal: f64 = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(key)) - 69.0) / 12.0);
    // The tuning moves this key, or the test could not tell.
    try testing.expect(@abs(1200.0 * std.math.log2(want / equal)) > 10.0);

    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = tail[0..tail_len], .meta = .{ .name = "Tuned" } };
    for (&src.layers, &layers) |*to, *ly| to.* = ly;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();

    var take = try render.render(testing.allocator, doc, render.scoreOf(.held));
    defer take.deinit(testing.allocator);
    try expectSound(take.left);
    // The held part of the note, after its attack and before its release.
    const from: usize = @intFromFloat(0.5 * @as(f64, @floatFromInt(take.rate)));
    const window = take.left[from..take.release_frame];
    // Long enough to resolve the bound: the first and the last crossing are
    // each placed to within a sample (far closer with the interpolation), so
    // a window of L samples measures the frequency to 2/L at worst; 0.05 cent
    // asks 2/L <= 2^(0.05/1200) - 1, L >= 69,260 samples (1.44 s at 48 kHz).
    const bound_cents = 0.05;
    const resolve: f64 = 2.0 / (std.math.pow(f64, 2.0, bound_cents / 1200.0) - 1.0);
    try testing.expect(@as(f64, @floatFromInt(window.len)) >= resolve);
    const got = measuredHz(window, @floatFromInt(take.rate));
    const off_cents = 1200.0 * std.math.log2(got / want);
    std.debug.print("\ntuned preset, key {d}: played {d:.4} Hz, tuning {d:.4} Hz, equal {d:.4} Hz, {d:.4} cents off\n", .{ key, got, want, equal, off_cents });
    try testing.expect(@abs(off_cents) < bound_cents);
}

test "presets: an older file with the formant filter sounds as the values it is turned into, on layer A and on layer C, and not as it would unturned (WP-513)" {
    // Its resonance plus 0.15 of its morph, as the voice filter of then took the vowel.
    const vowel: f64 = @as(f32, 0.6) + @as(f32, 0.2) * @as(f32, 0.15);
    inline for (.{ "", "{\"params\": {\"osc1_level\": 0}}, {\"params\": {}}, " }) |before| {
        const was = "\"filter_type\": 3, \"filter_resonance\": 0.6, \"filter_morph\": 0.2, \"filter_cutoff\": 3000";
        const now = std.fmt.comptimePrint("\"filter_type\": 3, \"filter_resonance\": 0, \"filter_morph\": {d}, \"filter_cutoff\": 1000, \"filter_keytrack\": 0, \"fenv_amount\": 0", .{vowel});
        const texts = [_][]const u8{
            "{\"worldsynth_preset\": 2, \"layers\": [" ++ before ++ "{\"params\": {\"layer_on\": 1, " ++ was ++ "}}]}",
            "{\"worldsynth_preset\": 3, \"layers\": [" ++ before ++ "{\"params\": {\"layer_on\": 1, " ++ now ++ "}}]}",
            "{\"worldsynth_preset\": 3, \"layers\": [" ++ before ++ "{\"params\": {\"layer_on\": 1, " ++ was ++ "}}]}",
        };
        var takes: [texts.len]render.Take = undefined;
        var made: usize = 0;
        defer for (takes[0..made]) |*t| t.deinit(testing.allocator);
        for (texts, &takes) |text, *take| {
            var report = format.Report{};
            const doc = try format.parse(testing.allocator, text, &report);
            defer doc.deinit();
            try testing.expectEqual(@as(usize, 0), report.count);
            take.* = try render.render(testing.allocator, doc, render.scoreOf(.chord));
            made += 1;
            try expectSound(take.left);
        }
        try testing.expectEqualSlices(f32, takes[1].left, takes[0].left);
        try testing.expectEqualSlices(f32, takes[1].right, takes[0].right);
        try testing.expect(!std.mem.eql(f32, takes[2].left, takes[0].left));
    }
}

test "presets: an .fb of schema version 3 with the formant filter plays, and upgrades to, the vowel of its resonance, once (WP-513)" {
    // The bytes as they were written (schema version 3, resonance 0.6,
    // cutoff 3 kHz): not made by this build, which writes its own version.
    const file = std.fs.cwd().openFile("presets/legacy/formant-filter-v3.fb", .{}) catch |err| {
        // Skipped only when run from elsewhere than the root of the
        // repository: where its folder is, the file has to be in it.
        std.fs.cwd().access("presets/legacy", .{}) catch return error.SkipZigTest;
        return err;
    };
    defer file.close();
    var buf: [flatbuf.SERIALIZED_SIZE + 1]u8 = undefined;
    const fb = buf[0..try file.readAll(&buf)];
    try testing.expectEqual(@as(usize, flatbuf.SERIALIZED_SIZE), fb.len);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, fb[4..6], .little));

    const upgraded = (try convert.upgradeBytes(testing.allocator, fb, .{ .name = "Old Vowel", .category = "vocal" })).?;
    defer testing.allocator.free(upgraded);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, upgraded, &report);
    defer doc.deinit();
    // Written as today's: nothing is left to turn.
    try testing.expectEqual(format.VERSION, doc.version);
    try testing.expectEqual(@as(u32, 0), report.migrated_from);
    try testing.expectEqual(@as(usize, 0), report.count);
    const v = &doc.layers[0].values;
    try testing.expectEqual(@as(f64, 3), v[@intFromEnum(param.ParamID.filter_type)]);
    try testing.expectApproxEqAbs(@as(f64, 0.6), v[@intFromEnum(param.ParamID.filter_morph)], 1e-6);
    try testing.expectEqual(@as(f64, 0), v[@intFromEnum(param.ParamID.filter_resonance)]);
    try testing.expectEqual(@as(f64, 1000), v[@intFromEnum(param.ParamID.filter_cutoff)]);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const take_old = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_old);
    const take_new = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take_new);
    try takeOf(&tmp, fb, take_old);
    try takeOf(&tmp, upgraded, take_new);
    try expectSound(take_old);
    try testing.expectEqualSlices(f32, take_old, take_new);
}

/// A looped sine of 440 Hz as a WAV file.
fn writeTone(dir: std.fs.Dir, name: []const u8) !void {
    const FRAMES_IN_IT = 4800;
    var bytes: [44 + 2 * FRAMES_IN_IT]u8 = undefined;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], bytes.len - 8, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    for ([_]u32{ 16, 1 | 1 << 16, 48_000, 96_000, 2 | 16 << 16 }, 0..) |word, i| std.mem.writeInt(u32, bytes[16 + 4 * i ..][0..4], word, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 2 * FRAMES_IN_IT, .little);
    for (0..FRAMES_IN_IT) |i| {
        const v = 0.5 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / 48_000.0);
        std.mem.writeInt(i16, bytes[44 + 2 * i ..][0..2], @intFromFloat(v * 32767.0), .little);
    }
    try dir.writeFile(.{ .sub_path = name, .data = &bytes });
}

test "presets: a preset names its sound files and plays them from its bank, wherever that lies; one the bank lacks is told and silent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("here/samples/drums");
    try writeTone(tmp.dir, "here/samples/drums/tone.wav");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &root_buf);
    const text = std.fmt.comptimePrint(
        \\{{"worldsynth_preset": {d}, "layers": [{{"params": {{"osc1_engine": {d}, "osc1_smp_loop": 1}}, "samples": ["drums/tone.wav", null, null]}}]}}
    , .{ format.VERSION, param.OSC_ENGINE_SAMPLE });
    var score = render.scoreOf(.held);
    score.whole = true;
    const cancel = render.Cancel.init(false);
    var takes: [2]render.Take = undefined;
    var made: usize = 0;
    defer for (takes[0..made]) |*take| take.deinit(testing.allocator);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "here", "there", "there" }, 0..) |name, round| {
        if (round == 1) try tmp.dir.rename("here", name);
        if (round == 2) try tmp.dir.deleteFile("there/samples/drums/tone.wav");
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, text, &report);
        defer doc.deinit();
        try doc.placeSamples(&.{try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name })}, &report);
        var verdict = check.Verdict{};
        check.judgeReport(&report, &verdict);
        check.judgePaths(doc, &verdict);
        // Found or not, the file keeps the name and holds no path.
        const again = try format.writeAlloc(testing.allocator, &format.sourceOfDocument(doc, doc.meta));
        defer testing.allocator.free(again);
        try testing.expect(std.mem.indexOf(u8, again, "\"samples\": [\"drums/tone.wav\",null,null]") != null);
        try testing.expectEqual(@as(usize, 0), sample_names.pathCount(doc.tail));
        if (round == 2) {
            try testing.expect(verdict.failed());
            try testing.expectEqual(@as(usize, 1), report.countOf(.missing_sample));
            try testing.expectEqualStrings("drums/tone.wav", report.list()[0].name());
            try testing.expectError(error.SampleMissing, render.renderUntil(testing.allocator, doc, score, &cancel));
            continue;
        }
        try testing.expect(!verdict.failed());
        takes[round] = try render.renderUntil(testing.allocator, doc, score, &cancel);
        made += 1;
        try expectSound(takes[round].left);
    }
    try testing.expectEqualSlices(f32, takes[0].left, takes[1].left);
}

/// An engine of its own with a library on the bank in `dir`.
const Place = struct {
    eng: *Engine,
    library: *preset_library.PresetLibrary,

    fn open(dir: []const u8) !Place {
        const eng = try support.create_test_engine();
        errdefer support.destroy_test_engine(eng);
        return .{ .eng = eng, .library = try preset_library.PresetLibrary.init(testing.allocator, hostOf(eng), dir) };
    }

    fn close(self: *const Place) void {
        self.library.deinit();
        support.destroy_test_engine(self.eng);
    }

    /// What the engine has as the file of layer A's oscillator `osc`.
    fn file(self: *const Place, osc: usize, buf: *sample_names.Paths) []const u8 {
        buf.* = self.eng.sample_paths.snapshot();
        return buf[0][osc].text();
    }
};

test "presets: a sound file of the bank is saved by its name and plays wherever the bank lies; one outside keeps its path and is told" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "here/samples/drums", "elsewhere" }) |dir| try tmp.dir.makePath(dir);
    try writeTone(tmp.dir, "here/samples/drums/tone.wav");
    try writeTone(tmp.dir, "elsewhere/other.wav");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &root_buf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const take = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(take);
    const moved_take = try testing.allocator.alloc(f32, FRAMES);
    defer testing.allocator.free(moved_take);
    {
        const here = try Place.open(try std.fmt.bufPrint(&buf, "{s}/here", .{root}));
        defer here.close();
        here.eng.param_state.set_param(.osc1_engine, param.OSC_ENGINE_SAMPLE);
        here.eng.param_state.set_param(.osc1_smp_loop, 1.0);
        _ = try here.eng.set_sample_file(0, 0, try std.fmt.bufPrint(&buf, "{s}/here/samples/drums/tone.wav", .{root}));
        try testing.expectEqual(@as(usize, 0), (try here.library.saveFound("Tone", .{ .category = "keys" })).outside);
        _ = try here.eng.set_sample_file(0, 1, try std.fmt.bufPrint(&buf, "{s}/elsewhere/other.wav", .{root}));
        try testing.expectEqual(@as(usize, 1), (try here.library.saveFound("Both", .{ .category = "keys" })).outside);
        here.library.measurer.waitIdle();
    }
    const text = try tmp.dir.readFileAlloc(testing.allocator, "here/Tone.wsp", preset_library.FILE_MAX);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"samples\": [\"drums/tone.wav\",null,null]") != null);
    // Measured beside the save with its file: without it the note is silent.
    try testing.expect(std.mem.indexOf(u8, text, "\"character\"") != null);
    for ([_]struct { []const u8, usize }{ .{ "here/Tone.wsp", 0 }, .{ "here/Both.wsp", 1 } }) |case| {
        const bytes = try tmp.dir.readFileAlloc(testing.allocator, case[0], preset_library.FILE_MAX);
        defer testing.allocator.free(bytes);
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, bytes, &report);
        defer doc.deinit();
        var verdict = check.Verdict{};
        check.judgePaths(doc, &verdict);
        try testing.expectEqual(case[1], verdict.list().len);
        try testing.expectEqual(case[1] == 1, std.mem.indexOf(u8, doc.tail, root) != null);
        // Looked for and found, it is played and not written back.
        try doc.placeSamples(&.{try std.fmt.bufPrint(&buf, "{s}/here", .{root})}, &report);
        try testing.expectEqual(@as(usize, 0), report.count);
        try testing.expectEqual(case[1] + 1, sample_names.pathCount(doc.engine_tail));
        const again = try format.writeAlloc(testing.allocator, &format.sourceOfDocument(doc, doc.meta));
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(bytes, again);
    }

    var paths: sample_names.Paths = undefined;
    for ([_][]const u8{ "here", "there" }, [_][]f32{ take, moved_take }) |name, out| {
        if (!std.mem.eql(u8, name, "here")) try tmp.dir.rename("here", name);
        const place = try Place.open(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, name }));
        defer place.close();
        try place.library.load("Tone");
        try testing.expectEqual(@as(usize, 0), place.library.last_report.count);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}/{s}/samples/drums/tone.wav", .{ root, name }), place.file(0, &paths));
        play(place.eng, out);
        try expectSound(out);
        // Loaded and saved again it has the name it had, not where the file lies.
        const again = try place.library.saveFound("Again", .{ .category = "keys" });
        try testing.expectEqual(@as(usize, 0), again.outside + again.lacks.count);
        place.library.measurer.waitIdle();
        const saved = try tmp.dir.readFileAlloc(testing.allocator, try std.fmt.bufPrint(&buf, "{s}/Again.wsp", .{name}), preset_library.FILE_MAX);
        defer testing.allocator.free(saved);
        try testing.expect(std.mem.indexOf(u8, saved, "\"samples\": [\"drums/tone.wav\",null,null]") != null);
        try testing.expect(std.mem.indexOf(u8, saved, root) == null);
    }
    try testing.expectEqualSlices(f32, take, moved_take);

    // The file gone: the preset loads, says so and plays nothing on it.
    try tmp.dir.deleteFile("there/samples/drums/tone.wav");
    const place = try Place.open(try std.fmt.bufPrint(&buf, "{s}/there", .{root}));
    defer place.close();
    try place.library.load("Tone");
    const issues = place.library.last_report.list();
    try testing.expectEqual(@as(usize, 1), issues.len);
    try testing.expectEqual(format.IssueKind.missing_sample, issues[0].kind);
    try testing.expectEqualStrings("drums/tone.wav", issues[0].name());
    try testing.expect(place.eng.part_at(0).samples[0].current.load(.seq_cst) == null);
    var verdict = check.Verdict{};
    check.judgeReport(&place.library.last_report, &verdict);
    try testing.expect(verdict.failed());

    // Saved without its file it still asks for it by its name: the engine
    // keeps the path of a file it did not find. Before, the save lost it.
    // And the save says as the load does that it is not there.
    const without = try place.library.saveFound("Kept", .{ .category = "keys" });
    try testing.expectEqual(@as(usize, 0), without.outside);
    try testing.expectEqual(@as(usize, 1), without.lacks.countOf(.missing_sample));
    try testing.expectEqualStrings("drums/tone.wav", without.lacks.list()[0].name());
    place.library.measurer.waitIdle();
    const kept = try tmp.dir.readFileAlloc(testing.allocator, "there/Kept.wsp", preset_library.FILE_MAX);
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.indexOf(u8, kept, "\"samples\": [\"drums/tone.wav\",null,null]") != null);
    // And with the file back in its place it plays as it did.
    try writeTone(tmp.dir, "there/samples/drums/tone.wav");
    const back = try Place.open(try std.fmt.bufPrint(&buf, "{s}/there", .{root}));
    defer back.close();
    try back.library.load("Kept");
    try testing.expectEqual(@as(usize, 0), back.library.last_report.count);
    play(back.eng, moved_take);
    try testing.expectEqualSlices(f32, take, moved_take);
}

test "presets: a name that leads out of the bank's folder of sound files is left out and told" {
    for ([_][]const u8{ "\"../x.wav\"", "\"/etc/x.wav\"", "\"a/../../x.wav\"", "7", "\"x.aif\"" }) |name| {
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{{\"worldsynth_preset\": 3, \"layers\": [{{\"samples\": [null, {s}, \"good.wav\"]}}]}}", .{name});
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, text, &report);
        defer doc.deinit();
        try testing.expectEqual(@as(usize, 1), report.count);
        try testing.expectEqual(format.IssueKind.bad_sample, report.list()[0].kind);
        try testing.expectEqual(@as(f64, 1.0), report.list()[0].value);
        try testing.expectEqual(@as(?[]const u8, null), doc.samples[0][1]);
        try testing.expectEqualStrings("good.wav", doc.samples[0][2].?);
    }
}
