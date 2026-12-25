// ── The genome of the genetic engine ─────────────────────────
// The genetic oscillator (engine 15) plays a genome: 32 partial genes (a
// signed sine series, -1 to 1, as the user's wavetable keys are) and five
// control genes that shape them and move them over the four key frames the
// wavetable position scans. What it sounds like is a wavetable: the genome
// becomes key frames (`keyFrames`, pure), and the user wavetable's
// builder (wavetable_builder.zig) builds the table from them off the audio
// thread, two tables taking turns and a change blended over WT_SWAP_S. So a
// genetic voice costs what a wavetable voice costs, and a change of the genes
// is heard as a change of the spectrum. The genes are parameters of a layer
// outside the registry: the breeder of the window does not vary them.
//
// Control genes:
//   tilt     -1..1  the slope of the partials, -12 to +12 dB an octave
//   odd_even -1..1  -1 the even partials gone (hollow), +1 the odd ones gone
//                   (but the fundamental, which stays)
//   formant   0..1  the centre of a resonant hump, partial 1 to 32 on a
//                   logarithmic scale
//   peak      0..1  the height of that hump, 0 to +18 dB
//   motion   -1..1  how far the key frames move: frame k is tilted by
//                   motion * k * 6 dB an octave more and its hump moved by
//                   motion * k * 1/3 octave; 0 holds the spectrum still

const std = @import("std");
const builder = @import("wavetable_builder.zig");
const param = @import("param.zig");
const optimal_transport = @import("optimal_transport.zig");
const zero_pages = @import("../platform/zero_pages.zig");
const wavetable = @import("../dsp/engines/wavetable.zig");
const Table = wavetable.WavetableEngine;

pub const PARTIALS: usize = builder.HARMONICS;
pub const KEYS: usize = builder.KEYS;
/// The genes in the parameters of a layer: the partials, then the five
/// control genes in the order of `Genes` (param.GENOME_BASE, 830 to 866).
pub const CONTROLS: usize = 5;
pub const COUNT: usize = PARTIALS + CONTROLS;
comptime {
    if (PARTIALS != param.GENOME_PARTIALS or COUNT != param.GENOME_COUNT) @compileError("the genome's parameters are param.GENOME_*");
}

/// The range of a gene and the value a NaN plays as. The engine holds every
/// gene to it, and `worldsynth-presets spec` gives it out: one range for every
/// partial, then the control genes in the order of `Genes`.
pub const GeneRange = struct { name: []const u8, min: f32, max: f32, nan_value: f32 };
pub const PARTIAL_RANGE: GeneRange = .{ .name = "partial", .min = -1.0, .max = 1.0, .nan_value = 0.0 };
pub const CONTROL_RANGES = [CONTROLS]GeneRange{
    .{ .name = "tilt", .min = -1.0, .max = 1.0, .nan_value = 0.0 },
    .{ .name = "odd_even", .min = -1.0, .max = 1.0, .nan_value = 0.0 },
    .{ .name = "formant", .min = 0.0, .max = 1.0, .nan_value = 0.5 },
    .{ .name = "peak", .min = 0.0, .max = 1.0, .nan_value = 0.0 },
    .{ .name = "motion", .min = -1.0, .max = 1.0, .nan_value = 0.0 },
};

fn rangeOf(comptime name: []const u8) GeneRange {
    inline for (CONTROL_RANGES) |r| {
        if (comptime std.mem.eql(u8, r.name, name)) return r;
    }
    @compileError("no control gene " ++ name);
}

pub const Genes = struct {
    partials: [PARTIALS]f32 = [_]f32{0.0} ** PARTIALS,
    tilt: f32 = 0.0,
    odd_even: f32 = 0.0,
    formant: f32 = 0.5,
    peak: f32 = 0.0,
    motion: f32 = 0.0,
};

