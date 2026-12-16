//! The genome of a genetic preset against what it sounds like.
//!
//! The genome is played by itself: a layer at its defaults takes the genes
//! and the genetic engine over from the preset and nothing else, with the
//! filter bypassed and the wavetable position at the first key frame. What
//! the preset does to the sound (envelope, pan, level, drift, effects, chords,
//! a tuning) does not reach the measurement, nor does a parameter that comes
//! to the engine later. A held C3 is measured on its 32 partials (a Hann-windowed DFT at each, 0.6 to 1.4 s) and set
//! against the target: the first key frame `genome.keyFrames` makes of the
//! genes. Both are taken relative to their loudest partial.
//!
//! `worst_db` is the largest difference on a partial the target holds above
//! -40 dB, `leak_db` the loudest partial the target holds below -60 dB.

const std = @import("std");
const param = @import("../engine/param.zig");
const genome = @import("../engine/genome.zig");
const format = @import("format.zig");
const render = @import("render.zig");

pub const PARTIALS = genome.PARTIALS;
/// A partial the target holds above this is compared.
pub const COMPARED_DB: f64 = -40.0;
/// A partial the target holds below this is to stay out.
pub const ABSENT_DB: f64 = -60.0;
/// Below this a level counts as nothing (the floor of the measurement).
pub const FLOOR_DB: f64 = -120.0;

pub const Result = struct {
    /// Relative to the loudest partial, in dB (FLOOR_DB for nothing).
    target_db: [PARTIALS]f64,
    measured_db: [PARTIALS]f64,
    worst_db: f64,
    /// The partial of `worst_db`, from 1.
    worst_at: usize,
    leak_db: f64,
    /// The level of the loudest partial as played (linear), to tell a silent take.
    loudest: f64,
    /// The RMS of the 32 partials as played: how loud the genome sounds.
    rms: f64,
};

/// The layer `layer` of `doc`, whose oscillator 1 must be genetic.
pub fn measure(allocator: std.mem.Allocator, doc: *const format.Document, layer: usize) !Result {
    const values = &doc.layers[layer].values;
    if (@round(values[@intFromEnum(param.ParamID.osc1_engine)]) != @as(f64, @floatFromInt(param.OSC_ENGINE_GENETIC))) return error.NotGenetic;

    // The target: the first key frame of the genes.
    var snap: param.ParamSnapshot = .{ .values = values.*, .version = 0 };
    const genes = genome.fromSnapshot(&snap);
    const frames = genome.keyFrames(&genes);
    var target: [PARTIALS]f64 = undefined;
    for (&target, frames.harmonics[0]) |*t, h| t.* = @abs(@as(f64, h));

    // The genome alone, in a document that is otherwise at its defaults.
    const solo = try allocator.create(format.Document);
    defer allocator.destroy(solo);
    solo.* = doc.*;
    for (&solo.layers, 0..) |*l, i| {
        l.values = param.ParamSnapshot.init_defaults_of(i).values;
        l.values[@intFromEnum(param.ParamID.layer_on)] = if (i == layer) 1.0 else 0.0;
        l.scenes = .{null} ** format.SCENES;
    }
    solo.tail = &.{};
    solo.engine_tail = &.{};
    const v = &solo.layers[layer].values;
    v[@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_GENETIC);
    v[@intFromEnum(param.ParamID.filter_bypass)] = 1.0;
    v[@intFromEnum(param.ParamID.wt_frame_pos)] = 0.0;
    @memcpy(v[param.GENOME_BASE..][0..param.GENOME_COUNT], values[param.GENOME_BASE..][0..param.GENOME_COUNT]);

    var take = try render.render(allocator, solo, render.scoreOf(.note));
    defer take.deinit(allocator);
    const rate: f64 = @floatFromInt(take.rate);
    const from: usize = @intFromFloat(0.6 * rate);
    const to: usize = @intFromFloat(1.4 * rate);
    const window = take.left[from..@min(to, take.left.len)];
    const f0 = 440.0 * std.math.pow(f64, 2.0, (48.0 - 69.0) / 12.0);
    var measured: [PARTIALS]f64 = undefined;
    for (&measured, 0..) |*m, k| m.* = levelAt(window, @as(f64, @floatFromInt(k + 1)) * f0, rate);
    return compare(&target, &measured);
}