comptime {
    // The ranges name the control genes in the order the parameters hold them.
    const fields = std.meta.fields(Genes);
    if (fields.len != CONTROLS + 1) @compileError("a control gene without a range");
    for (CONTROL_RANGES, fields[1..]) |r, f| {
        if (!std.mem.eql(u8, r.name, f.name)) @compileError("CONTROL_RANGES is not in the order of Genes");
    }
}

/// The genome a layer starts with (its values are param.init_defaults'):
/// every partial at 1/n, a hump of +9 dB near the sixth partial (2.5
/// octaves up) and a slight hollowness, so that the engine has a voice of
/// its own and is no subtractive saw.
pub fn defaultGenes() Genes {
    const snap = param.ParamSnapshot.init_defaults();
    return fromSnapshot(&snap);
}

/// The genes as the parameters of a layer hold them, within their range. No
/// NaN goes to the builder: it equals nothing, itself neither, and the
/// worker would build the same table again without end.
pub fn fromSnapshot(snap: *const param.ParamSnapshot) Genes {
    const v = snap.values[param.GENOME_BASE..][0..COUNT];
    var genes: Genes = .{};
    for (&genes.partials, v[0..PARTIALS]) |*g, x| g.* = held(@floatCast(x), PARTIAL_RANGE);
    inline for (CONTROL_RANGES, v[PARTIALS..]) |r, x| @field(genes, r.name) = held(@floatCast(x), r);
    return genes;
}

/// The gain of partial `n` (from 1) in key frame `key` (from 0).
fn gain(genes: *const Genes, n: usize, key: usize) f32 {
    const k: f32 = @floatFromInt(key);
    const octaves = std.math.log2(@as(f32, @floatFromInt(n)));
    const motion = held(genes.motion, rangeOf("motion"));
    // Slope: dB an octave over the fundamental.
    const slope = 12.0 * held(genes.tilt, rangeOf("tilt")) + 6.0 * motion * k;
    var db = slope * octaves;
    // A resonant hump, a third of an octave wide each side (Gaussian in octaves).
    const centre = 5.0 * held(genes.formant, rangeOf("formant")) + motion * k / 3.0;
    const width: f32 = 1.0 / 3.0;
    const d = (octaves - centre) / width;
    db += 18.0 * held(genes.peak, rangeOf("peak")) * @exp(-0.5 * d * d);
    var g = std.math.pow(f32, 10.0, db / 20.0);
    // Odd and even: the fundamental is never taken.
    const oe = held(genes.odd_even, rangeOf("odd_even"));
    if (n > 1) {
        const even = n % 2 == 0;
        if (even and oe < 0.0) g *= 1.0 + oe;
        if (!even and oe > 0.0) g *= 1.0 - oe;
    }
    return g;
}

/// Values outside are held to the range; a NaN plays as `nan_value`.
fn held(v: f32, r: GeneRange) f32 {
    return if (v == v) std.math.clamp(v, r.min, r.max) else r.nan_value;
}

/// The key frames of a genome, for the wavetable builder. The loudest
/// partial of the loudest frame is held at the peak of the partial genes
/// (the builder's range); each frame keeps its own balance. How loud the
/// table plays is the builder's: each frame at FRAME_PEAK.
pub fn keyFrames(genes: *const Genes) builder.Source {
    var source: builder.Source = .{ .count = KEYS };
    var loudest_gene: f32 = 0.0;
    for (genes.partials) |p| loudest_gene = @max(loudest_gene, @abs(held(p, PARTIAL_RANGE)));
    var loudest: f32 = 0.0;
    for (0..KEYS) |key| {
        for (0..PARTIALS) |i| {
            const v = held(genes.partials[i], PARTIAL_RANGE) * gain(genes, i + 1, key);
            source.harmonics[key][i] = v;
            loudest = @max(loudest, @abs(v));
        }
    }
    if (loudest > 0.0) {
        const scale = loudest_gene / loudest;
        for (&source.harmonics) |*frame| {
            for (frame) |*v| v.* *= scale;
        }
    }
    return source;
}

// ── The table a layer's genome plays ────────────────────────────────