/// Target and measurement compared, each relative to its loudest partial.
pub fn compare(target: *const [PARTIALS]f64, measured: *const [PARTIALS]f64) Result {
    var r: Result = .{ .target_db = undefined, .measured_db = undefined, .worst_db = 0.0, .worst_at = 0, .leak_db = FLOOR_DB, .loudest = 0.0, .rms = 0.0 };
    toDb(target, &r.target_db);
    toDb(measured, &r.measured_db);
    var power: f64 = 0.0;
    for (measured) |m| {
        r.loudest = @max(r.loudest, m);
        power += 0.5 * m * m;
    }
    r.rms = @sqrt(power);
    for (r.target_db, r.measured_db, 1..) |t, m, n| {
        if (t > COMPARED_DB) {
            const d = @abs(m - t);
            if (d > r.worst_db) {
                r.worst_db = d;
                r.worst_at = n;
            }
        } else if (t < ABSENT_DB) {
            r.leak_db = @max(r.leak_db, m);
        }
    }
    return r;
}

fn toDb(levels: *const [PARTIALS]f64, out: *[PARTIALS]f64) void {
    var loudest: f64 = 0.0;
    for (levels) |l| loudest = @max(loudest, l);
    for (levels, out) |l, *o| {
        o.* = if (loudest > 0.0 and l > 0.0) @max(FLOOR_DB, 20.0 * std.math.log10(l / loudest)) else FLOOR_DB;
    }
}

/// The amplitude of a sine at `hz` (Hann window, the same as the engine's tests measure).
fn levelAt(x: []const f32, hz: f64, rate: f64) f64 {
    var re: f64 = 0.0;
    var im: f64 = 0.0;
    var weight: f64 = 0.0;
    const n: f64 = @floatFromInt(x.len);
    for (x, 0..) |s, i| {
        const at: f64 = @floatFromInt(i);
        const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * at / n);
        const angle = 2.0 * std.math.pi * hz * at / rate;
        re += w * s * @cos(angle);
        im += w * s * @sin(angle);
        weight += w;
    }
    return 2.0 * @sqrt(re * re + im * im) / weight;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "genome check: a measurement as the target passes, a missing partial and a leak are told" {
    var target = [_]f64{0.0} ** PARTIALS;
    target[0] = 1.0;
    target[1] = 0.5;
    target[3] = 0.25;
    var r = compare(&target, &target);
    try testing.expectApproxEqAbs(@as(f64, 0.0), r.worst_db, 1e-9);
    try testing.expectEqual(FLOOR_DB, r.leak_db);
    var measured = target;
    measured[3] = 0.125; // 6 dB short
    measured[2] = 0.01; // -40 dB where nothing belongs
    r = compare(&target, &measured);
    try testing.expectApproxEqAbs(@as(f64, 6.02), r.worst_db, 0.01);
    try testing.expectEqual(@as(usize, 4), r.worst_at);
    try testing.expectApproxEqAbs(@as(f64, -40.0), r.leak_db, 0.01);
}

test "genome check: a genetic preset sounds its genome to a tenth of a dB, a preset of another engine is refused" {
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Genome" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    {
        const text = try format.writeAlloc(testing.allocator, &src);
        defer testing.allocator.free(text);
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, text, &report);
        defer doc.deinit();
        try testing.expectError(error.NotGenetic, measure(testing.allocator, doc, 0));
    }
    // The default genome in a preset that changes the sound in every way there is.
    layers[0][@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_GENETIC);
    layers[0][@intFromEnum(param.ParamID.filter_cutoff)] = 400.0;
    layers[0][@intFromEnum(param.ParamID.fx_reverb_mix)] = 0.5;
    layers[0][@intFromEnum(param.ParamID.osc1_detune)] = 30.0;
    // Silent in the window that is measured, or on the side that is read.
    layers[0][@intFromEnum(param.ParamID.env_sustain)] = 0.0;
    layers[0][@intFromEnum(param.ParamID.osc1_pan)] = 1.0;
    layers[0][@intFromEnum(param.ParamID.osc1_level)] = 0.0;
    // Other notes, and partials that wander.
    layers[0][@intFromEnum(param.ParamID.arp_on)] = 1.0;
    layers[0][@intFromEnum(param.ParamID.drift_amount)] = 1.0;
    const text = try format.writeAlloc(testing.allocator, &src);
    defer testing.allocator.free(text);
    var report = format.Report{};
    const doc = try format.parse(testing.allocator, text, &report);
    defer doc.deinit();
    const r = try measure(testing.allocator, doc, 0);
    std.debug.print("\ndefault genome: worst {d:.3} dB at partial {d}, leak {d:.1} dB, loudest {d:.4}\n", .{ r.worst_db, r.worst_at, r.leak_db, r.loudest });
    try testing.expect(r.loudest > 0.01);
    try testing.expect(r.worst_db < 0.1);
}

test "genome check: a genome of 32 equal partials and one whose motion lifts the later frames sound their genomes, at the level of the others" {
    // 32 equal partials peak twenty times higher than a saw: the output
    // clipped them (partial 18 11 dB down). Motion lifted the later frames,
    // and the first played 24 dB quieter. Each frame now peaks as the
    // factory wavetable's do: a flat spectrum spreads the same peak over 32
    // partials and sounds quieter than a saw by its crest factor.
    var layers: [param.LAYER_COUNT][param.PARAM_COUNT]f64 = undefined;
    for (&layers, 0..) |*l, i| l.* = param.ParamSnapshot.init_defaults_of(i).values;
    var src = format.Source{ .layers = undefined, .scenes = .{.{null} ** format.SCENES} ** param.LAYER_COUNT, .tail = &.{}, .meta = .{ .name = "Genome" } };
    for (&src.layers, &layers) |*to, *l| to.* = l;
    layers[0][@intFromEnum(param.ParamID.osc1_engine)] = @floatFromInt(param.OSC_ENGINE_GENETIC);
    const base = param.GENOME_BASE;
    const controls = base + param.GENOME_PARTIALS;
    var rms: [3]f64 = undefined;
    for (0..3) |case| {
        for (0..param.GENOME_PARTIALS) |n| layers[0][base + n] = switch (case) {
            0 => 1.0 / @as(f64, @floatFromInt(n + 1)), // a saw
            1 => 1.0, // flat
            else => 1.0 / @sqrt(@as(f64, @floatFromInt(n + 1))),
        };
        layers[0][controls + 0] = if (case == 2) -0.2 else 0.0; // tilt
        layers[0][controls + 1] = 0.0;
        layers[0][controls + 2] = 0.42;
        layers[0][controls + 3] = if (case == 2) 0.85 else 0.0; // hump
        layers[0][controls + 4] = if (case == 2) 0.6 else 0.0; // motion
        const text = try format.writeAlloc(testing.allocator, &src);
        defer testing.allocator.free(text);
        var report = format.Report{};
        const doc = try format.parse(testing.allocator, text, &report);
        defer doc.deinit();
        const r = try measure(testing.allocator, doc, 0);
        std.debug.print("\ngenome {s}: worst {d:.3} dB at partial {d}, loudest partial {d:.4}, rms {d:.4}\n", .{ ([_][]const u8{ "saw", "flat", "moving" })[case], r.worst_db, r.worst_at, r.loudest, r.rms });
        try testing.expect(r.worst_db < 0.1);
        rms[case] = r.rms;
    }
    // Clipped, the flat one lost its partials; at one peak it stays within
    // 12 dB of the saw. The moving one's first frame is within 6 dB.
    try testing.expect(rms[1] > 0.25 * rms[0]);
    try testing.expect(rms[2] > 0.5 * rms[0]);
}