/// The peak of every key frame of a genome's table, as the factory
/// wavetable's frames peak: a genome is as loud as a wavetable whatever its
/// genes, and every frame as loud as the next, however far motion moves it.
pub const FRAME_PEAK: f32 = builder.FRAME_PEAK;

/// The table of the default genome, once per process (as the factory
/// wavetable): what a genetic oscillator reads until the builder has built
/// the layer's own, and the table of every engine of the unit tests.
pub const shared = struct {
    var once = std.once(build);
    var table: ?*Table = null;

    fn build() void {
        const wt = zero_pages.create(Table) catch return;
        const genes = defaultGenes();
        const source = keyFrames(&genes);
        var keys: [KEYS]optimal_transport.Partials = undefined;
        for (0..KEYS) |key| {
            var series = [_]f32{0.0} ** optimal_transport.HALF;
            @memcpy(series[1 .. PARTIALS + 1], &source.harmonics[key]);
            keys[key] = optimal_transport.Partials.of_sine_series(&series);
        }
        builder.normalizePeaks(&keys, FRAME_PEAK);
        optimal_transport.fill_wavetable(wt, &keys);
        table = wt;
    }

    pub fn defaultTable() error{OutOfMemory}!*const Table {
        once.call();
        return table orelse error.OutOfMemory;
    }
};

/// A layer's genome: its builder (wavetable_builder.UserWavetable, off the
/// audio thread), the table its genetic oscillators read and the one they
/// blend away from. A layer on the default genome reads the table all
/// layers share: the builder's own two tables of 20 MB each are there only
/// once a layer has a genome of its own.
pub const Genome = struct {
    wavetable: builder.UserWavetable = .{},
    /// The table read; the default genome's until the layer's own is built.
    now: *const Table = undefined,
    before: ?*const Table = null,
    default_table: *const Table = undefined,
    default_genes: Genes = .{},
    /// The genes the layer wants and the version of the parameters they
    /// were read from (null: none read yet).
    genes: Genes = .{},
    version: ?u64 = null,
    /// The request a table must answer to be this genome's: the first since
    /// the genes were the default's. What was built before that is of a
    /// genome the layer has left.
    since: u32 = 0,

    /// Before the first block. The engine lies on zeroed pages, without the
    /// fields' defaults: all that is not zero is set here.
    pub fn init(self: *Genome, default_table: *const Table) void {
        self.now = default_table;
        self.before = null;
        self.default_table = default_table;
        self.default_genes = defaultGenes();
        self.genes = self.default_genes;
        self.version = null;
    }

    fn isDefault(self: *const Genome) bool {
        return std.meta.eql(self.genes, self.default_genes);
    }

    /// Audio thread, start of a block: hand the genes to the builder when
    /// the parameters changed and the genes with them. No lock, no heap.
    pub fn ask(self: *Genome, snap: *const param.ParamSnapshot) void {
        const genes = if (self.version != null and snap.version == self.version.?) self.genes else fromSnapshot(snap);
        self.version = snap.version;
        if (std.meta.eql(genes, self.genes)) {
            // Only where nothing new is asked: the old request made again
            // just before the new one could take the place of a table that
            // was prepared for it.
            if (!self.isDefault()) self.wavetable.keepAsking();
            return;
        }
        const from_default = self.isDefault();
        self.genes = genes;
        if (self.isDefault()) return;
        const count = self.wavetable.askGenes(&genes);
        if (from_default) self.since = count;
    }

    /// The table the layer's genome wants read: the default genome's, the
    /// last one built of its own, or the one read now while none is.
    pub fn wanted(self: *Genome) *const Table {
        if (self.isDefault()) return self.default_table;
        // Prepared before the first block, or built meanwhile.
        if (self.wavetable.answered()) return self.wavetable.take() orelse self.now;
        return self.wavetable.publishedSince(self.since) orelse self.now;
    }

    /// Build the table of the genes the parameters hold now, as the worker
    /// would. Only while no audio thread runs (an offline take, the tests).
    /// Returns whether it built: the default genome has its table.
    pub fn buildNow(self: *Genome, snap: *const param.ParamSnapshot) bool {
        self.genes = fromSnapshot(snap);
        if (self.isDefault()) return false;
        const built = self.wavetable.build(&.{ .genes = self.genes });
        self.wavetable.asked_key = self.wavetable.published_key.load(.acquire);
        self.since = self.wavetable.request_seq.load(.acquire);
        self.wavetable.built_for.store(self.since, .release);
        return built;
    }

    /// Whether a table of the layer's own genome is still to come.
    pub fn waits(self: *const Genome) bool {
        return !self.isDefault() and !self.wavetable.answered();
    }

    /// For the builder: what the audio thread reads, so that it writes elsewhere.
    pub fn reading(self: *Genome, swap: f32) void {
        self.wavetable.reads(self.now, if (swap < 1.0) self.before else null);
    }
};

/// The tables of a layer at the start of a block: the wavetable's and the
/// genome's, each with the one it blends away from. They share the engine's
/// one blend (`swap`, a ramp over WT_SWAP_S read per sample), so that the
/// voice loop reads nothing more: a new table is taken when no blend runs,
/// and a table that did not change blends from nothing. While a blend runs
/// a change waits for its end (10 ms); while nothing sounds it is taken at
/// once, without a blend.
pub fn choose(
    wt_now: **const Table,
    wt_before: *?*const Table,
    gen_now: **const Table,
    gen_before: *?*const Table,
    wt_wanted: *const Table,
    gen_wanted: *const Table,
    sounding: bool,
    swap: *f32,
) void {
    if (!sounding) {
        wt_now.* = wt_wanted;
        gen_now.* = gen_wanted;
        wt_before.* = null;
        gen_before.* = null;
        swap.* = 1.0;
        return;
    }
    if (swap.* < 1.0) return;
    const wt_changes = wt_wanted != wt_now.*;
    const gen_changes = gen_wanted != gen_now.*;
    if (!wt_changes and !gen_changes) return;
    wt_before.* = if (wt_changes) wt_now.* else null;
    gen_before.* = if (gen_changes) gen_now.* else null;
    wt_now.* = wt_wanted;
    gen_now.* = gen_wanted;
    swap.* = 0.0;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn saw() Genes {
    var g: Genes = .{};
    for (0..PARTIALS) |i| g.partials[i] = 1.0 / @as(f32, @floatFromInt(i + 1));
    return g;
}

test "genome: neutral control genes leave the partial genes as they are, in every key frame" {
    const g = saw();
    const s = keyFrames(&g);
    try testing.expectEqual(@as(u8, KEYS), s.count);
    for (0..KEYS) |key| {
        for (0..PARTIALS) |i| try testing.expectApproxEqAbs(g.partials[i], s.harmonics[key][i], 1e-6);
    }
}

test "genome: tilt is a slope in dB an octave, the loudest partial kept" {
    var g = saw();
    g.tilt = -0.5; // -6 dB an octave more
    const s = keyFrames(&g);
    try testing.expectApproxEqAbs(@as(f32, 1.0), s.harmonics[0][0], 1e-6);
    // Partial 2 (one octave up): 1/2 at -6 dB; partial 8 (three octaves): 1/8 at -18 dB.
    try testing.expectApproxEqAbs(-6.0, 20.0 * std.math.log10(s.harmonics[0][1] / 0.5), 1e-3);
    try testing.expectApproxEqAbs(-18.0, 20.0 * std.math.log10(s.harmonics[0][7] / 0.125), 1e-3);
}

test "genome: odd and even take the even or the odd partials, never the fundamental" {
    var g = saw();
    g.odd_even = -1.0;
    var s = keyFrames(&g);
    try testing.expect(s.harmonics[0][0] > 0.9);
    for (0..PARTIALS) |i| if ((i + 1) % 2 == 0) try testing.expectEqual(@as(f32, 0.0), s.harmonics[0][i]);
    try testing.expect(s.harmonics[0][2] > 0.3);
    g.odd_even = 1.0;
    s = keyFrames(&g);
    try testing.expect(s.harmonics[0][0] > 0.0);
    for (0..PARTIALS) |i| if (i > 0 and (i + 1) % 2 == 1) try testing.expectEqual(@as(f32, 0.0), s.harmonics[0][i]);
}

test "genome: the hump lifts the partials at its centre by its height" {
    var flat: Genes = .{};
    for (0..PARTIALS) |i| flat.partials[i] = 0.5;
    var g = flat;
    g.formant = 3.0 / 5.0; // three octaves up: partial 8
    g.peak = 1.0;
    const s = keyFrames(&g);
    // Partial 8 is the loudest and held at 0.5; partial 1, nine widths away, is 18 dB below it.
    try testing.expectApproxEqAbs(@as(f32, 0.5), s.harmonics[0][7], 1e-5);
    try testing.expectApproxEqAbs(-18.0, 20.0 * std.math.log10(s.harmonics[0][0] / s.harmonics[0][7]), 0.01);
}

test "genome: motion moves the key frames, none holds them still" {
    var g = saw();
    g.motion = 1.0;
    const s = keyFrames(&g);
    // Each frame brighter by 6 dB an octave: partial 2 against partial 1 rises 6 dB a frame.
    for (1..KEYS) |key| {
        const before = 20.0 * std.math.log10(s.harmonics[key - 1][1] / s.harmonics[key - 1][0]);
        const now = 20.0 * std.math.log10(s.harmonics[key][1] / s.harmonics[key][0]);
        try testing.expectApproxEqAbs(6.0, now - before, 1e-3);
    }
    // No partial passes 1 anywhere.
    for (s.harmonics) |frame| for (frame) |v| try testing.expect(@abs(v) <= 1.0 + 1e-6);
}

test "genome: silence, NaN and values outside stay finite and within -1..1" {
    var g: Genes = .{};
    var s = keyFrames(&g);
    for (s.harmonics) |frame| for (frame) |v| try testing.expectEqual(@as(f32, 0.0), v);
    g = saw();
    g.tilt = std.math.nan(f32);
    g.peak = 7.0;
    g.partials[3] = -9.0;
    g.motion = std.math.inf(f32);
    s = keyFrames(&g);
    for (s.harmonics) |frame| for (frame) |v| try testing.expect(std.math.isFinite(v) and @abs(v) <= 1.0 + 1e-6);
}

test "genome: a gene beyond its range plays as at the bound spec gives out" {
    // Every control gene, one at a time, past each bound: the same key frames
    // as at the bound, so genomes within CONTROL_RANGES are all that plays.
    inline for (CONTROL_RANGES) |r| {
        inline for (.{ .{ r.min, r.min - 3.0 }, .{ r.max, r.max + 3.0 } }) |pair| {
            var at = saw();
            @field(at, r.name) = pair[0];
            var past = saw();
            @field(past, r.name) = pair[1];
            const a = keyFrames(&at);
            const b = keyFrames(&past);
            for (a.harmonics, b.harmonics) |fa, fb| try testing.expectEqualSlices(f32, &fa, &fb);
        }
    }
    var at = saw();
    at.partials[2] = PARTIAL_RANGE.max;
    var past = saw();
    past.partials[2] = PARTIAL_RANGE.max + 5.0;
    const a = keyFrames(&at);
    const b = keyFrames(&past);
    for (a.harmonics, b.harmonics) |fa, fb| try testing.expectEqualSlices(f32, &fa, &fb);
}

test "genome: the ranges of the genes are these numbers" {
    // Beside the table on purpose: a bound moved in it by mistake changes
    // how the genomes of saved presets sound, and is found here.
    const nan = std.math.nan(f64);
    const held_to = [CONTROLS + 1][3]f32{
        .{ -1.0, 1.0, 0.0 }, // a partial
        .{ -1.0, 1.0, 0.0 }, // tilt
        .{ -1.0, 1.0, 0.0 }, // odd_even
        .{ 0.0, 1.0, 0.5 }, // formant
        .{ 0.0, 1.0, 0.0 }, // peak
        .{ -1.0, 1.0, 0.0 }, // motion
    };
    var snap = std.mem.zeroes(param.ParamSnapshot);
    for ([3]f64{ -9.0, 9.0, nan }, 0..) |given, which| {
        for (0..CONTROLS + 1) |i| snap.values[param.GENOME_BASE + PARTIALS - 1 + i] = given;
        const g = fromSnapshot(&snap);
        for ([_]f32{ g.partials[PARTIALS - 1], g.tilt, g.odd_even, g.formant, g.peak, g.motion }, held_to) |got, want| try testing.expectEqual(want[which], got);
    }
}

test "genome: the default genome is no subtractive saw and stays within -1..1" {
    const g = defaultGenes();
    const s = keyFrames(&g);
    // The hump: partial 5 (odd, 2.3 octaves up) at more than twice a saw's 1/5 against the fundamental.
    try testing.expect(s.harmonics[0][4] / s.harmonics[0][0] > 2.0 * (1.0 / 5.0));
    // Hollow: an even partial below its saw value.
    try testing.expect(s.harmonics[0][1] / s.harmonics[0][0] < 0.5);
    for (s.harmonics) |frame| for (frame) |v| try testing.expect(@abs(v) <= 1.0 + 1e-6);
}

test "genome: choose takes a new table with a blend from the old, the other pair blending from nothing" {
    // Four tables by their addresses alone (a table is 20 MB): never read.
    var t: [4]*const Table = undefined;
    for (&t, 1..) |*each, k| each.* = @ptrFromInt(k * 0x10_0000);
    var wt_now: *const Table = t[0];
    var wt_before: ?*const Table = t[3];
    var gen_now: *const Table = t[1];
    var gen_before: ?*const Table = null;
    var swap: f32 = 1.0;
    // A new genome while a voice sounds: the genome blends from its old table, the wavetable from nothing.
    choose(&wt_now, &wt_before, &gen_now, &gen_before, t[0], t[2], true, &swap);
    try testing.expectEqual(@as(f32, 0.0), swap);
    try testing.expectEqual(t[2], gen_now);
    try testing.expectEqual(@as(?*const Table, t[1]), gen_before);
    try testing.expectEqual(@as(?*const Table, null), wt_before);
    // While the blend runs a further change waits.
    swap = 0.5;
    choose(&wt_now, &wt_before, &gen_now, &gen_before, t[3], t[1], true, &swap);
    try testing.expectEqual(t[0], wt_now);
    try testing.expectEqual(t[2], gen_now);
    try testing.expectEqual(@as(f32, 0.5), swap);
    // At its end it is taken.
    swap = 1.0;
    choose(&wt_now, &wt_before, &gen_now, &gen_before, t[3], t[1], true, &swap);
    try testing.expectEqual(t[3], wt_now);
    try testing.expectEqual(@as(?*const Table, t[0]), wt_before);
    try testing.expectEqual(t[1], gen_now);
    try testing.expectEqual(@as(f32, 0.0), swap);
    // Nothing sounds: taken at once, no blend.
    swap = 0.3;
    choose(&wt_now, &wt_before, &gen_now, &gen_before, t[0], t[2], false, &swap);
    try testing.expectEqual(t[0], wt_now);
    try testing.expectEqual(t[2], gen_now);
    try testing.expectEqual(@as(f32, 1.0), swap);
    try testing.expectEqual(@as(?*const Table, null), wt_before);
    // Nothing changed: no blend begins.
    swap = 1.0;
    choose(&wt_now, &wt_before, &gen_now, &gen_before, t[0], t[2], true, &swap);
    try testing.expectEqual(@as(f32, 1.0), swap);
}

test "genome: the default genome asks for no table, a genome of its own asks once for each change" {
    // Tables by their addresses alone (a table is 20 MB): never read.
    const default_table: *const Table = @ptrFromInt(0x10_0000);
    const first_table: *const Table = @ptrFromInt(0x20_0000);
    const second_table: *const Table = @ptrFromInt(0x30_0000);
    var gen: Genome = .{};
    gen.init(default_table);
    const seq = &gen.wavetable.request_seq;
    var snap = param.ParamSnapshot.init_defaults();
    gen.ask(&snap);
    snap.version += 1;
    gen.ask(&snap);
    try testing.expectEqual(@as(u32, 0), seq.load(.acquire));
    try testing.expectEqual(default_table, gen.wanted());

    // A gene changes: the genes go over as they are, once.
    const peak = param.GENOME_BASE + PARTIALS + 3;
    const default_peak = snap.values[peak];
    snap.values[peak] = 1.0;
    snap.version += 1;
    gen.ask(&snap);
    snap.version += 1;
    gen.ask(&snap);
    try testing.expectEqual(@as(u32, 2), seq.load(.acquire));
    try testing.expectEqual(fromSnapshot(&snap), gen.wavetable.request.genes);
    // Read once it is built, the default until then.
    try testing.expectEqual(default_table, gen.wanted());
    gen.wavetable.published.store(first_table, .release);
    gen.wavetable.built_for.store(2, .release);
    try testing.expectEqual(first_table, gen.wanted());
    gen.now = first_table;

    // Back on the default: nothing asked, its own table at once.
    snap.values[peak] = default_peak;
    snap.version += 1;
    gen.ask(&snap);
    try testing.expectEqual(@as(u32, 2), seq.load(.acquire));
    try testing.expectEqual(default_table, gen.wanted());
    gen.now = default_table;

    // Another genome: the table of the one before is not read on the way.
    snap.values[peak] = 0.25;
    snap.version += 1;
    gen.ask(&snap);
    try testing.expectEqual(@as(u32, 4), seq.load(.acquire));
    try testing.expectEqual(default_table, gen.wanted());
    gen.wavetable.published.store(second_table, .release);
    gen.wavetable.built_for.store(4, .release);
    try testing.expectEqual(second_table, gen.wanted());
    // While the genes keep moving the last table built is read.
    snap.values[peak] = 0.3;
    snap.version += 1;
    gen.ask(&snap);
    try testing.expectEqual(second_table, gen.wanted());
}

test "genome: the worker builds an asked genome as buildNow does, and says which request it answers" {
    const default_table = try shared.defaultTable();
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[param.GENOME_BASE + PARTIALS + 3] = 1.0;
    var here: Genome = .{};
    here.init(default_table);
    defer here.wavetable.stop_worker();
    try testing.expect(here.buildNow(&snap));
    var there: Genome = .{};
    there.init(default_table);
    try there.wavetable.start_worker();
    defer there.wavetable.stop_worker();
    there.ask(&snap);
    var waited: usize = 0;
    while (there.wanted() == default_table and waited < 2000) : (waited += 1) std.Thread.sleep(5 * std.time.ns_per_ms);
    const a = here.wanted();
    const b = there.wanted();
    try testing.expect(b != default_table);
    try testing.expectEqual(a.frame_count, b.frame_count);
    // Through pointers: a table as a value is megabytes on the stack in a debug build.
    const fa = &a.tables[0];
    const fb = &b.tables[0];
    var loudest: f32 = 0.0;
    for (0..a.frame_count) |f| {
        try testing.expectEqualSlices(f32, &fa[f], &fb[f]);
        for (&fa[f]) |x| loudest = @max(loudest, @abs(x));
    }
    try testing.expect(loudest > 0.5);
}

test "genome: a sound prepared and turned back before a block has played it: the layer asks for its own table again" {
    const default_table = try shared.defaultTable();
    var gen: Genome = .{};
    gen.init(default_table);
    try gen.wavetable.start_worker();
    defer gen.wavetable.stop_worker();
    const until = struct {
        fn answered(g: *const Genome) bool {
            for (0..6000) |_| {
                if (!g.waits() and g.wavetable.built_for.load(.acquire) == g.wavetable.request_seq.load(.acquire)) return true;
                std.Thread.sleep(5 * std.time.ns_per_ms);
            }
            return false;
        }
    };
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[param.GENOME_BASE + 4] = 0.9;
    snap.version += 1;
    gen.ask(&snap);
    try testing.expect(until.answered(&gen));
    const own = gen.wavetable.published_key.load(.acquire);
    // Another genome is prepared; the parameters are back before the next block.
    var other = fromSnapshot(&snap);
    other.partials[7] = 1.0;
    const count = gen.wavetable.prepare(&.{ .genes = other });
    for (0..6000) |_| {
        if (gen.wavetable.prepared(count)) break;
        std.Thread.sleep(5 * std.time.ns_per_ms);
    }
    try testing.expect(gen.waits());
    snap.version += 1;
    gen.ask(&snap);
    try testing.expect(until.answered(&gen));
    try testing.expectEqual(own, gen.wavetable.published_key.load(.acquire));
}

test "genome: a gene moved right after a sound was loaded: the layer plays the gene, not the sound as loaded" {
    const default_table = try shared.defaultTable();
    var wrong: usize = 0;
    var forever: usize = 0;
    const tries = 3;
    for (0..tries) |_| {
        var gen: Genome = .{};
        gen.init(default_table);
        try gen.wavetable.start_worker();
        defer gen.wavetable.stop_worker();
        // The sound: its values stand, its table is prepared (the loading thread waits for it).
        var snap = param.ParamSnapshot.init_defaults();
        snap.values[param.GENOME_BASE + 4] = 0.9;
        snap.version += 1;
        const count = gen.wavetable.prepare(&.{ .genes = fromSnapshot(&snap) });
        // The next block, before the worker woke: it has an event for a gene as well.
        snap.values[param.GENOME_BASE + 7] = 1.0;
        snap.version += 1;
        gen.ask(&snap);
        for (0..20000) |_| {
            if (gen.wavetable.prepared(count) and gen.wavetable.built_for.load(.acquire) == gen.wavetable.request_seq.load(.acquire)) break;
            std.Thread.sleep(std.time.ns_per_ms);
        }
        if (gen.waits()) wrong += 1;
        // Blocks of the same values, until the gene's table is there: one build.
        for (0..8000) |_| {
            if (!gen.waits()) break;
            gen.ask(&snap);
            gen.now = gen.wanted();
            gen.reading(1.0);
            std.Thread.sleep(2500 * std.time.ns_per_us);
        }
        if (gen.waits()) forever += 1;
    }
    std.debug.print("\ngenome moved right after a load, {d} tries: the other table published {d} times, still read at the end {d} times\n", .{ tries, wrong, forever });
    // The case was met: the loaded sound did take the place of the gene's.
    try testing.expect(wrong > 0);
    try testing.expectEqual(@as(usize, 0), forever);
}

test "genome: a gene that is no number asks once and builds once" {
    const default_table = try shared.defaultTable();
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[param.GENOME_BASE + 2] = std.math.nan(f64);
    snap.values[param.GENOME_BASE + PARTIALS + 2] = std.math.nan(f64);
    snap.values[param.GENOME_BASE + PARTIALS + 3] = std.math.inf(f64);
    var gen: Genome = .{};
    gen.init(default_table);
    defer gen.wavetable.stop_worker();
    for (0..3) |_| {
        snap.version += 1;
        gen.ask(&snap);
    }
    try testing.expectEqual(@as(u32, 2), gen.wavetable.request_seq.load(.acquire));
    // The worker's round, twice: the second finds nothing to build.
    const request = gen.wavetable.request;
    try testing.expect(gen.wavetable.build(&request));
    try testing.expect(!gen.wavetable.build(&request));
    const frames = &gen.wavetable.published.load(.acquire).?.tables[0];
    for (&frames[0]) |x| try testing.expect(std.math.isFinite(x));
}
